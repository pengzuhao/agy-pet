package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func inMemClient(h http.Handler) *http.Client {
	return &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			resp := rec.Result()
			if resp.Body == nil {
				resp.Body = io.NopCloser(strings.NewReader(""))
			}
			return resp, nil
		}),
	}
}

func createTestRepo(t *testing.T) string {
	t.Helper()
	repo := t.TempDir()
	for _, id := range []string{"dafeiyu", "gemini-chan"} {
		packDir := filepath.Join(repo, "packs", id)
		if err := os.MkdirAll(filepath.Join(packDir, "videos"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(packDir, "videos", "idle.mp4"), []byte("fake"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(packDir, "videos", "eat_gobble.mp4"), []byte("fake"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(packDir, "preview.png"), []byte{0x89, 'P', 'N', 'G'}, 0o644); err != nil {
			t.Fatal(err)
		}
		manifest := map[string]any{
			"id":       id,
			"name":     id + " Name",
			"selfName": id,
			"engine":   "video",
			"emoji":    "🐾",
			"videos": map[string]string{
				"idle":       "videos/idle.mp4",
				"eat_gobble": "videos/eat_gobble.mp4",
			},
			"motionCatalog": []map[string]string{
				{"id": "idle", "name": "待机", "emoji": "✨", "category": "core"},
				{"id": "eat_gobble", "name": "干饭", "emoji": "🍚", "category": "signature"},
			},
		}
		raw, _ := json.Marshal(manifest)
		if err := os.WriteFile(filepath.Join(packDir, "pack.json"), raw, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return repo
}

func decodeRPC(t *testing.T, raw []byte) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatalf("unmarshal response %q: %v", string(raw), err)
	}
	return out
}

func TestInitializePingNotificationsAndErrors(t *testing.T) {
	repo := createTestRepo(t)
	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: "http://127.0.0.1:1", // offline
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ctx := context.Background()

	// Initialize with explicit protocolVersion
	resp := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}`)))
	res := resp["result"].(map[string]any)
	if res["protocolVersion"] != "2025-03-26" {
		t.Fatalf("expected echoed protocolVersion 2025-03-26, got %v", res["protocolVersion"])
	}
	caps := res["capabilities"].(map[string]any)
	if _, ok := caps["tools"]; !ok {
		t.Fatalf("missing tools capability: %v", caps)
	}
	if _, ok := caps["resources"]; !ok {
		t.Fatalf("missing resources capability: %v", caps)
	}

	// Initialize without protocolVersion defaults to 2024-11-05
	respDefault := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":"init-2","method":"initialize","params":{}}`)))
	if respDefault["result"].(map[string]any)["protocolVersion"] != DefaultProtocolVersion {
		t.Fatalf("expected default protocolVersion %s, got %v", DefaultProtocolVersion, respDefault)
	}

	// Notification produces nil (no response)
	if out := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)); out != nil {
		t.Fatalf("expected nil response for notification, got %s", string(out))
	}

	// Ping returns {}
	pingResp := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"ping"}`)))
	if pingResp["error"] != nil {
		t.Fatalf("unexpected ping error: %v", pingResp["error"])
	}

	// Unknown method returns -32601
	unknownResp := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":3,"method":"foo/bar"}`)))
	errObj := unknownResp["error"].(map[string]any)
	if int(errObj["code"].(float64)) != -32601 {
		t.Fatalf("expected -32601, got %v", errObj)
	}

	// Invalid JSON returns -32700
	parseResp := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{bad json`)))
	if int(parseResp["error"].(map[string]any)["code"].(float64)) != -32700 {
		t.Fatalf("expected -32700, got %v", parseResp)
	}
}

func TestToolsListAndResourcesRead(t *testing.T) {
	repo := createTestRepo(t)
	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: DefaultDaemonURL,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ctx := context.Background()

	// tools/list
	toolsResp := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":10,"method":"tools/list"}`)))
	toolsList := toolsResp["result"].(map[string]any)["tools"].([]any)
	byName := map[string]map[string]any{}
	for _, item := range toolsList {
		m := item.(map[string]any)
		byName[m["name"].(string)] = m
	}

	expectedTools := []string{
		"pet_open_panel",
		"pet_status",
		"pet_switch_pack",
		"pet_set_idle_motion",
		"pet_play_motion",
		"pet_toggle_showcase",
		"pet_launch_desktop",
		"pet_app_state",
		"pet_app_update_config",
	}
	for _, name := range expectedTools {
		if _, ok := byName[name]; !ok {
			t.Fatalf("missing tool %q in tools/list", name)
		}
	}

	// Validate pet_open_panel _meta
	openMeta := byName["pet_open_panel"]["_meta"].(map[string]any)
	if openMeta["ui"].(map[string]any)["resourceUri"] != PanelResourceURI {
		t.Fatalf("unexpected resourceUri: %v", openMeta)
	}
	entrypoints := openMeta["com.google.antigravity/ui"].(map[string]any)["entrypoints"].([]any)
	if len(entrypoints) != 2 {
		t.Fatalf("expected 2 entrypoints, got %d", len(entrypoints))
	}
	aux := entrypoints[0].(map[string]any)
	if aux["type"] != "aux_pane" || aux["title"] != "AGY-Pet" || aux["hideFloatingComposer"] != true {
		t.Fatalf("unexpected aux_pane entrypoint: %v", aux)
	}
	global := entrypoints[1].(map[string]any)
	if global["type"] != "global" || global["title"] != "AGY-Pet" {
		t.Fatalf("unexpected global entrypoint: %v", global)
	}

	// Validate app-only visibility
	for _, appTool := range []string{"pet_app_state", "pet_app_update_config"} {
		vis := byName[appTool]["_meta"].(map[string]any)["ui"].(map[string]any)["visibility"].([]any)
		if len(vis) != 1 || vis[0] != "app" {
			t.Fatalf("expected visibility [app] on %s, got %v", appTool, vis)
		}
	}

	// resources/list
	resListResp := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":11,"method":"resources/list"}`)))
	resources := resListResp["result"].(map[string]any)["resources"].([]any)
	if len(resources) != 1 {
		t.Fatalf("expected 1 resource, got %d", len(resources))
	}
	res0 := resources[0].(map[string]any)
	if res0["uri"] != PanelResourceURI || res0["mimeType"] != MCPAppMimeType {
		t.Fatalf("unexpected resource metadata: %v", res0)
	}

	// resources/read
	readResp := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":12,"method":"resources/read","params":{"uri":"ui://agy-pet/panel.html"}}`)))
	contents := readResp["result"].(map[string]any)["contents"].([]any)
	if len(contents) != 1 {
		t.Fatalf("expected 1 resource content, got %d", len(contents))
	}
	c0 := contents[0].(map[string]any)
	if c0["uri"] != PanelResourceURI || c0["mimeType"] != MCPAppMimeType {
		t.Fatalf("unexpected content header: %v", c0)
	}
	html := c0["text"].(string)
	if len(html) == 0 || len(html) >= 200*1024 {
		t.Fatalf("unexpected panel.html size: %d bytes", len(html))
	}
	if strings.Contains(html, "<script src=") {
		t.Fatalf("panel.html must not depend on external CDN scripts")
	}
	for _, token := range []string{
		"ui/initialize",
		"ui/notifications/initialized",
		"ui/notifications/tool-result",
		"ui/notifications/host-context-changed",
		"tools/call",
		"ui/open-link",
		"https://github.com/pengzuhao/agy-pet",
		"--color-background-primary",
	} {
		if !strings.Contains(html, token) {
			t.Fatalf("panel.html missing expected token %q", token)
		}
	}
	uiMeta := c0["_meta"].(map[string]any)["ui"].(map[string]any)
	if uiMeta["prefersBorder"] != false {
		t.Fatalf("expected prefersBorder=false, got %v", uiMeta["prefersBorder"])
	}
	csp := uiMeta["csp"].(map[string]any)
	if csp["resourceDomains"].([]any)[0] != DefaultDaemonURL || csp["connectDomains"].([]any)[0] != DefaultDaemonURL {
		t.Fatalf("unexpected CSP domains: %v", csp)
	}
}

