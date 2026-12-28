package state

import (
	"fmt"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
)

// Options configures durations for timed state transitions (overridable in tests).
type Options struct {
	IdleFallbackDelay    time.Duration // default 6s for transient states (happy/jealous/error)
	SleepAfterIdle       time.Duration // default 10m of inactivity -> sleeping
	ShowcaseStepInterval time.Duration // default 2400ms per showcase expression/motion
	NowFunc              func() time.Time
}

// ShowcaseOptions overrides parameters for a single showcase run.
type ShowcaseOptions struct {
	StepInterval    time.Duration
	MotionOverrides map[model.PetState]string
	PackID          string
	MotionCatalog   []model.PackMotionItem
}

// ShowcaseResult describes the outcome of starting a full expression/motion carousel.
type ShowcaseResult struct {
	OK             bool           `json:"ok"`
	ShowcaseActive bool           `json:"showcaseActive"`
	TotalSteps     int            `json:"totalSteps"`
	StepMs         int            `json:"stepMs"`
	State          model.PetState `json:"state"`
	Suppressed     bool           `json:"suppressed,omitempty"`
	Reason         string         `json:"reason,omitempty"`
}

type showcaseStepSpec struct {
	State       model.PetState
	Title       string
	MotionLabel string
	ClipID      string
	Emoji       string
	MemeLine    string
	PackID      string
}

// InteractResult describes the outcome of an interaction call.
type InteractResult struct {
	OK         bool           `json:"ok"`
	State      model.PetState `json:"state"`
	Bubble     *model.Bubble  `json:"bubble,omitempty"`
	Cue        model.Cue      `json:"cue,omitempty"`
	Suppressed bool           `json:"suppressed,omitempty"`
	Reason     string         `json:"reason,omitempty"`
}

// Machine manages the 9-state pet FSM, bubbles, sessions, quota, interactions, and timers.
type Machine struct {
	mu        sync.Mutex
	cfgStore  *config.Store
	hub       *sse.Hub
	opts      Options
	now       func() time.Time
	bubbleSeq atomic.Uint64

	petState             model.PetState
	bubble               *model.Bubble
	approval             *model.ApprovalRequest
	pendingApprovalCount int
	pendingHookReqs      []model.ApprovalRequest
	quota                *model.QuotaInfo
	sessions             map[string]*model.ActiveSession
	sessionCwds          map[string]string
	sessionTranscripts   map[string]string
	completedTasks       []model.CompletedTask
	recentlyCompleted    map[string]time.Time

	lastJealousAt       time.Time
	lastPokeAt          time.Time
	pokeStreak          int
	moodScore           int
	moodUpdatedAt       time.Time
	systemSnap          *model.SystemSnapshot
	meetingLatch        bool
	lastSystemAt        map[string]time.Time
	systemSnoozeUntil   map[string]time.Time
	categorySnoozeUntil map[string]time.Time

	fallbackTimer  *time.Timer
	sleepTimer     *time.Timer
	showcaseActive bool
	showcaseStep   int
	showcaseTotal  int
	showcaseGen    uint64
	showcaseTimer  *time.Timer
	closed         bool
}

// NewMachine initializes the state machine in idle state.
func NewMachine(cfgStore *config.Store, hub *sse.Hub, opts Options) *Machine {
	if opts.IdleFallbackDelay <= 0 {
		opts.IdleFallbackDelay = 6 * time.Second
	}
	if opts.SleepAfterIdle <= 0 {
		opts.SleepAfterIdle = 10 * time.Minute
	}
	if opts.ShowcaseStepInterval <= 0 {
		opts.ShowcaseStepInterval = 2400 * time.Millisecond
	}
	nowFn := opts.NowFunc
	if nowFn == nil {
		nowFn = time.Now
	}

	m := &Machine{
		cfgStore:            cfgStore,
		hub:                 hub,
		opts:                opts,
		now:                 nowFn,
		petState:            model.StateIdle,
		sessions:            make(map[string]*model.ActiveSession),
		sessionCwds:         make(map[string]string),
		sessionTranscripts:  make(map[string]string),
		recentlyCompleted:   make(map[string]time.Time),
		lastSystemAt:        make(map[string]time.Time),
		systemSnoozeUntil:   make(map[string]time.Time),
		categorySnoozeUntil: make(map[string]time.Time),
	}

	cfg := cfgStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	m.bubble = m.newBubbleLocked(p.PickLineForUser("idle", cfg.UserNickname), p.EmotionForState(model.StateIdle), 5000, "status")
	m.resetSleepTimerLocked()
	return m
}

const (
	moodMinScore       = -3
	moodMaxScore       = 5
	moodDecayInterval  = 10 * time.Minute
	workingSessionTTL  = 4 * time.Minute
	approvalSessionTTL = 12 * time.Hour
)

// MoodScore returns the current mood score (-3..+5) after applying time-based regression toward 0.
func (m *Machine) MoodScore() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.currentMoodScoreLocked(m.now())
}

func (m *Machine) currentMoodScoreLocked(now time.Time) int {
	if m.moodScore == 0 || m.moodUpdatedAt.IsZero() {
		return m.moodScore
	}
	elapsed := now.Sub(m.moodUpdatedAt)
	if elapsed < moodDecayInterval {
		return m.moodScore
	}
	steps := int(elapsed / moodDecayInterval)
	if steps <= 0 {
		return m.moodScore
	}
	if m.moodScore > 0 {
		if steps >= m.moodScore {
			m.moodScore = 0
		} else {
			m.moodScore -= steps
		}
	} else if m.moodScore < 0 {
		if steps >= -m.moodScore {
			m.moodScore = 0
		} else {
			m.moodScore += steps
		}
	}
	m.moodUpdatedAt = m.moodUpdatedAt.Add(time.Duration(steps) * moodDecayInterval)
	return m.moodScore
}

func (m *Machine) adjustMoodLocked(delta int, now time.Time) int {
	score := m.currentMoodScoreLocked(now) + delta
	if score > moodMaxScore {
		score = moodMaxScore
	}
	if score < moodMinScore {
		score = moodMinScore
	}
	m.moodScore = score
	m.moodUpdatedAt = now
	return score
}

// UpdateSystemSnapshot stores the latest live hardware/desktop snapshot reported by the native monitor.
func (m *Machine) UpdateSystemSnapshot(snap model.SystemSnapshot) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if snap.UpdatedAt.IsZero() {
		snap.UpdatedAt = m.now()
	}
	m.meetingLatch = snap.InMeeting
	if m.systemSnap == nil {
		cp := snap
		m.systemSnap = &cp
		return
	}
	mergeSystemSnapshot(m.systemSnap, snap)
}

// IsInMeeting returns true when the native SystemMonitor currently reports an active meeting/mic session.
func (m *Machine) IsInMeeting() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.meetingLatch
}

// SystemSummary returns a concise Chinese summary of the most recently received SystemSnapshot
// for injection into the companion brain prompt.
func (m *Machine) SystemSummary() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.systemSnap == nil {
		return "当前电脑硬件状态正常，未检测到过热、高负载或低电量异常。"
	}
	s := m.systemSnap
	var parts []string
	if s.CPUPercent > 0 {
		if strings.TrimSpace(s.TopProcess) != "" {
			parts = append(parts, fmt.Sprintf("CPU %.0f%%（最高占用进程 %s）", s.CPUPercent, strings.TrimSpace(s.TopProcess)))
		} else {
			parts = append(parts, fmt.Sprintf("CPU %.0f%%", s.CPUPercent))
		}
	}
	if s.MemPercent > 0 {
		parts = append(parts, fmt.Sprintf("内存 %.0f%%", s.MemPercent))
	}
	if s.SwapUsedMB >= 512 {
		parts = append(parts, fmt.Sprintf("Swap %dMB", s.SwapUsedMB))
	}
	if s.ThermalState != "" {
		parts = append(parts, fmt.Sprintf("温度状态 %s", thermalLabelCN(s.ThermalState)))
	}
	if s.BatteryPercent > 0 {
		power := ""
		if s.PluggedIn != nil {
			if *s.PluggedIn {
				power = "（充电中）"
			} else {
				power = "（电池供电）"
			}
		}
		parts = append(parts, fmt.Sprintf("电量 %d%%%s", s.BatteryPercent, power))
	} else if s.PluggedIn != nil {
		if *s.PluggedIn {
			parts = append(parts, "已接通电源")
		} else {
			parts = append(parts, "电池供电中")
		}
	}
	if s.NetworkOnline != nil && !*s.NetworkOnline {
		parts = append(parts, "网络离线")
	}
	if s.InMeeting {
		parts = append(parts, "正在开会中")
	}
	if strings.TrimSpace(s.ForegroundApp) != "" {
		parts = append(parts, fmt.Sprintf("前台应用 %s", strings.TrimSpace(s.ForegroundApp)))
	} else if strings.TrimSpace(s.ForegroundScene) != "" {
		parts = append(parts, fmt.Sprintf("当前场景 %s", strings.TrimSpace(s.ForegroundScene)))
	}
	if s.LastEventType != "" {
		if s.LastDetail != "" {
			parts = append(parts, fmt.Sprintf("最近状态事件：%s（%s）", s.LastEventType, s.LastDetail))
		} else {
			parts = append(parts, fmt.Sprintf("最近状态事件：%s", s.LastEventType))
		}
	}
	if len(parts) == 0 {
		return "当前电脑硬件状态正常，未检测到过热、高负载或低电量异常。"
	}
	return strings.Join(parts, "，") + "。"
}

