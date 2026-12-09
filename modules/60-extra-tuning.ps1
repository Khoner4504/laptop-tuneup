# ============================================================================
#  Module 60 - Extra tuning: network/DNS, services and tasks, misc checks
# ============================================================================

# ---------------------------------------------------------------------------
# 1. Network tuning
# ---------------------------------------------------------------------------
function Get-TUMedian([double[]]$Values) {
    $v = @($Values | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    $m = [int][math]::Floor($v.Count / 2)
    if ($v.Count % 2 -eq 1) { return [double]$v[$m] }
    return ([double]$v[$m - 1] + [double]$v[$m]) / 2
}

# Time A lookups against one DNS server. Returns @{ Server; Median; Fails; Ok }
function Measure-TUDnsServer([string]$Server, [string[]]$Domains, [int]$Rounds = 2) {
    $times = New-Object System.Collections.Generic.List[double]
    $fails = 0
    for ($r = 1; $r -le $Rounds; $r++) {
        foreach ($d in ($Domains | Sort-Object { Get-Random })) {
            try {
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $res = Resolve-DnsName -Name $d -Server $Server -Type A -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop
                $sw.Stop()
                if ($res) { $times.Add($sw.Elapsed.TotalMilliseconds) } else { $fails++ }
            } catch { $fails++ }
        }
    }
    $med = Get-TUMedian $times.ToArray()
    $ok = ($fails -le 2) -and ($null -ne $med)
    return @{ Server = $Server; Median = $med; Fails = $fails; Ok = $ok }
}

function Invoke-NetworkTune {
    # --- Wi-Fi power saving off while plugged in (power plan setting) ---
    try {
        [void](Invoke-Exe 'powercfg.exe' '/setacvalueindex SCHEME_CURRENT 19cbb8fa-5279-450e-9fac-8a3d5fedd0c1 12bbebe6-58d6-4636-95bb-3217ef867c1a 0' 2)
        [void](Invoke-Exe 'powercfg.exe' '/setactive SCHEME_CURRENT' 2)
        Add-Action "Wi-Fi adapter power saving turned off while plugged in (steadier Wi-Fi speed)."
        Add-Undo "Wi-Fi power saving: Control Panel > Power Options > Change plan settings > Advanced > Wireless Adapter Settings > Power Saving Mode."
    } catch { Write-TU "Wi-Fi power setting skipped: $($_.Exception.Message)" 'DarkYellow' }

    # --- Stop Windows turning network cards off to save power ---
    try {
        if (Get-Command Get-NetAdapterPowerManagement -ErrorAction SilentlyContinue) {
            $changed = @()
            $adapters = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
            foreach ($a in $adapters) {
                try {
                    $pm = Get-NetAdapterPowerManagement -Name $a.Name -ErrorAction Stop
                    if ($pm.AllowComputerToTurnOffDevice -eq 'Enabled') {
                        Set-NetAdapterPowerManagement -Name $a.Name -AllowComputerToTurnOffDevice Disabled -ErrorAction Stop
                        $changed += $a.Name
                    }
                } catch { }
            }
            if ($changed.Count -gt 0) {
                Add-Action ("Network adapter(s) no longer powered off to save energy: " + ($changed -join ', '))
                Add-Undo "Adapter power saving: Device Manager > network adapter > Properties > Power Management > tick 'Allow the computer to turn off this device to save power'."
                Start-Sleep -Seconds 15   # some Wi-Fi drivers briefly reconnect after this change; let it settle before the DNS test
            }
        }
    } catch { }

    # --- Delivery Optimization: do not upload updates to other PCs ---
    try {
        $p = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
        $old = (Get-ItemProperty -Path $p -Name DODownloadMode -ErrorAction SilentlyContinue).DODownloadMode
        if ($old -ne 0) {
            Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization'
            Set-Reg $p 'DODownloadMode' 0 'DWord'
            Add-Action "Windows Update peer sharing (Delivery Optimization) turned off, so this PC no longer uses your internet to upload updates to strangers."
            Add-Undo "Delivery Optimization: delete the DODownloadMode value under HKLM\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization (previous value: $old), or Settings > Windows Update > Advanced options > Delivery Optimization."
        }
    } catch { }

    # --- DNS benchmark ---
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
        if ($cs -and $cs.PartOfDomain) { Write-TU "Domain-joined PC: DNS left alone." 'DarkGray'; return }
        if (-not (Get-Command Resolve-DnsName -ErrorAction SilentlyContinue) -or -not (Get-Command Set-DnsClientServerAddress -ErrorAction SilentlyContinue)) { return }

        $domains = 'google.com','youtube.com','microsoft.com','minecraft.net','amazon.com','wikipedia.org','reddit.com','discord.com'
        $public  = '1.1.1.1','8.8.8.8'
        $cfgs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object {
            $_.IPv4DefaultGateway -and $_.NetAdapter -and $_.NetAdapter.Status -eq 'Up' })
        if ($cfgs.Count -eq 0) { Write-TU "No active network with a gateway; DNS test skipped." 'DarkGray'; return }

        # Public servers only need testing once.
        $pubRes = @{}
        foreach ($s in $public) { $pubRes[$s] = Measure-TUDnsServer $s $domains 2 }
        $okPub = @($pubRes.Values | Where-Object { $_.Ok } | Sort-Object { $_.Median })
        $pubText = ($public | ForEach-Object { if ($pubRes[$_].Median) { "{0} {1:N0} ms ({2} failed)" -f $_, $pubRes[$_].Median, $pubRes[$_].Fails } else { "$_ unreachable" } }) -join '; '

        foreach ($c in $cfgs) {
            $idx = $c.InterfaceIndex
            $name = $c.InterfaceAlias
            $cur = @()
            try { $cur = @((Get-DnsClientServerAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses) } catch { }
            $curRes = @()
            foreach ($s in $cur) {
                if ($public -contains $s) { $curRes += $pubRes[$s] } else { $curRes += (Measure-TUDnsServer $s $domains 2) }
            }
            $curOk = @($curRes | Where-Object { $_.Ok } | Sort-Object { $_.Median })
            $curText = if ($curRes.Count -gt 0) { ($curRes | ForEach-Object { if ($_.Median) { "{0} {1:N0} ms ({2} failed)" -f $_.Server, $_.Median, $_.Fails } else { "$($_.Server) unreachable" } }) -join '; ' } else { 'none set' }

            $change = $false
            $why = ''
            if ($okPub.Count -gt 0) {
                $best = $okPub[0]
                if ($curOk.Count -eq 0) { $change = $true; $why = 'the current DNS was failing or unreachable' }
                else {
                    $cm = [double]$curOk[0].Median; $bm = [double]$best.Median
                    if ($cm -gt $bm * 1.25 -and ($cm - $bm) -gt 15) { $change = $true; $why = ("{0:N0} ms vs {1:N0} ms" -f $bm, $cm) }
                }
            }
            if ($change) {
                $primary = $okPub[0].Server
                $secondary = ($public | Where-Object { $_ -ne $primary } | Select-Object -First 1)
                try {
                    Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses @($primary, $secondary) -ErrorAction Stop
                    Add-Action ("Faster DNS (web address lookup) set on '$name': $primary then $secondary ($why). Test results: current [$curText]; public [$pubText].")
                    $oldTxt = if ($cur.Count -gt 0) { ($cur -join ', ') } else { 'automatic' }
                    Add-Undo ("DNS on '$name': previous servers were $oldTxt. To go back: Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses (automatic), or Settings > Network > adapter > DNS server assignment.")
                } catch { Write-TU "Could not change DNS on ${name}: $($_.Exception.Message)" 'DarkYellow' }
            } else {
                Add-Action ("DNS speed test on '$name': current [$curText]; public [$pubText]. Current DNS is fine, left unchanged.")
            }
        }
        try { Clear-DnsClientCache -ErrorAction SilentlyContinue } catch { }
    } catch { Write-TU "DNS benchmark skipped: $($_.Exception.Message)" 'DarkYellow' }
}

