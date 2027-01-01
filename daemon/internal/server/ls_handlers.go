package server

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
)

const (
	defaultReconcileFastInterval    = 2500 * time.Millisecond
	defaultReconcileUnreadInterval  = 3 * time.Second
	defaultReconcileUnreadWindow    = 3 * time.Minute
	defaultReconcileMaxIdleInterval = 15 * time.Second
	defaultReconcileActivityWindow  = 15 * time.Second
)

type reconcileTracker struct {
	mu                  sync.Mutex
	reconcileRunMu      sync.Mutex
	reconcileCoalesceMu sync.Mutex
	reconcileScheduled  bool
	inspectConvsFn      func() (map[string]agy.LocalConvState, bool)
	inspectConvFn       func(string) (agy.LocalConvState, bool)
	inspectTranscriptFn func(string) agy.TranscriptTailState
	inspectAnnotationFn func(string) agy.AnnotationState
	wakeCh              chan struct{}
	lastActivityAt      time.Time
	fastInterval        time.Duration
	maxIdleInterval     time.Duration
	activityWindow      time.Duration
}

var (
	reconcileTrackersMu sync.Mutex
	reconcileTrackers   = make(map[*Server]*reconcileTracker)
)

func (s *Server) getReconcileTracker() *reconcileTracker {
	reconcileTrackersMu.Lock()
	defer reconcileTrackersMu.Unlock()
	tr, ok := reconcileTrackers[s]
	if !ok {
		tr = &reconcileTracker{
			wakeCh:          make(chan struct{}, 1),
			fastInterval:    defaultReconcileFastInterval,
			maxIdleInterval: defaultReconcileMaxIdleInterval,
			activityWindow:  defaultReconcileActivityWindow,
		}
		reconcileTrackers[s] = tr
	}
	return tr
}

func (s *Server) setReconcileTimingForTest(fast, maxIdle, activityWindow time.Duration) {
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	if fast > 0 {
		tr.fastInterval = fast
	}
	if maxIdle > 0 {
		tr.maxIdleInterval = maxIdle
	}
	if activityWindow >= 0 {
		tr.activityWindow = activityWindow
	}
	tr.mu.Unlock()
	s.notifyReconcileActivity()
}

// notifyReconcileActivity records recent hook/dispatch/LS activity and wakes
// sessionReconcileLoop out of any long idle backoff back to the fast 2.5s cadence.
func (s *Server) notifyReconcileActivity() {
	if s.closeCtx != nil && s.closeCtx.Err() != nil {
		return
	}
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	tr.lastActivityAt = time.Now()
	ch := tr.wakeCh
	tr.mu.Unlock()
	select {
	case ch <- struct{}{}:
	default:
	}
}

func computeAdaptiveReconcileInterval(
	prev, fast, maxIdle, activityWindow time.Duration,
	now, lastActivityAt time.Time,
	hasActiveWork bool,
) time.Duration {
	if fast <= 0 {
		fast = defaultReconcileFastInterval
	}
	if maxIdle < fast {
		maxIdle = fast
	}
	if hasActiveWork {
		return fast
	}
	if !lastActivityAt.IsZero() && activityWindow > 0 && now.Sub(lastActivityAt) < activityWindow {
		return fast
	}
	if prev < fast {
		return fast
	}
	next := prev * 2
	if next > maxIdle {
		next = maxIdle
	}
	return next
}

func (s *Server) hasActiveReconcileWork() bool {
	if s.deps.Machine == nil {
		return false
	}
	snap := s.deps.Machine.Snapshot()
	if len(snap.ActiveSessions) > 0 {
		return true
	}
	switch snap.State {
	case model.StateThinking, model.StateWorking:
		return true
	}
	return false
}

func (s *Server) hasRecentUnreadAGYCompletedTasks(now time.Time) bool {
	if s.deps.Machine == nil {
		return false
	}
	for _, ct := range s.deps.Machine.Snapshot().CompletedTasks {
		if !ct.IsSubagent && (ct.AgentID == "" || ct.AgentID == agents.AgentAGY) {
			if ct.CompletedAt.IsZero() || now.Sub(ct.CompletedAt) <= defaultReconcileUnreadWindow {
				return true
			}
		}
	}
	return false
}

func (s *Server) nextReconcileInterval(tr *reconcileTracker, prev time.Duration, now time.Time) time.Duration {
	tr.mu.Lock()
	fast := tr.fastInterval
	maxIdle := tr.maxIdleInterval
	window := tr.activityWindow
	lastAct := tr.lastActivityAt
	tr.mu.Unlock()
	// While recent unread Antigravity completed tasks exist (within 3 minutes of completion),
	// cap idle polling at 3s so opening the conversation in the IDE clears the pet badge promptly,
	// then back off to the 15s idle interval once tasks age past the recent window.
	if s.hasRecentUnreadAGYCompletedTasks(now) && maxIdle > defaultReconcileUnreadInterval {
		maxIdle = defaultReconcileUnreadInterval
		if maxIdle < fast {
			maxIdle = fast
		}
	}
	return computeAdaptiveReconcileInterval(prev, fast, maxIdle, window, now, lastAct, s.hasActiveReconcileWork())
}

func (s *Server) cleanupReconcileTracker() {
	reconcileTrackersMu.Lock()
	delete(reconcileTrackers, s)
	reconcileTrackersMu.Unlock()
}

func (s *Server) setLocalInspectorsForTest(
	convsFn func() (map[string]agy.LocalConvState, bool),
	convFn func(string) (agy.LocalConvState, bool),
	transcriptFn func(string) agy.TranscriptTailState,
) {
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	tr.inspectConvsFn = convsFn
	tr.inspectConvFn = convFn
	tr.inspectTranscriptFn = transcriptFn
	tr.mu.Unlock()
}

func (s *Server) inspectLocalConversations() (map[string]agy.LocalConvState, bool) {
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	fn := tr.inspectConvsFn
	tr.mu.Unlock()
	if fn != nil {
		return fn()
	}
	return agy.InspectLocalConversations()
}

func (s *Server) inspectLocalConversation(convID string) (agy.LocalConvState, bool) {
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	fn := tr.inspectConvFn
	tr.mu.Unlock()
	if fn != nil {
		return fn(convID)
	}
	return agy.InspectLocalConversation(convID)
}

func (s *Server) setAnnotationInspectorForTest(fn func(string) agy.AnnotationState) {
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	tr.inspectAnnotationFn = fn
	tr.mu.Unlock()
}

func (s *Server) inspectAnnotation(convID string) agy.AnnotationState {
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	fn := tr.inspectAnnotationFn
	tr.mu.Unlock()
	if fn != nil {
		return fn(convID)
	}
	return agy.InspectConversationAnnotation(convID)
}

