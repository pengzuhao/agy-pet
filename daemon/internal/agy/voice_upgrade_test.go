package agy

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func TestNaturalSentenceSplitterNoFourCharChopAndCap(t *testing.T) {
	sp := NewNaturalSentenceSplitter(10, 60)

	// Short 4-char comma must NOT hard-chop!
	if got := sp.Feed("嗯嗯，"); len(got) != 0 {
		t.Fatalf("expected no 4-char comma chop, got %v", got)
	}
	// First clause reaches >= 10 runes at comma -> early split for low TTFA.
	got1 := sp.Feed("我刚帮你看了一下日志，")
	if len(got1) != 1 || got1[0] != "嗯嗯，我刚帮你看了一下日志，" {
		t.Fatalf("expected early first-clause comma split, got %v", got1)
	}
	// Subsequent clause with comma (<42 runes) should NOT chop on comma; waits for strong punctuation.
	if got := sp.Feed("发现超时配置太短，"); len(got) != 0 {
		t.Fatalf("expected subsequent clause not to chop on short comma, got %v", got)
	}
	got2 := sp.Feed("已经改好了。")
	if len(got2) != 1 || got2[0] != "发现超时配置太短，已经改好了。" {
		t.Fatalf("expected strong punctuation split, got %v", got2)
	}

	// Per-turn spoken rune cap protects against runaway monologues.
	spCap := NewNaturalSentenceSplitter(10, 20)
	var all []string
	all = append(all, spCap.Feed("第一句话刚好超过十个字，第二句话会触发单轮语音字数封顶保护机制不会被完整念出来。")...)
	if rem := spCap.Flush(); rem != "" {
		all = append(all, rem)
	}
	if !spCap.Capped() {
		t.Fatal("expected splitter to report Capped()==true")
	}
	totalRunes := len([]rune(strings.Join(all, "")))
	if totalRunes > 20 {
		t.Fatalf("expected total runes <= 20, got %d (%v)", totalRunes, all)
	}
}

func TestSplitSpeechClausesReportPacking(t *testing.T) {
	// 1. Typical multi-sentence report (<= 90 runes) stays a single coherent clause.
	shortReport := "主人，后台任务已经全部跑完啦！一共修复了三个配置超时问题，还补齐了完整的回归测试。现在所有检查项都变绿了，你可以直接合入代码哦。"
	if rc := len([]rune(shortReport)); rc > 90 || rc < 50 {
		t.Fatalf("test fixture unexpected rune count: %d", rc)
	}
	gotShort := SplitSpeechClauses(shortReport, 90)
	if len(gotShort) != 1 || gotShort[0] != shortReport {
		t.Fatalf("expected single clause for <=90 rune report, got %d clauses: %#v", len(gotShort), gotShort)
	}

	// 2. Longer multi-sentence report (> 90 runes) splits cleanly on strong sentence boundaries
	//    and packs adjacent sentences up to maxRunes instead of fragmenting every sentence.
	s1 := "主人，这次后台全量重构和回归验证都已经顺利完成了！"
	s2 := "我先排查并修复了播报切分过细导致的停顿和断流问题，接着把整段音频缓冲和下一段预合成链路也补齐了。"
	s3 := "刚才跑完了全部四十二个自动化单元测试，目前零报错零警告，你可以随时验收啦。"
	longReport := s1 + s2 + s3
	if rc := len([]rune(longReport)); rc <= 90 {
		t.Fatalf("expected longReport > 90 runes, got %d", rc)
	}
	gotLong := SplitSpeechClauses(longReport, 90)
	if len(gotLong) != 2 {
		t.Fatalf("expected 2 packed clauses for >90 rune report, got %d: %#v", len(gotLong), gotLong)
	}
	if gotLong[0] != s1+s2 || gotLong[1] != s3 {
		t.Fatalf("unexpected strong-boundary packing:\n  got[0]=%q\n  got[1]=%q", gotLong[0], gotLong[1])
	}

	// 3. Long single sentence (> 90 runes) without strong punctuation splits at commas and packs cleanly.
	commaReport := "第一阶段先把历史日志里的所有超时和重试请求全部归类整理好，第二阶段针对语音流式播报通道补齐了完整的整段缓冲与大分片队列保护，第三阶段仔细验证了并发打断与流式失败时的缓存降级回退逻辑，第四阶段也确认了全部自动化测试稳定通过。"
	if rc := len([]rune(commaReport)); rc <= 90 {
		t.Fatalf("expected commaReport > 90 runes, got %d", rc)
	}
	gotComma := SplitSpeechClauses(commaReport, 90)
	if len(gotComma) != 2 {
		t.Fatalf("expected 2 clauses for long comma-separated report, got %d: %#v", len(gotComma), gotComma)
	}
	for i, c := range gotComma {
		if rc := len([]rune(c)); rc > 90 {
			t.Fatalf("clause %d exceeded maxRunes=90 (%d runes): %q", i, rc, c)
		}
	}
}

