param(
    [switch]$CompileOnly
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$env:LITESHOT_HOME = $PSScriptRoot

if (-not $CompileOnly) {
    $createdNew = $false
    $script:LiteShotMutex = New-Object System.Threading.Mutex($true, "Global\LiteShotScreenshotToolSingleInstance", [ref]$createdNew)
    if (-not $createdNew) {
        return
    }
}

$source = @"
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class LiteShotProgram
{
    [STAThread]
    public static void Main()
    {
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new TrayContext());
    }
}

public static class ScreenshotClipboard
{
    public static void Copy(Bitmap image)
    {
        string directory = Path.Combine(Path.GetTempPath(), "LiteShotClipboard");
        Directory.CreateDirectory(directory);
        string name = "LiteShot_" + DateTime.Now.ToString("yyyyMMdd_HHmmss_fff") + "_" + Guid.NewGuid().ToString("N").Substring(0, 8) + ".png";
        string path = Path.Combine(directory, name);
        try
        {
            image.Save(path, ImageFormat.Png);
            DataObject data = new DataObject();
            data.SetImage(image);
            System.Collections.Specialized.StringCollection files = new System.Collections.Specialized.StringCollection();
            files.Add(path);
            data.SetFileDropList(files);
            Clipboard.SetDataObject(data, true, 5, 100);
        }
        catch
        {
            try { if (File.Exists(path)) File.Delete(path); } catch { }
            throw;
        }
    }
}

public static class OcrWorker
{
    private static readonly object gate = new object();
    private static Process worker;
    public static string LastMessage = "";

    private static void Start()
    {
        if (worker != null && !worker.HasExited) return;
        Stop();
        string baseDir = Environment.GetEnvironmentVariable("LITESHOT_HOME");
        string python = Path.Combine(baseDir, "Runtime", "python.exe");
        if (!File.Exists(python)) python = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".cache", "codex-runtimes", "codex-primary-runtime", "dependencies", "python", "python.exe");
        string helper = Path.Combine(baseDir, "LiteShotRapidOcr.py");
        if (!File.Exists(python) || !File.Exists(helper)) return;
        ProcessStartInfo start = new ProcessStartInfo();
        start.FileName = python;
        start.Arguments = "-I -u \"" + helper + "\" --worker";
        start.UseShellExecute = false;
        start.CreateNoWindow = true;
        start.RedirectStandardInput = true;
        start.RedirectStandardOutput = true;
        start.RedirectStandardError = true;
        worker = new Process();
        worker.StartInfo = start;
        worker.ErrorDataReceived += (sender, args) => { };
        worker.Start();
        worker.BeginErrorReadLine();
    }

    public static void Warm()
    {
        lock (gate) { try { Start(); } catch { Stop(); } }
    }

    public static bool Recognize(string imagePath, string outputPath)
    {
        lock (gate)
        {
            try
            {
                Start();
                if (worker == null) return false;
                string image = Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(imagePath));
                string output = Convert.ToBase64String(System.Text.Encoding.UTF8.GetBytes(outputPath));
                worker.StandardInput.WriteLine(image + "\t" + output);
                worker.StandardInput.Flush();
                var response = worker.StandardOutput.ReadLineAsync();
                if (!response.Wait(20000)) { Stop(); return false; }
                if (response.Result != "OK" || !File.Exists(outputPath)) return false;
                return !String.IsNullOrWhiteSpace(File.ReadAllText(outputPath));
            }
            catch { Stop(); return false; }
        }
    }

    public static void Shutdown()
    {
        lock (gate) Stop();
    }

    private static void Stop()
    {
        if (worker == null) return;
        try { if (!worker.HasExited) { worker.Kill(); worker.WaitForExit(3000); } } catch { }
        worker.Dispose();
        worker = null;
    }
}

public sealed class TrayContext : ApplicationContext
{
    private readonly NotifyIcon tray;
    private readonly HotkeyWindow hotkeyWindow;
    private readonly ToolStripMenuItem captureMenuItem;

    public TrayContext()
    {
        var menu = new ContextMenuStrip();
        captureMenuItem = new ToolStripMenuItem();
        captureMenuItem.Click += (s, e) => StartCapture();
        menu.Items.Add(captureMenuItem);
        menu.Items.Add("\u9000\u51fa", null, (s, e) => ExitThread());

        tray = new NotifyIcon();
        tray.Icon = CreateTrayIcon();
        tray.Text = "小孙截个图";
        tray.ContextMenuStrip = menu;
        tray.Visible = false;
        tray.DoubleClick += (s, e) => StartCapture();

        hotkeyWindow = new HotkeyWindow(this);
        UpdateHotkeyText(hotkeyWindow.HotkeyLabel);
        System.Threading.Tasks.Task.Run(() => OcrWorker.Warm());
    }

    private Icon CreateTrayIcon()
    {
        Bitmap bitmap = new Bitmap(32, 32, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(bitmap))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.Clear(Color.Transparent);
            using (SolidBrush back = new SolidBrush(Color.FromArgb(255, 0, 184, 122)))
            using (GraphicsPath path = new GraphicsPath())
            {
                path.AddArc(3, 3, 26, 26, 180, 90);
                path.AddArc(3 + 26 - 8, 3, 8, 8, 270, 90);
                path.AddArc(3 + 26 - 8, 3 + 26 - 8, 8, 8, 0, 90);
                path.AddArc(3, 3 + 26 - 8, 8, 8, 90, 90);
                path.CloseFigure();
                g.FillPath(back, path);
            }
            using (Pen white = new Pen(Color.White, 2.4f))
            {
                white.LineJoin = LineJoin.Round;
                g.DrawRectangle(white, 9, 9, 14, 14);
                g.DrawLine(white, 17, 9, 23, 9);
                g.DrawLine(white, 23, 9, 23, 15);
            }
        }
        IntPtr handle = bitmap.GetHicon();
        Icon icon = (Icon)Icon.FromHandle(handle).Clone();
        bitmap.Dispose();
        return icon;
    }

    public void StartCapture()
    {
        if (CaptureOverlay.ActiveOverlay != null) return;
        CaptureOverlay.Start();
    }

    public void UpdateHotkeyText(string hotkeyLabel)
    {
        if (String.IsNullOrWhiteSpace(hotkeyLabel)) hotkeyLabel = "Alt+A";
        captureMenuItem.Text = "\u5f00\u59cb\u622a\u56fe  " + hotkeyLabel;
        tray.Text = "小孙截个图 - " + hotkeyLabel;
        tray.Visible = false;
    }

    protected override void ExitThreadCore()
    {
        tray.Visible = false;
        tray.Dispose();
        hotkeyWindow.Dispose();
        OcrWorker.Shutdown();
        base.ExitThreadCore();
    }
}

public sealed class HotkeySelection
{
    public const int PrimaryId = 1;
    public const int FallbackId = 2;
    public const int ModAlt = 0x0001;
    public const int ModControl = 0x0002;

    public int ActiveId { get; private set; }

    public string Label
    {
        get
        {
            if (ActiveId == PrimaryId) return "Alt+A";
            if (ActiveId == FallbackId) return "Ctrl+Alt+A";
            return "\u5feb\u6377\u952e\u88ab\u5360\u7528";
        }
    }

    public void Refresh(Func<int, int, bool> tryRegister, Action<int> unregister)
    {
        // A running WeChat process does not prove that its hotkey is registered.
        // Never unregister our working primary hotkey merely to probe it again.
        if (ActiveId == PrimaryId) return;

        // Probe the preferred hotkey while keeping the fallback working.
        if (tryRegister(PrimaryId, ModAlt))
        {
            if (ActiveId == FallbackId) unregister(FallbackId);
            ActiveId = PrimaryId;
            return;
        }

        // If neither is registered, try the fallback. If both are occupied,
        // keep ActiveId zero and retry on the next timer tick.
        if (ActiveId == 0 && tryRegister(FallbackId, ModControl | ModAlt))
            ActiveId = FallbackId;
    }

    public void Release(Action<int> unregister)
    {
        if (ActiveId != 0) unregister(ActiveId);
        ActiveId = 0;
    }
}

public sealed class HotkeyWindow : NativeWindow, IDisposable
{
    private const int WM_HOTKEY = 0x0312;
    private const int VK_A = 0x41;
    private readonly TrayContext context;
    private readonly System.Windows.Forms.Timer timer;
    private readonly HotkeySelection selection = new HotkeySelection();

    public string HotkeyLabel { get { return selection.Label; } }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(IntPtr hWnd, int id, int fsModifiers, int vk);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    public HotkeyWindow(TrayContext context)
    {
        this.context = context;
        CreateHandle(new CreateParams());
        timer = new System.Windows.Forms.Timer();
        timer.Interval = 3000;
        timer.Tick += (s, e) => RefreshHotkey();
        RefreshHotkey();
        timer.Start();
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_HOTKEY && selection.ActiveId != 0 &&
            m.WParam.ToInt32() == selection.ActiveId)
            context.StartCapture();
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        timer.Stop();
        timer.Dispose();
        selection.Release(id => { UnregisterHotKey(Handle, id); });
        DestroyHandle();
    }

    private void RefreshHotkey()
    {
        string previousLabel = selection.Label;
        selection.Refresh(
            (id, modifiers) => RegisterHotKey(Handle, id, modifiers, VK_A),
            id => { UnregisterHotKey(Handle, id); });
        if (previousLabel != selection.Label)
            context.UpdateHotkeyText(selection.Label);
    }
}

public enum ToolMode { Select, Rectangle, Ellipse, Arrow, Pen, Text, Mosaic }

public static class CaptureWindowHighlight
{
    [StructLayout(LayoutKind.Sequential)] private struct NativePoint { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] private struct NativeRect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(NativePoint point);
    [DllImport("user32.dll")] private static extern IntPtr GetParent(IntPtr window);
    [DllImport("user32.dll")] private static extern bool GetClientRect(IntPtr window, out NativeRect rect);
    [DllImport("user32.dll")] private static extern bool ClientToScreen(IntPtr window, ref NativePoint point);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr window, System.Text.StringBuilder name, int size);

    public static Rectangle Find(Point point, Rectangle virtualScreen)
    {
        Rectangle monitor = Screen.FromPoint(point).Bounds;
        IntPtr window = WindowFromPoint(new NativePoint { X = point.X, Y = point.Y });
        for (int i = 0; i < 16 && window != IntPtr.Zero; i++, window = GetParent(window))
        {
            System.Text.StringBuilder name = new System.Text.StringBuilder(256);
            GetClassName(window, name, name.Capacity);
            if (name.ToString() == "Progman" || name.ToString() == "WorkerW") break;
            NativeRect rect;
            NativePoint origin = new NativePoint();
            if (!GetClientRect(window, out rect) || !ClientToScreen(window, ref origin)) continue;
            Rectangle area = Rectangle.Intersect(new Rectangle(origin.X, origin.Y, Math.Max(0, rect.Right - rect.Left), Math.Max(0, rect.Bottom - rect.Top)), monitor);
            area = Rectangle.Intersect(area, virtualScreen);
            if (area.Width >= 160 && area.Height >= 100 && area.Contains(point)) return area;
        }
        return Rectangle.Intersect(Screen.FromPoint(point).WorkingArea, virtualScreen);
    }
}

public sealed class CaptureOverlay : Form
{
    public static CaptureOverlay ActiveOverlay;

    private readonly Rectangle virtualBounds;
    private readonly IntPtr sourceWindow;
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    private readonly Bitmap screen;
    private readonly Bitmap marks;
    private readonly Font toolbarFont = new Font("Microsoft YaHei UI", 9f);
    private readonly Font textFont = new Font("Microsoft YaHei UI", 18f, FontStyle.Bold);
    private readonly SolidBrush toolbarBrush = new SolidBrush(Color.FromArgb(255, 250, 250, 250));
    private readonly SolidBrush buttonHoverBrush = new SolidBrush(Color.FromArgb(255, 239, 239, 239));
    private readonly SolidBrush buttonActiveBrush = new SolidBrush(Color.FromArgb(255, 227, 246, 236));
    private readonly SolidBrush tipBrush = new SolidBrush(Color.FromArgb(245, 31, 36, 45));
    private readonly SolidBrush whiteBrush = new SolidBrush(Color.White);
    private readonly SolidBrush iconBrush = new SolidBrush(Color.FromArgb(255, 78, 80, 82));
    private readonly Pen accentPen = new Pen(Color.FromArgb(255, 0, 184, 122), 2f);
    private readonly SolidBrush accentBrush = new SolidBrush(Color.FromArgb(255, 0, 184, 122));
    private readonly StringFormat centerText = new StringFormat { Alignment = StringAlignment.Center, LineAlignment = StringAlignment.Center };
    private readonly string[] toolTips = new string[] {
        "\u77e9\u5f62", "\u692d\u5706", "\u7bad\u5934", "\u753b\u7b14", "\u6587\u5b57",
        "\u9a6c\u8d5b\u514b", "\u63d0\u53d6\u6587\u5b57", "\u64a4\u9500", "\u590d\u5236", "\u4fdd\u5b58", "\u53d6\u6d88", "\u5b8c\u6210", "\u7f6e\u9876\u622a\u56fe", "滚动截图"
    };
    private readonly List<Bitmap> undo = new List<Bitmap>();
    private readonly List<List<EditableAnnotation>> annotationUndo = new List<List<EditableAnnotation>>();
    private readonly List<Bitmap> redo = new List<Bitmap>();
    private readonly List<List<EditableAnnotation>> annotationRedo = new List<List<EditableAnnotation>>();
    private List<EditableAnnotation> annotations = new List<EditableAnnotation>();
    private EditableAnnotation draftAnnotation;
    private int selectedAnnotation = -1;
    private bool movingAnnotation;
    private bool annotationMoveSaved;
    private Point annotationLastPoint;

