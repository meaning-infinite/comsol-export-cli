#requires -Version 5.1
# Only opaque local fixtures and a fake queue. Never invoke a solver.
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'driver/CpuPlacement.ps1')
. (Join-Path $repo 'driver/ConsoleUi.ps1')
Import-CliRuntime
$script:CliVersion='v3.2.0'
$base=Join-Path ([IO.Path]::GetTempPath()) ('TEMP_devices_'+[guid]::NewGuid().ToString('N'))
$modelsHome=Join-Path $base 'models'
$JobsDir=Join-Path $base 'output'
$null=[IO.Directory]::CreateDirectory($modelsHome)
$null=[IO.Directory]::CreateDirectory($JobsDir)
$groups=[ComsolCli.CpuGroup[]]@([ComsolCli.CpuGroup]@{Id=0;Count=8;Idle=4})
$ui=[ComsolCli.Terminal]::new($script:CliVersion,$groups)
function Send-Key($key,[bool]$ctrl=$false){$ui.Key($key,0,$false,$ctrl)}
function Verify-Device($condition,$name){if(!$condition){throw $name};"PASS $name"}
function Get-Queue { $items }
function Get-Recipes {param([switch]$NamesOnly) [pscustomobject]@{Name='配方';Path='mock'}}
function Get-ModelFiles($folder) {
    foreach($f in [IO.Directory]::GetFiles($folder,'*.mph')){
        [pscustomobject]@{Name=[IO.Path]::GetFileName($f);FullName=$f;Entry=[pscustomobject]@{Path=$f}}
    }
}
function ConvertTo-TerminalRow($job) {
    [ComsolCli.UiJob]@{Dir=$job.jobDir;Status=$job.status;Name=$job.name;Pct=100;When='01-01 12:30';Stage='完成';Elapsed=31.7;Eta=420.2;RoughEta=$true;Group=0}
}
function Open-QueueGuard { [IO.MemoryStream]::new() }
$fixtureUpdates=@{Count=0;Reject=$false}
function Request-TerminalUpdate($updater,$link) {
    # Stop at the controller boundary. Never run a real update or restart.
    if ($updater -ne $script:fixtureUpdates -or $updater.Reject) {throw '模拟拒绝更新'}
    $updater.Count++
    $updater.Workspace=$link.Workspace
    $updater.PublicStatus='模拟检查中'
    $updater.PublicStatus
}
function Switch-FixtureGrants($connection,[int[]]$indices) {
    $connection.Navigate(-1,0,5)
    foreach ($index in $indices) { $connection.Navigate($connection.Read(-1).Revision,$index,0) }
    $connection.Navigate($connection.Read(-1).Revision,0,1)
}
function Submit-Terminal($request,$catalog,$terminalSession,$view) {
    if($Root -ne $base -and $Root -ne $expectedRoot -or $catalog.Source.Count -ne 1 -or $request.Mode -ne 1 -or $catalog.Source[0].Name -ne '样本.mph'){throw 'wrong submission'}
    $script:dispatches++
    if($expectedRoot){
        $testJob=[IO.Directory]::CreateDirectory((Join-Path $JobsDir 'mock')).FullName
        [IO.File]::WriteAllText((Join-Path $testJob 'remote.csv'),'OK,28')
        $script:items=@([pscustomobject]@{jobDir=$testJob;name='remote';status='running'})
        $view.Submitted($testJob,$false,1)
    }
}
# Same transport in both directions, with the fixture restricted to loopback.
$source=(@('TerminalLink.cs','PairedWorkspace.cs','LinkAccess.cs','LinkRoutes.cs','SoftwareLog.cs')|ForEach-Object {
    [IO.File]::ReadAllText((Join-Path $repo "driver/$_"))
}) -join [Environment]::NewLine
$source=$source.Replace('if(!ValidAddress(ip)||port<1024)','if(!IPAddress.IsLoopback(ip)||port<1024)')
$source+=@'
namespace ComsolCli {
    using System;
    using System.Net;
    using System.Threading;
    public sealed partial class TerminalLink {
        public static void PairFixture(TerminalLink a,TerminalLink b){
            a.personal=true;
            a.Start(delegate{a.Host(IPAddress.Loopback);});
            for(int i=0;i<300&&a.Read(-1).Stage!="invite";i++)Thread.Sleep(50);
            if(a.Read(-1).Stage!="invite")throw new Exception("invite");
            string code=a.invitation;
            b.Start(delegate{b.Join(code);});
            for(int i=0;i<300&&(!a.Online||!b.Online);i++)Thread.Sleep(50);
            if(!a.Online||!b.Online)throw new Exception("pair");
            for(int i=0;i<300&&(a.Read(-1).Stage!="ready"||b.Read(-1).Stage!="ready");i++)Thread.Sleep(50);
            if(a.HasAgent||b.AgentMask!=0)throw new Exception("default grant");
            a.Navigate(a.Read(-1).Revision,2,0);
            b.Navigate(b.Read(-1).Revision,1,0);
            for(int i=0;i<4;i++)a.Navigate(a.Read(-1).Revision,i,0);
            for(int i=6;i<9;i++)b.Navigate(b.Read(-1).Revision,i,0);
            a.Navigate(a.Read(-1).Revision,0,1);
            b.Navigate(b.Read(-1).Revision,0,1);
            if(a.AgentMask!=15||b.AgentMask!=7||b.HasAgent)throw new Exception("grant through settings");
        }
    }
}
'@
Add-Type -TypeDefinition $source -ReferencedAssemblies System.dll,System.Core.dll,System.Security.dll,System.Windows.Forms.dll,System.Web.Extensions.dll
$dispatches=0
try {
    $pair=New-WorkspaceLink $modelsHome (Join-Path $base 'device.pair') $false
    $ui.SetCatalog(@('本机一','本机二'),@(),@('本机配方'))
    $ui.SetSample($groups)
    $ui.SetDevice($true,$true,$true,'2 ms')
    Send-Key D $true; Send-Key DownArrow; Send-Key Enter
    $switch=$ui.Next(0)
    Verify-Device ($switch.Kind -eq 'Switch' -and $switch.Mode -eq 1) 'Ctrl+D and switch by keyboard'
    $ui.SwitchDevice($true)
    $m='模型_20261222_123456_abcdef12'
    $dir=[IO.Directory]::CreateDirectory((Join-Path $modelsHome $m)).FullName
    [IO.File]::WriteAllText((Join-Path $dir '样本.mph'),'fixture only')
    $jobpath=[IO.Directory]::CreateDirectory((Join-Path $JobsDir 'job01')).FullName
    $items=@([pscustomobject]@{jobDir=$jobpath;name='我的结果';status='done'},
             [pscustomobject]@{jobDir=($JobsDir+'-other\job02');name='别人的结果';status='done'})
    $state=New-WorkspaceState
    $state.Root=$base
    $state.Session=@{}
    Publish-Workspace $pair $state $ui
    $flags=[Reflection.BindingFlags]'NonPublic,Instance'
    $json=$pair.GetType().GetField('published',$flags).GetValue($pair)
    $state.Frame=ConvertFrom-Json -InputObject $json
    Verify-Device ($state.Frame.Jobs.Count -eq 1 -and !$json.Contains('别人的结果') -and !$json.Contains('TEMP_devices_')) 'workspace scope and privacy'
    Show-Workspace $state ([pscustomobject]@{Source=@()}) $ui
    $frame=$ui.Frame(115,30)-join ''
    Verify-Device ($ui.ActiveDeviceId -eq 'remote' -and $frame.Contains('样本.mph') -and $frame.Contains('远程提交') -and !$frame.Contains('本机一')) 'remote catalog'
    $localCatalog=[pscustomobject]@{Source=@([pscustomobject]@{Name='本机测试模型.mph';FullName='opaque本地路径.mph';Entry=@{};Missing=$false})}
    $state.Frame.AllowUpload=$false
    Show-Workspace $state $localCatalog $ui
    Verify-Device (!(($ui.Frame(115,30)-join '').Contains('本机测试模型'))) 'protocol 29 upload denial hides local model'
    $state.Frame.AllowUpload=$true
    Show-Workspace $state $localCatalog $ui
    Verify-Device (($ui.Frame(115,30)-join '').Contains('本机测试模型')) 'protocol 29 upload grant shows local model'
    Show-Workspace $state ([pscustomobject]@{Source=@()}) $ui
    Send-Key Enter
    $cmd=$ui.Next(0)
    Verify-Device ($cmd.Kind -eq 'Submit' -and $cmd.Remote) 'submit stays on selected device'
    $ui.Notify('')
    $q=[ComsolCli.WorkspaceRequest]::new()
    $q.Action=1;$q.Mode=1;$q.Group=-1;$q.Recipes=[string[]]@();$q.Model=$m
    Invoke-WorkspaceRequest $q $state $ui ([Collections.ArrayList]::new())
    Verify-Device ($dispatches -eq 1) 'allowlisted model reaches mock scheduler'
    $q.Model='..\unexpected'
    try {Invoke-WorkspaceRequest $q $state $ui ([Collections.ArrayList]::new())}catch{}
    Verify-Device ($dispatches -eq 1) 'unlisted model rejected'
    Send-Key P;Send-Key D
    $download=$ui.Next(0)
    Verify-Device ($download.Kind -eq 'Download' -and $download.Remote) 'D selects remote job'
    $q.Action=3;$q.Job=$download.JobDir
    Invoke-WorkspaceRequest $q $state $ui ([Collections.ArrayList]::new())
    Verify-Device ($q.LocalFolder -eq $jobpath) 'opaque job id resolves inside workspace'
    $ui.Notify('')
    $ui.SetDevice($true,$false,$true,'')
    Verify-Device (($ui.Frame(115,30)-join '').Contains('我的结果')) 'keep last progress while offline'
    Send-Key N; Send-Key Enter
    Verify-Device ($null -eq $ui.Next(0)) 'never fall back to local submission'
    $ui.SwitchDevice($false)
    Verify-Device (($ui.Frame(115,30)-join '').Contains('本机一')) 'original local catalog restored'
    $ui.SetDevice($true,$true,$false,'')
    Send-Key D $true; Send-Key DownArrow; Send-Key Enter
    Verify-Device ($ui.Next(0).Kind -eq 'Manage') 'worker opens management without switching compute'
    $ui.Notify('')
    $ui.SetLink(10,'发送结果文件夹','output',[string[]]@(1..100),@(),-1,$true,'browse')
    $null=$ui.Frame(88,24)
    Send-Key End;Send-Key Spacebar
    $nav=$ui.Next(0)
    Verify-Device ($nav.Groups[0] -eq 99 -and $nav.Groups[1] -eq 2) 'inline folder navigation'
    $Root=$base
    $Models=$dir
    $agent=@{Pipe=$null}
    $devices=[ordered]@{local=@{Id='local';Link=$pair;State=$state;Name='本机'}}
    $session=$state.Session
    $controllers=[Collections.ArrayList]::new()
    function Call-Fixture($name,$params) {
        $call=[pscustomobject]@{tool=$name;params=[pscustomobject]$params}
        Invoke-AgentCommand $call $agent $devices $session $ui $controllers
    }
    function Verify-Denied($name,$params) {
        $denied=$false
        try {$null=Call-Fixture $name $params} catch {$denied=$true}
        Verify-Device $denied "denied $name"
    }
    Verify-Denied get_workspace @{target='local'}
    $pair.Navigate($pair.Read(-1).Revision,2,0)
    foreach ($i in 0,1,2,3){$pair.Navigate($pair.Read(-1).Revision,$i,0)}
    Verify-Device ($pair.AgentMask -eq 15) 'agent grants'
    Verify-Device (!$pair.Allows(6,$true) -and !($pair.Read(-1).Choices -match '更新')) 'unpaired Agent has no update grant'
    Verify-Denied update_hub @{target='local';device=('a'*32)}
    $ui.SetSample($groups)
    $list=Call-Fixture get_workspace @{target='local'}
    Verify-Device ($list.cpu.status -eq 'ok' -and $list.cpu.usage_percent -eq 50 -and $list.cpu.idle_cores -eq 4) 'local CPU sample returned with workspace'
    $full=@(@{Id=0; Count=8; Idle=0})
    Verify-Device ((Get-AgentCpuSummary $full 0).usage_percent -eq 100 -and
        (Get-AgentCpuSummary $full -1).status -eq 'unavailable' -and
        (Get-AgentCpuSummary $full $null).status -eq 'unavailable' -and
        (Get-AgentCpuSummary $groups $null).status -eq 'legacy' -and
        (Get-AgentCpuSummary $groups 3100 900).status -eq 'stale' -and
        (Get-AgentCpuSummary @(@{Id=0; Count=8; Idle=9}) 0).status -eq 'unavailable') 'distinguish full load, missing, invalid, legacy and stale samples'
    Verify-Device ($list.models.Count -eq 1 -and $list.models[0].name -eq '样本.mph') 'scoped model'
    Verify-Denied get_workspace @{target='remote'}
    Verify-Denied run_shell @{target='local'}
    Verify-Denied submit_job @{target='local';model='..\outside.mph';mode='solve'}
    Verify-Denied submit_job @{target='local';model=$list.models[0].id;mode='solve';script='unlisted'}
    $reply=Call-Fixture submit_job @{target='local';model=$list.models[0].id;mode='solve'}
    Verify-Device ($reply.submitted -and $dispatches -eq 2) 'agent submit mock'
    $jobId=(Call-Fixture get_jobs @{target='local'}).jobs[0].id
    [IO.File]::WriteAllText((Join-Path $jobpath 'table.csv'),'数据,42')
    [IO.File]::WriteAllText((Join-Path $jobpath 'secret.key'),'ignored')
    Verify-Denied read_result @{target='local';job=$jobId}
    $null=Call-Fixture download_results @{target='local';job=$jobId}
    $tables=Call-Fixture read_result @{target='local';job=$jobId}
    Verify-Device ($tables.files.Count -eq 1) 'result allowlist'
    $rows=Call-Fixture read_result @{target='local';job=$jobId;file=$tables.files[0].id}
    Verify-Device ($rows.text -eq '数据,42') 'read table'
    Verify-Denied read_result @{target='local';job=$jobId;file='..\secret.key'}
    # Isolate the test pipe from any running TUI in the source installation.
    $agentDir=[IO.Directory]::CreateDirectory((Join-Path $base 'mcp')).FullName
    foreach ($file in 'AgentMcp.ps1','AgentPipe.cs','AgentControl.ps1','SoftwareLog.cs'){
        [IO.File]::Copy((Join-Path $repo "driver\$file"),(Join-Path $agentDir $file))
    }
    . (Join-Path $agentDir 'AgentControl.ps1')
    Step-Agent $agent $devices $session $ui $controllers
    $QueueFile=Join-Path $base 'fixture.queue'
    [IO.File]::WriteAllText($QueueFile,'mock')
    $agent.WatchLocal=$true
    $items[0].status='running'
    $localWake=[ComsolCli.AgentPipe]::Listen($agentDir,$jobId)
    try {
        Send-LocalJobSignal $agent $pair
        Verify-Device (!$localWake.WaitOne(0)) 'no early local signal'
        $items[0].status='done'
        $agent.NextQueueCheck=[datetime]::MinValue
        [IO.File]::SetLastWriteTimeUtc($QueueFile,[datetime]::UtcNow.AddSeconds(1))
        Send-LocalJobSignal $agent $pair
        Verify-Device ($localWake.WaitOne(100)) 'local queue terminal signal'
    } finally {$localWake.Dispose()}
    $psi=[Diagnostics.ProcessStartInfo]::new()
    $psi.FileName=Join-Path $PSHOME 'powershell.exe'
    $psi.Arguments='-NoProfile -NonInteractive -File "'+(Join-Path $agentDir 'AgentMcp.ps1')+'"'
    $psi.UseShellExecute=$false
    $psi.EnvironmentVariables['LOCALAPPDATA']=$base
    $psi.CreateNoWindow=$true
    $psi.RedirectStandardInput=$psi.RedirectStandardOutput=$psi.RedirectStandardError=$true
    $psi.StandardOutputEncoding=[Text.Encoding]::UTF8
    $proc=[Diagnostics.Process]::Start($psi)
    try {
        # The tool schemas can exceed the redirected stream's fixed buffer.
        $stdout=$proc.StandardOutput.ReadToEndAsync()
        $stderr=$proc.StandardError.ReadToEndAsync()
        # Test UTF-8 with an explicit preamble regardless of the test host's code page.
        if (!$proc.StandardInput.Encoding.GetPreamble().Length) {
            $proc.StandardInput.BaseStream.Write([byte[]](239,187,191),0,3)
        }
        $proc.StandardInput.WriteLine('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}')
        $proc.StandardInput.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
        $proc.StandardInput.WriteLine('{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
        $proc.StandardInput.WriteLine('{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_workspace","arguments":{"target":"local"}}}')
        $proc.StandardInput.WriteLine('{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"run_shell","arguments":{}}}')
        $proc.StandardInput.Close()
        for ($i=0;$i -lt 500 -and !$proc.HasExited;$i++) {
            Step-Agent $agent $devices $session $ui $controllers
            Start-Sleep -Milliseconds 25
        }
        if (!$proc.HasExited) {throw 'MCP timeout'}
        if ($proc.ExitCode) {throw $stderr.Result}
        $parts=@($stdout.Result.Trim() -split '\r?\n' | ForEach-Object {ConvertFrom-Json -InputObject $_})
        Verify-Device ($parts.Count -eq 4 -and $parts[0].result.serverInfo.version -eq '3.2.0' -and $parts[1].result.tools.Count -eq 8 -and $parts[3].error.code -eq -32602) 'MCP handshake'
        $schema=($parts[1].result.tools | Where-Object name -eq 'update_hub').inputSchema
        Verify-Device (!$schema.additionalProperties -and $schema.properties.target.enum.Count -eq 1 -and
            $schema.properties.target.enum[0] -eq 'remote' -and ($schema.required -join ',') -eq 'target,device' -and
            @($schema.properties.PSObject.Properties).Count -eq 2) 'update_hub exposes only a specific remote target'
        Verify-Device ($parts[2].result.content[0].text.Contains('样本.mph')) 'MCP stdio to controller'
    } finally {
        if (!$proc.HasExited) {$proc.Kill()}
        $proc.Dispose()
    }
    $navUi=[ComsolCli.Terminal]::new($script:CliVersion,$groups)
    try {
        $navUi.SetCatalog(@('test.mph'),@(),@('r'))
        $navUi.SetDevice($true,$true,$true,'1 ms')
        $navUi.SetLink(1,'控制端','已配对',@('进入远程工作区'),@(),-1,$true,'ready')
        $navUi.Key('D',0,$false,$true)
        $navUi.Key('DownArrow',0,$false,$false)
        $navUi.Key('F4',0,$false,$false)
        Verify-Device ($navUi.Next(0).Groups[1] -eq 4) 'F4 opens routes directly'
        $navUi.Notify('')
        $navUi.SetLink(2,'控制端 · 校园直连','选择线路',@('校园  ·  恢复校园直连','校园  ·  更换网卡','飞连  ·  粘贴线路'),@(),-1,$true,'routes')
        $plain=$navUi.Frame(64,18) -join ''
        Verify-Device ($plain.Contains('恢复校园直连') -and $plain.Contains('粘贴线路')) 'small terminal keeps both routes'
        function Read-Layout($name){$navUi.GetType().GetField($name,$flags).GetValue($navUi)}
        $navUi.GetType().GetField('windowHint',$flags).SetValue($navUi,'窗口')
        $null=$navUi.Frame(116,25)
        Verify-Device (Read-Layout 'routeGrid') 'two route panels'
        $navUi.Key('RightArrow',0,$false,$false)
        $navUi.Key('Enter',0,$false,$false)
        Verify-Device ($navUi.Next(0).Groups[0] -eq 2) 'right arrow selects VPN panel'
        $navUi.Notify('')
        function Click-Nav($x,$y){
            $inputType=$navUi.GetType().GetNestedType('Input',[Reflection.BindingFlags]'NonPublic')
            $click=[Activator]::CreateInstance($inputType)
            $click.Type=2;$click.Repeat=1;$click.MouseX=[int16]$x;$click.MouseY=[int16]$y
            $navUi.GetType().GetMethod('Mouse',$flags).Invoke($navUi,@($click))
        }
        $left=(Read-Layout 'inset')+(Read-Layout 'settingsX')
        Click-Nav ($left+(Read-Layout 'settingsSide')+4) (Read-Layout 'linkY')
        Verify-Device ($navUi.Next(0).Groups[0] -eq 0) 'click campus recovery'
        $navUi.Notify('')
        Click-Nav ($left+(Read-Layout 'settingsWidth')-5) ((Read-Layout 'settingY')-1)
        Verify-Device ($navUi.Next(0).Groups[1] -eq 1) 'visible back button'
        $navUi.Notify('')
        $navUi.Key('F6',0,$false,$false)
        Verify-Device ($navUi.Next(0).Groups[1] -eq 5) 'F6 opens permissions directly'
    } finally {$navUi.Dispose()}
    $remoteBase=[IO.Directory]::CreateDirectory((Join-Path $base 'compute')).FullName
    $worker=New-WorkspaceLink $modelsHome (Join-Path $remoteBase 'device.pair') $false
    $client=New-WorkspaceLink $Models (Join-Path $base 'controller.pair') $false
    [ComsolCli.TerminalLink]::PairFixture($client,$worker)
    $peerState=New-WorkspaceState
    $serverState=New-WorkspaceState
    $devices['legacy']=@{Id='legacy';Link=$client;State=$peerState;Name='A'}
    $workerSession=@{Folder=$remoteBase;Dirs=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)}
    [void]$workerSession.Dirs.Add($jobpath)
    # Different group sizes catch unweighted averages. No live CPU or COMSOL work.
    $cpuA=[ComsolCli.CpuGroup[]]@([ComsolCli.CpuGroup]@{Id=0;Count=8;Idle=8},[ComsolCli.CpuGroup]@{Id=1;Count=24;Idle=0})
    $cpuB=[ComsolCli.CpuGroup[]]@([ComsolCli.CpuGroup]@{Id=0;Count=16;Idle=12})
    $viewA=[ComsolCli.Terminal]::new($script:CliVersion,$cpuA)
    $viewB=[ComsolCli.Terminal]::new($script:CliVersion,$cpuB)
    function Pump-Remote($check) {
        for ($i=0;$i -lt 500;$i++) {
            $viewA.SetSample($cpuA)
            Step-WorkspaceServer $worker $serverState $workerSession $viewA $controllers '控制端 A' $fixtureUpdates
            Step-WorkspaceClient $client $peerState $ui $null ($ui.ActiveDeviceId -eq 'legacy')
            if ($clientB) {
                $viewB.SetSample($cpuB)
                Step-WorkspaceServer $workerB $serverB $workerSession $viewB $controllers '控制端 B' $fixtureUpdates
                Step-WorkspaceClient $clientB $peerB $ui $null ($ui.ActiveDeviceId -eq $idB)
            }
            Step-Agent $agent $devices $session $ui $controllers
            if (& $check) {return}
            Start-Sleep -Milliseconds 25
        }
        throw 'remote timeout'
    }
    # Exercise the published stdio interface and named pipe, including asynchronous replies.
    # The fixture never puts a download receipt into the controller on the agent's behalf.
    Pump-Remote {$peerState.Frame -and $client.PeerVersion -eq $script:CliVersion}
    Verify-Device ($peerState.Frame.Jobs.Count -eq 1 -and $peerState.Frame.Jobs[0].MonitorOnly -and $serverState.Map.Count -eq 0) 'only this window is mirrored, no download handle'
    $mirror=[ComsolCli.Terminal]::new($script:CliVersion,$groups)
    try {
        $mirror.SetDevice($true,$true,$true,'2 ms')
        $mirror.SwitchDevice($true)
        Show-Workspace $peerState ([pscustomobject]@{Source=@()}) $mirror
        $mirror.Key('P',0,$false,$false)
        $imageText=$mirror.Frame(116,28) -join ''
        Verify-Device ($imageText.Contains('我的结果') -and !$imageText.Contains('别人的结果')) 'remote progress shows real window job, not only CPU'
        $mirror.Key('D',0,$false,$false)
        Verify-Device ($null -eq $mirror.Next(0)) 'mirrored jobs cannot download'
    }finally{$mirror.Dispose()}
    $worker.Navigate($worker.Read(-1).Revision,1,0)
    $worker.Navigate($worker.Read(-1).Revision,9,0)
    Pump-Remote {$peerState.Frame.Jobs.Count -eq 0}
    $worker.Navigate($worker.Read(-1).Revision,9,0)
    Pump-Remote {$peerState.Frame.Jobs.Count -eq 1}
    $worker.Navigate($worker.Read(-1).Revision,0,1)
    $remoteProc=[Diagnostics.Process]::Start($psi)
    # Keep the remote session UTF-8 without a preamble, including Chinese recipe names.
    $writer=[IO.StreamWriter]::new($remoteProc.StandardInput.BaseStream,[Text.UTF8Encoding]::new($false),1024,$true)
    $writer.AutoFlush=$true
    $writer.WriteLine('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}')
    $hello=$remoteProc.StandardOutput.ReadLineAsync()
    Pump-Remote {$hello.IsCompleted}
    Verify-Device ((ConvertFrom-Json -InputObject $hello.Result).result.serverInfo.name -eq 'comsol-tui') 'remote MCP initialized'
    $writer.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
    $rpc=@{Id=1}
    function Invoke-FixtureRemote($name,$params,[switch]$ExpectDenied) {
        if ($name -ne 'list_devices') {$params.target='remote'}
        $rpc.Id++
        $msg=@{jsonrpc='2.0';id=$rpc.Id;method='tools/call';params=@{name=$name;arguments=$params}}
        $writer.WriteLine((ConvertTo-Json -InputObject $msg -Compress -Depth 7))
        $line=$remoteProc.StandardOutput.ReadLineAsync()
        Pump-Remote {$line.IsCompleted}
        if (!$line.Result) {throw "MCP process stopped on $name"}
        $reply=ConvertFrom-Json -InputObject $line.Result
        if ($reply.id -ne $rpc.Id -or $reply.error -or !$reply.result.content) {throw "Unexpected MCP response for $name"}
        $body=ConvertFrom-Json -InputObject $reply.result.content[0].text
        if ($ExpectDenied) {
            if (!$reply.result.isError -or !$body.error) {throw "Expected a permission denial for $name"}
            return
        }
        if ($reply.result.isError) {throw "MCP failed on $name"}
        $body
    }
    $remoteList=Invoke-FixtureRemote get_workspace @{}
    Verify-Device ($remoteList.models.Count -eq 1 -and $remoteList.version -eq 'v3.2.0') 'remote agent catalog and current version'
    $a=$client.Workspace
    $before=(Invoke-FixtureRemote list_devices @{}).devices[0]
    Verify-Device ($before.update_supported -and !$before.can_update -and !$before.update_status -and
        !$client.Allows(6,$true) -and !$worker.Allows(6,$true)) 'ordinary Agent grants never authorize updates'
    $oldGrant=New-WorkspaceLink $Models (Join-Path $base 'controller.pair') $false
    try { Verify-Device ($oldGrant.AgentMask -eq 15 -and !$oldGrant.Allows(6,$true)) 'existing grants reload without automatic update permission' }
    finally { $oldGrant.Dispose() }
    Invoke-FixtureRemote update_hub @{device=$a} -ExpectDenied
    Switch-FixtureGrants $client @(4)
    Invoke-FixtureRemote update_hub @{device=$a} -ExpectDenied
    Switch-FixtureGrants $worker @(10,0,1,2,6,7,8)
    Switch-FixtureGrants $client @(0,1,2,3)
    Pump-Remote {$peerState.Frame.Restricted -and $peerState.Frame.AgentMask -eq 16}
    $restricted=(Invoke-FixtureRemote list_devices @{}).devices[0]
    Verify-Device ($restricted.status -eq 'restricted' -and $restricted.can_update -and !$restricted.cpu -and
        $client.AgentMask -eq 16 -and $worker.AgentMask -eq 16 -and !$worker.Allows(6,$false) -and
        !$worker.Allows(1,$true)) 'update-only grants disclose no compute details and allow no manual update'
    $reopened=New-WorkspaceLink $Models (Join-Path $base 'controller.pair') $false
    try { Verify-Device ($reopened.AgentMask -eq 16) 'pair-specific update permission survives reopen' }
    finally { $reopened.Dispose() }
    Invoke-FixtureRemote get_jobs @{device=$a} -ExpectDenied
    Invoke-FixtureRemote update_hub @{} -ExpectDenied
    Invoke-FixtureRemote update_hub @{device=$a.Substring(0,8)} -ExpectDenied
    foreach ($extra in 'version','command','url','path') {
        $bad=@{device=$a}
        $bad[$extra]='invalid'
        Invoke-FixtureRemote update_hub $bad -ExpectDenied
    }
    $savedFrame=$peerState.Frame
    $peerState.Frame=@{AgentMask=16}
    Verify-Denied update_hub @{target='remote';device=$a}
    $peerState.Frame=$savedFrame
    $fixtureUpdates.Reject=$true
    Invoke-FixtureRemote update_hub @{device=$a} -ExpectDenied
    $fixtureUpdates.Reject=$false
    Verify-Device ($fixtureUpdates.Count -eq 0) 'legacy, ambiguous, custom and rejected updates do not reach installation'
    $ack=Invoke-FixtureRemote update_hub @{device=$a}
    Pump-Remote {$peerState.Frame.UpdateStatus -eq '模拟检查中'}
    $checking=(Invoke-FixtureRemote list_devices @{}).devices[0]
    Verify-Device ($fixtureUpdates.Count -eq 1 -and $fixtureUpdates.Workspace -eq $worker.Workspace -and
        $ack.accepted -and $ack.device -eq $a -and !$ack.submitted -and !$ack.upgraded -and
        $ack.update_status -eq '模拟检查中' -and $checking.update_status -eq $ack.update_status -and
        $checking.version -eq $ack.version -and $ack.version -eq 'v3.2.0') 'restricted update acknowledgement never claims installation'
    Switch-FixtureGrants $client @(0,1,2,3,4)
    Invoke-FixtureRemote update_hub @{device=$a} -ExpectDenied
    Switch-FixtureGrants $worker @(0,1,2,6,7,8,10)
    Pump-Remote {!$peerState.Frame.Restricted -and $peerState.Frame.AgentMask -eq 7}
    Verify-Device ((Invoke-FixtureRemote get_jobs @{}).jobs.Count -eq 0) 'MCP excludes locally mirrored names'
    $expectedRoot=$serverState.Root
    $submitted=Invoke-FixtureRemote submit_job @{model=$remoteList.models[0].id;mode='solve'}
    Verify-Device ($submitted.submitted -and $submitted.job.Length -eq 64 -and $dispatches -eq 3) 'remote MCP -> upload -> mock scheduler'
    Pump-Remote {$peerState.Frame.Jobs.Count -eq 1 -and !$peerState.Frame.Jobs[0].MonitorOnly}
    $remoteJob=(Invoke-FixtureRemote get_jobs @{}).jobs[0].id
    Verify-Device ($remoteJob -eq $submitted.job) 'remote progress'
    $pending=Invoke-FixtureRemote wait_for_job @{job=$remoteJob;seconds=0}
    Verify-Device (!$pending.terminal -and $pending.job.status -eq 'running') 'wait never infers completion'
    Verify-Device ($pending.job.elapsed_seconds -eq 31 -and $pending.job.stage_remaining_seconds -eq 421 -and $pending.job.eta_rough -and $pending.job.cpu_group -eq 0) 'stage ETA and G0'
    Invoke-FixtureRemote wait_for_job @{job=$remoteJob;seconds=86401} -ExpectDenied
    $expired=Invoke-FixtureRemote wait_for_job @{job=$remoteJob;seconds=1}
    Verify-Device (!$expired.terminal -and $expired.reason -eq 'timeout' -and $expired.waited_seconds -ge 1) 'bounded timeout'
    $oldTicket=$agent.Ticket
    $rpc.Id++
    $msg=@{jsonrpc='2.0';id=$rpc.Id;method='tools/call';params=@{name='wait_for_job';arguments=@{target='remote';job=$remoteJob;seconds=86400}}}
    $writer.WriteLine((ConvertTo-Json -InputObject $msg -Compress -Depth 7))
    $wake=$remoteProc.StandardOutput.ReadLineAsync()
    Pump-Remote {$agent.Ticket -ne $oldTicket}
    if ($env:COMSOL_TEST_LONG_WAIT -eq '1') {
        $startTicket=$agent.Ticket
        $hold=[Diagnostics.Stopwatch]::StartNew()
        while($hold.Elapsed.TotalSeconds -lt 36){
            $viewA.SetSample($cpuA)
            Step-WorkspaceServer $worker $serverState $workerSession $viewA $controllers
            Step-WorkspaceClient $client $peerState $ui $null
            Step-Agent $agent $devices $session $ui $controllers
            Start-Sleep -Milliseconds 100
        }
        Verify-Device (!$wake.IsCompleted -and $startTicket -eq $agent.Ticket) '36 seconds with no intermediate query or response'
    }
    # Emulate a wake while the original connection has yet to publish its
    # first progress snapshot after a restart. No submission may be retried.
    $lastTicket=$agent.Ticket
    $stamp=$peerState.ReceivedAt
    $peerState.ReceivedAt=0L
    [ComsolCli.AgentPipe]::Notify($agentDir,$remoteJob)
    $limit=[datetime]::UtcNow.AddSeconds(5)
    while ($lastTicket -eq $agent.Ticket -and [datetime]::UtcNow -lt $limit) {
        Step-Agent $agent $devices $session $ui $controllers
        Start-Sleep -Milliseconds 50
    }
    Verify-Device ($agent.Ticket -ne $lastTicket -and !$wake.IsCompleted) 'waiting for a known job tolerates a missing reconnect snapshot'
    $peerState.ReceivedAt=$stamp
    $items[0].status='done'
    $serverState.Next=[datetime]::MinValue
    Pump-Remote {$wake.IsCompleted}
    $response=ConvertFrom-Json -InputObject $wake.Result
    $notice=ConvertFrom-Json -InputObject $response.result.content[0].text
    Verify-Device ($notice.signaled -and $notice.terminal -and $notice.job.id -eq $remoteJob) 'native job event and authorized reread'
    $late=Invoke-FixtureRemote wait_for_job @{job=$remoteJob}
    Verify-Device ($null -eq $late.job.stage_remaining_seconds) 'completed stage has no estimated time'
    Verify-Device ($late.terminal -and !$late.signaled -and $late.job.status -eq 'done') 'late subscription'
    $receipt=Invoke-FixtureRemote download_results @{job=$remoteJob}
    Verify-Device ($receipt.collected -and $receipt.job -eq $remoteJob) 'remote collection receipt'
    $resultList=Invoke-FixtureRemote read_result @{job=$remoteJob}
    $page=Invoke-FixtureRemote read_result @{job=$remoteJob;file=$resultList.files[0].id}
    Verify-Device ($page.text -eq 'OK,28' -and $null -eq $page.next) 'remote agent readback and null end cursor'

    # Change permissions in the same running session. The old job must disappear at both ends.
    $null=[IO.Directory]::CreateDirectory((Join-Path $serverState.Root 'output\restricted'))
    $worker.Navigate($worker.Read(-1).Revision,1,0)
    $worker.Navigate($worker.Read(-1).Revision,5,0)
    $screen=$worker.Read(-1)
    $idx=[array]::IndexOf($screen.Choices,'▸  restricted')
    Verify-Device ($screen.Stage -eq 'browse' -and $idx -gt 0) 'open result scope within paired output'
    $worker.Navigate($screen.Revision,$idx,2)
    Pump-Remote {$peerState.Frame.Jobs.Count -eq 0}
    $visible=Invoke-FixtureRemote get_jobs @{}
    Verify-Device ($visible.jobs.Count -eq 0 -and !$serverState.Map.ContainsKey($remoteJob)) 'hide out-of-scope jobs from agent and queue map'
    Invoke-FixtureRemote download_results @{job=$remoteJob} -ExpectDenied
    'PASS deny previously visible result'
    $worker.Navigate($worker.Read(-1).Revision,5,0)
    $worker.Navigate($worker.Read(-1).Revision,0,0)
    Pump-Remote {$peerState.Frame.Jobs.Count -eq 1}
    Verify-Device ($peerState.Frame.Jobs[0].Dir -eq $remoteJob) 'restore authorized view without reconnect'
    $worker.Navigate($worker.Read(-1).Revision,7,0)
    Pump-Remote {!($peerState.Frame.AgentMask -band 2)}
    Invoke-FixtureRemote submit_job @{model=$remoteList.models[0].id;mode='solve'} -ExpectDenied
    Verify-Device ($dispatches -eq 3) 'revoked submission never reaches scheduler'
    $worker.Navigate($worker.Read(-1).Revision,0,1)

    # Two independent loopback pairs, one shared scheduler, one MCP process and one pipe.
    $firstPipe=$agent.Pipe
    $idB=[guid]::NewGuid().ToString('N')
    $workerB=New-WorkspaceLink $modelsHome (Join-Path $remoteBase "device-$idB.pair") $false
    $clientB=New-WorkspaceLink $Models (Join-Path $base "device-$idB.pair") $false
    [ComsolCli.TerminalLink]::PairFixture($clientB,$workerB)
    $peerB=New-WorkspaceState
    $serverB=New-WorkspaceState
    $devices[$idB]=@{Id=$idB;Link=$clientB;State=$peerB;Name='B'}
    $a=$client.Workspace
    $b=$clientB.Workspace
    # Even a stale viewing set containing A's work must not let B mirror it.
    [void]$workerSession.Dirs.Add($items[0].jobDir)
    $pathB=[IO.Directory]::CreateDirectory((Join-Path $workerB.PairRoot 'output\mock')).FullName
    [IO.File]::WriteAllText((Join-Path $pathB 'remote.csv'),'B,42')
    $jobB=Get-WorkspaceJobId $pathB
    $items+=@([pscustomobject]@{jobDir=$pathB;name='B only';status='done'})
    $peerB.Awaiting[$jobB]=$true
    $ui.SetDevices([ComsolCli.DeviceInfo[]]@(
        [ComsolCli.DeviceInfo]@{Id='local';Name='本机';Online=$true}
        [ComsolCli.DeviceInfo]@{Id='legacy';Name='A';Paired=$true;Controller=$true;Online=$true}
        [ComsolCli.DeviceInfo]@{Id=$idB;Name='B';Paired=$true;Controller=$true;Online=$true}
    ))
    $null=$ui.SwitchDevice('legacy')
    Show-Workspace $peerState $null $ui
    Pump-Remote {$peerB.Results[$jobB]}
    Verify-Device ($peerB.Frame.Jobs.Count -eq 1 -and $peerB.Frame.Jobs[0].Dir -eq $jobB -and !$serverB.Map.ContainsKey($remoteJob)) 'worker never mirrors another controller'
    Verify-Device ($peerB.Results[$jobB].StartsWith((Join-Path $JobsDir "远程计算\$b\")) -and !$peerState.Results.Count -and
        $peerB.Rows.Count -eq 0 -and $ui.ActiveDeviceId -eq 'legacy' -and $peerState.Rows[0].Dir -eq $remoteJob) 'background automatic download leaves active view intact'
    $peers=Invoke-FixtureRemote list_devices @{}
    Verify-Device ($peers.devices.Count -eq 2 -and $a -in $peers.devices.device -and $b -in $peers.devices.device -and $agent.Pipe -eq $firstPipe) 'discover authorized peers on a single pipe'
    $rowA=$peers.devices | Where-Object device -eq $a
    $rowB=$peers.devices | Where-Object device -eq $b
    Verify-Device ($rowA.status -eq 'ready' -and $rowA.cpu.status -eq 'ok' -and $rowA.cpu.logical_processors -eq 32 -and
        $rowA.cpu.usage_percent -eq 75 -and $rowA.cpu.idle_cores -eq 8 -and $rowA.cpu.groups[1].usage_percent -eq 100 -and
        $rowB.cpu.usage_percent -eq 25 -and $rowB.cpu.idle_cores -eq 12 -and $rowB.can_submit -and
        $rowB.can_upload -and $rowB.can_download -and $null -ne $rowB.queued_jobs -and $rowB.running_jobs -eq 0 -and
        $ui.ActiveDeviceId -eq 'legacy') 'MCP compares A (75%, 8 idle) and B (25%, 12 idle) in one call without switching views'
    Switch-FixtureGrants $clientB @(4)
    Switch-FixtureGrants $workerB @(10)
    Pump-Remote {$peerB.Frame.AgentMask -band 16}
    Invoke-FixtureRemote update_hub @{device=$a} -ExpectDenied
    $ackB=Invoke-FixtureRemote update_hub @{device=$b}
    Verify-Device ($ackB.accepted -and $ackB.device -eq $b -and $fixtureUpdates.Count -eq 2 -and
        $fixtureUpdates.Workspace -eq $workerB.Workspace -and $ui.ActiveDeviceId -eq 'legacy') 'explicit update routes to B only while A is active'
    Switch-FixtureGrants $workerB @(10)
    Switch-FixtureGrants $clientB @(4)
    Pump-Remote {!($peerB.Frame.AgentMask -band 16)}
    $savedJobs=$peerB.Frame.Jobs
    $peerB.Frame.Jobs=@(@{Status='running'},@{Status='pending'},@{Status='pending'},@{Status='done'},
        @{Status='running';MonitorOnly=$true},@{Status='pending';MonitorOnly=$true})
    $visible=Get-AgentDeviceSummary $devices[$idB]
    $peerB.Frame.Jobs=$savedJobs
    Verify-Device ($visible.running_jobs -eq 1 -and $visible.queued_jobs -eq 2) 'count only visible running and pending jobs'
    $savedAt=$peerB.ReceivedAt
    $peerB.ReceivedAt=$savedAt-5*[Diagnostics.Stopwatch]::Frequency
    $old=Get-AgentDeviceSummary $devices[$idB]
    $peerB.ReceivedAt=$savedAt
    Verify-Device ($old.status -eq 'stale' -and !$old.cpu -and !$old.can_submit) 'no stale CPU or permission hints'
    $workerB.Navigate($workerB.Read(-1).Revision,1,0)
    $workerB.Navigate($workerB.Read(-1).Revision,6,0)
    Pump-Remote {!($peerB.Frame.AgentMask -band 1)}
    $hidden=(Invoke-FixtureRemote list_devices @{}).devices | Where-Object device -eq $b
    Verify-Device ($hidden.status -eq 'restricted' -and !$hidden.cpu -and $null -eq $hidden.queued_jobs -and
        $null -eq $hidden.latency_ms) 'no CPU, queue or latency disclosed without peer inspect permission'
    $workerB.Navigate($workerB.Read(-1).Revision,6,0)
    $workerB.Navigate($workerB.Read(-1).Revision,0,1)
    Pump-Remote {($peerB.Frame.AgentMask -band 1)}
    Invoke-FixtureRemote get_jobs @{} -ExpectDenied
    Invoke-FixtureRemote get_jobs @{device='B'} -ExpectDenied
    Invoke-FixtureRemote wait_for_job @{job=$jobB;seconds=0} -ExpectDenied
    Invoke-FixtureRemote read_result @{device=$b;job=$remoteJob} -ExpectDenied
    Invoke-FixtureRemote submit_job @{device=$b;model=$remoteList.models[0].id;mode='solve'} -ExpectDenied
    $listB=Invoke-FixtureRemote get_workspace @{device=$b}
    Verify-Device ($listB.cpu.usage_percent -eq 25 -and $listB.groups[0] -eq 0 -and $listB.cpu.groups[0].logical_processors -eq 16) 'workspace preserves group IDs and exposes selected host load'
    $waitB=Invoke-FixtureRemote wait_for_job @{device=$b;job=$jobB;seconds=0}
    Verify-Device ($listB.models[0].id -ne $remoteList.models[0].id -and $waitB.terminal -and $waitB.job.name -eq 'B only' -and $dispatches -eq 3) 'remote model IDs and wait queries are pair scoped'

    $rpc.Id++
    $msg=@{jsonrpc='2.0';id=$rpc.Id;method='tools/call';params=@{name='download_results';arguments=@{target='remote';device=$b;job=$jobB}}}
    $writer.WriteLine((ConvertTo-Json -InputObject $msg -Compress -Depth 7))
    $collect=$remoteProc.StandardOutput.ReadLineAsync()
    Pump-Remote {$agent.Waiting}
    Verify-Device ($agent.Waiting.Link -eq $clientB) 'pending download pinned to B while viewing A'
    $null=$ui.SwitchDevice($idB)
    Show-Workspace $peerB $null $ui
    Pump-Remote {$collect.IsCompleted}
    $received=ConvertFrom-Json -InputObject $collect.Result
    Verify-Device (!$received.result.isError -and $peerB.AgentFiles[$jobB].StartsWith((Join-Path $JobsDir "Agent\$b\")) -and
        !$peerState.AgentFiles.ContainsKey($jobB) -and $peerState.AgentFiles.ContainsKey($remoteJob)) 'switching views cannot redirect a receipt'
    $resultB=Invoke-FixtureRemote read_result @{device=$b;job=$jobB}
    $pageB=Invoke-FixtureRemote read_result @{device=$b;job=$jobB;file=$resultB.files[0].id}
    Verify-Device ($pageB.text -eq 'B,42') 'read result from B only'
    $devices.Remove('local')
    Verify-Denied get_workspace @{target='local'}
    $clientB.Navigate($clientB.Read(-1).Revision,2,0)
    foreach ($i in 0,1,2,3) {$clientB.Navigate($clientB.Read(-1).Revision,$i,0)}
    Invoke-FixtureRemote get_jobs @{device=$b} -ExpectDenied
    Invoke-FixtureRemote get_jobs @{} -ExpectDenied
    $remaining=Invoke-FixtureRemote list_devices @{}
    $stillVisible=Invoke-FixtureRemote get_jobs @{device=$a}
    Verify-Device ($remaining.devices.Count -eq 1 -and $remaining.devices[0].device -eq $a -and
        $stillVisible.jobs[0].id -eq $remoteJob -and !$peerB.AgentFiles.Count) 'revoking B retains A and never grants implicit routing'
    $writer.Dispose()
    $remoteProc.StandardInput.BaseStream.Close()
    if (!$remoteProc.WaitForExit(5000) -or $remoteProc.ExitCode -ne 0) {throw 'MCP shutdown'}
    $audit=Get-Content "$base\comsol-export\logs\software\*.jsonl" -Encoding UTF8
    if ($audit -match '样本|remote.csv|OK,28|TEMP_devices_|\.mph') {throw 'MCP log disclosure'}
    $calls=@($audit|ForEach-Object {ConvertFrom-Json -InputObject $_}|Where-Object event -eq 'mcp.call')
    Verify-Device ('update_hub' -in $calls.operation -and 'wait_for_job' -in $calls.operation -and $remoteJob -in $calls.job_id -and 'failed' -in $calls.outcome) 'MCP log correlation and rejection'
} finally {
    if ($remoteProc) {
        if (!$remoteProc.HasExited) {$remoteProc.Kill()}
        $remoteProc.Dispose()
    }
    if ($viewA) { $viewA.Dispose() }
    if ($viewB) { $viewB.Dispose() }
    if($worker){$worker.Dispose()}
    if($client){$client.Dispose()}
    if($workerB){$workerB.Dispose()}
    if($clientB){$clientB.Dispose()}
    if($agent.Pipe){$agent.Pipe.Dispose()}
    $ui.Dispose()
    if($pair){$pair.Dispose()}
    if((Split-Path -Parent $base) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and [IO.Path]::GetFileName($base) -match '^TEMP_devices_[0-9a-f]{32}$'){
        Remove-Item -LiteralPath $base -Force -Recurse
    }
}
