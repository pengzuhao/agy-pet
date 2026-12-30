package personas

import (
	"strings"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

func TestAllContractedPersonasVoiceBindingsAndNoHardcodedGeminiChan(t *testing.T) {
	expectedVoices := map[string]string{
		"tsundere_cat":    "neko_sweet",
		"genki_helper":    "mochi_moe",
		"gentle_sister":   "lazy_oneesan",
		"sarcastic_buddy": "genki_girl",
		"kuudere_senpai":  "cool_queen",
		"silly_goof":      "hanpi_doubao",
	}

	all := All()
	if len(all) != len(expectedVoices) {
		t.Fatalf("expected %d personas, got %d", len(expectedVoices), len(all))
	}

	events := []string{
		"idle", "session_start", "thinking", "working", "speaking",
		"showcase_start", "showcase_done", "happy", "error",
		"sleeping", "pet", "poke", "poke_burst", "double_click",
		"dispatch", "report_success", "report_error", "switch",
	}

	forbidden := []string{"Gemini 娘", "姐姐", "学姐", "红围巾", "傻豆包", "憨批豆包", "9 种", "9种", "clues"}
	for id, wantVoice := range expectedVoices {
		p, ok := Get(id)
		if !ok {
			t.Fatalf("missing persona %q", id)
		}
		if p.DefaultVoiceID != wantVoice {
			t.Errorf("persona %q defaultVoiceId=%q, want %q", id, p.DefaultVoiceID, wantVoice)
		}
		if !voices.Valid(p.DefaultVoiceID) {
			t.Errorf("persona %q has invalid defaultVoiceId %q", id, p.DefaultVoiceID)
		}
		for _, bad := range forbidden {
			if strings.Contains(p.SystemPrompt, bad) || strings.Contains(p.CoreTraits, bad) || strings.Contains(p.SampleLine, bad) {
				t.Errorf("persona %q metadata contains forbidden token %q", id, bad)
			}
		}
		for _, ev := range events {
			pool := p.Lines[ev]
			if len(pool) < 4 {
				t.Errorf("persona %q event %q has only %d lines (want >= 4)", id, ev, len(pool))
			}
			for _, line := range pool {
				for _, bad := range forbidden {
					if strings.Contains(line, bad) {
						t.Errorf("persona %q event %q line contains forbidden token %q: %q", id, ev, bad, line)
					}
				}
			}
			if line := p.PickLine(ev); line == "" {
				t.Errorf("persona %q returned empty line for event %q", id, ev)
			}
		}
		for _, period := range []string{"morning", "noon", "afternoon", "evening", "late_night", "any"} {
			pool := p.IdleThoughts[period]
			if len(pool) < 3 {
				t.Errorf("persona %q idleThoughts[%q] has only %d items (want >= 3)", id, period, len(pool))
			}
			for _, it := range pool {
				if strings.TrimSpace(it.Text) == "" {
					t.Errorf("persona %q idleThoughts[%q] contains empty text", id, period)
				}
				for _, bad := range forbidden {
					if strings.Contains(it.Text, bad) {
						t.Errorf("persona %q idleThoughts[%q] contains forbidden token %q: %q", id, period, bad, it.Text)
					}
				}
			}
		}
		if rep := p.FormatTaskReport(false, true, "单测全绿"); !strings.Contains(rep, "单测全绿") {
			t.Errorf("persona %q FormatTaskReport success missing summary: %q", id, rep)
		}
		if errRep := p.FormatTaskReport(true, true, "端口超时"); !strings.Contains(errRep, "端口超时") {
			t.Errorf("persona %q FormatTaskReport error missing summary: %q", id, errRep)
		}
		if em := p.EmotionForState(model.StateHappy); em == "" {
			t.Errorf("persona %q missing emotion for happy state", id)
		}
	}
}

func TestPickLineShuffleBagAndIdleThoughtsByPeriod(t *testing.T) {
	ResetPickHistory()
	p := MustGet("tsundere_cat")
	poolLen := len(p.Lines["pet"])

	// Complete first cycle must draw EVERY element exactly once (zero repeats within a bag).
	seen := make(map[string]bool, poolLen)
	prev := ""
	for i := 0; i < poolLen; i++ {
		cur := p.PickLine("pet")
		if cur == prev {
			t.Fatalf("iteration %d repeated immediately: %q", i, cur)
		}
		if seen[cur] {
			t.Fatalf("iteration %d repeated within same shuffle bag cycle: %q", i, cur)
		}
		seen[cur] = true
		prev = cur
	}
	// Cross-cycle boundary must never repeat the last element of the previous bag.
	for i := 0; i < 20; i++ {
		cur := p.PickLine("pet")
		if cur == prev {
			t.Fatalf("cross-cycle iteration %d repeated previous line: %q", i, cur)
		}
		prev = cur
	}

	// Period-aware idle thoughts hit period bucket or "any" bucket, with nickname substitution.
	morning := time.Date(2026, 12, 30, 8, 30, 0, 0, time.Local)
	late := time.Date(2026, 12, 30, 23, 30, 0, 0, time.Local)
	allowedLate := make(map[string]bool)
	for _, it := range append(append([]IdleThought{}, p.IdleThoughts["late_night"]...), p.IdleThoughts["any"]...) {
		allowedLate[ApplyUserNickname(it.Text, p.DefaultUserAddr, "老板")] = true
	}
	for i := 0; i < len(allowedLate); i++ {
		got := p.PickIdleThought(late, "老板")
		if !allowedLate[got.Text] {
			t.Fatalf("late_night thought %q not from late_night/any buckets", got.Text)
		}
	}
	if IdleThoughtPeriod(morning) != "morning" || IdleThoughtPeriod(late) != "late_night" {
		t.Fatalf("unexpected IdleThoughtPeriod results")
	}

	// Negative fallback: persona with empty IdleThoughts falls back cleanly to SampleLine without panic.
	emptyPersona := Persona{ID: "empty_test", SampleLine: "你好{{,user}}", DefaultUserAddr: "你"}
	fb := emptyPersona.PickIdleThought(morning, "")
	if fb.Text != "你好" || fb.Icon == "" {
		t.Fatalf("unexpected empty IdleThoughts fallback: %+v", fb)
	}
}

func TestPickLineAvoidLastAndUserNickname(t *testing.T) {
	ResetPickHistory()
	p := MustGet("tsundere_cat")

	// 25 consecutive picks must NEVER repeat the immediately preceding line.
	prev := ""
	for i := 0; i < 25; i++ {
		cur := p.PickLine("pet")
		if cur == prev {
			t.Fatalf("iteration %d repeated previous pet line: %q", i, cur)
		}
		prev = cur
	}

	// UserNickname substitution works cleanly for both configured and empty nicknames.
	withNick := ApplyUserNickname("{{user,}}你好呀{{user}}{{,user}}", "你", "老板")
	if withNick != "老板，你好呀老板，老板" {
		t.Fatalf("unexpected nickname substitution: %q", withNick)
	}
	withoutNick := ApplyUserNickname("{{user,}}你好呀{{user}}{{,user}}", "你", "")
	if withoutNick != "你好呀你" {
		t.Fatalf("unexpected empty-nickname substitution: %q", withoutNick)
	}
}

func TestBuildSystemPromptFourLayers(t *testing.T) {
	p := MustGet("kuudere_senpai")
	pack := &model.PackManifest{
		ID:           "dafeiyu",
		SelfName:     "大肥鱼",
		CharacterBio: "抱着巨无霸电饭煲的软萌团子。",
		Archetype:    "moe",
	}
	cfg := model.DefaultConfig()
	cfg.UserNickname = "指挥官"
	cfg.ChatterLevel = model.ChatterLively

	rt := RuntimeContext{
		Now:             time.Date(2026, 12, 18, 23, 45, 0, 0, time.Local),
		MoodScore:       4,
		SystemSummary:   "CPU 91%，温度状态 严重过热，电量 42%（充电中）。",
		SessionsSummary: "会话 conv-1 (状态:working)",
	}

	prompt := BuildSystemPrompt(p, pack, cfg, rt)
	mustContain := []string{
		"大肥鱼",
		"抱着巨无霸电饭煲的软萌团子",
		"清冷克制派",
		"指挥官",
		"口癖锚点",
		"严禁出现“好的没问题”",
		"深夜 23:45",
		"CPU 91%",
		"严重过热",
		"conv-1",
	}
	for _, sub := range mustContain {
		if !strings.Contains(prompt, sub) {
			t.Errorf("BuildSystemPrompt missing %q in:\n%s", sub, prompt)
		}
	}
	if strings.Contains(prompt, "Gemini 娘") {
		t.Errorf("BuildSystemPrompt leaked hardcoded Gemini 娘 for dafeiyu pack:\n%s", prompt)
	}
}
