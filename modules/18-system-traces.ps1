# ============================================================================
#  18-system-traces: forensic traces from Windows' OWN records and tracers
#   1. SRUM (System Resource Usage Monitor) 30+ day per-app CPU history
#   2. powercfg /energy trace (timer resolution, CPU power management, USB...)
#   3. Kernel trace with WPR + tracerpt summary (best effort)
#   4. Windows Memory Diagnostic result history
#   5. Drive response time under light load
#  Defines: Invoke-SystemTraces (call after Invoke-RootCauseTimeline), Get-SystemTracesReportText
#  Output: $TU_Info.SystemTracesText, proven entries prepended to $TU_Info.Bottlenecks,
#          evidence in $TU_Root (evidence-srum.csv, evidence-energy.txt, traces\*)
# ============================================================================

function ConvertTo-TUStAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[^\x09\x0A\x0D\x20-\x7E]', '?')
}

function Get-TUStShort([string]$Text, [int]$Max = 110) {
    $t = (ConvertTo-TUStAscii $Text) -replace '\s+', ' '
    $t = $t.Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max - 3) + '...' }
    return $t
}

function Get-TUStMedian($Values) {
    $arr = @($Values | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ } | Sort-Object)
    if ($arr.Count -eq 0) { return 0.0 }
    $mid = [int][math]::Floor($arr.Count / 2)
    if ($arr.Count % 2 -eq 1) { return [double]$arr[$mid] }
    return ([double]$arr[$mid - 1] + [double]$arr[$mid]) / 2.0
}

# 1234567 -> '1.2M'
function Format-TUStNum([double]$Value) {
    $abs = [math]::Abs($Value)
    if ($abs -ge 1e12) { return ('{0:N1}T' -f ($Value / 1e12)) }
    if ($abs -ge 1e9)  { return ('{0:N1}G' -f ($Value / 1e9)) }
    if ($abs -ge 1e6)  { return ('{0:N1}M' -f ($Value / 1e6)) }
    if ($abs -ge 1e3)  { return ('{0:N1}K' -f ($Value / 1e3)) }
    return ('{0:N0}' -f $Value)
}

# ASCII sparkline: one character per value, scaled to the series maximum.
function Format-TUStSpark($Values) {
    $chars = '_.:-=+*#%@'
    $arr = @($Values | ForEach-Object { [double]$_ })
    $mx = 0.0; foreach ($v in $arr) { if ($v -gt $mx) { $mx = $v } }
    $sb = New-Object System.Text.StringBuilder
    foreach ($v in $arr) {
        $idx = 0
        if ($mx -gt 0) { $idx = [int][math]::Round(($v / $mx) * 9) }
        if ($idx -lt 0) { $idx = 0 }; if ($idx -gt 9) { $idx = 9 }
        [void]$sb.Append($chars[$idx])
    }
    return $sb.ToString()
}

function ConvertTo-TUStDouble([string]$Text) {
    $d = 0.0
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $t = $Text.Trim().Trim('"')
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::CurrentCulture, [ref]$d)) { return $d }
    return $null
}

# Split one CSV line (handles quoted fields with commas and doubled quotes).
function Split-TUStCsvLine([string]$Line) {
    if ($Line.IndexOf('"') -lt 0) { return $Line.Split(',') }
    $out = New-Object System.Collections.Generic.List[string]
    $sb = New-Object System.Text.StringBuilder
    $inQ = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $c = $Line[$i]
        if ($inQ) {
            if ($c -eq '"') {
                if ($i + 1 -lt $Line.Length -and $Line[$i + 1] -eq '"') { [void]$sb.Append('"'); $i++ } else { $inQ = $false }
            } else { [void]$sb.Append($c) }
        } else {
            if ($c -eq '"') { $inQ = $true }
            elseif ($c -eq ',') { $out.Add($sb.ToString()); [void]$sb.Clear() }
            else { [void]$sb.Append($c) }
        }
    }
    $out.Add($sb.ToString())
    return $out.ToArray()
}

# Run an external tool hidden with a timeout (seconds) and capture its output.
function Invoke-TUStExe([string]$File, [string]$ArgList, [int]$TimeoutSec = 180) {
    if ($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0 -and $TimeoutSec -gt ($Global:TU_MaxTimeoutMin * 60)) { $TimeoutSec = [int]($Global:TU_MaxTimeoutMin * 60) }
    $res = [pscustomobject]@{ Code = -1; Out = ''; TimedOut = $false; Error = '' }
    $outF = $null; $errF = $null
    try {
        $outF = [IO.Path]::GetTempFileName(); $errF = [IO.Path]::GetTempFileName()
        Write-TU "Running: $File $ArgList" 'DarkGray'
        $proc = Start-Process -FilePath $File -ArgumentList $ArgList -WindowStyle Hidden -PassThru -RedirectStandardOutput $outF -RedirectStandardError $errF -ErrorAction Stop
        $null = $proc.Handle
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch {}
            $res.TimedOut = $true
            Write-TU "$File took longer than $TimeoutSec s and was stopped." 'Yellow'
        } else {
            $proc.WaitForExit()
            $res.Code = $proc.ExitCode
        }
    } catch { $res.Error = $_.Exception.Message }
    try {
        $o1 = ''; $o2 = ''
        if ($outF -and (Test-Path -LiteralPath $outF)) { $o1 = [string](Get-Content -LiteralPath $outF -Raw -ErrorAction SilentlyContinue) }
        if ($errF -and (Test-Path -LiteralPath $errF)) { $o2 = [string](Get-Content -LiteralPath $errF -Raw -ErrorAction SilentlyContinue) }
        $res.Out = (ConvertTo-TUStAscii (($o1 + ' ' + $o2).Trim()))
    } catch {}
    foreach ($tf in @($outF, $errF)) { if ($tf) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue } }
    return $res
}

# '\Device\HarddiskVolume3\Program Files\x.exe' -> 'C:\Program Files\x.exe' (best effort).
function Resolve-TUStDevicePath([string]$Path) {
    if (-not $Path) { return '' }
    $p = $Path.Trim()
    if ($p -match '^[A-Za-z]:\\') { return $p }
    if ($p -match '^(?i)\\Device\\HarddiskVolume\d+(\\.*)$') {
        $rest = $Matches[1]
        foreach ($dl in @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
            try {
                $cand = $dl.Name + ':' + $rest
                if (Test-Path -LiteralPath $cand -ErrorAction SilentlyContinue) { return $cand }
            } catch {}
        }
        return ($env:SystemDrive + $rest)
    }
    if ($p -match '^(?i)\\\?\?\\([A-Za-z]:\\.*)$') { return $Matches[1] }
    return $p
}

# Display name of a SRUM AppId (path, package name or '!!exe!date!...' form).
function Get-TUStAppName([string]$AppId) {
    if (-not $AppId) { return '(unknown)' }
    $a = $AppId.Trim()
    if ($a -match '^!!([^!]+)!') { return $Matches[1] }
    if ($a -match '[\\/]([^\\/]+)$') { return $Matches[1] }
    return $a
}

function Get-TUStSig([string]$Path) {
    $info = [pscustomobject]@{ Exists = $false; Status = 'file not found'; Signer = ''; Company = '' }
    if (-not $Path -or $Path -notmatch '^[A-Za-z]:\\') { $info.Status = 'not a file path'; return $info }
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue)) { return $info }
        $info.Exists = $true
        try { $info.Company = [string](Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo.CompanyName } catch {}
        $sg = Get-AuthenticodeSignature -FilePath $Path -ErrorAction Stop
        $info.Status = [string]$sg.Status
        if ($sg.SignerCertificate) {
            $sub = [string]$sg.SignerCertificate.Subject
            if ($sub -match 'CN="?([^",]+)') { $info.Signer = $Matches[1] } else { $info.Signer = $sub }
        }
    } catch { $info.Status = 'could not check' }
    return $info
}

