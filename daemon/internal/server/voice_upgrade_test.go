package server

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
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

func TestVoiceWSBargeInFlushesPendingPCMAndPreservesControlFrames(t *testing.T) {
	t.Run("DropsQueuedPCMAndKeepsControlFramesOnWSAbort", func(t *testing.T) {
		h := newTestHarness(t, nil)

		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		go h.srv.serveVoiceWSConn(serverConn, nil)

		br := bufio.NewReader(clientConn)
		_ = clientConn.SetDeadline(time.Now().Add(5 * time.Second))
		op, hello, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil || op != wsOpText || !strings.Contains(string(hello), `"type":"hello"`) {
			t.Fatalf("expected hello frame, got op=%d payload=%q err=%v", op, string(hello), err)
		}

		// Grab the registered client to observe its queue state deterministically.
		h.srv.voiceWS.mu.RLock()
		var wsClient *voiceWSClient
		for c := range h.srv.voiceWS.clients {
			wsClient = c
		}
		h.srv.voiceWS.mu.RUnlock()
		if wsClient == nil {
			t.Fatal("expected registered voiceWSClient")
		}

		clientQueueLen := func() int {
			wsClient.sendMu.Lock()
			defer wsClient.sendMu.Unlock()
			return wsClient.sendCount
		}

		turnCtx, turnGen := h.srv.beginVoiceTurn()

		// Send an initial text frame: because net.Pipe() is synchronous and clientConn
		// is not reading yet, runWriter pops this frame and blocks on WriteWSFrame.
		h.srv.voiceWS.BroadcastJSON(map[string]any{
			"type": "stream_tts_start",
			"gen":  turnGen,
		})
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) && clientQueueLen() > 0 {
			time.Sleep(2 * time.Millisecond)
		}
		if clientQueueLen() != 0 {
			t.Fatalf("expected initial frame to be in-flight in runWriter, queueLen=%d", clientQueueLen())
		}

		// Enqueue 10 binary PCM frames, 1 critical control frame, and 10 more binary PCM frames.
		// All 21 frames remain queued in sendBuf while runWriter is blocked on stream_tts_start.
		for i := 0; i < 10; i++ {
			h.srv.voiceWS.BroadcastPCM([]byte{0xAA, byte(i), 0xBB, 0xCC})
		}
		h.srv.voiceWS.BroadcastJSON(map[string]any{
			"type":  "detail_card",
			"id":    "card-preserved",
			"gen":   turnGen,
			"title": "Preserved Control Frame",
		})
		for i := 10; i < 20; i++ {
			h.srv.voiceWS.BroadcastPCM([]byte{0xDD, byte(i), 0xEE, 0xFF})
		}
		if got := clientQueueLen(); got != 21 {
			t.Fatalf("expected 21 queued frames before abort, got %d", got)
		}

		// Send uplink WS abort frame from client: serveVoiceWSConn reads it concurrently
		// with runWriter, invokes performBargeIn -> DropPendingPCM -> BroadcastJSON(audio_stop).
		abortPayload := fmt.Sprintf(`{"type":"abort","gen":%d,"played_ms":380,"spoken_chars":5}`, turnGen)
		if err := WriteWSFrame(clientConn, wsOpText, []byte(abortPayload), true, [4]byte{1, 3, 5, 7}); err != nil {
			t.Fatalf("WriteWSFrame abort failed: %v", err)
		}

		// Wait until abort has cancelled the turn and compacted the queue down to [detail_card, audio_stop].
		deadline = time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			if turnCtx.Err() != nil && clientQueueLen() == 2 {
				break
			}
			time.Sleep(5 * time.Millisecond)
		}
		if turnCtx.Err() == nil {
			t.Fatal("expected turnCtx to be cancelled by WS abort")
		}
		if got := clientQueueLen(); got != 2 {
			t.Fatalf("expected 20 PCM frames dropped leaving [detail_card, audio_stop], got queueLen=%d", got)
		}

		// Now drain client frames and verify ZERO queued PCM frames leaked and control order is intact.
		var textTypes []string
		pcmReceived := 0
		var stopMsg map[string]any
		for {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("ReadWSFrame failed: %v (types=%v pcm=%d)", err, textTypes, pcmReceived)
			}
			if op == wsOpBinary {
				pcmReceived++
				continue
			}
			if op != wsOpText {
				continue
			}
			var msg map[string]any
			if err := json.Unmarshal(payload, &msg); err != nil {
				t.Fatalf("unmarshal text frame: %v", err)
			}
			typ, _ := msg["type"].(string)
			textTypes = append(textTypes, typ)
			if typ == "audio_stop" {
				stopMsg = msg
				break
			}
		}

		if pcmReceived != 0 {
			t.Fatalf("expected 0 stale binary PCM frames after barge-in flush, got %d", pcmReceived)
		}
		wantOrder := []string{"stream_tts_start", "detail_card", "audio_stop"}
		if strings.Join(textTypes, ",") != strings.Join(wantOrder, ",") {
			t.Fatalf("control frame order mismatch: got %v, want %v", textTypes, wantOrder)
		}
		if gotGen, _ := stopMsg["gen"].(float64); uint64(gotGen) != turnGen {
			t.Fatalf("audio_stop gen = %v, want %d", stopMsg["gen"], turnGen)
		}
		if gotReason, _ := stopMsg["reason"].(string); gotReason != "barge_in" {
			t.Fatalf("audio_stop reason = %q, want %q", gotReason, "barge_in")
		}
	})

	t.Run("InterruptsStreamingPipelineWithInterruptedTrue", func(t *testing.T) {
		h := newTestHarness(t, nil)

		releaseSecondChunk := make(chan struct{})
		defer close(releaseSecondChunk)
		streamingRT := roundTripFunc(func(r *http.Request) (*http.Response, error) {
			switch r.URL.Path {
			case "/health":
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     http.Header{"Content-Type": []string{"application/json"}},
					Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
				}, nil
			case "/synthesize/stream":
				pr, pw := io.Pipe()
				go func() {
					defer pw.Close()
					_, _ = pw.Write([]byte{0x11, 0x22, 0x33, 0x44})
					select {
					case <-r.Context().Done():
						return
					case <-releaseSecondChunk:
						_, _ = pw.Write([]byte{0x99, 0x88, 0x77, 0x66})
					}
				}()
				hdr := make(http.Header)
				hdr.Set("X-Audio-Sample-Rate", "24000")
				hdr.Set("X-Audio-Channels", "1")
				hdr.Set("X-Audio-Bits", "16")
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     hdr,
					Body:       pr,
				}, nil
			case "/cancel", "/shutdown":
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     make(http.Header),
					Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
				}, nil
			default:
				return &http.Response{
					StatusCode: http.StatusNotFound,
					Header:     make(http.Header),
					Body:       io.NopCloser(strings.NewReader("not found")),
				}, nil
			}
		})
		ttsClient := &http.Client{Transport: streamingRT}

		h.ttsMgr.Close()
		h.ttsMgr = tts.NewManager(tts.Options{
			BaseURL:      "http://mock-ws-bargein-stream.local",
			RepoRoot:     h.repoRoot,
			CfgStore:     h.srv.deps.ConfigStore,
			HTTPClient:   ttsClient,
			DisableSpawn: true,
		})
		h.srv.deps.TTS = h.ttsMgr
		h.srv.deps.VoiceProviders = voiceprovider.NewRegistry(h.srv.deps.ConfigStore, h.ttsMgr, nil)

		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		go h.srv.serveVoiceWSConn(serverConn, nil)

		br := bufio.NewReader(clientConn)
		_ = clientConn.SetDeadline(time.Now().Add(5 * time.Second))
		if op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes); err != nil || op != wsOpText || !strings.Contains(string(payload), `"type":"hello"`) {
			t.Fatalf("expected hello frame, got op=%d payload=%q err=%v", op, string(payload), err)
		}

		turnCtx, turnGen := h.srv.beginVoiceTurn()
		sentCh := make(chan string, 2)
		sentCh <- "第一段正在播报中。"
		sentCh <- "第二段不应该被播出来。"
		// Keep sentCh open briefly to verify consumeSpeechQueue wakes promptly on ctx cancel.
		doneQueue := make(chan struct{})
		go func() {
			defer close(doneQueue)
			h.srv.consumeSpeechQueue(turnCtx, turnGen, sentCh, "neko_sweet", model.EmotionHappy, nil)
		}()

		// Wait until first PCM chunk arrives, then immediately trigger barge-in.
		gotFirstPCM := false
		for !gotFirstPCM {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("waiting for first PCM chunk failed: %v", err)
			}
			if op == wsOpBinary && len(payload) == 4 && payload[0] == 0x11 {
				gotFirstPCM = true
			}
		}

		h.srv.performBargeIn(turnGen, 150, 2, "")

		gotStop := false
		gotEndInterrupted := false
		for !(gotStop && gotEndInterrupted) {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("waiting for audio_stop + stream_tts_end failed (stop=%v end=%v): %v", gotStop, gotEndInterrupted, err)
			}
			if op == wsOpBinary {
				if len(payload) > 0 && payload[0] == 0x99 {
					t.Fatal("received stale second PCM chunk after barge-in")
				}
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
			case "audio_stop":
				if g, _ := msg["gen"].(float64); uint64(g) == turnGen && msg["reason"] == "barge_in" {
					gotStop = true
				}
			case "stream_tts_end":
				if g, _ := msg["gen"].(float64); uint64(g) == turnGen {
					interrupted, _ := msg["interrupted"].(bool)
					if !interrupted {
						t.Fatalf("expected stream_tts_end interrupted=true on barge-in, got %+v", msg)
					}
					gotEndInterrupted = true
				}
			}
		}

		select {
		case <-doneQueue:
		case <-time.After(2 * time.Second):
			t.Fatal("consumeSpeechQueue did not exit promptly after barge-in")
		}
		close(sentCh)
	})
}

