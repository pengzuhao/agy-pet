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

	var shutdownCalled atomic.Bool
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/shutdown":
			shutdownCalled.Store(true)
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

	client := inMemClient(srv.Handler())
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

	// Put a dummy file in models/ to verify removeModels=true cleans it up.
	if err := os.MkdirAll(rm.ModelsDir(), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(rm.ModelsDir(), "dummy.bin"), []byte("1234"), 0o644); err != nil {
		t.Fatal(err)
	}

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
	if !shutdownCalled.Load() {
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
