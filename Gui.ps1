# ============================================================================
#  Laptop TuneUp - simple window for non-technical users
# ============================================================================
param([switch]$AutoStart, [switch]$NoReboot, [switch]$CI)
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
try { Add-Type -Namespace TU -Name Dpi -MemberDefinition '[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();'; [void][TU.Dpi]::SetProcessDPIAware() } catch {}
[System.Windows.Forms.Application]::EnableVisualStyles()

$AppDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$Worker   = Join-Path $AppDir 'TuneUp.ps1'
$Root     = Join-Path $env:ProgramData 'LaptopTuneUp'
$Status   = Join-Path $Root 'status.txt'
$LogFile  = Join-Path $Root 'log.txt'
New-Item -ItemType Directory -Path $Root -Force | Out-Null

# Only one copy at a time
$createdNew = $false
$mutex = New-Object Threading.Mutex($true, 'Global\LaptopTuneUpGui', [ref]$createdNew)
if (-not $createdNew) {
    if ($AutoStart -or $CI) { exit 2 }
    [System.Windows.Forms.MessageBox]::Show('Laptop TuneUp is already open.', 'Laptop TuneUp') | Out-Null
    exit 0
}
# A worker may still be running after its window was closed; never start a second one.
$busy = $false
try {
    $busy = [bool](Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction Stop |
        Where-Object { $_.CommandLine -and $_.CommandLine -like '*LaptopTuneUp*app*TuneUp.ps1*' })
} catch {}
if ($busy) {
    if (-not ($AutoStart -or $CI)) {
        [System.Windows.Forms.MessageBox]::Show("A tune-up is already running in the background.`r`n`r`nPlease wait for it to finish. The laptop restarts by itself when it is done.", 'Laptop TuneUp') | Out-Null
    }
    try { $mutex.ReleaseMutex() } catch {}
    exit 2
}

$green = [Drawing.Color]::FromArgb(30, 140, 70)
$fontTitle = New-Object Drawing.Font('Segoe UI', 18, [Drawing.FontStyle]::Bold)
$fontBody  = New-Object Drawing.Font('Segoe UI', 11)
$fontBig   = New-Object Drawing.Font('Segoe UI', 13, [Drawing.FontStyle]::Bold)

$form = New-Object Windows.Forms.Form
$form.Text = 'Laptop TuneUp'
$form.ClientSize = New-Object Drawing.Size(640, 460)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.BackColor = [Drawing.Color]::White
$form.AutoScaleDimensions = New-Object Drawing.SizeF(96, 96)
$form.AutoScaleMode = 'Dpi'

$title = New-Object Windows.Forms.Label
$title.Text = 'Laptop TuneUp'
$title.Font = $fontTitle
$title.ForeColor = $green
$title.SetBounds(30, 20, 580, 40)
$form.Controls.Add($title)

$body = New-Object Windows.Forms.Label
$body.Font = $fontBody
$body.SetBounds(30, 70, 580, 225)
$body.Text = "This will repair, clean and speed up this laptop.`r`n`r`n" +
             "  1.  Plug in the charger.`r`n" +
             "  2.  Save your work and close other programs.`r`n" +
             "  3.  Click the green button and leave the laptop alone.`r`n`r`n" +
             "It takes about 1 to 3 hours. When it's finished, the laptop restarts by itself and shows a short report. " +
             "A safety restore point is made first, so changes can be undone."
$form.Controls.Add($body)

$warn = New-Object Windows.Forms.Label
$warn.Font = $fontBody
$warn.ForeColor = [Drawing.Color]::FromArgb(190, 60, 0)
$warn.SetBounds(30, 298, 580, 28)
$form.Controls.Add($warn)

$progress = New-Object Windows.Forms.ProgressBar
$progress.SetBounds(30, 332, 580, 26)
$progress.Minimum = 0; $progress.Maximum = 100
$progress.Visible = $false
$form.Controls.Add($progress)

