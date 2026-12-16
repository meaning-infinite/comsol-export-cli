#requires -Version 5.1
. (Join-Path $PSScriptRoot 'TerminalState.ps1')
. (Join-Path $PSScriptRoot 'TerminalUpdates.ps1')
# Console input and rendering run independently. Only this thread touches the queue.
function Get-TerminalCatalog([string]$folder) {
    $archive = Join-Path $folder 'archive'
    if ([IO.Directory]::Exists($folder)) {
        try { [void][IO.Directory]::CreateDirectory($archive) }
        catch { Write-Verbose $_.Exception.Message }
    }
    $stamp = [IO.Directory]::GetLastWriteTimeUtc($archive)
    $raw = @(if ([IO.Directory]::Exists($folder)) { Get-ModelFiles $folder })
    $path = Join-Path $folder 'solved'
    $solved = @(if ([IO.Directory]::Exists($path)) { Get-ModelFiles $path })
    $issue = if (-not $raw.Count -and -not $solved.Count) { '放入模型后按 F5  ' + $folder } else { '' }
    try { $recipes = @(Get-Recipes -NamesOnly) }
    catch { $recipes = @(); $issue = $_.Exception.Message }
    [pscustomobject]@{ Source=$raw; Solved=$solved; Recipes=$recipes; Issue=$issue; Archive=$archive; ArchiveTime=$stamp }
}

# A controller can finish while the user is selecting the next batch. Keep the
# original ordering and recipe choices. Only F5 does a complete re-scan.
function Sync-TerminalArchive($ui, $catalog, [switch]$Force) {
    $stamp = [IO.Directory]::GetLastWriteTimeUtc($catalog.Archive)
    if (-not $Force -and $stamp -eq $catalog.ArchiveTime) { return }
    $removed = [Collections.Generic.List[int]]::new()
    $kept = @(for ($i = 0; $i -lt $catalog.Source.Count; $i++) {
        $item = $catalog.Source[$i]
        if ([IO.File]::Exists($item.Entry.Path)) { $item } else { $removed.Add($i) }
    })
    if ($removed.Count) {
        if (-not $ui.RemoveSources($removed.ToArray())) { return }
        $catalog.Source = $kept
    }
    $catalog.ArchiveTime = $stamp
}

function Set-TerminalCatalog($ui, $catalog) {
    $raw = @(foreach ($m in $catalog.Source) {
        if ($m.Missing) { '[失效] ' + $m.Name } else { [IO.Path]::GetFileName($m.FullName) }
    })
    $solved = @(foreach ($m in $catalog.Solved) {
        if ($m.Missing) { '[失效] solved/' + $m.Name } else { 'solved/' + [IO.Path]::GetFileName($m.FullName) }
    })
    $ui.SetCatalog([string[]]$raw, [string[]]$solved, [string[]]@($catalog.Recipes | ForEach-Object { $_.Name }))
    $ui.Notify($catalog.Issue)
}

function ConvertTo-TerminalRow($job) {
    $row = [ComsolCli.UiJob]::new()
    $row.Dir = $job.jobDir
    $row.Name = Get-JobName $job
    if ($job.created -match '^\d{4}-(\d{2}-\d{2})T(\d{2}:\d{2})') { $row.When = $Matches[1] + ' ' + $Matches[2] }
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
    if ($job.status -in @('done','killed','failed') -and $job.sourceEntry) {
        $row.SourceName = [IO.Path]::GetFileName($job.sourceEntry.Path)
        $note = ''
        if ($job.archivedSource) {
            $row.SourceName = ''
            $note = '已归档 archive/' + [IO.Path]::GetFileName($job.archivedSource)
        } elseif ($job.archiveError) { $note = '未归档 ' + $job.archiveError }
        if ($note) {
            if ($job.status -eq 'failed') { $row.Detail = ($row.Detail + '  ' + $note).Trim() }
            else { $row.Detail = ($note + '  ' + $row.Detail).Trim() }
        }
    }
    $row
}

