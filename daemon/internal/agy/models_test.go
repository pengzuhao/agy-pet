package agy

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestParseAvailableModelsOutput(t *testing.T) {
	raw := strings.Join([]string{
		"Fetching available models...",
		"\r⠋ Fetching available models...\rgemini-helium-low\tGemini Helium (Low)",
		"gemini-helium-medium\tGemini Helium (Medium)",
		"gemini-helium-low\tDuplicate Should Be Skipped",
		"not-a-tab-line",
		"--bad-flag\tFlag Injection Must Be Ignored",
		"claude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)",
		"bare-model\t",
	}, "\n")

	got := ParseAvailableModelsOutput(raw)
	if len(got) != 4 {
		t.Fatalf("expected 4 parsed models, got %d: %+v", len(got), got)
	}
	if got[0].ID != "gemini-helium-low" || got[0].Label != "Gemini Helium (Low)" {
		t.Fatalf("unexpected entry 0: %+v", got[0])
	}
	if got[1].ID != "gemini-helium-medium" || got[1].Label != "Gemini Helium (Medium)" {
		t.Fatalf("unexpected entry 1: %+v", got[1])
	}
	if got[2].ID != "claude-sonnet-5-5-low" || got[2].Label != "Claude Sonnet 5.5 (Low)" {
		t.Fatalf("unexpected entry 2: %+v", got[2])
	}
	if got[3].ID != "bare-model" || got[3].Label != "bare-model" {
		t.Fatalf("unexpected entry 3 (fallback label): %+v", got[3])
	}
}

