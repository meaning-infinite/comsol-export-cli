#requires -Version 5.1
# Background checks and installation share one worker. No installer is run on the input thread.
function New-TerminalUpdater {
    $file = Join-Path $StateDir 'tui-settings.json'
    $prefs = [ordered]@{ AutoInstall=$false; CheckOnline=$true; CheckOffline=$true; PreferMirror=$false; AutoArchive=$false }
    if ([IO.File]::Exists($file)) {
        try {
            $saved = [IO.File]::ReadAllText($file) | ConvertFrom-Json
            foreach ($key in @($prefs.Keys)) { if ($saved.$key -is [bool]) { $prefs[$key] = $saved.$key } }
        } catch { Write-Verbose $_.Exception.Message }
    } else { Write-TerminalJson $file $prefs }
    @{
        File=$file; Prefs=$prefs; Worker=$null; Candidate=$null; Repo='未检测'; Message=''
        Next=[datetime]::UtcNow.AddSeconds(1); Install=$false; Restart=$false
        AutoTried=''; PendingCheck=$false; Reserved=@(); Request=$null; PublicStatus=''; Cooldown=[datetime]::MinValue
    }
}

function Show-TerminalUpdate($state, $ui) {
    $prefs = $state.Prefs
    $ui.SetUpdates($prefs.AutoInstall,$prefs.CheckOnline,$prefs.CheckOffline,$state.Repo,
        [string]$state.Candidate.Version,$state.Message,($null -ne $state.Worker),$state.Install,$prefs.PreferMirror,$prefs.AutoArchive)
}

# Only a paired controller with the separate update grant may ask. No peer
# input selects a build, package path, repository, command or download URL.
function Request-TerminalUpdate($state,$link) {
    if (!$state -or !$link.Paired -or !$link.Online -or $link.Personal -or !$link.Allows(6,$true) -or
        $state.Install -or $state.Restart -or $state.Request -or [datetime]::UtcNow -lt $state.Cooldown) {
        throw 'update unavailable'
    }
    $state.Request=@{ Link=$link; Stage='queued'; Until=[datetime]::UtcNow.AddMinutes(5) }
    $state.PublicStatus='等待检查'
    $state.Cooldown=[datetime]::UtcNow.AddSeconds(15)
    '已受理，检查后在空闲时安装。请用 list_devices 核对版本。'
}

function Release-TerminalInstall($state) {
    foreach ($link in $state.Reserved) { $link.CancelUpdate() }
    $state.Reserved=@()
    if ($state.Lease) { $state.Lease.Dispose(); $state.Lease=$null }
}

# Freeze new transactions on every link or unwind all reservations. The network
# threads continue polling. Existing job controllers run from their own cache.
function Lock-TerminalInstall($state) {
    if ($state.Agent.Waiting) { return $false }
    $locked=$false
    try {
        foreach ($device in $state.Devices.Values) {
            if ($device.Id -eq 'local') { continue }
            if (!$device.Link.TryReserveUpdate()) { return $false }
            $state.Reserved+=$device.Link
        }
        if ($state.Folder) {
            $state.Lease=[IO.FileStream]::new((Join-Path $state.Folder 'update.lock'),'OpenOrCreate','ReadWrite','None',1,'DeleteOnClose')
        }
        $locked=$true
        return $true
    } catch [IO.IOException] {
        return $false
    } finally {
        if (!$locked) { Release-TerminalInstall $state }
    }
}

function Start-IdleInstall($state,$ui) {
    if (!$ui.CanInstall() -or !(Lock-TerminalInstall $state)) { return $false }
    if (!$ui.ReserveInstall()) { Release-TerminalInstall $state; return $false }
    Start-TerminalUpdate $state $ui -Install -Reserved
    return $true
}

# Remote requests use the same manual check as F2. Recheck the grant after
# network I/O and while waiting for a running transfer to finish.
function Step-RequestedUpdate($state,$ui) {
    $request=$state.Request
    $link=$request.Link
    if (!$link.Online -or !$link.Paired -or !$link.Allows(6,$true) -or [datetime]::UtcNow -ge $request.Until) {
        $state.Request=$null
        $state.PublicStatus='已取消，请检查连接与授权后重试'
        $state.Message='远程更新已取消'
        Show-TerminalUpdate $state $ui
        return
    }
    if ($request.Stage -eq 'queued') {
        $request.Stage='checking'
        $state.PublicStatus='正在检查'
        Start-TerminalUpdate $state $ui -Manual
        return
    }
    if (!(Start-IdleInstall $state $ui)) {
        if ($state.PublicStatus -ne '等待空闲') {
            $state.PublicStatus='等待空闲'
            $state.Message='等待操作完成后更新，按 F6 可撤销授权'
            Show-TerminalUpdate $state $ui
        }
        return
    }
    $state.Request=$null
}

