package tts

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestSynthesizeAndIdleShutdown(t *testing.T) {
	var shutdownCalled atomic.Bool
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"ok":true,"backend":"mock","modelLoaded":true}`))
		case "/synthesize":
			var req SynthesizeRequest
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if req.Text == "" || req.VoiceID == "" {
				http.Error(w, "missing fields", http.StatusBadRequest)
				return
			}
			w.Header().Set("Content-Type", "audio/wav")
			_, _ = w.Write([]byte("RIFF-MOCK-WAV"))
		case "/shutdown":
			shutdownCalled.Store(true)
			w.WriteHeader(http.StatusOK)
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

	mgr := NewManager(Options{
		BaseURL:      "http://mock-tts.local",
		HTTPClient:   client,
		DisableSpawn: true,
	})
	defer mgr.Close()

	if mgr.Status() != StatusSleeping {
		t.Fatalf("expected sleeping initially, got %s", mgr.Status())
	}

	wav, err := mgr.Synthesize(context.Background(), SynthesizeRequest{
		Text:    "主人辛苦啦~",
		VoiceID: "neko_sweet",
		Emotion: "happy",
	})
	if err != nil {
		t.Fatalf("Synthesize failed: %v", err)
	}
	if string(wav) != "RIFF-MOCK-WAV" {
		t.Fatalf("unexpected wav: %q", wav)
	}
	if mgr.Status() != StatusReady {
		t.Fatalf("expected ready after synth, got %s", mgr.Status())
	}

	// Trigger fast idle unload and confirm POST /shutdown is invoked.
	mgr.ScheduleIdleUnload(40 * time.Millisecond)
	time.Sleep(120 * time.Millisecond)
	if !shutdownCalled.Load() {
		t.Fatal("expected POST /shutdown to be called on idle unload")
	}
	if mgr.Status() != StatusSleeping {
		t.Fatalf("expected sleeping after idle unload, got %s", mgr.Status())
	}
}

func TestDegradesGracefullyWhenUnavailable(t *testing.T) {
	mgr := NewManager(Options{
		BaseURL:      "http://127.0.0.1:1",
		RepoRoot:     t.TempDir(),
		StartTimeout: 100 * time.Millisecond,
	})
	defer mgr.Close()

	_, err := mgr.Synthesize(context.Background(), SynthesizeRequest{
		Text:    "测试降级",
		VoiceID: "neko_sweet",
	})
	if err == nil {
		t.Fatal("expected error when voice-engine is unavailable")
	}
}
