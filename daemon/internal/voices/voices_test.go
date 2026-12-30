package voices

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestSixVoicesAndHealingLoliAlias(t *testing.T) {
	all := All()
	expected := []string{
		"neko_sweet",
		"mochi_moe",
		"genki_girl",
		"ojou_tsun",
		"lazy_oneesan",
		"cool_queen",
		"hanpi_doubao",
		"nailong_goof",
		"shinchan_classic",
		"claw_bro",
		"capy_zen",
		"rtx_boss",
		"mac_8bit",
	}
	if len(all) != len(expected) {
		t.Fatalf("expected %d voices, got %d", len(expected), len(all))
	}

	seen := make(map[string]bool, len(all))
	for _, v := range all {
		seen[v.ID] = true
		if v.Name == "" || v.Archetype == "" || v.SampleText == "" || v.Description == "" {
			t.Errorf("voice %q missing metadata: %+v", v.ID, v)
		}
	}
	for _, id := range expected {
		if !seen[id] || !Valid(id) {
			t.Errorf("missing expected voice %q", id)
		}
	}

	// Legacy alias healing_loli transparently resolves to mochi_moe.
	if got := ResolveVoiceID("healing_loli"); got != "mochi_moe" {
		t.Fatalf("expected healing_loli -> mochi_moe, got %q", got)
	}
	if !Valid("healing_loli") {
		t.Fatal("expected Valid(healing_loli) == true")
	}
	preset, ok := Get("healing_loli")
	if !ok || preset.ID != "mochi_moe" {
		t.Fatalf("expected Get(healing_loli) -> mochi_moe, got ok=%v preset=%+v", ok, preset)
	}
	if Valid("nonexistent_voice") {
		t.Fatal("expected nonexistent_voice to be invalid")
	}
}

func TestInitLocalOverlay(t *testing.T) {
	t.Cleanup(func() { _ = InitLocalOverlay("") })

	dir := t.TempDir()
	// Missing file is a no-op.
	if err := InitLocalOverlay(filepath.Join(dir, "missing.local.json")); err != nil {
		t.Fatalf("missing overlay should not error: %v", err)
	}

	overlayPath := filepath.Join(dir, "voices.local.json")
	content := `{"voices":[{"id":"local_demo_voice","name":"Local Demo","archetype":"genki","description":"local only","sampleText":"hi","speed":1.05}]}`
	if err := os.WriteFile(overlayPath, []byte(content), 0o644); err != nil {
		t.Fatalf("write overlay: %v", err)
	}
	if err := InitLocalOverlay(overlayPath); err != nil {
		t.Fatalf("InitLocalOverlay: %v", err)
	}
	if !Valid("local_demo_voice") {
		t.Fatal("expected local_demo_voice to be valid after overlay load")
	}
	if IsBuiltin("local_demo_voice") {
		t.Fatal("local overlay voice must not be reported as builtin")
	}
}

func TestBuiltinVoiceSampleTextMatchesVoiceEngineJSON(t *testing.T) {
	jsonPath := filepath.Join("..", "..", "..", "voice-engine", "voices.json")
	raw, err := os.ReadFile(jsonPath)
	if err != nil {
		t.Fatalf("read voices.json: %v", err)
	}
	var payload struct {
		Voices []struct {
			ID         string `json:"id"`
			SampleText string `json:"sampleText"`
		} `json:"voices"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		t.Fatalf("parse voices.json: %v", err)
	}
	byID := make(map[string]string, len(payload.Voices))
	for _, v := range payload.Voices {
		byID[v.ID] = v.SampleText
	}
	if len(byID) != len(BuiltinVoices) {
		t.Fatalf("voices count mismatch: voices.json=%d BuiltinVoices=%d", len(byID), len(BuiltinVoices))
	}
	for _, v := range BuiltinVoices {
		want, ok := byID[v.ID]
		if !ok {
			t.Errorf("voice %q missing in voices.json", v.ID)
			continue
		}
		if v.SampleText != want {
			t.Errorf("voice %q sampleText drift:\n  go:   %q\n  json: %q", v.ID, v.SampleText, want)
		}
	}
}
