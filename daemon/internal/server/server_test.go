package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"mime/multipart"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/approval"
	"github.com/pengzuhao/agy-pet/daemon/internal/audio"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func inMemClient(h http.Handler) *http.Client {
	return &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			resp := rec.Result()
			if resp.Body == nil {
				resp.Body = io.NopCloser(strings.NewReader(""))
			}
			return resp, nil
		}),
	}
}

func inMemAuthClient(h http.Handler, token string) *http.Client {
	return &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			clone := req.Clone(req.Context())
			if token != "" && clone.Header.Get("Authorization") == "" && clone.Header.Get(AuthTokenHeader) == "" {
				clone.Header.Set("Authorization", "Bearer "+token)
			}
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, clone)
			resp := rec.Result()
			if resp.Body == nil {
				resp.Body = io.NopCloser(strings.NewReader(""))
			}
			return resp, nil
		}),
	}
}

type stubCompanion struct {
	convID      string
	chunks      []string
	delay       time.Duration
	summaryFn   func(ctx context.Context, prompt string) (string, error)
	closedCount atomic.Int32
}

func (s *stubCompanion) SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	if strings.Contains(prompt, agy.TaskReportSummaryMarker) && s.summaryFn != nil {
		res, err := s.summaryFn(ctx, prompt)
		if err != nil {
			return s.convID, err
		}
		if res != "" {
			onDelta(res)
		}
		return s.convID, nil
	}
	for _, c := range s.chunks {
		if s.delay > 0 {
			select {
			case <-time.After(s.delay):
			case <-ctx.Done():
				return s.convID, ctx.Err()
			}
		}
		if ctx.Err() != nil {
			return s.convID, ctx.Err()
		}
		onDelta(c)
	}
	return s.convID, nil
}

func (s *stubCompanion) Close() {
	s.closedCount.Add(1)
}

type testHarness struct {
	srv        *Server
	handler    http.Handler
	client     *http.Client
	baseURL    string
	hub        *sse.Hub
	machine    *state.Machine
	companion  *agy.CompanionBrain
	dispatcher *agy.Dispatcher
	ttsMgr     *tts.Manager
	repoRoot   string
}

func newTestHarness(t *testing.T, compBackend agy.CompanionBackend) *testHarness {
	t.Helper()
	t.Setenv("AGY_PET_TTS_CACHE_DIR", t.TempDir())
	t.Setenv("AGY_PET_DATA_DIR", t.TempDir())
	repoRoot := t.TempDir()

	// Create sample packs and v2 semantic cue WAVs
	packSprites := filepath.Join(repoRoot, "packs", "gemini-chan", "sprites")
	if err := os.MkdirAll(packSprites, 0o755); err != nil {
		t.Fatal(err)
	}
	manifest := `{"id":"gemini-chan","name":"Gemini 猫娘","selfName":"Gemini 娘","archetype":"moe","recommendedPersonaId":"tsundere_cat","recommendedVoiceId":"neko_sweet","author":"agy-pet","defaultScale":1.0,"baseSize":{"width":180,"height":180},"anchor":{"bubbleOffsetY":-12},"states":{"idle":{"asset":"sprites/idle.png","type":"image","motion":"breathe"}}}`
	_ = os.WriteFile(filepath.Join(repoRoot, "packs", "gemini-chan", "pack.json"), []byte(manifest), 0o644)
	_ = os.WriteFile(filepath.Join(packSprites, "idle.png"), []byte("PNG-BYTES"), 0o644)

	dafeiyuSprites := filepath.Join(repoRoot, "packs", "dafeiyu", "sprites")
	_ = os.MkdirAll(dafeiyuSprites, 0o755)
	dafeiyuManifest := `{"id":"dafeiyu","name":"大肥鱼","selfName":"大肥鱼","characterBio":"抱着电饭煲的大肥鱼","archetype":"moe","recommendedPersonaId":"genki_helper","recommendedVoiceId":"mochi_moe","author":"agy-pet","states":{"idle":"sprites/idle.png"}}`
	_ = os.WriteFile(filepath.Join(repoRoot, "packs", "dafeiyu", "pack.json"), []byte(dafeiyuManifest), 0o644)
	_ = os.WriteFile(filepath.Join(dafeiyuSprites, "idle.png"), []byte("PNG-DFY"), 0o644)

	gptSprites := filepath.Join(repoRoot, "packs", "gpt-dragon", "sprites")
	_ = os.MkdirAll(gptSprites, 0o755)
	gptManifest := `{"id":"gpt-dragon","name":"G 姐","selfName":"G 姐","characterBio":"清冷龙族学姐","archetype":"ojou","recommendedPersonaId":"kuudere_senpai","recommendedVoiceId":"cool_queen","author":"agy-pet","states":{"idle":"sprites/idle.png"}}`
	_ = os.WriteFile(filepath.Join(repoRoot, "packs", "gpt-dragon", "pack.json"), []byte(gptManifest), 0o644)
	_ = os.WriteFile(filepath.Join(gptSprites, "idle.png"), []byte("PNG-GPT"), 0o644)

	_ = os.WriteFile(filepath.Join(repoRoot, "secret.txt"), []byte("TOP-SECRET"), 0o644)

	cuesDir := filepath.Join(repoRoot, "voice-engine", "cues")
	_ = os.MkdirAll(cuesDir, 0o755)
	_ = os.WriteFile(filepath.Join(cuesDir, "meow.wav"), []byte("RIFF-MEOW"), 0o644)
	_ = os.WriteFile(filepath.Join(cuesDir, "hiss.wav"), []byte("RIFF-HISS"), 0o644)
	_ = os.WriteFile(filepath.Join(cuesDir, "alert.wav"), []byte("RIFF-ALERT"), 0o644)
	_ = os.MkdirAll(filepath.Join(cuesDir, "mochi_moe"), 0o755)
	_ = os.WriteFile(filepath.Join(cuesDir, "mochi_moe", "pet_1.wav"), []byte("RIFF-MOCHI-PET-1"), 0o644)
	_ = os.WriteFile(filepath.Join(cuesDir, "mochi_moe", "pet_2.wav"), []byte("RIFF-MOCHI-PET-2"), 0o644)
	_ = os.MkdirAll(filepath.Join(cuesDir, "lazy_oneesan"), 0o755)
	_ = os.WriteFile(filepath.Join(cuesDir, "lazy_oneesan", "pet.wav"), []byte("RIFF-ONEESAN-PET"), 0o644)

	// Mock TTS client (in-memory, zero TCP sockets)
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true,"backend":"mock","modelLoaded":true}`))
		case "/synthesize":
			w.Header().Set("Content-Type", "audio/wav")
			_, _ = w.Write([]byte("RIFF-SYNTH-WAV"))
		case "/stt/warmup":
			_, _ = w.Write([]byte(`{"ok":true,"backend":"qwen3_asr","modelLoaded":true}`))
		case "/stt/transcribe":
			var req struct {
				AudioBase64 string   `json:"audioBase64"`
				Backend     string   `json:"backend"`
				Hotwords    []string `json:"hotwords"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"ok":          true,
				"text":        "帮我检查 K8s 里 agy-petd 的 Pod 日志",
				"backend":     req.Backend,
				"durationSec": 2.4,
				"latencyMs":   210,
				"language":    "Chinese",
			})
		case "/shutdown":
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))

	// Mock Antigravity LS client (in-memory)
	lsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/product.v1.ConversationService/CreateConversation" &&
			r.Header.Get("Connect-Protocol-Version") == "1" &&
			r.Header.Get("x-antigravity-csrf-token") == "csrf-live-token" {
			_, _ = w.Write([]byte(`{"conversation":{"id":"app-conv-777"}}`))
			return
		}
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	}))

	cfgStore, err := config.NewStore(filepath.Join(t.TempDir(), "config.json"))
	if err != nil {
		t.Fatal(err)
	}
	hub := sse.NewHub()
	machine := state.NewMachine(cfgStore, hub, state.Options{
		IdleFallbackDelay: time.Hour,
		SleepAfterIdle:    time.Hour,
	})
	ttsMgr := tts.NewManager(tts.Options{
		BaseURL:      "http://mock-tts.local",
		RepoRoot:     repoRoot,
		CfgStore:     cfgStore,
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})
	dispatcher := agy.NewDispatcher("agy", lsClient)
	if compBackend == nil {
		compBackend = &stubCompanion{
			convID: "companion-own-id",
			chunks: []string{"哼，才不是特意陪你的呢！", "不过写代码加油喵~"},
			summaryFn: func(_ context.Context, prompt string) (string, error) {
				_, after, ok := strings.Cut(prompt, "任务最后生成的回复原文：\n")
				if !ok {
					return "任务搞定啦！", nil
				}
				raw, _, _ := strings.Cut(after, "\n\n[输出硬性要求]")
				return strings.TrimSpace(raw), nil
			},
		}
	}
	companion := agy.NewCompanionBrainWithBackend(compBackend)
	quota := agy.NewQuotaFetcher("agy")
	quota.SetRunner(func(ctx context.Context) ([]byte, error) {
		return []byte(`{"windows":[{"label":"5h 窗口","remainingPercent":88,"resetAt":"23:00"}]}`), nil
	})

	audioCache := audio.NewCache(32, repoRoot)
	s := New(Dependencies{
		ConfigStore: cfgStore,
		Hub:         hub,
		Machine:     machine,
		Approvals:   approval.NewManager(),
		AudioCache:  audioCache,
		PackLoader:  packs.NewLoader(repoRoot),
		TTS:         ttsMgr,
		Dispatcher:  dispatcher,
		Companion:   companion,
		Quota:       quota,
	})
	handler := s.Handler()

	t.Cleanup(func() {
		s.Close()
		audioCache.SetDiskCache("", 0)
		companion.Close()
		ttsMgr.Close()
		machine.Close()
		hub.Close()
	})

	return &testHarness{
		srv:        s,
		handler:    handler,
		client:     inMemAuthClient(handler, s.AuthToken()),
		baseURL:    "http://127.0.0.1:17388",
		hub:        hub,
		machine:    machine,
		companion:  companion,
		dispatcher: dispatcher,
		ttsMgr:     ttsMgr,
		repoRoot:   repoRoot,
	}
}

func (h *testHarness) depsDispatcherReplaceForTest(t *testing.T, lsClient *http.Client) {
	t.Helper()
	d := agy.NewDispatcher("agy", lsClient)
	d.UpdateLSContext("127.0.0.1:42100", "csrf-live-token", "proj-9")
	h.srv.deps.Dispatcher = d
	h.dispatcher = d
}

