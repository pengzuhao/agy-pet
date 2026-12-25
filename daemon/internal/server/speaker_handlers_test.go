package server

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voiceprovider"
)

func makeValidTestWAV() []byte {
	wav := make([]byte, 64)
	copy(wav[0:4], "RIFF")
	copy(wav[8:12], "WAVE")
	copy(wav[12:16], "fmt ")
	return wav
}

func TestVoiceTranscribeFilteredShortCircuitAndSourceGating(t *testing.T) {
	h := newTestHarness(t, nil)

	var mu sync.Mutex
	var lastQuery string
	var lastHeaders http.Header
	nextResponse := ""

	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			mu.Lock()
			lastQuery = r.URL.RawQuery
			lastHeaders = r.Header.Clone()
			respBody := nextResponse
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(respBody))
		default:
			http.NotFound(w, r)
		}
	}))

	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-speaker-transcribe.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistryWithLocalFunc(h.srv.deps.ConfigStore, func() *tts.Manager {
		return h.srv.deps.TTS
	}, nil)

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// 1. source=chat with speaker_mismatch: returns HTTP 200 filtered=true, text="", degraded=false,
	//    and MUST NOT emit voice_degraded SSE event even if upstream marked degraded=true!
	mu.Lock()
	nextResponse = `{
		"ok":true,"text":"should be cleared","rawText":"should be cleared",
		"filtered":true,"filterReason":"speaker_mismatch","hasSpeech":true,
		"speechSec":1.2,"speechRatio":0.65,"speakerScore":0.19,"threshold":0.45,
		"lockState":"locked","enrolledSpeechSec":2.8,"rejectedStreak":3,
		"degraded":true,"backend":"qwen3_asr","engine":"speaker_gate","latencyMs":41
	}`
	mu.Unlock()

	wav := makeValidTestWAV()
	req, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=chat-sess-1", bytes.NewReader(wav))
	req.Header.Set("Content-Type", "audio/wav")
	resp, err := h.client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/transcribe chat failed: err=%v resp=%v", err, resp)
	}
	var out voiceprovider.STTResult
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatalf("decode transcribe response: %v", err)
	}
	resp.Body.Close()

	if !out.OK || !out.Filtered || out.FilterReason != "speaker_mismatch" || out.Text != "" || out.RawText != "" ||
		out.Degraded || out.SpeakerScore != 0.19 || out.LockState != "locked" || out.RejectedStreak != 3 {
		t.Fatalf("unexpected filtered transcribe response: %+v", out)
	}

	mu.Lock()
	qChat := lastQuery
	hdrChat := lastHeaders
	mu.Unlock()
	if !strings.Contains(qChat, "session_id=chat-sess-1") || !strings.Contains(qChat, "source=chat") ||
		!strings.Contains(qChat, "language=zh") ||
		!strings.Contains(qChat, "neural_vad=true") || !strings.Contains(qChat, "speaker_lock=true") ||
		!strings.Contains(qChat, "lock_mode=balanced") {
		t.Fatalf("unexpected chat transcribe query: %q", qChat)
	}
	if hdrChat.Get("X-STT-Session-Id") != "chat-sess-1" || hdrChat.Get("X-STT-Source") != "chat" || hdrChat.Get("X-STT-Speaker-Lock") != "true" {
		t.Fatalf("unexpected chat X-STT headers: %+v", hdrChat)
	}

	// Ensure NO voice_degraded SSE event was emitted for filtered audio.
	select {
	case ev := <-sseCh:
		if ev.Type == "voice_degraded" {
			t.Fatalf("filtered transcribe must NOT emit voice_degraded event, got: %s", string(ev.Data))
		}
	case <-time.After(80 * time.Millisecond):
	}

	// 2. source=ptt (via JSON body + headers): neural_vad=true, speaker_lock=false!
	mu.Lock()
	nextResponse = `{"ok":true,"text":"反重力测试","filtered":false,"hasSpeech":true,"speechSec":1.1,"backend":"qwen3_asr","engine":"qwen3_asr"}`
	mu.Unlock()

	jsonBody := map[string]any{
		"audioBase64": base64.StdEncoding.EncodeToString(wav),
		"source":      "ptt",
		"sessionId":   "ptt-sess-9",
	}
	rawJSON, _ := json.Marshal(jsonBody)
	respPTT, err := h.client.Post(h.baseURL+"/api/voice/transcribe", "application/json", bytes.NewReader(rawJSON))
	if err != nil || respPTT.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/transcribe ptt failed: err=%v resp=%v", err, respPTT)
	}
	var outPTT voiceprovider.STTResult
	_ = json.NewDecoder(respPTT.Body).Decode(&outPTT)
	respPTT.Body.Close()

	if !outPTT.OK || outPTT.Filtered || !strings.Contains(outPTT.Text, "Antigravity") {
		t.Fatalf("unexpected ptt transcribe output: %+v", outPTT)
	}
	mu.Lock()
	qPTT := lastQuery
	mu.Unlock()
	if !strings.Contains(qPTT, "source=ptt") || !strings.Contains(qPTT, "neural_vad=true") || !strings.Contains(qPTT, "speaker_lock=false") {
		t.Fatalf("PTT must forward neural_vad=true and speaker_lock=false, got query: %q", qPTT)
	}

	// 3. Config updates propagate to transcribe flags (speakerLockMode=strict, speakerLockEnabled=false, neuralVadEnabled=false).
	lockOff := false
	vadOff := false
	strict := "strict"
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{
		SpeakerLockEnabled: &lockOff,
		NeuralVADEnabled:   &vadOff,
		SpeakerLockMode:    &strict,
	}); err != nil {
		t.Fatal(err)
	}
	reqOff, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=s2", bytes.NewReader(wav))
	reqOff.Header.Set("Content-Type", "audio/wav")
	respOff, err := h.client.Do(reqOff)
	if err != nil || respOff.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/transcribe with toggles off failed: err=%v resp=%v", err, respOff)
	}
	respOff.Body.Close()
	mu.Lock()
	qOff := lastQuery
	mu.Unlock()
	if !strings.Contains(qOff, "neural_vad=false") || !strings.Contains(qOff, "speaker_lock=false") || !strings.Contains(qOff, "lock_mode=strict") {
		t.Fatalf("expected config toggles reflected in query, got %q", qOff)
	}
}

