package server

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voiceprovider"
)

func attachTestVoiceWSClient(t *testing.T, h *testHarness) (net.Conn, *bufio.Reader) {
	t.Helper()
	serverConn, clientConn := net.Pipe()
	t.Cleanup(func() {
		_ = clientConn.Close()
		_ = serverConn.Close()
	})
	go h.srv.serveVoiceWSConn(serverConn, nil)

	br := bufio.NewReader(clientConn)
	_ = clientConn.SetDeadline(time.Now().Add(5 * time.Second))
	op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
	if err != nil || op != wsOpText || !strings.Contains(string(payload), `"type":"hello"`) {
		t.Fatalf("expected hello frame, got op=%d payload=%q err=%v", op, string(payload), err)
	}
	return clientConn, br
}

func swapHarnessTTSClient(h *testHarness, baseURL string, client *http.Client) {
	h.ttsMgr.Close()
	h.ttsMgr = tts.NewManager(tts.Options{
		BaseURL:      baseURL,
		RepoRoot:     h.repoRoot,
		CfgStore:     h.srv.deps.ConfigStore,
		HTTPClient:   client,
		DisableSpawn: true,
	})
	h.srv.deps.TTS = h.ttsMgr
	h.srv.deps.VoiceProviders = voiceprovider.NewRegistry(h.srv.deps.ConfigStore, h.ttsMgr, nil)
}

