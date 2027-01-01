package server

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
)

var (
	srvTestJPEG = []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0xFF, 0xD9}
	srvTestPNG  = []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D}
)

type stubVisionCompanion struct {
	mu           sync.Mutex
	chatChunks   []string
	visionChunks []string
	chatCalls    atomic.Int32
	visionCalls  atomic.Int32
	lastChatCtx  string
	lastVisText  string
	lastImages   []agy.ImageAttachment
}

func (s *stubVisionCompanion) SendTurn(_ context.Context, prompt string, onDelta func(delta string)) (string, error) {
	s.chatCalls.Add(1)
	s.mu.Lock()
	s.lastChatCtx = prompt
	chunks := append([]string(nil), s.chatChunks...)
	s.mu.Unlock()
	for _, c := range chunks {
		if onDelta != nil {
			onDelta(c)
		}
	}
	return "conv-chat-1", nil
}

func (s *stubVisionCompanion) SendVisionTurn(_ context.Context, prompt string, images []agy.ImageAttachment, onDelta func(delta string)) (string, error) {
	s.visionCalls.Add(1)
	s.mu.Lock()
	s.lastVisText = prompt
	s.lastImages = append([]agy.ImageAttachment(nil), images...)
	chunks := append([]string(nil), s.visionChunks...)
	s.mu.Unlock()
	for _, c := range chunks {
		if onDelta != nil {
			onDelta(c)
		}
	}
	return "conv-vis-1", nil
}

func (s *stubVisionCompanion) Close() {}

func subscribeSSEForTest(t *testing.T, h *testHarness) (<-chan sse.Event, func()) {
	t.Helper()
	return h.hub.Subscribe()
}

func waitForSSEEvent(t *testing.T, ch <-chan sse.Event, wantEvent string, timeout time.Duration) sse.Event {
	t.Helper()
	deadline := time.After(timeout)
	for {
		select {
		case rec, ok := <-ch:
			if !ok {
				t.Fatalf("SSE stream closed before receiving %q", wantEvent)
			}
			if rec.Type == wantEvent {
				return rec
			}
		case <-deadline:
			t.Fatalf("timed out waiting for SSE event %q", wantEvent)
		}
	}
}

func waitForVoiceIdle(t *testing.T, s *Server, timeout time.Duration) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if !s.hasActiveVoiceTurn() {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatal("timed out waiting for voiceCancel to become nil (voice turn leaked)")
}

