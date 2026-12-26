package state

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
)

func TestMachineTransitionsAndJealousyRules(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()

	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curTime
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		curTime = curTime.Add(d)
		clockMu.Unlock()
	}

	m := NewMachine(store, hub, Options{
		IdleFallbackDelay: 40 * time.Millisecond,
		SleepAfterIdle:    120 * time.Millisecond,
		NowFunc:           nowFn,
	})
	defer m.Close()

	// 1) Jealousy triggers when idle with dedicated CueJealous
	res := m.Interact("jealous", "Cursor", 1)
	if !res.OK || res.Suppressed || res.State != model.StateJealous || res.Cue != model.CueJealous {
		t.Fatalf("expected jealous trigger with CueJealous, got %+v", res)
	}

	// 2) Within 15 min cooldown, jealousy must be suppressed
	res2 := m.Interact("jealous", "ChatGPT", 1)
	if !res2.Suppressed || res2.Reason != "cooldown" {
		t.Fatalf("expected cooldown suppression, got %+v", res2)
	}

	// Wait for fallback back to idle
	time.Sleep(70 * time.Millisecond)
	if st := m.Snapshot().State; st != model.StateIdle {
		t.Fatalf("expected fallback to idle, got %s", st)
	}

	// Wait for sleep timer
	time.Sleep(150 * time.Millisecond)
	if st := m.Snapshot().State; st != model.StateSleeping {
		t.Fatalf("expected sleeping after idle timeout, got %s", st)
	}

	// 3) Advance past cooldown, but mark AGY busy -> jealousy suppressed!
	advance(16 * time.Minute)
	m.UpsertSession("conv-busy", "pro", "/tmp", "run_command", "test", "working")
	m.SetState(model.StateWorking, "工作中", model.EmotionNeutral, 3000, "status", 0)
	res3 := m.Interact("jealous", "Cursor", 1)
	if !res3.Suppressed || res3.Reason != "busy" {
		t.Fatalf("expected busy suppression, got %+v", res3)
	}

	// 4) Clear session and go idle -> jealousy works again
	m.RemoveSession("conv-busy")
	m.SetState(model.StateIdle, "", model.EmotionNeutral, 3000, "status", 0)
	res4 := m.Interact("jealous", "Cursor", 1)
	if res4.Suppressed || res4.State != model.StateJealous {
		t.Fatalf("expected jealous to trigger after cooldown and idle, got %+v", res4)
	}
}

func TestPokeBurstAndPetAndMoodScore(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()

	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 18, 15, 0, 0, 0, time.UTC)
	nowFn := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curTime
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		curTime = curTime.Add(d)
		clockMu.Unlock()
	}

	m := NewMachine(store, hub, Options{
		IdleFallbackDelay: time.Hour,
		SleepAfterIdle:    time.Hour,
		NowFunc:           nowFn,
	})
	defer m.Close()

	// Pet uses CuePet and increments moodScore (+1)
	petRes := m.Interact("pet", "", 1)
	if !petRes.OK || petRes.State != model.StateHappy || petRes.Cue != model.CuePet {
		t.Fatalf("unexpected pet result: %+v", petRes)
	}
	if got := m.MoodScore(); got != 1 {
		t.Fatalf("expected moodScore=1 after pet, got %d", got)
	}
	if snap := m.Snapshot(); snap.MoodScore != 1 {
		t.Fatalf("expected snapshot.MoodScore=1, got %d", snap.MoodScore)
	}

	// Single poke (count=1) enters normal poke pool with CuePoke; 3rd rapid poke triggers poke_burst with CuePokeBurst and mood -1
	r1 := m.Interact("poke", "", 1)
	r2 := m.Interact("poke", "", 1)
	r3 := m.Interact("poke", "", 1)
	if r1.Cue != model.CuePoke || r2.Cue != model.CuePoke || r3.Cue != model.CuePokeBurst {
		t.Fatalf("expected poke, poke, poke_burst on rapid pokes, got %s, %s, %s", r1.Cue, r2.Cue, r3.Cue)
	}
	if r1.State != model.StateHappy || r3.State != model.StateJealous {
		t.Fatalf("expected happy on single poke and jealous on burst, got r1=%s r3=%s", r1.State, r3.State)
	}
	if got := m.MoodScore(); got != 0 {
		t.Fatalf("expected moodScore=0 after poke_burst (-1), got %d", got)
	}

	// After >4s pause, next single poke resets streak and hits normal CuePoke again!
	advance(5 * time.Second)
	r4 := m.Interact("poke", "", 1)
	if r4.Cue != model.CuePoke || r4.State != model.StateHappy {
		t.Fatalf("expected single poke after pause to hit normal poke pool, got %+v", r4)
	}

	// Mood clamping (+5 cap) and time-based regression back toward 0 (1 step per 10m)
	for i := 0; i < 8; i++ {
		m.Interact("pet", "", 1)
	}
	if got := m.MoodScore(); got != 5 {
		t.Fatalf("expected moodScore capped at +5, got %d", got)
	}
	advance(25 * time.Minute) // 2 decay steps -> +3
	if got := m.MoodScore(); got != 3 {
		t.Fatalf("expected moodScore decayed to 3 after 25m, got %d", got)
	}
	advance(60 * time.Minute) // decays all the way back to 0
	if got := m.MoodScore(); got != 0 {
		t.Fatalf("expected moodScore regressed to 0, got %d", got)
	}

	// SystemSnapshot summary reflects real hardware metrics
	plugged := true
	m.UpdateSystemSnapshot(model.SystemSnapshot{
		CPUPercent:     92,
		MemPercent:     84,
		ThermalState:   "serious",
		BatteryPercent: 68,
		PluggedIn:      &plugged,
		ForegroundApp:  "Xcode",
	})
	sum := m.SystemSummary()
	for _, want := range []string{"CPU 92%", "内存 84%", "偏热", "电量 68%（充电中）", "Xcode"} {
		if !containsSub(sum, want) {
			t.Fatalf("SystemSummary missing %q: %s", want, sum)
		}
	}
}

