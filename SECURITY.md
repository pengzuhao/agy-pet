# Security Policy

## Local-First Privacy Architecture

AGY-Pet is designed to operate **100% locally** with minimal attack surface:

- **Loopback-only services & origin enforcement**: Both `agy-petd` (`127.0.0.1:17388`) and the optional `voice-engine` (`127.0.0.1:17389`) bind exclusively to `127.0.0.1` and never expose network listeners to LAN/WAN interfaces. `voice-engine` rejects all cross-origin browser requests (`Origin` header → HTTP 403) and enforces bounded streaming payload limits on `/stt/transcribe`.
- **Safe local TTS & WebView bridges**: System TTS fallbacks (`macOS say` and Windows PowerShell SAPI) pass user text strictly over `stdin` / environment variables rather than interpolated CLI arguments; macOS `WKWebView` bridges pass external JSON via parameterized `callAsyncJavaScript` and validate preview asset paths against directory traversal.
- **Zero cloud APIs & zero telemetry**: Core animation, agent hooks, MCP tools, system monitoring, and local TTS/STT run offline with no third-party telemetry.
- **Ephemeral IDE session tokens**: Optional Antigravity Language Server credentials (`ANTIGRAVITY_LS_ADDRESS`, `ANTIGRAVITY_CSRF_TOKEN`) are held strictly in daemon memory and are **never** written to disk, config files, or logs.
- **Safe pack installation**: On-demand character pack downloads are restricted to trusted URLs declared in `packs/catalog.json` (arbitrary client-supplied URLs are rejected) and archive extraction enforces file-extension allowlists while blocking `..` path traversal, absolute paths, symlinks, and oversized archives.
- **Fail-open hooks & opt-in approvals**: Lifecycle hook scripts fail open so host AI coding agents are never blocked; high-risk command approval popups are opt-in and fall back safely to the host IDE on timeout.

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.2.x` (current `main`) | Yes |
| `0.1.x` | Security fixes via upgrade to `0.2.x` |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.

Instead, report vulnerabilities privately using **GitHub Security Advisories**:

1. Navigate to the repository's **Security** tab → **Advisories** → **Report a vulnerability**.
2. Include a clear description of the issue, reproduction steps or proof-of-concept, affected versions/platforms, and any suggested mitigation.

### Response Timeline

- **Acknowledgment**: Within 3 business days.
- **Triage & Assessment**: Within 7 business days.
- **Fix & Coordinated Disclosure**: We will work with you on a fix and release advisory before public disclosure.
