package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
)

func (s *Server) handleListAgents(w http.ResponseWriter, _ *http.Request) {
	snap := s.deps.Machine.Snapshot()
	activeByAgent := make(map[string]int)
	for _, sess := range snap.ActiveSessions {
		aid := sess.AgentID
		if aid == "" {
			if idx := strings.Index(sess.ConversationID, ":"); idx > 0 {
				aid = agents.NormalizeAgentID(sess.ConversationID[:idx])
			} else if strings.HasSuffix(sess.ConversationID, "-session") {
				aid = agents.NormalizeAgentID(strings.TrimSuffix(sess.ConversationID, "-session"))
			}
			if aid == "" || aid == "auto" {
				aid = agents.AgentAGY
			}
		}
		activeByAgent[aid]++
	}
	list := agents.DetectAll("", s.deps.Dispatcher.LSConnected(), activeByAgent)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":             true,
		"platform":       runtime.GOOS + "/" + runtime.GOARCH,
		"preferredAgent": snap.Config.PreferredAgent,
		"agents":         list,
	})
}

func (s *Server) handleInstallAgent(w http.ResponseWriter, r *http.Request) {
	agentID := strings.TrimSpace(r.PathValue("agent"))
	exePath, _ := os.Executable()
	res, err := agents.Install(agentID, exePath, "", "")
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleUninstallAgent(w http.ResponseWriter, r *http.Request) {
	agentID := strings.TrimSpace(r.PathValue("agent"))
	res, err := agents.Uninstall(agentID, "")
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

// handleAgentHook processes lifecycle hooks from any supported AI agent (AGY, Claude Code,
// Codex/GPT, Cursor, WorkBuddy, DSH, Generic) and returns the agent's native approval dialect.
func (s *Server) handleAgentHook(w http.ResponseWriter, r *http.Request) {
	rawAgent := strings.TrimSpace(r.PathValue("agent"))
	rawEvent := strings.TrimSpace(r.PathValue("event"))
	canonAgent := agents.NormalizeAgentID(rawAgent)
	if canonAgent == "auto" {
		canonAgent = agents.AgentGeneric
	}

	// Preserve full native Antigravity LS + transcript hook pipeline when agent == agy
	if canonAgent == agents.AgentAGY {
		r.SetPathValue("event", agents.NormalizeEventName(agents.AgentAGY, rawEvent))
		s.handleHook(w, r)
		return
	}

	body, _ := io.ReadAll(io.LimitReader(r.Body, 2<<20))
	s.notifyReconcileActivity()
	ev := agents.NormalizeHookPayload(canonAgent, rawEvent, body)
	if s.shouldIgnoreEphemeralProbe(ev.ConversationID, ev.Cwd, "") {
		if ev.Event == "PreToolUse" {
			writeJSON(w, http.StatusOK, agents.FormatApprovalResponse(ev.AgentID, "allow", ""))
		} else {
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "ignored": true})
		}
		return
	}
	cfg := s.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	tagPrefix := fmt.Sprintf("[%s] ", ev.AgentName)

	switch ev.Event {
	case "UserPromptSubmit":
		s.deps.Machine.UpsertSessionWithAgent(ev.ConversationID, ev.AgentID, ev.AgentName, ev.ModelName, ev.Cwd, "", ev.Prompt, "thinking")
		s.deps.Machine.SetStateFromHook(model.StateThinking, "", p.EmotionForState(model.StateThinking), 0, "status", 0)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "PreToolUse":
		s.deps.Machine.UpsertSessionWithAgent(ev.ConversationID, ev.AgentID, ev.AgentName, ev.ModelName, ev.Cwd, ev.ToolName, "", "working")
		s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 0, "status", 0)
		writeJSON(w, http.StatusOK, agents.FormatApprovalResponse(ev.AgentID, "allow", ""))

	case "PostToolUse":
		s.deps.Machine.UpsertSessionWithAgent(ev.ConversationID, ev.AgentID, ev.AgentName, ev.ModelName, ev.Cwd, ev.ToolName, "", "working")
		s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 0, "status", 0)
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "Stop":
		status := "done"
		if ev.IsError {
			status = "error"
		}
		rawSummary := strings.TrimSpace(ev.Summary)
		preparedSummary := agy.PrepareTextForSummary(rawSummary, 2000)
		shortSummary := agy.CleanForSpeech(rawSummary, 110)
		remaining := s.deps.Machine.CompleteSessionWithAgent(ev.ConversationID, ev.AgentID, ev.AgentName, ev.Cwd, tagPrefix+shortSummary, status)

		if cfg.TaskReportMode == model.TaskReportOff {
			s.deps.Machine.SetStateFromHook(model.StateIdle, "", p.EmotionForState(model.StateIdle), 0, "status", 0)
			writeJSON(w, http.StatusOK, map[string]any{"ok": true})
			return
		}

		// Unified content+session dedup prevents duplicate external agent Stop/Webhook callbacks
		// from repeating the same announcement.
		if already, _, _, skipReason := s.markReported(ev.ConversationID, preparedSummary); already {
			log.Printf("voice task_report skipped: agent=%s convID=%s skipped_reason=%s", ev.AgentName, ev.ConversationID, skipReason)
			writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deduped": true})
			return
		}

		src := s.resolveTaskReportSource(ev.ConversationID, ev.Cwd, ev.AgentName, ev.Prompt)
		reportLine := prependProjectToReportFallback(src.ProjectName, tagPrefix+p.FormatTaskReportForUser(ev.IsError, false, shortSummary, cfg.UserNickname))
		nextState := model.StateHappy
		em := p.EmotionForState(model.StateHappy)
		if ev.IsError {
			nextState = model.StateError
			em = model.EmotionWorried
		}
		shouldSpeak := cfg.TaskReportMode == model.TaskReportAll && cfg.TTSEnabled && rawSummary != ""
		if shouldSpeak && !ev.IsError {
			if suppress, reason := isRoutineWaitingOrPollingReport(preparedSummary); suppress {
				shouldSpeak = false
				log.Printf("voice task_report downgraded_to_bubble: agent=%s convID=%s reason=%s", ev.AgentName, ev.ConversationID, reason)
			} else if !s.allowBackgroundVoice(ev.ConversationID) {
				shouldSpeak = false
				log.Printf("voice task_report downgraded_to_bubble: agent=%s convID=%s reason=session_voice_cooldown", ev.AgentName, ev.ConversationID)
			}
		}
		if shouldSpeak {
			finalState := nextState
			finalFallback := 5 * time.Second
			if remaining > 0 {
				finalState = model.StateWorking
				finalFallback = 0
			}
			s.enqueueTaskReport(queuedTaskReport{
				agentName:          ev.AgentName,
				isErr:              ev.IsError,
				wasDispatched:      false,
				rawForSummary:      preparedSummary,
				taskPrompt:         ev.Prompt,
				fallbackReportText: reportLine,
				emotion:            em,
				finalState:         finalState,
				finalFallback:      finalFallback,
				source:             src,
			})
		} else if remaining > 0 || s.isReportSpeaking() || s.hasActiveVoiceTurn() {
			s.deps.Machine.ShowBubbleWithSource(reportLine, em, 5200, "report", src)
		} else {
			s.deps.Machine.SetStateFromHookWithSource(nextState, reportLine, em, 5600, "report", 5*time.Second, src)
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	case "Notification":
		msg := strings.TrimSpace(ev.Message)
		if msg == "" {
			msg = strings.TrimSpace(ev.Summary)
		}
		if msg != "" {
			s.deps.Machine.ShowBubble(tagPrefix+msg, p.EmotionForState(model.StateSpeaking), 5200, "status")
		}
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})

	default:
		writeJSON(w, http.StatusOK, map[string]any{"ok": true})
	}
}