func containsSub(s, sub string) bool {
	for i := 0; i+len(sub) <= len(s); i++ {
		if s[i:i+len(sub)] == sub {
			return true
		}
	}
	return false
}

func TestShowcaseFullCarouselAndPreemption(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()

	m := NewMachine(store, hub, Options{
		IdleFallbackDelay:    time.Hour,
		SleepAfterIdle:       time.Hour,
		ShowcaseStepInterval: 15 * time.Millisecond,
	})
	defer m.Close()

	sseCh, unsub := hub.Subscribe()
	defer unsub()

	res := m.StartShowcase(ShowcaseOptions{})
	if !res.OK || !res.ShowcaseActive || res.TotalSteps != len(model.CanonicalPetStates) {
		t.Fatalf("unexpected StartShowcase result: %+v", res)
	}

	// Jealousy should be suppressed while showcase is running.
	jRes := m.Interact("jealous", "Cursor", 1)
	if !jRes.Suppressed || jRes.Reason != "busy" {
		t.Fatalf("expected jealousy to be suppressed during showcase, got %+v", jRes)
	}

	var visited []model.PetState
	done := false
	deadline := time.After(2 * time.Second)
	for !done {
		select {
		case ev := <-sseCh:
			if ev.Type != "state" {
				continue
			}
			var snap model.StateSnapshot
			if err := snapUnmarshal(ev.Data, &snap); err != nil {
				t.Fatal(err)
			}
			if snap.ShowcaseActive {
				if len(visited) == 0 || visited[len(visited)-1] != snap.State {
					visited = append(visited, snap.State)
				}
			} else if len(visited) == len(model.CanonicalPetStates) {
				if snap.State != model.StateIdle {
					t.Fatalf("expected restore to idle after showcase, got %s", snap.State)
				}
				done = true
			}
		case <-deadline:
			t.Fatalf("timed out waiting for full showcase; visited=%v", visited)
		}
	}

	if len(visited) != len(model.CanonicalPetStates) {
		t.Fatalf("expected %d showcase states, got %d: %v", len(model.CanonicalPetStates), len(visited), visited)
	}
	for i, want := range model.CanonicalPetStates {
		if visited[i] != want {
			t.Fatalf("step %d: expected %s, got %s (all=%v)", i, want, visited[i], visited)
		}
	}

	// Test StopShowcase mid-run and SetState preemption.
	m.StartShowcase(ShowcaseOptions{StepInterval: time.Second})
	if !m.IsShowcaseActive() {
		t.Fatal("expected showcase active")
	}
	snap, stopped := m.StopShowcase()
	if !stopped || snap.ShowcaseActive || snap.State != model.StateIdle {
		t.Fatalf("expected clean StopShowcase, got stopped=%v snap=%+v", stopped, snap)
	}

	// Explicit user pet interaction cancels showcase immediately.
	m.StartShowcase(ShowcaseOptions{StepInterval: time.Second})
	petRes := m.Interact("pet", "", 1)
	if !petRes.OK || petRes.Suppressed || m.IsShowcaseActive() {
		t.Fatalf("expected pet to cancel showcase, got res=%+v active=%v", petRes, m.IsShowcaseActive())
	}

	// Pending approval blocks starting a showcase.
	m.SetApproval(&model.ApprovalRequest{
		RequestID:  "req-block",
		ToolName:   "run_command",
		Summary:    "danger",
		Command:    "rm -rf /",
		TimeoutSec: 30,
	}, "confirm")
	sup := m.StartShowcase(ShowcaseOptions{})
	if !sup.Suppressed || sup.Reason != "approval_pending" || m.IsShowcaseActive() {
		t.Fatalf("expected showcase suppressed during pending approval, got %+v", sup)
	}
	m.SetApproval(nil, "")

	// Background IDE hooks (SetStateFromHook) must NOT abort an active showcase.
	resHook := m.StartShowcase(ShowcaseOptions{StepInterval: time.Second})
	if !resHook.OK || !resHook.ShowcaseActive {
		t.Fatalf("expected showcase active before hook test, got %+v", resHook)
	}
	m.SetStateFromHook(model.StateWorking, "", model.EmotionNeutral, 3000, "status", 0)
	if !m.IsShowcaseActive() {
		t.Fatal("expected SetStateFromHook not to cancel active showcase")
	}
	m.StopShowcase()
}

