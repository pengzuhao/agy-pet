package agy

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

var (
	testJPEGBytes = []byte{0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0xFF, 0xD9}
	testPNGBytes  = []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D}
)

type mockVisionBackend struct {
	mu             sync.Mutex
	convID         string
	chunks         []string
	visionChunks   []string
	visionErr      error
	lastPrompt     string
	lastImages     []ImageAttachment
	sendVisionHits atomic.Int32
	sendTurnHits   atomic.Int32
}

func (m *mockVisionBackend) SendTurn(_ context.Context, prompt string, onDelta func(delta string)) (string, error) {
	m.sendTurnHits.Add(1)
	m.mu.Lock()
	m.lastPrompt = prompt
	chunks := append([]string(nil), m.chunks...)
	cid := m.convID
	m.mu.Unlock()
	for _, c := range chunks {
		if onDelta != nil {
			onDelta(c)
		}
	}
	return cid, nil
}

func (m *mockVisionBackend) SendVisionTurn(_ context.Context, prompt string, images []ImageAttachment, onDelta func(delta string)) (string, error) {
	m.sendVisionHits.Add(1)
	m.mu.Lock()
	m.lastPrompt = prompt
	m.lastImages = append([]ImageAttachment(nil), images...)
	chunks := append([]string(nil), m.visionChunks...)
	cid := m.convID
	err := m.visionErr
	m.mu.Unlock()
	if err != nil {
		return cid, err
	}
	for _, c := range chunks {
		if onDelta != nil {
			onDelta(c)
		}
	}
	return cid, nil
}

func (m *mockVisionBackend) Close() {}

func TestDetectVisionIntentPositiveNegativeAndTips(t *testing.T) {
	cases := []struct {
		text         string
		wantNeed     bool
		wantSuppress bool
		wantMode     string
		wantHint     string
		wantTipSub   string
	}{
		// Explicit negations -> suppress
		{"不要拍照，直接纯文字告诉我怎么配", false, true, "", "", ""},
		{"别截屏也别开摄像头，回答我就行", false, true, "", "", ""},
		{"不用截图，text only", false, true, "", "", ""},
		// High-confidence camera
		{"帮我拍一下手里的这个水杯", true, false, CaptureModeCamera, "", "中央"},
		{"拍张照看看这瓶配料表上的小字", true, false, CaptureModeCamera, "", "文字"},
		{"用摄像头看看我手上拿的说明书", true, false, CaptureModeCamera, "", "文字"},
		{"举起来给你镜头看看这是什么花", true, false, CaptureModeCamera, "", "光线"},
		// High-confidence screen
		{"截屏看看这是什么情况", true, false, CaptureModeScreen, CaptureTargetFocusedScreen, ""},
		{"帮我看下屏幕上的图表", true, false, CaptureModeScreen, CaptureTargetFocusedScreen, ""},
		{"看这个报错怎么修", true, false, CaptureModeScreen, CaptureTargetActiveWindow, "报错"},
		{"看当前窗口的样式", true, false, CaptureModeScreen, CaptureTargetActiveWindow, ""},
		{"看右边终端的输出", true, false, CaptureModeScreen, CaptureTargetAmbiguous, "选择"},
		{"看左边窗口和副屏对比", true, false, CaptureModeScreen, CaptureTargetAmbiguous, "选择"},
		// Medium-confidence ambiguous -> ask bar
		{"帮我看看这个", true, false, CaptureModeAsk, CaptureTargetAmbiguous, "拍照"},
		{"这玩意是什么", true, false, CaptureModeAsk, CaptureTargetAmbiguous, "截屏"},
		{"帮我瞧瞧", true, false, CaptureModeAsk, CaptureTargetAmbiguous, ""},
		// Plain chat / coding -> no capture
		{"今天天气真好呀", false, false, "", "", ""},
		{"帮我看看这段代码什么意思", false, false, "", "", ""},
		{"帮我把 server.go 里的超时改成 10s", false, false, "", "", ""},
	}
	for _, tc := range cases {
		got := DetectVisionIntent(tc.text)
		if got.NeedCapture != tc.wantNeed || got.SuppressCapture != tc.wantSuppress || got.Mode != tc.wantMode || got.TargetHint != tc.wantHint {
			t.Errorf("DetectVisionIntent(%q) = %+v, want need=%v suppress=%v mode=%q hint=%q",
				tc.text, got, tc.wantNeed, tc.wantSuppress, tc.wantMode, tc.wantHint)
		}
		if tc.wantTipSub != "" && !strings.Contains(got.FramingTip, tc.wantTipSub) {
			t.Errorf("DetectVisionIntent(%q) FramingTip=%q missing %q", tc.text, got.FramingTip, tc.wantTipSub)
		}
	}
}

