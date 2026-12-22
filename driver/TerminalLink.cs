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
        public int Revision;
        public string Status, Note;
        public string[] Choices, Items;
        public int Percent;
        public bool Active;
    }

    public sealed partial class TerminalLink : IDisposable {
        const string Signature="CTUI26.";
        const int MaxBytes=64*1024*1024, MaxCount=1024;
        static readonly UTF8Encoding Utf8=new UTF8Encoding(false,true);
        readonly object gate=new object();
        readonly List<IPAddress> addresses=new List<IPAddress>();
        readonly string folder;
        volatile bool stopped, leaving;
        int reconnects;
        bool personal;
        TcpClient peer;
        TcpListener listener;
        Thread thread;
        string invitation="", copied="", stage="", answer="", source="", destination="";
        string[] choices=new string[0], items=new string[0];
        string status="", note="";
        int revision, percent=-1;
        public TerminalLink(string models) {
            folder=models;
            Display("start","联机  /  直连测试","先在个人电脑生成邀请，再用实验室电脑连接。","个人电脑   ·   生成邀请","实验室电脑   ·   从剪贴板连接");
        }
        void Display(string mode,string title,string detail,params string[] options) {
            lock(gate) {
                if(stopped)return;
                stage=mode;status=title;note=detail;choices=options;
                if(mode!="review"&&mode!="receive") items=new string[0];
                percent=-1;revision++;
            }
        }
        public LinkScreen Read(int old) {
            lock(gate) {
                if(old==revision)return null;
                return new LinkScreen{Revision=revision,Status=status,Note=note,Choices=choices,Items=items,Percent=percent,
                    Active=thread!=null&&stage!="error"&&stage!="closed"};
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
            Display("address","个人电脑  /  选择校园网卡","只监听选中的地址，邀请有效期 3 分钟。",names.ToArray());
        }
        static string Clean(string s) {
            var b=new StringBuilder();
            foreach(char c in s)if(!Char.IsControl(c)&&Char.GetUnicodeCategory(c)!=System.Globalization.UnicodeCategory.Format)b.Append(c);
            return b.ToString();
        }
        void Start(ThreadStart work) {
            thread=new Thread(delegate(){
                try{work();}
                catch(Exception ex){
                    string why=ex is TimeoutException?"等待超时，请重新配对。":
                      ex is InvalidDataException?"邀请或传输数据无效。":
                      ex is AuthenticationException||ex is CryptographicException?"系统未能完成加密验证。":
                      ex is SocketException?"连接未建立，请核对校园网和系统访问权限。":
                      "连接中断或文件不可用，请重新配对。";
                    Display("error","联机已停止",why,"返回联机首页");
                } finally {CloseNetwork();}
            });
            thread.IsBackground=true;thread.Start();
        }
        // UI commands are local only. A response always belongs to one specific screen.
        public void Choose(int rev,int index) {
            lock(gate) {
                if(stopped||rev!=revision||index<0||index>=choices.Length)return;
                try {
                    if(stage=="start"&&index==0){Interfaces();return;}
                    if(stage=="start"){
                        string code=Clipboard.GetText().Trim();
                        if(!code.StartsWith(Signature,StringComparison.Ordinal)||code.Length>240)throw new InvalidDataException();
                        Display("busy","实验室电脑  /  连接中","最多等待 30 秒。","断开连接");
                        Start(delegate{Join(code);});return;
                    }
                    if(stage=="address"){
                        IPAddress ip=addresses[index];personal=true;
                        Display("busy","正在生成邀请","仅本次连接有效。","取消");
                        Start(delegate{Host(ip);});return;
                    }
                    if(stage=="invite"&&index==0){
                        var data=new DataObject();
                        data.SetText(invitation,TextDataFormat.UnicodeText);
                        data.SetData("ExcludeClipboardContentFromMonitorProcessing",false,new MemoryStream(new byte[4]));
                        Clipboard.SetDataObject(data,true,3,60);copied=invitation;
                        note="已复制，请在实验室电脑选择「从剪贴板连接」。";revision++;return;
                    }
                    if(stage=="ready"&&index==0){
                        string path;
                        if(personal){
                            using(var pick=new OpenFileDialog{InitialDirectory=folder,Filter="COMSOL 模型 (*.mph)|*.mph",RestoreDirectory=true,CheckFileExists=true}){
                                if(pick.ShowDialog()!=DialogResult.OK)return;
                                path=pick.FileName;
                            }
                        } else path=Pick("选择要回传的结果文件夹");
                        if(path.Length==0)return;
                        source=path;Display("busy","准备清单","请核对将要发送的文件。","断开连接");return;
                    }
                    if(stage=="review"||stage=="receive"){
                        if(index==1&&stage=="receive"){
                            destination=Pick("选择接收位置。文件将存入新子目录。");
                            if(destination.Length==0)return;
                        }
                        answer=index==1?"yes":"no";
                        Display("busy","正在处理","请保持连接。","断开连接");
                        Monitor.PulseAll(gate);return;
                    }
                    if(stage=="ready"){
                        leaving=true;Display("closing","正在断开","等待对端结束本次会话。","立即关闭");return;
                    }
                    Dispose();
                } catch(Exception) {
                    note=stage=="start"?"请先复制个人电脑生成的完整邀请。":"操作未完成，请检查剪贴板或本机目录。";revision++;
                }
            }
        }
        static string Pick(string text){
            using(var d=new FolderBrowserDialog{Description=text})return d.ShowDialog()==DialogResult.OK?d.SelectedPath:"";
        }
        public bool Stopped {get{return stopped;}}
        public void ClearCopy(){
            lock(gate) {
                if(copied.Length==0||stage=="invite"&&!stopped)return;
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
            CloseNetwork(); ClearCopy();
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
        static void Configure(TcpClient c){
            c.NoDelay=true;c.SendTimeout=c.ReceiveTimeout=12000;
        }
        void Host(IPAddress ip){
            using(RSA key=RSA.Create()){
                key.KeySize=2048;
                var request=new CertificateRequest("CN=ctui.invalid",key,HashAlgorithmName.SHA256,RSASignaturePadding.Pkcs1);
                // Schannel needs a user key container on Windows PowerShell 5.1.
                // Do not install a trusted root or request PersistKeySet.
                using(var generated=request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-2),DateTimeOffset.UtcNow.AddMinutes(10)))
                using(var cert=ImportSessionCertificate(generated)){
                    byte[] secret=RandomBytes(32);
                    listener=new TcpListener(ip,0);
                    listener.ExclusiveAddressUse=true;
                    if(stopped)return;
                    listener.Start(2);
                    var ep=(IPEndPoint)listener.LocalEndpoint;
                    using(var stream=new MemoryStream())
                    using(var w=new BinaryWriter(stream)){
                        w.Write(ip.GetAddressBytes());w.Write((ushort)ep.Port);w.Write(Hash(cert.RawData));w.Write(secret);
                        invitation=Signature+Convert.ToBase64String(stream.ToArray());
                    }
                    Display("invite","个人电脑  /  等待实验室电脑","请通过可信渠道传递邀请。","复制一次性邀请","取消");
                    DateTime until=DateTime.UtcNow.AddMinutes(3);
                    for(int attempt=0;attempt<8&&!stopped;attempt++){
                        while(!stopped&&!listener.Pending()){
                            if(DateTime.UtcNow>until)throw new TimeoutException();
                            Thread.Sleep(100);
                        }
                        if(stopped)return;
                        using(peer=listener.AcceptTcpClient()){
                            Configure(peer);
                            using(var tls=new SslStream(peer.GetStream(),false)){
                                try{
                                    tls.AuthenticateAsServer(cert,false,SslProtocols.Tls12,false);
                                    if(!Same(ReadBytes(new BinaryReader(tls),32),secret))continue;
                                }catch(IOException){continue;}catch(AuthenticationException){continue;}
                                invitation="";
                                if(reconnects==0)secret=RandomBytes(32);
                                tls.WriteByte(1);tls.Write(secret,0,secret.Length);
                                if(!RunSession(tls))return;
                                until=DateTime.UtcNow.AddSeconds(45);
                            }
                        }
                    }
                    throw new AuthenticationException();
                }
            }
        }
        static X509Certificate2 ImportSessionCertificate(X509Certificate2 generated){
            byte[] bytes=generated.Export(X509ContentType.Pfx);
            try{return new X509Certificate2(bytes,(string)null,X509KeyStorageFlags.UserKeySet);}
            finally{Array.Clear(bytes,0,bytes.Length);}
        }
        void Join(string code){
            byte[] data;
            try{data=Convert.FromBase64String(code.Substring(Signature.Length));}catch(FormatException){throw new InvalidDataException();}
            if(data.Length!=70)throw new InvalidDataException();
            using(var r=new BinaryReader(new MemoryStream(data))){
                var ip=new IPAddress(ReadBytes(r,4));int port=r.ReadUInt16();
                if(!ValidAddress(ip)||port<1024)throw new InvalidDataException();
                byte[] pin=ReadBytes(r,32),secret=ReadBytes(r,32);
                do using(peer=new TcpClient(AddressFamily.InterNetwork)){
                    if(stopped)return;
                    var ar=peer.BeginConnect(ip,port,null,null);
                    using(var done=ar.AsyncWaitHandle)if(!done.WaitOne(30000))throw new TimeoutException();
                    peer.EndConnect(ar);Configure(peer);
                    using(var tls=new SslStream(peer.GetStream(),false,delegate(object o,X509Certificate cert,X509Chain chain,SslPolicyErrors errors){
                        return cert!=null && Same(pin,Hash(cert.GetRawCertData()));
                    })){
                        tls.AuthenticateAsClient("ctui.invalid",null,SslProtocols.Tls12,false);
                        tls.Write(secret,0,secret.Length);
                        if(tls.ReadByte()!=1)throw new AuthenticationException();
                        secret=ReadBytes(new BinaryReader(tls),32);
                        if(!RunSession(tls))return;
                        Thread.Sleep(900);
                    }
                }while(!stopped);
            }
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
            static void Local(string path){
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
        string Role { get{return personal?"个人电脑":"实验室电脑";} }
        void Ready(string msg){
            Display("ready",Role+"  /  已连接",msg,personal?"发送模型":"回传结果文件夹","断开连接");
        }
        bool Confirm(Batch b,bool incoming){
            lock(gate){
                answer=destination="";items=b.Names.ToArray();
                Display(incoming?"receive":"review",Role+(incoming?"  /  收到文件":"  /  确认发送"),
                    items.Length+" 个文件  ·  "+b.Size+" B"+(b.Skipped>0?"  ·  跳过 "+b.Skipped+" 项":""),
                    incoming?"拒绝接收":"取消发送",incoming?"选择接收目录":"确认发送");
                DateTime end=DateTime.UtcNow.AddMinutes(3);
                while(answer==""&&!stopped){
                    if(DateTime.UtcNow>end)throw new TimeoutException();
                    Monitor.Wait(gate,500);
                }
                if(stopped)throw new IOException();
                return answer=="yes";
            }
        }
        void Payload(Stream s,Batch b,bool tx){
            Display("busy",Role+(tx?"  /  正在发送":"  /  正在接收"),b.Names.Count+" 个文件","断开连接");
            int pos=0;
            if(!tx)b.Data=new byte[b.Size];
            while(pos<b.Size){
                int n=Math.Min(65536,b.Size-pos);
                if(tx)s.Write(b.Data,pos,n);
                else {n=s.Read(b.Data,pos,n);if(n<=0)throw new EndOfStreamException();}
                pos+=n;
                lock(gate){int p=(int)(99L*pos/b.Size);if(p!=percent){percent=p;revision++;}}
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
            if(r.ReadByte()!=1){Ready("对方已拒绝接收");return;}
            Payload(w.BaseStream,b,true);
            Ready(r.ReadByte()==1?"对方已校验并保存  ·  "+b.Names.Count+" 个文件":"对方未能保存文件");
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
            if(!Confirm(b,true)){w.Write((byte)0);Ready("已拒绝接收");return;}
            w.Write((byte)1);Payload(r.BaseStream,b,false);
            string saved;
            try{saved=b.Save(destination,!personal);}
            catch(Exception){w.Write((byte)0);Ready("校验或保存失败，请核对接收目录。");return;}
            w.Write((byte)1);Ready("校验通过  ·  "+saved);
        }
        sealed class SessionEnded : Exception {}
        bool RunSession(SslStream stream){
            try{Loop(stream);}
            catch(SessionEnded){Display("closed","已断开","本次会话已结束。","返回联机首页");}
            catch(IOException){
                if(stopped)return false;
                if(leaving||++reconnects>3)throw;
                lock(gate){
                    answer=source=destination="";
                    Display("busy",Role+"  /  正在重连","中断的传输不会自动重发。","断开连接");
                }
                return true;
            }
            return false;
        }
        void Loop(SslStream stream){
            stream.ReadTimeout=240000;stream.WriteTimeout=30000;
            var r=new BinaryReader(stream);var w=new BinaryWriter(stream);
            Ready(reconnects==0?"加密直连  ·  双方确认后传输":"已重新验证连接，请先核对已保存文件再重发。");
            while(!stopped){
                if(personal){SendBatch(r,w);ReceiveBatch(r,w);Thread.Sleep(300);}
                else{ReceiveBatch(r,w);SendBatch(r,w);}
            }
        }
    }
}
