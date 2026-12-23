#requires -Version 5.1
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
$source=[IO.File]::ReadAllText((Join-Path $repo 'driver/TerminalLink.cs'))
$source += [Environment]::NewLine+[IO.File]::ReadAllText((Join-Path $repo 'driver/PairedWorkspace.cs'))
foreach ($name in 'LinkAccess.cs','LinkRoutes.cs','SoftwareLog.cs') {
    $source += [Environment]::NewLine+[IO.File]::ReadAllText((Join-Path $repo "driver/$name"))
}
$fixture=@'
namespace ComsolCli {
    using System;
    using System.IO;
    using System.Net;
    using System.Threading;
    public sealed partial class TerminalLink {
        static volatile bool silence;
        static void Wait(TerminalLink link,string mode){
            for(int i=0;i<220;i++){
                lock(link.gate){
                    if(link.stage==mode)return;
                    if(link.stage=="error")throw new Exception(link.note);
                }
                Thread.Sleep(50);
            }
            throw new Exception("Timeout: "+mode+" / "+link.stage);
        }
        static void Approve(TerminalLink link,string path){
            lock(link.gate){link.destination=path;link.answer="yes";Monitor.PulseAll(link.gate);}
        }
        static void Transfer(TerminalLink a,TerminalLink b,string src,string dst){
            lock(a.gate)a.source=src;
            Wait(a,"review");Approve(a,"");
            Wait(b,"receive");Approve(b,dst);
            Wait(b,"ready");Wait(a,"ready");
            if(!a.note.Contains("校验")||!b.note.Contains("校验"))throw new Exception("no ACK");
        }
        public static void Test(string root){
            foreach(string bad in new[]{"../x.csv","test.exe","C:/fake.csv","x.mph","NUL.txt","a\\b.csv","x.csv:ext"}){
                try{new Batch().Add(bad,1,false);throw new Exception("invalid path");}
                catch(InvalidDataException){}
            }
            string model=Path.Combine(root,"测试.mph");
            byte[] sample=RandomBytes(2200000);
            File.WriteAllBytes(model,sample);
            string src=Directory.CreateDirectory(Path.Combine(root,"结果")).FullName;
            File.WriteAllText(Path.Combine(src,"光谱.csv"),"sample");
            File.WriteAllText(Path.Combine(src,"ignore.exe"),"sample");
            string first=Path.Combine(root,"a.pair"), second=Path.Combine(root,"b.pair");
            using(var a=new TerminalLink(root,first,false))using(var b=new TerminalLink(root,second,false)){
                a.personal=true;
                a.Start(delegate{a.Host(IPAddress.Loopback);});
                Wait(a,"invite");
                string code=a.invitation;
                b.Start(delegate{b.Join(code);});
                Wait(b,"ready");Wait(a,"ready");
                Transfer(a,b,model,root);
                a.peer.Client.Shutdown(System.Net.Sockets.SocketShutdown.Both);
                for(int i=0;i<100&&a.reconnects==0;i++)Thread.Sleep(50);
                Wait(a,"ready");Wait(b,"ready");
                if(a.reconnects!=1||b.reconnects!=1)throw new Exception("session recovery");
                Transfer(b,a,src,root);
                var dirs=Directory.GetDirectories(root,"模型_*");
                if(dirs.Length!=1||!Same(sample,File.ReadAllBytes(Path.Combine(dirs[0],"测试.mph"))))throw new Exception("model mismatch");
                dirs=Directory.GetDirectories(root,"结果_*");
                if(dirs.Length!=1||Directory.GetFiles(dirs[0]).Length!=1||File.ReadAllText(Path.Combine(dirs[0],"光谱.csv"))!="sample")throw new Exception("results mismatch");
                lock(a.gate)a.source=model;
                Wait(a,"review");Approve(a,"");Wait(b,"receive");b.Choose(b.revision,0);Wait(a,"ready");
                if(Directory.GetDirectories(root,"模型_*").Length!=1)throw new Exception("decline");
                a.Choose(a.revision,4);
                Wait(a,"saved");Wait(b,"saved");
                a.thread.Join(3000);b.thread.Join(3000);
            }
            using(var a=new TerminalLink(root,first,false))using(var b=new TerminalLink(root,second,false)){
                if(!a.Personal||b.Personal)throw new Exception("role");
                a.ReplaceAddress(IPAddress.Loopback);
                b.ReplaceAddress(IPAddress.Loopback);
            }
            using(var a=new TerminalLink(root,first,true))using(var b=new TerminalLink(root,second,true)){
                Wait(a,"ready");Wait(b,"ready");
                if(!a.Paired||!b.Paired||!a.Online||!b.Online||!a.Personal||b.Personal)throw new Exception("restore");
                b.Publish("snapshot");
                var q=new WorkspaceRequest{Action=2,Mode=1,Group=-1,LocalFile=model,Recipes=new string[0]};
                if(!a.Queue(q))throw new Exception("queue");
                WorkspaceRequest inbound=null;
                for(int i=0;i<200&&inbound==null;i++){Thread.Sleep(40);inbound=b.Take();}
                if(inbound==null||inbound.Action!=2||!Same(sample,File.ReadAllBytes(Path.Combine(root,"workspaces",b.Workspace,"models",inbound.Model,"测试.mph"))))throw new Exception("upload");
                inbound.Accepted=true;inbound.Completed=true;
                Wait(a,"ready");
                if(!a.Finish().Accepted)throw new Exception("reply");
                q=new WorkspaceRequest{Action=3,Job="mock",LocalFolder=Path.Combine(root,"download")};
                if(!a.Queue(q))throw new Exception("download");
                inbound=null;
                for(int i=0;i<200&&inbound==null;i++){Thread.Sleep(40);inbound=b.Take();}
                if(inbound==null||inbound.Job!="mock")throw new Exception("result id");
                string output=Directory.CreateDirectory(Path.Combine(b.PairRoot,"output","allowed")).FullName;
                File.Copy(Path.Combine(src,"光谱.csv"),Path.Combine(output,"光谱.csv"));
                inbound.LocalFolder=output;inbound.Accepted=true;inbound.Completed=true;
                Wait(a,"ready");
                if(!a.Finish().Accepted||File.ReadAllText(Path.Combine(q.LocalFolder,"光谱.csv"))!="sample")throw new Exception("download data");
                a.Choose(a.revision,4);Wait(a,"saved");Wait(b,"saved");
                a.thread.Join(3000);b.thread.Join(3000);
            }
            var probe=new System.Net.Sockets.TcpListener(IPAddress.Loopback,0);
            probe.Start();var ep=(IPEndPoint)probe.LocalEndpoint;probe.Stop();
            using(var a=new TerminalLink(root,first,false))using(var b=new TerminalLink(root,second,false)){
                if(!ep.Equals(ParseRoute(RoutePrefix+ep))||ParseRoute(RoutePrefix+"127.1:4444")!=null||
                    ParseRoute(RoutePrefix+"localhost:3000")!=null||ParseRoute(RoutePrefix+"127.0.0.1:80")!=null)
                    throw new Exception("route validation");
                a.SaveRoute(ep,"adapter-for-fixture",IPAddress.Loopback);
                a.LoadRoute();
                if(!IPAddress.Loopback.Equals(a.sourceAddress)||a.networkId!="adapter-for-fixture")
                    throw new Exception("lost source address");
                a.SaveRoute(ep,"");b.SaveRoute(ep,"");
                b.ConfigurePaths(root);
                b.Permissions();
                if(b.Allows(2,true)||b.HasAgent)throw new Exception("Agent default");
                b.Navigate(b.revision,7,0);
                if(!b.Allows(2,true)||b.Allows(3,true))throw new Exception("agent permissions");
                b.Navigate(b.revision,3,0);
                if(b.stage!="browse"||b.pickDir!=root)throw new Exception("embedded output");
                b.Navigate(b.revision,0,1);
                if(b.stage!="policy")throw new Exception("go back");
                b.Navigate(b.revision,5,0);
                b.Navigate(b.revision,1,2);
                string blocked=Directory.CreateDirectory(Path.Combine(b.PairRoot,"output","other")).FullName;
                try{b.PermittedResult(blocked);throw new Exception("unsafe sibling");}catch(InvalidDataException){}
                if(Path.GetFileName(b.PermittedResult(Path.Combine(b.PairRoot,"output","allowed")))!="allowed")throw new Exception("scope");
                b.Navigate(b.revision,4,0);
                if(!b.choices[1].StartsWith("测试.mph")||b.choices[1].Contains("模型_"))throw new Exception("unreadable label");
                b.Navigate(b.revision,1,0);
                if(b.stage!="policy"||b.Read(-1).Focus!=4)throw new Exception("one click model scope");
                if(b.Allows(2,false)||b.ModelAllowed("nonexistent"))throw new Exception("model scope");
                b.Navigate(b.revision,4,0);
                if(b.Read(-1).Focus!=1||!b.choices[1].Contains("当前"))throw new Exception("scope focus");
                b.Navigate(b.revision,0,0);
                b.Navigate(b.revision,5,0);
                b.Navigate(b.revision,1,0);
                b.Navigate(b.revision,0,1);
                if(b.Read(-1).Focus!=1||b.stage!="browse")throw new Exception("folder focus");
                b.Navigate(b.revision,0,1);
                a.ConfigurePaths(root);
                a.Permissions();a.Navigate(a.revision,1,0);
            }
            using(var a=new TerminalLink(root,first,false))using(var b=new TerminalLink(root,second,false)){
                b.ConnectSaved();Wait(b,"vpnListen");
                b.Navigate(b.revision,0,4);Wait(b,"routes");
                if(b.Stopped||b.listener==null)throw new Exception("F4 stopped listener");
                b.Navigate(b.revision,0,1);Wait(b,"vpnListen");
                a.ConnectSaved();
                Wait(a,"ready");Wait(b,"ready");
                if(!a.HasAgent||b.HasAgent||!b.Allows(2,true))throw new Exception("policy restore");
                a.Navigate(a.revision,3,0);
                if(a.stage!="routes"||a.Stopped||!a.Online)throw new Exception("opening routes disconnected");
                if(a.routeActions.IndexOf("campus")!=0||a.routeActions.IndexOf("adapter")<0)throw new Exception("route shortcuts");
                if(ProxyEntry(ep.Address,true)!=ep.Address+"/32"||ProxyEntry(ep.Address,false)!="IP-CIDR,"+ep.Address+"/32,DIRECT,no-resolve")
                    throw new Exception("proxy entry");
                a.Navigate(a.revision,a.routeActions.IndexOf("adapter"),0);
                if(a.stage!="routeAddress"||!ep.Equals(a.proposed))throw new Exception("reuse stored peer");
                a.Navigate(a.revision,0,1);
                if(a.stage!="routes")throw new Exception("back to routes");
                a.Navigate(a.revision,0,1);
                Wait(a,"ready");
                b.Navigate(b.revision,1,0);Wait(b,"policy");
                var req=new WorkspaceRequest{Action=3,Agent=true,Job="denied"};
                if(!a.Queue(req))throw new Exception("queue download");
                Wait(a,"ready");
                if(a.Finish().Accepted||b.Take()!=null)throw new Exception("agent denial");
                if(b.stage!="policy")throw new Exception("request closed settings");
                b.Navigate(b.revision,0,1);Wait(b,"ready");
                req=new WorkspaceRequest{Action=1,Mode=1,Agent=true,Model="fake",Recipes=new string[0]};
                if(!a.Queue(req))throw new Exception("queue agent");
                WorkspaceRequest received=null;
                for(int i=0;i<200&&received==null;i++){Thread.Sleep(40);received=b.Take();}
                if(received==null||!received.Agent)throw new Exception("agent submit");
                received.Job="fixture";received.Accepted=true;received.Completed=true;Wait(a,"ready");
                if(!a.Finish().Accepted)throw new Exception("accepted agent");
                a.Choose(a.revision,4);Wait(a,"saved");Wait(b,"saved");
                a.thread.Join(3000);b.thread.Join(3000);
                b.ConnectSaved();Wait(b,"vpnListen");a.ConnectSaved();
                Wait(a,"ready");Wait(b,"ready");Thread.Sleep(950);
                if(!a.Online||!b.Online||a.leaving)throw new Exception("reconnect after manual disconnect");
                a.Choose(a.revision,4);Wait(a,"saved");Wait(b,"saved");
                a.thread.Join(3000);b.thread.Join(3000);
                b.Navigate(b.revision,0,4);a.Navigate(a.revision,0,4);
                Wait(b,"routes");Wait(a,"routes");
                a.Navigate(a.revision,0,0);b.Navigate(b.revision,0,0);
                Wait(a,"ready");Wait(b,"ready");
                if(File.Exists(first+".route")||File.Exists(second+".route"))throw new Exception("direct route not restored");
                var watch=System.Diagnostics.Stopwatch.StartNew();
                silence=true;
                try{
                    while(b.Online&&watch.ElapsedMilliseconds<11500)Thread.Sleep(50);
                    if(b.Online||b.stage=="ready")throw new Exception("stale connected status");
                    Console.WriteLine("PASS idle disconnect in "+watch.ElapsedMilliseconds+" ms");
                }finally{silence=false;}
                for(int k=0;k<260&&(!b.Online||!a.Online||a.reconnects<1);k++)Thread.Sleep(50);
                Wait(a,"ready");Wait(b,"ready");
                a.Choose(a.revision,4);Wait(a,"saved");Wait(b,"saved");
                a.Choose(a.revision,1);Wait(a,"forget");a.Choose(a.revision,1);
                if(File.Exists(first)||!File.Exists(second))throw new Exception("forget");
            }
        }
    }
}
'@
# Simulate a silent peer without closing the socket or changing any Windows network settings.
$source=$source.Replace('if(personal)ClientExchange(r,w);else ServerExchange(r,w);','if(personal){while(silence&&!stopped)Thread.Sleep(50);ClientExchange(r,w);}else ServerExchange(r,w);')
# Only the local fixture accepts a loopback invitation.
$source=$source.Replace('return a.Length==4&&','return IPAddress.IsLoopback(ip)||a.Length==4&&')
$source=$source.Replace('if(!ValidAddress(ip)||port<1024)','if(!IPAddress.IsLoopback(ip)||port<1024)')
$source=$source.Replace('if(!ValidAddress(next))','if(!IPAddress.IsLoopback(next))')
Add-Type -TypeDefinition ($source+[Environment]::NewLine+$fixture) -ReferencedAssemblies System.dll,System.Core.dll,System.Security.dll,System.Windows.Forms.dll,System.Web.Extensions.dll
$root=Join-Path ([IO.Path]::GetTempPath()) ('TEMP_link_'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
    $env:HTTP_PROXY='http://127.0.0.1:1'
    $env:HTTPS_PROXY=$env:ALL_PROXY=$env:HTTP_PROXY
    $log=Join-Path $root 'software'
    [ComsolCli.SoftwareLog]::Start($log,'tui','test')
    try { [ComsolCli.TerminalLink]::Test($root) } finally { [ComsolCli.SoftwareLog]::Stop() }
    $lines=Get-Content "$log\*.jsonl" -Encoding UTF8
    if ($lines -match 'CTUI27|CTUI-NET|127\.0\.0\.1|\.mph|\.csv|TEMP_link_') {throw 'log disclosure'}
    $events=@($lines | ForEach-Object { ConvertFrom-Json -InputObject $_ })
    foreach ($kind in 'link.connected','link.rtt','link.interrupted','transfer.payload','workspace.request','process.stop'){
        if ($kind -notin $events.event) {throw "missing event $kind"}
    }
    $samples=@($events | Where-Object event -eq 'link.rtt')
    if (@($samples|Where-Object {$_.samples -lt 1 -or $_.p95_ms -lt $_.p50_ms -or $_.max_ms -lt $_.p95_ms}).Count){throw 'invalid RTT'}
    $payload=@($events|Where-Object {$_.event -eq 'transfer.payload' -and $_.outcome -eq 'ok'})
    foreach($direction in 'send','receive'){
        if(!@($payload|Where-Object {$_.direction -eq $direction -and $_.bytes -gt 0 -and $_.bytes_per_second -gt 0 -and $_.expected_bytes -eq $_.bytes}).Count){throw "bad transfer $direction"}
    }
    "PASS $($events.Count) structured events, RTT and $($payload.Count) payload metrics, no private fields"
    'PASS route reuse, manual reconnect, proxy environment, browser focus, Agent permissions, restart without invitation, scoped upload, download, forget, TLS loopback, model, authenticated reconnect, results, decline, path restrictions, disconnect'
} finally {
    if([IO.Path]::GetFileName($root) -match '^TEMP_link_[0-9a-f]{32}$' -and (Split-Path -Parent $root) -eq [IO.Path]::GetTempPath().TrimEnd('\')){
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