func TestDetectVerbosityCommand(t *testing.T) {
	cases := []struct {
		in       string
		wantLvl  string
		wantText bool
	}{
		{"一句话告诉我结果", "L0", false},
		{"简短点说重点", "L1", false},
		{"请分点说一下原因", "L2", false},
		{"展开说说怎么排查这个问题", "L3", false},
		{"详细讲讲 K8s 调度", "L3", false},
		{"只看文字别念了", "L3", true},
		{"今天天气真好呀", "", false},
	}
	for _, tc := range cases {
		lvl, to := DetectVerbosityCommand(tc.in)
		if lvl != tc.wantLvl || to != tc.wantText {
			t.Errorf("DetectVerbosityCommand(%q) = (%q, %v), want (%q, %v)", tc.in, lvl, to, tc.wantLvl, tc.wantText)
		}
	}
}

func TestDualTrackReplyParsingAndStreamingIsolation(t *testing.T) {
	// 1. Structured L3 dual-track streaming: [CARD] markdown must NEVER leak into TTS onTextDelta!
	cb := NewCompanionBrainWithBackend(&mockCompanionBackend{
		convID: "conv-l3",
		chunks: []string{
			"[LEVEL:", "L3]\n[VOI", "CE] 帮你整理好三步排查方案啦，",
			"详细命令放卡片里了。\n[CA", "RD]\n## 排查步骤\n```bash\nkubectl logs pod-1\n```",
		},
	})
	defer cb.Close()

	var streamed strings.Builder
	reply, err := cb.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{VoiceVerbosity: model.VoiceVerbosityAuto, Now: time.Now()},
		"详细讲讲怎么查 Pod 日志",
		nil,
		func(delta string) {
			streamed.WriteString(delta)
		},
	)
	if err != nil {
		t.Fatalf("ChatWithContext failed: %v", err)
	}
	if reply.Level != "L3" || !reply.HasCard || reply.CardTitle != "排查步骤" {
		t.Fatalf("unexpected dual-track reply metadata: %+v", reply)
	}
	if strings.Contains(streamed.String(), "kubectl") || strings.Contains(streamed.String(), "[CARD]") || strings.Contains(streamed.String(), "[LEVEL:") {
		t.Fatalf("card markdown or control tags leaked into TTS stream: %q", streamed.String())
	}
	if !strings.Contains(streamed.String(), "帮你整理好三步排查方案啦") {
		t.Fatalf("missing voice summary in stream: %q", streamed.String())
	}
	if !strings.Contains(reply.CardMarkdown, "kubectl logs pod-1") {
		t.Fatalf("missing card markdown body: %q", reply.CardMarkdown)
	}

	// 2. Text-only voice command suppresses all TTS delta emission and produces a card.
	cbTextOnly := NewCompanionBrainWithBackend(&mockCompanionBackend{
		convID: "conv-textonly",
		chunks: []string{"这是纯文字回复内容，不需要朗读出来。"},
	})
	defer cbTextOnly.Close()

	var textOnlyStream strings.Builder
	rTO, err := cbTextOnly.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{VoiceVerbosity: model.VoiceVerbosityAuto, Now: time.Now()},
		"别念了只看文字告诉我步骤",
		nil,
		func(delta string) { textOnlyStream.WriteString(delta) },
	)
	if err != nil {
		t.Fatalf("text_only chat failed: %v", err)
	}
	if !rTO.TextOnly || !rTO.HasCard || textOnlyStream.Len() != 0 {
		t.Fatalf("expected textOnly with card and 0 TTS delta, got reply=%+v stream=%q", rTO, textOnlyStream.String())
	}

	// 3. Plain-text backward compatibility (no tags, no code block)
	plain := ParseDualTrackReply("搞定啦！")
	if plain.Level != "L0" || plain.HasCard || plain.VoiceText != "搞定啦！" {
		t.Fatalf("unexpected plain L0 parse: %+v", plain)
	}
}

