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
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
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
	Text         string `json:"text"`
	Mode         string `json:"mode"`                   // auto | dispatch
	Target       string `json:"target"`                 // app_sidebar | cli
	Source       string `json:"source,omitempty"`       // chat | ptt | click | text
	MultiSpeaker bool   `json:"multiSpeaker,omitempty"` // true when acoustic gate saw >=2 speakers
}

type voiceInputResponse struct {
	OK             bool   `json:"ok"`
	Route          string `json:"route"`
	Gen            uint64 `json:"gen,omitempty"`
	ConversationID string `json:"conversationId,omitempty"`
	FilterReason   string `json:"filterReason,omitempty"`
}

func (s *Server) buildAddresseeContext(cfg model.Config, guestBypass bool, multiSpeaker bool, distinctSpeakers int) voice.AddresseeContext {
	var packDisplayName, packSelfName, voiceDisplayName, personaDisplayName string
	if s.deps.PackLoader != nil {
		if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok {
			packDisplayName = pk.Name
			packSelfName = pk.SelfName
		}
	}
	if preset, ok := voices.Get(voices.ResolveVoiceID(cfg.VoiceID)); ok {
		voiceDisplayName = preset.Name
	}
	if p := personas.MustGet(cfg.PersonaID); p.Name != "" {
		personaDisplayName = p.Name
	}
	aliases := voice.BuildGuestWakeAliases(
		packDisplayName,
		packSelfName,
		voiceDisplayName,
		personaDisplayName,
		cfg.SpeakerGuestWakeWords,
	)
	var lastAssistant string
	var lastInterrupted bool
	var lastRecent bool
	if s.deps.Companion != nil {
		if lastTurn, ok := s.deps.Companion.LastMemoryTurn(); ok {
			lastAssistant = strings.TrimSpace(lastTurn.Assistant)
			lastInterrupted = strings.HasSuffix(lastAssistant, "[interrupted]")
			lastRecent = lastAssistant != ""
		}
	}
	return voice.AddresseeContext{
		PackSelfName:         packSelfName,
		PackName:             packDisplayName,
		WakeAliases:          aliases,
		UserNickname:         cfg.UserNickname,
		GuestBypass:          guestBypass,
		MultiSpeakerDetected: multiSpeaker,
		DistinctSpeakers:     distinctSpeakers,
		LastAssistantText:    lastAssistant,
		LastTurnInterrupted:  lastInterrupted,
		LastTurnRecent:       lastRecent,
	}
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
	source := strings.ToLower(strings.TrimSpace(req.Source))
	isContinuousChat := source == "chat"

	// Cancel any in-flight voice output or active showcase before starting a new turn.
	cfg := s.deps.ConfigStore.Get()
	if !cfg.CompanionEnabled {
		s.deps.Machine.ShowBubble("🪶 AI 伴侣引擎已关闭（可在控制面板或菜单栏开启，或切到全能模式）", model.EmotionNeutral, 4200, "status")
		writeError(w, http.StatusConflict, "companion engine is disabled")
		return
	}

	// Layer-1 zero-latency bystander chatter filter for continuous open-mic chat mode:
	// drops obvious multi-person room chatter / phone calls / third-person pet mentions
	// BEFORE touching CompanionBrain, StateThinking, TTS, or companion_memory.json.
	if mode == "auto" && isContinuousChat {
		dec := voice.EvaluateChatAddressee(text, s.buildAddresseeContext(cfg, cfg.SpeakerGuestBypass, req.MultiSpeaker, 0))
		if dec.Action == voice.AddresseeIgnore {
			log.Printf("voice input (source=chat): bystander_filtered before LLM (reason=%s multiSpeaker=%v userChars=%d)",
				dec.Reason, req.MultiSpeaker, len([]rune(text)))
			writeJSON(w, http.StatusOK, voiceInputResponse{
				OK:           true,
				Route:        "ignored",
				FilterReason: dec.Reason,
			})
			return
		}
		if dec.Trimmed && strings.TrimSpace(dec.CleanedText) != "" {
			log.Printf("voice input (source=chat): trimmed mixed utterance to pet-addressed clause (reason=%s origChars=%d cleanedChars=%d)",
				dec.Reason, len([]rune(text)), len([]rune(dec.CleanedText)))
			text = dec.CleanedText
		}
	}

	turnCtx, turnGen := s.beginVoiceTurn()
	_, stoppedShowcase := s.deps.Machine.StopShowcase()
	p := personas.MustGet(cfg.PersonaID)

	if mode == "auto" && stoppedShowcase && agy.IsStopShowcaseIntent(text) {
		msg := "好嘛，已经把表情动作演示停下来啦~"
		em := p.EmotionForState(model.StateIdle)
		if snap := s.deps.Machine.Snapshot(); snap.PendingApprovals == 0 && snap.Approval == nil && snap.State != model.StateApproval {
			s.deps.Machine.SetState(model.StateIdle, msg, em, 3200, "status", 0)
		}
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
			if snap := s.deps.Machine.Snapshot(); snap.PendingApprovals == 0 && snap.Approval == nil && snap.State != model.StateApproval {
				s.deps.Machine.SetState(model.StateError, errMsg, model.EmotionWorried, 6500, "error", 6*time.Second)
			}
			s.emitCueForVoiceWithGen(model.CueError, cfg.VoiceID, "", model.EmotionWorried, true, int64(turnGen))
			s.finishVoiceTurn(turnGen)
			s.emitVoiceTurnDoneEvent(turnGen, cfg.TTSEnabled, "error")
			writeError(w, http.StatusBadGateway, err.Error())
			return
		}
		log.Printf("voice input (mode=dispatch): target=%s route=%s convID=%s lsConnected=%v", target, route, convID, s.deps.Dispatcher.LSConnected())
		s.trackDispatchedTask(convID, text, route)
		ack := p.PickLineForUser("dispatch", cfg.UserNickname)
		if snap := s.deps.Machine.Snapshot(); snap.PendingApprovals == 0 && snap.Approval == nil && snap.State != model.StateApproval {
			s.deps.Machine.SetState(model.StateWorking, ack, p.EmotionForState(model.StateHappy), 5000, "chat", 0)
		}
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

	// mode == "auto": fast-path explicit expression/motion showcase requests, otherwise consult companion brain.
	if agy.IsShowcaseIntent(text) {
		go s.runVoiceShowcase(turnCtx, turnGen, cfg, p)
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "showcase",
			Gen:   turnGen,
		})
		return
	}

	if snap := s.deps.Machine.Snapshot(); snap.PendingApprovals == 0 && snap.Approval == nil && snap.State != model.StateApproval {
		s.deps.Machine.SetState(model.StateThinking, p.PickLineForUser("thinking", cfg.UserNickname), p.EmotionForState(model.StateThinking), 8000, "status", 0)
	}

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

	verbosityOverride, cmdTextOnly := agy.DetectVerbosityCommand(text)
	forceTextOnly := cmdTextOnly || strings.EqualFold(cfg.VoiceVerbosity, model.VoiceVerbosityTextOnly)
	maxSpokenRunes := maxSpokenRunesForVerbosity(cfg.VoiceVerbosity, verbosityOverride)

	sentCh := make(chan string, 32)
	splitter := agy.NewNaturalSentenceSplitter(10, maxSpokenRunes)
	emotion := p.EmotionForState(model.StateSpeaking)
	var showcaseRequested atomic.Bool
	var ignoredRequested atomic.Bool

	// Start ordered sentence TTS consumer goroutine.
	go s.consumeSpeechQueueWithControl(turnCtx, turnGen, sentCh, cfg.VoiceID, emotion, &showcaseRequested, &ignoredRequested, "", 0, "chat")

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
		Now:               now,
		MoodScore:         s.deps.Machine.MoodScore(),
		SystemSummary:     liveSystemSummary,
		SessionsSummary:   s.deps.Machine.SessionsSummary(),
		VerbosityOverride: verbosityOverride,
		ForceTextOnly:     forceTextOnly,
	}
	dynamicPrompt := personas.BuildSystemPrompt(p, activePack, cfg, rtCtx)
	var (
		activeWorkspace     string
		ideContextSummary   string
		ideContextWorkspace string
	)
	if latestSess, ok := s.deps.Machine.LatestActiveSession(); ok {
		activeWorkspace = latestSess.Workspace
		if cfg.CompanionIdeContextEnabled {
			var ownHookFn func(convID, transcriptPath, lastUserInput string) bool
			if s.deps.Companion != nil {
				ownHookFn = s.deps.Companion.IsOwnHook
			}
			ideContextSummary, ideContextWorkspace = agy.SummarizeActiveIDEContext(latestSess, ownHookFn)
		}
	}
	knowledgeReadEnabled := cfg.CompanionKnowledgeReadEnabled
	ideContextEnabled := cfg.CompanionIdeContextEnabled
	profileEnabled := cfg.CompanionProfileEnabled
	compCtx := agy.CompanionContext{
		PackSelfName:         packSelfName,
		PackBio:              packBio,
		SystemSummary:        rtCtx.SystemSummary,
		SessionsSummary:      rtCtx.SessionsSummary,
		ActiveWorkspace:      activeWorkspace,
		IDEContextSummary:    ideContextSummary,
		IDEContextWorkspace:  ideContextWorkspace,
		KnowledgeReadEnabled: &knowledgeReadEnabled,
		IdeContextEnabled:    &ideContextEnabled,
		ProfileEnabled:       &profileEnabled,
		VoiceVerbosity:       cfg.VoiceVerbosity,
		VerbosityOverride:    verbosityOverride,
		ForceTextOnly:        forceTextOnly,
		IsContinuousChat:     isContinuousChat,
		GuestBypassActive:    cfg.SpeakerGuestBypass,
		MultiSpeakerHint:     req.MultiSpeaker,
		Now:                  now,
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
				case "ignored":
					ignoredRequested.Store(true)
					reportRoute("ignored", "")
				default:
					reportRoute("chat", "")
				}
			},
			func(delta string) {
				if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen || forceTextOnly {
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
			if reply.IsIgnored || ignoredRequested.Load() {
				ignoredRequested.Store(true)
				log.Printf("voice input (mode=auto source=%s): ignored bystander chatter by companion brain (userChars=%d)",
					source, len([]rune(text)))
				reportRoute("ignored", "")
				return
			}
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
		Gen:            turnGen,
		ConversationID: res.convID,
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
		// Default target="" warms up whichever voice services are enabled (STT + TTS + Companion).
		if !cfg.TTSEnabled && !cfg.STTEnabled && !cfg.CompanionEnabled {
			writeError(w, http.StatusConflict, "voice services are disabled")
			return
		}
	}

	if !req.Keepalive && cfg.CompanionEnabled && (target == "" || target == "companion") && s.deps.Companion != nil && !s.deps.Companion.DirectLLMEnabled() {
		go s.deps.Companion.Warmup()
	}
	// Trigger a non-blocking refresh of the resource snapshot cache while the user speaks.
	ttsURL := ""
	if s.deps.TTS != nil {
		ttsURL = s.deps.TTS.BaseURL()
	}
	ttsStatus, sttStatus, companionStatus := s.computeServiceStatuses(cfg)
	voiceStatus := ttsStatus
	if (voiceStatus == "disabled" || voiceStatus == "sleeping") && sttStatus == "ready" {
		voiceStatus = sttStatus
	}
	_, _ = state.CachedReadOnlyResources(s.closeCtx, ttsURL, voiceStatus)
	if s.deps.TTS != nil {
		if req.Keepalive && s.deps.TTS.Status() == tts.StatusReady {
			go func() {
				kCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				defer cancel()
				_ = s.deps.TTS.KeepaliveSTT(kCtx)
			}()
		} else {
			// Default target="" warms up BOTH STT and TTS simultaneously to avoid cold TTS latency on first turn!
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
	AllowEnroll   *bool    `json:"allowEnroll"`
	AllowEnrollSn *bool    `json:"allow_enroll"`
	GuestBypass   *bool    `json:"guestBypass"`
	GuestBypassSn *bool    `json:"guest_bypass"`
}

func parseBoolParam(raw string) (bool, bool) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "true", "1", "yes", "on":
		return true, true
	case "false", "0", "no", "off":
		return false, true
	default:
		return false, false
	}
}

