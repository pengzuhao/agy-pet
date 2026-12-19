package state

import (
	"errors"
	"sort"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
)

// 6-level strict priority hierarchy for Contract v3 Plan B ("灵动伴侣版"):
//
//	1: AGY Approval > 2: Voice Dialogue/Speaking > 3: AGY Working/Thinking
//	> 4: Urgent Hardware Alert (battery_critical / overheat / thermal_throttle / offline)
//	> 5: Normal Environment Reaction > 6: Idle / Sleeping
const (
	PriorityApproval       = 1
	PrioritySpeaking       = 2
	PriorityWorking        = 3
	PriorityUrgentAlert    = 4
	PriorityNormalReaction = 5
	PriorityIdleSleep      = 6
)

// ValidSystemCategories lists the 5 individual system reminder categories.
var ValidSystemCategories = []string{"perf", "power", "network", "wellness", "scene"}

// ErrInvalidSnoozeCategory is returned when POST /api/system/snooze receives an unknown category.
var ErrInvalidSnoozeCategory = errors.New("invalid snooze category: expected perf|power|network|wellness|scene|all")

type systemEventSpec struct {
	Category    string // perf | power | network | wellness | scene
	Priority    int    // PriorityUrgentAlert (4) | PriorityNormalReaction (5)
	SilentDND   bool   // true for "meeting": zero audio, zero intrusive popup bubble
	ClearsAlert bool   // true for recovery events (power_plugged, battery_full, network_restored)
	TargetState model.PetState
	Emotion     model.Emotion
	Mood        string
	Effect      string
	Cue         model.Cue // non-empty ONLY on Level-4 urgent alerts (never wakes heavy TTS)
	Cooldown    time.Duration
	TTLMs       int
	FallbackDur time.Duration
}

