package tts

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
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

// TranscribeResponse matches voice-engine POST /stt/transcribe output (camelCase & snake_case compatible).
type TranscribeResponse struct {
	OK                bool    `json:"ok"`
	Text              string  `json:"text"`
	RawText           string  `json:"raw_text,omitempty"`
	Backend           string  `json:"backend,omitempty"`
	Engine            string  `json:"engine,omitempty"`
	DurationSec       float64 `json:"durationSec,omitempty"`
	DurationMs        int     `json:"duration_ms,omitempty"`
	TrimmedMs         int     `json:"trimmed_ms,omitempty"`
	LatencyMs         int     `json:"latencyMs,omitempty"`
	Language          string  `json:"language,omitempty"`
	Emotion           string  `json:"emotion,omitempty"`
	Degraded          bool    `json:"degraded,omitempty"`
	Filtered          bool    `json:"filtered,omitempty"`
	FilterReason      string  `json:"filterReason,omitempty"`
	HasSpeech         *bool   `json:"hasSpeech,omitempty"`
	SpeechSec         float64 `json:"speechSec,omitempty"`
	SpeechRatio       float64 `json:"speechRatio,omitempty"`
	SpeakerScore      float64 `json:"speakerScore,omitempty"`
	Threshold         float64 `json:"threshold,omitempty"`
	LockState         string  `json:"lockState,omitempty"`
	EnrolledSpeechSec float64 `json:"enrolledSpeechSec,omitempty"`
	RejectedStreak    int     `json:"rejectedStreak,omitempty"`
	OwnerEnrolled     bool    `json:"ownerEnrolled"`
	OwnerSpeechSec    float64 `json:"ownerSpeechSec,omitempty"`
	LockSource        string  `json:"lockSource,omitempty"`
	GuestWakeMatched  string  `json:"guestWakeMatched,omitempty"`
	OverlapSliced     bool    `json:"overlapSliced,omitempty"`
	TSEApplied           bool    `json:"tseApplied,omitempty"`
	TSEBackend           string  `json:"tseBackend,omitempty"`
	TSELatencyMs         int     `json:"tseLatencyMs,omitempty"`
	MultiSpeakerDetected bool    `json:"multiSpeakerDetected,omitempty"`
	DistinctSpeakers     int     `json:"distinctSpeakers,omitempty"`
}

// TranscribeOptions configures a POST /stt/transcribe request to voice-engine.
type TranscribeOptions struct {
	Backend          string
	Language         string
	Hotwords         []string
	PackID           string
	SampleRate       int
	ContentType      string
	SessionID        string
	Source           string
	NeuralVAD        bool
	SpeakerLock      bool
	GuestBypass      bool
	GuestWakeEnabled bool
	GuestWakeWords   []string
	OverlapSep       bool
	LockMode         string
	AllowEnroll      *bool
}

// SpeakerStatusResponse matches voice-engine GET /speaker/status output.
type SpeakerStatusResponse struct {
	OK                bool    `json:"ok"`
	Available         bool    `json:"available"`
	VADAvailable      bool    `json:"vadAvailable"`
	SpeakerAvailable  bool    `json:"speakerAvailable"`
	VADBackend        string  `json:"vadBackend,omitempty"`
	SpeakerBackend    string  `json:"speakerBackend,omitempty"`
	ModelLoaded       bool    `json:"modelLoaded"`
	SessionID         string  `json:"sessionId,omitempty"`
	LockState         string  `json:"lockState"`
	EnrolledSpeechSec float64 `json:"enrolledSpeechSec"`
	RejectedStreak    int     `json:"rejectedStreak"`
	Mode              string  `json:"mode,omitempty"`
	OwnerEnrolled     bool    `json:"ownerEnrolled"`
	OwnerSpeechSec    float64 `json:"ownerSpeechSec"`
	LockSource        string  `json:"lockSource,omitempty"`
	GuestBypass       bool    `json:"guestBypass"`
	GuestWakeMatched  string  `json:"guestWakeMatched,omitempty"`
	OverlapSliced     bool    `json:"overlapSliced,omitempty"`
}

// SpeakerProbeResponse matches voice-engine POST /speaker/probe output.
type SpeakerProbeResponse struct {
	OK                bool    `json:"ok"`
	Available         bool    `json:"available"`
	HasSpeech         bool    `json:"hasSpeech"`
	SpeechSec         float64 `json:"speechSec"`
	SpeechRatio       float64 `json:"speechRatio"`
	Allowed           bool    `json:"allowed"`
	Filtered          bool    `json:"filtered"`
	FilterReason      string  `json:"filterReason,omitempty"`
	Reason            string  `json:"reason,omitempty"`
	SpeakerScore      float64 `json:"speakerScore"`
	Threshold         float64 `json:"threshold"`
	LockState         string  `json:"lockState,omitempty"`
	EnrolledSpeechSec float64 `json:"enrolledSpeechSec"`
	RejectedStreak    int     `json:"rejectedStreak"`
	LatencyMs         int     `json:"latencyMs"`
	OwnerEnrolled     bool    `json:"ownerEnrolled"`
	OwnerSpeechSec    float64 `json:"ownerSpeechSec"`
	LockSource        string  `json:"lockSource,omitempty"`
	OverlapSliced     bool    `json:"overlapSliced,omitempty"`
}

// SpeakerResetResponse matches voice-engine POST /speaker/reset output.
type SpeakerResetResponse struct {
	OK        bool   `json:"ok"`
	SessionID string `json:"sessionId,omitempty"`
	LockState string `json:"lockState"`
	Reset     bool   `json:"reset"`
}

// OwnerVoiceprintStatus matches GET /speaker/owner/status and POST /speaker/owner/enroll output.
type OwnerVoiceprintStatus struct {
	OK               bool    `json:"ok"`
	Enrolled         bool    `json:"enrolled"`
	Available        bool    `json:"available"`
	Dim              int     `json:"dim"`
	SpeechSec        float64 `json:"speechSec"`
	SampleCount      int     `json:"sampleCount"`
	RMSRef           float64 `json:"rmsRef"`
	CreatedAt        string  `json:"createdAt"`
	UpdatedAt        string  `json:"updatedAt"`
	Model            string  `json:"model"`
	VoxLockAvailable bool    `json:"voxlockAvailable"`
	VoxLockRefReady  bool    `json:"voxlockRefReady"`
}

// OwnerDeleteResponse matches DELETE /speaker/owner output.
type OwnerDeleteResponse struct {
	OK       bool `json:"ok"`
	Enrolled bool `json:"enrolled"`
	Deleted  bool `json:"deleted"`
}

// OwnerEnrollError carries structured voice-engine errors (e.g. HTTP 400 insufficient_speech).
type OwnerEnrollError struct {
	StatusCode int
	Code       string
	Message    string
	SpeechSec  float64
}

func (e *OwnerEnrollError) Error() string {
	if e == nil {
		return ""
	}
	if e.Message != "" {
		return e.Message
	}
	if e.Code != "" {
		return e.Code
	}
	return fmt.Sprintf("owner enroll failed with status %d", e.StatusCode)
}

// PCMStreamMeta describes the raw PCM format returned by POST /synthesize/stream?format=pcm.
type PCMStreamMeta struct {
	SampleRate int `json:"sample_rate"`
	Channels   int `json:"channels"`
	Bits       int `json:"bits"`
}

// TurnDetectResponse matches voice-engine POST /vad/turn_detect output.
type TurnDetectResponse struct {
	Complete          bool    `json:"complete"`
	Probability       float64 `json:"probability"`
	RecommendedWaitMs int     `json:"recommended_wait_ms"`
	Engine            string  `json:"engine"`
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
	AuthToken    string        // optional per-run voice-engine Bearer token (auto-generated when empty)
}

type usageKind int

const (
	usageTTS usageKind = iota
	usageSTT
)

