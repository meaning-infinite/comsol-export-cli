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
        public int[] Models, Recipes, Groups;
        public CpuGroup[] Sample;
    }

    public sealed class UiJob
    {
        public string Dir, Name, Status, Stage, Detail;
        public bool Export;
        public int Group = -1, Pct = -1;
        public double Elapsed = -1, Eta = -1;
        public DateTime At;
    }

    // Identical movement, number input, scrolling and selection for any catalogue.
    public sealed class ChoiceList
    {
        public readonly string[] Items;
        public int Index, Top;
        public string Numbers = "";
        readonly SortedSet<int> marks = new SortedSet<int>();
        public ChoiceList(string[] items) { Items = items ?? new string[0]; }
        public bool HasMarks { get { return marks.Count > 0; } }
        public bool Marked(int i) { return marks.Count == 0 ? i == Index : marks.Contains(i); }
        public int Count { get { return marks.Count == 0 ? Math.Min(1, Items.Length) : marks.Count; } }
        public int[] Selected() {
            if (marks.Count == 0) return Items.Length == 0 ? new int[0] : new int[] { Index };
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
            Index = Terminal.Wrap(Index + step, Items.Length);
        }
        public void Page(int step) {
            Numbers = "";
            Index = Math.Max(0, Math.Min(Items.Length - 1, Index + step));
        }
        public void Toggle() {
            if (Items.Length != 0 && !marks.Remove(Index)) marks.Add(Index);
        }
        public void All() {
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
            marks.Clear();
            foreach (string s in Numbers.TrimEnd(',').Split(',')) marks.Add(int.Parse(s) - 1);
            Numbers = "";
        }
    }

    public sealed class Terminal : IDisposable
    {
        const string Esc = "\x1b[", Reset = "\x1b[0m";
        const string Base = "\x1b[0;38;2;209;223;228;48;2;13;21;25m";
        const string Mint = "\x1b[1;38;2;87;238;205;48;2;13;21;25m";
        const string Muted = "\x1b[0;38;2;142;167;177;48;2;13;21;25m";
        const string Focus = "\x1b[1;38;2;5;29;28;48;2;87;238;205m";
        const string Pick = "\x1b[1;38;2;225;255;250;48;2;23;86;82m";
        const string Gold = "\x1b[1;38;2;255;192;82;48;2;13;21;25m";
        const string Red = "\x1b[1;38;2;255;137;115;48;2;13;21;25m";
        static readonly string[] Modes = { "求解并导出", "仅求解", "仅导出" };
        readonly object sync = new object();
        readonly BlockingCollection<UiCommand> commands = new BlockingCollection<UiCommand>();
        readonly ManualResetEvent stop = new ManualResetEvent(false);
        readonly string version;
        readonly CpuGroup[] layout;
        CpuGroup[] sample;
        UiJob[] jobs = new UiJob[0];
        ChoiceList models, exports, recipes;
        ChoiceList Models { get { return mode == 2 ? exports : models; } }
        ChoiceList Current { get { return pane == 1 ? recipes : Models; } }
        int mode, pane, cpu, job, rows = 6, cards = 1, cpuPageSize = 1;
        bool monitor, busy, ready, invalidNumber, dirty = true;
        string notice = "", killDir, killName;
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
                recipes = new ChoiceList(choices);
                ready = dirty = true;
            }
        }
        public void SetJobs(UiJob[] next) {
            lock (sync) {
                string dir = job < jobs.Length ? jobs[job].Dir : null;
                jobs = next ?? new UiJob[0];
                job = Math.Max(0, Array.FindIndex(jobs, j => j.Dir == dir));
                if (monitor) dirty = true;
            }
        }
        public void SetSample(CpuGroup[] next) { lock (sync) { sample = next; dirty = true; } }
        public void Notify(string message, bool submitted) {
            lock (sync) {
                busy = false;
                notice = message ?? "";
                if (submitted) { monitor = true; jobs = new UiJob[0]; job = 0; pane = 0; }
                dirty = true;
            }
        }
        public bool Watching { get { lock (sync) return monitor; } }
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
            busy = true;
            notice = cmd.Kind == "Submit" ? "正在提交…" : "正在处理…";
            commands.Add(cmd);
        }
        void Submit() {
            Models.CommitNumbers();
            recipes.CommitNumbers();
            if (Models.Count == 0) { pane = 0; notice = "没有可用模型"; return; }
            if (mode != 1 && recipes.Count == 0) { pane = 1; notice = "没有可用配方"; return; }
            Send(new UiCommand {
                Kind = "Submit", Mode = mode, Models = Models.Selected(),
                Recipes = mode == 1 ? new int[0] : recipes.Selected(),
                Policy = cpu != 0 ? "batch-manual" : Models.Count > 1 ? "initial-auto" : "legacy-auto",
                Groups = cpu == 0 ? new int[0] : new int[] { layout[cpu - 1].Id }, Sample = sample
            });
        }
        public void Key(ConsoleKey key, char ch, bool shift, bool ctrl) {
            lock (sync) {
                dirty = true;
                if (killDir != null) {
                    if (key == ConsoleKey.Y) Send(new UiCommand { Kind = "Kill", JobDir = killDir });
                    killDir = null;
                    return;
                }
                if (!busy) notice = "";
                if (key == ConsoleKey.Q || (ctrl && key == ConsoleKey.C)) {
                    if (!busy) commands.Add(new UiCommand { Kind = "Quit" });
                    return;
                }
                if (key == ConsoleKey.P) { monitor = true; return; }
                if (key == ConsoleKey.N || (monitor && key == ConsoleKey.Escape)) { monitor = false; return; }
                int step = key == ConsoleKey.UpArrow || key == ConsoleKey.LeftArrow || key == ConsoleKey.W ? -1 :
                    key == ConsoleKey.DownArrow || key == ConsoleKey.RightArrow || key == ConsoleKey.S ? 1 : 0;
                int pg = key == ConsoleKey.PageUp ? -1 : key == ConsoleKey.PageDown ? 1 : 0;
                if (monitor) {
                    if (jobs.Length == 0) return;
                    if (key == ConsoleKey.Tab) step = shift ? -1 : 1;
                    if (step != 0) job = Wrap(job + step, jobs.Length);
                    if (pg != 0) job = Math.Max(0, Math.Min(jobs.Length - 1, job + pg * cards));
                    if (key == ConsoleKey.Home) job = 0;
                    if (key == ConsoleKey.End) job = jobs.Length - 1;
                    if (!busy && key == ConsoleKey.K && jobs[job].Status == "running") {
                        killDir = jobs[job].Dir; killName = jobs[job].Name;
                    }
                    return;
                }
                if (!ready || busy) return;
                if (invalidNumber) {
                    if (key != ConsoleKey.Backspace && key != ConsoleKey.Escape) {
                        notice = "编号越界，按退格修正或 Esc 清除";
                        return;
                    }
                    invalidNumber = false;
                    if (key == ConsoleKey.Escape) Current.Numbers = "";
                    return;
                }
                if (key == ConsoleKey.Escape) {
                    if (Current.Numbers.Length != 0) Current.Numbers = "";
                    else if (pane > 0) SwitchPane(-1);
                    return;
                }
                if (key == ConsoleKey.F5) { Send(new UiCommand { Kind = "Refresh" }); return; }
                if (key == ConsoleKey.M) {
                    Current.CommitNumbers();
                    mode = Wrap(mode + (shift ? -1 : 1), 3);
                    if (mode == 1 && pane == 1) pane = 2;
                    return;
                }
                if (key == ConsoleKey.Tab || key == ConsoleKey.Enter) {
                    Current.CommitNumbers();
                    if (key == ConsoleKey.Enter && (ctrl || pane == 2)) Submit();
                    else SwitchPane(shift ? -1 : 1);
                    return;
                }
                if (pane == 2) {
                    if (step != 0) cpu = Wrap(cpu + step, layout.Length + 1);
                    if (pg != 0) cpu = Math.Max(0, Math.Min(layout.Length, cpu + pg * cpuPageSize));
                    if (key == ConsoleKey.Home) cpu = 0;
                    if (key == ConsoleKey.End) cpu = layout.Length;
                    return;
                }
                var list = Current;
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
        }

        static string Spaces(int n) { return new string(' ', Math.Max(0, n)); }
        static int Cells(char c) {
            return c >= 0x1100 && (c <= 0x115f || (c >= 0x2e80 && c <= 0xa4cf) ||
                (c >= 0xac00 && c <= 0xd7a3) || (c >= 0xf900 && c <= 0xfaff) ||
                (c >= 0xfe10 && c <= 0xfe6f) || (c >= 0xff01 && c <= 0xff60) ||
                (c >= 0xffe0 && c <= 0xffe6)) ? 2 : 1;
        }
        static int Width(string s) {
            int w = 0;
            foreach (char c in s) w += Cells(c);
            return w;
        }
        // File names and log lines are data. Never pass embedded terminal controls through.
        static string Fit(string s, int size) {
            if (size < 1) return "";
            if (s == null) return Spaces(size);
            var b = new StringBuilder();
            int used = 0;
            foreach (char c in s) {
                if (used + Cells(c) > size) {
                    while (used >= size && b.Length != 0) { used -= Cells(b[b.Length - 1]); b.Length--; }
                    b.Append('…'); used++;
                    break;
                }
                b.Append(char.IsControl(c) || char.IsSurrogate(c) ? ' ' : c);
                used += Cells(c);
            }
            return b.Append(Spaces(size - used)).ToString();
        }
        static string Meter(int pct, int size, bool gold) {
            int done = (int)Math.Round(Math.Max(0, Math.Min(100, pct)) / 100.0 * size);
            return (gold ? Esc + "48;2;255;192;82m" : Esc + "48;2;73;220;199m") + Spaces(done) +
                Esc + "48;2;44;63;72m" + Spaces(size - done) + Base;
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
        string PaneLine(ChoiceList list, bool active, string label, int w, int line) {
            string edge = active ? Mint : Muted;
            int inner = w - 2;
            if (line == -1) {
                string range = " " + (list.Items.Length == 0 ? 0 : list.Index + 1) + "/" + list.Items.Length + " ";
                string title = (active ? " > " : "   ") + label;
                if (list.Numbers.Length > 0) title += "  " + list.Numbers;
                else if (list.HasMarks) title += "  已选 " + list.Count;
                return edge + "|" + (active ? Focus : Pick) + Fit(title, inner - range.Length) + range + edge + "|";
            }
            if (line == rows) return edge + "+" + new string('-', inner) + "+";
            int i = list.Top + line;
            bool here = i == list.Index && active;
            bool selected = i < list.Items.Length && (!active || list.HasMarks) && list.Marked(i);
            string body = "";
            if (i < list.Items.Length)
                body = (here ? ">" : " ") + (selected ? "* " : "  ") + (i + 1).ToString().PadLeft(2) + "  " + list.Items[i];
            else if (line == 0) body = ready ? "   暂无" : "   读取中…";
            int thumb = Math.Max(1, rows * rows / Math.Max(1, list.Items.Length));
            int start = (rows - thumb) * list.Top / Math.Max(1, list.Items.Length - rows);
            bool scroll = list.Items.Length > rows && line >= start && line < start + thumb;
            return edge + "|" + (here ? Focus : selected ? Pick : Base) + Fit(body, inner) + (scroll ? Focus + " " : edge + "|");
        }
        void CpuRows(List<string> lines, int w) {
            bool active = !monitor && pane == 2;
            int items = layout.Length + 1;
            bool compact = items * 17 > w;
            cpuPageSize = Math.Max(2, w / (compact ? 10 : 17));
            int first = monitor ? 0 : cpu / cpuPageSize * cpuPageSize;
            int last = Math.Min(items, first + cpuPageSize);
            int cell = w / (last - first);
            string cap = monitor ? " CPU" : active ? " > CPU 组 " : "   CPU 组 ";
            string usage = " 总占用 " + Usage(-1) + " ";
            if (last - first < items) usage = (first + 1) + "-" + last + "/" + items + usage;
            lines.Add((active ? Focus : Mint) + Fit(cap, w - Width(usage)) + usage);
            string text = "", bar = "";
            for (int i = first; i < last; i++) {
                int idx = i - 1;
                string label = i == 0 ? (monitor ? "总计" : "自动") : "G" + layout[idx].Id + (compact ? "" : " " + layout[idx].Count + "核");
                string percent = i == 0 && !monitor ? "" : Usage(idx);
                bool selected = !monitor && cpu == i;
                text += (selected ? active ? Focus : Pick : Base) + Fit((selected ? "* " : "  ") + label, cell - 2 - percent.Length) + percent + Base + "  ";
                bar += i == 0 && !monitor ? Base + Spaces(cell) : Meter(Load(idx), cell - 2, false) + "  ";
            }
            lines.Add(text);
            lines.Add(bar);
        }
        void EditPage(List<string> lines, int w, int h) {
            string tabs = Muted + " M ";
            int len = 3;
            for (int i = 0; i < Modes.Length; i++) {
                tabs += (mode == i ? Focus : Base) + " " + Modes[i] + " " + Base + " ";
                len += Width(Modes[i]) + 3;
            }
            string summary = Models.Count + " 模型" + (mode == 1 ? "  .mph" : "  " + recipes.Count + " 配方");
            lines.Add(tabs + (w > len + Width(summary) ? Muted + Spaces(w - len - Width(summary)) + summary : ""));
            rows = Math.Max(1, h - 11);
            Models.Scroll(rows);
            recipes.Scroll(rows);
            int left = mode == 1 ? w : (w - 2) * 55 / 100;
            for (int i = -1; i <= rows; i++) {
                string line = PaneLine(Models, pane == 0, "模型", left, i);
                if (mode != 1) line += Base + "  " + PaneLine(recipes, pane == 1, "配方", w - left - 2, i);
                lines.Add(line);
            }
            int number = Models.Index + 1;
            string fullName = Models.Items.Length == 0 ? "" : Models.Items[number - 1];
            if (pane == 1 && recipes.Items.Length != 0) fullName = recipes.Items[recipes.Index];
            if (Width(fullName) > w - 2) {
                int end = fullName.Length, size = 0;
                while (end > 0 && size + Cells(fullName[end-1]) <= w / 2 - 2) size += Cells(fullName[--end]);
                fullName = Fit(fullName, w - size - 2) + fullName.Substring(end);
            }
            lines.Add(Muted + Fit("  " + fullName, w));
            CpuRows(lines, w);
        }

        void Progress(List<string> lines, int w, int h) {
            CpuRows(lines, w);
            int live = Array.FindAll(jobs, j => j.Status == "running").Length;
            int pending = Array.FindAll(jobs, j => j.Status == "pending").Length;
            lines.Add(Muted + Fit("  运行 " + live + "    排队 " + pending + (jobs.Length > 0 ? "    " + (job + 1) + "/" + jobs.Length : ""), w));
            if (jobs.Length == 0) { lines.Add(Base + "  暂无作业"); return; }
            cards = Math.Max(1, (h - 7) / 4);
            int first = job / cards * cards;
            for (int i = first; i < Math.Min(jobs.Length, first + cards); i++) {
                UiJob j = jobs[i];
                string accent = j.Status == "failed" ? Red : j.Export || j.Status == "done" ? Mint : Gold;
                string group = j.Group < 0 ? "" : " G" + j.Group + "  " + Usage(j.Group) + " ";
                string title = " " + j.Stage + "   " + j.Name;
                lines.Add((i == job ? Pick : Base) + (i == job ? ">" : " ") + Fit(title, w - 1 - group.Length) + group);
                string pct = j.Pct < 0 ? "  --" : (j.Pct + "%").PadLeft(4);
                lines.Add("  " + Meter(j.Pct, w - 9, !j.Export && j.Status != "done") + accent + "  " + pct);
                string time = j.Elapsed < 0 ? "" : "+" + Duration(j.Elapsed);
                if (j.Status == "running") time += "  ~" + Duration(j.Eta) + "  " + Due(j.At, j.Eta);
                lines.Add(Muted + Fit("  " + j.Detail, w - Width(time) - 1) + accent + time);
                lines.Add(Base);
            }
        }
        public string[] Frame(int w, int h) {
            lock (sync) {
                dirty = false;
                if (w < 42 || h < 12)
                    return new string[] { Mint + Fit("COMSOL " + version, w), Base + Fit("请放大窗口至 43 列、12 行", w) };
                var lines = new List<string>();
                lines.Add(Mint + " COMSOL  " + (monitor ? Base : Focus) + " N 新建 " + (monitor ? Focus : Base) +
                    " P 进度 " + Muted + Spaces(w - 25 - version.Length) + version);
                if (monitor) Progress(lines, w, h);
                else EditPage(lines, w, h);
                while (lines.Count < h - 2) lines.Add(Base);
                string status = monitor ? " W/S 切换   PgUp/PgDn 翻页   K 终止" :
                    " W/S 移动   空格 多选   A 全选   1,3 编号   PgUp/PgDn 翻页   F5 刷新";
                string keys = monitor ? " N 新建    Q 退出界面" : pane == 2 ?
                    " Tab 切换   Enter 提交   Shift+Tab 返回   Q 退出" :
                    " Tab 切换   Enter 下一项   Ctrl+Enter 提交   Q 退出";
                if (killDir != null) lines.Add(Red + Fit(" Y 确认终止 / 其他键取消   " + killName, w));
                else if (notice.Length != 0) lines.Add(Gold + Fit(" " + notice, w));
                else lines.Add(Muted + Fit(status, w));
                lines.Add(Mint + Fit(keys, w));
                return lines.ToArray();
            }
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
            lock (sync) if (!resize && !dirty) return;
            string[] next = Frame(w, h);
            var buffer = new StringBuilder();
            if (resize) buffer.Append(Base + Esc + "2J");
            for (int i = 0; i < next.Length; i++) {
                if (!resize && previous != null && i < previous.Length && previous[i] == next[i]) continue;
                buffer.Append(Esc).Append(i + 1).Append(";1H").Append(Base).Append(next[i]).Append(Base + Esc + "K");
            }
            if (buffer.Length > 0) Console.Write(buffer.ToString());
            previous = next;
            width = w; height = h;
        }
        void Mouse(Input e) {
            lock (sync) {
                if (busy || !ready || killDir != null || invalidNumber || width < 42 || height < 12) return;
                int x = e.MouseX, y = e.MouseY;
                bool wheel = (e.Control & 4) != 0;
                if (!wheel && (e.Control != 0 || (e.Repeat & 1) == 0)) return;
                if (!wheel && y == 0) {
                    if (x >= 9 && x < 25) { monitor = x >= 17; dirty = true; }
                    return;
                }
                if (monitor) {
                    if (wheel) Key(e.Wheel > 0 ? ConsoleKey.UpArrow : ConsoleKey.DownArrow, '\0', false, false);
                    else if (y >= 5 && y < height - 2) {
                        int target = job / cards * cards + (y - 5) / 4;
                        if (target < jobs.Length) { job = target; dirty = true; }
                    }
                    return;
                }
                Current.CommitNumbers();
                if (y >= 2 && y < 3 + rows) {
                    pane = mode == 1 || x < (width - 2) * 55 / 100 ? 0 : 1;
                    if (wheel) Current.Move(e.Wheel > 0 ? -1 : 1);
                    else if (y >= 3) {
                        int idx = Current.Top + y - 3;
                        if (idx < Current.Items.Length) { Current.Index = idx; Current.Toggle(); }
                    }
                } else if (y >= 5 + rows && y <= 7 + rows) {
                    pane = 2;
                    int first = cpu / cpuPageSize * cpuPageSize;
                    int count = Math.Min(layout.Length + 1 - first, cpuPageSize);
                    if (wheel) cpu = Wrap(cpu + (e.Wheel > 0 ? -1 : 1), layout.Length + 1);
                    else if (y > 5 + rows) cpu = first + Math.Min(count - 1, x / (width / count));
                } else if (!wheel && y == 1) {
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
            try {
                while (!stop.WaitOne(0)) {
                    Draw();
                    uint result = WaitForSingleObject(stdin, 100);
                    if (result == 258) continue;
                    int n;
                    if (result != 0 || !ReadEvents(stdin, events, events.Length, out n)) throw new Win32Exception();
                    for (int i = 0; i < n; i++) {
                        var e = events[i];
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
                try { SetSample(CpuGroups.Sample(stop)); }
                catch { SetSample(null); if (stop.WaitOne(3000)) break; }
            }
        }
        public bool Start() {
            if (!GetConsoleMode(stdin, out oldIn) || !GetConsoleMode(stdout, out oldOut)) return false;
            if (!SetConsoleMode(stdout, oldOut | 5)) return false;
            if (!SetConsoleMode(stdin, (oldIn | 0x98u) & ~0x247u)) {
                SetConsoleMode(stdout, oldOut); return false;
            }
            Console.Write(Esc + "?1049h" + Esc + "?25l");
            input = new Thread(EventLoop) { IsBackground = true };
            sampler = new Thread(SampleLoop) { IsBackground = true };
            input.Start();
            sampler.Start();
            return true;
        }
        public void Dispose() {
            stop.Set();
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
