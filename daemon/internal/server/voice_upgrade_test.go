package server

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voiceprovider"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

func TestWebSocketRFC6455HandshakeAndFrameCodec(t *testing.T) {
	// RFC 6455 Section 1.3 canonical test vector
	const key = "dGhlIHNhbXBsZSBub25jZQ=="
	const wantAccept = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
	if got := ComputeWebSocketAccept(key); got != wantAccept {
		t.Fatalf("ComputeWebSocketAccept = %q, want %q", got, wantAccept)
	}

	// Masked small text frame round-trip
	var buf bytes.Buffer
	mask := [4]byte{0x37, 0xfa, 0x21, 0x3d}
	if err := WriteWSFrame(&buf, wsOpText, []byte(`{"type":"abort","played_ms":420}`), true, mask); err != nil {
		t.Fatalf("WriteWSFrame text failed: %v", err)
	}
	op, payload, err := ReadWSFrame(bufio.NewReader(&buf), wsMaxPayloadBytes)
	if err != nil || op != wsOpText || string(payload) != `{"type":"abort","played_ms":420}` {
		t.Fatalf("ReadWSFrame text mismatch: op=%d payload=%q err=%v", op, string(payload), err)
	}

	// Extended 16-bit binary PCM frame (>125 bytes) round-trip
	pcm := bytes.Repeat([]byte{0x12, 0x34}, 512)
	buf.Reset()
	if err := WriteWSFrame(&buf, wsOpBinary, pcm, false, [4]byte{}); err != nil {
		t.Fatalf("WriteWSFrame binary failed: %v", err)
	}
	op, payload, err = ReadWSFrame(bufio.NewReader(&buf), wsMaxPayloadBytes)
	if err != nil || op != wsOpBinary || !bytes.Equal(payload, pcm) {
		t.Fatalf("ReadWSFrame binary mismatch: op=%d len=%d err=%v", op, len(payload), err)
	}

	// Negative case: frame exceeding maxPayload must fail cleanly
	buf.Reset()
	_ = WriteWSFrame(&buf, wsOpBinary, make([]byte, 300), false, [4]byte{})
	if _, _, err := ReadWSFrame(bufio.NewReader(&buf), 100); err == nil {
		t.Fatal("expected error for oversized WS frame")
	}
}