func createTestTranscriptUnderHome(t *testing.T, convID string, data []byte) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	dir := filepath.Join(home, ".gemini", "antigravity", "brain", convID, ".system_generated", "logs")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(dir, "transcript.jsonl")
	if err := os.WriteFile(p, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestCoreEndpointsPacksAudioConfigQuota(t *testing.T) {
	h := newTestHarness(t, nil)

	// GET /api/health
	resp, err := h.client.Get(h.baseURL + "/api/health")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("health failed: err=%v resp=%v", err, resp)
	}
	var health model.HealthResponse
	_ = json.NewDecoder(resp.Body).Decode(&health)
	resp.Body.Close()
	if !health.OK || health.Version != model.Version {
		t.Fatalf("unexpected health: %+v", health)
	}

	// GET /api/personas & /api/voices & /api/packs & /api/state
	for _, ep := range []string{"/api/state", "/api/personas", "/api/voices", "/api/packs"} {
		r, err := h.client.Get(h.baseURL + ep)
		if err != nil || r.StatusCode != 200 {
			t.Fatalf("%s failed: %v", ep, err)
		}
		r.Body.Close()
	}

	// GET /packs/gemini-chan/sprites/idle.png (valid) vs traversal (blocked)
	r, err := h.client.Get(h.baseURL + "/packs/gemini-chan/sprites/idle.png")
	if err != nil || r.StatusCode != 200 {
		t.Fatalf("pack asset failed: %v", err)
	}
	r.Body.Close()

	rBad, err := h.client.Get(h.baseURL + "/packs/gemini-chan/%2e%2e/%2e%2e/secret.txt")
	if err != nil {
		t.Fatal(err)
	}
	rBad.Body.Close()
	if rBad.StatusCode != http.StatusForbidden && rBad.StatusCode != http.StatusNotFound {
		t.Fatalf("expected traversal blocked, got %d", rBad.StatusCode)
	}

	// GET /audio/meow.wav cue
	rCue, err := h.client.Get(h.baseURL + "/audio/meow.wav")
	if err != nil || rCue.StatusCode != 200 {
		t.Fatalf("cue audio failed: %v", err)
	}
	rCue.Body.Close()

	// POST /api/config partial merge
	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"scale":1.35,"personaId":"kuudere_senpai"}`))
	if err != nil || rCfg.StatusCode != 200 {
		t.Fatalf("post config failed: %v", err)
	}
	var cfg model.Config
	_ = json.NewDecoder(rCfg.Body).Decode(&cfg)
	rCfg.Body.Close()
	if cfg.Scale != 1.35 || cfg.PersonaID != "kuudere_senpai" || cfg.VoiceID != "neko_sweet" {
		t.Fatalf("unexpected merged config: %+v", cfg)
	}

	// POST /api/voice/audition
	rAud, err := h.client.Post(h.baseURL+"/api/voice/audition", "application/json",
		strings.NewReader(`{"voiceId":"neko_sweet","emotion":"tsundere","text":"哼，测试试听喵~"}`))
	if err != nil || rAud.StatusCode != 200 {
		t.Fatalf("audition failed: %v", err)
	}
	var audResp map[string]any
	_ = json.NewDecoder(rAud.Body).Decode(&audResp)
	rAud.Body.Close()
	if audResp["ok"] != true || audResp["degraded"] != false {
		t.Fatalf("unexpected audition response: %+v", audResp)
	}

	// POST /api/quota/refresh
	rQ, err := h.client.Post(h.baseURL+"/api/quota/refresh", "application/json", nil)
	if err != nil || rQ.StatusCode != 200 {
		t.Fatalf("quota refresh failed: %v", err)
	}
	var q model.QuotaInfo
	_ = json.NewDecoder(rQ.Body).Decode(&q)
	rQ.Body.Close()
	if q.Summary != "充足" || len(q.Items) != 1 || q.Items[0].Percent != 88 {
		t.Fatalf("unexpected quota: %+v", q)
	}
}

func TestHooksAntiSelfLoopAndPreToolUseApprovalAndLSDispatch(t *testing.T) {
	h := newTestHarness(t, nil)
	h.companion.RegisterOwnConversation("companion-own-id")

	// 1) Companion's own hook must be filtered and NOT change state
	reqSelf, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/hooks/SessionStart",
		strings.NewReader(`{"conversationId":"companion-own-id","transcriptPath":"/tmp/antigravity-cli/t.jsonl"}`))
	respSelf, err := h.client.Do(reqSelf)
	if err != nil || respSelf.StatusCode != 200 {
		t.Fatalf("self hook failed: %v", err)
	}
	respSelf.Body.Close()
	if snap := h.machine.Snapshot(); snap.State != model.StateIdle || len(snap.ActiveSessions) != 0 {
		t.Fatalf("companion hook leaked into state: %+v", snap)
	}

	// 1.5) By default (approvalEnabled=false), PreToolUse MUST NOT nag/suspend even on high-risk commands
	preToolBody := `{
		"conversationId":"user-conv-1",
		"transcriptPath":"/tmp/antigravity/t.jsonl",
		"toolCall":{"id":"t1","name":"run_command","args":{"CommandLine":"git push origin main","BypassSandbox":false}}
	}`
	reqQuiet, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/hooks/PreToolUse", strings.NewReader(preToolBody))
	reqQuiet.Header.Set("X-AGY-LS-Address", "127.0.0.1:42100")
	reqQuiet.Header.Set("X-AGY-CSRF-Token", "csrf-live-token")
	reqQuiet.Header.Set("X-AGY-Project-Id", "proj-9")
	respQuiet, err := h.client.Do(reqQuiet)
	if err != nil || respQuiet.StatusCode != 200 {
		t.Fatalf("default quiet PreToolUse failed: %v", err)
	}
	var quietOut map[string]any
	_ = json.NewDecoder(respQuiet.Body).Decode(&quietOut)
	respQuiet.Body.Close()
	if quietOut["decision"] != "allow" {
		t.Fatalf("expected immediate allow when approvalEnabled=false, got %+v", quietOut)
	}

	// Enable approvalEnabled=true via POST /api/config to verify opt-in high-risk PreToolUse suspension still works
	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"approvalEnabled":true}`))
	if err != nil || rCfg.StatusCode != 200 {
		t.Fatalf("enable approvalEnabled failed: %v", err)
	}
	rCfg.Body.Close()

	// 2) Real AGY hook captures LS headers in memory and triggers high-risk PreToolUse suspension
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	hookDone := make(chan map[string]any, 1)
	go func() {
		req, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/hooks/PreToolUse", strings.NewReader(preToolBody))
		req.Header.Set("X-AGY-LS-Address", "127.0.0.1:42100")
		req.Header.Set("X-AGY-CSRF-Token", "csrf-live-token")
		req.Header.Set("X-AGY-Project-Id", "proj-9")
		resp, err := h.client.Do(req)
		if err != nil {
			hookDone <- map[string]any{"err": err.Error()}
			return
		}
		defer resp.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		hookDone <- out
	}()

	// Wait for SSE approval_request event
	var apr model.ApprovalRequest
	deadline := time.After(2 * time.Second)
	for apr.RequestID == "" {
		select {
		case ev := <-sseCh:
			if ev.Type == "approval_request" {
				_ = json.Unmarshal(ev.Data, &apr)
			}
		case <-deadline:
			t.Fatal("timed out waiting for approval_request SSE event")
		}
	}
	if apr.ToolName != "run_command" || apr.Command != "git push origin main" {
		t.Fatalf("unexpected approval request: %+v", apr)
	}

	// Resolve approval with allow
	rDec, err := h.client.Post(h.baseURL+"/api/approval/"+apr.RequestID, "application/json", strings.NewReader(`{"decision":"allow"}`))
	if err != nil || rDec.StatusCode != 200 {
		t.Fatalf("approval resolve failed: %v", err)
	}
	rDec.Body.Close()

	out := <-hookDone
	if out["decision"] != "allow" {
		t.Fatalf("expected hook decision allow, got %+v", out)
	}

	// 3) Because LS headers were captured during the hook, voice dispatch goes straight to app_sidebar!
	rDisp, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json",
		strings.NewReader(`{"text":"帮我补个单测","mode":"dispatch","target":"app_sidebar"}`))
	if err != nil || rDisp.StatusCode != 200 {
		t.Fatalf("voice dispatch failed: %v", err)
	}
	var vResp voiceInputResponse
	_ = json.NewDecoder(rDisp.Body).Decode(&vResp)
	rDisp.Body.Close()
	if !vResp.OK || vResp.Route != "dispatch_app" || vResp.ConversationID != "app-conv-777" {
		t.Fatalf("expected dispatch_app with app-conv-777, got %+v", vResp)
	}
}

func TestVoiceStreamingTTSAndBargeIn(t *testing.T) {
	slowComp := &stubCompanion{
		convID: "comp-stream-1",
		chunks: []string{"第一句测试语音合成！", "第二句应该会被打断掉！"},
		delay:  80 * time.Millisecond,
	}
	h := newTestHarness(t, slowComp)

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	rIn, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json",
		strings.NewReader(`{"text":"你好呀","mode":"auto","target":"app_sidebar"}`))
	if err != nil || rIn.StatusCode != 200 {
		t.Fatalf("voice input failed: %v", err)
	}
	rIn.Body.Close()

	// Wait for first audio_play event
	gotAudioPlay := false
	deadline := time.After(2 * time.Second)
	for !gotAudioPlay {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") {
					gotAudioPlay = true
					// Verify cached WAV is downloadable
					wavResp, err := h.client.Get(h.baseURL + ap.URL)
					if err != nil || wavResp.StatusCode != 200 {
						t.Fatalf("synthesized audio fetch failed: %v", err)
					}
					wavResp.Body.Close()
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for audio_play SSE")
		}
	}

	// Trigger barge-in and expect audio_stop SSE immediately
	rBarge, err := h.client.Post(h.baseURL+"/api/voice/barge-in", "application/json", nil)
	if err != nil || rBarge.StatusCode != 200 {
		t.Fatalf("barge-in failed: %v", err)
	}
	rBarge.Body.Close()

	gotStop := false
	stopDeadline := time.After(1 * time.Second)
	for !gotStop {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_stop" {
				var st model.AudioStopEvent
				_ = json.Unmarshal(ev.Data, &st)
				if st.Reason == "barge_in" {
					gotStop = true
				}
			}
		case <-stopDeadline:
			t.Fatal("timed out waiting for audio_stop SSE")
		}
	}
}

func TestDispatchedTaskCompletionReportingViaStopHook(t *testing.T) {
	h := newTestHarness(t, nil)
	h.dispatcher.UpdateLSContext("127.0.0.1:42100", "csrf-live-token", "proj-9")
	h.srv.watchPollInterval = 10 * time.Second // keep polling passive while testing Stop hook

	// Dispatch task -> app_conv_777
	rDisp, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json",
		strings.NewReader(`{"text":"帮我排查 17388 端口状态","mode":"dispatch","target":"app_sidebar"}`))
	if err != nil || rDisp.StatusCode != 200 {
		t.Fatalf("voice dispatch failed: %v", err)
	}
	var vResp voiceInputResponse
	_ = json.NewDecoder(rDisp.Body).Decode(&vResp)
	rDisp.Body.Close()
	if vResp.ConversationID != "app-conv-777" {
		t.Fatalf("unexpected convID: %+v", vResp)
	}

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Drain the async dispatch ack audio_play before testing Stop hooks.
	ackDeadline := time.After(1 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				goto drainedAck
			}
		case <-ackDeadline:
			t.Fatal("timed out waiting for dispatch ack audio_play")
		}
	}
drainedAck:

	// Create transcript with final PLANNER_RESPONSE inside ~/.gemini/
	replyLine, _ := json.Marshal(map[string]any{
		"step_index": 2,
		"type":       "PLANNER_RESPONSE",
		"content":    "已经排查完毕，17388 端口健康检查返回 200 OK。",
	})
	transcriptPath := createTestTranscriptUnderHome(t, "app-conv-777", append([]byte(`{"step_index":0,"type":"USER_INPUT","content":"帮我排查"}`+"\n"), replyLine...))

	// 1) ContinuationActive=true Stop hook must NOT trigger completion announcement yet.
	contBody, _ := json.Marshal(map[string]any{
		"conversationId":     "app-conv-777",
		"transcriptPath":     transcriptPath,
		"continuationActive": true,
	})
	rCont, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json", strings.NewReader(string(contBody)))
	if err != nil || rCont.StatusCode != 200 {
		t.Fatalf("Stop continuation hook failed: %v", err)
	}
	rCont.Body.Close()

	select {
	case <-time.After(120 * time.Millisecond):
	case ev := <-sseCh:
		if ev.Type == "audio_play" {
			t.Fatalf("unexpected audio_play during continuationActive=true: %s", string(ev.Data))
		}
	}

	// 2) Final Stop hook triggers active voice + text completion report.
	stopBody, _ := json.Marshal(map[string]any{
		"conversationId":    "app-conv-777",
		"transcriptPath":    transcriptPath,
		"terminationReason": "NO_TOOL_CALL",
	})
	rStop, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json", strings.NewReader(string(stopBody)))
	if err != nil || rStop.StatusCode != 200 {
		t.Fatalf("Stop hook failed: %v", err)
	}
	rStop.Body.Close()

	var gotBubbleText string
	var gotAudioText string
	deadline := time.After(2 * time.Second)
	for gotBubbleText == "" || gotAudioText == "" {
		select {
		case ev := <-sseCh:
			switch ev.Type {
			case "bubble":
				var b model.Bubble
				_ = json.Unmarshal(ev.Data, &b)
				if strings.Contains(b.Text, "17388 端口健康检查返回 200 OK") {
					gotBubbleText = b.Text
				}
			case "audio_play":
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") && strings.Contains(ap.Text, "17388 端口健康检查返回 200 OK") {
					gotAudioText = ap.Text
				}
			}
		case <-deadline:
			t.Fatalf("timed out waiting for completion report (bubble=%q, audio=%q)", gotBubbleText, gotAudioText)
		}
	}

	if snap := h.machine.Snapshot(); len(snap.ActiveSessions) != 0 {
		t.Fatalf("expected active sessions cleared after Stop, got %+v", snap.ActiveSessions)
	}
}

func TestDispatchedTaskErrorReporting(t *testing.T) {
	h := newTestHarness(t, nil)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Track a dispatched app task and simulate Stop hook completion with error.
	h.srv.trackDispatchedTask("app-err-conv-99", "跑一下单元测试", "dispatch_app")
	if snap := h.machine.Snapshot(); len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ConversationID != "app-err-conv-99" {
		t.Fatalf("expected tracked session app-err-conv-99, got %+v", snap.ActiveSessions)
	}

	stopBody, _ := json.Marshal(map[string]any{
		"conversationId":    "app-err-conv-99",
		"terminationReason": "ERROR",
		"error":             "go test failed: exit status 1",
	})
	resp, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json", strings.NewReader(string(stopBody)))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("Stop hook failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	var gotErrAudio string
	var sawSpeaking bool
	var gotTurnDone bool
	deadline := time.After(2 * time.Second)
	for gotErrAudio == "" || !gotTurnDone {
		select {
		case ev := <-sseCh:
			switch ev.Type {
			case "state":
				var snap model.StateSnapshot
				_ = json.Unmarshal(ev.Data, &snap)
				if snap.State == model.StateSpeaking {
					sawSpeaking = true
				}
			case "audio_play":
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.Contains(ap.Text, "go test failed") {
					gotErrAudio = ap.Text
				}
			case "voice_turn_done":
				gotTurnDone = true
			}
		case <-deadline:
			t.Fatalf("timed out waiting for error report (audio=%q speaking=%v done=%v)", gotErrAudio, sawSpeaking, gotTurnDone)
		}
	}
	if !sawSpeaking {
		t.Fatal("expected announceTaskCompletion to transition to StateSpeaking before broadcasting audio")
	}
	if snap := h.machine.Snapshot(); snap.State != model.StateError || len(snap.ActiveSessions) != 0 {
		t.Fatalf("expected final StateError and no active sessions, got state=%s sessions=%+v", snap.State, snap.ActiveSessions)
	}
}

func TestWatchDispatchedAppTaskWaitsForRunningAndStopGrace(t *testing.T) {
	var lsCalls atomic.Int32
	lsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/product.v1.ConversationService/GetConversation":
			n := lsCalls.Add(1)
			// 1st poll: premature RUN_STATE_IDLE (must NOT report!)
			// 2nd poll: RUN_STATE_RUNNING
			// 3rd poll: RUN_STATE_IDLE with summary
			if n == 1 {
				_, _ = w.Write([]byte(`{"conversation":{"id":"watch-conv-1","state":{"runState":"RUN_STATE_IDLE"}}}`))
			} else if n == 2 {
				_, _ = w.Write([]byte(`{"conversation":{"id":"watch-conv-1","state":{"runState":"RUN_STATE_RUNNING"}}}`))
			} else {
				_, _ = w.Write([]byte(`{"conversation":{"id":"watch-conv-1","state":{"runState":"RUN_STATE_IDLE","summary":"已完成所有代码重构并验证通过。"}}}`))
			}
		default:
			http.NotFound(w, r)
		}
	}))

	h := newTestHarness(t, nil)
	h.depsDispatcherReplaceForTest(t, lsClient)
	h.srv.watchPollInterval = 20 * time.Millisecond
	h.srv.watchStopGrace = 20 * time.Millisecond

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	h.srv.trackDispatchedTask("watch-conv-1", "重构代码", "dispatch_app")

	var gotReport string
	deadline := time.After(2 * time.Second)
	for gotReport == "" {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.Contains(ap.Text, "已完成所有代码重构并验证通过") {
					gotReport = ap.Text
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for watcher completion report")
		}
	}
	if lsCalls.Load() < 3 {
		t.Fatalf("expected at least 3 GetConversation polls (ignoring premature idle), got %d", lsCalls.Load())
	}
}

