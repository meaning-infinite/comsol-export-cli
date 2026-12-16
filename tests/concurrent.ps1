#requires -Version 5.1
# Separate real CLI processes share a private queue. Both COMSOL executables are fixtures.
$ErrorActionPreference = 'Stop'
if ([Environment]::ProcessorCount -lt 2) { Write-Output 'SKIP concurrent workers require at least two cores'; return }
$repo = Split-Path -Parent $PSScriptRoot
$tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
$box = Join-Path $tempRoot ('TEMP_comsol_windows_' + [guid]::NewGuid().ToString('N'))
$scriptDir = Join-Path $box 'script'
$models = Join-Path $box 'models'
$local = Join-Path $box 'local'
$queueFile = Join-Path $local 'comsol-export/state/queue.json'
$controllers = @()
$success = $false

function Read-Jobs {
    if (-not [IO.File]::Exists($queueFile)) { return }
    # Replacement can briefly invalidate the existence check above.
    for ($try = 0; ; $try++) {
        try { $f = [IO.File]::Open($queueFile,'Open','Read',[IO.FileShare]'ReadWrite, Delete'); break }
        catch [IO.FileNotFoundException] { if ($try -ge 4) { throw }; Start-Sleep -Milliseconds 25 }
    }
    $r = [IO.StreamReader]::new($f)
    try { $r.ReadToEnd() | ConvertFrom-Json | ForEach-Object { $_ } } finally { $r.Dispose() }
}
function Start-Controller([string]$options, [switch]$Direct, [string[]]$answers = @('1'), [string]$Entry='cli.ps1') {
    $si = [Diagnostics.ProcessStartInfo]::new()
    $si.WorkingDirectory = $scriptDir
    if ($Direct) {
        $si.FileName = 'powershell.exe'
        $si.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $Entry + '" ' + $options
    } else {
        $si.FileName = $env:ComSpec
        $si.Arguments = '/d /c run.bat ' + $options
    }
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $true
    $si.EnvironmentVariables['LOCALAPPDATA'] = $local
    $si.EnvironmentVariables.Remove('COMSOL_EXPORT_XMX')
    $si.RedirectStandardInput = $si.RedirectStandardOutput = $si.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($si)
    $stdout = $proc.StandardOutput.ReadToEndAsync()
    $stderr = $proc.StandardError.ReadToEndAsync()
    foreach ($answer in $answers) { $proc.StandardInput.WriteLine($answer) }
    $proc.StandardInput.Close()
    return @{Proc=$proc; Out=$stdout; Err=$stderr}
}
function Wait-ExitCode($ctl, [int]$code) {
    if (-not $ctl.Proc.WaitForExit(45000)) { throw 'Controller did not exit' }
    if ($ctl.Proc.ExitCode -ne $code) { throw ("Exit $($ctl.Proc.ExitCode), expected $code " + $ctl.Out.Result + $ctl.Err.Result) }
}
function Wait-State([string]$id, [string]$status, $ctl) {
    $limit = [datetime]::UtcNow.AddSeconds(45)
    do {
        $hit = @(Read-Jobs | Where-Object { $_.id -eq $id -and $_.status -eq $status })
        if ($hit.Count -eq 1) { return $hit[0] }
        if ($ctl.Proc.HasExited) { throw ("Controller exited while waiting for $id $status " + $ctl.Out.Result + $ctl.Err.Result) }
        Start-Sleep -Milliseconds 100
    } while ([datetime]::UtcNow -lt $limit)
    throw "Timed out waiting for $id $status"
}
try {
    foreach ($dir in @($scriptDir,$models,(Join-Path $scriptDir 'recipes'))) { [void][IO.Directory]::CreateDirectory($dir) }
    foreach ($rel in 'cli.ps1','run.bat','modules','driver') {
        Copy-Item -LiteralPath (Join-Path $repo $rel) -Destination $scriptDir -Recurse
    }
    $recipe = "@{ Task='test'; Study='std1'; NameTemplate='{model}'; Export=@(@{Type='global'; Name='identity'; Expr=@('1'); Cols=@('value')}) }"
    [IO.File]::WriteAllText((Join-Path $scriptDir 'recipes/test.psd1'),$recipe,[Text.Encoding]::UTF8)
    foreach ($id in 'A','B','C','D','E','F','G','H','I') { [IO.File]::WriteAllText((Join-Path $models ($id + '.mph')),'fixture') }

    $batch = Join-Path $box 'installation/bin/win64/comsolbatch.exe'
    $java = Join-Path $box 'installation/java/win64/jre/bin/java.exe'
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($batch))
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($java))
    & (Join-Path $PSScriptRoot 'New-TestApiJar.ps1') (Join-Path $box 'installation/plugins/com.comsol.api_1.0.0.jar')
    $source = [IO.File]::ReadAllText((Join-Path $repo 'driver/ExportDriver.java'))
    $version = [regex]::Match($source,'DRIVER_VERSION\s*=\s*"([^"]+)"').Groups[1].Value
    $worker = @"
