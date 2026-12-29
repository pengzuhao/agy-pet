package server

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

func TestTaskReportContentHashDedupLongWindowEmptyConvAndExternalAgent(t *testing.T) {
	h := newTestHarness(t, nil)

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all"}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set taskReportMode=all failed: err=%v resp=%v", err, rCfg)
	}
	rCfg.Body.Close()

	// 1. Same convID + same normalized content repeated AFTER 30s (simulated 2h ago) MUST be deduplicated.
	already1, _, _, _ := h.srv.markReported("swarm-coord-1", "已启动 /swarm 并行开工，拆分为两条赛道。")
	if already1 {
		t.Fatal("first report should not be marked duplicate")
	}
	// Backdate timestamp beyond the old 30s cooldown (2 hours ago, still within 24h TTL).
	h.srv.dispatchMu.Lock()
	entry := h.srv.reported["swarm-coord-1"]
	entry.ReportedAt = time.Now().Add(-2 * time.Hour)
	h.srv.reported["swarm-coord-1"] = entry
	h.srv.dispatchMu.Unlock()

	already2, _, _, reason2 := h.srv.markReported("swarm-coord-1", "  已启动   /swarm 并行开工，拆分为两条赛道。\n")
	if !already2 || reason2 == "" {
		t.Fatalf("expected repeated same-content report after 2h to be deduplicated, got already=%v reason=%q", already2, reason2)
	}

	// 2. Same convID with genuinely NEW content MUST NOT be blocked.
	alreadyNew, _, _, _ := h.srv.markReported("swarm-coord-1", "全部 worker 已完工，单测 100% 通过。")
	if alreadyNew {
		t.Fatal("new content on same convID must be allowed")
	}

	// 3. Even if the OLD content reappears later within 24h (not just last hash), ring cache still deduplicates it.
	alreadyOldAgain, _, _, reasonOld := h.srv.markReported("swarm-coord-1", "已启动 /swarm 并行开工，拆分为两条赛道。")
	if !alreadyOldAgain || reasonOld == "" {
		t.Fatalf("expected older content re-appearing within 24h to be deduplicated, got already=%v reason=%q", alreadyOldAgain, reasonOld)
	}

	// 4. Empty convID == "" STILL deduplicates identical content hash for 24h.
	alreadyEmpty1, _, _, _ := h.srv.markReported("", "无会话ID的任务完成通知。")
	if alreadyEmpty1 {
		t.Fatal("first empty-convID report should be allowed")
	}
	alreadyEmpty2, _, _, reasonEmpty := h.srv.markReported("", "无会话ID的任务完成通知。")
	if !alreadyEmpty2 || reasonEmpty == "" {
		t.Fatalf("duplicate empty-convID report must be deduplicated, got already=%v reason=%q", alreadyEmpty2, reasonEmpty)
	}

	// 5. Ring cache retains at least 256 unique hashes.
	for i := 0; i < 260; i++ {
		if dup, _, _, _ := h.srv.markReported("ring-conv", fmt.Sprintf("unique-task-report-payload-%04d", i)); dup {
			t.Fatalf("unexpected dup on unique payload %d", i)
		}
	}
	// Check that all of the most recent 256 items remain deduplicated.
	for i := 4; i < 260; i++ {
		if dup, _, _, _ := h.srv.markReported("ring-conv", fmt.Sprintf("unique-task-report-payload-%04d", i)); !dup {
			t.Fatalf("expected ring cache to retain recent 256 hashes; missed item %d", i)
		}
	}

	// 6. External Agent Stop hook (Claude/Cursor/Codex) uses the same dedup function.
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	agentBody := `{"session_id":"claude-dedup-1","summary":"重构完成，所有检查通过。"}`
	respA, err := h.client.Post(h.baseURL+"/api/agents/claude/hook/Stop", "application/json", strings.NewReader(agentBody))
	if err != nil || respA.StatusCode != http.StatusOK {
		t.Fatalf("first external agent Stop failed: err=%v resp=%v", err, respA)
	}
	respA.Body.Close()

	// Wait for first audio_play to confirm first Stop spoke.
	gotFirst := false
	deadline := time.After(2 * time.Second)
	for !gotFirst {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") && ap.Gen > 0 {
					gotFirst = true
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for first external agent audio_play")
		}
	}

	// Second identical external Agent Stop MUST be deduplicated (deduped:true and zero audio_play).
	respB, err := h.client.Post(h.baseURL+"/api/agents/claude/hook/Stop", "application/json", strings.NewReader(agentBody))
	if err != nil || respB.StatusCode != http.StatusOK {
		t.Fatalf("second external agent Stop failed: err=%v resp=%v", err, respB)
	}
	var outB map[string]any
	_ = json.NewDecoder(respB.Body).Decode(&outB)
	respB.Body.Close()
	if deduped, _ := outB["deduped"].(bool); !deduped {
		t.Fatalf("expected second external agent Stop to return deduped=true, got %+v", outB)
	}

	quietDeadline := time.After(250 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("duplicate external agent Stop must NOT emit audio_play, got %s", string(ev.Data))
			}
		case <-quietDeadline:
			return
		}
	}
}