var systemEventSpecs = map[string]systemEventSpec{
	// --- 1. Performance & Thermal (perf) ---
	"overheat": {
		Category:    "perf",
		Priority:    PriorityUrgentAlert,
		TargetState: model.StateError,
		Emotion:     model.EmotionWorried,
		Mood:        "overheat",
		Effect:      "overheat",
		Cue:         model.CueAlert,
		Cooldown:    8 * time.Minute,
		TTLMs:       9000,
		FallbackDur: 8 * time.Second,
	},
	"thermal_throttle": {
		Category:    "perf",
		Priority:    PriorityUrgentAlert,
		TargetState: model.StateError,
		Emotion:     model.EmotionWorried,
		Mood:        "overheat",
		Effect:      "overheat",
		Cue:         model.CueAlert,
		Cooldown:    10 * time.Minute,
		TTLMs:       8500,
		FallbackDur: 8 * time.Second,
	},
	"mem_stress": {
		Category:    "perf",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateError,
		Emotion:     model.EmotionWorried,
		Mood:        "mem_stress",
		Effect:      "overheat",
		Cue:         "",
		Cooldown:    10 * time.Minute,
		TTLMs:       9000,
		FallbackDur: 8 * time.Second,
	},
	"swap_stress": {
		Category:    "perf",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateError,
		Emotion:     model.EmotionWorried,
		Mood:        "mem_stress",
		Effect:      "overheat",
		Cue:         "",
		Cooldown:    10 * time.Minute,
		TTLMs:       9000,
		FallbackDur: 8 * time.Second,
	},

	// --- 2. Power, Network & Peripherals (power / network) ---
	"low_battery": {
		Category:    "power",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateError,
		Emotion:     model.EmotionWorried,
		Mood:        "low_battery",
		Effect:      "low_battery",
		Cue:         "",
		Cooldown:    12 * time.Minute,
		TTLMs:       8500,
		FallbackDur: 8 * time.Second,
	},
	"battery_critical": {
		Category:    "power",
		Priority:    PriorityUrgentAlert,
		TargetState: model.StateError,
		Emotion:     model.EmotionWorried,
		Mood:        "low_battery",
		Effect:      "low_battery",
		Cue:         model.CueAlert,
		Cooldown:    5 * time.Minute,
		TTLMs:       10000,
		FallbackDur: 9 * time.Second,
	},
	"power_plugged": {
		Category:    "power",
		Priority:    PriorityNormalReaction,
		ClearsAlert: true,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "charging",
		Effect:      "charging",
		Cue:         "",
		Cooldown:    15 * time.Second,
		TTLMs:       4800,
		FallbackDur: 5 * time.Second,
	},
	"power_unplugged": {
		Category:    "power",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateIdle,
		Emotion:     model.EmotionNeutral,
		Mood:        "normal",
		Effect:      "sparkle",
		Cue:         "",
		Cooldown:    20 * time.Second,
		TTLMs:       4500,
		FallbackDur: 0,
	},
	"battery_full": {
		Category:    "power",
		Priority:    PriorityNormalReaction,
		ClearsAlert: true,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "charging",
		Effect:      "charging",
		Cue:         "",
		Cooldown:    30 * time.Minute,
		TTLMs:       5500,
		FallbackDur: 6 * time.Second,
	},
	"offline": {
		Category:    "network",
		Priority:    PriorityUrgentAlert,
		TargetState: model.StateError,
		Emotion:     model.EmotionWorried,
		Mood:        "offline",
		Effect:      "offline",
		Cue:         model.CueError,
		Cooldown:    2 * time.Minute,
		TTLMs:       8000,
		FallbackDur: 7 * time.Second,
	},
	"network_restored": {
		Category:    "network",
		Priority:    PriorityNormalReaction,
		ClearsAlert: true,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "normal",
		Effect:      "happy",
		Cue:         "",
		Cooldown:    30 * time.Second,
		TTLMs:       4500,
		FallbackDur: 5 * time.Second,
	},
	"headphones_connected": {
		Category:    "power",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "music",
		Effect:      "music",
		Cue:         "",
		Cooldown:    45 * time.Second,
		TTLMs:       5200,
		FallbackDur: 5 * time.Second,
	},
	"display_connected": {
		Category:    "power",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "normal",
		Effect:      "sparkle",
		Cue:         "",
		Cooldown:    1 * time.Minute,
		TTLMs:       5200,
		FallbackDur: 5 * time.Second,
	},

	// --- 3. Wellness & Desktop Scenes (wellness / scene) ---
	"wake_greeting": {
		Category:    "wellness",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "normal",
		Effect:      "happy",
		Cue:         "",
		Cooldown:    5 * time.Minute,
		TTLMs:       6000,
		FallbackDur: 6 * time.Second,
	},
	"welcome_back": {
		Category:    "wellness",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "normal",
		Effect:      "happy",
		Cue:         "",
		Cooldown:    15 * time.Minute,
		TTLMs:       6000,
		FallbackDur: 6 * time.Second,
	},
	"wellness": {
		Category:    "wellness",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateIdle,
		Emotion:     model.EmotionShy,
		Mood:        "wellness",
		Effect:      "wellness",
		Cue:         "",
		Cooldown:    75 * time.Minute,
		TTLMs:       9500,
		FallbackDur: 0,
	},
	"late_night": {
		Category:    "wellness",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateSleeping,
		Emotion:     model.EmotionSleepy,
		Mood:        "wellness",
		Effect:      "sparkle",
		Cue:         "",
		Cooldown:    90 * time.Minute,
		TTLMs:       9500,
		FallbackDur: 8 * time.Second,
	},
	"meeting": {
		Category:    "scene",
		Priority:    PriorityNormalReaction,
		SilentDND:   true, // Enforces ZERO audio & ZERO intrusive popup bubble!
		TargetState: model.StateIdle,
		Emotion:     model.EmotionNeutral,
		Mood:        "meeting",
		Effect:      "",
		Cue:         "",
		Cooldown:    0,
		TTLMs:       0,
		FallbackDur: 0,
	},
	"music": {
		Category:    "scene",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "music",
		Effect:      "music",
		Cue:         "",
		Cooldown:    20 * time.Minute,
		TTLMs:       5200,
		FallbackDur: 5 * time.Second,
	},
	"coding_focus": {
		Category:    "scene",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateIdle,
		Emotion:     model.EmotionNeutral,
		Mood:        "normal",
		Effect:      "sparkle",
		Cue:         "",
		Cooldown:    25 * time.Minute,
		TTLMs:       5000,
		FallbackDur: 0,
	},
	"video_chill": {
		Category:    "scene",
		Priority:    PriorityNormalReaction,
		TargetState: model.StateHappy,
		Emotion:     model.EmotionHappy,
		Mood:        "normal",
		Effect:      "sparkle",
		Cue:         "",
		Cooldown:    25 * time.Minute,
		TTLMs:       5000,
		FallbackDur: 5 * time.Second,
	},
}

func isValidSystemCategory(cat string) bool {
	switch cat {
	case "perf", "power", "network", "wellness", "scene":
		return true
	default:
		return false
	}
}

func isCategoryEnabled(cfg model.Config, category string) bool {
	if !cfg.SystemMonitorEnabled {
		return false
	}
	switch category {
	case "perf":
		return cfg.MonitorPerfEnabled
	case "power":
		return cfg.MonitorPowerEnabled
	case "network":
		return cfg.MonitorNetworkEnabled
	case "wellness":
		return cfg.MonitorWellnessEnabled
	case "scene":
		return cfg.MonitorSceneEnabled
	default:
		return true
	}
}

