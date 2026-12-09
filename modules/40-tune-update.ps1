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
