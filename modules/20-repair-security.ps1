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
