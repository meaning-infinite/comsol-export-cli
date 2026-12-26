// Optional Windows surface for the same terminal frame, keys and hit targets.
// No display dependencies are loaded by the scheduler or the console-only client.
namespace ComsolCli
{
    using System.Drawing;
    using System.IO;
    using System.Windows.Forms;

    public sealed partial class Terminal
    {
        // Loading the ICO into memory lets the updater replace it while this window is open.
        byte[] iconData;
        public void LoadIcon(string path) {
            byte[] data = File.ReadAllBytes(path);
            using (var buffer = new MemoryStream(data,false))
            using (var icon = new Icon(buffer,32,32)) iconData = data;
        }
        Icon GetIcon(int size) {
            if (iconData == null) return null;
            using (var buffer = new MemoryStream(iconData,false)) return new Icon(buffer,size,size);
        }
        [DllImport("shell32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
        static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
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
            readonly Icon appIcon;
            Grid grid;
            Bitmap image;
            string[] lines;
            int offsetX, offsetY;
            bool quitting;
            readonly NameEditor editor;
            // A real edit control provides native IME composition, selection and undo.
            // Validate pasted text before a single-line control can silently truncate it.
            sealed class NameEditor : TextBox
            {
                readonly Terminal ui;
                public NameEditor(Terminal owner) {
                    ui=owner;
                    BorderStyle=BorderStyle.None;
                    ImeMode=ImeMode.On;
                    BackColor=Color.FromArgb(26,38,54);
                    ForeColor=Color.FromArgb(227,235,246);
                    Visible=false;
                    ShortcutsEnabled=true;
                }
                protected override void WndProc(ref Message m) {
                    if(m.Msg==0x0302) { // WM_PASTE
                        string text=ClipboardText();
                        if(text==null) { lock(ui.sync) {ui.notice="无法读取剪贴板";ui.dirty=true;} return; }
                        string value=Text.Remove(SelectionStart,SelectionLength).Insert(SelectionStart,text);
                        if(!ValidName(value)) { lock(ui.sync) ui.ReplaceName(value); return; }
                        SelectedText=text;
                        return;
                    }
                    base.WndProc(ref m);
                }
                protected override void OnTextChanged(EventArgs e) {
                    base.OnTextChanged(e);
                    lock(ui.sync) {
                        if(!ui.renaming || Text==ui.renameText) return;
                        ui.ReplaceName(Text);
                        if(Text!=ui.renameText) {
                            int caret=SelectionStart;
                            Text=ui.renameText;
                            SelectionStart=Math.Min(caret,TextLength);
                        }
                    }
                }
            }
            Font editorFont;
            bool editing;
            void SyncEditor() {
                lock(ui.sync) {
                    bool show=ui.renaming && ui.width>=42 && ui.height>=12;
                    if(!show) {
                        if(editing) { editor.Hide(); Focus(); editing=false; }
                        return;
                    }
                    int h=grid.CellHeight, w=grid.CellWidth;
                    editor.Bounds=new Rectangle(offsetX+(ui.inset+ui.deviceX+1)*w,
                        offsetY+ui.renameY*h+(h-editor.PreferredHeight)/2,(ui.deviceWidth-2)*w,editor.PreferredHeight);
                    if(!editing) {
                        editor.Text=ui.renameText;
                        editing=true;
                        editor.Show();
                        editor.Focus();
                        editor.SelectAll();
                    }
                }
            }
            public Window(Terminal owner, Screen screen, IntPtr hide) {
                ui = owner; console = hide;
                Text = Product;
                appIcon = ui.GetIcon(SystemInformation.IconSize.Width);
                if (appIcon != null) Icon = appIcon;
                StartPosition = FormStartPosition.Manual;
                AutoScaleMode = AutoScaleMode.None;
                ImeMode = ImeMode.Disable;
                editor=new NameEditor(ui);
                Controls.Add(editor);
                BackColor = Color.FromArgb(13,18,26);
                KeyPreview = true;
                DoubleBuffered = true;
                // Let Windows maximize inside this monitor's work area, including
                // after a restart. Set the normal bounds first for native Restore.
                FormBorderStyle = FormBorderStyle.Sizable;
                var work = screen.WorkingArea;
                Bounds = new Rectangle(work.Location,WindowedSize(work.Size));
                SetScale(CurrentDpi(),screen);
                Rect frame;
                if (DwmGetWindowAttribute(Handle,9,out frame,Marshal.SizeOf(typeof(Rect))) == 0 && frame.Right > frame.Left)
                    Location = new Point(Left + work.Left - frame.Left,Top + work.Top - frame.Top);
                WindowState = FormWindowState.Maximized;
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
                Size target = screen.WorkingArea.Size;
                if (grid != null) grid.Dispose();
                grid = new Grid(dpi,target.Width-client.Width,target.Height-client.Height);
                Font prior=editorFont;
                editorFont=new Font("Microsoft YaHei UI",grid.CellHeight*0.52f,FontStyle.Regular,GraphicsUnit.Pixel);
                editor.Font=editorFont;
                if(prior!=null) prior.Dispose();
                MinimumSize = SizeFromClientSize(new Size(42*grid.CellWidth,12*grid.CellHeight));
                lines = null;
            }
            static Rectangle FitToArea(Rectangle rect, Rectangle area) {
                int w = Math.Min(rect.Width,area.Width), h = Math.Min(rect.Height,area.Height);
                return new Rectangle(Math.Max(area.Left,Math.Min(rect.Left,area.Right-w)),
                    Math.Max(area.Top,Math.Min(rect.Top,area.Bottom-h)),w,h);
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
                    if (WindowState == FormWindowState.Normal) Bounds = FitToArea(suggested,screen.WorkingArea);
                    else base.WndProc(ref m);
                    Invalidate();
                    return;
                }
                // Remote desktop resolution changes and taskbar moves/resizes.
                if (grid != null && (m.Msg == 0x007E || (m.Msg == 0x001A && m.WParam.ToInt64() == 0x002F))) {
                    base.WndProc(ref m);
                    var screen = Screen.FromHandle(Handle);
                    SetScale(CurrentDpi(),screen);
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
                // Also follow changes made with the title bar or Windows shortcuts.
                string hint = WindowState == FormWindowState.Maximized ? "还原" : "最大化";
                lock (ui.sync) {
                    ui.ExpireSample();
                    if (lines != null && !ui.dirty && ui.windowHint == hint) return;
                    ui.windowHint = hint;
                }
                Rectangle changed;
                using (var g = Graphics.FromImage(image)) changed = grid.PaintFrame(ui,g,cols,rows,ref lines);
                SyncEditor();
                if (!changed.IsEmpty) { changed.Offset(offsetX,offsetY); Invalidate(changed); Update(); }
            }
            protected override void OnPaint(PaintEventArgs e) {
                if (image != null) e.Graphics.DrawImageUnscaled(image,offsetX,offsetY);
            }
            protected override bool IsInputKey(Keys keyData) { return true; }
            protected override void OnKeyDown(KeyEventArgs e) {
                if (e.Alt) { base.OnKeyDown(e); return; }
                if (e.KeyCode == Keys.F11) {
                    e.Handled = e.SuppressKeyPress = true;
                    WindowState = WindowState == FormWindowState.Maximized
                        ? FormWindowState.Normal : FormWindowState.Maximized;
                    Render();
                    return;
                }
                if(editing && e.KeyCode!=Keys.Enter && e.KeyCode!=Keys.Escape) {
                    base.OnKeyDown(e);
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
                    if (appIcon != null) appIcon.Dispose();
                    if (editorFont != null) editorFont.Dispose();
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
                        // Use a stable taskbar group instead of the PowerShell host's identity.
                        if (launcher || legacyRestart) SetCurrentProcessExplicitAppUserModelID("MeaningInfinite.ComsolTui");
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
