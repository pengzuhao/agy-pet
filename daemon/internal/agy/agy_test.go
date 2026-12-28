package agy

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func handlerClient(h http.Handler) *http.Client {
	return &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			resp := rec.Result()
			if resp.Body == nil {
				resp.Body = io.NopCloser(strings.NewReader(""))
			}
			return resp, nil
		}),
	}
}

func TestLSCreateConversationAndCSRFRedaction(t *testing.T) {
	var gotProto, gotCSRF string
	var gotBody map[string]any

	client := handlerClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/product.v1.ConversationService/CreateConversation" {
			http.NotFound(w, r)
			return
		}
		gotProto = r.Header.Get("Connect-Protocol-Version")
		gotCSRF = r.Header.Get("x-antigravity-csrf-token")
		if err := json.NewDecoder(r.Body).Decode(&gotBody); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"conversation":{"id":"conv-app-123"}}`))
	}))

	d := NewDispatcher("agy", client)
	secretToken := "super-secret-csrf-token-999"
	d.UpdateLSContext("127.0.0.1:42100", secretToken, "proj-42")
	if !d.LSConnected() {
		t.Fatal("expected LSConnected() == true")
	}

	// Ensure LSContext.String() never leaks CSRF token.
	if strings.Contains(d.lsCtx.String(), secretToken) {
		t.Fatalf("LSContext.String leaked CSRF token: %s", d.lsCtx.String())
	}

	route, convID, err := d.Dispatch(context.Background(), "帮我给 daemon 模块补个单测", "app_sidebar")
	if err != nil {
		t.Fatalf("Dispatch failed: %v", err)
	}
	if route != "dispatch_app" || convID != "conv-app-123" {
		t.Fatalf("expected (dispatch_app, conv-app-123), got (%q, %q)", route, convID)
	}
	if gotProto != "1" || gotCSRF != secretToken {
		t.Fatalf("unexpected headers: proto=%q csrf=%q", gotProto, gotCSRF)
	}
	if gotBody["projectId"] != "proj-42" {
		t.Fatalf("expected projectId proj-42, got %v", gotBody["projectId"])
	}
	if gotBody["model"] != DefaultLSModel {
		t.Fatalf("expected default model %q, got %v", DefaultLSModel, gotBody["model"])
	}
	prompts, ok := gotBody["prompt"].([]any)
	if !ok || len(prompts) != 1 {
		t.Fatalf("expected prompt array of length 1, got %#v", gotBody["prompt"])
	}
}

func TestLSCreateConversationModelConfigurable(t *testing.T) {
	var sentModels []string
	client := handlerClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if m, ok := body["model"].(string); ok {
			sentModels = append(sentModels, m)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"conversation":{"id":"conv-model-test"}}`))
	}))

	// 1. Default when AGYPET_LS_MODEL is unset -> "pro"
	t.Setenv("AGYPET_LS_MODEL", "")
	d := NewDispatcher("agy", client)
	d.UpdateLSContext("127.0.0.1:42100", "tok", "proj")
	if _, err := d.CreateConversation(context.Background(), "t", "p"); err != nil {
		t.Fatalf("CreateConversation default failed: %v", err)
	}

	// 2. Env var AGYPET_LS_MODEL overrides default
	t.Setenv("AGYPET_LS_MODEL", "gemini-2.5-flash")
	dEnv := NewDispatcher("agy", client)
	dEnv.UpdateLSContext("127.0.0.1:42100", "tok", "proj")
	if _, err := dEnv.CreateConversation(context.Background(), "t", "p"); err != nil {
		t.Fatalf("CreateConversation env override failed: %v", err)
	}

	// 3. Explicit SetModel overrides env var
	dEnv.SetModel("claude-sonnet")
	if _, err := dEnv.CreateConversation(context.Background(), "t", "p"); err != nil {
		t.Fatalf("CreateConversation SetModel override failed: %v", err)
	}

	wants := []string{"pro", "gemini-2.5-flash", "claude-sonnet"}
	if len(sentModels) != len(wants) {
		t.Fatalf("expected %d requests, got %d (%v)", len(wants), len(sentModels), sentModels)
	}
	for i := range wants {
		if sentModels[i] != wants[i] {
			t.Errorf("request %d: got model %q, want %q", i, sentModels[i], wants[i])
		}
	}
}

func TestDispatchRequiresLSAndNeverFallsBackToCLI(t *testing.T) {
	d := NewDispatcher("agy", nil)
	// Explicitly clear any inherited env.
	d.mu.Lock()
	d.lsCtx = LSContext{}
	d.mu.Unlock()

	route, convID, err := d.Dispatch(context.Background(), "跑一下单测", "app_sidebar")
	if err == nil {
		t.Fatalf("expected ErrLSNotConnected when LS unavailable, got route=%q convID=%q", route, convID)
	}
	if route != "dispatch_app" || convID != "" {
		t.Fatalf("unexpected result: route=%q convID=%q err=%v", route, convID, err)
	}
}

