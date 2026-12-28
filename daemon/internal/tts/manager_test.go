package tts

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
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
	t.Setenv("AGY_PET_DATA_DIR", t.TempDir())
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

func createMockSleepPython(t *testing.T, repoRoot string) {
	t.Helper()
	venvDir := filepath.Join(repoRoot, "voice-engine", ".venv")
	pyBin := venvPythonPath(venvDir, runtime.GOOS)
	if err := os.MkdirAll(filepath.Dir(pyBin), 0o755); err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS == "windows" {
		// Windows CreateProcess requires a real PE executable for .venv\Scripts\python.exe.
		srcDir := t.TempDir()
		srcFile := filepath.Join(srcDir, "mock_python.go")
		src := "package main\nimport \"time\"\nfunc main() { time.Sleep(5 * time.Second) }\n"
		if err := os.WriteFile(srcFile, []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		goBin := filepath.Join(runtime.GOROOT(), "bin", "go.exe")
		if _, err := os.Stat(goBin); err != nil {
			goBin = "go"
		}
		out, err := exec.Command(goBin, "build", "-o", pyBin, srcFile).CombinedOutput()
		if err != nil {
			t.Fatalf("build mock windows python.exe: %v\n%s", err, string(out))
		}
		return
	}
	// Fake python script that sleeps briefly (simulating voice-engine subprocess exiting cleanly or being killed).
	if err := os.WriteFile(pyBin, []byte("#!/bin/sh\nsleep 5\n"), 0o755); err != nil {
		t.Fatal(err)
	}
}

func TestShutdownConcurrentWithReaperNoRace(t *testing.T) {
	t.Setenv("AGY_PET_DATA_DIR", t.TempDir())
	repoRoot := t.TempDir()
	createMockSleepPython(t, repoRoot)
	serverPy := filepath.Join(repoRoot, "voice-engine", "server.py")
	if err := os.WriteFile(serverPy, []byte("# mock\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	var healthy atomic.Bool
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			if healthy.Load() {
				w.WriteHeader(http.StatusOK)
				return
			}
			http.Error(w, "starting", http.StatusServiceUnavailable)
		case "/shutdown":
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
		BaseURL:      "http://mock-reaper.local",
		RepoRoot:     repoRoot,
		HTTPClient:   client,
		StartTimeout: 2 * time.Second,
	})
	defer mgr.Close()

	// Make health flip true right after subprocess starts so ensureRunning returns cleanly.
	go func() {
		time.Sleep(50 * time.Millisecond)
		healthy.Store(true)
	}()

	if err := mgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	// Kill subprocess and invoke Shutdown concurrently to verify single-reaper cmd.Wait() has zero data race.
	mgr.mu.Lock()
	proc := mgr.cmd.Process
	mgr.mu.Unlock()

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		mgr.Shutdown(context.Background())
	}()
	go func() {
		defer wg.Done()
		time.Sleep(15 * time.Millisecond)
		if proc != nil {
			_ = proc.Kill()
		}
	}()
	wg.Wait()

	if mgr.Status() != StatusSleeping {
		t.Fatalf("expected sleeping after shutdown, got %s", mgr.Status())
	}
}

