package config

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func TestStorePartialMergeAndPersistence(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "agy-pet", "config.json")
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}

	got := store.Get()
	if got.PersonaID != "tsundere_cat" || got.Scale != 1.0 || got.PackID != "dafeiyu" ||
		got.ApprovalEnabled || got.SceneBackground || !got.PatrolEnabled ||
		got.TTSIdleUnloadSec != 180 || got.UserNickname != "" ||
		got.ChatterLevel != model.ChatterNormal || !got.AutoMatchPackPersona ||
		got.STTSilenceTimeoutSec != 2.8 || got.STTFinalizeTimeoutSec != 1.2 {
		t.Fatalf("unexpected defaults: %+v", got)
	}

	scale := 1.45
	persona := "genki_helper"
	sttSilence := 3.5
	sttFinalize := 1.5
	updated, err := store.Update(model.ConfigPatch{
		Scale:                 &scale,
		PersonaID:             &persona,
		STTSilenceTimeoutSec:  &sttSilence,
		STTFinalizeTimeoutSec: &sttFinalize,
	})
	if err != nil {
		t.Fatalf("Update failed: %v", err)
	}
	if updated.Scale != 1.45 || updated.PersonaID != "genki_helper" || updated.VoiceID != "neko_sweet" || updated.STTSilenceTimeoutSec != 3.5 || updated.STTFinalizeTimeoutSec != 1.5 {
		t.Fatalf("unexpected updated config: %+v", updated)
	}

	// Reload from disk and verify persistence.
	reloaded, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("reload NewStore failed: %v", err)
	}
	if reloaded.Get().PersonaID != "genki_helper" || reloaded.Get().Scale != 1.45 || reloaded.Get().STTSilenceTimeoutSec != 3.5 || reloaded.Get().STTFinalizeTimeoutSec != 1.5 {
		t.Fatalf("reloaded config mismatch: %+v", reloaded.Get())
	}

	// Clamp out-of-range scale and STT timeouts and reject invalid persona.
	huge := 5.0
	hugeSilence := 99.0
	tinyFinalize := 0.1
	clamped, err := reloaded.Update(model.ConfigPatch{
		Scale:                 &huge,
		STTSilenceTimeoutSec:  &hugeSilence,
		STTFinalizeTimeoutSec: &tinyFinalize,
	})
	if err != nil {
		t.Fatalf("clamp update failed: %v", err)
	}
	if clamped.Scale != 2.0 || clamped.STTSilenceTimeoutSec != 8.0 || clamped.STTFinalizeTimeoutSec != 0.4 {
		t.Fatalf("expected clamped scale=2.0 sttSilence=8.0 sttFinalize=0.4, got %+v", clamped)
	}

	badPersona := "nonexistent"
	if _, err := reloaded.Update(model.ConfigPatch{PersonaID: &badPersona}); err == nil {
		t.Fatalf("expected error for invalid personaId")
	}

	// New v2 fields: userNickname, chatterLevel, autoMatchPackPersona, and healing_loli alias normalization.
	nick := "  老板  "
	chatter := "lively"
	autoMatch := false
	legacyVoice := "healing_loli"
	v2, err := reloaded.Update(model.ConfigPatch{
		UserNickname:         &nick,
		ChatterLevel:         &chatter,
		AutoMatchPackPersona: &autoMatch,
		VoiceID:              &legacyVoice,
	})
	if err != nil {
		t.Fatalf("v2 config update failed: %v", err)
	}
	if v2.UserNickname != "老板" || v2.ChatterLevel != model.ChatterLively || v2.AutoMatchPackPersona || v2.VoiceID != "mochi_moe" {
		t.Fatalf("unexpected v2 config: %+v", v2)
	}

	badChatter := "hyperactive"
	if _, err := reloaded.Update(model.ConfigPatch{ChatterLevel: &badChatter}); err == nil {
		t.Fatalf("expected error for invalid chatterLevel")
	}

	// RuntimeMode: 3-tier presets (eco / minimal / super) and auto-derived custom mode.
	ecoMode := "eco"
	ecoCfg, err := reloaded.Update(model.ConfigPatch{RuntimeMode: &ecoMode})
	if err != nil {
		t.Fatalf("switch to eco failed: %v", err)
	}
	if ecoCfg.RuntimeMode != model.RuntimeModeEco || ecoCfg.PetWindowEnabled || ecoCfg.TTSEnabled || ecoCfg.STTEnabled || ecoCfg.CompanionEnabled || ecoCfg.SystemMonitorEnabled {
		t.Fatalf("expected eco mode with all 5 toggles false, got %+v", ecoCfg)
	}
	minMode := "minimal"
	minCfg, err := reloaded.Update(model.ConfigPatch{RuntimeMode: &minMode})
	if err != nil {
		t.Fatalf("switch to minimal failed: %v", err)
	}
	if minCfg.RuntimeMode != model.RuntimeModeMinimal || !minCfg.PetWindowEnabled || minCfg.TTSEnabled || minCfg.STTEnabled || minCfg.CompanionEnabled || !minCfg.SystemMonitorEnabled {
		t.Fatalf("expected minimal mode with petWindow+sysMon true and voice off, got %+v", minCfg)
	}
	// Toggling an individual service off/on derives custom mode automatically.
	sttOn := true
	customCfg, err := reloaded.Update(model.ConfigPatch{STTEnabled: &sttOn})
	if err != nil {
		t.Fatalf("custom sttEnabled=true failed: %v", err)
	}
	if customCfg.RuntimeMode != model.RuntimeModeCustom || !customCfg.STTEnabled || customCfg.TTSEnabled {
		t.Fatalf("expected derived custom mode, got %+v", customCfg)
	}
	// Completing all 5 toggles to true derives super automatically.
	allTrue := true
	derivedSuper, err := reloaded.Update(model.ConfigPatch{TTSEnabled: &allTrue, CompanionEnabled: &allTrue})
	if err != nil {
		t.Fatalf("derive super failed: %v", err)
	}
	if derivedSuper.RuntimeMode != model.RuntimeModeSuper || !derivedSuper.TTSEnabled || !derivedSuper.STTEnabled || !derivedSuper.CompanionEnabled {
		t.Fatalf("expected auto-derived super mode, got %+v", derivedSuper)
	}
	// Alias normalization: lite/no-voice -> minimal, pro/full -> super.
	liteAlias := "lite"
	liteCfg, err := reloaded.Update(model.ConfigPatch{RuntimeMode: &liteAlias})
	if err != nil || liteCfg.RuntimeMode != model.RuntimeModeMinimal {
		t.Fatalf("expected lite alias -> minimal, got %+v err=%v", liteCfg, err)
	}
	supMode := "super"
	supCfg, err := reloaded.Update(model.ConfigPatch{RuntimeMode: &supMode})
	if err != nil {
		t.Fatalf("switch to super failed: %v", err)
	}
	if supCfg.RuntimeMode != model.RuntimeModeSuper || !supCfg.PetWindowEnabled || !supCfg.TTSEnabled || !supCfg.STTEnabled || !supCfg.CompanionEnabled || !supCfg.SystemMonitorEnabled {
		t.Fatalf("expected super mode with all 5 toggles true, got %+v", supCfg)
	}

	// Per-clip speed overrides: set, merge sibling clip, clamp, single-clip reset (0), and whole-pack reset ({}).
	p1 := map[string]map[string]float64{"gemini-violet": {"happy_bounce": 1.95}}
	c1, err := reloaded.Update(model.ConfigPatch{PackClipSpeeds: &p1})
	if err != nil || c1.PackClipSpeeds["gemini-violet"]["happy_bounce"] != 1.95 {
		t.Fatalf("expected happy_bounce=1.95, err=%v got=%+v", err, c1.PackClipSpeeds)
	}
	p2 := map[string]map[string]float64{"gemini-violet": {"twirl_skirt": 4.0}}
	c2, err := reloaded.Update(model.ConfigPatch{PackClipSpeeds: &p2})
	if err != nil || c2.PackClipSpeeds["gemini-violet"]["happy_bounce"] != 1.95 || c2.PackClipSpeeds["gemini-violet"]["twirl_skirt"] != 2.5 {
		t.Fatalf("expected merged+clamped speeds, err=%v got=%+v", err, c2.PackClipSpeeds)
	}
	pResetOne := map[string]map[string]float64{"gemini-violet": {"happy_bounce": 0}}
	c3, err := reloaded.Update(model.ConfigPatch{PackClipSpeeds: &pResetOne})
	if err != nil || len(c3.PackClipSpeeds["gemini-violet"]) != 1 || c3.PackClipSpeeds["gemini-violet"]["twirl_skirt"] != 2.5 {
		t.Fatalf("expected single-clip reset, err=%v got=%+v", err, c3.PackClipSpeeds)
	}
	pResetPack := map[string]map[string]float64{"gemini-violet": {}}
	c4, err := reloaded.Update(model.ConfigPatch{PackClipSpeeds: &pResetPack})
	if err != nil || len(c4.PackClipSpeeds) != 0 {
		t.Fatalf("expected pack reset to clear overrides, err=%v got=%+v", err, c4.PackClipSpeeds)
	}

	// Custom signature clips: set, deduplicate, and clear with empty slice.
	sigSet := map[string][]string{"dafeiyu": {"eat_gobble", "happy_bounce", "eat_gobble"}}
	s1, err := reloaded.Update(model.ConfigPatch{PackSignatureClips: &sigSet})
	if err != nil || len(s1.PackSignatureClips["dafeiyu"]) != 2 {
		t.Fatalf("expected 2 deduplicated signature clips, err=%v got=%+v", err, s1.PackSignatureClips)
	}
	sigClear := map[string][]string{"dafeiyu": {}}
	s2, err := reloaded.Update(model.ConfigPatch{PackSignatureClips: &sigClear})
	if err != nil || len(s2.PackSignatureClips) != 0 {
		t.Fatalf("expected signature clips cleared, err=%v got=%+v", err, s2.PackSignatureClips)
	}

	// Custom work & busy motion carousels: set, deduplicate, preserve order, persist, and reset with empty slice.
	workSet := map[string][]string{"dafeiyu": {"working", "deep_think_r1", "eat_gobble", "working", "  "}}
	busySet := map[string][]string{"dafeiyu": {"tiny_steps", "server_busy_slump", "spin_cheer"}}
	w1, err := reloaded.Update(model.ConfigPatch{
		PackWorkMotions: &workSet,
		PackBusyMotions: &busySet,
	})
	if err != nil {
		t.Fatalf("update packWorkMotions/packBusyMotions failed: %v", err)
	}
	if got := w1.PackWorkMotions["dafeiyu"]; len(got) != 3 || got[0] != "working" || got[1] != "deep_think_r1" || got[2] != "eat_gobble" {
		t.Fatalf("unexpected packWorkMotions: %+v", got)
	}
	if got := w1.PackBusyMotions["dafeiyu"]; len(got) != 3 || got[0] != "tiny_steps" || got[1] != "server_busy_slump" || got[2] != "spin_cheer" {
		t.Fatalf("unexpected packBusyMotions: %+v", got)
	}
	reloadedWork, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("reload after work/busy motions failed: %v", err)
	}
	if len(reloadedWork.Get().PackWorkMotions["dafeiyu"]) != 3 || len(reloadedWork.Get().PackBusyMotions["dafeiyu"]) != 3 {
		t.Fatalf("reloaded work/busy motions mismatch: work=%+v busy=%+v", reloadedWork.Get().PackWorkMotions, reloadedWork.Get().PackBusyMotions)
	}
	badWork := map[string][]string{"../evil": {"working"}}
	if _, err := reloadedWork.Update(model.ConfigPatch{PackWorkMotions: &badWork}); err == nil {
		t.Fatalf("expected invalid packId in packWorkMotions to be rejected")
	}
	clearWork := map[string][]string{"dafeiyu": {}}
	clearBusy := map[string][]string{"dafeiyu": {}}
	w2, err := reloadedWork.Update(model.ConfigPatch{PackWorkMotions: &clearWork, PackBusyMotions: &clearBusy})
	if err != nil || len(w2.PackWorkMotions) != 0 || len(w2.PackBusyMotions) != 0 {
		t.Fatalf("expected work/busy motions cleared, err=%v work=%+v busy=%+v", err, w2.PackWorkMotions, w2.PackBusyMotions)
	}
}

