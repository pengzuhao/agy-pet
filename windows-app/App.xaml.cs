using System.Diagnostics;
using System.IO;
using System.Windows;
using AgyPet.Windows.Models;
using AgyPet.Windows.Services;
using AgyPet.Windows.Windows;
using Forms = System.Windows.Forms;

namespace AgyPet.Windows;

public partial class App : Application
{
    private const string SingleInstanceMutexName = @"Global\AgyPetWindowsSingleInstance";
    private const string ActivateSignalName = @"Global\AgyPetWindowsActivateSignal";

    private Mutex? _instanceMutex;
    private EventWaitHandle? _activateEvent;
    private CancellationTokenSource? _signalCts;

    private Process? _managedDaemonProcess;
    private DaemonClient? _daemon;
    private AudioPlaybackService? _audio;
    private TrayIconManager? _tray;
    private PetWindow? _petWindow;
    private BubbleWindow? _bubbleWindow;
    private SettingsWindow? _settingsWindow;

    private string _webDir = string.Empty;
    private AppConfig _config = new();
    private List<PackManifest> _packs = new();
    private List<PersonaInfo> _personas = new();
    private List<VoicePreset> _voices = new();
    private HealthResponse? _health;
    private VoiceRuntimeStatus? _voiceRuntime;
    private bool _showcaseActive;
    private string? _startupModeOverride;
    private bool _openSettingsOnStart;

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

        await EnsureDaemonRunningAsync();

        _bubbleWindow = new BubbleWindow();
        _petWindow = new PetWindow(_daemon, _webDir);
        _tray = new TrayIconManager();

        WireEvents();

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
        try { _signalCts?.Cancel(); } catch { }
        try { _activateEvent?.Set(); } catch { }
        try { _activateEvent?.Dispose(); } catch { }
        try { _signalCts?.Dispose(); } catch { }

        try { _tray?.Dispose(); } catch { }
        try { _audio?.Dispose(); } catch { }
        try { _daemon?.Dispose(); } catch { }

        StopManagedDaemon();

        if (_instanceMutex != null)
        {
            try { _instanceMutex.ReleaseMutex(); } catch { }
            try { _instanceMutex.Dispose(); } catch { }
            _instanceMutex = null;
        }

        base.OnExit(e);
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

        // Best-effort graceful HTTP shutdown so agy-petd cleanly tears down voice-engine process tree.
        try
        {
            using var http = new System.Net.Http.HttpClient { Timeout = TimeSpan.FromMilliseconds(1500) };
            using var req = new System.Net.Http.HttpRequestMessage(System.Net.Http.HttpMethod.Post, "http://127.0.0.1:17388/api/shutdown");
            http.Send(req);
        }
        catch
        {
            // Daemon may already be stopped.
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
            _bubbleWindow.ShowToast(mode == "minimal" ? "🪶 已切换至极简模式（省资源）" : "🚀 已切换至超级模式（全功能）");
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
            _bubbleWindow.ShowToast(mode == "minimal" ? "🪶 已切换至极简模式" : "🚀 已切换至超级模式");
        };
        _tray.VoiceSetupRequested += async () => await TriggerVoiceSetupAsync();
        _tray.VoiceUninstallRequested += async () => await TriggerVoiceUninstallAsync();
        _tray.SwitchPackRequested += async packId => await _daemon.PatchConfigAsync(new { packId });
        _tray.ToggleShowcaseRequested += async () => await ToggleShowcaseAsync();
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
        _daemon.ApprovalReceived += req => Dispatcher.BeginInvoke(() => _bubbleWindow.ShowApproval(req));
        _daemon.ApprovalResolvedReceived += res => Dispatcher.BeginInvoke(() => _bubbleWindow.ResolveApproval(res.RequestId));
        _daemon.AudioPlayReceived += ev =>
        {
            if (_audio != null && _config.TtsEnabled && !string.Equals(_config.RuntimeMode, "minimal", StringComparison.OrdinalIgnoreCase))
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
        if (configTask.Result != null) _config = configTask.Result;
        _packs = packsTask.Result;
        _personas = personasTask.Result;
        _voices = voicesTask.Result;
        _voiceRuntime = voiceRuntimeTask.Result;

        ApplyConfig(_config);

        var snap = await _daemon.GetStateAsync();
        if (snap != null)
        {
            ApplyStateSnapshot(snap);
        }
        else
        {
            SyncTrayAndSettings();
        }
    }

    private void ApplyStateSnapshot(StateSnapshot snap)
    {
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
    }

    private void ApplyConfig(AppConfig cfg)
    {
        _config = cfg;
        bool isMinimal = string.Equals(cfg.RuntimeMode, "minimal", StringComparison.OrdinalIgnoreCase);
        if (_audio != null)
        {
            _audio.IsMuted = isMinimal || !cfg.TtsEnabled;
            if (_audio.IsMuted) _audio.Stop();
        }

        _petWindow?.ApplyConfig(cfg, _packs);
        _bubbleWindow?.SetAntiScreenshare(cfg.AntiScreenshare);
        _bubbleWindow?.SetBubblePositionMode(cfg.BubblePosition);
        _bubbleWindow?.SetBubbleScale(cfg.BubbleScaleLinked ? cfg.Scale : cfg.BubbleScale);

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
            CollectBasicMetrics());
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

    private async Task TriggerVoiceUninstallAsync(bool removeModels = true)
    {
        if (_daemon == null) return;
        var res = await _daemon.UninstallVoiceRuntimeAsync(removeModels);
        if (res != null)
        {
            _voiceRuntime = res;
            SyncTrayAndSettings();
            _settingsWindow?.NotifyVoiceRuntimeStatus(res);
            _bubbleWindow?.ShowToast("🗑️ 本地语音引擎已卸载");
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
        _settingsWindow.RefreshCatalogRequested += async () => await RefreshCatalogAsync();
        _settingsWindow.VoiceSetupRequested += async (downloadModels, mirror) => await TriggerVoiceSetupAsync(downloadModels, mirror);
        _settingsWindow.VoiceUninstallRequested += async removeModels => await TriggerVoiceUninstallAsync(removeModels);
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;

        SyncTrayAndSettings();
        _settingsWindow.Show();
        _settingsWindow.Activate();
    }

    private void ShowAndFocusPet()
    {
        if (_petWindow == null) return;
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
        _petWindow?.Hide();
        _bubbleWindow?.Hide();
        SyncTrayAndSettings();
    }

    private void TogglePetVisibility()
    {
        if (_petWindow == null) return;
        if (_petWindow.IsVisible) HidePet();
        else ShowAndFocusPet();
    }

    private void QuitApplication()
    {
        Shutdown(0);
    }
}
