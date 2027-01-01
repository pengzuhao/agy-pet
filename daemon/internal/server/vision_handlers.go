package server

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
)

const (
	maxCaptureResultBytes   = 8 << 20 // 8 MiB
	captureHardGrace        = 5 * time.Second
	captureMaxTotalLifetime = 180 * time.Second
	minCaptureExtendMs      = 5000
	maxCaptureExtendMs      = 60000
)

type pendingCaptureSession struct {
	Gen          uint64
	Mode         string // camera | screen | ask
	TargetHint   string
	FramingTip   string
	OriginalText string
	Target       string
	CreatedAt    time.Time
	MaxDeadline  time.Time
	ExpiresAt    time.Time
	Timer        *time.Timer
	TurnCtx      context.Context
	Cfg          model.Config
	Persona      personas.Persona
}

type voiceCaptureExtendRequest struct {
	Gen      uint64 `json:"gen"`
	Stage    string `json:"stage"`
	ExtendMs int    `json:"extendMs"`
}

type voiceCaptureExtendResponse struct {
	OK          bool   `json:"ok"`
	Gen         uint64 `json:"gen"`
	ExpiresInMs int    `json:"expiresInMs"`
}

type captureResultMeta struct {
	DisplayID uint32 `json:"displayId,omitempty"`
	Width     int    `json:"width,omitempty"`
	Height    int    `json:"height,omitempty"`
}

type voiceCaptureResultRequest struct {
	Gen         uint64            `json:"gen"`
	Status      string            `json:"status"` // ok | text_only | cancelled | denied | timeout | blocked_sensitive | error
	Source      string            `json:"source,omitempty"`
	MimeType    string            `json:"mimeType,omitempty"`
	ImageBase64 string            `json:"imageBase64,omitempty"`
	Reason      string            `json:"reason,omitempty"`
	Meta        captureResultMeta `json:"meta,omitempty"`
}

type voiceCaptureResultResponse struct {
	OK    bool   `json:"ok"`
	Gen   uint64 `json:"gen"`
	Route string `json:"route"`
}

func (s *Server) startPendingCapture(
	turnCtx context.Context,
	turnGen uint64,
	cfg model.Config,
	p personas.Persona,
	target string,
	mode string,
	targetHint string,
	framingTip string,
	originalText string,
) model.CaptureRequestEvent {
	mode = strings.ToLower(strings.TrimSpace(mode))
	switch mode {
	case agy.CaptureModeCamera, agy.CaptureModeScreen, agy.CaptureModeAsk:
	default:
		mode = agy.CaptureModeAsk
	}
	targetHint = strings.ToLower(strings.TrimSpace(targetHint))
	if mode == agy.CaptureModeScreen {
		switch targetHint {
		case agy.CaptureTargetActiveWindow, agy.CaptureTargetFocusedScreen, agy.CaptureTargetAmbiguous:
		default:
			targetHint = agy.CaptureTargetFocusedScreen
		}
	} else if mode == agy.CaptureModeAsk && targetHint == "" {
		targetHint = agy.CaptureTargetAmbiguous
	}

	expiresInMs := agy.CaptureTimeoutMs(mode, targetHint)
	ev := model.CaptureRequestEvent{
		EventID:      nextVoiceEventID("cap"),
		Gen:          turnGen,
		Mode:         mode,
		TargetHint:   targetHint,
		FramingTip:   strings.TrimSpace(framingTip),
		OriginalText: strings.TrimSpace(originalText),
		ExpiresInMs:  expiresInMs,
	}

	hardTimeout := time.Duration(expiresInMs)*time.Millisecond + captureHardGrace
	timer := time.AfterFunc(hardTimeout, func() {
		s.expirePendingCapture(turnGen)
	})

	var displacedGen uint64
	s.captureMu.Lock()
	if s.pendingCapture != nil {
		if s.pendingCapture.Timer != nil {
			s.pendingCapture.Timer.Stop()
		}
		if s.pendingCapture.Gen != turnGen {
			displacedGen = s.pendingCapture.Gen
		}
	}
	now := time.Now()
	s.pendingCapture = &pendingCaptureSession{
		Gen:          turnGen,
		Mode:         mode,
		TargetHint:   targetHint,
		FramingTip:   ev.FramingTip,
		OriginalText: ev.OriginalText,
		Target:       target,
		CreatedAt:    now,
		MaxDeadline:  now.Add(captureMaxTotalLifetime),
		ExpiresAt:    now.Add(hardTimeout),
		Timer:        timer,
		TurnCtx:      turnCtx,
		Cfg:          cfg,
		Persona:      p,
	}
	s.captureMu.Unlock()

	if displacedGen != 0 {
		s.emitCaptureCancel(displacedGen, "barge_in")
	}

	waitBubble := "我想看下画面，准备好了吗？"
	switch mode {
	case agy.CaptureModeCamera:
		waitBubble = "正在等你拍一张给我看～"
	case agy.CaptureModeScreen:
		if targetHint == agy.CaptureTargetAmbiguous {
			waitBubble = "帮我选一下要看哪一块屏幕吧～"
		} else {
			waitBubble = "正在截取当前画面给我看～"
		}
	case agy.CaptureModeAsk:
		waitBubble = "是要我拍照看实物，还是截屏看屏幕？"
	}
	s.deps.Machine.SetState(model.StateThinking, waitBubble, p.EmotionForState(model.StateThinking), expiresInMs+2000, "status", 0)
	s.emitCaptureRequest(ev)
	log.Printf("voice capture_request: gen=%d eventId=%s mode=%s targetHint=%s expiresInMs=%d", turnGen, ev.EventID, ev.Mode, ev.TargetHint, ev.ExpiresInMs)
	return ev
}

