package tts

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	StatusSleeping = "sleeping"
	StatusStarting = "starting"
	StatusReady    = "ready"
)

var ErrUnavailable = errors.New("tts voice-engine unavailable")

// SynthesizeRequest matches DESIGN.md section 5 POST /synthesize.
type SynthesizeRequest struct {
	Text    string  `json:"text"`
	VoiceID string  `json:"voiceId"`
	Emotion string  `json:"emotion"`
	Speed   float64 `json:"speed"`
}

// TranscribeResponse matches voice-engine POST /stt/transcribe output.
type TranscribeResponse struct {
	OK          bool    `json:"ok"`
	Text        string  `json:"text"`
	Backend     string  `json:"backend"`
	DurationSec float64 `json:"durationSec"`
	LatencyMs   int     `json:"latencyMs"`
	Language    string  `json:"language,omitempty"`
	Emotion     string  `json:"emotion,omitempty"`
}

// Options configures the on-demand TTS manager.
type Options struct {
	BaseURL      string // default http://127.0.0.1:17389
	RepoRoot     string
	CfgStore     *config.Store
	Runtime      *RuntimeManager
	HTTPClient   *http.Client
	StartTimeout time.Duration // default 15s
	DisableSpawn bool          // true when external server is already managed or in unit tests
}

// Manager lazily starts the Python voice-engine subprocess on demand, synthesizes speech,
// and gracefully calls POST /shutdown after ttsIdleUnloadSec of inactivity to free RAM.
type Manager struct {
	mu           sync.Mutex
	baseURL      string
	repoRoot     string
	cfgStore     *config.Store
	runtime      *RuntimeManager
	httpClient   *http.Client
	startTimeout time.Duration
	disableSpawn bool

	status    string
	cmd       *exec.Cmd
	exitCh    chan struct{}
	inFlight  int
	idleTimer *time.Timer
	closed    bool
}

// NewManager creates an on-demand TTS Manager initially in "sleeping" status.
func NewManager(opts Options) *Manager {
	baseURL := strings.TrimRight(opts.BaseURL, "/")
	if baseURL == "" {
		baseURL = "http://127.0.0.1:17389"
	}
	client := opts.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 45 * time.Second}
	}
	startTimeout := opts.StartTimeout
	if startTimeout <= 0 {
		startTimeout = 35 * time.Second
	}
	rt := opts.Runtime
	if rt == nil {
		rt = NewRuntimeManager(RuntimeManagerOptions{RepoRoot: opts.RepoRoot})
	}
	return &Manager{
		baseURL:      baseURL,
		repoRoot:     opts.RepoRoot,
		cfgStore:     opts.CfgStore,
		runtime:      rt,
		httpClient:   client,
		startTimeout: startTimeout,
		disableSpawn: opts.DisableSpawn,
		status:       StatusSleeping,
	}
}

// RuntimeManager returns the associated managed voice runtime manager.
func (m *Manager) RuntimeManager() *RuntimeManager {
	return m.runtime
}

// Status returns "sleeping", "starting", or "ready".
func (m *Manager) Status() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

// BaseURL returns the configured local voice-engine HTTP base URL.
func (m *Manager) BaseURL() string {
	return m.baseURL
}

// Warmup pre-starts the local MLX voice-engine in the background so subsequent
// voice chat and click interactions pay zero model cold-load latency.
func (m *Manager) Warmup(ctx context.Context) error {
	if m.cfgStore != nil && !m.cfgStore.Get().TTSEnabled {
		return fmt.Errorf("%w: tts disabled", ErrUnavailable)
	}
	return m.ensureRunning(ctx)
}