func TestSessionCountsDeduplicationApprovalAndReconcile(t *testing.T) {
	now := time.Now()
	curTime := now
	cfgStore, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()
	m := NewMachine(cfgStore, hub, Options{
		NowFunc: func() time.Time { return curTime },
	})
	defer m.Close()

	// 1. Complete a session, then start a follow-up turn in the SAME conversation: must NOT be double-counted.
	m.UpsertSession("conv-1", "gemini", "/tmp", "run_command", "task 1", "working")
	m.CompleteSession("conv-1", "task 1", "done")
	if snap := m.Snapshot(); len(snap.ActiveSessions) != 0 || len(snap.CompletedTasks) != 1 {
		t.Fatalf("expected 0 active / 1 completed, got %d / %d", len(snap.ActiveSessions), len(snap.CompletedTasks))
	}
	m.UpsertSession("conv-1", "gemini", "/tmp", "run_command", "task 1 follow-up", "working")
	if snap := m.Snapshot(); len(snap.ActiveSessions) != 1 || len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected follow-up to remove conv-1 from completedTasks, got active=%d completed=%d", len(snap.ActiveSessions), len(snap.CompletedTasks))
	}

	// 2. Mark a second session as awaiting approval and verify pendingApprovals count.
	m.UpsertSession("conv-2", "gemini", "/tmp", "run_command", "deploy", "working")
	m.SetSessionApproval("conv-2", "run_command", "等待审批: git push")
	snap := m.Snapshot()
	if snap.PendingApprovals != 1 || len(snap.ActiveSessions) != 2 {
		t.Fatalf("expected PendingApprovals=1 and ActiveSessions=2, got pending=%d active=%d", snap.PendingApprovals, len(snap.ActiveSessions))
	}

	// 3. Stale non-LS ghost session expires after TTL (>8m) while LS-confirmed running session stays alive,
	//    and LS-reported IDLE session moves cleanly to completedTasks.
	m.UpsertSession("ghost-cursor", "cursor", "/tmp", "Bash", "old", "working")
	curTime = curTime.Add(10 * time.Minute)
	changed := m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-2": {RunState: "RUN_STATE_IDLE", Title: "deploy"},
	}, nil)
	if !changed {
		t.Fatal("expected ReconcileSessions to detect changes")
	}
	snap = m.Snapshot()
	if len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ConversationID != "conv-1" {
		t.Fatalf("expected only conv-1 active after reconcile, got %+v", snap.ActiveSessions)
	}
	if snap.PendingApprovals != 0 {
		t.Fatalf("expected PendingApprovals=0 after conv-2 completed, got %d", snap.PendingApprovals)
	}
	if len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].ConversationID != "conv-2" {
		t.Fatalf("expected conv-2 in completedTasks, got %+v", snap.CompletedTasks)
	}

	// 4. Antigravity LS reports RUN_STATE_IDLE while blocked on IDE approval dialog (PendingApproval=true):
	//    ReconcileSessions must discover it as status="approval" and NOT mark it completed!
	changed = m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-3": {
			RunState:        "RUN_STATE_IDLE",
			Title:           "remove duplicate legacy mcp_config.json",
			PendingApproval: true,
			ApprovalTool:    "run_command",
			ApprovalSummary: "Remove duplicate legacy Antigravity mcp_config.json",
		},
	}, nil)
	if !changed {
		t.Fatal("expected ReconcileSessions to discover idle-but-approval-blocked conv-3")
	}
	snap = m.Snapshot()
	if snap.PendingApprovals != 1 {
		t.Fatalf("expected PendingApprovals=1 for conv-3, got %d", snap.PendingApprovals)
	}
	if len(snap.ActiveSessions) != 2 {
		t.Fatalf("expected 2 active sessions (1 running + 1 approval), got %d", len(snap.ActiveSessions))
	}

	// 5. After 65s with active sessions, unread root completedTasks (conv-2) MUST persist
	//    until viewed in IDE (LastUserViewTime >= CompletedAt) or archived.
	curTime = curTime.Add(65 * time.Second)
	changed = m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-3": {
			RunState:        "RUN_STATE_IDLE",
			Title:           "remove duplicate legacy mcp_config.json",
			PendingApproval: true,
			ApprovalTool:    "run_command",
			ApprovalSummary: "Remove duplicate legacy Antigravity mcp_config.json",
		},
	}, nil)
	if changed {
		t.Fatal("expected unread completedTasks to persist past 60s")
	}
	snap = m.Snapshot()
	if len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].ConversationID != "conv-2" {
		t.Fatalf("expected unread conv-2 to stay in completedTasks, got %+v", snap.CompletedTasks)
	}
	// Once IDE records LastUserViewTime >= CompletedAt, conv-2 clears automatically.
	changed = m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-2": {RunState: "RUN_STATE_IDLE", LastUserViewTime: curTime},
		"conv-3": {
			RunState:        "RUN_STATE_IDLE",
			Title:           "remove duplicate legacy mcp_config.json",
			PendingApproval: true,
			ApprovalTool:    "run_command",
			ApprovalSummary: "Remove duplicate legacy Antigravity mcp_config.json",
		},
	}, nil)
	if !changed {
		t.Fatal("expected ReconcileSessions to clear conv-2 once viewed in IDE")
	}
	snap = m.Snapshot()
	if len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected viewed conv-2 cleared from completedTasks, got %+v", snap.CompletedTasks)
	}
	if snap.PendingApprovals != 1 {
		t.Fatalf("expected conv-3 approval to stay pinned, got %d", snap.PendingApprovals)
	}

	// 6. Canceled conversation (TranscriptCanceled=true) clears without falsely incrementing completedTasks.
	changed = m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-3": {RunState: "RUN_STATE_IDLE", Title: "remove duplicate", TranscriptTerminal: true, TranscriptCanceled: true},
	}, nil)
	if !changed {
		t.Fatal("expected ReconcileSessions to clear canceled conv-3")
	}
	snap = m.Snapshot()
	if snap.PendingApprovals != 0 || len(snap.CompletedTasks) != 0 || len(snap.ActiveSessions) != 1 {
		t.Fatalf("unexpected state after cancel: pending=%d done=%d active=%d", snap.PendingApprovals, len(snap.CompletedTasks), len(snap.ActiveSessions))
	}

	// 7. Freshly started session (<4s) must NOT be prematurely completed when LS transiently reports RUN_STATE_IDLE.
	m.UpsertSession("conv-fresh", "gemini", "/tmp", "", "new prompt", "thinking")
	curTime = curTime.Add(1 * time.Second)
	m.ReconcileSessions(map[string]LSConvState{
		"conv-1":     {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-fresh": {RunState: "RUN_STATE_IDLE", Title: "new prompt"},
	}, nil)
	snap = m.Snapshot()
	if len(snap.ActiveSessions) != 2 || len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected fresh session protected during 4s grace window, got active=%d done=%d", len(snap.ActiveSessions), len(snap.CompletedTasks))
	}

	// 8. Recently completed / canceled session must NOT be resurrected by a lagging LS RUN_STATE_RUNNING poll.
	m.CompleteSession("conv-fresh", "new prompt", "done")
	curTime = curTime.Add(2 * time.Second)
	m.ReconcileSessions(map[string]LSConvState{
		"conv-1":     {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-fresh": {RunState: "RUN_STATE_RUNNING", Title: "new prompt"},
	}, nil)
	snap = m.Snapshot()
	if len(snap.ActiveSessions) != 1 || len(snap.CompletedTasks) != 1 {
		t.Fatalf("expected recently completed conv-fresh NOT resurrected by lagging LS, got active=%d done=%d", len(snap.ActiveSessions), len(snap.CompletedTasks))
	}

	// 9. CancelSession removes active session without adding it to completedTasks and prevents resurrection.
	m.CancelSession("conv-1")
	curTime = curTime.Add(1 * time.Second)
	m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
	}, nil)
	snap = m.Snapshot()
	if len(snap.ActiveSessions) != 0 || len(snap.CompletedTasks) != 1 {
		t.Fatalf("expected canceled conv-1 cleared without resurrecting or adding completed, got active=%d done=%d", len(snap.ActiveSessions), len(snap.CompletedTasks))
	}
}

