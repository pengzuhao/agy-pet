package server

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
)

func buildServerTestTarGz(t *testing.T, files map[string][]byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	gzw := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gzw)
	for name, body := range files {
		hdr := &tar.Header{
			Name:     name,
			Mode:     0o644,
			Size:     int64(len(body)),
			Typeflag: tar.TypeReg,
		}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write(body); err != nil {
			t.Fatal(err)
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gzw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestPacksCatalogAndInstallEndpoints(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1. When no catalog.json exists yet, GET /api/packs/catalog returns {"packs":[]} with 200 OK.
	rEmpty, err := h.client.Get(h.baseURL + "/api/packs/catalog")
	if err != nil || rEmpty.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/packs/catalog (missing) failed: err=%v resp=%v", err, rEmpty)
	}
	var emptyCat packs.CatalogResponse
	if err := json.NewDecoder(rEmpty.Body).Decode(&emptyCat); err != nil {
		t.Fatal(err)
	}
	rEmpty.Body.Close()
	if emptyCat.Packs == nil || len(emptyCat.Packs) != 0 {
		t.Fatalf("expected empty packs array, got %+v", emptyCat)
	}

	// 2. Place catalog.json in repoRoot/packs/catalog.json and configure mock download client.
	grokTar := buildServerTestTarGz(t, map[string][]byte{
		"pack.json":       []byte(`{"id":"grok-chan","name":"Grok 娘","engine":"video","videos":{"idle":"videos/idle.mp4"}}`),
		"videos/idle.mp4": []byte("FAKE-GROK-MP4"),
	})
	grokSum := sha256.Sum256(grokTar)
	grokSHA := hex.EncodeToString(grokSum[:])
	evilTar := buildServerTestTarGz(t, map[string][]byte{
		"../pwned.txt": []byte("evil"),
	})
	evilSum := sha256.Sum256(evilTar)
	evilSHA := hex.EncodeToString(evilSum[:])

	var requestedURL string
	var hitUntrusted atomic.Bool
	h.srv.deps.PackLoader.SetHTTPClient(inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requestedURL = r.URL.String()
		if r.URL.Host == "evil.attacker.invalid" {
			hitUntrusted.Store(true)
			http.Error(w, "should never be called", http.StatusTeapot)
			return
		}
		switch r.URL.Path {
		case "/pack-grok-chan.tar.gz":
			_, _ = w.Write(grokTar)
		case "/pack-evil.tar.gz":
			_, _ = w.Write(evilTar)
		default:
			http.NotFound(w, r)
		}
	})))

	catalogJSON := `{
		"version": 1,
		"releaseTag": "packs-v1",
		"packs": [
			{"id": "dafeiyu", "name": "大肥鱼", "defaultBuiltIn": true, "sizeMB": 14.0},
			{"id": "grok-chan", "name": "Grok 娘", "sizeMB": 18.2, "downloadUrl": "https://trusted.catalog.local/pack-grok-chan.tar.gz", "sha256": "` + grokSHA + `"},
			{"id": "evil-pack", "name": "Evil Pack", "sizeMB": 1.0, "downloadUrl": "https://trusted.catalog.local/pack-evil.tar.gz", "sha256": "` + evilSHA + `"}
		]
	}`
	if err := os.WriteFile(filepath.Join(h.repoRoot, "packs", "catalog.json"), []byte(catalogJSON), 0o644); err != nil {
		t.Fatal(err)
	}

	// Verify installed flags before install.
	rCat, err := h.client.Get(h.baseURL + "/api/packs/catalog")
	if err != nil || rCat.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/packs/catalog failed: err=%v resp=%v", err, rCat)
	}
	var cat packs.CatalogResponse
	if err := json.NewDecoder(rCat.Body).Decode(&cat); err != nil {
		t.Fatal(err)
	}
	rCat.Body.Close()
	if len(cat.Packs) != 3 {
		t.Fatalf("expected 3 catalog entries, got %d", len(cat.Packs))
	}
	installedMap := map[string]bool{}
	for _, p := range cat.Packs {
		installedMap[p.ID] = p.Installed
	}
	if !installedMap["dafeiyu"] || installedMap["grok-chan"] {
		t.Fatalf("unexpected pre-install flags: %+v", installedMap)
	}

	// 3. POST /api/packs/install MUST ignore any untrusted client downloadUrl and install from catalog URL.
	rInst, err := h.client.Post(
		h.baseURL+"/api/packs/install",
		"application/json",
		strings.NewReader(`{"id":"grok-chan","downloadUrl":"https://evil.attacker.invalid/pwn.tar.gz"}`),
	)
	if err != nil || rInst.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/packs/install failed: err=%v resp=%v", err, rInst)
	}
	var instOut struct {
		OK    bool                 `json:"ok"`
		ID    string               `json:"id"`
		Pack  model.PackManifest   `json:"pack"`
		Packs []model.PackManifest `json:"packs"`
	}
	if err := json.NewDecoder(rInst.Body).Decode(&instOut); err != nil {
		t.Fatal(err)
	}
	rInst.Body.Close()

	if hitUntrusted.Load() {
		t.Fatal("POST /api/packs/install must NEVER fetch client-supplied downloadUrl")
	}
	if requestedURL != "https://trusted.catalog.local/pack-grok-chan.tar.gz" {
		t.Fatalf("unexpected download URL requested: %q", requestedURL)
	}
	if !instOut.OK || instOut.ID != "grok-chan" || instOut.Pack.ID != "grok-chan" {
		t.Fatalf("unexpected install response: %+v", instOut)
	}
	foundGrok := false
	for _, p := range instOut.Packs {
		if p.ID == "grok-chan" {
			foundGrok = true
		}
	}
	if !foundGrok {
		t.Fatalf("expected grok-chan in updated packs list, got %+v", instOut.Packs)
	}

	// 4. Rejects unknown pack with 404 and path-traversal archive with 400.
	rUnknown, err := h.client.Post(h.baseURL+"/api/packs/install", "application/json", strings.NewReader(`{"id":"does-not-exist"}`))
	if err != nil || rUnknown.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for unknown catalog pack, got err=%v resp=%v", err, rUnknown)
	}
	rUnknown.Body.Close()

	rEvil, err := h.client.Post(h.baseURL+"/api/packs/install", "application/json", strings.NewReader(`{"id":"evil-pack"}`))
	if err != nil || rEvil.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for path-traversal archive, got err=%v resp=%v", err, rEvil)
	}
	rEvil.Body.Close()
}