using System;
using System.IO;
using System.Linq;
using System.Threading;
class Worker {
    [System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
    struct CpuNumber { public ushort Group; public byte Number, Reserved; }
    [System.Runtime.InteropServices.DllImport("kernel32")]
    static extern void GetCurrentProcessorNumberEx(out CpuNumber cpu);
    static int Main(string[] a) {
        if (a.Contains("--check-runtime")) { Console.WriteLine("$version ready"); return 0; }
        bool solve = a.Contains("-inputfile");
        CpuNumber cpu;
        GetCurrentProcessorNumberEx(out cpu);
        File.WriteAllText(solve ? "TEMP_solve_group" : "TEMP_export_group", cpu.Group.ToString());
        File.AppendAllText(solve ? "TEMP_solve_count" : "TEMP_export_count", "1");
        if (solve) {
            string dest = a[Array.IndexOf(a,"-outputfile")+1];
            File.WriteAllText(dest+".status","Running"); File.WriteAllText(dest+".recovery","recovery-location");
            File.WriteAllText(a[Array.IndexOf(a,"-batchlog")+1],"Current progress: 4 % - active");
            DateTime limit = DateTime.UtcNow.AddSeconds(90);
            while (!File.Exists("TEMP_finish_solve") && DateTime.UtcNow < limit) Thread.Sleep(70);
            if (!File.Exists("TEMP_finish_solve")) return 8;
            File.WriteAllText(dest,"fixture"); File.WriteAllText(dest+".status","Done");
            if (Path.GetFileName(a[Array.IndexOf(a,"-inputfile")+1]) == "D.mph") return 17;
        } else {
            File.WriteAllText("started","test");
            string dir = File.ReadAllLines("job.properties").First(x => x.StartsWith("resultdir=")).Substring(10);
            Directory.CreateDirectory(dir);
            string name = File.ReadAllLines("job.properties").First(x => x.StartsWith("outname=")).Substring(8);
            if (name == "G") { File.WriteAllText("exit","4"); return 4; }
            File.WriteAllText(Path.Combine(dir,name + ".csv"),"fixture");
            File.WriteAllText(Path.Combine(dir,"EXPORT_MANIFEST.md"),"fixture");
            File.WriteAllText("exported","ok");
        }
        return 0;
    }
}
"@
    Add-Type -TypeDefinition $worker -OutputAssembly $java -OutputType ConsoleApplication
    [IO.File]::Copy($java,$batch)
    $common = '-ComsolPath "'+$batch+'" -Models "..\models" -Recipe test -Mode solve -ModelIndex '
    $share = ' -Cores 1 -Heap 64m'

    $a = Start-Controller ($common + '1' + $share) -answers @('2','1')
    $controllers += $a
    $b = Start-Controller ($common + '2' + $share)
    $controllers += $b
    $ja = Wait-State 'A' 'running' $a
    $jb = Wait-State 'B' 'running' $b
    if (-not $ja.cpuPlacement -or -not $jb.cpuPlacement -or
        -not ([IO.File]::ReadAllText((Join-Path $ja.jobDir 'launch-solve.txt')).Contains('cpu=' + $ja.cpuPlacement))) {
        throw 'Missing solve placement in queue or launch log'
    }
    if ($ja.pid -eq $jb.pid -or $ja.cores+$jb.cores -gt [Environment]::ProcessorCount -or
        $ja.heapMB+$jb.heapMB -gt $ja.memoryPoolMB) { throw 'Concurrent workers exceed their pool or share a PID' }

