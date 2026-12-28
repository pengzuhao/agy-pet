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
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voiceprovider"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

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

func TestVoiceDictationAndProvidersEndpoints(t *testing.T) {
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

	// 2. GET /api/voice/providers & POST /api/voice/providers/test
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

func TestVoiceInputGenDictationPCM16AndDegradedCache(t *testing.T) {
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

	// 2. wavPlaybackDuration supports long L2 sentences (>12s, not capped at 6s).
	longWav := buildValidPCMWav(15 * time.Second)
	if dur := wavPlaybackDuration(longWav); dur < 14*time.Second || dur > 16*time.Second {
		t.Fatalf("expected ~15s wavPlaybackDuration, got %v", dur)
	}

	// 3. synthesizeCached MUST NOT store local degraded audio under cloud provider cache key!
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

	// Disable cloud again for local dictation tests.
	cloudOff := false
	localProv := model.VoiceProviderLocal
	_, _ = h.srv.deps.ConfigStore.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			CloudEnabled: &cloudOff,
			TTSProvider:  &localProv,
		},
	})
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistry(h.srv.deps.ConfigStore, h.ttsMgr, nil)

	// 4. handleVoiceDictation enforces sttBackend == "apple" guard AND supports JSON raw PCM16.
	var gotSTTSampleRate string
	mockEngine := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			gotSTTSampleRate = r.URL.Query().Get("sample_rate")
			_, _ = w.Write([]byte(`{"ok":true,"text":"原始pcm听写测试","engine":"qwen3_asr"}`))
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-dict.local",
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
}

type mockRealtimeProvider struct {
	id          string
	lastVoiceID string
}

func (m *mockRealtimeProvider) ID() string       { return m.id }
func (m *mockRealtimeProvider) Configured() bool { return true }
func (m *mockRealtimeProvider) CreateSession(_ context.Context, req voiceprovider.RealtimeSessionRequest) (voiceprovider.RealtimeSessionResponse, error) {
	m.lastVoiceID = req.VoiceID
	return voiceprovider.RealtimeSessionResponse{
		OK:       true,
		Status:   "ready",
		Provider: m.id,
		Message:  "connected",
	}, nil
}

func TestRealtimeVoiceSessionEndpointAndDefaultConfig(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1. Default config & health expose gemini-chan + tsundere_cat + neko_sweet + realtimeVoiceProvider:"none".
	rCfg, err := h.client.Get(h.baseURL + "/api/config")
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/config failed: err=%v resp=%v", err, rCfg)
	}
	var cfg model.Config
	if err := json.NewDecoder(rCfg.Body).Decode(&cfg); err != nil {
		t.Fatal(err)
	}
	rCfg.Body.Close()
	if cfg.PackID != "gemini-chan" || cfg.PersonaID != "tsundere_cat" || cfg.VoiceID != "neko_sweet" || cfg.RealtimeVoiceProvider != model.RealtimeVoiceProviderNone {
		t.Fatalf("unexpected default config: packId=%q personaId=%q voiceId=%q realtimeVoiceProvider=%q",
			cfg.PackID, cfg.PersonaID, cfg.VoiceID, cfg.RealtimeVoiceProvider)
	}

	rHealth, err := h.client.Get(h.baseURL + "/api/health")
	if err != nil || rHealth.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/health failed: err=%v resp=%v", err, rHealth)
	}
	var health model.HealthResponse
	if err := json.NewDecoder(rHealth.Body).Decode(&health); err != nil {
		t.Fatal(err)
	}
	rHealth.Body.Close()
	if health.RealtimeVoiceProvider != model.RealtimeVoiceProviderNone {
		t.Fatalf("expected health.RealtimeVoiceProvider=none, got %q", health.RealtimeVoiceProvider)
	}

	// 2. Unconfigured POST /api/voice/realtime/session returns structured not_configured payload.
	rRT, err := h.client.Post(h.baseURL+"/api/voice/realtime/session", "application/json", strings.NewReader(`{}`))
	if err != nil || rRT.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/realtime/session failed: err=%v resp=%v", err, rRT)
	}
	var rtResp model.RealtimeVoiceSessionResponse
	if err := json.NewDecoder(rRT.Body).Decode(&rtResp); err != nil {
		t.Fatal(err)
	}
	rRT.Body.Close()
	if rtResp.OK || rtResp.Status != "not_configured" || rtResp.Provider != model.RealtimeVoiceProviderNone ||
		rtResp.Message != "尚未接入实时语音模型，当前请使用按键问答或语音派活" {
		t.Fatalf("unexpected unconfigured realtime response: %+v", rtResp)
	}

	// 3. Configured mock RealtimeVoiceProvider plugs in cleanly.
	prov := "gemini_live"
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{RealtimeVoiceProvider: &prov}); err != nil {
		t.Fatal(err)
	}
	mockRT := &mockRealtimeProvider{id: "gemini_live"}
	h.srv.deps.RealtimeVoiceProvider = mockRT
	rRT2, err := h.client.Post(h.baseURL+"/api/voice/realtime/session", "application/json", strings.NewReader(`{"model":"gemini-2.5-live"}`))
	if err != nil || rRT2.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/realtime/session (configured) failed: err=%v resp=%v", err, rRT2)
	}
	var rtResp2 model.RealtimeVoiceSessionResponse
	if err := json.NewDecoder(rRT2.Body).Decode(&rtResp2); err != nil {
		t.Fatal(err)
	}
	rRT2.Body.Close()
	if !rtResp2.OK || rtResp2.Status != "ready" || rtResp2.Provider != "gemini_live" || mockRT.lastVoiceID != "neko_sweet" {
		t.Fatalf("unexpected configured realtime response: %+v lastVoiceID=%q", rtResp2, mockRT.lastVoiceID)
	}
}