func TestNormalizeImageMIME(t *testing.T) {
	if mime, ext, ok := NormalizeImageMIME("image/jpeg", testJPEGBytes); !ok || mime != "image/jpeg" || ext != ".jpg" {
		t.Fatalf("expected valid jpeg, got mime=%q ext=%q ok=%v", mime, ext, ok)
	}
	if mime, ext, ok := NormalizeImageMIME("image/png", testPNGBytes); !ok || mime != "image/png" || ext != ".png" {
		t.Fatalf("expected valid png, got mime=%q ext=%q ok=%v", mime, ext, ok)
	}
	if mime, ext, ok := NormalizeImageMIME("", testJPEGBytes); !ok || mime != "image/jpeg" || ext != ".jpg" {
		t.Fatalf("expected autodetected jpeg, got mime=%q ext=%q ok=%v", mime, ext, ok)
	}
	// Mismatched declared mime vs magic bytes -> reject
	if _, _, ok := NormalizeImageMIME("image/png", testJPEGBytes); ok {
		t.Fatal("expected mismatch image/png vs JPEG bytes to fail")
	}
	// Unsupported / garbage bytes -> reject
	if _, _, ok := NormalizeImageMIME("image/jpeg", []byte("NOT_AN_IMAGE")); ok {
		t.Fatal("expected garbage bytes to fail")
	}
	if _, _, ok := NormalizeImageMIME("image/gif", testJPEGBytes); ok {
		t.Fatal("expected unsupported mime to fail")
	}
}