func TestReportWSSingleClauseBufferedFullPCMAndSafeFrameCount(t *testing.T) {
	h := newTestHarness(t, nil)

	// 25 seconds of 24kHz mono PCM16 = 1,200,000 bytes, delivered upstream in ~293 tiny 4096-byte
	// chunks (which would overflow wsClientSendQueue=256 if forwarded unbuffered).
	const (
		halfBytes     = 600000
		totalPCMBytes = halfBytes * 2
		upstreamChunk = 4096
	)
	var streamCalls atomic.Int32
	var receivedTexts []string
	var textMu sync.Mutex

	firstHalfSent := make(chan struct{})
	releaseSecondHalf := make(chan struct{})
	var secondHalfOnce sync.Once
	releaseSecond := func() { secondHalfOnce.Do(func() { close(releaseSecondHalf) }) }
	defer releaseSecond()

	rt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch r.URL.Path {
		case "/health":
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": []string{"application/json"}},
				Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
			}, nil
		case "/synthesize/stream":
			var reqBody struct {
				Text string `json:"text"`
			}
			_ = json.NewDecoder(r.Body).Decode(&reqBody)
			textMu.Lock()
			receivedTexts = append(receivedTexts, reqBody.Text)
			textMu.Unlock()
			streamCalls.Add(1)

			pr, pw := io.Pipe()
			go func() {
				defer pw.Close()
				chunk := bytes.Repeat([]byte{0x12, 0x34}, upstreamChunk/2)
				writeBytes := func(n int) bool {
					rem := n
					for rem > 0 {
						step := len(chunk)
						if step > rem {
							step = rem
						}
						if _, err := pw.Write(chunk[:step]); err != nil {
							return false
						}
						rem -= step
					}
					return true
				}
				if !writeBytes(halfBytes) {
					return
				}
				close(firstHalfSent)
				select {
				case <-r.Context().Done():
					return
				case <-releaseSecondHalf:
				}
				_ = writeBytes(halfBytes)
			}()

			hdr := make(http.Header)
			hdr.Set("X-Audio-Sample-Rate", "24000")
			hdr.Set("X-Audio-Channels", "1")
			hdr.Set("X-Audio-Bits", "16")
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     hdr,
				Body:       pr,
			}, nil
		case "/cancel", "/shutdown":
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     make(http.Header),
				Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
			}, nil
		default:
			return &http.Response{
				StatusCode: http.StatusNotFound,
				Header:     make(http.Header),
				Body:       io.NopCloser(strings.NewReader("not found")),
			}, nil
		}
	})
	swapHarnessTTSClient(h, "http://mock-report-single.local", &http.Client{Transport: rt})

	clientConn, br := attachTestVoiceWSClient(t, h)

	// Typical 3-sentence report <= 90 runes must NOT be over-split into 3 TTS requests.
	reportText := "主人，后台任务已经全部搞定啦！一共修复了三个配置超时问题，还补齐了回归测试。现在所有检查项都绿了哦。"
	if rc := utf8.RuneCountInString(reportText); rc > 90 || rc < 45 {
		t.Fatalf("unexpected fixture length: %d", rc)
	}

	speakDone := make(chan struct{})
	go func() {
		defer close(speakDone)
		h.srv.speakTaskReport("coder", false, true, "", "", reportText, model.EmotionHappy, model.StateIdle, 0)
	}()

	// Wait until upstream has streamed the entire first half (600KB), then confirm NOTHING
	// has been emitted to WS yet (full clause PCM buffering before stream_tts_start).
	select {
	case <-firstHalfSent:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for first half of PCM synthesis")
	}

	_ = clientConn.SetReadDeadline(time.Now().Add(80 * time.Millisecond))
	if op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes); err == nil {
		t.Fatalf("expected ZERO WS frames before full report clause finishes buffering, got op=%d len=%d payload=%q", op, len(payload), string(payload))
	}

	// Release second half of synthesis and read all frames emitted for the report.
	_ = clientConn.SetReadDeadline(time.Now().Add(5 * time.Second))
	releaseSecond()

	startCount := 0
	endCount := 0
	pcmFrames := 0
	pcmTotalBytes := 0
	sawStartBeforePCM := false

	for endCount == 0 {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("ReadWSFrame failed (starts=%d pcmFrames=%d bytes=%d): %v", startCount, pcmFrames, pcmTotalBytes, err)
		}
		switch op {
		case wsOpBinary:
			if startCount == 0 {
				t.Fatal("received binary PCM frame before stream_tts_start")
			}
			if len(payload)%2 != 0 {
				t.Fatalf("binary PCM frame length %d is not Int16 even-aligned", len(payload))
			}
			if len(payload) > reportWSPCMChunkBytes {
				t.Fatalf("binary PCM frame length %d exceeds reportWSPCMChunkBytes=%d", len(payload), reportWSPCMChunkBytes)
			}
			pcmFrames++
			pcmTotalBytes += len(payload)
		case wsOpText:
			var msg map[string]any
			if err := json.Unmarshal(payload, &msg); err != nil {
				continue
			}
			switch msg["type"] {
			case "stream_tts_start":
				startCount++
				if pcmFrames == 0 {
					sawStartBeforePCM = true
				}
				if msg["kind"] != "report" {
					t.Fatalf("expected kind=report, got %v", msg["kind"])
				}
				if interrupt, _ := msg["interrupt"].(bool); !interrupt {
					t.Fatalf("expected interrupt=true on first clause, got %v", msg["interrupt"])
				}
			case "stream_tts_end":
				endCount++
				if interrupted, _ := msg["interrupted"].(bool); interrupted {
					t.Fatalf("expected interrupted=false on completed report, got %+v", msg)
				}
				if gotBytes, _ := msg["bytes"].(float64); int(gotBytes) != totalPCMBytes {
					t.Fatalf("stream_tts_end bytes=%v, want %d", msg["bytes"], totalPCMBytes)
				}
			}
		}
	}

	if calls := streamCalls.Load(); calls != 1 {
		t.Fatalf("expected single /synthesize/stream call for <=90-rune report, got %d (%v)", calls, receivedTexts)
	}
	if startCount != 1 || !sawStartBeforePCM {
		t.Fatalf("expected 1 stream_tts_start before PCM, got startCount=%d sawStartBeforePCM=%v", startCount, sawStartBeforePCM)
	}
	if pcmTotalBytes != totalPCMBytes {
		t.Fatalf("received %d PCM bytes, want %d", pcmTotalBytes, totalPCMBytes)
	}
	// 1,200,000 bytes / 32768 = 37 frames (safely <= 45 and far below wsClientSendQueue=256).
	if pcmFrames == 0 || pcmFrames > 45 {
		t.Fatalf("expected safe frame count in [1, 45] for 25s report PCM, got %d frames", pcmFrames)
	}
	if !h.srv.voiceWS.HasClients() {
		t.Fatal("WS client was unexpectedly evicted during buffered report PCM flush")
	}

	// Verify recordHoldFrom anchored audioDoneAt at actual playback start (25s hold still active),
	// then cancel cleanly so the test finishes immediately without sleeping 25s.
	select {
	case <-speakDone:
		t.Fatal("expected speakTaskReport to hold speaking state for playback duration after stream_tts_start")
	case <-time.After(40 * time.Millisecond):
	}
	h.srv.cancelVoiceTurn()
	select {
	case <-speakDone:
	case <-time.After(2 * time.Second):
		t.Fatal("speakTaskReport did not exit promptly after cancelVoiceTurn")
	}
}

