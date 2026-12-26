// Loaded on first use by the TUI. No background service, shell commands or firewall changes.
namespace ComsolCli {
    using System;
    using System.Collections.Generic;
    using System.IO;
    using System.Net;
    using System.Net.NetworkInformation;
    using System.Net.Security;
    using System.Net.Sockets;
    using System.Security.Authentication;
    using System.Security.Cryptography;
    using System.Security.Cryptography.X509Certificates;
    using System.Text;
    using System.Threading;
    using System.Windows.Forms;

    public sealed class LinkScreen {
        public int Revision, Focus;
        public string Status, Note, Stage;
        public string[] Choices, Items;
        public int Percent;
        public bool Active;
    }

    public sealed partial class TerminalLink : IDisposable {
        const string Signature="CTUI27.";
        public const int MaxFileBytes=64*1024*1024;
        const int MaxBytes=MaxFileBytes, MaxCount=1024;
        static readonly UTF8Encoding Utf8=new UTF8Encoding(false,true);
        readonly object gate=new object();
        readonly List<IPAddress> addresses=new List<IPAddress>();
        readonly string folder;
        volatile bool stopped, leaving;
        bool updateReserved,serving;
        // Admission, not the socket, is paused. Heartbeats and reconnection stay live.
        public bool TryReserveUpdate(){
            lock(gate){
                if(stopped||updateReserved||serving||request!=null||incoming!=null||finished!=null||source!="")return false;
                switch(stage){
                    case "busy":case "closing":case "review":case "receive":
                    case "invite":case "grant":case "forget":return false;
                }
                updateReserved=true;
                return true;
            }
        }
        public void CancelUpdate(){lock(gate)updateReserved=false;}
        int reconnects;
        string connectionId;
        readonly System.Diagnostics.Stopwatch latencyWindow=new System.Diagnostics.Stopwatch();
        readonly List<double> latencySamples=new List<double>();
        void LogLink(string name,string outcome,Exception error,params object[] fields){
            SoftwareLog.Network(name,connectionId,personal,reverse!=null,outcome,error,fields);
        }
        void LogLatency(){
            if(latencySamples.Count==0)return;
            latencySamples.Sort();
            int n=latencySamples.Count;
            LogLink("link.rtt","ok",null,"samples",n,"window_ms",latencyWindow.ElapsedMilliseconds,
                "p50_ms",latencySamples[(n-1)/2],"p95_ms",latencySamples[(int)Math.Ceiling(n*.95)-1],
                "max_ms",latencySamples[n-1]);
            latencySamples.Clear();latencyWindow.Restart();
        }
        void LogRequest(WorkspaceRequest q,double ms){
            LogLink("workspace.request",q.Accepted?"ok":"rejected",null,
                "operation",q.Action==6?"update_hub":q.Action==3?"download":q.Action==2?"upload_submit":q.Action==1?"submit":q.Action==4?"send_file":"receive_file",
                "agent",q.Agent,"job_id",q.Job,"duration_ms",Math.Round(ms,3));
        }
        bool personal;
        TcpClient peer;
        TcpListener listener;
        Thread thread;
        string invitation="", copied="", stage="", answer="", source="", destination="";
        string[] choices=new string[0], items=new string[0];
        string status="", note="";
        int revision, percent=-1, focus=-1;
        public TerminalLink(string models) {
            folder=models;
            StartPage();
        }
        LinkScreen backgroundWait;
        void KeepWaiting(){
            if(stage=="waiting"||stage=="vpnListen")
                backgroundWait=new LinkScreen{Stage=stage,Status=status,Note=note,Choices=choices};
        }
        void Display(string mode,string title,string detail,params string[] options) {
            lock(gate) {
                if(stopped)return;
                if(backgroundWait!=null&&(mode=="waiting"||mode=="vpnListen")){
                    backgroundWait=new LinkScreen{Stage=mode,Status=title,Note=detail,Choices=options};
                    return;
                }
                if(mode=="ready"||mode=="saved"||mode=="error")backgroundWait=null;
                stage=mode;status=title;note=detail;choices=options;focus=-1;
                if(mode!="review"&&mode!="receive") items=new string[0];
                percent=-1;revision++;
            }
        }
        public LinkScreen Read(int old) {
            lock(gate) {
                if(old==revision)return null;
                return new LinkScreen{Stage=stage,Revision=revision,Focus=focus,Status=status,Note=note,Choices=choices,Items=items,Percent=percent,
                    Active=thread!=null&&stage!="error"&&stage!="closed"&&stage!="saved"&&stage!="forget"};
            }
        }
        static bool ValidAddress(IPAddress ip) {
            byte[] b=ip.GetAddressBytes();
            return b.Length==4&&b[0]!=0&&b[0]!=127&&b[0]<224&&!(b[0]==169&&b[1]==254)&&!(b[0]==198&&(b[1]==18||b[1]==19));
        }
        void Interfaces() {
            addresses.Clear();
            var names=new List<string>();
            foreach(var card in NetworkInterface.GetAllNetworkInterfaces()) {
                if(card.OperationalStatus!=OperationalStatus.Up||card.NetworkInterfaceType==NetworkInterfaceType.Loopback)continue;
                foreach(var a in card.GetIPProperties().UnicastAddresses) {
                    if(!ValidAddress(a.Address)||addresses.Contains(a.Address))continue;
                    addresses.Add(a.Address);names.Add(a.Address+"   "+Clean(card.Name));
                }
            }
            if(names.Count==0)throw new IOException();
            Display("address","本机作为控制端 · 选择接收连接的网卡",paired?"选择新地址，保留原配对。":"只监听选中的地址，邀请有效期 3 分钟。",names.ToArray());
        }
        static string Clean(string s) {
            var b=new StringBuilder();
            foreach(char c in s)if(!Char.IsControl(c)&&Char.GetUnicodeCategory(c)!=System.Globalization.UnicodeCategory.Format)b.Append(c);
            return b.ToString();
        }
        void Start(ThreadStart work) {
            thread=new Thread(delegate(){
                connectionId=Guid.NewGuid().ToString("N");
                LogLink("link.start","ok",null);
                try{work();}
                catch(Exception ex){
                    if(!stopped)LogLink("link.error","failed",ex);
                    string why=ex is TimeoutException?"等待超时，请重新配对。":
                      ex is InvalidDataException?"邀请或传输数据无效。":
                      ex is AuthenticationException||ex is CryptographicException?"系统未能完成加密验证。":
                      ex is SocketException?"连接未建立，请核对校园网和系统访问权限。":
                      "连接中断或文件不可用，请重新配对。";
                    if(paired&&reverse!=null&&ex is SocketException&&!personal)Saved("接收地址或端口不可用。请在网络线路重新选择计算端网卡。");
                    else if(paired)Saved(ex is SocketException&&personal?"接收地址不可用。按 F4 更换本机接收地址。":"无法连接，请检查网络和已保存的配对。");
                    else Display("error","配对未完成",why,"返回");
                } finally {CloseNetwork();}
            });
            thread.IsBackground=true;thread.Start();
        }
        // UI commands are local only. A response always belongs to one specific screen.
        public void Choose(int rev,int index) {
            lock(gate) {
                if(stopped||updateReserved||rev!=revision||index<0||index>=choices.Length)return;
                try {
                    if(stage=="ready"){
                        if(personal && index==0)return;
                        int pos=index-(personal?1:0);
                        if(pos==1){Permissions();return;}
                        if(pos==2){RoutePage();return;}
                        if(pos==3){leaving=true;Display("closing","正在断开","等待对端结束本次会话。","立即关闭");return;}
                        index=0;
                    }
                    if(stage=="vpnListen"&&index==0){CopyRoute();return;}
                    if((stage=="waiting"&&index==1)||(stage=="vpnListen"&&index==2)){
                        KeepWaiting();RoutePage();return;
                    }
                    if(stage=="browse"){StepBrowser(index,false);return;}
                    if(stage=="policy"){ChangePermission(index);return;}
                    if(stage=="routes"||stage=="routeAddress"){RouteChoice(index);return;}
                    if(stage=="start"&&index==2||stage=="saved"&&index==3){Permissions();return;}
                    if(stage=="saved"&&index==4){RoutePage();return;}
                    if(stage=="saved"){
                        if(index==0)ConnectSaved();
                        else if(index==1)Display("forget","取消配对","仅在本机删除授权，下次连接需要重新配对。","保留配对","确认删除");
                        else if(personal)Interfaces();
                        else PasteCampus();
                        return;
                    }
                    if(stage=="forget"){
                        if(index==0){Saved("配对已保留");return;}
                        File.Delete(profile);paired=false;Dispose();
                        File.Delete(profile+".route");File.Delete(PolicyFile);return;
                    }
                    if(stage=="grant"){
                        if(index==0){Dispose();return;}
                        StartPair();return;
                    }
                    if(stage=="start"&&index==0){Interfaces();return;}
                    if(stage=="start"){
                        string code=Clipboard.GetText().Trim();
                        if(!code.StartsWith(Signature,StringComparison.Ordinal)||code.Length>240){note="剪贴板没有邀请。先在另一台电脑点「复制邀请」。";revision++;return;}
                        pendingInvite=code;
                        Display("grant","本机作为计算端 · 确认授权","对方可在专属目录提交作业和取回结果。Agent 默认关闭。","取消","授权并连接");return;
                    }
                    if(stage=="address"){
                        IPAddress ip=addresses[index];
                        if(paired){
                            ReplaceAddress(ip);
                            CopySetting(ip.ToString(),"已复制。请在计算端按 F4 粘贴控制端新地址。");
                            UseRoute(null,"",null);return;
                        }
                        personal=true;
                        Display("busy","正在生成邀请","正在准备配对。","取消");
                        Start(delegate{Host(ip);});return;
                    }
                    if(stage=="newAddress"&&index==1){UseRoute(null,"",null);return;}
                    if((stage=="invite"||stage=="newAddress")&&index==0){
                        var data=new DataObject();
                        data.SetText(invitation,TextDataFormat.UnicodeText);
                        data.SetData("ExcludeClipboardContentFromMonitorProcessing",false,new MemoryStream(new byte[4]));
                        Clipboard.SetDataObject(data,true,3,60);copied=invitation;
                        note=stage=="invite"?"在另一台电脑按 F3，选「本机作为计算端」。":"到计算端点「粘贴新地址」。";
                        revision++;return;
                    }
                    if(stage=="ready"&&index==0){
                        if(personal)Browse("model",folder,folder);
                        else Browse("result",ExportRoot,ExportRoot);
                        return;
                    }
                    if(stage=="review"||stage=="receive"){
                        if(index==1&&stage=="receive"){
                            destination=personal?OutputRoot:Path.Combine(PairRoot,"models");
                            Directory.CreateDirectory(destination);Batch.Local(destination);
                        }
                        answer=index==1?"yes":"no";
                        Display("busy","正在处理","请保持连接。","断开连接");
                        Monitor.PulseAll(gate);return;
                    }
                    Dispose();
                } catch(Exception) {
                    note=stage=="start"?"先从另一台电脑复制邀请。":"操作未完成，请检查剪贴板或本机目录。";revision++;
                }
            }
        }
        string pendingInvite="";
        void StartPair(){
            string code=pendingInvite;pendingInvite="";
            Display("busy","计算端 · 正在验证邀请","请保持控制端开启","取消");
            Start(delegate{Join(code);});
        }
        public bool Stopped {get{return stopped;}}
        public void ClearCopy(){
            lock(gate) {
                if(copied.Length==0||(stage=="invite"||stage=="newAddress"||stage=="vpnListen"||stage=="routes")&&!stopped)return;
                try{if(Clipboard.GetText()==copied)Clipboard.Clear();}catch(Exception){}
                copied="";
            }
        }
        void CloseNetwork(){
            if(listener!=null)try{listener.Stop();}catch(Exception){}
            if(peer!=null)try{peer.Close();}catch(Exception){}
        }
        public void Dispose(){
            lock(gate){stopped=true;Monitor.PulseAll(gate);}
            online=false;CloseNetwork();ClearCopy();
        }
        public void WaitForClose(){
            var active=thread;
            if(active!=null&&active!=Thread.CurrentThread&&active.IsAlive)active.Join(500);
        }
        static byte[] RandomBytes(int count){
            byte[] a=new byte[count];using(var r=RandomNumberGenerator.Create())r.GetBytes(a);return a;
        }
        static byte[] Hash(byte[] a){using(var h=SHA256.Create())return h.ComputeHash(a);}
        static bool Same(byte[] a,byte[] b){
            if(a.Length!=b.Length)return false;
            int diff=0;for(int i=0;i<a.Length;i++)diff|=a[i]^b[i];return diff==0;
        }
        static byte[] ReadBytes(BinaryReader r,int count){
            byte[] a=r.ReadBytes(count);if(a.Length!=count)throw new EndOfStreamException();return a;
        }
        const int IdleTimeout=8000,TransferTimeout=240000;
        bool OpenListener(IPEndPoint endpoint){
            // An updating listener can still be releasing its exact port. Never
            // change the saved endpoint or weaken the exclusive bind on retry.
            for(int attempt=0;!stopped;attempt++){
                lock(gate){
                    if(stopped)return false;
                    var candidate=new TcpListener(endpoint);
                    candidate.ExclusiveAddressUse=true;
                    try{
                        candidate.Start(2);
                        listener=candidate;
                        return true;
                    }catch(SocketException ex){
                        candidate.Stop();
                        if(endpoint.Port==0||attempt>=5||(ex.SocketErrorCode!=SocketError.AddressAlreadyInUse&&
                           ex.SocketErrorCode!=SocketError.AccessDenied))throw;
                    }
                }
                Thread.Sleep(100<<Math.Min(3,attempt));
            }
            return false;
        }
        void WaitBeforeRetry(int attempt){
            int delay=Math.Min(150,10<<Math.Min(4,attempt));
            for(int i=0;i<delay&&!stopped;i++)Thread.Sleep(100);
        }
        static void Configure(TcpClient c){
            c.NoDelay=true;c.SendTimeout=c.ReceiveTimeout=12000;
            // Long file approval waits still need TCP to notice a vanished peer.
            try{
                byte[] keep=new byte[12];
                Buffer.BlockCopy(BitConverter.GetBytes(1),0,keep,0,4);
                Buffer.BlockCopy(BitConverter.GetBytes(5000),0,keep,4,4);
                Buffer.BlockCopy(BitConverter.GetBytes(1000),0,keep,8,4);
                c.Client.IOControl(IOControlCode.KeepAliveValues,keep,null);
            }catch(SocketException){}catch(NotSupportedException){}
        }
        sealed class Batch {
            public readonly List<string> Names=new List<string>();
            public readonly List<int> Sizes=new List<int>();
            readonly HashSet<string> seen=new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            public int Size,Skipped,Visited;
            public byte[] Data, Digest;
            public void Add(string name,int size,bool model){
                if(name.Length==0||name.Length>240||name!=Clean(name)||name.IndexOf('\\')>=0||
                   size<0||size>MaxBytes-Size||Names.Count>=MaxCount||!seen.Add(name))throw new InvalidDataException();
                string[] parts=name.Split('/');
                if(parts.Length>12)throw new InvalidDataException();
                foreach(string part in parts){
                    if(part.Length==0||part.StartsWith(".")||part.EndsWith(".")||part!=part.Trim()||
                       part.IndexOfAny(Path.GetInvalidFileNameChars())>=0||
                       System.Text.RegularExpressions.Regex.IsMatch(part.Split('.')[0].TrimEnd().ToUpperInvariant(),
                       @"^(CON|NUL|AUX|PRN|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9¹²³])$"))throw new InvalidDataException();
                }
                if(model?(parts.Length!=1||size==0||Names.Count>0||!name.EndsWith(".mph",StringComparison.OrdinalIgnoreCase)):!Result(name))
                    throw new InvalidDataException();
                Names.Add(name);Sizes.Add(size);Size+=size;
            }
            static bool Result(string name){
                switch(Path.GetExtension(name).ToLowerInvariant()){
                    case ".csv":case ".tsv":case ".txt":case ".png":case ".jpg":case ".jpeg":
                    case ".pdf":case ".md":case ".dat":case ".log":return true;
                }
                return false;
            }
            void Collect(string dir,string prefix,int level){
                if(level>12)throw new InvalidDataException();
                foreach(string path in Directory.EnumerateFileSystemEntries(dir)){
                    if(++Visited>8192)throw new InvalidDataException();
                    var attr=File.GetAttributes(path);
                    string name=Path.GetFileName(path);
                    if((attr&(FileAttributes.ReparsePoint|FileAttributes.Hidden|FileAttributes.System))!=0||
                       name.StartsWith(".")||name.StartsWith("TEMP_",StringComparison.OrdinalIgnoreCase)){Skipped++;continue;}
                    if((attr&FileAttributes.Directory)!=0)Collect(path,prefix+name+"/",level+1);
                    else if(Result(name))Add(prefix+name,checked((int)new FileInfo(path).Length),false);
                    else Skipped++;
                }
            }
            public static void Local(string path){
                if(!Path.IsPathRooted(path)||path.StartsWith(@"\\")||new DriveInfo(Path.GetPathRoot(path)).DriveType==DriveType.Network)
                    throw new InvalidDataException();
                for(string p=path;p!=null;p=Path.GetDirectoryName(p))
                    if((File.GetAttributes(p)&FileAttributes.ReparsePoint)!=0)throw new InvalidDataException();
            }
            public static Batch Load(string path,bool model){
                Local(path);
                var b=new Batch();
                if(model)b.Add(Path.GetFileName(path),checked((int)new FileInfo(path).Length),true);
                else b.Collect(path,"",1);
                if(b.Names.Count==0)throw new InvalidDataException();
                b.Data=new byte[b.Size];
                int pos=0;
                for(int i=0;i<b.Names.Count;i++){
                    string file=model?path:Path.Combine(path,b.Names[i]);
                    Local(file);
                    using(var f=File.OpenRead(file)){
                        int end=pos+b.Sizes[i];
                        while(pos<end){int n=f.Read(b.Data,pos,end-pos);if(n==0)throw new EndOfStreamException();pos+=n;}
                        if(f.ReadByte()!=-1)throw new InvalidDataException();
                    }
                }
                b.Digest=Hash(b.Data);return b;
            }
            public string Save(string parent,bool model){
                if(!Same(Hash(Data),Digest))throw new InvalidDataException();
                Local(parent);
                string id=Guid.NewGuid().ToString("N");
                string temp=Path.Combine(parent,"TEMP_"+id);
                string final=Path.Combine(parent,(model?"模型_":"结果_")+DateTime.Now.ToString("yyyyMMdd_HHmmss_")+id.Substring(0,8));
                if(Directory.Exists(temp)||File.Exists(temp))throw new IOException();
                Directory.CreateDirectory(temp);
                try{
                    int pos=0;
                    for(int i=0;i<Names.Count;i++){
                        string p=Path.GetFullPath(Path.Combine(temp,Names[i]));
                        if(!p.StartsWith(temp+Path.DirectorySeparatorChar,StringComparison.OrdinalIgnoreCase))throw new InvalidDataException();
                        string dir=Path.GetDirectoryName(p);
                        Directory.CreateDirectory(dir);Local(dir);
                        using(var f=new FileStream(p,FileMode.CreateNew,FileAccess.Write,FileShare.None))f.Write(Data,pos,Sizes[i]);
                        pos+=Sizes[i];
                    }
                    for(int i=0;;i++){
                        try{Directory.Move(temp,final);break;}
                        catch(IOException){if(i>=4)throw;Thread.Sleep(100*(i+1));}
                    }
                    return Path.GetFileName(final);
                }catch{try{Directory.Delete(temp,true);}catch(IOException){}throw;}
            }
        }
        string Role { get{return personal?"控制端":"计算端";} }
        void Ready(string msg){
            if(personal)Display("ready","控制端    "+RouteName,msg,"进入远程工作区","单独发送模型","Agent 权限","网络线路","断开连接");
            else Display("ready","计算端    "+RouteName,msg,"发送结果文件夹","访问范围与 Agent 权限","网络线路","断开连接");
        }
        bool Confirm(Batch b,bool incoming){
            var watch=System.Diagnostics.Stopwatch.StartNew();
            bool accepted=false;
            try{accepted=ConfirmFiles(b,incoming);return accepted;}
            finally{
                LogLink("transfer.confirm",accepted?"ok":"declined",null,
                    "direction",incoming?"receive":"send","duration_ms",watch.ElapsedMilliseconds);
            }
        }
        bool ConfirmFiles(Batch b,bool incoming){
            lock(gate){
                if(updateReserved)return false;
                answer=destination="";items=b.Names.ToArray();
                Display(incoming?"receive":"review",Role+(incoming?"  /  收到文件":"  /  确认发送"),
                    items.Length+" 个文件  ·  "+b.Size+" B"+(b.Skipped>0?"  ·  跳过 "+b.Skipped+" 项":""),
                    incoming?"拒绝接收":"取消发送",incoming?(personal?"接收到 output":"接收到配对工作区"):"确认发送");
                DateTime end=DateTime.UtcNow.AddMinutes(3);
                while(answer==""&&!stopped){
                    if(DateTime.UtcNow>end)throw new TimeoutException();
                    Monitor.Wait(gate,500);
                }
                if(stopped)throw new IOException();
                return answer=="yes";
            }
        }
        string SaveBatch(Batch b,string parent,bool model){
            var clock=System.Diagnostics.Stopwatch.StartNew();
            Exception failure=null;
            try{return b.Save(parent,model);}
            catch(Exception ex){failure=ex;throw;}
            finally{
                LogLink("transfer.save",failure==null?"ok":"failed",failure,"kind",model?"model":"results",
                    "bytes",b.Size,"duration_ms",Math.Round(clock.Elapsed.TotalMilliseconds,3));
            }
        }
        void Payload(Stream s,Batch b,bool tx){
            Display("busy",Role+(tx?"  /  正在发送":"  /  正在接收"),b.Names.Count+" 个文件","断开连接");
            int pos=0;
            var watch=System.Diagnostics.Stopwatch.StartNew();
            Exception failure=null;
            try{
                if(!tx)b.Data=new byte[b.Size];
                while(pos<b.Size){
                    int n=Math.Min(65536,b.Size-pos);
                    if(tx)s.Write(b.Data,pos,n);
                    else {n=s.Read(b.Data,pos,n);if(n<=0)throw new EndOfStreamException();}
                    pos+=n;
                    lock(gate){
                        int p=(int)(99L*pos/b.Size);
                        if(p==percent)continue;
                        percent=p;revision++;
                        double speed=pos/Math.Max(.001,watch.Elapsed.TotalSeconds);
                        note=String.Format("{0}  ·  {1:F2} / {2:F2} MB  ·  {3:F2} MB/s  ·  剩余 {4:0} s",
                            tx?"发送":"接收",pos/1e6,b.Size/1e6,speed/1e6,Math.Ceiling((b.Size-pos)/speed));
                    }
                }
            }catch(Exception ex){failure=ex;throw;}
            finally{
                double ms=Math.Max(.001,watch.Elapsed.TotalMilliseconds);
                LogLink("transfer.payload",failure==null?"ok":"failed",failure,
                    "direction",tx?"send":"receive","kind",tx==personal?"model":"results",
                    "files",b.Names.Count,"expected_bytes",b.Size,"bytes",pos,
                    "duration_ms",Math.Round(ms,3),"bytes_per_second",Math.Round(pos*1000.0/ms,2));
            }
        }
        void SendBatch(BinaryReader r,BinaryWriter w){
            string path;
            lock(gate){path=source;source="";}
            if(leaving){w.Write(-1);throw new SessionEnded();}
            if(path==""){w.Write(0);return;}
            Batch b;
            try{b=Batch.Load(path,personal);}
            catch(Exception){Ready("请检查文件类型、目录与大小，最多 64 MiB、1024 个文件。");w.Write(0);return;}
            if(!Confirm(b,false)){Ready("已取消发送");w.Write(0);return;}
            Display("busy",Role+"  /  等待对方确认","请在对端核对清单。","断开连接");
            w.Write(b.Names.Count);
            for(int i=0;i<b.Names.Count;i++){
                byte[] name=Utf8.GetBytes(b.Names[i]);w.Write(name.Length);w.Write(name);w.Write(b.Sizes[i]);
            }
            w.Write(b.Digest);
            if(r.ReadByte()!=1){LogLink("transfer.receipt","declined",null);Ready("对方已拒绝接收");return;}
            Payload(w.BaseStream,b,true);
            bool saved=r.ReadByte()==1;
            LogLink("transfer.receipt",saved?"ok":"failed",null);
            Ready(saved?"对方已校验并保存  ·  "+b.Names.Count+" 个文件":"对方未能保存文件");
        }
        void ReceiveBatch(BinaryReader r,BinaryWriter w){
            int n=r.ReadInt32();
            if(n==-1)throw new SessionEnded();
            if(n==0)return;
            if(n<0||n>MaxCount)throw new InvalidDataException();
            Batch b=new Batch();
            for(int i=0;i<n;i++){
                int size=r.ReadInt32();if(size<1||size>960)throw new InvalidDataException();
                b.Add(Utf8.GetString(ReadBytes(r,size)),r.ReadInt32(),!personal);
            }
            b.Digest=ReadBytes(r,32);
            if((!personal&&!Allows(2,false))||!Confirm(b,true)){w.Write((byte)0);Ready("已拒绝接收");return;}
            w.Write((byte)1);Payload(r.BaseStream,b,false);
            string saved;
            try{saved=SaveBatch(b,destination,!personal);}
            catch(Exception){w.Write((byte)0);Ready("校验或保存失败，请核对接收目录。");return;}
            w.Write((byte)1);Ready("校验通过  ·  "+saved);
        }
        sealed class SessionEnded : Exception {}
        bool RunSession(SslStream stream){
            var uptime=System.Diagnostics.Stopwatch.StartNew();
            latencyWindow.Restart();
            LogLink("link.connected","ok",null,"reconnects",reconnects);
            try{online=true;Loop(stream);}
            catch(SessionEnded){if(paired)Saved("连接已断开");else Display("closed","已断开","本次会话已结束。","返回");}
            catch(Exception ex){
                if(!(ex is IOException||ex is SocketException))throw;
                if(stopped)return false;
                online=false;Latency="";
                if(leaving){Saved("连接已断开");return false;}
                LogLink("link.interrupted","failed",ex,"reconnects",reconnects);
                // Count authenticated sessions for diagnostics only. Restarts of
                // the other process must never exhaust a lifetime retry budget.
                reconnects++;
                Display("waiting",Role+" · 已掉线","自动重连中。未确认的作业请先查进度。","停止连接","网络线路");
                return true;
            }
            finally{
                online=false;ResetExchange();LogLatency();
                LogLink("link.closed","ok",null,"duration_ms",uptime.ElapsedMilliseconds);
            }
            return false;
        }
        void Loop(SslStream stream){
            stream.ReadTimeout=TransferTimeout;stream.WriteTimeout=30000;
            var r=new BinaryReader(stream);var w=new BinaryWriter(stream);
            Ready(reconnects==0?(personal?"进入远程工作区，选好模型后按 Enter 提交。":"本机运行作业。远程只能使用配对工作区。"):"已重连，请核对进度后再提交。");
            while(!stopped){
                if(personal)ClientExchange(r,w);else ServerExchange(r,w);
                if(personal){SendBatch(r,w);ReceiveBatch(r,w);Thread.Sleep(300);}
                else{ReceiveBatch(r,w);SendBatch(r,w);}
            }
        }
    }
}
