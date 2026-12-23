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

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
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
	Mode   string `json:"mode"`   // auto | dispatch
	Target string `json:"target"` // app_sidebar | cli
}

type voiceInputResponse struct {
	OK             bool   `json:"ok"`
	Route          string `json:"route"`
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

	// Cancel any in-flight voice output or active showcase before starting a new turn.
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
		msg := "好嘛，已经把表情动作演示停下来啦~"
		em := p.EmotionForState(model.StateIdle)
		s.deps.Machine.SetState(model.StateIdle, msg, em, 3200, "status", 0)
		s.emitCueForVoice(model.CuePoke, cfg.VoiceID, "", em, true)
		s.emitVoiceTurnDone(turnGen, cfg.TTSEnabled, "chat")
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "chat",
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
			s.emitCue(model.CueError, "", model.EmotionWorried, true)
			s.emitVoiceTurnDone(turnGen, cfg.TTSEnabled, "error")
			writeError(w, http.StatusBadGateway, err.Error())
			return
		}
		log.Printf("voice input (mode=dispatch): target=%s route=%s convID=%s lsConnected=%v", target, route, convID, s.deps.Dispatcher.LSConnected())
		s.trackDispatchedTask(convID, text, route)
		ack := p.PickLineForUser("dispatch", cfg.UserNickname)
		s.deps.Machine.SetState(model.StateWorking, ack, p.EmotionForState(model.StateHappy), 5000, "chat", 0)
		go func() {
			hasAudio := s.speakSingle(turnCtx, turnGen, ack, cfg.VoiceID, p.EmotionForState(model.StateHappy), model.CueHappy, true)
			if turnCtx.Err() == nil {
				s.emitVoiceTurnDone(turnGen, hasAudio, route)
			}
		}()
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:             true,
			Route:          route,
			ConversationID: convID,
		})
		return
	}

	// mode == "auto": fast-path explicit expression/motion showcase requests, otherwise consult companion brain.
	if agy.IsShowcaseIntent(text) {
		go s.runVoiceShowcase(turnCtx, turnGen, cfg, p)
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "showcase",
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

	sentCh := make(chan string, 32)
	splitter := agy.NewSentenceSplitter(4)
	emotion := p.EmotionForState(model.StateSpeaking)
	var showcaseRequested atomic.Bool

	// Start ordered sentence TTS consumer goroutine.
	go s.consumeSpeechQueue(turnCtx, turnGen, sentCh, cfg.VoiceID, emotion, &showcaseRequested)

	// Build 4-layer dynamic persona prompt + runtime context (Pack identity + live SystemSnapshot + clock).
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
	liveSystemSummary := s.enrichedSystemSummary()
	rtCtx := personas.RuntimeContext{
		Now:             now,
		MoodScore:       s.deps.Machine.MoodScore(),
		SystemSummary:   liveSystemSummary,
		SessionsSummary: s.deps.Machine.SessionsSummary(),
	}
	dynamicPrompt := personas.BuildSystemPrompt(p, activePack, cfg, rtCtx)
	compCtx := agy.CompanionContext{
		PackSelfName:    packSelfName,
		PackBio:         packBio,
		SystemSummary:   rtCtx.SystemSummary,
		SessionsSummary: rtCtx.SessionsSummary,
		Now:             now,
	}

	// Run companion brain turn asynchronously so sentences stream immediately.
	go func() {
		defer close(sentCh)

		var fullReply strings.Builder
		reply, err := s.deps.Companion.ChatWithContext(
			turnCtx,
			dynamicPrompt,
			compCtx,
			text,
			func(route string, dispatchPrompt string) {
				switch route {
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
				if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
					return
				}
				fullReply.WriteString(delta)
				for _, clause := range splitter.Feed(delta) {
					s.enqueueSentence(turnCtx, turnGen, sentCh, clause, emotion)
				}
			},
		)
		if err != nil && turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			log.Printf("companion brain turn failed (falling back): %v", err)
			if agy.IsStopShowcaseIntent(text) {
				reportRoute("chat", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, "好嘛，那我就先停下表情演示啦~", emotion)
				return
			}
			if agy.IsShowcaseIntent(text) {
				showcaseRequested.Store(true)
				reportRoute("showcase", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, p.PickLineForUser("showcase_start", cfg.UserNickname), emotion)
				return
			}
			// Offline / no-agy graceful fallback: use local heuristic router + persona line (session-only, never CLI).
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
			fallback := "唔…我刚刚大脑信号闪断了一下，没处理到你的问题，可以再跟我说一遍吗？"
			s.enqueueSentence(turnCtx, turnGen, sentCh, fallback, model.EmotionWorried)
			return
		}

		if turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			if rem := splitter.Flush(); rem != "" {
				s.enqueueSentence(turnCtx, turnGen, sentCh, rem, emotion)
			}
			if (reply.IsShowcase || showcaseRequested.Load()) && strings.TrimSpace(reply.SpokenText) == "" {
				s.enqueueSentence(turnCtx, turnGen, sentCh, p.PickLineForUser("showcase_start", cfg.UserNickname), emotion)
			}
			log.Printf("voice input (mode=auto): chat completed (userChars=%d replyChars=%d dispatch=%v showcase=%v)",
				len([]rune(text)), len([]rune(strings.TrimSpace(reply.SpokenText))), reply.IsDispatch, reply.IsShowcase)
		}
		reportRoute("chat", "")
	}()

	// Wait briefly for route classification so the HTTP response carries accurate route & conversationId.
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
		ConversationID: res.convID,
	})
}