func TestReportWSMultiClausePrefetchesNextClauseWhileDeliveringCurrent(t *testing.T) {
	h := newTestHarness(t, nil)

	const clausePCMBytes = 4800 // 100ms @ 24kHz mono PCM16
	var callNum atomic.Int32
	clause2Started := make(chan struct{})
	releaseClause2 := make(chan struct{})
	var releaseOnce sync.Once
	unlockClause2 := func() { releaseOnce.Do(func() { close(releaseClause2) }) }
	defer unlockClause2()

	rt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch r.URL.Path {
		case "/health":
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": []string{"application/json"}},
				Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
			}, nil
		case "/synthesize/stream":
			n := callNum.Add(1)
			pr, pw := io.Pipe()
			go func() {
				defer pw.Close()
				if n == 1 {
					_, _ = pw.Write(bytes.Repeat([]byte{0x11, 0x22}, clausePCMBytes/2))
					return
				}
				if n == 2 {
					close(clause2Started)
					select {
					case <-r.Context().Done():
						return
					case <-releaseClause2:
					}
					_, _ = pw.Write(bytes.Repeat([]byte{0x33, 0x44}, clausePCMBytes/2))
				}
			}()
			hdr := make(http.Header)
			hdr.Set("X-Audio-Sample-Rate", "24000")
			hdr.Set("X-Audio-Channels", "1")
			hdr.Set("X-Audio-Bits", "16")
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     hdr,
				Body:       pr,
			}, nil
		case "/cancel", "/shutdown":
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     make(http.Header),
				Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
			}, nil
		default:
			return &http.Response{
				StatusCode: http.StatusNotFound,
				Header:     make(http.Header),
				Body:       io.NopCloser(strings.NewReader("not found")),
			}, nil
		}
	})
	swapHarnessTTSClient(h, "http://mock-report-prefetch.local", &http.Client{Transport: rt})

	_, br := attachTestVoiceWSClient(t, h)

	// Multi-sentence report > 90 runes -> splits cleanly into 2 clauses.
	longReport := "主人，这次后台全量重构和回归验证都已经顺利完成了！" +
		"我先排查并修复了播报切分过细导致的停顿和断流问题，接着把整段音频缓冲和下一段预合成链路也补齐了。" +
		"刚才跑完了全部四十二个自动化单元测试，目前零报错零警告，你可以随时验收啦。"
	if rc := utf8.RuneCountInString(longReport); rc <= 90 {
		t.Fatalf("expected >90 rune report fixture, got %d", rc)
	}

	speakDone := make(chan struct{})
	go func() {
		defer close(speakDone)
		h.srv.speakTaskReport("coder", false, true, "", "", longReport, model.EmotionHappy, model.StateIdle, 0)
	}()

	// Before the client even reads Clause 1's stream_tts_start / PCM frames from net.Pipe,
	// Clause 2 MUST ALREADY have started prefetching in the background!
	select {
	case <-clause2Started:
	case <-time.After(3 * time.Second):
		t.Fatal("expected clause 2 synthesis to prefetch while clause 1 is being delivered")
	}

	// Read Clause 1 stream_tts_start + PCM while Clause 2 is still gated in synthesis.
	gotStart1 := false
	gotPCM1 := false
	for !(gotStart1 && gotPCM1) {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("reading clause 1 frames failed: %v", err)
		}
		if op == wsOpBinary {
			if len(payload) == clausePCMBytes && payload[0] == 0x11 {
				gotPCM1 = true
			}
			continue
		}
		if op == wsOpText {
			var msg map[string]any
			if err := json.Unmarshal(payload, &msg); err == nil && msg["type"] == "stream_tts_start" {
				if interrupt, _ := msg["interrupt"].(bool); !interrupt {
					t.Fatalf("expected clause 1 interrupt=true, got %+v", msg)
				}
				gotStart1 = true
			}
		}
	}

	// Now release Clause 2 and verify Clause 2 stream_tts_start (interrupt=false), PCM, single stream_tts_end, and voice_turn_done.
	unlockClause2()

	gotStart2 := false
	gotPCM2 := false
	endCount := 0
	gotTurnDone := false
	for !gotTurnDone {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("reading clause 2 frames failed (s2=%v p2=%v end=%d): %v", gotStart2, gotPCM2, endCount, err)
		}
		if op == wsOpBinary {
			if len(payload) == clausePCMBytes && payload[0] == 0x33 {
				gotPCM2 = true
			}
			continue
		}
		if op != wsOpText {
			continue
		}
		var msg map[string]any
		if err := json.Unmarshal(payload, &msg); err != nil {
			continue
		}
		switch msg["type"] {
		case "stream_tts_start":
			if interrupt, _ := msg["interrupt"].(bool); interrupt {
				t.Fatalf("expected clause 2 interrupt=false, got %+v", msg)
			}
			gotStart2 = true
		case "stream_tts_end":
			endCount++
			if gotBytes, _ := msg["bytes"].(float64); int(gotBytes) != clausePCMBytes*2 {
				t.Fatalf("stream_tts_end bytes=%v, want %d", msg["bytes"], clausePCMBytes*2)
			}
		case "voice_turn_done":
			gotTurnDone = true
		}
	}

	if !gotStart2 || !gotPCM2 || endCount != 1 {
		t.Fatalf("unexpected clause 2 result: start2=%v pcm2=%v endCount=%d", gotStart2, gotPCM2, endCount)
	}
	if calls := callNum.Load(); calls != 2 {
		t.Fatalf("expected 2 /synthesize/stream calls for 2-clause report, got %d", calls)
	}
	select {
	case <-speakDone:
	case <-time.After(3 * time.Second):
		t.Fatal("speakTaskReport did not finish cleanly after 2-clause report")
	}
}

