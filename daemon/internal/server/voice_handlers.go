package server

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voice"
	"github.com/pengzuhao/agy-pet/daemon/internal/voiceprovider"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

func (s *Server) handleVoices(w http.ResponseWriter, r *http.Request) {
	if live, err := s.deps.TTS.FetchVoices(r.Context()); err == nil && len(live) > 0 {
		seen := make(map[string]bool, len(live))
		for _, v := range live {
			seen[v.ID] = true
		}
		for _, v := range voices.All() {
			if v.IsCustom && !seen[v.ID] {
				live = append(live, v)
			}
		}
		writeJSON(w, http.StatusOK, live)
		return
	}
	writeJSON(w, http.StatusOK, voices.All())
}

type importVoiceJSONRequest struct {
	ID          string  `json:"id"`
	Name        string  `json:"name"`
	Tagline     string  `json:"tagline"`
	Description string  `json:"description"`
	Archetype   string  `json:"archetype"`
	Speed       float64 `json:"speed"`
	RefText     string  `json:"refText"`
	SampleText  string  `json:"sampleText"`
	FilePath    string  `json:"filePath"`
	Activate    *bool   `json:"activate"`
}

func (s *Server) handleImportVoice(w http.ResponseWriter, r *http.Request) {
	var params voices.ImportVoiceParams
	activate := true
	contentType := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))

	if strings.HasPrefix(contentType, "multipart/form-data") {
		r.Body = http.MaxBytesReader(w, r.Body, voices.MaxImportVoiceWAVBytes+(2<<20))
		if err := r.ParseMultipartForm(8 << 20); err != nil {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("解析上传音频失败：%v", err))
			return
		}
		if r.MultipartForm != nil {
			defer r.MultipartForm.RemoveAll()
		}
		file, header, err := r.FormFile("file")
		if err != nil {
			writeError(w, http.StatusBadRequest, "缺少音频文件字段 file")
			return
		}
		defer file.Close()

		params.Reader = file
		params.FileName = header.Filename
		params.ID = strings.TrimSpace(r.FormValue("id"))
		params.Name = strings.TrimSpace(r.FormValue("name"))
		params.Tagline = strings.TrimSpace(r.FormValue("tagline"))
		params.Description = strings.TrimSpace(r.FormValue("description"))
		params.Archetype = strings.TrimSpace(r.FormValue("archetype"))
		params.RefText = strings.TrimSpace(r.FormValue("refText"))
		params.SampleText = strings.TrimSpace(r.FormValue("sampleText"))
		if rawSpd := strings.TrimSpace(r.FormValue("speed")); rawSpd != "" {
			if spd, pErr := strconv.ParseFloat(rawSpd, 64); pErr == nil {
				params.Speed = spd
			}
		}
		if rawAct := strings.TrimSpace(r.FormValue("activate")); rawAct != "" {
			activate = !(strings.EqualFold(rawAct, "false") || rawAct == "0")
		}
	} else {
		var req importVoiceJSONRequest
		if err := decodeJSON(r.Body, &req); err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		params.ID = req.ID
		params.Name = req.Name
		params.Tagline = req.Tagline
		params.Description = req.Description
		params.Archetype = req.Archetype
		params.Speed = req.Speed
		params.RefText = req.RefText
		params.SampleText = req.SampleText
		params.FilePath = req.FilePath
		if req.Activate != nil {
			activate = *req.Activate
		}
	}

	imported, err := voices.ImportCustom(params)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, voices.ErrVoiceTooLarge) {
			status = http.StatusRequestEntityTooLarge
		}
		writeError(w, status, err.Error())
		return
	}

	if activate {
		vid := imported.ID
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{VoiceID: &vid}); uErr == nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":    true,
		"voice": imported,
	})
}

func (s *Server) handleDeleteVoice(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if err := voices.DeleteCustom(id); err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, voices.ErrVoiceNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, voices.ErrVoiceBuiltin) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	if s.deps.ConfigStore.Get().VoiceID == id {
		fallback := "neko_sweet"
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{VoiceID: &fallback}); uErr == nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deletedId": id})
}

func (s *Server) handleAudioAsset(w http.ResponseWriter, r *http.Request) {
	rawID := strings.TrimPrefix(r.URL.Path, "/audio/")
	if rawID == "" || strings.Contains(rawID, "/") {
		writeError(w, http.StatusNotFound, "audio not found")
		return
	}
	wav, ok := s.deps.AudioCache.Get(rawID)
	if !ok {
		writeError(w, http.StatusNotFound, "audio not found")
		return
	}
	w.Header().Set("Content-Type", "audio/wav")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(wav)
}

type voiceInputRequest struct {
	Text   string `json:"text"`
	Mode   string `json:"mode"`             // auto | dispatch
	Target string `json:"target"`           // app_sidebar | cli
	Source string `json:"source,omitempty"` // ptt | click | text
}

type voiceInputResponse struct {
	OK             bool   `json:"ok"`
	Route          string `json:"route"`
	Gen            uint64 `json:"gen,omitempty"`
	ConversationID string `json:"conversationId,omitempty"`
}