func TestBinarySTTStreamPCMKeepaliveAndTurnDetect(t *testing.T) {
	var gotContentType string
	var gotRawBody []byte
	var gotQuery string
	var keepaliveHits atomic.Int32
	var cancelTarget string

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			gotContentType = r.Header.Get("Content-Type")
			gotQuery = r.URL.RawQuery
			gotRawBody, _ = io.ReadAll(r.Body)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"text":"hello k8s","raw_text":"hello k8s","engine":"qwen3_asr","duration_ms":1200,"trimmed_ms":300,"latency_ms":95,"language":"Chinese"}`))
		case "/stt/keepalive":
			keepaliveHits.Add(1)
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/synthesize/stream":
			if r.URL.Query().Get("format") != "pcm" {
				http.Error(w, "expected format=pcm", http.StatusBadRequest)
				return
			}
			w.Header().Set("X-Audio-Sample-Rate", "24000")
			w.Header().Set("X-Audio-Channels", "1")
			w.Header().Set("X-Audio-Bits", "16")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte{0x01, 0x02, 0x03, 0x04, 0x05, 0x06})
		case "/vad/turn_detect":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"complete":true,"probability":0.91,"recommended_wait_ms":0,"engine":"heuristic"}`))
		case "/cancel":
			var req struct {
				Target string `json:"target"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			cancelTarget = req.Target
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

	// 1. Binary direct WAV upload (no double Base64)
	wav := append([]byte("RIFF\x24\x00\x00\x00WAVEfmt "), []byte{1, 2, 3, 4}...)
	res, err := mgr.Transcribe(context.Background(), wav, "qwen3_asr", "auto", []string{"K8s", "Docker"}, "dafeiyu")
	if err != nil {
		t.Fatalf("Transcribe failed: %v", err)
	}
	if gotContentType != "audio/wav" || !bytes.Equal(gotRawBody, wav) {
		t.Fatalf("expected raw binary audio/wav body, got ct=%q len=%d", gotContentType, len(gotRawBody))
	}
	if !strings.Contains(gotQuery, "backend=qwen3_asr") || !strings.Contains(gotQuery, "trim_silence=true") {
		t.Fatalf("unexpected query params: %s", gotQuery)
	}
	if !res.OK || res.Text != "hello k8s" || res.TrimmedMs != 300 || res.LatencyMs != 95 || res.Engine != "qwen3_asr" {
		t.Fatalf("unexpected TranscribeResponse: %+v", res)
	}

	// 2. KeepaliveSTT
	if err := mgr.KeepaliveSTT(context.Background()); err != nil || keepaliveHits.Load() != 1 {
		t.Fatalf("KeepaliveSTT failed: err=%v hits=%d", err, keepaliveHits.Load())
	}

	// 3. StreamSynthesizePCM
	var pcmBuf bytes.Buffer
	meta, err := mgr.StreamSynthesizePCM(context.Background(), SynthesizeRequest{
		Text:    "测试流式语音",
		VoiceID: "neko_sweet",
		Emotion: "happy",
		Speed:   1.1,
	}, func(chunk []byte) error {
		pcmBuf.Write(chunk)
		return nil
	})
	if err != nil {
		t.Fatalf("StreamSynthesizePCM failed: %v", err)
	}
	if meta.SampleRate != 24000 || meta.Channels != 1 || meta.Bits != 16 || pcmBuf.Len() != 6 {
		t.Fatalf("unexpected PCM stream meta=%+v len=%d", meta, pcmBuf.Len())
	}

	// 4. TurnDetect
	td, err := mgr.TurnDetect(context.Background(), []byte{0, 1, 2, 3}, 16000, "你好呀")
	if err != nil {
		t.Fatalf("TurnDetect failed: %v", err)
	}
	if !td.Complete || td.Probability < 0.9 || td.Engine != "heuristic" {
		t.Fatalf("unexpected TurnDetectResponse: %+v", td)
	}

	// 5. CancelTarget
	mgr.CancelTarget(context.Background(), "tts")
	if cancelTarget != "tts" {
		t.Fatalf("expected cancel target tts, got %q", cancelTarget)
	}
}

func TestEnsureRunningDetectsStale401AndForwardsSilenceMsAndStreamMeta(t *testing.T) {
	// 1. Stale voice-engine returning 401 on /health or /auth/check must NOT mark StatusReady.
	staleHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			if r.Header.Get("Authorization") != "Bearer old-token" {
				http.Error(w, "unauthorized", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"ok":true,"authRequired":true}`))
		default:
			http.Error(w, "unauthorized", http.StatusUnauthorized)
		}
	})
	staleClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			staleHandler.ServeHTTP(rec, req)
			return rec.Result(), nil
		}),
	}
	staleMgr := NewManager(Options{
		BaseURL:      "http://stale-worker.local",
		HTTPClient:   staleClient,
		DisableSpawn: true,
		AuthToken:    "new-token",
	})
	defer staleMgr.Close()
	if err := staleMgr.Warmup(context.Background()); err == nil || !strings.Contains(err.Error(), "401") {
		t.Fatalf("expected 401 auth mismatch error, got %v", err)
	}
	if staleMgr.Status() != StatusSleeping {
		t.Fatalf("expected sleeping on stale 401 mismatch, got %s", staleMgr.Status())
	}

	// 2. StreamSynthesizePCMWithMeta emits actual format headers BEFORE first chunk AND TurnDetect forwards silence_ms.
	var gotBinarySilence string
	var gotJSONSilence int
	okHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true,"authRequired":true}`))
		case "/auth/check":
			if r.Header.Get("Authorization") != "Bearer good-token" {
				http.Error(w, "unauthorized", http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/synthesize/stream":
			w.Header().Set("X-Audio-Sample-Rate", "16000")
			w.Header().Set("X-Audio-Channels", "2")
			w.Header().Set("X-Audio-Bits", "16")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte{0x11, 0x22, 0x33, 0x44})
		case "/vad/turn_detect":
			if strings.Contains(r.Header.Get("Content-Type"), "application/json") {
				var body struct {
					SilenceMs int `json:"silence_ms"`
				}
				_ = json.NewDecoder(r.Body).Decode(&body)
				gotJSONSilence = body.SilenceMs
			} else {
				gotBinarySilence = r.URL.Query().Get("silence_ms")
			}
			_, _ = w.Write([]byte(`{"complete":true,"probability":0.9,"recommended_wait_ms":0,"engine":"heuristic"}`))
		default:
			http.NotFound(w, r)
		}
	})
	okClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			okHandler.ServeHTTP(rec, req)
			return rec.Result(), nil
		}),
	}
	mgr := NewManager(Options{
		BaseURL:      "http://good-worker.local",
		HTTPClient:   okClient,
		DisableSpawn: true,
		AuthToken:    "good-token",
	})
	defer mgr.Close()

	var order []string
	var seenMeta PCMStreamMeta
	_, err := mgr.StreamSynthesizePCMWithMeta(context.Background(), SynthesizeRequest{Text: "hi"}, func(m PCMStreamMeta) {
		order = append(order, "meta")
		seenMeta = m
	}, func(chunk []byte) error {
		order = append(order, "chunk")
		return nil
	})
	if err != nil {
		t.Fatalf("StreamSynthesizePCMWithMeta failed: %v", err)
	}
	if len(order) < 2 || order[0] != "meta" || order[1] != "chunk" {
		t.Fatalf("expected onMeta before onChunk, got order=%v", order)
	}
	if seenMeta.SampleRate != 16000 || seenMeta.Channels != 2 || seenMeta.Bits != 16 {
		t.Fatalf("unexpected streamed meta: %+v", seenMeta)
	}

	if _, err := mgr.TurnDetect(context.Background(), []byte{1, 2, 3, 4}, 16000, "你好", 1250); err != nil {
		t.Fatalf("binary TurnDetect failed: %v", err)
	}
	if gotBinarySilence != "1250" {
		t.Fatalf("expected binary silence_ms=1250, got %q", gotBinarySilence)
	}
	if _, err := mgr.TurnDetect(context.Background(), nil, 16000, "你好", 980); err != nil {
		t.Fatalf("json TurnDetect failed: %v", err)
	}
	if gotJSONSilence != 980 {
		t.Fatalf("expected json silence_ms=980, got %d", gotJSONSilence)
	}
}

func TestTranscribeWithOptionsAndSpeakerGateClientMethods(t *testing.T) {
	const token = "speaker-test-token"
	var gotTranscribeQuery string
	var gotTranscribeHeaders http.Header
	var gotProbeQuery string
	var gotProbeCT string
	var gotResetBody map[string]string
	var gotStatusSession string

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/health" && r.Header.Get("Authorization") != "Bearer "+token {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/transcribe":
			gotTranscribeQuery = r.URL.RawQuery
			gotTranscribeHeaders = r.Header.Clone()
			_, _ = w.Write([]byte(`{
				"ok":true,"text":"","rawText":"","filtered":true,"filterReason":"speaker_mismatch",
				"hasSpeech":true,"speechSec":1.4,"speechRatio":0.72,"speakerScore":0.21,"threshold":0.45,
				"lockState":"locked","enrolledSpeechSec":3.2,"rejectedStreak":2,"degraded":false,
				"backend":"qwen3_asr","engine":"speaker_gate","durationSec":1.9,"latencyMs":38
			}`))
		case "/speaker/status":
			gotStatusSession = r.URL.Query().Get("session_id")
			_, _ = w.Write([]byte(`{
				"ok":true,"available":true,"vadAvailable":true,"speakerAvailable":true,
				"vadBackend":"ten_vad","speakerBackend":"campplus","modelLoaded":true,
				"sessionId":"sess-42","lockState":"locked","enrolledSpeechSec":3.5,"rejectedStreak":1,"mode":"strict"
			}`))
		case "/speaker/reset":
			_ = json.NewDecoder(r.Body).Decode(&gotResetBody)
			_, _ = w.Write([]byte(`{"ok":true,"sessionId":"sess-42","lockState":"unlocked","reset":true}`))
		case "/speaker/probe":
			gotProbeQuery = r.URL.RawQuery
			gotProbeCT = r.Header.Get("Content-Type")
			_, _ = w.Write([]byte(`{
				"ok":true,"available":true,"hasSpeech":true,"speechSec":0.8,"speechRatio":0.66,
				"allowed":false,"filtered":true,"filterReason":"speaker_mismatch","speakerScore":0.18,
				"threshold":0.34,"lockState":"locked","enrolledSpeechSec":3.5,"rejectedStreak":2,"latencyMs":24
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

	mgr := NewManager(Options{
		BaseURL:      "http://mock-speaker.local",
		HTTPClient:   client,
		DisableSpawn: true,
		AuthToken:    token,
	})
	defer mgr.Close()

	// While sleeping, speaker endpoints must return ErrUnavailable without spawning.
	if _, err := mgr.SpeakerStatus(context.Background(), "sess-42"); err != ErrUnavailable {
		t.Fatalf("expected ErrUnavailable for SpeakerStatus while sleeping, got %v", err)
	}
	if _, err := mgr.SpeakerReset(context.Background(), "sess-42", "manual"); err != ErrUnavailable {
		t.Fatalf("expected ErrUnavailable for SpeakerReset while sleeping, got %v", err)
	}
	if _, err := mgr.SpeakerProbe(context.Background(), []byte{1, 2, 3, 4}, "audio/pcm", 16000, "sess-42", "balanced", false, true, true); err != ErrUnavailable {
		t.Fatalf("expected ErrUnavailable for SpeakerProbe while sleeping, got %v", err)
	}

	// TranscribeWithOptions transitions manager to ready and forwards all speaker-gate params & headers.
	allowEnroll := false
	wav := append([]byte("RIFF\x24\x00\x00\x00WAVEfmt "), []byte{1, 2, 3, 4}...)
	tr, err := mgr.TranscribeWithOptions(context.Background(), wav, TranscribeOptions{
		Backend:     "qwen3_asr",
		Language:    "auto",
		PackID:      "dafeiyu",
		SampleRate:  16000,
		SessionID:   "sess-42",
		Source:      "chat",
		NeuralVAD:   true,
		SpeakerLock: true,
		LockMode:    "strict",
		AllowEnroll: &allowEnroll,
	})
	if err != nil {
		t.Fatalf("TranscribeWithOptions failed: %v", err)
	}
	for _, needle := range []string{"session_id=sess-42", "source=chat", "neural_vad=true", "speaker_lock=true", "lock_mode=strict", "allow_enroll=false"} {
		if !strings.Contains(gotTranscribeQuery, needle) {
			t.Fatalf("missing %q in transcribe query %q", needle, gotTranscribeQuery)
		}
	}
	if gotTranscribeHeaders.Get("X-STT-Session-Id") != "sess-42" ||
		gotTranscribeHeaders.Get("X-STT-Source") != "chat" ||
		gotTranscribeHeaders.Get("X-STT-Neural-Vad") != "true" ||
		gotTranscribeHeaders.Get("X-STT-Speaker-Lock") != "true" ||
		gotTranscribeHeaders.Get("X-STT-Lock-Mode") != "strict" ||
		gotTranscribeHeaders.Get("X-STT-Allow-Enroll") != "false" {
		t.Fatalf("unexpected X-STT-* headers: %+v", gotTranscribeHeaders)
	}
	if !tr.Filtered || tr.FilterReason != "speaker_mismatch" || tr.HasSpeech == nil || !*tr.HasSpeech ||
		tr.SpeakerScore != 0.21 || tr.Threshold != 0.45 || tr.LockState != "locked" || tr.RejectedStreak != 2 || tr.EnrolledSpeechSec != 3.2 {
		t.Fatalf("unexpected filtered TranscribeResponse: %+v", tr)
	}

	// Now ready: SpeakerStatus, SpeakerProbe, SpeakerReset succeed.
	st, err := mgr.SpeakerStatus(context.Background(), "sess-42")
	if err != nil {
		t.Fatalf("SpeakerStatus failed: %v", err)
	}
	if gotStatusSession != "sess-42" || !st.Available || !st.VADAvailable || !st.SpeakerAvailable || st.LockState != "locked" || st.Mode != "strict" {
		t.Fatalf("unexpected SpeakerStatusResponse: %+v (session=%q)", st, gotStatusSession)
	}

	pr, err := mgr.SpeakerProbe(context.Background(), []byte{0, 1, 2, 3}, "audio/pcm", 16000, "sess-42", "strict", false, true, true)
	if err != nil {
		t.Fatalf("SpeakerProbe failed: %v", err)
	}
	if gotProbeCT != "audio/pcm" || !strings.Contains(gotProbeQuery, "session_id=sess-42") || !strings.Contains(gotProbeQuery, "allow_enroll=false") || !strings.Contains(gotProbeQuery, "mode=strict") {
		t.Fatalf("unexpected probe request: ct=%q query=%q", gotProbeCT, gotProbeQuery)
	}
	if !pr.OK || !pr.Available || pr.Allowed || !pr.Filtered || pr.FilterReason != "speaker_mismatch" || pr.RejectedStreak != 2 {
		t.Fatalf("unexpected SpeakerProbeResponse: %+v", pr)
	}

	rs, err := mgr.SpeakerReset(context.Background(), "sess-42", "manual")
	if err != nil {
		t.Fatalf("SpeakerReset failed: %v", err)
	}
	if gotResetBody["session_id"] != "sess-42" || gotResetBody["reason"] != "manual" || !rs.OK || !rs.Reset || rs.LockState != "unlocked" {
		t.Fatalf("unexpected SpeakerReset result: %+v body=%+v", rs, gotResetBody)
	}
}