func TestReportWSBargeInMidReportStopsWithoutStaleAudio(t *testing.T) {
	t.Run("BargeInBeforeFirstClauseFinishesBufferingEmitsZeroStartOrPCM", func(t *testing.T) {
		h := newTestHarness(t, nil)

		partialWritten := make(chan struct{})
		streamCanceled := make(chan struct{})

		rt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
			switch r.URL.Path {
			case "/health":
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     http.Header{"Content-Type": []string{"application/json"}},
					Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
				}, nil
			case "/synthesize/stream":
				pr, pw := io.Pipe()
				go func() {
					defer pw.Close()
					_, _ = pw.Write(bytes.Repeat([]byte{0xAA, 0xBB}, 2048))
					close(partialWritten)
					<-r.Context().Done()
					close(streamCanceled)
				}()
				hdr := make(http.Header)
				hdr.Set("X-Audio-Sample-Rate", "24000")
				hdr.Set("X-Audio-Channels", "1")
				hdr.Set("X-Audio-Bits", "16")
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     hdr,
					Body:       pr,
				}, nil
			case "/cancel", "/shutdown":
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     make(http.Header),
					Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
				}, nil
			default:
				return &http.Response{
					StatusCode: http.StatusNotFound,
					Header:     make(http.Header),
					Body:       io.NopCloser(strings.NewReader("not found")),
				}, nil
			}
		})
		swapHarnessTTSClient(h, "http://mock-report-bargein1.local", &http.Client{Transport: rt})

		clientConn, br := attachTestVoiceWSClient(t, h)

		speakDone := make(chan struct{})
		go func() {
			defer close(speakDone)
			h.srv.speakTaskReport("coder", false, true, "", "", "主人，后台任务已经完成了，详情我给你汇报一下。", model.EmotionHappy, model.StateIdle, 0)
		}()

		select {
		case <-partialWritten:
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for partial PCM chunk write")
		}

		activeGen := h.srv.voiceGen.Load()
		h.srv.performBargeIn(activeGen, 0, 0, "")

		select {
		case <-streamCanceled:
		case <-time.After(2 * time.Second):
			t.Fatal("expected in-flight report synthesis request to be cancelled on barge-in")
		}
		select {
		case <-speakDone:
		case <-time.After(2 * time.Second):
			t.Fatal("speakTaskReport did not exit promptly after barge-in")
		}

		// Drain WS frames: must receive audio_stop and ZERO stream_tts_start / PCM / stream_tts_end.
		gotStop := false
		_ = clientConn.SetReadDeadline(time.Now().Add(150 * time.Millisecond))
		for {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				break
			}
			if op == wsOpBinary {
				t.Fatalf("received stale binary PCM frame (%d bytes) after mid-buffer barge-in", len(payload))
			}
			if op != wsOpText {
				continue
			}
			var msg map[string]any
			if err := json.Unmarshal(payload, &msg); err != nil {
				continue
			}
			switch msg["type"] {
			case "stream_tts_start", "stream_tts_end":
				t.Fatalf("must not emit %v after barge-in before playback started: %+v", msg["type"], msg)
			case "audio_stop":
				gotStop = true
			}
		}
		if !gotStop {
			t.Fatal("expected audio_stop frame after barge-in")
		}
	})

	t.Run("BargeInWhileClause2PrefetchingCancelsPrefetchAndMarksInterrupted", func(t *testing.T) {
		h := newTestHarness(t, nil)

		var callNum atomic.Int32
		clause2InFlight := make(chan struct{})
		clause2Canceled := make(chan struct{})

		rt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
			switch r.URL.Path {
			case "/health":
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     http.Header{"Content-Type": []string{"application/json"}},
					Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
				}, nil
			case "/synthesize/stream":
				n := callNum.Add(1)
				pr, pw := io.Pipe()
				go func() {
					defer pw.Close()
					if n == 1 {
						_, _ = pw.Write(bytes.Repeat([]byte{0x11, 0x22}, 2400))
						return
					}
					_, _ = pw.Write(bytes.Repeat([]byte{0x99, 0x88}, 1024))
					close(clause2InFlight)
					<-r.Context().Done()
					close(clause2Canceled)
				}()
				hdr := make(http.Header)
				hdr.Set("X-Audio-Sample-Rate", "24000")
				hdr.Set("X-Audio-Channels", "1")
				hdr.Set("X-Audio-Bits", "16")
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     hdr,
					Body:       pr,
				}, nil
			case "/cancel", "/shutdown":
				return &http.Response{
					StatusCode: http.StatusOK,
					Header:     make(http.Header),
					Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
				}, nil
			default:
				return &http.Response{
					StatusCode: http.StatusNotFound,
					Header:     make(http.Header),
					Body:       io.NopCloser(strings.NewReader("not found")),
				}, nil
			}
		})
		swapHarnessTTSClient(h, "http://mock-report-bargein2.local", &http.Client{Transport: rt})

		clientConn, br := attachTestVoiceWSClient(t, h)

		longReport := "主人，这次后台全量重构和回归验证都已经顺利完成了！" +
			"我先排查并修复了播报切分过细导致的停顿和断流问题，接着把整段音频缓冲和下一段预合成链路也补齐了。" +
			"刚才跑完了全部四十二个自动化单元测试，目前零报错零警告，你可以随时验收啦。"

		speakDone := make(chan struct{})
		go func() {
			defer close(speakDone)
			h.srv.speakTaskReport("coder", false, true, "", "", longReport, model.EmotionHappy, model.StateIdle, 0)
		}()

		// Wait until Clause 1 is received by client AND Clause 2 prefetch is in-flight.
		gotStart1, gotPCM1 := false, false
		for !(gotStart1 && gotPCM1) {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				t.Fatalf("reading clause 1 failed: %v", err)
			}
			if op == wsOpBinary && len(payload) > 0 && payload[0] == 0x11 {
				gotPCM1 = true
			} else if op == wsOpText && strings.Contains(string(payload), `"type":"stream_tts_start"`) {
				gotStart1 = true
			}
		}
		select {
		case <-clause2InFlight:
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for clause 2 prefetch to start")
		}

		activeGen := h.srv.voiceGen.Load()
		h.srv.performBargeIn(activeGen, 40, 2, "")

		select {
		case <-clause2Canceled:
		case <-time.After(2 * time.Second):
			t.Fatal("expected prefetched clause 2 request to be cancelled on barge-in")
		}
		select {
		case <-speakDone:
		case <-time.After(2 * time.Second):
			t.Fatal("speakTaskReport did not exit promptly after mid-report barge-in")
		}

		gotStop := false
		gotEndInterrupted := false
		_ = clientConn.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
		for {
			op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
			if err != nil {
				break
			}
			if op == wsOpBinary {
				if len(payload) > 0 && payload[0] == 0x99 {
					t.Fatal("received stale clause 2 PCM after barge-in")
				}
				continue
			}
			if op != wsOpText {
				continue
			}
			var msg map[string]any
			if err := json.Unmarshal(payload, &msg); err != nil {
				continue
			}
			switch msg["type"] {
			case "stream_tts_start":
				t.Fatalf("must not emit clause 2 stream_tts_start after barge-in: %+v", msg)
			case "audio_stop":
				gotStop = true
			case "stream_tts_end":
				if interrupted, _ := msg["interrupted"].(bool); !interrupted {
					t.Fatalf("expected stream_tts_end interrupted=true, got %+v", msg)
				}
				gotEndInterrupted = true
			}
		}
		if !gotStop || !gotEndInterrupted {
			t.Fatalf("expected audio_stop and interrupted stream_tts_end, got stop=%v endInterrupted=%v", gotStop, gotEndInterrupted)
		}
	})
}