func TestTaskReportsQueueSequentiallyWithoutPreemptingActiveVoice(t *testing.T) {
	h := newTestHarness(t, nil)

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all"}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set taskReportMode=all failed: err=%v resp=%v", err, rCfg)
	}
	rCfg.Body.Close()

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Seed session cwds so resolveTaskReportSource picks up project names.
	h.machine.UpsertSessionWithAgent("bg-conv-nginx", "agy", "Antigravity", "", "/tmp/ws/nginx-model", "run_command", "巡检 dev", "working")
	h.machine.UpsertSessionWithAgent("disp-conv-agypet", "agy", "Antigravity", "", "/tmp/ws/agy-pet", "edit_file", "修气泡误报", "working")

	// 1. Active voice turn in progress -> incoming task reports MUST NOT cancel it or emit audio_play yet.
	activeCtx, activeGen := h.srv.beginVoiceTurn()
	h.machine.SetState(model.StateSpeaking, "我正在回答主人刚才的问题呢", model.EmotionHappy, 5000, "chat", 0)

	h.srv.announceTaskCompletion("bg-conv-nginx", "", "巡检 dev", "NO_TOOL_CALL", "", "巡检全部通过零报错。")
	h.srv.trackDispatchedTask("disp-conv-agypet", "修气泡误报", "dispatch_app")
	h.srv.announceTaskCompletion("disp-conv-agypet", "", "修气泡误报", "NO_TOOL_CALL", "", "误报已经修好。")

	if activeCtx.Err() != nil {
		t.Fatal("queued task reports MUST NOT cancel an active voice turn")
	}
	if gotGen := h.srv.voiceGen.Load(); gotGen != activeGen {
		t.Fatalf("expected voiceGen to remain %d while active turn runs, got %d", activeGen, gotGen)
	}

	preDeadline := time.After(220 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("queued task report must NOT preempt active voice turn with audio_play: %s", string(ev.Data))
			}
		case <-preDeadline:
			goto afterActiveCheck
		}
	}
afterActiveCheck:

	// 2. Finish active voice turn -> both reports MUST play sequentially in strict FIFO order
	// with Interrupt=false and originating ProjectName metadata.
	h.srv.finishVoiceTurn(activeGen)

	var played []model.AudioPlayEvent
	fifoDeadline := time.After(4 * time.Second)
	for len(played) < 2 {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				if err := json.Unmarshal(ev.Data, &ap); err != nil {
					t.Fatalf("decode audio_play failed: %v", err)
				}
				if strings.HasPrefix(ap.URL, "/audio/tts-") {
					played = append(played, ap)
				}
			}
		case <-fifoDeadline:
			t.Fatalf("timed out waiting for 2 sequential task_report audio_play events, got %d: %+v", len(played), played)
		}
	}

	if played[0].ProjectName != "nginx-model" || played[1].ProjectName != "agy-pet" {
		t.Fatalf("expected FIFO order [nginx-model, agy-pet], got [%q, %q]", played[0].ProjectName, played[1].ProjectName)
	}
	for i, ap := range played {
		if ap.Interrupt {
			t.Fatalf("task report #%d (%s) must have Interrupt=false to avoid cutting previous audio", i, ap.ProjectName)
		}
		if !strings.Contains(ap.Text, ap.ProjectName) {
			t.Fatalf("task report #%d text %q should mention project %q", i, ap.Text, ap.ProjectName)
		}
	}
}