func (s *Server) handleVoiceInput(w http.ResponseWriter, r *http.Request) {
	var req voiceInputRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	text := strings.TrimSpace(req.Text)
	if text == "" {
		writeError(w, http.StatusBadRequest, "text is required")
		return
	}
	mode := strings.ToLower(strings.TrimSpace(req.Mode))
	if mode == "" {
		mode = "auto"
	}
	target := strings.ToLower(strings.TrimSpace(req.Target))
	if target == "" {
		target = "app_sidebar"
	}

	cfg := s.deps.ConfigStore.Get()
	if !cfg.CompanionEnabled {
		s.deps.Machine.ShowBubble("🪶 AI 伴侣引擎已关闭（可在控制面板或菜单栏开启，或切到全能模式）", model.EmotionNeutral, 4200, "status")
		writeError(w, http.StatusConflict, "companion engine is disabled")
		return
	}

	turnCtx, turnGen := s.beginVoiceTurn()
	_, stoppedShowcase := s.deps.Machine.StopShowcase()
	p := personas.MustGet(cfg.PersonaID)

	if mode == "auto" && stoppedShowcase && agy.IsStopShowcaseIntent(text) {
		msg := "好，演示先停下来了~"
		em := p.EmotionForState(model.StateIdle)
		s.deps.Machine.SetState(model.StateIdle, msg, em, 3200, "status", 0)
		s.emitCueForVoiceWithGen(model.CuePoke, cfg.VoiceID, "", em, true, int64(turnGen))
		s.finishVoiceTurn(turnGen)
		s.emitVoiceTurnDoneEvent(turnGen, cfg.TTSEnabled, "chat")
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "chat",
			Gen:   turnGen,
		})
		return
	}

	if mode == "dispatch" {
		route, convID, err := s.dispatchVoiceTaskMultiAgent(r.Context(), cfg, p, text, target, turnCtx, turnGen)
		if err != nil {
			errMsg := "新开会话失败了：" + err.Error()
			if errors.Is(err, agy.ErrLSNotConnected) {
				errMsg = "还没检测到可用的 Agent 派活连接哦~ 可在设置中心「AI Agent 接入」一键连接 Antigravity / Claude Code / Codex / Cursor！"
			}
			s.deps.Machine.SetState(model.StateError, errMsg, model.EmotionWorried, 6500, "error", 6*time.Second)
			s.emitCueForVoiceWithGen(model.CueError, cfg.VoiceID, "", model.EmotionWorried, true, int64(turnGen))
			s.finishVoiceTurn(turnGen)
			s.emitVoiceTurnDoneEvent(turnGen, cfg.TTSEnabled, "error")
			writeError(w, http.StatusBadGateway, err.Error())
			return
		}
		log.Printf("voice input (mode=dispatch): target=%s route=%s convID=%s lsConnected=%v", target, route, convID, s.deps.Dispatcher.LSConnected())
		s.trackDispatchedTask(convID, text, route)
		ack := p.PickLineForUser("dispatch", cfg.UserNickname)
		s.deps.Machine.SetState(model.StateWorking, ack, p.EmotionForState(model.StateHappy), 5000, "chat", 0)
		go func() {
			defer s.finishVoiceTurn(turnGen)
			hasAudio := s.speakSingle(turnCtx, turnGen, ack, cfg.VoiceID, p.EmotionForState(model.StateHappy), model.CueHappy, true)
			if turnCtx.Err() == nil {
				s.finishVoiceTurn(turnGen)
				s.emitVoiceTurnDoneEvent(turnGen, hasAudio, route)
			}
		}()
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:             true,
			Route:          route,
			Gen:            turnGen,
			ConversationID: convID,
		})
		return
	}

	// mode == "auto": fast-path explicit showcase & high/medium-confidence vision capture intents,
	// otherwise consult slimmed CompanionBrain.
	if agy.IsShowcaseIntent(text) {
		go s.runVoiceShowcase(turnCtx, turnGen, cfg, p)
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "showcase",
			Gen:   turnGen,
		})
		return
	}

	visIntent := agy.DetectVisionIntent(text)
	if visIntent.NeedCapture {
		ev := s.startPendingCapture(turnCtx, turnGen, cfg, p, target, visIntent.Mode, visIntent.TargetHint, visIntent.FramingTip, text)
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "capture_" + ev.Mode,
			Gen:   turnGen,
		})
		return
	}

	s.deps.Machine.SetState(model.StateThinking, p.PickLineForUser("thinking", cfg.UserNickname), p.EmotionForState(model.StateThinking), 8000, "status", 0)

	type routeOutcome struct {
		route  string
		convID string
	}
	routeCh := make(chan routeOutcome, 1)
	var routeOnce sync.Once
	reportRoute := func(route, convID string) {
		routeOnce.Do(func() {
			routeCh <- routeOutcome{route: route, convID: convID}
		})
	}

	dynamicPrompt, compCtx, forceTextOnly, maxSpokenRunes := s.buildCompanionPromptInputs(cfg, p, text, visIntent.SuppressCapture)

	sentCh := make(chan string, 32)
	splitter := agy.NewNaturalSentenceSplitter(10, maxSpokenRunes)
	emotion := p.EmotionForState(model.StateSpeaking)
	var showcaseRequested atomic.Bool
	var captureRequested atomic.Bool

	go s.consumeSpeechQueueFull(turnCtx, turnGen, sentCh, cfg.VoiceID, emotion, &showcaseRequested, &captureRequested, "", 0, "chat", model.BubbleSource{})

	go func() {
		defer close(sentCh)

		reply, err := s.deps.Companion.ChatWithContext(
			turnCtx,
			dynamicPrompt,
			compCtx,
			text,
			func(route string, dispatchPrompt string) {
				switch route {
				case "capture_camera":
					captureRequested.Store(true)
					s.startPendingCapture(turnCtx, turnGen, cfg, p, target, agy.CaptureModeCamera, "", dispatchPrompt, text)
					reportRoute("capture_camera", "")
				case "capture_screen":
					captureRequested.Store(true)
					hint, tip, _ := strings.Cut(dispatchPrompt, "|")
					s.startPendingCapture(turnCtx, turnGen, cfg, p, target, agy.CaptureModeScreen, hint, tip, text)
					reportRoute("capture_screen", "")
				case "capture_ask":
					captureRequested.Store(true)
					s.startPendingCapture(turnCtx, turnGen, cfg, p, target, agy.CaptureModeAsk, agy.CaptureTargetAmbiguous, dispatchPrompt, text)
					reportRoute("capture_ask", "")
				case "dispatch":
					rName, convID, dErr := s.dispatchVoiceTaskMultiAgent(turnCtx, cfg, p, dispatchPrompt, target, turnCtx, turnGen)
					s.broadcastLSStatusIfChanged()
					if dErr == nil {
						log.Printf("voice input (mode=auto): target=%s route=%s convID=%s lsConnected=%v", target, rName, convID, s.deps.Dispatcher.LSConnected())
						s.trackDispatchedTask(convID, dispatchPrompt, rName)
						reportRoute(rName, convID)
						return
					}
					log.Printf("dispatch_app failed (CLI fallback disabled): %v", dErr)
					if errors.Is(dErr, agy.ErrLSNotConnected) {
						s.deps.Machine.ShowBubble("⚠️ 还没同步到 Antigravity 侧边栏令牌（底部 Terminal 面板拿不到令牌哦）。请在 Antigravity 左侧 AI 对话框发一句 /pet-connect 即可 1 秒接通~", model.EmotionWorried, 8000, "error")
					} else {
						s.deps.Machine.ShowBubble("⚠️ 新开 Antigravity 会话失败："+dErr.Error(), model.EmotionWorried, 8000, "error")
					}
					reportRoute("chat", "")
				case "showcase":
					showcaseRequested.Store(true)
					reportRoute("showcase", "")
				default:
					reportRoute("chat", "")
				}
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
		if captureRequested.Load() {
			reportRoute("capture_"+reply.CaptureMode, "")
			return
		}
		if err != nil && turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			log.Printf("companion brain turn failed (falling back): %v", err)
			if agy.IsStopShowcaseIntent(text) {
				reportRoute("chat", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, "好，演示先停下来了~", emotion)
				return
			}
			if agy.IsShowcaseIntent(text) {
				showcaseRequested.Store(true)
				reportRoute("showcase", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, p.PickLineForUser("showcase_start", cfg.UserNickname), emotion)
				return
			}
			if agy.HeuristicShouldDispatch(text) {
				route, convID, dErr := s.dispatchVoiceTaskMultiAgent(turnCtx, cfg, p, text, target, turnCtx, turnGen)
				s.broadcastLSStatusIfChanged()
				if dErr == nil {
					log.Printf("voice input (mode=auto heuristic): target=%s route=%s convID=%s lsConnected=%v", target, route, convID, s.deps.Dispatcher.LSConnected())
					s.trackDispatchedTask(convID, text, route)
					reportRoute(route, convID)
					ack := p.PickLineForUser("dispatch", cfg.UserNickname)
					s.enqueueSentence(turnCtx, turnGen, sentCh, ack, p.EmotionForState(model.StateHappy))
					return
				}
				reportRoute("chat", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, "还没同步到 Antigravity 侧边栏令牌（底部终端拿不到哦），在 Antigravity 左侧 AI 对话框发一句 /pet-connect 就能 1 秒热接通！", model.EmotionWorried)
				return
			}
			reportRoute("chat", "")
			fallback := "唔，刚才闪断了一下，没听清，再说一遍？"
			s.enqueueSentence(turnCtx, turnGen, sentCh, fallback, model.EmotionWorried)
			return
		}

		if turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			if !forceTextOnly {
				if rem := splitter.Flush(); rem != "" {
					s.enqueueSentence(turnCtx, turnGen, sentCh, rem, emotion)
				}
			}
			if (reply.IsShowcase || showcaseRequested.Load()) && strings.TrimSpace(reply.SpokenText) == "" {
				s.enqueueSentence(turnCtx, turnGen, sentCh, p.PickLineForUser("showcase_start", cfg.UserNickname), emotion)
			}
			if reply.HasCard && strings.TrimSpace(reply.CardMarkdown) != "" {
				card := model.VoiceDetailCardEvent{
					ID:           fmt.Sprintf("card-%d", s.cardSeq.Add(1)),
					Gen:          turnGen,
					Level:        reply.Level,
					Title:        reply.CardTitle,
					VoiceSummary: strings.TrimSpace(reply.SpokenText),
					MarkdownBody: reply.CardMarkdown,
					Timestamp:    time.Now().Format(time.RFC3339),
				}
				s.emitVoiceDetailCard(card)
				if forceTextOnly && strings.TrimSpace(reply.SpokenText) != "" {
					s.deps.Machine.ShowBubble(reply.SpokenText, emotion, 7500, "chat")
				}
			} else if forceTextOnly && strings.TrimSpace(reply.SpokenText) != "" {
				s.deps.Machine.ShowBubble(reply.SpokenText, emotion, 7500, "chat")
			}
			log.Printf("voice input (mode=auto): chat completed (userChars=%d replyChars=%d level=%s hasCard=%v textOnly=%v dispatch=%v showcase=%v)",
				len([]rune(text)), len([]rune(strings.TrimSpace(reply.SpokenText))), reply.Level, reply.HasCard, reply.TextOnly, reply.IsDispatch, reply.IsShowcase)
		}
		reportRoute("chat", "")
	}()

	var res routeOutcome
	select {
	case res = <-routeCh:
	case <-r.Context().Done():
		res = routeOutcome{route: "chat"}
	case <-time.After(4 * time.Second):
		res = routeOutcome{route: "chat"}
	}

	writeJSON(w, http.StatusOK, voiceInputResponse{
		OK:             true,
		Route:          res.route,
		Gen:            turnGen,
		ConversationID: res.convID,
	})
}

