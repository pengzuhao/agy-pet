using AgyPet.Windows.Models;
using Drawing = System.Drawing;
using Drawing2D = System.Drawing.Drawing2D;
using Forms = System.Windows.Forms;

namespace AgyPet.Windows.Services;

public sealed class TrayIconManager : IDisposable
{
    private readonly Forms.NotifyIcon _notifyIcon;
    private readonly Forms.ContextMenuStrip _menu;
    private readonly Drawing.Icon _trayIcon;
    private readonly IntPtr _iconHandle;

    private bool _connected;
    private bool _petVisible = true;
    private bool _showcaseActive;
    private AppConfig _config = new();
    private List<PackManifest> _packs = new();
    private VoiceRuntimeStatus? _voiceRuntime;
    private TriageSnapshot _triage = TriageSnapshot.Empty();
    private string _voiceInputState = "idle"; // idle | recording | transcribing
    private bool _hotkeyRegistered;
    private string _hotkeyLabel = "Ctrl+Alt+Space";
    private bool _rebuildPending;

    public event Action? ShowOrFocusPetRequested;
    public event Action? TogglePetVisibilityRequested;
    public event Action<string>? OpenSettingsRequested;
    public event Action<string>? RuntimeModeRequested;
    public event Action? VoiceSetupRequested;
    public event Action? VoiceUninstallRequested;
    public event Action<string>? SwitchPackRequested;
    public event Action? ToggleShowcaseRequested;
    public event Action? ToggleVoiceInputRequested;
    public event Action<string, string>? TriageApprovalRequested;
    public event Action<string, string>? JumpToIdeRequested;
    public event Action? RefreshTriageRequested;
    public event Action? QuitRequested;

    public TrayIconManager()
    {
        (_trayIcon, _iconHandle) = CreateStarOrbIcon();
        _menu = new Forms.ContextMenuStrip();
        _notifyIcon = new Forms.NotifyIcon
        {
            Icon = _trayIcon,
            Text = "AGY-Pet 桌面伴侣",
            Visible = true,
            ContextMenuStrip = _menu
        };

        _notifyIcon.MouseClick += (_, e) =>
        {
            if (e.Button == Forms.MouseButtons.Left)
            {
                Dispatch(() => ShowOrFocusPetRequested?.Invoke());
            }
        };

        _notifyIcon.MouseDoubleClick += (_, e) =>
        {
            if (e.Button == Forms.MouseButtons.Left)
            {
                Dispatch(() => OpenSettingsRequested?.Invoke("general"));
            }
        };

        _menu.Opening += (_, _) => Dispatch(() => RefreshTriageRequested?.Invoke());
        _menu.Closed += (_, _) =>
        {
            if (_rebuildPending)
            {
                _rebuildPending = false;
                RebuildMenu();
            }
        };

        RebuildMenu();
    }

    public void UpdateState(
        bool connected,
        bool petVisible,
        bool showcaseActive,
        AppConfig config,
        List<PackManifest> packs,
        VoiceRuntimeStatus? voiceRuntime)
    {
        _connected = connected;
        _petVisible = petVisible;
        _showcaseActive = showcaseActive;
        _config = config;
        _packs = packs;
        _voiceRuntime = voiceRuntime;

        UpdateNotifyIconTooltip();
        RequestRebuildMenu();
    }

    public void UpdateTriage(TriageSnapshot? triage)
    {
        _triage = triage ?? TriageSnapshot.Empty();
        UpdateNotifyIconTooltip();
        RequestRebuildMenu();
    }

    public void UpdateVoiceInputState(string state, bool hotkeyRegistered, string hotkeyLabel = "Ctrl+Alt+Space")
    {
        _voiceInputState = string.IsNullOrWhiteSpace(state) ? "idle" : state.Trim().ToLowerInvariant();
        _hotkeyRegistered = hotkeyRegistered;
        _hotkeyLabel = string.IsNullOrWhiteSpace(hotkeyLabel) ? "Ctrl+Alt+Space" : hotkeyLabel;

        UpdateNotifyIconTooltip();
        RequestRebuildMenu();
    }

