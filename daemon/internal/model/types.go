package model

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/voice"
)

const Version = "0.2.1"

// PetState enumerates the 7 active pet states.
type PetState string

const (
	StateIdle     PetState = "idle"
	StateThinking PetState = "thinking"
	StateWorking  PetState = "working"
	StateSpeaking PetState = "speaking"
	StateHappy    PetState = "happy"
	StateError    PetState = "error"
	StateSleeping PetState = "sleeping"
)

// CanonicalPetStates enumerates all 7 active pet states in showcase display order.
var CanonicalPetStates = []PetState{
	StateIdle,
	StateThinking,
	StateWorking,
	StateSpeaking,
	StateHappy,
	StateError,
	StateSleeping,
}

// Emotion enumerates the 7 emotion tags defined in DESIGN.md 3.4.
type Emotion string

const (
	EmotionNeutral  Emotion = "neutral"
	EmotionHappy    Emotion = "happy"
	EmotionTsundere Emotion = "tsundere"
	EmotionJealous  Emotion = "jealous"
	EmotionShy      Emotion = "shy"
	EmotionWorried  Emotion = "worried"
	EmotionSleepy   Emotion = "sleepy"
)

// Cue enumerates short WAV sound cues (v2 semantic slots + v1 legacy aliases).
type Cue string

const (
	// Semantic v2 cues
	CuePet       Cue = "pet"
	CuePoke      Cue = "poke"
	CuePokeBurst Cue = "poke_burst"
	CueJealous   Cue = "jealous"
	CueHappy     Cue = "happy"
	CueAlert     Cue = "alert"
	CueError     Cue = "error"
	CueListen    Cue = "listen"

	// Legacy v1 aliases (transparently mapped in audio cache)
	CueHiss Cue = "hiss"
	CueHm   Cue = "hm"
	CueMeow Cue = "meow"
)

// ValidCues lists all supported cue names (both v2 semantic slots and v1 aliases).
var ValidCues = map[Cue]bool{
	CuePet:       true,
	CuePoke:      true,
	CuePokeBurst: true,
	CueJealous:   true,
	CueHiss:      true,
	CueHm:        true,
	CueMeow:      true,
	CueHappy:     true,
	CueAlert:     true,
	CueError:     true,
	CueListen:    true,
}

// CanonicalCue maps legacy v1 cue aliases to v2 semantic cue slots.
func CanonicalCue(c Cue) Cue {
	switch strings.ToLower(strings.TrimSpace(string(c))) {
	case "meow", "pet":
		return CuePet
	case "hm", "poke":
		return CuePoke
	case "poke_burst":
		return CuePokeBurst
	case "hiss", "jealous":
		return CueJealous
	case "happy":
		return CueHappy
	case "alert":
		return CueAlert
	case "error":
		return CueError
	case "listen":
		return CueListen
	default:
		return Cue(strings.ToLower(strings.TrimSpace(string(c))))
	}
}

// RuntimeMode controls the 3-tier resource preset (or derived custom mode).
const (
	RuntimeModeEco     = "eco"     // ultra-light: all 4 services off (MCP/hooks only)
	RuntimeModeMinimal = "minimal" // lightweight companion: pet window on; TTS/STT/Companion off
	RuntimeModeSuper   = "super"   // full voice & AI companion: all 4 services on
	RuntimeModeCustom  = "custom"  // auto-derived when individual toggles deviate from presets
)

// NormalizeRuntimeMode canonicalizes runtime mode strings and legacy aliases.
func NormalizeRuntimeMode(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case RuntimeModeEco:
		return RuntimeModeEco
	case RuntimeModeMinimal, "lite", "quiet_lite", "no-voice":
		return RuntimeModeMinimal
	case RuntimeModeSuper, "full", "pro", "":
		return RuntimeModeSuper
	case RuntimeModeCustom:
		return RuntimeModeCustom
	default:
		return strings.ToLower(strings.TrimSpace(raw))
	}
}

// ValidRuntimeMode reports whether mode is eco, minimal, super, or custom.
func ValidRuntimeMode(mode string) bool {
	switch mode {
	case RuntimeModeEco, RuntimeModeMinimal, RuntimeModeSuper, RuntimeModeCustom:
		return true
	default:
		return false
	}
}

// ApplyRuntimeModePreset applies the 4 service booleans for eco, minimal, or super.
func ApplyRuntimeModePreset(cfg *Config, mode string) {
	switch NormalizeRuntimeMode(mode) {
	case RuntimeModeEco:
		cfg.PetWindowEnabled = false
		cfg.TTSEnabled = false
		cfg.STTEnabled = false
		cfg.CompanionEnabled = false
	case RuntimeModeMinimal:
		cfg.PetWindowEnabled = true
		cfg.TTSEnabled = false
		cfg.STTEnabled = false
		cfg.CompanionEnabled = false
	case RuntimeModeSuper:
		cfg.PetWindowEnabled = true
		cfg.TTSEnabled = true
		cfg.STTEnabled = true
		cfg.CompanionEnabled = true
	}
}

// DeriveRuntimeMode derives eco | minimal | super | custom from the 4 service booleans.
func DeriveRuntimeMode(petWindow, ttsEnabled, sttEnabled, companionEnabled bool) string {
	switch {
	case !petWindow && !ttsEnabled && !sttEnabled && !companionEnabled:
		return RuntimeModeEco
	case petWindow && !ttsEnabled && !sttEnabled && !companionEnabled:
		return RuntimeModeMinimal
	case petWindow && ttsEnabled && sttEnabled && companionEnabled:
		return RuntimeModeSuper
	default:
		return RuntimeModeCustom
	}
}

