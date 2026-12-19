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
		"showcase_start", "showcase_done", "approval", "happy", "error",
		"sleeping", "pet", "poke", "poke_burst", "double_click",
		"dispatch", "report_success", "report_error", "switch",
	}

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
		if strings.Contains(p.SystemPrompt, "Gemini 娘") || strings.Contains(p.CoreTraits, "Gemini 娘") {
			t.Errorf("persona %q still hardcodes Gemini 娘!", id)
		}
		for _, ev := range events {
			pool := p.Lines[ev]
			if len(pool) < 4 {
				t.Errorf("persona %q event %q has only %d lines (want >= 4)", id, ev, len(pool))
			}
			for _, line := range pool {
				if strings.Contains(line, "Gemini 娘") {
					t.Errorf("persona %q event %q line hardcodes Gemini 娘: %q", id, ev, line)
				}
			}
			if line := p.PickLine(ev); line == "" {
				t.Errorf("persona %q returned empty line for event %q", id, ev)
			}
		}
		if len(p.JealousLines) < 4 {
			t.Errorf("persona %q JealousLines has only %d lines (want >= 4)", id, len(p.JealousLines))
		}
		if rep := p.FormatTaskReport(false, true, "单测全绿"); !strings.Contains(rep, "单测全绿") {
			t.Errorf("persona %q FormatTaskReport success missing summary: %q", id, rep)
		}
		if errRep := p.FormatTaskReport(true, true, "端口超时"); !strings.Contains(errRep, "端口超时") {
			t.Errorf("persona %q FormatTaskReport error missing summary: %q", id, errRep)
		}
		jl := p.PickJealousLine("Cursor")
		if !strings.Contains(jl, "Cursor") {
			t.Errorf("persona %q jealous line %q does not mention Cursor", id, jl)
		}
		if em := p.EmotionForState(model.StateJealous); em == "" {
			t.Errorf("persona %q missing emotion for jealous state", id)
		}
	}

	// Verify all 21 Plan B system events (+ legacy v2 aliases) across all 5 personas have >= 4 lines and zero hardcoded Gemini 娘.
	sysEvents := append([]string{}, AllPlanBSystemEvents...)
	sysEvents = append(sysEvents,
		"cpu_high", "mem_high", "thermal_high",
		"battery_low", "network_offline", "network_online",
		"headphone_connected", "meeting_started", "system_wake", "sedentary_break",
	)
	for id := range expectedVoices {
		p := MustGet(id)
		for _, ev := range sysEvents {
			pool := systemEventLinePools[id][ev]
			if len(pool) < 4 {
				t.Errorf("systemEventLinePools[%s][%s] has only %d lines (want >= 4)", id, ev, len(pool))
			}
			for _, rawLine := range pool {
				if strings.Contains(rawLine, "Gemini 娘") {
					t.Errorf("systemEventLinePools[%s][%s] hardcodes Gemini 娘: %q", id, ev, rawLine)
				}
			}
		}
		// Verify overheat {{proc}} placeholder replacement across 10 consecutive avoid-last picks.
		prevOverheat := ""
		for i := 0; i < 10; i++ {
			line := p.FormatSystemEventLineWithProc("overheat", "CPU 94%", "WindowServer", "老板")
			if !strings.Contains(line, "WindowServer") || strings.Contains(line, "{{proc}}") || strings.Contains(line, "%s") {
				t.Fatalf("persona %s overheat line failed {{proc}} replacement: %q", id, line)
			}
			if line == prevOverheat {
				t.Fatalf("persona %s repeated overheat line back-to-back: %q", id, line)
			}
			prevOverheat = line
		}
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

	// Same avoid-last guarantee for jealous lines and system lines.
	prevJ := ""
	for i := 0; i < 20; i++ {
		cur := p.PickJealousLine("Cursor")
		if cur == prevJ {
			t.Fatalf("iteration %d repeated previous jealous line: %q", i, cur)
		}
		prevJ = cur
	}

	prevSys := ""
	for i := 0; i < 20; i++ {
		cur := p.FormatSystemEventLine("cpu_high", "CPU 95%")
		if cur == prevSys {
			t.Fatalf("iteration %d repeated previous system line: %q", i, cur)
		}
		prevSys = cur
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
		"高冷反差学姐",
		"指挥官",
		"爱唠嗑",
		"心情超好",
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