func (s *Server) inspectTranscript(convID string) agy.TranscriptTailState {
	tr := s.getReconcileTracker()
	tr.mu.Lock()
	fn := tr.inspectTranscriptFn
	tr.mu.Unlock()
	if fn != nil {
		return fn(convID)
	}
	return agy.InspectConversationTranscript(convID)
}

func formatSubagentTitle(title, parentTitle string) string {
	title = strings.TrimSpace(title)
	if title != "" {
		if strings.HasPrefix(title, "子任务") {
			return title
		}
		return "子任务 · " + title
	}
	parentTitle = strings.TrimSpace(parentTitle)
	if parentTitle != "" {
		if strings.HasPrefix(parentTitle, "子任务") {
			return parentTitle
		}
		return "子任务 · " + parentTitle
	}
	return "子任务"
}

func (s *Server) subagentInfo(convID string) (bool, string) {
	if strings.TrimSpace(convID) == "" {
		return false, ""
	}
	loc, ok := s.inspectLocalConversation(convID)
	if !ok || strings.TrimSpace(loc.ParentConversationID) == "" {
		return false, ""
	}
	parentTitle := ""
	if strings.TrimSpace(loc.Title) == "" {
		if ploc, ok := s.inspectLocalConversation(strings.TrimSpace(loc.ParentConversationID)); ok {
			parentTitle = strings.TrimSpace(ploc.Title)
		}
	}
	return true, formatSubagentTitle(loc.Title, parentTitle)
}

func (s *Server) isSubagentConversation(convID string) bool {
	isSub, _ := s.subagentInfo(convID)
	return isSub
}

func mapLocalStatusToRunState(status string) string {
	switch strings.ToUpper(strings.TrimSpace(status)) {
	case "CASCADE_RUN_STATUS_RUNNING", "RUN_STATE_RUNNING":
		return "RUN_STATE_RUNNING"
	case "CASCADE_RUN_STATUS_IDLE", "RUN_STATE_IDLE":
		return "RUN_STATE_IDLE"
	case "CASCADE_RUN_STATUS_CANCELLING", "CASCADE_RUN_STATUS_CANCELED", "CASCADE_RUN_STATUS_CANCELLED", "RUN_STATE_CANCELLING":
		return "RUN_STATE_CANCELLING"
	default:
		return ""
	}
}

func (s *Server) sessionReconcileLoop() {
	tr := s.getReconcileTracker()
	defer s.cleanupReconcileTracker()

	tr.mu.Lock()
	interval := tr.fastInterval
	wakeCh := tr.wakeCh
	tr.mu.Unlock()

	timer := time.NewTimer(interval)
	defer timer.Stop()
	lastRunAt := time.Now()

	resetTimer := func(d time.Duration) {
		if d < time.Millisecond {
			d = time.Millisecond
		}
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timer.Reset(d)
	}

	for {
		select {
		case <-s.closeCtx.Done():
			return
		case <-wakeCh:
			tr.mu.Lock()
			fast := tr.fastInterval
			tr.mu.Unlock()
			// Only interrupt the timer when currently backed off in idle mode (or if fast interval shrank).
			// While already running at the fast 2.5s cadence, refreshing lastActivityAt is sufficient.
			if interval <= fast {
				continue
			}
			now := time.Now()
			if now.Sub(lastRunAt) >= fast {
				s.reconcileSessionsOnce()
				lastRunAt = time.Now()
				interval = s.nextReconcileInterval(tr, fast, lastRunAt)
				resetTimer(interval)
			} else {
				interval = fast
				remaining := fast - now.Sub(lastRunAt)
				resetTimer(remaining)
			}
		case <-timer.C:
			s.reconcileSessionsOnce()
			lastRunAt = time.Now()
			interval = s.nextReconcileInterval(tr, interval, lastRunAt)
			resetTimer(interval)
		}
	}
}

// triggerReconcileAsync coalesces bursts of hook/LS reconcile requests into a single serialized background pass.
func (s *Server) triggerReconcileAsync() {
	if s.deps.Machine == nil || s.closeCtx.Err() != nil {
		return
	}
	tr := s.getReconcileTracker()
	tr.reconcileCoalesceMu.Lock()
	if tr.reconcileScheduled {
		tr.reconcileCoalesceMu.Unlock()
		return
	}
	tr.reconcileScheduled = true
	tr.reconcileCoalesceMu.Unlock()

	go func() {
		for {
			tr.reconcileCoalesceMu.Lock()
			tr.reconcileScheduled = false
			tr.reconcileCoalesceMu.Unlock()
			if s.closeCtx.Err() != nil {
				return
			}
			s.reconcileSessionsOnce()
			tr.reconcileCoalesceMu.Lock()
			again := tr.reconcileScheduled
			tr.reconcileCoalesceMu.Unlock()
			if !again {
				return
			}
		}
	}()
}