function Start-TerminalUpdate($state, $ui, [switch]$Manual, [switch]$Install, [switch]$Reserved) {
    if ($state.Worker) { return }
    $prefs = $state.Prefs
    $state.Next = [datetime]::UtcNow.AddMinutes(15)
    if ($Install -and !$Reserved -and !(Lock-TerminalInstall $state)) {
        throw '有设备正在传输、确认请求或安装更新，请稍后重试。'
    }
    $worker=$null
    try {
        $worker = [powershell]::Create()
        $null = $worker.AddCommand((Join-Path $ScriptDir 'update.ps1')).AddParameter('PreferMirror',$prefs.PreferMirror)
        if ($Install) {
            $candidate = $state.Candidate
            if (-not $candidate.Version) { throw '请先检查更新' }
            $null = $worker.AddParameter('TerminalUpdate').AddParameter('ExpectedVersion',$candidate.Version)
            if ($candidate.Offline) { $null = $worker.AddParameter('Offline',$candidate.Offline) }
            else { $null = $worker.AddParameter('Commit',$candidate.Commit) }
            $state.AutoTried = $candidate.Version
            $state.PublicStatus='正在安装'
            $state.Message = '正在更新…'
        } else {
            $null = $worker.AddParameter('CheckOnly')
            if (-not $Manual -and -not $prefs.CheckOnline) { $null = $worker.AddParameter('SkipOnline') }
            if (-not $Manual -and -not $prefs.CheckOffline) { $null = $worker.AddParameter('SkipOffline') }
            $state.Message = '正在检查…'
        }
        $state.Install = [bool]$Install
        $state.Async = $worker.BeginInvoke()
        $state.Worker = $worker
    } catch {
        $state.Install = $false
        if ($worker) { $worker.Dispose() }
        if ($Install) { Release-TerminalInstall $state; $state.PublicStatus='安装失败' }
        if ($state.Request) { $state.Request=$null; $state.PublicStatus='更新失败' }
        Show-TerminalUpdate $state $ui
        throw
    }
    Show-TerminalUpdate $state $ui
}

function Update-TerminalPreference($state, $ui, [int]$index) {
    $key = @('AutoInstall','CheckOnline','CheckOffline','PreferMirror','AutoArchive')[$index]
    $lock = Enter-StateWrite 'tui-settings.lock'
    try {
        $prefs = (New-TerminalUpdater).Prefs
        $prefs[$key] = -not $state.Prefs[$key]
        Write-TerminalJson $state.File $prefs
        $state.Prefs = $prefs
    } finally { $lock.Dispose() }
    if ($key -ne 'AutoArchive') {
        $state.PendingCheck = $true
        $state.AutoTried = ''
        $state.Candidate = $null
        $state.Repo = '未检测'
        $state.Message = ''
    }
    Show-TerminalUpdate $state $ui
}

function Step-TerminalUpdate($state, $ui) {
    if ($state.Worker) {
        if (-not $state.Async.IsCompleted) { return }
        $requested=$state.Request.Stage -eq 'checking'
        try {
            $result = @($state.Worker.EndInvoke($state.Async))
            if ($state.Worker.HadErrors) { throw $state.Worker.Streams.Error[0] }
            if ($state.Install) {
                $installed = [IO.File]::ReadAllText((Join-Path $ScriptDir 'cli.ps1'))
                if ($installed -notmatch ('(?m)^\s*\$script:CliVersion\s*=\s*''v' + [regex]::Escape($state.Candidate.Version) + '''')) {
                    throw '安装后版本核对失败'
                }
                $state.Restart = $true
                return
            }
            if ($requested -or -not $state.PendingCheck) {
                $state.Candidate = $result[-1]
                $state.Repo = $state.Candidate.RepoState
                $state.Message = $state.Candidate.Message
                if ($requested) {
                    if ($state.Candidate.Version) {
                        $state.Request.Stage='ready'
                    } else {
                        $state.Request=$null
                        $state.PublicStatus=if ($state.Repo -eq '连接失败') { '检查失败' } else { '已是最新版' }
                    }
                }
            }
        } catch {
            if ($requested) {
                $state.Request=$null
                $state.PublicStatus='检查失败'
            }
            if ($state.Install) { $state.PublicStatus='安装失败，请查看计算端提示' }
            $state.Message = $_.Exception.GetBaseException().Message
        } finally {
            $state.Worker.Dispose()
            $state.Worker = $null
            if ($state.Install -and !$state.Restart) { Release-TerminalInstall $state }
            $state.Install = $false
        }
        Show-TerminalUpdate $state $ui
    }
    if ($state.Request) {
        Step-RequestedUpdate $state $ui
    } elseif ($state.PendingCheck -or [datetime]::UtcNow -ge $state.Next) {
        $state.PendingCheck = $false
        $state.Next = [datetime]::UtcNow.AddMinutes(15)
        if ($state.Prefs.CheckOffline -or $state.Prefs.CheckOnline) { Start-TerminalUpdate $state $ui }
    } elseif ($state.Prefs.AutoInstall -and $state.Candidate.Version -and $state.AutoTried -ne $state.Candidate.Version) {
        $null=Start-IdleInstall $state $ui
    }
}