# Session membership is assigned at submission. Shared jobs never reach log sampling.
function Get-TerminalSnapshot($tracked, $previous = $null) {
    if (-not $previous) {
        $rows = [Collections.Generic.List[ComsolCli.UiJob]]::new()
        $workers = @{}
        if ($tracked.Count) {
            foreach ($job in @(Get-Queue)) {
                if (-not $tracked.Contains([string]$job.jobDir)) { continue }
                if ($job.status -eq 'running') {
                    $workers[$rows.Count] = $job
                    $rows.Add($null)
                } else { $rows.Add((ConvertTo-TerminalRow $job)) }
            }
        }
        $previous = [pscustomobject]@{ Rows=$rows.ToArray(); Workers=$workers }
    }
    # Between queue changes only live rows need fresh progress data.
    foreach ($i in $previous.Workers.Keys) {
        $previous.Rows[$i] = ConvertTo-TerminalRow $previous.Workers[$i]
    }
    $previous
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

function Submit-Terminal($TuiRequest, $catalog, $terminalSession, $ui) {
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
    $pinnedDriver = Get-TerminalWorkerFiles $driverDir $solveOnly
    $jobs = @(Publish-JobBatch -TerminalSession $terminalSession)
    # Once queued, the jobs are resumable even if Windows refuses to start the controller.
    $terminalSession.Dirs.UnionWith([string[]]$jobs.jobDir)
    $ui.Submitted($jobs[0].jobDir, $TuiRequest.StayOnCreate, $jobs.Count)
    try { Start-BatchController $jobs[0].cpuBatchId }
    catch { $ui.Notify('已入队，未启动。请运行 run.bat -Resume 续跑') }
}

function Stop-TerminalJob([string]$dir, $tracked) {
    $lock = Enter-StateWrite
    try {
        $queue = @(Get-Queue)
        Initialize-HandoffStates $queue
        $targets = @($queue | Where-Object {
            $_.jobDir -eq $dir -and $_.status -eq 'running' -and $tracked.Contains([string]$_.jobDir)
        })
        if ($targets.Count -ne 1 -or [IO.File]::Exists((Join-Path $dir 'exported'))) { return '作业已结束' }
        $note = Stop-OneJob $targets[0]
        Save-Queue $queue
        return $note
    } finally { $lock.Dispose() }
}

function Start-Terminal {
    $restart = $env:COMSOL_EXPORT_RESTORE
    $env:COMSOL_EXPORT_RESTORE = $null
    $ticket = $env:COMSOL_TUI_LAUNCHER
    $managed = $ticket -match '^[0-9a-f]{32}$'
    $legacyRestart = -not $managed -and $restart -match '^[0-9a-f]{32}$'
    if ($legacyRestart) { Write-Host '  COMSOL TUI   正在重新打开…' }
    $comsolBatch = Resolve-Comsol $ComsolPath
    $Models = Resolve-ModelsFolder $Models
    # Keep the console path for SSH, explicit sizing and hosts without a desktop.
    $window = [Environment]::UserInteractive -and $PSVersionTable.PSEdition -eq 'Desktop' -and
        -not ($Console -or $WinWidth -or $WinDebug -or $env:SSH_CONNECTION -or $env:SSH_TTY -or
            $env:COMSOL_EXPORT_NORESIZE -eq '1' -or $env:TERM_PROGRAM)
    if ($window) {
        try { Import-CliRuntime -Desktop }
        catch { $window = $false; Write-Verbose $_.Exception.Message }
    }
    Initialize-CpuGroups
    $ui = [ComsolCli.Terminal]::new($script:CliVersion, [ComsolCli.CpuGroups]::Topology())
    $controllers = [Collections.ArrayList]::new()
    $session = New-TerminalSession
    $updates = $null
    try {
        $opened = $false
        if ($window -and $ui.PSObject.Methods['StartWindow']) {
            try { $ui.LoadIcon((Join-Path $ScriptDir 'assets/comsol-tui.ico')) } catch { Write-Verbose $_.Exception.Message }
            try { $opened = $ui.StartWindow($legacyRestart) } catch { Write-Verbose $_.Exception.Message }
        }
        if (-not $opened -and -not $ui.Start()) { $script:UseTerminal = $false; return }
        $catalog = Get-TerminalCatalog $Models
        Set-TerminalCatalog $ui $catalog
        $updates = New-TerminalUpdater
        Show-TerminalUpdate $updates $ui
        try {
            Restore-TerminalSession $session $restart 3>$null
            if ($session.Dirs.Count) { $ui.Submitted($session.Focus) }
        } catch { $ui.Notify($_.Exception.Message) }
        $last = $null
        $poll = [datetime]::MinValue
        $archivePoll = [datetime]::MinValue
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
                        'Archive' {
                            $guard = Open-QueueGuard
                            try { $message = Invoke-TerminalArchive $request $catalog $session $Models 3>$null }
                            finally { $guard.Dispose() }
                            $ui.Notify($message)
                            Sync-TerminalArchive $ui $catalog -Force
                        }
                        'Submit' {
                            $guard = Open-QueueGuard
                            try { $controller = Submit-Terminal $request $catalog $session $ui 3>$null }
                            finally { $guard.Dispose() }
                            if ($controller) { [void]$controllers.Add($controller) }
                        }
                        'History' { $ui.SetHistory([ComsolCli.UiJob[]]@(Get-TerminalHistory 3>$null)) }
                        'Toggle' {
                            Update-TerminalPreference $updates $ui $request.Mode
                            $ui.Notify('')
                        }
                        'Check' {
                            Start-TerminalUpdate $updates $ui -Manual
                            $ui.Notify('')
                        }
                        'Install' {
                            Start-TerminalUpdate $updates $ui -Install
                            $ui.Notify('')
                        }
                        'Kill' {
                            $guard = Open-QueueGuard
                            try { $message = Stop-TerminalJob $request.JobDir $session.Dirs 3>$null }
                            finally { $guard.Dispose() }
                            $ui.Notify($message)
                        }
                    }
                } catch { $ui.Notify($_.Exception.Message) }
                $last = $null
            }
            try { Step-TerminalUpdate $updates $ui }
            catch { $ui.Notify($_.Exception.Message) }
            if ($updates.Restart) { break }
            if ([datetime]::UtcNow -ge $archivePoll) {
                $archivePoll = [datetime]::UtcNow.AddSeconds(1)
                try { Sync-TerminalArchive $ui $catalog } catch { Write-Verbose $_.Exception.Message }
            }
            if (-not $ui.Watching -or -not $session.Dirs.Count) { $watching = $false; continue }
            if ($watching -and $last -and [datetime]::UtcNow -lt $poll) { continue }
            $poll = [datetime]::UtcNow.AddSeconds(1)
            try {
                foreach ($controller in @($controllers)) {
                    if (-not $controller.HasExited) { continue }
                    if ($controller.ExitCode -eq 1) { $ui.Notify('调度中断，可用 run.bat -Resume 接续') }
                    $controllers.Remove($controller)
                    $controller.Dispose()
                }
                $stampNow = [IO.File]::GetLastWriteTimeUtc($QueueFile)
                $changed = $last -ne $stampNow
                if ($changed) { $snapshot = $null }
                if ($changed -or $snapshot.Workers.Count -or -not $watching) {
                    $snapshot = Get-TerminalSnapshot $session.Dirs $snapshot 3>$null
                    $ui.SetJobs($snapshot.Rows)
                    $last = $stampNow
                }
            } catch { $ui.Notify($_.Exception.Message) }
            $watching = $true
        }
        $saveName = if (-not $updates.Restart) { 'last' }
                    elseif ($managed) { $ticket }
                    else { [guid]::NewGuid().ToString('N') }
        Save-TerminalSession $session $ui $saveName
    } finally {
        $ui.Dispose()
        foreach ($lease in $session.Leases.Values) { $lease.Dispose() }
        foreach ($controller in $controllers) { $controller.Dispose() }
        if ($updates.Worker) {
            $updates.Worker.Stop()
            $updates.Worker.Dispose()
        }
    }
    if ($updates.Restart) {
        # The batch launcher can replace this PowerShell process instead of nesting
        # another console client. Jobs run in independent controller processes.
        if ($managed) { $script:CliExit = 75; return }
        # A direct cli.ps1 invocation (or a pre-2.1.1 launcher) has no restart loop.
        $env:COMSOL_EXPORT_RESTORE = $saveName
        $options = @('-Models',$Models,'-ComsolPath',$comsolBatch,'-Cores',$Cores)
        if ($Heap) { $options += @('-Heap',$Heap) }
        if ($Console) { $options += '-Console' }
        try {
            & (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -File (Join-Path $ScriptDir 'cli.ps1') @options
            $script:CliExit = $LASTEXITCODE
        } finally { $env:COMSOL_EXPORT_RESTORE = $null }
    }
}