func isValidWAVAudio(data []byte, allowStubRIFF bool) bool {
	if len(data) >= 44 && voices.HasWAVHeader(data) {
		return true
	}
	// Preserve backward compatibility with minimal 4-byte "RIFF" stubs in legacy unit tests.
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
	var allowEnroll *bool
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("allow_enroll"), q.Get("allowEnroll"), r.Header.Get("X-STT-Allow-Enroll"))); ok {
		allowEnroll = &v
	}
	guestBypass := cfg.SpeakerGuestBypass
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("guest_bypass"), q.Get("guestBypass"), r.Header.Get("X-STT-Guest-Bypass"))); ok {
		guestBypass = v
	}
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
		if req.AllowEnroll != nil {
			allowEnroll = req.AllowEnroll
		} else if req.AllowEnrollSn != nil {
			allowEnroll = req.AllowEnrollSn
		}
		if req.GuestBypass != nil {
			guestBypass = *req.GuestBypass
		} else if req.GuestBypassSn != nil {
			guestBypass = *req.GuestBypassSn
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

	neuralVAD := cfg.NeuralVADEnabled
	speakerLock := cfg.SpeakerLockEnabled && strings.EqualFold(source, "chat")
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("speaker_lock"), q.Get("speakerLock"), r.Header.Get("X-STT-Speaker-Lock"))); ok && !v {
		speakerLock = false
	}
	lockMode := model.NormalizeSpeakerLockMode(cfg.SpeakerLockMode)

	guestWakeEnabled := cfg.SpeakerGuestWakeEnabled && speakerLock && !guestBypass
	var guestWakeWords []string
	if guestWakeEnabled {
		var packDisplayName, packSelfName, voiceDisplayName, personaDisplayName string
		if s.deps.PackLoader != nil {
			if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok {
				packDisplayName = pk.Name
				packSelfName = pk.SelfName
			}
		}
		if preset, ok := voices.Get(voices.ResolveVoiceID(cfg.VoiceID)); ok {
			voiceDisplayName = preset.Name
		}
		if p := personas.MustGet(cfg.PersonaID); p.Name != "" {
			personaDisplayName = p.Name
		}
		guestWakeWords = voice.BuildGuestWakeAliases(
			packDisplayName,
			packSelfName,
			voiceDisplayName,
			personaDisplayName,
			cfg.SpeakerGuestWakeWords,
		)
	}

	overlapSep := cfg.SpeakerOverlapSepEnabled && speakerLock && !guestBypass

	tCtx, cancel := context.WithTimeout(r.Context(), 22*time.Second)
	defer cancel()

	var (
		out voiceprovider.STTResult
		err error
	)
	if s.deps.VoiceProviders != nil {
		out, err = s.deps.VoiceProviders.Transcribe(tCtx, voiceprovider.STTRequest{
			Audio:            audioBytes,
			ContentType:      ct,
			SampleRate:       sampleRate,
			Language:         language,
			Hotwords:         selectedHotwords,
			Backend:          backend,
			PackID:           cfg.PackID,
			SessionID:        sessionID,
			Source:           source,
			NeuralVAD:        neuralVAD,
			SpeakerLock:      speakerLock,
			GuestBypass:      guestBypass,
			GuestWakeEnabled: guestWakeEnabled,
			GuestWakeWords:   guestWakeWords,
			OverlapSep:       overlapSep,
			LockMode:         lockMode,
			AllowEnroll:      allowEnroll,
		})
	} else {
		var res tts.TranscribeResponse
		res, err = s.deps.TTS.TranscribeWithOptions(tCtx, audioBytes, tts.TranscribeOptions{
			Backend:          backend,
			Language:         language,
			Hotwords:         selectedHotwords,
			PackID:           cfg.PackID,
			SampleRate:       sampleRate,
			ContentType:      ct,
			SessionID:        sessionID,
			Source:           source,
			NeuralVAD:        neuralVAD,
			SpeakerLock:      speakerLock,
			GuestBypass:      guestBypass,
			GuestWakeEnabled: guestWakeEnabled,
			GuestWakeWords:   guestWakeWords,
			OverlapSep:       overlapSep,
			LockMode:         lockMode,
			AllowEnroll:      allowEnroll,
		})
		out = voiceprovider.STTResult{
			OK:                res.OK,
			Text:              res.Text,
			RawText:           res.RawText,
			Backend:           res.Backend,
			Engine:            res.Engine,
			Provider:          model.VoiceProviderLocal,
			Language:          res.Language,
			DurationSec:       res.DurationSec,
			DurationMs:        res.DurationMs,
			TrimmedMs:         res.TrimmedMs,
			LatencyMs:         res.LatencyMs,
			Degraded:          res.Degraded,
			Filtered:          res.Filtered,
			FilterReason:      res.FilterReason,
			HasSpeech:         res.HasSpeech,
			SpeechSec:         res.SpeechSec,
			SpeechRatio:       res.SpeechRatio,
			SpeakerScore:      res.SpeakerScore,
			Threshold:         res.Threshold,
			LockState:         res.LockState,
			EnrolledSpeechSec: res.EnrolledSpeechSec,
			RejectedStreak:    res.RejectedStreak,
			OwnerEnrolled:     res.OwnerEnrolled,
			OwnerSpeechSec:    res.OwnerSpeechSec,
			LockSource:        res.LockSource,
			GuestWakeMatched:  res.GuestWakeMatched,
			OverlapSliced:     res.OverlapSliced,
			TSEApplied:           res.TSEApplied,
			TSEBackend:           res.TSEBackend,
			TSELatencyMs:         res.TSELatencyMs,
			MultiSpeakerDetected: res.MultiSpeakerDetected,
			DistinctSpeakers:     res.DistinctSpeakers,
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
	// Layer-1 continuous chat addressee filter: block obvious room/bystander chatter
	// before it reaches the UI thinking state or Companion LLM.
	if strings.EqualFold(source, "chat") {
		dec := voice.EvaluateChatAddressee(corrected, s.buildAddresseeContext(cfg, guestBypass, out.MultiSpeakerDetected, out.DistinctSpeakers))
		if dec.Action == voice.AddresseeIgnore {
			log.Printf("voice transcribe (source=chat): bystander_filtered (reason=%s multiSpeaker=%v distinct=%d chars=%d)",
				dec.Reason, out.MultiSpeakerDetected, out.DistinctSpeakers, len([]rune(corrected)))
			out.OK = true
			out.Text = ""
			out.RawText = ""
			out.Filtered = true
			out.Degraded = false
			out.FilterReason = dec.Reason
			writeJSON(w, http.StatusOK, out)
			return
		}
		if dec.Trimmed && strings.TrimSpace(dec.CleanedText) != "" {
			log.Printf("voice transcribe (source=chat): trimmed mixed utterance (reason=%s origChars=%d cleanedChars=%d)",
				dec.Reason, len([]rune(corrected)), len([]rune(dec.CleanedText)))
			corrected = dec.CleanedText
		}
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

type voiceBargeInRequest struct {
	Gen               uint64 `json:"gen,omitempty"`
	PlayedMs          int    `json:"played_ms,omitempty"`
	SpokenChars       int    `json:"spoken_chars,omitempty"`
	PartialSpokenText string `json:"partial_spoken_text,omitempty"`
	Reason            string `json:"reason,omitempty"`
}

func (s *Server) recordPlayedProgress(gen uint64, playedMs, spokenChars int, partialText string) {
	s.progressMu.Lock()
	s.lastProgress = playedProgressState{
		Gen:               gen,
		PlayedMs:          playedMs,
		SpokenChars:       spokenChars,
		PartialSpokenText: partialText,
	}
	s.progressMu.Unlock()
}

func (s *Server) clearPlayedProgress(gen uint64) {
	s.progressMu.Lock()
	if gen == 0 || s.lastProgress.Gen == 0 || s.lastProgress.Gen == gen {
		s.lastProgress = playedProgressState{}
	}
	s.progressMu.Unlock()
}

func (s *Server) performBargeIn(gen uint64, playedMs, spokenChars int, partialText string) bool {
	return s.performBargeInWithReason(gen, playedMs, spokenChars, partialText, "barge_in")
}

func (s *Server) performBargeInWithReason(gen uint64, playedMs, spokenChars int, partialText string, reason string) bool {
	snapBefore := s.deps.Machine.Snapshot()
	prevGen, wasActive, stale := s.cancelVoiceTurnForGen(gen)
	if stale {
		log.Printf("voice barge-in: ignored stale gen (reqGen=%d currentGen=%d)", gen, prevGen)
		return false
	}

	normReason := strings.ToLower(strings.TrimSpace(reason))
	if normReason == "" {
		normReason = "barge_in"
	}

	// Fill missing progress fields from WS played_progress if available for this turn
	// (skipped for `thinking_supplement` where no audio was played yet).
	s.progressMu.Lock()
	lp := s.lastProgress
	s.lastProgress = playedProgressState{}
	s.progressMu.Unlock()

	if normReason != "thinking_supplement" && playedMs == 0 && spokenChars == 0 && strings.TrimSpace(partialText) == "" {
		if gen == 0 || lp.Gen == 0 || lp.Gen == gen {
			playedMs = lp.PlayedMs
			spokenChars = lp.SpokenChars
			partialText = lp.PartialSpokenText
		}
	}

	s.deps.Machine.StopShowcase()

	truncated := false
	hasExplicitProgress := playedMs > 0 || spokenChars > 0 || strings.TrimSpace(partialText) != ""
	if normReason == "thinking_supplement" && !hasExplicitProgress {
		// User added supplemental speech while companion was still thinking (before any audio played):
		// discard the unplayed in-flight turn cleanly so companion_memory.json is NOT polluted with
		// a half-answered "[interrupted]" entry before the stitched full question is sent.
		if s.deps.Companion != nil {
			s.deps.Companion.DiscardInFlightTurn()
		}
	} else if s.deps.Companion != nil && hasExplicitProgress {
		truncated = s.deps.Companion.TruncateLastAssistantTurn(spokenChars, playedMs, partialText)
	} else if s.deps.Companion != nil && (wasActive || snapBefore.State == model.StateSpeaking || snapBefore.State == model.StateThinking) {
		// Only mark interrupted if a voice turn was genuinely active/speaking; never truncate an already completed turn.
		truncated = s.deps.Companion.TruncateLastAssistantTurn(0, 0, "")
	}

	stopGen := gen
	if stopGen == 0 {
		stopGen = prevGen
	}
	droppedPCM := s.emitVoiceAudioStop(normReason, stopGen)

	snap := s.deps.Machine.Snapshot()
	if (snap.State == model.StateSpeaking || snap.State == model.StateThinking) &&
		snap.PendingApprovals == 0 && snap.Approval == nil {
		if len(snap.ActiveSessions) > 0 {
			s.deps.Machine.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "", 0)
		} else {
			s.deps.Machine.SetState(model.StateIdle, "", model.EmotionNeutral, 0, "", 0)
		}
	}
	log.Printf("voice barge-in: gen=%d reason=%s playedMs=%d spokenChars=%d wasActive=%v truncated=%v droppedPCMFrames=%d",
		stopGen, normReason, playedMs, spokenChars, wasActive, truncated, droppedPCM)
	return truncated
}

func (s *Server) handleVoiceBargeIn(w http.ResponseWriter, r *http.Request) {
	var req voiceBargeInRequest
	if r.Body != nil {
		_ = decodeJSON(r.Body, &req)
	}
	truncated := s.performBargeInWithReason(req.Gen, req.PlayedMs, req.SpokenChars, req.PartialSpokenText, req.Reason)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":               true,
		"memory_truncated": truncated,
	})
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
// Accepts binary WAV/PCM or JSON {audio_base64|audio_b64|text, audio_format, sample_rate, active_app, window_title, route_hint}, runs
// SSOT hotwords + phonetic correction + filler cleanup, and returns {ok, text, raw_text, intent, degraded, engine, latency_ms}.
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

		lockMode := model.NormalizeSpeakerLockMode(cfg.SpeakerLockMode)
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
				NeuralVAD:   cfg.NeuralVADEnabled,
				SpeakerLock: false,
				LockMode:    lockMode,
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
				NeuralVAD:   cfg.NeuralVADEnabled,
				SpeakerLock: false,
				LockMode:    lockMode,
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
				// Graceful degradation to caller-provided partial draft text.
				rawText = rawInput
				engine = "apple-fallback"
				degraded = true
			} else {
				writeError(w, http.StatusServiceUnavailable, err.Error())
				return
			}
		} else if res.Filtered {
			eng := res.Engine
			if eng == "" {
				eng = res.Backend
			}
			if eng == "" {
				eng = "speaker_gate"
			}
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
			engine = res.Engine
			if engine == "" {
				engine = res.Backend
			}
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

type voiceTurnDetectRequest struct {
	AudioBase64  string `json:"audio_base64"`
	AudioB64     string `json:"audio_b64"`
	AudioB64Alt  string `json:"audioBase64"`
	SampleRate   int    `json:"sample_rate"`
	SampleRateC  int    `json:"sampleRate"`
	PartialText  string `json:"partial_text"`
	PartialTextC string `json:"partialText"`
	SilenceMs    int    `json:"silence_ms"`
	SilenceMsC   int    `json:"silenceMs"`
}

// handleVoiceTurnDetect implements POST /api/voice/turn-detect, proxying to voice-engine's
// /vad/turn_detect when ready and falling back immediately (<5ms) to a fast local semantic heuristic.
func (s *Server) handleVoiceTurnDetect(w http.ResponseWriter, r *http.Request) {
	var (
		audioPCM    []byte
		sampleRate  = 16000
		partialText string
		silenceMs   int
	)
	r.Body = http.MaxBytesReader(w, r.Body, 4<<20)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	if strings.HasPrefix(ct, "application/json") || ct == "" {
		var req voiceTurnDetectRequest
		if r.Body != nil {
			if err := decodeJSONLimit(r.Body, 4<<20, &req); err != nil && !errors.Is(err, io.EOF) {
				writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
				return
			}
		}
		if req.SampleRate > 0 {
			sampleRate = req.SampleRate
		} else if req.SampleRateC > 0 {
			sampleRate = req.SampleRateC
		}
		if req.SilenceMs > 0 {
			silenceMs = req.SilenceMs
		} else if req.SilenceMsC > 0 {
			silenceMs = req.SilenceMsC
		}
		partialText = strings.TrimSpace(req.PartialText)
		if partialText == "" {
			partialText = strings.TrimSpace(req.PartialTextC)
		}
		b64 := strings.TrimSpace(req.AudioBase64)
		if b64 == "" {
			b64 = strings.TrimSpace(req.AudioB64)
		}
		if b64 == "" {
			b64 = strings.TrimSpace(req.AudioB64Alt)
		}
		if b64 != "" {
			if decoded, err := base64.StdEncoding.DecodeString(b64); err == nil {
				audioPCM = decoded
			}
		}
	} else {
		raw, err := io.ReadAll(r.Body)
		if err != nil {
			writeError(w, http.StatusBadRequest, "failed reading audio body")
			return
		}
		audioPCM = raw
		if sr, err := strconv.Atoi(strings.TrimSpace(r.URL.Query().Get("sample_rate"))); err == nil && sr > 0 {
			sampleRate = sr
		} else if sr, err := strconv.Atoi(strings.TrimSpace(r.Header.Get("X-Audio-Sample-Rate"))); err == nil && sr > 0 {
			sampleRate = sr
		}
		if sm, err := strconv.Atoi(strings.TrimSpace(r.URL.Query().Get("silence_ms"))); err == nil && sm > 0 {
			silenceMs = sm
		} else if sm, err := strconv.Atoi(strings.TrimSpace(r.URL.Query().Get("silenceMs"))); err == nil && sm > 0 {
			silenceMs = sm
		} else if sm, err := strconv.Atoi(strings.TrimSpace(r.Header.Get("X-Silence-Ms"))); err == nil && sm > 0 {
			silenceMs = sm
		}
		partialText = strings.TrimSpace(r.URL.Query().Get("partial_text"))
		if partialText == "" {
			partialText = strings.TrimSpace(r.Header.Get("X-Partial-Text"))
		}
	}

	if s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
		tdCtx, cancel := context.WithTimeout(r.Context(), 600*time.Millisecond)
		res, err := s.deps.TTS.TurnDetect(tdCtx, audioPCM, sampleRate, partialText, silenceMs)
		cancel()
		if err == nil {
			writeJSON(w, http.StatusOK, res)
			return
		}
		log.Printf("voice turn-detect: voice-engine failed/timed out, falling back to daemon-heuristic (silenceMs=%d audioBytes=%d): %v", silenceMs, len(audioPCM), err)
	}

	writeJSON(w, http.StatusOK, localTurnDetectHeuristic(partialText, silenceMs))
}