func mergeSystemSnapshot(dst *model.SystemSnapshot, src model.SystemSnapshot) {
	if src.CPUPercent > 0 {
		dst.CPUPercent = src.CPUPercent
	}
	if src.MemPercent > 0 {
		dst.MemPercent = src.MemPercent
	}
	if src.SwapUsedMB > 0 {
		dst.SwapUsedMB = src.SwapUsedMB
	}
	if strings.TrimSpace(src.TopProcess) != "" {
		dst.TopProcess = strings.TrimSpace(src.TopProcess)
	}
	if src.ThermalState != "" {
		dst.ThermalState = src.ThermalState
	}
	if src.BatteryPercent > 0 {
		dst.BatteryPercent = src.BatteryPercent
	}
	if src.PluggedIn != nil {
		v := *src.PluggedIn
		dst.PluggedIn = &v
	}
	if src.NetworkOnline != nil {
		v := *src.NetworkOnline
		dst.NetworkOnline = &v
	}
	dst.InMeeting = src.InMeeting
	if !src.InMeeting && dst.LastEventType == "meeting" {
		dst.LastEventType = ""
		dst.LastDetail = ""
	}
	if src.ForegroundApp != "" {
		dst.ForegroundApp = src.ForegroundApp
	}
	if src.ForegroundScene != "" {
		dst.ForegroundScene = src.ForegroundScene
	}
	if src.Mood != "" {
		dst.Mood = src.Mood
	} else if !src.InMeeting && dst.Mood == "meeting" {
		dst.Mood = "normal"
	}
	if src.LastEventType != "" {
		dst.LastEventType = src.LastEventType
	}
	if src.LastDetail != "" {
		dst.LastDetail = src.LastDetail
	}
	if !src.UpdatedAt.IsZero() {
		dst.UpdatedAt = src.UpdatedAt
	}
}

func thermalLabelCN(state string) string {
	switch strings.ToLower(strings.TrimSpace(state)) {
	case "nominal":
		return "正常"
	case "fair":
		return "微温"
	case "serious":
		return "偏热"
	case "critical":
		return "严重过热"
	default:
		return state
	}
}

// Close stops internal timers cleanly.
func (m *Machine) Close() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.closed = true
	m.stopShowcaseLocked()
	if m.fallbackTimer != nil {
		m.fallbackTimer.Stop()
	}
	if m.sleepTimer != nil {
		m.sleepTimer.Stop()
	}
}

// Snapshot returns a thread-safe deep copy of the current StateSnapshot.
func (m *Machine) Snapshot() model.StateSnapshot {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.snapshotLocked()
}

func (m *Machine) snapshotLocked() model.StateSnapshot {
	var bubbleCopy *model.Bubble
	if m.bubble != nil {
		cp := *m.bubble
		if len(m.bubble.Actions) > 0 {
			cp.Actions = append([]string{}, m.bubble.Actions...)
		}
		bubbleCopy = &cp
	}
	var approvalCopy *model.ApprovalRequest
	if m.approval != nil {
		cp := *m.approval
		approvalCopy = &cp
	}
	var quotaCopy *model.QuotaInfo
	if m.quota != nil {
		cp := *m.quota
		cp.Items = append([]model.QuotaItem{}, m.quota.Items...)
		quotaCopy = &cp
	}
	now := m.now()
	// Prune stale sessions that missed Stop/disconnect events so counts never drift.
	for id, s := range m.sessions {
		ttl := workingSessionTTL
		if s.Status == "approval" {
			ttl = approvalSessionTTL
		}
		if !s.UpdatedAt.IsZero() && now.Sub(s.UpdatedAt) > ttl {
			delete(m.sessions, id)
		}
	}
	sessions := make([]model.ActiveSession, 0, len(m.sessions))
	approvalSessions := 0
	for _, s := range m.sessions {
		if s.Status == "approval" {
			approvalSessions++
		}
		sessions = append(sessions, *s)
	}
	sort.Slice(sessions, func(i, j int) bool {
		return sessions[i].UpdatedAt.After(sessions[j].UpdatedAt)
	})
	pendingApprovals := approvalSessions
	if m.pendingApprovalCount > pendingApprovals {
		pendingApprovals = m.pendingApprovalCount
	}
	if len(m.pendingHookReqs) > pendingApprovals {
		pendingApprovals = len(m.pendingHookReqs)
	}
	if m.approval != nil && pendingApprovals == 0 {
		pendingApprovals = 1
	}
	var sysSnapCopy *model.SystemSnapshot
	if m.systemSnap != nil {
		cp := *m.systemSnap
		if m.systemSnap.PluggedIn != nil {
			v := *m.systemSnap.PluggedIn
			cp.PluggedIn = &v
		}
		if m.systemSnap.NetworkOnline != nil {
			v := *m.systemSnap.NetworkOnline
			cp.NetworkOnline = &v
		}
		sysSnapCopy = &cp
	}
	// Prune completed tasks:
	// - Never double-count a conversation that is currently active.
	// - Subagent tasks have no IDE unread dot, so they keep the short rolling window (60s active / 20s idle).
	// - Root tasks (Antigravity / Claude Code / Cursor / etc.) stay visible until read in IDE,
	//   archived, resumed with new activity, or manually acknowledged by the user.
	keepCompleted := make([]model.CompletedTask, 0, len(m.completedTasks))
	subagentMaxAge := 60 * time.Second
	if len(sessions) == 0 && pendingApprovals == 0 {
		subagentMaxAge = 20 * time.Second
	}
	for _, ct := range m.completedTasks {
		// Never double-count a conversation that is currently active.
		if _, active := m.sessions[ct.ConversationID]; active {
			continue
		}
		if ct.IsSubagent && now.Sub(ct.CompletedAt) > subagentMaxAge {
			continue
		}
		keepCompleted = append(keepCompleted, ct)
	}
	m.completedTasks = keepCompleted
	m.pruneOrphanCwdsLocked()
	completedCopy := append([]model.CompletedTask{}, keepCompleted...)
	return model.StateSnapshot{
		State:             m.petState,
		Bubble:            bubbleCopy,
		Approval:          approvalCopy,
		Quota:             quotaCopy,
		ActiveSessions:    sessions,
		PendingApprovals:  pendingApprovals,
		CompletedTasks:    completedCopy,
		Config:            config.SanitizeForClient(m.cfgStore.Get()),
		MoodScore:         m.currentMoodScoreLocked(now),
		SystemSnapshot:    sysSnapCopy,
		SnoozedCategories: m.activeSnoozedCategoriesLocked(now),
		ShowcaseActive:    m.showcaseActive,
		ShowcaseStep:      m.showcaseStep,
		ShowcaseTotal:     m.showcaseTotal,
	}
}

func (m *Machine) pruneOrphanCwdsLocked() {
	if len(m.sessionCwds) == 0 && len(m.sessionTranscripts) == 0 {
		return
	}
	live := make(map[string]bool, len(m.sessions)+len(m.completedTasks))
	for id := range m.sessions {
		live[id] = true
	}
	for _, ct := range m.completedTasks {
		if ct.ConversationID != "" {
			live[ct.ConversationID] = true
		}
	}
	for id := range m.sessionCwds {
		if !live[id] {
			delete(m.sessionCwds, id)
		}
	}
	for id := range m.sessionTranscripts {
		if !live[id] {
			delete(m.sessionTranscripts, id)
		}
	}
}

func (m *Machine) isHookApprovalConvLocked(convID string) bool {
	if convID == "" {
		return false
	}
	if m.approval != nil && m.approval.ConversationID == convID {
		return true
	}
	for _, req := range m.pendingHookReqs {
		if req.ConversationID == convID {
			return true
		}
	}
	return false
}

func (m *Machine) hasPendingApprovalLocked() bool {
	if m.approval != nil || m.pendingApprovalCount > 0 || len(m.pendingHookReqs) > 0 {
		return true
	}
	for _, s := range m.sessions {
		if s.Status == "approval" {
			return true
		}
	}
	return false
}

func (m *Machine) isBusyLocked() bool {
	if len(m.sessions) > 0 || m.hasPendingApprovalLocked() {
		return true
	}
	switch m.petState {
	case model.StateThinking, model.StateWorking, model.StateApproval, model.StateSpeaking:
		return true
	default:
		return false
	}
}

