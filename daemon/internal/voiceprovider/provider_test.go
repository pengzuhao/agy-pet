package voiceprovider

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func newLocalMockTTS(t *testing.T) *tts.Manager {
	t.Helper()
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			_, _ = w.Write([]byte(`{"ok":true,"text":"本地识别结果","engine":"qwen3_asr","latency_ms":80}`))
		case "/synthesize":
			w.Header().Set("Content-Type", "audio/wav")
			_, _ = w.Write([]byte("RIFF-LOCAL-WAV"))
		case "/synthesize/stream":
			w.Header().Set("X-Audio-Sample-Rate", "24000")
			w.Header().Set("X-Audio-Channels", "1")
			w.Header().Set("X-Audio-Bits", "16")
			_, _ = w.Write([]byte{1, 2, 3, 4})
		default:
			http.NotFound(w, r)
		}
	})
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			return rec.Result(), nil
		}),
	}
	return tts.NewManager(tts.Options{
		BaseURL:      "http://local-mock.test",
		HTTPClient:   client,
		DisableSpawn: true,
	})
}

func TestCloudDisabledByDefaultMakesZeroExternalRequests(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	var externalHits atomic.Int32
	cloudClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			externalHits.Add(1)
			rec := httptest.NewRecorder()
			rec.WriteHeader(http.StatusOK)
			return rec.Result(), nil
		}),
	}

	localMgr := newLocalMockTTS(t)
	defer localMgr.Close()

	reg := NewRegistry(store, localMgr, cloudClient)

	// Default config MUST have cloudEnabled=false and local STT/TTS.
	ov := reg.ListStatuses()
	if ov.CloudEnabled || ov.STTProvider != model.VoiceProviderLocal || ov.TTSProvider != model.VoiceProviderLocal || !ov.FallbackToLocal {
		t.Fatalf("unexpected default overview: %+v", ov)
	}

	// Even if user configured an OpenAI key & selected openai_compatible, cloudEnabled=false blocks all external traffic.
	sttProv := model.VoiceProviderOpenAICompatible
	en := true
	secret := "sk-super-secret-live-key-987654"
	if _, err := store.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			STTProvider: &sttProv,
			OpenAICompatible: &model.VoiceProviderEndpointPatch{
				Enabled: &en,
				APIKey:  &secret,
			},
		},
	}); err != nil {
		t.Fatal(err)
	}

	res, err := reg.Transcribe(context.Background(), STTRequest{Audio: []byte("RIFF\x00\x00\x00\x00WAVE"), Backend: "qwen3_asr"})
	if err != nil {
		t.Fatalf("Transcribe failed: %v", err)
	}
	if res.Provider != model.VoiceProviderLocal || externalHits.Load() != 0 {
		t.Fatalf("expected local execution and 0 external hits when cloudEnabled=false, got provider=%q hits=%d", res.Provider, externalHits.Load())
	}

	// TestProvider MUST explicitly fail (never silent success, never hit network) when cloudEnabled=false.
	testRes := reg.TestProvider(context.Background(), model.VoiceProviderOpenAICompatible, "stt")
	if testRes.OK || testRes.Error == "" || externalHits.Load() != 0 {
		t.Fatalf("expected explicit error and 0 network hits on disabled cloud test, got %+v hits=%d", testRes, externalHits.Load())
	}

	// ListStatuses MUST mask API key and never leak plaintext secret.
	ovJSON, _ := json.Marshal(reg.ListStatuses())
	if strings.Contains(string(ovJSON), secret) {
		t.Fatalf("ListStatuses leaked raw API key in JSON: %s", string(ovJSON))
	}
	if !strings.Contains(string(ovJSON), `"has_key":true`) || !strings.Contains(string(ovJSON), "sk-****7654") {
		t.Fatalf("expected masked key in ListStatuses: %s", string(ovJSON))
	}
}

