using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

[assembly: AssemblyTitle("VpnTether")]
[assembly: AssemblyDescription("把手机的 VPN 通过 USB 共享给 Windows 的桌面控制器")]
[assembly: AssemblyProduct("VpnTether")]
[assembly: AssemblyVersion("2.1.0.0")]
[assembly: AssemblyFileVersion("2.1.0.0")]

namespace VpnTether
{
    internal static class Program
    {
        [STAThread]
        private static void Main(string[] args)
        {
            if (args != null && args.Length > 0 && string.Equals(args[0], "--status", StringComparison.OrdinalIgnoreCase))
            {
                string status = MainForm.BuildStatus();
                try
                {
                    byte[] bytes = new UTF8Encoding(false).GetBytes(status + Environment.NewLine);
                    using (Stream stdout = Console.OpenStandardOutput())
                    {
                        stdout.Write(bytes, 0, bytes.Length);
                        stdout.Flush();
                    }
                }
                catch { }
                return;
            }

            // --shot <png>：把窗体渲染成图片（自测与文档用，不参与正常流程）
            if (args != null && args.Length > 1 && string.Equals(args[0], "--shot", StringComparison.OrdinalIgnoreCase))
            {
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                using (MainForm shotForm = new MainForm())
                {
                    shotForm.Show();
                    Application.DoEvents();
                    System.Threading.Thread.Sleep(400);
                    Application.DoEvents();
                    using (Bitmap bitmap = new Bitmap(shotForm.Width, shotForm.Height))
                    {
                        shotForm.DrawToBitmap(bitmap, new Rectangle(0, 0, shotForm.Width, shotForm.Height));
                        bitmap.Save(args[1], ImageFormat.Png);
                    }
                }
                return;
            }

            bool createdNew;
            using (Mutex mutex = new Mutex(true, @"Local\VpnTether.Gui", out createdNew))
            {
                if (!createdNew)
                {
                    MessageBox.Show("VpnTether 已在运行。", "VpnTether", MessageBoxButtons.OK, MessageBoxIcon.Information);
                    return;
                }
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                Application.Run(new MainForm());
            }
        }
    }

    // 状态卡片：图标 + 标题 + 值，是整个界面里唯一的信息单元。
    // 卡片自绘（Panel + OnPaint），圆角、分隔线、颜色都能精确控制。
    internal sealed class StatCard : Panel
    {
        private string title;
        private string value;
        private string hint;
        private Color accent;
        private bool ok;
        private bool hover;
        private bool interactive = true;

        /// <summary>卡片被点击时触发（2026-12-29：状态卡片可点击，直接开关对应功能或看详情）。</summary>
        public event EventHandler CardClicked;

        public StatCard()
        {
            DoubleBuffered = true;
            ResizeRedraw = true;
            BackColor = Color.White;
            Padding = new Padding(0);
            Cursor = Cursors.Hand;
        }

        /// <summary>是否可点击。纯只读的卡片可以关掉，避免误导用户以为点了有反应。</summary>
        public void SetInteractive(bool value)
        {
            interactive = value;
            Cursor = value ? Cursors.Hand : Cursors.Default;
            Invalidate();
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            hover = true;
            Invalidate();
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            hover = false;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnClick(EventArgs e)
        {
            if (interactive)
            {
                EventHandler handler = CardClicked;
                if (handler != null) { handler(this, EventArgs.Empty); }
            }
            base.OnClick(e);
        }

        public void Set(string cardTitle, string cardValue, string cardHint, bool healthy, Color cardAccent)
        {
            title = cardTitle;
            value = cardValue;
            hint = cardHint;
            ok = healthy;
            accent = cardAccent;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            RectangleF card = new RectangleF(0.5F, 0.5F, Width - 1F, Height - 1F);

            bool hot = hover && interactive;
            using (GraphicsPath path = RoundedRect(card, 10F))
            {
                using (SolidBrush fill = new SolidBrush(hot ? Color.FromArgb(248, 252, 253) : Color.White)) { g.FillPath(fill, path); }
                using (Pen border = new Pen(hot ? accent : Color.FromArgb(228, 233, 240))) { g.DrawPath(border, path); }
            }
            using (SolidBrush bar = new SolidBrush(accent))
            {
                RectangleF strip = new RectangleF(card.Left + 1F, card.Top + 10F, 3F, card.Height - 20F);
                g.FillRectangle(bar, strip);
            }

            using (SolidBrush dot = new SolidBrush(ok ? accent : Color.FromArgb(190, 198, 210)))
            {
                g.FillEllipse(dot, card.Left + 16F, card.Top + 15F, 8F, 8F);
            }

            using (SolidBrush titleBrush = new SolidBrush(Color.FromArgb(138, 150, 170)))
            using (Font titleFont = new Font("Microsoft YaHei UI", 8.5F, FontStyle.Regular, GraphicsUnit.Point))
            {
                g.DrawString(title, titleFont, titleBrush, card.Left + 30F, card.Top + 9F);
            }

            if (interactive)
            {
                // 右上角一个小箭头，提示「这张卡可以点」
                using (Pen p = new Pen(hot ? accent : Color.FromArgb(198, 207, 220), 1.6F))
                {
                    float ax = card.Right - 15F;
                    float ay = card.Top + 14F;
                    g.DrawLines(p, new PointF[] { new PointF(ax - 3.5F, ay - 4F), new PointF(ax, ay), new PointF(ax - 3.5F, ay + 4F) });
                }
            }

            using (SolidBrush valueBrush = new SolidBrush(Color.FromArgb(24, 34, 52)))
            using (Font valueFont = new Font("Microsoft YaHei UI", 11F, FontStyle.Bold, GraphicsUnit.Point))
            {
                g.DrawString(value, valueFont, valueBrush, card.Left + 16F, card.Top + 30F);
            }

            if (!string.IsNullOrEmpty(hint))
            {
                using (SolidBrush hintBrush = new SolidBrush(Color.FromArgb(160, 170, 188)))
                using (Font hintFont = new Font("Microsoft YaHei UI", 8F, FontStyle.Regular, GraphicsUnit.Point))
                {
                    // 提示文字过长时按卡片宽度省略，避免溢出到卡片外
                    float maxWidth = card.Width - 30F;
                    string shown = hint;
                    SizeF measured = g.MeasureString(shown, hintFont);
                    if (measured.Width > maxWidth)
                    {
                        while (shown.Length > 1 && g.MeasureString(shown + "…", hintFont).Width > maxWidth)
                        {
                            shown = shown.Substring(0, shown.Length - 1);
                        }
                        shown = shown + "…";
                    }
                    g.DrawString(shown, hintFont, hintBrush, card.Left + 16F, card.Top + 56F);
                }
            }
        }

        internal static GraphicsPath RoundedRect(RectangleF rect, float radius)
        {
            GraphicsPath path = new GraphicsPath();
            float d = radius * 2F;
            path.AddArc(rect.X, rect.Y, d, d, 180, 90);
            path.AddArc(rect.Right - d, rect.Y, d, d, 270, 90);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0, 90);
            path.AddArc(rect.X, rect.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }
    }