func TestStoreMigratesLegacyHealingLoliOnLoad(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	raw := `{"approvalEnabled":false,"voiceId":"healing_loli"}`
	if err := os.WriteFile(cfgPath, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}
	if got := store.Get(); got.VoiceID != "mochi_moe" || got.ChatterLevel != model.ChatterNormal || !got.AutoMatchPackPersona {
		t.Fatalf("expected healing_loli migrated to mochi_moe with v2 defaults, got %+v", got)
	}
}

func TestStoreSanitizesLegacyPatternsAndStalePack(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "agy-pet")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	cfgPath := filepath.Join(dir, "config.json")
	legacyJSON := `{
		"packId": "doujie",
		"sceneBackground": true,
		"highRiskPatterns": ["git push", "rm ", "curl ", "BypassSandbox", "kubectl delete"]
	}`
	if err := os.WriteFile(cfgPath, []byte(legacyJSON), 0o600); err != nil {
		t.Fatal(err)
	}

	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore on legacy config failed: %v", err)
	}
	got := store.Get()
	if got.ApprovalEnabled {
		t.Fatalf("expected ApprovalEnabled=false by default on legacy config")
	}
	if !got.PatrolEnabled {
		t.Fatalf("expected PatrolEnabled=true by default on legacy config")
	}
	if got.SceneBackground {
		t.Fatalf("expected legacy sceneBackground=true migrated to false on one-time migration")
	}
	if got.PackID != "dafeiyu" {
		t.Fatalf("expected deleted packId doujie healed to dafeiyu, got %q", got.PackID)
	}
	for _, pat := range got.HighRiskPatterns {
		if pat == "BypassSandbox" || pat == "curl " || pat == "rm " {
			t.Fatalf("legacy noisy pattern %q was not sanitized: %+v", pat, got.HighRiskPatterns)
		}
	}

	// Verify migration was persisted atomically to disk.
	rawDisk, err := os.ReadFile(cfgPath)
	if err != nil {
		t.Fatalf("read persisted migrated config failed: %v", err)
	}
	diskStr := string(rawDisk)
	if !containsAll(diskStr, `"approvalEnabled": false`, `"sceneBackground": false`, `"patrolEnabled": true`, `"packId": "dafeiyu"`) {
		t.Fatalf("expected migrated config written to disk, got:\n%s", diskStr)
	}

	// Subsequent explicit user opt-in to sceneBackground=true must be preserved across reload.
	wantGlow := true
	if _, err := store.Update(model.ConfigPatch{SceneBackground: &wantGlow}); err != nil {
		t.Fatalf("Update sceneBackground=true failed: %v", err)
	}
	reloaded, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("reload after explicit sceneBackground=true failed: %v", err)
	}
	if !reloaded.Get().SceneBackground {
		t.Fatalf("expected explicit user sceneBackground=true preserved across reload")
	}
}

