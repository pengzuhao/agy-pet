package state

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
)

func TestMachineTransitionsIdleAndSleepTimers(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()

	m := NewMachine(store, hub, Options{
		IdleFallbackDelay: 40 * time.Millisecond,
		SleepAfterIdle:    120 * time.Millisecond,
	})
	defer m.Close()

	// 1) Pet triggers happy state with CuePet
	res := m.Interact("pet", "", 1)
	if !res.OK || res.Suppressed || res.State != model.StateHappy || res.Cue != model.CuePet {
		t.Fatalf("expected pet trigger with CuePet, got %+v", res)
	}

	// 2) Wait for fallback back to idle
	time.Sleep(70 * time.Millisecond)
	if st := m.Snapshot().State; st != model.StateIdle {
		t.Fatalf("expected fallback to idle, got %s", st)
	}

	// 3) Wait for sleep timer
	time.Sleep(150 * time.Millisecond)
	if st := m.Snapshot().State; st != model.StateSleeping {
		t.Fatalf("expected sleeping after idle timeout, got %s", st)
	}

	// 4) Unknown interaction action returns ok=false
	bad := m.Interact("jealous", "Cursor", 1)
	if bad.OK {
		t.Fatalf("expected removed jealous action to return ok=false, got %+v", bad)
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
	if r1.State != model.StateHappy || r3.State != model.StateHappy {
		t.Fatalf("expected happy state on poke and poke_burst, got r1=%s r3=%s", r1.State, r3.State)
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

func TestSessionCountsDeduplicationAndReconcile(t *testing.T) {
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

	// 2. Stale non-LS ghost session expires after TTL (>4m) while LS-confirmed running session stays alive,
	//    and LS-reported IDLE session moves cleanly to completedTasks.
	m.UpsertSession("conv-2", "gemini", "/tmp", "run_command", "deploy", "working")
	m.UpsertSession("ghost-cursor", "cursor", "/tmp", "Bash", "old", "working")
	curTime = curTime.Add(10 * time.Minute)
	changed := m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-2": {RunState: "RUN_STATE_IDLE", Title: "deploy"},
	}, nil)
	if !changed {
		t.Fatal("expected ReconcileSessions to detect changes")
	}
	snap := m.Snapshot()
	if len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ConversationID != "conv-1" {
		t.Fatalf("expected only conv-1 active after reconcile, got %+v", snap.ActiveSessions)
	}
	if len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].ConversationID != "conv-2" {
		t.Fatalf("expected conv-2 in completedTasks, got %+v", snap.CompletedTasks)
	}

	// 3. After 65s with active sessions, unread root completedTasks (conv-2) MUST persist
	//    until viewed in IDE (LastUserViewTime >= CompletedAt) or archived.
	curTime = curTime.Add(65 * time.Second)
	changed = m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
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
	}, nil)
	if !changed {
		t.Fatal("expected ReconcileSessions to clear conv-2 once viewed in IDE")
	}
	snap = m.Snapshot()
	if len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected viewed conv-2 cleared from completedTasks, got %+v", snap.CompletedTasks)
	}

	// 4. Canceled conversation (TranscriptCanceled=true) clears without falsely incrementing completedTasks.
	m.UpsertSession("conv-3", "gemini", "/tmp", "run_command", "canceled task", "working")
	curTime = curTime.Add(10 * time.Second)
	changed = m.ReconcileSessions(map[string]LSConvState{
		"conv-1": {RunState: "RUN_STATE_RUNNING", Title: "task 1"},
		"conv-3": {RunState: "RUN_STATE_IDLE", Title: "canceled task", TranscriptTerminal: true, TranscriptCanceled: true},
	}, nil)
	if !changed {
		t.Fatal("expected ReconcileSessions to clear canceled conv-3")
	}
	snap = m.Snapshot()
	if len(snap.CompletedTasks) != 0 || len(snap.ActiveSessions) != 1 {
		t.Fatalf("unexpected state after cancel: done=%d active=%d", len(snap.CompletedTasks), len(snap.ActiveSessions))
	}

	// 5. Freshly started session (<4s) must NOT be prematurely completed when LS transiently reports RUN_STATE_IDLE.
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

	// 6. Recently completed / canceled session must NOT be resurrected by a lagging LS RUN_STATE_RUNNING poll.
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

	// 7. CancelSession removes active session without adding it to completedTasks and prevents resurrection.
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

func TestReconcileFSMSyncSubagentAndTTL(t *testing.T) {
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
	if !res.Changed {
		t.Fatalf("expected changed=true, got %+v", res)
	}
	snap := m.Snapshot()
	if snap.State != model.StateWorking || len(snap.ActiveSessions) != 2 {
		t.Fatalf("expected working with main-1 and sub-1, got state=%s sessions=%+v", snap.State, snap.ActiveSessions)
	}

	// 2. Finished subagent (RUN_STATE_IDLE + TranscriptTerminal) transitions cleanly to completedTasks immediately.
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

	// 3. While StateSpeaking is active, reconcile must NOT clobber StateSpeaking.
	m.SetState(model.StateSpeaking, "正在播报", model.EmotionHappy, 5000, "report", 0)
	m.ReconcileSessionsDetailed(map[string]LSConvState{
		"main-1": {RunState: "RUN_STATE_RUNNING", Title: "Main task"},
	}, nil, nil)
	if st := m.Snapshot().State; st != model.StateSpeaking {
		t.Fatalf("expected StateSpeaking preserved during reconcile, got %s", st)
	}

	// 4. Passive/canceled subagent (e.g. swarm_wait) is NOT added to activeSessions or completedTasks.
	m.AckCompletedTasks()
	m.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "status", 0)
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

	// 5. Orphan working session expires after workingSessionTTL (4m) and pet returns to StateIdle.
	m.UpsertSession("orphan-work", "agy", "/tmp", "read_file", "work", "working")
	advance(30 * time.Minute)
	m.ReconcileSessionsDetailed(map[string]LSConvState{}, nil, nil)
	snap = m.Snapshot()
	if len(snap.ActiveSessions) != 0 || snap.State != model.StateIdle {
		t.Fatalf("expected orphan sessions expired and pet idle, got state=%s active=%d", snap.State, len(snap.ActiveSessions))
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

func TestReconcilePreservesNonAGYAgentIdentity(t *testing.T) {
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

	m.UpsertSession("claude-session", "claude-sonnet", "/work/claude", "Bash", "fix tests", "working")

	orphanChecked := map[string]bool{}
	m.ReconcileSessionsDetailed(map[string]LSConvState{}, nil, func(convID string) bool {
		orphanChecked[convID] = true
		return true
	})

	if orphanChecked["claude-session"] {
		t.Fatal("non-AGY claude-session must NEVER hit AGY orphan terminal check")
	}

	snap := m.Snapshot()
	byID := map[string]model.ActiveSession{}
	for _, s := range snap.ActiveSessions {
		byID[s.ConversationID] = s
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