# ---------------------------------------------------------------------------
# 2. Services and scheduled tasks
# ---------------------------------------------------------------------------
function Invoke-ServiceTaskTune {
    # --- telemetry / CEIP scheduled tasks ---
    $tasks = @(
        @('\Microsoft\Windows\Application Experience\', 'Microsoft Compatibility Appraiser'),
        @('\Microsoft\Windows\Application Experience\', 'ProgramDataUpdater'),
        @('\Microsoft\Windows\Application Experience\', 'StartupAppTask'),
        @('\Microsoft\Windows\Customer Experience Improvement Program\', 'Consolidator'),
        @('\Microsoft\Windows\Customer Experience Improvement Program\', 'UsbCeip'),
        @('\Microsoft\Windows\Autochk\', 'Proxy'),
        @('\Microsoft\Windows\DiskDiagnostic\', 'Microsoft-Windows-DiskDiagnosticDataCollector'),
        @('\Microsoft\Windows\Feedback\Siuf\', 'DmClient'),
        @('\Microsoft\Windows\Feedback\Siuf\', 'DmClientOnScenarioDownload'),
        @('\Microsoft\Windows\Windows Error Reporting\', 'QueueReporting'),
        @('\Microsoft\Windows\Maps\', 'MapsUpdateTask')
    )
    $disabledTasks = @()
    foreach ($t in $tasks) {
        try {
            $st = Get-ScheduledTask -TaskPath $t[0] -TaskName $t[1] -ErrorAction Stop
            if ($st.State -ne 'Disabled') {
                [void](Disable-ScheduledTask -TaskPath $t[0] -TaskName $t[1] -ErrorAction Stop)
                $disabledTasks += ($t[0] + $t[1])
            }
        } catch { }
    }
    if ($disabledTasks.Count -gt 0) {
        Add-Action ("Turned off $($disabledTasks.Count) telemetry/diagnostic scheduled tasks that waste disk and CPU in the background: " + ($disabledTasks -join '; '))
        Add-Undo "Scheduled tasks: open Task Scheduler > Task Scheduler Library > the folder (e.g. Microsoft > Windows > Application Experience) > right-click the task > Enable. Tasks turned off: $($disabledTasks -join '; ')"
    }

    # --- services: Automatic -> Manual (or Disabled for a few useless ones) ---
    $never = '(?i)audio|sound|realtek|wlan|wi-?fi|wireless|bluetooth|bth|display|graphic|nvidia|nvcontainer|amd|radeon|intel|touchpad|synaptics|elan|hotkey|function key|atk|keyboard|defender|antivirus|security|sense|mcafee ?(?!webadvisor)|norton|kaspersky|avast|avg|bitdefender|windows update|wuauserv|usosvc|bits|xbox|gaming|power|battery|thermal|firewall|mpssvc|winmgmt|wscsvc'
    $targets = @(
        @{ Name = 'MapsBroker'; Mode = 'Manual' },
        @{ Name = 'RetailDemo'; Mode = 'Disabled'; Stop = $true },
        @{ Name = 'Fax'; Mode = 'Manual' },
        @{ Name = 'WMPNetworkSvc'; Mode = 'Manual' },
        @{ Name = 'RemoteRegistry'; Mode = 'Disabled' },
        @{ Name = 'lfsvc'; Mode = 'Manual' },
        @{ Name = 'WerSvc'; Mode = 'Manual' },
        @{ Name = 'PcaSvc'; Mode = 'Manual' }
    )
    $changed = @()
    $svcAll = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue)
    foreach ($t in $targets) {
        try {
            $s = $svcAll | Where-Object { $_.Name -eq $t.Name } | Select-Object -First 1
            if (-not $s -or $s.StartMode -ne 'Auto') { continue }
            Set-Service -Name $t.Name -StartupType $t.Mode -ErrorAction Stop
            if ($t.Stop -and $s.State -eq 'Running') { Stop-Service -Name $t.Name -Force -ErrorAction SilentlyContinue }
            $changed += ("{0} ({1} -> {2})" -f $s.DisplayName, 'Automatic', $t.Mode)
            Add-Undo ("Service '{0}' ({1}): was Automatic. services.msc > {1} > Properties > Startup type > Automatic." -f $s.DisplayName, $t.Name)
        } catch { }
    }

    $oemRx = '(?i)SupportAssist|Dell Data Vault|Dell Digital Delivery|Dell TechHub|HP Analytics|HP Insights|HP Diagnostics|HP App Helper|HP System Info|HPAppHelperCap|HP Comm Recover|Touchpoint Analytics|Lenovo Vantage|LenovoVantageService|Lenovo Smart Standby|Acer Jumpstart|ASUS Link|McAfee WebAdvisor|Booking|Dropbox Update|Adobe Acrobat Update|Adobe ARM|AdobeARMservice|Google Update|edgeupdate|gupdate|MozillaMaintenance|Steam Client Service'
    foreach ($s in $svcAll) {
        try {
            if ($s.StartMode -ne 'Auto') { continue }
            $label = "$($s.DisplayName) $($s.Name)"
            if ($label -notmatch $oemRx) { continue }
            # Protected categories win, except the explicitly listed McAfee WebAdvisor.
            if ($label -match $never -and $label -notmatch '(?i)WebAdvisor|Update|Booking|Touchpoint|Analytics|Insights|Diagnostics') { continue }
            if ($label -match '(?i)Windows Update|wuauserv|bits|xbox|gaming|audio|wlan|bluetooth|touchpad|hotkey|battery|power') { continue }
            Set-Service -Name $s.Name -StartupType Manual -ErrorAction Stop
            $changed += ("{0} (Automatic -> Manual)" -f $s.DisplayName)
            Add-Undo ("Service '{0}' ({1}): was Automatic. services.msc > {1} > Properties > Startup type > Automatic." -f $s.DisplayName, $s.Name)
        } catch { }
    }
    if ($changed.Count -gt 0) {
        Add-Action ("Set $($changed.Count) background services to start only when needed (they are not removed or stopped): " + ($changed -join '; '))
    }
}

# ---------------------------------------------------------------------------
# 3. Extra checks and tweaks
# ---------------------------------------------------------------------------
function Get-TUExtensionName([string]$VerDir) {
    try {
        $mf = Join-Path $VerDir 'manifest.json'
        if (-not (Test-Path -LiteralPath $mf)) { return $null }
        $m = Get-Content -LiteralPath $mf -Raw -ErrorAction Stop | ConvertFrom-Json
        $n = [string]$m.name
        if ($n -match '^__MSG_(.+)__$') {
            $key = $Matches[1]
            foreach ($loc in 'en','en_US','en_GB') {
                $f = Join-Path $VerDir "_locales\$loc\messages.json"
                if (Test-Path -LiteralPath $f) {
                    $j = Get-Content -LiteralPath $f -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json
                    $prop = $j.PSObject.Properties | Where-Object { $_.Name -ieq $key } | Select-Object -First 1
                    if ($prop -and $prop.Value.message) { return [string]$prop.Value.message }
                }
            }
            return $null
        }
        return $n
    } catch { return $null }
}

function Invoke-ExtraTune {
    # --- Hibernation file: reduced keeps Fast Startup but frees space ---
    try {
        $hf = Join-Path ($env:SystemDrive + '\') 'hiberfil.sys'
        $item = Get-Item -LiteralPath $hf -Force -ErrorAction SilentlyContinue
        if ($item) {
            $beforeGB = [math]::Round($item.Length / 1GB, 2)
            $ram = 0; if ($TU_Info.RamGB) { $ram = [double]$TU_Info.RamGB }
            if ($ram -gt 0 -and $beforeGB -le ($ram * 0.55)) {
                Write-TU "Hibernation file already reduced ($beforeGB GB)." 'DarkGray'
            } else {
                [void](Invoke-Exe 'powercfg.exe' '/h /type reduced' 2)
                $after = Get-Item -LiteralPath $hf -Force -ErrorAction SilentlyContinue
                $afterGB = if ($after) { [math]::Round($after.Length / 1GB, 2) } else { 0 }
                if ($afterGB -lt $beforeGB) {
                    Add-Action "Hibernation file shrunk from $beforeGB GB to $afterGB GB (Fast Startup still works)."
                    Add-Undo "Hibernation size: run 'powercfg /h /type full' in an admin command prompt."
                }
            }
        }
    } catch { }

    # --- Memory integrity / VBS (report only) ---
    try {
        $hv = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity' -Name Enabled -ErrorAction SilentlyContinue).Enabled
        $vbs = $null
        try { $vbs = (Get-CimInstance -Namespace 'root\Microsoft\Windows\DeviceGuard' -ClassName Win32_DeviceGuard -ErrorAction Stop).VirtualizationBasedSecurityStatus } catch { }
        if ($hv -eq 1 -or $vbs -eq 2) {
            Add-Finding "Memory integrity / virtualization-based security is ON. It protects against attacks but can cost roughly 5-15% game speed on older CPUs. We did NOT change it. Microsoft says gamers may turn it off in Windows Security > Device security > Core isolation > Memory integrity, at some security cost."
        }
    } catch { }

    # --- Graphics driver age ---
    try {
        foreach ($g in @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)) {
            if (-not $g.DriverDate -or -not $g.Name) { continue }
            if ($g.Name -match '(?i)basic|remote|virtual|mirror|displaylink') { continue }
            $dd = $g.DriverDate
            if ($dd -is [string]) { $dd = [Management.ManagementDateTimeConverter]::ToDateTime($dd) }
            if ($dd -lt (Get-Date).AddYears(-2)) {
                $url = 'https://www.intel.com/content/www/us/en/support/detect.html'
                if ($g.Name -match '(?i)nvidia|geforce') { $url = 'https://www.nvidia.com/drivers' }
                elseif ($g.Name -match '(?i)amd|radeon|ati') { $url = 'https://www.amd.com/support' }
                Add-Finding ("The graphics driver for '$($g.Name)' is from $($dd.ToString('yyyy-MM-dd')) (over 2 years old). A newer one can help games like Minecraft. Download from: $url")
            }
        }
    } catch { }

    # --- Browser extensions inventory (report only) ---
    try {
        $skip = @('nmmhkkegccagdldgiimedpiccmgmieda','apdfllckaahabafndbhieahigkjlhalf','blpcfgokakmgnkcojhhkbfbldkacnbeo','pjkljhegncpnkpknbcohdijeoejaedia','felcaaldnbdncclmgdcncolpebgiejap','aapocclcgogkmnckokdopfmhonfmgoek','aohghmighlieiainnegkcijnilaiicmi','ghbmnnjooekpmoecnnnilnnbdlolhkhi','mhjfbmdgcfjbbpaeojofohoefgiehjai','nkeimhogjdpnpccoofpliimaahmaaome')
        $browsers = @(
            @{ N = 'Chrome'; P = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data') },
            @{ N = 'Edge';   P = (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data') },
            @{ N = 'Brave';  P = (Join-Path $env:LOCALAPPDATA 'BraveSoftware\Brave-Browser\User Data') }
        )
        $adRx = '(?i)search|coupon|shopping|deal|pdf convert|converter|weather|new tab|manuals|recipe|package track|savings|price'
        foreach ($b in $browsers) {
            if (-not (Test-Path -LiteralPath $b.P)) { continue }
            $seen = @{}
            $list = @()
            foreach ($prof in @(Get-ChildItem -LiteralPath $b.P -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' })) {
                $ext = Join-Path $prof.FullName 'Extensions'
                foreach ($e in @(Get-ChildItem -LiteralPath $ext -Directory -ErrorAction SilentlyContinue)) {
                    if ($skip -contains $e.Name -or $seen.ContainsKey($e.Name)) { continue }
                    $ver = Get-ChildItem -LiteralPath $e.FullName -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                    if (-not $ver) { continue }
                    $nm = Get-TUExtensionName $ver.FullName
                    if (-not $nm) { $nm = "(unnamed, id $($e.Name))" }
                    $seen[$e.Name] = $true
                    $list += $nm
                }
            }
            if ($list.Count -eq 0) { continue }
            $sus = @($list | Where-Object { $_ -match $adRx })
            if ($list.Count -gt 5 -or $sus.Count -gt 0) {
                $msg = "$($b.N) has $($list.Count) extensions installed: " + ($list -join ', ') + ". Each one slows page loading."
                if ($sus.Count -gt 0) { $msg += " These look like possible adware/shopping/search add-ons: " + ($sus -join ', ') + "." }
                $msg += " We did not remove anything. Remove ones you do not recognise: $($b.N) menu > Extensions > Manage extensions > Remove."
                Add-Finding $msg
            }
        }
    } catch { }

    # --- Default search engine hijack check ---
    try {
        $prefs = @(
            @{ N = 'Chrome'; P = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data\Default\Preferences') },
            @{ N = 'Edge';   P = (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data\Default\Preferences') }
        )
        foreach ($b in $prefs) {
            if (-not (Test-Path -LiteralPath $b.P)) { continue }
            try {
                $j = Get-Content -LiteralPath $b.P -Raw -ErrorAction Stop | ConvertFrom-Json
                $t = $j.default_search_provider_data.template_url_data
                if (-not $t -or -not $t.url) { continue }
                if ($t.url -notmatch '(?i)google\.|bing\.|duckduckgo\.|yahoo\.|ecosia\.|brave\.') {
                    Add-Finding ("$($b.N)'s default search engine is set to '$($t.keyword)' ($($t.url)), which is not a well-known one and may be a hijacker. Fix: $($b.N) Settings > Search engine > Manage search engines > pick Google or Bing as default and remove the unknown one.")
                }
            } catch { }
        }
    } catch { }

    # --- Restart tip ---
    try {
        if ($TU_Info.UptimeDays -and [double]$TU_Info.UptimeDays -gt 7) {
            Add-Finding ("This PC had been running for {0:N0} days without a restart. Restart it at least once a week to keep it fast." -f [double]$TU_Info.UptimeDays)
        }
    } catch { }
}