// SetState transitions the pet state, optionally sets a bubble, and broadcasts SSE.
// If fallbackToIdle > 0, schedules an automatic return to idle (or active state if busy).
func (m *Machine) SetState(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration) {
	m.setStateInternal(st, bubbleText, emotion, ttlMs, kind, fallbackToIdle, false)
}

// SetStateFromHook transitions the pet state for background IDE lifecycle hooks.
// If the user explicitly started an expression/motion showcase, hook transitions
// are deferred so background IDE activity never cuts the showcase short.
func (m *Machine) SetStateFromHook(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration) {
	m.setStateInternal(st, bubbleText, emotion, ttlMs, kind, fallbackToIdle, true)
}

func (m *Machine) setStateInternal(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration, preserveShowcase bool) {
	m.mu.Lock()
	if preserveShowcase && m.showcaseActive {
		snap := m.snapshotLocked()
		m.mu.Unlock()
		m.hub.Broadcast("state", snap)
		return
	}
	// Approval priority: while any approval is pending, background hooks MUST NOT
	// overwrite pet state away from StateApproval to thinking/working/idle/happy.
	// Allow StateApproval and StateError.
	if preserveShowcase && m.hasPendingApprovalLocked() && st != model.StateApproval && st != model.StateError {
		if m.petState != model.StateApproval && m.petState != model.StateSpeaking {
			m.petState = model.StateApproval
			m.cancelFallbackLocked()
			m.cancelSleepTimerLocked()
		}
		var bub *model.Bubble
		if bubbleText != "" && (m.bubble == nil || m.bubble.Kind != "approval") {
			if emotion == "" {
				p := personas.MustGet(m.cfgStore.Get().PersonaID)
				emotion = p.EmotionForState(st)
			}
			if ttlMs <= 0 {
				ttlMs = 5000
			}
			if kind == "" {
				kind = "status"
			}
			m.bubble = m.newBubbleLocked(bubbleText, emotion, ttlMs, kind)
		}
		snap := m.snapshotLocked()
		bub = snap.Bubble
		m.mu.Unlock()
		if bubbleText != "" && bub != nil && bub.Kind != "approval" {
			m.hub.Broadcast("bubble", bub)
		}
		m.hub.Broadcast("state", snap)
		return
	}
	m.stopShowcaseLocked()
	m.petState = st
	if bubbleText != "" {
		if emotion == "" {
			p := personas.MustGet(m.cfgStore.Get().PersonaID)
			emotion = p.EmotionForState(st)
		}
		if ttlMs <= 0 {
			ttlMs = 5000
		}
		if kind == "" {
			kind = "status"
		}
		m.bubble = m.newBubbleLocked(bubbleText, emotion, ttlMs, kind)
	}
	if fallbackToIdle > 0 {
		m.scheduleFallbackLocked(fallbackToIdle, st)
	} else {
		m.cancelFallbackLocked()
	}
	if st == model.StateIdle {
		m.resetSleepTimerLocked()
	} else if st != model.StateSleeping {
		m.cancelSleepTimerLocked()
	}
	snap := m.snapshotLocked()
	bub := snap.Bubble
	m.mu.Unlock()

	if bubbleText != "" && bub != nil {
		m.hub.Broadcast("bubble", bub)
	}
	m.hub.Broadcast("state", snap)
}

// ShowBubble updates only the bubble text and broadcasts "bubble" + "state".
func (m *Machine) ShowBubble(text string, emotion model.Emotion, ttlMs int, kind string) model.Bubble {
	m.mu.Lock()
	if emotion == "" {
		p := personas.MustGet(m.cfgStore.Get().PersonaID)
		emotion = p.EmotionForState(m.petState)
	}
	if ttlMs <= 0 {
		ttlMs = 5000
	}
	if kind == "" {
		kind = "status"
	}
	b := m.newBubbleLocked(text, emotion, ttlMs, kind)
	m.bubble = b
	snap := m.snapshotLocked()
	m.mu.Unlock()

	m.hub.Broadcast("bubble", b)
	m.hub.Broadcast("state", snap)
	return *b
}

// SetApproval attaches or clears the active approval request and updates state accordingly.
func (m *Machine) SetApproval(req *model.ApprovalRequest, bubbleText string) {
	m.mu.Lock()
	if req != nil {
		m.stopShowcaseLocked()
		cp := *req
		m.approval = &cp
		m.petState = model.StateApproval
		m.cancelFallbackLocked()
		m.cancelSleepTimerLocked()
		cfg := m.cfgStore.Get()
		p := personas.MustGet(cfg.PersonaID)
		if bubbleText == "" {
			bubbleText = p.PickLineForUser("approval", cfg.UserNickname)
		}
		m.bubble = m.newBubbleLocked(bubbleText, p.EmotionForState(model.StateApproval), req.TimeoutSec*1000, "approval")
	} else {
		m.approval = nil
	}
	snap := m.snapshotLocked()
	bub := snap.Bubble
	m.mu.Unlock()

	if req != nil && bub != nil {
		m.hub.Broadcast("bubble", bub)
	}
	m.hub.Broadcast("state", snap)
}

// SetQuota updates the cached quota and broadcasts "quota" + "state".
func (m *Machine) SetQuota(q model.QuotaInfo) {
	m.mu.Lock()
	cp := q
	cp.Items = append([]model.QuotaItem{}, q.Items...)
	m.quota = &cp
	snap := m.snapshotLocked()
	m.mu.Unlock()

	m.hub.Broadcast("quota", cp)
	m.hub.Broadcast("state", snap)
}

// SetPendingApprovalCount updates the count of suspended approval manager entries.
func (m *Machine) SetPendingApprovalCount(n int) {
	if n < 0 {
		n = 0
	}
	m.mu.Lock()
	changed := m.pendingApprovalCount != n
	m.pendingApprovalCount = n
	if !changed {
		m.mu.Unlock()
		return
	}
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("state", snap)
}

// SetPendingApprovals updates the full list of suspended hook approval requests
// so reconciliation and snapshots account for ALL concurrent hook-blocked sessions.
func (m *Machine) SetPendingApprovals(reqs []model.ApprovalRequest) {
	m.mu.Lock()
	changed := len(m.pendingHookReqs) != len(reqs) || m.pendingApprovalCount != len(reqs)
	if !changed {
		for i := range reqs {
			if m.pendingHookReqs[i].RequestID != reqs[i].RequestID || m.pendingHookReqs[i].ConversationID != reqs[i].ConversationID {
				changed = true
				break
			}
		}
	}
	if len(reqs) == 0 {
		m.pendingHookReqs = nil
	} else {
		m.pendingHookReqs = append([]model.ApprovalRequest(nil), reqs...)
	}
	m.pendingApprovalCount = len(reqs)
	if !changed {
		m.mu.Unlock()
		return
	}
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("state", snap)
}

// SessionCwd returns the last known workspace/cwd for a conversation (including recently completed tasks).
func (m *Machine) SessionCwd(convID string) string {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return ""
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if s, ok := m.sessions[convID]; ok && strings.TrimSpace(s.Cwd) != "" {
		return strings.TrimSpace(s.Cwd)
	}
	return strings.TrimSpace(m.sessionCwds[convID])
}

// SetSessionTranscriptPath records the latest known transcript file path for a conversation.
func (m *Machine) SetSessionTranscriptPath(convID, transcriptPath string) {
	convID = strings.TrimSpace(convID)
	transcriptPath = strings.TrimSpace(transcriptPath)
	if convID == "" || transcriptPath == "" {
		return
	}
	m.mu.Lock()
	m.sessionTranscripts[convID] = transcriptPath
	m.mu.Unlock()
}

