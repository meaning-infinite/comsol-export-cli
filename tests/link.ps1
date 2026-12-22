#requires -Version 5.1
$ErrorActionPreference='Stop'
$repo=Split-Path -Parent $PSScriptRoot
$source=[IO.File]::ReadAllText((Join-Path $repo 'driver/TerminalLink.cs'))
$source += [Environment]::NewLine+[IO.File]::ReadAllText((Join-Path $repo 'driver/PairedWorkspace.cs'))
$fixture=@'
namespace ComsolCli {
    using System;
    using System.IO;
    using System.Net;
    using System.Threading;
    public sealed partial class TerminalLink {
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
                a.Choose(a.revision,1);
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
                inbound.LocalFolder=src;inbound.Accepted=true;inbound.Completed=true;
                Wait(a,"ready");
                if(!a.Finish().Accepted||File.ReadAllText(Path.Combine(q.LocalFolder,"光谱.csv"))!="sample")throw new Exception("download data");
                a.Choose(a.revision,1);Wait(a,"saved");Wait(b,"saved");
                a.Choose(a.revision,1);Wait(a,"forget");a.Choose(a.revision,1);
                if(File.Exists(first)||!File.Exists(second))throw new Exception("forget");
            }
        }
    }
}
'@
# Only the local fixture accepts a loopback invitation.
$source=$source.Replace('if(!ValidAddress(ip)||port<1024)','if(!IPAddress.IsLoopback(ip)||port<1024)')
$source=$source.Replace('if(!ValidAddress(next))','if(!IPAddress.IsLoopback(next))')
Add-Type -TypeDefinition ($source+[Environment]::NewLine+$fixture) -ReferencedAssemblies System.dll,System.Core.dll,System.Security.dll,System.Windows.Forms.dll
$root=Join-Path ([IO.Path]::GetTempPath()) ('TEMP_link_'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
    [ComsolCli.TerminalLink]::Test($root)
    'PASS restart without invitation, scoped upload, download, forget, TLS loopback, model, authenticated reconnect, results, decline, path restrictions, disconnect'
} finally {
    if([IO.Path]::GetFileName($root) -match '^TEMP_link_[0-9a-f]{32}$' -and (Split-Path -Parent $root) -eq [IO.Path]::GetTempPath().TrimEnd('\')){
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