    private Rectangle selection;
    private readonly Rectangle initialHighlight;
    private Rectangle toolbarBounds;
    private Rectangle styleBounds;
    private ToolMode mode = ToolMode.Select;
    private Color drawingColor = Color.FromArgb(255, 245, 75, 75);
    private float drawingWidth = 3f;
    private readonly Color[] palette = new Color[] {
        Color.FromArgb(255, 245, 75, 75),
        Color.FromArgb(255, 0, 184, 122),
        Color.FromArgb(255, 47, 128, 237),
        Color.FromArgb(255, 250, 173, 20),
        Color.FromArgb(255, 35, 39, 47),
        Color.White
    };
    private readonly float[] strokeOptions = new float[] { 2f, 3f, 5f, 8f };
    private readonly float[] textSizeOptions = new float[] { 12f, 16f, 20f };
    private int textSizeIndex = 1;
    private Point dragStart;
    private Point currentPoint;
    private bool selecting;
    private bool adjusting;
    private int selectionHandle = -1;
    private Rectangle originalSelection;
    private Point pointer;
    private bool drawing;
    private Point lastPenPoint;
    private int hoverButton = -1;
    private int hoverAnnotation = -1;
    private TextBox input;
    private Font inputFont;
    private int inputAnnotationIndex = -1;
    private Control inputGrip;
    private bool inputWidthFixed;
    private bool resizingInput;
    private int resizeScreenX;
    private int resizeStartWidth;

    private CaptureOverlay(Rectangle bounds, Bitmap shot)
    {
        ActiveOverlay = this;
        virtualBounds = bounds;
        sourceWindow = GetForegroundWindow();
        pointer = new Point(Cursor.Position.X - bounds.Left, Cursor.Position.Y - bounds.Top);
        Rectangle highlight = CaptureWindowHighlight.Find(Cursor.Position, bounds);
        highlight.Offset(-bounds.Left, -bounds.Top);
        initialHighlight = highlight;
        screen = shot;
        marks = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppArgb);

        Bounds = bounds;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        TopMost = true;
        ShowInTaskbar = false;
        DoubleBuffered = true;
        KeyPreview = true;
        Cursor = Cursors.Cross;

