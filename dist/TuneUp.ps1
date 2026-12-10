# ============================================================================
#  Laptop TuneUp - core helpers (loaded first; modules are appended after this)
# ============================================================================
param([switch]$NoReboot, [switch]$CI, [string]$Skip = '', [switch]$QuickFix)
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
# Flags built as UInt32 explicitly: in PowerShell 5.1 a literal like 0x80000041 becomes a negative Int32 and the call fails.
function Set-KeepAwake([bool]$On) {
    try {
        if ($On) { [void][TU.Power]::SetThreadExecutionState([Convert]::ToUInt32('80000041', 16)) }   # CONTINUOUS | SYSTEM_REQUIRED | AWAYMODE
        else     { [void][TU.Power]::SetThreadExecutionState([Convert]::ToUInt32('80000000', 16)) }
    } catch { Write-TU "Could not change sleep settings: $($_.Exception.Message)" 'DarkYellow' }
}

# CI / test mode: cap every long-running tool so the whole run finishes quickly on a test machine.
$Global:TU_MaxTimeoutMin = 0
if ($CI) { $Global:TU_MaxTimeoutMin = 2 }

# Progress for the window (Gui.ps1 polls this file): "<step>|<total>|<name>" or "DONE|<total>|<report path>"
$Global:TU_Status = Join-Path $TU_Root 'status.txt'
function Set-TUStatus([string]$Text) {
    for ($i = 0; $i -lt 5; $i++) { try { [IO.File]::WriteAllText($TU_Status, $Text); return } catch { Start-Sleep -Milliseconds 200 } }
}

# Things the user unticked on the review screen (comma list of keys:
# TempFiles, BrowserCache, RecycleBin, CrashDumps, DiskCleanup, JunkApps, Adware, StartupApps)
$Global:TU_Skip = @($Skip -split '[,; ]+' | Where-Object { $_ })
function Test-TUSkip([string]$Key) { return ($Global:TU_Skip -contains $Key) }
if ($TU_Skip.Count -gt 0) { Write-TU ("User chose to keep: " + ($TU_Skip -join ', ')) 'Cyan' }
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
# ============================================================================
#  15-bottleneck: MEASURE what is really holding this laptop back
#  (CPU throttling under load, drive speed, memory pressure, graphics, power)
#  and turn it into a plain-English verdict with what to buy / do.
#  Runs right after Invoke-Diagnostics. About 2-3 minutes in total.
# ============================================================================

# ---------- small helpers (prefixed TUBn to avoid clashes) ----------

function ConvertTo-TUBnAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[^\x09\x0A\x0D\x20-\x7E]', '?')
}

function ConvertTo-TUBnDouble([string]$Text) {
    $v = 0.0
    $t = ([string]$Text).Trim() -replace ',', '.'
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

function Get-TUBnAverage($Values) {
    $a = @($Values | Where-Object { $_ -ne $null })
    if ($a.Count -eq 0) { return $null }
    return [math]::Round((($a | Measure-Object -Average).Average), 0)
}

# Short-test mode (CI / capped timeouts): keep everything brief.
function Test-TUBnShort { return [bool]($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0) }

# Highest temperature (C) Windows will tell us, or $null. Tries two sources.
function Get-TUBnTempC {
    $max = $null
    try {
        foreach ($t in @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop)) {
            $c = [math]::Round(($t.CurrentTemperature / 10.0) - 273.15, 0)
            if ($c -gt 0 -and $c -lt 130 -and ($max -eq $null -or $c -gt $max)) { $max = $c }
        }
    } catch {}
    if ($max -eq $null) {
        try {
            foreach ($t in @(Get-CimInstance Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction Stop)) {
                $k = 0.0
                if ($t.HighPrecisionTemperature) { $k = $t.HighPrecisionTemperature / 10.0 } elseif ($t.Temperature) { $k = [double]$t.Temperature }
                if ($k -le 0) { continue }
                $c = [math]::Round($k - 273.15, 0)
                if ($c -gt 0 -and $c -lt 130 -and ($max -eq $null -or $c -gt $max)) { $max = $c }
            }
        } catch {}
    }
    return $max
}

# One CPU sample: @{ Perf; Util; Time } (any can be $null). $Mode is [ref] 'Counter' or 'Cim'.
function Get-TUBnCpuSample([ref]$Mode, [int]$IntervalSec = 2) {
    $r = @{ Perf = $null; Util = $null; Time = $null }
    if ($Mode.Value -eq 'Counter') {
        try {
            # '% Processor Utility' does not exist on older builds; if the combined query fails, retry without it once.
            if (-not $Global:TU_BnCpuPaths) {
                $Global:TU_BnCpuPaths = @('\Processor Information(_Total)\% Processor Performance',
                                          '\Processor Information(_Total)\% Processor Utility',
                                          '\Processor(_Total)\% Processor Time')
            }
            $s = Get-Counter -Counter $Global:TU_BnCpuPaths -SampleInterval $IntervalSec -MaxSamples 1 -ErrorAction SilentlyContinue
            if ((-not $s -or -not $s.CounterSamples) -and $Global:TU_BnCpuPaths.Count -eq 3) {
                $Global:TU_BnCpuPaths = @($Global:TU_BnCpuPaths[0], $Global:TU_BnCpuPaths[2])
                $s = Get-Counter -Counter $Global:TU_BnCpuPaths -SampleInterval $IntervalSec -MaxSamples 1 -ErrorAction SilentlyContinue
            }
            if ($s -and $s.CounterSamples) {
                foreach ($cs in $s.CounterSamples) {
                    $p = [string]$cs.Path
                    if ($p -like '*% processor performance') { $r.Perf = [double]$cs.CookedValue }
                    elseif ($p -like '*% processor utility') { $r.Util = [double]$cs.CookedValue }
                    elseif ($p -like '*% processor time')    { $r.Time = [double]$cs.CookedValue }
                }
            }
        } catch {}
        if ($r.Perf -eq $null) { $Mode.Value = 'Cim'; Write-TU 'Speed counters not available in this Windows language - using the WMI fallback.' 'DarkGray' }
        else { return $r }
    }
    try {
        Start-Sleep -Seconds $IntervalSec
        $c = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1
        if ($c) {
            $r.Perf = [double]$c.PercentProcessorPerformance
            if ($c.PSObject.Properties.Name -contains 'PercentProcessorUtility') { $r.Util = [double]$c.PercentProcessorUtility }
            $r.Time = [double]$c.PercentProcessorTime
        }
    } catch {}
    return $r
}

# Run winsat disk with a timeout; returns its text output (string) or ''.
function Invoke-TUBnWinsatDisk([string]$Drive, [int]$TimeoutMin = 4) {
    if ((Test-TUBnShort) -and $TimeoutMin -gt $Global:TU_MaxTimeoutMin) { $TimeoutMin = $Global:TU_MaxTimeoutMin }
    $exe = Join-Path $env:windir 'Sysnative\winsat.exe'
    if (-not (Test-Path -LiteralPath $exe)) { $exe = Join-Path $env:windir 'System32\winsat.exe' }
    if (-not (Test-Path -LiteralPath $exe)) { Write-TU 'winsat (Windows built-in benchmark) is not available.' 'DarkGray'; return '' }
    $out = Join-Path $env:TEMP ('tu_winsat_' + [guid]::NewGuid().ToString('N') + '.txt')
    $err = $out + '.err'
    try {
        Write-TU "Measuring drive speed with the Windows benchmark (up to $TimeoutMin min)..." 'DarkGray'
        $p = Start-Process -FilePath $exe -ArgumentList ("disk -drive {0}" -f $Drive.ToLower()) -NoNewWindow -PassThru `
                -RedirectStandardOutput $out -RedirectStandardError $err -ErrorAction Stop
        $null = $p.Handle
        if (-not $p.WaitForExit($TimeoutMin * 60000)) {
            try { $p.Kill() } catch {}
            Write-TU 'The drive benchmark took too long and was stopped.' 'Yellow'
        }
        $txt = ''
        if (Test-Path -LiteralPath $out) { $txt += [IO.File]::ReadAllText($out) }
        if (Test-Path -LiteralPath $err) { $txt += "`n" + [IO.File]::ReadAllText($err) }
        return $txt
    } catch { Write-TU "Could not run winsat: $($_.Exception.Message)" 'DarkYellow'; return '' }
    finally { Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue }
}

# Fallback drive test with a 256 MB temp file. Returns @{ SeqReadMBs; SeqWriteMBs; RandReadMBs } (values may be $null).
function Invoke-TUBnFileDiskTest {
    $res = @{ SeqReadMBs = $null; SeqWriteMBs = $null; RandReadMBs = $null }
    $sizeMB = 256
    if (Test-TUBnShort) { $sizeMB = 64 }
    try { if ((Get-FreeGB) -lt 2) { Write-TU 'Not enough free space for the drive speed test - skipped.' 'DarkGray'; return $res } } catch {}
    $file = Join-Path $env:TEMP ('tu_disktest_' + [guid]::NewGuid().ToString('N') + '.bin')
    $noBuffering = [IO.FileOptions]0x20000000   # FILE_FLAG_NO_BUFFERING: bypass the Windows file cache (if allowed)
    $fs = $null
    try {
        $chunk = New-Object byte[] (1MB)
        (New-Object Random).NextBytes($chunk)
        # --- sequential write (write-through) ---
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $fs = New-Object IO.FileStream($file, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None, 1MB, [IO.FileOptions]::WriteThrough)
        for ($i = 0; $i -lt $sizeMB; $i++) {
            $fs.Write($chunk, 0, $chunk.Length)
            if ($sw.Elapsed.TotalSeconds -gt 60) { break }
        }
        $fs.Flush($true); $written = $fs.Length; $fs.Dispose(); $fs = $null
        $sw.Stop()
        if ($sw.Elapsed.TotalSeconds -gt 0) { $res.SeqWriteMBs = [math]::Round(($written / 1MB) / $sw.Elapsed.TotalSeconds, 1) }

        # --- open for reading: try uncached first, fall back to normal ---
        $opts = @(($noBuffering -bor [IO.FileOptions]::SequentialScan), [IO.FileOptions]::SequentialScan)
        foreach ($o in $opts) {
            try {
                $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 4096, $o)
                $sw = [Diagnostics.Stopwatch]::StartNew(); $total = 0
                while ($true) {
                    $n = $fs.Read($chunk, 0, $chunk.Length)
                    if ($n -le 0) { break }
                    $total += $n
                    if ($sw.Elapsed.TotalSeconds -gt 45) { break }
                }
                $sw.Stop(); $fs.Dispose(); $fs = $null
                if ($sw.Elapsed.TotalSeconds -gt 0 -and $total -gt 0) { $res.SeqReadMBs = [math]::Round(($total / 1MB) / $sw.Elapsed.TotalSeconds, 1) }
                break
            } catch { if ($fs) { try { $fs.Dispose() } catch {}; $fs = $null } }
        }

        # --- 2000 random 4K reads ---
        $opts = @(($noBuffering -bor [IO.FileOptions]::RandomAccess), [IO.FileOptions]::RandomAccess)
        $blocks = [int]($written / 4096)
        if ($blocks -gt 0) {
            foreach ($o in $opts) {
                try {
                    $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 4096, $o)
                    $buf = New-Object byte[] 4096
                    $rnd = New-Object Random
                    $sw = [Diagnostics.Stopwatch]::StartNew(); $reads = 0
                    for ($i = 0; $i -lt 2000; $i++) {
                        $null = $fs.Seek([int64]$rnd.Next(0, $blocks) * 4096, [IO.SeekOrigin]::Begin)
                        $null = $fs.Read($buf, 0, 4096)
                        $reads++
                        if ($sw.Elapsed.TotalSeconds -gt 45) { break }
                    }
                    $sw.Stop(); $fs.Dispose(); $fs = $null
                    if ($sw.Elapsed.TotalSeconds -gt 0 -and $reads -gt 0) { $res.RandReadMBs = [math]::Round(($reads * 4096 / 1MB) / $sw.Elapsed.TotalSeconds, 2) }
                    break
                } catch { if ($fs) { try { $fs.Dispose() } catch {}; $fs = $null } }
            }
        }
    } catch { Write-TU "Drive speed test failed: $($_.Exception.Message)" 'DarkYellow' }
    finally {
        if ($fs) { try { $fs.Dispose() } catch {} }
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    return $res
}

# Wrap text to a width with an indent (for the report).
function Format-TUBnWrap([string]$Text, [int]$Width = 92, [string]$Indent = '    ') {
    $out = New-Object System.Collections.Generic.List[string]
    $line = ''
    foreach ($w in ($Text -split '\s+')) {
        if (-not $w) { continue }
        if ($line.Length -gt 0 -and ($line.Length + 1 + $w.Length) -gt ($Width - $Indent.Length)) { $out.Add($Indent + $line); $line = $w }
        elseif ($line.Length -gt 0) { $line += ' ' + $w }
        else { $line = $w }
    }
    if ($line) { $out.Add($Indent + $line) }
    return ($out -join "`r`n")
}

# ---------- the measurement ----------

function Invoke-BottleneckTest {
    $short = Test-TUBnShort
    $M = @{}                         # raw measurements for the report
    $TU_Info.BottleneckMeasurements = $M
    $TU_Info.CpuThrottle = 'Unknown'
    $TU_Info.DiskVerdict = 'Unknown'
    $TU_Info.MemVerdict  = 'Unknown'
    $TU_Info.TopProcesses = @()
    $logical = 0; $baseMHz = 0; $cpuName = [string]$TU_Info.CPU; $cores = 0

    Write-TU 'Measuring what is really slowing this laptop down (about 2-3 minutes)...' 'Cyan'

    # ---- a. Power source ----
    try {
        $onBatt = $false
        if ($TU_Info.ContainsKey('OnBattery')) { $onBatt = [bool]$TU_Info.OnBattery } else { $onBatt = Test-TUOnBattery }
        $M.OnBattery = $onBatt
        if ($onBatt) { Write-TU 'Running on battery: laptops slow themselves down a lot on battery.' 'Yellow' }
    } catch {}

    # ---- d. Memory pressure (measured first, while the PC is otherwise idle) ----
    try {
        $avail = @(); $pages = @(); $commit = @()
        $n = 3; if ($short) { $n = 2 }
        for ($i = 0; $i -lt $n; $i++) {
            try {
                $memSample = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
                $avail += [double]$memSample.AvailableMBytes; $pages += [double]$memSample.PagesPersec; $commit += [double]$memSample.CommittedBytes
            } catch {}
            if ($i -lt ($n - 1)) { Start-Sleep -Seconds 1 }
        }
        if ($avail.Count -gt 0) {
            $M.AvailMB    = [math]::Round(($avail | Measure-Object -Average).Average, 0)
            $M.PagesSec   = [math]::Round(($pages | Measure-Object -Average).Average, 0)
            $M.CommitGB   = [math]::Round((($commit | Measure-Object -Average).Average) / 1GB, 1)
        }
        try {
            $top = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'Idle' } |
                Group-Object Name | ForEach-Object {
                    $ws = ($_.Group | Measure-Object WorkingSet64 -Sum).Sum
                    New-Object PSObject -Property @{ Name = $_.Name; MB = [math]::Round($ws / 1MB, 0); Count = $_.Count }
                } | Sort-Object MB -Descending | Select-Object -First 5
            $TU_Info.TopProcesses = @($top | ForEach-Object {
                $s = "{0}: {1} MB" -f $_.Name, $_.MB
                if ($_.Count -gt 1) { $s += " ($($_.Count) processes)" }
                ConvertTo-TUBnAscii $s
            })
        } catch {}
        # RAM slots / type for buying advice
        try {
            $sticks = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
            $M.RamSticks = $sticks.Count
            $M.RamSlots  = [int](Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop | Measure-Object MemoryDevices -Sum).Sum
            $st = $sticks | Select-Object -First 1
            if ($st) {
                $type = ''
                switch ([int]$st.SMBIOSMemoryType) { 24 { $type = 'DDR3' } 26 { $type = 'DDR4' } 34 { $type = 'DDR5' } 35 { $type = 'LPDDR5' } 30 { $type = 'LPDDR4' } 29 { $type = 'LPDDR3' } }
                $ff = ''; if ([int]$st.FormFactor -eq 12) { $ff = 'SODIMM (laptop stick)' }
                $M.RamType = (($type + ' ' + $ff).Trim())
                if ($st.Speed) { $M.RamSpeed = [int]$st.Speed }
                $M.RamSoldered = ($type -like 'LPDDR*')
            }
        } catch {}

        $ram = [double]$TU_Info.RamGB
        $commitPct = $null
        if ($ram -gt 0 -and $M.CommitGB) { $commitPct = [math]::Round(100.0 * $M.CommitGB / $ram, 0); $M.CommitPct = $commitPct }
        if ($ram -gt 0 -and $ram -le 4.1) { $TU_Info.MemVerdict = 'Too little RAM' }
        elseif ($ram -gt 0 -and $ram -le 8.1 -and (($M.AvailMB -ne $null -and $M.AvailMB -lt 1536) -or ($commitPct -ne $null -and $commitPct -gt 90))) { $TU_Info.MemVerdict = 'Low RAM' }
        elseif ($ram -gt 0) { $TU_Info.MemVerdict = 'OK' }
        if ($M.AvailMB -ne $null) { Write-TU ("Memory: {0} GB, {1} MB free, {2} GB committed, {3} page reads/s -> {4}" -f $ram, $M.AvailMB, $M.CommitGB, $M.PagesSec, $TU_Info.MemVerdict) 'White' }
        else { Write-TU ("Memory: {0} GB -> {1}" -f $ram, $TU_Info.MemVerdict) 'White' }
    } catch { Write-TU "Memory check skipped: $($_.Exception.Message)" 'DarkYellow' }

    # ---- c(1). Disk busy at idle + what is hammering it ----
    try {
        $idle = @(); $lat = @()
        $secs = 10; if ($short) { $secs = 4 }
        $ok = $false
        try {
            $s = Get-Counter -Counter @('\PhysicalDisk(_Total)\% Idle Time', '\PhysicalDisk(_Total)\Avg. Disk sec/Read') -SampleInterval 1 -MaxSamples $secs -ErrorAction SilentlyContinue
            foreach ($smp in @($s)) {
                foreach ($cs in @($smp.CounterSamples)) {
                    if ([string]$cs.Path -like '*% idle time') { $idle += [math]::Min(100, [double]$cs.CookedValue) }
                    elseif ([string]$cs.Path -like '*avg. disk sec/read') { $lat += [double]$cs.CookedValue * 1000 }
                }
            }
            if ($idle.Count -gt 0) { $ok = $true }
        } catch {}
        if (-not $ok) {
            for ($i = 0; $i -lt $secs; $i++) {
                try {
                    $d = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop
                    $idle += [math]::Min(100, [double]$d.PercentIdleTime)
                } catch { break }
                Start-Sleep -Seconds 1
            }
        }
        if ($idle.Count -gt 0) { $M.DiskIdlePct = Get-TUBnAverage $idle }
        if ($lat.Count -gt 0) { $M.DiskLatencyMs = [math]::Round(($lat | Measure-Object -Average).Average, 1) }
        # Who is using the disk / CPU right now (PerfProc is rate data; one query is enough for a rough picture)
        try {
            $procs = @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop | Where-Object { $_.Name -notin @('_Total', 'Idle') })
            $M.TopDiskUsers = @($procs | Sort-Object IODataBytesPersec -Descending | Select-Object -First 3 | Where-Object { $_.IODataBytesPersec -gt 512KB } |
                ForEach-Object { ConvertTo-TUBnAscii ("{0}: {1:N1} MB/s" -f ($_.Name -replace '#\d+$', ''), ($_.IODataBytesPersec / 1MB)) })
            $lp = [math]::Max(1, [int]$env:NUMBER_OF_PROCESSORS)
            $M.TopCpuUsers = @($procs | Sort-Object PercentProcessorTime -Descending | Select-Object -First 3 | Where-Object { $_.PercentProcessorTime -gt (5 * $lp) } |
                ForEach-Object { ConvertTo-TUBnAscii ("{0}: {1}%" -f ($_.Name -replace '#\d+$', ''), [math]::Round($_.PercentProcessorTime / $lp, 0)) })
        } catch {}
        if ($M.DiskIdlePct -ne $null) { Write-TU ("Drive idle {0}% of the time while nothing was running (read delay {1} ms)" -f $M.DiskIdlePct, $M.DiskLatencyMs) 'White' }
    } catch { Write-TU "Drive activity check skipped: $($_.Exception.Message)" 'DarkYellow' }

    # ---- b. CPU throttling test ----
    $jobs = @()
    try {
        $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop
        foreach ($c in @($cpu)) { $logical += [int]$c.NumberOfLogicalProcessors; $cores += [int]$c.NumberOfCores }
        $baseMHz = [int](@($cpu)[0].MaxClockSpeed)
        if (-not $cpuName) { $cpuName = ([string]@($cpu)[0].Name -replace '\s+', ' ').Trim() }
    } catch {}
    if ($logical -le 0) { $logical = [math]::Max(1, [int]$env:NUMBER_OF_PROCESSORS) }
    $M.LogicalCPUs = $logical; $M.Cores = $cores; $M.BaseMHz = $baseMHz
    try {
        $sampleSec = 60; if ($short) { $sampleSec = 20 }
        $tempIdle = Get-TUBnTempC
        if ($tempIdle -ne $null) { $M.TempIdleC = $tempIdle }

        # Every job stops by itself at this moment even if we could not stop it.
        $endTicks = [DateTime]::UtcNow.AddSeconds($sampleSec + 45).Ticks
        $burn = {
            param([int64]$EndTicks)
            $x = 0.0
            while ([DateTime]::UtcNow.Ticks -lt $EndTicks) {
                for ($i = 1; $i -lt 200000; $i++) { $x = [math]::Sqrt($x + $i) * 1.0000001 }
            }
        }
        Write-TU ("Stress-testing the processor for about {0} seconds ({1} threads at full load)..." -f $sampleSec, $logical) 'DarkGray'
        for ($i = 0; $i -lt $logical; $i++) {
            try { $jobs += Start-Job -ScriptBlock $burn -ArgumentList $endTicks -ErrorAction Stop } catch {}
        }
        if ($jobs.Count -eq 0) { throw 'could not start the load test' }

        $mode = 'Counter'
        # Wait (max 25 s) until the processor is actually busy.
        $warm = [Diagnostics.Stopwatch]::StartNew()
        while ($warm.Elapsed.TotalSeconds -lt 25) {
            $smp = Get-TUBnCpuSample ([ref]$mode) 1
            if ($smp.Time -ne $null -and $smp.Time -ge 85) { break }
        }

        $samples = New-Object System.Collections.Generic.List[object]
        $maxLoadTemp = $null
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $k = 0
        while ($sw.Elapsed.TotalSeconds -lt $sampleSec) {
            $smp = Get-TUBnCpuSample ([ref]$mode) 2
            $smp.T = $sw.Elapsed.TotalSeconds
            $samples.Add($smp)
            if (($k % 3) -eq 0) {
                $t = Get-TUBnTempC
                if ($t -ne $null -and ($maxLoadTemp -eq $null -or $t -gt $maxLoadTemp)) { $maxLoadTemp = $t }
            }
            $k++
        }
        $total = $sw.Elapsed.TotalSeconds
        $earlyWin = 10; $lateWin = 20
        if ($short) { $earlyWin = 6; $lateWin = 8 }
        $early = @($samples | Where-Object { $_.T -le ($earlyWin + 0.5) })
        $late  = @($samples | Where-Object { $_.T -ge ($total - $lateWin) })
        $pE = Get-TUBnAverage ($early | ForEach-Object { $_.Perf })
        $pL = Get-TUBnAverage ($late  | ForEach-Object { $_.Perf })
        $busy = Get-TUBnAverage ($late | ForEach-Object { $_.Time })
        $TU_Info.CpuPerfEarly = $pE
        $TU_Info.CpuPerfLate  = $pL
        $M.CpuBusyPct = $busy
        if ($maxLoadTemp -ne $null) { $TU_Info.CpuLoadTempC = $maxLoadTemp }

        if ($pE -ne $null -and $pL -ne $null -and $pE -gt 0) {
            $drop = [math]::Round(100.0 * ($pE - $pL) / $pE, 0)
            $M.CpuDropPct = $drop
            if ($busy -ne $null -and $busy -lt 70) {
                $TU_Info.CpuThrottle = 'Unknown'
                Write-TU "The processor could not be fully loaded (only $busy% busy) - throttling result is not reliable." 'DarkYellow'
            }
            elseif ($pL -lt 60) { $TU_Info.CpuThrottle = 'Severe' }
            elseif ($drop -gt 25) { $TU_Info.CpuThrottle = 'Mild' }
            else { $TU_Info.CpuThrottle = 'None' }
            $mhzTxt = ''
            if ($baseMHz -gt 0) { $mhzTxt = (" (about {0} -> {1} MHz)" -f [math]::Round($baseMHz * $pE / 100), [math]::Round($baseMHz * $pL / 100)) }
            Write-TU ("Processor speed under load: {0}% -> {1}% of its rated speed{2}, busy {3}% -> throttling: {4}" -f $pE, $pL, $mhzTxt, $busy, $TU_Info.CpuThrottle) 'White'
        } else {
            Write-TU 'Could not read the processor speed counters - throttling test skipped.' 'DarkYellow'
        }
    } catch { Write-TU "Processor test skipped: $($_.Exception.Message)" 'DarkYellow' }
    finally {
        foreach ($j in $jobs) {
            try { Stop-Job -Job $j -ErrorAction SilentlyContinue } catch {}
            try { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue } catch {}
        }
        $jobs = @()
    }

    # ---- c(2). Drive speed ----
    try {
        $wtxt = Invoke-TUBnWinsatDisk $TU_SysDrive 4
        if ($wtxt) {
            if ($wtxt -match 'Random 16\.0 Read\s+([\d\.,]+)\s*MB/s')       { $TU_Info.DiskRandReadMBs = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Sequential 64\.0 Read\s+([\d\.,]+)\s*MB/s')   { $TU_Info.DiskSeqReadMBs  = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Sequential 64\.0 Write\s+([\d\.,]+)\s*MB/s')  { $M.DiskSeqWriteMBs       = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Average Read Time with Sequential Writes\s+([\d\.,]+)\s*ms') { $M.DiskReadUnderWriteMs = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Latency: 95th Percentile\s+([\d\.,]+)\s*ms')  { $M.DiskLat95Ms = ConvertTo-TUBnDouble $Matches[1] }
            if ($TU_Info.DiskRandReadMBs -ne $null) { $M.DiskMethod = 'Windows benchmark (winsat)' }
        }
        if ($TU_Info.DiskRandReadMBs -eq $null) {
            Write-TU 'Using the built-in file test to measure the drive instead...' 'DarkGray'
            $f = Invoke-TUBnFileDiskTest
            if ($f.RandReadMBs -ne $null) { $TU_Info.DiskRandReadMBs = $f.RandReadMBs }
            if ($f.SeqReadMBs  -ne $null) { $TU_Info.DiskSeqReadMBs  = $f.SeqReadMBs }
            if ($f.SeqWriteMBs -ne $null) { $M.DiskSeqWriteMBs = $f.SeqWriteMBs }
            $M.DiskMethod = 'file test (temporary file, deleted afterwards)'
        }
        $rr = $TU_Info.DiskRandReadMBs
        $slow = ($TU_Info.DiskType -eq 'HDD') -or ($rr -ne $null -and $rr -lt 5)
        $busyIdle = ($M.DiskIdlePct -ne $null -and $M.DiskIdlePct -lt 20)
        if ($slow -and $busyIdle) { $TU_Info.DiskVerdict = 'Slow drive, overloaded' }
        elseif ($slow) { $TU_Info.DiskVerdict = 'Slow drive' }
        elseif ($busyIdle) { $TU_Info.DiskVerdict = 'Drive overloaded' }
        elseif ($rr -ne $null) { $TU_Info.DiskVerdict = 'OK' }
        Write-TU ("Drive: random reads {0} MB/s, sequential reads {1} MB/s -> {2}" -f $rr, $TU_Info.DiskSeqReadMBs, $TU_Info.DiskVerdict) 'White'
    } catch { Write-TU "Drive speed test skipped: $($_.Exception.Message)" 'DarkYellow' }

    # ---- e/f. Build the ranked verdict ----
    $list = New-Object System.Collections.Generic.List[object]
    function _bn([int]$Score, [string]$Title, [string]$Explain, [string]$Fix, [string]$Cost) {
        $list.Add(@{ Score = $Score; Title = $Title; Explain = $Explain; Fix = $Fix; Cost = $Cost })
    }
    try {
        $age = $TU_Info.BiosAgeYears
        $ageTxt = ''; if ($age) { $ageTxt = " This laptop is roughly $([math]::Floor([double]$age)) years old." }

        # Failing drive
        if ($TU_Info.DiskHealth -and [string]$TU_Info.DiskHealth -ne 'OK') {
            _bn 100 'The drive may be failing - back up NOW' `
                ("Windows reports: " + ([string]$TU_Info.DiskHealth -replace '^Warning:\s*', '') + ". A failing drive is very slow (it keeps retrying reads) and can stop working any day, taking photos, saves and documents with it.") `
                'Copy photos, documents and game saves to a USB stick, external drive or OneDrive today. Then replace the drive with a new SSD and reinstall or clone Windows onto it.' `
                '$35-50 for a 500 GB SSD (a shop charges ~$40-80 to fit it and move Windows)'
        }

        # Slow drive
        $rr = $TU_Info.DiskRandReadMBs
        $measTxt = ''
        if ($rr -ne $null) {
            $x = ''; if ($rr -gt 0 -and $rr -lt 15) { $x = " - a normal SSD does 20-60 MB/s, so about {0}x slower" -f [math]::Max(1, [math]::Round(30.0 / $rr, 0)) }
            $measTxt = " (measured: small-file reads at $rr MB/s$x)"
        }
        if ($TU_Info.DiskType -eq 'HDD') {
            $extra = ''
            if ($M.DiskIdlePct -ne $null -and $M.DiskIdlePct -lt 20) { $extra = " Even with nothing open it was busy $([math]::Round(100 - $M.DiskIdlePct))% of the time." }
            _bn 90 'The hard drive is the main reason this laptop is slow' `
                ("Windows runs from an old spinning hard drive that reads small files dozens of times slower than an SSD$measTxt. Windows 11, browsers and games are constantly waiting on it. No software clean-up can fix this.$extra") `
                'Replace it with a 500 GB SATA SSD (e.g. Crucial MX500, Samsung 870 EVO, WD Blue) and clone Windows onto it. Any computer shop can do it, or about 20-30 min yourself with a SATA-to-USB adapter and free cloning software (follow a YouTube video for this laptop model). Expect startup and loading 3-5x faster.' `
                '$35-50 for the SSD (+ ~$10 USB adapter, or ~$40-80 at a shop)'
        } elseif ($rr -ne $null -and $rr -lt 5) {
            _bn 80 'The storage drive is much slower than it should be' `
                ("The drive reads small files far slower than a healthy SSD$measTxt. It is either a very cheap/old drive (eMMC or DRAM-less SSD), nearly worn out, or almost full. Everything that loads files waits on it.") `
                'If the drive is nearly full, free up space (keep at least 15% free). If it is still slow, replace it with a good 500 GB SSD (SATA or NVMe - check which one this laptop takes on crucial.com/store/advisor) and clone Windows onto it. Some cheap laptops have storage soldered on; then the only fix is a different laptop.' `
                '$35-60 for a good SSD'
        } elseif ($M.DiskIdlePct -ne $null -and $M.DiskIdlePct -lt 20) {
            $who = ''; if ($M.TopDiskUsers -and $M.TopDiskUsers.Count -gt 0) { $who = ' Busiest right then: ' + ($M.TopDiskUsers -join ', ') + '.' }
            _bn 55 'The drive was constantly busy even while the laptop was doing nothing' `
                ("With no programs open, the drive was busy $([math]::Round(100 - $M.DiskIdlePct))% of the time, so everything you open has to wait in line.$who This is often Windows Update, an antivirus scan or a sync app and may calm down after this tune-up and a restart.") `
                'After the tune-up and restart, open Task Manager (Ctrl+Shift+Esc), click the Disk column and see what is at the top. Uninstall or turn off anything you do not need there.' `
                'Free'
        }

        # On battery
        if ($M.OnBattery) {
            $sc = 45; if ($TU_Info.CpuThrottle -eq 'Severe') { $sc = 88 }
            _bn $sc 'It was running on battery, which slows the processor down' `
                'When unplugged, laptops cut the processor speed to save battery - often to half speed or less. Games and browsers feel much slower on battery.' `
                'Keep it plugged into the ORIGINAL charger (or one with the same watts printed on it) when gaming or doing anything heavy. A weak/cheap charger also makes it slow itself down.' `
                'Free (replacement charger ~$20-35 if the original is lost or weak)'
        }

        # CPU throttling
        $pE = $TU_Info.CpuPerfEarly; $pL = $TU_Info.CpuPerfLate
        $tTxt = ''; if ($TU_Info.CpuLoadTempC) { $tTxt = " It reached $($TU_Info.CpuLoadTempC) C." }
        if ($TU_Info.CpuThrottle -eq 'Severe') {
            $why = 'overheating (dust in the fan / dried-out thermal paste) or a power limit (on battery, weak charger, or a worn battery)'
            if ($M.OnBattery) { $why = 'running on battery (power limit), possibly made worse by heat' }
            _bn 85 'The processor slows itself down badly under load (throttling)' `
                ("Under full load it only ran at about $pL% of its rated speed (it started at $pE%).$tTxt That means it is being held back by $why. Games stutter and drop frames when this happens.$ageTxt") `
                'Plug in the original charger. Then clean the fan and vents with compressed air and replace the thermal paste (YouTube has guides for most models). Use it on a hard flat surface, never on a bed or blanket; a cooling pad helps.' `
                '~$10 for compressed air + thermal paste yourself, or a shop for ~$40-60; cooling pad ~$20-30'
        } elseif ($TU_Info.CpuThrottle -eq 'Mild') {
            _bn 60 'The processor overheats and slows down after a short time' `
                ("Its speed dropped from $pE% to $pL% of its rated speed within one minute of full load.$tTxt That is classic thermal throttling: the cooling cannot keep up, usually because of dust and old thermal paste. Games start fine and then get choppy.$ageTxt") `
                'Clean the fan and vents with compressed air and replace the thermal paste; use it on a hard flat surface or a cooling pad.' `
                '~$10 for compressed air + paste yourself, or a shop for ~$40-60'
        }

        # RAM
        $ramGB = [double]$TU_Info.RamGB
        $slotTxt = 'Check whether there is a free memory slot first.'
        if ($M.RamSoldered) { $slotTxt = 'This laptop appears to use soldered-on memory (LPDDR), which usually CANNOT be upgraded - check before buying.' }
        elseif ($M.RamSlots -gt 0 -and $M.RamSticks -gt 0) {
            if ($M.RamSlots -gt $M.RamSticks) { $slotTxt = "It has $($M.RamSlots) slots and only $($M.RamSticks) in use, so you can just add a stick." }
            else { $slotTxt = "All $($M.RamSlots) slot(s) are in use, so replace a stick with a bigger one (or buy a matched 2 x 8 GB kit)." }
        }
        $typeTxt = ''; if ($M.RamType) { $typeTxt = " It uses $($M.RamType) memory" + $(if ($M.RamSpeed) { " at $($M.RamSpeed) MHz" } else { '' }) + '.' }
        $memMeas = ''
        if ($M.AvailMB -ne $null) { $memMeas = " Only $([math]::Round($M.AvailMB / 1024.0, 1)) GB was free with nothing open" }
        if ($M.CommitPct -ne $null) { $memMeas += $(if ($memMeas) { ' and' } else { ' Windows had' }) + " $($M.CommitPct)% of the RAM size in use (the rest spills onto the drive)" }
        if ($memMeas) { $memMeas += '.' }
        if ($TU_Info.MemVerdict -eq 'Too little RAM') {
            _bn 82 "Only $ramGB GB of memory (RAM) - far too little for Windows 11" `
                ("Windows 11 alone uses about 3-4 GB. With a browser or a game open, the laptop runs out and keeps swapping to the drive, which makes everything freeze and stutter.$memMeas") `
                ("Upgrade to 8 GB (16 GB is better). $slotTxt$typeTxt Check the exact type with crucial.com/store/advisor.") `
                '$20-35 for an 8 GB stick, $35-60 for 16 GB'
        } elseif ($TU_Info.MemVerdict -eq 'Low RAM') {
            _bn 65 'Memory (RAM) is running out' `
                ("It has $ramGB GB of RAM and it is nearly all used.$memMeas When it runs out, Windows moves things to the drive and everything slows down - especially with a browser and a game open together.") `
                ("Add an 8 GB stick if there is a free slot (16 GB total is ideal). $slotTxt$typeTxt Check the exact type with crucial.com/store/advisor. Meanwhile, close browser tabs before gaming.") `
                '$20-35 for an 8 GB stick'
        }

        # Graphics
        $gpus = @($TU_Info.GPUs | Where-Object { $_ })
        $basic = @($gpus | Where-Object { $_ -match 'Microsoft Basic Display|Microsoft Basic Render' })
        $dedicated = @($gpus | Where-Object { $_ -match 'NVIDIA|GeForce|Quadro|RTX|GTX|Radeon RX|Radeon Pro|Radeon \d{3}M|Radeon R[579] M|FirePro|\bArc\b' })
        $intelInt = @($gpus | Where-Object { $_ -match 'Intel' -and $_ -notmatch '\bArc\b' })
        if ($basic.Count -gt 0 -and $dedicated.Count -eq 0 -and $intelInt.Count -eq 0) {
            _bn 78 'The graphics driver is missing' `
                'Windows is using its emergency "Microsoft Basic Display Adapter" driver, so the graphics chip is not being used at all. Games, videos and even scrolling are slow and choppy.' `
                'Run Windows Update (Settings > Windows Update > Advanced options > Optional updates > Driver updates) or download the graphics driver from the laptop maker''s support page for this exact model.' `
                'Free'
        } elseif ($gpus.Count -gt 0 -and $dedicated.Count -eq 0) {
            $g = ($gpus -join ', ')
            $weak = ($g -match 'HD Graphics|UHD Graphics|Radeon\(TM\) R[2-5]|Radeon R[2-5]|AMD Radeon\(TM\) Graphics|Vega [3-8]\b')
            # A built-in graphics chip is a limit, not something that changed - so it is a note, not a cause of the slowdown.
            Add-Finding ("Note: this laptop only has built-in graphics ($g), no separate graphics card. That has always limited how well demanding games run, but it does not explain the laptop getting slower than it used to be. In games, lower the resolution and graphics settings.")
        }

        # Weak / ancient CPU
        if ($cpuName -match 'Celeron|Pentium|Atom|\bA4-|\bA6-|\bA9-|\bE1-|\bE2-|Athlon Silver|Core\(TM\) i[357]-[234]\d{3}|Core\(TM\) i[357]-[56]\d{3}U|Core 2' -or ($logical -gt 0 -and $logical -le 2)) {
            _bn 50 'The processor is a basic, low-power chip' `
                ("The processor ($cpuName, $logical threads) is an entry-level or very old chip. It is slow at heavy work like games and many browser tabs no matter how well Windows is tuned.") `
                'Keep few programs open at once, use one browser with few tabs, and lower game settings. Upgrading the processor in a laptop is not possible.' `
                'No fix except a newer laptop (a good used one with an SSD and 8-16 GB RAM costs ~$200-350)'
        }

        # Battery
        if ($TU_Info.BatteryHealthPct -ne $null -and [double]$TU_Info.BatteryHealthPct -lt 50) {
            _bn 40 'The battery is worn out' `
                ("The battery now holds only about $($TU_Info.BatteryHealthPct)% of its original charge. A badly worn battery can make the laptop limit its own speed and shut down suddenly.") `
                'Keep it plugged in for now. Search for a replacement battery for this exact laptop model (check the part number on the old battery).' `
                '$30-60 for a replacement battery'
        }
    } catch { Write-TU "Could not build the verdict: $($_.Exception.Message)" 'DarkYellow' }

    $sorted = @($list | Sort-Object { $_.Score } -Descending | Select-Object -First 4)
    if ($sorted.Count -eq 0) {
        $sorted = @(@{ Score = 0; Title = 'No hardware bottleneck found';
            Explain = 'The processor kept its speed under load, the drive is reasonably fast and there is enough memory. The slowness was coming from software (junk, startup programs, background apps, updates), which is exactly what this tune-up fixes.';
            Fix = 'Nothing to buy. Restart once a week, keep at least 15% of the drive free, and avoid installing "free" toolbars, cleaners and extra antivirus programs.';
            Cost = 'Free' })
    }
    $bn = @()
    foreach ($b in $sorted) {
        $bn += @{ Title = (ConvertTo-TUBnAscii $b.Title); Explain = (ConvertTo-TUBnAscii $b.Explain); Fix = (ConvertTo-TUBnAscii $b.Fix); Cost = (ConvertTo-TUBnAscii $b.Cost) }
    }
    $TU_Info.Bottlenecks = $bn

    if ($bn.Count -eq 1 -and $bn[0].Title -eq 'No hardware bottleneck found') {
        $TU_Info.VerdictHeadline = 'No hardware bottleneck found - the hardware is fine, so the software clean-up was the right fix.'
    } else {
        $h = $bn[0].Title
        if ($h -notmatch 'main reason') { $h = 'Main reason this laptop is slow: ' + $h }
        if ($bn.Count -gt 1) { $h += (" (plus {0} other problem{1} below)" -f ($bn.Count - 1), $(if ($bn.Count -gt 2) { 's' } else { '' })) }
        $TU_Info.VerdictHeadline = $h + '.'
    }

    # ---- g. Findings + verdict file ----
    $first = $true
    foreach ($b in $bn) {
        if ($b.Title -eq 'No hardware bottleneck found') { break }
        $pre = ''; if ($first) { $pre = 'MAIN CAUSE: ' }
        try { Add-Finding ("{0}{1}. {2} What to do: {3} Cost: {4}." -f $pre, $b.Title, $b.Explain, $b.Fix, $b.Cost) } catch {}
        $first = $false
    }
    try {
        $vl = @($TU_Info.VerdictHeadline)
        foreach ($b in $bn) { $vl += ("{0} - {1} ({2})" -f $b.Title, $b.Fix, $b.Cost) }
        [IO.File]::WriteAllText((Join-Path $TU_Root 'verdict.txt'), (ConvertTo-TUBnAscii ($vl -join "`r`n")), [Text.Encoding]::ASCII)
    } catch {}
    Write-TU ("VERDICT: " + $TU_Info.VerdictHeadline) 'Cyan'
}

