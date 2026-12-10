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
            $bnNew += @{ Score = 90; Title = 'Untrusted kernel driver / driver signing turned off around the time it got slow'; Explain = ('Drivers run inside the core of Windows; an unsigned or vulnerable one can stall the whole system or hide malware. Evidence: ' + (Get-TUPAShort $dEv 500)); Fix = 'Uninstall the program that installed this driver (Settings > Apps), turn test-signing off with: bcdedit /set testsigning off (admin), then reboot.'; Cost = 'Free' }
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
