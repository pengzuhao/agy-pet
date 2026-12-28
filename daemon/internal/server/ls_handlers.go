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
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/approval"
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
	notifiedApprovals   map[string]string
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
			notifiedApprovals: make(map[string]string),
			wakeCh:            make(chan struct{}, 1),
			fastInterval:      defaultReconcileFastInterval,
			maxIdleInterval:   defaultReconcileMaxIdleInterval,
			activityWindow:    defaultReconcileActivityWindow,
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
	if s.deps.Approvals != nil && s.deps.Approvals.PendingCount() > 0 {
		return true
	}
	if s.deps.Machine == nil {
		return false
	}
	snap := s.deps.Machine.Snapshot()
	if len(snap.ActiveSessions) > 0 || snap.PendingApprovals > 0 || snap.Approval != nil {
		return true
	}
	switch snap.State {
	case model.StateThinking, model.StateWorking, model.StateApproval:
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

	if s.deps.Approvals != nil {
		s.deps.Machine.SetPendingApprovals(s.deps.Approvals.List())
	}
	lsMap := map[string]state.LSConvState{}
	now := time.Now()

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
			if loc.WaitingForApproval {
				st.PendingApproval = true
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

	// Enrich approvals and apply transcript heuristics / passive-wait filtering (including subagents).
	for id, st := range lsMap {
		if st.PendingApproval {
			tail := s.inspectTranscript(id)
			if tail.Found {
				st.TranscriptTerminal = tail.IsTerminal
				st.TranscriptCanceled = tail.IsCanceled
				if tail.ToolName != "" {
					st.ApprovalTool = tail.ToolName
				}
				if tail.ToolSummary != "" {
					st.ApprovalSummary = tail.ToolSummary
				}
			}
			if strings.TrimSpace(st.ApprovalSummary) == "" {
				st.ApprovalSummary = "等待 IDE 确认"
			}
			if st.IsSubagent && !strings.HasPrefix(st.ApprovalSummary, "子任务等待审批") {
				st.ApprovalSummary = "子任务等待审批: " + st.ApprovalSummary
			}
			lsMap[id] = st
			continue
		}

		inLocalDB := false
		if localOK {
			_, inLocalDB = localConvs[id]
		}

		if !localOK || !inLocalDB {
			// Fallback mode (e.g., Windows without sqlite3, or conversation not in local DB):
			// keep existing LS + transcript heuristics intact.
			tail := s.inspectTranscript(id)
			if tail.Found {
				st.TranscriptTerminal = tail.IsTerminal
				st.TranscriptCanceled = tail.IsCanceled
				if tail.IsPassiveWait {
					st.RunState = "RUN_STATE_IDLE"
					st.TranscriptCanceled = true
				} else {
					tailAge := now.Sub(tail.ModTime)
					if st.RunState == "RUN_STATE_IDLE" && tail.HasPendingToolCall && tailAge >= 1500*time.Millisecond && tailAge <= 12*time.Hour {
						st.PendingApproval = true
						st.ApprovalTool = tail.ToolName
						st.ApprovalSummary = tail.ToolSummary
					} else if st.RunState == "RUN_STATE_RUNNING" && tail.HasPendingToolCall && tail.ExplicitApprovalTool && tailAge >= 2*time.Second {
						st.PendingApproval = true
						st.ApprovalTool = tail.ToolName
						st.ApprovalSummary = tail.ToolSummary
					}
				}
			}
			if st.PendingApproval && st.IsSubagent && !strings.HasPrefix(st.ApprovalSummary, "子任务等待审批") {
				if strings.TrimSpace(st.ApprovalSummary) == "" {
					st.ApprovalSummary = "等待 IDE 确认"
				}
				st.ApprovalSummary = "子任务等待审批: " + st.ApprovalSummary
			}
			lsMap[id] = st
			continue
		}

		// Local DB is authoritative for WaitingForApproval; still inspect transcripts for
		// running or currently tracked sessions to detect passive swarm_wait, cancellations,
		// or explicit ask_question tools.
		if st.RunState == "RUN_STATE_RUNNING" || activeIDs[id] {
			tail := s.inspectTranscript(id)
			if tail.Found {
				st.TranscriptTerminal = tail.IsTerminal
				st.TranscriptCanceled = tail.IsCanceled
				if tail.IsPassiveWait {
					st.RunState = "RUN_STATE_IDLE"
					st.TranscriptCanceled = true
				} else if st.RunState == "RUN_STATE_RUNNING" && tail.HasPendingToolCall && tail.ExplicitApprovalTool && now.Sub(tail.ModTime) >= 2*time.Second {
					st.PendingApproval = true
					st.ApprovalTool = tail.ToolName
					st.ApprovalSummary = tail.ToolSummary
					if strings.TrimSpace(st.ApprovalSummary) == "" {
						st.ApprovalSummary = "等待 IDE 确认"
					}
					if st.IsSubagent && !strings.HasPrefix(st.ApprovalSummary, "子任务等待审批") {
						st.ApprovalSummary = "子任务等待审批: " + st.ApprovalSummary
					}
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
		if !ok || st.IsSubagent || st.PendingApproval || st.RunState != "RUN_STATE_IDLE" {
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
	var ownConv map[string]bool
	if s.deps.Companion != nil {
		ownConv = make(map[string]bool)
		for id, st := range lsMap {
			if st.PendingApproval || st.RunState == "RUN_STATE_RUNNING" {
				if s.deps.Companion.IsOwnHook(id, "", "") {
					ownConv[id] = true
				}
			}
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
				if loc.WaitingForApproval {
					orphanTerminal[convID] = false
					continue
				}
				if loc.Status == "CASCADE_RUN_STATUS_IDLE" {
					orphanTerminal[convID] = true
					continue
				}
			} else if loc, ok := s.inspectLocalConversation(convID); ok {
				if loc.WaitingForApproval {
					orphanTerminal[convID] = false
					continue
				}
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
	res := s.deps.Machine.ReconcileSessionsDetailed(lsMap, isOwn, isOrphanTerminal)
	s.notifyNewIDEApprovals(res.NewApprovals)
}

func (s *Server) notifyNewIDEApprovals(newApprovals []model.ActiveSession) {
	if s.deps.Machine == nil {
		return
	}
	snap := s.deps.Machine.Snapshot()
	activeApprovalIDs := make(map[string]bool)
	for _, sess := range snap.ActiveSessions {
		if sess.Status == "approval" {
			activeApprovalIDs[sess.ConversationID] = true
		}
	}

	tr := s.getReconcileTracker()
	tr.mu.Lock()
	for id := range tr.notifiedApprovals {
		if !activeApprovalIDs[id] {
			delete(tr.notifiedApprovals, id)
		}
	}

	hookPendingConvs := make(map[string]bool)
	if s.deps.Approvals != nil {
		for _, req := range s.deps.Approvals.List() {
			if cid := strings.TrimSpace(req.ConversationID); cid != "" {
				hookPendingConvs[cid] = true
			}
		}
	}

	var toNotify []model.ActiveSession
	for _, sess := range newApprovals {
		if hookPendingConvs[strings.TrimSpace(sess.ConversationID)] {
			continue
		}
		sig := sess.LastTool + "|" + sess.ApprovalSummary
		if tr.notifiedApprovals[sess.ConversationID] == sig {
			continue
		}
		tr.notifiedApprovals[sess.ConversationID] = sig
		toNotify = append(toNotify, sess)
	}
	tr.mu.Unlock()

	if len(toNotify) == 0 {
		return
	}

	first := toNotify[0]
	summary := strings.TrimSpace(first.ApprovalSummary)
	if summary == "" {
		summary = "等待 IDE 确认"
	}
	var bubbleText string
	switch {
	case strings.HasPrefix(summary, "子任务等待审批"):
		bubbleText = summary
	case strings.HasPrefix(summary, "等待"):
		bubbleText = "有操作" + summary
	default:
		bubbleText = "需要 IDE 确认：" + summary
	}
	if len(toNotify) > 1 {
		bubbleText = fmt.Sprintf("%s（共 %d 项待确认）", bubbleText, len(toNotify))
	}

	if snap.Approval == nil && s.deps.ConfigStore != nil {
		cfg := s.deps.ConfigStore.Get()
		p := personas.MustGet(cfg.PersonaID)
		s.deps.Machine.ShowBubble(bubbleText, p.EmotionForState(model.StateApproval), 8000, "approval")
	}
	if s.deps.ConfigStore != nil && s.deps.AudioCache != nil {
		s.emitCue(model.CueAlert, "", model.EmotionWorried, false)
	}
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
	if strings.TrimSpace(payload.ConversationID) != "" && strings.TrimSpace(payload.TranscriptPath) != "" {
		s.deps.Machine.SetSessionTranscriptPath(payload.ConversationID, payload.TranscriptPath)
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
			if snap := s.deps.Machine.Snapshot(); len(snap.ActiveSessions) == 0 && snap.PendingApprovals == 0 {
				s.deps.Machine.SetStateFromHook(model.StateIdle, "", p.EmotionForState(model.StateIdle), 0, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
			return
		}
		s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, toolName, effectiveInput, "working")

		if !cfg.ApprovalEnabled {
			if needsIDEApproval, reason, _ := approval.NeedsUserApproval(payload.ToolCall, cfg); needsIDEApproval {
				s.deps.Machine.SetSessionApprovalWithAgent(payload.ConversationID, agents.AgentAGY, agyName, toolName, reason)
				s.deps.Machine.SetStateFromHook(model.StateApproval, "", p.EmotionForState(model.StateApproval), 0, "status", 0)
			} else {
				s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 4000, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
			return
		}

		highRisk, summary, cmdStr := approval.IsHighRisk(payload.ToolCall, cfg)
		if !highRisk {
			if needsIDEApproval, reason, _ := approval.NeedsUserApproval(payload.ToolCall, cfg); needsIDEApproval {
				s.deps.Machine.SetSessionApprovalWithAgent(payload.ConversationID, agents.AgentAGY, agyName, toolName, reason)
				s.deps.Machine.SetStateFromHook(model.StateApproval, "", p.EmotionForState(model.StateApproval), 0, "status", 0)
			} else {
				s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 4000, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
			return
		}

		// High-risk tool call: suspend and ask the user via floating approval bubble.
		timeoutSec := cfg.ApprovalTimeoutSec
		if timeoutSec <= 0 {
			timeoutSec = 30
		}
		req := s.deps.Approvals.CreateWithAgent(agents.AgentAGY, agyName, toolName, summary, cmdStr, payload.ConversationID, timeoutSec)
		s.deps.Machine.SetSessionApprovalWithAgent(payload.ConversationID, agents.AgentAGY, agyName, toolName, summary)
		s.deps.Machine.SetPendingApprovals(s.deps.Approvals.List())
		s.deps.Machine.SetApproval(&req, p.PickLineForUser("approval", cfg.UserNickname))
		s.broadcastEvent("approval_request", req)
		s.emitCue(model.CueAlert, "", model.EmotionWorried, true)

		decision, timedOut := s.deps.Approvals.Wait(r.Context(), req.RequestID, time.Duration(timeoutSec)*time.Second)

		s.broadcastEvent("approval_resolved", model.ApprovalResolved{
			RequestID: req.RequestID,
			Decision:  decision,
		})

		// Update the resolved session BEFORE updating approval/FSM state so snapshots never show stale approval status,
		// and use SetStateFromHook so StateApproval is never overwritten while another hook/IDE approval remains pending.
		switch decision {
		case "allow":
			s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, toolName, effectiveInput, "working")
			remainingReqs := s.deps.Approvals.List()
			s.deps.Machine.SetPendingApprovals(remainingReqs)
			nextApr := s.deps.Approvals.Current()
			s.deps.Machine.SetApproval(nextApr, "")
			if nextApr == nil {
				s.deps.Machine.SetStateFromHook(model.StateWorking, p.PickLineForUser("working", cfg.UserNickname), p.EmotionForState(model.StateWorking), 4000, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
		case "deny":
			s.deps.Machine.UpsertSessionWithAgent(payload.ConversationID, agents.AgentAGY, agyName, payload.ModelName, payload.Cwd, toolName, effectiveInput, "thinking")
			remainingReqs := s.deps.Approvals.List()
			s.deps.Machine.SetPendingApprovals(remainingReqs)
			nextApr := s.deps.Approvals.Current()
			s.deps.Machine.SetApproval(nextApr, "")
			if nextApr == nil {
				s.deps.Machine.SetStateFromHook(model.StateIdle, "已拦截该高风险操作！", model.EmotionTsundere, 4000, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{
				"decision": "deny",
				"reason":   "Denied by user via AGY-Pet",
			})
		default:
			reason := "Deferred to IDE confirmation via AGY-Pet"
			if timedOut {
				reason = "Approval timed out in AGY-Pet; falling back to IDE confirmation"
			}
			// Keep session marked as approval while IDE displays its confirmation dialog.
			s.deps.Machine.SetSessionApprovalWithAgent(payload.ConversationID, agents.AgentAGY, agyName, toolName, "等待 IDE 确认")
			remainingReqs := s.deps.Approvals.List()
			s.deps.Machine.SetPendingApprovals(remainingReqs)
			nextApr := s.deps.Approvals.Current()
			s.deps.Machine.SetApproval(nextApr, "")
			if nextApr == nil {
				s.deps.Machine.SetStateFromHook(model.StateApproval, "", model.EmotionNeutral, 3000, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{
				"decision": "ask",
				"reason":   reason,
			})
		}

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
			errBubble := ""
			if !isSubagent {
				errBubble = p.PickLineForUser("error", cfg.UserNickname)
			}
			s.deps.Machine.SetStateFromHook(model.StateError, errBubble, p.EmotionForState(model.StateError), 5000, "error", 6*time.Second)
			if !isSubagent {
				s.emitCue(model.CueError, "", model.EmotionWorried, false)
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
		if snap.State != model.StateError && snap.State != model.StateApproval {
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
		if isErr {
			s.deps.Machine.SetStateFromHook(model.StateError, "", p.EmotionForState(model.StateError), 0, "error", 6*time.Second)
		} else if remaining > 0 {
			// Another concurrent task is still running: briefly celebrate (1.8s) then return to working!
			s.deps.Machine.SetStateFromHook(model.StateHappy, "", p.EmotionForState(model.StateHappy), 0, "status", 1800*time.Millisecond)
		} else {
			s.deps.Machine.SetStateFromHook(model.StateHappy, "", p.EmotionForState(model.StateHappy), 0, "status", 6*time.Second)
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
	reportContentDedupTTL     = 24 * time.Hour
	reportContentDedupMaxSize = 512
	reportEmptyConvCooldown   = 30 * time.Second
)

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

	maxSummaryRunes := 60
	if shouldSpeak && cfg.TTSEnabled {
		maxSummaryRunes = 80
	}

	p := personas.MustGet(cfg.PersonaID)
	fallbackSnippet := agy.CleanForSpeech(rawForSummary, maxSummaryRunes)
	fallbackReportText := p.FormatTaskReportForUser(isErr, wasDispatched, fallbackSnippet, cfg.UserNickname)

	var st model.PetState
	var emotion model.Emotion
	if isErr {
		st = model.StateError
		emotion = p.EmotionForState(model.StateError)
	} else {
		st = model.StateHappy
		emotion = p.EmotionForState(model.StateHappy)
	}

	// Quiet meeting mode: never trigger speaking state, TTS synthesis, or disturbing report bubbles
	// while the user is in a meeting / external mic call.
	if s.isQuietMeetingMode() {
		log.Printf("voice task_report skipped: convID=%s wasDispatched=%v skipped_reason=in_meeting", convID, wasDispatched)
		return
	}

	// Non-speaking mode (normal IDE task under default "dispatched" mode, "bubble_only", or TTS muted):
	// show a single concise silent bubble immediately with zero LLM/TTS call or queue blocking.
	if !shouldSpeak || !cfg.TTSEnabled || (!wasDispatched && rawSummary == "" && !isErr) {
		s.deps.Machine.SetState(st, fallbackReportText, emotion, 9000, "report", 9*time.Second)
		return
	}

	s.speakTaskReport("", isErr, wasDispatched, rawForSummary, lastUserInput, fallbackReportText, emotion, st, 9*time.Second)
}
