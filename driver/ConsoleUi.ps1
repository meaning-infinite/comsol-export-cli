#requires -Version 5.1
. (Join-Path $PSScriptRoot 'TerminalState.ps1')
. (Join-Path $PSScriptRoot 'TerminalUpdates.ps1')
. (Join-Path $PSScriptRoot 'Workspace.ps1')
. (Join-Path $PSScriptRoot 'AgentControl.ps1')
. (Join-Path $PSScriptRoot 'DeviceHub.ps1')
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
    [pscustomobject]@{ Source=$raw; Solved=$solved; Recipes=$recipes; Issue=$issue; Archive=$archive; ArchiveTime=$stamp; Archived=@() }
}

function Get-PreviousModelIndices($before, $after) {
    $old = @{}
    for ($i = 0; $i -lt $before.Count; $i++) { $old[$before[$i].Entry.Path] = $i }
    foreach ($item in $after) {
        $index = $old[$item.Entry.Path]
        if ($null -ne $index -and $before[$index].Entry.Stamp -eq $item.Entry.Stamp) { $index }
        else { -1 }
    }
}

function Show-TerminalArchive($ui, $catalog, [switch]$Background) {
    $items = @(if ([IO.Directory]::Exists($catalog.Archive)) {
        if ([IO.File]::GetAttributes($catalog.Archive) -band [IO.FileAttributes]::ReparsePoint) {
            throw '归档目录不能是文件系统链接'
        }
        Get-ModelFiles $catalog.Archive
    })
    $names = [string[]]@(foreach ($item in $items) {
        if ($item.Missing) { '[失效] ' + $item.Name } else { $item.Name }
    })
    if ($Background) {
        $indices = [int[]]@(Get-PreviousModelIndices $catalog.Archived $items)
        if (-not $ui.UpdateArchive($names,$indices)) { return $false }
    } else { $ui.SetArchive($names) }
    $catalog.Archived = $items
    if ($Background) { return $true }
}

function Get-TerminalSourceNames($source) {
    foreach ($m in $source) {
        if ($m.Missing) { '[失效] ' + $m.Name } else { [IO.Path]::GetFileName($m.FullName) }
    }
}

# Keep workspace selections attached to unchanged entries when an archive or
# restore changes the sorted list. Several shortcuts can share one target.
function Sync-TerminalArchive($ui, $catalog, [switch]$Force) {
    $stamp = [IO.Directory]::GetLastWriteTimeUtc($catalog.Archive)
    if (-not $Force -and $stamp -eq $catalog.ArchiveTime) { return }
    if (-not $Force -and $ui.ViewingArchive -and -not (Show-TerminalArchive $ui $catalog -Background)) { return }
    $source = @(Get-ModelFiles ([IO.Path]::GetDirectoryName($catalog.Archive)))
    $indices = @(Get-PreviousModelIndices $catalog.Source $source)
    if (-not $ui.UpdateSources([string[]]@(Get-TerminalSourceNames $source),[int[]]$indices)) { return }
    $catalog.Source = $source
    $catalog.ArchiveTime = $stamp
}

function Set-TerminalCatalog($ui, $catalog, $previous = $null) {
    $raw = @(Get-TerminalSourceNames $catalog.Source)
    $solved = @(foreach ($m in $catalog.Solved) {
        if ($m.Missing) { '[失效] solved/' + $m.Name } else { 'solved/' + [IO.Path]::GetFileName($m.FullName) }
    })
    $choices = [string[]]@($catalog.Recipes | ForEach-Object { $_.Name })
    if ($previous) {
        $sources = [int[]]@(Get-PreviousModelIndices $previous.Source $catalog.Source)
        $exports = [int[]]@(Get-PreviousModelIndices ($previous.Solved + $previous.Source) ($catalog.Solved + $catalog.Source))
        $ui.RefreshCatalog([string[]]$raw, [string[]]$solved, $choices, $sources, $exports)
    } else { $ui.SetCatalog([string[]]$raw, [string[]]$solved, $choices) }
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
            $started = [datetimeoffset]::MinValue
            if ($job.pid -gt 0 -and [datetimeoffset]::TryParse([string]$job.workerStartUtc,[ref]$started) -and
                $started.Year -gt 1601) {
                $row.WorkerPid = $job.pid
                $row.WorkerStart = $started.ToFileTime()
            }
            $info = Get-ProgressInfo $job
            $row.Export = $info.Phase -eq 'export'
            $row.Stage = '{0} {1}/{2}' -f $info.PhaseLabel,$info.PhaseNo,$info.PhaseAll
            $row.Detail = ($info.StageName + '  ' + $info.StageDetail).Trim()
            $row.Pct = $info.Pct
            $row.Elapsed = $info.TotalElapsed
            $row.Eta = $info.Eta
            $row.RoughEta = $info.RoughEta
            $row.At = $info.SampledAt
        }
        'pending' {
            $row.Stage = if ($job.waitReason) { $job.waitReason } else { '排队' }
        }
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
function Get-TrackedJobRow($job,$owners) {
    $row=ConvertTo-TerminalRow $job
    if ($owners -and $owners[$job.jobDir]) { $row.Name='['+$owners[$job.jobDir]+'] '+$row.Name }
    $row
}