func (s *Server) cancelPendingCapture(reason string) bool {
	s.captureMu.Lock()
	sess := s.pendingCapture
	if sess == nil {
		s.captureMu.Unlock()
		return false
	}
	if sess.Timer != nil {
		sess.Timer.Stop()
	}
	gen := sess.Gen
	s.pendingCapture = nil
	s.captureMu.Unlock()

	s.emitCaptureCancel(gen, reason)
	log.Printf("voice capture_cancel: gen=%d reason=%s", gen, reason)
	return true
}

func (s *Server) expirePendingCapture(gen uint64) {
	s.captureMu.Lock()
	sess := s.pendingCapture
	if sess == nil || sess.Gen != gen {
		s.captureMu.Unlock()
		return
	}
	if sess.Timer != nil {
		sess.Timer.Stop()
	}
	s.pendingCapture = nil
	s.captureMu.Unlock()

	s.emitCaptureCancel(gen, "timeout")
	if s.voiceGen.Load() == gen {
		s.resetPetIdleOrWorking(model.EmotionNeutral, "等画面超时啦，需要的话再喊我哦～", 5000)
		s.finishVoiceTurn(gen)
		s.emitVoiceTurnDoneEvent(gen, false, "timeout")
	}
	log.Printf("voice capture_expired: gen=%d", gen)
}

func (s *Server) extendPendingCapture(gen uint64, stage string, extendMs int) (effectiveMs int, ok bool) {
	if gen == 0 {
		return 0, false
	}
	if extendMs < minCaptureExtendMs {
		extendMs = minCaptureExtendMs
	} else if extendMs > maxCaptureExtendMs {
		extendMs = maxCaptureExtendMs
	}

	now := time.Now()
	s.captureMu.Lock()
	sess := s.pendingCapture
	if sess == nil || sess.Gen != gen || s.voiceGen.Load() != gen {
		s.captureMu.Unlock()
		return 0, false
	}
	if sess.MaxDeadline.IsZero() {
		sess.MaxDeadline = now.Add(captureMaxTotalLifetime)
	}
	remainingCap := time.Until(sess.MaxDeadline)
	if remainingCap <= 0 {
		s.captureMu.Unlock()
		return 0, false
	}

	hardDur := time.Duration(extendMs)*time.Millisecond + captureHardGrace
	if hardDur > remainingCap {
		hardDur = remainingCap
		cappedMs := int((hardDur - captureHardGrace) / time.Millisecond)
		if cappedMs < 0 {
			cappedMs = 0
		}
		effectiveMs = cappedMs
	} else {
		effectiveMs = extendMs
	}

	if sess.Timer != nil {
		sess.Timer.Stop()
	}
	sess.Timer = time.AfterFunc(hardDur, func() {
		s.expirePendingCapture(gen)
	})
	sess.ExpiresAt = now.Add(hardDur)

	normStage := strings.ToLower(strings.TrimSpace(stage))
	waitBubble := ""
	switch {
	case strings.HasPrefix(normStage, "camera"):
		sess.Mode = agy.CaptureModeCamera
		if normStage == "camera_permission" {
			waitBubble = "正在等你允许摄像头权限～"
		} else if normStage == "camera_review" {
			waitBubble = "拍好了，确认清晰后点击发送或重拍～"
		} else {
			waitBubble = "正在等你拍一张给我看～"
		}
	case strings.HasPrefix(normStage, "screen"):
		sess.Mode = agy.CaptureModeScreen
		if normStage == "screen_permission" {
			waitBubble = "正在等你允许屏幕录制权限～"
		} else if normStage == "screen_crop" {
			waitBubble = "屏幕已冻结，框选你想让我看的区域吧～"
		} else {
			waitBubble = "正在截取当前画面给我看～"
		}
	case normStage == "retake":
		waitBubble = "画面已拍好，马上帮你看～"
	}
	persona := sess.Persona
	s.captureMu.Unlock()

	if waitBubble != "" {
		s.deps.Machine.SetState(model.StateThinking, waitBubble, persona.EmotionForState(model.StateThinking), effectiveMs+2000, "status", 0)
	}
	log.Printf("voice capture_extended: gen=%d stage=%s extendMs=%d effectiveMs=%d", gen, normStage, extendMs, effectiveMs)
	return effectiveMs, true
}

