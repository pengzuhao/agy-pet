package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

var validPackIDPattern = regexp.MustCompile(`^[a-zA-Z0-9_-]+$`)
var validCompanionModelPattern = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,127}$`)

// IsValidPackID reports whether packID matches ^[a-zA-Z0-9_-]+$ (no path separators or traversal).
func IsValidPackID(packID string) bool {
	return validPackIDPattern.MatchString(packID)
}

// IsValidCompanionModelID reports whether modelID is empty (auto fastest) or a safe CLI model identifier.
func IsValidCompanionModelID(modelID string) bool {
	if modelID == "" {
		return true
	}
	return validCompanionModelPattern.MatchString(modelID)
}

// Store manages persisted configuration with atomic writes and thread safety.
type Store struct {
	mu   sync.RWMutex
	path string
	cfg  model.Config
}

// DefaultPath returns %APPDATA%\agy-pet\config.json on Windows or ~/.config/agy-pet/config.json on macOS/Linux.
func DefaultPath() string {
	if runtime.GOOS == "windows" {
		if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
			return filepath.Join(appData, "agy-pet", "config.json")
		}
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "config.json"
	}
	return filepath.Join(home, ".config", "agy-pet", "config.json")
}

// NewStore creates a Store backed by path, loading any existing config merged onto defaults.
func NewStore(path string) (*Store, error) {
	if path == "" {
		path = DefaultPath()
	}
	s := &Store{
		path: path,
		cfg:  model.DefaultConfig(),
	}
	if err := s.load(); err != nil {
		return nil, err
	}
	return s, nil
}

// Path returns the backing file path.
func (s *Store) Path() string {
	return s.path
}

// Get returns a deep copy of the current configuration.
func (s *Store) Get() model.Config {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return cloneConfig(s.cfg)
}

// Reload re-reads the backing config file from disk (preserving current state on parse error)
// and returns a deep copy of the reloaded configuration.
func (s *Store) Reload() (model.Config, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.load(); err != nil {
		return model.Config{}, err
	}
	return cloneConfig(s.cfg), nil
}

// Update merges a partial patch into the current config, validates it, and persists atomically.
func (s *Store) Update(patch model.ConfigPatch) (model.Config, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	next := cloneConfig(s.cfg)
	applyPatch(&next, patch)
	if err := validateAndNormalize(&next); err != nil {
		return model.Config{}, err
	}
	if err := writeAtomic(s.path, next); err != nil {
		return model.Config{}, err
	}
	s.cfg = next
	return cloneConfig(next), nil
}

func (s *Store) load() error {
	data, err := os.ReadFile(s.path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read config %s: %w", s.path, err)
	}
	if len(data) == 0 {
		return nil
	}
	var patch model.ConfigPatch
	if err := json.Unmarshal(data, &patch); err != nil {
		return fmt.Errorf("parse config %s: %w", s.path, err)
	}
	next := model.DefaultConfig()
	applyPatch(&next, patch)
	if patch.BubbleScaleRatio == nil && next.Scale > 0 && next.BubbleScale > 0 {
		next.BubbleScaleRatio = clampBubbleScaleRatio(next.BubbleScale / next.Scale)
	}
	isLegacyConfig := patch.ApprovalEnabled == nil
	if isLegacyConfig {
		// One-time migration off the old forced-background default; once persisted with approvalEnabled,
		// any future explicit user toggle of sceneBackground is preserved.
		next.SceneBackground = false
	}
	sanitized := sanitizeLoadedConfig(&next)
	if healLoadedConfig(&next) {
		sanitized = true
	}
	if err := validateAndNormalize(&next); err != nil {
		// Last-resort fallback: reset any remaining invalid fields individually and re-normalize
		// so downstream normalization never gets skipped.
		healLoadedConfig(&next)
		_ = validateAndNormalize(&next)
		sanitized = true
	}
	s.cfg = next
	if isLegacyConfig || sanitized {
		_ = writeAtomic(s.path, next)
	}
	return nil
}

// MaskAPIKey safely masks a secret API key for UI/client exposure without leaking plaintext.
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

// SanitizeForClient returns a deep-copied model.Config with all secret API keys masked
// so SSE snapshots, REST responses, and MCP payloads never leak plaintext credentials.
func SanitizeForClient(cfg model.Config) model.Config {
	cfg = cloneConfig(cfg)
	cfg.VoiceProviders.Volcengine.APIKey = MaskAPIKey(cfg.VoiceProviders.Volcengine.APIKey)
	cfg.VoiceProviders.DashScope.APIKey = MaskAPIKey(cfg.VoiceProviders.DashScope.APIKey)
	cfg.VoiceProviders.Deepgram.APIKey = MaskAPIKey(cfg.VoiceProviders.Deepgram.APIKey)
	cfg.VoiceProviders.OpenAICompatible.APIKey = MaskAPIKey(cfg.VoiceProviders.OpenAICompatible.APIKey)
	cfg.DirectLLM.APIKey = MaskAPIKey(cfg.DirectLLM.APIKey)
	return cfg
}

// healLoadedConfig repairs invalid persisted fields individually so validateAndNormalize
// can always run to completion without skipping downstream normalization.
func healLoadedConfig(cfg *model.Config) bool {
	def := model.DefaultConfig()
	changed := false

	cfg.PackID = strings.TrimSpace(cfg.PackID)
	if !IsValidPackID(cfg.PackID) {
		cfg.PackID = def.PackID
		changed = true
	}
	cfg.RuntimeMode = model.NormalizeRuntimeMode(cfg.RuntimeMode)
	if !model.ValidRuntimeMode(cfg.RuntimeMode) {
		cfg.RuntimeMode = def.RuntimeMode
		changed = true
	}
	if !personas.Valid(cfg.PersonaID) {
		cfg.PersonaID = def.PersonaID
		changed = true
	}
	cfg.VoiceID = voices.ResolveVoiceID(cfg.VoiceID)
	if !voices.Valid(cfg.VoiceID) {
		cfg.VoiceID = def.VoiceID
		changed = true
	}
	cfg.ChatterLevel = strings.ToLower(strings.TrimSpace(cfg.ChatterLevel))
	if cfg.ChatterLevel == "" || !model.ValidChatterLevel(cfg.ChatterLevel) {
		cfg.ChatterLevel = def.ChatterLevel
		changed = true
	}
	cfg.VoiceVerbosity = strings.ToLower(strings.TrimSpace(cfg.VoiceVerbosity))
	if cfg.VoiceVerbosity == "" || !model.ValidVoiceVerbosity(cfg.VoiceVerbosity) {
		cfg.VoiceVerbosity = def.VoiceVerbosity
		changed = true
	}
	cfg.VoiceProviders.STTProvider = strings.ToLower(strings.TrimSpace(cfg.VoiceProviders.STTProvider))
	if cfg.VoiceProviders.STTProvider == "" || !model.ValidVoiceSTTProvider(cfg.VoiceProviders.STTProvider) {
		cfg.VoiceProviders.STTProvider = model.VoiceProviderLocal
		changed = true
	}
	cfg.VoiceProviders.TTSProvider = strings.ToLower(strings.TrimSpace(cfg.VoiceProviders.TTSProvider))
	if cfg.VoiceProviders.TTSProvider == "" || !model.ValidVoiceTTSProvider(cfg.VoiceProviders.TTSProvider) {
		cfg.VoiceProviders.TTSProvider = model.VoiceProviderLocal
		changed = true
	}
	cfg.TaskReportMode = strings.TrimSpace(cfg.TaskReportMode)
	if cfg.TaskReportMode == "" || !model.ValidTaskReportMode(cfg.TaskReportMode) {
		cfg.TaskReportMode = def.TaskReportMode
		changed = true
	}
	cfg.STTBackend = strings.ToLower(strings.TrimSpace(cfg.STTBackend))
	if cfg.STTBackend == "" || !model.ValidSTTBackend(cfg.STTBackend) {
		cfg.STTBackend = def.STTBackend
		changed = true
	}
	if normLockMode := model.NormalizeSpeakerLockMode(cfg.SpeakerLockMode); normLockMode != cfg.SpeakerLockMode {
		cfg.SpeakerLockMode = normLockMode
		changed = true
	}
	trimmedModel := strings.TrimSpace(cfg.CompanionModel)
	if trimmedModel != cfg.CompanionModel {
		cfg.CompanionModel = trimmedModel
		changed = true
	}
	if !IsValidCompanionModelID(cfg.CompanionModel) {
		cfg.CompanionModel = ""
		changed = true
	}

	for packID := range cfg.PackIdleMotions {
		if !IsValidPackID(strings.TrimSpace(packID)) {
			delete(cfg.PackIdleMotions, packID)
			changed = true
		}
	}
	for packID := range cfg.PackClipSpeeds {
		if !IsValidPackID(strings.TrimSpace(packID)) {
			delete(cfg.PackClipSpeeds, packID)
			changed = true
		}
	}
	for _, m := range []map[string][]string{cfg.PackSignatureClips, cfg.PackWorkMotions, cfg.PackBusyMotions} {
		for packID := range m {
			if !IsValidPackID(strings.TrimSpace(packID)) {
				delete(m, packID)
				changed = true
			}
		}
	}

	return changed
}

func applyPatch(cfg *model.Config, p model.ConfigPatch) {
	if p.PackID != nil && *p.PackID != "" {
		cfg.PackID = *p.PackID
	}
	if p.RuntimeMode != nil {
		mode := model.NormalizeRuntimeMode(*p.RuntimeMode)
		cfg.RuntimeMode = mode
		if mode == model.RuntimeModeEco || mode == model.RuntimeModeMinimal || mode == model.RuntimeModeSuper {
			model.ApplyRuntimeModePreset(cfg, mode)
		}
	}
	if p.PetWindowEnabled != nil {
		cfg.PetWindowEnabled = *p.PetWindowEnabled
	}
	if p.PackIdleMotions != nil {
		if cfg.PackIdleMotions == nil {
			cfg.PackIdleMotions = map[string]model.PackIdleMotionConfig{}
		}
		for packID, raw := range *p.PackIdleMotions {
			key := strings.TrimSpace(packID)
			if key == "" {
				continue
			}
			mode := strings.ToLower(strings.TrimSpace(raw.Mode))
			if mode == "" || mode == "default" {
				// Keep stored Clips/Pin clean or reset to default cleanly
				delete(cfg.PackIdleMotions, key)
				continue
			}
			cfg.PackIdleMotions[key] = model.PackIdleMotionConfig{
				Mode:  mode,
				Pin:   strings.TrimSpace(raw.Pin),
				Clips: append([]string{}, raw.Clips...),
			}
		}
	}
	if p.PackClipSpeeds != nil {
		if cfg.PackClipSpeeds == nil {
			cfg.PackClipSpeeds = map[string]map[string]float64{}
		}
		for packID, clips := range *p.PackClipSpeeds {
			key := strings.TrimSpace(packID)
			if key == "" {
				continue
			}
			// Empty map clears all speed overrides for this pack (one-click reset).
			if len(clips) == 0 {
				delete(cfg.PackClipSpeeds, key)
				continue
			}
			dst := cfg.PackClipSpeeds[key]
			if dst == nil {
				dst = map[string]float64{}
			}
			for clipID, spd := range clips {
				ck := strings.TrimSpace(clipID)
				if ck == "" {
					continue
				}
				// Speed <= 0 removes the per-clip override so it falls back to pack.json default.
				if spd <= 0 || math.IsNaN(spd) || math.IsInf(spd, 0) {
					delete(dst, ck)
					continue
				}
				clamped := math.Round(math.Max(0.5, math.Min(2.5, spd))*100) / 100
				dst[ck] = clamped
			}
			if len(dst) == 0 {
				delete(cfg.PackClipSpeeds, key)
			} else {
				cfg.PackClipSpeeds[key] = dst
			}
		}
	}
	if p.PackSignatureClips != nil {
		if cfg.PackSignatureClips == nil {
			cfg.PackSignatureClips = map[string][]string{}
		}
		applyClipListPatch(cfg.PackSignatureClips, *p.PackSignatureClips)
	}
	if p.PackWorkMotions != nil {
		if cfg.PackWorkMotions == nil {
			cfg.PackWorkMotions = map[string][]string{}
		}
		applyClipListPatch(cfg.PackWorkMotions, *p.PackWorkMotions)
	}
	if p.PackBusyMotions != nil {
		if cfg.PackBusyMotions == nil {
			cfg.PackBusyMotions = map[string][]string{}
		}
		applyClipListPatch(cfg.PackBusyMotions, *p.PackBusyMotions)
	}
	if p.PackMotionPolicies != nil {
		if cfg.PackMotionPolicies == nil {
			cfg.PackMotionPolicies = map[string]model.PackMotionPolicy{}
		}
		for packID, raw := range *p.PackMotionPolicies {
			key := strings.TrimSpace(packID)
			if key == "" {
				continue
			}
			norm := normalizeMotionPolicy(raw)
			if isDefaultMotionPolicy(norm) {
				delete(cfg.PackMotionPolicies, key)
				continue
			}
			cfg.PackMotionPolicies[key] = norm
		}
	}
	prevScale := clampScale(cfg.Scale)
	prevBubble := clampScale(cfg.BubbleScale)
	prevLinked := cfg.BubbleScaleLinked
	if cfg.BubbleScaleRatio <= 0 || math.IsNaN(cfg.BubbleScaleRatio) || math.IsInf(cfg.BubbleScaleRatio, 0) {
		cfg.BubbleScaleRatio = clampBubbleScaleRatio(prevBubble / prevScale)
	}
	if p.BubbleScaleLinked != nil {
		cfg.BubbleScaleLinked = *p.BubbleScaleLinked
	}
	if p.BubbleScaleRatio != nil {
		cfg.BubbleScaleRatio = clampBubbleScaleRatio(*p.BubbleScaleRatio)
	}
	if p.Scale != nil {
		cfg.Scale = clampScale(*p.Scale)
	}
	if p.BubbleScale != nil {
		cfg.BubbleScale = clampScale(*p.BubbleScale)
		if p.BubbleScaleRatio == nil {
			cfg.BubbleScaleRatio = clampBubbleScaleRatio(cfg.BubbleScale / clampScale(cfg.Scale))
		}
	} else if p.BubbleScaleLinked != nil && *p.BubbleScaleLinked && !prevLinked {
		// Re-enabling proportional lock captures the user's current custom ratio instead of snapping to 1:1.
		if p.BubbleScaleRatio == nil {
			cfg.BubbleScaleRatio = clampBubbleScaleRatio(prevBubble / prevScale)
		}
		if p.Scale != nil || p.BubbleScaleRatio != nil {
			cfg.BubbleScale = scaleBubbleByRatio(cfg.Scale, cfg.BubbleScaleRatio)
		}
	} else if cfg.BubbleScaleLinked && (p.Scale != nil || p.BubbleScaleRatio != nil) {
		cfg.BubbleScale = scaleBubbleByRatio(cfg.Scale, cfg.BubbleScaleRatio)
	}
	if p.PersonaID != nil {
		cfg.PersonaID = *p.PersonaID
	}
	if p.VoiceID != nil {
		cfg.VoiceID = *p.VoiceID
	}
	if p.UserNickname != nil {
		cfg.UserNickname = *p.UserNickname
	}
	if p.ChatterLevel != nil {
		cfg.ChatterLevel = *p.ChatterLevel
	}
	if p.VoiceVerbosity != nil {
		cfg.VoiceVerbosity = *p.VoiceVerbosity
	}
	if p.VoiceProviders != nil {
		applyVoiceProvidersPatch(&cfg.VoiceProviders, p.VoiceProviders)
	}
	if p.DirectLLM != nil {
		applyDirectLLMPatch(&cfg.DirectLLM, p.DirectLLM)
	}
	if p.AutoMatchPackPersona != nil {
		cfg.AutoMatchPackPersona = *p.AutoMatchPackPersona
	}
	if p.TTSEnabled != nil {
		cfg.TTSEnabled = *p.TTSEnabled
	}
	if p.STTEnabled != nil {
		cfg.STTEnabled = *p.STTEnabled
	}
	if p.CompanionEnabled != nil {
		cfg.CompanionEnabled = *p.CompanionEnabled
	}
	if p.CompanionModel != nil {
		cfg.CompanionModel = strings.TrimSpace(*p.CompanionModel)
	}
	if p.CompanionKnowledgeReadEnabled != nil {
		cfg.CompanionKnowledgeReadEnabled = *p.CompanionKnowledgeReadEnabled
	}
	if p.CompanionIdeContextEnabled != nil {
		cfg.CompanionIdeContextEnabled = *p.CompanionIdeContextEnabled
	}
	if p.CompanionProfileEnabled != nil {
		cfg.CompanionProfileEnabled = *p.CompanionProfileEnabled
	}
	if p.TTSIdleUnloadSec != nil {
		cfg.TTSIdleUnloadSec = *p.TTSIdleUnloadSec
	}
	if p.STTBackend != nil {
		cfg.STTBackend = *p.STTBackend
	}
	if p.STTHotwords != nil {
		cfg.STTHotwords = append([]string{}, (*p.STTHotwords)...)
	}
	if p.STTSilenceTimeoutSec != nil {
		cfg.STTSilenceTimeoutSec = *p.STTSilenceTimeoutSec
	}
	if p.STTFinalizeTimeoutSec != nil {
		cfg.STTFinalizeTimeoutSec = *p.STTFinalizeTimeoutSec
	}
	if p.SpeakerLockEnabled != nil {
		cfg.SpeakerLockEnabled = *p.SpeakerLockEnabled
	}
	if p.SpeakerLockMode != nil {
		cfg.SpeakerLockMode = *p.SpeakerLockMode
	}
	if p.SpeakerGuestBypass != nil {
		cfg.SpeakerGuestBypass = *p.SpeakerGuestBypass
	}
	if p.SpeakerGuestWakeEnabled != nil {
		cfg.SpeakerGuestWakeEnabled = *p.SpeakerGuestWakeEnabled
	}
	if p.SpeakerGuestWakeWords != nil {
		cfg.SpeakerGuestWakeWords = append([]string{}, (*p.SpeakerGuestWakeWords)...)
	}
	if p.SpeakerOverlapSepEnabled != nil {
		cfg.SpeakerOverlapSepEnabled = *p.SpeakerOverlapSepEnabled
	}
	if p.NeuralVADEnabled != nil {
		cfg.NeuralVADEnabled = *p.NeuralVADEnabled
	}
	if p.TaskReportMode != nil {
		cfg.TaskReportMode = *p.TaskReportMode
	}
	if p.JealousyEnabled != nil {
		cfg.JealousyEnabled = *p.JealousyEnabled
	}
	if p.JealousyCooldownSec != nil {
		cfg.JealousyCooldownSec = *p.JealousyCooldownSec
	}
	if p.AntiScreenshare != nil {
		cfg.AntiScreenshare = *p.AntiScreenshare
	}
	if p.SceneBackground != nil {
		cfg.SceneBackground = *p.SceneBackground
	}
	if p.AutonomousLife != nil {
		cfg.AutonomousLife = *p.AutonomousLife
	}
	if p.PatrolEnabled != nil {
		cfg.PatrolEnabled = *p.PatrolEnabled
	}
	if p.SystemMonitorEnabled != nil {
		cfg.SystemMonitorEnabled = *p.SystemMonitorEnabled
	}
	if p.MonitorPerfEnabled != nil {
		cfg.MonitorPerfEnabled = *p.MonitorPerfEnabled
	}
	if p.MonitorPowerEnabled != nil {
		cfg.MonitorPowerEnabled = *p.MonitorPowerEnabled
	}
	if p.MonitorNetworkEnabled != nil {
		cfg.MonitorNetworkEnabled = *p.MonitorNetworkEnabled
	}
	if p.MonitorWellnessEnabled != nil {
		cfg.MonitorWellnessEnabled = *p.MonitorWellnessEnabled
	}
	if p.MonitorSceneEnabled != nil {
		cfg.MonitorSceneEnabled = *p.MonitorSceneEnabled
	}
	if p.MonitorSoundEnabled != nil {
		cfg.MonitorSoundEnabled = *p.MonitorSoundEnabled
	}
	if p.TopPillMode != nil {
		cfg.TopPillMode = *p.TopPillMode
	}
	if p.ManualMood != nil {
		cfg.ManualMood = *p.ManualMood
	}
	if p.BubblePosition != nil {
		cfg.BubblePosition = *p.BubblePosition
	}
	if p.FxLevel != nil {
		cfg.FxLevel = *p.FxLevel
	}
	if p.MotionSpeed != nil {
		cfg.MotionSpeed = *p.MotionSpeed
	}
	if p.PreferredAgent != nil {
		norm := agents.NormalizeAgentID(*p.PreferredAgent)
		if agents.ValidPreferredAgent(norm) {
			cfg.PreferredAgent = norm
		}
	}
	if p.HideOnFullscreenApps != nil {
		cfg.HideOnFullscreenApps = append([]string{}, (*p.HideOnFullscreenApps)...)
	}
	if p.ApprovalEnabled != nil {
		cfg.ApprovalEnabled = *p.ApprovalEnabled
	}
	if p.ApprovalTimeoutSec != nil {
		cfg.ApprovalTimeoutSec = *p.ApprovalTimeoutSec
	}
	if p.HighRiskTools != nil {
		cfg.HighRiskTools = append([]string{}, (*p.HighRiskTools)...)
	}
	if p.HighRiskPatterns != nil {
		cfg.HighRiskPatterns = append([]string{}, (*p.HighRiskPatterns)...)
	}
}

func sanitizeLoadedConfig(cfg *model.Config) bool {
	changed := false
	// Auto-heal deleted/rejected legacy pack IDs (doujie, vrm-hero, deepseek-*, static ai-*) or invalid packIds to dafeiyu.
	if cfg.PackID == "" ||
		!IsValidPackID(cfg.PackID) ||
		cfg.PackID == "doujie" ||
		cfg.PackID == "vrm-hero" ||
		cfg.PackID == "deepseek-vrm" ||
		cfg.PackID == "deepseek-live2d" ||
		strings.HasPrefix(cfg.PackID, "ai-") {
		cfg.PackID = "dafeiyu"
		changed = true
	}
	if cfg.PackID == "gemini-guofeng" {
		cfg.PackID = "qwen-chan"
		changed = true
	}
	// Transparently migrate legacy healing_loli voiceId to mochi_moe.
	if resolved := voices.ResolveVoiceID(cfg.VoiceID); resolved != cfg.VoiceID {
		cfg.VoiceID = resolved
		changed = true
	}
	if strings.TrimSpace(cfg.ChatterLevel) == "" {
		cfg.ChatterLevel = model.ChatterNormal
		changed = true
	}
	if strings.TrimSpace(cfg.VoiceVerbosity) == "" {
		cfg.VoiceVerbosity = model.VoiceVerbosityAuto
		changed = true
	}
	if strings.TrimSpace(cfg.VoiceProviders.STTProvider) == "" {
		cfg.VoiceProviders.STTProvider = model.VoiceProviderLocal
		changed = true
	}
	if strings.TrimSpace(cfg.VoiceProviders.TTSProvider) == "" {
		cfg.VoiceProviders.TTSProvider = model.VoiceProviderLocal
		changed = true
	}
	// Strip legacy false-positive patterns ("BypassSandbox", "curl ", "rm ") from persisted configs.
	if len(cfg.HighRiskPatterns) > 0 {
		cleaned := make([]string, 0, len(cfg.HighRiskPatterns))
		for _, pat := range cfg.HighRiskPatterns {
			lower := strings.ToLower(strings.TrimSpace(pat))
			if lower == "bypasssandbox" || pat == "curl " || pat == "rm " || lower == "curl" || lower == "rm" {
				changed = true
				continue
			}
			cleaned = append(cleaned, pat)
		}
		if len(cleaned) == 0 {
			cleaned = append([]string{}, model.DefaultConfig().HighRiskPatterns...)
			changed = true
		}
		cfg.HighRiskPatterns = cleaned
	}
	return changed
}

func validateAndNormalize(cfg *model.Config) error {
	cfg.PackID = strings.TrimSpace(cfg.PackID)
	if !IsValidPackID(cfg.PackID) {
		return fmt.Errorf("invalid packId %q", cfg.PackID)
	}
	cfg.RuntimeMode = model.NormalizeRuntimeMode(cfg.RuntimeMode)
	if !model.ValidRuntimeMode(cfg.RuntimeMode) {
		return fmt.Errorf("invalid runtimeMode %q", cfg.RuntimeMode)
	}
	cfg.RuntimeMode = model.DeriveRuntimeMode(
		cfg.PetWindowEnabled,
		cfg.TTSEnabled,
		cfg.STTEnabled,
		cfg.CompanionEnabled,
		cfg.SystemMonitorEnabled,
	)
	if !personas.Valid(cfg.PersonaID) {
		return fmt.Errorf("invalid personaId %q", cfg.PersonaID)
	}
	cfg.VoiceID = voices.ResolveVoiceID(cfg.VoiceID)
	if !voices.Valid(cfg.VoiceID) {
		return fmt.Errorf("invalid voiceId %q", cfg.VoiceID)
	}
	cfg.UserNickname = strings.TrimSpace(cfg.UserNickname)
	if runes := []rune(cfg.UserNickname); len(runes) > 24 {
		cfg.UserNickname = string(runes[:24])
	}
	cfg.ChatterLevel = strings.ToLower(strings.TrimSpace(cfg.ChatterLevel))
	if cfg.ChatterLevel == "" {
		cfg.ChatterLevel = model.ChatterNormal
	}
	if !model.ValidChatterLevel(cfg.ChatterLevel) {
		return fmt.Errorf("invalid chatterLevel %q", cfg.ChatterLevel)
	}
	cfg.VoiceVerbosity = strings.ToLower(strings.TrimSpace(cfg.VoiceVerbosity))
	if cfg.VoiceVerbosity == "" {
		cfg.VoiceVerbosity = model.VoiceVerbosityAuto
	}
	if !model.ValidVoiceVerbosity(cfg.VoiceVerbosity) {
		return fmt.Errorf("invalid voiceVerbosity %q", cfg.VoiceVerbosity)
	}
	if err := normalizeVoiceProviders(&cfg.VoiceProviders); err != nil {
		return err
	}
	normalizeDirectLLM(&cfg.DirectLLM)
	cfg.CompanionModel = strings.TrimSpace(cfg.CompanionModel)
	if !IsValidCompanionModelID(cfg.CompanionModel) {
		return fmt.Errorf("invalid companionModel %q", cfg.CompanionModel)
	}
	if cfg.TaskReportMode == "" {
		cfg.TaskReportMode = model.TaskReportDispatched
	}
	if !model.ValidTaskReportMode(cfg.TaskReportMode) {
		return fmt.Errorf("invalid taskReportMode %q", cfg.TaskReportMode)
	}
	cfg.Scale = clampScale(cfg.Scale)
	cfg.BubbleScale = clampScale(cfg.BubbleScale)
	if cfg.BubbleScaleRatio <= 0 || math.IsNaN(cfg.BubbleScaleRatio) || math.IsInf(cfg.BubbleScaleRatio, 0) {
		cfg.BubbleScaleRatio = clampBubbleScaleRatio(cfg.BubbleScale / cfg.Scale)
	} else {
		cfg.BubbleScaleRatio = clampBubbleScaleRatio(cfg.BubbleScaleRatio)
	}
	if cfg.TTSIdleUnloadSec < 10 {
		cfg.TTSIdleUnloadSec = 10
	}
	cfg.STTBackend = strings.ToLower(strings.TrimSpace(cfg.STTBackend))
	if cfg.STTBackend == "" {
		cfg.STTBackend = model.STTBackendQwen3ASR
	}
	if !model.ValidSTTBackend(cfg.STTBackend) {
		return fmt.Errorf("invalid sttBackend %q", cfg.STTBackend)
	}
	if cfg.STTHotwords == nil {
		cfg.STTHotwords = model.DefaultSTTHotwords()
	} else {
		cleaned := make([]string, 0, len(cfg.STTHotwords))
		seen := make(map[string]struct{}, len(cfg.STTHotwords))
		for _, w := range cfg.STTHotwords {
			w = strings.TrimSpace(w)
			if w == "" {
				continue
			}
			key := strings.ToLower(w)
			if _, ok := seen[key]; ok {
				continue
			}
			seen[key] = struct{}{}
			cleaned = append(cleaned, w)
			if len(cleaned) >= 64 {
				break
			}
		}
		cfg.STTHotwords = cleaned
	}
	if cfg.STTSilenceTimeoutSec <= 0 {
		cfg.STTSilenceTimeoutSec = model.DefaultConfig().STTSilenceTimeoutSec
	}
	if cfg.STTSilenceTimeoutSec < 1.0 {
		cfg.STTSilenceTimeoutSec = 1.0
	}
	if cfg.STTSilenceTimeoutSec > 8.0 {
		cfg.STTSilenceTimeoutSec = 8.0
	}
	if cfg.STTFinalizeTimeoutSec <= 0 {
		cfg.STTFinalizeTimeoutSec = model.DefaultConfig().STTFinalizeTimeoutSec
	}
	if cfg.STTFinalizeTimeoutSec < 0.4 {
		cfg.STTFinalizeTimeoutSec = 0.4
	}
	if cfg.STTFinalizeTimeoutSec > 3.0 {
		cfg.STTFinalizeTimeoutSec = 3.0
	}
	cfg.SpeakerLockMode = model.NormalizeSpeakerLockMode(cfg.SpeakerLockMode)
	if cfg.SpeakerGuestWakeWords == nil {
		cfg.SpeakerGuestWakeWords = []string{}
	} else {
		cleaned := make([]string, 0, len(cfg.SpeakerGuestWakeWords))
		seen := make(map[string]struct{}, len(cfg.SpeakerGuestWakeWords))
		for _, w := range cfg.SpeakerGuestWakeWords {
			w = strings.TrimSpace(w)
			if w == "" {
				continue
			}
			key := strings.ToLower(w)
			if _, ok := seen[key]; ok {
				continue
			}
			seen[key] = struct{}{}
			cleaned = append(cleaned, w)
			if len(cleaned) >= 32 {
				break
			}
		}
		cfg.SpeakerGuestWakeWords = cleaned
	}
	if cfg.JealousyCooldownSec < 0 {
		cfg.JealousyCooldownSec = 0
	}
	if cfg.ApprovalTimeoutSec < 5 {
		cfg.ApprovalTimeoutSec = 5
	}
	if cfg.ApprovalTimeoutSec > 300 {
		cfg.ApprovalTimeoutSec = 300
	}
	if cfg.HideOnFullscreenApps == nil {
		cfg.HideOnFullscreenApps = []string{}
	}
	if cfg.HighRiskTools == nil {
		cfg.HighRiskTools = []string{}
	}
	if cfg.HighRiskPatterns == nil {
		cfg.HighRiskPatterns = []string{}
	}
	cfg.TopPillMode = strings.ToLower(strings.TrimSpace(cfg.TopPillMode))
	switch cfg.TopPillMode {
	case "abnormal", "hover", "hidden":
	default:
		cfg.TopPillMode = "abnormal"
	}
	cfg.ManualMood = strings.ToLower(strings.TrimSpace(cfg.ManualMood))
	switch cfg.ManualMood {
	case "", "off", "coding", "focus", "debug", "ai_sprint", "dnd",
		"eating", "coffee", "music", "boba", "late_night",
		"happy", "need_pet", "busy_grump", "sleepy":
	default:
		cfg.ManualMood = ""
	}
	cfg.BubblePosition = strings.ToLower(strings.TrimSpace(cfg.BubblePosition))
	switch cfg.BubblePosition {
	case "smart_vertical", "top", "bottom", "smart_side":
	default:
		cfg.BubblePosition = "smart_vertical"
	}
	cfg.FxLevel = strings.ToLower(strings.TrimSpace(cfg.FxLevel))
	switch cfg.FxLevel {
	case "minimal", "ambient", "off":
	default:
		cfg.FxLevel = "minimal"
	}
	cfg.MotionSpeed = strings.ToLower(strings.TrimSpace(cfg.MotionSpeed))
	switch cfg.MotionSpeed {
	case "calm", "lively", "fast":
	default:
		cfg.MotionSpeed = "lively"
	}
	if len(cfg.PackIdleMotions) > 0 {
		normalized := make(map[string]model.PackIdleMotionConfig, len(cfg.PackIdleMotions))
		for packID, raw := range cfg.PackIdleMotions {
			key := strings.TrimSpace(packID)
			if key == "" {
				continue
			}
			if !IsValidPackID(key) {
				return fmt.Errorf("invalid packId %q in packIdleMotions", key)
			}
			mode := strings.ToLower(strings.TrimSpace(raw.Mode))
			pin := strings.TrimSpace(raw.Pin)
			seen := make(map[string]bool, len(raw.Clips))
			clips := make([]string, 0, len(raw.Clips))
			for _, c := range raw.Clips {
				c = strings.TrimSpace(c)
				if c != "" && !seen[c] {
					seen[c] = true
					clips = append(clips, c)
				}
			}
			switch mode {
			case "pinned":
				if pin == "" {
					continue
				}
				normalized[key] = model.PackIdleMotionConfig{Mode: "pinned", Pin: pin, Clips: clips}
			case "carousel":
				if len(clips) == 0 {
					continue
				}
				normalized[key] = model.PackIdleMotionConfig{Mode: "carousel", Pin: pin, Clips: clips}
			default:
				continue
			}
		}
		cfg.PackIdleMotions = normalized
	}
	if len(cfg.PackClipSpeeds) > 0 {
		normalized := make(map[string]map[string]float64, len(cfg.PackClipSpeeds))
		for packID, clips := range cfg.PackClipSpeeds {
			key := strings.TrimSpace(packID)
			if key == "" || len(clips) == 0 {
				continue
			}
			if !IsValidPackID(key) {
				return fmt.Errorf("invalid packId %q in packClipSpeeds", key)
			}
			outClips := make(map[string]float64, len(clips))
			for clipID, spd := range clips {
				ck := strings.TrimSpace(clipID)
				if ck == "" || spd <= 0 || math.IsNaN(spd) || math.IsInf(spd, 0) {
					continue
				}
				outClips[ck] = math.Round(math.Max(0.5, math.Min(2.5, spd))*100) / 100
			}
			if len(outClips) > 0 {
				normalized[key] = outClips
			}
		}
		if len(normalized) > 0 {
			cfg.PackClipSpeeds = normalized
		} else {
			cfg.PackClipSpeeds = nil
		}
	}
	if normalized, err := normalizeClipListMap(cfg.PackSignatureClips, "packSignatureClips"); err != nil {
		return err
	} else {
		cfg.PackSignatureClips = normalized
	}
	if normalized, err := normalizeClipListMap(cfg.PackWorkMotions, "packWorkMotions"); err != nil {
		return err
	} else {
		cfg.PackWorkMotions = normalized
	}
	if normalized, err := normalizeClipListMap(cfg.PackBusyMotions, "packBusyMotions"); err != nil {
		return err
	} else {
		cfg.PackBusyMotions = normalized
	}
	if len(cfg.PackMotionPolicies) > 0 {
		normalized := make(map[string]model.PackMotionPolicy, len(cfg.PackMotionPolicies))
		for packID, raw := range cfg.PackMotionPolicies {
			key := strings.TrimSpace(packID)
			if key == "" {
				continue
			}
			if !IsValidPackID(key) {
				return fmt.Errorf("invalid packId %q in packMotionPolicies", key)
			}
			norm := normalizeMotionPolicy(raw)
			if !isDefaultMotionPolicy(norm) {
				normalized[key] = norm
			}
		}
		if len(normalized) > 0 {
			cfg.PackMotionPolicies = normalized
		} else {
			cfg.PackMotionPolicies = nil
		}
	}
	return nil
}

func normalizeMotionOrder(raw, fallback string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "seq", "srswor", "srswr":
		return strings.ToLower(strings.TrimSpace(raw))
	default:
		return fallback
	}
}

func normalizeMotionPace(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "relaxed":
		return "relaxed"
	default:
		return "once"
	}
}

func normalizeMotionPolicy(raw model.PackMotionPolicy) model.PackMotionPolicy {
	return model.PackMotionPolicy{
		IdleOrder:      normalizeMotionOrder(raw.IdleOrder, "srswor"),
		IdlePace:       normalizeMotionPace(raw.IdlePace),
		WorkOrder:      normalizeMotionOrder(raw.WorkOrder, "seq"),
		WorkPace:       normalizeMotionPace(raw.WorkPace),
		BusyOrder:      normalizeMotionOrder(raw.BusyOrder, "seq"),
		BusyPace:       normalizeMotionPace(raw.BusyPace),
		BusyFollowWork: raw.BusyFollowWork,
	}
}

func isDefaultMotionPolicy(p model.PackMotionPolicy) bool {
	return p.IdleOrder == "srswor" &&
		p.IdlePace == "once" &&
		p.WorkOrder == "seq" &&
		p.WorkPace == "once" &&
		p.BusyOrder == "seq" &&
		p.BusyPace == "once" &&
		!p.BusyFollowWork
}

func applyVoiceEndpointPatch(dst *model.VoiceProviderEndpointConfig, p *model.VoiceProviderEndpointPatch) {
	if p == nil {
		return
	}
	if p.Enabled != nil {
		dst.Enabled = *p.Enabled
	}
	if p.BaseURL != nil {
		dst.BaseURL = strings.TrimSpace(*p.BaseURL)
	}
	if p.APIKey != nil {
		k := strings.TrimSpace(*p.APIKey)
		// Preserve existing key if caller mistakenly echoes a masked placeholder like "sk-****1234".
		if !strings.Contains(k, "****") {
			dst.APIKey = k
		}
	}
	if p.AppID != nil {
		dst.AppID = strings.TrimSpace(*p.AppID)
	}
	if p.Model != nil {
		dst.Model = strings.TrimSpace(*p.Model)
	}
	if p.STTModel != nil {
		dst.STTModel = strings.TrimSpace(*p.STTModel)
	}
	if p.TTSModel != nil {
		dst.TTSModel = strings.TrimSpace(*p.TTSModel)
	}
	if p.VoiceID != nil {
		dst.VoiceID = strings.TrimSpace(*p.VoiceID)
	}
}

func applyVoiceProvidersPatch(dst *model.VoiceProvidersConfig, p *model.VoiceProvidersPatch) {
	if p == nil {
		return
	}
	if p.CloudEnabled != nil {
		dst.CloudEnabled = *p.CloudEnabled
	}
	if p.STTProvider != nil {
		dst.STTProvider = strings.ToLower(strings.TrimSpace(*p.STTProvider))
	}
	if p.TTSProvider != nil {
		dst.TTSProvider = strings.ToLower(strings.TrimSpace(*p.TTSProvider))
	}
	if p.FallbackToLocal != nil {
		dst.FallbackToLocal = *p.FallbackToLocal
	}
	applyVoiceEndpointPatch(&dst.Volcengine, p.Volcengine)
	applyVoiceEndpointPatch(&dst.DashScope, p.DashScope)
	applyVoiceEndpointPatch(&dst.Deepgram, p.Deepgram)
	applyVoiceEndpointPatch(&dst.OpenAICompatible, p.OpenAICompatible)
}

func applyDirectLLMPatch(dst *model.DirectLLMConfig, p *model.DirectLLMPatch) {
	if p == nil {
		return
	}
	if p.Enabled != nil {
		dst.Enabled = *p.Enabled
	}
	if p.BaseURL != nil {
		dst.BaseURL = strings.TrimSpace(*p.BaseURL)
	}
	if p.APIKey != nil {
		k := strings.TrimSpace(*p.APIKey)
		if !strings.Contains(k, "****") {
			dst.APIKey = k
		}
	}
	if p.Model != nil {
		dst.Model = strings.TrimSpace(*p.Model)
	}
}

func normalizeVoiceProviders(vp *model.VoiceProvidersConfig) error {
	vp.STTProvider = strings.ToLower(strings.TrimSpace(vp.STTProvider))
	if vp.STTProvider == "" {
		vp.STTProvider = model.VoiceProviderLocal
	}
	if !model.ValidVoiceSTTProvider(vp.STTProvider) {
		return fmt.Errorf("invalid voiceProviders.sttProvider %q", vp.STTProvider)
	}
	vp.TTSProvider = strings.ToLower(strings.TrimSpace(vp.TTSProvider))
	if vp.TTSProvider == "" {
		vp.TTSProvider = model.VoiceProviderLocal
	}
	if !model.ValidVoiceTTSProvider(vp.TTSProvider) {
		return fmt.Errorf("invalid voiceProviders.ttsProvider %q", vp.TTSProvider)
	}
	def := model.DefaultVoiceProvidersConfig()
	if vp.Volcengine.BaseURL == "" {
		vp.Volcengine.BaseURL = def.Volcengine.BaseURL
	}
	if vp.DashScope.BaseURL == "" {
		vp.DashScope.BaseURL = def.DashScope.BaseURL
	}
	if vp.Deepgram.BaseURL == "" {
		vp.Deepgram.BaseURL = def.Deepgram.BaseURL
	}
	if vp.OpenAICompatible.BaseURL == "" {
		vp.OpenAICompatible.BaseURL = def.OpenAICompatible.BaseURL
	}
	for _, ep := range []*model.VoiceProviderEndpointConfig{
		&vp.Volcengine, &vp.DashScope, &vp.Deepgram, &vp.OpenAICompatible,
	} {
		ep.Model = strings.TrimSpace(ep.Model)
		ep.STTModel = strings.TrimSpace(ep.STTModel)
		ep.TTSModel = strings.TrimSpace(ep.TTSModel)
	}
	return nil
}

func normalizeDirectLLM(d *model.DirectLLMConfig) {
	d.BaseURL = strings.TrimRight(strings.TrimSpace(d.BaseURL), "/")
	d.Model = strings.TrimSpace(d.Model)
	d.APIKey = strings.TrimSpace(d.APIKey)
}

func clampScale(v float64) float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) || v <= 0 {
		return 1.0
	}
	if v < 0.6 {
		v = 0.6
	}
	if v > 2.0 {
		v = 2.0
	}
	return math.Round(v*100) / 100
}

func clampBubbleScaleRatio(r float64) float64 {
	if math.IsNaN(r) || math.IsInf(r, 0) || r <= 0 {
		return 1.0
	}
	if r < 0.30 {
		r = 0.30
	}
	if r > 3.35 {
		r = 3.35
	}
	return math.Round(r*1000) / 1000
}

func scaleBubbleByRatio(scale, ratio float64) float64 {
	return clampScale(clampScale(scale) * clampBubbleScaleRatio(ratio))
}

func applyClipListPatch(dst map[string][]string, patch map[string][]string) {
	for packID, clips := range patch {
		key := strings.TrimSpace(packID)
		if key == "" {
			continue
		}
		if len(clips) == 0 {
			delete(dst, key)
			continue
		}
		seen := make(map[string]bool, len(clips))
		cleaned := make([]string, 0, len(clips))
		for _, c := range clips {
			ck := strings.TrimSpace(c)
			if ck != "" && !seen[ck] {
				seen[ck] = true
				cleaned = append(cleaned, ck)
			}
		}
		if len(cleaned) == 0 {
			delete(dst, key)
		} else {
			dst[key] = cleaned
		}
	}
}

func normalizeClipListMap(src map[string][]string, fieldName string) (map[string][]string, error) {
	if len(src) == 0 {
		return nil, nil
	}
	normalized := make(map[string][]string, len(src))
	for packID, clips := range src {
		key := strings.TrimSpace(packID)
		if key == "" || len(clips) == 0 {
			continue
		}
		if !IsValidPackID(key) {
			return nil, fmt.Errorf("invalid packId %q in %s", key, fieldName)
		}
		seen := make(map[string]bool, len(clips))
		out := make([]string, 0, len(clips))
		for _, c := range clips {
			ck := strings.TrimSpace(c)
			if ck != "" && !seen[ck] {
				seen[ck] = true
				out = append(out, ck)
			}
		}
		if len(out) > 0 {
			normalized[key] = out
		}
	}
	if len(normalized) == 0 {
		return nil, nil
	}
	return normalized, nil
}

func cloneClipListMap(src map[string][]string) map[string][]string {
	if len(src) == 0 {
		return nil
	}
	cloned := make(map[string][]string, len(src))
	for pid, clips := range src {
		if len(clips) == 0 {
			continue
		}
		cloned[pid] = append([]string{}, clips...)
	}
	if len(cloned) == 0 {
		return nil
	}
	return cloned
}

func cloneConfig(c model.Config) model.Config {
	c.STTHotwords = append([]string{}, c.STTHotwords...)
	c.SpeakerGuestWakeWords = append([]string{}, c.SpeakerGuestWakeWords...)
	c.HideOnFullscreenApps = append([]string{}, c.HideOnFullscreenApps...)
	c.HighRiskTools = append([]string{}, c.HighRiskTools...)
	c.HighRiskPatterns = append([]string{}, c.HighRiskPatterns...)
	if len(c.PackIdleMotions) > 0 {
		cloned := make(map[string]model.PackIdleMotionConfig, len(c.PackIdleMotions))
		for k, v := range c.PackIdleMotions {
			cloned[k] = model.PackIdleMotionConfig{
				Mode:  v.Mode,
				Pin:   v.Pin,
				Clips: append([]string{}, v.Clips...),
			}
		}
		c.PackIdleMotions = cloned
	} else {
		c.PackIdleMotions = nil
	}
	if len(c.PackClipSpeeds) > 0 {
		cloned := make(map[string]map[string]float64, len(c.PackClipSpeeds))
		for pid, clips := range c.PackClipSpeeds {
			if len(clips) == 0 {
				continue
			}
			cm := make(map[string]float64, len(clips))
			for ck, v := range clips {
				cm[ck] = v
			}
			cloned[pid] = cm
		}
		if len(cloned) > 0 {
			c.PackClipSpeeds = cloned
		} else {
			c.PackClipSpeeds = nil
		}
	} else {
		c.PackClipSpeeds = nil
	}
	c.PackSignatureClips = cloneClipListMap(c.PackSignatureClips)
	c.PackWorkMotions = cloneClipListMap(c.PackWorkMotions)
	c.PackBusyMotions = cloneClipListMap(c.PackBusyMotions)
	if len(c.PackMotionPolicies) > 0 {
		cloned := make(map[string]model.PackMotionPolicy, len(c.PackMotionPolicies))
		for pid, pol := range c.PackMotionPolicies {
			cloned[pid] = pol
		}
		c.PackMotionPolicies = cloned
	} else {
		c.PackMotionPolicies = nil
	}
	return c
}

func writeAtomic(path string, cfg model.Config) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("mkdir %s: %w", dir, err)
	}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')

	tmp, err := os.CreateTemp(dir, ".config-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Chmod(0o600); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		if runtime.GOOS == "windows" {
			_ = os.Remove(path)
			if err2 := os.Rename(tmpName, path); err2 != nil {
				_ = os.Remove(tmpName)
				return err2
			}
			return nil
		}
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}