$startBtn = New-Object Windows.Forms.Button
$startBtn.Text = 'Start Tune-Up'
$startBtn.Font = $fontBig
$startBtn.BackColor = $green
$startBtn.ForeColor = [Drawing.Color]::White
$startBtn.FlatStyle = 'Flat'
$startBtn.SetBounds(30, 378, 270, 60)
$form.Controls.Add($startBtn)

$secondBtn = New-Object Windows.Forms.Button
$secondBtn.Text = 'Close'
$secondBtn.Font = $fontBody
$secondBtn.SetBounds(315, 378, 140, 60)
$form.Controls.Add($secondBtn)

$thirdBtn = New-Object Windows.Forms.Button
$thirdBtn.Font = $fontBody
$thirdBtn.SetBounds(470, 378, 140, 60)
$thirdBtn.Visible = $false
$form.Controls.Add($thirdBtn)

function Test-OnBattery {
    try { $b = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1; return ($b -and $b.BatteryStatus -ne 2) } catch { return $false }
}
if (Test-OnBattery) { $warn.Text = 'The charger is not plugged in. Please plug it in before starting.' }

$script:state = 'welcome'
$script:proc = $null
$script:started = $null
$script:reportPath = $null

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 1000

function Show-Done([string]$Report) {
    $timer.Stop()
    $script:state = 'done'
    $script:reportPath = $Report
    $progress.Value = 100
    $title.Text = 'All done!'
    $mins = [math]::Round(((Get-Date) - $script:started).TotalMinutes)
    if ($NoReboot -or $CI) {
        $body.Text = "Finished in $mins minutes.`r`n`r`nPlease restart the laptop to finish the repairs. Click 'Open report' to see what was found and fixed."
    } else {
        $body.Text = "Finished in $mins minutes.`r`n`r`nThe laptop will RESTART BY ITSELF IN 5 MINUTES to finish the repairs. Save anything you have open.`r`n`r`n" +
                     "After the restart, the report opens automatically. It explains what was found and fixed."
    }
    $warn.Text = ''
    $startBtn.Text = 'Restart now'
    $startBtn.Enabled = $true
    $secondBtn.Text = 'Open report'
    $secondBtn.Enabled = $true
    $thirdBtn.Text = 'Restart later'
    $thirdBtn.Visible = -not ($NoReboot -or $CI)
    if ($NoReboot -or $CI) { $startBtn.Text = 'Close' }
    if ($AutoStart) { $form.Close() }
}

function Show-Failed([string]$Msg) {
    $timer.Stop()
    $script:state = 'failed'
    $title.Text = 'Something went wrong'
    $body.Text = "$Msg`r`n`r`nNothing has been damaged. You can close this window and try again, or click 'Show details' and send the log to the person who gave you this tool."
    $startBtn.Text = 'Close'; $startBtn.Enabled = $true
    $secondBtn.Text = 'Show details'; $secondBtn.Enabled = $true
    if ($AutoStart) { $form.Close() }
}

$timer.Add_Tick({
    $line = $null
    try { if (Test-Path $Status) { $line = [IO.File]::ReadAllText($Status) } } catch {}
    $elapsed = (Get-Date) - $script:started
    if ($line) {
        $line = $line.Trim()
        $parts = $line.Split([char[]]'|', 3)
        if ($parts[0] -eq 'DONE')  { Show-Done $parts[2]; return }
        if ($parts[0] -eq 'ERROR') { Show-Failed $parts[2]; return }
        $n = 0; $t = 1
        if ([int]::TryParse($parts[0], [ref]$n) -and [int]::TryParse($parts[1], [ref]$t) -and $t -gt 0) {
            $progress.Value = [math]::Min(99, [int](($n - 1) * 100 / $t) + 2)
            $body.Text = "Step $n of ${t}:`r`n$($parts[2])...`r`n`r`n" +
                         "Please leave the laptop on and plugged in. Some steps (like the virus scan and updates) can take a long time - that's normal.`r`n`r`n" +
                         ("Time so far: {0}h {1:00}m" -f [int][math]::Floor($elapsed.TotalHours), $elapsed.Minutes)
        }
    }
    $exited = $false
    try { if ($script:proc -and $script:proc.HasExited) { $exited = $true } } catch {}
    if ($exited) {
        Start-Sleep -Milliseconds 800
        $last = $null; try { $last = [IO.File]::ReadAllText($Status) } catch {}
        if ($last -and $last.StartsWith('DONE')) { Show-Done ($last.Split([char[]]'|', 3)[2]) }
        elseif ($last -and $last.StartsWith('ERROR')) { Show-Failed ($last.Split([char[]]'|', 3)[2]) }
        else { Show-Failed 'The tune-up stopped before it finished.' }
        return
    }
})