func TestTruncateLastAssistantTurnOnBargeIn(t *testing.T) {
	memFile := t.TempDir() + "/memory.json"
	cb := NewCompanionBrainWithBackend(&mockCompanionBackend{
		convID: "conv-barge",
		chunks: []string{"今天天气特别好，适合写代码顺便喝一杯冰美式再跑一遍所有单测。"},
	})
	cb.EnablePersistentMemory(memFile)
	defer cb.Close()

	if _, err := cb.Chat(context.Background(), "persona", "", "今天适合干嘛", nil, nil); err != nil {
		t.Fatal(err)
	}

	// 1. Truncate by explicit spokenChars
	if !cb.TruncateLastAssistantTurn(10, 0, "") {
		t.Fatal("expected TruncateLastAssistantTurn to return true")
	}
	turns := cb.MemoryTurns()
	if len(turns) != 1 || turns[0].Assistant != "今天天气特别好，适合 [interrupted]" {
		t.Fatalf("unexpected truncated memory by spokenChars: %+v", turns)
	}

	// 2. Truncate by partialText (highest precedence)
	if !cb.TruncateLastAssistantTurn(5, 1000, "今天天气特别好") {
		t.Fatal("expected partialText truncation to succeed")
	}
	turns = cb.MemoryTurns()
	if turns[0].Assistant != "今天天气特别好 [interrupted]" {
		t.Fatalf("unexpected truncated memory by partialText: %+v", turns)
	}

	// 3. Reload from disk confirms persistence
	cb2 := NewCompanionBrainWithBackend(&mockCompanionBackend{})
	cb2.EnablePersistentMemory(memFile)
	defer cb2.Close()
	reloaded := cb2.MemoryTurns()
	if len(reloaded) != 1 || reloaded[0].Assistant != "今天天气特别好 [interrupted]" {
		t.Fatalf("expected persisted interrupted turn, got %+v", reloaded)
	}
}

type blockingBackend struct {
	started chan struct{}
	release chan struct{}
	reply   string
}

func (b *blockingBackend) SendTurn(ctx context.Context, _ string, onDelta func(string)) (string, error) {
	if b.started != nil {
		close(b.started)
	}
	select {
	case <-b.release:
	case <-ctx.Done():
		return "", ctx.Err()
	}
	onDelta(b.reply)
	return "blk-conv", nil
}
func (b *blockingBackend) Close() {}

func TestSummaryBackendDoesNotBlockForegroundChat(t *testing.T) {
	chatB := &mockCompanionBackend{convID: "chat-1", chunks: []string{"秒回前台聊天！"}}
	sumB := &blockingBackend{
		started: make(chan struct{}),
		release: make(chan struct{}),
		reply:   "后台任务摘要完成",
	}
	cb := NewCompanionBrainWithBackend(chatB)
	cb.SetSummaryBackend(sumB)
	defer cb.Close()

	sumDone := make(chan error, 1)
	go func() {
		_, err := cb.SummarizeTaskReport(context.Background(), TaskReportSummaryRequest{
			RawOutput: "测试输出内容",
		})
		sumDone <- err
	}()

	<-sumB.started

	// Foreground chat must finish immediately even while background SummarizeTaskReport is blocked!
	start := time.Now()
	reply, err := cb.Chat(context.Background(), "persona", "", "在吗", nil, nil)
	if err != nil {
		t.Fatalf("foreground chat failed: %v", err)
	}
	if time.Since(start) > 250*time.Millisecond || reply.SpokenText != "秒回前台聊天！" {
		t.Fatalf("foreground chat blocked or wrong reply: dur=%v reply=%+v", time.Since(start), reply)
	}

	close(sumB.release)
	if err := <-sumDone; err != nil {
		t.Fatalf("background summary failed: %v", err)
	}
}

