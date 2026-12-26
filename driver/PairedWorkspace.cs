// Windows CurrentUser protection. Only the established peer is saved, never the invitation.
namespace ComsolCli {
    using System;
    using System.IO;
    using System.Net;
    using System.Net.Sockets;
    using System.Net.Security;
    using System.Security.Cryptography;
    using System.Security.Cryptography.X509Certificates;
    using System.Security.Authentication;
    using System.Threading;

    public sealed partial class TerminalLink {
        readonly string profile;
        volatile bool paired, online;
        string workspace="";
        public bool Online { get {return online;} }
        public string Latency {get;private set;}
        public bool Personal { get {return personal;} }
        public bool Paired { get {return paired;} }
        public string Workspace { get {return workspace;} }
        public TerminalLink(string models,string file,bool resume) : this(models) {
            profile=file;
            if(!File.Exists(file))return;
            paired=true;
            // The device list must know the role and permissions before any worker runs.
            try {
                byte[] data=ReadProfile();
                try{
                    using(var r=new BinaryReader(new MemoryStream(data))){
                        workspace=new Guid(ReadBytes(r,16)).ToString("N");personal=r.ReadBoolean();
                    }
                }finally{Array.Clear(data,0,data.Length);}
                LoadPermissions();
                if(resume)ConnectSaved();else Saved("配对已保留");
            }catch(Exception){Saved("配对信息无法读取，请取消配对并重新连接。");}
        }
        byte[] ReadProfile(){
            if(new FileInfo(profile).Length>65536)throw new InvalidDataException();
            return ProtectedData.Unprotect(File.ReadAllBytes(profile),Purpose,DataProtectionScope.CurrentUser);
        }
        void Saved(string message){
            Display("saved",Role+" · 已配对",message,"重新连接","取消配对",personal?"更换直连网卡":"粘贴新地址",personal?"Agent 权限":"访问范围与 Agent 权限","网络线路");
        }
        void ReplaceAddress(IPAddress next){
            if(!ValidAddress(next))throw new InvalidDataException();
            byte[] data=ProtectedData.Unprotect(File.ReadAllBytes(profile),Purpose,DataProtectionScope.CurrentUser);
            string tmp=profile+".tmp-"+Guid.NewGuid().ToString("N");
            try{
                using(var mem=new MemoryStream(data))
                using(var r=new BinaryReader(mem)){
                    if(new Guid(ReadBytes(r,16)).ToString("N")!=workspace||r.ReadBoolean()!=personal)
                        throw new InvalidDataException();
                    mem.Write(next.GetAddressBytes(),0,4);
                }
                File.WriteAllBytes(tmp,ProtectedData.Protect(data,Purpose,DataProtectionScope.CurrentUser));
                // Keep the old profile intact if a scanner holds either file.
                for(int attempt=0;;attempt++){
                    try{File.Replace(tmp,profile,null);break;}
                    catch(IOException ex){
                        int code=ex.HResult&65535;
                        if((code!=32&&code!=33)||attempt==6)throw;
                        Thread.Sleep(20<<attempt);
                    }
                }
            }finally{Array.Clear(data,0,data.Length);if(File.Exists(tmp))File.Delete(tmp);}
            if(personal){
                invitation=next.ToString();
                Display("newAddress","控制端 · 地址已更新","在计算端粘贴新地址，无需重新配对。","复制新地址","重新连接");
            }else Saved("地址已更新，原配对已保留。");
        }
        static readonly byte[] Purpose=Utf8.GetBytes("COMSOL TUI paired workspace 1");
        void SavePair(IPEndPoint endpoint,byte[] pin,byte[] secret,byte[] pfx){
            if(String.IsNullOrEmpty(profile))return;
            lock(gate){
                if(stopped)throw new IOException();
                var id=Guid.NewGuid();
                byte[] encrypted;
                using(var mem=new MemoryStream())
                using(var w=new BinaryWriter(mem)){
                    w.Write(id.ToByteArray());w.Write(personal);w.Write(endpoint.Address.GetAddressBytes());
                    w.Write((ushort)endpoint.Port);w.Write(pin);w.Write(secret);w.Write(pfx.Length);w.Write(pfx);
                    try{encrypted=ProtectedData.Protect(mem.ToArray(),Purpose,DataProtectionScope.CurrentUser);}
                    finally{Array.Clear(mem.GetBuffer(),0,(int)mem.Length);}
                }
                string temp=profile+".tmp-"+Guid.NewGuid().ToString("N");
                try {
                    File.WriteAllBytes(temp,encrypted);
                    File.Move(temp,profile);
                }finally{if(File.Exists(temp))File.Delete(temp);}
                workspace=id.ToString("N");paired=true;LoadPermissions();
            }
        }
        void ConnectSaved(){
            if(thread!=null && thread.IsAlive)return;
            leaving=false;reconnects=0;Latency="";
            Display("waiting","连接中","正在恢复已配对的设备","停止连接");
            Start(delegate{
                byte[] plain=ReadProfile();
                byte[] pin,secret,pfx;IPEndPoint ep;
                try{
                    using(var r=new BinaryReader(new MemoryStream(plain))){
                        if(new Guid(ReadBytes(r,16)).ToString("N")!=workspace||r.ReadBoolean()!=personal)
                            throw new InvalidDataException();
                        var ip=new IPAddress(ReadBytes(r,4));int port=r.ReadUInt16();
                        if(!ValidAddress(ip)||port<1024)throw new InvalidDataException();
                        ep=new IPEndPoint(ip,port);pin=ReadBytes(r,32);secret=ReadBytes(r,32);
                        int len=r.ReadInt32();
                        if(len<0||len>60000||personal!=(len>0))throw new InvalidDataException();
                        pfx=ReadBytes(r,len);
                    }
                }finally{Array.Clear(plain,0,plain.Length);}
                try {
                    lock(gate){
                        if(stopped)return;
                        LoadPermissions();LoadRoute();
                    }
                    if(personal){
                        using(var cert=new X509Certificate2(pfx,(string)null,X509KeyStorageFlags.UserKeySet)){
                            if(!Same(pin,Hash(cert.RawData)))throw new AuthenticationException();
                            if(reverse!=null)ReverseConnect(cert,secret);else Listen(ep,cert,pfx,secret,true);
                        }
                    }else if(reverse!=null)ReverseListen(pin,secret);else Dial(ep,pin,secret,true);
                }finally{Array.Clear(pfx,0,pfx.Length);Array.Clear(secret,0,secret.Length);}
            });
        }
        void Host(IPAddress ip){
            using(RSA key=RSA.Create()){
                key.KeySize=2048;
                var request=new CertificateRequest("CN=ctui.invalid",key,HashAlgorithmName.SHA256,RSASignaturePadding.Pkcs1);
                using(var generated=request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-2),DateTimeOffset.UtcNow.AddYears(5))){
                    byte[] pfx=generated.Export(X509ContentType.Pfx);
                    try{
                        using(var cert=new X509Certificate2(pfx,(string)null,X509KeyStorageFlags.UserKeySet))
                            Listen(new IPEndPoint(ip,0),cert,pfx,RandomBytes(32),false);
                    }finally{Array.Clear(pfx,0,pfx.Length);}
                }
            }
        }
        void Listen(IPEndPoint bind,X509Certificate2 cert,byte[] pfx,byte[] secret,bool known){
            if(!OpenListener(bind))return;
            var ep=(IPEndPoint)listener.LocalEndpoint;
            byte[] pin=Hash(cert.RawData);
            if(!known){
                using(var stream=new MemoryStream())
                using(var w=new BinaryWriter(stream)){
                    w.Write(ep.Address.GetAddressBytes());w.Write((ushort)ep.Port);w.Write(pin);w.Write(secret);
                    invitation=Signature+Convert.ToBase64String(stream.ToArray());
                }
                Display("invite","本机作为控制端 · 等待配对","复制邀请后，在另一台电脑按 F3，选「本机作为计算端」。","复制邀请","取消");
            }else Display("waiting","控制端 · 等待计算端","正在等待计算端自动接入。仅在地址更换后需要按 F4 更新线路。","停止连接","网络线路");
            DateTime until=DateTime.UtcNow.AddMinutes(3);
            int failures=0;
            while(!stopped){
                if(failures>=8)throw new AuthenticationException();
                if(known&&reconnects>0)Display("waiting","控制端 · 已掉线","正在等待计算端重新接入。","停止连接","网络线路");
                while(!stopped&&!listener.Pending()){
                    if(!known&&DateTime.UtcNow>until)throw new TimeoutException();
                    Thread.Sleep(150);
                }
                if(stopped)return;
                using(peer=listener.AcceptTcpClient()){
                    Configure(peer);
                    using(var tls=new SslStream(peer.GetStream(),false)){
                        failures++;
                        try{
                            tls.AuthenticateAsServer(cert,false,SslProtocols.Tls12,false);
                            if(!Same(ReadBytes(new BinaryReader(tls),32),secret))continue;
                            if(known){tls.WriteByte(1);tls.Write(secret,0,secret.Length);}
                        }catch(IOException){continue;}catch(AuthenticationException){continue;}
                        failures=0;
                        invitation="";
                        if(!known){
                            secret=RandomBytes(32);
                            tls.WriteByte(1);tls.Write(secret,0,secret.Length);
                            if(tls.ReadByte()!=1)throw new AuthenticationException();
                            SavePair(ep,pin,secret,pfx);known=true;
                            tls.WriteByte(1);
                        }
                        if(!RunSession(tls))return;
                    }
                }
            }
        }
        void Join(string code){
            byte[] data;
            try{data=Convert.FromBase64String(code.Substring(Signature.Length));}catch(FormatException){throw new InvalidDataException();}
            if(data.Length!=70)throw new InvalidDataException();
            using(var r=new BinaryReader(new MemoryStream(data))){
                var ip=new IPAddress(ReadBytes(r,4));int port=r.ReadUInt16();
                if(!ValidAddress(ip)||port<1024)throw new InvalidDataException();
                Dial(new IPEndPoint(ip,port),ReadBytes(r,32),ReadBytes(r,32),false);
            }
        }
        void Dial(IPEndPoint ep,byte[] pin,byte[] secret,bool known){
            int retry=0;
            while(!stopped){
                try{
                    using(peer=new TcpClient(AddressFamily.InterNetwork)){
                        if(stopped)return;
                        var ar=peer.BeginConnect(ep.Address,ep.Port,null,null);
                        using(var done=ar.AsyncWaitHandle){
                            if(!done.WaitOne(30000))throw new TimeoutException();
                            peer.EndConnect(ar);
                        }
                        Configure(peer);
                        using(var tls=new SslStream(peer.GetStream(),false,delegate(object o,X509Certificate cert,X509Chain chain,SslPolicyErrors errors){
                            return cert!=null&&Same(pin,Hash(cert.GetRawCertData()));
                        })){
                            tls.AuthenticateAsClient("ctui.invalid",null,SslProtocols.Tls12,false);
                            tls.Write(secret,0,secret.Length);
                            if(new BinaryReader(tls).ReadByte()!=1)throw new AuthenticationException();
                            byte[] next=ReadBytes(new BinaryReader(tls),32);
                            if(!known){
                                secret=next;
                                SavePair(ep,pin,secret,new byte[0]);
                                tls.WriteByte(1);
                                if(tls.ReadByte()!=1)throw new AuthenticationException();
                                known=true;
                            }else if(!Same(secret,next))throw new AuthenticationException();
                            retry=0;
                            if(!RunSession(tls))return;
                        }
                    }
                }catch(SocketException){if(!known)throw;}
                catch(IOException){if(!known)throw;}
                catch(TimeoutException){if(!known)throw;}
                Display("waiting","计算端 · 等待控制端","正在自动重连。仅在控制端地址更换后需要按 F4 更新线路。","停止连接","网络线路");
                WaitBeforeRetry(retry++);
            }
        }
    }
}
namespace ComsolCli {
    using System;
    using System.Collections.Generic;
    using System.IO;
    using System.Threading;
    using System.Web.Script.Serialization;

