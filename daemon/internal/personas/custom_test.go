package personas

import (
	"testing"
)

func TestImportAndDeleteCustomPersona(t *testing.T) {
	dir := t.TempDir()
	if err := InitCustomStore(dir); err != nil {
		t.Fatalf("InitCustomStore: %v", err)
	}

	// Import template directly
	p, err := ImportCustom(TemplateJSON())
	if err != nil {
		t.Fatalf("ImportCustom template failed: %v", err)
	}
	if !p.IsCustom || !Valid(p.ID) {
		t.Fatalf("expected custom persona registered: %+v", p)
	}
	full, ok := Get(p.ID)
	if !ok || full.PickLineForUser("pet", "老彭") == "" {
		t.Fatalf("expected custom persona lines usable")
	}

	// Reload from disk into clean memory
	if err := InitCustomStore(dir); err != nil {
		t.Fatalf("reload InitCustomStore: %v", err)
	}
	if !Valid(p.ID) {
		t.Fatalf("expected custom persona persisted across reload")
	}

	if err := DeleteCustom("tsundere_cat"); err == nil {
		t.Fatalf("expected builtin persona delete protection")
	}
	if err := DeleteCustom(p.ID); err != nil {
		t.Fatalf("DeleteCustom failed: %v", err)
	}
	if Valid(p.ID) {
		t.Fatalf("expected deleted custom persona gone")
	}

	// Backward compatibility: legacy persona JSON with removed jealousyLevel/jealousLines/approval fields must still import cleanly.
	legacyJSON := []byte(`{
		"id": "legacy_custom_test",
		"name": "旧版自定义性格",
		"systemPrompt": "自然简短口语回复。",
		"jealousyLevel": 4,
		"jealousLines": ["哼，跑去用 %s 了？"],
		"lines": {
			"pet": ["摸头很开心~"],
			"approval": ["高危操作请确认"]
		}
	}`)
	legacy, err := ImportCustom(legacyJSON)
	if err != nil {
		t.Fatalf("ImportCustom legacy JSON failed: %v", err)
	}
	if !Valid(legacy.ID) {
		t.Fatalf("expected legacy custom persona registered")
	}
	if err := DeleteCustom(legacy.ID); err != nil {
		t.Fatalf("DeleteCustom legacy failed: %v", err)
	}
}