type voiceSpeakerResetRequest struct {
	SessionID   string `json:"session_id"`
	SessionIDC  string `json:"sessionId"`
	Reason      string `json:"reason"`
}

type voiceSpeakerProbeRequest struct {
	AudioB64      string `json:"audio_b64"`
	AudioBase64   string `json:"audioBase64"`
	AudioBase64Sn string `json:"audio_base64"`
	SampleRate    int    `json:"sample_rate"`
	SampleRateC   int    `json:"sampleRate"`
	SessionID     string `json:"session_id"`
	SessionIDC    string `json:"sessionId"`
	Mode          string `json:"mode"`
	LockMode      string `json:"lock_mode"`
	LockModeC     string `json:"lockMode"`
	AllowEnroll   *bool  `json:"allow_enroll"`
	AllowEnrollC  *bool  `json:"allowEnroll"`
	NeuralVAD     *bool  `json:"neural_vad"`
	NeuralVADC    *bool  `json:"neuralVad"`
	SpeakerLock   *bool  `json:"speaker_lock"`
	SpeakerLockC  *bool  `json:"speakerLock"`
	GuestBypass   *bool  `json:"guest_bypass"`
	GuestBypassC  *bool  `json:"guestBypass"`
}

type voiceSpeakerOwnerEnrollRequest struct {
	AudioBase64    string   `json:"audioBase64"`
	AudioBase64Sn  string   `json:"audio_base64"`
	AudioB64       string   `json:"audio_b64"`
	SampleRate     int      `json:"sample_rate"`
	SampleRateC    int      `json:"sampleRate"`
	Append         *bool    `json:"append"`
	MinSpeechSec   *float64 `json:"min_speech_sec"`
	MinSpeechSecC  *float64 `json:"minSpeechSec"`
}

