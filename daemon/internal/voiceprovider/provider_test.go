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
