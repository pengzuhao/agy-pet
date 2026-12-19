package tts

import (
	"bytes"
	"context"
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

// Options configures the on-demand TTS manager.
type Options struct {
	BaseURL         string // default http://127.0.0.1:17389
	RepoRoot        string
	CfgStore        *config.Store
	HTTPClient      *http.Client
	StartTimeout    time.Duration // default 15s
	DisableSpawn    bool          // true when external server is already managed or in unit tests
	IdleCheckPeriod time.Duration // optional override for testing
}

// Manager lazily starts the Python voice-engine subprocess on demand, synthesizes speech,
// and gracefully calls POST /shutdown after ttsIdleUnloadSec of inactivity to free RAM.
type Manager struct {
	mu           sync.Mutex
	baseURL      string
	repoRoot     string
	cfgStore     *config.Store
	httpClient   *http.Client
	startTimeout time.Duration
	disableSpawn bool

	status       string
	cmd          *exec.Cmd
	lastUsed     time.Time
	idleTimer    *time.Timer
	closed       bool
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
	return &Manager{
		baseURL:      baseURL,
		repoRoot:     opts.RepoRoot,
		cfgStore:     opts.CfgStore,
		httpClient:   client,
		startTimeout: startTimeout,
		disableSpawn: opts.DisableSpawn,
		status:       StatusSleeping,
	}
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
	return m.ensureRunning(ctx)
}

// Synthesize ensures voice-engine is running (spawning on demand if available) and synthesizes WAV bytes.
func (m *Manager) Synthesize(ctx context.Context, req SynthesizeRequest) ([]byte, error) {
	if req.Speed <= 0 {
		req.Speed = 1.0
	}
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
	m.touchIdleTimer()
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
	wasActive := m.status != StatusSleeping || cmd != nil
	m.status = StatusSleeping
	m.cmd = nil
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

	if cmd != nil && cmd.Process != nil {
		done := make(chan struct{})
		go func() {
			_ = cmd.Wait()
			close(done)
		}()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			_ = cmd.Process.Kill()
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
		pyBin := filepath.Join(m.repoRoot, "voice-engine", ".venv", "bin", "python")
		serverPy := filepath.Join(m.repoRoot, "voice-engine", "server.py")
		if _, err := os.Stat(pyBin); err != nil {
			m.status = StatusSleeping
			m.mu.Unlock()
			return fmt.Errorf("%w: python venv not found at %s", ErrUnavailable, pyBin)
		}
		if _, err := os.Stat(serverPy); err != nil {
			m.status = StatusSleeping
			m.mu.Unlock()
			return fmt.Errorf("%w: server.py not found at %s", ErrUnavailable, serverPy)
		}

		args := []string{serverPy}
		if u, err := url.Parse(m.baseURL); err == nil {
			if p := u.Port(); p != "" {
				args = append(args, "--port", p)
			}
		}
		cmd := exec.Command(pyBin, args...)
		cmd.Dir = filepath.Join(m.repoRoot, "voice-engine")
		if err := cmd.Start(); err != nil {
			m.status = StatusSleeping
			m.mu.Unlock()
			return fmt.Errorf("%w: start voice-engine: %v", ErrUnavailable, err)
		}
		m.cmd = cmd
		m.status = StatusStarting

		// Reap process if it exits unexpectedly.
		go func(c *exec.Cmd) {
			_ = c.Wait()
			m.mu.Lock()
			if m.cmd == c {
				m.cmd = nil
				m.status = StatusSleeping
			}
			m.mu.Unlock()
		}(cmd)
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
	if m.closed {
		return
	}
	m.lastUsed = time.Now()
	if m.idleTimer != nil {
		m.idleTimer.Stop()
	}
	m.idleTimer = time.AfterFunc(d, func() {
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
