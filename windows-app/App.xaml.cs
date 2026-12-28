using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Threading;
using AgyPet.Windows.Models;
using AgyPet.Windows.Services;
using AgyPet.Windows.Windows;
using Forms = System.Windows.Forms;

namespace AgyPet.Windows;

public partial class App : Application
{
    private const string SingleInstanceMutexName = @"Global\AgyPetWindowsSingleInstance";
    private const string ActivateSignalName = @"Global\AgyPetWindowsActivateSignal";
    private const int PttHotkeyId = 0xA671;
    private const string PttHotkeyLabel = "Ctrl+Alt+Space";

    private Mutex? _instanceMutex;
    private EventWaitHandle? _activateEvent;
    private CancellationTokenSource? _signalCts;

    private Process? _managedDaemonProcess;
    private DaemonClient? _daemon;
    private AudioPlaybackService? _audio;
    private VoiceCaptureService? _voiceCapture;
    private HwndSource? _hotkeyHwndSource;
    private bool _hotkeyRegistered;
    private bool _isVoiceTranscribing;
    private CancellationTokenSource? _voiceFlowCts;
    private TrayIconManager? _tray;
    private PetWindow? _petWindow;
    private BubbleWindow? _bubbleWindow;
    private SettingsWindow? _settingsWindow;

    private string _webDir = string.Empty;
    private readonly object _configLock = new();
    private AppConfig _config = new();
    private List<PackManifest> _packs = new();
    private List<PersonaInfo> _personas = new();
    private List<VoicePreset> _voices = new();
    private HealthResponse? _health;
    private VoiceRuntimeStatus? _voiceRuntime;
    private StateSnapshot? _lastStateSnapshot;
    private TriageSnapshot _triage = TriageSnapshot.Empty();
    private readonly SemaphoreSlim _triageRefreshGate = new(1, 1);
    private DispatcherTimer? _triagePollTimer;
    private bool _showcaseActive;
    private string? _startupModeOverride;
    private bool _openSettingsOnStart;
    private long _captureSessionId;
    private bool _captureStopHandled;
    private bool _petHiddenByUser;
    private bool _petHiddenByConfig;
    private bool _isRelaunching;

    private AppConfig GetConfigSnapshot()
    {
        lock (_configLock)
        {
            return _config;
        }
    }

    private void SetConfigSnapshot(AppConfig cfg)
    {
        lock (_configLock)
        {
            _config = cfg;
        }
    }

    private static bool IsAudioPlaybackAllowed(AppConfig cfg)
    {
        return cfg.TtsEnabled && !RuntimeModeHelper.IsVoiceDisabledMode(cfg.RuntimeMode);
    }

    private static string FormatRuntimeModeToast(string mode) => RuntimeModeHelper.Normalize(mode) switch
    {
        "eco" => "🌿 已切换至极省模式（隐藏桌宠 · 仅警报与审批）",
        "minimal" => "🪶 已切换至极简模式（省资源 · 零语音进程）",
        _ => "🚀 已切换至超级模式（全功能 · 含语音）"
    };

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        ParseArgs(e.Args);

        bool createdNew;
        _instanceMutex = new Mutex(initiallyOwned: true, SingleInstanceMutexName, out createdNew);
        if (!createdNew)
        {
            SignalExistingInstance();
            Shutdown(0);
            return;
        }

        StartActivationSignalListener();

        _webDir = ResolveWebDirectory();
        if (string.IsNullOrEmpty(_webDir) || !Directory.Exists(_webDir))
        {
            MessageBox.Show(
                "未找到 AGY-Pet Web 资源目录（resources\\web\\pet.html）。请重新安装或从项目根目录构建。",
                "AGY-Pet 启动失败",
                MessageBoxButton.OK,
                MessageBoxImage.Error);
            Shutdown(1);
            return;
        }

        _daemon = new DaemonClient();
        _audio = new AudioPlaybackService(_daemon);
        _voiceCapture = new VoiceCaptureService();
        _voiceCapture.MaxDurationReached += () =>
        {
            var sessionId = Volatile.Read(ref _captureSessionId);
            Dispatcher.BeginInvoke(() => _ = StopAndTranscribeVoiceAsync(maxCapReached: true, expectedSessionId: sessionId));
        };

        await EnsureDaemonRunningAsync();

        _bubbleWindow = new BubbleWindow();
        _petWindow = new PetWindow(_daemon, _webDir);
        _tray = new TrayIconManager();

        WireEvents();
        RegisterGlobalHotkey();
        StartTriagePolling();

        _petWindow.Show();
        await RefreshCatalogAsync();
        _daemon.StartSse();