# ---------- report block ----------

function Get-BottleneckReportText {
    try {
        $L = New-Object System.Collections.Generic.List[string]
        $L.Add('WHY IS THIS LAPTOP SLOW? (measured)')
        $L.Add('===================================')
        if ($TU_Info.VerdictHeadline) { $L.Add((Format-TUBnWrap $TU_Info.VerdictHeadline 92 '')) }
        $L.Add('')
        $bn = @($TU_Info.Bottlenecks)
        if ($bn.Count -eq 0 -or $null -eq $bn[0]) { $L.Add('  (The speed test did not run.)'); $L.Add('') }
        $i = 1
        foreach ($b in $bn) {
            if ($null -eq $b) { continue }
            $L.Add(("{0}. {1}" -f $i, $b.Title))
            $L.Add((Format-TUBnWrap ("Why:  " + $b.Explain)))
            $L.Add((Format-TUBnWrap ("Fix:  " + $b.Fix)))
            $L.Add((Format-TUBnWrap ("Cost: " + $b.Cost)))
            $L.Add('')
            $i++
        }

        $M = $TU_Info.BottleneckMeasurements
        if (-not $M) { $M = @{} }
        $L.Add('Measurements')
        $L.Add('------------')
        if ($TU_Info.CPU) {
            $pl = "  Processor:        $($TU_Info.CPU) ($($M.LogicalCPUs) threads"
            if ($M.BaseMHz -gt 0) { $pl += ", rated $($M.BaseMHz) MHz" }
            $L.Add($pl + ')')
        }
        if ($TU_Info.CpuPerfEarly -ne $null -and $TU_Info.CpuPerfLate -ne $null) {
            $mhz = ''
            if ($M.BaseMHz -gt 0) { $mhz = (" (~{0} -> ~{1} MHz)" -f [math]::Round($M.BaseMHz * $TU_Info.CpuPerfEarly / 100), [math]::Round($M.BaseMHz * $TU_Info.CpuPerfLate / 100)) }
            $L.Add(("  Speed under load: {0}% -> {1}% of rated speed after ~1 min{2}; throttling: {3}" -f $TU_Info.CpuPerfEarly, $TU_Info.CpuPerfLate, $mhz, $TU_Info.CpuThrottle))
        } else { $L.Add(("  Speed under load: not measured (throttling: {0})" -f $TU_Info.CpuThrottle)) }
        $tparts = @()
        if ($M.TempIdleC -ne $null) { $tparts += "$($M.TempIdleC) C at rest" }
        if ($TU_Info.CpuLoadTempC -ne $null) { $tparts += "$($TU_Info.CpuLoadTempC) C under load" }
        if ($tparts.Count -gt 0) { $L.Add("  Temperature:      " + ($tparts -join ', ') + ' (laptop sensor; often not exact)') }
        else { $L.Add('  Temperature:      this laptop does not report it to Windows') }
        $L.Add(("  Power:            {0}" -f $(if ($M.OnBattery) { 'on BATTERY during the test' } else { 'plugged in' })))
        $dparts = @()
        if ($TU_Info.DiskRandReadMBs -ne $null) { $dparts += "small-file reads $($TU_Info.DiskRandReadMBs) MB/s" }
        if ($TU_Info.DiskSeqReadMBs -ne $null)  { $dparts += "big-file reads $($TU_Info.DiskSeqReadMBs) MB/s" }
        if ($M.DiskSeqWriteMBs -ne $null)       { $dparts += "writes $($M.DiskSeqWriteMBs) MB/s" }
        $L.Add(("  Drive ({0}):      {1}" -f $TU_Info.DiskType, $(if ($dparts.Count) { $dparts -join ', ' } else { 'not measured' })))
        $L.Add('                    (a good SSD: 20-60 MB/s small files, 500+ MB/s big files; an old hard drive: 0.5-2 / 60-120)')
        if ($M.DiskIdlePct -ne $null) { $L.Add(("  Drive at rest:    idle {0}% of the time{1}" -f $M.DiskIdlePct, $(if ($M.DiskLatencyMs -ne $null) { ", read delay $($M.DiskLatencyMs) ms" } else { '' }))) }
        if ($M.TopDiskUsers -and @($M.TopDiskUsers).Count -gt 0) { $L.Add("  Using the drive:  " + (@($M.TopDiskUsers) -join ', ')) }
        if ($M.TopCpuUsers -and @($M.TopCpuUsers).Count -gt 0)   { $L.Add("  Using the CPU:    " + (@($M.TopCpuUsers) -join ', ')) }
        if ($M.DiskMethod) { $L.Add("  Drive test used:  $($M.DiskMethod)") }
        $mem = "  Memory (RAM):     $($TU_Info.RamGB) GB"
        if ($M.RamType) { $mem += " $($M.RamType)" }
        if ($M.RamSlots -gt 0) { $mem += ", $($M.RamSticks) of $($M.RamSlots) slots used" }
        $L.Add($mem)
        if ($M.AvailMB -ne $null) { $L.Add(("  Memory free:      {0} GB available, {1} GB committed{2}, {3} page reads/s -> {4}" -f [math]::Round($M.AvailMB / 1024.0, 1), $M.CommitGB, $(if ($M.CommitPct -ne $null) { " ($($M.CommitPct)% of RAM)" } else { '' }), $M.PagesSec, $TU_Info.MemVerdict)) }
        if (@($TU_Info.TopProcesses).Count -gt 0) {
            $L.Add('  Biggest memory users at the start:')
            foreach ($p in $TU_Info.TopProcesses) { $L.Add("    - $p") }
        }
        if (@($TU_Info.GPUs).Count -gt 0) { $L.Add("  Graphics:         " + (@($TU_Info.GPUs) -join ', ')) }
        if ($TU_Info.DiskHealth) { $L.Add("  Drive health:     $($TU_Info.DiskHealth)") }
        if ($TU_Info.BatteryHealthPct -ne $null) { $L.Add("  Battery health:   $($TU_Info.BatteryHealthPct)% of original capacity") }
        if ($TU_Info.BiosAgeYears) { $L.Add("  Laptop age:       about $([math]::Floor([double]$TU_Info.BiosAgeYears)) years (from BIOS date)") }
        $L.Add('')
        return (ConvertTo-TUBnAscii ($L -join "`r`n"))
    } catch {
        return "WHY IS THIS LAPTOP SLOW? (measured)`r`n  (could not format the results: $($_.Exception.Message))`r`n"
    }
}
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
# ============================================================================
#  17-live-profiler: WATCH the laptop at rest and find what is really eating it
#  (per-process CPU / GPU / disk / memory over ~90 s, driver DPC time, broken
#  graphics driver, power caps, browser acceleration, crypto-miner heuristics).
#  Runs right after Invoke-BottleneckTest, BEFORE any clean-up, at idle.
#  Adds evidence-based entries to $TU_Info.Bottlenecks, fills
#  $TU_Info.LiveTopProcesses / $TU_Info.LiveProfileText and fixes safe things.
# ============================================================================

function ConvertTo-TULpAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[^\x09\x0A\x0D\x20-\x7E]', '?')
}

function Test-TULpContains([string]$Haystack, [string]$Needle) {
    if ([string]::IsNullOrEmpty($Haystack) -or [string]::IsNullOrEmpty($Needle)) { return $false }
    return ($Haystack.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0)
}