// handleVoiceRealtimeSession implements POST /api/voice/realtime/session — the clean reserved hook
// for future native realtime voice models (e.g. Gemini Live / Realtime API).
func (s *Server) handleVoiceRealtimeSession(w http.ResponseWriter, r *http.Request) {
	var req model.RealtimeVoiceSessionRequest
	if r.Body != nil {
		if err := decodeJSON(r.Body, &req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
	}
	cfg := s.deps.ConfigStore.Get()
	configuredProvider := model.NormalizeRealtimeVoiceProvider(cfg.RealtimeVoiceProvider)
	if configuredProvider == model.RealtimeVoiceProviderNone ||
		s.deps.RealtimeVoiceProvider == nil ||
		!s.deps.RealtimeVoiceProvider.Configured() {
		writeJSON(w, http.StatusOK, model.RealtimeVoiceSessionResponse{
			OK:       false,
			Status:   "not_configured",
			Provider: configuredProvider,
			Message:  "尚未接入实时语音模型，当前请使用按键问答或语音派活",
		})
		return
	}

	res, err := s.deps.RealtimeVoiceProvider.CreateSession(r.Context(), voiceprovider.RealtimeSessionRequest{
		VoiceID: firstNonEmpty(req.VoiceID, cfg.VoiceID),
		Model:   req.Model,
	})
	if err != nil {
		writeError(w, http.StatusBadGateway, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, model.RealtimeVoiceSessionResponse{
		OK:       res.OK,
		Status:   res.Status,
		Provider: firstNonEmpty(res.Provider, configuredProvider),
		Message:  res.Message,
	})
}

type voiceWarmupRequest struct {
	Target    string `json:"target"` // stt | tts | both | companion (default "" warms up STT + TTS + companion)
	Keepalive bool   `json:"keepalive,omitempty"`
}

func (s *Server) handleVoiceWarmup(w http.ResponseWriter, r *http.Request) {
	cfg := s.deps.ConfigStore.Get()
	var req voiceWarmupRequest
	if r.Body != nil {
		_ = decodeJSON(r.Body, &req)
	}
	target := strings.ToLower(strings.TrimSpace(req.Target))

	switch target {
	case "companion":
		if !cfg.CompanionEnabled {
			writeError(w, http.StatusConflict, "companion engine is disabled")
			return
		}
	case "tts":
		if !cfg.TTSEnabled {
			writeError(w, http.StatusConflict, "tts is disabled")
			return
		}
	case "stt":
		if !cfg.STTEnabled {
			writeError(w, http.StatusConflict, "stt is disabled")
			return
		}
	case "both":
		if !cfg.TTSEnabled && !cfg.STTEnabled {
			writeError(w, http.StatusConflict, "voice engine is disabled")
			return
		}
	default:
		if !cfg.TTSEnabled && !cfg.STTEnabled && !cfg.CompanionEnabled {
			writeError(w, http.StatusConflict, "voice services are disabled")
			return
		}
	}

	if !req.Keepalive && cfg.CompanionEnabled && (target == "" || target == "companion") && s.deps.Companion != nil && !s.deps.Companion.DirectLLMEnabled() {
		go s.deps.Companion.Warmup()
	}
	ttsStatus, sttStatus, companionStatus := s.computeServiceStatuses(cfg)
	if s.deps.TTS != nil {
		if req.Keepalive && s.deps.TTS.Status() == tts.StatusReady {
			go func() {
				kCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				defer cancel()
				_ = s.deps.TTS.KeepaliveSTT(kCtx)
			}()
		} else {
			wantSTT := cfg.STTEnabled && cfg.STTBackend != "" && cfg.STTBackend != model.STTBackendApple && (target == "" || target == "stt" || target == "both")
			wantTTS := cfg.TTSEnabled && (target == "" || target == "tts" || target == "both")
			if wantSTT || wantTTS {
				go func(doTTS, doSTT bool, sttBackend string) {
					wCtx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
					defer cancel()
					if doSTT {
						_ = s.deps.TTS.WarmupSTT(wCtx, sttBackend)
					}
					if doTTS {
						_ = s.deps.TTS.Warmup(wCtx)
					}
				}(wantTTS, wantSTT, cfg.STTBackend)
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"ttsStatus":       ttsStatus,
		"sttStatus":       sttStatus,
		"companionStatus": companionStatus,
		"sttBackend":      cfg.STTBackend,
	})
}

type voiceTranscribeRequest struct {
	AudioBase64   string   `json:"audioBase64"`
	AudioBase64Sn string   `json:"audio_base64"`
	AudioB64      string   `json:"audio_b64"`
	Backend       string   `json:"backend"`
	Language      string   `json:"language"`
	Hotwords      []string `json:"hotwords"`
	SessionID     string   `json:"sessionId"`
	SessionIDSn   string   `json:"session_id"`
	Source        string   `json:"source"`
	SampleRate    int      `json:"sample_rate"`
	SampleRateC   int      `json:"sampleRate"`
}

func isValidWAVAudio(data []byte, allowStubRIFF bool) bool {
	if len(data) >= 44 && voices.HasWAVHeader(data) {
		return true
	}
	if allowStubRIFF && len(data) == 4 && string(data) == "RIFF" {
		return true
	}
	return false
}

func isWAVContentType(ct string) bool {
	return strings.Contains(ct, "audio/wav") || strings.Contains(ct, "audio/wave") || strings.Contains(ct, "audio/x-wav")
}

func (s *Server) handleVoiceTranscribe(w http.ResponseWriter, r *http.Request) {
	if s.deps.TTS == nil && s.deps.VoiceProviders == nil {
		writeError(w, http.StatusServiceUnavailable, "voice engine unavailable")
		return
	}
	cfg := s.deps.ConfigStore.Get()
	if !cfg.STTEnabled {
		writeError(w, http.StatusConflict, "stt is disabled")
		return
	}
	backend := cfg.STTBackend
	language := "zh"
	hotwords := cfg.STTHotwords
	sampleRate := 16000
	q := r.URL.Query()
	sessionID := firstNonEmpty(q.Get("session_id"), q.Get("sessionId"), r.Header.Get("X-STT-Session-Id"))
	source := strings.ToLower(firstNonEmpty(q.Get("source"), r.Header.Get("X-STT-Source")))
	if sr, err := strconv.Atoi(firstNonEmpty(q.Get("sample_rate"), q.Get("sampleRate"), r.Header.Get("X-Audio-Sample-Rate"))); err == nil && sr > 0 {
		sampleRate = sr
	}
	var audioBytes []byte

	r.Body = http.MaxBytesReader(w, r.Body, 16<<20)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	if strings.HasPrefix(ct, "application/json") {
		var req voiceTranscribeRequest
		if err := decodeJSONLimit(r.Body, 16<<20, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		b64 := strings.TrimSpace(req.AudioBase64)
		if b64 == "" {
			b64 = strings.TrimSpace(req.AudioBase64Sn)
		}
		if b64 == "" {
			b64 = strings.TrimSpace(req.AudioB64)
		}
		decoded, err := base64.StdEncoding.DecodeString(b64)
		if err != nil || len(decoded) == 0 {
			writeError(w, http.StatusBadRequest, "valid audioBase64 is required")
			return
		}
		if !isValidWAVAudio(decoded, true) {
			writeError(w, http.StatusBadRequest, "invalid wav audio header")
			return
		}
		audioBytes = decoded
		if strings.TrimSpace(req.Backend) != "" {
			backend = strings.TrimSpace(req.Backend)
		}
		if strings.TrimSpace(req.Language) != "" {
			language = strings.TrimSpace(req.Language)
		}
		if len(req.Hotwords) > 0 {
			hotwords = req.Hotwords
		}
		if sid := firstNonEmpty(req.SessionID, req.SessionIDSn); sid != "" {
			sessionID = sid
		}
		if src := strings.ToLower(strings.TrimSpace(req.Source)); src != "" {
			source = src
		}
		if req.SampleRate > 0 {
			sampleRate = req.SampleRate
		} else if req.SampleRateC > 0 {
			sampleRate = req.SampleRateC
		}
	} else {
		raw, err := io.ReadAll(r.Body)
		if err != nil || len(raw) == 0 {
			writeError(w, http.StatusBadRequest, "non-empty audio body is required")
			return
		}
		if isWAVContentType(ct) && !isValidWAVAudio(raw, false) {
			writeError(w, http.StatusBadRequest, "invalid wav audio header")
			return
		}
		audioBytes = raw
		if qb := strings.TrimSpace(q.Get("backend")); qb != "" {
			backend = qb
		}
		if ql := strings.TrimSpace(q.Get("language")); ql != "" {
			language = ql
		}
		if qh := strings.TrimSpace(q.Get("hotwords")); qh != "" {
			hotwords = strings.Split(qh, ",")
		}
	}

	if backend == model.STTBackendApple && !(cfg.VoiceProviders.CloudEnabled && cfg.VoiceProviders.STTProvider != model.VoiceProviderLocal) {
		writeError(w, http.StatusBadRequest, "local STT disabled (sttBackend=apple)")
		return
	}

	packName := s.activePackSelfName(cfg.PackID)
	selectedHotwords := voice.SelectHotwords(hotwords, packName, "", voice.DefaultMaxSTTHotwords)

	tCtx, cancel := context.WithTimeout(r.Context(), 22*time.Second)
	defer cancel()

	var (
		out voiceprovider.STTResult
		err error
	)
	if s.deps.VoiceProviders != nil {
		out, err = s.deps.VoiceProviders.Transcribe(tCtx, voiceprovider.STTRequest{
			Audio:       audioBytes,
			ContentType: ct,
			SampleRate:  sampleRate,
			Language:    language,
			Hotwords:    selectedHotwords,
			Backend:     backend,
			PackID:      cfg.PackID,
			SessionID:   sessionID,
			Source:      source,
		})
	} else {
		var res tts.TranscribeResponse
		res, err = s.deps.TTS.TranscribeWithOptions(tCtx, audioBytes, tts.TranscribeOptions{
			Backend:     backend,
			Language:    language,
			Hotwords:    selectedHotwords,
			PackID:      cfg.PackID,
			SampleRate:  sampleRate,
			ContentType: ct,
			SessionID:   sessionID,
			Source:      source,
		})
		out = voiceprovider.STTResult{
			OK:           res.OK,
			Text:         res.Text,
			RawText:      res.RawText,
			Backend:      res.Backend,
			Engine:       res.Engine,
			Provider:     model.VoiceProviderLocal,
			Language:     res.Language,
			DurationSec:  res.DurationSec,
			DurationMs:   res.DurationMs,
			TrimmedMs:    res.TrimmedMs,
			LatencyMs:    res.LatencyMs,
			Degraded:     res.Degraded,
			Filtered:     res.Filtered,
			FilterReason: res.FilterReason,
		}
	}
	if err != nil {
		log.Printf("voice transcribe failed (backend=%s): %v", backend, err)
		writeError(w, http.StatusServiceUnavailable, err.Error())
		return
	}

	if out.Filtered {
		out.OK = true
		out.Text = ""
		out.RawText = ""
		out.Degraded = false
		if strings.TrimSpace(out.FilterReason) == "" {
			out.FilterReason = "filtered"
		}
		writeJSON(w, http.StatusOK, out)
		return
	}

	rawText := strings.TrimSpace(out.RawText)
	if rawText == "" {
		rawText = strings.TrimSpace(out.Text)
	}
	corrected, _ := voice.CorrectTranscript(out.Text, hotwords)
	corrected = strings.TrimSpace(corrected)
	if corrected == "" || isTranscriptPunctOrSpaceOnly(corrected) {
		out.OK = true
		out.Text = ""
		out.RawText = ""
		out.Filtered = true
		out.Degraded = false
		if strings.TrimSpace(out.FilterReason) == "" {
			out.FilterReason = "empty_transcript"
		}
		writeJSON(w, http.StatusOK, out)
		return
	}
	out.RawText = rawText
	out.Text = corrected
	if out.Degraded {
		s.emitVoiceDegraded("stt_fallback", cfg.VoiceProviders.STTProvider, model.VoiceProviderLocal, s.voiceGen.Load())
	}
	writeJSON(w, http.StatusOK, out)
}

func isTranscriptPunctOrSpaceOnly(s string) bool {
	for _, r := range s {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			return false
		}
	}
	return true
}

type voiceDictationRequest struct {
	AudioBase64 string   `json:"audio_base64"`
	AudioB64    string   `json:"audio_b64"`
	AudioB64Alt string   `json:"audioBase64"`
	AudioFormat string   `json:"audio_format"` // wav | pcm | pcm16 | raw
	Format      string   `json:"format"`
	SampleRate  int      `json:"sample_rate"`
	SampleRateC int      `json:"sampleRate"`
	Text        string   `json:"text"`
	DraftText   string   `json:"draft_text"`
	ActiveApp   string   `json:"active_app"`
	WindowTitle string   `json:"window_title"`
	RouteHint   string   `json:"route_hint"` // dictation | type | chat | ask_pet | dispatch | auto
	Language    string   `json:"language"`
	Backend     string   `json:"backend"`
	Hotwords    []string `json:"hotwords"`
}

// handleVoiceDictation implements POST /api/voice/dictation for short-input typing & intent routing.
func (s *Server) handleVoiceDictation(w http.ResponseWriter, r *http.Request) {
	start := time.Now()
	cfg := s.deps.ConfigStore.Get()

	var (
		audioBytes  []byte
		audioCT     string
		sampleRate  = 16000
		rawInput    string
		activeApp   string
		windowTitle string
		routeHint   string
		backend     = cfg.STTBackend
		language    = "zh"
		hotwords    = cfg.STTHotwords
	)

	r.Body = http.MaxBytesReader(w, r.Body, 16<<20)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	audioCT = ct
	if strings.HasPrefix(ct, "application/json") {
		var req voiceDictationRequest
		if err := decodeJSONLimit(r.Body, 16<<20, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		if req.SampleRate > 0 {
			sampleRate = req.SampleRate
		} else if req.SampleRateC > 0 {
			sampleRate = req.SampleRateC
		}
		audioFmt := strings.ToLower(strings.TrimSpace(req.AudioFormat))
		if audioFmt == "" {
			audioFmt = strings.ToLower(strings.TrimSpace(req.Format))
		}
		b64 := strings.TrimSpace(req.AudioBase64)
		if b64 == "" {
			b64 = strings.TrimSpace(req.AudioB64)
		}
		if b64 == "" {
			b64 = strings.TrimSpace(req.AudioB64Alt)
		}
		if b64 != "" {
			decoded, err := base64.StdEncoding.DecodeString(b64)
			if err != nil || len(decoded) == 0 {
				writeError(w, http.StatusBadRequest, "invalid audio_base64")
				return
			}
			switch audioFmt {
			case "pcm", "pcm16", "raw":
				if len(decoded) < 2 || len(decoded)%2 != 0 {
					writeError(w, http.StatusBadRequest, "invalid raw pcm16 audio payload")
					return
				}
				audioCT = "audio/pcm"
			case "wav", "audio/wav":
				if !isValidWAVAudio(decoded, false) {
					writeError(w, http.StatusBadRequest, "invalid wav audio header")
					return
				}
				audioCT = "audio/wav"
			default:
				if isValidWAVAudio(decoded, false) {
					audioCT = "audio/wav"
				} else if !strings.HasPrefix(string(decoded), "RIFF") && len(decoded) >= 2 && len(decoded)%2 == 0 && (req.SampleRate > 0 || req.SampleRateC > 0 || len(decoded) >= 64) {
					audioCT = "audio/pcm"
				} else {
					writeError(w, http.StatusBadRequest, "invalid wav or raw pcm16 audio payload")
					return
				}
			}
			audioBytes = decoded
		}
		rawInput = strings.TrimSpace(req.Text)
		if rawInput == "" {
			rawInput = strings.TrimSpace(req.DraftText)
		}
		activeApp = strings.TrimSpace(req.ActiveApp)
		windowTitle = strings.TrimSpace(req.WindowTitle)
		routeHint = strings.ToLower(strings.TrimSpace(req.RouteHint))
		if strings.TrimSpace(req.Backend) != "" {
			backend = strings.TrimSpace(req.Backend)
		}
		if strings.TrimSpace(req.Language) != "" {
			language = strings.TrimSpace(req.Language)
		}
		if len(req.Hotwords) > 0 {
			hotwords = req.Hotwords
		}
	} else {
		raw, err := io.ReadAll(r.Body)
		if err != nil || len(raw) == 0 {
			writeError(w, http.StatusBadRequest, "audio body or json text is required")
			return
		}
		if isWAVContentType(ct) && !isValidWAVAudio(raw, false) {
			writeError(w, http.StatusBadRequest, "invalid wav audio header")
			return
		}
		audioBytes = raw
		q := r.URL.Query()
		if sr, err := strconv.Atoi(strings.TrimSpace(q.Get("sample_rate"))); err == nil && sr > 0 {
			sampleRate = sr
		}
		activeApp = strings.TrimSpace(q.Get("active_app"))
		windowTitle = strings.TrimSpace(q.Get("window_title"))
		routeHint = strings.ToLower(strings.TrimSpace(q.Get("route_hint")))
		rawInput = strings.TrimSpace(q.Get("draft_text"))
		if b := strings.TrimSpace(q.Get("backend")); b != "" {
			backend = b
		}
		if lang := strings.TrimSpace(q.Get("language")); lang != "" {
			language = lang
		}
		if hw := strings.TrimSpace(q.Get("hotwords")); hw != "" {
			hotwords = strings.Split(hw, ",")
		}
	}

	if len(audioBytes) == 0 && rawInput == "" {
		writeError(w, http.StatusBadRequest, "either audio or text is required")
		return
	}

	packName := s.activePackSelfName(cfg.PackID)
	contextHint := strings.TrimSpace(activeApp + " " + windowTitle)
	selectedHotwords := voice.SelectHotwords(hotwords, packName, contextHint, voice.DefaultMaxSTTHotwords)

	rawText := rawInput
	engine := "text"
	degraded := false

	if len(audioBytes) > 0 {
		if !cfg.STTEnabled {
			writeError(w, http.StatusConflict, "stt is disabled")
			return
		}
		if backend == model.STTBackendApple && !(cfg.VoiceProviders.CloudEnabled && cfg.VoiceProviders.STTProvider != model.VoiceProviderLocal) {
			writeError(w, http.StatusBadRequest, "local STT disabled (sttBackend=apple)")
			return
		}
		if s.deps.VoiceProviders == nil && s.deps.TTS == nil {
			writeError(w, http.StatusServiceUnavailable, "voice engine unavailable")
			return
		}
		tCtx, cancel := context.WithTimeout(r.Context(), 22*time.Second)
		defer cancel()

		var (
			res voiceprovider.STTResult
			err error
		)
		if s.deps.VoiceProviders != nil {
			res, err = s.deps.VoiceProviders.Transcribe(tCtx, voiceprovider.STTRequest{
				Audio:       audioBytes,
				ContentType: audioCT,
				SampleRate:  sampleRate,
				Language:    language,
				Hotwords:    selectedHotwords,
				Backend:     backend,
				PackID:      cfg.PackID,
				Source:      "dictation",
			})
		} else {
			tr, tErr := s.deps.TTS.TranscribeWithOptions(tCtx, audioBytes, tts.TranscribeOptions{
				Backend:     backend,
				Language:    language,
				Hotwords:    selectedHotwords,
				PackID:      cfg.PackID,
				SampleRate:  sampleRate,
				ContentType: audioCT,
				Source:      "dictation",
			})
			err = tErr
			res = voiceprovider.STTResult{
				OK:           tr.OK,
				Text:         tr.Text,
				RawText:      tr.RawText,
				Backend:      tr.Backend,
				Engine:       tr.Engine,
				Degraded:     tr.Degraded,
				Filtered:     tr.Filtered,
				FilterReason: tr.FilterReason,
			}
		}
		if err != nil {
			if rawInput != "" {
				rawText = rawInput
				engine = "apple-fallback"
				degraded = true
			} else {
				writeError(w, http.StatusServiceUnavailable, err.Error())
				return
			}
		} else if res.Filtered {
			eng := firstNonEmpty(res.Engine, res.Backend, "stt")
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":           true,
				"text":         "",
				"raw_text":     "",
				"filtered":     true,
				"filterReason": res.FilterReason,
				"intent":       "dictation",
				"degraded":     false,
				"engine":       eng,
				"latency_ms":   int(time.Since(start).Milliseconds()),
			})
			return
		} else {
			rawText = res.Text
			engine = firstNonEmpty(res.Engine, res.Backend)
			degraded = res.Degraded
		}
	}

	corrected, _ := voice.CorrectTranscript(rawText, hotwords)
	polished := voice.CleanDictationFillers(corrected)
	intent := classifyDictationIntent(polished, routeHint, packName)

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"text":       polished,
		"raw_text":   rawText,
		"intent":     intent,
		"degraded":   degraded,
		"engine":     engine,
		"latency_ms": int(time.Since(start).Milliseconds()),
	})
}