func TestVoiceWSConcurrentFlushDisconnectAndStaleGenAbort(t *testing.T) {
	t.Run("ConcurrentBroadcastFlushAndDisconnectNoRaceOrDeadlock", func(t *testing.T) {
		h := newTestHarness(t, nil)

		const clientCount = 6
		clientConns := make([]net.Conn, 0, clientCount)
		for i := 0; i < clientCount; i++ {
			srvConn, cliConn := net.Pipe()
			clientConns = append(clientConns, cliConn)
			go h.srv.serveVoiceWSConn(srvConn, nil)

			// Half of the clients drain frames continuously; the other half stall to exercise slow-client eviction + disconnect races.
			if i%2 == 0 {
				go func(c net.Conn) {
					br := bufio.NewReader(c)
					for {
						if _, _, err := ReadWSFrame(br, wsMaxPayloadBytes); err != nil {
							return
						}
					}
				}(cliConn)
			}
		}

		// Give goroutines a moment to register clients.
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) && !h.srv.voiceWS.HasClients() {
			time.Sleep(5 * time.Millisecond)
		}

		var wg sync.WaitGroup
		// Concurrent PCM broadcasters
		for w := 0; w < 4; w++ {
			wg.Add(1)
			go func(id int) {
				defer wg.Done()
				chunk := []byte{byte(id), 0x01, 0x02, 0x03, 0x04, 0x05}
				for i := 0; i < 120; i++ {
					h.srv.voiceWS.BroadcastPCM(chunk)
					if i%15 == 0 {
						h.srv.voiceWS.BroadcastJSON(map[string]any{"type": "keepalive_ack", "seq": i})
					}
				}
			}(w)
		}

		// Concurrent FlushBinaryFrames / DropPendingPCM callers
		for f := 0; f < 3; f++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for i := 0; i < 100; i++ {
					_ = h.srv.voiceWS.FlushBinaryFrames()
					_ = h.srv.voiceWS.DropPendingPCM()
				}
			}()
		}

		// Disconnect clients mid-flight
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i, c := range clientConns {
				if i%2 == 0 {
					time.Sleep(5 * time.Millisecond)
				}
				_ = c.Close()
			}
		}()

		done := make(chan struct{})
		go func() {
			wg.Wait()
			close(done)
		}()

		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("deadlock detected during concurrent BroadcastPCM + FlushBinaryFrames + disconnect")
		}

		deadline = time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) && h.srv.voiceWS.HasClients() {
			time.Sleep(10 * time.Millisecond)
		}
		if h.srv.voiceWS.HasClients() {
			t.Fatal("expected HasClients() == false after all clients disconnected")
		}
	})

	t.Run("StaleGenAbortDoesNotBreakNewTurnPCMStreaming", func(t *testing.T) {
		h := newTestHarness(t, nil)

		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		go h.srv.serveVoiceWSConn(serverConn, nil)

		br := bufio.NewReader(clientConn)
		_ = clientConn.SetDeadline(time.Now().Add(5 * time.Second))
		if op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes); err != nil || op != wsOpText || !strings.Contains(string(payload), `"type":"hello"`) {
			t.Fatalf("expected hello frame, got op=%d payload=%q err=%v", op, string(payload), err)
		}

		// Turn 1: start and abort normally.
		turn1Ctx, gen1 := h.srv.beginVoiceTurn()
		h.srv.performBargeIn(gen1, 200, 3, "")
		if turn1Ctx.Err() == nil {
			t.Fatal("expected turn 1 context cancelled")
		}
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil || op != wsOpText || !strings.Contains(string(payload), `"type":"audio_stop"`) {
			t.Fatalf("expected audio_stop for gen1, got op=%d payload=%q err=%v", op, string(payload), err)
		}

		// Turn 2: start a newer turn (gen2 > gen1).
		turn2Ctx, gen2 := h.srv.beginVoiceTurn()
		if gen2 <= gen1 {
			t.Fatalf("expected gen2 (%d) > gen1 (%d)", gen2, gen1)
		}

		// Fire a stale-gen abort for gen1 both directly and via WS uplink.
		if truncated := h.srv.performBargeIn(gen1, 500, 10, "stale"); truncated {
			t.Fatal("expected stale-gen performBargeIn to return false")
		}
		staleAbort := fmt.Sprintf(`{"type":"abort","gen":%d,"played_ms":500}`, gen1)
		if err := WriteWSFrame(clientConn, wsOpText, []byte(staleAbort), true, [4]byte{9, 8, 7, 6}); err != nil {
			t.Fatalf("write stale WS abort failed: %v", err)
		}
		// Give serveVoiceWSConn a brief window to process the stale WS abort frame.
		time.Sleep(30 * time.Millisecond)

		if turn2Ctx.Err() != nil {
			t.Fatal("stale-gen abort must NOT cancel newer turn 2")
		}
		if gotGen := h.srv.voiceGen.Load(); gotGen != gen2 {
			t.Fatalf("stale-gen abort mutated voiceGen: got %d, want %d", gotGen, gen2)
		}

		// Subsequent new-turn PCM streaming must continue cleanly without spurious audio_stop.
		wantPCM := []byte{0x42, 0x43, 0x44, 0x45}
		h.srv.voiceWS.BroadcastJSON(map[string]any{"type": "stream_tts_start", "gen": gen2})
		h.srv.voiceWS.BroadcastPCM(wantPCM)
		h.srv.voiceWS.BroadcastJSON(map[string]any{"type": "stream_tts_end", "gen": gen2, "bytes": len(wantPCM)})

		gotStart := false
		gotPCM := false
		gotEnd := false
		for !(gotStart && gotPCM && gotEnd) {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("reading turn 2 frames failed: %v", err)
			}
			if op == wsOpBinary {
				if bytes.Equal(payload, wantPCM) {
					gotPCM = true
				}
				continue
			}
			if op != wsOpText {
				continue
			}
			var msg map[string]any
			_ = json.Unmarshal(payload, &msg)
			switch msg["type"] {
			case "audio_stop":
				t.Fatalf("unexpected audio_stop during active turn 2 after stale gen1 abort: %+v", msg)
			case "stream_tts_start":
				gotStart = true
			case "stream_tts_end":
				gotEnd = true
			}
		}

		// Valid abort on gen2 should still work normally.
		h.srv.performBargeIn(gen2, 100, 2, "")
		if turn2Ctx.Err() == nil {
			t.Fatal("expected valid gen2 abort to cancel turn 2")
		}
		op, payload, err = ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil || op != wsOpText || !strings.Contains(string(payload), `"type":"audio_stop"`) {
			t.Fatalf("expected audio_stop for gen2, got op=%d payload=%q err=%v", op, string(payload), err)
		}
	})

	t.Run("RingBufferWrapAroundPreservesControlFIFO", func(t *testing.T) {
		srvConn, cliConn := net.Pipe()
		defer srvConn.Close()
		defer cliConn.Close()

		c := newVoiceWSClient(srvConn, nil)
		// Advance sendHead near the end of the ring buffer to force wrap-around.
		for i := 0; i < wsClientSendQueue-2; i++ {
			if !c.enqueue(wsOpBinary, []byte{byte(i)}) {
				t.Fatalf("enqueue %d failed", i)
			}
			if _, ok := c.popNext(); !ok {
				t.Fatalf("popNext %d failed", i)
			}
		}
		// Resetting on empty puts head back to 0, so leave 1 item in queue to keep head near tail.
		for i := 0; i < wsClientSendQueue-2; i++ {
			c.enqueue(wsOpBinary, []byte{0x01})
			if i > 0 {
				c.popNext()
			}
		}
		// Now sendHead == wsClientSendQueue-3, sendCount == 1 (binary).
		// Enqueue wrapped sequence: text("ctrl-1"), binary, pong("p1"), binary, text("ctrl-2").
		c.enqueue(wsOpText, []byte("ctrl-1"))
		c.enqueue(wsOpBinary, []byte{0xAA, 0xBB})
		c.enqueue(wsOpPong, []byte("p1"))
		c.enqueue(wsOpBinary, []byte{0xCC, 0xDD})
		c.enqueue(wsOpText, []byte("ctrl-2"))

		dropped := c.dropPendingPCM()
		if dropped != 3 {
			t.Fatalf("dropPendingPCM = %d, want 3", dropped)
		}

		type wantFrame struct {
			op      byte
			payload string
		}
		want := []wantFrame{
			{wsOpText, "ctrl-1"},
			{wsOpPong, "p1"},
			{wsOpText, "ctrl-2"},
		}
		for i, w := range want {
			f, ok := c.popNext()
			if !ok {
				t.Fatalf("missing preserved frame %d", i)
			}
			if f.opcode != w.op || string(f.payload) != w.payload {
				t.Fatalf("frame %d = (op=%d payload=%q), want (op=%d payload=%q)", i, f.opcode, string(f.payload), w.op, w.payload)
			}
		}
		if _, ok := c.popNext(); ok {
			t.Fatal("expected queue to be empty after draining preserved control frames")
		}
	})
}

type syncLogBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncLogBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncLogBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func TestVoiceWSHeartbeatPongKeepalivePingEchoAndDisconnectObservability(t *testing.T) {
	t.Run("PositiveHeartbeatPongKeepaliveClientPingEchoAndAbort", func(t *testing.T) {
		h := newTestHarness(t, nil)
		const (
			pingInterval = 25 * time.Millisecond
			pongWait     = 80 * time.Millisecond
		)
		h.srv.voiceWS.setHeartbeatForTest(pingInterval, pongWait)

		var logBuf syncLogBuffer
		origLogOut := log.Writer()
		log.SetOutput(&logBuf)
		defer log.SetOutput(origLogOut)

		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		serveDone := make(chan struct{})
		go func() {
			defer close(serveDone)
			h.srv.serveVoiceWSConn(serverConn, nil)
		}()

		br := bufio.NewReader(clientConn)
		_ = clientConn.SetDeadline(time.Now().Add(5 * time.Second))

		// 1. Immediate hello frame on connect.
		op, helloPayload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil || op != wsOpText || !strings.Contains(string(helloPayload), `"type":"hello"`) {
			t.Fatalf("expected immediate hello frame, got op=%d payload=%q err=%v", op, string(helloPayload), err)
		}
		if !h.srv.voiceWS.HasClients() {
			t.Fatal("expected HasClients() == true immediately after hello")
		}

		// 2. Reply to multiple periodic empty server Pings with masked Pong frames,
		// staying connected well past 2.5 * pongWait without disconnecting.
		mask := [4]byte{0x12, 0x34, 0x56, 0x78}
		start := time.Now()
		pingsReplied := 0
		for pingsReplied < 5 || time.Since(start) < 220*time.Millisecond {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("connection dropped while replying to server pings (replied=%d elapsed=%v): %v", pingsReplied, time.Since(start), err)
			}
			if op != wsOpPing {
				t.Fatalf("expected server wsOpPing during idle keepalive, got op=0x%x payload=%q", op, string(payload))
			}
			if len(payload) != 0 {
				t.Fatalf("expected empty server ping payload, got %q", string(payload))
			}
			if err := WriteWSFrame(clientConn, wsOpPong, nil, true, mask); err != nil {
				t.Fatalf("WriteWSFrame masked pong failed: %v", err)
			}
			pingsReplied++
		}
		if !h.srv.voiceWS.HasClients() {
			t.Fatal("expected client to remain connected after multiple pongWait windows")
		}

		// 3. Client Ping with payload is echoed back faithfully as Pong with identical payload.
		wantPingPayload := []byte("agy-client-ping-payload-2026")
		if err := WriteWSFrame(clientConn, wsOpPing, wantPingPayload, true, mask); err != nil {
			t.Fatalf("WriteWSFrame client ping failed: %v", err)
		}
		gotPongEcho := false
		for !gotPongEcho {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("ReadWSFrame waiting for Pong echo failed: %v", err)
			}
			switch op {
			case wsOpPing:
				_ = WriteWSFrame(clientConn, wsOpPong, nil, true, mask)
			case wsOpPong:
				if !bytes.Equal(payload, wantPingPayload) {
					t.Fatalf("Pong payload mismatch: got %q, want %q", string(payload), string(wantPingPayload))
				}
				gotPongEcho = true
			}
		}

		// 4. Receive stream_tts_start + PCM, send uplink abort, and verify audio_stop + subsequent turn still works.
		turn1Ctx, gen1 := h.srv.beginVoiceTurn()
		wantPCM1 := []byte{0x10, 0x20, 0x30, 0x40}
		h.srv.voiceWS.BroadcastJSON(map[string]any{
			"type":        "stream_tts_start",
			"gen":         gen1,
			"sample_rate": 24000,
			"channels":    1,
			"bits":        16,
		})
		h.srv.voiceWS.BroadcastPCM(wantPCM1)

		gotStart1 := false
		gotPCM1 := false
		for !(gotStart1 && gotPCM1) {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("ReadWSFrame turn 1 failed: %v", err)
			}
			switch op {
			case wsOpPing:
				_ = WriteWSFrame(clientConn, wsOpPong, nil, true, mask)
			case wsOpBinary:
				if bytes.Equal(payload, wantPCM1) {
					gotPCM1 = true
				}
			case wsOpText:
				if strings.Contains(string(payload), `"type":"stream_tts_start"`) {
					gotStart1 = true
				}
			}
		}

		abortMsg := fmt.Sprintf(`{"type":"abort","gen":%d,"played_ms":120,"spoken_chars":3}`, gen1)
		if err := WriteWSFrame(clientConn, wsOpText, []byte(abortMsg), true, mask); err != nil {
			t.Fatalf("WriteWSFrame abort failed: %v", err)
		}

		gotStop := false
		for !gotStop {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("ReadWSFrame waiting for audio_stop failed: %v", err)
			}
			switch op {
			case wsOpPing:
				_ = WriteWSFrame(clientConn, wsOpPong, nil, true, mask)
			case wsOpText:
				var msg map[string]any
				if err := json.Unmarshal(payload, &msg); err == nil && msg["type"] == "audio_stop" {
					if g, _ := msg["gen"].(float64); uint64(g) == gen1 && msg["reason"] == "barge_in" {
						gotStop = true
					}
				}
			}
		}
		if turn1Ctx.Err() == nil {
			t.Fatal("expected turn 1 context cancelled after WS abort")
		}

		// Subsequent turn 2 streams cleanly on the same kept-alive connection.
		_, gen2 := h.srv.beginVoiceTurn()
		wantPCM2 := []byte{0x55, 0x66, 0x77, 0x88}
		h.srv.voiceWS.BroadcastJSON(map[string]any{"type": "stream_tts_start", "gen": gen2})
		h.srv.voiceWS.BroadcastPCM(wantPCM2)
		h.srv.voiceWS.BroadcastJSON(map[string]any{"type": "stream_tts_end", "gen": gen2, "bytes": len(wantPCM2)})

		gotStart2, gotPCM2, gotEnd2 := false, false, false
		for !(gotStart2 && gotPCM2 && gotEnd2) {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("ReadWSFrame turn 2 failed: %v", err)
			}
			switch op {
			case wsOpPing:
				_ = WriteWSFrame(clientConn, wsOpPong, nil, true, mask)
			case wsOpBinary:
				if bytes.Equal(payload, wantPCM2) {
					gotPCM2 = true
				}
			case wsOpText:
				s := string(payload)
				if strings.Contains(s, `"type":"stream_tts_start"`) {
					gotStart2 = true
				} else if strings.Contains(s, `"type":"stream_tts_end"`) {
					gotEnd2 = true
				}
			}
		}

		// Clean client close frame logs RFC 6455 close code.
		closePayload := append([]byte{0x03, 0xE8}, []byte("normal")...) // code 1000
		_ = WriteWSFrame(clientConn, wsOpClose, closePayload, true, mask)

		select {
		case <-serveDone:
		case <-time.After(2 * time.Second):
			t.Fatal("serveVoiceWSConn did not exit after client close frame")
		}
		if h.srv.voiceWS.HasClients() {
			t.Fatal("expected HasClients() == false after client close frame")
		}
		logs := logBuf.String()
		if !strings.Contains(logs, `reason=client close frame (code=1000 reason="normal")`) {
			t.Fatalf("expected close frame disconnect reason in daemon logs, got:\n%s", logs)
		}
	})

	t.Run("NegativeSilentClientDisconnectedAfterPongWait", func(t *testing.T) {
		h := newTestHarness(t, nil)
		const (
			pingInterval = 25 * time.Millisecond
			pongWait     = 90 * time.Millisecond
		)
		h.srv.voiceWS.setHeartbeatForTest(pingInterval, pongWait)

		var logBuf syncLogBuffer
		origLogOut := log.Writer()
		log.SetOutput(&logBuf)
		defer log.SetOutput(origLogOut)

		serverConn, clientConn := net.Pipe()
		defer clientConn.Close()
		serveDone := make(chan struct{})
		go func() {
			defer close(serveDone)
			h.srv.serveVoiceWSConn(serverConn, nil)
		}()

		br := bufio.NewReader(clientConn)
		_ = clientConn.SetDeadline(time.Now().Add(3 * time.Second))

		op, helloPayload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil || op != wsOpText || !strings.Contains(string(helloPayload), `"type":"hello"`) {
			t.Fatalf("expected hello frame, got op=%d payload=%q err=%v", op, string(helloPayload), err)
		}
		if !h.srv.voiceWS.HasClients() {
			t.Fatal("expected HasClients() == true after connect")
		}

		// Keep reading incoming server Pings so write path stays healthy, but NEVER reply with Pong.
		start := time.Now()
		pingsSeen := 0
		for {
			op, _, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				break
			}
			if op == wsOpPing {
				pingsSeen++
			}
		}
		elapsed := time.Since(start)
		if pingsSeen == 0 {
			t.Fatal("expected silent client to receive at least 1 server wsOpPing before timeout")
		}
		if elapsed < pongWait-20*time.Millisecond {
			t.Fatalf("silent client disconnected too early (%v < pongWait %v)", elapsed, pongWait)
		}

		select {
		case <-serveDone:
		case <-time.After(2 * time.Second):
			t.Fatal("serveVoiceWSConn did not exit after silent client pongWait timeout")
		}
		if h.srv.voiceWS.HasClients() {
			t.Fatal("expected HasClients() == false after silent client pongWait timeout")
		}
		logs := logBuf.String()
		if !strings.Contains(logs, "reason=read timeout (pongWait=") {
			t.Fatalf("expected read timeout disconnect reason in daemon logs, got:\n%s", logs)
		}
	})

	t.Run("ClientAbruptEOFLogsDisconnectReason", func(t *testing.T) {
		h := newTestHarness(t, nil)

		var logBuf syncLogBuffer
		origLogOut := log.Writer()
		log.SetOutput(&logBuf)
		defer log.SetOutput(origLogOut)

		serverConn, clientConn := net.Pipe()
		serveDone := make(chan struct{})
		go func() {
			defer close(serveDone)
			h.srv.serveVoiceWSConn(serverConn, nil)
		}()

		br := bufio.NewReader(clientConn)
		_ = clientConn.SetDeadline(time.Now().Add(2 * time.Second))
		if op, _, err := ReadWSFrame(br, wsMaxPayloadBytes); err != nil || op != wsOpText {
			t.Fatalf("expected hello frame, got op=%d err=%v", op, err)
		}
		_ = clientConn.Close()

		select {
		case <-serveDone:
		case <-time.After(2 * time.Second):
			t.Fatal("serveVoiceWSConn did not exit after client EOF")
		}
		if h.srv.voiceWS.HasClients() {
			t.Fatal("expected HasClients() == false after client EOF")
		}
		logs := logBuf.String()
		if !strings.Contains(logs, "reason=client EOF") {
			t.Fatalf("expected client EOF disconnect reason in daemon logs, got:\n%s", logs)
		}
	})
}