func TestInteractMatchesSelectedVoiceCueAndNoDoubleBubble(t *testing.T) {
	h := newTestHarness(t, nil)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Switch voice using legacy alias healing_loli -> transparently normalized to mochi_moe!
	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"voiceId":"healing_loli"}`))
	if err != nil || rCfg.StatusCode != 200 {
		t.Fatalf("set healing_loli failed: %v", err)
	}
	var updatedCfg model.Config
	_ = json.NewDecoder(rCfg.Body).Decode(&updatedCfg)
	rCfg.Body.Close()
	if updatedCfg.VoiceID != "mochi_moe" {
		t.Fatalf("expected healing_loli normalized to mochi_moe, got %q", updatedCfg.VoiceID)
	}

	rInt, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"pet","count":1}`))
	if err != nil || rInt.StatusCode != 200 {
		t.Fatalf("interact failed: %v", err)
	}
	rInt.Body.Close()

	expectAudioPrefix := func(wantPrefix, wantBodyPrefix string) {
		t.Helper()
		deadline := time.After(2 * time.Second)
		for {
			select {
			case ev := <-sseCh:
				if ev.Type == "audio_play" {
					var ap model.AudioPlayEvent
					_ = json.Unmarshal(ev.Data, &ap)
					if ap.Text != "" {
						t.Fatalf("expected empty AudioPlayEvent.Text on interact to prevent double bubble, got %q", ap.Text)
					}
					if !strings.HasPrefix(ap.URL, wantPrefix) {
						t.Fatalf("expected audio URL prefix %q, got %q", wantPrefix, ap.URL)
					}
					resp, err := h.client.Get(h.baseURL + ap.URL)
					if err != nil || resp.StatusCode != 200 {
						t.Fatalf("fetch %s failed: %v", ap.URL, err)
					}
					body, _ := io.ReadAll(resp.Body)
					resp.Body.Close()
					if !strings.HasPrefix(string(body), wantBodyPrefix) {
						t.Fatalf("expected body prefix %q, got %q", wantBodyPrefix, string(body))
					}
					return
				}
			case <-deadline:
				t.Fatalf("timed out waiting for audio_play %s", wantPrefix)
			}
		}
	}

	expectAudioPrefix("/audio/cue-mochi_moe--pet_", "RIFF-MOCHI-PET-")

	// Once background warmup marks TTS ready, clicking speaks the full bubble sentence via TTS (still empty Text -> no double bubble)!
	_ = h.srv.deps.TTS.Warmup(context.Background())
	rIntWarm, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"pet","count":1}`))
	if err != nil || rIntWarm.StatusCode != 200 {
		t.Fatalf("warm interact failed: %v", err)
	}
	rIntWarm.Body.Close()
	expectAudioPrefix("/audio/tts-", "RIFF-SYNTH-WAV")

	// When TTS is sleeping/unloaded, switching voice to lazy_oneesan falls back to lazy_oneesan's matching cue immediately.
	h.srv.deps.TTS.Shutdown(context.Background())
	rCfg2, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"voiceId":"lazy_oneesan"}`))
	if err != nil || rCfg2.StatusCode != 200 {
		t.Fatalf("set lazy_oneesan failed: %v", err)
	}
	rCfg2.Body.Close()

	rInt2, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"pet","count":1}`))
	if err != nil || rInt2.StatusCode != 200 {
		t.Fatalf("interact 2 failed: %v", err)
	}
	rInt2.Body.Close()

	expectAudioPrefix("/audio/cue-lazy_oneesan--pet.wav", "RIFF-ONEESAN-PET")
}

func TestShowcaseEndpointsFullCycleAndStop(t *testing.T) {
	h := newTestHarness(t, nil)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// 1) Start showcase via HTTP API with fast stepMs for deterministic verification.
	resp, err := h.client.Post(h.baseURL+"/api/showcase/start", "application/json", strings.NewReader(`{"stepMs":50}`))
	if err != nil {
		t.Fatalf("POST /api/showcase/start failed: %v", err)
	}
	var startRes state.ShowcaseResult
	if err := json.NewDecoder(resp.Body).Decode(&startRes); err != nil {
		resp.Body.Close()
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != 200 || !startRes.OK || !startRes.ShowcaseActive || startRes.TotalSteps != len(model.CanonicalPetStates) {
		t.Fatalf("unexpected start showcase response: status=%d res=%+v", resp.StatusCode, startRes)
	}

	var visited []model.PetState
	done := false
	deadline := time.After(3 * time.Second)
	for !done {
		select {
		case ev := <-sseCh:
			if ev.Type != "state" {
				continue
			}
			var snap model.StateSnapshot
			if err := json.Unmarshal(ev.Data, &snap); err != nil {
				t.Fatal(err)
			}
			if snap.ShowcaseActive {
				if len(visited) == 0 || visited[len(visited)-1] != snap.State {
					visited = append(visited, snap.State)
				}
			} else if len(visited) == len(model.CanonicalPetStates) {
				if snap.State != model.StateIdle {
					t.Fatalf("expected idle after showcase, got %s", snap.State)
				}
				done = true
			}
		case <-deadline:
			t.Fatalf("timed out waiting for full showcase SSE sequence; visited=%v", visited)
		}
	}

	for i, want := range model.CanonicalPetStates {
		if i >= len(visited) || visited[i] != want {
			t.Fatalf("step %d: expected %s, got visited=%v", i, want, visited)
		}
	}

	// 2) Start again and verify POST /api/showcase/stop halts cleanly.
	r2, err := h.client.Post(h.baseURL+"/api/showcase/start", "application/json", strings.NewReader(`{"stepMs":2000}`))
	if err != nil {
		t.Fatal(err)
	}
	r2.Body.Close()
	if !h.machine.IsShowcaseActive() {
		t.Fatal("expected showcase active before stop")
	}

	rStop, err := h.client.Post(h.baseURL+"/api/showcase/stop", "application/json", strings.NewReader(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	var stopBody map[string]any
	_ = json.NewDecoder(rStop.Body).Decode(&stopBody)
	rStop.Body.Close()
	if stopBody["stopped"] != true || stopBody["showcaseActive"] != false {
		t.Fatalf("unexpected stop response: %+v", stopBody)
	}
}

func TestVoiceInputTriggersShowcaseFastPathAndCompanionTag(t *testing.T) {
	// Case A: Explicit conversational request triggers showcase fast-path + voice stop intent.
	h := newTestHarness(t, nil)
	r1, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"帮我演示一下所有表情和动作","mode":"auto"}`))
	if err != nil {
		t.Fatal(err)
	}
	var v1 voiceInputResponse
	_ = json.NewDecoder(r1.Body).Decode(&v1)
	r1.Body.Close()
	if !v1.OK || v1.Route != "showcase" {
		t.Fatalf("expected showcase route, got %+v", v1)
	}

	deadline := time.After(2 * time.Second)
	for !h.machine.IsShowcaseActive() {
		select {
		case <-deadline:
			t.Fatal("timed out waiting for fast-path showcase to activate")
		default:
			time.Sleep(15 * time.Millisecond)
		}
	}

	// Conversational stop command should stop the running showcase cleanly.
	rStop, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"停止表情演示","mode":"auto"}`))
	if err != nil {
		t.Fatal(err)
	}
	var vStop voiceInputResponse
	_ = json.NewDecoder(rStop.Body).Decode(&vStop)
	rStop.Body.Close()
	if !vStop.OK || vStop.Route != "chat" || h.machine.IsShowcaseActive() {
		t.Fatalf("expected stop showcase voice turn, got %+v active=%v", vStop, h.machine.IsShowcaseActive())
	}

	// Case B: Creative conversational phrasing handled by CompanionBrain [SHOWCASE] tag.
	h2 := newTestHarness(t, &stubCompanion{
		convID: "companion-tag-1",
		chunks: []string{"[SHOWCASE]\n", "看好了哦，", "本喵开始才艺表演！"},
	})
	r2, err := h2.client.Post(h2.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"来个才艺秀吧","mode":"auto"}`))
	if err != nil {
		t.Fatal(err)
	}
	var v2 voiceInputResponse
	_ = json.NewDecoder(r2.Body).Decode(&v2)
	r2.Body.Close()
	if !v2.OK || v2.Route != "showcase" {
		t.Fatalf("expected [SHOWCASE] route, got %+v", v2)
	}

	deadline2 := time.After(2 * time.Second)
	for !h2.machine.IsShowcaseActive() {
		select {
		case <-deadline2:
			t.Fatal("timed out waiting for [SHOWCASE] tag to activate showcase")
		default:
			time.Sleep(15 * time.Millisecond)
		}
	}
}

func TestTaskReportModesPreventBlockingOnNonDispatchedTasks(t *testing.T) {
	h := newTestHarness(t, nil)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	replyLine, _ := json.Marshal(map[string]any{
		"step_index": 1,
		"type":       "PLANNER_RESPONSE",
		"content":    "普通 IDE 会话已经分析完毕。",
	})
	transcriptPath := createTestTranscriptUnderHome(t, "ide-normal-conv-1", replyLine)

	// 1) Default taskReportMode is "dispatched": non-dispatched IDE task shows silent bubble only, zero TTS audio_play.
	stopBody, _ := json.Marshal(map[string]any{
		"conversationId":    "ide-normal-conv-1",
		"transcriptPath":    transcriptPath,
		"terminationReason": "NO_TOOL_CALL",
	})
	resp, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json", strings.NewReader(string(stopBody)))
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("Stop hook failed: %v", err)
	}
	resp.Body.Close()

	gotSilentBubble := false
	deadline := time.After(450 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("expected zero TTS audio_play for normal IDE task in dispatched mode, got %s", string(ev.Data))
			}
			if ev.Type == "bubble" {
				var b model.Bubble
				_ = json.Unmarshal(ev.Data, &b)
				if b.Kind == "report" && strings.Contains(b.Text, "普通 IDE 会话已经分析完毕") {
					gotSilentBubble = true
				}
			}
		case <-deadline:
			goto checkSilent
		}
	}
checkSilent:
	if !gotSilentBubble {
		t.Fatal("expected silent report bubble for normal IDE task under default dispatched mode")
	}

	// 2) Mode "off": Stop hook emits neither bubble nor audio_play.
	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"off"}`))
	if err != nil || rCfg.StatusCode != 200 {
		t.Fatalf("set taskReportMode=off failed: %v", err)
	}
	rCfg.Body.Close()

	stopOff, _ := json.Marshal(map[string]any{
		"conversationId":    "ide-normal-conv-2",
		"transcriptPath":    transcriptPath,
		"terminationReason": "NO_TOOL_CALL",
	})
	resp2, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json", strings.NewReader(string(stopOff)))
	if err != nil || resp2.StatusCode != 200 {
		t.Fatalf("Stop hook (off) failed: %v", err)
	}
	resp2.Body.Close()

	offDeadline := time.After(200 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("unexpected audio_play when taskReportMode=off: %s", string(ev.Data))
			}
			if ev.Type == "bubble" {
				var b model.Bubble
				_ = json.Unmarshal(ev.Data, &b)
				if strings.Contains(b.Text, "普通 IDE 会话已经分析完毕") {
					t.Fatalf("unexpected report bubble when taskReportMode=off: %+v", b)
				}
			}
		case <-offDeadline:
			goto testAllMode
		}
	}

testAllMode:
	// 3) Mode "all": non-dispatched IDE task speaks via TTS.
	rCfgAll, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all"}`))
	if err != nil || rCfgAll.StatusCode != 200 {
		t.Fatalf("set taskReportMode=all failed: %v", err)
	}
	rCfgAll.Body.Close()

	stopAll, _ := json.Marshal(map[string]any{
		"conversationId":    "ide-normal-conv-3",
		"transcriptPath":    transcriptPath,
		"terminationReason": "NO_TOOL_CALL",
	})
	resp3, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json", strings.NewReader(string(stopAll)))
	if err != nil || resp3.StatusCode != 200 {
		t.Fatalf("Stop hook (all) failed: %v", err)
	}
	resp3.Body.Close()

	gotAllAudio := false
	allDeadline := time.After(2 * time.Second)
	for !gotAllAudio {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") && strings.Contains(ap.Text, "普通 IDE 会话已经分析完毕") {
					gotAllAudio = true
				}
			}
		case <-allDeadline:
			t.Fatal("timed out waiting for audio_play in taskReportMode=all")
		}
	}
}