function Get-TerminalSnapshot($tracked, $previous = $null, $owners = $null) {
    if (-not $previous) {
        $rows = [Collections.Generic.List[ComsolCli.UiJob]]::new()
        $workers = @{}
        $queue = @(Get-Queue)
        $ended = 0
        $mine = @(foreach ($item in $queue) {
            if ($item.status -in @('done','failed','killed')) { $ended++ }
            if ($tracked.Contains([string]$item.jobDir)) { $item }
        })
        foreach ($job in Get-NewestTerminalJobs $mine) {
            if ($job.status -eq 'running') {
                $workers[$rows.Count] = $job
                $rows.Add($null)
            } else { $rows.Add((Get-TrackedJobRow $job $owners)) }
        }
        $previous = [pscustomobject]@{ Rows=$rows.ToArray(); Workers=$workers; Total=$queue.Count; Ended=$ended }
    }
    # Between queue changes only live rows need fresh progress data.
    foreach ($i in $previous.Workers.Keys) {
        $previous.Rows[$i] = Get-TrackedJobRow $previous.Workers[$i] $owners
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
    $ui.Submitted($jobs[-1].jobDir, $TuiRequest.StayOnCreate, $jobs.Count)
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

# Give the desktop its own process without a console. The caller returns only
# after the new window is ready, so a startup failure can use the original console.
function Start-TerminalDesktop([string]$modelsPath,[string]$batchPath,[string]$restore) {
    $id=[guid]::NewGuid().ToString('N')
    $arguments=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',
        (Join-Path $ScriptDir 'cli.ps1'),'-Models',$modelsPath,'-ComsolPath',$batchPath,'-Cores',[string]$Cores)
    if ($Heap) { $arguments+=@('-Heap',$Heap) }
    # Windows PowerShell 5.1 has no ProcessStartInfo.ArgumentList.
    $quoted=foreach ($arg in $arguments) {
        '"' + (($arg -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
    }
    $si=[Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'),($quoted -join ' '))
    $si.WorkingDirectory=(Get-Location).ProviderPath
    $si.UseShellExecute=$false
    $si.CreateNoWindow=$true
    $si.WindowStyle=[Diagnostics.ProcessWindowStyle]::Hidden
    $si.EnvironmentVariables['COMSOL_TUI_LAUNCHER']=$id
    $si.EnvironmentVariables['COMSOL_TUI_DESKTOP']=$id
    $si.EnvironmentVariables['COMSOL_EXPORT_RESTORE']=$restore
    $ready=[Threading.EventWaitHandle]::new($false,'ManualReset',('Local\ComsolDesktop-'+$id))
    $child=$null
    try {
        $child=[Diagnostics.Process]::Start($si)
        while (!$ready.WaitOne(100)) {
            if ($child.HasExited) { return $ready.WaitOne(0) }
        }
        return $true
    } finally {
        if ($child) { $child.Dispose() }
        $ready.Dispose()
    }
}

function Confirm-TerminalDesktop([string]$id) {
    # If the launcher exited early, its event disappeared. The desktop can still run.
    $ready=[Threading.EventWaitHandle]::new($false,'ManualReset',('Local\ComsolDesktop-'+$id))
    try { [void]$ready.Set() } finally { $ready.Dispose() }
}

function Start-Terminal {
    $restart = $env:COMSOL_EXPORT_RESTORE
    $env:COMSOL_EXPORT_RESTORE = $null
    $ticket = $env:COMSOL_TUI_LAUNCHER
    $managed = $ticket -match '^[0-9a-f]{32}$'
    $legacyRestart = -not $managed -and $restart -match '^[0-9a-f]{32}$'
    if ($legacyRestart) { Write-Host '  COMSOL 控制中台   正在重新打开…' }
    $comsolBatch = Resolve-Comsol $ComsolPath
    $Models = Resolve-ModelsFolder $Models
    # Keep the console path for SSH, explicit sizing and hosts without a desktop.
    $window = [Environment]::UserInteractive -and $PSVersionTable.PSEdition -eq 'Desktop' -and
        -not ($Console -or $WinWidth -or $WinDebug -or $env:SSH_CONNECTION -or $env:SSH_TTY -or
            $env:COMSOL_EXPORT_NORESIZE -eq '1' -or $env:TERM_PROGRAM)
    if ($window -and !$script:DesktopTicket) {
        try {
            if (Start-TerminalDesktop $Models $comsolBatch $restart) { return }
        } catch { Write-Verbose $_.Exception.Message }
    }
    if ($script:DesktopTicket) { Import-CliRuntime -Desktop }
    Initialize-CpuGroups
    $ui = [ComsolCli.Terminal]::new($script:CliVersion, [ComsolCli.CpuGroups]::Topology())
    if ($restart) { $ui.BeginDeviceRestore() }
    $controllers = [Collections.ArrayList]::new()
    $session = New-TerminalSession
    $updates = $null
    $hub = $null
    $agent = @{Pipe=$null;Ticket=0}
    $logging=$false
    try {
        try {
            Initialize-WorkspaceTypes
            [ComsolCli.SoftwareLog]::Start((Join-Path $StoreDir 'logs\software'),'tui',$script:CliVersion)
            $logging=$true
        } catch { Write-Verbose $_.Exception.Message }
        $opened = $false
        if ($script:DesktopTicket) {
            try { $ui.LoadIcon((Join-Path $ScriptDir 'assets/comsol-tui.ico')) } catch { Write-Verbose $_.Exception.Message }
            $opened=$ui.StartWindow()
            if (!$opened) { throw '桌面窗口启动失败' }
        }
        if (-not $opened -and -not $ui.Start()) { $script:UseTerminal = $false; return }
        if ($logging) { [ComsolCli.SoftwareLog]::Info('tui.ready') }
        $catalog = Get-TerminalCatalog $Models
        Set-TerminalCatalog $ui $catalog
        $updates = New-TerminalUpdater
        $updates.Folder=$session.Folder
        $updates.Agent=$agent
        Show-TerminalUpdate $updates $ui
        try {
            Restore-TerminalSession $session $restart 3>$null
            if ($session.Dirs.Count) { $ui.Submitted($session.Focus) }
        } catch { $ui.Notify($_.Exception.Message) }
        try {
            $hub=New-DeviceHub $Models $session.Folder $session.Hub
            $hub.Updater=$updates
            $updates.Devices=$hub.Devices
            Sync-HubDisplay $hub $ui
        } catch {
            if ($logging) { [ComsolCli.SoftwareLog]::Failure('devices.load_failed',$_.Exception) }
            $ui.Notify('设备列表未加载，请检查配对目录和 Windows PowerShell 环境')
        } finally {
            if ($restart) {
                $localCatalog=$catalog
                Restore-HubSession $hub $ui $session.Hub
            }
        }
        if ($script:DesktopTicket) { Confirm-TerminalDesktop $script:DesktopTicket }
        $last = $null
        $controllerPoll = [datetime]::MinValue
        $poll = [datetime]::MinValue
        $archivePoll = [datetime]::MinValue
        $watching = $false
        while ($true) {
            $request = $ui.Next(150)
            if ($request) {
                if ($request.Kind -eq 'Quit') { break }
                if ($request.Kind -eq 'Error') { throw $request.JobDir }
                try {
                    if ($updates.Request -and $request.Kind -in 'Check','Install','Toggle') {
                        throw '正在处理已授权的远程更新，请稍后再试。'
                    }
                    if ($request.Kind -in 'Add','Manage','Rename','Switch','Link') {
                        if (!$hub) { throw '设备管理不可用，请检查 Windows PowerShell 和 .NET Framework 4.8' }
                        $wasRemote=$ui.Remote
                        if (!$wasRemote -and $request.Kind -eq 'Switch') { $localCatalog=$catalog }
                        Invoke-HubCommand $hub $request $ui $catalog
                        if ($wasRemote -and !$ui.Remote) {
                            $next=Get-TerminalCatalog $Models
                            Set-TerminalCatalog $ui $next $localCatalog
                            $catalog=$next
                        }
                        $last=$null
                        continue
                    }
                    if ($request.DeviceId -and $request.DeviceId -ne $ui.ActiveDeviceId) { throw '计算目标已切换，请重新操作' }
                    if ($request.Remote) {
                        $device=$hub.Devices[$request.DeviceId]
                        if (!$device -or $device.Id -eq 'local') { throw '计算端已移除，请重新选择设备' }
                        if ($request.Kind -eq 'Refresh') { $catalog=Get-TerminalCatalog $Models }
                        Invoke-WorkspaceClient $device.Link $device.State $request $ui $catalog
                        continue
                    }
                    if ($ui.Remote -and $request.Kind -notin 'Toggle','Check','Install') { throw '请先切回本机' }
                    switch ($request.Kind) {
                        'Refresh' {
                            $next = Get-TerminalCatalog $Models
                            if ($request.PreserveSelection) { Set-TerminalCatalog $ui $next $catalog }
                            else { Set-TerminalCatalog $ui $next }
                            $catalog = $next
                        }
                        'ListArchive' { Show-TerminalArchive $ui $catalog }
                        { $_ -in @('Archive','Restore') } {
                            $guard = Open-QueueGuard
                            try { $message = Invoke-TerminalArchive $request $catalog $session $Models 3>$null }
                            finally { $guard.Dispose() }
                            if ($request.Kind -eq 'Restore') { Show-TerminalArchive $ui $catalog }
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
                } catch {
                    if ($logging) { [ComsolCli.SoftwareLog]::Failure('tui.command_failed',$_.Exception) }
                    $ui.Notify($_.Exception.Message)
                }
                $last = $null
            }
            if ($hub) {
                Step-DeviceHub $hub $session $ui $catalog $controllers $agent
                if ($hub.JobsChanged) {
                    $last=$snapshot=$null
                    $hub.JobsChanged=$false
                }
            }
            try { Step-TerminalUpdate $updates $ui }
            catch { $ui.Notify($_.Exception.Message) }
            if ($updates.Restart) { break }
            if (!$ui.Remote -and [datetime]::UtcNow -ge $archivePoll) {
                $archivePoll = [datetime]::UtcNow.AddSeconds(1)
                try { Sync-TerminalArchive $ui $catalog } catch { Write-Verbose $_.Exception.Message }
            }
            if ($controllers.Count -and [datetime]::UtcNow -ge $controllerPoll) {
                $controllerPoll=[datetime]::UtcNow.AddSeconds(1)
                foreach ($controller in @($controllers)) {
                    if (-not $controller.HasExited) { continue }
                    if ($controller.ExitCode -eq 1) { $ui.ReportTransfer('调度中断，可用 run.bat -Resume 接续') }
                    $controllers.Remove($controller)
                    $controller.Dispose()
                }
            }
            if (-not $ui.Watching) { $watching = $false; continue }
            if ($watching -and $last -and [datetime]::UtcNow -lt $poll) { continue }
            $poll = [datetime]::UtcNow.AddSeconds(1)
            try {
                $stampNow = [IO.File]::GetLastWriteTimeUtc($QueueFile)
                $changed = $last -ne $stampNow
                if ($changed) { $snapshot = $null }
                if ($changed -or $snapshot.Workers.Count -or -not $watching) {
                    $tracked=Get-HubTrackedJobs $hub $session
                    $snapshot = Get-TerminalSnapshot $tracked.Dirs $snapshot $tracked.Owners 3>$null
                    $ui.SetJobs($snapshot.Rows,$snapshot.Total,$snapshot.Ended)
                    $last = $stampNow
                }
            } catch { $ui.Notify($_.Exception.Message) }
            $watching = $true
        }
        $saveName = if (-not $updates.Restart) { 'last' }
                    elseif ($managed) { $ticket }
                    else { [guid]::NewGuid().ToString('N') }
        $hubState=if ($updates.Restart) { Get-HubRestartState $hub $ui }
        if ($ui.Remote) { $null=$ui.SwitchDevice('local') }
        Save-TerminalSession $session $ui $saveName $hubState
    } catch {
        if ($logging) { [ComsolCli.SoftwareLog]::Failure('tui.failed',$_.Exception) }
        throw
    } finally {
        if ($agent.Pipe) { $agent.Pipe.Dispose() }
        if ($hub) { Close-DeviceHub $hub }
        if ($logging) { [ComsolCli.SoftwareLog]::Stop() }
        $ui.Dispose()
        foreach ($lease in $session.Leases.Values) { $lease.Dispose() }
        foreach ($controller in $controllers) { $controller.Dispose() }
        if ($updates.Worker) {
            $updates.Worker.Stop()
            $updates.Worker.Dispose()
        }
        if ($updates) { Release-TerminalInstall $updates }
    }
    if ($updates.Restart) {
        # The original batch has already exited for desktop windows.
        if ($script:DesktopTicket) {
            if (!(Start-TerminalDesktop $Models $comsolBatch $saveName)) {
                [void][Windows.Forms.MessageBox]::Show('更新已完成，请重新打开 run.bat。','COMSOL 控制中台')
            }
            return
        }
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