// LatestActiveSession returns the most recently updated active IDE session (falling back
// to the most recently completed non-subagent session within 30 minutes when no session is
// currently mid-execution), carrying ConversationID, Workspace, TranscriptPath, Status,
// LastTool, and LastUserInput.
func (m *Machine) LatestActiveSession() (model.LatestActiveSessionInfo, bool) {
	m.mu.Lock()
	defer m.mu.Unlock()

	now := m.now()
	var best *model.ActiveSession
	for id, s := range m.sessions {
		ttl := workingSessionTTL
		if s.Status == "approval" {
			ttl = approvalSessionTTL
		}
		if !s.UpdatedAt.IsZero() && now.Sub(s.UpdatedAt) > ttl {
			delete(m.sessions, id)
			continue
		}
		if best == nil || s.UpdatedAt.After(best.UpdatedAt) {
			best = s
		}
	}
	if best != nil {
		ws := strings.TrimSpace(best.Cwd)
		if ws == "" {
			ws = strings.TrimSpace(m.sessionCwds[best.ConversationID])
		}
		return model.LatestActiveSessionInfo{
			ConversationID: best.ConversationID,
			Workspace:      ws,
			TranscriptPath: strings.TrimSpace(m.sessionTranscripts[best.ConversationID]),
			Status:         best.Status,
			LastTool:       best.LastTool,
			LastUserInput:  best.LastUserInput,
		}, true
	}

	// Fallback: if the user just finished an IDE turn (within 30m) and is now chatting with the pet,
	// return the most recently completed root session so read-only IDE context stays continuous.
	var recentCT *model.CompletedTask
	for i := range m.completedTasks {
		ct := &m.completedTasks[i]
		if ct.IsSubagent || strings.TrimSpace(ct.ConversationID) == "" {
			continue
		}
		if !ct.CompletedAt.IsZero() && now.Sub(ct.CompletedAt) > 30*time.Minute {
			continue
		}
		if recentCT == nil || ct.CompletedAt.After(recentCT.CompletedAt) {
			recentCT = ct
		}
	}
	if recentCT != nil {
		return model.LatestActiveSessionInfo{
			ConversationID: recentCT.ConversationID,
			Workspace:      strings.TrimSpace(m.sessionCwds[recentCT.ConversationID]),
			TranscriptPath: strings.TrimSpace(m.sessionTranscripts[recentCT.ConversationID]),
			Status:         recentCT.Status,
			LastUserInput:  recentCT.Summary,
		}, true
	}

	return model.LatestActiveSessionInfo{}, false
}

func inferAgentIdentityFromConvID(convID string) (string, string) {
	id := strings.TrimSpace(convID)
	if id == "" {
		return "", ""
	}
	var rawPrefix string
	if idx := strings.Index(id, ":"); idx > 0 {
		rawPrefix = strings.TrimSpace(id[:idx])
	} else if strings.HasSuffix(id, "-session") {
		rawPrefix = strings.TrimSpace(strings.TrimSuffix(id, "-session"))
	}
	if rawPrefix == "" {
		return "", ""
	}
	norm := agents.NormalizeAgentID(rawPrefix)
	switch norm {
	case agents.AgentAGY, agents.AgentClaude, agents.AgentCodex, agents.AgentCursor, agents.AgentWorkBuddy, agents.AgentDSH, agents.AgentGeneric:
		return norm, agents.DisplayName(norm)
	default:
		return "", ""
	}
}

func resolveSessionAgent(explicitID, explicitName, convID string) (string, string) {
	id := strings.TrimSpace(explicitID)
	name := strings.TrimSpace(explicitName)
	if id != "" {
		norm := agents.NormalizeAgentID(id)
		if norm != "" && norm != "auto" {
			if name == "" {
				name = agents.DisplayName(norm)
			}
			return norm, name
		}
	}
	inferredID, inferredName := inferAgentIdentityFromConvID(convID)
	if inferredID != "" {
		if name == "" {
			name = inferredName
		}
		return inferredID, name
	}
	return "", name
}

// SetSessionApproval marks an active session as waiting for user approval (or clears approval summary).
func (m *Machine) SetSessionApproval(convID, toolName, summary string) {
	m.SetSessionApprovalWithAgent(convID, "", "", toolName, summary)
}

// SetSessionApprovalWithAgent marks an active session as waiting for user approval while
// populating AgentID/AgentName and preserving any previously recorded Cwd.
func (m *Machine) SetSessionApprovalWithAgent(convID, agentID, agentName, toolName, summary string) {
	if convID == "" {
		return
	}
	now := m.now()
	resolvedID, resolvedName := resolveSessionAgent(agentID, agentName, convID)
	m.mu.Lock()
	s, ok := m.sessions[convID]
	if !ok {
		s = &model.ActiveSession{
			ConversationID: convID,
			Cwd:            m.sessionCwds[convID],
			StartedAt:      now,
		}
		m.sessions[convID] = s
	}
	if resolvedID != "" {
		s.AgentID = resolvedID
	}
	if resolvedName != "" {
		s.AgentName = resolvedName
	}
	if s.Cwd == "" && m.sessionCwds[convID] != "" {
		s.Cwd = m.sessionCwds[convID]
	}
	if toolName != "" {
		s.LastTool = toolName
	}
	s.ApprovalSummary = strings.TrimSpace(summary)
	s.Status = "approval"
	s.UpdatedAt = now
	m.removeFromCompletedLocked(convID)
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("state", snap)
}

func (m *Machine) removeFromCompletedLocked(convID string) {
	if len(m.completedTasks) == 0 {
		return
	}
	kept := m.completedTasks[:0]
	for _, ct := range m.completedTasks {
		if ct.ConversationID != convID {
			kept = append(kept, ct)
		}
	}
	m.completedTasks = kept
}

// UpsertSession records or updates an active session from hook payloads, inferring agent identity when possible.
func (m *Machine) UpsertSession(convID, modelName, cwd, lastTool, lastUserInput, status string) {
	m.UpsertSessionWithAgent(convID, "", "", modelName, cwd, lastTool, lastUserInput, status)
}

// UpsertSessionWithAgent records or updates an active session with explicit AgentID/AgentName and Cwd preservation.
func (m *Machine) UpsertSessionWithAgent(convID, agentID, agentName, modelName, cwd, lastTool, lastUserInput, status string) {
	if convID == "" {
		return
	}
	now := m.now()
	resolvedID, resolvedName := resolveSessionAgent(agentID, agentName, convID)
	m.mu.Lock()
	s, ok := m.sessions[convID]
	if !ok {
		s = &model.ActiveSession{
			ConversationID: convID,
			Cwd:            m.sessionCwds[convID],
			StartedAt:      now,
		}
		m.sessions[convID] = s
	}
	if resolvedID != "" {
		s.AgentID = resolvedID
	}
	if resolvedName != "" {
		s.AgentName = resolvedName
	}
	if modelName != "" {
		s.ModelName = modelName
	}
	if trimmedCwd := strings.TrimSpace(cwd); trimmedCwd != "" {
		s.Cwd = trimmedCwd
		m.sessionCwds[convID] = trimmedCwd
	} else if s.Cwd == "" && m.sessionCwds[convID] != "" {
		s.Cwd = m.sessionCwds[convID]
	}
	if lastTool != "" {
		s.LastTool = lastTool
	}
	if lastUserInput != "" {
		s.LastUserInput = lastUserInput
	}
	if status != "" {
		s.Status = status
		if status != "approval" {
			s.ApprovalSummary = ""
		}
	}
	s.UpdatedAt = now
	// Remove any previous completed entry for this conversation so it is never counted in both buckets.
	m.removeFromCompletedLocked(convID)
	m.mu.Unlock()
}

// WasRecentlyCompleted reports whether convID finished within the given grace window
// (used to ignore out-of-order PostInvocation/PostToolUse hooks arriving right after Stop).
func (m *Machine) WasRecentlyCompleted(convID string, within time.Duration) bool {
	if convID == "" || within <= 0 {
		return false
	}
	now := m.now()
	m.mu.Lock()
	defer m.mu.Unlock()
	t, ok := m.recentlyCompleted[convID]
	if !ok {
		return false
	}
	if now.Sub(t) > within {
		delete(m.recentlyCompleted, convID)
		return false
	}
	return true
}

// ClearRecentlyCompleted removes the grace-window marker when a brand-new turn starts.
func (m *Machine) ClearRecentlyCompleted(convID string) {
	if convID == "" {
		return
	}
	m.mu.Lock()
	delete(m.recentlyCompleted, convID)
	m.mu.Unlock()
}

// LSConvState represents a live conversation state snapshot reconciled from Antigravity LS,
// local state DB, and transcript tail inspection (catching IDE-side pending approvals even
// under RUN_STATE_RUNNING or when LS is disconnected).
type LSConvState struct {
	RunState           string
	Title              string
	Summary            string
	PendingApproval    bool
	ApprovalTool       string
	ApprovalSummary    string
	TranscriptTerminal bool
	TranscriptCanceled bool
	IsSubagent         bool
	Archived           bool
	LastUserViewTime   time.Time
}

const maxCompletedTasks = 20

func isCompletedTaskRead(ct model.CompletedTask, ls LSConvState) bool {
	if ct.AgentID != "" && ct.AgentID != agents.AgentAGY {
		return false
	}
	if ls.Archived {
		return true
	}
	if !ls.LastUserViewTime.IsZero() && !ls.LastUserViewTime.Before(ct.CompletedAt) {
		return true
	}
	return false
}

// ReconcileResult describes changes and newly discovered IDE approval sessions from a reconcile tick.
type ReconcileResult struct {
	Changed      bool
	NewApprovals []model.ActiveSession
}

// ReconcileSessions aligns tracked sessions with live Antigravity LS states and prunes stale entries.
// Returns true if state changed and was broadcast.
func (m *Machine) ReconcileSessions(lsStates map[string]LSConvState, isOwnConv func(string) bool) bool {
	return m.ReconcileSessionsWithOrphanCheck(lsStates, isOwnConv, nil)
}