func TestCompanionCaptureTagRoutingAndSuppressTTS(t *testing.T) {
	// 1. Camera tag chunked across deltas: never emitted to TTS onTextDelta.
	cbCam := NewCompanionBrainWithBackend(&mockVisionBackend{
		convID: "conv-cap-cam",
		chunks: []string{"[CAP", "TURE:CAMERA|把标签正", "对镜头]\n", "不该被念出来的文字"},
	})
	defer cbCam.Close()
	var gotRoute, gotPayload string
	var spoken strings.Builder
	reply, err := cbCam.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{Now: time.Now()},
		"帮我看看",
		func(route, dp string) { gotRoute, gotPayload = route, dp },
		func(d string) { spoken.WriteString(d) },
	)
	if err != nil {
		t.Fatalf("ChatWithContext camera tag failed: %v", err)
	}
	if gotRoute != "capture_camera" || gotPayload != "把标签正对镜头" || reply.CaptureMode != CaptureModeCamera || reply.CaptureFramingTip != "把标签正对镜头" {
		t.Fatalf("unexpected camera route: route=%q payload=%q reply=%+v", gotRoute, gotPayload, reply)
	}
	if spoken.Len() != 0 {
		t.Fatalf("capture tag or trailing text leaked to TTS: %q", spoken.String())
	}

	// 2. Screen tag with hint + tip.
	cbScr := NewCompanionBrainWithBackend(&mockVisionBackend{
		convID: "conv-cap-scr",
		chunks: []string{"[CAPTURE:SCREEN|ambiguous|选一下哪块屏]"},
	})
	defer cbScr.Close()
	gotRoute, gotPayload = "", ""
	reply, err = cbScr.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{Now: time.Now()},
		"看看那边的窗口",
		func(route, dp string) { gotRoute, gotPayload = route, dp },
		func(d string) { spoken.WriteString(d) },
	)
	if err != nil || gotRoute != "capture_screen" || reply.CaptureTargetHint != CaptureTargetAmbiguous || reply.CaptureFramingTip != "选一下哪块屏" {
		t.Fatalf("unexpected screen route: err=%v route=%q payload=%q reply=%+v", err, gotRoute, gotPayload, reply)
	}
	if spoken.Len() != 0 {
		t.Fatalf("screen capture tag leaked to TTS: %q", spoken.String())
	}

	// 3. Ask tag.
	cbAsk := NewCompanionBrainWithBackend(&mockVisionBackend{
		convID: "conv-cap-ask",
		chunks: []string{"[CAPTURE_ASK:BOTH|要拍照还是截屏？]"},
	})
	defer cbAsk.Close()
	gotRoute = ""
	reply, err = cbAsk.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{Now: time.Now()},
		"看看这个",
		func(route, dp string) { gotRoute = route },
		func(d string) { spoken.WriteString(d) },
	)
	if err != nil || gotRoute != "capture_ask" || reply.CaptureMode != CaptureModeAsk || reply.CaptureTargetHint != CaptureTargetAmbiguous {
		t.Fatalf("unexpected ask route: err=%v route=%q reply=%+v", err, gotRoute, reply)
	}

	// 4. DisableCaptureRouting omits capture instructions and ignores capture tags.
	mbNoCap := &mockVisionBackend{
		convID: "conv-no-cap",
		chunks: []string{"纯文字回答你。"},
	}
	cbNoCap := NewCompanionBrainWithBackend(mbNoCap)
	defer cbNoCap.Close()
	reply, err = cbNoCap.ChatWithContext(
		context.Background(),
		"persona",
		CompanionContext{DisableCaptureRouting: true, Now: time.Now()},
		"不要拍照告诉我答案",
		func(route, dp string) { gotRoute = route },
		nil,
	)
	if err != nil || gotRoute != "chat" || reply.CaptureMode != "" {
		t.Fatalf("unexpected DisableCaptureRouting outcome: err=%v route=%q reply=%+v", err, gotRoute, reply)
	}
	if strings.Contains(mbNoCap.lastPrompt, "[CAPTURE:CAMERA") {
		t.Fatalf("expected capture routing instructions to be omitted when DisableCaptureRouting=true, prompt=%s", mbNoCap.lastPrompt)
	}
}