func TestSystemEventAndSnoozeEndpoints(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1) POST /api/system/event triggers persona bubble + actions
	resp, err := h.client.Post(h.baseURL+"/api/system/event", "application/json",
		strings.NewReader(`{"eventType":"cpu_high","detail":"CPU 92% · node"}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/system/event failed: err=%v code=%v", err, resp)
	}
	var evRes model.SystemEventResult
	if err := json.NewDecoder(resp.Body).Decode(&evRes); err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if !evRes.OK || evRes.Suppressed || evRes.Mood != "overheat" || evRes.Bubble == nil ||
		evRes.Bubble.Category != "perf" || len(evRes.Bubble.Actions) != 3 {
		t.Fatalf("unexpected system event response: %+v", evRes)
	}

	// 2) POST /api/system/snooze silences battery_low
	respSnooze, err := h.client.Post(h.baseURL+"/api/system/snooze", "application/json",
		strings.NewReader(`{"eventType":"battery_low","durationMin":60}`))
	if err != nil || respSnooze.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/system/snooze failed: err=%v", err)
	}
	respSnooze.Body.Close()

	respBat, err := h.client.Post(h.baseURL+"/api/system/event", "application/json",
		strings.NewReader(`{"eventType":"battery_low","detail":"14%"}`))
	if err != nil || respBat.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/system/event battery_low failed: err=%v", err)
	}
	var batRes model.SystemEventResult
	_ = json.NewDecoder(respBat.Body).Decode(&batRes)
	respBat.Body.Close()
	if !batRes.Suppressed || batRes.Reason != "snoozed" {
		t.Fatalf("expected battery_low to be snoozed, got %+v", batRes)
	}

	// 2.5) POST /api/system/snooze v3 category mode + GET /api/state snoozedCategories exposure
	respCatSnooze, err := h.client.Post(h.baseURL+"/api/system/snooze", "application/json",
		strings.NewReader(`{"category":"perf","durationSec":3600}`))
	if err != nil || respCatSnooze.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/system/snooze category=perf failed: err=%v resp=%v", err, respCatSnooze)
	}
	respCatSnooze.Body.Close()

	respState, err := h.client.Get(h.baseURL + "/api/state")
	if err != nil || respState.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/state failed: %v", err)
	}
	var stSnap model.StateSnapshot
	_ = json.NewDecoder(respState.Body).Decode(&stSnap)
	respState.Body.Close()
	if len(stSnap.SnoozedCategories) != 1 || stSnap.SnoozedCategories[0] != "perf" {
		t.Fatalf("expected snoozedCategories=[perf] on GET /api/state, got %+v", stSnap.SnoozedCategories)
	}

	respSwap, err := h.client.Post(h.baseURL+"/api/system/event", "application/json",
		strings.NewReader(`{"eventType":"swap_stress","detail":"Swap 6GB"}`))
	if err != nil || respSwap.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/system/event swap_stress failed: %v", err)
	}
	var swapRes model.SystemEventResult
	_ = json.NewDecoder(respSwap.Body).Decode(&swapRes)
	respSwap.Body.Close()
	if !swapRes.Suppressed || swapRes.Reason != "snoozed" {
		t.Fatalf("expected swap_stress suppressed by perf category snooze, got %+v", swapRes)
	}

	// Invalid snooze category returns 400
	respBadCat, err := h.client.Post(h.baseURL+"/api/system/snooze", "application/json",
		strings.NewReader(`{"category":"not_a_cat","durationSec":60}`))
	if err != nil || respBadCat.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid snooze category, got err=%v resp=%v", err, respBadCat)
	}
	respBadCat.Body.Close()

	// 3) POST /api/config updates systemMonitorEnabled cleanly
	respCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json",
		strings.NewReader(`{"systemMonitorEnabled":false,"monitorSoundEnabled":false}`))
	if err != nil || respCfg.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/config failed: err=%v", err)
	}
	var cfg model.Config
	_ = json.NewDecoder(respCfg.Body).Decode(&cfg)
	respCfg.Body.Close()
	if cfg.SystemMonitorEnabled || cfg.MonitorSoundEnabled {
		t.Fatalf("expected monitor toggles updated to false, got %+v", cfg)
	}
}

func TestVoiceTurnDoneBroadcast(t *testing.T) {
	h := newTestHarness(t, &stubCompanion{
		convID: "companion-turn-done-1",
		chunks: []string{"[CHAT]\n", "收到啦，", "我们继续聊吧！"},
	})
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	resp, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json",
		strings.NewReader(`{"text":"今天天气真不错","mode":"auto"}`))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/input failed: err=%v", err)
	}
	resp.Body.Close()

	deadline := time.After(3 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "voice_turn_done" {
				var done model.VoiceTurnDoneEvent
				if err := json.Unmarshal(ev.Data, &done); err != nil {
					t.Fatalf("failed to decode voice_turn_done: %v", err)
				}
				if done.Gen == 0 || done.Route != "chat" {
					t.Fatalf("unexpected voice_turn_done payload: %+v", done)
				}
				return
			}
		case <-deadline:
			t.Fatal("timed out waiting for voice_turn_done SSE event")
		}
	}
}

func TestLSConnectEndpointSyncsSidebarDispatch(t *testing.T) {
	h := newTestHarness(t, nil)

	// Start with an explicitly disconnected dispatcher.
	d := agy.NewDispatcher("agy", inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/product.v1.ConversationService/CreateConversation" &&
			r.Header.Get("x-antigravity-csrf-token") == "csrf-synced-token" {
			_, _ = w.Write([]byte(`{"conversation":{"id":"app-conv-synced"}}`))
			return
		}
		http.Error(w, "unauthorized", http.StatusUnauthorized)
	})))
	h.srv.deps.Dispatcher = d
	h.dispatcher = d

	req, _ := http.NewRequest(http.MethodPost, h.baseURL+"/api/ls/connect", nil)
	req.Header.Set("X-AGY-LS-Address", "127.0.0.1:42999")
	req.Header.Set("X-AGY-CSRF-Token", "csrf-synced-token")
	req.Header.Set("X-AGY-Project-Id", "proj-sync")
	resp, err := h.client.Do(req)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/ls/connect failed: err=%v resp=%v", err, resp)
	}
	var syncRes struct {
		OK          bool `json:"ok"`
		LSConnected bool `json:"lsConnected"`
	}
	_ = json.NewDecoder(resp.Body).Decode(&syncRes)
	resp.Body.Close()
	if !syncRes.OK || !syncRes.LSConnected {
		t.Fatalf("expected lsConnected=true after /api/ls/connect, got %+v", syncRes)
	}

	// Dispatch should now go straight to app_sidebar.
	respD, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json",
		strings.NewReader(`{"text":"帮我修个单测","mode":"dispatch","target":"app_sidebar"}`))
	if err != nil || respD.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/input dispatch failed: err=%v resp=%v", err, respD)
	}
	var out voiceInputResponse
	_ = json.NewDecoder(respD.Body).Decode(&out)
	respD.Body.Close()
	if out.Route != "dispatch_app" || out.ConversationID != "app-conv-synced" {
		t.Fatalf("expected dispatch_app/app-conv-synced, got %+v", out)
	}
}

func TestConfigPackSwitchAutoMatchesPersonaAndVoice(t *testing.T) {
	h := newTestHarness(t, nil)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Default packId is dafeiyu, autoMatchPackPersona=true.
	// Switching to gpt-dragon (without explicit personaId/voiceId) must auto-update to kuudere_senpai + cool_queen and broadcast config SSE!
	r1, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"packId":"gpt-dragon"}`))
	if err != nil || r1.StatusCode != http.StatusOK {
		t.Fatalf("switch pack to gpt-dragon failed: err=%v resp=%v", err, r1)
	}
	var cfg1 model.Config
	_ = json.NewDecoder(r1.Body).Decode(&cfg1)
	r1.Body.Close()
	if cfg1.PackID != "gpt-dragon" || cfg1.PersonaID != "kuudere_senpai" || cfg1.VoiceID != "cool_queen" {
		t.Fatalf("expected auto-matched kuudere_senpai/cool_queen, got %+v", cfg1)
	}

	// Verify config SSE event carries the updated linked persona & voice.
	gotConfigSSE := false
	deadline := time.After(1 * time.Second)
	for !gotConfigSSE {
		select {
		case ev := <-sseCh:
			if ev.Type == "config" {
				var bc model.Config
				_ = json.Unmarshal(ev.Data, &bc)
				if bc.PackID == "gpt-dragon" && bc.PersonaID == "kuudere_senpai" && bc.VoiceID == "cool_queen" {
					gotConfigSSE = true
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for broadcast config SSE on pack switch")
		}
	}

	// Explicit personaId/voiceId in the same patch must NOT be overwritten by auto-match.
	r2, err := h.client.Post(h.baseURL+"/api/config", "application/json",
		strings.NewReader(`{"packId":"dafeiyu","personaId":"sarcastic_buddy","voiceId":"genki_girl"}`))
	if err != nil || r2.StatusCode != http.StatusOK {
		t.Fatalf("switch pack with explicit overrides failed: err=%v", err)
	}
	var cfg2 model.Config
	_ = json.NewDecoder(r2.Body).Decode(&cfg2)
	r2.Body.Close()
	if cfg2.PackID != "dafeiyu" || cfg2.PersonaID != "sarcastic_buddy" || cfg2.VoiceID != "genki_girl" {
		t.Fatalf("explicit persona/voice should win over auto-match, got %+v", cfg2)
	}

	// Disabling autoMatchPackPersona keeps current persona/voice when switching packId.
	r3, err := h.client.Post(h.baseURL+"/api/config", "application/json",
		strings.NewReader(`{"autoMatchPackPersona":false,"packId":"gemini-chan"}`))
	if err != nil || r3.StatusCode != http.StatusOK {
		t.Fatalf("switch pack with autoMatchPackPersona=false failed: err=%v", err)
	}
	var cfg3 model.Config
	_ = json.NewDecoder(r3.Body).Decode(&cfg3)
	r3.Body.Close()
	if cfg3.PackID != "gemini-chan" || cfg3.PersonaID != "sarcastic_buddy" || cfg3.VoiceID != "genki_girl" {
		t.Fatalf("expected persona/voice preserved when autoMatchPackPersona=false, got %+v", cfg3)
	}
}

func TestStrictMuteGateBlocksAllAudioPlay(t *testing.T) {
	h := newTestHarness(t, nil)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// Mute TTS via POST /api/config
	rMute, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"ttsEnabled":false}`))
	if err != nil || rMute.StatusCode != http.StatusOK {
		t.Fatalf("mute failed: %v", err)
	}
	rMute.Body.Close()

	// Fire interact (pet, poke, jealous), system event, audition, and voice input — ZERO audio_play allowed!
	calls := [][2]string{
		{"/api/interact", `{"action":"pet","count":1}`},
		{"/api/interact", `{"action":"poke","count":1}`},
		{"/api/interact", `{"action":"jealous","appName":"Cursor","count":1}`},
		{"/api/system/event", `{"eventType":"cpu_high","detail":"CPU 96%"}`},
		{"/api/voice/audition", `{"voiceId":"neko_sweet","text":"静音测试"}`},
		{"/api/voice/input", `{"text":"你好呀","mode":"auto"}`},
	}
	for _, c := range calls {
		resp, err := h.client.Post(h.baseURL+c[0], "application/json", strings.NewReader(c[1]))
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("POST %s failed: err=%v resp=%v", c[0], err, resp)
		}
		resp.Body.Close()
	}

	timeout := time.After(250 * time.Millisecond)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				t.Fatalf("strict mute gate violated: received audio_play while ttsEnabled=false: %s", string(ev.Data))
			}
		case <-timeout:
			return
		}
	}
}

func TestVoiceAuditionUsesL1CacheAndNonInterruptingInteractDuringReport(t *testing.T) {
	var synthCalls atomic.Int32
	synthBlock := make(chan struct{})
	var blockFirst atomic.Bool

	h := newTestHarness(t, nil)
	// Replace TTS manager with one that counts /synthesize calls and optionally pauses on demand.
	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true,"backend":"mock","modelLoaded":true}`))
		case "/synthesize":
			synthCalls.Add(1)
			if blockFirst.Load() {
				select {
				case <-synthBlock:
				case <-r.Context().Done():
					return
				}
			}
			w.Header().Set("Content-Type", "audio/wav")
			_, _ = w.Write([]byte("RIFF-AUDITION-WAV"))
		case "/cancel", "/shutdown":
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      "http://mock-tts.local",
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   ttsClient,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr

	// 1) Audition twice with identical voice/emotion/text -> 2nd hit comes from L1 cache, synthCalls stays 1!
	for i := 0; i < 2; i++ {
		r, err := h.client.Post(h.baseURL+"/api/voice/audition", "application/json",
			strings.NewReader(`{"voiceId":"mochi_moe","emotion":"happy","text":"软糯团子试听缓存测试"}`))
		if err != nil || r.StatusCode != http.StatusOK {
			t.Fatalf("audition %d failed: err=%v", i, err)
		}
		r.Body.Close()
	}
	if got := synthCalls.Load(); got != 1 {
		t.Fatalf("expected 2nd audition to hit L1 cache (1 TTS call), got %d", got)
	}

	// 2) While announceTaskCompletion is actively speaking, casual interact cue MUST NOT interrupt (Interrupt=false).
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	blockFirst.Store(true)
	h.srv.trackDispatchedTask("rep-conv-1", "检查报告", "dispatch_app")
	go h.srv.announceTaskCompletion("rep-conv-1", "", "", "NO_TOOL_CALL", "", "全部测试通过，没有异常。")

	// Wait until report is actively speaking (reportGen set + StateSpeaking entered).
	waitDeadline := time.After(2 * time.Second)
	for !h.srv.isReportSpeaking() {
		select {
		case <-waitDeadline:
			t.Fatal("timed out waiting for report speaking to start")
		default:
			time.Sleep(10 * time.Millisecond)
		}
	}

	// Fire casual pet interaction while report is speaking!
	rPet, err := h.client.Post(h.baseURL+"/api/interact", "application/json", strings.NewReader(`{"action":"pet","count":1}`))
	if err != nil || rPet.StatusCode != http.StatusOK {
		t.Fatalf("pet interact during report failed: %v", err)
	}
	rPet.Body.Close()

	// Expect cue audio_play with Interrupt=false and empty Text, AND report still active!
	gotCue := false
	cueDeadline := time.After(1 * time.Second)
	for !gotCue {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if ap.Cue != "" {
					if ap.Interrupt {
						t.Fatalf("casual interact cue must NOT barge-in/interrupt active task report: %+v", ap)
					}
					if ap.Text != "" {
						t.Fatalf("interact cue must have empty Text to prevent double bubble: %+v", ap)
					}
					gotCue = true
				}
			}
		case <-cueDeadline:
			t.Fatal("timed out waiting for non-interrupting interact cue")
		}
	}
	if !h.srv.isReportSpeaking() {
		t.Fatal("casual interact unexpectedly cancelled active task completion report")
	}

	// Unblock report TTS and verify report finishes cleanly!
	close(synthBlock)
	doneDeadline := time.After(2 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") && strings.Contains(ap.Text, "全部测试通过") {
					return
				}
			}
		case <-doneDeadline:
			t.Fatal("timed out waiting for unblocked task completion report audio_play")
		}
	}
}