# True if a file sits where real programs rarely live but malware loves to: AppData, Temp, Public, ProgramData root.
function Test-TULpSuspiciousLocation([string]$Path) {
    if (-not $Path) { return $false }
    $p = $Path.ToLowerInvariant()
    if ($p -match '\\users\\[^\\]+\\appdata\\') { return $true }
    if ($p -match '\\users\\public\\') { return $true }
    if ($p -match '\\windows\\temp\\') { return $true }
    if ($p -match '^[a-z]:\\programdata\\([^\\]+\\)?[^\\]+$') { return $true }
    if ($p -match '^[a-z]:\\\$recycle\.bin\\') { return $true }
    try {
        $t = [IO.Path]::GetFullPath($env:TEMP).ToLowerInvariant().TrimEnd('\')
        if ($t -and $p.StartsWith($t + '\')) { return $true }
    } catch {}
    return $false
}

# Run powercfg /query and return @{AC=int;DC=int} (last two hex values in the output), or $null.
function Get-TULpPowerSetting([string]$Sub, [string]$Setting) {
    try {
        $out = @(& powercfg.exe /query SCHEME_CURRENT $Sub $Setting 2>$null)
        $vals = @()
        foreach ($line in $out) {
            if ([string]$line -match ':\s*0x([0-9a-fA-F]+)\s*$') { $vals += [Convert]::ToInt32($Matches[1], 16) }
        }
        if ($vals.Count -ge 2) { return @{ AC = $vals[$vals.Count - 2]; DC = $vals[$vals.Count - 1] } }
    } catch {}
    return $null
}

# Remove auto-start entries (Run keys, Startup folder, scheduled tasks, services) that launch $Path. Backs up first.
function Remove-TULpPersistence([string]$Path, [string]$QDir) {
    $done = @()
    if (-not $Path) { return $done }
    $runKeys = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
                 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce',
                 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
                 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run')
    foreach ($k in $runKeys) {
        try {
            if (-not (Test-Path $k)) { continue }
            $props = Get-ItemProperty -Path $k -ErrorAction Stop
            foreach ($pr in $props.PSObject.Properties) {
                if ($pr.Name -like 'PS*') { continue }
                if (Test-TULpContains ([string]$pr.Value) $Path) {
                    Backup-RegKey ($k -replace ':', '')
                    Remove-ItemProperty -Path $k -Name $pr.Name -Force -ErrorAction Stop
                    $done += "removed auto-start registry entry '$($pr.Name)' from $k"
                    Add-Undo "To restore the auto-start entry '$($pr.Name)', double-click the .reg backup of '$k' in $TU_Backup (only if you are sure it is not malware)."
                }
            }
        } catch {}
    }
    # Startup folders
    try {
        $shell = New-Object -ComObject WScript.Shell
        $folders = @((Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'), (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp'))
        foreach ($f in $folders) {
            if (-not (Test-Path -LiteralPath $f)) { continue }
            foreach ($item in @(Get-ChildItem -LiteralPath $f -Force -File -ErrorAction SilentlyContinue)) {
                $hit = $false
                try {
                    if ($item.Extension -eq '.lnk') { $lnk = $shell.CreateShortcut($item.FullName); $hit = (Test-TULpContains ([string]$lnk.TargetPath + ' ' + [string]$lnk.Arguments) $Path) }
                    elseif ($item.Length -lt 1MB) { $hit = (Test-TULpContains ([IO.File]::ReadAllText($item.FullName)) $Path) }
                    if ($item.FullName -eq $Path) { $hit = $true }
                } catch {}
                if ($hit) {
                    try {
                        $dest = Join-Path $QDir ($item.Name + '.quarantined')
                        Move-Item -LiteralPath $item.FullName -Destination $dest -Force -ErrorAction Stop
                        $done += "moved startup item '$($item.FullName)' to quarantine"
                        Add-Undo "Startup item '$($item.FullName)' was moved to '$dest'. Rename it back and move it to the Startup folder to restore."
                    } catch {}
                }
            }
        }
    } catch {}
    # Scheduled tasks
    try {
        foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
            $hit = $false
            foreach ($a in @($t.Actions)) { if ((Test-TULpContains ([string]$a.Execute) $Path) -or (Test-TULpContains ([string]$a.Arguments) $Path)) { $hit = $true } }
            if (-not $hit) { continue }
            try {
                $xml = Join-Path $TU_Backup ((('Task_' + $t.TaskPath + $t.TaskName) -replace '[\\/:*?"<>| ]', '_') + '.xml')
                Export-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction Stop | Out-File -FilePath $xml -Encoding Unicode
                Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
                $done += "removed scheduled task '$($t.TaskPath)$($t.TaskName)' (saved to $xml)"
                Add-Undo "Scheduled task '$($t.TaskPath)$($t.TaskName)' was removed. Restore with: schtasks /create /xml `"$xml`" /tn `"$($t.TaskPath)$($t.TaskName)`""
            } catch {}
        }
    } catch {}
    # Services
    try {
        foreach ($s in @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object { Test-TULpContains ([string]$_.PathName) $Path })) {
            try {
                Backup-RegKey ("HKLM\SYSTEM\CurrentControlSet\Services\" + $s.Name)
                Stop-Service -Name $s.Name -Force -ErrorAction SilentlyContinue
                Set-Service -Name $s.Name -StartupType Disabled -ErrorAction Stop
                $done += "disabled service '$($s.Name)' ($($s.StartMode) before)"
                Add-Undo "Service '$($s.Name)' was disabled. To restore: Set-Service '$($s.Name)' -StartupType $($s.StartMode) (or import the .reg backup in $TU_Backup)."
            } catch {}
        }
    } catch {}
    return $done
}

function Invoke-LiveProfiler {
    $TU_Info.LiveTopProcesses = @()
    $TU_Info.LiveProfileText = ''
    $problems = New-Object System.Collections.Generic.List[string]
    $fixed    = New-Object System.Collections.Generic.List[string]
    $newBn    = New-Object System.Collections.Generic.List[object]
    $M = @{}
    $TU_Info.LiveMeasurements = $M
    function _lpbn([int]$Score, [string]$Title, [string]$Explain, [string]$Fix, [string]$Cost) {
        $newBn.Add(@{ Score = $Score; Title = $Title; Explain = $Explain; Fix = $Fix; Cost = $Cost })
    }

    $short = [bool]($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0)
    $duration = 90; if ($short) { $duration = 20 }
    $interval = 3
    $logical = [Environment]::ProcessorCount
    try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop; if ($cs.NumberOfLogicalProcessors -gt 0) { $logical = [int]$cs.NumberOfLogicalProcessors } } catch {}
    if ($logical -lt 1) { $logical = 1 }
    $M.LogicalCPUs = $logical
    $M.Seconds = $duration

    # ---- exclusions: ourselves and our parent (GUI / launcher) ----
    $exclPids = @{}
    $exclPids[[int]$PID] = $true
    try {
        $me = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop
        if ($me.ParentProcessId) { $exclPids[[int]$me.ParentProcessId] = $true }
    } catch {}

    # ---- PID -> process info (snapshot at start; refreshed at end) ----
    $pidInfo = @{}
    $snap = {
        try {
            foreach ($p in @(Get-CimInstance Win32_Process -Property ProcessId, Name, ExecutablePath, CommandLine, ParentProcessId -ErrorAction Stop)) {
                $pidInfo[[int]$p.ProcessId] = @{ Name = [string]$p.Name; Path = [string]$p.ExecutablePath; Cmd = [string]$p.CommandLine }
            }
        } catch {}
    }
    & $snap

    # ---- 1. sampling ----
    Write-TU ("Watching what the laptop does at rest for {0} seconds (please do not use it)..." -f $duration) 'Cyan'
    $stats = @{}          # name -> @{ CpuSum; CpuMax; GpuSum; GpuMax; IoSum; MemMax; Pids }
    $cpuTot = @(); $dpc = @(); $intr = @(); $diskIdle = @()
    $samples = 0
    $pidCpu = @{}
    $gpuOk = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $duration) {
        $t0 = $sw.Elapsed.TotalSeconds
        try {
            $rows = @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Property Name, IDProcess, PercentProcessorTime, IODataBytesPersec, WorkingSetPrivate -ErrorAction Stop)
            $gpuByPid = @{}
            if ($gpuOk) {
                try {
                    $g0 = $sw.Elapsed.TotalSeconds
                    foreach ($e in @(Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -Property Name, UtilizationPercentage -ErrorAction Stop)) {
                        if ([string]$e.Name -match '^pid_(\d+)_.*engtype_(.+)$') {
                            $gp = [int]$Matches[1]; $et = $Matches[2]
                            if (-not $gpuByPid.ContainsKey($gp)) { $gpuByPid[$gp] = @{} }
                            $cur = 0; if ($gpuByPid[$gp].ContainsKey($et)) { $cur = $gpuByPid[$gp][$et] }
                            $gpuByPid[$gp][$et] = $cur + [double]$e.UtilizationPercentage
                        }
                    }
                    if (($sw.Elapsed.TotalSeconds - $g0) -gt 2.5) { $gpuOk = $false }
                } catch { $gpuOk = $false }
            }
            $perName = @{}
            foreach ($r in $rows) {
                $n = [string]$r.Name
                if ($n -eq '_Total' -or $n -eq 'Idle') { continue }
                $id = [int]$r.IDProcess
                if ($exclPids.ContainsKey($id)) { continue }
                $base = $n -replace '#\d+$', ''
                if (-not $perName.ContainsKey($base)) { $perName[$base] = @{ Cpu = 0.0; Io = 0.0; Mem = 0.0; Gpu = 0.0; Pids = @() } }
                $x = $perName[$base]
                $x.Cpu += [double]$r.PercentProcessorTime / $logical
                $x.Io  += [double]$r.IODataBytesPersec / 1MB
                $x.Mem += [double]$r.WorkingSetPrivate / 1MB
                if ($gpuByPid.ContainsKey($id)) {
                    $gm = 0.0; foreach ($v in $gpuByPid[$id].Values) { if ($v -gt $gm) { $gm = $v } }
                    $x.Gpu += $gm
                }
                $x.Pids += $id
                if (-not $pidCpu.ContainsKey($id)) { $pidCpu[$id] = 0.0 }
                $pidCpu[$id] += [double]$r.PercentProcessorTime / $logical
            }
            foreach ($k in $perName.Keys) {
                $x = $perName[$k]
                if (-not $stats.ContainsKey($k)) { $stats[$k] = @{ CpuSum = 0.0; CpuMax = 0.0; GpuSum = 0.0; GpuMax = 0.0; IoSum = 0.0; MemMax = 0.0; Pids = @{} } }
                $s = $stats[$k]
                $g = [math]::Min(100.0, $x.Gpu)
                $s.CpuSum += $x.Cpu; if ($x.Cpu -gt $s.CpuMax) { $s.CpuMax = $x.Cpu }
                $s.GpuSum += $g;     if ($g -gt $s.GpuMax) { $s.GpuMax = $g }
                $s.IoSum  += $x.Io
                if ($x.Mem -gt $s.MemMax) { $s.MemMax = $x.Mem }
                foreach ($id in $x.Pids) { $s.Pids[$id] = $true }
            }
            $samples++
        } catch { Write-TU "Process sample failed: $($_.Exception.Message)" 'DarkGray' }
        try {
            $pi = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1
            if ($pi) { $cpuTot += [double]$pi.PercentProcessorTime; $dpc += [double]$pi.PercentDPCTime; $intr += [double]$pi.PercentInterruptTime }
        } catch {
            try { $po = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop; $cpuTot += [double]$po.PercentProcessorTime; $dpc += [double]$po.PercentDPCTime; $intr += [double]$po.PercentInterruptTime } catch {}
        }
        try {
            $pd = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1
            if ($pd) { $diskIdle += [math]::Min(100.0, [double]$pd.PercentIdleTime) }
        } catch {}
        $left = $interval - ($sw.Elapsed.TotalSeconds - $t0)
        if ($left -gt 0) { Start-Sleep -Milliseconds ([int]($left * 1000)) }
    }
    & $snap
    if ($samples -eq 0) { $samples = 1 }
    $avg = { param($a) $b = @($a); if ($b.Count -eq 0) { return $null }; return [math]::Round((($b | Measure-Object -Average).Average), 1) }
    $M.Samples = $samples
    $M.IdleCpuPct = & $avg $cpuTot
    $M.DpcPct = & $avg $dpc
    $M.InterruptPct = & $avg $intr
    $M.DiskIdlePct = & $avg $diskIdle
    $M.GpuMeasured = $gpuOk
    $M.DiskBusyPct = $null; if ($M.DiskIdlePct -ne $null) { $M.DiskBusyPct = [math]::Round(100 - $M.DiskIdlePct, 1) }

    # ---- aggregate ----
    $all = @()
    foreach ($k in $stats.Keys) {
        $s = $stats[$k]
        $all += New-Object PSObject -Property @{
            Name = $k; CpuAvg = [math]::Round($s.CpuSum / $samples, 1); CpuMax = [math]::Round($s.CpuMax, 1)
            GpuAvg = [math]::Round($s.GpuSum / $samples, 1); GpuMax = [math]::Round($s.GpuMax, 1)
            DiskMBs = [math]::Round($s.IoSum / $samples, 2); MemMB = [math]::Round($s.MemMax, 0)
            Pids = @($s.Pids.Keys); Path = ''; Cmd = ''; Company = ''; Signed = $null; SignerStatus = ''; Services = ''
        }
    }
    $cand = @{}
    foreach ($x in @($all | Sort-Object CpuAvg -Descending | Select-Object -First 15)) { $cand[$x.Name] = $x }
    foreach ($x in @($all | Sort-Object GpuAvg -Descending | Select-Object -First 5))  { $cand[$x.Name] = $x }
    foreach ($x in @($all | Sort-Object DiskMBs -Descending | Select-Object -First 5)) { $cand[$x.Name] = $x }
    foreach ($x in @($all | Sort-Object MemMB -Descending | Select-Object -First 8))   { $cand[$x.Name] = $x }

    # ---- identify candidates: path, command line, company, signature (cached per path) ----
    $sigCache = @{}
    $svcByPid = @{}
    try { foreach ($sv in @(Get-CimInstance Win32_Service -Filter "State='Running'" -ErrorAction Stop)) { $id = [int]$sv.ProcessId; if ($id -gt 0) { if (-not $svcByPid.ContainsKey($id)) { $svcByPid[$id] = @() }; $svcByPid[$id] += [string]$sv.Name } } } catch {}
    foreach ($x in $cand.Values) {
        try {
            $svcs = @()
            foreach ($id in $x.Pids) {
                if ($pidInfo.ContainsKey([int]$id)) {
                    $inf = $pidInfo[[int]$id]
                    if (-not $x.Path -and $inf.Path) { $x.Path = $inf.Path }
                    if (-not $x.Cmd -and $inf.Cmd) { $x.Cmd = $inf.Cmd }
                }
            }
            # services of the busiest host process(es) of this name (e.g. which svchost is busy)
            $byCpu = @($x.Pids | Sort-Object { $v = 0.0; if ($pidCpu.ContainsKey([int]$_)) { $v = $pidCpu[[int]$_] }; $v } -Descending)
            $n = 0
            foreach ($id in $byCpu) {
                $c = 0.0; if ($pidCpu.ContainsKey([int]$id)) { $c = $pidCpu[[int]$id] / $samples }
                if ($n -gt 0 -and $c -lt 2) { break }
                if ($svcByPid.ContainsKey([int]$id)) { $svcs += $svcByPid[[int]$id] }
                $n++; if ($n -ge 3) { break }
            }
            if ($svcs.Count -gt 0) { $x.Services = (@($svcs | Select-Object -Unique | Select-Object -First 6) -join ',') }
            if ($x.Path -and (Test-Path -LiteralPath $x.Path)) {
                if (-not $sigCache.ContainsKey($x.Path)) {
                    $co = ''; $signed = $null; $st = ''
                    try { $co = [string](Get-Item -LiteralPath $x.Path -ErrorAction Stop).VersionInfo.CompanyName } catch {}
                    try { $sg = Get-AuthenticodeSignature -FilePath $x.Path -ErrorAction Stop; $st = [string]$sg.Status; $signed = ($sg.Status -eq 'Valid')
                          if (-not $co -and $sg.SignerCertificate) { $co = ($sg.SignerCertificate.Subject -replace '^CN=("?)([^,"]+).*$', '$2') } } catch {}
                    $sigCache[$x.Path] = @{ Co = $co; Signed = $signed; St = $st }
                }
                $c = $sigCache[$x.Path]
                $x.Company = (ConvertTo-TULpAscii $c.Co).Trim(); $x.Signed = $c.Signed; $x.SignerStatus = $c.St
            }
        } catch {}
    }

    $top = @($all | Sort-Object @{ Expression = { $_.CpuAvg + $_.GpuAvg / 2 + $_.DiskMBs } } -Descending | Select-Object -First 10)
    $TU_Info.LiveTopProcesses = @($top | ForEach-Object {
        @{ Name = $_.Name; Path = $_.Path; CpuPct = $_.CpuAvg; MaxCpuPct = $_.CpuMax; GpuPct = $_.GpuAvg; DiskMBs = $_.DiskMBs; MemMB = $_.MemMB;
           Company = $_.Company; Signed = $_.Signed; CommandLine = (ConvertTo-TULpAscii $_.Cmd); Services = $_.Services }
    })
    try {
        $all | Sort-Object CpuAvg -Descending | Select-Object Name, CpuAvg, CpuMax, GpuAvg, GpuMax, DiskMBs, MemMB, Company, Signed, SignerStatus, Services, Path,
            @{ n = 'PIDs'; e = { ($_.Pids -join ' ') } }, @{ n = 'CommandLine'; e = { ConvertTo-TULpAscii $_.Cmd } } |
            Export-Csv -Path (Join-Path $TU_Root 'evidence-processes.csv') -NoTypeInformation -Encoding ASCII
    } catch {}
    Write-TU ("At rest: CPU {0}%, drive busy {1}%, driver interrupt time {2}% DPC + {3}% interrupts ({4} samples)" -f $M.IdleCpuPct, $M.DiskBusyPct, $M.DpcPct, $M.InterruptPct, $samples) 'White'
    $fmtP = { param($p) $t = ("{0} ({1}% CPU avg, {2}% peak" -f $p.Name, $p.CpuAvg, $p.CpuMax); if ($p.GpuAvg -ge 5) { $t += (", {0}% GPU" -f $p.GpuAvg) }; if ($p.DiskMBs -ge 1) { $t += (", {0} MB/s disk" -f $p.DiskMBs) }; $t += (", {0} MB RAM)" -f $p.MemMB); return $t }

    # ---- 2a. crypto-miner / malware heuristics ----
    $sysNames = 'svchost|csrss|lsass|services|smss|wininit|winlogon|explorer|dwm|spoolsv|taskhostw|conhost|rundll32|dllhost|sihost|ctfmon|runtimebroker|searchindexer|audiodg|msmpeng|wmiprvse|fontdrvhost'
    $minerName = '(?i)(xmrig|nicehash|miner|nanominer|t-rex|phoenixminer|lolminer|gminer|cpuminer|ethminer|xmr-stak|nbminer|teamredminer|srbminer)'
    $minerCmd  = '(?i)(stratum\+(tcp|ssl|tls)|--donate-level|--coin[ =]|--algo[ =]|nicehash|[a-z0-9]pool\.[a-z]|\bpool\.[a-z]|--pool|-o\s+\S+:\d{3,5})'
    $neverKill = '(?i)^(system|registry|memory compression|secure system|smss|csrss|wininit|winlogon|services|lsass|lsaiso|svchost|dwm|explorer|msmpeng|nissrv|searchindexer|audiodg|spoolsv|fontdrvhost|sihost|ctfmon)$'
    $winDir = ''; try { $winDir = [IO.Path]::GetFullPath($env:windir).TrimEnd('\') } catch {}
    $quarantine = Join-Path $TU_Root 'Quarantine'
    $malware = @()
    foreach ($x in $cand.Values) {
        $reasons = @()
        $busy = ($x.CpuAvg -gt 30 -or $x.GpuAvg -gt 30)
        $susLoc = Test-TULpSuspiciousLocation $x.Path
        $nameHit = ($x.Name -match $minerName) -or ($x.Path -and ([IO.Path]::GetFileName($x.Path) -match $minerName))
        $cmdHit = ($x.Cmd -and $x.Cmd -match $minerCmd)
        $masq = $false
        if ($x.Path -and $winDir -and ($x.Name -match "^($sysNames)$") -and -not $x.Path.StartsWith($winDir + '\', [StringComparison]::OrdinalIgnoreCase)) { $masq = $true }
        if ($nameHit) { $reasons += 'its name matches a known crypto-mining program' }
        if ($cmdHit) { $reasons += 'its command line contains mining-pool settings' }
        if ($masq) { $reasons += "it pretends to be the Windows program '$($x.Name)' but runs from $($x.Path)" }
        if ($susLoc) { $reasons += "it runs from a folder real programs rarely use ($($x.Path))" }
        if ($x.Path -and $x.Signed -eq $false) { $reasons += "it has no valid digital signature ($($x.SignerStatus))" }
        $isMal = $false
        $active = ($x.CpuAvg -gt 10 -or $x.GpuAvg -gt 10)
        if (($nameHit -or $cmdHit) -and ($active -or $susLoc)) { $isMal = $true }
        elseif ($masq -and $x.Signed -ne $true) { $isMal = $true }
        elseif ($busy -and $susLoc -and $x.Signed -ne $true) { $isMal = $true }
        if ($x.Name -match $neverKill -and -not $masq) { $isMal = $false }
        if ($isMal) {
            $malware += @{ P = $x; Reasons = $reasons; SusLoc = $susLoc }
        } elseif ($busy -and $x.Path -and $x.Signed -eq $false) {
            $problems.Add(("SUSPICIOUS (not touched): {0} has no valid signature and used the processor/graphics at rest. Path: {1}. Check it at virustotal.com if you do not recognise it." -f (& $fmtP $x), $x.Path))
        }
    }
    foreach ($mw in $malware) {
        $x = $mw.P
        $ev = (& $fmtP $x) + '; ' + ($mw.Reasons -join '; ')
        $hash = ''
        try { if ($x.Path -and (Test-Path -LiteralPath $x.Path)) { $hash = (Get-FileHash -LiteralPath $x.Path -Algorithm SHA256 -ErrorAction Stop).Hash } } catch {}
        Write-TU ("Possible crypto-miner / malware: {0}" -f $ev) 'Red'
        try { [IO.File]::AppendAllText((Join-Path $TU_Root 'evidence-malware.txt'), (ConvertTo-TULpAscii ("{0}`r`nName: {1}`r`nPath: {2}`r`nSHA256: {3}`r`nCommand line: {4}`r`nCompany: {5}`r`nSignature: {6}`r`nPIDs: {7}`r`nEvidence: {8}`r`n`r`n" -f (Get-Date), $x.Name, $x.Path, $hash, $x.Cmd, $x.Company, $x.SignerStatus, ($x.Pids -join ' '), $ev)), [Text.Encoding]::ASCII) } catch {}
        $acts = @()
        # stop every process with that name/path
        foreach ($id in $x.Pids) { try { Stop-Process -Id $id -Force -ErrorAction Stop; $acts += "stopped PID $id" } catch {} }
        if ($x.Path) { try { Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $x.Path } | Stop-Process -Force -ErrorAction SilentlyContinue } catch {} }
        # Defender scan of the file (or its folder unless that folder is a broad root)
        if ($x.Path) {
            $mp = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
            if (Test-Path -LiteralPath $mp) {
                $target = $x.Path
                try {
                    $dir = Split-Path -Parent $x.Path
                    $broad = ($dir -match '(?i)\\(appdata\\(local|roaming|locallow)|temp|programdata|users\\public|windows\\temp)$') -or ($dir -match '(?i)^[a-z]:\\[^\\]*$')
                    if (-not $broad) { $target = $dir }
                } catch {}
                $rc = Invoke-Exe $mp ("-Scan -ScanType 3 -File `"$target`"") 10
                $acts += "Microsoft Defender scanned '$target' (result code $rc; 2 = threat found and handled)"
            }
        }
        # quarantine if still there, unsigned and in a malware-typical folder
        if ($x.Path -and (Test-Path -LiteralPath $x.Path) -and $x.Signed -ne $true -and $mw.SusLoc) {
            try {
                New-Item -ItemType Directory -Path $quarantine -Force | Out-Null
                Start-Sleep -Milliseconds 500
                $dest = Join-Path $quarantine (([IO.Path]::GetFileName($x.Path)) + '.' + ($hash.Substring(0, [math]::Min(8, $hash.Length))) + '.quarantined')
                Move-Item -LiteralPath $x.Path -Destination $dest -Force -ErrorAction Stop
                [IO.File]::AppendAllText((Join-Path $quarantine 'quarantine-log.txt'), (ConvertTo-TULpAscii ("{0}  {1}  ->  {2}  SHA256 {3}`r`n" -f (Get-Date), $x.Path, $dest, $hash)), [Text.Encoding]::ASCII)
                $acts += "moved the file to quarantine ($dest)"
                Add-Undo "Suspected miner '$($x.Path)' was moved to '$dest'. If it was a real program, move it back and remove the .quarantined ending."
            } catch { $acts += "could not move the file ($($_.Exception.Message))" }
        } elseif ($x.Path -and -not (Test-Path -LiteralPath $x.Path)) { $acts += 'the file is gone (removed by Defender)' }
        if ($x.Path -and $mw.SusLoc -and $x.Signed -ne $true) {
            try { New-Item -ItemType Directory -Path $quarantine -Force | Out-Null } catch {}
            $acts += @(Remove-TULpPersistence $x.Path $quarantine)
        }
        $msg = "Possible CRYPTO-MINER / MALWARE found: $ev. SHA256 $hash. Actions: " + ($acts -join '; ') + '. Run a full Microsoft Defender Offline scan and change your important passwords from another device if you did not install this.'
        $problems.Add($msg)
        foreach ($a in $acts) { $fixed.Add("$($x.Name): $a") }
        Add-Finding $msg
        if ($acts.Count -gt 0) { Add-Action ("Stopped and contained a suspected crypto-miner/malware: $($x.Name) ($($x.Path))") }
        _lpbn 99 ("Hidden program eating the processor: $($x.Name) (likely a crypto-miner)") `
            ("Measured at rest: $ev. A miner uses the processor or graphics chip flat out all the time, so games and web pages get only what is left - this matches 'it was fast, then suddenly slow'.") `
            'The tool stopped it, had Microsoft Defender scan it and moved it to quarantine with its auto-start entries removed. Also run Windows Security > Virus & threat protection > Scan options > Microsoft Defender Offline scan, and uninstall any "free" program installed around when it got slow.' 'Free'
    }
    $TU_Info.ThreatsFound = [int]$TU_Info.ThreatsFound + $malware.Count

    # ---- 2b. idle CPU / known heavy apps ----
    $known = @(
        @{ R = '^MsMpEng$|^NisSrv$|^MpDefenderCoreService$'; W = 'Microsoft Defender antivirus scanning'; D = 'This is a scan in progress; the tool limits Defender to 25% CPU later in the run.' },
        @{ R = '^Search(Indexer|ProtocolHost|FilterHost)$'; W = 'Windows Search indexing files'; D = 'Normally settles after a few hours; if it never does, rebuild the index (Settings > Privacy & security > Searching Windows > Advanced indexing options > Advanced > Rebuild).' },
        @{ R = '^(TiWorker|TrustedInstaller|wuauclt|MoUsoCoreWorker|UsoClient|WaaSMedicAgent|SIHClient|musnotification)$'; W = 'Windows Update installing'; D = 'The tool runs Windows Update to completion; afterwards this stops.' },
        @{ R = '^OneDrive'; W = 'OneDrive syncing'; D = 'If it syncs constantly, pause syncing or exclude big folders (OneDrive settings > Account > Choose folders).' },
        @{ R = '^msedgewebview2$'; W = 'Edge WebView (used by Widgets, Teams, launchers and others)'; D = 'Close Widgets/Teams/launchers from the tray; disable Widgets on the taskbar.' },
        @{ R = '(?i)armoury|^asus|lightingservice|^ROGLiveService|icue|razer|steelseries|^MSI|dragon ?center|^Lenovo|^LSA|vantage|^HP[A-Z]|omen|^Dell|SupportAssist|Nahimic|^Killer|^RtkAudUService'; W = 'Laptop-maker / RGB utility'; D = 'These helpers often loop after an update. Update or uninstall the utility from the maker''s website (keep only the driver).' },
        @{ R = '(?i)^mc|^mfe|mcafee|^Norton|^ns$|^NortonSecurity|^Avast|^AVG|^avp|^bdservicehost|^ekrn'; W = 'Third-party antivirus'; D = 'Running a second antivirus on top of Windows Defender slows everything. Uninstall it (Windows Defender is enough).' },
        @{ R = '(?i)^EpicGames|^steamwebhelper$|^Steam$|^Battle\.net|^EADesktop|^Origin|^RiotClient|^vgc$|^Overwolf|^Discord$|^upc$|^GalaxyClient'; W = 'Game launcher running in the background'; D = 'Stop it starting with Windows (Task Manager > Startup apps) and close it from the tray when not gaming.' },
        @{ R = '^System$'; W = 'Windows kernel / drivers'; D = 'High CPU in "System" at rest usually means a misbehaving driver - see the driver interrupt (DPC) measurement.' },
        @{ R = '^Memory Compression$'; W = 'Windows compressing memory because RAM is full'; D = 'Close programs or add RAM.' },
        @{ R = '^WmiPrvSE$'; W = 'WMI provider (partly this tool''s own measurements)'; D = 'If it stays high after the tool finishes, a program is polling the system constantly.' },
        @{ R = '^CompatTelRunner$|^DiagTrack'; W = 'Windows telemetry compatibility scan'; D = 'The tool turns down telemetry later.' },
        @{ R = '^svchost$'; W = 'Windows service host'; D = 'See the services listed.' }
    )
    $knownOf = { param($n) foreach ($k in $known) { if ($n -match $k.R) { return $k } }; return $null }
    $heavy = @($all | Where-Object { $_.CpuAvg -ge 10 -or $_.GpuAvg -ge 25 -or $_.DiskMBs -ge 5 } | Sort-Object CpuAvg -Descending)
    foreach ($x in $heavy) {
        if (@($malware | Where-Object { $_.P.Name -eq $x.Name }).Count -gt 0) { continue }
        $k = & $knownOf $x.Name
        $desc = & $fmtP $x
        if ($x.Services) { $desc += " [services: $($x.Services)]" }
        if ($k) { $problems.Add(("BUSY AT REST: {0} = {1}. {2}" -f $desc, $k.W, $k.D)) }
        else {
            $who = $x.Company; if (-not $who) { $who = 'unknown maker' }
            $problems.Add(("BUSY AT REST: {0} - {1}, {2}. Path: {3}" -f $desc, $who, $(if ($x.Signed -eq $true) { 'signed' } elseif ($x.Signed -eq $false) { 'NOT signed' } else { 'signature unknown' }), $x.Path))
        }
    }
    if ($M.IdleCpuPct -ne $null -and $M.IdleCpuPct -gt 25) {
        $names = @($all | Sort-Object CpuAvg -Descending | Select-Object -First 3 | ForEach-Object { & $fmtP $_ }) -join '; '
        _lpbn 90 ("The processor is busy even when nobody uses the laptop ($($M.IdleCpuPct)% at rest)") `
            ("Measured over $duration seconds at rest: total CPU $($M.IdleCpuPct)%. Biggest users: $names. Whatever is running in the background is taking that share away from games and the browser.") `
            'See "PROBLEMS FOUND" in the report for what each program is and what to do; the tool removes junk/startup programs later in the run.' 'Free'
    }
    $dk = @($all | Where-Object { $_.DiskMBs -ge 1 } | Sort-Object DiskMBs -Descending | Select-Object -First 3 | ForEach-Object { & $fmtP $_ }) -join '; '
    if ($M.DiskBusyPct -ne $null -and $M.DiskBusyPct -gt 50) {
        _lpbn 80 ("The drive is busy at rest ($($M.DiskBusyPct)% of the time)") `
            ("Measured over $duration seconds at rest: the drive was busy $($M.DiskBusyPct)% of the time. Top users: $dk. Every click has to wait for the drive.") `
            'See the report for what was using the drive; if it is Windows Update/Search/Defender it settles after the tool finishes.' 'Free'
    }

    # ---- 2c. DPC / interrupt time (misbehaving driver) ----
    $dpcTot = 0.0; if ($M.DpcPct -ne $null) { $dpcTot += $M.DpcPct }; if ($M.InterruptPct -ne $null) { $dpcTot += $M.InterruptPct }
    $M.DpcIntTotal = [math]::Round($dpcTot, 1)
    if ($dpcTot -gt 5) {
        $problems.Add(("DRIVER PROBLEM: the processor spent {0}% of its time in driver code at rest (DPC {1}%, interrupts {2}%; normal is under 1-2%). A driver (often Wi-Fi, audio, ACPI/battery, storage or graphics) is misbehaving." -f $M.DpcIntTotal, $M.DpcPct, $M.InterruptPct))
        _lpbn 92 ("A misbehaving driver is stealing processor time ($($M.DpcIntTotal)% at rest)") `
            ("Measured: $($M.DpcPct)% DPC + $($M.InterruptPct)% interrupt time at rest (healthy laptops: under 1-2%). This causes stutter in games, crackling audio and sluggish everything, and often appears after a driver update.") `
            'Download LatencyMon (free, resplendence.com/latencymon), run it 5 minutes, and it names the driver (e.g. ndis.sys = network, ACPI.sys = battery/BIOS, nvlddmkm.sys = NVIDIA). Update or roll back that driver in Device Manager > Properties > Driver > Roll Back Driver; also install the latest chipset/Wi-Fi/audio drivers from the laptop maker.' 'Free'
    }

    # ---- 2d. graphics driver health ----
    $gpuBroken = $false
    try {
        $vcs = @(Get-CimInstance Win32_VideoController -ErrorAction Stop)
        $pnp = @(Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" -ErrorAction SilentlyContinue)
        $bad = @()
        foreach ($v in $vcs) {
            if ([string]$v.Name -match 'Basic Display|Basic Render' -or ($v.Status -and [string]$v.Status -ne 'OK') -or ([int]$v.ConfigManagerErrorCode -ne 0)) {
                $bad += @{ Name = [string]$v.Name; Id = [string]$v.PNPDeviceID; Code = [int]$v.ConfigManagerErrorCode; Status = [string]$v.Status }
            }
        }
        foreach ($p in $pnp) {
            if ([int]$p.ConfigManagerErrorCode -ne 0 -and -not (@($bad | Where-Object { $_.Id -eq [string]$p.PNPDeviceID }).Count)) {
                $bad += @{ Name = [string]$p.Name; Id = [string]$p.PNPDeviceID; Code = [int]$p.ConfigManagerErrorCode; Status = [string]$p.Status }
            }
        }
        if ($bad.Count -gt 0) {
            $gpuBroken = $true
            $rc = -1; try { $rc = Invoke-Exe 'pnputil.exe' '/scan-devices' 3 } catch {}
            $fixed.Add("Asked Windows to re-detect hardware and reinstall missing drivers (pnputil /scan-devices, code $rc).")
            foreach ($b in $bad) {
                $vendor = 'your laptop maker'; $link = 'the laptop maker''s support page (search the model number + "drivers")'
                if ($b.Id -match 'VEN_8086') { $vendor = 'Intel'; $link = 'https://www.intel.com/content/www/us/en/support/detect.html' }
                elseif ($b.Id -match 'VEN_10DE') { $vendor = 'NVIDIA'; $link = 'https://www.nvidia.com/Download/index.aspx' }
                elseif ($b.Id -match 'VEN_1002|VEN_1022') { $vendor = 'AMD'; $link = 'https://www.amd.com/en/support/download/drivers.html' }
                $codeTxt = "error code $($b.Code)"; if ($b.Code -eq 22) { $codeTxt = 'DISABLED (code 22)' } elseif ($b.Code -eq 43) { $codeTxt = 'stopped by Windows after it failed (code 43)' } elseif ($b.Code -eq 28) { $codeTxt = 'no driver installed (code 28)' }
                $ev = "'$($b.Name)' ($($b.Id)) status $($b.Status), $codeTxt"
                $problems.Add("GRAPHICS DRIVER BROKEN: $ev. Vendor: $vendor. Download: $link")
                Add-Finding ("The graphics chip is not working properly: $ev. Without a working graphics driver NOTHING is hardware-accelerated - games, videos and web pages all run on the processor. Install the $vendor graphics driver from $link (or the laptop maker's support page), then restart.")
                _lpbn 97 ("The graphics driver is broken ($vendor)") `
                    ("Measured: $ev. Windows is drawing everything with the processor, which makes games AND web browsing slow - and it typically starts after a failed Windows/driver update, which matches the sudden slowdown.") `
                    ("Install the latest $vendor graphics driver: $link (or from the laptop maker's support page). If the device shows code 22, enable it in Device Manager > Display adapters.") 'Free'
            }
        }
    } catch {}

    # ---- 2e. power caps ----
    try {
        $pt = Get-TULpPowerSetting 'SUB_PROCESSOR' 'PROCTHROTTLEMAX'
        if ($pt) {
            $M.ProcMaxAC = $pt.AC; $M.ProcMaxDC = $pt.DC
            if ($pt.AC -lt 100) {
                $old = $pt.AC
                & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX 100 2>&1 | Out-Null
                & powercfg.exe /setactive SCHEME_CURRENT 2>&1 | Out-Null
                $chk = Get-TULpPowerSetting 'SUB_PROCESSOR' 'PROCTHROTTLEMAX'
                $okTxt = 'set to 100%'; if (-not $chk -or $chk.AC -ne 100) { $okTxt = 'could not be changed' }
                $problems.Add("POWER CAP: the power plan limited the processor to $old% of its speed when plugged in ($okTxt).")
                if ($okTxt -eq 'set to 100%') {
                    $fixed.Add("Power plan processor limit (plugged in) raised from $old% to 100%.")
                    Add-Action "Removed the power-plan cap that held the processor at $old% speed when plugged in."
                    Add-Undo "To restore the processor cap: powercfg /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX $old ; powercfg /setactive SCHEME_CURRENT"
                }
                _lpbn 95 ("The power plan was capping the processor at $old% speed") `
                    ("Measured: 'Maximum processor state' (plugged in) = $old% in the active power plan. Some apps/'battery savers' set this and it silently slows everything.") `
                    ("Fixed automatically (now 100%). If it comes back, uninstall the battery/power utility that changes it.") 'Free'
            }
            if ($pt.DC -lt 100) { $problems.Add("On battery the power plan limits the processor to $($pt.DC)% (left as is; plug in for games).") }
        }
        $es = Get-TULpPowerSetting 'SUB_ENERGYSAVER' 'ESBATTTHRESHOLD'
        if ($es -and $es.DC -ge 100) { $problems.Add("Battery saver is set to switch on at $($es.DC)% battery, i.e. ALWAYS on battery. Settings > System > Power & battery > Battery saver - set it to 20%.") }
        $schemeOut = [string](& powercfg.exe /getactivescheme 2>$null)
        if ($schemeOut -match 'a1841308-3541-4fab-bc81-f71556f20b4a') { $problems.Add('The active power plan is "Power saver" (the tool switches to a faster plan later).') }
        $ptk = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling'
        if (Test-Path $ptk) {
            $v = (Get-ItemProperty $ptk -ErrorAction SilentlyContinue).PowerThrottlingOff
            if ($v -ne $null) { $M.PowerThrottlingOff = $v }
        }
    } catch {}

    # ---- 2f. memory pressure / leaks ----
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $ramBytes = [double]$os.TotalVisibleMemorySize * 1KB
        $mem = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
        if ($ramBytes -gt 0) {
            $M.CommitPctOfRam = [math]::Round(100.0 * [double]$mem.CommittedBytes / $ramBytes, 0)
            if ($M.CommitPctOfRam -gt 90) {
                $big = @($all | Sort-Object MemMB -Descending | Select-Object -First 3 | ForEach-Object { "$($_.Name) $($_.MemMB) MB" }) -join ', '
                $problems.Add("MEMORY FULL: programs have reserved $($M.CommitPctOfRam)% of the RAM at rest. Biggest: $big.")
                _lpbn 85 ("Memory is full at rest ($($M.CommitPctOfRam)% of RAM committed)") ("Measured at rest. Biggest users: $big. Windows has to swap to the drive, which makes everything stutter.") 'Close or uninstall the biggest users; add RAM if it is 8 GB or less.' 'Free (RAM upgrade ~25-60 USD)'
            }
        }
    } catch {}
    foreach ($x in @($all | Where-Object { $_.MemMB -gt 1536 -and $_.Name -notmatch '^(chrome|msedge|firefox|brave|opera|Memory Compression|System|vmmem.*|MsMpEng)$' })) {
        $problems.Add(("MEMORY HOG: a single program '{0}' holds {1} MB of private memory at rest (possible memory leak). Path: {2}" -f $x.Name, $x.MemMB, $x.Path))
        _lpbn 70 ("$($x.Name) is holding $($x.MemMB) MB of memory at rest") ("Measured over $duration s at rest. A program this big while idle usually leaks memory, which pushes everything else out to the slow drive.") "Restart or update $($x.Name); uninstall it if you do not need it." 'Free'
    }

    # ---- 2g. browsers ----
    $hwFixed = @()
    foreach ($b in @(@{ N = 'Chrome'; Proc = 'chrome'; LS = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data\Local State'); Pol = 'HKLM:\SOFTWARE\Policies\Google\Chrome'; RegPol = 'HKLM\SOFTWARE\Policies\Google\Chrome' },
                     @{ N = 'Edge'; Proc = 'msedge'; LS = (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data\Local State'); Pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'; RegPol = 'HKLM\SOFTWARE\Policies\Microsoft\Edge' })) {
        try {
            $bp = @($all | Where-Object { $_.Name -eq $b.Proc })
            if ($bp.Count -gt 0) {
                $cnt = 0; try { $cnt = @(Get-Process -Name $b.Proc -ErrorAction SilentlyContinue).Count } catch {}
                $M[$b.N + 'Procs'] = $cnt; $M[$b.N + 'MemMB'] = $bp[0].MemMB
                if ($bp[0].MemMB -gt 1500 -or $cnt -gt 30) { $problems.Add(("{0}: {1} processes holding {2} MB RAM at rest - too many tabs/extensions. Remove extensions you do not use (especially 'coupon', 'PDF', 'search' ones)." -f $b.N, $cnt, $bp[0].MemMB)) }
            }
            $disabled = $false; $why = ''
            if (Test-Path -LiteralPath $b.LS) {
                $js = [IO.File]::ReadAllText($b.LS)
if ($js -match '"hardware_acceleration_mode_previous"\s*:\s*false') { $disabled = $true; $why = 'Local State hardware_acceleration_mode_previous=false' }
            }
            $polV = $null; try { $polV = (Get-ItemProperty -Path $b.Pol -ErrorAction Stop).HardwareAccelerationModeEnabled } catch {}
            if ($polV -ne $null -and [int]$polV -eq 0) { $disabled = $true; $why = "policy HardwareAccelerationModeEnabled=0" }
            if ($disabled) {
                if (-not $gpuBroken) {
                    Backup-RegKey $b.RegPol
                    Set-Reg $b.Pol 'HardwareAccelerationModeEnabled' 1
                    $hwFixed += $b.N
                    $fixed.Add("$($b.N): turned hardware acceleration back on (was off: $why).")
                    Add-Action "Turned $($b.N) hardware acceleration back on (it was off, so video and web pages were drawn by the processor)."
                    Add-Undo "$($b.N) hardware acceleration is forced on by policy (the browser may say 'managed by your organization'). To undo: delete value HardwareAccelerationModeEnabled under $($b.RegPol)."
                    $problems.Add("$($b.N) HARDWARE ACCELERATION WAS OFF ($why) - fixed.")
                } else {
                    $problems.Add("$($b.N) hardware acceleration is off ($why); left alone because the graphics driver is broken - fix the driver first, then turn it on in $($b.N) Settings > System.")
                }
            }
        } catch {}
    }
    if ($hwFixed.Count -gt 0) {
        _lpbn 75 ("Browser hardware acceleration was switched off ($($hwFixed -join ', '))") 'With it off, every web page and video is drawn by the processor instead of the graphics chip, which makes browsing slow and choppy.' 'Fixed automatically (turned back on by policy).' 'Free'
    }

    # ---- 4. text block ----
    try {
        $L = New-Object System.Collections.Generic.List[string]
        $L.Add(("WHAT IS USING THE LAPTOP RIGHT NOW (measured over {0} s at idle)" -f $duration))
        $L.Add('================================================================')
        $L.Add(("  Total CPU at rest: {0}%   Drive busy: {1}%   Driver time (DPC+interrupts): {2}%   {3} samples, {4} threads" -f $M.IdleCpuPct, $M.DiskBusyPct, $M.DpcIntTotal, $samples, $logical))
        $L.Add('')
        $L.Add(("  {0,-26} {1,7} {2,7} {3,6} {4,8} {5,8}  {6}" -f 'Program', 'CPU avg', 'CPU max', 'GPU', 'Disk MB/s', 'RAM MB', 'Signed / maker'))
        $L.Add(("  {0,-26} {1,7} {2,7} {3,6} {4,8} {5,8}  {6}" -f '-------', '-------', '-------', '---', '--------', '------', '--------------'))
        foreach ($x in $top) {
            $sg = '?'; if ($x.Signed -eq $true) { $sg = 'yes' } elseif ($x.Signed -eq $false) { $sg = 'NO' }
            $nm = $x.Name; if ($nm.Length -gt 26) { $nm = $nm.Substring(0, 26) }
            $L.Add(("  {0,-26} {1,6}% {2,6}% {3,5}% {4,8} {5,8}  {6} / {7}" -f $nm, $x.CpuAvg, $x.CpuMax, $x.GpuAvg, $x.DiskMBs, $x.MemMB, $sg, $x.Company))
        }
        $L.Add('  (CPU % is of the whole processor. Full list: ' + (Join-Path $TU_Root 'evidence-processes.csv') + ')')
        $L.Add('')
        $L.Add('PROBLEMS FOUND')
        $L.Add('--------------')
        if ($problems.Count -eq 0) { $L.Add('  Nothing abnormal running at rest: no miner, no runaway program, drivers and power settings OK.') }
        foreach ($p in $problems) { $L.Add('  - ' + $p) }
        $L.Add('')
        $L.Add('FIXED AUTOMATICALLY')
        $L.Add('-------------------')
        if ($fixed.Count -eq 0) { $L.Add('  Nothing needed fixing here.') }
        foreach ($f in $fixed) { $L.Add('  - ' + $f) }
        $L.Add('')
        $TU_Info.LiveProfileText = ConvertTo-TULpAscii ($L -join "`r`n")
    } catch { $TU_Info.LiveProfileText = "WHAT IS USING THE LAPTOP RIGHT NOW`r`n  (could not format: $($_.Exception.Message))`r`n" }

    # ---- prepend proven bottlenecks ----
    try {
        if ($newBn.Count -gt 0) {
            $mine = @($newBn | Sort-Object { $_.Score } -Descending | ForEach-Object {
                @{ Title = (ConvertTo-TULpAscii $_.Title); Explain = (ConvertTo-TULpAscii $_.Explain); Fix = (ConvertTo-TULpAscii $_.Fix); Cost = (ConvertTo-TULpAscii $_.Cost) } })
            $old = @($TU_Info.Bottlenecks | Where-Object { $_ -and $_.Title -ne 'No hardware bottleneck found' })
            $TU_Info.Bottlenecks = @($mine + $old)
            $h = 'Main reason this laptop is slow: ' + $mine[0].Title
            if ($TU_Info.Bottlenecks.Count -gt 1) { $h += (" (plus {0} other problem{1} below)" -f ($TU_Info.Bottlenecks.Count - 1), $(if ($TU_Info.Bottlenecks.Count -gt 2) { 's' } else { '' })) }
            $TU_Info.VerdictHeadline = $h + '.'
            Write-TU ("VERDICT (live): " + $TU_Info.VerdictHeadline) 'Cyan'
        }
    } catch {}
    foreach ($p in $problems) { Write-TU $p 'White' }
}

function Get-LiveProfileReportText {
    try { if ($TU_Info.LiveProfileText) { return [string]$TU_Info.LiveProfileText } } catch {}
    return ''
}
# ============================================================================
#  18-system-traces: forensic traces from Windows' OWN records and tracers
#   1. SRUM (System Resource Usage Monitor) 30+ day per-app CPU history
#   2. powercfg /energy trace (timer resolution, CPU power management, USB...)
#   3. Kernel trace with WPR + tracerpt summary (best effort)
#   4. Windows Memory Diagnostic result history
#   5. Drive response time under light load
#  Defines: Invoke-SystemTraces (call after Invoke-RootCauseTimeline), Get-SystemTracesReportText
#  Output: $TU_Info.SystemTracesText, proven entries prepended to $TU_Info.Bottlenecks,
#          evidence in $TU_Root (evidence-srum.csv, evidence-energy.txt, traces\*)
# ============================================================================

function ConvertTo-TUStAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[^\x09\x0A\x0D\x20-\x7E]', '?')
}

function Get-TUStShort([string]$Text, [int]$Max = 110) {
    $t = (ConvertTo-TUStAscii $Text) -replace '\s+', ' '
    $t = $t.Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

function Get-TUStMedian($Values) {
    $arr = @($Values | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ } | Sort-Object)
    if ($arr.Count -eq 0) { return 0.0 }
    $mid = [int][math]::Floor($arr.Count / 2)
    if ($arr.Count % 2 -eq 1) { return [double]$arr[$mid] }
    return ([double]$arr[$mid - 1] + [double]$arr[$mid]) / 2.0
}

# 1234567 -> '1.2M'
function Format-TUStNum([double]$Value) {
    $abs = [math]::Abs($Value)
    if ($abs -ge 1e12) { return ('{0:N1}T' -f ($Value / 1e12)) }
    if ($abs -ge 1e9)  { return ('{0:N1}G' -f ($Value / 1e9)) }
    if ($abs -ge 1e6)  { return ('{0:N1}M' -f ($Value / 1e6)) }
    if ($abs -ge 1e3)  { return ('{0:N1}K' -f ($Value / 1e3)) }
    return ('{0:N0}' -f $Value)
}

# ASCII sparkline: one character per value, scaled to the series maximum.
function Format-TUStSpark($Values) {
    $chars = '_.:-=+*#%@'
    $arr = @($Values | ForEach-Object { [double]$_ })
    $mx = 0.0; foreach ($v in $arr) { if ($v -gt $mx) { $mx = $v } }
    $sb = New-Object System.Text.StringBuilder
    foreach ($v in $arr) {
        $idx = 0
        if ($mx -gt 0) { $idx = [int][math]::Round(($v / $mx) * 9) }
        if ($idx -lt 0) { $idx = 0 }; if ($idx -gt 9) { $idx = 9 }
        [void]$sb.Append($chars[$idx])
    }
    return $sb.ToString()
}

function ConvertTo-TUStDouble([string]$Text) {
    $d = 0.0
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $t = $Text.Trim().Trim('"')
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::CurrentCulture, [ref]$d)) { return $d }
    return $null
}

# Split one CSV line (handles quoted fields with commas and doubled quotes).
function Split-TUStCsvLine([string]$Line) {
    if ($Line.IndexOf('"') -lt 0) { return $Line.Split(',') }
    $out = New-Object System.Collections.Generic.List[string]
    $sb = New-Object System.Text.StringBuilder
    $inQ = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $c = $Line[$i]
        if ($inQ) {
            if ($c -eq '"') {
                if ($i + 1 -lt $Line.Length -and $Line[$i + 1] -eq '"') { [void]$sb.Append('"'); $i++ } else { $inQ = $false }
            } else { [void]$sb.Append($c) }
        } else {
            if ($c -eq '"') { $inQ = $true }
            elseif ($c -eq ',') { $out.Add($sb.ToString()); [void]$sb.Clear() }
            else { [void]$sb.Append($c) }
        }
    }
    $out.Add($sb.ToString())
    return $out.ToArray()
}

# Run an external tool hidden with a timeout (seconds) and capture its output.
function Invoke-TUStExe([string]$File, [string]$ArgList, [int]$TimeoutSec = 180) {
    if ($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0 -and $TimeoutSec -gt ($Global:TU_MaxTimeoutMin * 60)) { $TimeoutSec = [int]($Global:TU_MaxTimeoutMin * 60) }
    $res = [pscustomobject]@{ Code = -1; Out = ''; TimedOut = $false; Error = '' }
    $outF = $null; $errF = $null
    try {
        $outF = [IO.Path]::GetTempFileName(); $errF = [IO.Path]::GetTempFileName()
        Write-TU "Running: $File $ArgList" 'DarkGray'
        $proc = Start-Process -FilePath $File -ArgumentList $ArgList -WindowStyle Hidden -PassThru -RedirectStandardOutput $outF -RedirectStandardError $errF -ErrorAction Stop
        $null = $proc.Handle
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch {}
            $res.TimedOut = $true
            Write-TU "$File took longer than $TimeoutSec s and was stopped." 'Yellow'
        } else {
            $proc.WaitForExit()
            $res.Code = $proc.ExitCode
        }
    } catch { $res.Error = $_.Exception.Message }
    try {
        $o1 = ''; $o2 = ''
        if ($outF -and (Test-Path -LiteralPath $outF)) { $o1 = [string](Get-Content -LiteralPath $outF -Raw -ErrorAction SilentlyContinue) }
        if ($errF -and (Test-Path -LiteralPath $errF)) { $o2 = [string](Get-Content -LiteralPath $errF -Raw -ErrorAction SilentlyContinue) }
        $res.Out = (ConvertTo-TUStAscii (($o1 + ' ' + $o2).Trim()))
    } catch {}
    foreach ($tf in @($outF, $errF)) { if ($tf) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue } }
    return $res
}

# '\Device\HarddiskVolume3\Program Files\x.exe' -> 'C:\Program Files\x.exe' (best effort).
function Resolve-TUStDevicePath([string]$Path) {
    if (-not $Path) { return '' }
    $p = $Path.Trim()
    if ($p -match '^[A-Za-z]:\\') { return $p }
    if ($p -match '^(?i)\\Device\\HarddiskVolume\d+(\\.*)$') {
        $rest = $Matches[1]
        foreach ($dl in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
            try {
                $cand = $dl.Name + ':' + $rest
                if (Test-Path -LiteralPath $cand -ErrorAction SilentlyContinue) { return $cand }
            } catch {}
        }
        return ($env:SystemDrive + $rest)
    }
    if ($p -match '^(?i)\\\?\?\\([A-Za-z]:\\.*)$') { return $Matches[1] }
    return $p
}

# Display name of a SRUM AppId (path, package name or '!!exe!date!...' form).
function Get-TUStAppName([string]$AppId) {
    if (-not $AppId) { return '(unknown)' }
    $a = $AppId.Trim()
    if ($a -match '^!!([^!]+)!') { return $Matches[1] }
    if ($a -match '[\\/]([^\\/]+)$') { return $Matches[1] }
    return $a
}

function Get-TUStSig([string]$Path) {
    $info = [pscustomobject]@{ Exists = $false; Status = 'file not found'; Signer = ''; Company = '' }
    if (-not $Path -or $Path -notmatch '^[A-Za-z]:\\') { $info.Status = 'not a file path'; return $info }
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue)) { return $info }
        $info.Exists = $true
        try { $info.Company = [string](Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo.CompanyName } catch {}
        $sg = Get-AuthenticodeSignature -FilePath $Path -ErrorAction Stop
        $info.Status = [string]$sg.Status
        if ($sg.SignerCertificate) {
            $sub = [string]$sg.SignerCertificate.Subject
            if ($sub -match 'CN="?([^",]+)') { $info.Signer = $Matches[1] } else { $info.Signer = $sub }
        }
    } catch { $info.Status = 'could not check' }
    return $info
}

# False for Microsoft / Windows / drivers / OEM utilities / security software / games.
function Test-TUStSafeToTouch([string]$Name, [string]$Path, [string]$Signer = '', [string]$Company = '') {
    $txt = ("$Name $Path $Signer $Company").ToLower()
    if ($txt -match '\.sys\b|\\drivers\\|\\driverstore\\') { return $false }
    if ($Path -and $Path -match '^(?i)[a-z]:\\windows\\') { return $false }
    $protect = 'microsoft|windows|defender|onedrive|edge|xbox|gaming ?services|gameinput|minecraft|java|explorer|svchost|dwm|' +
        'realtek|intel|nvidia|geforce|amd|radeon|advanced micro|synaptics|elan|alps|dolby|conexant|waves|maxx|nahimic|sound|audio|' +
        'killer|qualcomm|atheros|broadcom|mediatek|wlan|wifi|wi-fi|bluetooth|ethernet|network|storage|\brst\b|optane|nvme|' +
        'touchpad|keyboard|mouse|logitech|\bhid\b|wacom|display|graphics|camera|' +
        'norton|symantec|gen digital|mcafee|avast|avg|bitdefender|kaspersky|eset|malwarebytes|sophos|trend ?micro|webroot|avira|panda|' +
        'f-secure|crowdstrike|sentinel|antivirus|anti-virus|firewall|vpn|tuneup|laptoptuneup|' +
        'hp |hp inc|hewlett|dell|lenovo|asus|asustek|acer|msi |micro-star|samsung|toshiba|dynabook|vaio|huawei|razer|alienware|armoury|myasus|vantage|smartbyte|power|battery|thermal'
    if ($txt -match $protect) { return $false }
    if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue)) {
        try {
            $vi = (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo
            if (("$($vi.CompanyName) $($vi.ProductName)") -match ('(?i)' + $protect)) { return $false }
        } catch {}
    }
    return $true
}

function Get-TUStExeBase([string]$Cmd) {
    if (-not $Cmd) { return '' }
    $c = $Cmd.Trim()
    if ($c -match '^"([^"]+)"') { $c = $Matches[1] }
    elseif ($c -match '^(.+?\.exe)\b') { $c = $Matches[1] }
    try { return ([IO.Path]::GetFileName($c)).ToLowerInvariant() } catch { return '' }
}

# Disable (Task-Manager style) every enabled startup entry that launches $ExeBase. Returns messages.
function Disable-TUStStartupFor([string]$ExeBase, [string]$Reason) {
    $msgs = New-Object System.Collections.Generic.List[string]
    if (-not $ExeBase -or $ExeBase.Length -lt 3) { return $msgs }
    $sa = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
    $offBytes = [byte[]](3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    $items = @()
    foreach ($src in @(
        @{ Run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKCU:\$sa\Run"; Bk = "HKCU\$sa" },
        @{ Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run"; Bk = "HKLM\$sa" },
        @{ Run = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run32"; Bk = "HKLM\$sa" })) {
        try { $key = Get-Item -LiteralPath $src.Run -ErrorAction Stop } catch { continue }
        foreach ($vn in $key.GetValueNames()) {
            if (-not $vn) { continue }
            $cmd = [string]$key.GetValue($vn)
            $items += [pscustomobject]@{ Name = $vn; Cmd = $cmd; Exe = (Get-TUStExeBase $cmd); Appr = $src.Appr; Bk = $src.Bk }
        }
    }
    $shell = $null; try { $shell = New-Object -ComObject WScript.Shell } catch {}
    foreach ($f in @(@{ Dir = [Environment]::GetFolderPath('Startup'); Appr = "HKCU:\$sa\StartupFolder"; Bk = "HKCU\$sa" },
                     @{ Dir = [Environment]::GetFolderPath('CommonStartup'); Appr = "HKLM:\$sa\StartupFolder"; Bk = "HKLM\$sa" })) {
        if (-not $f.Dir -or -not (Test-Path -LiteralPath $f.Dir)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $f.Dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })) {
            $tgt = $file.FullName
            if ($shell -and $file.Extension -eq '.lnk') { try { $tgt = $shell.CreateShortcut($file.FullName).TargetPath } catch {} }
            $items += [pscustomobject]@{ Name = $file.Name; Cmd = $tgt; Exe = (Get-TUStExeBase $tgt); Appr = $f.Appr; Bk = $f.Bk }
        }
    }
    foreach ($si in @($items | Where-Object { $_.Exe -eq $ExeBase.ToLowerInvariant() })) {
        try {
            $enabled = $true
            try { $cur = (Get-ItemProperty -Path $si.Appr -Name $si.Name -ErrorAction Stop).($si.Name); if ($cur -is [byte[]] -and $cur.Length -gt 0 -and ($cur[0] -band 1)) { $enabled = $false } } catch {}
            if (-not $enabled) { $msgs.Add("startup entry '$($si.Name)' was already disabled"); continue }
            Backup-RegKey $si.Bk
            Set-Reg $si.Appr $si.Name $offBytes 'Binary'
            $m1 = "Stopped '$($si.Name)' from starting with Windows ($Reason)."
            Add-Action $m1
            Add-Undo "To turn '$($si.Name)' back on at start-up: Task Manager > Startup apps > right-click '$($si.Name)' > Enable (registry backup of $($si.Bk) is in $TU_Backup)."
            $msgs.Add($m1)
        } catch { $msgs.Add("could not disable startup entry '$($si.Name)': $($_.Exception.Message)") }
    }
    return $msgs
}

function Format-TUStKV($Entry, [int]$Max = 10, [string]$Sep = '; ') {
    if (-not $Entry -or -not $Entry.KV) { return '' }
    $parts = @()
    foreach ($k in @($Entry.KV.Keys | Select-Object -First $Max)) { $parts += ([string]$k + '=' + [string]$Entry.KV[$k]) }
    return ($parts -join $Sep)
}

function Get-TUStHtmlText([string]$Html) {
    if (-not $Html) { return '' }
    $t = $Html -replace '(?s)<[^>]+>', ' '
    try { $t = [System.Net.WebUtility]::HtmlDecode($t) } catch {}
    return (($t -replace '\s+', ' ').Trim())
}

# Read random system files for $Seconds while sampling the physical-disk counters.
function Measure-TUStDriveLatency([int]$Seconds) {
    $r = [pscustomobject]@{ Reads = 0; Unbuffered = 0; MedianMs = $null; P95Ms = $null; MaxMs = $null
                            CounterReadMs = $null; CounterWriteMs = $null; CounterReads = 0; MaxQueue = $null; AvgQueue = $null; Note = '' }
    $files = @()
    try {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $env:windir 'System32') -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 65536 })
        $more = @(Get-ChildItem -LiteralPath (Join-Path $env:windir 'SysWOW64') -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 65536 })
        $files = @($files + $more | Get-Random -Count 600)
    } catch {}
    if ($files.Count -eq 0) { $r.Note = 'no test files found'; return $r }
    $raw0 = $null; $raw1 = $null
    try { $raw0 = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -ErrorAction Stop | Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1 } catch {}
    $lat = New-Object System.Collections.Generic.List[double]
    $queues = New-Object System.Collections.Generic.List[double]
    $buf = New-Object byte[] 65536
    $until = (Get-Date).AddSeconds($Seconds)
    $nextSample = Get-Date
    $fi = 0
    while ((Get-Date) -lt $until) {
        if ((Get-Date) -ge $nextSample) {
            try {
                $q = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -ErrorAction Stop | Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1
                if ($q) { $queues.Add([double]$q.CurrentDiskQueueLength) }
            } catch {}
            $nextSample = (Get-Date).AddSeconds(2)
        }
        if ($fi -ge $files.Count) { Start-Sleep -Milliseconds 200; continue }
        $path = $files[$fi].FullName; $fi++
        $fs = $null
        $tm = [Diagnostics.Stopwatch]::StartNew()
        $ok = $false; $unbuf = $false
        try {
            # 0x20000000 = FILE_FLAG_NO_BUFFERING: bypass the RAM cache so we time the drive itself.
            $fs = New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 1, ([Enum]::ToObject([IO.FileOptions], 0x20000000)))
            [void]$fs.Read($buf, 0, 65536); $ok = $true; $unbuf = $true
        } catch {
            try { if ($fs) { $fs.Dispose() } } catch {}
            $fs = $null
            try {
                $tm.Reset(); $tm.Start()
                $fs = New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 4096)
                [void]$fs.Read($buf, 0, 65536); $ok = $true
            } catch {}
        } finally { try { if ($fs) { $fs.Dispose() } } catch {} }
        $tm.Stop()
        if ($ok) { $lat.Add($tm.Elapsed.TotalMilliseconds); $r.Reads++; if ($unbuf) { $r.Unbuffered++ } }
    }
    try { $raw1 = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -ErrorAction Stop | Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1 } catch {}
    if ($lat.Count -gt 0) {
        $sorted = @($lat | Sort-Object)
        $r.MedianMs = [math]::Round((Get-TUStMedian $sorted), 2)
        $r.P95Ms = [math]::Round([double]$sorted[[int][math]::Min($sorted.Count - 1, [math]::Floor($sorted.Count * 0.95))], 2)
        $r.MaxMs = [math]::Round([double]$sorted[$sorted.Count - 1], 1)
    }
    if ($queues.Count -gt 0) {
        $r.MaxQueue = ($queues | Measure-Object -Maximum).Maximum
        $r.AvgQueue = [math]::Round(($queues | Measure-Object -Average).Average, 2)
    }
    try {
        if ($raw0 -and $raw1) {
            $freq = [double]$raw1.Frequency_PerfTime
            $dRb = [double]$raw1.AvgDisksecPerRead_Base - [double]$raw0.AvgDisksecPerRead_Base
            $dRt = [double]$raw1.AvgDisksecPerRead - [double]$raw0.AvgDisksecPerRead
            if ($dRt -lt 0) { $dRt += 4294967296.0 }
            if ($freq -gt 0 -and $dRb -gt 0) { $r.CounterReadMs = [math]::Round(($dRt / $freq) / $dRb * 1000, 2); $r.CounterReads = [int]$dRb }
            $dWb = [double]$raw1.AvgDisksecPerWrite_Base - [double]$raw0.AvgDisksecPerWrite_Base
            $dWt = [double]$raw1.AvgDisksecPerWrite - [double]$raw0.AvgDisksecPerWrite
            if ($dWt -lt 0) { $dWt += 4294967296.0 }
            if ($freq -gt 0 -and $dWb -gt 0) { $r.CounterWriteMs = [math]::Round(($dWt / $freq) / $dWb * 1000, 2) }
        } else { $r.Note = 'disk performance counters not available' }
    } catch { $r.Note = 'could not read disk counters: ' + $_.Exception.Message }
    return $r
}

function Invoke-SystemTraces {
    $swAll = [Diagnostics.Stopwatch]::StartNew()
    $short = [bool]($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0)
    $L = New-Object System.Collections.Generic.List[string]
    $newBn = New-Object System.Collections.Generic.List[object]
    $fixedList = New-Object System.Collections.Generic.List[string]
    function _stbn([int]$Score, [string]$Title, [string]$Explain, [string]$Fix, [string]$Cost) {
        $newBn.Add(@{ Score = $Score; Title = $Title; Explain = $Explain; Fix = $Fix; Cost = $Cost })
    }
    $traceDir = Join-Path $TU_Root 'traces'
    try { New-Item -ItemType Directory -Path $traceDir -Force | Out-Null } catch {}
    $sys32 = Join-Path $env:windir 'System32'
    $powercfg = Join-Path $sys32 'powercfg.exe'
    Write-TU 'Reading Windows'' own records and running short system traces (about 3-4 minutes)...' 'Cyan'

    # ==================================================================
    # 1. SRUM per-app history
    # ==================================================================
    $L.Add('APP USAGE HISTORY (last 30+ days, from Windows'' own records)')
    $L.Add('-------------------------------------------------------------')
    $srumJumps = @()
    try {
        $rawCsv = Join-Path $traceDir 'srum-raw.csv'
        $rawXml = Join-Path $traceDir 'srum-raw.xml'
        foreach ($old in @($rawCsv, $rawXml)) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
        $dps = $null; try { $dps = Get-Service -Name DPS -ErrorAction Stop } catch {}
        $srumTimeout = 180
        $got = $null; $lastOut = ''
        foreach ($try in @(@{ A = "/srumutil /output `"$rawCsv`" /csv"; F = $rawCsv; X = $false },
                           @{ A = "/srumutil /csv /output `"$rawCsv`""; F = $rawCsv; X = $false },
                           @{ A = "/srumutil /output `"$rawXml`" /xml"; F = $rawXml; X = $true })) {
            if ($swAll.Elapsed.TotalSeconds -gt 200) { break }
            $rr = Invoke-TUStExe $powercfg $try.A $srumTimeout
            $lastOut = $rr.Out; if ($rr.Error) { $lastOut = $rr.Error }
            if ($rr.TimedOut) { $lastOut = "powercfg /srumutil did not finish within $srumTimeout s"; break }
            if ((Test-Path -LiteralPath $try.F) -and (Get-Item -LiteralPath $try.F).Length -gt 0) { $got = $try; break }
        }
        if (-not $got) {
            $why = 'powercfg /srumutil produced no file'
            if ($lastOut) { $why += ' (' + (Get-TUStShort $lastOut 140) + ')' }
            if ($dps -and $dps.Status -ne 'Running') { $why += "; the Diagnostic Policy Service (DPS), which records this history, is $($dps.Status) / $($dps.StartType)" }
            $L.Add('  Could not run because ' + $why + '.')
        } else {
            $fileMB = [math]::Round((Get-Item -LiteralPath $got.F).Length / 1MB, 1)
            $parseBudget = 70; if ($short) { $parseBudget = 25 }
            $swParse = [Diagnostics.Stopwatch]::StartNew()
            $agg = @{}; $firstSeen = @{}; $weekDays = @{}; $tsCache = @{}
            $rows = 0; $partial = $false; $metricName = ''; $fgName = ''
            $minDt = [datetime]::MaxValue; $maxDt = [datetime]::MinValue
            $addRow = {
                param([string]$App, [datetime]$Dt, [double]$Val)
                $dd = $Dt.Date
                $wk = $dd.AddDays( - ((([int]$dd.DayOfWeek) + 6) % 7)).ToString('yyyy-MM-dd')
                if (-not $weekDays.ContainsKey($wk)) { $weekDays[$wk] = @{} }
                $weekDays[$wk][$dd.ToString('yyyy-MM-dd')] = $true
                if (-not $agg.ContainsKey($App)) { $agg[$App] = @{} }
                $h = $agg[$App]
                if ($h.ContainsKey($wk)) { $h[$wk] = $h[$wk] + $Val } else { $h[$wk] = $Val }
                if (-not $firstSeen.ContainsKey($App) -or $Dt -lt $firstSeen[$App]) { $firstSeen[$App] = $Dt }
            }
            $parseTs = {
                param([string]$S)
                $s2 = $S.Trim().Trim('"')
                if ($tsCache.ContainsKey($s2)) { return $tsCache[$s2] }
                $dt = $null; $tmp = [datetime]::MinValue
                if ([datetime]::TryParse($s2, [Globalization.CultureInfo]::CurrentCulture, [Globalization.DateTimeStyles]::None, [ref]$tmp)) { $dt = $tmp }
                elseif ([datetime]::TryParse($s2, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$tmp)) { $dt = $tmp }
                else {
                    $n = 0L
                    if ([long]::TryParse($s2, [ref]$n) -and $n -gt 100000000000000000) { try { $dt = [datetime]::FromFileTime($n) } catch {} }
                }
                $tsCache[$s2] = $dt
                return $dt
            }
            if (-not $got.X) {
                $sr = New-Object IO.StreamReader($got.F, $true)
                try {
                    $hdr = $null
                    for ($hi = 0; $hi -lt 50; $hi++) { $ln = $sr.ReadLine(); if ($null -eq $ln) { break }; if ($ln -match '(?i)appid|app id|application') { $hdr = $ln; break } }
                    if (-not $hdr) { throw 'the exported file has no recognisable header row (no AppId column)' }
                    $cols = @(Split-TUStCsvLine $hdr | ForEach-Object { ([string]$_).Trim().Trim('"') })
                    $iApp = -1; $iTs = -1; $iMet = -1; $iFg = -1
                    for ($ci = 0; $ci -lt $cols.Count; $ci++) {
                        $cn = $cols[$ci]
                        if ($iApp -lt 0 -and $cn -match '(?i)^app ?id$') { $iApp = $ci }
                        if ($iTs -lt 0 -and $cn -match '(?i)timestamp|^time$|^date') { $iTs = $ci }
                    }
                    if ($iApp -lt 0) { for ($ci = 0; $ci -lt $cols.Count; $ci++) { if ($cols[$ci] -match '(?i)app') { $iApp = $ci; break } } }
                    foreach ($pat in @('(?i)background.*cycle|cycle.*background', '(?i)background.*(cpu|energy)', '(?i)cpu.*energy|energy.*cpu', '(?i)cycle', '(?i)cpu.*time', '(?i)total.*energy')) {
                        if ($iMet -ge 0) { break }
                        for ($ci = 0; $ci -lt $cols.Count; $ci++) { if ($cols[$ci] -match $pat -and $cols[$ci] -notmatch '(?i)foreground') { $iMet = $ci; break } }
                    }
                    for ($ci = 0; $ci -lt $cols.Count; $ci++) { if ($cols[$ci] -match '(?i)foreground.*(cycle|cpu|energy)') { $iFg = $ci; break } }
                    if ($iApp -lt 0 -or $iTs -lt 0 -or $iMet -lt 0) { throw ('could not find AppId/TimeStamp/CPU columns; columns are: ' + (Get-TUStShort ($cols -join ', ') 200)) }
                    $metricName = $cols[$iMet]; if ($iFg -ge 0) { $fgName = $cols[$iFg] }
                    while ($true) {
                        $ln = $sr.ReadLine()
                        if ($null -eq $ln) { break }
                        if ($swParse.Elapsed.TotalSeconds -gt $parseBudget) { $partial = $true; break }
                        if ($ln.Length -lt 5) { continue }
                        $fl = Split-TUStCsvLine $ln
                        if ($fl.Count -le [math]::Max($iMet, [math]::Max($iApp, $iTs))) { continue }
                        $val = ConvertTo-TUStDouble $fl[$iMet]
                        if ($null -eq $val -or $val -le 0) { continue }
                        $dt = & $parseTs $fl[$iTs]
                        if ($null -eq $dt) { continue }
                        $app = ([string]$fl[$iApp]).Trim().Trim('"')
                        if (-not $app) { continue }
                        & $addRow $app $dt $val
                        if ($dt -lt $minDt) { $minDt = $dt }; if ($dt -gt $maxDt) { $maxDt = $dt }
                        $rows++
                    }
                } finally { $sr.Dispose() }
            } else {
                # XML fallback: rows are elements whose attributes include an AppId
                $xr = [System.Xml.XmlReader]::Create($got.F)
                try {
                    while ($xr.Read()) {
                        if ($swParse.Elapsed.TotalSeconds -gt $parseBudget) { $partial = $true; break }
                        if ($xr.NodeType -ne [System.Xml.XmlNodeType]::Element -or -not $xr.HasAttributes) { continue }
                        $at = @{}
                        while ($xr.MoveToNextAttribute()) { $at[$xr.Name] = $xr.Value }
                        [void]$xr.MoveToElement()
                        $ka = @($at.Keys | Where-Object { $_ -match '(?i)^app ?id$' }) | Select-Object -First 1
                        $kTs = @($at.Keys | Where-Object { $_ -match '(?i)timestamp' }) | Select-Object -First 1
                        if (-not $ka -or -not $kTs) { continue }
                        if (-not $metricName) {
                            foreach ($pat in @('(?i)background.*cycle', '(?i)background.*(cpu|energy)', '(?i)cpu.*energy', '(?i)cycle', '(?i)total.*energy')) {
                                $km = @($at.Keys | Where-Object { $_ -match $pat -and $_ -notmatch '(?i)foreground' }) | Select-Object -First 1
                                if ($km) { $metricName = $km; break }
                            }
                            if (-not $metricName) { continue }
                        }
                        $val = ConvertTo-TUStDouble ([string]$at[$metricName])
                        if ($null -eq $val -or $val -le 0) { continue }
                        $dt = & $parseTs ([string]$at[$kTs])
                        if ($null -eq $dt) { continue }
                        & $addRow ([string]$at[$ka]) $dt $val
                        if ($dt -lt $minDt) { $minDt = $dt }; if ($dt -gt $maxDt) { $maxDt = $dt }
                        $rows++
                    }
                } finally { $xr.Close() }
            }

            if ($rows -eq 0) {
                $why = 'Windows'' usage history is empty'
                if ($dps -and $dps.Status -ne 'Running') { $why += " - the Diagnostic Policy Service (DPS) that records it is $($dps.Status), so Windows has not been keeping this history" }
                elseif ($metricName) { $why += " (no non-zero '$metricName' values)" }
                $L.Add("  $why. Export was $fileMB MB.")
            } else {
                $weeks = @($weekDays.Keys | Sort-Object)
                $nW = $weeks.Count
                # normalise partial weeks (first/last) to a 7-day rate
                $series = @{}
                foreach ($app in @($agg.Keys)) {
                    $vals = New-Object double[] $nW
                    for ($wi = 0; $wi -lt $nW; $wi++) {
                        $wk = $weeks[$wi]
                        if ($agg[$app].ContainsKey($wk)) {
                            $days = [math]::Max(1, $weekDays[$wk].Count)
                            $vals[$wi] = $agg[$app][$wk] / $days * 7.0
                        }
                    }
                    $series[$app] = $vals
                }
                $nRecent = 4; if ($nW -lt 6) { $nRecent = [int][math]::Floor($nW / 2) }
                $totals = @{}; $recentTot = @{}
                foreach ($app in $series.Keys) {
                    $s = 0.0; $sr2 = 0.0
                    for ($wi = 0; $wi -lt $nW; $wi++) { $s += $series[$app][$wi]; if ($wi -ge $nW - $nRecent) { $sr2 += $series[$app][$wi] } }
                    $totals[$app] = $s; $recentTot[$app] = $sr2
                }
                $allWeekly = @(); for ($wi = 0; $wi -lt $nW; $wi++) { $sw2 = 0.0; foreach ($app in $series.Keys) { $sw2 += $series[$app][$wi] }; $allWeekly += $sw2 }
                $allRecentMed = Get-TUStMedian @($allWeekly | Select-Object -Last ([math]::Max(1, $nRecent)))
                $top5Recent = @($recentTot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5 | ForEach-Object { $_.Key })
                $generic = '^(?i)(svchost\.exe|system|idle|registry|memory compression|services\.exe|lsass\.exe|csrss\.exe|wininit\.exe|smss\.exe|dwm\.exe|explorer\.exe|searchindexer\.exe|wmiprvse\.exe|runtimebroker\.exe|taskhostw\.exe|backgroundtaskhost\.exe|audiodg\.exe|conhost\.exe|powershell\.exe|tiworker\.exe|trustedinstaller\.exe)$'
                $span = '{0} to {1}' -f $minDt.ToString('yyyy-MM-dd'), $maxDt.ToString('yyyy-MM-dd')
                $L.Add(("  Source: powercfg /srumutil, {0} records, {1} apps, {2} weeks ({3}). Measure: '{4}' (normalised per 7 days)." -f $rows, $agg.Count, $nW, $span, $metricName))
                if ($partial) { $L.Add("  NOTE: the export ($fileMB MB) was too big to read fully in the time allowed; figures cover the part that was read.") }
                if (($maxDt - $minDt).TotalDays -lt 45) { $L.Add('  NOTE: Windows only keeps about 30-60 days. If the slowdown started before ' + $minDt.ToString('yyyy-MM-dd') + ', the jump itself is older than these records - then the top list below is what matters.') }
                $weekHdr = @($weeks | ForEach-Object { ([datetime]$_).ToString('MM/dd') }) -join ' '
                $L.Add("  Weeks (Monday): $weekHdr")

                # sharp rises
                $cand = @()
                if ($nRecent -ge 1 -and $nW - $nRecent -ge 1) {
                    foreach ($app in $series.Keys) {
                        $vals = $series[$app]
                        $early = @(); for ($wi = 0; $wi -lt $nW - $nRecent; $wi++) { $early += $vals[$wi] }
                        $late = @(); for ($wi = $nW - $nRecent; $wi -lt $nW; $wi++) { $late += $vals[$wi] }
                        $medE = Get-TUStMedian $early; $medR = Get-TUStMedian $late
                        $share = 0.0; if ($allRecentMed -gt 0) { $share = $medR / $allRecentMed }
                        $isNew = ($firstSeen[$app] -gt $minDt.AddDays(7)) -and ($top5Recent -contains $app)
                        $isJump = ($medR -gt 3 * [math]::Max($medE, 1e-9)) -and $share -ge 0.02
                        if ($isJump -or $isNew) {
                            $jw = ''
                            for ($wi = 0; $wi -lt $nW; $wi++) { if ($vals[$wi] -gt 3 * [math]::Max($medE, 1e-9) -and ($allRecentMed -le 0 -or $vals[$wi] / $allRecentMed -ge 0.02)) { $jw = $weeks[$wi]; break } }
                            $ratio = 0.0; if ($medE -gt 0) { $ratio = $medR / $medE }
                            $cand += [pscustomobject]@{ App = $app; MedE = $medE; MedR = $medR; Share = $share; New = $isNew; JumpWeek = $jw; Ratio = $ratio }
                        }
                    }
                } else { $L.Add('  Not enough weeks of history to compare "before" and "after".') }
                $cand = @($cand | Sort-Object Share -Descending | Select-Object -First 6)
                $L.Add('')
                if ($cand.Count -eq 0) { $L.Add('  No app sharply increased its CPU use in this period (every app''s recent weeks are within 3x of its earlier weeks).') }
                else { $L.Add('  APPS WHOSE CPU USE JUMPED (recent weeks vs earlier weeks):') }
                foreach ($c in $cand) {
                    $nm = Get-TUStAppName $c.App
                    $path = Resolve-TUStDevicePath $c.App
                    $sig = Get-TUStSig $path
                    $inst = 'still installed'; if (-not $sig.Exists) { $inst = 'file not found now (uninstalled, moved, or a packaged/system app)' }
                    $sigTxt = $sig.Status; if ($sig.Signer) { $sigTxt += ' (' + $sig.Signer + ')' }
                    $why = ''
                    if ($c.New -and $c.MedE -le 0) { $why = 'NEW in this period and now a top-5 CPU user' }
                    elseif ($c.Ratio -gt 0) { $why = ('{0:N1}x more per week than before' -f $c.Ratio) }
                    else { $why = 'went from almost nothing to a large share' }
                    $vals = $series[$c.App]
                    $L.Add(('  * {0}: {1}; {2:N0}% of all recorded CPU in recent weeks.' -f (Get-TUStShort $nm 50), $why, ($c.Share * 100)))
                    $L.Add('      path: ' + (Get-TUStShort $path 110))
                    $L.Add(('      first seen {0}; jump week {1}; {2}; signature {3}' -f $firstSeen[$c.App].ToString('yyyy-MM-dd'), $(if ($c.JumpWeek) { $c.JumpWeek } else { 'n/a' }), $inst, $sigTxt))
                    $L.Add('      trend [' + (Format-TUStSpark $vals) + '] ' + ((@($vals | ForEach-Object { Format-TUStNum $_ })) -join ' '))
                    $srumJumps += [pscustomobject]@{ App = $c.App; Name = $nm; Path = $path; Sig = $sig; Why = $why; Share = $c.Share; JumpWeek = $c.JumpWeek; First = $firstSeen[$c.App]; Trend = ((@($vals | ForEach-Object { Format-TUStNum $_ })) -join ' ') }
                }
                $L.Add('')
                $L.Add("  TOP 10 CPU USERS OVER THE WHOLE PERIOD ($metricName):")
                $grand = 0.0; foreach ($v in $totals.Values) { $grand += $v }
                foreach ($kv in @($totals.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 10)) {
                    $pct = 0.0; if ($grand -gt 0) { $pct = $kv.Value / $grand * 100 }
                    $L.Add(('   {0,5:N1}%  [{1}]  {2}' -f $pct, (Format-TUStSpark $series[$kv.Key]), (Get-TUStShort (Resolve-TUStDevicePath $kv.Key) 80)))
                }
                if ($fgName) { $L.Add("  (A separate foreground column '$fgName' exists; the figures above exclude it where possible.)") }

                # evidence CSV: top 25 + flagged apps, per week
                try {
                    $evApps = @(@($totals.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 25 | ForEach-Object { $_.Key }) + @($cand | ForEach-Object { $_.App }) | Select-Object -Unique)
                    $evRows = New-Object System.Collections.Generic.List[object]
                    foreach ($app in $evApps) {
                        $flag = ''; if (@($cand | Where-Object { $_.App -eq $app }).Count -gt 0) { $flag = 'JUMPED' }
                        for ($wi = 0; $wi -lt $nW; $wi++) {
                            $evRows.Add([pscustomobject]@{ App = (ConvertTo-TUStAscii $app); WeekStarting = $weeks[$wi]; DaysRecorded = $weekDays[$weeks[$wi]].Count
                                                           ValuePer7Days = [math]::Round($series[$app][$wi], 0); Metric = $metricName
                                                           FirstSeen = $firstSeen[$app].ToString('yyyy-MM-dd HH:mm'); Flag = $flag })
                        }
                    }
                    $evRows | Export-Csv -Path (Join-Path $TU_Root 'evidence-srum.csv') -NoTypeInformation -Encoding ASCII
                    $L.Add('  Evidence: ' + (Join-Path $TU_Root 'evidence-srum.csv'))
                } catch { $L.Add('  (could not save evidence-srum.csv: ' + $_.Exception.Message + ')') }

                # bottlenecks + safe startup fix
                $nBn = 0
                foreach ($j in $srumJumps) {
                    if ($nBn -ge 3) { break }
                    $base = ''; if ($j.Name -match '(?i)\.exe$') { $base = $j.Name } else { try { $base = [IO.Path]::GetFileName($j.Path) } catch {} }
                    if (-not $base -or $base -match $generic) { continue }
                    if ($j.Share -lt 0.05) { continue }
                    $nBn++
                    $safe = $j.Sig.Exists -and (Test-TUStSafeToTouch $j.Name $j.Path $j.Sig.Signer $j.Sig.Company)
                    $fixTxt = 'Open Task Manager > Processes, find it, and if you do not need it uninstall it (Settings > Apps) or turn off its background/start-up option.'
                    if ($safe) {
                        $msgs = @(Disable-TUStStartupFor $base ("Windows' own usage records show its background CPU use jumped: " + $j.Why))
                        foreach ($mm in $msgs) { $fixedList.Add($mm) }
                        if (@($msgs | Where-Object { $_ -like 'Stopped*' }).Count -gt 0) { $fixTxt = 'The tool stopped it from starting with Windows (undo in Task Manager > Startup apps). If you do not use it, uninstall it.' }
                    } elseif (-not $j.Sig.Exists) { $fixTxt = 'The program file is no longer at that path; if the slowness is gone, nothing to do. Otherwise check Settings > Apps for it.' }
                    else { $fixTxt = 'It is Microsoft, a driver utility or security software, so the tool did not touch it. Check its settings (e.g. scheduled scans) or update it.' }
                    $jwTxt = ''; if ($j.JumpWeek) { $jwTxt = " starting the week of $($j.JumpWeek)" }
                    _stbn 90 ("'" + $j.Name + "' started using much more CPU in the background" + $jwTxt) `
                        ("Proof from Windows' own usage records (SRUM): " + $j.Why + ('; it is {0:N0}% of all recorded CPU use in recent weeks. Weekly trend: {1}. First seen {2}. Path: {3}. Signature: {4} {5}.' -f ($j.Share * 100), $j.Trend, $j.First.ToString('yyyy-MM-dd'), $j.Path, $j.Sig.Status, $j.Sig.Signer).Replace(' .', '.')) `
                        $fixTxt 'Free'
                }
                $TU_Info.SrumJumps = $srumJumps
            }
            if ((Test-Path -LiteralPath $got.F) -and (Get-Item -LiteralPath $got.F).Length -gt 50MB) { Remove-Item -LiteralPath $got.F -Force -ErrorAction SilentlyContinue }
        }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    # ==================================================================
    # 2. powercfg /energy
    # ==================================================================
    $L.Add('POWER & EFFICIENCY TRACE (powercfg /energy)')
    $L.Add('-------------------------------------------')
    try {
        $dur = 60; if ($short -or $swAll.Elapsed.TotalSeconds -gt 150) { $dur = 20 }
        $html = Join-Path $traceDir 'energy-report.html'
        Remove-Item -LiteralPath $html -Force -ErrorAction SilentlyContinue
        $er = Invoke-TUStExe $powercfg ("/energy /output `"$html`" /duration $dur") 180
        if (-not (Test-Path -LiteralPath $html)) {
            $why = 'powercfg /energy produced no report'
            if ($er.TimedOut) { $why = 'powercfg /energy did not finish within 3 minutes' }
            elseif ($er.Error) { $why += ' (' + (Get-TUStShort $er.Error 120) + ')' }
            elseif ($er.Out) { $why += ' (' + (Get-TUStShort $er.Out 140) + ')' }
            $L.Add('  Could not run because ' + $why + '. (Another trace may already be running, or the kernel logger is busy.)')
        } else {
            $doc = [IO.File]::ReadAllText($html)
            # Current format (Windows 10/11): <div class="log-entry"> blocks; severity in a class containing
            # error-log-entry / warning-log-entry / info-log-entry; title in log-entry-header; description in
            # log-entry-description; details as <td><span class="detail-name">Key</span></td><td>Value</td>.
            $entries = @()
            $blocks = [regex]::Split($doc, '(?i)<div class="log-entry">')
            for ($bi = 1; $bi -lt $blocks.Count; $bi++) {
                $chunk = $blocks[$bi]
                $sev = 'inf'
                if ($chunk -match '(?i)error-log-entry') { $sev = 'err' }
                elseif ($chunk -match '(?i)warning-log-entry') { $sev = 'warn' }
                $hm = ([regex]'(?is)class="log-entry-header"[^>]*>(.*?)</div>').Match($chunk)
                if (-not $hm.Success) { continue }
                $title = Get-TUStHtmlText $hm.Groups[1].Value
                $desc = ''
                $dm = ([regex]'(?is)class="log-entry-description"[^>]*>(.*?)</div>').Match($chunk); if ($dm.Success) { $desc = Get-TUStHtmlText $dm.Groups[1].Value }
                $kv = [ordered]@{}
                foreach ($pm in ([regex]'(?is)<td[^>]*>\s*(?:<span class="detail-name">)?(.*?)(?:</span>)?\s*</td>\s*<td[^>]*>(.*?)</td>').Matches($chunk)) {
                    $k = Get-TUStHtmlText $pm.Groups[1].Value; $v = Get-TUStHtmlText $pm.Groups[2].Value
                    if ($k -and $k.Length -lt 80) {
                        if ($kv.Contains($k)) { $n2 = 2; while ($kv.Contains("$k #$n2")) { $n2++ }; $kv["$k #$n2"] = $v } else { $kv[$k] = $v }
                    }
                }
                $entries += [pscustomobject]@{ Sev = $sev; Title = $title; KV = $kv; Desc = $desc; Chunk = $chunk }
            }
            # Older format fallback: <span class="err|warn|inf">Title</span> ... <td class="label">Key</td><td>Value</td>
            if ($entries.Count -eq 0) {
                $hits = @(([regex]'(?is)<span class="(err|warn|inf)">(.*?)</span>').Matches($doc))
                for ($hi = 0; $hi -lt $hits.Count; $hi++) {
                    $mt = $hits[$hi]
                    $title = Get-TUStHtmlText $mt.Groups[2].Value
                    if ($title -notmatch ':') { continue }
                    $endIx = $doc.Length; if ($hi + 1 -lt $hits.Count) { $endIx = $hits[$hi + 1].Index }
                    $chunk = $doc.Substring($mt.Index, $endIx - $mt.Index)
                    $kv = [ordered]@{}
                    foreach ($pm in ([regex]'(?is)<td class="label">(.*?)</td>\s*<td[^>]*>(.*?)</td>').Matches($chunk)) {
                        $k = Get-TUStHtmlText $pm.Groups[1].Value; $v = Get-TUStHtmlText $pm.Groups[2].Value
                        if ($k -and -not $kv.Contains($k)) { $kv[$k] = $v }
                    }
                    $desc = ''
                    $dm = ([regex]'(?is)<td class="description">(.*?)</td>').Match($chunk); if ($dm.Success) { $desc = Get-TUStHtmlText $dm.Groups[1].Value }
                    $entries += [pscustomobject]@{ Sev = $mt.Groups[1].Value.ToLower(); Title = $title; KV = $kv; Desc = $desc; Chunk = $chunk }
                }
            }
            # Our own tool keeps the PC awake and uses the high-performance plan on purpose - drop those self-inflicted items.
            $entries = @($entries | Where-Object {
                $selfReq = ($_.Title -match '(?i)^System Availability Requests' -and (($_.KV.Values -join ' ') -match '(?i)WindowsPowerShell\\v1\.0\\powershell\.exe'))
                $selfPlan = ($_.Title -match '(?i)^Power Policy:(Power Plan Personality is High Performance|Display timeout disabled|Sleep timeout is disabled|Disk idle is disabled|PCI Express ASPM is disabled|Minimum processor performance state is 100%)')
                -not ($selfReq -or $selfPlan)
            })
            $nErr = @($entries | Where-Object { $_.Sev -eq 'err' }).Count
            $nWarn = @($entries | Where-Object { $_.Sev -eq 'warn' }).Count
            $L.Add(("  Traced {0} s: {1} errors, {2} warnings, {3} information items. Full report: {4}" -f $dur, $nErr, $nWarn, @($entries | Where-Object { $_.Sev -eq 'inf' }).Count, $html))
            if ($entries.Count -eq 0) { $L.Add('  The report could not be read (unexpected format) - open the HTML file above to see it.') }

            # Timer resolution
            $timers = @()
            foreach ($en in @($entries | Where-Object { $_.Title -match '(?i)Timer Resolution:Outstanding Timer Request' })) {
                $pp = ''; $per = $null; $ppid = ''
                foreach ($k in $en.KV.Keys) {
                    if ($k -match '(?i)Requested Period') { $per = ConvertTo-TUStDouble $en.KV[$k] }
                    elseif ($k -match '(?i)Process Path|Requesting Process$|Image') { if (-not $pp) { $pp = $en.KV[$k] } }
                    elseif ($k -match '(?i)Process ID') { $ppid = $en.KV[$k] }
                }
                $full = Resolve-TUStDevicePath $pp
                $kind = 'third-party'
                if ($full -match '(?i)\\windows\\|\\program files( \(x86\))?\\windowsapps\\microsoft') { $kind = 'Windows' }
                elseif ($full -match '(?i)steam|epic games|riot|\\games\\|minecraft|javaw?\.exe|battle\.net|origin|\\ea |ubisoft|gog|xbox|roblox|fortnite|valorant') { $kind = 'game' }
                elseif ($full -match '(?i)chrome|msedge|firefox|opera|brave|vivaldi|spotify|vlc|discord|zoom|teams|obs|music|media|player') { $kind = 'browser/media (normal while playing audio/video)' }
                $timers += [pscustomobject]@{ Path = $full; Ms = $(if ($null -ne $per) { $per / 10000.0 } else { $null }); PID = $ppid; Kind = $kind }
            }
            if ($timers.Count -eq 0) { $L.Add('  Timer resolution: no program forced a faster system timer during the trace (good).') }
            else {
                $L.Add('  Programs forcing a faster system timer (keeps the CPU from resting = heat, battery drain, less turbo headroom):')
                foreach ($t in $timers) { $L.Add(('   - {0} ms  {1}  [{2}]' -f $(if ($null -ne $t.Ms) { '{0:N1}' -f $t.Ms } else { '?' }), (Get-TUStShort $t.Path 85), $t.Kind)) }
                $bad = @($timers | Where-Object { $_.Kind -eq 'third-party' -and $null -ne $_.Ms -and $_.Ms -le 2 })
                if ($bad.Count -gt 0) {
                    $bt = $bad[0]
                    _stbn 70 ("'" + [IO.Path]::GetFileName($bt.Path) + "' forces the processor to wake up " + ('{0:N0}' -f (1000 / [math]::Max($bt.Ms, 0.1))) + ' times a second') `
                        ("Proof from Windows' power trace (powercfg /energy): it requested a {0:N1} ms timer (normal is 15.6 ms) at {1}. Background apps doing this stop the CPU from resting, add heat and can cause throttling. Report: {2}" -f $bt.Ms, $bt.Path, $html) `
                        'Close or uninstall that program, or turn off its start-up entry in Task Manager > Startup apps, if you do not need it running all the time.' 'Free'
                }
            }
            # Processor power management
            $ppm = @($entries | Where-Object { $_.Title -match '(?i)^Processor Power Management' -and $_.Sev -ne 'inf' })
            if ($ppm.Count -eq 0) { $L.Add('  Processor power management: no problems reported.') }
            foreach ($en in $ppm) { $L.Add(('  [{0}] {1} {2}' -f $en.Sev.ToUpper(), (Get-TUStShort $en.Title 90), (Get-TUStShort (Format-TUStKV $en 4) 120))) }
            $ppmBad = @($ppm | Where-Object { $_.Sev -eq 'err' -or $_.Title -match '(?i)maximum|disabled|limit|throttl' })
            if ($ppmBad.Count -gt 0) {
                _stbn 75 'The processor''s power management is limited or broken' `
                    ("Proof from Windows' power trace (powercfg /energy): " + (Get-TUStShort ((@($ppmBad | ForEach-Object { $_.Title + ' ' + (Format-TUStKV $_ 4) })) -join ' | ') 400) + ". Report: $html") `
                    'The tool resets the power plan later. If this remains: update BIOS/chipset drivers from the laptop maker, and check the maker''s power/thermal app is not set to a quiet/eco mode.' 'Free'
            }
            # USB suspend / power policy / platform
            foreach ($grp in @(@{ P = '(?i)^USB Suspend'; N = 'USB devices that never sleep' }, @{ P = '(?i)^Power Policy'; N = 'Power plan settings flagged' }, @{ P = '(?i)^Platform Power Management'; N = 'Platform power management' }, @{ P = '(?i)^(Battery|System Availability Requests)'; N = 'Battery / wake requests' })) {
                $ge = @($entries | Where-Object { $_.Title -match $grp.P -and $_.Sev -ne 'inf' })
                if ($ge.Count -eq 0) { continue }
                $L.Add(('  {0} ({1}):' -f $grp.N, $ge.Count))
                foreach ($en in @($ge | Select-Object -First 5)) {
                    $det = Format-TUStKV $en 3
                    $L.Add(('   - [{0}] {1} {2}' -f $en.Sev, (Get-TUStShort $en.Title 80), (Get-TUStShort $det 110)))
                }
            }
            # CPU utilisation
            $cpuEn = @($entries | Where-Object { $_.Title -match '(?i)^CPU Utilization' })
            foreach ($en in @($cpuEn | Select-Object -First 1)) {
                $rowsCpu = @()
                foreach ($rm in ([regex]'(?is)<tr[^>]*>\s*<td[^>]*>([^<]{3,})</td>\s*<td[^>]*>\s*([\d.,]+)\s*</td>').Matches($en.Chunk)) {
                    $mod = Get-TUStHtmlText $rm.Groups[1].Value; $pv = ConvertTo-TUStDouble $rm.Groups[2].Value
                    if ($mod -and $null -ne $pv -and $mod -notmatch '(?i)^module$') { $rowsCpu += [pscustomobject]@{ M = $mod; P = $pv } }
                }
                $L.Add('  ' + $en.Title + ':')
                if ($rowsCpu.Count -eq 0) { $L.Add('   (no per-module figures in the report)') }
                foreach ($rc in @($rowsCpu | Sort-Object P -Descending | Select-Object -First 6)) { $L.Add(('   {0,6:N2}%  {1}' -f $rc.P, (Get-TUStShort (Resolve-TUStDevicePath $rc.M) 90))) }
            }
            try {
                $ev = @($entries | ForEach-Object { '[' + $_.Sev + '] ' + $_.Title + "`r`n    " + (Format-TUStKV $_ 30 "`r`n    ") })
                [IO.File]::WriteAllText((Join-Path $TU_Root 'evidence-energy.txt'), (ConvertTo-TUStAscii ($ev -join "`r`n")), [Text.Encoding]::ASCII)
            } catch {}
        }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    # ==================================================================
    # 3 + 5. Kernel trace (WPR) with drive latency test inside the window
    # ==================================================================
    $kt = New-Object System.Collections.Generic.List[string]
    $lat = $null; $latDuringTrace = $false
    $wpr = Join-Path $sys32 'wpr.exe'
    $tracerpt = Join-Path $sys32 'tracerpt.exe'
    $win = 30; if ($short -or $swAll.Elapsed.TotalSeconds -gt 200) { $win = 10 }
    $recording = $false
    try {
        if (-not (Test-Path -LiteralPath $wpr)) { $kt.Add('  Could not run because Windows Performance Recorder (wpr.exe) is not on this PC.') }
        else {
            $etl = Join-Path $traceDir 'kernel.etl'
            Remove-Item -LiteralPath $etl -Force -ErrorAction SilentlyContinue
            $st = Invoke-TUStExe $wpr '-start CPU -start DiskIO -filemode' 60
            if ($st.Code -ne 0 -and $st.Out -match '(?i)already|0xc5583001') { [void](Invoke-TUStExe $wpr '-cancel' 60); $st = Invoke-TUStExe $wpr '-start CPU -start DiskIO -filemode' 60 }
            if ($st.Code -ne 0) { $st = Invoke-TUStExe $wpr '-start GeneralProfile -filemode' 60 }
            if ($st.Code -ne 0) { $kt.Add('  Could not run because wpr refused to start (' + (Get-TUStShort ($st.Out + ' ' + $st.Error) 150) + ').') }
            else {
                $recording = $true
                try { $lat = Measure-TUStDriveLatency $win; $latDuringTrace = $true } catch { Start-Sleep -Seconds $win }
                $sp = Invoke-TUStExe $wpr ("-stop `"$etl`" -skipPdbGen") 180
                if (-not (Test-Path -LiteralPath $etl)) { $sp = Invoke-TUStExe $wpr ("-stop `"$etl`"") 180 }
                if (Test-Path -LiteralPath $etl) { $recording = $false }
                if (-not (Test-Path -LiteralPath $etl)) { $kt.Add('  Could not run because wpr did not save the trace (' + (Get-TUStShort ($sp.Out + ' ' + $sp.Error) 150) + ').') }
                else {
                    $etlMB = [math]::Round((Get-Item -LiteralPath $etl).Length / 1MB, 0)
                    $dump = Join-Path $traceDir 'kernel-dump.xml'; $sumF = Join-Path $traceDir 'kernel-summary.txt'; $repF = Join-Path $traceDir 'kernel-report.xml'
                    foreach ($of in @($dump, $sumF, $repF)) { Remove-Item -LiteralPath $of -Force -ErrorAction SilentlyContinue }
                    $tLeft = [int][math]::Max(60, [math]::Min(300, 230 - $swAll.Elapsed.TotalSeconds))
                    if (-not (Test-Path -LiteralPath $tracerpt)) { $kt.Add("  Kernel trace captured ($etlMB MB) but not summarized: tracerpt.exe is missing.") }
                    else {
                        $tr = Invoke-TUStExe $tracerpt ("`"$etl`" -o `"$dump`" -of XML -summary `"$sumF`" -report `"$repF`" -y") $tLeft
                        $groups = @()
                        if ((Test-Path -LiteralPath $repF) -and (Get-Item -LiteralPath $repF).Length -lt 60MB) {
                            try {
                                $xd = New-Object System.Xml.XmlDocument
                                $xd.Load($repF)
                                $found = New-Object System.Collections.Generic.List[object]
                                $stack = New-Object System.Collections.Stack
                                $stack.Push(@($xd.DocumentElement, ''))
                                $visited = 0
                                while ($stack.Count -gt 0 -and $visited -lt 200000) {
                                    $pair = $stack.Pop(); $node = $pair[0]; $ctx = [string]$pair[1]; $visited++
                                    if ($node -isnot [System.Xml.XmlElement]) { continue }
                                    $vals = @{}
                                    foreach ($a in $node.Attributes) { $vals[$a.Name] = $a.Value }
                                    foreach ($ch in $node.ChildNodes) { if ($ch -is [System.Xml.XmlElement] -and $ch.ChildNodes.Count -eq 1 -and $ch.FirstChild -is [System.Xml.XmlText]) { $vals[$ch.Name] = $ch.InnerText } }
                                    $nmKey = @($vals.Keys | Where-Object { $_ -match '(?i)^(name|image|imagename|module|process|processname|file|filename|driver)$' }) | Select-Object -First 1
                                    if ($nmKey -and $vals[$nmKey]) {
                                        foreach ($k in $vals.Keys) {
                                            if ($k -match '(?i)^(pid|id|tid|key|version)$' -or $k -eq $nmKey) { continue }
                                            if ($k -notmatch '(?i)cpu|usage|time|count|read|write|io|byte|dpc|isr|percent|util|event') { continue }
                                            $nv = ConvertTo-TUStDouble ([string]$vals[$k])
                                            if ($null -ne $nv -and $nv -gt 0) { $found.Add([pscustomobject]@{ Section = $ctx; Name = [string]$vals[$nmKey]; Metric = $k; Value = $nv }) }
                                        }
                                    }
                                    $newCtx = $ctx
                                    $ttl = $node.GetAttribute('title'); if (-not $ttl -and $node.Name -match '(?i)table|section') { $ttl = $node.GetAttribute('name') }
                                    if ($ttl) { $newCtx = $ttl }
                                    foreach ($ch in $node.ChildNodes) { if ($ch -is [System.Xml.XmlElement]) { $stack.Push(@($ch, $newCtx)) } }
                                }
                                $groups = @($found | Group-Object { $_.Section + '|' + $_.Metric } | Sort-Object @{ Expression = { if ($_.Name -match '(?i)dpc|isr') { 0 } elseif ($_.Name -match '(?i)cpu|usage|time') { 1 } elseif ($_.Name -match '(?i)disk|read|write|io') { 2 } else { 3 } } }, @{ Expression = { $_.Count }; Descending = $true } | Select-Object -First 8)
                            } catch { $kt.Add('  (could not read the tracerpt report: ' + (Get-TUStShort $_.Exception.Message 120) + ')') }
                        }
                        if ($groups.Count -eq 0) {
                            $why = ''
                            if ($tr.TimedOut) { $why = " (tracerpt did not finish within $tLeft s)" } elseif ($tr.Code -ne 0 -and $tr.Out) { $why = ' (' + (Get-TUStShort $tr.Out 120) + ')' }
                            $kt.Add("  Kernel trace captured ($win s, $etlMB MB) but not summarized$why. No per-process figures are claimed.")
                        } else {
                            $kt.Add("  Kernel trace captured ($win s, $etlMB MB, profiles CPU + DiskIO), summarized by tracerpt:")
                            foreach ($g in $groups) {
                                $parts = $g.Name.Split('|')
                                $kt.Add(('   {0} / {1}:' -f (Get-TUStShort $parts[0] 50), $parts[1]))
                                foreach ($it in @($g.Group | Sort-Object Value -Descending | Select-Object -First 5)) { $kt.Add(('     {0,12}  {1}' -f (Format-TUStNum $it.Value), (Get-TUStShort $it.Name 80))) }
                            }
                        }
                        $kt.Add('  Files kept: ' + $traceDir + ' (kernel-summary.txt, kernel-report.xml)')
                        Remove-Item -LiteralPath $dump -Force -ErrorAction SilentlyContinue
                    }
                    Remove-Item -LiteralPath $etl -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } catch { $kt.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    finally {
        if ($recording) { try { [void](Invoke-TUStExe $wpr '-cancel' 60) } catch {} }
        try { Get-ChildItem -LiteralPath $traceDir -Filter '*.etl' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue } catch {}
    }
    $L.Add('KERNEL TRACE (' + $win + ' s)')
    $L.Add('-------------------')
    foreach ($x in $kt) { $L.Add($x) }
    $L.Add('')

    # ==================================================================
    # 4. Memory test history
    # ==================================================================
    $L.Add('MEMORY TEST HISTORY')
    $L.Add('-------------------')
    try {
        $mev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } -ErrorAction SilentlyContinue)
        if ($mev.Count -eq 0) {
            $L.Add('  Windows Memory Diagnostic has never been run on this PC (no results in the System log).')
            Add-Finding 'Tip: the RAM has never been tested. To rule out faulty memory, press Win+R, type mdsched.exe, choose "Restart now and check for problems" (about 20 minutes; the result appears after Windows starts).'
        } else {
            $badEv = @()
            foreach ($me in @($mev | Sort-Object TimeCreated -Descending | Select-Object -First 10)) {
                $msgTxt = ''; try { $msgTxt = [string]$me.Message } catch {}
                $res = 'unknown result'
                if ($msgTxt -match '(?i)no errors|did not detect') { $res = 'no errors' }
                elseif ($msgTxt -match '(?i)detected (hardware )?errors|memory errors were (found|detected)') { $res = 'ERRORS FOUND'; $badEv += $me }
                elseif (-not $msgTxt -and @(1102, 1202, 2002) -contains [int]$me.Id) { $res = 'possible errors (message unavailable - not counted as proof)' }
                elseif (-not $msgTxt -and @(1101, 1201, 2001) -contains [int]$me.Id) { $res = 'no errors (by event ID)' }
                $L.Add(('  {0}  event {1}: {2}  {3}' -f $me.TimeCreated.ToString('yyyy-MM-dd HH:mm'), $me.Id, $res, (Get-TUStShort $msgTxt 80)))
            }
            if ($badEv.Count -gt 0) {
                $b0 = $badEv[0]
                _stbn 100 'RAM is faulty (Windows Memory Diagnostic found errors)' `
                    ("Proof: System log, Microsoft-Windows-MemoryDiagnostics-Results event {0} on {1}: {2}" -f $b0.Id, $b0.TimeCreated.ToString('yyyy-MM-dd HH:mm'), (Get-TUStShort ([string]$b0.Message) 200)) `
                    'Back up your files now. Faulty memory causes slowness, crashes and file corruption. Re-seat the RAM stick(s) if you are comfortable, otherwise replace the RAM (a shop can test it).' 'About 25-60 for a laptop RAM stick (if it is not soldered)'
            }
        }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    # ==================================================================
    # 5. Drive response under load
    # ==================================================================
    $L.Add('DRIVE RESPONSE UNDER LOAD')
    $L.Add('-------------------------')
    try {
        if (-not $lat) { $secs = 15; if ($short) { $secs = 8 }; $lat = Measure-TUStDriveLatency $secs }
        $ctxTxt = 'standalone test'; if ($latDuringTrace) { $ctxTxt = 'measured during the kernel trace window (the trace itself also writes to the drive)' }
        $L.Add(("  {0} reads of 64 KB from random system files ({1} bypassing the RAM cache), {2}." -f $lat.Reads, $lat.Unbuffered, $ctxTxt))
        if ($null -ne $lat.MedianMs) { $L.Add(("  Our own timing per read: median {0} ms, 95th percentile {1} ms, worst {2} ms." -f $lat.MedianMs, $lat.P95Ms, $lat.MaxMs)) }
        if ($null -ne $lat.CounterReadMs) { $L.Add(("  Windows disk counters: average read {0} ms over {1} reads; average write {2} ms; queue length avg {3}, max {4}." -f $lat.CounterReadMs, $lat.CounterReads, $(if ($null -ne $lat.CounterWriteMs) { $lat.CounterWriteMs } else { 'n/a' }), $lat.AvgQueue, $lat.MaxQueue)) }
        if ($lat.Note) { $L.Add('  Note: ' + $lat.Note) }
        $slowCtr = ($null -ne $lat.CounterReadMs -and $lat.CounterReadMs -gt 50 -and $lat.CounterReads -ge 20)
        $slowOwn = ($null -ne $lat.MedianMs -and $lat.Unbuffered -ge 50 -and $lat.MedianMs -gt 50)
        if ($slowCtr -or $slowOwn) {
            $L.Add('  VERDICT: the drive is struggling - over 50 ms per read under light load (a healthy SSD answers in under 1-2 ms, a healthy hard drive in 5-20 ms).')
            $dt0 = 'drive'; if ($TU_Info.DiskType) { $dt0 = [string]$TU_Info.DiskType }
            _stbn 85 'The system drive responds very slowly' `
                ("Measured: average read {0} ms (Windows counters), median {1} ms per 64 KB read (own timing), queue up to {2}, on a light load. Drive type: {3}." -f $lat.CounterReadMs, $lat.MedianMs, $lat.MaxQueue, $dt0) `
                'Back up your files. Check the drive health in the report; if it is a hard drive (HDD) or failing, replace it with an SSD - the biggest speed-up possible for an old laptop.' 'About 30-60 for a 500 GB SSD'
        } elseif ($lat.Reads -gt 0) { $L.Add('  VERDICT: drive response is within normal range for its type under light load.') }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    if ($fixedList.Count -gt 0) {
        $L.Add('CHANGED BY THIS STEP')
        foreach ($fx in $fixedList) { $L.Add('  - ' + (Get-TUStShort $fx 200)) }
        $L.Add('')
    }

    $lines = @($L | Select-Object -First 170 | ForEach-Object { ([string]$_ -replace '[^\x20-\x7E]', '?').TrimEnd() })
    if ($L.Count -gt 170) { $lines += '  ... (trimmed; see evidence files in ' + $TU_Root + ')' }
    $TU_Info.SystemTracesText = ($lines -join "`r`n")

    try {
        if ($newBn.Count -gt 0) {
            $mine = @()
            foreach ($b in @($newBn | Sort-Object { $_.Score } -Descending)) {
                $mine += @{ Title = (ConvertTo-TUStAscii $b.Title); Explain = (ConvertTo-TUStAscii $b.Explain); Fix = (ConvertTo-TUStAscii $b.Fix); Cost = (ConvertTo-TUStAscii $b.Cost) }
                Add-Finding ("PROVEN: {0}. {1} What to do: {2}" -f (ConvertTo-TUStAscii $b.Title), (ConvertTo-TUStAscii $b.Explain), (ConvertTo-TUStAscii $b.Fix))
            }
            $old = @()
            if ($TU_Info.ContainsKey('Bottlenecks') -and $TU_Info.Bottlenecks) { $old = @($TU_Info.Bottlenecks | Where-Object { $_ -and $_.Title -ne 'No hardware bottleneck found' }) }
            $TU_Info.Bottlenecks = @($mine + $old)
        }
    } catch {}

    foreach ($ln in $lines) { Write-TU $ln 'White' }
    Write-TU ("System traces finished in {0:N0} s ({1} proven problem(s))." -f $swAll.Elapsed.TotalSeconds, $newBn.Count) 'Cyan'
}

function Get-SystemTracesReportText {
    try { if ($TU_Info -and $TU_Info.ContainsKey('SystemTracesText') -and $TU_Info.SystemTracesText) { return [string]$TU_Info.SystemTracesText } } catch {}
    return ''
}
# ============================================================================
#  19-persistence-audit: forensic auto-start (ASEP) audit in the style of
#  Sysinternals Autoruns + incident-response triage:
#   - every auto-start location (Run keys of every loaded user hive, Startup
#     folders, Winlogon, AppInit, IFEO, SilentProcessExit, LSA, print monitors,
#     netsh helpers, BootExecute, Active Setup, services, scheduled tasks, WMI
#     event subscriptions), each with signature, file dates and a suspicion score
#   - third-party kernel drivers (+ test-signing / integrity-check boot flags)
#   - live network connections mapped to processes (mining pools, unsigned)
#   - Defender scan + hash of the worst files, careful reversible remediation
#  Defines: Invoke-PersistenceAudit (after Invoke-RootCauseTimeline),
#           Get-PersistenceReportText
# ============================================================================

function ConvertTo-TUPAAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[^\x09\x0A\x0D\x20-\x7E]', '?')
}

function Get-TUPAShort([string]$Text, [int]$Max = 120) {
    $t = (ConvertTo-TUPAAscii $Text) -replace '\s+', ' '
    if ($t.Length -gt $Max) { return $t.Substring(0, $Max - 3) + '...' }
    return $t
}

function Test-TUPAFile([string]$Path) {
    if ([string]::IsNullOrEmpty($Path)) { return $false }
    try { return [IO.File]::Exists($Path) } catch { return $false }
}

# Folders a normal (non-admin) user or any program can write to: classic malware homes.
function Test-TUPAUserWritable([string]$Path) {
    if (-not $Path) { return $false }
    $p = $Path.ToLowerInvariant()
    if ($p -match '^[a-z]:\\users\\') { return $true }
    if ($p -match '\\appdata\\(local|roaming|locallow)\\') { return $true }
    if ($p -match '\\temp\\') { return $true }
    if ($p -match '^[a-z]:\\programdata\\[^\\]+$') { return $true }
    if ($p -match '^[a-z]:\\\$recycle\.bin\\') { return $true }
    if ($p -match '^[a-z]:\\[^\\]+\.(exe|dll|scr|bat|cmd|ps1|vbs|js)$') { return $true }
    return $false
}

# Days between a date and now (or -1)
function Get-TUPAAgeDays($Date) {
    try { if ($Date) { return [math]::Round(((Get-Date) - [datetime]$Date).TotalDays, 0) } } catch {}
    return -1
}

# Expand / normalise a single path token (env vars, \??\, \SystemRoot\, bare names via System32 + PATH).
function Resolve-TUPAPath([string]$Raw) {
    if ([string]::IsNullOrEmpty($Raw)) { return '' }
    $p = [Environment]::ExpandEnvironmentVariables($Raw.Trim().Trim('"').Trim())
    $p = $p -replace '^\\\?\?\\', ''
    $p = $p -replace '^\\\\\?\\', ''
    if ($p -match '^(?i)\\systemroot\\') { $p = ([string]$env:windir).TrimEnd('\') + '\' + $p.Substring(12) }
    elseif ($p -match '^(?i)systemroot\\') { $p = ([string]$env:windir).TrimEnd('\') + '\' + $p.Substring(11) }
    elseif ($p -match '^(?i)system32\\') { $p = ([string]$env:windir).TrimEnd('\') + '\' + $p }
    if ($p -notmatch '\\') {
        $names = @($p)
        $hasExt = $false
        try { $hasExt = [IO.Path]::HasExtension($p) } catch {}
        if (-not $hasExt) { $names += ($p + '.exe'); $names += ($p + '.dll') }
        $wd = ([string]$env:windir).TrimEnd('\')
        $dirs = @(($wd + '\System32'), $wd, ($wd + '\System32\wbem'), ($wd + '\System32\WindowsPowerShell\v1.0'))
        $dirs += @(([string]$env:PATH) -split ';' | Where-Object { $_ })
        foreach ($n in $names) {
            foreach ($d in $dirs) {
                try { $f = ([Environment]::ExpandEnvironmentVariables($d)).TrimEnd('\') + '\' + $n; if (Test-TUPAFile $f) { return $f } } catch {}
            }
        }
        return $p
    }
    try {
        if (-not [IO.Path]::HasExtension($p) -and (Test-TUPAFile ($p + '.exe'))) { return ($p + '.exe') }
    } catch {}
    return $p
}

# Split a command line into executable + arguments (quoted paths, unquoted paths with spaces).
function Split-TUPACommand([string]$Cmd) {
    $c = [Environment]::ExpandEnvironmentVariables(([string]$Cmd).Trim())
    if ($c -match '^"([^"]*)"\s*(.*)$') { return @{ Exe = $Matches[1]; Args = [string]$Matches[2] } }
    if ($c -match '^(?i)(.+?\.(exe|com|bat|cmd|scr|pif|ps1|vbs|vbe|js|jse|wsf|hta|dll|cpl|msc|lnk|jar|sys|ocx))(\s+(.*))?$') { return @{ Exe = $Matches[1]; Args = [string]$Matches[4] } }
    if ($c -match '^(\S+)\s*(.*)$') { return @{ Exe = $Matches[1]; Args = [string]$Matches[2] } }
    return @{ Exe = $c; Args = '' }
}

$Global:TUPA_LolNames = '^(?i)(powershell|pwsh|powershell_ise|cmd|wscript|cscript|mshta|rundll32|regsvr32|certutil|bitsadmin|msiexec|forfiles|wmic|installutil|regasm|regsvcs|msbuild|cmstp|curl|bash|hh|odbcconf|pcalua|syncappvpublishingserver)\.exe$'
$Global:TUPA_Abuse = '(?i)(\s[-/]e(c|n|nc|nco|ncod|ncode|ncoded|ncodedc\w*)?\s+[a-z0-9+/=]{16,}|encodedcommand|frombase64string|\biex\b|invoke-expression|downloadstring|downloadfile|downloaddata|invoke-webrequest|\biwr\b|invoke-restmethod|\birm\s|net\.webclient|start-bitstransfer|https?://|ftp://|javascript:|vbscript:|-urlcache|/transfer\s|scrobj\.dll|\\\\\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\\)'
$Global:TUPA_SysNames = '^(?i)(svchost|lsass|csrss|smss|services|winlogon|wininit|explorer|spoolsv|taskhostw|taskhost|dllhost|conhost|rundll32|ctfmon|dwm|sihost|runtimebroker|searchindexer|searchhost|msmpeng|taskmgr|audiodg|fontdrvhost|lsm|wuauclt|userinit|regsvr32|powershell|cmd|mshta|wscript|cscript|system|registry|securityhealthservice|smartscreen|msedge|onedrive)\.exe$'
$Global:TUPA_TypoNames = '^(?i)(scvhost|svhost|svchosts|svch0st|svchost32|lsasss|lsas|csrrs|crss|expiorer|explore|explorar|iexplorer|winlogin|wininet|spoolsvc|taskhosts|dllhst|conhosts|rundl32|rundll|ctfmom|dwn|runtimebrokers|msmpengs|windowsupdate|winupdate|systemupdate)\.exe$'
$Global:TUPA_Protect = '(?i)(defender|msmpeng|mpcmdrun|securityhealth|norton|symantec|mcafee|avast|\bavg\b|bitdefender|kaspersky|eset|malwarebytes|sophos|trend ?micro|webroot|avira|panda|f-secure|crowdstrike|sentinel|antivirus|anti-virus|laptoptuneup)'

# Turn a command line into the file that really runs (host exe, or the DLL/script it loads).
function Resolve-TUPACommand([string]$Cmd) {
    $sp = Split-TUPACommand $Cmd
    $exe = Resolve-TUPAPath $sp.Exe
    $argText = [string]$sp.Args
    $leaf = ''
    try { $leaf = [IO.Path]::GetFileName($exe).ToLowerInvariant() } catch {}
    $payload = ''
    $lol = ($leaf -match $Global:TUPA_LolNames)
    if ($leaf -eq 'rundll32.exe') {
        $a = $argText.Trim()
        $d = ''
        if ($a -match '^"([^"]+)"') { $d = $Matches[1] }
        elseif ($a -match '^(?i)(.+?\.(dll|cpl|ocx|exe|tmp|dat|bin|log|txt|png|jpg))\s*(,|$)') { $d = $Matches[1] }
        elseif ($a -match '^([^,\s]+)') { $d = $Matches[1] }
        if ($d -and $d -notmatch '^(?i)(javascript|vbscript):') { $payload = Resolve-TUPAPath $d }
    } elseif ($leaf -eq 'regsvr32.exe') {
        foreach ($tok in ($argText -split '\s+')) { if ($tok -and $tok -notmatch '^[/-]') { $payload = Resolve-TUPAPath $tok; break } }
    } elseif ($lol -or $leaf -match '^(?i)(javaw?|node|python|pythonw|autoit3|wscript|cscript)\.exe$') {
        $ex = [Environment]::ExpandEnvironmentVariables($argText)
        if ($ex -match '(?i)([a-z]:\\[^"\r\n|<>]*?\.(ps1|psm1|vbs|vbe|js|jse|wsf|hta|bat|cmd|exe|dll|jar|py|au3))(?=["''\s,;]|$)') { $payload = $Matches[1] }
    }
    $img = $exe
    if ($payload) { $img = $payload }
    return @{ Image = $img; Host = $exe; Args = $argText; Lol = $lol; Payload = $payload; Leaf = $leaf }
}

# Signature + file facts, cached by path.
$Global:TUPA_SigCache = @{}
function Get-TUPAFileInfo([string]$Path) {
    $key = ([string]$Path).ToLowerInvariant()
    if ($Global:TUPA_SigCache.ContainsKey($key)) { return $Global:TUPA_SigCache[$key] }
    $r = @{ Exists = $false; Status = ''; Signer = ''; Company = ''; Version = ''; Created = $null; Modified = $null; IsMS = $false; Size = 0 }
    if (Test-TUPAFile $Path) {
        $r.Exists = $true
        try {
            $fi = New-Object IO.FileInfo($Path)
            $r.Created = $fi.CreationTime; $r.Modified = $fi.LastWriteTime; $r.Size = $fi.Length
            $vi = $fi.VersionInfo
            if ($vi) { $r.Company = ([string]$vi.CompanyName).Trim(); $r.Version = ([string]$vi.FileVersion).Trim() }
        } catch {}
        if ($r.Size -gt 250MB) { $r.Status = 'NotChecked(too large)' }
        else {
            try {
                $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
                $r.Status = [string]$sig.Status
                if ($sig.SignerCertificate) { $r.Signer = [string]$sig.SignerCertificate.Subject }
            } catch { $r.Status = 'Error' }
        }
        $cn = ''
        if ($r.Signer -match 'CN=("?)([^,"]+)') { $cn = $Matches[2] }
        if ($r.Status -eq 'Valid' -and $r.Signer -match '(?i)O=Microsoft Corporation' -and $cn -notmatch '(?i)Hardware Compatibility Publisher|Third Party') { $r.IsMS = $true }
        if ($cn) { $r.Signer = $cn }
    }
    $Global:TUPA_SigCache[$key] = $r
    return $r
}

# Registry key last-write time (forensic: when was this key last changed)
function Get-TUPAKeyTime([string]$PsPath) {
    try {
        if (-not ('TUPA.RegTime' -as [type])) {
            Add-Type -Namespace TUPA -Name RegTime -MemberDefinition '[DllImport("advapi32.dll", CharSet = CharSet.Unicode)] public static extern int RegQueryInfoKey(Microsoft.Win32.SafeHandles.SafeRegistryHandle hKey, System.Text.StringBuilder lpClass, IntPtr lpcbClass, IntPtr lpReserved, IntPtr lpcSubKeys, IntPtr lpcbMaxSubKeyLen, IntPtr lpcbMaxClassLen, IntPtr lpcValues, IntPtr lpcbMaxValueNameLen, IntPtr lpcbMaxValueLen, IntPtr lpcbSecurityDescriptor, out long lpftLastWriteTime);' -ErrorAction Stop
        }
        $k = Get-Item -LiteralPath $PsPath -ErrorAction Stop
        $ft = [long]0
        if ([TUPA.RegTime]::RegQueryInfoKey($k.Handle, $null, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$ft) -eq 0) {
            return [DateTime]::FromFileTime($ft)
        }
    } catch {}
    return $null
}

# Values of a registry key as @{Name;Value} (raw, not expanded)
function Get-TUPARegValues([string]$PsPath) {
    $out = @()
    try {
        $k = Get-Item -LiteralPath $PsPath -ErrorAction Stop
        foreach ($n in $k.GetValueNames()) {
            try { $out += @{ Name = [string]$n; Value = $k.GetValue($n, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) } } catch {}
        }
    } catch {}
    return $out
}

function Get-TUPARegValue([string]$PsPath, [string]$Name) {
    try { $k = Get-Item -LiteralPath $PsPath -ErrorAction Stop; return $k.GetValue($Name, $null) } catch { return $null }
}

# Create an inventory record. Extra = hashtable of category-specific fields (ExtraScore, ExtraReasons, RemoveKind, ...)
function New-TUPAEntry([string]$Category, [string]$Location, [string]$Name, [string]$Command, [string]$ImagePath, [hashtable]$Extra) {
    $rc = $null
    if (-not $ImagePath -and $Command) { $rc = Resolve-TUPACommand $Command; $ImagePath = $rc.Image }
    $fi = Get-TUPAFileInfo $ImagePath
    $e = @{
        Category = $Category; Location = $Location; Name = $Name; Command = [string]$Command; ImagePath = [string]$ImagePath
        Signed = $fi.Status; Signer = $fi.Signer; Company = $fi.Company; Created = $fi.Created; Modified = $fi.Modified
        Exists = $fi.Exists; IsMS = $fi.IsMS; UserWritable = (Test-TUPAUserWritable $ImagePath)
        Lol = $false; LolAbuse = $false; Host = ''; Score = 0; Reasons = @(); Suspicion = ''; KeyTime = $null; Enabled = $true
        ExtraScore = 0; ExtraReasons = @(); RemoveKind = 'ReportOnly'; RegPath = ''; ValueName = ''; TaskPath = ''; TaskName = ''
        ServiceName = ''; ServiceStart = ''; WmiObjects = @(); KnownLegit = $false; Hidden = $false; Hash = ''; Defender = ''; Action = ''
        Approved = ''; ApprovedName = ''; DefaultValue = ''
    }
    if ($rc) { $e.Lol = $rc.Lol; $e.Host = $rc.Host }
    elseif ($Command) { $rc2 = Resolve-TUPACommand $Command; $e.Lol = $rc2.Lol; $e.Host = $rc2.Host }
    if ($e.Lol -and $Command -match $Global:TUPA_Abuse) { $e.LolAbuse = $true }
    if ($Extra) { foreach ($k in $Extra.Keys) { $e[$k] = $Extra[$k] } }
    return $e
}

# Suspicion score with plain-English reasons
function Measure-TUPAEntry([hashtable]$E, [datetime]$Now) {
    $s = 0
    $r = New-Object System.Collections.Generic.List[string]
    $leafName = ''
    try { $leafName = [IO.Path]::GetFileName($E.ImagePath) } catch {}
    $winRoot = ''
    try { $winRoot = [IO.Path]::GetFullPath($env:windir).TrimEnd('\') } catch {}
    if ($E.Exists) {
        if ($E.Signed -ne 'Valid' -and $E.Signed -notlike 'NotChecked*') { $s += 3; $r.Add("no valid digital signature ($($E.Signed))") }
        if ($E.Created -and -not $E.IsMS) {
            $age = ($Now - [datetime]$E.Created).TotalDays
            if ($age -ge 39 -and $age -le 81) { $s += 2; $r.Add(("file created {0:N0} days ago - inside the window when the laptop got slow" -f $age)) }
            elseif ($age -ge 0 -and $age -le 120) { $s += 1; $r.Add(("file created only {0:N0} days ago" -f $age)) }
        }
        if ($E.Signed -eq 'Valid' -and $E.Company -and $E.Signer -and -not $E.IsMS) {
            $hit = $false
            foreach ($w in (($E.Company.ToLowerInvariant()) -split '[^a-z0-9]+')) {
                if ($w.Length -ge 4 -and $w -notmatch '^(corporation|corp|limited|gmbh|company|technologies|technology|software|group|holdings)$' -and $E.Signer.ToLowerInvariant().Contains($w)) { $hit = $true; break }
            }
            if (-not $hit -and $E.Company -notmatch '(?i)microsoft') { $s += 1; $r.Add("signed by '$($E.Signer)' but the file claims to be from '$($E.Company)'") }
        }
    } elseif ($E.ImagePath -and $E.ImagePath -match '\\') {
        $s += 1; $r.Add('the file it points to is missing (orphaned / leftover entry)')
    }
    if ($E.UserWritable) { $s += 2; $r.Add('runs from a folder any program can write to (' + (Get-TUPAShort $E.ImagePath 70) + ')') }
    $hostLeaf = ''
    try { $hostLeaf = [IO.Path]::GetFileName([string]$E.Host) } catch {}
    if ($E.LolAbuse) { $s += 4; $r.Add("uses a Windows built-in tool ($hostLeaf) with hidden/encoded/download commands - a classic malware trick") }
    if ($leafName -and $winRoot -and $E.ImagePath -match '\\' -and -not $E.ImagePath.StartsWith($winRoot + '\', [StringComparison]::OrdinalIgnoreCase)) {
        if ($leafName -match $Global:TUPA_SysNames -and $leafName -notmatch '^(?i)(msedge|onedrive|powershell)\.exe$') { $s += 5; $r.Add("named like the Windows file '$leafName' but sits outside the Windows folder") }
        elseif ($leafName -match $Global:TUPA_TypoNames) { $s += 5; $r.Add("name '$leafName' imitates a Windows system file") }
    }
    if ($E.Hidden) { $s += 1; $r.Add('scheduled task is marked hidden') }
    if ($E.ExtraScore) { $s += [int]$E.ExtraScore }
    foreach ($x in @($E.ExtraReasons)) { if ($x) { $r.Add([string]$x) } }
    $E.Score = $s
    $E.Reasons = @($r)
    $E.Suspicion = ("{0}: {1}" -f $s, (($r | Select-Object -Unique) -join '; '))
}

# Is a StartupApproved value marked disabled? (odd first byte = disabled)
function Get-TUPAApproved([string]$ApprovedKey, [string]$ValueName) {
    try {
        $v = Get-TUPARegValue $ApprovedKey $ValueName
        if ($v -is [byte[]] -and $v.Length -gt 0) { return (($v[0] -band 1) -eq 0) }
    } catch {}
    return $true
}

# PowerShell registry path -> reg.exe path (for Backup-RegKey)
function ConvertTo-TUPARegExe([string]$PsPath) {
    $x = $PsPath -replace '^.*Registry::', ''
    $x = $x -replace '^HKLM:\\?', 'HKLM\' -replace '^HKCU:\\?', 'HKCU\'
    return $x
}

# Move a file to the quarantine folder (never delete). Returns destination or ''.
function Move-TUPAQuarantine([string]$Path, [string]$QDir) {
    if (-not (Test-TUPAFile $Path)) { return '' }
    try {
        if (-not (Test-Path -LiteralPath $QDir)) { New-Item -ItemType Directory -Path $QDir -Force | Out-Null }
        try {
            Get-CimInstance Win32_Process -OperationTimeoutSec 20 -ErrorAction SilentlyContinue |
                Where-Object { $_.ExecutablePath -and $_.ExecutablePath -eq $Path } |
                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            Start-Sleep -Milliseconds 500
        } catch {}
        $hash = ''
        try { $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash } catch {}
        $dest = Join-Path $QDir ((Get-Date -Format 'yyyyMMdd-HHmmss') + '_' + [IO.Path]::GetFileName($Path) + '.quarantined')
        Move-Item -LiteralPath $Path -Destination $dest -Force -ErrorAction Stop
        try { [IO.File]::AppendAllText((Join-Path $QDir 'quarantine-index.txt'), (ConvertTo-TUPAAscii ("{0} | {1} | {2} | SHA256 {3} | by persistence audit`r`n" -f (Get-Date), $Path, $dest, $hash)), [Text.Encoding]::ASCII) } catch {}
        Add-Undo ("Quarantined file: '{0}' was moved to '{1}'. To restore (only if you are sure it is safe): Move-Item '{1}' '{0}'" -f $Path, $dest)
        return $dest
    } catch {
        Write-TU ("Could not quarantine {0}: {1}" -f $Path, $_.Exception.Message) 'DarkYellow'
        return ''
    }
}

# Disable/remove one persistence entry (after backing it up). Returns list of plain-English actions.
function Invoke-TUPARemediate([hashtable]$E, [string]$QDir) {
    $acts = @()
    $winRoot = ''
    try { $winRoot = [IO.Path]::GetFullPath($env:windir).TrimEnd('\') } catch {}
    $bk = $TU_Backup
    try { if (-not (Test-Path -LiteralPath $bk)) { New-Item -ItemType Directory -Path $bk -Force | Out-Null } } catch {}
    $safeName = ($E.Name -replace '[\\/:*?"<>| ]', '_')
    if ($safeName.Length -gt 60) { $safeName = $safeName.Substring(0, 60) }
    switch ($E.RemoveKind) {
        'RunApproved' {
            try {
                Backup-RegKey (ConvertTo-TUPARegExe $E.RegPath)
                if (-not (Test-Path -LiteralPath $E.Approved)) { New-Item -Path $E.Approved -Force | Out-Null }
                Set-ItemProperty -LiteralPath $E.Approved -Name $E.ApprovedName -Value ([byte[]](3,0,0,0,0,0,0,0,0,0,0,0)) -Type Binary -ErrorAction Stop
                $acts += "disabled auto-start '$($E.Name)' ($($E.Location))"
                Add-Undo ("Auto-start '{0}' was switched off. Re-enable it in Task Manager > Startup apps, or delete value '{1}' under {2}." -f $E.Name, $E.ApprovedName, $E.Approved)
            } catch { $acts += "could not disable '$($E.Name)': $($_.Exception.Message)" }
        }
        'RegValue' {
            try {
                Backup-RegKey (ConvertTo-TUPARegExe $E.RegPath)
                Remove-ItemProperty -LiteralPath $E.RegPath -Name $E.ValueName -Force -ErrorAction Stop
                $acts += "removed registry value '$($E.ValueName)' from $($E.RegPath)"
                Add-Undo ("Registry value '{0}' was removed from {1}. A .reg backup of the key is in {2} (double-click it to restore)." -f $E.ValueName, $E.RegPath, $bk)
            } catch { $acts += "could not remove '$($E.ValueName)': $($_.Exception.Message)" }
        }
        'RegReset' {
            try {
                Backup-RegKey (ConvertTo-TUPARegExe $E.RegPath)
                if ($E.DefaultValue) { Set-ItemProperty -LiteralPath $E.RegPath -Name $E.ValueName -Value $E.DefaultValue -ErrorAction Stop; $acts += "reset Winlogon '$($E.ValueName)' to the Windows default '$($E.DefaultValue)'" }
                else { Remove-ItemProperty -LiteralPath $E.RegPath -Name $E.ValueName -Force -ErrorAction Stop; $acts += "removed Winlogon override '$($E.ValueName)' from $($E.RegPath)" }
                Add-Undo ("Winlogon value '{0}' was reset/removed (was: {1}). A .reg backup is in {2}." -f $E.ValueName, $E.Command, $bk)
            } catch { $acts += "could not reset '$($E.ValueName)': $($_.Exception.Message)" }
        }
        'StartupFile' {
            $d = Move-TUPAQuarantine $E.RegPath $QDir
            if ($d) { $acts += "moved startup-folder item '$($E.RegPath)' to quarantine" }
        }
        'Task' {
            try {
                $xml = Join-Path $bk ((('Task_' + $E.TaskPath + $E.TaskName) -replace '[\\/:*?"<>| ]', '_') + '.xml')
                Export-ScheduledTask -TaskName $E.TaskName -TaskPath $E.TaskPath -ErrorAction Stop | Out-File -FilePath $xml -Encoding Unicode
                try { Stop-ScheduledTask -TaskName $E.TaskName -TaskPath $E.TaskPath -ErrorAction SilentlyContinue } catch {}
                Disable-ScheduledTask -TaskName $E.TaskName -TaskPath $E.TaskPath -ErrorAction Stop | Out-Null
                $acts += "disabled scheduled task '$($E.TaskPath)$($E.TaskName)' (definition saved to $xml)"
                Add-Undo ("Scheduled task '{0}{1}' was disabled. Re-enable: Enable-ScheduledTask -TaskPath '{0}' -TaskName '{1}'. Saved copy: {2}" -f $E.TaskPath, $E.TaskName, $xml)
            } catch { $acts += "could not disable task '$($E.TaskName)': $($_.Exception.Message)" }
        }
        'Service' {
            try {
                Backup-RegKey ('HKLM\SYSTEM\CurrentControlSet\Services\' + $E.ServiceName)
                Stop-Service -Name $E.ServiceName -Force -ErrorAction SilentlyContinue
                Set-Service -Name $E.ServiceName -StartupType Disabled -ErrorAction Stop
                $acts += "stopped and disabled service '$($E.ServiceName)' (was $($E.ServiceStart))"
                $mode = 'Manual'
                if ($E.ServiceStart -match '(?i)auto') { $mode = 'Automatic' }
                Add-Undo ("Service '{0}' was disabled. Restore: Set-Service '{0}' -StartupType {1} (registry backup in {2})." -f $E.ServiceName, $mode, $bk)
            } catch { $acts += "could not disable service '$($E.ServiceName)': $($_.Exception.Message)" }
        }
        'Wmi' {
            $dump = Join-Path $bk ('WMI_' + $safeName + '.txt')
            try {
                $txt = ''
                foreach ($o in @($E.WmiObjects)) { if ($o) { $txt += ($o | Format-List * | Out-String -Width 4096) + "`r`n" } }
                [IO.File]::WriteAllText($dump, (ConvertTo-TUPAAscii $txt), [Text.Encoding]::ASCII)
            } catch {}
            $n = 0
            foreach ($o in @($E.WmiObjects)) {
                if (-not $o) { continue }
                try { Remove-CimInstance -InputObject $o -ErrorAction Stop; $n++ } catch {}
            }
            $acts += ("removed WMI event subscription '{0}' ({1} object(s); full definition saved to {2})" -f $E.Name, $n, $dump)
            Add-Undo ("WMI event subscription '{0}' was removed. Its full definition is saved in {1} (re-create manually only if it belonged to software you trust)." -f $E.Name, $dump)
        }
        default { }
    }
    # Quarantine the file itself (never Microsoft-signed, never under C:\Windows, never security software)
    $img = [string]$E.ImagePath
    if ($img -and $E.Exists -and -not $E.IsMS -and -not ($winRoot -and $img.StartsWith($winRoot + '\', [StringComparison]::OrdinalIgnoreCase)) -and
        ("$img $($E.Company) $($E.Signer)" -notmatch $Global:TUPA_Protect) -and (Test-TUPAFile $img)) {
        $d2 = Move-TUPAQuarantine $img $QDir
        if ($d2) { $acts += "moved '$img' to quarantine ($d2)" }
    }
    return $acts
}

function Invoke-PersistenceAudit {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $short = [bool]($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0)
    $budgetSec = 210
    if ($short) { $budgetSec = 90 }
    $now = Get-Date
    $Global:TUPA_SigCache = @{}
    $entries = New-Object System.Collections.Generic.List[object]
    $notes = New-Object System.Collections.Generic.List[string]
    $quarantine = Join-Path $TU_Root 'Quarantine'
    $winDirFull = ''
    try { $winDirFull = [IO.Path]::GetFullPath($env:windir).TrimEnd('\') } catch { $winDirFull = 'C:\Windows' }
    $sys32 = Join-Path $winDirFull 'System32'
    Write-TU 'Persistence audit: checking every place Windows starts programs from automatically...' 'Cyan'

    # ---------------- user hives (every loaded HKU\<SID>) ----------------
    $hives = @()
    try {
        foreach ($h in @(Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue)) {
            $sid = $h.PSChildName
            if ($sid -notmatch '^S-1-5-(18|19|20|21-[\d-]+)$') { continue }
            $user = $sid
            try { $user = (New-Object Security.Principal.SecurityIdentifier($sid)).Translate([Security.Principal.NTAccount]).Value } catch {}
            $hives += @{ Sid = $sid; User = $user; Root = "Registry::HKEY_USERS\$sid" }
        }
    } catch {}

    # ---------------- 1a. Run-type keys ----------------
    try {
        $roots = @(
            @{ Root = 'HKLM:\SOFTWARE'; Label = 'HKLM'; Approved = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' },
            @{ Root = 'HKLM:\SOFTWARE\WOW6432Node'; Label = 'HKLM-WOW64'; Approved = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' })
        foreach ($hv in $hives) {
            $roots += @{ Root = ($hv.Root + '\Software'); Label = ("HKU\{0} ({1})" -f $hv.Sid, $hv.User); Approved = ($hv.Root + '\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run') }
            $roots += @{ Root = ($hv.Root + '\Software\WOW6432Node'); Label = ("HKU\{0}-WOW64 ({1})" -f $hv.Sid, $hv.User); Approved = ($hv.Root + '\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32') }
        }
        $subs = @('Run', 'RunOnce', 'RunOnceEx', 'RunServices', 'RunServicesOnce', 'Policies\Explorer\Run')
        foreach ($rt in $roots) {
            foreach ($sub in $subs) {
                $kp = $rt.Root + '\Microsoft\Windows\CurrentVersion\' + $sub
                if (-not (Test-Path -LiteralPath $kp)) { continue }
                $keyList = @($kp)
                if ($sub -eq 'RunOnceEx') { $keyList += @(Get-ChildItem -LiteralPath $kp -ErrorAction SilentlyContinue | ForEach-Object { $_.PSPath }) }
                foreach ($kk in $keyList) {
                    $kt = Get-TUPAKeyTime $kk
                    foreach ($v in (Get-TUPARegValues $kk)) {
                        if ($v.Name -eq '' -or $v.Name -match '^(?i)(flags|title|depend)$' -or -not ($v.Value -is [string]) -or -not $v.Value) { continue }
                        $kind = 'RegValue'
                        $ex = @{ RegPath = $kk; ValueName = $v.Name; KeyTime = $kt }
                        if ($sub -eq 'Run') {
                            $kind = 'RunApproved'; $ex.Approved = $rt.Approved; $ex.ApprovedName = $v.Name
                            $ex.Enabled = Get-TUPAApproved $rt.Approved $v.Name
                        }
                        $ex.RemoveKind = $kind
                        $entries.Add((New-TUPAEntry 'Run key' ($rt.Label + '\...\' + $sub) $v.Name ([string]$v.Value) '' $ex))
                    }
                }
            }
            # legacy Windows\Load / Windows\Run (user hives)
            $legacy = $rt.Root + '\Microsoft\Windows NT\CurrentVersion\Windows'
            foreach ($ln in 'Load', 'Run') {
                $lv = Get-TUPARegValue $legacy $ln
                if ($lv -is [string] -and $lv.Trim()) {
                    $entries.Add((New-TUPAEntry 'Legacy Load/Run' ($rt.Label + '\...\Windows NT\CurrentVersion\Windows') $ln $lv '' @{ RegPath = $legacy; ValueName = $ln; RemoveKind = 'RegValue'; ExtraScore = 2; ExtraReasons = @('uses the old Windows\Load/Run value, rarely used by real programs today') }))
                }
            }
        }
    } catch { $notes.Add("Run keys: $($_.Exception.Message)") }

    # ---------------- 1b. Startup folders ----------------
    try {
        $shell = $null
        try { $shell = New-Object -ComObject WScript.Shell } catch {}
        $folders = @(@{ Dir = (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp'); Label = 'All users'; Approved = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' })
        foreach ($up in @(Get-CimInstance Win32_UserProfile -OperationTimeoutSec 30 -ErrorAction SilentlyContinue | Where-Object { -not $_.Special -and $_.LocalPath })) {
            $folders += @{ Dir = (Join-Path $up.LocalPath 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup'); Label = $up.LocalPath; Approved = ("Registry::HKEY_USERS\{0}\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder" -f $up.SID) }
        }
        foreach ($f in $folders) {
            if (-not (Test-Path -LiteralPath $f.Dir)) { continue }
            foreach ($item in @(Get-ChildItem -LiteralPath $f.Dir -Force -File -ErrorAction SilentlyContinue)) {
                if ($item.Name -ieq 'desktop.ini') { continue }
                $cmd = $item.FullName
                if ($item.Extension -ieq '.lnk' -and $shell) {
                    try { $lnk = $shell.CreateShortcut($item.FullName); if ($lnk.TargetPath) { $cmd = ('"' + $lnk.TargetPath + '" ' + $lnk.Arguments).Trim() } } catch {}
                }
                $ex = @{ RegPath = $item.FullName; RemoveKind = 'StartupFile'; Enabled = (Get-TUPAApproved $f.Approved $item.Name) }
                if ($item.Extension -notmatch '^(?i)\.(lnk|url)$') { $ex.ExtraScore = 1; $ex.ExtraReasons = @("a raw $($item.Extension) file sits directly in the Startup folder") }
                $en = New-TUPAEntry 'Startup folder' ("Startup folder ({0})" -f $f.Label) $item.Name $cmd '' $ex
                if ($item.CreationTime) { $en.KeyTime = $item.CreationTime }
                $entries.Add($en)
            }
        }
    } catch { $notes.Add("Startup folders: $($_.Exception.Message)") }

    # ---------------- 1c. Winlogon / AppInit / IFEO / SilentProcessExit ----------------
    try {
        foreach ($wl in @(@{ P = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'; L = 'HKLM' }, @{ P = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows NT\CurrentVersion\Winlogon'; L = 'HKLM-WOW64' })) {
            $shellV = Get-TUPARegValue $wl.P 'Shell'
            if ($shellV -and ([string]$shellV).Trim() -notmatch '^(?i)explorer(\.exe)?,?$') {
                $entries.Add((New-TUPAEntry 'Winlogon' ($wl.L + '\...\Winlogon') 'Shell' ([string]$shellV) '' @{ RegPath = $wl.P; ValueName = 'Shell'; DefaultValue = 'explorer.exe'; RemoveKind = 'RegReset'; ExtraScore = 5; ExtraReasons = @("Winlogon Shell is not the Windows default 'explorer.exe' (something starts with every log-on)") }))
            }
            $uiV = Get-TUPARegValue $wl.P 'Userinit'
            if ($uiV) {
                $parts = @(([string]$uiV) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
                $bad = @($parts | Where-Object { $_ -notmatch '^(?i)([a-z]:\\windows\\system32\\|%systemroot%\\system32\\|%windir%\\system32\\)?userinit(\.exe)?$' })
                if ($bad.Count -gt 0) {
                    foreach ($b in $bad) {
                        $entries.Add((New-TUPAEntry 'Winlogon' ($wl.L + '\...\Winlogon') 'Userinit' $b '' @{ RegPath = $wl.P; ValueName = 'Userinit'; DefaultValue = ($sys32 + '\userinit.exe,'); RemoveKind = 'RegReset'; ExtraScore = 5; ExtraReasons = @("extra program added to Winlogon Userinit (default is only $sys32\userinit.exe)") }))
                    }
                }
            }
            foreach ($vn in 'Taskman', 'AppSetup', 'GinaDLL', 'VmApplet') {
                $vv = Get-TUPARegValue $wl.P $vn
                if ($vv -is [string] -and $vv.Trim() -and -not ($vn -eq 'VmApplet' -and $vv -match '(?i)SystemPropertiesPerformance')) {
                    $entries.Add((New-TUPAEntry 'Winlogon' ($wl.L + '\...\Winlogon') $vn $vv '' @{ RegPath = $wl.P; ValueName = $vn; RemoveKind = 'RegReset'; ExtraScore = 3; ExtraReasons = @("unusual Winlogon value '$vn' is set") }))
                }
            }
            $notify = $wl.P + '\Notify'
            if (Test-Path -LiteralPath $notify) {
                foreach ($nk in @(Get-ChildItem -LiteralPath $notify -ErrorAction SilentlyContinue)) {
                    $dll = Get-TUPARegValue $nk.PSPath 'DLLName'
                    $entries.Add((New-TUPAEntry 'Winlogon' ($wl.L + '\...\Winlogon\Notify') $nk.PSChildName ([string]$dll) (Resolve-TUPAPath ([string]$dll)) @{ ExtraScore = 3; ExtraReasons = @('Winlogon Notify package (obsolete since Windows Vista - should not exist on Windows 11)') }))
                }
            }
        }
        foreach ($hv in $hives) {
            $up = $hv.Root + '\Software\Microsoft\Windows NT\CurrentVersion\Winlogon'
            $us = Get-TUPARegValue $up 'Shell'
            if ($us -is [string] -and $us.Trim()) {
                $entries.Add((New-TUPAEntry 'Winlogon' ("HKU\{0} ({1})\...\Winlogon" -f $hv.Sid, $hv.User) 'Shell' $us '' @{ RegPath = $up; ValueName = 'Shell'; RemoveKind = 'RegReset'; ExtraScore = 5; ExtraReasons = @('per-user Winlogon Shell override (replaces the desktop for this user)') }))
            }
        }
    } catch { $notes.Add("Winlogon: $($_.Exception.Message)") }

    try {
        foreach ($ai in @(@{ P = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Windows'; L = 'HKLM' }, @{ P = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows NT\CurrentVersion\Windows'; L = 'HKLM-WOW64' })) {
            $dlls = Get-TUPARegValue $ai.P 'AppInit_DLLs'
            $load = Get-TUPARegValue $ai.P 'LoadAppInit_DLLs'
            if ($dlls -is [string] -and $dlls.Trim()) {
                foreach ($d in @($dlls -split '[,\s]+' | Where-Object { $_ })) {
                    $ex = @{ ExtraScore = 2; ExtraReasons = @('AppInit_DLLs: this DLL is loaded into almost every program') }
                    if ([string]$load -eq '1') { $ex.ExtraScore = 4; $ex.ExtraReasons = @('AppInit_DLLs is ACTIVE (LoadAppInit_DLLs=1): this DLL is injected into almost every program') }
                    $entries.Add((New-TUPAEntry 'AppInit_DLLs' ($ai.L + '\...\Windows NT\CurrentVersion\Windows') $d $d (Resolve-TUPAPath $d) $ex))
                }
            }
        }
    } catch { $notes.Add("AppInit: $($_.Exception.Message)") }

    $knownDbg = '(?i)(vsjitdebugger|windbg|windbgx|ntsd|cdb\.exe|procexp|process ?explorer|devenv|msvsmon|dbgx\.shell|systemexplorer|taskmgr|processhacker|systeminformer)'
    try {
        foreach ($ifeoRoot in 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows NT\CurrentVersion\Image File Execution Options') {
            foreach ($ik in @(Get-ChildItem -LiteralPath $ifeoRoot -ErrorAction SilentlyContinue)) {
                $dbg = Get-TUPARegValue $ik.PSPath 'Debugger'
                if ($dbg -is [string] -and $dbg.Trim()) {
                    $legit = ($dbg -match $knownDbg)
                    $ex = @{ RegPath = $ik.PSPath; ValueName = 'Debugger'; RemoveKind = 'RegValue'; KnownLegit = $legit }
                    if (-not $legit) { $ex.ExtraScore = 5; $ex.ExtraReasons = @("IFEO 'Debugger' hijack: whenever '$($ik.PSChildName)' starts, this program runs instead") }
                    else { $ex.ExtraReasons = @('IFEO debugger set to a known developer/Sysinternals tool') }
                    $entries.Add((New-TUPAEntry 'IFEO Debugger' ('IFEO\' + $ik.PSChildName) $ik.PSChildName $dbg '' $ex))
                }
            }
        }
        $spe = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SilentProcessExit'
        foreach ($sk in @(Get-ChildItem -LiteralPath $spe -ErrorAction SilentlyContinue)) {
            $mon = Get-TUPARegValue $sk.PSPath 'MonitorProcess'
            if ($mon -is [string] -and $mon.Trim()) {
                $legit = ($mon -match '(?i)werfault')
                $ex = @{ RegPath = $sk.PSPath; ValueName = 'MonitorProcess'; RemoveKind = 'RegValue'; KnownLegit = $legit }
                if (-not $legit) { $ex.ExtraScore = 5; $ex.ExtraReasons = @("SilentProcessExit monitor: this program is launched every time '$($sk.PSChildName)' exits (stealthy persistence)") }
                $entries.Add((New-TUPAEntry 'SilentProcessExit' ('SilentProcessExit\' + $sk.PSChildName) $sk.PSChildName $mon '' $ex))
            }
        }
    } catch { $notes.Add("IFEO: $($_.Exception.Message)") }

    # ---------------- 1d. LSA / print monitors / netsh / BootExecute / Active Setup ----------------
    try {
        $lsa = 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa'
        $lsaDefault = '^(?i)(msv1_0|kerberos|schannel|wdigest|tspkg|pku2u|cloudap|negoexts|livessp|scecli|rassfm|""|)$'
        foreach ($pair in @(@{ K = $lsa; V = 'Authentication Packages' }, @{ K = $lsa; V = 'Security Packages' }, @{ K = $lsa; V = 'Notification Packages' }, @{ K = ($lsa + '\OSConfig'); V = 'Security Packages' })) {
            $vals = Get-TUPARegValue $pair.K $pair.V
            foreach ($pk in @($vals)) {
                $pkName = ([string]$pk).Trim()
                if ($pkName -match $lsaDefault) { continue }
                $dllPath = Resolve-TUPAPath $pkName
                if ($dllPath -notmatch '\\') { $dllPath = Join-Path $sys32 ($pkName + '.dll') }
                $entries.Add((New-TUPAEntry 'LSA package' ('Lsa\' + $pair.V) $pkName $pkName $dllPath @{ ExtraScore = 3; ExtraReasons = @("non-default LSA '$($pair.V)' entry (loaded into the password process lsass.exe - used by password stealers)") }))
            }
        }
        foreach ($pm in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Print\Monitors' -ErrorAction SilentlyContinue)) {
            $drv = Get-TUPARegValue $pm.PSPath 'Driver'
            if (-not ($drv -is [string]) -or -not $drv) { continue }
            $p = Resolve-TUPAPath $drv
            if ($p -notmatch '\\') { $p = Join-Path $sys32 $drv }
            $fiPm = Get-TUPAFileInfo $p
            if ($fiPm.IsMS) { continue }
            $entries.Add((New-TUPAEntry 'Print monitor' ('Print\Monitors\' + $pm.PSChildName) $pm.PSChildName $drv $p @{ ExtraScore = 1; ExtraReasons = @('non-Microsoft print monitor DLL (loaded into the SYSTEM print spooler)') }))
        }
        foreach ($nv in (Get-TUPARegValues 'HKLM:\SOFTWARE\Microsoft\NetSh')) {
            if (-not ($nv.Value -is [string]) -or -not $nv.Value) { continue }
            $p = Resolve-TUPAPath $nv.Value
            if ($p -notmatch '\\') { $p = Join-Path $sys32 $nv.Value }
            $fiNs = Get-TUPAFileInfo $p
            if ($fiNs.IsMS) { continue }
            $entries.Add((New-TUPAEntry 'Netsh helper' 'HKLM\SOFTWARE\Microsoft\NetSh' $nv.Name $nv.Value $p @{ ExtraScore = 1; ExtraReasons = @('non-Microsoft netsh helper DLL') }))
        }
        $sm = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager'
        foreach ($bv in 'BootExecute', 'SetupExecute', 'Execute') {
            foreach ($line in @(Get-TUPARegValue $sm $bv)) {
                $t = ([string]$line).Trim()
                if (-not $t -or $t -match '^(?i)autocheck\s+autochk\s+(/q\s+/v\s+)?\*$') { continue }
                $first = ($t -split '\s+')[0]
                if ($first -ieq 'autocheck') { $first = ($t -split '\s+')[1] }
                $p = Join-Path $sys32 ($first + '.exe')
                $entries.Add((New-TUPAEntry 'BootExecute' ('Session Manager\' + $bv) $first $t $p @{ ExtraScore = 3; ExtraReasons = @("non-default boot-time program in Session Manager\$bv (runs before Windows fully starts)") }))
            }
        }
        foreach ($asr in 'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Active Setup\Installed Components') {
            foreach ($ak in @(Get-ChildItem -LiteralPath $asr -ErrorAction SilentlyContinue)) {
                $stub = Get-TUPARegValue $ak.PSPath 'StubPath'
                $inst = Get-TUPARegValue $ak.PSPath 'IsInstalled'
                if (-not ($stub -is [string]) -or -not $stub.Trim()) { continue }
                if ($null -ne $inst -and [string]$inst -eq '0') { continue }
                $nm = [string](Get-TUPARegValue $ak.PSPath '')
                if (-not $nm) { $nm = $ak.PSChildName }
                $entries.Add((New-TUPAEntry 'Active Setup' ('Active Setup\' + $ak.PSChildName) $nm $stub '' @{}))
            }
        }
    } catch { $notes.Add("LSA/BootExecute: $($_.Exception.Message)") }

    # ---------------- 1e. Services ----------------
    $svcChecked = 0
    try {
        foreach ($svc in @(Get-CimInstance Win32_Service -OperationTimeoutSec 60 -ErrorAction SilentlyContinue)) {
            $svcChecked++
            $pn = [string]$svc.PathName
            if (-not $pn) { continue }
            $rc = Resolve-TUPACommand $pn
            $img = $rc.Image
            $extraR = @()
            $extraS = 0
            $isSvchost = ($rc.Leaf -eq 'svchost.exe')
            if ($isSvchost) {
                $dll = Get-TUPARegValue ("HKLM:\SYSTEM\CurrentControlSet\Services\{0}\Parameters" -f $svc.Name) 'ServiceDll'
                if (-not $dll) { $dll = Get-TUPARegValue ("HKLM:\SYSTEM\CurrentControlSet\Services\{0}" -f $svc.Name) 'ServiceDll' }
                if ($dll) {
                    $img = Resolve-TUPAPath ([string]$dll)
                    if ($img -and -not $img.StartsWith($sys32 + '\', [StringComparison]::OrdinalIgnoreCase) -and -not $img.StartsWith((Join-Path $winDirFull 'SysWOW64') + '\', [StringComparison]::OrdinalIgnoreCase)) {
                        $extraS += 3; $extraR += 'svchost-hosted service DLL outside System32 (a known way to hide inside a Windows process)'
                    }
                }
            }
            $fiSv = Get-TUPAFileInfo $img
            $uw = Test-TUPAUserWritable $img
            if ($fiSv.IsMS -and -not $uw -and $extraS -eq 0 -and -not ($rc.Lol -and $pn -match $Global:TUPA_Abuse)) { continue }
            if (-not $fiSv.Exists -and $svc.StartMode -eq 'Disabled') { continue }
            if ($svc.StartMode -eq 'Disabled') { $extraR += 'service is disabled' }
            $ex = @{ RemoveKind = 'Service'; ServiceName = [string]$svc.Name; ServiceStart = [string]$svc.StartMode; ExtraScore = $extraS; ExtraReasons = $extraR; Enabled = ($svc.StartMode -ne 'Disabled') }
            $en = New-TUPAEntry 'Service' ("Service ({0}, {1})" -f $svc.StartMode, $svc.State) ("{0} ({1})" -f $svc.Name, $svc.DisplayName) $pn $img $ex
            $en.KeyTime = Get-TUPAKeyTime ("HKLM:\SYSTEM\CurrentControlSet\Services\" + $svc.Name)
            $entries.Add($en)
            if ($sw.Elapsed.TotalSeconds -gt $budgetSec) { $notes.Add('Services: time budget reached, list incomplete'); break }
        }
    } catch { $notes.Add("Services: $($_.Exception.Message)") }

    # ---------------- 1f. Scheduled tasks ----------------
    $taskChecked = 0
    try {
        $taskDir = Join-Path $sys32 'Tasks'
        foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
            $taskChecked++
            $hidden = $false
            try { $hidden = [bool]$t.Settings.Hidden } catch {}
            $tFile = $null
            try { $tf = Join-Path $taskDir (($t.TaskPath.TrimStart('\')) + $t.TaskName); if (Test-TUPAFile $tf) { $tFile = (New-Object IO.FileInfo($tf)).CreationTime } } catch {}
            $isMsPath = ($t.TaskPath -like '\Microsoft\*')
            foreach ($a in @($t.Actions)) {
                $exe = ''; $arg = ''
                try { $exe = [string]$a.Execute; $arg = [string]$a.Arguments } catch {}
                $img = ''
                if (-not $exe) {
                    $cls = ''
                    try { $cls = [string]$a.ClassId } catch {}
                    if (-not $cls) { continue }
                    if ($isMsPath) { continue }
                    $srv = Get-TUPARegValue ("Registry::HKEY_CLASSES_ROOT\CLSID\{0}\InprocServer32" -f $cls) ''
                    $exe = "COM handler $cls"
                    $img = Resolve-TUPAPath ([string]$srv)
                    if (-not $img) { continue }
                }
                $cmd = $exe
                if ($exe -notmatch '^"' -and $exe -match '\s' -and $exe -notmatch '^COM handler') { $cmd = '"' + $exe + '"' }
                if ($arg) { $cmd = $cmd + ' ' + $arg }
                $ex = @{ RemoveKind = 'Task'; TaskPath = [string]$t.TaskPath; TaskName = [string]$t.TaskName; Hidden = $hidden; Enabled = ($t.State -ne 'Disabled'); KeyTime = $tFile }
                $ex.ExtraReasons = @()
                if ($t.State -eq 'Disabled') { $ex.ExtraReasons += 'task is disabled' }
                if ($tFile -and -not $isMsPath) {
                    $ta = Get-TUPAAgeDays $tFile
                    if ($ta -ge 39 -and $ta -le 81) { $ex.ExtraScore = 1; $ex.ExtraReasons += ("task was registered {0} days ago (inside the slowdown window)" -f $ta) }
                }
                $en = New-TUPAEntry 'Scheduled task' ('Task ' + $t.TaskPath) $t.TaskName $cmd $img $ex
                if ($isMsPath -and $en.IsMS -and -not $en.LolAbuse) { $en.Hidden = $false }
                $entries.Add($en)
            }
            if ($sw.Elapsed.TotalSeconds -gt $budgetSec) { $notes.Add('Scheduled tasks: time budget reached, list incomplete'); break }
        }
    } catch { $notes.Add("Scheduled tasks: $($_.Exception.Message)") }

    # ---------------- 1g. WMI event subscriptions ----------------
    $wmiChecked = 0
    try {
        $filters = @(Get-CimInstance -Namespace 'root\subscription' -ClassName __EventFilter -OperationTimeoutSec 30 -ErrorAction SilentlyContinue)
        $consumers = @(Get-CimInstance -Namespace 'root\subscription' -ClassName __EventConsumer -OperationTimeoutSec 30 -ErrorAction SilentlyContinue)
        $bindings = @(Get-CimInstance -Namespace 'root\subscription' -ClassName __FilterToConsumerBinding -OperationTimeoutSec 30 -ErrorAction SilentlyContinue)
        $wmiChecked = $filters.Count + $consumers.Count + $bindings.Count
        foreach ($c in $consumers) {
            $cname = [string]$c.Name
            $ctype = [string]$c.CimClass.CimClassName
            if ($cname -match '^(?i)(BVTConsumer|SCM Event Log Consumer)$') { continue }
            $cmd = ''
            if ($ctype -eq 'CommandLineEventConsumer') { $cmd = [string]$c.CommandLineTemplate; if (-not $cmd) { $cmd = [string]$c.ExecutablePath } }
            elseif ($ctype -eq 'ActiveScriptEventConsumer') { $cmd = 'script (' + [string]$c.ScriptingEngine + '): ' + ([string]$c.ScriptText + ' ' + [string]$c.ScriptFileName).Trim() }
            else { $cmd = $ctype }
            $myB = @($bindings | Where-Object { ([string]$_.Consumer) -match [regex]::Escape($cname) })
            $myF = @()
            foreach ($b in $myB) {
                foreach ($fl in $filters) { if (([string]$b.Filter) -match ('"' + [regex]::Escape([string]$fl.Name) + '"')) { $myF += $fl } }
            }
            $fq = (@($myF | ForEach-Object { [string]$_.Query }) -join ' | ')
            $legit = ($ctype -eq 'NTEventLogEventConsumer') -or (($cname -match '(?i)(dell|hewlett|\bhp\b|lenovo|intel|sccm|ccm|symantec|norton|mcafee|kaspersky|eset|bitdefender|sophos|trend)') -and $cmd -notmatch $Global:TUPA_Abuse -and -not (Test-TUPAUserWritable $cmd))
            $ex = @{ RemoveKind = 'Wmi'; WmiObjects = @($myB + @($c) + $myF); KnownLegit = $legit; ExtraScore = 5; ExtraReasons = @("WMI event subscription ($ctype) - fileless persistence almost only used by malware; trigger: " + (Get-TUPAShort $fq 120)) }
            if ($ctype -match 'CommandLine|ActiveScript') { $ex.ExtraScore = 8 }
            if ($cmd -match $Global:TUPA_Abuse) { $ex.ExtraScore += 2; $ex.ExtraReasons += 'the WMI command downloads or decodes code' }
            $img = ''
            if ($ctype -eq 'ActiveScriptEventConsumer') { $img = Resolve-TUPAPath ([string]$c.ScriptFileName) }
            $entries.Add((New-TUPAEntry 'WMI subscription' ('root\subscription ' + $ctype) $cname $cmd $img $ex))
        }
    } catch { $notes.Add("WMI: $($_.Exception.Message)") }

    # ---------------- score all entries ----------------
    foreach ($e in $entries) { try { Measure-TUPAEntry $e $now } catch {} }
    Write-TU ("Persistence audit: {0} auto-start entries inventoried ({1} services, {2} tasks, {3} WMI objects checked) in {4:N0} s." -f $entries.Count, $svcChecked, $taskChecked, $wmiChecked, $sw.Elapsed.TotalSeconds) 'Gray'

    # ---------------- 2. Drivers ----------------
    $drvRows = New-Object System.Collections.Generic.List[object]
    $drvFlags = New-Object System.Collections.Generic.List[object]
    $drvChecked = 0
    $bootFlags = @()
    try {
        $vulnDrv = '^(?i)(winring0(x64)?|rtcore(64)?|gdrv|asio(64)?|asmmap(64)?|atszio(64)?|mhyprot\d?|dbutil_2_3|cpuz1\d\d(_x64)?|iqvw64e|msio(32|64)|glckio2|nvflash|bs_def(64)?|elbycdio|amifldrv64|phymemx64|kprocesshacker|piddrv(64)?|speedfan|directio(64)?|ene(io)?(64)?|lha|semav6msr64|ntiolib(_x64)?|aswarpot|zemana(antimalware)?|truesight|procexp\d+)\.sys$'
        $badCat = '(?i)(?<vpn>tap0901|tapwindows|tapprotonvpn|wintun|openvpn|nordlynx|expressvpn|cyberghost|hotspotshield|windscribe|surfshark|purevpn|psiphon|vpn)|(?<filter>netfilter2?|nfdrv|ndisrd|wfpdrv|npcap|npf|winpcap|adguard|netlimiter|nlndis|glasswire|killer.*(filter|bwc)|smartbyte|nahimic.*net|cfosspeed|speedify)|(?<oem>rgb|\baura|asusgio|glckio|msio|ledkeeper|icue|corsair|nzxt|hwinfo|aida64|\bfan ?control|fancontrol|overclock|afterburner|rtss|gamebooster|game ?boost|razer ?cortex|iobit|advancedsystemcare|driverbooster|wallpaper)|(?<ac>easyanticheat|\beac(_|\b)|beservice|battleye|bedaisy|vgk|vanguard|faceit|esea|xigncode|xhunter|npggsvc|gameguard|nprotect|mhyprot|eaanticheat|ace-base|ace-game|atvi|ricochet|pnkbstr|punkbuster)'
        foreach ($d in @(Get-CimInstance Win32_SystemDriver -OperationTimeoutSec 60 -ErrorAction SilentlyContinue | Where-Object { $_.State -eq 'Running' })) {
            $drvChecked++
            $p = Resolve-TUPAPath ([string]$d.PathName)
            if (-not $p) { continue }
            $fiD = Get-TUPAFileInfo $p
            $isMsDrv = ($fiD.Company -match '(?i)^microsoft') -and ($fiD.IsMS -or $fiD.Status -eq 'Valid')
            if ($isMsDrv) { continue }
            $flags = @()
            $age = Get-TUPAAgeDays $fiD.Created
            $leaf = ''
            try { $leaf = [IO.Path]::GetFileName($p) } catch {}
            if ($fiD.Exists -and $fiD.Status -ne 'Valid') { $flags += "NOT validly signed ($($fiD.Status))" }
            if ($fiD.Signer -match '(?i)test|wdk|whql test') { $flags += "test-signed ($($fiD.Signer))" }
            if ($age -ge 45 -and $age -le 100) { $flags += "installed $age days ago (inside the slowdown window)" }
            if ($leaf -match $vulnDrv) { $flags += 'known VULNERABLE driver (abused by malware/cheats/miners to get kernel access; often left behind by RGB/fan/tuning tools)' }
            $cat = ''
            $hay = "$($d.Name) $($d.DisplayName) $leaf $($fiD.Company)"
            if ($hay -match $badCat) {
                if ($Matches['vpn']) { $cat = 'VPN/tunnel driver' }
                elseif ($Matches['filter']) { $cat = 'network filter driver (can slow all browsing)' }
                elseif ($Matches['oem']) { $cat = 'OEM fan/RGB/tuning/booster driver' }
                elseif ($Matches['ac']) { $cat = 'anti-cheat driver (often left behind by uninstalled games)' }
            }
            if ($cat) { $flags += $cat }
            $row = [pscustomobject]@{
                Name = [string]$d.Name; DisplayName = [string]$d.DisplayName; Path = $p; Signed = $fiD.Status; Signer = $fiD.Signer; Company = $fiD.Company
                FileVersion = $fiD.Version; FileDate = $fiD.Modified; Installed = $fiD.Created; AgeDays = $age; StartMode = [string]$d.StartMode; Flags = ($flags -join '; ')
            }
            $drvRows.Add($row)
            if ($flags.Count -gt 0) { $drvFlags.Add($row) }
        }
    } catch { $notes.Add("Drivers: $($_.Exception.Message)") }
    try {
        $bcdOut = Invoke-WithTimeout -Script { & "$env:windir\System32\bcdedit.exe" /enum '{current}' 2>&1 | Out-String } -TimeoutMin 1
        $bcd = [string]$bcdOut
        if ($bcd -match '(?im)^\s*testsigning\s+(yes|on|true)') { $bootFlags += 'TESTSIGNING is ON: Windows accepts unsigned/test-signed kernel drivers (rootkits and cheat/miner drivers use this)' }
        if ($bcd -match '(?im)^\s*nointegritychecks\s+(yes|on|true)') { $bootFlags += 'NOINTEGRITYCHECKS is ON: Windows does not verify driver signatures at boot' }
        if ($bcd -match '(?im)^\s*debug\s+(yes|on|true)') { $bootFlags += 'kernel DEBUG mode is ON (unusual on a home laptop)' }
        if (-not $bcd.Trim()) { $notes.Add('bcdedit returned nothing (could not check boot flags)') }
    } catch { $notes.Add("bcdedit: $($_.Exception.Message)") }

    # ---------------- 3. Network ----------------
    $netRows = New-Object System.Collections.Generic.List[object]
    $netFlags = New-Object System.Collections.Generic.List[string]
    $minePaths = @{}
    $dnsHits = @()
    $netChecked = 0
    $mineProven = $false
    try {
        $procs = @{}
        foreach ($pr in @(Get-CimInstance Win32_Process -OperationTimeoutSec 30 -ErrorAction SilentlyContinue)) { $procs[[int]$pr.ProcessId] = $pr }
        $minePorts = @(3333, 4444, 5555, 6666, 7777, 8888, 9999, 14433, 14444, 45560, 45700)
        $mineWords = '(?i)(pool|xmr|nicehash|monero|hashvault|2miners|f2pool|ethermine|nanopool|minergate|supportxmr|moneroocean|c3pool|unmineable|herominers|mining|\bminers?\b|\bmine\.)'
        $mineExclude = '(?i)(ntp\.org|ntp\.|minecraft|mojang|minehut|hypixel|windows\.com|microsoft|akamai|cloudfront|amazonaws|googleusercontent|1e100\.net)'
        $privIp = '^(10\.|127\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|169\.254\.|0\.0\.0\.0$|::$|::1$|(?i)fe80:|(?i)f[cd][0-9a-f]{2}:)'
        $tcp = @(Get-NetTCPConnection -State Established, Listen -ErrorAction SilentlyContinue)
        $udp = @(Get-NetUDPEndpoint -ErrorAction SilentlyContinue)
        $remotes = @($tcp | Where-Object { $_.State -eq 'Established' -and $_.RemoteAddress -and $_.RemoteAddress -notmatch $privIp } | ForEach-Object { [string]$_.RemoteAddress } | Select-Object -Unique)
        $maxPtr = 60
        if ($short) { $maxPtr = 15 }
        $ptr = @{}
        if ($sw.Elapsed.TotalSeconds -lt $budgetSec) {
            $pending = @{}
            foreach ($ip in @($remotes | Select-Object -First $maxPtr)) { try { $pending[$ip] = [System.Net.Dns]::GetHostEntryAsync($ip) } catch {} }
            if ($pending.Count -gt 0) {
                try { [void][Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($pending.Values), 4000) } catch {}
                foreach ($ip in $pending.Keys) {
                    try { $tk = $pending[$ip]; if ($tk.Status -eq 'RanToCompletion' -and $tk.Result) { $ptr[$ip] = [string]$tk.Result.HostName } } catch {}
                }
            }
        }
        $rows = @()
        foreach ($c in $tcp) { $rows += @{ Proto = 'TCP'; LA = [string]$c.LocalAddress; LP = [int]$c.LocalPort; RA = [string]$c.RemoteAddress; RP = [int]$c.RemotePort; St = [string]$c.State; Pid = [int]$c.OwningProcess } }
        foreach ($u in $udp) { $rows += @{ Proto = 'UDP'; LA = [string]$u.LocalAddress; LP = [int]$u.LocalPort; RA = ''; RP = 0; St = 'Listen'; Pid = [int]$u.OwningProcess } }
        foreach ($r in $rows) {
            $netChecked++
            $pobj = $procs[$r.Pid]
            $pPath = ''; $pName = ''
            if ($pobj) { $pPath = [string]$pobj.ExecutablePath; $pName = [string]$pobj.Name }
            if ($r.Pid -eq 4) { $pName = 'System' }
            $fiN = Get-TUPAFileInfo $pPath
            $host2 = ''
            if ($r.RA -and $ptr.ContainsKey($r.RA)) { $host2 = $ptr[$r.RA] }
            $fl = @()
            $outbound = ($r.St -eq 'Established' -and $r.RA -and $r.RA -notmatch $privIp)
            if ($outbound -and ($minePorts -contains $r.RP)) { $fl += "remote port $($r.RP) is a typical crypto-mining pool port" }
            if ($outbound -and $host2 -and $host2 -match $mineWords -and $host2 -notmatch $mineExclude) { $fl += "remote host '$host2' looks like a mining pool" }
            if ($outbound -and $pPath -and $fiN.Exists -and $fiN.Status -ne 'Valid') { $fl += "unsigned program ($($fiN.Status)) talking to the internet" }
            if ($r.St -eq 'Listen' -and $pPath -and (Test-TUPAUserWritable $pPath) -and $r.LA -notmatch '^(127\.|::1)') { $fl += 'program from a user-writable folder is listening for incoming connections' }
            if ($pPath -and (Test-TUPAUserWritable $pPath) -and $pName -match $Global:TUPA_SysNames) { $fl += 'process name imitates a Windows file' }
            $netRows.Add([pscustomobject]@{
                Proto = $r.Proto; LocalAddress = $r.LA; LocalPort = $r.LP; RemoteAddress = $r.RA; RemotePort = $r.RP; RemoteHost = $host2; State = $r.St
                PID = $r.Pid; Process = $pName; Path = $pPath; Signed = $fiN.Status; Signer = $fiN.Signer; Flags = ($fl -join '; ')
            })
            if ($fl.Count -gt 0) {
                $netFlags.Add(("{0} (PID {1}, {2}) {3} {4}:{5} {6} -> {7}" -f $pName, $r.Pid, (Get-TUPAShort $pPath 70), $r.Proto, $r.RA, $r.RP, $host2, ($fl -join '; ')))
                $strong = (@($fl | Where-Object { $_ -match 'mining pool|imitates' }).Count -gt 0) -and ($fiN.Status -ne 'Valid' -or (Test-TUPAUserWritable $pPath) -or ($fl -join ' ') -match 'looks like a mining pool')
                if ($strong) { $mineProven = $true }
                if ($pPath -and ($fl -join ' ') -match 'mining|imitates|listening') { $minePaths[$pPath.ToLowerInvariant()] = ($fl -join '; ') }
            }
        }
        try {
            $dnsWords = '(?i)(xmr|monero|nicehash|hashvault|2miners|f2pool|ethermine|nanopool|minergate|supportxmr|moneroocean|c3pool|unmineable|herominers|coinhive|crypto-?loot|webminepool|minexmr|miningpool|\bpool\.[a-z0-9-]+\.(com|org|net|io)|popads|propellerads|adsterra|onclickads|clickadu|hilltopads|monetag|galaksion|pushwelcome|push-?notif|notifpush)'
            foreach ($dc in @(Get-DnsClientCache -ErrorAction SilentlyContinue)) {
                $nm = [string]$dc.Entry
                if ($nm -match $dnsWords -and $nm -notmatch '(?i)ntp\.org|minecraft') { $dnsHits += $nm }
            }
            $dnsHits = @($dnsHits | Select-Object -Unique)
        } catch {}
    } catch { $notes.Add("Network: $($_.Exception.Message)") }
    $dnsMining = @($dnsHits | Where-Object { $_ -match '(?i)(xmr|monero|nicehash|hashvault|2miners|f2pool|ethermine|nanopool|minergate|supportxmr|moneroocean|c3pool|unmineable|herominers|coinhive|crypto-?loot|webminepool|minexmr|miningpool)' })
    if ($dnsMining.Count -gt 0) { $mineProven = $true }

    # ---------------- cross-link: network + live profiler evidence ----------------
    $liveMap = @{}
    try { foreach ($lp in @($TU_Info.LiveTopProcesses)) { if ($lp -and $lp.Path) { $liveMap[([string]$lp.Path).ToLowerInvariant()] = $lp } } } catch {}
    foreach ($e in $entries) {
        if (-not $e.ImagePath) { continue }
        $k = ([string]$e.ImagePath).ToLowerInvariant()
        $changed = $false
        if ($minePaths.ContainsKey($k)) { $e.ExtraScore += 3; $e.ExtraReasons = @($e.ExtraReasons) + ('this program has a suspicious live network connection: ' + $minePaths[$k]); $changed = $true }
        if ($liveMap.ContainsKey($k) -and -not $e.IsMS) {
            $lp = $liveMap[$k]
            $e.ExtraScore += 1; $e.ExtraReasons = @($e.ExtraReasons) + ("it was among the busiest programs while the laptop sat idle (CPU {0}%, disk {1} MB/s)" -f $lp.CpuPct, $lp.DiskMBs); $changed = $true
        }
        if ($changed) { Measure-TUPAEntry $e $now }
    }

    # ---------------- 4. Verdict, hashes, Defender, remediation ----------------
    $ranked = @($entries | Where-Object { $_.Score -ge 4 } | Sort-Object @{ Expression = { $_.Score }; Descending = $true }, @{ Expression = { $_.Name }; Descending = $false })
    $high = @($ranked | Where-Object { $_.Score -ge 6 })
    $mp = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
    $maxScan = 5
    if ($short) { $maxScan = 2 }
    $scanned = 0
    $scannedPaths = @{}
    foreach ($e in $high) {
        if (-not $e.Exists -or -not $e.ImagePath) { continue }
        try { $e.Hash = (Get-FileHash -LiteralPath $e.ImagePath -Algorithm SHA256 -ErrorAction Stop).Hash } catch {}
        if ($e.IsMS) { continue }
        $pk = $e.ImagePath.ToLowerInvariant()
        if ($scannedPaths.ContainsKey($pk)) { $e.Defender = $scannedPaths[$pk]; continue }
        if ($scanned -ge $maxScan -or -not (Test-TUPAFile $mp)) { continue }
        $scanned++
        Write-TU ("Defender scan of suspicious file: {0}" -f $e.ImagePath) 'Gray'
        $code = Invoke-Exe $mp ("-Scan -ScanType 3 -File `"{0}`"" -f $e.ImagePath) 10
        $res = 'Clean'
        if ($code -eq 2) { $res = 'Threat' }
        elseif ($code -ne 0) { $res = "ScanFailed($code)" }
        try {
            foreach ($td in @(Get-MpThreatDetection -ErrorAction SilentlyContinue)) {
                foreach ($rs in @($td.Resources)) { if ($rs -and ([string]$rs).IndexOf($e.ImagePath, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $res = 'Threat' } }
            }
        } catch {}
        if ($res -eq 'Threat' -and -not (Test-TUPAFile $e.ImagePath)) { $res = 'Threat (removed by Defender)' }
        $e.Defender = $res
        $scannedPaths[$pk] = $res
    }

    $removed = New-Object System.Collections.Generic.List[string]
    $skipFix = Test-TUSkip 'Adware'
    $fixable = 'RunApproved', 'RegValue', 'RegReset', 'StartupFile', 'Task', 'Service', 'Wmi'
    foreach ($e in $ranked) {
        $want = ($e.Score -ge 8) -or ($e.Defender -like 'Threat*') -or (($e.Category -in 'WMI subscription', 'IFEO Debugger', 'SilentProcessExit') -and -not $e.KnownLegit)
        if (-not $want) { continue }
        $why = ''
        if ($skipFix) { $why = 'you chose to keep programs (Adware box unticked) - report only' }
        elseif ($fixable -notcontains $e.RemoveKind) { $why = 'system-critical location - report only, check manually' }
        elseif ($e.IsMS -and -not $e.LolAbuse) { $why = 'Microsoft-signed - never touched' }
        elseif (("$($e.Name) $($e.ImagePath) $($e.Company) $($e.Signer) $($e.Command)") -match $Global:TUPA_Protect) { $why = 'security software - never touched' }
        elseif ($e.Category -eq 'Service' -and $e.ImagePath -and $e.ImagePath.StartsWith($winDirFull + '\', [StringComparison]::OrdinalIgnoreCase)) { $why = 'service file inside the Windows folder - report only' }
        elseif ($e.Category -eq 'Scheduled task' -and $e.TaskPath -like '\Microsoft\*' -and -not $e.LolAbuse) { $why = 'Windows task - report only' }
        if ($why) { $e.Action = 'Not changed: ' + $why; continue }
        try {
            $acts = @(Invoke-TUPARemediate $e $quarantine)
            if ($acts.Count -gt 0) {
                $e.Action = ($acts -join '; ')
                foreach ($a in $acts) { $removed.Add(("{0}: {1}" -f $e.Name, $a)); Add-Action ("Persistence audit: " + (ConvertTo-TUPAAscii $a) + " (suspicion score $($e.Score))") }
            }
        } catch { $e.Action = 'Failed: ' + $_.Exception.Message }
    }
    try {
        $ev = Join-Path $TU_Root 'evidence-malware.txt'
        foreach ($e in $high) {
            [IO.File]::AppendAllText($ev, (ConvertTo-TUPAAscii ("{0} [persistence audit]`r`nCategory: {1}`r`nLocation: {2}`r`nName: {3}`r`nCommand: {4}`r`nFile: {5}`r`nSHA256: {6}`r`nSigned: {7} {8}`r`nCompany: {9}`r`nCreated: {10}  Modified: {11}`r`nScore/reasons: {12}`r`nDefender: {13}`r`nAction: {14}`r`n`r`n" -f (Get-Date), $e.Category, $e.Location, $e.Name, $e.Command, $e.ImagePath, $e.Hash, $e.Signed, $e.Signer, $e.Company, $e.Created, $e.Modified, $e.Suspicion, $e.Defender, $e.Action)), [Text.Encoding]::ASCII)
        }
    } catch {}

    # ---------------- 5. Evidence CSVs ----------------
    try {
        if (-not (Test-Path -LiteralPath $TU_Root)) { New-Item -ItemType Directory -Path $TU_Root -Force | Out-Null }
        $entries | Sort-Object @{ Expression = { $_.Score }; Descending = $true } | ForEach-Object {
            [pscustomobject]@{
                Score = $_.Score; Category = $_.Category; Location = $_.Location; Name = (ConvertTo-TUPAAscii $_.Name); Command = (ConvertTo-TUPAAscii $_.Command)
                ImagePath = (ConvertTo-TUPAAscii $_.ImagePath); Exists = $_.Exists; Enabled = $_.Enabled; Signed = $_.Signed; Signer = (ConvertTo-TUPAAscii $_.Signer)
                Company = (ConvertTo-TUPAAscii $_.Company); Created = $_.Created; Modified = $_.Modified; EntryWritten = $_.KeyTime; UserWritable = $_.UserWritable
                Suspicion = (ConvertTo-TUPAAscii $_.Suspicion); SHA256 = $_.Hash; Defender = $_.Defender; Action = (ConvertTo-TUPAAscii $_.Action)
            }
        } | Export-Csv -Path (Join-Path $TU_Root 'evidence-autoruns.csv') -NoTypeInformation -Encoding ASCII
        $drvRows | Export-Csv -Path (Join-Path $TU_Root 'evidence-drivers.csv') -NoTypeInformation -Encoding ASCII
        $netRows | Export-Csv -Path (Join-Path $TU_Root 'evidence-network.csv') -NoTypeInformation -Encoding ASCII
    } catch { $notes.Add("CSV: $($_.Exception.Message)") }

    # ---------------- report text ----------------
    $L = New-Object System.Collections.Generic.List[string]
    $L.Add(("AUTO-START AUDIT ({0} entries checked)" -f $entries.Count))
    $L.Add('-------------------------------------')
    $L.Add('  Every place Windows can start a program by itself was inspected (Run keys of every user, Startup folders,')
    $L.Add('  Winlogon, AppInit, IFEO, LSA, print monitors, netsh, BootExecute, Active Setup, services, scheduled tasks,')
    $L.Add('  WMI subscriptions). Each entry got a suspicion score from signature, folder, file age and command line.')
    $byCat = $entries | Group-Object { $_.Category } | Sort-Object Count -Descending
    $L.Add('  ' + (($byCat | ForEach-Object { "{0}: {1}" -f $_.Name, $_.Count }) -join ', '))
    $L.Add(("  Highly suspicious (score 6+): {0}   Suspicious (4-5): {1}" -f $high.Count, ($ranked.Count - $high.Count)))
    $L.Add('')
    $L.Add('SUSPICIOUS ITEMS')
    $L.Add('----------------')
    if ($ranked.Count -eq 0) { $L.Add(("  No malware persistence found ({0} auto-start entries, {1} drivers, {2} connections checked)." -f $entries.Count, $drvChecked, $netChecked)) }
    $i = 0
    foreach ($e in @($ranked | Select-Object -First 15)) {
        $i++
        $lvl = 'Suspicious'
        if ($e.Score -ge 6) { $lvl = 'HIGHLY SUSPICIOUS' }
        $L.Add(("  {0,2}. [{1}, score {2}] {3} - {4}" -f $i, $lvl, $e.Score, (Get-TUPAShort $e.Name 50), $e.Location))
        $L.Add('      runs: ' + (Get-TUPAShort $e.Command 150))
        if ($e.ImagePath -and $e.ImagePath -ne $e.Command) { $L.Add('      file: ' + (Get-TUPAShort $e.ImagePath 150)) }
        $meta = @()
        if ($e.Signed) { $meta += ('signature ' + $e.Signed + $(if ($e.Signer) { ' (' + $e.Signer + ')' } else { '' })) }
        if ($e.Company) { $meta += ('company ' + $e.Company) }
        if ($e.Created) { $meta += ('created ' + ([datetime]$e.Created).ToString('yyyy-MM-dd')) }
        if ($e.KeyTime) { $meta += ('entry written ' + ([datetime]$e.KeyTime).ToString('yyyy-MM-dd')) }
        if ($meta.Count) { $L.Add('      ' + (Get-TUPAShort ($meta -join ', ') 160)) }
        foreach ($rr in @($e.Reasons | Select-Object -Unique)) { $L.Add('      - ' + (Get-TUPAShort $rr 150)) }
        if ($e.Hash) { $L.Add('      SHA256: ' + $e.Hash + '  (look it up at virustotal.com)') }
        if ($e.Defender) { $L.Add('      Microsoft Defender: ' + $e.Defender) }
        if ($e.Action) { $L.Add('      ' + (Get-TUPAShort $e.Action 200)) }
    }
    if ($ranked.Count -gt 15) { $L.Add(("  ... and {0} more lower-ranked items in {1}" -f ($ranked.Count - 15), (Join-Path $TU_Root 'evidence-autoruns.csv'))) }
    $orphans = @($entries | Where-Object { -not $_.Exists -and $_.ImagePath -match '\\' -and $_.Score -lt 4 })
    if ($orphans.Count -gt 0) { $L.Add(("  Note: {0} auto-start entr{1} point to missing files (harmless leftovers of uninstalled programs): {2}" -f $orphans.Count, $(if ($orphans.Count -eq 1) { 'y' } else { 'ies' }), (Get-TUPAShort ((@($orphans | Select-Object -First 5 | ForEach-Object { $_.Name })) -join ', ') 140))) }
    $L.Add('')
    $L.Add(("DRIVERS ({0} running drivers checked, {1} not from Microsoft)" -f $drvChecked, $drvRows.Count))
    $L.Add('-------')
    foreach ($bf in $bootFlags) { $L.Add('  !! ' + $bf) }
    if ($drvFlags.Count -eq 0 -and $bootFlags.Count -eq 0) { $L.Add('  No unsigned, test-signed, vulnerable or recently installed third-party drivers found.') }
    foreach ($dr in @($drvFlags | Select-Object -First 15)) {
        $L.Add(("  - {0} ({1}) {2}" -f $dr.Name, (Get-TUPAShort $dr.Company 30), (Get-TUPAShort $dr.Path 80)))
        $L.Add('      ' + (Get-TUPAShort $dr.Flags 180))
    }
    $L.Add('  (Drivers are never changed automatically. Full list: ' + (Join-Path $TU_Root 'evidence-drivers.csv') + ')')
    $L.Add('')
    $L.Add(("NETWORK CONNECTIONS ({0} connections/listening ports checked)" -f $netChecked))
    $L.Add('-------------------')
    if ($netFlags.Count -eq 0 -and $dnsHits.Count -eq 0) { $L.Add('  No connections to mining pools, no unsigned programs talking to the internet, no odd listeners.') }
    foreach ($nf in @($netFlags | Select-Object -Unique | Select-Object -First 15)) { $L.Add('  - ' + (Get-TUPAShort $nf 200)) }
    if ($dnsHits.Count -gt 0) { $L.Add('  Recently looked-up mining/adware addresses (DNS cache): ' + (Get-TUPAShort (($dnsHits | Select-Object -First 10) -join ', ') 200)) }
    $L.Add('  (Full list: ' + (Join-Path $TU_Root 'evidence-network.csv') + ')')
    $L.Add('')
    $L.Add('REMOVED / QUARANTINED')
    $L.Add('---------------------')
    if ($removed.Count -eq 0) {
        if ($skipFix -and $ranked.Count -gt 0) { $L.Add('  Nothing changed (you chose to keep programs) - see the list above.') }
        else { $L.Add('  Nothing needed removing.') }
    }
    foreach ($rm in $removed) { $L.Add('  - ' + (Get-TUPAShort $rm 200)) }
    if ($removed.Count -gt 0) { $L.Add('  Files are kept (not deleted) in ' + $quarantine + ' ; backups of keys/tasks are in ' + $TU_Backup) }
    foreach ($n in @($notes | Select-Object -First 6)) { $L.Add('  note: ' + (Get-TUPAShort $n 160)) }
    if ($ranked.Count -eq 0 -and $drvFlags.Count -eq 0 -and $netFlags.Count -eq 0) {
        $L.Add('')
        $L.Add(("  VERDICT: No malware persistence found ({0} auto-start entries, {1} drivers, {2} connections checked)." -f $entries.Count, $drvChecked, $netChecked))
    }
    $TU_Info.PersistenceText = ((@($L | ForEach-Object { ([string]$_ -replace '[^\x20-\x7E]', '?').TrimEnd() })) -join "`r`n")

    # ---------------- proven bottlenecks ----------------
    $bnNew = @()
    try {
        $proven = @($ranked | Where-Object { $_.Score -ge 8 -or $_.Defender -like 'Threat*' -or ($_.Action -and $_.Action -notlike 'Not changed*' -and $_.Action -notlike 'Failed*') })
        if ($proven.Count -gt 0) {
            $top = $proven[0]
            $evid = (@($proven | Select-Object -First 3 | ForEach-Object { "{0} [{1}] score {2}: {3}" -f $_.Name, $_.Category, $_.Score, ((@($_.Reasons) | Select-Object -First 3) -join '; ') }) -join ' || ')
            $fixTxt = 'Already disabled and quarantined where safe (see REMOVED / QUARANTINED). Run a Microsoft Defender Offline scan and change your important passwords from another device.'
            if ($skipFix) { $fixTxt = 'Re-run with the Adware box ticked, or remove these entries with Autoruns; then run a Microsoft Defender Offline scan and change passwords.' }
            $bnNew += @{ Score = 100; Title = ("Malware-style auto-start found: {0} ({1} item{2})" -f (Get-TUPAShort $top.Name 40), $proven.Count, $(if ($proven.Count -gt 1) { 's' } else { '' })); Explain = ('Programs hidden in Windows start-up locations keep running in the background and eat processor, disk and network. Evidence: ' + (Get-TUPAShort $evid 600)); Fix = $fixTxt; Cost = 'Free' }
        }
        if ($mineProven) {
            $mEv = @($netFlags | Where-Object { $_ -match 'mining' } | Select-Object -First 2) + @($dnsMining | Select-Object -First 3)
            $bnNew += @{ Score = 95; Title = 'Crypto-mining network activity detected'; Explain = ('This laptop is connected to (or recently looked up) crypto-mining servers - a miner uses the processor/graphics card at full power and makes everything slow and hot. Evidence: ' + (Get-TUPAShort ($mEv -join ' || ') 500)); Fix = 'Remove the program that makes these connections (see SUSPICIOUS ITEMS / NETWORK), run a Microsoft Defender Offline scan, then change passwords.'; Cost = 'Free' }
        }
        $winDrv = @($drvFlags | Where-Object { $_.Flags -match 'slowdown window' -and $_.Flags -match 'NOT validly signed|test-signed|VULNERABLE' })
        if ($winDrv.Count -gt 0 -or $bootFlags.Count -gt 0) {
            $dEv = (@($winDrv | Select-Object -First 3 | ForEach-Object { "{0} ({1}): {2}" -f $_.Name, $_.Path, $_.Flags }) + $bootFlags) -join ' || '
            $bnNew += @{ Score = 90; Title = 'Untrusted kernel driver, or Windows driver signature checks turned off'; Explain = ('Drivers run inside the core of Windows; an unsigned or vulnerable one can stall the whole system or hide malware. Evidence: ' + (Get-TUPAShort $dEv 500)); Fix = 'Uninstall the program that installed this driver (Settings > Apps), turn test-signing off with: bcdedit /set testsigning off (admin), then reboot.'; Cost = 'Free' }
        }
        if ($bnNew.Count -gt 0) {
            $mine = @()
            foreach ($b in @($bnNew | Sort-Object { $_.Score } -Descending)) {
                $mine += @{ Title = (ConvertTo-TUPAAscii $b.Title); Explain = (ConvertTo-TUPAAscii $b.Explain); Fix = (ConvertTo-TUPAAscii $b.Fix); Cost = (ConvertTo-TUPAAscii $b.Cost) }
                Add-Finding ("PROVEN: {0}. {1} What to do: {2}" -f (ConvertTo-TUPAAscii $b.Title), (ConvertTo-TUPAAscii $b.Explain), (ConvertTo-TUPAAscii $b.Fix))
            }
            $old = @()
            if ($TU_Info.ContainsKey('Bottlenecks') -and $TU_Info.Bottlenecks) { $old = @($TU_Info.Bottlenecks | Where-Object { $_ -and $_.Title -ne 'No hardware bottleneck found' }) }
            $TU_Info.Bottlenecks = @($mine + $old)
            $TU_Info.VerdictHeadline = 'Main reason this laptop is slow: ' + $mine[0].Title + '.'
        } elseif ($high.Count -gt 0) {
            Add-Finding ("{0} highly suspicious auto-start entr{1} found but not proven malicious (not changed). Check them in the report section SUSPICIOUS ITEMS." -f $high.Count, $(if ($high.Count -eq 1) { 'y' } else { 'ies' }))
        }
    } catch {}
    $TU_Info.PersistenceHigh = $high.Count
    foreach ($ln in @($TU_Info.PersistenceText -split "`r`n" | Select-Object -First 60)) { Write-TU $ln 'White' }
    Write-TU ("Persistence audit finished in {0:N0} s ({1} entries, {2} drivers, {3} connections; {4} highly suspicious, {5} change(s))." -f $sw.Elapsed.TotalSeconds, $entries.Count, $drvChecked, $netChecked, $high.Count, $removed.Count) 'Cyan'
}

function Get-PersistenceReportText {
    try { if ($TU_Info -and $TU_Info.ContainsKey('PersistenceText') -and $TU_Info.PersistenceText) { return [string]$TU_Info.PersistenceText } } catch {}
    return ''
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
    if (Test-TUSkip 'Adware') { Add-Action 'Did not uninstall any programs (you chose to keep them).'; return }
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
    if (Test-TUSkip 'JunkApps') { Add-Action 'Kept all preinstalled apps (you chose to keep them).'; return }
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
    if (Test-TUSkip 'StartupApps') { Add-Action 'Left startup programs as they were (you chose to keep them).'; return }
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

        $userDirs = @()
        if (-not (Test-TUSkip 'TempFiles'))  { $userDirs += 'Temp', 'D3DSCache', 'NVIDIA\DXCache', 'NVIDIA\GLCache', 'AMD\DxCache' }
        if (-not (Test-TUSkip 'CrashDumps')) { $userDirs += 'CrashDumps' }
        foreach ($p in $userDirs) {
            try { $total += Clear-Folder (Join-Path $local $p) } catch {}
        }
        if (-not (Test-TUSkip 'BrowserCache')) {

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

        }
        # Thumbnail cache (in-use files are skipped)
        $exp = Join-Path $local 'Microsoft\Windows\Explorer'
        foreach ($tc in @(Get-ChildItem -LiteralPath $exp -Filter 'thumbcache_*.db' -File -Force -ErrorAction SilentlyContinue)) {
            try { $len = $tc.Length; Remove-Item -LiteralPath $tc.FullName -Force -ErrorAction Stop; $total += $len } catch {}
        }
    }

    # System-wide temp, dumps and error reports
    $win = $env:SystemRoot
    $sysDirs = @()
    if (-not (Test-TUSkip 'TempFiles'))  { $sysDirs += "$win\Temp" }
    if (-not (Test-TUSkip 'CrashDumps')) { $sysDirs += "$win\Minidump", "$env:ProgramData\Microsoft\Windows\WER\ReportArchive", "$env:ProgramData\Microsoft\Windows\WER\ReportQueue" }
    foreach ($p in $sysDirs) {
        try { $total += Clear-Folder $p } catch {}
    }
    if ((-not (Test-TUSkip 'CrashDumps')) -and (Test-Path -LiteralPath "$win\MEMORY.DMP")) {
        try { $len = (Get-Item -LiteralPath "$win\MEMORY.DMP" -Force).Length; Remove-Item -LiteralPath "$win\MEMORY.DMP" -Force -ErrorAction Stop; $total += $len } catch {}
    }
    $cutoff = (Get-Date).AddDays(-7)
    foreach ($log in @(Get-ChildItem -LiteralPath "$win\Logs\CBS" -Filter '*.log' -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff })) {
        try { $len = $log.Length; Remove-Item -LiteralPath $log.FullName -Force -ErrorAction Stop; $total += $len } catch {}
    }
    Add-Action ("Deleted temporary files, browser caches (not passwords, history or cookies), crash dumps and old logs ({0:N2} GB)." -f ($total / 1GB))

    # Recycle Bin
    if (Test-TUSkip 'RecycleBin') { Add-Action 'Left the Recycle Bin alone (you chose to keep it).' }
    else { try {
        [void](Invoke-WithTimeout { Clear-RecycleBin -Force -ErrorAction SilentlyContinue } 10)
        Add-Action 'Emptied the Recycle Bin.'
    } catch {} }

    # Windows Disk Cleanup with the junk-file categories only
    $vc = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
    # Excluded: the user's Downloads folder, File History versions, Windows.old (may hold old personal files and
    # is the only way back from a feature update), reset/install media, pending-upgrade setup files, and driver packages.
    $skipCats = @('DownloadsFolder', 'User file versions', 'Previous Installations', 'Windows ESD installation files',
                  'Temporary Setup Files', 'Device Driver Packages')
    if (Test-TUSkip 'RecycleBin') { $skipCats += 'Recycle Bin' }
    if (Test-TUSkip 'TempFiles')  { $skipCats += 'Temporary Files' }
    if (Test-TUSkip 'CrashDumps') { $skipCats += 'System error memory dump files', 'System error minidump files', 'Windows Error Reporting Files' }
    if (Test-TUSkip 'DiskCleanup') { $skipCats = @(Get-ChildItem -LiteralPath $vc -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName }) }
    $keys = @(Get-ChildItem -LiteralPath $vc -ErrorAction SilentlyContinue | Where-Object { $skipCats -notcontains $_.PSChildName })
    foreach ($sc in $skipCats) { try { Remove-ItemProperty -LiteralPath "$vc\$sc" -Name 'StateFlags0777' -ErrorAction SilentlyContinue } catch {} }
    foreach ($k in $keys) {
        try { New-ItemProperty -LiteralPath $k.PSPath -Name 'StateFlags0777' -Value 2 -PropertyType DWord -Force -ErrorAction Stop | Out-Null } catch {}
    }
    Write-TU 'Running Windows Disk Cleanup (can take a while)...' 'Gray'
    $rc = -1
    if ($keys.Count -gt 0) { $rc = Invoke-Exe "$win\System32\cleanmgr.exe" '/sagerun:777' 60 }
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
#  Module 55 - Driver updates (vendor tools + optional Windows Update drivers for graphics/network/audio)
# ============================================================================

function Get-TUDrvWinget {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $p = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
    if (Test-Path -LiteralPath $p) { return $p }
    $pkg = Get-ChildItem -Path (Join-Path $env:ProgramFiles 'WindowsApps') -Filter 'Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe' -Directory -ErrorAction SilentlyContinue |
           Sort-Object Name -Descending | Select-Object -First 1
    if ($pkg -and (Test-Path (Join-Path $pkg.FullName 'winget.exe'))) { return (Join-Path $pkg.FullName 'winget.exe') }
    return $null
}

# Find a file under a list of candidate folders (exact path first, then shallow recursive search).
function Find-TUDrvExe([string[]]$Roots, [string]$Name) {
    foreach ($r in $Roots) {
        if (-not $r -or -not (Test-Path -LiteralPath $r)) { continue }
        $direct = Join-Path $r $Name
        if (Test-Path -LiteralPath $direct) { return $direct }
        $f = Get-ChildItem -LiteralPath $r -Filter $Name -Recurse -Depth 4 -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($f) { return $f.FullName }
    }
    return $null
}

# Install a winget package silently (returns $true if the call looked successful).
function Install-TUDrvWinget([string]$Id) {
    $w = Get-TUDrvWinget
    if (-not $w) { Write-TU "winget not found - cannot install $Id." 'DarkGray'; return $false }
    [void](Invoke-Exe $w 'source update --disable-interactivity' 10)
    $c = Invoke-Exe $w ("install --id {0} -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity" -f $Id) 20
    return ($c -eq 0 -or $c -eq -1978335189)   # -1978335189 = already installed / no applicable upgrade
}

function Invoke-TUDrvDell {
    $roots = @((Join-Path $env:ProgramFiles 'Dell\CommandUpdate'), (Join-Path ${env:ProgramFiles(x86)} 'Dell\CommandUpdate'))
    $dcu = Find-TUDrvExe $roots 'dcu-cli.exe'
    if (-not $dcu) {
        Write-TU "Installing Dell Command | Update (Dell's own driver updater)..." 'Cyan'
        [void](Install-TUDrvWinget 'Dell.CommandUpdate')
        $dcu = Find-TUDrvExe $roots 'dcu-cli.exe'
    }
    if (-not $dcu) {
        Add-Finding "Could not install Dell's driver updater automatically. Install 'Dell SupportAssist' or 'Dell Command Update' from dell.com/support and run it once."
        return $null
    }
    Write-TU "Dell: scanning for driver updates..." 'Cyan'
    $s = Invoke-Exe $dcu '/scan -silent' 20
    Write-TU "Dell: installing driver updates (BIOS updates are not forced)..." 'Cyan'
    $a = Invoke-Exe $dcu '/applyUpdates -silent -reboot=disable -updateType=driver,application,utility -autoSuspendBitLocker=enable' 60
    if ($a -eq 0)   { return 'Dell Command Update installed the available driver updates.' }
    if ($a -eq 1 -or $a -eq 5) { return 'Dell Command Update installed driver updates (they finish after the restart).' }
    if ($a -eq 500 -or $s -eq 500) { return 'Dell drivers were already up to date.' }
    if ($a -eq -1) { Add-Finding "Dell's driver updater did not finish in time. Open 'Dell Command | Update' from the Start menu and click 'Check' then 'Install'." }
    else { Add-Finding ("Dell's driver updater reported a problem (code {0}). Open 'Dell Command | Update' from the Start menu and click 'Check' then 'Install'." -f $a) }
    return $null
}

function Invoke-TUDrvLenovo {
    $roots = @((Join-Path ${env:ProgramFiles(x86)} 'Lenovo\System Update'), (Join-Path $env:ProgramFiles 'Lenovo\System Update'))
    $tv = Find-TUDrvExe $roots 'tvsu.exe'
    if (-not $tv) {
        Write-TU "Installing Lenovo System Update..." 'Cyan'
        [void](Install-TUDrvWinget 'Lenovo.SystemUpdate')
        $tv = Find-TUDrvExe $roots 'tvsu.exe'
    }
    if (-not $tv) {
        Add-Finding "Could not install Lenovo's driver updater automatically. Install 'Lenovo System Update' from support.lenovo.com and run it once."
        return $null
    }
    $argStr = '/CM -search A -action INSTALL -packagetypes 1,2 -includerebootpackages 1,3 -noicon -noreboot -nolicense'
    $key = 'HKLM:\SOFTWARE\WOW6432Node\Lenovo\System Update\Preferences\UserSettings\General'
    Set-Reg $key 'AdminCommandLine' $argStr 'String'
    Set-Reg $key 'MetricsEnabled' 'NO' 'String'
    Write-TU "Lenovo: searching for and installing driver updates..." 'Cyan'
    $c = Invoke-Exe $tv $argStr 60
    if ($c -eq -1) { Add-Finding "Lenovo's driver updater did not finish in time. Open 'Lenovo System Update' from the Start menu and click Next to install updates."; return $null }
    return 'Lenovo System Update ran and installed available driver updates.'
}

function Invoke-TUDrvHP {
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, 'C:\SWSetup')
    $hp = Find-TUDrvExe $roots 'HPImageAssistant.exe'
    if (-not $hp) {
        Write-TU "Installing HP Image Assistant..." 'Cyan'
        [void](Install-TUDrvWinget 'HP.ImageAssistant')
        $hp = Find-TUDrvExe $roots 'HPImageAssistant.exe'
        if (-not $hp) {
            $wg = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
            $hp = Find-TUDrvExe @($wg) 'HPImageAssistant.exe'
        }
    }
    if (-not $hp) {
        Add-Finding "Could not install HP's driver updater automatically. Install 'HP Support Assistant' from hp.com/support and click 'Updates'."
        return $null
    }
    $rep = Join-Path $TU_Root 'HPIA\Report'
    $sp  = Join-Path $TU_Root 'HPIA\Softpaqs'
    New-Item -ItemType Directory -Path $rep, $sp -Force -ErrorAction SilentlyContinue | Out-Null
    Write-TU "HP: analyzing and installing driver updates (BIOS is skipped)..." 'Cyan'
    $argStr = ('/Operation:Analyze /Action:Install /Selection:All /Category:Drivers /Silent /Noninteractive /ReportFolder:"{0}" /SoftpaqDownloadFolder:"{1}"' -f $rep, $sp)
    $c = Invoke-Exe $hp $argStr 60
    if ($c -eq 0 -or $c -eq 3010) { return 'HP Image Assistant installed the available driver updates.' }
    if ($c -eq 256) { return 'HP drivers were already up to date.' }
    if ($c -eq -1) { Add-Finding "HP's driver updater did not finish in time. Open 'HP Support Assistant' and click 'Updates'." }
    else { Add-Finding ("HP's driver updater reported a problem (code {0}). Open 'HP Support Assistant' and click 'Updates'." -f $c) }
    return $null
}

# Optional Windows Update drivers for graphics, network and audio (BrowseOnly drivers the normal update skips).
function Invoke-TUDrvOptional {
    $job = {
        $installed = New-Object System.Collections.ArrayList
        $failed    = New-Object System.Collections.ArrayList
        $reboot = $false; $err = $null
        try {
            $session = New-Object -ComObject Microsoft.Update.Session
            try { $session.ClientApplicationID = 'Laptop TuneUp Drivers' } catch {}
            $res = $session.CreateUpdateSearcher().Search("IsInstalled=0 and Type='Driver'")
            $toGet = New-Object -ComObject Microsoft.Update.UpdateColl
            foreach ($u in $res.Updates) {
                $cls = ''
                try { $cls = [string]$u.DriverClass } catch {}
                if ($cls -notmatch 'Display|Net|Media|MEDIA|AudioEndpoint') { continue }
                $needsUser = $false
                try { $needsUser = [bool]$u.InstallationBehavior.CanRequestUserInput } catch {}
                if ($needsUser) { continue }
                try { if (-not $u.EulaAccepted) { $u.AcceptEula() } } catch {}
                [void]$toGet.Add($u)
            }
            if ($toGet.Count -gt 0) {
                try {
                    $dl = $session.CreateUpdateDownloader(); $dl.Updates = $toGet
                    [void]$dl.Download()
                } catch { $err = 'download: ' + $_.Exception.Message }
                $toInst = New-Object -ComObject Microsoft.Update.UpdateColl
                foreach ($u in $toGet) { if ($u.IsDownloaded) { [void]$toInst.Add($u) } else { [void]$failed.Add($u.Title) } }
                if ($toInst.Count -gt 0) {
                    $inst = $session.CreateUpdateInstaller(); $inst.Updates = $toInst
                    try { $inst.ForceQuiet = $true } catch {}
                    try { $inst.AllowSourcePrompts = $false } catch {}
                    $r = $inst.Install()
                    if ($r.RebootRequired) { $reboot = $true }
                    for ($i = 0; $i -lt $toInst.Count; $i++) {
                        $code = 0
                        try { $code = $r.GetUpdateResult($i).ResultCode } catch {}
                        if ($code -eq 2 -or $code -eq 3) { [void]$installed.Add($toInst.Item($i).Title) } else { [void]$failed.Add($toInst.Item($i).Title) }
                    }
                }
            }
        } catch { $err = 'search: ' + $_.Exception.Message }
        [pscustomobject]@{ Installed = [string[]]$installed.ToArray(); Failed = [string[]]$failed.ToArray(); Reboot = $reboot; Error = $err }
    }
    $r = Invoke-WithTimeout -Script $job -TimeoutMin 60
    if ($r -is [array]) { $r = $r | Where-Object { $_ -and $_.PSObject.Properties['Installed'] } | Select-Object -Last 1 }
    return $r
}

function Invoke-DriverUpdates {
    $maker = ''; $model = ''
    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $maker = [string]$cs.Manufacturer; $model = [string]$cs.Model
    } catch {}
    Write-TU "Updating drivers (graphics, Wi-Fi, sound, chipset). Computer: $maker $model" 'Cyan'

    $vendorMsg = $null
    try {
        if ($maker -match 'Dell')                    { $vendorMsg = Invoke-TUDrvDell }
        elseif ($maker -match 'LENOVO')              { $vendorMsg = Invoke-TUDrvLenovo }
        elseif ($maker -match 'HP|Hewlett')          { $vendorMsg = Invoke-TUDrvHP }
        else { Write-TU "No silent vendor driver tool for '$maker'; using Windows Update drivers only." 'DarkGray' }
    } catch { Write-TU "Vendor driver step failed: $($_.Exception.Message)" 'Yellow' }
    if ($vendorMsg) { Add-Action ("Drivers: {0} (BIOS/firmware flashing was deliberately skipped for safety)." -f $vendorMsg.TrimEnd('.')) }

    try {
        Write-TU "Checking Windows Update for newer graphics, network and sound drivers..." 'Cyan'
        $r = Invoke-TUDrvOptional
        if (-not $r) {
            Add-Finding "Checking for optional graphics/network/sound drivers took too long. Later, open Settings > Windows Update > Advanced options > Optional updates and install any driver updates listed."
        } else {
            $inst = @($r.Installed | Where-Object { $_ })
            $fail = @($r.Failed | Where-Object { $_ })
            $TU_Info.DriversInstalled = $inst.Count
            if ($inst.Count -gt 0) {
                $list = ($inst | Select-Object -First 10) -join '; '
                $more = ''
                if ($inst.Count -gt 10) { $more = " (and $($inst.Count - 10) more)" }
                Add-Action ("Drivers: installed {0} newer graphics/network/sound driver(s) from Windows Update: {1}{2}" -f $inst.Count, $list, $more)
            } elseif (-not $r.Error -and -not $vendorMsg) {
                Add-Action "Drivers: no newer graphics, network or sound drivers were available from Windows Update."
            }
            if ($fail.Count -gt 0) {
                Add-Finding ("{0} driver update(s) failed to install: {1}. Try Settings > Windows Update > Advanced options > Optional updates after the restart." -f $fail.Count, (($fail | Select-Object -First 4) -join '; '))
            }
            if ($r.Error) {
                Add-Finding ("Checking for optional drivers had a problem ({0}). Open Settings > Windows Update > Advanced options > Optional updates later." -f $r.Error)
            }
        }
    } catch { Write-TU "Optional driver step failed: $($_.Exception.Message)" 'Yellow' }

    Add-Undo "Drivers: Device Manager > right-click the device > Properties > Driver > Roll Back Driver; or use the System Restore point made at the start (Control Panel > Recovery > Open System Restore). The vendor update tool (Dell Command Update / Lenovo System Update / HP Image Assistant) stays installed and can be removed in Settings > Apps."
}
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
# ---------------------------------------------------------------------------
# 7. Advanced tweaks (research-driven extra layer)
#
# Sources consulted (ideas only, own code):
#  - Chris Titus Tech winutil, config/tweaks.json (Telemetry, Activity, WindowsAI,
#    EdgeDebloat, SvcHostSplitting, DisableExplorerAutoDiscovery, ReservedStorage)
#  - Raphire Win11Debloat (Copilot/Recall policies, Bing/web search, Edge AI)
#  - Sophia Script / O&O ShutUp10++ (advertising ID, tailored experiences,
#    feedback prompts, activity history, search highlights)
#  - Microsoft Learn: Defender Set-MpPreference (ScanAvgCPULoadFactor,
#    EnableLowCpuPriority), WindowsAI/WindowsCopilot policy CSP, Edge/Chrome
#    enterprise policies (SleepingTabs, NewTabPageContent, HighEfficiencyMode),
#    'fsutil behavior disablelastaccess', 'Optimizations for windowed games',
#    Windows Update active hours.
#
# Deliberately NOT done: VBS/Memory integrity, Defender/Update/firewall/UAC/
# SmartScreen/Spectre changes, Nagle, Teredo, Win32PrioritySeparation and
# dynamic-tick (placebo), SysMain off, memory compression off, PowerThrottlingOff
# (already inactive on the High/Ultimate plans set earlier; would hurt battery).
# ---------------------------------------------------------------------------

function Get-TURegValue([string]$Path, [string]$Name) {
    try { return (Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop).$Name } catch { return $null }
}

function Invoke-AdvancedTweaks {
    $diskType = 'Unknown'; if ($TU_Info.ContainsKey('DiskType') -and $TU_Info.DiskType) { $diskType = [string]$TU_Info.DiskType }
    $ramGB = 0; if ($TU_Info.ContainsKey('RamGB') -and $TU_Info.RamGB) { $ramGB = [double]$TU_Info.RamGB }

    # 1. Defender: same protection, but scans use less CPU and run at low priority
    try {
        if (Get-Command Set-MpPreference -ErrorAction SilentlyContinue) {
            $mp = Get-MpPreference -ErrorAction Stop
            $oldLoad = $mp.ScanAvgCPULoadFactor
            if ($oldLoad -gt 30 -or -not $mp.EnableLowCpuPriority) {
                Set-MpPreference -ScanAvgCPULoadFactor 30 -ErrorAction Stop
                try { Set-MpPreference -EnableLowCpuPriority $true -ErrorAction Stop } catch { }
                Add-Action "Microsoft Defender still protects fully, but its background scans now use at most about 30% CPU and run at low priority, so games and the browser stay smooth while it scans."
                Add-Undo "Defender scan CPU limit: in an admin PowerShell run 'Set-MpPreference -ScanAvgCPULoadFactor $oldLoad -EnableLowCpuPriority `$false'."
            }
        }
    } catch { Write-TU "Defender CPU limit skipped: $($_.Exception.Message)" 'DarkYellow' }

    # 2. Browser memory savers: sleeping tabs, no heavy news feed, no sidebar, no prelaunch
    try {
        Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Edge'
        Backup-RegKey 'HKLM\SOFTWARE\Policies\Google\Chrome'
        $edge = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
        Set-Reg $edge 'SleepingTabsEnabled' 1
        Set-Reg $edge 'SleepingTabsTimeout' 300
        Set-Reg $edge 'NewTabPageContentEnabled' 0
        Set-Reg $edge 'HubsSidebarEnabled' 0
        Set-Reg $edge 'ShowRecommendationsEnabled' 0
        Set-Reg $edge 'EdgeShoppingAssistantEnabled' 0
        Set-Reg $edge 'HideFirstRunExperience' 1
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\MicrosoftEdge\Main' 'AllowPrelaunch' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\MicrosoftEdge\TabPreloader' 'AllowTabPreloading' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Google\Chrome' 'HighEfficiencyModeEnabled' 1
        Add-Action "Browsers use less memory: Edge puts unused tabs to sleep after 5 minutes, its news feed, sidebar and shopping pop-ups are off, and it no longer preloads itself; Chrome's Memory Saver is on."
        Add-Undo "Browser memory settings: delete the values SleepingTabsEnabled, SleepingTabsTimeout, NewTabPageContentEnabled, HubsSidebarEnabled, ShowRecommendationsEnabled, EdgeShoppingAssistantEnabled, HideFirstRunExperience under HKLM\SOFTWARE\Policies\Microsoft\Edge, the keys HKLM\SOFTWARE\Policies\Microsoft\MicrosoftEdge\Main and \TabPreloader, and HighEfficiencyModeEnabled under HKLM\SOFTWARE\Policies\Google\Chrome (backups in $TU_Backup)."
    } catch { Write-TU "Browser tweaks skipped: $($_.Exception.Message)" 'DarkYellow' }

    # 3. Copilot, Recall and other AI features off (they use RAM/CPU/disk in the background)
    try {
        Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsAI'
        Set-Reg 'HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot' 'TurnOffWindowsCopilot' 1
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced' 'ShowCopilotButton' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsAI' 'AllowRecallEnablement' 0
        Set-Reg 'HKCU:\Software\Policies\Microsoft\Windows\WindowsAI' 'DisableAIDataAnalysis' 1
        Set-Reg 'HKLM:\SOFTWARE\Policies\WindowsNotepad' 'DisableAIFeatures' 1
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Edge' 'CopilotPageContext' 0
        Add-Action "Turned off Windows Copilot, Recall snapshots and Notepad AI features, which run in the background and use memory and disk."
        Add-Undo "AI features: delete the keys HKCU\Software\Policies\Microsoft\Windows\WindowsCopilot, HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsCopilot, HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsAI, HKCU\Software\Policies\Microsoft\Windows\WindowsAI and HKLM\SOFTWARE\Policies\WindowsNotepad."
    } catch { Write-TU "AI feature tweaks skipped: $($_.Exception.Message)" 'DarkYellow' }

    # 4. NTFS: stop writing a 'last opened' timestamp on every file read (big win on HDD)
    try {
        $fs = "$env:SystemRoot\System32\fsutil.exe"
        $q = (& $fs behavior query disablelastaccess 2>&1 | Out-String)
        $oldLA = 2; if ($q -match '=\s*(\d)') { $oldLA = [int]$Matches[1] }
        if ($oldLA -ne 1 -and $oldLA -ne 3) {
            [void](Invoke-Exe $fs 'behavior set disablelastaccess 1' 2)
            Add-Action "Windows no longer writes a 'last opened' time to a file every time it is read, which cuts a lot of small disk writes and speeds up file access."
            Add-Undo "Last-access timestamps: in an admin command prompt run 'fsutil behavior set disablelastaccess $oldLA'."
        }
        if ($diskType -eq 'HDD') {
            $q2 = (& $fs 8dot3name query "$($TU_SysDrive):" 2>&1 | Out-String)
            if ($q2 -notmatch '(?i)state is 1|disabled') {
                [void](Invoke-Exe $fs "8dot3name set $($TU_SysDrive): 1" 2)
                Add-Action "Turned off creation of old DOS-style short (8.3) file names on new files, which slows folders with many files on a hard drive."
                Add-Undo "Short file names: in an admin command prompt run 'fsutil 8dot3name set $($TU_SysDrive): 0'."
            }
        }
    } catch { Write-TU "NTFS tweaks skipped: $($_.Exception.Message)" 'DarkYellow' }

    # 5. Startup: no artificial delay for startup apps, do not reopen last-session apps
    try {
        $ser = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize'
        Set-Reg $ser 'StartupDelayInMSec' 0
        Set-Reg $ser 'WaitForIdleState' 0
        $oldRA = Get-TURegValue 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Winlogon' 'RestartApps'
        Set-Reg 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Winlogon' 'RestartApps' 0
        Add-Action "Removed Windows' built-in 10-second delay before startup apps load and stopped it from reopening last session's apps at sign-in, so the desktop is usable sooner."
        $raUndo = 'delete it'; if ($null -ne $oldRA) { $raUndo = "set it to $oldRA" }
        Add-Undo "Startup delay: delete the key HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Serialize. Reopen apps at sign-in: Settings > Accounts > Sign-in options > 'Automatically save my restartable apps' (registry HKCU\Software\Microsoft\Windows NT\CurrentVersion\Winlogon RestartApps: $raUndo)."
    } catch { }

    # 6. Network throttling for multimedia off (helps online games and streaming while downloading)
    try {
        $sp = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile'
        $oldNT = Get-TURegValue $sp 'NetworkThrottlingIndex'
        Set-Reg $sp 'NetworkThrottlingIndex' ([int32]-1)
        $ntUndo = 10; if ($null -ne $oldNT) { $ntUndo = $oldNT }
        Add-Action "Turned off Windows' network throttling for games and media, so network traffic is not slowed down while a game or video is playing."
        Add-Undo "Network throttling: set HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile NetworkThrottlingIndex back to $ntUndo (DWORD, decimal)."
    } catch { }

    # 7. Fewer svchost processes on 4-8 GB machines (lower memory overhead)
    try {
        if ($ramGB -gt 3.6 -and $ramGB -le 8.5) {
            $ctl = 'HKLM:\SYSTEM\CurrentControlSet\Control'
            $oldSplit = Get-TURegValue $ctl 'SvcHostSplitThresholdInKB'
            $kb = [int][math]::Ceiling($ramGB * 1048576) + 1048576
            if ($null -eq $oldSplit -or [int64]$oldSplit -lt $kb) {
                Set-Reg $ctl 'SvcHostSplitThresholdInKB' $kb
                $old = 3670016; if ($null -ne $oldSplit) { $old = $oldSplit }
                Add-Action ("With only {0} GB of memory, Windows services now share fewer background 'Service Host' processes, saving some memory (takes effect after the restart)." -f $ramGB)
                Add-Undo "Service host grouping: set HKLM\SYSTEM\CurrentControlSet\Control SvcHostSplitThresholdInKB back to $old (DWORD, decimal) and restart."
            }
        }
    } catch { }

    # 8. Explorer: stop folder-type guessing (folders like Downloads open faster)
    try {
        $bag = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags\AllFolders\Shell'
        Backup-RegKey 'HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags\AllFolders'
        Set-Reg $bag 'FolderType' 'NotSpecified' 'String'
        Add-Action "File Explorer no longer scans every folder's contents to guess its type, so big folders like Downloads open faster."
        Add-Undo "Explorer folder type: delete the value FolderType under HKCU\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\Bags\AllFolders\Shell."
    } catch { }

    # 9. Windowed games: Microsoft's 'Optimizations for windowed games' (flip model for DX10/11 windowed games)
    try {
        $gp = 'HKCU:\Software\Microsoft\DirectX\UserGpuPreferences'
        $cur = [string](Get-TURegValue $gp 'DirectXUserGlobalSettings')
        if ($cur -notmatch 'SwapEffectUpgradeEnable=1') {
            $new = ($cur -replace 'SwapEffectUpgradeEnable=\d;?', '')
            if ($new -and -not $new.EndsWith(';')) { $new += ';' }
            $new += 'SwapEffectUpgradeEnable=1;'
            Set-Reg $gp 'DirectXUserGlobalSettings' $new 'String'
            Add-Action "Turned on Windows 'Optimizations for windowed games', which lowers lag and raises frame rate for games played in a window or borderless window."
            Add-Undo "Windowed games optimization: Settings > System > Display > Graphics > Advanced graphics settings (or 'Change default graphics settings') > Optimizations for windowed games > Off."
        }
    } catch { }

    # 10. Privacy-related background work: telemetry level, ad ID, tailored tips, feedback prompts, activity history
    try {
        Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection'
        Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Windows\System'
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'AllowTelemetry' 1
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection' 'DoNotShowFeedbackNotifications' 1
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo' 'DisabledByGroupPolicy' 1
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo' 'Enabled' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Privacy' 'TailoredExperiencesWithDiagnosticDataEnabled' 0
        Set-Reg 'HKCU:\Software\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'PublishUserActivities' 0
        Set-Reg 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'UploadUserActivities' 0
        Set-Reg 'HKCU:\Software\Microsoft\Input\TIPC' 'Enabled' 0
        Set-Reg 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1
        Set-Reg 'HKCU:\Software\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1
        Add-Action "Set Windows diagnostic data to the minimum ('Required'), and turned off the advertising ID, tailored tips, feedback pop-ups, activity history and typing data collection - less background CPU, disk and network use."
        Add-Undo "Diagnostics/privacy: delete the keys HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection and HKLM\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo and the values PublishUserActivities/UploadUserActivities under HKLM\SOFTWARE\Policies\Microsoft\Windows\System; other switches are in Settings > Privacy & security > General / Diagnostics & feedback / Activity history."
    } catch { }

    # 11. Search box: no web/Bing results, no 'search highlights' animations
    try {
        Backup-RegKey 'HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search'
        $ws = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search'
        Set-Reg $ws 'AllowCloudSearch' 0
        Set-Reg $ws 'ConnectedSearchUseWeb' 0
        Set-Reg $ws 'DisableWebSearch' 1
        Set-Reg $ws 'EnableDynamicContentInWSB' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Search' 'BingSearchEnabled' 0
        Set-Reg 'HKCU:\Software\Microsoft\Windows\CurrentVersion\SearchSettings' 'IsDynamicSearchBoxEnabled' 0
        Add-Action "Start menu search now looks only on this PC (no slow Bing web results or animated 'search highlights'), so it answers faster."
        Add-Undo "Search web results: delete the key HKLM\SOFTWARE\Policies\Microsoft\Windows\Windows Search and set HKCU\Software\Microsoft\Windows\CurrentVersion\Search BingSearchEnabled to 1."
    } catch { }

    # 12. Windows Update: never restart during the day/evening, no 'early' feature downloads
    try {
        $ux = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
        $oldS = Get-TURegValue $ux 'ActiveHoursStart'; $oldE = Get-TURegValue $ux 'ActiveHoursEnd'
        Set-Reg $ux 'SmartActiveHoursState' 0
        Set-Reg $ux 'ActiveHoursStart' 8
        Set-Reg $ux 'ActiveHoursEnd' 2
        Set-Reg $ux 'IsContinuousInnovationOptedIn' 0
        Add-Action "Windows Update active hours set to 8 AM - 2 AM, so updates install but never restart the laptop in the middle of a game or browsing; optional 'get the latest updates early' previews are off."
        Add-Undo "Active hours: Settings > Windows Update > Advanced options > Active hours (was start=$oldS end=$oldE; 'Automatically' to restore)."
    } catch { }

    # 13. Fast Startup off on SSD laptops: every shutdown becomes a clean start (fixes slowdowns
    #     and driver glitches that build up over 'weeks of uptime'). Kept on HDD where boot time would suffer.
    try {
        if ($diskType -eq 'SSD') {
            $pw = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power'
            $oldHB = Get-TURegValue $pw 'HiberbootEnabled'
            if ($oldHB -ne 0) {
                Set-Reg $pw 'HiberbootEnabled' 0
                Add-Action "Turned off Fast Startup (this PC has an SSD, so boot stays quick): shutting down now gives a truly fresh start, clearing the memory leaks and driver glitches that slowly build up."
                Add-Undo "Fast Startup: Control Panel > Power Options > Choose what the power buttons do > Turn on fast startup (or set HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Power HiberbootEnabled to 1)."
            }
        }
    } catch { }

    # 14. Reserved storage: give back ~7 GB only when the disk is nearly full
    try {
        $free = Get-FreeGB
        if ($free -lt 15) {
            $rc = Invoke-Exe "$env:SystemRoot\System32\Dism.exe" '/Online /Set-ReservedStorageState /State:Disabled /Quiet /NoRestart' 5
            if ($rc -eq 0) {
                Add-Action ("The disk was almost full ({0} GB free), so Windows' 'reserved storage' (usually about 7 GB) was released for your files and games." -f $free)
                Add-Undo "Reserved storage: in an admin command prompt run 'DISM /Online /Set-ReservedStorageState /State:Enabled'."
            }
        }
    } catch { }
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

# Plain-language verdict for the window's final screen: line 1 = headline, then one cause per line.
function Save-TUVerdict {
    $lines = New-Object System.Collections.Generic.List[string]
    $b = @($TU_Info.Bottlenecks | Where-Object { $_ })
    if ($b.Count -gt 0) {
        $lines.Add([string]$b[0].Title)
        foreach ($x in ($b | Select-Object -First 4)) {
            $l = [string]$x.Title
            if ($x.Fix)  { $l += ' - ' + [string]$x.Fix }
            if ($x.Cost) { $l += ' (' + [string]$x.Cost + ')' }
            $lines.Add($l)
        }
    } else { $lines.Add('No single main cause was found. The full clean-up and repair is the right fix.') }
    try { [IO.File]::WriteAllLines((Join-Path $TU_Root 'verdict.txt'), $lines.ToArray()) } catch {}
    Write-TU ("Main cause: " + $lines[0]) 'Cyan'
}

$steps = @(
    @('Checking the laptop',                         { Invoke-Diagnostics }),
    @('Making a restore point (safety backup)',      { Invoke-RestorePoint }),
    @('Measuring what is slowing it down',           { Invoke-BottleneckTest }),
    @('Watching what is using the laptop',           { Invoke-LiveProfiler }),
    @('Finding what changed when it got slow',       { Invoke-RootCauseTimeline }),
    @('Reading 30 days of app history and tracing',  { Invoke-SystemTraces }),
    @('Auditing everything that starts automatically', { Invoke-PersistenceAudit }),
    @('Writing down the main cause',                 { Save-TUVerdict }),
    @('Repairing Windows system files',              { Invoke-WindowsRepair }),
    @('Scanning for viruses and adware',             { Invoke-SecurityCleanup }),
    @('Preparing Windows Update',                    { Invoke-PreUpdateClean }),
    @('Installing Windows and driver updates',       { Invoke-WindowsUpdate }),
    @('Updating drivers from the laptop maker',      { Invoke-DriverUpdates }),
    @('Updating installed apps',                     { Invoke-AppUpdates }),
    @('Removing junk apps',                          { Invoke-Debloat }),
    @('Turning off unneeded startup programs',       { Invoke-StartupCleanup }),
    @('Turning off ads and background activity',     { Invoke-PrivacyBackground }),
    @('Deep cleaning junk files',                    { Invoke-DeepClean }),
    @('Tuning Windows for speed and games',          { Invoke-PerformanceTune }),
    @('Speeding up the internet connection',         { Invoke-NetworkTune }),
    @('Trimming background services and tasks',      { Invoke-ServiceTaskTune }),
    @('Extra tuning and health checks',              { Invoke-ExtraTune }),
    @('Applying advanced speed tweaks',              { Invoke-AdvancedTweaks }),
    @('Optimizing the drive',                        { Invoke-DriveOptimize }),
    @('Writing the report',                          { Write-FinalReport })
)
if ($QuickFix) {
    $quick = 'Invoke-Diagnostics','Invoke-RestorePoint','Invoke-BottleneckTest','Invoke-LiveProfiler','Invoke-RootCauseTimeline','Invoke-SystemTraces','Invoke-PersistenceAudit','Save-TUVerdict','Write-FinalReport'
    $steps = @($steps | Where-Object { $quick -contains (($_[1].ToString().Trim() -split '\s')[0]) })
}
$total = $steps.Count
for ($i = 0; $i -lt $total; $i++) {
    $name = $steps[$i][0]
    Set-TUStatus ("{0}|{1}|{2}" -f ($i + 1), $total, $name)
    $fn = ($steps[$i][1].ToString().Trim() -split '\s')[0]
    if (-not (Get-Command $fn -ErrorAction SilentlyContinue)) { Write-TU "Skipping '$name' (not included in this build)" 'DarkGray'; continue }
    Invoke-Step $name $steps[$i][1]
}

Set-KeepAwake $false
Write-TU ("All done in {0:N0} minutes." -f $runTimer.Elapsed.TotalMinutes) 'Green'
if ($TU_Errors.Count -gt 0) { Write-TU ("{0} step(s) had problems; see the report." -f $TU_Errors.Count) 'Yellow' }
try { Stop-Transcript | Out-Null } catch {}
Set-TUStatus ("DONE|{0}|{1}" -f $total, $TU_Report)

if (-not $NoReboot -and -not $CI -and -not $QuickFix) {
    & shutdown.exe /r /t 300 /c "Laptop TuneUp is finished. The laptop will restart in 5 minutes to finish the repairs. Save anything you have open." | Out-Null
}
exit 0
