package server

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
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
	if !prSleep.OK || prSleep.Available || prSleep.Allowed || !prSleep.Filtered || prSleep.HasSpeech || prSleep.FilterReason != "voice_engine_unavailable" || prSleep.Reason != "voice_engine_unavailable" {
		t.Fatalf("expected fail-closed sleeping probe fallback, got: %+v", prSleep)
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

	// Ready POST /api/voice/speaker/probe timeout -> fail-closed 200 within ~650ms!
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
	if !prTimeout.OK || prTimeout.Available || prTimeout.Allowed || !prTimeout.Filtered || prTimeout.HasSpeech || prTimeout.FilterReason != "speaker_probe_timeout" {
		t.Fatalf("expected fail-closed timeout probe fallback, got: %+v", prTimeout)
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

func TestVoiceSpeakerOwnerStatusSleepingVsRunning(t *testing.T) {
	voiceDataDir := t.TempDir()
	t.Setenv("AGY_PET_VOICE_DATA_DIR", voiceDataDir)

	h := newTestHarness(t, nil)

	var mu sync.Mutex
	engineCalls := 0
	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		engineCalls++
		mu.Unlock()
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/speaker/owner/status":
			_, _ = w.Write([]byte(`{"ok":true,"enrolled":true,"available":true,"dim":192,"speechSec":7.5,"sampleCount":2,"rmsRef":0.091,"createdAt":"2026-12-26T00:00:00Z","updatedAt":"2026-12-26T01:00:00Z","model":"campplus"}`))
		case "/speaker/status":
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"vadAvailable":true,"speakerAvailable":true,"vadBackend":"ten_vad","speakerBackend":"campplus","modelLoaded":true,"sessionId":"s1","lockState":"locked","enrolledSpeechSec":7.5,"rejectedStreak":0,"mode":"balanced","ownerEnrolled":true,"ownerSpeechSec":7.5,"lockSource":"owner"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-owner-status.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr

	// 1. Sleeping + no file -> enrolled=false, zero calls to voice-engine (does NOT wake!)
	resp0, err := h.client.Get(h.baseURL + "/api/voice/speaker/owner/status")
	if err != nil || resp0.StatusCode != http.StatusOK {
		t.Fatalf("sleeping owner status (empty) failed: err=%v resp=%v", err, resp0)
	}
	var st0 tts.OwnerVoiceprintStatus
	if err := json.NewDecoder(resp0.Body).Decode(&st0); err != nil {
		t.Fatalf("decode st0: %v", err)
	}
	resp0.Body.Close()
	if !st0.OK || st0.Enrolled || st0.Model != "campplus" {
		t.Fatalf("unexpected empty sleeping owner status: %+v", st0)
	}
	mu.Lock()
	c0 := engineCalls
	mu.Unlock()
	if c0 != 0 {
		t.Fatalf("sleeping owner status must NOT wake/call voice-engine, got %d calls", c0)
	}

	// 2. Write local owner_voiceprint.json while sleeping -> reads metadata directly with 0 calls to voice-engine
	emb := make([]float64, 192)
	emb[0] = 1.0
	vpBytes, _ := json.Marshal(map[string]any{
		"version":     1,
		"model":       "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
		"dim":         192,
		"embedding":   emb,
		"speechSec":   6.4,
		"sampleCount": 2,
		"rmsRef":      0.088,
		"rmsP50":      0.074,
		"createdAt":   "2026-12-26T00:00:00Z",
		"updatedAt":   "2026-12-26T00:05:00Z",
	})
	if err := os.WriteFile(filepath.Join(voiceDataDir, "owner_voiceprint.json"), vpBytes, 0o600); err != nil {
		t.Fatal(err)
	}

	resp1, err := h.client.Get(h.baseURL + "/api/voice/speaker/owner/status")
	if err != nil || resp1.StatusCode != http.StatusOK {
		t.Fatalf("sleeping owner status (enrolled) failed: err=%v resp=%v", err, resp1)
	}
	var st1 tts.OwnerVoiceprintStatus
	_ = json.NewDecoder(resp1.Body).Decode(&st1)
	resp1.Body.Close()
	if !st1.OK || !st1.Enrolled || st1.Dim != 192 || st1.SpeechSec != 6.4 || st1.SampleCount != 2 || st1.RMSRef != 0.088 {
		t.Fatalf("unexpected sleeping enrolled owner status: %+v", st1)
	}
	mu.Lock()
	c1 := engineCalls
	mu.Unlock()
	if c1 != 0 {
		t.Fatalf("sleeping owner status with local file must NOT call voice-engine, got %d calls", c1)
	}

	// Sleeping /api/voice/speaker/status reflects local owner voiceprint at t=0s
	spResp, err := h.client.Get(h.baseURL + "/api/voice/speaker/status?session_id=s1")
	if err != nil || spResp.StatusCode != http.StatusOK {
		t.Fatalf("sleeping speaker status failed: err=%v resp=%v", err, spResp)
	}
	var spSt tts.SpeakerStatusResponse
	_ = json.NewDecoder(spResp.Body).Decode(&spSt)
	spResp.Body.Close()
	if !spSt.OwnerEnrolled || spSt.OwnerSpeechSec != 6.4 || spSt.LockState != "locked" || spSt.LockSource != "owner" || spSt.GuestBypass {
		t.Fatalf("unexpected sleeping speaker status with owner enrolled: %+v", spSt)
	}

	// Enable speakerGuestBypass via PATCH /api/config -> status reflects guest_bypass
	patchReq, _ := http.NewRequest(http.MethodPatch, h.baseURL+"/api/config", strings.NewReader(`{"speakerGuestBypass":true}`))
	patchReq.Header.Set("Content-Type", "application/json")
	patchResp, err := h.client.Do(patchReq)
	if err != nil || patchResp.StatusCode != http.StatusOK {
		t.Fatalf("PATCH /api/config speakerGuestBypass failed: err=%v resp=%v", err, patchResp)
	}
	patchResp.Body.Close()

	spGuestResp, err := h.client.Get(h.baseURL + "/api/voice/speaker/status?session_id=s1")
	if err != nil || spGuestResp.StatusCode != http.StatusOK {
		t.Fatalf("sleeping speaker status (guest) failed: err=%v resp=%v", err, spGuestResp)
	}
	var spGuest tts.SpeakerStatusResponse
	_ = json.NewDecoder(spGuestResp.Body).Decode(&spGuest)
	spGuestResp.Body.Close()
	if !spGuest.GuestBypass || spGuest.LockState != "guest_bypass" || spGuest.LockSource != "guest" || !spGuest.OwnerEnrolled {
		t.Fatalf("unexpected sleeping speaker status in guest bypass: %+v", spGuest)
	}

	// 3. Running voice-engine -> proxies GET /speaker/owner/status
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}
	resp2, err := h.client.Get(h.baseURL + "/api/voice/speaker/owner/status")
	if err != nil || resp2.StatusCode != http.StatusOK {
		t.Fatalf("running owner status failed: err=%v resp=%v", err, resp2)
	}
	var st2 tts.OwnerVoiceprintStatus
	_ = json.NewDecoder(resp2.Body).Decode(&st2)
	resp2.Body.Close()
	if !st2.OK || !st2.Enrolled || !st2.Available || st2.SpeechSec != 7.5 {
		t.Fatalf("unexpected proxied running owner status: %+v", st2)
	}
}

func TestVoiceSpeakerOwnerEnrollProxyInsufficientSpeechAndDeleteSSE(t *testing.T) {
	voiceDataDir := t.TempDir()
	t.Setenv("AGY_PET_VOICE_DATA_DIR", voiceDataDir)

	h := newTestHarness(t, nil)

	var mu sync.Mutex
	enrollStatus := http.StatusOK
	enrollBody := ""
	var gotEnrollQuery string
	var deleteCalled bool

	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/speaker/owner/enroll":
			mu.Lock()
			gotEnrollQuery = r.URL.RawQuery
			st := enrollStatus
			body := enrollBody
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(st)
			_, _ = w.Write([]byte(body))
		case "/speaker/owner":
			if r.Method == http.MethodDelete {
				mu.Lock()
				deleteCalled = true
				mu.Unlock()
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write([]byte(`{"ok":true,"enrolled":false,"deleted":true}`))
				return
			}
			http.NotFound(w, r)
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-owner-enroll.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	wav := makeValidTestWAV()

	// 1. Insufficient speech -> HTTP 400 with structured code & speechSec, NO SSE broadcast
	mu.Lock()
	enrollStatus = http.StatusBadRequest
	enrollBody = `{"ok":false,"code":"insufficient_speech","error":"有效语音时长不足","speechSec":1.4}`
	mu.Unlock()

	respBad, err := h.client.Post(h.baseURL+"/api/voice/speaker/owner/enroll?sample_rate=16000&min_speech_sec=3.0", "audio/wav", bytes.NewReader(wav))
	if err != nil {
		t.Fatalf("enroll bad request error: %v", err)
	}
	if respBad.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected HTTP 400 on insufficient_speech, got %d", respBad.StatusCode)
	}
	var badOut struct {
		OK        bool    `json:"ok"`
		Code      string  `json:"code"`
		Error     string  `json:"error"`
		SpeechSec float64 `json:"speechSec"`
	}
	_ = json.NewDecoder(respBad.Body).Decode(&badOut)
	respBad.Body.Close()
	if badOut.OK || badOut.Code != "insufficient_speech" || badOut.SpeechSec != 1.4 {
		t.Fatalf("unexpected 400 enroll payload: %+v", badOut)
	}

	// 2. Successful JSON audioBase64 enroll -> HTTP 200 + SSE "owner_voiceprint" broadcast
	mu.Lock()
	enrollStatus = http.StatusOK
	enrollBody = `{"ok":true,"enrolled":true,"available":true,"dim":192,"speechSec":6.8,"sampleCount":1,"rmsRef":0.095,"createdAt":"2026-12-26T00:00:00Z","updatedAt":"2026-12-26T00:00:00Z","model":"campplus"}`
	mu.Unlock()

	jsonBody, _ := json.Marshal(map[string]any{
		"audioBase64":    base64.StdEncoding.EncodeToString(wav),
		"sample_rate":    16000,
		"append":         true,
		"min_speech_sec": 3.0,
	})
	respOK, err := h.client.Post(h.baseURL+"/api/voice/speaker/owner/enroll", "application/json", bytes.NewReader(jsonBody))
	if err != nil || respOK.StatusCode != http.StatusOK {
		t.Fatalf("enroll success failed: err=%v resp=%v", err, respOK)
	}
	var okOut tts.OwnerVoiceprintStatus
	_ = json.NewDecoder(respOK.Body).Decode(&okOut)
	respOK.Body.Close()
	if !okOut.OK || !okOut.Enrolled || okOut.Dim != 192 || okOut.SpeechSec != 6.8 {
		t.Fatalf("unexpected enroll success payload: %+v", okOut)
	}
	mu.Lock()
	eq := gotEnrollQuery
	mu.Unlock()
	if !strings.Contains(eq, "sample_rate=16000") || !strings.Contains(eq, "append=true") {
		t.Fatalf("unexpected enroll query forwarded to voice-engine: %q", eq)
	}

	// Wait for SSE "owner_voiceprint" event from enroll
	gotEnrollSSE := false
	deadline := time.After(500 * time.Millisecond)
	for !gotEnrollSSE {
		select {
		case ev := <-sseCh:
			if ev.Type == "owner_voiceprint" {
				var st tts.OwnerVoiceprintStatus
				if err := json.Unmarshal(ev.Data, &st); err != nil {
					t.Fatalf("decode owner_voiceprint SSE: %v", err)
				}
				if !st.OK || !st.Enrolled || st.SpeechSec != 6.8 {
					t.Fatalf("unexpected enroll SSE payload: %+v", st)
				}
				gotEnrollSSE = true
			}
		case <-deadline:
			t.Fatal("timed out waiting for owner_voiceprint SSE event on enroll")
		}
	}

	// 3. DELETE /api/voice/speaker/owner deletes local file, calls running voice-engine, and emits SSE
	vpFile := filepath.Join(voiceDataDir, "owner_voiceprint.json")
	if err := os.WriteFile(vpFile, []byte(`{"version":1}`), 0o600); err != nil {
		t.Fatal(err)
	}
	delReq, _ := http.NewRequest(http.MethodDelete, h.baseURL+"/api/voice/speaker/owner", nil)
	delResp, err := h.client.Do(delReq)
	if err != nil || delResp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE /api/voice/speaker/owner failed: err=%v resp=%v", err, delResp)
	}
	var delOut tts.OwnerDeleteResponse
	_ = json.NewDecoder(delResp.Body).Decode(&delOut)
	delResp.Body.Close()
	if !delOut.OK || delOut.Enrolled || !delOut.Deleted {
		t.Fatalf("unexpected delete response: %+v", delOut)
	}
	if _, err := os.Stat(vpFile); !os.IsNotExist(err) {
		t.Fatalf("expected local owner_voiceprint.json to be deleted, stat err=%v", err)
	}
	mu.Lock()
	dc := deleteCalled
	mu.Unlock()
	if !dc {
		t.Fatal("expected DELETE /speaker/owner to be proxied to running voice-engine")
	}

	gotDeleteSSE := false
	deadlineDel := time.After(500 * time.Millisecond)
	for !gotDeleteSSE {
		select {
		case ev := <-sseCh:
			if ev.Type == "owner_voiceprint" {
				var st tts.OwnerVoiceprintStatus
				if err := json.Unmarshal(ev.Data, &st); err != nil {
					t.Fatalf("decode delete owner_voiceprint SSE: %v", err)
				}
				if !st.OK || st.Enrolled {
					t.Fatalf("unexpected delete SSE payload: %+v", st)
				}
				gotDeleteSSE = true
			}
		case <-deadlineDel:
			t.Fatal("timed out waiting for owner_voiceprint SSE event on delete")
		}
	}
}

