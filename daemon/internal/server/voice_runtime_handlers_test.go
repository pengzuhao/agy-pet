package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/approval"
	"github.com/pengzuhao/agy-pet/daemon/internal/audio"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

func TestVoiceRuntimeHTTPContracts(t *testing.T) {
	t.Setenv("AGY_PET_TTS_CACHE_DIR", t.TempDir())
	dataDir := t.TempDir()
	repoRoot := t.TempDir()
	veDir := filepath.Join(repoRoot, "voice-engine")
	if err := os.MkdirAll(veDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(veDir, "server.py"), []byte("# mock\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(veDir, "pyproject.toml"), []byte("[project]\nname=\"ve\"\nversion=\"0.1.0\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	var rm *tts.RuntimeManager
	rm = tts.NewRuntimeManager(tts.RuntimeManagerOptions{
		DataDir:        dataDir,
		RepoRoot:       repoRoot,
		ExecutablePath: filepath.Join(t.TempDir(), "agy-petd"),
		CommandRunner: func(ctx context.Context, dir string, env []string, name string, args ...string) ([]byte, error) {
			if len(args) > 0 && args[0] == "sync" {
				pyPath := rm.ManagedPythonPath()
				_ = os.MkdirAll(filepath.Dir(pyPath), 0o755)
				_ = os.WriteFile(pyPath, []byte("#!/bin/sh\n"), 0o755)
			}
			return []byte("ok"), nil
		},
	})
	// Pre-populate uv binary so Setup doesn't attempt network access.
	if err := os.MkdirAll(filepath.Dir(rm.UVBinPath()), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rm.UVBinPath(), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	cfgPath := filepath.Join(t.TempDir(), "config.json")
	cfgStore, err := config.NewStore(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	// Start in minimal mode to verify setup auto-switches to super mode.
	minimalMode := model.RuntimeModeMinimal
	if _, err := cfgStore.Update(model.ConfigPatch{RuntimeMode: &minimalMode}); err != nil {
		t.Fatal(err)
	}

	var shutdownCalls atomic.Int32
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"ok":true,"pid":42424,"rssMb":1536.4,"metalActiveMb":1840.2,"metalPeakMb":2450.5,"metalCacheMb":64.0}`))
		case "/shutdown":
			shutdownCalls.Add(1)
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))

	hub := sse.NewHub()
	defer hub.Close()
	machine := state.NewMachine(cfgStore, hub, state.Options{IdleFallbackDelay: 5 * time.Second})
	defer machine.Close()

	ttsMgr := tts.NewManager(tts.Options{
		BaseURL:      "http://mock-tts.local",
		RepoRoot:     repoRoot,
		CfgStore:     cfgStore,
		Runtime:      rm,
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})
	defer ttsMgr.Close()

	srv := New(Dependencies{
		ConfigStore:  cfgStore,
		Hub:          hub,
		Machine:      machine,
		Approvals:    approval.NewManager(),
		AudioCache:   audio.NewCache(16, repoRoot),
		PackLoader:   packs.NewLoader(repoRoot),
		TTS:          ttsMgr,
		VoiceRuntime: rm,
		Dispatcher:   agy.NewDispatcher("nonexistent-agy", nil),
		Companion:    agy.NewCompanionBrainWithBackend(&stubCompanion{}),
		Quota:        agy.NewQuotaFetcher("nonexistent-agy"),
	})
	defer srv.Close()

	client := inMemAuthClient(srv.Handler(), srv.AuthToken())
	baseURL := "http://127.0.0.1:17388"

	// 1. GET /api/voice/runtime returns 200 OK with expected JSON fields.
	resp, err := client.Get(baseURL + "/api/voice/runtime")
	if err != nil {
		t.Fatalf("GET /api/voice/runtime failed: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK, got %d", resp.StatusCode)
	}
	var st tts.VoiceRuntimeStatus
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		t.Fatalf("decode runtime status: %v", err)
	}
	resp.Body.Close()
	if st.Installed || st.Ready || st.State != tts.RuntimeStateIdle || st.DataDir != dataDir {
		t.Fatalf("unexpected initial runtime status: %+v", st)
	}

	// Subscribe to SSE before triggering setup.
	eventsCh, unsub := hub.Subscribe()
	defer unsub()

	// 2. POST /api/voice/setup returns 202 Accepted and streams voice_setup_progress SSE events.
	setupBody := bytes.NewBufferString(`{"downloadModels": false, "mirror": "auto"}`)
	resp, err = client.Post(baseURL+"/api/voice/setup", "application/json", setupBody)
	if err != nil {
		t.Fatalf("POST /api/voice/setup failed: %v", err)
	}
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202 Accepted, got %d", resp.StatusCode)
	}
	var setupInit tts.VoiceRuntimeStatus
	if err := json.NewDecoder(resp.Body).Decode(&setupInit); err != nil {
		t.Fatalf("decode setup response: %v", err)
	}
	resp.Body.Close()
	if setupInit.State != tts.RuntimeStateInstalling && setupInit.State != tts.RuntimeStateReady {
		t.Fatalf("expected installing or ready state in 202 response, got %+v", setupInit)
	}

	// Wait for SSE voice_setup_progress event with state == "ready".
	gotReady := false
	deadline := time.After(3 * time.Second)
	for !gotReady {
		select {
		case ev := <-eventsCh:
			if ev.Type == "voice_setup_progress" {
				var prog tts.VoiceRuntimeStatus
				if err := json.Unmarshal(ev.Data, &prog); err == nil && prog.State == tts.RuntimeStateReady {
					gotReady = true
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for voice_setup_progress ready SSE event")
		}
	}

	// Wait briefly for post-setup auto-switch to super mode & warmup.
	modeDeadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(modeDeadline) {
		if cfgStore.Get().RuntimeMode == model.RuntimeModeSuper && ttsMgr.Status() == tts.StatusReady {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if cfgStore.Get().RuntimeMode != model.RuntimeModeSuper {
		t.Fatalf("expected setup completion to switch runtimeMode to super, got %q", cfgStore.Get().RuntimeMode)
	}

	// Put a dummy file in models/ (2 MB) to verify stop keeps it and keepRuntime removes only models.
	if err := os.MkdirAll(rm.ModelsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	modelDummy := make([]byte, 2*1024*1024)
	if err := os.WriteFile(filepath.Join(rm.ModelsDir(), "dummy.bin"), modelDummy, 0o644); err != nil {
		t.Fatal(err)
	}

	// 2b. GET /api/voice/runtime reports live process status/PID/memory when running.
	resp, err = client.Get(baseURL + "/api/voice/runtime")
	if err != nil {
		t.Fatalf("GET /api/voice/runtime (running) failed: %v", err)
	}
	var runningSt tts.VoiceRuntimeStatus
	if err := json.NewDecoder(resp.Body).Decode(&runningSt); err != nil {
		t.Fatalf("decode running runtime status: %v", err)
	}
	resp.Body.Close()
	if runningSt.ProcessStatus != "running" || runningSt.ProcessPID != 42424 || runningSt.ProcessMemMB != 1840 {
		t.Fatalf("expected running process info (pid=42424 mem=1840), got %+v", runningSt)
	}
	if runningSt.ProcessRSSMB != 1536.4 || runningSt.MetalActiveMB != 1840.2 || runningSt.MetalPeakMB != 2450.5 || runningSt.MetalCacheMB != 64.0 {
		t.Fatalf("expected detailed RSS/Metal runtime metrics, got %+v", runningSt)
	}

	// 2c. POST /api/voice/stop kills only the voice subprocess, preserving switches & disk files.
	resp, err = client.Post(baseURL+"/api/voice/stop", "application/json", bytes.NewBufferString(`{}`))
	if err != nil {
		t.Fatalf("POST /api/voice/stop failed: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK on /api/voice/stop, got %d", resp.StatusCode)
	}
	var afterStop tts.VoiceRuntimeStatus
	if err := json.NewDecoder(resp.Body).Decode(&afterStop); err != nil {
		t.Fatalf("decode stop response: %v", err)
	}
	resp.Body.Close()
	if afterStop.ProcessStatus != tts.StatusSleeping || afterStop.ProcessMemMB != 0 {
		t.Fatalf("expected sleeping process after /api/voice/stop, got %+v", afterStop)
	}
	if !afterStop.Installed || !afterStop.Ready {
		t.Fatalf("expected runtime still installed/ready after /api/voice/stop, got %+v", afterStop)
	}
	if shutdownCalls.Load() < 1 {
		t.Fatal("expected /api/voice/stop to call /shutdown on active voice engine")
	}
	if cfgStore.Get().RuntimeMode != model.RuntimeModeSuper || !cfgStore.Get().TTSEnabled || !cfgStore.Get().STTEnabled {
		t.Fatalf("expected /api/voice/stop to keep TTS/STT switches and super mode intact, got %+v", cfgStore.Get())
	}
	if _, err := os.Stat(filepath.Join(rm.ModelsDir(), "dummy.bin")); err != nil {
		t.Fatalf("expected /api/voice/stop to keep model files intact, err=%v", err)
	}

	// 2d. Negative case: keepRuntime=true without removeModels=true returns 400 Bad Request.
	resp, err = client.Post(baseURL+"/api/voice/uninstall", "application/json", bytes.NewBufferString(`{"removeModels": false, "keepRuntime": true}`))
	if err != nil {
		t.Fatalf("POST /api/voice/uninstall invalid keepRuntime failed: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 Bad Request for keepRuntime without removeModels, got %d", resp.StatusCode)
	}

	// 2e. POST /api/voice/uninstall with keepRuntime=true cleans only models, preserving Python runtime & config.
	resp, err = client.Post(baseURL+"/api/voice/uninstall", "application/json", bytes.NewBufferString(`{"removeModels": true, "keepRuntime": true}`))
	if err != nil {
		t.Fatalf("POST /api/voice/uninstall (keepRuntime) failed: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK on keepRuntime uninstall, got %d", resp.StatusCode)
	}
	var afterModelsClean tts.VoiceRuntimeStatus
	if err := json.NewDecoder(resp.Body).Decode(&afterModelsClean); err != nil {
		t.Fatalf("decode keepRuntime uninstall response: %v", err)
	}
	resp.Body.Close()
	if !afterModelsClean.Installed || !afterModelsClean.Ready || afterModelsClean.ModelsDiskUsageMB != 0 {
		t.Fatalf("expected installed/ready with 0 modelsDiskUsageMB after keepRuntime clean, got %+v", afterModelsClean)
	}
	if cfgStore.Get().RuntimeMode != model.RuntimeModeSuper {
		t.Fatalf("expected keepRuntime model clean to keep super mode, got %q", cfgStore.Get().RuntimeMode)
	}
	if _, err := os.Stat(rm.RuntimeDir()); err != nil {
		t.Fatalf("expected runtime dir preserved when keepRuntime=true, err=%v", err)
	}
	if _, err := os.Stat(rm.ModelsDir()); !os.IsNotExist(err) {
		t.Fatalf("expected models dir removed when keepRuntime=true&removeModels=true, err=%v", err)
	}

	// Warm up again & recreate models/ so full uninstall test verifies shutdown + full cleanup.
	if err := ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("re-warmup failed: %v", err)
	}
	if err := os.MkdirAll(rm.ModelsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(rm.ModelsDir(), "dummy.bin"), []byte("1234"), 0o644); err != nil {
		t.Fatal(err)
	}
	prevShutdowns := shutdownCalls.Load()

	// 3. POST /api/voice/uninstall stops voice engine, removes runtime + models, switches to minimal mode, emits SSE.
	resp, err = client.Post(baseURL+"/api/voice/uninstall", "application/json", bytes.NewBufferString(`{"removeModels": true}`))
	if err != nil {
		t.Fatalf("POST /api/voice/uninstall failed: %v", err)
	}
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK on uninstall, got %d", resp.StatusCode)
	}
	var afterUninstall tts.VoiceRuntimeStatus
	if err := json.NewDecoder(resp.Body).Decode(&afterUninstall); err != nil {
		t.Fatalf("decode uninstall response: %v", err)
	}
	resp.Body.Close()

	if afterUninstall.Installed || afterUninstall.Ready || afterUninstall.State != tts.RuntimeStateIdle {
		t.Fatalf("expected idle/uninstalled status after uninstall, got %+v", afterUninstall)
	}
	if shutdownCalls.Load() <= prevShutdowns {
		t.Fatal("expected uninstall to shut down active voice engine")
	}
	if cfgStore.Get().RuntimeMode != model.RuntimeModeMinimal {
		t.Fatalf("expected uninstall to switch runtimeMode to minimal, got %q", cfgStore.Get().RuntimeMode)
	}
	if _, err := os.Stat(rm.RuntimeDir()); !os.IsNotExist(err) {
		t.Fatalf("expected runtime dir removed, err=%v", err)
	}
	if _, err := os.Stat(rm.ModelsDir()); !os.IsNotExist(err) {
		t.Fatalf("expected models dir removed when removeModels=true, err=%v", err)
	}

	// Verify SSE voice_setup_progress emitted for uninstall.
	gotUninstallSSE := false
	drainDeadline := time.After(500 * time.Millisecond)
	for !gotUninstallSSE {
		select {
		case ev := <-eventsCh:
			if ev.Type == "voice_setup_progress" {
				var prog tts.VoiceRuntimeStatus
				if err := json.Unmarshal(ev.Data, &prog); err == nil && prog.State == tts.RuntimeStateIdle && !prog.Installed {
					gotUninstallSSE = true
				}
			}
		case <-drainDeadline:
			t.Fatal("expected voice_setup_progress idle SSE event after uninstall")
		}
	}

	// 4. Invalid JSON returns 400 Bad Request.
	resp, err = client.Post(baseURL+"/api/voice/uninstall", "application/json", bytes.NewBufferString(`{invalid`))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 Bad Request for malformed JSON, got %d", resp.StatusCode)
	}
}

func TestVoiceUnloadHTTPContracts(t *testing.T) {
	t.Setenv("AGY_PET_TTS_CACHE_DIR", t.TempDir())
	repoRoot := t.TempDir()
	cfgStore, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}

	var totalVoiceHits atomic.Int32
	var sttUnloadHits atomic.Int32
	var ttsUnloadHits atomic.Int32
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		totalVoiceHits.Add(1)
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true,"pid":5151,"rssMb":34.0,"metalActiveMb":3600.0,"metalPeakMb":3800.0}`))
		case "/stt/warmup":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/unload":
			sttUnloadHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":false}`))
		case "/tts/unload":
			ttsUnloadHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":false}`))
		case "/shutdown":
			_, _ = w.Write([]byte(`{"ok":true}`))
		default:
			http.NotFound(w, r)
		}
	}))

	hub := sse.NewHub()
	defer hub.Close()
	machine := state.NewMachine(cfgStore, hub, state.Options{IdleFallbackDelay: 5 * time.Second})
	defer machine.Close()

	ttsMgr := tts.NewManager(tts.Options{
		BaseURL:      "http://mock-unload-api.local",
		RepoRoot:     repoRoot,
		CfgStore:     cfgStore,
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})
	defer ttsMgr.Close()

	srv := New(Dependencies{
		ConfigStore: cfgStore,
		Hub:         hub,
		Machine:     machine,
		Approvals:   approval.NewManager(),
		AudioCache:  audio.NewCache(16, repoRoot),
		PackLoader:  packs.NewLoader(repoRoot),
		TTS:         ttsMgr,
		Dispatcher:  agy.NewDispatcher("nonexistent-agy", nil),
		Companion:   agy.NewCompanionBrainWithBackend(&stubCompanion{}),
		Quota:       agy.NewQuotaFetcher("nonexistent-agy"),
	})
	defer srv.Close()

	baseURL := "http://127.0.0.1:17388"
	unauthClient := inMemClient(srv.Handler())
	authClient := inMemAuthClient(srv.Handler(), srv.AuthToken())

	// 1. Auth enforcement: POST /api/voice/unload without token returns 401.
	resp, err := unauthClient.Post(baseURL+"/api/voice/unload", "application/json", bytes.NewBufferString(`{"target":"stt"}`))
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 Unauthorized without Bearer token, got %d", resp.StatusCode)
	}

	// 2. Sleeping path: returns 200 {"ok":true,"target":"stt","skipped":true} and never cold-starts voice-engine.
	resp, err = authClient.Post(baseURL+"/api/voice/unload", "application/json", bytes.NewBufferString(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	var skippedResp struct {
		OK      bool   `json:"ok"`
		Target  string `json:"target"`
		Skipped bool   `json:"skipped"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&skippedResp); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK || !skippedResp.OK || skippedResp.Target != "stt" || !skippedResp.Skipped {
		t.Fatalf("unexpected sleeping unload response: status=%d body=%+v", resp.StatusCode, skippedResp)
	}
	if totalVoiceHits.Load() != 0 {
		t.Fatalf("expected 0 voice-engine calls when sleeping, got %d", totalVoiceHits.Load())
	}

	// 3. Running path: forwards /stt/unload, /tts/unload, and both for "all".
	if err := ttsMgr.WarmupSTT(context.Background(), "qwen3_asr"); err != nil {
		t.Fatalf("WarmupSTT failed: %v", err)
	}
	for _, tc := range []struct {
		body       string
		wantTarget string
		wantSTT    int32
		wantTTS    int32
	}{
		{body: `{"target":"stt"}`, wantTarget: "stt", wantSTT: 1, wantTTS: 0},
		{body: `{"target":"tts"}`, wantTarget: "tts", wantSTT: 1, wantTTS: 1},
		{body: `{"target":"all"}`, wantTarget: "all", wantSTT: 2, wantTTS: 2},
		{body: ``, wantTarget: "stt", wantSTT: 3, wantTTS: 2},
	} {
		resp, err := authClient.Post(baseURL+"/api/voice/unload", "application/json", bytes.NewBufferString(tc.body))
		if err != nil {
			t.Fatalf("POST /api/voice/unload (%s) failed: %v", tc.body, err)
		}
		var out map[string]any
		if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK || out["ok"] != true || out["target"] != tc.wantTarget {
			t.Fatalf("POST /api/voice/unload (%s) unexpected response: status=%d out=%+v", tc.body, resp.StatusCode, out)
		}
		if _, hasSkipped := out["skipped"]; hasSkipped {
			t.Fatalf("expected no skipped field when running, got %+v", out)
		}
		if sttUnloadHits.Load() != tc.wantSTT || ttsUnloadHits.Load() != tc.wantTTS {
			t.Fatalf("after %s expected stt=%d tts=%d, got stt=%d tts=%d", tc.body, tc.wantSTT, tc.wantTTS, sttUnloadHits.Load(), ttsUnloadHits.Load())
		}
	}

	// 4. Invalid target & malformed JSON return 400 Bad Request.
	for _, badBody := range []string{`{"target":"bogus"}`, `{bad`} {
		resp, err := authClient.Post(baseURL+"/api/voice/unload", "application/json", bytes.NewBufferString(badBody))
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusBadRequest {
			t.Fatalf("expected 400 for body %q, got %d", badBody, resp.StatusCode)
		}
	}
}