// ChatterLevel controls autonomous idle thought/initiative frequency (decoupled from VoiceVerbosity).
const (
	ChatterQuiet  = "quiet"
	ChatterNormal = "normal"
	ChatterLively = "lively"
)

// ValidChatterLevel reports whether level is one of quiet | normal | lively.
func ValidChatterLevel(level string) bool {
	switch level {
	case ChatterQuiet, ChatterNormal, ChatterLively:
		return true
	default:
		return false
	}
}

// VoiceVerbosity controls conversational answer length / L0-L3 verbosity tier (decoupled from ChatterLevel).
const (
	VoiceVerbosityAuto     = "auto"      // dynamic L0-L3 selection based on question complexity
	VoiceVerbosityConcise  = "concise"   // prefer L0/L1 brief spoken answers
	VoiceVerbosityBalanced = "balanced"  // prefer L1/L2 structured spoken answers
	VoiceVerbosityTextOnly = "text_only" // silent text/detail card output without TTS speech
)

// ValidVoiceVerbosity reports whether verbosity is one of auto | concise | balanced | text_only.
func ValidVoiceVerbosity(v string) bool {
	switch v {
	case VoiceVerbosityAuto, VoiceVerbosityConcise, VoiceVerbosityBalanced, VoiceVerbosityTextOnly:
		return true
	default:
		return false
	}
}

// VoiceProviderID enumerates supported local and optional cloud voice providers.
const (
	VoiceProviderLocal            = "local"
	VoiceProviderVolcengine       = "volcengine"
	VoiceProviderDashScope        = "dashscope"
	VoiceProviderDeepgram         = "deepgram"
	VoiceProviderOpenAICompatible = "openai_compatible"
)

// ValidVoiceSTTProvider reports whether id is a valid STT provider identifier.
func ValidVoiceSTTProvider(id string) bool {
	switch id {
	case VoiceProviderLocal, VoiceProviderVolcengine, VoiceProviderDashScope, VoiceProviderDeepgram, VoiceProviderOpenAICompatible:
		return true
	default:
		return false
	}
}

// ValidVoiceTTSProvider reports whether id is a valid TTS provider identifier.
func ValidVoiceTTSProvider(id string) bool {
	switch id {
	case VoiceProviderLocal, VoiceProviderVolcengine, VoiceProviderDashScope, VoiceProviderOpenAICompatible:
		return true
	default:
		return false
	}
}

// VoiceProviderEndpointConfig configures one optional commercial/cloud voice provider.
type VoiceProviderEndpointConfig struct {
	Enabled  bool   `json:"enabled"`
	BaseURL  string `json:"baseUrl,omitempty"`
	APIKey   string `json:"apiKey,omitempty"`
	AppID    string `json:"appId,omitempty"`
	Model    string `json:"model,omitempty"`
	STTModel string `json:"sttModel,omitempty"`
	TTSModel string `json:"ttsModel,omitempty"`
	VoiceID  string `json:"voiceId,omitempty"`
}

// VoiceProviderEndpointPatch supports partial updates without accidentally wiping saved API keys.
type VoiceProviderEndpointPatch struct {
	Enabled  *bool   `json:"enabled,omitempty"`
	BaseURL  *string `json:"baseUrl,omitempty"`
	APIKey   *string `json:"apiKey,omitempty"`
	AppID    *string `json:"appId,omitempty"`
	Model    *string `json:"model,omitempty"`
	STTModel *string `json:"sttModel,omitempty"`
	TTSModel *string `json:"ttsModel,omitempty"`
	VoiceID  *string `json:"voiceId,omitempty"`
}

// VoiceProvidersConfig configures local-first STT/TTS routing and optional commercial cloud providers.
// CloudEnabled is strictly false by default so zero external requests are made unless opted in.
type VoiceProvidersConfig struct {
	CloudEnabled     bool                        `json:"cloudEnabled"`
	STTProvider      string                      `json:"sttProvider"`
	TTSProvider      string                      `json:"ttsProvider"`
	FallbackToLocal  bool                        `json:"fallbackToLocal"`
	Volcengine       VoiceProviderEndpointConfig `json:"volcengine"`
	DashScope        VoiceProviderEndpointConfig `json:"dashscope"`
	Deepgram         VoiceProviderEndpointConfig `json:"deepgram"`
	OpenAICompatible VoiceProviderEndpointConfig `json:"openaiCompatible"`
}

// VoiceProvidersPatch supports partial merge updates for VoiceProvidersConfig.
type VoiceProvidersPatch struct {
	CloudEnabled     *bool                       `json:"cloudEnabled,omitempty"`
	STTProvider      *string                     `json:"sttProvider,omitempty"`
	TTSProvider      *string                     `json:"ttsProvider,omitempty"`
	FallbackToLocal  *bool                       `json:"fallbackToLocal,omitempty"`
	Volcengine       *VoiceProviderEndpointPatch `json:"volcengine,omitempty"`
	DashScope        *VoiceProviderEndpointPatch `json:"dashscope,omitempty"`
	Deepgram         *VoiceProviderEndpointPatch `json:"deepgram,omitempty"`
	OpenAICompatible *VoiceProviderEndpointPatch `json:"openaiCompatible,omitempty"`
}

