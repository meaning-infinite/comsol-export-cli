#requires -Version 5.1
# A real paired link, local release ZIP and isolated updater. No solver, public
# network, live MCP pipe, user installation, production preferences or UI.
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'driver/CpuPlacement.ps1')
. (Join-Path $repo 'driver/ConsoleUi.ps1')
Import-CliRuntime
$base=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$box=Join-Path $base ('TEMP_hub_update_'+[guid]::NewGuid().ToString('N'))
$ScriptDir=Join-Path $box 'script'
$StateDir=Join-Path $box 'state'
$JobsDir=Join-Path $box 'jobs'
$modelsHome=Join-Path $box 'models'
$previous=$env:LOCALAPPDATA
function Get-Queue {}
function Get-Recipes { param([switch]$NamesOnly) }
function Assert-Update($condition,$message) {
    if (!$condition) { throw $message }
    Write-Output "PASS $message"
}
function Wait-Pair([scriptblock]$until) {
    $timeout=[datetime]::UtcNow.AddSeconds(35)
    do {
        if ($server.Link.Online) {
            Step-WorkspaceServer $server.Link $server.State $session $computeUi $controllers '控制端' $updates
        }
        Step-WorkspaceClient $client.Link $client.State $ui @{} $false
        if (& $until) { return }
        if ([datetime]::UtcNow -gt $timeout) {
            throw "timeout waiting for $until [$($client.Link.Read(-1).Stage), $($server.Link.Read(-1).Stage), $($updates.Message)]"
        }
        Start-Sleep -Milliseconds 50
    } while ($true)
}
$source=(@('TerminalLink.cs','PairedWorkspace.cs','LinkAccess.cs','LinkRoutes.cs','SoftwareLog.cs') | ForEach-Object {
    [IO.File]::ReadAllText((Join-Path $repo "driver/$_"))
}) -join [Environment]::NewLine
$source=$source.Replace('if(!ValidAddress(ip)||port<1024)','if(!IPAddress.IsLoopback(ip)||port<1024)')
$source+=@'
namespace ComsolCli {
    using System;
    using System.Net;
    using System.Threading;
    public sealed partial class TerminalLink {
        public void PairForUpdate(TerminalLink worker) {
            personal=true;
            Start(delegate {Host(IPAddress.Loopback);});
            for(int i=0;i<240 && Read(-1).Stage!="invite";i++)Thread.Sleep(50);
            if(Read(-1).Stage!="invite")throw new Exception("missing invitation");
            string code=invitation;
            worker.Start(delegate {worker.Join(code);});
        }
        public void GrantForUpdate(bool grant) {
            lock(gate){agentMask=grant?UpdateHub:0;SavePermissions();}
        }
    }
}
'@
Add-Type -TypeDefinition $source -ReferencedAssemblies System.dll,System.Core.dll,System.Security.dll,System.Windows.Forms.dll,System.Web.Extensions.dll
try {
    $env:LOCALAPPDATA=$box
    foreach ($path in $StateDir,$ScriptDir,$JobsDir,$modelsHome) { [void][IO.Directory]::CreateDirectory($path) }
    $layout=Import-PowerShellDataFile (Join-Path $repo 'release.psd1')
    foreach ($rel in @($layout.Files)+@($layout.Directories)) {
        Copy-Item -LiteralPath (Join-Path $repo $rel) -Destination $ScriptDir -Recurse
    }
    & (Join-Path $ScriptDir 'pack.ps1')
    $zip=Get-ChildItem -LiteralPath (Join-Path $ScriptDir 'dist') -Filter '*.zip' | Select-Object -First 1
    $current=[regex]::Match($zip.Name,'-v\d+\.\d+\.\d+').Value.TrimStart('-')
    if (!$current) { throw 'offline release missing' }
    $cli=Join-Path $ScriptDir 'cli.ps1'
    $expected=(Get-FileHash -LiteralPath $cli).Hash
    [IO.File]::WriteAllText($cli,'$script:CliVersion = ''v1.0.0''')
    $script:CliVersion='v1.0.0'
    $groups=@([ComsolCli.CpuGroup]@{Id=0;Count=4})
    $session=New-TerminalSession
    $controllers=[Collections.ArrayList]::new()
    $computeUi=[ComsolCli.Terminal]::new($script:CliVersion,$groups)
    $workers=New-DeviceHub $modelsHome $session.Folder
    $server=Get-HubInvitation $workers
    $updates=New-TerminalUpdater
    $updates.Prefs.CheckOnline=$updates.Prefs.CheckOffline=$false
    $updates.Folder=$session.Folder
    $updates.Devices=$workers.Devices
    $script:CliVersion=$current
    $ui=[ComsolCli.Terminal]::new($current,$groups)
    $clientFolder=[IO.Directory]::CreateDirectory((Join-Path $box 'controller')).FullName
    $clients=New-DeviceHub $modelsHome $clientFolder
    $client=Get-HubInvitation $clients
    $client.Link.PairForUpdate($server.Link)
    Wait-Pair { $client.Link.PeerVersion -eq 'v1.0.0' -and $server.Link.PeerVersion -eq $current }
    Sync-HubDisplay $clients $ui
    Sync-HubDisplay $workers $computeUi
    Assert-Update ($client.Info.Version -eq 'v1.0.0' -and $server.Info.Version -eq $current -and
        $clients.Devices.local.Info.Version -eq $current) 'device rows use the running version in each direction'
    # Failure before replacement must not leave a lease, a frozen UI or an offline peer.
    $updates.Candidate=@{Version='9.9.9';Offline=(Join-Path $box 'missing.zip')}
    Start-TerminalUpdate $updates $computeUi -Install
    Wait-Pair { Step-TerminalUpdate $updates $computeUi; !$updates.Worker }
    Assert-Update (!$updates.Restart -and !$updates.Lease -and $computeUi.CanInstall() -and
        $server.Link.TryReserveUpdate() -and $client.Link.Online) 'failed installation releases reservations and keeps the window and link usable'
    $server.Link.CancelUpdate()
    $client.Link.GrantForUpdate($true)
    $server.Link.GrantForUpdate($true)
    Wait-Pair { (Get-AgentDeviceSummary $client).can_update }
    $agent=@{}
    $call=@{tool='update_hub';params=[pscustomobject]@{target='remote';device=$client.Link.Workspace}}
    Invoke-AgentCommand $call $agent $clients.Devices $session $ui $controllers
    Wait-Pair { $client.State.AgentDone }
    Assert-Update ($client.State.AgentDone.Accepted -and $updates.Request -and !$updates.Restart) 'remote receipt confirms a request, not installation'
    $server.Link.GrantForUpdate($false)
    Step-TerminalUpdate $updates $computeUi
    Assert-Update (!$updates.Request -and !$updates.Install -and !$updates.Restart) 'revocation cancels a pending request'
    $server.Link.GrantForUpdate($true)
    $updates.Cooldown=[datetime]::MinValue
    $agent.Waiting=$client.State.AgentDone=$null
    Invoke-AgentCommand $call $agent $clients.Devices $session $ui $controllers
    Wait-Pair { $client.State.AgentDone }
    if (!$client.State.AgentDone.Accepted) { throw $client.State.AgentDone.Result }
    # Simulate a second, occupied connection in the same window. Verify that a
    # failed reservation on that link rolls back the first link's reservation.
    $other=Get-HubInvitation $workers
    if (!$other.Link.TryReserveUpdate()) { throw 'fixture reservation failed' }
    Wait-Pair { Step-TerminalUpdate $updates $computeUi; $updates.PublicStatus -eq '等待空闲' }
    Assert-Update ($server.Link.TryReserveUpdate() -and $client.Link.Online -and !$updates.Install) 'busy peer defers installation without disconnecting or leaving earlier links locked'
    $server.Link.CancelUpdate()
    Wait-Pair { (Get-AgentDeviceSummary $client).update_status -eq '等待空闲' }
    $other.Link.CancelUpdate()
    Wait-Pair { Step-TerminalUpdate $updates $computeUi; $updates.Restart }
    Assert-Update ($client.Link.Online -and (Get-FileHash -LiteralPath $cli).Hash -eq $expected) 'real offline install completes over an active link'
    $serverId=$server.Id
    Close-DeviceHub $workers
    Release-TerminalInstall $updates
    $workers=New-DeviceHub $modelsHome $session.Folder
    $server=$workers.Devices[$serverId]
    $updates=New-TerminalUpdater
    Wait-Pair { $client.Link.PeerVersion -eq $current -and $server.Link.PeerVersion -eq $current -and (Get-AgentDeviceSummary $client).can_update }
    Assert-Update ((Get-AgentDeviceSummary $client).version -eq $current) 'controller sees the new version without clicking reconnect'
    $null=$ui.SwitchDevice($client.Id)
    $job='A'*64
    $client.State.Awaiting[$job]=$true
    $tag=[guid]::NewGuid().ToString('N')
    $view=@{Folder=$clientFolder;Dirs=[Collections.Generic.HashSet[string]]::new();Focus='';Hub=$null}
    Save-TerminalSession $view $ui $tag (Get-HubRestartState $clients $ui)
    Close-DeviceHub $clients
    $ui.Dispose()
    $ui=[ComsolCli.Terminal]::new($current,$groups)
    $ui.BeginDeviceRestore()
    Restore-TerminalSession $view $tag
    $clients=New-DeviceHub $modelsHome $clientFolder $view.Hub
    $client=$clients.Devices[$client.Id]
    Sync-HubDisplay $clients $ui
    Restore-HubSession $clients $ui $view.Hub
    Assert-Update ($ui.ActiveDeviceId -eq $client.Id -and $client.State.Awaiting.ContainsKey($job)) 'controller restart restores the target and pending downloads by pairing identity'
    Wait-Pair { $client.Link.PeerVersion -eq $current -and $server.Link.PeerVersion -eq $current }
    Assert-Update ($client.Link.Online -and $server.Link.Online) 'worker also reconnects without intervention'
    $client.Link.Choose($client.Link.Read(-1).Revision,4)
    Wait-Pair { !$client.Link.Online -and !$server.Link.Online -and $client.Link.Read(-1).Stage -eq 'saved' }
    $paused=Get-HubRestartState $clients $ui
    Close-DeviceHub $clients
    $clients=New-DeviceHub $modelsHome $clientFolder $paused
    $retained=$clients.Devices[$client.Id]
    Assert-Update ($client.Id -in $paused.Paused -and $retained.Link.Read(-1).Stage -eq 'saved' -and
        !$retained.Link.Read(-1).Active) 'explicit disconnect stays paused across an update'
} finally {
    if ($updates.Worker) { $updates.Worker.Stop(); $updates.Worker.Dispose() }
    if ($updates) { Release-TerminalInstall $updates }
    if ($clients) { Close-DeviceHub $clients }
    if ($workers) { Close-DeviceHub $workers }
    if ($ui) { $ui.Dispose() }
    if ($computeUi) { $computeUi.Dispose() }
    $env:LOCALAPPDATA=$previous
    $path=[IO.Path]::GetFullPath($box)
    if ([IO.Path]::GetDirectoryName($path) -eq $base -and [IO.Path]::GetFileName($path) -match '^TEMP_hub_update_[0-9a-f]{32}$' -and [IO.Directory]::Exists($path)) {
        Remove-Item -LiteralPath $path -Force -Recurse
    }
}