// WarmupSTT ensures voice-engine is running and lazily loads the requested local STT model.
func (m *Manager) WarmupSTT(ctx context.Context, backend string) error {
	if m.cfgStore != nil && !m.cfgStore.Get().STTEnabled {
		return fmt.Errorf("%w: stt disabled", ErrUnavailable)
	}
	if strings.EqualFold(strings.TrimSpace(backend), model.STTBackendApple) {
		return nil
	}
	m.beginUse()
	defer m.endUse()
	if err := m.ensureRunning(ctx); err != nil {
		return err
	}
	payload, _ := json.Marshal(map[string]string{"backend": backend})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, m.baseURL+"/stt/warmup", bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := m.httpClient.Do(req)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 8192))
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%w: stt warmup status %d", ErrUnavailable, resp.StatusCode)
	}
	return nil
}

// Transcribe sends WAV audio bytes to local voice-engine POST /stt/transcribe for high-accuracy ASR.
func (m *Manager) Transcribe(
	ctx context.Context,
	wavBytes []byte,
	backend string,
	language string,
	hotwords []string,
	packID string,
) (TranscribeResponse, error) {
	if len(wavBytes) == 0 {
		return TranscribeResponse{}, errors.New("empty audio")
	}
	if m.cfgStore != nil && !m.cfgStore.Get().STTEnabled {
		return TranscribeResponse{}, fmt.Errorf("%w: stt disabled", ErrUnavailable)
	}
	m.beginUse()
	defer m.endUse()
	if err := m.ensureRunning(ctx); err != nil {
		return TranscribeResponse{}, err
	}
	reqBody := map[string]any{
		"audioBase64": base64.StdEncoding.EncodeToString(wavBytes),
		"backend":     backend,
		"language":    language,
		"hotwords":    hotwords,
		"packId":      packID,
	}
	raw, err := json.Marshal(reqBody)
	if err != nil {
		return TranscribeResponse{}, err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, m.baseURL+"/stt/transcribe", bytes.NewReader(raw))
	if err != nil {
		return TranscribeResponse{}, err
	}
	httpReq.Header.Set("Content-Type", "application/json")

	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return TranscribeResponse{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return TranscribeResponse{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return TranscribeResponse{}, fmt.Errorf("%w: stt status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(respBytes)))
	}
	var out TranscribeResponse
	if err := json.Unmarshal(respBytes, &out); err != nil {
		return TranscribeResponse{}, err
	}
	return out, nil
}

// Synthesize ensures voice-engine is running (spawning on demand if available) and synthesizes WAV bytes.
func (m *Manager) Synthesize(ctx context.Context, req SynthesizeRequest) ([]byte, error) {
	if m.cfgStore != nil && !m.cfgStore.Get().TTSEnabled {
		return nil, fmt.Errorf("%w: tts disabled", ErrUnavailable)
	}
	if req.Speed <= 0 {
		req.Speed = 1.0
	}
	m.beginUse()
	defer m.endUse()
	if err := m.ensureRunning(ctx); err != nil {
		return nil, err
	}

	body, err := json.Marshal(req)
	if err != nil {
		return nil, err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, m.baseURL+"/synthesize", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	httpReq.Header.Set("Content-Type", "application/json")

	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return nil, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%w: status %d", ErrUnavailable, resp.StatusCode)
	}
	wav, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return nil, err
	}
	if len(wav) == 0 {
		return nil, fmt.Errorf("%w: empty wav response", ErrUnavailable)
	}
	return wav, nil
}

// FetchVoices fetches voice presets from voice-engine if it is already ready (does NOT spawn it).
func (m *Manager) FetchVoices(ctx context.Context) ([]model.VoicePreset, error) {
	if m.Status() != StatusReady {
		return nil, ErrUnavailable
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, m.baseURL+"/voices", nil)
	if err != nil {
		return nil, err
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("status %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 2<<20))
	if err != nil {
		return nil, err
	}
	var out []model.VoicePreset
	if err := json.Unmarshal(raw, &out); err == nil && len(out) > 0 {
		return out, nil
	}
	var wrapped struct {
		Voices []model.VoicePreset `json:"voices"`
	}
	if err := json.Unmarshal(raw, &wrapped); err != nil {
		return nil, err
	}
	return wrapped.Voices, nil
}

// Cancel sends a best-effort POST /cancel to voice-engine when running so any
// queued or in-flight synthesis aborts immediately on barge-in or turn switch.
func (m *Manager) Cancel(ctx context.Context) {
	if m.Status() != StatusReady {
		return
	}
	cCtx, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(cCtx, http.MethodPost, m.baseURL+"/cancel", nil)
	if err != nil {
		return
	}
	if resp, err := m.httpClient.Do(req); err == nil {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		resp.Body.Close()
	}
}

// Shutdown sends POST /shutdown to voice-engine and waits briefly for the subprocess to exit.
func (m *Manager) Shutdown(ctx context.Context) {
	m.mu.Lock()
	if m.idleTimer != nil {
		m.idleTimer.Stop()
		m.idleTimer = nil
	}
	cmd := m.cmd
	exitCh := m.exitCh
	wasActive := m.status != StatusSleeping || cmd != nil
	m.status = StatusSleeping
	m.cmd = nil
	m.exitCh = nil
	m.mu.Unlock()

	if !wasActive {
		return
	}

	reqCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	if req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, m.baseURL+"/shutdown", nil); err == nil {
		if resp, err := m.httpClient.Do(req); err == nil {
			resp.Body.Close()
		}
	}

	if cmd != nil && cmd.Process != nil && exitCh != nil {
		select {
		case <-exitCh:
		case <-time.After(1500 * time.Millisecond):
			terminateSubprocessGroup(cmd, exitCh)
		}
	}
}

// Close shuts down the voice-engine and stops idle unload timers.
func (m *Manager) Close() {
	m.mu.Lock()
	m.closed = true
	m.mu.Unlock()
	m.Shutdown(context.Background())
}

func (m *Manager) ensureRunning(ctx context.Context) error {
	if m.cfgStore != nil {
		cfg := m.cfgStore.Get()
		if !cfg.TTSEnabled && !cfg.STTEnabled {
			return fmt.Errorf("%w: voice engine disabled", ErrUnavailable)
		}
	}
	// Fast path: check if already healthy.
	if m.checkHealth(ctx) {
		m.mu.Lock()
		m.status = StatusReady
		m.mu.Unlock()
		m.touchIdleTimer()
		return nil
	}

	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return ErrUnavailable
	}
	if m.disableSpawn {
		m.status = StatusSleeping
		m.mu.Unlock()
		return ErrUnavailable
	}
	if m.status != StatusStarting {
		voiceEngineDir := ""
		if m.runtime != nil {
			voiceEngineDir = m.runtime.ResolveVoiceEngineSourceDir()
		}
		if voiceEngineDir == "" && m.repoRoot != "" {
			voiceEngineDir = filepath.Join(m.repoRoot, "voice-engine")
		}
		serverPy := filepath.Join(voiceEngineDir, "server.py")
		if voiceEngineDir == "" || !fileExistsRegular(serverPy) {
			m.status = StatusSleeping
			m.mu.Unlock()
			return fmt.Errorf("%w: server.py not found at %s", ErrUnavailable, serverPy)
		}

		pyBin, useManaged := m.runtime.ResolvePythonForEngine(voiceEngineDir)
		if pyBin == "" {
			m.status = StatusSleeping
			m.mu.Unlock()
			return fmt.Errorf("%w: python venv not found (managed or dev under %s)", ErrUnavailable, voiceEngineDir)
		}

		idleSec := 180
		if m.cfgStore != nil {
			idleSec = m.cfgStore.Get().TTSIdleUnloadSec
		}
		if idleSec < 15 {
			idleSec = 180
		}
		sttIdleSec := 60
		if idleSec < sttIdleSec {
			sttIdleSec = idleSec
		}
		args := []string{
			serverPy,
			"--lazy",
			"--tts-idle-unload-sec", fmt.Sprintf("%d", idleSec),
			"--stt-idle-unload-sec", fmt.Sprintf("%d", sttIdleSec),
			"--parent-pid", fmt.Sprintf("%d", os.Getpid()),
		}
		if u, err := url.Parse(m.baseURL); err == nil {
			if p := u.Port(); p != "" {
				args = append(args, "--port", p)
			}
		}
		cmd := exec.Command(pyBin, args...)
		cmd.Dir = voiceEngineDir
		configureSubprocessGroup(cmd)
		if useManaged && m.runtime != nil {
			env := append([]string(nil), os.Environ()...)
			env = setEnv(env, "AGY_PET_MODELS_DIR", m.runtime.ModelsDir())
			env = setEnv(env, "AGY_PET_VOICE_DATA_DIR", m.runtime.VoiceDataDir())
			cmd.Env = env
		}
		if err := cmd.Start(); err != nil {
			m.status = StatusSleeping
			m.mu.Unlock()
			return fmt.Errorf("%w: start voice-engine: %v", ErrUnavailable, err)
		}
		exitCh := make(chan struct{})
		m.cmd = cmd
		m.exitCh = exitCh
		m.status = StatusStarting

		// Single reaper goroutine owns cmd.Wait() so Shutdown never races on Wait().
		go func(c *exec.Cmd, done chan struct{}) {
			_ = c.Wait()
			close(done)
			m.mu.Lock()
			if m.cmd == c {
				m.cmd = nil
				m.exitCh = nil
				m.status = StatusSleeping
			}
			m.mu.Unlock()
		}(cmd, exitCh)
	}
	m.mu.Unlock()

	deadline := time.Now().Add(m.startTimeout)
	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()

	for {
		if m.checkHealth(ctx) {
			m.mu.Lock()
			m.status = StatusReady
			m.mu.Unlock()
			m.touchIdleTimer()
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("%w: timed out waiting for voice-engine health", ErrUnavailable)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-ticker.C:
		}
	}
}

func (m *Manager) checkHealth(ctx context.Context) bool {
	hCtx, cancel := context.WithTimeout(ctx, 400*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(hCtx, http.MethodGet, m.baseURL+"/health", nil)
	if err != nil {
		return false
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

func (m *Manager) markSleepingIfUnhealthy() {
	if !m.checkHealth(context.Background()) {
		m.mu.Lock()
		if m.status == StatusReady {
			m.status = StatusSleeping
		}
		m.mu.Unlock()
	}
}

func (m *Manager) beginUse() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.inFlight++
	if m.idleTimer != nil {
		m.idleTimer.Stop()
		m.idleTimer = nil
	}
}

func (m *Manager) endUse() {
	m.mu.Lock()
	if m.inFlight > 0 {
		m.inFlight--
	}
	stillBusy := m.inFlight > 0
	m.mu.Unlock()
	if !stillBusy {
		m.touchIdleTimer()
	}
}

func (m *Manager) touchIdleTimer() {
	idleSec := 180
	if m.cfgStore != nil {
		idleSec = m.cfgStore.Get().TTSIdleUnloadSec
	}
	if idleSec < 1 {
		idleSec = 180
	}
	d := time.Duration(idleSec) * time.Second

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.inFlight > 0 || m.status != StatusReady {
		return
	}
	if m.idleTimer != nil {
		m.idleTimer.Stop()
	}
	m.idleTimer = time.AfterFunc(d, func() {
		m.mu.Lock()
		busy := m.inFlight > 0
		m.mu.Unlock()
		if busy {
			return
		}
		m.Shutdown(context.Background())
	})
}

// ScheduleIdleUnload overrides the idle timer duration (primarily for testing).
func (m *Manager) ScheduleIdleUnload(d time.Duration) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return
	}
	if m.idleTimer != nil {
		m.idleTimer.Stop()
	}
	m.idleTimer = time.AfterFunc(d, func() {
		m.Shutdown(context.Background())
	})
}