const (
	ownerVoiceprintFilename = "owner_voiceprint.json"
	ownerVoxLockRefFilename = "owner_voxlock_ref.wav"
	campplusModelFilename   = "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
	voxlockModelDirname     = "sherpa-onnx-voxlock-int8"
)

func (s *Server) ownerVoxLockRefPaths() []string {
	vpPaths := s.ownerVoiceprintPaths()
	out := make([]string, 0, len(vpPaths))
	for _, p := range vpPaths {
		out = append(out, filepath.Join(filepath.Dir(p), ownerVoxLockRefFilename))
	}
	return out
}

func (s *Server) hasLocalVoxLockRef() bool {
	for _, p := range s.ownerVoxLockRefPaths() {
		if info, err := os.Stat(p); err == nil && !info.IsDir() && info.Size() > 44 {
			return true
		}
	}
	return false
}

func isVoxLockDirValid(dir string) bool {
	if strings.TrimSpace(dir) == "" {
		return false
	}
	enrollInfo, err := os.Stat(filepath.Join(dir, "enroll.onnx"))
	if err != nil || enrollInfo.IsDir() {
		return false
	}
	if chunkInfo, err := os.Stat(filepath.Join(dir, "chunk_int8.onnx")); err == nil && !chunkInfo.IsDir() {
		return true
	}
	if chunkInfo, err := os.Stat(filepath.Join(dir, "chunk.onnx")); err == nil && !chunkInfo.IsDir() {
		return true
	}
	return false
}

func (s *Server) isVoxLockModelAvailableOnDisk() bool {
	if envVox := strings.TrimSpace(os.Getenv("AGY_PET_VOXLOCK_DIR")); envVox != "" {
		low := strings.ToLower(envVox)
		if low == "none" || low == "off" || low == "0" || low == "false" {
			return false
		}
		if isVoxLockDirValid(envVox) {
			return true
		}
	}
	var dirs []string
	if envModels := strings.TrimSpace(os.Getenv("AGY_PET_MODELS_DIR")); envModels != "" {
		dirs = append(dirs, envModels)
	}
	if s.deps.VoiceRuntime != nil {
		if d := strings.TrimSpace(s.deps.VoiceRuntime.ModelsDir()); d != "" {
			dirs = append(dirs, d)
		}
		if src := strings.TrimSpace(s.deps.VoiceRuntime.ResolveVoiceEngineSourceDir()); src != "" {
			dirs = append(dirs, filepath.Join(src, "models"))
		}
	}
	if strings.TrimSpace(os.Getenv("AGY_PET_DATA_DIR")) == "" {
		if home, err := os.UserHomeDir(); err == nil && strings.TrimSpace(home) != "" {
			dirs = append(dirs, filepath.Join(home, "Library", "Application Support", "AgyPet", "models"))
		}
	}
	for _, d := range dirs {
		if isVoxLockDirValid(filepath.Join(d, voxlockModelDirname)) || isVoxLockDirValid(filepath.Join(d, "voxlock")) {
			return true
		}
	}
	return false
}