func TestImport3DEndpointJSONAndMultipartAndStatic3DMimeCORS(t *testing.T) {
	h := newTestHarness(t, nil)

	// Prepare _animations and _vendor static assets in repoRoot/packs/
	for _, asset := range []struct {
		rel  string
		body []byte
	}{
		{"packs/_animations/vrma/relax.vrma", []byte("glTF\x02\x00\x00\x00\x0c\x00\x00\x00")},
		{"packs/_animations/bvh/action_walk.bvh", []byte("HIERARCHY\nROOT Hips\n")},
		{"packs/_vendor/three.module.min.js", []byte("export const REVISION = '169';\n")},
	} {
		full := filepath.Join(h.repoRoot, asset.rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, asset.body, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// 1) Verify static 3D asset serving returns proper Content-Type and strict loopback/null CORS headers.
	checkAsset := func(urlPath, wantMimePrefix string) {
		t.Helper()
		req, _ := http.NewRequest(http.MethodGet, h.baseURL+urlPath, nil)
		req.Header.Set("Origin", "http://127.0.0.1:17388")
		resp, err := h.client.Do(req)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("GET %s failed: err=%v resp=%v", urlPath, err, resp)
		}
		defer resp.Body.Close()
		ct := resp.Header.Get("Content-Type")
		if !strings.HasPrefix(ct, wantMimePrefix) {
			t.Fatalf("GET %s Content-Type=%q, want prefix %q", urlPath, ct, wantMimePrefix)
		}
		if got := resp.Header.Get("Access-Control-Allow-Origin"); got != "*" {
			t.Fatalf("GET %s expected ACAO *, got %q", urlPath, got)
		}
	}
	checkAsset("/packs/_animations/vrma/relax.vrma", "model/gltf-binary")
	checkAsset("/packs/_animations/bvh/action_walk.bvh", "text/plain")
	checkAsset("/packs/_vendor/three.module.min.js", "application/javascript")

	validGLB := []byte{'g', 'l', 'T', 'F', 0x02, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 'J', 'S', 'O', 'N', '{', '}', ' ', ' '}

	// 2) Mode A: JSON filePath import with activate=true -> auto-switches packId + auto-matches ojou -> gentle_sister + lazy_oneesan & broadcasts config SSE!
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	localVRM := filepath.Join(t.TempDir(), "oneesan.vrm")
	if err := os.WriteFile(localVRM, validGLB, 0o644); err != nil {
		t.Fatal(err)
	}
	jsonPayload, _ := json.Marshal(map[string]any{
		"filePath":    localVRM,
		"name":        "黑丝御姐",
		"selfName":    "姐姐",
		"archetype":   "ojou",
		"accessories": []string{"red_scarf"},
		"activate":    true,
	})
	respA, err := h.client.Post(h.baseURL+"/api/packs/import-3d", "application/json", bytes.NewReader(jsonPayload))
	if err != nil || respA.StatusCode != http.StatusOK {
		t.Fatalf("Mode A JSON import-3d failed: err=%v resp=%v", err, respA)
	}
	var outA struct {
		OK   bool               `json:"ok"`
		Pack model.PackManifest `json:"pack"`
	}
	if err := json.NewDecoder(respA.Body).Decode(&outA); err != nil {
		t.Fatal(err)
	}
	respA.Body.Close()

	if !outA.OK || outA.Pack.Engine != "vrm" || outA.Pack.Model != "model/avatar.vrm" ||
		outA.Pack.SelfName != "姐姐" || outA.Pack.RecommendedPersonaID != "gentle_sister" ||
		outA.Pack.RecommendedVoiceID != "lazy_oneesan" || len(outA.Pack.IdleThoughts) != 7 ||
		outA.Pack.Customization == nil || len(outA.Pack.Customization.Accessories) != 1 ||
		outA.Pack.Customization.Accessories[0] != "red_scarf" {
		t.Fatalf("unexpected Mode A imported pack: %+v", outA.Pack)
	}

	// Verify SSE config broadcast updated packId, personaId, and voiceId.
	gotConfigSSE := false
	deadline := time.After(1 * time.Second)
	for !gotConfigSSE {
		select {
		case ev := <-sseCh:
			if ev.Type == "config" {
				var cfg model.Config
				_ = json.Unmarshal(ev.Data, &cfg)
				if cfg.PackID == outA.Pack.ID && cfg.PersonaID == "gentle_sister" && cfg.VoiceID == "lazy_oneesan" {
					gotConfigSSE = true
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for config SSE after import-3d activate=true")
		}
	}

	// Imported VRM file is immediately downloadable with model/gltf-binary Content-Type.
	checkAsset("/packs/"+outA.Pack.ID+"/model/avatar.vrm", "model/gltf-binary")

	// 3) Mode B: multipart/form-data upload of .glb with comma-separated accessories and activate=false.
	var mpBuf bytes.Buffer
	mw := multipart.NewWriter(&mpBuf)
	fw, err := mw.CreateFormFile("file", "genki_buddy.glb")
	if err != nil {
		t.Fatal(err)
	}
	_, _ = fw.Write(validGLB)
	_ = mw.WriteField("name", "活力小搭子")
	_ = mw.WriteField("selfName", "小搭子")
	_ = mw.WriteField("archetype", "genki")
	_ = mw.WriteField("accessories", "headphones, sunflower_pin")
	_ = mw.WriteField("activate", "false")
	_ = mw.Close()

	respB, err := h.client.Post(h.baseURL+"/api/packs/import-3d", mw.FormDataContentType(), &mpBuf)
	if err != nil || respB.StatusCode != http.StatusOK {
		t.Fatalf("Mode B multipart import-3d failed: err=%v resp=%v", err, respB)
	}
	var outB struct {
		OK   bool               `json:"ok"`
		Pack model.PackManifest `json:"pack"`
	}
	_ = json.NewDecoder(respB.Body).Decode(&outB)
	respB.Body.Close()

	if !outB.OK || outB.Pack.Model != "model/avatar.glb" || outB.Pack.RecommendedPersonaID != "sarcastic_buddy" ||
		outB.Pack.RecommendedVoiceID != "genki_girl" || len(outB.Pack.Customization.Accessories) != 2 {
		t.Fatalf("unexpected Mode B imported pack: %+v", outB.Pack)
	}
	// Since activate=false, active config packId must still be Mode A's packId!
	if curCfg := h.srv.deps.ConfigStore.Get(); curCfg.PackID != outA.Pack.ID {
		t.Fatalf("expected active packId unchanged (%s) when activate=false, got %s", outA.Pack.ID, curCfg.PackID)
	}

	// 4) Multipart upload with invalid magic bytes MUST be rejected with 400.
	var badBuf bytes.Buffer
	badMW := multipart.NewWriter(&badBuf)
	badFW, _ := badMW.CreateFormFile("file", "corrupt.vrm")
	_, _ = badFW.Write([]byte("NOT_GLTF_HEADER_DATA"))
	_ = badMW.Close()

	respBad, err := h.client.Post(h.baseURL+"/api/packs/import-3d", badMW.FormDataContentType(), &badBuf)
	if err != nil || respBad.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 Bad Request for corrupt VRM header, got err=%v resp=%v", err, respBad)
	}
	respBad.Body.Close()
}

func TestVoiceTranscribeAndSTTConfig(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1) Default config uses qwen3_asr with populated developer hotwords.
	cfg := h.srv.deps.ConfigStore.Get()
	if cfg.STTBackend != model.STTBackendQwen3ASR || len(cfg.STTHotwords) == 0 {
		t.Fatalf("unexpected default STT config: backend=%q hotwords=%v", cfg.STTBackend, cfg.STTHotwords)
	}

	// 2) JSON audioBase64 transcribe succeeds via voice-engine proxy.
	resp, err := h.client.Post(
		h.baseURL+"/api/voice/transcribe",
		"application/json",
		strings.NewReader(`{"audioBase64":"UklGRg==","language":"auto"}`),
	)
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/transcribe failed: err=%v resp=%v", err, resp)
	}
	var out tts.TranscribeResponse
	_ = json.NewDecoder(resp.Body).Decode(&out)
	resp.Body.Close()
	if !out.OK || out.Backend != model.STTBackendQwen3ASR || !strings.Contains(out.Text, "K8s") {
		t.Fatalf("unexpected transcribe response: %+v", out)
	}

	// 3) Switching sttBackend to apple disables local transcribe endpoint with 400.
	rCfg, err := h.client.Post(
		h.baseURL+"/api/config",
		"application/json",
		strings.NewReader(`{"sttBackend":"apple","sttHotwords":["Antigravity","K8s","k8s"]}`),
	)
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("update sttBackend=apple failed: err=%v resp=%v", err, rCfg)
	}
	var updated model.Config
	_ = json.NewDecoder(rCfg.Body).Decode(&updated)
	rCfg.Body.Close()
	if updated.STTBackend != model.STTBackendApple || len(updated.STTHotwords) != 2 {
		t.Fatalf("expected deduplicated hotwords and apple backend, got %+v", updated)
	}

	respOff, err := h.client.Post(
		h.baseURL+"/api/voice/transcribe",
		"application/json",
		strings.NewReader(`{"audioBase64":"UklGRg=="}`),
	)
	if err != nil || respOff.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 when sttBackend=apple, got err=%v resp=%v", err, respOff)
	}
	respOff.Body.Close()
}

func TestVoiceSpeakEndpoint(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1) Empty text is rejected with 400.
	rEmpty, err := h.client.Post(
		h.baseURL+"/api/voice/speak",
		"application/json",
		strings.NewReader(`{"text":"   ","voiceId":"mochi_moe","emotion":"happy"}`),
	)
	if err != nil || rEmpty.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for empty text, got err=%v resp=%v", err, rEmpty)
	}
	rEmpty.Body.Close()

	// 2) Normal speak broadcasts audio_play with empty Text and leaves pet state/bubble untouched.
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	rSpeak, err := h.client.Post(
		h.baseURL+"/api/voice/speak",
		"application/json",
		strings.NewReader(`{"text":"大肥鱼闪亮登场啦！","voiceId":"mochi_moe","emotion":"happy","interrupt":true}`),
	)
	if err != nil || rSpeak.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/voice/speak failed: err=%v resp=%v", err, rSpeak)
	}
	var speakOut map[string]any
	_ = json.NewDecoder(rSpeak.Body).Decode(&speakOut)
	rSpeak.Body.Close()
	if speakOut["ok"] != true || speakOut["degraded"] != false || !strings.HasPrefix(speakOut["audioUrl"].(string), "/audio/") {
		t.Fatalf("unexpected speak response: %+v", speakOut)
	}

	var gotAudio *model.AudioPlayEvent
	timeout := time.After(400 * time.Millisecond)
drainLoop:
	for {
		select {
		case ev := <-sseCh:
			switch ev.Type {
			case "audio_play":
				var ae model.AudioPlayEvent
				if err := json.Unmarshal(ev.Data, &ae); err != nil {
					t.Fatalf("decode audio_play failed: %v", err)
				}
				gotAudio = &ae
			case "bubble", "state":
				t.Fatalf("POST /api/voice/speak must not emit %q event, got: %s", ev.Type, string(ev.Data))
			}
		case <-timeout:
			break drainLoop
		}
	}
	if gotAudio == nil {
		t.Fatalf("expected audio_play SSE event from /api/voice/speak")
	}
	if gotAudio.Text != "" || !gotAudio.Interrupt || gotAudio.Emotion != model.EmotionHappy {
		t.Fatalf("unexpected audio_play payload: %+v", gotAudio)
	}
	if snap := h.machine.Snapshot(); snap.State != model.StateIdle {
		t.Fatalf("expected state to remain idle, got %s", snap.State)
	}

	// 3) When ttsEnabled=false, speak returns muted=true and emits zero audio_play.
	rMute, err := h.client.Post(
		h.baseURL+"/api/config",
		"application/json",
		strings.NewReader(`{"ttsEnabled":false}`),
	)
	if err != nil || rMute.StatusCode != http.StatusOK {
		t.Fatalf("mute config update failed: err=%v resp=%v", err, rMute)
	}
	rMute.Body.Close()

	// Drain config/audio_stop events from mute toggle.
	drainMute := time.After(150 * time.Millisecond)
	for {
		select {
		case <-sseCh:
		case <-drainMute:
			goto testMutedSpeak
		}
	}
testMutedSpeak:
	rSpeakMuted, err := h.client.Post(
		h.baseURL+"/api/voice/speak",
		"application/json",
		strings.NewReader(`{"text":"静音模式下不该播报","voiceId":"mochi_moe","emotion":"happy"}`),
	)
	if err != nil || rSpeakMuted.StatusCode != http.StatusOK {
		t.Fatalf("muted speak failed: err=%v resp=%v", err, rSpeakMuted)
	}
	var mutedOut map[string]any
	_ = json.NewDecoder(rSpeakMuted.Body).Decode(&mutedOut)
	rSpeakMuted.Body.Close()
	if mutedOut["ok"] != true || mutedOut["muted"] != true {
		t.Fatalf("expected muted=true, got %+v", mutedOut)
	}
	select {
	case ev := <-sseCh:
		if ev.Type == "audio_play" {
			t.Fatalf("expected zero audio_play while muted, got %s", string(ev.Data))
		}
	case <-time.After(150 * time.Millisecond):
	}
}

func TestCORSStrictLoopbackAndForbiddenExternalOrNullOrigins(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1) Allowed origins: explicit app schemes (agypet://app, https://agypet.local) and loopback HTTP.
	allowedOrigins := []string{
		"agypet://app",
		"https://agypet.local",
		"http://127.0.0.1:17388",
		"http://127.0.0.1",
		"http://localhost:3000",
		"http://localhost",
		"http://[::1]:17388",
	}
	for _, orig := range allowedOrigins {
		req, _ := http.NewRequest(http.MethodGet, h.baseURL+"/api/state", nil)
		req.Header.Set("Origin", orig)
		resp, err := h.client.Do(req)
		if err != nil || resp.StatusCode != http.StatusOK {
			t.Fatalf("GET /api/state with allowed Origin %q failed: err=%v status=%v", orig, err, resp)
		}
		if got := resp.Header.Get("Access-Control-Allow-Origin"); got != orig {
			t.Fatalf("Origin %q expected echoed ACAO %q, got %q", orig, orig, got)
		}
		resp.Body.Close()

		// OPTIONS preflight must return 204 with echoed Origin.
		optReq, _ := http.NewRequest(http.MethodOptions, h.baseURL+"/api/config", nil)
		optReq.Header.Set("Origin", orig)
		optResp, err := h.client.Do(optReq)
		if err != nil || optResp.StatusCode != http.StatusNoContent {
			t.Fatalf("OPTIONS /api/config with allowed Origin %q failed: err=%v resp=%v", orig, err, optResp)
		}
		if got := optResp.Header.Get("Access-Control-Allow-Origin"); got != orig {
			t.Fatalf("OPTIONS Origin %q expected echoed ACAO %q, got %q", orig, orig, got)
		}
		optResp.Body.Close()
	}

	// 2) No Origin header (native Swift URLSession / curl / hooks / MCP): allowed and NO wildcard "*".
	respNoOrigin, err := h.client.Get(h.baseURL + "/api/state")
	if err != nil || respNoOrigin.StatusCode != http.StatusOK {
		t.Fatalf("GET /api/state without Origin failed: err=%v resp=%v", err, respNoOrigin)
	}
	if got := respNoOrigin.Header.Get("Access-Control-Allow-Origin"); got != "" {
		t.Fatalf("expected empty Access-Control-Allow-Origin when no Origin sent, got %q", got)
	}
	respNoOrigin.Body.Close()

	// 3) "null", file://, and external browser origins MUST receive 403 Forbidden on all endpoints.
	blockedOrigins := []string{
		"null",
		"NULL",
		"file://",
		"file:///Users/test/settings.html",
		"agypet://evil",
		"https://agypet.local.evil.com",
		"https://evil.example.com",
		"http://evil.example.com",
		"http://localhost.evil.com",
		"http://127.0.0.1.evil.com",
		"http://127.0.0.1@evil.com",
		"https://127.0.0.1:17388",
	}
	endpoints := [][2]string{
		{http.MethodGet, "/api/state"},
		{http.MethodGet, "/api/packs"},
		{http.MethodGet, "/audio/meow.wav"},
		{http.MethodPost, "/api/config"},
		{http.MethodPost, "/api/voice/input"},
		{http.MethodPost, "/api/approval/apr-deadbeef"},
		{http.MethodOptions, "/api/voice/input"},
	}
	for _, orig := range blockedOrigins {
		for _, ep := range endpoints {
			var body io.Reader
			if ep[0] == http.MethodPost {
				body = strings.NewReader(`{}`)
			}
			req, _ := http.NewRequest(ep[0], h.baseURL+ep[1], body)
			req.Header.Set("Origin", orig)
			resp, err := h.client.Do(req)
			if err != nil {
				t.Fatalf("%s %s with blocked Origin %q errored: %v", ep[0], ep[1], orig, err)
			}
			if resp.StatusCode != http.StatusForbidden {
				t.Fatalf("%s %s with blocked Origin %q expected 403, got %d", ep[0], ep[1], orig, resp.StatusCode)
			}
			if acao := resp.Header.Get("Access-Control-Allow-Origin"); acao != "" {
				t.Fatalf("blocked Origin %q must not get ACAO header, got %q", orig, acao)
			}
			resp.Body.Close()
		}
	}
}

