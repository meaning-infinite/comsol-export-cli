// Windows PowerShell 5.1 / C# 5. The batch controller owns this sampler, even without a UI.
namespace ComsolCli
{
    using System.Collections.Generic;
    using System.Globalization;
    using System.Text.RegularExpressions;

    public sealed class PerformanceLog : IDisposable
    {
        static readonly CultureInfo Invariant = CultureInfo.InvariantCulture;
        readonly ManualResetEvent stop = new ManualResetEvent(false);
        readonly AutoResetEvent ready = new AutoResetEvent(false);
        readonly Dictionary<string,Writer> files = new Dictionary<string,Writer>(StringComparer.OrdinalIgnoreCase);
        readonly HashSet<string> warned = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        readonly Thread sampler;
        readonly int session;
        readonly CpuGroup[] layout;
        readonly string header;
        volatile UiJob[] workers = new UiJob[0];

        public PerformanceLog() {
            using (var self = Process.GetCurrentProcess()) session = self.SessionId;
            layout = CpuGroups.Topology();
            header = "schema,time,phase,worker_pid,group,group_size,interval_ms,job_cores,process_count," +
                "working_set_mib,private_mib,total_cpu_pct,taskmgr_running,stage,progress_pct,parameter,log_age_s,sample_status";
            foreach (var group in layout) header += ",g" + group.Id + "_pct";
            sampler = new Thread(Run) { IsBackground = true, Name = "COMSOL performance log" };
            sampler.Start();
        }

        // The scheduler replaces entire snapshots. No sampling, file I/O or waits under its queue lock.
        public void SetWorkers(UiJob[] jobs) {
            workers = jobs;
            ready.Set();
        }

        void Close(string dir) {
            Writer file;
            if (!files.TryGetValue(dir,out file)) return;
            files.Remove(dir);
            try { file.Dispose(); }
            catch (Exception e) { Warn(dir,e); }
        }

        void Warn(string dir, Exception error) {
            if (!warned.Add(dir)) return;
            try {
                File.AppendAllText(Path.Combine(dir,"performance-error.log"),
                    DateTimeOffset.Now.ToString("o",Invariant) + " " + error.GetBaseException().Message + Environment.NewLine);
            } catch (Exception) { } // A diagnostic failure must not affect the solver.
        }

        void Run() {
            var signals = new WaitHandle[] {stop,ready};
            var previous = new Dictionary<int,WorkerCpu>();
            try {
                while (!stop.WaitOne(0)) {
                    try {
                        var jobs = workers;
                        foreach (string dir in new List<string>(files.Keys))
                            if (!Array.Exists(jobs,j => String.Equals(j.Dir,dir,StringComparison.OrdinalIgnoreCase))) Close(dir);
                        if (jobs.Length == 0) {
                            previous.Clear();
                            WaitHandle.WaitAny(signals);
                            continue;
                        }
                        bool? taskManager;
                        if (previous.Count == 0)
                            previous = WorkerCpu.Read(jobs,previous,session,out taskManager);
                        CpuGroup[] load = null;
                        var clock = Stopwatch.StartNew();
                        try { load = CpuGroups.Sample(stop); }
                        catch (Exception e) {
                            foreach (var j in jobs) Warn(j.Dir,e);
                            stop.WaitOne((int)Math.Max(0,1000-clock.ElapsedMilliseconds));
                        }
                        if (stop.WaitOne(0)) break;
                        jobs = workers;
                        var readings = WorkerCpu.Read(jobs,previous,session,out taskManager);
                        previous = readings;
                        var time = DateTimeOffset.Now;
                        foreach (var job in jobs) {
                            try {
                                WorkerCpu cpu;
                                if (!readings.TryGetValue(job.WorkerPid,out cpu) || cpu.WorkerStart != job.WorkerStart)
                                    cpu = null;
                                Writer file;
                                if (!files.TryGetValue(job.Dir,out file))
                                    files[job.Dir] = file = new Writer(job.Dir,header);
                                file.Append(time,job,cpu,layout,load,taskManager);
                            } catch (Exception e) {
                                Close(job.Dir);
                                // A second controller (e.g. -Resume) retries when the current writer releases the file.
                                if (!(e is IOException && (e.HResult & 0xffff) == 32)) Warn(job.Dir,e);
                            }
                        }
                    } catch (Exception e) {
                        foreach (var j in workers) Warn(j.Dir,e);
                        previous.Clear();
                        stop.WaitOne(1000);
                    }
                }
            } finally {
                foreach (string dir in new List<string>(files.Keys)) Close(dir);
            }
        }

