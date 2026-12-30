// JL Engine.exe: starts the bundled engine with no console, shows a splash while it wakes,
// opens the window, and sits in the tray so the engine can be reopened or shut down.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("JL Engine")]
[assembly: AssemblyProduct("JL Engine")]
[assembly: AssemblyCopyright("Copyright 2026 Jaden Lindenbach, AGPL-3.0-or-later")]

static class Program
{
    public static readonly string App = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
    public static readonly string Home = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "JL Engine");
    public static readonly string LogFile = Path.Combine(Home, "engine.log");
    static readonly string PrepareLog = Path.Combine(Home, "prepare.log");   // its own, so an open copy never blocks it

    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();

    [STAThread]
    static int Main(string[] args)
    {
        Directory.CreateDirectory(Home);
        if (args.Length > 0 && args[0] == "--prepare") return Prepare();
        bool first;
        using (var only = new Mutex(true, @"Local\JLEngineLauncher", out first))
        using (var show = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\JLEngineShow"))
        {
            if (!first) { show.Set(); return 0; }
            SetProcessDPIAware();
            Application.EnableVisualStyles();
            Application.Run(new Tray(show));
            GC.KeepAlive(only);
        }
        return 0;
    }

    // Everything the engine needs comes from the install folder. Whatever Julia or Python
    // the person already has is left alone and is not used.
    public static ProcessStartInfo Julia(string arguments, int port)
    {
        string python = Path.Combine(App, "python");
        var p = new ProcessStartInfo(Path.Combine(App, @"runtime\bin\julia.exe"),
            "--startup-file=no --project=\"" + App + "\" " + arguments)
        {
            WorkingDirectory = App, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
        };
        var env = p.EnvironmentVariables;
        foreach (string name in new[] { "PYTHONHOME", "PYTHONPATH", "JULIA_PROJECT", "JULIA_LOAD_PATH", "JULIA_CPU_TARGET" })
            env.Remove(name);
        env["PATH"] = python + ";" + env["PATH"];
        env["JULIA_DEPOT_PATH"] = Path.Combine(App, "depot") + ";";
        env["JULIA_CONDAPKG_BACKEND"] = "Null";
        env["JULIA_PYTHONCALL_EXE"] = env["SPARKBYTE_PYTHON"] = Path.Combine(python, "python.exe");
        env["PYTHONNOUSERSITE"] = "1";
        env["SPARKBYTE_ROOT"] = App;
        env["SPARKBYTE_STATE_DIR"] = Path.Combine(Home, "data");
        env["SPARKBYTE_SKIP_PKG_INSTANTIATE"] = "1";
        env["SPARKBYTE_LAUNCH_BROWSER"] = "0";
        env["SPARKBYTE_HOST"] = "127.0.0.1";
        env["SPARKBYTE_PORT"] = port.ToString();
        env["A2A_PORT"] = (port + 1).ToString();
        env["JL_ENGINE_LAUNCHER"] = "1";
        return p;
    }

    // Run once by the installer so the first real start is quick.
    static int Prepare()
    {
        using (var log = new StreamWriter(PrepareLog, false, new UTF8Encoding(false)))
        using (var p = new Process { StartInfo = Julia("-e \"using JLEngine\"", 8081) })
        {
            DataReceivedEventHandler keep = (s, e) => { if (e.Data != null) lock (log) log.WriteLine(e.Data); };
            p.OutputDataReceived += keep; p.ErrorDataReceived += keep;
            p.Start(); p.StandardInput.Close(); p.BeginOutputReadLine(); p.BeginErrorReadLine();
            p.WaitForExit();
            return p.ExitCode;
        }
    }
}

class Tray : ApplicationContext
{
    const int RestartCode = 75;   // the engine exits with this when its Restart button is pressed
    readonly NotifyIcon icon = new NotifyIcon();
    readonly Control ui = new Control();
    readonly Queue<string> tail = new Queue<string>();
    Splash splash;
    Process engine;
    StreamWriter log;
    int port;
    bool quitting, ready;

    public Tray(EventWaitHandle show)
    {
        ui.CreateControl();
        var h = ui.Handle;
        icon.Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        icon.Text = "JL Engine";
        icon.ContextMenu = new ContextMenu(new[] {
            new MenuItem("Open JL Engine", (s, e) => OpenWindow()) { DefaultItem = true },
            new MenuItem("Open the log", (s, e) => Process.Start("notepad.exe", "\"" + Program.LogFile + "\"")),
            new MenuItem("-"),
            new MenuItem("Shut down", (s, e) => Quit()) });
        icon.DoubleClick += (s, e) => OpenWindow();
        icon.Visible = true;
        var waiter = new Thread(() => { while (show.WaitOne()) ui.BeginInvoke((Action)OpenWindow); }) { IsBackground = true };
        waiter.Start();
        StartEngine();
    }

    static bool Free(int p)
    {
        try { var l = new TcpListener(IPAddress.Loopback, p); l.ExclusiveAddressUse = true; l.Start(); l.Stop(); return true; }
        catch (SocketException) { return false; }
    }

