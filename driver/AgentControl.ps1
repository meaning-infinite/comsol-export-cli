#requires -Version 5.1
# Runs on the TUI controller thread. No agent-provided paths or command lines.
function Get-AgentModels($remoteFrame,$scope) {
    foreach ($m in @(Get-ModelFiles $Models)) {
        if ((!$remoteFrame -or $remoteFrame.AllowUpload) -and !$m.Missing -and $m.Name -match '\.mph$' -and [ComsolCli.TerminalLink]::AllowedFile($Models,$m.FullName)) {
            $stamp=[IO.File]::GetLastWriteTimeUtc($m.FullName).Ticks
            @{id=(Get-WorkspaceJobId ($scope+"|local|"+$m.FullName+"|"+$stamp));name=$m.Name;source='local';item=$m}
        }
    }
    foreach ($m in $remoteFrame.Models) {
        if ($m.Id -cmatch '^模型_\d{8}_\d{6}_[0-9a-f]{8}$') {
            @{id=(Get-WorkspaceJobId ($scope+'|remote|'+$m.Id));name=(ConvertTo-WorkspaceText $m.Name);source='remote';item=$m}
        }
    }
}

function Read-AgentTable($folder,$p) {
    if (!$folder -or ![ComsolCli.TerminalLink]::Inside($JobsDir,$folder)) {throw 'collect first'}
    $stack=[Collections.Generic.Stack[string]]::new()
    $stack.Push($folder)
    $found=@{}
    $seen=0
    while ($stack.Count) {
        $dir=$stack.Pop()
        foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($dir)) {
            if (++$seen -gt 4096) {throw 'count'}
            if (![ComsolCli.TerminalLink]::Inside($folder,$path)) {continue}
            $attr=[IO.File]::GetAttributes($path)
            if ($attr -band ([IO.FileAttributes]::Hidden -bor [IO.FileAttributes]::System)) {continue}
            if ($attr -band [IO.FileAttributes]::Directory) { $stack.Push($path);continue }
            if ($path -notmatch '\.(csv|txt|tsv)$') {continue}
            $item=[IO.FileInfo]::new($path)
            if ($item.Length -gt 64MB) {continue}
            $key=Get-WorkspaceJobId ($path+'|'+$item.LastWriteTimeUtc.Ticks)
            $found[$key]=$path
        }
    }
    if (!$p.file) {
        return @{files=@(foreach($id in $found.Keys){@{id=$id;name=$found[$id].Substring($folder.Length+1)}})}
    }
    $path=$found[$p.file]
    if (!$path -or ![ComsolCli.TerminalLink]::AllowedFile($folder,$path)) {throw 'file'}
    $reader=[IO.StreamReader]::new($path,[Text.Encoding]::UTF8,$true)
    try {
        $offset=[int]$p.offset
        $buf=[char[]]::new(32768)
        while($offset -gt 0) {
            $n=$reader.ReadBlock($buf,0,[Math]::Min($offset,$buf.Length))
            if(!$n){throw 'offset'}
            $offset-=$n
        }
        $n=$reader.ReadBlock($buf,0,$buf.Length)
        $next=$null
        if (!$reader.EndOfStream) {$next=[int]$p.offset+$n}
        @{text=[string]::new($buf,0,$n);next=$next}
    } finally { $reader.Dispose() }
}

