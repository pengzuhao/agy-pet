package server

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/mcp"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

func TestAuthTokenPersistenceRotationAndCleanup(t *testing.T) {
	dir := t.TempDir()
	tokenPath := filepath.Join(dir, AuthTokenFileName)

	tok1, err := GenerateAuthToken()
	if err != nil {
		t.Fatalf("GenerateAuthToken failed: %v", err)
	}
	if len(tok1) != 64 {
		t.Fatalf("expected 64-char hex token, got len=%d (%q)", len(tok1), tok1)
	}
	if err := WriteAuthTokenAtomic(tokenPath, tok1); err != nil {
		t.Fatalf("WriteAuthTokenAtomic failed: %v", err)
	}
	if runtime.GOOS != "windows" {
		info, err := os.Stat(tokenPath)
		if err != nil {
			t.Fatalf("stat auth.token: %v", err)
		}
		if perm := info.Mode().Perm(); perm != 0o600 {
			t.Fatalf("expected 0600 permissions on auth.token, got %04o", perm)
		}
	}
	loaded, err := LoadAuthToken(tokenPath)
	if err != nil || loaded != tok1 {
		t.Fatalf("LoadAuthToken got (%q, %v), want %q", loaded, err, tok1)
	}

	// Simulate rotation by a newer daemon instance.
	tok2, err := GenerateAuthToken()
	if err != nil || tok2 == tok1 {
		t.Fatalf("second GenerateAuthToken failed or collided: %v", err)
	}
	if err := WriteAuthTokenAtomic(tokenPath, tok2); err != nil {
		t.Fatalf("rotate auth.token failed: %v", err)
	}

	// Old instance cleanup must NOT clobber rotated token.
	CleanupAuthTokenIfMatches(tokenPath, tok1)
	if still, err := LoadAuthToken(tokenPath); err != nil || still != tok2 {
		t.Fatalf("old cleanup clobbered rotated token: got (%q, %v), want %q", still, err, tok2)
	}

	// Matching instance cleanup removes token file cleanly.
	CleanupAuthTokenIfMatches(tokenPath, tok2)
	if _, err := os.Stat(tokenPath); !os.IsNotExist(err) {
		t.Fatalf("expected auth.token removed on matching cleanup, err=%v", err)
	}
}