    private void UpdateNotifyIconTooltip()
    {
        var modeTag = RuntimeModeHelper.FormatShortLabel(_config.RuntimeMode);
        int needsCount = GetNeedsYouCount();
        string tooltip;
        if (string.Equals(_voiceInputState, "recording", StringComparison.OrdinalIgnoreCase))
        {
            tooltip = $"AGY-Pet · 正在录音 ({_hotkeyLabel} 结束)";
        }
        else if (needsCount > 0)
        {
            tooltip = $"AGY-Pet · Needs You ({needsCount}) · {modeTag}";
        }
        else
        {
            tooltip = $"AGY-Pet · {(_connected ? "已连接" : "离线")} · {modeTag}";
        }

        _notifyIcon.Text = tooltip.Length > 63 ? tooltip[..63] : tooltip;
    }

    private void RequestRebuildMenu()
    {
        if (_menu.Visible)
        {
            _rebuildPending = true;
            return;
        }
        _rebuildPending = false;
        RebuildMenu();
    }

    private int GetNeedsYouCount()
        => Math.Max(_triage.Counts.NeedsYou, _triage.NeedsYou.Count);

    public void ShowBalloon(string title, string message, Forms.ToolTipIcon icon = Forms.ToolTipIcon.Info)
    {
        try
        {
            _notifyIcon.ShowBalloonTip(3000, title, message, icon);
        }
        catch
        {
            // Non-fatal if shell notifications are disabled.
        }
    }

    private string NormalizedMode => RuntimeModeHelper.Normalize(_config.RuntimeMode);

    private bool IsVoiceInputDisabled =>
        RuntimeModeHelper.IsVoiceDisabledMode(_config.RuntimeMode) ||
        !_config.SttEnabled ||
        !_config.CompanionEnabled;