func TestUpdateLSContextLoopbackOnlyAndClearsTokenOnAddressChange(t *testing.T) {
	d := NewDispatcher("agy", nil)
	d.mu.Lock()
	d.lsCtx = LSContext{}
	d.mu.Unlock()

	// Seed valid loopback LS context with secret CSRF token.
	if !d.UpdateLSContext("127.0.0.1:42100", "real-secret-token", "proj-1") {
		t.Fatal("expected initial loopback LS update to succeed")
	}
	if !d.LSConnected() {
		t.Fatal("expected LSConnected() == true after valid loopback update")
	}

	// Non-loopback / SSRF addresses must be rejected without modifying stored address or token.
	badAddrs := []string{
		"https://evil.example.com",
		"http://169.254.169.254",
		"http://10.0.0.1:8080",
		"http://localhost.evil.com:42100",
		"http://127.0.0.1.evil.com:42100",
		"http://127.0.0.1@evil.example.com:42100",
		"http://127.0.0.1:42100/extra/path",
		"http://127.0.0.1:42100?q=1",
		"ftp://127.0.0.1:42100",
	}
	for _, addr := range badAddrs {
		if d.UpdateLSContext(addr, "", "") {
			t.Fatalf("expected non-loopback address %q to be rejected", addr)
		}
		if d.UpdateLSContext(addr, "attacker-tok", "proj-evil") {
			t.Fatalf("expected non-loopback address %q with token to be rejected", addr)
		}
	}
	if !d.LSConnected() || d.lsCtx.LSAddress != "127.0.0.1:42100" || d.lsCtx.csrfToken != "real-secret-token" {
		t.Fatalf("rejected updates mutated LSContext: addr=%q hasTok=%v", d.lsCtx.LSAddress, d.lsCtx.csrfToken != "")
	}

	// Switching to a different loopback address without a new csrfToken MUST clear old csrfToken.
	if !d.UpdateLSContext("http://localhost:42101", "", "") {
		t.Fatal("expected loopback address change to succeed")
	}
	if d.LSConnected() {
		t.Fatal("expected LSConnected() == false after address change without new csrfToken")
	}
	if d.lsCtx.csrfToken != "" {
		t.Fatal("old csrfToken must be cleared when LS address changes without a new token")
	}

	// IPv6 loopback with fresh token is accepted.
	if !d.UpdateLSContext("http://[::1]:42102", "fresh-v6-token", "proj-2") {
		t.Fatal("expected IPv6 loopback update to succeed")
	}
	if !d.LSConnected() {
		t.Fatal("expected LSConnected() == true for IPv6 loopback with fresh token")
	}
}

func TestSentenceSplitter(t *testing.T) {
	sp := NewSentenceSplitter(6)
	var got []string
	got = append(got, sp.Feed("哼，")...) // only 2 runes -> wait
	got = append(got, sp.Feed("才不是特意来陪你的呢！")...)
	got = append(got, sp.Feed("不过你累了的话，")...)
	got = append(got, sp.Feed("可以摸摸我的头喵")...)
	if rem := sp.Flush(); rem != "" {
		got = append(got, rem)
	}

	expected := []string{
		"哼，才不是特意来陪你的呢！",
		"不过你累了的话，",
		"可以摸摸我的头喵",
	}
	if len(got) != len(expected) {
		t.Fatalf("expected %d clauses %v, got %d %v", len(expected), expected, len(got), got)
	}
	for i := range expected {
		if got[i] != expected[i] {
			t.Errorf("clause %d: expected %q, got %q", i, expected[i], got[i])
		}
	}
}

type mockCompanionBackend struct {
	convID string
	chunks []string
}

func (m *mockCompanionBackend) SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	for _, ch := range m.chunks {
		if ctx.Err() != nil {
			return m.convID, ctx.Err()
		}
		onDelta(ch)
	}
	return m.convID, nil
}
func (m *mockCompanionBackend) Close() {}

func TestCompanionBrainRoutingAndAntiLoop(t *testing.T) {
	// 1) Dispatch routing
	cb := NewCompanionBrainWithBackend(&mockCompanionBackend{
		convID: "companion-conv-1",
		chunks: []string{"[DISPATCH] ", "给 daemon 补单测\n", "收到啦主人，", "我这就去给你开新会话喵！"},
	})
	defer cb.Close()

	var routeName string
	var routePrompt string
	var streamed strings.Builder
	reply, err := cb.Chat(
		context.Background(),
		"persona prompt",
		"idle",
		"帮我给 daemon 补单测",
		func(route string, dispatchPrompt string) {
			routeName = route
			routePrompt = dispatchPrompt
		},
		func(delta string) {
			streamed.WriteString(delta)
		},
	)
	if err != nil {
		t.Fatalf("Chat failed: %v", err)
	}
	if routeName != "dispatch" || !reply.IsDispatch || routePrompt != "给 daemon 补单测" {
		t.Fatalf("expected dispatch route, got route=%q dispatch=%v prompt=%q", routeName, reply.IsDispatch, routePrompt)
	}
	if streamed.String() != "收到啦主人，我这就去给你开新会话喵！" {
		t.Fatalf("unexpected spoken stream: %q", streamed.String())
	}

	// 2) Anti-self-loop check
	if !cb.IsOwnHook("companion-conv-1", "/tmp/antigravity-cli/t.jsonl", "") {
		t.Fatal("expected known companion convID to be filtered")
	}
	if !cb.IsOwnHook("companion-conv-new", "/home/u/.gemini/antigravity-cli/t.jsonl", CompanionPromptMarker+"\nhello") {
		t.Fatal("expected first-turn companion hook with marker to be filtered")
	}
	// Newly seen companion convID should now also be remembered without marker.
	if !cb.IsOwnHook("companion-conv-new", "/home/u/.gemini/antigravity-cli/t.jsonl", "") {
		t.Fatal("expected newly registered companion convID to stay filtered")
	}
	// Normal user CLI session must NOT be filtered!
	if cb.IsOwnHook("user-cli-conv-99", "/home/u/.gemini/antigravity-cli/t.jsonl", "帮我修个bug") {
		t.Fatal("user CLI session must not be falsely filtered")
	}
}