type agentWebhookEventRequest struct {
	ConversationID string `json:"conversationId"`
	Status         string `json:"status"` // thinking | working | done | error | notify
	Summary        string `json:"summary"`
	ToolName       string `json:"toolName,omitempty"`
	Cwd            string `json:"cwd,omitempty"`
}

// handleAgentWebhookEvent provides a simple, universal JSON webhook for DSH, WorkBuddy,
// and custom scripts that do not speak Claude/Cursor hook schemas.
func (s *Server) handleAgentWebhookEvent(w http.ResponseWriter, r *http.Request) {
	rawAgent := strings.TrimSpace(r.PathValue("agent"))
	canonAgent := agents.NormalizeAgentID(rawAgent)
	if canonAgent == "auto" {
		canonAgent = agents.AgentGeneric
	}
	var req agentWebhookEventRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	status := strings.ToLower(strings.TrimSpace(req.Status))
	var hookEvent string
	switch status {
	case "thinking":
		hookEvent = "UserPromptSubmit"
	case "working", "tool":
		hookEvent = "PostToolUse"
	case "done", "complete", "error", "failed":
		hookEvent = "Stop"
	default:
		hookEvent = "Notification"
	}

	raw, _ := json.Marshal(map[string]any{
		"conversation_id": req.ConversationID,
		"status":          status,
		"summary":         req.Summary,
		"message":         req.Summary,
		"tool_name":       req.ToolName,
		"cwd":             req.Cwd,
		"is_error":        status == "error" || status == "failed",
	})
	cloned := r.Clone(r.Context())
	cloned.Body = io.NopCloser(strings.NewReader(string(raw)))
	cloned.SetPathValue("agent", canonAgent)
	cloned.SetPathValue("event", hookEvent)
	s.handleAgentHook(w, cloned)
}