func (s *Server) reconcileSessionsOnce() {
	if s.deps.Machine == nil {
		return
	}
	tr := s.getReconcileTracker()
	tr.reconcileRunMu.Lock()
	defer tr.reconcileRunMu.Unlock()

	lsMap := map[string]state.LSConvState{}

	// Always read Antigravity's local SQLite conversation DB on every tick regardless of LSConnected().
	localConvs, localOK := s.inspectLocalConversations()

	// Graceful LS degradation: when LS is disconnected, silently skip LS RPC calls and NEVER
	// emit noisy error bubbles or speech alerts. Local DB + hooks + transcript.jsonl remain active.
	if s.deps.Dispatcher != nil {
		s.broadcastLSStatusIfChanged()
		if s.deps.Dispatcher.LSConnected() {
			ctx, cancel := context.WithTimeout(s.closeCtx, 2*time.Second)
			convs, err := s.deps.Dispatcher.ListConversations(ctx, 50)
			cancel()
			s.broadcastLSStatusIfChanged()
			if err == nil {
				for _, c := range convs {
					lsMap[c.ID] = state.LSConvState{
						RunState: c.RunState,
						Title:    c.Title,
						Summary:  c.Summary,
					}
				}
			}
		}
	}

	// Merge local SQLite ground-truth states (works under RUN_STATE_RUNNING and when LS is offline).
	if localOK {
		for id, loc := range localConvs {
			st, exists := lsMap[id]
			if st.Title == "" && strings.TrimSpace(loc.Title) != "" {
				st.Title = strings.TrimSpace(loc.Title)
			}
			if strings.TrimSpace(loc.ParentConversationID) != "" {
				st.IsSubagent = true
			}
			if !exists || st.RunState == "" {
				if mapped := mapLocalStatusToRunState(loc.Status); mapped != "" {
					st.RunState = mapped
				}
			}
			lsMap[id] = st
		}
	}

	// Enrich subagent titles cleanly so tooltips distinguish subagents from root tasks.
	for id, st := range lsMap {
		if !st.IsSubagent {
			continue
		}
		parentTitle := ""
		if strings.TrimSpace(st.Title) == "" && localOK {
			if loc, ok := localConvs[id]; ok {
				parentID := strings.TrimSpace(loc.ParentConversationID)
				if parentID != "" {
					if ploc, ok := localConvs[parentID]; ok && strings.TrimSpace(ploc.Title) != "" {
						parentTitle = strings.TrimSpace(ploc.Title)
					} else if pls, ok := lsMap[parentID]; ok && strings.TrimSpace(pls.Title) != "" {
						parentTitle = strings.TrimSpace(pls.Title)
					} else if ploc, ok := s.inspectLocalConversation(parentID); ok && strings.TrimSpace(ploc.Title) != "" {
						parentTitle = strings.TrimSpace(ploc.Title)
					}
				}
			}
		}
		st.Title = formatSubagentTitle(st.Title, parentTitle)
		lsMap[id] = st
	}

	// Track currently active session IDs and unread completed AGY tasks so we inspect
	// transcripts and annotations only when needed.
	snapBefore := s.deps.Machine.Snapshot()
	activeIDs := make(map[string]bool, len(snapBefore.ActiveSessions))
	for _, sess := range snapBefore.ActiveSessions {
		activeIDs[sess.ConversationID] = true
	}
	unreadAGYIDs := make(map[string]bool)
	for _, ct := range snapBefore.CompletedTasks {
		if !ct.IsSubagent && (ct.AgentID == "" || ct.AgentID == agents.AgentAGY) {
			unreadAGYIDs[ct.ConversationID] = true
		}
	}

	// Apply transcript heuristics / passive-wait filtering (including subagents).
	for id, st := range lsMap {
		if st.RunState == "RUN_STATE_RUNNING" || activeIDs[id] {
			tail := s.inspectTranscript(id)
			if tail.Found {
				st.TranscriptTerminal = tail.IsTerminal
				st.TranscriptCanceled = tail.IsCanceled
				if tail.IsPassiveWait {
					st.RunState = "RUN_STATE_IDLE"
					st.TranscriptCanceled = true
				}
			}
			lsMap[id] = st
		}
	}

	// Attach Antigravity read/archive state (annotations/<id>.pbtxt) for tracked unread
	// completed tasks and root conversations transitioning to IDLE so viewed/archived
	// conversations clear from the pet task badge automatically.
	for id := range unreadAGYIDs {
		ann := s.inspectAnnotation(id)
		if !ann.Exists {
			continue
		}
		st := lsMap[id]
		st.Archived = ann.Archived
		st.LastUserViewTime = ann.LastUserViewTime
		lsMap[id] = st
	}
	for id := range activeIDs {
		if unreadAGYIDs[id] {
			continue
		}
		st, ok := lsMap[id]
		if !ok || st.IsSubagent || st.RunState != "RUN_STATE_IDLE" {
			continue
		}
		ann := s.inspectAnnotation(id)
		if !ann.Exists {
			continue
		}
		st.Archived = ann.Archived
		st.LastUserViewTime = ann.LastUserViewTime
		lsMap[id] = st
	}

	// Pre-compute own-conversation and orphan-terminal maps BEFORE acquiring Machine.mu
	// so ReconcileSessionsDetailed performs strictly O(1) in-memory lookups with zero sqlite3/disk I/O.
	ownConv := make(map[string]bool)
	for id, st := range lsMap {
		if st.RunState != "RUN_STATE_RUNNING" {
			continue
		}
		if s.isIgnoredProbeConv(id) || (s.deps.Companion != nil && s.deps.Companion.IsOwnHook(id, "", "")) {
			ownConv[id] = true
		}
	}
	orphanTerminal := make(map[string]bool)
	for _, sess := range snapBefore.ActiveSessions {
		convID := sess.ConversationID
		if _, found := lsMap[convID]; found {
			continue
		}
		if sess.AgentID != "" && sess.AgentID != agents.AgentAGY {
			continue
		}
		if localOK {
			if loc, ok := localConvs[convID]; ok {
				if loc.Status == "CASCADE_RUN_STATUS_IDLE" {
					orphanTerminal[convID] = true
					continue
				}
			} else if loc, ok := s.inspectLocalConversation(convID); ok {
				if loc.Status == "CASCADE_RUN_STATUS_IDLE" {
					orphanTerminal[convID] = true
					continue
				}
			}
		}
		tail := s.inspectTranscript(convID)
		if !tail.Found {
			continue
		}
		if tail.IsPassiveWait || (tail.IsTerminal && !tail.HasPendingToolCall) {
			orphanTerminal[convID] = true
		}
	}

	var isOwn func(string) bool
	if ownConv != nil {
		isOwn = func(id string) bool {
			return ownConv[id]
		}
	}
	isOrphanTerminal := func(convID string) bool {
		return orphanTerminal[convID]
	}
	_ = s.deps.Machine.ReconcileSessionsDetailed(lsMap, isOwn, isOrphanTerminal)
}

func (s *Server) handleQuotaRefresh(w http.ResponseWriter, r *http.Request) {
	q, err := s.deps.Quota.Fetch(r.Context())
	s.deps.Machine.SetQuota(q)
	if err != nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":    false,
			"error": err.Error(),
			"quota": q,
		})
		return
	}
	writeJSON(w, http.StatusOK, q)
}

func (s *Server) handleLSConnect(w http.ResponseWriter, r *http.Request) {
	if s.deps.Dispatcher == nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"lsConnected": false,
		})
		return
	}
	// Capture runtime LS context into memory ONLY (never logged, never persisted).
	changed := s.deps.Dispatcher.UpdateLSContext(
		r.Header.Get("X-AGY-LS-Address"),
		r.Header.Get("X-AGY-CSRF-Token"),
		r.Header.Get("X-AGY-Project-Id"),
	)
	if changed {
		log.Printf("LS context synced via /api/ls/connect: %s", s.deps.Dispatcher.LSContextSummary())
		s.notifyReconcileActivity()
		s.triggerReconcileAsync()
	}
	s.broadcastLSStatusIfChanged()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"lsConnected": s.deps.Dispatcher.LSConnected(),
	})
}