func classifyDictationIntent(text, routeHint, packName string) string {
	switch routeHint {
	case "dictation", "type":
		return "dictation"
	case "chat", "ask_pet":
		return "chat"
	case "dispatch":
		return "dispatch"
	}
	if routeHint == "auto" {
		if agy.HeuristicShouldDispatch(text) {
			return "dispatch"
		}
		if packName != "" && strings.HasPrefix(strings.TrimSpace(text), packName) {
			return "chat"
		}
	}
	return "dictation"
}

// handleVoiceProviders implements GET /api/voice/providers returning sanitized provider statuses.
func (s *Server) handleVoiceProviders(w http.ResponseWriter, r *http.Request) {
	if s.deps.VoiceProviders == nil {
		writeError(w, http.StatusServiceUnavailable, "voice provider registry unavailable")
		return
	}
	writeJSON(w, http.StatusOK, s.deps.VoiceProviders.ListStatuses())
}

type voiceProviderTestRequest struct {
	Provider   string `json:"provider"`
	Capability string `json:"capability"` // stt | tts | both
}

func (s *Server) handleVoiceProvidersTest(w http.ResponseWriter, r *http.Request) {
	if s.deps.VoiceProviders == nil {
		writeError(w, http.StatusServiceUnavailable, "voice provider registry unavailable")
		return
	}
	var req voiceProviderTestRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	provider := strings.ToLower(strings.TrimSpace(req.Provider))
	if provider == "" {
		writeError(w, http.StatusBadRequest, "provider is required")
		return
	}
	res := s.deps.VoiceProviders.TestProvider(r.Context(), provider, req.Capability)
	if !res.OK {
		status := http.StatusBadRequest
		if strings.Contains(res.Error, "network") || strings.Contains(res.Error, "HTTP ") || strings.Contains(res.Error, "authentication") {
			status = http.StatusBadGateway
		}
		writeJSON(w, status, res)
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) activePackSelfName(packID string) string {
	if s.deps.PackLoader == nil {
		return ""
	}
	if pk, ok := s.deps.PackLoader.Get(packID); ok {
		if strings.TrimSpace(pk.SelfName) != "" {
			return strings.TrimSpace(pk.SelfName)
		}
		return strings.TrimSpace(pk.Name)
	}
	return ""
}

func maxSpokenRunesForVerbosity(verbosity, override string) int {
	switch strings.ToUpper(strings.TrimSpace(override)) {
	case "L0":
		return 48
	case "L1":
		return 110
	case "L2":
		return 240
	case "L3":
		return 140
	}
	switch strings.ToLower(strings.TrimSpace(verbosity)) {
	case model.VoiceVerbosityConcise:
		return 100
	case model.VoiceVerbosityBalanced:
		return 240
	case model.VoiceVerbosityTextOnly:
		return 60
	default:
		return 200
	}
}

type auditionRequest struct {
	VoiceID string        `json:"voiceId"`
	Emotion model.Emotion `json:"emotion"`
	Text    string        `json:"text"`
}

func (s *Server) handleVoiceAudition(w http.ResponseWriter, r *http.Request) {
	var req auditionRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	cfg := s.deps.ConfigStore.Get()
	if req.VoiceID == "" {
		req.VoiceID = cfg.VoiceID
	}
	req.VoiceID = voices.ResolveVoiceID(req.VoiceID)
	preset, ok := voices.Get(req.VoiceID)
	if !ok {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("invalid voiceId %q", req.VoiceID))
		return
	}
	if req.Emotion == "" {
		req.Emotion = preset.DefaultEmotion
	}
	if strings.TrimSpace(req.Text) == "" {
		req.Text = preset.SampleText
	}

	if !cfg.TTSEnabled && !cfg.STTEnabled {
		writeError(w, http.StatusConflict, "voice engine is disabled")
		return
	}
	turnCtx, turnGen := s.beginVoiceTurn()
	defer s.finishVoiceTurn(turnGen)
	s.deps.Machine.SetState(model.StateSpeaking, req.Text, req.Emotion, 6000, "chat", 5*time.Second)

	if !cfg.TTSEnabled {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"muted":       true,
			"degraded":    false,
			"runtimeMode": cfg.RuntimeMode,
		})
		return
	}

	synthCtx, cancel := context.WithCancel(turnCtx)
	defer cancel()
	go func() {
		select {
		case <-r.Context().Done():
			cancel()
		case <-synthCtx.Done():
		}
	}()

	if id, _, ok := s.synthesizeCached(synthCtx, req.Text, req.VoiceID, req.Emotion, preset.Speed); ok {
		if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":        true,
				"cancelled": true,
			})
			return
		}
		audioURL := "/audio/" + id + ".wav"
		s.broadcastAudioPlay(model.AudioPlayEvent{
			ID:        id,
			Gen:       int64(turnGen),
			URL:       audioURL,
			Cue:       "",
			Text:      "",
			Emotion:   req.Emotion,
			Interrupt: true,
		})
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":       true,
			"audioUrl": audioURL,
			"degraded": false,
		})
		return
	}

	if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":        true,
			"cancelled": true,
		})
		return
	}

	cue := cueForEmotion(req.Emotion)
	s.emitCueForVoiceWithGen(cue, req.VoiceID, "", req.Emotion, true, int64(turnGen))
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"degraded": true,
		"cue":      cue,
	})
}