// DefaultVoiceProvidersConfig returns the strict local-only default provider configuration.
func DefaultVoiceProvidersConfig() VoiceProvidersConfig {
	return VoiceProvidersConfig{
		CloudEnabled:    false,
		STTProvider:     VoiceProviderLocal,
		TTSProvider:     VoiceProviderLocal,
		FallbackToLocal: true,
		Volcengine: VoiceProviderEndpointConfig{
			Enabled:  false,
			BaseURL:  "https://openspeech.bytedance.com",
			Model:    "volc.bigasr.auc_turbo",
			STTModel: "volc.bigasr.auc_turbo",
			TTSModel: "volcano_tts",
		},
		DashScope: VoiceProviderEndpointConfig{
			Enabled:  false,
			BaseURL:  "https://dashscope.aliyuncs.com/api/v1",
			Model:    "cosyvoice-v3.5-flash",
			STTModel: "paraformer-realtime-v2",
			TTSModel: "cosyvoice-v3.5-flash",
		},
		Deepgram: VoiceProviderEndpointConfig{
			Enabled:  false,
			BaseURL:  "https://api.deepgram.com/v1",
			Model:    "nova-3",
			STTModel: "nova-3",
		},
		OpenAICompatible: VoiceProviderEndpointConfig{
			Enabled:  false,
			BaseURL:  "https://api.openai.com/v1",
			Model:    "gpt-4o-mini-transcribe",
			STTModel: "gpt-4o-mini-transcribe",
			TTSModel: "gpt-4o-mini-tts",
		},
	}
}

// DirectLLMConfig optionally enables a direct OpenAI-compatible streaming chat channel
// with immediate context cancellation support (disabled by default; defaults to local agy CLI).
type DirectLLMConfig struct {
	Enabled bool   `json:"enabled"`
	BaseURL string `json:"baseUrl,omitempty"`
	APIKey  string `json:"apiKey,omitempty"`
	Model   string `json:"model,omitempty"`
}

// DirectLLMPatch supports partial updates for DirectLLMConfig.
type DirectLLMPatch struct {
	Enabled *bool   `json:"enabled,omitempty"`
	BaseURL *string `json:"baseUrl,omitempty"`
	APIKey  *string `json:"apiKey,omitempty"`
	Model   *string `json:"model,omitempty"`
}

// CompanionModelOption describes one selectable chat brain model for CompanionBrain.
type CompanionModelOption struct {
	ID          string `json:"id"`
	Label       string `json:"label"`
	Recommended bool   `json:"recommended,omitempty"`
}

// CompanionModelsResponse is returned by GET /api/companion/models.
type CompanionModelsResponse struct {
	OK             bool                   `json:"ok"`
	CurrentModel   string                 `json:"currentModel"`
	EffectiveModel string                 `json:"effectiveModel"`
	Source         string                 `json:"source"` // "cli" | "cache" | "fallback"
	Models         []CompanionModelOption `json:"models"`
}

// RealtimeVoiceProvider constants reserve the clean extension hook for future native realtime voice models
// (e.g. Gemini Live / OpenAI Realtime API). Default is "none".
const (
	RealtimeVoiceProviderNone = "none"
)

// NormalizeRealtimeVoiceProvider canonicalizes realtimeVoiceProvider, defaulting empty to "none".
func NormalizeRealtimeVoiceProvider(raw string) string {
	v := strings.ToLower(strings.TrimSpace(raw))
	if v == "" {
		return RealtimeVoiceProviderNone
	}
	return v
}

// RealtimeVoiceSessionRequest is accepted by POST /api/voice/realtime/session.
type RealtimeVoiceSessionRequest struct {
	Provider string `json:"provider,omitempty"`
	VoiceID  string `json:"voiceId,omitempty"`
	Model    string `json:"model,omitempty"`
}

// RealtimeVoiceSessionResponse is returned by POST /api/voice/realtime/session.
type RealtimeVoiceSessionResponse struct {
	OK       bool   `json:"ok"`
	Status   string `json:"status"` // "not_configured" | "ready"
	Provider string `json:"provider,omitempty"`
	Message  string `json:"message,omitempty"`
}

// TaskReportMode controls how completed AGY tasks are announced.
const (
	TaskReportDispatched = "dispatched"  // voice TTS only for voice-dispatched tasks; concise silent bubble for normal IDE tasks
	TaskReportAll        = "all"         // voice TTS for all completed tasks
	TaskReportBubbleOnly = "bubble_only" // silent text bubble only for all completed tasks
	TaskReportOff        = "off"         // disable task completion bubbles & TTS
)

// ValidTaskReportMode reports whether mode is one of the 4 supported task report modes.
func ValidTaskReportMode(mode string) bool {
	switch mode {
	case TaskReportDispatched, TaskReportAll, TaskReportBubbleOnly, TaskReportOff:
		return true
	default:
		return false
	}
}

// STTBackend enumerates supported speech-to-text backends.
const (
	STTBackendQwen3ASR   = "qwen3_asr"  // local MLX Qwen3-ASR-0.6B-8bit refinement + Apple partial preview
	STTBackendSenseVoice = "sensevoice" // ultra-light local SenseVoiceSmall refinement + Apple partial preview
	STTBackendApple      = "apple"      // macOS SFSpeechRecognizer only
)

// ValidSTTBackend reports whether backend is one of qwen3_asr | sensevoice | apple.
func ValidSTTBackend(backend string) bool {
	switch backend {
	case STTBackendQwen3ASR, STTBackendSenseVoice, STTBackendApple:
		return true
	default:
		return false
	}
}

// DefaultSTTHotwords returns the SSOT bilingual developer vocabulary for ASR biasing.
func DefaultSTTHotwords() []string {
	return voice.DefaultHotwords()
}