        MouseDown += OnMouseDown;
        MouseMove += OnMouseMove;
        MouseLeave += (s, e) => { if (!movingAnnotation && hoverAnnotation != -1) { hoverAnnotation = -1; Invalidate(); } };
        MouseUp += OnMouseUp;
        KeyDown += OnKeyDown;
        KeyUp += (s, e) => { if (drawing) Invalidate(); };
        FormClosed += (s, e) => { ActiveOverlay = null; screen.Dispose(); marks.Dispose(); foreach (Bitmap b in undo) b.Dispose(); foreach (Bitmap b in redo) b.Dispose(); if (inputFont != null) { inputFont.Dispose(); inputFont = null; } };
    }

    public static void Start()
    {
        Rectangle bounds = SystemInformation.VirtualScreen;
        Bitmap shot = new Bitmap(bounds.Width, bounds.Height, PixelFormat.Format32bppRgb);
        using (Graphics g = Graphics.FromImage(shot))
        {
            g.CopyFromScreen(bounds.Left, bounds.Top, 0, 0, bounds.Size, CopyPixelOperation.SourceCopy);
        }
        new CaptureOverlay(bounds, shot).Show();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.DrawImage(screen, 0, 0);
        bool showingHighlight = selection.IsEmpty && !selecting && !initialHighlight.IsEmpty;
        if (showingHighlight) selection = initialHighlight;
        using (SolidBrush dim = new SolidBrush(Color.FromArgb(115, 0, 0, 0)))
        {
            if (selection.IsEmpty)
            {
                g.FillRectangle(dim, ClientRectangle);
            }
            else
            {
                Region outer = new Region(ClientRectangle);
                outer.Exclude(selection);
                g.FillRegion(dim, outer);
                outer.Dispose();
                using (Pen selectionPen = new Pen(Color.FromArgb(0, 190, 115), 2f)) g.DrawRectangle(selectionPen, selection);
                DrawSelectionHandles(g);
                DrawSizeTip(g);
            }
        }
        if (showingHighlight) selection = Rectangle.Empty;
        DrawAnnotations(g);
        g.DrawImage(marks, 0, 0);
        DrawAnnotationHover(g);
        DrawPreview(g);
        if (selection.IsEmpty) DrawLoupe(g);
        if (!selection.IsEmpty)
        {
            DrawToolbar(g);
            DrawStylePanel(g);
            DrawToolTip(g);
        }
    }

    private void DrawAnnotations(Graphics g)
    {
        var state = g.Save();
        g.SmoothingMode = SmoothingMode.AntiAlias;
        for (int i = 0; i < annotations.Count; i++)
            if (input == null || i != inputAnnotationIndex) annotations[i].Draw(g, textFont);
        if (draftAnnotation != null) draftAnnotation.Draw(g, textFont);
        g.Restore(state);
    }

    private int AnnotationAt(Point p)
    {
        using (Graphics g = Graphics.FromImage(marks))
            for (int i = annotations.Count - 1; i >= 0; i--) if (annotations[i].Hit(g, textFont, p)) return i;
        return -1;
    }

    private void DrawAnnotationHover(Graphics g)
    {
        if (input != null || drawing || selecting || adjusting || hoverAnnotation < 0 || hoverAnnotation >= annotations.Count) return;
        EditableAnnotation annotation = annotations[hoverAnnotation];
        if (!movingAnnotation && !annotation.Hit(g, textFont, pointer)) return;
        int padding = annotation.Kind == ToolMode.Text ? 3 : Math.Max(3, (int)Math.Ceiling(annotation.Width / 2f) + 2);
        if (annotation.Kind == ToolMode.Arrow) padding = Math.Max(padding, (int)Math.Ceiling(annotation.Width * 4));
        Rectangle border = Rectangle.Inflate(annotation.Bounds(g, textFont), padding, padding);
        var state = g.Save();
        g.SetClip(selection, CombineMode.Intersect);
        g.SmoothingMode = SmoothingMode.None;
        using (Pen pen = new Pen(Color.FromArgb(170, 130, 130, 130), 1f)) g.DrawRectangle(pen, border);
        g.Restore(state);
    }

    private void DrawLoupe(Graphics g)
    {
        int x = Math.Max(0, Math.Min(screen.Width - 1, pointer.X));
        int y = Math.Max(0, Math.Min(screen.Height - 1, pointer.Y));
        Rectangle box = new Rectangle(x + 20, y + 20, 190, 112);
        if (box.Right > ClientSize.Width) box.X = x - box.Width - 20;
        if (box.Bottom > ClientSize.Height) box.Y = y - box.Height - 20;
        box.X = Math.Max(0, box.X); box.Y = Math.Max(0, box.Y);
        g.FillRectangle(tipBrush, box);
        Rectangle source = Rectangle.Intersect(new Rectangle(x - 8, y - 8, 17, 17), new Rectangle(0, 0, screen.Width, screen.Height));
        Rectangle target = new Rectangle(box.X + 5 + (source.X - (x - 8)) * 5, box.Y + 5 + (source.Y - (y - 8)) * 5, source.Width * 5, source.Height * 5);
        var state = g.Save();
        g.InterpolationMode = InterpolationMode.NearestNeighbor;
        g.PixelOffsetMode = PixelOffsetMode.Half;
        g.DrawImage(screen, target, source, GraphicsUnit.Pixel);
        g.Restore(state);
        using (Pen pen = new Pen(Color.LimeGreen)) g.DrawRectangle(pen, box.X + 45, box.Y + 45, 5, 5);
        Color color = screen.GetPixel(x, y);
        g.DrawString(String.Format("#{0:X2}{1:X2}{2:X2}\n{3}, {4}, {5}", color.R, color.G, color.B, color.R, color.G, color.B), toolbarFont, whiteBrush, box.X + 95, box.Y + 8);
        g.DrawString("Ctrl+C 复制色值", toolbarFont, whiteBrush, box.X + 5, box.Y + 90);
    }

    private int SelectionHandleAt(Point p)
    {
        Point[] handles = new Point[] { new Point(selection.Left, selection.Top), new Point(selection.Left + selection.Width / 2, selection.Top), new Point(selection.Right, selection.Top), new Point(selection.Right, selection.Top + selection.Height / 2), new Point(selection.Right, selection.Bottom), new Point(selection.Left + selection.Width / 2, selection.Bottom), new Point(selection.Left, selection.Bottom), new Point(selection.Left, selection.Top + selection.Height / 2) };
        for (int i = 0; i < handles.Length; i++) if (Math.Abs(p.X - handles[i].X) <= 7 && Math.Abs(p.Y - handles[i].Y) <= 7) return i;
        if (p.X >= selection.Left && p.X <= selection.Right)
        {
            if (Math.Abs(p.Y - selection.Top) <= 6) return 1;
            if (Math.Abs(p.Y - selection.Bottom) <= 6) return 5;
        }
        if (p.Y >= selection.Top && p.Y <= selection.Bottom)
        {
            if (Math.Abs(p.X - selection.Left) <= 6) return 7;
            if (Math.Abs(p.X - selection.Right) <= 6) return 3;
        }
        return -1;
    }

    private Cursor SelectionCursor(int handle)
    {
        if (handle == 1 || handle == 5) return Cursors.SizeNS;
        if (handle == 3 || handle == 7) return Cursors.SizeWE;
        if (handle == 0 || handle == 4) return Cursors.SizeNWSE;
        if (handle == 2 || handle == 6) return Cursors.SizeNESW;
        return Cursors.SizeAll;
    }

    private Rectangle AdjustSelection(Point point)
    {
        int left = originalSelection.Left, right = originalSelection.Right, top = originalSelection.Top, bottom = originalSelection.Bottom;
        if (selectionHandle == -1)
        {
            left = Math.Max(0, Math.Min(ClientSize.Width - originalSelection.Width, left + point.X - dragStart.X));
            top = Math.Max(0, Math.Min(ClientSize.Height - originalSelection.Height, top + point.Y - dragStart.Y));
            return new Rectangle(left, top, originalSelection.Width, originalSelection.Height);
        }
        if (selectionHandle == 0 || selectionHandle == 6 || selectionHandle == 7) left = Math.Max(0, Math.Min(point.X, right - 3));
        if (selectionHandle == 2 || selectionHandle == 3 || selectionHandle == 4) right = Math.Min(ClientSize.Width, Math.Max(point.X, left + 3));
        if (selectionHandle <= 2) top = Math.Max(0, Math.Min(point.Y, bottom - 3));
        if (selectionHandle >= 4 && selectionHandle <= 6) bottom = Math.Min(ClientSize.Height, Math.Max(point.Y, top + 3));
        return Rectangle.FromLTRB(left, top, right, bottom);
    }

    private void DrawSizeTip(Graphics g)
    {
        string text = selection.Width + " x " + selection.Height;
        SizeF size = g.MeasureString(text, toolbarFont);
        Rectangle box = new Rectangle(selection.Left, Math.Max(4, selection.Top - 28), (int)size.Width + 16, 24);
        g.FillRectangle(tipBrush, box);
        g.DrawString(text, toolbarFont, whiteBrush, box, centerText);
    }

    private void DrawSelectionHandles(Graphics g)
    {
        int size = 8;
        int half = size / 2;
        Point[] points = new Point[] {
            new Point(selection.Left, selection.Top),
            new Point(selection.Left + selection.Width / 2, selection.Top),
            new Point(selection.Right, selection.Top),
            new Point(selection.Right, selection.Top + selection.Height / 2),
            new Point(selection.Right, selection.Bottom),
            new Point(selection.Left + selection.Width / 2, selection.Bottom),
            new Point(selection.Left, selection.Bottom),
            new Point(selection.Left, selection.Top + selection.Height / 2)
        };

        foreach (Point p in points)
        {
            g.FillRectangle(accentBrush, p.X - half, p.Y - half, size, size);
        }
    }

    private void DrawToolbar(Graphics g)
    {
        int width = 620;
        int height = 48;
        int x = Math.Max(8, Math.Min(ClientSize.Width - width - 8, selection.Left));
        int y = selection.Bottom + 8;
        if (y + height > ClientSize.Height - 8) y = selection.Top - height - 8;
        toolbarBounds = new Rectangle(x, Math.Max(8, y), width, height);

        Rectangle shadow = new Rectangle(toolbarBounds.Left, toolbarBounds.Top + 4, toolbarBounds.Width, toolbarBounds.Height);
        using (GraphicsPath shadowPath = Rounded(shadow, 8))
        using (SolidBrush shadowBrush = new SolidBrush(Color.FromArgb(55, 0, 0, 0)))
        {
            g.FillPath(shadowBrush, shadowPath);
        }

        using (GraphicsPath path = Rounded(toolbarBounds, 8))
        {
            g.FillPath(toolbarBrush, path);
            using (Pen border = new Pen(Color.FromArgb(255, 224, 229, 236), 1f)) g.DrawPath(border, path);
        }

        using (Pen divider = new Pen(Color.FromArgb(225, 225, 225), 1f))
        {
            Rectangle ocr = ButtonRect(6);
            Rectangle scroll = ButtonRect(13);
            g.DrawLine(divider, ocr.Right + 7, toolbarBounds.Top + 12, ocr.Right + 7, toolbarBounds.Bottom - 12);
            g.DrawLine(divider, scroll.Right + 7, toolbarBounds.Top + 12, scroll.Right + 7, toolbarBounds.Bottom - 12);
        }

        for (int i = 0; i < toolTips.Length; i++)
        {
            if (i == 8) continue;
            Rectangle b = ButtonRect(i);
            bool active = i <= 5 && ButtonTool(i) == mode;
            if (i == hoverButton || active)
            {
                using (GraphicsPath path = Rounded(b, 6)) g.FillPath(active ? buttonActiveBrush : buttonHoverBrush, path);
            }
            DrawIcon(g, i, b);
        }
    }

    private bool ShouldShowStylePanel()
    {
        return mode == ToolMode.Rectangle || mode == ToolMode.Ellipse || mode == ToolMode.Arrow ||
               mode == ToolMode.Pen || mode == ToolMode.Text || mode == ToolMode.Mosaic;
    }

    private void DrawStylePanel(Graphics g)
    {
        if (!ShouldShowStylePanel())
        {
            styleBounds = Rectangle.Empty;
            return;
        }

        int width = mode == ToolMode.Mosaic ? 112 : 322;
        int height = 44;
        int activeButton = 0;
        for (int i = 0; i <= 5; i++)
        {
            if (ButtonTool(i) == mode) { activeButton = i; break; }
        }
        Rectangle button = ButtonRect(activeButton);
        Point screenPoint = new Point(virtualBounds.Left + button.Left + button.Width / 2, virtualBounds.Top + button.Top);
        Rectangle display = Screen.FromPoint(screenPoint).Bounds;
        int left = Math.Max(0, display.Left - virtualBounds.Left);
        int right = Math.Min(ClientSize.Width, display.Right - virtualBounds.Left);
        int top = Math.Max(0, display.Top - virtualBounds.Top);
        int bottom = Math.Min(ClientSize.Height, display.Bottom - virtualBounds.Top);
        int x = button.Left + button.Width / 2 - width / 2;
        x = Math.Max(left + 8, Math.Min(right - width - 8, x));
        int y = toolbarBounds.Bottom + 8;
        if (y + height > bottom - 8) y = toolbarBounds.Top - height - 8;
        y = Math.Max(top + 8, Math.Min(bottom - height - 8, y));
        styleBounds = new Rectangle(x, y, width, height);

        using (GraphicsPath shadowPath = Rounded(new Rectangle(styleBounds.Left, styleBounds.Top + 3, styleBounds.Width, styleBounds.Height), 7))
        using (SolidBrush shadowBrush = new SolidBrush(Color.FromArgb(45, 0, 0, 0)))
        {
            g.FillPath(shadowBrush, shadowPath);
        }
        using (GraphicsPath path = Rounded(styleBounds, 7))
        {
            g.FillPath(toolbarBrush, path);
            using (Pen border = new Pen(Color.FromArgb(255, 224, 229, 236), 1f)) g.DrawPath(border, path);
        }

        if (mode == ToolMode.Text)
        {
            string[] labels = new string[] { "小", "中", "大" };
            for (int i = 0; i < labels.Length; i++)
            {
                Rectangle r = TextSizeRect(i);
                TextRenderer.DrawText(g, labels[i], toolbarFont, r,
                    i == textSizeIndex ? Color.FromArgb(0, 184, 122) : Color.FromArgb(130, 130, 130),
                    TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPadding);
            }
        }
        else for (int i = 0; i < strokeOptions.Length; i++)
        {
            Rectangle r = StrokeRect(i);
            using (SolidBrush b = new SolidBrush(Color.FromArgb(255, 34, 39, 47)))
            {
                int dot = (int)Math.Round(strokeOptions[i] + 2);
                g.FillEllipse(b, r.Left + (r.Width - dot) / 2, r.Top + (r.Height - dot) / 2, dot, dot);
            }
            if (Math.Abs(strokeOptions[i] - drawingWidth) < 0.1f)
            {
                Color selectedColor = mode == ToolMode.Mosaic ? Color.FromArgb(0, 184, 122) : drawingColor;
                using (Pen p = new Pen(selectedColor, 2f)) g.DrawEllipse(p, r.Left + 3, r.Top + 3, r.Width - 6, r.Height - 6);
            }
        }

        if (mode == ToolMode.Mosaic) return;

        using (Pen divider = new Pen(Color.FromArgb(255, 224, 229, 236), 1f))
        {
            g.DrawLine(divider, styleBounds.Left + 104, styleBounds.Top + 8, styleBounds.Left + 104, styleBounds.Bottom - 8);
        }

        for (int i = 0; i < palette.Length; i++)
        {
            Rectangle r = ColorRect(i);
            using (SolidBrush b = new SolidBrush(palette[i])) g.FillRectangle(b, r);
            using (Pen border = new Pen(Color.FromArgb(255, 198, 204, 212), 1f)) g.DrawRectangle(border, r);
            if (palette[i].ToArgb() == drawingColor.ToArgb())
            {
                using (Pen p = new Pen(Color.FromArgb(255, 0, 184, 122), 3f)) g.DrawRectangle(p, Rectangle.Inflate(r, 4, 4));
            }
        }
    }

    private Rectangle StrokeRect(int index)
    {
        return new Rectangle(styleBounds.Left + 12 + index * 22, styleBounds.Top + 10, 20, 20);
    }

    private Rectangle TextSizeRect(int index)
    {
        return new Rectangle(styleBounds.Left + 10 + index * 30, styleBounds.Top + 10, 26, 24);
    }

    private Rectangle ColorRect(int index)
    {
        return new Rectangle(styleBounds.Left + 122 + index * 30, styleBounds.Top + 12, 18, 18);
    }

    private Rectangle ButtonRect(int index)
    {
        int[] order = new int[] { 6, 0, 1, 2, 3, 4, 5, 7, 13, 9, 12, 10, 11 };
        int x = toolbarBounds.Left + 8;
        foreach (int item in order)
        {
            int width = item == 6 ? 105 : 36;
            if (item == index) return new Rectangle(x, toolbarBounds.Top + 7, width, 34);
            x += width + 2;
            if (item == 6 || item == 13) x += 12;
        }
        return Rectangle.Empty;
    }

    private ToolMode ButtonTool(int index)
    {
        if (index == 0) return ToolMode.Rectangle;
        if (index == 1) return ToolMode.Ellipse;
        if (index == 2) return ToolMode.Arrow;
        if (index == 3) return ToolMode.Pen;
        if (index == 4) return ToolMode.Text;
        if (index == 5) return ToolMode.Mosaic;
        return ToolMode.Select;
    }

    private void DrawIcon(Graphics g, int index, Rectangle b)
    {
        Color iconColor = index == 7 && undo.Count == 0 ? Color.FromArgb(180, 182, 183) : Color.FromArgb(78, 80, 82);
        using (Pen iconPen = new Pen(iconColor, 1.6f))
        using (Pen redPen = new Pen(Color.FromArgb(250, 80, 81), 1.8f))
        using (Pen greenPen = new Pen(Color.FromArgb(0, 190, 106), 2f))
        {
            iconPen.StartCap = LineCap.Round;
            iconPen.EndCap = LineCap.Round;
            iconPen.LineJoin = LineJoin.Round;
            Point c = new Point(b.Left + b.Width / 2, b.Top + b.Height / 2);
            Rectangle r = new Rectangle(c.X - 8, c.Y - 8, 16, 16);

            if (index == 0) g.DrawRectangle(iconPen, r);
            else if (index == 1) g.DrawEllipse(iconPen, r);
            else if (index == 2)
            {
                g.DrawLine(iconPen, c.X - 8, c.Y + 7, c.X + 8, c.Y - 9);
                g.DrawLine(iconPen, c.X + 8, c.Y - 9, c.X + 8, c.Y - 1);
                g.DrawLine(iconPen, c.X + 8, c.Y - 9, c.X, c.Y - 9);
            }
            else if (index == 3)
            {
                Point[] pencil = { new Point(c.X - 8, c.Y + 7), new Point(c.X - 6, c.Y + 2), new Point(c.X + 4, c.Y - 8), new Point(c.X + 8, c.Y - 4), new Point(c.X - 2, c.Y + 6) };
                g.DrawPolygon(iconPen, pencil);
                g.DrawLine(iconPen, c.X + 2, c.Y - 6, c.X + 6, c.Y - 2);
                g.DrawLine(iconPen, c.X - 8, c.Y + 7, c.X - 3, c.Y + 6);
            }
            else if (index == 4)
            {
                g.DrawRectangle(iconPen, c.X - 8, c.Y - 8, 16, 16);
                g.DrawLine(iconPen, c.X - 4, c.Y - 4, c.X + 4, c.Y - 4);
                g.DrawLine(iconPen, c.X, c.Y - 4, c.X, c.Y + 7);
            }
            else if (index == 5)
            {
                g.DrawRectangle(iconPen, r);
                for (int y = 0; y < 4; y++)
                    for (int x = 0; x < 4; x++)
                        if ((x + y) % 2 == 0) g.FillRectangle(iconBrush, r.Left + 2 + x * 3, r.Top + 2 + y * 3, 3, 3);
            }
            else if (index == 6)
            {
                using (Font label = new Font("Microsoft YaHei UI", 9f))
                using (Font subtitle = new Font("Microsoft YaHei UI", 7f))
                using (SolidBrush muted = new SolidBrush(Color.FromArgb(156, 159, 160)))
                {
                    g.FillEllipse(iconBrush, b.Left + 5, b.Top + 14, 5, 5);
                    g.FillEllipse(iconBrush, b.Left + 14, b.Top + 14, 5, 5);
                    g.DrawString("\u6587\u5b57\u8bc6\u522b", label, iconBrush, b.Left + 27, b.Top + 1);
                    g.DrawString("\u63d0\u53d6\u622a\u56fe\u6587\u5b57", subtitle, muted, b.Left + 27, b.Top + 19);
                }
            }
            else if (index == 7)
            {
                g.DrawLine(iconPen, c.X - 8, c.Y - 3, c.X + 2, c.Y - 3);
                g.DrawArc(iconPen, c.X - 3, c.Y - 3, 13, 11, 270, 180);
                g.DrawLine(iconPen, c.X + 3, c.Y + 8, c.X - 6, c.Y + 8);
                g.DrawLine(iconPen, c.X - 8, c.Y - 3, c.X - 4, c.Y - 7);
                g.DrawLine(iconPen, c.X - 8, c.Y - 3, c.X - 4, c.Y + 1);
            }
            else if (index == 13)
            {
                using (Pen dotted = new Pen(iconPen.Color, 1.5f))
                {
                    dotted.DashStyle = DashStyle.Dash;
                    g.DrawRectangle(dotted, r);
                }
                g.DrawLine(iconPen, c.X, c.Y - 5, c.X, c.Y + 5);
                g.DrawLine(iconPen, c.X - 3, c.Y - 2, c.X, c.Y - 5);
                g.DrawLine(iconPen, c.X + 3, c.Y - 2, c.X, c.Y - 5);
                g.DrawLine(iconPen, c.X - 3, c.Y + 2, c.X, c.Y + 5);
                g.DrawLine(iconPen, c.X + 3, c.Y + 2, c.X, c.Y + 5);
            }
            else if (index == 9)
            {
                g.DrawLine(iconPen, c.X - 8, c.Y, c.X - 8, c.Y + 8);
                g.DrawLine(iconPen, c.X - 8, c.Y + 8, c.X + 8, c.Y + 8);
                g.DrawLine(iconPen, c.X + 8, c.Y + 8, c.X + 8, c.Y);
                g.DrawLine(iconPen, c.X, c.Y - 10, c.X, c.Y + 3);
                g.DrawLine(iconPen, c.X - 4, c.Y - 1, c.X, c.Y + 3);
                g.DrawLine(iconPen, c.X + 4, c.Y - 1, c.X, c.Y + 3);
            }
            else if (index == 12)
            {
                g.DrawLine(iconPen, c.X - 4, c.Y - 8, c.X + 4, c.Y - 8);
                g.DrawLine(iconPen, c.X - 3, c.Y - 8, c.X - 3, c.Y - 2);
                g.DrawLine(iconPen, c.X + 3, c.Y - 8, c.X + 3, c.Y - 2);
                g.DrawLine(iconPen, c.X - 3, c.Y - 2, c.X - 6, c.Y + 3);
                g.DrawLine(iconPen, c.X + 3, c.Y - 2, c.X + 6, c.Y + 3);
                g.DrawLine(iconPen, c.X - 6, c.Y + 3, c.X + 6, c.Y + 3);
                g.DrawLine(iconPen, c.X, c.Y + 3, c.X, c.Y + 9);
            }
            else if (index == 10)
            {
                g.DrawLine(redPen, c.X - 7, c.Y - 7, c.X + 7, c.Y + 7);
                g.DrawLine(redPen, c.X + 7, c.Y - 7, c.X - 7, c.Y + 7);
            }
            else if (index == 11)
            {
                g.DrawLine(greenPen, c.X - 8, c.Y, c.X - 2, c.Y + 7);
                g.DrawLine(greenPen, c.X - 2, c.Y + 7, c.X + 9, c.Y - 8);
            }
        }

    }

    private void DrawToolTip(Graphics g)
    {
        if (hoverButton < 0 || hoverButton >= toolTips.Length) return;
        string label = toolTips[hoverButton];
        Size size = TextRenderer.MeasureText(g, label, toolbarFont, Size.Empty, TextFormatFlags.NoPadding);
        int width = size.Width + 8;
        int height = size.Height + 5;
        Point absolute = new Point(virtualBounds.Left + pointer.X, virtualBounds.Top + pointer.Y);
        Rectangle display = Screen.FromPoint(absolute).Bounds;
        int left = Math.Max(0, display.Left - virtualBounds.Left);
        int right = Math.Min(ClientSize.Width, display.Right - virtualBounds.Left);
        int top = Math.Max(0, display.Top - virtualBounds.Top);
        int bottom = Math.Min(ClientSize.Height, display.Bottom - virtualBounds.Top);
        int x = Math.Max(left, Math.Min(right - width, pointer.X + 12));
        int y = toolbarBounds.Bottom + 2;
        if (y + height > bottom) y = toolbarBounds.Top - height - 2;
        y = Math.Max(top, Math.Min(bottom - height, y));
        Rectangle tip = new Rectangle(x, y, width, height);
        using (Brush background = new SolidBrush(Color.FromArgb(248, 248, 248))) g.FillRectangle(background, tip);
        using (Pen border = new Pen(Color.FromArgb(190, 190, 190))) g.DrawRectangle(border, tip.X, tip.Y, tip.Width - 1, tip.Height - 1);
        TextRenderer.DrawText(g, label, toolbarFont, new Point(tip.X + 4, tip.Y + 2), Color.FromArgb(45, 45, 45), TextFormatFlags.NoPadding);
    }

    private GraphicsPath Rounded(Rectangle r, int radius)
    {
        int d = radius * 2;
        GraphicsPath p = new GraphicsPath();
        p.AddArc(r.Left, r.Top, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Top, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.Left, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    private void OnMouseDown(object sender, MouseEventArgs e)
    {
        if (e.Button == MouseButtons.Right && !selection.IsEmpty) { mode = ToolMode.Select; styleBounds = Rectangle.Empty; Invalidate(); return; }
        if (e.Button != MouseButtons.Left) return;
        Focus();

        if (HandleStylePanel(e.Location)) return;

        int hit = HitButton(e.Location);
        if (hit >= 0)
        {
            HandleButton(hit);
            return;
        }

        if (!selection.IsEmpty)
        {
            int handle = SelectionHandleAt(e.Location);
            if (handle >= 0)
            {
                selectionHandle = handle;
                originalSelection = selection;
                dragStart = e.Location;
                adjusting = true;
                selectedAnnotation = -1;
                return;
            }
            int annotationIndex = selection.Contains(e.Location) ? AnnotationAt(e.Location) : -1;
            if (annotationIndex >= 0)
            {
                selectedAnnotation = annotationIndex;
                if (e.Clicks >= 2 && annotations[annotationIndex].Kind == ToolMode.Text)
                {
                    BeginEditText(annotationIndex);
                    return;
                }
                movingAnnotation = true;
                annotationMoveSaved = false;
                annotationLastPoint = e.Location;
                Capture = true;
                Invalidate();
                return;
            }
            selectedAnnotation = -1;
            if (mode == ToolMode.Select && selection.Contains(e.Location))
            {
                selectionHandle = -1;
                originalSelection = selection;
                dragStart = e.Location;
                adjusting = true;
                return;
            }
        }
        if (selection.IsEmpty || mode == ToolMode.Select)
        {
            selecting = true;
            dragStart = e.Location;
            selection = Rectangle.Empty;
        }
        else if (selection.Contains(e.Location))
        {
            if (mode == ToolMode.Text)
            {
                BeginText(e.Location);
                return;
            }

            SaveUndo();
            drawing = true;
            dragStart = e.Location;
            currentPoint = e.Location;
            lastPenPoint = e.Location;
            if (mode == ToolMode.Mosaic) ApplyMosaic(e.Location);
            else
            {
                draftAnnotation = new EditableAnnotation { Kind = mode, A = e.Location, B = e.Location, Color = drawingColor, Width = drawingWidth };
                if (mode == ToolMode.Pen) draftAnnotation.Points.Add(e.Location);
            }
        }
    }

    private void OnMouseMove(object sender, MouseEventArgs e)
    {
        pointer = e.Location;
        if (movingAnnotation)
        {
            int dx = e.X - annotationLastPoint.X, dy = e.Y - annotationLastPoint.Y;
            if (dx != 0 || dy != 0)
            {
                if (!annotationMoveSaved) { SaveUndo(); annotationMoveSaved = true; }
                annotations[selectedAnnotation].Move(dx, dy);
                annotationLastPoint = e.Location;
                Invalidate();
            }
            return;
        }
        if (adjusting) { selection = AdjustSelection(e.Location); Invalidate(); return; }
        if (selection.IsEmpty) Invalidate();
        int nextHoverAnnotation = -1;
        if (!drawing && !selecting && input == null && !selection.IsEmpty && selection.Contains(e.Location) &&
            !toolbarBounds.Contains(e.Location) && !styleBounds.Contains(e.Location))
        {
            nextHoverAnnotation = AnnotationAt(e.Location);
        }
        if (hoverAnnotation != nextHoverAnnotation) { hoverAnnotation = nextHoverAnnotation; Invalidate(); }
        int oldHover = hoverButton;
        hoverButton = HitButton(e.Location);
        if (oldHover != hoverButton) Invalidate();

        if (selecting)
        {
            selection = Normalize(dragStart, e.Location);
            Invalidate();
            return;
        }

        if (!drawing)
        {
            int handle = selection.IsEmpty ? -1 : SelectionHandleAt(e.Location);
            if (!toolbarBounds.Contains(e.Location) && !styleBounds.Contains(e.Location) && handle >= 0) Cursor = SelectionCursor(handle);
            else if (!selection.IsEmpty && selection.Contains(e.Location) && (mode == ToolMode.Select || AnnotationAt(e.Location) >= 0)) Cursor = Cursors.SizeAll;
            else Cursor = mode == ToolMode.Text ? Cursors.IBeam : Cursors.Cross;
            return;
        }
        currentPoint = e.Location;

        if (mode == ToolMode.Pen)
        {
            if (draftAnnotation != null) draftAnnotation.Points.Add(e.Location);
            lastPenPoint = e.Location;
        }
        else if (mode == ToolMode.Mosaic)
        {
            int dx = e.X - lastPenPoint.X;
            int dy = e.Y - lastPenPoint.Y;
            int distance = Math.Max(Math.Abs(dx), Math.Abs(dy));
            int step = Math.Max(1, (int)(drawingWidth * 2));
            int count = Math.Max(1, (distance + step - 1) / step);
            for (int i = 1; i <= count; i++)
                ApplyMosaic(new Point(lastPenPoint.X + dx * i / count, lastPenPoint.Y + dy * i / count));
            lastPenPoint = e.Location;
        }
        Invalidate();
    }

    private void OnMouseUp(object sender, MouseEventArgs e)
    {
        if (movingAnnotation) { movingAnnotation = false; Capture = false; Invalidate(); return; }
        if (adjusting) { selection = AdjustSelection(e.Location); adjusting = false; Invalidate(); return; }
        if (selecting)
        {
            selecting = false;
            selection = Normalize(dragStart, e.Location);
            if (selection.Width < 3 || selection.Height < 3)
                selection = initialHighlight.Contains(e.Location) ? initialHighlight : Rectangle.Empty;
            Invalidate();
            return;
        }

        if (!drawing) return;
        drawing = false;
        currentPoint = e.Location;
        if (draftAnnotation != null)
        {
            Rectangle r = ShapeRect(dragStart, currentPoint);
            draftAnnotation.B = (mode == ToolMode.Rectangle || mode == ToolMode.Ellipse) ? new Point(dragStart.X + (currentPoint.X < dragStart.X ? -r.Width : r.Width), dragStart.Y + (currentPoint.Y < dragStart.Y ? -r.Height : r.Height)) : currentPoint;
            annotations.Add(draftAnnotation);
            selectedAnnotation = annotations.Count - 1;
            draftAnnotation = null;
        }
        Invalidate();
    }

    private void OnKeyDown(object sender, KeyEventArgs e)
    {
        if (input != null) return;
        if (e.KeyCode == Keys.Escape) Close();
        if (selection.IsEmpty && e.Control && !e.Alt && !e.Shift && e.KeyCode == Keys.C)
        {
            int x = Math.Max(0, Math.Min(screen.Width - 1, pointer.X));
            int y = Math.Max(0, Math.Min(screen.Height - 1, pointer.Y));
            Color color = screen.GetPixel(x, y);
            Clipboard.SetText(String.Format("#{0:X2}{1:X2}{2:X2}", color.R, color.G, color.B));
            Close();
            return;
        }
        if (e.Control && e.KeyCode == Keys.Z) Undo();
        if (e.Control && e.KeyCode == Keys.Y) Redo();
        if (e.KeyCode == Keys.Delete && selectedAnnotation >= 0 && selectedAnnotation < annotations.Count)
        {
            SaveUndo(); annotations.RemoveAt(selectedAnnotation); selectedAnnotation = -1; Invalidate(); e.Handled = true;
        }
        if (e.KeyCode == Keys.Enter && !selection.IsEmpty) CopySelection(true);
        if (e.Control && e.KeyCode == Keys.S) SaveSelection();
        if (e.KeyCode == Keys.ShiftKey && drawing) Invalidate();
    }

    private int HitButton(Point p)
    {
        if (toolbarBounds.IsEmpty || !toolbarBounds.Contains(p)) return -1;
        for (int i = 0; i < toolTips.Length; i++)
        {
            if (i == 8) continue;
            if (ButtonRect(i).Contains(p)) return i;
        }
        return -1;
    }

    private bool HandleStylePanel(Point p)
    {
        if (styleBounds.IsEmpty || !styleBounds.Contains(p)) return false;

        if (mode == ToolMode.Text)
        {
            for (int i = 0; i < textSizeOptions.Length; i++)
                if (TextSizeRect(i).Contains(p)) { textSizeIndex = i; Invalidate(); return true; }
        }
        else for (int i = 0; i < strokeOptions.Length; i++)
        {
            if (StrokeRect(i).Contains(p))
            {
                drawingWidth = strokeOptions[i];
                Invalidate();
                return true;
            }
        }

        if (mode == ToolMode.Mosaic) return true;

        for (int i = 0; i < palette.Length; i++)
        {
            if (ColorRect(i).Contains(p))
            {
                drawingColor = palette[i];
                Invalidate();
                return true;
            }
        }

        return true;
    }

    private void HandleButton(int index)
    {
        if (index <= 5)
        {
            mode = ButtonTool(index);
            Cursor = mode == ToolMode.Text ? Cursors.IBeam : Cursors.Cross;
        }
        else if (index == 6) RunOcr();
        else if (index == 7) Undo();

        else if (index == 9) SaveSelection();
        else if (index == 10) Close();
        else if (index == 11) CopySelection(true);
        else if (index == 12) PinSelection();
        else if (index == 13) StartScrollCapture();
        Invalidate();
    }

    private Rectangle Normalize(Point a, Point b)
    {
        return new Rectangle(Math.Min(a.X, b.X), Math.Min(a.Y, b.Y), Math.Abs(a.X - b.X), Math.Abs(a.Y - b.Y));
    }

    private Rectangle ShapeRect(Point a, Point b)
    {
        Rectangle r = Normalize(a, b);
        if ((mode == ToolMode.Rectangle || mode == ToolMode.Ellipse) && (ModifierKeys & Keys.Shift) == Keys.Shift)
        {
            int size = Math.Min(r.Width, r.Height);
            int x = b.X < a.X ? a.X - size : a.X;
            int y = b.Y < a.Y ? a.Y - size : a.Y;
            r = new Rectangle(x, y, size, size);
        }
        return r;
    }

    private void SaveUndo()
    {
        foreach (Bitmap b in redo) b.Dispose();
        redo.Clear(); annotationRedo.Clear();
        SaveUndoSnapshot();
    }

    private void SaveUndoSnapshot()
    {
        undo.Add((Bitmap)marks.Clone());
        List<EditableAnnotation> snapshot = new List<EditableAnnotation>();
        foreach (EditableAnnotation annotation in annotations) snapshot.Add(annotation.Clone());
        annotationUndo.Add(snapshot);
        if (undo.Count > 20)
        {
            undo[0].Dispose();
            undo.RemoveAt(0);
            annotationUndo.RemoveAt(0);
        }
    }

    private void Undo()
    {
        if (undo.Count == 0) return;
        redo.Add((Bitmap)marks.Clone());
        List<EditableAnnotation> snapshotAnnotations = new List<EditableAnnotation>();
        foreach (EditableAnnotation annotation in annotations) snapshotAnnotations.Add(annotation.Clone());
        annotationRedo.Add(snapshotAnnotations);
        using (Graphics g = Graphics.FromImage(marks))
        {
            g.Clear(Color.Transparent);
            int last = undo.Count - 1;
            Bitmap snapshot = undo[last];
            undo.RemoveAt(last);
            annotations = annotationUndo[last];
            annotationUndo.RemoveAt(last);
            selectedAnnotation = -1;
            g.DrawImageUnscaled(snapshot, 0, 0);
            snapshot.Dispose();
        }
        Invalidate();
    }

    private void Redo()
    {
        if (redo.Count == 0) return;
        SaveUndoSnapshot();
        int last = redo.Count - 1;
        using (Graphics g = Graphics.FromImage(marks)) { g.Clear(Color.Transparent); g.DrawImageUnscaled(redo[last], 0, 0); }
        redo[last].Dispose(); redo.RemoveAt(last);
        annotations = annotationRedo[last]; annotationRedo.RemoveAt(last);
        selectedAnnotation = -1; Invalidate();
    }

    private void DrawPreview(Graphics g)
    {
        if (!drawing) return;
        Rectangle r = ShapeRect(dragStart, currentPoint);
        if (mode == ToolMode.Rectangle || mode == ToolMode.Ellipse)
        {
            using (Pen p = CurrentPen())
            {
                if (mode == ToolMode.Rectangle) g.DrawRectangle(p, r);
                else g.DrawEllipse(p, r);
            }
        }
        else if (mode == ToolMode.Arrow) DrawArrow(g, dragStart, currentPoint);
    }

    private void CommitShape()
    {
        using (Graphics g = Graphics.FromImage(marks))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            Rectangle r = ShapeRect(dragStart, currentPoint);
            if (mode == ToolMode.Rectangle || mode == ToolMode.Ellipse)
            {
                using (Pen p = CurrentPen())
                {
                    if (mode == ToolMode.Rectangle) g.DrawRectangle(p, r);
                    else g.DrawEllipse(p, r);
                }
            }
            else if (mode == ToolMode.Arrow) DrawArrow(g, dragStart, currentPoint);
        }
    }

    private void DrawArrow(Graphics g, Point from, Point to)
    {
        using (Pen p = CurrentPen())
        {
            p.CustomEndCap = new AdjustableArrowCap(5, 7);
            g.DrawLine(p, from, to);
        }
    }

    private Pen CurrentPen()
    {
        Pen p = new Pen(drawingColor, drawingWidth);
        p.StartCap = LineCap.Round;
        p.EndCap = LineCap.Round;
        p.LineJoin = LineJoin.Round;
        return p;
    }

    private void BeginText(Point p)
    {
        inputAnnotationIndex = -1;
        OpenTextInput(p, "", drawingColor, textSizeOptions[textSizeIndex], 0);
    }

    private void BeginEditText(int index)
    {
        EditableAnnotation annotation = annotations[index];
        inputAnnotationIndex = index;
        OpenTextInput(annotation.A, annotation.Text, annotation.Color,
            annotation.TextSize > 0 ? annotation.TextSize : textFont.Size, annotation.TextWidth);
    }

    private void OpenTextInput(Point p, string value, Color color, float size, int initialWidth)
    {
        input = new TextBox();
        input.BorderStyle = BorderStyle.FixedSingle;
        input.Multiline = true;
        input.AcceptsReturn = true;
        input.WordWrap = true;
        input.ScrollBars = ScrollBars.None;
        inputFont = new Font(textFont.FontFamily, size, FontStyle.Regular);
        input.Font = inputFont;
        input.ForeColor = color;
        input.BackColor = Color.White;
        p.X = Math.Min(p.X, Math.Max(selection.Left, selection.Right - 34));
        p.Y = Math.Min(p.Y, Math.Max(selection.Top, selection.Bottom - input.PreferredHeight));
        int maxWidth = Math.Max(1, selection.Right - p.X);
        input.SetBounds(p.X, p.Y, Math.Min(maxWidth, Math.Max(42, initialWidth + 6)), Math.Min(Math.Max(1, selection.Bottom - p.Y), input.Font.Height + 8));
        input.TextChanged += (s, e) => ResizeTextInput();
        Controls.Add(input);
        inputWidthFixed = initialWidth > 0;
        inputGrip = new Panel { Size = new Size(8, 18), BackColor = Color.FromArgb(170, 170, 170), Cursor = Cursors.SizeWE, AccessibleName = "拖动调整文字宽度" };
        inputGrip.MouseDown += (s, e) => { if (e.Button == MouseButtons.Left) { resizingInput = true; resizeScreenX = Cursor.Position.X; resizeStartWidth = input.Width; inputGrip.Capture = true; } };
        inputGrip.MouseMove += (s, e) => {
            if (!resizingInput || input == null) return;
            inputWidthFixed = true;
            input.Width = Math.Min(Math.Max(1, selection.Right - input.Left), Math.Max(42, resizeStartWidth + Cursor.Position.X - resizeScreenX));
            ResizeTextInput();
        };
        inputGrip.MouseUp += (s, e) => { resizingInput = false; if (inputGrip != null) inputGrip.Capture = false; if (input != null) input.Focus(); };
        Controls.Add(inputGrip);
        inputGrip.BringToFront();
        input.Text = value;
        ResizeTextInput();
        input.Focus();
        input.SelectionStart = input.TextLength;
        input.KeyDown += (s, e) =>
        {
            if (e.Control && e.KeyCode == Keys.Enter) { CommitText(); e.SuppressKeyPress = true; }
            if (e.KeyCode == Keys.Escape) { CancelText(); e.SuppressKeyPress = true; }
        };
        input.LostFocus += (s, e) => { if (!resizingInput) CommitText(); };
    }

    private void ResizeTextInput()
    {
        if (input == null) return;
        int desired = 42;
        foreach (string line in input.Text.Replace("\r", "").Split('\n'))
            desired = Math.Max(desired, TextRenderer.MeasureText(line + " ", input.Font, Size.Empty,
                TextFormatFlags.NoPadding | TextFormatFlags.SingleLine).Width + 12);
        if (!inputWidthFixed) input.Width = Math.Min(Math.Max(1, selection.Right - input.Left), desired);
        int textWidth = Math.Max(1, input.ClientSize.Width - 4);
        int desiredHeight = EditableAnnotation.MeasureTextHeight(input.Text, input.Font, textWidth) + 8;
        input.Height = Math.Min(Math.Max(1, selection.Bottom - input.Top), Math.Max(input.Font.Height + 8, desiredHeight));
        if (inputGrip != null) inputGrip.Location = new Point(input.Right - inputGrip.Width, input.Bottom - inputGrip.Height);
    }

    private void RemoveTextGrip()
    {
        if (inputGrip == null) return;
        Control oldGrip = inputGrip; inputGrip = null; resizingInput = false;
        Controls.Remove(oldGrip); oldGrip.Dispose();
    }

    private void CancelText()
    {
        if (input == null) return;
        TextBox old = input;
        input = null;
        inputAnnotationIndex = -1;
        RemoveTextGrip();
        Controls.Remove(old);
        old.Dispose();
        if (inputFont != null) { inputFont.Dispose(); inputFont = null; }
        Invalidate();
    }

    private void CommitText()
    {
        if (input == null) return;
        string value = input.Text;
        Point p = input.Location;
        int textWidth = Math.Max(1, input.ClientSize.Width - 4);
        if (!String.IsNullOrWhiteSpace(value) && EditableAnnotation.MeasureTextHeight(value, input.Font, textWidth) + 8 > selection.Bottom - input.Top)
        {
            MessageBox.Show("文字超出截图范围，请缩短文字、调小字号或重新选择更大的截图区域。", "文字标注");
            input.Focus();
            return;
        }
        float size = input.Font.Size;
        Color color = input.ForeColor;
        int editing = inputAnnotationIndex;
        TextBox old = input;
        input = null;
        inputAnnotationIndex = -1;
        RemoveTextGrip();
        Controls.Remove(old);
        old.Dispose();
        if (inputFont != null) { inputFont.Dispose(); inputFont = null; }

        if (editing >= 0 && editing < annotations.Count)
        {
            if (annotations[editing].Text != value || annotations[editing].TextWidth != textWidth)
            {
                SaveUndo();
                if (String.IsNullOrWhiteSpace(value)) { annotations.RemoveAt(editing); selectedAnnotation = -1; }
                else { annotations[editing].Text = value; annotations[editing].TextWidth = textWidth; selectedAnnotation = editing; }
            }
        }
        else if (!String.IsNullOrWhiteSpace(value))
        {
            SaveUndo();
            annotations.Add(new EditableAnnotation { Kind = ToolMode.Text, A = p, B = p, Color = color, Width = drawingWidth, Text = value, TextSize = size, TextWidth = textWidth });
            selectedAnnotation = annotations.Count - 1;
        }
        Invalidate();
    }

    private void ApplyMosaic(Point p)
    {
        int block = Math.Max(5, (int)(drawingWidth * 2));
        int radius = Math.Max(6, (int)(drawingWidth * 3));
        Rectangle area = Rectangle.Intersect(selection, new Rectangle(p.X - radius, p.Y - radius, radius * 2, radius * 2));
        if (area.Width <= 0 || area.Height <= 0) return;

        using (Graphics g = Graphics.FromImage(marks))
        {
            for (int y = area.Top; y < area.Bottom; y += block)
            {
                for (int x = area.Left; x < area.Right; x += block)
                {
                    int sx = Math.Min(screen.Width - 1, x + block / 2);
                    int sy = Math.Min(screen.Height - 1, y + block / 2);
                    using (SolidBrush b = new SolidBrush(screen.GetPixel(sx, sy)))
                    {
                        g.FillRectangle(b, x, y, Math.Min(block, area.Right - x), Math.Min(block, area.Bottom - y));
                    }
                }
            }
        }
    }

    private Bitmap ComposeSelection()
    {
        Rectangle r = selection;
        Bitmap result = new Bitmap(r.Width, r.Height, PixelFormat.Format32bppArgb);
        using (Graphics g = Graphics.FromImage(result))
        {
            g.DrawImage(screen, new Rectangle(0, 0, r.Width, r.Height), r, GraphicsUnit.Pixel);
            var state = g.Save();
            g.TranslateTransform(-r.X, -r.Y);
            DrawAnnotations(g);
            g.Restore(state);
            g.DrawImage(marks, new Rectangle(0, 0, r.Width, r.Height), r, GraphicsUnit.Pixel);
        }
        return result;
    }

    private Bitmap ComposeOcrSelection()
    {
        return ComposeSelection();
    }

    private void CopySelection(bool closeAfter)
    {
        if (selection.IsEmpty) return;
        try
        {
            using (Bitmap image = ComposeSelection()) ScreenshotClipboard.Copy(image);
            if (closeAfter) Close();
        }
        catch (Exception ex) { MessageBox.Show("复制失败：" + ex.Message, "截图", MessageBoxButtons.OK, MessageBoxIcon.Warning); }
    }

    private void StartScrollCapture()
    {
        if (selection.Width < 60 || selection.Height < 64)
        {
            MessageBox.Show("请框选至少 60 × 64 像素的滚动区域。", "滚动截图");
            return;
        }
        if (undo.Count > 0)
        {
            MessageBox.Show("滚动截图需要采集实时页面。请先撤销当前标注，再开始滚动截图。", "滚动截图");
            return;
        }
        Rectangle area = new Rectangle(virtualBounds.Left + selection.Left, virtualBounds.Top + selection.Top, selection.Width, selection.Height);
        Hide();
        try
        {
            using (ScrollCaptureForm capture = new ScrollCaptureForm(area, sourceWindow))
            {
                if (capture.ShowDialog() == DialogResult.OK && capture.Result != null)
                {
                    using (Bitmap result = capture.Result)
                    {
                        try { ScreenshotClipboard.Copy(result); }
                        catch (Exception ex) { MessageBox.Show("复制失败：" + ex.Message, "滚动截图"); return; }
                    }
                    Close();
                    return;
                }
            }
        }
        catch (Exception ex) { MessageBox.Show(ex.Message, "滚动截图"); }
        finally { if (!IsDisposed) { Show(); Activate(); } }
    }

    private void PinSelection()
    {
        if (selection.IsEmpty) return;
        Bitmap image = ComposeSelection();
        Form pin = new Form();
        pin.Text = "小孙截个图";
        pin.StartPosition = FormStartPosition.Manual;
        pin.Location = new Point(virtualBounds.Left + selection.Left, virtualBounds.Top + selection.Top);
        pin.ClientSize = image.Size;
        pin.TopMost = true;
        pin.ShowInTaskbar = true;
        PictureBox picture = new PictureBox();
        picture.Dock = DockStyle.Fill;
        picture.SizeMode = PictureBoxSizeMode.Zoom;
        picture.Image = image;
        pin.Controls.Add(picture);
        pin.FormClosed += (s, e) => image.Dispose();
        Close();
        pin.Show();
    }

    private void SaveSelection()
    {
        if (selection.IsEmpty) return;
        string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyPictures), "小孙截个图");
        Directory.CreateDirectory(dir);
        string file = Path.Combine(dir, "Screenshot_" + DateTime.Now.ToString("yyyyMMdd_HHmmss") + ".png");
        using (Bitmap image = ComposeSelection())
        {
            image.Save(file, ImageFormat.Png);
        }
        Close();
    }

    private void RunOcr()
    {
        if (selection.IsEmpty) return;
        string baseDir = Environment.GetEnvironmentVariable("LITESHOT_HOME");
        if (String.IsNullOrWhiteSpace(baseDir)) baseDir = AppDomain.CurrentDomain.BaseDirectory;
        string helper = Path.Combine(baseDir, "LiteShotOcr.ps1");
        if (!File.Exists(helper))
        {
            MessageBox.Show("\u672a\u627e\u5230 OCR \u8f85\u52a9\u811a\u672c\u3002", "小孙截个图 - 文字识别", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return;
        }

        string imagePath = Path.Combine(Path.GetTempPath(), "liteshot_ocr_" + Guid.NewGuid().ToString("N") + ".png");
        string textPath = Path.ChangeExtension(imagePath, ".txt");
        using (Bitmap image = ComposeOcrSelection())
        {
            image.Save(imagePath, ImageFormat.Png);
        }

        try
        {
            if (!OcrWorker.Recognize(imagePath, textPath))
            {
                ProcessStartInfo psi = new ProcessStartInfo();
                psi.FileName = "powershell";
                psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + helper + "\" -ImagePath \"" + imagePath + "\" -OutputPath \"" + textPath + "\"";
                psi.UseShellExecute = false;
                psi.CreateNoWindow = true;
                using (Process p = Process.Start(psi))
                {
                    if (!p.WaitForExit(60000)) { p.Kill(); p.WaitForExit(); throw new TimeoutException("文字识别超时，请缩小截图范围后重试。"); }
                }
            }

            string text = File.Exists(textPath) ? File.ReadAllText(textPath).Trim() : "";
            if (String.IsNullOrWhiteSpace(text))
            {
                MessageBox.Show("\u672a\u8bc6\u522b\u5230\u6587\u5b57\u3002", "小孙截个图 - 文字识别", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }

            Clipboard.SetText(text);
            using (OcrResultForm resultForm = new OcrResultForm(text, imagePath))
            {
                resultForm.ShowDialog(this);
            }
        }
        catch (Exception ex)
        {
            MessageBox.Show("\u6587\u5b57\u8bc6\u522b\u5931\u8d25\uff1a" + ex.Message, "小孙截个图 - 文字识别", MessageBoxButtons.OK, MessageBoxIcon.Warning);
        }
        finally
        {
            try { if (File.Exists(imagePath)) File.Delete(imagePath); } catch { }
            try { if (File.Exists(textPath)) File.Delete(textPath); } catch { }
        }
    }
}

public sealed class OcrResultForm : Form
{
    private readonly string text;
    private readonly Bitmap previewImage;
    private readonly RichTextBox textBox;

    public OcrResultForm(string text, string imagePath)
    {
        this.text = text;
        previewImage = File.Exists(imagePath) ? new Bitmap(imagePath) : null;

        Text = "小孙截个图 - 文字识别";
        StartPosition = FormStartPosition.CenterScreen;
        Size = new Size(980, 580);
        MinimumSize = new Size(820, 460);
        BackColor = Color.FromArgb(255, 246, 247, 249);
        Font = new Font("Microsoft YaHei UI", 9f);

        Panel contentPanel = new Panel();
        contentPanel.Dock = DockStyle.Fill;
        contentPanel.BackColor = Color.White;
        Controls.Add(contentPanel);
        contentPanel.BringToFront();

        ContextMenuStrip menu = new ContextMenuStrip();
        menu.Items.Add("\u590d\u5236\u6587\u5b57", null, (s, e) => { if (!String.IsNullOrEmpty(textBox.Text)) Clipboard.SetText(textBox.Text); });
        menu.Items.Add("\u5173\u95ed", null, (s, e) => Close());
        ContextMenuStrip = menu;

        SplitContainer split = new SplitContainer();
        split.Dock = DockStyle.Fill;
        split.FixedPanel = FixedPanel.None;
        split.IsSplitterFixed = false;
        split.SplitterWidth = 1;
        split.Panel1MinSize = 120;
        split.Panel2MinSize = 120;
        split.BackColor = Color.FromArgb(255, 229, 232, 238);
        split.Panel1.BackColor = Color.White;
        split.Panel2.BackColor = Color.FromArgb(255, 250, 250, 251);
        contentPanel.Controls.Add(split);
        Resize += (s, e) => AdjustSplit(split);

        PictureBox preview = new PictureBox();
        preview.Dock = DockStyle.Fill;
        preview.BackColor = Color.White;
        preview.SizeMode = PictureBoxSizeMode.Zoom;
        if (previewImage != null) preview.Image = previewImage;

        Panel previewPanel = new Panel();
        previewPanel.Dock = DockStyle.Fill;
        previewPanel.Padding = new Padding(18);
        previewPanel.BackColor = Color.White;
        previewPanel.Controls.Add(preview);
        split.Panel1.Controls.Add(previewPanel);

        textBox = new RichTextBox();
        textBox.Dock = DockStyle.Fill;
        textBox.ReadOnly = false;
        textBox.TabStop = true;
        textBox.BorderStyle = BorderStyle.None;
        textBox.ScrollBars = RichTextBoxScrollBars.Vertical;
        textBox.DetectUrls = false;
        textBox.Font = new Font("Microsoft YaHei UI", 10.5f);
        textBox.ForeColor = Color.FromArgb(255, 29, 33, 40);
        textBox.BackColor = Color.FromArgb(255, 250, 250, 251);
        textBox.Text = text;
        textBox.Margin = new Padding(0);
        textBox.SelectionStart = 0;
        textBox.SelectionLength = textBox.TextLength;
        textBox.SelectionFont = textBox.Font;
        textBox.SelectionColor = textBox.ForeColor;
        textBox.SelectionStart = 0;
        textBox.SelectionLength = 0;

        Panel textPanel = new Panel();
        textPanel.Dock = DockStyle.Fill;
        textPanel.Padding = new Padding(22, 26, 22, 18);
        textPanel.BackColor = textBox.BackColor;
        textPanel.Controls.Add(textBox);
        FlowLayoutPanel actions = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 42, FlowDirection = FlowDirection.LeftToRight, WrapContents = false };
        Button copyAll = new Button { Text = "复制全部", Width = 92, Height = 30 };
        Button copySelected = new Button { Text = "复制选中", Width = 92, Height = 30 };
        copyAll.Click += (s, e) => { if (!String.IsNullOrEmpty(textBox.Text)) Clipboard.SetText(textBox.Text); };
        copySelected.Click += (s, e) => { if (!String.IsNullOrEmpty(textBox.SelectedText)) Clipboard.SetText(textBox.SelectedText); };
        actions.Controls.Add(copyAll); actions.Controls.Add(copySelected);
        textPanel.Controls.Add(actions);
        actions.BringToFront();
        split.Panel2.Controls.Add(textPanel);

        Shown += (s, e) =>
        {
            AdjustSplit(split);
        };
    }

    private void AdjustSplit(SplitContainer split)
    {
        int width = split.ClientSize.Width;
        if (width <= split.SplitterWidth + 4) return;

        int available = width - split.SplitterWidth;
        int minPanel = Math.Max(80, Math.Min(260, available / 3));
        split.Panel1MinSize = minPanel;
        split.Panel2MinSize = minPanel;

        int minDistance = split.Panel1MinSize;
        int maxDistance = width - split.Panel2MinSize - split.SplitterWidth;
        if (maxDistance < minDistance) return;

        int distance = available / 2;
        if (distance < minDistance) distance = minDistance;
        if (distance > maxDistance) distance = maxDistance;

        if (split.SplitterDistance != distance)
        {
            split.SplitterDistance = distance;
        }
    }

    private Button MakeTopButton(string label, int index)
    {
        Button button = new Button();
        button.Text = label;
        button.Width = 72;
        button.Height = 28;
        button.Top = 8;
        button.Left = 16 + (index * 84);
        button.FlatStyle = FlatStyle.Flat;
        button.FlatAppearance.BorderColor = Color.FromArgb(255, 213, 218, 226);
        button.BackColor = Color.White;
        button.ForeColor = Color.FromArgb(255, 40, 45, 52);
        button.Font = new Font("Microsoft YaHei UI", 9f);
        return button;
    }

    protected override void OnShown(EventArgs e)
    {
        base.OnShown(e);
        textBox.SelectionStart = 0;
        textBox.SelectionLength = 0;
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing && previewImage != null) previewImage.Dispose();
        base.Dispose(disposing);
    }
}
public sealed class ScrollStrip
{
    private readonly int columns;
    private readonly int[] pixels;
    public readonly int Height;