func TestDirectLLMBackendDisabledByDefaultAndStreamCancel(t *testing.T) {
	var hits atomic.Int32
	client := handlerClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = w.Write([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}\n\n"))
		_, _ = w.Write([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"世界\"}}]}\n\n"))
		_, _ = w.Write([]byte("data: [DONE]\n\n"))
	}))

	// 1. Disabled by default: zero external requests
	disabled := NewDirectLLMBackend(func() model.DirectLLMConfig {
		return model.DirectLLMConfig{Enabled: false, BaseURL: "https://api.example.com/v1", APIKey: "sk-123"}
	}, client)
	if disabled.Enabled() {
		t.Fatal("expected disabled direct LLM")
	}
	if _, err := disabled.SendTurn(context.Background(), "hi", nil); err == nil || hits.Load() != 0 {
		t.Fatalf("expected error and 0 hits when disabled, err=%v hits=%d", err, hits.Load())
	}

	// 2. Enabled: streams deltas cleanly
	enabled := NewDirectLLMBackend(func() model.DirectLLMConfig {
		return model.DirectLLMConfig{Enabled: true, BaseURL: "https://api.example.com/v1", APIKey: "sk-123", Model: "test-model"}
	}, client)
	var out strings.Builder
	if _, err := enabled.SendTurn(context.Background(), "hi", func(d string) { out.WriteString(d) }); err != nil {
		t.Fatalf("enabled DirectLLM SendTurn failed: %v", err)
	}
	if out.String() != "你好世界" || hits.Load() != 1 {
		t.Fatalf("unexpected direct LLM output: %q hits=%d", out.String(), hits.Load())
	}

	// 3. Immediate ctx.Cancel() stops stream cleanly
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		flusher, _ := w.(http.Flusher)
		_, _ = w.Write([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"开始\"}}]}\n\n"))
		if flusher != nil {
			flusher.Flush()
		}
		<-r.Context().Done()
	}))
	defer ts.Close()

	cancelable := NewDirectLLMBackend(func() model.DirectLLMConfig {
		return model.DirectLLMConfig{Enabled: true, BaseURL: ts.URL, APIKey: "sk-123"}
	}, ts.Client())

	ctx, cancel := context.WithCancel(context.Background())
	var partial strings.Builder
	_, err := cancelable.SendTurn(ctx, "hi", func(d string) {
		partial.WriteString(d)
		cancel()
	})
	if err == nil || partial.String() != "开始" {
		t.Fatalf("expected context cancellation after first delta, got err=%v partial=%q", err, partial.String())
	}
}

func TestDirectLLMURLValidationAndClientTimeout(t *testing.T) {
	badURLs := []string{
		"",
		"file:///etc/passwd",
		"ftp://api.example.com/v1",
		"http://169.254.169.254/latest/meta-data",
		"http://metadata.google.internal/v1",
		"https://user:pass@api.example.com/v1",
		"https://api.example.com/v1?x=1",
	}
	for _, u := range badURLs {
		d := NewDirectLLMBackend(func() model.DirectLLMConfig {
			return model.DirectLLMConfig{Enabled: true, BaseURL: u, APIKey: "sk-123"}
		}, nil)
		if d.Enabled() {
			t.Errorf("expected invalid DirectLLM URL %q to report Enabled()==false", u)
		}
		if _, err := d.SendTurn(context.Background(), "hi", nil); err == nil {
			t.Errorf("expected invalid DirectLLM URL %q to fail SendTurn", u)
		}
	}

	ok := NewDirectLLMBackend(func() model.DirectLLMConfig {
		return model.DirectLLMConfig{Enabled: true, BaseURL: "https://api.example.com/v1", APIKey: "sk-123"}
	}, nil)
	if ok.client == nil || ok.client.Timeout <= 0 {
		t.Fatalf("expected DirectLLM default client to enforce overall timeout, got %+v", ok.client)
	}
}

func TestCompanionRecordMemoryTurnNoDuplicateOnBargeInRace(t *testing.T) {
	var bargeTriggered atomic.Bool
	var cb *CompanionBrain
	cb = NewCompanionBrainWithBackend(&funcBackend{
		send: func(ctx context.Context, _ string, onDelta func(string)) (string, error) {
			onDelta("这是完整的回复内容")
			// Simulate barge-in racing right before ChatWithContext calls recordMemoryTurn!
			if !bargeTriggered.Swap(true) {
				cb.TruncateLastAssistantTurn(4, 500, "这是完整")
			}
			return "conv-race", nil
		},
	})
	defer cb.Close()

	if _, err := cb.Chat(context.Background(), "persona", "", "测试竞态", nil, nil); err != nil {
		t.Fatalf("Chat returned unexpected err: %v", err)
	}
	turns := cb.MemoryTurns()
	if len(turns) != 1 {
		t.Fatalf("expected exactly 1 memory turn (no duplicate on barge-in race), got %d: %+v", len(turns), turns)
	}
	if !strings.Contains(turns[0].Assistant, "[interrupted]") {
		t.Fatalf("expected interrupted turn preserved, got %+v", turns[0])
	}
}

type funcBackend struct {
	send func(ctx context.Context, prompt string, onDelta func(string)) (string, error)
}

func (f *funcBackend) SendTurn(ctx context.Context, prompt string, onDelta func(string)) (string, error) {
	return f.send(ctx, prompt, onDelta)
}
func (f *funcBackend) Close() {}

