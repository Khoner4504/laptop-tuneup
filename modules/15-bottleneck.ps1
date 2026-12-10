# ============================================================================
#  15-bottleneck: MEASURE what is really holding this laptop back
#  (CPU throttling under load, drive speed, memory pressure, graphics, power)
#  and turn it into a plain-English verdict with what to buy / do.
#  Runs right after Invoke-Diagnostics. About 2-3 minutes in total.
# ============================================================================

# ---------- small helpers (prefixed TUBn to avoid clashes) ----------

function ConvertTo-TUBnAscii([string]$Text) {
    if ($null -eq $Text) { return '' }
    return ($Text -replace '[^\x09\x0A\x0D\x20-\x7E]', '?')
}

function ConvertTo-TUBnDouble([string]$Text) {
    $v = 0.0
    $t = ([string]$Text).Trim() -replace ',', '.'
    if ([double]::TryParse($t, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

function Get-TUBnAverage($Values) {
    $a = @($Values | Where-Object { $_ -ne $null })
    if ($a.Count -eq 0) { return $null }
    return [math]::Round((($a | Measure-Object -Average).Average), 0)
}

# Short-test mode (CI / capped timeouts): keep everything brief.
function Test-TUBnShort { return [bool]($Global:TU_MaxTimeoutMin -and $Global:TU_MaxTimeoutMin -gt 0) }

# Highest temperature (C) Windows will tell us, or $null. Tries two sources.
function Get-TUBnTempC {
    $max = $null
    try {
        foreach ($t in @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop)) {
            $c = [math]::Round(($t.CurrentTemperature / 10.0) - 273.15, 0)
            if ($c -gt 0 -and $c -lt 130 -and ($max -eq $null -or $c -gt $max)) { $max = $c }
        }
    } catch {}
    if ($max -eq $null) {
        try {
            foreach ($t in @(Get-CimInstance Win32_PerfFormattedData_Counters_ThermalZoneInformation -ErrorAction Stop)) {
                $k = 0.0
                if ($t.HighPrecisionTemperature) { $k = $t.HighPrecisionTemperature / 10.0 } elseif ($t.Temperature) { $k = [double]$t.Temperature }
                if ($k -le 0) { continue }
                $c = [math]::Round($k - 273.15, 0)
                if ($c -gt 0 -and $c -lt 130 -and ($max -eq $null -or $c -gt $max)) { $max = $c }
            }
        } catch {}
    }
    return $max
}

# One CPU sample: @{ Perf; Util; Time } (any can be $null). $Mode is [ref] 'Counter' or 'Cim'.
function Get-TUBnCpuSample([ref]$Mode, [int]$IntervalSec = 2) {
    $r = @{ Perf = $null; Util = $null; Time = $null }
    if ($Mode.Value -eq 'Counter') {
        try {
            # '% Processor Utility' does not exist on older builds; if the combined query fails, retry without it once.
            if (-not $Global:TU_BnCpuPaths) {
                $Global:TU_BnCpuPaths = @('\Processor Information(_Total)\% Processor Performance',
                                          '\Processor Information(_Total)\% Processor Utility',
                                          '\Processor(_Total)\% Processor Time')
            }
            $s = Get-Counter -Counter $Global:TU_BnCpuPaths -SampleInterval $IntervalSec -MaxSamples 1 -ErrorAction SilentlyContinue
            if ((-not $s -or -not $s.CounterSamples) -and $Global:TU_BnCpuPaths.Count -eq 3) {
                $Global:TU_BnCpuPaths = @($Global:TU_BnCpuPaths[0], $Global:TU_BnCpuPaths[2])
                $s = Get-Counter -Counter $Global:TU_BnCpuPaths -SampleInterval $IntervalSec -MaxSamples 1 -ErrorAction SilentlyContinue
            }
            if ($s -and $s.CounterSamples) {
                foreach ($cs in $s.CounterSamples) {
                    $p = [string]$cs.Path
                    if ($p -like '*% processor performance') { $r.Perf = [double]$cs.CookedValue }
                    elseif ($p -like '*% processor utility') { $r.Util = [double]$cs.CookedValue }
                    elseif ($p -like '*% processor time')    { $r.Time = [double]$cs.CookedValue }
                }
            }
        } catch {}
        if ($r.Perf -eq $null) { $Mode.Value = 'Cim'; Write-TU 'Speed counters not available in this Windows language - using the WMI fallback.' 'DarkGray' }
        else { return $r }
    }
    try {
        Start-Sleep -Seconds $IntervalSec
        $c = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop | Select-Object -First 1
        if ($c) {
            $r.Perf = [double]$c.PercentProcessorPerformance
            if ($c.PSObject.Properties.Name -contains 'PercentProcessorUtility') { $r.Util = [double]$c.PercentProcessorUtility }
            $r.Time = [double]$c.PercentProcessorTime
        }
    } catch {}
    return $r
}

# Run winsat disk with a timeout; returns its text output (string) or ''.
function Invoke-TUBnWinsatDisk([string]$Drive, [int]$TimeoutMin = 4) {
    if ((Test-TUBnShort) -and $TimeoutMin -gt $Global:TU_MaxTimeoutMin) { $TimeoutMin = $Global:TU_MaxTimeoutMin }
    $exe = Join-Path $env:windir 'Sysnative\winsat.exe'
    if (-not (Test-Path -LiteralPath $exe)) { $exe = Join-Path $env:windir 'System32\winsat.exe' }
    if (-not (Test-Path -LiteralPath $exe)) { Write-TU 'winsat (Windows built-in benchmark) is not available.' 'DarkGray'; return '' }
    $out = Join-Path $env:TEMP ('tu_winsat_' + [guid]::NewGuid().ToString('N') + '.txt')
    $err = $out + '.err'
    try {
        Write-TU "Measuring drive speed with the Windows benchmark (up to $TimeoutMin min)..." 'DarkGray'
        $p = Start-Process -FilePath $exe -ArgumentList ("disk -drive {0}" -f $Drive.ToLower()) -NoNewWindow -PassThru `
                -RedirectStandardOutput $out -RedirectStandardError $err -ErrorAction Stop
        $null = $p.Handle
        if (-not $p.WaitForExit($TimeoutMin * 60000)) {
            try { $p.Kill() } catch {}
            Write-TU 'The drive benchmark took too long and was stopped.' 'Yellow'
        }
        $txt = ''
        if (Test-Path -LiteralPath $out) { $txt += [IO.File]::ReadAllText($out) }
        if (Test-Path -LiteralPath $err) { $txt += "`n" + [IO.File]::ReadAllText($err) }
        return $txt
    } catch { Write-TU "Could not run winsat: $($_.Exception.Message)" 'DarkYellow'; return '' }
    finally { Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue }
}

# Fallback drive test with a 256 MB temp file. Returns @{ SeqReadMBs; SeqWriteMBs; RandReadMBs } (values may be $null).
function Invoke-TUBnFileDiskTest {
    $res = @{ SeqReadMBs = $null; SeqWriteMBs = $null; RandReadMBs = $null }
    $sizeMB = 256
    if (Test-TUBnShort) { $sizeMB = 64 }
    try { if ((Get-FreeGB) -lt 2) { Write-TU 'Not enough free space for the drive speed test - skipped.' 'DarkGray'; return $res } } catch {}
    $file = Join-Path $env:TEMP ('tu_disktest_' + [guid]::NewGuid().ToString('N') + '.bin')
    $noBuffering = [IO.FileOptions]0x20000000   # FILE_FLAG_NO_BUFFERING: bypass the Windows file cache (if allowed)
    $fs = $null
    try {
        $chunk = New-Object byte[] (1MB)
        (New-Object Random).NextBytes($chunk)
        # --- sequential write (write-through) ---
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $fs = New-Object IO.FileStream($file, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None, 1MB, [IO.FileOptions]::WriteThrough)
        for ($i = 0; $i -lt $sizeMB; $i++) {
            $fs.Write($chunk, 0, $chunk.Length)
            if ($sw.Elapsed.TotalSeconds -gt 60) { break }
        }
        $fs.Flush($true); $written = $fs.Length; $fs.Dispose(); $fs = $null
        $sw.Stop()
        if ($sw.Elapsed.TotalSeconds -gt 0) { $res.SeqWriteMBs = [math]::Round(($written / 1MB) / $sw.Elapsed.TotalSeconds, 1) }

        # --- open for reading: try uncached first, fall back to normal ---
        $opts = @(($noBuffering -bor [IO.FileOptions]::SequentialScan), [IO.FileOptions]::SequentialScan)
        foreach ($o in $opts) {
            try {
                $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 4096, $o)
                $sw = [Diagnostics.Stopwatch]::StartNew(); $total = 0
                while ($true) {
                    $n = $fs.Read($chunk, 0, $chunk.Length)
                    if ($n -le 0) { break }
                    $total += $n
                    if ($sw.Elapsed.TotalSeconds -gt 45) { break }
                }
                $sw.Stop(); $fs.Dispose(); $fs = $null
                if ($sw.Elapsed.TotalSeconds -gt 0 -and $total -gt 0) { $res.SeqReadMBs = [math]::Round(($total / 1MB) / $sw.Elapsed.TotalSeconds, 1) }
                break
            } catch { if ($fs) { try { $fs.Dispose() } catch {}; $fs = $null } }
        }

        # --- 2000 random 4K reads ---
        $opts = @(($noBuffering -bor [IO.FileOptions]::RandomAccess), [IO.FileOptions]::RandomAccess)
        $blocks = [int]($written / 4096)
        if ($blocks -gt 0) {
            foreach ($o in $opts) {
                try {
                    $fs = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 4096, $o)
                    $buf = New-Object byte[] 4096
                    $rnd = New-Object Random
                    $sw = [Diagnostics.Stopwatch]::StartNew(); $reads = 0
                    for ($i = 0; $i -lt 2000; $i++) {
                        $null = $fs.Seek([int64]$rnd.Next(0, $blocks) * 4096, [IO.SeekOrigin]::Begin)
                        $null = $fs.Read($buf, 0, 4096)
                        $reads++
                        if ($sw.Elapsed.TotalSeconds -gt 45) { break }
                    }
                    $sw.Stop(); $fs.Dispose(); $fs = $null
                    if ($sw.Elapsed.TotalSeconds -gt 0 -and $reads -gt 0) { $res.RandReadMBs = [math]::Round(($reads * 4096 / 1MB) / $sw.Elapsed.TotalSeconds, 2) }
                    break
                } catch { if ($fs) { try { $fs.Dispose() } catch {}; $fs = $null } }
            }
        }
    } catch { Write-TU "Drive speed test failed: $($_.Exception.Message)" 'DarkYellow' }
    finally {
        if ($fs) { try { $fs.Dispose() } catch {} }
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    return $res
}

# Wrap text to a width with an indent (for the report).
function Format-TUBnWrap([string]$Text, [int]$Width = 92, [string]$Indent = '    ') {
    $out = New-Object System.Collections.Generic.List[string]
    $line = ''
    foreach ($w in ($Text -split '\s+')) {
        if (-not $w) { continue }
        if ($line.Length -gt 0 -and ($line.Length + 1 + $w.Length) -gt ($Width - $Indent.Length)) { $out.Add($Indent + $line); $line = $w }
        elseif ($line.Length -gt 0) { $line += ' ' + $w }
        else { $line = $w }
    }
    if ($line) { $out.Add($Indent + $line) }
    return ($out -join "`r`n")
}

# ---------- the measurement ----------

function Invoke-BottleneckTest {
    $short = Test-TUBnShort
    $M = @{}                         # raw measurements for the report
    $TU_Info.BottleneckMeasurements = $M
    $TU_Info.CpuThrottle = 'Unknown'
    $TU_Info.DiskVerdict = 'Unknown'
    $TU_Info.MemVerdict  = 'Unknown'
    $TU_Info.TopProcesses = @()
    $logical = 0; $baseMHz = 0; $cpuName = [string]$TU_Info.CPU; $cores = 0

    Write-TU 'Measuring what is really slowing this laptop down (about 2-3 minutes)...' 'Cyan'

    # ---- a. Power source ----
    try {
        $onBatt = $false
        if ($TU_Info.ContainsKey('OnBattery')) { $onBatt = [bool]$TU_Info.OnBattery } else { $onBatt = Test-TUOnBattery }
        $M.OnBattery = $onBatt
        if ($onBatt) { Write-TU 'Running on battery: laptops slow themselves down a lot on battery.' 'Yellow' }
    } catch {}

    # ---- d. Memory pressure (measured first, while the PC is otherwise idle) ----
    try {
        $avail = @(); $pages = @(); $commit = @()
        $n = 3; if ($short) { $n = 2 }
        for ($i = 0; $i -lt $n; $i++) {
            try {
                $memSample = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
                $avail += [double]$memSample.AvailableMBytes; $pages += [double]$memSample.PagesPersec; $commit += [double]$memSample.CommittedBytes
            } catch {}
            if ($i -lt ($n - 1)) { Start-Sleep -Seconds 1 }
        }
        if ($avail.Count -gt 0) {
            $M.AvailMB    = [math]::Round(($avail | Measure-Object -Average).Average, 0)
            $M.PagesSec   = [math]::Round(($pages | Measure-Object -Average).Average, 0)
            $M.CommitGB   = [math]::Round((($commit | Measure-Object -Average).Average) / 1GB, 1)
        }
        try {
            $top = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'Idle' } |
                Group-Object Name | ForEach-Object {
                    $ws = ($_.Group | Measure-Object WorkingSet64 -Sum).Sum
                    New-Object PSObject -Property @{ Name = $_.Name; MB = [math]::Round($ws / 1MB, 0); Count = $_.Count }
                } | Sort-Object MB -Descending | Select-Object -First 5
            $TU_Info.TopProcesses = @($top | ForEach-Object {
                $s = "{0}: {1} MB" -f $_.Name, $_.MB
                if ($_.Count -gt 1) { $s += " ($($_.Count) processes)" }
                ConvertTo-TUBnAscii $s
            })
        } catch {}
        # RAM slots / type for buying advice
        try {
            $sticks = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
            $M.RamSticks = $sticks.Count
            $M.RamSlots  = [int](Get-CimInstance Win32_PhysicalMemoryArray -ErrorAction Stop | Measure-Object MemoryDevices -Sum).Sum
            $st = $sticks | Select-Object -First 1
            if ($st) {
                $type = ''
                switch ([int]$st.SMBIOSMemoryType) { 24 { $type = 'DDR3' } 26 { $type = 'DDR4' } 34 { $type = 'DDR5' } 35 { $type = 'LPDDR5' } 30 { $type = 'LPDDR4' } 29 { $type = 'LPDDR3' } }
                $ff = ''; if ([int]$st.FormFactor -eq 12) { $ff = 'SODIMM (laptop stick)' }
                $M.RamType = (($type + ' ' + $ff).Trim())
                if ($st.Speed) { $M.RamSpeed = [int]$st.Speed }
                $M.RamSoldered = ($type -like 'LPDDR*')
            }
        } catch {}

        $ram = [double]$TU_Info.RamGB
        $commitPct = $null
        if ($ram -gt 0 -and $M.CommitGB) { $commitPct = [math]::Round(100.0 * $M.CommitGB / $ram, 0); $M.CommitPct = $commitPct }
        if ($ram -gt 0 -and $ram -le 4.1) { $TU_Info.MemVerdict = 'Too little RAM' }
        elseif ($ram -gt 0 -and $ram -le 8.1 -and (($M.AvailMB -ne $null -and $M.AvailMB -lt 1536) -or ($commitPct -ne $null -and $commitPct -gt 90))) { $TU_Info.MemVerdict = 'Low RAM' }
        elseif ($ram -gt 0) { $TU_Info.MemVerdict = 'OK' }
        if ($M.AvailMB -ne $null) { Write-TU ("Memory: {0} GB, {1} MB free, {2} GB committed, {3} page reads/s -> {4}" -f $ram, $M.AvailMB, $M.CommitGB, $M.PagesSec, $TU_Info.MemVerdict) 'White' }
        else { Write-TU ("Memory: {0} GB -> {1}" -f $ram, $TU_Info.MemVerdict) 'White' }
    } catch { Write-TU "Memory check skipped: $($_.Exception.Message)" 'DarkYellow' }

    # ---- c(1). Disk busy at idle + what is hammering it ----
    try {
        $idle = @(); $lat = @()
        $secs = 10; if ($short) { $secs = 4 }
        $ok = $false
        try {
            $s = Get-Counter -Counter @('\PhysicalDisk(_Total)\% Idle Time', '\PhysicalDisk(_Total)\Avg. Disk sec/Read') -SampleInterval 1 -MaxSamples $secs -ErrorAction SilentlyContinue
            foreach ($smp in @($s)) {
                foreach ($cs in @($smp.CounterSamples)) {
                    if ([string]$cs.Path -like '*% idle time') { $idle += [math]::Min(100, [double]$cs.CookedValue) }
                    elseif ([string]$cs.Path -like '*avg. disk sec/read') { $lat += [double]$cs.CookedValue * 1000 }
                }
            }
            if ($idle.Count -gt 0) { $ok = $true }
        } catch {}
        if (-not $ok) {
            for ($i = 0; $i -lt $secs; $i++) {
                try {
                    $d = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop
                    $idle += [math]::Min(100, [double]$d.PercentIdleTime)
                } catch { break }
                Start-Sleep -Seconds 1
            }
        }
        if ($idle.Count -gt 0) { $M.DiskIdlePct = Get-TUBnAverage $idle }
        if ($lat.Count -gt 0) { $M.DiskLatencyMs = [math]::Round(($lat | Measure-Object -Average).Average, 1) }
        # Who is using the disk / CPU right now (PerfProc is rate data; one query is enough for a rough picture)
        try {
            $procs = @(Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop | Where-Object { $_.Name -notin @('_Total', 'Idle') })
            $M.TopDiskUsers = @($procs | Sort-Object IODataBytesPersec -Descending | Select-Object -First 3 | Where-Object { $_.IODataBytesPersec -gt 512KB } |
                ForEach-Object { ConvertTo-TUBnAscii ("{0}: {1:N1} MB/s" -f ($_.Name -replace '#\d+$', ''), ($_.IODataBytesPersec / 1MB)) })
            $lp = [math]::Max(1, [int]$env:NUMBER_OF_PROCESSORS)
            $M.TopCpuUsers = @($procs | Sort-Object PercentProcessorTime -Descending | Select-Object -First 3 | Where-Object { $_.PercentProcessorTime -gt (5 * $lp) } |
                ForEach-Object { ConvertTo-TUBnAscii ("{0}: {1}%" -f ($_.Name -replace '#\d+$', ''), [math]::Round($_.PercentProcessorTime / $lp, 0)) })
        } catch {}
        if ($M.DiskIdlePct -ne $null) { Write-TU ("Drive idle {0}% of the time while nothing was running (read delay {1} ms)" -f $M.DiskIdlePct, $M.DiskLatencyMs) 'White' }
    } catch { Write-TU "Drive activity check skipped: $($_.Exception.Message)" 'DarkYellow' }

    # ---- b. CPU throttling test ----
    $jobs = @()
    try {
        $cpu = Get-CimInstance Win32_Processor -ErrorAction Stop
        foreach ($c in @($cpu)) { $logical += [int]$c.NumberOfLogicalProcessors; $cores += [int]$c.NumberOfCores }
        $baseMHz = [int](@($cpu)[0].MaxClockSpeed)
        if (-not $cpuName) { $cpuName = ([string]@($cpu)[0].Name -replace '\s+', ' ').Trim() }
    } catch {}
    if ($logical -le 0) { $logical = [math]::Max(1, [int]$env:NUMBER_OF_PROCESSORS) }
    $M.LogicalCPUs = $logical; $M.Cores = $cores; $M.BaseMHz = $baseMHz
    try {
        $sampleSec = 60; if ($short) { $sampleSec = 20 }
        $tempIdle = Get-TUBnTempC
        if ($tempIdle -ne $null) { $M.TempIdleC = $tempIdle }

        # Every job stops by itself at this moment even if we could not stop it.
        $endTicks = [DateTime]::UtcNow.AddSeconds($sampleSec + 45).Ticks
        $burn = {
            param([int64]$EndTicks)
            $x = 0.0
            while ([DateTime]::UtcNow.Ticks -lt $EndTicks) {
                for ($i = 1; $i -lt 200000; $i++) { $x = [math]::Sqrt($x + $i) * 1.0000001 }
            }
        }
        Write-TU ("Stress-testing the processor for about {0} seconds ({1} threads at full load)..." -f $sampleSec, $logical) 'DarkGray'
        for ($i = 0; $i -lt $logical; $i++) {
            try { $jobs += Start-Job -ScriptBlock $burn -ArgumentList $endTicks -ErrorAction Stop } catch {}
        }
        if ($jobs.Count -eq 0) { throw 'could not start the load test' }

        $mode = 'Counter'
        # Wait (max 25 s) until the processor is actually busy.
        $warm = [Diagnostics.Stopwatch]::StartNew()
        while ($warm.Elapsed.TotalSeconds -lt 25) {
            $smp = Get-TUBnCpuSample ([ref]$mode) 1
            if ($smp.Time -ne $null -and $smp.Time -ge 85) { break }
        }

        $samples = New-Object System.Collections.Generic.List[object]
        $maxLoadTemp = $null
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $k = 0
        while ($sw.Elapsed.TotalSeconds -lt $sampleSec) {
            $smp = Get-TUBnCpuSample ([ref]$mode) 2
            $smp.T = $sw.Elapsed.TotalSeconds
            $samples.Add($smp)
            if (($k % 3) -eq 0) {
                $t = Get-TUBnTempC
                if ($t -ne $null -and ($maxLoadTemp -eq $null -or $t -gt $maxLoadTemp)) { $maxLoadTemp = $t }
            }
            $k++
        }
        $total = $sw.Elapsed.TotalSeconds
        $earlyWin = 10; $lateWin = 20
        if ($short) { $earlyWin = 6; $lateWin = 8 }
        $early = @($samples | Where-Object { $_.T -le ($earlyWin + 0.5) })
        $late  = @($samples | Where-Object { $_.T -ge ($total - $lateWin) })
        $pE = Get-TUBnAverage ($early | ForEach-Object { $_.Perf })
        $pL = Get-TUBnAverage ($late  | ForEach-Object { $_.Perf })
        $busy = Get-TUBnAverage ($late | ForEach-Object { $_.Time })
        $TU_Info.CpuPerfEarly = $pE
        $TU_Info.CpuPerfLate  = $pL
        $M.CpuBusyPct = $busy
        if ($maxLoadTemp -ne $null) { $TU_Info.CpuLoadTempC = $maxLoadTemp }

        if ($pE -ne $null -and $pL -ne $null -and $pE -gt 0) {
            $drop = [math]::Round(100.0 * ($pE - $pL) / $pE, 0)
            $M.CpuDropPct = $drop
            if ($busy -ne $null -and $busy -lt 70) {
                $TU_Info.CpuThrottle = 'Unknown'
                Write-TU "The processor could not be fully loaded (only $busy% busy) - throttling result is not reliable." 'DarkYellow'
            }
            elseif ($pL -lt 60) { $TU_Info.CpuThrottle = 'Severe' }
            elseif ($drop -gt 25) { $TU_Info.CpuThrottle = 'Mild' }
            else { $TU_Info.CpuThrottle = 'None' }
            $mhzTxt = ''
            if ($baseMHz -gt 0) { $mhzTxt = (" (about {0} -> {1} MHz)" -f [math]::Round($baseMHz * $pE / 100), [math]::Round($baseMHz * $pL / 100)) }
            Write-TU ("Processor speed under load: {0}% -> {1}% of its rated speed{2}, busy {3}% -> throttling: {4}" -f $pE, $pL, $mhzTxt, $busy, $TU_Info.CpuThrottle) 'White'
        } else {
            Write-TU 'Could not read the processor speed counters - throttling test skipped.' 'DarkYellow'
        }
    } catch { Write-TU "Processor test skipped: $($_.Exception.Message)" 'DarkYellow' }
    finally {
        foreach ($j in $jobs) {
            try { Stop-Job -Job $j -ErrorAction SilentlyContinue } catch {}
            try { Remove-Job -Job $j -Force -ErrorAction SilentlyContinue } catch {}
        }
        $jobs = @()
    }

    # ---- c(2). Drive speed ----
    try {
        $wtxt = Invoke-TUBnWinsatDisk $TU_SysDrive 4
        if ($wtxt) {
            if ($wtxt -match 'Random 16\.0 Read\s+([\d\.,]+)\s*MB/s')       { $TU_Info.DiskRandReadMBs = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Sequential 64\.0 Read\s+([\d\.,]+)\s*MB/s')   { $TU_Info.DiskSeqReadMBs  = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Sequential 64\.0 Write\s+([\d\.,]+)\s*MB/s')  { $M.DiskSeqWriteMBs       = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Average Read Time with Sequential Writes\s+([\d\.,]+)\s*ms') { $M.DiskReadUnderWriteMs = ConvertTo-TUBnDouble $Matches[1] }
            if ($wtxt -match 'Latency: 95th Percentile\s+([\d\.,]+)\s*ms')  { $M.DiskLat95Ms = ConvertTo-TUBnDouble $Matches[1] }
            if ($TU_Info.DiskRandReadMBs -ne $null) { $M.DiskMethod = 'Windows benchmark (winsat)' }
        }
        if ($TU_Info.DiskRandReadMBs -eq $null) {
            Write-TU 'Using the built-in file test to measure the drive instead...' 'DarkGray'
            $f = Invoke-TUBnFileDiskTest
            if ($f.RandReadMBs -ne $null) { $TU_Info.DiskRandReadMBs = $f.RandReadMBs }
            if ($f.SeqReadMBs  -ne $null) { $TU_Info.DiskSeqReadMBs  = $f.SeqReadMBs }
            if ($f.SeqWriteMBs -ne $null) { $M.DiskSeqWriteMBs = $f.SeqWriteMBs }
            $M.DiskMethod = 'file test (temporary file, deleted afterwards)'
        }
        $rr = $TU_Info.DiskRandReadMBs
        $slow = ($TU_Info.DiskType -eq 'HDD') -or ($rr -ne $null -and $rr -lt 5)
        $busyIdle = ($M.DiskIdlePct -ne $null -and $M.DiskIdlePct -lt 20)
        if ($slow -and $busyIdle) { $TU_Info.DiskVerdict = 'Slow drive, overloaded' }
        elseif ($slow) { $TU_Info.DiskVerdict = 'Slow drive' }
        elseif ($busyIdle) { $TU_Info.DiskVerdict = 'Drive overloaded' }
        elseif ($rr -ne $null) { $TU_Info.DiskVerdict = 'OK' }
        Write-TU ("Drive: random reads {0} MB/s, sequential reads {1} MB/s -> {2}" -f $rr, $TU_Info.DiskSeqReadMBs, $TU_Info.DiskVerdict) 'White'
    } catch { Write-TU "Drive speed test skipped: $($_.Exception.Message)" 'DarkYellow' }

    # ---- e/f. Build the ranked verdict ----
    $list = New-Object System.Collections.Generic.List[object]
    function _bn([int]$Score, [string]$Title, [string]$Explain, [string]$Fix, [string]$Cost) {
        $list.Add(@{ Score = $Score; Title = $Title; Explain = $Explain; Fix = $Fix; Cost = $Cost })
    }
    try {
        $age = $TU_Info.BiosAgeYears
        $ageTxt = ''; if ($age) { $ageTxt = " This laptop is roughly $([math]::Floor([double]$age)) years old." }

        # Failing drive
        if ($TU_Info.DiskHealth -and [string]$TU_Info.DiskHealth -ne 'OK') {
            _bn 100 'The drive may be failing - back up NOW' `
                ("Windows reports: " + ([string]$TU_Info.DiskHealth -replace '^Warning:\s*', '') + ". A failing drive is very slow (it keeps retrying reads) and can stop working any day, taking photos, saves and documents with it.") `
                'Copy photos, documents and game saves to a USB stick, external drive or OneDrive today. Then replace the drive with a new SSD and reinstall or clone Windows onto it.' `
                '$35-50 for a 500 GB SSD (a shop charges ~$40-80 to fit it and move Windows)'
        }

        # Slow drive
        $rr = $TU_Info.DiskRandReadMBs
        $measTxt = ''
        if ($rr -ne $null) {
            $x = ''; if ($rr -gt 0 -and $rr -lt 15) { $x = " - a normal SSD does 20-60 MB/s, so about {0}x slower" -f [math]::Max(1, [math]::Round(30.0 / $rr, 0)) }
            $measTxt = " (measured: small-file reads at $rr MB/s$x)"
        }
        if ($TU_Info.DiskType -eq 'HDD') {
            $extra = ''
            if ($M.DiskIdlePct -ne $null -and $M.DiskIdlePct -lt 20) { $extra = " Even with nothing open it was busy $([math]::Round(100 - $M.DiskIdlePct))% of the time." }
            _bn 90 'The hard drive is the main reason this laptop is slow' `
                ("Windows runs from an old spinning hard drive that reads small files dozens of times slower than an SSD$measTxt. Windows 11, browsers and games are constantly waiting on it. No software clean-up can fix this.$extra") `
                'Replace it with a 500 GB SATA SSD (e.g. Crucial MX500, Samsung 870 EVO, WD Blue) and clone Windows onto it. Any computer shop can do it, or about 20-30 min yourself with a SATA-to-USB adapter and free cloning software (follow a YouTube video for this laptop model). Expect startup and loading 3-5x faster.' `
                '$35-50 for the SSD (+ ~$10 USB adapter, or ~$40-80 at a shop)'
        } elseif ($rr -ne $null -and $rr -lt 5) {
            _bn 80 'The storage drive is much slower than it should be' `
                ("The drive reads small files far slower than a healthy SSD$measTxt. It is either a very cheap/old drive (eMMC or DRAM-less SSD), nearly worn out, or almost full. Everything that loads files waits on it.") `
                'If the drive is nearly full, free up space (keep at least 15% free). If it is still slow, replace it with a good 500 GB SSD (SATA or NVMe - check which one this laptop takes on crucial.com/store/advisor) and clone Windows onto it. Some cheap laptops have storage soldered on; then the only fix is a different laptop.' `
                '$35-60 for a good SSD'
        } elseif ($M.DiskIdlePct -ne $null -and $M.DiskIdlePct -lt 20) {
            $who = ''; if ($M.TopDiskUsers -and $M.TopDiskUsers.Count -gt 0) { $who = ' Busiest right then: ' + ($M.TopDiskUsers -join ', ') + '.' }
            _bn 55 'The drive was constantly busy even while the laptop was doing nothing' `
                ("With no programs open, the drive was busy $([math]::Round(100 - $M.DiskIdlePct))% of the time, so everything you open has to wait in line.$who This is often Windows Update, an antivirus scan or a sync app and may calm down after this tune-up and a restart.") `
                'After the tune-up and restart, open Task Manager (Ctrl+Shift+Esc), click the Disk column and see what is at the top. Uninstall or turn off anything you do not need there.' `
                'Free'
        }

        # On battery
        if ($M.OnBattery) {
            $sc = 45; if ($TU_Info.CpuThrottle -eq 'Severe') { $sc = 88 }
            _bn $sc 'It was running on battery, which slows the processor down' `
                'When unplugged, laptops cut the processor speed to save battery - often to half speed or less. Games and browsers feel much slower on battery.' `
                'Keep it plugged into the ORIGINAL charger (or one with the same watts printed on it) when gaming or doing anything heavy. A weak/cheap charger also makes it slow itself down.' `
                'Free (replacement charger ~$20-35 if the original is lost or weak)'
        }

        # CPU throttling
        $pE = $TU_Info.CpuPerfEarly; $pL = $TU_Info.CpuPerfLate
        $tTxt = ''; if ($TU_Info.CpuLoadTempC) { $tTxt = " It reached $($TU_Info.CpuLoadTempC) C." }
        if ($TU_Info.CpuThrottle -eq 'Severe') {
            $why = 'overheating (dust in the fan / dried-out thermal paste) or a power limit (on battery, weak charger, or a worn battery)'
            if ($M.OnBattery) { $why = 'running on battery (power limit), possibly made worse by heat' }
            _bn 85 'The processor slows itself down badly under load (throttling)' `
                ("Under full load it only ran at about $pL% of its rated speed (it started at $pE%).$tTxt That means it is being held back by $why. Games like Minecraft stutter and drop frames when this happens.$ageTxt") `
                'Plug in the original charger. Then clean the fan and vents with compressed air and replace the thermal paste (YouTube has guides for most models). Use it on a hard flat surface, never on a bed or blanket; a cooling pad helps.' `
                '~$10 for compressed air + thermal paste yourself, or a shop for ~$40-60; cooling pad ~$20-30'
        } elseif ($TU_Info.CpuThrottle -eq 'Mild') {
            _bn 60 'The processor overheats and slows down after a short time' `
                ("Its speed dropped from $pE% to $pL% of its rated speed within one minute of full load.$tTxt That is classic thermal throttling: the cooling cannot keep up, usually because of dust and old thermal paste. Games start fine and then get choppy.$ageTxt") `
                'Clean the fan and vents with compressed air and replace the thermal paste; use it on a hard flat surface or a cooling pad.' `
                '~$10 for compressed air + paste yourself, or a shop for ~$40-60'
        }

        # RAM
        $ramGB = [double]$TU_Info.RamGB
        $slotTxt = 'Check whether there is a free memory slot first.'
        if ($M.RamSoldered) { $slotTxt = 'This laptop appears to use soldered-on memory (LPDDR), which usually CANNOT be upgraded - check before buying.' }
        elseif ($M.RamSlots -gt 0 -and $M.RamSticks -gt 0) {
            if ($M.RamSlots -gt $M.RamSticks) { $slotTxt = "It has $($M.RamSlots) slots and only $($M.RamSticks) in use, so you can just add a stick." }
            else { $slotTxt = "All $($M.RamSlots) slot(s) are in use, so replace a stick with a bigger one (or buy a matched 2 x 8 GB kit)." }
        }
        $typeTxt = ''; if ($M.RamType) { $typeTxt = " It uses $($M.RamType) memory" + $(if ($M.RamSpeed) { " at $($M.RamSpeed) MHz" } else { '' }) + '.' }
        $memMeas = ''
        if ($M.AvailMB -ne $null) { $memMeas = " Only $([math]::Round($M.AvailMB / 1024.0, 1)) GB was free with nothing open" }
        if ($M.CommitPct -ne $null) { $memMeas += $(if ($memMeas) { ' and' } else { ' Windows had' }) + " $($M.CommitPct)% of the RAM size in use (the rest spills onto the drive)" }
        if ($memMeas) { $memMeas += '.' }
        if ($TU_Info.MemVerdict -eq 'Too little RAM') {
            _bn 82 "Only $ramGB GB of memory (RAM) - far too little for Windows 11" `
                ("Windows 11 alone uses about 3-4 GB. With a browser or Minecraft open, the laptop runs out and keeps swapping to the drive, which makes everything freeze and stutter.$memMeas") `
                ("Upgrade to 8 GB (16 GB is better). $slotTxt$typeTxt Check the exact type with crucial.com/store/advisor.") `
                '$20-35 for an 8 GB stick, $35-60 for 16 GB'
        } elseif ($TU_Info.MemVerdict -eq 'Low RAM') {
            _bn 65 'Memory (RAM) is running out' `
                ("It has $ramGB GB of RAM and it is nearly all used.$memMeas When it runs out, Windows moves things to the drive and everything slows down - especially with a browser and Minecraft open together.") `
                ("Add an 8 GB stick if there is a free slot (16 GB total is ideal). $slotTxt$typeTxt Check the exact type with crucial.com/store/advisor. Meanwhile, close browser tabs before gaming.") `
                '$20-35 for an 8 GB stick'
        }

        # Graphics
        $gpus = @($TU_Info.GPUs | Where-Object { $_ })
        $basic = @($gpus | Where-Object { $_ -match 'Microsoft Basic Display|Microsoft Basic Render' })
        $dedicated = @($gpus | Where-Object { $_ -match 'NVIDIA|GeForce|Quadro|RTX|GTX|Radeon RX|Radeon Pro|Radeon \d{3}M|Radeon R[579] M|FirePro|\bArc\b' })
        $intelInt = @($gpus | Where-Object { $_ -match 'Intel' -and $_ -notmatch '\bArc\b' })
        if ($basic.Count -gt 0 -and $dedicated.Count -eq 0 -and $intelInt.Count -eq 0) {
            _bn 78 'The graphics driver is missing' `
                'Windows is using its emergency "Microsoft Basic Display Adapter" driver, so the graphics chip is not being used at all. Games, videos and even scrolling are slow and choppy.' `
                'Run Windows Update (Settings > Windows Update > Advanced options > Optional updates > Driver updates) or download the graphics driver from the laptop maker''s support page for this exact model.' `
                'Free'
        } elseif ($gpus.Count -gt 0 -and $dedicated.Count -eq 0) {
            $g = ($gpus -join ', ')
            $weak = ($g -match 'HD Graphics|UHD Graphics|Radeon\(TM\) R[2-5]|Radeon R[2-5]|AMD Radeon\(TM\) Graphics|Vega [3-8]\b')
            $sc = 25; if ($weak) { $sc = 35 }
            _bn $sc 'Games are limited by the built-in graphics' `
                ("This laptop only has built-in graphics ($g), no separate gaming graphics card. Games will be limited by graphics no matter how clean Windows is; Minecraft Java can run, but at low settings.") `
                'In games, lower the settings: Minecraft - render distance 6-8, graphics Fast, smooth lighting off, clouds off (Sodium mod via Fabric helps a lot). There is no hardware fix besides a different laptop.' `
                'Free (a used gaming laptop starts around $300-450)'
        }

        # Weak / ancient CPU
        if ($cpuName -match 'Celeron|Pentium|Atom|\bA4-|\bA6-|\bA9-|\bE1-|\bE2-|Athlon Silver|Core\(TM\) i[357]-[234]\d{3}|Core\(TM\) i[357]-[56]\d{3}U|Core 2' -or ($logical -gt 0 -and $logical -le 2)) {
            _bn 50 'The processor is a basic, low-power chip' `
                ("The processor ($cpuName, $logical threads) is an entry-level or very old chip. It is slow at heavy work like games and many browser tabs no matter how well Windows is tuned.") `
                'Keep few programs open at once, use one browser with few tabs, and lower game settings. Upgrading the processor in a laptop is not possible.' `
                'No fix except a newer laptop (a good used one with an SSD and 8-16 GB RAM costs ~$200-350)'
        }

        # Battery
        if ($TU_Info.BatteryHealthPct -ne $null -and [double]$TU_Info.BatteryHealthPct -lt 50) {
            _bn 40 'The battery is worn out' `
                ("The battery now holds only about $($TU_Info.BatteryHealthPct)% of its original charge. A badly worn battery can make the laptop limit its own speed and shut down suddenly.") `
                'Keep it plugged in for now. Search for a replacement battery for this exact laptop model (check the part number on the old battery).' `
                '$30-60 for a replacement battery'
        }
    } catch { Write-TU "Could not build the verdict: $($_.Exception.Message)" 'DarkYellow' }

    $sorted = @($list | Sort-Object { $_.Score } -Descending | Select-Object -First 4)
    if ($sorted.Count -eq 0) {
        $sorted = @(@{ Score = 0; Title = 'No hardware bottleneck found';
            Explain = 'The processor kept its speed under load, the drive is reasonably fast and there is enough memory. The slowness was coming from software (junk, startup programs, background apps, updates), which is exactly what this tune-up fixes.';
            Fix = 'Nothing to buy. Restart once a week, keep at least 15% of the drive free, and avoid installing "free" toolbars, cleaners and extra antivirus programs.';
            Cost = 'Free' })
    }
    $bn = @()
    foreach ($b in $sorted) {
        $bn += @{ Title = (ConvertTo-TUBnAscii $b.Title); Explain = (ConvertTo-TUBnAscii $b.Explain); Fix = (ConvertTo-TUBnAscii $b.Fix); Cost = (ConvertTo-TUBnAscii $b.Cost) }
    }
    $TU_Info.Bottlenecks = $bn

    if ($bn.Count -eq 1 -and $bn[0].Title -eq 'No hardware bottleneck found') {
        $TU_Info.VerdictHeadline = 'No hardware bottleneck found - the hardware is fine, so the software clean-up was the right fix.'
    } else {
        $h = $bn[0].Title
        if ($h -notmatch 'main reason') { $h = 'Main reason this laptop is slow: ' + $h }
        if ($bn.Count -gt 1) { $h += (" (plus {0} other problem{1} below)" -f ($bn.Count - 1), $(if ($bn.Count -gt 2) { 's' } else { '' })) }
        $TU_Info.VerdictHeadline = $h + '.'
    }

    # ---- g. Findings + verdict file ----
    $first = $true
    foreach ($b in $bn) {
        if ($b.Title -eq 'No hardware bottleneck found') { break }
        $pre = ''; if ($first) { $pre = 'MAIN CAUSE: ' }
        try { Add-Finding ("{0}{1}. {2} What to do: {3} Cost: {4}." -f $pre, $b.Title, $b.Explain, $b.Fix, $b.Cost) } catch {}
        $first = $false
    }
    try {
        $vl = @($TU_Info.VerdictHeadline)
        foreach ($b in $bn) { $vl += ("{0} - {1} ({2})" -f $b.Title, $b.Fix, $b.Cost) }
        [IO.File]::WriteAllText((Join-Path $TU_Root 'verdict.txt'), (ConvertTo-TUBnAscii ($vl -join "`r`n")), [Text.Encoding]::ASCII)
    } catch {}
    Write-TU ("VERDICT: " + $TU_Info.VerdictHeadline) 'Cyan'
}

# ---------- report block ----------

function Get-BottleneckReportText {
    try {
        $L = New-Object System.Collections.Generic.List[string]
        $L.Add('WHY IS THIS LAPTOP SLOW? (measured)')
        $L.Add('===================================')
        if ($TU_Info.VerdictHeadline) { $L.Add((Format-TUBnWrap $TU_Info.VerdictHeadline 92 '')) }
        $L.Add('')
        $bn = @($TU_Info.Bottlenecks)
        if ($bn.Count -eq 0 -or $null -eq $bn[0]) { $L.Add('  (The speed test did not run.)'); $L.Add('') }
        $i = 1
        foreach ($b in $bn) {
            if ($null -eq $b) { continue }
            $L.Add(("{0}. {1}" -f $i, $b.Title))
            $L.Add((Format-TUBnWrap ("Why:  " + $b.Explain)))
            $L.Add((Format-TUBnWrap ("Fix:  " + $b.Fix)))
            $L.Add((Format-TUBnWrap ("Cost: " + $b.Cost)))
            $L.Add('')
            $i++
        }

        $M = $TU_Info.BottleneckMeasurements
        if (-not $M) { $M = @{} }
        $L.Add('Measurements')
        $L.Add('------------')
        if ($TU_Info.CPU) {
            $pl = "  Processor:        $($TU_Info.CPU) ($($M.LogicalCPUs) threads"
            if ($M.BaseMHz -gt 0) { $pl += ", rated $($M.BaseMHz) MHz" }
            $L.Add($pl + ')')
        }
        if ($TU_Info.CpuPerfEarly -ne $null -and $TU_Info.CpuPerfLate -ne $null) {
            $mhz = ''
            if ($M.BaseMHz -gt 0) { $mhz = (" (~{0} -> ~{1} MHz)" -f [math]::Round($M.BaseMHz * $TU_Info.CpuPerfEarly / 100), [math]::Round($M.BaseMHz * $TU_Info.CpuPerfLate / 100)) }
            $L.Add(("  Speed under load: {0}% -> {1}% of rated speed after ~1 min{2}; throttling: {3}" -f $TU_Info.CpuPerfEarly, $TU_Info.CpuPerfLate, $mhz, $TU_Info.CpuThrottle))
        } else { $L.Add(("  Speed under load: not measured (throttling: {0})" -f $TU_Info.CpuThrottle)) }
        $tparts = @()
        if ($M.TempIdleC -ne $null) { $tparts += "$($M.TempIdleC) C at rest" }
        if ($TU_Info.CpuLoadTempC -ne $null) { $tparts += "$($TU_Info.CpuLoadTempC) C under load" }
        if ($tparts.Count -gt 0) { $L.Add("  Temperature:      " + ($tparts -join ', ') + ' (laptop sensor; often not exact)') }
        else { $L.Add('  Temperature:      this laptop does not report it to Windows') }
        $L.Add(("  Power:            {0}" -f $(if ($M.OnBattery) { 'on BATTERY during the test' } else { 'plugged in' })))
        $dparts = @()
        if ($TU_Info.DiskRandReadMBs -ne $null) { $dparts += "small-file reads $($TU_Info.DiskRandReadMBs) MB/s" }
        if ($TU_Info.DiskSeqReadMBs -ne $null)  { $dparts += "big-file reads $($TU_Info.DiskSeqReadMBs) MB/s" }
        if ($M.DiskSeqWriteMBs -ne $null)       { $dparts += "writes $($M.DiskSeqWriteMBs) MB/s" }
        $L.Add(("  Drive ({0}):      {1}" -f $TU_Info.DiskType, $(if ($dparts.Count) { $dparts -join ', ' } else { 'not measured' })))
        $L.Add('                    (a good SSD: 20-60 MB/s small files, 500+ MB/s big files; an old hard drive: 0.5-2 / 60-120)')
        if ($M.DiskIdlePct -ne $null) { $L.Add(("  Drive at rest:    idle {0}% of the time{1}" -f $M.DiskIdlePct, $(if ($M.DiskLatencyMs -ne $null) { ", read delay $($M.DiskLatencyMs) ms" } else { '' }))) }
        if ($M.TopDiskUsers -and @($M.TopDiskUsers).Count -gt 0) { $L.Add("  Using the drive:  " + (@($M.TopDiskUsers) -join ', ')) }
        if ($M.TopCpuUsers -and @($M.TopCpuUsers).Count -gt 0)   { $L.Add("  Using the CPU:    " + (@($M.TopCpuUsers) -join ', ')) }
        if ($M.DiskMethod) { $L.Add("  Drive test used:  $($M.DiskMethod)") }
        $mem = "  Memory (RAM):     $($TU_Info.RamGB) GB"
        if ($M.RamType) { $mem += " $($M.RamType)" }
        if ($M.RamSlots -gt 0) { $mem += ", $($M.RamSticks) of $($M.RamSlots) slots used" }
        $L.Add($mem)
        if ($M.AvailMB -ne $null) { $L.Add(("  Memory free:      {0} GB available, {1} GB committed{2}, {3} page reads/s -> {4}" -f [math]::Round($M.AvailMB / 1024.0, 1), $M.CommitGB, $(if ($M.CommitPct -ne $null) { " ($($M.CommitPct)% of RAM)" } else { '' }), $M.PagesSec, $TU_Info.MemVerdict)) }
        if (@($TU_Info.TopProcesses).Count -gt 0) {
            $L.Add('  Biggest memory users at the start:')
            foreach ($p in $TU_Info.TopProcesses) { $L.Add("    - $p") }
        }
        if (@($TU_Info.GPUs).Count -gt 0) { $L.Add("  Graphics:         " + (@($TU_Info.GPUs) -join ', ')) }
        if ($TU_Info.DiskHealth) { $L.Add("  Drive health:     $($TU_Info.DiskHealth)") }
        if ($TU_Info.BatteryHealthPct -ne $null) { $L.Add("  Battery health:   $($TU_Info.BatteryHealthPct)% of original capacity") }
        if ($TU_Info.BiosAgeYears) { $L.Add("  Laptop age:       about $([math]::Floor([double]$TU_Info.BiosAgeYears)) years (from BIOS date)") }
        $L.Add('')
        return (ConvertTo-TUBnAscii ($L -join "`r`n"))
    } catch {
        return "WHY IS THIS LAPTOP SLOW? (measured)`r`n  (could not format the results: $($_.Exception.Message))`r`n"
    }
}
