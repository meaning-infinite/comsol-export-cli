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
        static readonly string[] Wordmark = {
            "█▀▀  █▀█  █▀▄▀█  █▀▀  █▀█  █  ",
            "█    █ █  █ ▀ █  ▀▀█  █ █  █  ",
            "▀▀▀  ▀▀▀  ▀   ▀  ▀▀▀  ▀▀▀  ▀▀▀"
        };
        readonly object sync = new object();
        readonly BlockingCollection<UiCommand> commands = new BlockingCollection<UiCommand>();
        readonly ManualResetEvent stop = new ManualResetEvent(false);
        readonly string version;
        readonly CpuGroup[] layout;
        CpuGroup[] sample;
        UiJob[] active = new UiJob[0], recent = new UiJob[0];
        UiJob[] Jobs { get { return history ? recent : active; } }
        UiJob lastResult;
        string liveSelection;
        ChoiceList models, exports, recipes;
        ChoiceList Models { get { return mode == 2 ? exports : models; } }
        ChoiceList Current { get { return pane == 1 ? recipes : Models; } }
        int mode, pane, cpu, job, rows = 6, cards = 1, cpuPageSize = 1;
        // The painter records the exact screen coordinates for native mouse input.
        int inset, inner, navX, navY, modeY, panelY, itemsY, leftWidth, cpuY, jobY, jobHeight, switchY, switchX;
        int cpuStart, cpuFirst, cpuLast, cpuWidth, cpuAuto, cpuAutoWidth;
        bool monitor, history, busy, ready, haveSnapshot, invalidNumber, dirty = true, blocks = true;
        string notice = "", killDir, killName;
        string tick = "✓", pointer = "›", rule = "━", ellipsis = "…";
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
                haveSnapshot = true;
                string dir = job < Jobs.Length ? Jobs[job].Dir : null;
                var live = new List<UiJob>();
                var finished = new List<UiJob>();
                foreach (UiJob row in next ?? new UiJob[0]) {
                    if (row.Status == "running" || row.Status == "pending") live.Add(row);
                    else finished.Add(row);
                }
                // An idle screen may acknowledge a job we just watched. Never promote
                // a stale job from an earlier session to the active view on opening.
                if (live.Count != 0) lastResult = null;
                else if (active.Length != 0) {
                    lastResult = finished.Find(j => Array.Exists(active, previous => previous.Dir == j.Dir));
                }
                active = live.ToArray();
                recent = finished.ToArray();
                job = Math.Max(0, Array.FindIndex(Jobs, j => j.Dir == dir));
                if (monitor) dirty = true;
            }
        }
        void Page(bool progress, bool showHistory) {
            if (history != showHistory) {
                if (showHistory) {
                    liveSelection = job < active.Length ? active[job].Dir : null;
                    job = 0;
                } else job = Math.Max(0, Array.FindIndex(active, j => j.Dir == liveSelection));
            }
            history = showHistory;
            monitor = progress;
            dirty = true;
        }
        public void SetSample(CpuGroup[] next) { lock (sync) { sample = next; dirty = true; } }
        public void Notify(string message, bool submitted) {
            lock (sync) {
                busy = false;
                notice = message ?? "";
                if (submitted) {
                    Page(true, false);
                    active = new UiJob[0];
                    haveSnapshot = false;
                    lastResult = null;
                    job = pane = 0;
                }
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
                if (key == ConsoleKey.P) { Page(true, false); return; }
                if (monitor && (key == ConsoleKey.H || (history && key == ConsoleKey.Escape))) {
                    Page(true, !history); return;
                }
                if (key == ConsoleKey.N || (monitor && key == ConsoleKey.Escape)) { Page(false, false); return; }
                int step = key == ConsoleKey.UpArrow || key == ConsoleKey.LeftArrow || key == ConsoleKey.W ? -1 :
                    key == ConsoleKey.DownArrow || key == ConsoleKey.RightArrow || key == ConsoleKey.S ? 1 : 0;
                int pg = key == ConsoleKey.PageUp ? -1 : key == ConsoleKey.PageDown ? 1 : 0;
                if (monitor) {
                    if (Jobs.Length == 0) return;
                    if (key == ConsoleKey.Tab) step = shift ? -1 : 1;
                    if (step != 0) job = Wrap(job + step, Jobs.Length);
                    if (pg != 0) job = Math.Max(0, Math.Min(Jobs.Length - 1, job + pg * cards));
                    if (key == ConsoleKey.Home) job = 0;
                    if (key == ConsoleKey.End) job = Jobs.Length - 1;
                    if (!history && !busy && key == ConsoleKey.K && Jobs[job].Status == "running") {
                        killDir = Jobs[job].Dir; killName = Jobs[job].Name;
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
                    if (pg != 0) {
                        int target = cpu == 0 && pg > 0 ? cpuPageSize + 1 : cpu + pg * cpuPageSize;
                        cpu = Math.Max(0, Math.Min(layout.Length, target));
                    }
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
        // Pad/truncate at terminal cell boundaries; keep identifying suffixes of long model names.
        string Name(string text, int size) {
            if (size < 13 || Width(text ?? "") <= size) return Fit(text, size);
            int from = text.Length, suffix = 0;
            while (from > 0 && suffix + Cells(text[from - 1]) <= size / 2 - 1)
                suffix += Cells(text[--from]);
            return Fit(text, size - suffix) + Fit(text.Substring(from), suffix);
        }

        // The title owns its own vertical band. Keep a compact text version for small windows.
        void Header(List<string> lines, int h) {
            if (h >= 23) lines.Add("");
            bool tall = h >= 17;
            bool logo = blocks && tall && inner >= 66;
            int reserve = logo ? Wordmark[0].Length : 11;
            navX = reserve + (inner - reserve - 21 - version.Length) / 2;
            navY = lines.Count + (tall ? 1 : 0);
            string[] shades = { "218;234;255", "157;196;246", "115;161;222" };
            for (int i = tall ? 0 : 1; i <= (tall ? 2 : 1); i++) {
                string title = logo ? Paint(shades[i], Canvas, true) + Wordmark[i] :
                    (i == 1 ? Accent + "C O M S O L" : Spaces(reserve));
                if (i == 1) {
                    title += Base + Spaces(navX - reserve) +
                        (monitor ? Muted : Paint(Ink, HeaderBg, true)) + "  N 新建  " + Base + " " +
                        (monitor ? Paint(Ink, HeaderBg, true) : Muted) + "  P 进度  ";
                }
                if (i == (tall ? 0 : 1)) {
                    int used = tall ? reserve : navX + 21;
                    title += Muted + Spaces(inner - used - version.Length) + version;
                }
                lines.Add(title);
            }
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
                else if (list.HasMarks) label += "  已选 " + list.Count;
                return Section(focused, label, range, w);
            }
            int i = list.Top + line;
            string body;
            if (i >= list.Items.Length) {
                body = Subtle + Fit(line == 0 ? (ready ? "   暂无" : "   读取中…") : "", w - 1);
            } else {
                bool here = i == list.Index && focused;
                bool chosen = (!focused || list.HasMarks) && list.Marked(i);
                string bg = here ? CursorBg : chosen ? MarkBg : Surface;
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
            int anchor = monitor ? (job < Jobs.Length ? Jobs[job].Group : 0) : cpu - 1;
            if (anchor < 0 || anchor >= n) anchor = 0;
            cpuFirst = (anchor / perPage) * perPage;
            cpuLast = Math.Min(n, cpuFirst + perPage);
            int count = Math.Max(1, cpuLast - cpuFirst);
            cpuWidth = Math.Min(30 + gap, (room + gap) / count);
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
            lines.Add(line);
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
            int space = h >= 22 ? 2 : 1;
            int available = h - lines.Count - 1 - space - cpuLines - 2;
            int useful = Math.Max(Models.Items.Length, mode == 1 ? 0 : recipes.Items.Length);
            rows = Math.Max(1, Math.Min(available, Math.Max(6, useful)));
            Models.Scroll(rows);
            recipes.Scroll(rows);
            leftWidth = mode == 1 ? inner : (inner - 2) * 55 / 100;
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
            lines.Add(Muted + "  " + detail);
            if (space > 1) lines.Add("");
            CpuRows(lines);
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
        string Record(UiJob j, bool here) {
            string bg = here ? CursorBg : Surface;
            string spent = j.Elapsed < 0 ? "" : Duration(j.Elapsed) + " ";
            string stage = " " + j.Stage + "  ";
            return Paint(Teal, bg, true) + (here ? " " + pointer : "  ") +
                Paint(StatusColor(j), bg, true) + stage + Paint(Ink, bg) +
                Name(j.Name, inner - 2 - Width(stage) - spent.Length) + Paint(Quiet, bg) + spent;
        }
        void JobCard(List<string> lines, UiJob j, bool here) {
            string color = StatusColor(j);
            string mark = here ? " " + pointer : "  ";
            string stage = " " + j.Stage + "  ";
            string group = j.Group < 0 ? "" : "  G" + j.Group + "  " + Usage(j.Group) + " ";
            string bg = here ? CursorBg : Surface;
            lines.Add(Paint(Teal, bg, true) + mark + Paint(color, bg, true) + stage +
                Paint(Ink, bg, here) + Name(j.Name, inner - 2 - Width(stage) - group.Length) + Paint(Quiet, bg) + group);
            if (j.Status == "pending") {
                lines.Add(Muted + Fit("   " + j.Detail, inner));
                lines.Add("");
            } else {
                string pct = j.Pct < 0 ? "  --" : (j.Pct + "%").PadLeft(4);
                lines.Add("  " + JobMeter(j.Pct, inner - 9, j.Export) + Paint(color, Canvas, true) + "  " + pct);
                string clocks = "+" + Duration(j.Elapsed) + "  ~" + Duration(j.Eta) + "  ";
                string due = Due(j.At, j.Eta);
                int space = inner - clocks.Length - Width(due) - 1;
                lines.Add(Muted + Fit(space < 9 ? "" : "  " + j.Detail, space - 2) + "  " +
                    Base + clocks + Paint(color, Canvas, true) + due);
            }
        }
        void Progress(List<string> lines, int h) {
            CpuRows(lines);
            if (h >= 18) lines.Add("");
            if (!haveSnapshot) {
                switchY = -1;
                jobY = h;
                lines.Add(Muted + "  读取队列…");
                return;
            }
            int live = Array.FindAll(active, j => j.Status == "running").Length;
            string queue = "运行 " + live + "    排队 " + (active.Length - live);
            string records = "最近记录 " + recent.Length;
            string action = history ? " H  返回进度 " : " H  " + records + " ";
            switchX = inner - Width(action);
            switchY = lines.Count;
            jobHeight = history ? 1 : h >= 16 ? 4 : 3;
            int reserve = history ? 3 : 2;
            int gap = h >= 19 ? 1 : 0;
            cards = Math.Max(1, (h - lines.Count - 1 - gap - reserve) / jobHeight);
            int first = job / cards * cards;
            string title = history ? records : queue;
            string page = Jobs.Length > cards ? "   " + (job + 1) + "/" + Jobs.Length : "";
            lines.Add(Accent + Fit(title + page, switchX) + Paint(Blue, HeaderBg) + action);
            if (gap != 0) lines.Add("");
            jobY = lines.Count;
            if (Jobs.Length == 0) {
                lines.Add(Muted + (history ? "  暂无历史记录" : "  当前没有运行或排队的作业"));
                if (!history && lastResult != null && lines.Count + 2 <= h - 2) {
                    lines.Add("");
                    lines.Add(Record(lastResult, false));
                    if (lastResult.Status == "failed" && lines.Count < h - 2)
                        lines.Add(Red + Fit("  " + lastResult.Detail, inner));
                }
                return;
            }
            for (int i = first; i < Math.Min(Jobs.Length, first + cards); i++) {
                if (history) lines.Add(Record(Jobs[i], i == job));
                else {
                    JobCard(lines, Jobs[i], i == job);
                    if (jobHeight == 4) lines.Add("");
                }
            }
            if (history) lines.Add(Muted + Fit("  " + Jobs[job].Detail, inner));
        }
        string Hints(params string[] pairs) {
            string result = "";
            int used = 0;
            for (int i = 0; i < pairs.Length; i += 2) {
                int size = Width(pairs[i]) + Width(pairs[i+1]) + 4;
                if (used + size > inner) continue;
                result += Paint(Ink, Heading, true) + " " + pairs[i] + " " + Muted + " " + pairs[i+1] + " ";
                used += size;
            }
            return result;
        }
        public string[] Frame(int w, int h) {
            lock (sync) {
                dirty = false;
                if (w < 42 || h < 12)
                    return new string[] { Accent + Fit("COMSOL " + version, w), Base + Fit("请放大窗口至 43 列、12 行", w) };
                inset = w >= 72 ? 2 : 1;
                inner = w - inset * 2;
                var lines = new List<string>();
                Header(lines, h);
                if (monitor) Progress(lines, h);
                else EditPage(lines, h);
                while (lines.Count < h - 2) lines.Add("");
                bool padBottom = h >= 17 && killDir == null && notice.Length == 0;
                if (killDir != null) lines.Add(Red + Fit(" Y 确认终止 / 其他键取消   " + killName, inner));
                else if (notice.Length != 0) lines.Add(Gold + Fit(" " + notice, inner));
                else if (!padBottom) lines.Add("");
                if (monitor) {
                    if (Jobs.Length == 0) lines.Add(Hints("N","新建","Q","退出"));
                    else if (history) lines.Add(Hints("W/S","移动","PgUp/Dn","翻页","Q","退出"));
                    else if (Jobs[job].Status == "running")
                        lines.Add(Hints("N","新建","Q","退出","K","终止","W/S","移动","PgUp/Dn","翻页"));
                    else lines.Add(Hints("N","新建","Q","退出","W/S","移动","PgUp/Dn","翻页"));
                } else if (pane == 2) lines.Add(Hints("Enter","提交","Tab","切区","Q","退出","W/S","选组","Shift+Tab","返回"));
                else lines.Add(Hints("Tab","切区","空格","多选","Q","退出","W/S","移动","A","全选","Enter","下一项","F5","刷新"));
                if (padBottom) lines.Add("");
                for (int i = 0; i < lines.Count; i++) lines[i] = Spaces(inset) + lines[i];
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
                int x = e.MouseX - inset, y = e.MouseY;
                if (x < 0 || x >= inner) return;
                bool wheel = (e.Control & 4) != 0;
                if (!wheel && (e.Control != 0 || (e.Repeat & 1) == 0)) return;
                if (!wheel && y == navY) {
                    if (x >= navX && x < navX + 10) Page(false, false);
                    if (x >= navX + 11 && x < navX + 21) Page(true, false);
                    return;
                }
                if (monitor) {
                    if (wheel) Key(e.Wheel > 0 ? ConsoleKey.UpArrow : ConsoleKey.DownArrow, '\0', false, false);
                    else if (y == switchY && x >= switchX) Page(true, !history);
                    else if (y >= jobY && y < height - 2 && y < jobY + cards * jobHeight) {
                        int target = job / cards * cards + (y - jobY) / jobHeight;
                        if (target < Jobs.Length) { job = target; dirty = true; }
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
            // A few CJK console fonts render the UI glyphs in two cells. Probe once in
            // the alternate screen, then use fixed-width ASCII if the row would drift.
            Console.Write(Esc + "H" + Paint(Canvas, Canvas) + "█▀▄✓›━…");
            try { blocks = Console.CursorLeft == 7; }
            catch (IOException) { blocks = false; }
            if (!blocks) {
                tick = "+"; pointer = ">"; rule = "-"; ellipsis = "~";
                // A double-width check mark does not necessarily rule out the three-line title.
                Console.Write(Esc + "H█▀▄");
                try { blocks = Console.CursorLeft == 3; } catch (IOException) { }
            }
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