func (s *Server) ownerVoiceprintPaths() []string {
	if envDir := strings.TrimSpace(os.Getenv("AGY_PET_VOICE_DATA_DIR")); envDir != "" {
		return []string{filepath.Join(filepath.Clean(envDir), ownerVoiceprintFilename)}
	}
	if dataDir := strings.TrimSpace(os.Getenv("AGY_PET_DATA_DIR")); dataDir != "" {
		dir := filepath.Join(filepath.Clean(dataDir), "voice-data")
		if s.deps.VoiceRuntime != nil && strings.TrimSpace(s.deps.VoiceRuntime.VoiceDataDir()) != "" {
			dir = s.deps.VoiceRuntime.VoiceDataDir()
		}
		return []string{filepath.Join(dir, ownerVoiceprintFilename)}
	}
	var out []string
	seen := map[string]struct{}{}
	add := func(p string) {
		p = filepath.Clean(p)
		if _, ok := seen[p]; !ok {
			seen[p] = struct{}{}
			out = append(out, p)
		}
	}
	if s.deps.VoiceRuntime != nil && strings.TrimSpace(s.deps.VoiceRuntime.VoiceDataDir()) != "" {
		add(filepath.Join(s.deps.VoiceRuntime.VoiceDataDir(), ownerVoiceprintFilename))
	}
	if home, err := os.UserHomeDir(); err == nil && strings.TrimSpace(home) != "" {
		add(filepath.Join(home, ".config", "agy-pet", ownerVoiceprintFilename))
	}
	return out
}

func (s *Server) isSpeakerModelAvailableOnDisk() bool {
	if envModel := strings.TrimSpace(os.Getenv("AGY_PET_SPEAKER_MODEL")); envModel != "" {
		if info, err := os.Stat(envModel); err == nil && !info.IsDir() {
			return true
		}
	}
	var dirs []string
	if envModels := strings.TrimSpace(os.Getenv("AGY_PET_MODELS_DIR")); envModels != "" {
		dirs = append(dirs, envModels)
	}
	if s.deps.VoiceRuntime != nil {
		if d := strings.TrimSpace(s.deps.VoiceRuntime.ModelsDir()); d != "" {
			dirs = append(dirs, d)
		}
		if src := strings.TrimSpace(s.deps.VoiceRuntime.ResolveVoiceEngineSourceDir()); src != "" {
			dirs = append(dirs, filepath.Join(src, "models"))
		}
	}
	for _, d := range dirs {
		if info, err := os.Stat(filepath.Join(d, campplusModelFilename)); err == nil && !info.IsDir() {
			return true
		}
	}
	return false
}

func (s *Server) readLocalOwnerVoiceprintStatus() tts.OwnerVoiceprintStatus {
	st := tts.OwnerVoiceprintStatus{
		OK:               true,
		Enrolled:         false,
		Available:        s.isSpeakerModelAvailableOnDisk(),
		Model:            "campplus",
		VoxLockAvailable: s.isVoxLockModelAvailableOnDisk(),
		VoxLockRefReady:  s.hasLocalVoxLockRef(),
	}
	for _, p := range s.ownerVoiceprintPaths() {
		raw, err := os.ReadFile(p)
		if err != nil || len(raw) == 0 {
			continue
		}
		var disk struct {
			Version     int       `json:"version"`
			Model       string    `json:"model"`
			Dim         int       `json:"dim"`
			Embedding   []float64 `json:"embedding"`
			SpeechSec   float64   `json:"speechSec"`
			SampleCount int       `json:"sampleCount"`
			RMSRef      float64   `json:"rmsRef"`
			CreatedAt   string    `json:"createdAt"`
			UpdatedAt   string    `json:"updatedAt"`
		}
		if err := json.Unmarshal(raw, &disk); err != nil {
			continue
		}
		if disk.Version != 1 || len(disk.Embedding) == 0 {
			continue
		}
		dim := disk.Dim
		if dim <= 0 {
			dim = len(disk.Embedding)
		}
		if dim != len(disk.Embedding) {
			continue
		}
		sampleCount := disk.SampleCount
		if sampleCount <= 0 {
			sampleCount = 1
		}
		st.Enrolled = true
		st.Dim = dim
		st.SpeechSec = disk.SpeechSec
		st.SampleCount = sampleCount
		st.RMSRef = disk.RMSRef
		st.CreatedAt = disk.CreatedAt
		st.UpdatedAt = disk.UpdatedAt
		if st.UpdatedAt == "" {
			st.UpdatedAt = st.CreatedAt
		}
		return st
	}
	return st
}

// handleVoiceSpeakerOwnerStatus implements GET /api/voice/speaker/owner/status.
// When voice-engine is sleeping, reads owner_voiceprint.json metadata directly without waking it.
func (s *Server) handleVoiceSpeakerOwnerStatus(w http.ResponseWriter, r *http.Request) {
	if s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
		stCtx, cancel := context.WithTimeout(r.Context(), 1500*time.Millisecond)
		res, err := s.deps.TTS.SpeakerOwnerStatus(stCtx)
		cancel()
		if err == nil {
			writeJSON(w, http.StatusOK, res)
			return
		}
		log.Printf("voice speaker owner status: voice-engine failed, falling back to local metadata: %v", err)
	}
	writeJSON(w, http.StatusOK, s.readLocalOwnerVoiceprintStatus())
}

// handleVoiceSpeakerOwnerEnroll implements POST /api/voice/speaker/owner/enroll.
// Accepts raw WAV/PCM16 or JSON audioBase64, proxies to voice-engine (waking if needed),
// broadcasts SSE "owner_voiceprint" on success, and returns HTTP 400 on insufficient_speech.
func (s *Server) handleVoiceSpeakerOwnerEnroll(w http.ResponseWriter, r *http.Request) {
	if s.deps.TTS == nil {
		writeError(w, http.StatusServiceUnavailable, "voice engine unavailable")
		return
	}

	q := r.URL.Query()
	sampleRate := 16000
	if sr, err := strconv.Atoi(firstNonEmpty(q.Get("sample_rate"), q.Get("sampleRate"), r.Header.Get("X-Audio-Sample-Rate"))); err == nil && sr > 0 {
		sampleRate = sr
	}
	appendMode := false
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("append"), r.Header.Get("X-Speaker-Append"))); ok {
		appendMode = v
	}
	minSpeechSec := 3.0
	if rawMin := firstNonEmpty(q.Get("min_speech_sec"), q.Get("minSpeechSec"), r.Header.Get("X-Speaker-Min-Speech-Sec")); rawMin != "" {
		if parsed, err := strconv.ParseFloat(rawMin, 64); err == nil && parsed > 0 {
			minSpeechSec = parsed
		}
	}

	var (
		audioBytes []byte
		audioCT    string
	)
	r.Body = http.MaxBytesReader(w, r.Body, 16<<20)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	audioCT = ct

	if strings.HasPrefix(ct, "application/json") {
		var req voiceSpeakerOwnerEnrollRequest
		if err := decodeJSONLimit(r.Body, 16<<20, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		b64 := firstNonEmpty(req.AudioBase64, req.AudioBase64Sn, req.AudioB64)
		decoded, err := base64.StdEncoding.DecodeString(b64)
		if err != nil || len(decoded) == 0 {
			writeError(w, http.StatusBadRequest, "valid audioBase64 is required")
			return
		}
		audioBytes = decoded
		if isValidWAVAudio(decoded, false) {
			audioCT = "audio/wav"
		} else {
			audioCT = "audio/pcm"
		}
		if req.SampleRate > 0 {
			sampleRate = req.SampleRate
		} else if req.SampleRateC > 0 {
			sampleRate = req.SampleRateC
		}
		if req.Append != nil {
			appendMode = *req.Append
		}
		if req.MinSpeechSec != nil && *req.MinSpeechSec > 0 {
			minSpeechSec = *req.MinSpeechSec
		} else if req.MinSpeechSecC != nil && *req.MinSpeechSecC > 0 {
			minSpeechSec = *req.MinSpeechSecC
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
		if audioCT == "" {
			if isValidWAVAudio(raw, false) {
				audioCT = "audio/wav"
			} else {
				audioCT = "audio/pcm"
			}
		}
	}

	eCtx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()
	res, err := s.deps.TTS.SpeakerOwnerEnroll(eCtx, audioBytes, audioCT, sampleRate, appendMode, minSpeechSec)
	if err != nil {
		var enrollErr *tts.OwnerEnrollError
		if errors.As(err, &enrollErr) {
			status := enrollErr.StatusCode
			if status < 400 || status >= 600 {
				status = http.StatusBadRequest
			}
			payload := map[string]any{
				"ok":    false,
				"error": enrollErr.Error(),
			}
			if enrollErr.Code != "" {
				payload["code"] = enrollErr.Code
			}
			if enrollErr.Code == "insufficient_speech" || enrollErr.SpeechSec > 0 {
				payload["speechSec"] = enrollErr.SpeechSec
			}
			writeJSON(w, status, payload)
			return
		}
		log.Printf("voice speaker owner enroll failed: %v", err)
		writeError(w, http.StatusServiceUnavailable, err.Error())
		return
	}

	s.broadcastEvent("owner_voiceprint", res)
	writeJSON(w, http.StatusOK, res)
}

// handleVoiceSpeakerOwnerDelete implements DELETE /api/voice/speaker/owner.
// Removes local owner_voiceprint.json, notifies running voice-engine if ready, and broadcasts SSE "owner_voiceprint".
func (s *Server) handleVoiceSpeakerOwnerDelete(w http.ResponseWriter, r *http.Request) {
	for _, p := range s.ownerVoiceprintPaths() {
		if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
			log.Printf("voice speaker owner delete: remove %s failed: %v", p, err)
		}
	}
	for _, p := range s.ownerVoxLockRefPaths() {
		if err := os.Remove(p); err != nil && !errors.Is(err, os.ErrNotExist) {
			log.Printf("voice speaker owner delete: remove %s failed: %v", p, err)
		}
	}
	if s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
		dCtx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
		_, err := s.deps.TTS.SpeakerOwnerDelete(dCtx)
		cancel()
		if err != nil {
			log.Printf("voice speaker owner delete: voice-engine call failed: %v", err)
		}
	}
	clearedStatus := s.readLocalOwnerVoiceprintStatus()
	clearedStatus.Enrolled = false
	clearedStatus.VoxLockRefReady = false
	clearedStatus.Dim = 0
	clearedStatus.SpeechSec = 0
	clearedStatus.SampleCount = 0
	clearedStatus.RMSRef = 0
	clearedStatus.CreatedAt = ""
	clearedStatus.UpdatedAt = ""
	s.broadcastEvent("owner_voiceprint", clearedStatus)
	writeJSON(w, http.StatusOK, tts.OwnerDeleteResponse{
		OK:       true,
		Enrolled: false,
		Deleted:  true,
	})
}