func (s *Server) handleHook(w http.ResponseWriter, r *http.Request) {
	event := r.PathValue("event")
	s.notifyReconcileActivity()

	// Capture runtime LS context into memory ONLY (never logged, never persisted).
	if s.deps.Dispatcher != nil {
		if s.deps.Dispatcher.UpdateLSContext(
			r.Header.Get("X-AGY-LS-Address"),
			r.Header.Get("X-AGY-CSRF-Token"),
			r.Header.Get("X-AGY-Project-Id"),
		) {
			log.Printf("LS context updated from hook %s: %s", event, s.deps.Dispatcher.LSContextSummary())
			s.triggerReconcileAsync()
		}
		s.broadcastLSStatusIfChanged()
	}

	var payload model.HookPayload
	bodyBytes, err := io.ReadAll(io.LimitReader(r.Body, 4<<20))
	if err == nil && len(bodyBytes) > 0 {
		_ = json.Unmarshal(bodyBytes, &payload)
	}
	if payload.HookEventName == "" {
		payload.HookEventName = event
	}

	// Anti-self-loop filter: ignore hooks generated by our own companion brain agy process.
	// IMPORTANT: PreToolUse must explicitly return {"decision":"allow"} (empty {} denies in Antigravity!).
	if s.deps.Companion != nil && s.deps.Companion.IsOwnHook(payload.ConversationID, payload.TranscriptPath, payload.LastUserInput) {
		if event == "PreToolUse" {
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
		} else {
			writeJSON(w, http.StatusOK, map[string]any{})
		}
		return
	}

	// Track subagent conversations in activeSessions / completedTasks just like root tasks,
	// enriching empty titles from local DB while keeping bubbles quiet and skipping TTS on Stop.
	isSubagent, subagentTitle := s.subagentInfo(payload.ConversationID)
	effectiveInput := strings.TrimSpace(payload.LastUserInput)
	if isSubagent && effectiveInput == "" {
		effectiveInput = subagentTitle
	}
	if strings.TrimSpace(payload.Cwd) == "" && len(payload.WorkspacePaths) > 0 {
		payload.Cwd = strings.TrimSpace(payload.WorkspacePaths[0])
	}

	// Ignore ephemeral /tmp and workspace-less antigravity-cli probe hooks so other sessions'
	// CLI self-tests do not pollute activeSessions, completedTasks, bubbles, or TTS reports.
	// IMPORTANT: PreToolUse MUST still return {"decision":"allow"}.
	// Always let swarm_wait PreToolUse proceed to its cleanup branch so an already-tracked session can park cleanly.
	isSwarmWaitPreTool := event == "PreToolUse" && payload.ToolCall != nil && strings.EqualFold(strings.TrimSpace(payload.ToolCall.Name), "swarm_wait")
	if !isSwarmWaitPreTool && s.shouldIgnoreEphemeralProbe(payload.ConversationID, payload.Cwd, payload.TranscriptPath) {
		if event == "Stop" {
			log.Printf("hook ignored ephemeral probe: event=%s convID=%s cwd=%q", event, payload.ConversationID, payload.Cwd)
		}
		if event == "PreToolUse" {
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
		} else {
			writeJSON(w, http.StatusOK, map[string]any{})
		}
		return
	}

	cfg := s.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)

	agyName := agents.DisplayName(agents.AgentAGY)

	switch event {
	case "SessionStart":
		s.deps.Machine.ClearRecentlyCompleted(payload.ConversationID)
		s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, "", effectiveInput, "thinking")
		bubble := ""
		if !isSubagent {
			bubble = p.PickLineForUser("session_start", cfg.UserNickname)
		}
		s.deps.Machine.SetStateFromHook(model.StateThinking, bubble, p.EmotionForState(model.StateThinking), 5000, "status", 0)
		writeJSON(w, http.StatusOK, map[string]any{})

	case "PreInvocation":
		s.deps.Machine.ClearRecentlyCompleted(payload.ConversationID)
		s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, "", effectiveInput, "thinking")
		bubble := ""
		if !isSubagent && payload.InvocationNum == 0 {
			bubble = p.PickLineForUser("thinking", cfg.UserNickname)
		}
		s.deps.Machine.SetStateFromHook(model.StateThinking, bubble, p.EmotionForState(model.StateThinking), 5000, "status", 0)
		writeJSON(w, http.StatusOK, map[string]any{})

	case "PreToolUse":
		toolName := ""
		if payload.ToolCall != nil {
			toolName = payload.ToolCall.Name
		}
		// Passive swarm park tool is not active work; remove if previously tracked and allow immediately.
		if strings.EqualFold(strings.TrimSpace(toolName), "swarm_wait") {
			s.deps.Machine.RemoveSession(payload.ConversationID)
			if snap := s.deps.Machine.Snapshot(); len(snap.ActiveSessions) == 0 {
				s.deps.Machine.SetStateFromHook(model.StateIdle, "", p.EmotionForState(model.StateIdle), 0, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
			return
		}
		s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, toolName, effectiveInput, "working")
		s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 4000, "status", 0)
		writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})

	case "PostToolUse":
		if s.deps.Machine.WasRecentlyCompleted(payload.ConversationID, 3*time.Second) {
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		toolName := ""
		if payload.ToolCall != nil {
			toolName = payload.ToolCall.Name
		}
		if strings.EqualFold(strings.TrimSpace(toolName), "swarm_wait") {
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, toolName, effectiveInput, "working")
		if payload.Error != "" {
			if !s.isReportSpeaking() && !s.hasActiveVoiceTurn() {
				errBubble := ""
				if !isSubagent {
					errBubble = p.PickLineForUser("error", cfg.UserNickname)
				}
				s.deps.Machine.SetStateFromHook(model.StateError, errBubble, p.EmotionForState(model.StateError), 5000, "error", 6*time.Second)
			}
		} else {
			s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 3000, "status", 0)
		}
		writeJSON(w, http.StatusOK, map[string]any{})

	case "PostInvocation":
		if s.deps.Machine.WasRecentlyCompleted(payload.ConversationID, 3*time.Second) {
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, "", effectiveInput, "thinking")
		snap := s.deps.Machine.Snapshot()
		if snap.State != model.StateError {
			s.deps.Machine.SetStateFromHook(model.StateThinking, "", p.EmotionForState(model.StateThinking), 3000, "status", 0)
		}
		writeJSON(w, http.StatusOK, map[string]any{})

	case "Stop":
		if payload.ContinuationActive {
			s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, "", effectiveInput, "thinking")
			s.deps.Machine.SetStateFromHook(model.StateThinking, "", p.EmotionForState(model.StateThinking), 3000, "status", 0)
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		isCanceled := strings.EqualFold(payload.TerminationReason, "USER_CANCELED") ||
			strings.EqualFold(payload.TerminationReason, "USER_CANCELLED")
		if isCanceled {
			remaining := s.deps.Machine.CancelSession(payload.ConversationID)
			if remaining > 0 {
				s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 0, "status", 0)
			} else {
				s.deps.Machine.SetStateFromHook(model.StateIdle, "", p.EmotionForState(model.StateIdle), 0, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		isErr := payload.Error != "" || strings.EqualFold(payload.TerminationReason, "ERROR")
		statusLabel := "done"
		if isErr {
			statusLabel = "error"
		}
		stopSummary := strings.TrimSpace(payload.LastUserInput)
		if stopSummary == "" && isSubagent {
			existingInput := ""
			for _, sess := range s.deps.Machine.Snapshot().ActiveSessions {
				if sess.ConversationID == payload.ConversationID {
					existingInput = strings.TrimSpace(sess.LastUserInput)
					break
				}
			}
			if existingInput == "" || (existingInput == "子任务" && subagentTitle != "子任务") {
				stopSummary = subagentTitle
			}
		}
		var remaining int
		if isSubagent {
			remaining = s.deps.Machine.CompleteSubagentSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.Cwd, stopSummary, statusLabel)
		} else {
			remaining = s.deps.Machine.CompleteSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.Cwd, stopSummary, statusLabel)
		}
		if !s.isReportSpeaking() && !s.hasActiveVoiceTurn() {
			if isErr {
				s.deps.Machine.SetStateFromHook(model.StateError, "", p.EmotionForState(model.StateError), 0, "error", 6*time.Second)
			} else if remaining > 0 {
				// Another concurrent task is still running: briefly celebrate (1.8s) then return to working!
				s.deps.Machine.SetStateFromHook(model.StateHappy, "", p.EmotionForState(model.StateHappy), 0, "status", 1800*time.Millisecond)
			} else {
				s.deps.Machine.SetStateFromHook(model.StateHappy, "", p.EmotionForState(model.StateHappy), 0, "status", 6*time.Second)
			}
		}
		// Actively read final transcript summary & announce result via voice + bubble asynchronously
		// so the Stop hook always returns {} in <5ms without blocking AGY.
		// Skip Companion Brain voice announcements for subagents so parallel swarm completions do not
		// overload Companion Brain / TTS with concurrent summarization calls.
		if !isSubagent {
			safeTranscriptPath := ""
			if strings.TrimSpace(payload.TranscriptPath) != "" {
				if validPath, err := agy.ValidateTranscriptPath(payload.TranscriptPath); err == nil {
					safeTranscriptPath = validPath
				}
			}
			go s.announceTaskCompletion(payload.ConversationID, safeTranscriptPath, payload.LastUserInput, payload.TerminationReason, payload.Error, "")
		}
		writeJSON(w, http.StatusOK, map[string]any{})

	default:
		writeJSON(w, http.StatusOK, map[string]any{})
	}
}

