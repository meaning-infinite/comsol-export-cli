#requires -Version 5.1
# Only the TUI controller touches the local queue. Network requests contain IDs, never command lines.
function Initialize-WorkspaceTypes {
    if (!('ComsolCli.TerminalLink' -as [type])) {
        $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'TerminalLink.cs')) + [Environment]::NewLine +
               [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'PairedWorkspace.cs')) + [Environment]::NewLine +
               [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'LinkAccess.cs')) + [Environment]::NewLine +
               [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'LinkRoutes.cs')) + [Environment]::NewLine +
               [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'SoftwareLog.cs'))
        Add-Type -TypeDefinition $src -ReferencedAssemblies System.dll,System.Core.dll,System.Security.dll,System.Windows.Forms.dll,System.Web.Extensions.dll -ErrorAction Stop
    }
}
function New-WorkspaceLink([string]$folder,[string]$file,[bool]$resume) {
    Initialize-WorkspaceTypes
    $connection=[ComsolCli.TerminalLink]::new($folder,$file,$resume)
    $connection.LocalVersion=[string]$script:CliVersion
    $connection.McpEntry=Join-Path $PSScriptRoot 'AgentMcp.ps1'
    if ($JobsDir) { $connection.ConfigurePaths($JobsDir) }
    $connection
}

function New-WorkspaceState {
    @{ Key=''; Root=''; Session=$null; Next=[datetime]::MinValue; Map=@{}; Frame=$null; ReceivedAt=0L; Revision='';
       Models=@(); Recipes=@(); Rows=@(); Stay=$false; Awaiting=@{}; Results=@{}; Receiving=$false; AgentFiles=@{} }
}

function Close-WorkspaceState($state) {
    if ($state.Session) { foreach ($lease in $state.Session.Leases.Values) { $lease.Dispose() } }
}

function Get-WorkspaceFolders([string]$base) {
    if (![IO.Directory]::Exists($base)) { return }
    if (![ComsolCli.TerminalLink]::Inside([IO.Path]::GetDirectoryName($base),$base)) {throw 'unsafe model root'}
    foreach ($dir in [IO.Directory]::EnumerateDirectories($base,'模型_*')) {
        if ([IO.Path]::GetFileName($dir) -notmatch '^模型_\d{8}_\d{6}_[0-9a-f]{8}$' -or
            ([IO.File]::GetAttributes($dir) -band [IO.FileAttributes]::ReparsePoint)) { continue }
        $members=[IO.Directory]::GetFiles($dir,'*.mph')
        if ($members.Length -ne 1 -or ([IO.File]::GetAttributes($members[0]) -band [IO.FileAttributes]::ReparsePoint)) { continue }
        [pscustomobject]@{Id=[IO.Path]::GetFileName($dir); Name=[IO.Path]::GetFileName($members[0]); Dir=$dir}
    }
}