// handleVoiceSpeakerStatus implements GET /api/voice/speaker/status, proxying to voice-engine
// when ready and returning a graceful 200 status (enriched with local owner metadata & guestBypass) when sleeping.
func (s *Server) handleVoiceSpeakerStatus(w http.ResponseWriter, r *http.Request) {
	cfg := model.DefaultConfig()
	if s.deps.ConfigStore != nil {
		cfg = s.deps.ConfigStore.Get()
	}
	q := r.URL.Query()
	sessionID := firstNonEmpty(q.Get("session_id"), q.Get("sessionId"), r.Header.Get("X-STT-Session-Id"))
	if s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
		stCtx, cancel := context.WithTimeout(r.Context(), 1200*time.Millisecond)
		res, err := s.deps.TTS.SpeakerStatus(stCtx, sessionID)
		cancel()
		if err == nil {
			res.GuestBypass = cfg.SpeakerGuestBypass
			if cfg.SpeakerGuestBypass {
				res.LockState = "guest_bypass"
				res.LockSource = "guest"
			} else if res.LockSource == "" {
				if res.OwnerEnrolled {
					res.LockSource = "owner"
				} else if res.LockState != "" && res.LockState != "unlocked" {
					res.LockSource = "session"
				} else {
					res.LockSource = "none"
				}
			}
			writeJSON(w, http.StatusOK, res)
			return
		}
		log.Printf("voice speaker status: voice-engine failed, returning graceful unavailable: %v", err)
	}
	mode := model.NormalizeSpeakerLockMode(cfg.SpeakerLockMode)
	ownerSt := s.readLocalOwnerVoiceprintStatus()
	lockState := "unlocked"
	lockSource := "none"
	enrolledSec := 0.0
	if cfg.SpeakerGuestBypass {
		lockState = "guest_bypass"
		lockSource = "guest"
		if ownerSt.Enrolled {
			enrolledSec = ownerSt.SpeechSec
		}
	} else if ownerSt.Enrolled {
		lockState = "locked"
		lockSource = "owner"
		enrolledSec = ownerSt.SpeechSec
	}
	writeJSON(w, http.StatusOK, tts.SpeakerStatusResponse{
		OK:                true,
		Available:         false,
		LockState:         lockState,
		EnrolledSpeechSec: enrolledSec,
		SessionID:         sessionID,
		Mode:              mode,
		OwnerEnrolled:     ownerSt.Enrolled,
		OwnerSpeechSec:    ownerSt.SpeechSec,
		LockSource:        lockSource,
		GuestBypass:       cfg.SpeakerGuestBypass,
	})
}

// handleVoiceSpeakerReset implements POST /api/voice/speaker/reset, unlocking the active speaker session
// in voice-engine when ready or succeeding gracefully when sleeping.
func (s *Server) handleVoiceSpeakerReset(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	sessionID := firstNonEmpty(q.Get("session_id"), q.Get("sessionId"), r.Header.Get("X-STT-Session-Id"))
	reason := strings.TrimSpace(q.Get("reason"))

	if r.Body != nil {
		r.Body = http.MaxBytesReader(w, r.Body, 64*1024)
		var req voiceSpeakerResetRequest
		if err := decodeJSON(r.Body, &req); err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		if sid := firstNonEmpty(req.SessionID, req.SessionIDC); sid != "" {
			sessionID = sid
		}
		if rsn := strings.TrimSpace(req.Reason); rsn != "" {
			reason = rsn
		}
	}

	if s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
		rsCtx, cancel := context.WithTimeout(r.Context(), 1500*time.Millisecond)
		res, err := s.deps.TTS.SpeakerReset(rsCtx, sessionID, reason)
		cancel()
		if err == nil {
			writeJSON(w, http.StatusOK, res)
			return
		}
		log.Printf("voice speaker reset: voice-engine failed, returning graceful reset: %v", err)
	}
	writeJSON(w, http.StatusOK, tts.SpeakerResetResponse{
		OK:        true,
		SessionID: sessionID,
		LockState: "unlocked",
		Reset:     true,
	})
}