# False for Microsoft / Windows / drivers / OEM utilities / security software / games.
function Test-TUStSafeToTouch([string]$Name, [string]$Path, [string]$Signer = '', [string]$Company = '') {
    $txt = ("$Name $Path $Signer $Company").ToLower()
    if ($txt -match '\.sys\b|\\drivers\\|\\driverstore\\') { return $false }
    if ($Path -and $Path -match '^(?i)[a-z]:\\windows\\') { return $false }
    $protect = 'microsoft|windows|defender|onedrive|edge|xbox|gaming ?services|gameinput|minecraft|java|explorer|svchost|dwm|' +
        'realtek|intel|nvidia|geforce|amd|radeon|advanced micro|synaptics|elan|alps|dolby|conexant|waves|maxx|nahimic|sound|audio|' +
        'killer|qualcomm|atheros|broadcom|mediatek|wlan|wifi|wi-fi|bluetooth|ethernet|network|storage|\brst\b|optane|nvme|' +
        'touchpad|keyboard|mouse|logitech|\bhid\b|wacom|display|graphics|camera|' +
        'norton|symantec|gen digital|mcafee|avast|avg|bitdefender|kaspersky|eset|malwarebytes|sophos|trend ?micro|webroot|avira|panda|' +
        'f-secure|crowdstrike|sentinel|antivirus|anti-virus|firewall|vpn|tuneup|laptoptuneup|' +
        'hp |hp inc|hewlett|dell|lenovo|asus|asustek|acer|msi |micro-star|samsung|toshiba|dynabook|vaio|huawei|razer|alienware|armoury|myasus|vantage|smartbyte|power|battery|thermal'
    if ($txt -match $protect) { return $false }
    if ($Path -and (Test-Path -LiteralPath $Path -PathType Leaf -ErrorAction SilentlyContinue)) {
        try {
            $vi = (Get-Item -LiteralPath $Path -ErrorAction Stop).VersionInfo
            if (("$($vi.CompanyName) $($vi.ProductName)") -match ('(?i)' + $protect)) { return $false }
        } catch {}
    }
    return $true
}

function Get-TUStExeBase([string]$Cmd) {
    if (-not $Cmd) { return '' }
    $c = $Cmd.Trim()
    if ($c -match '^"([^"]+)"') { $c = $Matches[1] }
    elseif ($c -match '^(.+?\.exe)\b') { $c = $Matches[1] }
    try { return ([IO.Path]::GetFileName($c)).ToLowerInvariant() } catch { return '' }
}

# Disable (Task-Manager style) every enabled startup entry that launches $ExeBase. Returns messages.
function Disable-TUStStartupFor([string]$ExeBase, [string]$Reason) {
    $msgs = New-Object System.Collections.Generic.List[string]
    if (-not $ExeBase -or $ExeBase.Length -lt 3) { return $msgs }
    $sa = 'Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
    $offBytes = [byte[]](3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    $items = @()
    foreach ($src in @(
        @{ Run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKCU:\$sa\Run"; Bk = "HKCU\$sa" },
        @{ Run = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run"; Bk = "HKLM\$sa" },
        @{ Run = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Appr = "HKLM:\$sa\Run32"; Bk = "HKLM\$sa" })) {
        try { $key = Get-Item -LiteralPath $src.Run -ErrorAction Stop } catch { continue }
        foreach ($vn in $key.GetValueNames()) {
            if (-not $vn) { continue }
            $cmd = [string]$key.GetValue($vn)
            $items += [pscustomobject]@{ Name = $vn; Cmd = $cmd; Exe = (Get-TUStExeBase $cmd); Appr = $src.Appr; Bk = $src.Bk }
        }
    }
    $shell = $null; try { $shell = New-Object -ComObject WScript.Shell } catch {}
    foreach ($f in @(@{ Dir = [Environment]::GetFolderPath('Startup'); Appr = "HKCU:\$sa\StartupFolder"; Bk = "HKCU\$sa" },
                     @{ Dir = [Environment]::GetFolderPath('CommonStartup'); Appr = "HKLM:\$sa\StartupFolder"; Bk = "HKLM\$sa" })) {
        if (-not $f.Dir -or -not (Test-Path -LiteralPath $f.Dir)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $f.Dir -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' })) {
            $tgt = $file.FullName
            if ($shell -and $file.Extension -eq '.lnk') { try { $tgt = $shell.CreateShortcut($file.FullName).TargetPath } catch {} }
            $items += [pscustomobject]@{ Name = $file.Name; Cmd = $tgt; Exe = (Get-TUStExeBase $tgt); Appr = $f.Appr; Bk = $f.Bk }
        }
    }
    foreach ($si in @($items | Where-Object { $_.Exe -eq $ExeBase.ToLowerInvariant() })) {
        try {
            $enabled = $true
            try { $cur = (Get-ItemProperty -Path $si.Appr -Name $si.Name -ErrorAction Stop).($si.Name); if ($cur -is [byte[]] -and $cur.Length -gt 0 -and ($cur[0] -band 1)) { $enabled = $false } } catch {}
            if (-not $enabled) { $msgs.Add("startup entry '$($si.Name)' was already disabled"); continue }
            Backup-RegKey $si.Bk
            Set-Reg $si.Appr $si.Name $offBytes 'Binary'
            $m1 = "Stopped '$($si.Name)' from starting with Windows ($Reason)."
            Add-Action $m1
            Add-Undo "To turn '$($si.Name)' back on at start-up: Task Manager > Startup apps > right-click '$($si.Name)' > Enable (registry backup of $($si.Bk) is in $TU_Backup)."
            $msgs.Add($m1)
        } catch { $msgs.Add("could not disable startup entry '$($si.Name)': $($_.Exception.Message)") }
    }
    return $msgs
}

function Format-TUStKV($Entry, [int]$Max = 10, [string]$Sep = '; ') {
    if (-not $Entry -or -not $Entry.KV) { return '' }
    $parts = @()
    foreach ($k in @($Entry.KV.Keys | Select-Object -First $Max)) { $parts += ([string]$k + '=' + [string]$Entry.KV[$k]) }
    return ($parts -join $Sep)
}

function Get-TUStHtmlText([string]$Html) {
    if (-not $Html) { return '' }
    $t = $Html -replace '(?s)<[^>]+>', ' '
    try { $t = [System.Net.WebUtility]::HtmlDecode($t) } catch {}
    return (($t -replace '\s+', ' ').Trim())
}

# Read random system files for $Seconds while sampling the physical-disk counters.
function Measure-TUStDriveLatency([int]$Seconds) {
    $r = [pscustomobject]@{ Reads = 0; Unbuffered = 0; MedianMs = $null; P95Ms = $null; MaxMs = $null
                            CounterReadMs = $null; CounterWriteMs = $null; CounterReads = 0; MaxQueue = $null; AvgQueue = $null; Note = '' }
    $files = @()
    try {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $env:windir 'System32') -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 65536 })
        $more = @(Get-ChildItem -LiteralPath (Join-Path $env:windir 'SysWOW64') -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Length -gt 65536 })
        $files = @($files + $more | Get-Random -Count 600)
    } catch {}
    if ($files.Count -eq 0) { $r.Note = 'no test files found'; return $r }
    $raw0 = $null; $raw1 = $null
    try { $raw0 = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -ErrorAction Stop | Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1 } catch {}
    $lat = New-Object System.Collections.Generic.List[double]
    $queues = New-Object System.Collections.Generic.List[double]
    $buf = New-Object byte[] 65536
    $until = (Get-Date).AddSeconds($Seconds)
    $nextSample = Get-Date
    $fi = 0
    while ((Get-Date) -lt $until) {
        if ((Get-Date) -ge $nextSample) {
            try {
                $q = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -ErrorAction Stop | Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1
                if ($q) { $queues.Add([double]$q.CurrentDiskQueueLength) }
            } catch {}
            $nextSample = (Get-Date).AddSeconds(2)
        }
        if ($fi -ge $files.Count) { Start-Sleep -Milliseconds 200; continue }
        $path = $files[$fi].FullName; $fi++
        $fs = $null
        $tm = [Diagnostics.Stopwatch]::StartNew()
        $ok = $false; $unbuf = $false
        try {
            # 0x20000000 = FILE_FLAG_NO_BUFFERING: bypass the RAM cache so we time the drive itself.
            $fs = New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 1, ([Enum]::ToObject([IO.FileOptions], 0x20000000)))
            [void]$fs.Read($buf, 0, 65536); $ok = $true; $unbuf = $true
        } catch {
            try { if ($fs) { $fs.Dispose() } } catch {}
            $fs = $null
            try {
                $tm.Reset(); $tm.Start()
                $fs = New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 4096)
                [void]$fs.Read($buf, 0, 65536); $ok = $true
            } catch {}
        } finally { try { if ($fs) { $fs.Dispose() } } catch {} }
        $tm.Stop()
        if ($ok) { $lat.Add($tm.Elapsed.TotalMilliseconds); $r.Reads++; if ($unbuf) { $r.Unbuffered++ } }
    }
    try { $raw1 = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -ErrorAction Stop | Where-Object { $_.Name -eq '_Total' } | Select-Object -First 1 } catch {}
    if ($lat.Count -gt 0) {
        $sorted = @($lat | Sort-Object)
        $r.MedianMs = [math]::Round((Get-TUStMedian $sorted), 2)
        $r.P95Ms = [math]::Round([double]$sorted[[int][math]::Min($sorted.Count - 1, [math]::Floor($sorted.Count * 0.95))], 2)
        $r.MaxMs = [math]::Round([double]$sorted[$sorted.Count - 1], 1)
    }
    if ($queues.Count -gt 0) {
        $r.MaxQueue = ($queues | Measure-Object -Maximum).Maximum
        $r.AvgQueue = [math]::Round(($queues | Measure-Object -Average).Average, 2)
    }
    try {
        if ($raw0 -and $raw1) {
            $freq = [double]$raw1.Frequency_PerfTime
            $dRb = [double]$raw1.AvgDisksecPerRead_Base - [double]$raw0.AvgDisksecPerRead_Base
            $dRt = [double]$raw1.AvgDisksecPerRead - [double]$raw0.AvgDisksecPerRead
            if ($dRt -lt 0) { $dRt += 4294967296.0 }
            if ($freq -gt 0 -and $dRb -gt 0) { $r.CounterReadMs = [math]::Round(($dRt / $freq) / $dRb * 1000, 2); $r.CounterReads = [int]$dRb }
            $dWb = [double]$raw1.AvgDisksecPerWrite_Base - [double]$raw0.AvgDisksecPerWrite_Base
            $dWt = [double]$raw1.AvgDisksecPerWrite - [double]$raw0.AvgDisksecPerWrite
            if ($dWt -lt 0) { $dWt += 4294967296.0 }
            if ($freq -gt 0 -and $dWb -gt 0) { $r.CounterWriteMs = [math]::Round(($dWt / $freq) / $dWb * 1000, 2) }
        } else { $r.Note = 'disk performance counters not available' }
    } catch { $r.Note = 'could not read disk counters: ' + $_.Exception.Message }
    return $r
}

