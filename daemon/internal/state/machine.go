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
	IdleFallbackDelay    time.Duration // default 6s for transient states (happy/error)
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

// Machine manages the 7-state pet FSM, bubbles, sessions, quota, interactions, and timers.
type Machine struct {
	mu        sync.Mutex
	cfgStore  *config.Store
	hub       *sse.Hub
	opts      Options
	now       func() time.Time
	bubbleSeq atomic.Uint64

	petState          model.PetState
	bubble            *model.Bubble
	quota             *model.QuotaInfo
	sessions          map[string]*model.ActiveSession
	sessionCwds       map[string]string
	completedTasks    []model.CompletedTask
	recentlyCompleted map[string]time.Time

	lastPokeAt    time.Time
	pokeStreak    int
	moodScore     int
	moodUpdatedAt time.Time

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
		cfgStore:          cfgStore,
		hub:               hub,
		opts:              opts,
		now:               nowFn,
		petState:          model.StateIdle,
		sessions:          make(map[string]*model.ActiveSession),
		sessionCwds:       make(map[string]string),
		recentlyCompleted: make(map[string]time.Time),
	}

	cfg := cfgStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	m.bubble = m.newBubbleLocked(p.PickLineForUser("idle", cfg.UserNickname), p.EmotionForState(model.StateIdle), 5000, "status")
	m.resetSleepTimerLocked()
	return m
}

const (
	moodMinScore      = -3
	moodMaxScore      = 5
	moodDecayInterval = 10 * time.Minute
	workingSessionTTL = 4 * time.Minute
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
	var quotaCopy *model.QuotaInfo
	if m.quota != nil {
		cp := *m.quota
		cp.Items = append([]model.QuotaItem{}, m.quota.Items...)
		quotaCopy = &cp
	}
	now := m.now()
	// Prune stale sessions that missed Stop/disconnect events so counts never drift.
	for id, s := range m.sessions {
		if !s.UpdatedAt.IsZero() && now.Sub(s.UpdatedAt) > workingSessionTTL {
			delete(m.sessions, id)
		}
	}
	sessions := make([]model.ActiveSession, 0, len(m.sessions))
	for _, s := range m.sessions {
		sessions = append(sessions, *s)
	}
	sort.Slice(sessions, func(i, j int) bool {
		return sessions[i].UpdatedAt.After(sessions[j].UpdatedAt)
	})
	// Prune completed tasks:
	// - Never double-count a conversation that is currently active.
	// - Subagent tasks have no IDE unread dot, so they keep the short rolling window (60s active / 20s idle).
	// - Root tasks stay visible until read in IDE, archived, resumed, or manually acknowledged.
	keepCompleted := make([]model.CompletedTask, 0, len(m.completedTasks))
	subagentMaxAge := 60 * time.Second
	if len(sessions) == 0 {
		subagentMaxAge = 20 * time.Second
	}
	for _, ct := range m.completedTasks {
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
		State:          m.petState,
		Bubble:         bubbleCopy,
		Quota:          quotaCopy,
		ActiveSessions: sessions,
		CompletedTasks: completedCopy,
		Config:         config.SanitizeForClient(m.cfgStore.Get()),
		MoodScore:      m.currentMoodScoreLocked(now),
		ShowcaseActive: m.showcaseActive,
		ShowcaseStep:   m.showcaseStep,
		ShowcaseTotal:  m.showcaseTotal,
	}
}

