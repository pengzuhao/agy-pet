using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using AgyPet.Windows.Models;

namespace AgyPet.Windows.Services;

public sealed class DaemonClient : IDisposable
{
    public const string DefaultBaseUrl = "http://127.0.0.1:17388";

    private readonly object _tokenLock = new();
    private string? _cachedToken;
    private string? _cachedTokenPath;
    private DateTime _cachedTokenMtimeUtc = DateTime.MinValue;

    private readonly HttpClient _http;
    private readonly HttpClient _sseHttp;
    private CancellationTokenSource? _sseCts;
    private Task? _sseTask;
    private bool _isConnected;

    public string BaseUrl { get; }
    public bool IsConnected => _isConnected;

    public event Action<bool>? ConnectionChanged;
    public event Action<StateSnapshot>? StateReceived;
    public event Action<AppConfig>? ConfigReceived;
    public event Action<BubblePayload>? BubbleReceived;
    public event Action<ApprovalRequest>? ApprovalReceived;
    public event Action<ApprovalResolved>? ApprovalResolvedReceived;
    public event Action<AudioPlayEvent>? AudioPlayReceived;
    public event Action<AudioStopEvent>? AudioStopReceived;
    public event Action<MotionPlayEvent>? MotionPlayReceived;
    public event Action<bool>? LsStatusReceived;
    public event Action<VoiceRuntimeStatus>? VoiceRuntimeReceived;

    public DaemonClient(string? baseUrl = null)
    {
        var resolved = string.IsNullOrWhiteSpace(baseUrl)
            ? Environment.GetEnvironmentVariable("AGY_PET_DAEMON_URL")
            : baseUrl;
        BaseUrl = (string.IsNullOrWhiteSpace(resolved) ? DefaultBaseUrl : resolved).TrimEnd('/');

        _http = new HttpClient(new DaemonAuthHandler(this, new HttpClientHandler()))
        {
            BaseAddress = new Uri(BaseUrl),
            Timeout = TimeSpan.FromSeconds(30)
        };

        _sseHttp = new HttpClient
        {
            BaseAddress = new Uri(BaseUrl),
            Timeout = Timeout.InfiniteTimeSpan
        };
    }

    private static string ResolveAuthTokenPath()
    {
        var explicitPath = Environment.GetEnvironmentVariable("AGY_PET_AUTH_TOKEN_PATH")?.Trim();
        if (!string.IsNullOrEmpty(explicitPath))
        {
            return explicitPath;
        }
        var dataDir = Environment.GetEnvironmentVariable("AGY_PET_DATA_DIR")?.Trim();
        if (!string.IsNullOrEmpty(dataDir))
        {
            return Path.Combine(dataDir, "auth.token");
        }
        var appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
        return Path.Combine(appData, "agy-pet", "auth.token");
    }

    public string? GetAuthToken(bool forceReload = false)
    {
        var path = ResolveAuthTokenPath();
        DateTime mtimeUtc = DateTime.MinValue;
        try
        {
            if (File.Exists(path))
            {
                mtimeUtc = File.GetLastWriteTimeUtc(path);
            }
        }
        catch
        {
            // Ignore transient stat failure.
        }

        lock (_tokenLock)
        {
            if (!forceReload &&
                string.Equals(_cachedTokenPath, path, StringComparison.OrdinalIgnoreCase) &&
                !string.IsNullOrEmpty(_cachedToken) &&
                _cachedTokenMtimeUtc == mtimeUtc &&
                mtimeUtc != DateTime.MinValue)
            {
                return _cachedToken;
            }
        }

        string? loaded = null;
        try
        {
            if (File.Exists(path))
            {
                var raw = File.ReadAllText(path, Encoding.UTF8).Trim();
                if (!string.IsNullOrEmpty(raw))
                {
                    loaded = raw;
                }
            }
        }
        catch
        {
            loaded = null;
        }

        lock (_tokenLock)
        {
            _cachedToken = loaded;
            _cachedTokenPath = path;
            _cachedTokenMtimeUtc = mtimeUtc;
        }
        return loaded;
    }

    private sealed class DaemonAuthHandler : DelegatingHandler
    {
        private readonly DaemonClient _owner;

