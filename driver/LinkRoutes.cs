// Optional alternate direction for approved campus VPN or private overlay routes.
// TLS identities stay unchanged. No proxy, firewall or system route is edited.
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
    using System.Threading;

    public sealed partial class TerminalLink {
        const string RoutePrefix="CTUI-NET.";
        IPEndPoint reverse, proposed;
        string networkId="";
        IPAddress sourceAddress;
        readonly List<string> networkIds=new List<string>();
        public bool OpenNetwork {get;private set;}
        static bool Internal(IPAddress ip){
            byte[] a=ip.GetAddressBytes();
            return a.Length==4&&(a[0]==10||a[0]==172&&a[1]>=16&&a[1]<=31||
                a[0]==192&&a[1]==168||a[0]==100&&a[1]>=64&&a[1]<128);
        }
        void LoadRoute(){
            reverse=null;networkId="";sourceAddress=null;
            if(profile==null||!File.Exists(profile+".route"))return;
            byte[] plain=ProtectedData.Unprotect(File.ReadAllBytes(profile+".route"),Purpose,DataProtectionScope.CurrentUser);
            using(var r=new BinaryReader(new MemoryStream(plain))){
                if(r.ReadString()!=workspace)return;
                IPAddress ip=new IPAddress(ReadBytes(r,4));int port=r.ReadUInt16();
                if(!Internal(ip)||port<1024)throw new InvalidDataException();
                reverse=new IPEndPoint(ip,port);networkId=r.ReadString();
                if(r.BaseStream.Position<r.BaseStream.Length){
                    sourceAddress=new IPAddress(ReadBytes(r,4));
                    if(!Internal(sourceAddress)||networkId=="")throw new InvalidDataException();
                }
            }
        }
        void SaveRoute(IPEndPoint ep,string id,IPAddress address=null){
            if(!paired||String.IsNullOrEmpty(workspace))throw new InvalidOperationException();
            string file=profile+".route",tmp=file+"."+Guid.NewGuid().ToString("N");
            if(ep==null){File.Delete(file);reverse=null;networkId="";sourceAddress=null;return;}
            if(!Internal(ep.Address)||ep.Port<1024||address!=null&&(id==""||!Internal(address)))throw new InvalidDataException();
            try{
                using(var mem=new MemoryStream())
                using(var w=new BinaryWriter(mem)){
                    w.Write(workspace);w.Write(ep.Address.GetAddressBytes());w.Write((ushort)ep.Port);w.Write(id);
                    if(address!=null)w.Write(address.GetAddressBytes());
                    File.WriteAllBytes(tmp,ProtectedData.Protect(mem.ToArray(),Purpose,DataProtectionScope.CurrentUser));
                }
                ReplacePreference(tmp,file);
                reverse=ep;networkId=id;sourceAddress=address;
            }finally{if(File.Exists(tmp))File.Delete(tmp);}
        }
        public bool ReopenRoute {get;private set;}
        void UseRoute(IPEndPoint ep,string id,IPAddress address){
            // Commit only after an explicit selection. Examining a route never drops a session.
            SaveRoute(ep,id,address);
            if(online || thread!=null&&thread.IsAlive){
                ReopenRoute=true;Dispose();
            }else ConnectSaved();
        }
        public void RoutePage(){
            if(!paired)return;
            if(!online)try{LoadRoute();}catch(Exception){reverse=null;}
            var options=new List<string>();
            if(personal&&reverse!=null)options.Add("更换出站网卡");
            options.Add(personal?"粘贴计算端线路":"选择计算端网卡");
            if(reverse!=null)options.Add("恢复校园直连");
            options.Add("返回");
            Display("routes","网络线路 · "+(reverse==null?"校园直连":"VPN / 组网"),
                personal?(reverse!=null?"计算端地址已保存。换网后可直接改出站网卡。":"先在计算端选择网卡并复制线路。"):
                "选择控制端可访问的网卡，再复制线路。",options.ToArray());
        }
        static IPEndPoint ParseRoute(string text){
            if(!text.StartsWith(RoutePrefix,StringComparison.Ordinal)||text.Length>96)return null;
            string[] parts=text.Substring(RoutePrefix.Length).Split(':');
            IPAddress remoteIp;ushort port;
            if(parts.Length!=2||!IPAddress.TryParse(parts[0],out remoteIp)||!Internal(remoteIp)||
               remoteIp.ToString()!=parts[0]||!UInt16.TryParse(parts[1],out port)||port<1024)return null;
            return new IPEndPoint(remoteIp,port);
        }
        void RouteChoice(int index){
            if(stage=="routes"){
                if(index==choices.Length-1){Home();return;}
                if(reverse!=null&&index==choices.Length-2){UseRoute(null,"",null);return;}
                if(personal){
                    proposed=reverse!=null&&index==0?reverse:ParseRoute(System.Windows.Forms.Clipboard.GetText().Trim());
                    if(proposed==null){
                        note="剪贴板中没有有效线路。请在计算端点「复制线路」。";revision++;return;
                    }
                }
                addresses.Clear();networkIds.Clear();
                var labels=new List<string>();
                if(personal){
                    labels.Add("系统自动选择"+(reverse!=null&&networkId==""?"    当前":""));
                    networkIds.Add("");addresses.Add(null);
                }
                foreach(var n in NetworkInterface.GetAllNetworkInterfaces()){
                    if(n.OperationalStatus!=OperationalStatus.Up||n.NetworkInterfaceType==NetworkInterfaceType.Loopback)continue;
                    IPInterfaceProperties props;
                    try{props=n.GetIPProperties();}catch(NetworkInformationException){continue;}
                    foreach(var a in props.UnicastAddresses){
                        if(!Internal(a.Address))continue;
                        addresses.Add(a.Address);networkIds.Add(n.Id);
                        bool active=reverse!=null&&(personal?n.Id==networkId&&a.Address.Equals(sourceAddress):a.Address.Equals(reverse.Address));
                        labels.Add(Clean(n.Name)+"    "+a.Address+(active?"    当前":""));
                    }
                }
                if(labels.Count==0){note="未发现可用的内网地址。";revision++;return;}
                Display("routeAddress",personal?"控制端 · 出站网卡":"计算端 · 接收网卡",personal?
                    "选择后连接。VPN 未提供独立网卡时，选系统自动选择。":"选定后等待控制端连接。只接受已配对设备。",labels.ToArray());return;
            }
            if(personal){
                if(online&&proposed.Equals(reverse)&&networkIds[index]==networkId&&Object.Equals(addresses[index],sourceAddress)){Home();return;}
                UseRoute(proposed,networkIds[index],addresses[index]);return;
            }
            byte[] profileData=ProtectedData.Unprotect(File.ReadAllBytes(profile),Purpose,DataProtectionScope.CurrentUser);
            try{
                using(var reader=new BinaryReader(new MemoryStream(profileData))){
                    reader.BaseStream.Position=21;
                    UseRoute(new IPEndPoint(addresses[index],reader.ReadUInt16()),"",null);
                }
            }finally{Array.Clear(profileData,0,profileData.Length);}
        }
        void CopyRoute(){
            string text=RoutePrefix+reverse;
            var data=new System.Windows.Forms.DataObject();
            data.SetText(text,System.Windows.Forms.TextDataFormat.UnicodeText);
            data.SetData("ExcludeClipboardContentFromMonitorProcessing",false,new MemoryStream(new byte[4]));
            System.Windows.Forms.Clipboard.SetDataObject(data,true,3,60);
            copied=text;note="到控制端，选择「网络线路 → 粘贴计算端线路」。";revision++;
        }
        void BindAdapter(TcpClient client){
            if(networkId=="")return;
            foreach(var n in NetworkInterface.GetAllNetworkInterfaces()){
                if(n.Id!=networkId||n.OperationalStatus!=OperationalStatus.Up)continue;
                var props=n.GetIPProperties();
                foreach(var a in props.UnicastAddresses){
                    if(!Internal(a.Address)||sourceAddress!=null&&!a.Address.Equals(sourceAddress))continue;
                    client.Client.Bind(new IPEndPoint(a.Address,0));
                    client.Client.SetSocketOption(SocketOptionLevel.IP,(SocketOptionName)31,
                        IPAddress.HostToNetworkOrder(props.GetIPv4Properties().Index));
                    return;
                }
            }
            throw new InvalidOperationException("Adapter unavailable");
        }
        void ReverseConnect(X509Certificate2 cert,byte[] secret){
            int fail=0;
            while(!stopped){
                if(fail==0)Display("waiting","控制端 · 正在连接计算端",networkId==""?"由系统选择出站网卡。":"使用指定的出站地址。","停止连接","网络线路");
                try{
                    using(peer=new TcpClient(AddressFamily.InterNetwork)){
                        BindAdapter(peer);
                        var ar=peer.BeginConnect(reverse.Address,reverse.Port,null,null);
                        using(var done=ar.AsyncWaitHandle){
                            if(!done.WaitOne(30000))throw new TimeoutException();
                            peer.EndConnect(ar);
                        }
                        Configure(peer);
                        using(var tls=new SslStream(peer.GetStream(),false)){
                            tls.AuthenticateAsServer(cert,false,SslProtocols.Tls12,false);
                            if(!Same(ReadBytes(new BinaryReader(tls),32),secret))throw new AuthenticationException();
                            tls.WriteByte(1);tls.Write(secret,0,secret.Length);
                            if(!RunSession(tls))return;
                        }
                    }
                    fail=0;
                }catch(InvalidOperationException){
                    if(!stopped)Saved("指定的网卡或地址已不可用。进入网络线路，更换出站网卡。");
                    return;
                }catch(SocketException ex){
                    if(stopped)return;
                    string message=ex.SocketErrorCode==SocketError.ConnectionRefused?"计算端未接听，请确认已选择接收网卡。":
                        ex.SocketErrorCode==SocketError.TimedOut?"连接超时，检查 VPN 是否允许访问计算端。":"未接通，可在网络线路更换出站网卡。";
                    Display("waiting","控制端 · 正在重试",message+"  ("+ex.ErrorCode+")","停止连接","网络线路");
                }catch(TimeoutException){
                    Display("waiting","控制端 · 正在重试","等待 30 秒未接通，请检查 VPN 的访问范围。","停止连接","网络线路");
                }
                for(int i=0;i<Math.Min(150,10<<Math.Min(4,fail++))&&!stopped;i++)Thread.Sleep(100);
            }
        }
        void ReverseListen(byte[] pin,byte[] secret){
            listener=new TcpListener(reverse);listener.ExclusiveAddressUse=true;
            if(stopped)return;
            listener.Start(2);
            int rejected=0;
            while(!stopped){
                Display("vpnListen","计算端 · 等待控制端","首次使用此线路时，将地址复制给控制端。","复制线路","停止连接","网络线路");
                while(!stopped&&!listener.Pending())Thread.Sleep(150);
                if(stopped)return;
                if(++rejected>8)throw new AuthenticationException();
                using(peer=listener.AcceptTcpClient()){
                    Configure(peer);
                    using(var tls=new SslStream(peer.GetStream(),false,delegate(object o,X509Certificate cert,X509Chain chain,SslPolicyErrors errors){
                        return cert!=null&&Same(pin,Hash(cert.GetRawCertData()));
                    })){
                        try{
                            tls.AuthenticateAsClient("ctui.invalid",null,SslProtocols.Tls12,false);
                            tls.Write(secret,0,secret.Length);
                            if(tls.ReadByte()!=1||!Same(ReadBytes(new BinaryReader(tls),32),secret))continue;
                        }catch(IOException){continue;}catch(AuthenticationException){continue;}
                        rejected=0;
                        if(!RunSession(tls))return;
                    }
                }
            }
        }
    }
}