func buildSystemActions(category string) []string {
	if category == "perf" {
		return []string{"top_procs", "snooze_1h", "dismiss"}
	}
	return []string{"snooze_1h", "dismiss"}
}

// CurrentPriority returns the pet's current 1..6 priority level.
func (m *Machine) CurrentPriority() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.currentPriorityLocked()
}

func (m *Machine) currentPriorityLocked() int {
	if m.petState == model.StateApproval || m.approval != nil {
		return PriorityApproval
	}
	if m.petState == model.StateSpeaking {
		return PrioritySpeaking
	}
	if m.petState == model.StateThinking || m.petState == model.StateWorking || len(m.sessions) > 0 {
		return PriorityWorking
	}
	if m.petState == model.StateError {
		return PriorityUrgentAlert
	}
	if m.petState == model.StateHappy || m.petState == model.StateJealous {
		return PriorityNormalReaction
	}
	return PriorityIdleSleep
}

func (m *Machine) activeSnoozedCategoriesLocked(now time.Time) []string {
	out := make([]string, 0, len(m.categorySnoozeUntil))
	for cat, until := range m.categorySnoozeUntil {
		if now.Before(until) {
			out = append(out, cat)
		} else {
			delete(m.categorySnoozeUntil, cat)
		}
	}
	sort.Strings(out)
	return out
}

// SnoozeSystemCategory silences a system reminder category ("perf"|"power"|"network"|"wellness"|"scene"|"all")
// for dur (defaults to 1h), broadcasts the updated StateSnapshot, and returns (until, activeSnoozedCategories, nil).
func (m *Machine) SnoozeSystemCategory(category string, dur time.Duration) (time.Time, []string, error) {
	category = strings.ToLower(strings.TrimSpace(category))
	if dur <= 0 {
		dur = 3600 * time.Second
	}
	if category != "all" && !isValidSystemCategory(category) {
		return time.Time{}, nil, ErrInvalidSnoozeCategory
	}

	m.mu.Lock()
	if m.categorySnoozeUntil == nil {
		m.categorySnoozeUntil = make(map[string]time.Time)
	}
	until := m.now().Add(dur)
	if category == "all" {
		for _, c := range ValidSystemCategories {
			m.categorySnoozeUntil[c] = until
		}
	} else {
		m.categorySnoozeUntil[category] = until
	}
	snap := m.snapshotLocked()
	snoozed := append([]string{}, snap.SnoozedCategories...)
	m.mu.Unlock()

	m.hub.Broadcast("state", snap)
	return until, snoozed, nil
}

// SnoozeSystemEvent temporarily silences reminders for a specific system event type (or category name).
func (m *Machine) SnoozeSystemEvent(eventType string, dur time.Duration) time.Time {
	raw := strings.ToLower(strings.TrimSpace(eventType))
	if dur <= 0 {
		dur = 60 * time.Minute
	}
	if raw == "all" || isValidSystemCategory(raw) {
		until, _, _ := m.SnoozeSystemCategory(raw, dur)
		return until
	}
	canonical := personas.CanonicalSystemEvent(raw)

	m.mu.Lock()
	if m.systemSnoozeUntil == nil {
		m.systemSnoozeUntil = make(map[string]time.Time)
	}
	until := m.now().Add(dur)
	m.systemSnoozeUntil[raw] = until
	m.systemSnoozeUntil[canonical] = until
	snap := m.snapshotLocked()
	m.mu.Unlock()

	m.hub.Broadcast("state", snap)
	return until
}