func TestVoiceSpeakerGuestBypassForwardingTranscribeAndProbe(t *testing.T) {
	t.Setenv("AGY_PET_VOICE_DATA_DIR", t.TempDir())
	h := newTestHarness(t, nil)

	var mu sync.Mutex
	var lastTranscribeQuery string
	var lastTranscribeGuestHdr string
	var lastProbeQuery string
	var lastProbeGuestHdr string

	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			mu.Lock()
			lastTranscribeQuery = r.URL.RawQuery
			lastTranscribeGuestHdr = r.Header.Get("X-STT-Guest-Bypass")
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"text":"访客测试","filtered":false,"hasSpeech":true,"speechSec":1.5,"lockState":"guest_bypass","lockSource":"guest","ownerEnrolled":true,"ownerSpeechSec":6.2,"backend":"qwen3_asr","engine":"qwen3_asr"}`))
		case "/speaker/probe":
			mu.Lock()
			lastProbeQuery = r.URL.RawQuery
			lastProbeGuestHdr = r.Header.Get("X-STT-Guest-Bypass")
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"hasSpeech":true,"speechSec":1.2,"speechRatio":0.8,"allowed":true,"filtered":false,"lockState":"guest_bypass","lockSource":"guest","ownerEnrolled":true,"ownerSpeechSec":6.2,"latencyMs":9}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-guest-bypass.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistryWithLocalFunc(h.srv.deps.ConfigStore, func() *tts.Manager {
		return h.srv.deps.TTS
	}, nil)

	// Enable speakerGuestBypass in config
	guestOn := true
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{SpeakerGuestBypass: &guestOn}); err != nil {
		t.Fatal(err)
	}
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	wav := makeValidTestWAV()
	reqT, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=g1", bytes.NewReader(wav))
	reqT.Header.Set("Content-Type", "audio/wav")
	respT, err := h.client.Do(reqT)
	if err != nil || respT.StatusCode != http.StatusOK {
		t.Fatalf("transcribe with guest bypass failed: err=%v resp=%v", err, respT)
	}
	var outT voiceprovider.STTResult
	_ = json.NewDecoder(respT.Body).Decode(&outT)
	respT.Body.Close()
	if !outT.OK || outT.LockState != "guest_bypass" || outT.LockSource != "guest" || !outT.OwnerEnrolled {
		t.Fatalf("unexpected guest bypass transcribe output: %+v", outT)
	}
	mu.Lock()
	tq, th := lastTranscribeQuery, lastTranscribeGuestHdr
	mu.Unlock()
	if !strings.Contains(tq, "guest_bypass=true") || !strings.Contains(tq, "neural_vad=true") || th != "true" {
		t.Fatalf("expected guest_bypass=true & neural_vad=true forwarded on transcribe, got query=%q hdr=%q", tq, th)
	}

	// Probe also forwards config guest_bypass=true
	reqP, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/speaker/probe?session_id=g1", bytes.NewReader(wav))
	reqP.Header.Set("Content-Type", "audio/wav")
	respP, err := h.client.Do(reqP)
	if err != nil || respP.StatusCode != http.StatusOK {
		t.Fatalf("probe with guest bypass failed: err=%v resp=%v", err, respP)
	}
	var outP tts.SpeakerProbeResponse
	_ = json.NewDecoder(respP.Body).Decode(&outP)
	respP.Body.Close()
	if !outP.OK || !outP.Allowed || outP.LockState != "guest_bypass" || outP.LockSource != "guest" || !outP.OwnerEnrolled {
		t.Fatalf("unexpected guest bypass probe output: %+v", outP)
	}
	mu.Lock()
	pq, ph := lastProbeQuery, lastProbeGuestHdr
	mu.Unlock()
	if !strings.Contains(pq, "guest_bypass=true") || !strings.Contains(pq, "neural_vad=true") || ph != "true" {
		t.Fatalf("expected guest_bypass=true forwarded on probe, got query=%q hdr=%q", pq, ph)
	}

	// Explicit header override X-STT-Guest-Bypass: false overrides config true
	reqOv, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=g1", bytes.NewReader(wav))
	reqOv.Header.Set("Content-Type", "audio/wav")
	reqOv.Header.Set("X-STT-Guest-Bypass", "false")
	respOv, err := h.client.Do(reqOv)
	if err != nil || respOv.StatusCode != http.StatusOK {
		t.Fatalf("transcribe header override failed: err=%v resp=%v", err, respOv)
	}
	respOv.Body.Close()
	mu.Lock()
	tq2, th2 := lastTranscribeQuery, lastTranscribeGuestHdr
	mu.Unlock()
	if !strings.Contains(tq2, "guest_bypass=false") || th2 != "false" {
		t.Fatalf("expected header override guest_bypass=false, got query=%q hdr=%q", tq2, th2)
	}
}

func TestVoiceTranscribeDynamicGuestWakeForwardingAndConfig(t *testing.T) {
	t.Setenv("AGY_PET_VOICE_DATA_DIR", t.TempDir())
	h := newTestHarness(t, nil)

	var mu sync.Mutex
	var lastTranscribeQuery string
	var lastTranscribeWakeHdr string
	var lastProbeQuery string

	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			mu.Lock()
			lastTranscribeQuery = r.URL.RawQuery
			lastTranscribeWakeHdr = r.Header.Get("X-STT-Guest-Wake-Enabled")
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"text":"嘿大肥鱼帮我看一下","filtered":false,"hasSpeech":true,"speechSec":1.9,"lockState":"guest_active","lockSource":"guest_window","ownerEnrolled":true,"guestWakeMatched":"大肥鱼","overlapSliced":true,"backend":"qwen3_asr","engine":"qwen3_asr"}`))
		case "/speaker/probe":
			mu.Lock()
			lastProbeQuery = r.URL.RawQuery
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"hasSpeech":true,"speechSec":1.0,"speechRatio":0.9,"allowed":true,"filtered":false,"lockState":"locked","lockSource":"owner","ownerEnrolled":true,"latencyMs":8}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-guest-wake.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistryWithLocalFunc(h.srv.deps.ConfigStore, func() *tts.Manager {
		return h.srv.deps.TTS
	}, nil)

	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	// Add custom wake word via PATCH /api/config
	patchReq, _ := http.NewRequest(http.MethodPatch, h.baseURL+"/api/config", strings.NewReader(`{"speakerGuestWakeWords":["小可爱","搭档"]}`))
	patchReq.Header.Set("Content-Type", "application/json")
	patchResp, err := h.client.Do(patchReq)
	if err != nil || patchResp.StatusCode != http.StatusOK {
		t.Fatalf("PATCH speakerGuestWakeWords failed: err=%v resp=%v", err, patchResp)
	}
	patchResp.Body.Close()

	// 1. Default pack "dafeiyu" -> forwards guest_wake_enabled=true + dynamic pack alias + custom words, parses guestWakeMatched & overlapSliced
	wav := makeValidTestWAV()
	req1, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=gw1", bytes.NewReader(wav))
	req1.Header.Set("Content-Type", "audio/wav")
	resp1, err := h.client.Do(req1)
	if err != nil || resp1.StatusCode != http.StatusOK {
		t.Fatalf("chat transcribe guest wake failed: err=%v resp=%v", err, resp1)
	}
	var out1 voiceprovider.STTResult
	_ = json.NewDecoder(resp1.Body).Decode(&out1)
	resp1.Body.Close()

	if !out1.OK || out1.LockState != "guest_active" || out1.LockSource != "guest_window" || out1.GuestWakeMatched != "大肥鱼" || !out1.OverlapSliced {
		t.Fatalf("unexpected guest wake transcribe output: %+v", out1)
	}
	mu.Lock()
	q1, h1 := lastTranscribeQuery, lastTranscribeWakeHdr
	mu.Unlock()
	if !strings.Contains(q1, "guest_wake_enabled=true") || h1 != "true" || !strings.Contains(q1, "guest_wake_words=") {
		t.Fatalf("expected guest_wake_enabled & guest_wake_words forwarded, got q=%q hdr=%q", q1, h1)
	}
	// Verify URL-decoded wake words contain active pack "大肥鱼", custom "小可爱", and universal "小宠物"
	reqURL, _ := http.NewRequest(http.MethodGet, "http://x/?"+q1, nil)
	wakeWords1 := reqURL.URL.Query().Get("guest_wake_words")
	for _, want := range []string{"大肥鱼", "小可爱", "小宠物"} {
		if !strings.Contains(wakeWords1, want) {
			t.Fatalf("expected %q in dynamic guest_wake_words=%q", want, wakeWords1)
		}
	}

	// 2. Switch pack to "gemini-chan" -> wake words dynamically update to Gemini 娘 / Gemini (no 大肥鱼!)
	packID := "gemini-chan"
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{PackID: &packID}); err != nil {
		t.Fatal(err)
	}
	req2, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=gw1", bytes.NewReader(wav))
	req2.Header.Set("Content-Type", "audio/wav")
	resp2, err := h.client.Do(req2)
	if err != nil || resp2.StatusCode != http.StatusOK {
		t.Fatalf("switched pack transcribe failed: err=%v resp=%v", err, resp2)
	}
	resp2.Body.Close()
	mu.Lock()
	q2 := lastTranscribeQuery
	mu.Unlock()
	reqURL2, _ := http.NewRequest(http.MethodGet, "http://x/?"+q2, nil)
	wakeWords2 := reqURL2.URL.Query().Get("guest_wake_words")
	if !strings.Contains(wakeWords2, "Gemini") || strings.Contains(wakeWords2, "大肥鱼") {
		t.Fatalf("expected dynamic switch to Gemini aliases without 大肥鱼, got %q", wakeWords2)
	}

	// 3. L1 probe NEVER forwards guest_wake_enabled
	reqP, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/speaker/probe?session_id=gw1", bytes.NewReader(wav))
	reqP.Header.Set("Content-Type", "audio/wav")
	respP, err := h.client.Do(reqP)
	if err != nil || respP.StatusCode != http.StatusOK {
		t.Fatalf("probe failed: err=%v resp=%v", err, respP)
	}
	respP.Body.Close()
	mu.Lock()
	qp := lastProbeQuery
	mu.Unlock()
	if strings.Contains(qp, "guest_wake_enabled") {
		t.Fatalf("L1/barge-in probe must NEVER forward guest_wake_enabled, got %q", qp)
	}

	// 4. Disabling speakerGuestWakeEnabled stops forwarding guest_wake_enabled
	wakeOff := false
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{SpeakerGuestWakeEnabled: &wakeOff}); err != nil {
		t.Fatal(err)
	}
	req3, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=gw1", bytes.NewReader(wav))
	req3.Header.Set("Content-Type", "audio/wav")
	resp3, err := h.client.Do(req3)
	if err != nil || resp3.StatusCode != http.StatusOK {
		t.Fatalf("transcribe with wake disabled failed: err=%v resp=%v", err, resp3)
	}
	resp3.Body.Close()
	mu.Lock()
	q3 := lastTranscribeQuery
	mu.Unlock()
	if strings.Contains(q3, "guest_wake_enabled=true") {
		t.Fatalf("expected guest_wake_enabled omitted when disabled, got %q", q3)
	}
}

