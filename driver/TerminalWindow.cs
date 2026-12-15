// Optional Windows surface for the same terminal frame, keys and hit targets.
// No display dependencies are loaded by the scheduler or the console-only client.
namespace ComsolCli
{
    using System.Collections.Generic;
    using System.Drawing;
    using System.Drawing.Drawing2D;
    using System.Drawing.Text;
    using System.Text.RegularExpressions;
    using System.Windows.Forms;

    public sealed partial class Terminal
    {
        // Both the live window and the documentation screenshots use this painter.
        public sealed class Grid : IDisposable
        {
            public readonly int CellWidth, CellHeight;
            readonly Font body, strong, han, hanStrong, symbol;
            readonly StringFormat format;
            readonly Dictionary<Color, SolidBrush> brushes = new Dictionary<Color, SolidBrush>();
            readonly Color background = Color.FromArgb(13,18,26);
            static readonly Regex Sgr = new Regex(@"\x1b\[(1|22);38;2;(\d+);(\d+);(\d+);48;2;(\d+);(\d+);(\d+)m");
            public Grid(int dpi, int availableWidth, int availableHeight) {
                // Use the monitor's scale, constrained only on small desktops. Resizing the
                // window changes the number of rows and columns, not the user's font size.
                double scale = Math.Min(Math.Max(1, dpi / 96.0),
                    Math.Min(availableWidth / (94.0 * 11), availableHeight / (22.0 * 28)));
                scale = Math.Max(0.75, scale);
                CellWidth = (int)Math.Round(11 * scale);
                CellHeight = (int)Math.Round(28 * scale);
                float size = Math.Min(CellWidth / 11f, CellHeight / 28f);
                body = new Font("Consolas", 19.5f * size, FontStyle.Regular, GraphicsUnit.Pixel);
                strong = new Font("Consolas", 19.5f * size, FontStyle.Bold, GraphicsUnit.Pixel);
                han = new Font("Microsoft YaHei", 17.5f * size, FontStyle.Regular, GraphicsUnit.Pixel);
                hanStrong = new Font("Microsoft YaHei", 17.5f * size, FontStyle.Bold, GraphicsUnit.Pixel);
                symbol = new Font("Segoe UI Symbol", 18f * size, FontStyle.Regular, GraphicsUnit.Pixel);
                format = (StringFormat)StringFormat.GenericTypographic.Clone();
                format.Alignment = format.LineAlignment = StringAlignment.Center;
                format.FormatFlags |= StringFormatFlags.NoWrap;
            }
            SolidBrush Brush(Color c) {
                SolidBrush b;
                if (!brushes.TryGetValue(c, out b)) brushes.Add(c, b = new SolidBrush(c));
                return b;
            }
            static Color ReadColor(Match match, int i) {
                return Color.FromArgb(int.Parse(match.Groups[i].Value), int.Parse(match.Groups[i+1].Value),
                    int.Parse(match.Groups[i+2].Value));
            }
            void Run(Graphics g, string row, int start, int end, ref int x, int y, bool bold, Color ink, Color bg) {
                int w = CellWidth, h = CellHeight, cells = 0;
                for (int i = start; i < end; i++) cells += Cells(row[i]);
                if (bg != background) g.FillRectangle(Brush(bg), x, y, cells*w, h);
                var pen = Brush(ink);
                for (int i = start; i < end; i++) {
                    char c = row[i];
                    int span = Cells(c)*w;
                    if (c == '━' || c == '▄') {
                        int thickness = c == '━' ? Math.Max(2,h/8) : h/3;
                        g.FillRectangle(pen,x,y+(h-thickness)/2,span,thickness);
                    } else if (c != ' ') {
                        Font font = span == w*2 ? (bold ? hanStrong : han) :
                            (c > 127 ? symbol : (bold ? strong : body));
                        g.DrawString(c.ToString(),font,pen,new RectangleF(x,y,span,h),format);
                    }
                    x += span;
                }
            }
            // Use outlines of normal letters. No block elements or font-specific logo glyphs.
            void Brand(Graphics g, Rectangle rect) {
                g.FillRectangle(Brush(background),rect);
                using (var family = new FontFamily("Segoe UI"))
                using (var left = new GraphicsPath())
                using (var right = new GraphicsPath()) {
                    left.AddString("COMSOL",family,(int)FontStyle.Bold,48,Point.Empty,StringFormat.GenericTypographic);
                    right.AddString("TUI",family,(int)FontStyle.Bold,48,
                        new PointF(left.GetBounds().Right+12,0),StringFormat.GenericTypographic);
                    var bounds = RectangleF.Union(left.GetBounds(),right.GetBounds());
                    float scale = Math.Min((rect.Width-CellWidth)/bounds.Width,rect.Height*0.51f/bounds.Height);
                    var state = g.Save();
                    g.SmoothingMode = SmoothingMode.AntiAlias;
                    g.TranslateTransform(rect.X - bounds.Left*scale,rect.Y+(rect.Height-bounds.Height*scale)/2-bounds.Top*scale);
                    g.ScaleTransform(scale,scale);
                    g.FillPath(Brush(Color.FromArgb(223,234,251)),left);
                    g.FillPath(Brush(Color.FromArgb(138,187,255)),right);
                    g.Restore(state);
                }
            }
            // A sample tick typically changes only one or two lines. Leave every other
            // pixel untouched, including the header and long model/recipe lists.
            public Rectangle PaintFrame(Terminal ui, Graphics g, int cols, int rows, ref string[] previous) {
                var lines = ui.Frame(cols,rows);
                bool full = previous == null || lines.Length != previous.Length;
                int first = rows, last = -1;
                g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
                if (full) g.Clear(background);
                for (int i = 0; i < lines.Length; i++) {
                    string row = lines[i];
                    if (!full && row == previous[i]) continue;
                    first = Math.Min(i, first); last = i;
                    int x = 0, y = i*CellHeight;
                    if (!full) g.FillRectangle(Brush(background),0,y,cols*CellWidth,CellHeight);
                    int pos = 0;
                    bool bold = false;
                    Color fg = Color.White, bg = background;
                    for (Match m = Sgr.Match(row); m.Success; m = m.NextMatch()) {
                        if (m.Index > pos) Run(g,row,pos,m.Index,ref x,y,bold,fg,bg);
                        bold = m.Groups[1].Value == "1";
                        fg = ReadColor(m,2); bg = ReadColor(m,5);
                        pos = m.Index + m.Length;
                    }
                    Run(g,row,pos,row.Length,ref x,y,bold,fg,bg);
                }
                if (ui.logoCols > Product.Length && cols >= 42 && rows >= 17 &&
                    first <= ui.navY+2 && last >= ui.navY) {
                    Brand(g,new Rectangle(ui.inset*CellWidth,ui.navY*CellHeight,ui.logoCols*CellWidth,3*CellHeight));
                    first = Math.Min(first,ui.navY); last = Math.Max(last,ui.navY+2);
                }
                previous = lines;
                return last < first ? Rectangle.Empty : new Rectangle(0,first*CellHeight,cols*CellWidth,(last-first+1)*CellHeight);
            }
            public Bitmap Snapshot(Terminal ui, int cols, int rows) {
                var image = new Bitmap(cols*CellWidth,rows*CellHeight);
                string[] previous = null;
                using (var g = Graphics.FromImage(image)) PaintFrame(ui,g,cols,rows,ref previous);
                return image;
            }
            public void Dispose() {
                foreach (var brush in brushes.Values) brush.Dispose();
                body.Dispose(); strong.Dispose(); han.Dispose(); hanStrong.Dispose(); symbol.Dispose();
                format.Dispose();
            }
        }

