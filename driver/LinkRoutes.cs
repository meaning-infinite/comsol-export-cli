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
        readonly List<string> networkIds=new List<string>();
        public bool OpenNetwork {get;private set;}
        static bool Internal(IPAddress ip){
            byte[] a=ip.GetAddressBytes();
            return a.Length==4&&(a[0]==10||a[0]==172&&a[1]>=16&&a[1]<=31||
                a[0]==192&&a[1]==168||a[0]==100&&a[1]>=64&&a[1]<128);
        }
        void LoadRoute(){
            reverse=null;networkId="";
            if(profile==null||!File.Exists(profile+".route"))return;
            byte[] plain=ProtectedData.Unprotect(File.ReadAllBytes(profile+".route"),Purpose,DataProtectionScope.CurrentUser);
            using(var r=new BinaryReader(new MemoryStream(plain))){
                if(r.ReadString()!=workspace)return;
                IPAddress ip=new IPAddress(ReadBytes(r,4));int port=r.ReadUInt16();
                if(!Internal(ip)||port<1024)throw new InvalidDataException();
                reverse=new IPEndPoint(ip,port);networkId=r.ReadString();
            }
        }
        void SaveRoute(IPEndPoint ep,string id){
            if(!paired||String.IsNullOrEmpty(workspace))throw new InvalidOperationException();
            string file=profile+".route",tmp=file+"."+Guid.NewGuid().ToString("N");
            if(ep==null){File.Delete(file);reverse=null;networkId="";return;}
            if(!Internal(ep.Address)||ep.Port<1024)throw new InvalidDataException();
            try{
                using(var mem=new MemoryStream())
                using(var w=new BinaryWriter(mem)){
                    w.Write(workspace);w.Write(ep.Address.GetAddressBytes());w.Write((ushort)ep.Port);w.Write(id);
                    File.WriteAllBytes(tmp,ProtectedData.Protect(mem.ToArray(),Purpose,DataProtectionScope.CurrentUser));
                }
                ReplacePreference(tmp,file);
                reverse=ep;networkId=id;
            }finally{if(File.Exists(tmp))File.Delete(tmp);}
        }
        public void RoutePage(){
            if(!paired||online)return;
            try{LoadRoute();}catch(Exception){reverse=null;}
            Display("routes","网络线路 · "+(reverse==null?"校园直连":"VPN / 组网"),
                personal?"先在计算端复制线路，再在此粘贴。":"选择允许控制端访问的内网或组网网卡。",
                personal?"粘贴计算端线路":"选择计算端网卡","恢复校园直连","返回");
        }
        void RouteChoice(int index){
            if(stage=="routes"){
                if(index==2){Home();return;}
                if(index==1){SaveRoute(null,"");ConnectSaved();return;}
                if(personal){
                    string text=System.Windows.Forms.Clipboard.GetText().Trim();
                    if(!text.StartsWith(RoutePrefix,StringComparison.Ordinal)||text.Length>96){
                        note="未找到线路。请在计算端选择网卡并复制线路。";revision++;return;
                    }
                    string[] parts=text.Substring(RoutePrefix.Length).Split(':');
                    IPAddress remoteIp;ushort port;
                    if(parts.Length!=2||!IPAddress.TryParse(parts[0],out remoteIp)||!Internal(remoteIp)||
                       !UInt16.TryParse(parts[1],out port)||port<1024)throw new InvalidDataException();
                    proposed=new IPEndPoint(remoteIp,port);
                }
                addresses.Clear();networkIds.Clear();
                var labels=new List<string>();
                if(personal){labels.Add("系统自动选择");networkIds.Add("");}
                foreach(var n in NetworkInterface.GetAllNetworkInterfaces()){
                    if(n.OperationalStatus!=OperationalStatus.Up||n.NetworkInterfaceType==NetworkInterfaceType.Loopback)continue;
                    foreach(var a in n.GetIPProperties().UnicastAddresses){
                        if(!Internal(a.Address))continue;
                        addresses.Add(a.Address);networkIds.Add(n.Id);
                        labels.Add(Clean(n.Name)+"    "+a.Address);
                    }
                }
                if(labels.Count==0){note="未发现可用的内网地址。";revision++;return;}
                Display("routeAddress",personal?"控制端 · 出站网卡":"计算端 · 接收网卡",personal?
                    "优先选择已获准的 VPN 或组网网卡。":"仅在所选地址等待配对过的控制端。",labels.ToArray());return;
            }
            if(personal){ SaveRoute(proposed,networkIds[index]);ConnectSaved();return; }
            using(var mem=new MemoryStream(ProtectedData.Unprotect(File.ReadAllBytes(profile),Purpose,DataProtectionScope.CurrentUser)))
            using(var reader=new BinaryReader(mem)){
                mem.Position=21;
                SaveRoute(new IPEndPoint(addresses[index],reader.ReadUInt16()),"");
            }
            ConnectSaved();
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
                    if(!Internal(a.Address))continue;
                    client.Client.Bind(new IPEndPoint(a.Address,0));
                    client.Client.SetSocketOption(SocketOptionLevel.IP,(SocketOptionName)31,
                        IPAddress.HostToNetworkOrder(props.GetIPv4Properties().Index));
                    return;
                }
            }
            throw new IOException("Adapter unavailable");
        }
        void ReverseConnect(X509Certificate2 cert,byte[] secret){
            int fail=0;
            while(!stopped){
                Display("waiting","控制端 · 连接计算端",fail==0?"通过 VPN 或组网地址连接。":"暂时不可达，正在重试。检查 VPN 访问范围。","停止连接","网络线路");
                try{
                    using(peer=new TcpClient(AddressFamily.InterNetwork)){
                        BindAdapter(peer);
                        var ar=peer.BeginConnect(reverse.Address,reverse.Port,null,null);
                        using(var done=ar.AsyncWaitHandle)if(!done.WaitOne(30000))throw new TimeoutException();
                        peer.EndConnect(ar);Configure(peer);
                        using(var tls=new SslStream(peer.GetStream(),false)){
                            tls.AuthenticateAsServer(cert,false,SslProtocols.Tls12,false);
                            if(!Same(ReadBytes(new BinaryReader(tls),32),secret))throw new AuthenticationException();
                            tls.WriteByte(1);tls.Write(secret,0,secret.Length);
                            if(!RunSession(tls))return;
                        }
                    }
                }catch(SocketException){if(stopped)return;}
                catch(TimeoutException){}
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