// ReconcileSessionsWithOrphanCheck extends ReconcileSessions with an optional orphan inspector
// for sessions not returned by ListConversations (such as finished subagent conversations).
func (m *Machine) ReconcileSessionsWithOrphanCheck(
	lsStates map[string]LSConvState,
	isOwnConv func(string) bool,
	isOrphanTerminal func(convID string) bool,
) bool {
	return m.ReconcileSessionsDetailed(lsStates, isOwnConv, isOrphanTerminal).Changed
}

// ReconcileSessionsDetailed performs session reconciliation, syncs pet FSM state priority,
// and returns newly detected approval sessions so callers can emit one-shot alerts.
// Callers MUST pass pure in-memory lookups for isOwnConv and isOrphanTerminal (pre-computing
// any SQLite/filesystem checks before calling) because both execute while m.mu is held.
func (m *Machine) ReconcileSessionsDetailed(
	lsStates map[string]LSConvState,
	isOwnConv func(string) bool,
	isOrphanTerminal func(convID string) bool,
) ReconcileResult {
	now := m.now()
	m.mu.Lock()
	changed := false
	var newApprovals []model.ActiveSession

	// Clean expired entries from recentlyCompleted map.
	for id, t := range m.recentlyCompleted {
		if now.Sub(t) > 15*time.Second {
			delete(m.recentlyCompleted, id)
		}
	}

	// 1. Reconcile existing tracked sessions against live LS + local DB + transcript states.
	for id, s := range m.sessions {
		if ls, found := lsStates[id]; found {
			// Approval-blocked conversations take precedence even when LS reports RUN_STATE_IDLE or RUNNING!
			if ls.PendingApproval {
				wasApproval := s.Status == "approval"
				prevSig := s.LastTool + "|" + s.ApprovalSummary
				if !wasApproval {
					s.Status = "approval"
					changed = true
				}
				if ls.ApprovalTool != "" && s.LastTool != ls.ApprovalTool {
					s.LastTool = ls.ApprovalTool
					changed = true
				}
				if ls.ApprovalSummary != "" && s.ApprovalSummary != ls.ApprovalSummary {
					s.ApprovalSummary = ls.ApprovalSummary
					changed = true
				}
				if s.LastUserInput == "" || (ls.IsSubagent && s.LastUserInput == "子任务" && ls.Title != "" && ls.Title != "子任务") {
					if ls.Title != "" {
						s.LastUserInput = ls.Title
					} else if ls.Summary != "" {
						s.LastUserInput = ls.Summary
					}
				}
				s.UpdatedAt = now
				m.removeFromCompletedLocked(id)
				newSig := s.LastTool + "|" + s.ApprovalSummary
				if (!wasApproval || newSig != prevSig) && !m.isHookApprovalConvLocked(id) {
					newApprovals = append(newApprovals, *s)
				}
				continue
			}

			switch ls.RunState {
			case "RUN_STATE_RUNNING":
				// Confirmed actively running by LS: keep heartbeat fresh.
				// If it was previously marked approval via transcript/IDE (not suspended in approval manager),
				// and LS+transcript no longer indicates approval, transition cleanly back to working.
				if s.Status == "approval" && !m.isHookApprovalConvLocked(id) {
					s.Status = "working"
					s.ApprovalSummary = ""
					changed = true
				}
				s.UpdatedAt = now
				if s.LastUserInput == "" || (ls.IsSubagent && s.LastUserInput == "子任务" && ls.Title != "" && ls.Title != "子任务") {
					if ls.Title != "" {
						s.LastUserInput = ls.Title
					} else if ls.Summary != "" {
						s.LastUserInput = ls.Summary
					}
				}
				continue
			case "RUN_STATE_IDLE":
				// Never prematurely mark a session done while it is suspended on any active hook approval.
				if m.isHookApprovalConvLocked(id) {
					s.UpdatedAt = now
					continue
				}
				// Guard against transient hook-before-LS race: a brand-new session updated by
				// SessionStart/PreInvocation within the last 4s may still show RUN_STATE_IDLE
				// in ListConversations before LS flips to RUN_STATE_RUNNING.
				if !ls.TranscriptTerminal && !ls.TranscriptCanceled && s.Status != "approval" && !s.UpdatedAt.IsZero() && now.Sub(s.UpdatedAt) < 4*time.Second {
					continue
				}
				// LS reports finished AND transcript confirms not waiting on approval.
				if strings.TrimSpace(s.Cwd) != "" {
					m.sessionCwds[id] = strings.TrimSpace(s.Cwd)
				}
				agentID := s.AgentID
				agentName := s.AgentName
				if agentID == "" {
					agentID = agents.AgentAGY
				}
				if agentName == "" {
					agentName = agents.DisplayName(agentID)
				}
				delete(m.sessions, id)
				m.recentlyCompleted[id] = now
				changed = true
				if ls.TranscriptCanceled {
					continue
				}
				summary := strings.TrimSpace(s.LastUserInput)
				if summary == "" {
					summary = strings.TrimSpace(ls.Title)
				}
				if summary == "" {
					summary = strings.TrimSpace(ls.Summary)
				}
				if summary == "" {
					summary = "已完成任务"
				}
				if runes := []rune(summary); len(runes) > 48 {
					summary = string(runes[:48]) + "…"
				}
				durSec := 1
				if !s.StartedAt.IsZero() {
					if d := int(now.Sub(s.StartedAt).Seconds()); d > 1 {
						durSec = d
					}
				}
				m.removeFromCompletedLocked(id)
				m.completedTasks = append(m.completedTasks, model.CompletedTask{
					ConversationID: id,
					AgentID:        agentID,
					AgentName:      agentName,
					Summary:        summary,
					Status:         "done",
					CompletedAt:    now,
					DurationSec:    durSec,
					IsSubagent:     ls.IsSubagent,
				})
				if len(m.completedTasks) > maxCompletedTasks {
					m.completedTasks = m.completedTasks[len(m.completedTasks)-maxCompletedTasks:]
				}
				continue
			case "RUN_STATE_CANCELLING":
				delete(m.sessions, id)
				m.recentlyCompleted[id] = now
				changed = true
				continue
			}
		}

		// Not in LS map (e.g., subagent or non-AGY agent): prune finished AGY transcripts immediately,
		// otherwise enforce unified TTL pruning. Never orphan-prune a hook-blocked session.
		if isOrphanTerminal != nil && !m.isHookApprovalConvLocked(id) && (s.AgentID == "" || s.AgentID == agents.AgentAGY) && isOrphanTerminal(id) {
			delete(m.sessions, id)
			m.recentlyCompleted[id] = now
			changed = true
			continue
		}
		ttl := workingSessionTTL
		if s.Status == "approval" {
			ttl = approvalSessionTTL
		}
		if !s.UpdatedAt.IsZero() && now.Sub(s.UpdatedAt) > ttl {
			delete(m.sessions, id)
			changed = true
		}
	}

	// 2. Discover running OR approval-waiting Antigravity conversations (including subagents, even across daemon restarts!).
	for id, ls := range lsStates {
		if !ls.PendingApproval && ls.RunState != "RUN_STATE_RUNNING" {
			continue
		}
		if isOwnConv != nil && isOwnConv(id) {
			continue
		}
		// Prevent resurrection right after Stop/Cancel hook while LS still lags on RUN_STATE_RUNNING.
		if !ls.PendingApproval {
			if doneAt, recent := m.recentlyCompleted[id]; recent && now.Sub(doneAt) <= 6*time.Second {
				continue
			}
		}
		if _, exists := m.sessions[id]; !exists {
			title := ls.Title
			if title == "" {
				title = ls.Summary
			}
			status := "working"
			approvalSummary := ""
			lastTool := ""
			if ls.PendingApproval {
				status = "approval"
				approvalSummary = ls.ApprovalSummary
				lastTool = ls.ApprovalTool
			}
			sess := &model.ActiveSession{
				ConversationID:  id,
				AgentID:         "agy",
				AgentName:       "Antigravity",
				LastTool:        lastTool,
				LastUserInput:   title,
				ApprovalSummary: approvalSummary,
				Status:          status,
				StartedAt:       now,
				UpdatedAt:       now,
			}
			m.sessions[id] = sess
			m.removeFromCompletedLocked(id)
			changed = true
			if ls.PendingApproval && !m.isHookApprovalConvLocked(id) {
				newApprovals = append(newApprovals, *sess)
			}
		}
	}

	// 3. Reconcile completedTasks:
	// - Remove entries that became active again.
	// - Age out subagent entries after the short rolling window (no IDE unread dot).
	// - Clear Antigravity root entries once viewed in IDE (last_user_view_time >= completedAt) or archived.
	beforeDone := len(m.completedTasks)
	if beforeDone > 0 {
		subagentMaxAge := 60 * time.Second
		if len(m.sessions) == 0 && !m.hasPendingApprovalLocked() {
			subagentMaxAge = 20 * time.Second
		}
		kept := m.completedTasks[:0]
		for _, ct := range m.completedTasks {
			if _, active := m.sessions[ct.ConversationID]; active {
				continue
			}
			if ct.IsSubagent {
				if now.Sub(ct.CompletedAt) > subagentMaxAge {
					continue
				}
			} else if ls, ok := lsStates[ct.ConversationID]; ok && isCompletedTaskRead(ct, ls) {
				continue
			}
			kept = append(kept, ct)
		}
		m.completedTasks = kept
		if len(m.completedTasks) != beforeDone {
			changed = true
		}
	}

	// 4. Reconcile-driven pet FSM sync with strict approval priority.
	hasApproval := m.hasPendingApprovalLocked()
	if hasApproval {
		if !m.showcaseActive && m.petState != model.StateApproval && m.petState != model.StateSpeaking {
			m.petState = model.StateApproval
			m.cancelFallbackLocked()
			m.cancelSleepTimerLocked()
			changed = true
		}
	} else if len(m.sessions) > 0 {
		if !m.showcaseActive && (m.petState == model.StateIdle || m.petState == model.StateSleeping || m.petState == model.StateApproval) {
			m.petState = model.StateWorking
			m.cancelSleepTimerLocked()
			changed = true
		}
	} else if !m.showcaseActive && (m.petState == model.StateWorking || m.petState == model.StateThinking || m.petState == model.StateApproval) {
		m.petState = model.StateIdle
		m.resetSleepTimerLocked()
		changed = true
	}

	if !changed {
		m.mu.Unlock()
		return ReconcileResult{Changed: false, NewApprovals: newApprovals}
	}
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("state", snap)
	return ReconcileResult{Changed: true, NewApprovals: newApprovals}
}