// HandleSystemEvent arbitrates a macOS system state transition against the 6-level FSM priority hierarchy,
// category switches, category/event snoozes, meeting DND, and cooldowns, then broadcasts bubble/state.
func (m *Machine) HandleSystemEvent(req model.SystemEventRequest) model.SystemEventResult {
	rawEventType := strings.ToLower(strings.TrimSpace(req.EventType))
	canonicalEv := personas.CanonicalSystemEvent(rawEventType)
	spec, ok := systemEventSpecs[canonicalEv]
	if !ok {
		return model.SystemEventResult{
			OK:        false,
			EventType: rawEventType,
			Reason:    "unknown_event_type",
		}
	}

	cfg := m.cfgStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	now := m.now()

	m.mu.Lock()
	m.recordSystemEventLocked(canonicalEv, req, spec.Mood, now)
	curPrio := m.currentPriorityLocked()

	// Priority Level 1: Never interrupt or cover a pending high-risk AGY approval dialog.
	if curPrio == PriorityApproval {
		st := m.petState
		m.mu.Unlock()
		return model.SystemEventResult{
			OK:         true,
			EventType:  rawEventType,
			Category:   spec.Category,
			Priority:   spec.Priority,
			State:      st,
			Mood:       spec.Mood,
			Suppressed: true,
			Reason:     "approval_pending",
		}
	}

	// Special quiet DND handling for "meeting": enforce ZERO audio and ZERO intrusive popup bubble!
	if spec.SilentDND {
		if !req.Force && !isCategoryEnabled(cfg, spec.Category) {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Suppressed: true,
				Reason:     "disabled",
			}
		}
		m.meetingLatch = true
		if m.systemSnap != nil {
			m.systemSnap.InMeeting = true
			m.systemSnap.Mood = "meeting"
		}
		if curPrio >= PriorityNormalReaction && !m.showcaseActive {
			m.petState = model.StateIdle
			m.cancelFallbackLocked()
			m.resetSleepTimerLocked()
		}
		st := m.petState
		snap := m.snapshotLocked()
		m.mu.Unlock()

		// Broadcast updated state snapshot (for top-pill "🤫 开会静音中") WITHOUT broadcasting any bubble or audio!
		m.hub.Broadcast("state", snap)
		return model.SystemEventResult{
			OK:        true,
			EventType: rawEventType,
			Category:  spec.Category,
			Priority:  spec.Priority,
			State:     st,
			Mood:      "meeting",
			Bubble:    nil,
			Cue:       "",
		}
	}

	inMeeting := req.InMeeting || m.meetingLatch

	// Respect category switches, showcase, meeting DND, category/event snooze, cooldown, and 6-level priority unless Force=true.
	if !req.Force {
		if !isCategoryEnabled(cfg, spec.Category) {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Suppressed: true,
				Reason:     "disabled",
			}
		}
		if m.showcaseActive {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Suppressed: true,
				Reason:     "showcase_active",
			}
		}
		if inMeeting {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Mood:       "meeting",
				Suppressed: true,
				Reason:     "in_meeting",
			}
		}
		if until, snoozed := m.categorySnoozeUntil[spec.Category]; snoozed && now.Before(until) {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Mood:       spec.Mood,
				Suppressed: true,
				Reason:     "snoozed",
			}
		}
		if until, snoozed := m.systemSnoozeUntil[canonicalEv]; snoozed && now.Before(until) {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Mood:       spec.Mood,
				Suppressed: true,
				Reason:     "snoozed",
			}
		}
		if until, snoozed := m.systemSnoozeUntil[rawEventType]; snoozed && now.Before(until) {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Mood:       spec.Mood,
				Suppressed: true,
				Reason:     "snoozed",
			}
		}
		if spec.Cooldown > 0 {
			if lastAt, exists := m.lastSystemAt[canonicalEv]; exists && now.Sub(lastAt) < spec.Cooldown {
				st := m.petState
				m.mu.Unlock()
				return model.SystemEventResult{
					OK:         true,
					EventType:  rawEventType,
					Category:   spec.Category,
					Priority:   spec.Priority,
					State:      st,
					Mood:       spec.Mood,
					Suppressed: true,
					Reason:     "cooldown",
				}
			}
		}
		// 6-level priority arbitration: when pet is in Level 1 (Approval), Level 2 (Speaking), or Level 3 (Working),
		// silently ignore all Level 5 normal environment reactions so they never steal the spotlight.
		if curPrio <= PriorityWorking && spec.Priority >= PriorityNormalReaction {
			st := m.petState
			m.mu.Unlock()
			return model.SystemEventResult{
				OK:         true,
				EventType:  rawEventType,
				Category:   spec.Category,
				Priority:   spec.Priority,
				State:      st,
				Mood:       spec.Mood,
				Suppressed: true,
				Reason:     "busy",
			}
		}
	} else if m.showcaseActive {
		m.stopShowcaseLocked()
	}

	if m.lastSystemAt == nil {
		m.lastSystemAt = make(map[string]time.Time)
	}
	if !req.Force {
		m.lastSystemAt[canonicalEv] = now
	}

	topProc := resolveRequestTopProcess(req)
	detail := strings.TrimSpace(req.Detail)
	if canonicalEv == "wake_greeting" && detail == "" {
		detail = personas.WakeGreetingForTime(now)
	}
	text := p.FormatSystemEventLineWithProc(canonicalEv, detail, topProc, cfg.UserNickname)

	em := spec.Emotion
	if em == "" {
		em = p.EmotionForState(spec.TargetState)
	}

	nextState := spec.TargetState
	if curPrio <= PriorityWorking && !req.Force {
		// Preserve higher-priority Level 2/3 state (speaking/working/thinking); only show the urgent Level 4 warning bubble.
		nextState = m.petState
	} else if curPrio == PriorityUrgentAlert && spec.Priority > PriorityUrgentAlert && !spec.ClearsAlert && !req.Force {
		// Keep active Level 4 alert state visually intact during ambient Level 5 reactions.
		nextState = m.petState
	} else if spec.TargetState != "" {
		m.petState = spec.TargetState
		if spec.FallbackDur > 0 && spec.TargetState != model.StateIdle {
			m.scheduleFallbackLocked(spec.FallbackDur, spec.TargetState)
		} else if spec.TargetState == model.StateIdle {
			m.cancelFallbackLocked()
			m.resetSleepTimerLocked()
		}
		if spec.TargetState != model.StateSleeping {
			m.cancelSleepTimerLocked()
		}
	}

	b := m.newBubbleLocked(text, em, spec.TTLMs, "system")
	b.SystemEvent = rawEventType
	b.Category = spec.Category
	b.Actions = buildSystemActions(spec.Category)
	m.bubble = b
	snap := m.snapshotLocked()
	m.mu.Unlock()

	m.hub.Broadcast("bubble", b)
	m.hub.Broadcast("state", snap)

	// System events NEVER wake heavy TTS; only urgent Level 4 events emit a light WAV cue
	// when not in meeting, not actively speaking a voice turn, and sound/TTS are enabled.
	cue := spec.Cue
	if spec.Priority != PriorityUrgentAlert || !cfg.TTSEnabled || !cfg.MonitorSoundEnabled || inMeeting || curPrio == PrioritySpeaking {
		cue = ""
	}
	return model.SystemEventResult{
		OK:        true,
		EventType: rawEventType,
		Category:  spec.Category,
		Priority:  spec.Priority,
		State:     nextState,
		Mood:      spec.Mood,
		Effect:    spec.Effect,
		Bubble:    b,
		Cue:       cue,
	}
}

