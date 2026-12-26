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
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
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

func TestBackgroundTaskReportDoesNotPreemptActiveOrRecentVoiceTurn(t *testing.T) {
	h := newTestHarness(t, nil)

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all"}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set taskReportMode=all failed: err=%v resp=%v", err, rCfg)
	}
	rCfg.Body.Close()

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// 1. Active voice turn in progress -> non-dispatched (wasDispatched=false) task_report MUST NOT cancel it.
	activeCtx, activeGen := h.srv.beginVoiceTurn()
	h.machine.SetState(model.StateSpeaking, "我正在回答主人刚才的问题呢", model.EmotionHappy, 5000, "chat", 0)

	h.srv.announceTaskCompletion("bg-conv-active", "", "后台任务", "NO_TOOL_CALL", "", "后台会话已经执行完毕。")

	if activeCtx.Err() != nil {
		t.Fatal("background non-dispatched task_report MUST NOT cancel an active voice turn")
	}
	if gotGen := h.srv.voiceGen.Load(); gotGen != activeGen {
		t.Fatalf("expected voiceGen to remain %d, got %d", activeGen, gotGen)
	}

	gotQuietBubble := false
	checkDeadline := time.After(200 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("background task_report during active voice turn must NOT emit audio_play: %s", string(ev.Data))
			}
			if ev.Type == "bubble" {
				var b model.Bubble
				_ = json.Unmarshal(ev.Data, &b)
				if b.Kind == "report" && strings.Contains(b.Text, "后台会话已经执行完毕") {
					gotQuietBubble = true
				}
			}
		case <-checkDeadline:
			goto afterActiveCheck
		}
	}
afterActiveCheck:
	if !gotQuietBubble {
		t.Fatal("expected quiet report bubble when background task_report skipped voice due to active voice turn")
	}

	// 2. Just-finished voice turn (within quiet cooldown) -> non-dispatched task_report also skips voice.
	h.srv.finishVoiceTurn(activeGen)
	genBeforeRecent := h.srv.voiceGen.Load()
	h.srv.announceTaskCompletion("bg-conv-recent", "", "后台任务2", "NO_TOOL_CALL", "", "第二个后台会话也结束了。")
	if h.srv.voiceGen.Load() != genBeforeRecent {
		t.Fatalf("background task_report during recent-voice cooldown must not start a new voiceGen (before=%d after=%d)", genBeforeRecent, h.srv.voiceGen.Load())
	}

	// 3. Dispatched task (wasDispatched=true) IS explicitly requested by user and still speaks!
	h.srv.trackDispatchedTask("dispatched-conv-1", "帮我跑单测", "dispatch_app")
	go h.srv.announceTaskCompletion("dispatched-conv-1", "", "帮我跑单测", "NO_TOOL_CALL", "", "派发任务全部执行通过。")

	dispDeadline := time.After(2 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") && strings.Contains(ap.Text, "派发任务全部执行通过") && ap.Gen > 0 {
					return
				}
			}
		case <-dispDeadline:
			t.Fatal("timed out waiting for dispatched task_report audio_play")
		}
	}
}

func TestSpeechGatingInMeetingAndFinishVoiceTurnNoLeak(t *testing.T) {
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

	// 1. In meeting -> handleInteract (jealous & poke) and handleVoiceSpeak MUST NOT emit audio_play.
	h.machine.UpdateSystemSnapshot(model.SystemSnapshot{InMeeting: true})

	for _, action := range []string{"jealous", "poke"} {
		body := fmt.Sprintf(`{"action":%q,"appName":"Cursor"}`, action)
		resp, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(body))
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("interact %s failed: err=%v resp=%v", action, err, resp)
		}
		resp.Body.Close()
	}

	respSpeakMtg, err := h.client.Post(h.baseURL+"/api/voice/speak", "application/json", strings.NewReader(`{"text":"登场啦！"}`))
	if err != nil || respSpeakMtg.StatusCode != http.StatusOK {
		t.Fatalf("voice/speak in meeting failed: err=%v resp=%v", err, respSpeakMtg)
	}
	var speakMtgOut map[string]any
	_ = json.NewDecoder(respSpeakMtg.Body).Decode(&speakMtgOut)
	respSpeakMtg.Body.Close()
	if muted, _ := speakMtgOut["muted"].(bool); !muted || speakMtgOut["reason"] != "in_meeting" {
		t.Fatalf("expected voice/speak muted with reason=in_meeting, got %+v", speakMtgOut)
	}

	mtgDeadline := time.After(250 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("meeting mode must suppress all audio_play, got %s", string(ev.Data))
			}
		case <-mtgDeadline:
			goto leaveMeeting
		}
	}

leaveMeeting:
	h.machine.UpdateSystemSnapshot(model.SystemSnapshot{InMeeting: false})

	// 2. handleVoiceSpeak, handleVoiceAudition, and handleInteract MUST finishVoiceTurn (no voiceCancel leak)
	//    and populate AudioPlayEvent.Gen > 0.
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

	// 2. Start turn 3, then cancel via cancelVoiceTurnForGen -> MUST also send target:"tts" only.
	_, gen3 := h.srv.beginVoiceTurn()
	_, wasActive, stale := h.srv.cancelVoiceTurnForGen(gen3)
	if !wasActive || stale {
		t.Fatalf("expected active non-stale cancel, got wasActive=%v stale=%v", wasActive, stale)
	}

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
			engineResp: `{"ok":true,"text":"","rawText":"","filtered":true,"filterReason":"speaker_mismatch","engine":"speaker_gate"}`,
			wantReason: "speaker_mismatch",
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