func TestVoiceWebSocketStreamingPCMDetailCardAndBargeIn(t *testing.T) {
	comp := &stubCompanion{
		convID: "ws-comp-1",
		chunks: []string{
			"[LEVEL:L3]\n[VOICE] 帮你排查完了，详情都在卡片里。\n[CARD]\n## 根因分析\n- 超时配置偏小\n```go\ntimeout := 8 * time.Second\n```",
		},
	}
	h := newTestHarness(t, comp)

	// Override TTS mock to support POST /synthesize/stream?format=pcm
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/synthesize/stream":
			w.Header().Set("X-Audio-Sample-Rate", "24000")
			w.Header().Set("X-Audio-Channels", "1")
			w.Header().Set("X-Audio-Bits", "16")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte{0x10, 0x20, 0x30, 0x40, 0x50, 0x60})
		case "/cancel", "/shutdown":
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-ws-tts.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr

	// Negative WS check: plain HTTP GET without Upgrade header -> 426 Upgrade Required
	respNoUpgrade, err := h.client.Get(h.baseURL + "/ws/voice")
	if err != nil || respNoUpgrade.StatusCode != http.StatusUpgradeRequired {
		t.Fatalf("expected 426 without websocket upgrade, got err=%v resp=%v", err, respNoUpgrade)
	}
	respNoUpgrade.Body.Close()

	// Spin up real loopback httptest.Server for Hijack() TCP WebSocket handshake.
	ts := httptest.NewServer(h.handler)
	defer ts.Close()

	addr := strings.TrimPrefix(ts.URL, "http://")
	conn, err := net.DialTimeout("tcp", addr, 2*time.Second)
	if err != nil {
		t.Fatalf("dial ws server: %v", err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))

	wsKey := "dGhlIHNhbXBsZSBub25jZQ=="
	reqStr := fmt.Sprintf("GET /ws/voice HTTP/1.1\r\nHost: %s\r\nAuthorization: Bearer %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\nOrigin: http://127.0.0.1:17388\r\n\r\n", addr, h.srv.AuthToken(), wsKey)
	if _, err := conn.Write([]byte(reqStr)); err != nil {
		t.Fatalf("write ws handshake: %v", err)
	}

	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "101 Switching Protocols") {
		t.Fatalf("expected 101 Switching Protocols, got %q err=%v", statusLine, err)
	}
	var gotAccept string
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatalf("read handshake header: %v", err)
		}
		if line == "\r\n" {
			break
		}
		if strings.HasPrefix(strings.ToLower(line), "sec-websocket-accept:") {
			gotAccept = strings.TrimSpace(strings.SplitN(line, ":", 2)[1])
		}
	}
	if gotAccept != ComputeWebSocketAccept(wsKey) {
		t.Fatalf("bad Sec-WebSocket-Accept: %q", gotAccept)
	}

	// Read initial hello text frame
	op, helloPayload, err := ReadWSFrame(br, wsMaxPayloadBytes)
	if err != nil || op != wsOpText || !strings.Contains(string(helloPayload), `"type":"hello"`) {
		t.Fatalf("expected hello frame, got op=%d payload=%q err=%v", op, string(helloPayload), err)
	}

	// Subscribe to SSE to confirm voice_detail_card is ALSO broadcast over SSE
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Trigger L3 voice input -> expect stream_tts_start, binary PCM frame, detail_card, and voice_turn_done on WS!
	reqIn, _ := http.NewRequest(http.MethodPost, ts.URL+"/api/voice/input", strings.NewReader(`{"text":"展开说说怎么排查超时","mode":"auto"}`))
	reqIn.Header.Set("Content-Type", "application/json")
	reqIn.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
	respIn, err := ts.Client().Do(reqIn)
	if err != nil || respIn.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/input failed: err=%v resp=%v", err, respIn)
	}
	respIn.Body.Close()

	gotStart := false
	gotPCM := false
	gotCardWS := false
	gotTurnDone := false
	for !(gotStart && gotPCM && gotCardWS && gotTurnDone) {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("ReadWSFrame failed (start=%v pcm=%v card=%v done=%v): %v", gotStart, gotPCM, gotCardWS, gotTurnDone, err)
		}
		if op == wsOpBinary {
			if len(payload) == 6 && payload[0] == 0x10 {
				gotPCM = true
			}
			continue
		}
		if op == wsOpText {
			s := string(payload)
			switch {
			case strings.Contains(s, `"type":"stream_tts_start"`):
				gotStart = true
			case strings.Contains(s, `"type":"detail_card"`):
				if !strings.Contains(s, "根因分析") || !strings.Contains(s, `"level":"L3"`) {
					t.Fatalf("unexpected detail_card WS payload: %s", s)
				}
				gotCardWS = true
			case strings.Contains(s, `"type":"voice_turn_done"`):
				gotTurnDone = true
			}
		}
	}

	// Verify SSE also received voice_detail_card
	gotCardSSE := false
	deadline := time.After(2 * time.Second)
	for !gotCardSSE {
		select {
		case ev := <-sseCh:
			if ev.Type == "voice_detail_card" {
				var card model.VoiceDetailCardEvent
				if err := json.Unmarshal(ev.Data, &card); err == nil && card.Level == "L3" && card.Title == "根因分析" {
					gotCardSSE = true
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for voice_detail_card SSE event")
		}
	}

	// Send uplink played_progress + abort frame over WS -> expect audio_stop + truncated memory!
	mask := [4]byte{1, 2, 3, 4}
	_ = WriteWSFrame(conn, wsOpText, []byte(`{"type":"played_progress","gen":1,"played_ms":900,"spoken_chars":6,"partial_spoken_text":"帮你排查完了"}`), true, mask)
	_ = WriteWSFrame(conn, wsOpText, []byte(`{"type":"abort","gen":1}`), true, mask)

	gotStop := false
	for !gotStop {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("waiting for audio_stop over WS failed: %v", err)
		}
		if op == wsOpText && strings.Contains(string(payload), `"type":"audio_stop"`) {
			gotStop = true
		}
	}

	turns := h.companion.MemoryTurns()
	if len(turns) == 0 || !strings.Contains(turns[len(turns)-1].Assistant, "[interrupted]") || !strings.Contains(turns[len(turns)-1].Assistant, "帮你排查完了") {
		t.Fatalf("expected truncated memory after WS abort, got %+v", turns)
	}
}

