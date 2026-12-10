# ============================================================================
#  10-diagnostics: hardware/health check, restore point, final report
# ============================================================================

# Count enabled startup entries: Run keys (HKCU, HKLM, WOW6432Node) + Startup folder files.
# Entries disabled in Task Manager (StartupApproved value with odd first byte) are not counted.
function Get-StartupItemCount {
    $count = 0
    try {
        $sets = @(
            @{ Run = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';             Appr = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' },
            @{ Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';             Appr = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' },
            @{ Run = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Appr = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' }
        )
        foreach ($s in $sets) {
            $props = Get-ItemProperty -Path $s.Run -ErrorAction SilentlyContinue
            if (-not $props) { continue }
            $appr = Get-ItemProperty -Path $s.Appr -ErrorAction SilentlyContinue
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -like 'PS*') { continue }
                if ($p.Name -eq '(default)' -or [string]::IsNullOrEmpty([string]$p.Value)) { continue }
                $enabled = $true
                if ($appr -and ($appr.PSObject.Properties.Name -contains $p.Name)) {
                    $b = $appr.($p.Name)
                    if ($b -is [byte[]] -and $b.Length -gt 0 -and ($b[0] % 2) -eq 1) { $enabled = $false }
                }
                if ($enabled) { $count++ }
            }
        }
        $folders = @(
            @{ Path = (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup');     Appr = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' },
            @{ Path = (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp'); Appr = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
        )
        foreach ($f in $folders) {
            if (-not (Test-Path -LiteralPath $f.Path)) { continue }
            $appr = Get-ItemProperty -Path $f.Appr -ErrorAction SilentlyContinue
            Get-ChildItem -LiteralPath $f.Path -File -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne 'desktop.ini' } | ForEach-Object {
                    $enabled = $true
                    if ($appr -and ($appr.PSObject.Properties.Name -contains $_.Name)) {
                        $b = $appr.($_.Name)
                        if ($b -is [byte[]] -and $b.Length -gt 0 -and ($b[0] % 2) -eq 1) { $enabled = $false }
                    }
                    if ($enabled) { $count++ }
                }
        }
    } catch {}
    return $count
}

# Returns @{ DesignmWh; FullmWh; Percent } or $null. Uses powercfg battery report (XML).
function Get-TUBatteryHealth {
    try {
        $xmlFile = Join-Path $TU_Root 'battery-report.xml'
        Remove-Item -LiteralPath $xmlFile -Force -ErrorAction SilentlyContinue
        $null = Invoke-Exe 'powercfg.exe' ("/batteryreport /xml /output `"$xmlFile`"") 2
        if (-not (Test-Path -LiteralPath $xmlFile)) { return $null }
        [xml]$x = Get-Content -LiteralPath $xmlFile -Raw -ErrorAction Stop
        # Namespace-agnostic: match on local-name() so the default namespace does not matter.
        $bats = $x.SelectNodes("//*[local-name()='Batteries']/*[local-name()='Battery']")
        $design = 0.0; $full = 0.0
        foreach ($b in $bats) {
            $d = $b.SelectSingleNode("*[local-name()='DesignCapacity']")
            $f = $b.SelectSingleNode("*[local-name()='FullChargeCapacity']")
            if ($d -and $f) {
                $dv = 0.0; $fv = 0.0
                if ([double]::TryParse($d.InnerText, [ref]$dv) -and [double]::TryParse($f.InnerText, [ref]$fv)) { $design += $dv; $full += $fv }
            }
        }
        if ($design -le 0) { return $null }
        return @{ DesignmWh = $design; FullmWh = $full; Percent = [math]::Round(100.0 * $full / $design, 0) }
    } catch { return $null }
}

function Test-TUOnBattery {
    try {
        $bat = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
        if ($bat.Count -eq 0) { return $false }        # desktop / no battery
        foreach ($b in $bat) { if ($b.BatteryStatus -eq 2) { return $false } }
        return $true
    } catch { return $false }
}

function Invoke-Diagnostics {
    $drive = $TU_SysDrive

    # ---- Basic system facts ----
    $os = $null; $cs = $null
    try { $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch {}
    try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop } catch {}

    $ramGB = 0.0
    try {
        $sum = (Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop | Measure-Object Capacity -Sum).Sum
        if ($sum) { $ramGB = [math]::Round($sum / 1GB, 1) }
    } catch {}
    if ($ramGB -le 0 -and $cs) { $ramGB = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1) }
    $TU_Info.RamGB = [double]$ramGB

    $ramSlots = 0; $ramSticks = 0
    try { $ramSlots  = [int](Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop | Measure-Object MemoryDevices -Sum).Sum } catch {}
    try { $ramSticks = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop).Count } catch {}

    $TU_Info.OSBuild = ''
    $TU_Info.UptimeDays = 0
    $TU_Info.RamUsedPct = 0
    if ($os) {
        $TU_Info.OSBuild = ("{0} (build {1})" -f $os.Caption, $os.BuildNumber)
        try {
            $ubr = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop)
            $TU_Info.OSBuild = ("{0} {1} (build {2}.{3})" -f $os.Caption, $ubr.DisplayVersion, $os.BuildNumber, $ubr.UBR)
        } catch {}
        try { $TU_Info.UptimeDays = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalDays, 1) } catch {}
        try { $TU_Info.RamUsedPct = [math]::Round(100.0 * ($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / $os.TotalVisibleMemorySize, 0) } catch {}
    }

    $TU_Info.CPU = ''
    try { $TU_Info.CPU = ((Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Name -replace '\s+', ' ').Trim() } catch {}
    $TU_Info.GPUs = @()
    try { $TU_Info.GPUs = [string[]]@(Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name } | ForEach-Object { $_.Name }) } catch {}

    $TU_Info.BiosDate = $null
    try {
        $bios = Get-CimInstance Win32_BIOS -ErrorAction Stop
        if ($bios.ReleaseDate) { $TU_Info.BiosDate = [datetime]$bios.ReleaseDate }
    } catch {}

    # ---- Drive space ----
    $TU_Info.TotalGB = 0
    try {
        $vol = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}:'" -f $drive) -ErrorAction Stop
        $TU_Info.TotalGB = [math]::Round($vol.Size / 1GB, 1)
    } catch {}
    $TU_Info.FreeBeforeGB = 0
    try { $TU_Info.FreeBeforeGB = Get-FreeGB } catch {}

    $TU_Info.StartupBefore = Get-StartupItemCount

    # ---- Disk type ----
    $TU_Info.DiskType = 'Unknown'
    $pd = $null; $diskModel = ''
    try {
        $part = Get-Partition -DriveLetter $drive -ErrorAction Stop | Select-Object -First 1
        $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
        $diskModel = [string]$disk.FriendlyName
        $pd = Get-PhysicalDisk -ErrorAction Stop | Where-Object { [string]$_.DeviceId -eq [string]$disk.Number } | Select-Object -First 1
        if ($pd) {
            if ([string]$pd.MediaType -eq 'HDD') { $TU_Info.DiskType = 'HDD' }
            elseif ([string]$pd.MediaType -eq 'SSD' -or [string]$pd.BusType -eq 'NVMe') { $TU_Info.DiskType = 'SSD' }
        }
        if ($TU_Info.DiskType -eq 'Unknown' -and ([string]$disk.BusType -eq 'NVMe' -or $diskModel -match 'SSD|NVMe')) { $TU_Info.DiskType = 'SSD' }
    } catch { Write-TU "Could not determine the disk type: $($_.Exception.Message)" 'DarkYellow' }

    # ---- Disk health ----
    $healthIssues = New-Object System.Collections.Generic.List[string]
    $diskTemp = $null
    try {
        if ($pd) {
            if ($pd.HealthStatus -and [string]$pd.HealthStatus -ne 'Healthy') { $healthIssues.Add("Windows reports the drive health as '$($pd.HealthStatus)'") }
            $rc = $null
            try { $rc = $pd | Get-StorageReliabilityCounter -ErrorAction Stop } catch {}
            if ($rc) {
                if ($rc.ReadErrorsUncorrected -gt 0) { $healthIssues.Add("$($rc.ReadErrorsUncorrected) uncorrectable read errors") }
                if ($rc.Wear -ge 80) { $healthIssues.Add("the drive is $($rc.Wear)% worn out") }
                if ($rc.Temperature -gt 0) { $diskTemp = [int]$rc.Temperature }
            }
        }
    } catch {}
    try {
        foreach ($dd in @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop)) {
            if ([string]$dd.Status -eq 'Pred Fail') { $healthIssues.Add("drive '$($dd.Model)' reports it is about to fail (SMART)") }
        }
    } catch {}
    try {
        foreach ($fp in @(Get-CimInstance -Namespace root\wmi -ClassName MSStorageDriver_FailurePredictStatus -ErrorAction Stop)) {
            if ($fp.PredictFailure) { $healthIssues.Add("the drive's self-test (SMART) predicts failure") }
        }
    } catch {}
    $healthIssues = @($healthIssues | Select-Object -Unique)
    if ($healthIssues.Count -gt 0) { $TU_Info.DiskHealth = 'Warning: ' + ($healthIssues -join '; ') } else { $TU_Info.DiskHealth = 'OK' }
    if ($diskTemp) { $TU_Info.DiskTempC = $diskTemp }

    # ---- Temperatures (often unsupported) ----
    $maxTemp = $null
    try {
        $tz = @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop)
        foreach ($t in $tz) {
            $c = [math]::Round(($t.CurrentTemperature / 10.0) - 273.15, 0)
            if ($c -gt 0 -and $c -lt 130 -and ($maxTemp -eq $null -or $c -gt $maxTemp)) { $maxTemp = $c }
        }
    } catch {}
    if ($maxTemp -ne $null) { $TU_Info.TempC = $maxTemp }

    # ---- Battery ----
    $batt = Get-TUBatteryHealth
    if ($batt) { $TU_Info.BatteryHealthPct = $batt.Percent }

    $TU_Info.OnBattery = Test-TUOnBattery
    if ($TU_Info.OnBattery) {
        Write-Host ""
        Write-Host "  ***************************************************************" -ForegroundColor Yellow
        Write-Host "  *                                                             *" -ForegroundColor Yellow
        Write-Host "  *   PLEASE PLUG IN THE CHARGER NOW!                           *" -ForegroundColor Yellow
        Write-Host "  *                                                             *" -ForegroundColor Yellow
        Write-Host "  *   This tune-up takes 1-3 hours and must not run out of      *" -ForegroundColor Yellow
        Write-Host "  *   battery. Waiting up to 10 minutes for the charger...      *" -ForegroundColor Yellow
        Write-Host "  *                                                             *" -ForegroundColor Yellow
        Write-Host "  ***************************************************************" -ForegroundColor Yellow
        Write-Host ""
        $deadline = (Get-Date).AddMinutes(10)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 15
            if (-not (Test-TUOnBattery)) { break }
            Write-TU "Still on battery - please plug in the charger..." 'Yellow'
        }
        $TU_Info.OnBattery = Test-TUOnBattery
        if ($TU_Info.OnBattery) { Write-TU "Charger still not connected - continuing anyway." 'Yellow' }
        else { Write-TU "Charger connected - thank you!" 'Green' }
    }

    # ---- Third-party antivirus ----
    try {
        $av = @(Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct -ErrorAction Stop |
            Where-Object { $_.displayName -and $_.displayName -notmatch 'Windows Defender|Microsoft Defender' } |
            ForEach-Object { $_.displayName } | Select-Object -Unique)
        $TU_Info.ThirdPartyAV = $av
        if ($av.Count -gt 0) {
            Add-Finding ("Extra antivirus program found: " + ($av -join ', ') + ". Programs like McAfee and Norton (often pre-installed as trials) slow a PC down a lot. " +
                "If you are not paying for it, uninstall it (Start > Settings > Apps > Installed apps > the program > Uninstall). " +
                "The built-in Microsoft Defender is enough protection and turns itself on automatically. This tool did NOT remove it.")
        }
    } catch {}

    # ---- Hardware findings (most important first) ----
    if ($healthIssues.Count -gt 0) {
        Add-Finding ("IMPORTANT - THE HARD DRIVE MAY BE FAILING: " + ($healthIssues -join '; ') + ". " +
            "Back up your photos, documents and game saves NOW (to a USB stick, external drive or OneDrive). " +
            "Then replace the drive - a new 500 GB SSD costs about `$35-50 and will also make the laptop much faster.")
    }
    if ($TU_Info.DiskType -eq 'HDD') {
        Add-Finding ("The laptop runs Windows from an old spinning hard drive (HDD). This is the #1 reason a Windows 11 laptop is slow, " +
            "and no software can fully fix it. Replacing it with a 500 GB SATA SSD (about `$35-50, e.g. Crucial MX500 / Samsung 870 EVO / WD Blue) " +
            "and copying ('cloning') Windows onto it is by far the biggest upgrade possible - typically 3-5x faster startup and loading. " +
            "Any computer shop can do the swap and cloning for a small fee, or follow a YouTube guide for your laptop model.")
    }
    if ($TU_Info.RamGB -gt 0 -and $TU_Info.RamGB -lt 7.5) {
        $slotTxt = ''
        if ($ramSlots -gt 0) {
            if ($ramSlots -gt $ramSticks) { $slotTxt = " It has $ramSlots memory slots and only $ramSticks used, so adding a stick should be easy." }
            else { $slotTxt = " All $ramSlots memory slot(s) are in use, so you would replace a stick with a bigger one (check that the memory is not soldered on)." }
        }
        Add-Finding ("The laptop only has $($TU_Info.RamGB) GB of memory (RAM). Windows 11 plus a browser or Minecraft needs at least 8 GB, ideally 16 GB. " +
            "Upgrading to 8-16 GB costs about `$20-40.$slotTxt Use crucial.com's 'System Scanner' to find the right memory for this model.")
    }
    if ($TU_Info.TotalGB -gt 0) {
        $pct = [math]::Round(100.0 * $TU_Info.FreeBeforeGB / $TU_Info.TotalGB, 0)
        $TU_Info.FreeBeforePct = $pct
        if ($pct -lt 15) {
            Add-Finding ("The system drive was nearly full ($($TU_Info.FreeBeforeGB) GB free of $($TU_Info.TotalGB) GB, $pct%). Windows slows down when less than 15% is free. " +
                "This tool cleans junk files, but if it is still low afterwards, uninstall games/apps you no longer use or move photos and videos to a USB drive or OneDrive.")
        }
    }
    if ($batt -and $batt.Percent -lt 60) {
        Add-Finding ("The battery is worn out: it now holds only about $($batt.Percent)% of its original charge. " +
            "A worn battery can make Windows slow the laptop down. A replacement battery for most laptops costs about `$30-60; until then, keep it plugged in.")
    }
    if ($TU_Info.BiosDate) {
        $ageYears = [math]::Round(((Get-Date) - $TU_Info.BiosDate).TotalDays / 365.25, 1)
        $TU_Info.BiosAgeYears = $ageYears
        if ($ageYears -gt 4) {
            Add-Finding ("This laptop is about $([math]::Floor($ageYears)) years old or more. After that long, dust in the fan and dried-out thermal paste usually make it overheat, " +
                "and the processor then slows itself down to cool off (this hurts games a lot). Cleaning the fan with compressed air (about `$10) and, ideally, " +
                "new thermal paste (a computer shop does this for about `$30-60) can bring back a lot of speed. Using it on a hard flat surface (not a bed) helps too.")
        }
    }
    if ($maxTemp -ne $null -and $maxTemp -gt 85) {
        Add-Finding ("The laptop is running very hot ($maxTemp C) even before any heavy work. It is almost certainly slowing itself down to cool off. Clean the fan vents and consider new thermal paste (see above).")
    }
    if ($diskTemp -and $diskTemp -gt 60) {
        Add-Finding ("The drive is running hot ($diskTemp C). Make sure the vents are not blocked and the fan is clean.")
    }

    # ---- Before snapshot ----
    $lines = @(
        ("Windows:          {0}" -f $TU_Info.OSBuild),
        ("Processor:        {0}" -f $TU_Info.CPU),
        ("Graphics:         {0}" -f ($TU_Info.GPUs -join ', ')),
        ("Memory (RAM):     {0} GB ({1}% in use at start)" -f $TU_Info.RamGB, $TU_Info.RamUsedPct),
        ("System drive:     {0} ({1}), health: {2}" -f $TU_Info.DiskType, $diskModel, $TU_Info.DiskHealth),
        ("Drive space:      {0} GB free of {1} GB" -f $TU_Info.FreeBeforeGB, $TU_Info.TotalGB),
        ("Startup programs: {0}" -f $TU_Info.StartupBefore),
        ("Days since restart: {0}" -f $TU_Info.UptimeDays)
    )
    if ($TU_Info.BiosDate) { $lines += ("BIOS date:        {0:yyyy-MM-dd}" -f $TU_Info.BiosDate) }
    if ($batt) { $lines += ("Battery health:   {0}% of original capacity" -f $batt.Percent) }
    if ($maxTemp -ne $null) { $lines += ("Temperature:      {0} C" -f $maxTemp) }
    $TU_Info.BeforeSummary = ($lines -join "`r`n")
    foreach ($l in $lines) { Write-TU $l 'White' }

    if ($TU_Info.UptimeDays -gt 7) {
        Write-TU "Note: the PC had not been restarted in $($TU_Info.UptimeDays) days." 'DarkGray'
    }
}

function Invoke-RestorePoint {
    $drive = $TU_SysDrive + ':\'
    $TU_Info.RestorePoint = $false
    try { Enable-ComputerRestore -Drive $drive -ErrorAction Stop } catch { Write-TU "Could not turn on System Restore: $($_.Exception.Message)" 'DarkYellow' }
    # Allow more than one restore point per 24 h.
    Set-Reg 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' 'SystemRestorePointCreationFrequency' 0 'DWord'
    $null = Invoke-Exe 'vssadmin.exe' ("resize shadowstorage /for={0}: /on={0}: /maxsize=5%" -f $TU_SysDrive) 5

    $before = 0
    try { $before = @(Get-ComputerRestorePoint -ErrorAction Stop).Count } catch {}

    Write-TU "Creating a restore point (can take several minutes)..." 'White'
    $res = Invoke-WithTimeout -TimeoutMin 15 -Script {
        try {
            Checkpoint-Computer -Description 'Before Laptop TuneUp' -RestorePointType 'MODIFY_SETTINGS' -ErrorAction Stop
            'OK'
        } catch { 'ERR: ' + $_.Exception.Message }
    }
    $resText = (@($res) | ForEach-Object { [string]$_ }) -join ' '

    $ok = $false
    try {
        $rps = @(Get-ComputerRestorePoint -ErrorAction Stop)
        if ($rps | Where-Object { $_.Description -eq 'Before Laptop TuneUp' }) { $ok = $true }
        if ($rps.Count -gt $before) { $ok = $true }
    } catch {}
    if (-not $ok -and $resText -match '^OK') { $ok = $true }

    if ($ok) {
        $TU_Info.RestorePoint = $true
        Add-Action "Created a System Restore point called 'Before Laptop TuneUp'."
        Add-Undo ("To undo EVERYTHING at once: click Start, type 'Create a restore point' and open it, click 'System Restore...', " +
            "click Next, choose 'Before Laptop TuneUp', then Next and Finish. The PC restarts and Windows settings go back to how they were " +
            "(your personal files are not touched; deleted junk files and installed updates are not brought back).")
    } else {
        Write-TU "Restore point could not be created. $resText" 'Yellow'
        Add-Finding ("A Windows restore point could NOT be created before the tune-up (System Restore may be turned off or the drive too full). " +
            "The changes were still backed up in $TU_Backup and the undo steps below still work.")
    }
}

function Write-FinalReport {
    $freeAfter = 0
    try { $freeAfter = Get-FreeGB } catch {}
    $TU_Info.FreeAfterGB = $freeAfter
    $freed = 0
    if ($TU_Info.FreeBeforeGB -ne $null) { $freed = [math]::Round($freeAfter - [double]$TU_Info.FreeBeforeGB, 1) }
    $TU_Info.FreedTotalGB = $freed
    if (-not $TU_Info.ContainsKey('StartupAfter')) {
        try { $TU_Info.StartupAfter = Get-StartupItemCount } catch {}
    }

    $sb = New-Object System.Text.StringBuilder
    $line = '=' * 70
    function _add([string]$s = '') { [void]$sb.AppendLine($s) }

    _add $line
    _add '  LAPTOP TUNE-UP REPORT'
    _add ("  {0:dddd, MMMM d, yyyy  h:mm tt}" -f (Get-Date))
    _add $line
    _add ''
    _add 'This file explains what was done to speed up this laptop. You can close it'
    _add 'any time - it is also saved in C:\ProgramData\LaptopTuneUp.'
    _add ''
    # Root-cause investigation results (measured evidence) go first
    foreach ($fn in 'Get-BottleneckReportText', 'Get-LiveProfileReportText', 'Get-RootCauseReportText', 'Get-SystemTracesReportText', 'Get-PersistenceReportText') {
        if (Get-Command $fn -ErrorAction SilentlyContinue) {
            try { $t = & $fn; if ($t) { _add ([string]$t); _add '' } } catch {}
        }
    }

    _add 'WHAT YOU SHOULD KNOW'
    _add ('-' * 20)
    if ($TU_Findings.Count -gt 0) {
        $i = 1
        foreach ($f in $TU_Findings) { _add ("{0}. {1}" -f $i, $f); _add ''; $i++ }
    } else {
        _add 'The hardware looked OK - no problems were found that need your attention.'
        _add ''
    }

    _add 'WHAT WAS DONE'
    _add ('-' * 13)
    if ($TU_Actions.Count -gt 0) { foreach ($a in $TU_Actions) { _add ("- {0}" -f $a) } }
    else { _add '- (nothing was changed)' }
    _add ''

    _add 'BEFORE AND AFTER'
    _add ('-' * 16)
    _add ("Free space on drive {0}:  before {1} GB  ->  after {2} GB" -f $TU_SysDrive, $TU_Info.FreeBeforeGB, $freeAfter)
    if ($freed -gt 0) { _add ("Space freed up:          {0} GB" -f $freed) }
    elseif ($freed -lt 0) { _add ("(Free space went down by {0} GB because Windows updates were installed - that is normal.)" -f [math]::Abs($freed)) }
    if ($TU_Info.ContainsKey('StartupBefore') -and $TU_Info.StartupAfter -ne $null) {
        _add ("Programs starting with Windows: before {0}  ->  after {1}" -f $TU_Info.StartupBefore, $TU_Info.StartupAfter)
    }
    _add ''
    if ($TU_Info.BeforeSummary) {
        _add 'About this laptop (at the start):'
        foreach ($l in ($TU_Info.BeforeSummary -split "`r?`n")) { _add ("  " + $l) }
        _add ''
    }

    _add 'HOW TO UNDO'
    _add ('-' * 11)
    if ($TU_Undo.Count -gt 0) { foreach ($u in $TU_Undo) { _add ("- {0}" -f $u) } }
    if ($TU_Info.RestorePoint -ne $true) {
        _add '- No restore point could be made. To check for one anyway: Start > type "Create a restore point" > System Restore.'
    }
    _add ("- Backups of every changed setting are saved in: {0}" -f $TU_Backup)
    _add ''

    _add 'TIPS TO KEEP IT FAST'
    _add ('-' * 20)
    _add '- Keep the charger plugged in when gaming. On battery, Windows slows the laptop down to save power.'
    _add '- Restart the laptop at least once a week (Start > Power > Restart). "Shut down" alone does not fully refresh Windows.'
    _add '- Do NOT install "PC cleaner", "registry cleaner", "driver updater" or "booster" apps. They slow the PC down, show scary fake'
    _add '  warnings to sell you something, and Windows already does these jobs itself.'
    _add '- Only one antivirus is needed: the built-in Microsoft Defender.'
    _add '- Close browser tabs you are not using - each tab uses memory.'
    _add '- In games, lowering resolution/render distance and turning off shadows gives the biggest FPS boost on older laptops.'
    _add '  Play plugged in - many laptops slow the processor and graphics down a lot on battery.'
    _add ''

    if ($TU_Errors.Count -gt 0) {
        _add 'STEPS THAT HAD PROBLEMS'
        _add ('-' * 23)
        _add 'These steps had problems and were skipped. Nothing is broken - the rest of the tune-up still worked.'
        foreach ($e in $TU_Errors) { _add ("- {0}" -f $e) }
        _add ''
    }

    _add ("Technical log (for a helper, if needed): {0}" -f $TU_Log)

    $text = $sb.ToString()
    $copy = Join-Path $TU_Root 'Laptop TuneUp Report.txt'
    try { Set-Content -LiteralPath $TU_Report -Value $text -Encoding UTF8 -Force -ErrorAction Stop }
    catch {
        Write-TU "Could not write report to the desktop: $($_.Exception.Message)" 'Yellow'
        $Global:TU_Report = $copy
    }
    try { Set-Content -LiteralPath $copy -Value $text -Encoding UTF8 -Force -ErrorAction Stop } catch {}

    # Open the report automatically after the reboot.
    Set-Reg 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce' 'LaptopTuneUpReport' ("notepad.exe `"{0}`"" -f $TU_Report) 'String'

    Write-Host ''
    Write-Host $line -ForegroundColor Cyan
    Write-TU ("Tune-up finished. Changes made: {0}. Things to know: {1}. Problems: {2}." -f $TU_Actions.Count, $TU_Findings.Count, $TU_Errors.Count) 'Green'
    Write-TU ("Free space: {0} GB -> {1} GB (freed {2} GB)." -f $TU_Info.FreeBeforeGB, $freeAfter, $freed) 'Green'
    Write-TU ("Report saved to: {0}" -f $TU_Report) 'Green'
    Write-Host $line -ForegroundColor Cyan
}
