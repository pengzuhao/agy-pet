package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

type countingStubCompanion struct {
	calls  atomic.Int32
	chunks []string
	lastP  string
}

func (c *countingStubCompanion) SendTurn(_ context.Context, prompt string, onDelta func(delta string)) (string, error) {
	c.calls.Add(1)
	c.lastP = prompt
	for _, ch := range c.chunks {
		if onDelta != nil {
			onDelta(ch)
		}
	}
	return "conv-counting-stub", nil
}

func (c *countingStubCompanion) Close() {}

func TestVoiceInputChatLayer1BystanderFilteredWithoutLLMCall(t *testing.T) {
	comp := &countingStubCompanion{chunks: []string{"不该被调用"}}
	h := newTestHarness(t, comp)

	// Continuous chat bystander phone call MUST be filtered in Layer 1 BEFORE calling CompanionBrain.
	body := `{"text":"小飞鱼会飞。等等，我先和我姥姥打个电话。","mode":"auto","target":"app_sidebar","source":"chat"}`
	httpResp, err := h.client.Post("http://127.0.0.1/api/voice/input", "application/json", strings.NewReader(body))
	if err != nil {
		t.Fatalf("POST /api/voice/input failed: %v", err)
	}
	rawBody, _ := io.ReadAll(httpResp.Body)
	httpResp.Body.Close()

	if httpResp.StatusCode != http.StatusOK {
		t.Fatalf("status=%d body=%s", httpResp.StatusCode, string(rawBody))
	}
	var resp voiceInputResponse
	if err := json.Unmarshal(rawBody, &resp); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if !resp.OK || resp.Route != "ignored" || resp.FilterReason != "bystander_phone_call" {
		t.Fatalf("expected ignored/bystander_phone_call, got %+v", resp)
	}
	if got := comp.calls.Load(); got != 0 {
		t.Fatalf("expected 0 LLM calls for Layer-1 bystander filter, got %d", got)
	}
	if turns := h.companion.MemoryTurns(); len(turns) != 0 {
		t.Fatalf("expected 0 memory turns, got %d", len(turns))
	}

	// Explicit PTT with identical text MUST NOT be dropped by chat-mode bystander filter.
	pttBody := `{"text":"等等，我先和我姥姥打个电话。","mode":"auto","target":"app_sidebar","source":"ptt"}`
	pttHTTP, err := h.client.Post("http://127.0.0.1/api/voice/input", "application/json", strings.NewReader(pttBody))
	if err != nil {
		t.Fatalf("PTT POST failed: %v", err)
	}
	pttRaw, _ := io.ReadAll(pttHTTP.Body)
	pttHTTP.Body.Close()
	if pttHTTP.StatusCode != http.StatusOK {
		t.Fatalf("ptt status=%d body=%s", pttHTTP.StatusCode, string(pttRaw))
	}
	var pttResp voiceInputResponse
	_ = json.Unmarshal(pttRaw, &pttResp)
	if pttResp.Route == "ignored" {
		t.Fatalf("PTT must never be ignored by continuous-chat filter, got %+v", pttResp)
	}
	deadline := time.Now().Add(2 * time.Second)
	for comp.calls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if comp.calls.Load() != 1 {
		t.Fatalf("expected PTT to reach CompanionBrain once, got %d", comp.calls.Load())
	}
}

func TestVoiceInputChatLayer2CompanionIgnoreSkipsTTSAndMemory(t *testing.T) {
	comp := &countingStubCompanion{chunks: []string{"[IGN", "ORE]\n"}}
	h := newTestHarness(t, comp)
	tmpDir := t.TempDir()
	h.companion.EnablePersistentMemory(filepath.Join(tmpDir, "mem.json"))
	h.companion.EnablePersistentProfile(filepath.Join(tmpDir, "profile.json"))

	// Subscribe to SSE to verify voice_turn_done emits route="ignored" & hasAudio=false.
	evCh, unsub := h.hub.Subscribe()
	defer unsub()

	body := `{"text":"好，你再哎，等一下，你再说吧，柚子。以后叫我柚子","mode":"auto","target":"app_sidebar","source":"chat"}`
	httpResp, err := h.client.Post("http://127.0.0.1/api/voice/input", "application/json", bytes.NewBufferString(body))
	if err != nil {
		t.Fatalf("POST /api/voice/input failed: %v", err)
	}
	rawBody, _ := io.ReadAll(httpResp.Body)
	httpResp.Body.Close()

	if httpResp.StatusCode != http.StatusOK {
		t.Fatalf("status=%d body=%s", httpResp.StatusCode, string(rawBody))
	}
	var resp voiceInputResponse
	if err := json.Unmarshal(rawBody, &resp); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if !resp.OK || resp.Route != "ignored" {
		t.Fatalf("expected route=ignored from Layer-2 [IGNORE], got %+v", resp)
	}

	// Wait for SSE voice_turn_done with route="ignored" and verify zero audio_play events.
	gotTurnDone := false
	deadline := time.After(3 * time.Second)
	for !gotTurnDone {
		select {
		case ev := <-evCh:
			if ev.Type == "audio_play" {
				t.Fatalf("unexpected audio_play emitted for [IGNORE] turn: %s", string(ev.Data))
			}
			if ev.Type == "voice_turn_done" {
				var done model.VoiceTurnDoneEvent
				_ = json.Unmarshal(ev.Data, &done)
				if done.Route != "ignored" || done.HasAudio {
					t.Fatalf("expected voice_turn_done route=ignored hasAudio=false, got %+v", done)
				}
				gotTurnDone = true
			}
		case <-deadline:
			t.Fatal("timed out waiting for voice_turn_done(route=ignored)")
		}
	}

	if !strings.Contains(comp.lastP, "[连续聊天模式 · 旁人闲聊过滤") {
		t.Fatalf("expected continuous-chat guard prompt block to be injected for source=chat")
	}
	if turns := h.companion.MemoryTurns(); len(turns) != 0 {
		t.Fatalf("ignored chatter must NOT pollute memory turns, got %+v", turns)
	}
	if notes := h.companion.ProfileNotes(); len(notes) != 0 {
		t.Fatalf("ignored chatter must NOT pollute profile notes, got %+v", notes)
	}
}

func TestCompanionBrainDirectIgnoreDoesNotEmitDeltas(t *testing.T) {
	stub := &countingStubCompanion{chunks: []string{"[IGNORE]"}}
	cb := agy.NewCompanionBrainWithBackend(stub)

	var routeGot string
	var deltaCount int
	reply, err := cb.ChatWithContext(
		context.Background(),
		"你是大肥鱼",
		agy.CompanionContext{
			PackSelfName:      "大肥鱼",
			IsContinuousChat:  true,
			GuestBypassActive: true,
		},
		"知道小飞鱼直播，我我反正知道。",
		func(route, _ string) { routeGot = route },
		func(_ string) { deltaCount++ },
	)
	if err != nil {
		t.Fatalf("ChatWithContext error: %v", err)
	}
	if !reply.IsIgnored || routeGot != "ignored" {
		t.Fatalf("expected IsIgnored=true route=ignored, got reply=%+v route=%q", reply, routeGot)
	}
	if deltaCount != 0 || reply.SpokenText != "" {
		t.Fatalf("expected 0 spoken deltas for [IGNORE], got deltaCount=%d spoken=%q", deltaCount, reply.SpokenText)
	}
}