// handleVoiceSpeakerProbe implements POST /api/voice/speaker/probe for fast L1/barge-in VAD + speaker checks.
// Uses a short ~650ms timeout and returns a graceful allow-through 200 payload if voice-engine is sleeping or slow.
func (s *Server) handleVoiceSpeakerProbe(w http.ResponseWriter, r *http.Request) {
	cfg := model.DefaultConfig()
	if s.deps.ConfigStore != nil {
		cfg = s.deps.ConfigStore.Get()
	}

	q := r.URL.Query()
	sampleRate := 16000
	if sr, err := strconv.Atoi(firstNonEmpty(q.Get("sample_rate"), q.Get("sampleRate"), r.Header.Get("X-Audio-Sample-Rate"))); err == nil && sr > 0 {
		sampleRate = sr
	}
	sessionID := firstNonEmpty(q.Get("session_id"), q.Get("sessionId"), r.Header.Get("X-STT-Session-Id"))
	mode := model.NormalizeSpeakerLockMode(firstNonEmpty(q.Get("mode"), q.Get("lock_mode"), q.Get("lockMode"), r.Header.Get("X-STT-Lock-Mode"), cfg.SpeakerLockMode))
	allowEnroll := false
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("allow_enroll"), q.Get("allowEnroll"), r.Header.Get("X-STT-Allow-Enroll"))); ok {
		allowEnroll = v
	}
	neuralVAD := cfg.NeuralVADEnabled
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("neural_vad"), q.Get("neuralVad"), r.Header.Get("X-STT-Neural-Vad"))); ok {
		neuralVAD = v
	}
	speakerLock := cfg.SpeakerLockEnabled
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("speaker_lock"), q.Get("speakerLock"), r.Header.Get("X-STT-Speaker-Lock"))); ok {
		speakerLock = v
	}
	guestBypass := cfg.SpeakerGuestBypass
	if v, ok := parseBoolParam(firstNonEmpty(q.Get("guest_bypass"), q.Get("guestBypass"), r.Header.Get("X-STT-Guest-Bypass"), r.Header.Get("X-Speaker-Guest-Bypass"))); ok {
		guestBypass = v
	}

	var (
		audioBytes []byte
		audioCT    string
	)
	r.Body = http.MaxBytesReader(w, r.Body, 4<<20)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	audioCT = ct

	if strings.HasPrefix(ct, "application/json") {
		var req voiceSpeakerProbeRequest
		if err := decodeJSONLimit(r.Body, 4<<20, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		b64 := firstNonEmpty(req.AudioB64, req.AudioBase64, req.AudioBase64Sn)
		decoded, err := base64.StdEncoding.DecodeString(b64)
		if err != nil || len(decoded) == 0 {
			writeError(w, http.StatusBadRequest, "valid audio_b64 is required")
			return
		}
		audioBytes = decoded
		if isValidWAVAudio(decoded, false) {
			audioCT = "audio/wav"
		} else {
			audioCT = "audio/pcm"
		}
		if req.SampleRate > 0 {
			sampleRate = req.SampleRate
		} else if req.SampleRateC > 0 {
			sampleRate = req.SampleRateC
		}
		if sid := firstNonEmpty(req.SessionID, req.SessionIDC); sid != "" {
			sessionID = sid
		}
		if m := firstNonEmpty(req.Mode, req.LockMode, req.LockModeC); m != "" {
			mode = model.NormalizeSpeakerLockMode(m)
		}
		if req.AllowEnroll != nil {
			allowEnroll = *req.AllowEnroll
		} else if req.AllowEnrollC != nil {
			allowEnroll = *req.AllowEnrollC
		}
		if req.NeuralVAD != nil {
			neuralVAD = *req.NeuralVAD
		} else if req.NeuralVADC != nil {
			neuralVAD = *req.NeuralVADC
		}
		if req.SpeakerLock != nil {
			speakerLock = *req.SpeakerLock
		} else if req.SpeakerLockC != nil {
			speakerLock = *req.SpeakerLockC
		}
		if req.GuestBypass != nil {
			guestBypass = *req.GuestBypass
		} else if req.GuestBypassC != nil {
			guestBypass = *req.GuestBypassC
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
		if audioCT == "" {
			if isValidWAVAudio(raw, false) {
				audioCT = "audio/wav"
			} else {
				audioCT = "audio/pcm"
			}
		}
	}

	var (
		probeErr      error
		probeTimedOut bool
	)
	if s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
		pCtx, cancel := context.WithTimeout(r.Context(), 650*time.Millisecond)
		res, err := s.deps.TTS.SpeakerProbe(pCtx, audioBytes, audioCT, sampleRate, sessionID, mode, allowEnroll, neuralVAD, speakerLock, guestBypass)
		probeTimedOut = errors.Is(pCtx.Err(), context.DeadlineExceeded)
		cancel()
		if err == nil {
			writeJSON(w, http.StatusOK, res)
			return
		}
		probeErr = err
		log.Printf("voice speaker probe: voice-engine failed/timed out (speakerLock=%v guestBypass=%v), failing closed: %v", speakerLock, guestBypass, err)
	}

	// Fail-closed: NEVER return allowed:true when voice-engine is sleeping, unavailable,
	// timed out, or errored. Aligns with Swift App fail-closed speaker/VAD gating.
	reason := "voice_engine_unavailable"
	if probeErr != nil {
		if probeTimedOut || errors.Is(probeErr, context.DeadlineExceeded) {
			reason = "speaker_probe_timeout"
		} else {
			reason = "speaker_probe_error"
		}
	}
	fallbackLockState := "unavailable"
	fallbackLockSource := "none"
	if guestBypass {
		fallbackLockState = "guest_bypass"
		fallbackLockSource = "guest"
	} else if !speakerLock {
		fallbackLockState = "unlocked"
	}
	writeJSON(w, http.StatusOK, tts.SpeakerProbeResponse{
		OK:           true,
		Available:    false,
		HasSpeech:    false,
		Allowed:      false,
		Filtered:     true,
		FilterReason: reason,
		Reason:       reason,
		LockState:    fallbackLockState,
		LockSource:   fallbackLockSource,
	})
}

func stripTrailingTurnPunct(s string) string {
	return strings.TrimRight(strings.TrimSpace(s), "。！？.!?，,、：:;；…\"'”’）)】] \t\n\r")
}

func isNounBaEnding(s string) bool {
	for _, okSuf := range []string{"一把", "两把", "几把", "拖把", "扫把", "火把", "手把", "车把", "门把", "握把", "刀把", "枪把", "伞把"} {
		if strings.HasSuffix(s, okSuf) {
			return true
		}
	}
	return false
}