// PackIdleMotionConfig controls idle motion playback for a single character pack.
type PackIdleMotionConfig struct {
	Mode  string   `json:"mode"`            // "default" | "pinned" | "carousel"
	Pin   string   `json:"pin,omitempty"`   // motion id when Mode == "pinned"
	Clips []string `json:"clips,omitempty"` // selected motion ids when Mode == "carousel"
}

// PackMotionPolicy controls per-state cycle order, pace, and reuse for a character pack.
type PackMotionPolicy struct {
	IdleOrder      string `json:"idleOrder,omitempty"`      // "seq" | "srswor" | "srswr" (default: "srswor")
	IdlePace       string `json:"idlePace,omitempty"`       // "once" | "relaxed" (default: "once")
	WorkOrder      string `json:"workOrder,omitempty"`      // "seq" | "srswor" | "srswr" (default: "srswor")
	WorkPace       string `json:"workPace,omitempty"`       // "once" | "relaxed" (default: "once")
	BusyOrder      string `json:"busyOrder,omitempty"`      // "seq" | "srswor" | "srswr" (default: "srswor")
	BusyPace       string `json:"busyPace,omitempty"`       // "once" | "relaxed" (default: "once")
	BusyFollowWork bool   `json:"busyFollowWork,omitempty"` // reuse working clips/order/pace when busy
}

// Config is the persisted user configuration defined in DESIGN.md 4.2.
type Config struct {
	PackID                        string                          `json:"packId"`
	RuntimeMode                   string                          `json:"runtimeMode"` // eco | minimal | super | custom
	PetWindowEnabled              bool                            `json:"petWindowEnabled"`
	PackIdleMotions               map[string]PackIdleMotionConfig `json:"packIdleMotions,omitempty"`
	PackWorkMotions               map[string][]string             `json:"packWorkMotions,omitempty"`
	PackBusyMotions               map[string][]string             `json:"packBusyMotions,omitempty"`
	PackMotionPolicies            map[string]PackMotionPolicy     `json:"packMotionPolicies,omitempty"`
	PackClipSpeeds                map[string]map[string]float64   `json:"packClipSpeeds,omitempty"`
	PackSignatureClips            map[string][]string             `json:"packSignatureClips,omitempty"`
	Scale                         float64                         `json:"scale"`
	BubbleScale                   float64                         `json:"bubbleScale"`
	BubbleScaleLinked             bool                            `json:"bubbleScaleLinked"`
	BubbleScaleRatio              float64                         `json:"bubbleScaleRatio"`
	PersonaID                     string                          `json:"personaId"`
	VoiceID                       string                          `json:"voiceId"`
	UserNickname                  string                          `json:"userNickname"`
	ChatterLevel                  string                          `json:"chatterLevel"`
	VoiceVerbosity                string                          `json:"voiceVerbosity"`
	VoiceProviders        VoiceProvidersConfig            `json:"voiceProviders"`
	RealtimeVoiceProvider string                          `json:"realtimeVoiceProvider"`
	DirectLLM             DirectLLMConfig                 `json:"directLlm,omitempty"`
	AutoMatchPackPersona  bool                            `json:"autoMatchPackPersona"`
	TTSEnabled            bool                            `json:"ttsEnabled"`
	STTEnabled            bool                            `json:"sttEnabled"`
	CompanionEnabled      bool                            `json:"companionEnabled"`
	CompanionModel        string                          `json:"companionModel"`
	TTSIdleUnloadSec      int                             `json:"ttsIdleUnloadSec"`
	STTBackend            string                          `json:"sttBackend"`
	STTHotwords           []string                        `json:"sttHotwords"`
	STTSilenceTimeoutSec  float64                         `json:"sttSilenceTimeoutSec"`
	STTFinalizeTimeoutSec float64                         `json:"sttFinalizeTimeoutSec"`
	TaskReportMode        string                          `json:"taskReportMode"`
	AntiScreenshare       bool                            `json:"antiScreenshare"`
	SceneBackground       bool                            `json:"sceneBackground"`
	AutonomousLife        bool                            `json:"autonomousLife"`
	PatrolEnabled         bool                            `json:"patrolEnabled"`
	TopPillMode           string                          `json:"topPillMode"`              // abnormal | hover | hidden
	ManualMood            string                          `json:"manualMood"`               // "" (auto) | off | coding | focus | debug | ai_sprint | dnd | eating | coffee | music | boba | late_night | happy | need_pet | busy_grump | sleepy
	BubblePosition        string                          `json:"bubblePosition"`           // smart_vertical | top | bottom | smart_side
	FxLevel               string                          `json:"fxLevel"`                  // minimal | ambient | off
	MotionSpeed           string                          `json:"motionSpeed"`              // calm | lively | fast
	PreferredAgent        string                          `json:"preferredAgent,omitempty"` // auto | agy | claude | codex | cursor | workbuddy | dsh | generic
	HideOnFullscreenApps  []string                        `json:"hideOnFullscreenApps"`
}

