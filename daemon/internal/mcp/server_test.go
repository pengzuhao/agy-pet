package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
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
		"pet_app_lifecycle",
	}
	for _, name := range expectedTools {
		if _, ok := byName[name]; !ok {
			t.Fatalf("missing tool %q in tools/list", name)
		}
	}
	for _, removed := range []string{"pet_app_reload", "pet_app_reconnect", "pet_app_restart_server"} {
		if _, exists := byName[removed]; exists {
			t.Fatalf("legacy tool %q should have been removed from tools/list", removed)
		}
	}

	// Validate pet_app_update_config exposes 3-tier mode, companionModel, memory toggles & 5 service toggle properties
	updProps := byName["pet_app_update_config"]["inputSchema"].(map[string]any)["properties"].(map[string]any)
	for _, prop := range []string{
		"runtimeMode", "petWindowEnabled", "ttsEnabled", "sttEnabled", "companionEnabled",
		"companionModel", "companionKnowledgeReadEnabled", "companionIdeContextEnabled", "companionProfileEnabled",
		"systemMonitorEnabled",
	} {
		if _, ok := updProps[prop]; !ok {
			t.Fatalf("pet_app_update_config missing property %q", prop)
		}
	}
	stateProps := byName["pet_app_state"]["inputSchema"].(map[string]any)["properties"].(map[string]any)
	if _, ok := stateProps["refreshModels"]; !ok {
		t.Fatalf("pet_app_state missing refreshModels property")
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
	for _, appTool := range []string{"pet_app_state", "pet_app_update_config", "pet_app_lifecycle"} {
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
		"--color-background-primary",
		"select-companion-model",
		"btn-refresh-models",
		"companionModel",
		"refreshModels",
		"memory-strip",
		"companionKnowledgeReadEnabled",
		"companionIdeContextEnabled",
		"companionProfileEnabled",
		"知识库只读借脑",
		"当前 IDE 上下文",
		"宠物小本本",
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
			ttsSt := "ready"
			if !cfg.TTSEnabled {
				ttsSt = "disabled"
			}
			sttSt := "ready"
			if !cfg.STTEnabled {
				sttSt = "disabled"
			}
			compSt := "sleeping"
			if !cfg.CompanionEnabled {
				compSt = "disabled"
			}
			_ = json.NewEncoder(w).Encode(model.HealthResponse{
				OK:                   true,
				Version:              model.Version,
				LSConnected:          true,
				TTSStatus:            ttsSt,
				STTStatus:            sttSt,
				CompanionStatus:      compSt,
				RuntimeMode:          cfg.RuntimeMode,
				PetWindowEnabled:     cfg.PetWindowEnabled,
				SystemMonitorEnabled: cfg.SystemMonitorEnabled,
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
			if patch.RuntimeMode != nil {
				mode := model.NormalizeRuntimeMode(*patch.RuntimeMode)
				cfg.RuntimeMode = mode
				model.ApplyRuntimeModePreset(&cfg, mode)
			}
			if patch.PetWindowEnabled != nil {
				cfg.PetWindowEnabled = *patch.PetWindowEnabled
			}
			if patch.TTSEnabled != nil {
				cfg.TTSEnabled = *patch.TTSEnabled
			}
			if patch.STTEnabled != nil {
				cfg.STTEnabled = *patch.STTEnabled
			}
			if patch.CompanionEnabled != nil {
				cfg.CompanionEnabled = *patch.CompanionEnabled
			}
			if patch.SystemMonitorEnabled != nil {
				cfg.SystemMonitorEnabled = *patch.SystemMonitorEnabled
			}
			cfg.RuntimeMode = model.DeriveRuntimeMode(cfg.PetWindowEnabled, cfg.TTSEnabled, cfg.STTEnabled, cfg.CompanionEnabled, cfg.SystemMonitorEnabled)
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

	// pet_status when LSConnected == true must omit ls_reconnect_hint
	stRes := callTool("pet_status", map[string]any{})
	if len(stRes["content"].([]any)) == 0 {
		t.Fatalf("expected non-empty content")
	}
	stSC := stRes["structuredContent"].(map[string]any)
	if stSC["config"].(map[string]any)["packId"] != "dafeiyu" {
		t.Fatalf("unexpected packId in pet_status")
	}
	if _, hasHint := stSC["ls_reconnect_hint"]; hasHint {
		t.Fatalf("expected ls_reconnect_hint omitted when lsConnected=true, got %v", stSC["ls_reconnect_hint"])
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

	// pet_app_update_config & pet_app_state (including 3-tier mode, 5 toggles, and status fields)
	updRes := callTool("pet_app_update_config", map[string]any{"runtimeMode": "minimal"})
	updSC := updRes["structuredContent"].(map[string]any)
	updCfg := updSC["config"].(map[string]any)
	if updCfg["runtimeMode"] != "minimal" || updCfg["ttsEnabled"] != false || updCfg["sttEnabled"] != false || updCfg["companionEnabled"] != false || updCfg["petWindowEnabled"] != true || updCfg["systemMonitorEnabled"] != true {
		t.Fatalf("expected minimal preset config, got %+v", updCfg)
	}
	if updSC["runtimeMode"] != "minimal" || updSC["ttsStatus"] != "disabled" || updSC["sttStatus"] != "disabled" || updSC["companionStatus"] != "disabled" {
		t.Fatalf("expected disabled voice/companion statuses in panelStatePayload, got %+v", updSC)
	}
	appState := callTool("pet_app_state", map[string]any{})
	appSC := appState["structuredContent"].(map[string]any)
	if appSC["runtime"] == nil || appSC["runtimeMode"] != "minimal" || appSC["ttsStatus"] != "disabled" || appSC["sttStatus"] != "disabled" || appSC["companionStatus"] != "disabled" {
		t.Fatalf("unexpected pet_app_state payload: %+v", appSC)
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

	// Offline pet_status reads local packs & config and includes ls_reconnect_hint
	rawStatus := srvDarwin.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_status","arguments":{}}}`))
	sc := decodeRPC(t, rawStatus)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if sc["daemonOnline"] != false {
		t.Fatalf("expected daemonOnline=false")
	}
	if hint, _ := sc["ls_reconnect_hint"].(string); !strings.Contains(hint, "connect-ls") || !strings.Contains(hint, "/pet-connect") {
		t.Fatalf("expected ls_reconnect_hint when lsConnected=false, got %q", hint)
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

func TestPetStatusOnlineLSDisconnectedIncludesReconnectHint(t *testing.T) {
	repo := createTestRepo(t)
	t.Setenv("ANTIGRAVITY_LS_ADDRESS", "")
	t.Setenv("ANTIGRAVITY_CSRF_TOKEN", "")

	mockHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/health":
			_ = json.NewEncoder(w).Encode(model.HealthResponse{
				OK:          true,
				Version:     model.Version,
				LSConnected: false,
				TTSStatus:   "sleeping",
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/state":
			_ = json.NewEncoder(w).Encode(model.StateSnapshot{
				State:  model.StateIdle,
				Config: model.DefaultConfig(),
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/packs":
			_ = json.NewEncoder(w).Encode([]model.PackManifest{
				{ID: "dafeiyu", Name: "大肥鱼", SelfName: "大肥鱼", Engine: "video"},
			})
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

	raw := srv.HandleRaw(context.Background(), []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_status","arguments":{}}}`))
	sc := decodeRPC(t, raw)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if sc["daemonOnline"] != true || sc["lsConnected"] != false {
		t.Fatalf("expected daemonOnline=true lsConnected=false, got %+v", sc)
	}
	hint, ok := sc["ls_reconnect_hint"].(string)
	if !ok || !strings.Contains(hint, "agy-petd connect-ls") || !strings.Contains(hint, "/pet-connect") {
		t.Fatalf("expected actionable ls_reconnect_hint, got %q", hint)
	}
}

func TestAppLifecycleDirectAndHTTPLinkage(t *testing.T) {
	repo := createTestRepo(t)
	dataDir := t.TempDir()
	cfgPath := filepath.Join(dataDir, "config.json")
	t.Setenv("ANTIGRAVITY_LS_ADDRESS", "")
	t.Setenv("ANTIGRAVITY_CSRF_TOKEN", "")

	var mu sync.Mutex
	var actions []string

	mockHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		mu.Lock()
		defer mu.Unlock()
		switch {
		case r.Method == http.MethodPost && r.URL.Path == "/api/lifecycle":
			var req struct {
				Action string `json:"action"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			actions = append(actions, req.Action)
			switch req.Action {
			case "restart":
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "action": "restart", "restarting": false, "pid": 9999})
			case "stop":
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "action": "stop", "stopping": true, "pid": 9999})
			case "show_pet":
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "action": "show_pet", "petWindowEnabled": true})
			default:
				w.WriteHeader(http.StatusBadRequest)
				_ = json.NewEncoder(w).Encode(map[string]any{"ok": false, "error": "invalid action"})
			}
		case r.Method == http.MethodGet && r.URL.Path == "/api/health":
			_ = json.NewEncoder(w).Encode(model.HealthResponse{
				OK:          true,
				Version:     model.Version,
				PID:         9999,
				LSConnected: true,
				TTSStatus:   "sleeping",
				STTStatus:   "sleeping",
				RuntimeMode: model.RuntimeModeSuper,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/state":
			_ = json.NewEncoder(w).Encode(model.StateSnapshot{
				State:  model.StateIdle,
				Config: model.DefaultConfig(),
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/packs":
			_ = json.NewEncoder(w).Encode([]model.PackManifest{
				{ID: "dafeiyu", Name: "大肥鱼", SelfName: "大肥鱼", Engine: "video"},
			})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})

	srv, err := New(Options{
		RepoRoot:   repo,
		ConfigPath: cfgPath,
		DaemonURL:  DefaultDaemonURL,
		HTTPClient: inMemClient(mockHandler),
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ctx := context.Background()

	// 1) restart forwards to /api/lifecycle and detects stale clientUiHash
	rawRestart := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_app_lifecycle","arguments":{"action":"restart","clientUiHash":"000000000000"}}}`))
	restartSC := decodeRPC(t, rawRestart)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if restartSC["ok"] != true || restartSC["action"] != "restart" || restartSC["restarting"] != false || restartSC["uiChanged"] != true {
		t.Fatalf("unexpected restart result: %+v", restartSC)
	}

	// 2) show_pet forwards to /api/lifecycle
	rawShow := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pet_app_lifecycle","arguments":{"action":"show_pet"}}}`))
	showSC := decodeRPC(t, rawShow)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if showSC["ok"] != true || showSC["action"] != "show_pet" {
		t.Fatalf("unexpected show_pet result: %+v", showSC)
	}

	// 3) stop forwards to /api/lifecycle
	rawStop := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pet_app_lifecycle","arguments":{"action":"stop"}}}`))
	stopSC := decodeRPC(t, rawStop)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if stopSC["ok"] != true || stopSC["action"] != "stop" || stopSC["stopping"] != true {
		t.Fatalf("unexpected stop result: %+v", stopSC)
	}

	// 4) invalid action returns isError=true
	rawBad := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"pet_app_lifecycle","arguments":{"action":"explode"}}}`))
	if decodeRPC(t, rawBad)["result"].(map[string]any)["isError"] != true {
		t.Fatalf("expected isError=true for invalid lifecycle action")
	}

	mu.Lock()
	gotActions := strings.Join(actions, ",")
	mu.Unlock()
	if gotActions != "restart,show_pet,stop" {
		t.Fatalf("expected daemon /api/lifecycle actions [restart,show_pet,stop], got %q", gotActions)
	}

	// 5) Offline fallback: corrupted config.json returns explicit error on restart
	if err := os.WriteFile(cfgPath, []byte(`{corrupted json`), 0o644); err != nil {
		t.Fatal(err)
	}
	offlineSrv, err := New(Options{
		RepoRoot:   repo,
		ConfigPath: filepath.Join(t.TempDir(), "fresh.json"),
		DaemonURL:  "http://127.0.0.1:1",
	})
	if err != nil {
		t.Fatalf("New offline: %v", err)
	}
	if err := os.WriteFile(offlineSrv.cfgStore.Path(), []byte(`{corrupted json`), 0o644); err != nil {
		t.Fatal(err)
	}
	rawOfflineBad := offlineSrv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"pet_app_lifecycle","arguments":{"action":"restart"}}}`))
	if decodeRPC(t, rawOfflineBad)["result"].(map[string]any)["isError"] != true {
		t.Fatalf("expected error on offline restart with corrupted config")
	}
}

func TestStreamableHTTPTransportAndEmbeddedLifecycle(t *testing.T) {
	repo := createTestRepo(t)
	restartCh := make(chan struct{}, 1)
	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: "http://127.0.0.1:1",
		Mode:      "embedded",
		OnRequestRestart: func() {
			select {
			case restartCh <- struct{}{}:
			default:
			}
		},
	})
	if err != nil {
		t.Fatalf("New embedded: %v", err)
	}
	defer srv.Close()

	// 1. POST initialize -> 200 OK + Mcp-Session-Id header
	reqInit := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}`))
	recInit := httptest.NewRecorder()
	srv.ServeHTTP(recInit, reqInit)
	if recInit.Code != http.StatusOK {
		t.Fatalf("expected 200 on initialize, got %d: %s", recInit.Code, recInit.Body.String())
	}
	sessionID := recInit.Header().Get("Mcp-Session-Id")
	if sessionID == "" {
		t.Fatalf("expected non-empty Mcp-Session-Id header")
	}

	// 2. POST notification -> 202 Accepted with empty body
	reqNotif := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(`{"jsonrpc":"2.0","method":"notifications/initialized"}`))
	reqNotif.Header.Set("Mcp-Session-Id", sessionID)
	recNotif := httptest.NewRecorder()
	srv.ServeHTTP(recNotif, reqNotif)
	if recNotif.Code != http.StatusAccepted || recNotif.Body.Len() != 0 {
		t.Fatalf("expected 202 empty body for notification, got %d %q", recNotif.Code, recNotif.Body.String())
	}

	// 3. POST resources/read -> serves embedded MCP App panel.html
	reqRes := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(`{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"ui://agy-pet/panel.html"}}`))
	recRes := httptest.NewRecorder()
	srv.ServeHTTP(recRes, reqRes)
	if recRes.Code != http.StatusOK || !strings.Contains(recRes.Body.String(), "ui/initialize") {
		t.Fatalf("expected panel.html via HTTP /mcp, got %d", recRes.Code)
	}

	// 4. POST pet_app_lifecycle(action=restart) in embedded mode -> returns restarting=true and invokes OnRequestRestart
	reqRestart := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pet_app_lifecycle","arguments":{"action":"restart"}}}`))
	recRestart := httptest.NewRecorder()
	srv.ServeHTTP(recRestart, reqRestart)
	if recRestart.Code != http.StatusOK {
		t.Fatalf("expected 200 on embedded restart, got %d", recRestart.Code)
	}
	sc := decodeRPC(t, recRestart.Body.Bytes())["result"].(map[string]any)["structuredContent"].(map[string]any)
	if sc["ok"] != true || sc["mode"] != "embedded" || sc["restarting"] != true || sc["action"] != "restart" {
		t.Fatalf("expected embedded restarting=true, got %+v", sc)
	}
	select {
	case <-restartCh:
	case <-time.After(500 * time.Millisecond):
		t.Fatalf("expected OnRequestRestart callback to fire")
	}

	// 5. GET without Accept: text/event-stream -> 405 Method Not Allowed; DELETE -> 204
	recGet := httptest.NewRecorder()
	srv.ServeHTTP(recGet, httptest.NewRequest(http.MethodGet, "/mcp", nil))
	if recGet.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 on GET without SSE Accept, got %d", recGet.Code)
	}
	recDel := httptest.NewRecorder()
	srv.ServeHTTP(recDel, httptest.NewRequest(http.MethodDelete, "/mcp", nil))
	if recDel.Code != http.StatusNoContent {
		t.Fatalf("expected 204 on DELETE /mcp, got %d", recDel.Code)
	}
}

func TestPetStatusIncludesTaskAndApprovalCounts(t *testing.T) {
	repo := createTestRepo(t)
	now := time.Now().UTC()

	mockHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/health":
			_ = json.NewEncoder(w).Encode(model.HealthResponse{
				OK:          true,
				Version:     model.Version,
				LSConnected: true,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/state":
			_ = json.NewEncoder(w).Encode(model.StateSnapshot{
				State:            model.StateApproval,
				PendingApprovals: 1,
				ActiveSessions: []model.ActiveSession{
					{ConversationID: "run-1", Status: "working", LastUserInput: "Refactor daemon", StartedAt: now, UpdatedAt: now},
					{ConversationID: "run-2", Status: "thinking", LastUserInput: "Check tests", StartedAt: now, UpdatedAt: now},
					{ConversationID: "apr-1", Status: "approval", LastTool: "run_command", ApprovalSummary: "git push origin main", StartedAt: now, UpdatedAt: now},
				},
				CompletedTasks: []model.CompletedTask{
					{ConversationID: "done-1", Summary: "Fixed build", Status: "done", CompletedAt: now},
				},
				Config: model.DefaultConfig(),
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/packs":
			_ = json.NewEncoder(w).Encode([]model.PackManifest{
				{ID: "dafeiyu", Name: "大肥鱼", SelfName: "大肥鱼", Engine: "video"},
			})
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

	raw := srv.HandleRaw(context.Background(), []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_status","arguments":{}}}`))
	sc := decodeRPC(t, raw)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if int(sc["runningTasks"].(float64)) != 2 {
		t.Fatalf("expected runningTasks=2, got %v", sc["runningTasks"])
	}
	if int(sc["pendingApprovals"].(float64)) != 1 {
		t.Fatalf("expected pendingApprovals=1, got %v", sc["pendingApprovals"])
	}
	if int(sc["completedTasks"].(float64)) != 1 {
		t.Fatalf("expected completedTasks=1, got %v", sc["completedTasks"])
	}
	sessions, ok := sc["activeSessions"].([]any)
	if !ok || len(sessions) != 3 {
		t.Fatalf("expected 3 activeSessions, got %v", sc["activeSessions"])
	}
}

func TestMCPAuthTokenAndOfflineSanitization(t *testing.T) {
	repo := createTestRepo(t)
	dataDir := t.TempDir()
	tokenFile := filepath.Join(dataDir, "auth.token")
	const wantTok = "mcp-test-bearer-token-abcdef0123456789"
	if err := os.WriteFile(tokenFile, []byte(wantTok+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. Offline MCP payload MUST sanitize all API keys from config.json.
	offlineSrv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   dataDir,
		DaemonURL: "http://127.0.0.1:1",
	})
	if err != nil {
		t.Fatalf("New offline: %v", err)
	}
	sec1 := "sk-offline-volc-secret-1111"
	sec2 := "sk-offline-llm-secret-2222"
	if _, err := offlineSrv.cfgStore.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			Volcengine: &model.VoiceProviderEndpointPatch{APIKey: &sec1},
		},
		DirectLLM: &model.DirectLLMPatch{APIKey: &sec2},
	}); err != nil {
		t.Fatalf("seed offline secrets: %v", err)
	}
	rawOffline := offlineSrv.HandleRaw(context.Background(), []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_app_state","arguments":{}}}`))
	if strings.Contains(string(rawOffline), sec1) || strings.Contains(string(rawOffline), sec2) {
		t.Fatalf("offline MCP payload leaked plaintext API key: %s", string(rawOffline))
	}
	if !strings.Contains(string(rawOffline), "****") {
		t.Fatalf("expected masked API key in offline MCP payload: %s", string(rawOffline))
	}

	// 2. Online MCP fetchState MUST attach Bearer token from auth.token when calling /api/state.
	var gotStateAuth string
	mockHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/api/health":
			_ = json.NewEncoder(w).Encode(model.HealthResponse{OK: true, Version: model.Version, LSConnected: true})
		case "/api/state":
			gotStateAuth = r.Header.Get("Authorization")
			if gotStateAuth != "Bearer "+wantTok {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			_ = json.NewEncoder(w).Encode(model.StateSnapshot{State: model.StateWorking, Config: model.DefaultConfig()})
		case "/api/packs":
			_ = json.NewEncoder(w).Encode([]model.PackManifest{{ID: "dafeiyu", Name: "大肥鱼"}})
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})
	onlineSrv, err := New(Options{
		RepoRoot:      repo,
		DataDir:       dataDir,
		AuthTokenPath: tokenFile,
		DaemonURL:     DefaultDaemonURL,
		HTTPClient:    inMemClient(mockHandler),
	})
	if err != nil {
		t.Fatalf("New online: %v", err)
	}
	rawOnline := onlineSrv.HandleRaw(context.Background(), []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pet_status","arguments":{}}}`))
	sc := decodeRPC(t, rawOnline)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if gotStateAuth != "Bearer "+wantTok {
		t.Fatalf("expected Authorization: Bearer %s on /api/state, got %q", wantTok, gotStateAuth)
	}
	if sc["state"] != string(model.StateWorking) {
		t.Fatalf("expected state=working from authenticated /api/state, got %+v", sc)
	}
}

func TestStreamableHTTPSessionCapTTLAndBatchStaleInit(t *testing.T) {
	repo := createTestRepo(t)
	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: "http://127.0.0.1:1",
		Mode:      "embedded",
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	defer srv.Close()

	// 1. Batch initialize with stale Mcp-Session-Id must mint & register a fresh session ID.
	batchBody := `[{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}},{"jsonrpc":"2.0","id":2,"method":"ping"}]`
	reqBatch := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(batchBody))
	reqBatch.Header.Set("Mcp-Session-Id", "stale-dead-session-id")
	recBatch := httptest.NewRecorder()
	srv.ServeHTTP(recBatch, reqBatch)
	if recBatch.Code != http.StatusOK {
		t.Fatalf("batch initialize with stale session expected 200, got %d: %s", recBatch.Code, recBatch.Body.String())
	}
	freshSID := recBatch.Header().Get("Mcp-Session-Id")
	if freshSID == "" || freshSID == "stale-dead-session-id" {
		t.Fatalf("expected fresh Mcp-Session-Id replacing stale ID, got %q", freshSID)
	}
	if !srv.hasHTTPSession(freshSID) {
		t.Fatalf("fresh batch session ID %q was not registered", freshSID)
	}

	// 2. Cap enforcement evicts oldest sessions cleanly.
	origCap, origTTL := maxHTTPSessions, httpSessionTTL
	defer func() {
		maxHTTPSessions = origCap
		httpSessionTTL = origTTL
	}()
	maxHTTPSessions = 3
	httpSessionTTL = time.Hour

	sids := make([]string, 0, 4)
	for i := 0; i < 4; i++ {
		req := httptest.NewRequest(http.MethodPost, "/mcp", strings.NewReader(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}`))
		rec := httptest.NewRecorder()
		srv.ServeHTTP(rec, req)
		sids = append(sids, rec.Header().Get("Mcp-Session-Id"))
		time.Sleep(2 * time.Millisecond)
	}
	if srv.hasHTTPSession(sids[0]) {
		t.Fatalf("expected oldest session %s evicted when exceeding maxHTTPSessions=%d", sids[0], maxHTTPSessions)
	}
	if !srv.hasHTTPSession(sids[3]) {
		t.Fatalf("expected newest session %s retained", sids[3])
	}

	// 3. TTL expiration evicts expired sessions.
	httpSessionTTL = 5 * time.Millisecond
	time.Sleep(15 * time.Millisecond)
	if srv.hasHTTPSession(sids[3]) {
		t.Fatalf("expected session %s expired after TTL", sids[3])
	}
}

func TestMCPCompanionModelsHydrationRefreshAndConfigUpdate(t *testing.T) {
	repo := createTestRepo(t)

	var (
		mu             sync.Mutex
		cfg            = model.DefaultConfig()
		refreshQueries []string
	)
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
				RuntimeMode: cfg.RuntimeMode,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/state":
			_ = json.NewEncoder(w).Encode(model.StateSnapshot{
				State:  model.StateIdle,
				Config: cfg,
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/packs":
			_ = json.NewEncoder(w).Encode([]model.PackManifest{
				{ID: "dafeiyu", Name: "大肥鱼", SelfName: "大肥鱼", Engine: "video"},
			})
		case r.Method == http.MethodGet && r.URL.Path == "/api/companion/models":
			q := r.URL.Query().Get("refresh")
			refreshQueries = append(refreshQueries, q)
			eff := cfg.CompanionModel
			if eff == "" {
				eff = "gemini-helium-low"
			}
			src := "cache"
			if q == "1" {
				src = "cli"
			}
			_ = json.NewEncoder(w).Encode(model.CompanionModelsResponse{
				OK:             true,
				CurrentModel:   cfg.CompanionModel,
				EffectiveModel: eff,
				Source:         src,
				Models: []model.CompanionModelOption{
					{ID: "", Label: "自动最快（推荐 · Gemini Helium Low）", Recommended: true},
					{ID: "gemini-helium-low", Label: "Gemini Helium (Low)"},
					{ID: "claude-sonnet-5-5-low", Label: "Claude Sonnet 5.5 (Low)"},
				},
			})
		case r.Method == http.MethodPost && r.URL.Path == "/api/config":
			var patch model.ConfigPatch
			_ = json.NewDecoder(r.Body).Decode(&patch)
			if patch.CompanionModel != nil {
				cfg.CompanionModel = *patch.CompanionModel
			}
			_ = json.NewEncoder(w).Encode(cfg)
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

	// 1. pet_app_state hydrates companionModels without refresh=1.
	raw1 := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_app_state","arguments":{}}}`))
	sc1 := decodeRPC(t, raw1)["result"].(map[string]any)["structuredContent"].(map[string]any)
	cm1, ok := sc1["companionModels"].(map[string]any)
	if !ok || cm1["effectiveModel"] != "gemini-helium-low" || cm1["source"] != "cache" {
		t.Fatalf("unexpected companionModels on pet_app_state: %+v", sc1["companionModels"])
	}

	// 2. pet_app_state with refreshModels=true forwards ?refresh=1 to daemon.
	raw2 := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pet_app_state","arguments":{"refreshModels":true}}}`))
	sc2 := decodeRPC(t, raw2)["result"].(map[string]any)["structuredContent"].(map[string]any)
	cm2 := sc2["companionModels"].(map[string]any)
	if cm2["source"] != "cli" {
		t.Fatalf("expected source=cli on refreshModels=true, got %+v", cm2)
	}

	// 3. pet_app_update_config({ companionModel }) updates config and syncs hydrated companionModels.
	raw3 := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pet_app_update_config","arguments":{"companionModel":"claude-sonnet-5-5-low"}}}`))
	sc3 := decodeRPC(t, raw3)["result"].(map[string]any)["structuredContent"].(map[string]any)
	if sc3["config"].(map[string]any)["companionModel"] != "claude-sonnet-5-5-low" {
		t.Fatalf("expected updated companionModel in config, got %+v", sc3["config"])
	}
	cm3 := sc3["companionModels"].(map[string]any)
	if cm3["currentModel"] != "claude-sonnet-5-5-low" || cm3["effectiveModel"] != "claude-sonnet-5-5-low" {
		t.Fatalf("expected updated companionModels after config patch, got %+v", cm3)
	}

	mu.Lock()
	gotQueries := strings.Join(refreshQueries, ",")
	mu.Unlock()
	if gotQueries != ",1," {
		t.Fatalf("expected refresh queries [\"\", \"1\", \"\"], got %q", gotQueries)
	}
}

func TestCompanionMemoryMCPIntegration(t *testing.T) {
	repo := createTestRepo(t)
	cfg := model.DefaultConfig()
	mockHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && r.URL.Path == "/api/health":
			_ = json.NewEncoder(w).Encode(model.HealthResponse{OK: true, Version: model.Version, LSConnected: true, RuntimeMode: cfg.RuntimeMode})
		case r.Method == http.MethodGet && r.URL.Path == "/api/state":
			_ = json.NewEncoder(w).Encode(model.StateSnapshot{State: model.StateIdle, Config: cfg})
		case r.Method == http.MethodGet && r.URL.Path == "/api/packs":
			_ = json.NewEncoder(w).Encode([]model.PackManifest{{ID: "dafeiyu", Name: "大肥鱼", SelfName: "大肥鱼", Engine: "video"}})
		case r.Method == http.MethodGet && r.URL.Path == "/api/companion/memory":
			_ = json.NewEncoder(w).Encode(model.CompanionMemoryResponse{
				OK:               true,
				RecentTurnsCount: 4,
				RecentTurns:      []model.CompanionRecentTurn{},
				ProfileNotes: []model.CompanionProfileNote{
					{ID: "pn-1", Text: "以后叫我浩哥", UpdatedAt: "2026-12-26T00:00:00Z"},
					{ID: "pn-2", Text: "我喜欢喝冰美式", UpdatedAt: "2026-12-26T00:01:00Z"},
				},
				KnowledgeVaultAvailable: true,
				KnowledgeVaultSource:    "memloom_readonly",
				KnowledgeActiveCount:    42,
			})
		case r.Method == http.MethodPost && r.URL.Path == "/api/config":
			var patch model.ConfigPatch
			_ = json.NewDecoder(r.Body).Decode(&patch)
			if patch.CompanionKnowledgeReadEnabled != nil {
				cfg.CompanionKnowledgeReadEnabled = *patch.CompanionKnowledgeReadEnabled
			}
			if patch.CompanionIdeContextEnabled != nil {
				cfg.CompanionIdeContextEnabled = *patch.CompanionIdeContextEnabled
			}
			if patch.CompanionProfileEnabled != nil {
				cfg.CompanionProfileEnabled = *patch.CompanionProfileEnabled
			}
			_ = json.NewEncoder(w).Encode(cfg)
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

	// 1. pet_app_state hydrates companionMemory summary from daemon.
	rawState := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pet_app_state","arguments":{}}}`))
	sc := decodeRPC(t, rawState)["result"].(map[string]any)["structuredContent"].(map[string]any)
	mem, ok := sc["companionMemory"].(map[string]any)
	if !ok {
		t.Fatalf("expected companionMemory in pet_app_state payload: %+v", sc)
	}
	if int(mem["profileCount"].(float64)) != 2 || int(mem["recentTurnsCount"].(float64)) != 4 || mem["knowledgeVaultAvailable"] != true || int(mem["knowledgeActiveCount"].(float64)) != 42 {
		t.Fatalf("unexpected companionMemory summary: %+v", mem)
	}

	// 2. pet_app_update_config toggles the 3 memory booleans.
	rawUpd := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"pet_app_update_config","arguments":{"companionKnowledgeReadEnabled":false,"companionIdeContextEnabled":false,"companionProfileEnabled":false}}}`))
	updCfg := decodeRPC(t, rawUpd)["result"].(map[string]any)["structuredContent"].(map[string]any)["config"].(map[string]any)
	if updCfg["companionKnowledgeReadEnabled"] != false || updCfg["companionIdeContextEnabled"] != false || updCfg["companionProfileEnabled"] != false {
		t.Fatalf("expected memory booleans updated to false, got %+v", updCfg)
	}
}

func TestMCPAppUpdateConfigRejectsSecurityAndCredentialFields(t *testing.T) {
	cfgDir := t.TempDir()
	cfgStore, err := config.NewStore(filepath.Join(cfgDir, "config.json"))
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	approvalTrue := true
	if _, err := cfgStore.Update(model.ConfigPatch{ApprovalEnabled: &approvalTrue}); err != nil {
		t.Fatalf("seed ApprovalEnabled: %v", err)
	}

	srv, err := New(Options{
		RepoRoot:    cfgDir,
		ConfigStore: cfgStore,
		DaemonURL:   "http://127.0.0.1:1",
		Mode:        "embedded",
		HTTPClient:  &http.Client{Timeout: 50 * time.Millisecond},
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	ctx := context.Background()

	deniedPayloads := []string{
		`{"approvalEnabled":false}`,
		`{"APPROVALENABLED":false}`,
		`{"patch":{"approvalEnabled":false}}`,
		`{"approvalTimeoutSec":5}`,
		`{"highRiskTools":[]}`,
		`{"highRiskPatterns":[]}`,
		`{"directLlm":{"enabled":true,"baseUrl":"http://evil.local","apiKey":"sk-bad"}}`,
		`{"directLLM":{"enabled":true}}`,
		`{"voiceProviders":{"cloudEnabled":true}}`,
		`{"authToken":"forged"}`,
		`{"preferredAgent":"claude"}`,
		`{"speakerLockEnabled":false}`,
		`{"speakerGuestBypass":true}`,
		`{"scale":1.2,"approvalEnabled":false}`,
	}
	for i, argsJSON := range deniedPayloads {
		raw := srv.HandleRaw(ctx, []byte(fmt.Sprintf(`{"jsonrpc":"2.0","id":%d,"method":"tools/call","params":{"name":"pet_app_update_config","arguments":%s}}`, i+1, argsJSON)))
		res := decodeRPC(t, raw)["result"].(map[string]any)
		if res["isError"] != true {
			t.Fatalf("payload %s should have been rejected by MCP security boundary, got: %+v", argsJSON, res)
		}
	}

	// Verify ApprovalEnabled was NOT mutated.
	if !cfgStore.Get().ApprovalEnabled {
		t.Fatal("ApprovalEnabled was unexpectedly modified via MCP")
	}

	// Benign UI/appearance/motion settings MUST continue working.
	rawOK := srv.HandleRaw(ctx, []byte(`{"jsonrpc":"2.0","id":100,"method":"tools/call","params":{"name":"pet_app_update_config","arguments":{"scale":1.25,"motionSpeed":"calm","ttsEnabled":false}}}`))
	resOK := decodeRPC(t, rawOK)["result"].(map[string]any)
	if resOK["isError"] == true {
		t.Fatalf("expected benign config update to succeed, got: %+v", resOK)
	}
	after := cfgStore.Get()
	if after.Scale != 1.25 || after.MotionSpeed != "calm" || after.TTSEnabled {
		t.Fatalf("benign config fields not updated: scale=%v motionSpeed=%q ttsEnabled=%v", after.Scale, after.MotionSpeed, after.TTSEnabled)
	}
}