// RemoveSession removes a completed AGY session without recording it in CompletedTasks.
func (m *Machine) RemoveSession(convID string) {
	if convID == "" {
		return
	}
	m.mu.Lock()
	delete(m.sessions, convID)
	m.mu.Unlock()
}

// CancelSession removes a user-canceled session without counting it as a completed task,
// marks recentlyCompleted so lagging LS polls do not resurrect it, and broadcasts updated state.
func (m *Machine) CancelSession(convID string) (remainingActive int) {
	if convID == "" {
		return 0
	}
	now := m.now()
	m.mu.Lock()
	delete(m.sessions, convID)
	m.removeFromCompletedLocked(convID)
	m.recentlyCompleted[convID] = now
	remainingActive = len(m.sessions)
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("state", snap)
	return remainingActive
}

// CompleteSession removes an active session and appends a summary entry to CompletedTasks
// while preserving agent identity and workspace Cwd for triage visibility.
func (m *Machine) CompleteSession(convID, summary, status string) (remainingActive int) {
	return m.CompleteSessionWithAgent(convID, "", "", "", summary, status)
}

// CompleteSessionWithAgent removes an active session, recording explicit or inherited AgentID/AgentName
// and preserving Cwd for triage errored/done items.
func (m *Machine) CompleteSessionWithAgent(convID, agentID, agentName, cwd, summary, status string) (remainingActive int) {
	return m.completeSessionInternal(convID, agentID, agentName, cwd, summary, status, false)
}

// CompleteSubagentSessionWithAgent removes an active subagent session and records it in CompletedTasks
// with IsSubagent=true so it ages out after the short rolling window instead of lingering unread forever.
func (m *Machine) CompleteSubagentSessionWithAgent(convID, agentID, agentName, cwd, summary, status string) (remainingActive int) {
	return m.completeSessionInternal(convID, agentID, agentName, cwd, summary, status, true)
}

func (m *Machine) completeSessionInternal(convID, agentID, agentName, cwd, summary, status string, isSubagent bool) (remainingActive int) {
	if convID == "" {
		return 0
	}
	now := m.now()
	resolvedID, resolvedName := resolveSessionAgent(agentID, agentName, convID)
	m.mu.Lock()
	var durSec int
	if existing, ok := m.sessions[convID]; ok {
		if strings.TrimSpace(summary) == "" {
			summary = strings.TrimSpace(existing.LastUserInput)
		}
		if resolvedID == "" && existing.AgentID != "" {
			resolvedID = existing.AgentID
		}
		if resolvedName == "" && existing.AgentName != "" {
			resolvedName = existing.AgentName
		}
		if strings.TrimSpace(existing.Cwd) != "" {
			m.sessionCwds[convID] = strings.TrimSpace(existing.Cwd)
		}
		if !existing.StartedAt.IsZero() {
			durSec = int(now.Sub(existing.StartedAt).Seconds())
			if durSec < 1 {
				durSec = 1
			}
		}
		delete(m.sessions, convID)
	}
	if trimmedCwd := strings.TrimSpace(cwd); trimmedCwd != "" {
		m.sessionCwds[convID] = trimmedCwd
	}
	if resolvedID != "" && resolvedName == "" {
		resolvedName = agents.DisplayName(resolvedID)
	}
	summary = strings.TrimSpace(summary)
	if summary == "" {
		summary = "已完成任务"
	}
	if runes := []rune(summary); len(runes) > 48 {
		summary = string(runes[:48]) + "…"
	}
	if status != "error" {
		status = "done"
	}
	// Deduplicate by conversationId
	filtered := make([]model.CompletedTask, 0, len(m.completedTasks)+1)
	for _, ct := range m.completedTasks {
		if ct.ConversationID != convID {
			filtered = append(filtered, ct)
		}
	}
	filtered = append(filtered, model.CompletedTask{
		ConversationID: convID,
		AgentID:        resolvedID,
		AgentName:      resolvedName,
		Summary:        summary,
		Status:         status,
		CompletedAt:    now,
		DurationSec:    durSec,
		IsSubagent:     isSubagent,
	})
	if len(filtered) > maxCompletedTasks {
		filtered = filtered[len(filtered)-maxCompletedTasks:]
	}
	m.completedTasks = filtered
	m.recentlyCompleted[convID] = now
	remainingActive = len(m.sessions)
	snap := m.snapshotLocked()
	m.mu.Unlock()

	m.hub.Broadcast("state", snap)
	return remainingActive
}

// AckCompletedTasks clears unread completed task badges when the user dismisses or inspects them.
func (m *Machine) AckCompletedTasks() {
	m.mu.Lock()
	if len(m.completedTasks) == 0 {
		m.mu.Unlock()
		return
	}
	m.completedTasks = nil
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("state", snap)
}

// SessionsSummary returns a compact Chinese summary of active AGY sessions for the companion brain.
func (m *Machine) SessionsSummary() string {
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(m.sessions) == 0 {
		return "当前没有正在运行的 AGY 任务，处于空闲状态。"
	}
	var out string
	for _, s := range m.sessions {
		out += fmt.Sprintf("会话 %s (状态:%s, 工具:%s, 指令:%s); ", s.ConversationID, s.Status, s.LastTool, s.LastUserInput)
	}
	return out
}