    public ScrollStrip(Bitmap bitmap) : this(bitmap, 96) { }

    public ScrollStrip(Bitmap bitmap, int samplecolumns)
    {
        columns = Math.Min(bitmap.Width, samplecolumns);
        Height = bitmap.Height;
        pixels = new int[Height * columns];
        var data = bitmap.LockBits(new Rectangle(Point.Empty, bitmap.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            int[] row = new int[bitmap.Width];
            for (int y = 0; y < Height; y++)
            {
                Marshal.Copy(IntPtr.Add(data.Scan0, y * data.Stride), row, 0, row.Length);
                for (int i = 0; i < columns; i++) pixels[y * columns + i] = row[Math.Min(bitmap.Width - 1, (2 * i + 1) * bitmap.Width / (2 * columns))];
            }
        }
        finally { bitmap.UnlockBits(data); }
    }

    private int Error(int y, ScrollStrip other, int otherY)
    {
        int count = 0;
        for (int i = 0; i < columns; i++)
        {
            int a = pixels[y * columns + i], b = other.pixels[otherY * columns + i];
            int diff = Math.Abs(((a >> 16) & 255) - ((b >> 16) & 255)) + Math.Abs(((a >> 8) & 255) - ((b >> 8) & 255)) + Math.Abs((a & 255) - (b & 255));
            if (diff > 36) count++;
        }
        return count;
    }

    public int FixedTop(ScrollStrip other)
    {
        int top = 0;
        while (top < Height / 3 && Error(top, other, top) == 0) top++;
        return top;
    }

    public int Delta(ScrollStrip next, out int footer)
    {
        double score;
        return Delta(next, out footer, out score);
    }

    public int Delta(ScrollStrip next, out int footer, out double score)
    {
        score = 1;
        footer = 0;
        if (next.Height != Height || Height < 64) return -1;
        int changes = 0, changedPixels = 0;
        for (int y = 0; y < Height; y++)
        {
            int difference = Error(y, next, y);
            if (difference > 0) { changes++; changedPixels += difference; }
        }
        if (changes <= 1) { score = 0; return 0; }
        int scoringColumns = columns;
        if (columns > 96) scoringColumns = Math.Min(columns, Math.Max(4, (int)Math.Ceiling((double)changedPixels / changes) * 4));
        int top = 0;
        while (top < Height / 3 && Error(top, next, top) == 0) top++;
        while (footer < Height / 3 && Error(Height - 1 - footer, next, Height - 1 - footer) == 0) footer++;
        bool[] changedRows = new bool[Height];
        for (int y = top; y < Height - footer; y++) changedRows[y] = Error(y, next, y) > 0;
        int span = Height - top - footer, minimumOverlap = Math.Max(15, span / 6), best = -1;
        double bestScore = 1, secondScore = 1;
        for (int d = 1; d <= span - minimumOverlap; d++)
        {
            int count = 0, bad = 0, informative = 0, step = Math.Max(1, (span - d) / 48);
            int end = Height - footer - d;
            int sampleCount = (end - top + step - 1) / step;
            int maxSamples = sampleCount * (step > 1 ? 2 : 1);
            bool rejected = false;
            for (int y = top; y < end; y += step)
            {
                bad += Error(y + d, next, y);
                count++;
                if (changedRows[y]) informative++;
                int secondY = Math.Min(end - 1, y + step - 1);
                if (secondY != y)
                {
                    bad += Error(secondY + d, next, secondY);
                    count++;
                    if (changedRows[secondY]) informative++;
                }
                if (bad > (bestScore + 0.002) * maxSamples * scoringColumns)
                {
                    rejected = true;
                    break;
                }
            }
            if (rejected || informative < Math.Max(4, count / 15)) continue;
            double candidateScore = (double)bad / (count * scoringColumns);
            if (candidateScore < bestScore) { secondScore = bestScore; bestScore = candidateScore; best = d; }
            else if (candidateScore < secondScore) secondScore = candidateScore;
        }
        score = bestScore;
        return bestScore < 0.035 && secondScore - bestScore > 0.002 ? best : -1;
    }
}

public sealed class ScrollStitch : IDisposable
{
    private readonly List<Bitmap> pieces = new List<Bitmap>();
    private readonly int width;
    private int height;
    private Bitmap cachedImage;
    public int Width { get { return width; } }
    public int Height { get { return height; } }
    public Bitmap Image
    {
        get
        {
            if (cachedImage == null)
            {
                Bitmap result = new Bitmap(width, height, PixelFormat.Format32bppArgb);
                try
                {
                    using (Graphics g = Graphics.FromImage(result))
                    {
                        int y = 0;
                        foreach (Bitmap piece in pieces) { g.DrawImageUnscaled(piece, 0, y); y += piece.Height; }
                    }
                    cachedImage = result;
                }
                catch { result.Dispose(); throw; }
            }
            return cachedImage;
        }
    }
    private ScrollStrip previous;
    private ScrollStrip previousFine;
    private Bitmap previousFrame;
    private int position;

