using System.Text.Json;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using AgyPet.Windows.Models;
using AgyPet.Windows.Services;
using Drawing = System.Drawing;
using Forms = System.Windows.Forms;
using Microsoft.Web.WebView2.Core;

namespace AgyPet.Windows.Windows;

public partial class PetWindow : Window
{
    private const double BaseStageSize = 220.0;
    private const double DockRowHeight = 34.0;
    private const double EdgeColumnTotal = 12.0;
    private const double EdgeSnapThresholdDip = 24.0;
    private const double EdgeDwellDurationMs = 2000.0;

    private readonly DaemonClient _daemon;
    private readonly string _webDir;
    private bool _webReady;
    private AppConfig _config = new();
    private List<PackManifest> _packs = new();
    private string _currentState = "idle";
    private string _currentEmotion = "neutral";
    private bool _showcaseActive;

    // Drag & 2-second edge-hold docking state
    private readonly DispatcherTimer _dragTimer;
    private readonly DispatcherTimer _edgeDwellTimer;
    private readonly DispatcherTimer _edgeHideTimer;
    private readonly DispatcherTimer _slideAnimTimer;

    private bool _isDragging;
    private Point _dragStartCursorDip;
    private Point _dragStartWindowDip;

    private string _dockedEdge = "none"; // none | left | right
    private bool _isEdgePeekingHidden;
    private string _pendingDockEdge = "none";
    private DateTimeOffset _edgeDwellStart;
    private bool _isHovering;

    private DateTimeOffset _animStart;
    private double _animDurationMs = 260.0;
    private double _animStartX;
    private double _animStartY;
    private double _animTargetX;
    private double _animTargetY;

    public bool IsEdgePeekingHidden => _isEdgePeekingHidden;

    public event Action<Rect, Rect, bool, bool>? BoundsChanged;
    public event Action<string, int>? InteractRequested;
    public event Action? MuteToggleRequested;
    public event Action<string>? OpenSettingsRequested;
    public event Action? HideRequested;
    public event Action<string>? SwitchPackRequested;
    public event Action<string>? RuntimeModeRequested;
    public event Action? ToggleShowcaseRequested;
    public event Action? QuitRequested;
    public event Action<double>? ScaleWheelDeltaRequested;
    public event Action<string>? AutonomousThoughtReceived;
    public event Action? AckTasksRequested;
    public event Action? StopSpeechRequested;

    private string? _lastTasksPayload;

    public PetWindow(DaemonClient daemon, string webDir)
    {
        _daemon = daemon;
        _webDir = webDir;

        InitializeComponent();
        PetWebView.DefaultBackgroundColor = Drawing.Color.Transparent;

        _dragTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(16) };
        _dragTimer.Tick += DragTimer_Tick;