type blockingCompanionBackend struct {
	started chan struct{}
	release chan struct{}
	convID  string
}

func (b *blockingCompanionBackend) SendTurn(ctx context.Context, _ string, onDelta func(string)) (string, error) {
	close(b.started)
	select {
	case <-b.release:
	case <-ctx.Done():
		return "", ctx.Err()
	}
	if onDelta != nil {
		onDelta("总结完成啦")
	}
	return b.convID, nil
}
func (b *blockingCompanionBackend) Close() {}

func TestCompanionIsOwnHookHardening(t *testing.T) {
	cb := NewCompanionBrainWithBackend(&mockCompanionBackend{convID: "comp-hard-1", chunks: []string{"[CHAT] ok"}})
	defer cb.Close()

	// 1) CompanionPromptMarker or TaskReportSummaryMarker in lastUserInput matches even without "antigravity-cli/" path.
	if !cb.IsOwnHook("comp-no-cli-path", "/tmp/other/transcript.jsonl", CompanionPromptMarker+"\n你好") {
		t.Fatal("expected CompanionPromptMarker to match regardless of transcriptPath")
	}
	if !cb.IsOwnHook("comp-no-cli-path", "", "") {
		t.Fatal("expected convID recorded from marker match to stay filtered")
	}
	if !cb.IsOwnHook("comp-sum-1", "", TaskReportSummaryMarker+"\n总结") {
		t.Fatal("expected TaskReportSummaryMarker to match regardless of transcriptPath")
	}

	// 2) Empty/truncated lastUserInput on Stop hook is still caught by reading validated transcriptPath under ~/.gemini/.
	home := t.TempDir()
	t.Setenv("HOME", home)
	cliDir := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "conv-1")
	if err := os.MkdirAll(cliDir, 0o755); err != nil {
		t.Fatal(err)
	}
	ownTranscript := filepath.Join(cliDir, "own.jsonl")
	if err := os.WriteFile(ownTranscript, []byte(`{"type":"USER_MESSAGE","content":"`+CompanionPromptMarker+`\n`+TaskReportSummaryMarker+`\n请总结"}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !cb.IsOwnHook("comp-from-disk", ownTranscript, "") {
		t.Fatal("expected IsOwnHook to detect companion marker inside transcript file when lastUserInput is empty")
	}
	if !cb.IsOwnHook("comp-from-disk", "", "") {
		t.Fatal("expected convID detected from transcript file to be cached")
	}

	// Out-of-scope file outside ~/.gemini/ must NOT be opened/read by inspectTranscriptForCompanionMarker.
	outsideTranscript := filepath.Join(t.TempDir(), "outside.jsonl")
	if err := os.WriteFile(outsideTranscript, []byte(`{"type":"USER_MESSAGE","content":"`+CompanionPromptMarker+`\nsecret"}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if cb.IsOwnHook("outside-conv", outsideTranscript, "") {
		t.Fatal("out-of-scope transcript outside ~/.gemini/ must NOT be read by IsOwnHook")
	}

	// Normal user transcript on disk with empty lastUserInput MUST NOT be falsely filtered.
	userTranscript := filepath.Join(cliDir, "user.jsonl")
	if err := os.WriteFile(userTranscript, []byte(`{"type":"USER_MESSAGE","content":"帮我重构 Go HTTP handler"}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if cb.IsOwnHook("user-disk-conv", userTranscript, "") {
		t.Fatal("normal user transcript without companion marker must NOT be filtered")
	}

	// 3) Race guard: Stop hook from in-flight SummarizeTaskReport arrives BEFORE stdout convID,
	//    with empty lastUserInput and non-existent/unflushed antigravity-cli transcript path.
	blk := &blockingCompanionBackend{
		started: make(chan struct{}),
		release: make(chan struct{}),
		convID:  "comp-race-conv",
	}
	cbRace := NewCompanionBrainWithBackend(blk)
	defer cbRace.Close()

	doneCh := make(chan error, 1)
	go func() {
		_, err := cbRace.SummarizeTaskReport(context.Background(), TaskReportSummaryRequest{
			RawOutput: "全部测试已通过。",
		})
		doneCh <- err
	}()
	<-blk.started

	if !cbRace.IsOwnHook("comp-race-early-id", "/Users/u/.gemini/antigravity-cli/unflushed.jsonl", "") {
		t.Fatal("expected in-flight antigravity-cli Stop hook with empty input to be caught as own hook")
	}
	// Normal user CLI hook with real transcript content must still NOT be filtered even while companion turn is active.
	if cbRace.IsOwnHook("user-concurrent-cli", userTranscript, "") {
		t.Fatal("concurrent user transcript with non-companion content must NOT be filtered")
	}
	if cbRace.IsOwnHook("user-concurrent-cli-2", "/Users/u/.gemini/antigravity-cli/other.jsonl", "帮我排查线上报错") {
		t.Fatal("concurrent user CLI hook with real user input must NOT be filtered")
	}

	close(blk.release)
	if err := <-doneCh; err != nil {
		t.Fatalf("SummarizeTaskReport failed: %v", err)
	}
}

type inspectPromptBackend struct {
	lastPrompt string
	reply      string
}

func (b *inspectPromptBackend) SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	b.lastPrompt = prompt
	onDelta(b.reply)
	return "conv-mem-test", nil
}
func (b *inspectPromptBackend) Close() {}

func TestCompanionPersistentMemoryAcrossRestarts(t *testing.T) {
	memFile := t.TempDir() + "/companion_memory.json"

	b1 := &inspectPromptBackend{reply: "[CHAT] 记住啦，主人最喜欢吃生煎包~"}
	cb1 := NewCompanionBrainWithBackend(b1)
	cb1.EnablePersistentMemory(memFile)
	_, err := cb1.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{PackSelfName: "大肥鱼", Now: time.Now()},
		"记住我最喜欢吃生煎包",
		nil,
		nil,
	)
	if err != nil {
		t.Fatalf("turn 1 failed: %v", err)
	}
	cb1.Close()

	// Simulate daemon restart: new CompanionBrain loadscompanion_memory.json from disk!
	b2 := &inspectPromptBackend{reply: "[CHAT] 当然记得呀，你刚刚才说最喜欢吃生煎包嘛~"}
	cb2 := NewCompanionBrainWithBackend(b2)
	cb2.EnablePersistentMemory(memFile)
	defer cb2.Close()

	_, err = cb2.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{PackSelfName: "大肥鱼", Now: time.Now()},
		"你还记得我喜欢吃什么吗？",
		nil,
		nil,
	)
	if err != nil {
		t.Fatalf("turn 2 failed: %v", err)
	}
	if !strings.Contains(b2.lastPrompt, "生煎包") || !strings.Contains(b2.lastPrompt, "[近期聊天记忆") {
		t.Fatalf("expected persisted memory in turn 2 prompt, got:\n%s", b2.lastPrompt)
	}
}

func TestParseQuotaJSON(t *testing.T) {
	raw := `{
		"windows": [
			{"label": "5h 窗口", "remainingPercent": 92, "resetAt": "22:00"},
			{"label": "7d 窗口", "usedPercent": 35, "resetAt": "周日"}
		]
	}`
	q, err := ParseQuotaJSON([]byte(raw), time.Date(2026, 12, 18, 18, 30, 0, 0, time.UTC))
	if err != nil {
		t.Fatalf("ParseQuotaJSON failed: %v", err)
	}
	if q.Summary != "充足" || len(q.Items) != 2 {
		t.Fatalf("unexpected quota: %+v", q)
	}
	if q.Items[0].Percent != 92 || q.Items[1].Percent != 65 {
		t.Fatalf("unexpected quota percents: %+v", q.Items)
	}
}

func TestParseQuotaJSONNestedGroupsAndResetCountdown(t *testing.T) {
	now := time.Date(2026, 12, 19, 12, 2, 0, 0, time.UTC)
	raw := `{
		"command": {
			"name": "usage",
			"data": {
				"groups": [
					{
						"name": "Gemini Models",
						"buckets": [
							{"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.6865, "reset_time": "2026-12-23T07:35:50Z"},
							{"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.99, "reset_time": "2026-12-19T16:59:27Z"}
						]
					},
					{
						"name": "Claude and GPT models",
						"buckets": [
							{"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 1}
						]
					}
				]
			}
		}
	}`
	q, err := ParseQuotaJSON([]byte(raw), now)
	if err != nil {
		t.Fatalf("ParseQuotaJSON failed: %v", err)
	}
	if len(q.Items) != 3 {
		t.Fatalf("expected 3 items, got %d: %+v", len(q.Items), q.Items)
	}
	if q.Items[0].Label != "Gemini · 周额度" || q.Items[0].Percent != 69 || q.Items[0].ResetTimestamp != "2026-12-23T07:35:50Z" || !strings.Contains(q.Items[0].ResetIn, "3天19小时") {
		t.Fatalf("unexpected item[0]: %+v", q.Items[0])
	}
	if q.Items[1].Label != "Gemini · 5小时额度" || !strings.Contains(q.Items[1].ResetIn, "4小时58分") {
		t.Fatalf("unexpected item[1]: %+v", q.Items[1])
	}
	if q.Items[2].Label != "Claude/GPT · 周额度" || q.Items[2].ResetIn != "满额未消耗" {
		t.Fatalf("unexpected item[2]: %+v", q.Items[2])
	}
}

func TestCompanionBrainShowcaseTagAndIntentDetection(t *testing.T) {
	cb := NewCompanionBrainWithBackend(&mockCompanionBackend{
		convID: "companion-showcase-1",
		chunks: []string{"[SHOW", "CASE]\n", "哼，看好了哦，", "本喵开演啦！"},
	})
	defer cb.Close()

	var routeName string
	var streamed strings.Builder
	reply, err := cb.Chat(
		context.Background(),
		"persona prompt",
		"idle",
		"来个才艺表演",
		func(route string, dispatchPrompt string) {
			routeName = route
		},
		func(delta string) {
			streamed.WriteString(delta)
		},
	)
	if err != nil {
		t.Fatalf("Chat failed: %v", err)
	}
	if routeName != "showcase" || !reply.IsShowcase || reply.IsDispatch {
		t.Fatalf("expected showcase route, got route=%q reply=%+v", routeName, reply)
	}
	if streamed.String() != "哼，看好了哦，本喵开演啦！" {
		t.Fatalf("unexpected spoken stream: %q", streamed.String())
	}

	positives := []string{
		"演示一下所有表情和动作",
		"帮我演示全部表情动作",
		"触发一次完整的表情动作演示",
		"开启表情轮播",
		"看看你的全部表情",
		"show all expressions and motions",
	}
	for _, p := range positives {
		if !IsShowcaseIntent(p) {
			t.Errorf("expected IsShowcaseIntent(%q) == true", p)
		}
	}

	negatives := []string{
		"帮我实现自动轮播表情的功能",
		"修改一下 pet.html 动画代码",
		"帮我给 daemon 模块补个单测",
		"今天天气怎么样",
		"停止表情演示",
		"为什么我点演示全部动作，它只给我展示 3 个？",
		"为啥演示全部动作只有几个",
		"查一下为什么动作轮播不对",
	}
	for _, n := range negatives {
		if IsShowcaseIntent(n) {
			t.Errorf("expected IsShowcaseIntent(%q) == false", n)
		}
	}

	if !IsStopShowcaseIntent("停止表情演示") || !IsStopShowcaseIntent("别演示了") {
		t.Fatal("expected IsStopShowcaseIntent to match stop showcase phrases")
	}
	if IsStopShowcaseIntent("帮我停止 docker 服务") {
		t.Fatal("expected IsStopShowcaseIntent not to match unrelated docker stop request")
	}
}

type capturingCompanionBackend struct {
	lastPrompt string
	chunks     []string
}

func (c *capturingCompanionBackend) SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	c.lastPrompt = prompt
	for _, ch := range c.chunks {
		onDelta(ch)
	}
	return "cap-conv-1", nil
}
func (c *capturingCompanionBackend) Close() {}

func TestStaleLSMarksUnhealthyAndRecoversOnUpdate(t *testing.T) {
	reject := true
	client := handlerClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if reject {
			http.Error(w, "invalid csrf token", http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"conversation":{"id":"app-conv-recovered"}}`))
	}))

	d := NewDispatcher("agy", client)
	d.UpdateLSContext("127.0.0.1:42100", "stale-tok", "proj-1")

	route, convID, err := d.Dispatch(context.Background(), "检查一下日志", "app_sidebar")
	if err == nil {
		t.Fatalf("expected error on 401 stale token (no CLI fallback), got route=%q convID=%q", route, convID)
	}
	if d.LSConnected() {
		t.Fatal("expected LSConnected() == false after 401 stale token")
	}

	reject = false
	changed := d.UpdateLSContext("127.0.0.1:42100", "fresh-tok", "proj-1")
	if !changed || !d.LSConnected() {
		t.Fatalf("expected LS to recover on UpdateLSContext, changed=%v connected=%v", changed, d.LSConnected())
	}

	route, convID, err = d.Dispatch(context.Background(), "检查一下日志", "app_sidebar")
	if err != nil || route != "dispatch_app" || convID != "app-conv-recovered" {
		t.Fatalf("expected recovered dispatch_app, got route=%q convID=%q err=%v", route, convID, err)
	}
}

func TestCompanionPromptReflectsLSConnectionAndMarkdownDispatch(t *testing.T) {
	cap := &capturingCompanionBackend{
		chunks: []string{"**[DISPATCH]** 优化 STT 静音超时\n", "好哒，已交给后台 CLI 执行！"},
	}
	cb := NewCompanionBrainWithBackend(cap)
	defer cb.Close()
	cb.SetLSConnectedProvider(func() bool { return false })

	var gotRoute, gotPrompt string
	reply, err := cb.Chat(
		context.Background(),
		"persona",
		"idle",
		"帮我优化 STT",
		func(route, dp string) {
			gotRoute = route
			gotPrompt = dp
		},
		nil,
	)
	if err != nil {
		t.Fatalf("Chat failed: %v", err)
	}
	if !strings.Contains(cap.lastPrompt, "LS 未连接") {
		t.Fatalf("expected disconnected LS guidance in prompt, got: %s", cap.lastPrompt)
	}
	if gotRoute != "dispatch" || !reply.IsDispatch || gotPrompt != "优化 STT 静音超时" {
		t.Fatalf("expected markdown-wrapped dispatch parsed cleanly, got route=%q prompt=%q reply=%+v", gotRoute, gotPrompt, reply)
	}
}

func TestCompanionChatWithContextInjectsPackTimeAndSystemSnapshot(t *testing.T) {
	cap := &capturingCompanionBackend{
		chunks: []string{"现在已经凌晨两点半了，电脑 CPU 飙到 94% 难怪发烫呢，快看看后台进程吧~"},
	}
	cb := NewCompanionBrainWithBackend(cap)
	defer cb.Close()

	_, err := cb.ChatWithContext(
		context.Background(),
		"动态四层人设 Prompt",
		CompanionContext{
			PackSelfName:    "大肥鱼",
			PackBio:         "抱着巨无霸电饭煲的软萌团子。",
			SystemSummary:   "CPU 94%，温度状态 严重过热，电量 35%（充电中）。",
			SessionsSummary: "当前没有正在运行的 AGY 任务。",
			Now:             time.Date(2026, 12, 19, 2, 30, 0, 0, time.Local),
		},
		"电脑怎么这么烫？现在几点了？",
		nil,
		nil,
	)
	if err != nil {
		t.Fatalf("ChatWithContext failed: %v", err)
	}
	for _, want := range []string{"大肥鱼", "抱着巨无霸电饭煲", "凌晨 02:30", "CPU 94%", "严重过热", "7 种声线", "Gemini Helium"} {
		if !strings.Contains(cap.lastPrompt, want) {
			t.Errorf("ChatWithContext prompt missing %q:\n%s", want, cap.lastPrompt)
		}
	}
}

func TestBuildCompanionAGYArgsOmitsInvalidEffortNone(t *testing.T) {
	for _, modelID := range companionModelCandidates {
		args := buildCompanionAGYArgs(modelID)
		joined := strings.Join(args, " ")
		if strings.Contains(joined, "--effort none") {
			t.Fatalf("buildCompanionAGYArgs(%q) must never pass invalid '--effort none': %v", modelID, args)
		}
		if modelID != "" && !strings.Contains(joined, "--model "+modelID) {
			t.Fatalf("buildCompanionAGYArgs(%q) missing --model flag: %v", modelID, args)
		}
	}
	if companionModelCandidates[0] != "gemini-helium-low" {
		t.Fatalf("expected primary model gemini-helium-low, got %q", companionModelCandidates[0])
	}
}

func TestListConversationsMarksUnhealthyOnRepeatedAuthFailure(t *testing.T) {
	client := handlerClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}))
	d := NewDispatcher("agy", client)
	d.UpdateLSContext("127.0.0.1:42101", "stale-tok", "proj-1")
	if !d.LSConnected() {
		t.Fatal("expected LSConnected() == true initially")
	}
	// First 2 auth failures tolerate transient glitches; 3rd consecutive failure flips LSConnected to false.
	for i := 0; i < 2; i++ {
		if _, err := d.ListConversations(context.Background(), 5); err == nil {
			t.Fatal("expected 401 error")
		}
		if !d.LSConnected() {
			t.Fatalf("expected LSConnected() still true after %d auth failures", i+1)
		}
	}
	if _, err := d.ListConversations(context.Background(), 5); err == nil {
		t.Fatal("expected 401 error on 3rd attempt")
	}
	if d.LSConnected() {
		t.Fatal("expected LSConnected() == false after 3 consecutive auth failures")
	}
	// Re-syncing fresh credentials recovers immediately.
	if !d.UpdateLSContext("127.0.0.1:42101", "fresh-tok", "proj-1") || !d.LSConnected() {
		t.Fatal("expected LSConnected() == true after UpdateLSContext recovery")
	}
}