// ConfigPatch represents a partial merge update for POST /api/config.
type ConfigPatch struct {
	PackID                *string                          `json:"packId,omitempty"`
	RuntimeMode           *string                          `json:"runtimeMode,omitempty"`
	PetWindowEnabled      *bool                            `json:"petWindowEnabled,omitempty"`
	PackIdleMotions       *map[string]PackIdleMotionConfig `json:"packIdleMotions,omitempty"`
	PackWorkMotions       *map[string][]string             `json:"packWorkMotions,omitempty"`
	PackBusyMotions       *map[string][]string             `json:"packBusyMotions,omitempty"`
	PackMotionPolicies    *map[string]PackMotionPolicy     `json:"packMotionPolicies,omitempty"`
	PackClipSpeeds        *map[string]map[string]float64   `json:"packClipSpeeds,omitempty"`
	PackSignatureClips    *map[string][]string             `json:"packSignatureClips,omitempty"`
	Scale                 *float64                         `json:"scale,omitempty"`
	BubbleScale           *float64                         `json:"bubbleScale,omitempty"`
	BubbleScaleLinked     *bool                            `json:"bubbleScaleLinked,omitempty"`
	BubbleScaleRatio      *float64                         `json:"bubbleScaleRatio,omitempty"`
	PersonaID             *string                          `json:"personaId,omitempty"`
	VoiceID               *string                          `json:"voiceId,omitempty"`
	UserNickname          *string                          `json:"userNickname,omitempty"`
	ChatterLevel          *string                          `json:"chatterLevel,omitempty"`
	VoiceVerbosity        *string                          `json:"voiceVerbosity,omitempty"`
	VoiceProviders        *VoiceProvidersPatch             `json:"voiceProviders,omitempty"`
	RealtimeVoiceProvider *string                          `json:"realtimeVoiceProvider,omitempty"`
	DirectLLM             *DirectLLMPatch                  `json:"directLlm,omitempty"`
	AutoMatchPackPersona  *bool                            `json:"autoMatchPackPersona,omitempty"`
	TTSEnabled            *bool                            `json:"ttsEnabled,omitempty"`
	STTEnabled            *bool                            `json:"sttEnabled,omitempty"`
	CompanionEnabled      *bool                            `json:"companionEnabled,omitempty"`
	CompanionModel        *string                          `json:"companionModel,omitempty"`
	TTSIdleUnloadSec      *int                             `json:"ttsIdleUnloadSec,omitempty"`
	STTBackend            *string                          `json:"sttBackend,omitempty"`
	STTHotwords           *[]string                        `json:"sttHotwords,omitempty"`
	STTSilenceTimeoutSec  *float64                         `json:"sttSilenceTimeoutSec,omitempty"`
	STTFinalizeTimeoutSec *float64                         `json:"sttFinalizeTimeoutSec,omitempty"`
	TaskReportMode        *string                          `json:"taskReportMode,omitempty"`
	AntiScreenshare       *bool                            `json:"antiScreenshare,omitempty"`
	SceneBackground       *bool                            `json:"sceneBackground,omitempty"`
	AutonomousLife        *bool                            `json:"autonomousLife,omitempty"`
	PatrolEnabled         *bool                            `json:"patrolEnabled,omitempty"`
	TopPillMode           *string                          `json:"topPillMode,omitempty"`
	ManualMood            *string                          `json:"manualMood,omitempty"`
	BubblePosition        *string                          `json:"bubblePosition,omitempty"`
	FxLevel               *string                          `json:"fxLevel,omitempty"`
	MotionSpeed           *string                          `json:"motionSpeed,omitempty"`
	PreferredAgent        *string                          `json:"preferredAgent,omitempty"`
	HideOnFullscreenApps  *[]string                        `json:"hideOnFullscreenApps,omitempty"`
}

// DefaultConfig returns the default configuration with built-in gemini-chan 3D VRM pack.
func DefaultConfig() Config {
	return Config{
		PackID:                "gemini-chan",
		RuntimeMode:           RuntimeModeSuper,
		PetWindowEnabled:      true,
		Scale:                 1.0,
		BubbleScale:           1.0,
		BubbleScaleLinked:     true,
		BubbleScaleRatio:      1.0,
		PersonaID:             "tsundere_cat",
		VoiceID:               "neko_sweet",
		UserNickname:          "",
		ChatterLevel:          ChatterNormal,
		VoiceVerbosity:        VoiceVerbosityAuto,
		VoiceProviders:        DefaultVoiceProvidersConfig(),
		RealtimeVoiceProvider: RealtimeVoiceProviderNone,
		AutoMatchPackPersona:  true,
		TTSEnabled:            true,
		STTEnabled:            true,
		CompanionEnabled:      true,
		CompanionModel:        "",
		TTSIdleUnloadSec:      180,
		STTBackend:            STTBackendQwen3ASR,
		STTHotwords:           DefaultSTTHotwords(),
		STTSilenceTimeoutSec:  2.8,
		STTFinalizeTimeoutSec: 1.2,
		TaskReportMode:        TaskReportDispatched,
		AntiScreenshare:       true,
		SceneBackground:       false,
		AutonomousLife:        true,
		PatrolEnabled:         true,
		TopPillMode:           "abnormal",
		ManualMood:            "",
		BubblePosition:        "smart_vertical",
		FxLevel:               "minimal",
		MotionSpeed:           "lively",
		PreferredAgent:        "auto",
		HideOnFullscreenApps: []string{
			"com.apple.iWork.Keynote",
			"com.colliderli.iina",
			"org.videolan.vlc",
		},
	}
}

// BubbleSource identifies the originating workspace/session/agent for a bubble or speech chunk.
type BubbleSource struct {
	ProjectName    string `json:"projectName,omitempty"`
	SessionTitle   string `json:"sessionTitle,omitempty"`
	AgentName      string `json:"agentName,omitempty"`
	ConversationID string `json:"conversationId,omitempty"`
}

// Bubble represents the current pet speech/status bubble.
type Bubble struct {
	ID             string   `json:"id"`
	Text           string   `json:"text"`
	Emotion        Emotion  `json:"emotion"`
	TTLMs          int      `json:"ttlMs"`
	Kind           string   `json:"kind"` // status | chat | error | interact | report | speech_sync
	Category       string   `json:"category,omitempty"`
	Actions        []string `json:"actions,omitempty"`
	ProjectName    string   `json:"projectName,omitempty"`
	SessionTitle   string   `json:"sessionTitle,omitempty"`
	AgentName      string   `json:"agentName,omitempty"`
	ConversationID string   `json:"conversationId,omitempty"`
}