func (s *Server) trackDispatchedTask(convID, prompt, route string) {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return
	}
	now := time.Now()
	s.dispatchMu.Lock()
	// Prune stale entries older than 2 hours.
	for id, task := range s.dispatched {
		if now.Sub(task.CreatedAt) > 2*time.Hour {
			delete(s.dispatched, id)
		}
	}
	s.dispatched[convID] = dispatchedTask{
		Prompt:    prompt,
		Route:     route,
		CreatedAt: now,
	}
	s.dispatchMu.Unlock()

	s.deps.Machine.UpsertSessionWithAgent(convID, agents.AgentAGY, agents.DisplayName(agents.AgentAGY), "", "", "dispatch", prompt, "working")
	s.notifyReconcileActivity()

	if route == "dispatch_app" && s.deps.Dispatcher != nil && s.deps.Dispatcher.LSConnected() && s.closeCtx.Err() == nil {
		go s.watchDispatchedAppTask(convID, prompt)
	}
}

func (s *Server) watchDispatchedAppTask(convID, prompt string) {
	pollInterval := s.watchPollInterval
	if pollInterval <= 0 {
		pollInterval = 3 * time.Second
	}
	stopGrace := s.watchStopGrace
	if stopGrace < 0 {
		stopGrace = 0
	}

	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()
	deadline := time.Now().Add(15 * time.Minute)
	sawRunning := false

	for time.Now().Before(deadline) {
		select {
		case <-s.closeCtx.Done():
			return
		case <-ticker.C:
		}
		if s.closeCtx.Err() != nil || s.wasRecentlyReported(convID) {
			return
		}
		// If LS drops mid-watch, silently fall back to local DB + transcript monitoring without error alerts.
		if s.deps.Dispatcher == nil || !s.deps.Dispatcher.LSConnected() {
			if loc, ok := s.inspectLocalConversation(convID); ok && loc.WaitingForApproval {
				continue
			}
			tail := s.inspectTranscript(convID)
			if tail.Found && tail.IsTerminal && !tail.HasPendingToolCall {
				if tail.IsCanceled {
					s.dispatchMu.Lock()
					delete(s.dispatched, convID)
					s.dispatchMu.Unlock()
					s.deps.Machine.RemoveSession(convID)
					return
				}
				transcriptPath := agy.FindTranscriptPath(convID)
				s.deps.Machine.CompleteSessionWithAgent(convID, agents.AgentAGY, agents.DisplayName(agents.AgentAGY), "", prompt, "done")
				s.announceTaskCompletion(convID, transcriptPath, prompt, "NO_TOOL_CALL", "", "")
				return
			}
			continue
		}
		ctx, cancel := context.WithTimeout(s.closeCtx, 4*time.Second)
		runState, summary, err := s.deps.Dispatcher.GetConversationState(ctx, convID)
		cancel()
		if err != nil {
			if s.closeCtx.Err() != nil {
				return
			}
			continue
		}
		switch runState {
		case "RUN_STATE_RUNNING":
			sawRunning = true
		case "RUN_STATE_IDLE":
			// Guard against premature completion while blocked on IDE approval dialog or pending tool call.
			if loc, ok := s.inspectLocalConversation(convID); ok && loc.WaitingForApproval {
				continue
			}
			if tail := s.inspectTranscript(convID); tail.Found && tail.HasPendingToolCall {
				continue
			}
			transcriptPath := agy.FindTranscriptPath(convID)
			assistantSummary := agy.ExtractLastAssistantSummary(transcriptPath, 90)
			// Guard against premature RUN_STATE_IDLE right after CreateConversation (before the
			// agent starts or produces any PLANNER_RESPONSE). Only complete if we observed
			// RUN_STATE_RUNNING or an actual assistant response already exists.
			if !sawRunning && assistantSummary == "" && strings.TrimSpace(summary) == "" {
				continue
			}
			// Give an in-flight Stop hook priority so it can supply exact error/transcript details.
			if stopGrace > 0 {
				graceTimer := time.NewTimer(stopGrace)
				select {
				case <-s.closeCtx.Done():
					graceTimer.Stop()
					return
				case <-graceTimer.C:
				}
			}
			if s.closeCtx.Err() != nil || s.wasRecentlyReported(convID) {
				return
			}
			// Re-verify approval status after stopGrace before marking complete.
			if loc, ok := s.inspectLocalConversation(convID); ok && loc.WaitingForApproval {
				continue
			}
			if tail := s.inspectTranscript(convID); tail.Found && tail.HasPendingToolCall {
				continue
			}
			if transcriptPath == "" {
				transcriptPath = agy.FindTranscriptPath(convID)
			}
			s.deps.Machine.CompleteSessionWithAgent(convID, agents.AgentAGY, agents.DisplayName(agents.AgentAGY), "", prompt, "done")
			s.announceTaskCompletion(convID, transcriptPath, prompt, "NO_TOOL_CALL", "", summary)
			return
		case "RUN_STATE_CANCELLING":
			s.dispatchMu.Lock()
			delete(s.dispatched, convID)
			s.dispatchMu.Unlock()
			s.deps.Machine.RemoveSession(convID)
			return
		}
	}
}

