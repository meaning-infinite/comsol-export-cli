#requires -Version 5.1
# Real Windows counters and a short-lived, hidden child. No model or queue.
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot '../driver/CpuPlacement.ps1')
Import-CliRuntime
$layout=[ComsolCli.CpuGroups]::Topology()
$ui=[ComsolCli.Terminal]::new('test',$layout)
$me=[Diagnostics.Process]::GetCurrentProcess()
$flags=[Reflection.BindingFlags]'Instance,NonPublic'
function Get-WorkerFrame {
    ($ui.Frame(100,22) -replace '\x1b\[[0-9;]+m','') -join [Environment]::NewLine
}
function Wait-WorkerFrame([string]$pattern) {
    $deadline=[datetime]::UtcNow.AddSeconds(7)
    do {
        Start-Sleep -Milliseconds 125
        $frame=Get-WorkerFrame
        if ($frame -match $pattern) { return $frame }
    } while ([datetime]::UtcNow -lt $deadline)
    throw "No match for $pattern in $frame"
}
$child=$null
try {
    $scriptText=@'
[Console]::WriteLine('ready')
if ([Console]::ReadLine() -eq 'go') {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while ($clock.ElapsedMilliseconds -lt 3200) { }
    [Console]::WriteLine('idle')
    [void][Console]::ReadLine()
}
'@
    $si=[Diagnostics.ProcessStartInfo]::new()
    $si.FileName=Join-Path $PSHOME 'powershell.exe'
    $si.Arguments='-NoProfile -NonInteractive -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($scriptText))
    $si.UseShellExecute=$false
    $si.CreateNoWindow=$true
    $si.RedirectStandardInput=$si.RedirectStandardOutput=$true
    $child=[Diagnostics.Process]::Start($si)
    if ($child.StandardOutput.ReadLine() -ne 'ready') { throw 'Child startup failed' }
    $row=[ComsolCli.UiJob]@{Dir='job';Name='worker';Group=0;Stage='求解';Status='running';Pct=35
        WorkerPid=$me.Id;WorkerStart=$me.StartTime.ToFileTime()}
    $ui.Key('P',0,$false,$false)
    $ui.SetJobs(@($row))
    $method=$ui.GetType().GetMethod('SampleLoop',$flags)
    $thread=[Threading.Thread]::new([Threading.ThreadStart]$method.CreateDelegate([Threading.ThreadStart],$ui))
    $thread.IsBackground=$true
    $ui.GetType().GetField('sampler',$flags).SetValue($ui,$thread)
    $thread.Start()
    $initial=Wait-WorkerFrame '作业 0\.[0-3] 核'
    if ($initial -notmatch '采样 (\d\d:\d\d:\d\d)' -or $initial -match '--%') { throw $initial }
    $at=$Matches[1]
    $child.StandardInput.WriteLine('go')
    $busy=Wait-WorkerFrame '作业 (0\.[4-9]|[1-9]\d*\.\d) 核'
    if ($busy.Contains('采样 '+$at)) { throw 'Stuck timestamp' }
    if ($child.StandardOutput.ReadLine() -ne 'idle') { throw 'Child load failed' }
    $null=Wait-WorkerFrame '作业 0\.[0-3] 核'
    Write-Output 'PASS live sampling follows a busy child and returns to idle without user input'
    $row.WorkerStart=$me.StartTime.AddSeconds(-30).ToFileTime()
    $ui.SetJobs(@($row))
    if ((Get-WorkerFrame) -notmatch '作业 -- 核') { throw 'Stale PID match' }
    Start-Sleep -Milliseconds 1300
    if ((Get-WorkerFrame) -notmatch '作业 -- 核') { throw 'Reused PID sampled' }
    Write-Output 'PASS a reused PID cannot inherit a worker CPU measurement'
} finally {
    $ui.Dispose()
    if ($child) {
        $child.StandardInput.Close()
        [void]$child.WaitForExit(5000)
        $child.Dispose()
    }
    $me.Dispose()
}