type voiceWarmupRequest struct {
	Target string `json:"target"` // stt | tts | both | companion (default: stt + companion when active)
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
		if !cfg.TTSEnabled && !cfg.STTEnabled {
			writeError(w, http.StatusConflict, "voice engine is disabled")
			return
		}
		if !cfg.STTEnabled {
			writeError(w, http.StatusConflict, "stt is disabled")
			return
		}
		if !cfg.CompanionEnabled {
			writeError(w, http.StatusConflict, "companion engine is disabled")
			return
		}
	}

	if cfg.CompanionEnabled && (target == "" || target == "companion") && s.deps.Companion != nil {
		go s.deps.Companion.Warmup()
	}
	// Trigger a non-blocking refresh of the resource snapshot cache while the user speaks.
	ttsURL := ""
	if s.deps.TTS != nil {
		ttsURL = s.deps.TTS.BaseURL()
	}
	ttsStatus, sttStatus, companionStatus := s.computeServiceStatuses(cfg)
	_, _ = state.CachedReadOnlyResources(s.closeCtx, ttsURL, ttsStatus)
	if s.deps.TTS != nil {
		wantSTT := cfg.STTEnabled && cfg.STTBackend != "" && cfg.STTBackend != model.STTBackendApple && (target == "" || target == "stt" || target == "both")
		wantTTS := cfg.TTSEnabled && (target == "tts" || target == "both")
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
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"ttsStatus":       ttsStatus,
		"sttStatus":       sttStatus,
		"companionStatus": companionStatus,
		"sttBackend":      cfg.STTBackend,
	})
}

type voiceTranscribeRequest struct {
	AudioBase64 string   `json:"audioBase64"`
	Backend     string   `json:"backend"`
	Language    string   `json:"language"`
	Hotwords    []string `json:"hotwords"`
}

