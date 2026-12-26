package model

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/voice"
)

const Version = "2.1.0"

// PetState enumerates the 9 pet states defined in DESIGN.md 3.1.
type PetState string

const (
	StateIdle     PetState = "idle"
	StateThinking PetState = "thinking"
	StateWorking  PetState = "working"
	StateSpeaking PetState = "speaking"
	StateApproval PetState = "approval"
	StateHappy    PetState = "happy"
	StateJealous  PetState = "jealous"
	StateError    PetState = "error"
	StateSleeping PetState = "sleeping"
)

// CanonicalPetStates enumerates all 9 pet states in showcase display order.
var CanonicalPetStates = []PetState{
	StateIdle,
	StateThinking,
	StateWorking,
	StateSpeaking,
	StateApproval,
	StateHappy,
	StateJealous,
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
	RuntimeModeEco     = "eco"     // ultra-light: all 5 services off (alerts/approvals/MCP only)
	RuntimeModeMinimal = "minimal" // lightweight companion: pet window + system monitor on; TTS/STT/Companion off
	RuntimeModeSuper   = "super"   // full voice & AI companion: all 5 services on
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

// ApplyRuntimeModePreset applies the 5 service booleans for eco, minimal, or super.
func ApplyRuntimeModePreset(cfg *Config, mode string) {
	switch NormalizeRuntimeMode(mode) {
	case RuntimeModeEco:
		cfg.PetWindowEnabled = false
		cfg.TTSEnabled = false
		cfg.STTEnabled = false
		cfg.CompanionEnabled = false
		cfg.SystemMonitorEnabled = false
	case RuntimeModeMinimal:
		cfg.PetWindowEnabled = true
		cfg.TTSEnabled = false
		cfg.STTEnabled = false
		cfg.CompanionEnabled = false
		cfg.SystemMonitorEnabled = true
	case RuntimeModeSuper:
		cfg.PetWindowEnabled = true
		cfg.TTSEnabled = true
		cfg.STTEnabled = true
		cfg.CompanionEnabled = true
		cfg.SystemMonitorEnabled = true
	}
}

// DeriveRuntimeMode derives eco | minimal | super | custom from the 5 service booleans.
func DeriveRuntimeMode(petWindow, ttsEnabled, sttEnabled, companionEnabled, systemMonitorEnabled bool) string {
	switch {
	case !petWindow && !ttsEnabled && !sttEnabled && !companionEnabled && !systemMonitorEnabled:
		return RuntimeModeEco
	case petWindow && !ttsEnabled && !sttEnabled && !companionEnabled && systemMonitorEnabled:
		return RuntimeModeMinimal
	case petWindow && ttsEnabled && sttEnabled && companionEnabled && systemMonitorEnabled:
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

// CompanionProfileNote stores one isolated long-term user preference/habit note in the pet's notebook.
type CompanionProfileNote struct {
	ID        string `json:"id"`
	Text      string `json:"text"`
	UpdatedAt string `json:"updatedAt"`
}

// CompanionRecentTurn represents one rolling user <-> pet conversation turn.
type CompanionRecentTurn struct {
	Time      string `json:"time"`
	Character string `json:"character,omitempty"`
	User      string `json:"user"`
	Assistant string `json:"assistant"`
}

// CompanionMemoryResponse is returned by GET /api/companion/memory and profile CRUD endpoints.
type CompanionMemoryResponse struct {
	OK                       bool                   `json:"ok"`
	RecentTurnsCount         int                    `json:"recentTurnsCount"`
	RecentTurns              []CompanionRecentTurn  `json:"recentTurns"`
	ProfileNotes             []CompanionProfileNote `json:"profileNotes"`
	KnowledgeVaultAvailable  bool                   `json:"knowledgeVaultAvailable"`
	KnowledgeVaultSource     string                 `json:"knowledgeVaultSource"` // "memloom_readonly" | "none"
	KnowledgeActiveCount     int                    `json:"knowledgeActiveCount"`
	LastKnowledgeRecallCount int                    `json:"lastKnowledgeRecallCount"`
	LastIdeContextWorkspace  string                 `json:"lastIdeContextWorkspace"`
}

// LatestActiveSessionInfo holds lightweight metadata of the most recently active IDE session
// for read-only context injection into CompanionBrain.
type LatestActiveSessionInfo struct {
	ConversationID string `json:"conversationId"`
	Workspace      string `json:"workspace,omitempty"`
	TranscriptPath string `json:"transcriptPath,omitempty"`
	Status         string `json:"status,omitempty"`
	LastTool       string `json:"lastTool,omitempty"`
	LastUserInput  string `json:"lastUserInput,omitempty"`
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
	STTBackendQwen3ASR  = "qwen3_asr"  // local MLX Qwen3-ASR-0.6B-8bit refinement + Apple partial preview
	STTBackendSenseVoice = "sensevoice" // ultra-light local SenseVoiceSmall refinement + Apple partial preview
	STTBackendApple     = "apple"      // macOS SFSpeechRecognizer only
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

// SpeakerLockMode controls the strictness of per-session first-speaker verification.
const (
	SpeakerLockModeRelaxed  = "relaxed"
	SpeakerLockModeBalanced = "balanced"
	SpeakerLockModeStrict   = "strict"
)

// NormalizeSpeakerLockMode canonicalizes speakerLockMode to relaxed | balanced | strict,
// defaulting to "balanced" on invalid or empty values.
func NormalizeSpeakerLockMode(mode string) string {
	switch strings.ToLower(strings.TrimSpace(mode)) {
	case SpeakerLockModeRelaxed:
		return SpeakerLockModeRelaxed
	case SpeakerLockModeStrict:
		return SpeakerLockModeStrict
	default:
		return SpeakerLockModeBalanced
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
	WorkOrder      string `json:"workOrder,omitempty"`      // "seq" | "srswor" | "srswr" (default: "seq")
	WorkPace       string `json:"workPace,omitempty"`       // "once" | "relaxed" (default: "once")
	BusyOrder      string `json:"busyOrder,omitempty"`      // "seq" | "srswor" | "srswr" (default: "seq")
	BusyPace       string `json:"busyPace,omitempty"`       // "once" | "relaxed" (default: "once")
	BusyFollowWork bool   `json:"busyFollowWork,omitempty"` // reuse working clips/order/pace when busy
}

// Config is the persisted user configuration defined in DESIGN.md 4.2.
type Config struct {
	PackID                 string                          `json:"packId"`
	RuntimeMode            string                          `json:"runtimeMode"` // eco | minimal | super | custom
	PetWindowEnabled       bool                            `json:"petWindowEnabled"`
	PackIdleMotions        map[string]PackIdleMotionConfig `json:"packIdleMotions,omitempty"`
	PackWorkMotions        map[string][]string             `json:"packWorkMotions,omitempty"`
	PackBusyMotions        map[string][]string             `json:"packBusyMotions,omitempty"`
	PackMotionPolicies     map[string]PackMotionPolicy     `json:"packMotionPolicies,omitempty"`
	PackClipSpeeds         map[string]map[string]float64   `json:"packClipSpeeds,omitempty"`
	PackSignatureClips     map[string][]string             `json:"packSignatureClips,omitempty"`
	Scale                  float64                         `json:"scale"`
	BubbleScale            float64                         `json:"bubbleScale"`
	BubbleScaleLinked      bool                            `json:"bubbleScaleLinked"`
	BubbleScaleRatio       float64                         `json:"bubbleScaleRatio"`
	PersonaID              string                          `json:"personaId"`
	VoiceID                string   `json:"voiceId"`
	UserNickname           string               `json:"userNickname"`
	ChatterLevel           string               `json:"chatterLevel"`
	VoiceVerbosity         string               `json:"voiceVerbosity"`
	VoiceProviders         VoiceProvidersConfig `json:"voiceProviders"`
	DirectLLM              DirectLLMConfig      `json:"directLlm,omitempty"`
	AutoMatchPackPersona   bool                 `json:"autoMatchPackPersona"`
	TTSEnabled             bool     `json:"ttsEnabled"`
	STTEnabled             bool     `json:"sttEnabled"`
	CompanionEnabled              bool     `json:"companionEnabled"`
	CompanionModel                string   `json:"companionModel"`
	CompanionKnowledgeReadEnabled bool     `json:"companionKnowledgeReadEnabled"`
	CompanionIdeContextEnabled    bool     `json:"companionIdeContextEnabled"`
	CompanionProfileEnabled       bool     `json:"companionProfileEnabled"`
	TTSIdleUnloadSec       int      `json:"ttsIdleUnloadSec"`
	STTBackend             string   `json:"sttBackend"`
	STTHotwords            []string `json:"sttHotwords"`
	STTSilenceTimeoutSec   float64  `json:"sttSilenceTimeoutSec"`
	STTFinalizeTimeoutSec  float64  `json:"sttFinalizeTimeoutSec"`
	SpeakerLockEnabled      bool     `json:"speakerLockEnabled"`
	SpeakerLockMode         string   `json:"speakerLockMode"`
	SpeakerGuestBypass      bool     `json:"speakerGuestBypass"`
	SpeakerGuestWakeEnabled  bool     `json:"speakerGuestWakeEnabled"`
	SpeakerGuestWakeWords    []string `json:"speakerGuestWakeWords"`
	SpeakerOverlapSepEnabled bool     `json:"speakerOverlapSepEnabled"`
	NeuralVADEnabled         bool     `json:"neuralVadEnabled"`
	TaskReportMode         string   `json:"taskReportMode"`
	JealousyEnabled      bool     `json:"jealousyEnabled"`
	JealousyCooldownSec  int      `json:"jealousyCooldownSec"`
	AntiScreenshare       bool     `json:"antiScreenshare"`
	SceneBackground        bool     `json:"sceneBackground"`
	AutonomousLife         bool     `json:"autonomousLife"`
	PatrolEnabled          bool     `json:"patrolEnabled"`
	SystemMonitorEnabled   bool     `json:"systemMonitorEnabled"`
	MonitorPerfEnabled    bool     `json:"monitorPerfEnabled"`
	MonitorPowerEnabled   bool     `json:"monitorPowerEnabled"`
	MonitorNetworkEnabled bool     `json:"monitorNetworkEnabled"`
	MonitorWellnessEnabled bool    `json:"monitorWellnessEnabled"`
	MonitorSceneEnabled    bool     `json:"monitorSceneEnabled"`
	MonitorSoundEnabled    bool     `json:"monitorSoundEnabled"`
	TopPillMode            string   `json:"topPillMode"`    // abnormal | hover | hidden
	ManualMood             string   `json:"manualMood"`     // "" (auto) | off | coding | focus | debug | ai_sprint | dnd | eating | coffee | music | boba | late_night | happy | need_pet | busy_grump | sleepy
	BubblePosition         string   `json:"bubblePosition"` // smart_vertical | top | bottom | smart_side
	FxLevel                string   `json:"fxLevel"`                  // minimal | ambient | off
	MotionSpeed            string   `json:"motionSpeed"`              // calm | lively | fast
	PreferredAgent         string   `json:"preferredAgent,omitempty"` // auto | agy | claude | codex | cursor | workbuddy | dsh | generic
	HideOnFullscreenApps   []string `json:"hideOnFullscreenApps"`
	ApprovalEnabled        bool     `json:"approvalEnabled"`
	ApprovalTimeoutSec     int      `json:"approvalTimeoutSec"`
	HighRiskTools          []string `json:"highRiskTools"`
	HighRiskPatterns       []string `json:"highRiskPatterns"`
}

// ConfigPatch represents a partial merge update for POST /api/config.
type ConfigPatch struct {
	PackID                 *string                          `json:"packId,omitempty"`
	RuntimeMode            *string                          `json:"runtimeMode,omitempty"`
	PetWindowEnabled       *bool                            `json:"petWindowEnabled,omitempty"`
	PackIdleMotions        *map[string]PackIdleMotionConfig `json:"packIdleMotions,omitempty"`
	PackWorkMotions        *map[string][]string             `json:"packWorkMotions,omitempty"`
	PackBusyMotions        *map[string][]string             `json:"packBusyMotions,omitempty"`
	PackMotionPolicies     *map[string]PackMotionPolicy     `json:"packMotionPolicies,omitempty"`
	PackClipSpeeds         *map[string]map[string]float64   `json:"packClipSpeeds,omitempty"`
	PackSignatureClips     *map[string][]string             `json:"packSignatureClips,omitempty"`
	Scale                  *float64                         `json:"scale,omitempty"`
	BubbleScale            *float64                         `json:"bubbleScale,omitempty"`
	BubbleScaleLinked      *bool                            `json:"bubbleScaleLinked,omitempty"`
	BubbleScaleRatio       *float64                         `json:"bubbleScaleRatio,omitempty"`
	PersonaID              *string                          `json:"personaId,omitempty"`
	VoiceID                *string   `json:"voiceId,omitempty"`
	UserNickname           *string              `json:"userNickname,omitempty"`
	ChatterLevel           *string              `json:"chatterLevel,omitempty"`
	VoiceVerbosity         *string              `json:"voiceVerbosity,omitempty"`
	VoiceProviders         *VoiceProvidersPatch `json:"voiceProviders,omitempty"`
	DirectLLM              *DirectLLMPatch      `json:"directLlm,omitempty"`
	AutoMatchPackPersona   *bool                `json:"autoMatchPackPersona,omitempty"`
	TTSEnabled             *bool     `json:"ttsEnabled,omitempty"`
	STTEnabled             *bool     `json:"sttEnabled,omitempty"`
	CompanionEnabled              *bool     `json:"companionEnabled,omitempty"`
	CompanionModel                *string   `json:"companionModel,omitempty"`
	CompanionKnowledgeReadEnabled *bool     `json:"companionKnowledgeReadEnabled,omitempty"`
	CompanionIdeContextEnabled    *bool     `json:"companionIdeContextEnabled,omitempty"`
	CompanionProfileEnabled       *bool     `json:"companionProfileEnabled,omitempty"`
	TTSIdleUnloadSec       *int      `json:"ttsIdleUnloadSec,omitempty"`
	STTBackend             *string   `json:"sttBackend,omitempty"`
	STTHotwords            *[]string `json:"sttHotwords,omitempty"`
	STTSilenceTimeoutSec   *float64  `json:"sttSilenceTimeoutSec,omitempty"`
	STTFinalizeTimeoutSec  *float64  `json:"sttFinalizeTimeoutSec,omitempty"`
	SpeakerLockEnabled      *bool     `json:"speakerLockEnabled,omitempty"`
	SpeakerLockMode         *string   `json:"speakerLockMode,omitempty"`
	SpeakerGuestBypass      *bool     `json:"speakerGuestBypass,omitempty"`
	SpeakerGuestWakeEnabled  *bool     `json:"speakerGuestWakeEnabled,omitempty"`
	SpeakerGuestWakeWords    *[]string `json:"speakerGuestWakeWords,omitempty"`
	SpeakerOverlapSepEnabled *bool     `json:"speakerOverlapSepEnabled,omitempty"`
	NeuralVADEnabled         *bool     `json:"neuralVadEnabled,omitempty"`
	TaskReportMode         *string   `json:"taskReportMode,omitempty"`
	JealousyEnabled        *bool     `json:"jealousyEnabled,omitempty"`
	JealousyCooldownSec    *int      `json:"jealousyCooldownSec,omitempty"`
	AntiScreenshare        *bool     `json:"antiScreenshare,omitempty"`
	SceneBackground        *bool     `json:"sceneBackground,omitempty"`
	AutonomousLife         *bool     `json:"autonomousLife,omitempty"`
	PatrolEnabled          *bool     `json:"patrolEnabled,omitempty"`
	SystemMonitorEnabled   *bool     `json:"systemMonitorEnabled,omitempty"`
	MonitorPerfEnabled     *bool     `json:"monitorPerfEnabled,omitempty"`
	MonitorPowerEnabled    *bool     `json:"monitorPowerEnabled,omitempty"`
	MonitorNetworkEnabled  *bool     `json:"monitorNetworkEnabled,omitempty"`
	MonitorWellnessEnabled *bool     `json:"monitorWellnessEnabled,omitempty"`
	MonitorSceneEnabled    *bool     `json:"monitorSceneEnabled,omitempty"`
	MonitorSoundEnabled    *bool     `json:"monitorSoundEnabled,omitempty"`
	TopPillMode            *string   `json:"topPillMode,omitempty"`
	ManualMood             *string   `json:"manualMood,omitempty"`
	BubblePosition         *string   `json:"bubblePosition,omitempty"`
	FxLevel                *string   `json:"fxLevel,omitempty"`
	MotionSpeed            *string   `json:"motionSpeed,omitempty"`
	PreferredAgent         *string   `json:"preferredAgent,omitempty"`
	HideOnFullscreenApps   *[]string `json:"hideOnFullscreenApps,omitempty"`
	ApprovalEnabled        *bool     `json:"approvalEnabled,omitempty"`
	ApprovalTimeoutSec     *int      `json:"approvalTimeoutSec,omitempty"`
	HighRiskTools          *[]string `json:"highRiskTools,omitempty"`
	HighRiskPatterns       *[]string `json:"highRiskPatterns,omitempty"`
}

// DefaultConfig returns the default configuration from DESIGN.md 4.2.
func DefaultConfig() Config {
	return Config{
		PackID:                 "dafeiyu",
		RuntimeMode:            RuntimeModeSuper,
		PetWindowEnabled:       true,
		Scale:                  1.0,
		BubbleScale:            1.0,
		BubbleScaleLinked:      true,
		BubbleScaleRatio:       1.0,
		PersonaID:              "tsundere_cat",
		VoiceID:                "neko_sweet",
		UserNickname:           "",
		ChatterLevel:           ChatterNormal,
		VoiceVerbosity:         VoiceVerbosityAuto,
		VoiceProviders:         DefaultVoiceProvidersConfig(),
		AutoMatchPackPersona:   true,
		TTSEnabled:             true,
		STTEnabled:             true,
		CompanionEnabled:              true,
		CompanionModel:                "",
		CompanionKnowledgeReadEnabled: true,
		CompanionIdeContextEnabled:    true,
		CompanionProfileEnabled:       true,
		TTSIdleUnloadSec:       180,
		STTBackend:             STTBackendQwen3ASR,
		STTHotwords:            DefaultSTTHotwords(),
		STTSilenceTimeoutSec:   2.8,
		STTFinalizeTimeoutSec:  1.2,
		SpeakerLockEnabled:      true,
		SpeakerLockMode:         SpeakerLockModeBalanced,
		SpeakerGuestBypass:      false,
		SpeakerGuestWakeEnabled:  true,
		SpeakerGuestWakeWords:    []string{},
		SpeakerOverlapSepEnabled: true,
		NeuralVADEnabled:         true,
		TaskReportMode:         TaskReportDispatched,
		JealousyEnabled:        true,
		JealousyCooldownSec:    900,
		AntiScreenshare:        true,
		SceneBackground:        false,
		AutonomousLife:         true,
		PatrolEnabled:          true,
		SystemMonitorEnabled:   true,
		MonitorPerfEnabled:     true,
		MonitorPowerEnabled:    true,
		MonitorNetworkEnabled:  true,
		MonitorWellnessEnabled: true,
		MonitorSceneEnabled:    true,
		MonitorSoundEnabled:    true,
		TopPillMode:            "abnormal",
		ManualMood:             "",
		BubblePosition:         "smart_vertical",
		FxLevel:                "minimal",
		MotionSpeed:            "lively",
		PreferredAgent:         "auto",
		HideOnFullscreenApps: []string{
			"com.apple.iWork.Keynote",
			"com.colliderli.iina",
			"org.videolan.vlc",
		},
		ApprovalEnabled:    false,
		ApprovalTimeoutSec: 30,
		HighRiskTools:      []string{"run_command"},
		HighRiskPatterns: []string{
			"git push",
			"rm -rf /",
			"rm -rf ~",
			"kubectl delete",
			"kubectl apply",
			"drop table",
			"mkfs",
			"dd if=",
		},
	}
}

// Bubble represents the current pet speech/status bubble.
type Bubble struct {
	ID          string   `json:"id"`
	Text        string   `json:"text"`
	Emotion     Emotion  `json:"emotion"`
	TTLMs       int      `json:"ttlMs"`
	Kind        string   `json:"kind"` // status | chat | approval | jealous | error | interact | system | report | speech_sync
	SystemEvent string   `json:"systemEvent,omitempty"`
	Category    string   `json:"category,omitempty"` // perf | power | network | wellness | scene
	Actions     []string `json:"actions,omitempty"`  // e.g. ["top_procs", "snooze_1h", "dismiss"] or ["snooze_1h", "dismiss"]
}

// SystemSnapshot holds the most recent hardware & desktop runtime context reported by the native monitor.
type SystemSnapshot struct {
	CPUPercent      float64   `json:"cpuPercent,omitempty"`
	MemPercent      float64   `json:"memPercent,omitempty"`
	SwapUsedMB      int       `json:"swapUsedMB,omitempty"`
	TopProcess      string    `json:"topProcess,omitempty"`
	ThermalState    string    `json:"thermalState,omitempty"` // nominal | fair | serious | critical
	BatteryPercent  int       `json:"batteryPercent,omitempty"`
	PluggedIn       *bool     `json:"pluggedIn,omitempty"`
	NetworkOnline   *bool     `json:"networkOnline,omitempty"`
	InMeeting       bool      `json:"inMeeting,omitempty"`
	ForegroundApp   string    `json:"foregroundApp,omitempty"`
	ForegroundScene string    `json:"foregroundScene,omitempty"`
	Mood            string    `json:"mood,omitempty"`
	LastEventType   string    `json:"lastEventType,omitempty"`
	LastDetail      string    `json:"lastDetail,omitempty"`
	UpdatedAt       time.Time `json:"updatedAt,omitempty"`
}

// SystemEventRequest is sent by the macOS native SystemMonitor via POST /api/system/event.
type SystemEventRequest struct {
	EventType  string          `json:"eventType"` // overheat | thermal_throttle | mem_stress | swap_stress | low_battery | battery_critical | power_plugged | power_unplugged | battery_full | offline | network_restored | headphones_connected | display_connected | wake_greeting | welcome_back | wellness | late_night | meeting | music | coding_focus | video_chill (+ legacy aliases)
	Detail     string          `json:"detail,omitempty"`
	TopProcess string          `json:"topProcess,omitempty"`
	Proc       string          `json:"proc,omitempty"`
	Severity   string          `json:"severity,omitempty"` // info | warn | urgent
	InMeeting  bool            `json:"inMeeting,omitempty"`
	Force      bool            `json:"force,omitempty"` // true for explicit manual test triggers in Settings
	Snapshot   *SystemSnapshot `json:"snapshot,omitempty"`
}

// SystemEventResult is returned by POST /api/system/event.
type SystemEventResult struct {
	OK         bool     `json:"ok"`
	EventType  string   `json:"eventType"`
	Category   string   `json:"category,omitempty"`
	Priority   int      `json:"priority,omitempty"`
	State      PetState `json:"state"`
	Mood       string   `json:"mood,omitempty"`
	Effect     string   `json:"effect,omitempty"`
	Bubble     *Bubble  `json:"bubble,omitempty"`
	Cue        Cue      `json:"cue,omitempty"`
	Suppressed bool     `json:"suppressed,omitempty"`
	Reason     string   `json:"reason,omitempty"`
}

// SystemSnoozeRequest temporarily silences a system reminder category (or legacy event type) via POST /api/system/snooze.
type SystemSnoozeRequest struct {
	Category    string `json:"category,omitempty"`    // perf | power | network | wellness | scene | all
	DurationSec int    `json:"durationSec,omitempty"` // default 3600 (1 hour)
	EventType   string `json:"eventType,omitempty"`   // legacy v2 per-event compatibility
	DurationMin int    `json:"durationMin,omitempty"` // legacy v2 duration compatibility
}

// ApprovalRequest represents a pending PreToolUse approval prompt.
type ApprovalRequest struct {
	RequestID      string `json:"requestId"`
	AgentID        string `json:"agentId,omitempty"`
	AgentName      string `json:"agentName,omitempty"`
	ToolName       string `json:"toolName"`
	Summary        string `json:"summary"`
	Command        string `json:"command"`
	TimeoutSec     int    `json:"timeoutSec"`
	ConversationID string `json:"conversationId"`
}

// ApprovalResolved is broadcast via SSE when an approval completes.
type ApprovalResolved struct {
	RequestID string `json:"requestId"`
	Decision  string `json:"decision"`
}

// AudioPlayEvent is broadcast via SSE to play synthesized TTS or a short cue WAV.
type AudioPlayEvent struct {
	ID        string  `json:"id"`
	Gen       int64   `json:"gen,omitempty"`
	URL       string  `json:"url"`
	Cue       string  `json:"cue"`
	Text      string  `json:"text"`
	Emotion   Emotion `json:"emotion"`
	Kind      string  `json:"kind,omitempty"`
	Interrupt bool    `json:"interrupt"`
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

// VoiceDetailCardEvent is broadcast via SSE ("voice_detail_card") and WS ("detail_card")
// for L3 / text_only dual-track replies so the UI displays full Markdown while speech stays concise.
type VoiceDetailCardEvent struct {
	ID           string `json:"id"`
	Gen          uint64 `json:"gen"`
	Level        string `json:"level"`
	Title        string `json:"title"`
	VoiceSummary string `json:"voice_summary"`
	MarkdownBody string `json:"markdown_body"`
	Timestamp    string `json:"timestamp"`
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
	LastTool        string    `json:"lastTool,omitempty"`
	LastUserInput   string    `json:"lastUserInput,omitempty"`
	ApprovalSummary string    `json:"approvalSummary,omitempty"`
	Status          string    `json:"status"` // thinking | working | approval
	StartedAt       time.Time `json:"startedAt"`
	UpdatedAt      time.Time `json:"updatedAt"`
}

// StateSnapshot is returned by GET /api/state and pushed on SSE "state" events.
type StateSnapshot struct {
	State             PetState         `json:"state"`
	Bubble            *Bubble          `json:"bubble"`
	Approval          *ApprovalRequest `json:"approval"`
	Quota             *QuotaInfo       `json:"quota"`
	ActiveSessions    []ActiveSession  `json:"activeSessions"`
	PendingApprovals  int              `json:"pendingApprovals"`
	CompletedTasks    []CompletedTask  `json:"completedTasks"`
	Config            Config           `json:"config"`
	MoodScore         int              `json:"moodScore"`
	SystemSnapshot    *SystemSnapshot  `json:"systemSnapshot,omitempty"`
	SnoozedCategories []string         `json:"snoozedCategories"`
	ShowcaseActive    bool             `json:"showcaseActive,omitempty"`
	ShowcaseStep      int              `json:"showcaseStep,omitempty"`
	ShowcaseTotal     int              `json:"showcaseTotal,omitempty"`
}

// HealthResponse is returned by GET /api/health.
type HealthResponse struct {
	OK                   bool   `json:"ok"`
	Version              string `json:"version"`
	PID                  int    `json:"pid,omitempty"`
	ParentPID            int    `json:"parentPid,omitempty"`
	ExePath              string `json:"exePath,omitempty"`
	LSConnected          bool   `json:"lsConnected"`
	TTSStatus            string `json:"ttsStatus"`                 // disabled | sleeping | starting | ready
	STTStatus            string `json:"sttStatus,omitempty"`       // disabled | sleeping | ready
	CompanionStatus      string `json:"companionStatus,omitempty"` // disabled | sleeping | running
	RuntimeMode          string `json:"runtimeMode"`               // eco | minimal | super | custom
	PetWindowEnabled     bool   `json:"petWindowEnabled"`
	SystemMonitorEnabled bool   `json:"systemMonitorEnabled"`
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