func TestDirectLLMVisionPayloadAndFallbackToAGY(t *testing.T) {
	// 1. DirectLLM Vision sends exact OpenAI multimodal payload with pure in-memory base64 data URL.
	var capturedBody []byte
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		capturedBody, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = w.Write([]byte("data: {\"choices\":[{\"delta\":{\"content\":\"[LEVEL:L3]\\n[VOICE] 看到一个红色保温杯。\\n[CARD]\\n## 识别结果\\n红色保温杯\"}}]}\n\n"))
		_, _ = w.Write([]byte("data: [DONE]\n\n"))
	}))
	defer ts.Close()

	directOK := NewDirectLLMBackend(func() model.DirectLLMConfig {
		return model.DirectLLMConfig{Enabled: true, BaseURL: ts.URL, APIKey: "sk-vision", Model: "gpt-4o-mini"}
	}, ts.Client())

	fallback := &mockVisionBackend{
		convID:       "conv-fallback",
		visionChunks: []string{"[VOICE] 这是回退通道看出来的猫猫。"},
	}
	cb := NewCompanionBrainWithBackend(fallback)
	cb.SetDirectLLMBackend(directOK)
	defer cb.Close()

	var degradedReason string
	var streamed strings.Builder
	reply, err := cb.ChatWithImages(
		context.Background(),
		"persona",
		CompanionContext{Now: time.Now()},
		"这是什么",
		[]ImageAttachment{{MIMEType: "image/jpeg", Data: testJPEGBytes}},
		func(r string) { degradedReason = r },
		func(d string) { streamed.WriteString(d) },
	)
	if err != nil {
		t.Fatalf("ChatWithImages direct failed: %v", err)
	}
	if degradedReason != "" || fallback.sendVisionHits.Load() != 0 {
		t.Fatalf("expected direct success without fallback, degraded=%q fallbackHits=%d", degradedReason, fallback.sendVisionHits.Load())
	}
	if reply.Level != "L3" || !reply.HasCard || reply.CardTitle != "识别结果" || !strings.Contains(streamed.String(), "红色保温杯") {
		t.Fatalf("unexpected direct vision reply: %+v stream=%q", reply, streamed.String())
	}
	if strings.Contains(streamed.String(), "[CARD]") {
		t.Fatalf("[CARD] leaked into TTS stream: %q", streamed.String())
	}

	// Verify JSON payload shape: content: [{"type":"text",...},{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,..."}}]
	var reqObj struct {
		Messages []struct {
			Role    string `json:"role"`
			Content []struct {
				Type     string `json:"type"`
				Text     string `json:"text"`
				ImageURL struct {
					URL string `json:"url"`
				} `json:"image_url"`
			} `json:"content"`
		} `json:"messages"`
	}
	if err := json.Unmarshal(capturedBody, &reqObj); err != nil {
		t.Fatalf("unmarshal vision payload failed: %v", err)
	}
	wantURL := "data:image/jpeg;base64," + base64.StdEncoding.EncodeToString(testJPEGBytes)
	if len(reqObj.Messages) != 1 || len(reqObj.Messages[0].Content) != 2 ||
		reqObj.Messages[0].Content[0].Type != "text" ||
		reqObj.Messages[0].Content[1].Type != "image_url" ||
		reqObj.Messages[0].Content[1].ImageURL.URL != wantURL {
		t.Fatalf("unexpected vision request payload: %s", string(capturedBody))
	}

	// Verify vision prompt includes layout preservation, answer distinction, and illegible callout rules.
	var textPrompt string
	for _, part := range reqObj.Messages[0].Content {
		if part.Type == "text" {
			textPrompt = part.Text
		}
	}
	for _, want := range []string{"[ANNOTATIONS]", "box_2d", "correction_box_2d", "correct", "wrong", "unclear", ":::columns", "==", "[[看不清："} {
		if !strings.Contains(textPrompt, want) {
			t.Fatalf("expected vision prompt to contain %q, got:\n%s", want, textPrompt)
		}
	}

	// 2. DirectLLM HTTP 400 -> calls onDegraded and falls back to persistentAGYProcess/VisionCompanionBackend.
	ts400 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "model does not support image_url", http.StatusBadRequest)
	}))
	defer ts400.Close()

	direct400 := NewDirectLLMBackend(func() model.DirectLLMConfig {
		return model.DirectLLMConfig{Enabled: true, BaseURL: ts400.URL, APIKey: "sk-vision", Model: "text-only"}
	}, ts400.Client())
	cb.SetDirectLLMBackend(direct400)

	degradedReason = ""
	streamed.Reset()
	reply, err = cb.ChatWithImages(
		context.Background(),
		"persona",
		CompanionContext{Now: time.Now()},
		"这是什么",
		[]ImageAttachment{{MIMEType: "image/png", Data: testPNGBytes}},
		func(r string) { degradedReason = r },
		func(d string) { streamed.WriteString(d) },
	)
	if err != nil {
		t.Fatalf("ChatWithImages fallback failed: %v", err)
	}
	if degradedReason != "direct_llm_vision_http_400" || fallback.sendVisionHits.Load() != 1 {
		t.Fatalf("expected HTTP 400 degrade fallback, reason=%q hits=%d", degradedReason, fallback.sendVisionHits.Load())
	}
	if !strings.Contains(reply.SpokenText, "猫猫") || !strings.Contains(streamed.String(), "猫猫") {
		t.Fatalf("unexpected fallback vision reply: %+v stream=%q", reply, streamed.String())
	}
}

