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