// AudioPlayEvent is broadcast via SSE to play synthesized TTS or a short cue WAV.
type AudioPlayEvent struct {
	ID             string  `json:"id"`
	Gen            int64   `json:"gen,omitempty"`
	URL            string  `json:"url"`
	Cue            string  `json:"cue"`
	Text           string  `json:"text"`
	Emotion        Emotion `json:"emotion"`
	Kind           string  `json:"kind,omitempty"`
	Interrupt      bool    `json:"interrupt"`
	ProjectName    string  `json:"projectName,omitempty"`
	SessionTitle   string  `json:"sessionTitle,omitempty"`
	AgentName      string  `json:"agentName,omitempty"`
	ConversationID string  `json:"conversationId,omitempty"`
}

// AudioStopEvent is broadcast via SSE to halt playback immediately.
type AudioStopEvent struct {
	EventID string `json:"eventId,omitempty"`
	Gen     uint64 `json:"gen,omitempty"`
	Reason  string `json:"reason"`
}

// VoiceTurnDoneEvent is broadcast via SSE and WS when a companion voice turn finishes.
type VoiceTurnDoneEvent struct {
	EventID  string `json:"eventId,omitempty"`
	Gen      uint64 `json:"gen"`
	HasAudio bool   `json:"hasAudio"`
	Route    string `json:"route"`
	Level    string `json:"level,omitempty"`
	Degraded bool   `json:"degraded,omitempty"`
}

// VisionCardAnnotation describes one normalized [ymin, xmin, ymax, xmax] (0..1000) overlay
// drawn directly on top of the original captured worksheet/photo image.
type VisionCardAnnotation struct {
	ID              string  `json:"id"`
	Kind            string  `json:"kind"` // answer | correct | wrong | unclear | note
	Text            string  `json:"text"`
	Box2D           [4]int  `json:"box2d"`
	CorrectionBox2D *[4]int `json:"correctionBox2d,omitempty"`
	Note            string  `json:"note,omitempty"`
}

// VoiceDetailCardEvent is broadcast via SSE ("voice_detail_card") and WS ("detail_card")
// for L3 / text_only dual-track replies so the UI displays full Markdown or an annotated original image.
type VoiceDetailCardEvent struct {
	ID           string                 `json:"id"`
	Gen          uint64                 `json:"gen"`
	Level        string                 `json:"level"`
	Title        string                 `json:"title"`
	VoiceSummary string                 `json:"voice_summary"`
	MarkdownBody string                 `json:"markdown_body"`
	RenderMode   string                 `json:"render_mode,omitempty"`
	Annotations  []VisionCardAnnotation `json:"annotations,omitempty"`
	Timestamp    string                 `json:"timestamp"`
}

// CaptureRequestEvent is broadcast via SSE ("capture_request") when the companion
// needs the native app to capture a camera frame, capture a screen/window, or show a confirmation bar.
type CaptureRequestEvent struct {
	EventID      string `json:"eventId"`
	Gen          uint64 `json:"gen"`
	Mode         string `json:"mode"`                 // camera | screen | ask
	TargetHint   string `json:"targetHint,omitempty"` // active_window | focused_screen | ambiguous
	FramingTip   string `json:"framingTip,omitempty"`
	OriginalText string `json:"originalText,omitempty"`
	ExpiresInMs  int    `json:"expiresInMs"`
}

// CaptureCancelEvent is broadcast via SSE ("capture_cancel") to tear down any active
// capture overlay/camera session immediately on barge-in, timeout, stop, or shutdown.
type CaptureCancelEvent struct {
	EventID string `json:"eventId"`
	Gen     uint64 `json:"gen"`
	Reason  string `json:"reason"` // barge_in | timeout | stop | shutdown
}

// QuotaItem represents one quota bucket.
type QuotaItem struct {
	Group          string `json:"group,omitempty"`
	Label          string `json:"label"`
	Percent        int    `json:"percent"`
	ResetAt        string `json:"resetAt"`
	ResetTimestamp string `json:"resetTimestamp,omitempty"`
	ResetIn        string `json:"resetIn,omitempty"`
}

// QuotaInfo holds account quota status from `agy usage --json`.
type QuotaInfo struct {
	UpdatedAt string      `json:"updatedAt"`
	Summary   string      `json:"summary"`
	Items     []QuotaItem `json:"items"`
}

// CompletedTask records a finished agent task kept visible until read/acknowledged.
type CompletedTask struct {
	ConversationID string    `json:"conversationId"`
	AgentID        string    `json:"agentId,omitempty"`
	AgentName      string    `json:"agentName,omitempty"`
	Summary        string    `json:"summary"`
	Status         string    `json:"status"` // done | error
	CompletedAt    time.Time `json:"completedAt"`
	DurationSec    int       `json:"durationSec,omitempty"`
	IsSubagent     bool      `json:"isSubagent,omitempty"`
}

// ActiveSession tracks an active AI agent conversation reported via hooks or webhooks.
type ActiveSession struct {
	ConversationID string    `json:"conversationId"`
	AgentID        string    `json:"agentId,omitempty"`
	AgentName      string    `json:"agentName,omitempty"`
	ModelName      string    `json:"modelName,omitempty"`
	Cwd            string    `json:"cwd,omitempty"`
	LastTool       string    `json:"lastTool,omitempty"`
	LastUserInput  string    `json:"lastUserInput,omitempty"`
	Status         string    `json:"status"` // thinking | working
	StartedAt      time.Time `json:"startedAt"`
	UpdatedAt      time.Time `json:"updatedAt"`
}