func TestApprovalPriorityReconcileFSMSyncSubagentAndTTL(t *testing.T) {
	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 25, 10, 0, 0, 0, time.UTC)
	nowFn := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curTime
	}
	advance := func(d time.Duration) {
		clockMu.Lock()
		curTime = curTime.Add(d)
		clockMu.Unlock()
	}

	cfgStore, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()
	m := NewMachine(cfgStore, hub, Options{
		IdleFallbackDelay: 30 * time.Millisecond,
		SleepAfterIdle:    time.Hour,
		NowFunc:           nowFn,
	})
	defer m.Close()

	// 1. Running subagents ARE tracked alongside main tasks; running tasks transition idle -> working.
	res := m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {RunState: "RUN_STATE_RUNNING", Title: "Main task"},
		"sub-1":  {RunState: "RUN_STATE_RUNNING", Title: "子任务 · Main task", IsSubagent: true},
	}, nil, nil)
	if !res.Changed || len(res.NewApprovals) != 0 {
		t.Fatalf("expected changed=true newApprovals=0, got %+v", res)
	}
	snap := m.Snapshot()
	if snap.State != model.StateWorking || len(snap.ActiveSessions) != 2 {
		t.Fatalf("expected working with main-1 and sub-1, got state=%s sessions=%+v", snap.State, snap.ActiveSessions)
	}

	// 1b. Finished subagent (RUN_STATE_IDLE + TranscriptTerminal) transitions cleanly to completedTasks immediately;
	//     passive/canceled subagent (TranscriptCanceled) is removed without adding to completedTasks.
	res = m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {RunState: "RUN_STATE_RUNNING", Title: "Main task"},
		"sub-1":  {RunState: "RUN_STATE_IDLE", Title: "子任务 · Main task", IsSubagent: true, TranscriptTerminal: true},
	}, nil, nil)
	if !res.Changed {
		t.Fatal("expected change when sub-1 completes")
	}
	snap = m.Snapshot()
	if snap.State != model.StateWorking || len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ConversationID != "main-1" {
		t.Fatalf("expected only main-1 active after sub-1 completed, got state=%s sessions=%+v", snap.State, snap.ActiveSessions)
	}
	if len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].ConversationID != "sub-1" || snap.CompletedTasks[0].Summary != "子任务 · Main task" {
		t.Fatalf("expected sub-1 in completedTasks with enriched title, got %+v", snap.CompletedTasks)
	}

	// Clear completedTasks before checking approval & subagent approval lifecycle.
	m.AckCompletedTasks()

	// 2. Approval detected under RUN_STATE_RUNNING transitions pet to StateApproval and reports NewApprovals once.
	res = m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {
			RunState:        "RUN_STATE_RUNNING",
			Title:           "Main task",
			PendingApproval: true,
			ApprovalTool:    "run_command",
			ApprovalSummary: "git push origin main",
		},
	}, nil, nil)
	if !res.Changed || len(res.NewApprovals) != 1 || res.NewApprovals[0].ConversationID != "main-1" {
		t.Fatalf("expected newly detected approval for main-1, got %+v", res)
	}
	if st := m.Snapshot().State; st != model.StateApproval {
		t.Fatalf("expected StateApproval, got %s", st)
	}

	// Repeat tick with same approval must NOT report duplicate NewApprovals.
	resRepeat := m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {
			RunState:        "RUN_STATE_RUNNING",
			Title:           "Main task",
			PendingApproval: true,
			ApprovalTool:    "run_command",
			ApprovalSummary: "git push origin main",
		},
	}, nil, nil)
	if len(resRepeat.NewApprovals) != 0 {
		t.Fatalf("expected 0 duplicate newApprovals on repeat tick, got %+v", resRepeat.NewApprovals)
	}

	// 3. Background hook transitions to thinking/working/idle/happy MUST NOT overwrite StateApproval.
	for _, blocked := range []model.PetState{model.StateThinking, model.StateWorking, model.StateIdle, model.StateHappy} {
		m.SetStateFromHook(blocked, "", model.EmotionNeutral, 0, "status", 0)
		if st := m.Snapshot().State; st != model.StateApproval {
			t.Fatalf("SetStateFromHook(%s) overwrote StateApproval -> %s", blocked, st)
		}
	}

	// StateError IS allowed, and fallback timer returns to StateApproval while approval remains pending.
	m.SetStateFromHook(model.StateError, "boom", model.EmotionWorried, 1000, "error", 25*time.Millisecond)
	if st := m.Snapshot().State; st != model.StateError {
		t.Fatalf("expected SetStateFromHook(StateError) allowed, got %s", st)
	}
	time.Sleep(60 * time.Millisecond)
	if st := m.Snapshot().State; st != model.StateApproval {
		t.Fatalf("expected fallback timer to restore StateApproval, got %s", st)
	}

	// 4. While StateSpeaking is active, reconcile must NOT clobber StateSpeaking.
	m.SetState(model.StateSpeaking, "正在播报", model.EmotionHappy, 5000, "report", 0)
	m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {
			RunState:        "RUN_STATE_RUNNING",
			Title:           "Main task",
			PendingApproval: true,
			ApprovalTool:    "run_command",
			ApprovalSummary: "git push origin main",
		},
	}, nil, nil)
	if st := m.Snapshot().State; st != model.StateSpeaking {
		t.Fatalf("expected StateSpeaking preserved during reconcile, got %s", st)
	}

	// 5. Subagent with WaitingForApproval IS surfaced as approval, and transitions cleanly to CompletedTasks once finished.
	m.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "status", 0)
	resSub := m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {RunState: "RUN_STATE_RUNNING", Title: "Main task"},
		"sub-2": {
			RunState:        "RUN_STATE_RUNNING",
			Title:           "子任务 · Swarm worker",
			IsSubagent:      true,
			PendingApproval: true,
			ApprovalTool:    "run_command",
			ApprovalSummary: "子任务等待审批: rm -rf tmp",
		},
	}, nil, nil)
	if !resSub.Changed || len(resSub.NewApprovals) != 1 || resSub.NewApprovals[0].ConversationID != "sub-2" {
		t.Fatalf("expected subagent approval surfaced, got %+v", resSub)
	}
	snap = m.Snapshot()
	if snap.State != model.StateApproval || snap.PendingApprovals != 1 || len(snap.ActiveSessions) != 2 {
		t.Fatalf("expected StateApproval & PendingApprovals=1 & 2 active for subagent, got state=%s pending=%d active=%d",
			snap.State, snap.PendingApprovals, len(snap.ActiveSessions))
	}

	// Resolve subagent approval and mark finished -> transitions to CompletedTasks, pet returns to StateWorking for main-1.
	resSubDone := m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {RunState: "RUN_STATE_RUNNING", Title: "Main task"},
		"sub-2":  {RunState: "RUN_STATE_IDLE", Title: "子任务 · Swarm worker", IsSubagent: true},
	}, nil, nil)
	if !resSubDone.Changed {
		t.Fatal("expected change when subagent approval resolves")
	}
	snap = m.Snapshot()
	if snap.State != model.StateWorking || snap.PendingApprovals != 0 || len(snap.ActiveSessions) != 1 || len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].ConversationID != "sub-2" {
		t.Fatalf("expected sub-2 moved to completedTasks and pet back to StateWorking, got state=%s pending=%d active=%d done=%+v",
			snap.State, snap.PendingApprovals, len(snap.ActiveSessions), snap.CompletedTasks)
	}

	// Passive/canceled subagent (e.g. swarm_wait) is NOT added to activeSessions or completedTasks.
	m.AckCompletedTasks()
	m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1":   {RunState: "RUN_STATE_RUNNING", Title: "Main task"},
		"sub-park": {RunState: "RUN_STATE_RUNNING", Title: "子任务 · Parked", IsSubagent: true},
	}, nil, nil)
	m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1":   {RunState: "RUN_STATE_RUNNING", Title: "Main task"},
		"sub-park": {RunState: "RUN_STATE_IDLE", Title: "子任务 · Parked", IsSubagent: true, TranscriptCanceled: true},
	}, nil, nil)
	snap = m.Snapshot()
	if len(snap.ActiveSessions) != 1 || len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected swarm_wait/canceled subagent excluded from active & completed, got active=%+v done=%+v",
			snap.ActiveSessions, snap.CompletedTasks)
	}

	// 6. Unified approvalSessionTTL (12h) vs workingSessionTTL (4m) for orphan sessions.
	m.UpsertSession("orphan-work", "agy", "/tmp", "read_file", "work", "working")
	m.SetSessionApproval("orphan-apr", "run_command", "等待 IDE 确认")
	// Advance 30m: orphan-work expires (>4m), orphan-apr survives (<12h) across BOTH Reconcile and Snapshot!
	advance(30 * time.Minute)
	m.ReconcileSessionsDetailed(map[string]LSConvState{}, nil, nil)
	snap = m.Snapshot()
	if snap.PendingApprovals != 1 || len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ConversationID != "orphan-apr" {
		t.Fatalf("expected orphan-apr to survive 30m (<12h) while working expired, got %+v", snap.ActiveSessions)
	}
	// Advance another 12h: orphan-apr now expires (>12h), pet returns to StateIdle.
	advance(12 * time.Hour)
	m.ReconcileSessionsDetailed(map[string]LSConvState{}, nil, nil)
	snap = m.Snapshot()
	if snap.PendingApprovals != 0 || len(snap.ActiveSessions) != 0 || snap.State != model.StateIdle {
		t.Fatalf("expected orphan-apr expired after >12h and pet idle, got state=%s pending=%d active=%d",
			snap.State, snap.PendingApprovals, len(snap.ActiveSessions))
	}
}