        if (_openSettingsOnStart)
        {
            OpenSettings("general");
        }
    }

    protected override void OnExit(ExitEventArgs e)
    {
        try { _triagePollTimer?.Stop(); } catch { }
        try { _voiceFlowCts?.Cancel(); } catch { }
        try { _voiceFlowCts?.Dispose(); } catch { }
        _voiceFlowCts = null;

        UnregisterGlobalHotkey();

        try { _signalCts?.Cancel(); } catch { }
        try { _activateEvent?.Set(); } catch { }
        try { _activateEvent?.Dispose(); } catch { }
        try { _signalCts?.Dispose(); } catch { }

        try { _voiceCapture?.Dispose(); } catch { }
        try { _tray?.Dispose(); } catch { }
        try { _audio?.Dispose(); } catch { }
        try { _daemon?.StopSse(); } catch { }

        // Must run BEFORE disposing _daemon so POST /api/shutdown uses _daemon's configured BaseUrl & auth.token.
        // Skip when relaunching: RelaunchApplication() already stopped the old daemon before spawning the new instance.
        if (!_isRelaunching)
        {
            StopManagedDaemon();
        }

        try { _daemon?.Dispose(); } catch { }
        try { _triageRefreshGate.Dispose(); } catch { }

        ReleaseInstanceMutex();

        base.OnExit(e);
    }

    private void ReleaseInstanceMutex()
    {
        if (_instanceMutex != null)
        {
            try { _instanceMutex.ReleaseMutex(); } catch { }
            try { _instanceMutex.Dispose(); } catch { }
            _instanceMutex = null;
        }
    }

    private void ParseArgs(string[] args)
    {
        for (int i = 0; i < args.Length; i++)
        {
            var arg = args[i];
            if ((arg.Equals("--mode", StringComparison.OrdinalIgnoreCase) || arg.Equals("-Mode", StringComparison.OrdinalIgnoreCase)) &&
                i + 1 < args.Length)
            {
                _startupModeOverride = args[++i].Trim();
            }
            else if (arg.Equals("--settings", StringComparison.OrdinalIgnoreCase) ||
                     arg.Equals("--open-settings", StringComparison.OrdinalIgnoreCase))
            {
                _openSettingsOnStart = true;
            }
        }
    }

    private static void SignalExistingInstance()
    {
        try
        {
            using var ev = EventWaitHandle.OpenExisting(ActivateSignalName);
            ev.Set();
        }
        catch
        {
            // Ignore if the existing instance has not created the signal yet.
        }
    }

    private void StartActivationSignalListener()
    {
        try
        {
            _activateEvent = new EventWaitHandle(false, EventResetMode.AutoReset, ActivateSignalName);
            _signalCts = new CancellationTokenSource();
            var ct = _signalCts.Token;
            Task.Run(() =>
            {
                while (!ct.IsCancellationRequested)
                {
                    if (_activateEvent.WaitOne(500) && !ct.IsCancellationRequested)
                    {
                        Dispatcher.BeginInvoke(ShowAndFocusPet);
                    }
                }
            }, ct);
        }
        catch
        {
            // Non-fatal.
        }
    }

    private async Task EnsureDaemonRunningAsync()
    {
        if (_daemon == null) return;

        var existingHealth = await _daemon.GetHealthAsync();
        if (existingHealth is { Ok: true })
        {
            _health = existingHealth;
            if (!string.IsNullOrWhiteSpace(_startupModeOverride))
            {
                await _daemon.SetRuntimeModeAsync(_startupModeOverride);
            }
            return;
        }

        var (daemonExe, repoRoot) = ResolveDaemonBinaryAndRepoRoot();
        if (string.IsNullOrEmpty(daemonExe) || !File.Exists(daemonExe))
        {
            return;
        }

        var args = new List<string>
        {
            "--parent-pid",
            Environment.ProcessId.ToString()
        };
        if (!string.IsNullOrEmpty(repoRoot) && Directory.Exists(repoRoot))
        {
            args.Add("--repo-root");
            args.Add(repoRoot);
        }
        if (!string.IsNullOrWhiteSpace(_startupModeOverride))
        {
            args.Add("--mode");
            args.Add(_startupModeOverride);
        }

        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = daemonExe,
                WorkingDirectory = !string.IsNullOrEmpty(repoRoot) ? repoRoot : (Path.GetDirectoryName(daemonExe) ?? AppContext.BaseDirectory),
                UseShellExecute = false,
                CreateNoWindow = true,
                WindowStyle = ProcessWindowStyle.Hidden
            };
            foreach (var a in args)
            {
                psi.ArgumentList.Add(a);
            }

            _managedDaemonProcess = Process.Start(psi);
        }
        catch (Exception ex)
        {
            Debug.WriteLine($"[AgyPet] Failed to spawn agy-petd.exe: {ex.Message}");
            return;
        }

        for (int i = 0; i < 20; i++)
        {
            await Task.Delay(250);
            var health = await _daemon.GetHealthAsync();
            if (health is { Ok: true })
            {
                _health = health;
                break;
            }
        }
    }

    private void StopManagedDaemon()
    {
        var proc = _managedDaemonProcess;
        _managedDaemonProcess = null;

        // Best-effort authenticated graceful HTTP shutdown so agy-petd cleanly tears down voice-engine process tree.
        if (proc != null || _daemon != null)
        {
            try
            {
                _daemon?.TryShutdownSync(1500);
            }
            catch
            {
                // Daemon may already be stopped.
            }
        }

        if (proc == null) return;

        try
        {
            if (!proc.HasExited && !proc.WaitForExit(1800))
            {
                proc.Kill(entireProcessTree: true);
                proc.WaitForExit(1500);
            }
        }
        catch
        {
            // Ignore shutdown races.
        }
        finally
        {
            try { proc.Dispose(); } catch { }
        }
    }

    private static (string? DaemonExe, string? RepoRoot) ResolveDaemonBinaryAndRepoRoot()
    {
        var baseDir = AppContext.BaseDirectory;

        // 1. Installed app bundle layout: <appDir>\bin\agy-petd.exe + <appDir>\resources\packs\
        var bundledExe = Path.Combine(baseDir, "bin", "agy-petd.exe");
        var bundledResources = Path.Combine(baseDir, "resources");
        if (File.Exists(bundledExe))
        {
            var repoArg = Directory.Exists(Path.Combine(bundledResources, "packs")) ? bundledResources : baseDir;
            return (bundledExe, repoArg);
        }

        var rootExe = Path.Combine(baseDir, "agy-petd.exe");
        if (File.Exists(rootExe))
        {
            var repoArg = Directory.Exists(Path.Combine(bundledResources, "packs")) ? bundledResources : baseDir;
            return (rootExe, repoArg);
        }

        // 2. Dev repo layout: walk upwards looking for daemon\bin\agy-petd.exe
        var dir = new DirectoryInfo(baseDir);
        for (int depth = 0; depth < 7 && dir != null; depth++)
        {
            var devExe = Path.Combine(dir.FullName, "daemon", "bin", "agy-petd.exe");
            if (File.Exists(devExe))
            {
                var repoArg = Directory.Exists(Path.Combine(dir.FullName, "packs")) ? dir.FullName : null;
                return (devExe, repoArg);
            }
            dir = dir.Parent;
        }

        return (null, null);
    }

    private static string ResolveWebDirectory()
    {
        var baseDir = AppContext.BaseDirectory;

        // 1. Installed app bundle layout: <appDir>\resources\web\pet.html
        var bundledWeb = Path.Combine(baseDir, "resources", "web");
        if (File.Exists(Path.Combine(bundledWeb, "pet.html")))
        {
            return bundledWeb;
        }

        // 2. Dev repo layout: walk upwards looking for app\Sources\AgyPetApp\Resources\web\pet.html
        var dir = new DirectoryInfo(baseDir);
        for (int depth = 0; depth < 7 && dir != null; depth++)
        {
            var devWeb = Path.Combine(dir.FullName, "app", "Sources", "AgyPetApp", "Resources", "web");
            if (File.Exists(Path.Combine(devWeb, "pet.html")))
            {
                return devWeb;
            }
            dir = dir.Parent;
        }

        return string.Empty;
    }

    private void WireEvents()
    {
        if (_daemon == null || _petWindow == null || _bubbleWindow == null || _tray == null) return;

        // PetWindow -> BubbleWindow & Daemon
        _petWindow.BoundsChanged += (bounds, workArea, isEdgeHidden, isVisible) =>
        {
            _bubbleWindow.UpdatePetAnchor(bounds, workArea, isEdgeHidden, isVisible);
        };
        _petWindow.InteractRequested += async (action, count) =>
        {
            await _daemon.InteractAsync(action, count);
        };
        _petWindow.MuteToggleRequested += async () =>
        {
            bool nextTts = !_config.TtsEnabled;
            await _daemon.PatchConfigAsync(new { ttsEnabled = nextTts });
            _bubbleWindow.ShowToast(nextTts ? "🔊 已开启语音播报" : "🔇 已静音");
        };
        _petWindow.OpenSettingsRequested += OpenSettings;
        _petWindow.HideRequested += HidePet;
        _petWindow.SwitchPackRequested += async packId =>
        {
            await _daemon.PatchConfigAsync(new { packId });
        };
        _petWindow.RuntimeModeRequested += async mode =>
        {
            await _daemon.SetRuntimeModeAsync(mode);
            ShowRuntimeModeCue(mode);
        };
        _petWindow.ToggleShowcaseRequested += async () => await ToggleShowcaseAsync();
        _petWindow.QuitRequested += QuitApplication;
        _petWindow.ScaleWheelDeltaRequested += async delta =>
        {
            double next = Math.Clamp(Math.Round(_config.Scale + delta, 2), 0.6, 2.0);
            _config.Scale = next;
            _petWindow.ApplyScale(next);
            if (_config.BubbleScaleLinked)
            {
                double ratio = _config.BubbleScaleRatio > 0 ? Math.Clamp(_config.BubbleScaleRatio, 0.30, 3.35) : 1.0;
                double nextBubble = Math.Clamp(Math.Round(next * ratio, 2), 0.6, 2.0);
                _config.BubbleScale = nextBubble;
                _bubbleWindow.SetBubbleScale(nextBubble);
                await _daemon.PatchConfigAsync(new { scale = next, bubbleScale = nextBubble, bubbleScaleRatio = ratio });
            }
            else
            {
                await _daemon.PatchConfigAsync(new { scale = next });
            }
        };
        _petWindow.AutonomousThoughtReceived += text =>
        {
            _bubbleWindow.ShowSpeechBubble(new BubblePayload
            {
                Id = $"thought-{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}",
                Text = text,
                Kind = "status",
                TtlMs = 5200
            });
        };
        _petWindow.AckTasksRequested += async () => await _daemon.AckTasksAsync();
        _petWindow.StopSpeechRequested += async () =>
        {
            _audio?.Stop();
            await _daemon.StopSpeechAsync();
        };

        // BubbleWindow -> Daemon
        _bubbleWindow.DismissSpeechRequested += async () =>
        {
            _audio?.Stop();
            await _daemon.StopSpeechAsync();
        };
        _bubbleWindow.ApprovalDecisionRequested += async (reqId, decision) =>
        {
            if (reqId.StartsWith("preview-", StringComparison.Ordinal))
            {
                var actionLabel = decision switch
                {
                    "allow" => "允许执行",
                    "deny" => "拒绝执行",
                    _ => "回到 IDE 处理"
                };
                _bubbleWindow.ShowToast($"✅ 审批预览演示：{actionLabel}", 2200);
                _petWindow?.SetPetState("idle", "neutral", _showcaseActive);
                return;
            }
            await _daemon.SendApprovalDecisionAsync(reqId, decision);
        };
        _bubbleWindow.AckTasksRequested += async () => await _daemon.AckTasksAsync();

        // TrayIconManager -> App
        _tray.ShowOrFocusPetRequested += ShowAndFocusPet;
        _tray.TogglePetVisibilityRequested += TogglePetVisibility;
        _tray.OpenSettingsRequested += OpenSettings;
        _tray.RuntimeModeRequested += async mode =>
        {
            await _daemon.SetRuntimeModeAsync(mode);
            ShowRuntimeModeCue(mode);
        };
        _tray.VoiceSetupRequested += async () => await TriggerVoiceSetupAsync();
        _tray.VoiceUninstallRequested += async () => await TriggerVoiceUninstallAsync(removeModels: true, keepRuntime: false);
        _tray.SwitchPackRequested += async packId => await _daemon.PatchConfigAsync(new { packId });
        _tray.ToggleShowcaseRequested += async () => await ToggleShowcaseAsync();
        _tray.ToggleVoiceInputRequested += async () => await ToggleVoiceInputAsync();
        _tray.TriageApprovalRequested += async (reqId, decision) => await HandleTriageApprovalAsync(reqId, decision);
        _tray.JumpToIdeRequested += HandleJumpToIde;
        _tray.RefreshTriageRequested += () => _ = RefreshTriageAsync();
        _tray.QuitRequested += QuitApplication;

        // Daemon SSE events -> UI Dispatcher
        _daemon.ConnectionChanged += connected => Dispatcher.BeginInvoke(async () =>
        {
            if (connected)
            {
                await RefreshCatalogAsync();
            }
            else
            {
                SyncTrayAndSettings();
            }
        });

        _daemon.StateReceived += snap => Dispatcher.BeginInvoke(() => ApplyStateSnapshot(snap));
        _daemon.ConfigReceived += cfg => Dispatcher.BeginInvoke(() => ApplyConfig(cfg));
        _daemon.BubbleReceived += bubble => Dispatcher.BeginInvoke(() => _bubbleWindow.ShowSpeechBubble(bubble));
        _daemon.ApprovalReceived += req => Dispatcher.BeginInvoke(() =>
        {
            _bubbleWindow.ShowApproval(req);
            _ = RefreshTriageAsync();
        });
        _daemon.ApprovalResolvedReceived += res => Dispatcher.BeginInvoke(() =>
        {
            _bubbleWindow.ResolveApproval(res.RequestId);
            _ = RefreshTriageAsync();
        });
        _daemon.AudioPlayReceived += ev =>
        {
            var cfg = GetConfigSnapshot();
            if (_audio != null && IsAudioPlaybackAllowed(cfg))
            {
                _ = _audio.PlayAsync(ev);
            }
        };
        _daemon.AudioStopReceived += _ => _audio?.Stop();
        _daemon.MotionPlayReceived += ev => Dispatcher.BeginInvoke(() => _petWindow.PlayMotion(ev.Clip, ev.Label));
        _daemon.LsStatusReceived += lsConnected => Dispatcher.BeginInvoke(() =>
        {
            if (_health != null) _health.LsConnected = lsConnected;
            _settingsWindow?.UpdateLsConnected(lsConnected);
        });
        _daemon.VoiceRuntimeReceived += vr => Dispatcher.BeginInvoke(() =>
        {
            _voiceRuntime = vr;
            SyncTrayAndSettings();
            _settingsWindow?.NotifyVoiceRuntimeStatus(vr);
            if (vr.Ready && string.Equals(vr.State, "ready", StringComparison.OrdinalIgnoreCase))
            {
                _bubbleWindow.ShowToast("🎙️ 本地语音引擎已就绪！");
            }
            else if (!string.IsNullOrWhiteSpace(vr.Error))
            {
                _bubbleWindow.ShowToast($"⚠️ 语音引擎异常：{vr.Error}", 3500);
            }
        });
        _daemon.LifecycleReceived += evt => Dispatcher.BeginInvoke(() => HandleLifecycleEvent(evt));
        _daemon.VoiceDetailCardReceived += card => Dispatcher.BeginInvoke(() => HandleVoiceDetailCard(card));
        _daemon.VoiceDegradedReceived += deg => Dispatcher.BeginInvoke(() => HandleVoiceDegraded(deg));
        _daemon.VoiceTurnDoneReceived += _ => Dispatcher.BeginInvoke(SyncTrayVoiceState);
        _daemon.QuotaReceived += quota => Dispatcher.BeginInvoke(() =>
        {
            if (_lastStateSnapshot != null)
            {
                _lastStateSnapshot.Quota = quota;
            }
        });
    }

    private void ShowRuntimeModeCue(string mode)
    {
        var msg = FormatRuntimeModeToast(mode);
        if (RuntimeModeHelper.Normalize(mode) == "eco")
        {
            _tray?.ShowBalloon("AGY-Pet 运行模式", msg, Forms.ToolTipIcon.Info);
        }
        else
        {
            _bubbleWindow?.ShowToast(msg);
        }
    }

    private void HandleLifecycleEvent(LifecycleEvent evt)
    {
        var action = (evt.Action ?? string.Empty).Trim().ToLowerInvariant();
        switch (action)
        {
            case "show_pet":
                ShowAndFocusPet();
                break;
            case "quit_app":
            case "stop":
                _daemon?.StopSse();
                QuitApplication();
                break;
            case "restart_daemon":
            case "restart":
                _ = HandleDaemonRestartAsync();
                break;
        }
    }

    private async Task HandleDaemonRestartAsync()
    {
        if (_managedDaemonProcess != null)
        {
            StopManagedDaemon();
            await EnsureDaemonRunningAsync();
        }
        await RefreshCatalogAsync();
    }

    private void HandleVoiceDetailCard(VoiceDetailCardEvent card)
    {
        var title = (card.Title ?? string.Empty).Trim();
        var summary = !string.IsNullOrWhiteSpace(card.VoiceSummary)
            ? card.VoiceSummary.Trim()
            : (card.MarkdownBody ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(title) && string.IsNullOrEmpty(summary)) return;

        var combined = string.IsNullOrEmpty(title)
            ? summary
            : (string.IsNullOrEmpty(summary) ? title : $"{title}：{summary}");
        if (combined.Length > 260)
        {
            combined = combined[..259] + "…";
        }
        ShowVoiceCue(combined, "chat", 10000);
    }

    private void HandleVoiceDegraded(VoiceDegradedEvent deg)
    {
        string msg;
        if (!string.IsNullOrWhiteSpace(deg.Message))
        {
            msg = deg.Message.Trim();
        }
        else if (!string.IsNullOrWhiteSpace(deg.Provider) && !string.IsNullOrWhiteSpace(deg.Fallback))
        {
            msg = string.IsNullOrWhiteSpace(deg.Reason)
                ? $"语音引擎已从 {deg.Provider} 降级为 {deg.Fallback}"
                : $"语音引擎已从 {deg.Provider} 降级为 {deg.Fallback}（{deg.Reason}）";
        }
        else if (!string.IsNullOrWhiteSpace(deg.Reason))
        {
            msg = deg.Reason.Trim();
        }
        else
        {
            msg = "本地语音引擎已降级";
        }
        ShowVoiceCue($"⚠️ {msg}", "error", 5000, Forms.ToolTipIcon.Warning);
    }

    private async Task RefreshCatalogAsync()
    {
        if (_daemon == null) return;

        var healthTask = _daemon.GetHealthAsync();
        var configTask = _daemon.GetConfigAsync();
        var packsTask = _daemon.GetPacksAsync();
        var personasTask = _daemon.GetPersonasAsync();
        var voicesTask = _daemon.GetVoicesAsync();
        var voiceRuntimeTask = _daemon.GetVoiceRuntimeAsync();

        await Task.WhenAll(healthTask, configTask, packsTask, personasTask, voicesTask, voiceRuntimeTask);

        _health = healthTask.Result;
        if (configTask.Result != null) SetConfigSnapshot(configTask.Result);
        _packs = packsTask.Result;
        _personas = personasTask.Result;
        _voices = voicesTask.Result;
        _voiceRuntime = voiceRuntimeTask.Result;

        ApplyConfig(GetConfigSnapshot());

        var snap = await _daemon.GetStateAsync();
        if (snap != null)
        {
            ApplyStateSnapshot(snap);
        }
        else
        {
            SyncTrayAndSettings();
        }

        await RefreshTriageAsync();
    }

    private void ApplyStateSnapshot(StateSnapshot snap)
    {
        var prevPending = _lastStateSnapshot?.PendingApprovals ?? -1;
        var prevActive = _lastStateSnapshot?.ActiveSessions?.Count ?? -1;
        var prevCompleted = _lastStateSnapshot?.CompletedTasks?.Count ?? -1;
        _lastStateSnapshot = snap;

        if (snap.Config != null)
        {
            ApplyConfig(snap.Config);
        }

        _showcaseActive = snap.ShowcaseActive;
        var emotion = snap.Bubble?.Emotion ?? "neutral";
        _petWindow?.SetPetState(snap.State, emotion, snap.ShowcaseActive);
        _petWindow?.UpdateTasks(snap.ActiveSessions, snap.PendingApprovals, snap.CompletedTasks);
        _bubbleWindow?.UpdateTaskStatus(snap.ActiveSessions, snap.PendingApprovals, snap.CompletedTasks);

        if (snap.Approval != null)
        {
            _bubbleWindow?.ShowApproval(snap.Approval);
        }
        else if (snap.Bubble != null && !string.IsNullOrWhiteSpace(snap.Bubble.Text))
        {
            _bubbleWindow?.ShowSpeechBubble(snap.Bubble);
        }

        _settingsWindow?.UpdateShowcaseActive(_showcaseActive);
        SyncTrayAndSettings();

        int curActive = snap.ActiveSessions?.Count ?? 0;
        int curCompleted = snap.CompletedTasks?.Count ?? 0;
        if (prevPending != snap.PendingApprovals || prevActive != curActive || prevCompleted != curCompleted)
        {
            _ = RefreshTriageAsync();
        }
    }

    private void ApplyConfig(AppConfig cfg)
    {
        SetConfigSnapshot(cfg);
        bool audioAllowed = IsAudioPlaybackAllowed(cfg);
        if (_audio != null)
        {
            _audio.IsMuted = !audioAllowed;
            if (_audio.IsMuted) _audio.Stop();
        }

        _petWindow?.ApplyConfig(cfg, _packs);

        if (!cfg.PetWindowEnabled)
        {
            _petHiddenByConfig = true;
            if (_petWindow != null && _petWindow.IsVisible)
            {
                _petWindow.Hide();
            }
        }
        else if (_petHiddenByConfig)
        {
            _petHiddenByConfig = false;
            if (!_petHiddenByUser && _petWindow != null && !_petWindow.IsVisible)
            {
                _petWindow.Show();
                _petWindow.NotifyBoundsChanged();
            }
        }

        _bubbleWindow?.SetAntiScreenshare(cfg.AntiScreenshare);
        _bubbleWindow?.SetBubblePositionMode(cfg.BubblePosition);

        double effectiveBubbleScale;
        if (cfg.BubbleScaleLinked)
        {
            double ratio = cfg.BubbleScaleRatio > 0 ? Math.Clamp(cfg.BubbleScaleRatio, 0.30, 3.35) : 1.0;
            effectiveBubbleScale = Math.Clamp(Math.Round(cfg.Scale * ratio, 2), 0.6, 2.0);
        }
        else
        {
            effectiveBubbleScale = Math.Clamp(cfg.BubbleScale > 0 ? cfg.BubbleScale : 1.0, 0.6, 2.0);
        }
        _bubbleWindow?.SetBubbleScale(effectiveBubbleScale);

        _settingsWindow?.UpdateConfig(cfg);
        SyncTrayAndSettings();
    }

    private void SyncTrayAndSettings()
    {
        bool connected = (_daemon?.IsConnected ?? false) || (_health?.Ok ?? false);
        bool petVisible = _petWindow?.IsVisible ?? false;

        _tray?.UpdateState(connected, petVisible, _showcaseActive, _config, _packs, _voiceRuntime);
        _settingsWindow?.UpdateData(
            _config,
            _personas,
            _voices,
            _packs,
            connected,
            _showcaseActive,
            _health,
            CollectBasicMetrics(),
            PttHotkeyLabel,
            _hotkeyRegistered);
    }

    private static WindowsSystemMetrics CollectBasicMetrics()
    {
        var power = Forms.SystemInformation.PowerStatus;
        bool hasBattery = power.BatteryChargeStatus != Forms.BatteryChargeStatus.NoSystemBattery &&
                          power.BatteryChargeStatus != Forms.BatteryChargeStatus.Unknown;
        int batteryPct = hasBattery ? Math.Clamp((int)Math.Round(power.BatteryLifePercent * 100), 0, 100) : 100;
        bool plugged = power.PowerLineStatus == Forms.PowerLineStatus.Online;
        bool charging = (power.BatteryChargeStatus & Forms.BatteryChargeStatus.Charging) != 0;

        return new WindowsSystemMetrics
        {
            DisplayCount = Math.Max(1, Forms.Screen.AllScreens.Length),
            HasBattery = hasBattery,
            BatteryPercent = batteryPct,
            IsPluggedIn = plugged,
            IsCharging = charging,
            IsOnline = System.Net.NetworkInformation.NetworkInterface.GetIsNetworkAvailable(),
            ActiveScene = "idle",
            Mood = "normal"
        };
    }

    private async Task ToggleShowcaseAsync()
    {
        if (_daemon == null) return;
        if (_showcaseActive)
        {
            await _daemon.StopShowcaseAsync();
        }
        else
        {
            await _daemon.StartShowcaseAsync();
        }
    }

    private async Task TriggerVoiceSetupAsync(bool downloadModels = true, string mirror = "auto")
    {
        if (_daemon == null) return;
        _bubbleWindow?.ShowToast("⬇️ 正在后台安装本地语音引擎…", 3000);
        var res = await _daemon.SetupVoiceRuntimeAsync(downloadModels, mirror);
        if (res != null)
        {
            _voiceRuntime = res;
            SyncTrayAndSettings();
            _settingsWindow?.NotifyVoiceRuntimeStatus(res);
            if (!string.IsNullOrWhiteSpace(res.Error))
            {
                _tray?.ShowBalloon("AGY-Pet 语音引擎", $"安装失败：{res.Error}", Forms.ToolTipIcon.Warning);
            }
        }
    }

    private async Task TriggerVoiceStopProcessAsync()
    {
        if (_daemon == null) return;
        var res = await _daemon.StopVoiceProcessAsync();
        if (res != null)
        {
            _voiceRuntime = res;
            SyncTrayAndSettings();
            _settingsWindow?.NotifyVoiceRuntimeStatus(res);
            _bubbleWindow?.ShowToast("⏹️ 本地语音进程已停止");
        }
    }

    private async Task TriggerVoiceWarmupProcessAsync()
    {
        if (_daemon == null) return;
        _bubbleWindow?.ShowToast("🔥 正在预热本地语音进程…", 2400);
        await _daemon.WarmupVoiceAsync("both");
        await RefreshVoiceRuntimeSnapshotAsync();
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(1200);
                await await Dispatcher.InvokeAsync(RefreshVoiceRuntimeSnapshotAsync);
                await Task.Delay(2300);
                await await Dispatcher.InvokeAsync(RefreshVoiceRuntimeSnapshotAsync);
            }
            catch
            {
                // Ignore if application is shutting down.
            }
        });
    }

    private async Task RefreshVoiceRuntimeSnapshotAsync()
    {
        if (_daemon == null) return;
        var vr = await _daemon.GetVoiceRuntimeAsync();
        if (vr != null)
        {
            _voiceRuntime = vr;
            SyncTrayAndSettings();
            _settingsWindow?.NotifyVoiceRuntimeStatus(vr);
        }
    }

    private async Task TriggerVoiceUninstallAsync(bool removeModels = true, bool keepRuntime = false)
    {
        if (_daemon == null) return;
        var res = await _daemon.UninstallVoiceRuntimeAsync(removeModels, keepRuntime);
        if (res != null)
        {
            _voiceRuntime = res;
            SyncTrayAndSettings();
            _settingsWindow?.NotifyVoiceRuntimeStatus(res);
            _bubbleWindow?.ShowToast(keepRuntime ? "🧹 模型缓存已清理（已保留运行环境）" : "🗑️ 本地语音引擎已卸载");
        }
    }

    private void OpenSettings(string tab)
    {
        if (_daemon == null) return;

        if (_settingsWindow != null)
        {
            if (_settingsWindow.WindowState == WindowState.Minimized)
            {
                _settingsWindow.WindowState = WindowState.Normal;
            }
            _settingsWindow.Activate();
            _settingsWindow.SelectTab(tab);
            return;
        }

        _settingsWindow = new SettingsWindow(_daemon, _webDir, tab);
        _settingsWindow.ConfigPatchRawRequested += async rawPatch =>
        {
            var updated = await _daemon.PatchConfigRawJsonAsync(rawPatch);
            if (updated != null)
            {
                ApplyConfig(updated);
            }
        };
        _settingsWindow.LiveScalePreviewRequested += scale =>
        {
            _config.Scale = Math.Clamp(Math.Round(scale, 2), 0.6, 2.0);
            _petWindow?.ApplyScale(_config.Scale);
            if (_config.BubbleScaleLinked)
            {
                double ratio = _config.BubbleScaleRatio > 0 ? Math.Clamp(_config.BubbleScaleRatio, 0.30, 3.35) : 1.0;
                double nextBubble = Math.Clamp(Math.Round(_config.Scale * ratio, 2), 0.6, 2.0);
                _config.BubbleScale = nextBubble;
                _bubbleWindow?.SetBubbleScale(nextBubble);
            }
        };
        _settingsWindow.LiveBubbleScalePreviewRequested += scale =>
        {
            double clamped = Math.Clamp(Math.Round(scale, 2), 0.6, 2.0);
            _config.BubbleScale = clamped;
            if (_config.Scale > 0)
            {
                _config.BubbleScaleRatio = Math.Clamp(Math.Round(clamped / _config.Scale, 3), 0.30, 3.35);
            }
            _bubbleWindow?.SetBubbleScale(clamped);
        };
        _settingsWindow.ToggleShowcaseRequested += async () => await ToggleShowcaseAsync();
        _settingsWindow.PlayMotionRequested += async (clip, label, packId) =>
        {
            _petWindow?.PlayMotion(clip, label);
            await _daemon.PlayMotionAsync(clip, label, packId);
        };
        _settingsWindow.PauseMotionPreviewRequested += (_, _) =>
        {
            _petWindow?.PauseMotionPreview();
        };
        _settingsWindow.ResumeMotionPreviewRequested += (clip, label, _) =>
        {
            _petWindow?.ResumeMotionPreview(clip, label);
        };
        _settingsWindow.StopMotionPreviewRequested += announce =>
        {
            _petWindow?.StopMotionPreview();
            if (announce)
            {
                _bubbleWindow?.ShowToast("已退出动作预览", 1600);
            }
        };
        _settingsWindow.TestApprovalRequested += () =>
        {
            var sample = new ApprovalRequest
            {
                RequestId = $"preview-{Guid.NewGuid():N}"[..14],
                AgentId = "antigravity",
                AgentName = "Antigravity",
                ToolName = "run_command",
                Summary = "高风险命令确认（界面预览）",
                Command = "git push origin main --force-with-lease",
                TimeoutSec = Math.Max(10, _config.ApprovalTimeoutSec),
                ConversationId = string.Empty
            };
            _petWindow?.SetPetState("approval", "worried", _showcaseActive);
            _bubbleWindow?.ShowApproval(sample);
        };
        _settingsWindow.ShowSystemMonitorRequested += () =>
        {
            var m = CollectBasicMetrics();
            var snap = _lastStateSnapshot?.SystemSnapshot;
            var parts = new List<string>();
            if (snap != null && (snap.CpuPercent > 0 || snap.MemPercent > 0))
            {
                parts.Add($"CPU {Math.Round(snap.CpuPercent)}%");
                parts.Add($"内存 {Math.Round(snap.MemPercent)}%");
            }
            if (m.HasBattery)
            {
                parts.Add($"电量 {m.BatteryPercent}%{(m.IsCharging ? " (充电中)" : "")}");
            }
            parts.Add($"显示器 {m.DisplayCount} 块");
            parts.Add(m.IsOnline ? "网络在线" : "网络离线");
            ShowVoiceCue($"🖥️ 系统感知：{string.Join(" · ", parts)}", "status", 6000);
        };
        _settingsWindow.ToastRequested += msg =>
        {
            if (!string.IsNullOrWhiteSpace(msg))
            {
                _bubbleWindow?.ShowToast(msg, 3200);
            }
        };
        _settingsWindow.RefreshCatalogRequested += async () => await RefreshCatalogAsync();
        _settingsWindow.VoiceSetupRequested += async (downloadModels, mirror) => await TriggerVoiceSetupAsync(downloadModels, mirror);
        _settingsWindow.VoiceStopProcessRequested += async () => await TriggerVoiceStopProcessAsync();
        _settingsWindow.VoiceWarmupProcessRequested += async () => await TriggerVoiceWarmupProcessAsync();
        _settingsWindow.VoiceUninstallRequested += async (removeModels, keepRuntime) => await TriggerVoiceUninstallAsync(removeModels, keepRuntime);
        _settingsWindow.RelaunchAppRequested += RelaunchApplication;
        _settingsWindow.QuitAppRequested += QuitApplication;
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;

        SyncTrayAndSettings();
        _settingsWindow.Show();
        _settingsWindow.Activate();
    }

    private void ShowAndFocusPet()
    {
        if (_petWindow == null) return;
        _petHiddenByUser = false;
        _petHiddenByConfig = false;
        var cfg = GetConfigSnapshot();
        if (!cfg.PetWindowEnabled && _daemon != null)
        {
            _ = _daemon.PatchConfigAsync(new { petWindowEnabled = true });
        }
        if (!_petWindow.IsVisible)
        {
            _petWindow.Show();
        }
        _petWindow.Activate();
        _petWindow.NotifyBoundsChanged();
        SyncTrayAndSettings();
    }

    private void HidePet()
    {
        _petHiddenByUser = true;
        _petWindow?.Hide();
        SyncTrayAndSettings();
    }

    private void TogglePetVisibility()
    {
        if (_petWindow == null) return;
        var cfg = GetConfigSnapshot();
        if (!cfg.PetWindowEnabled || !_petWindow.IsVisible)
        {
            ShowAndFocusPet();
        }
        else
        {
            HidePet();
        }
    }

    private void RelaunchApplication()
    {
        if (_isRelaunching) return;
        _isRelaunching = true;

        var exePath = Environment.ProcessPath;
        try { _daemon?.StopSse(); } catch { }
        StopManagedDaemon();
        ReleaseInstanceMutex();

        if (!string.IsNullOrWhiteSpace(exePath) && File.Exists(exePath))
        {
            try
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = exePath,
                    WorkingDirectory = Path.GetDirectoryName(exePath) ?? AppContext.BaseDirectory,
                    UseShellExecute = true
                });
            }
            catch (Exception ex)
            {
                Debug.WriteLine($"[AgyPet] Relaunch failed: {ex.Message}");
            }
        }

        Shutdown(0);
    }

    private void QuitApplication()
    {
        Shutdown(0);
    }

    // --- Global Push-to-Talk Hotkey & Voice Input Pipeline ---

    private void RegisterGlobalHotkey()
    {
        UnregisterGlobalHotkey();

        try
        {
            var parameters = new HwndSourceParameters("AgyPetGlobalHotkeyHost")
            {
                Width = 0,
                Height = 0,
                PositionX = 0,
                PositionY = 0,
                WindowStyle = 0,
                ParentWindow = WindowInterop.HwndMessage
            };

            _hotkeyHwndSource = new HwndSource(parameters);
            _hotkeyHwndSource.AddHook(HotkeyWndProc);

            uint modifiers = WindowInterop.ModControl | WindowInterop.ModAlt | WindowInterop.ModNoRepeat;
            _hotkeyRegistered = WindowInterop.RegisterHotKey(
                _hotkeyHwndSource.Handle,
                PttHotkeyId,
                modifiers,
                WindowInterop.VkSpace);

            if (!_hotkeyRegistered)
            {
                int err = Marshal.GetLastWin32Error();
                Debug.WriteLine($"[AgyPet] RegisterHotKey({PttHotkeyLabel}) failed (Win32 error {err}); tray Voice Input remains available.");
            }
        }
        catch (Exception ex)
        {
            _hotkeyRegistered = false;
            Debug.WriteLine($"[AgyPet] Failed to create global hotkey host window: {ex.Message}");
        }

        SyncTrayVoiceState();
    }

    private void UnregisterGlobalHotkey()
    {
        var source = _hotkeyHwndSource;
        _hotkeyHwndSource = null;

        if (source != null)
        {
            if (_hotkeyRegistered && source.Handle != IntPtr.Zero)
            {
                try { _ = WindowInterop.UnregisterHotKey(source.Handle, PttHotkeyId); } catch { }
            }
            try { source.RemoveHook(HotkeyWndProc); } catch { }
            try { source.Dispose(); } catch { }
        }

        _hotkeyRegistered = false;
    }

    private IntPtr HotkeyWndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == WindowInterop.WmHotkey && wParam == new IntPtr(PttHotkeyId))
        {
            handled = true;
            Dispatcher.BeginInvoke(() => _ = ToggleVoiceInputAsync());
        }
        return IntPtr.Zero;
    }

    private void SyncTrayVoiceState()
    {
        string state = _isVoiceTranscribing
            ? "transcribing"
            : (_voiceCapture?.IsRecording == true ? "recording" : "idle");
        _tray?.UpdateVoiceInputState(state, _hotkeyRegistered, PttHotkeyLabel);
    }

    private void ShowVoiceCue(string message, string kind = "status", int ttlMs = 5000, Forms.ToolTipIcon balloonIcon = Forms.ToolTipIcon.Info)
    {
        bool petVisible = _petWindow != null && _petWindow.IsVisible && !_petWindow.IsEdgePeekingHidden;
        if (petVisible && _bubbleWindow != null)
        {
            _bubbleWindow.ShowSpeechBubble(new BubblePayload
            {
                Id = $"voice-{DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()}",
                Text = message,
                Kind = kind,
                Emotion = kind == "error" ? "worried" : "neutral",
                TtlMs = ttlMs
            });
        }
        else
        {
            _tray?.ShowBalloon("AGY-Pet 语音输入", message, balloonIcon);
        }
    }

    private async Task ToggleVoiceInputAsync()
    {
        if (_daemon == null || _voiceCapture == null)
        {
            return;
        }

        if (_isVoiceTranscribing)
        {
            ShowVoiceCue("⏳ Transcribing...", "status", 3000);
            return;
        }

        if (_voiceCapture.IsRecording)
        {
            await StopAndTranscribeVoiceAsync(maxCapReached: false, expectedSessionId: Volatile.Read(ref _captureSessionId));
            return;
        }

        var cfg = GetConfigSnapshot();
        var normMode = RuntimeModeHelper.Normalize(cfg.RuntimeMode);
        if (normMode == "eco" || normMode == "minimal" || !cfg.SttEnabled || !cfg.CompanionEnabled)
        {
            string reason = normMode == "eco"
                ? "当前为极省模式，语音输入已关闭（可在设置中切换模式）"
                : normMode == "minimal"
                    ? "当前为极简模式，语音输入已关闭（可在设置中切换至超级模式）"
                    : !cfg.SttEnabled
                        ? "语音识别（STT）已在设置中关闭"
                        : "语音陪伴（Companion）已在设置中关闭";
            ShowVoiceCue($"🔇 {reason}", "status", 4200);
            return;
        }

        // Barge-in active speech before opening the mic and warm up STT/TTS in the background.
        _audio?.Stop();
        _ = _daemon.StopSpeechAsync();
        _ = _daemon.WarmupVoiceAsync();

        try
        {
            _voiceCapture.Start();
            Interlocked.Increment(ref _captureSessionId);
            _captureStopHandled = false;
            SyncTrayVoiceState();
            int listeningTtlMs = (VoiceCaptureService.MaxDurationSeconds + 5) * 1000;
            ShowVoiceCue($"🎙️ Listening... (再按 {PttHotkeyLabel} 发送)", "status", listeningTtlMs);
        }
        catch (Exception ex)
        {
            SyncTrayVoiceState();
            ShowVoiceCue($"⚠️ 麦克风不可用：{ex.Message}", "error", 6500, Forms.ToolTipIcon.Warning);
        }
    }

    private async Task StopAndTranscribeVoiceAsync(bool maxCapReached, long? expectedSessionId = null)
    {
        if (_daemon == null || _voiceCapture == null || _isVoiceTranscribing)
        {
            return;
        }

        if (expectedSessionId.HasValue && expectedSessionId.Value != Volatile.Read(ref _captureSessionId))
        {
            return;
        }

        if (_captureStopHandled)
        {
            return;
        }
        _captureStopHandled = true;

        byte[] wavBytes;
        try
        {
            wavBytes = _voiceCapture.StopAndExportWav();
        }
        catch (Exception ex)
        {
            SyncTrayVoiceState();
            ShowVoiceCue($"⚠️ 停止录音失败：{ex.Message}", "error", 6000, Forms.ToolTipIcon.Warning);
            return;
        }

        if (wavBytes.Length <= 44)
        {
            SyncTrayVoiceState();
            ShowVoiceCue("🎙️ 未录到有效语音，请检查麦克风后再试一次", "error", 4500, Forms.ToolTipIcon.Warning);
            return;
        }

        _isVoiceTranscribing = true;
        SyncTrayVoiceState();

        var cue = maxCapReached
            ? "⏳ 已达 60 秒录音上限 · Transcribing..."
            : "⏳ Transcribing...";
        ShowVoiceCue(cue, "status", 15000);

        _voiceFlowCts?.Cancel();
        _voiceFlowCts?.Dispose();
        _voiceFlowCts = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var ct = _voiceFlowCts.Token;

        try
        {
            var transcribe = await _daemon.TranscribeVoiceAsync(wavBytes, source: "ptt", sessionId: null, ct: ct);
            if (transcribe.Ok && transcribe.Filtered)
            {
                var notice = FormatFilteredVoiceNotice(transcribe.FilterReason);
                if (!string.IsNullOrEmpty(notice))
                {
                    ShowVoiceCue(notice, "status", 2400);
                }
                else
                {
                    _bubbleWindow?.HideSpeechBubble();
                }
                return;
            }
            if (!transcribe.Ok)
            {
                var err = string.IsNullOrWhiteSpace(transcribe.Error) ? "语音引擎暂不可用" : transcribe.Error;
                ShowVoiceCue($"⚠️ 语音识别失败：{err}", "error", 6500, Forms.ToolTipIcon.Warning);
                return;
            }

            var recognizedText = (transcribe.Text ?? string.Empty).Trim();
            if (string.IsNullOrEmpty(recognizedText))
            {
                ShowVoiceCue("🎙️ 没有听清你的语音内容，请靠近麦克风重试", "status", 4500);
                return;
            }

            ShowVoiceCue($"💬 “{recognizedText}”", "status", 4000);

            var sendRes = await _daemon.SendVoiceInputAsync(recognizedText, ct);
            if (!sendRes.Ok)
            {
                var err = string.IsNullOrWhiteSpace(sendRes.Error) ? "后台引擎未响应" : sendRes.Error;
                ShowVoiceCue($"⚠️ 发送语音指令失败：{err}", "error", 6500, Forms.ToolTipIcon.Warning);
            }
        }
        catch (OperationCanceledException)
        {
            ShowVoiceCue("⚠️ 语音识别已取消或超时", "error", 4500, Forms.ToolTipIcon.Warning);
        }
        catch (Exception ex)
        {
            ShowVoiceCue($"⚠️ 语音处理异常：{ex.Message}", "error", 6000, Forms.ToolTipIcon.Warning);
        }
        finally
        {
            _isVoiceTranscribing = false;
            SyncTrayVoiceState();
        }
    }

    // --- Triage Queue Sync & Tray Quick Actions ---

    private void StartTriagePolling()
    {
        _triagePollTimer?.Stop();
        _triagePollTimer = new DispatcherTimer
        {
            Interval = TimeSpan.FromSeconds(6)
        };
        _triagePollTimer.Tick += (_, _) =>
        {
            if (_daemon?.IsConnected == true)
            {
                _ = RefreshTriageAsync();
            }
        };
        _triagePollTimer.Start();
    }

    private async Task RefreshTriageAsync()
    {
        if (_daemon == null) return;
        bool acquired;
        try
        {
            acquired = _triageRefreshGate.Wait(0);
        }
        catch (ObjectDisposedException)
        {
            return;
        }
        if (!acquired)
        {
            return;
        }

        try
        {
            var snapshot = await _daemon.GetTriageAsync();
            if (!snapshot.Available && _lastStateSnapshot != null)
            {
                snapshot = BuildFallbackTriageFromState(_lastStateSnapshot);
            }

            _triage = snapshot;
            await Dispatcher.InvokeAsync(() => _tray?.UpdateTriage(_triage));
        }
        catch
        {
            // Keep last known triage snapshot on transient errors.
        }
        finally
        {
            try { _triageRefreshGate.Release(); } catch { }
        }
    }

    private static TriageSnapshot BuildFallbackTriageFromState(StateSnapshot state)
    {
        var fallback = new TriageSnapshot { Available = false };

        if (state.Approval != null && !string.IsNullOrWhiteSpace(state.Approval.RequestId))
        {
            fallback.NeedsYou.Add(new TriageItem
            {
                Id = state.Approval.RequestId,
                Agent = state.Approval.AgentId ?? string.Empty,
                AgentName = state.Approval.AgentName ?? state.Approval.AgentId ?? "Agent",
                Title = state.Approval.ToolName,
                Summary = !string.IsNullOrWhiteSpace(state.Approval.Summary)
                    ? state.Approval.Summary
                    : state.Approval.Command,
                RequestId = state.Approval.RequestId,
                CanApprove = true,
                ToolName = state.Approval.ToolName,
                Command = state.Approval.Command,
                ConversationId = state.Approval.ConversationId
            });
        }

        if (state.ActiveSessions != null)
        {
            foreach (var session in state.ActiveSessions)
            {
                if (string.Equals(session.Status, "approval", StringComparison.OrdinalIgnoreCase))
                {
                    bool alreadyPresent = !string.IsNullOrWhiteSpace(session.ConversationId) &&
                                          fallback.NeedsYou.Any(n => string.Equals(n.ConversationId, session.ConversationId, StringComparison.Ordinal));
                    if (!alreadyPresent)
                    {
                        fallback.NeedsYou.Add(new TriageItem
                        {
                            Id = session.ConversationId,
                            Agent = session.AgentId ?? string.Empty,
                            AgentName = session.AgentName ?? session.AgentId ?? "Agent",
                            Title = session.LastUserInput ?? string.Empty,
                            Summary = session.ApprovalSummary ?? session.LastTool ?? session.LastUserInput ?? "等待审批",
                            Workspace = session.Cwd ?? string.Empty,
                            CanApprove = false,
                            ToolName = session.LastTool ?? string.Empty,
                            ConversationId = session.ConversationId
                        });
                    }
                }
                else
                {
                    fallback.Working.Add(new TriageItem
                    {
                        Id = session.ConversationId,
                        Agent = session.AgentId ?? string.Empty,
                        AgentName = session.AgentName ?? session.AgentId ?? "Agent",
                        Title = session.LastUserInput ?? string.Empty,
                        Summary = session.LastUserInput ?? session.LastTool ?? "运行中",
                        Workspace = session.Cwd ?? string.Empty,
                        ToolName = session.LastTool ?? string.Empty,
                        ConversationId = session.ConversationId,
                        Status = session.Status
                    });
                }
            }
        }

        if (state.CompletedTasks != null)
        {
            foreach (var task in state.CompletedTasks)
            {
                var item = new TriageItem
                {
                    Id = task.ConversationId,
                    Agent = task.AgentId ?? string.Empty,
                    AgentName = task.AgentName ?? task.AgentId ?? "Agent",
                    Summary = task.Summary,
                    ConversationId = task.ConversationId,
                    Status = task.Status
                };
                if (string.Equals(task.Status, "error", StringComparison.OrdinalIgnoreCase))
                {
                    fallback.Errored.Add(item);
                }
                else
                {
                    fallback.Done.Add(item);
                }
            }
        }

        fallback.Counts = new TriageCounts
        {
            NeedsYou = fallback.NeedsYou.Count,
            Errored = fallback.Errored.Count,
            Working = fallback.Working.Count,
            Done = fallback.Done.Count,
            Total = fallback.NeedsYou.Count + fallback.Errored.Count + fallback.Working.Count + fallback.Done.Count
        };
        return fallback;
    }

    private async Task HandleTriageApprovalAsync(string requestId, string decision)
    {
        if (_daemon == null || string.IsNullOrWhiteSpace(requestId)) return;

        bool ok = await _daemon.ResolveApprovalAsync(requestId, decision);
        if (ok)
        {
            _bubbleWindow?.ResolveApproval(requestId);
            var msg = string.Equals(decision, "allow", StringComparison.OrdinalIgnoreCase)
                ? "✅ 已允许审批请求"
                : "❌ 已拒绝审批请求";
            ShowVoiceCue(msg, "status", 3000);
        }
        else
        {
            ShowVoiceCue("⚠️ 审批操作失败，请检查后台连接或该请求已过期", "error", 4500, Forms.ToolTipIcon.Warning);
        }

        await RefreshTriageAsync();
    }

    private static string FormatFilteredVoiceNotice(string? reason)
    {
        var norm = (reason ?? string.Empty).Trim().ToLowerInvariant();
        if (norm.Contains("speaker") || norm.Contains("bystander") || norm.Contains("owner"))
        {
            return "🎙️ 非当前说话人声纹，已忽略";
        }
        if (norm.Contains("silence") || norm.Contains("no_speech") || norm.Contains("short"))
        {
            return "🎙️ 未检测到有效人声，已忽略";
        }
        return "🎙️ 已忽略无效/过滤语音";
    }

    private void HandleJumpToIde(string agent, string workspace)
    {
        bool focused = WindowInterop.TryFocusAgentWindow(agent, workspace);
        if (!focused)
        {
            var suffix = string.IsNullOrWhiteSpace(agent) ? string.Empty : $" ({agent})";
            ShowVoiceCue($"⚠️ 未找到运行中的 IDE 窗口{suffix}", "error", 3500, Forms.ToolTipIcon.Warning);
        }
    }
}