        [DllImport("user32")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr value);
        [DllImport("user32")] static extern uint GetDpiForWindow(IntPtr hwnd);
        [DllImport("user32")] static extern bool ShowWindow(IntPtr window, int command);
        [DllImport("kernel32")] static extern uint GetConsoleProcessList([Out] uint[] ids, uint count);
        [DllImport("dwmapi")] static extern int DwmGetWindowAttribute(IntPtr hwnd, int attribute, out Rect value, int size);

        public static Size WindowedSize(Size area) {
            int width = (int)Math.Round(area.Width * (area.Width < 1400 ? .97 : .90));
            int height = (int)Math.Round(area.Height * (area.Height < 800 ? .98 : .94));
            return new Size(width,height);
        }

        sealed class Window : Form
        {
            readonly Terminal ui;
            readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
            readonly IntPtr console;
            Grid grid;
            Bitmap image;
            string[] lines;
            int offsetX, offsetY;
            bool quitting, fullScreen = true;
            Rectangle windowed;
            public Window(Terminal owner, Screen screen, IntPtr hide) {
                ui = owner; console = hide;
                Text = Product;
                StartPosition = FormStartPosition.Manual;
                AutoScaleMode = AutoScaleMode.None;
                ImeMode = ImeMode.Disable;
                BackColor = Color.FromArgb(13,18,26);
                KeyPreview = true;
                DoubleBuffered = true;
                FormBorderStyle = FormBorderStyle.None;
                Bounds = screen.Bounds;
                SetScale(CurrentDpi(),screen);
                timer.Interval = 32;
                timer.Tick += delegate {
                    if (ui.stop.WaitOne(0)) { quitting = true; Close(); return; }
                    if (WindowState == FormWindowState.Minimized) return;
                    try { Render(); }
                    catch (Exception ex) {
                        timer.Stop();
                        ui.commands.Add(new UiCommand { Kind="Error", JobDir=ex.Message });
                        quitting = true; Close();
                    }
                };
            }
            int CurrentDpi() {
                try {
                    int dpi = (int)GetDpiForWindow(Handle);
                    if (dpi > 0) return dpi;
                } catch (EntryPointNotFoundException) { }
                using (var g = CreateGraphics()) return (int)g.DpiX;
            }
            void SetScale(int dpi, Screen screen) {
                Size client = SizeFromClientSize(Size.Empty);
                Size target = fullScreen ? screen.Bounds.Size : WindowedSize(screen.WorkingArea.Size);
                if (grid != null) grid.Dispose();
                grid = new Grid(dpi,target.Width-client.Width,target.Height-client.Height);
                MinimumSize = SizeFromClientSize(new Size(42*grid.CellWidth,12*grid.CellHeight));
                lock (ui.sync) ui.windowHint = fullScreen ? "窗口" : "全屏";
                lines = null;
            }
            static Rectangle FitToArea(Rectangle rect, Rectangle area) {
                int w = Math.Min(rect.Width,area.Width), h = Math.Min(rect.Height,area.Height);
                return new Rectangle(Math.Max(area.Left,Math.Min(rect.Left,area.Right-w)),
                    Math.Max(area.Top,Math.Min(rect.Top,area.Bottom-h)),w,h);
            }
            void ToggleFullScreen() {
                var screen = Screen.FromHandle(Handle);
                if (!fullScreen) windowed = WindowState == FormWindowState.Normal ? Bounds : RestoreBounds;
                WindowState = FormWindowState.Normal;
                fullScreen = !fullScreen;
                FormBorderStyle = fullScreen ? FormBorderStyle.None : FormBorderStyle.Sizable;
                SetScale(CurrentDpi(),screen);
                var work = screen.WorkingArea;
                if (fullScreen) Bounds = screen.Bounds;
                else if (windowed.IntersectsWith(work)) Bounds = FitToArea(windowed,work);
                else {
                    Bounds = new Rectangle(work.Location,WindowedSize(work.Size));
                    // Compensate for the invisible resize border on the first restore.
                    Rect frame;
                    if (DwmGetWindowAttribute(Handle,9,out frame,Marshal.SizeOf(typeof(Rect))) == 0 && frame.Right > frame.Left)
                        Location = new Point(Left + work.Left - frame.Left,Top + work.Top - frame.Top);
                }
                Render();
                Invalidate();
            }
            protected override void OnShown(EventArgs e) {
                // A successful start means the form has painted, not just that a thread exists.
                Render();
                Refresh();
                if (console != IntPtr.Zero) ShowWindow(console,0);
                timer.Start();
                Activate();
                base.OnShown(e);
            }
            protected override void WndProc(ref Message m) {
                if (m.Msg == 0x02E0 && grid != null) { // WM_DPICHANGED
                    var next = (Rect)Marshal.PtrToStructure(m.LParam,typeof(Rect));
                    var suggested = Rectangle.FromLTRB(next.Left,next.Top,next.Right,next.Bottom);
                    var screen = Screen.FromRectangle(suggested);
                    SetScale((int)(m.WParam.ToInt64() & 0xffff),screen);
                    Bounds = fullScreen ? screen.Bounds : FitToArea(suggested,screen.WorkingArea);
                    Invalidate();
                    return;
                }
                if (m.Msg == 0x007E && grid != null) { // WM_DISPLAYCHANGE, including remote desktop resize
                    base.WndProc(ref m);
                    var screen = Screen.FromHandle(Handle);
                    SetScale(CurrentDpi(),screen);
                    if (fullScreen) Bounds = screen.Bounds;
                    Invalidate();
                    return;
                }
                // Ignore typematic repeats of commands that change the model selection or submit work.
                if (m.Msg == 0x0100 && (m.LParam.ToInt64() & (1L<<30)) != 0) {
                    var key = (Keys)m.WParam.ToInt32();
                    if (key == Keys.Delete || key == Keys.Return || key == Keys.Space || key == Keys.F11) return;
                }
                base.WndProc(ref m);
            }
            public void Render() {
                Size size = ClientSize;
                if (size.Width < grid.CellWidth || size.Height < grid.CellHeight) return;
                int cols = size.Width / grid.CellWidth, rows = size.Height / grid.CellHeight;
                bool resize = image == null || cols*grid.CellWidth != image.Width || rows*grid.CellHeight != image.Height;
                if (resize) {
                    if (image != null) image.Dispose();
                    image = new Bitmap(cols*grid.CellWidth, rows*grid.CellHeight);
                    lines = null;
                }
                int x = (size.Width-image.Width)/2, y = (size.Height-image.Height)/2;
                if (resize || x != offsetX || y != offsetY) {
                    offsetX = x; offsetY = y;
                    Invalidate();
                }
                lock (ui.sync) if (lines != null && !ui.dirty) return;
                Rectangle changed;
                using (var g = Graphics.FromImage(image)) changed = grid.PaintFrame(ui,g,cols,rows,ref lines);
                if (!changed.IsEmpty) { changed.Offset(offsetX,offsetY); Invalidate(changed); }
            }
            protected override void OnPaint(PaintEventArgs e) {
                if (image != null) e.Graphics.DrawImageUnscaled(image,offsetX,offsetY);
            }
            protected override bool IsInputKey(Keys keyData) { return true; }
            protected override void OnKeyDown(KeyEventArgs e) {
                if (e.Alt) { base.OnKeyDown(e); return; }
                if (e.KeyCode == Keys.F11) {
                    e.Handled = e.SuppressKeyPress = true;
                    ToggleFullScreen();
                    return;
                }
                char ch = (char)0;
                if (e.KeyCode >= Keys.D0 && e.KeyCode <= Keys.D9) ch = (char)e.KeyValue;
                if (e.KeyCode >= Keys.NumPad0 && e.KeyCode <= Keys.NumPad9) ch = (char)('0'+e.KeyValue-(int)Keys.NumPad0);
                if (e.KeyCode == Keys.Oemcomma) ch = ',';
                ui.Key((ConsoleKey)e.KeyValue,ch,e.Shift,e.Control);
                e.Handled = e.SuppressKeyPress = true;
                Render();
            }
            void PointInput(MouseEventArgs e, bool wheel) {
                if (e.X < offsetX || e.Y < offsetY) return;
                var input = new Input { Type=2, Repeat=1, MouseX=(short)((e.X-offsetX)/grid.CellWidth),
                    MouseY=(short)((e.Y-offsetY)/grid.CellHeight) };
                if (wheel) { input.Control = 4; input.Wheel = (short)e.Delta; }
                ui.Mouse(input);
                Render();
            }
            protected override void OnMouseDown(MouseEventArgs e) { if (e.Button == MouseButtons.Left) PointInput(e,false); }
            protected override void OnMouseWheel(MouseEventArgs e) { PointInput(e,true); }
            protected override void OnFormClosing(FormClosingEventArgs e) {
                if (quitting || e.CloseReason == CloseReason.WindowsShutDown) return;
                e.Cancel = true;
                lock (ui.sync) if (!ui.busy && !ui.installing) ui.commands.Add(new UiCommand { Kind="Quit" });
            }
            protected override void Dispose(bool disposing) {
                if (disposing) {
                    timer.Dispose();
                    if (image != null) image.Dispose();
                    if (grid != null) grid.Dispose();
                }
                base.Dispose(disposing);
            }
        }