func TestLocalTurnDetectHeuristicAndEndpointWithSilenceMs(t *testing.T) {
	// 1. Complete Chinese sentence tails (了/啦/哦/吧/吗/呢) with silenceMs >= 650 complete cleanly with wait=0.
	completeCases := []struct {
		text      string
		silenceMs int
	}{
		{"好了", 650},
		{"测试跑完了", 700},
		{"就这样啦", 650},
		{"我知道了哦", 700},
		{"行吧", 650},
		{"对吗", 650},
		{"你觉得呢", 700},
		{"check the error", 1450},  // must NOT falsely match English "or"
		{"I need this also", 1450}, // must NOT falsely match English "so"
	}
	for _, tc := range completeCases {
		res := localTurnDetectHeuristic(tc.text, tc.silenceMs)
		if !res.Complete || res.Engine != "daemon-heuristic" {
			t.Fatalf("localTurnDetectHeuristic(%q, %d) = %+v, want complete=true", tc.text, tc.silenceMs, res)
		}
		if strings.HasSuffix(tc.text, "了") || strings.HasSuffix(tc.text, "啦") || strings.HasSuffix(tc.text, "哦") ||
			strings.HasSuffix(tc.text, "吧") || strings.HasSuffix(tc.text, "吗") || strings.HasSuffix(tc.text, "呢") {
			if res.RecommendedWaitMs != 0 || res.Probability < 0.85 {
				t.Fatalf("expected immediate completion for Chinese tail %q with silenceMs=%d, got %+v", tc.text, tc.silenceMs, res)
			}
		}
	}

	// 2. Incomplete conjunctions, dangling prepositions, commas, and empty text must stay incomplete even with moderate silenceMs.
	incompleteCases := []struct {
		text      string
		silenceMs int
	}{
		{"", 1200},
		{"因为", 700},
		{"帮我把", 700},
		{"但是", 700},
		{"先帮我看看，", 700},
		{"check the logs and", 700},
	}
	for _, tc := range incompleteCases {
		res := localTurnDetectHeuristic(tc.text, tc.silenceMs)
		if res.Complete || res.RecommendedWaitMs < 600 || res.Engine != "daemon-heuristic" {
			t.Fatalf("localTurnDetectHeuristic(%q, %d) = %+v, want complete=false wait>=600", tc.text, tc.silenceMs, res)
		}
	}

	// 3. HTTP endpoint /api/voice/turn-detect: fallback on sleeping engine, fallback on voice-engine failure, and binary silence_ms forwarding.
	h := newTestHarness(t, nil)

	// 3a. Sleeping engine -> daemon-heuristic with silenceMs (camelCase) and Chinese complete tail.
	rComplete, err := h.client.Post(h.baseURL+"/api/voice/turn-detect", "application/json",
		strings.NewReader(`{"partialText":"任务已经完成了","silenceMs":700}`))
	if err != nil || rComplete.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/turn-detect complete failed: err=%v resp=%v", err, rComplete)
	}
	var outComplete tts.TurnDetectResponse
	_ = json.NewDecoder(rComplete.Body).Decode(&outComplete)
	rComplete.Body.Close()
	if !outComplete.Complete || outComplete.RecommendedWaitMs != 0 || outComplete.Engine != "daemon-heuristic" {
		t.Fatalf("unexpected complete turn-detect fallback: %+v", outComplete)
	}

	// 3b. Sleeping engine -> incomplete "帮我把" with silence_ms=700 stays incomplete.
	rIncomplete, err := h.client.Post(h.baseURL+"/api/voice/turn-detect", "application/json",
		strings.NewReader(`{"partial_text":"帮我把","silence_ms":700}`))
	if err != nil || rIncomplete.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/turn-detect incomplete failed: err=%v resp=%v", err, rIncomplete)
	}
	var outIncomplete tts.TurnDetectResponse
	_ = json.NewDecoder(rIncomplete.Body).Decode(&outIncomplete)
	rIncomplete.Body.Close()
	if outIncomplete.Complete || outIncomplete.RecommendedWaitMs < 600 {
		t.Fatalf("unexpected incomplete turn-detect fallback: %+v", outIncomplete)
	}

	// 3c. Voice-engine ready -> binary PCM + silence_ms query param forwarded; error falls back cleanly to daemon-heuristic.
	var forwardedSilence string
	var shouldFail atomic.Bool
	mockVE := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/vad/turn_detect":
			forwardedSilence = r.URL.Query().Get("silence_ms")
			if shouldFail.Load() {
				http.Error(w, "engine overloaded", http.StatusInternalServerError)
				return
			}
			_, _ = w.Write([]byte(`{"complete":true,"probability":0.86,"recommended_wait_ms":0,"engine":"heuristic"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-td-fallback.local",
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockVE,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	// Mark manager Ready via Warmup health check.
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("mock warmup failed: %v", err)
	}

	rBin, err := h.client.Post(h.baseURL+"/api/voice/turn-detect?sample_rate=16000&silence_ms=920&partial_text=%E5%A5%BD%E4%BA%86",
		"application/octet-stream", bytes.NewReader(make([]byte, 320)))
	if err != nil || rBin.StatusCode != http.StatusOK {
		t.Fatalf("binary /api/voice/turn-detect failed: err=%v resp=%v", err, rBin)
	}
	rBin.Body.Close()
	if forwardedSilence != "920" {
		t.Fatalf("expected binary silence_ms=920 forwarded to voice-engine, got %q", forwardedSilence)
	}

	// When voice-engine fails (HTTP 500), daemon falls back to daemon-heuristic without failing HTTP request.
	shouldFail.Store(true)
	rFallback, err := h.client.Post(h.baseURL+"/api/voice/turn-detect", "application/json",
		strings.NewReader(`{"partial_text":"看完了哦","silence_ms":750}`))
	if err != nil || rFallback.StatusCode != http.StatusOK {
		t.Fatalf("fallback /api/voice/turn-detect failed: err=%v resp=%v", err, rFallback)
	}
	var outFb tts.TurnDetectResponse
	_ = json.NewDecoder(rFallback.Body).Decode(&outFb)
	rFallback.Body.Close()
	if !outFb.Complete || outFb.Engine != "daemon-heuristic" {
		t.Fatalf("expected graceful daemon-heuristic fallback on voice-engine error, got %+v", outFb)
	}
}

func TestLocalTurnDetectAdaptiveAntiCutoff(t *testing.T) {
	// Mid-sentence traps, auto-inserted '。' on incomplete phrases, short subject fragments,
	// and barely-paused aspectual '了' must NOT prematurely complete at 600-700ms.
	holdCases := []struct {
		text      string
		silenceMs int
	}{
		{"我想问一下。", 700},
		{"你看看这个是不是", 700},
		{"帮我查一下", 700},
		{"今天天气", 700},
		{"刚才那个接口返回有问题", 700},
		{"我刚刚部署了", 700},
	}
	for _, tc := range holdCases {
		res := localTurnDetectHeuristic(tc.text, tc.silenceMs)
		if res.Complete {
			t.Fatalf("localTurnDetectHeuristic(%q, %d) prematurely completed: %+v", tc.text, tc.silenceMs, res)
		}
		if res.RecommendedWaitMs < 350 {
			t.Fatalf("localTurnDetectHeuristic(%q, %d) wait too short: %+v", tc.text, tc.silenceMs, res)
		}
	}

	// Crisp finished questions & standalone confirmations complete immediately once paused >= 450ms.
	crispCases := []struct {
		text      string
		silenceMs int
	}{
		{"好的", 450},
		{"今天天气怎么样", 650},
		{"帮我查一下今天的日志吧", 650},
		{"我刚刚部署了", 1100},
	}
	for _, tc := range crispCases {
		res := localTurnDetectHeuristic(tc.text, tc.silenceMs)
		if !res.Complete || res.RecommendedWaitMs != 0 {
			t.Fatalf("localTurnDetectHeuristic(%q, %d) = %+v, want immediate complete", tc.text, tc.silenceMs, res)
		}
	}
}

func TestVoiceBargeInThinkingSupplementDoesNotPolluteMemory(t *testing.T) {
	h := newTestHarness(t, nil)

	// Seed an active unplayed in-flight thinking turn.
	started := make(chan struct{})
	cb := agy.NewCompanionBrainWithBackend(&blockingTurnBackend{started: started})
	h.srv.deps.Companion = cb

	turnCtx, turnGen := h.srv.beginVoiceTurn()
	done := make(chan struct{})
	go func() {
		_, _ = cb.Chat(turnCtx, "persona", "", "帮我查一下", nil, nil)
		close(done)
	}()
	<-started

	resp, err := h.client.Post(
		h.baseURL+"/api/voice/barge-in",
		"application/json",
		strings.NewReader(fmt.Sprintf(`{"gen":%d,"played_ms":0,"reason":"thinking_supplement"}`, turnGen)),
	)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("thinking_supplement barge-in failed: err=%v resp=%v", err, resp)
	}
	var out struct {
		OK              bool `json:"ok"`
		MemoryTruncated bool `json:"memory_truncated"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	resp.Body.Close()

	<-done
	if !out.OK {
		t.Fatal("expected ok=true")
	}
	if out.MemoryTruncated {
		t.Fatal("expected memory_truncated=false for thinking_supplement before playback")
	}
	if turns := cb.MemoryTurns(); len(turns) != 0 {
		t.Fatalf("expected 0 memory turns after thinking_supplement abort, got %+v", turns)
	}
}

type blockingTurnBackend struct {
	started chan struct{}
}

func (b *blockingTurnBackend) SendTurn(ctx context.Context, _ string, _ func(string)) (string, error) {
	close(b.started)
	<-ctx.Done()
	return "", ctx.Err()
}

func (b *blockingTurnBackend) Close() {}