func TestWatchDispatchedAppTaskExitsOnServerClose(t *testing.T) {
	h := newTestHarness(t, nil)
	h.srv.watchPollInterval = 10 * time.Millisecond
	h.srv.watchStopGrace = 0

	lsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"conversation":{"id":"conv-watch-close","state":{"runState":"RUN_STATE_RUNNING"}}}`))
	}))
	h.depsDispatcherReplaceForTest(t, lsClient)

	done := make(chan struct{})
	go func() {
		defer close(done)
		h.srv.watchDispatchedAppTask("conv-watch-close", "长任务")
	}()

	time.Sleep(35 * time.Millisecond)
	h.srv.Close()

	select {
	case <-done:
	case <-time.After(1 * time.Second):
		t.Fatal("watchDispatchedAppTask did not exit promptly after Server.Close()")
	}
}

func TestDispatchedTaskVoiceReportSummarizesInsteadOfTruncating(t *testing.T) {
	var seenPrompt atomic.Value
	comp := &stubCompanion{
		convID: "comp-sum-1",
		chunks: []string{"普通聊天回复"},
		summaryFn: func(_ context.Context, prompt string) (string, error) {
			seenPrompt.Store(prompt)
			return "语音汇报优化搞定啦，现在会先总结再念出来，单测也都过了~", nil
		},
	}
	h := newTestHarness(t, comp)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	longReply := "### 详细变更\n" + strings.Repeat("这里是一大段技术细节与文件路径说明。", 12) + "\n```go\nfmt.Println(\"ignored\")\n```\n最终结论：核心问题已定位并全部通过验证。"
	replyLine, _ := json.Marshal(map[string]any{
		"step_index": 2,
		"type":       "PLANNER_RESPONSE",
		"content":    longReply,
	})
	transcriptPath := createTestTranscriptUnderHome(t, "sum-conv-1", replyLine)
	h.srv.trackDispatchedTask("sum-conv-1", "优化任务语音汇报", "dispatch_app")

	stopBody, _ := json.Marshal(map[string]any{
		"conversationId":    "sum-conv-1",
		"transcriptPath":    transcriptPath,
		"lastUserInput":     "优化任务语音汇报",
		"terminationReason": "NO_TOOL_CALL",
	})
	resp, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json", strings.NewReader(string(stopBody)))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("Stop hook failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	var gotAudio string
	var gotBubble string
	deadline := time.After(2 * time.Second)
	for gotAudio == "" || gotBubble == "" {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") {
					gotAudio = ap.Text
				}
			} else if ev.Type == "bubble" {
				var b model.Bubble
				_ = json.Unmarshal(ev.Data, &b)
				if b.Kind == "speech_sync" {
					gotBubble = b.Text
				}
			}
		case <-deadline:
			t.Fatalf("timed out waiting for summarized voice report (audio=%q bubble=%q)", gotAudio, gotBubble)
		}
	}

	if !strings.Contains(gotAudio, "现在会先总结再念出来") || strings.Contains(gotAudio, "这里是一大段技术细节") {
		t.Fatalf("expected summarized spoken report rather than truncated raw text, got audio=%q", gotAudio)
	}
	if gotBubble != gotAudio {
		t.Fatalf("expected bubble synced with summary audio, bubble=%q audio=%q", gotBubble, gotAudio)
	}
	promptStr, _ := seenPrompt.Load().(string)
	if !strings.Contains(promptStr, "核心问题已定位并全部通过验证") {
		t.Fatalf("expected full tail conclusion sent to summarizer, got prompt:\n%s", promptStr)
	}
}

func TestDispatchedTaskVoiceReportFallsBackWhenSummaryFails(t *testing.T) {
	comp := &stubCompanion{
		convID: "comp-sum-fail",
		chunks: []string{"普通聊天回复"},
		summaryFn: func(_ context.Context, _ string) (string, error) {
			return "", io.EOF
		},
	}
	h := newTestHarness(t, comp)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	h.srv.trackDispatchedTask("sum-fail-conv-1", "排查问题", "dispatch_app")
	go h.srv.announceTaskCompletion("sum-fail-conv-1", "", "排查问题", "NO_TOOL_CALL", "", "兜底结论：服务已恢复正常。")

	deadline := time.After(2 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") && strings.Contains(ap.Text, "兜底结论：服务已恢复正常") {
					return
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for fallback voice report when summarizer failed")
		}
	}
}