    private void RebuildMenu()
    {
        var oldItems = new Forms.ToolStripItem[_menu.Items.Count];
        _menu.Items.CopyTo(oldItems, 0);
        _menu.Items.Clear();
        foreach (var old in oldItems)
        {
            try { old.Dispose(); } catch { }
        }

        var activePack = _packs.FirstOrDefault(p => string.Equals(p.Id, _config.PackId, StringComparison.OrdinalIgnoreCase));
        var packLabel = activePack?.SelfName ?? activePack?.Name ?? _config.PackId;
        var statusText = _connected
            ? $"✦ AGY-Pet · 已连接 ({packLabel})"
            : "✦ AGY-Pet · 后台引擎未连接";

        var headerItem = new Forms.ToolStripMenuItem(statusText) { Enabled = false };
        _menu.Items.Add(headerItem);
        _menu.Items.Add(new Forms.ToolStripSeparator());

        // Global Push-to-Talk Voice Input toggle
        var voiceInputItem = BuildVoiceInputMenuItem();
        _menu.Items.Add(voiceInputItem);

        // Live Triage Queue ("Needs You (N)") submenu
        var triageMenu = BuildTriageMenuItem();
        _menu.Items.Add(triageMenu);

        _menu.Items.Add(new Forms.ToolStripSeparator());

        // Runtime mode submenu (eco / minimal / super / custom)
        var mode = NormalizedMode;
        var modeMenu = new Forms.ToolStripMenuItem(RuntimeModeHelper.FormatMenuTitle(mode));
        var superItem = new Forms.ToolStripMenuItem("🚀 超级模式（全功能 · 含语音）")
        {
            Checked = mode == "super"
        };
        superItem.Click += (_, _) => Dispatch(() => RuntimeModeRequested?.Invoke("super"));

        var minimalItem = new Forms.ToolStripMenuItem("🪶 极简模式（省资源 · 零语音进程）")
        {
            Checked = mode == "minimal"
        };
        minimalItem.Click += (_, _) => Dispatch(() => RuntimeModeRequested?.Invoke("minimal"));

        var ecoItem = new Forms.ToolStripMenuItem("🌿 极省模式（仅警报与审批 · 隐藏桌宠）")
        {
            Checked = mode == "eco"
        };
        ecoItem.Click += (_, _) => Dispatch(() => RuntimeModeRequested?.Invoke("eco"));

        modeMenu.DropDownItems.Add(superItem);
        modeMenu.DropDownItems.Add(minimalItem);
        modeMenu.DropDownItems.Add(ecoItem);
        if (mode == "custom")
        {
            modeMenu.DropDownItems.Add(new Forms.ToolStripSeparator());
            modeMenu.DropDownItems.Add(new Forms.ToolStripMenuItem("🎛️ 当前：自定义组合")
            {
                Checked = true,
                Enabled = false
            });
        }
        _menu.Items.Add(modeMenu);

        // Voice runtime management
        var voiceMenu = BuildVoiceRuntimeMenuItem();
        _menu.Items.Add(voiceMenu);

        // Switch pack submenu
        var packMenu = new Forms.ToolStripMenuItem("🎨 切换角色");
        if (_packs.Count == 0)
        {
            packMenu.DropDownItems.Add(new Forms.ToolStripMenuItem("（正在加载角色列表…）") { Enabled = false });
        }
        else
        {
            foreach (var pack in _packs)
            {
                var pid = pack.Id;
                var emoji = string.IsNullOrWhiteSpace(pack.Emoji) ? "✨" : pack.Emoji;
                var item = new Forms.ToolStripMenuItem($"{emoji} {pack.Name}")
                {
                    Checked = string.Equals(pid, _config.PackId, StringComparison.OrdinalIgnoreCase)
                };
                item.Click += (_, _) => Dispatch(() => SwitchPackRequested?.Invoke(pid));
                packMenu.DropDownItems.Add(item);
            }
        }
        packMenu.DropDownItems.Add(new Forms.ToolStripSeparator());
        var morePacksItem = new Forms.ToolStripMenuItem("更多角色与在线商城…");
        morePacksItem.Click += (_, _) => Dispatch(() => OpenSettingsRequested?.Invoke("packs"));
        packMenu.DropDownItems.Add(morePacksItem);
        _menu.Items.Add(packMenu);

        // Showcase toggle
        var showcaseItem = new Forms.ToolStripMenuItem(_showcaseActive ? "⏹️ 停止动作演示" : "🎭 演示全部表情动作");
        showcaseItem.Click += (_, _) => Dispatch(() => ToggleShowcaseRequested?.Invoke());
        _menu.Items.Add(showcaseItem);

        _menu.Items.Add(new Forms.ToolStripSeparator());

        // Settings & Agents
        var agentsItem = new Forms.ToolStripMenuItem("🤖 AI Agent 接入管理");
        agentsItem.Click += (_, _) => Dispatch(() => OpenSettingsRequested?.Invoke("agents"));
        _menu.Items.Add(agentsItem);

        var settingsItem = new Forms.ToolStripMenuItem("⚙️ 打开设置中心");
        settingsItem.Click += (_, _) => Dispatch(() => OpenSettingsRequested?.Invoke("general"));
        _menu.Items.Add(settingsItem);

        var toggleVisLabel = !_config.PetWindowEnabled
            ? "👁️ 开启并显示桌宠"
            : (_petVisible ? "👁️ 隐藏桌宠" : "👁️ 显示桌宠");
        var toggleVisItem = new Forms.ToolStripMenuItem(toggleVisLabel);
        toggleVisItem.Click += (_, _) => Dispatch(() => TogglePetVisibilityRequested?.Invoke());
        _menu.Items.Add(toggleVisItem);

        _menu.Items.Add(new Forms.ToolStripSeparator());

        var quitItem = new Forms.ToolStripMenuItem("退出 AGY-Pet");
        quitItem.Click += (_, _) => Dispatch(() => QuitRequested?.Invoke());
        _menu.Items.Add(quitItem);
    }