    void StartEngine()
    {
        ready = false;
        if (port == 0) for (port = 8081; port < 8181 && !(Free(port) && Free(port + 1)); port += 2) { }
        splash = new Splash(); splash.Show();
        lock (tail) tail.Clear();
        log = new StreamWriter(Program.LogFile, false, new UTF8Encoding(false)) { AutoFlush = true };
        engine = new Process { StartInfo = Program.Julia("\"" + Path.Combine(Program.App, "start.jl") + "\"", port), EnableRaisingEvents = true };
        DataReceivedEventHandler keep = (s, e) =>
        {
            if (e.Data == null) return;
            lock (tail)
            {
                try { log.WriteLine(e.Data); } catch (ObjectDisposedException) { }
                tail.Enqueue(e.Data); if (tail.Count > 14) tail.Dequeue();
            }
        };
        engine.OutputDataReceived += keep; engine.ErrorDataReceived += keep;
        engine.Exited += (s, e) => ui.BeginInvoke((Action)Stopped);
        engine.Start();
        engine.StandardInput.Close();   // left open, every program the engine starts hangs on it
        engine.BeginOutputReadLine(); engine.BeginErrorReadLine();
        var mine = engine;
        new Thread(() =>
        {
            while (!mine.HasExited)
            {
                try
                {
                    var r = (HttpWebRequest)WebRequest.Create("http://127.0.0.1:" + port + "/health");
                    r.Timeout = 2000; r.Proxy = null;
                    using (r.GetResponse()) { }
                    ui.BeginInvoke((Action)(() => { ready = true; CloseSplash(); OpenWindow(); }));
                    return;
                }
                catch (WebException) { Thread.Sleep(400); }
            }
        }) { IsBackground = true }.Start();
    }

    void Stopped()
    {
        int code = engine.ExitCode;
        CloseSplash();
        lock (tail) log.Dispose();
        if (quitting) return;
        if (code == RestartCode) { StartEngine(); return; }
        string last; lock (tail) last = string.Join("\n", tail.ToArray());
        icon.Visible = false;
        if (MessageBox.Show("The engine stopped on its own.\n\n" + last + "\n\nFull log: " + Program.LogFile,
            "JL Engine", MessageBoxButtons.RetryCancel, MessageBoxIcon.Error) == DialogResult.Retry)
        {
            icon.Visible = true; port = 0; StartEngine(); return;
        }
        ExitThread();
    }

    void CloseSplash() { if (splash != null) { splash.Close(); splash = null; } }

    void OpenWindow()
    {
        if (!ready) return;
        string url = "http://127.0.0.1:" + port + "/";
        foreach (string exe in new[] { "chrome.exe", "msedge.exe" })
            foreach (var root in new[] { Registry.CurrentUser, Registry.LocalMachine })
                using (var key = root.OpenSubKey(@"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\" + exe))
                {
                    var path = key == null ? null : key.GetValue(null) as string;
                    if (path == null || !File.Exists(path.Trim('"'))) continue;
                    Process.Start(path.Trim('"'), "--app=" + url);
                    return;
                }
        Process.Start(url);
    }

    void Quit()
    {
        quitting = true;
        icon.Visible = false;
        try { if (!engine.HasExited) { engine.Kill(); engine.WaitForExit(5000); } } catch (InvalidOperationException) { }
        ExitThread();
    }
}

class Splash : Form
{
    readonly System.Windows.Forms.Timer tick = new System.Windows.Forms.Timer { Interval = 16 };
    readonly Stopwatch clock = Stopwatch.StartNew();
    readonly Image face = Icon.ExtractAssociatedIcon(Application.ExecutablePath).ToBitmap();
    readonly float k;

    public Splash()
    {
        using (var g = CreateGraphics()) k = g.DpiX / 96f;
        FormBorderStyle = FormBorderStyle.None; StartPosition = FormStartPosition.CenterScreen;
        ShowInTaskbar = false; DoubleBuffered = true; BackColor = Color.FromArgb(10, 12, 21);
        Size = new Size((int)(420 * k), (int)(210 * k));
        using (var path = new GraphicsPath())
        {
            int r = (int)(44 * k);
            path.AddArc(0, 0, r, r, 180, 90); path.AddArc(Width - r, 0, r, r, 270, 90);
            path.AddArc(Width - r, Height - r, r, r, 0, 90); path.AddArc(0, Height - r, r, r, 90, 90);
            path.CloseFigure(); Region = new Region(path);
        }
        tick.Tick += (s, e) => Invalidate(); tick.Start();
        FormClosed += (s, e) => tick.Dispose();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        var g = e.Graphics; g.SmoothingMode = SmoothingMode.AntiAlias;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
        using (var b = new LinearGradientBrush(ClientRectangle, Color.FromArgb(58, 26, 52), Color.FromArgb(10, 12, 21), 70f)) g.FillRectangle(b, ClientRectangle);
        double t = clock.Elapsed.TotalSeconds;
        for (int n = 4; n >= 0; n--)
        {
            var pts = new PointF[Width / 4 + 1];
            for (int i = 0; i < pts.Length; i++)
            {
                double u = i / (double)(pts.Length - 1), env = Math.Pow(Math.Sin(Math.PI * u), 1.7);
                pts[i] = new PointF(i * 4f, (float)(Height * .73 + env * 20 * k * (1 - n * .13) *
                    (Math.Sin(u * (7 + n * 1.3) + t * (2.1 + n * .35) + n) + .55 * Math.Sin(u * (15 + n * 2) - t * 3.4 + n * 2))));
            }
            using (var pen = new Pen(Color.FromArgb(n == 0 ? 240 : 78 - n * 12, 255, 134, 203), (n == 0 ? 2.2f : 1.4f) * k)) g.DrawLines(pen, pts);
        }
        g.DrawImage(face, 30 * k, 34 * k, 48 * k, 48 * k);
        using (var big = new Font("Segoe UI Semibold", 20f)) using (var small = new Font("Segoe UI", 10.5f))
        using (var white = new SolidBrush(Color.White)) using (var soft = new SolidBrush(Color.FromArgb(194, 198, 214)))
        {
            g.DrawString("JL Engine", big, white, 88 * k, 24 * k);
            g.DrawString(t < 25 ? "Waking up" : "Still waking up, the first start takes longer", small, soft, 91 * k, 62 * k);
        }
    }
}
