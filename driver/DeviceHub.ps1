#requires -Version 5.1
# Each device owns its transport, permissions and workspace. Only generated IDs
# select profiles. A display name is neither a path nor a routing key.
function ConvertTo-DeviceName([string]$value) {
    if ($value -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { throw '名称不能包含控制字符或换行' }
    $name=$value.Trim().Normalize()
    if (!$name -or $name.Length -gt 24) { throw '设备名需为 1 到 24 个字符' }
    $name
}

function Add-HubDevice($hub,[string]$id,[string]$file,[bool]$resume) {
    $link=New-WorkspaceLink $hub.Models $file $resume
    $labelFile=if ($id -eq 'local') { Join-Path $hub.Folder 'local.name.json' } else { $file+'.name.json' }
    $label=''
    if ([IO.File]::Exists($labelFile)) {
        try {
            $saved=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($labelFile))
            $label=ConvertTo-DeviceName $saved.Name
        } catch { Write-Verbose '已忽略无效的设备别名' }
    }
    $entry=@{ Id=$id; File=$file; NameFile=$labelFile; Name=''; Alias=$label; Link=$link; State=(New-WorkspaceState)
              Screen=$null; Revision=-1; Info=$null }
    $hub.Devices[$id]=$entry
    $entry
}

function New-DeviceHub([string]$modelsPath,[string]$folder) {
    $hub=@{ Devices=[ordered]@{}; Models=$modelsPath; Folder=$folder; Dirty=$true; ScreenKey=''; JobsChanged=$true }
    $legacy=Join-Path $folder 'device.pair'
    # Preserve local-only pre-3.0 grants, never borrow a paired peer's policy.
    $local=Join-Path $folder 'local.pair'
    if (![IO.File]::Exists($legacy) -and [IO.File]::Exists($legacy+'.access') -and ![IO.File]::Exists($local+'.access')) {
        $local=$legacy
    }
    try {
        $null=Add-HubDevice $hub 'local' $local $false
        if ([IO.File]::Exists($legacy)) { $null=Add-HubDevice $hub 'legacy' $legacy $true }
        foreach ($file in [IO.Directory]::GetFiles($folder,'device-*.pair') | Sort-Object) {
            if ([IO.Path]::GetFileName($file) -cmatch '^device-([0-9a-f]{32})\.pair$') {
                $null=Add-HubDevice $hub $Matches[1] $file $true
            }
        }
        $hub
    } catch { Close-DeviceHub $hub; throw }
}

function Close-DeviceHub($hub) {
    foreach ($device in $hub.Devices.Values) { $device.Link.Dispose() }
    foreach ($device in $hub.Devices.Values) {
        $device.Link.WaitForClose()
        Close-WorkspaceState $device.State
    }
}

function Get-HubInvitation($hub) {
    foreach ($item in $hub.Devices.Values) {
        if ($item.Id -ne 'local' -and !$item.Link.Paired) { return $item }
    }
    $id=[guid]::NewGuid().ToString('N')
    $device=Add-HubDevice $hub $id (Join-Path $hub.Folder ("device-$id.pair")) $false
    $device.Link.BeginPairing()
    $device
}

function Rename-HubDevice($hub,$device,[string]$value) {
    $name=ConvertTo-DeviceName $value
    foreach ($item in $hub.Devices.Values) {
        if ($item.Id -ne $device.Id -and $item.Name -eq $name) { throw '已有同名设备，请换个名称' }
    }
    Write-TerminalJson $device.NameFile @{Name=$name}
    $device.Alias=$name
    $hub.JobsChanged=$true
}

function Get-HubDisplayName($device) {
    if ($device.Alias) { return $device.Alias }
    if ($device.Id -eq 'local') { return '本机' }
    if (!$device.Link.Paired) { return '新设备' }
    $role=if ($device.Link.Personal) { '计算端' } else { '控制端' }
    $key=if ($device.Link.Workspace) { $device.Link.Workspace } else { $device.Id }
    $role+' '+$key.Substring(0,6).ToUpperInvariant()
}

