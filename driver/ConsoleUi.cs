// Windows PowerShell 5.1 / C# 5. Input and CPU sampling must never wait on queue or model I/O.
namespace ComsolCli
{
    using System.Collections.Concurrent;
    using System.Collections.Generic;
    using System.Globalization;

    public sealed class UiCommand
    {
        public string Kind, Policy, JobDir;
        public int Mode;
        public bool StayOnCreate, PreserveSelection, Remote;
        public int[] Models, Recipes, Groups;
        public CpuGroup[] Sample;
    }

    public sealed class UiJob
    {
        public string Dir, Name, Status, Stage, Detail, When;
        public bool Export, RoughEta, MonitorOnly;
        public string SourceName;
        public bool CanDismiss { get { return Status == "done" || Status == "killed"; } }
        public bool CanArchive { get { return !String.IsNullOrEmpty(SourceName) && (CanDismiss || Status == "failed"); } }
        public int Group = -1, Pct = -1;
        public int WorkerPid;
        public long WorkerStart;
        public double Elapsed = -1, Eta = -1;
        public DateTime At;
    }

    // A solve PID belongs to the recorder. Count its COMSOL descendants too.
    // Only read counters for the caller's verified worker trees.
    internal sealed class WorkerCpu
    {
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        struct Entry {
            public uint Size, Usage;
            public int Pid;
            public UIntPtr Heap;
            public uint Module, Threads;
            public int Parent, Priority;
            public uint Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst=260)] public string Name;
        }
        [DllImport("kernel32")] static extern SafeFileHandle CreateToolhelp32Snapshot(uint flags, uint pid);
        [DllImport("kernel32", CharSet=CharSet.Unicode)] static extern bool Process32First(SafeFileHandle snapshot, ref Entry entry);
        [DllImport("kernel32", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool Process32Next(SafeFileHandle snapshot, ref Entry entry);
        [DllImport("kernel32")] static extern SafeFileHandle OpenProcess(uint access, bool inherit, int pid);
        [DllImport("kernel32")] static extern bool GetProcessTimes(SafeFileHandle proc, out long start, out long exit, out long kernel, out long user);
        [StructLayout(LayoutKind.Sequential)]
        struct MemoryCounters {
            public uint Size, PageFaultCount;
            public UIntPtr PeakWorkingSet, WorkingSet, PeakPaged, Paged, PeakNonPaged, NonPaged, PageFile, PeakPageFile, Private;
        }
        [DllImport("kernel32")] static extern bool K32GetProcessMemoryInfo(SafeFileHandle proc, out MemoryCounters memory, uint size);
        [DllImport("kernel32")] static extern bool ProcessIdToSessionId(int pid, out uint id);

        readonly Dictionary<int,long> starts = new Dictionary<int,long>();
        long cpu, at;
        public double Cores = -1;
        public double IntervalMs;
        public int Count { get { return starts.Count; } }
        public long WorkingSet, PrivateBytes;
        public long WorkerStart;

        bool ReadTree(int pid, long parentStart, Dictionary<int,List<int>> children) {
            long start, exit, kernel, user;
            using (var proc = OpenProcess(0x1000, false, pid)) { // QUERY_LIMITED_INFORMATION
                if (proc.IsInvalid || !GetProcessTimes(proc, out start, out exit, out kernel, out user) || exit != 0)
                    return false;
                if (parentStart == 0 && Math.Abs(start - WorkerStart) > 2 * TimeSpan.TicksPerMillisecond) return false;
                if (start < parentStart || starts.ContainsKey(pid)) return true; // Reused parent PID
                if (WorkingSet >= 0) {
                    MemoryCounters memory;
                    if (K32GetProcessMemoryInfo(proc, out memory, (uint)Marshal.SizeOf(typeof(MemoryCounters)))) {
                        WorkingSet += (long)memory.WorkingSet.ToUInt64();
                        PrivateBytes += (long)memory.Private.ToUInt64();
                    } else WorkingSet = PrivateBytes = -1; // Never report a partial tree.
                }
            }
            starts.Add(pid,start);
            cpu += kernel + user;
            List<int> list;
            if (children.TryGetValue(pid,out list))
                foreach (int child in list) if (!ReadTree(child,start,children)) return false;
            return true;
        }

        static Dictionary<int,List<int>> Children(int session, out bool? taskManager) {
            taskManager = null;
            bool? present = false;
            var tree = new Dictionary<int,List<int>>();
            using (var snapshot = CreateToolhelp32Snapshot(2,0)) { // TH32CS_SNAPPROCESS
                var entry = new Entry { Size=(uint)Marshal.SizeOf(typeof(Entry)) };
                if (snapshot.IsInvalid || !Process32First(snapshot,ref entry)) return null;
                do {
                    if (session >= 0 && present != true && String.Equals(entry.Name,"Taskmgr.exe",StringComparison.OrdinalIgnoreCase)) {
                        uint id;
                        if (!ProcessIdToSessionId(entry.Pid,out id)) present = null;
                        else if (id == session) present = true;
                    }
                    List<int> list;
                    if (!tree.TryGetValue(entry.Parent,out list)) tree[entry.Parent] = list = new List<int>();
                    list.Add(entry.Pid);
                } while (Process32Next(snapshot,ref entry));
                if (Marshal.GetLastWin32Error() != 18) return null; // ERROR_NO_MORE_FILES
            }
            taskManager = present;
            return tree;
        }

        internal static Dictionary<int,WorkerCpu> Read(UiJob[] jobs, Dictionary<int,WorkerCpu> before) {
            bool? ignored;
            return Read(jobs,before,-1,out ignored);
        }

        internal static Dictionary<int,WorkerCpu> Read(UiJob[] jobs, Dictionary<int,WorkerCpu> before,
                                                       int session, out bool? taskManager) {
            taskManager = null;
            var result = new Dictionary<int,WorkerCpu>();
            Dictionary<int,List<int>> tree = null;
            foreach (var job in jobs) {
                if (job.Status != "running" || job.WorkerPid <= 0 || job.WorkerStart <= 0) continue;
                if (tree == null && (tree=Children(session,out taskManager)) == null) break;
                var next = new WorkerCpu { WorkerStart=job.WorkerStart, WorkingSet=session < 0 ? -1 : 0 };
                if (!next.ReadTree(job.WorkerPid,0,tree)) continue;
                next.at = Stopwatch.GetTimestamp();
                result[job.WorkerPid] = next;
                WorkerCpu prior;
                if (!before.TryGetValue(job.WorkerPid,out prior) || next.cpu < prior.cpu ||
                    next.starts.Count != prior.starts.Count) continue;
                double seconds = (next.at-prior.at)/(double)Stopwatch.Frequency;
                if (seconds <= 0 || seconds > 4) continue;
                // An arriving/exiting child changes the cumulative total. Start a
                // fresh interval rather than report a fictitious spike or zero.
                bool same = true;
                foreach (var pair in next.starts) {
                    long start;
                    if (!prior.starts.TryGetValue(pair.Key,out start) || start != pair.Value) { same = false; break; }
                }
                if (same) {
                    next.IntervalMs = seconds * 1000;
                    next.Cores = (next.cpu-prior.cpu) / (seconds*TimeSpan.TicksPerSecond);
                }
            }
            return result;
        }
    }

    // Identical movement, number input, scrolling and selection for any catalogue.
    public sealed class ChoiceList
    {
        public readonly string[] Items;
        public readonly int Widest;
        public int Index, Top;
        public string Numbers = "";
        bool currentSelected = true;
        public void ClearSelection() {
            marks.Clear();
            Numbers = "";
            currentSelected = false;
        }
        readonly SortedSet<int> marks = new SortedSet<int>();
        public ChoiceList(string[] items) {
            Items = items ?? new string[0];
            foreach (string item in Items) Widest = Math.Max(Widest, Terminal.Width(item ?? ""));
        }
        public bool HasMarks { get { return marks.Count > 0; } }
        public bool Marked(int i) { return marks.Count == 0 ? currentSelected && i == Index : marks.Contains(i); }
        public int Count { get { return marks.Count == 0 && currentSelected ? Math.Min(1, Items.Length) : marks.Count; } }
        public int[] Selected() {
            if (marks.Count == 0) return Count == 0 ? new int[0] : new int[] { Index };
            var ids = new int[marks.Count];
            marks.CopyTo(ids);
            return ids;
        }
        public void Scroll(int height) {
            Top = Math.Max(0, Math.Min(Math.Min(Top, Index), Items.Length - height));
            if (Index >= Top + height) Top = Index - height + 1;
        }
        public void Move(int step) {
            Numbers = "";
            SetIndex(Terminal.Wrap(Index + step, Items.Length));
        }
        public void Page(int step) {
            Numbers = "";
            SetIndex(Math.Max(0, Math.Min(Items.Length - 1, Index + step)));
        }
        void SetIndex(int next) {
            if (next != Index && !HasMarks) currentSelected = true;
            Index = next;
        }
        public void Toggle() {
            currentSelected = false;
            if (Items.Length != 0 && !marks.Remove(Index)) marks.Add(Index);
        }
        public void All() {
            currentSelected = false;
            bool clear = marks.Count == Items.Length;
            marks.Clear();
            if (!clear) for (int i = 0; i < Items.Length; i++) marks.Add(i);
        }
        public bool Type(char c) {
            if (c == '\b') {
                if (Numbers.Length > 0) Numbers = Numbers.Substring(0, Numbers.Length - 1);
            } else if (c == ',' || c == '，') {
                if (Numbers.Length > 0 && !Numbers.EndsWith(",")) Numbers += ",";
            } else if (c >= '0' && c <= '9') {
                int n;
                if (int.TryParse(Numbers.Substring(Numbers.LastIndexOf(',') + 1) + c, out n)
                    && n > 0 && n <= Items.Length) { Numbers += c; Index = n - 1; }
                else return false;
            }
            return true;
        }
        public void CommitNumbers() {
            if (Numbers.Length == 0) return;
            currentSelected = false;
            marks.Clear();
            foreach (string s in Numbers.TrimEnd(',').Split(',')) marks.Add(int.Parse(s) - 1);
            Numbers = "";
        }
        // The export picker also has a fixed prefix of solved models.
        public ChoiceList Remap(string[] source, int[] previous, int prefix) {
            var names = new string[prefix + source.Length];
            Array.Copy(Items, names, prefix);
            Array.Copy(source, 0, names, prefix, source.Length);
            var list = new ChoiceList(names);
            // If the current file disappeared, place the cursor on its next neighbour.
            // Do not implicitly select that neighbour.
            list.Index = Items.Length == 0 ? 0 : Math.Max(0, names.Length - 1);
            list.currentSelected = false;
            for (int i = 0; i < names.Length; ++i) {
                if (i >= prefix && previous[i-prefix] < 0) continue;
                int old = i < prefix ? i : prefix + previous[i-prefix];
                if (old >= Index) list.Index = Math.Min(list.Index, i);
                if (old == Index) list.currentSelected = currentSelected;
                if (marks.Contains(old)) list.marks.Add(i);
            }
            return list;
        }
    }

    public sealed partial class Terminal : IDisposable
    {
        const string Esc = "\x1b[", Reset = "\x1b[0m";
        // Small areas of colour carry meaning. Headers use blue, the cursor uses mint,
        // while a check mark persists when focus leaves a list.
        const string Canvas = "13;18;26", Surface = "20;28;40", Heading = "26;36;50";
        const string Ink = "223;231;240", Quiet = "148;165;186", Teal = "121;225;197";
        const string Blue = "145;189;255", Amber = "242;190;112", Coral = "255;147;147";
        const string CursorBg = "27;65;64", MarkBg = "21;43;48", HeaderBg = "29;44;67";
        static string Paint(string fg, string bg, bool bold = false) {
            return Esc + (bold ? "1;" : "22;") + "38;2;" + fg + ";48;2;" + bg + "m";
        }
        static readonly string Base = Paint(Ink, Canvas), Muted = Paint(Quiet, Canvas),
            Accent = Paint(Blue, Canvas, true), Cursor = Paint(Teal, CursorBg, true),
            Pick = Paint(Teal, MarkBg), Panel = Paint(Ink, Surface), Subtle = Paint(Quiet, Surface),
            Gold = Paint(Amber, Canvas), Red = Paint(Coral, Canvas, true);
        static readonly string[] Modes = { "求解并导出", "仅求解", "仅导出" };
        const string Product = "COMSOL TUI";
        string[] footerHints;
        string badgeText, summaryTitle, summaryIndex;
        int summaryY;
        int settingsX, settingsWidth;
        readonly object sync = new object();
        readonly BlockingCollection<UiCommand> commands = new BlockingCollection<UiCommand>();
        readonly ManualResetEvent stop = new ManualResetEvent(false);
        readonly string version;
        CpuGroup[] layout;
        CpuGroup[] sample;
        long sampleTick;
        string sampledAt = "";
        Dictionary<int,WorkerCpu> workerCpu = new Dictionary<int,WorkerCpu>();
        // Only this terminal's rows reach the UI. Hiding a result never issues a queue command.
        HashSet<string> dismissed = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        readonly List<int> jobHits = new List<int>();
        UiJob[] snapshot = new UiJob[0], jobs = new UiJob[0];
        string submittedDir, undoDir;
        int firstJob, totalSubmitted = -1, totalEnded = -1;
        ChoiceList models, exports, recipes, archived = new ChoiceList(null);
        ChoiceList Models { get { return mode == 2 ? exports : models; } }
        ChoiceList Current { get { return pane == 1 ? recipes : Models; } }
        int mode, pane, cpu, job, rows = 6, cards = 1, cpuPageSize = 1;
        // The painter records the exact screen coordinates for native mouse input.
        int inset, inner, navX, navY, navWidth, navHeight, navGap;
        int modeY, panelY, itemsY, leftWidth, cpuY, jobY;
        int cpuStart, cpuFirst, cpuLast, cpuWidth, cpuAuto, cpuAutoWidth;
        enum View { Workspace, Progress, Archive }
        View view;
        bool monitor { get { return view == View.Progress; } }
        bool inArchive { get { return view == View.Archive; } }
        bool busy, ready, submitted, invalidNumber, dirty = true, blocks = true;
        string windowHint = "";
        string notice = "", confirmation = "", prompt = "";
        UiCommand pendingConfirmation;
        string tick = "✓", pointer = "›", rule = "━", ellipsis = "…";
        const int Route = 3, AutoArchive = 4, Check = 5, Install = 6, SendFileSetting = 7, ReceiveFileSetting = 8;
        readonly bool[] switches = new bool[Check];
        static readonly string[] options = { "自动更新", "自动检测在线更新", "自动检测离线更新", "下载线路",
            "自动归档已求解完成的模型", "立即检查", "安装并重启" };
        bool settings, checking, installing, history, fileTransfer;
        bool linkPage, linkActive;
        int linkChoice, linkRevision, linkOffset, linkY, linkTop, linkVisible, linkPct=-1;
        string linkTitle="联机", linkNote="正在准备…";
        string[] linkActions=new string[0], linkItems=new string[0];
        bool deviceMenu,remote,linked,remembered,canRemote;
        int deviceIndex,deviceY,deviceX,deviceWidth,deviceStep;
        string latency="";
        Terminal parked;
        public bool Remote {get{lock(sync)return remote;}}
        public void ReportTransfer(string message){lock(sync){if(!busy){notice=message;dirty=true;}}}
        public bool IsDismissed(string dir){lock(sync)return dismissed.Contains(dir);}
        public bool CanRefreshRemote {get{lock(sync)return remote&&!busy&&!invalidNumber&&pendingConfirmation==null;}}
        public void ForgetRemote(){
            lock(sync){
                SwitchDevice(false);
                if(parked!=null){parked.Dispose();parked=null;}
                remembered=linked=canRemote=false;
            }
        }
        public CpuGroup[] LocalSample {get{lock(sync)return remote?parked.sample:sample;}}
        public void SetDevice(bool saved,bool online,bool controller,string ping){
            lock(sync){
                if(remembered==saved&&linked==online&&canRemote==controller&&latency==ping)return;
                remembered=saved;linked=online;canRemote=controller;latency=ping??"";
                if(!online&&remote){sample=null;sampledAt="";}
                dirty=true;
            }
        }
        static void Exchange<T>(ref T here,ref T there){T temp=here;here=there;there=temp;}
        public void SwitchDevice(bool next){
            lock(sync){
                if(next==remote){Notify("");return;}
                if(next&&(!linked||!canRemote)){Notify("远程连接已断开");return;}
                if(parked==null)parked=new Terminal(version,layout);
                Exchange(ref models,ref parked.models);
                Exchange(ref exports,ref parked.exports);
                Exchange(ref recipes,ref parked.recipes);
                Exchange(ref archived,ref parked.archived);
                Exchange(ref sample,ref parked.sample);
                Exchange(ref sampleTick,ref parked.sampleTick);
                Exchange(ref sampledAt,ref parked.sampledAt);
                Exchange(ref workerCpu,ref parked.workerCpu);
                Exchange(ref layout,ref parked.layout);
                Exchange(ref dismissed,ref parked.dismissed);
                Exchange(ref snapshot,ref parked.snapshot);
                Exchange(ref jobs,ref parked.jobs);
                Exchange(ref submittedDir,ref parked.submittedDir);
                Exchange(ref undoDir,ref parked.undoDir);
                Exchange(ref firstJob,ref parked.firstJob);
                Exchange(ref totalSubmitted,ref parked.totalSubmitted);
                Exchange(ref totalEnded,ref parked.totalEnded);
                Exchange(ref mode,ref parked.mode);
                Exchange(ref pane,ref parked.pane);
                Exchange(ref cpu,ref parked.cpu);
                Exchange(ref job,ref parked.job);
                Exchange(ref cpuStart,ref parked.cpuStart);
                Exchange(ref view,ref parked.view);
                Exchange(ref submitted,ref parked.submitted);
                Exchange(ref invalidNumber,ref parked.invalidNumber);
                Exchange(ref history,ref parked.history);
                Exchange(ref records,ref parked.records);
                Exchange(ref record,ref parked.record);
                remote=next;settings=linkPage=deviceMenu=false;
                confirmation="";pendingConfirmation=null;
                Notify("");
            }
        }
        public void SetRemoteCpu(CpuGroup[] groups){
            lock(sync){
                if(!remote||!linked||groups==null||groups.Length==0)return;
                layout=groups;if(cpu>layout.Length)cpu=0;
                SetSample(groups);
            }
        }
        string DeviceName {get{return remote?"远程计算":"本机计算";}}
        string DeviceLine(int i){
            if(i==0)return (remote?"   ":" "+tick+" ")+"本机计算";
            if(i==1)return (remote?" "+tick+" ":"   ")+"远程计算   "+(linked&&canRemote?latency:remembered?"离线":"未配对");
            return remembered?"   连接设置":"   ＋ 添加设备";
        }
        void DeviceKey(ConsoleKey key,bool shift){
            if(key==ConsoleKey.Escape)deviceMenu=false;
            if(key==ConsoleKey.W||key==ConsoleKey.UpArrow||key==ConsoleKey.Tab&&shift)deviceIndex=Wrap(deviceIndex-1,3);
            else if(key==ConsoleKey.S||key==ConsoleKey.DownArrow||key==ConsoleKey.Tab)deviceIndex=Wrap(deviceIndex+1,3);
            else if(key==ConsoleKey.Enter){
                deviceMenu=false;
                if(deviceIndex==2||deviceIndex==1&&(!linked||!canRemote)){
                    linkPage=true;commands.Add(new UiCommand{Kind="Link",Mode=-1});
                }else if(remote!=(deviceIndex==1)) Send(new UiCommand{Kind="Switch",Mode=deviceIndex});
            }
            dirty=true;
        }
        void DevicePanel(List<string> lines,int h){
            deviceWidth=Math.Min(inner,34);
            deviceX=Math.Max(0,inner-deviceWidth);
            deviceY=navHeight;
            deviceStep=windowHint!=""&&h>=18?2:1;
            if(windowHint!="")return;
            for(int i=0;i<3;i++){
                while(lines.Count<=deviceY+i*deviceStep)lines.Add("");
                lines[deviceY+i*deviceStep]=Spaces(deviceX)+(deviceIndex==i?Cursor:Panel)+Fit(DeviceLine(i),deviceWidth);
            }
        }
        string LinkBadge { get {
            if(linkItems.Length>0)return "待确认";

            if(remote&&!linked)return "远程 · 离线";
            return DeviceName+(remembered&&canRemote?" ▾":"");
        } }
        string linkStage="";
        public void SetLink(int revision,string title,string detail,string[] actions,string[] files,int percent,bool active=false,string stage="",int focus=-1) {
            lock(sync) {
                linkActive=active;
                if(linkStage!=stage||(stage!="policy"&&stage!="waiting"))linkChoice=linkOffset=linkTop=0;
                if(focus>=0)linkChoice=focus;
                if(stage=="review")linkChoice=1;
                linkStage=stage;
                linkChoice=Math.Min(linkChoice,Math.Max(0,actions.Length-1));
                linkRevision=revision;linkTitle=title;linkNote=detail;linkActions=actions;linkItems=files;linkPct=percent;
                dirty=true;
            }
        }
        void OpenLink(int section){
            if(busy||installing)return;
            deviceMenu=false;linkPage=true;
            if(section==3&&!remembered){
                commands.Add(new UiCommand{Kind="Link",Mode=-1});
            }else Send(new UiCommand{Kind="Link",Mode=linkRevision,Groups=new[]{0,section}});
        }
        bool routeGrid;
        int campusCount;
        bool routeSection {get{return linkStage=="routes"||linkStage=="routeAddress"||linkStage=="newAddress"||remembered&&linkStage=="address";}}
        bool accessSection {get{return linkStage=="policy"||linkStage=="browse"&&linkTitle!="发送模型"&&linkTitle!="发送结果文件夹";}}
        int sideCount {get{return remembered&&height>=20?4:2;}}
        void LinkKey(ConsoleKey key,bool shift) {
            int step=key==ConsoleKey.UpArrow || key==ConsoleKey.W || key==ConsoleKey.Tab && shift ? -1 :
                key==ConsoleKey.DownArrow || key==ConsoleKey.S || key==ConsoleKey.Tab ? 1 : 0;
            if(linkActions.Length==0)return;
            if(routeGrid&&(key==ConsoleKey.LeftArrow||key==ConsoleKey.RightArrow)){
                if(key==ConsoleKey.LeftArrow&&linkChoice>=campusCount)linkChoice=Math.Min(campusCount-1,linkChoice-campusCount);
                if(key==ConsoleKey.RightArrow&&linkChoice<campusCount)linkChoice=Math.Min(linkActions.Length-1,linkChoice+campusCount);
                return;
            }
            if(step!=0){
                if(routeGrid&&key!=ConsoleKey.Tab){
                    int off=linkChoice>=campusCount?campusCount:0;
                    linkChoice=off+Wrap(linkChoice-off+step,off==0?campusCount:linkActions.Length-campusCount);
                }else linkChoice=Wrap(linkChoice+step,linkActions.Length);
            }
            if(key==ConsoleKey.Home)linkChoice=0;
            if(key==ConsoleKey.End)linkChoice=linkActions.Length-1;
            if(linkItems.Length==0&&(key==ConsoleKey.PageDown||key==ConsoleKey.PageUp))
                linkChoice=Math.Max(0,Math.Min(linkActions.Length-1,linkChoice+(key==ConsoleKey.PageUp?-1:1)*Math.Max(1,linkCount)));
            if(key==ConsoleKey.PageDown || key==ConsoleKey.PageUp)
                linkOffset=Math.Max(0,Math.Min(Math.Max(0,linkItems.Length-linkVisible),linkOffset+(key==ConsoleKey.PageUp?-1:1)*linkVisible));
            if(key==ConsoleKey.Enter&&linkStage=="ready"&&canRemote&&linkChoice==0){
                if(!linked){notice="远程连接已断开";return;}
                linkPage=settings=false;
                if(!remote)Send(new UiCommand{Kind="Switch",Mode=1});
                else ActivateTab(View.Workspace);
                return;
            }
            if((key==ConsoleKey.Enter||key==ConsoleKey.Spacebar&&linkStage=="browse") && linkChoice<linkActions.Length)
                Send(new UiCommand{Kind="Link",Mode=linkRevision,Groups=new[]{linkChoice,key==ConsoleKey.Enter?0:2}});
        }
        int settingsSide,linkCount,linkStep;
        void SettingsArea(){
            settingsWidth=windowHint.Length==0?inner:Math.Min(inner,106);
            settingsX=(inner-settingsWidth)/2;
            settingsSide=windowHint.Length!=0 && inner>=72?21:0;
        }
        void LinkPanel(List<string> lines,int h) {
            SettingsArea();
            lines.Add(Section(true,"设置   /   远程连接",linked?"在线  ":remembered?"已配对  ":"",inner));
            if(h>=17)lines.Add("");
            settingY=lines.Count;
            lines.Add(Accent+Fit("  "+linkTitle,inner));
            lines.Add(Muted+Fit("  "+linkNote,inner));
            if(h>=19)lines.Add("");
            linkStep=h-lines.Count>=linkActions.Length*2+3 && linkActions.Length<=10 ?2:1;
            linkCount=Math.Min(linkActions.Length,Math.Max(1,(h-3-lines.Count)/linkStep));
            linkTop=Math.Min(Math.Min(linkChoice,Math.Max(0,linkActions.Length-linkCount)),Math.Max(linkTop,linkChoice-linkCount+1));
            linkY=lines.Count;
            campusCount=0;
            while(campusCount<linkActions.Length&&linkActions[campusCount].StartsWith("校园  ·  "))campusCount++;
            int cards=Math.Max(campusCount,linkActions.Length-campusCount);
            routeGrid=linkStage=="routes"&&windowHint!=""&&settingsWidth-settingsSide>=68&&
                campusCount>0&&campusCount<linkActions.Length&&h-linkY>=cards+6;
            if(routeGrid){
                linkY+=3;linkStep=h-linkY>=cards*2+3?2:1;linkTop=0;linkCount=linkActions.Length;
                while(lines.Count<linkY+cards*linkStep)lines.Add("");
                return;
            }
            for(int i=linkTop;i<linkTop+linkCount;i++){
                lines.Add((i==linkChoice?Cursor:Panel)+Fit((i==linkChoice?" "+pointer+" ":"   ")+linkActions[i],inner));
                if(linkStep==2)lines.Add("");
            }
            if(linkPct>=0){
                int w=inner-9, filled=w*linkPct/100;
                lines.Add(Accent+"  "+new String('━',filled)+Muted+new String('─',w-filled)+" "+linkPct+"%");
            }
            linkVisible=Math.Max(1,h-2-lines.Count);
            linkOffset=Math.Min(linkOffset,Math.Max(0,linkItems.Length-linkVisible));
            for(int i=linkOffset;i<Math.Min(linkItems.Length,linkOffset+linkVisible);i++)
                lines.Add(Muted+Name("  "+(i+1)+"  "+linkItems[i],inner));
        }
        string repository = "未检测", updateVersion = "", updateMessage = "";
        int setting, settingY, settingStep, badgeX, badgeY, record, recordY, recordCount;
        UiJob[] records = new UiJob[0];
        public void SetUpdates(bool auto, bool online, bool offline, string repo, string available,
                               string message, bool working, bool updating, bool mirror = false, bool autoArchive = false) {
            lock (sync) {
                switches[0] = auto; switches[1] = online; switches[2] = offline; switches[Route] = mirror;
                switches[AutoArchive] = autoArchive;
                repository = repo ?? "";
                updateVersion = available ?? "";
                updateMessage = message ?? "";
                setting = ClampSetting(setting);
                checking = working;
                installing = updating;
                dirty = true;
            }
        }
        public bool ReserveInstall() {
            lock (sync) {
                if (busy || installing || pendingConfirmation != null || linkActive) return false;
                installing = dirty = true;
                return true;
            }
        }
        int SettingCount { get { return updateVersion.Length != 0 ? options.Length : options.Length - 1; } }
        int[] SettingIds() {
            var ids = new List<int>();
            for (int i = 0; i < SettingCount; i++) ids.Add(i);
            if (fileTransfer) { ids.Add(SendFileSetting); ids.Add(ReceiveFileSetting); }
            return ids.ToArray();
        }
        int ClampSetting(int value) {
            int[] ids = SettingIds();
            if (Array.IndexOf(ids, value) >= 0) return value;
            return ids.Length == 0 ? 0 : ids[ids.Length - 1];
        }
        public void SetFileTransfer(bool enabled) {
            lock (sync) {
                if (fileTransfer == enabled) return;
                fileTransfer = enabled;
                setting = ClampSetting(setting);
                dirty = true;
            }
        }
        static bool IsSwitch(int i) { return i < Check && i != Route; }
        static string SettingLabel(int i) {
            if (i == SendFileSetting) return "发送文件到计算端";
            if (i == ReceiveFileSetting) return "接收计算端文件";
            return options[i];
        }
        string SettingValue(int i) {
            if (i >= options.Length) return "选择文件…";
            if (i == Route) return switches[i] ? "镜像优先" : "GitHub 直连";
            if (i == Check) return checking && !installing ? "检查中…" : "Enter";
            if (i == Install) return installing ? "更新中…" : "v" + updateVersion;
            return switches[i] ? "开" : "关";
        }
        public string SelectedDir { get { lock (sync) return submittedDir ?? (job < jobs.Length ? jobs[job].Dir : ""); } }
        public string[] Dismissed() { lock (sync) return new List<string>(dismissed).ToArray(); }
        public void SetHistory(UiJob[] rows) {
            lock (sync) {
                records = rows;
                record = 0;
                notice = "";
                busy = false;
                dirty = true;
            }
        }
        void ToggleSettings() {
            if (busy || installing) return;
            settings = !settings;
            setting = SettingCount - 1;
            notice = "";
            dirty = true;
        }
        void SettingAction() {
            if (busy || installing) return;
            if (setting >= options.Length) {
                if (!fileTransfer) return;
                Send(new UiCommand { Kind = setting == SendFileSetting ? "SendFile" : "ReceiveFile" });
                return;
            }
            if (setting==Install && linkActive) {notice="请先断开联机再安装更新";dirty=true;return;}
            if (setting < switches.Length) Send(new UiCommand { Kind = "Toggle", Mode = setting });
            else if (!checking && setting == Install && updateVersion.Length != 0) Send(new UiCommand { Kind = "Install" });
            else if (!checking) Send(new UiCommand { Kind = "Check" });
        }
        void ToggleHistory() {
            if (busy || installing) return;
            history = !history;
            if (history) Send(new UiCommand { Kind = "History" });
            dirty = true;
        }
        Thread input, sampler;
        public Terminal(string cliVersion, CpuGroup[] groups) {
            version = cliVersion;
            layout = groups;
            SetCatalog(null, null, null);
            ready = false;
        }
        public void SetCatalog(string[] source, string[] solved, string[] choices) {
            lock (sync) {
                models = new ChoiceList(source);
                // Already solved files first, then raw models with existing solutions.
                var all = new List<string>(solved ?? new string[0]);
                all.AddRange(models.Items);
                exports = new ChoiceList(all.ToArray());
                if (submitted) { models.ClearSelection(); exports.ClearSelection(); }
                recipes = new ChoiceList(choices);
                ready = dirty = true;
            }
        }
        public void RefreshCatalog(string[] source, string[] solved, string[] choices, int[] oldSources, int[] oldExports) {
            lock (sync) {
                // Resolve typed numbers against the list the user actually saw.
                if (invalidNumber) Current.ClearSelection();
                else Current.CommitNumbers();
                invalidNumber = false;
                var all = new List<string>(solved);
                all.AddRange(source);
                var positions = new Dictionary<string,int>(StringComparer.OrdinalIgnoreCase);
                for (int i = 0; i < recipes.Items.Length; i++) positions[recipes.Items[i]] = i;
                int[] oldRecipes = Array.ConvertAll(choices, name => {
                    int index;
                    return positions.TryGetValue(name, out index) ? index : -1;
                });
                models = models.Items.Length == 0 && !submitted ? new ChoiceList(source) : models.Remap(source, oldSources, 0);
                exports = exports.Items.Length == 0 && !submitted ? new ChoiceList(all.ToArray()) : exports.Remap(all.ToArray(), oldExports, 0);
                recipes = recipes.Items.Length == 0 ? new ChoiceList(choices) : recipes.Remap(choices, oldRecipes, 0);
                dirty = true;
            }
        }
        void SelectJob(string dir) {
            jobs = dismissed.Count == 0 ? snapshot : Array.FindAll(snapshot, j => !dismissed.Contains(j.Dir));
            int selected = Array.FindIndex(jobs, j => j.Dir == dir);
            job = selected >= 0 ? selected : Math.Max(0, Math.Min(job, jobs.Length - 1));
            if (monitor) dirty = true;
        }
        public bool UpdateSources(string[] source, int[] previous) {
            lock (sync) {
                // A queued command or an unfinished number refers to the old indices.
                if (busy || pendingConfirmation != null || models.Numbers.Length > 0 || exports.Numbers.Length > 0) return false;
                exports = exports.Remap(source, previous, exports.Items.Length - models.Items.Length);
                models = models.Remap(source, previous, 0);
                dirty = true;
                return true;
            }
        }
        public void SetArchive(string[] entries) {
            lock (sync) {
                archived = new ChoiceList(entries);
                Notify("");
            }
        }
        public bool ViewingArchive { get { lock (sync) return inArchive; } }
        public bool UpdateArchive(string[] entries, int[] previous) {
            lock (sync) {
                if (busy || pendingConfirmation != null || archived.Numbers.Length > 0) return false;
                archived = archived.Remap(entries, previous, 0);
                dirty = true;
                return true;
            }
        }
        public void SetJobs(UiJob[] next, int total = -1, int ended = -1) {
            lock (sync) {
                string dir = submittedDir ?? (job < jobs.Length ? jobs[job].Dir : null);
                // The polling thread reuses the array and replaces live rows on each tick.
                snapshot = next == null ? new UiJob[0] : (UiJob[])next.Clone();
                if(remote && history){
                    string previous=record>=0 && record<records.Length ? records[record].Dir : null;
                    records=Array.FindAll(snapshot,j=>j.Status=="done"||j.Status=="failed"||j.Status=="killed");
                    record=Math.Max(0,Array.FindIndex(records,j=>j.Dir==previous));
                    dirty=true;
                }
                totalSubmitted = total < 0 ? snapshot.Length : total;
                totalEnded = ended;
                SelectJob(dir);
                submittedDir = null;
            }
        }
        void ActivateTab(View target) {
            Page(target);
            if (target == View.Workspace && ready && !installing)
                Send(new UiCommand { Kind = "Refresh", PreserveSelection = true });
        }
        void Page(View target) {
            if (target == View.Archive && (busy || installing || !ready)) return;
            if (!busy) notice = confirmation = "";
            settings = history = false;
            if (view != target) {
                if (view == View.Workspace) {
                    if (invalidNumber) Current.ClearSelection();
                    else Current.CommitNumbers();
                }
                invalidNumber = false;
            }
            view = target;
            if (inArchive) {
                archived = new ChoiceList(null);
                Send(new UiCommand { Kind = "ListArchive" });
            }
            dirty = true;
        }
        public void SetSample(CpuGroup[] next) {
            lock (sync) {
                sample = next;
                sampleTick = Stopwatch.GetTimestamp();
                sampledAt = next == null ? "" : DateTime.Now.ToString("HH:mm:ss",CultureInfo.InvariantCulture);
                dirty = true;
            }
        }
        void ExpireSample() {
            if ((sample == null && workerCpu.Count == 0) || Stopwatch.GetTimestamp()-sampleTick < 4*Stopwatch.Frequency) return;
            sample = null;
            sampledAt = "";
            workerCpu = new Dictionary<int,WorkerCpu>();
            dirty = true;
        }
        public void Notify(string message) {
            lock (sync) {
                busy = false;
                notice = message ?? "";
                confirmation = "";
                dirty = true;
            }
        }
        public void Submitted(string firstDir, bool stayOnCreate = false, int count = 1) {
            lock (sync) {
                busy = false;
                // A previous submission must never arm a second one, even across modes or F5.
                models.ClearSelection();
                exports.ClearSelection();
                invalidNumber = false;
                submitted = true;
                submittedDir = firstDir;
                pane = 0;
                Page(stayOnCreate ? View.Workspace : View.Progress);
                if (stayOnCreate) confirmation = "已提交 " + count + " 个作业    P 查看进度";
            }
        }
        public bool Watching { get { lock (sync) return !remote && monitor; } }
        public UiCommand Next(int ms) {
            UiCommand command;
            return commands.TryTake(out command, ms) ? command : null;
        }
        public static int Wrap(int i, int n) { return n == 0 ? 0 : ((i % n) + n) % n; }
        void SwitchPane(int step) {
            do { pane = Wrap(pane + step, 3); } while (mode == 1 && pane == 1);
        }
        void Send(UiCommand cmd) {
            if (busy) return;
            if(remote && cmd.Kind!="Switch" && cmd.Kind!="Link" && cmd.Kind!="Toggle" && cmd.Kind!="Install" && cmd.Kind!="Check"){
                cmd.Remote=true;
                if(!linked){notice="远程连接已断开，已保留上次进度";return;}
                if(cmd.Kind=="Kill"||cmd.Kind=="Archive"||cmd.Kind=="Restore"){notice="请在计算端管理此项";return;}
            }
            busy = true;
            notice = cmd.Kind == "Submit" ? "正在提交…" : "正在处理…";
            commands.Add(cmd);
        }
        void Submit(bool stayOnCreate) {
            ExpireSample();
            Models.CommitNumbers();
            recipes.CommitNumbers();
            if (Models.Count == 0) {
                pane = 0;
                notice = Models.Items.Length == 0 ? "没有可用模型" : "请重新选择模型   空格选中当前行";
                return;
            }
            if (mode != 1 && recipes.Count == 0) { pane = 1; notice = recipes.Items.Length == 0 ? "没有可用配方" : "请选择配方"; return; }
            Send(new UiCommand {
                Kind = "Submit", StayOnCreate = stayOnCreate, Mode = mode, Models = Models.Selected(),
                Recipes = mode == 1 ? new int[0] : recipes.Selected(),
                Policy = cpu != 0 ? "batch-manual" : Models.Count > 1 ? "initial-auto" : "legacy-auto",
                Groups = cpu == 0 ? new int[0] : new int[] { layout[cpu - 1].Id }, Sample = sample
            });
        }
        public void Key(ConsoleKey key, char ch, bool shift, bool ctrl) {
            lock (sync) {
                dirty = true;
                if (pendingConfirmation != null) {
                    if (key == ConsoleKey.Y) Send(pendingConfirmation);
                    pendingConfirmation = null;
                    return;
                }
                if (!busy) notice = confirmation = "";
                if (key == ConsoleKey.Q || (ctrl && key == ConsoleKey.C)) {
                    if (!busy && !installing) commands.Add(new UiCommand { Kind = "Quit" });
                    return;
                }
                if(ctrl && key==ConsoleKey.D && !busy && !installing){
                    if(!remembered||!canRemote||linkItems.Length>0){
                        deviceMenu=false;
                        Key(ConsoleKey.F3,(char)0,false,false);
                        return;
                    }
                    deviceMenu=!deviceMenu;deviceIndex=remote?0:1;return;
                }
                if(remembered && (key==ConsoleKey.F4||key==ConsoleKey.F6)){
                    OpenLink(key==ConsoleKey.F4?4:5);return;
                }
                if(deviceMenu){DeviceKey(key,shift);return;}
                if (key==ConsoleKey.F3 && !busy && !installing) {
                    if(remembered&&(routeSection||accessSection)){OpenLink(3);return;}
                    linkPage=!linkPage;
                    if(linkPage)commands.Add(new UiCommand{Kind="Link",Mode=-1});
                    return;
                }
                if(linkPage) {
                    if(key==ConsoleKey.LeftArrow&&!routeGrid)key=ConsoleKey.Escape;
                    if((key==ConsoleKey.Escape||key==ConsoleKey.Backspace)&&
                       (linkStage=="browse"||linkStage=="policy"||linkStage=="routes"||linkStage=="routeAddress"||
                        linkStage=="invite"||linkStage=="newAddress"||linkStage=="error"||linkStage=="closed"||
                        linkStage=="address"||linkStage=="grant"||linkStage=="forget"||linkStage=="review"||linkStage=="receive"))
                        Send(new UiCommand{Kind="Link",Mode=linkRevision,Groups=new[]{linkChoice,1}});
                    else if(key==ConsoleKey.Escape||key==ConsoleKey.Backspace)linkPage=false;
                    else if(key==ConsoleKey.F2){linkPage=false;settings=true;setting=SettingCount-1;}
                    else if(!busy)LinkKey(key,shift);
                    return;
                }
                if (key == ConsoleKey.P) { Page(View.Progress); return; }
                if (key == ConsoleKey.N) { ActivateTab(View.Workspace); return; }
                if (key == ConsoleKey.G) { Page(View.Archive); return; }
                if (key == ConsoleKey.F2 || (settings && key == ConsoleKey.Escape)) { ToggleSettings(); return; }
                int step = key == ConsoleKey.UpArrow || key == ConsoleKey.LeftArrow || key == ConsoleKey.W ? -1 :
                    key == ConsoleKey.DownArrow || key == ConsoleKey.RightArrow || key == ConsoleKey.S ? 1 : 0;
                int pg = key == ConsoleKey.PageUp ? -1 : key == ConsoleKey.PageDown ? 1 : 0;
                if (settings) {
                    if (key == ConsoleKey.Tab) step = shift ? -1 : 1;
                    if(key==ConsoleKey.RightArrow||key==ConsoleKey.LeftArrow){Key(ConsoleKey.F3,(char)0,false,false);return;}
                    if (step != 0) {
                        int[] ids = SettingIds();
                        int at = Array.IndexOf(ids, setting);
                        if (at >= 0 && ids.Length != 0) setting = ids[Wrap(at + step, ids.Length)];
                    }
                    if (key == ConsoleKey.Enter || key == ConsoleKey.Spacebar) SettingAction();
                    return;
                }
                if (monitor) {
                    if (key == ConsoleKey.H || (history && key == ConsoleKey.Escape)) { ToggleHistory(); return; }
                    if (key == ConsoleKey.Escape) { Page(View.Workspace); return; }
                    if (history) {
                        if (key == ConsoleKey.Tab) step = shift ? -1 : 1;
                        if (step != 0) record = Wrap(record + step, records.Length);
                        if (pg != 0) record = Math.Max(0, Math.Min(records.Length - 1, record + pg * recordCount));
                        if (key == ConsoleKey.Home) record = 0;
                        if (key == ConsoleKey.End) record = Math.Max(0, records.Length - 1);
                        return;
                    }
                    if (submittedDir != null) return;
                    if (!busy && key == ConsoleKey.U && undoDir != null) {
                        dismissed.Remove(undoDir);
                        SelectJob(undoDir);
                        undoDir = null;
                        return;
                    }
                    if (jobs.Length == 0) return;
                    if (key == ConsoleKey.Tab) step = shift ? -1 : 1;
                    if (step != 0) job = Wrap(job + step, jobs.Length);
                    if (pg != 0) job = Math.Max(0, Math.Min(jobs.Length - 1, job + pg * cards));
                    if (key == ConsoleKey.Home) job = 0;
                    if (key == ConsoleKey.End) job = jobs.Length - 1;
                    if (busy || installing) return;
                    if(remote && jobs[job].MonitorOnly && (key==ConsoleKey.D||key==ConsoleKey.O)){
                        notice="仅同步进度。请在计算端发送结果文件夹。";return;
                    }
                    if(remote && key==ConsoleKey.O && jobs[job].Status=="done"){
                        Send(new UiCommand{Kind="OpenResult",JobDir=jobs[job].Dir});return;
                    }
                    if(remote && key==ConsoleKey.D && !ctrl && jobs[job].Status=="done"){
                        Send(new UiCommand{Kind="Download",JobDir=jobs[job].Dir});return;
                    }
                    if (key == ConsoleKey.Delete && jobs[job].CanDismiss) {
                        undoDir = jobs[job].Dir;
                        dismissed.Add(undoDir);
                        SelectJob(null);
                        notice = "已从本页移除   U 撤销";
                    } else if (key == ConsoleKey.K && jobs[job].Status == "running") {
                        pendingConfirmation = new UiCommand { Kind = "Kill", JobDir = jobs[job].Dir };
                        prompt = " Y 确认终止 / 其他键取消   " + jobs[job].Name;
                    } else if (key == ConsoleKey.R && jobs[job].CanArchive) {
                        pendingConfirmation = new UiCommand { Kind = "Archive", JobDir = jobs[job].Dir };
                        prompt = " Y 归档源文件 / 其他键取消   " + jobs[job].SourceName;
                    }
                    return;
                }
                if (!ready || busy || installing) return;
                var list = inArchive ? archived : Current;
                if (invalidNumber) {
                    if (key != ConsoleKey.Backspace && key != ConsoleKey.Escape) {
                        notice = "编号越界，按退格修正或 Esc 清除";
                        return;
                    }
                    invalidNumber = false;
                    if (key == ConsoleKey.Escape) list.Numbers = "";
                    return;
                }
                if (key == ConsoleKey.Escape) {
                    if (list.Numbers.Length != 0) list.Numbers = "";
                    else if (inArchive) Page(View.Workspace);
                    else if (pane > 0) SwitchPane(-1);
                    return;
                }
                if (key == ConsoleKey.F5) { Send(new UiCommand { Kind = inArchive ? "ListArchive" : "Refresh" }); return; }
                if (inArchive) {
                    if (key == ConsoleKey.Enter || key == ConsoleKey.R) {
                        list.CommitNumbers();
                        int[] ids = list.Selected();
                        if (ids.Length == 0) { notice = "请选择要恢复的模型"; return; }
                        pendingConfirmation = new UiCommand { Kind = "Restore", Models = ids };
                        prompt = " Y 恢复 " + ids.Length + " 项到工作区 / 其他键取消   " + list.Items[ids[0]];
                    } else ListKey(list, key, ch, step, pg);
                    return;
                }
                if (key == ConsoleKey.M) {
                    Current.CommitNumbers();
                    mode = Wrap(mode + (shift ? -1 : 1), 3);
                    if (mode == 1 && pane == 1) pane = 2;
                    return;
                }
                if (key == ConsoleKey.Enter) { Submit(ctrl); return; }
                if (key == ConsoleKey.Tab) {
                    Current.CommitNumbers();
                    SwitchPane(shift ? -1 : 1);
                    return;
                }
                if (pane == 2) {
                    if (step != 0) cpu = Wrap(cpu + step, layout.Length + 1);
                    if (pg != 0) {
                        int target = cpu == 0 && pg > 0 ? cpuPageSize + 1 : cpu + pg * cpuPageSize;
                        cpu = Math.Max(0, Math.Min(layout.Length, target));
                    }
                    if (key == ConsoleKey.Home) cpu = 0;
                    if (key == ConsoleKey.End) cpu = layout.Length;
                    return;
                }
                if (pane == 0 && key == ConsoleKey.R) {
                    list.CommitNumbers();
                    int[] ids = list.Selected();
                    if (ids.Length == 0) { notice = "请先选择要归档的模型"; return; }
                    int offset = mode == 2 ? exports.Items.Length - models.Items.Length : 0;
                    if (ids[0] < offset) { notice = "仅归档源模型，请取消选择 solved/ 中的文件"; return; }
                    for (int i = 0; i < ids.Length; ++i) ids[i] -= offset;
                    pendingConfirmation = new UiCommand { Kind = "Archive", Models = ids };
                    prompt = " Y 归档 " + ids.Length + " 项 / 其他键取消   " + models.Items[ids[0]];
                    return;
                }
                ListKey(list, key, ch, step, pg);
            }
        }
        void ListKey(ChoiceList list, ConsoleKey key, char ch, int step, int pg) {
            if (step != 0) list.Move(step);
            else if (pg != 0) list.Page(pg * rows);
            else if (key == ConsoleKey.Home || key == ConsoleKey.End) list.Page(key == ConsoleKey.Home ? -list.Items.Length : list.Items.Length);
            else if (key == ConsoleKey.Spacebar) { list.CommitNumbers(); list.Toggle(); }
            else if (key == ConsoleKey.A) { list.Numbers = ""; list.All(); }
            else if (!list.Type(key == ConsoleKey.Backspace ? '\b' : ch)) {
                invalidNumber = true;
                notice = "编号越界，按退格修正或 Esc 清除";
            }
        }

        static string Spaces(int n) { return new string(' ', Math.Max(0, n)); }
        static int Cells(char c) {
            return c >= 0x1100 && (c <= 0x115f || (c >= 0x2e80 && c <= 0xa4cf) ||
                (c >= 0xac00 && c <= 0xd7a3) || (c >= 0xf900 && c <= 0xfaff) ||
                (c >= 0xfe10 && c <= 0xfe6f) || (c >= 0xff01 && c <= 0xff60) ||
                (c >= 0xffe0 && c <= 0xffe6)) ? 2 : 1;
        }
        internal static int Width(string s) {
            int w = 0;
            foreach (char c in s) w += Cells(c);
            return w;
        }
        // File names and log lines are data. Never pass embedded terminal controls through.
        string Fit(string s, int size) {
            if (size < 1) return "";
            if (s == null) return Spaces(size);
            var b = new StringBuilder();
            int used = 0;
            foreach (char c in s) {
                if (used + Cells(c) > size) {
                    while (used >= size && b.Length != 0) { used -= Cells(b[b.Length - 1]); b.Length--; }
                    b.Append(ellipsis); used++;
                    break;
                }
                b.Append(char.IsControl(c) || char.IsSurrogate(c) ? ' ' : c);
                used += Cells(c);
            }
            return b.Append(Spaces(size - used)).ToString();
        }
        public static string Duration(double seconds) {
            if (seconds < 0) return "--";
            if (seconds < 60) return seconds == 0 ? "0m" : "<1m";
            long m = (long)Math.Round(seconds / 60.0, MidpointRounding.AwayFromZero);
            return ((m >= 1440 ? m / 1440 + "d " : "") + (m / 60 % 24 > 0 ? m / 60 % 24 + "h " : "") +
                (m % 60 > 0 ? m % 60 + "m" : "")).TrimEnd();
        }
        public static string Due(DateTime at, double seconds) {
            if (seconds < 0 || at == DateTime.MinValue || seconds >= (DateTime.MaxValue - at.ToUniversalTime()).TotalSeconds)
                return "@--:--";
            DateTime t = at.ToUniversalTime().AddSeconds(seconds).ToLocalTime();
            int days = (t.Date - at.Date).Days;
            string s = "@" + t.ToString("HH:mm", CultureInfo.InvariantCulture);
            if (days > 0) {
                s += "⁺";
                foreach (char c in days.ToString(CultureInfo.InvariantCulture)) s += "⁰¹²³⁴⁵⁶⁷⁸⁹"[c - '0'];
            }
            return s;
        }
        int Load(int idx) {
            if (sample == null || sample.Length == 0 || idx >= sample.Length) return -1;
            double count = 0, idle = 0;
            foreach (var g in sample) if (idx == -1 || g.Id == idx) { count += g.Count; idle += g.Idle; }
            return count == 0 ? -1 : (int)Math.Round(100 * (1 - idle / count), MidpointRounding.AwayFromZero);
        }
        string Usage(int i) { int n = Load(i); return n < 0 ? "--%" : n + "%"; }
        string SampleLabel {
            get { return monitor && inner >= 60 ? "采样 " + (sample == null ? "--:--:--" : sampledAt) : ""; }
        }
        string JobCpu(UiJob j) {
            string group = j.Group < 0 ? "" : "G" + j.Group;
            if (j.Status != "running") return group;
            WorkerCpu reading;
            string cores = "--";
            if (workerCpu.TryGetValue(j.WorkerPid,out reading) && reading.WorkerStart == j.WorkerStart && reading.Cores >= 0)
                cores = reading.Cores.ToString("0.0",CultureInfo.InvariantCulture);
            return (group.Length == 0 ? "" : group + "  ") + "作业 " + cores + " 核";
        }
        // Pad/truncate at terminal cell boundaries; keep identifying suffixes of long model names.
        string Name(string text, int size) {
            if (size < 13 || Width(text ?? "") <= size) return Fit(text, size);
            int from = text.Length, suffix = 0;
            while (from > 0 && suffix + Cells(text[from - 1]) <= size / 2 - 1)
                suffix += Cells(text[--from]);
            return Fit(text, size - suffix) + Fit(text.Substring(from), suffix);
        }

        // The console and desktop use the same geometry for tab labels and pointer hits.
        static readonly string[] PageKeys = { "N", "P", "G" };
        string TabName(View tab) {
            if (tab == View.Workspace) return "工作区";
            if (tab == View.Progress) return navWidth >= 14 ? "作业进度" : "进度";
            return navWidth >= 14 ? "模型归档" : "归档";
        }
        string TabLabel(View tab) {
            bool current = !linkPage && !settings && view == tab;
            string label = TabName(tab);
            int gap = navWidth >= 9 ? 2 : 1;
            int spare = navWidth - Width(label) - 1 - gap;
            int padding = spare / 2;
            string bg = current ? HeaderBg : Canvas;
            return Paint(current ? Blue : Quiet,bg,true) + Spaces(padding) + PageKeys[(int)tab] +
                Paint(current ? Ink : Quiet,bg,true) + Spaces(gap) + label + Spaces(spare - padding);
        }
        void Header(List<string> lines, int h) {
            int reserve = inner >= 84 ? 22 : inner >= 66 ? 17 : Product.Length;
            string right = inner - reserve - version.Length >= 26 ? version : "";
            if(inner>=78)right=LinkBadge+"   "+right;
            else if(remote)right=inner>=58?(linked?"课题组":"离线"):"";
            int room = inner - reserve - Width(right);
            navGap = room >= 31 ? 1 : 0;
            navWidth = Math.Min(18, (room - 2 * navGap - 2) / 3);
            int span = 3 * navWidth + 2 * navGap;
            navX = Math.Max(reserve+1, (inner-span)/2);
            navY = lines.Count;
            navHeight = h >= 17 ? 3 : 1;
            if (navHeight == 3) lines.Add("");
            lines.Add(Accent + Product + Base + Spaces(navX-Product.Length) + TabLabel(View.Workspace) +
                Base + Spaces(navGap) + TabLabel(View.Progress) + Base + Spaces(navGap) + TabLabel(View.Archive) +
                Muted + Spaces(inner-navX-span-Width(right)) + right);
            if (navHeight == 3) lines.Add("");
            if (h >= 15) lines.Add("");
        }
        string Section(bool focused, string label, string right, int size) {
            string bg = focused ? HeaderBg : Heading;
            string bar = focused ? Paint(Blue, "112;158;222") : Paint(Quiet, Heading);
            return bar + " " + Paint(focused ? Blue : Quiet, bg, true) +
                Fit(" " + label, size - Width(right) - 2) + Paint(Quiet, bg) + right + " ";
        }
        string PaneLine(ChoiceList list, bool focused, string label, int w, int line) {
            if (line == -1) {
                string range = (list.Items.Length == 0 ? 0 : list.Index + 1) + "/" + list.Items.Length;
                if (list.Numbers.Length > 0) label += "  " + list.Numbers;
                else if (list.HasMarks || (list.Count == 0 && list.Items.Length > 0)) label += "  已选 " + list.Count;
                return Section(focused, label, range, w);
            }
            int i = list.Top + line;
            string body;
            if (i >= list.Items.Length) {
                body = Subtle + Fit(line == 0 ? (ready ? "   暂无" : "   读取中…") : "", w - 1);
            } else {
                bool here = i == list.Index && focused;
                bool chosen = (!focused || list.HasMarks) && list.Marked(i);
                string bg = here ? (list.Count == 0 ? Heading : CursorBg) : chosen ? MarkBg : Surface;
                string num = (i + 1).ToString().PadLeft(Math.Min(4, Math.Max(2, list.Items.Length.ToString().Length)));
                // Pointer, ordinal, check mark and name keep their columns when the focus moves.
                body = Paint(Teal, bg, true) + (here ? " " + pointer : "  ") +
                    Paint(here || chosen ? Teal : Quiet, bg) + " " + num + " " +
                    (chosen ? tick : " ") + " " + Paint(Ink, bg, here) + Name(list.Items[i], w - num.Length - 7);
            }
            int thumb = Math.Max(1, rows * rows / Math.Max(1, list.Items.Length));
            int start = (rows - thumb) * list.Top / Math.Max(1, list.Items.Length - rows);
            bool scroll = list.Items.Length > rows && line >= start && line < start + thumb;
            return body + (scroll ? Paint(Quiet, focused ? "85;126;184" : "66;83;106") : Panel) + " ";
        }

        string MiniMeter(int percent, int n, string bg) {
            int done = (int)Math.Round(Math.Max(0, Math.Min(100, percent)) * n / 100.0);
            if (percent > 0) done = Math.Max(1, done);
            string color = percent >= 90 ? Amber : Teal;
            return Paint(color, bg) + new string(rule[0], done) + Paint("65;83;102", bg) + new string(rule[0], n - done);
        }
        string Group(int index, int size) {
            bool selected = !monitor && cpu == index + 1;
            bool focused = selected && pane == 2;
            string bg = focused ? CursorBg : selected ? MarkBg : Surface;
            string mark = monitor ? " " : selected ? (focused ? pointer : tick) + " " : "  ";
            string id = "G" + layout[index].Id;
            string cores = " " + layout[index].Count + "核";
            string percent = Usage(index).PadLeft(4);
            int spare = size - mark.Length - id.Length - percent.Length - 1;
            if (Width(cores) + 1 > spare) cores = "";
            spare -= Width(cores);
            string meter = spare >= 5 ? " " + MiniMeter(Load(index), spare - 2, bg) + " " : Spaces(spare);
            return Paint(Teal, bg, true) + mark + Paint(selected ? Teal : Ink, bg, true) + id +
                Paint(Quiet, bg) + cores + meter + Paint(Ink, bg) + percent + " ";
        }
        // Auto is a small control, never a fictitious CPU group with its own load meter.
        void CpuRows(List<string> lines) {
            bool focused = !monitor && pane == 2;
            bool single = layout.Length == 1;
            string total = single ? "" : "总占用 " + Usage(-1);
            if (!single && SampleLabel.Length > 0) total = SampleLabel + "    " + total;
            string auto = monitor ? "" : " " + (cpu == 0 ? (focused ? pointer : tick) : " ") + " 自动 ";
            cpuAutoWidth = Width(auto);
            int gap = inner >= 66 ? 2 : 1;
            int prefix = single ? 12 : 0;
            cpuAuto = prefix;
            cpuStart = prefix + (monitor ? 0 : cpuAutoWidth + gap);
            int room = inner - cpuStart;
            int n = layout.Length;
            int perPage = Math.Max(1, (room + gap) / (12 + gap));
            cpuPageSize = perPage;
            int anchor = monitor ? (job < jobs.Length ? jobs[job].Group : 0) : cpu - 1;
            if (anchor < 0 || anchor >= n) anchor = 0;
            cpuFirst = (anchor / perPage) * perPage;
            cpuLast = Math.Min(n, cpuFirst + perPage);
            int count = Math.Max(1, cpuLast - cpuFirst);
            cpuWidth = count == 1 ? Math.Min(30 + gap, room + gap) : (room + gap) / count;
            string label = monitor ? "CPU" : "CPU 组";
            if (!single) {
                if (cpuLast - cpuFirst < n) total = (cpuFirst + 1) + "-" + cpuLast + "/" + n + "   " + total;
                lines.Add(Section(focused, label, total, inner));
            }
            cpuY = lines.Count;
            string line = single ? Section(focused, label, "", prefix - gap) + Base + Spaces(gap) : "";
            if (!monitor) line += (cpu == 0 ? (focused ? Cursor : Pick) : Subtle) + auto + Base + Spaces(gap);
            for (int i = cpuFirst; i < cpuLast; i++) {
                if (i > cpuFirst) line += Base + Spaces(gap);
                line += Group(i, cpuWidth - gap);
            }
            if (single && SampleLabel.Length > 0) line += Muted + "   " + SampleLabel;
            lines.Add(line);
        }
        void ArchivePage(List<string> lines, int h) {
            panelY = lines.Count;
            itemsY = panelY + 1;
            rows = h - itemsY - 3;
            archived.Scroll(rows);
            for (int i = -1; i < rows; ++i)
                lines.Add(PaneLine(archived, true, "归档模型", inner, i));
            string path = archived.Items.Length == 0 ? "archive/" : "archive/" + archived.Items[archived.Index];
            lines.Add(Muted + Name("  " + path, inner));
        }
        void EditPage(List<string> lines, int h) {
            modeY = lines.Count;
            string tabs = Muted + " M ";
            int len = 3;
            for (int i = 0; i < Modes.Length; i++) {
                tabs += (mode == i ? Paint(Blue, HeaderBg, true) : Muted) + " " + Modes[i] + " " + Base + " ";
                len += Width(Modes[i]) + 3;
            }
            string summary = Models.Count + " 模型" + (mode == 1 ? "  .mph" : "  " + recipes.Count + " 配方");
            lines.Add(tabs + (inner > len + Width(summary) ? Muted + Spaces(inner - len - Width(summary)) + summary : ""));
            if (h >= 18) lines.Add("");

            panelY = lines.Count;
            itemsY = panelY + 1;
            int cpuLines = layout.Length == 1 ? 1 : 2;
            // Reserve a name line and pin CPU usage to the footer, regardless of list length.
            int footerGap = h >= 21 ? 1 : 0;
            rows = Math.Max(1, h - lines.Count - 1 - 1 - cpuLines - footerGap - 2);
            Models.Scroll(rows);
            recipes.Scroll(rows);
            int split = inner - 2;
            leftWidth = mode == 1 ? inner : Math.Max(split * 55 / 100,
                Math.Min(Models.Widest + 10, split * 64 / 100));
            for (int i = -1; i < rows; i++) {
                string line = PaneLine(Models, pane == 0, "模型", leftWidth, i);
                if (mode != 1) line += Base + "  " + PaneLine(recipes, pane == 1, "配方", inner - leftWidth - 2, i);
                lines.Add(line);
            }
            string detail = "";
            if (pane != 2 && Current.Items.Length != 0) {
                string name = Current.Items[Current.Index];
                int size = pane == 0 ? leftWidth : inner - leftWidth - 2;
                if (Width(name) > size - 7 - Math.Max(2, Current.Items.Length.ToString().Length))
                    detail = Name(name, inner - 2);
            }
            lines.Add(confirmation.Length == 0 ? Muted + "  " + detail : Paint(Teal,Canvas,true) + "  " + confirmation);
            CpuRows(lines);
            if (footerGap > 0) lines.Add("");
        }

        string JobMeter(int percent, int size, bool export) {
            int done = (int)Math.Round(Math.Max(0, Math.Min(100, percent)) / 100.0 * size);
            if (percent > 0) done = Math.Max(1, done);
            if (percent < 100) done = Math.Min(size - 1, done);
            string color = export ? Teal : Amber;
            string track = "46;60;79";
            if (!blocks) return Paint(Ink, color) + Spaces(done) + Paint(Ink, track) + Spaces(size - done);
            return Paint(color, Canvas) + new string('▄', done) + Paint(track, Canvas) + new string('▄', size - done);
        }
        static string StatusColor(UiJob j) {
            if (j.Status == "failed") return Coral;
            if (j.Status == "done" || j.Export) return Teal;
            return j.Status == "running" ? Amber : Quiet;
        }
        string Record(UiJob j, bool here, bool archived = false) {
            string bg = here ? CursorBg : Surface;
            string tail = j.Elapsed < 0 ? "" : Duration(j.Elapsed) + " ";
            if (j.Status == "pending" && j.Group >= 0) tail = "  " + JobCpu(j) + " ";
            string stage = " " + j.Stage + "  ";
            if (inner >= (archived ? 60 : 78) && !string.IsNullOrEmpty(j.When))
                tail = "  " + j.When + "  " + tail.PadLeft(10);
            return Paint(Teal, bg, true) + (here ? " " + pointer : "  ") +
                Paint(StatusColor(j), bg, true) + stage + Paint(Ink, bg) +
                Name(j.Name, inner - 2 - Width(stage) - tail.Length) + Paint(Quiet, bg) + tail;
        }
        void JobCard(List<string> lines, UiJob j, bool here) {
            string color = StatusColor(j);
            string mark = here ? " " + pointer : "  ";
            string stage = " " + j.Stage + "  ";
            string group = "  " + JobCpu(j) + " ";
            if (inner >= 78 && !string.IsNullOrEmpty(j.When)) group = "  " + j.When + "  " + group.PadLeft(10);
            string bg = here ? CursorBg : Surface;
            lines.Add(Paint(Teal, bg, true) + mark + Paint(color, bg, true) + stage +
                Paint(Ink, bg, here) + Name(j.Name, inner - 2 - Width(stage) - Width(group)) + Paint(Quiet, bg) + group);
            string pct = j.Pct < 0 ? "  --" : (j.Pct + "%").PadLeft(4);
            lines.Add("  " + JobMeter(j.Pct, inner - 9, j.Export) + Paint(color, Canvas, true) + "  " + pct);
            string clocks = "+" + Duration(j.Elapsed) + (j.RoughEta ? "  粗估 " : "  ~") + Duration(j.Eta) + "  ";
            string due = Due(j.At, j.Eta);
            int space = inner - Width(clocks) - Width(due) - 1;
            lines.Add(Muted + Fit(space < 9 ? "" : "  " + j.Detail, space - 2) + "  " +
                Base + clocks + Paint(color, Canvas, true) + due);
        }
        int JobRows(int i) {
            if (jobs[i].Status == "running") return 3;
            return i == job && !string.IsNullOrEmpty(jobs[i].Detail) ? 2 : 1;
        }
        int GapBefore(int i, int gap) {
            return jobs[i].Status == "running" || jobs[i-1].Status == "running" ? gap : 0;
        }
        // Find the earliest card that fits above the target. Also backfill a
        // short last page when the window grows or running rows collapse.
        int FirstVisible(int start, int room, int gap) {
            int used = JobRows(start);
            while (start > 0) {
                int extra = JobRows(start - 1) + GapBefore(start, gap);
                if (used + extra > room) break;
                used += extra;
                start--;
            }
            return start;
        }
        void Progress(List<string> lines, int h) {
            CpuRows(lines);
            if (h >= 18) lines.Add("");
            jobHits.Clear();
            int running = 0, pending = 0, done = 0, failed = 0, stopped = 0;
            foreach (UiJob row in jobs) {
                switch (row.Status) {
                    case "running": running++; break;
                    case "pending": pending++; break;
                    case "done": done++; break;
                    case "failed": failed++; break;
                    default: stopped++; break;
                }
            }
            string title = "运行 " + running + "   排队 " + pending + "   完成 " + done;
            if (failed > 0) title += "   失败 " + failed;
            if (stopped > 0) title += "   终止 " + stopped;
            string index = jobs.Length == 0 ? "" : (job + 1) + "/" + jobs.Length;
            string cumulative = "累计提交 " + (totalSubmitted < 0 ? "…" : totalSubmitted.ToString()) + " 项";
            if (jobs.Length == 0) title = submittedDir != null ? "读取进度…" : remote ? "暂无远程作业 · 检查计算端进度共享" : "本窗口暂无作业";
            if (Width(title) + Width(cumulative) + index.Length + 6 <= inner)
                index = cumulative + (index.Length == 0 ? "" : "    " + index);
            else lines.Add(Muted + cumulative);
            summaryY = lines.Count;
            summaryTitle = title;
            summaryIndex = index;
            lines.Add(Accent + Fit(title, inner - Width(index)) + Muted + index);
            if (jobs.Length == 0) return;
            int gap = h >= 19 ? 1 : 0;
            if (gap != 0) lines.Add("");
            jobY = lines.Count;
            // Scroll by whole cards. A completed job occupies a single line until focused.
            int room = h - 2 - jobY;
            int lastPage = FirstVisible(jobs.Length - 1, room, gap);
            firstJob = Math.Max(FirstVisible(job, room, gap), Math.Min(firstJob, Math.Min(job, lastPage)));
            cards = 0;
            for (int i = firstJob; i < jobs.Length; i++) {
                int space = i == firstJob ? 0 : GapBefore(i, gap);
                int rowsNeeded = JobRows(i);
                if (jobHits.Count + space + rowsNeeded > room) break;
                if (space > 0) { lines.Add(""); jobHits.Add(-1); }
                UiJob row = jobs[i];
                if (row.Status == "running") JobCard(lines, row, i == job);
                else {
                    lines.Add(Record(row, i == job));
                    if (rowsNeeded == 2) lines.Add((row.Status == "failed" ? Red : Muted) + Name("   " + row.Detail, inner));
                }
                for (int n = 0; n < rowsNeeded; n++) jobHits.Add(i);
                cards++;
            }
        }
        void Settings(List<string> lines, int h) {
            SettingsArea();
            string status = "GitHub  " + repository + " ";
            lines.Add(Section(true, "设置", status, inner));
            if (h >= 15) lines.Add("");
            settingY = lines.Count;
            int[] ids = SettingIds();
            settingStep = settingY + 2 * ids.Length <= h - 2 ? 2 : 1;
            for (int n = 0; n < ids.Length; n++) {
                int i = ids[n];
                string value = SettingValue(i);
                string bg = i == setting ? CursorBg : Surface;
                string color = IsSwitch(i) ? (switches[i] ? Teal : Quiet) : i == Install ? Amber : Blue;
                lines.Add(Paint(Teal, bg, true) + (i == setting ? " " + pointer + " " : "   ") +
                    Paint(Ink, bg, i == setting) + Fit(SettingLabel(i), inner - Width(value) - 5) +
                    Paint(color, bg, true) + value + "  ");
                if (settingStep == 2) lines.Add("");
            }
            if (lines.Count < h-2) lines.Add((updateVersion.Length != 0 ? Gold : Muted) + Fit("   " + updateMessage, inner));
        }
        void History(List<string> lines, int h) {
            string count = records.Length == 0 ? "0" : (record + 1) + "/" + records.Length;
            summaryY = lines.Count;
            summaryTitle = "历史记录";
            summaryIndex = count;
            lines.Add(Section(true, summaryTitle, count, inner));
            if (h >= 18) lines.Add("");
            recordY = lines.Count;
            recordCount = Math.Max(1, h - 3 - recordY);
            if (records.Length == 0) { lines.Add(Muted + (busy ? "  读取中…" : "  暂无记录")); return; }
            int first = record / recordCount * recordCount;
            for (int i = first; i < Math.Min(records.Length, first + recordCount); i++)
                lines.Add(Record(records[i], i == record, true));
            lines.Add(Muted + Name("   " + records[record].Detail, inner));
        }
        string ProgressHints() {
            string past = totalEnded < 0 ? "历史" : "历史 " + totalEnded;
            if (jobs.Length == 0) return Hints("H",past,"N","工作区","Q","退出");
            var keys = new List<string>();
            UiJob row = jobs[job];
            if (row.CanDismiss) keys.AddRange(new[] { "Del","移除" });
            if (row.CanArchive) keys.AddRange(new[] { "R","归档" });
            if (row.Status == "running") keys.AddRange(new[] { "K","终止" });
            keys.AddRange(new[] { "H",past,"W/S","移动","Q","退出","PgUp/Dn","翻页" });
            return Hints(keys.ToArray());
        }
        string Hints(params string[] pairs) {
            string badge = installing ? " 更新中… " : updateVersion.Length != 0 ? " F2 更新 v" + updateVersion + " " : " F2 设置 ";
            footerHints = pairs;
            badgeText = badge.Trim();
            badgeX = inner - Width(badge);
            string result = "";
            int used = 0;
            for (int i = 0; i < pairs.Length; i += 2) {
                int size = Width(pairs[i]) + Width(pairs[i+1]) + 4;
                if (used + size > badgeX) continue;
                result += Paint(Ink, Heading, true) + " " + pairs[i] + " " + Paint(Ink, Canvas, true) + " " + pairs[i+1] + " ";
                used += size;
            }
            int windowSize = 7 + Width(windowHint);
            if (windowHint.Length != 0 && used + windowSize <= badgeX) {
                result += Paint(Ink, Heading, true) + " F11 " + Paint(Ink, Canvas, true) + " " + windowHint + " ";
                used += windowSize;
            }
            return result + Base + Spaces(badgeX - used) +
                (updateVersion.Length != 0 ? Paint(Canvas, Amber, true) : Paint(Blue, HeaderBg, true)) + badge;
        }
        public string[] Frame(int w, int h) {
            lock (sync) {
                width = w; height = h;
                ExpireSample();
                dirty = false;
                if (w < 42 || h < 12)
                    return new string[] { Accent + Fit(Product + " " + version, w), Base + Fit("请放大窗口至 43 列、12 行", w) };
                inset = w >= 110 ? 3 : w >= 72 ? 2 : 1;
                inner = w - inset * 2;
                var lines = new List<string>();
                Header(lines, h);
                if (linkPage) LinkPanel(lines,h);
                else if (settings) Settings(lines, h);
                else if (history) History(lines, h);
                else if (monitor) Progress(lines, h);
                else if (inArchive) ArchivePage(lines, h);
                else EditPage(lines, h);
                while (lines.Count < h - 2) lines.Add("");
                bool padBottom = h >= 17 && pendingConfirmation == null && notice.Length == 0 && (linkPct<0||linkPage);
                if (pendingConfirmation != null) lines.Add((pendingConfirmation.Kind == "Kill" ? Red : Gold) + Fit(prompt, inner));
                else if(linkPct>=0&&!linkPage){
                    int barSize=Math.Max(6,inner/4),fill=barSize*linkPct/100;
                    lines.Add(Accent+new String('━',fill)+Muted+new String('─',barSize-fill)+Base+Fit("  "+linkPct+"%   "+linkNote,inner-barSize));
                }
                else if (notice.Length != 0) lines.Add(Gold + Fit(" " + notice, inner));
                else if (!padBottom) lines.Add("");
                badgeY = lines.Count;
                if (deviceMenu) lines.Add(Hints("Enter","切换","W/S","移动","Esc","取消"));
                else if (linkPage && routeGrid) lines.Add(Hints("Esc","返回","←/→","切换分区","W/S","移动","Enter","选择","F6","权限"));
                else if (linkPage && linkStage=="browse") lines.Add(Hints("Esc","上一级","Enter","打开 / 选择","空格","直接选择","PgUp/Dn","翻页"));
                else if (linkPage && linkStage=="policy") lines.Add(Hints("Esc","返回","Enter","更改","W/S","移动","Tab","下一项"));
                else if (linkPage && linkItems.Length>0) lines.Add(Hints("Esc","返回","Enter","选择","Tab","移动","PgUp/Dn","清单"));
                else if (linkPage && remembered) lines.Add(Hints("Esc","返回","F4","网络线路","F6","权限","Enter","选择","Tab","移动"));
                else if (linkPage) lines.Add(Hints("Esc","返回","Enter","选择","Tab","移动","F2","常规设置"));
                else if (settings && remembered) lines.Add(Hints("F3","连接","F4","网络线路","F6","权限","Esc","返回","Enter","选择"));
                else if (settings) lines.Add(Hints("F3","远程连接","Esc","返回","Enter","选择","Tab","移动","Q","退出"));
                else if (history) lines.Add(Hints("H","返回","W/S","移动","PgUp/Dn","翻页","Q","退出"));
                else if (monitor && remote && job>=0 && job<jobs.Length && jobs[job].MonitorOnly) lines.Add(Hints("只读","计算端窗口","W/S","移动","H","历史","Ctrl+D","设备"));
                else if (monitor && remote) lines.Add(Hints("D","下载结果","O","打开目录","W/S","移动","H","历史","Ctrl+D","设备","Q","退出"));
                else if(remote&&!inArchive)lines.Add(Hints("Enter","远程提交","Tab","切区","Ctrl+D","设备","W/S","移动","空格","选择","F5","刷新"));
                else if (monitor) lines.Add(ProgressHints());
                else if (inArchive) lines.Add(Hints("Enter","恢复到工作区","空格","多选","A","全选","F5","刷新","W/S","移动","Esc","返回","Q","退出"));
                else {
                    string stay = inner >= 65 ? "连续提交" : "留页";
                    if (pane == 2) lines.Add(Hints("Enter","提交","Ctrl+Enter",stay,"Tab","切区","W/S","选组","Shift+Tab","返回","Q","退出"));
                    else if (pane == 0 && models.Items.Length > 0) lines.Add(Hints("Enter","提交","Ctrl+Enter",stay,"R","归档","Tab","切区","空格","多选","W/S","移动","A","全选","F5","刷新","Q","退出"));
                    else lines.Add(Hints("Enter","提交","Ctrl+Enter",stay,"Tab","切区","空格","多选","W/S","移动","A","全选","F5","刷新","Q","退出"));
                }
                if (padBottom) lines.Add("");
                if(deviceMenu)DevicePanel(lines,h);
                for (int i = 0; i < lines.Count; i++) lines[i] = Spaces(inset) + lines[i];
                return lines.ToArray();
            }
        }

        // The console handle may be a hidden child of Windows Terminal. Never
        // guess based on the foreground window or a title shared with another tab.
        [StructLayout(LayoutKind.Sequential)]
        struct Rect { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)]
        struct MonitorInfo { public int Size; public Rect Screen, Work; public uint Flags; }
        [DllImport("kernel32")] static extern IntPtr GetConsoleWindow();
        [DllImport("user32")] static extern IntPtr GetAncestor(IntPtr window, uint flags);
        [DllImport("user32", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr window, StringBuilder name, int size);
        [DllImport("user32")] static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32")] static extern bool IsZoomed(IntPtr window);
        [DllImport("user32")] static extern bool IsIconic(IntPtr window);
        [DllImport("user32")] static extern IntPtr MonitorFromWindow(IntPtr window, uint flags);
        [DllImport("user32")] static extern bool GetMonitorInfo(IntPtr monitor, ref MonitorInfo info);
        [DllImport("user32")] static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int w, int h, uint flags);
        static void MoveToWorkArea(IntPtr window) {
            const uint Nearest = 2, NoSize = 1, NoZOrder = 4, NoActivate = 16, Async = 0x4000;
            var info = new MonitorInfo { Size = Marshal.SizeOf(typeof(MonitorInfo)) };
            if (GetMonitorInfo(MonitorFromWindow(window, Nearest), ref info))
                SetWindowPos(window, IntPtr.Zero, info.Work.Left, info.Work.Top, 0, 0, NoSize | NoZOrder | NoActivate | Async);
        }
        static void PositionConsole() {
            if (Environment.GetEnvironmentVariable("COMSOL_EXPORT_NORESIZE") == "1" ||
                !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("SSH_CONNECTION"))) return;
            IntPtr window = GetAncestor(GetConsoleWindow(), 3); // GA_ROOTOWNER
            if (window == IntPtr.Zero || !IsWindowVisible(window) || IsZoomed(window) || IsIconic(window)) return;
            var name = new StringBuilder(128);
            GetClassName(window, name, name.Capacity);
            if (name.ToString() == "ConsoleWindowClass" || name.ToString() == "CASCADIA_HOSTING_WINDOW_CLASS")
                MoveToWorkArea(window);
        }

        // Read whole batches of native events. Quick Edit would otherwise suspend the application.
        [StructLayout(LayoutKind.Explicit, Size=20, CharSet=CharSet.Unicode)]
        struct Input {
            [FieldOffset(0)] public short Type;
            [FieldOffset(4)] public int Down;
            [FieldOffset(8)] public ushort Repeat;
            [FieldOffset(10)] public ushort Key;
            [FieldOffset(14)] public char Char;
            [FieldOffset(16)] public uint Control;
            [FieldOffset(6)] public short MouseY;
            [FieldOffset(4)] public short MouseX;
            [FieldOffset(10)] public short Wheel;
        }
        [DllImport("kernel32")] static extern IntPtr GetStdHandle(int id);
        [DllImport("kernel32")] static extern bool GetConsoleMode(IntPtr handle, out uint mode);
        [DllImport("kernel32")] static extern bool SetConsoleMode(IntPtr handle, uint mode);
        [DllImport("kernel32")] static extern uint WaitForSingleObject(IntPtr handle, uint ms);
        [DllImport("kernel32", EntryPoint="ReadConsoleInputW", SetLastError=true)]
        static extern bool ReadEvents(IntPtr handle, [Out] Input[] events, int count, out int read);
        readonly IntPtr stdin = GetStdHandle(-10), stdout = GetStdHandle(-11);
        uint oldIn, oldOut;
        int width, height;
        string[] previous;
        void Draw() {
            int w = Console.WindowWidth - 1, h = Console.WindowHeight;
            bool resize = w != width || h != height;
            lock (sync) {
                ExpireSample();
                if (!resize && !dirty) return;
            }
            string[] next = Frame(w, h);
            var buffer = new StringBuilder();
            if (resize) buffer.Append(Base + Esc + "2J");
            for (int i = 0; i < next.Length; i++) {
                if (!resize && previous != null && i < previous.Length && previous[i] == next[i]) continue;
                buffer.Append(Esc).Append(i + 1).Append(";1H").Append(Base).Append(next[i]).Append(Base + Esc + "K");
            }
            if (buffer.Length > 0) Console.Write(buffer.ToString());
            previous = next;
        }
        void Mouse(Input e) {
            lock (sync) {
                if (busy || installing || !ready || pendingConfirmation != null || invalidNumber || width < 42 || height < 12) return;
                int x = e.MouseX - inset, y = e.MouseY;
                if (x < 0 || x >= inner) return;
                bool wheel = (e.Control & 4) != 0;
                if (!wheel && (e.Control != 0 || (e.Repeat & 1) == 0)) return;
                if(deviceMenu){
                    if(wheel)DeviceKey(e.Wheel>0?ConsoleKey.UpArrow:ConsoleKey.DownArrow,false);
                    else if(x>=deviceX && y>=deviceY && y<deviceY+3*deviceStep){
                        deviceIndex=(y-deviceY)/deviceStep;DeviceKey(ConsoleKey.Enter,false);
                    }else {deviceMenu=false;dirty=true;}
                    return;
                }
                if(!wheel && y>=navY && y<navY+navHeight &&
                    inner>=78 && x>=navX+3*navWidth+2*navGap && x<inner-version.Length-1){
                    Key(ConsoleKey.D,(char)0,false,true);return;
                }
                if(!wheel && (settings||linkPage) && windowHint!="" && x>=settingsX && x<settingsX+settingsSide){
                    if(y>=settingY&&y<settingY+sideCount*2){
                        int section=(y-settingY)/2;
                        if(section==0){linkPage=false;settings=true;dirty=true;}
                        else OpenLink(section+2);
                    }
                    return;
                }
                if(linkPage&&!wheel&&windowHint!=""&&y==settingY-1&&x>=settingsX+settingsWidth-13&&x<settingsX+settingsWidth){
                    Key(ConsoleKey.Escape,(char)0,false,false);return;
                }
                if(linkPage && !wheel && y>=navY && y<navY+navHeight) {
                    int pos=x-navX, stride=navWidth+navGap;
                    if(pos>=0 && pos/stride<PageKeys.Length && pos%stride<navWidth){
                        linkPage=settings=false;ActivateTab((View)(pos/stride));dirty=true;
                    }
                    return;
                }
                if(linkPage) {
                    if(wheel)Key(e.Wheel>0?ConsoleKey.PageUp:ConsoleKey.PageDown,(char)0,false,false);
                    else if(routeGrid && y>=linkY && x>=settingsX+settingsSide && x<settingsX+settingsWidth){
                        int origin=settingsX+settingsSide,half=(settingsWidth-settingsSide)/2;
                        if(x==origin+half-1||x==origin+half)return;
                        int off=x>=origin+half?campusCount:0, idx=off+(y-linkY)/linkStep;
                        if(idx<(off==0?campusCount:linkActions.Length)){
                            linkChoice=idx;Key(ConsoleKey.Enter,(char)0,false,false);
                        }
                    }
                    else if(!routeGrid && y>=linkY && y<linkY+linkCount*linkStep && x>=settingsX+settingsSide && x<settingsX+settingsWidth){
                        linkChoice=linkTop+(y-linkY)/linkStep;
                        Key(ConsoleKey.Enter,(char)0,false,false);
                    } else if(y<navY+navHeight || y==badgeY)Key(ConsoleKey.Escape,(char)0,false,false);
                    return;
                }

                if (!wheel && y >= navY && y < navY + navHeight) {
                    int pos = x - navX, stride = navWidth + navGap;
                    if (pos >= 0 && pos / stride < PageKeys.Length && pos % stride < navWidth)
                        ActivateTab((View)(pos / stride));
                    return;
                }
                if (!wheel && y == badgeY && x >= badgeX) { ToggleSettings(); return; }
                if (settings || history) {
                    if (wheel) Key(e.Wheel > 0 ? ConsoleKey.UpArrow : ConsoleKey.DownArrow, (char)0, false, false);
                    else if (settings && settingStep > 0 && x >= settingsX && x < settingsX+settingsWidth && y >= settingY &&
                        (windowHint.Length != 0 || (y - settingY) % settingStep == 0)) {
                        int n = (y - settingY) / settingStep;
                        int[] ids = SettingIds();
                        if (n >= 0 && n < ids.Length) {
                            setting = ids[n];
                            SettingAction();
                        }
                    } else if (history && !settings && y >= recordY && y < recordY + recordCount) {
                        int idx = record / recordCount * recordCount + y - recordY;
                        if (idx < records.Length) { record = idx; dirty = true; }
                    }
                    return;
                }
                if (monitor) {
                    if (wheel) Key(e.Wheel > 0 ? ConsoleKey.UpArrow : ConsoleKey.DownArrow, '\0', false, false);
                    else if (y >= jobY && y - jobY < jobHits.Count) {
                        int target = jobHits[y - jobY];
                        if (target >= 0 && target < jobs.Length) { job = target; dirty = true; }
                    }
                    return;
                }
                confirmation = "";
                if (inArchive) {
                    if (y >= itemsY && y < itemsY + rows) {
                        archived.CommitNumbers();
                        int idx = archived.Top + y - itemsY;
                        if (wheel) archived.Move(e.Wheel > 0 ? -1 : 1);
                        else if (idx < archived.Items.Length) { archived.Index = idx; archived.Toggle(); }
                        dirty = true;
                    }
                    return;
                }
                Current.CommitNumbers();
                if (y >= panelY && y < itemsY + rows) {
                    if (mode != 1 && x >= leftWidth && x < leftWidth + 2) return;
                    pane = x < leftWidth ? 0 : 1;
                    if (wheel) Current.Move(e.Wheel > 0 ? -1 : 1);
                    else if (y >= itemsY) {
                        int idx = Current.Top + y - itemsY;
                        if (idx < Current.Items.Length) { Current.Index = idx; Current.Toggle(); }
                    }
                } else if (y == cpuY || (layout.Length != 1 && y == cpuY - 1)) {
                    pane = 2;
                    if (wheel) cpu = Wrap(cpu + (e.Wheel > 0 ? -1 : 1), layout.Length + 1);
                    else if (y == cpuY) {
                        if (x >= cpuAuto && x < cpuAuto + cpuAutoWidth) cpu = 0;
                        if (x >= cpuStart && x < cpuStart + (cpuLast - cpuFirst) * cpuWidth)
                            cpu = cpuFirst + 1 + (x - cpuStart) / cpuWidth;
                    }
                } else if (!wheel && y == modeY) {
                    int from = 3;
                    for (int i = 0; i < Modes.Length; i++) {
                        int next = from + Width(Modes[i]) + 3;
                        if (x >= from && x < next) { mode = i; if (mode == 1 && pane == 1) pane = 2; }
                        from = next;
                    }
                }
                dirty = true;
            }
        }
        void EventLoop() {
            var events = new Input[32];
            bool deleteDown = false, enterDown = false;
            try {
                while (!stop.WaitOne(0)) {
                    Draw();
                    uint result = WaitForSingleObject(stdin, 100);
                    if (result == 258) continue;
                    int n;
                    if (result != 0 || !ReadEvents(stdin, events, events.Length, out n)) throw new Win32Exception();
                    for (int i = 0; i < n; i++) {
                        var e = events[i];
                        if (e.Type == 1 && e.Key == (ushort)ConsoleKey.Enter) {
                            if (e.Down == 0) { enterDown = false; continue; }
                            if (enterDown) continue;
                            enterDown = true;
                            e.Repeat = 1;
                        }
                        if (e.Type == 1 && e.Key == (ushort)ConsoleKey.Delete) {
                            // Holding Delete must not walk through the results.
                            if (e.Down == 0) { deleteDown = false; continue; }
                            if (deleteDown) continue;
                            deleteDown = true;
                            e.Repeat = 1;
                        }
                        if (e.Type == 1 && e.Down != 0 && (e.Control & 3) == 0) {
                            for (int r = 0; r < e.Repeat; r++)
                                Key((ConsoleKey)e.Key, e.Char, (e.Control & 16) != 0, (e.Control & 12) != 0);
                        } else if (e.Type == 2) Mouse(e);
                    }
                }
            } catch (Exception e) { commands.Add(new UiCommand { Kind = "Error", JobDir = e.Message }); }
        }
        void SampleLoop() {
            while (!stop.WaitOne(0)) {
                CpuGroup[] groups = null;
                try { groups = CpuGroups.Sample(stop); }
                catch (Exception) { if (stop.WaitOne(1000)) break; }
                if (stop.WaitOne(0)) break;
                UiJob[] visible;
                Dictionary<int,WorkerCpu> prior;
                lock (sync) { visible = monitor&&!remote ? jobs : null; prior = workerCpu; }
                Dictionary<int,WorkerCpu> next = null;
                if (visible != null) {
                    try { next = WorkerCpu.Read(visible,prior); }
                    catch (Exception) { } // Restricted desktops can deny process queries.
                }
                lock (sync) {
                    if(remote){parked.SetSample(groups);continue;}
                    workerCpu = next ?? new Dictionary<int,WorkerCpu>();
                    SetSample(groups);
                }
            }
        }
        public bool Start() {
            if (!GetConsoleMode(stdin, out oldIn) || !GetConsoleMode(stdout, out oldOut)) return false;
            if (!SetConsoleMode(stdout, oldOut | 5)) return false;
            if (!SetConsoleMode(stdin, (oldIn | 0x98u) & ~0x247u)) {
                SetConsoleMode(stdout, oldOut); return false;
            }
            PositionConsole();
            Console.Write(Esc + "?1049h" + Esc + "?25l");
            // A one-cell advance does not guarantee that a raster font has the glyph.
            // Plain console hosts use ASCII indicators and background-colour progress bars.
            blocks = false;
            tick = "+"; pointer = ">"; rule = "-"; ellipsis = "~";
            input = new Thread(EventLoop) { IsBackground = true };
            sampler = new Thread(SampleLoop) { IsBackground = true };
            input.Start();
            sampler.Start();
            return true;
        }
        partial void CloseWindow();
        public void Dispose() {
            if(parked!=null){parked.Dispose();parked=null;}
            stop.Set();
            CloseWindow();
            if (sampler != null) sampler.Join();
            if (input != null) {
                input.Join();
                Console.Write(Reset + Esc + "?25h" + Esc + "?1049l");
                SetConsoleMode(stdin, oldIn);
                SetConsoleMode(stdout, oldOut);
            }
            stop.Dispose();
            commands.Dispose();
        }
    }
}