    public ScrollStitch(Bitmap first)
    {
        width = first.Width;
        height = first.Height;
        pieces.Add((Bitmap)first.Clone());
        previousFrame = (Bitmap)first.Clone();
        previous = new ScrollStrip(first);
    }

    public int Append(Bitmap frame) { return Append(frame, 0); }
    public bool MatchesPrevious(Bitmap frame) { return !FramesDiffer(previousFrame, frame); }

    public int Append(Bitmap frame, int directionHint)
    {
        ScrollStrip next = new ScrollStrip(frame);
        int footer, reverseFooter;
        double forwardScore, reverseScore;
        int forward = previous.Delta(next, out footer, out forwardScore);
        if (forward == 0 && !FramesDiffer(previousFrame, frame)) return 0;
        int reverse = 0;
        reverseFooter = 0;
        reverseScore = 1;
        if (forward != 0) reverse = next.Delta(previous, out reverseFooter, out reverseScore);
        bool uncertain = forward == 0 || (forward < 0 && reverse <= 0) ||
            (forward > 0 && reverse > 0 && Math.Abs(forwardScore - reverseScore) < 0.002);
        ScrollStrip matchingPrevious = previous;
        ScrollStrip matchingNext = next;
        if (uncertain)
        {
            if (previousFine == null) previousFine = new ScrollStrip(previousFrame, 384);
            matchingPrevious = previousFine;
            matchingNext = new ScrollStrip(frame, 384);
            forward = matchingPrevious.Delta(matchingNext, out footer, out forwardScore);
            if (forward == 0) return 0;
            reverse = matchingNext.Delta(matchingPrevious, out reverseFooter, out reverseScore);
        }
        if (forward < 0 && reverse <= 0) return Int32.MinValue;
        bool directionsAmbiguous = forward > 0 && reverse > 0 && Math.Abs(forwardScore - reverseScore) < 0.002;
        if (directionsAmbiguous && directionHint == 0) return Int32.MinValue;
        int delta;
        if (reverse > 0 && (forward < 0 || (directionsAmbiguous ? directionHint < 0 : reverseScore < forwardScore)))
        {
            delta = -reverse;
            footer = reverseFooter;
        }
        else delta = forward;
        int nextPosition = position + delta;
        int prepend = Math.Max(0, -nextPosition);
        int append = Math.Max(0, nextPosition - (height - frame.Height));
        if ((long)width * (height + prepend + append) > 48000000 || height + prepend + append > 30000) return Int32.MaxValue;
        if (prepend > 0)
        {
            int top = Math.Max(0, Math.Min(frame.Height - prepend, FindFixedTop(matchingPrevious, matchingNext)));
            Bitmap added = frame.Clone(new Rectangle(0, top, width, prepend), PixelFormat.Format32bppArgb);
            try { InsertPiece(top, added); }
            catch { added.Dispose(); throw; }
            height += prepend;
            nextPosition += prepend;
            InvalidateImage();
        }
        else if (append > 0)
        {
            int addedHeight = append + footer;
            Bitmap added = frame.Clone(new Rectangle(0, frame.Height - addedHeight, width, addedHeight), PixelFormat.Format32bppArgb);
            try { ReplaceTail(footer, added); }
            catch { added.Dispose(); throw; }
            height += append;
            InvalidateImage();
        }
        position = nextPosition;
        previous = next;
        previousFine = null;
        previousFrame.Dispose();
        previousFrame = (Bitmap)frame.Clone();
        return delta;
    }

