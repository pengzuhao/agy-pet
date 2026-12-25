using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace AgyPet.Windows.Services;

internal static class WebViewDaemonProxy
{
    public const string VirtualHostName = "agypet.local";
    public const string VirtualOrigin = "https://agypet.local";
    public const string ProxyPrefix = "https://agypet.local/daemon-proxy";

    private static readonly TimeSpan HeaderReceiveTimeout = TimeSpan.FromSeconds(30);

    // Dedicated streaming HttpClient: keeps AutomaticDecompression disabled so byte ranges and
    // Content-Length/Content-Range stay exact, and leaves body reads unbounded by a fixed timeout.
    private static readonly HttpClient ProxyHttp = new(new SocketsHttpHandler
    {
        AutomaticDecompression = DecompressionMethods.None,
        AllowAutoRedirect = false,
        PooledConnectionLifetime = TimeSpan.FromMinutes(2),
        MaxConnectionsPerServer = 32
    })
    {
        Timeout = Timeout.InfiniteTimeSpan
    };

    private static CoreWebView2Environment? _sharedEnvironment;
    private static readonly SemaphoreSlim EnvLock = new(1, 1);

    public static async Task<CoreWebView2Environment> GetSharedEnvironmentAsync()
    {
        if (_sharedEnvironment != null) return _sharedEnvironment;
        await EnvLock.WaitAsync();
        try
        {
            if (_sharedEnvironment != null) return _sharedEnvironment;
            var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var userDataDir = Path.Combine(localAppData, "AgyPet", "WebView2");
            Directory.CreateDirectory(userDataDir);

            var options = new CoreWebView2EnvironmentOptions("--autoplay-policy=no-user-gesture-required");
            _sharedEnvironment = await CoreWebView2Environment.CreateAsync(null, userDataDir, options);
            return _sharedEnvironment;
        }
        finally
        {
            EnvLock.Release();
        }
    }

    public static async Task<CoreWebView2> InitializeAsync(
        WebView2 webView,
        string webDir,
        DaemonClient daemonClient,
        string initScript)
    {
        var env = await GetSharedEnvironmentAsync();
        await webView.EnsureCoreWebView2Async(env);

        var core = webView.CoreWebView2;
        core.Settings.AreDefaultContextMenusEnabled = false;
        core.Settings.IsStatusBarEnabled = false;
        core.Settings.IsZoomControlEnabled = false;
#if DEBUG
        core.Settings.AreDevToolsEnabled = true;
#else
        core.Settings.AreDevToolsEnabled = false;
#endif

        core.SetVirtualHostNameToFolderMapping(
            VirtualHostName,
            webDir,
            CoreWebView2HostResourceAccessKind.Allow);

        // Same-origin proxy to local Go daemon (zero CORS 403 & zero mixed-content blocks for WebGL2 video textures & fetch).
        core.AddWebResourceRequestedFilter(
            $"{ProxyPrefix}/*",
            CoreWebView2WebResourceContext.All);

        core.WebResourceRequested += async (_, args) =>
        {
            var deferral = args.GetDeferral();
            try
            {
                await HandleProxyRequestAsync(env, daemonClient, args);
            }
            catch (Exception ex)
            {
                var errBytes = Encoding.UTF8.GetBytes($"{{\"ok\":false,\"error\":\"{EscapeJson(ex.Message)}\"}}");
                var ms = new MemoryStream(errBytes);
                args.Response = env.CreateWebResourceResponse(
                    ms,
                    502,
                    "Bad Gateway",
                    "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store");
            }
            finally
            {
                deferral.Complete();
            }
        };

        if (!string.IsNullOrWhiteSpace(initScript))
        {
            await core.AddScriptToExecuteOnDocumentCreatedAsync(initScript);
        }

        return core;
    }

    private static async Task HandleProxyRequestAsync(
        CoreWebView2Environment env,
        DaemonClient daemonClient,
        CoreWebView2WebResourceRequestedEventArgs args)
    {
        var uri = args.Request.Uri;
        if (!uri.StartsWith(ProxyPrefix, StringComparison.OrdinalIgnoreCase))
        {
            return;
        }

        var tail = uri[ProxyPrefix.Length..];
        if (string.IsNullOrEmpty(tail)) tail = "/";
        if (!IsAllowedProxyPath(tail))
        {
            var errBytes = Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"forbidden proxy path\"}");
            var ms = new MemoryStream(errBytes);
            args.Response = env.CreateWebResourceResponse(
                ms,
                403,
                "Forbidden",
                "Content-Type: application/json; charset=utf-8\r\nCache-Control: no-store");
            return;
        }
        var targetUrl = $"{daemonClient.BaseUrl}{tail}";