func TestListAvailableModelsCachingForceRefreshAndFallback(t *testing.T) {
	ResetModelsCache()
	origRunner := modelsCommandRunner
	origTTL := modelsCacheTTL
	origTimeout := modelsCmdTimeout
	origNow := modelsNow
	defer func() {
		modelsCommandRunner = origRunner
		modelsCacheTTL = origTTL
		modelsCmdTimeout = origTimeout
		modelsNow = origNow
		ResetModelsCache()
	}()

	curTime := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	modelsNow = func() time.Time { return curTime }
	modelsCacheTTL = 10 * time.Minute

	var calls atomic.Int32
	modelsCommandRunner = func(ctx context.Context, agyBin string) ([]byte, error) {
		n := calls.Add(1)
		if n == 1 {
			return []byte("Fetching available models...\ngemini-helium-low\tGemini Helium (Low)\nclaude-sonnet-5-5-low\tClaude Sonnet 5.5 (Low)\n"), nil
		}
		return []byte("gemini-4-neon-low\tGemini Neon (Low)\n"), nil
	}

	// 1. Fresh CLI fetch prepends Auto recommended item.
	list1, src1 := ListAvailableModels(context.Background(), "test-agy-bin", false)
	if src1 != "cli" {
		t.Fatalf("expected source=cli, got %q", src1)
	}
	if calls.Load() != 1 {
		t.Fatalf("expected 1 CLI call, got %d", calls.Load())
	}
	if len(list1) != 3 || list1[0].ID != "" || !list1[0].Recommended || !strings.Contains(list1[0].Label, "自动最快") {
		t.Fatalf("expected Auto item prepended, got %+v", list1)
	}
	if list1[1].ID != "gemini-helium-low" || list1[2].ID != "claude-sonnet-5-5-low" {
		t.Fatalf("unexpected CLI models: %+v", list1)
	}

	// 2. Within 10-min TTL, serves from in-memory cache without re-running CLI.
	curTime = curTime.Add(5 * time.Minute)
	list2, src2 := ListAvailableModels(context.Background(), "test-agy-bin", false)
	if src2 != "cache" || calls.Load() != 1 || len(list2) != 3 {
		t.Fatalf("expected cache hit with 1 total call, got src=%q calls=%d len=%d", src2, calls.Load(), len(list2))
	}

	// 3. forceRefresh=true bypasses cache and updates it.
	list3, src3 := ListAvailableModels(context.Background(), "test-agy-bin", true)
	if src3 != "cli" || calls.Load() != 2 {
		t.Fatalf("expected forceRefresh CLI fetch, got src=%q calls=%d", src3, calls.Load())
	}
	if len(list3) != 2 || list3[1].ID != "gemini-4-neon-low" {
		t.Fatalf("unexpected refreshed models: %+v", list3)
	}

	// 4. After TTL expires, fetches again.
	curTime = curTime.Add(11 * time.Minute)
	_, src4 := ListAvailableModels(context.Background(), "test-agy-bin", false)
	if src4 != "cli" || calls.Load() != 3 {
		t.Fatalf("expected TTL-expired CLI fetch, got src=%q calls=%d", src4, calls.Load())
	}

	// 5. Error falls back cleanly to built-in curated list with Auto prepended.
	ResetModelsCache()
	modelsCommandRunner = func(ctx context.Context, agyBin string) ([]byte, error) {
		return nil, errors.New("agy unavailable")
	}
	fb, srcFB := ListAvailableModels(context.Background(), "test-agy-bin", false)
	if srcFB != "fallback" {
		t.Fatalf("expected source=fallback on error, got %q", srcFB)
	}
	if len(fb) != 7 || fb[0].ID != "" || !fb[0].Recommended {
		t.Fatalf("expected 7 fallback entries (Auto + 6 curated), got %d: %+v", len(fb), fb)
	}
	wantFallbackIDs := []string{
		"",
		"gemini-helium-low",
		"gemini-helium-medium",
		"gemini-4-hydrogen-low",
		"gemini-4-neon-low",
		"gemini-4-neon-medium",
		"claude-sonnet-5-5-low",
	}
	for i, want := range wantFallbackIDs {
		if fb[i].ID != want {
			t.Fatalf("fallback[%d]: got %q, want %q", i, fb[i].ID, want)
		}
	}

	// 6. Timeout falls back cleanly within modelsCmdTimeout.
	modelsCmdTimeout = 40 * time.Millisecond
	modelsCommandRunner = func(ctx context.Context, agyBin string) ([]byte, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	start := time.Now()
	fbTO, srcTO := ListAvailableModels(context.Background(), "test-agy-bin", true)
	if srcTO != "fallback" || len(fbTO) != 7 {
		t.Fatalf("expected fallback on timeout, got src=%q len=%d", srcTO, len(fbTO))
	}
	if time.Since(start) > time.Second {
		t.Fatalf("timeout fallback took too long: %v", time.Since(start))
	}
}

func TestPersistentAGYProcessHotModelSwitchAndFallback(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script fake agy CLI test is unix-only")
	}

	tmpDir := t.TempDir()
	argsLog := filepath.Join(tmpDir, "spawn_models.log")
	memPath := filepath.Join(tmpDir, "companion_memory.json")

	// Fake `agy` binary that logs its `--model` argument, simulates `invalid model selection`
	// for `bad-custom-model`, and responds cleanly to stream-json user turns otherwise.
	fakeAGY := filepath.Join(tmpDir, "fake-agy")
	script := `#!/bin/sh
MODEL="default"
prev=""
for arg in "$@"; do
  if [ "$prev" = "--model" ]; then
    MODEL="$arg"
    prev=""
    continue
  fi
  if [ "$arg" = "--model" ]; then
    prev="--model"
  fi
done
echo "$MODEL" >> "` + argsLog + `"
while IFS= read -r line; do
  if [ "$MODEL" = "bad-custom-model" ]; then
    printf '%s\n' '{"event":"result","result":{"conversation_id":"conv-err","status":"ERROR","error":"invalid model selection: bad-custom-model"}}'
    exit 0
  fi
  printf '%s\n' '{"event":"step_update","step_update":{"conversation_id":"conv-'"$MODEL"'","step_type":"agent_response","text_delta":"[CHAT]\nreply-from-'"$MODEL"'"}}'
  printf '%s\n' '{"event":"result","result":{"conversation_id":"conv-'"$MODEL"'","status":"OK"}}'
done
`
	if err := os.WriteFile(fakeAGY, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake agy: %v", err)
	}

	cb := NewCompanionBrain(fakeAGY, 10*time.Minute)
	defer cb.Close()
	cb.EnablePersistentMemory(memPath)

	// Default: preferred "" -> effective gemini-helium-low.
	if cb.PreferredModel() != "" || cb.EffectiveModel() != DefaultCompanionModelID {
		t.Fatalf("unexpected initial model state: pref=%q eff=%q", cb.PreferredModel(), cb.EffectiveModel())
	}

	// Turn 1 on default model.
	r1, err := cb.Chat(context.Background(), "persona", "", "hello 1", nil, nil)
	if err != nil {
		t.Fatalf("turn 1 failed: %v", err)
	}
	if !strings.Contains(r1.SpokenText, "reply-from-gemini-helium-low") {
		t.Fatalf("turn 1 expected gemini-helium-low reply, got %q", r1.SpokenText)
	}

	// Hot-switch model -> detaches/kills old subprocess, keeps memory intact!
	cb.SetPreferredModel("claude-sonnet-5-5-low")
	if cb.PreferredModel() != "claude-sonnet-5-5-low" || cb.EffectiveModel() != "claude-sonnet-5-5-low" {
		t.Fatalf("unexpected model state after switch: pref=%q eff=%q", cb.PreferredModel(), cb.EffectiveModel())
	}
	if turns := cb.MemoryTurns(); len(turns) != 1 || turns[0].User != "hello 1" {
		t.Fatalf("expected memory preserved after hot model switch, got %+v", turns)
	}

	// Turn 2 spawns immediately on claude-sonnet-5-5-low.
	r2, err := cb.Chat(context.Background(), "persona", "", "hello 2", nil, nil)
	if err != nil {
		t.Fatalf("turn 2 failed: %v", err)
	}
	if !strings.Contains(r2.SpokenText, "reply-from-claude-sonnet-5-5-low") {
		t.Fatalf("turn 2 expected claude-sonnet-5-5-low reply, got %q", r2.SpokenText)
	}

	// Invalid preferred model falls back to companionModelCandidates cleanly.
	cb.SetPreferredModel("bad-custom-model")
	r3, err := cb.Chat(context.Background(), "persona", "", "hello 3", nil, nil)
	if err != nil {
		t.Fatalf("turn 3 fallback failed: %v", err)
	}
	if !strings.Contains(r3.SpokenText, "reply-from-gemini-helium-low") {
		t.Fatalf("turn 3 expected fallback to gemini-helium-low, got %q", r3.SpokenText)
	}
	if cb.EffectiveModel() != "gemini-helium-low" {
		t.Fatalf("expected EffectiveModel() updated to fallback gemini-helium-low, got %q", cb.EffectiveModel())
	}

	// Memory persisted on disk with all 3 turns intact across switches.
	if turns := cb.MemoryTurns(); len(turns) != 3 {
		t.Fatalf("expected 3 memory turns preserved across model switches, got %d", len(turns))
	}
	if _, err := os.Stat(memPath); err != nil {
		t.Fatalf("expected companion_memory.json persisted: %v", err)
	}

	rawLog, err := os.ReadFile(argsLog)
	if err != nil {
		t.Fatalf("read spawn log: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(string(rawLog)), "\n")
	wantSpawns := []string{"gemini-helium-low", "claude-sonnet-5-5-low", "bad-custom-model", "gemini-helium-low"}
	if strings.Join(lines, ",") != strings.Join(wantSpawns, ",") {
		t.Fatalf("unexpected spawned models sequence: got %v, want %v", lines, wantSpawns)
	}
}