func TestPersistentAGYProcessReapsOnBargeInWithFullBuffer(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script test is unix-only")
	}
	script := filepath.Join(t.TempDir(), "fake-agy.sh")
	// Read one line from stdin, emit 120 NDJSON deltas (exceeding 64-line linesCh buffer), then sleep.
	src := "#!/bin/sh\nread line\ni=0\nwhile [ $i -lt 120 ]; do\n  echo '{\"event\":\"step_update\",\"step_update\":{\"step_type\":\"agent_response\",\"text_delta\":\"x\"}}'\n  i=$((i+1))\ndone\nsleep 10\n"
	if err := os.WriteFile(script, []byte(src), 0o755); err != nil {
		t.Fatal(err)
	}
	proc := newPersistentAGYProcess(script, nil)
	defer proc.Close()

	ctx, cancel := context.WithCancel(context.Background())
	_, err := proc.SendTurn(ctx, "hello", func(delta string) {
		// Cancel immediately after first delta while child continues flooding >64 lines!
		cancel()
	})
	if err == nil {
		t.Fatal("expected context canceled error")
	}

	// Verify stopCh unblocked reader goroutine cleanly and process was detached (no hang/zombie).
	time.Sleep(150 * time.Millisecond)
	if proc.isRunning() {
		t.Fatal("expected persistentAGYProcess to detach and tear down cleanly after barge-in")
	}
}

func TestCompanionBrainDiscardInFlightTurnAvoidsMemoryPollution(t *testing.T) {
	started := make(chan struct{})
	backend := &funcBackend{
		send: func(ctx context.Context, prompt string, onDelta func(string)) (string, error) {
			close(started)
			<-ctx.Done()
			return "", ctx.Err()
		},
	}
	cb := NewCompanionBrainWithBackend(backend)
	ctx, cancel := context.WithCancel(context.Background())

	done := make(chan error, 1)
	go func() {
		_, err := cb.Chat(ctx, "persona", "", "帮我查一下", nil, nil)
		done <- err
	}()

	<-started
	if !cb.DiscardInFlightTurn() {
		t.Fatal("expected DiscardInFlightTurn to return true for active unplayed turn")
	}
	cancel()
	<-done

	if turns := cb.MemoryTurns(); len(turns) != 0 {
		t.Fatalf("expected 0 memory turns after thinking_supplement discard (no [interrupted] pollution), got %+v", turns)
	}
}

func TestCompanionBrainMemoryBlockTrimmingAndCap(t *testing.T) {
	cb := NewCompanionBrainWithBackend(&funcBackend{})
	longReply := strings.Repeat("测", 240)
	for i := 0; i < 12; i++ {
		cb.mu.Lock()
		cb.inFlightRecorded = false
		cb.mu.Unlock()
		cb.recordMemoryTurn(context.Background(), time.Now(), "小宠", fmt.Sprintf("问题%d", i), longReply)
	}
	block := cb.formatRecentMemoryBlock(8)
	if strings.Contains(block, "问题0") || strings.Contains(block, "问题3") {
		t.Fatalf("expected memory block capped to latest 8 turns, got: %s", block)
	}
	if !strings.Contains(block, "问题11") {
		t.Fatalf("expected latest turn included in memory block, got: %s", block)
	}
	if strings.Contains(block, strings.Repeat("测", 200)) {
		t.Fatalf("expected long assistant reply truncated to <=160 runes, got: %s", block)
	}
}

func TestPersistentAGYProcessRotatesAfterMaxTurns(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script test is unix-only")
	}
	script := filepath.Join(t.TempDir(), "fake-agy-rotate.sh")
	src := "#!/bin/sh\nwhile read line; do\n  echo '{\"event\":\"result\",\"result\":{\"response\":\"ok\"}}'\ndone\n"
	if err := os.WriteFile(script, []byte(src), 0o755); err != nil {
		t.Fatal(err)
	}
	proc := newPersistentAGYProcess(script, nil)
	proc.maxTurns = 2
	defer proc.Close()

	if _, err := proc.SendTurn(context.Background(), "turn1", nil); err != nil {
		t.Fatalf("turn1 failed: %v", err)
	}
	if !proc.isRunning() {
		t.Fatal("expected subprocess still alive after turn 1 (< maxTurns)")
	}
	if _, err := proc.SendTurn(context.Background(), "turn2", nil); err != nil {
		t.Fatalf("turn2 failed: %v", err)
	}
	time.Sleep(100 * time.Millisecond)
	if proc.isRunning() {
		t.Fatal("expected subprocess rotated/detached cleanly after reaching maxTurns=2")
	}
	// Turn 3 must seamlessly spawn a fresh subprocess.
	if _, err := proc.SendTurn(context.Background(), "turn3", nil); err != nil {
		t.Fatalf("turn3 after rotation failed: %v", err)
	}
}