        public void Dispose() {
            stop.Set();
            if (sampler.Join(2000)) { stop.Dispose(); ready.Dispose(); }
        }

        sealed class Writer : IDisposable
        {
            readonly StreamWriter output;
            Progress progress;

            public Writer(string dir, string header) {
                var path = Path.Combine(dir,"performance.csv");
                var file = new FileStream(path,FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.Read);
                try {
                    bool empty = file.Length == 0;
                    if (!empty) {
                        using (var reader = new StreamReader(file,Encoding.UTF8,true,1024,true))
                            if (reader.ReadLine() != header) throw new InvalidDataException("Unexpected performance.csv header");
                        file.Seek(-1,SeekOrigin.End);
                        if (file.ReadByte() != '\n') file.WriteByte(10);
                    }
                    output = new StreamWriter(file,new UTF8Encoding(true)) { AutoFlush = true };
                    if (empty) output.WriteLine(header);
                } catch { file.Dispose(); throw; }
            }

            static string Number(double value) { return value.ToString("0.###",Invariant); }
            static string Text(string value) {
                // Stage names may include a user-defined label.
                if (String.IsNullOrEmpty(value)) return "";
                if ("=+-@".IndexOf(value[0]) >= 0) value = "'" + value;
                return "\"" + value.Replace("\"","\"\"") + "\"";
            }

            public void Append(DateTimeOffset time, UiJob job, WorkerCpu cpu, CpuGroup[] layout, CpuGroup[] load, bool? taskManager) {
                if (progress == null || progress.Export != job.Export || progress.Start != job.WorkerStart)
                    progress = new Progress(job);
                bool readable = progress.Update();
                string total = "";
                if (load != null) {
                    double idle = 0, count = 0;
                    foreach (var g in load) { idle += g.Idle; count += g.Count; }
                    total = Number(100*(1-idle/count));
                }
                int group = job.Group;
                if (group < 0 && layout.Length == 1) group = 0;
                bool assigned = group >= 0 && group < layout.Length;
                bool measured = cpu != null && cpu.Cores >= 0;
                bool memory = cpu != null && cpu.WorkingSet >= 0;
                var issues = new List<string>();
                if (cpu == null) issues.Add("worker_unavailable");
                else {
                    if (!measured) issues.Add("baseline");
                    if (!memory) issues.Add("memory_unavailable");
                }
                if (load == null) issues.Add("groups_unavailable");
                if (!readable) issues.Add("progress_unavailable");
                var fields = new List<string> {
                    "1", time.ToString("yyyy-MM-dd'T'HH:mm:ss.fffzzz",Invariant), job.Export ? "export" : "solve",
                    job.WorkerPid.ToString(Invariant), assigned ? "G"+group : "", assigned ? Number(layout[group].Count) : "",
                    measured ? Number(cpu.IntervalMs) : "", measured ? Number(cpu.Cores) : "", cpu == null ? "" : Number(cpu.Count),
                    memory ? Number(cpu.WorkingSet/1048576.0) : "", memory ? Number(cpu.PrivateBytes/1048576.0) : "",
                    total, taskManager.HasValue ? (taskManager.Value ? "1" : "0") : "",
                    readable ? Text(progress.Stage) : "", readable && progress.Pct >= 0 ? Number(progress.Pct) : "",
                    readable ? Text(progress.Parameter) : "",
                    readable && progress.Stamp != DateTime.MinValue ? Number(Math.Max(0,(time.UtcDateTime-progress.Stamp).TotalSeconds)) : "",
                    issues.Count == 0 ? "ok" : String.Join("|",issues)
                };
                foreach (var g in layout) fields.Add(load == null ? "" : Number(100*(1-load[g.Id].Idle/g.Count)));
                output.WriteLine(String.Join(",",fields));
            }