    $c = Start-Controller ($common + '3 -Heap 64m -Cores ' + [Environment]::ProcessorCount)
    $controllers += $c
    $jc = Wait-State 'C' 'pending' $c
    $duplicate = Start-Controller ($common + '1')
    $controllers += $duplicate
    Wait-ExitCode $duplicate 1
    if (@(Read-Jobs).Count -ne 3) { throw 'Concurrent submissions were lost or duplicated' }
    $limit = [datetime]::UtcNow.AddSeconds(10)
    do {
        $pending = Read-Jobs | Where-Object id -eq 'C'
        if ($pending.waitReason) { break }
        Start-Sleep -Milliseconds 100
    } while ([datetime]::UtcNow -lt $limit)
    if ($pending.waitReason -ne '等待核数') { throw 'Full CPU request did not report why it was queued' }
    $deadline = [datetime]::UtcNow.AddSeconds(10)
    do {
        $samples = @(Import-Csv -LiteralPath (Join-Path $ja.jobDir 'performance.csv') -ErrorAction SilentlyContinue)
        if ($samples.Count -ge 2) { break }
        Start-Sleep -Milliseconds 100
    } while ([datetime]::UtcNow -lt $deadline)
    if ($samples.Count -lt 2 -or $samples[-1].phase -ne 'solve' -or $samples[-1].stage -ne 'active' -or
        $samples[-1].group -ne 'G0' -or $samples[-1].worker_pid -ne [string]$ja.pid) { throw 'Missing headless solve samples' }
    Write-Output 'PASS two windows run different solve workers concurrently and a full-CPU request remains queued'

