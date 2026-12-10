# ============================================================================
#  16-rootcause-timeline: forensic "when did it get slow and what changed" investigation
#  Reads Windows' own records (boot timing, throttling, disk/GPU errors, updates, drivers,
#  installs, services, tasks, reliability) and correlates them. Evidence for every claim.
#  Defines: Invoke-RootCauseTimeline (call after Invoke-BottleneckTest), Get-RootCauseReportText
# ============================================================================

function ConvertTo-TURCAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    $t = $Text -replace "[\r\n\t]+", ' '
    $t = $t -replace '[^\x20-\x7E]', '?'
    return $t.Trim()
}

function Get-TURCShort([string]$Text, [int]$Max = 110) {
    $t = ConvertTo-TURCAscii $Text
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

# Event data as hashtable Name -> text. Unnamed Data elements are stored as Data0, Data1, ...
function Get-TURCEventData($Event) {
    $h = @{}
    try {
        $x = [xml]$Event.ToXml()
        $i = 0
        $nodes = @()
        if ($x.Event.EventData -and $x.Event.EventData.Data) { $nodes = @($x.Event.EventData.Data) }
        foreach ($d in $nodes) {
            $name = $null; $val = $null
            if ($d -is [System.Xml.XmlElement]) { $name = $d.GetAttribute('Name'); $val = $d.InnerText }
            else { $val = [string]$d }
            if ([string]::IsNullOrEmpty($name)) { $name = "Data$i" }
            $h[$name] = $val
            $i++
        }
        if ($x.Event.UserData) {
            foreach ($c in @($x.Event.UserData.ChildNodes)) {
                foreach ($f in @($c.ChildNodes)) { if ($f.LocalName -and -not $h.ContainsKey($f.LocalName)) { $h[$f.LocalName] = $f.InnerText } }
            }
        }
    } catch {}
    return $h
}

function Get-TURCEvents([hashtable]$Filter, [int]$Max = 1000) {
    try { return @(Get-WinEvent -FilterHashtable $Filter -MaxEvents $Max -ErrorAction SilentlyContinue) } catch { return @() }
}

function Get-TURCMedian($Values) {
    $v = @($Values | Where-Object { $_ -ne $null } | Sort-Object)
    if ($v.Count -eq 0) { return $null }
    $m = [int][math]::Floor($v.Count / 2)
    if ($v.Count % 2 -eq 1) { return [double]$v[$m] }
    return ([double]$v[$m - 1] + [double]$v[$m]) / 2.0
}

# Exe base name from a command line / path, lowercased, without extension ('' if none)
function Get-TURCExeBase([string]$Cmd) {
    if ([string]::IsNullOrEmpty($Cmd)) { return '' }
    $c = [Environment]::ExpandEnvironmentVariables($Cmd.Trim())
    $p = $c
    if ($c -match '^"([^"]+)"') { $p = $Matches[1] }
    elseif ($c -match '^(.+?\.(exe|sys|dll|com|bat|cmd|ps1|vbs|js|scr))\b') { $p = $Matches[1] }
    $leaf = ''
    try { $leaf = [IO.Path]::GetFileNameWithoutExtension($p) } catch { $leaf = '' }
    return ([string]$leaf).ToLower()
}

function Get-TURCExePath([string]$Cmd) {
    if ([string]::IsNullOrEmpty($Cmd)) { return '' }
    $c = [Environment]::ExpandEnvironmentVariables($Cmd.Trim())
    if ($c -match '^"([^"]+)"') { return $Matches[1] }
    if ($c -match '^(.+?\.(exe|com|bat|cmd|scr|ps1|vbs|js))(\s|$)') { return $Matches[1] }
    return $c
}

# Words that must never be used to match things (too generic)
$Global:TURC_StopWords = @('microsoft','windows','corporation','corp','inc','ltd','llc','update','updates','service','services',
    'driver','drivers','the','for','and','x64','x86','64-bit','32-bit','version','system','host','runtime','helper','software',
    'program','application','app','client','agent','setup','installer','launcher','common','component','components','tool','tools',
    'package','device','devices','plus','pro','edition','security','intelligence','definition','cumulative','net','framework','visual','redistributable','c++')

function Get-TURCTokens([string]$Text) {
    $out = @()
    foreach ($w in (([string]$Text).ToLower() -split '[^a-z0-9]+')) {
        if ($w.Length -ge 4 -and $w -notmatch '^\d+$' -and $Global:TURC_StopWords -notcontains $w) { $out += $w }
    }
    return @($out | Select-Object -Unique)
}

# Third-party check for automatic fixes: not Microsoft/Windows, not hardware drivers/utilities, not security software
function Test-TURCSafeToTouch([string]$Name, [string]$Path) {
    $txt = ("$Name $Path").ToLower()
    if ($txt -match '\.sys\b|\\drivers\\|\\driverstore\\') { return $false }
    if ($Path -and $Path -match '^(?i)[a-z]:\\windows\\') { return $false }
    $protect = 'microsoft|windows|defender|onedrive|edge|xbox|gaming ?services|gameinput|minecraft|java|explorer|svchost|dwm|' +
        'realtek|intel|nvidia|geforce|amd|radeon|ati |synaptics|elan|alps|dolby|conexant|waves|maxx|nahimic|sound|audio|' +
        'killer|qualcomm|atheros|broadcom|mediatek|wlan|wifi|wi-fi|bluetooth|ethernet|network|lan |storage|\brst\b|optane|nvme|' +
        'touchpad|keyboard|mouse|logitech|\bhid\b|input|pen |wacom|display|graphics|video|camera|' +
        'norton|symantec|mcafee|avast|avg|bitdefender|kaspersky|eset|malwarebytes|sophos|trend ?micro|webroot|avira|panda|' +
        'f-secure|crowdstrike|sentinel|antivirus|anti-virus|firewall|vpn|tuneup|laptoptuneup|' +
        'hp |hewlett|dell|lenovo|asus|acer|msi |samsung|toshiba|vaio|huawei|razer|alienware|armoury|myasus|vantage|smartbyte|power|battery|thermal'
    if ($txt -match $protect) { return $false }
    if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue)) {
        try {
            $vi = (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo
            if (("$($vi.CompanyName) $($vi.ProductName)") -match ('(?i)microsoft|' + $protect)) { return $false }
        } catch {}
    }
    return $true
}