func TestConfigSwitchAndAssetWithDoujieAlias(t *testing.T) {
	h := newTestHarness(t, nil)

	// Add doujie-heisi to repoRoot/packs.
	djSprites := filepath.Join(h.repoRoot, "packs", "doujie-heisi", "sprites")
	if err := os.MkdirAll(djSprites, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(djSprites, "idle.png"), []byte("PNG-DOUJIE"), 0o644)
	_ = os.WriteFile(
		filepath.Join(h.repoRoot, "packs", "doujie-heisi", "pack.json"),
		[]byte(`{"id":"doujie-heisi","name":"美女豆姐","engine":"sprite","states":{"idle":"sprites/idle.png"}}`),
		0o644,
	)
	h.srv.deps.PackLoader.InvalidateCache()

	// POST /api/config with "doujie" resolves cleanly to "doujie-heisi" and auto-matches persona/voice!
	resp, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"packId":"doujie"}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/config with doujie alias failed: err=%v resp=%v", err, resp)
	}
	var cfg model.Config
	if err := json.NewDecoder(resp.Body).Decode(&cfg); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if cfg.PackID != "doujie-heisi" || cfg.PersonaID != "gentle_sister" || cfg.VoiceID != "lazy_oneesan" {
		t.Fatalf("expected doujie -> doujie-heisi with gentle_sister/lazy_oneesan, got %+v", cfg)
	}

	// GET /packs/doujie/sprites/idle.png resolves cleanly via alias!
	rAsset, err := h.client.Get(h.baseURL + "/packs/doujie/sprites/idle.png")
	if err != nil || rAsset.StatusCode != http.StatusOK {
		t.Fatalf("GET /packs/doujie/sprites/idle.png failed: err=%v resp=%v", err, rAsset)
	}
	rAsset.Body.Close()
}

func TestLSGracefulDegradationWhenDisconnected(t *testing.T) {
	t.Setenv("ANTIGRAVITY_LS_ADDRESS", "")
	t.Setenv("ANTIGRAVITY_CSRF_TOKEN", "")
	h := newTestHarness(t, nil)

	// Explicitly install a disconnected dispatcher (LSConnected() == false).
	d := agy.NewDispatcher("agy", nil)
	h.srv.deps.Dispatcher = d
	h.dispatcher = d
	if d.LSConnected() {
		t.Fatal("expected dispatcher to be disconnected")
	}

	// Create a terminal transcript for an orphaned session to verify Hooks/transcript monitoring still works!
	convID := "orphan-transcript-conv-1"
	termLine, _ := json.Marshal(map[string]any{
		"step_index": 3,
		"type":       "PLANNER_RESPONSE",
		"content":    "All done without LS!",
	})
	_ = createTestTranscriptUnderHome(t, convID, termLine)

	h.machine.UpsertSession(convID, "gemini", "/tmp", "edit_file", "fix bug", "working")
	h.machine.SetStateFromHook(model.StateWorking, "", model.EmotionNeutral, 0, "status", 0)

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Run background reconcile multiple times while LS is disconnected.
	for i := 0; i < 3; i++ {
		h.srv.reconcileSessionsOnce()
	}

	// Drain any SSE events emitted during reconcile: MUST contain ZERO error bubbles and ZERO audio alerts.
	drainDeadline := time.After(150 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("LS disconnected reconcile must NEVER emit speech/audio alert: %s", string(ev.Data))
			}
			if ev.Type == "bubble" {
				t.Fatalf("LS disconnected reconcile must NEVER emit noisy error bubble: %s", string(ev.Data))
			}
		case <-drainDeadline:
			goto verifyState
		}
	}

verifyState:
	snap := h.machine.Snapshot()
	if snap.State == model.StateError {
		t.Fatalf("expected non-error state when LS is disconnected, got %s", snap.State)
	}
	if len(snap.ActiveSessions) != 0 {
		t.Fatalf("expected transcript-terminal orphan session to be reconciled cleanly without LS, got %+v", snap.ActiveSessions)
	}
}
