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

// IsValidPackID reports whether packID matches ^[a-zA-Z0-9_-]+$ (no path separators or traversal).
func IsValidPackID(packID string) bool {
	return validPackIDPattern.MatchString(packID)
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
	isLegacyConfig := patch.ApprovalEnabled == nil
	if isLegacyConfig {
		// One-time migration off the old forced-background default; once persisted with approvalEnabled,
		// any future explicit user toggle of sceneBackground is preserved.
		next.SceneBackground = false
	}
	sanitized := sanitizeLoadedConfig(&next)
	if err := validateAndNormalize(&next); err != nil {
		// Fall back to defaults on invalid persisted IDs rather than failing startup.
		if !IsValidPackID(next.PackID) {
			next.PackID = model.DefaultConfig().PackID
		}
		if !personas.Valid(next.PersonaID) {
			next.PersonaID = model.DefaultConfig().PersonaID
		}
		if !voices.Valid(next.VoiceID) {
			next.VoiceID = model.DefaultConfig().VoiceID
		}
	}
	s.cfg = next
	if isLegacyConfig || sanitized {
		_ = writeAtomic(s.path, next)
	}
	return nil
}

func applyPatch(cfg *model.Config, p model.ConfigPatch) {
	if p.PackID != nil && *p.PackID != "" {
		cfg.PackID = *p.PackID
	}
	if p.RuntimeMode != nil {
		mode := model.NormalizeRuntimeMode(*p.RuntimeMode)
		cfg.RuntimeMode = mode
		if p.TTSEnabled == nil {
			cfg.TTSEnabled = (mode != model.RuntimeModeMinimal)
		}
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
		for packID, clips := range *p.PackSignatureClips {
			key := strings.TrimSpace(packID)
			if key == "" {
				continue
			}
			// Empty slice clears custom signature override (resets to pack.json default).
			if len(clips) == 0 {
				delete(cfg.PackSignatureClips, key)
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
				delete(cfg.PackSignatureClips, key)
			} else {
				cfg.PackSignatureClips[key] = cleaned
			}
		}
	}
	if p.BubbleScaleLinked != nil {
		cfg.BubbleScaleLinked = *p.BubbleScaleLinked
	}
	if p.Scale != nil {
		cfg.Scale = *p.Scale
		if cfg.BubbleScaleLinked && p.BubbleScale == nil {
			cfg.BubbleScale = cfg.Scale
		}
	}
	if p.BubbleScale != nil {
		cfg.BubbleScale = *p.BubbleScale
		if p.BubbleScaleLinked == nil && math.Abs(cfg.BubbleScale-cfg.Scale) > 0.005 {
			cfg.BubbleScaleLinked = false
		}
	} else if p.BubbleScaleLinked != nil && *p.BubbleScaleLinked {
		cfg.BubbleScale = cfg.Scale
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
	if p.AutoMatchPackPersona != nil {
		cfg.AutoMatchPackPersona = *p.AutoMatchPackPersona
	}
	if p.TTSEnabled != nil {
		cfg.TTSEnabled = *p.TTSEnabled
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
	if p.ControlEnabled != nil {
		cfg.ControlEnabled = *p.ControlEnabled
	}
	if p.ControlPeekabooEnabled != nil {
		cfg.ControlPeekabooEnabled = *p.ControlPeekabooEnabled
	}
	if p.ControlPolicies != nil {
		if cfg.ControlPolicies == nil {
			cfg.ControlPolicies = model.DefaultControlPolicies()
		}
		for k, v := range *p.ControlPolicies {
			key := strings.ToLower(strings.TrimSpace(k))
			val := strings.ToLower(strings.TrimSpace(v))
			switch key {
			case "open_app", "close_app", "close_tab", "open_url", "web_search", "send_message", "desktop_read", "desktop_act":
				if val == "allow" || val == "confirm" || val == "deny" {
					cfg.ControlPolicies[key] = val
				}
			}
		}
	}
	if p.ControlAppAllowlist != nil {
		cfg.ControlAppAllowlist = cleanStringList(*p.ControlAppAllowlist, 64)
	}
	if p.ControlAppDenylist != nil {
		cfg.ControlAppDenylist = cleanStringList(*p.ControlAppDenylist, 64)
	}
	if p.ControlDomainDenylist != nil {
		cfg.ControlDomainDenylist = cleanStringList(*p.ControlDomainDenylist, 64)
	}
	if p.ControlMsgAutoSend != nil {
		cfg.ControlMsgAutoSend = *p.ControlMsgAutoSend
	}
	if p.ControlMsgRateLimitPerMin != nil {
		cfg.ControlMsgRateLimitPerMin = *p.ControlMsgRateLimitPerMin
	}
}

func cleanStringList(in []string, maxItems int) []string {
	seen := make(map[string]struct{}, len(in))
	out := make([]string, 0, len(in))
	for _, raw := range in {
		s := strings.TrimSpace(raw)
		if s == "" {
			continue
		}
		key := strings.ToLower(s)
		if _, ok := seen[key]; ok {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, s)
		if maxItems > 0 && len(out) >= maxItems {
			break
		}
	}
	return out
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
	if cfg.RuntimeMode == model.RuntimeModeMinimal {
		cfg.TTSEnabled = false
	}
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
	if cfg.TaskReportMode == "" {
		cfg.TaskReportMode = model.TaskReportDispatched
	}
	if !model.ValidTaskReportMode(cfg.TaskReportMode) {
		return fmt.Errorf("invalid taskReportMode %q", cfg.TaskReportMode)
	}
	if cfg.Scale < 0.6 {
		cfg.Scale = 0.6
	}
	if cfg.Scale > 2.0 {
		cfg.Scale = 2.0
	}
	if cfg.BubbleScale < 0.6 {
		cfg.BubbleScale = 0.6
	}
	if cfg.BubbleScale > 2.0 {
		cfg.BubbleScale = 2.0
	}
	if cfg.BubbleScaleLinked {
		cfg.BubbleScale = cfg.Scale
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
	defaultsPol := model.DefaultControlPolicies()
	if cfg.ControlPolicies == nil {
		cfg.ControlPolicies = defaultsPol
	} else {
		normPol := make(map[string]string, len(defaultsPol))
		for k, defVal := range defaultsPol {
			val := strings.ToLower(strings.TrimSpace(cfg.ControlPolicies[k]))
			switch val {
			case "allow", "confirm", "deny":
				normPol[k] = val
			default:
				normPol[k] = defVal
			}
		}
		cfg.ControlPolicies = normPol
	}
	if cfg.ControlAppAllowlist == nil {
		cfg.ControlAppAllowlist = []string{}
	}
	if cfg.ControlAppDenylist == nil {
		cfg.ControlAppDenylist = []string{}
	}
	if cfg.ControlDomainDenylist == nil {
		cfg.ControlDomainDenylist = []string{}
	}
	if cfg.ControlMsgRateLimitPerMin <= 0 {
		cfg.ControlMsgRateLimitPerMin = model.DefaultConfig().ControlMsgRateLimitPerMin
	}
	if cfg.ControlMsgRateLimitPerMin > 30 {
		cfg.ControlMsgRateLimitPerMin = 30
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
	if len(cfg.PackSignatureClips) > 0 {
		normalized := make(map[string][]string, len(cfg.PackSignatureClips))
		for packID, clips := range cfg.PackSignatureClips {
			key := strings.TrimSpace(packID)
			if key == "" || len(clips) == 0 {
				continue
			}
			if !IsValidPackID(key) {
				return fmt.Errorf("invalid packId %q in packSignatureClips", key)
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
		if len(normalized) > 0 {
			cfg.PackSignatureClips = normalized
		} else {
			cfg.PackSignatureClips = nil
		}
	}
	return nil
}

func cloneConfig(c model.Config) model.Config {
	c.STTHotwords = append([]string{}, c.STTHotwords...)
	c.HideOnFullscreenApps = append([]string{}, c.HideOnFullscreenApps...)
	c.HighRiskTools = append([]string{}, c.HighRiskTools...)
	c.HighRiskPatterns = append([]string{}, c.HighRiskPatterns...)
	c.ControlAppAllowlist = append([]string{}, c.ControlAppAllowlist...)
	c.ControlAppDenylist = append([]string{}, c.ControlAppDenylist...)
	c.ControlDomainDenylist = append([]string{}, c.ControlDomainDenylist...)
	if len(c.ControlPolicies) > 0 {
		cp := make(map[string]string, len(c.ControlPolicies))
		for k, v := range c.ControlPolicies {
			cp[k] = v
		}
		c.ControlPolicies = cp
	} else {
		c.ControlPolicies = model.DefaultControlPolicies()
	}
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
	if len(c.PackSignatureClips) > 0 {
		cloned := make(map[string][]string, len(c.PackSignatureClips))
		for pid, clips := range c.PackSignatureClips {
			if len(clips) == 0 {
				continue
			}
			cloned[pid] = append([]string{}, clips...)
		}
		if len(cloned) > 0 {
			c.PackSignatureClips = cloned
		} else {
			c.PackSignatureClips = nil
		}
	} else {
		c.PackSignatureClips = nil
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
	return os.Rename(tmpName, path)
}
