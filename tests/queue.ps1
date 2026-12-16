#requires -Version 5.1
# Tests run against a private queue and synthetic process records.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$cli = Join-Path $repo 'cli.ps1'
$tokens = $null
$errors = $null
$ast = [Management.Automation.Language.Parser]::ParseFile($cli,[ref]$tokens,[ref]$errors)
if ($errors.Count) { throw $errors[0] }
foreach ($fn in $ast.FindAll({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] },$false)) {
    . ([scriptblock]::Create($fn.Extent.Text))
}
function Assert($ok, $message) { if (-not $ok) { throw $message }; Write-Output "PASS $message" }
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$sandbox = Join-Path $tempRoot ('TEMP_comsol_queue_' + [guid]::NewGuid().ToString('N'))
$previousLocal = $env:LOCALAPPDATA
$oldXmx = $env:COMSOL_EXPORT_XMX
try {
    $env:LOCALAPPDATA = $sandbox
    $StateDir = Join-Path $sandbox 'comsol-export/state'
    $JobsDir = Join-Path $sandbox 'jobs'
    $QueueFile = Join-Path $StateDir 'queue.json'
    $jobDir = Join-Path $JobsDir 'stable_id'
    [IO.Directory]::CreateDirectory($jobDir) | Out-Null
    $job = [pscustomobject]@{id='model';status='pending';jobDir=$jobDir;pid=0;mode='export';phase='export';started=''}
    & {
        $stamp = [datetime]::UtcNow
        function Get-Process { param($Id,$ErrorAction) [pscustomobject]@{ProcessName='powershell'; StartTime=$stamp} }
        function Get-CimInstance { param($ClassName,$Filter,$ErrorAction) throw 'CIM unavailable' }
        Assert (Test-JobAlive 3344 $jobDir $stamp.ToString('o')) 'CIM restrictions cannot interrupt monitoring a known live worker'
        Assert (-not (Test-JobAlive 3344 $jobDir $stamp.AddMinutes(-1).ToString('o'))) 'a reused process ID is excluded before CIM fallback'
    }
    $nestedResult = Join-Path $sandbox 'output\A'
    $nestedJob = [pscustomobject]@{resultDir=$nestedResult; jobDir=(Join-Path $nestedResult 'log')}
    Assert ((Get-JobName $nestedJob) -eq 'A' -and (Get-JobName $job) -eq 'stable_id') 'nested logs retain model job ID; old queue paths stay readable'
    $numericResult = Join-Path $sandbox 'output\123'
    Assert ((Get-JobName ([pscustomobject]@{resultDir=$numericResult; jobDir=(Join-Path $numericResult 'log')})) -eq 'job-123') 'numeric model ID stays distinct from queue index'
    $script:HandoffStates = @{}
    Save-Queue @()
    Assert (@(Get-Queue).Count -eq 0) 'empty queue round-trip'
    $Root = $sandbox
    $ScriptDir = $repo
    $JobsDir = Join-Path $sandbox 'output'
    $orphanLog = Join-Path (Join-Path $JobsDir 'orphan') 'log'
    [IO.Directory]::CreateDirectory($orphanLog) | Out-Null
    [IO.File]::WriteAllText((Join-Path $orphanLog 'job.properties'),'fixture')
    [IO.File]::WriteAllText((Join-Path $orphanLog 'exported'),'fixture')
    Assert ((@(Get-JobStates | Where-Object { $_.Name -eq 'orphan' -and $_.State -eq '已导出' })).Count -eq 1) 'nested orphan log remains discoverable'
    $JobsDir = Join-Path $sandbox 'jobs'
    $ConfigFile = Join-Path $StateDir 'config.psd1'
    [IO.File]::WriteAllText($ConfigFile,"@{ ProgressStyle='3' }",[Text.Encoding]::UTF8)
    Save-Config 'Models' "D:\User's Models"
    Save-Config 'ComsolBatch' 'D:\bin\comsolbatch.exe'
    $saved = Read-Config
    Assert ($saved.Models -eq "D:\User's Models" -and $saved.ComsolBatch -eq 'D:\bin\comsolbatch.exe' -and
            $saved.ProgressStyle -eq '3') 'a setup update retains other settings and literal quotes in paths'
    Save-Queue @($job)
    $job.status='running'
    Save-Queue @($job)
    [IO.File]::WriteAllText($QueueFile,'[')
    $restored = @(Get-Queue)
    Assert ($restored.Count -eq 1 -and $restored[0].status -eq 'pending') 'recover latest complete backup'
    Save-Queue $restored
    Assert ((@(Read-QueueFile ($QueueFile+'.bak')))[0].status -eq 'pending') 'keep valid backup during repair'
    $hash = (Get-FileHash $QueueFile).Hash
    $time = [IO.File]::GetLastWriteTimeUtc($QueueFile)
    $watch = & powershell -NoProfile -ExecutionPolicy Bypass -File $cli -Mode watch
    Assert ($LASTEXITCODE -eq 0 -and ($watch -join ' ') -match 'stable_id') 'watch uses stable job ID'
    Assert ((Get-FileHash $QueueFile).Hash -eq $hash -and [IO.File]::GetLastWriteTimeUtc($QueueFile) -eq $time -and
            -not [IO.File]::Exists((Join-Path $StateDir 'cli.lock'))) 'watch acquires no writer lock and writes no queue'
    $discard = '' | & powershell -NoProfile -ExecutionPolicy Bypass -File $cli -DryRun -Resume
    Assert ($LASTEXITCODE -ne 0 -and (Get-FileHash $QueueFile).Hash -eq $hash) 'DryRun with Resume rejected'
    $noop = & powershell -NoProfile -ExecutionPolicy Bypass -File $cli -KillJob stable_id
    Assert ($LASTEXITCODE -eq 0 -and -not [IO.File]::Exists((Join-Path $jobDir 'killed'))) 'pending job cannot kill a process'
    & {
        $script:IsRedirected = $true
        $jobs = @(foreach ($name in 'A','B','C','D','E') {
            $dir = [IO.Directory]::CreateDirectory((Join-Path $JobsDir $name))
            [pscustomobject]@{jobDir=$dir.FullName; status='running'; pid=1}
        })
        $jobs[4].status = 'pending'
        function Get-Queue { $jobs }
        function Test-JobAlive { $true }
        $answers = [Collections.Generic.Queue[string]]::new()
        function Read-Host {
            $answer = $answers.Dequeue()
            if ($answers.Count -eq 0 -and $answer -eq '1') { $jobs[3].status = 'done' }
            return $answer
        }
        function Get-MarkedJobs {
            $jobs | Where-Object { [IO.File]::Exists((Join-Path $_.jobDir 'killed')) } |
                ForEach-Object { Split-Path -Leaf $_.jobDir }
        }
        $answers.Enqueue('a')
        $answers.Enqueue('')
        Invoke-KillMenu
        Assert (@(Get-MarkedJobs).Count -eq 0) 'default confirmation declines the entire selection'
        $answers.Enqueue('1,3,3,4')
        $answers.Enqueue('1')
        Invoke-KillMenu
        Assert (((Get-MarkedJobs) -join ',') -eq 'A,C') 'multi-select marks only chosen jobs still running after confirmation'
        $answers.Enqueue('a')
        $answers.Enqueue('1')
        Invoke-KillMenu
        Assert (((Get-MarkedJobs) -join ',') -eq 'A,B,C') 'select all targets every running job and excludes pending and completed jobs'
    }
    Assert ((Format-Elapsed 2100) -eq '00:35:00' -and (Format-Elapsed 90061) -eq '25:01:01') '35-minute and multi-day elapsed time'
    $script:ProgState=@{}
    [IO.File]::WriteAllLines((Join-Path $jobDir 'progress.txt'),@('done=2','total=4','block=2','blocks=3','label=second'))
    Assert ((Get-ProgressInfo $job).Pct -eq 50) 'multi-block progress, halfway through block 2 of 3'

    [IO.File]::WriteAllLines((Join-Path $jobDir 'progress.txt'),@('done=6','total=10','block=1','blocks=1','unit=solutions','label=01_波长域通用大表 · 导出块 1/1 bigtable'))
    $actual = Get-ProgressInfo $job
    Assert ($actual.StageName -eq '波长域大表' -and $actual.StageDetail -eq '块 1/1  bigtable  6/10 解' -and $actual.PhaseAll -eq 1) 'export-only job uses structured block progress and its own recipe'
    Assert ((Format-PanelParameter 'sim_xy=4.7640000000000006E-7 (m)') -eq 'sim_xy = 476.4 nm' -and
        (Format-PanelParameter 'ratio=4.764E-7') -eq 'ratio = 4.764E-7' -and
        (Format-PanelParameter 'c=1E-7 (M)') -eq 'c = 1E-7 (M)') 'scan display converts explicit meters only'

    $clock = [datetime]'2026-01-02 10:00:00'
    $script:ProgState=@{}
    $seconds = Get-RecentEta $job 'solve' 4 100 $clock.AddMinutes(20) $clock
    Assert ([math]::Abs($seconds-28800) -lt 1) 'reopening a slow sweep at 4% uses its measured phase elapsed time'
    $seconds = Get-RecentEta $job 'solve' 4 100 $clock.AddMinutes(23) $clock
    Assert ([math]::Abs($seconds-33120) -lt 1) 'a plateau longer than two minutes keeps a finite elapsed-based estimate'
    Assert ((Get-RecentEta $job 'solve' 2 100 $clock.AddMinutes(24) $clock) -lt 0) 'regressing progress resets the measurement baseline'
    Assert ((Get-RecentEta $job 'solve' 3 100 $clock.AddMinutes(27) $clock) -eq 17460) 'slow progress after a reset uses only the new baseline'
    Assert ((Get-RecentEta $job 'export' 0 1 $clock.AddMinutes(30) $clock.AddMinutes(30)) -lt 0) 'new phase starts without a guessed estimate'
    $null=Get-RecentEta $job 'export' 0.001 1 $clock.AddMinutes(31) $clock.AddMinutes(30)
    $seconds=Get-RecentEta $job 'export' 0.002 1 $clock.AddMinutes(32) $clock.AddMinutes(30)
    Assert ($seconds -gt 0) 'sub-percent export progress produces an estimate'
    Assert ((Get-RecentEta $job 'export' 1 1 $clock.AddMinutes(33) $clock.AddMinutes(30)) -eq 0) 'completion reports zero remaining'

    $script:ProgState=@{}
    $null=Get-RecentEta $job 'solve' 4 100 $clock.AddSeconds(1200) $clock
    $null=Get-RecentEta $job 'solve' 5 100 $clock.AddSeconds(1210) $clock
    $seconds=Get-RecentEta $job 'solve' 6 100 $clock.AddSeconds(1220) $clock
    Assert ([math]::Abs($seconds - 94 * (0.75 * 1220 / 6 + 0.25 * 10)) -lt 0.01) 'assembly bursts cannot replace the entire measured solve rate'
    $eigenJob = [pscustomobject]@{jobDir=$jobDir; phase='solve'; mode='solve'; solveKind='eigen'; started=$clock.ToString('o')}
    [IO.File]::WriteAllText((Join-Path $jobDir 'solve.log'),'Current progress: 4 % - active')
    $script:SolveKinds=@{}
    $eigenInfo=Get-ProgressInfo $eigenJob
    Assert (-not $eigenInfo.StageOnly -and $eigenInfo.Pct -eq 4 -and $eigenInfo.RoughEta -and
        $eigenInfo.Eta -gt 0 -and (Format-TimeLine $eigenInfo) -like '*粗估*') 'eigen reports a labelled estimate from the native cumulative percentage'
    [IO.File]::WriteAllLines((Join-Path $jobDir 'solve.log'),@('Iter Nconv','1 35'))
    $eigenInfo=Get-ProgressInfo $eigenJob
    Assert ($eigenInfo.Pct -lt 0 -and $eigenInfo.Eta -lt 0) 'eigen never infers a percentage or ETA from Nconv'
    & {
        function Get-JobDisplay($job) { return $job.info }
        $a = [pscustomobject]@{status='running';info=@{Pct=42;PhaseNo=1;PhaseAll=2}}
        $b = [pscustomobject]@{status='running';info=@{Pct=60;PhaseNo=2;PhaseAll=2}}
        Assert ((Get-WindowProgressTitle @($a)) -ceq '42%') 'single solve title contains only its percentage'
        $a.info.Pct = 68
        Assert ((Get-WindowProgressTitle @($a)) -ceq '68%') 'single export title contains only its percentage'
        $a.info.Pct = 40
        Assert ((Get-WindowProgressTitle @($a,$b)) -ceq '50%') 'multi-job title uses cumulative percentage'
        $a.status = 'done'; $b.status = 'pending'
        Assert ((Get-WindowProgressTitle @($a,$b)) -ceq '50%') 'pending and completed jobs keep a numeric-only title'
    }

    $sweep = [pscustomobject]@{jobDir=$jobDir; phase='solve'; mode='solve'; solveKind='sweep'; started=''}
    $script:SolveMessages=@{}
    $log = Join-Path $jobDir 'solve.log'
    $solved = Join-Path $jobDir 'result.txt'
    $spec = Join-Path $jobDir 'job.properties'
    [IO.File]::WriteAllText($spec,('solvedfile='+$solved))
    [IO.File]::WriteAllLines($log,@('           当前进度:   9 % - 矩阵分解','-          当前进度:  10 % - 矩阵分解'))
    Assert ((Get-SolveLogState $sweep).Pct -eq 10) 'first COMSOL progress-bar dash at ten percent'
    [IO.File]::AppendAllLines($log,[string[]]@('参数 lambda0 = 8.19e-07。','----       当前进度:  48 % - 约束处理'))
    $info = Get-SolveLogState $sweep
    Assert ($info.Pct -eq 48 -and $info.Stage -eq '约束处理' -and $info.Param -eq 'lambda0=8.19e-07') 'public wavelength log reaches 48 percent at 819 nm'
    [IO.File]::AppendAllLines($log,[string[]]@(('x'*135168),'---------- Current progress: 100 % - Saving model','---------- Current progress: 100 % - '))
    $info = Get-SolveLogState $sweep
    Assert ($info.Pct -eq 100 -and $info.Stage -eq 'Saving model') 'English bar-only tail preserves last non-empty stage'

    $fatal = @('/***************/','/*****错误********/','/***************/','未知解。',' - 标记: all','正在保存模型: partial.mph')
    [IO.File]::WriteAllLines($log,$fatal)
    $script:SolveKinds=@{}
    $live = Get-ProgressInfo $sweep
    Assert ($live.SolveError -match '未知解。 - 标记: all' -and $live.Detail -match '求解报错' -and $live.Eta -lt 0) 'live fatal diagnostic takes precedence over ETA'
    [IO.File]::AppendAllLines($log,[string[]]@(('x'*135168),'总时间: 49 s.'))
    Assert ((Get-SolveLogState $sweep).Error -match '未知解' -and (Test-SolveOk $sweep) -eq 'solve-error' -and $sweep.solveError -match '未知解') 'long trailer and missing output preserve a legacy solve error'
    [IO.File]::WriteAllText($solved,'fixture')
    [IO.File]::WriteAllText(($solved+'.status'),'Done')
    [IO.File]::WriteAllLines($log,@('Opening file: D:\错误模型.mph','Warning: Error estimate is high','LinErr LinRes','Total time: 2 s.'))
    Assert ((Test-SolveOk $sweep) -eq '') 'old completed job accepts benign error metrics and filenames'
    [IO.File]::WriteAllText(($solved+'.status'),'Failed')
    Assert ((Test-SolveOk $sweep) -eq 'solve-error') 'failed status overrides total time and partial output'
    [IO.File]::WriteAllText(($solved+'.status'),'Done')
    $sweep | Add-Member NoteProperty solveExitExpected $true
    $exitFile=Join-Path $jobDir 'solve.exit'
    Assert ((Test-SolveOk $sweep) -eq 'solve-error' -and $sweep.solveError -match '退出码') 'new solve requires durable exit evidence'
    [IO.File]::WriteAllText($exitFile,'invalid')
    Assert ((Test-SolveOk $sweep) -eq 'solve-error') 'malformed exit evidence is rejected'
    [IO.File]::WriteAllText($exitFile,'0')
    [IO.File]::WriteAllLines((Join-Path $jobDir 'solve.err'),@('/*****Error*****/','Failed to find a solution.'))
    Assert ((Test-SolveOk $sweep) -eq 'solve-error' -and $sweep.solveError -match 'Failed to find a solution') 'explicit stderr diagnostic overrides even native exit zero and Done'
    $longException = 'java.io.FileNotFoundException: ' + ('x'*540) + ' (系统找不到指定的文件。)'
    [IO.File]::WriteAllText((Join-Path $jobDir 'solve.err'),$longException)
    Assert ((Test-SolveOk $sweep) -eq 'solve-error' -and $sweep.solveError -match '^java.io.FileNotFoundException.*系统找不到指定的文件。') 'long Java exception retains its type and trailing OS explanation'
    [IO.File]::Delete((Join-Path $jobDir 'solve.err'))
    Assert ((Test-SolveOk $sweep) -eq '') 'native success and a complete output may enter export'
    [IO.File]::WriteAllText($solved,'')
    Assert ((Test-SolveOk $sweep) -eq 'solve-no-output') 'zero-byte output never enters export'

    $start = [datetime]::UtcNow
    $job.pid=4242
    $job | Add-Member NoteProperty workerStartUtc $start.ToString('o')
    $script:worker = [pscustomobject]@{Name='java.exe';ProcessId=4242;CreationDate=$start;CommandLine=('java ExportDriver "'+(Join-Path $jobDir 'job.properties')+'"')}
    function Get-CimInstance { param($ClassName,$Filter,$ErrorAction)
        if ($script:worker) { $script:worker }
    }
    function Test-JobAlive { return $false }
    function Clear-JobLock { return 'test' }
    function taskkill.exe { $script:stopCount++; $script:worker=$null }
    $script:stopCount=0
    $script:worker.CreationDate=$start.AddMinutes(5)
    $null = Stop-OneJob $job
    Assert ($script:stopCount -eq 0) 'PID reuse is excluded'
    $job.pid=4242; $job.status='running'
    $script:worker.CreationDate=$start
    $script:worker.CommandLine = 'java ExportDriver "' + (Join-Path ($jobDir+'2') 'job.properties') + '"'
    $null = Stop-OneJob $job
    Assert ($script:stopCount -eq 0) 'similar job directory is excluded'
    $job.pid=4242; $job.status='running'
    $script:worker.CommandLine = 'java ExportDriver "' + (Join-Path $jobDir 'job.properties') + '"'
    $null = Stop-OneJob $job
    Assert ($script:stopCount -eq 1 -and $job.status -eq 'killed') 'only verified worker terminated'

    & {
        $handoff = [pscustomobject]@{jobDir=$jobDir; status='running'; pid=4242; phase='solve'; started=$start.ToString('o')}
        [IO.File]::WriteAllText((Join-Path $jobDir 'phase'),'export')
        function Get-JobProcIds { [pscustomobject]@{ProcessId=7474; CreationDate=$start} }
        Restore-JobWorker $handoff -OnlyTransition
        Assert ($handoff.status -eq 'running' -and $handoff.phase -eq 'export' -and $handoff.pid -eq 7474 -and
                $handoff.exportStarted) 'a second window recovers the export PID if the phase change was not committed'
    }

    $env:COMSOL_EXPORT_XMX = $null
    $Heap = ''
    Assert ((Get-RequestedHeapMB) -eq 0 -and -not (Get-HeapArg ([pscustomobject]@{heapMB=0}))) 'default leaves Java heap to the JVM'
    $env:COMSOL_EXPORT_XMX='2g'
    Assert ((Get-HeapArg) -eq '-Xmx2048m') 'environment heap is explicit'
    $Heap='768m'
    Assert ((Get-HeapArg) -eq '-Xmx768m' -and (Get-HeapArg ([pscustomobject]@{heapMB=512})) -eq '-Xmx512m') 'CLI and saved job heap overrides'
    $Heap='invalid'; $caught=$false
    try { $null=Get-RequestedHeapMB } catch { $caught=$true }
    Assert $caught 'invalid explicit heap rejected'
    Assert ((Get-MemoryPool @([pscustomobject]@{status='running';memoryPoolMB=9000}) 4000) -eq 9000) 'running reservation retains its pool across windows'

    $reserve=@{}
    $a=Join-Path $sandbox '模型 A'
    [void][IO.Directory]::CreateDirectory($a)
    Assert ((Get-UnusedJobPath $sandbox '模型 A' '' $reserve -ReuseEmpty) -eq $a) 'empty model folder may be reused'
    Assert ((Get-UnusedJobPath $sandbox '模型 A' '' $reserve -ReuseEmpty) -eq ($a+' (2)')) 'in-flight path prevents a second writer'
    [IO.File]::WriteAllText((Join-Path $a 'sentinel'),'original')
    Assert ((Get-UnusedJobPath $sandbox '模型 A' '' @{} -ReuseEmpty) -eq ($a+' (2)')) 'repeat export preserves the existing model folder'
    [IO.File]::WriteAllText(($a+'.mph'),'existing')
    Assert ((Get-UnusedJobPath $sandbox '模型 A' '.mph' @{}) -eq ($a+' (2).mph')) 'existing solved model is protected'
    $orphan=Join-Path $sandbox 'orphan.mph'
    [IO.File]::WriteAllText(($orphan+'.recovery'),'recover me')
    Assert ((Get-UnusedJobPath $sandbox 'orphan' '.mph' @{}) -ne $orphan) 'a missing MPH with a recovery pointer cannot be reused'

    $oldDir=Join-Path $sandbox 'old job'
    [void][IO.Directory]::CreateDirectory($oldDir)
    $oldModel=Join-Path $sandbox '模型 [old].mph'
    [IO.File]::WriteAllText((Join-Path $oldDir 'job.properties'),('solvedfile='+$oldModel))
    [IO.File]::WriteAllText($oldModel,'stored model')
    [IO.File]::WriteAllText(($oldModel+'.status'),'Done')
    [IO.File]::WriteAllText(($oldModel+'.recovery'),'original')
    $old=[pscustomobject]@{mode='solve';jobDir=$oldDir;status='failed';resultDir=''}
    $mark=Join-Path $oldDir 'solved'
    [IO.File]::WriteAllText($mark,'')
    $end=[datetime]::UtcNow.AddSeconds(3)
    [IO.File]::SetLastWriteTimeUtc($mark,$end)
    [IO.File]::SetLastWriteTimeUtc(($oldModel+'.recovery'),$end.AddSeconds(5))
    Initialize-HandoffStates @($old) -Recover
    Assert ([IO.File]::Exists($oldModel+'.status') -and [IO.File]::Exists($oldModel+'.recovery')) 'historical recovery never claims a newer run'
    [IO.File]::SetLastWriteTimeUtc(($oldModel+'.recovery'),$end.AddSeconds(-1))
    [IO.File]::WriteAllText(($oldModel+'.status'),'Running')
    Initialize-HandoffStates @($old) -Recover
    Assert ([IO.File]::Exists($oldModel+'.recovery')) 'historical recovery keeps native interrupted recovery in place'
    [IO.File]::WriteAllText(($oldModel+'.status'),'Done')
    Initialize-HandoffStates @($old) -Recover
    Initialize-HandoffStates @($old) -Recover
    Assert (-not [IO.File]::Exists($oldModel+'.status') -and -not [IO.File]::Exists($oldModel+'.recovery') -and
        [IO.File]::ReadAllText((Join-Path $oldDir 'solve.recovery')) -ceq 'original' -and
        (Test-SolveOk $old) -eq '') 'resume archives a proven successful legacy solve once and can read its archived status'

    $base='模型_202611251125'
    $legacyName=$base+'_20261126235500_12ab34cd'
    $m=[pscustomobject]@{BaseName=$legacyName;FullName=(Join-Path $sandbox ('solved\'+$legacyName+'.mph'))}
    Assert ((Get-ResultModelName $m) -eq $base) 'known legacy solved suffix is removed from deliverable names'
    $m.BaseName='alias'
    Assert ((Get-ResultModelName $m) -eq 'alias') 'explicit shortcut alias is preserved'
    $m.BaseName=$legacyName; $m.FullName=Join-Path $sandbox ($legacyName+'.mph')
    Assert ((Get-ResultModelName $m) -eq $legacyName) 'original model name outside solved is preserved'

    $legacyBatch=Join-Path $sandbox 'output\batch_old'
    $legacyDir=Join-Path $legacyBatch 'old_job'
    $legacyJob=[pscustomobject]@{status='killed';jobDir=$jobDir;resultDir=$legacyDir;batchDir=$legacyBatch;mode='export'}
    $script:HandoffStates=@{}
    Write-Handoff @($legacyJob)
    Assert (([IO.File]::ReadAllText((Join-Path $legacyBatch 'EXPORT_MANIFEST.md'))) -match 'old_job/EXPORT_MANIFEST.md' -and
            [IO.File]::Exists((Join-Path $legacyDir 'EXPORT_MANIFEST.md'))) 'legacy queue still publishes its recorded batch and model manifests'

    $prior = [pscustomobject]@{cpuBatchId='batch';cpuOrder=0;status='pending';phase='export';jobDir=$jobDir;cpuReadyUtc=''}
    $next = [pscustomobject]@{cpuMode='stagger-auto';cpuBatchId='batch';cpuOrder=1}
    Assert (-not (Test-StaggeredCpuReady $next @($prior))) 'staggered launch waits for previous pending job'
    $prior.status = 'running'
    Assert (-not (Test-StaggeredCpuReady $next @($prior))) 'staggered launch waits for model load'
    [IO.File]::WriteAllText((Join-Path $jobDir 'exporting'),'ok')
    Assert (-not (Test-StaggeredCpuReady $next @($prior)) -and $prior.cpuReadyUtc) 'export load marker starts the 15-second delay'
    $prior.cpuReadyUtc = [datetime]::UtcNow.AddSeconds(-16).ToString('o')
    Assert (Test-StaggeredCpuReady $next @($prior)) 'staggered launch resumes after the delay'
    [IO.File]::Delete((Join-Path $jobDir 'exporting'))
    $prior.phase = 'solve'; $prior.cpuReadyUtc = ''
    & {
        function Get-SolveLogState($job) { return @{Running=$true} }
        Assert (-not (Test-StaggeredCpuReady $next @($prior)) -and $prior.cpuReadyUtc) 'solve running marker starts the delay'
    }
    $prior.status = 'failed'; $prior.cpuReadyUtc = ''
    Assert (Test-StaggeredCpuReady $next @($prior)) 'a failed previous job does not stall the batch'

    & {
        $panelWidth = 76
        function Get-BoxWidth { $panelWidth }
        function Get-ProgressInfo($job) { $job.info }
        $script:BatchPage = 0
        $script:PStyle = '2'
        $a = @{model='A.mph'; displayName='ITO_LN_ITO_202611292108_v3 三候选'; status='running'; info=@{
            Phase='solve';PhaseLabel='求解';PhaseNo=1;PhaseAll=2;Pct=80;Eta=60;TotalElapsed=278
            SampledAt=[datetime]'2026-11-30 23:55';StageName='网格与建模';StageDetail='sim_xy = 476.4 nm';Bg='DarkYellow';StageIdx=5}}
        $b = @{model='B.mph'; status='running'; info=@{Phase='export';PhaseLabel='导出';PhaseNo=2;PhaseAll=2;Pct=60
            Eta=120;TotalElapsed=518;SampledAt=[datetime]'2026-11-30 23:59';StageName='波长域大表';StageDetail='块 1/1  bigtable  6/10 解';Bg='DarkCyan'}}
        $keys = '[Q] 退出监视   [K] 终止作业'
        $a.cpuPlacement = 'G1 · 64 逻辑处理器 · 启动前空闲 95%'
        $placed = New-ProgressPage @($a,$b) 32 $keys
        Assert ($placed[0].Text -match '^  ✓ CPU G1' -and $placed[1].Text -match '^ +$' -and
                $placed[2].Text -match '#1/2' -and
                @($placed | Where-Object { $_.Text -match 'CPU G1' }).Count -eq 1) 'placement has a checkmark and one blank line before the matching job frame'
        $a.Remove('cpuPlacement')
        $single = New-ProgressPage @($a) 32 $keys
        $both = New-ProgressPage @($a,$b) 32 $keys
        Assert ($single.Count -eq 9 -and $both.Count -eq 18 -and
            (($both[0..8].Text -join '|').Replace('#1/2','#1/1') -ceq ($single.Text -join '|'))) 'nine lines per job, including in a batch'
        Assert (@($both[2,4,6,11,13,15] | Where-Object { $_.Text -notmatch '^  [│|] +[│|]$' }).Count -eq 0) 'a bordered blank row separates each pair of content lines'
        Assert ($both[0].Text -match '求解 1/2.+#1/2' -and $both[9].Text -match '导出 2/2.+#2/2' -and
            $both[3].Text.Contains('网格与建模 | sim_xy = 476.4 nm') -and $both[12].Text.Contains('波长域大表 | 块 1/1  bigtable  6/10 解') -and
            $both[5].Text -match 'v3 三候选' -and $both[5].Text -notmatch '202611' -and $both[14].Text -match 'B') 'stage precedes parameters and the model preserves its timestamp suffix'
        Assert ($both[1].Text -match '80% {3}\+5m +~1m +@23:56' -and
            $both[10].Text -match '60% {3}\+9m +~2m +@00:01⁺¹' -and
            $both[1].Text.IndexOf('@') -eq $both[10].Text.IndexOf('@')) 'elapsed, phase ETA and its local clock stay aligned across midnight'
        $b.info.SampledAt = [datetime]'2026-12-01 00:00'
        $b.info.Eta = 60
        $clockRow = (New-ProgressPage @($b) 32 $keys)[1].Text
        Assert ($clockRow.Contains('@00:01') -and -not $clockRow.Contains('⁺')) 'day marker clears at midnight'
        $b.info.SampledAt = [datetime]'2026-12-01 23:59:01'
        $b.info.Eta = 58.8
        $clockRow = (New-ProgressPage @($b) 32 $keys)[1].Text
        Assert ($clockRow.Contains('@23:59') -and -not $clockRow.Contains('⁺')) 'finish time uses unrounded seconds'
        Assert ((Format-PanelEta 59) -ceq '~<1m' -and (Format-PanelEta 360) -ceq '~6m' -and
            (Format-PanelEta 3599) -ceq '~1h' -and (Format-PanelEta (24*3600)) -ceq '~1d' -and
            (Format-PanelEta (1000*3600+60)) -ceq '~41d16h1m') 'remaining duration rounds through the hour and uses days for long runs'
        $b.info.SampledAt = [datetime]'2026-11-30 21:22'
        $b.info.Eta = 20*3600
        $twenty = (New-ProgressPage @($b) 32 $keys)[1].Text
        $b.info.TotalElapsed = 300*3600+190
        $b.info.Eta = 300*3600+17*60
        $threeHundred = (New-ProgressPage @($b) 32 $keys)[1].Text
        Assert ($twenty -match '~20h +@17:22⁺¹ ' -and $threeHundred -match '\+12d12h3m +~12d12h17m +@09:39⁺¹³' -and
            (Format-PanelEta (300*3600)) -ceq '~12d12h') '20-hour and 300-hour jobs retain hours, partial minutes and the full local day offset'
        foreach ($marker in '+','~','@') {
            Assert ($twenty.IndexOf($marker) -eq $single[1].Text.IndexOf($marker) -and
                $threeHundred.IndexOf($marker) -eq $twenty.IndexOf($marker)) "fixed time column $marker from one minute to 300 hours"
        }
        $b.info.Eta = -1
        $b.info.Pct = -1
        $unknown = (New-ProgressPage @($b) 32 $keys)[1].Text
        Assert ($unknown -match '等待读数' -and $unknown -match '@--:--' -and $unknown -notmatch '%|█|~') 'a fresh export clears the previous phase estimate'
        $script:BatchPage = 1
        $page = New-ProgressPage @($a,$b) 10 '[Q] 退出只读监视'
        Assert ($page.Count -eq 9 -and $page[0].Text.Contains('#2/2') -and $page[7].Text -match '翻页 2/2' -and
            $page[7].Text.Contains('只读') -and $page[7].Text -notmatch '终止') 'short read-only console pages whole jobs with the correct controls'
        foreach ($height in 7..9) {
            $page = New-ProgressPage @($a,$b) $height $keys
            Assert ($page.Count -eq $height-1 -and $page[0].Text.Contains('#2/2') -and
                $page[-2].Text -match '翻页 2/2' -and $page[-1].Text -match '┘$') "short viewport of $height rows gives up only blank lines"
        }
        $script:BatchPage = 0
        $panelWidth = 42 # 48-column console minus the outer margins
        $a.displayName = 'x_202611292108_' + ('长名' * 25) + '_808nm'
        $narrow = New-ProgressPage @($a) 32 $keys
        Assert ($narrow[1].Text -match '80%\s+\+5m\s+~1m\s+@23:56' -and $narrow[5].Text -match '\.\.\..*_808nm' -and
            @($narrow | Where-Object { (Get-TextWidth $_.Text) -ne 46 }).Count -eq 0) 'narrow panels shrink the bar and retain model tail and three clocks'
        $script:CellWidths = @{}
        foreach ($ch in '⁺⁰¹²³⁴⁵⁶⁷⁸⁹'.ToCharArray()) { $script:CellWidths[$ch] = 2 }
        $b.info.Pct = 33
        $b.info.Eta = 300*3600+17*60
        $narrow = New-ProgressPage @($b) 32 $keys
        Assert ($narrow[1].Text -match '33% +\+12d12h3m +~12d12h17m +@09:39⁺¹³' -and
            @($narrow | Where-Object { (Get-TextWidth $_.Text) -ne 46 }).Count -eq 0) '48 columns fit 300-hour clocks even with an ASCII tilde and double-width superscripts'
        $script:WideEtaMarker = $true
        $classic = New-ProgressPage @($b) 32 $keys
        Assert ($classic[1].Text -match '33% +\+12d12h3m +～12d12h17m +@09:39⁺¹³' -and
            @($classic | Where-Object { (Get-TextWidth $_.Text) -ne 46 }).Count -eq 0) 'classic fullwidth tilde fits the 48-column panel with 300 hours and a two-digit day offset'
        Assert ((Format-PanelEta 25 '～') -ceq '～<1m' -and (Format-PanelEta 360 '～') -ceq '～6m' -and
            (Format-PanelEta 72000 '～') -ceq '～20h') 'classic seconds, minutes and whole hours use a centered wave'
        $script:WideEtaMarker = $false
        $panelWidth = 76
        $script:PStyle = '3'
        $both = New-ProgressPage @($a,$b) 32 $keys
        Assert ($both.Count -eq 20 -and $both[5].Text -match '▸分解' -and $both[6].Text -match '^  [│|] +[│|]$') 'optional solver chain has its own line and spacing'
        $a.info.StageOnly = $true
        $both = New-ProgressPage @($a,$b) 32 $keys
        Assert ($both[1].Text -match '阶段监视' -and $both[1].Text -notmatch '%|█' -and $both[1].Text -match '@--:--') 'stage-only job shows elapsed without invented ETA or percentage'
        $script:CellWidths = @{}
        foreach ($ch in '·↑↓●⁺¹'.ToCharArray()) { $script:CellWidths[$ch] = 2 }
        $menu = New-MenuRows @('模式·选项','返回') $null 1 @(1) $true '[上下键] 移动'
        $menuFrame = New-BoxDisplay '菜单' $menu 'Cyan'
        Assert (@($menuFrame | Where-Object { (Get-TextWidth $_.Text) -ne 80 }).Count -eq 0 -and
            $menuFrame[1].Segs[-2].Bg -eq 'DarkCyan' -and -not $menuFrame[1].Segs[-1].Bg -and
            $menuFrame[1].Segs[-1].Column -eq 78) 'wide glyphs and selection margin end on a fixed border column'
        $past = @{model='old.mph';status='failed';exitcode=3;solveError='矩阵奇异';duration=22}
        $ended = New-JobProgressPanel $past 1 1 $keys
        Assert ($ended.Count -eq 9 -and $ended[1].Text.Contains('+<1m') -and
            $ended[3].Text -match '失败.*3 矩阵奇异' -and $ended[1].Text -match '@--:--') 'a finished diagnostic retains its reason and actual elapsed time'
    }

    $ScriptDir = $repo
    $RecipeDir = [IO.Directory]::CreateDirectory((Join-Path $sandbox 'recipes')).FullName
    $example = Join-Path $repo 'recipes/example_模块.psd1'
    [IO.File]::Copy($example,(Join-Path $RecipeDir 'example_模块.psd1'))
    $oldExample = Join-Path $RecipeDir '示例-模块.psd1'
    [IO.File]::Copy($example,$oldExample)
    Assert (@(Get-Recipes).Count -eq 1) 'obsolete original hidden after an in-place update'
    [IO.File]::AppendAllText($oldExample,[Environment]::NewLine + '# user change')
    Assert (@(Get-Recipes).Count -eq 2) 'user customizations in renamed recipes stay selectable'
    $ModuleDir=Join-Path $repo 'modules'
    $map=Get-ModuleDefs
    $singleModule = Get-ModuleDefs -Only 'bigtable'
    Assert ($singleModule.Count -eq 1 -and $singleModule.ContainsKey('bigtable')) 'only the requested module is loaded'
    foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $repo 'recipes') -Filter '*.psd1')) {
        $cfg=Import-PowerShellDataFile -LiteralPath $f.FullName
        $blocks=@(Expand-Blocks $cfg $map)
        Assert ($blocks.Count -gt 0) ('recipe ' + $f.BaseName)
    }
    foreach ($bad in @(@{Type='global';Expr=@('1','2');Cols=@('one')},@{Type='modes';MaxModes=0},@{Type='unsupported'})) {
        $caught=$false
        try { $null=Expand-Blocks @{Export=@($bad)} $map } catch { $caught=$true }
        Assert $caught ('invalid recipe rejected: '+$bad.Type)
    }
} finally {
    $env:LOCALAPPDATA=$previousLocal
    $env:COMSOL_EXPORT_XMX=$oldXmx
    $target=[IO.Path]::GetFullPath($sandbox)
    if ([IO.Path]::GetDirectoryName($target) -eq $tempRoot.TrimEnd('\') -and
        [IO.Path]::GetFileName($target) -like 'TEMP_comsol_queue_*' -and [IO.Directory]::Exists($target)) {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