func TestVoiceDictationFilteredDoesNotFallbackToDraftText(t *testing.T) {
	h := newTestHarness(t, nil)

	var gotQuery string
	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			gotQuery = r.URL.RawQuery
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"text":"","rawText":"","filtered":true,"filterReason":"non_speech","hasSpeech":false,"engine":"speaker_gate","latencyMs":15}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-dict-filter.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistryWithLocalFunc(h.srv.deps.ConfigStore, func() *tts.Manager {
		return h.srv.deps.TTS
	}, nil)

	wav := makeValidTestWAV()
	payload, _ := json.Marshal(map[string]any{
		"audio_base64": base64.StdEncoding.EncodeToString(wav),
		"draft_text":   "这个草稿绝对不能在non_speech时被回退",
		"route_hint":   "auto",
	})
	resp, err := h.client.Post(h.baseURL+"/api/voice/dictation", "application/json", bytes.NewReader(payload))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/dictation filtered failed: err=%v resp=%v", err, resp)
	}
	var out struct {
		OK           bool   `json:"ok"`
		Text         string `json:"text"`
		RawText      string `json:"raw_text"`
		Filtered     bool   `json:"filtered"`
		FilterReason string `json:"filterReason"`
		Intent       string `json:"intent"`
		Degraded     bool   `json:"degraded"`
		Engine       string `json:"engine"`
		LatencyMs    int    `json:"latency_ms"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		t.Fatalf("decode dictation filtered response: %v", err)
	}
	resp.Body.Close()

	if !strings.Contains(gotQuery, "source=dictation") || !strings.Contains(gotQuery, "neural_vad=true") || !strings.Contains(gotQuery, "speaker_lock=false") {
		t.Fatalf("dictation must forward source=dictation, neural_vad=true, speaker_lock=false; got %q", gotQuery)
	}
	if !out.OK || !out.Filtered || out.FilterReason != "non_speech" || out.Text != "" || out.RawText != "" ||
		out.Intent != "dictation" || out.Degraded || out.Engine != "speaker_gate" {
		t.Fatalf("dictation filtered response must not fall back to draft_text: %+v", out)
	}
}

func TestVoiceSpeakerEndpointsReadyAndSleepingFallback(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1. Sleeping voice-engine -> graceful 200 fallbacks on status, reset, probe (never 500).
	rStatusSleep, err := h.client.Get(h.baseURL + "/api/voice/speaker/status?session_id=sleep-1")
	if err != nil || rStatusSleep.StatusCode != http.StatusOK {
		t.Fatalf("sleeping GET /api/voice/speaker/status failed: err=%v resp=%v", err, rStatusSleep)
	}
	var stSleep tts.SpeakerStatusResponse
	_ = json.NewDecoder(rStatusSleep.Body).Decode(&stSleep)
	rStatusSleep.Body.Close()
	if !stSleep.OK || stSleep.Available || stSleep.LockState != "unlocked" || stSleep.SessionID != "sleep-1" {
		t.Fatalf("unexpected sleeping status fallback: %+v", stSleep)
	}

	rResetSleep, err := h.client.Post(h.baseURL+"/api/voice/speaker/reset", "application/json", strings.NewReader(`{"sessionId":"sleep-1","reason":"chat_enter"}`))
	if err != nil || rResetSleep.StatusCode != http.StatusOK {
		t.Fatalf("sleeping POST /api/voice/speaker/reset failed: err=%v resp=%v", err, rResetSleep)
	}
	var rsSleep tts.SpeakerResetResponse
	_ = json.NewDecoder(rResetSleep.Body).Decode(&rsSleep)
	rResetSleep.Body.Close()
	if !rsSleep.OK || !rsSleep.Reset || rsSleep.LockState != "unlocked" || rsSleep.SessionID != "sleep-1" {
		t.Fatalf("unexpected sleeping reset fallback: %+v", rsSleep)
	}

	pcm := bytes.Repeat([]byte{0x01, 0x02}, 160)
	rProbeSleep, err := h.client.Post(h.baseURL+"/api/voice/speaker/probe?session_id=sleep-1", "audio/pcm", bytes.NewReader(pcm))
	if err != nil || rProbeSleep.StatusCode != http.StatusOK {
		t.Fatalf("sleeping POST /api/voice/speaker/probe failed: err=%v resp=%v", err, rProbeSleep)
	}
	var prSleep tts.SpeakerProbeResponse
	_ = json.NewDecoder(rProbeSleep.Body).Decode(&prSleep)
	rProbeSleep.Body.Close()
	if !prSleep.OK || prSleep.Available || !prSleep.Allowed || prSleep.Filtered || !prSleep.HasSpeech {
		t.Fatalf("unexpected sleeping probe fallback: %+v", prSleep)
	}

	// Negative input check: empty audio or corrupted WAV returns 400.
	rProbeEmpty, _ := h.client.Post(h.baseURL+"/api/voice/speaker/probe", "audio/pcm", bytes.NewReader(nil))
	if rProbeEmpty.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty probe body, got %d", rProbeEmpty.StatusCode)
	}
	rProbeEmpty.Body.Close()

	rProbeBadWav, _ := h.client.Post(h.baseURL+"/api/voice/speaker/probe", "audio/wav", strings.NewReader("BAD_WAV_HEADER"))
	if rProbeBadWav.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for bad WAV header on probe, got %d", rProbeBadWav.StatusCode)
	}
	rProbeBadWav.Body.Close()

	// 2. Ready voice-engine -> proxies status, probe (binary & JSON), and reset!
	var slowProbe bool
	var gotProbeQuery string
	var gotResetPayload map[string]string
	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/speaker/status":
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"vadAvailable":true,"speakerAvailable":true,"vadBackend":"ten_vad","speakerBackend":"campplus","modelLoaded":true,"sessionId":"live-1","lockState":"locked","enrolledSpeechSec":4.1,"rejectedStreak":0,"mode":"balanced"}`))
		case "/speaker/reset":
			_ = json.NewDecoder(r.Body).Decode(&gotResetPayload)
			_, _ = w.Write([]byte(`{"ok":true,"sessionId":"live-1","lockState":"unlocked","reset":true}`))
		case "/speaker/probe":
			if slowProbe {
				select {
				case <-r.Context().Done():
					http.Error(w, "timeout", http.StatusGatewayTimeout)
					return
				case <-time.After(2 * time.Second):
				}
			}
			gotProbeQuery = r.URL.RawQuery
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"hasSpeech":false,"speechSec":0.0,"speechRatio":0.0,"allowed":false,"filtered":true,"filterReason":"non_speech","speakerScore":0.0,"threshold":0.45,"lockState":"locked","enrolledSpeechSec":4.1,"rejectedStreak":0,"latencyMs":12}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-speaker-ready.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	// Transition manager to ready via Warmup.
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	// Ready GET /api/voice/speaker/status
	rStatusReady, err := h.client.Get(h.baseURL + "/api/voice/speaker/status?session_id=live-1")
	if err != nil || rStatusReady.StatusCode != http.StatusOK {
		t.Fatalf("ready GET /api/voice/speaker/status failed: err=%v resp=%v", err, rStatusReady)
	}
	var stReady tts.SpeakerStatusResponse
	_ = json.NewDecoder(rStatusReady.Body).Decode(&stReady)
	rStatusReady.Body.Close()
	if !stReady.Available || !stReady.VADAvailable || !stReady.SpeakerAvailable || stReady.LockState != "locked" || stReady.VADBackend != "ten_vad" {
		t.Fatalf("unexpected ready status response: %+v", stReady)
	}

	// Ready POST /api/voice/speaker/probe (JSON body)
	probeJSON, _ := json.Marshal(map[string]any{
		"audio_b64":    base64.StdEncoding.EncodeToString(pcm),
		"sample_rate":  16000,
		"session_id":   "live-1",
		"mode":         "strict",
		"allow_enroll": false,
		"neural_vad":   true,
		"speaker_lock": true,
	})
	rProbeReady, err := h.client.Post(h.baseURL+"/api/voice/speaker/probe", "application/json", bytes.NewReader(probeJSON))
	if err != nil || rProbeReady.StatusCode != http.StatusOK {
		t.Fatalf("ready JSON POST /api/voice/speaker/probe failed: err=%v resp=%v", err, rProbeReady)
	}
	var prReady tts.SpeakerProbeResponse
	_ = json.NewDecoder(rProbeReady.Body).Decode(&prReady)
	rProbeReady.Body.Close()
	if !prReady.Available || prReady.Allowed || !prReady.Filtered || prReady.FilterReason != "non_speech" {
		t.Fatalf("unexpected ready probe response: %+v", prReady)
	}
	if !strings.Contains(gotProbeQuery, "session_id=live-1") || !strings.Contains(gotProbeQuery, "mode=strict") || !strings.Contains(gotProbeQuery, "allow_enroll=false") {
		t.Fatalf("unexpected proxied probe query: %q", gotProbeQuery)
	}

	// Ready POST /api/voice/speaker/probe timeout -> graceful 200 allow-through within ~650ms!
	slowProbe = true
	t0 := time.Now()
	rProbeTimeout, err := h.client.Post(h.baseURL+"/api/voice/speaker/probe?session_id=live-1", "audio/pcm", bytes.NewReader(pcm))
	elapsed := time.Since(t0)
	slowProbe = false
	if err != nil || rProbeTimeout.StatusCode != http.StatusOK {
		t.Fatalf("timeout probe expected graceful 200, got err=%v resp=%v", err, rProbeTimeout)
	}
	var prTimeout tts.SpeakerProbeResponse
	_ = json.NewDecoder(rProbeTimeout.Body).Decode(&prTimeout)
	rProbeTimeout.Body.Close()
	if !prTimeout.OK || prTimeout.Available || !prTimeout.Allowed || prTimeout.Filtered || !prTimeout.HasSpeech {
		t.Fatalf("unexpected timeout probe fallback: %+v", prTimeout)
	}
	if elapsed > 1200*time.Millisecond {
		t.Fatalf("timeout probe took too long (%v), expected ~650ms timeout", elapsed)
	}

	// Ready POST /api/voice/speaker/reset
	rResetReady, err := h.client.Post(h.baseURL+"/api/voice/speaker/reset", "application/json", strings.NewReader(`{"session_id":"live-1","reason":"topology_change"}`))
	if err != nil || rResetReady.StatusCode != http.StatusOK {
		t.Fatalf("ready POST /api/voice/speaker/reset failed: err=%v resp=%v", err, rResetReady)
	}
	var rsReady tts.SpeakerResetResponse
	_ = json.NewDecoder(rResetReady.Body).Decode(&rsReady)
	rResetReady.Body.Close()
	if !rsReady.OK || !rsReady.Reset || rsReady.LockState != "unlocked" || gotResetPayload["session_id"] != "live-1" || gotResetPayload["reason"] != "topology_change" {
		t.Fatalf("unexpected ready reset result: %+v payload=%+v", rsReady, gotResetPayload)
	}
}