type speakRequest struct {
	VoiceID     string        `json:"voiceId"`
	Emotion     model.Emotion `json:"emotion"`
	Text        string        `json:"text"`
	Interrupt   *bool         `json:"interrupt,omitempty"`
	FallbackCue *bool         `json:"fallbackCue,omitempty"`
}

func (s *Server) handleVoiceSpeak(w http.ResponseWriter, r *http.Request) {
	var req speakRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	text := strings.TrimSpace(req.Text)
	if text == "" {
		writeError(w, http.StatusBadRequest, "text is required")
		return
	}

	cfg := s.deps.ConfigStore.Get()
	if !cfg.TTSEnabled && !cfg.STTEnabled {
		writeError(w, http.StatusConflict, "voice engine is disabled")
		return
	}
	if !cfg.TTSEnabled {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"muted":       true,
			"degraded":    false,
			"runtimeMode": cfg.RuntimeMode,
		})
		return
	}

	voiceID := strings.TrimSpace(req.VoiceID)
	if voiceID == "" {
		voiceID = cfg.VoiceID
	}
	voiceID = voices.ResolveVoiceID(voiceID)
	preset, ok := voices.Get(voiceID)
	if !ok {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("invalid voiceId %q", voiceID))
		return
	}
	emotion := req.Emotion
	if emotion == "" {
		emotion = preset.DefaultEmotion
	}
	interrupt := true
	if req.Interrupt != nil {
		interrupt = *req.Interrupt
	}
	fallbackCue := true
	if req.FallbackCue != nil {
		fallbackCue = *req.FallbackCue
	}

	turnCtx, turnGen := s.beginVoiceTurn()
	defer s.finishVoiceTurn(turnGen)
	synthCtx, cancel := context.WithCancel(turnCtx)
	defer cancel()
	go func() {
		select {
		case <-r.Context().Done():
			cancel()
		case <-synthCtx.Done():
		}
	}()

	if id, _, ok := s.synthesizeCached(synthCtx, text, voiceID, emotion, preset.Speed); ok {
		if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":        true,
				"cancelled": true,
			})
			return
		}
		audioURL := "/audio/" + id + ".wav"
		s.broadcastAudioPlay(model.AudioPlayEvent{
			ID:        id,
			Gen:       int64(turnGen),
			URL:       audioURL,
			Cue:       "",
			Text:      "",
			Emotion:   emotion,
			Interrupt: interrupt,
		})
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":       true,
			"audioUrl": audioURL,
			"degraded": false,
		})
		return
	}

	if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":        true,
			"cancelled": true,
		})
		return
	}

	if fallbackCue {
		cue := cueForEmotion(emotion)
		s.emitCueForVoiceWithGen(cue, voiceID, "", emotion, interrupt, int64(turnGen))
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":       true,
			"degraded": true,
			"cue":      cue,
		})
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"degraded": true,
	})
}