function Invoke-SystemTraces {
    $swAll = [Diagnostics.Stopwatch]::StartNew()
    $short = [bool]($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0)
    $L = New-Object System.Collections.Generic.List[string]
    $newBn = New-Object System.Collections.Generic.List[object]
    $fixedList = New-Object System.Collections.Generic.List[string]
    function _stbn([int]$Score, [string]$Title, [string]$Explain, [string]$Fix, [string]$Cost) {
        $newBn.Add(@{ Score = $Score; Title = $Title; Explain = $Explain; Fix = $Fix; Cost = $Cost })
    }
    $traceDir = Join-Path $TU_Root 'traces'
    try { New-Item -ItemType Directory -Path $traceDir -Force | Out-Null } catch {}
    $sys32 = Join-Path $env:windir 'System32'
    $powercfg = Join-Path $sys32 'powercfg.exe'
    Write-TU 'Reading Windows'' own records and running short system traces (about 3-4 minutes)...' 'Cyan'

    # ==================================================================
    # 1. SRUM per-app history
    # ==================================================================
    $L.Add('APP USAGE HISTORY (last 30+ days, from Windows'' own records)')
    $L.Add('-------------------------------------------------------------')
    $srumJumps = @()
    try {
        $rawCsv = Join-Path $traceDir 'srum-raw.csv'
        $rawXml = Join-Path $traceDir 'srum-raw.xml'
        foreach ($old in @($rawCsv, $rawXml)) { Remove-Item -LiteralPath $old -Force -ErrorAction SilentlyContinue }
        $dps = $null; try { $dps = Get-Service -Name DPS -ErrorAction Stop } catch {}
        $srumTimeout = 180
        $got = $null; $lastOut = ''
        foreach ($try in @(@{ A = "/srumutil /output `"$rawCsv`" /csv"; F = $rawCsv; X = $false },
                           @{ A = "/srumutil /csv /output `"$rawCsv`""; F = $rawCsv; X = $false },
                           @{ A = "/srumutil /output `"$rawXml`" /xml"; F = $rawXml; X = $true })) {
            if ($swAll.Elapsed.TotalSeconds -gt 200) { break }
            $rr = Invoke-TUStExe $powercfg $try.A $srumTimeout
            $lastOut = $rr.Out; if ($rr.Error) { $lastOut = $rr.Error }
            if ($rr.TimedOut) { $lastOut = "powercfg /srumutil did not finish within $srumTimeout s"; break }
            if ((Test-Path -LiteralPath $try.F) -and (Get-Item -LiteralPath $try.F).Length -gt 0) { $got = $try; break }
        }
        if (-not $got) {
            $why = 'powercfg /srumutil produced no file'
            if ($lastOut) { $why += ' (' + (Get-TUStShort $lastOut 140) + ')' }
            if ($dps -and $dps.Status -ne 'Running') { $why += "; the Diagnostic Policy Service (DPS), which records this history, is $($dps.Status) / $($dps.StartType)" }
            $L.Add('  Could not run because ' + $why + '.')
        } else {
            $fileMB = [math]::Round((Get-Item -LiteralPath $got.F).Length / 1MB, 1)
            $parseBudget = 70; if ($short) { $parseBudget = 25 }
            $swParse = [Diagnostics.Stopwatch]::StartNew()
            $agg = @{}; $firstSeen = @{}; $weekDays = @{}; $tsCache = @{}
            $rows = 0; $partial = $false; $metricName = ''; $fgName = ''
            $minDt = [datetime]::MaxValue; $maxDt = [datetime]::MinValue
            $addRow = {
                param([string]$App, [datetime]$Dt, [double]$Val)
                $dd = $Dt.Date
                $wk = $dd.AddDays( - ((([int]$dd.DayOfWeek) + 6) % 7)).ToString('yyyy-MM-dd')
                if (-not $weekDays.ContainsKey($wk)) { $weekDays[$wk] = @{} }
                $weekDays[$wk][$dd.ToString('yyyy-MM-dd')] = $true
                if (-not $agg.ContainsKey($App)) { $agg[$App] = @{} }
                $h = $agg[$App]
                if ($h.ContainsKey($wk)) { $h[$wk] = $h[$wk] + $Val } else { $h[$wk] = $Val }
                if (-not $firstSeen.ContainsKey($App) -or $Dt -lt $firstSeen[$App]) { $firstSeen[$App] = $Dt }
            }
            $parseTs = {
                param([string]$S)
                $s2 = $S.Trim().Trim('"')
                if ($tsCache.ContainsKey($s2)) { return $tsCache[$s2] }
                $dt = $null; $tmp = [datetime]::MinValue
                if ([datetime]::TryParse($s2, [Globalization.CultureInfo]::CurrentCulture, [Globalization.DateTimeStyles]::None, [ref]$tmp)) { $dt = $tmp }
                elseif ([datetime]::TryParse($s2, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$tmp)) { $dt = $tmp }
                else {
                    $n = 0L
                    if ([long]::TryParse($s2, [ref]$n) -and $n -gt 100000000000000000) { try { $dt = [datetime]::FromFileTime($n) } catch {} }
                }
                $tsCache[$s2] = $dt
                return $dt
            }
            if (-not $got.X) {
                $sr = New-Object IO.StreamReader($got.F, $true)
                try {
                    $hdr = $null
                    for ($hi = 0; $hi -lt 50; $hi++) { $ln = $sr.ReadLine(); if ($null -eq $ln) { break }; if ($ln -match '(?i)appid|app id|application') { $hdr = $ln; break } }
                    if (-not $hdr) { throw 'the exported file has no recognisable header row (no AppId column)' }
                    $cols = @(Split-TUStCsvLine $hdr | ForEach-Object { ([string]$_).Trim().Trim('"') })
                    $iApp = -1; $iTs = -1; $iMet = -1; $iFg = -1
                    for ($ci = 0; $ci -lt $cols.Count; $ci++) {
                        $cn = $cols[$ci]
                        if ($iApp -lt 0 -and $cn -match '(?i)^app ?id$') { $iApp = $ci }
                        if ($iTs -lt 0 -and $cn -match '(?i)timestamp|^time$|^date') { $iTs = $ci }
                    }
                    if ($iApp -lt 0) { for ($ci = 0; $ci -lt $cols.Count; $ci++) { if ($cols[$ci] -match '(?i)app') { $iApp = $ci; break } } }
                    foreach ($pat in @('(?i)background.*cycle|cycle.*background', '(?i)background.*(cpu|energy)', '(?i)cpu.*energy|energy.*cpu', '(?i)cycle', '(?i)cpu.*time', '(?i)total.*energy')) {
                        if ($iMet -ge 0) { break }
                        for ($ci = 0; $ci -lt $cols.Count; $ci++) { if ($cols[$ci] -match $pat -and $cols[$ci] -notmatch '(?i)foreground') { $iMet = $ci; break } }
                    }
                    for ($ci = 0; $ci -lt $cols.Count; $ci++) { if ($cols[$ci] -match '(?i)foreground.*(cycle|cpu|energy)') { $iFg = $ci; break } }
                    if ($iApp -lt 0 -or $iTs -lt 0 -or $iMet -lt 0) { throw ('could not find AppId/TimeStamp/CPU columns; columns are: ' + (Get-TUStShort ($cols -join ', ') 200)) }
                    $metricName = $cols[$iMet]; if ($iFg -ge 0) { $fgName = $cols[$iFg] }
                    while ($true) {
                        $ln = $sr.ReadLine()
                        if ($null -eq $ln) { break }
                        if ($swParse.Elapsed.TotalSeconds -gt $parseBudget) { $partial = $true; break }
                        if ($ln.Length -lt 5) { continue }
                        $fl = Split-TUStCsvLine $ln
                        if ($fl.Count -le [math]::Max($iMet, [math]::Max($iApp, $iTs))) { continue }
                        $val = ConvertTo-TUStDouble $fl[$iMet]
                        if ($null -eq $val -or $val -le 0) { continue }
                        $dt = & $parseTs $fl[$iTs]
                        if ($null -eq $dt) { continue }
                        $app = ([string]$fl[$iApp]).Trim().Trim('"')
                        if (-not $app) { continue }
                        & $addRow $app $dt $val
                        if ($dt -lt $minDt) { $minDt = $dt }; if ($dt -gt $maxDt) { $maxDt = $dt }
                        $rows++
                    }
                } finally { $sr.Dispose() }
            } else {
                # XML fallback: rows are elements whose attributes include an AppId
                $xr = [System.Xml.XmlReader]::Create($got.F)
                try {
                    while ($xr.Read()) {
                        if ($swParse.Elapsed.TotalSeconds -gt $parseBudget) { $partial = $true; break }
                        if ($xr.NodeType -ne [System.Xml.XmlNodeType]::Element -or -not $xr.HasAttributes) { continue }
                        $at = @{}
                        while ($xr.MoveToNextAttribute()) { $at[$xr.Name] = $xr.Value }
                        [void]$xr.MoveToElement()
                        $ka = @($at.Keys | Where-Object { $_ -match '(?i)^app ?id$' }) | Select-Object -First 1
                        $kTs = @($at.Keys | Where-Object { $_ -match '(?i)timestamp' }) | Select-Object -First 1
                        if (-not $ka -or -not $kTs) { continue }
                        if (-not $metricName) {
                            foreach ($pat in @('(?i)background.*cycle', '(?i)background.*(cpu|energy)', '(?i)cpu.*energy', '(?i)cycle', '(?i)total.*energy')) {
                                $km = @($at.Keys | Where-Object { $_ -match $pat -and $_ -notmatch '(?i)foreground' }) | Select-Object -First 1
                                if ($km) { $metricName = $km; break }
                            }
                            if (-not $metricName) { continue }
                        }
                        $val = ConvertTo-TUStDouble ([string]$at[$metricName])
                        if ($null -eq $val -or $val -le 0) { continue }
                        $dt = & $parseTs ([string]$at[$kTs])
                        if ($null -eq $dt) { continue }
                        & $addRow ([string]$at[$ka]) $dt $val
                        if ($dt -lt $minDt) { $minDt = $dt }; if ($dt -gt $maxDt) { $maxDt = $dt }
                        $rows++
                    }
                } finally { $xr.Close() }
            }

            if ($rows -eq 0) {
                $why = 'Windows'' usage history is empty'
                if ($dps -and $dps.Status -ne 'Running') { $why += " - the Diagnostic Policy Service (DPS) that records it is $($dps.Status), so Windows has not been keeping this history" }
                elseif ($metricName) { $why += " (no non-zero '$metricName' values)" }
                $L.Add("  $why. Export was $fileMB MB.")
            } else {
                $weeks = @($weekDays.Keys | Sort-Object)
                $nW = $weeks.Count
                # normalise partial weeks (first/last) to a 7-day rate
                $series = @{}
                foreach ($app in @($agg.Keys)) {
                    $vals = New-Object double[] $nW
                    for ($wi = 0; $wi -lt $nW; $wi++) {
                        $wk = $weeks[$wi]
                        if ($agg[$app].ContainsKey($wk)) {
                            $days = [math]::Max(1, $weekDays[$wk].Count)
                            $vals[$wi] = $agg[$app][$wk] / $days * 7.0
                        }
                    }
                    $series[$app] = $vals
                }
                $nRecent = 4; if ($nW -lt 6) { $nRecent = [int][math]::Floor($nW / 2) }
                $totals = @{}; $recentTot = @{}
                foreach ($app in $series.Keys) {
                    $s = 0.0; $sr2 = 0.0
                    for ($wi = 0; $wi -lt $nW; $wi++) { $s += $series[$app][$wi]; if ($wi -ge $nW - $nRecent) { $sr2 += $series[$app][$wi] } }
                    $totals[$app] = $s; $recentTot[$app] = $sr2
                }
                $allWeekly = @(); for ($wi = 0; $wi -lt $nW; $wi++) { $sw2 = 0.0; foreach ($app in $series.Keys) { $sw2 += $series[$app][$wi] }; $allWeekly += $sw2 }
                $allRecentMed = Get-TUStMedian @($allWeekly | Select-Object -Last ([math]::Max(1, $nRecent)))
                $top5Recent = @($recentTot.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 5 | ForEach-Object { $_.Key })
                $generic = '^(?i)(svchost\.exe|system|idle|registry|memory compression|services\.exe|lsass\.exe|csrss\.exe|wininit\.exe|smss\.exe|dwm\.exe|explorer\.exe|searchindexer\.exe|wmiprvse\.exe|runtimebroker\.exe|taskhostw\.exe|backgroundtaskhost\.exe|audiodg\.exe|conhost\.exe|powershell\.exe|tiworker\.exe|trustedinstaller\.exe)$'
                $span = '{0} to {1}' -f $minDt.ToString('yyyy-MM-dd'), $maxDt.ToString('yyyy-MM-dd')
                $L.Add(("  Source: powercfg /srumutil, {0} records, {1} apps, {2} weeks ({3}). Measure: '{4}' (normalised per 7 days)." -f $rows, $agg.Count, $nW, $span, $metricName))
                if ($partial) { $L.Add("  NOTE: the export ($fileMB MB) was too big to read fully in the time allowed; figures cover the part that was read.") }
                if (($maxDt - $minDt).TotalDays -lt 45) { $L.Add('  NOTE: Windows only keeps about 30-60 days. If the slowdown started before ' + $minDt.ToString('yyyy-MM-dd') + ', the jump itself is older than these records - then the top list below is what matters.') }
                $weekHdr = @($weeks | ForEach-Object { ([datetime]$_).ToString('MM/dd') }) -join ' '
                $L.Add("  Weeks (Monday): $weekHdr")

                # sharp rises
                $cand = @()
                if ($nRecent -ge 1 -and $nW - $nRecent -ge 1) {
                    foreach ($app in $series.Keys) {
                        $vals = $series[$app]
                        $early = @(); for ($wi = 0; $wi -lt $nW - $nRecent; $wi++) { $early += $vals[$wi] }
                        $late = @(); for ($wi = $nW - $nRecent; $wi -lt $nW; $wi++) { $late += $vals[$wi] }
                        $medE = Get-TUStMedian $early; $medR = Get-TUStMedian $late
                        $share = 0.0; if ($allRecentMed -gt 0) { $share = $medR / $allRecentMed }
                        $isNew = ($firstSeen[$app] -gt $minDt.AddDays(7)) -and ($top5Recent -contains $app)
                        $isJump = ($medR -gt 3 * [math]::Max($medE, 1e-9)) -and $share -ge 0.02
                        if ($isJump -or $isNew) {
                            $jw = ''
                            for ($wi = 0; $wi -lt $nW; $wi++) { if ($vals[$wi] -gt 3 * [math]::Max($medE, 1e-9) -and ($allRecentMed -le 0 -or $vals[$wi] / $allRecentMed -ge 0.02)) { $jw = $weeks[$wi]; break } }
                            $ratio = 0.0; if ($medE -gt 0) { $ratio = $medR / $medE }
                            $cand += [pscustomobject]@{ App = $app; MedE = $medE; MedR = $medR; Share = $share; New = $isNew; JumpWeek = $jw; Ratio = $ratio }
                        }
                    }
                } else { $L.Add('  Not enough weeks of history to compare "before" and "after".') }
                $cand = @($cand | Sort-Object Share -Descending | Select-Object -First 6)
                $L.Add('')
                if ($cand.Count -eq 0) { $L.Add('  No app sharply increased its CPU use in this period (every app''s recent weeks are within 3x of its earlier weeks).') }
                else { $L.Add('  APPS WHOSE CPU USE JUMPED (recent weeks vs earlier weeks):') }
                foreach ($c in $cand) {
                    $nm = Get-TUStAppName $c.App
                    $path = Resolve-TUStDevicePath $c.App
                    $sig = Get-TUStSig $path
                    $inst = 'still installed'; if (-not $sig.Exists) { $inst = 'file not found now (uninstalled, moved, or a packaged/system app)' }
                    $sigTxt = $sig.Status; if ($sig.Signer) { $sigTxt += ' (' + $sig.Signer + ')' }
                    $why = ''
                    if ($c.New -and $c.MedE -le 0) { $why = 'NEW in this period and now a top-5 CPU user' }
                    elseif ($c.Ratio -gt 0) { $why = ('{0:N1}x more per week than before' -f $c.Ratio) }
                    else { $why = 'went from almost nothing to a large share' }
                    $vals = $series[$c.App]
                    $L.Add(('  * {0}: {1}; {2:N0}% of all recorded CPU in recent weeks.' -f (Get-TUStShort $nm 50), $why, ($c.Share * 100)))
                    $L.Add('      path: ' + (Get-TUStShort $path 110))
                    $L.Add(('      first seen {0}; jump week {1}; {2}; signature {3}' -f $firstSeen[$c.App].ToString('yyyy-MM-dd'), $(if ($c.JumpWeek) { $c.JumpWeek } else { 'n/a' }), $inst, $sigTxt))
                    $L.Add('      trend [' + (Format-TUStSpark $vals) + '] ' + ((@($vals | ForEach-Object { Format-TUStNum $_ })) -join ' '))
                    $srumJumps += [pscustomobject]@{ App = $c.App; Name = $nm; Path = $path; Sig = $sig; Why = $why; Share = $c.Share; JumpWeek = $c.JumpWeek; First = $firstSeen[$c.App]; Trend = ((@($vals | ForEach-Object { Format-TUStNum $_ })) -join ' ') }
                }
                $L.Add('')
                $L.Add("  TOP 10 CPU USERS OVER THE WHOLE PERIOD ($metricName):")
                $grand = 0.0; foreach ($v in $totals.Values) { $grand += $v }
                foreach ($kv in @($totals.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 10)) {
                    $pct = 0.0; if ($grand -gt 0) { $pct = $kv.Value / $grand * 100 }
                    $L.Add(('   {0,5:N1}%  [{1}]  {2}' -f $pct, (Format-TUStSpark $series[$kv.Key]), (Get-TUStShort (Resolve-TUStDevicePath $kv.Key) 80)))
                }
                if ($fgName) { $L.Add("  (A separate foreground column '$fgName' exists; the figures above exclude it where possible.)") }

                # evidence CSV: top 25 + flagged apps, per week
                try {
                    $evApps = @(@($totals.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 25 | ForEach-Object { $_.Key }) + @($cand | ForEach-Object { $_.App }) | Select-Object -Unique)
                    $evRows = New-Object System.Collections.Generic.List[object]
                    foreach ($app in $evApps) {
                        $flag = ''; if (@($cand | Where-Object { $_.App -eq $app }).Count -gt 0) { $flag = 'JUMPED' }
                        for ($wi = 0; $wi -lt $nW; $wi++) {
                            $evRows.Add([pscustomobject]@{ App = (ConvertTo-TUStAscii $app); WeekStarting = $weeks[$wi]; DaysRecorded = $weekDays[$weeks[$wi]].Count
                                                           ValuePer7Days = [math]::Round($series[$app][$wi], 0); Metric = $metricName
                                                           FirstSeen = $firstSeen[$app].ToString('yyyy-MM-dd HH:mm'); Flag = $flag })
                        }
                    }
                    $evRows | Export-Csv -Path (Join-Path $TU_Root 'evidence-srum.csv') -NoTypeInformation -Encoding ASCII
                    $L.Add('  Evidence: ' + (Join-Path $TU_Root 'evidence-srum.csv'))
                } catch { $L.Add('  (could not save evidence-srum.csv: ' + $_.Exception.Message + ')') }

                # bottlenecks + safe startup fix
                $nBn = 0
                foreach ($j in $srumJumps) {
                    if ($nBn -ge 3) { break }
                    $base = ''; if ($j.Name -match '(?i)\.exe$') { $base = $j.Name } else { try { $base = [IO.Path]::GetFileName($j.Path) } catch {} }
                    if (-not $base -or $base -match $generic) { continue }
                    if ($j.Share -lt 0.05) { continue }
                    $nBn++
                    $safe = $j.Sig.Exists -and (Test-TUStSafeToTouch $j.Name $j.Path $j.Sig.Signer $j.Sig.Company)
                    $fixTxt = 'Open Task Manager > Processes, find it, and if you do not need it uninstall it (Settings > Apps) or turn off its background/start-up option.'
                    if ($safe) {
                        $msgs = @(Disable-TUStStartupFor $base ("Windows' own usage records show its background CPU use jumped: " + $j.Why))
                        foreach ($mm in $msgs) { $fixedList.Add($mm) }
                        if (@($msgs | Where-Object { $_ -like 'Stopped*' }).Count -gt 0) { $fixTxt = 'The tool stopped it from starting with Windows (undo in Task Manager > Startup apps). If you do not use it, uninstall it.' }
                    } elseif (-not $j.Sig.Exists) { $fixTxt = 'The program file is no longer at that path; if the slowness is gone, nothing to do. Otherwise check Settings > Apps for it.' }
                    else { $fixTxt = 'It is Microsoft, a driver utility or security software, so the tool did not touch it. Check its settings (e.g. scheduled scans) or update it.' }
                    $jwTxt = ''; if ($j.JumpWeek) { $jwTxt = " starting the week of $($j.JumpWeek)" }
                    _stbn 90 ("'" + $j.Name + "' started using much more CPU in the background" + $jwTxt) `
                        ("Proof from Windows' own usage records (SRUM): " + $j.Why + ('; it is {0:N0}% of all recorded CPU use in recent weeks. Weekly trend: {1}. First seen {2}. Path: {3}. Signature: {4} {5}.' -f ($j.Share * 100), $j.Trend, $j.First.ToString('yyyy-MM-dd'), $j.Path, $j.Sig.Status, $j.Sig.Signer).Replace(' .', '.')) `
                        $fixTxt 'Free'
                }
                $TU_Info.SrumJumps = $srumJumps
            }
            if ((Test-Path -LiteralPath $got.F) -and (Get-Item -LiteralPath $got.F).Length -gt 50MB) { Remove-Item -LiteralPath $got.F -Force -ErrorAction SilentlyContinue }
        }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    # ==================================================================
    # 2. powercfg /energy
    # ==================================================================
    $L.Add('POWER & EFFICIENCY TRACE (powercfg /energy)')
    $L.Add('-------------------------------------------')
    try {
        $dur = 60; if ($short -or $swAll.Elapsed.TotalSeconds -gt 150) { $dur = 20 }
        $html = Join-Path $traceDir 'energy-report.html'
        Remove-Item -LiteralPath $html -Force -ErrorAction SilentlyContinue
        $er = Invoke-TUStExe $powercfg ("/energy /output `"$html`" /duration $dur") 180
        if (-not (Test-Path -LiteralPath $html)) {
            $why = 'powercfg /energy produced no report'
            if ($er.TimedOut) { $why = 'powercfg /energy did not finish within 3 minutes' }
            elseif ($er.Error) { $why += ' (' + (Get-TUStShort $er.Error 120) + ')' }
            elseif ($er.Out) { $why += ' (' + (Get-TUStShort $er.Out 140) + ')' }
            $L.Add('  Could not run because ' + $why + '. (Another trace may already be running, or the kernel logger is busy.)')
        } else {
            $doc = [IO.File]::ReadAllText($html)
            # Current format (Windows 10/11): <div class="log-entry"> blocks; severity in a class containing
            # error-log-entry / warning-log-entry / info-log-entry; title in log-entry-header; description in
            # log-entry-description; details as <td><span class="detail-name">Key</span></td><td>Value</td>.
            $entries = @()
            $blocks = [regex]::Split($doc, '(?i)<div class="log-entry">')
            for ($bi = 1; $bi -lt $blocks.Count; $bi++) {
                $chunk = $blocks[$bi]
                $sev = 'inf'
                if ($chunk -match '(?i)error-log-entry') { $sev = 'err' }
                elseif ($chunk -match '(?i)warning-log-entry') { $sev = 'warn' }
                $hm = ([regex]'(?is)class="log-entry-header"[^>]*>(.*?)</div>').Match($chunk)
                if (-not $hm.Success) { continue }
                $title = Get-TUStHtmlText $hm.Groups[1].Value
                $desc = ''
                $dm = ([regex]'(?is)class="log-entry-description"[^>]*>(.*?)</div>').Match($chunk); if ($dm.Success) { $desc = Get-TUStHtmlText $dm.Groups[1].Value }
                $kv = [ordered]@{}
                foreach ($pm in ([regex]'(?is)<td[^>]*>\s*(?:<span class="detail-name">)?(.*?)(?:</span>)?\s*</td>\s*<td[^>]*>(.*?)</td>').Matches($chunk)) {
                    $k = Get-TUStHtmlText $pm.Groups[1].Value; $v = Get-TUStHtmlText $pm.Groups[2].Value
                    if ($k -and $k.Length -lt 80) {
                        if ($kv.Contains($k)) { $n2 = 2; while ($kv.Contains("$k #$n2")) { $n2++ }; $kv["$k #$n2"] = $v } else { $kv[$k] = $v }
                    }
                }
                $entries += [pscustomobject]@{ Sev = $sev; Title = $title; KV = $kv; Desc = $desc; Chunk = $chunk }
            }
            # Older format fallback: <span class="err|warn|inf">Title</span> ... <td class="label">Key</td><td>Value</td>
            if ($entries.Count -eq 0) {
                $hits = @(([regex]'(?is)<span class="(err|warn|inf)">(.*?)</span>').Matches($doc))
                for ($hi = 0; $hi -lt $hits.Count; $hi++) {
                    $mt = $hits[$hi]
                    $title = Get-TUStHtmlText $mt.Groups[2].Value
                    if ($title -notmatch ':') { continue }
                    $endIx = $doc.Length; if ($hi + 1 -lt $hits.Count) { $endIx = $hits[$hi + 1].Index }
                    $chunk = $doc.Substring($mt.Index, $endIx - $mt.Index)
                    $kv = [ordered]@{}
                    foreach ($pm in ([regex]'(?is)<td class="label">(.*?)</td>\s*<td[^>]*>(.*?)</td>').Matches($chunk)) {
                        $k = Get-TUStHtmlText $pm.Groups[1].Value; $v = Get-TUStHtmlText $pm.Groups[2].Value
                        if ($k -and -not $kv.Contains($k)) { $kv[$k] = $v }
                    }
                    $desc = ''
                    $dm = ([regex]'(?is)<td class="description">(.*?)</td>').Match($chunk); if ($dm.Success) { $desc = Get-TUStHtmlText $dm.Groups[1].Value }
                    $entries += [pscustomobject]@{ Sev = $mt.Groups[1].Value.ToLower(); Title = $title; KV = $kv; Desc = $desc; Chunk = $chunk }
                }
            }
            # Our own tool keeps the PC awake and uses the high-performance plan on purpose - drop those self-inflicted items.
            $entries = @($entries | Where-Object {
                $selfReq = ($_.Title -match '(?i)^System Availability Requests' -and (($_.KV.Values -join ' ') -match '(?i)WindowsPowerShell\\v1\.0\\powershell\.exe'))
                $selfPlan = ($_.Title -match '(?i)^Power Policy:(Power Plan Personality is High Performance|Display timeout disabled|Sleep timeout is disabled|Disk idle is disabled|PCI Express ASPM is disabled|Minimum processor performance state is 100%)')
                -not ($selfReq -or $selfPlan)
            })
            $nErr = @($entries | Where-Object { $_.Sev -eq 'err' }).Count
            $nWarn = @($entries | Where-Object { $_.Sev -eq 'warn' }).Count
            $L.Add(("  Traced {0} s: {1} errors, {2} warnings, {3} information items. Full report: {4}" -f $dur, $nErr, $nWarn, @($entries | Where-Object { $_.Sev -eq 'inf' }).Count, $html))
            if ($entries.Count -eq 0) { $L.Add('  The report could not be read (unexpected format) - open the HTML file above to see it.') }

            # Timer resolution
            $timers = @()
            foreach ($en in @($entries | Where-Object { $_.Title -match '(?i)Timer Resolution:Outstanding Timer Request' })) {
                $pp = ''; $per = $null; $ppid = ''
                foreach ($k in $en.KV.Keys) {
                    if ($k -match '(?i)Requested Period') { $per = ConvertTo-TUStDouble $en.KV[$k] }
                    elseif ($k -match '(?i)Process Path|Requesting Process$|Image') { if (-not $pp) { $pp = $en.KV[$k] } }
                    elseif ($k -match '(?i)Process ID') { $ppid = $en.KV[$k] }
                }
                $full = Resolve-TUStDevicePath $pp
                $kind = 'third-party'
                if ($full -match '(?i)\\windows\\|\\program files( \(x86\))?\\windowsapps\\microsoft') { $kind = 'Windows' }
                elseif ($full -match '(?i)steam|epic games|riot|\\games\\|minecraft|javaw?\.exe|battle\.net|origin|\\ea |ubisoft|gog|xbox|roblox|fortnite|valorant') { $kind = 'game' }
                elseif ($full -match '(?i)chrome|msedge|firefox|opera|brave|vivaldi|spotify|vlc|discord|zoom|teams|obs|music|media|player') { $kind = 'browser/media (normal while playing audio/video)' }
                $timers += [pscustomobject]@{ Path = $full; Ms = $(if ($null -ne $per) { $per / 10000.0 } else { $null }); PID = $ppid; Kind = $kind }
            }
            if ($timers.Count -eq 0) { $L.Add('  Timer resolution: no program forced a faster system timer during the trace (good).') }
            else {
                $L.Add('  Programs forcing a faster system timer (keeps the CPU from resting = heat, battery drain, less turbo headroom):')
                foreach ($t in $timers) { $L.Add(('   - {0} ms  {1}  [{2}]' -f $(if ($null -ne $t.Ms) { '{0:N1}' -f $t.Ms } else { '?' }), (Get-TUStShort $t.Path 85), $t.Kind)) }
                $bad = @($timers | Where-Object { $_.Kind -eq 'third-party' -and $null -ne $_.Ms -and $_.Ms -le 2 })
                if ($bad.Count -gt 0) {
                    $bt = $bad[0]
                    _stbn 70 ("'" + [IO.Path]::GetFileName($bt.Path) + "' forces the processor to wake up " + ('{0:N0}' -f (1000 / [math]::Max($bt.Ms, 0.1))) + ' times a second') `
                        ("Proof from Windows' power trace (powercfg /energy): it requested a {0:N1} ms timer (normal is 15.6 ms) at {1}. Background apps doing this stop the CPU from resting, add heat and can cause throttling. Report: {2}" -f $bt.Ms, $bt.Path, $html) `
                        'Close or uninstall that program, or turn off its start-up entry in Task Manager > Startup apps, if you do not need it running all the time.' 'Free'
                }
            }
            # Processor power management
            $ppm = @($entries | Where-Object { $_.Title -match '(?i)^Processor Power Management' -and $_.Sev -ne 'inf' })
            if ($ppm.Count -eq 0) { $L.Add('  Processor power management: no problems reported.') }
            foreach ($en in $ppm) { $L.Add(('  [{0}] {1} {2}' -f $en.Sev.ToUpper(), (Get-TUStShort $en.Title 90), (Get-TUStShort (Format-TUStKV $en 4) 120))) }
            $ppmBad = @($ppm | Where-Object { $_.Sev -eq 'err' -or $_.Title -match '(?i)maximum|disabled|limit|throttl' })
            if ($ppmBad.Count -gt 0) {
                _stbn 75 'The processor''s power management is limited or broken' `
                    ("Proof from Windows' power trace (powercfg /energy): " + (Get-TUStShort ((@($ppmBad | ForEach-Object { $_.Title + ' ' + (Format-TUStKV $_ 4) })) -join ' | ') 400) + ". Report: $html") `
                    'The tool resets the power plan later. If this remains: update BIOS/chipset drivers from the laptop maker, and check the maker''s power/thermal app is not set to a quiet/eco mode.' 'Free'
            }
            # USB suspend / power policy / platform
            foreach ($grp in @(@{ P = '(?i)^USB Suspend'; N = 'USB devices that never sleep' }, @{ P = '(?i)^Power Policy'; N = 'Power plan settings flagged' }, @{ P = '(?i)^Platform Power Management'; N = 'Platform power management' }, @{ P = '(?i)^(Battery|System Availability Requests)'; N = 'Battery / wake requests' })) {
                $ge = @($entries | Where-Object { $_.Title -match $grp.P -and $_.Sev -ne 'inf' })
                if ($ge.Count -eq 0) { continue }
                $L.Add(('  {0} ({1}):' -f $grp.N, $ge.Count))
                foreach ($en in @($ge | Select-Object -First 5)) {
                    $det = Format-TUStKV $en 3
                    $L.Add(('   - [{0}] {1} {2}' -f $en.Sev, (Get-TUStShort $en.Title 80), (Get-TUStShort $det 110)))
                }
            }
            # CPU utilisation
            $cpuEn = @($entries | Where-Object { $_.Title -match '(?i)^CPU Utilization' })
            foreach ($en in @($cpuEn | Select-Object -First 1)) {
                $rowsCpu = @()
                foreach ($rm in ([regex]'(?is)<tr[^>]*>\s*<td[^>]*>([^<]{3,})</td>\s*<td[^>]*>\s*([\d.,]+)\s*</td>').Matches($en.Chunk)) {
                    $mod = Get-TUStHtmlText $rm.Groups[1].Value; $pv = ConvertTo-TUStDouble $rm.Groups[2].Value
                    if ($mod -and $null -ne $pv -and $mod -notmatch '(?i)^module$') { $rowsCpu += [pscustomobject]@{ M = $mod; P = $pv } }
                }
                $L.Add('  ' + $en.Title + ':')
                if ($rowsCpu.Count -eq 0) { $L.Add('   (no per-module figures in the report)') }
                foreach ($rc in @($rowsCpu | Sort-Object P -Descending | Select-Object -First 6)) { $L.Add(('   {0,6:N2}%  {1}' -f $rc.P, (Get-TUStShort (Resolve-TUStDevicePath $rc.M) 90))) }
            }
            try {
                $ev = @($entries | ForEach-Object { '[' + $_.Sev + '] ' + $_.Title + "`r`n    " + (Format-TUStKV $_ 30 "`r`n    ") })
                [IO.File]::WriteAllText((Join-Path $TU_Root 'evidence-energy.txt'), (ConvertTo-TUStAscii ($ev -join "`r`n")), [Text.Encoding]::ASCII)
            } catch {}
        }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    # ==================================================================
    # 3 + 5. Kernel trace (WPR) with drive latency test inside the window
    # ==================================================================
    $kt = New-Object System.Collections.Generic.List[string]
    $lat = $null; $latDuringTrace = $false
    $wpr = Join-Path $sys32 'wpr.exe'
    $tracerpt = Join-Path $sys32 'tracerpt.exe'
    $win = 30; if ($short -or $swAll.Elapsed.TotalSeconds -gt 200) { $win = 10 }
    $recording = $false
    try {
        if (-not (Test-Path -LiteralPath $wpr)) { $kt.Add('  Could not run because Windows Performance Recorder (wpr.exe) is not on this PC.') }
        else {
            $etl = Join-Path $traceDir 'kernel.etl'
            Remove-Item -LiteralPath $etl -Force -ErrorAction SilentlyContinue
            $st = Invoke-TUStExe $wpr '-start CPU -start DiskIO -filemode' 60
            if ($st.Code -ne 0 -and $st.Out -match '(?i)already|0xc5583001') { [void](Invoke-TUStExe $wpr '-cancel' 60); $st = Invoke-TUStExe $wpr '-start CPU -start DiskIO -filemode' 60 }
            if ($st.Code -ne 0) { $st = Invoke-TUStExe $wpr '-start GeneralProfile -filemode' 60 }
            if ($st.Code -ne 0) { $kt.Add('  Could not run because wpr refused to start (' + (Get-TUStShort ($st.Out + ' ' + $st.Error) 150) + ').') }
            else {
                $recording = $true
                try { $lat = Measure-TUStDriveLatency $win; $latDuringTrace = $true } catch { Start-Sleep -Seconds $win }
                $sp = Invoke-TUStExe $wpr ("-stop `"$etl`" -skipPdbGen") 180
                if (-not (Test-Path -LiteralPath $etl)) { $sp = Invoke-TUStExe $wpr ("-stop `"$etl`"") 180 }
                if (Test-Path -LiteralPath $etl) { $recording = $false }
                if (-not (Test-Path -LiteralPath $etl)) { $kt.Add('  Could not run because wpr did not save the trace (' + (Get-TUStShort ($sp.Out + ' ' + $sp.Error) 150) + ').') }
                else {
                    $etlMB = [math]::Round((Get-Item -LiteralPath $etl).Length / 1MB, 0)
                    $dump = Join-Path $traceDir 'kernel-dump.xml'; $sumF = Join-Path $traceDir 'kernel-summary.txt'; $repF = Join-Path $traceDir 'kernel-report.xml'
                    foreach ($of in @($dump, $sumF, $repF)) { Remove-Item -LiteralPath $of -Force -ErrorAction SilentlyContinue }
                    $tLeft = [int][math]::Max(60, [math]::Min(300, 230 - $swAll.Elapsed.TotalSeconds))
                    if (-not (Test-Path -LiteralPath $tracerpt)) { $kt.Add("  Kernel trace captured ($etlMB MB) but not summarized: tracerpt.exe is missing.") }
                    else {
                        $tr = Invoke-TUStExe $tracerpt ("`"$etl`" -o `"$dump`" -of XML -summary `"$sumF`" -report `"$repF`" -y") $tLeft
                        $groups = @()
                        if ((Test-Path -LiteralPath $repF) -and (Get-Item -LiteralPath $repF).Length -lt 60MB) {
                            try {
                                $xd = New-Object System.Xml.XmlDocument
                                $xd.Load($repF)
                                $found = New-Object System.Collections.Generic.List[object]
                                $stack = New-Object System.Collections.Stack
                                $stack.Push(@($xd.DocumentElement, ''))
                                $visited = 0
                                while ($stack.Count -gt 0 -and $visited -lt 200000) {
                                    $pair = $stack.Pop(); $node = $pair[0]; $ctx = [string]$pair[1]; $visited++
                                    if ($node -isnot [System.Xml.XmlElement]) { continue }
                                    $vals = @{}
                                    foreach ($a in $node.Attributes) { $vals[$a.Name] = $a.Value }
                                    foreach ($ch in $node.ChildNodes) { if ($ch -is [System.Xml.XmlElement] -and $ch.ChildNodes.Count -eq 1 -and $ch.FirstChild -is [System.Xml.XmlText]) { $vals[$ch.Name] = $ch.InnerText } }
                                    $nmKey = @($vals.Keys | Where-Object { $_ -match '(?i)^(name|image|imagename|module|process|processname|file|filename|driver)$' }) | Select-Object -First 1
                                    if ($nmKey -and $vals[$nmKey]) {
                                        foreach ($k in $vals.Keys) {
                                            if ($k -match '(?i)^(pid|id|tid|key|version)$' -or $k -eq $nmKey) { continue }
                                            if ($k -notmatch '(?i)cpu|usage|time|count|read|write|io|byte|dpc|isr|percent|util|event') { continue }
                                            $nv = ConvertTo-TUStDouble ([string]$vals[$k])
                                            if ($null -ne $nv -and $nv -gt 0) { $found.Add([pscustomobject]@{ Section = $ctx; Name = [string]$vals[$nmKey]; Metric = $k; Value = $nv }) }
                                        }
                                    }
                                    $newCtx = $ctx
                                    $ttl = $node.GetAttribute('title'); if (-not $ttl -and $node.Name -match '(?i)table|section') { $ttl = $node.GetAttribute('name') }
                                    if ($ttl) { $newCtx = $ttl }
                                    foreach ($ch in $node.ChildNodes) { if ($ch -is [System.Xml.XmlElement]) { $stack.Push(@($ch, $newCtx)) } }
                                }
                                $groups = @($found | Group-Object { $_.Section + '|' + $_.Metric } | Sort-Object @{ Expression = { if ($_.Name -match '(?i)dpc|isr') { 0 } elseif ($_.Name -match '(?i)cpu|usage|time') { 1 } elseif ($_.Name -match '(?i)disk|read|write|io') { 2 } else { 3 } } }, @{ Expression = { $_.Count }; Descending = $true } | Select-Object -First 8)
                            } catch { $kt.Add('  (could not read the tracerpt report: ' + (Get-TUStShort $_.Exception.Message 120) + ')') }
                        }
                        if ($groups.Count -eq 0) {
                            $why = ''
                            if ($tr.TimedOut) { $why = " (tracerpt did not finish within $tLeft s)" } elseif ($tr.Code -ne 0 -and $tr.Out) { $why = ' (' + (Get-TUStShort $tr.Out 120) + ')' }
                            $kt.Add("  Kernel trace captured ($win s, $etlMB MB) but not summarized$why. No per-process figures are claimed.")
                        } else {
                            $kt.Add("  Kernel trace captured ($win s, $etlMB MB, profiles CPU + DiskIO), summarized by tracerpt:")
                            foreach ($g in $groups) {
                                $parts = $g.Name.Split('|')
                                $kt.Add(('   {0} / {1}:' -f (Get-TUStShort $parts[0] 50), $parts[1]))
                                foreach ($it in @($g.Group | Sort-Object Value -Descending | Select-Object -First 5)) { $kt.Add(('     {0,12}  {1}' -f (Format-TUStNum $it.Value), (Get-TUStShort $it.Name 80))) }
                            }
                        }
                        $kt.Add('  Files kept: ' + $traceDir + ' (kernel-summary.txt, kernel-report.xml)')
                        Remove-Item -LiteralPath $dump -Force -ErrorAction SilentlyContinue
                    }
                    Remove-Item -LiteralPath $etl -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } catch { $kt.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    finally {
        if ($recording) { try { [void](Invoke-TUStExe $wpr '-cancel' 60) } catch {} }
        try { Get-ChildItem -LiteralPath $traceDir -Filter '*.etl' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue } catch {}
    }
    $L.Add('KERNEL TRACE (' + $win + ' s)')
    $L.Add('-------------------')
    foreach ($x in $kt) { $L.Add($x) }
    $L.Add('')

    # ==================================================================
    # 4. Memory test history
    # ==================================================================
    $L.Add('MEMORY TEST HISTORY')
    $L.Add('-------------------')
    try {
        $mev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } -ErrorAction SilentlyContinue)
        if ($mev.Count -eq 0) {
            $L.Add('  Windows Memory Diagnostic has never been run on this PC (no results in the System log).')
            Add-Finding 'Tip: the RAM has never been tested. To rule out faulty memory, press Win+R, type mdsched.exe, choose "Restart now and check for problems" (about 20 minutes; the result appears after Windows starts).'
        } else {
            $badEv = @()
            foreach ($me in @($mev | Sort-Object TimeCreated -Descending | Select-Object -First 10)) {
                $msgTxt = ''; try { $msgTxt = [string]$me.Message } catch {}
                $res = 'unknown result'
                if ($msgTxt -match '(?i)no errors|did not detect') { $res = 'no errors' }
                elseif ($msgTxt -match '(?i)detected (hardware )?errors|memory errors were (found|detected)') { $res = 'ERRORS FOUND'; $badEv += $me }
                elseif (-not $msgTxt -and @(1102, 1202, 2002) -contains [int]$me.Id) { $res = 'possible errors (message unavailable - not counted as proof)' }
                elseif (-not $msgTxt -and @(1101, 1201, 2001) -contains [int]$me.Id) { $res = 'no errors (by event ID)' }
                $L.Add(('  {0}  event {1}: {2}  {3}' -f $me.TimeCreated.ToString('yyyy-MM-dd HH:mm'), $me.Id, $res, (Get-TUStShort $msgTxt 80)))
            }
            if ($badEv.Count -gt 0) {
                $b0 = $badEv[0]
                _stbn 100 'RAM is faulty (Windows Memory Diagnostic found errors)' `
                    ("Proof: System log, Microsoft-Windows-MemoryDiagnostics-Results event {0} on {1}: {2}" -f $b0.Id, $b0.TimeCreated.ToString('yyyy-MM-dd HH:mm'), (Get-TUStShort ([string]$b0.Message) 200)) `
                    'Back up your files now. Faulty memory causes slowness, crashes and file corruption. Re-seat the RAM stick(s) if you are comfortable, otherwise replace the RAM (a shop can test it).' 'About 25-60 for a laptop RAM stick (if it is not soldered)'
            }
        }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    # ==================================================================
    # 5. Drive response under load
    # ==================================================================
    $L.Add('DRIVE RESPONSE UNDER LOAD')
    $L.Add('-------------------------')
    try {
        if (-not $lat) { $secs = 15; if ($short) { $secs = 8 }; $lat = Measure-TUStDriveLatency $secs }
        $ctxTxt = 'standalone test'; if ($latDuringTrace) { $ctxTxt = 'measured during the kernel trace window (the trace itself also writes to the drive)' }
        $L.Add(("  {0} reads of 64 KB from random system files ({1} bypassing the RAM cache), {2}." -f $lat.Reads, $lat.Unbuffered, $ctxTxt))
        if ($null -ne $lat.MedianMs) { $L.Add(("  Our own timing per read: median {0} ms, 95th percentile {1} ms, worst {2} ms." -f $lat.MedianMs, $lat.P95Ms, $lat.MaxMs)) }
        if ($null -ne $lat.CounterReadMs) { $L.Add(("  Windows disk counters: average read {0} ms over {1} reads; average write {2} ms; queue length avg {3}, max {4}." -f $lat.CounterReadMs, $lat.CounterReads, $(if ($null -ne $lat.CounterWriteMs) { $lat.CounterWriteMs } else { 'n/a' }), $lat.AvgQueue, $lat.MaxQueue)) }
        if ($lat.Note) { $L.Add('  Note: ' + $lat.Note) }
        $slowCtr = ($null -ne $lat.CounterReadMs -and $lat.CounterReadMs -gt 50 -and $lat.CounterReads -ge 20)
        $slowOwn = ($null -ne $lat.MedianMs -and $lat.Unbuffered -ge 50 -and $lat.MedianMs -gt 50)
        if ($slowCtr -or $slowOwn) {
            $L.Add('  VERDICT: the drive is struggling - over 50 ms per read under light load (a healthy SSD answers in under 1-2 ms, a healthy hard drive in 5-20 ms).')
            $dt0 = 'drive'; if ($TU_Info.DiskType) { $dt0 = [string]$TU_Info.DiskType }
            _stbn 85 'The system drive responds very slowly' `
                ("Measured: average read {0} ms (Windows counters), median {1} ms per 64 KB read (own timing), queue up to {2}, on a light load. Drive type: {3}." -f $lat.CounterReadMs, $lat.MedianMs, $lat.MaxQueue, $dt0) `
                'Back up your files. Check the drive health in the report; if it is a hard drive (HDD) or failing, replace it with an SSD - the biggest speed-up possible for an old laptop.' 'About 30-60 for a 500 GB SSD'
        } elseif ($lat.Reads -gt 0) { $L.Add('  VERDICT: drive response is within normal range for its type under light load.') }
    } catch { $L.Add('  Could not run because ' + (Get-TUStShort $_.Exception.Message 200) + '.') }
    $L.Add('')

    if ($fixedList.Count -gt 0) {
        $L.Add('CHANGED BY THIS STEP')
        foreach ($fx in $fixedList) { $L.Add('  - ' + (Get-TUStShort $fx 200)) }
        $L.Add('')
    }

    $lines = @($L | Select-Object -First 170 | ForEach-Object { ([string]$_ -replace '[^\x20-\x7E]', '?').TrimEnd() })
    if ($L.Count -gt 170) { $lines += '  ... (trimmed; see evidence files in ' + $TU_Root + ')' }
    $TU_Info.SystemTracesText = ($lines -join "`r`n")

    try {
        if ($newBn.Count -gt 0) {
            $mine = @()
            foreach ($b in @($newBn | Sort-Object { $_.Score } -Descending)) {
                $mine += @{ Title = (ConvertTo-TUStAscii $b.Title); Explain = (ConvertTo-TUStAscii $b.Explain); Fix = (ConvertTo-TUStAscii $b.Fix); Cost = (ConvertTo-TUStAscii $b.Cost) }
                Add-Finding ("PROVEN: {0}. {1} What to do: {2}" -f (ConvertTo-TUStAscii $b.Title), (ConvertTo-TUStAscii $b.Explain), (ConvertTo-TUStAscii $b.Fix))
            }
            $old = @()
            if ($TU_Info.ContainsKey('Bottlenecks') -and $TU_Info.Bottlenecks) { $old = @($TU_Info.Bottlenecks | Where-Object { $_ -and $_.Title -ne 'No hardware bottleneck found' }) }
            $TU_Info.Bottlenecks = @($mine + $old)
        }
    } catch {}

    foreach ($ln in $lines) { Write-TU $ln 'White' }
    Write-TU ("System traces finished in {0:N0} s ({1} proven problem(s))." -f $swAll.Elapsed.TotalSeconds, $newBn.Count) 'Cyan'
}

function Get-SystemTracesReportText {
    try { if ($TU_Info -and $TU_Info.ContainsKey('SystemTracesText') -and $TU_Info.SystemTracesText) { return [string]$TU_Info.SystemTracesText } } catch {}
    return ''
}