func (s *Server) handleVoiceTranscribe(w http.ResponseWriter, r *http.Request) {
	if s.deps.TTS == nil {
		writeError(w, http.StatusServiceUnavailable, "voice engine unavailable")
		return
	}
	cfg := s.deps.ConfigStore.Get()
	if !cfg.STTEnabled {
		writeError(w, http.StatusConflict, "stt is disabled")
		return
	}
	backend := cfg.STTBackend
	language := "auto"
	hotwords := cfg.STTHotwords
	var audioBytes []byte

	r.Body = http.MaxBytesReader(w, r.Body, 16<<20)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	if strings.HasPrefix(ct, "application/json") {
		var req voiceTranscribeRequest
		if err := decodeJSON(r.Body, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(req.AudioBase64))
		if err != nil || len(decoded) == 0 {
			writeError(w, http.StatusBadRequest, "valid audioBase64 is required")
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
	} else {
		raw, err := io.ReadAll(r.Body)
		if err != nil || len(raw) == 0 {
			writeError(w, http.StatusBadRequest, "non-empty audio body is required")
			return
		}
		audioBytes = raw
		if q := strings.TrimSpace(r.URL.Query().Get("backend")); q != "" {
			backend = q
		}
		if q := strings.TrimSpace(r.URL.Query().Get("language")); q != "" {
			language = q
		}
	}

	if backend == model.STTBackendApple {
		writeError(w, http.StatusBadRequest, "local STT disabled (sttBackend=apple)")
		return
	}

	tCtx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
	defer cancel()
	res, err := s.deps.TTS.Transcribe(tCtx, audioBytes, backend, language, hotwords, cfg.PackID)
	if err != nil {
		log.Printf("voice transcribe failed (backend=%s): %v", backend, err)
		writeError(w, http.StatusServiceUnavailable, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleVoiceBargeIn(w http.ResponseWriter, r *http.Request) {
	s.cancelVoiceTurn()
	s.deps.Machine.StopShowcase()

	s.broadcastAudioStop("barge_in")

	snap := s.deps.Machine.Snapshot()
	if snap.State == model.StateSpeaking || snap.State == model.StateThinking {
		if len(snap.ActiveSessions) > 0 {
			s.deps.Machine.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "", 0)
		} else {
			s.deps.Machine.SetState(model.StateIdle, "", model.EmotionNeutral, 0, "", 0)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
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

	// Cancel any in-flight voice audition / synthesis before starting a new audition turn.
	if !cfg.TTSEnabled && !cfg.STTEnabled {
		writeError(w, http.StatusConflict, "voice engine is disabled")
		return
	}
	turnCtx, turnGen := s.beginVoiceTurn()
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

	// Respect both client cancellation and barge-in cancellation.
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

	// Degrade gracefully when TTS engine is not installed/running.
	cue := cueForEmotion(req.Emotion)
	s.emitCueForVoice(cue, req.VoiceID, "", req.Emotion, true)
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

// handleVoiceSpeak synthesizes and broadcasts a one-shot TTS clip without mutating
// pet state or emitting a duplicate bubble (used by client-choreographed events like
// character pack switch entrances).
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
		s.emitCueForVoice(cue, voiceID, "", emotion, interrupt)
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
}

func (s *Server) handleVoiceRuntime(w http.ResponseWriter, r *http.Request) {
	if s.deps.VoiceRuntime == nil {
		writeError(w, http.StatusServiceUnavailable, "voice runtime manager unavailable")
		return
	}
	writeJSON(w, http.StatusOK, s.deps.VoiceRuntime.Status())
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

	s.cancelVoiceTurn()
	s.broadcastAudioStop("voice_uninstall")
	if s.deps.TTS != nil {
		s.deps.TTS.Shutdown(r.Context())
	}
	if s.deps.Companion != nil {
		s.deps.Companion.Close()
	}

	if err := s.deps.VoiceRuntime.Uninstall(r.Context(), tts.UninstallOptions{
		RemoveModels: req.RemoveModels,
	}); err != nil {
		if errors.Is(err, tts.ErrSetupInProgress) {
			writeError(w, http.StatusConflict, err.Error())
			return
		}
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}

	if s.deps.ConfigStore != nil {
		minimalMode := model.RuntimeModeMinimal
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{RuntimeMode: &minimalMode}); uErr == nil && s.deps.Machine != nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}

	status := s.deps.VoiceRuntime.Status()
	s.broadcastEvent("voice_setup_progress", status)
	writeJSON(w, http.StatusOK, status)
}