        public DaemonAuthHandler(DaemonClient owner, HttpMessageHandler innerHandler)
            : base(innerHandler)
        {
            _owner = owner;
        }

        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            byte[]? bodyBytes = null;
            List<KeyValuePair<string, IEnumerable<string>>>? contentHeaders = null;
            if (request.Content != null)
            {
                bodyBytes = await request.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
                contentHeaders = new List<KeyValuePair<string, IEnumerable<string>>>();
                foreach (var h in request.Content.Headers)
                {
                    contentHeaders.Add(new KeyValuePair<string, IEnumerable<string>>(h.Key, h.Value.ToArray()));
                }
                var buffered = new ByteArrayContent(bodyBytes);
                foreach (var h in contentHeaders)
                {
                    buffered.Headers.TryAddWithoutValidation(h.Key, h.Value);
                }
                request.Content = buffered;
            }

            var token = _owner.GetAuthToken(forceReload: false);
            if (!string.IsNullOrEmpty(token))
            {
                request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            }

            var resp = await base.SendAsync(request, cancellationToken).ConfigureAwait(false);
            if (resp.StatusCode != HttpStatusCode.Unauthorized)
            {
                return resp;
            }

            var refreshed = _owner.GetAuthToken(forceReload: true);
            if (string.IsNullOrEmpty(refreshed))
            {
                return resp;
            }

            resp.Dispose();
            using var retry = CloneRequest(request, bodyBytes, contentHeaders, refreshed);
            return await base.SendAsync(retry, cancellationToken).ConfigureAwait(false);
        }