        Thread windowThread;
        public bool StartWindow(bool legacyRestart) {
            IntPtr host = GetAncestor(GetConsoleWindow(),3);
            var cls = new StringBuilder(128);
            if (host != IntPtr.Zero) GetClassName(host,cls,cls.Capacity);
            bool classic = cls.ToString() == "ConsoleWindowClass";
            bool terminal = cls.ToString() == "CASCADIA_HOSTING_WINDOW_CLASS" ||
                !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("WT_SESSION"));
            bool launcher = !string.IsNullOrEmpty(Environment.GetEnvironmentVariable("COMSOL_TUI_LAUNCHER"));
            bool visible = host != IntPtr.Zero && IsWindowVisible(host);
            // A relaunch may inherit an invisible console. The desktop form can open independently.
            if (!launcher && !legacyRestart && !terminal && !(classic && visible)) return false;
            // v2.0 and v2.1.0 relaunch inside the previous PowerShell. Only their
            // dedicated console has the extra waiting process. Never hide a Terminal tab.
            IntPtr hide = IntPtr.Zero;
            if (visible && classic && !terminal && (legacyRestart || launcher) &&
                GetConsoleProcessList(new uint[4],4) == (legacyRestart ? 3 : 2)) hide = host;
            bool opened = false;
            using (var started = new ManualResetEvent(false)) {
                windowThread = new Thread(delegate() {
                    try {
                        try { SetThreadDpiAwarenessContext(new IntPtr(-4)); } catch (EntryPointNotFoundException) { }
                        Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException,true);
                        var screen = visible ? Screen.FromHandle(host) : Screen.FromPoint(System.Windows.Forms.Cursor.Position);
                        using (var view = new Window(this,screen,hide)) {
                            view.Shown += delegate { opened = true; started.Set(); };
                            Application.Run(view);
                        }
                    } catch (Exception ex) {
                        if (opened) commands.Add(new UiCommand { Kind="Error", JobDir=ex.Message });
                    } finally {
                        if (!opened) started.Set();
                        if (hide != IntPtr.Zero) ShowWindow(hide,4);
                    }
                }) { IsBackground = true };
                windowThread.SetApartmentState(ApartmentState.STA);
                windowThread.Start();
                started.WaitOne();
            }
            if (!opened) return false;
            sampler = new Thread(SampleLoop) { IsBackground = true };
            sampler.Start();
            return true;
        }
        partial void CloseWindow() { if (windowThread != null) windowThread.Join(); }
    }
}