func snapUnmarshal(raw []byte, dst *model.StateSnapshot) error {
	return json.Unmarshal(raw, dst)
}

func TestSnapshotAndBroadcastConfigSanitizeAPIKeys(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	secrets := []string{
		"sk-volc-secret-9001",
		"sk-dash-secret-9002",
		"sk-deepgram-secret-9003",
		"sk-oai-secret-9004",
		"sk-directllm-secret-9005",
	}
	rawCfg, err := store.Update(model.ConfigPatch{
		VoiceProviders: &model.VoiceProvidersPatch{
			Volcengine:       &model.VoiceProviderEndpointPatch{APIKey: &secrets[0]},
			DashScope:        &model.VoiceProviderEndpointPatch{APIKey: &secrets[1]},
			Deepgram:         &model.VoiceProviderEndpointPatch{APIKey: &secrets[2]},
			OpenAICompatible: &model.VoiceProviderEndpointPatch{APIKey: &secrets[3]},
		},
		DirectLLM: &model.DirectLLMPatch{APIKey: &secrets[4]},
	})
	if err != nil {
		t.Fatal(err)
	}

	hub := sse.NewHub()
	defer hub.Close()
	m := NewMachine(store, hub, Options{
		IdleFallbackDelay: time.Hour,
		SleepAfterIdle:    time.Hour,
	})
	defer m.Close()

	checkSanitized := func(label string, data []byte) {
		t.Helper()
		s := string(data)
		for _, sec := range secrets {
			if containsSub(s, sec) {
				t.Fatalf("%s leaked plaintext secret %q: %s", label, sec, s)
			}
		}
		if !containsSub(s, "****") {
			t.Fatalf("%s missing masked key indicator: %s", label, s)
		}
	}

	// 1. Direct Snapshot() must sanitize all API keys.
	snapBytes, _ := json.Marshal(m.Snapshot())
	checkSanitized("Snapshot()", snapBytes)

	// 2. BroadcastConfig(rawCfg) must sanitize both SSE "config" and SSE "state" events even when caller passes rawCfg!
	sseCh, unsub := hub.Subscribe()
	defer unsub()
	m.BroadcastConfig(rawCfg)

	seen := map[string]bool{}
	deadline := time.After(1 * time.Second)
	for !(seen["config"] && seen["state"]) {
		select {
		case ev := <-sseCh:
			if ev.Type == "config" || ev.Type == "state" {
				checkSanitized("SSE "+ev.Type, ev.Data)
				seen[ev.Type] = true
			}
		case <-deadline:
			t.Fatalf("timed out waiting for SSE config+state events; seen=%+v", seen)
		}
	}
}