func TestKeepaliveSTTDecoupledFromTTSIdleUnload(t *testing.T) {
	var ttsUnloadHits atomic.Int32
	var sttKeepaliveHits atomic.Int32
	var shutdownHits atomic.Int32

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/synthesize":
			w.Header().Set("Content-Type", "audio/wav")
			_, _ = w.Write([]byte("RIFF-WAV"))
		case "/stt/transcribe":
			_, _ = w.Write([]byte(`{"ok":true,"text":"hi","engine":"qwen3_asr"}`))
		case "/stt/keepalive":
			sttKeepaliveHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/tts/unload":
			ttsUnloadHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":false}`))
		case "/shutdown":
			shutdownHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true}`))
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
		BaseURL:      "http://mock-layered-idle.local",
		HTTPClient:   client,
		DisableSpawn: true,
	})
	defer mgr.Close()

	mgr.mu.Lock()
	mgr.ttsIdleOverride = 70 * time.Millisecond
	mgr.sttIdleOverride = 210 * time.Millisecond
	mgr.mu.Unlock()

	ctx := context.Background()
	if _, err := mgr.Synthesize(ctx, SynthesizeRequest{Text: "hello", VoiceID: "neko_sweet"}); err != nil {
		t.Fatalf("Synthesize failed: %v", err)
	}
	wav := append([]byte("RIFF\x24\x00\x00\x00WAVEfmt "), []byte{1, 2, 3, 4}...)
	if _, err := mgr.Transcribe(ctx, wav, "qwen3_asr", "zh", nil, ""); err != nil {
		t.Fatalf("Transcribe failed: %v", err)
	}

	// Send KeepaliveSTT before TTS idle deadline expires: must NOT extend TTS idle unload,
	// while keeping the voice-engine process alive past ttsIdleOverride.
	time.Sleep(35 * time.Millisecond)
	if err := mgr.KeepaliveSTT(ctx); err != nil {
		t.Fatalf("KeepaliveSTT failed: %v", err)
	}
	if sttKeepaliveHits.Load() != 1 {
		t.Fatalf("expected 1 /stt/keepalive hit, got %d", sttKeepaliveHits.Load())
	}

	// Wait until TTS idle unload fires, while STT is still alive.
	ttsDeadline := time.Now().Add(200 * time.Millisecond)
	for time.Now().Before(ttsDeadline) && ttsUnloadHits.Load() == 0 {
		time.Sleep(10 * time.Millisecond)
	}
	if ttsUnloadHits.Load() < 1 {
		t.Fatalf("expected /tts/unload to fire independently while STT is kept alive")
	}
	if shutdownHits.Load() != 0 {
		t.Fatalf("expected process NOT to shutdown while STT keepalive window is active, got %d shutdowns", shutdownHits.Load())
	}
	if mgr.Status() != StatusReady {
		t.Fatalf("expected StatusReady while STT keepalive is active, got %s", mgr.Status())
	}

	// Once KeepaliveSTT stops and sttIdleOverride elapses, full process shutdown fires.
	shutDeadline := time.Now().Add(450 * time.Millisecond)
	for time.Now().Before(shutDeadline) && shutdownHits.Load() == 0 {
		time.Sleep(15 * time.Millisecond)
	}
	if shutdownHits.Load() < 1 {
		t.Fatalf("expected /shutdown after STT idle window elapsed")
	}
	if mgr.Status() != StatusSleeping {
		t.Fatalf("expected StatusSleeping after full idle shutdown, got %s", mgr.Status())
	}
}

func TestUnloadModelsAndSleepingNoColdStart(t *testing.T) {
	const token = "unload-secret-token"
	var totalCalls atomic.Int32
	var sttUnloadHits atomic.Int32
	var ttsUnloadHits atomic.Int32

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		totalCalls.Add(1)
		if r.URL.Path != "/health" && r.Header.Get("Authorization") != "Bearer "+token {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/warmup":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/stt/unload":
			sttUnloadHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":false}`))
		case "/tts/unload":
			ttsUnloadHits.Add(1)
			_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":false}`))
		case "/shutdown":
			_, _ = w.Write([]byte(`{"ok":true}`))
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
		BaseURL:      "http://mock-unload.local",
		HTTPClient:   client,
		DisableSpawn: true,
		AuthToken:    token,
	})
	defer mgr.Close()

	ctx := context.Background()
	// 1. Sleeping: MUST NOT cold-start or issue any HTTP request.
	for _, target := range []string{"", "stt", "tts", "all"} {
		skipped, err := mgr.UnloadModels(ctx, target)
		if err != nil || !skipped {
			t.Fatalf("UnloadModels(%q) while sleeping expected skipped=true err=nil, got skipped=%v err=%v", target, skipped, err)
		}
	}
	if totalCalls.Load() != 0 {
		t.Fatalf("expected 0 HTTP calls while sleeping, got %d", totalCalls.Load())
	}
	if mgr.Status() != StatusSleeping {
		t.Fatalf("expected StatusSleeping, got %s", mgr.Status())
	}

	// 2. Invalid target returns error even while sleeping.
	if _, err := mgr.UnloadModels(ctx, "invalid"); err == nil {
		t.Fatal("expected error for invalid unload target")
	}

	// 3. Ready: forwards to /stt/unload and /tts/unload with Bearer auth.
	if err := mgr.WarmupSTT(ctx, "qwen3_asr"); err != nil {
		t.Fatalf("WarmupSTT failed: %v", err)
	}
	if skipped, err := mgr.UnloadModels(ctx, ""); err != nil || skipped {
		t.Fatalf("UnloadModels(default) failed: skipped=%v err=%v", skipped, err)
	}
	if sttUnloadHits.Load() != 1 || ttsUnloadHits.Load() != 0 {
		t.Fatalf("expected stt=1 tts=0, got stt=%d tts=%d", sttUnloadHits.Load(), ttsUnloadHits.Load())
	}
	if skipped, err := mgr.UnloadModels(ctx, "tts"); err != nil || skipped {
		t.Fatalf("UnloadModels(tts) failed: skipped=%v err=%v", skipped, err)
	}
	if sttUnloadHits.Load() != 1 || ttsUnloadHits.Load() != 1 {
		t.Fatalf("expected stt=1 tts=1, got stt=%d tts=%d", sttUnloadHits.Load(), ttsUnloadHits.Load())
	}
	if skipped, err := mgr.UnloadModels(ctx, "all"); err != nil || skipped {
		t.Fatalf("UnloadModels(all) failed: skipped=%v err=%v", skipped, err)
	}
	if sttUnloadHits.Load() != 2 || ttsUnloadHits.Load() != 2 {
		t.Fatalf("expected stt=2 tts=2, got stt=%d tts=%d", sttUnloadHits.Load(), ttsUnloadHits.Load())
	}
}