func TestListConversationsPageSizeBounds(t *testing.T) {
	var gotPageSizes []int
	client := handlerClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req map[string]any
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if ps, ok := req["pageSize"].(float64); ok {
			gotPageSizes = append(gotPageSizes, int(ps))
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"conversations":[]}`))
	}))

	d := NewDispatcher("agy", client)
	d.UpdateLSContext("127.0.0.1:42102", "tok", "proj-1")

	inputs := []int{0, -10, 30, 50, 75, 100, 150}
	wants := []int{50, 50, 30, 50, 75, 100, 100}
	for _, ps := range inputs {
		if _, err := d.ListConversations(context.Background(), ps); err != nil {
			t.Fatalf("ListConversations(%d) failed: %v", ps, err)
		}
	}
	if len(gotPageSizes) != len(wants) {
		t.Fatalf("expected %d requests, got %d", len(wants), len(gotPageSizes))
	}
	for i := range wants {
		if gotPageSizes[i] != wants[i] {
			t.Errorf("input pageSize=%d: sent %d, want %d", inputs[i], gotPageSizes[i], wants[i])
		}
	}
}

func TestCompanionBrainSummarizeTaskReportNoMemoryPollutionAndSanitize(t *testing.T) {
	memFile := t.TempDir() + "/companion_memory.json"
	cap := &capturingCompanionBackend{
		chunks: []string{"[CHAT] “语音汇报优化搞定啦，现在会先总结再念出来，单测也都过了~”"},
	}
	cb := NewCompanionBrainWithBackend(cap)
	cb.EnablePersistentMemory(memFile)
	defer cb.Close()

	got, err := cb.SummarizeTaskReport(context.Background(), TaskReportSummaryRequest{
		PackSelfName:  "大肥鱼",
		PersonaName:   "傲娇吃醋猫娘",
		PersonaTraits: "嘴硬心软",
		UserNickname:  "阿豪",
		UserPrompt:    "优化语音汇报逻辑",
		RawOutput:     "### 改动说明\n重构了 server.go。\n```go\nfunc foo() {}\n```\n结论：go test 全部通过。",
		WasDispatched: true,
	})
	if err != nil {
		t.Fatalf("SummarizeTaskReport failed: %v", err)
	}
	if got != "语音汇报优化搞定啦，现在会先总结再念出来，单测也都过了~" {
		t.Fatalf("unexpected sanitized summary: %q", got)
	}
	for _, want := range []string{CompanionPromptMarker, TaskReportSummaryMarker, "大肥鱼", "阿豪", "优化语音汇报逻辑", "go test 全部通过"} {
		if !strings.Contains(cap.lastPrompt, want) {
			t.Errorf("summary prompt missing %q:\n%s", want, cap.lastPrompt)
		}
	}
	if !cb.IsOwnHook("cap-conv-1", "/home/u/.gemini/antigravity-cli/t.jsonl", "") {
		t.Fatal("expected summary convID registered as own hook")
	}
	// Persistent chat memory must NOT be polluted by task summaries.
	cb.mu.Lock()
	memLen := len(cb.memoryTurns)
	cb.mu.Unlock()
	if memLen != 0 {
		t.Fatalf("expected 0 memoryTurns after SummarizeTaskReport, got %d", memLen)
	}
}

type statusTrackBackend struct {
	running bool
	closed  int
}

func (b *statusTrackBackend) SendTurn(_ context.Context, _ string, onDelta func(string)) (string, error) {
	b.running = true
	onDelta("[CHAT]\n你好呀")
	return "status-conv-1", nil
}

func (b *statusTrackBackend) Close() {
	b.running = false
	b.closed++
}

func (b *statusTrackBackend) IsRunning() bool { return b.running }

func TestCompanionBrainStatusAndReusableClose(t *testing.T) {
	backend := &statusTrackBackend{}
	cb := NewCompanionBrainWithBackend(backend)
	if got := cb.Status(); got != "sleeping" {
		t.Fatalf("expected initial status sleeping, got %q", got)
	}
	if _, err := cb.Chat(context.Background(), "prompt", "", "hi", nil, nil); err != nil {
		t.Fatalf("first Chat failed: %v", err)
	}
	if got := cb.Status(); got != "running" {
		t.Fatalf("expected running after turn, got %q", got)
	}
	cb.Close()
	if got := cb.Status(); got != "sleeping" || backend.closed != 1 {
		t.Fatalf("expected sleeping and backend closed=1 after Close(), got status=%q closed=%d", got, backend.closed)
	}
	// Re-enabling companion mode later should allow subsequent turns cleanly.
	if _, err := cb.Chat(context.Background(), "prompt", "", "back again", nil, nil); err != nil {
		t.Fatalf("Chat after Close/re-enable failed: %v", err)
	}

	// Permanent Shutdown marks closed so subsequent turns/summaries fail cleanly.
	cb.Shutdown()
	if _, err := cb.Chat(context.Background(), "prompt", "", "after shutdown", nil, nil); err == nil {
		t.Fatal("expected Chat to fail after Shutdown()")
	}
	if _, err := cb.SummarizeTaskReport(context.Background(), TaskReportSummaryRequest{RawOutput: "done"}); err == nil {
		t.Fatal("expected SummarizeTaskReport to fail after Shutdown()")
	}
}

func TestCompanionOwnConvIDsCapped(t *testing.T) {
	cb := NewCompanionBrainWithBackend(&mockCompanionBackend{})
	defer cb.Shutdown()

	for i := 0; i < maxOwnConvIDs+50; i++ {
		cb.RegisterOwnConversation(fmt.Sprintf("conv-%d", i))
	}
	cb.mu.Lock()
	gotLen := len(cb.ownConvIDs)
	cb.mu.Unlock()
	if gotLen != maxOwnConvIDs {
		t.Fatalf("expected ownConvIDs capped at %d, got %d", maxOwnConvIDs, gotLen)
	}
	if cb.IsOwnHook("conv-0", "", "") {
		t.Fatal("expected oldest conv-0 evicted beyond cap")
	}
	if !cb.IsOwnHook(fmt.Sprintf("conv-%d", maxOwnConvIDs+49), "", "") {
		t.Fatal("expected newest conv ID retained")
	}
}

func TestCompanionSummarizePrefersDirectLLMAndWarmupSkipsDirectLLM(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = w.Write([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"直连模型总结完毕，测试全绿。\"}}]}\n\n"))
		_, _ = w.Write([]byte("data: [DONE]\n\n"))
	}))
	defer ts.Close()

	fakeSummary := &capturingCompanionBackend{chunks: []string{"CLI summary"}}
	cb := NewCompanionBrain("nonexistent-agy-binary", 150*time.Millisecond)
	defer cb.Shutdown()
	cb.SetSummaryBackend(fakeSummary)
	cb.SetDirectLLMBackend(NewDirectLLMBackend(func() model.DirectLLMConfig {
		return model.DirectLLMConfig{
			Enabled: true,
			BaseURL: ts.URL,
			APIKey:  "sk-test-direct-summary",
			Model:   "gpt-4o-mini",
		}
	}, ts.Client()))

	if !cb.DirectLLMEnabled() {
		t.Fatal("expected DirectLLMEnabled=true")
	}
	// Warmup must be a no-op when DirectLLM is enabled.
	cb.Warmup()
	if cb.Status() != "sleeping" {
		t.Fatalf("expected Warmup to skip CLI spawn when DirectLLM enabled, got status=%q", cb.Status())
	}

	got, err := cb.SummarizeTaskReport(context.Background(), TaskReportSummaryRequest{
		RawOutput: "go test ./... passed",
	})
	if err != nil {
		t.Fatalf("SummarizeTaskReport via DirectLLM failed: %v", err)
	}
	if !strings.Contains(got, "直连模型总结完毕") {
		t.Fatalf("unexpected DirectLLM summary: %q", got)
	}
	if fakeSummary.lastPrompt != "" {
		t.Fatalf("expected CLI summaryBackend NOT called when DirectLLM enabled, got prompt=%q", fakeSummary.lastPrompt)
	}
}

func TestCompanionWarmupIdleReapAndSummaryShortIdleReap(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix shell fake agy script test")
	}
	dir := t.TempDir()
	fakeAGY := filepath.Join(dir, "fake-agy-sleep")
	script := `#!/bin/sh
while IFS= read -r line; do
  printf '{"event":"result","result":{"conversation_id":"sum-conv-1","status":"SUCCESS","response":"任务已完成。"}}\n'
done
`
	if err := os.WriteFile(fakeAGY, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	cb := NewCompanionBrain(fakeAGY, 120*time.Millisecond)
	cb.SetSummaryIdleTimeout(100 * time.Millisecond)
	defer cb.Shutdown()

	// 1. Warmup spawns process AND arms idleTimer so unused process is reaped promptly.
	cb.Warmup()
	if cb.Status() != "running" {
		t.Fatalf("expected running right after Warmup(), got %q", cb.Status())
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if cb.Status() == "sleeping" {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if cb.Status() != "sleeping" {
		t.Fatalf("expected unused Warmup() process to be reaped by idleTimer, still %q", cb.Status())
	}

	// 2. SummarizeTaskReport spawns summaryBackend and reaps it on its short independent idle timer.
	out, err := cb.SummarizeTaskReport(context.Background(), TaskReportSummaryRequest{
		RawOutput: "所有测试都通过了",
	})
	if err != nil || !strings.Contains(out, "任务已完成") {
		t.Fatalf("SummarizeTaskReport failed: out=%q err=%v", out, err)
	}
	sumProc := cb.summaryBackend.(*persistentAGYProcess)
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if !sumProc.isRunning() {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if sumProc.isRunning() {
		t.Fatal("expected summaryBackend to be reaped by short independent summaryIdleTimer")
	}
}

func TestPersistentAGYProcessOversizedScannerLineDoesNotHang(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix shell fake agy script test")
	}
	dir := t.TempDir()
	fakeAGY := filepath.Join(dir, "fake-agy-bigline")
	// Emit a >4MiB single line without newline (exceeding bufio.Scanner 4MiB cap), then sleep forever
	// if not killed — verifies scanner.Err() kills the child process group before c.Wait().
	script := `#!/bin/sh
IFS= read -r line
dd if=/dev/zero bs=1048576 count=5 2>/dev/null | tr '\0' 'a'
printf '\n'
sleep 30
`
	if err := os.WriteFile(fakeAGY, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	proc := newPersistentAGYProcess(fakeAGY, nil)
	defer proc.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	start := time.Now()
	_, err := proc.SendTurn(ctx, "hello", nil)
	elapsed := time.Since(start)
	if err == nil {
		t.Fatal("expected scanner token too long error for >4MB stdout line")
	}
	if elapsed > 4*time.Second {
		t.Fatalf("SendTurn hung on oversized scanner line: took %v (err=%v)", elapsed, err)
	}
	if proc.isRunning() {
		t.Fatal("expected persistentAGYProcess cleaned up after scanner error")
	}
}