func TestCloudEnabledSuccessAndFallbackToLocalOnFailure(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	var failCloud atomic.Bool
	cloudClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			if failCloud.Load() {
				http.Error(rec, "upstream error", http.StatusBadGateway)
				return rec.Result(), nil
			}
			switch {
			case strings.HasSuffix(req.URL.Path, "/models"):
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString(`{"data":[]}`)
			case strings.HasSuffix(req.URL.Path, "/audio/transcriptions"):
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString(`{"text":"云端识别结果","language":"zh"}`)
			case strings.HasSuffix(req.URL.Path, "/audio/speech"):
				rec.Header().Set("Content-Type", "audio/wav")
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString("RIFF-CLOUD-WAV")
			default:
				http.NotFound(rec, req)
			}
			return rec.Result(), nil
		}),
	}

	localMgr := newLocalMockTTS(t)
	defer localMgr.Close()
	reg := NewRegistry(store, localMgr, cloudClient)

	cloudOn := true
	fbOn := true
	prov := model.VoiceProviderOpenAICompatible
	key := "sk-test-cloud-123456"
	base := "https://mock-cloud.local/v1"
	if _, err := store.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			CloudEnabled:    &cloudOn,
			FallbackToLocal: &fbOn,
			STTProvider:     &prov,
			TTSProvider:     &prov,
			OpenAICompatible: &model.VoiceProviderEndpointPatch{
				Enabled: &cloudOn,
				BaseURL: &base,
				APIKey:  &key,
			},
		},
	}); err != nil {
		t.Fatal(err)
	}

	// 1. Positive test: connectivity check passes
	tRes := reg.TestProvider(context.Background(), model.VoiceProviderOpenAICompatible, "both")
	if !tRes.OK {
		t.Fatalf("expected TestProvider OK=true, got %+v", tRes)
	}

	// 2. Positive test: cloud STT & TTS succeed
	sttRes, err := reg.Transcribe(context.Background(), STTRequest{Audio: []byte("RIFF\x00\x00\x00\x00WAVE")})
	if err != nil || sttRes.Provider != model.VoiceProviderOpenAICompatible || sttRes.Text != "云端识别结果" || sttRes.Degraded {
		t.Fatalf("unexpected cloud STT result: %+v err=%v", sttRes, err)
	}
	ttsRes, err := reg.Synthesize(context.Background(), TTSRequest{Text: "你好"})
	if err != nil || ttsRes.Provider != model.VoiceProviderOpenAICompatible || string(ttsRes.WAV) != "RIFF-CLOUD-WAV" || ttsRes.Degraded {
		t.Fatalf("unexpected cloud TTS result: %+v err=%v", ttsRes, err)
	}

	// 3. Failure test: cloud returns 502 -> automatically degrades to local with Degraded=true!
	failCloud.Store(true)
	fbSTT, err := reg.Transcribe(context.Background(), STTRequest{Audio: []byte("RIFF\x00\x00\x00\x00WAVE"), Backend: "qwen3_asr"})
	if err != nil || fbSTT.Provider != model.VoiceProviderLocal || !fbSTT.Degraded || fbSTT.Text != "本地识别结果" {
		t.Fatalf("expected local fallback with Degraded=true for STT, got %+v err=%v", fbSTT, err)
	}
	fbTTS, err := reg.Synthesize(context.Background(), TTSRequest{Text: "你好"})
	if err != nil || fbTTS.Provider != model.VoiceProviderLocal || !fbTTS.Degraded || string(fbTTS.WAV) != "RIFF-LOCAL-WAV" {
		t.Fatalf("expected local fallback with Degraded=true for TTS, got %+v err=%v", fbTTS, err)
	}

	// 4. Negative test: FallbackToLocal=false surfaces cloud error explicitly
	fbOff := false
	if _, err := store.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{FallbackToLocal: &fbOff},
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := reg.Synthesize(context.Background(), TTSRequest{Text: "你好"}); err == nil {
		t.Fatal("expected error when cloud fails and fallbackToLocal=false")
	}
}

