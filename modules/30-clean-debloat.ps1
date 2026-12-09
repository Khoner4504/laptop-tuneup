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