func TestWarmupDefaultTargetWarmsBothSTTAndTTS(t *testing.T) {
	h := newTestHarness(t, nil)
	var sttWarmed atomic.Int32
	var healthHits atomic.Int32

	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			healthHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/warmup":
			sttWarmed.Add(1)
			_, _ = w.Write([]byte(`{"ok":true}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-warmup.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr

	resp, err := h.client.Post(h.baseURL+"/api/voice/warmup", "application/json", strings.NewReader(`{}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/warmup default failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if sttWarmed.Load() >= 1 && healthHits.Load() >= 2 {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if sttWarmed.Load() < 1 || h.ttsMgr.Status() != tts.StatusReady {
		t.Fatalf("expected default warmup to warm BOTH STT and TTS, sttWarmed=%d ttsStatus=%s", sttWarmed.Load(), h.ttsMgr.Status())
	}
}

func TestVoiceDictationTurnDetectAndProvidersEndpoints(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1. POST /api/voice/dictation with JSON text (phonetic correction + filler removal + intent)
	rDict, err := h.client.Post(
		h.baseURL+"/api/voice/dictation",
		"application/json",
		strings.NewReader(`{"text":"呃，那个，帮我帮我检查一下反重力和道克的波德日志","active_app":"Cursor","window_title":"server.go","route_hint":"auto"}`),
	)
	if err != nil || rDict.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/dictation failed: err=%v resp=%v", err, rDict)
	}
	var dictOut struct {
		OK        bool   `json:"ok"`
		Text      string `json:"text"`
		RawText   string `json:"raw_text"`
		Intent    string `json:"intent"`
		Degraded  bool   `json:"degraded"`
		Engine    string `json:"engine"`
		LatencyMs int    `json:"latency_ms"`
	}
	_ = json.NewDecoder(rDict.Body).Decode(&dictOut)
	rDict.Body.Close()
	if !dictOut.OK || !strings.Contains(dictOut.Text, "Antigravity") || !strings.Contains(dictOut.Text, "Docker") || !strings.Contains(dictOut.Text, "Pod日志") {
		t.Fatalf("unexpected dictation correction: %+v", dictOut)
	}
	if strings.HasPrefix(dictOut.Text, "呃") || strings.Contains(dictOut.Text, "帮我帮我") {
		t.Fatalf("dictation fillers/stutter not cleaned: %q", dictOut.Text)
	}
	if dictOut.Intent != "dispatch" {
		t.Fatalf("expected intent=dispatch for route_hint=auto task phrase, got %q", dictOut.Intent)
	}

	// Negative dictation case: empty payload returns 400
	rDictBad, _ := h.client.Post(h.baseURL+"/api/voice/dictation", "application/json", strings.NewReader(`{}`))
	if rDictBad.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty dictation request, got %d", rDictBad.StatusCode)
	}
	rDictBad.Body.Close()

	// Negative WAV header checks: corrupted audio/wav & bad JSON base64 MUST return HTTP 400
	rBadWav1, _ := h.client.Post(h.baseURL+"/api/voice/transcribe", "audio/wav", strings.NewReader("NOT_A_REAL_WAV_GARBAGE_BYTES"))
	if rBadWav1.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid audio/wav on /api/voice/transcribe, got %d", rBadWav1.StatusCode)
	}
	rBadWav1.Body.Close()

	rBadWav2, _ := h.client.Post(h.baseURL+"/api/voice/transcribe", "application/json", strings.NewReader(`{"audioBase64":"Tk9UX0FfV0FWX0dBUkJBR0U="}`))
	if rBadWav2.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid JSON WAV on /api/voice/transcribe, got %d", rBadWav2.StatusCode)
	}
	rBadWav2.Body.Close()

	rBadWav3, _ := h.client.Post(h.baseURL+"/api/voice/dictation", "audio/wav", strings.NewReader("NOT_A_REAL_WAV_GARBAGE_BYTES"))
	if rBadWav3.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid audio/wav on /api/voice/dictation, got %d", rBadWav3.StatusCode)
	}
	rBadWav3.Body.Close()

	// Dictation punctuationless leading filler + route_hint aliases ("type" -> "dictation", "ask_pet" -> "chat")
	rBare, _ := h.client.Post(h.baseURL+"/api/voice/dictation", "application/json", strings.NewReader(`{"text":"呃那个帮我看下大飞鱼的 k8s pod 状态","route_hint":"ask_pet"}`))
	var bareOut struct {
		Text   string `json:"text"`
		Intent string `json:"intent"`
	}
	_ = json.NewDecoder(rBare.Body).Decode(&bareOut)
	rBare.Body.Close()
	if bareOut.Text != "帮我看下大肥鱼的 K8s Pod 状态" || bareOut.Intent != "chat" {
		t.Fatalf("unexpected bare filler / ask_pet result: %+v", bareOut)
	}

	// Binary dictation fallback to query draft_text + route_hint=type when STT backend fails
	failTTS := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "stt down", http.StatusServiceUnavailable)
	}))
	origTTS := h.srv.deps.TTS
	h.srv.deps.TTS = tts.NewManager(tts.Options{
		BaseURL:      "http://fail-stt.local",
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   failTTS,
		DisableSpawn: true,
	})
	validWav := make([]byte, 48)
	copy(validWav[0:4], "RIFF")
	copy(validWav[8:12], "WAVE")
	rBinFb, err := h.client.Post(h.baseURL+"/api/voice/dictation?route_hint=type&draft_text=%E5%91%83%E9%82%A3%E4%B8%AA%E6%B5%8B%E8%AF%95%E4%B8%8A%E5%B1%8F&backend=qwen3_asr", "audio/wav", bytes.NewReader(validWav))
	h.srv.deps.TTS = origTTS
	if err != nil || rBinFb.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 graceful draft_text fallback, got err=%v resp=%v", err, rBinFb)
	}
	var binFbOut struct {
		OK       bool   `json:"ok"`
		Text     string `json:"text"`
		Intent   string `json:"intent"`
		Degraded bool   `json:"degraded"`
	}
	_ = json.NewDecoder(rBinFb.Body).Decode(&binFbOut)
	rBinFb.Body.Close()
	if !binFbOut.OK || !binFbOut.Degraded || binFbOut.Text != "测试上屏" || binFbOut.Intent != "dictation" {
		t.Fatalf("unexpected binary draft_text fallback output: %+v", binFbOut)
	}

	// 2. POST /api/voice/turn-detect (local heuristic fallback when voice-engine sleeping)
	rTD1, err := h.client.Post(h.baseURL+"/api/voice/turn-detect", "application/json", strings.NewReader(`{"partial_text":"我觉得这个问题是因为"}`))
	if err != nil || rTD1.StatusCode != http.StatusOK {
		t.Fatalf("turn-detect incomplete failed: err=%v resp=%v", err, rTD1)
	}
	var td1 tts.TurnDetectResponse
	_ = json.NewDecoder(rTD1.Body).Decode(&td1)
	rTD1.Body.Close()
	if td1.Complete || td1.RecommendedWaitMs < 500 || td1.Engine != "daemon-heuristic" {
		t.Fatalf("expected incomplete turn with wait>500ms, got %+v", td1)
	}

	rTD2, _ := h.client.Post(h.baseURL+"/api/voice/turn-detect", "application/json", strings.NewReader(`{"partial_text":"帮我把测试跑一遍吧。"}`))
	var td2 tts.TurnDetectResponse
	_ = json.NewDecoder(rTD2.Body).Decode(&td2)
	rTD2.Body.Close()
	if !td2.Complete || td2.Probability < 0.8 {
		t.Fatalf("expected complete turn, got %+v", td2)
	}

	// 3. GET /api/voice/providers & POST /api/voice/providers/test
	rProv, err := h.client.Get(h.baseURL + "/api/voice/providers")
	if err != nil || rProv.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/voice/providers failed: err=%v resp=%v", err, rProv)
	}
	var ov voiceprovider.ProvidersOverview
	_ = json.NewDecoder(rProv.Body).Decode(&ov)
	rProv.Body.Close()
	if ov.CloudEnabled || ov.STTProvider != model.VoiceProviderLocal || ov.TTSProvider != model.VoiceProviderLocal || len(ov.Providers) < 5 {
		t.Fatalf("unexpected default providers overview: %+v", ov)
	}

	// Save a cloud API key via POST /api/config and verify GET /api/config + GET /api/voice/providers NEVER leak plaintext key!
	secretKey := "sk-very-secret-token-998877"
	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{
		"voiceVerbosity": "concise",
		"voiceProviders": {
			"dashscope": {"apiKey": "`+secretKey+`"}
		}
	}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/config failed: err=%v resp=%v", err, rCfg)
	}
	cfgRespBytes, _ := os.ReadFile(h.srv.deps.ConfigStore.Path())
	_ = cfgRespBytes
	var cfgRespBuf bytes.Buffer
	_, _ = cfgRespBuf.ReadFrom(rCfg.Body)
	rCfg.Body.Close()
	if strings.Contains(cfgRespBuf.String(), secretKey) {
		t.Fatalf("POST /api/config leaked plaintext API key: %s", cfgRespBuf.String())
	}

	rProv2, _ := h.client.Get(h.baseURL + "/api/voice/providers")
	var provBuf bytes.Buffer
	_, _ = provBuf.ReadFrom(rProv2.Body)
	rProv2.Body.Close()
	if strings.Contains(provBuf.String(), secretKey) || !strings.Contains(provBuf.String(), "sk-****8877") {
		t.Fatalf("GET /api/voice/providers key masking failed: %s", provBuf.String())
	}

	// Negative test: POST /api/voice/providers/test on disabled cloud provider returns 400 (never silent)
	rTestCloud, err := h.client.Post(h.baseURL+"/api/voice/providers/test", "application/json", strings.NewReader(`{"provider":"dashscope","capability":"tts"}`))
	if err != nil || rTestCloud.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for disabled cloud provider test, got err=%v resp=%v", err, rTestCloud)
	}
	rTestCloud.Body.Close()

	// Positive test: POST /api/voice/providers/test on local provider succeeds
	rTestLocal, err := h.client.Post(h.baseURL+"/api/voice/providers/test", "application/json", strings.NewReader(`{"provider":"local","capability":"both"}`))
	if err != nil || rTestLocal.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for local provider test, got err=%v resp=%v", err, rTestLocal)
	}
	rTestLocal.Body.Close()
}