func (s *Server) handleVoiceCaptureExtend(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, 64<<10)
	var req voiceCaptureExtendRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	effectiveMs, ok := s.extendPendingCapture(req.Gen, req.Stage, req.ExtendMs)
	if !ok {
		writeError(w, http.StatusConflict, "stale or missing pending capture")
		return
	}
	writeJSON(w, http.StatusOK, voiceCaptureExtendResponse{
		OK:          true,
		Gen:         req.Gen,
		ExpiresInMs: effectiveMs,
	})
}

func (s *Server) consumePendingCapture(gen uint64) (*pendingCaptureSession, bool) {
	s.captureMu.Lock()
	defer s.captureMu.Unlock()
	sess := s.pendingCapture
	if sess == nil || gen == 0 || sess.Gen != gen || s.voiceGen.Load() != gen {
		return nil, false
	}
	if sess.Timer != nil {
		sess.Timer.Stop()
	}
	s.pendingCapture = nil
	return sess, true
}

func (s *Server) resetPetIdleOrWorking(em model.Emotion, bubble string, ttlMs int) {
	snap := s.deps.Machine.Snapshot()
	nextState := model.StateIdle
	if len(snap.ActiveSessions) > 0 {
		nextState = model.StateWorking
	}
	s.deps.Machine.SetState(nextState, bubble, em, ttlMs, "status", 0)
}

func (s *Server) buildCompanionPromptInputs(cfg model.Config, p personas.Persona, userText string, disableCapture bool) (dynamicPrompt string, compCtx agy.CompanionContext, forceTextOnly bool, maxSpokenRunes int) {
	verbosityOverride, cmdTextOnly := agy.DetectVerbosityCommand(userText)
	forceTextOnly = cmdTextOnly || strings.EqualFold(cfg.VoiceVerbosity, model.VoiceVerbosityTextOnly)
	maxSpokenRunes = maxSpokenRunesForVerbosity(cfg.VoiceVerbosity, verbosityOverride)

	var activePack *model.PackManifest
	var packSelfName, packBio string
	if s.deps.PackLoader != nil {
		if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok {
			activePack = &pk
			packSelfName = pk.SelfName
			packBio = pk.CharacterBio
		}
	}
	now := time.Now()
	rtCtx := personas.RuntimeContext{
		Now:               now,
		MoodScore:         s.deps.Machine.MoodScore(),
		SessionsSummary:   s.deps.Machine.SessionsSummary(),
		VerbosityOverride: verbosityOverride,
		ForceTextOnly:     forceTextOnly,
	}
	dynamicPrompt = personas.BuildSystemPrompt(p, activePack, cfg, rtCtx)
	compCtx = agy.CompanionContext{
		PackSelfName:          packSelfName,
		PackBio:               packBio,
		SessionsSummary:       rtCtx.SessionsSummary,
		VoiceVerbosity:        cfg.VoiceVerbosity,
		VerbosityOverride:     verbosityOverride,
		ForceTextOnly:         forceTextOnly,
		DisableCaptureRouting: disableCapture,
		Now:                   now,
	}
	return dynamicPrompt, compCtx, forceTextOnly, maxSpokenRunes
}