func TestCancelVoiceTurnClearsQueuedTaskReports(t *testing.T) {
	h := newTestHarness(t, nil)

	activeCtx, _ := h.srv.beginVoiceTurn()
	h.srv.enqueueTaskReport(queuedTaskReport{
		agentName:          "Antigravity",
		fallbackReportText: "nginx-model那边，排队测试。",
		emotion:            model.EmotionHappy,
		source:             model.BubbleSource{ProjectName: "nginx-model", ConversationID: "q-1"},
	})
	if !h.srv.hasPendingTaskReports() {
		t.Fatal("expected queued task report to be pending while voice turn is active")
	}

	if !h.srv.cancelVoiceTurn() {
		t.Fatal("expected cancelVoiceTurn to return true for active voice turn")
	}
	if activeCtx.Err() == nil {
		t.Fatal("expected activeCtx to be canceled")
	}
	if h.srv.hasPendingTaskReports() {
		t.Fatal("expected cancelVoiceTurn to clear pending queued task reports")
	}
}

func TestSpeechFinishVoiceTurnNoLeak(t *testing.T) {
	h := newTestHarness(t, nil)

	// Make TTS Manager ready so handleInteract/handleVoiceSpeak/handleVoiceAudition exercise full TTS path.
	wav := buildValidPCMWav(120 * time.Millisecond)
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL: "http://mock-ready-gate.local",
		HTTPClient: inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/health":
				_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":true}`))
			case "/synthesize":
				w.Header().Set("Content-Type", "audio/wav")
				_, _ = w.Write(wav)
			case "/cancel":
				_, _ = w.Write([]byte(`{"ok":true}`))
			default:
				http.NotFound(w, r)
			}
		})),
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// handleVoiceSpeak, handleVoiceAudition, and handleInteract MUST finishVoiceTurn (no voiceCancel leak)
	// and populate AudioPlayEvent.Gen > 0.
	respSpeak, err := h.client.Post(h.baseURL+"/api/voice/speak", "application/json", strings.NewReader(`{"text":"切换角色登场！"}`))
	if err != nil || respSpeak.StatusCode != http.StatusOK {
		t.Fatalf("voice/speak failed: err=%v resp=%v", err, respSpeak)
	}
	respSpeak.Body.Close()
	if h.srv.hasActiveVoiceTurn() {
		t.Fatal("handleVoiceSpeak leaked active voiceCancel after returning")
	}

	respAud, err := h.client.Post(h.baseURL+"/api/voice/audition", "application/json", strings.NewReader(`{"text":"试听一句"}`))
	if err != nil || respAud.StatusCode != http.StatusOK {
		t.Fatalf("voice/audition failed: err=%v resp=%v", err, respAud)
	}
	respAud.Body.Close()
	if h.srv.hasActiveVoiceTurn() {
		t.Fatal("handleVoiceAudition leaked active voiceCancel after returning")
	}

	respPoke, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"poke"}`))
	if err != nil || respPoke.StatusCode != http.StatusOK {
		t.Fatalf("interact poke failed: err=%v resp=%v", err, respPoke)
	}
	respPoke.Body.Close()

	// Collect all 3 AudioPlayEvents and verify Gen > 0 on each, plus wait for interact goroutine to release voiceCancel.
	seenAudio := 0
	deadline := time.After(2 * time.Second)
	for seenAudio < 3 {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if ap.Gen <= 0 {
					t.Fatalf("expected AudioPlayEvent.Gen > 0 for voice-turn playback, got %+v", ap)
				}
				seenAudio++
			}
		case <-deadline:
			t.Fatalf("expected 3 audio_play events, got %d", seenAudio)
		}
	}

	// Wait briefly for handleInteract goroutine defer finishVoiceTurn to complete.
	waitDeadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(waitDeadline) && h.srv.hasActiveVoiceTurn() {
		time.Sleep(10 * time.Millisecond)
	}
	if h.srv.hasActiveVoiceTurn() {
		t.Fatal("handleInteract leaked active voiceCancel after async TTS completion")
	}
}

func TestCancelTargetsTTSOnlyAndIsOrderedBeforeNextTurn(t *testing.T) {
	h := newTestHarness(t, nil)

	var mu sync.Mutex
	var events []string
	var cancelTargets []string

	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL: "http://mock-cancel-order.local",
		HTTPClient: inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/health":
				_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":true}`))
			case "/cancel":
				var body struct {
					Target string `json:"target"`
				}
				_ = json.NewDecoder(r.Body).Decode(&body)
				time.Sleep(25 * time.Millisecond)
				mu.Lock()
				cancelTargets = append(cancelTargets, body.Target)
				events = append(events, "cancel:"+body.Target)
				mu.Unlock()
				_, _ = w.Write([]byte(`{"ok":true}`))
			case "/synthesize":
				mu.Lock()
				events = append(events, "synthesize")
				mu.Unlock()
				w.Header().Set("Content-Type", "audio/wav")
				_, _ = w.Write(buildValidPCMWav(100 * time.Millisecond))
			default:
				http.NotFound(w, r)
			}
		})),
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	// 1. Start turn 1, then preempt with turn 2 via beginVoiceTurn, and immediately synthesize turn 2.
	//    /cancel MUST target "tts" only and complete strictly BEFORE turn 2's /synthesize!
	_, _ = h.srv.beginVoiceTurn()
	turn2Ctx, turn2Gen := h.srv.beginVoiceTurn()
	_, _, _ = h.srv.synthesizeCached(turn2Ctx, "新回合第一句", "neko_sweet", model.EmotionHappy, 1.0)
	h.srv.finishVoiceTurn(turn2Gen)

	// 2. Start turn 3, then cancel via cancelVoiceTurn -> MUST also send target:"tts" only.
	_, _ = h.srv.beginVoiceTurn()
	h.srv.cancelVoiceTurn()

	mu.Lock()
	gotTargets := append([]string(nil), cancelTargets...)
	gotEvents := append([]string(nil), events...)
	mu.Unlock()

	if len(gotTargets) != 2 {
		t.Fatalf("expected 2 /cancel calls, got %v (events=%v)", gotTargets, gotEvents)
	}
	for i, tgt := range gotTargets {
		if tgt != "tts" {
			t.Fatalf("cancel #%d expected target=\"tts\" (never \"all\"/\"stt\"), got %q", i, tgt)
		}
	}
	if len(gotEvents) < 2 || gotEvents[0] != "cancel:tts" || gotEvents[1] != "synthesize" {
		t.Fatalf("expected cancel:tts ordered strictly before next turn synthesize, got events=%v", gotEvents)
	}
}