    private void InvalidateImage()
    {
        if (cachedImage != null) { cachedImage.Dispose(); cachedImage = null; }
    }

    private void InsertPiece(int offset, Bitmap added)
    {
        int y = 0;
        for (int i = 0; i < pieces.Count; i++)
        {
            Bitmap piece = pieces[i];
            int next = y + piece.Height;
            if (offset == y) { pieces.Insert(i, added); return; }
            if (offset < next)
            {
                int split = offset - y;
                Bitmap upper = piece.Clone(new Rectangle(0, 0, width, split), PixelFormat.Format32bppArgb);
                Bitmap lower = null;
                try { lower = piece.Clone(new Rectangle(0, split, width, piece.Height - split), PixelFormat.Format32bppArgb); }
                catch { upper.Dispose(); throw; }
                pieces[i] = upper;
                pieces.Insert(i + 1, added);
                pieces.Insert(i + 2, lower);
                piece.Dispose();
                return;
            }
            y = next;
        }
        pieces.Add(added);
    }

    private void ReplaceTail(int removeHeight, Bitmap added)
    {
        int remaining = removeHeight;
        int index = pieces.Count - 1;
        while (index >= 0 && remaining >= pieces[index].Height)
        {
            remaining -= pieces[index].Height;
            index--;
        }
        Bitmap retained = null;
        if (remaining > 0)
        {
            Bitmap piece = pieces[index];
            retained = piece.Clone(new Rectangle(0, 0, width, piece.Height - remaining), PixelFormat.Format32bppArgb);
        }
        int removeFrom = remaining > 0 ? index : index + 1;
        for (int i = pieces.Count - 1; i >= removeFrom; i--) { pieces[i].Dispose(); pieces.RemoveAt(i); }
        if (retained != null) pieces.Add(retained);
        pieces.Add(added);
    }

