package server

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

func buildValidPCMWav(duration time.Duration) []byte {
	const (
		sampleRate = 24000
		channels   = 1
		bitsPerSmp = 16
	)
	numSamples := int(float64(sampleRate) * duration.Seconds())
	if numSamples < 1 {
		numSamples = 1
	}
	dataSize := uint32(numSamples * channels * (bitsPerSmp / 8))
	byteRate := uint32(sampleRate * channels * (bitsPerSmp / 8))
	blockAlign := uint16(channels * (bitsPerSmp / 8))

	buf := bytes.NewBuffer(make([]byte, 0, 44+dataSize))
	buf.WriteString("RIFF")
	_ = binary.Write(buf, binary.LittleEndian, uint32(36+dataSize))
	buf.WriteString("WAVE")
	buf.WriteString("fmt ")
	_ = binary.Write(buf, binary.LittleEndian, uint32(16))
	_ = binary.Write(buf, binary.LittleEndian, uint16(1)) // PCM
	_ = binary.Write(buf, binary.LittleEndian, uint16(channels))
	_ = binary.Write(buf, binary.LittleEndian, uint32(sampleRate))
	_ = binary.Write(buf, binary.LittleEndian, byteRate)
	_ = binary.Write(buf, binary.LittleEndian, blockAlign)
	_ = binary.Write(buf, binary.LittleEndian, uint16(bitsPerSmp))
	buf.WriteString("data")
	_ = binary.Write(buf, binary.LittleEndian, dataSize)
	buf.Write(make([]byte, dataSize))
	return buf.Bytes()
}