# Idle is an equivalent number of logical processors, not a percentage.
# Sum unrounded capacities before calculating whole-machine usage.
function Get-AgentCpuSummary($groups,$sampleAgeMs,[long]$frameAgeMs=0) {
    $legacy=$null -eq $sampleAgeMs
    if (!$legacy -and $sampleAgeMs -isnot [int] -and $sampleAgeMs -isnot [long]) {return @{status='unavailable'}}
    if ($frameAgeMs -ge 4000 -or (!$legacy -and ($sampleAgeMs+$frameAgeMs) -ge 4000)) {
        return @{status='stale'}
    }
    if ((!$legacy -and $sampleAgeMs -lt 0) -or !$groups -or $groups.Count -gt 64) {
        return @{status='unavailable'}
    }
    $count=0
    $idle=0.0
    $seen=@{}
    $details=[Collections.Generic.List[object]]::new()
    foreach ($g in $groups) {
        try {
            $id=[int]$g.Id
            $n=[int]$g.Count
            $free=[double]$g.Idle
        } catch {return @{status='unavailable'}}
        if ($null -eq $g.Id -or $id -lt 0 -or $id -gt 65535 -or $seen.ContainsKey($id) -or
            $n -lt 1 -or $n -gt 64 -or $null -eq $g.Idle -or [double]::IsNaN($free) -or $free -lt 0 -or $free -gt $n) {
            return @{status='unavailable'}
        }
        $seen[$id]=$true
        $count+=$n
        $idle+=$free
        $details.Add(@{id=$id; logical_processors=$n; idle_cores=[math]::Round($free,2)
            usage_percent=[math]::Round(100.0*($n-$free)/$n,1)})
    }
    # Old peers use all zeroes for both missing samples and full load.
    if (!$count -or ($legacy -and $idle -eq 0)) {return @{status='unavailable'}}
    $summary=@{status='ok'; logical_processors=$count; idle_cores=[math]::Round($idle,2)
        usage_percent=[math]::Round(100.0*($count-$idle)/$count,1); groups=$details.ToArray(); age_ms=$null}
    if ($legacy) { $summary.status='legacy' }
    else { $summary.age_ms=$frameAgeMs+$sampleAgeMs }
    $summary
}

function Get-AgentFrameAge($state) {
    if (!$state.ReceivedAt) {return [long]::MaxValue}
    [long][math]::Floor(([Diagnostics.Stopwatch]::GetTimestamp()-$state.ReceivedAt)*1000.0/[Diagnostics.Stopwatch]::Frequency)
}

function Get-AgentRemoteMask($link,$frame) {
    if (!$link.Online -or !$link.Personal -or $frame.Protocol -lt 28 -or $frame.Restricted) {return 0}
    $link.AgentMask -band $frame.AgentMask -band $frame.RemoteMask
}