    public void DrawPreview(Graphics graphics, Size size)
    {
        int top = 0;
        foreach (Bitmap piece in pieces)
        {
            int y1 = (int)((long)top * size.Height / height);
            top += piece.Height;
            int y2 = (int)((long)top * size.Height / height);
            if (y2 > y1) graphics.DrawImage(piece, new Rectangle(0, y1, size.Width, y2 - y1), new Rectangle(0, 0, piece.Width, piece.Height), GraphicsUnit.Pixel);
        }
    }

    private static bool FramesDiffer(Bitmap first, Bitmap second)
    {
        if (first.Size != second.Size) return true;
        Rectangle bounds = new Rectangle(Point.Empty, first.Size);
        BitmapData a = first.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            BitmapData b = second.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
            try
            {
                int[] left = new int[bounds.Width];
                int[] right = new int[bounds.Width];
                for (int y = 0; y < bounds.Height; y++)
                {
                    Marshal.Copy(IntPtr.Add(a.Scan0, y * a.Stride), left, 0, left.Length);
                    Marshal.Copy(IntPtr.Add(b.Scan0, y * b.Stride), right, 0, right.Length);
                    for (int x = 0; x < left.Length; x++) if (left[x] != right[x]) return true;
                }
                return false;
            }
            finally { second.UnlockBits(b); }
        }
        finally { first.UnlockBits(a); }
    }

    private int FindFixedTop(ScrollStrip previousFrame, ScrollStrip nextFrame)
    {
        return previousFrame.FixedTop(nextFrame);
    }

    public void Dispose()
    {
        InvalidateImage();
        foreach (Bitmap piece in pieces) piece.Dispose();
        pieces.Clear();
        if (previousFrame != null) previousFrame.Dispose();
    }
}

public sealed class ScrollWheelDirection : IDisposable
{
    private delegate IntPtr HookCallback(int code, IntPtr message, IntPtr data);
    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetWindowsHookEx(int type, HookCallback callback, IntPtr module, uint threadId);
    [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")] private static extern IntPtr CallNextHookEx(IntPtr hook, int code, IntPtr message, IntPtr data);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr GetModuleHandle(string name);

    private readonly Rectangle captureRegion;
    private readonly HookCallback callback;
    private IntPtr hook;
    private int direction;
    private DateTime time;

    public ScrollWheelDirection(Rectangle region)
    {
        captureRegion = region;
        callback = OnMouse;
        hook = SetWindowsHookEx(14, callback, GetModuleHandle(null), 0);
    }

    private IntPtr OnMouse(int code, IntPtr message, IntPtr data)
    {
        if (code >= 0 && message.ToInt64() == 0x020A)
        {
            int x = Marshal.ReadInt32(data, 0), y = Marshal.ReadInt32(data, 4);
            if (captureRegion.Contains(x, y))
            {
                int wheelData = Marshal.ReadInt32(data, 8);
                short delta = unchecked((short)((wheelData >> 16) & 0xffff));
                if (delta != 0) { direction = delta < 0 ? 1 : -1; time = DateTime.UtcNow; }
            }
        }
        return CallNextHookEx(hook, code, message, data);
    }

    public int CurrentDirection()
    {
        return (DateTime.UtcNow - time).TotalMilliseconds <= 700 ? direction : 0;
    }

    public void Dispose()
    {
        if (hook != IntPtr.Zero) { UnhookWindowsHookEx(hook); hook = IntPtr.Zero; }
        GC.KeepAlive(callback);
    }
}

public sealed class ScrollPendingFrame : IDisposable
{
    public readonly Bitmap Image;
    public readonly int Direction;
    public ScrollPendingFrame(Bitmap image, int direction) { Image = image; Direction = direction; }
    public void Dispose() { Image.Dispose(); }
}

public sealed class ScrollIconButton : Control
{
    public string Kind { get; private set; }
    private bool hover;
    public ScrollIconButton(string kind, string accessibleName)
    {
        Kind = kind;
        AccessibleName = accessibleName;
        Size = new Size(46, 38);
        Cursor = Cursors.Hand;
        DoubleBuffered = true;
        SetStyle(ControlStyles.Selectable, true);
        MouseEnter += (s, e) => { hover = true; Invalidate(); };
        MouseLeave += (s, e) => { hover = false; Invalidate(); };
    }

    public void SetKind(string kind) { Kind = kind; Invalidate(); }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        using (Brush background = new SolidBrush(hover ? Color.FromArgb(239, 239, 239) : Color.FromArgb(250, 250, 250))) g.FillRectangle(background, ClientRectangle);
        int x = Width / 2, y = Height / 2;
        Color color = Kind == "cancel" ? Color.FromArgb(250, 80, 81) : Kind == "done" ? Color.FromArgb(0, 190, 106) : Color.FromArgb(78, 80, 82);
        using (Pen p = new Pen(color, 1.7f))
        {
            p.StartCap = LineCap.Round; p.EndCap = LineCap.Round; p.LineJoin = LineJoin.Round;
            if (Kind == "pause")
            {
                g.DrawLine(p, x - 4, y - 7, x - 4, y + 7); g.DrawLine(p, x + 4, y - 7, x + 4, y + 7);
            }
            else if (Kind == "resume")
            {
                g.DrawLine(p, x - 5, y - 8, x + 7, y); g.DrawLine(p, x + 7, y, x - 5, y + 8); g.DrawLine(p, x - 5, y + 8, x - 5, y - 8);
            }
            else if (Kind == "preview")
            {
                g.DrawLine(p, x - 8, y - 7, x - 8, y + 8); g.DrawLine(p, x - 8, y + 8, x + 8, y + 8);
                g.DrawLine(p, x + 8, y + 8, x + 8, y); g.DrawLine(p, x - 8, y - 7, x + 1, y - 7);
                g.DrawLine(p, x - 2, y + 2, x + 8, y - 8); g.DrawLine(p, x + 2, y - 8, x + 8, y - 8);
            }
            else if (Kind == "save")
            {
                g.DrawLine(p, x - 8, y, x - 8, y + 8); g.DrawLine(p, x - 8, y + 8, x + 8, y + 8);
                g.DrawLine(p, x + 8, y + 8, x + 8, y); g.DrawLine(p, x, y - 9, x, y + 3);
                g.DrawLine(p, x - 4, y - 1, x, y + 3); g.DrawLine(p, x + 4, y - 1, x, y + 3);
            }
            else if (Kind == "cancel")
            {
                g.DrawLine(p, x - 6, y - 6, x + 6, y + 6); g.DrawLine(p, x + 6, y - 6, x - 6, y + 6);
            }
            else
            {
                g.DrawLine(p, x - 8, y, x - 2, y + 6); g.DrawLine(p, x - 2, y + 6, x + 9, y - 7);
            }
        }
    }
}

public sealed class ScrollActionBar : Form
{
    public readonly ScrollIconButton SaveButton = new ScrollIconButton("save", "保存长图");
    public readonly ScrollIconButton CancelButtonControl = new ScrollIconButton("cancel", "取消");
    public readonly ScrollIconButton DoneButton = new ScrollIconButton("done", "完成并复制");
    private readonly ToolTip tips = new ToolTip();
    protected override bool ShowWithoutActivation { get { return true; } }

    public ScrollActionBar(Rectangle region)
    {
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        BackColor = Color.FromArgb(250, 250, 250);
        ClientSize = new Size(150, 48);
        Rectangle desk = Screen.FromRectangle(region).WorkingArea;
        int x = Math.Max(desk.Left, Math.Min(desk.Right - Width, region.Right - Width));
        int y = region.Bottom + 8;
        if (y + Height > desk.Bottom) y = region.Top - Height - 8;
        y = Math.Max(desk.Top, Math.Min(desk.Bottom - Height, y));
        Location = new Point(x, y);
        ScrollIconButton[] items = { SaveButton, CancelButtonControl, DoneButton };
        for (int i = 0; i < items.Length; i++)
        {
            items[i].Location = new Point(6 + 46 * i, 5);
            Controls.Add(items[i]);
            tips.SetToolTip(items[i], items[i].AccessibleName);
        }
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) tips.Dispose();
        base.Dispose(disposing);
    }
}

public sealed class ScrollFocusShade : Form
{
    private readonly Rectangle capture;
    private readonly Rectangle desktop;
    private readonly Font hintFont = new Font("Microsoft YaHei UI", 10f);

    public ScrollFocusShade(Rectangle area)
    {
        desktop = SystemInformation.VirtualScreen;
        capture = new Rectangle(area.X - desktop.X, area.Y - desktop.Y, area.Width, area.Height);
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        Bounds = desktop;
        ShowInTaskbar = false;
        TopMost = true;
        BackColor = Color.Black;
        Opacity = 0.45;
        Region visible = new Region(new Rectangle(Point.Empty, desktop.Size));
        visible.Exclude(capture);
        Region = visible;
        DoubleBuffered = true;
    }

    protected override bool ShowWithoutActivation { get { return true; } }

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams value = base.CreateParams;
            value.ExStyle |= 0x00000020 | 0x00000080 | 0x08000000;
            return value;
        }
    }

    protected override void WndProc(ref Message message)
    {
        if (message.Msg == 0x0084) { message.Result = new IntPtr(-1); return; }
        base.WndProc(ref message);
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        int y = capture.Top - 26;
        if (y < 0) y = Math.Min(ClientSize.Height - 22, capture.Bottom + 4);
        int x = Math.Max(0, Math.Min(ClientSize.Width - 180, capture.Left));
        TextRenderer.DrawText(e.Graphics, "滚动页面截取更多内容", hintFont, new Point(x, y), Color.White, TextFormatFlags.NoPadding);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) hintFont.Dispose();
        base.Dispose(disposing);
    }
}

public sealed class ScrollPreview : ScrollableControl
{
    private Bitmap image;
    private Size imageSize;

    public ScrollPreview()
    {
        AutoScroll = true;
        BackColor = Color.FromArgb(241, 243, 245);
        DoubleBuffered = true;
        MouseEnter += (s, e) => Focus();
    }

    public void SetImage(ScrollStitch value)
    {
        int oldOffset = -AutoScrollPosition.Y;
        int availableWidth = Math.Max(1, ClientSize.Width - SystemInformation.VerticalScrollBarWidth);
        double scale = Math.Min(1.0, (double)availableWidth / value.Width);
        imageSize = new Size(Math.Max(1, (int)(value.Width * scale)), Math.Max(1, (int)(value.Height * scale)));
        Bitmap updated = new Bitmap(imageSize.Width, imageSize.Height, PixelFormat.Format32bppArgb);
        try
        {
            using (Graphics graphics = Graphics.FromImage(updated))
            {
                graphics.InterpolationMode = InterpolationMode.Bilinear;
                value.DrawPreview(graphics, imageSize);
            }
        }
        catch { updated.Dispose(); throw; }
        Bitmap old = image;
        image = updated;
        if (old != null) old.Dispose();
        AutoScrollMinSize = imageSize;
        AutoScrollPosition = new Point(0, oldOffset);
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);
        if (image != null) e.Graphics.DrawImageUnscaled(image, AutoScrollPosition);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing && image != null) { image.Dispose(); image = null; }
        base.Dispose(disposing);
    }
}