const (
	reportContentDedupTTL         = 24 * time.Hour
	reportContentDedupMaxSize     = 512
	reportEmptyConvCooldown       = 30 * time.Second
	defaultBgSessionVoiceCooldown = 90 * time.Second
)

var (
	reRoutineCheckProgress = regexp.MustCompile(`\[巡检\s*\d+\s*/\s*\d+`)
	reRoutineAttemptN      = regexp.MustCompile(`第\s*\d+\s*(?:次|轮)(?:定时)?(?:重试|尝试|探测|巡检)`)
	reRoutineProbeWait     = regexp.MustCompile(`当前探测.*(?:仍为|继续等待)`)
	reRoutineCronLoop      = regexp.MustCompile(`(?:每\s*\d+\s*分钟|定时(?:任务|抢卡|巡检|重试)).*(?:继续|自动恢复|自动续排|正在执行|下一次|汇报)`)
)

var routineNegatedErrorTerms = []string{
	"零报错",
	"无报错",
	"0 报错",
	"零告警",
	"无告警",
	"没有告警",
	"没有相关告警",
	"零重启",
	"无重启",
	"零异常",
	"无异常",
	"0 异常",
	"零影响",
	"因服务重启中断",
}

var routineRealAlertTerms = []string{
	"异常",
	"告警",
	"报警",
	"失败",
	"报错",
	"崩溃",
	"故障",
	"oom",
	"crashloop",
	"不可用",
}

func isRoutineWaitingOrPollingReport(raw string) (bool, string) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return false, ""
	}
	lower := strings.ToLower(trimmed)

	// Rule A: intermediate waiting / rescheduling / retry-pending turns.
	if strings.HasPrefix(lower, "[waiting for ") || strings.HasPrefix(lower, "waiting for ") {
		return true, "intermediate_wait"
	}
	if len([]rune(trimmed)) <= 180 &&
		(strings.HasPrefix(trimmed, "等待") || strings.HasPrefix(trimmed, "正在等待") || strings.HasPrefix(trimmed, "继续等待")) {
		return true, "intermediate_wait"
	}
	for _, phrase := range []string{
		"继续等待下一次",
		"等待下一次自动",
		"等待下一轮",
		"正在执行当前探测",
		"已自动续排",
		"已自动恢复每",
	} {
		if strings.Contains(trimmed, phrase) {
			return true, "intermediate_wait"
		}
	}

	// Rule B: periodic polling heartbeats without any genuine alert/failure keyword.
	cleaned := lower
	for _, neg := range routineNegatedErrorTerms {
		cleaned = strings.ReplaceAll(cleaned, neg, "")
	}
	for _, alert := range routineRealAlertTerms {
		if strings.Contains(cleaned, alert) {
			return false, ""
		}
	}
	if reRoutineCheckProgress.MatchString(trimmed) ||
		reRoutineAttemptN.MatchString(trimmed) ||
		reRoutineProbeWait.MatchString(trimmed) ||
		reRoutineCronLoop.MatchString(trimmed) {
		return true, "periodic_polling_heartbeat"
	}
	return false, ""
}

func (s *Server) allowBackgroundVoice(convID string) bool {
	convID = strings.TrimSpace(convID)
	if convID == "" || s.bgSessionVoiceCooldown <= 0 {
		return true
	}
	now := time.Now()
	s.dispatchMu.Lock()
	defer s.dispatchMu.Unlock()
	if s.bgVoiceSpokenAt == nil {
		s.bgVoiceSpokenAt = make(map[string]time.Time)
	}
	for id, ts := range s.bgVoiceSpokenAt {
		if now.Sub(ts) > reportContentDedupTTL {
			delete(s.bgVoiceSpokenAt, id)
		}
	}
	if last, ok := s.bgVoiceSpokenAt[convID]; ok && now.Sub(last) < s.bgSessionVoiceCooldown {
		return false
	}
	s.bgVoiceSpokenAt[convID] = now
	return true
}

func normalizeReportContentHash(raw string) string {
	norm := strings.ToLower(strings.Join(strings.Fields(strings.TrimSpace(raw)), " "))
	if norm == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(norm))
	return hex.EncodeToString(sum[:16])
}

func (s *Server) wasRecentlyReported(convID string) bool {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return false
	}
	s.dispatchMu.Lock()
	defer s.dispatchMu.Unlock()
	if entry, ok := s.reported[convID]; ok && time.Since(entry.ReportedAt) < reportEmptyConvCooldown {
		return true
	}
	return false
}

// markReported deduplicates task completion reports by (convID, normalizedContentHash) plus
// per-session last reported hash with a 24h TTL and bounded >=256-entry ring cache (also
// deduplicating content hashes when convID is empty). This guarantees repeated Stop hooks
// reading back the same old PLANNER_RESPONSE (e.g. /swarm coordinator wakeups) never re-speak.
func (s *Server) markReported(convID, content string) (alreadyReported bool, wasDispatched bool, task dispatchedTask, skipReason string) {
	now := time.Now()
	convID = strings.TrimSpace(convID)
	contentHash := normalizeReportContentHash(content)

	s.dispatchMu.Lock()
	defer s.dispatchMu.Unlock()

	if s.reported == nil {
		s.reported = make(map[string]reportedSessionEntry)
	}
	if s.reportedContent == nil {
		s.reportedContent = make(map[string]time.Time)
	}
	if s.reportedAnyHash == nil {
		s.reportedAnyHash = make(map[string]time.Time)
	}

	// Prune expired entries (>24h).
	for id, entry := range s.reported {
		if now.Sub(entry.ReportedAt) > reportContentDedupTTL {
			delete(s.reported, id)
		}
	}
	if len(s.reportedOrder) > 0 {
		kept := s.reportedOrder[:0]
		for _, k := range s.reportedOrder {
			if t, ok := s.reportedContent[k]; ok && now.Sub(t) <= reportContentDedupTTL {
				kept = append(kept, k)
			} else {
				delete(s.reportedContent, k)
			}
		}
		s.reportedOrder = kept
	}
	for h, t := range s.reportedAnyHash {
		if now.Sub(t) > reportContentDedupTTL {
			delete(s.reportedAnyHash, h)
		}
	}

	if contentHash != "" {
		pairKey := convID + "|" + contentHash
		if convID != "" {
			if entry, ok := s.reported[convID]; ok && entry.LastHash == contentHash && now.Sub(entry.ReportedAt) < reportContentDedupTTL {
				return true, false, dispatchedTask{}, "duplicate_session_content"
			}
		} else {
			// When convID is empty, deduplicate against both empty-convID and any recent identical content hash.
			if t, ok := s.reportedAnyHash[contentHash]; ok && now.Sub(t) < reportContentDedupTTL {
				return true, false, dispatchedTask{}, "duplicate_empty_conv_content"
			}
		}
		if t, ok := s.reportedContent[pairKey]; ok && now.Sub(t) < reportContentDedupTTL {
			return true, false, dispatchedTask{}, "duplicate_content_hash"
		}

		// Record (convID, contentHash) in bounded ring cache.
		if _, exists := s.reportedContent[pairKey]; !exists {
			s.reportedOrder = append(s.reportedOrder, pairKey)
		}
		s.reportedContent[pairKey] = now
		for len(s.reportedContent) > reportContentDedupMaxSize && len(s.reportedOrder) > 0 {
			oldest := s.reportedOrder[0]
			s.reportedOrder = s.reportedOrder[1:]
			delete(s.reportedContent, oldest)
		}
		s.reportedAnyHash[contentHash] = now
		if len(s.reportedAnyHash) > reportContentDedupMaxSize {
			// Trim oldest entry from reportedAnyHash if it exceeds cap.
			var oldestKey string
			var oldestTime time.Time
			for k, t := range s.reportedAnyHash {
				if oldestKey == "" || t.Before(oldestTime) {
					oldestKey = k
					oldestTime = t
				}
			}
			if oldestKey != "" {
				delete(s.reportedAnyHash, oldestKey)
			}
		}
	} else if convID != "" {
		if entry, ok := s.reported[convID]; ok && now.Sub(entry.ReportedAt) < reportEmptyConvCooldown {
			return true, false, dispatchedTask{}, "recent_session_cooldown"
		}
	}

	if convID != "" {
		s.reported[convID] = reportedSessionEntry{
			LastHash:   contentHash,
			ReportedAt: now,
		}
		if dt, ok := s.dispatched[convID]; ok {
			delete(s.dispatched, convID)
			return false, true, dt, ""
		}
	}
	return false, false, dispatchedTask{}, ""
}