func TestCaptureHappyPathStreamAndReleaseVoiceCancel(t *testing.T) {
	stub := &stubVisionCompanion{
		visionChunks: []string{"[VOICE] 这是你的机械键盘，键帽很干净！"},
	}
	h := newTestHarness(t, stub)
	evCh, stopSSE := subscribeSSEForTest(t, h)
	defer stopSSE()

	// Stage 1: high-confidence camera request emits SSE capture_request and keeps voiceCancel active.
	rIn, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"帮我拍一下桌上的东西","mode":"auto"}`))
	if err != nil || rIn.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/input failed: err=%v resp=%v", err, rIn)
	}
	var inResp voiceInputResponse
	_ = json.NewDecoder(rIn.Body).Decode(&inResp)
	rIn.Body.Close()
	if !inResp.OK || inResp.Route != "capture_camera" || inResp.Gen == 0 {
		t.Fatalf("unexpected voice input response: %+v", inResp)
	}

	capRec := waitForSSEEvent(t, evCh, "capture_request", 2*time.Second)
	var capEv model.CaptureRequestEvent
	if err := json.Unmarshal([]byte(capRec.Data), &capEv); err != nil {
		t.Fatalf("unmarshal capture_request: %v", err)
	}
	if capEv.Gen != inResp.Gen || capEv.Mode != "camera" || capEv.ExpiresInMs != 60000 || capEv.EventID == "" {
		t.Fatalf("unexpected capture_request event: %+v", capEv)
	}
	if !h.srv.hasActiveVoiceTurn() {
		t.Fatal("expected voice turn to stay active while awaiting capture result")
	}

	// Stage 3/4: POST /api/voice/capture-result with valid JPEG -> vision turn + audio_play + voice_turn_done + voiceCancel==nil.
	payload := map[string]any{
		"gen":         inResp.Gen,
		"status":      "ok",
		"source":      "camera",
		"mimeType":    "image/jpeg",
		"imageBase64": base64.StdEncoding.EncodeToString(srvTestJPEG),
		"meta":        map[string]any{"displayId": 1, "width": 1280, "height": 720},
	}
	body, _ := json.Marshal(payload)
	rCap, err := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", bytes.NewReader(body))
	if err != nil || rCap.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/capture-result failed: err=%v resp=%v", err, rCap)
	}
	var capResp voiceCaptureResultResponse
	_ = json.NewDecoder(rCap.Body).Decode(&capResp)
	rCap.Body.Close()
	if !capResp.OK || capResp.Gen != inResp.Gen || capResp.Route != "vision" {
		t.Fatalf("unexpected capture-result response: %+v", capResp)
	}

	audioRec := waitForSSEEvent(t, evCh, "audio_play", 3*time.Second)
	if !strings.Contains(string(audioRec.Data), "机械键盘") {
		t.Fatalf("expected streamed audio_play containing vision reply, got: %s", string(audioRec.Data))
	}
	doneRec := waitForSSEEvent(t, evCh, "voice_turn_done", 3*time.Second)
	var doneEv model.VoiceTurnDoneEvent
	_ = json.Unmarshal([]byte(doneRec.Data), &doneEv)
	if doneEv.Gen != inResp.Gen {
		t.Fatalf("expected voice_turn_done gen=%d, got %+v", inResp.Gen, doneEv)
	}
	waitForVoiceIdle(t, h.srv, 2*time.Second)
	if stub.visionCalls.Load() != 1 {
		t.Fatalf("expected 1 vision call, got %d", stub.visionCalls.Load())
	}
}

func TestCaptureLLMTagRouteAndBargeInCancel(t *testing.T) {
	stub := &stubVisionCompanion{
		chatChunks: []string{"[CAPTURE:SCREEN|ambiguous|请选择哪块屏幕]"},
	}
	h := newTestHarness(t, stub)
	evCh, stopSSE := subscribeSSEForTest(t, h)
	defer stopSSE()

	// Text doesn't match fast-path rules, LLM outputs [CAPTURE:SCREEN|ambiguous|...].
	rIn, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"帮我瞧一眼那个数字对不对","mode":"auto"}`))
	if err != nil || rIn.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/input failed: err=%v resp=%v", err, rIn)
	}
	var inResp voiceInputResponse
	_ = json.NewDecoder(rIn.Body).Decode(&inResp)
	rIn.Body.Close()
	if inResp.Route != "capture_screen" {
		t.Fatalf("expected capture_screen from LLM tag, got %+v", inResp)
	}

	capRec := waitForSSEEvent(t, evCh, "capture_request", 2*time.Second)
	var capEv model.CaptureRequestEvent
	_ = json.Unmarshal([]byte(capRec.Data), &capEv)
	if capEv.Mode != "screen" || capEv.TargetHint != "ambiguous" || capEv.ExpiresInMs != 12000 {
		t.Fatalf("unexpected LLM-triggered capture_request: %+v", capEv)
	}
	// Ensure consumeSpeechQueue did NOT prematurely clear voiceCancel!
	time.Sleep(100 * time.Millisecond)
	if !h.srv.hasActiveVoiceTurn() {
		t.Fatal("voiceCancel was prematurely cleared while LLM capture_request is pending")
	}

	// Barge-in with a new voice turn cancels the pending capture via SSE capture_cancel.
	rNew, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"先别看，今天星期几","mode":"auto"}`))
	if err != nil || rNew.StatusCode != http.StatusOK {
		t.Fatalf("barge-in POST /api/voice/input failed: err=%v resp=%v", err, rNew)
	}
	rNew.Body.Close()

	cancelRec := waitForSSEEvent(t, evCh, "capture_cancel", 2*time.Second)
	var cancelEv model.CaptureCancelEvent
	_ = json.Unmarshal([]byte(cancelRec.Data), &cancelEv)
	if cancelEv.Gen != inResp.Gen || cancelEv.Reason != "barge_in" {
		t.Fatalf("unexpected capture_cancel event: %+v", cancelEv)
	}

	// Stale capture-result for the canceled gen MUST return 409 Conflict.
	staleBody, _ := json.Marshal(map[string]any{
		"gen":         inResp.Gen,
		"status":      "ok",
		"source":      "screen",
		"mimeType":    "image/png",
		"imageBase64": base64.StdEncoding.EncodeToString(srvTestPNG),
	})
	rStale, _ := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", bytes.NewReader(staleBody))
	if rStale.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 Conflict for stale capture gen, got %d", rStale.StatusCode)
	}
	rStale.Body.Close()
}

func TestCaptureResultNegativeAuthSizeAndMagicBytes(t *testing.T) {
	h := newTestHarness(t, &stubVisionCompanion{})

	// 1. Unauthorized request (no Bearer token) -> 401 Unauthorized.
	rawSrv := httptest.NewServer(h.srv.Handler())
	defer rawSrv.Close()
	rUnauth, err := http.Post(rawSrv.URL+"/api/voice/capture-result", "application/json", strings.NewReader(`{"gen":1,"status":"cancelled"}`))
	if err != nil {
		t.Fatal(err)
	}
	rUnauth.Body.Close()
	if rUnauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated capture-result, got %d", rUnauth.StatusCode)
	}

	// 2. No pending capture -> 409 Conflict.
	rMissing, _ := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", strings.NewReader(`{"gen":999,"status":"cancelled"}`))
	if rMissing.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 when no pending capture, got %d", rMissing.StatusCode)
	}
	rMissing.Body.Close()

	// 3. Payload exceeding 8 MiB -> 413 Request Entity Too Large.
	oversized := `{"gen":1,"status":"ok","mimeType":"image/jpeg","imageBase64":"` + strings.Repeat("A", (8<<20)+1024) + `"}`
	rBig, err := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", strings.NewReader(oversized))
	if err != nil {
		t.Fatal(err)
	}
	rBig.Body.Close()
	if rBig.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >8 MiB payload, got %d", rBig.StatusCode)
	}

	// 4. Invalid image magic bytes on active pending capture -> 400 Bad Request and releases voiceCancel.
	rIn, _ := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"截屏看看","mode":"auto"}`))
	var inResp voiceInputResponse
	_ = json.NewDecoder(rIn.Body).Decode(&inResp)
	rIn.Body.Close()

	badImg, _ := json.Marshal(map[string]any{
		"gen":         inResp.Gen,
		"status":      "ok",
		"source":      "screen",
		"mimeType":    "image/jpeg",
		"imageBase64": base64.StdEncoding.EncodeToString([]byte("NOT_A_JPEG")),
	})
	rBad, _ := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", bytes.NewReader(badImg))
	if rBad.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid image magic bytes, got %d", rBad.StatusCode)
	}
	rBad.Body.Close()
	waitForVoiceIdle(t, h.srv, 2*time.Second)

	// 5. Invalid JSON -> 400 Bad Request.
	rBadJSON, _ := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", strings.NewReader(`{invalid`))
	if rBadJSON.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid JSON, got %d", rBadJSON.StatusCode)
	}
	rBadJSON.Body.Close()
}