func TestVoiceSpeakerVoxLockMetadataForwardingAndDelete(t *testing.T) {
	voiceDataDir := t.TempDir()
	modelsDir := t.TempDir()
	t.Setenv("AGY_PET_VOICE_DATA_DIR", voiceDataDir)
	t.Setenv("AGY_PET_MODELS_DIR", modelsDir)
	t.Setenv("AGY_PET_VOXLOCK_DIR", "")

	// Create mock VoxLock weights + local owner ref WAV + owner_voiceprint.json
	voxDir := filepath.Join(modelsDir, "sherpa-onnx-voxlock-int8")
	if err := os.MkdirAll(voxDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(voxDir, "enroll.onnx"), []byte("dummy"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(voxDir, "chunk_int8.onnx"), []byte("dummy"), 0o644); err != nil {
		t.Fatal(err)
	}
	emb := make([]float64, 192)
	emb[0] = 1.0
	vpBytes, _ := json.Marshal(map[string]any{
		"version":     1,
		"model":       "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
		"dim":         192,
		"embedding":   emb,
		"speechSec":   6.0,
		"sampleCount": 1,
		"rmsRef":      0.1,
		"rmsP50":      0.09,
		"createdAt":   "2026-12-26T00:00:00Z",
		"updatedAt":   "2026-12-26T00:00:00Z",
	})
	vpFile := filepath.Join(voiceDataDir, "owner_voiceprint.json")
	refFile := filepath.Join(voiceDataDir, "owner_voxlock_ref.wav")
	if err := os.WriteFile(vpFile, vpBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(refFile, makeValidTestWAV(), 0o600); err != nil {
		t.Fatal(err)
	}

	h := newTestHarness(t, nil)

	var mu sync.Mutex
	var lastTranscribeQuery string
	var lastOverlapHdr string
	var lastProbeQuery string

	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			mu.Lock()
			lastTranscribeQuery = r.URL.RawQuery
			lastOverlapHdr = r.Header.Get("X-STT-Overlap-Sep")
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"text":"重叠分离测试","filtered":false,"hasSpeech":true,"speechSec":2.2,"lockState":"locked","lockSource":"owner","ownerEnrolled":true,"tseApplied":true,"tseBackend":"sherpa_voxlock","tseLatencyMs":88,"backend":"qwen3_asr","engine":"qwen3_asr"}`))
		case "/speaker/probe":
			mu.Lock()
			lastProbeQuery = r.URL.RawQuery
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"available":true,"hasSpeech":true,"speechSec":1.0,"speechRatio":0.8,"allowed":true,"filtered":false,"lockState":"locked","lockSource":"owner","ownerEnrolled":true,"latencyMs":7}`))
		case "/speaker/owner":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"ok":true,"enrolled":false,"deleted":true}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-voxlock.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   mockEngine,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistryWithLocalFunc(h.srv.deps.ConfigStore, func() *tts.Manager {
		return h.srv.deps.TTS
	}, nil)

	// 1. Zero-wake sleeping owner status reports voxlockAvailable=true & voxlockRefReady=true
	stResp, err := h.client.Get(h.baseURL + "/api/voice/speaker/owner/status")
	if err != nil || stResp.StatusCode != http.StatusOK {
		t.Fatalf("sleeping owner status failed: err=%v resp=%v", err, stResp)
	}
	var st tts.OwnerVoiceprintStatus
	_ = json.NewDecoder(stResp.Body).Decode(&st)
	stResp.Body.Close()
	if !st.Enrolled || !st.VoxLockAvailable || !st.VoxLockRefReady {
		t.Fatalf("expected sleeping owner status to report voxlockAvailable & voxlockRefReady, got %+v", st)
	}

	// 2. Ready L2 chat transcribe forwards overlap_sep=true and decodes tseApplied/tseBackend/tseLatencyMs
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}
	wav := makeValidTestWAV()
	reqT, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=v1", bytes.NewReader(wav))
	reqT.Header.Set("Content-Type", "audio/wav")
	respT, err := h.client.Do(reqT)
	if err != nil || respT.StatusCode != http.StatusOK {
		t.Fatalf("transcribe failed: err=%v resp=%v", err, respT)
	}
	var outT voiceprovider.STTResult
	_ = json.NewDecoder(respT.Body).Decode(&outT)
	respT.Body.Close()
	if !outT.TSEApplied || outT.TSEBackend != "sherpa_voxlock" || outT.TSELatencyMs != 88 {
		t.Fatalf("expected TSE fields decoded in STTResult, got %+v", outT)
	}
	mu.Lock()
	tq, th := lastTranscribeQuery, lastOverlapHdr
	mu.Unlock()
	if !strings.Contains(tq, "overlap_sep=true") || th != "true" {
		t.Fatalf("expected overlap_sep=true forwarded on L2 chat STT, got q=%q hdr=%q", tq, th)
	}

	// 3. L1 probe NEVER forwards overlap_sep
	reqP, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/speaker/probe?session_id=v1", bytes.NewReader(wav))
	reqP.Header.Set("Content-Type", "audio/wav")
	respP, err := h.client.Do(reqP)
	if err != nil || respP.StatusCode != http.StatusOK {
		t.Fatalf("probe failed: err=%v resp=%v", err, respP)
	}
	respP.Body.Close()
	mu.Lock()
	pq := lastProbeQuery
	mu.Unlock()
	if strings.Contains(pq, "overlap_sep") {
		t.Fatalf("L1 probe must NEVER forward overlap_sep, got %q", pq)
	}

	// 4. Disabling speakerOverlapSepEnabled via PATCH /api/config stops forwarding overlap_sep
	patchReq, _ := http.NewRequest(http.MethodPatch, h.baseURL+"/api/config", strings.NewReader(`{"speakerOverlapSepEnabled":false}`))
	patchReq.Header.Set("Content-Type", "application/json")
	patchResp, err := h.client.Do(patchReq)
	if err != nil || patchResp.StatusCode != http.StatusOK {
		t.Fatalf("PATCH speakerOverlapSepEnabled failed: err=%v resp=%v", err, patchResp)
	}
	patchResp.Body.Close()

	reqT2, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=v1", bytes.NewReader(wav))
	reqT2.Header.Set("Content-Type", "audio/wav")
	respT2, err := h.client.Do(reqT2)
	if err != nil || respT2.StatusCode != http.StatusOK {
		t.Fatalf("transcribe with overlapSep=false failed: err=%v resp=%v", err, respT2)
	}
	respT2.Body.Close()
	mu.Lock()
	tq2 := lastTranscribeQuery
	mu.Unlock()
	if strings.Contains(tq2, "overlap_sep=true") {
		t.Fatalf("expected overlap_sep omitted when speakerOverlapSepEnabled=false, got %q", tq2)
	}

	// 5. DELETE /api/voice/speaker/owner deletes BOTH owner_voiceprint.json AND owner_voxlock_ref.wav
	delReq, _ := http.NewRequest(http.MethodDelete, h.baseURL+"/api/voice/speaker/owner", nil)
	delResp, err := h.client.Do(delReq)
	if err != nil || delResp.StatusCode != http.StatusOK {
		t.Fatalf("DELETE owner failed: err=%v resp=%v", err, delResp)
	}
	delResp.Body.Close()
	if _, err := os.Stat(vpFile); !os.IsNotExist(err) {
		t.Fatalf("expected owner_voiceprint.json removed, err=%v", err)
	}
	if _, err := os.Stat(refFile); !os.IsNotExist(err) {
		t.Fatalf("expected owner_voxlock_ref.wav removed, err=%v", err)
	}
}
