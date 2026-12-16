#requires -Version 5.1
# Real Windows counters, private fixture logs and a hidden child. No COMSOL or shared queue.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'driver/CpuPlacement.ps1')
Import-CliRuntime
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$root = Join-Path $temp ('TEMP_comsol_perf_' + [guid]::NewGuid().ToString('N'))
$dir = [IO.Directory]::CreateDirectory((Join-Path $root '模型一\log')).FullName
$blocked = [IO.Directory]::CreateDirectory((Join-Path $root 'blocked')).FullName
$csv = Join-Path $dir 'performance.csv'
$log = Join-Path $dir 'solve.log'
$me = [Diagnostics.Process]::GetCurrentProcess()
function New-Row([string]$path) {
    [ComsolCli.UiJob]@{Dir=$path; Status='running'; WorkerPid=$me.Id; WorkerStart=$me.StartTime.ToFileTime(); Group=0}
}
function Read-Samples {
    if ([IO.File]::Exists($csv)) {
        $s = [IO.File]::Open($csv,'Open','Read','ReadWrite')
        $r = [IO.StreamReader]::new($s)
        try { $r.ReadToEnd() | ConvertFrom-Csv } finally { $r.Dispose() }
    }
}
function Wait-Sample([scriptblock]$match) {
    $end = [datetime]::UtcNow.AddSeconds(9)
    do {
        Start-Sleep -Milliseconds 120
        $samples = @(Read-Samples)
        if ($samples.Count -and (& $match $samples[-1])) { return $samples[-1] }
    } while ([datetime]::UtcNow -lt $end)
    throw ('No matching sample: ' + ($samples | Select-Object -Last 2 | ConvertTo-Json -Compress))
}
try {
    $scriptText = @'
[Console]::WriteLine('ready')
if ([Console]::ReadLine() -eq 'go') {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.ElapsedMilliseconds -lt 3400) { }
    [Console]::WriteLine('idle')
    [void][Console]::ReadLine()
}
'@
    $si = [Diagnostics.ProcessStartInfo]::new()
    $si.FileName = Join-Path $PSHOME 'powershell.exe'
    $si.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($scriptText))
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $true
    $si.RedirectStandardInput = $si.RedirectStandardOutput = $true
    $child = [Diagnostics.Process]::Start($si)
    if ($child.StandardOutput.ReadLine() -ne 'ready') { throw 'Child failed' }
    [IO.File]::WriteAllLines($log,[string[]]@('参数 geom_id = 3011.0 。','-      当前进度:  10 % - 矩阵分解'))
    [IO.File]::WriteAllText((Join-Path $blocked 'performance.csv'),'foreign header')
    $row = New-Row $dir
    $recorder = [ComsolCli.PerformanceLog]::new()
    $recorder.SetWorkers(@($row,(New-Row $blocked)))
    $idle = Wait-Sample { param($s) $s.sample_status -eq 'ok' -and [double]$s.job_cores -lt 0.4 }
    if ($idle.stage -ne '矩阵分解' -or $idle.parameter -ne 'geom_id=3011.0' -or $idle.progress_pct -ne '10' -or
        $idle.time -notmatch 'T\d\d:\d\d:\d\d\.\d{3}[-+]\d\d:\d\d$' -or $idle.group -ne 'G0' -or
        [double]$idle.interval_ms -lt 900 -or [int]$idle.process_count -lt 2 -or [double]$idle.working_set_mib -le 0 -or
        [double]$idle.private_mib -le 0 -or $idle.taskmgr_running -notmatch '^[01]$') { throw ($idle | ConvertTo-Json) }
    foreach ($group in [ComsolCli.CpuGroups]::Topology()) {
        $column = 'g' + $group.Id + '_pct'
        if (!$idle.$column -or [double]$idle.$column -lt 0 -or [double]$idle.$column -gt 100) { throw "Missing $column" }
    }
    if ([IO.File]::ReadAllText((Join-Path $blocked 'performance.csv')) -ne 'foreign header' -or
        -not [IO.File]::Exists((Join-Path $blocked 'performance-error.log'))) { throw 'Bad header overwritten or error lost' }
    Write-Output 'PASS timed process tree, memory, group utilization, native Chinese stage and isolated writer failure'
    $second = [ComsolCli.PerformanceLog]::new()
    $second.SetWorkers(@($row))
    [IO.File]::AppendAllLines($log,[string[]]@('Parameter lambda0 = 8.08e-7','----- Current progress: 35 % - Factorization, "LU"','----- Current progress: 36 % - '))
    $child.StandardInput.WriteLine('go')
    $busy = Wait-Sample { param($s) [double]$s.job_cores -gt 0.5 -and $s.progress_pct -eq '36' }
    if ($busy.parameter -ne 'lambda0=8.08e-7' -or $busy.stage -ne 'Factorization, "LU"') { throw ($busy | ConvertTo-Json) }
    if ($child.StandardOutput.ReadLine() -ne 'idle') { throw 'Child did not become idle' }
    $null = Wait-Sample { param($s) $s.sample_status -eq 'ok' -and [double]$s.job_cores -lt 0.4 }
    $all = @(Read-Samples)
    for ($i=1; $i -lt $all.Count; $i++) {
        if (([datetimeoffset]$all[$i].time - [datetimeoffset]$all[$i-1].time).TotalSeconds -lt 0.8) { throw 'Concurrent writers' }
    }
    $recorder.Dispose()
    $recorder = $null
    [IO.File]::WriteAllLines((Join-Path $dir 'progress.txt'),[string[]]@('done=2','total=4','block=2','blocks=2','label=导出块 2/2 bigtable'))
    $export = New-Row $dir
    $export.Export = $true
    $second.SetWorkers(@($export))
    $after = Wait-Sample { param($s) $s.phase -eq 'export' }
    if ($after.parameter -or $after.stage -ne '导出块 2/2 bigtable' -or $after.progress_pct -ne '75') { throw 'Stale solve progress' }
    Write-Output ('PASS child busy {0} cores, single writer, resume and export block percentage' -f $busy.job_cores)
    $wrong = New-Row $dir
    $wrong.WorkerStart = $me.StartTime.AddSeconds(-30).ToFileTime()
    $second.SetWorkers(@($wrong))
    $missing = Wait-Sample { param($s) $s.sample_status -match 'worker_unavailable' }
    if ($missing.job_cores -or $missing.working_set_mib -or $missing.process_count) { throw 'Reused PID reported a metric' }
    $second.Dispose()
    $second = $null
    if (@([IO.File]::ReadAllLines($csv) -match '^schema,').Count -ne 1 -or
        [IO.File]::Exists((Join-Path $dir 'performance-error.log'))) { throw 'Unexpected writer error or repeated header' }
    Write-Output 'PASS missing worker counters are blank rather than zero'
} finally {
    if ($recorder) { $recorder.Dispose() }
    if ($second) { $second.Dispose() }
    if ($child) { $child.StandardInput.Close(); [void]$child.WaitForExit(5000); $child.Dispose() }
    $me.Dispose()
    $path = [IO.Path]::GetFullPath($root)
    if ([IO.Path]::GetDirectoryName($path) -eq $temp -and [IO.Path]::GetFileName($path) -match '^TEMP_comsol_perf_[a-f0-9]{32}$') {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
