using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.Http.Json;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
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
    public event Action<LifecycleEvent>? LifecycleReceived;
    public event Action<VoiceDetailCardEvent>? VoiceDetailCardReceived;
    public event Action<VoiceDegradedEvent>? VoiceDegradedReceived;
    public event Action<VoiceTurnDoneEvent>? VoiceTurnDoneReceived;
    public event Action<QuotaInfo>? QuotaReceived;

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

            bool isDaemonOrigin = IsSameOrigin(request.RequestUri, _owner.BaseUrl);
            var token = isDaemonOrigin ? _owner.GetAuthToken(forceReload: false) : null;
            if (!string.IsNullOrEmpty(token))
            {
                request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            }

            var resp = await base.SendAsync(request, cancellationToken).ConfigureAwait(false);
            if (!isDaemonOrigin || resp.StatusCode != HttpStatusCode.Unauthorized)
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

        private static bool IsSameOrigin(Uri? requestUri, string baseUrl)
        {
            if (requestUri == null || !requestUri.IsAbsoluteUri) return true;
            if (!Uri.TryCreate(baseUrl, UriKind.Absolute, out var baseUri)) return false;
            return string.Equals(requestUri.Scheme, baseUri.Scheme, StringComparison.OrdinalIgnoreCase) &&
                   string.Equals(requestUri.Host, baseUri.Host, StringComparison.OrdinalIgnoreCase) &&
                   requestUri.Port == baseUri.Port;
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
                case "approval_request":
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
                case "lifecycle":
                {
                    var evt = JsonSerializer.Deserialize<LifecycleEvent>(rawJson, DaemonJson.Options);
                    if (evt != null && !string.IsNullOrWhiteSpace(evt.Action))
                    {
                        LifecycleReceived?.Invoke(evt);
                    }
                    break;
                }
                case "voice_detail_card":
                case "detail_card":
                {
                    var card = JsonSerializer.Deserialize<VoiceDetailCardEvent>(rawJson, DaemonJson.Options);
                    if (card != null) VoiceDetailCardReceived?.Invoke(card);
                    break;
                }
                case "voice_degraded":
                case "degraded":
                {
                    var deg = JsonSerializer.Deserialize<VoiceDegradedEvent>(rawJson, DaemonJson.Options);
                    if (deg != null) VoiceDegradedReceived?.Invoke(deg);
                    break;
                }
                case "voice_turn_done":
                {
                    var done = JsonSerializer.Deserialize<VoiceTurnDoneEvent>(rawJson, DaemonJson.Options);
                    if (done != null) VoiceTurnDoneReceived?.Invoke(done);
                    break;
                }
                case "quota":
                {
                    var quota = JsonSerializer.Deserialize<QuotaInfo>(rawJson, DaemonJson.Options);
                    if (quota != null) QuotaReceived?.Invoke(quota);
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
            using var resp = await _http.GetAsync("/api/health", cts.Token);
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
        return PatchConfigAsync(new { runtimeMode = RuntimeModeHelper.Normalize(mode) }, ct);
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

    public async Task<VoiceRuntimeStatus?> StopVoiceProcessAsync(CancellationToken ct = default)
    {
        try
        {
            using var content = new StringContent("{}", Encoding.UTF8, "application/json");
            using var resp = await _http.PostAsync("/api/voice/stop", content, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (string.IsNullOrWhiteSpace(body))
            {
                return resp.IsSuccessStatusCode
                    ? await GetVoiceRuntimeAsync(ct)
                    : new VoiceRuntimeStatus { State = "error", Error = $"HTTP {(int)resp.StatusCode}" };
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
        bool keepRuntime = false,
        CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync(
                "/api/voice/uninstall",
                new { removeModels, keepRuntime },
                DaemonJson.Options,
                ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (string.IsNullOrWhiteSpace(body))
            {
                return new VoiceRuntimeStatus { Installed = keepRuntime, Ready = false, State = "idle" };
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

    public Task<bool> ResolveApprovalAsync(string requestId, string decision, CancellationToken ct = default)
        => SendApprovalDecisionAsync(requestId, decision, ct);

    public async Task WarmupVoiceAsync(string target = "both", CancellationToken ct = default)
    {
        try
        {
            var payload = string.IsNullOrWhiteSpace(target)
                ? "{}"
                : JsonSerializer.Serialize(new { target = target.Trim() }, DaemonJson.Options);
            using var content = new StringContent(payload, Encoding.UTF8, "application/json");
            using var _ = await _http.PostAsync("/api/voice/warmup", content, ct).ConfigureAwait(false);
        }
        catch
        {
            // Non-fatal: voice engine may be disabled or already warm.
        }
    }

    public Task<VoiceTranscribeResult> TranscribeVoiceAsync(byte[] wavBytes, CancellationToken ct = default)
        => TranscribeVoiceAsync(wavBytes, source: "ptt", sessionId: null, ct: ct);

    public async Task<VoiceTranscribeResult> TranscribeVoiceAsync(
        byte[] wavBytes,
        string? source,
        string? sessionId = null,
        CancellationToken ct = default)
    {
        if (wavBytes == null || wavBytes.Length < 44)
        {
            return new VoiceTranscribeResult { Ok = false, Error = "音频数据为空或格式无效" };
        }

        var trimmedSource = (source ?? string.Empty).Trim();
        var trimmedSessionId = (sessionId ?? string.Empty).Trim();

        try
        {
            // Preferred zero-Base64 binary WAV upload matching daemon handleVoiceTranscribe & macOS client.
            var queryParts = new List<string> { "language=zh" };
            if (!string.IsNullOrEmpty(trimmedSource))
            {
                queryParts.Add($"source={Uri.EscapeDataString(trimmedSource)}");
            }
            if (!string.IsNullOrEmpty(trimmedSessionId))
            {
                queryParts.Add($"session_id={Uri.EscapeDataString(trimmedSessionId)}");
            }
            var url = "/api/voice/transcribe?" + string.Join("&", queryParts);

            using var req = new HttpRequestMessage(HttpMethod.Post, url);
            var binaryContent = new ByteArrayContent(wavBytes);
            binaryContent.Headers.ContentType = new MediaTypeHeaderValue("audio/wav");
            req.Content = binaryContent;
            if (!string.IsNullOrEmpty(trimmedSource))
            {
                req.Headers.TryAddWithoutValidation("X-STT-Source", trimmedSource);
            }
            if (!string.IsNullOrEmpty(trimmedSessionId))
            {
                req.Headers.TryAddWithoutValidation("X-STT-Session-Id", trimmedSessionId);
            }

            using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);

            if (resp.IsSuccessStatusCode)
            {
                return ParseTranscribeSuccess(body);
            }

            // Fallback to JSON { audioBase64, language, source, sessionId } if an older daemon rejects raw audio/wav.
            if (resp.StatusCode == HttpStatusCode.BadRequest || resp.StatusCode == HttpStatusCode.UnsupportedMediaType)
            {
                var payload = new Dictionary<string, object?>
                {
                    ["audioBase64"] = Convert.ToBase64String(wavBytes),
                    ["language"] = "zh"
                };
                if (!string.IsNullOrEmpty(trimmedSource))
                {
                    payload["source"] = trimmedSource;
                }
                if (!string.IsNullOrEmpty(trimmedSessionId))
                {
                    payload["session_id"] = trimmedSessionId;
                    payload["sessionId"] = trimmedSessionId;
                }

                using var jsonResp = await _http.PostAsJsonAsync(
                    "/api/voice/transcribe",
                    payload,
                    DaemonJson.Options,
                    ct).ConfigureAwait(false);
                var jsonBody = await jsonResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                if (jsonResp.IsSuccessStatusCode)
                {
                    return ParseTranscribeSuccess(jsonBody);
                }
                return new VoiceTranscribeResult
                {
                    Ok = false,
                    Error = ExtractApiError(jsonBody, jsonResp.StatusCode)
                };
            }

            return new VoiceTranscribeResult
            {
                Ok = false,
                Error = ExtractApiError(body, resp.StatusCode)
            };
        }
        catch (OperationCanceledException)
        {
            return new VoiceTranscribeResult { Ok = false, Error = "语音识别已取消或超时" };
        }
        catch (Exception ex)
        {
            return new VoiceTranscribeResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<bool> ResetSpeakerLockAsync(
        string? sessionId = null,
        string reason = "manual",
        CancellationToken ct = default)
    {
        try
        {
            var payload = new Dictionary<string, object?> { ["reason"] = reason };
            if (!string.IsNullOrWhiteSpace(sessionId))
            {
                var sid = sessionId.Trim();
                payload["session_id"] = sid;
                payload["sessionId"] = sid;
            }
            using var resp = await _http.PostAsJsonAsync(
                "/api/voice/speaker/reset",
                payload,
                DaemonJson.Options,
                ct).ConfigureAwait(false);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    public Task<VoiceInputResult> SendVoiceInputAsync(string text, CancellationToken ct = default)
        => SendVoiceInputAsync(text, "auto", "app_sidebar", ct);

    public async Task<VoiceInputResult> SendVoiceInputAsync(
        string text,
        string mode,
        string target,
        CancellationToken ct = default)
    {
        var trimmed = (text ?? string.Empty).Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            return new VoiceInputResult { Ok = false, Error = "语音文本为空" };
        }

        try
        {
            using var resp = await _http.PostAsJsonAsync(
                "/api/voice/input",
                new
                {
                    text = trimmed,
                    mode = string.IsNullOrWhiteSpace(mode) ? "auto" : mode,
                    target = string.IsNullOrWhiteSpace(target) ? "app_sidebar" : target
                },
                DaemonJson.Options,
                ct).ConfigureAwait(false);

            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (resp.IsSuccessStatusCode)
            {
                var parsed = string.IsNullOrWhiteSpace(body)
                    ? new VoiceInputResult { Ok = true }
                    : (JsonSerializer.Deserialize<VoiceInputResult>(body, DaemonJson.Options) ?? new VoiceInputResult { Ok = true });
                parsed.Ok = true;
                return parsed;
            }

            return new VoiceInputResult
            {
                Ok = false,
                Error = ExtractApiError(body, resp.StatusCode)
            };
        }
        catch (OperationCanceledException)
        {
            return new VoiceInputResult { Ok = false, Error = "发送语音指令超时" };
        }
        catch (Exception ex)
        {
            return new VoiceInputResult { Ok = false, Error = ex.Message };
        }
    }

    public async Task<TriageSnapshot> GetTriageAsync(CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.GetAsync("/api/triage", ct).ConfigureAwait(false);
            if (resp.StatusCode == HttpStatusCode.NotFound || !resp.IsSuccessStatusCode)
            {
                return TriageSnapshot.Empty();
            }

            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            if (string.IsNullOrWhiteSpace(body))
            {
                return new TriageSnapshot { Available = true };
            }

            return ParseTriageSnapshot(body);
        }
        catch
        {
            return TriageSnapshot.Empty();
        }
    }

    private static VoiceTranscribeResult ParseTranscribeSuccess(string body)
    {
        if (string.IsNullOrWhiteSpace(body))
        {
            return new VoiceTranscribeResult { Ok = true };
        }
        var parsed = JsonSerializer.Deserialize<VoiceTranscribeResult>(body, DaemonJson.Options)
                     ?? new VoiceTranscribeResult();
        parsed.Ok = parsed.Ok || parsed.Filtered || !string.IsNullOrWhiteSpace(parsed.Text);
        return parsed;
    }

    private static string ExtractApiError(string body, HttpStatusCode statusCode)
    {
        if (!string.IsNullOrWhiteSpace(body))
        {
            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind == JsonValueKind.Object)
                {
                    if (TryGetStringProperty(doc.RootElement, out var err, "error", "message") &&
                        !string.IsNullOrWhiteSpace(err))
                    {
                        return err;
                    }
                }
            }
            catch
            {
                var trimmed = body.Trim();
                if (trimmed.Length > 0 && trimmed.Length <= 200)
                {
                    return trimmed;
                }
            }
        }
        return $"HTTP {(int)statusCode}";
    }

    private static TriageSnapshot ParseTriageSnapshot(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
            {
                return TriageSnapshot.Empty();
            }

            var snap = new TriageSnapshot
            {
                Available = true,
                NeedsYou = ParseTriageGroup(root, "needsYou", "needs_you"),
                Errored = ParseTriageGroup(root, "errored"),
                Working = ParseTriageGroup(root, "working"),
                Done = ParseTriageGroup(root, "done")
            };

            if (TryGetPropertyIgnoreCase(root, out var countsEl, "counts") && countsEl.ValueKind == JsonValueKind.Object)
            {
                snap.Counts = new TriageCounts
                {
                    NeedsYou = GetIntProperty(countsEl, snap.NeedsYou.Count, "needsYou", "needs_you"),
                    Errored = GetIntProperty(countsEl, snap.Errored.Count, "errored"),
                    Working = GetIntProperty(countsEl, snap.Working.Count, "working"),
                    Done = GetIntProperty(countsEl, snap.Done.Count, "done"),
                    Total = GetIntProperty(countsEl, 0, "total")
                };
                if (snap.Counts.Total <= 0)
                {
                    snap.Counts.Total = snap.Counts.NeedsYou + snap.Counts.Errored + snap.Counts.Working + snap.Counts.Done;
                }
            }
            else
            {
                snap.Counts = new TriageCounts
                {
                    NeedsYou = snap.NeedsYou.Count,
                    Errored = snap.Errored.Count,
                    Working = snap.Working.Count,
                    Done = snap.Done.Count,
                    Total = snap.NeedsYou.Count + snap.Errored.Count + snap.Working.Count + snap.Done.Count
                };
            }

            return snap;
        }
        catch
        {
            return TriageSnapshot.Empty();
        }
    }

    private static List<TriageItem> ParseTriageGroup(JsonElement root, params string[] names)
    {
        var list = new List<TriageItem>();
        if (!TryGetPropertyIgnoreCase(root, out var arr, names) || arr.ValueKind != JsonValueKind.Array)
        {
            return list;
        }

        foreach (var el in arr.EnumerateArray())
        {
            if (el.ValueKind != JsonValueKind.Object) continue;

            TryGetStringProperty(el, out var id, "id");
            TryGetStringProperty(el, out var agent, "agent", "agentId", "agent_id");
            TryGetStringProperty(el, out var agentName, "agentName", "agent_name");
            TryGetStringProperty(el, out var title, "title");
            TryGetStringProperty(el, out var summary, "summary");
            TryGetStringProperty(el, out var workspace, "workspace", "cwd");
            TryGetStringProperty(el, out var requestId, "requestId", "request_id");
            TryGetStringProperty(el, out var toolName, "toolName", "tool_name");
            TryGetStringProperty(el, out var command, "command");
            TryGetStringProperty(el, out var conversationId, "conversationId", "conversation_id");
            TryGetStringProperty(el, out var status, "status");

            int ageSec = GetIntProperty(el, 0, "ageSec", "age_sec");
            bool hasCanApprove = TryGetBoolProperty(el, out var canApprove, "canApprove", "can_approve");
            if (!hasCanApprove)
            {
                canApprove = !string.IsNullOrWhiteSpace(requestId);
            }

            list.Add(new TriageItem
            {
                Id = id ?? string.Empty,
                Agent = agent ?? string.Empty,
                AgentName = !string.IsNullOrWhiteSpace(agentName) ? agentName : (agent ?? string.Empty),
                Title = title ?? string.Empty,
                Summary = summary ?? string.Empty,
                Workspace = workspace ?? string.Empty,
                AgeSec = Math.Max(0, ageSec),
                RequestId = requestId ?? string.Empty,
                CanApprove = canApprove,
                ToolName = toolName ?? string.Empty,
                Command = command ?? string.Empty,
                ConversationId = conversationId ?? string.Empty,
                Status = status ?? string.Empty
            });
        }

        return list;
    }

    private static bool TryGetPropertyIgnoreCase(JsonElement obj, out JsonElement value, params string[] names)
    {
        foreach (var name in names)
        {
            if (obj.TryGetProperty(name, out value))
            {
                return true;
            }
        }
        foreach (var prop in obj.EnumerateObject())
        {
            foreach (var name in names)
            {
                if (string.Equals(prop.Name, name, StringComparison.OrdinalIgnoreCase))
                {
                    value = prop.Value;
                    return true;
                }
            }
        }
        value = default;
        return false;
    }

    private static bool TryGetStringProperty(JsonElement obj, out string? value, params string[] names)
    {
        if (TryGetPropertyIgnoreCase(obj, out var el, names))
        {
            if (el.ValueKind == JsonValueKind.String)
            {
                value = el.GetString();
                return true;
            }
            if (el.ValueKind == JsonValueKind.Number || el.ValueKind == JsonValueKind.True || el.ValueKind == JsonValueKind.False)
            {
                value = el.ToString();
                return true;
            }
        }
        value = null;
        return false;
    }

    private static int GetIntProperty(JsonElement obj, int fallback, params string[] names)
    {
        if (TryGetPropertyIgnoreCase(obj, out var el, names))
        {
            if (el.ValueKind == JsonValueKind.Number && el.TryGetInt32(out var iv))
            {
                return iv;
            }
            if (el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out var dv))
            {
                return (int)Math.Round(dv);
            }
            if (el.ValueKind == JsonValueKind.String && int.TryParse(el.GetString(), out var sv))
            {
                return sv;
            }
        }
        return fallback;
    }

    private static bool TryGetBoolProperty(JsonElement obj, out bool value, params string[] names)
    {
        if (TryGetPropertyIgnoreCase(obj, out var el, names))
        {
            if (el.ValueKind == JsonValueKind.True)
            {
                value = true;
                return true;
            }
            if (el.ValueKind == JsonValueKind.False)
            {
                value = false;
                return true;
            }
            if (el.ValueKind == JsonValueKind.String && bool.TryParse(el.GetString(), out var bv))
            {
                value = bv;
                return true;
            }
        }
        value = false;
        return false;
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

    public async Task<string?> GetCompanionModelsRawAsync(bool refresh = false, CancellationToken ct = default)
    {
        try
        {
            var path = refresh ? "/api/companion/models?refresh=1" : "/api/companion/models";
            using var resp = await _http.GetAsync(path, ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsStringAsync(ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<string?> GetCompanionMemoryRawAsync(CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.GetAsync("/api/companion/memory", ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsStringAsync(ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<(bool Ok, string? RawJson, string? Error)> AddCompanionProfileNoteRawAsync(string text, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/companion/profile/note", new { text }, DaemonJson.Options, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (resp.IsSuccessStatusCode && !string.IsNullOrWhiteSpace(body))
            {
                return (true, body, null);
            }
            return (false, null, ExtractApiError(body, resp.StatusCode));
        }
        catch (Exception ex)
        {
            return (false, null, ex.Message);
        }
    }

    public async Task<(bool Ok, string? RawJson, string? Error)> DeleteCompanionProfileNoteRawAsync(string id, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.DeleteAsync($"/api/companion/profile/note/{Uri.EscapeDataString(id)}", ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (resp.IsSuccessStatusCode && !string.IsNullOrWhiteSpace(body))
            {
                return (true, body, null);
            }
            return (false, null, ExtractApiError(body, resp.StatusCode));
        }
        catch (Exception ex)
        {
            return (false, null, ex.Message);
        }
    }

    public async Task<(bool Ok, string? RawJson, string? Error)> ClearCompanionMemoryRawAsync(string scope, CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.PostAsJsonAsync("/api/companion/profile/clear", new { scope }, DaemonJson.Options, ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (resp.IsSuccessStatusCode && !string.IsNullOrWhiteSpace(body))
            {
                return (true, body, null);
            }
            return (false, null, ExtractApiError(body, resp.StatusCode));
        }
        catch (Exception ex)
        {
            return (false, null, ex.Message);
        }
    }

    public async Task<string?> GetOwnerVoiceprintStatusRawAsync(CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.GetAsync("/api/voice/speaker/owner/status", ct);
            if (!resp.IsSuccessStatusCode) return null;
            return await resp.Content.ReadAsStringAsync(ct);
        }
        catch
        {
            return null;
        }
    }

    public async Task<ApiActionResult> DeleteOwnerVoiceprintAsync(CancellationToken ct = default)
    {
        try
        {
            using var resp = await _http.DeleteAsync("/api/voice/speaker/owner", ct);
            var body = await resp.Content.ReadAsStringAsync(ct);
            if (resp.IsSuccessStatusCode)
            {
                return new ApiActionResult { Ok = true, Message = "已清除主人声纹" };
            }
            return new ApiActionResult { Ok = false, Error = ExtractApiError(body, resp.StatusCode) };
        }
        catch (Exception ex)
        {
            return new ApiActionResult { Ok = false, Error = ex.Message };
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

    public bool TryShutdownSync(int timeoutMs = 1500)
    {
        try
        {
            using var cts = new CancellationTokenSource(Math.Clamp(timeoutMs, 300, 5000));
            using var req = new HttpRequestMessage(HttpMethod.Post, $"{BaseUrl}/api/shutdown");
            var token = GetAuthToken(forceReload: true);
            if (!string.IsNullOrEmpty(token))
            {
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            }
            using var resp = _http.Send(req, cts.Token);
            return resp.IsSuccessStatusCode;
        }
        catch
        {
            return false;
        }
    }

    public void Dispose()
    {
        StopSse();
        _http.Dispose();
        _sseHttp.Dispose();
    }
}

public sealed class VoiceTranscribeResult
{
    [JsonPropertyName("ok")]
    public bool Ok { get; set; }

    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("raw_text")]
    public string RawText { get; set; } = string.Empty;

    [JsonPropertyName("backend")]
    public string Backend { get; set; } = string.Empty;

    [JsonPropertyName("engine")]
    public string Engine { get; set; } = string.Empty;

    [JsonPropertyName("provider")]
    public string Provider { get; set; } = string.Empty;

    [JsonPropertyName("language")]
    public string Language { get; set; } = string.Empty;

    [JsonPropertyName("durationSec")]
    public double DurationSec { get; set; }

    [JsonPropertyName("duration_ms")]
    public int DurationMs { get; set; }

    [JsonPropertyName("latencyMs")]
    public int LatencyMs { get; set; }

    [JsonPropertyName("degraded")]
    public bool Degraded { get; set; }

    [JsonPropertyName("filtered")]
    public bool Filtered { get; set; }

    [JsonPropertyName("filterReason")]
    public string? FilterReason { get; set; }

    [JsonPropertyName("hasSpeech")]
    public bool? HasSpeech { get; set; }

    [JsonPropertyName("speechSec")]
    public double? SpeechSec { get; set; }

    [JsonPropertyName("speechRatio")]
    public double? SpeechRatio { get; set; }

    [JsonPropertyName("speakerScore")]
    public double? SpeakerScore { get; set; }

    [JsonPropertyName("threshold")]
    public double? Threshold { get; set; }

    [JsonPropertyName("lockState")]
    public string? LockState { get; set; }

    [JsonPropertyName("enrolledSpeechSec")]
    public double? EnrolledSpeechSec { get; set; }

    [JsonPropertyName("rejectedStreak")]
    public int? RejectedStreak { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }
}

public sealed class VoiceInputResult
{
    [JsonPropertyName("ok")]
    public bool Ok { get; set; }

    [JsonPropertyName("route")]
    public string Route { get; set; } = string.Empty;

    [JsonPropertyName("conversationId")]
    public string? ConversationId { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }
}

public sealed class TriageItem
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("agent")]
    public string Agent { get; set; } = string.Empty;

    [JsonPropertyName("agentName")]
    public string AgentName { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("summary")]
    public string Summary { get; set; } = string.Empty;

    [JsonPropertyName("workspace")]
    public string Workspace { get; set; } = string.Empty;

    [JsonPropertyName("ageSec")]
    public int AgeSec { get; set; }

    [JsonPropertyName("requestId")]
    public string RequestId { get; set; } = string.Empty;

    [JsonPropertyName("canApprove")]
    public bool CanApprove { get; set; }

    [JsonPropertyName("toolName")]
    public string ToolName { get; set; } = string.Empty;

    [JsonPropertyName("command")]
    public string Command { get; set; } = string.Empty;

    [JsonPropertyName("conversationId")]
    public string ConversationId { get; set; } = string.Empty;

    [JsonPropertyName("status")]
    public string Status { get; set; } = string.Empty;
}

public sealed class TriageCounts
{
    [JsonPropertyName("needsYou")]
    public int NeedsYou { get; set; }

    [JsonPropertyName("errored")]
    public int Errored { get; set; }

    [JsonPropertyName("working")]
    public int Working { get; set; }

    [JsonPropertyName("done")]
    public int Done { get; set; }

    [JsonPropertyName("total")]
    public int Total { get; set; }
}

public sealed class TriageSnapshot
{
    [JsonPropertyName("needsYou")]
    public List<TriageItem> NeedsYou { get; set; } = new();

    [JsonPropertyName("errored")]
    public List<TriageItem> Errored { get; set; } = new();

    [JsonPropertyName("working")]
    public List<TriageItem> Working { get; set; } = new();

    [JsonPropertyName("done")]
    public List<TriageItem> Done { get; set; } = new();

    [JsonPropertyName("counts")]
    public TriageCounts Counts { get; set; } = new();

    [JsonIgnore]
    public bool Available { get; set; }

    public static TriageSnapshot Empty() => new() { Available = false };
}