type voiceSetupRequest struct {
	DownloadModels *bool  `json:"downloadModels,omitempty"`
	Mirror         string `json:"mirror,omitempty"`
	AutoStart      *bool  `json:"autoStart,omitempty"`
	Force          bool   `json:"force,omitempty"`
}

type voiceUninstallRequest struct {
	RemoveModels bool `json:"removeModels,omitempty"`
	KeepRuntime  bool `json:"keepRuntime,omitempty"`
}

type voiceUnloadRequest struct {
	Target string `json:"target"` // stt | tts | all (default: "stt")
}

func (s *Server) handleVoiceUnload(w http.ResponseWriter, r *http.Request) {
	var req voiceUnloadRequest
	if r.Body != nil {
		if err := decodeJSON(r.Body, &req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
	}
	target := strings.ToLower(strings.TrimSpace(req.Target))
	if target == "" {
		target = "stt"
	}
	switch target {
	case "stt", "tts", "all":
	default:
		writeError(w, http.StatusBadRequest, "invalid target (expected stt, tts, or all)")
		return
	}

	if s.deps.TTS == nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":      true,
			"target":  target,
			"skipped": true,
		})
		return
	}

	skipped, err := s.deps.TTS.UnloadModels(r.Context(), target)
	if err != nil {
		writeError(w, http.StatusServiceUnavailable, err.Error())
		return
	}
	resp := map[string]any{
		"ok":     true,
		"target": target,
	}
	if skipped {
		resp["skipped"] = true
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) enrichVoiceRuntimeStatus(ctx context.Context, st tts.VoiceRuntimeStatus) tts.VoiceRuntimeStatus {
	if s.deps.TTS != nil {
		info := s.deps.TTS.ProcessInfo(ctx)
		st.ProcessStatus = info.Status
		st.ProcessPID = info.PID
		st.ProcessMemMB = info.MemMB
		st.ProcessRSSMB = info.RSSMB
		st.MetalActiveMB = info.MetalActiveMB
		st.MetalPeakMB = info.MetalPeakMB
		st.MetalCacheMB = info.MetalCacheMB
	} else {
		st.ProcessStatus = tts.StatusSleeping
	}
	return st
}