func TestProcessInfoSeparatesRSSAndMetalMetrics(t *testing.T) {
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true,"pid":7777,"rssMb":34.2,"metalActiveMb":3620.5,"metalPeakMb":3890.0,"metalCacheMb":128.4}`))
		case "/shutdown":
			_, _ = w.Write([]byte(`{"ok":true}`))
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
		BaseURL:      "http://mock-metal-health.local",
		HTTPClient:   client,
		DisableSpawn: true,
	})
	defer mgr.Close()

	if err := mgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}
	info := mgr.ProcessInfo(context.Background())
	if info.Status != "running" || info.PID != 7777 || info.MemMB != 3621 {
		t.Fatalf("unexpected headline ProcessInfo: %+v", info)
	}
	if info.RSSMB != 34.2 || info.MetalActiveMB != 3620.5 || info.MetalPeakMB != 3890.0 || info.MetalCacheMB != 128.4 {
		t.Fatalf("expected separated RSS/Metal metrics, got %+v", info)
	}
}

func TestEnsureRunningTimeoutAndCallerCancelRecovery(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix shell fake python test")
	}
	repoRoot := t.TempDir()
	veDir := filepath.Join(repoRoot, "voice-engine")
	venvBin := filepath.Join(veDir, ".venv", "bin")
	if err := os.MkdirAll(venvBin, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(veDir, "server.py"), []byte("# stub\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Fake python executable that sleeps (never binds health port) to exercise startup timeout & finisher reap.
	fakePy := filepath.Join(venvBin, "python")
	if err := os.WriteFile(fakePy, []byte("#!/bin/sh\nsleep 30\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	var healthy atomic.Bool
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			if req.URL.Path == "/health" && healthy.Load() {
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.Write([]byte(`{"ok":true,"pid":1234}`))
			} else {
				rec.WriteHeader(http.StatusServiceUnavailable)
			}
			return rec.Result(), nil
		}),
	}

	// 1. Startup timeout resets status from StatusStarting back to StatusSleeping and kills subprocess.
	mgrTimeout := NewManager(Options{
		BaseURL:      "http://mock-timeout.local",
		RepoRoot:     repoRoot,
		Runtime:      NewRuntimeManager(RuntimeManagerOptions{DataDir: t.TempDir(), RepoRoot: repoRoot}),
		HTTPClient:   client,
		StartTimeout: 250 * time.Millisecond,
	})
	defer mgrTimeout.Close()

	if err := mgrTimeout.Warmup(context.Background()); err == nil {
		t.Fatal("expected Warmup to time out when health stays 503")
	}
	if st := mgrTimeout.Status(); st != StatusSleeping {
		t.Fatalf("expected status reset to sleeping after startup timeout, got %q", st)
	}

	// 2. Caller cancel spawns background finisher that transitions to StatusReady + arms idle timer once healthy.
	mgrCancel := NewManager(Options{
		BaseURL:      "http://mock-cancel.local",
		RepoRoot:     repoRoot,
		Runtime:      NewRuntimeManager(RuntimeManagerOptions{DataDir: t.TempDir(), RepoRoot: repoRoot}),
		HTTPClient:   client,
		StartTimeout: 2 * time.Second,
	})
	defer mgrCancel.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Millisecond)
	defer cancel()
	if err := mgrCancel.Warmup(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded on caller cancel, got %v", err)
	}
	// Flip health to 200 -> background finisher must transition from StatusStarting to StatusReady.
	healthy.Store(true)
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if mgrCancel.Status() == StatusReady {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if st := mgrCancel.Status(); st != StatusReady {
		t.Fatalf("expected background startup finisher to transition to ready, got %q", st)
	}
}