    // No commands, scripts, credentials or local paths are interpreted from a peer.
    public sealed class WorkspaceRequest {
        public int Action,Mode,Group;
        public string Model,Job,LocalFile,LocalFolder,FileName,SavedFile;
        public string[] Recipes;
        public volatile bool Completed;
        public bool Accepted,Agent;
        public string Result="";
    }
    public sealed partial class TerminalLink {
        WorkspaceRequest request, incoming, finished;
        const int UpdateWire=4,VersionWire=5;
        string localVersion="",peerVersion="",announcedVersion="",updateStatus="";
        bool peerUpdates;
        public string LocalVersion{
            get{lock(gate)return localVersion;}
            set{lock(gate)localVersion=ValidVersion(value)?value:"";}
        }
        public string PeerVersion{get{lock(gate)return peerVersion;}}
        public string UpdateStatus{
            get{lock(gate)return updateStatus;}
            set{lock(gate)updateStatus=value??"";}
        }
        static bool ValidVersion(string value){
            return !String.IsNullOrEmpty(value)&&value.Length<=24&&
                System.Text.RegularExpressions.Regex.IsMatch(value,@"\Av(?:0|[1-9][0-9]{0,5})(?:\.(?:0|[1-9][0-9]{0,5})){2}\z");
        }
        // Legacy peers never receive new opcodes. A nested key or a version string
        // inside a job label does not constitute a capability announcement.
        void ReadCapabilities(string frame){
            peerUpdates=false;peerVersion="";
            if(!frame.Contains("\"HubVersion\""))return;
            try{
                var data=new JavaScriptSerializer().DeserializeObject(frame) as Dictionary<string,object>;
                object version,cap;
                if(data!=null&&data.TryGetValue("HubVersion",out version)&&ValidVersion(version as string)){
                    peerVersion=(string)version;
                    peerUpdates=data.TryGetValue("HubUpdate",out cap)&&Object.Equals(cap,1);
                }
            }catch(ArgumentException){}catch(InvalidOperationException){}
        }
        string RestrictedFrame(){
            if(localVersion=="")return "{\"Restricted\":true}";
            var frame=new Dictionary<string,object>{{"Restricted",true},{"HubVersion",localVersion},
                {"HubUpdate",1},{"AgentMask",agentMask&UpdateHub}};
            if(Allows(6,true))frame["UpdateStatus"]=updateStatus;
            return new JavaScriptSerializer().Serialize(frame);
        }
        string published="", received="", lastSent="";
        public void Publish(string value){lock(gate)published=value;}
        long receivedAt;
        public string Snapshot(){long tick;return Snapshot(out tick);}
        public string Snapshot(out long tick){
            lock(gate){tick=receivedAt;var v=received;received="";return v;}
        }
        public WorkspaceRequest Take(){lock(gate){var q=incoming;incoming=null;return q;}}
        public WorkspaceRequest Finish(){lock(gate){var q=finished;finished=null;return q;}}
        public bool Queue(WorkspaceRequest q){
            lock(gate){
                if(updateReserved||!online||!personal||stage!="ready"||request!=null||finished!=null||source!="")return false;
                if(q==null||q.Action<1||q.Action>6||q.Action==6&&(!q.Agent||!peerUpdates||!Allows(6,true)))return false;
                request=q;
                string title=q.Action==6?"请求更新计算端":q.Action==3?"取回结果":q.Action==4?"发送文件":q.Action==5?"接收文件":"提交作业";
                Display("busy",title,"目标 · 远程计算端","断开连接");
                return true;
            }
        }
        void ResetExchange(){
            lock(gate){
                incoming=null;lastSent=received=answer=source=destination="";
                serving=peerUpdates=false;peerVersion=announcedVersion="";
                if(request!=null){request.Accepted=false;request.Result="连接中断，请核对远程进度。";finished=request;request=null;}
            }
        }
        static void PutText(BinaryWriter w,string value){
            byte[] bytes=Utf8.GetBytes(value??"");
            if(bytes.Length>1048576)throw new InvalidDataException();
            w.Write(bytes.Length);w.Write(bytes);
        }
        static string GetText(BinaryReader r,int limit){
            int n=r.ReadInt32();if(n<0||n>limit)throw new InvalidDataException();
            return Utf8.GetString(ReadBytes(r,n));
        }
        static bool ValidFileName(string name){
            if(String.IsNullOrEmpty(name)||name=="."||name==".."||name.Length>240)return false;
            if(name.IndexOfAny(Path.GetInvalidFileNameChars())>=0)return false;
            if(name[name.Length-1]==' '||name[name.Length-1]=='.')return false;
            return String.Equals(Path.GetFileName(name),name,StringComparison.Ordinal);
        }
        // Temporary manual transfers stream single files. Never overwrite an existing file.
        static FileStream CreateIncomingFile(string folder,string name,out string path){
            path=null;
            if(!ValidFileName(name))throw new InvalidDataException("Invalid incoming filename");
            string root=Path.GetFullPath(folder);
            Directory.CreateDirectory(root);
            Batch.Local(root);
            string stem=Path.GetFileNameWithoutExtension(name),extension=Path.GetExtension(name);
            for(int i=1;i<10000;i++){
                string candidate=i==1?name:stem+" ("+i+")"+extension;
                string full=Path.Combine(root,candidate);
                try{
                    var stream=new FileStream(full,FileMode.CreateNew,FileAccess.Write,FileShare.None,262144,FileOptions.SequentialScan);
                    path=full;
                    return stream;
                }catch(IOException){
                    if(!File.Exists(full))throw;
                }
            }
            throw new IOException("too many files with the same name");
        }
        static string SizeLabel(long bytes){
            if(bytes>=1073741824L)return (bytes/1073741824.0).ToString("F2")+" GB";
            if(bytes>=1048576L)return (bytes/1048576.0).ToString("F2")+" MB";
            if(bytes>=1024L)return (bytes/1024.0).ToString("F1")+" KB";
            return bytes+" B";
        }
        void BeginFileProgress(bool tx,string name,long total){
            Display("busy",Role+(tx?"  /  正在发送文件":"  /  正在接收文件"),name+"  ·  "+SizeLabel(total),"断开连接");
            lock(gate){
                if(stopped)return;
                percent=total==0?100:0;
                note=(tx?"发送  ":"接收  ")+name+"  ·  0 B / "+SizeLabel(total);
                revision++;
            }
        }
        void UpdateFileProgress(bool tx,string name,long pos,long total,System.Diagnostics.Stopwatch watch,int pct){
            double seconds=Math.Max(.001,watch.Elapsed.TotalSeconds);
            double speed=pos/seconds;
            long remain=total>pos&&speed>0?(long)Math.Ceiling((total-pos)/speed):0;
            lock(gate){
                if(stopped)return;
                percent=pct;revision++;
                note=String.Format("{0}  {1}  ·  {2} / {3}  ·  {4}/s  ·  剩余 {5} s",
                    tx?"发送":"接收",name,SizeLabel(pos),SizeLabel(total),SizeLabel((long)speed),remain);
            }
        }
        bool Pump(Stream input,Stream output,long length,bool tx,string name,bool report,out Exception failure){
            if(length<0)throw new InvalidDataException();
            failure=null;
            var watch=System.Diagnostics.Stopwatch.StartNew();
            byte[] buffer=new byte[262144];
            long pos=0;int lastPercent=report?(length==0?100:0):-1;long lastTick=0;
            bool writable=output!=null;
            while(pos<length){
                int want=(int)Math.Min((long)buffer.Length,length-pos);
                int n=input.Read(buffer,0,want);
                if(n<=0)throw new EndOfStreamException();
                if(writable){
                    try{output.Write(buffer,0,n);}
                    catch(Exception ex){
                        if(tx||!(ex is IOException||ex is UnauthorizedAccessException))throw;
                        failure=ex;writable=false;
                        try{output.Dispose();}catch{}
                    }
                }
                pos+=n;
                if(report){
                    int pct=(int)Math.Min(99.0,pos*100.0/length);
                    long now=watch.ElapsedMilliseconds;
                    if(pct!=lastPercent||now-lastTick>=200){
                        UpdateFileProgress(tx,name,pos,length,watch,pct);
                        lastPercent=pct;lastTick=now;
                    }
                }
            }
            if(!tx&&writable){
                try{output.Flush();}
                catch(Exception ex){
                    if(!(ex is IOException||ex is UnauthorizedAccessException))throw;
                    if(failure==null)failure=ex;
                }
            }
            if(report)UpdateFileProgress(tx,name,length,length,watch,100);
            return failure==null;
        }
        void SendFiles(BinaryWriter w,Batch b){
            w.Write(b.Names.Count);
            for(int i=0;i<b.Names.Count;i++){PutText(w,b.Names[i]);w.Write(b.Sizes[i]);}
            w.Write(b.Digest);Payload(w.BaseStream,b,true);
        }
        Batch ReadFiles(BinaryReader r,bool model){
            int count=r.ReadInt32();
            if(count<1||count>MaxCount||model&&count!=1)throw new InvalidDataException();
            Batch b=new Batch();
            for(int i=0;i<count;i++)b.Add(GetText(r,960),r.ReadInt32(),model);
            b.Digest=ReadBytes(r,32);Payload(r.BaseStream,b,false);
            if(!Same(Hash(b.Data),b.Digest))throw new InvalidDataException();
            return b;
        }
        void Complete(WorkspaceRequest q){
            lock(gate){
                finished=q;request=null;
                Ready(q.Result);
            }
        }
        void ClientExchange(BinaryReader r,BinaryWriter w){
            WorkspaceRequest q;
            string announcement="";
            lock(gate){
                q=request;
                if(q==null&&peerUpdates&&localVersion!=announcedVersion)announcement=localVersion;
            }
            Batch data=null;
            FileStream outgoingFile=null;
            string fileName=null;long fileLength=0;
            if(q!=null&&q.Action==2){
                try{data=Batch.Load(q.LocalFile,true);}
                catch(Exception ex){LogLink("transfer.prepare","failed",ex);q.Result="无法读取本机模型，单次上限 64 MiB";Complete(q);q=null;}
            }
            if(q!=null&&q.Action==4){
                try{
                    var info=new FileInfo(q.LocalFile);
                    if(!info.Exists)throw new FileNotFoundException();
                    fileName=info.Name;
                    if(!ValidFileName(fileName))throw new InvalidDataException();
                    outgoingFile=new FileStream(q.LocalFile,FileMode.Open,FileAccess.Read,FileShare.Read,262144,FileOptions.SequentialScan);
                    fileLength=outgoingFile.Length;
                }catch(Exception ex){
                    if(outgoingFile!=null){outgoingFile.Dispose();outgoingFile=null;}
                    LogLink("transfer.prepare","failed",ex);
                    q.Result="无法读取本机文件，请检查文件是否存在及访问权限。";
                    Complete(q);q=null;
                }
            }
            var clock=System.Diagnostics.Stopwatch.StartNew();
            try{
                int wire=q==null?(announcement==""?0:VersionWire):q.Action==6?UpdateWire:q.Action==4?6:q.Action==5?7:q.Action;
                w.Write((byte)(wire+(q!=null&&q.Agent?8:0)));
                if(wire==VersionWire){PutText(w,announcement);announcedVersion=announcement;}
                if(q!=null){
                    if(q.Action==3)PutText(w,q.Job);
                    else if(q.Action==4){PutText(w,fileName);w.Write(fileLength);}
                    else if(q.Action!=5&&q.Action!=6) {
                        w.Write(q.Mode);w.Write(q.Group);w.Write(q.Recipes.Length);
                        foreach(string name in q.Recipes)PutText(w,name);
                        if(q.Action==2)SendFiles(w,data);else PutText(w,q.Model);
                    }
                    if(q.Action==4){
                        BeginFileProgress(true,fileName,fileLength);
                        Exception sendFailure;
                        Pump(outgoingFile,w.BaseStream,fileLength,true,fileName,true,out sendFailure);
                        outgoingFile.Dispose();outgoingFile=null;
                    }
                    q.Accepted=r.ReadBoolean();
                    if(q.Accepted&&q.Action==3){
                        Batch b=ReadFiles(r,false);
                        try{
                            Directory.CreateDirectory(q.LocalFolder);
                            string dir=SaveBatch(b,q.LocalFolder,false);
                            q.LocalFolder=Path.Combine(q.LocalFolder,dir);
                            q.Result="已保存  "+dir+(b.Skipped==0?"":"  ·  跳过 "+b.Skipped+" 项");
                        }catch(Exception){q.Accepted=false;q.Result="无法保存结果，检查接收目录";}
                    }else if(q.Accepted&&q.Action==5){
                        string receivedName=GetText(r,960);
                        if(!ValidFileName(receivedName))throw new InvalidDataException();
                        long receivedLength=r.ReadInt64();
                        if(receivedLength<0)throw new InvalidDataException();
                        FileStream target=null;string receivedPath=null;Exception setupError=null;
                        try{
                            Directory.CreateDirectory(q.LocalFolder);
                            target=CreateIncomingFile(q.LocalFolder,receivedName,out receivedPath);
                        }catch(Exception ex){setupError=ex;}
                        bool saved=false;Exception receiveFailure=null;
                        try{
                            if(target==null){
                                Exception ignored;
                                Pump(r.BaseStream,null,receivedLength,false,receivedName,true,out ignored);
                            }else{
                                BeginFileProgress(false,receivedName,receivedLength);
                                Pump(r.BaseStream,target,receivedLength,false,receivedName,true,out receiveFailure);
                                try{target.Dispose();}catch(Exception ex){if(receiveFailure==null)receiveFailure=ex;}
                                target=null;
                                saved=receiveFailure==null;
                            }
                        }catch(Exception){
                            if(target!=null){try{target.Dispose();}catch{}}
                            if(receivedPath!=null){try{File.Delete(receivedPath);}catch{}}
                            throw;
                        }
                        if(setupError==null&&saved&&receivedPath!=null){
                            q.LocalFolder=receivedPath;q.Result="已保存到本机："+receivedPath;
                        }else{
                            if(receivedPath!=null){try{File.Delete(receivedPath);}catch{}}
                            Exception saveFailure=setupError!=null?setupError:receiveFailure;
                            LogLink("transfer.save","failed",saveFailure);
                            q.Accepted=false;q.Result="无法保存文件，请检查接收目录及可用空间";
                        }
                    }else if(q.Action==6){
                        q.Result=GetText(r,4096);
                    }else if(q.Action==4||q.Action==5){
                        q.Result=GetText(r,4096);
                        if(q.Result.Length==0)q.Result=q.Accepted?(q.Action==4?"已发送到计算端":"未收到文件"):"文件未传输";
                    }else if(q.Accepted){q.Job=GetText(r,128);q.Result="已提交至远程计算端";}
                    else q.Result=q.Action==3?"结果未就绪或超出单次传输范围":"未提交，请检查模型、配方与 CPU 组";
                    LogRequest(q,clock.Elapsed.TotalMilliseconds);
                    Complete(q);
                }
            }finally{
                if(outgoingFile!=null){try{outgoingFile.Dispose();}catch{}}
            }
            // Only the normal idle poll is short. An accepted submission can take longer.
            if(q==null)r.BaseStream.ReadTimeout=IdleTimeout;
            string frame;
            try{frame=GetText(r,1048576);}
            finally{if(q==null)r.BaseStream.ReadTimeout=TransferTimeout;}
            if(q==null){
                Latency=Math.Max(1,clock.ElapsedMilliseconds)+" ms";
                latencySamples.Add(Math.Round(clock.Elapsed.TotalMilliseconds,3));
                if(latencyWindow.ElapsedMilliseconds>=30000)LogLatency();
            }
            if(frame.Length!=0)lock(gate){
                receivedAt=System.Diagnostics.Stopwatch.GetTimestamp();
                ReadCapabilities(frame);
                received=frame;
            }
        }
        static string FileDenied(bool agent){
            return agent?"Agent 不可使用文件传输":"计算端当前未授权此文件操作";
        }
        void ServerExchange(BinaryReader r,BinaryWriter w){
            r.BaseStream.ReadTimeout=IdleTimeout;
            int wire=r.ReadByte();
            r.BaseStream.ReadTimeout=TransferTimeout;
            bool agent=(wire&8)!=0;if(agent)wire-=8;
            if(wire<0||wire>7||wire==VersionWire&&agent||wire==UpdateWire&&!agent)throw new InvalidDataException();
            if(wire==VersionWire){
                string version=GetText(r,24);
                if(!ValidVersion(version))throw new InvalidDataException();
                lock(gate)peerVersion=version;
            }else if(wire!=0){
                int op=wire==UpdateWire?6:wire==6?4:wire==7?5:wire;
                // Refuse new work during installation but drain the legacy request
                // payload, preserving the frame boundary and normal heartbeat.
                bool reserved;
                lock(gate){serving=true;reserved=updateReserved;}
                var clock=System.Diagnostics.Stopwatch.StartNew();
                var q=new WorkspaceRequest{Action=op,Agent=agent};
                FileStream target=null;string incomingPath=null;Exception receiveFailure=null;
                if(op==3)q.Job=GetText(r,128);
                else if(wire==6){
                    q.FileName=GetText(r,960);
                    if(!ValidFileName(q.FileName))throw new InvalidDataException();
                    long size=r.ReadInt64();
                    if(size<0)throw new InvalidDataException();
                    bool allowed=!reserved&&Allows(4,agent);
                    Exception setupError=null;
                    if(allowed){
                        try{target=CreateIncomingFile(Path.Combine(PairRoot,"inbox"),q.FileName,out incomingPath);}
                        catch(Exception ex){setupError=ex;}
                    }
                    bool saved=false;
                    try{
                        if(!allowed){
                            Exception ignored;
                            Pump(r.BaseStream,null,size,false,q.FileName,false,out ignored);
                        }else if(target==null){
                            Exception ignored;
                            Pump(r.BaseStream,null,size,false,q.FileName,true,out ignored);
                        }else{
                            BeginFileProgress(false,q.FileName,size);
                            Pump(r.BaseStream,target,size,false,q.FileName,true,out receiveFailure);
                            try{target.Dispose();}catch(Exception ex){if(receiveFailure==null)receiveFailure=ex;}
                            target=null;
                            saved=receiveFailure==null&&setupError==null;
                        }
                    }catch(Exception){
                        if(target!=null){try{target.Dispose();}catch{}}
                        if(incomingPath!=null){try{File.Delete(incomingPath);}catch{}}
                        throw;
                    }
                    if(!allowed){
                        q.Accepted=false;q.Completed=true;
                        q.Result=FileDenied(agent);
                    }else if(!saved){
                        if(incomingPath!=null){try{File.Delete(incomingPath);}catch{}}
                        LogLink("transfer.save","failed",setupError!=null?setupError:receiveFailure);
                        q.Accepted=false;q.Completed=true;
                        q.Result="计算端保存文件失败，请检查目录及可用空间";
                    }else{q.Accepted=true;q.SavedFile=incomingPath;}
                }else if(wire!=7&&wire!=UpdateWire){
                    q.Mode=r.ReadInt32();q.Group=r.ReadInt32();
                    int count=r.ReadInt32();
                    if(q.Mode<0||q.Mode>2||q.Group< -1||q.Group>65535||count<0||count>32||
                       (q.Mode==1?count!=0:count==0))throw new InvalidDataException();
                    q.Recipes=new string[count];
                    for(int i=0;i<count;i++)q.Recipes[i]=GetText(r,960);
                    if(op==2){
                        var b=ReadFiles(r,true);
                        if(!reserved&&Allows(op,agent)){
                            string dir=Path.Combine(PairRoot,"models");
                            Directory.CreateDirectory(dir);Batch.Local(dir);
                            q.Model=SaveBatch(b,dir,true);
                        }
                    }else q.Model=GetText(r,128);
                }
                var dispatch=System.Diagnostics.Stopwatch.StartNew();
                if(reserved||!Allows(op,agent)||op==1&&!ModelAllowed(q.Model)||wire==6&&!q.Accepted){
                    q.Accepted=false;q.Completed=true;
                    if(reserved)q.Result="计算端正在安装更新，请稍后重试。";
                }
                else lock(gate)incoming=q;
                DateTime limit=DateTime.UtcNow.AddMinutes(2);
                while(!stopped&&!q.Completed){
                    if(DateTime.UtcNow>limit)throw new TimeoutException();
                    Thread.Sleep(30);
                }
                if(stopped)throw new IOException();
                if(!Allows(op,agent)){
                    q.Accepted=false;
                    if(op==6)q.Result="计算端未授权更新。";
                    else if(op>=4)q.Result=FileDenied(agent);
                }
                LogLink("workspace.dispatch",q.Accepted?"ok":"rejected",null,
                    "job_id",q.Job,"duration_ms",dispatch.ElapsedMilliseconds);
                Batch result=null;
                if(wire==6&&!q.Accepted&&incomingPath!=null&&q.SavedFile!=null){
                    try{File.Delete(incomingPath);}catch{}
                    q.SavedFile=null;
                }
                if(op==3&&q.Accepted){
                    try{result=Batch.Load(PermittedResult(q.LocalFolder),false);}catch(Exception ex){LogLink("transfer.prepare","failed",ex);q.Accepted=false;}
                }
                if(wire==6){
                    if(q.Accepted&&String.IsNullOrEmpty(q.Result))q.Result="已保存到计算端。";
                    if(!q.Accepted&&String.IsNullOrEmpty(q.Result))q.Result="计算端未接收文件";
                }
                FileStream outgoing=null;
                if(wire==7){
                    if(q.Accepted){
                        if(String.IsNullOrEmpty(q.LocalFile)||!ValidFileName(q.FileName)){
                            q.Accepted=false;q.Result="计算端未返回有效文件";
                        }else{
                            try{
                                var info=new FileInfo(q.LocalFile);
                                if(!info.Exists)throw new FileNotFoundException();
                                outgoing=new FileStream(q.LocalFile,FileMode.Open,FileAccess.Read,FileShare.Read,262144,FileOptions.SequentialScan);
                            }catch(Exception ex){
                                if(outgoing!=null){outgoing.Dispose();outgoing=null;}
                                LogLink("transfer.prepare","failed",ex);
                                q.Accepted=false;
                                q.Result="计算端无法读取所选文件，请检查文件是否存在及访问权限。";
                            }
                        }
                    }else if(String.IsNullOrEmpty(q.Result))q.Result="计算端未发送文件";
                }
                try{
                    w.Write(q.Accepted);
                    if(op==3){
                        if(result!=null)SendFiles(w,result);
                        else if(q.Accepted)PutText(w,q.Job);
                    }else if(wire==6||wire==UpdateWire)PutText(w,q.Result);
                    else if(wire==7){
                        if(q.Accepted){
                            PutText(w,q.FileName);w.Write(outgoing.Length);
                            BeginFileProgress(true,q.FileName,outgoing.Length);
                            Exception sendFailure;
                            Pump(outgoing,w.BaseStream,outgoing.Length,true,q.FileName,true,out sendFailure);
                            outgoing.Dispose();outgoing=null;
                            q.Result="已发送到控制端。";
                        }else PutText(w,q.Result);
                    }else if(q.Accepted)PutText(w,q.Job);
                    LogRequest(q,clock.Elapsed.TotalMilliseconds);
                    lock(gate){
                        if(stage=="busy"||stage=="ready")
                            Ready(q.Accepted?(op==6?q.Result:op==3?"已回传结果":wire==6?"已接收文件":wire==7?"已发送文件":"已接收作业"):"请求未完成");
                    }
                }finally{
                    if(outgoing!=null){try{outgoing.Dispose();}catch{}}
                }
            }
            string frame;
            lock(gate){
                frame=Allows(0,false)?published:RestrictedFrame();
                if(frame==lastSent)frame="";else lastSent=frame;
            }
            PutText(w,frame);
            lock(gate)serving=false;
        }
    }
}