const (
	ignoredProbeConvTTL     = 2 * time.Hour
	ignoredProbeConvMaxSize = 256
	fallbackTitleMaxRunes   = 80
	localTitleMaxRunes      = 120
)

func normalizeTmpPath(p string) string {
	clean := filepath.ToSlash(filepath.Clean(strings.TrimSpace(p)))
	if strings.HasPrefix(clean, "/private/") {
		clean = strings.TrimPrefix(clean, "/private")
	}
	return clean
}

func isTempProbeDir(cwd string) bool {
	trimmed := strings.TrimSpace(cwd)
	if trimmed == "" {
		return false
	}
	target := normalizeTmpPath(trimmed)
	roots := []string{"/tmp", "/var/tmp"}
	if td := strings.TrimSpace(os.TempDir()); td != "" {
		roots = append(roots, td)
	}
	for _, root := range roots {
		if target == normalizeTmpPath(root) {
			return true
		}
	}
	return false
}

func (s *Server) isDispatchedConv(convID string) bool {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return false
	}
	s.dispatchMu.Lock()
	_, ok := s.dispatched[convID]
	s.dispatchMu.Unlock()
	return ok
}

func (s *Server) markIgnoredProbeConv(convID string) {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return
	}
	now := time.Now()
	s.dispatchMu.Lock()
	defer s.dispatchMu.Unlock()
	if s.ignoredProbeConvs == nil {
		s.ignoredProbeConvs = make(map[string]time.Time)
	}
	for id, ts := range s.ignoredProbeConvs {
		if now.Sub(ts) > ignoredProbeConvTTL {
			delete(s.ignoredProbeConvs, id)
		}
	}
	s.ignoredProbeConvs[convID] = now
	if len(s.ignoredProbeConvs) > ignoredProbeConvMaxSize {
		var oldestKey string
		var oldestTime time.Time
		for id, ts := range s.ignoredProbeConvs {
			if oldestKey == "" || ts.Before(oldestTime) {
				oldestKey = id
				oldestTime = ts
			}
		}
		if oldestKey != "" {
			delete(s.ignoredProbeConvs, oldestKey)
		}
	}
}

func (s *Server) isIgnoredProbeConv(convID string) bool {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return false
	}
	now := time.Now()
	s.dispatchMu.Lock()
	defer s.dispatchMu.Unlock()
	ts, ok := s.ignoredProbeConvs[convID]
	if !ok {
		return false
	}
	if now.Sub(ts) > ignoredProbeConvTTL {
		delete(s.ignoredProbeConvs, convID)
		return false
	}
	return true
}

func (s *Server) shouldIgnoreEphemeralProbe(convID, cwd, transcriptPath string) bool {
	convID = strings.TrimSpace(convID)
	cwd = strings.TrimSpace(cwd)
	transcriptPath = strings.TrimSpace(transcriptPath)

	if convID != "" && s.isDispatchedConv(convID) {
		return false
	}
	if convID != "" && s.isIgnoredProbeConv(convID) {
		return true
	}
	effectiveCwd := cwd
	if effectiveCwd == "" && convID != "" && s.deps.Machine != nil {
		effectiveCwd = strings.TrimSpace(s.deps.Machine.SessionCwd(convID))
	}
	if isTempProbeDir(effectiveCwd) {
		s.markIgnoredProbeConv(convID)
		return true
	}
	if strings.Contains(filepath.ToSlash(transcriptPath), "antigravity-cli/") && effectiveCwd == "" {
		s.markIgnoredProbeConv(convID)
		return true
	}
	return false
}

func isLeadingPathToken(tok string) bool {
	return strings.HasPrefix(tok, "/") || strings.HasPrefix(tok, "~/") || strings.HasPrefix(tok, "./")
}

func formatFallbackSessionTitle(raw string) string {
	clean := strings.Join(strings.Fields(strings.TrimSpace(raw)), " ")
	if clean == "" {
		return ""
	}
	// Strip leading filesystem path token(s) only when meaningful text remains.
	tokens := strings.Split(clean, " ")
	idx := 0
	for idx < len(tokens) && isLeadingPathToken(tokens[idx]) {
		idx++
	}
	if idx > 0 && idx < len(tokens) {
		clean = strings.Join(tokens[idx:], " ")
	}
	// Strip leading markdown/list noise only when meaningful text remains.
	trimmedNoise := strings.TrimSpace(strings.TrimLeft(clean, "#>-*`"))
	if trimmedNoise != "" {
		clean = trimmedNoise
	}
	runes := []rune(clean)
	if len(runes) <= fallbackTitleMaxRunes {
		return clean
	}
	bestCut := -1
	for i := fallbackTitleMaxRunes - 1; i >= 56; i-- {
		switch runes[i] {
		case '。', '！', '？', '!', '?', '；', ';', '，', ',', '、', ' ':
			bestCut = i
		}
		if bestCut >= 0 {
			break
		}
	}
	if bestCut > 0 {
		return strings.TrimSpace(string(runes[:bestCut])) + "…"
	}
	return strings.TrimSpace(string(runes[:fallbackTitleMaxRunes-1])) + "…"
}