func TestMultiAgentPreToolUseApprovalUnifiedRiskAndAgentIdentity(t *testing.T) {
	h := newTestHarness(t, nil)
	enabled := true
	timeout := 5
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{
		ApprovalEnabled:    &enabled,
		ApprovalTimeoutSec: &timeout,
	}); err != nil {
		t.Fatalf("failed to enable approvals: %v", err)
	}

	// 1. Safe subdirectory deletion "rm -rf /tmp/build" MUST NOT trigger approval.
	safeBody := `{"session_id":"c1","tool_name":"Bash","tool_input":{"command":"rm -rf /tmp/build"}}`
	resp, err := h.client.Post(h.baseURL+"/api/agents/claude/hook/PreToolUse", "application/json", strings.NewReader(safeBody))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("safe PreToolUse failed: err=%v resp=%v", err, resp)
	}
	var safeOut map[string]any
	if err := json.NewDecoder(resp.Body).Decode(&safeOut); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	hso, _ := safeOut["hookSpecificOutput"].(map[string]any)
	if hso["permissionDecision"] != "allow" {
		t.Fatalf("expected rm -rf /tmp/build to be allowed without approval, got %+v", safeOut)
	}
	if cur := h.srv.deps.Approvals.Current(); cur != nil {
		t.Fatalf("expected no pending approval for safe rm -rf /tmp/build, got %+v", cur)
	}

	// 2. Root deletion "rm -rf /" MUST suspend for approval AND Approvals.Current() MUST retain AgentID/AgentName.
	riskyDone := make(chan map[string]any, 1)
	go func() {
		riskyBody := `{"session_id":"c2","tool_name":"Bash","tool_input":{"command":"rm -rf /"}}`
		r, err := h.client.Post(h.baseURL+"/api/agents/claude/hook/PreToolUse", "application/json", strings.NewReader(riskyBody))
		if err != nil {
			riskyDone <- map[string]any{"err": err.Error()}
			return
		}
		defer r.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(r.Body).Decode(&out)
		riskyDone <- out
	}()

	var pending *model.ApprovalRequest
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if cur := h.srv.deps.Approvals.Current(); cur != nil {
			pending = cur
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if pending == nil {
		t.Fatal("expected rm -rf / from Claude Code to create a pending approval")
	}
	if pending.AgentID != "claude" || pending.AgentName != "Claude Code" {
		t.Fatalf("Approvals.Current() dropped agent metadata: got AgentID=%q AgentName=%q", pending.AgentID, pending.AgentName)
	}
	if _, err := h.srv.deps.Approvals.Resolve(pending.RequestID, "deny"); err != nil {
		t.Fatalf("Resolve failed: %v", err)
	}
	out := <-riskyDone
	hso2, _ := out["hookSpecificOutput"].(map[string]any)
	if hso2["permissionDecision"] != "deny" {
		t.Fatalf("expected deny response after resolving approval, got %+v", out)
	}

	// 3. BypassSandbox: true MUST trigger approval even for benign command and retain Cursor AgentID/AgentName.
	bypassDone := make(chan map[string]any, 1)
	go func() {
		bypassBody := `{"conversation_id":"cur-1","command":"ls -la","tool_input":{"command":"ls -la","BypassSandbox":true}}`
		r, err := h.client.Post(h.baseURL+"/api/agents/cursor/hook/beforeShellExecution", "application/json", strings.NewReader(bypassBody))
		if err != nil {
			bypassDone <- map[string]any{"err": err.Error()}
			return
		}
		defer r.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(r.Body).Decode(&out)
		bypassDone <- out
	}()

	pending = nil
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if cur := h.srv.deps.Approvals.Current(); cur != nil {
			pending = cur
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if pending == nil {
		t.Fatal("expected BypassSandbox: true from Cursor to create a pending approval")
	}
	if pending.AgentID != "cursor" || pending.AgentName != "Cursor" {
		t.Fatalf("Approvals.Current() dropped Cursor agent metadata: got AgentID=%q AgentName=%q", pending.AgentID, pending.AgentName)
	}
	if _, err := h.srv.deps.Approvals.Resolve(pending.RequestID, "allow"); err != nil {
		t.Fatalf("Resolve failed: %v", err)
	}
	cursorOut := <-bypassDone
	if cursorOut["permission"] != "allow" {
		t.Fatalf("expected Cursor allow response, got %+v", cursorOut)
	}
}

func TestVoicePipelineWaitsForAudioDoneOutsideShowcaseAndCancelsCleanly(t *testing.T) {
	h := newTestHarness(t, nil)
	wav250ms := buildValidPCMWav(250 * time.Millisecond)

	// Configure TTS manager to return a real 250ms WAV so audioDoneAt is ~450ms in the future.
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":true}`))
		case "/synthesize":
			w.Header().Set("Content-Type", "audio/wav")
			_, _ = w.Write(wav250ms)
		case "/cancel":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.srv.deps.TTS = tts.NewManager(tts.Options{
		BaseURL:      "http://voice-engine.local",
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})

	// 1. Non-showcase speech turn must stay in StateSpeaking until audioDoneAt elapses.
	turnCtx, turnGen := h.srv.beginVoiceTurn()
	h.machine.SetState(model.StateSpeaking, "", model.EmotionHappy, 0, "", 0)

	sentCh := make(chan string, 1)
	sentCh <- "音频播放完之前不要提前切回空闲状态哦"
	close(sentCh)

	doneCh := make(chan time.Duration, 1)
	start := time.Now()
	go func() {
		h.srv.consumeSpeechQueueWithFinalState(turnCtx, turnGen, sentCh, "neko_sweet", model.EmotionHappy, nil, "", 0, "chat")
		doneCh <- time.Since(start)
	}()

	time.Sleep(120 * time.Millisecond)
	if st := h.machine.Snapshot().State; st != model.StateSpeaking {
		t.Fatalf("expected StateSpeaking while 250ms audio is still playing, got %s", st)
	}

	elapsed := <-doneCh
	if elapsed < 300*time.Millisecond {
		t.Fatalf("expected consumeSpeechQueueWithFinalState to wait for audioDoneAt (>=300ms), finished in %v", elapsed)
	}
	if st := h.machine.Snapshot().State; st != model.StateIdle {
		t.Fatalf("expected transition to StateIdle after audioDoneAt, got %s", st)
	}

	// 2. Barge-in cancellation must abort the audioDoneAt wait immediately (never hang).
	wav2s := buildValidPCMWav(2 * time.Second)
	h.srv.deps.TTS = tts.NewManager(tts.Options{
		BaseURL: "http://voice-engine.local",
		HTTPClient: inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/health":
				_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":true}`))
			case "/synthesize":
				w.Header().Set("Content-Type", "audio/wav")
				_, _ = w.Write(wav2s)
			default:
				_, _ = w.Write([]byte(`{"ok":true}`))
			}
		})),
		DisableSpawn: true,
	})

	bargeCtx, bargeGen := h.srv.beginVoiceTurn()
	h.machine.SetState(model.StateSpeaking, "", model.EmotionNeutral, 0, "", 0)
	sentCh2 := make(chan string, 1)
	sentCh2 <- "这是一段较长的语音用于测试打断取消"
	close(sentCh2)

	bargeDone := make(chan time.Duration, 1)
	bargeStart := time.Now()
	go func() {
		h.srv.consumeSpeechQueueWithFinalState(bargeCtx, bargeGen, sentCh2, "neko_sweet", model.EmotionNeutral, nil, "", 0, "chat")
		bargeDone <- time.Since(bargeStart)
	}()

	time.Sleep(80 * time.Millisecond)
	h.srv.cancelVoiceTurn()

	select {
	case d := <-bargeDone:
		if d >= 800*time.Millisecond {
			t.Fatalf("expected immediate barge-in return, waited %v", d)
		}
	case <-time.After(1 * time.Second):
		t.Fatal("consumeSpeechQueueWithFinalState hung during audioDoneAt wait after cancelVoiceTurn")
	}

	// 3. Cache key must be generic (no private hanpi_doubao hardcode).
	k1 := ttsCacheKey("hanpi_doubao", model.EmotionHappy, 0.91, "你好")
	k2 := ttsCacheKey("neko_sweet", model.EmotionHappy, 1.00, "你好")
	if strings.Contains(k1, "shinchan") {
		t.Fatalf("ttsCacheKey still contains hardcoded private voice tag: %q", k1)
	}
	if !strings.Contains(k1, "|v4|") || !strings.Contains(k2, "|v4|") {
		t.Fatalf("expected uniform generic cache version in keys: %q vs %q", k1, k2)
	}
}