func TestTTSCacheKeyIncludesSpeedAndCustomRefFingerprint(t *testing.T) {
	k1 := buildTTSCacheKey("neko_sweet", model.EmotionHappy, 1.0, "local", "你好")
	k2 := buildTTSCacheKey("neko_sweet", model.EmotionHappy, 1.25, "local", "你好")
	if k1 == k2 {
		t.Fatalf("expected different cache keys for different speeds: %q vs %q", k1, k2)
	}

	customDir := filepath.Join(t.TempDir(), "custom_voices")
	if err := voices.InitCustomStore(customDir); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = voices.InitCustomStore("") }()

	wav1 := append([]byte("RIFF\x24\x00\x00\x00WAVEfmt "), []byte("PAYLOAD_ONE_1234")...)
	imp, err := voices.ImportCustom(voices.ImportVoiceParams{
		ID:     "custom_fp_test",
		Name:   "指纹测试音色",
		Reader: bytes.NewReader(wav1),
	})
	if err != nil {
		t.Fatal(err)
	}
	ck1 := buildTTSCacheKey(imp.ID, model.EmotionHappy, 1.0, "local", "测试")

	// Modify custom reference WAV file size & mtime -> cache key must change immediately!
	time.Sleep(15 * time.Millisecond)
	wav2 := append([]byte("RIFF\x30\x00\x00\x00WAVEfmt "), []byte("PAYLOAD_TWO_UPDATED_567890")...)
	if err := os.WriteFile(imp.RefAudio, wav2, 0o644); err != nil {
		t.Fatal(err)
	}
	ck2 := buildTTSCacheKey(imp.ID, model.EmotionHappy, 1.0, "local", "测试")
	if ck1 == ck2 {
		t.Fatalf("expected cache key to invalidate when custom ref audio changes: %q vs %q", ck1, ck2)
	}
}
