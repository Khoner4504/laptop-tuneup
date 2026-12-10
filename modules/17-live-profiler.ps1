# ============================================================================
#  17-live-profiler: WATCH the laptop at rest and find what is really eating it
#  (per-process CPU / GPU / disk / memory over ~90 s, driver DPC time, broken
#  graphics driver, power caps, browser acceleration, crypto-miner heuristics).
#  Runs right after Invoke-BottleneckTest, BEFORE any clean-up, at idle.
#  Adds evidence-based entries to $TU_Info.Bottlenecks, fills
#  $TU_Info.LiveTopProcesses / $TU_Info.LiveProfileText and fixes safe things.
# ============================================================================

function ConvertTo-TULpAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[^\x09\x0A\x0D\x20-\x7E]', '?')
}

function Test-TULpContains([string]$Haystack, [string]$Needle) {
    if ([string]::IsNullOrEmpty($Haystack) -or [string]::IsNullOrEmpty($Needle)) { return $false }
    return ($Haystack.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0)
}

# True if a file sits where real programs rarely live but malware loves to: AppData, Temp, Public, ProgramData root.
function Test-TULpSuspiciousLocation([string]$Path) {
    if (-not $Path) { return $false }
    $p = $Path.ToLowerInvariant()
    if ($p -match '\\users\\[^\\]+\\appdata\\') { return $true }
    if ($p -match '\\users\\public\\') { return $true }
    if ($p -match '\\windows\\temp\\') { return $true }
    if ($p -match '^[a-z]:\\programdata\\([^\\]+\\)?[^\\]+$') { return $true }
    if ($p -match '^[a-z]:\\\$recycle\.bin\\') { return $true }
    try {
        $t = [IO.Path]::GetFullPath($env:TEMP).ToLowerInvariant().TrimEnd('\')
        if ($t -and $p.StartsWith($t + '\')) { return $true }
    } catch {}
    return $false
}

# Run powercfg /query and return @{AC=int;DC=int} (last two hex values in the output), or $null.
function Get-TULpPowerSetting([string]$Sub, [string]$Setting) {
    try {
        $out = @(& powercfg.exe /query SCHEME_CURRENT $Sub $Setting 2>$null)
        $vals = @()
        foreach ($line in $out) {
            if ([string]$line -match ':\s*0x([0-9a-fA-F]+)\s*$') { $vals += [Convert]::ToInt32($Matches[1], 16) }
        }
        if ($vals.Count -ge 2) { return @{ AC = $vals[$vals.Count - 2]; DC = $vals[$vals.Count - 1] } }
    } catch {}
    return $null
}

# Remove auto-start entries (Run keys, Startup folder, scheduled tasks, services) that launch $Path. Backs up first.
function Remove-TULpPersistence([string]$Path, [string]$QDir) {
    $done = @()
    if (-not $Path) { return $done }
    $runKeys = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce',
                 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce',
                 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\RunOnce',
                 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer\Run')
    foreach ($k in $runKeys) {
        try {
            if (-not (Test-Path $k)) { continue }
            $props = Get-ItemProperty -Path $k -ErrorAction Stop
            foreach ($pr in $props.PSObject.Properties) {
                if ($pr.Name -like 'PS*') { continue }
                if (Test-TULpContains ([string]$pr.Value) $Path) {
                    Backup-RegKey ($k -replace ':', '')
                    Remove-ItemProperty -Path $k -Name $pr.Name -Force -ErrorAction Stop
                    $done += "removed auto-start registry entry '$($pr.Name)' from $k"
                    Add-Undo "To restore the auto-start entry '$($pr.Name)', double-click the .reg backup of '$k' in $TU_Backup (only if you are sure it is not malware)."
                }
            }
        } catch {}
    }
    # Startup folders
    try {
        $shell = New-Object -ComObject WScript.Shell
        $folders = @((Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'), (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp'))
        foreach ($f in $folders) {
            if (-not (Test-Path -LiteralPath $f)) { continue }
            foreach ($item in @(Get-ChildItem -LiteralPath $f -Force -File -ErrorAction SilentlyContinue)) {
                $hit = $false
                try {
                    if ($item.Extension -eq '.lnk') { $lnk = $shell.CreateShortcut($item.FullName); $hit = (Test-TULpContains ([string]$lnk.TargetPath + ' ' + [string]$lnk.Arguments) $Path) }
                    elseif ($item.Length -lt 1MB) { $hit = (Test-TULpContains ([IO.File]::ReadAllText($item.FullName)) $Path) }
                    if ($item.FullName -eq $Path) { $hit = $true }
                } catch {}
                if ($hit) {
                    try {
                        $dest = Join-Path $QDir ($item.Name + '.quarantined')
                        Move-Item -LiteralPath $item.FullName -Destination $dest -Force -ErrorAction Stop
                        $done += "moved startup item '$($item.FullName)' to quarantine"
                        Add-Undo "Startup item '$($item.FullName)' was moved to '$dest'. Rename it back and move it to the Startup folder to restore."
                    } catch {}
                }
            }
        }
    } catch {}
    # Scheduled tasks
    try {
        foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
            $hit = $false
            foreach ($a in @($t.Actions)) { if ((Test-TULpContains ([string]$a.Execute) $Path) -or (Test-TULpContains ([string]$a.Arguments) $Path)) { $hit = $true } }
            if (-not $hit) { continue }
            try {
                $xml = Join-Path $TU_Backup ((('Task_' + $t.TaskPath + $t.TaskName) -replace '[\\/:*?"<>| ]', '_') + '.xml')
                Export-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -ErrorAction Stop | Out-File -FilePath $xml -Encoding Unicode
                Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
                $done += "removed scheduled task '$($t.TaskPath)$($t.TaskName)' (saved to $xml)"
                Add-Undo "Scheduled task '$($t.TaskPath)$($t.TaskName)' was removed. Restore with: schtasks /create /xml `"$xml`" /tn `"$($t.TaskPath)$($t.TaskName)`""
            } catch {}
        }
    } catch {}
    # Services
    try {
        foreach ($s in @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object { Test-TULpContains ([string]$_.PathName) $Path })) {
            try {
                Backup-RegKey ("HKLM\SYSTEM\CurrentControlSet\Services\" + $s.Name)
                Stop-Service -Name $s.Name -Force -ErrorAction SilentlyContinue
                Set-Service -Name $s.Name -StartupType Disabled -ErrorAction Stop
                $done += "disabled service '$($s.Name)' ($($s.StartMode) before)"
                Add-Undo "Service '$($s.Name)' was disabled. To restore: Set-Service '$($s.Name)' -StartupType $($s.StartMode) (or import the .reg backup in $TU_Backup)."
            } catch {}
        }
    } catch {}
    return $done
}

function Invoke-LiveProfiler {
    $TU_Info.LiveTopProcesses = @()
    $TU_Info.LiveProfileText = ''
    $problems = New-Object System.Collections.Generic.List[string]
    $fixed    = New-Object System.Collections.Generic.List[string]
    $newBn    = New-Object System.Collections.Generic.List[object]
    $M = @{}
    $TU_Info.LiveMeasurements = $M
    function _lpbn([int]$Score, [string]$Title, [string]$Explain, [string]$Fix, [string]$Cost) {
        $newBn.Add(@{ Score = $Score; Title = $Title; Explain = $Explain; Fix = $Fix; Cost = $Cost })
    }

    $short = [bool]($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0)
    $duration = 90; if ($short) { $duration = 20 }
    $interval = 3
    $logical = [Environment]::ProcessorCount
    try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop; if ($cs.NumberOfLogicalProcessors -gt 0) { $logical = [int]$cs.NumberOfLogicalProcessors } } catch {}
    if ($logical -lt 1) { $logical = 1 }
    $M.LogicalCPUs = $logical
    $M.Seconds = $duration

    # ---- exclusions: ourselves and our parent (GUI / launcher) ----
    $exclPids = @{}
    $exclPids[[int]$PID] = $true
    try {
        $me = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop
        if ($me.ParentProcessId) { $exclPids[[int]$me.ParentProcessId] = $true }
    } catch {}

    # ---- PID -> process info (snapshot at start; refreshed at end) ----
    $pidInfo = @{}
    $snap = {
        try {
            foreach ($p in @(Get-CimInstance Win32_Process -Property ProcessId, Name, ExecutablePath, CommandLine, ParentProcessId -ErrorAction Stop)) {
                $pidInfo[[int]$p.ProcessId] = @{ Name = [string]$p.Name; Path = [string]$p.ExecutablePath; Cmd = [string]$p.CommandLine }
            }
        } catch {}
    }
    & $snap

    # ---- 1. sampling ----
    Write-TU ("Watching what the laptop does at rest for {0} seconds (please do not use it)..." -f $duration) 'Cyan'
    $stats = @{}          # name -> @{ CpuSum; CpuMax; GpuSum; GpuMax; IoSum; MemMax; Pids }
    $cpuTot = @(); $dpc = @(); $intr = @(); $diskIdle = @()
    $samples = 0
    $pidCpu = @{}
    $gpuOk = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $duration) {
        $t0 = $sw.Elapsed.TotalSeconds
        try {
            $rows = @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Property Name, IDProcess, PercentProcessorTime, IODataBytesPersec, WorkingSetPrivate -ErrorAction Stop)
            $gpuByPid = @{}
            if ($gpuOk) {
                try {
                    $g0 = $sw.Elapsed.TotalSeconds
                    foreach ($e in @(Get-CimInstance Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -Property Name, UtilizationPercentage -ErrorAction Stop)) {
                        if ([string]$e.Name -match '^pid_(\d+)_.*engtype_(.+)$') {
                            $gp = [int]$Matches[1]; $et = $Matches[2]
                            if (-not $gpuByPid.ContainsKey($gp)) { $gpuByPid[$gp] = @{} }
                            $cur = 0; if ($gpuByPid[$gp].ContainsKey($et)) { $cur = $gpuByPid[$gp][$et] }
                            $gpuByPid[$gp][$et] = $cur + [double]$e.UtilizationPercentage
                        }
                    }
                    if (($sw.Elapsed.TotalSeconds - $g0) -gt 2.5) { $gpuOk = $false }
                } catch { $gpuOk = $false }
            }
            $perName = @{}
            foreach ($r in $rows) {
                $n = [string]$r.Name
                if ($n -eq '_Total' -or $n -eq 'Idle') { continue }
                $id = [int]$r.IDProcess
                if ($exclPids.ContainsKey($id)) { continue }
                $base = $n -replace '#\d+$', ''
                if (-not $perName.ContainsKey($base)) { $perName[$base] = @{ Cpu = 0.0; Io = 0.0; Mem = 0.0; Gpu = 0.0; Pids = @() } }
                $x = $perName[$base]
                $x.Cpu += [double]$r.PercentProcessorTime / $logical
                $x.Io  += [double]$r.IODataBytesPersec / 1MB
                $x.Mem += [double]$r.WorkingSetPrivate / 1MB
                if ($gpuByPid.ContainsKey($id)) {
                    $gm = 0.0; foreach ($v in $gpuByPid[$id].Values) { if ($v -gt $gm) { $gm = $v } }
                    $x.Gpu += $gm
                }
                $x.Pids += $id
                if (-not $pidCpu.ContainsKey($id)) { $pidCpu[$id] = 0.0 }
                $pidCpu[$id] += [double]$r.PercentProcessorTime / $logical
            }
            foreach ($k in $perName.Keys) {
                $x = $perName[$k]
                if (-not $stats.ContainsKey($k)) { $stats[$k] = @{ CpuSum = 0.0; CpuMax = 0.0; GpuSum = 0.0; GpuMax = 0.0; IoSum = 0.0; MemMax = 0.0; Pids = @{} } }
                $s = $stats[$k]
                $g = [math]::Min(100.0, $x.Gpu)
                $s.CpuSum += $x.Cpu; if ($x.Cpu -gt $s.CpuMax) { $s.CpuMax = $x.Cpu }
                $s.GpuSum += $g;     if ($g -gt $s.GpuMax) { $s.GpuMax = $g }
                $s.IoSum  += $x.Io
                if ($x.Mem -gt $s.MemMax) { $s.MemMax = $x.Mem }
                foreach ($id in $x.Pids) { $s.Pids[$id] = $true }
            }
            $samples++
        } catch { Write-TU "Process sample failed: $($_.Exception.Message)" 'DarkGray' }
        try {
            $pi = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1
            if ($pi) { $cpuTot += [double]$pi.PercentProcessorTime; $dpc += [double]$pi.PercentDPCTime; $intr += [double]$pi.PercentInterruptTime }
        } catch {
            try { $po = Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop; $cpuTot += [double]$po.PercentProcessorTime; $dpc += [double]$po.PercentDPCTime; $intr += [double]$po.PercentInterruptTime } catch {}
        }
        try {
            $pd = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1
            if ($pd) { $diskIdle += [math]::Min(100.0, [double]$pd.PercentIdleTime) }
        } catch {}
        $left = $interval - ($sw.Elapsed.TotalSeconds - $t0)
        if ($left -gt 0) { Start-Sleep -Milliseconds ([int]($left * 1000)) }
    }
    & $snap
    if ($samples -eq 0) { $samples = 1 }
    $avg = { param($a) $b = @($a); if ($b.Count -eq 0) { return $null }; return [math]::Round((($b | Measure-Object -Average).Average), 1) }
    $M.Samples = $samples
    $M.IdleCpuPct = & $avg $cpuTot
    $M.DpcPct = & $avg $dpc
    $M.InterruptPct = & $avg $intr
    $M.DiskIdlePct = & $avg $diskIdle
    $M.GpuMeasured = $gpuOk
    $M.DiskBusyPct = $null; if ($M.DiskIdlePct -ne $null) { $M.DiskBusyPct = [math]::Round(100 - $M.DiskIdlePct, 1) }

    # ---- aggregate ----
    $all = @()
    foreach ($k in $stats.Keys) {
        $s = $stats[$k]
        $all += New-Object PSObject -Property @{
            Name = $k; CpuAvg = [math]::Round($s.CpuSum / $samples, 1); CpuMax = [math]::Round($s.CpuMax, 1)
            GpuAvg = [math]::Round($s.GpuSum / $samples, 1); GpuMax = [math]::Round($s.GpuMax, 1)
            DiskMBs = [math]::Round($s.IoSum / $samples, 2); MemMB = [math]::Round($s.MemMax, 0)
            Pids = @($s.Pids.Keys); Path = ''; Cmd = ''; Company = ''; Signed = $null; SignerStatus = ''; Services = ''
        }
    }
    $cand = @{}
    foreach ($x in @($all | Sort-Object CpuAvg -Descending | Select-Object -First 15)) { $cand[$x.Name] = $x }
    foreach ($x in @($all | Sort-Object GpuAvg -Descending | Select-Object -First 5))  { $cand[$x.Name] = $x }
    foreach ($x in @($all | Sort-Object DiskMBs -Descending | Select-Object -First 5)) { $cand[$x.Name] = $x }
    foreach ($x in @($all | Sort-Object MemMB -Descending | Select-Object -First 8))   { $cand[$x.Name] = $x }

    # ---- identify candidates: path, command line, company, signature (cached per path) ----
    $sigCache = @{}
    $svcByPid = @{}
    try { foreach ($sv in @(Get-CimInstance Win32_Service -Filter "State='Running'" -ErrorAction Stop)) { $id = [int]$sv.ProcessId; if ($id -gt 0) { if (-not $svcByPid.ContainsKey($id)) { $svcByPid[$id] = @() }; $svcByPid[$id] += [string]$sv.Name } } } catch {}
    foreach ($x in $cand.Values) {
        try {
            $svcs = @()
            foreach ($id in $x.Pids) {
                if ($pidInfo.ContainsKey([int]$id)) {
                    $inf = $pidInfo[[int]$id]
                    if (-not $x.Path -and $inf.Path) { $x.Path = $inf.Path }
                    if (-not $x.Cmd -and $inf.Cmd) { $x.Cmd = $inf.Cmd }
                }
            }
            # services of the busiest host process(es) of this name (e.g. which svchost is busy)
            $byCpu = @($x.Pids | Sort-Object { $v = 0.0; if ($pidCpu.ContainsKey([int]$_)) { $v = $pidCpu[[int]$_] }; $v } -Descending)
            $n = 0
            foreach ($id in $byCpu) {
                $c = 0.0; if ($pidCpu.ContainsKey([int]$id)) { $c = $pidCpu[[int]$id] / $samples }
                if ($n -gt 0 -and $c -lt 2) { break }
                if ($svcByPid.ContainsKey([int]$id)) { $svcs += $svcByPid[[int]$id] }
                $n++; if ($n -ge 3) { break }
            }
            if ($svcs.Count -gt 0) { $x.Services = (@($svcs | Select-Object -Unique | Select-Object -First 6) -join ',') }
            if ($x.Path -and (Test-Path -LiteralPath $x.Path)) {
                if (-not $sigCache.ContainsKey($x.Path)) {
                    $co = ''; $signed = $null; $st = ''
                    try { $co = [string](Get-Item -LiteralPath $x.Path -ErrorAction Stop).VersionInfo.CompanyName } catch {}
                    try { $sg = Get-AuthenticodeSignature -FilePath $x.Path -ErrorAction Stop; $st = [string]$sg.Status; $signed = ($sg.Status -eq 'Valid')
                          if (-not $co -and $sg.SignerCertificate) { $co = ($sg.SignerCertificate.Subject -replace '^CN=("?)([^,"]+).*$', '$2') } } catch {}
                    $sigCache[$x.Path] = @{ Co = $co; Signed = $signed; St = $st }
                }
                $c = $sigCache[$x.Path]
                $x.Company = (ConvertTo-TULpAscii $c.Co).Trim(); $x.Signed = $c.Signed; $x.SignerStatus = $c.St
            }
        } catch {}
    }

    $top = @($all | Sort-Object @{ Expression = { $_.CpuAvg + $_.GpuAvg / 2 + $_.DiskMBs } } -Descending | Select-Object -First 10)
    $TU_Info.LiveTopProcesses = @($top | ForEach-Object {
        @{ Name = $_.Name; Path = $_.Path; CpuPct = $_.CpuAvg; MaxCpuPct = $_.CpuMax; GpuPct = $_.GpuAvg; DiskMBs = $_.DiskMBs; MemMB = $_.MemMB;
           Company = $_.Company; Signed = $_.Signed; CommandLine = (ConvertTo-TULpAscii $_.Cmd); Services = $_.Services }
    })
    try {
        $all | Sort-Object CpuAvg -Descending | Select-Object Name, CpuAvg, CpuMax, GpuAvg, GpuMax, DiskMBs, MemMB, Company, Signed, SignerStatus, Services, Path,
            @{ n = 'PIDs'; e = { ($_.Pids -join ' ') } }, @{ n = 'CommandLine'; e = { ConvertTo-TULpAscii $_.Cmd } } |
            Export-Csv -Path (Join-Path $TU_Root 'evidence-processes.csv') -NoTypeInformation -Encoding ASCII
    } catch {}
    Write-TU ("At rest: CPU {0}%, drive busy {1}%, driver interrupt time {2}% DPC + {3}% interrupts ({4} samples)" -f $M.IdleCpuPct, $M.DiskBusyPct, $M.DpcPct, $M.InterruptPct, $samples) 'White'
    $fmtP = { param($p) $t = ("{0} ({1}% CPU avg, {2}% peak" -f $p.Name, $p.CpuAvg, $p.CpuMax); if ($p.GpuAvg -ge 5) { $t += (", {0}% GPU" -f $p.GpuAvg) }; if ($p.DiskMBs -ge 1) { $t += (", {0} MB/s disk" -f $p.DiskMBs) }; $t += (", {0} MB RAM)" -f $p.MemMB); return $t }

    # ---- 2a. crypto-miner / malware heuristics ----
    $sysNames = 'svchost|csrss|lsass|services|smss|wininit|winlogon|explorer|dwm|spoolsv|taskhostw|conhost|rundll32|dllhost|sihost|ctfmon|runtimebroker|searchindexer|audiodg|msmpeng|wmiprvse|fontdrvhost'
    $minerName = '(?i)(xmrig|nicehash|miner|nanominer|t-rex|phoenixminer|lolminer|gminer|cpuminer|ethminer|xmr-stak|nbminer|teamredminer|srbminer)'
    $minerCmd  = '(?i)(stratum\+(tcp|ssl|tls)|--donate-level|--coin[ =]|--algo[ =]|nicehash|[a-z0-9]pool\.[a-z]|\bpool\.[a-z]|--pool|-o\s+\S+:\d{3,5})'
    $neverKill = '(?i)^(system|registry|memory compression|secure system|smss|csrss|wininit|winlogon|services|lsass|lsaiso|svchost|dwm|explorer|msmpeng|nissrv|searchindexer|audiodg|spoolsv|fontdrvhost|sihost|ctfmon)$'
    $winDir = ''; try { $winDir = [IO.Path]::GetFullPath($env:windir).TrimEnd('\') } catch {}
    $quarantine = Join-Path $TU_Root 'Quarantine'
    $malware = @()
    foreach ($x in $cand.Values) {
        $reasons = @()
        $busy = ($x.CpuAvg -gt 30 -or $x.GpuAvg -gt 30)
        $susLoc = Test-TULpSuspiciousLocation $x.Path
        $nameHit = ($x.Name -match $minerName) -or ($x.Path -and ([IO.Path]::GetFileName($x.Path) -match $minerName))
        $cmdHit = ($x.Cmd -and $x.Cmd -match $minerCmd)
        $masq = $false
        if ($x.Path -and $winDir -and ($x.Name -match "^($sysNames)$") -and -not $x.Path.StartsWith($winDir + '\', [StringComparison]::OrdinalIgnoreCase)) { $masq = $true }
        if ($nameHit) { $reasons += 'its name matches a known crypto-mining program' }
        if ($cmdHit) { $reasons += 'its command line contains mining-pool settings' }
        if ($masq) { $reasons += "it pretends to be the Windows program '$($x.Name)' but runs from $($x.Path)" }
        if ($susLoc) { $reasons += "it runs from a folder real programs rarely use ($($x.Path))" }
        if ($x.Path -and $x.Signed -eq $false) { $reasons += "it has no valid digital signature ($($x.SignerStatus))" }
        $isMal = $false
        $active = ($x.CpuAvg -gt 10 -or $x.GpuAvg -gt 10)
        if (($nameHit -or $cmdHit) -and ($active -or $susLoc)) { $isMal = $true }
        elseif ($masq -and $x.Signed -ne $true) { $isMal = $true }
        elseif ($busy -and $susLoc -and $x.Signed -ne $true) { $isMal = $true }
        if ($x.Name -match $neverKill -and -not $masq) { $isMal = $false }
        if ($isMal) {
            $malware += @{ P = $x; Reasons = $reasons; SusLoc = $susLoc }
        } elseif ($busy -and $x.Path -and $x.Signed -eq $false) {
            $problems.Add(("SUSPICIOUS (not touched): {0} has no valid signature and used the processor/graphics at rest. Path: {1}. Check it at virustotal.com if you do not recognise it." -f (& $fmtP $x), $x.Path))
        }
    }
    foreach ($mw in $malware) {
        $x = $mw.P
        $ev = (& $fmtP $x) + '; ' + ($mw.Reasons -join '; ')
        $hash = ''
        try { if ($x.Path -and (Test-Path -LiteralPath $x.Path)) { $hash = (Get-FileHash -LiteralPath $x.Path -Algorithm SHA256 -ErrorAction Stop).Hash } } catch {}
        Write-TU ("Possible crypto-miner / malware: {0}" -f $ev) 'Red'
        try { [IO.File]::AppendAllText((Join-Path $TU_Root 'evidence-malware.txt'), (ConvertTo-TULpAscii ("{0}`r`nName: {1}`r`nPath: {2}`r`nSHA256: {3}`r`nCommand line: {4}`r`nCompany: {5}`r`nSignature: {6}`r`nPIDs: {7}`r`nEvidence: {8}`r`n`r`n" -f (Get-Date), $x.Name, $x.Path, $hash, $x.Cmd, $x.Company, $x.SignerStatus, ($x.Pids -join ' '), $ev)), [Text.Encoding]::ASCII) } catch {}
        $acts = @()
        # stop every process with that name/path
        foreach ($id in $x.Pids) { try { Stop-Process -Id $id -Force -ErrorAction Stop; $acts += "stopped PID $id" } catch {} }
        if ($x.Path) { try { Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $x.Path } | Stop-Process -Force -ErrorAction SilentlyContinue } catch {} }
        # Defender scan of the file (or its folder unless that folder is a broad root)
        if ($x.Path) {
            $mp = Join-Path $env:ProgramFiles 'Windows Defender\MpCmdRun.exe'
            if (Test-Path -LiteralPath $mp) {
                $target = $x.Path
                try {
                    $dir = Split-Path -Parent $x.Path
                    $broad = ($dir -match '(?i)\\(appdata\\(local|roaming|locallow)|temp|programdata|users\\public|windows\\temp)$') -or ($dir -match '(?i)^[a-z]:\\[^\\]*$')
                    if (-not $broad) { $target = $dir }
                } catch {}
                $rc = Invoke-Exe $mp ("-Scan -ScanType 3 -File `"$target`"") 10
                $acts += "Microsoft Defender scanned '$target' (result code $rc; 2 = threat found and handled)"
            }
        }
        # quarantine if still there, unsigned and in a malware-typical folder
        if ($x.Path -and (Test-Path -LiteralPath $x.Path) -and $x.Signed -ne $true -and $mw.SusLoc) {
            try {
                New-Item -ItemType Directory -Path $quarantine -Force | Out-Null
                Start-Sleep -Milliseconds 500
                $dest = Join-Path $quarantine (([IO.Path]::GetFileName($x.Path)) + '.' + ($hash.Substring(0, [math]::Min(8, $hash.Length))) + '.quarantined')
                Move-Item -LiteralPath $x.Path -Destination $dest -Force -ErrorAction Stop
                [IO.File]::AppendAllText((Join-Path $quarantine 'quarantine-log.txt'), (ConvertTo-TULpAscii ("{0}  {1}  ->  {2}  SHA256 {3}`r`n" -f (Get-Date), $x.Path, $dest, $hash)), [Text.Encoding]::ASCII)
                $acts += "moved the file to quarantine ($dest)"
                Add-Undo "Suspected miner '$($x.Path)' was moved to '$dest'. If it was a real program, move it back and remove the .quarantined ending."
            } catch { $acts += "could not move the file ($($_.Exception.Message))" }
        } elseif ($x.Path -and -not (Test-Path -LiteralPath $x.Path)) { $acts += 'the file is gone (removed by Defender)' }
        if ($x.Path -and $mw.SusLoc -and $x.Signed -ne $true) {
            try { New-Item -ItemType Directory -Path $quarantine -Force | Out-Null } catch {}
            $acts += @(Remove-TULpPersistence $x.Path $quarantine)
        }
        $msg = "Possible CRYPTO-MINER / MALWARE found: $ev. SHA256 $hash. Actions: " + ($acts -join '; ') + '. Run a full Microsoft Defender Offline scan and change your important passwords from another device if you did not install this.'
        $problems.Add($msg)
        foreach ($a in $acts) { $fixed.Add("$($x.Name): $a") }
        Add-Finding $msg
        if ($acts.Count -gt 0) { Add-Action ("Stopped and contained a suspected crypto-miner/malware: $($x.Name) ($($x.Path))") }
        _lpbn 99 ("Hidden program eating the processor: $($x.Name) (likely a crypto-miner)") `
            ("Measured at rest: $ev. A miner uses the processor or graphics chip flat out all the time, so games and web pages get only what is left - this matches 'it was fast, then suddenly slow'.") `
            'The tool stopped it, had Microsoft Defender scan it and moved it to quarantine with its auto-start entries removed. Also run Windows Security > Virus & threat protection > Scan options > Microsoft Defender Offline scan, and uninstall any "free" program installed around when it got slow.' 'Free'
    }
    $TU_Info.ThreatsFound = [int]$TU_Info.ThreatsFound + $malware.Count

    # ---- 2b. idle CPU / known heavy apps ----
    $known = @(
        @{ R = '^MsMpEng$|^NisSrv$|^MpDefenderCoreService$'; W = 'Microsoft Defender antivirus scanning'; D = 'This is a scan in progress; the tool limits Defender to 25% CPU later in the run.' },
        @{ R = '^Search(Indexer|ProtocolHost|FilterHost)$'; W = 'Windows Search indexing files'; D = 'Normally settles after a few hours; if it never does, rebuild the index (Settings > Privacy & security > Searching Windows > Advanced indexing options > Advanced > Rebuild).' },
        @{ R = '^(TiWorker|TrustedInstaller|wuauclt|MoUsoCoreWorker|UsoClient|WaaSMedicAgent|SIHClient|musnotification)$'; W = 'Windows Update installing'; D = 'The tool runs Windows Update to completion; afterwards this stops.' },
        @{ R = '^OneDrive'; W = 'OneDrive syncing'; D = 'If it syncs constantly, pause syncing or exclude big folders (OneDrive settings > Account > Choose folders).' },
        @{ R = '^msedgewebview2$'; W = 'Edge WebView (used by Widgets, Teams, launchers and others)'; D = 'Close Widgets/Teams/launchers from the tray; disable Widgets on the taskbar.' },
        @{ R = '(?i)armoury|^asus|lightingservice|^ROGLiveService|icue|razer|steelseries|^MSI|dragon ?center|^Lenovo|^LSA|vantage|^HP[A-Z]|omen|^Dell|SupportAssist|Nahimic|^Killer|^RtkAudUService'; W = 'Laptop-maker / RGB utility'; D = 'These helpers often loop after an update. Update or uninstall the utility from the maker''s website (keep only the driver).' },
        @{ R = '(?i)^mc|^mfe|mcafee|^Norton|^ns$|^NortonSecurity|^Avast|^AVG|^avp|^bdservicehost|^ekrn'; W = 'Third-party antivirus'; D = 'Running a second antivirus on top of Windows Defender slows everything. Uninstall it (Windows Defender is enough).' },
        @{ R = '(?i)^EpicGames|^steamwebhelper$|^Steam$|^Battle\.net|^EADesktop|^Origin|^RiotClient|^vgc$|^Overwolf|^Discord$|^upc$|^GalaxyClient'; W = 'Game launcher running in the background'; D = 'Stop it starting with Windows (Task Manager > Startup apps) and close it from the tray when not gaming.' },
        @{ R = '^System$'; W = 'Windows kernel / drivers'; D = 'High CPU in "System" at rest usually means a misbehaving driver - see the driver interrupt (DPC) measurement.' },
        @{ R = '^Memory Compression$'; W = 'Windows compressing memory because RAM is full'; D = 'Close programs or add RAM.' },
        @{ R = '^WmiPrvSE$'; W = 'WMI provider (partly this tool''s own measurements)'; D = 'If it stays high after the tool finishes, a program is polling the system constantly.' },
        @{ R = '^CompatTelRunner$|^DiagTrack'; W = 'Windows telemetry compatibility scan'; D = 'The tool turns down telemetry later.' },
        @{ R = '^svchost$'; W = 'Windows service host'; D = 'See the services listed.' }
    )
    $knownOf = { param($n) foreach ($k in $known) { if ($n -match $k.R) { return $k } }; return $null }
    $heavy = @($all | Where-Object { $_.CpuAvg -ge 10 -or $_.GpuAvg -ge 25 -or $_.DiskMBs -ge 5 } | Sort-Object CpuAvg -Descending)
    foreach ($x in $heavy) {
        if (@($malware | Where-Object { $_.P.Name -eq $x.Name }).Count -gt 0) { continue }
        $k = & $knownOf $x.Name
        $desc = & $fmtP $x
        if ($x.Services) { $desc += " [services: $($x.Services)]" }
        if ($k) { $problems.Add(("BUSY AT REST: {0} = {1}. {2}" -f $desc, $k.W, $k.D)) }
        else {
            $who = $x.Company; if (-not $who) { $who = 'unknown maker' }
            $problems.Add(("BUSY AT REST: {0} - {1}, {2}. Path: {3}" -f $desc, $who, $(if ($x.Signed -eq $true) { 'signed' } elseif ($x.Signed -eq $false) { 'NOT signed' } else { 'signature unknown' }), $x.Path))
        }
    }
    if ($M.IdleCpuPct -ne $null -and $M.IdleCpuPct -gt 25) {
        $names = @($all | Sort-Object CpuAvg -Descending | Select-Object -First 3 | ForEach-Object { & $fmtP $_ }) -join '; '
        _lpbn 90 ("The processor is busy even when nobody uses the laptop ($($M.IdleCpuPct)% at rest)") `
            ("Measured over $duration seconds at rest: total CPU $($M.IdleCpuPct)%. Biggest users: $names. Whatever is running in the background is taking that share away from games and the browser.") `
            'See "PROBLEMS FOUND" in the report for what each program is and what to do; the tool removes junk/startup programs later in the run.' 'Free'
    }
    $dk = @($all | Where-Object { $_.DiskMBs -ge 1 } | Sort-Object DiskMBs -Descending | Select-Object -First 3 | ForEach-Object { & $fmtP $_ }) -join '; '
    if ($M.DiskBusyPct -ne $null -and $M.DiskBusyPct -gt 50) {
        _lpbn 80 ("The drive is busy at rest ($($M.DiskBusyPct)% of the time)") `
            ("Measured over $duration seconds at rest: the drive was busy $($M.DiskBusyPct)% of the time. Top users: $dk. Every click has to wait for the drive.") `
            'See the report for what was using the drive; if it is Windows Update/Search/Defender it settles after the tool finishes.' 'Free'
    }

    # ---- 2c. DPC / interrupt time (misbehaving driver) ----
    $dpcTot = 0.0; if ($M.DpcPct -ne $null) { $dpcTot += $M.DpcPct }; if ($M.InterruptPct -ne $null) { $dpcTot += $M.InterruptPct }
    $M.DpcIntTotal = [math]::Round($dpcTot, 1)
    if ($dpcTot -gt 5) {
        $problems.Add(("DRIVER PROBLEM: the processor spent {0}% of its time in driver code at rest (DPC {1}%, interrupts {2}%; normal is under 1-2%). A driver (often Wi-Fi, audio, ACPI/battery, storage or graphics) is misbehaving." -f $M.DpcIntTotal, $M.DpcPct, $M.InterruptPct))
        _lpbn 92 ("A misbehaving driver is stealing processor time ($($M.DpcIntTotal)% at rest)") `
            ("Measured: $($M.DpcPct)% DPC + $($M.InterruptPct)% interrupt time at rest (healthy laptops: under 1-2%). This causes stutter in games, crackling audio and sluggish everything, and often appears after a driver update.") `
            'Download LatencyMon (free, resplendence.com/latencymon), run it 5 minutes, and it names the driver (e.g. ndis.sys = network, ACPI.sys = battery/BIOS, nvlddmkm.sys = NVIDIA). Update or roll back that driver in Device Manager > Properties > Driver > Roll Back Driver; also install the latest chipset/Wi-Fi/audio drivers from the laptop maker.' 'Free'
    }

    # ---- 2d. graphics driver health ----
    $gpuBroken = $false
    try {
        $vcs = @(Get-CimInstance Win32_VideoController -ErrorAction Stop)
        $pnp = @(Get-CimInstance Win32_PnPEntity -Filter "PNPClass='Display'" -ErrorAction SilentlyContinue)
        $bad = @()
        foreach ($v in $vcs) {
            if ([string]$v.Name -match 'Basic Display|Basic Render' -or ($v.Status -and [string]$v.Status -ne 'OK') -or ([int]$v.ConfigManagerErrorCode -ne 0)) {
                $bad += @{ Name = [string]$v.Name; Id = [string]$v.PNPDeviceID; Code = [int]$v.ConfigManagerErrorCode; Status = [string]$v.Status }
            }
        }
        foreach ($p in $pnp) {
            if ([int]$p.ConfigManagerErrorCode -ne 0 -and -not (@($bad | Where-Object { $_.Id -eq [string]$p.PNPDeviceID }).Count)) {
                $bad += @{ Name = [string]$p.Name; Id = [string]$p.PNPDeviceID; Code = [int]$p.ConfigManagerErrorCode; Status = [string]$p.Status }
            }
        }
        if ($bad.Count -gt 0) {
            $gpuBroken = $true
            $rc = -1; try { $rc = Invoke-Exe 'pnputil.exe' '/scan-devices' 3 } catch {}
            $fixed.Add("Asked Windows to re-detect hardware and reinstall missing drivers (pnputil /scan-devices, code $rc).")
            foreach ($b in $bad) {
                $vendor = 'your laptop maker'; $link = 'the laptop maker''s support page (search the model number + "drivers")'
                if ($b.Id -match 'VEN_8086') { $vendor = 'Intel'; $link = 'https://www.intel.com/content/www/us/en/support/detect.html' }
                elseif ($b.Id -match 'VEN_10DE') { $vendor = 'NVIDIA'; $link = 'https://www.nvidia.com/Download/index.aspx' }
                elseif ($b.Id -match 'VEN_1002|VEN_1022') { $vendor = 'AMD'; $link = 'https://www.amd.com/en/support/download/drivers.html' }
                $codeTxt = "error code $($b.Code)"; if ($b.Code -eq 22) { $codeTxt = 'DISABLED (code 22)' } elseif ($b.Code -eq 43) { $codeTxt = 'stopped by Windows after it failed (code 43)' } elseif ($b.Code -eq 28) { $codeTxt = 'no driver installed (code 28)' }
                $ev = "'$($b.Name)' ($($b.Id)) status $($b.Status), $codeTxt"
                $problems.Add("GRAPHICS DRIVER BROKEN: $ev. Vendor: $vendor. Download: $link")
                Add-Finding ("The graphics chip is not working properly: $ev. Without a working graphics driver NOTHING is hardware-accelerated - games, videos and web pages all run on the processor. Install the $vendor graphics driver from $link (or the laptop maker's support page), then restart.")
                _lpbn 97 ("The graphics driver is broken ($vendor)") `
                    ("Measured: $ev. Windows is drawing everything with the processor, which makes games AND web browsing slow - and it typically starts after a failed Windows/driver update, which matches the sudden slowdown.") `
                    ("Install the latest $vendor graphics driver: $link (or from the laptop maker's support page). If the device shows code 22, enable it in Device Manager > Display adapters.") 'Free'
            }
        }
    } catch {}

    # ---- 2e. power caps ----
    try {
        $pt = Get-TULpPowerSetting 'SUB_PROCESSOR' 'PROCTHROTTLEMAX'
        if ($pt) {
            $M.ProcMaxAC = $pt.AC; $M.ProcMaxDC = $pt.DC
            if ($pt.AC -lt 100) {
                $old = $pt.AC
                & powercfg.exe /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX 100 2>&1 | Out-Null
                & powercfg.exe /setactive SCHEME_CURRENT 2>&1 | Out-Null
                $chk = Get-TULpPowerSetting 'SUB_PROCESSOR' 'PROCTHROTTLEMAX'
                $okTxt = 'set to 100%'; if (-not $chk -or $chk.AC -ne 100) { $okTxt = 'could not be changed' }
                $problems.Add("POWER CAP: the power plan limited the processor to $old% of its speed when plugged in ($okTxt).")
                if ($okTxt -eq 'set to 100%') {
                    $fixed.Add("Power plan processor limit (plugged in) raised from $old% to 100%.")
                    Add-Action "Removed the power-plan cap that held the processor at $old% speed when plugged in."
                    Add-Undo "To restore the processor cap: powercfg /setacvalueindex SCHEME_CURRENT SUB_PROCESSOR PROCTHROTTLEMAX $old ; powercfg /setactive SCHEME_CURRENT"
                }
                _lpbn 95 ("The power plan was capping the processor at $old% speed") `
                    ("Measured: 'Maximum processor state' (plugged in) = $old% in the active power plan. Some apps/'battery savers' set this and it silently slows everything.") `
                    ("Fixed automatically (now 100%). If it comes back, uninstall the battery/power utility that changes it.") 'Free'
            }
            if ($pt.DC -lt 100) { $problems.Add("On battery the power plan limits the processor to $($pt.DC)% (left as is; plug in for games).") }
        }
        $es = Get-TULpPowerSetting 'SUB_ENERGYSAVER' 'ESBATTTHRESHOLD'
        if ($es -and $es.DC -ge 100) { $problems.Add("Battery saver is set to switch on at $($es.DC)% battery, i.e. ALWAYS on battery. Settings > System > Power & battery > Battery saver - set it to 20%.") }
        $schemeOut = [string](& powercfg.exe /getactivescheme 2>$null)
        if ($schemeOut -match 'a1841308-3541-4fab-bc81-f71556f20b4a') { $problems.Add('The active power plan is "Power saver" (the tool switches to a faster plan later).') }
        $ptk = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power\PowerThrottling'
        if (Test-Path $ptk) {
            $v = (Get-ItemProperty $ptk -ErrorAction SilentlyContinue).PowerThrottlingOff
            if ($v -ne $null) { $M.PowerThrottlingOff = $v }
        }
    } catch {}

    # ---- 2f. memory pressure / leaks ----
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $ramBytes = [double]$os.TotalVisibleMemorySize * 1KB
        $mem = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
        if ($ramBytes -gt 0) {
            $M.CommitPctOfRam = [math]::Round(100.0 * [double]$mem.CommittedBytes / $ramBytes, 0)
            if ($M.CommitPctOfRam -gt 90) {
                $big = @($all | Sort-Object MemMB -Descending | Select-Object -First 3 | ForEach-Object { "$($_.Name) $($_.MemMB) MB" }) -join ', '
                $problems.Add("MEMORY FULL: programs have reserved $($M.CommitPctOfRam)% of the RAM at rest. Biggest: $big.")
                _lpbn 85 ("Memory is full at rest ($($M.CommitPctOfRam)% of RAM committed)") ("Measured at rest. Biggest users: $big. Windows has to swap to the drive, which makes everything stutter.") 'Close or uninstall the biggest users; add RAM if it is 8 GB or less.' 'Free (RAM upgrade ~25-60 USD)'
            }
        }
    } catch {}
    foreach ($x in @($all | Where-Object { $_.MemMB -gt 1536 -and $_.Name -notmatch '^(chrome|msedge|firefox|brave|opera|Memory Compression|System|vmmem.*|MsMpEng)$' })) {
        $problems.Add(("MEMORY HOG: a single program '{0}' holds {1} MB of private memory at rest (possible memory leak). Path: {2}" -f $x.Name, $x.MemMB, $x.Path))
        _lpbn 70 ("$($x.Name) is holding $($x.MemMB) MB of memory at rest") ("Measured over $duration s at rest. A program this big while idle usually leaks memory, which pushes everything else out to the slow drive.") "Restart or update $($x.Name); uninstall it if you do not need it." 'Free'
    }

    # ---- 2g. browsers ----
    $hwFixed = @()
    foreach ($b in @(@{ N = 'Chrome'; Proc = 'chrome'; LS = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data\Local State'); Pol = 'HKLM:\SOFTWARE\Policies\Google\Chrome'; RegPol = 'HKLM\SOFTWARE\Policies\Google\Chrome' },
                     @{ N = 'Edge'; Proc = 'msedge'; LS = (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data\Local State'); Pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'; RegPol = 'HKLM\SOFTWARE\Policies\Microsoft\Edge' })) {
        try {
            $bp = @($all | Where-Object { $_.Name -eq $b.Proc })
            if ($bp.Count -gt 0) {
                $cnt = 0; try { $cnt = @(Get-Process -Name $b.Proc -ErrorAction SilentlyContinue).Count } catch {}
                $M[$b.N + 'Procs'] = $cnt; $M[$b.N + 'MemMB'] = $bp[0].MemMB
                if ($bp[0].MemMB -gt 1500 -or $cnt -gt 30) { $problems.Add(("{0}: {1} processes holding {2} MB RAM at rest - too many tabs/extensions. Remove extensions you do not use (especially 'coupon', 'PDF', 'search' ones)." -f $b.N, $cnt, $bp[0].MemMB)) }
            }
            $disabled = $false; $why = ''
            if (Test-Path -LiteralPath $b.LS) {
                $js = [IO.File]::ReadAllText($b.LS)
if ($js -match '"hardware_acceleration_mode_previous"\s*:\s*false') { $disabled = $true; $why = 'Local State hardware_acceleration_mode_previous=false' }
            }
            $polV = $null; try { $polV = (Get-ItemProperty -Path $b.Pol -ErrorAction Stop).HardwareAccelerationModeEnabled } catch {}
            if ($polV -ne $null -and [int]$polV -eq 0) { $disabled = $true; $why = "policy HardwareAccelerationModeEnabled=0" }
            if ($disabled) {
                if (-not $gpuBroken) {
                    Backup-RegKey $b.RegPol
                    Set-Reg $b.Pol 'HardwareAccelerationModeEnabled' 1
                    $hwFixed += $b.N
                    $fixed.Add("$($b.N): turned hardware acceleration back on (was off: $why).")
                    Add-Action "Turned $($b.N) hardware acceleration back on (it was off, so video and web pages were drawn by the processor)."
                    Add-Undo "$($b.N) hardware acceleration is forced on by policy (the browser may say 'managed by your organization'). To undo: delete value HardwareAccelerationModeEnabled under $($b.RegPol)."
                    $problems.Add("$($b.N) HARDWARE ACCELERATION WAS OFF ($why) - fixed.")
                } else {
                    $problems.Add("$($b.N) hardware acceleration is off ($why); left alone because the graphics driver is broken - fix the driver first, then turn it on in $($b.N) Settings > System.")
                }
            }
        } catch {}
    }
    if ($hwFixed.Count -gt 0) {
        _lpbn 75 ("Browser hardware acceleration was switched off ($($hwFixed -join ', '))") 'With it off, every web page and video is drawn by the processor instead of the graphics chip, which makes browsing slow and choppy.' 'Fixed automatically (turned back on by policy).' 'Free'
    }

    # ---- 4. text block ----
    try {
        $L = New-Object System.Collections.Generic.List[string]
        $L.Add(("WHAT IS USING THE LAPTOP RIGHT NOW (measured over {0} s at idle)" -f $duration))
        $L.Add('================================================================')
        $L.Add(("  Total CPU at rest: {0}%   Drive busy: {1}%   Driver time (DPC+interrupts): {2}%   {3} samples, {4} threads" -f $M.IdleCpuPct, $M.DiskBusyPct, $M.DpcIntTotal, $samples, $logical))
        $L.Add('')
        $L.Add(("  {0,-26} {1,7} {2,7} {3,6} {4,8} {5,8}  {6}" -f 'Program', 'CPU avg', 'CPU max', 'GPU', 'Disk MB/s', 'RAM MB', 'Signed / maker'))
        $L.Add(("  {0,-26} {1,7} {2,7} {3,6} {4,8} {5,8}  {6}" -f '-------', '-------', '-------', '---', '--------', '------', '--------------'))
        foreach ($x in $top) {
            $sg = '?'; if ($x.Signed -eq $true) { $sg = 'yes' } elseif ($x.Signed -eq $false) { $sg = 'NO' }
            $nm = $x.Name; if ($nm.Length -gt 26) { $nm = $nm.Substring(0, 26) }
            $L.Add(("  {0,-26} {1,6}% {2,6}% {3,5}% {4,8} {5,8}  {6} / {7}" -f $nm, $x.CpuAvg, $x.CpuMax, $x.GpuAvg, $x.DiskMBs, $x.MemMB, $sg, $x.Company))
        }
        $L.Add('  (CPU % is of the whole processor. Full list: ' + (Join-Path $TU_Root 'evidence-processes.csv') + ')')
        $L.Add('')
        $L.Add('PROBLEMS FOUND')
        $L.Add('--------------')
        if ($problems.Count -eq 0) { $L.Add('  Nothing abnormal running at rest: no miner, no runaway program, drivers and power settings OK.') }
        foreach ($p in $problems) { $L.Add('  - ' + $p) }
        $L.Add('')
        $L.Add('FIXED AUTOMATICALLY')
        $L.Add('-------------------')
        if ($fixed.Count -eq 0) { $L.Add('  Nothing needed fixing here.') }
        foreach ($f in $fixed) { $L.Add('  - ' + $f) }
        $L.Add('')
        $TU_Info.LiveProfileText = ConvertTo-TULpAscii ($L -join "`r`n")
    } catch { $TU_Info.LiveProfileText = "WHAT IS USING THE LAPTOP RIGHT NOW`r`n  (could not format: $($_.Exception.Message))`r`n" }

    # ---- prepend proven bottlenecks ----
    try {
        if ($newBn.Count -gt 0) {
            $mine = @($newBn | Sort-Object { $_.Score } -Descending | ForEach-Object {
                @{ Title = (ConvertTo-TULpAscii $_.Title); Explain = (ConvertTo-TULpAscii $_.Explain); Fix = (ConvertTo-TULpAscii $_.Fix); Cost = (ConvertTo-TULpAscii $_.Cost) } })
            $old = @($TU_Info.Bottlenecks | Where-Object { $_ -and $_.Title -ne 'No hardware bottleneck found' })
            $TU_Info.Bottlenecks = @($mine + $old)
            $h = 'Main reason this laptop is slow: ' + $mine[0].Title
            if ($TU_Info.Bottlenecks.Count -gt 1) { $h += (" (plus {0} other problem{1} below)" -f ($TU_Info.Bottlenecks.Count - 1), $(if ($TU_Info.Bottlenecks.Count -gt 2) { 's' } else { '' })) }
            $TU_Info.VerdictHeadline = $h + '.'
            Write-TU ("VERDICT (live): " + $TU_Info.VerdictHeadline) 'Cyan'
        }
    } catch {}
    foreach ($p in $problems) { Write-TU $p 'White' }
}

function Get-LiveProfileReportText {
    try { if ($TU_Info.LiveProfileText) { return [string]$TU_Info.LiveProfileText } } catch {}
    return ''
}