func TestAgentStopHookVoiceReportSummarizesAndUsesActiveVoiceGen(t *testing.T) {
	comp := &stubCompanion{
		convID: "comp-agent-sum",
		summaryFn: func(_ context.Context, prompt string) (string, error) {
			if !strings.Contains(prompt, "Claude") || !strings.Contains(prompt, "全部修复并通过单测") {
				return "", io.ErrUnexpectedEOF
			}
			return "Claude 那边搞定啦，问题都修好了，单测也全过了。", nil
		},
	}
	h := newTestHarness(t, comp)

	// Bump voiceGen above 0 to verify multi-agent Stop voice report no longer silently drops on gen=0!
	_, _ = h.srv.beginVoiceTurn()
	h.srv.cancelVoiceTurn()

	rCfg, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"taskReportMode":"all"}`))
	if err != nil || rCfg.StatusCode != http.StatusOK {
		t.Fatalf("set taskReportMode=all failed: %v", err)
	}
	rCfg.Body.Close()

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	body := `{"session_id":"cl-1","summary":"### 修复清单\n` + strings.Repeat("修改详情说明。", 25) + `\n最终结果：全部修复并通过单测。"}`
	resp, err := h.client.Post(h.baseURL+"/api/agents/claude/hook/Stop", "application/json", strings.NewReader(body))
	if err != nil || resp.StatusCode != http.StatusOK {
		t.Fatalf("claude Stop hook failed: err=%v resp=%v", err, resp)
	}
	resp.Body.Close()

	deadline := time.After(2 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") && strings.Contains(ap.Text, "Claude 那边搞定啦") {
					return
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for summarized Claude Stop hook voice report")
		}
	}
}

func TestResourceModesHealthStatusAndHardTeardownGating(t *testing.T) {
	comp := &stubCompanion{convID: "comp-teardown", chunks: []string{"[CHAT]\n收到"}}
	h := newTestHarness(t, comp)

	getHealth := func() model.HealthResponse {
		t.Helper()
		r, err := h.client.Get(h.baseURL + "/api/health")
		if err != nil || r.StatusCode != http.StatusOK {
			t.Fatalf("GET /api/health failed: err=%v resp=%v", err, r)
		}
		defer r.Body.Close()
		var out model.HealthResponse
		if err := json.NewDecoder(r.Body).Decode(&out); err != nil {
			t.Fatal(err)
		}
		return out
	}

	// 1) Super mode default: all enabled
	h1 := getHealth()
	if h1.RuntimeMode != model.RuntimeModeSuper || !h1.PetWindowEnabled || !h1.SystemMonitorEnabled ||
		h1.TTSStatus == "disabled" || h1.STTStatus == "disabled" || h1.CompanionStatus == "disabled" {
		t.Fatalf("unexpected super health: %+v", h1)
	}

	// 2) Switch to eco mode: all 5 off, Companion.Close() called, voice endpoints return 409 Conflict
	rEco, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"runtimeMode":"eco"}`))
	if err != nil || rEco.StatusCode != http.StatusOK {
		t.Fatalf("set eco failed: err=%v resp=%v", err, rEco)
	}
	rEco.Body.Close()

	// Give async teardown goroutine a brief moment
	deadlineClose := time.After(500 * time.Millisecond)
	for comp.closedCount.Load() == 0 {
		select {
		case <-deadlineClose:
			t.Fatal("expected Companion.Close() to be called when switching to eco")
		default:
			time.Sleep(10 * time.Millisecond)
		}
	}

	hEco := getHealth()
	if hEco.RuntimeMode != model.RuntimeModeEco || hEco.PetWindowEnabled || hEco.SystemMonitorEnabled ||
		hEco.TTSStatus != "disabled" || hEco.STTStatus != "disabled" || hEco.CompanionStatus != "disabled" {
		t.Fatalf("unexpected eco health: %+v", hEco)
	}

	for _, tc := range [][2]string{
		{"/api/voice/input", `{"text":"hello","mode":"auto"}`},
		{"/api/voice/transcribe", `{"audioBase64":"UklGRg=="}`},
		{"/api/voice/warmup", `{}`},
		{"/api/voice/warmup", `{"target":"companion"}`},
		{"/api/voice/speak", `{"text":"hi"}`},
		{"/api/voice/audition", `{"text":"hi"}`},
	} {
		resp, err := h.client.Post(h.baseURL+tc[0], "application/json", strings.NewReader(tc[1]))
		if err != nil {
			t.Fatalf("POST %s errored: %v", tc[0], err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusConflict {
			t.Fatalf("POST %s (%s) in eco mode expected 409 Conflict, got %d", tc[0], tc[1], resp.StatusCode)
		}
	}

	// 3) Custom mode: only sttEnabled=true (ttsEnabled=false, companionEnabled=false)
	rCustom, err := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"sttEnabled":true}`))
	if err != nil || rCustom.StatusCode != http.StatusOK {
		t.Fatalf("enable stt only failed: err=%v resp=%v", err, rCustom)
	}
	rCustom.Body.Close()
	hCustom := getHealth()
	if hCustom.RuntimeMode != model.RuntimeModeCustom || hCustom.TTSStatus != "disabled" || hCustom.STTStatus == "disabled" || hCustom.CompanionStatus != "disabled" {
		t.Fatalf("unexpected custom health: %+v", hCustom)
	}
	// Transcribe works while voice/input and warmup(tts/companion) remain 409
	rTr, err := h.client.Post(h.baseURL+"/api/voice/transcribe", "application/json", strings.NewReader(`{"audioBase64":"UklGRg=="}`))
	if err != nil || rTr.StatusCode != http.StatusOK {
		t.Fatalf("expected transcribe 200 when sttEnabled=true, got err=%v resp=%v", err, rTr)
	}
	rTr.Body.Close()
	rVi, _ := h.client.Post(h.baseURL+"/api/voice/input", "application/json", strings.NewReader(`{"text":"hi"}`))
	if rVi.StatusCode != http.StatusConflict {
		t.Fatalf("expected /api/voice/input 409 when companionEnabled=false, got %d", rVi.StatusCode)
	}
	rVi.Body.Close()
	rWTTS, _ := h.client.Post(h.baseURL+"/api/voice/warmup", "application/json", strings.NewReader(`{"target":"tts"}`))
	if rWTTS.StatusCode != http.StatusConflict {
		t.Fatalf("expected warmup target=tts 409 when ttsEnabled=false, got %d", rWTTS.StatusCode)
	}
	rWTTS.Body.Close()
}

func TestUnifiedLifecycleEndpointAndSSE(t *testing.T) {
	comp := &stubCompanion{convID: "comp-life"}
	h := newTestHarness(t, comp)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	// 1) Invalid action -> 400
	rBad, err := h.client.Post(h.baseURL+"/api/lifecycle", "application/json", strings.NewReader(`{"action":"invalid"}`))
	if err != nil || rBad.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid lifecycle action, got err=%v resp=%v", err, rBad)
	}
	rBad.Body.Close()

	// 2) show_pet from eco mode flips petWindowEnabled=true and broadcasts lifecycle show_pet
	rEco, _ := h.client.Post(h.baseURL+"/api/config", "application/json", strings.NewReader(`{"runtimeMode":"eco"}`))
	rEco.Body.Close()
	rShow, err := h.client.Post(h.baseURL+"/api/lifecycle", "application/json", strings.NewReader(`{"action":"show_pet"}`))
	if err != nil || rShow.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/lifecycle show_pet failed: err=%v resp=%v", err, rShow)
	}
	var showOut map[string]any
	_ = json.NewDecoder(rShow.Body).Decode(&showOut)
	rShow.Body.Close()
	if showOut["ok"] != true || showOut["action"] != "show_pet" || !h.srv.deps.ConfigStore.Get().PetWindowEnabled {
		t.Fatalf("unexpected show_pet outcome: %+v cfg=%+v", showOut, h.srv.deps.ConfigStore.Get())
	}
	waitLifecycleAction := func(want string) {
		t.Helper()
		dl := time.After(1 * time.Second)
		for {
			select {
			case ev := <-sseCh:
				if ev.Type == "lifecycle" {
					var p map[string]any
					_ = json.Unmarshal(ev.Data, &p)
					if p["action"] == want && p["reason"] == "user_requested" {
						return
					}
				}
			case <-dl:
				t.Fatalf("timed out waiting for SSE lifecycle action=%q", want)
			}
		}
	}
	waitLifecycleAction("show_pet")

	// 3) restart with ParentPID == 0 -> hot-reloads config, returns restarting=false, broadcasts config_updated
	rRestart0, err := h.client.Post(h.baseURL+"/api/lifecycle", "application/json", strings.NewReader(`{"action":"restart"}`))
	if err != nil || rRestart0.StatusCode != http.StatusOK {
		t.Fatalf("restart (ParentPID=0) failed: err=%v resp=%v", err, rRestart0)
	}
	var restart0Out map[string]any
	_ = json.NewDecoder(rRestart0.Body).Decode(&restart0Out)
	rRestart0.Body.Close()
	if restart0Out["ok"] != true || restart0Out["action"] != "restart" || restart0Out["restarting"] != false {
		t.Fatalf("unexpected standalone restart output: %+v", restart0Out)
	}

	// 4) restart with ParentPID > 0 -> broadcasts restart_daemon and returns restarting=true
	h.srv.deps.ParentPID = 42424
	rRestart1, err := h.client.Post(h.baseURL+"/api/lifecycle", "application/json", strings.NewReader(`{"action":"restart"}`))
	if err != nil || rRestart1.StatusCode != http.StatusOK {
		t.Fatalf("restart (ParentPID>0) failed: err=%v resp=%v", err, rRestart1)
	}
	var restart1Out map[string]any
	_ = json.NewDecoder(rRestart1.Body).Decode(&restart1Out)
	rRestart1.Body.Close()
	if restart1Out["ok"] != true || restart1Out["action"] != "restart" || restart1Out["restarting"] != true {
		t.Fatalf("unexpected managed restart output: %+v", restart1Out)
	}
	waitLifecycleAction("restart_daemon")

	// 5) stop -> broadcasts quit_app, returns stopping=true, and invokes OnShutdown after ~250ms
	shutdownCh := make(chan struct{}, 1)
	h.srv.deps.OnShutdown = func() {
		select {
		case shutdownCh <- struct{}{}:
		default:
		}
	}
	rStop, err := h.client.Post(h.baseURL+"/api/lifecycle", "application/json", strings.NewReader(`{"action":"stop"}`))
	if err != nil || rStop.StatusCode != http.StatusOK {
		t.Fatalf("stop failed: err=%v resp=%v", err, rStop)
	}
	var stopOut map[string]any
	_ = json.NewDecoder(rStop.Body).Decode(&stopOut)
	rStop.Body.Close()
	if stopOut["ok"] != true || stopOut["action"] != "stop" || stopOut["stopping"] != true {
		t.Fatalf("unexpected stop output: %+v", stopOut)
	}
	waitLifecycleAction("quit_app")
	select {
	case <-shutdownCh:
	case <-time.After(1 * time.Second):
		t.Fatal("expected OnShutdown fallback to fire after stop")
	}
}

func TestReconcileLocalDBApprovalUnderRunningOfflineAndFallback(t *testing.T) {
	lsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/product.v1.ConversationService/ListConversations" {
			_, _ = w.Write([]byte(`{"conversations":[
				{"id":"conv-run-apr","annotations":{"title":"Deploy cluster"},"state":{"runState":"RUN_STATE_RUNNING"}},
				{"id":"conv-fb-apr","annotations":{"title":"Fallback task"},"state":{"runState":"RUN_STATE_IDLE"}}
			]}`))
			return
		}
		http.NotFound(w, r)
	}))

	h := newTestHarness(t, nil)
	h.depsDispatcherReplaceForTest(t, lsClient)

	// 1) Local DB detects WaitingForApproval EVEN UNDER RUN_STATE_RUNNING, enriches from transcript,
	//    flips pet to StateApproval, and emits alert cue + bubble ONCE (never spamming on repeat ticks).
	localData := map[string]agy.LocalConvState{
		"conv-run-apr": {
			ID:                 "conv-run-apr",
			Title:              "Deploy cluster",
			Status:             "CASCADE_RUN_STATUS_RUNNING",
			WaitingForApproval: true,
		},
	}
	transcriptData := map[string]agy.TranscriptTailState{
		"conv-run-apr": {
			Found:              true,
			ModTime:            time.Now().Add(-5 * time.Second),
			HasPendingToolCall: true,
			ToolName:           "run_command",
			ToolSummary:        "kubectl apply -f prod.yaml",
		},
	}
	h.srv.setLocalInspectorsForTest(
		func() (map[string]agy.LocalConvState, bool) { return localData, true },
		func(id string) (agy.LocalConvState, bool) { v, ok := localData[id]; return v, ok },
		func(id string) agy.TranscriptTailState { return transcriptData[id] },
	)

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	h.srv.reconcileSessionsOnce()

	snap := h.machine.Snapshot()
	if snap.State != model.StateApproval || snap.PendingApprovals != 1 {
		t.Fatalf("expected StateApproval & PendingApprovals=1, got state=%s pending=%d", snap.State, snap.PendingApprovals)
	}
	if len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ApprovalSummary != "kubectl apply -f prod.yaml" {
		t.Fatalf("expected enriched approval summary, got %+v", snap.ActiveSessions)
	}

	// Count alert audio_play events emitted on first tick vs repeat tick.
	drainAlerts := func() int {
		count := 0
		for {
			select {
			case ev := <-sseCh:
				if ev.Type == "audio_play" {
					var ap model.AudioPlayEvent
					_ = json.Unmarshal(ev.Data, &ap)
					if ap.Cue == string(model.CueAlert) {
						count++
					}
				}
			default:
				return count
			}
		}
	}
	if alerts := drainAlerts(); alerts != 1 {
		t.Fatalf("expected exactly 1 alert cue on newly discovered IDE approval, got %d", alerts)
	}

	// Repeat reconcile ticks must NOT spam alert cues.
	h.srv.reconcileSessionsOnce()
	h.srv.reconcileSessionsOnce()
	if alerts := drainAlerts(); alerts != 0 {
		t.Fatalf("expected 0 duplicate alert cues on repeat ticks, got %d", alerts)
	}

	// 2) LS disconnected: local DB still detects approval (with fallback summary "等待 IDE 确认")
	//    and transitions CASCADE_RUN_STATUS_IDLE -> RUN_STATE_IDLE cleanly.
	h.srv.deps.Dispatcher = agy.NewDispatcher("agy", inMemClient(http.NotFoundHandler())) // LSConnected == false
	localData = map[string]agy.LocalConvState{
		"conv-run-apr": {
			ID:                 "conv-run-apr",
			Title:              "Deploy cluster",
			Status:             "CASCADE_RUN_STATUS_IDLE",
			WaitingForApproval: false,
		},
		"conv-offline-apr": {
			ID:                 "conv-offline-apr",
			Title:              "Offline approval",
			Status:             "CASCADE_RUN_STATUS_RUNNING",
			WaitingForApproval: true,
		},
	}
	transcriptData = map[string]agy.TranscriptTailState{
		"conv-run-apr": {Found: true, IsTerminal: true},
	}

	h.srv.reconcileSessionsOnce()
	snap = h.machine.Snapshot()
	if snap.State != model.StateApproval || snap.PendingApprovals != 1 {
		t.Fatalf("expected offline localDB approval detected, got state=%s pending=%d", snap.State, snap.PendingApprovals)
	}
	if len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ConversationID != "conv-offline-apr" ||
		snap.ActiveSessions[0].ApprovalSummary != "等待 IDE 确认" {
		t.Fatalf("expected fallback summary '等待 IDE 确认' for conv-offline-apr, got %+v", snap.ActiveSessions)
	}

	// Clear offline approval via local DB CASCADE_RUN_STATUS_IDLE -> pet returns to idle.
	localData["conv-offline-apr"] = agy.LocalConvState{
		ID:                 "conv-offline-apr",
		Title:              "Offline approval",
		Status:             "CASCADE_RUN_STATUS_IDLE",
		WaitingForApproval: false,
	}
	transcriptData["conv-offline-apr"] = agy.TranscriptTailState{Found: true, IsTerminal: true}
	h.srv.reconcileSessionsOnce()
	snap = h.machine.Snapshot()
	if snap.State != model.StateIdle || snap.PendingApprovals != 0 || len(snap.ActiveSessions) != 0 {
		t.Fatalf("expected offline IDLE to clear approval and return to idle, got state=%s pending=%d active=%d",
			snap.State, snap.PendingApprovals, len(snap.ActiveSessions))
	}

	// 3) Fallback mode (localDB unavailable): existing LS + transcript heuristics still detect approval.
	h.depsDispatcherReplaceForTest(t, lsClient)
	h.srv.setLocalInspectorsForTest(
		func() (map[string]agy.LocalConvState, bool) { return nil, false },
		func(string) (agy.LocalConvState, bool) { return agy.LocalConvState{}, false },
		func(id string) agy.TranscriptTailState {
			if id == "conv-fb-apr" {
				return agy.TranscriptTailState{
					Found:              true,
					ModTime:            time.Now().Add(-5 * time.Second),
					HasPendingToolCall: true,
					ToolName:           "run_command",
					ToolSummary:        "git push --force",
				}
			}
			return agy.TranscriptTailState{}
		},
	)
	h.srv.reconcileSessionsOnce()
	snap = h.machine.Snapshot()
	if snap.State != model.StateApproval || snap.PendingApprovals != 1 {
		t.Fatalf("expected fallback LS+transcript heuristic to detect conv-fb-apr, got state=%s pending=%d",
			snap.State, snap.PendingApprovals)
	}
}

func TestSubagentTrackingTitleEnrichmentSwarmWaitAndQuietStop(t *testing.T) {
	var summaryCalls atomic.Int32
	comp := &stubCompanion{
		convID: "companion-own-id",
		summaryFn: func(_ context.Context, _ string) (string, error) {
			summaryCalls.Add(1)
			return "不应该播报子任务", nil
		},
	}
	h := newTestHarness(t, comp)

	localData := map[string]agy.LocalConvState{
		"parent-main-1": {
			ID:                 "parent-main-1",
			Title:              "重构状态机",
			Status:             "CASCADE_RUN_STATUS_RUNNING",
			WaitingForApproval: false,
		},
		"sub-no-title": {
			ID:                   "sub-no-title",
			Title:                "",
			Status:               "CASCADE_RUN_STATUS_RUNNING",
			ParentConversationID: "parent-main-1",
			WaitingForApproval:   false,
		},
		"sub-own-title": {
			ID:                   "sub-own-title",
			Title:                "Swarm worker",
			Status:               "CASCADE_RUN_STATUS_RUNNING",
			ParentConversationID: "parent-main-1",
			WaitingForApproval:   false,
		},
		"sub-parked": {
			ID:                   "sub-parked",
			Title:                "Parked worker",
			Status:               "CASCADE_RUN_STATUS_RUNNING",
			ParentConversationID: "parent-main-1",
			WaitingForApproval:   false,
		},
		"main-parked": {
			ID:                 "main-parked",
			Title:              "Coordinator",
			Status:             "CASCADE_RUN_STATUS_RUNNING",
			WaitingForApproval: false,
		},
	}
	transcriptData := map[string]agy.TranscriptTailState{
		"sub-parked": {
			Found:         true,
			IsPassiveWait: true,
		},
		"main-parked": {
			Found:         true,
			IsPassiveWait: true,
		},
	}
	h.srv.setLocalInspectorsForTest(
		func() (map[string]agy.LocalConvState, bool) { return localData, true },
		func(id string) (agy.LocalConvState, bool) { v, ok := localData[id]; return v, ok },
		func(id string) agy.TranscriptTailState { return transcriptData[id] },
	)

	// 1) Reconcile tracks running root + running subagents with enriched "子任务 · ..." titles,
	//    while excluding swarm_wait parked root & subagent conversations.
	h.srv.reconcileSessionsOnce()
	snap := h.machine.Snapshot()
	if snap.State != model.StateWorking || len(snap.ActiveSessions) != 3 || len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected working with 3 active (parent + 2 running subagents) and 0 completed, got state=%s active=%+v done=%+v",
			snap.State, snap.ActiveSessions, snap.CompletedTasks)
	}
	titlesByID := map[string]string{}
	for _, s := range snap.ActiveSessions {
		titlesByID[s.ConversationID] = s.LastUserInput
	}
	if titlesByID["parent-main-1"] != "重构状态机" {
		t.Fatalf("unexpected parent title: %q", titlesByID["parent-main-1"])
	}
	if titlesByID["sub-no-title"] != "子任务 · 重构状态机" {
		t.Fatalf("expected empty subagent title enriched from parent, got %q", titlesByID["sub-no-title"])
	}
	if titlesByID["sub-own-title"] != "子任务 · Swarm worker" {
		t.Fatalf("expected subagent own title prefixed with '子任务 · ', got %q", titlesByID["sub-own-title"])
	}
	if _, ok := titlesByID["sub-parked"]; ok {
		t.Fatalf("swarm_wait parked subagent must NOT be active: %+v", titlesByID)
	}
	if _, ok := titlesByID["main-parked"]; ok {
		t.Fatalf("swarm_wait parked root must NOT be active: %+v", titlesByID)
	}

	// 2) Finished subagent (CASCADE_RUN_STATUS_IDLE + terminal transcript) moves cleanly out of
	//    activeSessions into completedTasks immediately (no 4m linger).
	localData["sub-no-title"] = agy.LocalConvState{
		ID:                   "sub-no-title",
		Title:                "",
		Status:               "CASCADE_RUN_STATUS_IDLE",
		ParentConversationID: "parent-main-1",
		WaitingForApproval:   false,
	}
	transcriptData["sub-no-title"] = agy.TranscriptTailState{
		Found:      true,
		IsTerminal: true,
	}
	h.srv.reconcileSessionsOnce()
	snap = h.machine.Snapshot()
	if len(snap.ActiveSessions) != 2 || len(snap.CompletedTasks) != 1 {
		t.Fatalf("expected 2 active / 1 completed after sub-no-title finished, got active=%+v done=%+v",
			snap.ActiveSessions, snap.CompletedTasks)
	}
	if snap.CompletedTasks[0].ConversationID != "sub-no-title" || snap.CompletedTasks[0].Summary != "子任务 · 重构状态机" {
		t.Fatalf("unexpected completed subagent entry: %+v", snap.CompletedTasks[0])
	}

	// 3) Subagent WITH WaitingForApproval=true MUST surface with status="approval", StateApproval,
	//    and "子任务等待审批: " prefix; once resolved & IDLE, transitions to completedTasks cleanly.
	localData["sub-own-title"] = agy.LocalConvState{
		ID:                   "sub-own-title",
		Title:                "Swarm worker",
		Status:               "CASCADE_RUN_STATUS_RUNNING",
		ParentConversationID: "parent-main-1",
		WaitingForApproval:   true,
	}
	transcriptData["sub-own-title"] = agy.TranscriptTailState{
		Found:       true,
		ToolName:    "run_command",
		ToolSummary: "rm -rf build/",
	}
	h.srv.reconcileSessionsOnce()
	snap = h.machine.Snapshot()
	if snap.State != model.StateApproval || snap.PendingApprovals != 1 {
		t.Fatalf("expected StateApproval & PendingApprovals=1 for subagent approval, got state=%s pending=%d",
			snap.State, snap.PendingApprovals)
	}
	var subApr *model.ActiveSession
	for i := range snap.ActiveSessions {
		if snap.ActiveSessions[i].ConversationID == "sub-own-title" {
			subApr = &snap.ActiveSessions[i]
		}
	}
	if subApr == nil || subApr.Status != "approval" || subApr.ApprovalSummary != "子任务等待审批: rm -rf build/" {
		t.Fatalf("expected sub-own-title in approval with prefix, got %+v", subApr)
	}

	localData["sub-own-title"] = agy.LocalConvState{
		ID:                   "sub-own-title",
		Title:                "Swarm worker",
		Status:               "CASCADE_RUN_STATUS_IDLE",
		ParentConversationID: "parent-main-1",
		WaitingForApproval:   false,
	}
	transcriptData["sub-own-title"] = agy.TranscriptTailState{
		Found:      true,
		IsTerminal: true,
	}
	h.srv.reconcileSessionsOnce()
	snap = h.machine.Snapshot()
	if snap.State != model.StateWorking || snap.PendingApprovals != 0 || len(snap.ActiveSessions) != 1 || len(snap.CompletedTasks) != 2 {
		t.Fatalf("expected resolved subagent moved to completedTasks and pet back to StateWorking, got state=%s pending=%d active=%+v done=%+v",
			snap.State, snap.PendingApprovals, snap.ActiveSessions, snap.CompletedTasks)
	}

	// 4) Subagent hooks (SessionStart / PreToolUse / Stop) update activeSessions & completedTasks
	//    with enriched title, do NOT overwrite user bubble, and do NOT trigger Companion Brain TTS on Stop!
	h.machine.AckCompletedTasks()
	h.machine.RemoveSession("parent-main-1")
	h.machine.SetState(model.StateIdle, "", model.EmotionNeutral, 0, "status", 0)
	h.machine.ShowBubble("用户当前气泡", model.EmotionHappy, 8000, "chat")

	localData["sub-hook-1"] = agy.LocalConvState{
		ID:                   "sub-hook-1",
		Title:                "",
		Status:               "CASCADE_RUN_STATUS_RUNNING",
		ParentConversationID: "parent-main-1",
		WaitingForApproval:   false,
	}

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	startResp, err := h.client.Post(h.baseURL+"/api/hooks/SessionStart", "application/json",
		strings.NewReader(`{"conversationId":"sub-hook-1","lastUserInput":""}`))
	if err != nil || startResp.StatusCode != http.StatusOK {
		t.Fatalf("subagent SessionStart failed: err=%v resp=%v", err, startResp)
	}
	startResp.Body.Close()

	snap = h.machine.Snapshot()
	if len(snap.ActiveSessions) != 1 || snap.ActiveSessions[0].ConversationID != "sub-hook-1" || snap.ActiveSessions[0].LastUserInput != "子任务 · 重构状态机" {
		t.Fatalf("expected sub-hook-1 tracked with enriched parent title, got %+v", snap.ActiveSessions)
	}
	if snap.Bubble == nil || snap.Bubble.Text != "用户当前气泡" {
		t.Fatalf("subagent SessionStart must not overwrite existing user bubble, got %+v", snap.Bubble)
	}

	preResp, err := h.client.Post(h.baseURL+"/api/hooks/PreToolUse", "application/json",
		strings.NewReader(`{"conversationId":"sub-hook-1","toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}`))
	if err != nil || preResp.StatusCode != http.StatusOK {
		t.Fatalf("subagent PreToolUse failed: err=%v resp=%v", err, preResp)
	}
	var preOut map[string]any
	_ = json.NewDecoder(preResp.Body).Decode(&preOut)
	preResp.Body.Close()
	if preOut["decision"] != "allow" {
		t.Fatalf("expected subagent PreToolUse decision=allow, got %+v", preOut)
	}

	stopResp, err := h.client.Post(h.baseURL+"/api/hooks/Stop", "application/json",
		strings.NewReader(`{"conversationId":"sub-hook-1","terminationReason":"NO_TOOL_CALL"}`))
	if err != nil || stopResp.StatusCode != http.StatusOK {
		t.Fatalf("subagent Stop failed: err=%v resp=%v", err, stopResp)
	}
	stopResp.Body.Close()

	snap = h.machine.Snapshot()
	if len(snap.ActiveSessions) != 0 || len(snap.CompletedTasks) != 1 {
		t.Fatalf("expected sub-hook-1 completed cleanly, got active=%+v done=%+v", snap.ActiveSessions, snap.CompletedTasks)
	}
	if snap.CompletedTasks[0].ConversationID != "sub-hook-1" || snap.CompletedTasks[0].Summary != "子任务 · 重构状态机" {
		t.Fatalf("expected enriched subagent summary in completedTasks, got %+v", snap.CompletedTasks[0])
	}

	// Give any stray goroutine a moment and verify NO Companion Brain summarization or TTS fired.
	time.Sleep(80 * time.Millisecond)
	if summaryCalls.Load() != 0 {
		t.Fatalf("expected 0 Companion Brain summary calls on subagent Stop, got %d", summaryCalls.Load())
	}

	// 5) Subagent calling swarm_wait in PreToolUse / PostToolUse removes active session and returns allow.
	h.machine.UpsertSession("sub-sw-1", "pro", "/tmp", "edit_file", "子任务 · 重构状态机", "working")
	h.machine.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "status", 0)
	localData["sub-sw-1"] = agy.LocalConvState{
		ID:                   "sub-sw-1",
		Status:               "CASCADE_RUN_STATUS_RUNNING",
		ParentConversationID: "parent-main-1",
	}

	swPre, err := h.client.Post(h.baseURL+"/api/hooks/PreToolUse", "application/json",
		strings.NewReader(`{"conversationId":"sub-sw-1","toolCall":{"name":"swarm_wait","args":{"since":4}}}`))
	if err != nil || swPre.StatusCode != http.StatusOK {
		t.Fatalf("swarm_wait PreToolUse failed: err=%v resp=%v", err, swPre)
	}
	var swOut map[string]any
	_ = json.NewDecoder(swPre.Body).Decode(&swOut)
	swPre.Body.Close()
	if swOut["decision"] != "allow" {
		t.Fatalf("expected swarm_wait PreToolUse decision=allow, got %+v", swOut)
	}
	if snap := h.machine.Snapshot(); len(snap.ActiveSessions) != 0 || snap.State != model.StateIdle {
		t.Fatalf("expected swarm_wait PreToolUse to clear active session & idle, got state=%s sessions=%+v",
			snap.State, snap.ActiveSessions)
	}

	swPost, err := h.client.Post(h.baseURL+"/api/hooks/PostToolUse", "application/json",
		strings.NewReader(`{"conversationId":"sub-sw-1","toolCall":{"name":"swarm_wait"}}`))
	if err != nil || swPost.StatusCode != http.StatusOK {
		t.Fatalf("swarm_wait PostToolUse failed: err=%v resp=%v", err, swPost)
	}
	swPost.Body.Close()
	if snap := h.machine.Snapshot(); len(snap.ActiveSessions) != 0 {
		t.Fatalf("expected swarm_wait PostToolUse not to re-add session, got %+v", snap.ActiveSessions)
	}

	// Verify no spurious subagent TTS audio_play leaked onto SSE during the test.
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.HasPrefix(ap.URL, "/audio/tts-") {
					t.Fatalf("unexpected TTS completion announcement from subagent: %+v", ap)
				}
			}
		default:
			return
		}
	}
}

