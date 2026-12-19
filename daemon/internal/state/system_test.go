package state

import (
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
)

func TestHandleSystemEventPriorityCooldownSnoozeAndDND(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()

	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 18, 21, 0, 0, 0, time.UTC)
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

	// 1) Idle CPU high triggers alert with category & v3 quick-action identifiers.
	res := m.HandleSystemEvent(model.SystemEventRequest{
		EventType: "cpu_high",
		Detail:    "CPU 93% · node",
	})
	if !res.OK || res.Suppressed || res.State != model.StateError || res.Mood != "overheat" || res.Cue != model.CueAlert {
		t.Fatalf("unexpected cpu_high result: %+v", res)
	}
	if res.Bubble == nil || res.Bubble.Category != "perf" || len(res.Bubble.Actions) != 3 ||
		res.Bubble.Actions[0] != "top_procs" || res.Bubble.Actions[1] != "snooze_1h" || res.Bubble.Actions[2] != "dismiss" ||
		!strings.Contains(res.Bubble.Text, "node") {
		t.Fatalf("expected perf bubble with 3 actions & detail, got %+v", res.Bubble)
	}

	// 2) Immediate repeat hits cooldown.
	res2 := m.HandleSystemEvent(model.SystemEventRequest{EventType: "cpu_high", Detail: "CPU 95%"})
	if !res2.Suppressed || res2.Reason != "cooldown" {
		t.Fatalf("expected cooldown suppression, got %+v", res2)
	}

	// 3) Force bypasses cooldown for manual Settings self-test.
	resForce := m.HandleSystemEvent(model.SystemEventRequest{EventType: "cpu_high", Detail: "测试", Force: true})
	if resForce.Suppressed || !resForce.OK {
		t.Fatalf("expected force trigger to bypass cooldown, got %+v", resForce)
	}

	// 4) Meeting DND suppresses alerts (except meeting_started).
	advance(15 * time.Minute)
	resMeeting := m.HandleSystemEvent(model.SystemEventRequest{
		EventType: "cpu_high",
		Detail:    "CPU 91%",
		InMeeting: true,
	})
	if !resMeeting.Suppressed || resMeeting.Reason != "in_meeting" {
		t.Fatalf("expected in_meeting suppression, got %+v", resMeeting)
	}

	// 5) Snooze silences event until expiry.
	m.SnoozeSystemEvent("battery_low", 60*time.Minute)
	resSnoozed := m.HandleSystemEvent(model.SystemEventRequest{EventType: "battery_low", Detail: "15%"})
	if !resSnoozed.Suppressed || resSnoozed.Reason != "snoozed" {
		t.Fatalf("expected snoozed suppression, got %+v", resSnoozed)
	}
	advance(61 * time.Minute)
	resAfterSnooze := m.HandleSystemEvent(model.SystemEventRequest{EventType: "battery_low", Detail: "12%"})
	if resAfterSnooze.Suppressed || resAfterSnooze.Mood != "low_battery" {
		t.Fatalf("expected battery_low after snooze expiry, got %+v", resAfterSnooze)
	}

	// 6) When AGY is busy: non-urgent is suppressed, urgent shows bubble without clobbering working state.
	m.UpsertSession("conv-1", "pro", "/tmp", "run_command", "build", "working")
	m.SetState(model.StateWorking, "工作中", model.EmotionNeutral, 3000, "status", 0)

	resBusyInfo := m.HandleSystemEvent(model.SystemEventRequest{EventType: "power_plugged", Detail: "80%"})
	if !resBusyInfo.Suppressed || resBusyInfo.Reason != "busy" {
		t.Fatalf("expected non-urgent event suppressed while busy, got %+v", resBusyInfo)
	}

	resBusyUrgent := m.HandleSystemEvent(model.SystemEventRequest{EventType: "network_offline"})
	if resBusyUrgent.Suppressed || resBusyUrgent.State != model.StateWorking || m.Snapshot().State != model.StateWorking {
		t.Fatalf("expected urgent event to keep working state while showing bubble, got %+v", resBusyUrgent)
	}

	// 7) Approval pending suppresses even urgent events.
	m.SetApproval(&model.ApprovalRequest{RequestID: "req-1", ToolName: "run_command", TimeoutSec: 30}, "审批")
	resApproval := m.HandleSystemEvent(model.SystemEventRequest{EventType: "mem_high", Detail: "92%"})
	if !resApproval.Suppressed || resApproval.Reason != "approval_pending" {
		t.Fatalf("expected approval_pending suppression, got %+v", resApproval)
	}
	m.SetApproval(nil, "")
	m.RemoveSession("conv-1")
	m.SetState(model.StateIdle, "", model.EmotionNeutral, 3000, "status", 0)

	// 8) Category switch disables perf alerts.
	off := false
	if _, err := store.Update(model.ConfigPatch{MonitorPerfEnabled: &off}); err != nil {
		t.Fatal(err)
	}
	advance(20 * time.Minute)
	resDisabled := m.HandleSystemEvent(model.SystemEventRequest{EventType: "thermal_high", Detail: "严重过热"})
	if !resDisabled.Suppressed || resDisabled.Reason != "disabled" {
		t.Fatalf("expected disabled suppression, got %+v", resDisabled)
	}
}

