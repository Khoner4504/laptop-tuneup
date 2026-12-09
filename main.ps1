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

if (-not $NoReboot -and -not $CI) {
    & shutdown.exe /r /t 300 /c "Laptop TuneUp is finished. The laptop will restart in 5 minutes to finish the repairs. Save anything you have open." | Out-Null
}
exit 0
