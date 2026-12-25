package server

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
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

func TestWSInterleavedControlFramePreservesFragmentedData(t *testing.T) {
	var raw bytes.Buffer
	// Frame 1: FIN=0, Text, "hello "
	raw.Write([]byte{wsOpText, 6})
	raw.WriteString("hello ")
	// Frame 2: FIN=1, Ping (interleaved control frame!), "pg"
	raw.Write([]byte{0x80 | wsOpPing, 2})
	raw.WriteString("pg")
	// Frame 3: FIN=1, Continuation, "world"
	raw.Write([]byte{0x80 | wsOpContinuation, 5})
	raw.WriteString("world")

	var sawPing string
	op, payload, err := ReadWSFrameWithControl(bufio.NewReader(&raw), wsMaxPayloadBytes, func(ctrlOp byte, ctrlPayload []byte) error {
		if ctrlOp == wsOpPing {
			sawPing = string(ctrlPayload)
		}
		return nil
	})
	if err != nil {
		t.Fatalf("ReadWSFrameWithControl failed: %v", err)
	}
	if op != wsOpText || string(payload) != "hello world" || sawPing != "pg" {
		t.Fatalf("interleaved control frame corrupted fragmented data: op=%d payload=%q sawPing=%q", op, string(payload), sawPing)
	}
}

func TestWSMultiSentenceSingleStreamEndActualFormatAndSlowClientEviction(t *testing.T) {
	h := newTestHarness(t, nil)

	// Mock TTS streaming with non-default 16000Hz / 1ch / 16bit PCM format.
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/synthesize/stream":
			w.Header().Set("X-Audio-Sample-Rate", "16000")
			w.Header().Set("X-Audio-Channels", "1")
			w.Header().Set("X-Audio-Bits", "16")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte{0x01, 0x02, 0x03, 0x04})
		case "/cancel", "/shutdown":
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-ws-16k.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr

	// Connect an in-memory WS client via net.Pipe() (runs reliably inside sandbox!).
	serverConn, clientConn := net.Pipe()
	defer clientConn.Close()
	go h.srv.serveVoiceWSConn(serverConn, nil)

	br := bufio.NewReader(clientConn)
	_ = clientConn.SetReadDeadline(time.Now().Add(3 * time.Second))
	op, hello, err := ReadWSFrame(br, wsMaxPayloadBytes)
	if err != nil || op != wsOpText || !strings.Contains(string(hello), `"type":"hello"`) {
		t.Fatalf("expected hello frame, got op=%d payload=%q err=%v", op, string(hello), err)
	}

	// Stream TWO sentences in one voice turn.
	turnCtx, turnGen := h.srv.beginVoiceTurn()
	sentCh := make(chan string, 2)
	sentCh <- "第一句话先播出来。"
	sentCh <- "第二句话紧接着播。"
	close(sentCh)

	go h.srv.consumeSpeechQueue(turnCtx, turnGen, sentCh, "neko_sweet", model.EmotionHappy, nil)

	startCount := 0
	endCount := 0
	pcmFrames := 0
	gotTurnDone := false
	for !gotTurnDone {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("ReadWSFrame error: %v (starts=%d ends=%d pcm=%d)", err, startCount, endCount, pcmFrames)
		}
		if op == wsOpBinary {
			pcmFrames++
			continue
		}
		if op != wsOpText {
			continue
		}
		var msg map[string]any
		if err := json.Unmarshal(payload, &msg); err != nil {
			continue
		}
		switch msg["type"] {
		case "stream_tts_start":
			startCount++
			if sr, _ := msg["sample_rate"].(float64); int(sr) != 16000 {
				t.Fatalf("expected actual sample_rate=16000 in stream_tts_start, got %v", msg["sample_rate"])
			}
		case "stream_tts_end":
			endCount++
		case "voice_turn_done":
			gotTurnDone = true
		}
	}
	if startCount != 2 {
		t.Fatalf("expected 2 stream_tts_start frames for 2 sentences, got %d", startCount)
	}
	if endCount != 1 {
		t.Fatalf("expected EXACTLY 1 stream_tts_end for the whole turn, got %d", endCount)
	}
	if pcmFrames < 2 {
		t.Fatalf("expected >= 2 PCM binary frames, got %d", pcmFrames)
	}

	// Slow-client eviction: stalled peer never reads, broadcastFrame must NOT block and must evict it.
	slowServer, slowClient := net.Pipe()
	defer slowClient.Close()
	go h.srv.serveVoiceWSConn(slowServer, nil)
	// Drain hello on slowClient so it registers in hub, then stop reading!
	_ = slowClient.SetReadDeadline(time.Now().Add(time.Second))
	_, _, _ = ReadWSFrame(bufio.NewReader(slowClient), wsMaxPayloadBytes)

	broadcastStart := time.Now()
	for i := 0; i < wsClientSendQueue+32; i++ {
		h.srv.voiceWS.BroadcastPCM([]byte{0xAA, 0xBB, 0xCC, 0xDD})
	}
	if elapsed := time.Since(broadcastStart); elapsed > 500*time.Millisecond {
		t.Fatalf("broadcastFrame blocked on slow client (%v)", elapsed)
	}

	// Heartbeat read-deadline eviction: dead silent client is evicted automatically so HasClients() clears.
	_ = clientConn.Close()
	_ = slowClient.Close()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && h.srv.voiceWS.HasClients() {
		time.Sleep(15 * time.Millisecond)
	}
	if h.srv.voiceWS.HasClients() {
		t.Fatal("expected HasClients() == false after closing clients")
	}

	h.srv.voiceWS.setHeartbeatForTest(30*time.Millisecond, 90*time.Millisecond)
	deadSrv, deadCli := net.Pipe()
	defer deadCli.Close()
	go h.srv.serveVoiceWSConn(deadSrv, nil)
	// Read hello then go completely silent (half-open socket).
	_, _, _ = ReadWSFrame(bufio.NewReader(deadCli), wsMaxPayloadBytes)
	if !h.srv.voiceWS.HasClients() {
		t.Fatal("expected HasClients() == true after hello")
	}
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && h.srv.voiceWS.HasClients() {
		time.Sleep(15 * time.Millisecond)
	}
	if h.srv.voiceWS.HasClients() {
		t.Fatal("expected silent half-open client to be evicted by read deadline")
	}
}