    // 扁平按钮：自绘，禁掉系统默认边框与渐变，视觉上更干净。
    internal sealed class FlatButton : Button
    {
        private Color fill;
        private Color line;
        private bool primary;

        public FlatButton()
        {
            SetStyle(ControlStyles.AllPaintingInWmPaint | ControlStyles.UserPaint | ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            Font = new Font("Microsoft YaHei UI", 9F, FontStyle.Bold, GraphicsUnit.Point);
            Cursor = Cursors.Hand;
        }

        public void Style(Color background, Color border, bool isPrimary)
        {
            fill = background;
            line = border;
            primary = isPrimary;
            ForeColor = isPrimary ? Color.White : Color.FromArgb(52, 64, 84);
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            RectangleF rect = new RectangleF(0.5F, 0.5F, Width - 1F, Height - 1F);
            using (GraphicsPath path = StatCard.RoundedRect(rect, primary ? 9F : 7F))
            {
                using (SolidBrush b = new SolidBrush(Enabled ? fill : Color.FromArgb(238, 241, 246))) { g.FillPath(b, path); }
                if (!primary)
                {
                    using (Pen p = new Pen(Enabled ? line : Color.FromArgb(226, 231, 238))) { g.DrawPath(p, path); }
                }
            }
            TextRenderer.DrawText(g, Text, Font, Rectangle.Round(rect), Enabled ? ForeColor : Color.FromArgb(170, 178, 192),
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
        }
    }

    // 顶部横幅：品牌图标 + 产品名 + 一句话说明
    internal sealed class HeaderStrip : Panel
    {
        private Bitmap logo;

        public HeaderStrip()
        {
            DoubleBuffered = true;
            ResizeRedraw = true;
        }

        public void SetLogo(Bitmap image)
        {
            logo = image;
            Invalidate();
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Graphics g = e.Graphics;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
            RectangleF rect = new RectangleF(0F, 0F, Width, Height);
            using (LinearGradientBrush brush = new LinearGradientBrush(rect,
                Color.FromArgb(255, 30, 41, 92), Color.FromArgb(255, 16, 138, 132), 32F))
            {
                g.FillRectangle(brush, rect);
            }

            if (logo != null)
            {
                int box = Math.Min(46, Height - 16);
                g.DrawImage(logo, new Rectangle(18, (Height - box) / 2, box, box));
            }

            using (SolidBrush titleBrush = new SolidBrush(Color.White))
            using (Font titleFont = new Font("Microsoft YaHei UI", 15F, FontStyle.Bold, GraphicsUnit.Point))
            {
                g.DrawString("VpnTether", titleFont, titleBrush, 78, 14);
            }
            using (SolidBrush subBrush = new SolidBrush(Color.FromArgb(200, 235, 255, 250)))
            using (Font subFont = new Font("Microsoft YaHei UI", 8.5F, FontStyle.Regular, GraphicsUnit.Point))
            {
                g.DrawString("把手机的 VPN 通过 USB 共享给这台电脑", subFont, subBrush, 78, 42);
            }
        }
    }

    internal sealed class MainForm : Form
    {
        private const string RegistryPath = @"Software\Microsoft\Windows\CurrentVersion\Internet Settings";
        private const string TaskName = "VpnTether";
        private const string ScriptFileName = "VpnTether.ps1";

        private static readonly string resolvedDirectory = ResolveProgramDirectory();
        private readonly string baseDirectory = resolvedDirectory;
        private Dictionary<string, object> lastStatus = new Dictionary<string, object>();
        private readonly HeaderStrip header = new HeaderStrip();
        private readonly Label activityLabel = new Label();
        private readonly FlatButton connectButton = new FlatButton();

        private readonly FlatButton restoreButton = new FlatButton();
        private readonly FlatButton installButton = new FlatButton();
        private readonly FlatButton refreshButton = new FlatButton();
        private readonly FlatButton logButton = new FlatButton();
        private readonly FlatButton folderButton = new FlatButton();
        private readonly StatCard taskCard = new StatCard();
        private readonly StatCard linkCard = new StatCard();
        private readonly StatCard proxyCard = new StatCard();
        private readonly StatCard vpnCard = new StatCard();
        private readonly StatCard killSwitchCard = new StatCard();
        private readonly StatCard firewallCard = new StatCard();
        private readonly StatCard pauseCard = new StatCard();
        private readonly System.Windows.Forms.Timer refreshTimer = new System.Windows.Forms.Timer();
        private bool busy;

        public MainForm()
        {
            Text = "VpnTether";
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(640, 752);
            FormBorderStyle = FormBorderStyle.FixedSingle;
            MaximizeBox = false;
            MinimizeBox = true;
            Font = new Font("Microsoft YaHei UI", 9F, FontStyle.Regular, GraphicsUnit.Point);
            BackColor = Color.FromArgb(244, 247, 251);
            try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }

            BuildLayout();
            WireEvents();

            Shown += delegate
            {
                header.SetLogo(LoadLogo());
                RefreshStatus(null);
            };
        }

        private void BuildLayout()
        {
            TableLayoutPanel root = new TableLayoutPanel();
            root.Dock = DockStyle.Fill;
            root.Padding = new Padding(16, 14, 16, 12);
            root.ColumnCount = 1;
            root.RowCount = 5;
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 74F));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 14F));
            root.RowStyles.Add(new RowStyle(SizeType.Percent, 100F));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 26F));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 92F));
            Controls.Add(root);

            header.Dock = DockStyle.Fill;
            header.Margin = new Padding(0);
            root.Controls.Add(header, 0, 0);

            // 状态卡片区：2 列 x 3 行
            TableLayoutPanel grid = new TableLayoutPanel();
            grid.Dock = DockStyle.Fill;
            grid.ColumnCount = 2;
            grid.RowCount = 4;
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50F));
            grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 50F));
            for (int i = 0; i < 4; i++) { grid.RowStyles.Add(new RowStyle(SizeType.Percent, 25F)); }
            StatCard[] cards = new StatCard[] { taskCard, linkCard, proxyCard, vpnCard, killSwitchCard, firewallCard, pauseCard };
            for (int i = 0; i < cards.Length; i++)
            {
                cards[i].Dock = DockStyle.Fill;
                cards[i].Margin = new Padding(i % 2 == 0 ? 0 : 7, i / 2 == 0 ? 0 : 7, i % 2 == 0 ? 7 : 0, i / 2 == 0 ? 7 : 0);
                grid.Controls.Add(cards[i], i % 2, i / 2);
            }
            root.Controls.Add(grid, 0, 2);

            activityLabel.Dock = DockStyle.Fill;
            activityLabel.Text = "就绪 · 点上面任意状态卡片可查看详情或直接开关";
            activityLabel.TextAlign = ContentAlignment.MiddleLeft;
            activityLabel.ForeColor = Color.FromArgb(120, 132, 152);
            activityLabel.Font = new Font("Microsoft YaHei UI", 8.5F, FontStyle.Regular, GraphicsUnit.Point);
            root.Controls.Add(activityLabel, 0, 3);

            // 按钮区：主行动 + 次级行动
            TableLayoutPanel actions = new TableLayoutPanel();
            actions.Dock = DockStyle.Fill;
            actions.ColumnCount = 3;
            actions.RowCount = 2;
            actions.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 34F));
            actions.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 33F));
            actions.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 33F));
            actions.RowStyles.Add(new RowStyle(SizeType.Percent, 58F));
            actions.RowStyles.Add(new RowStyle(SizeType.Percent, 42F));

            Color accent = Color.FromArgb(16, 168, 158);
            Color warn = Color.FromArgb(214, 122, 44);
            Color violet = Color.FromArgb(124, 92, 210);
            Color border = Color.FromArgb(222, 228, 237);

            connectButton.Text = "安全连接";
            connectButton.Style(accent, accent, true);
            restoreButton.Text = "恢复网络";
            restoreButton.Style(Color.White, border, false);
            installButton.Text = "刷新状态";
            installButton.Style(Color.White, border, false);
            refreshButton.Text = "修复自启";
            refreshButton.Style(Color.White, border, false);
            logButton.Text = "运行日志";
            logButton.Style(Color.White, border, false);
            folderButton.Text = "程序目录";
            folderButton.Style(Color.White, border, false);

            connectButton.Margin = new Padding(0, 0, 7, 7);
            restoreButton.Margin = new Padding(0, 0, 7, 7);
            installButton.Margin = new Padding(0, 0, 0, 7);
            refreshButton.Margin = new Padding(0, 0, 7, 0);
            logButton.Margin = new Padding(0, 0, 7, 0);
            folderButton.Margin = new Padding(0, 0, 0, 0);

            actions.Controls.Add(connectButton, 0, 0);
            actions.Controls.Add(restoreButton, 1, 0);
            actions.Controls.Add(installButton, 2, 0);
            actions.Controls.Add(refreshButton, 0, 1);
            actions.Controls.Add(logButton, 1, 1);
            actions.Controls.Add(folderButton, 2, 1);
            root.Controls.Add(actions, 0, 4);
        }

        private void WireEvents()
        {
            connectButton.Click += async delegate { await RunActionCore("Once", string.Empty, "安全连接", true, ExpectProxyOn); };

            restoreButton.Click += async delegate { await RunActionCore("Restore", string.Empty, "一键恢复网络", true, ExpectProxyOff); };
            installButton.Click += delegate { RefreshStatus("已刷新状态"); };
            refreshButton.Click += async delegate { await RunActionCore("Install", string.Empty, "修复自动共享", true, ExpectTaskRunning); };
            logButton.Click += delegate { OpenLog(); };
            WireCards();
            folderButton.Click += delegate { OpenFolder(); };

            refreshTimer.Interval = 10000;
            // 2026-12-29：定时刷新不再因为窗口失焦而停。
            // 原逻辑：Deactivate 就停表，切到别的窗口再回来时界面还停在旧快照上 ——
            // 这正是「明明连上了却看不到连接」的观感来源之一。
            // 读状态是纯本地操作（读 status.json + 一次网卡探测），10 秒一次代价可忽略。
            refreshTimer.Tick += delegate
            {
                if (busy) { return; }
                RefreshStatus(null);
            };
            Activated += delegate
            {
                if (!refreshTimer.Enabled) { refreshTimer.Start(); }
                if (!busy) { RefreshStatus(null); }
            };
        }

        private Bitmap LoadLogo()
        {
            try
            {
                string pngPath = Path.Combine(baseDirectory, "VpnTether.png");
                if (File.Exists(pngPath)) { return new Bitmap(pngPath); }
                string icoPath = Path.Combine(baseDirectory, "VpnTether.ico");
                if (!File.Exists(icoPath)) { return null; }
                using (Icon icon = new Icon(icoPath, 64, 64))
                {
                    return icon.ToBitmap();
                }
            }
            catch { return null; }
        }

        private void SetBusy(bool value, string message)
        {
            busy = value;
            connectButton.Enabled = !value;

            restoreButton.Enabled = !value;
            installButton.Enabled = !value;
            refreshButton.Enabled = !value;
            activityLabel.Text = message;
            activityLabel.ForeColor = value ? Color.FromArgb(214, 122, 44) : Color.FromArgb(120, 132, 152);
            UseWaitCursor = value;
        }

        private void RefreshStatus(string activityText)
        {
            try
            {
                Dictionary<string, object> map = ReadStatusMap();
                if (map == null) { ApplyFallback(); }
                else { ApplyCards(map); }
                if (!string.IsNullOrEmpty(activityText)) { activityLabel.Text = activityText; }
            }
            catch (Exception ex)
            {
                activityLabel.Text = "状态读取失败：" + ex.Message;
            }
        }

        private void ApplyFallback()
        {
            string taskState = GetTaskState();
            PhoneLink link = FindPhoneLink();
            int proxyEnable = 0;
            string proxyServer = null;
            using (RegistryKey key = Registry.CurrentUser.OpenSubKey(RegistryPath))
            {
                if (key != null)
                {
                    object enable = key.GetValue("ProxyEnable");
                    if (enable != null) { proxyEnable = Convert.ToInt32(enable); }
                    object server = key.GetValue("ProxyServer");
                    if (server != null) { proxyServer = Convert.ToString(server); }
                }
            }
            // 拿不到 status.json 时构造一份等价状态，交给 ApplyCards 统一渲染（2026-12-29）。
            Dictionary<string, object> map = new Dictionary<string, object>();
            map["TaskState"] = taskState;
            map["LinkPresent"] = (link != null);
            map["InterfaceAlias"] = (link != null ? link.Name : string.Empty);
            map["Gateway"] = (link != null ? link.Gateway : string.Empty);
            map["ProxyEnable"] = proxyEnable;
            map["ProxyServer"] = (proxyServer ?? string.Empty);
            map["Paused"] = false;
            map["KillSwitch"] = "未知";
            map["FirewallMode"] = "none";
            map["FirewallText"] = "未知";
            ApplyCards(map);
        }

        private void ApplyCards(Dictionary<string, object> map)
        {
            lastStatus = map;
            bool linkPresent = FieldIsTrue(map, "LinkPresent");
            string gateway = Field(map, "Gateway");
            string alias = Field(map, "InterfaceAlias");
            string proxyEnable = Field(map, "ProxyEnable");
            string proxyServer = Field(map, "ProxyServer");
            string taskState = Field(map, "TaskState");
            bool paused = FieldIsTrue(map, "Paused");
            bool proxyOn = proxyEnable == "1";
            bool taskRunning = taskState.IndexOf("Running", StringComparison.OrdinalIgnoreCase) >= 0;
            string killSwitch = Field(map, "KillSwitch");
            string firewallText = Field(map, "FirewallText");
            bool firewallOn = Field(map, "FirewallMode") != "none";

            taskCard.Set("后台任务", taskState, taskRunning ? "监控运行中" : "未在运行", taskRunning, Color.FromArgb(16, 168, 158));
            // 手机共享 / 手机 VPN 两张卡改用实时探测：status.json 是后台每 10 秒写一次的快照，
            // 手机刚插上或刚断开时界面会滞后十几秒 —— 用户看到的正是「已经连上却显示未连接」。
            ApplyLinkCards(FindPhoneLink());
            proxyCard.Set("系统代理", proxyOn ? "已接管" : "直连", proxyOn ? proxyServer : "未接管", proxyOn, Color.FromArgb(46, 134, 222));
            string killHint = killSwitch.Contains("已封堵") ? "系统代理已切到黑洞地址" : (killSwitch.Contains("未启用") ? "VPN 不可用时自动断网（当前关闭）" : "待命中：VPN 不可用时自动断网");
            killSwitchCard.Set("防断网", killSwitch.Contains("已封堵") ? "已封堵" : (killSwitch.Contains("未启用") ? "未启用" : "已就绪"), killHint, !killSwitch.Contains("未启用"), Color.FromArgb(214, 122, 44));
            firewallCard.Set("仅VPN出站", firewallOn ? "已开启" : "未开启", firewallOn ? "内核层拦截，除手机代理外全部丢弃" : "内核层防护（需 UAC 开启）", firewallOn, Color.FromArgb(124, 92, 210));
            pauseCard.Set("暂停标记", paused ? "已暂停" : "未暂停", paused ? "手动恢复后不再自动接管" : "自动接管正常", !paused, paused ? Color.FromArgb(214, 122, 44) : Color.FromArgb(16, 168, 158));
        }

        private int vpnProbeGeneration = 0;

        private void ApplyLinkCards(PhoneLink link)
        {
            if (link == null)
            {
                linkCard.Set("手机共享", "未连接", "插上手机并打开 USB 共享", false, Color.FromArgb(150, 160, 178));
            }
            else
            {
                string hint = link.Name + " · " + link.Gateway;
                linkCard.Set("手机共享", "已连接", hint, true, Color.FromArgb(16, 168, 158));
            }
            UpdateVpnCard(link);
        }

        private void UpdateVpnCard(PhoneLink link)
        {
            if (link == null)
            {
                vpnCard.Set("手机 VPN", "未连接", "插上手机并打开 USB 共享", false, Color.FromArgb(150, 160, 178));
                return;
            }
            int generation = ++vpnProbeGeneration;
            string gateway = link.Gateway;
            vpnCard.Set("手机 VPN", "检测中", "正在测试手机代理端口 " + gateway + ":10808", false, Color.FromArgb(150, 160, 178));
            Task.Run(delegate
            {
                bool reachable = TestProxyPort(gateway, 10808);
                try
                {
                    if (!IsHandleCreated || generation != vpnProbeGeneration) { return; }
                    BeginInvoke((MethodInvoker)delegate
                    {
                        if (generation != vpnProbeGeneration) { return; }
                        if (reachable)
                        {
                            vpnCard.Set("手机 VPN", "已连接", "手机代理端口可达（" + gateway + ":10808）", true, Color.FromArgb(16, 168, 158));
                        }
                        else
                        {
                            vpnCard.Set("手机 VPN", "未连通", "手机 VPN 未连上，或没开「允许局域网连接」", false, Color.FromArgb(214, 122, 44));
                        }
                    });
                }
                catch { }
            });
        }

        private static bool TestProxyPort(string host, int port)
        {
            try
            {
                using (TcpClient client = new TcpClient())
                {
                    IAsyncResult result = client.BeginConnect(host, port, null, null);
                    if (!result.AsyncWaitHandle.WaitOne(1500)) { return false; }
                    client.EndConnect(result);
                    return true;
                }
            }
            catch { return false; }
        }
        private void WireCards()
        {
            taskCard.CardClicked += delegate { ShowTaskDetail(); };
            linkCard.CardClicked += delegate { ShowLinkDetail(); };
            proxyCard.CardClicked += delegate { ToggleProxy(); };
            vpnCard.CardClicked += delegate { ShowVpnDetail(); };
            killSwitchCard.CardClicked += delegate { ToggleKillSwitch(); };
            firewallCard.CardClicked += delegate { ToggleFirewall(); };
            pauseCard.CardClicked += delegate { ShowPauseDetail(); };
        }

        private string StatusText(string key)
        {
            object value;
            if (lastStatus.TryGetValue(key, out value) && value != null) { return Convert.ToString(value); }
            return string.Empty;
        }

        private bool StatusBool(string key)
        {
            string text = StatusText(key);
            if (text == "1") { return true; }
            bool parsed;
            if (bool.TryParse(text, out parsed)) { return parsed; }
            return false;
        }

        private void ShowTaskDetail()
        {
            if (busy) { return; }
            string state = StatusText("TaskState");
            StringBuilder sb = new StringBuilder();
            sb.AppendLine("任务名：VpnTether");
            sb.AppendLine("当前状态：" + (state.Length == 0 ? "未知" : state));
            sb.AppendLine("启动方式：当前用户登录时自动启动（无需管理员权限）");
            sb.AppendLine("脚本目录：" + baseDirectory);
            sb.AppendLine();
            sb.AppendLine("点「确定」重新安装并启动后台任务（修复自启），点「取消」什么也不做。");
            DialogResult answer = MessageBox.Show(this, sb.ToString(), "VpnTether · 后台任务", MessageBoxButtons.OKCancel, MessageBoxIcon.Information);
            if (answer == DialogResult.OK) { RunAction("Install", true); }
        }

        private void ShowLinkDetail()
        {
            if (busy) { return; }
            PhoneLink link = FindPhoneLink();
            StringBuilder sb = new StringBuilder();
            if (link == null)
            {
                sb.AppendLine("状态：未连接");
                sb.AppendLine();
                sb.AppendLine("电脑侧没有检测到手机 USB 共享网卡。");
                sb.AppendLine("请在手机上打开「USB 共享网络」（关键词「USB 共享」），再点「立即连接」。");
            }
            else
            {
                sb.AppendLine("状态：已连接");
                sb.AppendLine("网卡：" + link.Name);
                sb.AppendLine("网关（手机代理所在）：" + link.Gateway);
                sb.AppendLine("本机地址：" + (string.IsNullOrEmpty(link.Address) ? "(无)" : link.Address));
                sb.AppendLine();
                sb.AppendLine("这个开关由你在手机上控制 —— 程序不会去操作手机。");
            }
            MessageBox.Show(this, sb.ToString(), "VpnTether · 手机共享", MessageBoxButtons.OK, MessageBoxIcon.Information);
        }

        private async void ShowVpnDetail()
        {
            if (busy) { return; }
            PhoneLink link = FindPhoneLink();
            if (link == null)
            {
                MessageBox.Show(this, "当前没有手机 USB 共享网卡，无法检测手机 VPN。", "VpnTether · 手机 VPN", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            bool reachable = await Task.Run(delegate { return TestProxyPort(link.Gateway, 10808); });
            StringBuilder sb = new StringBuilder();
            sb.AppendLine("手机代理：" + link.Gateway + ":10808");
            sb.AppendLine("探测结果：" + (reachable ? "可达 —— 手机上的 VPN 正常" : "不可达 —— 手机 VPN 可能没连上"));
            sb.AppendLine();
            sb.AppendLine("手机侧请确认：V2VPN 已连接，并勾选「允许局域网连接 / Allow LAN」。");
            sb.AppendLine("若手机 VPN 明明是连着的却探测不到，多半是没勾「允许局域网连接」。");
            MessageBox.Show(this, sb.ToString(), "VpnTether · 手机 VPN", MessageBoxButtons.OK, reachable ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
        }

        private async void ToggleProxy()
        {
            if (busy) { return; }
            bool on = StatusText("ProxyEnable") == "1";
            if (!on)
            {
                await RunActionCore("Once", string.Empty, "安全连接", true, ExpectProxyOn);
                return;
            }
            DialogResult answer = MessageBox.Show(this,
                "系统代理当前已接管（电脑走手机 VPN 上网）。" + Environment.NewLine + Environment.NewLine
                + "点「确定」恢复成安装前的原始网络配置并暂停自动接管。" + Environment.NewLine
                + "注意：这一步会一并关闭内核级「仅VPN出站」防火墙（会弹 UAC，需要点「是」），" + Environment.NewLine
                + "否则电脑仍然无法直连上网。整体约需 10–40 秒。" + Environment.NewLine + Environment.NewLine
                + "点「取消」保持现状。",
                "VpnTether · 系统代理", MessageBoxButtons.OKCancel, MessageBoxIcon.Question);
            if (answer == DialogResult.OK) { await RunActionCore("Restore", string.Empty, "恢复网络", true, ExpectProxyOff); }
        }

        private async void ToggleKillSwitch()
        {
            if (busy) { return; }
            string state = StatusText("KillSwitch");
            bool on = state.Length > 0 && !state.Contains("未启用");
            if (!on)
            {
                await RunActionCore("KillSwitch", string.Empty, "开启防断网", true, ExpectKillSwitchOn);
                return;
            }
            DialogResult answer = MessageBox.Show(this,
                "防断网当前是「已就绪」：手机 VPN 一断，系统代理就指向黑洞地址，走代理的应用立刻连不上。" + Environment.NewLine + Environment.NewLine
                + "点「确定」关闭它（会持久保存，重启后仍然关闭；约 1 秒生效，不用重装后台任务）；点「取消」保持现状。",
                "VpnTether · 防断网", MessageBoxButtons.OKCancel, MessageBoxIcon.Question);
            if (answer == DialogResult.OK) { await RunActionCore("KillSwitch", "-NoKillSwitch", "关闭防断网", true, ExpectKillSwitchOff); }
        }

        private async void ToggleFirewall()
        {
            if (busy) { return; }
            bool on = StatusText("FirewallMode") != "none";
            // 无手机时开启是零意义动作：在确认框和 UAC 之前直接拦截；关闭不受此限制。
            if (!on && FindPhoneLink() == null)
            {
                MessageBox.Show(this, "没有找到已开启 USB 网络共享的手机网卡。请先插好手机并打开 USB 网络共享；本次不会弹 UAC，也不会改防火墙。",
                    "VpnTether · 仅VPN出站", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            string message = on
                ? "点「确定」关闭内核级「仅VPN出站」防火墙（会弹 UAC，需要点「是」）。" + Environment.NewLine + Environment.NewLine
                  + "关闭后电脑恢复直连上网，手机 VPN 断掉时不再被内核拦截。"
                : "点「确定」开启严格「仅VPN出站」（会弹 UAC，需要点「是」）。" + Environment.NewLine + Environment.NewLine
                  + "严格模式只允许手机代理、手机 DNS 和 DHCP；不走系统代理的程序（含部分远程控制软件）会暂停联网。恢复网络需手动点击。";
            DialogResult answer = MessageBox.Show(this, message, "VpnTether · 仅VPN出站", MessageBoxButtons.OKCancel, MessageBoxIcon.Question);
            if (answer != DialogResult.OK) { return; }
            await RunFirewall(on ? "Disable" : "Enable");
        }

        private async Task RunFirewall(string mode)
        {
            string tool = Path.Combine(baseDirectory, @"tools\OnlyVpnFirewall.ps1");
            if (!File.Exists(tool))
            {
                MessageBox.Show(this, "没有找到防火墙工具：" + Environment.NewLine + tool, "VpnTether", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            SetBusy(true, mode == "Enable" ? "正在开启仅VPN出站（UAC 通过后还需约 25–60 秒，请稍候）……" : "正在关闭仅VPN出站（UAC 通过后还需约 15–40 秒）……");
            try
            {
                DateTime started = DateTime.Now;
                int exitCode = await Task.Run(delegate { return RunElevated(tool, mode); });
                string detail = "（没有读到结果文件）";
                string resultFile = Path.Combine(baseDirectory, @"data\onlyvpn-fw-result.txt");
                try
                {
                    if (File.Exists(resultFile) && File.GetLastWriteTime(resultFile) >= started.AddSeconds(-1))
                    {
                        detail = File.ReadAllText(resultFile, Encoding.UTF8).Trim();
                        if (detail.IndexOf("NOPHONE", StringComparison.OrdinalIgnoreCase) >= 0)
                        {
                            detail = "手机 USB 共享在操作过程中断开；本次未确认开启，请重新插好手机后再试。";
                        }
                    }
                } catch { }
                // 立刻重写状态快照（StatusJson 会现场读防火墙规则）——
                // 不刷新的话界面要等后台那 10 秒，用户会以为「开了却显示未开启」（2026-12-29 实测踩到）。
                // -SkipDrift：现场读规则（准），但跳过漂移检查（它要 5–15 秒）。
                try { await Task.Run<ScriptResult>(delegate { return ExecuteScript("StatusJson", "-SkipDrift"); }); } catch { }
                RefreshStatus(null);
                // 防火墙没有「返回码 0 就等于成功」这一说：必须确认规则真的落到位了才算数。
                bool confirmed = true;
                if (exitCode == 0)
                {
                    activityLabel.Text = "防火墙已执行，正在确认生效……";
                    confirmed = await WaitForStatusAsync(mode == "Enable" ? (Func<Dictionary<string, object>, bool>)ExpectFirewallOn : ExpectFirewallOff, 10000);
                    if (confirmed) { RefreshStatus("仅VPN出站状态已确认"); }
                }
                string body = (exitCode == 0 ? "操作完成。" + Environment.NewLine : "操作未成功（退出码 " + exitCode + "）。" + Environment.NewLine) + detail;
                if (!confirmed)
                {
                    body = body + Environment.NewLine + Environment.NewLine
                        + "注意：脚本已执行，但 10 秒内没能确认规则状态已经生效（卡片可能仍显示旧状态）。"
                        + Environment.NewLine + "请点「刷新状态」再看一次；若仍未变，请查看日志：data\\onlyvpn-firewall.log";
                }
                MessageBox.Show(this, body,
                    "VpnTether · 仅VPN出站", MessageBoxButtons.OK,
                    (exitCode == 0 && confirmed) ? MessageBoxIcon.Information : MessageBoxIcon.Warning);
            }
            catch (Exception ex)
            {
                activityLabel.Text = "仅VPN出站操作失败";
                MessageBox.Show(this, ex.Message, "VpnTether · 仅VPN出站失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            finally { SetBusy(false, activityLabel.Text); }
        }

        private static int RunElevated(string tool, string mode)
        {
            string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
            string arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + tool + "\" -Mode " + mode;
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = ps;
            psi.Arguments = arguments;
            psi.Verb = "runas";
            psi.UseShellExecute = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            using (Process process = Process.Start(psi))
            {
                process.WaitForExit();
                return process.ExitCode;
            }
        }

        private void ShowPauseDetail()
        {
            if (busy) { return; }
            if (!StatusBool("Paused"))
            {
                MessageBox.Show(this,
                    "自动接管当前正常，没有暂停。" + Environment.NewLine + Environment.NewLine
                    + "暂停只由「恢复网络」产生：恢复原网络后，拔插手机都不会再自动接管。" + Environment.NewLine
                    + "想重新接管点「立即连接」，想恢复原网络点「恢复网络」。",
                    "VpnTether · 暂停标记", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            DialogResult answer = MessageBox.Show(this,
                "自动接管当前处于暂停（你之前手动恢复过原网络）。" + Environment.NewLine + Environment.NewLine
                + "点「确定」立即接管并解除暂停；点「取消」保持暂停。",
                "VpnTether · 暂停标记", MessageBoxButtons.OKCancel, MessageBoxIcon.Question);
            if (answer == DialogResult.OK) { RunAction("Once", true); }
        }

        private async Task RunAction(string action, bool showResult)
        {
            await RunActionCore(action, string.Empty, GetActionName(action), showResult, null);
        }

        // expect：可选的「生效判据」。传了就必须在超时内真正达成才算完成；
        // 没达成就如实告诉用户「没确认生效」，绝不假装成功（2026-12-29）。
        private async Task RunActionCore(string action, string extraArgs, string actionName, bool showResult,
            Func<Dictionary<string, object>, bool> expect)
        {
            if (busy) { return; }
            DateTime started = DateTime.Now;
            SetBusy(true, actionName + "……");
            try
            {
                ScriptResult result = await Task.Run<ScriptResult>(delegate { return ExecuteScript(action, extraArgs); });
                string output = CombineOutput(result);
                bool domesticExit = action == "Once" && output.IndexOf("DOMESTIC_IP", StringComparison.OrdinalIgnoreCase) >= 0;
                // 状态刷新：脚本在动作结束时会自己写一份新鲜快照（Write-FreshStatus），
                // 所以这里先看 status.json 是不是刚更新过 —— 是就直接读文件（<1 毫秒）；
                // 只有文件没更新（老脚本 / 动作中途失败）才再起一个进程跑 StatusJson。
                // 这一步省掉一个 powershell 进程 = 每次操作少约 3.1 秒。
                bool statusFresh = false;
                try
                {
                    string statusFile = Path.Combine(resolvedDirectory, @"data/status.json");
                    // 后台监控每轮（约 1 秒）都会重写 status.json，文件时间戳就是「状态新不新鲜」的判据。
                    // 阈值给 10 秒：偶尔后台在跑慢检查（漂移检查 5–15 秒）时也不至于误判过期。
                    statusFresh = File.Exists(statusFile) && File.GetLastWriteTime(statusFile) >= started.AddSeconds(-10);
                }
                catch { }
                if (!statusFresh)
                {
                    try { await Task.Run<ScriptResult>(delegate { return ExecuteScript("StatusJson", string.Empty); }); } catch { }
                }
                RefreshStatus(domesticExit ? "检测到国内出口，已恢复正常上网" : (result.ExitCode == 0 ? actionName + "完成" : actionName + "失败，请查看日志"));

                bool confirmed = true;
                if (expect != null && result.ExitCode == 0 && !domesticExit)
                {
                    activityLabel.Text = actionName + "已执行，正在确认生效……";
                    confirmed = await WaitForStatusAsync(expect, 10000);
                    if (confirmed) { RefreshStatus(actionName + "已生效"); }
                }

                if (showResult)
                {
                    string body = string.IsNullOrWhiteSpace(output) ? actionName + "完成。" : output;
                    if (!confirmed)
                    {
                        body = body + Environment.NewLine + Environment.NewLine
                            + "注意：操作已执行，但 10 秒内没能确认状态已经生效（卡片可能仍显示旧状态）。"
                            + Environment.NewLine + "请点「刷新状态」再看一次；若仍未变，请查看日志：data\\bridge.log";
                    }
                    MessageBox.Show(this, body,
                        "VpnTether · " + actionName, MessageBoxButtons.OK,
                        domesticExit ? MessageBoxIcon.Warning : ((result.ExitCode == 0 && confirmed) ? MessageBoxIcon.Information : MessageBoxIcon.Warning));
                }
            }
            catch (Exception ex)
            {
                activityLabel.Text = actionName + "失败";
                MessageBox.Show(this, ex.Message, "VpnTether · " + actionName + "失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
            finally
            {
                SetBusy(false, activityLabel.Text);
            }
        }

        // 等待状态真正生效：只读 status.json（<1 毫秒），每 250 毫秒看一次，最多 timeoutMs。
        // 这解决「后台进程还在慢慢生效」时卡片停在旧状态的问题；
        // 超时只返回 false —— 如实报告，不假装成功。
        private async Task<bool> WaitForStatusAsync(Func<Dictionary<string, object>, bool> predicate, int timeoutMs)
        {
            DateTime deadline = DateTime.Now.AddMilliseconds(timeoutMs);
            while (true)
            {
                Dictionary<string, object> map = ReadStatusMap();
                if (map != null && predicate(map)) { return true; }
                if (DateTime.Now >= deadline) { return false; }
                await Task.Delay(250);
            }
        }

        // —— 生效判据（2026-12-29）：每张卡片都要有明确的「什么算生效」，不能只看操作返回码 ——
        private static bool ExpectProxyOn(Dictionary<string, object> map) { return Field(map, "ProxyEnable") == "1" && Field(map, "FirewallStrictReady") == "True"; }
        private static bool ExpectProxyOff(Dictionary<string, object> map) { return Field(map, "ProxyEnable") != "1"; }
        private static bool ExpectTaskRunning(Dictionary<string, object> map) { return Field(map, "TaskState").IndexOf("Running", StringComparison.OrdinalIgnoreCase) >= 0; }
        private static bool ExpectKillSwitchOn(Dictionary<string, object> map) { return !Field(map, "KillSwitch").Contains("未启用"); }
        private static bool ExpectKillSwitchOff(Dictionary<string, object> map) { return Field(map, "KillSwitch").Contains("未启用"); }
        private static bool ExpectFirewallOn(Dictionary<string, object> map) { return Field(map, "FirewallMode") == "strict" && Field(map, "FirewallStrictReady") == "True"; }
        private static bool ExpectFirewallOff(Dictionary<string, object> map) { return Field(map, "FirewallMode") == "none"; }

        private static string GetActionName(string action)
        {
            switch (action)
            {
                case "Once": return "安全连接";
                case "Tether": return "检测手机 USB 共享";
                case "Restore": return "一键恢复网络";
                case "Install": return "修复自动共享";
                default: return "刷新状态";
            }
        }

        // 状态来源：脚本写出的 data\status.json（唯一真值），GUI 只读文件。
        // 为什么不用脚本 -Action StatusJson：实测每次新起一个 powershell 进程要 3.1 秒，界面会明显卡。
        private Dictionary<string, object> ReadStatusMap()
        {
            string statusFile = Path.Combine(resolvedDirectory, @"data/status.json");
            if (!File.Exists(statusFile)) { return null; }
            try
            {
                string raw = File.ReadAllText(statusFile, Encoding.UTF8);
                JavaScriptSerializer serializer = new JavaScriptSerializer();
                return serializer.Deserialize<Dictionary<string, object>>(raw);
            }
            catch { return null; }
        }

        private static string Field(Dictionary<string, object> map, string key)
        {
            object value;
            if (map.TryGetValue(key, out value) && value != null) { return Convert.ToString(value); }
            return "";
        }

        private static bool FieldIsTrue(Dictionary<string, object> map, string key)
        {
            return string.Equals(Field(map, key), "True", StringComparison.OrdinalIgnoreCase);
        }

        internal static string BuildStatus()
        {
            Dictionary<string, object> map = null;
            string statusFile = Path.Combine(resolvedDirectory, @"data/status.json");
            if (File.Exists(statusFile))
            {
                try
                {
                    string raw = File.ReadAllText(statusFile, Encoding.UTF8);
                    JavaScriptSerializer serializer = new JavaScriptSerializer();
                    map = serializer.Deserialize<Dictionary<string, object>>(raw);
                }
                catch { map = null; }
            }
            if (map == null)
            {
                StringBuilder fallback = new StringBuilder();
                fallback.AppendLine("后台任务：" + GetTaskState());
                PhoneLink link = FindPhoneLink();
                fallback.AppendLine("手机 USB 共享：" + (link != null ? "已连接" : "未连接"));
                if (link != null)
                {
                    fallback.AppendLine("手机网卡：" + link.Name);
                    fallback.AppendLine("手机地址：" + link.Gateway);
                }
                int proxyEnable = 0;
                string proxyServer = null;
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(RegistryPath))
                {
                    if (key != null)
                    {
                        object enable = key.GetValue("ProxyEnable");
                        if (enable != null) { proxyEnable = Convert.ToInt32(enable); }
                        object server = key.GetValue("ProxyServer");
                        if (server != null) { proxyServer = Convert.ToString(server); }
                    }
                }
                fallback.AppendLine("系统代理已开启：" + (proxyEnable == 1 ? "是" : "否"));
                fallback.AppendLine("当前代理：" + (string.IsNullOrEmpty(proxyServer) ? "无" : proxyServer));
                return fallback.ToString().TrimEnd();
            }

            StringBuilder text = new StringBuilder();
            text.AppendLine("后台任务：" + Field(map, "TaskState"));
            bool linkPresent = FieldIsTrue(map, "LinkPresent");
            text.AppendLine("手机 USB 共享：" + (linkPresent ? "已连接" : "未连接"));
            if (linkPresent)
            {
                text.AppendLine("手机网卡：" + Field(map, "InterfaceAlias"));
                text.AppendLine("手机地址：" + Field(map, "Gateway"));
            }
            text.AppendLine("系统代理已开启：" + (Field(map, "ProxyEnable") == "1" ? "是" : "否"));
            text.AppendLine("当前代理：" + (string.IsNullOrEmpty(Field(map, "ProxyServer")) ? "无" : Field(map, "ProxyServer")));
            text.AppendLine("防断网状态：" + Field(map, "KillSwitch"));
            text.AppendLine("仅VPN出站防火墙：" + Field(map, "FirewallText"));
            text.AppendLine("暂停标记：" + (FieldIsTrue(map, "Paused") ? "有（用户手动恢复过，自动接管已持久暂停）" : "无（自动接管未被暂停）"));
            text.AppendLine("原始配置备份：" + (FieldIsTrue(map, "BackupPresent") ? "已保存" : "未保存"));
            return text.ToString().TrimEnd();
        }

        /// <summary>
        /// 解析「程序真实安装目录」。
        /// 2026-12-29：用户经常把桌面程序拖到桌面等别处 —— 那时 exe 旁边没有 VpnTether.ps1，
        /// 直接跑会报「请把桌面程序与脚本放在同一个文件夹里」。这里按可靠性依次找：
        ///   ① exe 同目录（正常情况）；
        ///   ② 计划任务 VpnTether 的 Action 里 -File &lt;脚本路径&gt;（装过后一定存在）；
        ///   ③ 注册表 HKCU\Software\VpnTether\InstallPath（安装/建快捷方式时写入）。
        /// 只要找到一个有效目录，程序在哪儿都能正常工作。
        /// </summary>
        private static string ResolveProgramDirectory()
        {
            string own = AppDomain.CurrentDomain.BaseDirectory;
            try
            {
                if (File.Exists(Path.Combine(own, ScriptFileName))) { return own; }
            }
            catch { }

            string fromTask = FindScriptPathFromTask();
            if (!string.IsNullOrEmpty(fromTask))
            {
                try
                {
                    if (File.Exists(fromTask)) { return Path.GetDirectoryName(fromTask); }
                }
                catch { }
            }

            try
            {
                using (RegistryKey key = Registry.CurrentUser.OpenSubKey(@"Software\VpnTether"))
                {
                    if (key != null)
                    {
                        string path = key.GetValue("InstallPath") as string;
                        if (!string.IsNullOrEmpty(path) && File.Exists(Path.Combine(path, ScriptFileName))) { return path; }
                    }
                }
            }
            catch { }

            return own;
        }

        private static string FindScriptPathFromTask()
        {
            object service = null;
            object folder = null;
            object task = null;
            try
            {
                Type type = Type.GetTypeFromProgID("Schedule.Service");
                if (type == null) { return null; }
                service = Activator.CreateInstance(type);
                dynamic svc = service;
                svc.Connect();
                folder = svc.GetFolder("\\");
                dynamic root = folder;
                task = root.GetTask(TaskName);
                dynamic item = task;
                dynamic actions = item.Definition.Actions;
                int count = Convert.ToInt32(actions.Count);
                for (int i = 1; i <= count; i++)
                {
                    dynamic action = actions.Item(i);
                    string arguments = action.Arguments as string;
                    if (string.IsNullOrEmpty(arguments)) { continue; }
                    int index = arguments.IndexOf("-File ", StringComparison.OrdinalIgnoreCase);
                    if (index < 0) { continue; }
                    string tail = arguments.Substring(index + 6).Trim();
                    if (tail.StartsWith("\""))
                    {
                        int end = tail.IndexOf('"', 1);
                        if (end > 0) { return tail.Substring(1, end - 1); }
                    }
                    else
                    {
                        int space = tail.IndexOf(' ');
                        return (space > 0) ? tail.Substring(0, space) : tail;
                    }
                }
            }
            catch { }
            finally
            {
                ReleaseComObject(task);
                ReleaseComObject(folder);
                ReleaseComObject(service);
            }
            return null;
        }
        private static string GetTaskState()
        {
            object service = null;
            object folder = null;
            object task = null;
            try
            {
                Type type = Type.GetTypeFromProgID("Schedule.Service");
                if (type == null) { return "未知"; }
                service = Activator.CreateInstance(type);
                dynamic svc = service;
                svc.Connect();
                folder = svc.GetFolder("\\");
                dynamic root = folder;
                task = root.GetTask(TaskName);
                dynamic item = task;
                int state = (int)item.State;
                switch (state)
                {
                    case 1: return "已禁用";
                    case 2: return "排队中";
                    case 3: return "Ready（等待接入）";
                    case 4: return "Running（监控中）";
                    default: return "未知";
                }
            }
            catch (COMException) { return "未安装"; }
            catch (FileNotFoundException) { return "未安装"; }
            catch (Exception) { return "未知"; }
            finally
            {
                ReleaseComObject(task);
                ReleaseComObject(folder);
                ReleaseComObject(service);
            }
        }

        private static void ReleaseComObject(object target)
        {
            if (target != null && Marshal.IsComObject(target))
            {
                try { Marshal.ReleaseComObject(target); } catch { }
            }
        }

        private static PhoneLink FindPhoneLink()
        {
            try
            {
                foreach (NetworkInterface adapter in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (adapter.OperationalStatus != OperationalStatus.Up) { continue; }
                    string description = adapter.Description ?? string.Empty;
                    bool isUsbTethering = description.IndexOf("Remote NDIS", StringComparison.OrdinalIgnoreCase) >= 0
                        || description.IndexOf("RNDIS", StringComparison.OrdinalIgnoreCase) >= 0
                        || (description.IndexOf("USB", StringComparison.OrdinalIgnoreCase) >= 0
                            && (description.IndexOf("Network", StringComparison.OrdinalIgnoreCase) >= 0
                                || description.IndexOf("Ethernet", StringComparison.OrdinalIgnoreCase) >= 0));
                    if (!isUsbTethering) { continue; }

                    IPInterfaceProperties properties = adapter.GetIPProperties();
                    string gateway = null;
                    foreach (GatewayIPAddressInformation item in properties.GatewayAddresses)
                    {
                        if (item.Address.AddressFamily == AddressFamily.InterNetwork)
                        {
                            gateway = item.Address.ToString();
                            break;
                        }
                    }
                    if (string.IsNullOrEmpty(gateway) || gateway == "0.0.0.0") { continue; }

                    string address = string.Empty;
                    foreach (UnicastIPAddressInformation item in properties.UnicastAddresses)
                    {
                        if (item.Address.AddressFamily == AddressFamily.InterNetwork)
                        {
                            address = item.Address.ToString();
                            break;
                        }
                    }

                    return new PhoneLink { Name = adapter.Name, Gateway = gateway, Address = address };
                }
            }
            catch { }
            return null;
        }

        private ScriptResult ExecuteScript(string action)
        {
            return ExecuteScript(action, string.Empty);
        }

        private ScriptResult ExecuteScript(string action, string extraArgs)
        {
            string scriptPath = Path.Combine(baseDirectory, ScriptFileName);
            if (!File.Exists(scriptPath))
            {
                throw new FileNotFoundException(
                    "没有找到 " + ScriptFileName + "（当前程序目录：" + baseDirectory + "）。" + Environment.NewLine
                    + "如果你把桌面程序挪到了别处：请把整个 VpnTether 文件夹一起挪过去，"
                    + "或重新运行「VpnTether-桌面快捷方式.cmd」重建桌面快捷方式。", scriptPath);
            }

            string escapedPath = scriptPath.Replace("'", "''");
            string command = "$ProgressPreference='SilentlyContinue'; [Console]::OutputEncoding=[System.Text.Encoding]::UTF8; & '"
                + escapedPath + "' -Action " + action;
            if (!string.IsNullOrEmpty(extraArgs)) { command += " " + extraArgs; }
            string encodedCommand = Convert.ToBase64String(Encoding.Unicode.GetBytes(command));

            ProcessStartInfo start = new ProcessStartInfo();
            start.FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "WindowsPowerShell\\v1.0\\powershell.exe");
            start.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + encodedCommand;
            start.WorkingDirectory = baseDirectory;
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            start.StandardOutputEncoding = Encoding.UTF8;
            start.StandardErrorEncoding = Encoding.UTF8;

            using (Process process = new Process())
            {
                process.StartInfo = start;
                process.Start();
                Task<string> standardOutput = process.StandardOutput.ReadToEndAsync();
                Task<string> standardError = process.StandardError.ReadToEndAsync();
                process.WaitForExit();
                Task.WaitAll(standardOutput, standardError);
                return new ScriptResult
                {
                    ExitCode = process.ExitCode,
                    StandardOutput = standardOutput.Result,
                    StandardError = standardError.Result
                };
            }
        }

        private static string CombineOutput(ScriptResult result)
        {
            StringBuilder text = new StringBuilder();
            if (!string.IsNullOrWhiteSpace(result.StandardOutput)) { text.Append(result.StandardOutput.Trim()); }
            if (!string.IsNullOrWhiteSpace(result.StandardError))
            {
                if (text.Length > 0) { text.AppendLine(); text.AppendLine(); }
                text.Append(result.StandardError.Trim());
            }
            return text.ToString();
        }

        private void OpenLog()
        {
            string logPath = Path.Combine(baseDirectory, @"data\\bridge.log");
            if (!File.Exists(logPath))
            {
                MessageBox.Show(this, "日志尚未生成。先执行一次连接或状态刷新。", "运行日志", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            Process.Start("notepad.exe", "\"" + logPath + "\"");
        }

        private void OpenFolder()
        {
            Process.Start("explorer.exe", "\"" + baseDirectory + "\"");
        }

        private sealed class PhoneLink
        {
            public string Name;
            public string Address;
            public string Gateway;
        }

        private sealed class ScriptResult
        {
            public int ExitCode;
            public string StandardOutput;
            public string StandardError;
        }
    }
}