function Get-AgentUpdateMessage($value) {
    if ($value -is [string] -and $value.Length -le 160 -and $value -notmatch '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { $value }
}

# Updating the hub is independent of model inspection, submission and download.
# Restricted peers can advertise this capability without exposing their workspace.
function Get-AgentHubStatus($link,$frame) {
    $info=@{version=$null; update_supported=$false; can_update=$false; update_status=$null}
    if (!$link.Online -or !$link.Paired -or !$link.Personal) {return $info}
    $version=$link.PeerVersion
    # TerminalLink validates the version when parsing the peer's capability announcement.
    if (!$version) {return $info}
    $info.version=$version
    if (($frame.HubUpdate -isnot [int] -and $frame.HubUpdate -isnot [long]) -or $frame.HubUpdate -ne 1 -or
        ($frame.HubVersion -and $frame.HubVersion -cne $version)) {return $info}
    $info.update_supported=$true
    if ($link.Allows(6,$true) -and ($frame.AgentMask -is [int] -or $frame.AgentMask -is [long]) -and
        ($frame.AgentMask -band 16)) {
        $info.can_update=!$frame.HubInstalling
        $info.update_status=Get-AgentUpdateMessage $frame.UpdateStatus
    }
    $info
}

function Get-AgentDeviceSummary($device) {
    $link=$device.Link
    $state=$device.State
    $frame=$state.Frame
    $info=Get-AgentHubStatus $link $frame
    $info.device=$link.Workspace; $info.name=$device.Name; $info.online=$link.Online; $info.status='offline'
    if (!$info.online) {return $info}
    $info.status='syncing'
    if (!$frame -or !$state.ReceivedAt) {return $info}
    $mask=Get-AgentRemoteMask $link $frame
    if (!($mask -band 1)) { $info.status='restricted'; return $info }
    $age=Get-AgentFrameAge $state
    if ($age -ge 4000) { $info.status='stale'; return $info }
    $info.status='ready'
    $info.can_submit=[bool]($mask -band 2)
    $info.can_upload=$info.can_submit -and [bool]$frame.AllowUpload
    $info.can_download=[bool]($mask -band 4)
    if ($link.Latency -match '^(\d+) ms$') { $info.latency_ms=[int]$Matches[1] }
    $info.running_jobs=$info.queued_jobs=0
    foreach ($job in $frame.Jobs) {
        if ($job.MonitorOnly) {continue}
        if ($job.Status -eq 'running') { $info.running_jobs++ }
        elseif ($job.Status -eq 'pending') { $info.queued_jobs++ }
    }
    $info.cpu=Get-AgentCpuSummary $frame.Groups $frame.CpuAgeMs $age
    $info
}

function Invoke-AgentCommand($call,$agent,$devices,$session,$ui,$controllers) {
    $tool=$call.tool
    $p=$call.params
    $rules=@{get_workspace=1;get_jobs=1;submit_job=2;download_results=4;read_result=8;update_hub=16}
    if ($tool -isnot [string] -or $p -isnot [pscustomobject]) {throw 'request'}
    # Never resolve a target from the foreground panel, position, name or online status.
    $peers=@(foreach ($d in $devices.Values) {
        if ($d.Link.Paired -and $d.Link.Personal -and $d.Link.Workspace -cmatch '\A[a-f0-9]{32}\z') { $d }
    })
    if ($tool -ceq 'list_devices') {
        foreach ($field in $p.PSObject.Properties) {throw 'field'}
        return @{devices=@(foreach ($d in $peers) {
            if ($d.Link.HasAgent) { Get-AgentDeviceSummary $d }
        })}
    }
    if ($tool -cnotin $rules.Keys -or $p.target -isnot [string] -or $p.target -cnotin 'local','remote') {throw 'request'}
    $remote=$p.target -eq 'remote'
    if ($tool -eq 'update_hub' -and (!$remote -or !$p.PSObject.Properties['device'])) {throw 'device'}
    $fields=@('target')
    $scope='local'
    if ($remote) {
        $fields+='device'
        if ($p.PSObject.Properties['device']) {
            if ($p.device -isnot [string] -or $p.device -cnotmatch '\A[a-f0-9]{32}\z') {throw 'device'}
            $peers=@($peers | Where-Object { $_.Link.Workspace -ceq $p.device })
        }
        if ($peers.Count -ne 1) {throw 'device'}
        $device=$peers[0]
        $scope=$device.Link.Workspace
    } else {
        $device=$devices['local']
        if ($device.Link.Paired) {throw 'local'}
    }
    $link=$device.Link
    $state=$device.State
    $perm=$rules[$tool]
    if (!$link.HasAgent -or !($link.AgentMask -band $perm)) {throw 'access'}
    if ($tool -eq 'submit_job') {$fields+='model','mode','recipe','group'}
    if ($tool -in 'download_results','read_result') {$fields+='job'}
    if ($tool -eq 'read_result') {$fields+='file','offset'}
    foreach ($field in $p.PSObject.Properties) {
        if ($field.Name -cnotin $fields) {throw 'field'}
        $v=$field.Value
        if ($field.Name -in 'offset','group') {
            if ($v -isnot [int] -and $v -isnot [long] -or $v -lt 0 -or $v -gt 67108864) {throw 'integer'}
        } elseif ($v -isnot [string] -or $v.Length -gt 240 -or $v -match '\p{Cc}') {throw 'value'}
        if ($field.Name -in 'model','job','file' -and $v -notmatch '^[0-9a-f]{64}$') {throw 'id'}
    }
    if ($tool -eq 'read_result') {return Read-AgentTable $state.AgentFiles[$p.job] $p}
    $frame=$null
    if ($remote) {
        $frame=$state.Frame
        if ($tool -eq 'get_jobs' -and (!$link.Online -or !$state.ReceivedAt) -and $link.Read(-1).Active) {
            return @{error='设备正在重新连接，尚未收到进度。';reconnecting=$true}
        }
        if ($tool -eq 'update_hub') {
            $update=Get-AgentHubStatus $link $frame
            if (!$update.can_update) {throw 'update denied'}
        } elseif (!((Get-AgentRemoteMask $link $frame) -band $perm)) {throw 'remote disabled'}
    }
    if ($tool -in 'get_workspace','submit_job') {
        $modelsList=@(Get-AgentModels $frame $scope)
        $recipes=@(if($remote){$frame.Recipes}else{Get-Recipes -NamesOnly | ForEach-Object {$_.Name}})
        $groups=if($remote){$frame.Groups}else{[ComsolCli.CpuGroups]::Topology()}
        if ($tool -eq 'get_workspace') {
            $list=@(foreach ($m in $modelsList){@{id=$m.id;name=$m.name;source=$m.source}})
            if ($remote) { $cpu=Get-AgentCpuSummary $frame.Groups $frame.CpuAgeMs (Get-AgentFrameAge $state) }
            else {
                $ageMs=-1
                $sample=$ui.ReadLocalSample([ref]$ageMs)
                $cpu=Get-AgentCpuSummary $sample $ageMs
            }
            $version=if ($remote) {(Get-AgentHubStatus $link $frame).version} else {$script:CliVersion}
            return @{device=$scope;version=$version;models=$list;recipes=$recipes;groups=@($groups|ForEach-Object {$_.Id});cpu=$cpu}
        }
    }
    $local=New-WorkspaceState
    $local.LocalOutput=$JobsDir
    $local.Session=$session
    if ($tool -in 'get_jobs','download_results') {
        $rows=@(if ($remote){$frame.Jobs | Where-Object {!$_.MonitorOnly}}else{Get-WorkspaceRows $local})
        if ($tool -eq 'get_jobs') {
            if (!$remote) { $agent.WatchLocal=$true }
            return @{device=$scope;jobs=@(foreach($j in $rows){
                $item=@{id=$j.Dir;name=$j.Name;status=$j.Status;stage=$j.Stage;percent=$j.Pct
                        elapsed_seconds=$null;stage_remaining_seconds=$null;eta_rough=$false;cpu_group=$null}
                if ($null -ne $j.Elapsed -and $j.Elapsed -ge 0) {$item.elapsed_seconds=[math]::Floor($j.Elapsed)}
                if ($null -ne $j.Group -and $j.Group -ge 0) {$item.cpu_group=$j.Group}
                if ($j.Status -eq 'running' -and $null -ne $j.Eta -and $j.Eta -ge 0) {
                    $item.stage_remaining_seconds=[math]::Ceiling($j.Eta)
                    $item.eta_rough=[bool]$j.RoughEta
                }
                $item
            })}
        }
        if (!$p.job -or !@($rows|Where-Object {$_.Dir -eq $p.job -and $_.Status -eq 'done'}).Count) {throw 'job'}
        if (!$remote) {
            $job=$local.Map[$p.job]
            $path=if ($job.resultDir) {$job.resultDir}else{$job.jobDir}
            if (![ComsolCli.TerminalLink]::Inside($JobsDir,$path)) {throw 'outside'}
            $state.AgentFiles[$p.job]=$path
            return @{job=$p.job;collected=$true}
        }
    }
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Agent=$true
    if ($tool -eq 'update_hub') {
        $q.Action=6
    } elseif ($tool -eq 'download_results') {
        $q.Action=3;$q.Job=$p.job;$q.LocalFolder=Get-WorkspaceDownloadRoot $link $true
    } elseif ($tool -eq 'submit_job') {
        $matchesById=@($modelsList|Where-Object {$_.id -eq $p.model})
        if ($matchesById.Count -ne 1 -or $p.mode -cnotin 'solve_export','solve','export') {throw 'model'}
        $model=$matchesById[0]
        $q.Mode=@{solve_export=0;solve=1;export=2}[$p.mode]
        $q.Group=if ($null -eq $p.group) {-1}else{if ($p.group -gt 65535 -or $p.group -notin $groups.Id) {throw 'group'};[int]$p.group}
        if ($q.Mode -eq 1) {
            if ($p.recipe) {throw 'recipe'}
            $q.Recipes=[string[]]@()
        } else {
            if (!$p.recipe -or $p.recipe -cnotin $recipes) {throw 'recipe'}
            $q.Recipes=[string[]]@($p.recipe)
        }
        $q.Action=1
        if (!$remote) {
            Invoke-WorkspaceRequest $q $local $ui $controllers $model.item
            return @{job=$q.Job;submitted=$true}
        }
        if ($model.source -eq 'local') {$q.Action=2;$q.LocalFile=$model.item.FullName}
        else {$q.Model=$model.item.Id}
    } else {throw 'tool'}
    if (!$link.Queue($q)) {throw 'busy'}
    $agent.Waiting=@{Request=$q;Link=$link;State=$state;Id=$device.Id;Workspace=$scope;Permission=$perm}
    if ($q.Action -eq 6) { $agent.Waiting.Version=$update.version }
}

function Send-LocalJobSignal($agent,$link) {
    if (!$agent.WatchLocal -or !$QueueFile -or !($link.AgentMask -band 1) -or
        [datetime]::UtcNow -lt $agent.NextQueueCheck) {return}
    $agent.NextQueueCheck=[datetime]::UtcNow.AddSeconds(2)
    $stamp=[IO.File]::GetLastWriteTimeUtc($QueueFile)
    if ($stamp -eq $agent.QueueStamp) {return}
    $ended=@{}
    $prefix=$JobsDir.TrimEnd('\')+'\'
    foreach ($job in Get-Queue) {
        if (!$job.jobDir -or $job.status -notin 'done','failed','killed' -or
            ![IO.Path]::GetFullPath($job.jobDir).StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)){continue}
        $ended[$job.jobDir]=$true
        if (!$agent.LocalEnded -or !$agent.LocalEnded.ContainsKey($job.jobDir)){
            [ComsolCli.AgentPipe]::Notify($PSScriptRoot,(Get-WorkspaceJobId $job.jobDir))
        }
    }
    $agent.LocalEnded=$ended
    $agent.QueueStamp=$stamp
}

function Send-AgentJobSignal($agent,$link,$frame) {
    if (!$link.HasAgent -or !((Get-AgentRemoteMask $link $frame) -band 1) -or $agent.LastTick -eq $frame.Tick) {return}
    $agent.LastTick=$frame.Tick
    $ended=@{}
    foreach($job in $frame.Jobs){
        if ($job.MonitorOnly -or $job.Dir -notmatch '^[a-f0-9]{64}$' -or $job.Status -notin 'done','failed','killed'){continue}
        $ended[$job.Dir]=$true
        if (!$agent.Ended -or !$agent.Ended.ContainsKey($job.Dir)){
            [ComsolCli.AgentPipe]::Notify($PSScriptRoot,$job.Dir)
        }
    }
    $agent.Ended=$ended
}

function Step-Agent($agent,$devices,$session,$ui,$controllers) {
    $enabled=$false
    foreach ($d in $devices.Values) {
        $link=$d.Link
        $state=$d.State
        $local=$d.Id -eq 'local'
        $allowed=$link.HasAgent -and (($local -and !$link.Paired) -or
            (!$local -and $link.Paired -and $link.Personal -and $link.Workspace -cmatch '\A[a-f0-9]{32}\z'))
        if (!$allowed -or $state.AgentLink -ne $link) {
            if ($state.AgentLink) {
                $state.AgentFiles=@{}; $state.AgentDone=$null; $state.AgentLink=$null
                $state.Ended=@{}; $state.LastTick=$null
                if ($local) { $agent.WatchLocal=$false; $agent.LocalEnded=@{}; $agent.QueueStamp=$null }
            }
            if (!$allowed) {continue}
            $state.AgentLink=$link
        }
        $enabled=$true
        if (!$agent.Pipe) {
            if (!('ComsolCli.AgentPipe' -as [type])) {Add-Type -Path (Join-Path $PSScriptRoot 'AgentPipe.cs')}
            $agent.Pipe=[ComsolCli.AgentPipe]::new($PSScriptRoot)
        }
        if ($local) { Send-LocalJobSignal $agent $link }
        else { Send-AgentJobSignal $state $link $state.Frame }
    }
    if (!$enabled) {
        if ($agent.Pipe) {$agent.Pipe.Dispose();$agent.Pipe=$null}
        $agent.Waiting=$null
        return
    }
    $pending=$agent.Waiting
    if ($pending -and $agent.Ticket -ne $agent.Pipe.Ticket) {
        # A timed-out caller cannot consume the next ticket or its receipt.
        $pending=$agent.Waiting=$null
    }
    if ($pending) {
        $owner=$devices[$pending.Id]
        $q=$pending.Request
        if ($owner.Link -ne $pending.Link -or $owner.State -ne $pending.State -or
            $owner.Link.Workspace -cne $pending.Workspace -or !$owner.Link.HasAgent -or
            !($owner.Link.AgentMask -band $pending.Permission)) {
            $result=@{error='连接或权限已变更。请在原设备核对进度，勿重复提交。'}
        } elseif (![object]::ReferenceEquals($owner.State.AgentDone,$q)) { return }
        else {
            $owner.State.AgentDone=$null
            if ($q.Action -eq 6) {
                $message=Get-AgentUpdateMessage $q.Result
                if (!$q.Accepted) {
                    if (!$message) {$message='更新请求未获确认，请用 list_devices 核对设备状态。'}
                    $result=@{error=$message}
                } else {
                    # This acknowledgement never proves that installation or restart succeeded.
                    $result=@{device=$pending.Workspace;accepted=$true;version=$pending.Version;update_status=$message}
                }
            }
            elseif (!$q.Accepted) {$result=@{error=$q.Result}}
            elseif ($q.Action -eq 3) {
                $owner.State.AgentFiles[$q.Job]=$q.LocalFolder
                $result=@{job=$q.Job;collected=$true}
            } else {$result=@{job=$q.Job;submitted=$true}}
        }
        $agent.Waiting=$null
    } else {
        $inputJson=$agent.Pipe.Take()
        if (!$inputJson) {return}
        $agent.Ticket=$agent.Pipe.Ticket
        try {
            $requestJson=ConvertFrom-Json -InputObject $inputJson
            $result=Invoke-AgentCommand $requestJson $agent $devices $session $ui $controllers
            if ($agent.Waiting) {return}
        } catch {
            $message=if ($_.Exception.Message -eq 'device') {'请用 list_devices 查询并传入唯一的远程 device。'}
                     elseif ($requestJson.tool -eq 'update_hub') {'未确认更新请求。请用 list_devices 核对版本、在线状态和两端 F6 更新权限。'}
                     else {'操作未完成。请核对两端的 Agent 权限、连接状态及所选模型或作业，重试前先查进度。'}
            $result=@{error=$message}
        }
    }
    $agent.Pipe.Reply($agent.Ticket,(ConvertTo-Json -InputObject $result -Compress -Depth 7))
}