function Get-WorkspaceJobId([string]$path) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($path))).Replace('-','') }
    finally { $sha.Dispose() }
}
function Get-WorkspaceRows($state,$limits=$null,$ui=$null) {
    $prefix=if($state.LocalOutput){$state.LocalOutput}else{Join-Path $state.Root 'output\'}
    $prefix=$prefix.TrimEnd('\')+'\'
    $watch=$state.Monitor
    $mirror=$limits -and $limits.ShareWindow -and $watch -and $watch.Dirs
    if ($mirror) { $localPrefix=[IO.Path]::GetFullPath($JobsDir).TrimEnd('\')+'\' }
    $paired=@{}
    $jobs=@(foreach ($candidate in Get-Queue) {
        if (!$candidate.jobDir) {continue}
        $path=[IO.Path]::GetFullPath($candidate.jobDir)
        if ($path.StartsWith($prefix,[StringComparison]::OrdinalIgnoreCase)) {
            $result=if ($candidate.resultDir) {$candidate.resultDir}else{$path}
            if ($limits -and !$limits.VisibleJob($candidate.model,$result)) {continue}
            $paired[$path]=$true
        } elseif (!$mirror -or !$watch.Dirs.Contains($path) -or
                  !$path.StartsWith($localPrefix,[StringComparison]::OrdinalIgnoreCase)) {continue}
        if ($ui -and $ui.IsDismissed($path)) {continue}
        $candidate
    })
    $map=@{}
    $rows=@(foreach ($job in @(Get-NewestTerminalJobs $jobs | Select-Object -First 200)) {
        $row=ConvertTo-TerminalRow $job
        $id=Get-WorkspaceJobId $job.jobDir
        $readOnly=!$paired.ContainsKey([IO.Path]::GetFullPath($job.jobDir))
        if (!$readOnly) {$map[$id]=$job}
        # Mirror progress only. Never publish log text, full paths or download handles for window jobs.
        $safeStage=if ($row.Status -eq 'pending') {'排队'}else{$row.Stage}
        [ordered]@{Dir=$id; Name=[IO.Path]::GetFileName($row.Name); Status=$row.Status; Stage=$safeStage;
            When=$row.When; Group=$row.Group; Pct=$row.Pct; Elapsed=$row.Elapsed; Eta=$row.Eta;
            RoughEta=$row.RoughEta; Export=$row.Export; MonitorOnly=$readOnly}
    })
    $state.Map=$map
    $rows
}

function Publish-Workspace($link,$state,$ui) {
    $models=@(Get-WorkspaceFolders (Join-Path $state.Root 'models') | Where-Object { $link.ModelAllowed($_.Id) } | Sort-Object Id -Descending | Select-Object -First 512 -Property Id,Name)
    $recipes=@(Get-Recipes -NamesOnly | ForEach-Object { [string]$_.Name })
    $rows=@(Get-WorkspaceRows $state $link $ui)
    # Topology-only groups have Idle=0 too. Distinguish missing samples from a fully busy host.
    $ageMs=-1
    $cpu=$ui.ReadLocalSample([ref]$ageMs)
    if (!$cpu) { $cpu=[ComsolCli.CpuGroups]::Topology() }
    $groups=@(foreach ($g in $cpu) { @{Id=[int]$g.Id; Count=$g.Count; Idle=$g.Idle} })
    $view=@{Protocol=28; FileTransfer=2; CpuAgeMs=$ageMs; AllowUpload=$link.Allows(2,$false); AgentMask=$link.AgentMask; RemoteMask=$link.RemoteMask; Groups=$groups; Models=$models; Recipes=$recipes; Jobs=$rows; Tick=[datetime]::UtcNow.Ticks}
    $view.HubVersion=$link.LocalVersion
    $view.HubUpdate=1
    $view.HubInstalling=[bool]$state.HubInstalling
    if ($link.Allows(6,$true)) { $view.UpdateStatus=$link.UpdateStatus }
    $link.Publish((ConvertTo-Json -InputObject $view -Compress -Depth 5))
}

function Show-WorkspaceOpenFile([string]$Title) {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    $dialog=[System.Windows.Forms.OpenFileDialog]::new()
    try {
        $dialog.Title=$Title
        $dialog.Filter='所有文件|*.*'
        $dialog.CheckFileExists=$true
        $dialog.Multiselect=$false
        $dialog.RestoreDirectory=$true
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.FileName }
        return $null
    } finally { $dialog.Dispose() }
}
function Show-WorkspaceFolder([string]$Title) {
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    $dialog=[System.Windows.Forms.FolderBrowserDialog]::new()
    try {
        $dialog.Description=$Title
        $dialog.ShowNewFolderButton=$true
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.SelectedPath }
        return $null
    } finally { $dialog.Dispose() }
}

function Invoke-WorkspaceRequest($q,$state,$ui,$controllers,$localModel=$null) {
    # These local variables are dynamically scoped to the existing submission pipeline.
    if (!$localModel) {
        $Root=$state.Root
        $Models=Join-Path $Root 'models'
        $JobsDir=Join-Path $Root 'output'
    }
    if ($q.Action -eq 4) {
        $inbox=Join-Path $state.Root 'inbox'
        [void][IO.Directory]::CreateDirectory($inbox)
        if (![ComsolCli.TerminalLink]::Inside($state.Root,$inbox)) { throw 'directory' }
        if ([string]::IsNullOrEmpty($q.SavedFile)) { throw 'missing saved file' }
        $saved=[IO.Path]::GetFullPath($q.SavedFile)
        if (![IO.File]::Exists($saved) -or ![ComsolCli.TerminalLink]::Inside($inbox,$saved)) { throw 'file outside workspace inbox' }
        $q.Result='已保存到计算端：'+$saved
        return
    }
    if ($q.Action -eq 5) {
        $path=Show-WorkspaceOpenFile ('选择要发送给控制端的文件 · '+$state.Name)
        if (!$path) { $q.Result='计算端已取消选择文件'; throw 'cancelled' }
        $item=Get-Item -LiteralPath $path
        if ($item.PSIsContainer) { $q.Result='请选择文件，而不是目录'; throw 'not a file' }
        $q.FileName=$item.Name
        $q.LocalFile=$item.FullName
        return
    }
    if ($q.Action -eq 3) {
        if (!$state.Map.ContainsKey($q.Job)) { throw 'unknown job' }
        $job=$state.Map[$q.Job]
        if ($job.status -ne 'done') { throw 'not complete' }
        $path=if ($job.resultDir) { $job.resultDir } else { $job.jobDir }
        $full=[IO.Path]::GetFullPath($path)
        if (![ComsolCli.TerminalLink]::Inside($JobsDir,$full) -or ![IO.Directory]::Exists($full)) { throw 'result outside workspace' }
        $q.LocalFolder=$full
        return
    }
    if ($q.Action -notin 1,2 -or $q.Mode -notin 0,1,2) {throw 'request'}
    if ($localModel) {
        if (!$q.Agent -or ![ComsolCli.TerminalLink]::AllowedFile($Models,$localModel.FullName)) {throw 'model'}
        $source=@($localModel)
    } else {
    $entry=@(Get-WorkspaceFolders $Models | Where-Object { $_.Id -ceq $q.Model })
    if ($entry.Count -ne 1) {throw 'model'}
    $source=@(Get-ModelFiles $entry[0].Dir | Where-Object { $_.FullName -eq [IO.Path]::Combine($entry[0].Dir,$entry[0].Name) })
    if ($source.Count -ne 1) {throw 'model changed'}
    }
    $known=@(Get-Recipes -NamesOnly)
    $recipes=@(foreach ($name in $q.Recipes) {
        $found=@($known | Where-Object { $_.Name -ceq $name })
        if ($found.Count -ne 1) {throw 'recipe'}
        $found[0]
    })
    if (($q.Mode -eq 1 -and $recipes.Count) -or ($q.Mode -ne 1 -and !$recipes.Count)) {throw 'mode'}
    $request=[ComsolCli.UiCommand]::new()
    $request.Mode=$q.Mode
    $request.Models=[int[]]@(0)
    $request.Recipes=[int[]]@(for ($i=0;$i -lt $recipes.Count;$i++) { $i })
    $request.Policy='legacy-auto'
    $request.Sample=$ui.LocalSample
    $topology=[ComsolCli.CpuGroups]::Topology()
    if ($q.Group -ge 0) {
        if ($q.Group -notin $topology.Id) { throw 'unknown group' }
        $request.Policy='batch-manual'
        $request.Groups=[int[]]@($q.Group)
    }
    $cat=[pscustomobject]@{Source=$source;Solved=@();Recipes=$recipes}
    $view=[ComsolCli.Terminal]::new($script:CliVersion,$topology)
    try {
        $guard=Open-QueueGuard
        try { $jobController=Submit-Terminal $request $cat $state.Session $view 3>$null }
        finally { $guard.Dispose() }
        if ($jobController) { [void]$controllers.Add($jobController) }
        if ($view.SelectedDir) { $q.Job=Get-WorkspaceJobId $view.SelectedDir }
    } finally { $view.Dispose() }
}

function Step-WorkspaceServer($link,$state,$session,$ui,$controllers,$name='',$updater=$null) {
    if ($link.Workspace -notmatch '^[a-f0-9]{32}$') {return}
    $state.Name=if ($name) {$name} else {$link.Workspace.Substring(0,8)}
    if ($state.Key -ne $link.Workspace) {
        Close-WorkspaceState $state
        $state.Key=$link.Workspace
        $state.Monitor=$session
        $state.Root=Join-Path $session.Folder ('workspaces\'+$state.Key)
        foreach ($name in 'models','output') { [void][IO.Directory]::CreateDirectory((Join-Path $state.Root $name)) }
        foreach ($name in 'models','output') {if (![ComsolCli.TerminalLink]::Inside($state.Root,(Join-Path $state.Root $name))) {throw 'directory'}}
        $state.Session=[pscustomobject]@{Folder=$state.Root;Dirs=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase);Leases=@{};Focus=''}
        $state.Map=@{}
        $state.Next=[datetime]::MinValue
    }
    $q=$link.Take()
    if ($q) {
        try {
            if (!$link.Allows($q.Action,$q.Agent)) {throw 'denied'}
            if ($q.Action -in 1,2 -and !$link.ModelAllowed($q.Model)) {throw 'scope'}
            if ($q.Action -eq 3) {
                $job=$state.Map[$q.Job]
                $path=if ($job.resultDir) {$job.resultDir}else{$job.jobDir}
                if (!$job -or !$link.VisibleJob($job.model,$path)) {throw 'scope'}
            }
            if ($q.Action -eq 6) {
                if (!$q.Agent) { throw 'denied' }
                $q.Result=Request-TerminalUpdate $updater $link
            } else {
                Invoke-WorkspaceRequest $q $state $ui $controllers
            }
            $q.Accepted=$true
        } catch {
            $q.Accepted=$false
            if ($q.Action -eq 6) { $q.Result='未受理更新，请检查双方更新权限，或稍后再试。' }
            if ($q.Action -in 4,5 -and [string]::IsNullOrEmpty($q.Result)) {
                $q.Result=if ($q.Action -eq 4) {'计算端保存文件失败：'+$_.Exception.Message} else {'计算端未发送文件：'+$_.Exception.Message}
            }
        }
        finally { $q.Completed=$true }
        $state.Next=[datetime]::MinValue
    }
    # Only fixed public messages go over the link. Installer errors may contain local paths.
    $status=if ($updater -and $link.Allows(6,$true)) { [string]$updater.PublicStatus } else { '' }
    if ($status -cne $link.UpdateStatus -or $state.HubInstalling -ne [bool]$updater.Install) {
        $state.HubInstalling=[bool]$updater.Install
        $link.UpdateStatus=$status
        $state.Next=[datetime]::MinValue
    }
    if ($state.SettingsRevision -ne $link.AccessRevision -or [datetime]::UtcNow -ge $state.Next) {
        $state.SettingsRevision=$link.AccessRevision
        $state.Next=[datetime]::UtcNow.AddSeconds(2)
        Publish-Workspace $link $state $ui
    }
}

function ConvertTo-WorkspaceText([string]$value) {
    if ($value.Length -gt 512 -or $value -match '[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]') { throw 'invalid label' }
    $value
}
function Get-WorkspaceDownloadRoot($link,[bool]$agentDownload) {
    if ($link.Workspace -cnotmatch '\A[a-f0-9]{32}\z') {throw 'workspace'}
    $base=if ($agentDownload) {'Agent'} else {'远程计算'}
    Join-Path $JobsDir ($base+'\'+$link.Workspace)
}
function Show-Workspace($state,$catalog,$ui) {
    if (!$ui.Remote -or !$state.Frame) {return}
    $view=$state.Frame
    if ($view.Restricted) {
        $ui.SetCatalog(@(),@(),@())
        $ui.SetJobs(@())
        $ui.SetHistory(@())
        $state.Rows=@(); $state.Models=@(); $state.Recipes=@(); $state.Revision=''
        $ui.Notify('计算端已关闭远程访问')
        return
    }
    if ($state.Submission) {
        $ui.Submitted($state.Submission.Job,$state.Stay,1)
        $state.Submission=$null
    }
    if ($state.Message) {
        $ui.ReportTransfer($state.Message)
        $state.Message=$null
    }
    $groups=[ComsolCli.CpuGroup[]]@(foreach ($g in $view.Groups) {
        if ($g.Count -lt 1 -or $g.Count -gt 64) {throw 'group'}
        [ComsolCli.CpuGroup]@{Id=[uint16]$g.Id;Count=[int]$g.Count;Idle=[double]$g.Idle}
    })
    if (!$groups.Count -or $groups.Count -gt 64) {throw 'cpu'}
    $ui.SetRemoteCpu($groups)
    $choices=[string[]]@(foreach($name in $view.Recipes) {ConvertTo-WorkspaceText $name})
    $items=@(
        foreach($m in $catalog.Source){
            if (!$m.Missing -and ($view.Protocol -lt 28 -or $view.AllowUpload)) { [pscustomobject]@{Label=('本机  '+$m.Name);Key=$m.FullName;Local=$true;Entry=$m.Entry} }
        }
        foreach($m in $view.Models){
            if($m.Id -notmatch '^模型_\d{8}_\d{6}_[0-9a-f]{8}$'){throw 'model id'}
            [pscustomobject]@{Label=('远程  '+(ConvertTo-WorkspaceText $m.Name)+'  '+$m.Id.Substring(12,6));Key=$m.Id;Local=$false}
        }
    )
    $rev=(@($items | ForEach-Object {$_.Key}) -join '|')+"||"+($choices -join '|')
    if ($state.Revision -cne $rev -and $ui.CanRefreshRemote) {
        $names=[string[]]@($items|ForEach-Object {$_.Label})
        $before=@{}
        for($i=0;$i -lt $state.Models.Count;$i++){$before[$state.Models[$i].Key]=$i}
        $map=[int[]]@(foreach($item in $items){if($before.ContainsKey($item.Key)){$before[$item.Key]}else{-1}})
        if(!$state.Revision){$ui.SetCatalog($names,@(),$choices)}
        else{$ui.RefreshCatalog($names,@(),$choices,$map,$map)}
        $state.Models=$items
        $state.Recipes=$choices
        $state.Revision=$rev
    }
    $rows=[ComsolCli.UiJob[]]@(foreach ($item in $view.Jobs) {
        if($item.Dir -notmatch '^[a-f0-9]{64}$'){throw 'job id'}
        $row=[ComsolCli.UiJob]::new()
        foreach($k in 'Dir','Name','When','Status','Stage'){$row.$k=ConvertTo-WorkspaceText $item.$k}
        foreach($k in 'Group','Pct','Elapsed','Eta','RoughEta','Export'){$row.$k=$item.$k}
        $row.MonitorOnly=[bool]$item.MonitorOnly
        if($row.MonitorOnly){$row.Detail='计算端本窗口 · 仅同步进度'}
        $row.At=[datetime]::UtcNow
        $row
    })
    $state.Rows=$rows
    $ui.SetJobs($rows)
}
function Invoke-WorkspaceClient($link,$state,$cmd,$ui,$catalog) {
    if(!$ui.Remote -or !$link -or !$link.Online -or !$link.Personal -or !$state.Frame) {throw '远程连接已断开'}
    if ($state.Frame.Restricted) {throw '计算端已关闭远程访问'}
    if ($state.Frame.HubInstalling -and $cmd.Kind -in 'Submit','SendFile','ReceiveFile','Download') {throw '计算端正在更新，重连后可继续操作。'}
    switch($cmd.Kind){
        'History' { $ui.SetHistory([ComsolCli.UiJob[]]@($state.Rows|Where-Object {$_.Status -in 'done','failed','killed'}));return }
        'ListArchive' { $ui.SetArchive(@());$ui.Notify('远程模型保留在工作区');return }
        'Refresh' { $ui.Notify('');Show-Workspace $state $catalog $ui;return }
        'OpenResult' {
            $folder=$state.Results[$cmd.JobDir]
            if (!$folder -or ![IO.Directory]::Exists($folder)){throw '请先按 D 下载结果'}
            Invoke-Item -LiteralPath $folder
            $ui.Notify('')
            return
        }
        'Download' {
            if (@($state.Rows | Where-Object { $_.Dir -eq $cmd.JobDir -and $_.MonitorOnly }).Count) {throw '此项仅同步进度，请从计算端发送结果'}
            $q=[ComsolCli.WorkspaceRequest]::new()
            $q.Action=3;$q.Job=$cmd.JobDir
            $q.LocalFolder=Get-WorkspaceDownloadRoot $link $false
        }
        'SendFile' {
            $file=Show-WorkspaceOpenFile ('选择要发送的文件 · '+$state.Name)
            if (!$file) { $ui.Notify('已取消发送文件');return }
            $item=Get-Item -LiteralPath $file
            $q=[ComsolCli.WorkspaceRequest]::new()
            $q.Action=4;$q.LocalFile=$item.FullName
        }
        'ReceiveFile' {
            $folder=Show-WorkspaceFolder ('选择接收文件的保存目录 · '+$state.Name)
            if (!$folder) { $ui.Notify('已取消接收文件');return }
            $q=[ComsolCli.WorkspaceRequest]::new()
            $q.Action=5;$q.LocalFolder=$folder
        }
        'Submit' {
            if($cmd.Models.Length -ne 1){throw '远程每次请选择一个模型'}
            $m=$state.Models[$cmd.Models[0]]
            if(!$m){throw '模型列表已变，请刷新'}
            $q=[ComsolCli.WorkspaceRequest]::new()
            if($m.Local){
                if(![IO.File]::Exists($m.Key)){throw '源文件已变，请刷新'}
                $q.LocalFile=$m.Key;$q.Action=2
            } else {$q.Action=1;$q.Model=$m.Key}
            $q.Mode=$cmd.Mode
            $q.Group=if($cmd.Groups.Length){$cmd.Groups[0]}else{-1}
            $q.Recipes=[string[]]@(if($cmd.Mode -ne 1){foreach($i in $cmd.Recipes){$state.Recipes[$i]}})
            if($q.Recipes.Length -gt 32){throw '单次最多 32 份配方'}
        }
        default {throw '当前远程工作区不支持此操作'}
    }
    if(!$link.Queue($q)){throw '连接忙，请稍后再试'}
    if ($cmd.Kind -eq 'Submit') { $state.Stay=$cmd.StayOnCreate }
}

function Step-WorkspaceClient($link,$state,$ui,$catalog,[bool]$active=$true) {
    $visible=$active -and $ui.Remote
    $done=$link.Finish()
    if($done){
        if ($done.Agent) {
            $state.AgentDone=$done
        } elseif($done.Accepted -and $done.Action -in 1,2){
            if ($done.Mode -ne 1 -and $done.Job -match '^[a-f0-9]{64}$') { $state.Awaiting[$done.Job]=$true }
            if ($visible) {
                $ui.Submitted($done.Job,$state.Stay,1)
                $ui.SetJobs([ComsolCli.UiJob[]]$state.Rows)
            } else { $state.Submission=$done }
        }else{
            if ($done.Action -eq 3) {
                if ($done.Accepted) {
                    $state.Results[$done.Job]=$done.LocalFolder
                    $state.Awaiting.Remove($done.Job)
                } elseif ($state.Receiving -and $link.Online -and !$state.Frame.HubInstalling) {
                    # Do not retry a permanent refusal on every progress snapshot.
                    $state.Awaiting.Remove($done.Job)
                }
            }
            if (!$visible) { $state.Message=$done.Result }
            elseif ($state.Receiving) { $ui.ReportTransfer($done.Result) }
            else { $ui.Notify($done.Result) }
            $state.Receiving=$false
        }
    }
    if(!$link.Online){$state.ReceivedAt=0;return}
    $receivedAt=0L
    $frame=$link.Snapshot([ref]$receivedAt)
    if($frame){
        $data=ConvertFrom-Json -InputObject $frame
        $state.ReceivedAt=$receivedAt
        $state.Frame=$data
        if ($data.Restricted) {
            $state.Rows=@(); $state.Models=@(); $state.Recipes=@(); $state.Revision=''
            $state.Message=$null; $state.Submission=$null
        }
        if ($visible) { Show-Workspace $state $catalog $ui }
        if ($data.Restricted -or $data.HubInstalling -or !$state.Awaiting.Count) {return}
        foreach($job in $data.Jobs){
            if($job.MonitorOnly -or !$state.Awaiting.ContainsKey($job.Dir)){continue}
            if($job.Status -in 'failed','killed'){$state.Awaiting.Remove($job.Dir);continue}
            if($job.Status -ne 'done'){continue}
            $q=[ComsolCli.WorkspaceRequest]::new()
            $q.Action=3;$q.Job=$job.Dir;$q.LocalFolder=Get-WorkspaceDownloadRoot $link $false
            if($link.Queue($q)){$state.Receiving=$true}
            break
        }
    }
}