func TestPersistentAGYProcessVisionTempFile0600AndCleanup(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix shell fake agy binary test")
	}
	tmpDir := t.TempDir()
	t.Setenv("TMPDIR", tmpDir)

	recordFile := filepath.Join(tmpDir, "recorded.txt")
	fakeAGY := filepath.Join(tmpDir, "fake-agy-vision.sh")
	script := fmt.Sprintf(`#!/bin/sh
IFS= read -r line
path=$(printf '%%s' "$line" | sed -n 's/.*- 图片 1: \([^\\]*\).*/\1/p')
mode=$(stat -f '%%Lp' "$path" 2>/dev/null || stat -c '%%a' "$path" 2>/dev/null)
size=$(wc -c < "$path" | tr -d ' ')
printf 'path=%%s\nmode=%%s\nsize=%%s\n' "$path" "$mode" "$size" > %q
printf '{"event":"step_update","step_update":{"conversation_id":"conv-vis-1","step_type":"agent_response","text_delta":"看清楚了，是测试图。"}}\n'
printf '{"event":"result","result":{"conversation_id":"conv-vis-1","status":"OK"}}\n'
`, recordFile)
	if err := os.WriteFile(fakeAGY, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	proc := newPersistentAGYProcess(fakeAGY, nil)
	defer proc.Close()

	var out strings.Builder
	convID, err := proc.SendVisionTurn(
		context.Background(),
		"帮我看看这张图",
		[]ImageAttachment{{MIMEType: "image/jpeg", Data: testJPEGBytes}},
		func(d string) { out.WriteString(d) },
	)
	if err != nil {
		t.Fatalf("SendVisionTurn failed: %v", err)
	}
	if convID != "conv-vis-1" || out.String() != "看清楚了，是测试图。" {
		t.Fatalf("unexpected SendVisionTurn result: convID=%q out=%q", convID, out.String())
	}

	recBytes, err := os.ReadFile(recordFile)
	if err != nil {
		t.Fatalf("failed reading recorded temp file info: %v", err)
	}
	rec := string(recBytes)
	if !strings.Contains(rec, "mode=600") {
		t.Fatalf("expected temp capture file mode 600, got:\n%s", rec)
	}
	if !strings.Contains(rec, fmt.Sprintf("size=%d", len(testJPEGBytes))) {
		t.Fatalf("expected temp capture file size %d, got:\n%s", len(testJPEGBytes), rec)
	}
	for _, line := range strings.Split(rec, "\n") {
		if strings.HasPrefix(line, "path=") {
			capPath := strings.TrimPrefix(line, "path=")
			if _, statErr := os.Stat(capPath); !os.IsNotExist(statErr) {
				t.Fatalf("expected temp capture file %q to be deleted after SendVisionTurn, statErr=%v", capPath, statErr)
			}
		}
	}

	// Verify stale capture cleanup removes leftover agy-pet-cap-*.jpg/.png and ignores unrelated files.
	staleJPG := filepath.Join(tmpDir, "agy-pet-cap-stale-1.jpg")
	stalePNG := filepath.Join(tmpDir, "agy-pet-cap-stale-2.png")
	keepFile := filepath.Join(tmpDir, "other-file.jpg")
	_ = os.WriteFile(staleJPG, testJPEGBytes, 0o600)
	_ = os.WriteFile(stalePNG, testPNGBytes, 0o600)
	_ = os.WriteFile(keepFile, bytes.Repeat([]byte("x"), 8), 0o600)

	removed := CleanupStaleCaptureTempFiles()
	if removed != 2 {
		t.Fatalf("expected 2 stale files removed, got %d", removed)
	}
	if _, err := os.Stat(staleJPG); !os.IsNotExist(err) {
		t.Fatalf("expected %s removed", staleJPG)
	}
	if _, err := os.Stat(stalePNG); !os.IsNotExist(err) {
		t.Fatalf("expected %s removed", stalePNG)
	}
	if _, err := os.Stat(keepFile); err != nil {
		t.Fatalf("expected unrelated file %s preserved, err=%v", keepFile, err)
	}
}

