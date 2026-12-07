using System.Diagnostics;
using System.Drawing.Drawing2D;
using System.Text.Json;

namespace CCUsageTray;

internal static class Program
{
    [STAThread]
    static void Main()
    {
        ApplicationConfiguration.Initialize();
        Application.Run(new TrayContext());
    }
}

sealed class TrayContext : ApplicationContext
{
    readonly NotifyIcon tray;
    readonly System.Windows.Forms.Timer timer = new() { Interval = 60_000 };
    UsageSnapshot snapshot = new();
    DashboardForm? dashboard;

    public TrayContext()
    {
        var menu = new ContextMenuStrip();
        menu.Items.Add("打开用量面板", null, (_, _) => ShowDashboard());
        menu.Items.Add("立即刷新", null, async (_, _) => await RefreshAsync());
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("退出", null, (_, _) => ExitThread());

        tray = new NotifyIcon {
            Icon = IconFactory.Create(),
            Text = "CCUsage · 正在读取今日费用…",
            Visible = true,
            ContextMenuStrip = menu
        };
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) ShowDashboard(); };
        timer.Tick += async (_, _) => await RefreshAsync();
        timer.Start();
        _ = RefreshAsync();
    }

    async Task RefreshAsync()
    {
        try {
            var since = DateTime.Today.AddDays(-6).ToString("yyyy-MM-dd");
            var exe = Path.Combine(AppContext.BaseDirectory, "ccusage.exe");
            var psi = new ProcessStartInfo(exe, $"daily --json --offline --since {since}") {
                RedirectStandardOutput = true, RedirectStandardError = true,
                UseShellExecute = false, CreateNoWindow = true
            };
            using var process = Process.Start(psi) ?? throw new Exception("无法启动 ccusage.exe");
            var json = await process.StandardOutput.ReadToEndAsync();
            await process.WaitForExitAsync();
            if (process.ExitCode != 0) throw new Exception(await process.StandardError.ReadToEndAsync());
            snapshot = UsageSnapshot.Parse(json);
            tray.Text = $"CCUsage · 今日 ${snapshot.TodayCost:F2}";
            dashboard?.UpdateUsage(snapshot);
        } catch (Exception ex) {
            tray.Text = "CCUsage · 读取失败";
            dashboard?.ShowError(ex.Message);
        }
    }

    void ShowDashboard()
    {
        if (dashboard is null || dashboard.IsDisposed) dashboard = new DashboardForm(snapshot);
        dashboard.Show();
        dashboard.Activate();
    }

    protected override void ExitThreadCore()
    {
        timer.Stop(); tray.Visible = false; tray.Dispose(); dashboard?.Close();
        base.ExitThreadCore();
    }
}

sealed class DashboardForm : Form
{
    readonly Label cost = new();
    readonly Label tokens = new();
    readonly Label status = new();
    readonly FlowLayoutPanel days = new();

    public DashboardForm(UsageSnapshot value)
    {
        Text = "CCUsage"; Size = new Size(390, 430); MinimumSize = Size;
        MaximizeBox = false; FormBorderStyle = FormBorderStyle.FixedSingle;
        BackColor = Color.FromArgb(248, 248, 250); StartPosition = FormStartPosition.CenterScreen;
        var title = new Label { Text = "今日用量", Font = new Font("Segoe UI", 15, FontStyle.Bold), AutoSize = true, Location = new Point(22, 20) };
        cost.SetBounds(22, 65, 160, 72); tokens.SetBounds(198, 65, 160, 72);
        foreach (var card in new[] { cost, tokens }) { card.BackColor = Color.White; card.Padding = new Padding(12); card.Font = new Font("Segoe UI", 15, FontStyle.Bold); }
        var chartTitle = new Label { Text = "最近 7 天", Font = new Font("Segoe UI", 11, FontStyle.Bold), AutoSize = true, Location = new Point(22, 160) };
        days.SetBounds(22, 190, 336, 150); days.FlowDirection = FlowDirection.LeftToRight; days.WrapContents = false; days.BackColor = Color.White; days.Padding = new Padding(8);
        status.SetBounds(22, 360, 336, 28); status.ForeColor = Color.Gray;
        Controls.AddRange([title, cost, tokens, chartTitle, days, status]);
        UpdateUsage(value);
    }

    public void UpdateUsage(UsageSnapshot value)
    {
        if (InvokeRequired) { BeginInvoke(() => UpdateUsage(value)); return; }
        cost.Text = $"费用\r\n${value.TodayCost:F2}";
        tokens.Text = $"Tokens\r\n{Compact(value.TodayTokens)}";
        days.Controls.Clear();
        var max = Math.Max(0.01, value.Days.Select(x => x.Cost).DefaultIfEmpty().Max());
        foreach (var day in value.Days) {
            var panel = new Panel { Width = 43, Height = 128 };
            var height = (int)(90 * day.Cost / max);
            panel.Controls.Add(new Label { BackColor = Color.FromArgb(80, 110, 230), Bounds = new Rectangle(7, 96-height, 28, height) });
            panel.Controls.Add(new Label { Text = day.Period.Length >= 5 ? day.Period[^5..] : day.Period, Bounds = new Rectangle(0, 102, 43, 20), TextAlign = ContentAlignment.MiddleCenter, Font = new Font("Segoe UI", 7) });
            days.Controls.Add(panel);
        }
        status.Text = $"更新于 {DateTime.Now:HH:mm} · 每 60 秒自动刷新";
    }
    public void ShowError(string message) => status.Text = "读取失败：" + message;
    static string Compact(long n) => n >= 1_000_000 ? $"{n/1_000_000d:F1}M" : n >= 1_000 ? $"{n/1_000d:F1}K" : n.ToString();
}

record UsageDay(string Period, long Tokens, double Cost);
sealed class UsageSnapshot
{
    public double TodayCost { get; init; }
    public long TodayTokens { get; init; }
    public List<UsageDay> Days { get; init; } = [];
    public static UsageSnapshot Parse(string json)
    {
        using var doc = JsonDocument.Parse(json); var list = new List<UsageDay>();
        foreach (var d in doc.RootElement.GetProperty("daily").EnumerateArray())
            list.Add(new(d.GetProperty("period").GetString() ?? "", d.GetProperty("totalTokens").GetInt64(), d.GetProperty("totalCost").GetDouble()));
        var today = list.FirstOrDefault(x => x.Period == DateTime.Today.ToString("yyyy-MM-dd"));
        return new() { TodayCost = today?.Cost ?? 0, TodayTokens = today?.Tokens ?? 0, Days = list.TakeLast(7).ToList() };
    }
}

static class IconFactory
{
    public static Icon Create()
    {
        var bmp = new Bitmap(32, 32); using var g = Graphics.FromImage(bmp);
        g.SmoothingMode = SmoothingMode.AntiAlias; g.TranslateTransform(16, 16);
        using var pen = new Pen(Color.FromArgb(35, 35, 35), 3) { StartCap = LineCap.Round, EndCap = LineCap.Round };
        for (var i=0; i<12; i++) { g.DrawLine(pen, 0, 0, 0, -12); g.RotateTransform(30); }
        return Icon.FromHandle(bmp.GetHicon());
    }
}
