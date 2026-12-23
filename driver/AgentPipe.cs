// Local-only, one outstanding request. Never accept executables, scripts or paths.
namespace ComsolCli {
    using System;
    using System.IO;
    using System.IO.Pipes;
    using System.Security.AccessControl;
    using System.Security.Principal;
    using System.Security.Cryptography;
    using System.Text;
    using System.Threading;
    public sealed class AgentPipe : IDisposable {
        readonly object gate=new object();
        readonly NamedPipeServerStream server;
        readonly Thread thread;
        volatile bool stopped;
        string pending,reply;
        long generation;
        bool taken;
        public long Ticket {get{lock(gate)return generation;}}
        static string Name(string path){
            using(var sha=SHA256.Create()){
                string key=WindowsIdentity.GetCurrent().User.Value+"|"+Path.GetFullPath(path).TrimEnd('\\').ToUpperInvariant();
                return "comsol-tui-"+BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(key)),0,16).Replace("-","");
            }
        }
        // A wake-up carries no job data or authority. The caller rechecks the live
        // workspace through the normal permission-checked pipe after waking.
        static string SignalName(string path,string job){
            return @"Local\"+Name(path)+"-"+job.ToUpperInvariant();
        }
        public static EventWaitHandle Listen(string path,string job){
            var acl=new EventWaitHandleSecurity();
            acl.SetAccessRuleProtection(true,false);
            acl.AddAccessRule(new EventWaitHandleAccessRule(WindowsIdentity.GetCurrent().User,
                EventWaitHandleRights.FullControl,AccessControlType.Allow));
            bool created;
            return new EventWaitHandle(false,EventResetMode.ManualReset,SignalName(path,job),out created,acl);
        }
        public static void Notify(string path,string job){
            try{
                EventWaitHandle signal;
                if(EventWaitHandle.TryOpenExisting(SignalName(path,job),out signal))
                    using(signal)signal.Set();
            }catch(Exception){}
        }
        public AgentPipe(string path){
            var acl=new PipeSecurity();
            acl.SetAccessRuleProtection(true,false);
            acl.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid,null),PipeAccessRights.FullControl,AccessControlType.Deny));
            acl.AddAccessRule(new PipeAccessRule(WindowsIdentity.GetCurrent().User,PipeAccessRights.FullControl,AccessControlType.Allow));
            server=new NamedPipeServerStream(Name(path),PipeDirection.InOut,1,PipeTransmissionMode.Byte,PipeOptions.Asynchronous,4096,4096,acl);
            thread=new Thread(Loop){IsBackground=true};thread.Start();
        }
        static byte[] Read(Stream s,int count,int ms){
            if(count<1||count>1048576)throw new InvalidDataException();
            var bytes=new byte[count];
            for(int n=0;n<count;){
                var ar=s.BeginRead(bytes,n,count-n,null,null);
                int got;
                using(var wait=ar.AsyncWaitHandle){
                    if(!wait.WaitOne(ms))throw new TimeoutException();
                    got=s.EndRead(ar);
                }
                if(got==0)throw new EndOfStreamException();
                n+=got;
            }
            return bytes;
        }
        static void Write(Stream s,string json){
            var bytes=Encoding.UTF8.GetBytes(json);
            if(bytes.Length>1048576)throw new InvalidDataException();
            var packet=new byte[bytes.Length+4];
            Buffer.BlockCopy(BitConverter.GetBytes(bytes.Length),0,packet,0,4);
            Buffer.BlockCopy(bytes,0,packet,4,bytes.Length);
            var ar=s.BeginWrite(packet,0,packet.Length,null,null);
            using(var wait=ar.AsyncWaitHandle){
                if(!wait.WaitOne(5000))throw new TimeoutException();
                s.EndWrite(ar);
            }
        }
        public static string Call(string path,string data){
            using(var pipe=new NamedPipeClientStream(".",Name(path),PipeDirection.InOut,PipeOptions.Asynchronous,TokenImpersonationLevel.Identification)){
                pipe.Connect(1500);Write(pipe,data);
                int len=BitConverter.ToInt32(Read(pipe,4,135000),0);
                string result=Encoding.UTF8.GetString(Read(pipe,len,5000));
                pipe.WriteByte(1);return result;
            }
        }
        void Loop(){
            while(!stopped){
                try{
                    server.WaitForConnection();
                    int len=BitConverter.ToInt32(Read(server,4,3000),0);
                    if(len>16384)throw new InvalidDataException();
                    string input=new UTF8Encoding(false,true).GetString(Read(server,len,3000)),output;
                    lock(gate){
                        generation++;pending=input;taken=false;reply=null;
                        Monitor.Wait(gate,125000);output=reply;pending=null;
                    }
                    if(output!=null){Write(server,output);Read(server,1,3000);}
                }catch(Exception){}
                finally{try{if(server.IsConnected)server.Disconnect();}catch(Exception){}}
            }
        }
        public string Take(){
            lock(gate){
                if(pending==null||taken)return null;
                taken=true;return pending;
            }
        }
        public void Reply(long ticket,string result){
            lock(gate){
                if(ticket!=generation||pending==null||!taken)return;
                reply=result;Monitor.PulseAll(gate);
            }
        }
        public void Dispose(){
            stopped=true;lock(gate){Monitor.PulseAll(gate);}
            server.Dispose();
        }
    }
}
