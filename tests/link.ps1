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
            Wait(a,"review");
            if(a.TryReserveUpdate())throw new Exception("install during outgoing confirmation");
            Approve(a,"");
            Wait(b,"receive");
            if(b.TryReserveUpdate())throw new Exception("install during incoming confirmation");
            Approve(b,dst);
            Wait(b,"ready");Wait(a,"ready");
            if(!a.note.Contains("校验")||!b.note.Contains("校验"))throw new Exception("no ACK");
        }
        static TerminalLink FixtureLink(string root,string device,bool first){
            string dir=Directory.CreateDirectory(Path.Combine(root,device)).FullName;
            string name=first?"device.pair":"device-"+Guid.NewGuid().ToString("N")+".pair";
            var link=new TerminalLink(dir,Path.Combine(dir,name),false);
            link.BeginPairing();link.Home();
            if(link.Read(-1).Choices.Length!=2)throw new Exception("pairing must only offer roles");
            return link;
        }
        static TerminalLink Reopen(TerminalLink link){
            if(!link.ReopenRoute||!link.Stopped)throw new Exception("route selection did not stop its own link");
            link.WaitForClose();
            var next=new TerminalLink(link.folder,link.profile,true);
            if(next.Workspace!=link.Workspace||next.Personal!=link.Personal||next.RemoteMask!=link.RemoteMask){
                next.Dispose();
                throw new Exception("pair identity or permissions not available on resume");
            }
            return next;
        }
        static WorkspaceRequest Incoming(TerminalLink link){
            for(int i=0;i<250;i++){
                WorkspaceRequest q=link.Take();
                if(q!=null)return q;
                Thread.Sleep(20);
            }
            throw new Exception("missing request / "+link.stage);
        }
        static WorkspaceRequest Reply(TerminalLink link,bool accepted){
            Wait(link,"ready");
            WorkspaceRequest q=link.Finish();
            if(q==null||q.Accepted!=accepted)throw new Exception("wrong reply / "+link.note);
            return q;
        }
        static void CheckFrame(TerminalLink link,string expected){
            for(int i=0;i<250;i++){
                string value=link.Snapshot();
                if(value==expected)return;
                if(value!="")throw new Exception("snapshot crossed devices");
                Thread.Sleep(20);
            }
            throw new Exception("snapshot timeout / "+link.stage);
        }
        static void RestartOne(ref TerminalLink link,TerminalLink other){
            int before=other.reconnects;
            string id=link.Workspace;
            if(!link.TryReserveUpdate())throw new Exception("idle endpoint not reservable");
            link.Dispose();link.WaitForClose();
            link=new TerminalLink(link.folder,link.profile,true);
            Wait(link,"ready");Wait(other,"ready");
            if(!link.Online||!other.Online||link.Workspace!=id||other.reconnects<=before)
                throw new Exception("restart did not resume pair");
        }
        static void CheckVersion(TerminalLink link,string version){
            for(int i=0;i<250&&link.PeerVersion!=version;i++)Thread.Sleep(20);
            if(link.PeerVersion!=version)throw new Exception("peer version / "+link.stage);
        }
        static void UpdateProtocol(TerminalLink control,TerminalLink worker){
            string supported="{\"HubUpdate\":1,\"HubVersion\":\"v3.2.1\"}";
            string legacy="{\"Protocol\":28,\"Jobs\":[{\"HubUpdate\":1,\"HubVersion\":\"v3.2.1\"}]}";
            var command=new WorkspaceRequest{Action=6,Agent=true};
            control.LocalVersion="v3.2.0";worker.LocalVersion="v3.2.1";
            lock(control.gate)control.agentMask=UpdateHub;
            worker.Publish(legacy);CheckFrame(control,legacy);
            Thread.Sleep(650);
            if(control.PeerVersion!=""||worker.PeerVersion!=""||control.Queue(command))throw new Exception("legacy poll changed");
            foreach(string bad in new[]{"3.2.0","v3","v3.2.0\n","v03.2.1","v3.2.0 + script","v3.2.0/extra"})
                if(ValidVersion(bad))throw new Exception("invalid version accepted");
            worker.Publish(supported);CheckFrame(control,supported);
            CheckVersion(control,"v3.2.1");CheckVersion(worker,"v3.2.0");
            if(control.Queue(new WorkspaceRequest{Action=6})||!control.Queue(command))throw new Exception("update command type");
            if(!Reply(control,false).Result.Contains("未授权")||worker.Take()!=null)throw new Exception("ungranted update dispatched");

            lock(worker.gate){worker.peerMask=0;worker.agentMask=UpdateHub|Submit;worker.UpdateStatus="checking \"latest\"";}
            string restricted=worker.RestrictedFrame();CheckFrame(control,restricted);
            var entries=new System.Web.Script.Serialization.JavaScriptSerializer().DeserializeObject(restricted)
                as System.Collections.Generic.Dictionary<string,object>;
            if(entries.Count!=5||!(bool)entries["Restricted"]||(int)entries["AgentMask"]!=UpdateHub||
               (string)entries["UpdateStatus"]!=worker.UpdateStatus)throw new Exception("restricted disclosure");
            if(!control.Queue(new WorkspaceRequest{Action=6,Agent=true,LocalFile="ignore",Job="ignore",Model="ignore"}))
                throw new Exception("authorized update rejected");
            var q=Incoming(worker);
            if(!q.Agent||q.Action!=6||q.LocalFile!=null||q.Job!=null||q.Model!=null||q.Recipes!=null||
               control.TryReserveUpdate()||worker.TryReserveUpdate())throw new Exception("unsafe update request");
            q.Result="已开始检查";q.Accepted=true;q.Completed=true;
            if(Reply(control,true).Result!=q.Result)throw new Exception("update receipt");
            lock(worker.gate){worker.agentMask=0;}
            string revoked=worker.RestrictedFrame();CheckFrame(control,revoked);
            if(revoked.Contains("UpdateStatus")||revoked.Contains("checking"))throw new Exception("private status after revoke");
            lock(worker.gate){worker.peerMask=7;worker.agentMask=UpdateHub;}
            CheckFrame(control,supported);

            if(!worker.TryReserveUpdate()||!control.Queue(new WorkspaceRequest{Action=6,Agent=true}))
                throw new Exception("reservation fixture");
            if(!Reply(control,false).Result.Contains("安装")||worker.Take()!=null)throw new Exception("busy dispatch");
            if(!control.TryReserveUpdate()||control.Queue(new WorkspaceRequest{Action=3,Job="anything"}))
                throw new Exception("install accepted outbound request");
            worker.Publish(supported+" ");CheckFrame(control,supported+" ");
            worker.CancelUpdate();control.CancelUpdate();
            if(!control.Queue(new WorkspaceRequest{Action=6,Agent=true}))throw new Exception("update cancellation");
            q=Incoming(worker);
            lock(worker.gate)worker.agentMask=0;
            q.Accepted=true;q.Result="ignored";q.Completed=true;
            if(!Reply(control,false).Result.Contains("未授权"))throw new Exception("update grant not rechecked");
            lock(control.gate)control.agentMask=0;
            if(control.Queue(new WorkspaceRequest{Action=6,Agent=true}))throw new Exception("local revoke");
            Console.WriteLine("PASS legacy poll, version exchange, restricted status, two-sided update grants, reservation and cancellation");
        }
        // A controls X and Y while B also controls X. All six endpoints are live.
        static void MultiLink(string root){
            var c=new[]{FixtureLink(root,"A",true),FixtureLink(root,"A",false),FixtureLink(root,"B",true)};
            var w=new[]{FixtureLink(root,"X",true),FixtureLink(root,"Y",true),FixtureLink(root,"X",false)};
            try{
                foreach(var control in c){
                    control.personal=true;
                    control.Start(delegate{control.Host(IPAddress.Loopback);});
                }
                for(int i=0;i<3;i++){
                    Wait(c[i],"invite");
                    if(c[i].TryReserveUpdate())throw new Exception("install during pairing");
                    var worker=w[i];string code=c[i].invitation;
                    worker.Start(delegate{worker.Join(code);});
                }
                for(int i=0;i<3;i++){Wait(w[i],"ready");Wait(c[i],"ready");}
                if(w[0].PairRoot==w[2].PairRoot||c[0].Workspace==c[1].Workspace)throw new Exception("shared identity");

                // Revoke only B's write permission. Reopen the two X routes while
                // their original campus ports remain bound on this same machine.
                w[2].Choose(w[2].revision,1);w[2].Choose(w[2].revision,1);
                w[2].Navigate(w[2].revision,0,1);
                if(w[2].Allows(4,false)||!w[0].Allows(4,false))throw new Exception("wrong per-pair grant");
                foreach(int i in new[]{0,2}){
                    lock(w[i].gate)w[i].SelectReceiver(IPAddress.Loopback);
                    w[i]=Reopen(w[i]);
                }
                foreach(int i in new[]{0,2}){
                    Wait(w[i],"vpnListen");
                    var ep=w[i].reverse;
                    if(ep.Port<1024||!ep.Equals(w[i].listener.LocalEndpoint))throw new Exception("unbound reverse port");
                    using(var saved=new TerminalLink(w[i].folder,w[i].profile,false)){
                        saved.LoadRoute();
                        if(!ep.Equals(saved.reverse))throw new Exception("reverse port not saved");
                    }
                    lock(c[i].gate)c[i].UseRoute(ep,"",null);
                    c[i]=Reopen(c[i]);
                }
                if(w[0].reverse.Equals(w[2].reverse)||w[1].reverse!=null)throw new Exception("route collision");
                for(int i=0;i<3;i++){
                    Wait(c[i],"ready");Wait(w[i],"ready");
                    w[i].Publish("worker-"+i);
                }
                for(int i=0;i<3;i++)CheckFrame(c[i],"worker-"+i);

                // Keep requests outstanding simultaneously, reply in a different order.
                string shared=Path.Combine(root,"downloads");
                var requests=new WorkspaceRequest[3];
                for(int i=0;i<3;i++){
                    if(!c[i].Queue(new WorkspaceRequest{Action=3,Job="same",LocalFolder=shared}))throw new Exception("concurrent download");
                }
                for(int i=0;i<3;i++){
                    requests[i]=Incoming(w[i]);
                    if(requests[i].Job!="same")throw new Exception("job id");
                    string output=Directory.CreateDirectory(Path.Combine(w[i].PairRoot,"output","same")).FullName;
                    File.WriteAllText(Path.Combine(output,"same.csv"),"worker-"+i);
                    requests[i].LocalFolder=output;
                }
                foreach(int i in new[]{2,0,1}){requests[i].Accepted=true;requests[i].Completed=true;}
                for(int i=0;i<3;i++){
                    string path=Path.Combine(Reply(c[i],true).LocalFolder,"same.csv");
                    if(File.ReadAllText(path)!="worker-"+i)throw new Exception("wrong result");
                }
                if(!c[2].Queue(new WorkspaceRequest{Action=3,Job="same",LocalFolder=shared}))throw new Exception("cross-scope download");
                var wrong=Incoming(w[2]);
                wrong.LocalFolder=requests[0].LocalFolder;wrong.Accepted=true;wrong.Completed=true;
                Reply(c[2],false);

                // Drop only X/A. Both other peers must still handle file traffic.
                c[0].peer.Client.Shutdown(System.Net.Sockets.SocketShutdown.Both);
                string src=Path.Combine(root,"same.bin");
                File.WriteAllText(src,"isolated");
                foreach(int i in new[]{1,2}){
                    if(!c[i].Queue(new WorkspaceRequest{Action=4,LocalFile=src}))throw new Exception("file queue");
                }
                var allowed=Incoming(w[1]);
                if(allowed.SavedFile!=Path.Combine(w[1].PairRoot,"inbox","same.bin"))throw new Exception("wrong inbox");
                allowed.Completed=true;
                Reply(c[1],true);Reply(c[2],false);
                if(w[2].Take()!=null||Directory.Exists(Path.Combine(w[2].PairRoot,"inbox")))throw new Exception("unauthorized inbox");
                for(int i=0;i<250&&c[0].reconnects==0;i++)Thread.Sleep(20);
                Wait(c[0],"ready");Wait(w[0],"ready");
                for(int i=0;i<3;i++){
                    if(c[i].reconnects!=(i==0?1:0)||w[i].reconnects!=c[i].reconnects)throw new Exception("recovery affected sibling link");
                }
                CheckFrame(c[0],"worker-0");
                // Two uploads to X have the same name. Revoking B's grant while its
                // receipt is pending must remove only the file from B's own inbox.
                w[2].Choose(w[2].revision,1);w[2].Choose(w[2].revision,1);
                w[2].Navigate(w[2].revision,0,1);
                foreach(int i in new[]{0,2}){
                    if(!c[i].Queue(new WorkspaceRequest{Action=4,LocalFile=src}))throw new Exception("parallel uploads");
                }
                var keep=Incoming(w[0]);var revoke=Incoming(w[2]);
                string rejected=revoke.SavedFile;
                if(keep.SavedFile==rejected||!File.Exists(rejected))throw new Exception("inbox collision");
                lock(w[2].gate){w[2].peerMask&=~Submit;w[2].SavePermissions();}
                revoke.Result="已保存到计算端："+rejected;
                revoke.Completed=true;keep.Completed=true;
                if(!Reply(c[2],false).Result.Contains("未授权"))throw new Exception("stale receipt");
                Reply(c[0],true);
                if(File.Exists(rejected)||File.ReadAllText(keep.SavedFile)!="isolated")throw new Exception("cross-device revoke");
                c[2].Choose(c[2].revision,4);Wait(c[2],"saved");Wait(w[2],"saved");
                w[2].Choose(w[2].revision,1);w[2].Choose(w[2].revision,1);
                if(File.Exists(w[2].profile)||File.Exists(w[2].PolicyFile)||File.Exists(w[2].profile+".route")||
                   !File.Exists(w[0].profile+".route")||!File.Exists(c[2].profile))throw new Exception("wrong pairing removed");
                for(int i=0;i<2;i++){w[i].Publish("still-"+i);CheckFrame(c[i],"still-"+i);}
                UpdateProtocol(c[0],w[0]);
                for(int i=0;i<2;i++){
                    RestartOne(ref w[i],c[i]);
                    if(c[i].PeerVersion!="")throw new Exception("stale version after worker reboot");
                    w[i].Publish("restarted-"+i);CheckFrame(c[i],"restarted-"+i);
                    RestartOne(ref c[i],w[i]);
                    CheckFrame(c[i],"restarted-"+i);
                }
                Console.WriteLine("PASS direct and reverse restart of either endpoint");
                Console.WriteLine("PASS 2 controllers x 2 workers, 3 simultaneous TLS links, direct and reverse routes, same-name downloads, permission isolation, reconnect and forget");
            }catch{
                foreach(var links in new[]{c,w})foreach(var link in links)
                    Console.WriteLine(link.stage+" / "+link.status+" / "+link.note);
                throw;
            }finally{
                foreach(var links in new[]{c,w})foreach(var link in links)link.Dispose();
                foreach(var links in new[]{c,w})foreach(var link in links)link.WaitForClose();
            }
        }
        public static void Test(string root){
            MultiLink(Path.Combine(root,"multi"));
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