// StateSnapshot is returned by GET /api/state and pushed on SSE "state" events.
type StateSnapshot struct {
	State          PetState        `json:"state"`
	Bubble         *Bubble         `json:"bubble"`
	Quota          *QuotaInfo      `json:"quota"`
	ActiveSessions []ActiveSession `json:"activeSessions"`
	CompletedTasks []CompletedTask `json:"completedTasks"`
	Config         Config          `json:"config"`
	MoodScore      int             `json:"moodScore"`
	ShowcaseActive bool            `json:"showcaseActive,omitempty"`
	ShowcaseStep   int             `json:"showcaseStep,omitempty"`
	ShowcaseTotal  int             `json:"showcaseTotal,omitempty"`
}

// HealthResponse is returned by GET /api/health.
type HealthResponse struct {
	OK                    bool   `json:"ok"`
	Version               string `json:"version"`
	PID                   int    `json:"pid,omitempty"`
	ParentPID             int    `json:"parentPid,omitempty"`
	ExePath               string `json:"exePath,omitempty"`
	LSConnected           bool   `json:"lsConnected"`
	TTSStatus             string `json:"ttsStatus"`                 // disabled | sleeping | starting | ready
	STTStatus             string `json:"sttStatus,omitempty"`       // disabled | sleeping | ready
	CompanionStatus       string `json:"companionStatus,omitempty"` // disabled | sleeping | running
	RuntimeMode           string `json:"runtimeMode"`               // eco | minimal | super | custom
	PetWindowEnabled      bool   `json:"petWindowEnabled"`
	RealtimeVoiceProvider string `json:"realtimeVoiceProvider,omitempty"` // "none" or future provider id
}

// VoicePreset describes one built-in or user-imported voice preset.
type VoicePreset struct {
	ID             string  `json:"id"`
	Name           string  `json:"name"`
	Tagline        string  `json:"tagline,omitempty"`
	Archetype      string  `json:"archetype,omitempty"` // moe | genki | ojou
	Description    string  `json:"description"`
	DefaultEmotion Emotion `json:"defaultEmotion"`
	Speed          float64 `json:"speed"`
	SampleText     string  `json:"sampleText"`
	CacheVersion   string  `json:"cacheVersion,omitempty"`
	IsCustom       bool    `json:"isCustom,omitempty"`
	RefAudio       string  `json:"refAudio,omitempty"`
	RefText        string  `json:"refText,omitempty"`
}

// PackStateAsset describes one state entry in pack.json.
// Supports string ("sprites/idle.png"), single-frame object ({"file", "blink", "motion"}),
// and multi-frame Shimeji sequences ({"frames": [...], "fps": 7, "mode": "lipsync"}).
type PackStateAsset struct {
	Asset  string   `json:"asset,omitempty"`
	File   string   `json:"file,omitempty"`
	Frames []string `json:"frames,omitempty"`
	FPS    float64  `json:"fps,omitempty"`
	Blink  string   `json:"blink,omitempty"`
	Mode   string   `json:"mode,omitempty"`
	Type   string   `json:"type,omitempty"`
	Motion string   `json:"motion,omitempty"`
}

func inferAssetType(rel string) string {
	switch strings.ToLower(filepath.Ext(rel)) {
	case ".mov", ".webm", ".mp4":
		return "video"
	default:
		if rel != "" {
			return "image"
		}
		return ""
	}
}

// UnmarshalJSON decodes either a shorthand asset string or a structured single/multi-frame state object.
func (p *PackStateAsset) UnmarshalJSON(data []byte) error {
	trimmed := bytes.TrimSpace(data)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	if trimmed[0] == '"' {
		var s string
		if err := json.Unmarshal(trimmed, &s); err != nil {
			return err
		}
		p.Asset = s
		p.File = s
		p.Type = inferAssetType(s)
		return nil
	}
	type rawStateAsset struct {
		Asset  string   `json:"asset"`
		File   string   `json:"file"`
		Frames []string `json:"frames"`
		FPS    float64  `json:"fps"`
		Blink  string   `json:"blink"`
		Mode   string   `json:"mode"`
		Type   string   `json:"type"`
		Motion string   `json:"motion"`
	}
	var raw rawStateAsset
	if err := json.Unmarshal(trimmed, &raw); err != nil {
		return err
	}
	p.Asset = raw.Asset
	p.File = raw.File
	p.Frames = raw.Frames
	p.FPS = raw.FPS
	p.Blink = raw.Blink
	p.Mode = raw.Mode
	if p.Asset == "" && p.File != "" {
		p.Asset = p.File
	}
	if p.Asset == "" && len(p.Frames) > 0 {
		p.Asset = p.Frames[0]
	}
	if p.File == "" && p.Asset != "" {
		p.File = p.Asset
	}
	p.Type = raw.Type
	if p.Type == "" {
		p.Type = inferAssetType(p.Asset)
	}
	p.Motion = raw.Motion
	return nil
}

// PackBaseSize describes the base logical size of a pack.
type PackBaseSize struct {
	Width  int `json:"width"`
	Height int `json:"height"`
}

// PackAnchor describes bubble offset anchor.
type PackAnchor struct {
	BubbleOffsetY int `json:"bubbleOffsetY"`
}

