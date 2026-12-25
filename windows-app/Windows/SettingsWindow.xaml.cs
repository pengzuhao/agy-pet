using System.Diagnostics;
using System.IO;
using System.Text.Json;
using System.Windows;
using AgyPet.Windows.Models;
using AgyPet.Windows.Services;
using Microsoft.Web.WebView2.Core;
using Win32 = Microsoft.Win32;

namespace AgyPet.Windows.Windows;

public partial class SettingsWindow : Window
{
    private readonly DaemonClient _daemon;
    private readonly string _webDir;
    private bool _webReady;
    private string? _pendingTab;

    private AppConfig _config = new();
    private List<PersonaInfo> _personas = new();
    private List<VoicePreset> _voices = new();
    private List<PackManifest> _packs = new();
    private HealthResponse? _health;
    private bool _connected;
    private bool _showcaseActive;
    private WindowsSystemMetrics _metrics = new();

    public event Action<string>? ConfigPatchRawRequested;
    public event Action<double>? LiveScalePreviewRequested;
    public event Action<double>? LiveBubbleScalePreviewRequested;
    public event Action? ToggleShowcaseRequested;
    public event Action<string, string, string>? PlayMotionRequested;
    public event Action? RefreshCatalogRequested;
    public event Action<bool, string>? VoiceSetupRequested;
    public event Action? VoiceStopProcessRequested;
    public event Action? VoiceWarmupProcessRequested;
    public event Action<bool, bool>? VoiceUninstallRequested;
    public event Action? RelaunchAppRequested;
    public event Action? QuitAppRequested;

    public SettingsWindow(DaemonClient daemon, string webDir, string? initialTab = null)
    {
        _daemon = daemon;
        _webDir = webDir;
        _pendingTab = initialTab;

        InitializeComponent();
        Loaded += SettingsWindow_Loaded;
    }

    private async void SettingsWindow_Loaded(object sender, RoutedEventArgs e)
    {
        await InitializeWebViewAsync();
    }