func TestSecurityBearerAuthAcrossAllProtectedAndPublicRoutes(t *testing.T) {
	h := newTestHarness(t, nil)
	unauthClient := inMemClient(h.handler)
	wrongTokClient := inMemAuthClient(h.handler, "deadbeef-wrong-token")
	xHeaderClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			clone.Header.Set(AuthTokenHeader, h.srv.AuthToken())
			rec := httptest.NewRecorder()
			h.handler.ServeHTTP(rec, clone)
			return rec.Result(), nil
		}),
	}

	// 1. All mutating /api/* routes + sensitive GET routes MUST return 401 without valid Bearer token.
	protectedRoutes := []struct {
		method string
		path   string
		body   string
	}{
		// Sensitive GETs
		{http.MethodGet, "/api/config", ""},
		{http.MethodGet, "/api/state", ""},
		{http.MethodGet, "/api/triage", ""},
		{http.MethodGet, "/api/voice/providers", ""},
		{http.MethodGet, "/api/voice/speaker/status", ""},
		{http.MethodGet, "/api/voice/speaker/owner/status", ""},
		{http.MethodGet, "/api/voice/runtime", ""},
		{http.MethodGet, "/api/companion/models", ""},
		{http.MethodGet, "/api/system/resources", ""},
		{http.MethodGet, "/api/agents", ""},
		{http.MethodGet, "/ws/voice", ""},
		{http.MethodGet, "/api/events", ""},

		// Mutating lifecycle / config / resources
		{http.MethodPost, "/api/lifecycle", `{"action":"show_pet"}`},
		{http.MethodPost, "/api/reload", `{}`},
		{http.MethodPost, "/api/shutdown", `{}`},
		{http.MethodPost, "/api/config", `{"companionEnabled":true}`},
		{http.MethodPost, "/api/personas/import", `{}`},
		{http.MethodDelete, "/api/personas/custom-none", ""},
		{http.MethodPost, "/api/voices/import", `{}`},
		{http.MethodDelete, "/api/voices/custom-none", ""},
		{http.MethodPost, "/api/packs/install", `{"id":"test"}`},
		{http.MethodPost, "/api/packs/import-3d", `{}`},
		{http.MethodPost, "/api/packs/import-pack", `{}`},
		{http.MethodDelete, "/api/packs/custom-none", ""},

		// Mutating voice / interaction / system / approval / quota / motion
		{http.MethodPost, "/api/voice/setup", `{}`},
		{http.MethodPost, "/api/voice/stop", `{}`},
		{http.MethodPost, "/api/voice/uninstall", `{}`},
		{http.MethodPost, "/api/voice/input", `{"text":"hi","mode":"dispatch"}`},
		{http.MethodPost, "/api/voice/transcribe", `{}`},
		{http.MethodPost, "/api/voice/dictation", `{}`},
		{http.MethodPost, "/api/voice/turn-detect", `{}`},
		{http.MethodPost, "/api/voice/speaker/reset", `{}`},
		{http.MethodPost, "/api/voice/speaker/probe", `{}`},
		{http.MethodPost, "/api/voice/providers/test", `{}`},
		{http.MethodPost, "/api/voice/warmup", `{}`},
		{http.MethodPost, "/api/voice/barge-in", `{}`},
		{http.MethodPost, "/api/voice/audition", `{}`},
		{http.MethodPost, "/api/voice/speak", `{}`},
		{http.MethodPost, "/api/interact", `{"action":"pet"}`},
		{http.MethodPost, "/api/system/event", `{}`},
		{http.MethodPost, "/api/system/snapshot", `{}`},
		{http.MethodPost, "/api/system/snooze", `{}`},
		{http.MethodPost, "/api/showcase/start", `{}`},
		{http.MethodPost, "/api/showcase/stop", `{}`},
		{http.MethodPost, "/api/approval/apr-1", `{"decision":"allow"}`},
		{http.MethodPost, "/api/quota/refresh", `{}`},
		{http.MethodPost, "/api/tasks/ack", `{}`},
		{http.MethodPost, "/api/motion/play", `{}`},

		// Mutating agents / hooks / LS
		{http.MethodPost, "/api/agents/claude/install", `{}`},
		{http.MethodPost, "/api/agents/claude/uninstall", `{}`},
		{http.MethodPost, "/api/agents/claude/hook/PreToolUse", `{}`},
		{http.MethodPost, "/api/agents/generic/event", `{}`},
		{http.MethodPost, "/api/hooks/PreToolUse", `{}`},
		{http.MethodPost, "/api/ls/connect", `{}`},
	}

	for _, tc := range protectedRoutes {
		for name, cli := range map[string]*http.Client{"missing": unauthClient, "wrong": wrongTokClient} {
			var body io.Reader
			if tc.body != "" {
				body = strings.NewReader(tc.body)
			}
			req, err := http.NewRequest(tc.method, h.baseURL+tc.path, body)
			if err != nil {
				t.Fatalf("new req %s %s: %v", tc.method, tc.path, err)
			}
			resp, err := cli.Do(req)
			if err != nil {
				t.Fatalf("%s token %s %s errored: %v", name, tc.method, tc.path, err)
			}
			resp.Body.Close()
			if resp.StatusCode != http.StatusUnauthorized {
				t.Fatalf("%s token %s %s: expected 401, got %d", name, tc.method, tc.path, resp.StatusCode)
			}
		}
	}

	// 2. ?token= query param MUST NOT work on REST routes like GET/POST /api/config, /api/state, /api/triage.
	for _, tc := range [][2]string{
		{http.MethodGet, "/api/config"},
		{http.MethodPost, "/api/config"},
		{http.MethodGet, "/api/state"},
		{http.MethodGet, "/api/triage"},
	} {
		req, _ := http.NewRequest(tc[0], h.baseURL+tc[1]+"?token="+h.srv.AuthToken(), strings.NewReader(`{}`))
		resp, err := unauthClient.Do(req)
		if err != nil || resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("%s %s?token=... must be rejected with 401, got err=%v resp=%v", tc[0], tc[1], err, resp)
		}
		resp.Body.Close()
	}

	// 3. Valid X-AgyPet-Token header and Authorization: Bearer succeed on sensitive GETs and POSTs.
	for _, cli := range []*http.Client{h.client, xHeaderClient} {
		for _, p := range []string{
			"/api/config",
			"/api/state",
			"/api/triage",
			"/api/voice/providers",
			"/api/voice/speaker/status",
			"/api/voice/speaker/owner/status",
			"/api/voice/runtime",
			"/api/companion/models",
			"/api/system/resources",
			"/api/agents",
		} {
			resp, err := cli.Get(h.baseURL + p)
			if err != nil || resp.StatusCode != http.StatusOK {
				t.Fatalf("authenticated GET %s failed: err=%v resp=%v", p, err, resp)
			}
			resp.Body.Close()
		}
	}

	// 3b. Synthesized TTS audio (/audio/tts-*) requires auth (header or ?token=), while static cues stay readable.
	ttsID := h.srv.deps.AudioCache.Put([]byte("RIFF-SECRET-TTS"))
	ttsPath := "/audio/" + ttsID + ".wav"
	if resp, err := unauthClient.Get(h.baseURL + ttsPath); err != nil || resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauthenticated GET %s expected 401, got err=%v resp=%v", ttsPath, err, resp)
	} else {
		resp.Body.Close()
	}
	if resp, err := unauthClient.Get(h.baseURL + ttsPath + "?token=" + h.srv.AuthToken()); err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("query-token GET %s expected 200, got err=%v resp=%v", ttsPath, err, resp)
	} else {
		resp.Body.Close()
	}
	if resp, err := h.client.Get(h.baseURL + ttsPath); err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("Bearer GET %s expected 200, got err=%v resp=%v", ttsPath, err, resp)
	} else {
		resp.Body.Close()
	}

	// 4. Public read endpoints (/api/health, /audio/*) stay readable without token,
	//    but MUST reject Origin: null & foreign origins with 403.
	publicStrictGets := []string{"/api/health", "/audio/meow.wav"}
	for _, p := range publicStrictGets {
		resp, err := unauthClient.Get(h.baseURL + p)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("public GET %s without Origin failed: err=%v resp=%v", p, err, resp)
		}
		resp.Body.Close()

		for _, badOrigin := range []string{"null", "https://evil.example"} {
			req, _ := http.NewRequest(http.MethodGet, h.baseURL+p, nil)
			req.Header.Set("Origin", badOrigin)
			respBad, err := unauthClient.Do(req)
			if err != nil || respBad.StatusCode != http.StatusForbidden {
				t.Fatalf("GET %s with Origin=%q expected 403, got err=%v resp=%v", p, badOrigin, err, respBad)
			}
			respBad.Body.Close()
		}
	}

	// 5. Public read-only /packs/* assets MUST allow Origin: null and IDE webview origins
	//    with ACAO: * so sandboxed MCP App panel.html iframes can load videos/manifests.
	for _, orig := range []string{"", "null", "vscode-webview://0123456789abcdef", "http://127.0.0.1:17388"} {
		for _, method := range []string{http.MethodGet, http.MethodHead} {
			req, _ := http.NewRequest(method, h.baseURL+"/packs/dafeiyu/pack.json", nil)
			if orig != "" {
				req.Header.Set("Origin", orig)
			}
			resp, err := unauthClient.Do(req)
			if err != nil || resp.StatusCode != http.StatusOK {
				t.Fatalf("%s /packs/dafeiyu/pack.json with Origin=%q failed: err=%v resp=%v", method, orig, err, resp)
			}
			if acao := resp.Header.Get("Access-Control-Allow-Origin"); acao != "*" {
				t.Fatalf("%s /packs/dafeiyu/pack.json with Origin=%q expected ACAO=*, got %q", method, orig, acao)
			}
			resp.Body.Close()
		}
	}
	// Mutating methods on /packs/* must still be rejected for untrusted origins.
	reqPostPack, _ := http.NewRequest(http.MethodPost, h.baseURL+"/packs/dafeiyu/pack.json", strings.NewReader(`{}`))
	reqPostPack.Header.Set("Origin", "null")
	respPostPack, err := unauthClient.Do(reqPostPack)
	if err != nil || respPostPack.StatusCode != http.StatusForbidden {
		t.Fatalf("POST /packs/* with Origin=null expected 403, got err=%v resp=%v", err, respPostPack)
	}
	respPostPack.Body.Close()
}