// PackIdleThought describes one autonomous micro-thought bubble & transparent prop cue.
type PackIdleThought struct {
	Icon string `json:"icon,omitempty"`
	Text string `json:"text"`
	Prop string `json:"prop,omitempty"` // steam | ramen | boba | music | stars | coffee | book | zzz
}

// PackFraming configures 3D/Live2D camera framing and placement in contract v3.
type PackFraming struct {
	Scale   float64 `json:"scale,omitempty"`
	OffsetY float64 `json:"offsetY"`
	CameraZ float64 `json:"cameraZ,omitempty"`
	LookAtY float64 `json:"lookAtY,omitempty"`
	FOV     float64 `json:"fov,omitempty"`
}

// PackCustomization configures v3 3D proportions, material tints, 3D bone accessories, and lighting.
type PackCustomization struct {
	ProportionPreset string   `json:"proportionPreset,omitempty"` // chibi | moe | standard | tall_queen
	HairTint         string   `json:"hairTint,omitempty"`
	EyeLeftTint      string   `json:"eyeLeftTint,omitempty"`
	EyeRightTint     string   `json:"eyeRightTint,omitempty"`
	Accessories      []string `json:"accessories"`
	LightingPreset   string   `json:"lightingPreset,omitempty"` // soft_pastel | warm_anime | cool_cel
}

// PackMotionItem describes one selectable/previewable animation clip in pack.json.
type PackMotionItem struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Emoji    string `json:"emoji,omitempty"`
	Category string `json:"category,omitempty"` // core | daily | emote | signature
	MemeLine string `json:"memeLine,omitempty"`
}

// PackManifest matches contract v3/v4 pack.json schema with 4-layer persona identity + VRM / Live2D / sprite support.
type PackManifest struct {
	ID                   string                     `json:"id"`
	Name                 string                     `json:"name"`
	SelfName             string                     `json:"selfName,omitempty"`
	CharacterBio         string                     `json:"characterBio,omitempty"`
	Engine               string                     `json:"engine,omitempty"`    // video | vrm | live2d | sprite
	Archetype            string                     `json:"archetype,omitempty"` // ojou | moe | genki
	RecommendedPersonaID string                     `json:"recommendedPersonaId,omitempty"`
	RecommendedVoiceID   string                     `json:"recommendedVoiceId,omitempty"`
	IdleThoughts         []PackIdleThought          `json:"idleThoughts,omitempty"`
	DailyIdlePool        []string                   `json:"dailyIdlePool,omitempty"`
	MotionCatalog        []PackMotionItem           `json:"motionCatalog,omitempty"`
	Videos               map[string]string          `json:"videos,omitempty"`
	ClipSpeeds           map[string]float64         `json:"clipSpeeds,omitempty"`
	SwitchExitLines      []string                   `json:"switchExitLines,omitempty"`
	SwitchEnterLines     []string                   `json:"switchEnterLines,omitempty"`
	Model                string                     `json:"model,omitempty"`
	ModelURL             string                     `json:"modelUrl,omitempty"`
	TextureSource        string                     `json:"textureSource,omitempty"`
	FlipTextureY         *bool                      `json:"flipTextureY,omitempty"`
	CompanionProp        string                     `json:"companionProp,omitempty"`
	CompanionPropConfig  json.RawMessage            `json:"companionPropConfig,omitempty"`
	Framing              *PackFraming               `json:"framing,omitempty"`
	Customization        *PackCustomization         `json:"customization,omitempty"`
	Animations           map[string][]string        `json:"animations,omitempty"`
	VRMA                 map[string]json.RawMessage `json:"vrma,omitempty"`
	Tagline              string                     `json:"tagline,omitempty"`
	Emoji                string                     `json:"emoji,omitempty"`
	Category             string                     `json:"category,omitempty"`
	Tags                 []string                   `json:"tags,omitempty"`
	Accent               []string                   `json:"accent,omitempty"`
	Author               string                     `json:"author"`
	DefaultScale         float64                    `json:"defaultScale"`
	BaseSize             PackBaseSize               `json:"baseSize"`
	Anchor               PackAnchor                 `json:"anchor"`
	States               map[string]PackStateAsset  `json:"states"`
	Rig                  json.RawMessage            `json:"rig,omitempty"`
	DailyScenes          json.RawMessage            `json:"dailyScenes,omitempty"`
	PreviewURL           string                     `json:"previewUrl,omitempty"`
}

// HookPayload represents the stdin JSON received from AGY lifecycle hooks.
type HookPayload struct {
	ConversationID        string    `json:"conversationId"`
	WorkspacePaths        []string  `json:"workspacePaths"`
	TranscriptPath        string    `json:"transcriptPath"`
	ArtifactDirectoryPath string    `json:"artifactDirectoryPath"`
	ModelName             string    `json:"modelName"`
	LastUserInput         string    `json:"lastUserInput"`
	HookEventName         string    `json:"hookEventName"`
	Cwd                   string    `json:"cwd"`
	InvocationNum         int       `json:"invocationNum"`
	InitialNumSteps       int       `json:"initialNumSteps"`
	StepIdx               int       `json:"stepIdx"`
	ExecutionNum          int       `json:"executionNum"`
	TerminationReason     string    `json:"terminationReason"`
	Error                 string    `json:"error"`
	FullyIdle             bool      `json:"fullyIdle"`
	ContinuationActive    bool      `json:"continuationActive"`
	ToolCall              *ToolCall `json:"toolCall,omitempty"`
}

// ToolCall represents toolCall inside PreToolUse and PostToolUse payloads.
type ToolCall struct {
	ID   string         `json:"id"`
	Name string         `json:"name"`
	Args map[string]any `json:"args"`
}
