package server

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
)

const (
	// AuthTokenFileName is the filename inside the agy-pet runtime data directory
	// that stores the per-instance hex Bearer token with 0600 permissions.
	AuthTokenFileName = "auth.token"

	// AuthTokenHeader is an alternate header accepted alongside Authorization: Bearer.
	AuthTokenHeader = "X-AgyPet-Token"
)

// DefaultAuthTokenPath resolves the default auth.token file path inside the runtime data directory.
func DefaultAuthTokenPath() string {
	if explicit := strings.TrimSpace(os.Getenv("AGY_PET_AUTH_TOKEN_PATH")); explicit != "" {
		return explicit
	}
	if dataDir := strings.TrimSpace(os.Getenv("AGY_PET_DATA_DIR")); dataDir != "" {
		return filepath.Join(dataDir, AuthTokenFileName)
	}
	return filepath.Join(filepath.Dir(config.DefaultPath()), AuthTokenFileName)
}

// GenerateAuthToken returns a cryptographically random 32-byte (64 hex chars) Bearer token.
func GenerateAuthToken() (string, error) {
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate auth token: %w", err)
	}
	return hex.EncodeToString(raw[:]), nil
}

// WriteAuthTokenAtomic persists token to path atomically with 0600 permissions,
// rotating/replacing any stale token file cleanly without following symlinks.
func WriteAuthTokenAtomic(path, token string) error {
	path = strings.TrimSpace(path)
	token = strings.TrimSpace(token)
	if path == "" {
		return errors.New("auth token path is empty")
	}
	if token == "" {
		return errors.New("auth token is empty")
	}

	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create auth token dir %s: %w", dir, err)
	}

	// Never follow a pre-existing symlink at the token path.
	if info, err := os.Lstat(path); err == nil && info.Mode()&os.ModeSymlink != 0 {
		if rmErr := os.Remove(path); rmErr != nil {
			return fmt.Errorf("remove symlink at auth token path: %w", rmErr)
		}
	}

	var randSuffix [8]byte
	_, _ = rand.Read(randSuffix[:])
	tmpPath := fmt.Sprintf("%s.tmp-%s", path, hex.EncodeToString(randSuffix[:]))
	f, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return fmt.Errorf("create temp auth token file: %w", err)
	}
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpPath)
		}
	}()

	if runtime.GOOS != "windows" {
		if err := f.Chmod(0o600); err != nil {
			_ = f.Close()
			return fmt.Errorf("chmod temp auth token file: %w", err)
		}
	}
	if _, err := f.WriteString(token + "\n"); err != nil {
		_ = f.Close()
		return fmt.Errorf("write auth token: %w", err)
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return fmt.Errorf("sync auth token: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("close auth token: %w", err)
	}

	if err := os.Rename(tmpPath, path); err != nil {
		if runtime.GOOS == "windows" {
			_ = os.Remove(path)
			if err2 := os.Rename(tmpPath, path); err2 != nil {
				return fmt.Errorf("rename auth token: %w", err2)
			}
		} else {
			return fmt.Errorf("rename auth token: %w", err)
		}
	}
	cleanupTmp = false
	if runtime.GOOS != "windows" {
		_ = os.Chmod(path, 0o600)
	}
	return nil
}