func (s *Server) resolveTaskReportSource(convID, cwd, agentName, lastUserInput string) model.BubbleSource {
	convID = strings.TrimSpace(convID)
	resolvedCwd := strings.TrimSpace(cwd)
	if resolvedCwd == "" && convID != "" && s.deps.Machine != nil {
		resolvedCwd = strings.TrimSpace(s.deps.Machine.SessionCwd(convID))
	}
	projectName := ""
	if resolvedCwd != "" {
		base := strings.TrimSpace(filepath.Base(filepath.Clean(resolvedCwd)))
		if base != "" && base != "." && base != "/" {
			projectName = base
		}
	}
	sessionTitle := ""
	if convID != "" {
		if loc, ok := s.inspectLocalConversation(convID); ok {
			t := strings.Join(strings.Fields(strings.TrimSpace(loc.Title)), " ")
			if runes := []rune(t); len(runes) > localTitleMaxRunes {
				t = strings.TrimSpace(string(runes[:localTitleMaxRunes-1])) + "…"
			}
			sessionTitle = t
		}
	}
	if sessionTitle == "" {
		candidate := lastUserInput
		if strings.TrimSpace(candidate) == "" && convID != "" && s.deps.Machine != nil {
			candidate = s.deps.Machine.SessionTitleHint(convID)
		}
		sessionTitle = formatFallbackSessionTitle(candidate)
	}
	if projectName != "" && strings.EqualFold(sessionTitle, projectName) {
		sessionTitle = ""
	}
	ag := strings.TrimSpace(agentName)
	if ag == "" {
		ag = agents.DisplayName(agents.AgentAGY)
	}
	return model.BubbleSource{
		ProjectName:    projectName,
		SessionTitle:   sessionTitle,
		AgentName:      ag,
		ConversationID: convID,
	}
}

func prependProjectToReportFallback(projectName, text string) string {
	proj := strings.TrimSpace(projectName)
	t := strings.TrimSpace(text)
	if proj == "" || t == "" {
		return t
	}
	if strings.Contains(strings.ToLower(t), strings.ToLower(proj)) {
		return t
	}
	return fmt.Sprintf("%s那边，%s", proj, t)
}

func (s *Server) announceTaskCompletion(convID, transcriptPath, lastUserInput, terminationReason, errText, fallbackSummary string) {
	cfg := s.deps.ConfigStore.Get()
	reportMode := cfg.TaskReportMode
	if reportMode == "" {
		reportMode = model.TaskReportDispatched
	}
	if reportMode == model.TaskReportOff {
		return
	}

	isErr := errText != "" || strings.EqualFold(terminationReason, "ERROR")

	readSummary := func() string {
		if transcriptPath == "" && convID != "" {
			transcriptPath = agy.FindTranscriptPath(convID)
		}
		if raw := agy.ExtractLastAssistantText(transcriptPath, 2000); raw != "" {
			return raw
		}
		if strings.TrimSpace(fallbackSummary) != "" {
			return agy.PrepareTextForSummary(fallbackSummary, 2000)
		}
		return ""
	}

	rawSummary := readSummary()
	if rawSummary == "" {
		// Allow transcript.jsonl a brief moment to flush final PLANNER_RESPONSE if not yet visible.
		time.Sleep(250 * time.Millisecond)
		rawSummary = readSummary()
	}

	rawForSummary := rawSummary
	if isErr && rawForSummary == "" && errText != "" {
		rawForSummary = agy.PrepareTextForSummary(errText, 2000)
	}

	if !s.isDispatchedConv(convID) && s.shouldIgnoreEphemeralProbe(convID, "", transcriptPath) {
		log.Printf("voice task_report skipped: convID=%s skipped_reason=temp_dir_probe", convID)
		return
	}

	already, wasDispatched, _, skipReason := s.markReported(convID, rawForSummary)
	if already {
		log.Printf("voice task_report skipped: convID=%s skipped_reason=%s", convID, skipReason)
		return
	}

	shouldSpeak := false
	switch reportMode {
	case model.TaskReportAll:
		shouldSpeak = true
	case model.TaskReportDispatched:
		shouldSpeak = wasDispatched
	case model.TaskReportBubbleOnly:
		shouldSpeak = false
	}

	if shouldSpeak && cfg.TTSEnabled && !wasDispatched && !isErr {
		if convID != "" {
			if tail := s.inspectTranscript(convID); tail.Found && tail.IsPassiveWait {
				shouldSpeak = false
				log.Printf("voice task_report downgraded_to_bubble: convID=%s reason=passive_wait", convID)
			}
		}
		if shouldSpeak {
			if suppress, reason := isRoutineWaitingOrPollingReport(rawForSummary); suppress {
				shouldSpeak = false
				log.Printf("voice task_report downgraded_to_bubble: convID=%s reason=%s", convID, reason)
			}
		}
		if shouldSpeak && !s.allowBackgroundVoice(convID) {
			shouldSpeak = false
			log.Printf("voice task_report downgraded_to_bubble: convID=%s reason=session_voice_cooldown", convID)
		}
	}

	maxSummaryRunes := 60
	if shouldSpeak && cfg.TTSEnabled {
		maxSummaryRunes = 80
	}

	src := s.resolveTaskReportSource(convID, "", agents.DisplayName(agents.AgentAGY), lastUserInput)
	p := personas.MustGet(cfg.PersonaID)
	fallbackSnippet := agy.CleanForSpeech(rawForSummary, maxSummaryRunes)
	fallbackReportText := prependProjectToReportFallback(src.ProjectName, p.FormatTaskReportForUser(isErr, wasDispatched, fallbackSnippet, cfg.UserNickname))

	var st model.PetState
	var emotion model.Emotion
	if isErr {
		st = model.StateError
		emotion = p.EmotionForState(model.StateError)
	} else {
		st = model.StateHappy
		emotion = p.EmotionForState(model.StateHappy)
	}

	// Non-speaking mode (normal IDE task under default "dispatched" mode, "bubble_only", or TTS muted):
	// show a single concise silent bubble immediately with zero LLM/TTS call or queue blocking.
	if !shouldSpeak || !cfg.TTSEnabled || (!wasDispatched && rawSummary == "" && !isErr) {
		if s.isReportSpeaking() || s.hasActiveVoiceTurn() {
			s.deps.Machine.ShowBubbleWithSource(fallbackReportText, emotion, 9000, "report", src)
		} else {
			s.deps.Machine.SetStateWithSource(st, fallbackReportText, emotion, 9000, "report", 9*time.Second, src)
		}
		return
	}

	s.enqueueTaskReport(queuedTaskReport{
		agentName:          src.AgentName,
		isErr:              isErr,
		wasDispatched:      wasDispatched,
		rawForSummary:      rawForSummary,
		taskPrompt:         lastUserInput,
		fallbackReportText: fallbackReportText,
		emotion:            emotion,
		finalState:         st,
		finalFallback:      9 * time.Second,
		source:             src,
	})
}