func TestStorePackIdleMotions(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}

	patchMap := map[string]model.PackIdleMotionConfig{
		"dafeiyu":      {Mode: "pinned", Pin: "eat_gobble"},
		"doubao-hanpi": {Mode: "carousel", Clips: []string{"geyou_lounge", "stomp_angry", "geyou_lounge", "  "}},
	}
	updated, err := store.Update(model.ConfigPatch{PackIdleMotions: &patchMap})
	if err != nil {
		t.Fatalf("Update PackIdleMotions failed: %v", err)
	}
	if got := updated.PackIdleMotions["dafeiyu"]; got.Mode != "pinned" || got.Pin != "eat_gobble" {
		t.Fatalf("unexpected dafeiyu idle motion: %+v", got)
	}
	if got := updated.PackIdleMotions["doubao-hanpi"]; got.Mode != "carousel" || len(got.Clips) != 2 || got.Clips[0] != "geyou_lounge" || got.Clips[1] != "stomp_angry" {
		t.Fatalf("unexpected doubao-hanpi idle motion: %+v", got)
	}

	// Reload from disk and ensure per-pack settings persist independently.
	reloaded, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("reload failed: %v", err)
	}
	if reloaded.Get().PackIdleMotions["dafeiyu"].Pin != "eat_gobble" || len(reloaded.Get().PackIdleMotions["doubao-hanpi"].Clips) != 2 {
		t.Fatalf("reloaded packIdleMotions mismatch: %+v", reloaded.Get().PackIdleMotions)
	}

	// Resetting one pack to "default" removes only that pack entry and preserves others.
	resetOne := map[string]model.PackIdleMotionConfig{
		"dafeiyu": {Mode: "default"},
	}
	afterReset, err := reloaded.Update(model.ConfigPatch{PackIdleMotions: &resetOne})
	if err != nil {
		t.Fatalf("reset packIdleMotions failed: %v", err)
	}
	if _, exists := afterReset.PackIdleMotions["dafeiyu"]; exists {
		t.Fatalf("expected dafeiyu entry removed on reset to default")
	}
	if afterReset.PackIdleMotions["doubao-hanpi"].Mode != "carousel" {
		t.Fatalf("expected doubao-hanpi carousel preserved, got %+v", afterReset.PackIdleMotions)
	}
}

