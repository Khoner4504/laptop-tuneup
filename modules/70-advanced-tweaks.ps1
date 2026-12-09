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