            public void Dispose() { output.Dispose(); }
        }

        sealed class Progress
        {
            static readonly Regex Percent = new Regex(@"(?im)^[ \t-]*(?:当前进度|Current progress)[ \t]*[:：][ \t]*(100|\d{1,2})[ \t]*%[ \t]*-[ \t]*([^\r\n]*)");
            static readonly Regex Param = new Regex(@"(?i)(?:参数|\bParameter)[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]*=[ \t]*([^\r\n。]{1,256})");
            public readonly bool Export;
            public readonly long Start;
            public DateTime Stamp;
            public int Pct = -1;
            public string Stage, Parameter;
            readonly string path;
            long length;

            public Progress(UiJob job) {
                Export = job.Export;
                Start = job.WorkerStart;
                path = Path.Combine(job.Dir, Export ? "progress.txt" : "solve.log");
                Reset();
            }

            void Reset() {
                Stage = Export ? "打开模型" : "启动 comsolbatch";
                Parameter = "";
                Pct = -1;
            }

            // Bound the work for long solves. Unchanged logs cost one metadata query per tick.
            public bool Update() {
                try {
                    var info = new FileInfo(path);
                    if (!info.Exists) return Stamp == DateTime.MinValue;
                    if (info.LastWriteTimeUtc == Stamp && info.Length == length) return true;
                    string text;
                    using (var input = new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite|FileShare.Delete)) {
                        long end = input.Length;
                        long offset = Math.Max(0,end-(Export ? 4096 : 131072));
                        input.Position = offset;
                        byte[] bytes = new byte[(int)(end-offset)];
                        int got = input.Read(bytes,0,bytes.Length);
                        if (got != bytes.Length) return false;
                        text = Encoding.UTF8.GetString(bytes).TrimStart('\uFEFF');
                        if (Export || end <= length || offset == 0) Reset();
                        if (Export) ReadExport(text);
                        else ReadSolve(text);
                        Stamp = info.LastWriteTimeUtc;
                        length = end;
                    }
                    return true;
                } catch (IOException) { return false; }
                catch (UnauthorizedAccessException) { return false; }
            }

            void ReadSolve(string text) {
                if (Regex.IsMatch(text,"正在打开文件|Opening file",RegexOptions.IgnoreCase)) Stage = "打开模型";
                if (Regex.IsMatch(text,"正在运行|Running:",RegexOptions.IgnoreCase)) Stage = "准备";
                foreach (Match m in Percent.Matches(text)) {
                    Pct = Int32.Parse(m.Groups[1].Value,Invariant);
                    string stage = m.Groups[2].Value.Trim();
                    if (stage.Length != 0) Stage = stage;
                }
                foreach (Match m in Param.Matches(text)) Parameter = m.Groups[1].Value+"="+m.Groups[2].Value.Trim();
            }

            void ReadExport(string text) {
                int done = -1, total = 0, block = 0, blocks = 0;
                foreach (string line in text.Split('\n')) {
                    int split = line.IndexOf('=');
                    if (split <= 0) continue;
                    string value = line.Substring(split+1).Trim();
                    int n;
                    if (line.StartsWith("label=")) { if (value.Length != 0) Stage = value; continue; }
                    if (!Int32.TryParse(value,NumberStyles.None,Invariant,out n)) continue;
                    switch (line.Substring(0,split)) {
                        case "done": done = n; break;
                        case "total": total = n; break;
                        case "block": block = n; break;
                        case "blocks": blocks = n; break;
                    }
                }
                double part = total > 0 && done >= 0 ? Math.Min(1,done/(double)total) : 0;
                if (block > 0 && blocks > 0) Pct = (int)Math.Floor(100*(block-1+part)/blocks);
                else if (done >= 0 && total > 0) Pct = (int)Math.Floor(100*part);
            }
        }
    }
}