// LoadAuthToken reads and trims the Bearer token from path (or DefaultAuthTokenPath when path is empty).
func LoadAuthToken(path string) (string, error) {
	if strings.TrimSpace(path) == "" {
		path = DefaultAuthTokenPath()
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	token := strings.TrimSpace(string(data))
	if token == "" {
		return "", errors.New("auth token file is empty")
	}
	return token, nil
}

// CleanupAuthTokenIfMatches removes path only when its contents still match expectedToken,
// avoiding clobbering a newer daemon instance's rotated token during restart overlap.
func CleanupAuthTokenIfMatches(path, expectedToken string) {
	if strings.TrimSpace(path) == "" || strings.TrimSpace(expectedToken) == "" {
		return
	}
	cur, err := LoadAuthToken(path)
	if err != nil {
		return
	}
	if tokensEqual(cur, expectedToken) {
		_ = os.Remove(path)
	}
}

// isAllowedOrigin permits ONLY explicit trusted app/loopback origins:
//   - agypet://app (macOS WKWebView WKURLSchemeHandler)
//   - https://agypet.local (Windows WebView2 virtual host)
//   - http://127.0.0.1[:port], http://localhost[:port], http://[::1][:port]
//
// "null" and file:// origins are strictly REJECTED to prevent sandboxed-iframe localhost RCE.
func isAllowedOrigin(origin string) bool {
	origin = strings.TrimSpace(origin)
	if origin == "" || strings.EqualFold(origin, "null") {
		return false
	}
	u, err := url.Parse(origin)
	if err != nil {
		return false
	}
	if u.User != nil || u.Host == "" || u.Path != "" || u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	scheme := strings.ToLower(u.Scheme)
	host := strings.ToLower(u.Hostname())
	port := u.Port()

	switch scheme {
	case "agypet":
		return host == "app" && port == ""
	case "https":
		return host == "agypet.local" && port == ""
	case "http":
		if port != "" {
			n, err := strconv.Atoi(port)
			if err != nil || n < 1 || n > 65535 {
				return false
			}
		}
		return host == "127.0.0.1" || host == "localhost" || host == "::1"
	default:
		return false
	}
}

// isAllowedHost validates the HTTP Host header against loopback addresses only
// (127.0.0.1[:port], localhost[:port], [::1][:port], or empty in in-memory tests)
// to block DNS rebinding attacks against the local daemon.
func isAllowedHost(host string) bool {
	host = strings.TrimSpace(host)
	if host == "" {
		return true
	}
	if strings.ContainsAny(host, " \t\r\n@/\\?#") {
		return false
	}
	isValidPort := func(port string) bool {
		if port == "" {
			return false
		}
		n, err := strconv.Atoi(port)
		return err == nil && n >= 1 && n <= 65535
	}
	if strings.HasPrefix(host, "[") {
		if strings.HasSuffix(host, "]") {
			return host == "[::1]"
		}
		h, p, err := net.SplitHostPort(host)
		return err == nil && h == "::1" && isValidPort(p)
	}
	if host == "::1" {
		return true
	}
	if strings.Contains(host, ":") {
		h, p, err := net.SplitHostPort(host)
		if err != nil || !isValidPort(p) {
			return false
		}
		hl := strings.ToLower(h)
		return hl == "127.0.0.1" || hl == "localhost"
	}
	hl := strings.ToLower(host)
	return hl == "127.0.0.1" || hl == "localhost"
}

// isPublicPackAssetRequest reports whether the request is a public read-only static asset
// fetch under /packs/* (e.g. pack.json, preview.png, thumbs, videos, 3D models) which
// MCP App sandboxed iframes (Origin: null / IDE webview origins) must be able to load.
func isPublicPackAssetRequest(method, path string) bool {
	if !strings.HasPrefix(path, "/packs/") {
		return false
	}
	switch method {
	case http.MethodGet, http.MethodHead, http.MethodOptions:
		return true
	default:
		return false
	}
}

func isMCPPath(path string) bool {
	return path == "/mcp" || strings.HasPrefix(path, "/mcp/")
}

// isForbiddenMCPBrowserRequest returns true when a request to /mcp carries browser
// Origin or Sec-Fetch-Site headers. Native IDE MCP clients (Claude/Cursor/Codex/Antigravity)
// never send browser Origin or Sec-Fetch-Site headers.
func isForbiddenMCPBrowserRequest(r *http.Request) bool {
	if strings.TrimSpace(r.Header.Get("Origin")) != "" {
		return true
	}
	if strings.TrimSpace(r.Header.Get("Sec-Fetch-Site")) != "" {
		return true
	}
	return false
}

// requiresAuth reports whether the route requires a valid Bearer token and whether
// a ?token= query parameter fallback is permitted (for SSE EventSource / WebSocket clients).
func requiresAuth(method, path string) (required bool, allowQueryParam bool) {
	if method == http.MethodOptions {
		return false, false
	}
	if isMCPPath(path) {
		return false, false
	}
	if strings.HasPrefix(path, "/audio/") {
		audioID := strings.TrimPrefix(path, "/audio/")
		if strings.HasPrefix(strings.ToLower(audioID), "tts-") {
			return true, true
		}
	}
	switch path {
	case "/ws/voice", "/api/events":
		return true, true
	case "/api/config",
		"/api/voice/providers",
		"/api/voice/speaker/status",
		"/api/voice/speaker/owner/status",
		"/api/voice/runtime",
		"/api/triage",
		"/api/state",
		"/api/companion/memory",
		"/api/companion/models",
		"/api/system/resources",
		"/api/agents":
		return true, false
	}
	if strings.HasPrefix(path, "/api/") {
		if method != http.MethodGet && method != http.MethodHead {
			return true, false
		}
	}
	return false, false
}

func extractRequestToken(r *http.Request, allowQueryParam bool) string {
	if auth := strings.TrimSpace(r.Header.Get("Authorization")); len(auth) > 7 && strings.EqualFold(auth[:7], "Bearer ") {
		if tok := strings.TrimSpace(auth[7:]); tok != "" {
			return tok
		}
	}
	if hdr := strings.TrimSpace(r.Header.Get(AuthTokenHeader)); hdr != "" {
		return hdr
	}
	if allowQueryParam && r.URL != nil {
		if q := strings.TrimSpace(r.URL.Query().Get("token")); q != "" {
			return q
		}
	}
	return ""
}

func tokensEqual(got, expected string) bool {
	if got == "" || expected == "" || len(got) != len(expected) {
		return false
	}
	return subtle.ConstantTimeCompare([]byte(got), []byte(expected)) == 1
}