func TestReportWSStreamErrorFallsBackCleanlyToCachedWAV(t *testing.T) {
	h := newTestHarness(t, nil)

	fallbackWav := buildValidPCMWav(120 * time.Millisecond)
	var streamAttempts atomic.Int32
	var synthAttempts atomic.Int32

	ttsClient := inMemClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/synthesize/stream":
			streamAttempts.Add(1)
			http.Error(w, "stream backend unavailable", http.StatusInternalServerError)
		case "/synthesize":
			synthAttempts.Add(1)
			w.Header().Set("Content-Type", "audio/wav")
			_, _ = w.Write(fallbackWav)
		case "/cancel", "/shutdown":
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))
	swapHarnessTTSClient(h, "http://mock-report-fallback.local", ttsClient)

	_, br := attachTestVoiceWSClient(t, h)
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	reportText := "主人，任务执行完毕，但流式通道异常时应自动降级到缓存音频播报。"
	speakDone := make(chan struct{})
	go func() {
		defer close(speakDone)
		h.srv.speakTaskReport("coder", false, true, "", "", reportText, model.EmotionHappy, model.StateIdle, 0)
	}()

	// SSE must receive fallback audio_play with kind="report" and cached WAV URL.
	gotAudioPlay := false
	deadline := time.After(3 * time.Second)
	for !gotAudioPlay {
		select {
		case ev := <-sseCh:
			if ev.Type == "audio_play" {
				var ap model.AudioPlayEvent
				if err := json.Unmarshal(ev.Data, &ap); err != nil {
					t.Fatalf("unmarshal audio_play: %v", err)
				}
				if ap.Kind != "report" || !ap.Interrupt || !strings.HasPrefix(ap.URL, "/audio/tts-") || ap.Gen <= 0 {
					t.Fatalf("unexpected fallback audio_play event: %+v", ap)
				}
				gotAudioPlay = true
			}
		case <-deadline:
			t.Fatal("timed out waiting for fallback audio_play SSE event")
		}
	}

	// WS must receive voice_turn_done with ZERO stream_tts_start, ZERO PCM, and ZERO stream_tts_end.
	gotTurnDone := false
	for !gotTurnDone {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("ReadWSFrame waiting for voice_turn_done failed: %v", err)
		}
		if op == wsOpBinary {
			t.Fatalf("unexpected binary PCM frame on stream error fallback (%d bytes)", len(payload))
		}
		if op != wsOpText {
			continue
		}
		var msg map[string]any
		if err := json.Unmarshal(payload, &msg); err != nil {
			continue
		}
		switch msg["type"] {
		case "stream_tts_start", "stream_tts_end":
			t.Fatalf("unexpected %v frame on stream error fallback: %+v", msg["type"], msg)
		case "voice_turn_done":
			if hasAudio, _ := msg["hasAudio"].(bool); !hasAudio {
				t.Fatalf("expected hasAudio=true on cached WAV fallback, got %+v", msg)
			}
			gotTurnDone = true
		}
	}

	select {
	case <-speakDone:
	case <-time.After(3 * time.Second):
		t.Fatal("speakTaskReport did not finish cleanly after cached WAV fallback")
	}
	if streamAttempts.Load() != 1 || synthAttempts.Load() != 1 {
		t.Fatalf("expected 1 stream attempt and 1 cached synth fallback, got stream=%d synth=%d", streamAttempts.Load(), synthAttempts.Load())
	}
}

