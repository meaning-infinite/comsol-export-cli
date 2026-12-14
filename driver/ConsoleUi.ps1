#requires -Version 5.1
# Console input and rendering run independently. Only this thread touches the queue.
function Get-TerminalCatalog([string]$folder) {
    $raw = @(if ([IO.Directory]::Exists($folder)) { Get-ModelFiles $folder })
    $path = Join-Path $folder 'solved'
    $solved = @(if ([IO.Directory]::Exists($path)) { Get-ModelFiles $path })
    $issue = if (-not $raw.Count -and -not $solved.Count) { '放入模型后按 F5  ' + $folder } else { '' }
    try { $recipes = @(Get-Recipes -NamesOnly) }
    catch { $recipes = @(); $issue = $_.Exception.Message }
    [pscustomobject]@{ Source=$raw; Solved=$solved; Recipes=$recipes; Issue=$issue }
}

function Set-TerminalCatalog($ui, $catalog) {
    $raw = @(foreach ($m in $catalog.Source) {
        if ($m.Missing) { '[失效] ' + $m.Name } else { [IO.Path]::GetFileName($m.FullName) }
    })
    $solved = @(foreach ($m in $catalog.Solved) {
        if ($m.Missing) { '[失效] solved/' + $m.Name } else { 'solved/' + [IO.Path]::GetFileName($m.FullName) }
    })
    $ui.SetCatalog([string[]]$raw, [string[]]$solved, [string[]]@($catalog.Recipes | ForEach-Object { $_.Name }))
    $ui.Notify($catalog.Issue, $false)
}

function Get-TerminalJobs($queue) {
    $history = @($queue | Where-Object { $_.status -notin @('pending','running') } | Select-Object -Last 12)
    [array]::Reverse($history)
    $ordered = @($queue | Where-Object status -eq 'running') + @($queue | Where-Object status -eq 'pending') + $history
    foreach ($job in $ordered) {
        $row = [ComsolCli.UiJob]::new()
        $row.Dir = $job.jobDir
        $row.Name = Get-JobName $job
        $row.Status = $job.status
        if ($null -ne $job.cpuGroup) { $row.Group = $job.cpuGroup }
        elseif ($null -ne $job.requestedCpuGroup) { $row.Group = $job.requestedCpuGroup }
        elseif ($job.status -eq 'running' -and [ComsolCli.CpuGroups]::Topology().Length -eq 1) { $row.Group = 0 }
        if ($null -ne $job.duration) { $row.Elapsed = $job.duration }
        $row.Detail = $job.recipe
        if ($job.mode -eq 'solve-only') { $row.Detail = '仅求解' }
        switch ($job.status) {
            'running' {
                $info = Get-ProgressInfo $job
                $row.Export = $info.Phase -eq 'export'
                $row.Stage = '{0} {1}/{2}' -f $info.PhaseLabel,$info.PhaseNo,$info.PhaseAll
                $row.Detail = ($info.StageName + '  ' + $info.StageDetail).Trim()
                $row.Pct = $info.Pct
                $row.Elapsed = $info.TotalElapsed
                $row.Eta = $info.Eta
                $row.At = $info.SampledAt
            }
            'pending' { $row.Stage = '排队' }
            'done' {
                $row.Pct = 100
                if ($job.mode -eq 'solve-only') {
                    $row.Stage = '求解完成'
                    $row.Detail = 'solved/' + [IO.Path]::GetFileName($job.solvedFile)
                } else { $row.Stage = '导出完成' }
            }
            'failed' {
                $row.Stage = '失败'
                $row.Detail = (@($job.solveError,$job.cpuPlacementError,$job.exitcode) | Where-Object { $_ }) -join '  '
            }
            default { $row.Stage = '已终止' }
        }
        $row
    }
}

function Start-BatchController([string]$id) {
    if ($id -notmatch '^[a-f0-9]{32}$') { throw '无效的调度批次' }
    $si = [Diagnostics.ProcessStartInfo]::new()
    $si.FileName = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $si.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $ScriptDir 'cli.ps1') + '" -DispatchBatch ' + $id
    $si.UseShellExecute = $false
    $si.CreateNoWindow = $true
    $si.WindowStyle = 'Hidden'
    $si.WorkingDirectory = $ScriptDir
    [Diagnostics.Process]::Start($si)
}

