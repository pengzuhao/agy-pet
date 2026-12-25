package voice

import (
	"strings"
	"testing"
	"time"
)

func TestSelectHotwordsCapAndPriority(t *testing.T) {
	custom := []string{"MyCustomService", "FluxDB", "K8s", "k8s", "   "}
	selected := SelectHotwords(custom, "大肥鱼", "Xcode VoiceSessionEngine.swift", 15)
	if len(selected) != 15 {
		t.Fatalf("expected 15 hotwords, got %d: %v", len(selected), selected)
	}
	if selected[0] != "大肥鱼" {
		t.Fatalf("expected pack name first, got %q", selected[0])
	}
	if selected[1] != "MyCustomService" || selected[2] != "FluxDB" {
		t.Fatalf("expected user custom terms prioritized right after pack name, got %v", selected[:4])
	}
	joined := strings.Join(selected, ",")
	if !strings.Contains(joined, "Swift") {
		t.Fatalf("expected contextual Xcode/Swift hotword included, got %v", selected)
	}
	// Ensure case-insensitive deduplication
	seen := make(map[string]bool)
	for _, w := range selected {
		low := strings.ToLower(w)
		if seen[low] {
			t.Fatalf("duplicate hotword %q in %v", w, selected)
		}
		seen[low] = true
	}
}

func TestCorrectTranscriptPhoneticAndFuzzy(t *testing.T) {
	start := time.Now()
	in := "帮我看看反重力里阿吉派特的库伯内蒂斯和道克配置，顺便跑下 Kubrenetes 的单侧，看看 Git hub 和 Doker"
	got, n := CorrectTranscript(in, []string{"大肥鱼", "FluxGate"})
	elapsed := time.Since(start)
	if elapsed > 15*time.Millisecond {
		t.Fatalf("phonetic correction too slow: %v", elapsed)
	}
	if n == 0 {
		t.Fatalf("expected replacements > 0, got %q", got)
	}
	for _, want := range []string{"Antigravity", "AGY-Pet", "Kubernetes", "Docker", "单测", "GitHub"} {
		if !strings.Contains(got, want) {
			t.Errorf("expected corrected transcript to contain %q, got: %q", want, got)
		}
	}

	// Custom Chinese homophone correction (e.g. "大飞语" -> "大肥鱼" or "单侧" -> "单测")
	gotZH, nZH := CorrectTranscript("大飞鱼帮我检查配置", []string{"大肥鱼"})
	if nZH == 0 || !strings.Contains(gotZH, "大肥鱼") {
		t.Fatalf("expected Chinese phonetic correction to 大肥鱼, got %q (n=%d)", gotZH, nZH)
	}

	// Custom ASCII fuzzy correction
	gotCustom, nC := CorrectTranscript("deploy FluxGte now", []string{"FluxGate"})
	if nC == 0 || !strings.Contains(gotCustom, "FluxGate") {
		t.Fatalf("expected custom ASCII fuzzy correction to FluxGate, got %q (n=%d)", gotCustom, nC)
	}

	// Negative case: normal English words must not be corrupted
	orig := "please print code and open node port"
	same, nSame := CorrectTranscript(orig, nil)
	if nSame != 0 || same != orig {
		t.Fatalf("expected normal English sentence unchanged, got %q (n=%d)", same, nSame)
	}
}

func TestCleanDictationFillers(t *testing.T) {
	got := CleanDictationFillers("呃，那个，帮我帮我查一下，嗯，今天的日志")
	if got != "帮我查一下，今天的日志" {
		t.Fatalf("unexpected cleaned dictation: %q", got)
	}
	// Punctuationless leading hesitation prefix ("呃那个...") is stripped cleanly
	gotBare := CleanDictationFillers("呃那个帮我看下大肥鱼的 K8s Pod 状态")
	if gotBare != "帮我看下大肥鱼的 K8s Pod 状态" {
		t.Fatalf("expected bare leading filler stripped, got: %q", gotBare)
	}
	// Standalone "嗯" or meaningful "那个方案不错" must NOT be falsely stripped
	if CleanDictationFillers("嗯") != "嗯" {
		t.Fatalf("standalone 嗯 must not be stripped")
	}
	if CleanDictationFillers("那个方案不错") != "那个方案不错" {
		t.Fatalf("meaningful 那个方案不错 must not be stripped")
	}
	if CleanDictationFillers("   ") != "" {
		t.Fatalf("expected empty string for whitespace")
	}
}

func TestNormalizeForSpeech(t *testing.T) {
	raw := "## 修复说明\n\n我改了 `/Users/penghao/Desktop/devops/agy-pet/daemon/internal/server/voice_handlers.go` 文件。\n详情看 https://example.com/docs/voice?v=1 和 [官方文档](https://docs.example.com/a)。\n```go\nfunc main() { fmt.Println(\"hi\") }\n```\n- 第一步：**重启服务**\n- 第二步：运行 `go test ./...`"
	got := NormalizeForSpeech(raw)

	for _, forbidden := range []string{"##", "```", "func main", "https://", "/Users/penghao", "**", "- 第一步"} {
		if strings.Contains(got, forbidden) {
			t.Errorf("NormalizeForSpeech leaked %q in: %q", forbidden, got)
		}
	}
	for _, want := range []string{"voice_handlers.go", "这个链接", "官方文档", "重启服务"} {
		if !strings.Contains(got, want) {
			t.Errorf("NormalizeForSpeech missing %q in: %q", want, got)
		}
	}

	// Code-only input falls back to concise spoken cue
	onlyCode := "```python\nprint(123)\n```"
	if res := NormalizeForSpeech(onlyCode); res == "" || strings.Contains(res, "print(123)") {
		t.Fatalf("unexpected code-only normalization: %q", res)
	}

	// Duplicate/mixed punctuation preserves sentence-ending periods (。。 / ，。 / 。， -> 。)
	cases := map[string]string{
		"完成了。。下一步继续": "完成了。下一步继续",
		"完成了，。下一步继续": "完成了。下一步继续",
		"完成了。，下一步继续": "完成了。下一步继续",
		"先看这里，，再看那里": "先看这里，再看那里",
	}
	for in, want := range cases {
		if actual := NormalizeForSpeech(in); actual != want {
			t.Errorf("NormalizeForSpeech(%q) = %q, want %q", in, actual, want)
		}
	}
}

func TestHomophoneGroupsHaveNoDuplicatesAndMatchMergedTerms(t *testing.T) {
	seen := make(map[rune]string)
	for _, grp := range zhHomophoneGroups {
		for _, r := range grp {
			if prev, dup := seen[r]; dup {
				t.Fatalf("duplicate rune %q across homophone groups %q and %q", string(r), prev, grp)
			}
			seen[r] = grp
		}
	}

	got1, n1 := CorrectTranscript("帮我检查配制", []string{"配置"})
	if n1 == 0 || got1 != "帮我检查配置" {
		t.Fatalf("expected 配制 -> 配置 via merged group, got %q (n=%d)", got1, n1)
	}
	got2, n2 := CorrectTranscript("重新构健项目", []string{"构建"})
	if n2 == 0 || got2 != "重新构建项目" {
		t.Fatalf("expected 构健 -> 构建 via merged group, got %q (n=%d)", got2, n2)
	}
}