    private async Task InitializeWebViewAsync()
    {
        try
        {
            var initScript = BuildSettingsInitScript(WebViewDaemonProxy.ProxyPrefix);
            var core = await WebViewDaemonProxy.InitializeAsync(SettingsWebView, _webDir, _daemon, initScript);

            core.WebMessageReceived += async (_, args) => await HandleWebMessageAsync(args.WebMessageAsJson);
            core.NavigationCompleted += (_, args) =>
            {
                if (!args.IsSuccess) return;
                _webReady = true;
                PushBootstrapState();
                FlushPendingTab();
            };

            SettingsWebView.Source = new Uri($"{WebViewDaemonProxy.VirtualOrigin}/settings.html");
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"[AgyPet] SettingsWindow WebView2 init failed: {ex.Message}");
        }
    }

    public void SelectTab(string tab)
    {
        if (string.IsNullOrWhiteSpace(tab)) return;
        _pendingTab = tab;
        FlushPendingTab();
    }

    public void UpdateData(
        AppConfig config,
        List<PersonaInfo> personas,
        List<VoicePreset> voices,
        List<PackManifest> packs,
        bool connected,
        bool showcaseActive,
        HealthResponse? health,
        WindowsSystemMetrics? metrics = null)
    {
        _config = config;
        _personas = personas;
        _voices = voices;
        _packs = packs;
        _connected = connected;
        _showcaseActive = showcaseActive;
        _health = health;
        if (metrics != null) _metrics = metrics;
        PushBootstrapState();
    }

    public void UpdateConfig(AppConfig config)
    {
        _config = config;
        if (!_webReady) return;
        var json = JsonSerializer.Serialize(config, DaemonJson.Options);
        EvalJs($"window.agySettings && window.agySettings.updateConfig && window.agySettings.updateConfig({json});");
    }

    public void UpdateShowcaseActive(bool active)
    {
        _showcaseActive = active;
        if (!_webReady) return;
        EvalJs($"window.agySettings && window.agySettings.setShowcaseActive && window.agySettings.setShowcaseActive({(active ? "true" : "false")});");
    }

    public void UpdateLsConnected(bool lsConnected)
    {
        if (_health != null) _health.LsConnected = lsConnected;
        if (!_webReady) return;
        EvalJs($"window.agySettings && window.agySettings.updateLSConnected && window.agySettings.updateLSConnected({(lsConnected ? "true" : "false")});");
    }

    public void NotifyVoiceRuntimeStatus(VoiceRuntimeStatus status)
    {
        if (!_webReady) return;
        var json = JsonSerializer.Serialize(status, DaemonJson.Options);
        EvalJs($"window.__applyVoiceRuntimeStatus && window.__applyVoiceRuntimeStatus({json}); window.agySettings && window.agySettings.onVoiceRuntimeUpdated && window.agySettings.onVoiceRuntimeUpdated({json});");
    }

    private void PushBootstrapState()
    {
        if (!_webReady) return;

        var hotkeys = new List<HotkeyStatus>
        {
            new() { Shortcut = "Ctrl + 滚轮", Label = "悬停桌宠无级缩放", Registered = true, Message = "已生效" },
            new() { Shortcut = "右键桌宠", Label = "快速互动 / 切换角色 / 运行模式", Registered = true, Message = "已生效" },
            new() { Shortcut = "贴边按住 2 秒", Label = "挂边半隐藏，悬停自动探头", Registered = true, Message = "已生效" }
        };

        var payload = new
        {
            config = _config,
            personas = _personas,
            voices = _voices,
            packs = _packs,
            connected = _connected,
            showcaseActive = _showcaseActive,
            health = _health,
            metrics = _metrics,
            hotkeys,
            baseUrl = WebViewDaemonProxy.ProxyPrefix
        };

        var json = JsonSerializer.Serialize(payload, DaemonJson.Options);
        EvalJs($"window.agySettings && window.agySettings.bootstrap && window.agySettings.bootstrap({json});");
    }

    private void FlushPendingTab()
    {
        if (!_webReady || string.IsNullOrWhiteSpace(_pendingTab)) return;
        var tab = _pendingTab;
        _pendingTab = null;
        var json = JsonSerializer.Serialize(tab);
        EvalJs($"window.agySettings && window.agySettings.selectTab && window.agySettings.selectTab({json});");
    }

    private async Task HandleWebMessageAsync(string rawJson)
    {
        try
        {
            using var doc = JsonDocument.Parse(rawJson);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var typeProp)) return;
            var msgType = typeProp.GetString() ?? string.Empty;

            switch (msgType)
            {
                case "ready":
                    PushBootstrapState();
                    FlushPendingTab();
                    break;

                case "closeSettings":
                    Close();
                    break;

                case "openExternal":
                case "openExternalURL":
                {
                    var urlStr = root.TryGetProperty("url", out var u) ? (u.GetString() ?? string.Empty).Trim() : string.Empty;
                    if (Uri.TryCreate(urlStr, UriKind.Absolute, out var uri) &&
                        (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps))
                    {
                        Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
                    }
                    break;
                }

                case "copyText":
                {
                    var text = root.TryGetProperty("text", out var t) ? (t.GetString() ?? string.Empty) : string.Empty;
                    if (!string.IsNullOrEmpty(text))
                    {
                        System.Windows.Clipboard.SetText(text);
                    }
                    break;
                }

                case "updateConfig":
                {
                    if (root.TryGetProperty("patch", out var patchElem))
                    {
                        ConfigPatchRawRequested?.Invoke(patchElem.GetRawText());
                    }
                    break;
                }

                case "previewScale":
                {
                    if (root.TryGetProperty("scale", out var sp))
                    {
                        LiveScalePreviewRequested?.Invoke(sp.GetDouble());
                    }
                    break;
                }

                case "previewBubbleScale":
                {
                    if (root.TryGetProperty("bubbleScale", out var bsp))
                    {
                        LiveBubbleScalePreviewRequested?.Invoke(bsp.GetDouble());
                    }
                    break;
                }

                case "toggleShowcase":
                    ToggleShowcaseRequested?.Invoke();
                    break;

                case "playMotion":
                {
                    var clip = root.TryGetProperty("clip", out var cp) ? (cp.GetString() ?? string.Empty) : string.Empty;
                    var label = root.TryGetProperty("label", out var lp) ? (lp.GetString() ?? clip) : clip;
                    var packId = root.TryGetProperty("packId", out var pp) ? (pp.GetString() ?? string.Empty) : string.Empty;
                    if (!string.IsNullOrWhiteSpace(clip))
                    {
                        PlayMotionRequested?.Invoke(clip, label, packId);
                    }
                    break;
                }

                case "audition":
                {
                    var voiceId = root.TryGetProperty("voiceId", out var vp) ? (vp.GetString() ?? _config.VoiceId) : _config.VoiceId;
                    var emotion = root.TryGetProperty("emotion", out var ep) ? (ep.GetString() ?? "tsundere") : "tsundere";
                    var text = root.TryGetProperty("text", out var tp) ? (tp.GetString() ?? "哼，才不是特意来陪你写代码的呢~") : "哼，才不是特意来陪你写代码的呢~";
                    var res = await _daemon.AuditionVoiceAsync(voiceId, emotion, text);
                    string msg = res.Ok
                        ? (res.Muted ? "当前为静音或极简模式，仅展示文字气泡" : (res.Degraded ? "本地语音引擎未就绪，已降级播放提示音" : "试听播报已发送"))
                        : (res.Error ?? "试听请求失败");
                    var arg = JsonSerializer.Serialize(new { ok = res.Ok, message = msg }, DaemonJson.Options);
                    EvalJs($"window.agySettings && window.agySettings.onAuditionDone && window.agySettings.onAuditionDone({arg});");
                    break;
                }

                case "resetSpeakerLock":
                {
                    var ok = await _daemon.ResetSpeakerLockAsync(null, "manual");
                    var msg = ok ? "已重置当前说话人声纹，下次开口将重新锁定" : "说话人声纹已本地重置";
                    var arg = JsonSerializer.Serialize(new { ok, message = msg }, DaemonJson.Options);
                    EvalJs($"window.agySettings && window.agySettings.onSpeakerLockResetDone && window.agySettings.onSpeakerLockResetDone({arg});");
                    break;
                }

                case "loadAgents":
                {
                    var raw = await _daemon.GetAgentsRawAsync();
                    if (!string.IsNullOrWhiteSpace(raw))
                    {
                        EvalJs($"window.agySettings && window.agySettings.onAgentsLoaded && window.agySettings.onAgentsLoaded({raw});");
                    }
                    else
                    {
                        var err = JsonSerializer.Serialize(new { error = "无法连接本地 agy-petd" });
                        EvalJs($"window.agySettings && window.agySettings.onAgentsLoaded && window.agySettings.onAgentsLoaded({err});");
                    }
                    break;
                }

                case "agentMutation":
                {
                    var agentId = root.TryGetProperty("agentId", out var ap) ? (ap.GetString() ?? string.Empty) : string.Empty;
                    var action = root.TryGetProperty("action", out var actp) ? (actp.GetString() ?? "install") : "install";
                    if (string.IsNullOrWhiteSpace(agentId)) break;

                    var res = await _daemon.MutateAgentAsync(agentId, action);
                    var msg = res.Ok
                        ? (res.Message ?? (action == "uninstall" ? "已卸载" : "接入成功"))
                        : (res.Error ?? "操作失败");
                    var doneJson = JsonSerializer.Serialize(new { agentId, ok = res.Ok, message = msg }, DaemonJson.Options);
                    EvalJs($"window.agySettings && window.agySettings.onAgentMutationDone && window.agySettings.onAgentMutationDone({doneJson});");

                    var raw = await _daemon.GetAgentsRawAsync();
                    if (!string.IsNullOrWhiteSpace(raw))
                    {
                        EvalJs($"window.agySettings && window.agySettings.onAgentsLoaded && window.agySettings.onAgentsLoaded({raw});");
                    }
                    break;
                }

                case "fetchPackCatalog":
                {
                    var raw = await _daemon.GetPackCatalogRawAsync();
                    if (!string.IsNullOrWhiteSpace(raw))
                    {
                        EvalJs($"window.agySettings && window.agySettings.onPackCatalogLoaded && window.agySettings.onPackCatalogLoaded({raw});");
                    }
                    break;
                }

                case "installPack":
                {
                    var packId = root.TryGetProperty("id", out var idp) ? (idp.GetString() ?? string.Empty)
                        : (root.TryGetProperty("packId", out var pidp) ? (pidp.GetString() ?? string.Empty) : string.Empty);
                    packId = packId.Trim();
                    if (string.IsNullOrEmpty(packId)) break;

                    var res = await _daemon.InstallPackAsync(packId);
                    var msg = res.Ok ? "角色包安装完成！" : (res.Error ?? "安装失败");
                    var doneJson = JsonSerializer.Serialize(new { packId, ok = res.Ok, message = msg }, DaemonJson.Options);
                    EvalJs($"window.agySettings && window.agySettings.onPackInstallDone && window.agySettings.onPackInstallDone({doneJson});");
                    if (res.Ok) RefreshCatalogRequested?.Invoke();
                    break;
                }

                case "refreshPacks":
                case "refreshCatalog":
                case "pack3DImported":
                    RefreshCatalogRequested?.Invoke();
                    break;

                case "pick3DModel":
                    await HandlePick3DModelAsync(root);
                    break;

                case "pickGeneralPack":
                    await HandlePickGeneralPackAsync(root);
                    break;

                case "pickVoiceFile":
                    await HandlePickVoiceFileAsync(root);
                    break;

                case "pickPersonaFile":
                    await HandlePickPersonaFileAsync();
                    break;

                case "testJealous":
                    await _daemon.InteractAsync("jealous", 1, "Cursor");
                    break;

                case "testApproval":
                    await _daemon.TriggerSystemEventAsync("overheat", "测试审批/状态提醒", force: true);
                    break;

                case "testSystemEvent":
                {
                    var evType = root.TryGetProperty("eventType", out var et) ? (et.GetString() ?? "overheat") : "overheat";
                    var detail = root.TryGetProperty("detail", out var dt) ? (dt.GetString() ?? string.Empty) : string.Empty;
                    await _daemon.TriggerSystemEventAsync(evType, detail, force: true);
                    break;
                }

                case "refreshQuota":
                    await _daemon.RefreshQuotaAsync();
                    break;

                case "fetchVoiceRuntime":
                case "voiceRuntimeStatus":
                {
                    var vr = await _daemon.GetVoiceRuntimeAsync();
                    if (vr != null) NotifyVoiceRuntimeStatus(vr);
                    break;
                }

                case "startVoiceSetup":
                case "voiceRuntimeSetup":
                {
                    bool downloadModels = !root.TryGetProperty("downloadModels", out var dm) || dm.GetBoolean();
                    string mirror = root.TryGetProperty("mirror", out var mp) && !string.IsNullOrWhiteSpace(mp.GetString())
                        ? mp.GetString()!
                        : "auto";
                    VoiceSetupRequested?.Invoke(downloadModels, mirror);
                    break;
                }

                case "startWindowDrag":
                {
                    try
                    {
                        if (System.Windows.Input.Mouse.LeftButton == System.Windows.Input.MouseButtonState.Pressed)
                        {
                            DragMove();
                        }
                    }
                    catch
                    {
                        // Ignore drag errors if button was already released.
                    }
                    break;
                }

                case "stopVoiceProcess":
                    VoiceStopProcessRequested?.Invoke();
                    break;

                case "warmupVoiceProcess":
                    VoiceWarmupProcessRequested?.Invoke();
                    break;

                case "uninstallVoiceRuntime":
                case "voiceRuntimeUninstall":
                {
                    bool removeModels = !root.TryGetProperty("removeModels", out var rm) || rm.GetBoolean();
                    bool keepRuntime = root.TryGetProperty("keepRuntime", out var kr) && kr.GetBoolean();
                    VoiceUninstallRequested?.Invoke(removeModels, keepRuntime);
                    break;
                }

                case "relaunchApp":
                    RelaunchAppRequested?.Invoke();
                    break;

                case "quitApp":
                    QuitAppRequested?.Invoke();
                    break;
            }
        }
        catch (Exception ex)
        {
            System.Diagnostics.Debug.WriteLine($"[AgyPet] Settings message error: {ex.Message}");
        }
    }

    private async Task HandlePick3DModelAsync(JsonElement root)
    {
        var dlg = new Win32.OpenFileDialog
        {
            Title = "选择本地 3D 模型文件（.vrm / .glb / .fbx）",
            Filter = "3D 模型 (*.vrm;*.glb;*.fbx)|*.vrm;*.glb;*.fbx|所有文件 (*.*)|*.*"
        };
        if (dlg.ShowDialog(this) != true || string.IsNullOrWhiteSpace(dlg.FileName)) return;

        var fileName = Path.GetFileName(dlg.FileName);
        var baseName = Path.GetFileNameWithoutExtension(dlg.FileName);
        var name = root.TryGetProperty("name", out var np) && !string.IsNullOrWhiteSpace(np.GetString()) ? np.GetString()! : baseName;
        var selfName = root.TryGetProperty("selfName", out var snp) && !string.IsNullOrWhiteSpace(snp.GetString()) ? snp.GetString()! : name;
        var archetype = root.TryGetProperty("archetype", out var ap) && !string.IsNullOrWhiteSpace(ap.GetString()) ? ap.GetString()! : "moe";
        var accessories = new List<string>();
        if (root.TryGetProperty("accessories", out var acc) && acc.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in acc.EnumerateArray())
            {
                var s = item.GetString();
                if (!string.IsNullOrWhiteSpace(s)) accessories.Add(s);
            }
        }

        var progJson = JsonSerializer.Serialize(new { busy = true, message = $"✨ 正在导入 3D 模型：{fileName}…" });
        EvalJs($"window.agySettings && window.agySettings.onImport3DProgress && window.agySettings.onImport3DProgress({progJson});");

        var res = await _daemon.Import3DPackAsync(dlg.FileName, name, selfName, archetype, accessories);
        var doneJson = JsonSerializer.Serialize(new
        {
            ok = res.Ok,
            packId = res.Pack?.Id,
            message = res.Ok ? $"🎉 导入成功！已切换至「{res.Pack?.Name ?? name}」" : (res.Error ?? "导入失败")
        }, DaemonJson.Options);
        EvalJs($"window.agySettings && window.agySettings.onImport3DDone && window.agySettings.onImport3DDone({doneJson});");
        if (res.Ok) RefreshCatalogRequested?.Invoke();
    }

    private async Task HandlePickGeneralPackAsync(JsonElement root)
    {
        var dlg = new Win32.OpenFileDialog
        {
            Title = "选择角色素材包（.zip / .mp4）",
            Filter = "角色素材包 (*.zip;*.mp4)|*.zip;*.mp4|所有文件 (*.*)|*.*"
        };
        if (dlg.ShowDialog(this) != true || string.IsNullOrWhiteSpace(dlg.FileName)) return;

        var fileName = Path.GetFileName(dlg.FileName);
        var baseName = Path.GetFileNameWithoutExtension(dlg.FileName);
        var name = root.TryGetProperty("name", out var np) && !string.IsNullOrWhiteSpace(np.GetString()) ? np.GetString()! : baseName;
        var archetype = root.TryGetProperty("archetype", out var ap) && !string.IsNullOrWhiteSpace(ap.GetString()) ? ap.GetString()! : "moe";

        var progJson = JsonSerializer.Serialize(new { busy = true, message = $"✨ 正在导入素材包：{fileName}…" });
        EvalJs($"window.agySettings && window.agySettings.onImport3DProgress && window.agySettings.onImport3DProgress({progJson});");

        var res = await _daemon.ImportGeneralPackAsync(dlg.FileName, name, archetype);
        var doneJson = JsonSerializer.Serialize(new
        {
            ok = res.Ok,
            packId = res.Pack?.Id,
            message = res.Ok ? $"🎉 导入成功！已切换至「{res.Pack?.Name ?? name}」" : (res.Error ?? "导入失败")
        }, DaemonJson.Options);
        EvalJs($"window.agySettings && window.agySettings.onImport3DDone && window.agySettings.onImport3DDone({doneJson});");
        if (res.Ok) RefreshCatalogRequested?.Invoke();
    }

    private async Task HandlePickVoiceFileAsync(JsonElement root)
    {
        var dlg = new Win32.OpenFileDialog
        {
            Title = "选择自定义音色参考音频（.wav）",
            Filter = "WAV 音频 (*.wav)|*.wav"
        };
        if (dlg.ShowDialog(this) != true || string.IsNullOrWhiteSpace(dlg.FileName)) return;

        var baseName = Path.GetFileNameWithoutExtension(dlg.FileName);
        var name = root.TryGetProperty("name", out var np) && !string.IsNullOrWhiteSpace(np.GetString()) ? np.GetString()! : baseName;
        var refText = root.TryGetProperty("refText", out var rtp) ? (rtp.GetString() ?? string.Empty) : string.Empty;
        var speed = root.TryGetProperty("speed", out var sp) ? sp.GetDouble() : 1.0;
        var archetype = root.TryGetProperty("archetype", out var ap) && !string.IsNullOrWhiteSpace(ap.GetString()) ? ap.GetString()! : "moe";

        var res = await _daemon.ImportVoiceAsync(dlg.FileName, name, refText, speed, archetype);
        var doneJson = JsonSerializer.Serialize(new
        {
            kind = "voice",
            ok = res.Ok,
            message = res.Ok ? $"🎉 已导入自定义音色「{name}」并激活！" : (res.Error ?? "导入失败")
        }, DaemonJson.Options);
        EvalJs($"window.agySettings && window.agySettings.onCustomImportResult && window.agySettings.onCustomImportResult({doneJson});");
        if (res.Ok) RefreshCatalogRequested?.Invoke();
    }

    private async Task HandlePickPersonaFileAsync()
    {
        var dlg = new Win32.OpenFileDialog
        {
            Title = "选择自定义性格配置文件（.json）",
            Filter = "JSON 性格配置 (*.json)|*.json"
        };
        if (dlg.ShowDialog(this) != true || string.IsNullOrWhiteSpace(dlg.FileName)) return;

        var res = await _daemon.ImportPersonaAsync(dlg.FileName);
        var doneJson = JsonSerializer.Serialize(new
        {
            kind = "persona",
            ok = res.Ok,
            message = res.Ok ? "🎉 自定义性格已导入并激活！" : (res.Error ?? "导入失败")
        }, DaemonJson.Options);
        EvalJs($"window.agySettings && window.agySettings.onCustomImportResult && window.agySettings.onCustomImportResult({doneJson});");
        if (res.Ok) RefreshCatalogRequested?.Invoke();
    }

    private void EvalJs(string script)
    {
        if (!_webReady || SettingsWebView.CoreWebView2 == null) return;
        _ = SettingsWebView.CoreWebView2.ExecuteScriptAsync(script);
    }

    protected override void OnClosed(EventArgs e)
    {
        _webReady = false;
        try { SettingsWebView.Dispose(); } catch { }
        base.OnClosed(e);
    }

    private static string BuildSettingsInitScript(string daemonBaseUrl)
    {
        var escapedUrl = JsonSerializer.Serialize(daemonBaseUrl);
        return $$"""
        (function() {
          window.__AGY_PET_DAEMON_URL__ = {{escapedUrl}};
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
        })();
        """;
    }
}
