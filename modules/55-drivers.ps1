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
