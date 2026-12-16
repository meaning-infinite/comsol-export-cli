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
        AutoTried=''; PendingCheck=$false
    }
}

function Show-TerminalUpdate($state, $ui) {
    $prefs = $state.Prefs
    $ui.SetUpdates($prefs.AutoInstall,$prefs.CheckOnline,$prefs.CheckOffline,$state.Repo,
        [string]$state.Candidate.Version,$state.Message,($null -ne $state.Worker),$state.Install,$prefs.PreferMirror,$prefs.AutoArchive)
}

function Start-TerminalUpdate($state, $ui, [switch]$Manual, [switch]$Install) {
    if ($state.Worker) { return }
    $prefs = $state.Prefs
    $state.Next = [datetime]::UtcNow.AddMinutes(15)
    $worker = [powershell]::Create()
    try {
        $null = $worker.AddCommand((Join-Path $ScriptDir 'update.ps1')).AddParameter('PreferMirror',$prefs.PreferMirror)
        if ($Install) {
            $candidate = $state.Candidate
            if (-not $candidate.Version) { throw '请先检查更新' }
            $null = $worker.AddParameter('TerminalUpdate').AddParameter('ExpectedVersion',$candidate.Version)
            if ($candidate.Offline) { $null = $worker.AddParameter('Offline',$candidate.Offline) }
            else { $null = $worker.AddParameter('Commit',$candidate.Commit) }
            $state.AutoTried = $candidate.Version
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
        $worker.Dispose()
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
            if (-not $state.PendingCheck) {
                $state.Candidate = $result[-1]
                $state.Repo = $state.Candidate.RepoState
                $state.Message = $state.Candidate.Message
            }
        } catch {
            $state.Message = $_.Exception.GetBaseException().Message
        } finally {
            $state.Worker.Dispose()
            $state.Worker = $null
            $state.Install = $false
        }
        Show-TerminalUpdate $state $ui
    }
    if ($state.PendingCheck -or [datetime]::UtcNow -ge $state.Next) {
        $state.PendingCheck = $false
        $state.Next = [datetime]::UtcNow.AddMinutes(15)
        if ($state.Prefs.CheckOffline -or $state.Prefs.CheckOnline) { Start-TerminalUpdate $state $ui }
    } elseif ($state.Prefs.AutoInstall -and $state.Candidate.Version -and $state.AutoTried -ne $state.Candidate.Version -and $ui.ReserveInstall()) {
        Start-TerminalUpdate $state $ui -Install
    }
}
