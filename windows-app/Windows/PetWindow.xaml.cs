using System.IO;
using System.Reflection;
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
    private bool _dragUsePhysical;
    private WindowInterop.NativePoint _dragStartCursorPx;
    private WindowInterop.NativePoint _dragStartWindowPx;
    private Point _dragStartCursorDip;
    private Point _dragStartWindowDip;

    private sealed class SavedWindowPosition
    {
        public double Left { get; set; }
        public double Top { get; set; }
    }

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
    private static readonly Lazy<string> StageVideoScript = new(LoadStageVideoScript);

    private static string LoadStageVideoScript()
    {
        var asm = typeof(PetWindow).Assembly;
        const string logicalName = "AgyPet.Windows.Resources.stage-video.js";
        var resName = asm.GetManifestResourceInfo(logicalName) != null
            ? logicalName
            : asm.GetManifestResourceNames().FirstOrDefault(n => n.EndsWith("stage-video.js", StringComparison.OrdinalIgnoreCase));
        if (string.IsNullOrEmpty(resName))
        {
            throw new InvalidOperationException("Embedded resource stage-video.js not found in AgyPet.Windows assembly.");
        }
        using var stream = asm.GetManifestResourceStream(resName)
            ?? throw new InvalidOperationException($"Unable to open embedded resource {resName}.");
        using var reader = new StreamReader(stream);
        return reader.ReadToEnd();
    }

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
        if (!TryRestoreSavedPosition())
        {
            PositionInitialBottomRight();
        }
        await InitializeWebViewAsync();
    }

    private static string ResolveWindowPosPath()
    {
        var dataDir = Environment.GetEnvironmentVariable("AGY_PET_DATA_DIR")?.Trim();
        if (!string.IsNullOrEmpty(dataDir))
        {
            return Path.Combine(dataDir, "window-pos.json");
        }
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        return Path.Combine(appData, "agy-pet", "window-pos.json");
    }

    private bool TryRestoreSavedPosition()
    {
        try
        {
            var path = ResolveWindowPosPath();
            if (!File.Exists(path)) return false;

            var raw = File.ReadAllText(path);
            var saved = JsonSerializer.Deserialize<SavedWindowPosition>(raw, DaemonJson.Options);
            if (saved == null || !double.IsFinite(saved.Left) || !double.IsFinite(saved.Top))
            {
                return false;
            }

            var clamped = WindowInterop.ClampPositionToNearestWorkAreaDip(saved.Left, saved.Top, Width, Height, this);
            Left = clamped.X;
            Top = clamped.Y;
            NotifyBoundsChanged();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private void SaveWindowPosition()
    {
        try
        {
            if (!double.IsFinite(Left) || !double.IsFinite(Top)) return;

            double saveLeft = Left;
            double saveTop = Top;
            if (_dockedEdge != "none" || _isEdgePeekingHidden)
            {
                var clamped = WindowInterop.ClampPositionToNearestWorkAreaDip(Left, Top, Width, Height, this);
                saveLeft = clamped.X;
                saveTop = clamped.Y;
            }

            var path = ResolveWindowPosPath();
            var dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            var json = JsonSerializer.Serialize(new SavedWindowPosition
            {
                Left = Math.Round(saveLeft),
                Top = Math.Round(saveTop)
            }, DaemonJson.Options);

            var tmpPath = path + ".tmp";
            File.WriteAllText(tmpPath, json);
            File.Move(tmpPath, path, overwrite: true);
        }
        catch
        {
            // Non-fatal: ignore transient filesystem errors.
        }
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
            var initScript = BuildPetInitScript(WebViewDaemonProxy.ProxyPrefix);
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
        var showcaseLiteral = showcaseActive ? "true" : "false";
        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.setState({payload}); window.agyWinVideoStage && window.agyWinVideoStage.setShowcase && window.agyWinVideoStage.setShowcase({showcaseLiteral}); window.agyPet && window.agyPet.setState && window.agyPet.setState({payload}); window.agyPet && window.agyPet.setShowcase && window.agyPet.setShowcase({showcaseLiteral});");
    }

    public void PlayMotion(string clip, string? label = null)
    {
        if (!_webReady || string.IsNullOrWhiteSpace(clip)) return;
        var payload = JsonSerializer.Serialize(new { clip, label = label ?? clip }, DaemonJson.Options);
        EvalJs($"window.agyWinVideoStage && window.agyWinVideoStage.playMotionClip({payload}); window.agyPet && window.agyPet.playMotionClip && window.agyPet.playMotionClip({payload});");
    }

    public void PauseMotionPreview()
    {
        if (!_webReady) return;
        EvalJs("if (window.agyWinVideoStage && window.agyWinVideoStage.renderer) { clearTimeout(window.agyWinVideoStage.idleTimer); window.agyWinVideoStage.renderer.setSleeping(true); }");
    }

    public void ResumeMotionPreview(string? clip = null, string? label = null)
    {
        if (!_webReady) return;
        if (!string.IsNullOrWhiteSpace(clip))
        {
            var payload = JsonSerializer.Serialize(new { clip, label = label ?? clip }, DaemonJson.Options);
            EvalJs($"if (window.agyWinVideoStage) {{ if (window.agyWinVideoStage.renderer) window.agyWinVideoStage.renderer.setSleeping(false); if (window.agyWinVideoStage.playMotionClip) window.agyWinVideoStage.playMotionClip({payload}); }}");
        }
        else
        {
            EvalJs("if (window.agyWinVideoStage && window.agyWinVideoStage.renderer) { window.agyWinVideoStage.renderer.setSleeping(false); }");
        }
    }

    public void StopMotionPreview()
    {
        if (!_webReady) return;
        EvalJs("if (window.agyWinVideoStage) { if (window.agyWinVideoStage.renderer) window.agyWinVideoStage.renderer.setSleeping(false); if (typeof window.agyWinVideoStage._resumeFromCurrentState === 'function') window.agyWinVideoStage._resumeFromCurrentState(); }");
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
        bool muted = !_config.TtsEnabled || RuntimeModeHelper.IsVoiceDisabledMode(_config.RuntimeMode);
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

        _dragUsePhysical = WindowInterop.GetCursorPos(out _dragStartCursorPx) &&
                           WindowInterop.TryGetWindowPhysicalPosition(this, out _dragStartWindowPx);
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

        if (_dragUsePhysical && WindowInterop.GetCursorPos(out var curPx))
        {
            int nextX = _dragStartWindowPx.X + (curPx.X - _dragStartCursorPx.X);
            int nextY = _dragStartWindowPx.Y + (curPx.Y - _dragStartCursorPx.Y);
            if (!WindowInterop.TrySetWindowPhysicalPosition(this, nextX, nextY))
            {
                var cursor = WindowInterop.GetCursorPositionDip(this);
                Left = Math.Round(_dragStartWindowDip.X + (cursor.X - _dragStartCursorDip.X));
                Top = Math.Round(_dragStartWindowDip.Y + (cursor.Y - _dragStartCursorDip.Y));
            }
        }
        else
        {
            var cursor = WindowInterop.GetCursorPositionDip(this);
            Left = Math.Round(_dragStartWindowDip.X + (cursor.X - _dragStartCursorDip.X));
            Top = Math.Round(_dragStartWindowDip.Y + (cursor.Y - _dragStartCursorDip.Y));
        }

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
            SaveWindowPosition();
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
        SaveWindowPosition();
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

        string mode = RuntimeModeHelper.Normalize(_config.RuntimeMode);
        var modeSub = new MenuItem { Header = RuntimeModeHelper.FormatMenuTitle(mode) };
        var superItem = new MenuItem { Header = "🚀 超级模式（含语音）", IsCheckable = true, IsChecked = mode == "super" };
        superItem.Click += (_, _) => RuntimeModeRequested?.Invoke("super");
        var minItem = new MenuItem { Header = "🪶 极简模式（省资源）", IsCheckable = true, IsChecked = mode == "minimal" };
        minItem.Click += (_, _) => RuntimeModeRequested?.Invoke("minimal");
        var ecoItem = new MenuItem { Header = "🌿 极省模式（隐藏桌宠）", IsCheckable = true, IsChecked = mode == "eco" };
        ecoItem.Click += (_, _) => RuntimeModeRequested?.Invoke("eco");
        modeSub.Items.Add(superItem);
        modeSub.Items.Add(minItem);
        modeSub.Items.Add(ecoItem);
        if (mode == "custom")
        {
            modeSub.Items.Add(new Separator());
            modeSub.Items.Add(new MenuItem { Header = "🎛️ 当前：自定义组合", IsCheckable = true, IsChecked = true, IsEnabled = false });
        }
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
        SaveWindowPosition();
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
        var stageVideoJs = StageVideoScript.Value;
        return stageVideoJs + "\n" + $$"""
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

          // Thin Windows bridge over shared AgyPetStageVideo (stage-video.js)
          let videoLayer = null;
          let canvas = null;
          let fallbackImg = null;

          function ensureVideoCanvas() {
            if (canvas) return canvas;
            const charStage = document.getElementById('character-stage');
            if (!charStage) return null;
            videoLayer = document.createElement('div');
            videoLayer.id = 'win-video-layer';
            canvas = document.createElement('canvas');
            canvas.id = 'win-video-canvas';
            fallbackImg = document.createElement('img');
            fallbackImg.id = 'win-fallback-img';
            videoLayer.appendChild(canvas);
            videoLayer.appendChild(fallbackImg);
            charStage.appendChild(videoLayer);
            return canvas;
          }

          window.agyWinVideoStage = window.AgyPetStageVideo.createPetStageController({
            baseUrl: 'https://agypet.local/daemon-proxy',
            ensureCanvas: ensureVideoCanvas,
            rendererOptions: { fadeDurationMs: 240, maxDpr: 2, minSize: 1, maxSize: 0 },
            onFallbackPreview: (previewUrl) => {
              if (!fallbackImg) return;
              if (previewUrl) {
                fallbackImg.src = previewUrl;
                fallbackImg.style.display = 'block';
              } else {
                fallbackImg.style.display = 'none';
              }
            },
            onVideoModeChange: (active) => {
              if (videoLayer) videoLayer.classList.toggle('active', !!active);
              ['live2d-layer', 'vrm-layer', 'sprite-layer'].forEach((id) => {
                const el = document.getElementById(id);
                if (el) el.style.visibility = active ? 'hidden' : '';
              });
            },
            onNonVideoPack: (packId, baseUrl) => {
              if (window.agyPet && window.agyPet.loadPack && packId) {
                window.agyPet.loadPack({ packId, baseUrl });
              }
            }
          });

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