        string? contentType = null;
        string? rangeHeader = null;
        var forwardedHeaders = new List<KeyValuePair<string, string>>();
        foreach (var header in args.Request.Headers)
        {
            if (header.Key.Equals("Host", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Origin", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Referer", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Authorization", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Cookie", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Content-Length", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Connection", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }
            if (header.Key.Equals("Content-Type", StringComparison.OrdinalIgnoreCase))
            {
                contentType = header.Value;
                continue;
            }
            if (header.Key.Equals("Range", StringComparison.OrdinalIgnoreCase))
            {
                rangeHeader = header.Value;
                continue;
            }
            forwardedHeaders.Add(new KeyValuePair<string, string>(header.Key, header.Value));
        }

        byte[]? bodyBytes = null;
        if (args.Request.Content != null &&
            !args.Request.Method.Equals("GET", StringComparison.OrdinalIgnoreCase) &&
            !args.Request.Method.Equals("HEAD", StringComparison.OrdinalIgnoreCase))
        {
            using var bodyBuf = new MemoryStream();
            await args.Request.Content.CopyToAsync(bodyBuf);
            bodyBytes = bodyBuf.ToArray();
        }

        HttpRequestMessage BuildProxyRequest(string? bearerToken)
        {
            var req = new HttpRequestMessage(new HttpMethod(args.Request.Method), targetUrl);
            foreach (var h in forwardedHeaders)
            {
                req.Headers.TryAddWithoutValidation(h.Key, h.Value);
            }
            if (!string.IsNullOrEmpty(bearerToken))
            {
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", bearerToken);
            }
            if (!string.IsNullOrWhiteSpace(rangeHeader))
            {
                if (RangeHeaderValue.TryParse(rangeHeader, out var parsedRange))
                {
                    req.Headers.Range = parsedRange;
                }
                else
                {
                    req.Headers.TryAddWithoutValidation("Range", rangeHeader);
                }
            }
            if (bodyBytes != null)
            {
                var content = new ByteArrayContent(bodyBytes);
                if (!string.IsNullOrWhiteSpace(contentType))
                {
                    content.Headers.TryAddWithoutValidation("Content-Type", contentType);
                }
                req.Content = content;
            }
            return req;
        }

        using var headerCts = new CancellationTokenSource(HeaderReceiveTimeout);
        HttpResponseMessage? resp = null;
        Stream? rawStream = null;
        try
        {
            using (var req = BuildProxyRequest(daemonClient.GetAuthToken(forceReload: false)))
            {
                resp = await ProxyHttp.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, headerCts.Token);
            }
            if (resp.StatusCode == HttpStatusCode.Unauthorized)
            {
                var refreshed = daemonClient.GetAuthToken(forceReload: true);
                if (!string.IsNullOrEmpty(refreshed))
                {
                    resp.Dispose();
                    resp = null;
                    using var retryReq = BuildProxyRequest(refreshed);
                    resp = await ProxyHttp.SendAsync(retryReq, HttpCompletionOption.ResponseHeadersRead, headerCts.Token);
                }
            }
            var statusCode = (int)resp.StatusCode;
            var reasonPhrase = string.IsNullOrWhiteSpace(resp.ReasonPhrase)
                ? GetDefaultReasonPhrase(resp.StatusCode)
                : resp.ReasonPhrase;

            var headerLines = BuildResponseHeaders(resp);

            bool hasNoBody =
                args.Request.Method.Equals("HEAD", StringComparison.OrdinalIgnoreCase) ||
                statusCode == 204 ||
                statusCode == 304 ||
                resp.Content.Headers.ContentLength == 0;

            Stream responseStream;
            if (hasNoBody)
            {
                responseStream = Stream.Null;
                resp.Dispose();
                resp = null;
            }
            else
            {
                rawStream = await resp.Content.ReadAsStreamAsync();
                responseStream = new HttpResponseStream(resp, rawStream, resp.Content.Headers.ContentLength);
                // Ownership transferred to responseStream; disposed when WebView2 finishes or aborts reading.
                resp = null;
                rawStream = null;
            }

            args.Response = env.CreateWebResourceResponse(
                responseStream,
                statusCode,
                reasonPhrase,
                headerLines);
        }
        catch
        {
            rawStream?.Dispose();
            resp?.Dispose();
            throw;
        }
    }

    private static bool IsAllowedProxyPath(string tail)
    {
        int qIdx = tail.IndexOfAny(new[] { '?', '#' });
        string pathOnly = qIdx >= 0 ? tail[..qIdx] : tail;
        if (string.IsNullOrEmpty(pathOnly) || !pathOnly.StartsWith('/')) return false;
        if (pathOnly.StartsWith("//", StringComparison.Ordinal) || pathOnly.Contains('\\')) return false;

        string decoded;
        try
        {
            decoded = Uri.UnescapeDataString(pathOnly);
        }
        catch
        {
            return false;
        }
        if (decoded.Contains('\\') || decoded.Contains('\0')) return false;

        foreach (var seg in decoded.Split('/'))
        {
            if (seg == "..") return false;
        }

        // Strict path allowlist matching macOS AgyPetSchemeHandler (/api/, /packs/, /audio/).
        return pathOnly.Equals("/api", StringComparison.OrdinalIgnoreCase) ||
               pathOnly.StartsWith("/api/", StringComparison.OrdinalIgnoreCase) ||
               pathOnly.Equals("/packs", StringComparison.OrdinalIgnoreCase) ||
               pathOnly.StartsWith("/packs/", StringComparison.OrdinalIgnoreCase) ||
               pathOnly.Equals("/audio", StringComparison.OrdinalIgnoreCase) ||
               pathOnly.StartsWith("/audio/", StringComparison.OrdinalIgnoreCase);
    }

    private static string BuildResponseHeaders(HttpResponseMessage resp)
    {
        var headerLines = new StringBuilder();
        foreach (var h in resp.Headers)
        {
            if (IsSkippedResponseHeader(h.Key)) continue;
            headerLines.Append(h.Key).Append(": ").Append(string.Join(", ", h.Value)).Append("\r\n");
        }
        foreach (var h in resp.Content.Headers)
        {
            if (IsSkippedResponseHeader(h.Key)) continue;
            headerLines.Append(h.Key).Append(": ").Append(string.Join(", ", h.Value)).Append("\r\n");
        }
        headerLines.Append("Access-Control-Allow-Origin: ").Append(VirtualOrigin).Append("\r\n");
        headerLines.Append("Access-Control-Expose-Headers: Content-Length, Content-Range, Accept-Ranges, Content-Type\r\n");
        return headerLines.ToString();
    }

    private static bool IsSkippedResponseHeader(string name)
    {
        return name.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase) ||
               name.Equals("Connection", StringComparison.OrdinalIgnoreCase) ||
               name.Equals("Keep-Alive", StringComparison.OrdinalIgnoreCase) ||
               name.Equals("Upgrade", StringComparison.OrdinalIgnoreCase) ||
               name.Equals("Access-Control-Allow-Origin", StringComparison.OrdinalIgnoreCase) ||
               name.Equals("Access-Control-Expose-Headers", StringComparison.OrdinalIgnoreCase);
    }

    private static string GetDefaultReasonPhrase(HttpStatusCode statusCode)
    {
        return statusCode switch
        {
            HttpStatusCode.OK => "OK",
            HttpStatusCode.PartialContent => "Partial Content",
            HttpStatusCode.NotModified => "Not Modified",
            HttpStatusCode.NoContent => "No Content",
            HttpStatusCode.RequestedRangeNotSatisfiable => "Range Not Satisfiable",
            HttpStatusCode.NotFound => "Not Found",
            _ => statusCode.ToString()
        };
    }

    private static string EscapeJson(string input)
    {
        return input
            .Replace("\\", "\\\\")
            .Replace("\"", "\\\"")
            .Replace("\r", " ")
            .Replace("\n", " ");
    }

    /// <summary>
    /// Streams an HttpResponseMessage body directly to WebView2 without full-file buffering,
    /// disposing both the response stream and owning HttpResponseMessage once WebView2 closes it.
    /// </summary>
    private sealed class HttpResponseStream : Stream
    {
        private readonly HttpResponseMessage _response;
        private readonly Stream _inner;
        private readonly long? _contentLength;
        private long _position;
        private bool _disposed;

        public HttpResponseStream(HttpResponseMessage response, Stream inner, long? contentLength)
        {
            _response = response;
            _inner = inner;
            _contentLength = contentLength;
        }

        public override bool CanRead => !_disposed && _inner.CanRead;
        public override bool CanSeek => false;
        public override bool CanWrite => false;

        // Return 0 when Content-Length is unknown (chunked responses) so WebView2 COM IStream::Stat
        // never throws NotSupportedException.
        public override long Length => _contentLength ?? 0L;

        public override long Position
        {
            get => _position;
            set => throw new NotSupportedException();
        }

        public override void Flush()
        {
            // Read-only response stream.
        }

        public override int Read(byte[] buffer, int offset, int count)
        {
            int n = _inner.Read(buffer, offset, count);
            _position += n;
            return n;
        }

        public override int Read(Span<byte> buffer)
        {
            int n = _inner.Read(buffer);
            _position += n;
            return n;
        }

        public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken)
        {
            return ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
        }

        public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default)
        {
            int n = await _inner.ReadAsync(buffer, cancellationToken).ConfigureAwait(false);
            _position += n;
            return n;
        }

        public override long Seek(long offset, SeekOrigin origin)
        {
            if (origin == SeekOrigin.Current && offset == 0)
            {
                return _position;
            }
            throw new NotSupportedException();
        }

        public override void SetLength(long value) => throw new NotSupportedException();

        public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

        protected override void Dispose(bool disposing)
        {
            if (!_disposed)
            {
                _disposed = true;
                if (disposing)
                {
                    try { _inner.Dispose(); } catch { }
                    try { _response.Dispose(); } catch { }
                }
            }
            base.Dispose(disposing);
        }

        public override async ValueTask DisposeAsync()
        {
            if (!_disposed)
            {
                _disposed = true;
                try { await _inner.DisposeAsync().ConfigureAwait(false); } catch { }
                try { _response.Dispose(); } catch { }
            }
            await base.DisposeAsync().ConfigureAwait(false);
        }
    }
}