// Manager lazily starts the Python voice-engine subprocess on demand, synthesizes speech,
// and manages layered idle unloading: TTS/STT models unload independently on their own idle
// timeouts (ttsIdleUnloadSec / sttIdleUnloadSec), while the subprocess only shuts down once
// all active model deadlines have elapsed.
type Manager struct {
	mu           sync.Mutex
	baseURL      string
	repoRoot     string
	cfgStore     *config.Store
	runtime      *RuntimeManager
	httpClient   *http.Client
	streamClient *http.Client
	startTimeout time.Duration
	disableSpawn bool
	authToken    string

	status              string
	cmd                 *exec.Cmd
	exitCh              chan struct{}
	inFlight            int
	idleTimer           *time.Timer
	idleTimerGen        uint64
	ttsActive           bool
	sttActive           bool
	ttsIdleDeadline     time.Time
	sttIdleDeadline     time.Time
	processIdleDeadline time.Time
	ttsIdleOverride       time.Duration // optional test override
	sttIdleOverride       time.Duration // optional test override
	startupFinisherActive bool
	closeCh               chan struct{}
	closed                bool
}

// NewManager creates an on-demand TTS Manager initially in "sleeping" status.
func NewManager(opts Options) *Manager {
	baseURL := strings.TrimRight(opts.BaseURL, "/")
	if baseURL == "" {
		baseURL = "http://127.0.0.1:17389"
	}
	client := opts.HTTPClient
	var streamClient *http.Client
	if client == nil {
		client = &http.Client{Timeout: 45 * time.Second}
		streamClient = &http.Client{
			Transport: &http.Transport{
				ResponseHeaderTimeout: 30 * time.Second,
			},
		}
	} else {
		streamClient = client
	}
	startTimeout := opts.StartTimeout
	if startTimeout <= 0 {
		startTimeout = 35 * time.Second
	}
	rt := opts.Runtime
	if rt == nil {
		rt = NewRuntimeManager(RuntimeManagerOptions{RepoRoot: opts.RepoRoot})
	}
	authToken := strings.TrimSpace(opts.AuthToken)
	if authToken == "" {
		var raw [32]byte
		if _, err := rand.Read(raw[:]); err == nil {
			authToken = hex.EncodeToString(raw[:])
		}
	}
	return &Manager{
		baseURL:      baseURL,
		repoRoot:     opts.RepoRoot,
		cfgStore:     opts.CfgStore,
		runtime:      rt,
		httpClient:   client,
		streamClient: streamClient,
		startTimeout: startTimeout,
		disableSpawn: opts.DisableSpawn,
		authToken:    authToken,
		status:       StatusSleeping,
		closeCh:      make(chan struct{}),
	}
}

// AuthToken returns the per-run Bearer token shared with the managed voice-engine subprocess.
func (m *Manager) AuthToken() string {
	return m.authToken
}

func (m *Manager) applyAuth(req *http.Request) {
	if m != nil && m.authToken != "" && req != nil {
		req.Header.Set("Authorization", "Bearer "+m.authToken)
	}
}

// RuntimeManager returns the associated managed voice runtime manager.
func (m *Manager) RuntimeManager() *RuntimeManager {
	return m.runtime
}

// VoiceProcessInfo describes the live voice-engine subprocess status and memory footprint.
// On Apple Silicon (MLX), process RSS alone can be tiny (~30-50MB) while Metal unified GPU
// memory holds multi-GB models, so RSS and Metal active/peak/cache are reported separately.
type VoiceProcessInfo struct {
	Status        string  // "running" | "starting" | "sleeping"
	PID           int
	MemMB         int64
	RSSMB         float64
	MetalActiveMB float64
	MetalPeakMB   float64
	MetalCacheMB  float64
}

type healthMetrics struct {
	rssMB         float64
	metalActiveMB float64
	metalPeakMB   float64
	metalCacheMB  float64
	pid           int
}

// Status returns "sleeping", "starting", or "ready".
func (m *Manager) Status() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.status
}

// ProcessInfo returns the live voice-engine subprocess status, PID, and memory usage (MB).
// When the subprocess is active, it performs a fast local /health query to read RSS and Metal memory.
func (m *Manager) ProcessInfo(ctx context.Context) VoiceProcessInfo {
	m.mu.Lock()
	st := m.status
	var pid int
	if m.cmd != nil && m.cmd.Process != nil {
		pid = m.cmd.Process.Pid
	}
	disableSpawn := m.disableSpawn
	m.mu.Unlock()

	if st == StatusStarting {
		return VoiceProcessInfo{Status: StatusStarting, PID: pid}
	}

	// Probe live /health when managed process is ready/tracked, or (in real mode) to detect
	// an externally-started voice-engine listening on baseURL.
	shouldProbe := st == StatusReady || pid > 0 || !disableSpawn
	if !shouldProbe {
		return VoiceProcessInfo{Status: StatusSleeping}
	}

	metrics, ok := m.probeHealthMetrics(ctx)
	if !ok {
		if st == StatusReady && pid == 0 {
			m.mu.Lock()
			if m.status == StatusReady && m.cmd == nil {
				m.status = StatusSleeping
			}
			m.mu.Unlock()
		}
		return VoiceProcessInfo{Status: StatusSleeping}
	}

	if pid == 0 && metrics.pid > 0 {
		pid = metrics.pid
	}
	memMB := int64(math.Round(metrics.rssMB))
	if metal := int64(math.Round(metrics.metalActiveMB)); metal > memMB {
		memMB = metal
	}
	return VoiceProcessInfo{
		Status:        "running",
		PID:           pid,
		MemMB:         memMB,
		RSSMB:         metrics.rssMB,
		MetalActiveMB: metrics.metalActiveMB,
		MetalPeakMB:   metrics.metalPeakMB,
		MetalCacheMB:  metrics.metalCacheMB,
	}
}

func (m *Manager) probeHealthMetrics(ctx context.Context) (healthMetrics, bool) {
	if ctx == nil {
		ctx = context.Background()
	}
	hCtx, cancel := context.WithTimeout(ctx, 350*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(hCtx, http.MethodGet, m.baseURL+"/health", nil)
	if err != nil {
		return healthMetrics{}, false
	}
	m.applyAuth(req)
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return healthMetrics{}, false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return healthMetrics{}, false
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 32*1024))
	if err != nil {
		return healthMetrics{}, true
	}
	var payload struct {
		RSSMB         float64 `json:"rssMb"`
		MetalActiveMB float64 `json:"metalActiveMb"`
		MetalPeakMB   float64 `json:"metalPeakMb"`
		MetalCacheMB  float64 `json:"metalCacheMb"`
		PID           int     `json:"pid"`
	}
	_ = json.Unmarshal(raw, &payload)
	return healthMetrics{
		rssMB:         math.Round(payload.RSSMB*10) / 10,
		metalActiveMB: math.Round(payload.MetalActiveMB*10) / 10,
		metalPeakMB:   math.Round(payload.MetalPeakMB*10) / 10,
		metalCacheMB:  math.Round(payload.MetalCacheMB*10) / 10,
		pid:           payload.PID,
	}, true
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
	m.beginUse()
	defer m.endUse(usageTTS)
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
	defer m.endUse(usageSTT)
	if err := m.ensureRunning(ctx); err != nil {
		return err
	}
	payload, _ := json.Marshal(map[string]string{"backend": backend})
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, m.baseURL+"/stt/warmup", bytes.NewReader(payload))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	m.applyAuth(req)
	resp, err := m.httpClient.Do(req)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 8192))
	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusUnauthorized {
			m.markSleeping()
		}
		return fmt.Errorf("%w: stt warmup status %d", ErrUnavailable, resp.StatusCode)
	}
	return nil
}

// KeepaliveSTT resets the voice-engine STT idle unload timer (aligned with 300s STT idle policy)
// without spawning the subprocess when already sleeping, and without extending TTS idle unload.
func (m *Manager) KeepaliveSTT(ctx context.Context) error {
	if m.Status() != StatusReady {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	kCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(kCtx, http.MethodPost, m.baseURL+"/stt/keepalive", nil)
	if err != nil {
		return err
	}
	m.applyAuth(req)
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("%w: stt keepalive status %d", ErrUnavailable, resp.StatusCode)
	}
	m.touchSTTIdleTimer()
	return nil
}

