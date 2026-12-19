package voices

import "testing"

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
