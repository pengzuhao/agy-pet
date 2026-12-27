package voiceprovider

import (
	"context"
	"errors"
	"strings"
)

var (
	ErrCloudDisabled       = errors.New("cloud voice providers are disabled (enable cloudEnabled first)")
	ErrProviderDisabled    = errors.New("requested cloud voice provider is disabled")
	ErrProviderNotConfig   = errors.New("cloud voice provider is missing required API key or endpoint config")
	ErrUnsupportedProvider = errors.New("unsupported voice provider")
	ErrUnsupportedCap      = errors.New("provider does not support requested capability")
)

// STTRequest describes a speech-to-text transcription request routed through ProviderRegistry.
type STTRequest struct {
	Audio       []byte
	ContentType string
	SampleRate  int
	Language    string
	Hotwords    []string
	Backend     string
	PackID      string
	SessionID   string
	Source      string
	NeuralVAD        bool
	SpeakerLock      bool
	GuestBypass      bool
	GuestWakeEnabled bool
	GuestWakeWords   []string
	OverlapSep       bool
	LockMode         string
	AllowEnroll      *bool
}

// STTResult is the normalized transcription result across local and cloud providers.
type STTResult struct {
	OK                bool    `json:"ok"`
	Text              string  `json:"text"`
	RawText           string  `json:"raw_text,omitempty"`
	Backend           string  `json:"backend,omitempty"`
	Engine            string  `json:"engine,omitempty"`
	Provider          string  `json:"provider"`
	Language          string  `json:"language,omitempty"`
	DurationSec       float64 `json:"durationSec,omitempty"`
	DurationMs        int     `json:"duration_ms,omitempty"`
	TrimmedMs         int     `json:"trimmed_ms,omitempty"`
	LatencyMs         int     `json:"latencyMs,omitempty"`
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

// TTSRequest describes a text-to-speech synthesis request.
type TTSRequest struct {
	Text    string
	VoiceID string
	Emotion string
	Speed   float64
}

// TTSResult holds synthesized WAV audio bytes and provider metadata.
type TTSResult struct {
	WAV      []byte
	Provider string
	Degraded bool
}

// PCMStreamMeta describes streaming raw PCM audio format metadata.
type PCMStreamMeta struct {
	SampleRate int    `json:"sample_rate"`
	Channels   int    `json:"channels"`
	Bits       int    `json:"bits"`
	Provider   string `json:"provider"`
	Degraded   bool   `json:"degraded,omitempty"`
}

// STTProvider abstracts speech-to-text engines (local or cloud).
type STTProvider interface {
	ID() string
	Transcribe(ctx context.Context, req STTRequest) (STTResult, error)
}

// TTSProvider abstracts text-to-speech engines (local or cloud).
type TTSProvider interface {
	ID() string
	Synthesize(ctx context.Context, req TTSRequest) (TTSResult, error)
	StreamSynthesizePCM(ctx context.Context, req TTSRequest, onChunk func([]byte) error) (PCMStreamMeta, error)
}

// ProviderStatus is the sanitized public status view returned by GET /api/voice/providers.
// API keys are NEVER exposed in plain text; only has_key + api_key_mask are returned.
type ProviderStatus struct {
	ID           string   `json:"id"`
	Name         string   `json:"name"`
	Type         string   `json:"type"`         // "local" | "cloud"
	Capabilities []string `json:"capabilities"` // ["stt", "tts"] | ["stt"]
	Enabled      bool     `json:"enabled"`
	Configured   bool     `json:"configured"`
	ActiveSTT    bool     `json:"active_stt"`
	ActiveTTS    bool     `json:"active_tts"`
	HasKey       bool     `json:"has_key"`
	APIKeyMask   string   `json:"api_key_mask,omitempty"`
	BaseURL      string   `json:"base_url,omitempty"`
	AppID        string   `json:"app_id,omitempty"`
	Model        string   `json:"model,omitempty"`
	STTModel     string   `json:"stt_model,omitempty"`
	TTSModel     string   `json:"tts_model,omitempty"`
	VoiceID      string   `json:"voice_id,omitempty"`
}

// ProvidersOverview is returned by GET /api/voice/providers.
type ProvidersOverview struct {
	CloudEnabled    bool             `json:"cloud_enabled"`
	STTProvider     string           `json:"stt_provider"`
	TTSProvider     string           `json:"tts_provider"`
	FallbackToLocal bool             `json:"fallback_to_local"`
	Providers       []ProviderStatus `json:"providers"`
}

// TestResult is returned by POST /api/voice/providers/test.
type TestResult struct {
	OK         bool   `json:"ok"`
	Provider   string `json:"provider"`
	Capability string `json:"capability"`
	LatencyMs  int    `json:"latency_ms"`
	Message    string `json:"message,omitempty"`
	Error      string `json:"error,omitempty"`
}

// MaskAPIKey safely masks a secret API key for UI display without leaking its contents.
func MaskAPIKey(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	if len(s) <= 8 {
		return "****"
	}
	return s[:3] + "****" + s[len(s)-4:]
}
