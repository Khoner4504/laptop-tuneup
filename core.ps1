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