// Interact handles pet / poke / double_click / jealous interactions.
func (m *Machine) Interact(action, appName string, count int) InteractResult {
	cfg := m.cfgStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	now := m.now()

	m.mu.Lock()

	// Do not clobber an active approval dialog.
	if m.petState == model.StateApproval || m.approval != nil {
		snap := m.snapshotLocked()
		m.mu.Unlock()
		return InteractResult{
			OK:         true,
			State:      snap.State,
			Suppressed: true,
			Reason:     "approval_pending",
		}
	}

	switch action {
	case "jealous":
		if !cfg.JealousyEnabled {
			st := m.petState
			m.mu.Unlock()
			return InteractResult{OK: true, State: st, Suppressed: true, Reason: "disabled"}
		}
		if m.isBusyLocked() || m.showcaseActive {
			st := m.petState
			m.mu.Unlock()
			return InteractResult{OK: true, State: st, Suppressed: true, Reason: "busy"}
		}
		cooldown := time.Duration(cfg.JealousyCooldownSec) * time.Second
		if !m.lastJealousAt.IsZero() && now.Sub(m.lastJealousAt) < cooldown {
			st := m.petState
			m.mu.Unlock()
			return InteractResult{OK: true, State: st, Suppressed: true, Reason: "cooldown"}
		}
		m.lastJealousAt = now
		m.adjustMoodLocked(-1, now)
		m.petState = model.StateJealous
		text := p.PickJealousLineForUser(appName, cfg.UserNickname)
		b := m.newBubbleLocked(text, model.EmotionJealous, 6000, "jealous")
		m.bubble = b
		m.scheduleFallbackLocked(m.opts.IdleFallbackDelay, model.StateJealous)
		m.cancelSleepTimerLocked()
		snap := m.snapshotLocked()
		m.mu.Unlock()

		m.hub.Broadcast("bubble", b)
		m.hub.Broadcast("state", snap)
		return InteractResult{OK: true, State: model.StateJealous, Bubble: b, Cue: model.CueJealous}

	case "pet":
		if m.showcaseActive {
			m.stopShowcaseLocked()
			if len(m.sessions) > 0 {
				m.petState = model.StateWorking
			} else {
				m.petState = model.StateIdle
			}
		}
		m.adjustMoodLocked(1, now)
		targetState := model.StateHappy
		if m.isBusyLocked() {
			// Stay visually busy if a session is running, just emit a happy bubble.
			targetState = m.petState
		} else {
			m.petState = model.StateHappy
			m.scheduleFallbackLocked(m.opts.IdleFallbackDelay, model.StateHappy)
			m.cancelSleepTimerLocked()
		}
		text := p.PickLineForUser("pet", cfg.UserNickname)
		b := m.newBubbleLocked(text, p.EmotionForState(model.StateHappy), 5000, "interact")
		m.bubble = b
		snap := m.snapshotLocked()
		m.mu.Unlock()

		m.hub.Broadcast("bubble", b)
		m.hub.Broadcast("state", snap)
		return InteractResult{OK: true, State: targetState, Bubble: b, Cue: model.CuePet}

	case "poke":
		if m.showcaseActive {
			m.stopShowcaseLocked()
			if len(m.sessions) > 0 {
				m.petState = model.StateWorking
			} else {
				m.petState = model.StateIdle
			}
		}
		if count <= 0 {
			count = 1
		}
		if !m.lastPokeAt.IsZero() && now.Sub(m.lastPokeAt) <= 4*time.Second {
			m.pokeStreak += count
		} else {
			m.pokeStreak = count
		}
		m.lastPokeAt = now

		var text string
		var cue model.Cue
		var nextState model.PetState
		var emotion model.Emotion
		if m.pokeStreak >= 3 {
			m.adjustMoodLocked(-1, now)
			text = p.PickLineForUser("poke_burst", cfg.UserNickname)
			cue = model.CuePokeBurst
			nextState = model.StateJealous
			emotion = model.EmotionTsundere
		} else {
			text = p.PickLineForUser("poke", cfg.UserNickname)
			cue = model.CuePoke
			nextState = model.StateHappy
			emotion = model.EmotionShy
		}
		if m.isBusyLocked() {
			nextState = m.petState
		} else {
			m.petState = nextState
			m.scheduleFallbackLocked(m.opts.IdleFallbackDelay, nextState)
			m.cancelSleepTimerLocked()
		}
		b := m.newBubbleLocked(text, emotion, 4500, "interact")
		m.bubble = b
		snap := m.snapshotLocked()
		m.mu.Unlock()

		m.hub.Broadcast("bubble", b)
		m.hub.Broadcast("state", snap)
		return InteractResult{OK: true, State: nextState, Bubble: b, Cue: cue}

	case "double_click":
		if m.showcaseActive {
			m.stopShowcaseLocked()
			if len(m.sessions) > 0 {
				m.petState = model.StateWorking
			} else {
				m.petState = model.StateIdle
			}
		}
		text := p.PickLineForUser("double_click", cfg.UserNickname)
		if m.quota != nil && m.quota.Summary != "" && len(m.quota.Items) > 0 {
			text = fmt.Sprintf("%s（额度：%s）", text, m.quota.Summary)
		}
		nextState := model.StateHappy
		if m.isBusyLocked() {
			nextState = m.petState
		} else {
			m.petState = model.StateHappy
			m.scheduleFallbackLocked(m.opts.IdleFallbackDelay, model.StateHappy)
			m.cancelSleepTimerLocked()
		}
		b := m.newBubbleLocked(text, p.EmotionForState(model.StateHappy), 5000, "interact")
		m.bubble = b
		snap := m.snapshotLocked()
		m.mu.Unlock()

		m.hub.Broadcast("bubble", b)
		m.hub.Broadcast("state", snap)
		return InteractResult{OK: true, State: nextState, Bubble: b, Cue: model.CueHappy}

	default:
		st := m.petState
		m.mu.Unlock()
		return InteractResult{OK: false, State: st, Reason: "unknown_action"}
	}
}

// BroadcastConfig notifies subscribers after config changes with all API keys sanitized.
func (m *Machine) BroadcastConfig(cfg model.Config) {
	safeCfg := config.SanitizeForClient(cfg)
	m.mu.Lock()
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("config", safeCfg)
	m.hub.Broadcast("state", snap)
}

func (m *Machine) newBubbleLocked(text string, emotion model.Emotion, ttlMs int, kind string) *model.Bubble {
	return &model.Bubble{
		ID:      fmt.Sprintf("b-%d", m.bubbleSeq.Add(1)),
		Text:    text,
		Emotion: emotion,
		TTLMs:   ttlMs,
		Kind:    kind,
	}
}

func (m *Machine) scheduleFallbackLocked(d time.Duration, expectedState model.PetState) {
	if m.closed {
		return
	}
	if m.fallbackTimer != nil {
		m.fallbackTimer.Stop()
	}
	m.fallbackTimer = time.AfterFunc(d, func() {
		m.mu.Lock()
		if m.closed || m.petState != expectedState {
			m.mu.Unlock()
			return
		}
		if m.hasPendingApprovalLocked() {
			m.petState = model.StateApproval
		} else if len(m.sessions) > 0 {
			m.petState = model.StateWorking
		} else {
			m.petState = model.StateIdle
			m.resetSleepTimerLocked()
		}
		snap := m.snapshotLocked()
		m.mu.Unlock()
		m.hub.Broadcast("state", snap)
	})
}

func (m *Machine) cancelFallbackLocked() {
	if m.fallbackTimer != nil {
		m.fallbackTimer.Stop()
		m.fallbackTimer = nil
	}
}

func (m *Machine) resetSleepTimerLocked() {
	if m.closed {
		return
	}
	if m.sleepTimer != nil {
		m.sleepTimer.Stop()
	}
	m.sleepTimer = time.AfterFunc(m.opts.SleepAfterIdle, func() {
		m.mu.Lock()
		if m.closed || m.petState != model.StateIdle || len(m.sessions) > 0 || m.hasPendingApprovalLocked() {
			m.mu.Unlock()
			return
		}
		cfg := m.cfgStore.Get()
		p := personas.MustGet(cfg.PersonaID)
		m.petState = model.StateSleeping
		b := m.newBubbleLocked(p.PickLineForUser("sleeping", cfg.UserNickname), model.EmotionSleepy, 5000, "status")
		m.bubble = b
		snap := m.snapshotLocked()
		m.mu.Unlock()
		m.hub.Broadcast("bubble", b)
		m.hub.Broadcast("state", snap)
	})
}

func (m *Machine) cancelSleepTimerLocked() {
	if m.sleepTimer != nil {
		m.sleepTimer.Stop()
		m.sleepTimer = nil
	}
}

var defaultShowcaseSpecs = map[model.PetState]showcaseStepSpec{
	model.StateIdle:     {State: model.StateIdle, Title: "待机", MotionLabel: "轻柔呼吸"},
	model.StateThinking: {State: model.StateThinking, Title: "思考中", MotionLabel: "歪头星环"},
	model.StateWorking:  {State: model.StateWorking, Title: "工作中", MotionLabel: "雀跃弹跳"},
	model.StateSpeaking: {State: model.StateSpeaking, Title: "说话中", MotionLabel: "开口律动"},
	model.StateApproval: {State: model.StateApproval, Title: "等待审批", MotionLabel: "警觉跃起"},
	model.StateHappy:    {State: model.StateHappy, Title: "开心", MotionLabel: "欢呼跳跃"},
	model.StateJealous:  {State: model.StateJealous, Title: "吃醋中", MotionLabel: "炸毛抖动"},
	model.StateError:    {State: model.StateError, Title: "出错啦", MotionLabel: "委屈垂头"},
	model.StateSleeping: {State: model.StateSleeping, Title: "打盹中", MotionLabel: "闭目酣睡"},
}

var motionDisplayNames = map[string]string{
	"breathe": "轻柔呼吸",
	"tilt":    "歪头星环",
	"bounce":  "雀跃弹跳",
	"talk":    "开口律动",
	"alert":   "警觉跃起",
	"jump":    "欢呼跳跃",
	"shake":   "炸毛抖动",
	"droop":   "委屈垂头",
	"sleep":   "闭目酣睡",
}

// IsShowcaseActive reports whether an expression/motion carousel is currently running.
func (m *Machine) IsShowcaseActive() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.showcaseActive
}