func (s *Server) speakCaptureFeedback(sess *pendingCaptureSession, text string, emotion model.Emotion, route string) {
	if sess == nil {
		return
	}
	if !sess.Cfg.TTSEnabled {
		s.resetPetIdleOrWorking(emotion, text, 6500)
		s.finishVoiceTurn(sess.Gen)
		s.emitVoiceTurnDoneEvent(sess.Gen, false, route)
		return
	}
	s.deps.Machine.ShowBubble(text, emotion, 6500, "status")
	go func() {
		defer s.finishVoiceTurn(sess.Gen)
		hasAudio := s.speakSingle(sess.TurnCtx, sess.Gen, text, sess.Cfg.VoiceID, emotion, "", true)
		if sess.TurnCtx.Err() == nil && s.voiceGen.Load() == sess.Gen {
			s.resetPetIdleOrWorking(emotion, "", 0)
			s.finishVoiceTurn(sess.Gen)
			s.emitVoiceTurnDoneEvent(sess.Gen, hasAudio, route)
		}
	}()
}

func (s *Server) handleVoiceCaptureResult(w http.ResponseWriter, r *http.Request) {
	r.Body = http.MaxBytesReader(w, r.Body, maxCaptureResultBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeError(w, http.StatusRequestEntityTooLarge, "capture payload exceeds 8 MiB limit")
			return
		}
		writeError(w, http.StatusBadRequest, "failed to read capture payload: "+err.Error())
		return
	}

	var req voiceCaptureResultRequest
	if err := json.Unmarshal(body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}

	sess, ok := s.consumePendingCapture(req.Gen)
	if !ok {
		// Strictly discard image bytes when generation is stale or no capture is pending.
		req.ImageBase64 = ""
		writeError(w, http.StatusConflict, "stale or missing pending capture")
		return
	}

	status := strings.ToLower(strings.TrimSpace(req.Status))
	source := strings.ToLower(strings.TrimSpace(req.Source))
	if source == "" {
		source = sess.Mode
	}

	switch status {
	case "ok":
		rawB64 := strings.TrimSpace(req.ImageBase64)
		req.ImageBase64 = ""
		if idx := strings.Index(rawB64, ","); idx >= 0 && strings.HasPrefix(strings.ToLower(rawB64[:idx]), "data:image/") && strings.Contains(strings.ToLower(rawB64[:idx]), ";base64") {
			rawB64 = strings.TrimSpace(rawB64[idx+1:])
		}
		if rawB64 == "" {
			s.finishVoiceTurn(sess.Gen)
			s.emitVoiceTurnDoneEvent(sess.Gen, false, "error")
			writeError(w, http.StatusBadRequest, "imageBase64 is required when status is ok")
			return
		}
		imgBytes, decErr := base64.StdEncoding.DecodeString(rawB64)
		rawB64 = ""
		if decErr != nil || len(imgBytes) == 0 {
			s.finishVoiceTurn(sess.Gen)
			s.emitVoiceTurnDoneEvent(sess.Gen, false, "error")
			writeError(w, http.StatusBadRequest, "invalid base64 image data")
			return
		}
		mime, _, valid := agy.NormalizeImageMIME(req.MimeType, imgBytes)
		if !valid {
			s.finishVoiceTurn(sess.Gen)
			s.emitVoiceTurnDoneEvent(sess.Gen, false, "error")
			writeError(w, http.StatusBadRequest, "invalid image format or magic bytes (expected JPEG or PNG)")
			return
		}

		s.runVisionAnalysisTurn(sess, []agy.ImageAttachment{{MIMEType: mime, Data: imgBytes}}, source, req.Meta)
		writeJSON(w, http.StatusOK, voiceCaptureResultResponse{
			OK:    true,
			Gen:   sess.Gen,
			Route: "vision",
		})
		return

	case "text_only":
		req.ImageBase64 = ""
		s.runTextOnlyCaptureFallback(sess)
		writeJSON(w, http.StatusOK, voiceCaptureResultResponse{
			OK:    true,
			Gen:   sess.Gen,
			Route: "chat",
		})
		return

	case "cancelled":
		req.ImageBase64 = ""
		s.resetPetIdleOrWorking(model.EmotionNeutral, "好，取消看图啦～", 3200)
		s.finishVoiceTurn(sess.Gen)
		s.emitVoiceTurnDoneEvent(sess.Gen, false, "cancelled")
		writeJSON(w, http.StatusOK, voiceCaptureResultResponse{
			OK:    true,
			Gen:   sess.Gen,
			Route: "cancelled",
		})
		return

	case "denied":
		req.ImageBase64 = ""
		msg := "还没拿到屏幕录制权限呢，请到系统设置 → 隐私与安全性 → 屏幕录制里授权后再试试～"
		if source == agy.CaptureModeCamera {
			msg = "还没拿到摄像头权限呢，请到系统设置 → 隐私与安全性 → 摄像头里授权后再试试～"
		}
		s.speakCaptureFeedback(sess, msg, model.EmotionWorried, "denied")
		writeJSON(w, http.StatusOK, voiceCaptureResultResponse{
			OK:    true,
			Gen:   sess.Gen,
			Route: "denied",
		})
		return

	case "blocked_sensitive":
		req.ImageBase64 = ""
		msg := "检测到当前画面涉及密码或敏感窗口，已自动拦截截屏～你可以切开后再问，或手动框选非敏感区域。"
		s.speakCaptureFeedback(sess, msg, model.EmotionWorried, "blocked_sensitive")
		writeJSON(w, http.StatusOK, voiceCaptureResultResponse{
			OK:    true,
			Gen:   sess.Gen,
			Route: "blocked_sensitive",
		})
		return

	case "timeout":
		req.ImageBase64 = ""
		s.resetPetIdleOrWorking(model.EmotionNeutral, "等待画面超时啦，需要的话再喊我哦～", 4500)
		s.finishVoiceTurn(sess.Gen)
		s.emitVoiceTurnDoneEvent(sess.Gen, false, "timeout")
		writeJSON(w, http.StatusOK, voiceCaptureResultResponse{
			OK:    true,
			Gen:   sess.Gen,
			Route: "timeout",
		})
		return

	case "error":
		req.ImageBase64 = ""
		msg := "没拿到画面，没法帮你看图哦，稍后再试一次吧～"
		if r := strings.TrimSpace(req.Reason); r != "" {
			if rs := []rune(r); len(rs) > 40 {
				r = string(rs[:40]) + "…"
			}
			msg = fmt.Sprintf("没拿到画面（%s），没法帮你看图哦～", r)
		}
		s.speakCaptureFeedback(sess, msg, model.EmotionWorried, "error")
		writeJSON(w, http.StatusOK, voiceCaptureResultResponse{
			OK:    true,
			Gen:   sess.Gen,
			Route: "error",
		})
		return

	default:
		req.ImageBase64 = ""
		s.finishVoiceTurn(sess.Gen)
		s.emitVoiceTurnDoneEvent(sess.Gen, false, "error")
		writeError(w, http.StatusBadRequest, fmt.Sprintf("unsupported capture status %q", req.Status))
		return
	}
}