func TestSecurityDNSRebindingHostValidation(t *testing.T) {
	h := newTestHarness(t, nil)

	// Allowed loopback Hosts (plus empty Host for in-memory requests)
	for _, host := range []string{
		"",
		"127.0.0.1",
		"127.0.0.1:17388",
		"localhost",
		"LOCALHOST:17388",
		"[::1]",
		"[::1]:17388",
		"::1",
	} {
		req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/health", nil)
		req.Host = host
		rec := httptest.NewRecorder()
		h.handler.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("allowed Host %q expected 200, got %d (body=%s)", host, rec.Code, rec.Body.String())
		}
	}

	// DNS rebinding / spoofed external Host headers MUST be rejected with 403 across all routes.
	badHosts := []string{
		"evil.example",
		"evil.example:17388",
		"127.0.0.1.evil.com:17388",
		"localhost.evil.com:17388",
		"127.0.0.1@evil.com:17388",
		"127.0.0.1:99999",
		"[::2]:17388",
		"169.254.169.254:17388",
	}
	for _, host := range badHosts {
		for _, path := range []string{"/api/health", "/api/state", "/api/triage", "/packs/dafeiyu/pack.json", "/mcp"} {
			req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388"+path, nil)
			req.Host = host
			req.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
			rec := httptest.NewRecorder()
			h.handler.ServeHTTP(rec, req)
			if rec.Code != http.StatusForbidden {
				t.Fatalf("Host=%q on %s expected 403, got %d (body=%s)", host, path, rec.Code, rec.Body.String())
			}
		}
	}
}