// StartShowcase runs an automated carousel cycling through all 9 pet expressions & motions.
func (m *Machine) StartShowcase(opts ShowcaseOptions) ShowcaseResult {
	interval := opts.StepInterval
	if interval <= 0 {
		interval = m.opts.ShowcaseStepInterval
	}

	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return ShowcaseResult{OK: false, Reason: "closed"}
	}
	if m.hasPendingApprovalLocked() {
		st := m.petState
		m.mu.Unlock()
		return ShowcaseResult{OK: true, State: st, Suppressed: true, Reason: "approval_pending"}
	}

	m.stopShowcaseLocked()
	m.cancelFallbackLocked()
	m.cancelSleepTimerLocked()

	steps := make([]showcaseStepSpec, 0, max(len(opts.MotionCatalog), len(model.CanonicalPetStates)))
	if len(opts.MotionCatalog) > 0 {
		if opts.StepInterval <= 0 && interval < 3600*time.Millisecond {
			interval = 3800 * time.Millisecond
		}
		for _, item := range opts.MotionCatalog {
			clipID := strings.TrimSpace(item.ID)
			if clipID == "" {
				continue
			}
			title := strings.TrimSpace(item.Name)
			if title == "" {
				title = clipID
			}
			steps = append(steps, showcaseStepSpec{
				State:       showcaseStateForClip(clipID),
				Title:       title,
				MotionLabel: clipID,
				ClipID:      clipID,
				Emoji:       strings.TrimSpace(item.Emoji),
				MemeLine:    strings.TrimSpace(item.MemeLine),
				PackID:      opts.PackID,
			})
		}
	}
	if len(steps) == 0 {
		for _, st := range model.CanonicalPetStates {
			spec := defaultShowcaseSpecs[st]
			if motion, ok := opts.MotionOverrides[st]; ok && motion != "" {
				if label, found := motionDisplayNames[motion]; found {
					spec.MotionLabel = label
				} else {
					spec.MotionLabel = motion
				}
			}
			steps = append(steps, spec)
		}
	}

	m.showcaseGen++
	gen := m.showcaseGen
	m.showcaseActive = true
	m.showcaseTotal = len(steps)
	m.showcaseStep = 1

	firstSpec := steps[0]
	bub := m.applyShowcaseStepLocked(firstSpec, 1, len(steps), interval)
	m.showcaseTimer = time.AfterFunc(interval, func() {
		m.advanceShowcase(gen, 1, steps, interval)
	})
	snap := m.snapshotLocked()
	m.mu.Unlock()

	if bub != nil {
		m.hub.Broadcast("bubble", bub)
	}
	m.hub.Broadcast("state", snap)
	if firstSpec.ClipID != "" {
		m.hub.Broadcast("motion_play", map[string]any{
			"clip":   firstSpec.ClipID,
			"label":  firstSpec.Title,
			"packId": firstSpec.PackID,
		})
	}

	return ShowcaseResult{
		OK:             true,
		ShowcaseActive: true,
		TotalSteps:     len(steps),
		StepMs:         int(interval.Milliseconds()),
		State:          snap.State,
	}
}

// StopShowcase stops an active showcase carousel and restores idle/working state.
func (m *Machine) StopShowcase() (model.StateSnapshot, bool) {
	m.mu.Lock()
	if !m.showcaseActive {
		snap := m.snapshotLocked()
		m.mu.Unlock()
		return snap, false
	}
	m.stopShowcaseLocked()
	if m.hasPendingApprovalLocked() {
		m.petState = model.StateApproval
	} else if len(m.sessions) > 0 {
		m.petState = model.StateWorking
	} else {
		m.petState = model.StateIdle
		m.resetSleepTimerLocked()
	}
	bub := m.newBubbleLocked("表情动作演示已停止~", model.EmotionNeutral, 2600, "status")
	m.bubble = bub
	snap := m.snapshotLocked()
	m.mu.Unlock()

	m.hub.Broadcast("bubble", bub)
	m.hub.Broadcast("state", snap)
	return snap, true
}

func (m *Machine) advanceShowcase(gen uint64, idx int, steps []showcaseStepSpec, interval time.Duration) {
	m.mu.Lock()
	if m.closed || !m.showcaseActive || m.showcaseGen != gen {
		m.mu.Unlock()
		return
	}

	var bub *model.Bubble
	var curSpec showcaseStepSpec
	if idx >= len(steps) {
		bub = m.finishShowcaseLocked()
	} else {
		curSpec = steps[idx]
		m.showcaseStep = idx + 1
		bub = m.applyShowcaseStepLocked(curSpec, idx+1, len(steps), interval)
		m.showcaseTimer = time.AfterFunc(interval, func() {
			m.advanceShowcase(gen, idx+1, steps, interval)
		})
	}
	snap := m.snapshotLocked()
	m.mu.Unlock()

	if bub != nil {
		m.hub.Broadcast("bubble", bub)
	}
	m.hub.Broadcast("state", snap)
	if curSpec.ClipID != "" {
		m.hub.Broadcast("motion_play", map[string]any{
			"clip":   curSpec.ClipID,
			"label":  curSpec.Title,
			"packId": curSpec.PackID,
		})
	}
}

func showcaseStateForClip(clipID string) model.PetState {
	lower := strings.ToLower(strings.TrimSpace(clipID))
	switch {
	case strings.Contains(lower, "sleep") || strings.Contains(lower, "lounge") || strings.Contains(lower, "nap"):
		return model.StateSleeping
	case strings.Contains(lower, "angry") || strings.Contains(lower, "stomp") || strings.Contains(lower, "jealous") || strings.Contains(lower, "ban_threat") || strings.Contains(lower, "tsun") || strings.Contains(lower, "deny"):
		return model.StateJealous
	case strings.Contains(lower, "busy") || strings.Contains(lower, "freeze") || strings.Contains(lower, "sigh") || strings.Contains(lower, "error") || strings.Contains(lower, "dizzy"):
		return model.StateError
	case strings.Contains(lower, "think"):
		return model.StateThinking
	case strings.Contains(lower, "work"):
		return model.StateWorking
	case strings.Contains(lower, "speak"):
		return model.StateSpeaking
	case strings.Contains(lower, "happy") || strings.Contains(lower, "bounce") || strings.Contains(lower, "spin") || strings.Contains(lower, "kiss") || strings.Contains(lower, "eat") || strings.Contains(lower, "pet") || strings.Contains(lower, "wiggle") || strings.Contains(lower, "wave") || strings.Contains(lower, "curtsy") || strings.Contains(lower, "magic"):
		return model.StateHappy
	default:
		return model.StateIdle
	}
}

func (m *Machine) applyShowcaseStepLocked(spec showcaseStepSpec, stepNum, total int, interval time.Duration) *model.Bubble {
	cfg := m.cfgStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	m.petState = spec.State
	emotion := p.EmotionForState(spec.State)
	var text string
	if spec.ClipID != "" {
		prefix := spec.Title
		if spec.Emoji != "" {
			prefix = spec.Emoji + " " + spec.Title
		}
		line := spec.MemeLine
		if line == "" {
			line = p.ShowcaseLineForUser(spec.State, cfg.UserNickname)
		}
		text = fmt.Sprintf("【%d/%d %s】%s", stepNum, total, prefix, line)
	} else {
		text = fmt.Sprintf("【%d/%d %s · %s】%s", stepNum, total, spec.Title, spec.MotionLabel, p.ShowcaseLineForUser(spec.State, cfg.UserNickname))
	}
	ttlMs := int(interval.Milliseconds()) + 900
	if ttlMs < 2200 {
		ttlMs = 2200
	}
	bub := m.newBubbleLocked(text, emotion, ttlMs, "showcase")
	m.bubble = bub
	return bub
}

func (m *Machine) finishShowcaseLocked() *model.Bubble {
	m.showcaseActive = false
	m.showcaseStep = 0
	m.showcaseTotal = 0
	m.showcaseTimer = nil

	cfg := m.cfgStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	var bub *model.Bubble
	if m.hasPendingApprovalLocked() {
		m.petState = model.StateApproval
		bub = m.newBubbleLocked("✨ 演示完毕，有操作正等待审批确认哦~", p.EmotionForState(model.StateApproval), 4200, "status")
	} else if len(m.sessions) > 0 {
		m.petState = model.StateWorking
		bub = m.newBubbleLocked("✨ 全套表情动作演示完毕，继续帮你盯着任务进度中~", p.EmotionForState(model.StateWorking), 4200, "status")
	} else {
		m.petState = model.StateIdle
		m.resetSleepTimerLocked()
		bub = m.newBubbleLocked(p.PickLineForUser("showcase_done", cfg.UserNickname), p.EmotionForState(model.StateHappy), 4500, "status")
	}
	m.bubble = bub
	return bub
}

func (m *Machine) stopShowcaseLocked() {
	m.showcaseGen++
	m.showcaseActive = false
	m.showcaseStep = 0
	m.showcaseTotal = 0
	if m.showcaseTimer != nil {
		m.showcaseTimer.Stop()
		m.showcaseTimer = nil
	}
}