    $a.Proc.Kill(); $a.Proc.WaitForExit()
    $resume = Start-Controller ('-ComsolPath "' + $batch + '" -Resume')
    $controllers += $resume
    $stop = Start-Controller ('-KillJob "' + (Split-Path -Leaf $jb.resultDir) + '"')
    $controllers += $stop
    Wait-ExitCode $stop 0
    Wait-ExitCode $b 4
    if ((Wait-State 'A' 'running' $resume).pid -ne $ja.pid) { throw 'Resuming replaced the first worker' }
    [IO.File]::WriteAllText((Join-Path $ja.jobDir 'TEMP_finish_solve'),'ok')
    [IO.File]::WriteAllText((Join-Path $jc.jobDir 'TEMP_finish_solve'),'ok')
    Wait-ExitCode $c 0
    if (-not $resume.Proc.WaitForExit(45000)) { throw 'Resume timed out' }
    if ($resume.Proc.ExitCode -notin @(0,4)) { throw ('Resume failed ' + $resume.Out.Result + $resume.Err.Result) }
    $jobs = @(Read-Jobs | Sort-Object id)
    if (($jobs.status -join ',') -ne 'done,killed,done') { throw ('Unexpected terminal queue ' + ($jobs.status -join ',')) }
    foreach ($j in $jobs) {
        if ([IO.File]::ReadAllText((Join-Path $j.jobDir 'TEMP_solve_count')) -ne '1') { throw 'Solve launched more than once' }
        if ($j.status -eq 'done' -and [IO.File]::ReadAllText((Join-Path $j.jobDir 'TEMP_export_count')) -ne '1') { throw 'Export launched more than once' }
    }
    $manual = $jobs[0]
    function Read-Events($item) {
        [IO.File]::ReadAllLines((Join-Path $item.jobDir 'events.jsonl')) | ForEach-Object { $_ | ConvertFrom-Json }
    }
    $events = @(Read-Events $manual)
    $waitEvents = @(Read-Events $jc | Where-Object event -eq 'waiting')
    if (($events.event -join ',') -ne 'submitted,started,monitor,solved,started,done' -or $null -ne $events[0].group -or
        $events[1].group -ne 'G0' -or $events[4].phase -ne 'export' -or $events[5].solve_exit_code -ne 0 -or
        $waitEvents.Count -ne 1 -or $waitEvents[0].reason -ne '等待核数' -or
        @(Read-Events $jb | Where-Object event -eq 'killed').Count -ne 1) { throw ('Unexpected lifecycle: '+($events.event -join ',')) }
    Write-Output 'PASS performance and lifecycle logs distinguish queue waits, reattach, handoff and cancellation'
    if ($null -eq $manual.requestedCpuGroup -or $manual.requestedCpuGroup -ne 0 -or
        $null -ne $jobs[1].requestedCpuGroup) { throw 'Wrong manual/automatic group persisted in queue' }
    foreach ($phase in 'solve','export') {
        $log = if ($phase -eq 'solve') { 'launch-solve.txt' } else { 'launch.txt' }
        $launch = [IO.File]::ReadAllLines((Join-Path $manual.jobDir $log))
        if ($launch -notcontains ('submitted=' + $manual.created) -or -not ($launch -match '^workerStartUtc=\d{4}-')) {
            throw "Missing submission or worker launch timestamp for $phase"
        }
        if ([IO.File]::ReadAllText((Join-Path $manual.jobDir ("TEMP_" + $phase + "_group"))) -ne '0' -or
            -not [IO.File]::ReadAllText((Join-Path $manual.jobDir $log)).Contains('G0 · 手动指定')) {
            throw "Manual group did not reach the $phase worker"
        }
    }
    Write-Output 'PASS manual G0 via run.bat persists through resume and binds both worker processes'
    $stats = [IO.File]::ReadAllText((Join-Path $local 'comsol-export/state/stats.json')) | ConvertFrom-Json
    if ($stats.exported -ne 2) { throw 'Concurrent completions miscounted' }
    Write-Output 'PASS closing one window, overlapping resume, targeted cancel, once-only exports and persistent final states'
    $d = Start-Controller ($common + '4 -Heap 64m -Cores 1') -Direct
    $controllers += $d
    $jd = Wait-State 'D' 'running' $d
    $d.Proc.Kill(); $d.Proc.WaitForExit()
    [IO.File]::WriteAllText((Join-Path $jd.jobDir 'TEMP_finish_solve'),'ok')
    $exitFile = Join-Path $jd.jobDir 'solve.exit'
    $limit = [datetime]::UtcNow.AddSeconds(20)
    while (-not [IO.File]::Exists($exitFile) -and [datetime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 80 }
    if ([IO.File]::ReadAllText($exitFile) -ne '17') { throw 'Native failure was lost after closing the controller' }
    $settings = Join-Path $local 'comsol-export/state/tui-settings.json'
    [IO.File]::WriteAllText($settings,'{"AutoArchive":true}')
    $resumeD = Start-Controller ('-ComsolPath "' + $batch + '" -Resume')
    $controllers += $resumeD
    Wait-ExitCode $resumeD 3
    $failed = @(Read-Jobs | Where-Object id -eq 'D')[0]
    $failureEvent = @(Read-Events $failed)[-1]
    if ($failureEvent.event -ne 'failed' -or $failureEvent.solve_exit_code -ne 17) { throw 'Missing native failure event' }
    $manifest = [IO.File]::ReadAllText((Join-Path $failed.resultDir 'EXPORT_MANIFEST.md'))
    if ($failed.status -ne 'failed' -or $failed.exitcode -ne 'solve-error' -or $failed.solveExitCode -ne 17 -or
        $manifest -notmatch 'comsolbatch 退出码 17' -or [IO.File]::Exists((Join-Path $jd.jobDir 'TEMP_export_count'))) {
        throw 'Nonzero solver exit was accepted as a completed job'
    }
    if (-not [IO.File]::Exists($failed.solvedFile+'.recovery') -or -not [IO.File]::Exists($failed.solvedFile+'.status')) { throw 'Failed solve lost its recovery files' }
    Write-Output 'PASS native exit 17 persists with no controller and blocks export despite a saved partial result and Done'
    [IO.File]::WriteAllText((Join-Path $scriptDir 'recipes/second.psd1'),$recipe.Replace("Task='test'","Task='second'; SolScope='all'; Chunk=7"),[Text.Encoding]::UTF8)
    $plain = Start-Controller ($common.Replace('-Recipe test ', '-Recipe "test,second" ') + '5,6') -answers @('3','1')
    $controllers += $plain
    $je = Wait-State 'E' 'running' $plain
    $jf = Wait-State 'F' 'running' $plain
    $output = Join-Path $box 'output'
    foreach ($j in $je,$jf) {
        if ($j.cpuMode -ne 'batch-manual' -or $j.requestedCpuGroup -ne 0) { throw 'Whole-batch CPU group did not persist for both jobs' }
        $spec = [IO.File]::ReadAllLines((Join-Path $j.jobDir 'job.properties'))
        foreach ($line in 'recipes=2','blocks=2','recipe.1.name=test','recipe.2.name=second','recipe.2.solscope=all','recipe.2.chunk=7','block.2.type=global') {
            if ($spec -notcontains $line) { throw ('Missing recipe setting ' + $line) }
        }
        if ($j.resultDir -ne (Join-Path $output $j.id) -or
            $j.jobDir -ne (Join-Path $j.resultDir 'log') -or
            $j.solvedFile -ne (Join-Path $models ('solved\'+$j.id+'.mph'))) {
            throw 'Unexpected result, log, or solved model name'
        }
        if ([IO.File]::ReadAllText((Join-Path $j.jobDir 'launch-solve.txt')) -match '(?:^|\s)-np\s') { throw 'Default solver cores overridden' }
        [IO.File]::WriteAllText((Join-Path $j.jobDir 'TEMP_finish_solve'),'ok')
    }
    Wait-ExitCode $plain 0
    foreach ($j in $je,$jf) {
        $launchText = [IO.File]::ReadAllText((Join-Path $j.jobDir 'launch.txt'))
        if (-not $launchText.Contains('cpu=')) { throw 'Missing export placement in launch log' }
        if ($launchText -match '-Xmx|-XX:ActiveProcessorCount' -or
            -not [IO.File]::Exists((Join-Path $j.resultDir 'EXPORT_MANIFEST.md'))) { throw 'Default export limits or handoff incorrect' }
    }
    Write-Output 'PASS two default solve/export workers overlap, keep plain names and inherit CPU/heap defaults'
    foreach ($id in 'A','B','C','D') {
        if (-not [IO.File]::Exists((Join-Path $models "$id.mph"))) { throw "Moved a failed or historical input $id" }
    }
    foreach ($j in $je,$jf) {
        if ([IO.File]::Exists($j.model) -or -not [IO.File]::Exists((Join-Path $models ("archive/"+$j.id+".mph"))) -or
            -not [IO.File]::Exists($j.solvedFile)) { throw 'Missing source archive or solution after export' }
    }
    Write-Output 'PASS only successful new solves archive the input and keep the solved file'
    $g = Start-Controller ($common + '5')
    $controllers += $g
    $jg = Wait-State 'G' 'running' $g
    [IO.File]::WriteAllText((Join-Path $jg.jobDir 'TEMP_finish_solve'),'ok')
    Wait-ExitCode $g 4
    if (-not $g.Out.Result.Contains('run.bat -Mode export') -or -not $g.Out.Result.Contains($jg.solvedFile) -or
        -not [IO.File]::Exists($jg.solvedFile)) { throw 'A failed export must identify the saved batch result for recovery' }
    foreach ($completed in $je,$jf,$jg) {
        if ([IO.File]::Exists($completed.solvedFile+'.status') -or [IO.File]::Exists($completed.solvedFile+'.recovery') -or
            [IO.File]::ReadAllText((Join-Path $completed.jobDir 'solve.status')) -ne 'Done' -or
            [IO.File]::ReadAllText((Join-Path $completed.jobDir 'solve.recovery')) -ne 'recovery-location') {
            throw 'Completed solve metadata must be archived before export, including when export fails'
        }
    }
    Write-Output 'PASS native recovery and status stay with a failed solve; successful solves archive both before export'
    Write-Output 'PASS an export failure reports the existing solved model and the export-only command'

    $legacyModels=Join-Path $box 'legacy\solved'
    [void][IO.Directory]::CreateDirectory($legacyModels)
    $friendly='模型_202611251125'
    foreach ($tail in '20261126081530_12abcd88','20261126082530_face11aa') {
        [IO.File]::WriteAllText((Join-Path $legacyModels ($friendly+'_'+$tail+'.mph')),'fixture')
    }
    $legacy=Start-Controller ('-ComsolPath "'+$batch+'" -Models "'+$legacyModels+'" -Recipe test -Mode export -ModelIndex a')
    $controllers+=$legacy
    Wait-ExitCode $legacy 0
    $exports=@(Read-Jobs | Where-Object { $_.model.StartsWith($legacyModels) })
    if ($exports.Count -ne 2) { throw 'Expected two saved models' }
    foreach ($folder in $friendly,($friendly+' (2)')) {
        $dest=Join-Path $output $folder
        $logs=Join-Path $dest 'log'
        if (-not [IO.File]::Exists((Join-Path $dest ($friendly+'.csv'))) -or
            -not [IO.File]::Exists((Join-Path $logs 'job.properties')) -or
            @((Get-ChildItem -LiteralPath $dest -Directory) | Where-Object { $_.Name -ne 'log' }).Count) { throw 'Legacy IDs or mismatched result and log folders' }
    }
    Write-Output 'PASS two legacy solved inputs with the same readable name export without IDs or overwriting each other'
    # Solve without Java or a recipe. Interrupt the controller and reattach.
    [IO.File]::Move($java,$java+'.disabled')
    $statsFile = Join-Path $local 'comsol-export/state/stats.json'
    $before = [IO.File]::ReadAllText($statsFile)
    if (-not [IO.File]::Exists((Join-Path $models 'archive/G.mph')) -or
        @(Get-ChildItem -LiteralPath $legacyModels -Filter '*.mph').Count -ne 2) { throw 'Wrong archive boundary for failed export or export-only' }
    $only = Start-Controller ('-ComsolPath "'+$batch+'" -Models "..\models" -Mode solve-only -ModelIndex 5') -Direct
    $controllers += $only
    $jh = Wait-State 'H' 'running' $only
    $only.Proc.Kill(); $only.Proc.WaitForExit()
    [IO.File]::WriteAllText((Join-Path $jh.jobDir 'TEMP_finish_solve'),'ok')
    $again = Start-Controller ('-ComsolPath "'+$batch+'" -Resume') -Direct
    $controllers += $again
    Wait-ExitCode $again 0
    $jh = Read-Jobs | Where-Object id -eq 'H'
    if ($jh.archivedSource -ne (Join-Path $models 'archive\H.mph') -or [IO.File]::Exists($jh.model) -or
        -not [IO.File]::Exists($jh.archivedSource)) { throw 'Resume missed the source archive' }
    if ($jh.status -ne 'done' -or $jh.mode -ne 'solve-only' -or -not [IO.File]::Exists($jh.solvedFile) -or
        [IO.File]::ReadAllText((Join-Path $jh.jobDir 'TEMP_solve_count')) -ne '1' -or
        [IO.File]::ReadAllText((Join-Path $jh.jobDir 'launch-solve.txt')) -match '\s-study\s' -or
        [IO.File]::Exists((Join-Path $jh.jobDir 'launch.txt')) -or [IO.File]::Exists((Join-Path $jh.jobDir 'exported')) -or
        $before -ne [IO.File]::ReadAllText($statsFile)) { throw 'Solve-only resume exported, repeated or lost a solve' }
    Write-Output 'PASS solve-only without Java, interrupted controller, saved output and no export or export statistic'

    # Reuse the actual terminal selection, publishing and hidden controller without a desktop.
    $entry = [IO.File]::ReadAllText((Join-Path $scriptDir 'cli.ps1'))
    $entry = $entry.Substring(0,$entry.IndexOf('$script:UseTerminal =')) + @'
. (Join-Path $ScriptDir 'driver\ConsoleUi.ps1')
$comsolBatch = $ComsolPath
$Models = Resolve-ModelsFolder $Models
Initialize-CpuGroups
$ui = [ComsolCli.Terminal]::new($script:CliVersion, [ComsolCli.CpuGroups]::Topology())
try {
    $session = New-TerminalSession
    $tracked = $session.Dirs
    if ((Get-TerminalSnapshot $tracked).Rows.Count) { throw 'New window inherited another batch' }
    $catalog = Get-TerminalCatalog $Models
    Set-TerminalCatalog $ui $catalog
    foreach ($key in 'W','M','Tab','S','Enter') { $ui.Key($key,0,$false,$false) }
    $request = $ui.Next(100)
    if ($request.Kind -ne 'Submit' -or $request.Mode -ne 1 -or $request.Groups[0] -ne 0) { throw 'Key bindings' }
    $guard = Open-QueueGuard
    try { $child = Submit-Terminal $request $catalog $session $ui } finally { $guard.Dispose() }
    if (-not $child.WaitForExit(40000) -or $child.ExitCode -ne 0) { throw 'Background controller failed or timed out' }
    $rows = (Get-TerminalSnapshot $tracked).Rows
    $ui.SetJobs($rows)
    Sync-TerminalArchive $ui $catalog
    if ($rows.Count -ne 1 -or -not $tracked.Contains($rows[0].Dir) -or $rows[0].Stage -ne '求解完成' -or
        $rows[0].Detail -notlike '*archive/I.mph*solved/I.mph' -or $catalog.Source.Name -contains 'I.mph') { throw 'Missing solve-only handoff or stale catalog' }
    $child.Dispose()
    $java = Join-Path $Root 'installation/java/win64/jre/bin/java.exe'
    [IO.File]::Move($java+'.disabled',$java)
    function Open-Workspace {
        $ui.Key('N',0,$false,$false)
        if ($ui.Next(0).Kind -ne 'Refresh') { throw 'Workspace refresh missing' }
        $next = Get-TerminalCatalog $Models
        Set-TerminalCatalog $ui $next $catalog
        $script:catalog = $next
    }
    Open-Workspace
    foreach ($key in 'M','Spacebar') { $ui.Key($key,0,$false,$false) }
    $ui.Key('Enter',0,$false,$true)
    $request = $ui.Next(100)
    if ($request.Mode -ne 2 -or $request.Recipes.Count -ne 1) { throw 'Export keys' }
    $guard = Open-QueueGuard
    try { $child = Submit-Terminal $request $catalog $session $ui } finally { $guard.Dispose() }
    if ($ui.Watching -or $ui.SelectedDir -eq $rows[0].Dir) { throw 'Continuous submission lost the new job or changed pages' }
    $ui.Key('P',0,$false,$false)
    if (-not $child.WaitForExit(40000) -or $child.ExitCode -ne 0) { throw 'Terminal export failed or timed out' }
    $child.Dispose()
    $exportJob = @(Get-Queue)[-1]
    $snapshot = Get-TerminalSnapshot $tracked
    $ui.SetJobs($snapshot.Rows)
    if ($snapshot.Rows.Count -ne 2 -or $snapshot.Rows[1].Dir -ne $rows[0].Dir -or
        $snapshot.Rows[0].Dir -ne $exportJob.jobDir -or $snapshot.Total -ne @(Get-Queue).Count) { throw 'Expected newest batch first with shared totals' }
    $ui.Key('Delete',0,$false,$false)
    $ui.SetJobs((Get-TerminalSnapshot $tracked).Rows)
    $page = ($ui.Frame(90,24) -replace '\x1b\[[0-9;]+m','') -join ''
    if ($page -notmatch '求解完成' -or $page -match '导出完成' -or $ui.Next(0) -or
        (Get-TerminalSnapshot $tracked).Rows.Count -ne 2) { throw 'Removing a result edited the queue or lost focus' }
    if (-not [IO.File]::Exists((Join-Path $exportJob.pinnedDriver 'ExportDriver.class')) -or
        -not [IO.File]::Exists((Join-Path $exportJob.pinnedDriver 'Invoke-BatchSolve.ps1'))) { throw 'TUI worker files not pinned' }
    if (-not $exportJob.tui -or $exportJob.model -ne $catalog.Solved[0].FullName -or $exportJob.status -ne 'done' -or
        $exportJob.mode -ne 'export' -or [IO.File]::Exists((Join-Path $exportJob.jobDir 'launch-solve.txt')) -or
        -not [IO.File]::Exists((Join-Path $exportJob.jobDir 'exported'))) { throw 'Saved model was not exported directly' }

    # Force the post-publication failure without starting a third worker.
    function Start-BatchController { throw 'simulated controller launch failure' }
    Open-Workspace
    foreach ($key in 'M','M','Spacebar') { $ui.Key($key,0,$false,$false) }
    $ui.Key('Enter',0,$false,$false)
    $request = $ui.Next(100)
    if ($request.Mode -ne 1) { throw 'Expected a solve-only request' }
    $guard = Open-QueueGuard
    try { $child = Submit-Terminal $request $catalog $session $ui } finally { $guard.Dispose() }
    $lastJob = @(Get-Queue)[-1]
    $ui.SetJobs((Get-TerminalSnapshot $tracked).Rows)
    $page = ($ui.Frame(90,24) -replace '\x1b\[[0-9;]+m','') -join ''
    if ($child -or $lastJob.status -ne 'pending' -or -not $tracked.Contains($lastJob.jobDir) -or
        $page -notmatch 'run.bat -Resume' -or -not $ui.Watching) { throw 'Lost a queued job after launch failure' }
    Open-Workspace
    $ui.Key('Enter',0,$false,$true)
    if ($ui.Next(0)) { throw 'Model still selected after a queued submission' }
    # No hardware required: publish an automatic pair against the pending G0.
    $request.Policy = 'initial-auto'
    $request.Models = @(0..($catalog.Source.Count-1) | Where-Object {
        $catalog.Source[$_].FullName -ne $lastJob.model
    } | Select-Object -First 2)
    $request.Sample = @([ComsolCli.CpuGroup]@{Id=0;Count=64;Idle=63},[ComsolCli.CpuGroup]@{Id=1;Count=24;Idle=22},
                        [ComsolCli.CpuGroup]@{Id=2;Count=64;Idle=61})
    $guard = Open-QueueGuard
    try { $null = Submit-Terminal $request $catalog $session $ui } finally { $guard.Dispose() }
    $pair = @(Get-Queue)[-2..-1]
    if ($lastJob.requestedCpuGroup -ne 0 -or ($pair.requestedCpuGroup -join ',') -ne '2,1') {
        throw ('Automatic pair reused a queued group: ' + ($pair.requestedCpuGroup -join ','))
    }
} finally { $ui.Dispose(); foreach ($lease in $session.Leases.Values) { $lease.Dispose() } }
'@
    [IO.File]::WriteAllText((Join-Path $scriptDir 'TEMP_submit.ps1'),$entry,[Text.Encoding]::UTF8)
    $terminal = Start-Controller ('-ComsolPath "'+$batch+'" -Models "..\models"') -Direct -Entry 'TEMP_submit.ps1'
    $controllers += $terminal
    $ji = Wait-State 'I' 'running' $terminal
    [IO.File]::WriteAllText((Join-Path $ji.jobDir 'TEMP_finish_solve'),'ok')
    Wait-ExitCode $terminal 0
    if ($ji.requestedCpuGroup -ne 0 -or [IO.File]::Exists((Join-Path $ji.jobDir 'launch.txt')) -or
        [IO.File]::ReadAllText((Join-Path $ji.resultDir 'EXPORT_MANIFEST.md')) -notmatch '导出 未请求') { throw 'Terminal solve-only handoff' }
    Write-Output 'PASS terminal selection, manual G0, hidden controller, solve-only and export in one session, local dismissal and queued launch failure'
    Write-Output 'PASS real submission path ranks a simulated three-group sample against a pending manual G0'
    $success = $true
} finally {
    # Release any fixture worker on assertion failure without touching other processes.
    foreach ($j in @(Read-Jobs)) {
        if ([IO.Directory]::Exists($j.jobDir)) { [IO.File]::WriteAllText((Join-Path $j.jobDir 'TEMP_finish_solve'),'cleanup') }
    }
    foreach ($ctl in $controllers) {
        if (-not $ctl.Proc.HasExited) { [void]$ctl.Proc.WaitForExit(8000) }
        $ctl.Proc.Dispose()
    }
    $target = [IO.Path]::GetFullPath($box)
    if ([IO.Path]::GetDirectoryName($target) -eq $tempRoot.TrimEnd('\') -and [IO.Path]::GetFileName($target) -like 'TEMP_comsol_windows_*') {
        if ($success) { Remove-Item -LiteralPath $target -Recurse -Force } else { Write-Warning "Test evidence: $target" }
    }
}