func TestSecurityNoAPIKeyLeakageOverRESTAndSSE(t *testing.T) {
	h := newTestHarness(t, nil)

	secrets := []string{
		"sk-volc-super-secret-key-1111",
		"sk-dash-super-secret-key-2222",
		"sk-dg-super-secret-key-3333",
		"sk-oai-super-secret-key-4444",
		"sk-llm-super-secret-key-5555",
	}
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			Volcengine:       &model.VoiceProviderEndpointPatch{APIKey: &secrets[0]},
			DashScope:        &model.VoiceProviderEndpointPatch{APIKey: &secrets[1]},
			Deepgram:         &model.VoiceProviderEndpointPatch{APIKey: &secrets[2]},
			OpenAICompatible: &model.VoiceProviderEndpointPatch{APIKey: &secrets[3]},
		},
		DirectLLM: &model.DirectLLMPatch{APIKey: &secrets[4]},
	}); err != nil {
		t.Fatalf("seed secrets failed: %v", err)
	}

	assertNoSecrets := func(label, body string) {
		t.Helper()
		for _, sec := range secrets {
			if strings.Contains(body, sec) {
				t.Fatalf("%s leaked plaintext secret %q in payload: %s", label, sec, body)
			}
		}
		if !strings.Contains(body, "****") {
			t.Fatalf("%s expected masked key markers (****), got: %s", label, body)
		}
	}

	// 1. REST GET /api/config and GET /api/state
	for _, ep := range []string{"/api/config", "/api/state"} {
		resp, err := h.client.Get(h.baseURL + ep)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("GET %s failed: err=%v resp=%v", ep, err, resp)
		}
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		assertNoSecrets("GET "+ep, string(raw))
	}

	// 2. SSE broadcasts (config, state, config_updated) via lifecycle restart (ParentPID == 0)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	if _, err := h.srv.ExecuteLifecycle(context.Background(), "restart", "test_sanitize"); err != nil {
		t.Fatalf("ExecuteLifecycle restart failed: %v", err)
	}

	seenTypes := map[string]bool{}
	deadline := time.After(1 * time.Second)
	for !(seenTypes["config"] && seenTypes["state"] && seenTypes["config_updated"]) {
		select {
		case ev := <-sseCh:
			if ev.Type == "config" || ev.Type == "state" || ev.Type == "config_updated" {
				assertNoSecrets("SSE "+ev.Type, string(ev.Data))
				seenTypes[ev.Type] = true
			}
		case <-deadline:
			t.Fatalf("timed out waiting for SSE events; seen=%+v", seenTypes)
		}
	}
}