        _edgeDwellTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(45) };
        _edgeDwellTimer.Tick += EdgeDwellTimer_Tick;

        _edgeHideTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(750) };
        _edgeHideTimer.Tick += (_, _) =>
        {
            _edgeHideTimer.Stop();
            HideToEdge();
        };

        _slideAnimTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(16) };
        _slideAnimTimer.Tick += SlideAnimTimer_Tick;

        SourceInitialized += (_, _) => WindowInterop.ApplyOverlayStyle(this, noActivate: false);
        Loaded += PetWindow_Loaded;
        LocationChanged += (_, _) => NotifyBoundsChanged();
        SizeChanged += (_, _) => NotifyBoundsChanged();
        IsVisibleChanged += (_, _) => NotifyBoundsChanged();
    }

    private async void PetWindow_Loaded(object sender, RoutedEventArgs e)
    {
        PositionInitialBottomRight();
        await InitializeWebViewAsync();
    }

    private void PositionInitialBottomRight()
    {
        var wa = WindowInterop.GetWorkAreaDipForWindow(this);
        Left = Math.Round(wa.Right - Width - 36);
        Top = Math.Round(wa.Bottom - Height - 28);
        NotifyBoundsChanged();
    }

    private async Task InitializeWebViewAsync()
    {
        try
        {
            PetWebView.DefaultBackgroundColor = Drawing.Color.Transparent;
            var initScript = BuildPetInitScript(_daemon.BaseUrl);
            var core = await WebViewDaemonProxy.InitializeAsync(PetWebView, _webDir, _daemon, initScript);

            core.WebMessageReceived += Core_WebMessageReceived;
            core.NavigationCompleted += (_, args) =>
            {
                if (!args.IsSuccess) return;
                _webReady = true;
                PushPackAndConfigToWeb();
            };

            PetWebView.Source = new Uri($"{WebViewDaemonProxy.VirtualOrigin}/pet.html");
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"[AgyPet] PetWindow WebView2 init failed: {ex.Message}");
        }
    }

    public void ApplyConfig(AppConfig config, List<PackManifest> packs)
    {
        _config = config;
        _packs = packs;

        ApplyScale(config.Scale);
        WindowInterop.SetAntiScreenshare(this, config.AntiScreenshare);
        UpdateMuteButtonVisual();
        PushPackAndConfigToWeb();
    }

    public void ApplyScale(double scale)
    {
        var clamped = Math.Clamp(scale > 0 ? scale : 1.0, 0.6, 2.0);
        double stageSize = Math.Round(BaseStageSize * clamped);
        double newW = stageSize + EdgeColumnTotal;
        double newH = stageSize + DockRowHeight;

        if (Math.Abs(Width - newW) > 0.5 || Math.Abs(Height - newH) > 0.5)
        {
            double anchorBottom = Top + Height;
            double anchorCenterX = Left + Width * 0.5;
            Width = newW;
            Height = newH;
            Left = Math.Round(anchorCenterX - newW * 0.5);
            Top = Math.Round(anchorBottom - newH);
            ClampInsideWorkAreaIfNotDocked();
        }

        if (_webReady)
        {
            EvalJs($"window.agyPet && window.agyPet.setScale && window.agyPet.setScale({clamped.ToString(System.Globalization.CultureInfo.InvariantCulture)});");
        }
        NotifyBoundsChanged();
    }

    public void SetPetState(string state, string emotion, bool showcaseActive)
    {
        _currentState = string.IsNullOrWhiteSpace(state) ? "idle" : state;
        _currentEmotion = string.IsNullOrWhiteSpace(emotion) ? "neutral" : emotion;
        _showcaseActive = showcaseActive;

        if (!_webReady) return;
        var payload = JsonSerializer.Serialize(new { state = _currentState, emotion = _currentEmotion }, DaemonJson.Options);
        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.setState({payload}); window.agyPet && window.agyPet.setState && window.agyPet.setState({payload}); window.agyPet && window.agyPet.setShowcase && window.agyPet.setShowcase({(showcaseActive ? "true" : "false")});");
    }

    public void PlayMotion(string clip, string? label = null)
    {
        if (!_webReady || string.IsNullOrWhiteSpace(clip)) return;
        var payload = JsonSerializer.Serialize(new { clip, label = label ?? clip }, DaemonJson.Options);
        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.playMotionClip({payload}); window.agyPet && window.agyPet.playMotionClip && window.agyPet.playMotionClip({payload});");
    }

    public void UpdateTasks(List<ActiveSession>? active, int pendingApprovals, List<CompletedTask>? completed)
    {
        var payload = JsonSerializer.Serialize(new
        {
            active = active ?? new List<ActiveSession>(),
            pendingApprovals,
            completed = completed ?? new List<CompletedTask>()
        }, DaemonJson.Options);
        _lastTasksPayload = payload;
        if (!_webReady) return;
        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.setTasksState && window.agyWinVideoStage.setTasksState({payload}); window.agyPet && window.agyPet.setTasksState && window.agyPet.setTasksState({payload});");
    }

    private void PushPackAndConfigToWeb()
    {
        if (!_webReady) return;

        var activePack = _packs.FirstOrDefault(p => string.Equals(p.Id, _config.PackId, StringComparison.OrdinalIgnoreCase))
                         ?? _packs.FirstOrDefault();

        var syncPayload = JsonSerializer.Serialize(new
        {
            baseUrl = WebViewDaemonProxy.ProxyPrefix,
            packId = _config.PackId,
            pack = activePack,
            config = _config,
            state = _currentState,
            emotion = _currentEmotion,
            showcaseActive = _showcaseActive
        }, DaemonJson.Options);

        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.sync({syncPayload});");
    }

    private void UpdateMuteButtonVisual()
    {
        bool muted = !_config.TtsEnabled || string.Equals(_config.RuntimeMode, "minimal", StringComparison.OrdinalIgnoreCase);
        MuteDockBtn.Content = muted ? "🔇" : "🔊";
        MuteDockBtn.ToolTip = muted ? "已静音（点击开启语音）" : "语音已开启（点击静音）";
    }

    private void Core_WebMessageReceived(object? sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        try
        {
            using var doc = JsonDocument.Parse(e.WebMessageAsJson);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var typeProp)) return;
            var msgType = typeProp.GetString() ?? string.Empty;

            switch (msgType)
            {
                case "winStageReady":
                    _webReady = true;
                    PushPackAndConfigToWeb();
                    if (!string.IsNullOrEmpty(_lastTasksPayload))
                    {
                        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.setTasksState && window.agyWinVideoStage.setTasksState({_lastTasksPayload}); window.agyPet && window.agyPet.setTasksState && window.agyPet.setTasksState({_lastTasksPayload});");
                    }
                    break;
                case "winDragStart":
                    BeginManualDrag();
                    break;
                case "winDragEnd":
                    EndManualDrag();
                    break;
                case "winHover":
                {
                    bool hovering = root.TryGetProperty("hovering", out var hv) && hv.GetBoolean();
                    SetHoverState(hovering);
                    break;
                }
                case "winContextMenu":
                    ShowNativeContextMenu();
                    break;
                case "winWheelScale":
                {
                    double delta = root.TryGetProperty("delta", out var dp) ? dp.GetDouble() : 0;
                    if (Math.Abs(delta) > 0.001)
                    {
                        ScaleWheelDeltaRequested?.Invoke(delta);
                    }
                    break;
                }
                case "interact":
                {
                    string action = root.TryGetProperty("action", out var ap) ? (ap.GetString() ?? "pet") : "pet";
                    int count = root.TryGetProperty("count", out var cp) ? cp.GetInt32() : 1;
                    InteractRequested?.Invoke(action, count);
                    break;
                }
                case "autonomousThought":
                {
                    string text = root.TryGetProperty("text", out var tp) ? (tp.GetString() ?? string.Empty) : string.Empty;
                    string icon = root.TryGetProperty("icon", out var ip) ? (ip.GetString() ?? string.Empty) : string.Empty;
                    if (!string.IsNullOrWhiteSpace(text))
                    {
                        AutonomousThoughtReceived?.Invoke(string.IsNullOrWhiteSpace(icon) ? text : $"{icon} {text}");
                    }
                    break;
                }
                case "ackTasks":
                    AckTasksRequested?.Invoke();
                    break;
                case "stopSpeech":
                    StopSpeechRequested?.Invoke();
                    break;
                case "openMoreMenu":
                    ShowNativeContextMenu();
                    break;
                case "openSystemMonitor":
                    OpenSettingsRequested?.Invoke("security");
                    break;
            }
        }
        catch
        {
            // Ignore malformed message from web stage.
        }
    }

    // --- Drag-to-Move + 2.0s Hold-at-Screen-Edge Docking ---

    private void BeginManualDrag()
    {
        _edgeHideTimer.Stop();
        _slideAnimTimer.Stop();
        CancelPendingEdgeDwell();

        _isDragging = true;
        if (_dockedEdge != "none")
        {
            _dockedEdge = "none";
            _isEdgePeekingHidden = false;
            NotifyWebEdgeDock(false, "none", false, string.Empty);
        }

        _dragStartCursorDip = WindowInterop.GetCursorPositionDip(this);
        _dragStartWindowDip = new Point(Left, Top);
        _dragTimer.Start();
        NotifyBoundsChanged();
    }

    private void DragTimer_Tick(object? sender, EventArgs e)
    {
        if (!_isDragging)
        {
            _dragTimer.Stop();
            return;
        }

        // Safety guard: if left mouse button was released outside WebView2, finish drag cleanly.
        if ((Forms.Control.MouseButtons & Forms.MouseButtons.Left) == 0)
        {
            EndManualDrag();
            return;
        }

        var cursor = WindowInterop.GetCursorPositionDip(this);
        Left = Math.Round(_dragStartWindowDip.X + (cursor.X - _dragStartCursorDip.X));
        Top = Math.Round(_dragStartWindowDip.Y + (cursor.Y - _dragStartCursorDip.Y));

        var wa = WindowInterop.GetWorkAreaDipForWindow(this);
        var near = DetectNearEdge(wa, _pendingDockEdge != "none" ? 10.0 : 0.0);
        if (near == "none")
        {
            if (_pendingDockEdge != "none")
            {
                CancelPendingEdgeDwell();
            }
        }
        else if (_pendingDockEdge != near)
        {
            _pendingDockEdge = near;
            _edgeDwellStart = DateTimeOffset.UtcNow;
            _edgeDwellTimer.Start();
            UpdateEdgeDwellVisual(near, 0.0, EdgeDwellDurationMs / 1000.0);
        }

        NotifyBoundsChanged();
    }

    private void EndManualDrag()
    {
        bool wasDragging = _isDragging;
        _isDragging = false;
        _dragTimer.Stop();
        CancelPendingEdgeDwell();

        if (wasDragging && _dockedEdge == "none")
        {
            // Releasing before holding 2.0s never docks: clamp cleanly inside monitor bounds.
            ClampInsideWorkAreaIfNotDocked();
        }
        NotifyBoundsChanged();
    }

    private string DetectNearEdge(Rect wa, double hysteresis)
    {
        double thresh = EdgeSnapThresholdDip + hysteresis;
        if (Left <= wa.Left + thresh) return "left";
        if (Left + Width >= wa.Right - thresh) return "right";
        return "none";
    }

    private void EdgeDwellTimer_Tick(object? sender, EventArgs e)
    {
        if (_pendingDockEdge == "none" || !_isDragging)
        {
            CancelPendingEdgeDwell();
            return;
        }

        double elapsedMs = Math.Max(0.0, (DateTimeOffset.UtcNow - _edgeDwellStart).TotalMilliseconds);
        double progress = Math.Clamp(elapsedMs / EdgeDwellDurationMs, 0.0, 1.0);
        double remainSec = Math.Max(0.0, (EdgeDwellDurationMs - elapsedMs) / 1000.0);
        UpdateEdgeDwellVisual(_pendingDockEdge, progress, remainSec);

        if (elapsedMs >= EdgeDwellDurationMs)
        {
            string edge = _pendingDockEdge;
            _isDragging = false;
            _dragTimer.Stop();
            CancelPendingEdgeDwell();
            CommitEdgeDock(edge);
        }
    }

    private void UpdateEdgeDwellVisual(string edge, double progress, double remainSec)
    {
        bool showLeft = edge == "left";
        bool showRight = edge == "right";
        LeftEdgeTrack.Visibility = showLeft ? Visibility.Visible : Visibility.Collapsed;
        RightEdgeTrack.Visibility = showRight ? Visibility.Visible : Visibility.Collapsed;

        double fillH = Math.Round(120.0 * Math.Clamp(progress, 0.0, 1.0));
        if (showLeft) LeftEdgeFill.Height = fillH;
        if (showRight) RightEdgeFill.Height = fillH;

        if (showLeft || showRight)
        {
            DwellChipText.Text = remainSec > 0.05 ? $"按住贴边 {remainSec:0.0}s" : "已贴边挂起";
            DwellChip.Visibility = Visibility.Visible;
        }
        else
        {
            DwellChip.Visibility = Visibility.Collapsed;
        }
    }

    private void CancelPendingEdgeDwell()
    {
        _edgeDwellTimer.Stop();
        _pendingDockEdge = "none";
        UpdateEdgeDwellVisual("none", 0.0, 0.0);
    }

    private void CommitEdgeDock(string edge)
    {
        if (edge == "none") return;
        var wa = WindowInterop.GetWorkAreaDipForWindow(this);
        _dockedEdge = edge;
        _isEdgePeekingHidden = true;

        double targetX = edge == "left"
            ? Math.Round(wa.Left - Width * 0.44)
            : Math.Round(wa.Right - Width * 0.56);
        double targetY = Math.Clamp(Top, wa.Top, Math.Max(wa.Top, wa.Bottom - Height));

        NotifyWebEdgeDock(true, edge, true, "dock");
        AnimatePosition(targetX, targetY, 260.0);
    }

    private void RevealFromEdge()
    {
        if (_dockedEdge == "none" || !_isEdgePeekingHidden) return;
        var wa = WindowInterop.GetWorkAreaDipForWindow(this);
        _isEdgePeekingHidden = false;
        double targetX = _dockedEdge == "left" ? (wa.Left + 8) : (wa.Right - Width - 8);
        NotifyWebEdgeDock(true, _dockedEdge, false, "peek");
        AnimatePosition(targetX, Top, 260.0);
    }

    private void HideToEdge()
    {
        if (_dockedEdge == "none" || _isEdgePeekingHidden || _isHovering || _isDragging) return;
        var wa = WindowInterop.GetWorkAreaDipForWindow(this);
        _isEdgePeekingHidden = true;
        double targetX = _dockedEdge == "left"
            ? Math.Round(wa.Left - Width * 0.44)
            : Math.Round(wa.Right - Width * 0.56);
        NotifyWebEdgeDock(true, _dockedEdge, true, "resnap");
        AnimatePosition(targetX, Top, 260.0);
    }

    private void AnimatePosition(double targetX, double targetY, double durationMs)
    {
        _slideAnimTimer.Stop();
        _animStart = DateTimeOffset.UtcNow;
        _animDurationMs = Math.Max(60.0, durationMs);
        _animStartX = Left;
        _animStartY = Top;
        _animTargetX = targetX;
        _animTargetY = targetY;
        _slideAnimTimer.Start();
    }

    private void SlideAnimTimer_Tick(object? sender, EventArgs e)
    {
        double t = Math.Clamp((DateTimeOffset.UtcNow - _animStart).TotalMilliseconds / _animDurationMs, 0.0, 1.0);
        double ease = 1.0 - Math.Pow(1.0 - t, 3.0);
        Left = Math.Round(_animStartX + (_animTargetX - _animStartX) * ease);
        Top = Math.Round(_animStartY + (_animTargetY - _animStartY) * ease);
        NotifyBoundsChanged();

        if (t >= 1.0)
        {
            _slideAnimTimer.Stop();
        }
    }

    private void ClampInsideWorkAreaIfNotDocked()
    {
        if (_dockedEdge != "none") return;
        var wa = WindowInterop.GetWorkAreaDipForWindow(this);
        Left = Math.Round(Math.Clamp(Left, wa.Left, Math.Max(wa.Left, wa.Right - Width)));
        Top = Math.Round(Math.Clamp(Top, wa.Top, Math.Max(wa.Top, wa.Bottom - Height)));
    }

    private void NotifyWebEdgeDock(bool docked, string edge, bool peekingHidden, string swingStyle)
    {
        if (!_webReady) return;
        var payload = JsonSerializer.Serialize(new { docked, edge, peekingHidden, swingStyle }, DaemonJson.Options);
        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.setEdgeDock({payload});");
    }

    // --- Hover Dock & Native Right-Click Context Menu ---

    private void RootGrid_MouseEnter(object sender, MouseEventArgs e) => SetHoverState(true);
    private void RootGrid_MouseLeave(object sender, MouseEventArgs e) => SetHoverState(false);

    private void SetHoverState(bool hovering)
    {
        if (_isHovering == hovering) return;
        _isHovering = hovering;

        var anim = new DoubleAnimation(hovering ? 1.0 : 0.0, TimeSpan.FromMilliseconds(160));
        HoverDockBar.BeginAnimation(OpacityProperty, anim);
        HoverDockBar.IsHitTestVisible = hovering;

        _edgeHideTimer.Stop();
        if (_dockedEdge != "none")
        {
            if (hovering && _isEdgePeekingHidden)
            {
                RevealFromEdge();
            }
            else if (!hovering && !_isEdgePeekingHidden)
            {
                _edgeHideTimer.Start();
            }
        }
    }

    private void RootGrid_MouseRightButtonUp(object sender, MouseButtonEventArgs e)
    {
        e.Handled = true;
        ShowNativeContextMenu();
    }

    private void ShowNativeContextMenu()
    {
        var menu = new ContextMenu();

        var petItem = new MenuItem { Header = "💕 摸摸头" };
        petItem.Click += (_, _) => InteractRequested?.Invoke("pet", 1);
        menu.Items.Add(petItem);

        var pokeItem = new MenuItem { Header = "👉 戳一戳" };
        pokeItem.Click += (_, _) => InteractRequested?.Invoke("poke", 1);
        menu.Items.Add(pokeItem);

        var showcaseItem = new MenuItem { Header = _showcaseActive ? "⏹️ 停止动作演示" : "🎭 演示全部表情动作" };
        showcaseItem.Click += (_, _) => ToggleShowcaseRequested?.Invoke();
        menu.Items.Add(showcaseItem);

        menu.Items.Add(new Separator());

        var packSub = new MenuItem { Header = "🎨 切换角色" };
        foreach (var pack in _packs)
        {
            var pid = pack.Id;
            var emoji = string.IsNullOrWhiteSpace(pack.Emoji) ? "✨" : pack.Emoji;
            var item = new MenuItem
            {
                Header = $"{emoji} {pack.Name}",
                IsCheckable = true,
                IsChecked = string.Equals(pid, _config.PackId, StringComparison.OrdinalIgnoreCase)
            };
            item.Click += (_, _) => SwitchPackRequested?.Invoke(pid);
            packSub.Items.Add(item);
        }
        menu.Items.Add(packSub);

        bool isMinimal = string.Equals(_config.RuntimeMode, "minimal", StringComparison.OrdinalIgnoreCase);
        var modeSub = new MenuItem { Header = isMinimal ? "运行模式：🪶 极简模式" : "运行模式：🚀 超级模式" };
        var superItem = new MenuItem { Header = "🚀 超级模式（含语音）", IsCheckable = true, IsChecked = !isMinimal };
        superItem.Click += (_, _) => RuntimeModeRequested?.Invoke("super");
        var minItem = new MenuItem { Header = "🪶 极简模式（省资源）", IsCheckable = true, IsChecked = isMinimal };
        minItem.Click += (_, _) => RuntimeModeRequested?.Invoke("minimal");
        modeSub.Items.Add(superItem);
        modeSub.Items.Add(minItem);
        menu.Items.Add(modeSub);

        menu.Items.Add(new Separator());

        var agentsItem = new MenuItem { Header = "🤖 AI Agent 接入管理" };
        agentsItem.Click += (_, _) => OpenSettingsRequested?.Invoke("agents");
        menu.Items.Add(agentsItem);

        var settingsItem = new MenuItem { Header = "⚙️ 打开设置中心" };
        settingsItem.Click += (_, _) => OpenSettingsRequested?.Invoke("general");
        menu.Items.Add(settingsItem);

        var hideItem = new MenuItem { Header = "👁️ 隐藏到系统托盘" };
        hideItem.Click += (_, _) => HideRequested?.Invoke();
        menu.Items.Add(hideItem);

        menu.Items.Add(new Separator());

        var quitItem = new MenuItem { Header = "退出 AGY-Pet" };
        quitItem.Click += (_, _) => QuitRequested?.Invoke();
        menu.Items.Add(quitItem);

        menu.PlacementTarget = this;
        menu.IsOpen = true;
    }

    private void MuteDockBtn_Click(object sender, RoutedEventArgs e) => MuteToggleRequested?.Invoke();
    private void SettingsDockBtn_Click(object sender, RoutedEventArgs e) => OpenSettingsRequested?.Invoke("general");
    private void HideDockBtn_Click(object sender, RoutedEventArgs e) => HideRequested?.Invoke();

    public void NotifyBoundsChanged()
    {
        if (!IsLoaded) return;
        var wa = WindowInterop.GetWorkAreaDipForWindow(this);
        var bounds = new Rect(Left, Top, Width, Height);
        BoundsChanged?.Invoke(bounds, wa, _isEdgePeekingHidden, IsVisible);
    }

    private void EvalJs(string script)
    {
        if (!_webReady || PetWebView.CoreWebView2 == null) return;
        _ = PetWebView.CoreWebView2.ExecuteScriptAsync(script);
    }

    protected override void OnClosed(EventArgs e)
    {
        _webReady = false;
        _dragTimer.Stop();
        _edgeDwellTimer.Stop();
        _edgeHideTimer.Stop();
        _slideAnimTimer.Stop();
        try { PetWebView.Dispose(); } catch { }
        base.OnClosed(e);
    }

    private static string BuildPetInitScript(string daemonBaseUrl)
    {
        var escapedDaemonUrl = JsonSerializer.Serialize(daemonBaseUrl);
        return $$"""
        (function() {
          window.__AGY_PET_DAEMON_URL__ = {{escapedDaemonUrl}};
          window.__AGY_PET_PLATFORM__ = "windows";
          if (!window.webkit) {
            window.webkit = {
              messageHandlers: {
                agyPet: {
                  postMessage: function(payload) {
                    if (window.chrome && window.chrome.webview) {
                      window.chrome.webview.postMessage(payload);
                    }
                  }
                }
              }
            };
          }

          function postWin(payload) {
            if (window.chrome && window.chrome.webview) {
              window.chrome.webview.postMessage(payload);
            }
          }

          // Hide pet.html's built-in HTML hover-dock & task-badge because Windows WPF renders native dock & BubbleWindow.
          const style = document.createElement('style');
          style.textContent = `
            #hover-dock, #task-badge-wrap, #engine-chip { display: none !important; }
            #win-video-layer {
              position: absolute;
              inset: 0;
              width: 100%;
              height: 100%;
              display: none;
              z-index: 5;
              pointer-events: none;
            }
            #win-video-layer.active { display: block; }
            #win-video-canvas {
              width: 100%;
              height: 100%;
              display: block;
            }
            #win-fallback-img {
              position: absolute;
              inset: 8% 8% 4% 8%;
              width: 84%;
              height: 88%;
              object-fit: contain;
              display: none;
            }
            @keyframes win-pendulum-right {
              0%   { transform-origin: 90% 25%; transform: rotate(0deg); }
              28%  { transform-origin: 90% 25%; transform: rotate(13deg); }
              56%  { transform-origin: 90% 25%; transform: rotate(-7deg); }
              80%  { transform-origin: 90% 25%; transform: rotate(3deg); }
              100% { transform-origin: 90% 25%; transform: rotate(0deg); }
            }
            @keyframes win-pendulum-left {
              0%   { transform-origin: 10% 25%; transform: rotate(0deg); }
              28%  { transform-origin: 10% 25%; transform: rotate(-13deg); }
              56%  { transform-origin: 10% 25%; transform: rotate(7deg); }
              80%  { transform-origin: 10% 25%; transform: rotate(-3deg); }
              100% { transform-origin: 10% 25%; transform: rotate(0deg); }
            }
          `;
          (document.head || document.documentElement).appendChild(style);

          // Stacked-Alpha 24fps WebGL2 Video Stage for engine:"video" packs (shared pet.html host)
          let baseUrl = 'https://agypet.local/daemon-proxy';
          let currentPack = null;
          let currentConfig = {};
          let currentState = 'idle';
          let videoLayer = null;
          let canvas = null;
          let fallbackImg = null;
          let gl = null;
          let prog = null;
          let vao = null;
          let uniforms = {};
          let slots = [];
          let activeSlot = 0;
          let fadeStart = 0;
          let idleTimer = null;
          let idleBag = [];
          let activeTaskCount = 0;
          let workPhase = '';
          let workPhaseIdx = 0;
          let playToken = 0;
          let pendingStateTransition = false;
          let rafRunning = false;
          let videoModeActive = false;

          function ensureVideoLayer() {
            if (videoLayer) return true;
            const charStage = document.getElementById('character-stage');
            if (!charStage) return false;
            videoLayer = document.createElement('div');
            videoLayer.id = 'win-video-layer';
            canvas = document.createElement('canvas');
            canvas.id = 'win-video-canvas';
            fallbackImg = document.createElement('img');
            fallbackImg.id = 'win-fallback-img';
            videoLayer.appendChild(canvas);
            videoLayer.appendChild(fallbackImg);
            charStage.appendChild(videoLayer);

            gl = canvas.getContext('webgl2', { alpha: true, premultipliedAlpha: true, antialias: true });
            if (gl) {
              const vs = `#version 300 es
                const vec2 POS[4] = vec2[](vec2(-1.0,-1.0), vec2(1.0,-1.0), vec2(-1.0,1.0), vec2(1.0,1.0));
                const vec2 UV[4]  = vec2[](vec2(0.0,1.0), vec2(1.0,1.0), vec2(0.0,0.0), vec2(1.0,0.0));
                out vec2 vUv;
                void main() { gl_Position = vec4(POS[gl_VertexID], 0.0, 1.0); vUv = UV[gl_VertexID]; }`;
              const fs = `#version 300 es
                precision mediump float;
                in vec2 vUv;
                uniform sampler2D uTexA;
                uniform sampler2D uTexB;
                uniform float uMix;
                out vec4 outColor;
                vec4 sampleStacked(sampler2D t, vec2 uv) {
                  vec3 rgb = texture(t, vec2(uv.x, uv.y * 0.5)).rgb;
                  float a = smoothstep(0.04, 0.96, texture(t, vec2(uv.x, 0.5 + uv.y * 0.5)).r);
                  return vec4(rgb * a, a);
                }
                void main() {
                  vec4 ca = sampleStacked(uTexA, vUv);
                  vec4 cb = sampleStacked(uTexB, vUv);
                  outColor = mix(ca, cb, smoothstep(0.0, 1.0, clamp(uMix, 0.0, 1.0)));
                }`;
              const comp = (t, s) => { const sh = gl.createShader(t); gl.shaderSource(sh, s); gl.compileShader(sh); return sh; };
              prog = gl.createProgram();
              gl.attachShader(prog, comp(gl.VERTEX_SHADER, vs));
              gl.attachShader(prog, comp(gl.FRAGMENT_SHADER, fs));
              gl.linkProgram(prog);
              vao = gl.createVertexArray();
              uniforms = {
                uTexA: gl.getUniformLocation(prog, 'uTexA'),
                uTexB: gl.getUniformLocation(prog, 'uTexB'),
                uMix: gl.getUniformLocation(prog, 'uMix')
              };
              gl.enable(gl.BLEND);
              gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
              slots = [makeSlot(), makeSlot()];
            }
            return true;
          }

          function makeSlot() {
            const v = document.createElement('video');
            v.muted = true;
            v.loop = true;
            v.playsInline = true;
            v.crossOrigin = 'anonymous';
            v.preload = 'auto';
            const tex = gl.createTexture();
            gl.bindTexture(gl.TEXTURE_2D, tex);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
            gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
            gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0,0,0,0]));
            return { video: v, tex, ready: false, clip: '' };
          }

          function renderLoop(now) {
            if (!videoModeActive) { rafRunning = false; return; }
            if (gl && prog && canvas) {
              const dpr = Math.min(window.devicePixelRatio || 1, 2);
              const w = Math.max(1, Math.floor(canvas.clientWidth * dpr));
              const h = Math.max(1, Math.floor(canvas.clientHeight * dpr));
              if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
              gl.viewport(0, 0, canvas.width, canvas.height);
              gl.clearColor(0, 0, 0, 0);
              gl.clear(gl.COLOR_BUFFER_BIT);
              for (const s of slots) {
                if (s.ready && s.video.readyState >= 2) {
                  gl.bindTexture(gl.TEXTURE_2D, s.tex);
                  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, s.video);
                }
              }
              const prev = 1 - activeSlot;
              const mixVal = slots[prev].ready ? Math.min(1, Math.max(0, (now - fadeStart) / 240)) : 1;
              gl.useProgram(prog);
              gl.bindVertexArray(vao);
              gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, slots[prev].tex); gl.uniform1i(uniforms.uTexA, 0);
              gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, slots[activeSlot].tex); gl.uniform1i(uniforms.uTexB, 1);
              gl.uniform1f(uniforms.uMix, mixVal);
              gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
            }
            requestAnimationFrame(renderLoop);
          }

          function speedMultiplier() {
            const m = (currentConfig && currentConfig.motionSpeed) || 'lively';
            return m === 'calm' ? 0.85 : (m === 'fast' ? 1.18 : 1.0);
          }

          function clipRate(clip) {
            const custom = currentConfig && currentConfig.packClipSpeeds && currentPack && currentConfig.packClipSpeeds[currentPack.id];
            const cVal = custom && Number(custom[clip]);
            const defVal = (currentPack && currentPack.clipSpeeds && Number(currentPack.clipSpeeds[clip])) || 1.0;
            return Math.max(0.5, Math.min(2.5, (Number.isFinite(cVal) && cVal > 0 ? cVal : defVal) * speedMultiplier()));
          }

          function customPhaseClips(configField) {
            if (!currentPack) return [];
            const videos = currentPack.videos || {};
            const map = currentConfig && currentConfig[configField];
            const list = map && Array.isArray(map[currentPack.id]) ? map[currentPack.id] : [];
            const seen = new Set();
            return list.filter((c) => {
              if (!c || seen.has(c) || !videos[c]) return false;
              seen.add(c);
              return true;
            });
          }

          function resolveWorkPhase(st) {
            if (st === 'working') return activeTaskCount >= 2 ? 'busy' : 'working';
            if (st === 'thinking') {
              if (activeTaskCount >= 2) return 'busy';
              if (customPhaseClips('packWorkMotions').length > 0) return 'working';
              return 'thinking';
            }
            if (st === 'approval' || st === 'error') return st;
            return '';
          }

          function getPhasePool(phase) {
            if (!currentPack) return [];
            if (phase === 'working') {
              const custom = customPhaseClips('packWorkMotions');
              if (custom.length > 0) return custom;
            } else if (phase === 'busy') {
              const custom = customPhaseClips('packBusyMotions');
              if (custom.length > 0) return custom;
            }
            const videos = currentPack.videos || {};
            const anims = currentPack.animations || {};
            let raw = Array.isArray(anims[phase]) ? anims[phase] : [];
            if (raw.length === 0 && phase === 'busy' && Array.isArray(anims.working)) raw = anims.working;
            const seen = new Set();
            const out = raw.filter((c) => {
              if (!c || seen.has(c) || !videos[c]) return false;
              seen.add(c);
              return true;
            });
            if (out.length > 0) return out;
            const fb = videos[phase] ? phase : (phase === 'busy' && videos.working ? 'working' : 'idle');
            return videos[fb] ? [fb] : [];
          }

          function playClip(clip, opts = {}) {
            if (!currentPack || !ensureVideoLayer()) return;
            const videos = currentPack.videos || {};
            const target = videos[clip] ? clip : (videos.idle ? 'idle' : Object.keys(videos)[0]);
            if (!target || !gl) {
              if (currentPack.previewUrl && fallbackImg) {
                fallbackImg.src = currentPack.previewUrl.startsWith('http') ? currentPack.previewUrl : `${baseUrl}${currentPack.previewUrl}`;
                fallbackImg.style.display = 'block';
              }
              return;
            }
            if (fallbackImg) fallbackImg.style.display = 'none';
            const loop = opts.loop !== false;
            const forceReplay = !!opts.forceReplay;
            const onEnded = typeof opts.onEnded === 'function' ? opts.onEnded : null;

            const curSlot = slots[activeSlot];
            if (!forceReplay && curSlot && curSlot.ready && curSlot.clip === target && curSlot.token === playToken) {
              curSlot.video.loop = loop;
              curSlot.onEnded = onEnded;
              curSlot.endedFired = false;
              if (curSlot.video.paused) curSlot.video.play().catch(() => {});
              return;
            }

            playToken += 1;
            const token = playToken;
            const rel = videos[target];
            const url = /^https?:\/\//i.test(rel) ? rel : `${baseUrl}/packs/${encodeURIComponent(currentPack.id)}/${rel.replace(/^\/+/, '')}`;
            const nextIdx = 1 - activeSlot;
            const slot = slots[nextIdx];
            slot.clip = target;
            slot.ready = false;
            slot.token = token;
            slot.endedFired = false;
            slot.onEnded = onEnded;
            const rate = clipRate(target);
            slot.video.loop = loop;
            slot.video.onended = () => {
              if (slot.token !== playToken || slot.endedFired) return;
              slot.endedFired = true;
              const cb = slot.onEnded;
              slot.onEnded = null;
              if (cb) cb();
              else resumeFromCurrentState();
            };
            slot.video.oncanplay = () => {
              if (slot.token !== playToken || slot.ready) return;
              slot.ready = true;
              slot.video.playbackRate = rate;
              slot.video.play().catch(() => {});
              activeSlot = nextIdx;
              fadeStart = performance.now();
              if (pendingStateTransition && slot.video.loop) {
                slot.video.loop = false;
                slot.onEnded = () => resumeFromCurrentState();
              }
            };
            slot.video.src = url;
            slot.video.load();
          }

          function pickStateClip(st) {
            if (!currentPack) return 'idle';
            const anims = currentPack.animations || {};
            const arr = anims[st];
            if (Array.isArray(arr) && arr.length > 0) {
              return arr[0];
            }
            const videos = currentPack.videos || {};
            if (videos[st]) return st;
            return 'idle';
          }

          function pickNextIdleClip() {
            if (!currentPack) return 'idle';
            const videos = currentPack.videos || {};
            const all = Object.keys(videos);
            if (all.length === 0) return 'idle';
            const idleCfg = (currentConfig.packIdleMotions && currentConfig.packIdleMotions[currentPack.id]) || { mode: 'default' };
            if (idleCfg.mode === 'pinned' && idleCfg.pin && videos[idleCfg.pin]) return idleCfg.pin;
            let pool = all;
            if (idleCfg.mode === 'carousel' && Array.isArray(idleCfg.clips) && idleCfg.clips.length > 0) {
              const f = idleCfg.clips.filter((c) => videos[c]);
              if (f.length > 0) pool = f;
            } else {
              const customSigs = currentConfig.packSignatureClips && currentConfig.packSignatureClips[currentPack.id];
              const sigSrc = (Array.isArray(customSigs) && customSigs.length > 0)
                ? customSigs
                : currentPack.dailyIdlePool;
              if (Array.isArray(sigSrc) && sigSrc.length > 0) {
                const f = sigSrc.filter((c) => videos[c]);
                if (f.length > 0) pool = Array.from(new Set(f));
              }
            }
            if (idleBag.length === 0) {
              idleBag = pool.slice();
              for (let i = idleBag.length - 1; i > 0; i--) {
                const j = Math.floor(Math.random() * (i + 1));
                [idleBag[i], idleBag[j]] = [idleBag[j], idleBag[i]];
              }
            }
            return idleBag.pop() || 'idle';
          }

          function playWorkPhaseLoop(phase) {
            clearTimeout(idleTimer);
            idleTimer = null;
            const list = getPhasePool(phase);
            if (list.length === 0) {
              playClip('idle', { loop: true });
              return;
            }
            const curClip = (slots[activeSlot] && slots[activeSlot].clip) || '';
            if (workPhase !== phase) {
              workPhase = phase;
              workPhaseIdx = (list.length > 1 && list[0] === curClip) ? 1 : 0;
            }
            if (list.length === 1) {
              playClip(list[0], { loop: true });
              return;
            }
            const idx = workPhaseIdx % list.length;
            const clip = list[idx];
            playClip(clip, {
              loop: false,
              forceReplay: true,
              onEnded: () => {
                if (!videoModeActive) return;
                pendingStateTransition = false;
                const activePhase = resolveWorkPhase(currentState);
                if (!activePhase) {
                  resumeFromCurrentState();
                  return;
                }
                if (activePhase !== phase) {
                  workPhase = activePhase;
                  const nextList = getPhasePool(activePhase);
                  workPhaseIdx = (nextList.length > 1 && nextList[0] === clip) ? 1 : 0;
                  playWorkPhaseLoop(activePhase);
                  return;
                }
                const latest = getPhasePool(phase);
                if (latest.length === 0) {
                  resumeFromCurrentState();
                  return;
                }
                workPhaseIdx = (idx + 1) % latest.length;
                playWorkPhaseLoop(phase);
              }
            });
          }

          function resumeFromCurrentState() {
            pendingStateTransition = false;
            clearTimeout(idleTimer);
            idleTimer = null;
            if (!videoModeActive || !currentPack) return;
            if (currentState === 'idle') {
              workPhase = '';
              const idleCfg = (currentConfig.packIdleMotions && currentConfig.packIdleMotions[currentPack.id]) || { mode: 'default' };
              const nextClip = pickNextIdleClip();
              const isPinned = idleCfg.mode === 'pinned' || (idleCfg.mode === 'carousel' && Array.isArray(idleCfg.clips) && idleCfg.clips.length === 1);
              if (isPinned) {
                playClip(nextClip, { loop: true });
              } else {
                playClip(nextClip, {
                  loop: false,
                  forceReplay: true,
                  onEnded: () => resumeFromCurrentState()
                });
              }
              return;
            }
            const wp = resolveWorkPhase(currentState);
            if (wp) {
              playWorkPhaseLoop(wp);
              return;
            }
            workPhase = '';
            playClip(pickStateClip(currentState), { loop: true });
          }

          function requestSmoothTransition() {
            if (!videoModeActive || !currentPack) return;
            const active = slots[activeSlot];
            const other = slots[1 - activeSlot];
            const target = (other && other.token === playToken) ? other : active;
            if (!target || !target.clip || target.video.ended || target.video.error) {
              resumeFromCurrentState();
              return;
            }
            pendingStateTransition = true;
            clearTimeout(idleTimer);
            idleTimer = null;
            // Let the currently playing (or loading) clip finish its cycle before switching!
            if (target.video.loop) {
              target.video.loop = false;
              target.onEnded = () => resumeFromCurrentState();
            }
          }

          window.agyWinVideoStage = {
            sync(data) {
              if (!data) return;
              if (data.baseUrl) baseUrl = data.baseUrl.replace(/\/+$/, '');
              if (data.config) currentConfig = data.config;
              if (data.state) currentState = data.state;
              const pack = data.pack;
              const isVideoPack = !!(pack && (String(pack.engine || '').toLowerCase() === 'video' || (pack.videos && Object.keys(pack.videos).length > 0)));

              if (isVideoPack) {
                const packChanged = !currentPack || currentPack.id !== pack.id;
                currentPack = pack;
                videoModeActive = true;
                if (ensureVideoLayer()) {
                  videoLayer.classList.add('active');
                  ['live2d-layer', 'vrm-layer', 'sprite-layer'].forEach((id) => {
                    const el = document.getElementById(id);
                    if (el) el.style.visibility = 'hidden';
                  });
                  if (!rafRunning) { rafRunning = true; requestAnimationFrame(renderLoop); }
                  if (packChanged || !slots[activeSlot]?.ready) {
                    idleBag = [];
                    workPhase = '';
                    workPhaseIdx = 0;
                    resumeFromCurrentState();
                  } else {
                    const curSlot = slots[activeSlot];
                    if (curSlot && curSlot.video && curSlot.clip) {
                      curSlot.video.playbackRate = clipRate(curSlot.clip);
                    }
                    if (currentState === 'idle') {
                      idleBag = [];
                      requestSmoothTransition();
                    } else if (resolveWorkPhase(currentState)) {
                      requestSmoothTransition();
                    }
                  }
                }
              } else {
                videoModeActive = false;
                clearTimeout(idleTimer);
                if (videoLayer) videoLayer.classList.remove('active');
                ['live2d-layer', 'vrm-layer', 'sprite-layer'].forEach((id) => {
                  const el = document.getElementById(id);
                  if (el) el.style.visibility = '';
                });
                if (window.agyPet && window.agyPet.loadPack && data.packId) {
                  window.agyPet.loadPack({ packId: data.packId, baseUrl });
                }
              }
            },
            setState({ state }) {
              const next = state || 'idle';
              const changed = next !== currentState;
              currentState = next;
              if (!videoModeActive || !changed) return;
              requestSmoothTransition();
            },
            setTasksState(payload) {
              const nextCount = Array.isArray(payload && payload.active) ? payload.active.length : 0;
              const busyChanged = (activeTaskCount >= 2) !== (nextCount >= 2);
              activeTaskCount = nextCount;
              if (!videoModeActive || !busyChanged) return;
              if (currentState === 'working' || currentState === 'thinking') {
                requestSmoothTransition();
              }
            },
            playMotionClip({ clip }) {
              if (!videoModeActive || !clip) return;
              clearTimeout(idleTimer);
              playClip(clip, {
                loop: false,
                forceReplay: true,
                onEnded: () => resumeFromCurrentState()
              });
            },
            setEdgeDock({ edge, swingStyle }) {
              if (!canvas) return;
              canvas.style.animation = 'none';
              void canvas.offsetWidth;
              if (swingStyle && (edge === 'left' || edge === 'right')) {
                canvas.style.animation = `${edge === 'left' ? 'win-pendulum-left' : 'win-pendulum-right'} 0.72s ease-out`;
              }
            }
          };

          // Native drag-to-move (>4px threshold), Ctrl+Wheel scale, hover & right-click menu hooks
          let ptrDown = false;
          let dragStarted = false;
          let downX = 0, downY = 0;

          window.addEventListener('pointerdown', (ev) => {
            if (ev.button !== 0) return;
            ptrDown = true;
            dragStarted = false;
            downX = ev.screenX;
            downY = ev.screenY;
          }, true);

          window.addEventListener('pointermove', (ev) => {
            if (!ptrDown || dragStarted) return;
            if (Math.hypot(ev.screenX - downX, ev.screenY - downY) >= 4) {
              dragStarted = true;
              postWin({ type: 'winDragStart' });
            }
          }, true);

          function finishPointer() {
            if (dragStarted) {
              postWin({ type: 'winDragEnd' });
            }
            ptrDown = false;
            dragStarted = false;
          }
          window.addEventListener('pointerup', finishPointer, true);
          window.addEventListener('pointercancel', finishPointer, true);

          window.addEventListener('contextmenu', (ev) => {
            ev.preventDefault();
            postWin({ type: 'winContextMenu' });
          }, true);

          window.addEventListener('wheel', (ev) => {
            if (!ev.ctrlKey) return;
            ev.preventDefault();
            postWin({ type: 'winWheelScale', delta: ev.deltaY < 0 ? 0.08 : -0.08 });
          }, { passive: false });

          document.addEventListener('mouseenter', () => postWin({ type: 'winHover', hovering: true }));
          document.addEventListener('mouseleave', () => postWin({ type: 'winHover', hovering: false }));

          document.addEventListener('DOMContentLoaded', () => {
            postWin({ type: 'winStageReady' });
          });
        })();
        """;
    }
}
