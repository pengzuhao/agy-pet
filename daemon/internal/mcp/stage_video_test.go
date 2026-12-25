package mcp

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestStageVideoEmbedsIntoRenderedPanelHTML(t *testing.T) {
	repo := createTestRepo(t)
	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: DefaultDaemonURL,
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	readResp := decodeRPC(t, srv.HandleRaw(
		context.Background(),
		[]byte(`{"jsonrpc":"2.0","id":101,"method":"resources/read","params":{"uri":"ui://agy-pet/panel.html"}}`),
	))
	contents := readResp["result"].(map[string]any)["contents"].([]any)
	if len(contents) != 1 {
		t.Fatalf("expected 1 resource content, got %d", len(contents))
	}
	html := contents[0].(map[string]any)["text"].(string)

	if strings.Contains(html, stageVideoPlaceholder) {
		t.Fatalf("rendered panel.html still contains unexpanded placeholder %q", stageVideoPlaceholder)
	}
	if strings.Contains(html, "<script src=") {
		t.Fatalf("rendered panel.html must remain 100%% self-contained without external script src")
	}
	if strings.Contains(html, "class StackedAlphaStage") {
		t.Fatalf("rendered panel.html still contains legacy duplicated StackedAlphaStage class")
	}
	if len(html) == 0 || len(html) >= 200*1024 {
		t.Fatalf("unexpected rendered panel.html size: %d bytes", len(html))
	}

	requiredTokens := []string{
		"AgyPetStageVideo",
		"StackedAlphaRenderer",
		"requestVideoFrameCallback",
		"clipAlign",
		"flipX",
		"sampleStackedAligned",
		"visibilitychange",
		"document.hidden",
		"setSleeping",
		"createPetStageController",
	}
	for _, tok := range requiredTokens {
		if !strings.Contains(html, tok) {
			t.Fatalf("rendered panel.html missing expected stage-video token %q", tok)
		}
	}

	// Verify UIHash matches rendered HTML (including injected stage-video.js).
	if got, want := srv.currentRuntimeInfo().UIHash, ComputeHTMLHash(html); got != want {
		t.Fatalf("UIHash mismatch: got %q, want %q", got, want)
	}
}

func TestStageVideoNodeCheckAndParityMath(t *testing.T) {
	if strings.TrimSpace(stageVideoJS) == "" {
		t.Fatal("embedded stageVideoJS is empty")
	}
	for _, tok := range []string{
		"requestVideoFrameCallback",
		"currentTime",
		"clipAlign",
		"flipX",
		"document.hidden",
		"setSleeping",
	} {
		if !strings.Contains(stageVideoJS, tok) {
			t.Fatalf("stage-video.js missing required token %q", tok)
		}
	}

	nodePath, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node not found in PATH; skipping node --check validation")
	}

	stagePath := filepath.Join(".", "stage-video.js")
	checkCmd := exec.Command(nodePath, "--check", stagePath)
	if out, err := checkCmd.CombinedOutput(); err != nil {
		t.Fatalf("node --check stage-video.js failed: %v\n%s", err, string(out))
	}

	// Verify module exports and clipAlign interpolation math in Node.
	evalScript := `
const mod = require('./stage-video.js');
if (typeof mod.StackedAlphaRenderer !== 'function') throw new Error('missing StackedAlphaRenderer');
if (typeof mod.createPetStageController !== 'function') throw new Error('missing createPetStageController');
if (typeof mod.computeAlignVector !== 'function') throw new Error('missing computeAlignVector');

const align = {
  refFootY: 0.935,
  clips: {
    happy_bounce: [1.0, 0.5, 0.9, 1.2, 0.6, 0.94]
  }
};
const vecMid = mod.computeAlignVector(
  { hasFrame: true, clip: 'happy_bounce', video: { currentTime: 2.0, duration: 4.0 } },
  align,
  0.935
);
const eps = 1e-6;
if (Math.abs(vecMid[0] - 1.1) > eps || Math.abs(vecMid[1] - 0.55) > eps || Math.abs(vecMid[2] - 0.92) > eps || vecMid[3] !== 1.0) {
  throw new Error('unexpected interpolated align vector: ' + JSON.stringify(vecMid));
}
const vecEmpty = mod.computeAlignVector({ hasFrame: false, clip: 'happy_bounce' }, align, 0.935);
if (vecEmpty[3] !== 0.0) {
  throw new Error('expected hasFrame=0 vector: ' + JSON.stringify(vecEmpty));
}
`
	evalCmd := exec.Command(nodePath, "-e", evalScript)
	if out, err := evalCmd.CombinedOutput(); err != nil {
		t.Fatalf("node stage-video.js contract test failed: %v\n%s", err, string(out))
	}
}

func TestPanelPayloadIncludesClipAlignFromPackManifest(t *testing.T) {
	repo := t.TempDir()
	packDir := filepath.Join(repo, "packs", "dafeiyu")
	if err := os.MkdirAll(filepath.Join(packDir, "videos"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(packDir, "videos", "idle.mp4"), []byte("fake"), 0o644); err != nil {
		t.Fatal(err)
	}
	manifest := map[string]any{
		"id":       "dafeiyu",
		"name":     "Dafeiyu",
		"selfName": "大肥鱼",
		"engine":   "video",
		"videos":   map[string]string{"idle": "videos/idle.mp4"},
		"clipAlign": map[string]any{
			"refFootY": 0.935,
			"clips": map[string][]float64{
				"idle": {0.95, 0.50, 0.94, 0.95, 0.50, 0.94},
			},
		},
	}
	raw, _ := json.Marshal(manifest)
	if err := os.WriteFile(filepath.Join(packDir, "pack.json"), raw, 0o644); err != nil {
		t.Fatal(err)
	}

	srv, err := New(Options{
		RepoRoot:  repo,
		DataDir:   t.TempDir(),
		DaemonURL: "http://127.0.0.1:1",
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}

	payload := srv.buildPanelPayload(context.Background(), false)
	if payload.CurrentPack == nil {
		t.Fatal("expected CurrentPack to be populated")
	}
	if len(payload.CurrentPack.ClipAlign) == 0 {
		t.Fatal("expected CurrentPack.ClipAlign to be populated from pack.json")
	}
	if !strings.Contains(string(payload.CurrentPack.ClipAlign), "refFootY") {
		t.Fatalf("unexpected clipAlign JSON: %s", string(payload.CurrentPack.ClipAlign))
	}
}