func TestInteractiveChatWSRemainsLowTTFBUnbufferedStreaming(t *testing.T) {
	h := newTestHarness(t, nil)

	releaseTail := make(chan struct{})
	var releaseOnce sync.Once
	unlockTail := func() { releaseOnce.Do(func() { close(releaseTail) }) }
	defer unlockTail()

	rt := roundTripFunc(func(r *http.Request) (*http.Response, error) {
		switch r.URL.Path {
		case "/health":
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     http.Header{"Content-Type": []string{"application/json"}},
				Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
			}, nil
		case "/synthesize/stream":
			pr, pw := io.Pipe()
			go func() {
				defer pw.Close()
				_, _ = pw.Write([]byte{0x21, 0x22, 0x23, 0x24})
				select {
				case <-r.Context().Done():
					return
				case <-releaseTail:
				}
				_, _ = pw.Write([]byte{0x25, 0x26, 0x27, 0x28})
			}()
			hdr := make(http.Header)
			hdr.Set("X-Audio-Sample-Rate", "24000")
			hdr.Set("X-Audio-Channels", "1")
			hdr.Set("X-Audio-Bits", "16")
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     hdr,
				Body:       pr,
			}, nil
		case "/cancel", "/shutdown":
			return &http.Response{
				StatusCode: http.StatusOK,
				Header:     make(http.Header),
				Body:       io.NopCloser(strings.NewReader(`{"ok":true}`)),
			}, nil
		default:
			return &http.Response{
				StatusCode: http.StatusNotFound,
				Header:     make(http.Header),
				Body:       io.NopCloser(strings.NewReader("not found")),
			}, nil
		}
	})
	swapHarnessTTSClient(h, "http://mock-chat-lowttfb.local", &http.Client{Transport: rt})

	_, br := attachTestVoiceWSClient(t, h)

	turnCtx, turnGen := h.srv.beginVoiceTurn()
	sentCh := make(chan string, 1)
	sentCh <- "交互对话保持低首包延迟实时流式发送。"
	close(sentCh)

	done := make(chan struct{})
	go func() {
		defer close(done)
		h.srv.consumeSpeechQueue(turnCtx, turnGen, sentCh, "neko_sweet", model.EmotionHappy, nil)
	}()

	// Interactive chat MUST emit stream_tts_start + first PCM chunk IMMEDIATELY while stream is still open!
	gotStart, gotFirstChunk := false, false
	for !(gotStart && gotFirstChunk) {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("interactive chat did not emit low-TTFB first chunk before stream close: %v", err)
		}
		if op == wsOpText && strings.Contains(string(payload), `"type":"stream_tts_start"`) {
			gotStart = true
		} else if op == wsOpBinary && len(payload) == 4 && payload[0] == 0x21 {
			gotFirstChunk = true
		}
	}

	unlockTail()
	gotEnd := false
	for !gotEnd {
		op, payload, err := ReadWSFrame(br, wsMaxPayloadBytes)
		if err != nil {
			t.Fatalf("reading interactive chat tail failed: %v", err)
		}
		if op == wsOpText && strings.Contains(string(payload), `"type":"stream_tts_end"`) {
			gotEnd = true
		}
	}

	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("consumeSpeechQueue did not exit cleanly")
	}
}