func TestToolsCallOnlineDaemon(t *testing.T) {
	repo := createTestRepo(t)

	var (
		mu             sync.Mutex
		cfg            = model.DefaultConfig()
		showcaseActive bool
		lastPlayedClip string
	)
	cfg.PackID = "dafeiyu"

	mockHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/health":
			_ = json.NewEncoder(w).Encode(model.HealthResponse{
				OK:          true,
				Version:     model.Version,
				LSConnected: true,
				TTSStatus:   "ready",
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/state":
			_ = json.NewEncoder(w).Encode(model.StateSnapshot{
				State:          model.StateIdle,
				Config:         cfg,
				ShowcaseActive: showcaseActive,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/packs":
			_ = json.NewEncoder(w).Encode([]model.PackManifest{
				{ID: "dafeiyu", Name: "大肥鱼", SelfName: "大肥鱼", Emoji: "🐋", Engine: "video"},
				{ID: "gemini-chan", Name: "Gemini 娘", SelfName: "Gemini 娘", Emoji: "🐱", Engine: "video"},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/api/config":
			var patch model.ConfigPatch
			_ = json.NewDecoder(r.Body).Decode(&patch)
			if patch.PackID != nil {
				cfg.PackID = *patch.PackID
			}
			if patch.PackIdleMotions != nil {
				if cfg.PackIdleMotions == nil {
					cfg.PackIdleMotions = map[string]model.PackIdleMotionConfig{}
				}
				for k, v := range *patch.PackIdleMotions {
					if v.Mode == "" || v.Mode == "default" {
						delete(cfg.PackIdleMotions, k)
					} else {
						cfg.PackIdleMotions[k] = v
					}
				}
			}
			if patch.TTSEnabled != nil {
				cfg.TTSEnabled = *patch.TTSEnabled
			}
			_ = json.NewEncoder(w).Encode(cfg)
		case r.Method == http.MethodPost && r.URL.Path == "/api/motion/play":
			var req struct {
				Clip string `json:"clip"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			lastPlayedClip = req.Clip
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "clip": req.Clip})
		case r.Method == http.MethodPost && r.URL.Path == "/api/showcase/start":
			showcaseActive = true
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "showcaseActive": true})
		case r.Method == http.MethodPost && r.URL.Path == "/api/showcase/stop":
			showcaseActive = false
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "showcaseActive": false})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})

	srv, err := New(Options{
		RepoRoot:   repo,
		DataDir:    t.TempDir(),
		DaemonURL:  DefaultDaemonURL,
		HTTPClient: inMemClient(mockHandler),
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ctx := context.Background()

	callTool := func(name string, args any) map[string]any {
		t.Helper()
		payload := map[string]any{
			"jsonrpc": "2.0",
			"id":      1,
			"method":  "tools/call",
			"params": map[string]any{
				"name":      name,
				"arguments": args,
			},
		}
		raw, _ := json.Marshal(payload)
		resp := decodeRPC(t, srv.HandleRaw(ctx, raw))
		if resp["error"] != nil {
			t.Fatalf("tool %s RPC error: %v", name, resp["error"])
		}
		return resp["result"].(map[string]any)
	}

	// pet_open_panel with empty {}
	openRes := callTool("pet_open_panel", map[string]any{})
	sc := openRes["structuredContent"].(map[string]any)
	if sc["daemonOnline"] != true || sc["lsConnected"] != true {
		t.Fatalf("expected online daemon & lsConnected, got %v", sc)
	}

	// pet_status
	stRes := callTool("pet_status", map[string]any{})
	if len(stRes["content"].([]any)) == 0 {
		t.Fatalf("expected non-empty content")
	}
	if stRes["structuredContent"].(map[string]any)["config"].(map[string]any)["packId"] != "dafeiyu" {
		t.Fatalf("unexpected packId in pet_status")
	}

	// pet_switch_pack
	swRes := callTool("pet_switch_pack", map[string]any{"packId": "gemini-chan"})
	if swRes["isError"] == true {
		t.Fatalf("unexpected switch error: %v", swRes)
	}
	if swRes["structuredContent"].(map[string]any)["config"].(map[string]any)["packId"] != "gemini-chan" {
		t.Fatalf("packId did not switch to gemini-chan")
	}

	// pet_set_idle_motion: pinned, carousel, default, and invalid
	pinRes := callTool("pet_set_idle_motion", map[string]any{"mode": "pinned", "pin": "eat_gobble"})
	if pinRes["structuredContent"].(map[string]any)["idleMotion"].(map[string]any)["mode"] != "pinned" {
		t.Fatalf("expected pinned mode: %v", pinRes)
	}
	carRes := callTool("pet_set_idle_motion", map[string]any{"mode": "carousel", "clips": []string{"idle", "eat_gobble"}})
	if carRes["structuredContent"].(map[string]any)["idleMotion"].(map[string]any)["mode"] != "carousel" {
		t.Fatalf("expected carousel mode: %v", carRes)
	}
	defRes := callTool("pet_set_idle_motion", map[string]any{"mode": "default"})
	if defRes["structuredContent"].(map[string]any)["idleMotion"].(map[string]any)["mode"] != "default" {
		t.Fatalf("expected default mode: %v", defRes)
	}
	badPin := callTool("pet_set_idle_motion", map[string]any{"mode": "pinned"})
	if badPin["isError"] != true {
		t.Fatalf("expected error for pinned without pin")
	}

	// pet_play_motion
	playRes := callTool("pet_play_motion", map[string]any{"clip": "eat_gobble", "label": "干饭"})
	if playRes["isError"] == true || lastPlayedClip != "eat_gobble" {
		t.Fatalf("expected eat_gobble played, got %v / %q", playRes, lastPlayedClip)
	}

	// pet_toggle_showcase start/stop
	shStart := callTool("pet_toggle_showcase", map[string]any{"action": "start"})
	if shStart["structuredContent"].(map[string]any)["showcaseActive"] != true {
		t.Fatalf("expected showcaseActive=true")
	}
	shStop := callTool("pet_toggle_showcase", map[string]any{"action": "stop"})
	if shStop["structuredContent"].(map[string]any)["showcaseActive"] != false {
		t.Fatalf("expected showcaseActive=false")
	}

	// pet_app_update_config & pet_app_state
	updRes := callTool("pet_app_update_config", map[string]any{"ttsEnabled": false})
	if updRes["structuredContent"].(map[string]any)["config"].(map[string]any)["ttsEnabled"] != false {
		t.Fatalf("expected ttsEnabled=false")
	}
	appState := callTool("pet_app_state", map[string]any{})
	if appState["structuredContent"].(map[string]any)["config"].(map[string]any)["ttsEnabled"] != false {
		t.Fatalf("expected persisted ttsEnabled=false in pet_app_state")
	}
}

func TestOfflineFallbackAndLaunchDesktop(t *testing.T) {
	repo := createTestRepo(t)
	dataDir := t.TempDir()

	var invokedScripts []string
	srvDarwin, err := New(Options{
		RepoRoot:  repo,
		DataDir:   dataDir,
		DaemonURL: "http://127.0.0.1:1", // unreachable
		GOOS:      "darwin",
		RunScript: func(_ context.Context, scriptPath string) (string, error) {
			invokedScripts = append(invokedScripts, filepath.Base(scriptPath))
			return "ok", nil
		},
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ctx := context.Background()

	// Offline pet_status reads local packs & config
	rawStatus := srvDarwin.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_status","arguments":{}}}`))
	sc := decodeRPC(t, rawStatus)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if sc["daemonOnline"] != false {
		t.Fatalf("expected daemonOnline=false")
	}
	if len(sc["packs"].([]any)) != 2 {
		t.Fatalf("expected 2 local packs, got %d", len(sc["packs"].([]any)))
	}

	// Offline pet_switch_pack writes local config.json
	rawSwitch := srvDarwin.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pet_switch_pack","arguments":{"packId":"gemini-chan"}}}`))
	swSC := decodeRPC(t, rawSwitch)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if swSC["config"].(map[string]any)["packId"] != "gemini-chan" {
		t.Fatalf("expected local switch to gemini-chan")
	}

	// Offline pet_app_state includes preview data URL
	rawAppState := srvDarwin.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pet_app_state","arguments":{}}}`))
	appSC := decodeRPC(t, rawAppState)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if !strings.HasPrefix(appSC["currentPackPreviewDataUrl"].(string), "data:image/png;base64,") {
		t.Fatalf("expected base64 preview data URL when offline")
	}

	// macOS pet_launch_desktop restart invokes stop.sh then start.sh
	rawLaunch := srvDarwin.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pet_launch_desktop","arguments":{"action":"restart"}}}`))
	if decodeRPC(t, rawLaunch)["result"].(map[string]any)["isError"] == true {
		t.Fatalf("unexpected darwin restart error: %s", string(rawLaunch))
	}
	if len(invokedScripts) != 2 || invokedScripts[0] != "stop.sh" || invokedScripts[1] != "start.sh" {
		t.Fatalf("expected [stop.sh start.sh], got %v", invokedScripts)
	}

	// Non-macOS pet_launch_desktop returns friendly guidance without error
	srvLinux, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: "http://127.0.0.1:1",
		GOOS:      "linux",
	})
	if err != nil {
		t.Fatalf("New linux: %v", err)
	}
	rawLinux := srvLinux.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"pet_launch_desktop","arguments":{"action":"start"}}}`))
	linuxRes := decodeRPC(t, rawLinux)["result"].(map[string]any)
	if linuxRes["isError"] == true {
		t.Fatalf("expected friendly non-error on linux, got %v", linuxRes)
	}
	txt := linuxRes["content"].([]any)[0].(map[string]any)["text"].(string)
	if !strings.Contains(txt, "macOS") {
		t.Fatalf("expected friendly macOS note, got %q", txt)
	}
}

func TestServeStdioPipeline(t *testing.T) {
	repo := createTestRepo(t)
	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: "http://127.0.0.1:1",
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	input := strings.Join([]string{
		`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}`,
		`{"jsonrpc":"2.0","method":"notifications/initialized"}`,
		`{"jsonrpc":"2.0","id":2,"method":"tools/list"}`,
		`{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"ui://agy-pet/panel.html"}}`,
	}, "\n") + "\n"

	var out bytes.Buffer
	if err := srv.ServeStdio(context.Background(), strings.NewReader(input), &out); err != nil {
		t.Fatalf("ServeStdio: %v", err)
	}

	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) != 3 {
		t.Fatalf("expected 3 JSON-RPC response lines (notification omitted), got %d:\n%s", len(lines), out.String())
	}
	for i, line := range lines {
		resp := decodeRPC(t, []byte(line))
		if resp["error"] != nil {
			t.Fatalf("line %d returned error: %v", i, resp["error"])
		}
	}
}

func TestDesktopMCPToolsGatedByOptInAndProxyToDaemon(t *testing.T) {
	repo := createTestRepo(t)
	peekabooEnabled := false
	var lastPayload map[string]any

	mux := http.NewServeMux()
	mux.HandleFunc("/api/config", func(w http.ResponseWriter, r *http.Request) {
		cfg := model.DefaultConfig()
		cfg.ControlEnabled = peekabooEnabled
		cfg.ControlPeekabooEnabled = peekabooEnabled
		_ = json.NewEncoder(w).Encode(cfg)
	})
	mux.HandleFunc("/api/control/desktop/execute", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewDecoder(r.Body).Decode(&lastPayload)
		if !peekabooEnabled {
			w.WriteHeader(http.StatusForbidden)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":     false,
				"denied": true,
				"error":  "Peekaboo 通用桌面控制未开启",
			})
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":       true,
			"action":   lastPayload["action"],
			"decision": "allow",
			"message":  "读取界面成功",
			"output":   `{"elements":[{"id":"B1"}]}`,
		})
	})

	srv, err := New(Options{
		RepoRoot:   repo,
		DataDir:    t.TempDir(),
		DaemonURL:  "http://127.0.0.1:17388",
		HTTPClient: inMemClient(mux),
		GOOS:       "darwin",
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ctx := context.Background()

	// 1. By default (controlPeekabooEnabled=false), tools/list MUST NOT expose desktop_* tools.
	listOff := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)))
	toolsOff := listOff["result"].(map[string]any)["tools"].([]any)
	for _, rawTool := range toolsOff {
		name := rawTool.(map[string]any)["name"].(string)
		if strings.HasPrefix(name, "desktop_") {
			t.Fatalf("desktop tool %q should be hidden when controlPeekabooEnabled=false", name)
		}
	}

	// Direct call while disabled returns isError=true from daemon policy gate.
	blockedCall := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desktop_see","arguments":{"app":"Safari"}}}`)))
	if blockedCall["result"].(map[string]any)["isError"] != true {
		t.Fatalf("expected error calling desktop_see while disabled, got %v", blockedCall)
	}

	// 2. When enabled, tools/list exposes all 6 desktop_* tools and proxies calls cleanly.
	peekabooEnabled = true
	listOn := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":3,"method":"tools/list"}`)))
	toolsOn := listOn["result"].(map[string]any)["tools"].([]any)
	desktopCount := 0
	desktopByName := map[string]map[string]any{}
	for _, rawTool := range toolsOn {
		tm := rawTool.(map[string]any)
		name := tm["name"].(string)
		if strings.HasPrefix(name, "desktop_") {
			desktopCount++
			desktopByName[name] = tm
		}
	}
	if desktopCount != 6 {
		t.Fatalf("expected 6 desktop_* tools when enabled, got %d", desktopCount)
	}
	// Verify schema alignment for snapshotId across click/type/hotkey and updated v4 docs.
	for _, name := range []string{"desktop_click", "desktop_type", "desktop_hotkey"} {
		props := desktopByName[name]["inputSchema"].(map[string]any)["properties"].(map[string]any)
		if _, ok := props["snapshotId"]; !ok {
			t.Fatalf("%s schema missing snapshotId property", name)
		}
	}
	listDesc := desktopByName["desktop_list"]["inputSchema"].(map[string]any)["properties"].(map[string]any)["app"].(map[string]any)["description"].(string)
	if !strings.Contains(listDesc, "windows") || !strings.Contains(listDesc, "menus") {
		t.Fatalf("desktop_list app description should require app for windows and menus, got %q", listDesc)
	}
	seeDesc := desktopByName["desktop_see"]["description"].(string)
	if !strings.Contains(seeDesc, "elem_7") || !strings.Contains(seeDesc, "--tree --no-screenshot") {
		t.Fatalf("desktop_see description should match Peekaboo v4 defaults/IDs, got %q", seeDesc)
	}

	okCall := decodeRPC(t, srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"desktop_see","arguments":{"app":"Safari"}}}`)))
	okRes := okCall["result"].(map[string]any)
	if okRes["isError"] == true {
		t.Fatalf("expected desktop_see ok, got %v", okRes)
	}
	txt := okRes["content"].([]any)[0].(map[string]any)["text"].(string)
	if !strings.Contains(txt, "B1") || lastPayload["action"] != "desktop_see" || lastPayload["app"] != "Safari" {
		t.Fatalf("unexpected desktop_see proxy output: txt=%q payload=%+v", txt, lastPayload)
	}
}