    private Forms.ToolStripMenuItem BuildVoiceRuntimeMenuItem()
    {
        var vr = _voiceRuntime;
        string title;
        if (vr == null)
        {
            title = "🎙️ 语音引擎：状态未知";
        }
        else if (string.Equals(vr.State, "installing", StringComparison.OrdinalIgnoreCase) ||
                 string.Equals(vr.State, "downloading", StringComparison.OrdinalIgnoreCase))
        {
            var rawPct = (vr.Progress > 0 && vr.Progress <= 1.0) ? vr.Progress * 100.0 : vr.Progress;
            var pct = Math.Clamp((int)Math.Round(rawPct), 0, 100);
            title = $"🎙️ 语音引擎：安装中 {pct}%";
        }
        else if (vr.Ready)
        {
            var backend = string.IsNullOrWhiteSpace(vr.PlatformBackend) ? "本地" : vr.PlatformBackend;
            title = $"🎙️ 语音引擎：已就绪 ({backend})";
        }
        else if (vr.Installed)
        {
            title = "🎙️ 语音引擎：已安装（待机）";
        }
        else
        {
            title = "🎙️ 语音引擎：未安装（点击安装）";
        }

        var voiceMenu = new Forms.ToolStripMenuItem(title);

        if (vr != null && !string.IsNullOrWhiteSpace(vr.Message))
        {
            voiceMenu.DropDownItems.Add(new Forms.ToolStripMenuItem(vr.Message) { Enabled = false });
        }
        if (vr != null && vr.DiskUsageMB > 0)
        {
            voiceMenu.DropDownItems.Add(new Forms.ToolStripMenuItem($"磁盘占用：约 {vr.DiskUsageMB:0.#} MB") { Enabled = false });
        }
        if (voiceMenu.DropDownItems.Count > 0)
        {
            voiceMenu.DropDownItems.Add(new Forms.ToolStripSeparator());
        }

        var setupLabel = (vr?.Installed == true) ? "↻ 检查/修复语音引擎" : "⬇️ 一键安装本地语音引擎";
        var setupItem = new Forms.ToolStripMenuItem(setupLabel);
        setupItem.Click += (_, _) => Dispatch(() => VoiceSetupRequested?.Invoke());
        voiceMenu.DropDownItems.Add(setupItem);

        if (vr?.Installed == true && !vr.UsingDevVenv)
        {
            var uninstallItem = new Forms.ToolStripMenuItem("🗑️ 卸载本地语音引擎释放空间");
            uninstallItem.Click += (_, _) => Dispatch(() => VoiceUninstallRequested?.Invoke());
            voiceMenu.DropDownItems.Add(uninstallItem);
        }

        return voiceMenu;
    }

    private Forms.ToolStripMenuItem BuildVoiceInputMenuItem()
    {
        string label;
        bool isChecked = false;
        bool enabled = true;

        if (string.Equals(_voiceInputState, "recording", StringComparison.OrdinalIgnoreCase))
        {
            label = $"🔴 Stop Voice Input ({_hotkeyLabel})";
            isChecked = true;
        }
        else if (string.Equals(_voiceInputState, "transcribing", StringComparison.OrdinalIgnoreCase))
        {
            label = "⏳ Transcribing...";
            enabled = false;
        }
        else if (IsVoiceInputDisabled)
        {
            label = $"🔇 Voice Input（{RuntimeModeHelper.FormatShortLabel(_config.RuntimeMode)}已关闭语音）";
        }
        else
        {
            label = _hotkeyRegistered
                ? $"🎙️ Voice Input ({_hotkeyLabel})"
                : $"🎙️ Voice Input ({_hotkeyLabel} · 热键未注册)";
        }

        var item = new Forms.ToolStripMenuItem(label)
        {
            Checked = isChecked,
            Enabled = enabled
        };
        item.Click += (_, _) => Dispatch(() => ToggleVoiceInputRequested?.Invoke());
        return item;
    }