func TestConcurrentHookApprovalsReconcileAndAgentIdentity(t *testing.T) {
	now := time.Date(2026, 12, 25, 12, 0, 0, 0, time.UTC)
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()
	m := NewMachine(store, hub, Options{
		NowFunc: func() time.Time { return now },
	})
	defer m.Close()

	// Two concurrent hook-blocked sessions: conv-a and conv-b.
	// m.approval points only to conv-a, while pendingHookReqs tracks both.
	m.UpsertSession("conv-a", "gemini", "/work/a", "run_command", "deploy a", "working")
	m.UpsertSession("conv-b", "gemini", "/work/b", "run_command", "deploy b", "working")
	m.SetSessionApproval("conv-a", "run_command", "git push a")
	m.SetSessionApproval("conv-b", "run_command", "git push b")
	aprA := model.ApprovalRequest{RequestID: "apr-a", ConversationID: "conv-a", ToolName: "run_command", Summary: "git push a", TimeoutSec: 30}
	aprB := model.ApprovalRequest{RequestID: "apr-b", ConversationID: "conv-b", ToolName: "run_command", Summary: "git push b", TimeoutSec: 30}
	m.SetPendingApprovals([]model.ApprovalRequest{aprA, aprB})
	m.SetApproval(&aprA, "approve a")

	// Also add a non-AGY session without a colon ("claude-session") with workspace Cwd.
	m.UpsertSession("claude-session", "claude-sonnet", "/work/claude", "Bash", "fix tests", "working")

	orphanChecked := map[string]bool{}
	m.ReconcileSessionsDetailed(map[string]LSConvState{
		"conv-a": {RunState: "RUN_STATE_IDLE", Title: "deploy a"},
		"conv-b": {RunState: "RUN_STATE_RUNNING", Title: "deploy b"},
	}, nil, func(convID string) bool {
		orphanChecked[convID] = true
		return true
	})

	if orphanChecked["claude-session"] {
		t.Fatal("non-AGY claude-session must NEVER hit AGY orphan terminal check")
	}

	snap := m.Snapshot()
	if snap.State != model.StateApproval || snap.PendingApprovals != 2 {
		t.Fatalf("expected StateApproval with PendingApprovals=2, got state=%s pending=%d", snap.State, snap.PendingApprovals)
	}
	byID := map[string]model.ActiveSession{}
	for _, s := range snap.ActiveSessions {
		byID[s.ConversationID] = s
	}
	if byID["conv-a"].Status != "approval" {
		t.Fatalf("hook-blocked conv-a was prematurely completed or flipped: %+v", byID["conv-a"])
	}
	if byID["conv-b"].Status != "approval" {
		t.Fatalf("concurrent hook-blocked conv-b was flipped away from approval: %+v", byID["conv-b"])
	}
	if byID["claude-session"].AgentID != "claude" || byID["claude-session"].AgentName != "Claude Code" {
		t.Fatalf("expected claude-session AgentID=claude, got %+v", byID["claude-session"])
	}

	// Completing claude-session preserves AgentID/AgentName on CompletedTask and workspace via SessionCwd.
	m.CompleteSession("claude-session", "fixed tests", "done")
	snap = m.Snapshot()
	if len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].AgentID != "claude" || snap.CompletedTasks[0].AgentName != "Claude Code" {
		t.Fatalf("expected CompletedTask to preserve claude agent identity, got %+v", snap.CompletedTasks)
	}
	if gotCwd := m.SessionCwd("claude-session"); gotCwd != "/work/claude" {
		t.Fatalf("expected preserved SessionCwd=/work/claude, got %q", gotCwd)
	}
}