func TestStorePackIDValidation(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}

	badIDs := []string{"../etc", "foo/bar", `foo\bar`, "..", "pack name", "pack;rm"}
	for _, bad := range badIDs {
		id := bad
		if _, err := store.Update(model.ConfigPatch{PackID: &id}); err == nil {
			t.Errorf("expected invalid packId %q to be rejected", bad)
		}
		badMap := map[string]model.PackIdleMotionConfig{
			bad: {Mode: "pinned", Pin: "idle"},
		}
		if _, err := store.Update(model.ConfigPatch{PackIdleMotions: &badMap}); err == nil {
			t.Errorf("expected invalid packId %q in packIdleMotions to be rejected", bad)
		}
		badPolicy := map[string]model.PackMotionPolicy{
			bad: {IdleOrder: "seq"},
		}
		if _, err := store.Update(model.ConfigPatch{PackMotionPolicies: &badPolicy}); err == nil {
			t.Errorf("expected invalid packId %q in packMotionPolicies to be rejected", bad)
		}
	}

	// Positive + normalization test for PackMotionPolicies
	polPatch := map[string]model.PackMotionPolicy{
		"dafeiyu": {
			IdleOrder:      "seq",
			IdlePace:       "relaxed",
			WorkOrder:      "srswr",
			WorkPace:       "invalid_pace",
			BusyOrder:      "bad_order",
			BusyFollowWork: true,
		},
	}
	withPol, err := store.Update(model.ConfigPatch{PackMotionPolicies: &polPatch})
	if err != nil {
		t.Fatalf("Update PackMotionPolicies failed: %v", err)
	}
	gotPol := withPol.PackMotionPolicies["dafeiyu"]
	if gotPol.IdleOrder != "seq" || gotPol.IdlePace != "relaxed" || gotPol.WorkOrder != "srswr" || gotPol.WorkPace != "once" || gotPol.BusyOrder != "seq" || !gotPol.BusyFollowWork {
		t.Fatalf("unexpected normalized PackMotionPolicy: %+v", gotPol)
	}
	// Reset back to default removes the entry cleanly
	resetPol := map[string]model.PackMotionPolicy{
		"dafeiyu": {},
	}
	afterPolReset, err := store.Update(model.ConfigPatch{PackMotionPolicies: &resetPol})
	if err != nil {
		t.Fatalf("reset PackMotionPolicies failed: %v", err)
	}
	if _, exists := afterPolReset.PackMotionPolicies["dafeiyu"]; exists {
		t.Fatalf("expected default PackMotionPolicy entry to be omitted, got %+v", afterPolReset.PackMotionPolicies)
	}

	goodID := "custom_pack-123"
	updated, err := store.Update(model.ConfigPatch{PackID: &goodID})
	if err != nil || updated.PackID != goodID {
		t.Fatalf("expected valid packId %q to succeed, got %q err=%v", goodID, updated.PackID, err)
	}

	// Corrupted persisted packId on disk heals safely to default on load.
	corruptPath := filepath.Join(t.TempDir(), "corrupt.json")
	if err := os.WriteFile(corruptPath, []byte(`{"approvalEnabled":false,"packId":"../../etc"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	healedStore, err := NewStore(corruptPath)
	if err != nil {
		t.Fatalf("NewStore on corrupted packId failed: %v", err)
	}
	if got := healedStore.Get().PackID; got != "dafeiyu" {
		t.Fatalf("expected corrupted persisted packId healed to dafeiyu, got %q", got)
	}
}

func TestBubbleScaleLinkedDefaultAndFreeMode(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}
	if !store.Get().BubbleScaleLinked || store.Get().BubbleScaleRatio != 1.0 {
		t.Fatalf("expected BubbleScaleLinked=true and ratio=1.0 by default, got %+v", store.Get())
	}

	// Default 1:1 linked mode: updating scale scales bubbleScale 1:1.
	sc1 := 1.45
	cfg, err := store.Update(model.ConfigPatch{Scale: &sc1})
	if err != nil || cfg.Scale != 1.45 || cfg.BubbleScale != 1.45 || !cfg.BubbleScaleLinked || cfg.BubbleScaleRatio != 1.0 {
		t.Fatalf("expected 1:1 linked bubbleScale=1.45, got %+v err=%v", cfg, err)
	}

	// Customizing bubbleScale while linked captures the new custom ratio and keeps linked=true.
	scBase := 0.80
	bsCustom := 1.20
	cfg, err = store.Update(model.ConfigPatch{Scale: &scBase, BubbleScale: &bsCustom})
	if err != nil || !cfg.BubbleScaleLinked || cfg.Scale != 0.80 || cfg.BubbleScale != 1.20 || cfg.BubbleScaleRatio != 1.5 {
		t.Fatalf("expected custom ratio=1.5 with linked=true, got %+v err=%v", cfg, err)
	}

	// Scaling pet up now scales bubbleScale proportionally by 1.5x.
	scMid := 1.00
	cfg, err = store.Update(model.ConfigPatch{Scale: &scMid})
	if err != nil || cfg.Scale != 1.00 || cfg.BubbleScale != 1.50 || cfg.BubbleScaleRatio != 1.5 {
		t.Fatalf("expected proportional bubbleScale=1.50, got %+v err=%v", cfg, err)
	}

	// Boundary clamping at 2.0 preserves the stored ratio (no drift when zooming back down).
	scHigh := 1.60
	cfg, err = store.Update(model.ConfigPatch{Scale: &scHigh})
	if err != nil || cfg.Scale != 1.60 || cfg.BubbleScale != 2.00 || cfg.BubbleScaleRatio != 1.5 {
		t.Fatalf("expected clamped bubbleScale=2.00 preserving ratio=1.5, got %+v err=%v", cfg, err)
	}
	cfg, err = store.Update(model.ConfigPatch{Scale: &scBase})
	if err != nil || cfg.Scale != 0.80 || cfg.BubbleScale != 1.20 || cfg.BubbleScaleRatio != 1.5 {
		t.Fatalf("expected zoom-back bubbleScale=1.20 without drift, got %+v err=%v", cfg, err)
	}

	// Free mode: bubbleScale stays untouched when scale changes.
	unlinked := false
	bsFree := 1.50
	cfg, err = store.Update(model.ConfigPatch{BubbleScaleLinked: &unlinked, BubbleScale: &bsFree})
	if err != nil || cfg.BubbleScaleLinked || cfg.BubbleScale != 1.50 || cfg.Scale != 0.80 {
		t.Fatalf("expected free bubbleScale=1.50 with scale=0.80, got %+v err=%v", cfg, err)
	}
	sc2 := 1.00
	cfg, err = store.Update(model.ConfigPatch{Scale: &sc2})
	if err != nil || cfg.Scale != 1.00 || cfg.BubbleScale != 1.50 {
		t.Fatalf("expected scale=1.00 to preserve free bubbleScale=1.50, got %+v err=%v", cfg, err)
	}

	// Re-linking captures current custom ratio (1.50 / 1.00 = 1.5) without snapping to 1:1.
	linked := true
	cfg, err = store.Update(model.ConfigPatch{BubbleScaleLinked: &linked})
	if err != nil || !cfg.BubbleScaleLinked || cfg.BubbleScale != 1.50 || cfg.BubbleScaleRatio != 1.5 {
		t.Fatalf("expected re-link to preserve bubbleScale=1.50 with ratio=1.5, got %+v err=%v", cfg, err)
	}
	sc3 := 0.80
	cfg, err = store.Update(model.ConfigPatch{Scale: &sc3})
	if err != nil || cfg.BubbleScale != 1.20 || cfg.BubbleScaleRatio != 1.5 {
		t.Fatalf("expected linked custom ratio to scale to 1.20, got %+v err=%v", cfg, err)
	}

	// Explicit 1:1 reset restores ratio=1.0 and aligns bubbleScale to scale.
	oneToOne := 1.0
	cfg, err = store.Update(model.ConfigPatch{BubbleScaleLinked: &linked, BubbleScaleRatio: &oneToOne})
	if err != nil || !cfg.BubbleScaleLinked || cfg.BubbleScaleRatio != 1.0 || cfg.BubbleScale != 0.80 {
		t.Fatalf("expected explicit 1:1 reset to bubbleScale=0.80, got %+v err=%v", cfg, err)
	}
}

func TestStoreLegacyRuntimeModeBackwardCompatLoad(t *testing.T) {
	// 1. Legacy minimal config omitting petWindowEnabled, sttEnabled, companionEnabled
	minPath := filepath.Join(t.TempDir(), "config-min.json")
	if err := os.WriteFile(minPath, []byte(`{"approvalEnabled":false,"runtimeMode":"minimal","ttsEnabled":false,"systemMonitorEnabled":true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	minStore, err := NewStore(minPath)
	if err != nil {
		t.Fatalf("NewStore legacy minimal failed: %v", err)
	}
	mc := minStore.Get()
	if mc.RuntimeMode != model.RuntimeModeMinimal || !mc.PetWindowEnabled || mc.TTSEnabled || mc.STTEnabled || mc.CompanionEnabled || !mc.SystemMonitorEnabled {
		t.Fatalf("unexpected legacy minimal migration: %+v", mc)
	}

	// 2. Legacy config with only ttsEnabled=false derives custom (preserving other 4 enabled defaults)
	mutedPath := filepath.Join(t.TempDir(), "config-muted.json")
	if err := os.WriteFile(mutedPath, []byte(`{"approvalEnabled":false,"ttsEnabled":false}`), 0o600); err != nil {
		t.Fatal(err)
	}
	mutedStore, err := NewStore(mutedPath)
	if err != nil {
		t.Fatalf("NewStore legacy muted failed: %v", err)
	}
	uc := mutedStore.Get()
	if uc.RuntimeMode != model.RuntimeModeCustom || !uc.PetWindowEnabled || uc.TTSEnabled || !uc.STTEnabled || !uc.CompanionEnabled || !uc.SystemMonitorEnabled {
		t.Fatalf("unexpected legacy muted migration: %+v", uc)
	}

	// 3. Invalid runtimeMode is rejected cleanly on Update
	badMode := "turbo_invalid"
	if _, err := minStore.Update(model.ConfigPatch{RuntimeMode: &badMode}); err == nil {
		t.Fatalf("expected error for invalid runtimeMode")
	}
}

func TestStoreSpeakerLockAndNeuralVADDefaultsPatchAndLegacyCompat(t *testing.T) {
	// 1. Fresh store defaults: speakerLockEnabled=true, speakerLockMode="balanced", neuralVadEnabled=true.
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}
	def := store.Get()
	if !def.SpeakerLockEnabled || def.SpeakerLockMode != model.SpeakerLockModeBalanced || !def.NeuralVADEnabled {
		t.Fatalf("unexpected speaker lock defaults: speakerLockEnabled=%v mode=%q neuralVadEnabled=%v",
			def.SpeakerLockEnabled, def.SpeakerLockMode, def.NeuralVADEnabled)
	}

	// 2. Patch updates & persistence across reload.
	lockOff := false
	vadOff := false
	strictMode := "STRICT"
	updated, err := store.Update(model.ConfigPatch{
		SpeakerLockEnabled: &lockOff,
		SpeakerLockMode:    &strictMode,
		NeuralVADEnabled:   &vadOff,
	})
	if err != nil {
		t.Fatalf("Update speaker lock config failed: %v", err)
	}
	if updated.SpeakerLockEnabled || updated.SpeakerLockMode != model.SpeakerLockModeStrict || updated.NeuralVADEnabled {
		t.Fatalf("unexpected updated speaker lock config: %+v", updated)
	}
	reloaded, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("reload failed: %v", err)
	}
	got := reloaded.Get()
	if got.SpeakerLockEnabled || got.SpeakerLockMode != model.SpeakerLockModeStrict || got.NeuralVADEnabled {
		t.Fatalf("reloaded speaker lock config mismatch: %+v", got)
	}

	// 3. Invalid/empty speakerLockMode normalizes to "balanced" cleanly.
	for _, rawMode := range []string{"", "   ", "ultra_strict", "unknown"} {
		m := rawMode
		norm, err := reloaded.Update(model.ConfigPatch{SpeakerLockMode: &m})
		if err != nil {
			t.Fatalf("Update with speakerLockMode=%q failed: %v", rawMode, err)
		}
		if norm.SpeakerLockMode != model.SpeakerLockModeBalanced {
			t.Fatalf("expected speakerLockMode=%q normalized to balanced, got %q", rawMode, norm.SpeakerLockMode)
		}
	}
	relaxed := "relaxed"
	relCfg, err := reloaded.Update(model.ConfigPatch{SpeakerLockMode: &relaxed})
	if err != nil || relCfg.SpeakerLockMode != model.SpeakerLockModeRelaxed {
		t.Fatalf("expected relaxed mode, got %q err=%v", relCfg.SpeakerLockMode, err)
	}

	// 4. Backward compatibility: existing config.json WITHOUT these 3 keys MUST default to true / "balanced" / true.
	legacyPath := filepath.Join(t.TempDir(), "legacy-config.json")
	legacyRaw := `{"approvalEnabled":false,"packId":"dafeiyu","sttEnabled":true,"sttBackend":"qwen3_asr"}`
	if err := os.WriteFile(legacyPath, []byte(legacyRaw), 0o600); err != nil {
		t.Fatal(err)
	}
	legacyStore, err := NewStore(legacyPath)
	if err != nil {
		t.Fatalf("NewStore legacy config failed: %v", err)
	}
	lc := legacyStore.Get()
	if !lc.SpeakerLockEnabled || lc.SpeakerLockMode != model.SpeakerLockModeBalanced || !lc.NeuralVADEnabled {
		t.Fatalf("legacy config missing speaker keys must default to true/balanced/true, got lock=%v mode=%q vad=%v",
			lc.SpeakerLockEnabled, lc.SpeakerLockMode, lc.NeuralVADEnabled)
	}

	// 5. Persisted invalid speakerLockMode heals to "balanced" on load.
	corruptPath := filepath.Join(t.TempDir(), "corrupt-lock-mode.json")
	if err := os.WriteFile(corruptPath, []byte(`{"approvalEnabled":false,"speakerLockMode":"bogus","speakerLockEnabled":false,"neuralVadEnabled":false}`), 0o600); err != nil {
		t.Fatal(err)
	}
	corruptStore, err := NewStore(corruptPath)
	if err != nil {
		t.Fatalf("NewStore corrupt lock mode failed: %v", err)
	}
	cc := corruptStore.Get()
	if cc.SpeakerLockMode != model.SpeakerLockModeBalanced || cc.SpeakerLockEnabled || cc.NeuralVADEnabled {
		t.Fatalf("expected bogus speakerLockMode healed to balanced while preserving explicit false toggles, got lock=%v mode=%q vad=%v",
			cc.SpeakerLockEnabled, cc.SpeakerLockMode, cc.NeuralVADEnabled)
	}
}