func TestAllPersonasHaveSystemEventLines(t *testing.T) {
	events := append([]string{}, personas.AllPlanBSystemEvents...)
	events = append(events,
		"cpu_high", "mem_high", "thermal_high",
		"battery_low", "network_offline", "network_online",
		"headphone_connected", "meeting_started", "system_wake", "sedentary_break",
	)
	for _, pub := range personas.All() {
		p := personas.MustGet(pub.ID)
		for _, ev := range events {
			line := p.FormatSystemEventLine(ev, "90%")
			if strings.TrimSpace(line) == "" {
				t.Fatalf("empty system event line for persona=%s event=%s", pub.ID, ev)
			}
			if strings.Contains(line, "%s") || strings.Contains(line, "{{proc}}") {
				t.Fatalf("unformatted placeholder for persona=%s event=%s: %s", pub.ID, ev, line)
			}
		}
	}
}

func TestPlanBAllEventsSixLevelPriorityMeetingSilenceAndCategorySnooze(t *testing.T) {
	store, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	defer hub.Close()

	var clockMu sync.Mutex
	curTime := time.Date(2026, 12, 19, 8, 30, 0, 0, time.Local) // 08:30 morning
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

	// 1) overheat injects TopProcess into {{proc}} and carries perf actions ["top_procs", "snooze_1h", "dismiss"].
	resOverheat := m.HandleSystemEvent(model.SystemEventRequest{
		EventType:  "overheat",
		TopProcess: "Chrome Helper",
		Detail:     "CPU 88%",
	})
	if !resOverheat.OK || resOverheat.Suppressed || resOverheat.Priority != PriorityUrgentAlert || resOverheat.Cue != model.CueAlert {
		t.Fatalf("unexpected overheat result: %+v", resOverheat)
	}
	if resOverheat.Bubble == nil || !strings.Contains(resOverheat.Bubble.Text, "Chrome Helper") {
		t.Fatalf("expected {{proc}} replaced by Chrome Helper, got %+v", resOverheat.Bubble)
	}

	// 2) wake_greeting automatically uses time-of-day greeting when Detail is empty, with ["snooze_1h", "dismiss"] & zero audio cue.
	resWake := m.HandleSystemEvent(model.SystemEventRequest{EventType: "wake_greeting"})
	if !resWake.OK || resWake.Suppressed || resWake.Cue != "" {
		t.Fatalf("expected silent wake_greeting bubble, got %+v", resWake)
	}
	if resWake.Bubble == nil || !strings.Contains(resWake.Bubble.Text, "早上好") ||
		resWake.Bubble.Category != "wellness" || len(resWake.Bubble.Actions) != 2 || resWake.Bubble.Actions[0] != "snooze_1h" {
		t.Fatalf("unexpected wake_greeting bubble: %+v", resWake.Bubble)
	}

	// 3) Verify ALL non-meeting Plan B events fire cleanly when Idle (Level 6), and ONLY the 4 urgent Level-4 events have non-empty Cue.
	urgentSet := map[string]bool{
		"overheat":         true,
		"thermal_throttle": true,
		"battery_critical": true,
		"offline":          true,
	}
	advance(2 * time.Hour)
	m.SetState(model.StateIdle, "", model.EmotionNeutral, 3000, "status", 0)
	for _, ev := range personas.AllPlanBSystemEvents {
		if ev == "meeting" {
			continue
		}
		advance(2 * time.Hour)
		m.SetState(model.StateIdle, "", model.EmotionNeutral, 3000, "status", 0)
		r := m.HandleSystemEvent(model.SystemEventRequest{
			EventType:  ev,
			TopProcess: "rg",
		})
		if !r.OK || r.Suppressed || r.Bubble == nil {
			t.Fatalf("event %s failed in idle state: %+v", ev, r)
		}
		if urgentSet[ev] {
			if r.Cue == "" || r.Priority != PriorityUrgentAlert {
				t.Fatalf("expected urgent event %s to have Priority=4 and short WAV cue, got %+v", ev, r)
			}
		} else {
			if r.Cue != "" || r.Priority != PriorityNormalReaction {
				t.Fatalf("expected normal event %s to have Priority=5 and empty Cue, got %+v", ev, r)
			}
		}
	}

	// 4) Strict 6-level priority arbitration:
	//    Level 2 (Speaking): suppresses ALL Level 5 normal events; Level 4 urgent keeps StateSpeaking & mutes Cue so speech isn't interrupted!
	advance(2 * time.Hour)
	m.SetState(model.StateSpeaking, "正在语音对话", model.EmotionHappy, 5000, "speech_sync", 0)
	if gotPrio := m.CurrentPriority(); gotPrio != PrioritySpeaking {
		t.Fatalf("expected PrioritySpeaking (2), got %d", gotPrio)
	}
	for _, lvl5 := range []string{"low_battery", "mem_stress", "swap_stress", "headphones_connected", "display_connected", "wellness", "late_night", "music", "coding_focus", "video_chill"} {
		r := m.HandleSystemEvent(model.SystemEventRequest{EventType: lvl5})
		if !r.Suppressed || r.Reason != "busy" {
			t.Fatalf("expected Level 5 event %s suppressed during Level 2 Speaking, got %+v", lvl5, r)
		}
	}
	rSpeakUrgent := m.HandleSystemEvent(model.SystemEventRequest{EventType: "battery_critical", Detail: "7%"})
	if rSpeakUrgent.Suppressed || rSpeakUrgent.State != model.StateSpeaking || rSpeakUrgent.Cue != "" {
		t.Fatalf("expected Level 4 battery_critical during Speaking to preserve StateSpeaking with zero audio cue, got %+v", rSpeakUrgent)
	}

	// 5) Meeting mode ("meeting"): enforces ZERO audio, ZERO popup bubble, and latches DND until meeting ends.
	m.SetState(model.StateIdle, "", model.EmotionNeutral, 3000, "status", 0)
	sseCh, unsub := hub.Subscribe()
	defer unsub()

	rMeet := m.HandleSystemEvent(model.SystemEventRequest{EventType: "meeting"})
	if !rMeet.OK || rMeet.Suppressed || rMeet.Mood != "meeting" || rMeet.Bubble != nil || rMeet.Cue != "" {
		t.Fatalf("expected meeting event to emit zero bubble and zero audio cue, got %+v", rMeet)
	}
	// Drain initial SSE events and confirm NO "bubble" SSE event was broadcast for meeting!
	meetTimeout := time.After(60 * time.Millisecond)
drainMeet:
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "bubble" {
				t.Fatalf("meeting mode must NOT broadcast a popup bubble SSE event: %s", string(ev.Data))
			}
		case <-meetTimeout:
			break drainMeet
		}
	}
	// Subsequent urgent overheat while latched in meeting MUST be suppressed!
	advance(20 * time.Minute)
	rDuringMeet := m.HandleSystemEvent(model.SystemEventRequest{EventType: "overheat", TopProcess: "Zoom"})
	if !rDuringMeet.Suppressed || rDuringMeet.Reason != "in_meeting" {
		t.Fatalf("expected overheat suppressed while latched in meeting, got %+v", rDuringMeet)
	}
	// Leaving meeting via snapshot clears latch.
	m.UpdateSystemSnapshot(model.SystemSnapshot{InMeeting: false})

	// 6) Category Snooze ("perf" for 3600s, then "all") + SnoozedCategories in Snapshot.
	if _, snoozed, err := m.SnoozeSystemCategory("perf", 3600*time.Second); err != nil || len(snoozed) != 1 || snoozed[0] != "perf" {
		t.Fatalf("SnoozeSystemCategory(perf) failed: snoozed=%v err=%v", snoozed, err)
	}
	if snap := m.Snapshot(); len(snap.SnoozedCategories) != 1 || snap.SnoozedCategories[0] != "perf" {
		t.Fatalf("expected Snapshot().SnoozedCategories=[perf], got %+v", snap.SnoozedCategories)
	}
	rSwapSnoozed := m.HandleSystemEvent(model.SystemEventRequest{EventType: "swap_stress", Detail: "Swap 8GB"})
	if !rSwapSnoozed.Suppressed || rSwapSnoozed.Reason != "snoozed" {
		t.Fatalf("expected swap_stress (perf) suppressed by perf snooze, got %+v", rSwapSnoozed)
	}
	// Non-snoozed category ("network") still fires!
	advance(10 * time.Minute)
	rOffline := m.HandleSystemEvent(model.SystemEventRequest{EventType: "offline"})
	if rOffline.Suppressed {
		t.Fatalf("expected network offline not affected by perf snooze, got %+v", rOffline)
	}
	// Expire perf snooze after 1h -> snoozedCategories becomes empty [] and perf fires again!
	advance(55 * time.Minute)
	if snap := m.Snapshot(); len(snap.SnoozedCategories) != 0 {
		t.Fatalf("expected expired snoozedCategories to prune cleanly, got %+v", snap.SnoozedCategories)
	}
	rSwapAfter := m.HandleSystemEvent(model.SystemEventRequest{EventType: "swap_stress", Detail: "Swap 9GB"})
	if rSwapAfter.Suppressed {
		t.Fatalf("expected swap_stress to fire after 1h snooze expired, got %+v", rSwapAfter)
	}

	// Snooze "all" silences all 5 categories.
	if _, allSnoozed, err := m.SnoozeSystemCategory("all", 1800*time.Second); err != nil || len(allSnoozed) != 5 {
		t.Fatalf("expected 5 categories snoozed for 'all', got %v err=%v", allSnoozed, err)
	}
}
