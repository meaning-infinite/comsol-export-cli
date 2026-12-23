// Application events only. No paths, peer addresses, payloads or exception messages.
namespace ComsolCli {
    using System;
    using System.Collections.Concurrent;
    using System.Collections.Generic;
    using System.Diagnostics;
    using System.Globalization;
    using System.IO;
    using System.Text;
    using System.Text.RegularExpressions;
    using System.Threading;
    using System.Web.Script.Serialization;

    public static class SoftwareLog {
        const long MaxBytes=4*1024*1024;
        const int Keep=8;
        static readonly UTF8Encoding Utf8=new UTF8Encoding(false);
        static readonly Regex FilePattern=new Regex(@"^software-\d{8}(?:-[0-9a-f]{32})?\.jsonl$");
        static readonly Regex JobPattern=new Regex(@"\A[0-9a-fA-F]{64}\z");
        static readonly Regex Label=new Regex(@"\A[a-zA-Z0-9_.-]{1,80}\z");
        static readonly string session=Guid.NewGuid().ToString("N");
        static readonly int pid=Process.GetCurrentProcess().Id;
        static readonly BlockingCollection<Dictionary<string,object>> queue=
            new BlockingCollection<Dictionary<string,object>>(512);
        static Thread writer;
        static string root,component,version;
        static int dropped;
        static string Token(string s){return s!=null&&Label.IsMatch(s)?s:"unknown";}
        public static void Start(string directory,string name,string build){
            try {
                if(writer!=null||String.IsNullOrEmpty(directory))return;
                root=directory;component=Token(name);version=Token(build);
                writer=new Thread(Drain){IsBackground=true,Name="TUI software log"};
                writer.Start();
                Info("process.start");
            } catch(Exception){writer=null;}
        }
        public static void Stop(){
            try{
                if(writer==null||queue.IsAddingCompleted)return;
                Info("process.stop");queue.CompleteAdding();writer.Join(1500);
            }catch(Exception){}
        }
        static Dictionary<string,object> Row(string name,string level){
            return new Dictionary<string,object>{
                {"schema_version",1},{"timestamp",DateTime.UtcNow.ToString("o",CultureInfo.InvariantCulture)},
                {"severity",level},{"event",Token(name)},{"service","comsol-tui"},{"component",component},
                {"version",version},{"session_id",session},{"pid",pid}
            };
        }
        static void Emit(Dictionary<string,object> row){
            if(writer==null)return;
            try { if(queue.TryAdd(row))return; } catch(Exception){}
            Interlocked.Increment(ref dropped);
        }
        public static void Info(string name){Emit(Row(name,"INFO"));}
        public static void Failure(string name,Exception ex){
            var r=Row(name,"ERROR");r["error_type"]=ex.GetType().Name;Emit(r);
        }
        public static void Tool(string tool,string target,string job,bool failed,double elapsed){
            var r=Row("mcp.call",failed?"WARN":"INFO");
            r["operation"]=Token(tool);r["target"]=target=="local"||target=="remote"?target:"invalid";
            r["outcome"]=failed?"failed":"ok";r["duration_ms"]=Math.Round(elapsed,3);
            if(job!=null&&JobPattern.IsMatch(job))r["job_id"]=job;
            Emit(r);
        }
        internal static void Network(string name,string connection,bool personal,bool vpn,string outcome,
                                     Exception error,params object[] data){
            var r=Row(name,error!=null?"ERROR":outcome=="ok"?"INFO":"WARN");
            r["connection_id"]=connection;r["role"]=personal?"controller":"compute";
            r["route"]=vpn?"vpn":"campus";r["outcome"]=outcome;
            if(error!=null)r["error_type"]=error.GetType().Name;
            for(int i=0;i<data.Length;i+=2){
                string key=(string)data[i];object value=data[i+1];
                if(key=="job_id"&&(value==null||!JobPattern.IsMatch((string)value)))continue;
                r[key]=value;
            }
            Emit(r);
        }
        static void Cleanup(string current,DateTime now){
            var files=new List<FileInfo>();
            foreach(string f in Directory.EnumerateFiles(root,"software-*.jsonl")){
                var info=new FileInfo(f);
                if(f!=current&&FilePattern.IsMatch(info.Name)&&(info.Attributes&FileAttributes.ReparsePoint)==0)
                    files.Add(info);
            }
            files.Sort((a,b)=>b.LastWriteTimeUtc.CompareTo(a.LastWriteTimeUtc));
            for(int i=0;i<files.Count;i++){
                try{if(i>=Keep-1||files[i].LastWriteTimeUtc<now.AddDays(-14))files[i].Delete();}
                catch(Exception){}
            }
        }
        static void Drain(){
            try{
                var json=new JavaScriptSerializer();
                string previous=null;
                using(var gate=new Mutex(false,@"Local\ComsolTuiSoftwareLogV1")){
                    foreach(var row in queue.GetConsumingEnumerable()){
                        bool taken=false;
                        int lost=Interlocked.Exchange(ref dropped,0);
                        try{
                            if(lost!=0)row["dropped_events"]=lost;
                            byte[] bytes=Utf8.GetBytes(json.Serialize(row)+"\n");
                            try{taken=gate.WaitOne(250);}catch(AbandonedMutexException){taken=true;}
                            if(!taken){Interlocked.Add(ref dropped,lost+1);continue;}
                            Directory.CreateDirectory(root);
                            var now=DateTime.UtcNow;
                            string stem="software-"+now.ToString("yyyyMMdd",CultureInfo.InvariantCulture);
                            string path=Path.Combine(root,stem+".jsonl");
                            bool rotated=false;
                            if(File.Exists(path)&&new FileInfo(path).Length+bytes.Length>MaxBytes){
                                File.Move(path,Path.Combine(root,stem+"-"+Guid.NewGuid().ToString("N")+".jsonl"));
                                rotated=true;
                            }
                            using(var f=new FileStream(path,FileMode.Append,FileAccess.Write,FileShare.Read))
                                f.Write(bytes,0,bytes.Length);
                            if(previous!=path||rotated){Cleanup(path,now);previous=path;}
                        }catch(Exception){Interlocked.Add(ref dropped,lost+1);}
                        finally{if(taken)gate.ReleaseMutex();}
                    }
                }
            }catch(Exception){}
        }
    }
}