func (s *Server) runVisionAnalysisTurn(sess *pendingCaptureSession, images []agy.ImageAttachment, source string, meta captureResultMeta) {
	turnCtx := sess.TurnCtx
	turnGen := sess.Gen
	cfg := sess.Cfg
	p := sess.Persona
	userText := sess.OriginalText
	if strings.TrimSpace(userText) == "" {
		userText = "帮我看看这张画面里的内容"
	}

	s.deps.Machine.SetState(model.StateThinking, "收到画面啦，我仔细看题批改一下～", p.EmotionForState(model.StateThinking), 45000, "status", 0)

	dynamicPrompt, compCtx, forceTextOnly, maxSpokenRunes := s.buildCompanionPromptInputs(cfg, p, userText, true)
	sentCh := make(chan string, 32)
	splitter := agy.NewNaturalSentenceSplitter(10, maxSpokenRunes)
	emotion := p.EmotionForState(model.StateSpeaking)

	go s.consumeSpeechQueue(turnCtx, turnGen, sentCh, cfg.VoiceID, emotion, nil)

	go func() {
		defer close(sentCh)

		if s.deps.Companion == nil {
			s.enqueueSentence(turnCtx, turnGen, sentCh, "AI 伴侣引擎当前不可用，没法分析画面哦～", model.EmotionWorried)
			return
		}

		reply, err := s.deps.Companion.ChatWithImages(
			turnCtx,
			dynamicPrompt,
			compCtx,
			userText,
			images,
			func(reason string) {
				s.emitVoiceDegraded(reason, "direct_llm", "agy_read_file", turnGen)
			},
			func(delta string) {
				if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen || forceTextOnly {
					return
				}
				for _, clause := range splitter.Feed(delta) {
					s.enqueueSentence(turnCtx, turnGen, sentCh, clause, emotion)
				}
			},
		)

		if err != nil && turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			log.Printf("vision companion turn failed: gen=%d source=%s err=%v", turnGen, source, err)
			s.enqueueSentence(turnCtx, turnGen, sentCh, "唔，刚才看图的时候卡了一下，没分析出来，要不再试一次？", model.EmotionWorried)
			return
		}

		if turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			if !forceTextOnly {
				if rem := splitter.Flush(); rem != "" {
					s.enqueueSentence(turnCtx, turnGen, sentCh, rem, emotion)
				}
			}
			s.emitReplyCardIfNeeded(turnGen, reply, forceTextOnly, emotion)
			log.Printf("voice capture vision completed: gen=%d source=%s displayId=%d %dx%d replyChars=%d level=%s hasCard=%v",
				turnGen, source, meta.DisplayID, meta.Width, meta.Height, len([]rune(reply.SpokenText)), reply.Level, reply.HasCard)
		}
	}()
}