func TestWatchDispatchedAppTaskWaitsWhileApprovalOrPendingToolActive(t *testing.T) {
	var lsCalls atomic.Int32
	lsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/product.v1.ConversationService/GetConversation" {
			n := lsCalls.Add(1)
			if n == 1 {
				_, _ = w.Write([]byte(`{"conversation":{"id":"watch-apr-1","state":{"runState":"RUN_STATE_RUNNING"}}}`))
			} else {
				_, _ = w.Write([]byte(`{"conversation":{"id":"watch-apr-1","state":{"runState":"RUN_STATE_IDLE","summary":"审批通过并完成部署。"}}}`))
			}
			return
		}
		http.NotFound(w, r)
	}))

	h := newTestHarness(t, nil)
	h.depsDispatcherReplaceForTest(t, lsClient)
	h.srv.watchPollInterval = 15 * time.Millisecond
	h.srv.watchStopGrace = 10 * time.Millisecond

	var waitingApproval atomic.Bool
	var pendingTool atomic.Bool
	waitingApproval.Store(true)
	pendingTool.Store(true)

	h.srv.setLocalInspectorsForTest(
		func() (map[string]agy.LocalConvState, bool) { return nil, false },
		func(id string) (agy.LocalConvState, bool) {
			if id == "watch-apr-1" {
				return agy.LocalConvState{ID: id, WaitingForApproval: waitingApproval.Load()}, true
			}
			return agy.LocalConvState{}, false
		},
		func(id string) agy.TranscriptTailState {
			if id == "watch-apr-1" {
				return agy.TranscriptTailState{Found: true, HasPendingToolCall: pendingTool.Load()}
			}
			return agy.TranscriptTailState{}
		},
	)

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	h.srv.trackDispatchedTask("watch-apr-1", "部署更新", "dispatch_app")

	// While WaitingForApproval is true, watcher MUST NOT complete even though LS returns RUN_STATE_IDLE.
	time.Sleep(80 * time.Millisecond)
	if snap := h.machine.Snapshot(); len(snap.ActiveSessions) != 1 || len(snap.CompletedTasks) != 0 {
		t.Fatalf("watcher prematurely completed while WaitingForApproval=true: active=%+v done=%+v",
			snap.ActiveSessions, snap.CompletedTasks)
	}

	// Clear WaitingForApproval, keep transcript HasPendingToolCall=true: MUST still wait!
	waitingApproval.Store(false)
	time.Sleep(60 * time.Millisecond)
	if snap := h.machine.Snapshot(); len(snap.ActiveSessions) != 1 || len(snap.CompletedTasks) != 0 {
		t.Fatalf("watcher prematurely completed while HasPendingToolCall=true: active=%+v done=%+v",
			snap.ActiveSessions, snap.CompletedTasks)
	}

	// Clear HasPendingToolCall too: watcher should now complete and announce!
	pendingTool.Store(false)
	deadline := time.After(2 * time.Second)
	for {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				_ = json.Unmarshal(ev.Data, &ap)
				if strings.Contains(ap.Text, "审批通过并完成部署") {
					if snap := h.machine.Snapshot(); len(snap.ActiveSessions) != 0 || len(snap.CompletedTasks) != 1 {
						t.Fatalf("expected completed state after approval cleared, got active=%d done=%d",
							len(snap.ActiveSessions), len(snap.CompletedTasks))
					}
					return
				}
			}
		case <-deadline:
			t.Fatal("timed out waiting for watchDispatchedAppTask completion after approval cleared")
		}
	}
}

func TestReconcileAnnotationReadClearsUnreadCompletedTaskAndCapsIdleInterval(t *testing.T) {
	h := newTestHarness(t, nil)

	var annMu sync.Mutex
	annotations := map[string]agy.AnnotationState{
		"conv-unread-1": {Exists: true, LastUserViewTime: time.Now().Add(-5 * time.Minute)},
	}
	h.srv.setLocalInspectorsForTest(
		func() (map[string]agy.LocalConvState, bool) {
			return map[string]agy.LocalConvState{}, true
		},
		func(id string) (agy.LocalConvState, bool) {
			return agy.LocalConvState{}, false
		},
		func(id string) agy.TranscriptTailState {
			return agy.TranscriptTailState{}
		},
	)
	h.srv.setAnnotationInspectorForTest(func(id string) agy.AnnotationState {
		annMu.Lock()
		defer annMu.Unlock()
		return annotations[id]
	})

	// Complete an AGY root session: should stay in CompletedTasks while LastUserViewTime < CompletedAt.
	h.machine.CompleteSessionWithAgent("conv-unread-1", "agy", "Antigravity", "/repo", "排查告警完成", "done")
	h.srv.reconcileSessionsOnce()

	if snap := h.machine.Snapshot(); len(snap.CompletedTasks) != 1 || snap.CompletedTasks[0].ConversationID != "conv-unread-1" {
		t.Fatalf("expected unread AGY task to persist after reconcile, got %+v", snap.CompletedTasks)
	}

	// While unread AGY task exists and idle, nextReconcileInterval must cap at <= 3s for prompt read sync.
	tr := h.srv.getReconcileTracker()
	if got := h.srv.nextReconcileInterval(tr, 10*time.Second, time.Now().Add(time.Minute)); got > defaultReconcileUnreadInterval {
		t.Fatalf("expected idle reconcile interval capped at %v while unread AGY task exists, got %v", defaultReconcileUnreadInterval, got)
	}

	// Simulate user opening the conversation in IDE (blue dot clears -> LastUserViewTime updates >= CompletedAt).
	annMu.Lock()
	annotations["conv-unread-1"] = agy.AnnotationState{
		Exists:           true,
		LastUserViewTime: time.Now().Add(2 * time.Second),
	}
	annMu.Unlock()

	h.srv.reconcileSessionsOnce()
	if snap := h.machine.Snapshot(); len(snap.CompletedTasks) != 0 {
		t.Fatalf("expected AGY task cleared after IDE LastUserViewTime updated, got %+v", snap.CompletedTasks)
	}

	// Once cleared, idle reconcile interval can back off normally to 15s.
	if got := h.srv.nextReconcileInterval(tr, 10*time.Second, time.Now().Add(time.Minute)); got != defaultReconcileMaxIdleInterval {
		t.Fatalf("expected idle reconcile interval to resume backing off to %v after clear, got %v", defaultReconcileMaxIdleInterval, got)
	}
}