function Submit-Terminal($TuiRequest, $catalog) {
    $Stamp = Get-Date -Format 'yyyyMMddHHmm'
    $solveOnly = $TuiRequest.Mode -eq 1
    $doSolve = $TuiRequest.Mode -ne 2
    $source = $catalog.Source
    if (-not $doSolve) { $source = $catalog.Solved + $catalog.Source }
    $chosenModels = @(foreach ($i in $TuiRequest.Models) { $source[$i] })
    $chosenRecipes = @(foreach ($i in $TuiRequest.Recipes) {
        $item = $catalog.Recipes[$i]
        [pscustomobject]@{ Name=$item.Name; Data=(Read-RecipeData $item.Path) }
    })
    $sample = $TuiRequest.Sample
    if ($TuiRequest.Policy -eq 'batch-manual') {
        $group = [ComsolCli.CpuGroups]::Topology()[$TuiRequest.Groups[0]]
        if (-not $group -or $group.Count -lt $Cores) { throw '所选组的处理器数量不足。' }
    }
    $driverDir = Join-Path $ScriptDir 'driver'
    if (-not $solveOnly) {
        $comsolRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $comsolBatch))
        $javaExe = Join-Path $comsolRoot 'java\win64\jre\bin\java.exe'
        if (-not [IO.File]::Exists($javaExe)) { throw ('找不到 Java ' + $javaExe) }
        Assert-DriverFiles $comsolRoot $driverDir
    }
    . (Join-Path $driverDir 'Submission.ps1') 6>$null
    if (-not $publishReady) { throw '已取消' }
    $jobs = @(Publish-JobBatch)
    try { Start-BatchController $jobs[0].cpuBatchId }
    catch { throw '已入队，未启动。请运行 run.bat -Resume' }
}

function Stop-TerminalJob([string]$dir) {
    $lock = Enter-StateWrite
    try {
        $queue = @(Get-Queue)
        Initialize-HandoffStates $queue
        $targets = @($queue | Where-Object { $_.jobDir -eq $dir -and $_.status -eq 'running' })
        if ($targets.Count -ne 1 -or [IO.File]::Exists((Join-Path $dir 'exported'))) { return '作业已结束' }
        $note = Stop-OneJob $targets[0]
        Save-Queue $queue
        return $note
    } finally { $lock.Dispose() }
}

function Start-Terminal {
    $comsolBatch = Resolve-Comsol $ComsolPath
    $Models = Resolve-ModelsFolder $Models
    Initialize-CpuGroups
    $ui = [ComsolCli.Terminal]::new($script:CliVersion, [ComsolCli.CpuGroups]::Topology())
    $controllers = [Collections.ArrayList]::new()
    try {
        if (-not $ui.Start()) { $script:UseTerminal = $false; return }
        $catalog = Get-TerminalCatalog $Models
        Set-TerminalCatalog $ui $catalog
        $last = $null
        $poll = [datetime]::MinValue
        $watching = $false
        while ($true) {
            $request = $ui.Next(150)
            if ($request) {
                if ($request.Kind -eq 'Quit') { break }
                if ($request.Kind -eq 'Error') { throw $request.JobDir }
                try {
                    switch ($request.Kind) {
                        'Refresh' {
                            $catalog = Get-TerminalCatalog $Models
                            Set-TerminalCatalog $ui $catalog
                        }
                        'Submit' {
                            $guard = Open-QueueGuard
                            try { [void]$controllers.Add((Submit-Terminal $request $catalog 3>$null)) }
                            finally { $guard.Dispose() }
                            $ui.Notify('', $true)
                        }
                        'Kill' {
                            $guard = Open-QueueGuard
                            try { $message = Stop-TerminalJob $request.JobDir 3>$null }
                            finally { $guard.Dispose() }
                            $ui.Notify($message, $false)
                        }
                    }
                } catch { $ui.Notify($_.Exception.Message, $false) }
                $last = $null
            }
            if (-not $ui.Watching) { $watching = $false; continue }
            if ($watching -and $last -and [datetime]::UtcNow -lt $poll) { continue }
            $poll = [datetime]::UtcNow.AddSeconds(1)
            try {
                foreach ($controller in @($controllers)) {
                    if (-not $controller.HasExited) { continue }
                    if ($controller.ExitCode -eq 1) { $ui.Notify('调度中断，可用 run.bat -Resume 接续', $false) }
                    $controllers.Remove($controller)
                    $controller.Dispose()
                }
                $stampNow = [IO.File]::GetLastWriteTimeUtc($QueueFile)
                $changed = $last -ne $stampNow
                if ($changed) {
                    $queue = @(Get-Queue 3>$null)
                    # A log tick needs only the live workers. Rebuild other rows on queue changes.
                    $workers = @($queue | Where-Object status -eq 'running')
                    $otherRows = @(Get-TerminalJobs @($queue | Where-Object status -ne 'running'))
                    $last = $stampNow
                }
                if ($workers.Count -or $changed -or -not $watching) {
                    $rows = @(Get-TerminalJobs $workers) + $otherRows
                    $ui.SetJobs([ComsolCli.UiJob[]]$rows)
                }
            } catch { $ui.Notify($_.Exception.Message, $false) }
            $watching = $true
        }
    } finally {
        $ui.Dispose()
        foreach ($controller in $controllers) { $controller.Dispose() }
    }
}