func (s *Server) handleVoiceRuntime(w http.ResponseWriter, r *http.Request) {
	if s.deps.VoiceRuntime == nil {
		writeError(w, http.StatusServiceUnavailable, "voice runtime manager unavailable")
		return
	}
	writeJSON(w, http.StatusOK, s.enrichVoiceRuntimeStatus(r.Context(), s.deps.VoiceRuntime.Status()))
}

func (s *Server) handleVoiceStop(w http.ResponseWriter, r *http.Request) {
	s.cancelVoiceTurn()
	s.broadcastAudioStop("voice_stopped")
	if s.deps.TTS != nil {
		s.deps.TTS.StopProcess(r.Context())
	}

	var status tts.VoiceRuntimeStatus
	if s.deps.VoiceRuntime != nil {
		status = s.enrichVoiceRuntimeStatus(r.Context(), s.deps.VoiceRuntime.Status())
		s.broadcastEvent("voice_setup_progress", status)
	} else {
		status = s.enrichVoiceRuntimeStatus(r.Context(), tts.VoiceRuntimeStatus{State: tts.RuntimeStateIdle})
	}
	writeJSON(w, http.StatusOK, status)
}

func (s *Server) handleVoiceSetup(w http.ResponseWriter, r *http.Request) {
	if s.deps.VoiceRuntime == nil {
		writeError(w, http.StatusServiceUnavailable, "voice runtime manager unavailable")
		return
	}
	var req voiceSetupRequest
	if r.Body != nil {
		if err := decodeJSON(r.Body, &req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
	}
	downloadModels := true
	if req.DownloadModels != nil {
		downloadModels = *req.DownloadModels
	}
	autoStart := true
	if req.AutoStart != nil {
		autoStart = *req.AutoStart
	}
	mirror := strings.TrimSpace(req.Mirror)
	if mirror == "" {
		mirror = "auto"
	}

	opts := tts.SetupOptions{
		DownloadModels: downloadModels,
		Mirror:         mirror,
		Force:          req.Force,
	}
	status, doneCh, err := s.deps.VoiceRuntime.StartSetup(s.closeCtx, opts, func(st tts.VoiceRuntimeStatus) {
		s.broadcastEvent("voice_setup_progress", st)
	})
	if err != nil {
		if errors.Is(err, tts.ErrSetupInProgress) {
			writeJSON(w, http.StatusAccepted, status)
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	s.broadcastEvent("voice_setup_progress", status)

	go func() {
		setupErr := <-doneCh
		if setupErr != nil || !autoStart || s.closeCtx.Err() != nil {
			return
		}
		if s.deps.ConfigStore != nil {
			cur := s.deps.ConfigStore.Get()
			if cur.RuntimeMode != model.RuntimeModeSuper {
				superMode := model.RuntimeModeSuper
				if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{RuntimeMode: &superMode}); uErr == nil && s.deps.Machine != nil {
					s.deps.Machine.BroadcastConfig(updated)
				}
			}
		}
		if s.deps.TTS != nil {
			ttsEnabled := true
			if s.deps.ConfigStore != nil {
				ttsEnabled = s.deps.ConfigStore.Get().TTSEnabled
			}
			if ttsEnabled {
				wCtx, cancel := context.WithTimeout(s.closeCtx, 35*time.Second)
				defer cancel()
				_ = s.deps.TTS.Warmup(wCtx)
			}
		}
	}()

	writeJSON(w, http.StatusAccepted, status)
}

func (s *Server) handleVoiceUninstall(w http.ResponseWriter, r *http.Request) {
	if s.deps.VoiceRuntime == nil {
		writeError(w, http.StatusServiceUnavailable, "voice runtime manager unavailable")
		return
	}
	var req voiceUninstallRequest
	if r.Body != nil {
		if err := decodeJSON(r.Body, &req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
	}
	if req.KeepRuntime && !req.RemoveModels {
		writeError(w, http.StatusBadRequest, "keepRuntime requires removeModels=true")
		return
	}

	s.cancelVoiceTurn()
	s.broadcastAudioStop("voice_uninstall")
	if s.deps.TTS != nil {
		s.deps.TTS.StopProcess(r.Context())
	}
	if !req.KeepRuntime && s.deps.Companion != nil {
		s.deps.Companion.Close()
	}

	if err := s.deps.VoiceRuntime.Uninstall(r.Context(), tts.UninstallOptions{
		RemoveModels: req.RemoveModels,
		KeepRuntime:  req.KeepRuntime,
	}); err != nil {
		if errors.Is(err, tts.ErrSetupInProgress) {
			writeError(w, http.StatusConflict, err.Error())
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	if !req.KeepRuntime && s.deps.ConfigStore != nil {
		minimalMode := model.RuntimeModeMinimal
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{RuntimeMode: &minimalMode}); uErr == nil && s.deps.Machine != nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}

	status := s.enrichVoiceRuntimeStatus(r.Context(), s.deps.VoiceRuntime.Status())
	s.broadcastEvent("voice_setup_progress", status)
	writeJSON(w, http.StatusOK, status)
}