// UnloadModels forwards a lightweight model unload request ("stt" | "tts" | "all") to a running
// voice-engine subprocess. When voice-engine is sleeping or not ready, it NEVER cold-starts the
// subprocess and returns skipped=true, err=nil.
func (m *Manager) UnloadModels(ctx context.Context, target string) (skipped bool, err error) {
	t := strings.ToLower(strings.TrimSpace(target))
	if t == "" {
		t = "stt"
	}
	switch t {
	case "stt", "tts", "all":
	default:
		return false, fmt.Errorf("invalid unload target %q (expected stt, tts, or all)", target)
	}

	if m.Status() != StatusReady {
		return true, nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	uCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()

	var errs []error
	if t == "stt" || t == "all" {
		if uErr := m.unloadModelEndpoint(uCtx, "/stt/unload"); uErr != nil {
			errs = append(errs, uErr)
		} else {
			m.clearUsageIdle(usageSTT)
		}
	}
	if t == "tts" || t == "all" {
		if uErr := m.unloadModelEndpoint(uCtx, "/tts/unload"); uErr != nil {
			errs = append(errs, uErr)
		} else {
			m.clearUsageIdle(usageTTS)
		}
	}
	if len(errs) > 0 {
		return false, errors.Join(errs...)
	}
	return false, nil
}

func (m *Manager) unloadModelEndpoint(ctx context.Context, path string) error {
	if ctx == nil {
		ctx = context.Background()
	}
	uCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(uCtx, http.MethodPost, m.baseURL+path, nil)
	if err != nil {
		return err
	}
	m.applyAuth(req)
	resp, err := m.httpClient.Do(req)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return fmt.Errorf("%w: %s: %v", ErrUnavailable, path, err)
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusUnauthorized {
			m.markSleeping()
		}
		return fmt.Errorf("%w: %s status %d", ErrUnavailable, path, resp.StatusCode)
	}
	return nil
}

// Transcribe sends raw WAV/PCM audio bytes directly (binary upload, zero double Base64)
// to local voice-engine POST /stt/transcribe for high-accuracy ASR.
func (m *Manager) Transcribe(
	ctx context.Context,
	wavBytes []byte,
	backend string,
	language string,
	hotwords []string,
	packID string,
	sampleRate ...int,
) (TranscribeResponse, error) {
	sr := 16000
	if len(sampleRate) > 0 && sampleRate[0] > 0 {
		sr = sampleRate[0]
	}
	return m.TranscribeWithOptions(ctx, wavBytes, TranscribeOptions{
		Backend:    backend,
		Language:   language,
		Hotwords:   hotwords,
		PackID:     packID,
		SampleRate: sr,
	})
}

// TranscribeWithOptions sends raw WAV/PCM audio bytes to local voice-engine POST /stt/transcribe
// with optional neural VAD and session speaker-lock parameters.
func (m *Manager) TranscribeWithOptions(
	ctx context.Context,
	wavBytes []byte,
	opts TranscribeOptions,
) (TranscribeResponse, error) {
	if len(wavBytes) == 0 {
		return TranscribeResponse{}, errors.New("empty audio")
	}
	if m.cfgStore != nil && !m.cfgStore.Get().STTEnabled {
		return TranscribeResponse{}, fmt.Errorf("%w: stt disabled", ErrUnavailable)
	}
	m.beginUse()
	defer m.endUse(usageSTT)
	if err := m.ensureRunning(ctx); err != nil {
		return TranscribeResponse{}, err
	}

	q := url.Values{}
	if b := strings.TrimSpace(opts.Backend); b != "" {
		q.Set("backend", b)
	}
	if lang := strings.TrimSpace(opts.Language); lang != "" {
		q.Set("language", lang)
	}
	if pk := strings.TrimSpace(opts.PackID); pk != "" {
		q.Set("pack_id", pk)
	}
	sr := opts.SampleRate
	if sr <= 0 {
		sr = 16000
	}
	q.Set("sample_rate", strconv.Itoa(sr))
	q.Set("trim_silence", "true")
	if len(opts.Hotwords) > 0 {
		capped := opts.Hotwords
		if len(capped) > 15 {
			capped = capped[:15]
		}
		q.Set("hotwords", strings.Join(capped, ","))
	}

	sid := strings.TrimSpace(opts.SessionID)
	src := strings.TrimSpace(opts.Source)
	lockMode := strings.TrimSpace(opts.LockMode)
	if lockMode != "" {
		lockMode = model.NormalizeSpeakerLockMode(lockMode)
	}
	if sid != "" {
		q.Set("session_id", sid)
	}
	if src != "" {
		q.Set("source", src)
	}
	q.Set("neural_vad", strconv.FormatBool(opts.NeuralVAD))
	q.Set("speaker_lock", strconv.FormatBool(opts.SpeakerLock))
	q.Set("guest_bypass", strconv.FormatBool(opts.GuestBypass))
	if opts.GuestWakeEnabled {
		q.Set("guest_wake_enabled", "true")
		if len(opts.GuestWakeWords) > 0 {
			capped := opts.GuestWakeWords
			if len(capped) > 32 {
				capped = capped[:32]
			}
			q.Set("guest_wake_words", strings.Join(capped, ","))
		}
	}
	if opts.OverlapSep {
		q.Set("overlap_sep", "true")
	}
	if lockMode != "" {
		q.Set("lock_mode", lockMode)
	}
	if opts.AllowEnroll != nil {
		q.Set("allow_enroll", strconv.FormatBool(*opts.AllowEnroll))
	}

	endpoint := m.baseURL + "/stt/transcribe"
	if encoded := q.Encode(); encoded != "" {
		endpoint += "?" + encoded
	}
	contentType := "application/octet-stream"
	if len(wavBytes) >= 12 && string(wavBytes[:4]) == "RIFF" && string(wavBytes[8:12]) == "WAVE" {
		contentType = "audio/wav"
	} else if ct := strings.TrimSpace(opts.ContentType); ct != "" && !strings.HasPrefix(strings.ToLower(ct), "application/json") {
		contentType = ct
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(wavBytes))
	if err != nil {
		return TranscribeResponse{}, err
	}
	httpReq.Header.Set("Content-Type", contentType)
	if sid != "" {
		httpReq.Header.Set("X-STT-Session-Id", sid)
	}
	if src != "" {
		httpReq.Header.Set("X-STT-Source", src)
	}
	httpReq.Header.Set("X-STT-Neural-Vad", strconv.FormatBool(opts.NeuralVAD))
	httpReq.Header.Set("X-STT-Speaker-Lock", strconv.FormatBool(opts.SpeakerLock))
	httpReq.Header.Set("X-STT-Guest-Bypass", strconv.FormatBool(opts.GuestBypass))
	if opts.GuestWakeEnabled {
		httpReq.Header.Set("X-STT-Guest-Wake-Enabled", "true")
	}
	if opts.OverlapSep {
		httpReq.Header.Set("X-STT-Overlap-Sep", "true")
	}
	if lockMode != "" {
		httpReq.Header.Set("X-STT-Lock-Mode", lockMode)
	}
	if opts.AllowEnroll != nil {
		httpReq.Header.Set("X-STT-Allow-Enroll", strconv.FormatBool(*opts.AllowEnroll))
	}
	m.applyAuth(httpReq)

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
		if resp.StatusCode == http.StatusUnauthorized {
			m.markSleeping()
		}
		return TranscribeResponse{}, fmt.Errorf("%w: stt status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(respBytes)))
	}
	var raw struct {
		OK                *bool   `json:"ok"`
		Text              string  `json:"text"`
		RawText           string  `json:"raw_text"`
		RawTextCamel      string  `json:"rawText"`
		Backend           string  `json:"backend"`
		Engine            string  `json:"engine"`
		DurationSec       float64 `json:"durationSec"`
		DurationMs        int     `json:"duration_ms"`
		TrimmedMs         int     `json:"trimmed_ms"`
		LatencyMs         int     `json:"latencyMs"`
		LatencyMsSnake    int     `json:"latency_ms"`
		Language          string  `json:"language"`
		Emotion           string  `json:"emotion"`
		Degraded          bool    `json:"degraded"`
		Filtered          bool    `json:"filtered"`
		FilterReason      string  `json:"filterReason"`
		HasSpeech         *bool   `json:"hasSpeech"`
		SpeechSec         float64 `json:"speechSec"`
		SpeechRatio       float64 `json:"speechRatio"`
		SpeakerScore      float64 `json:"speakerScore"`
		Threshold         float64 `json:"threshold"`
		LockState         string  `json:"lockState"`
		EnrolledSpeechSec float64 `json:"enrolledSpeechSec"`
		RejectedStreak    int     `json:"rejectedStreak"`
		OwnerEnrolled     bool    `json:"ownerEnrolled"`
		OwnerSpeechSec    float64 `json:"ownerSpeechSec"`
		LockSource        string  `json:"lockSource"`
		GuestWakeMatched  string  `json:"guestWakeMatched"`
		OverlapSliced     bool    `json:"overlapSliced"`
		TSEApplied           bool    `json:"tseApplied"`
		TSEBackend           string  `json:"tseBackend"`
		TSELatencyMs         int     `json:"tseLatencyMs"`
		MultiSpeakerDetected bool    `json:"multiSpeakerDetected"`
		DistinctSpeakers     int     `json:"distinctSpeakers"`
	}
	if err := json.Unmarshal(respBytes, &raw); err != nil {
		return TranscribeResponse{}, err
	}
	rawText := raw.RawText
	if rawText == "" {
		rawText = raw.RawTextCamel
	}
	out := TranscribeResponse{
		OK:                true,
		Text:              raw.Text,
		RawText:           rawText,
		Backend:           raw.Backend,
		Engine:            raw.Engine,
		DurationSec:       raw.DurationSec,
		DurationMs:        raw.DurationMs,
		TrimmedMs:         raw.TrimmedMs,
		LatencyMs:         raw.LatencyMs,
		Language:          raw.Language,
		Emotion:           raw.Emotion,
		Degraded:          raw.Degraded,
		Filtered:          raw.Filtered,
		FilterReason:      raw.FilterReason,
		HasSpeech:         raw.HasSpeech,
		SpeechSec:         raw.SpeechSec,
		SpeechRatio:       raw.SpeechRatio,
		SpeakerScore:      raw.SpeakerScore,
		Threshold:         raw.Threshold,
		LockState:         raw.LockState,
		EnrolledSpeechSec: raw.EnrolledSpeechSec,
		RejectedStreak:    raw.RejectedStreak,
		OwnerEnrolled:     raw.OwnerEnrolled,
		OwnerSpeechSec:    raw.OwnerSpeechSec,
		LockSource:        raw.LockSource,
		GuestWakeMatched:  raw.GuestWakeMatched,
		OverlapSliced:     raw.OverlapSliced,
		TSEApplied:           raw.TSEApplied,
		TSEBackend:           raw.TSEBackend,
		TSELatencyMs:         raw.TSELatencyMs,
		MultiSpeakerDetected: raw.MultiSpeakerDetected,
		DistinctSpeakers:     raw.DistinctSpeakers,
	}
	if raw.OK != nil {
		out.OK = *raw.OK
	}
	if out.Backend == "" {
		out.Backend = out.Engine
	}
	if out.Engine == "" {
		out.Engine = out.Backend
	}
	if out.Backend == "" {
		out.Backend = opts.Backend
		out.Engine = opts.Backend
	}
	if out.RawText == "" && !out.Filtered {
		out.RawText = out.Text
	}
	if out.LatencyMs == 0 && raw.LatencyMsSnake > 0 {
		out.LatencyMs = raw.LatencyMsSnake
	}
	if out.DurationMs == 0 && out.DurationSec > 0 {
		out.DurationMs = int(math.Round(out.DurationSec * 1000))
	}
	if out.DurationSec == 0 && out.DurationMs > 0 {
		out.DurationSec = float64(out.DurationMs) / 1000.0
	}
	return out, nil
}