func TestCloudSSRFProtectionRedirectDisableAndErrorRedaction(t *testing.T) {
	blockedURLs := []string{
		"http://127.0.0.1:8080/v1",
		"http://localhost:17388/v1",
		"http://10.0.0.1/v1",
		"http://172.16.5.4/v1",
		"http://192.168.1.10/v1",
		"http://169.254.169.254/latest/meta-data",
		"http://[::1]:8080/v1",
		"http://[::ffff:127.0.0.1]/v1",
		"https://metadata.google.internal/v1",
		"https://user:pass@api.openai.com/v1",
		"ftp://api.openai.com/v1",
	}
	for _, u := range blockedURLs {
		if err := ValidateCloudBaseURL(u); err == nil {
			t.Errorf("expected ValidateCloudBaseURL(%q) to fail SSRF check", u)
		}
	}
	if err := ValidateCloudBaseURL("https://api.openai.com/v1"); err != nil {
		t.Fatalf("expected public https URL to pass, got %v", err)
	}

	// Verify redirects are disabled (no auth header forwarding) & error snippets redact API key.
	secret := "sk-live-do-not-leak-5566"
	var redirectFollowed atomic.Bool
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			if req.URL.Host == "evil.example.com" {
				redirectFollowed.Store(true)
			}
			if strings.HasSuffix(req.URL.Path, "/models") {
				rec.Header().Set("Location", "https://evil.example.com/steal")
				rec.WriteHeader(http.StatusFound)
				return rec.Result(), nil
			}
			rec.WriteHeader(http.StatusBadRequest)
			_, _ = rec.WriteString(`{"error":"bad model with key ` + secret + `"}`)
			return rec.Result(), nil
		}),
	}

	cp := newCloudProvider(model.VoiceProviderOpenAICompatible, true, model.VoiceProviderEndpointConfig{
		Enabled:  true,
		BaseURL:  "https://api.openai.com/v1",
		APIKey:   secret,
		STTModel: "gpt-4o-mini-transcribe",
		TTSModel: "gpt-4o-mini-tts",
	}, client)

	tRes := cp.TestConnectivity(context.Background(), "both")
	if tRes.OK || redirectFollowed.Load() {
		t.Fatalf("expected redirect to be rejected without following, got %+v followed=%v", tRes, redirectFollowed.Load())
	}

	_, err := cp.Synthesize(context.Background(), TTSRequest{Text: "hello"})
	if err == nil || !strings.Contains(err.Error(), "bad model") || strings.Contains(err.Error(), secret) || !strings.Contains(err.Error(), "[REDACTED]") {
		t.Fatalf("expected readable redacted upstream error snippet, got %v", err)
	}
}