func TestVoiceTranscribeEmptyTextForcesFilteredTrue(t *testing.T) {
	h := newTestHarness(t, nil)

	var nextJSON string
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL: "http://mock-stt-empty.local",
		HTTPClient: inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/health":
				_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":true}`))
			case "/stt/transcribe":
				w.Header().Set("Content-Type", "application/json")
				_, _ = w.Write([]byte(nextJSON))
			default:
				http.NotFound(w, r)
			}
		})),
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	wav := buildValidPCMWav(400 * time.Millisecond)

	cases := []struct {
		name       string
		engineResp string
		wantReason string
	}{
		{
			name:       "empty_text_unfiltered_from_backend",
			engineResp: `{"ok":true,"text":"","rawText":"","filtered":false,"engine":"qwen3_asr"}`,
			wantReason: "empty_transcript",
		},
		{
			name:       "whitespace_and_punct_only_from_backend",
			engineResp: `{"ok":true,"text":"  。。。...  ","rawText":"  。。。...  ","filtered":false,"engine":"qwen3_asr"}`,
			wantReason: "empty_transcript",
		},
		{
			name:       "backend_filtered_reason_preserved",
			engineResp: `{"ok":true,"text":"","rawText":"","filtered":true,"filterReason":"silence_gate","engine":"qwen3_asr"}`,
			wantReason: "silence_gate",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			nextJSON = tc.engineResp
			req, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/voice/transcribe?source=chat&session_id=s1", bytes.NewReader(wav))
			req.Header.Set("Content-Type", "audio/wav")
			resp, err := h.client.Do(req)
			if err != nil || resp.StatusCode != http.StatusOK {
				t.Fatalf("POST /api/voice/transcribe failed: err=%v resp=%v", err, resp)
			}
			var out struct {
				OK           bool   `json:"ok"`
				Text         string `json:"text"`
				Filtered     bool   `json:"filtered"`
				FilterReason string `json:"filterReason"`
			}
			if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
				t.Fatal(err)
			}
			resp.Body.Close()
			if !out.OK || !out.Filtered || out.Text != "" || out.FilterReason != tc.wantReason {
				t.Fatalf("expected ok=true filtered=true text=\"\" filterReason=%q, got %+v", tc.wantReason, out)
			}
		})
	}
}