func TestConfigStoreHealsInvalidFieldsWithoutSkippingNormalization(t *testing.T) {
	cfgPath := filepath.Join(t.TempDir(), "config.json")
	raw := `{
		"approvalEnabled": false,
		"personaId": "deleted_custom_persona",
		"voiceId": "deleted_voice",
		"chatterLevel": "invalid_level",
		"voiceVerbosity": "invalid_verb",
		"sttBackend": "invalid_stt",
		"taskReportMode": "invalid_mode",
		"scale": 5.0,
		"topPillMode": "bogus",
		"voiceProviders": {"sttProvider": "bogus", "ttsProvider": "bogus"},
		"packIdleMotions": {"../evil": {"mode": "pinned", "pin": "idle"}, "dafeiyu": {"mode": "pinned", "pin": "eat_gobble"}}
	}`
	if err := os.WriteFile(cfgPath, []byte(raw), 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := config.NewStore(cfgPath)
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}
	got := store.Get()
	if got.PersonaID != model.DefaultConfig().PersonaID {
		t.Fatalf("expected healed PersonaID, got %q", got.PersonaID)
	}
	if got.Scale != 2.0 {
		t.Fatalf("expected downstream Scale normalization (clamped to 2.0), got %v", got.Scale)
	}
	if got.TopPillMode != "abnormal" {
		t.Fatalf("expected downstream TopPillMode normalization to abnormal, got %q", got.TopPillMode)
	}
	if got.VoiceProviders.STTProvider != model.VoiceProviderLocal || got.VoiceProviders.TTSProvider != model.VoiceProviderLocal {
		t.Fatalf("expected healed VoiceProviders, got %+v", got.VoiceProviders)
	}
	if _, badExists := got.PackIdleMotions["../evil"]; badExists {
		t.Fatalf("expected invalid packId stripped from PackIdleMotions: %+v", got.PackIdleMotions)
	}
	if got.PackIdleMotions["dafeiyu"].Pin != "eat_gobble" {
		t.Fatalf("expected valid PackIdleMotions entry preserved: %+v", got.PackIdleMotions)
	}
}