    private Forms.ToolStripMenuItem BuildTriageMenuItem()
    {
        int needsCount = GetNeedsYouCount();
        int erroredCount = Math.Max(_triage.Counts.Errored, _triage.Errored.Count);
        int workingCount = Math.Max(_triage.Counts.Working, _triage.Working.Count);

        string title;
        if (needsCount > 0)
        {
            title = $"🛡️ Needs You ({needsCount})";
        }
        else if (erroredCount > 0)
        {
            title = $"⚠️ Needs You (0 · {erroredCount} 异常)";
        }
        else if (workingCount > 0)
        {
            title = $"🛡️ Needs You (0 · {workingCount} 运行中)";
        }
        else
        {
            title = "🛡️ Needs You (0)";
        }

        var triageMenu = new Forms.ToolStripMenuItem(title);

        if (_triage.NeedsYou.Count == 0)
        {
            triageMenu.DropDownItems.Add(new Forms.ToolStripMenuItem("✓ 暂无待审批项目") { Enabled = false });
        }
        else
        {
            foreach (var item in _triage.NeedsYou)
            {
                var agentLabel = ResolveAgentDisplay(item);
                var body = ResolveTriageSummary(item, "等待审批");
                var ageTag = item.AgeSec > 0 ? $" · {FormatAge(item.AgeSec)}" : string.Empty;
                var entryMenu = new Forms.ToolStripMenuItem($"🛡️ [{agentLabel}] {TruncateText(body, 42)}{ageTag}");

                var reqId = item.RequestId;
                var agent = !string.IsNullOrWhiteSpace(item.Agent) ? item.Agent : item.AgentName;
                var workspace = item.Workspace;

                if (item.CanApprove && !string.IsNullOrWhiteSpace(reqId))
                {
                    var allowItem = new Forms.ToolStripMenuItem("✅ Allow");
                    allowItem.Click += (_, _) => Dispatch(() => TriageApprovalRequested?.Invoke(reqId, "allow"));
                    entryMenu.DropDownItems.Add(allowItem);

                    var denyItem = new Forms.ToolStripMenuItem("❌ Deny");
                    denyItem.Click += (_, _) => Dispatch(() => TriageApprovalRequested?.Invoke(reqId, "deny"));
                    entryMenu.DropDownItems.Add(denyItem);

                    entryMenu.DropDownItems.Add(new Forms.ToolStripSeparator());
                }

                var jumpItem = new Forms.ToolStripMenuItem("↗️ Jump to IDE");
                jumpItem.Click += (_, _) => Dispatch(() => JumpToIdeRequested?.Invoke(agent, workspace));
                entryMenu.DropDownItems.Add(jumpItem);

                if (!string.IsNullOrWhiteSpace(workspace))
                {
                    entryMenu.DropDownItems.Add(new Forms.ToolStripMenuItem($"📁 {TruncateText(workspace, 46)}") { Enabled = false });
                }

                triageMenu.DropDownItems.Add(entryMenu);
            }
        }

        if (_triage.Errored.Count > 0)
        {
            triageMenu.DropDownItems.Add(new Forms.ToolStripSeparator());
            triageMenu.DropDownItems.Add(new Forms.ToolStripMenuItem($"⚠️ Errored ({_triage.Errored.Count})") { Enabled = false });
            foreach (var item in _triage.Errored.Take(6))
            {
                var agentLabel = ResolveAgentDisplay(item);
                var body = ResolveTriageSummary(item, "任务异常");
                var agent = !string.IsNullOrWhiteSpace(item.Agent) ? item.Agent : item.AgentName;
                var workspace = item.Workspace;
                var errItem = new Forms.ToolStripMenuItem($"⚠️ [{agentLabel}] {TruncateText(body, 38)} · Jump to IDE");
                errItem.Click += (_, _) => Dispatch(() => JumpToIdeRequested?.Invoke(agent, workspace));
                triageMenu.DropDownItems.Add(errItem);
            }
        }

        if (_triage.Working.Count > 0)
        {
            triageMenu.DropDownItems.Add(new Forms.ToolStripSeparator());
            triageMenu.DropDownItems.Add(new Forms.ToolStripMenuItem($"⚡ Working ({_triage.Working.Count})") { Enabled = false });
            foreach (var item in _triage.Working.Take(6))
            {
                var agentLabel = ResolveAgentDisplay(item);
                var body = ResolveTriageSummary(item, "运行中");
                var agent = !string.IsNullOrWhiteSpace(item.Agent) ? item.Agent : item.AgentName;
                var workspace = item.Workspace;
                var workItem = new Forms.ToolStripMenuItem($"⚡ [{agentLabel}] {TruncateText(body, 38)} · Jump to IDE");
                workItem.Click += (_, _) => Dispatch(() => JumpToIdeRequested?.Invoke(agent, workspace));
                triageMenu.DropDownItems.Add(workItem);
            }
        }

        triageMenu.DropDownItems.Add(new Forms.ToolStripSeparator());
        var refreshItem = new Forms.ToolStripMenuItem("↻ Refresh Queue");
        refreshItem.Click += (_, _) => Dispatch(() => RefreshTriageRequested?.Invoke());
        triageMenu.DropDownItems.Add(refreshItem);

        return triageMenu;
    }