func TestCaptureResultStatusBranches(t *testing.T) {
	stub := &stubVisionCompanion{
		chatChunks: []string{"好的，我纯文字回答你。"},
	}
	h := newTestHarness(t, stub)
	evCh, stopSSE := subscribeSSEForTest(t, h)
	defer stopSSE()

	startAsk := func(text string) uint64 {
		rIn, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"`+text+`","mode":"auto"}`))
		if err != nil || rIn.StatusCode != http.StatusOK {
			t.Fatalf("POST /api/voice/input failed: err=%v resp=%v", err, rIn)
		}
		var inResp voiceInputResponse
		_ = json.NewDecoder(rIn.Body).Decode(&inResp)
		rIn.Body.Close()
		waitForSSEEvent(t, evCh, "capture_request", 2*time.Second)
		return inResp.Gen
	}

	postResult := func(payload map[string]any) voiceCaptureResultResponse {
		b, _ := json.Marshal(payload)
		resp, err := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", bytes.NewReader(b))
		if err != nil || resp.StatusCode != http.StatusOK {
			body, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			t.Fatalf("POST /api/voice/capture-result failed: err=%v status=%d body=%s", err, resp.StatusCode, string(body))
		}
		var out voiceCaptureResultResponse
		_ = json.NewDecoder(resp.Body).Decode(&out)
		resp.Body.Close()
		return out
	}

	// 1. text_only -> DisableCaptureRouting text fallback
	gen1 := startAsk("帮我看看这个")
	out1 := postResult(map[string]any{"gen": gen1, "status": "text_only"})
	if out1.Route != "chat" {
		t.Fatalf("expected route=chat for text_only, got %+v", out1)
	}
	waitForSSEEvent(t, evCh, "audio_play", 2*time.Second)
	waitForVoiceIdle(t, h.srv, 2*time.Second)
	if stub.chatCalls.Load() != 1 || strings.Contains(stub.lastChatCtx, "[CAPTURE:CAMERA") {
		t.Fatalf("expected text_only chat fallback with DisableCaptureRouting=true, calls=%d", stub.chatCalls.Load())
	}

	// 2. cancelled
	gen2 := startAsk("拍一下看看")
	out2 := postResult(map[string]any{"gen": gen2, "status": "cancelled"})
	if out2.Route != "cancelled" {
		t.Fatalf("expected route=cancelled, got %+v", out2)
	}
	waitForVoiceIdle(t, h.srv, 2*time.Second)

	// 3. denied (camera) -> honest permission guidance
	gen3 := startAsk("拍一下看看")
	out3 := postResult(map[string]any{"gen": gen3, "status": "denied", "source": "camera"})
	if out3.Route != "denied" {
		t.Fatalf("expected route=denied, got %+v", out3)
	}
	audDenied := waitForSSEEvent(t, evCh, "audio_play", 2*time.Second)
	if !strings.Contains(string(audDenied.Data), "摄像头权限") {
		t.Fatalf("expected camera permission guidance, got %s", string(audDenied.Data))
	}
	waitForVoiceIdle(t, h.srv, 2*time.Second)

	// 4. blocked_sensitive -> honest interception feedback
	gen4 := startAsk("截屏看看")
	out4 := postResult(map[string]any{"gen": gen4, "status": "blocked_sensitive", "source": "screen"})
	if out4.Route != "blocked_sensitive" {
		t.Fatalf("expected route=blocked_sensitive, got %+v", out4)
	}
	audSens := waitForSSEEvent(t, evCh, "audio_play", 2*time.Second)
	if !strings.Contains(string(audSens.Data), "密码或敏感窗口") {
		t.Fatalf("expected sensitive window interception message, got %s", string(audSens.Data))
	}
	waitForVoiceIdle(t, h.srv, 2*time.Second)
}

func TestCaptureExtendPositiveAndNegative(t *testing.T) {
	stub := &stubVisionCompanion{
		visionChunks: []string{"[VOICE] 看到了，这是一张试卷！"},
	}
	h := newTestHarness(t, stub)
	evCh, stopSSE := subscribeSSEForTest(t, h)
	defer stopSSE()

	// Negative 1: unauthorized -> 401
	rawSrv := httptest.NewServer(h.srv.Handler())
	defer rawSrv.Close()
	rUnauth, err := http.Post(rawSrv.URL+"/api/voice/capture-extend", "application/json", strings.NewReader(`{"gen":1,"stage":"camera","extendMs":25000}`))
	if err != nil {
		t.Fatal(err)
	}
	rUnauth.Body.Close()
	if rUnauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated capture-extend, got %d", rUnauth.StatusCode)
	}

	// Negative 2: stale / missing gen -> 409
	rMissing, _ := h.client.Post(h.baseURL+"/api/voice/capture-extend", "application/json", strings.NewReader(`{"gen":999999,"stage":"camera","extendMs":25000}`))
	if rMissing.StatusCode != http.StatusConflict {
		t.Fatalf("expected 409 for stale capture-extend, got %d", rMissing.StatusCode)
	}
	rMissing.Body.Close()

	// Negative 3: invalid JSON -> 400
	rBad, _ := h.client.Post(h.baseURL+"/api/voice/capture-extend", "application/json", strings.NewReader(`{invalid`))
	if rBad.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for malformed JSON capture-extend, got %d", rBad.StatusCode)
	}
	rBad.Body.Close()

	// Positive: ask (6s) -> extend to camera (25s) -> still accepts capture-result (200)
	rIn, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"帮我看看这个","mode":"auto"}`))
	if err != nil || rIn.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/input failed: err=%v resp=%v", err, rIn)
	}
	var inResp voiceInputResponse
	_ = json.NewDecoder(rIn.Body).Decode(&inResp)
	rIn.Body.Close()
	waitForSSEEvent(t, evCh, "capture_request", 2*time.Second)

	extBody, _ := json.Marshal(map[string]any{
		"gen":      inResp.Gen,
		"stage":    "camera",
		"extendMs": 25000,
	})
	rExt, err := h.client.Post(h.baseURL+"/api/voice/capture-extend", "application/json", bytes.NewReader(extBody))
	if err != nil || rExt.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/capture-extend failed: err=%v resp=%v", err, rExt)
	}
	var extResp voiceCaptureExtendResponse
	_ = json.NewDecoder(rExt.Body).Decode(&extResp)
	rExt.Body.Close()
	if !extResp.OK || extResp.Gen != inResp.Gen || extResp.ExpiresInMs != 25000 {
		t.Fatalf("unexpected capture-extend response: %+v", extResp)
	}

	resBody, _ := json.Marshal(map[string]any{
		"gen":         inResp.Gen,
		"status":      "ok",
		"source":      "camera",
		"mimeType":    "image/jpeg",
		"imageBase64": base64.StdEncoding.EncodeToString(srvTestJPEG),
	})
	rRes, err := h.client.Post(h.baseURL+"/api/voice/capture-result", "application/json", bytes.NewReader(resBody))
	if err != nil || rRes.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/capture-result after extend failed: err=%v resp=%v", err, rRes)
	}
	rRes.Body.Close()
	waitForSSEEvent(t, evCh, "audio_play", 3*time.Second)
	waitForVoiceIdle(t, h.srv, 2*time.Second)
}