func resolveRequestTopProcess(req model.SystemEventRequest) string {
	if p := strings.TrimSpace(req.TopProcess); p != "" {
		return p
	}
	if p := strings.TrimSpace(req.Proc); p != "" {
		return p
	}
	if req.Snapshot != nil {
		if p := strings.TrimSpace(req.Snapshot.TopProcess); p != "" {
			return p
		}
	}
	return ""
}

func (m *Machine) recordSystemEventLocked(canonicalEv string, req model.SystemEventRequest, mood string, now time.Time) {
	if m.systemSnap == nil {
		m.systemSnap = &model.SystemSnapshot{}
	}
	if req.Snapshot != nil {
		mergeSystemSnapshot(m.systemSnap, *req.Snapshot)
		if !req.Snapshot.InMeeting && !req.InMeeting && canonicalEv != "meeting" {
			m.meetingLatch = false
		}
	}
	if !req.InMeeting && (canonicalEv == "music" || canonicalEv == "coding_focus" || canonicalEv == "video_chill") {
		m.meetingLatch = false
	}
	m.systemSnap.InMeeting = req.InMeeting || canonicalEv == "meeting" || m.meetingLatch
	if topProc := resolveRequestTopProcess(req); topProc != "" {
		m.systemSnap.TopProcess = topProc
	}
	if mood != "" {
		m.systemSnap.Mood = mood
	}
	if !req.Force {
		m.systemSnap.LastEventType = canonicalEv
		if strings.TrimSpace(req.Detail) != "" {
			m.systemSnap.LastDetail = strings.TrimSpace(req.Detail)
		}
	}
	switch canonicalEv {
	case "offline":
		v := false
		m.systemSnap.NetworkOnline = &v
	case "network_restored":
		v := true
		m.systemSnap.NetworkOnline = &v
	case "power_plugged", "battery_full":
		v := true
		m.systemSnap.PluggedIn = &v
	case "power_unplugged":
		v := false
		m.systemSnap.PluggedIn = &v
	case "thermal_throttle":
		if m.systemSnap.ThermalState == "" {
			m.systemSnap.ThermalState = "serious"
		}
	case "music":
		m.systemSnap.ForegroundScene = "music"
	case "coding_focus":
		m.systemSnap.ForegroundScene = "coding_focus"
	case "video_chill":
		m.systemSnap.ForegroundScene = "video_chill"
	}
	m.systemSnap.UpdatedAt = now
}