// dispatchVoiceTaskMultiAgent routes voice dispatch requests to Antigravity LS (default when
// connected) or headless CLI agents (Claude Code / Codex GPT / Cursor Agent) based on preferredAgent.
func (s *Server) dispatchVoiceTaskMultiAgent(
	ctx context.Context,
	cfg model.Config,
	p personas.Persona,
	text, target string,
	turnCtx context.Context,
	turnGen uint64,
) (route, convID string, err error) {
	chosen := agents.ResolveDispatchTarget(cfg.PreferredAgent, s.deps.Dispatcher.LSConnected())
	if chosen == agents.AgentAGY {
		return s.deps.Dispatcher.Dispatch(ctx, text, target)
	}

	switch chosen {
	case agents.AgentClaude, agents.AgentCodex, agents.AgentCursor:
		convID = fmt.Sprintf("%s:voice-%d", chosen, time.Now().UnixMilli())
		route = chosen + "_cli"
		chosenName := agents.DisplayName(chosen)
		s.deps.Machine.UpsertSessionWithAgent(convID, chosen, chosenName, chosen, "", "", text, "working")
		go func(agentID, cid, prompt string) {
			res, runErr := agents.RunHeadlessCLITask(s.closeCtx, agentID, prompt, "")
			status := "done"
			isErr := runErr != nil
			summary := res.Output
			if isErr {
				status = "error"
				if summary == "" {
					summary = runErr.Error()
				}
			}
			rawSummary := summary
			shortSummary := agy.CleanForSpeech(rawSummary, 80)
			s.deps.Machine.CompleteSessionWithAgent(cid, agentID, firstNonEmpty(res.AgentName, agents.DisplayName(agentID)), "", fmt.Sprintf("[%s] %s", res.AgentName, shortSummary), status)
			curCfg := s.deps.ConfigStore.Get()
			curP := personas.MustGet(curCfg.PersonaID)
			src := s.resolveTaskReportSource(cid, "", firstNonEmpty(res.AgentName, agents.DisplayName(agentID)), prompt)
			line := prependProjectToReportFallback(src.ProjectName, fmt.Sprintf("[%s] %s", res.AgentName, curP.FormatTaskReportForUser(isErr, true, shortSummary, curCfg.UserNickname)))
			em := curP.EmotionForState(model.StateHappy)
			st := model.StateHappy
			if isErr {
				em = model.EmotionWorried
				st = model.StateError
			}
			if curCfg.TTSEnabled && curCfg.TaskReportMode != model.TaskReportOff && curCfg.TaskReportMode != model.TaskReportBubbleOnly {
				s.enqueueTaskReport(queuedTaskReport{
					agentName:          src.AgentName,
					isErr:              isErr,
					wasDispatched:      true,
					rawForSummary:      agy.PrepareTextForSummary(rawSummary, 2000),
					taskPrompt:         prompt,
					fallbackReportText: line,
					emotion:            em,
					finalState:         st,
					finalFallback:      5 * time.Second,
					source:             src,
				})
			} else if curCfg.TaskReportMode != model.TaskReportOff {
				if s.isReportSpeaking() || s.hasActiveVoiceTurn() {
					s.deps.Machine.ShowBubbleWithSource(line, em, 6200, "report", src)
				} else {
					s.deps.Machine.SetStateWithSource(st, line, em, 6200, "report", 5*time.Second, src)
				}
			}
			log.Printf("multi-agent headless dispatch finished: agent=%s convID=%s err=%v", agentID, cid, runErr)
		}(chosen, convID, text)
		return route, convID, nil

	default:
		// Fall back to Antigravity LS if available, otherwise return informative error
		if s.deps.Dispatcher.LSConnected() {
			return s.deps.Dispatcher.Dispatch(ctx, text, target)
		}
		return "", "", errors.Join(agy.ErrLSNotConnected, fmt.Errorf("当前目标 Agent (%s) 暂未检测到可用连接，请在 Antigravity AI 对话框发 /pet-connect 或在设置中心接入 Claude/Codex/Cursor", agents.DisplayName(chosen)))
	}
}