func TestCloudSeparateSTTTTSModelsAndVolcengineHeadersAndAuthCheck(t *testing.T) {
	var gotOpenAISTTModel, gotOpenAITTSModel string
	oaClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			switch {
			case strings.HasSuffix(req.URL.Path, "/audio/transcriptions"):
				_ = req.ParseMultipartForm(1 << 20)
				gotOpenAISTTModel = req.FormValue("model")
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString(`{"text":"ok","language":"en"}`)
			case strings.HasSuffix(req.URL.Path, "/audio/speech"):
				var body map[string]any
				_ = json.NewDecoder(req.Body).Decode(&body)
				gotOpenAITTSModel, _ = body["model"].(string)
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString("RIFF-WAV")
			default:
				http.NotFound(rec, req)
			}
			return rec.Result(), nil
		}),
	}
	oa := newCloudProvider(model.VoiceProviderOpenAICompatible, true, model.VoiceProviderEndpointConfig{
		Enabled:  true,
		BaseURL:  "https://api.openai.com/v1",
		APIKey:   "sk-test-1234",
		Model:    "legacy-model",
		STTModel: "gpt-4o-mini-transcribe",
		TTSModel: "gpt-4o-mini-tts",
	}, oaClient)

	if _, err := oa.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}}); err != nil {
		t.Fatalf("OpenAI STT failed: %v", err)
	}
	if _, err := oa.Synthesize(context.Background(), TTSRequest{Text: "hi"}); err != nil {
		t.Fatalf("OpenAI TTS failed: %v", err)
	}
	if gotOpenAISTTModel != "gpt-4o-mini-transcribe" || gotOpenAITTSModel != "gpt-4o-mini-tts" {
		t.Fatalf("model collision not fixed: stt=%q tts=%q", gotOpenAISTTModel, gotOpenAITTSModel)
	}

	// Volcengine headers, payload fields (user.uid, request.reqid), and strict TestConnectivity auth check.
	var volcMode atomic.Int32 // 0 = 200 code 3001 auth err, 1 = 400 bad req, 2 = 200 code 3000 ok
	var gotAccessKey, gotResourceID, gotUserUID, gotReqID string
	volcClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			gotAccessKey = req.Header.Get("X-Api-Access-Key")
			if rid := req.Header.Get("X-Api-Resource-Id"); rid != "" {
				gotResourceID = rid
			}
			var payload map[string]any
			_ = json.NewDecoder(req.Body).Decode(&payload)
			if u, ok := payload["user"].(map[string]any); ok {
				gotUserUID, _ = u["uid"].(string)
			}
			if rObj, ok := payload["request"].(map[string]any); ok {
				gotReqID, _ = rObj["reqid"].(string)
			}
			switch volcMode.Load() {
			case 0:
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString(`{"code":3001,"message":"invalid token"}`)
			case 1:
				rec.WriteHeader(http.StatusBadRequest)
				_, _ = rec.WriteString(`{"code":3001,"message":"bad request"}`)
			default:
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString(`{"code":3000,"result":{"text":"火山识别成功"}}`)
			}
			return rec.Result(), nil
		}),
	}
	volc := newCloudProvider(model.VoiceProviderVolcengine, true, model.VoiceProviderEndpointConfig{
		Enabled:  true,
		BaseURL:  "https://openspeech.bytedance.com",
		APIKey:   "volc-secret-key",
		AppID:    "app-123",
		STTModel: "volc.bigasr.auc_turbo",
		TTSModel: "volcano_tts",
	}, volcClient)

	volcMode.Store(0)
	if res := volc.TestConnectivity(context.Background(), "both"); res.OK || !strings.Contains(res.Error, "authentication failed") {
		t.Fatalf("expected Volcengine code 3001 auth error to fail TestConnectivity, got %+v", res)
	}
	volcMode.Store(1)
	if res := volc.TestConnectivity(context.Background(), "both"); res.OK {
		t.Fatalf("expected Volcengine HTTP 400 to fail TestConnectivity, got %+v", res)
	}
	volcMode.Store(2)
	if res := volc.TestConnectivity(context.Background(), "both"); !res.OK {
		t.Fatalf("expected Volcengine code 3000 to pass TestConnectivity, got %+v", res)
	}
	if _, err := volc.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}}); err != nil {
		t.Fatalf("Volcengine Transcribe failed: %v", err)
	}
	if gotAccessKey != "volc-secret-key" || gotResourceID != "volc.bigasr.auc_turbo" || gotUserUID == "" || gotReqID == "" {
		t.Fatalf("missing required Volcengine headers/payload: accessKey=%q resourceID=%q uid=%q reqid=%q",
			gotAccessKey, gotResourceID, gotUserUID, gotReqID)
	}
}