# Recount only on publication, never scan jobs on an idle display tick.
function Get-HubActivity($entry) {
    $state=$entry.State
    if ($entry.Link.Personal) {
        if (!$state.Frame) { return '正在同步' }
        if ($state.Frame.Restricted) { return '访问受限' }
        $source=$state.Frame
        $jobs=$source.Jobs
    } else {
        $source=$state.Map
        $jobs=$source.Values
    }
    if (![object]::ReferenceEquals($entry.ActivitySource,$source)) {
        $entry.ActivitySource=$source
        $running=$queued=0
        foreach ($job in $jobs) {
            if ($job.MonitorOnly) { continue }
            if ($job.Status -eq 'running') { $running++ }
            elseif ($job.Status -eq 'pending') { $queued++ }
        }
        $parts=@(if ($running) {"运行中 $running"}; if ($queued) {"排队 $queued"})
        $entry.Activity=$parts -join '  ·  '
    }
    [string]$entry.Activity
}

# Screen revisions are per link and may repeat across devices and reconnects.
function Sync-HubDisplay($hub,$ui) {
    $managed=[string]$ui.ManagedDeviceId
    $active=$hub.Devices[$ui.ActiveDeviceId]
    $shown=$hub.Devices[$managed]
    $anyActive=$false
    $transfer=$null
    foreach ($entry in $hub.Devices.Values) {
        $link=$entry.Link
        $screen=$link.Read($entry.Revision)
        if ($screen) {
            $entry.Screen=$screen
            $entry.Revision=$screen.Revision
        }
        $current=$entry.Screen
        if ($current.Active) { $anyActive=$true }
        if ($current.Percent -ge 0 -and (!$transfer -or $entry.Id -eq $active.Id)) { $transfer=$entry }
        $info=$entry.Info
        $name=Get-HubDisplayName $entry
        $online=$entry.Id -eq 'local' -or $link.Online
        $pending=$current.Stage -in 'receive','review'
        $detail=switch ($current.Stage) {
            'busy' { if ($current.Percent -ge 0) {"传输 $($current.Percent)%"} else {'处理中'} }
            'waiting' {'连接中'}
            'vpnListen' {'等待连接'}
            'invite' {'等待配对'}
            'grant' {'等待授权'}
            'error' {'配对失败'}
            default { if ($online -and $link.Paired) { Get-HubActivity $entry } else { '' } }
        }
        if (!$info -or $info.Name -cne $name -or $info.Online -ne $online -or $info.Controller -ne $link.Personal -or
            $info.Paired -ne $link.Paired -or $info.Pending -ne $pending -or $info.Detail -ne $detail -or
            $info.Latency -ne [string]$link.Latency) {
            $entry.Name=$entry.State.Name=$name
            $entry.Info=[ComsolCli.DeviceInfo]@{Id=$entry.Id; Name=$name; Online=$online; Controller=$link.Personal;
                Paired=$link.Paired; Pending=$pending; Latency=[string]$link.Latency; Detail=$detail}
            $hub.Dirty=$true
        }
    }
    if ($hub.Dirty) {
        $ui.SetDevices([ComsolCli.DeviceInfo[]]@($hub.Devices.Values | ForEach-Object { $_.Info }))
        $hub.Dirty=$false
    }
    if (!$shown) { $shown=if ($transfer) { $transfer } else { $active } }
    $screen=$shown.Screen
    $key="$managed|$($shown.Id)|$($shown.Revision)|$anyActive|$($shown.Name)"
    if ($key -cne $hub.ScreenKey) {
        $note=if (!$managed -and $screen.Percent -ge 0) { $shown.Name+' · '+$screen.Note } else { $screen.Note }
        $ui.SetLink($screen.Revision,$screen.Status,$note,$screen.Choices,$screen.Items,$screen.Percent,$anyActive,$screen.Stage,$screen.Focus)
        $hub.ScreenKey=$key
    }
    $frame=$active.State.Frame
    $ui.SetFileTransfer($ui.Remote -and $active.Link.Online -and $frame -and $frame.FileTransfer -ge 2 -and !$frame.Restricted)
}

function Reset-HubConnection($hub,$device,$ui) {
    $link=$device.Link
    $link.WaitForClose()
    if ([IO.File]::Exists($device.File)) {
        # Changing routes keeps queued downloads and job leases.
        $device.Link=New-WorkspaceLink $hub.Models $device.File $link.ReopenRoute
        $device.Revision=-1
        $device.State.Frame=$null
        $device.ActivitySource=$null
        $hub.ScreenKey=''
        return
    }
    if ($device.Id -eq $ui.ActiveDeviceId) { $null=$ui.SwitchDevice('local') }
    $ui.ForgetDevice($device.Id)
    $ui.SetManagedDevice('')
    Close-WorkspaceState $device.State
    $hub.Devices.Remove($device.Id)
    $hub.JobsChanged=$hub.Dirty=$true
    if ([IO.File]::Exists($device.NameFile)) { [IO.File]::Delete($device.NameFile) }
}