func TestSecurityVoiceWebSocketTokenAndOriginEnforcement(t *testing.T) {
	h := newTestHarness(t, nil)
	ts := httptest.NewServer(h.handler)
	defer ts.Close()
	addr := strings.TrimPrefix(ts.URL, "http://")

	dialWS := func(path, origin, authHeader string) string {
		t.Helper()
		conn, err := net.DialTimeout("tcp", addr, 2*time.Second)
		if err != nil {
			t.Fatalf("dial ws: %v", err)
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
		var b strings.Builder
		fmt.Fprintf(&b, "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n", path, addr)
		if origin != "" {
			fmt.Fprintf(&b, "Origin: %s\r\n", origin)
		}
		if authHeader != "" {
			fmt.Fprintf(&b, "Authorization: %s\r\n", authHeader)
		}
		b.WriteString("\r\n")
		if _, err := conn.Write([]byte(b.String())); err != nil {
			t.Fatalf("write ws req: %v", err)
		}
		line, err := bufio.NewReader(conn).ReadString('\n')
		if err != nil {
			t.Fatalf("read ws status: %v", err)
		}
		return line
	}

	// Origin: null -> 403 even with valid token
	if got := dialWS("/ws/voice", "null", "Bearer "+h.srv.AuthToken()); !strings.Contains(got, "403") {
		t.Fatalf("expected 403 for Origin: null on /ws/voice, got %q", got)
	}
	// Missing token -> 401
	if got := dialWS("/ws/voice", "", ""); !strings.Contains(got, "401") {
		t.Fatalf("expected 401 for unauthenticated /ws/voice, got %q", got)
	}
	// Valid query token with trusted agypet://app origin -> 101 Switching Protocols
	if got := dialWS("/ws/voice?token="+h.srv.AuthToken(), "agypet://app", ""); !strings.Contains(got, "101") {
		t.Fatalf("expected 101 for ?token= with agypet://app origin, got %q", got)
	}
}

func TestSecurityMCPEndpointRejectsAllBrowserOriginsAndEnforcesSessions(t *testing.T) {
	h := newTestHarness(t, nil)
	mcpSrv, err := mcp.New(mcp.Options{
		RepoRoot:    h.repoRoot,
		ConfigStore: h.srv.deps.ConfigStore,
		DaemonURL:   h.baseURL,
		Mode:        "embedded",
		PackLoader:  h.srv.deps.PackLoader,
		HTTPClient:  h.client,
	})
	if err != nil {
		t.Fatalf("mcp.New: %v", err)
	}
	defer mcpSrv.Close()

	// Mount /mcp directly on a fresh server to verify end-to-end middleware + http_handler.go.
	srv := New(Dependencies{
		ConfigStore: h.srv.deps.ConfigStore,
		Hub:         h.hub,
		Machine:     h.machine,
		Approvals:   h.srv.deps.Approvals,
		AudioCache:  h.srv.deps.AudioCache,
		PackLoader:  h.srv.deps.PackLoader,
		TTS:         h.ttsMgr,
		Dispatcher:  h.dispatcher,
		Companion:   h.companion,
		Quota:       h.srv.deps.Quota,
		MCPHandler:  mcpSrv,
	})
	defer srv.Close()
	cli := inMemClient(srv.Handler())

	initBody := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}`

	// 1. ANY browser Origin (including null, localhost, agypet://app, evil.com) MUST be 403 on /mcp.
	for _, orig := range []string{"null", "https://evil.example", "http://127.0.0.1:17388", "agypet://app", "https://agypet.local"} {
		req, _ := http.NewRequest(http.MethodPost, h.baseURL+"/mcp", strings.NewReader(initBody))
		req.Header.Set("Origin", orig)
		resp, err := cli.Do(req)
		if err != nil || resp.StatusCode != http.StatusForbidden {
			t.Fatalf("POST /mcp with Origin=%q expected 403, got err=%v resp=%v", orig, err, resp)
		}
		resp.Body.Close()
	}

	// 2. Browser Sec-Fetch-Site MUST be rejected with 403 on /mcp.
	for _, sfs := range []string{"cross-site", "same-site", "same-origin", "none"} {
		req, _ := http.NewRequest(http.MethodPost, h.baseURL+"/mcp", strings.NewReader(initBody))
		req.Header.Set("Sec-Fetch-Site", sfs)
		resp, err := cli.Do(req)
		if err != nil || resp.StatusCode != http.StatusForbidden {
			t.Fatalf("POST /mcp with Sec-Fetch-Site=%q expected 403, got err=%v resp=%v", sfs, err, resp)
		}
		resp.Body.Close()
	}

	// 3. Native IDE client (no Origin, no Sec-Fetch-Site, no Bearer token) can initialize and get a session ID.
	respInit, err := cli.Post(h.baseURL+"/mcp", "application/json", strings.NewReader(initBody))
	if err != nil || respInit.StatusCode != http.StatusOK {
		t.Fatalf("native POST /mcp initialize failed: err=%v resp=%v", err, respInit)
	}
	sid := respInit.Header.Get("Mcp-Session-Id")
	respInit.Body.Close()
	if sid == "" {
		t.Fatal("expected non-empty Mcp-Session-Id")
	}

	// 4. Unknown Mcp-Session-Id -> 404 Not Found.
	reqBadSID, _ := http.NewRequest(http.MethodPost, h.baseURL+"/mcp", strings.NewReader(`{"jsonrpc":"2.0","method":"notifications/initialized"}`))
	reqBadSID.Header.Set("Mcp-Session-Id", "forged-unknown-session")
	respBadSID, err := cli.Do(reqBadSID)
	if err != nil || respBadSID.StatusCode != http.StatusNotFound {
		t.Fatalf("unknown Mcp-Session-Id expected 404, got err=%v resp=%v", err, respBadSID)
	}
	respBadSID.Body.Close()

	// 5. Open SSE stream bound to session, then DELETE /mcp -> closes SSE stream and evicts session!
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	sseDone := make(chan struct{})
	sseReady := make(chan struct{})
	go func() {
		defer close(sseDone)
		req, _ := http.NewRequest(http.MethodGet, ts.URL+"/mcp", nil)
		req.Header.Set("Accept", "text/event-stream")
		req.Header.Set("Mcp-Session-Id", sid)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			return
		}
		defer resp.Body.Close()
		br := bufio.NewReader(resp.Body)
		_, _ = br.ReadString('\n')
		close(sseReady)
		_, _ = io.ReadAll(br)
	}()

	select {
	case <-sseReady:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for MCP SSE stream")
	}

	reqDel, _ := http.NewRequest(http.MethodDelete, ts.URL+"/mcp", nil)
	reqDel.Header.Set("Mcp-Session-Id", sid)
	respDel, err := http.DefaultClient.Do(reqDel)
	if err != nil || respDel.StatusCode != http.StatusNoContent {
		t.Fatalf("DELETE /mcp expected 204, got err=%v resp=%v", err, respDel)
	}
	respDel.Body.Close()

	select {
	case <-sseDone:
	case <-time.After(2 * time.Second):
		t.Fatal("expected DELETE /mcp to close session-bound SSE stream promptly")
	}

	// 6. Reusing evicted session ID MUST return 404 Not Found.
	reqEvicted, _ := http.NewRequest(http.MethodPost, h.baseURL+"/mcp", strings.NewReader(`{"jsonrpc":"2.0","method":"notifications/initialized"}`))
	reqEvicted.Header.Set("Mcp-Session-Id", sid)
	respEvicted, err := cli.Do(reqEvicted)
	if err != nil || respEvicted.StatusCode != http.StatusNotFound {
		t.Fatalf("evicted Mcp-Session-Id expected 404, got err=%v resp=%v", err, respEvicted)
	}
	respEvicted.Body.Close()
}

func TestTTSManagerSendsBearerTokenOnAllVoiceEngineCalls(t *testing.T) {
	const wantToken = "test-voice-engine-token-0123456789abcdef"
	var mu sync.Mutex
	seenPaths := map[string]string{}

	mockClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		seenPaths[r.URL.Path] = r.Header.Get("Authorization")
		mu.Unlock()

		if r.URL.Path != "/health" && r.Header.Get("Authorization") != "Bearer "+wantToken {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true,"pid":999,"rssMb":128,"metalActiveMb":64}`))
		case "/synthesize":
			_, _ = w.Write([]byte("RIFF-WAV"))
		case "/synthesize/stream":
			w.Header().Set("X-Audio-Sample-Rate", "24000")
			w.Header().Set("X-Audio-Channels", "1")
			w.Header().Set("X-Audio-Bits", "16")
			_, _ = w.Write([]byte{0x01, 0x02, 0x03, 0x04})
		case "/stt/warmup", "/stt/keepalive", "/cancel", "/shutdown":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			_, _ = w.Write([]byte(`{"ok":true,"text":"hello","backend":"qwen3_asr"}`))
		case "/vad/turn_detect":
			_, _ = w.Write([]byte(`{"complete":true,"probability":0.95,"recommended_wait_ms":0,"engine":"mock"}`))
		case "/speaker/status":
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"lockState":"unlocked"}`))
		case "/speaker/reset":
			_, _ = w.Write([]byte(`{"ok":true,"lockState":"unlocked","reset":true}`))
		case "/speaker/probe":
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"hasSpeech":true,"allowed":true,"filtered":false}`))
		case "/voices":
			_, _ = w.Write([]byte(`{"voices":[{"id":"mochi_moe","name":"Mochi"}]}`))
		default:
			http.NotFound(w, r)
		}
	}))

	mgr := tts.NewManager(tts.Options{
		BaseURL:      "http://mock-voice.local",
		HTTPClient:   mockClient,
		DisableSpawn: true,
		AuthToken:    wantToken,
	})
	defer mgr.Close()

	ctx := context.Background()
	if _, err := mgr.Synthesize(ctx, tts.SynthesizeRequest{Text: "hi", VoiceID: "mochi_moe"}); err != nil {
		t.Fatalf("Synthesize: %v", err)
	}
	if _, err := mgr.StreamSynthesizePCM(ctx, tts.SynthesizeRequest{Text: "hi", VoiceID: "mochi_moe"}, func([]byte) error { return nil }); err != nil {
		t.Fatalf("StreamSynthesizePCM: %v", err)
	}
	if err := mgr.WarmupSTT(ctx, "qwen3_asr"); err != nil {
		t.Fatalf("WarmupSTT: %v", err)
	}
	if err := mgr.KeepaliveSTT(ctx); err != nil {
		t.Fatalf("KeepaliveSTT: %v", err)
	}
	if _, err := mgr.Transcribe(ctx, []byte("RIFF0000WAVE"), "qwen3_asr", "auto", nil, ""); err != nil {
		t.Fatalf("Transcribe: %v", err)
	}
	if _, err := mgr.TurnDetect(ctx, nil, 16000, "hello"); err != nil {
		t.Fatalf("TurnDetect: %v", err)
	}
	if _, err := mgr.SpeakerStatus(ctx, "s1"); err != nil {
		t.Fatalf("SpeakerStatus: %v", err)
	}
	if _, err := mgr.SpeakerProbe(ctx, []byte{1, 2, 3, 4}, "audio/pcm", 16000, "s1", "balanced", false, true, true); err != nil {
		t.Fatalf("SpeakerProbe: %v", err)
	}
	if _, err := mgr.SpeakerReset(ctx, "s1", "test"); err != nil {
		t.Fatalf("SpeakerReset: %v", err)
	}
	if _, err := mgr.FetchVoices(ctx); err != nil {
		t.Fatalf("FetchVoices: %v", err)
	}
	_ = mgr.ProcessInfo(ctx)
	mgr.Cancel(ctx)
	mgr.StopProcess(ctx)

	wantAuth := "Bearer " + wantToken
	for _, p := range []string{"/health", "/synthesize", "/synthesize/stream", "/stt/warmup", "/stt/keepalive", "/stt/transcribe", "/vad/turn_detect", "/speaker/status", "/speaker/probe", "/speaker/reset", "/voices", "/cancel", "/shutdown"} {
		mu.Lock()
		got := seenPaths[p]
		mu.Unlock()
		if got != wantAuth {
			t.Errorf("voice-engine %s Authorization=%q, want %q", p, got, wantAuth)
		}
	}
}