func TestSessionReconcileAdaptiveIdleBackoffAndWakeup(t *testing.T) {
	now := time.Now()
	fast := 2500 * time.Millisecond
	maxIdle := 15 * time.Second
	window := 15 * time.Second

	// Active work always stays at 2.5s.
	if got := computeAdaptiveReconcileInterval(15*time.Second, fast, maxIdle, window, now, time.Time{}, true); got != fast {
		t.Fatalf("expected active work interval=%v, got %v", fast, got)
	}
	// Recent hook activity within window stays at 2.5s.
	if got := computeAdaptiveReconcileInterval(10*time.Second, fast, maxIdle, window, now, now.Add(-5*time.Second), false); got != fast {
		t.Fatalf("expected recent activity interval=%v, got %v", fast, got)
	}
	// Completely idle smoothly backs off: 2.5s -> 5s -> 10s -> 15s -> 15s.
	wantSeq := []time.Duration{5 * time.Second, 10 * time.Second, 15 * time.Second, 15 * time.Second}
	cur := fast
	staleActivity := now.Add(-1 * time.Minute)
	for i, want := range wantSeq {
		cur = computeAdaptiveReconcileInterval(cur, fast, maxIdle, window, now, staleActivity, false)
		if cur != want {
			t.Fatalf("idle step %d: got %v, want %v", i, cur, want)
		}
	}

	// Live loop check: idle backoff slows down polls; notifyReconcileActivity wakes immediately.
	h := newTestHarness(t, nil)
	var polls atomic.Int32
	h.srv.setLocalInspectorsForTest(
		func() (map[string]agy.LocalConvState, bool) {
			polls.Add(1)
			return map[string]agy.LocalConvState{}, true
		},
		func(string) (agy.LocalConvState, bool) { return agy.LocalConvState{}, false },
		func(string) agy.TranscriptTailState { return agy.TranscriptTailState{} },
	)
	// Fast interval 15ms, max idle 200ms, activity window 0 so it enters idle backoff immediately.
	h.srv.setReconcileTimingForTest(15*time.Millisecond, 200*time.Millisecond, 0)

	// Wait long enough to reach backed-off idle cadence (~200ms).
	time.Sleep(180 * time.Millisecond)
	beforeWake := polls.Load()

	// Trigger activity wakeup: must poll promptly (<80ms) instead of waiting full 200ms idle interval.
	h.srv.notifyReconcileActivity()
	wakeDeadline := time.Now().Add(100 * time.Millisecond)
	woke := false
	for time.Now().Before(wakeDeadline) {
		if polls.Load() > beforeWake {
			woke = true
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if !woke {
		t.Fatalf("expected notifyReconcileActivity to wake backed-off reconcile loop promptly (polls stayed at %d)", beforeWake)
	}
}