func TestCompanionModelConfigPersistenceAndValidation(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	if store.Get().CompanionModel != "" {
		t.Fatalf("expected default companionModel=\"\", got %q", store.Get().CompanionModel)
	}

	// Valid update & persistence across reload.
	m := "  claude-sonnet-5-5-low  "
	updated, err := store.Update(model.ConfigPatch{CompanionModel: &m})
	if err != nil {
		t.Fatalf("Update companionModel failed: %v", err)
	}
	if updated.CompanionModel != "claude-sonnet-5-5-low" {
		t.Fatalf("expected trimmed companionModel, got %q", updated.CompanionModel)
	}
	reloaded, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("reload NewStore: %v", err)
	}
	if reloaded.Get().CompanionModel != "claude-sonnet-5-5-low" {
		t.Fatalf("expected persisted companionModel, got %q", reloaded.Get().CompanionModel)
	}

	// Reject flag-injection / invalid model IDs.
	for _, bad := range []string{"--malicious-flag", "has space", "bad\nline"} {
		b := bad
		if _, err := reloaded.Update(model.ConfigPatch{CompanionModel: &b}); err == nil {
			t.Fatalf("expected error for invalid companionModel %q", bad)
		}
	}

	// Reset back to "" (Auto fastest).
	empty := ""
	reset, err := reloaded.Update(model.ConfigPatch{CompanionModel: &empty})
	if err != nil || reset.CompanionModel != "" {
		t.Fatalf("expected reset to empty string, got %q err=%v", reset.CompanionModel, err)
	}

	// Corrupted persisted value heals to "" on load.
	corruptPath := filepath.Join(t.TempDir(), "corrupt-model.json")
	if err := os.WriteFile(corruptPath, []byte(`{"approvalEnabled":false,"companionModel":"--bad"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	healed, err := NewStore(corruptPath)
	if err != nil {
		t.Fatalf("NewStore corrupt companionModel: %v", err)
	}
	if healed.Get().CompanionModel != "" {
		t.Fatalf("expected invalid persisted companionModel healed to empty, got %q", healed.Get().CompanionModel)
	}
}

func TestStoreCompanionMemoryDefaultsAndToggle(t *testing.T) {
	// Legacy config omitting the 3 memory flags must default all 3 to true.
	cfgPath := filepath.Join(t.TempDir(), "legacy-config.json")
	legacyJSON := `{"packId":"dafeiyu","approvalEnabled":false,"companionEnabled":true}`
	if err := os.WriteFile(cfgPath, []byte(legacyJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore legacy: %v", err)
	}
	got := store.Get()
	if !got.CompanionKnowledgeReadEnabled || !got.CompanionIdeContextEnabled || !got.CompanionProfileEnabled {
		t.Fatalf("expected legacy config to default all 3 memory flags to true, got knowledge=%v ide=%v profile=%v",
			got.CompanionKnowledgeReadEnabled, got.CompanionIdeContextEnabled, got.CompanionProfileEnabled)
	}

	// Partial toggle updates only specified fields and persists across reload.
	f := false
	updated, err := store.Update(model.ConfigPatch{
		CompanionKnowledgeReadEnabled: &f,
		CompanionProfileEnabled:       &f,
	})
	if err != nil {
		t.Fatalf("Update memory flags: %v", err)
	}
	if updated.CompanionKnowledgeReadEnabled || !updated.CompanionIdeContextEnabled || updated.CompanionProfileEnabled {
		t.Fatalf("unexpected toggled flags: knowledge=%v ide=%v profile=%v",
			updated.CompanionKnowledgeReadEnabled, updated.CompanionIdeContextEnabled, updated.CompanionProfileEnabled)
	}

	reloaded, err := NewStore(cfgPath)
	if err != nil {
		t.Fatalf("reload NewStore: %v", err)
	}
	rGot := reloaded.Get()
	if rGot.CompanionKnowledgeReadEnabled || !rGot.CompanionIdeContextEnabled || rGot.CompanionProfileEnabled {
		t.Fatalf("persisted flags mismatch after reload: knowledge=%v ide=%v profile=%v",
			rGot.CompanionKnowledgeReadEnabled, rGot.CompanionIdeContextEnabled, rGot.CompanionProfileEnabled)
	}
}

func containsAll(s string, subs ...string) bool {
	for _, sub := range subs {
		found := false
		for i := 0; i+len(sub) <= len(s); i++ {
			if s[i:i+len(sub)] == sub {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}