        private static HttpRequestMessage CloneRequest(
            HttpRequestMessage original,
            byte[]? bodyBytes,
            List<KeyValuePair<string, IEnumerable<string>>>? contentHeaders,
            string bearerToken)
        {
            var clone = new HttpRequestMessage(original.Method, original.RequestUri)
            {
                Version = original.Version,
                VersionPolicy = original.VersionPolicy
            };
            foreach (var h in original.Headers)
            {
                if (h.Key.Equals("Authorization", StringComparison.OrdinalIgnoreCase)) continue;
                clone.Headers.TryAddWithoutValidation(h.Key, h.Value);
            }
            clone.Headers.Authorization = new AuthenticationHeaderValue("Bearer", bearerToken);
            if (bodyBytes != null)
            {
                var content = new ByteArrayContent(bodyBytes);
                if (contentHeaders != null)
                {
                    foreach (var h in contentHeaders)
                    {
                        content.Headers.TryAddWithoutValidation(h.Key, h.Value);
                    }
                }
                clone.Content = content;
            }
            return clone;
        }
    }

    public void StartSse()
    {
        if (_sseTask != null) return;
        _sseCts = new CancellationTokenSource();
        _sseTask = Task.Run(() => RunSseLoopAsync(_sseCts.Token));
    }

    public void StopSse()
    {
        if (_sseCts == null) return;
        try { _sseCts.Cancel(); } catch { }
        _sseCts.Dispose();
        _sseCts = null;
        _sseTask = null;
    }

    private void SetConnected(bool connected)
    {
        if (_isConnected == connected) return;
        _isConnected = connected;
        ConnectionChanged?.Invoke(connected);
    }

    private async Task RunSseLoopAsync(CancellationToken ct)
    {
        int backoffMs = 1000;
        const int maxBackoffMs = 15000;

        while (!ct.IsCancellationRequested)
        {
            try
            {
                HttpResponseMessage? resp = null;
                try
                {
                    using (var req = BuildSseRequest(forceReloadToken: false))
                    {
                        resp = await _sseHttp.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
                    }
                    if (resp.StatusCode == HttpStatusCode.Unauthorized)
                    {
                        resp.Dispose();
                        resp = null;
                        using var retryReq = BuildSseRequest(forceReloadToken: true);
                        resp = await _sseHttp.SendAsync(retryReq, HttpCompletionOption.ResponseHeadersRead, ct);
                    }
                    resp.EnsureSuccessStatusCode();

                    backoffMs = 1000;
                    SetConnected(true);

                    await using var stream = await resp.Content.ReadAsStreamAsync(ct);
                    using var reader = new StreamReader(stream, Encoding.UTF8);

                    string eventType = "message";
                    var dataBuilder = new StringBuilder();

                    while (!ct.IsCancellationRequested)
                    {
                        var line = await reader.ReadLineAsync(ct);
                        if (line == null) break;

                        if (line.Length == 0)
                        {
                            if (dataBuilder.Length > 0)
                            {
                                var payload = dataBuilder.ToString().TrimEnd('\r', '\n');
                                DispatchSseEvent(eventType, payload);
                                dataBuilder.Clear();
                            }
                            eventType = "message";
                            continue;
                        }

                        if (line.StartsWith(':'))
                        {
                            continue; // Keepalive comment
                        }

                        if (line.StartsWith("event:", StringComparison.OrdinalIgnoreCase))
                        {
                            eventType = line[6..].Trim();
                        }
                        else if (line.StartsWith("data:", StringComparison.OrdinalIgnoreCase))
                        {
                            if (dataBuilder.Length > 0) dataBuilder.Append('\n');
                            dataBuilder.Append(line[5..].TrimStart());
                        }
                    }
                }
                finally
                {
                    resp?.Dispose();
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }
            catch
            {
                SetConnected(false);
            }

            if (ct.IsCancellationRequested) break;

            try
            {
                await Task.Delay(backoffMs, ct);
            }
            catch (OperationCanceledException)
            {
                break;
            }

            backoffMs = Math.Min(maxBackoffMs, backoffMs * 2);
        }
    }

    private HttpRequestMessage BuildSseRequest(bool forceReloadToken)
    {
        var req = new HttpRequestMessage(HttpMethod.Get, "/api/events");
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("text/event-stream"));
        var token = GetAuthToken(forceReload: forceReloadToken);
        if (!string.IsNullOrEmpty(token))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        }
        return req;
    }

    private void DispatchSseEvent(string eventType, string rawJson)
    {
        if (string.IsNullOrWhiteSpace(rawJson)) return;
        try
        {
            switch (eventType)
            {
                case "state":
                {
                    var snap = JsonSerializer.Deserialize<StateSnapshot>(rawJson, DaemonJson.Options);
                    if (snap != null) StateReceived?.Invoke(snap);
                    break;
                }
                case "config":
                {
                    var cfg = JsonSerializer.Deserialize<AppConfig>(rawJson, DaemonJson.Options);
                    if (cfg != null) ConfigReceived?.Invoke(cfg);
                    break;
                }
                case "bubble":
                {
                    var bubble = JsonSerializer.Deserialize<BubblePayload>(rawJson, DaemonJson.Options);
                    if (bubble != null) BubbleReceived?.Invoke(bubble);
                    break;
                }
                case "approval":
                {
                    var req = JsonSerializer.Deserialize<ApprovalRequest>(rawJson, DaemonJson.Options);
                    if (req != null) ApprovalReceived?.Invoke(req);
                    break;
                }
                case "approval_resolved":
                {
                    var res = JsonSerializer.Deserialize<ApprovalResolved>(rawJson, DaemonJson.Options);
                    if (res != null) ApprovalResolvedReceived?.Invoke(res);
                    break;
                }
                case "audio_play":
                {
                    var ev = JsonSerializer.Deserialize<AudioPlayEvent>(rawJson, DaemonJson.Options);
                    if (ev != null) AudioPlayReceived?.Invoke(ev);
                    break;
                }
                case "audio_stop":
                {
                    var ev = JsonSerializer.Deserialize<AudioStopEvent>(rawJson, DaemonJson.Options);
                    if (ev != null) AudioStopReceived?.Invoke(ev);
                    break;
                }
                case "motion_play":
                {
                    var ev = JsonSerializer.Deserialize<MotionPlayEvent>(rawJson, DaemonJson.Options);
                    if (ev != null) MotionPlayReceived?.Invoke(ev);
                    break;
                }
                case "ls_status":
                {
                    using var doc = JsonDocument.Parse(rawJson);
                    if (doc.RootElement.TryGetProperty("lsConnected", out var prop))
                    {
                        LsStatusReceived?.Invoke(prop.GetBoolean());
                    }
                    break;
                }
                case "voice_setup_progress":
                case "voice_runtime":
                {
                    var vr = JsonSerializer.Deserialize<VoiceRuntimeStatus>(rawJson, DaemonJson.Options);
                    if (vr != null) VoiceRuntimeReceived?.Invoke(vr);
                    break;
                }
            }
        }
        catch
        {
            // Ignore malformed SSE payload so listener stays alive.
        }
    }

    // --- Core Read Endpoints ---

    public async Task<HealthResponse?> GetHealthAsync(CancellationToken ct = default)
    {
        try
        {
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromSeconds(2));
            var resp = await _http.GetAsync("/api/health", cts.Token);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadFromJsonAsync<HealthResponse>(DaemonJson.Options, cts.Token);
        }
        catch
        {
            return null;
        }
    }

    public async Task<StateSnapshot?> GetStateAsync(CancellationToken ct = default)
    {
        try
        {
            return await _http.GetFromJsonAsync<StateSnapshot>("/api/state", DaemonJson.Options, ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<AppConfig?> GetConfigAsync(CancellationToken ct = default)
    {
        try
        {
            return await _http.GetFromJsonAsync<AppConfig>("/api/config", DaemonJson.Options, ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<AppConfig?> PatchConfigAsync(object patch, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/config", patch, DaemonJson.Options, ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadFromJsonAsync<AppConfig>(DaemonJson.Options, ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<AppConfig?> PatchConfigRawJsonAsync(string patchJson, CancellationToken ct = default)
    {
        try
        {
            using var content = new StringContent(patchJson, Encoding.UTF8, "application/json");
            using var resp = await _http.PostAsync("/api/config", content, ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadFromJsonAsync<AppConfig>(DaemonJson.Options, ct);
        }
        catch
        {
            return null;
        }
    }

    public Task<AppConfig?> SetRuntimeModeAsync(string mode, CancellationToken ct = default)
    {
        bool tts = !string.Equals(mode, "minimal", StringComparison.OrdinalIgnoreCase);
        return PatchConfigAsync(new { runtimeMode = mode, ttsEnabled = tts }, ct);
    }

    public async Task<List<PackManifest>> GetPacksAsync(CancellationToken ct = default)
    {
        try
        {
            var list = await _http.GetFromJsonAsync<List<PackManifest>>("/api/packs", DaemonJson.Options, ct);
            return list ?? new List<PackManifest>();
        }
        catch
        {
            return new List<PackManifest>();
        }
    }

    public async Task<PackCatalogResponse> GetPackCatalogAsync(CancellationToken ct = default)
    {
        try
        {
            var res = await _http.GetFromJsonAsync<PackCatalogResponse>("/api/packs/catalog", DaemonJson.Options, ct);
            return res ?? new PackCatalogResponse();
        }
        catch
        {
            return new PackCatalogResponse();
        }
    }

    public async Task<string?> GetPackCatalogRawAsync(CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.GetAsync("/api/packs/catalog", ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsStringAsync(ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<ApiActionResult> InstallPackAsync(string packId, CancellationToken ct = default)
    {
        try
        {
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(ct);
            cts.CancelAfter(TimeSpan.FromMinutes(5));
            using var resp = await _http.PostAsJsonAsync("/api/packs/install", new { id = packId }, DaemonJson.Options, cts.Token);
            var body = await resp.Content.ReadAsStringAsync(cts.Token);
            var parsed = string.IsNullOrWhiteSpace(body)
                ? null
                : JsonSerializer.Deserialize<ApiActionResult>(body, DaemonJson.Options);
            if (parsed != null)
            {
                parsed.Ok = resp.IsSuccessStatusCode && parsed.Ok;
                return parsed;
            }
            return new ApiActionResult { Ok = resp.IsSuccessStatusCode, Error = resp.IsSuccessStatusCode ? null : $"HTTP {(int)resp.StatusCode}" };
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<List<PersonaInfo>> GetPersonasAsync(CancellationToken ct = default)
    {
        try
        {
            var list = await _http.GetFromJsonAsync<List<PersonaInfo>>("/api/personas", DaemonJson.Options, ct);
            return list ?? new List<PersonaInfo>();
        }
        catch
        {
            return new List<PersonaInfo>();
        }
    }

    public async Task<List<VoicePreset>> GetVoicesAsync(CancellationToken ct = default)
    {
        try
        {
            var list = await _http.GetFromJsonAsync<List<VoicePreset>>("/api/voices", DaemonJson.Options, ct);
            return list ?? new List<VoicePreset>();
        }
        catch
        {
            return new List<VoicePreset>();
        }
    }

    // --- Voice Runtime Management ---

    public async Task<VoiceRuntimeStatus?> GetVoiceRuntimeAsync(CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.GetAsync("/api/voice/runtime", ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadFromJsonAsync<VoiceRuntimeStatus>(DaemonJson.Options, ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<VoiceRuntimeStatus?> SetupVoiceRuntimeAsync(
        bool downloadModels = true,
        string mirror = "auto",
        CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync(
                "/api/voice/setup",
                new { downloadModels, mirror },
                DaemonJson.Options,
                ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (string.IsNullOrWhiteSpace(body))
            {
                return new VoiceRuntimeStatus
                {
                    State = resp.IsSuccessStatusCode ? "installing" : "error",
                    Error = resp.IsSuccessStatusCode ? string.Empty : $"HTTP {(int)resp.StatusCode}"
                };
            }
            return JsonSerializer.Deserialize<VoiceRuntimeStatus>(body, DaemonJson.Options);
        }
        catch (Exception ex)
        {
            return new VoiceRuntimeStatus { State = "error", Error = ex.Message };
        }
    }

    public async Task<VoiceRuntimeStatus?> UninstallVoiceRuntimeAsync(
        bool removeModels = true,
        CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync(
                "/api/voice/uninstall",
                new { removeModels },
                DaemonJson.Options,
                ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (string.IsNullOrWhiteSpace(body))
            {
                return new VoiceRuntimeStatus { Installed = false, Ready = false, State = "idle" };
            }
            return JsonSerializer.Deserialize<VoiceRuntimeStatus>(body, DaemonJson.Options);
        }
        catch (Exception ex)
        {
            return new VoiceRuntimeStatus { State = "error", Error = ex.Message };
        }
    }

    // --- Interactions, Approvals, Motion & Voice Actions ---

    public async Task<bool> SendApprovalDecisionAsync(string requestId, string decision, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(requestId)) return false;
        try
        {
            var path = $"/api/approval/{Uri.EscapeDataString(requestId)}";
            using var resp = await _http.PostAsJsonAsync(path, new { decision }, DaemonJson.Options, ct);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    public async Task<bool> InteractAsync(string action, int count = 1, string? appName = null, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/interact", new
            {
                action,
                count,
                appName = appName ?? string.Empty
            }, DaemonJson.Options, ct);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    public async Task<bool> PlayMotionAsync(string clip, string? label = null, string? packId = null, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/motion/play", new
            {
                clip,
                label = label ?? clip,
                packId = packId ?? string.Empty
            }, DaemonJson.Options, ct);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    public async Task<bool> StartShowcaseAsync(CancellationToken ct = default)
    {
        try
        {
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var resp = await _http.PostAsync("/api/showcase/start", content, ct);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    public async Task<bool> StopShowcaseAsync(CancellationToken ct = default)
    {
        try
        {
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var resp = await _http.PostAsync("/api/showcase/stop", content, ct);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    public async Task<ApiActionResult> AuditionVoiceAsync(string voiceId, string emotion, string text, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/voice/audition", new
            {
                voiceId,
                emotion,
                text
            }, DaemonJson.Options, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            var res = string.IsNullOrWhiteSpace(body)
                ? new ApiActionResult { Ok = resp.IsSuccessStatusCode }
                : (JsonSerializer.Deserialize<ApiActionResult>(body, DaemonJson.Options) ?? new ApiActionResult { Ok = resp.IsSuccessStatusCode });
            res.Ok = resp.IsSuccessStatusCode && res.Ok;
            return res;
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task StopSpeechAsync(CancellationToken ct = default)
    {
        try
        {
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var _ = await _http.PostAsync("/api/voice/barge-in", content, ct);
        }
        catch { }
    }

    public async Task AckTasksAsync(CancellationToken ct = default)
    {
        try
        {
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var _ = await _http.PostAsync("/api/tasks/ack", content, ct);
        }
        catch { }
    }

    public async Task RefreshQuotaAsync(CancellationToken ct = default)
    {
        try
        {
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var _ = await _http.PostAsync("/api/quota/refresh", content, ct);
        }
        catch { }
    }

    public async Task TriggerSystemEventAsync(string eventType, string detail, bool force = true, CancellationToken ct = default)
    {
        try
        {
            using var _ = await _http.PostAsJsonAsync("/api/system/event", new
            {
                eventType,
                detail,
                force
            }, DaemonJson.Options, ct);
        }
        catch { }
    }

    public async Task<string?> GetAgentsRawAsync(CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.GetAsync("/api/agents", ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsStringAsync(ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<ApiActionResult> MutateAgentAsync(string agentId, string action, CancellationToken ct = default)
    {
        try
        {
            var act = string.Equals(action, "uninstall", StringComparison.OrdinalIgnoreCase) ? "uninstall" : "install";
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var resp = await _http.PostAsync($"/api/agents/{Uri.EscapeDataString(agentId)}/{act}", content, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            var res = string.IsNullOrWhiteSpace(body)
                ? new ApiActionResult { Ok = resp.IsSuccessStatusCode }
                : (JsonSerializer.Deserialize<ApiActionResult>(body, DaemonJson.Options) ?? new ApiActionResult { Ok = resp.IsSuccessStatusCode });
            res.Ok = resp.IsSuccessStatusCode && string.IsNullOrWhiteSpace(res.Error);
            return res;
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<ApiActionResult> Import3DPackAsync(string filePath, string name, string selfName, string archetype, List<string> accessories, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/packs/import-3d", new
            {
                filePath,
                name,
                selfName,
                archetype,
                accessories,
                activate = true
            }, DaemonJson.Options, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            var res = string.IsNullOrWhiteSpace(body)
                ? new ApiActionResult { Ok = resp.IsSuccessStatusCode }
                : (JsonSerializer.Deserialize<ApiActionResult>(body, DaemonJson.Options) ?? new ApiActionResult { Ok = resp.IsSuccessStatusCode });
            res.Ok = resp.IsSuccessStatusCode && res.Ok;
            return res;
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<ApiActionResult> ImportGeneralPackAsync(string filePath, string name, string archetype, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/packs/import-pack", new
            {
                filePath,
                name,
                selfName = name,
                archetype,
                activate = true
            }, DaemonJson.Options, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            var res = string.IsNullOrWhiteSpace(body)
                ? new ApiActionResult { Ok = resp.IsSuccessStatusCode }
                : (JsonSerializer.Deserialize<ApiActionResult>(body, DaemonJson.Options) ?? new ApiActionResult { Ok = resp.IsSuccessStatusCode });
            res.Ok = resp.IsSuccessStatusCode && res.Ok;
            return res;
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<ApiActionResult> ImportVoiceAsync(string filePath, string name, string refText, double speed, string archetype, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/voices/import", new
            {
                filePath,
                name,
                refText,
                speed,
                archetype,
                activate = true
            }, DaemonJson.Options, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            var res = string.IsNullOrWhiteSpace(body)
                ? new ApiActionResult { Ok = resp.IsSuccessStatusCode }
                : (JsonSerializer.Deserialize<ApiActionResult>(body, DaemonJson.Options) ?? new ApiActionResult { Ok = resp.IsSuccessStatusCode });
            res.Ok = resp.IsSuccessStatusCode && res.Ok;
            return res;
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<ApiActionResult> ImportPersonaAsync(string filePath, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/personas/import", new
            {
                filePath,
                activate = true
            }, DaemonJson.Options, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            var res = string.IsNullOrWhiteSpace(body)
                ? new ApiActionResult { Ok = resp.IsSuccessStatusCode }
                : (JsonSerializer.Deserialize<ApiActionResult>(body, DaemonJson.Options) ?? new ApiActionResult { Ok = resp.IsSuccessStatusCode });
            res.Ok = resp.IsSuccessStatusCode && res.Ok;
            return res;
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<byte[]?> DownloadBytesAsync(string relativeOrAbsoluteUrl, CancellationToken ct = default)
    {
        try
        {
            var url = relativeOrAbsoluteUrl.StartsWith("http", StringComparison.OrdinalIgnoreCase)
                ? relativeOrAbsoluteUrl
                : $"{BaseUrl}/{(relativeOrAbsoluteUrl.TrimStart('/'))}";
            return await _http.GetByteArrayAsync(url, ct);
        }
        catch
        {
            return null;
        }
    }

    public Task<HttpResponseMessage> SendProxyRequestAsync(HttpRequestMessage request, CancellationToken ct = default)
    {
        return _http.SendAsync(request, HttpCompletionOption.ResponseContentRead, ct);
    }

    public void Dispose()
    {
        StopSse();
        _http.Dispose();
        _sseHttp.Dispose();
    }
}