function Invoke-HubCommand($hub,$cmd,$ui,$catalog) {
    $device=if ($cmd.Kind -eq 'Add') { Get-HubInvitation $hub } else { $hub.Devices[$cmd.DeviceId] }
    if (!$device) { throw '设备已移除，请重新选择' }
    $link=$device.Link
    switch ($cmd.Kind) {
        'Switch' {
            if ($device.Id -ne 'local' -and (!$link.Online -or !$link.Personal -or !$link.Paired)) { throw '该设备当前无法接收作业' }
            if (!$ui.SwitchDevice([string]$device.Id)) { throw '未切换设备，请检查连接' }
            Sync-HubDisplay $hub $ui
            if ($ui.Remote) { Show-Workspace $device.State $catalog $ui }
            return
        }
        'Rename' { Rename-HubDevice $hub $device $cmd.Name }
        'Add' {
            Sync-HubDisplay $hub $ui
            $ui.SetManagedDevice($device.Id)
            $hub.ScreenKey=''
        }
        'Manage' {
            if ($device.Id -eq 'local') {
                if ($cmd.Mode -ne 5) { throw '请选择需要管理的对端' }
                $link.Permissions()
            } elseif ($cmd.Mode -in 4,5 -or ($link.Paired -and $device.Screen.Stage -in 'routes','policy','routeAddress','browse')) {
                $link.Navigate(-1,0,$cmd.Mode)
            }
            $ui.SetManagedDevice($device.Id)
            $hub.ScreenKey=''
        }
        'Link' {
            if ($device.Id -ne $ui.ManagedDeviceId) { throw '当前管理设备已变更' }
            $nav=if ($cmd.Groups.Length -gt 1) { $cmd.Groups[1] } else { 0 }
            if ($device.Id -eq 'local' -and $device.Screen.Stage -ne 'policy') { throw '请按 F3 添加设备' }
            $link.Navigate($cmd.Mode,$cmd.Groups[0],$nav)
            if ($device.Id -eq 'local' -and $link.Read(-1).Stage -ne 'policy') { $ui.SetManagedDevice('') }
            elseif ($link.Stopped) { Reset-HubConnection $hub $device $ui }
        }
    }
    Sync-HubDisplay $hub $ui
    $ui.Notify('')
}

function Step-DeviceHub($hub,$session,$ui,$catalog,$controllers,$agent) {
    foreach ($device in $hub.Devices.Values) {
        if ($device.Id -eq 'local') { continue }
        $link=$device.Link
        $state=$device.State
        try {
            $link.ClearCopy()
            if ($link.Personal) {
                Step-WorkspaceClient $link $state $ui $catalog ($device.Id -eq $ui.ActiveDeviceId)
            } elseif ($link.Online) {
                $oldCount=$state.Map.Count
                Step-WorkspaceServer $link $state $session $ui $controllers $device.Name
                if ($state.Map.Count -ne $oldCount) { $hub.JobsChanged=$true }
            }
        } catch {
            if ($logging) { [ComsolCli.SoftwareLog]::Failure('workspace.refresh_failed',$_.Exception) }
            $ui.ReportTransfer($device.Name+' · 工作区刷新失败，请检查连接和目录')
        }
    }
    try { Step-Agent $agent $hub.Devices $session $ui $controllers }
    catch {
        if ($logging) { [ComsolCli.SoftwareLog]::Failure('agent.channel_failed',$_.Exception) }
        $ui.ReportTransfer('Agent 通道不可用，请检查是否已有本目录的窗口在运行')
    }
    Sync-HubDisplay $hub $ui
}

# A compute host can watch multiple controllers. Never add their jobs to the
# local session itself, which is also the source of optional window mirroring.
function Get-HubTrackedJobs($hub,$session) {
    $dirs=[Collections.Generic.HashSet[string]]::new($session.Dirs,[StringComparer]::OrdinalIgnoreCase)
    $owners=@{}
    foreach ($device in $hub.Devices.Values) {
        $state=$device.State
        if (!$state.Key -or $device.Link.Personal -or $state.Key -ne $device.Link.Workspace) { continue }
        foreach ($job in $state.Map.Values) { $owners[$job.jobDir]=$device.Name }
        foreach ($dir in $state.Session.Dirs) { $owners[$dir]=$device.Name }
    }
    $dirs.UnionWith([string[]]@($owners.Keys))
    @{ Dirs=$dirs; Owners=$owners }
}
