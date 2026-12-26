package server

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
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

func TestCompanionModelsEndpointAndConfigWiring(t *testing.T) {
	agy.ResetModelsCache()
	defer agy.ResetModelsCache()

	tmpDir := t.TempDir()
	cfgPath := filepath.Join(tmpDir, "config.json")
	cfgStore, err := config.NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	// Seed persisted companionModel before server startup to verify startup wiring.
	initialModel := "gemini-4-neon-low"
	if _, err := cfgStore.Update(model.ConfigPatch{CompanionModel: &initialModel}); err != nil {
		t.Fatalf("seed companionModel: %v", err)
	}

	agyBin := "nonexistent-agy-binary-for-fallback-test"
	wantSource := "fallback"
	if runtime.GOOS != "windows" {
		fakeAGY := filepath.Join(tmpDir, "fake-agy-models")
		script := `#!/bin/sh
if [ "$1" = "models" ]; then
  echo "Fetching available models..."
  printf "gemini-helium-low\tGemini Helium (Low)\n"
  printf "gemini-4-neon-low\tGemini Neon (Low)\n"
  printf "claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)\n"
  exit 0
fi
exit 1
`
		if err := os.WriteFile(fakeAGY, []byte(script), 0o755); err != nil {
			t.Fatalf("write fake agy: %v", err)
		}
		agyBin = fakeAGY
		wantSource = "cli"
	}

	hub := sse.NewHub()
	defer hub.Close()
	machine := state.NewMachine(cfgStore, hub, state.Options{
		IdleFallbackDelay: 6 * time.Second,
		SleepAfterIdle:    10 * time.Minute,
	})
	defer machine.Close()
	comp := agy.NewCompanionBrain(agyBin, 10*time.Minute)
	defer comp.Close()

	srv := New(Dependencies{
		ConfigStore: cfgStore,
		Hub:         hub,
		Machine:     machine,
		Approvals:   approval.NewManager(),
		AudioCache:  audio.NewCache(4, tmpDir),
		PackLoader:  packs.NewLoader(tmpDir),
		TTS:         tts.NewManager(tts.Options{BaseURL: "http://127.0.0.1:1", CfgStore: cfgStore}),
		Dispatcher:  agy.NewDispatcher(agyBin, nil),
		Companion:   comp,
	})
	defer srv.Close()

	// 1. Server startup must wire persisted cfg.CompanionModel into CompanionBrain.
	if comp.PreferredModel() != initialModel || comp.EffectiveModel() != initialModel {
		t.Fatalf("startup did not wire companionModel: pref=%q eff=%q", comp.PreferredModel(), comp.EffectiveModel())
	}

	client := inMemAuthClient(srv.Handler(), srv.AuthToken())

	// 2. GET /api/companion/models returns contract payload with Auto first.
	resp, err := client.Get("http://127.0.0.1:17388/api/companion/models")
	if err != nil {
		t.Fatalf("GET /api/companion/models: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	var payload model.CompanionModelsResponse
	if err := json.NewDecoder(resp.Body).Decode(&payload); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if !payload.OK || payload.CurrentModel != initialModel || payload.EffectiveModel != initialModel || payload.Source != wantSource {
		t.Fatalf("unexpected models response: %+v", payload)
	}
	if len(payload.Models) < 2 || payload.Models[0].ID != "" || !payload.Models[0].Recommended {
		t.Fatalf("expected Auto item prepended, got %+v", payload.Models)
	}

	// 3. Second GET without refresh uses cache when CLI succeeded.
	if wantSource == "cli" {
		resp2, err := client.Get("http://127.0.0.1:17388/api/companion/models")
		if err != nil {
			t.Fatalf("second GET /api/companion/models: %v", err)
		}
		var payload2 model.CompanionModelsResponse
		_ = json.NewDecoder(resp2.Body).Decode(&payload2)
		resp2.Body.Close()
		if payload2.Source != "cache" {
			t.Fatalf("expected source=cache on second GET, got %q", payload2.Source)
		}

		// ?refresh=1 forces fresh CLI call.
		resp3, err := client.Get("http://127.0.0.1:17388/api/companion/models?refresh=1")
		if err != nil {
			t.Fatalf("refresh GET /api/companion/models: %v", err)
		}
		var payload3 model.CompanionModelsResponse
		_ = json.NewDecoder(resp3.Body).Decode(&payload3)
		resp3.Body.Close()
		if payload3.Source != "cli" {
			t.Fatalf("expected source=cli on ?refresh=1, got %q", payload3.Source)
		}
	}

	// 4. POST /api/config updates CompanionBrain immediately.
	postResp, err := client.Post("http://127.0.0.1:17388/api/config", "application/json", strings.NewReader(`{"companionModel":"claude-sonnet-5-5-low"}`))
	if err != nil {
		t.Fatalf("POST /api/config: %v", err)
	}
	var updatedCfg model.Config
	_ = json.NewDecoder(postResp.Body).Decode(&updatedCfg)
	postResp.Body.Close()
	if postResp.StatusCode != http.StatusOK || updatedCfg.CompanionModel != "claude-sonnet-5-5-low" {
		t.Fatalf("expected updated companionModel, got status=%d cfg=%+v", postResp.StatusCode, updatedCfg)
	}
	if comp.PreferredModel() != "claude-sonnet-5-5-low" || comp.EffectiveModel() != "claude-sonnet-5-5-low" {
		t.Fatalf("POST /api/config did not hot-switch CompanionBrain: pref=%q eff=%q", comp.PreferredModel(), comp.EffectiveModel())
	}

	// 5. Resetting companionModel back to "" restores Auto fastest (gemini-helium-low).
	resetResp, err := client.Post("http://127.0.0.1:17388/api/config", "application/json", strings.NewReader(`{"companionModel":""}`))
	if err != nil {
		t.Fatalf("POST /api/config reset: %v", err)
	}
	resetResp.Body.Close()
	if comp.PreferredModel() != "" || comp.EffectiveModel() != agy.DefaultCompanionModelID {
		t.Fatalf("expected reset to Auto fastest, got pref=%q eff=%q", comp.PreferredModel(), comp.EffectiveModel())
	}
}