func TestLargeJSONAudioUploadExceeding2MiBNotTruncated(t *testing.T) {
	h := newTestHarness(t, nil)

	// Build a valid 2.4 MiB WAV (>2 MiB default decodeJSON cap, <16 MiB route MaxBytesReader).
	wav := make([]byte, 44+2400*1024)
	copy(wav[0:4], "RIFF")
	copy(wav[8:12], "WAVE")
	copy(wav[12:16], "fmt ")
	copy(wav[36:40], "data")
	payload, err := json.Marshal(map[string]any{
		"audioBase64": base64.StdEncoding.EncodeToString(wav),
		"language":    "zh",
		"source":      "ptt",
	})
	if err != nil {
		t.Fatalf("marshal large json: %v", err)
	}
	if len(payload) <= 2<<20 {
		t.Fatalf("expected >2 MiB JSON payload, got %d bytes", len(payload))
	}

	resp, err := h.client.Post(h.baseURL+"/api/voice/transcribe", "application/json", strings.NewReader(string(payload)))
	if err != nil {
		t.Fatalf("POST /api/voice/transcribe failed: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	// Must NOT fail with 400 invalid json (EOF from 2MiB LimitReader truncation).
	if resp.StatusCode == http.StatusBadRequest {
		t.Fatalf("large JSON audio upload truncated by 2 MiB limit: status=400 body=%s", string(body))
	}
}

func TestReconcileIntervalBacksOffAfterUnreadWindowAndCloseGuardsActivity(t *testing.T) {
	h := newTestHarness(t, nil)
	h.machine.CompleteSessionWithAgent("agy-old-unread", "agy", "Antigravity", "", "finished task", "done")
	tr := h.srv.getReconcileTracker()

	// Within 3 minutes: stays capped at 3s for prompt badge clearing.
	if got := h.srv.nextReconcileInterval(tr, 10*time.Second, time.Now().Add(time.Minute)); got > defaultReconcileUnreadInterval {
		t.Fatalf("expected <=%v within 3m unread window, got %v", defaultReconcileUnreadInterval, got)
	}
	// Past 3 minutes: backs off to 15s max idle interval.
	if got := h.srv.nextReconcileInterval(tr, 10*time.Second, time.Now().Add(4*time.Minute)); got != defaultReconcileMaxIdleInterval {
		t.Fatalf("expected backoff to %v past 3m unread window, got %v", defaultReconcileMaxIdleInterval, got)
	}

	// Closing the server and invoking notifyReconcileActivity must NOT leak tracker back into reconcileTrackers.
	h.srv.Close()
	h.srv.cleanupReconcileTracker()
	h.srv.notifyReconcileActivity()
	reconcileTrackersMu.Lock()
	_, leaked := reconcileTrackers[h.srv]
	reconcileTrackersMu.Unlock()
	if leaked {
		t.Fatal("notifyReconcileActivity re-inserted tracker after Server.Close()")
	}
}

func TestHandleHookNilDispatcherAndCompanionNoPanic(t *testing.T) {
	h := newTestHarness(t, nil)
	srv := New(Dependencies{
		ConfigStore: h.srv.deps.ConfigStore,
		Hub:         h.hub,
		Machine:     h.machine,
		Approvals:   h.srv.deps.Approvals,
		AudioCache:  h.srv.deps.AudioCache,
		PackLoader:  h.srv.deps.PackLoader,
		TTS:         nil,
		Dispatcher:  nil,
		Companion:   nil,
	})
	defer srv.Close()

	cli := inMemAuthClient(srv.Handler(), srv.AuthToken())
	resp, err := cli.Post(h.baseURL+"/api/hooks/SessionStart", "application/json", strings.NewReader(`{"conversation_id":"nil-deps-conv","cwd":"/tmp"}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/hooks/SessionStart with nil Dispatcher/Companion failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	respLS, err := cli.Post(h.baseURL+"/api/ls/connect", "application/json", strings.NewReader(`{}`))
	if err != nil || respLS.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/ls/connect with nil Dispatcher failed: err=%v resp=%v", err, respLS)
	}
	respLS.Body.Close()
}
