using System.IO;
using System.Net.Http;
using System.Text;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;

namespace AgyPet.Windows.Services;

internal static class WebViewDaemonProxy
{
    public const string VirtualHostName = "agypet.local";
    public const string VirtualOrigin = "https://agypet.local";
    public const string ProxyPrefix = "https://agypet.local/daemon-proxy";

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
        var targetUrl = $"{daemonClient.BaseUrl}{tail}";

        using var req = new HttpRequestMessage(new HttpMethod(args.Request.Method), targetUrl);

        string? contentType = null;
        foreach (var header in args.Request.Headers)
        {
            if (header.Key.Equals("Host", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Origin", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Referer", StringComparison.OrdinalIgnoreCase) ||
                header.Key.Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }
            if (header.Key.Equals("Content-Type", StringComparison.OrdinalIgnoreCase))
            {
                contentType = header.Value;
                continue;
            }
            req.Headers.TryAddWithoutValidation(header.Key, header.Value);
        }

        if (args.Request.Content != null &&
            !args.Request.Method.Equals("GET", StringComparison.OrdinalIgnoreCase) &&
            !args.Request.Method.Equals("HEAD", StringComparison.OrdinalIgnoreCase))
        {
            using var bodyBuf = new MemoryStream();
            await args.Request.Content.CopyToAsync(bodyBuf);
            var content = new ByteArrayContent(bodyBuf.ToArray());
            if (!string.IsNullOrWhiteSpace(contentType))
            {
                content.Headers.TryAddWithoutValidation("Content-Type", contentType);
            }
            req.Content = content;
        }

        using var resp = await daemonClient.SendProxyRequestAsync(req);
        var payloadBytes = await resp.Content.ReadAsByteArrayAsync();
        var responseStream = new MemoryStream(payloadBytes);

        var headerLines = new StringBuilder();
        foreach (var h in resp.Headers)
        {
            if (h.Key.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase)) continue;
            headerLines.Append(h.Key).Append(": ").Append(string.Join(", ", h.Value)).Append("\r\n");
        }
        foreach (var h in resp.Content.Headers)
        {
            if (h.Key.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase)) continue;
            headerLines.Append(h.Key).Append(": ").Append(string.Join(", ", h.Value)).Append("\r\n");
        }
        headerLines.Append("Access-Control-Allow-Origin: ").Append(VirtualOrigin).Append("\r\n");

        args.Response = env.CreateWebResourceResponse(
            responseStream,
            (int)resp.StatusCode,
            resp.ReasonPhrase ?? "OK",
            headerLines.ToString());
    }

    private static string EscapeJson(string input)
    {
        return input
            .Replace("\\", "\\\\")
            .Replace("\"", "\\\"")
            .Replace("\r", " ")
            .Replace("\n", " ");
    }
}