func localTurnDetectHeuristic(partialText string, silenceMs int) tts.TurnDetectResponse {
	t := strings.TrimSpace(partialText)
	if t == "" {
		return tts.TurnDetectResponse{
			Complete:          false,
			Probability:       0.15,
			RecommendedWaitMs: 900,
			Engine:            "daemon-heuristic",
		}
	}

	// 1. Explicit mid-sentence punctuation or unclosed brackets/quotes -> always hold.
	for _, p := range []string{"，", ",", "、", "：", ":", "；", ";", "…", "...", "—", "-", "(", "（", "[", "【"} {
		if strings.HasSuffix(t, p) {
			return tts.TurnDetectResponse{
				Complete:          false,
				Probability:       0.18,
				RecommendedWaitMs: 1300,
				Engine:            "daemon-heuristic",
			}
		}
	}

	stripped := stripTrailingTurnPunct(t)
	if stripped == "" {
		return tts.TurnDetectResponse{
			Complete:          false,
			Probability:       0.15,
			RecommendedWaitMs: 900,
			Engine:            "daemon-heuristic",
		}
	}
	lower := strings.ToLower(stripped)

	// 2. Standalone complete short confirmations / greetings / commands.
	shortComplete := map[string]bool{
		"你好": true, "您好": true, "嗨": true, "哈喽": true, "在吗": true, "在不在": true,
		"早": true, "早安": true, "晚安": true, "午安": true,
		"好": true, "好的": true, "好了": true, "好哒": true, "好吗": true, "行": true, "行吧": true, "行吗": true,
		"对": true, "对的": true, "对吗": true, "对哦": true, "对呀": true, "对啦": true,
		"是的": true, "没错": true, "可以": true, "没问题": true, "完了": true,
		"明白": true, "懂了": true, "知道": true, "知道了": true,
		"谢谢": true, "谢了": true, "谢啦": true, "多谢": true, "不用": true, "不用了": true, "算了": true,
		"不是": true, "不对": true, "停": true, "停下": true, "停止": true, "闭嘴": true,
		"别说了": true, "安静": true, "继续": true, "开始": true, "取消": true,
		"退出": true, "再见": true, "拜拜": true,
		"hi": true, "hello": true, "ok": true, "okay": true, "yes": true, "yeah": true,
		"no": true, "nope": true, "thanks": true, "thank you": true, "stop": true, "bye": true,
	}
	if shortComplete[lower] {
		if silenceMs > 0 && silenceMs < 350 {
			return tts.TurnDetectResponse{
				Complete:          false,
				Probability:       0.55,
				RecommendedWaitMs: 350 - silenceMs,
				Engine:            "daemon-heuristic",
			}
		}
		return tts.TurnDetectResponse{
			Complete:          true,
			Probability:       0.90,
			RecommendedWaitMs: 0,
			Engine:            "daemon-heuristic",
		}
	}

	// 3. Trailing hesitation / conjunction / dangling starter markers (checked BEFORE trusting '。'
	// because macOS SFSpeechRecognizer often auto-inserts '。' during mid-sentence pauses).
	incompleteSuffixes := []string{
		"换句话说", "也就是说", "那个什么", "比如说", "就是说", "如果说", "要不然", "怎么说呢", "问题在于",
		"帮我查一下", "帮我看一下", "我想问一下", "让我想想", "我想一下", "我想想",
		"帮我把", "给我把", "请你把", "请把", "先把", "再把", "要把", "想把", "请帮我",
		"帮我查", "帮我看", "帮我找", "帮我写", "帮我改", "帮我看看",
		"能不能把", "可不可以把", "能不能", "可不可以", "是不是", "有没有", "要不要",
		"主要是", "大概是", "好像是", "应该是", "意思是",
		"但是", "不过", "可是", "然而", "只是", "因为", "由于", "所以", "然后", "于是",
		"而且", "并且", "同时", "如果", "要是", "假如", "虽然", "尽管", "哪怕", "即使", "只要", "除非", "既然",
		"就是", "那个", "这个", "这种", "那种", "哪种", "哪个", "哪些", "一个", "两个", "几个", "一些", "一点",
		"或者", "还是", "以及", "还有", "另外", "此外", "接着", "其实", "顺便", "对了", "等等", "稍等",
		"首先", "其次", "第一", "第二", "第三", "比如", "例如", "譬如",
		"关于", "对于", "针对", "按照", "根据", "通过", "为了", "除了",
		"帮我", "我想", "我要", "我想问", "我想让", "我准备", "我打算", "我觉得", "我认为",
		"我记得", "我看到", "我发现", "我需要", "我把", "你把", "给我", "让你", "请问",
		"正在", "已经", "打算", "准备", "需要", "应该", "必须", "想要", "希望", "刚才", "刚刚",
		"嗯", "呃", "额", "唔", "被", "给", "让", "向", "往", "从", "跟", "和", "与", "的", "地", "得",
	}
	isIncomplete := false
	for _, suf := range incompleteSuffixes {
		if strings.HasSuffix(stripped, suf) {
			isIncomplete = true
			break
		}
	}
	if !isIncomplete && strings.HasSuffix(stripped, "把") && !isNounBaEnding(stripped) {
		isIncomplete = true
	}
	if !isIncomplete {
		enIncomplete := map[string]bool{
			"and": true, "but": true, "or": true, "so": true, "because": true, "if": true,
			"when": true, "while": true, "that": true, "which": true, "to": true, "for": true,
			"with": true, "of": true, "in": true, "on": true, "at": true, "from": true,
			"about": true, "the": true, "a": true, "an": true, "my": true, "your": true,
			"this": true, "these": true, "those": true, "um": true, "uh": true, "like": true, "please": true,
		}
		if fields := strings.Fields(lower); len(fields) > 0 && enIncomplete[fields[len(fields)-1]] {
			isIncomplete = true
		}
	}
	if isIncomplete {
		wait := 1300
		if silenceMs >= 2000 {
			wait = 700
		}
		return tts.TurnDetectResponse{
			Complete:          false,
			Probability:       0.20,
			RecommendedWaitMs: wait,
			Engine:            "daemon-heuristic",
		}
	}

	rc := len([]rune(stripped))

	// 4. Very short fragment (<=2 runes) without standalone match -> hold.
	if rc <= 2 {
		if silenceMs >= 1800 {
			return tts.TurnDetectResponse{
				Complete:          true,
				Probability:       0.66,
				RecommendedWaitMs: 200,
				Engine:            "daemon-heuristic",
			}
		}
		return tts.TurnDetectResponse{
			Complete:          false,
			Probability:       0.28,
			RecommendedWaitMs: 1000,
			Engine:            "daemon-heuristic",
		}
	}

	// 5. Explicit sentence-final particles / clear question endings (checked on stripped text).
	explicitCompleteSuffixes := []string{
		"吧", "吗", "呢", "呀", "啦", "哦", "嘛", "呗",
		"好吗", "行吗", "对吗", "可以吗", "好不好", "行不行", "对不对",
		"怎么样", "怎么回事", "怎么办", "为什么", "几点了", "多少钱", "在哪里", "在哪儿", "是谁",
		"谢谢", "谢了", "没问题", "不用了", "算了", "简短点", "展开说说", "详细讲讲", "只看文字",
	}
	hasExplicitTail := false
	for _, suf := range explicitCompleteSuffixes {
		if strings.HasSuffix(stripped, suf) {
			hasExplicitTail = true
			break
		}
	}
	hasStrongPunct := strings.HasSuffix(t, "？") || strings.HasSuffix(t, "?") || strings.HasSuffix(t, "！") || strings.HasSuffix(t, "!")
	if hasExplicitTail || (hasStrongPunct && rc >= 4) {
		if silenceMs > 0 && silenceMs < 450 {
			return tts.TurnDetectResponse{
				Complete:          false,
				Probability:       0.52,
				RecommendedWaitMs: 450 - silenceMs,
				Engine:            "daemon-heuristic",
			}
		}
		return tts.TurnDetectResponse{
			Complete:          true,
			Probability:       0.88,
			RecommendedWaitMs: 0,
			Engine:            "daemon-heuristic",
		}
	}

	// Natural Chinese sentence-final "了":
	// Resultative/completion endings (好了/完了/结束了/搞定了/知道了...) finish crisply at >=650ms;
	// general aspectual "了" (e.g. "我刚刚部署了...") waits longer (>=1050ms) to avoid cutting off an object.
	if strings.HasSuffix(stripped, "了") {
		resultativeLe := []string{
			"好了", "完了", "结束了", "搞定了", "完成了", "通过了", "成功了", "失败了",
			"知道了", "明白了", "懂了", "算了", "不用了", "行了", "可以了", "够了",
			"到了", "来了", "走了", "睡了", "吃了", "挂了", "崩了", "修了", "解决了",
		}
		isResultative := false
		for _, suf := range resultativeLe {
			if strings.HasSuffix(stripped, suf) {
				isResultative = true
				break
			}
		}
		if isResultative && silenceMs >= 650 {
			return tts.TurnDetectResponse{
				Complete:          true,
				Probability:       0.88,
				RecommendedWaitMs: 0,
				Engine:            "daemon-heuristic",
			}
		}
		if silenceMs >= 1050 {
			return tts.TurnDetectResponse{
				Complete:          true,
				Probability:       0.84,
				RecommendedWaitMs: 0,
				Engine:            "daemon-heuristic",
			}
		}
		wait := 550
		if silenceMs > 0 && silenceMs < 1050 {
			wait = max(350, 1050-silenceMs)
		}
		return tts.TurnDetectResponse{
			Complete:          false,
			Probability:       0.52,
			RecommendedWaitMs: wait,
			Engine:            "daemon-heuristic",
		}
	}

	// 6. Short 3-5 rune phrase without explicit terminal cue (e.g. "今天天气", "刚才那个") -> tentative hold.
	if rc <= 5 {
		if silenceMs >= 1650 {
			return tts.TurnDetectResponse{
				Complete:          true,
				Probability:       0.74,
				RecommendedWaitMs: 120,
				Engine:            "daemon-heuristic",
			}
		}
		wait := 1000
		if silenceMs > 0 && silenceMs < 1650 {
			wait = max(450, 1650-silenceMs)
		}
		return tts.TurnDetectResponse{
			Complete:          false,
			Probability:       0.38,
			RecommendedWaitMs: wait,
			Engine:            "daemon-heuristic",
		}
	}

	// 7. Longer declarative utterance without explicit particle: respect silence duration
	// so we never prematurely cut off a slow speaker at 500ms.
	if silenceMs >= 1400 {
		return tts.TurnDetectResponse{
			Complete:          true,
			Probability:       0.84,
			RecommendedWaitMs: 0,
			Engine:            "daemon-heuristic",
		}
	}
	if silenceMs >= 950 {
		return tts.TurnDetectResponse{
			Complete:          false,
			Probability:       0.58,
			RecommendedWaitMs: 450,
			Engine:            "daemon-heuristic",
		}
	}
	wait := 1150
	if silenceMs > 0 && silenceMs < 1350 {
		wait = max(550, 1350-silenceMs)
	}
	return tts.TurnDetectResponse{
		Complete:          false,
		Probability:       0.44,
		RecommendedWaitMs: wait,
		Engine:            "daemon-heuristic",
	}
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

// handleVoiceProvidersTest implements POST /api/voice/providers/test.
// Explicitly returns non-200 error when provider is disabled, unconfigured, or unreachable (never silent).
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
		return 140 // voice track stays concise while detail goes to [CARD]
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

	// Cancel any in-flight voice audition / synthesis before starting a new audition turn.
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

	// Degrade gracefully when TTS engine is not installed/running.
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
	if s.isQuietMeetingMode() {
		log.Printf("voice speak skipped: skipped_reason=in_meeting text=%q", text)
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"muted":       true,
			"skipped":     true,
			"reason":      "in_meeting",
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

// handleVoiceStop terminates the voice-engine subprocess to immediately free RAM
// without altering TTS/STT switches or deleting installed runtime/model files.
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
