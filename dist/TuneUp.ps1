# ============================================================================
#  Laptop TuneUp - core helpers (loaded first; modules are appended after this)
# ============================================================================
param([switch]$NoReboot, [switch]$CI)
$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$Global:TU_Root     = Join-Path $env:ProgramData 'LaptopTuneUp'
$Global:TU_Backup   = Join-Path $TU_Root ("Backup-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$Global:TU_Log      = Join-Path $TU_Root 'log.txt'
$Global:TU_Report   = Join-Path ([Environment]::GetFolderPath('CommonDesktopDirectory')) 'Laptop TuneUp Report.txt'
$Global:TU_SysDrive = $env:SystemDrive.TrimEnd(':')   # e.g. 'C'
$Global:TU_Info     = @{}                              # shared facts: RamGB, DiskType ('HDD'/'SSD'/'Unknown'), FreeBeforeGB, etc.
$Global:TU_Findings = New-Object System.Collections.Generic.List[string]  # important problems -> top of report
$Global:TU_Actions  = New-Object System.Collections.Generic.List[string]  # what we changed
$Global:TU_Undo     = New-Object System.Collections.Generic.List[string]  # how to undo
$Global:TU_Errors   = New-Object System.Collections.Generic.List[string]

New-Item -ItemType Directory -Path $TU_Root, $TU_Backup -Force | Out-Null
try { Start-Transcript -Path $TU_Log -Append | Out-Null } catch {}

function Write-TU([string]$Msg, [string]$Color = 'Gray') { Write-Host ("[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Msg) -ForegroundColor $Color }
function Add-Finding([string]$Msg) { $TU_Findings.Add($Msg); Write-TU "FINDING: $Msg" 'Yellow' }
function Add-Action([string]$Msg)  { $TU_Actions.Add($Msg);  Write-TU $Msg 'Green' }
function Add-Undo([string]$Msg)    { $TU_Undo.Add($Msg) }

# Run one named step; any exception is logged and the run continues.
function Invoke-Step([string]$Name, [scriptblock]$Action) {
    Write-Host ""
    Write-Host ("==== {0} ====" -f $Name) -ForegroundColor Cyan
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { & $Action }
    catch { $TU_Errors.Add("$Name : $($_.Exception.Message)"); Write-TU "Problem during '$Name': $($_.Exception.Message) (continuing)" 'Yellow' }
    Write-TU ("Finished '{0}' in {1:N1} min" -f $Name, $sw.Elapsed.TotalMinutes) 'DarkGray'
}

# Set a registry value, creating the key if needed. Type: DWord, String, ExpandString, Binary, QWord, MultiString
function Set-Reg([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord') {
    try {
        if (-not (Test-Path $Path)) { New-Item -Path $Path -Force | Out-Null }
        New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force -ErrorAction Stop | Out-Null
    } catch { Write-TU "Could not set $Path\$Name : $($_.Exception.Message)" 'DarkYellow' }
}

# Export a registry key to the backup folder before changing/deleting it. $RegPath in reg.exe form, e.g. 'HKLM\SOFTWARE\Policies\Google'
function Backup-RegKey([string]$RegPath) {
    $file = Join-Path $TU_Backup (($RegPath -replace '[\\/:*?"<>| ]', '_') + '.reg')
    & reg.exe export $RegPath $file /y 2>&1 | Out-Null
}

# Run an external program with a timeout (minutes). Output goes to the console. Returns exit code, or -1 on timeout/failure.
function Invoke-Exe([string]$File, [string]$Arguments = '', [int]$TimeoutMin = 60) {
    if ($Global:TU_MaxTimeoutMin -and $TimeoutMin -gt $Global:TU_MaxTimeoutMin) { $TimeoutMin = $Global:TU_MaxTimeoutMin }
    try {
        Write-TU "Running: $File $Arguments" 'DarkGray'
        $p = if ($Arguments) { Start-Process -FilePath $File -ArgumentList $Arguments -NoNewWindow -PassThru -ErrorAction Stop }
             else            { Start-Process -FilePath $File -NoNewWindow -PassThru -ErrorAction Stop }
        $null = $p.Handle
        if (-not $p.WaitForExit($TimeoutMin * 60000)) {
            try { $p.Kill() } catch {}
            Write-TU "$File took longer than $TimeoutMin minutes and was stopped." 'Yellow'
            return -1
        }
        return $p.ExitCode
    } catch { Write-TU "Could not run $File : $($_.Exception.Message)" 'Yellow'; return -1 }
}

# Run a scriptblock in a background job with a timeout (minutes). Returns its output, or $null on timeout.
function Invoke-WithTimeout([scriptblock]$Script, [int]$TimeoutMin = 60, [object[]]$ArgumentList = @()) {
    if ($Global:TU_MaxTimeoutMin -and $TimeoutMin -gt $Global:TU_MaxTimeoutMin) { $TimeoutMin = $Global:TU_MaxTimeoutMin }
    $job = Start-Job -ScriptBlock $Script -ArgumentList $ArgumentList
    if (Wait-Job $job -Timeout ($TimeoutMin * 60)) { $out = Receive-Job $job; Remove-Job $job -Force; return $out }
    Stop-Job $job; Remove-Job $job -Force; Write-TU "A step timed out after $TimeoutMin minutes and was skipped." 'Yellow'; return $null
}

# Delete the contents of a folder, silently skipping locked files. Returns bytes freed.
function Clear-Folder([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $before = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    $after = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
    return [int64]($before - $after)
}

function Get-FreeGB { [math]::Round((Get-PSDrive $TU_SysDrive).Free / 1GB, 1) }

# All real user profile folders (C:\Users\xxx), for per-user cleanup.
function Get-UserProfiles {
    Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue |
        Where-Object { -not $_.Special -and $_.LocalPath -and (Test-Path $_.LocalPath) } |
        Select-Object -ExpandProperty LocalPath
}

# Installed programs from the Uninstall registry keys (machine + current user).
function Get-InstalledPrograms {
    $paths = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
             'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
             'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    Get-ItemProperty $paths -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -and $_.SystemComponent -ne 1 }
}

# Keep the PC awake while we work.
Add-Type -Namespace TU -Name Power -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);' -ErrorAction SilentlyContinue
function Set-KeepAwake([bool]$On) { if ($On) { [void][TU.Power]::SetThreadExecutionState(0x80000041) } else { [void][TU.Power]::SetThreadExecutionState(0x80000000) } }

# CI / test mode: cap every long-running tool so the whole run finishes quickly on a test machine.
$Global:TU_MaxTimeoutMin = 0
if ($CI) { $Global:TU_MaxTimeoutMin = 2 }

# Progress for the window (Gui.ps1 polls this file): "<step>|<total>|<name>" or "DONE|<total>|<report path>"
$Global:TU_Status = Join-Path $TU_Root 'status.txt'
function Set-TUStatus([string]$Text) {
    for ($i = 0; $i -lt 5; $i++) { try { [IO.File]::WriteAllText($TU_Status, $Text); return } catch { Start-Sleep -Milliseconds 200 } }
}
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
    _add '- Minecraft Java: the free "Sodium" mod (from modrinth.com, installed with the free "Fabric" loader) often doubles'
    _add '  the frame rate on older laptops. Also keep the render distance at 8-12 chunks.'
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
# ============================================================================
#  Module 20 - Windows repair (DISM / SFC / disk scan) and security cleanup
#  Defines: Invoke-WindowsRepair, Invoke-SecurityCleanup (+ private helpers)
# ============================================================================

# ---------------------------------------------------------------- repair ----

function Get-TUSystemExe([string]$Name) {
    # If we are a 32-bit process on 64-bit Windows, System32 is redirected; use Sysnative.
    $sysnative = Join-Path $env:windir "Sysnative\$Name"
    if (Test-Path -LiteralPath $sysnative) { return $sysnative }
    return (Join-Path $env:windir "System32\$Name")
}

function Invoke-WindowsRepair {
    # --- 1. DISM component store repair ---
    Write-TU 'Checking and repairing the Windows component store (DISM). This can take 10-60 minutes...' 'Cyan'
    $dism = Get-TUSystemExe 'dism.exe'
    $rc = Invoke-Exe $dism '/Online /Cleanup-Image /RestoreHealth /NoRestart' 60
    switch ($rc) {
        0          { Add-Action 'Windows system image checked and repaired where needed (DISM).' }
        3010       { Add-Action 'Windows system image repaired (DISM); the fix completes after the restart.' }
        -1         { Add-Finding 'The Windows image repair (DISM) did not finish in time. If problems continue, run it again later from an admin Command Prompt: DISM /Online /Cleanup-Image /RestoreHealth' }
        -2146498529 { Add-Finding 'Windows image repair (DISM) could not find the files it needed (error 0x800F081F). Installing all Windows Updates usually fixes this; this tool will try updates next.' }
        default    { Add-Finding ("Windows image repair (DISM) ended with error code {0}. Details are in C:\Windows\Logs\DISM\dism.log. Installing all Windows Updates often fixes this." -f $rc) }
    }

    # --- 2. System File Checker ---
    Write-TU 'Checking Windows system files (SFC). This can take 10-30 minutes...' 'Cyan'
    $sfcStart = Get-Date
    $sfc = Get-TUSystemExe 'sfc.exe'
    $rc = Invoke-Exe $sfc '/scannow' 60
    if ($rc -eq -1) {
        Add-Finding 'The system file check (SFC) did not finish in time. You can run "sfc /scannow" from an admin Command Prompt later.'
    } else {
        # sfc exit codes are unreliable; read what it wrote to CBS.log during this run.
        $repaired = 0; $cannot = 0
        try {
            $cbs = Join-Path $env:windir 'Logs\CBS\CBS.log'
            if ((Test-Path -LiteralPath $cbs) -and ((Get-Item -LiteralPath $cbs).Length -lt 800MB)) {
                $hits = Select-String -LiteralPath $cbs -Pattern '\[SR\].*(Cannot repair member file|Repairing corrupted file|Repaired file)' -ErrorAction SilentlyContinue
                foreach ($h in $hits) {
                    $ts = $null
                    try { $ts = [datetime]::ParseExact($h.Line.Substring(0, 19), 'yyyy-MM-dd HH:mm:ss', $null) } catch {}
                    if ($ts -and $ts -lt $sfcStart.AddMinutes(-1)) { continue }
                    if ($h.Line -match 'Cannot repair') { $cannot++ } else { $repaired++ }
                }
            }
        } catch {}
        if ($cannot -gt 0) {
            Add-Finding ("System file check found {0} damaged Windows file(s) it could not repair. After the restart, run Windows Update, then run 'sfc /scannow' again in an admin Command Prompt. If it still fails, consider 'Reset this PC - Keep my files'." -f $cannot)
        } elseif ($repaired -gt 0) {
            Add-Action ("System file check repaired {0} damaged Windows file(s)." -f $repaired)
        } else {
            Add-Action 'System file check (SFC) finished: no damaged Windows files left to fix.'
        }
    }

    # --- 3. Disk (file system) scan ---
    Write-TU "Scanning drive $($TU_SysDrive): for file system errors..." 'Cyan'
    $scan = Invoke-WithTimeout -TimeoutMin 30 -ArgumentList @($TU_SysDrive) -Script {
        param($d)
        try { [string](Repair-Volume -DriveLetter $d -Scan -ErrorAction Stop) } catch { 'ERROR: ' + $_.Exception.Message }
    }
    $scan = [string]($scan | Select-Object -Last 1)
    if (-not $scan) {
        Write-TU 'Disk scan did not return a result (skipped).' 'Yellow'
    } elseif ($scan -eq 'NoErrorsFound') {
        Add-Action "Drive $($TU_SysDrive): file system scanned - no errors found."
    } elseif ($scan -like 'ERROR:*') {
        Write-TU "Disk scan could not run: $scan" 'Yellow'
    } else {
        Write-TU "Disk scan result: $scan - attempting repair..." 'Yellow'
        $fix = Invoke-WithTimeout -TimeoutMin 30 -ArgumentList @($TU_SysDrive) -Script {
            param($d)
            try { [string](Repair-Volume -DriveLetter $d -SpotFix -ErrorAction Stop) } catch { 'ERROR: ' + $_.Exception.Message }
        }
        $fix = [string]($fix | Select-Object -Last 1)
        if ($fix -eq 'NoErrorsFound' -or $fix -eq 'ErrorsFixed' -or $fix -eq '0' ) {
            Add-Action "Drive $($TU_SysDrive): file system errors were found and fixed."
            Add-Finding "Drive $($TU_SysDrive): had file system errors (now repaired). If this keeps happening the drive may be failing - back up your files."
        } else {
            # Could not fix online; make Windows run a check at the next boot.
            $null = Invoke-Exe (Get-TUSystemExe 'fsutil.exe') "dirty set $($TU_SysDrive):" 2
            Add-Action "Drive $($TU_SysDrive): has file system errors; a disk repair was scheduled for the next restart."
            Add-Finding "Drive $($TU_SysDrive): has file system errors. Windows will check and repair it during the next restart (this can take a while - let it finish). If errors keep coming back, back up your files: the drive may be failing."
        }
    }
}

# -------------------------------------------------------------- security ----

function Get-TUMpCmdRun {
    $p = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    $c = Get-ChildItem -Path (Join-Path $env:ProgramData 'Microsoft\Windows Defender\Platform\*\MpCmdRun.exe') -ErrorAction SilentlyContinue |
         Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($c) { return $c.FullName }
    return $null
}

function Invoke-TUDefender {
    $start = Get-Date
    $mp = Get-TUMpCmdRun
    $otherAV = @()
    try {
        $otherAV = @(Get-CimInstance -Namespace 'root\SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop |
                     Where-Object { $_.displayName -notmatch 'Windows Defender|Microsoft Defender' } |
                     Select-Object -ExpandProperty displayName)
    } catch {}
    $passive = $false
    try {
        $st = Get-MpComputerStatus -ErrorAction Stop
        if (($st.AMRunningMode -and $st.AMRunningMode -notmatch 'Normal') -or (-not $st.AntivirusEnabled)) { $passive = $true }
    } catch { $passive = $true }
    if ($passive) {
        $msg = 'Microsoft Defender is not the active antivirus'
        if ($otherAV.Count -gt 0) { $msg += ' (another antivirus is installed: ' + ($otherAV -join ', ') + ')' }
        Write-TU ($msg + '; trying a Defender scan anyway.') 'Yellow'
    }

    if (-not $mp) {
        Add-Finding 'Microsoft Defender scanner (MpCmdRun.exe) was not found, so no virus scan was run. Make sure an antivirus is installed and up to date.'
        return
    }

    # Signature update
    Write-TU 'Updating Microsoft Defender virus definitions...' 'Cyan'
    $rc = Invoke-Exe $mp '-SignatureUpdate' 20
    if ($rc -eq 0) { Add-Action 'Microsoft Defender virus definitions updated.' }
    else { Write-TU "Defender definition update returned code $rc (continuing with existing definitions)." 'Yellow' }

    # Potentially unwanted app blocking
    try {
        $prev = (Get-MpPreference -ErrorAction Stop).PUAProtection
        if ($prev -ne 1) {
            Set-MpPreference -PUAProtection Enabled -ErrorAction Stop
            Add-Action 'Turned on Microsoft Defender blocking of potentially unwanted apps (adware, bundled junk).'
            $prevName = 'Disabled'; if ($prev -eq 2) { $prevName = 'AuditMode' }
            Add-Undo ("Defender PUA blocking: in an admin PowerShell run  Set-MpPreference -PUAProtection $prevName  (or Windows Security > App & browser control > Reputation-based protection > Potentially unwanted app blocking).")
        }
    } catch { Write-TU "Could not enable PUA protection: $($_.Exception.Message)" 'Yellow' }

    # Full scan
    Write-TU 'Running a FULL Microsoft Defender virus scan. On an older laptop this can take 1-3 hours...' 'Cyan'
    $rc = Invoke-Exe $mp '-Scan -ScanType 2' 180
    $scanOk = $true
    switch ($rc) {
        0  { Add-Action 'Full Microsoft Defender virus scan completed: no threats found.' }
        2  { Write-TU 'Defender found threats; cleaning up...' 'Yellow' }
        -1 { $scanOk = $false; Add-Finding 'The full virus scan did not finish within 3 hours and was stopped. Run a Full scan later from Windows Security > Virus & threat protection > Scan options.' }
        default {
            $scanOk = $false
            if ($passive) {
                Add-Finding ("The Microsoft Defender scan could not run (code {0}) because another antivirus is in charge{1}. Open that antivirus and run a full scan yourself." -f $rc, $(if ($otherAV.Count) { ' (' + ($otherAV -join ', ') + ')' } else { '' }))
            } else {
                Add-Finding ("The Microsoft Defender scan ended with error code {0}. Run a Full scan from Windows Security > Virus & threat protection > Scan options." -f $rc)
            }
        }
    }

    # Remove and report threats
    $names = @()
    try {
        $null = Invoke-WithTimeout -TimeoutMin 20 -Script { try { Remove-MpThreat -ErrorAction Stop } catch {} }
        $threats = @{}
        foreach ($t in @(Get-MpThreat -ErrorAction SilentlyContinue)) { $threats[[string]$t.ThreatID] = $t.ThreatName }
        $det = @(Get-MpThreatDetection -ErrorAction SilentlyContinue | Where-Object { $_.InitialDetectionTime -ge $start.AddMinutes(-5) })
        foreach ($d in $det) {
            $n = $threats[[string]$d.ThreatID]
            if (-not $n) { $n = 'ThreatID ' + $d.ThreatID }
            $names += $n
        }
        if ($names.Count -eq 0 -and $rc -eq 2) {
            $names = @(Get-MpThreat -ErrorAction SilentlyContinue | Where-Object { $_.IsActive } | Select-Object -ExpandProperty ThreatName)
        }
        $names = @($names | Sort-Object -Unique)
    } catch { Write-TU "Could not read Defender threat list: $($_.Exception.Message)" 'Yellow' }

    $TU_Info.ThreatsFound = $names.Count
    if ($names.Count -gt 0) {
        $still = @()
        try { $still = @(Get-MpThreat -ErrorAction SilentlyContinue | Where-Object { $_.IsActive } | Select-Object -ExpandProperty ThreatName) } catch {}
        Add-Finding ("Microsoft Defender found {0} threat(s): {1}. They were quarantined/removed.{2} Consider changing important passwords (email, banking) from a safe device." -f $names.Count, ($names -join '; '), $(if ($still.Count) { ' Some may still be active - open Windows Security > Virus & threat protection > Protection history and choose Remove.' } else { '' }))
        Add-Action ("Microsoft Defender removed {0} threat(s)." -f $names.Count)
    } elseif ($scanOk -and $rc -eq 2) {
        Add-Finding 'Microsoft Defender reported threats but could not list them. Check Windows Security > Virus & threat protection > Protection history.'
    }
}

# Split "C:\path\x.exe" /args  or  C:\path\x.exe /args  into exe + args.
function Split-TUCommandLine([string]$Cmd) {
    $Cmd = $Cmd.Trim()
    if ($Cmd.StartsWith('"')) {
        $end = $Cmd.IndexOf('"', 1)
        if ($end -gt 1) { return @($Cmd.Substring(1, $end - 1), $Cmd.Substring($end + 1).Trim()) }
    }
    $i = $Cmd.ToLower().IndexOf('.exe')
    if ($i -gt 0) { return @($Cmd.Substring(0, $i + 4), $Cmd.Substring($i + 4).Trim()) }
    return @($Cmd, '')
}

# Try to uninstall one program silently. Returns 'ok', 'failed' or 'manual'.
function Invoke-TUSilentUninstall($Prog) {
    $name = $Prog.DisplayName
    $exe = $null; $uArgs = ''
    $guid = [string]$Prog.PSChildName
    $us = [string]$Prog.UninstallString
    $qs = [string]$Prog.QuietUninstallString
    if ($guid -match '^\{[0-9A-Fa-f\-]{36}\}$' -and $us -match '(?i)msiexec') {
        $exe = Get-TUSystemExe 'msiexec.exe'; $uArgs = "/x $guid /qn /norestart"
    } elseif ($qs) {
        $parts = Split-TUCommandLine $qs; $exe = $parts[0]; $uArgs = $parts[1]
    } elseif ($us) {
        $parts = Split-TUCommandLine $us; $exe = $parts[0]; $uArgs = $parts[1]
        $leaf = [IO.Path]::GetFileName($exe)
        if ($leaf -match '(?i)^unins\d*\.exe$') {
            $uArgs = ($uArgs + ' /VERYSILENT /SUPPRESSMSGBOXES /NORESTART').Trim()
        } elseif ($uArgs -match '(?i)--uninstall') {
            # Chromium-based installers (Wave, OneLaunch, Shift, etc.)
            if ($uArgs -notmatch '--force-uninstall') { $uArgs = ($uArgs + ' --force-uninstall').Trim() }
        } elseif ($leaf -match '(?i)^(uninst|uninstall)[^\\]*\.exe$') {
            $uArgs = ($uArgs + ' /S').Trim()
        } else {
            $exe = $null
        }
    }
    if ($exe -and $exe -notmatch '\\') {
        $cmd = Get-Command $exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { $exe = $cmd.Source }
    }
    if (-not $exe -or -not (Test-Path -LiteralPath $exe)) {
        Add-Finding ("Unwanted program '{0}' could not be removed automatically. Remove it in Settings > Apps > Installed apps." -f $name)
        return 'manual'
    }
    Write-TU "Uninstalling unwanted program: $name" 'Cyan'
    $rc = Invoke-Exe $exe $uArgs 10
    Start-Sleep -Seconds 5
    $gone = -not (Test-Path -LiteralPath $Prog.PSPath)
    if ($gone -or $rc -eq 0 -or $rc -eq 3010 -or $rc -eq 1605) {
        Add-Action "Removed unwanted program: $name"
        return 'ok'
    }
    Add-Finding ("Unwanted program '{0}' did not uninstall cleanly (code {1}). Remove it in Settings > Apps > Installed apps." -f $name, $rc)
    return 'failed'
}

function Invoke-TUAdwareRemoval {
    # Known adware / PUPs / scam "optimizers" and "driver updaters" (DisplayName regex).
    $pup = @(
        'Wave ?Browser', 'Wavesor', 'OneLaunch', '^Shift\b', 'Shift Browser', 'Web ?Companion', 'PC App Store',
        'Driver ?Support', 'Driver ?Booster', 'Driver ?Easy', 'DriverFix', 'Driver ?Updater', 'Driver Reviver',
        'Driver ?Max', 'Smart Driver Care', 'Advanced Driver Updater', 'Outbyte', 'PC HelpSoft',
        'Advanced ?SystemCare', 'IObit', 'Advanced PC Cleanup', 'PC Accelerate', 'Reimage', 'Restoro', 'Fortect',
        'Segurazo', 'SAntivirus', 'ByteFence', 'Search ?Protect', 'SlimCleaner', 'SlimWare', 'PC ?Cleaner',
        'PC ?Optimizer', 'Speedy ?PC', 'CCleaner', 'Avast Cleanup', 'AVG TuneUp', 'Norton Utilities',
        'WinZip System Utilities', 'WinZip Driver Updater', 'WinZip Registry Optimizer', 'Wise Care 365',
        'Glary Utilities', '^Hola\b', 'Mindspark', 'MyWay', 'MyWebSearch', 'Clario', 'McAfee WebAdvisor',
        'RegClean Pro', 'Registry Reviver', 'ReviverSoft', 'Systweak', 'Smart PC Fixer', 'OneSafe',
        'Auslogics BoostSpeed', 'Auslogics Driver Updater', 'Ask Toolbar', 'Babylon', 'Conduit', 'Delta Toolbar',
        'WebDiscover', 'Mobogenie', 'Baidu', 'PC Speed Maximizer', 'Total PC Cleaner', 'Kraken PC', 'Bonzi'
    )
    $pupRx = '(?i)(' + ($pup -join '|') + ')'
    # Never touch real security suites, browsers, launchers, drivers.
    $safeRx = '(?i)(Google Chrome|Mozilla Firefox|Opera|Brave|Microsoft Edge|Minecraft|Steam|Epic Games|Xbox|' +
              'Defender|Malwarebytes|Bitdefender|Kaspersky|ESET|Avast (Free|Premium|One)|AVG (AntiVirus|Internet Security|Ultimate)|' +
              'Norton (360|Security|AntiVirus)|McAfee (Total|LiveSafe|AntiVirus|Security)|Intel|NVIDIA|AMD|Realtek)'

    $progs = @(Get-InstalledPrograms | Where-Object { $_.DisplayName -match $pupRx -and $_.DisplayName -notmatch $safeRx })

    # Process names to kill (exact names, no .exe).
    $procRx = '(?i)^(wavebrowser|swupdater|onelaunch|onelaunchtray|shift|webcompanion|adawarecompanion|bytefence|' +
              'segurazo|santivirus|santivirusservice|restoro|reimage|fortect|driversupport|driverbooster|drivereasy|' +
              'driverfix|asc|ascservice|monitor|pcaccelerate|clario|slimcleaner|wisecare365|glaryutilities|ccleaner|ccleaner64|' +
              'pcappstore|searchprotect|hola|hola_svc)$'
    $dirs = @()
    foreach ($p in $progs) {
        if ($p.InstallLocation) { $dirs += ([string]$p.InstallLocation).Trim('"').TrimEnd('\') }
        if ($p.UninstallString -and $p.UninstallString -notmatch '(?i)msiexec') {
            $dirs += [IO.Path]::GetDirectoryName((Split-TUCommandLine ([string]$p.UninstallString))[0])
        }
    }
    # Only kill processes from a program's OWN folder: never Windows, Common Files, or a generic AppData/Program Files root.
    $dirs = @($dirs | Where-Object {
        $_ -and $_.Length -gt 12 -and
        $_ -notmatch '(?i)^[A-Z]:\\(Windows|Program Files( \(x86\))?|ProgramData)?$' -and
        $_ -notmatch '(?i)^[A-Z]:\\Windows(\\|$)' -and
        $_ -notmatch '(?i)\\(Common Files|Package Cache|Temp|Microsoft|WindowsApps)$' -and
        $_ -notmatch '(?i)^[A-Z]:\\Users\\[^\\]+(\\AppData(\\(Local|Roaming|LocalLow)(\\Programs)?)?)?$'
    } | ForEach-Object { $_.TrimEnd('\') + '\' } | Select-Object -Unique)
    foreach ($pr in @(Get-Process -ErrorAction SilentlyContinue)) {
        $kill = $false
        if ($pr.ProcessName -match $procRx -and ($pr.ProcessName -ne 'monitor' -or $pr.Path -match '(?i)IObit')) { $kill = $true }
        if (-not $kill -and $pr.Path) { foreach ($d in $dirs) { if ($pr.Path.StartsWith($d, [StringComparison]::OrdinalIgnoreCase)) { $kill = $true; break } } }
        if ($kill) { Write-TU "Stopping $($pr.ProcessName)" 'DarkGray'; try { Stop-Process -Id $pr.Id -Force -ErrorAction Stop } catch {} }
    }

    # Families with leftover per-user folders
    $families = @(
        @{ Name = 'Wave Browser'; Rx = '(?i)wave ?browser|wavesor'; Folders = @('WaveBrowser', 'Wavesor', 'Wavesor Software') },
        @{ Name = 'OneLaunch';    Rx = '(?i)onelaunch';            Folders = @('OneLaunch') },
        @{ Name = 'Shift';        Rx = '(?i)^shift\b|shift ?browser'; Folders = @('Shift') }
    )
    $famState = @{}
    foreach ($f in $families) { $famState[$f.Name] = 'none' }

    $seen = @{}
    foreach ($p in $progs) {
        if ($seen.ContainsKey($p.PSPath)) { continue }
        $seen[$p.PSPath] = 1
        $r = 'failed'
        try { $r = Invoke-TUSilentUninstall $p } catch { Write-TU "Uninstall error: $($_.Exception.Message)" 'Yellow' }
        foreach ($f in $families) {
            if ($p.DisplayName -match $f.Rx) {
                if ($r -ne 'ok') { $famState[$f.Name] = 'failed' }
                elseif ($famState[$f.Name] -ne 'failed') { $famState[$f.Name] = 'ok' }
            }
        }
    }
    if ($progs.Count -eq 0) { Write-TU 'No known adware or scam "optimizer" programs found.' 'Green' }

    # Leftovers for Wave / OneLaunch / Shift
    $cleanRx = @()
    foreach ($f in $families) {
        if ($famState[$f.Name] -eq 'failed') { continue }
        $cleanRx += $f.Rx.Replace('(?i)', '')
        foreach ($prof in @(Get-UserProfiles)) {
            foreach ($fn in $f.Folders) {
                $dir = Join-Path $prof "AppData\Local\$fn"
                if (-not (Test-Path -LiteralPath $dir)) { continue }
                if ($f.Name -eq 'Shift') {
                    $looks = Get-ChildItem -LiteralPath $dir -Recurse -Filter *.exe -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)shift|chromium' } | Select-Object -First 1
                    if (-not $looks) { continue }
                }
                Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase) } |
                    ForEach-Object { try { Stop-Process -Id $_.Id -Force -ErrorAction Stop } catch {} }
                Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
                if (-not (Test-Path -LiteralPath $dir)) { Add-Action "Removed leftover $($f.Name) files from $dir" }
            }
        }
    }

    if ($cleanRx.Count -gt 0) {
        $rx = '(?i)(' + ($cleanRx -join '|') + '|\\WaveBrowser\\|\\OneLaunch\\|\\Shift\\|swupdater)'
        # Run-key entries (machine, current user and any other loaded user hives)
        $runKeys = @('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                     'HKLM\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
                     'HKCU\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')
        foreach ($sid in @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^S-1-5-21-[\d\-]+$' })) {
            $runKeys += "HKU\$($sid.PSChildName)\SOFTWARE\Microsoft\Windows\CurrentVersion\Run"
        }
        foreach ($rk in $runKeys) {
            $ps = 'Registry::' + ($rk -replace '^HKLM', 'HKEY_LOCAL_MACHINE' -replace '^HKCU', 'HKEY_CURRENT_USER' -replace '^HKU', 'HKEY_USERS')
            $item = Get-Item -LiteralPath $ps -ErrorAction SilentlyContinue
            if (-not $item) { continue }
            $backedUp = $false
            foreach ($vn in $item.GetValueNames()) {
                $data = [string]$item.GetValue($vn)
                if ($vn -match $rx -or $data -match $rx) {
                    if (-not $backedUp) { Backup-RegKey $rk; $backedUp = $true }
                    Remove-ItemProperty -LiteralPath $ps -Name $vn -Force -ErrorAction SilentlyContinue
                    Add-Action "Removed adware startup entry '$vn' ($rk)"
                }
            }
        }
        # Scheduled tasks (updaters that reinstall the adware)
        try {
            $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $_.TaskName -match $rx -or $_.TaskPath -match $rx -or $_.TaskName -match '(?i)wavesor' })
            foreach ($t in $tasks) {
                try {
                    $xmlFile = Join-Path $TU_Backup ('Task_' + ($t.TaskName -replace '[\\/:*?"<>| ]', '_') + '.xml')
                    Export-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction SilentlyContinue | Set-Content -LiteralPath $xmlFile -Encoding Unicode
                    Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
                    Add-Action "Removed adware scheduled task '$($t.TaskName)'"
                } catch {}
            }
        } catch {}
    }
    Add-Undo "Removed adware startup entries / scheduled tasks are backed up in $TU_Backup (.reg files: double-click to restore; Task_*.xml: import in Task Scheduler)."
}

function Invoke-TUBrowserPolicyCleanup {
    $domain = $false
    try { $domain = [bool](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch {}
    if ($domain) {
        Add-Finding 'This PC is joined to a work/school domain, so browser policies were NOT removed (they may be set by your organization).'
        return
    }
    $sub = @('SOFTWARE\Policies\Google\Chrome', 'SOFTWARE\Policies\Microsoft\Edge', 'SOFTWARE\Policies\Mozilla\Firefox', 'SOFTWARE\Policies\BraveSoftware\Brave')
    $any = $false
    foreach ($hive in @('HKLM', 'HKCU')) {
        foreach ($s in $sub) {
            $rk = "$hive\$s"
            $ps = 'Registry::' + ($rk -replace '^HKLM', 'HKEY_LOCAL_MACHINE' -replace '^HKCU', 'HKEY_CURRENT_USER')
            if (-not (Test-Path -LiteralPath $ps)) { continue }
            $names = @()
            $keys = @(Get-Item -LiteralPath $ps -ErrorAction SilentlyContinue) + @(Get-ChildItem -LiteralPath $ps -Recurse -ErrorAction SilentlyContinue)
            foreach ($k in $keys) { if ($k) { $names += $k.PSChildName; $names += @($k.GetValueNames()) } }
            $all = ($names -join ' ')
            $what = @()
            if ($all -match '(?i)ExtensionInstallForcelist|ExtensionSettings|Extensions') { $what += 'forced extensions' }
            if ($all -match '(?i)DefaultSearchProvider|SearchEngines') { $what += 'forced search engine' }
            if ($all -match '(?i)Homepage|RestoreOnStartup|NewTabPage') { $what += 'forced home/start page' }
            if ($all -match '(?i)Proxy') { $what += 'forced proxy' }
            if ($what.Count -eq 0) { $what += 'other policy settings' }
            Backup-RegKey $rk
            Remove-Item -LiteralPath $ps -Recurse -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $ps)) {
                $any = $true
                Add-Action ("Removed browser policy (likely adware) at {0}: {1}" -f $rk, ($what -join ', '))
            } else {
                Add-Finding "Could not remove browser policy $rk. It may be re-created by adware; run a Malwarebytes scan."
            }
        }
    }
    # Firefox file-based policies
    foreach ($ff in @("$env:ProgramFiles\Mozilla Firefox\distribution\policies.json", "${env:ProgramFiles(x86)}\Mozilla Firefox\distribution\policies.json")) {
        if ($ff -and (Test-Path -LiteralPath $ff)) {
            try {
                Copy-Item -LiteralPath $ff -Destination (Join-Path $TU_Backup 'firefox-policies.json') -Force
                Remove-Item -LiteralPath $ff -Force -ErrorAction Stop
                $any = $true
                Add-Action "Removed Firefox policies file $ff (likely adware)."
            } catch {}
        }
    }
    if ($any) {
        Add-Undo "Browser policies that were removed are backed up in $TU_Backup (double-click the SOFTWARE_Policies_*.reg file to restore; Firefox: copy firefox-policies.json back to the Firefox distribution folder as policies.json)."
    } else {
        Write-TU 'No browser hijack policies found.' 'Green'
    }
}

function Invoke-TUHostsReset {
    $hosts = Join-Path $env:windir 'System32\drivers\etc\hosts'
    if (-not (Test-Path -LiteralPath $hosts)) { return }
    $lines = @(Get-Content -LiteralPath $hosts -ErrorAction SilentlyContinue)
    $bad = @($lines | Where-Object {
        $l = $_.Trim()
        $l -and -not $l.StartsWith('#') -and ($l -notmatch '^(127\.0\.0\.1|::1)\s+localhost(\s*#.*)?$')
    })
    if ($bad.Count -eq 0) { Write-TU 'Hosts file is clean.' 'Green'; return }
    $default = @(
        '# Copyright (c) 1993-2009 Microsoft Corp.',
        '#',
        '# This is a sample HOSTS file used by Microsoft TCP/IP for Windows.',
        '#',
        '# This file contains the mappings of IP addresses to host names. Each',
        '# entry should be kept on an individual line. The IP address should',
        '# be placed in the first column followed by the corresponding host name.',
        '# The IP address and the host name should be separated by at least one',
        '# space.',
        '#',
        '# Additionally, comments (such as these) may be inserted on individual',
        "# lines or following the machine name denoted by a '#' symbol.",
        '#',
        '# For example:',
        '#',
        '#      102.54.94.97     rhino.acme.com          # source server',
        '#       38.25.63.10     x.acme.com              # x client host',
        '',
        '# localhost name resolution is handled within DNS itself.',
        '#	127.0.0.1       localhost',
        '#	::1             localhost'
    )
    try {
        Copy-Item -LiteralPath $hosts -Destination (Join-Path $TU_Backup 'hosts.bak') -Force -ErrorAction Stop
        $fi = Get-Item -LiteralPath $hosts -Force
        if ($fi.IsReadOnly) { $fi.IsReadOnly = $false }
        Set-Content -LiteralPath $hosts -Value $default -Encoding ASCII -Force -ErrorAction Stop
        Add-Finding ("The hosts file had {0} extra entr(y/ies) that can redirect or block websites (often adware). It was reset to the Windows default." -f $bad.Count)
        Add-Action 'Reset the hosts file to the Windows default.'
        Add-Undo "Hosts file: the old one is saved as $TU_Backup\hosts.bak - copy it back to C:\Windows\System32\drivers\etc\hosts to undo."
    } catch {
        Add-Finding ("The hosts file has {0} suspicious entries but could not be reset ({1}). Your antivirus may be protecting it." -f $bad.Count, $_.Exception.Message)
    }
}

function Invoke-TUProxyCleanup {
    $rk = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $ps = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    try {
        $is = Get-ItemProperty -Path $ps -ErrorAction Stop
        $en = $is.ProxyEnable; $srv = $is.ProxyServer; $pac = $is.AutoConfigURL
        if ($en -eq 1 -or $pac) {
            Backup-RegKey $rk
            $desc = @()
            if ($en -eq 1) { Set-ItemProperty -Path $ps -Name ProxyEnable -Value 0 -Type DWord -Force; $desc += "proxy server '$srv'" }
            if ($pac) { Remove-ItemProperty -Path $ps -Name AutoConfigURL -Force -ErrorAction SilentlyContinue; $desc += "auto-config script '$pac'" }
            Add-Finding ("Internet traffic was being sent through a {0}. This is a common adware/malware trick and was turned off. (If you knowingly use a VPN/proxy, set it up again.)" -f ($desc -join ' and '))
            Add-Action 'Turned off a suspicious internet proxy setting.'
            Add-Undo "Proxy settings: double-click $TU_Backup\HKCU_Software_Microsoft_Windows_CurrentVersion_Internet_Settings.reg to restore."
        } else {
            Write-TU 'No proxy hijack found.' 'Green'
        }
    } catch { Write-TU "Could not check proxy settings: $($_.Exception.Message)" 'Yellow' }
    $null = Invoke-Exe (Get-TUSystemExe 'netsh.exe') 'winhttp reset proxy' 2
}

function Invoke-TUNetworkRefresh {
    $rc1 = Invoke-Exe (Get-TUSystemExe 'ipconfig.exe') '/flushdns' 2
    $rc2 = Invoke-Exe (Get-TUSystemExe 'netsh.exe') 'winsock reset' 3
    if ($rc1 -eq 0) { Add-Action 'Cleared the DNS cache.' }
    if ($rc2 -eq 0) {
        Add-Action 'Reset the Windows network (Winsock) catalog to remove broken/injected network hooks (takes effect after restart).'
        Add-Undo 'Winsock reset cannot be undone, but it is harmless. If a VPN or network tool stops working after the restart, reinstall that VPN/tool.'
    }
}

function Invoke-SecurityCleanup {
    Invoke-Step 'Microsoft Defender scan'         { Invoke-TUDefender }
    Invoke-Step 'Remove adware and scam optimizers' { Invoke-TUAdwareRemoval }
    Invoke-Step 'Browser hijack cleanup'           { Invoke-TUBrowserPolicyCleanup }
    Invoke-Step 'Hosts file check'                 { Invoke-TUHostsReset }
    Invoke-Step 'Proxy hijack check'               { Invoke-TUProxyCleanup }
    Invoke-Step 'Network refresh'                  { Invoke-TUNetworkRefresh }
}
# ============================================================================
#  Module 30 - Pre-update clean, debloat, startup cleanup, privacy/background,
#              deep disk clean
# ============================================================================

# ---------------------------------------------------------------------------
# 1. Clear the Windows Update download cache BEFORE Windows Update runs.
#    (Later steps must not touch SoftwareDistribution: updates may be staged.)
# ---------------------------------------------------------------------------
function Invoke-PreUpdateClean {
    $svcs = 'wuauserv', 'bits', 'dosvc'
    foreach ($s in $svcs) {
        if (Get-Service -Name $s -ErrorAction SilentlyContinue) {
            Write-TU "Stopping service $s" 'DarkGray'
            [void](Invoke-Exe "$env:SystemRoot\System32\net.exe" "stop $s /y" 3)
        }
    }
    $freed = 0
    try { $freed = Clear-Folder "$env:SystemRoot\SoftwareDistribution\Download" } catch {}
    try {
        if (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) {
            [void](Invoke-WithTimeout { Delete-DeliveryOptimizationCache -Force -ErrorAction SilentlyContinue } 10)
        }
    } catch {}
    foreach ($s in $svcs) {
        try { Start-Service -Name $s -ErrorAction SilentlyContinue } catch {}
    }
    Add-Action ("Cleared the old Windows Update download cache and Delivery Optimization cache ({0:N2} GB from the update cache)." -f ($freed / 1GB))
}

# ---------------------------------------------------------------------------
# 2. Remove preinstalled junk / promo apps (all users + provisioned)
# ---------------------------------------------------------------------------
function Invoke-Debloat {
    # Never touch these (checked first, wins over the remove list)
    $keep = 'Microsoft\.WindowsStore|StorePurchaseApp|Xbox|GamingApp|GamingServices|GameInput|DesktopAppInstaller|' +
            '4297127D64EC6|Minecraft|Calculator|Photos|Paint|Notepad|Terminal|Snip|Camera|SecHealthUI|VCLibs|UI\.Xaml|' +
            '\.NET|Edge|Spotify|Netflix|WhatsApp|^Disney\.|DolbyAccess|OneDrive|Microsoft\.MSTeams|^MSTeams'
    $remove = '^Microsoft\.BingNews$|^Microsoft\.BingSearch$|^Microsoft\.Getstarted$|^Microsoft\.MicrosoftSolitaireCollection$|' +
              '^Microsoft\.MicrosoftOfficeHub$|^Microsoft\.People$|^Microsoft\.WindowsFeedbackHub$|^Microsoft\.ZuneVideo$|' +
              '^Microsoft\.549981C3F5F10$|^Microsoft\.Copilot$|^MicrosoftTeams$|^Clipchamp\.Clipchamp$|' +
              '^Microsoft\.PowerAutomateDesktop$|^Microsoft\.MixedReality\.Portal$|^Microsoft\.Microsoft3DViewer$|' +
              '^Microsoft\.Print3D$|^Microsoft\.SkypeApp$|^MicrosoftCorporationII\.MicrosoftFamily$|^Microsoft\.Messaging$|' +
              '^Microsoft\.OneConnect$|^king\.com\.|TikTok|Bytedance|Facebook|Instagram|Twitter|LinkedIn|PicsArt|Flipboard|' +
              'RoyalRevolt|BubbleWitch|MarchofEmpires|HiddenCity|FarmVille|Asphalt|DisneyMagicKingdoms|CandyCrush|' +
              'EclipseManager|ActiproSoftware|CaesarsSlotsFreeCasino|PhototasticCollage|COOKINGFEVER'
    $isJunk = { param($n) ($n -match $remove) -and ($n -notmatch $keep) }

    $removed = New-Object System.Collections.Generic.List[string]

    # Installed for any user
    $pkgs = @()
    try { $pkgs = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue) } catch {}
    foreach ($p in $pkgs) {
        if (-not $p -or -not $p.Name) { continue }
        if (-not (& $isJunk $p.Name)) { continue }
        if ($p.NonRemovable) { continue }
        try {
            Write-TU "Removing app $($p.Name)" 'DarkGray'
            Remove-AppxPackage -Package $p.PackageFullName -AllUsers -ErrorAction Stop
            if (-not $removed.Contains($p.Name)) { $removed.Add($p.Name) }
        } catch {
            try {
                Remove-AppxPackage -Package $p.PackageFullName -ErrorAction Stop
                if (-not $removed.Contains($p.Name)) { $removed.Add($p.Name) }
            } catch { Write-TU "Could not remove $($p.Name): $($_.Exception.Message)" 'DarkYellow' }
        }
    }

    # Provisioned (would be installed for new users / after feature updates)
    $prov = @()
    try { $prov = @(Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue) } catch {}
    foreach ($p in $prov) {
        if (-not $p -or -not $p.DisplayName) { continue }
        if (-not (& $isJunk $p.DisplayName)) { continue }
        try {
            Remove-AppxProvisionedPackage -Online -PackageName $p.PackageName -ErrorAction Stop | Out-Null
            if (-not $removed.Contains($p.DisplayName)) { $removed.Add($p.DisplayName) }
        } catch { Write-TU "Could not deprovision $($p.DisplayName): $($_.Exception.Message)" 'DarkYellow' }
    }

    # Stop Windows from silently re-installing promo apps (full tips/ads set is done in Invoke-PrivacyBackground)
    $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    Set-Reg $cdm 'SilentInstalledAppsEnabled' 0
    Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 1

    if ($removed.Count -gt 0) {
        Add-Action ("Removed {0} preinstalled junk/promo apps: {1}" -f $removed.Count, ($removed -join ', '))
        Add-Undo "Removed apps (e.g. $($removed[0])): reinstall any of them for free from the Microsoft Store if wanted."
    } else {
        Add-Action 'No preinstalled junk apps were found to remove.'
    }
    Add-Undo 'To allow Windows to auto-install suggested apps again: Settings > Personalization > Start / tips, or delete HKLM\SOFTWARE\Policies\Microsoft\Windows\CloudContent\DisableWindowsConsumerFeatures.'
}

# ---------------------------------------------------------------------------
# 3. Disable non-essential startup apps the same way Task Manager does
# ---------------------------------------------------------------------------
function Test-TUStartupEssential([string]$Text) {
    $allow = 'SecurityHealth|Windows ?Defender|Windows Security|MSASCui|OneDrive|Realtek|RtkAud|RtHDVCpl|RAVCpl|RAVBg|' +
             'Dolby|Waves|MaxxAudio|Synaptics|SynTP|\bETD|\bElan|ALPS|Apoint|Precision|' +
             'Intel|igfx|IAStor|\bRST\b|NVIDIA|NvBackend|\bAMD|Radeon|Bluetooth|btvStack|' +
             'HotKey|ATKOSD|ATKHotkey|FnHotkey|Fn ?Key|Lenovo.*(Hotkey|Utility|Vantage)|HPHotkey|HP ?Hotkey|Dell.*Hotkey|' +
             'Acer.*(Hotkey|QuickAccess)|ASUS.*(Hotkey|ATK)|Wacom|WTablet|Pen ?Tablet|ctfmon|' +
             'McAfee|Norton|Symantec|Avast|AVG|Bitdefender|Kaspersky|Malwarebytes|MBAM|ESET|egui|ekrn'
    return ($Text -match $allow)
}

function Invoke-StartupCleanup {
    $disabledBytes = [byte[]](3,0,0,0,0,0,0,0,0,0,0,0)
    $disabled  = New-Object System.Collections.Generic.List[string]
    $remaining = 0
    $sa = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'

    Backup-RegKey "HKCU\$sa"
    Backup-RegKey "HKLM\$sa"

    # Returns $true if this entry is currently enabled according to StartupApproved
    $isEnabled = {
        param($ApprovedPath, $Name)
        try {
            $v = (Get-ItemProperty -Path $ApprovedPath -Name $Name -ErrorAction Stop).$Name
            if ($v -is [byte[]] -and $v.Length -gt 0) { return (($v[0] -band 1) -eq 0) }
        } catch {}
        return $true
    }

    $runSources = @(
        @{ Run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run';             Approved = "HKCU:\$sa\Run" },
        @{ Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run';             Approved = "HKLM:\$sa\Run" },
        @{ Run = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Approved = "HKLM:\$sa\Run32" }
    )
    foreach ($src in $runSources) {
        try {
            $key = Get-Item -LiteralPath $src.Run -ErrorAction Stop
        } catch { continue }
        foreach ($name in $key.GetValueNames()) {
            if ([string]::IsNullOrEmpty($name)) { continue }
            $cmd = [string]$key.GetValue($name)
            if (-not (& $isEnabled $src.Approved $name)) { continue }
            if (Test-TUStartupEssential "$name $cmd") { $remaining++; continue }
            Set-Reg $src.Approved $name $disabledBytes 'Binary'
            $disabled.Add($name)
        }
    }

    # Startup folders
    $shell = $null
    try { $shell = New-Object -ComObject WScript.Shell } catch {}
    $folders = @(
        @{ Dir = [Environment]::GetFolderPath('Startup');       Approved = "HKCU:\$sa\StartupFolder" },
        @{ Dir = [Environment]::GetFolderPath('CommonStartup'); Approved = "HKLM:\$sa\StartupFolder" }
    )
    foreach ($f in $folders) {
        if (-not $f.Dir -or -not (Test-Path -LiteralPath $f.Dir)) { continue }
        $files = @(Get-ChildItem -LiteralPath $f.Dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })
        foreach ($file in $files) {
            $target = ''
            if ($shell -and $file.Extension -eq '.lnk') {
                try { $target = $shell.CreateShortcut($file.FullName).TargetPath } catch {}
            }
            if (-not (& $isEnabled $f.Approved $file.Name)) { continue }
            if (Test-TUStartupEssential "$($file.Name) $target") { $remaining++; continue }
            Set-Reg $f.Approved $file.Name $disabledBytes 'Binary'
            $disabled.Add($file.BaseName)
        }
    }

    # Microsoft Store app startup tasks (State: 2 = enabled, 1 = disabled by user)
    $appModel = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
    if (Test-Path -LiteralPath $appModel) {
        Backup-RegKey 'HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
        foreach ($pkg in @(Get-ChildItem -LiteralPath $appModel -ErrorAction SilentlyContinue)) {
            foreach ($task in @(Get-ChildItem -LiteralPath $pkg.PSPath -ErrorAction SilentlyContinue)) {
                try {
                    $state = $task.GetValue('State')
                    if ($null -eq $state) { continue }
                    if ([int]$state -ne 2 -and [int]$state -ne 4) { continue }
                    $label = "$($pkg.PSChildName) $($task.PSChildName)"
                    if ((Test-TUStartupEssential $label) -or ([int]$state -eq 4)) { $remaining++; continue }
                    Set-ItemProperty -LiteralPath $task.PSPath -Name 'State' -Value 1 -Type DWord -ErrorAction Stop
                    $short = ($pkg.PSChildName -split '_')[0]
                    $disabled.Add("$short (Store app)")
                } catch {}
            }
        }
    }

    # StartupAfter is counted by Write-FinalReport with the same method as StartupBefore (comparable numbers).
    if ($disabled.Count -gt 0) {
        Add-Action ("Turned off {0} programs that started automatically with Windows: {1}. They still work when opened normally." -f $disabled.Count, ($disabled -join ', '))
        Add-Undo 'Startup apps: open Task Manager (Ctrl+Shift+Esc) > Startup apps > right-click the app > Enable.'
    } else {
        Add-Action 'No unnecessary startup programs needed turning off.'
    }
    Write-TU "Startup entries still enabled (essential): $remaining" 'DarkGray'
}

# ---------------------------------------------------------------------------
# 4. Tips/ads/suggestions off, widgets off, web search off, background apps
#    off, telemetry services off, indexing off on HDD
# ---------------------------------------------------------------------------
function Set-TUServiceDisabled([string]$Name, [string]$Friendly) {
    $svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $svc) { return $false }
    $orig = 'Automatic'
    try { $orig = (Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction Stop).StartMode } catch {}
    [void](Invoke-Exe "$env:SystemRoot\System32\sc.exe" "stop $Name" 2)
    try { Set-Service -Name $Name -StartupType Disabled -ErrorAction Stop } catch {
        [void](Invoke-Exe "$env:SystemRoot\System32\sc.exe" "config $Name start= disabled" 2)
    }
    Add-Undo "$Friendly ($Name): open services.msc, double-click '$Friendly', set Startup type back to '$orig', click Start."
    return $true
}

function Invoke-PrivacyBackground {
    Backup-RegKey 'HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Windows'
    Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Dsh'
    Backup-RegKey 'HKCU\Software\Policies\Microsoft\Windows\Explorer'

    # Tips, ads, suggestions, silent app installs
    $cdm = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager'
    foreach ($n in 'SubscribedContent-338387Enabled', 'SubscribedContent-338388Enabled', 'SubscribedContent-338389Enabled',
                   'SubscribedContent-338393Enabled', 'SubscribedContent-353694Enabled', 'SubscribedContent-353696Enabled',
                   'SystemPaneSuggestionsEnabled', 'SoftLandingEnabled', 'SilentInstalledAppsEnabled',
                   'PreInstalledAppsEnabled', 'OemPreInstalledAppsEnabled', 'ContentDeliveryAllowed') {
        Set-Reg $cdm $n 0
    }
    Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' 'DisableWindowsConsumerFeatures' 1
    Add-Action 'Turned off Windows tips, ads, Start menu suggestions and automatic installs of promoted apps.'
    Add-Undo 'Tips/suggestions: Settings > Personalization > Start, and Settings > System > Notifications > Additional settings; switch tips back on.'

    # Widgets (News and Interests)
    Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Dsh' 'AllowNewsAndInterests' 0
    Add-Action 'Turned off the Widgets/news panel (it uses memory and internet in the background).'
    Add-Undo 'Widgets: delete the value AllowNewsAndInterests under HKLM\SOFTWARE\Policies\Microsoft\Dsh (regedit), then restart.'

    # Start menu web/Bing search
    Set-Reg 'HKCU:\Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1
    Add-Action 'Turned off Bing web results in the Start menu search (search is faster and only shows your PC).'
    Add-Undo 'Start menu web search: delete DisableSearchBoxSuggestions under HKCU\Software\Policies\Microsoft\Windows\Explorer (regedit), then sign out and in.'

    # Background apps
    Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy' 'LetAppsRunInBackground' 2
    Add-Action 'Stopped Store apps from running in the background when they are not open (saves memory and CPU).'
    Add-Undo 'Background apps: delete LetAppsRunInBackground under HKLM\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy (regedit).'

    # Telemetry services
    $t = @()
    if (Set-TUServiceDisabled 'DiagTrack' 'Connected User Experiences and Telemetry') { $t += 'DiagTrack' }
    if (Set-TUServiceDisabled 'dmwappushservice' 'Device Management Wireless Application Protocol (WAP) Push message Routing Service') { $t += 'dmwappushservice' }
    if ($t.Count -gt 0) { Add-Action ("Turned off Microsoft telemetry (data collection) services: {0}." -f ($t -join ', ')) }

    # Search indexing only on spinning hard drives
    if ($TU_Info.DiskType -eq 'HDD') {
        if (Set-TUServiceDisabled 'WSearch' 'Windows Search') {
            Add-Action 'Turned off Windows Search indexing because this PC has a slow spinning hard drive: the indexer constantly reads the disk and makes everything else wait. Start menu search still works, just a little slower for file contents.'
        }
    }
    # SysMain (Superfetch) is intentionally left enabled.
}

# ---------------------------------------------------------------------------
# 5. Deep clean: temp files, browser caches (only caches), dumps, shader
#    caches, recycle bin, Disk Cleanup, component store cleanup
# ---------------------------------------------------------------------------
function Invoke-DeepClean {
    $freeBefore = Get-FreeGB

    # Close browsers so cache files are not locked
    foreach ($b in 'chrome', 'msedge', 'firefox', 'brave', 'opera') {
        Get-Process -Name $b -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 2

    $total = [int64]0
    $chromium = 'Google\Chrome\User Data', 'Microsoft\Edge\User Data', 'BraveSoftware\Brave-Browser\User Data'
    $cacheDirs = 'Cache', 'Code Cache', 'GPUCache', 'Service Worker\CacheStorage'

    foreach ($prof in @(Get-UserProfiles)) {
        $local = Join-Path $prof 'AppData\Local'
        if (-not (Test-Path -LiteralPath $local)) { continue }
        Write-TU "Cleaning temporary files for $prof" 'DarkGray'

        foreach ($p in 'Temp', 'CrashDumps', 'D3DSCache', 'NVIDIA\DXCache', 'NVIDIA\GLCache', 'AMD\DxCache') {
            try { $total += Clear-Folder (Join-Path $local $p) } catch {}
        }

        # Chromium browsers: every profile folder (Default, Profile 1, ...), caches only
        foreach ($c in $chromium) {
            $ud = Join-Path $local $c
            if (-not (Test-Path -LiteralPath $ud)) { continue }
            foreach ($bp in @(Get-ChildItem -LiteralPath $ud -Directory -Force -ErrorAction SilentlyContinue)) {
                foreach ($cd in $cacheDirs) {
                    try { $total += Clear-Folder (Join-Path $bp.FullName $cd) } catch {}
                }
            }
            foreach ($cd in 'ShaderCache', 'GrShaderCache') { try { $total += Clear-Folder (Join-Path $ud $cd) } catch {} }
        }
        # Opera keeps its cache here
        foreach ($cd in $cacheDirs) { try { $total += Clear-Folder (Join-Path $local "Opera Software\Opera Stable\$cd") } catch {} }

        # Firefox cache2 only (never profile data)
        $ff = Join-Path $local 'Mozilla\Firefox\Profiles'
        if (Test-Path -LiteralPath $ff) {
            foreach ($fp in @(Get-ChildItem -LiteralPath $ff -Directory -Force -ErrorAction SilentlyContinue)) {
                try { $total += Clear-Folder (Join-Path $fp.FullName 'cache2') } catch {}
            }
        }

        # Thumbnail cache (in-use files are skipped)
        $exp = Join-Path $local 'Microsoft\Windows\Explorer'
        foreach ($tc in @(Get-ChildItem -LiteralPath $exp -Filter 'thumbcache_*.db' -File -Force -ErrorAction SilentlyContinue)) {
            try { $len = $tc.Length; Remove-Item -LiteralPath $tc.FullName -Force -ErrorAction Stop; $total += $len } catch {}
        }
    }

    # System-wide temp, dumps and error reports
    $win = $env:SystemRoot
    foreach ($p in "$win\Temp", "$win\Minidump", "$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue") {
        try { $total += Clear-Folder $p } catch {}
    }
    if (Test-Path -LiteralPath "$win\MEMORY.DMP") {
        try { $len = (Get-Item -LiteralPath "$win\MEMORY.DMP" -Force).Length; Remove-Item -LiteralPath "$win\MEMORY.DMP" -Force -ErrorAction Stop; $total += $len } catch {}
    }
    $cutoff = (Get-Date).AddDays(-7)
    foreach ($log in @(Get-ChildItem -LiteralPath "$win\Logs\CBS" -Filter '*.log' -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff })) {
        try { $len = $log.Length; Remove-Item -LiteralPath $log.FullName -Force -ErrorAction Stop; $total += $len } catch {}
    }
    Add-Action ("Deleted temporary files, browser caches (not passwords, history or cookies), crash dumps and old logs ({0:N2} GB)." -f ($total / 1GB))

    # Recycle Bin
    try {
        [void](Invoke-WithTimeout { Clear-RecycleBin -Force -ErrorAction SilentlyContinue } 10)
        Add-Action 'Emptied the Recycle Bin.'
    } catch {}

    # Windows Disk Cleanup with the junk-file categories only
    $vc = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
    # Excluded: the user's Downloads folder, File History versions, Windows.old (may hold old personal files and
    # is the only way back from a feature update), reset/install media, pending-upgrade setup files, and driver packages.
    $skipCats = @('DownloadsFolder', 'User file versions', 'Previous Installations', 'Windows ESD installation files',
                  'Temporary Setup Files', 'Device Driver Packages')
    $keys = @(Get-ChildItem -LiteralPath $vc -ErrorAction SilentlyContinue | Where-Object { $skipCats -notcontains $_.PSChildName })
    foreach ($sc in $skipCats) { try { Remove-ItemProperty -LiteralPath "$vc\$sc" -Name 'StateFlags0777' -ErrorAction SilentlyContinue } catch {} }
    foreach ($k in $keys) {
        try { New-ItemProperty -LiteralPath $k.PSPath -Name 'StateFlags0777' -Value 2 -PropertyType DWord -Force -ErrorAction Stop | Out-Null } catch {}
    }
    Write-TU 'Running Windows Disk Cleanup (can take a while)...' 'Gray'
    $rc = Invoke-Exe "$win\System32\cleanmgr.exe" '/sagerun:777' 60
    foreach ($k in $keys) {
        try { Remove-ItemProperty -LiteralPath $k.PSPath -Name 'StateFlags0777' -ErrorAction SilentlyContinue } catch {}
    }
    if ($rc -ne -1) { Add-Action 'Ran Windows Disk Cleanup (junk categories only - your Downloads folder and old Windows backups were left alone).' }

    # Component store (WinSxS) cleanup
    Write-TU 'Cleaning up old Windows component files (can take a while)...' 'Gray'
    $rc = Invoke-Exe "$win\System32\dism.exe" '/Online /Cleanup-Image /StartComponentCleanup' 60
    if ($rc -eq 0) { Add-Action 'Removed superseded Windows component files (WinSxS cleanup).' }

    $freeAfter = Get-FreeGB
    $freed = [math]::Round(($freeAfter - $freeBefore), 1)
    if ($freed -lt 0) { $freed = 0 }
    $TU_Info.FreedGB = $freed
    Add-Action ("Freed {0} GB of disk space (now {1} GB free on {2}:)." -f $freed, $freeAfter, $TU_SysDrive)
}
# ============================================================================
#  Module 40 - Windows Update, app updates, performance tuning, Minecraft, drive optimize
# ============================================================================

# Run a short command-line tool and capture its text output (with a timeout). Returns string[] ('' on failure).
function Get-TUExeOutput([string]$File, [string]$Arguments = '', [int]$TimeoutSec = 60) {
    $out = Join-Path $env:TEMP ("tu_out_" + [guid]::NewGuid().ToString('N') + '.txt')
    $err = $out + '.err'
    try {
        $p = Start-Process -FilePath $File -ArgumentList $Arguments -NoNewWindow -PassThru `
                -RedirectStandardOutput $out -RedirectStandardError $err -ErrorAction Stop
        $null = $p.Handle
        if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch {}; return @('') }
        $lines = @()
        if (Test-Path $out) { $lines += @(Get-Content -LiteralPath $out -ErrorAction SilentlyContinue) }
        if (Test-Path $err) { $lines += @(Get-Content -LiteralPath $err -ErrorAction SilentlyContinue) }
        return $lines
    } catch { return @('') }
    finally { Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue }
}

function Get-TUActiveSchemeGuid {
    $txt = (Get-TUExeOutput 'powercfg.exe' '/getactivescheme') -join ' '
    if ($txt -match '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') { return $Matches[1].ToLower() }
    return $null
}

# ---------------------------------------------------------------------------
# 1. Windows Update (Windows + drivers) via the Windows Update Agent COM API
# ---------------------------------------------------------------------------
function Invoke-WindowsUpdate {
    if ($TU_Info.OnBattery) { Write-TU "Note: the laptop is on battery. Updates work best when it is plugged in." 'Yellow' }

    # Make sure the services Windows Update needs are allowed to run.
    foreach ($svc in 'wuauserv', 'bits', 'cryptsvc') {
        try {
            $s = Get-Service -Name $svc -ErrorAction Stop
            if ($s.StartType -eq 'Disabled') { Set-Service -Name $svc -StartupType Manual -ErrorAction SilentlyContinue; Write-TU "Re-enabled the $svc service" 'DarkGray' }
            if ($s.Status -ne 'Running') { Start-Service -Name $svc -ErrorAction SilentlyContinue }
        } catch {}
    }

    Write-TU "Searching for Windows and driver updates. This can take a long time (up to 2 hours)..." 'Cyan'

    $job = {
        $installed = New-Object System.Collections.ArrayList
        $failed    = New-Object System.Collections.ArrayList
        $skipped   = New-Object System.Collections.ArrayList
        $reboot    = $false
        $errorText = $null
        $foundTotal = 0
        try {
            $session = New-Object -ComObject Microsoft.Update.Session
            try { $session.ClientApplicationID = 'Laptop TuneUp' } catch {}
            $seen = @{}
            for ($round = 1; $round -le 2; $round++) {
                $searcher = $session.CreateUpdateSearcher()
                $result = $searcher.Search("IsInstalled=0 and IsHidden=0")
                $toGet = New-Object -ComObject Microsoft.Update.UpdateColl
                foreach ($u in $result.Updates) {
                    if ($seen.ContainsKey($u.Identity.UpdateID)) { continue }
                    $seen[$u.Identity.UpdateID] = $true
                    $foundTotal++
                    $needsUser = $false
                    try { $needsUser = [bool]$u.InstallationBehavior.CanRequestUserInput } catch {}
                    if ($needsUser) { [void]$skipped.Add($u.Title); continue }
                    # Optional updates (previews, optional drivers, feature upgrades offered as optional) are left to the owner.
                    $browseOnly = $false
                    try { $browseOnly = [bool]$u.BrowseOnly } catch {}
                    if ($browseOnly) { continue }
                    try { if (-not $u.EulaAccepted) { $u.AcceptEula() } } catch {}
                    [void]$toGet.Add($u)
                }
                if ($toGet.Count -eq 0) { break }

                # Download
                try {
                    $dl = $session.CreateUpdateDownloader()
                    $dl.Updates = $toGet
                    try { $dl.Priority = 3 } catch {}
                    [void]$dl.Download()
                } catch { $errorText = "download: " + $_.Exception.Message }

                $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
                foreach ($u in $toGet) {
                    if ($u.IsDownloaded) { [void]$toInstall.Add($u) } else { [void]$failed.Add($u.Title + ' (could not download)') }
                }
                if ($toInstall.Count -eq 0) { break }

                # Install
                try {
                    $inst = $session.CreateUpdateInstaller()
                    $inst.Updates = $toInstall
                    try { $inst.ForceQuiet = $true } catch {}
                    try { $inst.AllowSourcePrompts = $false } catch {}
                    $res = $inst.Install()
                    if ($res.RebootRequired) { $reboot = $true }
                    for ($i = 0; $i -lt $toInstall.Count; $i++) {
                        $code = 0
                        try { $code = $res.GetUpdateResult($i).ResultCode } catch {}
                        # 2 = succeeded, 3 = succeeded with errors
                        if ($code -eq 2 -or $code -eq 3) { [void]$installed.Add($toInstall.Item($i).Title) }
                        else { [void]$failed.Add($toInstall.Item($i).Title) }
                    }
                } catch {
                    $errorText = "install: " + $_.Exception.Message
                    foreach ($u in $toInstall) { [void]$failed.Add($u.Title) }
                    break
                }
                # A second round picks up updates that only appear after the first batch (e.g. servicing stack).
                if ($reboot) { break }
            }
        } catch {
            $hr = ''
            try { $hr = ('0x{0:X8}' -f $_.Exception.HResult) } catch {}
            $errorText = ("search: {0} {1}" -f $hr, $_.Exception.Message)
        }
        [pscustomobject]@{
            Found          = $foundTotal
            Installed      = [string[]]$installed.ToArray()
            Failed         = [string[]]$failed.ToArray()
            Skipped        = [string[]]$skipped.ToArray()
            RebootRequired = $reboot
            Error          = $errorText
        }
    }

    $r = Invoke-WithTimeout -Script $job -TimeoutMin 120
    if ($r -is [array]) { $r = $r | Where-Object { $_ -and $_.PSObject.Properties['Installed'] } | Select-Object -Last 1 }

    if (-not $r) {
        Add-Finding "Windows Update did not finish within 2 hours (slow internet or a stuck update). Afterwards, open Settings > Windows Update and click 'Check for updates', and leave the laptop plugged in until it is done."
        return
    }

    $inst = @($r.Installed | Where-Object { $_ })
    $fail = @($r.Failed | Where-Object { $_ })
    $skip = @($r.Skipped | Where-Object { $_ })
    $TU_Info.UpdatesInstalled = $inst.Count
    $TU_Info.UpdateRebootRequired = [bool]$r.RebootRequired

    if ($inst.Count -gt 0) {
        $list = ($inst | Select-Object -First 15) -join '; '
        $more = ''
        if ($inst.Count -gt 15) { $more = " (and $($inst.Count - 15) more)" }
        Add-Action ("Installed {0} Windows/driver update(s): {1}{2}" -f $inst.Count, $list, $more)
    } elseif (-not $r.Error) {
        Add-Action "Checked Windows Update: Windows and drivers were already up to date."
    }
    if ($r.RebootRequired) { Write-TU "Some updates finish installing during the restart at the end." 'Cyan' }
    if ($skip.Count -gt 0) {
        Add-Finding ("{0} update(s) need someone to click through them, so they were left for you: {1}. Open Settings > Windows Update to install them." -f $skip.Count, (($skip | Select-Object -First 5) -join '; '))
    }
    if ($fail.Count -gt 0) {
        Add-Finding ("{0} update(s) failed to install: {1}. This is often fixed by the restart. Afterwards open Settings > Windows Update and click 'Check for updates' (or 'Retry')." -f $fail.Count, (($fail | Select-Object -First 5) -join '; '))
    }
    if ($r.Error) {
        Add-Finding ("Windows Update had a problem ({0}). Make sure the laptop is connected to the internet, restart it, then open Settings > Windows Update and click 'Check for updates'. If it keeps failing, run Settings > System > Troubleshoot > Other troubleshooters > Windows Update." -f $r.Error)
    }
}

# ---------------------------------------------------------------------------
# 2. App updates through winget (browsers, common apps)
# ---------------------------------------------------------------------------
function Invoke-AppUpdates {
    $winget = $null
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { $winget = $cmd.Source }
    if (-not $winget) {
        $p = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $p) { $winget = $p }
    }
    if (-not $winget) {
        $pkg = Get-ChildItem -Path (Join-Path $env:ProgramFiles 'WindowsApps') -Filter 'Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe' -Directory -ErrorAction SilentlyContinue |
               Sort-Object Name -Descending | Select-Object -First 1
        if ($pkg -and (Test-Path (Join-Path $pkg.FullName 'winget.exe'))) { $winget = Join-Path $pkg.FullName 'winget.exe' }
    }
    if (-not $winget) { Write-TU "winget (App Installer) not found - skipping app updates." 'DarkGray'; return }

    Write-TU "Updating installed apps and browsers with winget. This can take a while..." 'Cyan'
    [void](Invoke-Exe $winget 'source update --disable-interactivity' 10)
    $code = Invoke-Exe $winget 'upgrade --all --silent --accept-package-agreements --accept-source-agreements --disable-interactivity --include-unknown' 45
    if ($code -eq -1) {
        Add-Action "Started updating apps and browsers with Windows' built-in app updater (winget); it did not finish in 45 minutes, so some apps may still be on old versions."
    } else {
        Add-Action "Updated installed apps (web browsers such as Chrome/Firefox, and other common programs) to their latest versions using Windows' built-in app updater (winget). Newer versions are faster and safer."
    }
}

# ---------------------------------------------------------------------------
# 3. Performance tuning
# ---------------------------------------------------------------------------
function Set-TUPowerPlan {
    $ultimate = 'e9a42b02-d5df-448d-aa00-03f14749eb61'
    $high     = '8c5e7c1a-e3e5-4dd2-8f4e-f8bc3ea6e1e0'
    $guidRx   = '([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})'

    $previous = Get-TUActiveSchemeGuid
    $modernStandby = $false
    $avail = (Get-TUExeOutput 'powercfg.exe' '/a') -join "`n"
    # 'powercfg /a' lists available states first, then unavailable ones. Only the first block matters.
    $availBlock = ($avail -split '(?i)not available|are not supported|nicht verf')[0]
    if ($availBlock -match 'S0 Low Power Idle') { $modernStandby = $true }

    $chosen = $null; $chosenName = $null

    if (-not $modernStandby) {
        # Try Ultimate Performance (hidden on most laptops, but often can be added).
        $dup = (Get-TUExeOutput 'powercfg.exe' "-duplicatescheme $ultimate") -join ' '
        if ($dup -match $guidRx -and $Matches[1].ToLower() -ne $ultimate) {
            $g = $Matches[1].ToLower()
            [void](Invoke-Exe 'powercfg.exe' "/setactive $g" 2)
            if ((Get-TUActiveSchemeGuid) -eq $g) { $chosen = $g; $chosenName = 'Ultimate Performance' }
            else { [void](Invoke-Exe 'powercfg.exe' "/delete $g" 2) }
        }
        if (-not $chosen) {
            $list = (Get-TUExeOutput 'powercfg.exe' '/list') -join "`n"
            $hp = $high
            if ($list -notmatch $high) {
                $dup = (Get-TUExeOutput 'powercfg.exe' "-duplicatescheme $high") -join ' '
                if ($dup -match $guidRx) { $hp = $Matches[1].ToLower() }
            }
            [void](Invoke-Exe 'powercfg.exe' "/setactive $hp" 2)
            if ((Get-TUActiveSchemeGuid) -eq $hp) { $chosen = $hp; $chosenName = 'High Performance' }
        }
    }

    if (-not $chosen) {
        # Modern-standby laptops only allow Balanced; use the 'Best performance' power mode instead.
        [void](Invoke-Exe 'powercfg.exe' '/overlaysetactive ded574b5-45a0-4f42-8737-46345c09c238' 2)
        $chosenName = "Balanced with the 'Best performance' power mode"
    }

    # Tweak the active plan (plugged-in settings only).
    $settings = @(
        @('2a737441-1930-4402-8d77-b2bebba308a3', '48e6b7a6-50f5-4782-a5d4-53bb8f07e226', 0),   # USB selective suspend off
        @('SUB_PCIEXPRESS', 'ASPM', 0),                                                           # PCIe link state power mgmt off
        @('SUB_DISK', 'DISKIDLE', 0),                                                             # never turn off disk
        @('SUB_PROCESSOR', 'PERFBOOSTMODE', 2),                                                   # aggressive boost
        @('SUB_PROCESSOR', 'PROCTHROTTLEMAX', 100)                                                # max processor 100%
    )
    foreach ($s in $settings) {
        [void](Invoke-Exe 'powercfg.exe' ("/setacvalueindex SCHEME_CURRENT {0} {1} {2}" -f $s[0], $s[1], $s[2]) 2)
    }
    [void](Invoke-Exe 'powercfg.exe' '/setactive SCHEME_CURRENT' 2)

    Add-Action "Power: switched to the '$chosenName' power setting and, when plugged in, let the processor boost fully and stopped USB/PCIe/disk power-saving that causes stutters."
    $undo = "Power plan: Settings > System > Power > Power mode, or run 'powercfg -restoredefaultschemes' in an admin command prompt."
    if ($previous) { $undo += " (Previous plan GUID was $previous - 'powercfg /setactive $previous'.)" }
    Add-Undo $undo
}

function Set-TUGpuPreference {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $exes = New-Object System.Collections.Generic.HashSet[string] ([StringComparer]::OrdinalIgnoreCase)
    $runtimeRoots = @(
        (Join-Path $env:APPDATA '.minecraft\runtime'),
        (Join-Path ${env:ProgramFiles(x86)} 'Minecraft Launcher\runtime'),
        (Join-Path $env:ProgramFiles 'Minecraft Launcher\runtime'),
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.4297127D64EC6_8wekyb3d8bbwe\LocalCache\Local\runtime'),
        (Join-Path ($env:SystemDrive + '\') 'XboxGames\Minecraft Launcher\Content\runtime')
    )
    $javaRoots = @((Join-Path $env:ProgramFiles 'Java'), (Join-Path $env:ProgramFiles 'Eclipse Adoptium'))
    if (${env:ProgramFiles(x86)}) { $javaRoots += (Join-Path ${env:ProgramFiles(x86)} 'Java') }
    $javaRoots += @(Get-ChildItem -Path (Join-Path $env:ProgramFiles 'Microsoft') -Filter 'jdk*' -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })

    foreach ($root in ($runtimeRoots + $javaRoots)) {
        if ($sw.Elapsed.TotalSeconds -gt 90) { break }
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { continue }
        foreach ($name in 'javaw.exe', 'java.exe') {
            Get-ChildItem -LiteralPath $root -Filter $name -Recurse -Depth 7 -File -Force -ErrorAction SilentlyContinue |
                ForEach-Object { [void]$exes.Add($_.FullName) }
        }
    }
    # Minecraft launcher executables
    $launchers = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Minecraft Launcher\MinecraftLauncher.exe'),
        (Join-Path $env:ProgramFiles 'Minecraft Launcher\MinecraftLauncher.exe'),
        (Join-Path ($env:SystemDrive + '\') 'XboxGames\Minecraft Launcher\Content\Minecraft.exe'),
        (Join-Path ($env:SystemDrive + '\') 'XboxGames\Minecraft Launcher\Content\MinecraftLauncher.exe')
    )
    foreach ($l in $launchers) { if ($l -and (Test-Path -LiteralPath $l)) { [void]$exes.Add($l) } }

    if ($exes.Count -eq 0) { Write-TU "No Minecraft/Java programs found for the graphics-card preference." 'DarkGray'; return }
    $key = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
    foreach ($e in $exes) { Set-Reg $key $e 'GpuPreference=2;' 'String' }
    Add-Action ("Graphics: told Windows to always run Minecraft and Java ({0} program(s)) on the faster graphics card (matters on laptops with two graphics chips)." -f $exes.Count)
    Add-Undo "Graphics card preference: Settings > System > Display > Graphics, pick the Java/Minecraft entries and choose 'Let Windows decide' or remove them."
}

function Invoke-PerformanceTune {
    # --- Power plan ---
    try { Set-TUPowerPlan } catch { Write-TU "Power plan step failed: $($_.Exception.Message)" 'Yellow' }

    # --- Games: Game DVR off, Game Mode on, GPU scheduling, multimedia priorities ---
    try {
        Backup-RegKey 'HKCU\System\GameConfigStore'
        Backup-RegKey 'HKCU\Software\Microsoft\GameBar'
        Backup-RegKey 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
        Backup-RegKey 'HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers'

        Set-Reg 'HKCU:\System\GameConfigStore' 'GameDVR_Enabled' 0
        Set-Reg 'HKCU:\System\GameConfigStore' 'GameDVR_FSEBehaviorMode' 2
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\GameDVR' 'AppCaptureEnabled' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR' 'AllowGameDVR' 0
        Set-Reg 'HKCU:\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1
        Set-Reg 'HKCU:\Software\Microsoft\GameBar' 'AllowAutoGameMode' 1
        Set-Reg 'HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode' 2
        $mm = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
        Set-Reg $mm 'SystemResponsiveness' 10
        Set-Reg "$mm\Tasks\Games" 'GPU Priority' 8
        Set-Reg "$mm\Tasks\Games" 'Priority' 6
        Set-Reg "$mm\Tasks\Games" 'Scheduling Category' 'High' 'String'
        Add-Action "Games: turned off background game recording (Game DVR), turned on Game Mode, enabled hardware-accelerated GPU scheduling (if the graphics driver supports it) and gave games higher priority."
        Add-Undo "Game settings: Settings > Gaming > Captures (background recording) and Settings > Gaming > Game Mode; GPU scheduling under Settings > System > Display > Graphics > Change default graphics settings. Original registry saved in $TU_Backup."
    } catch { Write-TU "Game tweaks failed: $($_.Exception.Message)" 'Yellow' }

    # --- Force the fast GPU for Minecraft/Java ---
    try { Set-TUGpuPreference } catch { Write-TU "GPU preference step failed: $($_.Exception.Message)" 'Yellow' }

    # --- Visual effects: performance, keep smooth fonts ---
    try {
        Backup-RegKey 'HKCU\Control Panel\Desktop'
        Backup-RegKey 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects'
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects' 'VisualFXSetting' 3
        Set-Reg 'HKCU:\Control Panel\Desktop' 'UserPreferencesMask' ([byte[]](0x90, 0x12, 0x03, 0x80, 0x10, 0x00, 0x00, 0x00)) 'Binary'
        Set-Reg 'HKCU:\Control Panel\Desktop' 'FontSmoothing' '2' 'String'
        Set-Reg 'HKCU:\Control Panel\Desktop' 'MenuShowDelay' '100' 'String'
        Set-Reg 'HKCU:\Control Panel\Desktop\WindowMetrics' 'MinAnimate' '0' 'String'
        $adv = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
        Set-Reg $adv 'TaskbarAnimations' 0
        Set-Reg $adv 'ListviewAlphaSelect' 0
        Set-Reg $adv 'ListviewShadow' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' 'EnableTransparency' 0
        Add-Action "Appearance: turned off animations, shadows and see-through effects so windows open faster (text stays smooth)."
        Add-Undo "Visual effects: System Properties > Advanced > Performance Settings > 'Let Windows choose what's best for my computer'; transparency under Settings > Personalization > Colors."
    } catch { Write-TU "Visual effects step failed: $($_.Exception.Message)" 'Yellow' }

    # --- Page file managed by Windows ---
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        if (-not $cs.AutomaticManagedPagefile) {
            Set-CimInstance -InputObject $cs -Property @{ AutomaticManagedPagefile = $true } -ErrorAction Stop
            Add-Action "Memory: let Windows manage the page file size automatically again (a too-small page file causes crashes and slowdowns)."
            Add-Undo "Page file: System Properties > Advanced > Performance Settings > Advanced > Virtual memory > Change."
        } else { Write-TU "Page file is already managed by Windows." 'DarkGray' }
    } catch { Write-TU "Page file check failed: $($_.Exception.Message)" 'Yellow' }

    # --- Storage Sense ---
    try {
        $sp = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
        Backup-RegKey 'HKCU\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
        Set-Reg $sp '01' 1
        Set-Reg $sp '2048' 30
        Set-Reg $sp '04' 1
        Set-Reg $sp '08' 1
        Set-Reg $sp '256' 30
        Add-Action "Storage Sense: turned on so Windows deletes temporary files and Recycle Bin items older than 30 days once a month (Downloads folder is NOT touched)."
        Add-Undo "Storage Sense: Settings > System > Storage > Storage Sense."
    } catch { Write-TU "Storage Sense step failed: $($_.Exception.Message)" 'Yellow' }

    # --- Browsers: don't keep running after closing ---
    try {
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'StartupBoostEnabled' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'BackgroundModeEnabled' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Google\Chrome' 'BackgroundModeEnabled' 0
        Add-Action "Browsers: Edge and Chrome no longer keep running in the background after you close them (frees memory)."
        Add-Undo "Browser background mode: delete StartupBoostEnabled/BackgroundModeEnabled under HKLM\SOFTWARE\Policies\Microsoft\Edge and HKLM\SOFTWARE\Policies\Google\Chrome."
    } catch { Write-TU "Browser policy step failed: $($_.Exception.Message)" 'Yellow' }

    Add-Action "Some of these speed settings take effect after the restart at the end."
}

# ---------------------------------------------------------------------------
# 4. Minecraft Java tuning
# ---------------------------------------------------------------------------
function Invoke-MinecraftTune {
    $mc = Join-Path $env:APPDATA '.minecraft'
    if (-not (Test-Path -LiteralPath $mc)) { Add-Action "Minecraft (Java Edition) folder was not found, so Minecraft settings were not changed."; return }

    # Close Minecraft so it does not overwrite our edits.
    Get-Process -Name 'MinecraftLauncher', 'Minecraft' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-Process -Name 'javaw' -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -like 'Minecraft*' } | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2

    $ram = 0
    try { $ram = [double]$TU_Info.RamGB } catch {}
    if (-not $ram -or $ram -le 0) {
        try { $ram = [math]::Round((Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory / 1GB, 1) } catch { $ram = 0 }
    }
    $xmx = $null
    if ($ram -gt 0 -and $ram -lt 6) {
        Add-Finding ("This laptop has only {0} GB of memory (RAM), which is the main reason Minecraft and browsing are slow. Adding RAM (8-16 GB) is the single biggest upgrade if the laptop allows it; ask a computer shop." -f $ram)
    } elseif ($ram -ge 6 -and $ram -lt 10) { $xmx = '3G' }
    elseif ($ram -ge 10) { $xmx = '4G' }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $bk = Join-Path $TU_Backup 'minecraft'
    New-Item -ItemType Directory -Path $bk -Force | Out-Null

    # --- launcher_profiles.json: memory + garbage collector flags ---
    $lp = Join-Path $mc 'launcher_profiles.json'
    if ($xmx -and (Test-Path -LiteralPath $lp)) {
        $lpBak = Join-Path $bk 'launcher_profiles.json'
        try {
            Copy-Item -LiteralPath $lp -Destination $lpBak -Force -ErrorAction Stop
            $raw = [IO.File]::ReadAllText($lp)
            $json = $raw | ConvertFrom-Json -ErrorAction Stop
            $count = 0
            if ($json.profiles) {
                foreach ($prop in $json.profiles.PSObject.Properties) {
                    $p = $prop.Value
                    if (-not $p) { continue }
                    $ja = $null
                    if ($p.PSObject.Properties['javaArgs']) { $ja = [string]$p.javaArgs }
                    if ($ja -and $ja -match '-Xmx\S+') { $new = $ja -replace '-Xmx\S+', "-Xmx$xmx" }
                    elseif ($ja) { $new = "-Xmx$xmx " + $ja }
                    else { $new = "-Xmx$xmx -XX:+UnlockExperimentalVMOptions -XX:+UseG1GC -XX:G1NewSizePercent=20 -XX:G1ReservePercent=20 -XX:MaxGCPauseMillis=50 -XX:G1HeapRegionSize=32M" }
                    if ($p.PSObject.Properties['javaArgs']) { $p.javaArgs = $new } else { $p | Add-Member -NotePropertyName 'javaArgs' -NotePropertyValue $new -Force }
                    $count++
                }
            }
            if ($count -gt 0) {
                $out = $json | ConvertTo-Json -Depth 50
                [IO.File]::WriteAllText($lp, $out, $utf8)
                $ok = $false
                try { $null = ([IO.File]::ReadAllText($lp) | ConvertFrom-Json -ErrorAction Stop); $ok = $true } catch {}
                if ($ok) {
                    Add-Action ("Minecraft: gave the game {0} of memory and smoother garbage-collection settings in {1} launcher profile(s)." -f $xmx, $count)
                    Add-Undo "Minecraft launcher memory: in the launcher go to Installations > Edit > More options > JVM arguments, or restore $lpBak to $lp."
                } else {
                    Copy-Item -LiteralPath $lpBak -Destination $lp -Force -ErrorAction SilentlyContinue
                    Write-TU "Minecraft profile file did not validate - original restored." 'Yellow'
                }
            }
        } catch {
            if (Test-Path -LiteralPath $lpBak) { Copy-Item -LiteralPath $lpBak -Destination $lp -Force -ErrorAction SilentlyContinue }
            Write-TU "Could not update Minecraft launcher profiles: $($_.Exception.Message)" 'Yellow'
        }
    }

    # --- options.txt: lighter in-game graphics ---
    $opt = Join-Path $mc 'options.txt'
    if (Test-Path -LiteralPath $opt) {
        try {
            $optBak = Join-Path $bk 'options.txt'
            Copy-Item -LiteralPath $opt -Destination $optBak -Force -ErrorAction Stop
            $raw = [IO.File]::ReadAllText($opt)
            $nl = "`n"; if ($raw -match "`r`n") { $nl = "`r`n" }
            $lines = $raw -split "`r?`n"
            $fixed = @{ 'entityShadows' = 'false'; 'biomeBlendRadius' = '0'; 'particles' = '1'; 'graphicsMode' = '0'; 'fancyGraphics' = 'false'; 'enableVsync' = 'false' }
            $changed = 0
            for ($i = 0; $i -lt $lines.Count; $i++) {
                $ln = $lines[$i]
                $idx = $ln.IndexOf(':')
                if ($idx -lt 1) { continue }
                $k = $ln.Substring(0, $idx); $v = $ln.Substring($idx + 1)
                $nv = $null
                if ($k -eq 'renderDistance') { $n = 0; if ([int]::TryParse($v, [ref]$n) -and $n -gt 8) { $nv = '8' } }
                elseif ($k -eq 'simulationDistance') { $n = 0; if ([int]::TryParse($v, [ref]$n) -and $n -gt 6) { $nv = '6' } }
                elseif ($fixed.ContainsKey($k)) { if ($v -ne $fixed[$k]) { $nv = $fixed[$k] } }
                if ($null -ne $nv) { $lines[$i] = "$k`:$nv"; $changed++ }
            }
            if ($changed -gt 0) {
                [IO.File]::WriteAllText($opt, ($lines -join $nl), $utf8)
                Add-Action "Minecraft: switched in-game graphics to faster settings (Fast graphics, render distance 8, simulation distance 6, fewer particles, no entity shadows, VSync off)."
                Add-Undo "Minecraft graphics: change them in-game under Options > Video Settings, or restore $optBak."
            }
        } catch { Write-TU "Could not update Minecraft options: $($_.Exception.Message)" 'Yellow' }
    }

    Add-Finding "Tip for Minecraft: the free 'Sodium' mod often doubles or triples FPS on older laptops. Install the Fabric loader from fabricmc.net, then download Sodium from modrinth.com/mod/sodium and put it in the .minecraft\mods folder. (Not installed automatically.)"
}

# ---------------------------------------------------------------------------
# 5. Drive optimisation (TRIM for SSD, defrag for HDD)
# ---------------------------------------------------------------------------
function Invoke-DriveOptimize {
    $drive = $TU_SysDrive + ':'
    Write-TU "Optimizing drive $drive (may take a while on a hard drive)..." 'Cyan'
    $code = Invoke-Exe 'defrag.exe' "$drive /O /U" 120
    $type = $TU_Info.DiskType
    if ($code -eq -1) {
        Add-Action "Drive optimization of $drive started but did not finish within 2 hours; Windows will continue it automatically during its weekly maintenance."
    } elseif ($type -eq 'HDD') {
        Add-Action "Drive: defragmented the hard drive $drive so files load faster."
    } elseif ($type -eq 'SSD') {
        Add-Action "Drive: ran TRIM on the SSD $drive so it stays fast (SSDs are not defragmented)."
    } else {
        Add-Action "Drive: optimized $drive (Windows chose defrag or TRIM to suit the drive type)."
    }
}
# ============================================================================
#  Laptop TuneUp - main sequence
# ============================================================================
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Laptop TuneUp must be run as administrator.' -ForegroundColor Red
    Set-TUStatus 'ERROR|0|Laptop TuneUp needs administrator rights. Close it and open it again, then click Yes.'
    exit 1
}

$Host.UI.RawUI.WindowTitle = 'Laptop TuneUp - working, please do not close'
Set-KeepAwake $true
$runTimer = [Diagnostics.Stopwatch]::StartNew()

$steps = @(
    @('Checking the laptop',                         { Invoke-Diagnostics }),
    @('Making a restore point (safety backup)',      { Invoke-RestorePoint }),
    @('Repairing Windows system files',              { Invoke-WindowsRepair }),
    @('Scanning for viruses and adware',             { Invoke-SecurityCleanup }),
    @('Preparing Windows Update',                    { Invoke-PreUpdateClean }),
    @('Installing Windows and driver updates',       { Invoke-WindowsUpdate }),
    @('Updating installed apps',                     { Invoke-AppUpdates }),
    @('Removing junk apps',                          { Invoke-Debloat }),
    @('Turning off unneeded startup programs',       { Invoke-StartupCleanup }),
    @('Turning off ads and background activity',     { Invoke-PrivacyBackground }),
    @('Deep cleaning junk files',                    { Invoke-DeepClean }),
    @('Tuning Windows for speed and games',          { Invoke-PerformanceTune }),
    @('Tuning Minecraft',                            { Invoke-MinecraftTune }),
    @('Optimizing the drive',                        { Invoke-DriveOptimize }),
    @('Writing the report',                          { Write-FinalReport })
)
$total = $steps.Count
for ($i = 0; $i -lt $total; $i++) {
    $name = $steps[$i][0]
    Set-TUStatus ("{0}|{1}|{2}" -f ($i + 1), $total, $name)
    Invoke-Step $name $steps[$i][1]
}

Set-KeepAwake $false
Write-TU ("All done in {0:N0} minutes." -f $runTimer.Elapsed.TotalMinutes) 'Green'
if ($TU_Errors.Count -gt 0) { Write-TU ("{0} step(s) had problems; see the report." -f $TU_Errors.Count) 'Yellow' }
try { Stop-Transcript | Out-Null } catch {}
Set-TUStatus ("DONE|{0}|{1}" -f $total, $TU_Report)

if (-not $NoReboot -and -not $CI) {
    & shutdown.exe /r /t 300 /c "Laptop TuneUp is finished. The laptop will restart in 5 minutes to finish the repairs. Save anything you have open." | Out-Null
}
exit 0