func TestVoiceInputGenApprovalGuardDictationPCM16TurnDetectSilenceAndDegradedCache(t *testing.T) {
	comp := &stubCompanion{
		convID: "conv-gen-1",
		chunks: []string{"你好呀，已经帮你记下来啦。"},
	}
	h := newTestHarness(t, comp)

	// 1. POST /api/voice/input returns monotonic gen > 0.
	resp, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"测试一下","mode":"auto"}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/input failed: err=%v resp=%v", err, resp)
	}
	var inResp voiceInputResponse
	_ = json.NewDecoder(resp.Body).Decode(&inResp)
	resp.Body.Close()
	if !inResp.OK || inResp.Gen == 0 {
		t.Fatalf("expected POST /api/voice/input to return gen > 0, got %+v", inResp)
	}

	// Wait for turn completion, record stale progress before completion, and confirm later empty barge-in does NOT truncate completed turn.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) && len(h.companion.MemoryTurns()) == 0 {
		time.Sleep(15 * time.Millisecond)
	}
	// Let consumeSpeechQueue finish and clear lastProgress.
	time.Sleep(400 * time.Millisecond)
	truncated := h.srv.performBargeIn(0, 0, 0, "")
	if truncated {
		t.Fatal("expected empty barge-in after completed turn NOT to truncate memory")
	}
	if turns := h.companion.MemoryTurns(); len(turns) > 0 && strings.Contains(turns[len(turns)-1].Assistant, "[interrupted]") {
		t.Fatalf("completed turn was unexpectedly marked interrupted: %+v", turns)
	}

	// 2. StateApproval MUST NOT be overwritten on barge-in or when speech finishes!
	h.machine.SetApproval(&model.ApprovalRequest{
		RequestID: "req-keep-approval",
		ToolName:  "run_command",
		Summary:   "approval must persist",
	}, "请审批高危命令")
	if h.machine.Snapshot().State != model.StateApproval {
		t.Fatalf("expected StateApproval, got %s", h.machine.Snapshot().State)
	}
	h.srv.performBargeIn(0, 0, 0, "")
	if st := h.machine.Snapshot().State; st != model.StateApproval {
		t.Fatalf("performBargeIn overwrote StateApproval -> %s", st)
	}
	// Speech queue completion must also preserve StateApproval when an approval is pending.
	spCtx, spGen := h.srv.beginVoiceTurn()
	spCh := make(chan string, 1)
	spCh <- "审批提醒"
	close(spCh)
	h.srv.consumeSpeechQueue(spCtx, spGen, spCh, "neko_sweet", model.EmotionWorried, nil)
	if st := h.machine.Snapshot().State; st != model.StateApproval {
		t.Fatalf("consumeSpeechQueue overwrote StateApproval -> %s", st)
	}
	h.machine.SetApproval(nil, "")

	// 3. wavPlaybackDuration supports long L2 sentences (>12s, not capped at 6s).
	longWav := buildValidPCMWav(15 * time.Second)
	if dur := wavPlaybackDuration(longWav); dur < 14*time.Second || dur > 16*time.Second {
		t.Fatalf("expected ~15s wavPlaybackDuration, got %v", dur)
	}

	// 4. synthesizeCached MUST NOT store local degraded audio under cloud provider cache key!
	cloudOn := true
	fbOn := true
	cloudProv := model.VoiceProviderOpenAICompatible
	key := "sk-degrade-test-1234"
	base := "https://api.openai.com/v1"
	_, err = h.srv.deps.ConfigStore.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			CloudEnabled:    &cloudOn,
			FallbackToLocal: &fbOn,
			TTSProvider:     &cloudProv,
			OpenAICompatible: &model.VoiceProviderEndpointPatch{
				Enabled: &cloudOn,
				BaseURL: &base,
				APIKey:  &key,
			},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	failingCloudClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "upstream down", http.StatusBadGateway)
	}))
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistry(h.srv.deps.ConfigStore, h.ttsMgr, failingCloudClient)
	id, _, ok := h.srv.synthesizeCached(context.Background(), "降级缓存隔离测试", "neko_sweet", model.EmotionHappy, 1.0)
	if !ok || id == "" {
		t.Fatal("expected local fallback synthesis to succeed")
	}
	cloudCacheKey := buildTTSCacheKey("neko_sweet", model.EmotionHappy, 1.0, model.VoiceProviderOpenAICompatible, "降级缓存隔离测试")
	localCacheKey := buildTTSCacheKey("neko_sweet", model.EmotionHappy, 1.0, model.VoiceProviderLocal, "降级缓存隔离测试")
	if _, poisoned := h.srv.deps.AudioCache.GetTTS(cloudCacheKey); poisoned {
		t.Fatal("degraded local fallback audio poisoned the cloud provider cache key!")
	}
	if _, cachedLocal := h.srv.deps.AudioCache.GetTTS(localCacheKey); !cachedLocal {
		t.Fatal("expected degraded fallback audio to be stored under local provider cache key")
	}

	// Disable cloud again for local dictation & turn-detect tests.
	cloudOff := false
	localProv := model.VoiceProviderLocal
	_, _ = h.srv.deps.ConfigStore.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			CloudEnabled: &cloudOff,
			TTSProvider:  &localProv,
		},
	})
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistry(h.srv.deps.ConfigStore, h.ttsMgr, nil)

	// 5. handleVoiceDictation enforces sttBackend == "apple" guard AND supports JSON raw PCM16.
	var gotSTTSampleRate string
	var gotTurnSilence int
	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			gotSTTSampleRate = r.URL.Query().Get("sample_rate")
			_, _ = w.Write([]byte(`{"ok":true,"text":"原始pcm听写测试","engine":"qwen3_asr"}`))
		case "/vad/turn_detect":
			var body struct {
				SilenceMs int `json:"silence_ms"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			gotTurnSilence = body.SilenceMs
			_, _ = w.Write([]byte(`{"complete":true,"probability":0.88,"recommended_wait_ms":0,"engine":"heuristic"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-dict-td.local",
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistry(h.srv.deps.ConfigStore, h.ttsMgr, nil)

	pcmB64 := base64.StdEncoding.EncodeToString(make([]byte, 320))
	// With backend=apple -> 400
	rApple, _ := h.client.Post(h.baseURL+"/api/voice/dictation", "application/json",
		strings.NewReader(`{"audio_base64":"`+pcmB64+`","audio_format":"pcm16","sample_rate":16000,"backend":"apple"}`))
	if rApple.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 when handleVoiceDictation uses sttBackend=apple, got %d", rApple.StatusCode)
	}
	rApple.Body.Close()

	// With backend=qwen3_asr + JSON raw PCM16 -> 200
	rPCM, err := h.client.Post(h.baseURL+"/api/voice/dictation", "application/json",
		strings.NewReader(`{"audio_base64":"`+pcmB64+`","audio_format":"pcm16","sample_rate":16000,"backend":"qwen3_asr"}`))
	if err != nil || rPCM.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for JSON raw PCM16 dictation, got err=%v resp=%v", err, rPCM)
	}
	rPCM.Body.Close()
	if gotSTTSampleRate != "16000" {
		t.Fatalf("expected sample_rate=16000 forwarded to STT, got %q", gotSTTSampleRate)
	}

	// 6. POST /api/voice/turn-detect forwards silence_ms to voice-engine when ready.
	rTD, err := h.client.Post(h.baseURL+"/api/voice/turn-detect", "application/json",
		strings.NewReader(`{"partial_text":"帮我看一下","silence_ms":1350}`))
	if err != nil || rTD.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/turn-detect failed: err=%v resp=%v", err, rTD)
	}
	rTD.Body.Close()
	if gotTurnSilence != 1350 {
		t.Fatalf("expected silence_ms=1350 forwarded to voice-engine, got %d", gotTurnSilence)
	}
}