// SpeakerStatus queries voice-engine GET /speaker/status without cold-spawning the subprocess.
func (m *Manager) SpeakerStatus(ctx context.Context, sessionID string) (SpeakerStatusResponse, error) {
	if m.Status() != StatusReady {
		return SpeakerStatusResponse{}, ErrUnavailable
	}
	endpoint := m.baseURL + "/speaker/status"
	if sid := strings.TrimSpace(sessionID); sid != "" {
		q := url.Values{}
		q.Set("session_id", sid)
		endpoint += "?" + q.Encode()
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return SpeakerStatusResponse{}, err
	}
	m.applyAuth(httpReq)
	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		return SpeakerStatusResponse{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return SpeakerStatusResponse{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return SpeakerStatusResponse{}, fmt.Errorf("%w: speaker status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var out SpeakerStatusResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return SpeakerStatusResponse{}, err
	}
	return out, nil
}

// SpeakerReset calls voice-engine POST /speaker/reset without cold-spawning the subprocess.
func (m *Manager) SpeakerReset(ctx context.Context, sessionID, reason string) (SpeakerResetResponse, error) {
	if m.Status() != StatusReady {
		return SpeakerResetResponse{}, ErrUnavailable
	}
	bodyMap := map[string]string{}
	if sid := strings.TrimSpace(sessionID); sid != "" {
		bodyMap["session_id"] = sid
	}
	if rsn := strings.TrimSpace(reason); rsn != "" {
		bodyMap["reason"] = rsn
	}
	payload, err := json.Marshal(bodyMap)
	if err != nil {
		return SpeakerResetResponse{}, err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, m.baseURL+"/speaker/reset", bytes.NewReader(payload))
	if err != nil {
		return SpeakerResetResponse{}, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	m.applyAuth(httpReq)
	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		return SpeakerResetResponse{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return SpeakerResetResponse{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return SpeakerResetResponse{}, fmt.Errorf("%w: speaker reset status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var out SpeakerResetResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return SpeakerResetResponse{}, err
	}
	return out, nil
}

// SpeakerOwnerStatus queries voice-engine GET /speaker/owner/status without cold-spawning the subprocess.
func (m *Manager) SpeakerOwnerStatus(ctx context.Context) (OwnerVoiceprintStatus, error) {
	if m.Status() != StatusReady {
		return OwnerVoiceprintStatus{}, ErrUnavailable
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodGet, m.baseURL+"/speaker/owner/status", nil)
	if err != nil {
		return OwnerVoiceprintStatus{}, err
	}
	m.applyAuth(httpReq)
	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		return OwnerVoiceprintStatus{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return OwnerVoiceprintStatus{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return OwnerVoiceprintStatus{}, fmt.Errorf("%w: speaker owner status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var out OwnerVoiceprintStatus
	if err := json.Unmarshal(raw, &out); err != nil {
		return OwnerVoiceprintStatus{}, err
	}
	return out, nil
}

// SpeakerOwnerEnroll wakes voice-engine if needed and posts enrollment audio to POST /speaker/owner/enroll.
func (m *Manager) SpeakerOwnerEnroll(
	ctx context.Context,
	audioBytes []byte,
	contentType string,
	sampleRate int,
	appendMode bool,
	minSpeechSec float64,
) (OwnerVoiceprintStatus, error) {
	if len(audioBytes) == 0 {
		return OwnerVoiceprintStatus{}, errors.New("empty audio")
	}
	m.beginUse()
	defer m.endUse(usageSTT)
	if err := m.ensureRunning(ctx); err != nil {
		return OwnerVoiceprintStatus{}, err
	}
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	if minSpeechSec <= 0 {
		minSpeechSec = 3.0
	}

	q := url.Values{}
	q.Set("sample_rate", strconv.Itoa(sampleRate))
	q.Set("append", strconv.FormatBool(appendMode))
	q.Set("min_speech_sec", strconv.FormatFloat(minSpeechSec, 'f', 2, 64))

	ct := "audio/pcm"
	if len(audioBytes) >= 12 && string(audioBytes[:4]) == "RIFF" && string(audioBytes[8:12]) == "WAVE" {
		ct = "audio/wav"
	} else if trimmed := strings.TrimSpace(contentType); trimmed != "" && !strings.HasPrefix(strings.ToLower(trimmed), "application/json") {
		ct = trimmed
	}

	endpoint := m.baseURL + "/speaker/owner/enroll?" + q.Encode()
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(audioBytes))
	if err != nil {
		return OwnerVoiceprintStatus{}, err
	}
	httpReq.Header.Set("Content-Type", ct)
	httpReq.Header.Set("X-Audio-Sample-Rate", strconv.Itoa(sampleRate))
	httpReq.Header.Set("X-Speaker-Append", strconv.FormatBool(appendMode))
	m.applyAuth(httpReq)

	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return OwnerVoiceprintStatus{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 256*1024))
	if err != nil {
		return OwnerVoiceprintStatus{}, err
	}
	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusUnauthorized {
			m.markSleeping()
		}
		var errBody struct {
			Code      string  `json:"code"`
			Error     string  `json:"error"`
			Detail    string  `json:"detail"`
			SpeechSec float64 `json:"speechSec"`
		}
		_ = json.Unmarshal(raw, &errBody)
		msg := strings.TrimSpace(errBody.Error)
		if msg == "" {
			msg = strings.TrimSpace(errBody.Detail)
		}
		if msg == "" {
			msg = strings.TrimSpace(string(raw))
		}
		return OwnerVoiceprintStatus{}, &OwnerEnrollError{
			StatusCode: resp.StatusCode,
			Code:       strings.TrimSpace(errBody.Code),
			Message:    msg,
			SpeechSec:  errBody.SpeechSec,
		}
	}
	var out OwnerVoiceprintStatus
	if err := json.Unmarshal(raw, &out); err != nil {
		return OwnerVoiceprintStatus{}, err
	}
	return out, nil
}

// SpeakerOwnerDelete calls voice-engine DELETE /speaker/owner without cold-spawning the subprocess.
func (m *Manager) SpeakerOwnerDelete(ctx context.Context) (OwnerDeleteResponse, error) {
	if m.Status() != StatusReady {
		return OwnerDeleteResponse{}, ErrUnavailable
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodDelete, m.baseURL+"/speaker/owner", nil)
	if err != nil {
		return OwnerDeleteResponse{}, err
	}
	m.applyAuth(httpReq)
	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		return OwnerDeleteResponse{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return OwnerDeleteResponse{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return OwnerDeleteResponse{}, fmt.Errorf("%w: speaker owner delete status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var out OwnerDeleteResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return OwnerDeleteResponse{}, err
	}
	return out, nil
}

// SpeakerProbe calls voice-engine POST /speaker/probe without cold-spawning the subprocess.
func (m *Manager) SpeakerProbe(
	ctx context.Context,
	audioBytes []byte,
	contentType string,
	sampleRate int,
	sessionID string,
	mode string,
	allowEnroll bool,
	neuralVAD bool,
	speakerLock bool,
	guestBypass ...bool,
) (SpeakerProbeResponse, error) {
	if m.Status() != StatusReady {
		return SpeakerProbeResponse{}, ErrUnavailable
	}
	if len(audioBytes) == 0 {
		return SpeakerProbeResponse{}, errors.New("empty audio")
	}
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	normMode := model.NormalizeSpeakerLockMode(mode)
	sid := strings.TrimSpace(sessionID)
	gb := false
	if len(guestBypass) > 0 {
		gb = guestBypass[0]
	}

	q := url.Values{}
	q.Set("sample_rate", strconv.Itoa(sampleRate))
	if sid != "" {
		q.Set("session_id", sid)
	}
	q.Set("mode", normMode)
	q.Set("allow_enroll", strconv.FormatBool(allowEnroll))
	q.Set("neural_vad", strconv.FormatBool(neuralVAD))
	q.Set("speaker_lock", strconv.FormatBool(speakerLock))
	q.Set("guest_bypass", strconv.FormatBool(gb))

	ct := "audio/pcm"
	if len(audioBytes) >= 12 && string(audioBytes[:4]) == "RIFF" && string(audioBytes[8:12]) == "WAVE" {
		ct = "audio/wav"
	} else if trimmed := strings.TrimSpace(contentType); trimmed != "" && !strings.HasPrefix(strings.ToLower(trimmed), "application/json") {
		ct = trimmed
	}

	endpoint := m.baseURL + "/speaker/probe?" + q.Encode()
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(audioBytes))
	if err != nil {
		return SpeakerProbeResponse{}, err
	}
	httpReq.Header.Set("Content-Type", ct)
	if sid != "" {
		httpReq.Header.Set("X-STT-Session-Id", sid)
	}
	httpReq.Header.Set("X-STT-Lock-Mode", normMode)
	httpReq.Header.Set("X-STT-Allow-Enroll", strconv.FormatBool(allowEnroll))
	httpReq.Header.Set("X-STT-Neural-Vad", strconv.FormatBool(neuralVAD))
	httpReq.Header.Set("X-STT-Speaker-Lock", strconv.FormatBool(speakerLock))
	httpReq.Header.Set("X-STT-Guest-Bypass", strconv.FormatBool(gb))
	m.applyAuth(httpReq)

	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		return SpeakerProbeResponse{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return SpeakerProbeResponse{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return SpeakerProbeResponse{}, fmt.Errorf("%w: speaker probe status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var out SpeakerProbeResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return SpeakerProbeResponse{}, err
	}
	return out, nil
}

// StreamSynthesizePCM streams raw 24kHz mono 16-bit LE PCM chunks from voice-engine
// POST /synthesize/stream?format=pcm directly to onChunk as soon as each chunk arrives.
func (m *Manager) StreamSynthesizePCM(
	ctx context.Context,
	req SynthesizeRequest,
	onChunk func(chunk []byte) error,
) (PCMStreamMeta, error) {
	return m.StreamSynthesizePCMWithMeta(ctx, req, nil, onChunk)
}

// StreamSynthesizePCMWithMeta streams raw PCM chunks and invokes onMeta once with the
// response's actual audio format headers immediately before the first audio chunk.
func (m *Manager) StreamSynthesizePCMWithMeta(
	ctx context.Context,
	req SynthesizeRequest,
	onMeta func(meta PCMStreamMeta),
	onChunk func(chunk []byte) error,
) (PCMStreamMeta, error) {
	if m.cfgStore != nil && !m.cfgStore.Get().TTSEnabled {
		return PCMStreamMeta{}, fmt.Errorf("%w: tts disabled", ErrUnavailable)
	}
	if req.Speed <= 0 {
		req.Speed = 1.0
	}
	m.beginUse()
	defer m.endUse(usageTTS)
	if err := m.ensureRunning(ctx); err != nil {
		return PCMStreamMeta{}, err
	}

	body, err := json.Marshal(req)
	if err != nil {
		return PCMStreamMeta{}, err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, m.baseURL+"/synthesize/stream?format=pcm", bytes.NewReader(body))
	if err != nil {
		return PCMStreamMeta{}, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	m.applyAuth(httpReq)

	client := m.streamClient
	if client == nil {
		client = m.httpClient
	}
	resp, err := client.Do(httpReq)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return PCMStreamMeta{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusUnauthorized {
			m.markSleeping()
		}
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return PCMStreamMeta{}, fmt.Errorf("%w: stream status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(errBody)))
	}

	meta := PCMStreamMeta{
		SampleRate: parseHeaderInt(resp.Header.Get("X-Audio-Sample-Rate"), 24000),
		Channels:   parseHeaderInt(resp.Header.Get("X-Audio-Channels"), 1),
		Bits:       parseHeaderInt(resp.Header.Get("X-Audio-Bits"), 16),
	}

	buf := make([]byte, 4096)
	var carry byte
	hasCarry := false
	metaSent := false
	bytesPerSample := meta.Bits / 8
	if bytesPerSample < 1 {
		bytesPerSample = 2
	}
	totalBytes := 0
	for {
		if ctx.Err() != nil {
			return meta, ctx.Err()
		}
		n, rErr := resp.Body.Read(buf)
		if n > 0 {
			var chunk []byte
			if hasCarry {
				chunk = make([]byte, 1+n)
				chunk[0] = carry
				copy(chunk[1:], buf[:n])
				hasCarry = false
			} else {
				chunk = make([]byte, n)
				copy(chunk, buf[:n])
			}
			// Preserve 16-bit PCM frame alignment across chunk boundaries.
			if bytesPerSample == 2 && len(chunk)%2 == 1 {
				carry = chunk[len(chunk)-1]
				hasCarry = true
				chunk = chunk[:len(chunk)-1]
			}
			if len(chunk) > 0 {
				if !metaSent {
					metaSent = true
					if onMeta != nil {
						onMeta(meta)
					}
				}
				totalBytes += len(chunk)
				if onChunk != nil {
					if cbErr := onChunk(chunk); cbErr != nil {
						return meta, cbErr
					}
				}
			}
		}
		if rErr == io.EOF {
			break
		}
		if rErr != nil {
			return meta, rErr
		}
	}
	if totalBytes == 0 {
		return meta, fmt.Errorf("%w: empty pcm stream", ErrUnavailable)
	}
	return meta, nil
}

// TurnDetect calls voice-engine POST /vad/turn_detect for semantic + prosodic end-of-turn detection.
// It never cold-spawns voice-engine so callers can immediately fall back to local heuristics if sleeping.
func (m *Manager) TurnDetect(ctx context.Context, audioPCM []byte, sampleRate int, partialText string, silenceMs ...int) (TurnDetectResponse, error) {
	if m.Status() != StatusReady {
		return TurnDetectResponse{}, ErrUnavailable
	}
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	reqSilenceMs := 0
	if len(silenceMs) > 0 && silenceMs[0] > 0 {
		reqSilenceMs = silenceMs[0]
	}

	var httpReq *http.Request
	var err error
	if len(audioPCM) > 0 {
		q := url.Values{}
		q.Set("sample_rate", strconv.Itoa(sampleRate))
		if strings.TrimSpace(partialText) != "" {
			q.Set("partial_text", strings.TrimSpace(partialText))
		}
		if reqSilenceMs > 0 {
			q.Set("silence_ms", strconv.Itoa(reqSilenceMs))
		}
		endpoint := m.baseURL + "/vad/turn_detect?" + q.Encode()
		httpReq, err = http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(audioPCM))
		if err != nil {
			return TurnDetectResponse{}, err
		}
		httpReq.Header.Set("Content-Type", "application/octet-stream")
	} else {
		bodyMap := map[string]any{
			"sample_rate":  sampleRate,
			"partial_text": strings.TrimSpace(partialText),
		}
		if reqSilenceMs > 0 {
			bodyMap["silence_ms"] = reqSilenceMs
		}
		payload, mErr := json.Marshal(bodyMap)
		if mErr != nil {
			return TurnDetectResponse{}, mErr
		}
		httpReq, err = http.NewRequestWithContext(ctx, http.MethodPost, m.baseURL+"/vad/turn_detect", bytes.NewReader(payload))
		if err != nil {
			return TurnDetectResponse{}, err
		}
		httpReq.Header.Set("Content-Type", "application/json")
	}

	m.applyAuth(httpReq)
	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		return TurnDetectResponse{}, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err != nil {
		return TurnDetectResponse{}, err
	}
	if resp.StatusCode != http.StatusOK {
		return TurnDetectResponse{}, fmt.Errorf("%w: turn_detect status %d: %s", ErrUnavailable, resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	var out TurnDetectResponse
	if err := json.Unmarshal(raw, &out); err != nil {
		return TurnDetectResponse{}, err
	}
	return out, nil
}

func parseHeaderInt(val string, fallback int) int {
	n, err := strconv.Atoi(strings.TrimSpace(val))
	if err != nil || n <= 0 {
		return fallback
	}
	return n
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
	defer m.endUse(usageTTS)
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
	m.applyAuth(httpReq)

	resp, err := m.httpClient.Do(httpReq)
	if err != nil {
		m.markSleepingIfUnhealthy()
		return nil, fmt.Errorf("%w: %v", ErrUnavailable, err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		if resp.StatusCode == http.StatusUnauthorized {
			m.markSleeping()
		}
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
	m.applyAuth(req)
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

// Cancel sends a best-effort POST /cancel (target:"tts") to voice-engine when running so any
// queued or in-flight TTS synthesis aborts immediately on barge-in or turn switch without killing STT.
// Use CancelTarget(ctx, "all") explicitly if both STT and TTS must be aborted.
func (m *Manager) Cancel(ctx context.Context) {
	m.CancelTarget(ctx, "tts")
}

// CancelTarget sends POST /cancel with {"target": "all" | "tts" | "stt"} to voice-engine.
func (m *Manager) CancelTarget(ctx context.Context, target string) {
	if m.Status() != StatusReady {
		return
	}
	t := strings.ToLower(strings.TrimSpace(target))
	switch t {
	case "all", "tts", "stt":
	default:
		t = "all"
	}
	cCtx, cancel := context.WithTimeout(ctx, 600*time.Millisecond)
	defer cancel()
	payload, _ := json.Marshal(map[string]string{"target": t})
	req, err := http.NewRequestWithContext(cCtx, http.MethodPost, m.baseURL+"/cancel", bytes.NewReader(payload))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	m.applyAuth(req)
	if resp, err := m.httpClient.Do(req); err == nil {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		resp.Body.Close()
	}
}

// Shutdown sends POST /shutdown to voice-engine and waits briefly for the subprocess to exit.
func (m *Manager) Shutdown(ctx context.Context) {
	m.mu.Lock()
	m.resetIdleStateLocked()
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
		m.applyAuth(req)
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

// StopProcess terminates the running voice-engine subprocess (and any orphan instance
// listening on baseURL) to free memory without changing config or deleting files.
func (m *Manager) StopProcess(ctx context.Context) {
	m.mu.Lock()
	wasActive := m.status != StatusSleeping || m.cmd != nil
	disableSpawn := m.disableSpawn
	m.mu.Unlock()

	if wasActive {
		m.Shutdown(ctx)
		return
	}

	// Best-effort cleanup of an externally started or orphaned voice-engine on baseURL.
	if !disableSpawn && m.checkHealth(ctx) {
		reqCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
		if req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, m.baseURL+"/shutdown", nil); err == nil {
			m.applyAuth(req)
			if resp, err := m.httpClient.Do(req); err == nil {
				_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
				resp.Body.Close()
			}
		}
	}
}

// Close shuts down the voice-engine and stops idle unload timers.
func (m *Manager) Close() {
	m.mu.Lock()
	if !m.closed {
		m.closed = true
		if m.closeCh != nil {
			close(m.closeCh)
		}
	}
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
	// Fast path: check if already healthy AND authorized with our token.
	ok, authMismatch, stalePID, _ := m.probeHealth(ctx)
	if ok {
		fallbackDur := m.ttsIdleDuration()
		m.mu.Lock()
		if m.closed {
			m.mu.Unlock()
			return ErrUnavailable
		}
		m.status = StatusReady
		if m.inFlight == 0 {
			m.rearmIdleTimerLocked(time.Now(), fallbackDur)
		}
		m.mu.Unlock()
		return nil
	}
	if authMismatch {
		m.mu.Lock()
		disableSpawn := m.disableSpawn
		m.status = StatusSleeping
		m.mu.Unlock()
		if disableSpawn {
			return fmt.Errorf("%w: voice-engine auth token mismatch (401)", ErrUnavailable)
		}
		m.terminateStaleWorker(ctx, stalePID)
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
	var spawnedCmd *exec.Cmd
	var spawnedExitCh chan struct{}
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
		// Align STT idle unload policy to 300s (matches voice-engine/stt.py default) to avoid
		// cold-reloading Qwen3-ASR mid-conversation; supports env override.
		sttIdleSec := 300
		if envSTT := strings.TrimSpace(os.Getenv("AGY_PET_STT_IDLE_UNLOAD_SEC")); envSTT != "" {
			if parsed, err := strconv.Atoi(envSTT); err == nil && parsed >= 30 {
				sttIdleSec = parsed
			}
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
		env := append([]string(nil), os.Environ()...)
		if m.authToken != "" {
			env = setEnv(env, "AGYPET_VOICE_TOKEN", m.authToken)
		}
		if useManaged && m.runtime != nil {
			env = setEnv(env, "AGY_PET_MODELS_DIR", m.runtime.ModelsDir())
			if strings.TrimSpace(os.Getenv("AGY_PET_VOICE_DATA_DIR")) == "" {
				env = setEnv(env, "AGY_PET_VOICE_DATA_DIR", m.runtime.VoiceDataDir())
			}
		}
		cmd.Env = env
		if err := cmd.Start(); err != nil {
			m.status = StatusSleeping
			m.mu.Unlock()
			return fmt.Errorf("%w: start voice-engine: %v", ErrUnavailable, err)
		}
		exitCh := make(chan struct{})
		m.cmd = cmd
		m.exitCh = exitCh
		m.status = StatusStarting
		spawnedCmd = cmd
		spawnedExitCh = exitCh

		// Single reaper goroutine owns cmd.Wait() so Shutdown never races on Wait().
		go func(c *exec.Cmd, done chan struct{}) {
			_ = c.Wait()
			close(done)
			m.mu.Lock()
			if m.cmd == c {
				m.resetIdleStateLocked()
				m.cmd = nil
				m.exitCh = nil
				m.status = StatusSleeping
			}
			m.mu.Unlock()
		}(cmd, exitCh)
	} else {
		spawnedCmd = m.cmd
		spawnedExitCh = m.exitCh
	}
	m.mu.Unlock()

	deadline := time.Now().Add(m.startTimeout)
	ticker := time.NewTicker(150 * time.Millisecond)
	defer ticker.Stop()

	for {
		if ok, authMismatch, _, _ := m.probeHealth(ctx); ok {
			fallbackDur := m.ttsIdleDuration()
			m.mu.Lock()
			if m.closed {
				m.mu.Unlock()
				return ErrUnavailable
			}
			m.status = StatusReady
			if m.inFlight == 0 {
				m.rearmIdleTimerLocked(time.Now(), fallbackDur)
			}
			m.mu.Unlock()
			return nil
		} else if authMismatch {
			m.abortStartingProcess(spawnedCmd, spawnedExitCh)
			return fmt.Errorf("%w: voice-engine auth token mismatch (401)", ErrUnavailable)
		}
		if spawnedExitCh != nil {
			select {
			case <-spawnedExitCh:
				return fmt.Errorf("%w: voice-engine exited during startup", ErrUnavailable)
			default:
			}
		}
		if time.Now().After(deadline) {
			m.abortStartingProcess(spawnedCmd, spawnedExitCh)
			return fmt.Errorf("%w: timed out waiting for voice-engine health", ErrUnavailable)
		}
		select {
		case <-ctx.Done():
			m.startStartupFinisher(spawnedCmd, spawnedExitCh, deadline)
			return ctx.Err()
		case <-m.closeCh:
			return ErrUnavailable
		case <-ticker.C:
		}
	}
}

func (m *Manager) abortStartingProcess(targetCmd *exec.Cmd, targetExitCh chan struct{}) {
	m.mu.Lock()
	if m.status != StatusStarting {
		m.mu.Unlock()
		return
	}
	if targetCmd != nil && m.cmd != nil && m.cmd != targetCmd {
		m.mu.Unlock()
		return
	}
	cmd := m.cmd
	exitCh := m.exitCh
	m.resetIdleStateLocked()
	m.cmd = nil
	m.exitCh = nil
	m.status = StatusSleeping
	m.mu.Unlock()

	if cmd != nil && cmd.Process != nil {
		terminateSubprocessGroup(cmd, exitCh)
	}
}

func (m *Manager) startStartupFinisher(targetCmd *exec.Cmd, targetExitCh chan struct{}, deadline time.Time) {
	m.mu.Lock()
	if m.closed || m.status != StatusStarting {
		m.mu.Unlock()
		return
	}
	if targetCmd != nil && m.cmd != targetCmd {
		m.mu.Unlock()
		return
	}
	if m.startupFinisherActive {
		m.mu.Unlock()
		return
	}
	m.startupFinisherActive = true
	closeCh := m.closeCh
	m.mu.Unlock()

	go func() {
		defer func() {
			m.mu.Lock()
			m.startupFinisherActive = false
			m.mu.Unlock()
		}()

		finisherDeadline := deadline
		if time.Until(finisherDeadline) <= 0 {
			finisherDeadline = time.Now().Add(2 * time.Second)
		}
		ticker := time.NewTicker(150 * time.Millisecond)
		defer ticker.Stop()

		for {
			m.mu.Lock()
			closed := m.closed
			stillStarting := m.status == StatusStarting && (targetCmd == nil || m.cmd == targetCmd)
			m.mu.Unlock()
			if closed || !stillStarting {
				return
			}
			if targetExitCh != nil {
				select {
				case <-targetExitCh:
					return
				default:
				}
			}
			if ok, authMismatch, _, _ := m.probeHealth(context.Background()); ok {
				fallbackDur := m.ttsIdleDuration()
				m.mu.Lock()
				if !m.closed && m.status == StatusStarting && (targetCmd == nil || m.cmd == targetCmd) {
					m.status = StatusReady
					if m.inFlight == 0 {
						m.rearmIdleTimerLocked(time.Now(), fallbackDur)
					}
				}
				m.mu.Unlock()
				return
			} else if authMismatch {
				m.abortStartingProcess(targetCmd, targetExitCh)
				return
			}
			if time.Now().After(finisherDeadline) {
				m.abortStartingProcess(targetCmd, targetExitCh)
				return
			}
			select {
			case <-closeCh:
				return
			case <-targetExitCh:
				return
			case <-ticker.C:
			}
		}
	}()
}

func (m *Manager) checkHealth(ctx context.Context) bool {
	ok, _, _, _ := m.probeHealth(ctx)
	return ok
}

func (m *Manager) probeHealth(ctx context.Context) (ok bool, authMismatch bool, pid int, authRequired bool) {
	if ctx == nil {
		ctx = context.Background()
	}
	hCtx, cancel := context.WithTimeout(ctx, 500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(hCtx, http.MethodGet, m.baseURL+"/health", nil)
	if err != nil {
		return false, false, 0, false
	}
	m.applyAuth(req)
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return false, false, 0, false
	}
	defer resp.Body.Close()
	if resp.StatusCode == http.StatusUnauthorized {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return false, true, 0, true
	}
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return false, false, 0, false
	}
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 32*1024))
	var payload struct {
		PID          int  `json:"pid"`
		AuthRequired bool `json:"authRequired"`
	}
	_ = json.Unmarshal(raw, &payload)
	if payload.AuthRequired && m.authToken != "" {
		aCtx, aCancel := context.WithTimeout(ctx, 400*time.Millisecond)
		defer aCancel()
		if aReq, err := http.NewRequestWithContext(aCtx, http.MethodGet, m.baseURL+"/auth/check", nil); err == nil {
			m.applyAuth(aReq)
			if aResp, err := m.httpClient.Do(aReq); err == nil {
				_, _ = io.Copy(io.Discard, io.LimitReader(aResp.Body, 4096))
				aResp.Body.Close()
				if aResp.StatusCode == http.StatusUnauthorized {
					return false, true, payload.PID, true
				}
			}
		}
	}
	return true, false, payload.PID, payload.AuthRequired
}

func (m *Manager) probeUnauthedHealthPID(ctx context.Context) int {
	if ctx == nil {
		ctx = context.Background()
	}
	hCtx, cancel := context.WithTimeout(ctx, 400*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(hCtx, http.MethodGet, m.baseURL+"/health", nil)
	if err != nil {
		return 0
	}
	resp, err := m.httpClient.Do(req)
	if err != nil {
		return 0
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return 0
	}
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 32*1024))
	var payload struct {
		PID int `json:"pid"`
	}
	_ = json.Unmarshal(raw, &payload)
	return payload.PID
}

func (m *Manager) terminateStaleWorker(ctx context.Context, knownPID int) {
	m.mu.Lock()
	cmd := m.cmd
	exitCh := m.exitCh
	m.cmd = nil
	m.exitCh = nil
	m.status = StatusSleeping
	m.mu.Unlock()

	if cmd != nil && cmd.Process != nil {
		terminateSubprocessGroup(cmd, exitCh)
	} else {
		pid := knownPID
		if pid <= 1 {
			pid = m.probeUnauthedHealthPID(ctx)
		}
		if pid > 1 && pid != os.Getpid() {
			terminateOrphanPID(pid)
		}
	}

	// Wait briefly for the stale worker to release its TCP port before respawning.
	deadline := time.Now().Add(1500 * time.Millisecond)
	for time.Now().Before(deadline) {
		if m.probeUnauthedHealthPID(ctx) == 0 {
			ok, authMismatch, _, _ := m.probeHealth(ctx)
			if !ok && !authMismatch {
				return
			}
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func (m *Manager) markSleeping() {
	m.mu.Lock()
	if m.status == StatusReady {
		m.status = StatusSleeping
	}
	m.mu.Unlock()
}

func (m *Manager) markSleepingIfUnhealthy() {
	if !m.checkHealth(context.Background()) {
		m.markSleeping()
	}
}

func (m *Manager) ttsIdleDuration() time.Duration {
	m.mu.Lock()
	override := m.ttsIdleOverride
	m.mu.Unlock()
	if override > 0 {
		return override
	}
	idleSec := 180
	if m.cfgStore != nil {
		idleSec = m.cfgStore.Get().TTSIdleUnloadSec
	}
	if idleSec < 1 {
		idleSec = 180
	}
	return time.Duration(idleSec) * time.Second
}

func (m *Manager) sttIdleDuration() time.Duration {
	m.mu.Lock()
	override := m.sttIdleOverride
	m.mu.Unlock()
	if override > 0 {
		return override
	}
	sttIdleSec := 300
	if envSTT := strings.TrimSpace(os.Getenv("AGY_PET_STT_IDLE_UNLOAD_SEC")); envSTT != "" {
		if parsed, err := strconv.Atoi(envSTT); err == nil && parsed >= 30 {
			sttIdleSec = parsed
		}
	}
	return time.Duration(sttIdleSec) * time.Second
}

func (m *Manager) resetIdleStateLocked() {
	if m.idleTimer != nil {
		m.idleTimer.Stop()
		m.idleTimer = nil
	}
	m.idleTimerGen++
	m.ttsActive = false
	m.sttActive = false
	m.ttsIdleDeadline = time.Time{}
	m.sttIdleDeadline = time.Time{}
	m.processIdleDeadline = time.Time{}
}

func (m *Manager) beginUse() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.inFlight++
	if m.idleTimer != nil {
		m.idleTimer.Stop()
		m.idleTimer = nil
	}
	m.idleTimerGen++
}

func (m *Manager) endUse(kind usageKind) {
	ttsDur := m.ttsIdleDuration()
	sttDur := m.sttIdleDuration()

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.inFlight > 0 {
		m.inFlight--
	}
	if m.closed || m.status != StatusReady {
		return
	}
	now := time.Now()
	switch kind {
	case usageSTT:
		m.sttActive = true
		m.sttIdleDeadline = now.Add(sttDur)
	default:
		m.ttsActive = true
		m.ttsIdleDeadline = now.Add(ttsDur)
	}
	m.processIdleDeadline = time.Time{}
	if m.inFlight == 0 {
		m.rearmIdleTimerLocked(now, ttsDur)
	}
}

// touchSTTIdleTimer extends only the STT/process idle deadline (sttIdleUnloadSec, default 300s)
// without extending ttsIdleDeadline, so TTS can still unload independently after ttsIdleUnloadSec.
func (m *Manager) touchSTTIdleTimer() {
	ttsDur := m.ttsIdleDuration()
	sttDur := m.sttIdleDuration()

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.status != StatusReady {
		return
	}
	now := time.Now()
	m.sttActive = true
	m.sttIdleDeadline = now.Add(sttDur)
	m.processIdleDeadline = time.Time{}
	if m.inFlight == 0 {
		m.rearmIdleTimerLocked(now, ttsDur)
	}
}

func (m *Manager) clearUsageIdle(kind usageKind) {
	fallbackDur := m.ttsIdleDuration()

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.status != StatusReady {
		return
	}
	now := time.Now()
	switch kind {
	case usageSTT:
		m.sttActive = false
		m.sttIdleDeadline = time.Time{}
	default:
		m.ttsActive = false
		m.ttsIdleDeadline = time.Time{}
	}
	if !m.ttsActive && !m.sttActive {
		m.processIdleDeadline = now.Add(fallbackDur)
	}
	if m.inFlight == 0 {
		m.rearmIdleTimerLocked(now, fallbackDur)
	}
}

func (m *Manager) rearmIdleTimerLocked(now time.Time, fallbackDur time.Duration) {
	if m.idleTimer != nil {
		m.idleTimer.Stop()
		m.idleTimer = nil
	}
	if m.closed || m.inFlight > 0 || m.status != StatusReady {
		return
	}

	var nextDeadline time.Time
	consider := func(t time.Time) {
		if t.IsZero() {
			return
		}
		if nextDeadline.IsZero() || t.Before(nextDeadline) {
			nextDeadline = t
		}
	}
	if m.ttsActive {
		consider(m.ttsIdleDeadline)
	}
	if m.sttActive {
		consider(m.sttIdleDeadline)
	}
	if nextDeadline.IsZero() {
		if m.processIdleDeadline.IsZero() {
			m.processIdleDeadline = now.Add(fallbackDur)
		}
		nextDeadline = m.processIdleDeadline
	}

	wait := nextDeadline.Sub(now)
	if wait < 0 {
		wait = 0
	}
	m.idleTimerGen++
	gen := m.idleTimerGen
	m.idleTimer = time.AfterFunc(wait, func() {
		m.onIdleTimerFired(gen)
	})
}

func (m *Manager) onIdleTimerFired(gen uint64) {
	fallbackDur := m.ttsIdleDuration()

	m.mu.Lock()
	if m.closed || m.idleTimerGen != gen || m.status != StatusReady || m.inFlight > 0 {
		m.mu.Unlock()
		return
	}

	now := time.Now()
	ttsAlive := m.ttsActive && !m.ttsIdleDeadline.IsZero() && now.Before(m.ttsIdleDeadline)
	sttAlive := m.sttActive && !m.sttIdleDeadline.IsZero() && now.Before(m.sttIdleDeadline)
	fallbackAlive := !m.processIdleDeadline.IsZero() && now.Before(m.processIdleDeadline)

	// Layer 1: TTS reached its idle timeout while STT is still keeping the subprocess alive.
	if m.ttsActive && !ttsAlive && sttAlive {
		m.ttsActive = false
		m.ttsIdleDeadline = time.Time{}
		m.rearmIdleTimerLocked(now, fallbackDur)
		m.mu.Unlock()
		_ = m.unloadModelEndpoint(context.Background(), "/tts/unload")
		return
	}

	// Symmetric case: STT reached its idle timeout while TTS is still keeping the subprocess alive.
	if m.sttActive && !sttAlive && ttsAlive {
		m.sttActive = false
		m.sttIdleDeadline = time.Time{}
		m.rearmIdleTimerLocked(now, fallbackDur)
		m.mu.Unlock()
		_ = m.unloadModelEndpoint(context.Background(), "/stt/unload")
		return
	}

	// Layer 2: All active model/process deadlines have elapsed -> shut down subprocess.
	if !ttsAlive && !sttAlive && !fallbackAlive {
		m.mu.Unlock()
		m.Shutdown(context.Background())
		return
	}

	m.rearmIdleTimerLocked(now, fallbackDur)
	m.mu.Unlock()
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
	m.idleTimerGen++
	gen := m.idleTimerGen
	m.idleTimer = time.AfterFunc(d, func() {
		m.mu.Lock()
		if m.closed || m.idleTimerGen != gen {
			m.mu.Unlock()
			return
		}
		m.mu.Unlock()
		m.Shutdown(context.Background())
	})
}