function Start-TuneUp {
    $script:state = 'running'
    $script:started = Get-Date
    Remove-Item $Status -Force -ErrorAction SilentlyContinue
    $title.Text = 'Working on it...'
    $warn.Text = ''
    $progress.Visible = $true
    $progress.Value = 1
    $body.Text = "Getting ready...`r`n`r`nPlease leave the laptop on and plugged in. This window shows each step as it happens."
    $startBtn.Enabled = $false
    $startBtn.Text = 'Working...'
    $secondBtn.Text = 'Show details'
    $args2 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', ('"{0}"' -f $Worker))
    if ($NoReboot) { $args2 += '-NoReboot' }
    if ($CI) { $args2 += '-CI' }
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $script:proc = Start-Process -FilePath $ps -ArgumentList $args2 -WindowStyle Hidden -PassThru -ErrorAction Stop
    } catch { Show-Failed "Could not start: $($_.Exception.Message)"; return }
    $timer.Start()
}

function Open-Log {
    $f = $LogFile
    if ($script:state -eq 'done' -and $script:reportPath -and (Test-Path $script:reportPath)) { $f = $script:reportPath }
    if (Test-Path $f) {
        # copy so Notepad doesn't lock the live log
        $copy = Join-Path $env:TEMP ('LaptopTuneUp-' + (Split-Path $f -Leaf))
        try { Copy-Item $f $copy -Force; $f = $copy } catch {}
        Start-Process notepad.exe ('"{0}"' -f $f)
    }
}

$startBtn.Add_Click({
    switch ($script:state) {
        'welcome' { Start-TuneUp }
        'done'    { if ($NoReboot -or $CI) { $form.Close() } else { & shutdown.exe /a 2>$null; & shutdown.exe /r /t 5 | Out-Null; $form.Close() } }
        'failed'  { $form.Close() }
    }
})
$secondBtn.Add_Click({
    switch ($script:state) {
        'welcome' { $form.Close() }
        default   { Open-Log }
    }
})
$thirdBtn.Add_Click({
    & shutdown.exe /a 2>$null
    $body.Text = "OK, the automatic restart was cancelled.`r`n`r`nPlease restart the laptop yourself soon (Start > Power > Restart) to finish the repairs."
    $thirdBtn.Visible = $false
    $startBtn.Text = 'Restart now'
})
$form.Add_FormClosing({
    param($s, $e)
    if ($script:state -eq 'running' -and -not $AutoStart) {
        $r = [Windows.Forms.MessageBox]::Show("The tune-up is still working.`r`n`r`nIf you close this window it will keep working in the background, and the laptop will restart by itself when it's done.`r`n`r`nClose the window anyway?", 'Laptop TuneUp', 'YesNo', 'Warning')
        if ($r -ne 'Yes') { $e.Cancel = $true }
    }
})
if ($AutoStart) { $form.Add_Shown({ Start-TuneUp }) }

[void]$form.ShowDialog()
$timer.Stop()
$rc = 0
if ($AutoStart) {
    if ($script:proc) { try { $script:proc.WaitForExit() } catch {} }
    if ($script:state -ne 'done') { $rc = 2 }
}
try { $mutex.ReleaseMutex() } catch {}
exit $rc