function Invoke-RootCauseTimeline {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $budgetSec = 165
    $now = Get-Date
    $since = $now.AddDays(-180)
    $since30 = $now.AddDays(-30)
    $ev = New-Object System.Collections.Generic.List[object]       # raw evidence rows for CSV
    $changes = New-Object System.Collections.Generic.List[object]  # timeline of changes
    $bnNew = New-Object System.Collections.Generic.List[object]    # @{Score;Title;Explain;Fix;Cost}
    $fixed = New-Object System.Collections.Generic.List[string]
    $notes = New-Object System.Collections.Generic.List[string]
    $months = @()
    for ($i = 5; $i -ge 0; $i--) { $months += $now.AddMonths(-$i).ToString('yyyy-MM') }

    $addEv = {
        param($Date, [string]$Cat, [string]$Item, [string]$Detail)
        $ds = ''
        if ($Date -is [datetime]) { $ds = $Date.ToString('yyyy-MM-dd HH:mm') }
        $ev.Add([pscustomobject]@{ Date = $ds; Category = (ConvertTo-TURCAscii $Cat); Item = (Get-TURCShort $Item 200); Detail = (Get-TURCShort $Detail 400) })
    }
    $addChange = {
        param([datetime]$Date, [string]$Kind, [string]$Item, [string]$Detail, [string]$Match)
        $changes.Add([pscustomobject]@{ Date = $Date; Kind = $Kind; Item = (Get-TURCShort $Item 120); Detail = (Get-TURCShort $Detail 200); Match = ("$Item $Detail $Match").ToLower(); Exe = (Get-TURCExeBase $Match) })
        & $addEv $Date ("Change: " + $Kind) $Item $Detail
    }
    $overBudget = { return ($sw.Elapsed.TotalSeconds -gt $budgetSec) }
    Write-TU 'Root-cause investigation: reading Windows'' own records for the last 6 months...' 'Cyan'

    # ------------------------------------------------------------------
    # 1. Windows' own slowdown records (Diagnostics-Performance)
    # ------------------------------------------------------------------
    $bootByMonth = @{}; $shutByMonth = @{}; $resumeByMonth = @{}
    $boots = New-Object System.Collections.Generic.List[object]
    $culprits = @{}
    $perfLogOk = $false
    try {
        $dpLog = 'Microsoft-Windows-Diagnostics-Performance/Operational'
        $base = Get-TURCEvents @{ LogName = $dpLog; Id = 100, 200, 300; StartTime = $since } 3000
        if ($base.Count -gt 0) { $perfLogOk = $true }
        foreach ($e in $base) {
            $d = Get-TURCEventData $e
            $mk = $e.TimeCreated.ToString('yyyy-MM')
            if ($e.Id -eq 100) {
                $ms = 0.0; [void][double]::TryParse([string]$d['BootTime'], [ref]$ms)
                if ($ms -gt 0 -and $ms -lt 3600000) {
                    if (-not $bootByMonth.ContainsKey($mk)) { $bootByMonth[$mk] = New-Object System.Collections.Generic.List[double] }
                    $bootByMonth[$mk].Add($ms / 1000.0)
                    $boots.Add([pscustomobject]@{ Date = $e.TimeCreated; Sec = [math]::Round($ms / 1000.0, 1) })
                    & $addEv $e.TimeCreated 'Boot time' ("{0:N1} s" -f ($ms / 1000.0)) ("MainPath {0} ms, PostBoot {1} ms" -f $d['MainPathBootTime'], $d['BootPostBootTime'])
                }
            } elseif ($e.Id -eq 200) {
                $ms = 0.0; [void][double]::TryParse([string]$d['ShutdownTime'], [ref]$ms)
                if ($ms -gt 0) { if (-not $shutByMonth.ContainsKey($mk)) { $shutByMonth[$mk] = New-Object System.Collections.Generic.List[double] }; $shutByMonth[$mk].Add($ms / 1000.0) }
            } else {
                $ms = 0.0
                foreach ($k in 'TotalTime', 'ResumeTime', 'BootTime') { if ($d.ContainsKey($k)) { [void][double]::TryParse([string]$d[$k], [ref]$ms); if ($ms -gt 0) { break } } }
                if ($ms -gt 0) { if (-not $resumeByMonth.ContainsKey($mk)) { $resumeByMonth[$mk] = New-Object System.Collections.Generic.List[double] }; $resumeByMonth[$mk].Add($ms / 1000.0) }
            }
        }
        $degIds = @(@(101..110), @(201..210), @(301..310))
        $phase = @('startup', 'shutdown', 'resume')
        for ($g = 0; $g -lt 3; $g++) {
            $evs = Get-TURCEvents @{ LogName = $dpLog; Id = $degIds[$g]; StartTime = $since } 2000
            foreach ($e in $evs) {
                $d = Get-TURCEventData $e
                $name = [string]$d['FriendlyName']
                if ([string]::IsNullOrEmpty($name)) { $name = [string]$d['Name'] }
                $path = [string]$d['Path']
                if ([string]::IsNullOrEmpty($name) -and $path) { try { $name = [IO.Path]::GetFileName($path) } catch {} }
                if ([string]::IsNullOrEmpty($name)) { continue }
                $degMs = 0.0; [void][double]::TryParse([string]$d['DegradationTime'], [ref]$degMs)
                $totMs = 0.0; [void][double]::TryParse([string]$d['TotalTime'], [ref]$totMs)
                if ($degMs -le 0) { $degMs = $totMs }
                $kind = 'app'
                if (($e.Id % 100) -eq 2 -or $path -match '(?i)\.sys$' -or [string]$d['Name'] -match '(?i)\.sys$') { $kind = 'driver' }
                elseif (($e.Id % 100) -eq 3) { $kind = 'service' }
                elseif (($e.Id % 100) -eq 9) { $kind = 'device' }
                $key = $name.ToLower()
                if (-not $culprits.ContainsKey($key)) {
                    $culprits[$key] = [pscustomobject]@{ Name = (Get-TURCShort $name 60); FileName = [string]$d['Name']; Path = $path; Kind = $kind; Count = 0; DegSec = 0.0; First = $e.TimeCreated; Last = $e.TimeCreated; Phases = @(); Version = [string]$d['FileVersion']; Company = [string]$d['CompanyName'] }
                }
                $c = $culprits[$key]
                $c.Count++
                $c.DegSec += ($degMs / 1000.0)
                if ($e.TimeCreated -lt $c.First) { $c.First = $e.TimeCreated }
                if ($e.TimeCreated -gt $c.Last) { $c.Last = $e.TimeCreated }
                if ($c.Phases -notcontains $phase[$g]) { $c.Phases += $phase[$g] }
                if (-not $c.Path -and $path) { $c.Path = $path }
                & $addEv $e.TimeCreated ("Slow " + $phase[$g] + " (event " + $e.Id + ")") $name ("{0} slowed {1} by {2:N1} s (total {3:N1} s) {4}" -f $kind, $phase[$g], ($degMs / 1000.0), ($totMs / 1000.0), $path)
            }
        }
    } catch { Write-TU "Could not read boot records: $($_.Exception.Message)" 'DarkYellow' }
    $topCulprits = @($culprits.Values | Sort-Object DegSec -Descending | Select-Object -First 10)

    # ------------------------------------------------------------------
    # 2. Throttling / power / hardware-error evidence
    # ------------------------------------------------------------------
    $thr30 = 0; $thr180 = 0; $thrWorst = 101; $thrSec30 = 0.0; $thrByMonth = @{}
    $kp41 = @(); $whea = @()
    $sysOk = ((Get-TURCEvents @{ LogName = 'System'; StartTime = $since } 1).Count -gt 0)
    try {
        $tev = Get-TURCEvents @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Processor-Power'; Id = 37; StartTime = $since } 3000
        foreach ($e in $tev) {
            $d = Get-TURCEventData $e
            $pct = $null; $secs = 0.0
            foreach ($k in $d.Keys) {
                if ($k -match '(?i)perc') { $tmp = 0.0; if ([double]::TryParse([string]$d[$k], [ref]$tmp) -and $tmp -gt 0 -and $tmp -le 100) { $pct = $tmp } }
                elseif ($k -match '(?i)time|sec|duration') { $tmp = 0.0; if ([double]::TryParse([string]$d[$k], [ref]$tmp)) { $secs = $tmp } }
            }
            if ($pct -eq $null -or $secs -eq 0) {
                $msg = ''; try { $msg = [string]$e.Message } catch {}
                if ($pct -eq $null -and $msg -match '(\d{1,3})\s*(percent|%)') { $pct = [double]$Matches[1] }
                if ($secs -eq 0 -and $msg -match '(\d+)\s*seconds') { $secs = [double]$Matches[1] }
            }
            $thr180++
            $mk = $e.TimeCreated.ToString('yyyy-MM')
            if (-not $thrByMonth.ContainsKey($mk)) { $thrByMonth[$mk] = 0 }
            $thrByMonth[$mk]++
            if ($e.TimeCreated -ge $since30) {
                $thr30++; $thrSec30 += $secs
                if ($pct -ne $null -and $pct -lt $thrWorst) { $thrWorst = $pct }
            }
            $pTxt = 'speed limit not stated'; if ($pct -ne $null) { $pTxt = "CPU limited to $pct% of max" }
            & $addEv $e.TimeCreated 'Firmware throttling (Kernel-Processor-Power 37)' $pTxt ("processor $($d['Number']), {0} s in reduced state since last report" -f $secs)
        }
        $kp41 = Get-TURCEvents @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $since } 500
        foreach ($e in $kp41) { & $addEv $e.TimeCreated 'Unexpected shutdown (Kernel-Power 41)' 'Laptop lost power or froze and was forced off' ("BugcheckCode " + (Get-TURCEventData $e)['BugcheckCode']) }
        $whea = Get-TURCEvents @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; Id = 17, 18, 19, 47; StartTime = $since } 500
        foreach ($e in $whea) { $m = ''; try { $m = $e.Message } catch {}; & $addEv $e.TimeCreated ("Hardware error (WHEA " + $e.Id + ")") 'WHEA-Logger' $m }
    } catch { Write-TU "Could not read throttling records: $($_.Exception.Message)" 'DarkYellow' }
    if ($thrWorst -gt 100) { $thrWorst = $null }

    # ------------------------------------------------------------------
    # 3. Storage errors
    # ------------------------------------------------------------------
    $diskErr = New-Object System.Collections.Generic.List[object]
    try {
        $sev = Get-TURCEvents @{ LogName = 'System'; Id = 7, 51, 153, 129, 55, 98, 161; StartTime = $since } 3000
        foreach ($e in $sev) {
            $p = [string]$e.ProviderName; $ok = $false; $what = ''
            if ($p -eq 'disk' -and $e.Id -in 7, 51, 153) { $ok = $true; $what = @{ 7 = 'bad block on the drive'; 51 = 'error during a paging (read/write) operation'; 153 = 'read/write had to be retried' }[$e.Id] }
            elseif ($p -match '(?i)^(storahci|stornvme|iaStor\w*|amdsata|amd_sata|nvme\w*|stornvme)$' -and $e.Id -eq 129) { $ok = $true; $what = 'drive stopped responding and had to be reset' }
            elseif ($p -match '(?i)ntfs' -and $e.Id -eq 55) { $ok = $true; $what = 'file system corruption found' }
            elseif ($p -match '(?i)ntfs' -and $e.Id -eq 98 -and $e.Level -le 3) { $ok = $true; $what = 'volume needs a disk check (corruption)' }
            elseif ($p -eq 'volmgr' -and $e.Id -eq 161) { $ok = $true; $what = 'crash dump could not be written' }
            if (-not $ok) { continue }
            $diskErr.Add([pscustomobject]@{ Date = $e.TimeCreated; Provider = $p; Id = $e.Id; What = $what })
            $m = ''; try { $m = $e.Message } catch {}
            & $addEv $e.TimeCreated ("Storage error ($p $($e.Id))") $what $m
        }
    } catch {}
    $diskRecent = @($diskErr | Where-Object { $_.Date -ge $now.AddDays(-60) -and $_.Id -ne 161 })

    # ------------------------------------------------------------------
    # 4. Graphics driver resets
    # ------------------------------------------------------------------
    $tdr = @(); $lke = New-Object System.Collections.Generic.List[object]
    try {
        $tdr = @(Get-TURCEvents @{ LogName = 'System'; Id = 4101; StartTime = $since } 500 | Where-Object { $_.ProviderName -match '(?i)^display$' })
        foreach ($e in $tdr) { & $addEv $e.TimeCreated 'Graphics driver reset (Display 4101)' 'Display driver stopped responding and recovered' '' }
        $wer = Get-TURCEvents @{ LogName = 'Application'; ProviderName = 'Windows Error Reporting'; Id = 1001; StartTime = $since } 1500
        foreach ($e in $wer) {
            $x = ''; try { $x = $e.ToXml() } catch {}
            if ($x -notmatch 'LiveKernelEvent') { continue }
            $code = ''
            if ($x -match '<Data[^>]*>\s*(141|117|1a1|1a8|1b8|193)\s*</Data>') { $code = $Matches[1] }
            if ($code -eq '') { continue }
            $lke.Add([pscustomobject]@{ Date = $e.TimeCreated; Code = $code })
            & $addEv $e.TimeCreated ("LiveKernelEvent $code") 'Graphics/hardware hang recorded by Windows' ''
        }
    } catch {}

    # ------------------------------------------------------------------
    # 5. Change timeline (last 180 days)
    # ------------------------------------------------------------------
    $kbSeen = @{}
    # (a) Windows updates
    try {
        $wuJob = {
            $out = @()
            try {
                $s = New-Object -ComObject Microsoft.Update.Session
                $q = $s.CreateUpdateSearcher()
                $n = $q.GetTotalHistoryCount()
                if ($n -gt 400) { $n = 400 }
                if ($n -gt 0) {
                    foreach ($h in $q.QueryHistory(0, $n)) {
                        if (-not $h.Title) { continue }
                        $out += [pscustomobject]@{ Title = [string]$h.Title; Date = ([datetime]$h.Date).ToLocalTime(); Result = [int]$h.ResultCode; Op = [int]$h.Operation }
                    }
                }
            } catch {}
            $out
        }
        $hist = @(Invoke-WithTimeout $wuJob 1)
        $resTxt = @{ 1 = 'in progress'; 2 = 'installed'; 3 = 'installed with errors'; 4 = 'FAILED'; 5 = 'aborted' }
        foreach ($h in $hist) {
            if (-not $h -or -not $h.Title) { continue }
            $d = [datetime]$h.Date
            if ($d -lt $since) { continue }
            $kb = ''; if ($h.Title -match '(KB\d{6,8})') { $kb = $Matches[1] }
            $op = 'install'; if ($h.Op -eq 2) { $op = 'uninstall' }
            $r = $resTxt[[int]$h.Result]
            if ($h.Title -match '(?i)Security Intelligence Update|Definition Update|antimalware platform') { & $addEv $d 'Defender definitions (ignored)' $h.Title $r; continue }
            if ($kb) { $kbSeen[$kb] = $true }
            & $addChange $d 'Windows update' $h.Title ("$op $r $kb") $kb
        }
        foreach ($hf in @(Get-HotFix -ErrorAction SilentlyContinue)) {
            if (-not $hf.InstalledOn -or [datetime]$hf.InstalledOn -lt $since) { continue }
            if ($kbSeen.ContainsKey([string]$hf.HotFixID)) { continue }
            & $addChange ([datetime]$hf.InstalledOn) 'Windows update' ("$($hf.HotFixID) $($hf.Description)") 'from Get-HotFix' ([string]$hf.HotFixID)
        }
    } catch {}

    # (b) Driver installs
    $drvSeen = @{}
    try {
        $up = @(Get-TURCEvents @{ LogName = 'System'; Id = 20001, 20003; StartTime = $since } 500 | Where-Object { $_.ProviderName -match 'UserPnp' })
        foreach ($e in $up) {
            $d = Get-TURCEventData $e
            $drv = [string]$d['DriverFileName']; if (-not $drv) { $drv = [string]$d['DriverName'] }
            $dev = [string]$d['DeviceInstanceID']; if (-not $dev) { $dev = [string]$d['DeviceInstanceId'] }
            if (-not $drv) { $m = ''; try { $m = $e.Message } catch {}; if ($m -match 'driver (\S+)') { $drv = $Matches[1] }; if ($m -match 'Device Instance ID (\S+)') { $dev = $Matches[1] } }
            $k = "$drv|$($e.TimeCreated.ToString('yyyyMMdd'))"
            if ($drvSeen.ContainsKey($k)) { continue }; $drvSeen[$k] = $true
            & $addChange $e.TimeCreated 'Driver install' ("Driver $drv") ("device $dev (UserPnp $($e.Id))") $drv
        }
        $kp = Get-TURCEvents @{ LogName = 'Microsoft-Windows-Kernel-PnP/Configuration'; Id = 400; StartTime = $since } 1500
        foreach ($e in $kp) {
            $d = Get-TURCEventData $e
            $drv = [string]$d['DriverName']; $dev = [string]$d['DeviceInstanceId']
            $ver = [string]$d['DriverVersion']; $prov = [string]$d['DriverProvider']; $ddate = [string]$d['DriverDate']
            if (-not $drv) { continue }
            $k = "$drv|$ver"
            if ($drvSeen.ContainsKey($k)) { continue }; $drvSeen[$k] = $true
            & $addChange $e.TimeCreated 'Driver configured' ("$drv $ver ($prov)") ("device $dev, driver date $ddate, inbox $($d['DriverInbox'])") $drv
        }
        # 410 repeats at every boot: only report devices whose FIRST start in the log is well after the log begins (new hardware/driver)
        $k410 = Get-TURCEvents @{ LogName = 'Microsoft-Windows-Kernel-PnP/Configuration'; Id = 410; StartTime = $since } 3000
        if ($k410.Count -gt 0) {
            $oldest = ($k410 | Sort-Object TimeCreated | Select-Object -First 1).TimeCreated
            $firstStart = @{}
            foreach ($e in $k410) {
                $d = Get-TURCEventData $e
                $dev = [string]$d['DeviceInstanceId']; if (-not $dev) { continue }
                if (-not $firstStart.ContainsKey($dev) -or $e.TimeCreated -lt $firstStart[$dev].Date) { $firstStart[$dev] = [pscustomobject]@{ Date = $e.TimeCreated; Drv = [string]$d['DriverName'] } }
            }
            foreach ($dev in $firstStart.Keys) {
                $f = $firstStart[$dev]
                if ($f.Date -gt $oldest.AddDays(14) -and $dev -notmatch '(?i)^SWD\\|^USB\\VID_.*\\[0-9A-F]{8}|STORAGE\\VOLUME') {
                    & $addChange $f.Date 'New device first started' ("$($f.Drv)") ("device $dev (Kernel-PnP 410)") $f.Drv
                }
            }
        }
        # setupapi.dev.log, last 2 MB
        $sa = Join-Path $env:windir 'INF\setupapi.dev.log'
        if (Test-Path -LiteralPath $sa) {
            $fs = $null
            try {
                $fs = New-Object IO.FileStream($sa, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                $len = [int64]2MB; if ($fs.Length -lt $len) { $len = $fs.Length }
                [void]$fs.Seek(-$len, [IO.SeekOrigin]::End)
                $buf = New-Object byte[] $len
                $read = $fs.Read($buf, 0, [int]$len)
                $txt = [Text.Encoding]::ASCII.GetString($buf, 0, $read)
                $hdr = $null
                foreach ($ln in ($txt -split "`r?`n")) {
                    if ($ln -match '^>>>\s+\[(Device Install.*|Setup Import Driver Package.*|Install Driver Updates.*)\]') { $hdr = $Matches[1]; continue }
                    if ($hdr -and $ln -match '^>>>\s+Section start (\d{4})/(\d{2})/(\d{2}) (\d{2}):(\d{2}):(\d{2})') {
                        try {
                            $dt = New-Object DateTime -ArgumentList @([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], [int]$Matches[4], [int]$Matches[5], [int]$Matches[6])
                            if ($dt -ge $since) {
                                $k = "$hdr|$($dt.ToString('yyyyMMdd'))"
                                if (-not $drvSeen.ContainsKey($k)) {
                                    $drvSeen[$k] = $true
                                    $inf = ''; if ($hdr -match '([\w\-\.]+\.inf)') { $inf = $Matches[1] }
                                    & $addChange $dt 'Driver setup (setupapi)' $hdr 'setupapi.dev.log' $inf
                                }
                            }
                        } catch {}
                        $hdr = $null
                    }
                }
            } catch {} finally { if ($fs) { $fs.Close() } }
        }
    } catch {}

    # (c) Programs installed
    $progs = @()
    try {
        $progs = @(Get-InstalledPrograms)
        $pSeen = @{}
        foreach ($p in $progs) {
            $idt = [string]$p.InstallDate
            if ($idt -notmatch '^\d{8}$') { continue }
            $dt = $null
            try { $dt = [datetime]::ParseExact($idt, 'yyyyMMdd', [Globalization.CultureInfo]::InvariantCulture) } catch { continue }
            if ($dt -lt $since -or $dt -gt $now.AddDays(1)) { continue }
            $pSeen[([string]$p.DisplayName).ToLower()] = $true
            & $addChange $dt 'Program installed/updated' ([string]$p.DisplayName) ("version $($p.DisplayVersion), by $($p.Publisher), in $($p.InstallLocation)") ([string]$p.InstallLocation)
        }
        $msi = @(Get-TURCEvents @{ LogName = 'Application'; Id = 11707, 1033; StartTime = $since } 600 | Where-Object { $_.ProviderName -eq 'MsiInstaller' })
        foreach ($e in $msi) {
            $m = ''; try { $m = [string]$e.Message } catch {}
            $pn = ''
            if ($m -match 'Product Name:\s*(.+?)\.\s*Product Version:\s*([^\.\s]+[^\s]*)') { $pn = $Matches[1] }
            elseif ($m -match 'Product:\s*(.+?)\s*--') { $pn = $Matches[1] }
            if (-not $pn) { continue }
            $k = "msi|$($pn.ToLower())|$($e.TimeCreated.ToString('yyyyMMdd'))"
            if ($pSeen.ContainsKey($k)) { continue }; $pSeen[$k] = $true
            & $addChange $e.TimeCreated 'Program installed (MSI)' $pn ("MsiInstaller $($e.Id)") ''
        }
    } catch {}

    # (d) New services
    try {
        $svc = @(Get-TURCEvents @{ LogName = 'System'; ProviderName = 'Service Control Manager'; Id = 7045; StartTime = $since } 400)
        foreach ($e in $svc) {
            $d = Get-TURCEventData $e
            & $addChange $e.TimeCreated 'New service' ([string]$d['ServiceName']) ("$($d['ImagePath']) start=$($d['StartType']) account=$($d['AccountName'])") ([string]$d['ImagePath'])
        }
    } catch {}

    # (e) Scheduled tasks
    $susTasks = New-Object System.Collections.Generic.List[object]
    try {
        $tr = Get-TURCEvents @{ LogName = 'Microsoft-Windows-TaskScheduler/Operational'; Id = 106; StartTime = $since } 400
        foreach ($e in $tr) {
            $d = Get-TURCEventData $e
            $tn = [string]$d['TaskName']
            if ($tn -match '^\\Microsoft\\') { continue }
            & $addChange $e.TimeCreated 'Scheduled task registered' $tn ("user $($d['UserContext'])") $tn
        }
        if (-not (& $overBudget)) {
            foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
                $acts = @($t.Actions | Where-Object { $_.Execute } | ForEach-Object { [Environment]::ExpandEnvironmentVariables(([string]$_.Execute).Trim('"')) })
                $actTxt = ($acts -join '; ')
                $regDate = $null
                if ($t.Date) { try { $regDate = [datetime]::Parse([string]$t.Date, [Globalization.CultureInfo]::InvariantCulture) } catch {} }
                $sus = $false
                foreach ($a in $acts) {
                    if ($a -match '(?i)\\AppData\\|\\Temp\\|\\Users\\Public\\' -or $a -match '(?i)^[a-z]:\\ProgramData\\[^\\]+$') { $sus = $true }
                }
                $full = "$($t.TaskPath)$($t.TaskName)"
                if ($sus) {
                    $exe = ''; foreach ($a in $acts) { if ($a -match '(?i)\.(exe|scr|com|bat|cmd|vbs|js|ps1)$') { $exe = $a; break } }
                    $sig = 'n/a'
                    if ($exe -and (Test-Path -LiteralPath $exe)) { try { $sig = [string](Get-AuthenticodeSignature -LiteralPath $exe -ErrorAction Stop).Status } catch {} }
                    elseif ($exe) { $sig = 'file missing' }
                    $susTasks.Add([pscustomobject]@{ Task = $t; Name = $full; Exe = $exe; Sig = $sig; Date = $regDate; State = [string]$t.State })
                    & $addEv $regDate 'Suspicious scheduled task' $full ("runs $actTxt; signature $sig; state $($t.State)")
                }
                if ($regDate -and $regDate -ge $since -and $regDate -le $now.AddDays(1) -and $t.TaskPath -notmatch '^\\Microsoft\\') {
                    & $addChange $regDate 'Scheduled task created' $full ("runs $actTxt") $actTxt
                }
            }
        }
    } catch {}

    # (f) Reliability Monitor
    $relByMonth = @{}; $relByProd = @{}
    try {
        if (-not (& $overBudget)) {
            $dmtf = [Management.ManagementDateTimeConverter]::ToDmtfDateTime($since)
            $recs = @(Get-CimInstance -ClassName Win32_ReliabilityRecords -Filter "TimeGenerated >= '$dmtf'" -OperationTimeoutSec 60 -ErrorAction SilentlyContinue)
            foreach ($r in $recs) {
                $src = [string]$r.SourceName; $id = [int]$r.EventIdentifier
                $type = ''
                if ($src -eq 'Application Error' -and $id -eq 1000) { $type = 'crash' }
                elseif ($src -eq 'Application Hang' -and $id -eq 1002) { $type = 'hang' }
                elseif ($src -eq 'MsiInstaller' -and $id -eq 11708) { $type = 'failed install' }
                elseif ($src -match 'WindowsUpdateClient' -and $id -eq 20) { $type = 'failed update' }
                elseif ($src -eq 'EventLog' -and $id -eq 6008) { $type = 'unexpected shutdown' }
                elseif ($src -match 'Windows Error Reporting' -and [string]$r.Message -match 'LiveKernelEvent') { $type = 'hardware/driver hang' }
                if (-not $type) { continue }
                $dt = $r.TimeGenerated
                if ($dt -isnot [datetime]) { try { $dt = [Management.ManagementDateTimeConverter]::ToDateTime([string]$r.TimeGenerated) } catch { continue } }
                $mk = $dt.ToString('yyyy-MM')
                if (-not $relByMonth.ContainsKey($mk)) { $relByMonth[$mk] = 0 }
                $relByMonth[$mk]++
                $prod = [string]$r.ProductName; if (-not $prod) { $prod = $src }
                $pk = "$type|$prod"
                if (-not $relByProd.ContainsKey($pk)) { $relByProd[$pk] = [pscustomobject]@{ Type = $type; Product = (Get-TURCShort $prod 50); Count = 0; First = $dt } }
                $relByProd[$pk].Count++
                if ($dt -lt $relByProd[$pk].First) { $relByProd[$pk].First = $dt }
                & $addEv $dt ("Reliability: $type") $prod ([string]$r.Message)
            }
        } else { $notes.Add('Reliability Monitor skipped (time limit).') }
    } catch {}

    # (g) Windows feature upgrade
    $osUpgrade = $null
    try {
        $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $osInst = ([datetime]'1970-01-01').AddSeconds([double]$cv.InstallDate).ToLocalTime()
        $curVer = [string]$cv.DisplayVersion; if (-not $curVer) { $curVer = [string]$cv.ReleaseId }
        $prevVer = ''; $prevBuild = ''
        foreach ($k in @(Get-ChildItem 'HKLM:\SYSTEM\Setup' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like 'Source OS*' })) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            $v = [string]$p.DisplayVersion; if (-not $v) { $v = [string]$p.ReleaseId }
            $kd = $null
            if ($k.PSChildName -match 'Updated on (\d+)/(\d+)/(\d+) (\d+):(\d+):(\d+)') {
                try { $kd = New-Object DateTime -ArgumentList @([int]$Matches[3], [int]$Matches[1], [int]$Matches[2], [int]$Matches[4], [int]$Matches[5], [int]$Matches[6]) } catch {}
            }
            & $addEv $kd 'Previous Windows version' ("$($p.ProductName) $v build $($p.CurrentBuild)") $k.PSChildName
            if ($kd -and [math]::Abs(($kd - $osInst).TotalDays) -lt 3) { $prevVer = $v; $prevBuild = [string]$p.CurrentBuild }
        }
        & $addEv $osInst 'Current Windows installed' ("$($cv.ProductName) $curVer build $($cv.CurrentBuild).$($cv.UBR)") 'CurrentVersion\InstallDate'
        if ($osInst -ge $since) {
            $from = ''; if ($prevVer) { $from = " (upgraded from $prevVer build $prevBuild)" }
            $osUpgrade = [pscustomobject]@{ Date = $osInst; To = $curVer; From = $prevVer }
            & $addChange $osInst 'Windows feature upgrade' ("Windows $curVer installed$from") ("build $($cv.CurrentBuild)") 'windows feature upgrade'
        }
    } catch {}

    # ------------------------------------------------------------------
    # 6. Correlate: change point
    # ------------------------------------------------------------------
    $monthRows = @()
    foreach ($mk in $months) {
        $bAvg = $null; $bN = 0
        if ($bootByMonth.ContainsKey($mk)) { $bN = $bootByMonth[$mk].Count; $bAvg = [math]::Round((($bootByMonth[$mk] | Measure-Object -Average).Average), 1) }
        $sAvg = $null; if ($shutByMonth.ContainsKey($mk)) { $sAvg = [math]::Round((($shutByMonth[$mk] | Measure-Object -Average).Average), 1) }
        $rN = 0; if ($relByMonth.ContainsKey($mk)) { $rN = $relByMonth[$mk] }
        $tN = 0; if ($thrByMonth.ContainsKey($mk)) { $tN = $thrByMonth[$mk] }
        $dN = @($diskErr | Where-Object { $_.Date.ToString('yyyy-MM') -eq $mk }).Count
        $gN = @($tdr | Where-Object { $_.TimeCreated.ToString('yyyy-MM') -eq $mk }).Count + @($lke | Where-Object { $_.Date.ToString('yyyy-MM') -eq $mk }).Count
        $monthRows += [pscustomobject]@{ Month = $mk; BootAvg = $bAvg; Boots = $bN; ShutAvg = $sAvg; Problems = $rN; Throttle = $tN; Disk = $dN; Gpu = $gN }
    }
    $cpDate = $null; $cpWhy = ''; $cpSource = ''
    try {
        $prev = @()
        foreach ($r in $monthRows) {
            if ($r.BootAvg -ne $null) {
                $med = Get-TURCMedian $prev
                if ($med -ne $null -and $prev.Count -ge 1 -and $r.BootAvg -gt 1.5 * $med) {
                    $thr = 1.5 * $med
                    $first = $boots | Where-Object { $_.Date.ToString('yyyy-MM') -eq $r.Month -and $_.Sec -gt $thr } | Sort-Object Date | Select-Object -First 1
                    if ($first) { $cpDate = $first.Date } else { $cpDate = [datetime]::ParseExact($r.Month + '-01', 'yyyy-MM-dd', $null) }
                    $cpWhy = ("average start-up time jumped to {0} s in {1} (earlier months: about {2:N1} s); first slow start recorded {3}" -f $r.BootAvg, $r.Month, $med, $cpDate.ToString('yyyy-MM-dd'))
                    $cpSource = 'boot'
                    break
                }
                $prev += $r.BootAvg
            }
        }
        if (-not $cpDate) {
            $prevR = @()
            foreach ($r in $monthRows) {
                if ($prevR.Count -ge 1) {
                    $avgPrev = ($prevR | Measure-Object -Average).Average
                    if ($r.Problems -ge 5 -and $r.Problems -ge 2 * [math]::Max($avgPrev, 1)) {
                        $cpDate = [datetime]::ParseExact($r.Month + '-01', 'yyyy-MM-dd', $null).AddDays(14)
                        $cpWhy = ("crashes/hangs/failures jumped to {0} in {1} (earlier months averaged {2:N1})" -f $r.Problems, $r.Month, $avgPrev)
                        $cpSource = 'reliability'
                        break
                    }
                }
                $prevR += $r.Problems
            }
        }
    } catch {}
    if (-not $cpDate) {
        $cpDate = $now.AddDays(-60)
        $cpWhy = 'Windows'' records do not show a clear jump. Using the owner''s report ("about 2 months ago") as the centre of the search - this date is NOT proven by records.'
        $cpSource = 'owner'
    }
    & $addEv $cpDate 'Change point' 'When it got slow' $cpWhy
    $winFrom = $cpDate.AddDays(-21); $winTo = $cpDate.AddDays(21)
    $inWindow = @($changes | Where-Object { $_.Date -ge $winFrom -and $_.Date -le $winTo } | Sort-Object Date)

    # Prime suspects: in window AND (boot-degradation culprit OR top live consumer)
    $live = @()
    if ($TU_Info.ContainsKey('LiveTopProcesses') -and $TU_Info.LiveTopProcesses) {
        foreach ($lp in @($TU_Info.LiveTopProcesses)) { if ($lp -and $lp.Name) { $live += [pscustomobject]@{ Name = [string]$lp.Name; Path = [string]$lp.Path; Detail = ("CPU {0}%, disk {1} MB/s, RAM {2} MB" -f $lp.CpuPct, $lp.DiskMBs, $lp.MemMB) } } }
    }
    if ($TU_Info.TopProcesses) {
        foreach ($tp in @($TU_Info.TopProcesses)) { $s = [string]$tp; if ($s -match '^([^\s\(]+)') { $live += [pscustomobject]@{ Name = $Matches[1]; Path = ''; Detail = (Get-TURCShort $s 80) } } }
    }
    $suspects = New-Object System.Collections.Generic.List[object]
    foreach ($ch in $inWindow) {
        $why = @()
        $chTok = Get-TURCTokens ("$($ch.Item)")
        foreach ($c in $topCulprits + @($culprits.Values | Where-Object { $_.Count -ge 2 })) {
            if (-not $c) { continue }
            $cb = Get-TURCExeBase $c.FileName; if (-not $cb) { $cb = Get-TURCExeBase $c.Path }
            $hit = $false
            if ($cb.Length -ge 4 -and ($ch.Match -match [regex]::Escape($cb))) { $hit = $true }
            elseif ($ch.Exe.Length -ge 4 -and ("$($c.Name) $($c.Path) $($c.FileName)".ToLower() -match [regex]::Escape($ch.Exe))) { $hit = $true }
            elseif ($c.Path -and $ch.Kind -like 'Program*' -and $ch.Detail -match 'in ([A-Za-z]:\\.+)$') { $loc = $Matches[1].TrimEnd('\'); if ($loc.Length -gt 6 -and $c.Path.StartsWith($loc, [StringComparison]::OrdinalIgnoreCase)) { $hit = $true } }
            if (-not $hit) {
                $cTok = Get-TURCTokens $c.Name
                foreach ($t in $chTok) { if ($cTok -contains $t -and $t.Length -ge 5) { $hit = $true; break } }
            }
            if ($hit) { $why += ("Windows recorded '{0}' slowing {1} {2} times (total {3:N0} s, first {4})" -f $c.Name, ($c.Phases -join '/'), $c.Count, $c.DegSec, $c.First.ToString('yyyy-MM-dd')) }
        }
        foreach ($l in $live) {
            $lb = Get-TURCExeBase $l.Name; if (-not $lb) { $lb = ([string]$l.Name).ToLower() }
            if ($lb.Length -ge 4 -and $ch.Match -match [regex]::Escape($lb)) { $why += ("it is one of the heaviest programs running right now: {0} ({1})" -f $l.Name, $l.Detail) }
        }
        if ($why.Count -gt 0) {
            $suspects.Add([pscustomobject]@{ Change = $ch; Why = (@($why | Select-Object -Unique) -join '; ') })
            & $addEv $ch.Date 'PRIME SUSPECT' $ch.Item (@($why | Select-Object -Unique) -join '; ')
        }
    }

    # ------------------------------------------------------------------
    # 7. Automatic safe fixes
    # ------------------------------------------------------------------
    $sa = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
    $offBytes = [byte[]](3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    $targets = New-Object System.Collections.Generic.List[object]
    foreach ($s in $suspects) { $targets.Add([pscustomobject]@{ Name = $s.Change.Item; Exe = $s.Change.Exe; Path = (Get-TURCExePath ($s.Change.Detail -replace '^.*?([A-Za-z]:\\\S+\.exe).*$', '$1')); Reason = "PRIME SUSPECT: $($s.Why)" }) }
    foreach ($c in @($topCulprits | Where-Object { $_.Kind -in 'app', 'service' -and ($_.DegSec -ge 10 -or $_.Count -ge 3) } | Select-Object -First 5)) {
        $b = Get-TURCExeBase $c.FileName; if (-not $b) { $b = Get-TURCExeBase $c.Path }
        $targets.Add([pscustomobject]@{ Name = $c.Name; Exe = $b; Path = $c.Path; Reason = ("Windows recorded it slowing start-up {0} times, {1:N0} s in total" -f $c.Count, $c.DegSec) })
    }
    $done = @{}
    try {
        $startupItems = @()
        foreach ($src in @(
            @{ Run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKCU:\$sa\Run"; Bk = "HKCU\$sa" },
            @{ Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run"; Bk = "HKLM\$sa" },
            @{ Run = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run32"; Bk = "HKLM\$sa" })) {
            try { $key = Get-Item -LiteralPath $src.Run -ErrorAction Stop } catch { continue }
            foreach ($n in $key.GetValueNames()) { if ($n) { $cmd = [string]$key.GetValue($n); $startupItems += [pscustomobject]@{ Name = $n; Cmd = $cmd; Exe = (Get-TURCExeBase $cmd); Path = (Get-TURCExePath $cmd); Appr = $src.Appr; Bk = $src.Bk } } }
        }
        $shell = $null; try { $shell = New-Object -ComObject WScript.Shell } catch {}
        foreach ($f in @(@{ Dir = [Environment]::GetFolderPath('Startup'); Appr = "HKCU:\$sa\StartupFolder"; Bk = "HKCU\$sa" }, @{ Dir = [Environment]::GetFolderPath('CommonStartup'); Appr = "HKLM:\$sa\StartupFolder"; Bk = "HKLM\$sa" })) {
            if (-not $f.Dir -or -not (Test-Path -LiteralPath $f.Dir)) { continue }
            foreach ($file in @(Get-ChildItem -LiteralPath $f.Dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })) {
                $tgt = $file.FullName; if ($shell -and $file.Extension -eq '.lnk') { try { $tgt = $shell.CreateShortcut($file.FullName).TargetPath } catch {} }
                $startupItems += [pscustomobject]@{ Name = $file.Name; Cmd = $tgt; Exe = (Get-TURCExeBase $tgt); Path = $tgt; Appr = $f.Appr; Bk = $f.Bk }
            }
        }
        $services = @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue)
        foreach ($t in $targets) {
            if (-not $t.Exe -or $t.Exe.Length -lt 3 -or $done.ContainsKey($t.Exe)) { continue }
            $done[$t.Exe] = $true
            foreach ($si in @($startupItems | Where-Object { $_.Exe -eq $t.Exe })) {
                if (-not (Test-TURCSafeToTouch "$($si.Name) $($t.Name)" $si.Path)) { $notes.Add("Left startup item '$($si.Name)' alone (Microsoft, driver utility or security software)."); continue }
                $enabled = $true
                try { $v = (Get-ItemProperty -Path $si.Appr -Name $si.Name -ErrorAction Stop).($si.Name); if ($v -is [byte[]] -and $v.Length -gt 0 -and ($v[0] -band 1)) { $enabled = $false } } catch {}
                if (-not $enabled) { continue }
                Backup-RegKey $si.Bk
                Set-Reg $si.Appr $si.Name $offBytes 'Binary'
                $msg = "Stopped '$($si.Name)' from starting with Windows ($($t.Reason))."
                $fixed.Add($msg); Add-Action $msg
                Add-Undo "To turn '$($si.Name)' back on at start-up: Task Manager > Startup apps > right-click '$($si.Name)' > Enable."
                & $addEv $now 'Fix: startup disabled' $si.Name $t.Reason
            }
            foreach ($sv in @($services | Where-Object { (Get-TURCExeBase ([string]$_.PathName)) -eq $t.Exe -and $_.StartMode -eq 'Auto' })) {
                if (-not (Test-TURCSafeToTouch "$($sv.Name) $($sv.DisplayName) $($t.Name)" (Get-TURCExePath ([string]$sv.PathName)))) { $notes.Add("Left service '$($sv.DisplayName)' alone (Microsoft, driver or security software)."); continue }
                try {
                    Backup-RegKey "HKLM\SYSTEM\CurrentControlSet\Services\$($sv.Name)"
                    Set-Service -Name $sv.Name -StartupType Manual -ErrorAction Stop
                    $msg = "Set service '$($sv.DisplayName)' to start only when needed (was Automatic) - $($t.Reason)."
                    $fixed.Add($msg); Add-Action $msg
                    Add-Undo "Service '$($sv.DisplayName)' was Automatic. To undo: open services.msc, double-click it, Startup type = Automatic. Or run as admin: sc config `"$($sv.Name)`" start= auto"
                    & $addEv $now 'Fix: service set to Manual' $sv.Name "old StartMode Auto; $($t.Reason)"
                } catch { $notes.Add("Could not change service '$($sv.Name)': $($_.Exception.Message)") }
            }
        }
        # Suspicious unsigned scheduled tasks (AppData/Temp/ProgramData root) that are new or linked to evidence
        $scans = 0
        foreach ($st in $susTasks) {
            if ($st.Sig -eq 'Valid' -or $st.Sig -eq 'n/a' -or $st.Sig -eq 'file missing') { continue }
            if ($st.State -eq 'Disabled') { continue }
            $linked = ($st.Date -and $st.Date -ge $since) -or ($targets | Where-Object { $_.Exe -and $_.Exe -eq (Get-TURCExeBase $st.Exe) })
            if (-not $linked) { continue }
            if (-not (Test-TURCSafeToTouch $st.Name $st.Exe)) { continue }
            try {
                $xmlFile = Join-Path $TU_Backup (("task_" + ($st.Name -replace '[\\/:*?"<>| ]', '_')) + '.xml')
                try { Export-ScheduledTask -TaskName $st.Task.TaskName -TaskPath $st.Task.TaskPath -ErrorAction Stop | Out-File -FilePath $xmlFile -Encoding Unicode } catch {}
                Disable-ScheduledTask -TaskName $st.Task.TaskName -TaskPath $st.Task.TaskPath -ErrorAction Stop | Out-Null
                $msg = "Turned off suspicious scheduled task '$($st.Name)' (runs unsigned program $($st.Exe) from a temporary/user folder)."
                $fixed.Add($msg); Add-Action $msg
                Add-Undo "To turn task '$($st.Name)' back on: Task Scheduler > find it > right-click > Enable (backup: $xmlFile)."
                & $addEv $now 'Fix: task disabled' $st.Name "unsigned ($($st.Sig)) $($st.Exe)"
            } catch { $notes.Add("Could not disable task '$($st.Name)': $($_.Exception.Message)") }
            $mp = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
            if ($scans -lt 3 -and (Test-Path -LiteralPath $mp) -and (Test-Path -LiteralPath $st.Exe)) {
                $scans++
                $rc = Invoke-Exe $mp ("-Scan -ScanType 3 -File `"" + $st.Exe + "`"") 10
                $res = 'no threat found'; if ($rc -eq 2) { $res = 'THREAT FOUND and handled by Microsoft Defender' } elseif ($rc -ne 0) { $res = "scan result code $rc" }
                $fixed.Add("Microsoft Defender scanned $($st.Exe): $res.")
                & $addEv $now 'Defender scan' $st.Exe $res
                if ($rc -eq 2) { Add-Finding "Microsoft Defender found a threat in $($st.Exe) (run by scheduled task '$($st.Name)'). It was handled; run a full scan in Windows Security to be sure." }
            }
        }
    } catch { Write-TU "Automatic fixes stopped early: $($_.Exception.Message)" 'DarkYellow' }

    # ------------------------------------------------------------------
    # Evidence-based bottleneck entries
    # ------------------------------------------------------------------
    try {
        if ($diskRecent.Count -gt 0) {
            $byType = ($diskRecent | Group-Object What | ForEach-Object { "$($_.Count)x $($_.Name)" }) -join ', '
            $bnNew.Add(@{ Score = 100; Title = 'The drive is having read/write errors';
                Explain = ("PROOF: Windows logged {0} drive errors in the last 60 days ({1}); first {2}, last {3}. Every error makes Windows wait and retry, which freezes games and the browser, and it usually gets worse until the drive fails." -f $diskRecent.Count, $byType, ($diskRecent | Sort-Object Date | Select-Object -First 1).Date.ToString('yyyy-MM-dd'), ($diskRecent | Sort-Object Date | Select-Object -Last 1).Date.ToString('yyyy-MM-dd'));
                Fix = 'Back up photos, documents and game saves NOW (OneDrive or a USB drive), then replace the drive with a new SSD and reinstall/clone Windows.'; Cost = '$30-60 for a new SSD' })
        }
        $wTxt = 'speed level not stated in the log'; if ($thrWorst -ne $null) { $wTxt = "down to $thrWorst% speed" }
        if ($thr30 -gt 0 -and (($thrWorst -ne $null -and $thrWorst -lt 70) -or ($thrWorst -eq $null -and $thrSec30 -ge 600))) {
            $bnNew.Add(@{ Score = 90; Title = 'The processor is being slowed down by the laptop itself';
                Explain = ("PROOF: Windows recorded the CPU being slowed by firmware {0} times in the last 30 days ({1}, about {2:N0} minutes in total; {3} times in 6 months). This is the laptop's own firmware (BIOS) limiting speed - usually heat, a weak/wrong charger or a worn battery." -f $thr30, $wTxt, ($thrSec30 / 60), $thr180);
                Fix = 'Clean the fans/vents (compressed air), use the original charger, set Power mode to Best performance, update the BIOS from the laptop maker''s site, and check the battery report.'; Cost = 'Free - $20' })
        }
        $topS = @($suspects | Select-Object -First 3)
        foreach ($s in $topS) {
            $ch = $s.Change
            $fx = 'It has been limited automatically where safe (see WHAT WE FIXED). If still slow, uninstall it in Settings > Apps > Installed apps.'
            if ($ch.Kind -eq 'Windows update') { $fx = "Settings > Windows Update > Update history > Uninstall updates > pick $($ch.Detail -replace '^.*(KB\d+).*$','$1') (installed $($ch.Date.ToString('yyyy-MM-dd'))) > Uninstall, then restart and test." }
            elseif ($ch.Kind -like 'Driver*' -or $ch.Kind -like 'New device*') { $fx = "Device Manager > find the device using '$($ch.Item)' > Properties > Driver > Roll Back Driver (installed $($ch.Date.ToString('yyyy-MM-dd'))), or install the laptop maker's version." }
            elseif ($ch.Kind -eq 'Windows feature upgrade') { $fx = 'Install the latest drivers (graphics, chipset) from the laptop maker for this Windows version. Going back to the old version is only possible within 10 days (Settings > System > Recovery).' }
            $bnNew.Add(@{ Score = 80; Title = ("Prime suspect: {0} ({1} on {2})" -f $ch.Item, $ch.Kind.ToLower(), $ch.Date.ToString('yyyy-MM-dd'));
                Explain = ("PROOF: it changed within 3 weeks of when the slowdown started ({0}) AND {1}." -f $cpDate.ToString('yyyy-MM-dd'), $s.Why); Fix = $fx; Cost = 'Free' })
        }
        $bigC = @($topCulprits | Where-Object { $_.DegSec -ge 20 } | Select-Object -First 2)
        foreach ($c in $bigC) {
            if (@($topS | Where-Object { $_.Why -match [regex]::Escape($c.Name) }).Count -gt 0) { continue }
            $fx = 'If it is a program you do not need, uninstall it in Settings > Apps > Installed apps; if it is needed, update it from its maker.'
            if ($c.Kind -eq 'driver' -or $c.Kind -eq 'device') { $fx = "Update this driver from the laptop maker's support page (or Device Manager > Roll Back Driver if it started after a driver update)." }
            $bnNew.Add(@{ Score = 60; Title = ("Windows names '{0}' as slowing the laptop" -f $c.Name);
                Explain = ("PROOF: Windows' own performance monitor blamed this {0} {1} times since {2}, adding about {3:N0} seconds of delay in total ({4})." -f $c.Kind, $c.Count, $c.First.ToString('yyyy-MM-dd'), $c.DegSec, ($c.Phases -join '/')); Fix = $fx; Cost = 'Free' })
        }
        $gpuN = $tdr.Count + $lke.Count
        $gpu30 = @($tdr | Where-Object { $_.TimeCreated -ge $since30 }).Count + @($lke | Where-Object { $_.Date -ge $since30 }).Count
        if ($gpu30 -ge 2) {
            $bnNew.Add(@{ Score = 70; Title = 'The graphics driver keeps crashing and restarting';
                Explain = ("PROOF: Windows recorded {0} graphics driver resets/hangs in the last 30 days ({1} in 6 months). Each one freezes the screen and games stutter or crash." -f $gpu30, $gpuN);
                Fix = 'Install the newest graphics driver from the laptop maker or Intel/AMD/NVIDIA (or Device Manager > Display adapters > Roll Back Driver if it started after an update).'; Cost = 'Free' })
        }
        if ($osUpgrade -and $osUpgrade.Date -ge $winFrom -and $osUpgrade.Date -le $winTo -and @($topS | Where-Object { $_.Change.Kind -eq 'Windows feature upgrade' }).Count -eq 0) {
            $bnNew.Add(@{ Score = 55; Title = ("Windows was upgraded to version {0} right when it got slow" -f $osUpgrade.To);
                Explain = ("PROOF: the current Windows version was installed on {0} (from {1}); the slowdown started around {2}. Big version upgrades often need new drivers." -f $osUpgrade.Date.ToString('yyyy-MM-dd'), $(if ($osUpgrade.From) { $osUpgrade.From } else { 'an older version' }), $cpDate.ToString('yyyy-MM-dd'));
                Fix = 'Install the latest chipset, graphics and storage drivers from the laptop maker''s support page for this Windows version.'; Cost = 'Free' })
        }
        if ($whea.Count -gt 0) {
            $bnNew.Add(@{ Score = 65; Title = 'Windows recorded hardware errors';
                Explain = ("PROOF: {0} WHEA hardware error reports in 6 months (last {1}). These come from the processor, memory or PCIe devices reporting faults." -f $whea.Count, ($whea | Sort-Object TimeCreated | Select-Object -Last 1).TimeCreated.ToString('yyyy-MM-dd'));
                Fix = 'Update the BIOS and chipset drivers; run Windows Memory Diagnostic (search for it in Start). If errors continue, get the laptop checked.'; Cost = 'Free' })
        }
    } catch {}

    # ------------------------------------------------------------------
    # 8. Report text, bottlenecks, CSV
    # ------------------------------------------------------------------
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('ROOT-CAUSE INVESTIGATION (from Windows'' own records, last 6 months)')
    $L.Add('')
    $L.Add('WHEN DID IT GET SLOW?')
    $L.Add('  Month    Start-up avg  (starts)  Shutdown  Crashes/hangs  Throttle  Disk errs  GPU resets')
    foreach ($r in $monthRows) {
        $b = '   -   '; if ($r.BootAvg -ne $null) { $b = ("{0,6:N1} s" -f $r.BootAvg) }
        $s = '   -  '; if ($r.ShutAvg -ne $null) { $s = ("{0,5:N1} s" -f $r.ShutAvg) }
        $L.Add(("  {0}  {1}     ({2,3})    {3}  {4,8}       {5,6}    {6,6}     {7,6}" -f $r.Month, $b, $r.Boots, $s, $r.Problems, $r.Throttle, $r.Disk, $r.Gpu))
    }
    if (-not $perfLogOk) { $L.Add('  (Windows'' start-up timing log is empty or turned off on this PC, so start-up times are not available.)') }
    $L.Add('  Change point: ' + $cpWhy)
    $L.Add('')
    $L.Add(("WHAT CHANGED AROUND THEN ({0} to {1})" -f $winFrom.ToString('yyyy-MM-dd'), $winTo.ToString('yyyy-MM-dd')))
    if ($inWindow.Count -eq 0) { $L.Add('  Nothing recorded in this window.') }
    $shown = 0
    $ordered = @($inWindow | Sort-Object @{ Expression = { $n = $_; if (@($suspects | Where-Object { $_.Change -eq $n }).Count) { 0 } else { 1 } } }, Date)
    foreach ($c in $ordered) {
        if ($shown -ge 30) { $L.Add(("  ... and {0} more (see evidence-timeline.csv)" -f ($ordered.Count - $shown))); break }
        $sp = @($suspects | Where-Object { $_.Change -eq $c } | Select-Object -First 1)
        $tag = ''; if ($sp.Count) { $tag = 'PRIME SUSPECT: ' }
        $L.Add(("  {0}  {1}{2}: {3}" -f $c.Date.ToString('yyyy-MM-dd'), $tag, $c.Kind, (Get-TURCShort $c.Item 70)))
        if ($sp.Count) { $L.Add('      evidence: ' + (Get-TURCShort $sp[0].Why 160)) }
        $shown++
    }
    $L.Add(("  (Total changes recorded in 6 months: {0}. Full list with raw evidence: {1})" -f $changes.Count, (Join-Path $TU_Root 'evidence-timeline.csv')))
    $L.Add('')
    $L.Add('WINDOWS SLOWDOWN RECORDS (programs/drivers Windows itself blamed for slow start-up/shutdown/resume)')
    if ($topCulprits.Count -eq 0) { $L.Add('  None recorded.') }
    foreach ($c in @($topCulprits | Select-Object -First 8)) {
        $L.Add(("  {0,-34} {1,-7} {2,3}x  {3,6:N0} s total  first {4}  ({5})" -f (Get-TURCShort $c.Name 34), $c.Kind, $c.Count, $c.DegSec, $c.First.ToString('yyyy-MM-dd'), ($c.Phases -join '/')))
    }
    $topRel = @($relByProd.Values | Sort-Object Count -Descending | Select-Object -First 5)
    if ($topRel.Count) {
        $L.Add('  Most frequent problems in Reliability Monitor:')
        foreach ($r in $topRel) { $L.Add(("    {0,3}x {1} - {2} (first {3})" -f $r.Count, $r.Type, $r.Product, $r.First.ToString('yyyy-MM-dd'))) }
    }
    $L.Add('')
    $L.Add('HARDWARE EVIDENCE')
    if ($thr30 -gt 0) {
        $w = 'speed level not stated'; if ($thrWorst -ne $null) { $w = "down to $thrWorst% speed" }
        $L.Add(("  Throttling: Windows recorded the CPU being slowed by firmware {0} times in the last 30 days ({1}, {2:N0} min in total); {3} times in 6 months." -f $thr30, $w, ($thrSec30 / 60), $thr180))
        if ($thrWorst -ne $null -and $thrWorst -ge 70) { $L.Add('    Mild (70% or more of full speed) - not enough on its own to explain a big slowdown.') }
        elseif ($thrWorst -eq $null -and $thrSec30 -lt 600) { $L.Add('    Short (under 10 minutes in total) - not enough on its own to explain a big slowdown.') }
    } elseif ($thr180 -gt 0) {
        $L.Add(("  Throttling: none in the last 30 days ({0} older records in 6 months). Firmware throttling is NOT the current cause." -f $thr180))
    } elseif (-not $sysOk) {
        $L.Add('  Throttling: could not read the System event log, so throttling cannot be proven either way.')
    } else {
        $L.Add('  Throttling: No firmware throttling recorded - overheating is NOT the cause (Windows logs event 37 whenever firmware limits the CPU; there are none).')
    }
    if ($diskErr.Count -eq 0) { $L.Add('  Drive: no read/write errors, resets or file system corruption recorded in 6 months.') }
    else { $L.Add(("  Drive: {0} errors in 6 months, {1} in the last 60 days: {2}" -f $diskErr.Count, $diskRecent.Count, (($diskErr | Group-Object What | ForEach-Object { "$($_.Count)x $($_.Name)" }) -join ', '))) }
    if (($tdr.Count + $lke.Count) -eq 0) { $L.Add('  Graphics: no graphics driver resets or hardware hangs recorded.') }
    else { $L.Add(("  Graphics: {0} driver resets (event 4101) and {1} LiveKernelEvents (codes {2}) in 6 months." -f $tdr.Count, $lke.Count, ((@($lke | ForEach-Object { $_.Code }) | Select-Object -Unique) -join ','))) }
    if ($kp41.Count -eq 0) { $L.Add('  Power: no unexpected shutdowns recorded.') } else { $L.Add(("  Power: {0} unexpected shutdowns/forced power-offs (Kernel-Power 41), last {1}." -f $kp41.Count, ($kp41 | Sort-Object TimeCreated | Select-Object -Last 1).TimeCreated.ToString('yyyy-MM-dd'))) }
    if ($whea.Count -eq 0) { $L.Add('  Hardware errors (WHEA): none recorded.') } else { $L.Add(("  Hardware errors (WHEA): {0} recorded." -f $whea.Count)) }
    if ($susTasks.Count) { $L.Add(("  Suspicious scheduled tasks (run from AppData/Temp/ProgramData): {0}: {1}" -f $susTasks.Count, (Get-TURCShort ((@($susTasks | ForEach-Object { "$($_.Name) [$($_.Sig)]" })) -join ', ') 200))) }
    $L.Add('')
    $L.Add('WHAT WE FIXED AUTOMATICALLY')
    if ($fixed.Count -eq 0) { $L.Add('  Nothing needed changing automatically (no safe third-party suspect found).') }
    foreach ($f in $fixed) { $L.Add('  - ' + (Get-TURCShort $f 200)) }
    foreach ($n in @($notes | Select-Object -First 5)) { $L.Add('  note: ' + (Get-TURCShort $n 160)) }

    $lines = @($L | Select-Object -First 119 | ForEach-Object { ([string]$_ -replace '[^\x20-\x7E]', '?').TrimEnd() })
    if ($L.Count -gt 119) { $lines += '  ... (trimmed; see evidence-timeline.csv)' }
    $TU_Info.TimelineText = ($lines -join "`r`n")

    try {
        $existing = @()
        if ($TU_Info.ContainsKey('Bottlenecks') -and $TU_Info.Bottlenecks) {
            $existing = @($TU_Info.Bottlenecks | Where-Object { $_ -and $_.Title -ne 'No hardware bottleneck found' })
        }
        $newBn = @()
        foreach ($b in @($bnNew | Sort-Object { $_.Score } -Descending | Select-Object -First 5)) {
            $newBn += @{ Title = (ConvertTo-TURCAscii $b.Title); Explain = (ConvertTo-TURCAscii $b.Explain); Fix = (ConvertTo-TURCAscii $b.Fix); Cost = (ConvertTo-TURCAscii $b.Cost) }
            Add-Finding ("PROVEN: {0}. {1} What to do: {2}" -f (ConvertTo-TURCAscii $b.Title), (ConvertTo-TURCAscii $b.Explain), (ConvertTo-TURCAscii $b.Fix))
        }
        if ($newBn.Count -eq 0 -and $existing.Count -eq 0 -and $TU_Info.Bottlenecks) { $existing = @($TU_Info.Bottlenecks) }
        $TU_Info.Bottlenecks = @($newBn + $existing)
    } catch {}

    try {
        if (-not (Test-Path -LiteralPath $TU_Root)) { New-Item -ItemType Directory -Path $TU_Root -Force | Out-Null }
        $ev | Sort-Object Date | Export-Csv -Path (Join-Path $TU_Root 'evidence-timeline.csv') -NoTypeInformation -Encoding ASCII
    } catch { Write-TU "Could not save the evidence file: $($_.Exception.Message)" 'DarkYellow' }

    foreach ($ln in $lines) { Write-TU $ln 'White' }
    Write-TU ("Root-cause investigation finished in {0:N0} s ({1} evidence records, {2} prime suspect(s))." -f $sw.Elapsed.TotalSeconds, $ev.Count, $suspects.Count) 'Cyan'
}

function Get-RootCauseReportText {
    if ($TU_Info -and $TU_Info.ContainsKey('TimelineText') -and $TU_Info.TimelineText) { return [string]$TU_Info.TimelineText }
    return ''
}