func TestCompletedTasksUnreadPersistenceAndReadSync(t *testing.T) {
	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 25, 18, 0, 0, 0, time.UTC)
	nowFn := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curTime
	}

	cfgStore, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()
	m := NewMachine(cfgStore, hub, Options{
		IdleFallbackDelay: 30 * time.Millisecond,
		SleepAfterIdle:    time.Hour,
		NowFunc:           nowFn,
	})
	defer m.Close()

	// 1. Complete an AGY root task, a Claude Code task, and an AGY subagent task.
	m.UpsertSessionWithAgent("agy-root-1", "agy", "Antigravity", "", "/repo", "run_command", "部署集群", "working")
	m.UpsertSessionWithAgent("agy-root-2", "agy", "Antigravity", "", "/repo", "edit_file", "修登录 bug", "working")
	m.UpsertSessionWithAgent("claude-1", "claude", "Claude Code", "", "/repo", "bash", "跑单测", "working")
	m.UpsertSessionWithAgent("agy-sub-1", "agy", "Antigravity", "", "/repo", "", "子任务 · 调研", "working")

	completedAt := curTime
	m.CompleteSessionWithAgent("agy-root-1", "agy", "Antigravity", "/repo", "部署集群", "done")
	m.CompleteSessionWithAgent("agy-root-2", "agy", "Antigravity", "/repo", "修登录 bug", "done")
	m.CompleteSessionWithAgent("claude-1", "claude", "Claude Code", "/repo", "跑单测", "done")
	m.CompleteSubagentSessionWithAgent("agy-sub-1", "agy", "Antigravity", "/repo", "子任务 · 调研", "done")

	// 2. Advance 10 minutes while completely idle:
	//    - Subagent task ages out cleanly (>20s idle window) so it never lingers unread forever.
	//    - Both AGY root tasks and the Claude Code task persist indefinitely while unread!
	curTime = curTime.Add(10 * time.Minute)
	changed := m.ReconcileSessions(map[string]LSConvState{
		// Viewed BEFORE completion -> still unread!
		"agy-root-1": {LastUserViewTime: completedAt.Add(-2 * time.Second)},
		// Empty annotation (zero LastUserViewTime) -> still unread!
		"agy-root-2": {},
	}, nil)
	if !changed {
		t.Fatal("expected subagent task to age out on reconcile")
	}
	snap := m.Snapshot()
	if len(snap.CompletedTasks) != 3 {
		t.Fatalf("expected 3 unread root tasks (2 AGY + 1 Claude) after 10m, got %+v", snap.CompletedTasks)
	}

	// 3. User opens agy-root-1 in IDE (LastUserViewTime >= CompletedAt) and archives agy-root-2:
	//    both AGY tasks clear automatically while Claude Code task persists until manual ack.
	changed = m.ReconcileSessions(map[string]LSConvState{
		"agy-root-1": {LastUserViewTime: completedAt.Add(5 * time.Second)},
		"agy-root-2": {Archived: true},
		// Even if an unrelated LS entry exists with claude-1 ID, non-AGY tasks ignore AGY read timestamps.
		"claude-1": {LastUserViewTime: curTime, Archived: true},
	}, nil)
	if !changed {
		t.Fatal("expected viewed/archived AGY tasks to clear automatically")
	}
	snap = m.Snapshot()
	if len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].ConversationID != "claude-1" {
		t.Fatalf("expected only unread claude-1 remaining, got %+v", snap.CompletedTasks)
	}

	// 4. Manual AckCompletedTasks clears remaining non-AGY unread tasks.
	m.AckCompletedTasks()
	if snap = m.Snapshot(); len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected all completedTasks cleared after manual ack, got %+v", snap.CompletedTasks)
	}
}

func TestLatestActiveSession(t *testing.T) {
	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 26, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time {
		clockMu.Lock()
		defer clockMu.Unlock()
		return curTime
	}

	cfgStore, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()
	m := NewMachine(cfgStore, hub, Options{
		IdleFallbackDelay: 30 * time.Millisecond,
		SleepAfterIdle:    time.Hour,
		NowFunc:           nowFn,
	})
	defer m.Close()

	// Empty machine has no active session.
	if _, ok := m.LatestActiveSession(); ok {
		t.Fatal("expected LatestActiveSession() == false on empty machine")
	}

	// Add two active sessions at different timestamps; newest must win.
	m.UpsertSession("conv-old", "pro", "/Users/dev/old-repo", "read_file", "read config", "working")
	m.SetSessionTranscriptPath("conv-old", "/home/.gemini/antigravity/brain/conv-old/transcript.jsonl")

	curTime = curTime.Add(5 * time.Second)
	m.UpsertSession("conv-new", "pro", "/Users/dev/agy-pet", "edit_file", "修登录 bug", "working")
	m.SetSessionTranscriptPath("conv-new", "/home/.gemini/antigravity/brain/conv-new/transcript.jsonl")

	got, ok := m.LatestActiveSession()
	if !ok {
		t.Fatal("expected LatestActiveSession() == true")
	}
	if got.ConversationID != "conv-new" || got.Workspace != "/Users/dev/agy-pet" || got.LastTool != "edit_file" || got.LastUserInput != "修登录 bug" || got.Status != "working" {
		t.Fatalf("unexpected LatestActiveSession: %+v", got)
	}
	if !strings.HasSuffix(got.TranscriptPath, "conv-new/transcript.jsonl") {
		t.Fatalf("unexpected transcriptPath: %q", got.TranscriptPath)
	}

	// Complete sessions and verify recent root completion fallback works within 30m.
	m.RemoveSession("conv-old")
	m.CompleteSessionWithAgent("conv-new", "agy", "Antigravity", "/Users/dev/agy-pet", "修登录 bug", "done")
	curTime = curTime.Add(2 * time.Minute)
	fallback, ok := m.LatestActiveSession()
	if !ok || fallback.ConversationID != "conv-new" || fallback.Workspace != "/Users/dev/agy-pet" {
		t.Fatalf("expected recent completed root fallback, got ok=%v info=%+v", ok, fallback)
	}
}