func TestLocalProviderForwardsSpeakerGateOptionsAndResult(t *testing.T) {
	var gotQuery string
	var gotHeaders http.Header
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			gotQuery = r.URL.RawQuery
			gotHeaders = r.Header.Clone()
			_, _ = w.Write([]byte(`{
				"ok":true,"text":"","rawText":"","filtered":true,"filterReason":"non_speech",
				"hasSpeech":false,"speechSec":0.05,"speechRatio":0.03,"speakerScore":0.0,
				"threshold":0.45,"lockState":"probing","enrolledSpeechSec":0.0,"rejectedStreak":1,
				"engine":"speaker_gate","backend":"qwen3_asr","latencyMs":19
			}`))
		default:
			http.NotFound(w, r)
		}
	})
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			return rec.Result(), nil
		}),
	}
	mgr := tts.NewManager(tts.Options{
		BaseURL:      "http://local-gate.test",
		HTTPClient:   client,
		DisableSpawn: true,
	})
	defer mgr.Close()

	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	reg := NewRegistry(store, mgr, nil)
	allowEnroll := true
	res, err := reg.Transcribe(context.Background(), STTRequest{
		Audio:       []byte("RIFF\x00\x00\x00\x00WAVE"),
		Backend:     "qwen3_asr",
		SessionID:   "vp-sess-1",
		Source:      "chat",
		NeuralVAD:   true,
		SpeakerLock: true,
		LockMode:    "relaxed",
		AllowEnroll: &allowEnroll,
	})
	if err != nil {
		t.Fatalf("Transcribe failed: %v", err)
	}
	for _, needle := range []string{"session_id=vp-sess-1", "source=chat", "neural_vad=true", "speaker_lock=true", "lock_mode=relaxed", "allow_enroll=true"} {
		if !strings.Contains(gotQuery, needle) {
			t.Fatalf("missing %q in local query %q", needle, gotQuery)
		}
	}
	if gotHeaders.Get("X-STT-Session-Id") != "vp-sess-1" || gotHeaders.Get("X-STT-Source") != "chat" {
		t.Fatalf("unexpected X-STT headers: %+v", gotHeaders)
	}
	if !res.Filtered || res.FilterReason != "non_speech" || res.HasSpeech == nil || *res.HasSpeech ||
		res.SpeechSec != 0.05 || res.SpeechRatio != 0.03 || res.LockState != "probing" || res.RejectedStreak != 1 {
		t.Fatalf("unexpected STTResult: %+v", res)
	}
}