public sealed class ScrollCaptureForm : Form
{
    private readonly Rectangle region;
    private readonly IntPtr sourceWindow;
    [DllImport("user32.dll")] private static extern bool IsWindow(IntPtr window);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr window);
    private readonly Timer timer = new Timer();
    private readonly ScrollPreview preview = new ScrollPreview();
    private readonly Label status = new Label();
    private readonly ScrollActionBar actionBar;
    private readonly ScrollFocusShade shade;
    private ScrollStitch stitch;
    private readonly Queue<ScrollPendingFrame> pendingFrames = new Queue<ScrollPendingFrame>();
    private readonly ScrollWheelDirection wheelDirection;
    private readonly int maxPendingFrames;
    private bool processing;
    private bool closeAfterProcessing;
    private bool finishAfterProcessing;
    private bool limitReached;
    private bool recovering;
    public Bitmap Result;
    [DllImport("dwmapi.dll")] private static extern int DwmFlush();

    public ScrollCaptureForm(Rectangle area) : this(area, IntPtr.Zero) { }

    public ScrollCaptureForm(Rectangle area, IntPtr source)
    {
        region = area;
        sourceWindow = source;
        wheelDirection = new ScrollWheelDirection(area);
        long frameBytes = Math.Max(1L, (long)area.Width * area.Height * 4);
        maxPendingFrames = (int)Math.Max(1, Math.Min(12, (96L * 1024 * 1024) / frameBytes));
        Text = "滚动截图";
        TopMost = true;
        ShowInTaskbar = false;
        FormBorderStyle = FormBorderStyle.None;
        BackColor = Color.White;
        Font = new Font("Microsoft YaHei UI", 10f);
        Size = new Size(220, 420);
        actionBar = new ScrollActionBar(region);
        shade = new ScrollFocusShade(region);
        StartPosition = FormStartPosition.Manual;
        Rectangle desk = Screen.FromRectangle(area).WorkingArea;
        Height = Math.Min(Math.Max(250, area.Height), desk.Height);
        int x = area.Right + 8;
        if (x + Width > desk.Right) x = area.Left - Width - 8;
        if (x < desk.Left) x = desk.Right - Width;
        Location = new Point(x, Math.Max(desk.Top, Math.Min(area.Top, desk.Bottom - Height)));

        status.Dock = DockStyle.Top;
        status.Height = 58;
        status.Padding = new Padding(8, 6, 8, 2);
        status.Text = "滚动页面截取更多内容";
        Controls.Add(status);
        preview.Dock = DockStyle.Fill;
        Controls.Add(preview);
        preview.BringToFront();
        ScrollIconButton save = actionBar.SaveButton;
        ScrollIconButton cancel = actionBar.CancelButtonControl;
        ScrollIconButton done = actionBar.DoneButton;
        save.Click += (s, e) => {
            if (stitch == null) return;
            if (processing) { status.Text = "正在处理，请稍候再保存。"; return; }
            timer.Stop();
            try {
                using (SaveFileDialog dialog = new SaveFileDialog { Filter = "PNG 图片|*.png", FileName = "小孙截个图_长截图.png" })
                    if (dialog.ShowDialog(this) == DialogResult.OK) stitch.Image.Save(dialog.FileName, ImageFormat.Png);
            }
            catch (Exception ex) { MessageBox.Show("保存失败：" + ex.Message, "滚动截图"); }
            finally { if (!limitReached) timer.Start(); }
        };
        cancel.Click += (s, e) => { timer.Stop(); if (processing) { closeAfterProcessing = true; status.Text = "正在结束采集…"; return; } DialogResult = DialogResult.Cancel; Close(); };
        done.Click += (s, e) => {
            if (stitch == null) return;
            timer.Stop();
            if (processing) { finishAfterProcessing = true; status.Text = "正在完成拼接…"; return; }
            FinishCapture();
        };
        FormClosing += (s, e) => { if (processing) { e.Cancel = true; closeAfterProcessing = true; timer.Stop(); } };
        timer.Interval = 30;
        timer.Tick += (s, e) => CaptureNext();
        Shown += (s, e) => {
            try
            {
                DwmFlush();
                using (Bitmap first = CaptureFrame()) stitch = new ScrollStitch(first);
                UpdatePreview();
                shade.Show();
                BringToFront();
                actionBar.Show(this);
                if (sourceWindow != IntPtr.Zero && IsWindow(sourceWindow) && IsWindowVisible(sourceWindow)) SetForegroundWindow(sourceWindow);
                timer.Start();
            }
            catch (Exception ex) { status.Text = "采集失败：" + ex.Message; if (!actionBar.Visible) actionBar.Show(this); }
        };
    }

    private Bitmap CaptureFrame()
    {
        bool overlaps = Bounds.IntersectsWith(region);
        bool barOverlaps = actionBar.Visible && actionBar.Bounds.IntersectsWith(region);
        if (overlaps) Opacity = 0;
        if (barOverlaps) actionBar.Opacity = 0;
        if (overlaps || barOverlaps) DwmFlush();
        try
        {
            Bitmap image = new Bitmap(region.Width, region.Height, PixelFormat.Format32bppArgb);
            try { using (Graphics g = Graphics.FromImage(image)) g.CopyFromScreen(region.Location, Point.Empty, region.Size); }
            catch { image.Dispose(); throw; }
            return image;
        }
        finally
        {
            if (overlaps) Opacity = 1;
            if (barOverlaps) actionBar.Opacity = 1;
            if (overlaps || barOverlaps) DwmFlush();
        }
    }

    private void UpdatePreview()
    {
        preview.SetImage(stitch);
    }

    private void FinishCapture()
    {
        Result = (Bitmap)stitch.Image.Clone();
        DialogResult = DialogResult.OK;
        Close();
    }

    private void CaptureNext()
    {
        if (stitch == null || limitReached || closeAfterProcessing || finishAfterProcessing) return;
        try
        {
            if (pendingFrames.Count >= maxPendingFrames)
            {
                status.Text = "滚动较快，正在处理已采集画面。";
                return;
            }
            pendingFrames.Enqueue(new ScrollPendingFrame(CaptureFrame(), wheelDirection.CurrentDirection()));
            if (!processing) ProcessFrames();
        }
        catch (Exception ex) { timer.Stop(); limitReached = true; status.Text = "采集停止：" + ex.Message; }
    }

    private async void ProcessFrames()
    {
        if (processing) return;
        processing = true;
        try
        {
            while (pendingFrames.Count > 0 && !closeAfterProcessing && !limitReached)
            {
                using (ScrollPendingFrame pending = pendingFrames.Dequeue())
                {
                    bool sameFrame = false;
                    int delta = await System.Threading.Tasks.Task.Run(() => {
                        int result = stitch.Append(pending.Image, pending.Direction);
                        if (recovering && result == 0) sameFrame = stitch.MatchesPrevious(pending.Image);
                        return result;
                    });
                    if (delta == Int32.MinValue)
                    {
                        recovering = true;
                        ClearPendingFrames();
                        status.Text = "衔接失败，已保留长图。请返回上次成功的位置。";
                    }
                    else if (delta == Int32.MaxValue) { timer.Stop(); limitReached = true; status.Text = "已达到长度上限，请点击完成。"; }
                    else if (delta != 0)
                    {
                        recovering = false;
                        UpdatePreview();
                        status.Text = String.Format("滚动页面截取更多内容\n{0} × {1}", stitch.Width, stitch.Height);
                    }
                    else if (recovering && sameFrame) { recovering = false; status.Text = "画面已衔接，可继续缓慢滚动。"; }
                }
            }
        }
        catch (Exception ex) { timer.Stop(); limitReached = true; status.Text = "采集停止：" + ex.Message; }
        finally
        {
            processing = false;
            if (limitReached || closeAfterProcessing) ClearPendingFrames();
            if (closeAfterProcessing) { DialogResult = DialogResult.Cancel; Close(); }
            else if (finishAfterProcessing) FinishCapture();
        }
    }

    private void ClearPendingFrames()
    {
        while (pendingFrames.Count > 0) pendingFrames.Dequeue().Dispose();
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) { timer.Stop(); timer.Dispose(); ClearPendingFrames(); wheelDirection.Dispose(); if (stitch != null) stitch.Dispose(); shade.Close(); shade.Dispose(); actionBar.Dispose(); }
        base.Dispose(disposing);
    }
}

public sealed class ScrollResultForm : Form
{
    private readonly Bitmap image;
    public ScrollResultForm(Bitmap result)
    {
        image = result;
        Text = "滚动截图预览";
        TopMost = true;
        StartPosition = FormStartPosition.CenterScreen;
        Size = new Size(600, 700);
        PictureBox view = new PictureBox { Dock = DockStyle.Fill, SizeMode = PictureBoxSizeMode.Zoom, Image = image };
        Controls.Add(view);
        FlowLayoutPanel buttons = new FlowLayoutPanel { Dock = DockStyle.Bottom, Height = 40 };
        Button copy = new Button { Text = "复制", AutoSize = true };
        Button save = new Button { Text = "保存…", AutoSize = true };
        Button close = new Button { Text = "关闭", AutoSize = true };
        copy.Click += (s, e) => { try { ScreenshotClipboard.Copy(image); } catch (Exception ex) { MessageBox.Show(ex.Message); } };
        save.Click += (s, e) => { using (SaveFileDialog dialog = new SaveFileDialog { Filter = "PNG 图片|*.png", FileName = "小孙截个图_长截图.png" }) if (dialog.ShowDialog(this) == DialogResult.OK) { try { image.Save(dialog.FileName, ImageFormat.Png); } catch (Exception ex) { MessageBox.Show(ex.Message); } } };
        close.Click += (s, e) => Close();
        buttons.Controls.Add(copy); buttons.Controls.Add(save); buttons.Controls.Add(close); Controls.Add(buttons);
    }
    protected override void Dispose(bool disposing) { if (disposing) image.Dispose(); base.Dispose(disposing); }
}

public sealed class EditableAnnotation
{
    public ToolMode Kind;
    public Point A;
    public Point B;
    public Color Color;
    public float Width;
    public string Text = "";
    public float TextSize;
    public int TextWidth;
    public List<Point> Points = new List<Point>();

    public static int MeasureTextHeight(string text, Font font, int width)
    {
        Size measured = TextRenderer.MeasureText((text ?? "") + " ", font,
            new Size(Math.Max(1, width), 100000),
            TextFormatFlags.NoPadding | TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl);
        return Math.Max(font.Height, measured.Height);
    }

    public EditableAnnotation Clone()
    {
        EditableAnnotation copy = (EditableAnnotation)MemberwiseClone();
        copy.Points = new List<Point>(Points);
        return copy;
    }

    public Rectangle Bounds(Graphics g, Font font)
    {
        if (Kind == ToolMode.Text)
        {
            using (Font actual = TextSize > 0 ? new Font(font.FontFamily, TextSize, FontStyle.Regular) : (Font)font.Clone())
            {
                if (TextWidth > 0) return new Rectangle(A.X, A.Y, TextWidth, MeasureTextHeight(Text, actual, TextWidth));
                SizeF size = g.MeasureString(Text, actual);
                return new Rectangle(A.X, A.Y, Math.Max(1, (int)Math.Ceiling(size.Width)), Math.Max(1, (int)Math.Ceiling(size.Height)));
            }
        }
        if (Kind == ToolMode.Pen && Points.Count > 0)
        {
            int left = Points[0].X, right = left, top = Points[0].Y, bottom = top;
            foreach (Point p in Points) { left = Math.Min(left, p.X); right = Math.Max(right, p.X); top = Math.Min(top, p.Y); bottom = Math.Max(bottom, p.Y); }
            return Rectangle.FromLTRB(left, top, right + 1, bottom + 1);
        }
        return Rectangle.FromLTRB(Math.Min(A.X, B.X), Math.Min(A.Y, B.Y), Math.Max(A.X, B.X), Math.Max(A.Y, B.Y));
    }

    public bool Hit(Graphics g, Font font, Point p)
    {
        Rectangle bounds = Bounds(g, font);
        if (Kind == ToolMode.Text) return Rectangle.Inflate(bounds, 3, 3).Contains(p);
        if (Kind == ToolMode.Arrow)
        {
            float radius = Math.Max(10f, Width * 3f);
            float dx = p.X - B.X, dy = p.Y - B.Y;
            if (dx * dx + dy * dy <= radius * radius) return true;
        }
        using (GraphicsPath path = new GraphicsPath())
        using (Pen pen = new Pen(Color.Black, Math.Max(10f, Width + 8f)))
        {
            pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
            if (Kind == ToolMode.Rectangle && bounds.Width > 0 && bounds.Height > 0) path.AddRectangle(bounds);
            else if (Kind == ToolMode.Ellipse && bounds.Width > 0 && bounds.Height > 0) path.AddEllipse(bounds);
            else if (Kind == ToolMode.Arrow) path.AddLine(A, B);
            else if (Kind == ToolMode.Pen && Points.Count > 1) path.AddLines(Points.ToArray());
            else return Rectangle.Inflate(bounds, 6, 6).Contains(p);
            return path.IsOutlineVisible(p, pen);
        }
    }

    public void Move(int dx, int dy)
    {
        A.Offset(dx, dy); B.Offset(dx, dy);
        for (int i = 0; i < Points.Count; i++) { Point p = Points[i]; p.Offset(dx, dy); Points[i] = p; }
    }

    public void Draw(Graphics g, Font font)
    {
        Rectangle r = Rectangle.FromLTRB(Math.Min(A.X, B.X), Math.Min(A.Y, B.Y), Math.Max(A.X, B.X), Math.Max(A.Y, B.Y));
        using (Pen pen = new Pen(Color, Width))
        {
            pen.StartCap = LineCap.Round; pen.EndCap = LineCap.Round; pen.LineJoin = LineJoin.Round;
            if (Kind == ToolMode.Rectangle && r.Width > 0 && r.Height > 0) g.DrawRectangle(pen, r);
            else if (Kind == ToolMode.Ellipse && r.Width > 0 && r.Height > 0) g.DrawEllipse(pen, r);
            else if (Kind == ToolMode.Arrow) { using (AdjustableArrowCap cap = new AdjustableArrowCap(5, 7)) { pen.CustomEndCap = cap; g.DrawLine(pen, A, B); } }
            else if (Kind == ToolMode.Pen && Points.Count > 1) g.DrawLines(pen, Points.ToArray());
            else if (Kind == ToolMode.Pen && Points.Count == 1) { using (Brush b = new SolidBrush(Color)) g.FillEllipse(b, A.X - Width / 2, A.Y - Width / 2, Width, Width); }
            else if (Kind == ToolMode.Text)
            {
                using (Font actual = TextSize > 0 ? new Font(font.FontFamily, TextSize, FontStyle.Regular) : (Font)font.Clone())
                {
                    if (TextWidth > 0)
                        TextRenderer.DrawText(g, Text, actual, Bounds(g, font), Color,
                            TextFormatFlags.NoPadding | TextFormatFlags.WordBreak | TextFormatFlags.TextBoxControl | TextFormatFlags.PreserveGraphicsClipping);
                    else using (Brush b = new SolidBrush(Color)) g.DrawString(Text, actual, b, A);
                }
            }
        }
    }
}

"@

Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms,System.Drawing -ErrorAction Stop
if (-not $CompileOnly) {
    [LiteShotProgram]::Main()
}