func TestPersistentAGYProcessVisionCancelRemovesTempFile(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix shell fake agy binary test")
	}
	tmpDir := t.TempDir()
	t.Setenv("TMPDIR", tmpDir)

	pathFile := filepath.Join(tmpDir, "cap-path.txt")
	readyFile := filepath.Join(tmpDir, "ready")
	fakeAGY := filepath.Join(tmpDir, "fake-agy-hang.sh")
	script := fmt.Sprintf(`#!/bin/sh
IFS= read -r line
path=$(printf '%%s' "$line" | sed -n 's/.*- 图片 1: \([^\\]*\).*/\1/p')
printf '%%s' "$path" > %q
printf 'ok' > %q
sleep 30
`, pathFile, readyFile)
	if err := os.WriteFile(fakeAGY, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	proc := newPersistentAGYProcess(fakeAGY, nil)
	defer proc.Close()

	ctx, cancel := context.WithCancel(context.Background())
	errCh := make(chan error, 1)
	go func() {
		_, err := proc.SendVisionTurn(ctx, "看这个", []ImageAttachment{{MIMEType: "image/png", Data: testPNGBytes}}, nil)
		errCh <- err
	}()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := os.Stat(readyFile); err == nil {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	cancel()

	select {
	case err := <-errCh:
		if err == nil {
			t.Fatal("expected cancellation error")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("SendVisionTurn did not abort promptly on ctx.Cancel()")
	}

	capPathBytes, err := os.ReadFile(pathFile)
	if err != nil {
		t.Fatalf("read cap path file: %v", err)
	}
	capPath := strings.TrimSpace(string(capPathBytes))
	if capPath == "" {
		t.Fatal("captured empty temp path")
	}
	if _, err := os.Stat(capPath); !os.IsNotExist(err) {
		t.Fatalf("expected temp capture file %q deleted on cancel, err=%v", capPath, err)
	}
}

func TestParseDualTrackAnnotationsAndSuppressTTS(t *testing.T) {
	var spoken strings.Builder
	ds := newDualTrackStreamer(false, func(d string) { spoken.WriteString(d) })
	ds.Emit("[VOICE] 我帮你把题答好标在原图上啦。")
	ds.Emit("\n[ANN")
	ds.Emit("OTATIONS]\n```json\n{\"title\":\"一年级口算\",\"annotations\":[")
	ds.Emit("{\"kind\":\"answer\",\"text\":\"14\",\"box_2d\":[-10,825,392,1020],\"note\":\"9+5=14\"},")
	ds.Emit("{\"kind\":\"correct\",\"text\":\"\",\"box_2d\":[500,560,530,590],\"note\":\"答对了\"},")
	ds.Emit("{\"kind\":\"right\",\"text\":\"对\",\"box_2d\":[540,560,570,590]},")
	ds.Emit("{\"kind\":\"wrong\",\"text\":\"16\",\"box_2d\":[580,560,610,590],\"correction_box_2d\":[578,600,612,645],\"note\":\"写成15了\"},")
	ds.Emit("{\"kind\":\"incorrect\",\"text\":\"12\",\"box_2d\":[620,560,650,590],\"correction_box_2d\":[600,600,590,640]},")
	ds.Emit("{\"kind\":\"unclear\",\"text\":\"看不清：右下角太糊\",\"box2d\":[700,600,820,900]},")
	ds.Emit("{\"kind\":\"answer\",\"text\":\"invalid\",\"box_2d\":[500,500,400,600]}")
	ds.Emit("]}\n```")

	parsed, spokenFinal := ds.Finalize()
	if strings.Contains(spoken.String(), "ANNOTATIONS") || strings.Contains(spoken.String(), "box_2d") {
		t.Fatalf("JSON leaked into TTS stream: %q", spoken.String())
	}
	if !strings.Contains(spokenFinal, "原图上") {
		t.Fatalf("unexpected spokenFinal: %q", spokenFinal)
	}
	if parsed.RenderMode != "annotated_image" || !parsed.HasCard || parsed.CardTitle != "一年级口算" {
		t.Fatalf("unexpected parsed metadata: %+v", parsed)
	}
	if len(parsed.Annotations) != 6 {
		t.Fatalf("expected 6 valid annotations (invalid box filtered), got %d: %+v", len(parsed.Annotations), parsed.Annotations)
	}
	if parsed.Annotations[0].Box2D != [4]int{0, 825, 392, 1000} {
		t.Fatalf("expected clamped coordinates [0,825,392,1000], got %v", parsed.Annotations[0].Box2D)
	}
	if parsed.Annotations[1].Kind != "correct" || parsed.Annotations[1].Text != "✓" {
		t.Fatalf("expected empty correct text to default to ✓, got %+v", parsed.Annotations[1])
	}
	if parsed.Annotations[2].Kind != "correct" {
		t.Fatalf("expected right alias normalized to correct, got %+v", parsed.Annotations[2])
	}
	if parsed.Annotations[3].Kind != "wrong" || parsed.Annotations[3].CorrectionBox2D == nil || *parsed.Annotations[3].CorrectionBox2D != [4]int{578, 600, 612, 645} {
		t.Fatalf("expected wrong with valid correction_box_2d, got %+v", parsed.Annotations[3])
	}
	if parsed.Annotations[4].Kind != "wrong" || parsed.Annotations[4].CorrectionBox2D != nil {
		t.Fatalf("expected incorrect alias normalized to wrong and invalid correction_box_2d dropped, got %+v", parsed.Annotations[4])
	}
	if parsed.Annotations[5].Kind != "unclear" || parsed.Annotations[5].Box2D != [4]int{700, 600, 820, 900} {
		t.Fatalf("unexpected unclear annotation: %+v", parsed.Annotations[5])
	}
}

func TestCompanionBrainDedicatedVisionModelCandidates(t *testing.T) {
	cb := NewCompanionBrain("agy", 10*time.Minute)
	defer cb.Close()

	chatProc, ok := cb.backend.(*persistentAGYProcess)
	if !ok {
		t.Fatalf("expected persistentAGYProcess chat backend, got %T", cb.backend)
	}
	visProc, ok := cb.visionBackend.(*persistentAGYProcess)
	if !ok {
		t.Fatalf("expected persistentAGYProcess vision backend, got %T", cb.visionBackend)
	}
	if chatProc.EffectiveModel() != "gemini-helium-low" {
		t.Fatalf("expected chat backend default gemini-helium-low, got %q", chatProc.EffectiveModel())
	}
	if visProc.EffectiveModel() != "gemini-4-neon-low" {
		t.Fatalf("expected vision backend default gemini-4-neon-low, got %q", visProc.EffectiveModel())
	}
	cb.SetPreferredModel("custom-model")
	if chatProc.PreferredModel() != "custom-model" || visProc.PreferredModel() != "custom-model" {
		t.Fatalf("expected SetPreferredModel to propagate to both backends: chat=%q vis=%q", chatProc.PreferredModel(), visProc.PreferredModel())
	}
}