func (s *Server) runTextOnlyCaptureFallback(sess *pendingCaptureSession) {
	turnCtx := sess.TurnCtx
	turnGen := sess.Gen
	cfg := sess.Cfg
	p := sess.Persona
	userText := sess.OriginalText
	if strings.TrimSpace(userText) == "" {
		s.resetPetIdleOrWorking(model.EmotionNeutral, "好，那我们就不拍图啦～", 3200)
		s.finishVoiceTurn(turnGen)
		s.emitVoiceTurnDoneEvent(turnGen, false, "chat")
		return
	}

	s.deps.Machine.SetState(model.StateThinking, p.PickLineForUser("thinking", cfg.UserNickname), p.EmotionForState(model.StateThinking), 8000, "status", 0)

	dynamicPrompt, compCtx, forceTextOnly, maxSpokenRunes := s.buildCompanionPromptInputs(cfg, p, userText, true)
	sentCh := make(chan string, 32)
	splitter := agy.NewNaturalSentenceSplitter(10, maxSpokenRunes)
	emotion := p.EmotionForState(model.StateSpeaking)

	go s.consumeSpeechQueue(turnCtx, turnGen, sentCh, cfg.VoiceID, emotion, nil)

	go func() {
		defer close(sentCh)

		if s.deps.Companion == nil {
			s.enqueueSentence(turnCtx, turnGen, sentCh, "AI 伴侣引擎当前不可用哦～", model.EmotionWorried)
			return
		}
		reply, err := s.deps.Companion.ChatWithContext(
			turnCtx,
			dynamicPrompt,
			compCtx,
			userText,
			nil,
			func(delta string) {
				if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen || forceTextOnly {
					return
				}
				for _, clause := range splitter.Feed(delta) {
					s.enqueueSentence(turnCtx, turnGen, sentCh, clause, emotion)
				}
			},
		)
		if err != nil && turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			log.Printf("text_only capture fallback failed: gen=%d err=%v", turnGen, err)
			s.enqueueSentence(turnCtx, turnGen, sentCh, "唔，刚才闪断了一下，没听清，再说一遍？", model.EmotionWorried)
			return
		}
		if turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			if !forceTextOnly {
				if rem := splitter.Flush(); rem != "" {
					s.enqueueSentence(turnCtx, turnGen, sentCh, rem, emotion)
				}
			}
			s.emitReplyCardIfNeeded(turnGen, reply, forceTextOnly, emotion)
		}
	}()
}

func (s *Server) emitReplyCardIfNeeded(turnGen uint64, reply agy.CompanionReply, forceTextOnly bool, emotion model.Emotion) {
	if reply.HasCard && (strings.TrimSpace(reply.CardMarkdown) != "" || len(reply.Annotations) > 0) {
		card := model.VoiceDetailCardEvent{
			ID:           fmt.Sprintf("card-%d", s.cardSeq.Add(1)),
			Gen:          turnGen,
			Level:        reply.Level,
			Title:        reply.CardTitle,
			VoiceSummary: strings.TrimSpace(reply.SpokenText),
			MarkdownBody: reply.CardMarkdown,
			RenderMode:   reply.RenderMode,
			Annotations:  reply.Annotations,
			Timestamp:    time.Now().Format(time.RFC3339),
		}
		s.emitVoiceDetailCard(card)
		if forceTextOnly && strings.TrimSpace(reply.SpokenText) != "" {
			s.deps.Machine.ShowBubble(reply.SpokenText, emotion, 7500, "chat")
		}
	} else if forceTextOnly && strings.TrimSpace(reply.SpokenText) != "" {
		s.deps.Machine.ShowBubble(reply.SpokenText, emotion, 7500, "chat")
	}
}