    private static string ResolveAgentDisplay(TriageItem item)
    {
        if (!string.IsNullOrWhiteSpace(item.AgentName)) return item.AgentName.Trim();
        if (!string.IsNullOrWhiteSpace(item.Agent)) return item.Agent.Trim();
        return "Agent";
    }

    private static string ResolveTriageSummary(TriageItem item, string fallback)
    {
        var raw = !string.IsNullOrWhiteSpace(item.Summary)
            ? item.Summary
            : (!string.IsNullOrWhiteSpace(item.Title)
                ? item.Title
                : (!string.IsNullOrWhiteSpace(item.ToolName) ? item.ToolName : fallback));
        return string.Join(" ", raw.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
    }

    private static string FormatAge(int ageSec)
    {
        if (ageSec < 60) return $"{ageSec}s";
        if (ageSec < 3600) return $"{ageSec / 60}m";
        return $"{ageSec / 3600}h";
    }

    private static string TruncateText(string text, int maxLength)
    {
        if (maxLength <= 1 || text.Length <= maxLength) return text;
        return text[..(maxLength - 1)] + "…";
    }

    private static void Dispatch(Action action)
    {
        var dispatcher = System.Windows.Application.Current?.Dispatcher;
        if (dispatcher != null && !dispatcher.CheckAccess())
        {
            dispatcher.BeginInvoke(action);
        }
        else
        {
            action();
        }
    }

    private static (Drawing.Icon Icon, IntPtr Handle) CreateStarOrbIcon()
    {
        using var bmp = new Drawing.Bitmap(32, 32);
        using (var g = Drawing.Graphics.FromImage(bmp))
        {
            g.SmoothingMode = Drawing2D.SmoothingMode.AntiAlias;
            g.Clear(Drawing.Color.Transparent);

            using var grad = new Drawing2D.LinearGradientBrush(
                new Drawing.Rectangle(1, 1, 30, 30),
                Drawing.Color.FromArgb(255, 168, 85, 247),
                Drawing.Color.FromArgb(255, 236, 72, 153),
                45f);
            g.FillEllipse(grad, 1, 1, 30, 30);

            using var starPath = new Drawing2D.GraphicsPath();
            starPath.AddPolygon(new[]
            {
                new Drawing.PointF(16f, 6f),
                new Drawing.PointF(18.6f, 13.4f),
                new Drawing.PointF(26f, 16f),
                new Drawing.PointF(18.6f, 18.6f),
                new Drawing.PointF(16f, 26f),
                new Drawing.PointF(13.4f, 18.6f),
                new Drawing.PointF(6f, 16f),
                new Drawing.PointF(13.4f, 13.4f)
            });
            g.FillPath(Drawing.Brushes.White, starPath);
        }

        var hIcon = bmp.GetHicon();
        var icon = Drawing.Icon.FromHandle(hIcon);
        return (icon, hIcon);
    }

    public void Dispose()
    {
        _notifyIcon.Visible = false;
        _notifyIcon.Dispose();
        _menu.Dispose();
        _trayIcon.Dispose();
        if (_iconHandle != IntPtr.Zero)
        {
            WindowInterop.DestroyIcon(_iconHandle);
        }
    }
}