func TestCloudOpenAIPromptBoundedAndHallucinationFiltered(t *testing.T) {
	var gotPrompt string
	var nextText string
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			_ = req.ParseMultipartForm(1 << 20)
			gotPrompt = req.FormValue("prompt")
			rec.WriteHeader(http.StatusOK)
			payload, _ := json.Marshal(map[string]any{"text": nextText, "language": "zh"})
			_, _ = rec.Write(payload)
			return rec.Result(), nil
		}),
	}

	cp := newCloudProvider(model.VoiceProviderOpenAICompatible, true, model.VoiceProviderEndpointConfig{
		Enabled:  true,
		BaseURL:  "https://api.openai.com/v1",
		APIKey:   "sk-test-1234",
		STTModel: "gpt-4o-mini-transcribe",
	}, client)

	longHotwords := []string{
		"大肥鱼", "DeepSeek", "Antigravity", "AGY-Pet", "Kubernetes",
		"K8s", "Docker", "Helm", "PostgreSQL", "Redis", "Prometheus", "Grafana",
		"TypeScript", "SwiftUI", "Python", "Golang", "Terraform", "GitHub",
	}

	// 1. Valid speech succeeds and prompt sent to openai_compatible is strictly bounded (<=5 terms, <=60 runes).
	nextText = "帮我看看 K8s Pod 的日志"
	res, err := cp.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}, Hotwords: longHotwords})
	if err != nil {
		t.Fatalf("Transcribe valid speech failed: %v", err)
	}
	if res.Filtered || res.Text != nextText {
		t.Fatalf("expected valid speech preserved, got %+v", res)
	}
	promptTerms := strings.Split(gotPrompt, ", ")
	if len(promptTerms) > maxOpenAIPromptHotwords || len([]rune(gotPrompt)) > maxOpenAIPromptRunes {
		t.Fatalf("expected bounded openai_compatible prompt (<=%d terms, <=%d runes), got %d terms / %d runes: %q",
			maxOpenAIPromptHotwords, maxOpenAIPromptRunes, len(promptTerms), len([]rune(gotPrompt)), gotPrompt)
	}

	// 2. Empty and pure-punctuation outputs are forced to Filtered=true with empty_transcript.
	for _, emptyOut := range []string{"", "   ", "。。。", "... , !"} {
		nextText = emptyOut
		r, err := cp.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}, Hotwords: longHotwords})
		if err != nil {
			t.Fatalf("Transcribe empty %q failed: %v", emptyOut, err)
		}
		if !r.OK || !r.Filtered || r.FilterReason != "empty_transcript" || r.Text != "" {
			t.Fatalf("expected empty_transcript filtered for %q, got %+v", emptyOut, r)
		}
	}

	// 3. Legitimate short pet-name calls and 1-2 non-repeated tech terms MUST NOT be rejected.
	petHotwords := append([]string{"Gemini", "Gemini 娘", "Claude", "Claude 大小姐", "PR"}, longHotwords...)
	for _, validShort := range []string{
		"Gemini 娘",
		"大肥鱼",
		"Claude 大小姐。",
		"Docker",
		"GitHub PR",
		"帮我修改一下 stt.py 里的技术热词列表，顺便补几个前端框架测试",
	} {
		nextText = validShort
		rOk, err := cp.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}, Hotwords: petHotwords})
		if err != nil {
			t.Fatalf("Transcribe valid short %q failed: %v", validShort, err)
		}
		if !rOk.OK || rOk.Filtered || rOk.Text != validShort {
			t.Fatalf("expected legitimate utterance %q preserved, got %+v", validShort, rOk)
		}
	}

	// 4. Hotword-echo list regurgitation (>=3 hotwords) and repeated hotword loops are filtered.
	for _, echoOut := range []string{
		"大肥鱼, DeepSeek, Antigravity, AGY-Pet, Kubernetes, K8s",
		"大肥鱼, DeepSeek, Kubernetes",
		"DeepSeek, DeepSeek",
		"DeepSeek DeepSeek",
		"DeepSeek, DeepSeek, DeepSeek",
		"Claude 大小姐，Claude 大小姐",
		"大肥鱼, DeepSeek, Kubernetes 啊",
	} {
		nextText = echoOut
		rHW, err := cp.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}, Hotwords: petHotwords})
		if err != nil {
			t.Fatalf("Transcribe hotword echo %q failed: %v", echoOut, err)
		}
		if !rHW.OK || !rHW.Filtered || rHW.FilterReason != "hotword_echo_hallucination" || rHW.Text != "" {
			t.Fatalf("expected hotword_echo_hallucination filtered for %q, got %+v", echoOut, rHW)
		}
	}

	// 5. System prompt leak fragments are filtered.
	for _, leak := range []string{
		"如果音频里没有清晰人声，请直接输出空字符串",
		"没有清晰人声",
		"技术热词：Kubernetes, Docker",
		"Do not repeat hotwords",
	} {
		nextText = leak
		rLeak, err := cp.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}, Hotwords: petHotwords})
		if err != nil {
			t.Fatalf("Transcribe prompt leak %q failed: %v", leak, err)
		}
		if !rLeak.OK || !rLeak.Filtered || rLeak.FilterReason != "prompt_leak_hallucination" || rLeak.Text != "" {
			t.Fatalf("expected prompt_leak_hallucination filtered for %q, got %+v", leak, rLeak)
		}
		if !isHotwordEchoHallucination(leak, petHotwords) {
			t.Fatalf("expected isHotwordEchoHallucination(%q) to block prompt leak directly", leak)
		}
	}

	// 6. Common silence/broadcast ASR hallucination phrases are filtered.
	for _, phrase := range []string{"谢谢观看", "感谢收看。", "Thank you for watching!", "Subtitles by Amara.org"} {
		nextText = phrase
		rPh, err := cp.Transcribe(context.Background(), STTRequest{Audio: []byte{1, 2, 3, 4}, Hotwords: longHotwords})
		if err != nil {
			t.Fatalf("Transcribe phrase %q failed: %v", phrase, err)
		}
		if !rPh.OK || !rPh.Filtered || rPh.FilterReason != "hallucination_phrase" || rPh.Text != "" {
			t.Fatalf("expected hallucination_phrase filtered for %q, got %+v", phrase, rPh)
		}
	}
}
