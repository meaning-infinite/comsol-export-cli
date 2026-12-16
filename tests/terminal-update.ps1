#requires -Version 5.1
# No COMSOL, production queue, user preferences or network required.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$root = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$box = Join-Path $root ('TEMP_tui_update_' + [guid]::NewGuid().ToString('N'))
$ScriptDir = Join-Path $box 'script'
$StateDir = Join-Path $box 'state'
$previous = $env:LOCALAPPDATA
$leases = @()
function Assert($condition,[string]$message) { if (-not $condition) { throw $message }; Write-Output "PASS $message" }
function Get-Queue { $script:queue }
function Enter-StateWrite { [IO.MemoryStream]::new() }
function Get-JobName($row) { $row.jobDir }
function Wait-Update {
    $end = [datetime]::UtcNow.AddSeconds(45)
    while ($updates.Worker) {
        if ([datetime]::UtcNow -gt $end) { throw 'update timed out' }
        Start-Sleep -Milliseconds 50
        Step-TerminalUpdate $updates $ui
    }
}
try {
    $env:LOCALAPPDATA = $box
    [void][IO.Directory]::CreateDirectory($StateDir)
    [void][IO.Directory]::CreateDirectory($ScriptDir)
    $layout = Import-PowerShellDataFile (Join-Path $repo 'release.psd1')
    foreach ($rel in @($layout.Files)+@($layout.Directories)) {
        Copy-Item -LiteralPath (Join-Path $repo $rel) -Destination $ScriptDir -Recurse
    }
    $driver = Join-Path $ScriptDir 'driver'
    $source = [IO.File]::ReadAllText((Join-Path $driver 'CpuGroups.cs')) + [Environment]::NewLine +
        [IO.File]::ReadAllText((Join-Path $driver 'ConsoleUi.cs'))
    Add-Type -TypeDefinition $source
    . (Join-Path $driver 'ConsoleUi.ps1')
    $script:CliVersion = 'v1.0.0'
    $ui = [ComsolCli.Terminal]::new($script:CliVersion,@([ComsolCli.CpuGroup]@{Id=0;Count=8}))
    $one = 'a' * 32
    $two = 'b' * 32
    $script:queue = @(
        [pscustomobject]@{tui=$true;driverDir=$driver;jobDir='finished';cpuBatchId=$one;status='done'},
        [pscustomobject]@{tui=$true;driverDir=$driver;jobDir='hidden';cpuBatchId=$one;status='done'},
        [pscustomobject]@{tui=$true;driverDir=$driver;jobDir='worker';cpuBatchId=$one;status='running'},
        [pscustomobject]@{tui=$true;driverDir=$driver;jobDir='queued';cpuBatchId=$two;status='pending'},
        [pscustomobject]@{tui=$false;driverDir=$driver;jobDir='cli';cpuBatchId='c'*32;status='running'}
    )
    $first = New-TerminalSession
    $leases += $first
    Restore-TerminalSession $first ''
    Assert ($first.Dirs.SetEquals([string[]]@('worker','queued'))) 'reopen tracks only unfinished TUI jobs, even within a mixed batch'
    $second = New-TerminalSession
    $leases += $second
    Restore-TerminalSession $second ''
    Assert ($second.Dirs.Count -eq 0) 'an open window keeps exclusive ownership of its batches'
    $first.Dirs.UnionWith([string[]]@('finished','hidden'))
    $ui.SetJobs(@(Get-TerminalHistory))
    $ui.Key('P',0,$false,$false)
    $ui.Key('Delete',0,$false,$false)
    $token = 'e' * 32
    Save-TerminalSession $first $ui $token
    Save-TerminalSession $first $ui
    foreach ($lease in $first.Leases.Values) { $lease.Dispose() }
    $queue[2].status = 'done'
    $script:CliVersion = 'v1.1.0'
    Restore-TerminalSession $second $token
    Assert ($second.Dirs.SetEquals([string[]]@('worker','queued','finished')) -and
        $second.Focus -eq 'finished' -and -not [IO.File]::Exists((Join-Path $second.Folder "$token.json"))) 'restart retains focus, finished jobs and completions during update, excluding removed rows'
    foreach ($lease in $second.Leases.Values) { $lease.Dispose() }
    $external = New-TerminalSession
    $leases += $external
    Restore-TerminalSession $external ''
    Assert ($external.Dirs.SetEquals($second.Dirs)) 'an external version change can restore the previous view'
    $updates = New-TerminalUpdater
    Assert (-not $updates.Prefs.AutoInstall -and $updates.Prefs.CheckOffline -and $updates.Prefs.CheckOnline -and
        -not $updates.Prefs.PreferMirror -and -not $updates.Prefs.AutoArchive) 'automatic installation and archive are off by default'
    $updates.Candidate = @{Version='9.0.0'}
    Update-TerminalPreference $updates $ui 4
    Assert ((New-TerminalUpdater).Prefs.AutoArchive -and -not $updates.PendingCheck -and
        $updates.Candidate.Version -eq '9.0.0') 'archive preference persists without triggering or resetting update checks'
    Update-TerminalPreference $updates $ui 1
    Update-TerminalPreference $updates $ui 2
    Update-TerminalPreference $updates $ui 3
    Step-TerminalUpdate $updates $ui
    $updates = New-TerminalUpdater
    Assert ($updates.Prefs.PreferMirror -and $updates.Prefs.AutoArchive) 'mirror and archive preferences survive a restart'
    Assert (-not $updates.Prefs.CheckOnline -and -not $updates.Prefs.CheckOffline -and -not $updates.Worker) 'preferences persist and both automatic checks can be disabled'
    & (Join-Path $ScriptDir 'pack.ps1')
    $zip = Get-ChildItem -LiteralPath (Join-Path $ScriptDir 'dist') -Filter '*.zip' | Select-Object -First 1
    $version = [regex]::Match($zip.Name,'-v(\d+\.\d+\.\d+)').Groups[1].Value
    [IO.File]::WriteAllText((Join-Path $ScriptDir 'cli.ps1'),'$script:CliVersion = ''v1.0.0''')
    Start-TerminalUpdate $updates $ui -Manual
    Wait-Update
    Assert ($updates.Candidate.Version -eq $version -and $updates.Candidate.Offline -eq $zip.FullName -and
        $updates.Repo -eq '已跳过' -and -not $updates.Restart) 'manual check still works and skips GitHub for a newer offline package'
    Update-TerminalPreference $updates $ui 2
    Update-TerminalPreference $updates $ui 0
    Step-TerminalUpdate $updates $ui
    Wait-Update
    Assert ($updates.Restart -and [IO.File]::Exists($zip.FullName) -and
        [IO.File]::ReadAllText((Join-Path $ScriptDir 'cli.ps1')).Contains("v$version")) 'opt-in install verifies version, retains ZIP and requests restart'
    $updates = New-TerminalUpdater
    Start-TerminalUpdate $updates $ui
    Wait-Update
    Assert (-not $updates.Candidate.Version -and -not $updates.Restart) 'same version cannot trigger a restart loop'
} finally {
    if ($updates.Worker) { $updates.Worker.Stop(); $updates.Worker.Dispose() }
    if ($ui) { $ui.Dispose() }
    foreach ($session in $leases) { foreach ($lease in $session.Leases.Values) { $lease.Dispose() } }
    $env:LOCALAPPDATA = $previous
    $target = [IO.Path]::GetFullPath($box)
    if ([IO.Path]::GetDirectoryName($target) -eq $root -and [IO.Path]::GetFileName($target) -like 'TEMP_tui_update_*') {
        Remove-Item -LiteralPath $target -Recurse -Force
    }
}