func (m *Machine) pruneOrphanCwdsLocked() {
	if len(m.sessionCwds) == 0 {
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
}

func (m *Machine) isBusyLocked() bool {
	if len(m.sessions) > 0 {
		return true
	}
	switch m.petState {
	case model.StateThinking, model.StateWorking, model.StateSpeaking:
		return true
	default:
		return false
	}
}

// SetState transitions the pet state, optionally sets a bubble, and broadcasts SSE.
// If fallbackToIdle > 0, schedules an automatic return to idle (or active state if busy).
func (m *Machine) SetState(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration) {
	m.setStateInternal(st, bubbleText, emotion, ttlMs, kind, fallbackToIdle, false, model.BubbleSource{})
}

// SetStateWithSource transitions the pet state and attaches originating session metadata to the bubble.
func (m *Machine) SetStateWithSource(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration, src model.BubbleSource) {
	m.setStateInternal(st, bubbleText, emotion, ttlMs, kind, fallbackToIdle, false, src)
}

// SetStateFromHook transitions the pet state for background IDE lifecycle hooks.
// If the user explicitly started an expression/motion showcase, hook transitions
// are deferred so background IDE activity never cuts the showcase short.
func (m *Machine) SetStateFromHook(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration) {
	m.setStateInternal(st, bubbleText, emotion, ttlMs, kind, fallbackToIdle, true, model.BubbleSource{})
}

// SetStateFromHookWithSource transitions the pet state from a background hook with bubble source metadata.
func (m *Machine) SetStateFromHookWithSource(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration, src model.BubbleSource) {
	m.setStateInternal(st, bubbleText, emotion, ttlMs, kind, fallbackToIdle, true, src)
}

func (m *Machine) setStateInternal(st model.PetState, bubbleText string, emotion model.Emotion, ttlMs int, kind string, fallbackToIdle time.Duration, preserveShowcase bool, src model.BubbleSource) {
	m.mu.Lock()
	if preserveShowcase && m.showcaseActive {
		snap := m.snapshotLocked()
		m.mu.Unlock()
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
		m.bubble = m.newBubbleWithSourceLocked(bubbleText, emotion, ttlMs, kind, src)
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
	return m.ShowBubbleWithSource(text, emotion, ttlMs, kind, model.BubbleSource{})
}

// ShowBubbleWithSource updates only the bubble text with originating session metadata and broadcasts "bubble" + "state".
func (m *Machine) ShowBubbleWithSource(text string, emotion model.Emotion, ttlMs int, kind string, src model.BubbleSource) model.Bubble {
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
	b := m.newBubbleWithSourceLocked(text, emotion, ttlMs, kind, src)
	m.bubble = b
	snap := m.snapshotLocked()
	m.mu.Unlock()

	m.hub.Broadcast("bubble", b)
	m.hub.Broadcast("state", snap)
	return *b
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

// SessionTitleHint returns the last known user input or non-generic summary for convID.
func (m *Machine) SessionTitleHint(convID string) string {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return ""
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if s, ok := m.sessions[convID]; ok {
		if hint := strings.TrimSpace(s.LastUserInput); hint != "" && hint != "子任务" {
			return hint
		}
	}
	for i := len(m.completedTasks) - 1; i >= 0; i-- {
		ct := m.completedTasks[i]
		if ct.ConversationID != convID {
			continue
		}
		hint := strings.TrimSpace(ct.Summary)
		if hint != "" && hint != "已完成任务" && hint != "子任务" {
			return hint
		}
	}
	return ""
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
// local state DB, transcript tail inspection, and annotations read/archive state.
type LSConvState struct {
	RunState           string
	Title              string
	Summary            string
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

// ReconcileResult describes changes from a reconcile tick.
type ReconcileResult struct {
	Changed bool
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

// ReconcileSessionsDetailed performs session reconciliation and syncs pet FSM state.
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

	// Clean expired entries from recentlyCompleted map.
	for id, t := range m.recentlyCompleted {
		if now.Sub(t) > 15*time.Second {
			delete(m.recentlyCompleted, id)
		}
	}

	// 1. Reconcile existing tracked sessions against live LS + local DB + transcript states.
	for id, s := range m.sessions {
		if ls, found := lsStates[id]; found {
			switch ls.RunState {
			case "RUN_STATE_RUNNING":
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
				// Guard against transient hook-before-LS race: a brand-new session updated by
				// SessionStart/PreInvocation within the last 4s may still show RUN_STATE_IDLE
				// in ListConversations before LS flips to RUN_STATE_RUNNING.
				if !ls.TranscriptTerminal && !ls.TranscriptCanceled && !s.UpdatedAt.IsZero() && now.Sub(s.UpdatedAt) < 4*time.Second {
					continue
				}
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
		// otherwise enforce unified TTL pruning.
		if isOrphanTerminal != nil && (s.AgentID == "" || s.AgentID == agents.AgentAGY) && isOrphanTerminal(id) {
			delete(m.sessions, id)
			m.recentlyCompleted[id] = now
			changed = true
			continue
		}
		if !s.UpdatedAt.IsZero() && now.Sub(s.UpdatedAt) > workingSessionTTL {
			delete(m.sessions, id)
			changed = true
		}
	}

	// 2. Discover running Antigravity conversations (including subagents, even across daemon restarts!).
	for id, ls := range lsStates {
		if ls.RunState != "RUN_STATE_RUNNING" {
			continue
		}
		if isOwnConv != nil && isOwnConv(id) {
			continue
		}
		// Prevent resurrection right after Stop/Cancel hook while LS still lags on RUN_STATE_RUNNING.
		if doneAt, recent := m.recentlyCompleted[id]; recent && now.Sub(doneAt) <= 6*time.Second {
			continue
		}
		if _, exists := m.sessions[id]; !exists {
			title := ls.Title
			if title == "" {
				title = ls.Summary
			}
			sess := &model.ActiveSession{
				ConversationID: id,
				AgentID:        "agy",
				AgentName:      "Antigravity",
				LastUserInput:  title,
				Status:         "working",
				StartedAt:      now,
				UpdatedAt:      now,
			}
			m.sessions[id] = sess
			m.removeFromCompletedLocked(id)
			changed = true
		}
	}

	// 3. Reconcile completedTasks:
	// - Remove entries that became active again.
	// - Age out subagent entries after the short rolling window (no IDE unread dot).
	// - Clear Antigravity root entries once viewed in IDE (last_user_view_time >= completedAt) or archived.
	beforeDone := len(m.completedTasks)
	if beforeDone > 0 {
		subagentMaxAge := 60 * time.Second
		if len(m.sessions) == 0 {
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

	// 4. Reconcile-driven pet FSM sync.
	if len(m.sessions) > 0 {
		if !m.showcaseActive && (m.petState == model.StateIdle || m.petState == model.StateSleeping) {
			m.petState = model.StateWorking
			m.cancelSleepTimerLocked()
			changed = true
		}
	} else if !m.showcaseActive && (m.petState == model.StateWorking || m.petState == model.StateThinking) {
		m.petState = model.StateIdle
		m.resetSleepTimerLocked()
		changed = true
	}

	if !changed {
		m.mu.Unlock()
		return ReconcileResult{Changed: false}
	}
	snap := m.snapshotLocked()
	m.mu.Unlock()
	m.hub.Broadcast("state", snap)
	return ReconcileResult{Changed: true}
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

// Interact handles pet / poke / double_click interactions.
func (m *Machine) Interact(action, _ string, count int) InteractResult {
	cfg := m.cfgStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	now := m.now()

	m.mu.Lock()

	switch action {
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
		b := m.newBubbleLocked(text, p.EmotionForState(model.StateHappy), 8500, "interact")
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
			nextState = model.StateHappy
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
		b := m.newBubbleLocked(text, emotion, 8500, "interact")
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
		b := m.newBubbleLocked(text, p.EmotionForState(model.StateHappy), 8500, "interact")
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
	return m.newBubbleWithSourceLocked(text, emotion, ttlMs, kind, model.BubbleSource{})
}

func (m *Machine) newBubbleWithSourceLocked(text string, emotion model.Emotion, ttlMs int, kind string, src model.BubbleSource) *model.Bubble {
	return &model.Bubble{
		ID:             fmt.Sprintf("b-%d", m.bubbleSeq.Add(1)),
		Text:           text,
		Emotion:        emotion,
		TTLMs:          ttlMs,
		Kind:           kind,
		ProjectName:    strings.TrimSpace(src.ProjectName),
		SessionTitle:   strings.TrimSpace(src.SessionTitle),
		AgentName:      strings.TrimSpace(src.AgentName),
		ConversationID: strings.TrimSpace(src.ConversationID),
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
		if len(m.sessions) > 0 {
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
		if m.closed || m.petState != model.StateIdle || len(m.sessions) > 0 {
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
	model.StateHappy:    {State: model.StateHappy, Title: "开心", MotionLabel: "欢呼跳跃"},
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

	m.mu.Lock()
	if !m.closed && m.showcaseActive && m.showcaseGen == gen {
		m.showcaseTimer = time.AfterFunc(interval, func() {
			m.advanceShowcase(gen, 1, steps, interval)
		})
	}
	m.mu.Unlock()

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
	if len(m.sessions) > 0 {
		m.petState = model.StateWorking
	} else {
		m.petState = model.StateIdle
		m.resetSleepTimerLocked()
	}
	bub := m.newBubbleLocked("好，演示收工~", model.EmotionNeutral, 2600, "status")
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
	m.showcaseTimer = nil

	var bub *model.Bubble
	var curSpec showcaseStepSpec
	scheduleNext := false
	if idx >= len(steps) {
		bub = m.finishShowcaseLocked()
	} else {
		curSpec = steps[idx]
		m.showcaseStep = idx + 1
		bub = m.applyShowcaseStepLocked(curSpec, idx+1, len(steps), interval)
		scheduleNext = true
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

	if scheduleNext {
		m.mu.Lock()
		if !m.closed && m.showcaseActive && m.showcaseGen == gen {
			m.showcaseTimer = time.AfterFunc(interval, func() {
				m.advanceShowcase(gen, idx+1, steps, interval)
			})
		}
		m.mu.Unlock()
	}
}

func showcaseStateForClip(clipID string) model.PetState {
	lower := strings.ToLower(strings.TrimSpace(clipID))
	switch {
	case strings.Contains(lower, "sleep") || strings.Contains(lower, "lounge") || strings.Contains(lower, "nap"):
		return model.StateSleeping
	case strings.Contains(lower, "busy") || strings.Contains(lower, "freeze") || strings.Contains(lower, "sigh") || strings.Contains(lower, "error") || strings.Contains(lower, "dizzy") || strings.Contains(lower, "angry") || strings.Contains(lower, "stomp") || strings.Contains(lower, "deny"):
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
	if len(m.sessions) > 0 {
		m.petState = model.StateWorking
		bub = m.newBubbleLocked("演示收工，继续帮你盯着任务~", p.EmotionForState(model.StateWorking), 4200, "status")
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