func TestPostToolUseErrorDoesNotEmitVoiceCue(t *testing.T) {
	h := newTestHarness(t, nil)

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all","ttsEnabled":true}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set config failed: err=%v resp=%v", err, rCfg)
	}
	rCfg.Body.Close()

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	resp, err := h.client.Post(h.baseURL+"/api/hooks/PostToolUse", "application/json",
		strings.NewReader(`{"conversation_id":"conv-tool-err-1","tool_call":{"name":"run_command"},"error":"HTTP 503"}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/hooks/PostToolUse failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	deadline := time.After(250 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("PostToolUse error MUST NOT emit audio_play voice cue, got %s", string(ev.Data))
			}
		case <-deadline:
			return
		}
	}
}

func TestBackgroundWaitingAndPeriodicPollingDowngradedToSilentBubble(t *testing.T) {
	h := newTestHarness(t, nil)

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all","ttsEnabled":true}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set config failed: err=%v resp=%v", err, rCfg)
	}
	rCfg.Body.Close()

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	suppressed := []struct {
		convID string
		text   string
	}{
		{"bg-wait-1", "[Waiting for H100 retry result (total attempt 15).]"},
		{"bg-wait-2", "第 15 次尝试 H100 仍为 HTTP 503，继续等待下一次自动尝试。"},
		{"bg-poll-1", "[巡检 4/6 · 00:02] 核心业务全部正常，ALB 全 200，零报错零重启，飞书零告警。"},
		{"bg-wait-3", "等待 agy-hub 和 agy-memloom 完成。"},
	}

	for _, tc := range suppressed {
		h.srv.announceTaskCompletion(tc.convID, "", "任务", "NO_TOOL_CALL", "", tc.text)
	}

	quietDeadline := time.After(250 * time.Millisecond)
	seenBubble := 0
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("routine waiting/polling report MUST downgrade to silent bubble, got audio_play: %s", string(ev.Data))
			}
			if ev.Type == "bubble" {
				seenBubble++
			}
		case <-quietDeadline:
			goto checkPositive
		}
	}
checkPositive:
	if seenBubble == 0 {
		t.Fatal("expected downgraded waiting/polling reports to emit silent bubble events")
	}

	// Positive guard 1: periodic patrol with genuine failure MUST still speak.
	h.srv.announceTaskCompletion("bg-poll-alert", "", "巡检", "NO_TOOL_CALL", "", "[巡检 4/6 · 00:02] 发现异常：pod OOMKilled 触发飞书告警")
	waitForTTS := func(label string) {
		deadline := time.After(3 * time.Second)
		for {
			select {
			case ev := <-sseCh:
				if ev.Type == "audio_play" {
					var ap model.AudioPlayEvent
					_ = json.Unmarshal(ev.Data, &ap)
					if strings.HasPrefix(ap.URL, "/audio/tts-") {
						return
					}
				}
			case <-deadline:
				t.Fatalf("expected TTS audio_play for %s", label)
			}
		}
	}
	waitForTTS("periodic patrol with genuine OOM/alert")

	// Positive guard 2: user-dispatched task MUST still speak even if wording looks like waiting.
	h.srv.trackDispatchedTask("disp-wait-ok", "蹲卡", "dispatch_app")
	h.srv.announceTaskCompletion("disp-wait-ok", "", "蹲卡", "NO_TOOL_CALL", "", "等待下一轮结果，先汇报一声。")
	waitForTTS("dispatched task")
}

func TestBackgroundSessionVoiceCooldownAndQueueCoalescing(t *testing.T) {
	h := newTestHarness(t, nil)

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all","ttsEnabled":true}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set config failed: err=%v resp=%v", err, rCfg)
	}
	rCfg.Body.Close()

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	waitTTS := func(label string) model.AudioPlayEvent {
		deadline := time.After(3 * time.Second)
		for {
			select {
			case ev := <-sseCh:
				if ev.Type == "audio_play" {
					var ap model.AudioPlayEvent
					_ = json.Unmarshal(ev.Data, &ap)
					if strings.HasPrefix(ap.URL, "/audio/tts-") {
						return ap
					}
				}
			case <-deadline:
				t.Fatalf("timed out waiting for TTS audio_play: %s", label)
			}
		}
	}

	// 1. Same convID within 90s cooldown: first normal Stop speaks, second downgrades to silent bubble.
	h.srv.announceTaskCompletion("cool-conv-1", "", "任务一", "NO_TOOL_CALL", "", "第一轮改动已经完成，单测全部通过。")
	first := waitTTS("first normal Stop")
	if !strings.Contains(first.Text, "第一轮改动") {
		t.Fatalf("unexpected first spoken report: %+v", first)
	}

	h.srv.announceTaskCompletion("cool-conv-1", "", "任务二", "NO_TOOL_CALL", "", "第二轮优化也完成了，界面已经更新。")
	quietDeadline := time.After(250 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("second normal Stop on same convID within cooldown MUST NOT speak: %s", string(ev.Data))
			}
		case <-quietDeadline:
			goto checkErrorBypass
		}
	}
checkErrorBypass:

	// 2. Error completion on the same convID bypasses session cooldown and still speaks.
	h.srv.announceTaskCompletion("cool-conv-1", "", "任务三", "ERROR", "build failed", "构建失败请检查。")
	errPlayed := waitTTS("error Stop bypassing cooldown")
	if !strings.Contains(errPlayed.Text, "构建失败") && !strings.Contains(errPlayed.Text, "翻车") {
		t.Fatalf("unexpected error spoken report: %+v", errPlayed)
	}

	// 3. Queue coalescing: while a voice turn is active, two enqueued reports for the same convID
	// collapse into a single latest report.
	_, activeGen := h.srv.beginVoiceTurn()
	h.srv.enqueueTaskReport(queuedTaskReport{
		agentName:          "Antigravity",
		fallbackReportText: "旧版本进度汇报",
		emotion:            model.EmotionHappy,
		source:             model.BubbleSource{ConversationID: "coalesce-1", ProjectName: "agy-pet"},
	})
	h.srv.enqueueTaskReport(queuedTaskReport{
		agentName:          "Antigravity",
		fallbackReportText: "最新终态汇报",
		emotion:            model.EmotionHappy,
		source:             model.BubbleSource{ConversationID: "coalesce-1", ProjectName: "agy-pet"},
	})

	h.srv.reportQueueMu.Lock()
	qLen := len(h.srv.reportQueue)
	h.srv.reportQueueMu.Unlock()
	if qLen != 1 {
		t.Fatalf("expected same-convID queued reports to coalesce into 1 item, got %d", qLen)
	}

	h.srv.finishVoiceTurn(activeGen)
	latest := waitTTS("coalesced latest report")
	if !strings.Contains(latest.Text, "最新终态汇报") {
		t.Fatalf("expected coalesced report to speak latest text, got %q", latest.Text)
	}

	postDeadline := time.After(450 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("expected no duplicate audio_play after coalesced report, got %s", string(ev.Data))
			}
		case <-postDeadline:
			return
		}
	}
}

func TestInteractDoesNotInterruptActiveVoiceTurnAndHoldsPlaybackWindow(t *testing.T) {
	h := newTestHarness(t, nil)
	wav := buildValidPCMWav(300 * time.Millisecond)
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL: "http://mock-interact-hold.local",
		HTTPClient: inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/health":
				_, _ = w.Write([]byte(`{"ok":true,"modelLoaded":true}`))
			case "/synthesize":
				w.Header().Set("Content-Type", "audio/wav")
				_, _ = w.Write(wav)
			case "/cancel":
				_, _ = w.Write([]byte(`{"ok":true}`))
			default:
				http.NotFound(w, r)
			}
		})),
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	if err := h.ttsMgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	resp1, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"poke"}`))
	if err != nil || resp1.StatusCode != http.StatusOK {
		t.Fatalf("first interact failed: err=%v resp=%v", err, resp1)
	}
	resp1.Body.Close()

	// Wait for first TTS audio_play and verify voice turn stays active during playback window.
	firstDeadline := time.After(2 * time.Second)
	gotFirst := false
	for !gotFirst {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if !strings.HasPrefix(ap.URL, "/audio/tts-") || !ap.Interrupt {
					t.Fatalf("expected first interact to emit interrupting /audio/tts-*, got %+v", ap)
				}
				gotFirst = true
			}
		case <-firstDeadline:
			t.Fatal("timed out waiting for first interact audio_play")
		}
	}
	if !h.srv.hasActiveVoiceTurn() {
		t.Fatal("expected handleInteract to hold active voice turn for wav playback duration")
	}

	// Second click during playback MUST NOT emit audio_stop or interrupt the first sentence.
	resp2, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"pet"}`))
	if err != nil || resp2.StatusCode != http.StatusOK {
		t.Fatalf("second interact failed: err=%v resp=%v", err, resp2)
	}
	resp2.Body.Close()

	gotSecond := false
	secondDeadline := time.After(1 * time.Second)
	for !gotSecond {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_stop" {
				t.Fatalf("second interact must NOT emit audio_stop while first speech plays: %s", string(ev.Data))
			}
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if ap.Interrupt {
					t.Fatalf("second interact during active voice turn must set Interrupt=false, got %+v", ap)
				}
				gotSecond = true
			}
		case <-secondDeadline:
			t.Fatal("timed out waiting for non-interrupting second interact audio_play")
		}
	}

	// After the 300ms + 150ms hold window expires, active voice turn must be released cleanly.
	releaseDeadline := time.Now().Add(1200 * time.Millisecond)
	for time.Now().Before(releaseDeadline) && h.srv.hasActiveVoiceTurn() {
		time.Sleep(15 * time.Millisecond)
	}
	if h.srv.hasActiveVoiceTurn() {
		t.Fatal("expected handleInteract to release active voice turn after playback window")
	}
}

func TestInteractUsesCachedFullTTSWhileSleeping(t *testing.T) {
	h := newTestHarness(t, nil)
	cfg := h.srv.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	voiceID := voices.ResolveVoiceID(cfg.VoiceID)
	spd := voiceSpeed(voiceID)
	em := p.EmotionForState(model.StateHappy)

	// Pre-populate cache for all pet lines of the current persona so whichever line PickLineForUser chooses hits L0/L1.
	wav := buildValidPCMWav(200 * time.Millisecond)
	for i := 0; i < 16; i++ {
		line := p.PickLineForUser("pet", cfg.UserNickname)
		_, spoken, providerID, key, ok := h.srv.resolveTTSSpokenAndKey(line, voiceID, em, spd)
		if !ok || spoken == "" || providerID == "" {
			t.Fatalf("expected valid TTS cache key for line %q", line)
		}
		h.srv.deps.AudioCache.PutTTS(key, wav)
	}

	// Ensure TTS engine is sleeping.
	if h.srv.deps.TTS.Status() != tts.StatusSleeping {
		h.srv.deps.TTS.Shutdown(context.Background())
	}

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	resp, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"pet","count":1}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("sleeping cached interact failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	deadline := time.After(2 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if !strings.HasPrefix(ap.URL, "/audio/tts-") {
					t.Fatalf("expected cached full TTS URL (/audio/tts-*) while sleeping, got %+v", ap)
				}
				if ap.Text != "" {
					t.Fatalf("expected empty AudioPlayEvent.Text to avoid duplicate bubble, got %+v", ap)
				}
				// Wait for playback hold window to release cleanly.
				rel := time.Now().Add(900 * time.Millisecond)
				for time.Now().Before(rel) && h.srv.hasActiveVoiceTurn() {
					time.Sleep(15 * time.Millisecond)
				}
				return
			}
		case <-deadline:
			t.Fatal("timed out waiting for cached TTS audio_play while sleeping")
		}
	}
}
