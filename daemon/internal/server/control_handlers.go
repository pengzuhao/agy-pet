package server

import (
	"context"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/control"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
)

func (s *Server) handleControlStatus(w http.ResponseWriter, _ *http.Request) {
	cfg := s.deps.ConfigStore.Get()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"enabled":         cfg.ControlEnabled,
		"peekabooEnabled": cfg.ControlPeekabooEnabled,
		"policies":        cfg.ControlPolicies,
		"appAllowlist":    cfg.ControlAppAllowlist,
		"appDenylist":     cfg.ControlAppDenylist,
		"domainDenylist":  cfg.ControlDomainDenylist,
		"msgAutoSend":     cfg.ControlMsgAutoSend,
		"rateLimitPerMin": cfg.ControlMsgRateLimitPerMin,
		"supportedApps":   control.SupportedMessagingApps,
		"recentCount":     s.deps.ControlAudit.Count(),
		"contactCount":    s.deps.Contacts.Count(),
	})
}

func (s *Server) handleControlContactsList(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"contacts": s.deps.Contacts.List(),
	})
}

func (s *Server) handleControlContactsUpsert(w http.ResponseWriter, r *http.Request) {
	var in control.WeChatContact
	if err := decodeJSON(r.Body, &in); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	contact, created, err := s.deps.Contacts.Upsert(in)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"created":  created,
		"contact":  contact,
		"contacts": s.deps.Contacts.List(),
	})
}

type controlContactsImportRequest struct {
	Text     string                  `json:"text,omitempty"`
	Contacts []control.WeChatContact `json:"contacts,omitempty"`
}

func (s *Server) handleControlContactsImport(w http.ResponseWriter, r *http.Request) {
	var req controlContactsImportRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	var (
		added   int
		updated int
		err     error
	)
	if len(req.Contacts) > 0 {
		added, updated, err = s.deps.Contacts.ImportContacts(req.Contacts)
	} else {
		added, updated, err = s.deps.Contacts.ImportText(req.Text)
	}
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"added":    added,
		"updated":  updated,
		"contacts": s.deps.Contacts.List(),
	})
}

func (s *Server) handleControlContactsDelete(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if err := s.deps.Contacts.Delete(id); err != nil {
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"deletedId": id,
		"contacts":  s.deps.Contacts.List(),
	})
}

type controlContactsResolveRequest struct {
	Recipient string `json:"recipient"`
}

func (s *Server) handleControlContactsResolve(w http.ResponseWriter, r *http.Request) {
	var req controlContactsResolveRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	resolution := s.deps.Contacts.Resolve(req.Recipient)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"resolution": resolution,
	})
}

func (s *Server) handleControlHistory(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"entries": s.deps.ControlAudit.Recent(50),
	})
}

func (s *Server) handleControlPermissionsCheck(w http.ResponseWriter, _ *http.Request) {
	cfg := s.deps.ConfigStore.Get()
	report := s.deps.ControlExec.CheckPermissions()
	if s.deps.DesktopExec != nil {
		pkItem := s.deps.DesktopExec.PeekabooStatus()
		report.Items = append(report.Items, pkItem)
		if cfg.ControlPeekabooEnabled && pkItem.Status == "denied" {
			report.SummaryText = "Peekaboo 缺少屏幕录制或辅助功能权限，请按提示完成授权"
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"report": report,
	})
}

// handleControlDesktopExecute evaluates, optionally awaits user confirmation synchronously
// on the floating approval card, and executes a policy-gated Peekaboo CLI primitive.
func (s *Server) handleControlDesktopExecute(w http.ResponseWriter, r *http.Request) {
	var req control.DesktopRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	if strings.TrimSpace(req.Source) == "" {
		req.Source = "mcp"
	}

	cfg := s.deps.ConfigStore.Get()
	eval := control.EvaluateDesktop(req, cfg)
	if eval.Decision == control.PolicyDeny {
		log.Printf("desktop control blocked: source=%s action=%s target=%s reason=%s", req.Source, req.Action, eval.TargetApp, eval.Reason)
		s.deps.ControlAudit.RecordDesktop(req.Source, req, eval, "blocked", false, eval.Reason)
		writeJSON(w, http.StatusForbidden, control.DesktopExecutionResult{
			OK:       false,
			Action:   req.Action,
			Decision: eval.Decision,
			Risk:     eval.Risk,
			Summary:  eval.Summary,
			Denied:   true,
			Error:    eval.Reason,
		})
		return
	}

	auditDecision := "allow"
	if eval.Decision == control.PolicyConfirm {
		timeoutSec := cfg.ApprovalTimeoutSec
		if timeoutSec < 10 {
			timeoutSec = 30
		}
		aprReq := s.deps.Approvals.Create(eval.ToolName, eval.Summary, eval.Detail, "mac_control", timeoutSec)
		aprReq.AgentID = control.ApprovalAgentID
		aprReq.AgentName = control.ApprovalAgentName

		log.Printf("desktop control awaiting confirmation: req=%s source=%s action=%s target=%s timeout=%ds",
			aprReq.RequestID, req.Source, req.Action, eval.TargetApp, timeoutSec)

		s.deps.Machine.SetPendingApprovalCount(s.deps.Approvals.PendingCount())
		s.deps.Machine.SetApproval(&aprReq, "🛡️ "+eval.Summary+"，请先确认一下哦~")
		s.deps.Hub.Broadcast("approval_request", aprReq)
		s.emitCue(model.CueAlert, "", model.EmotionWorried, true)

		waitCtx, cancel := context.WithCancel(r.Context())
		go func() {
			select {
			case <-s.closeCtx.Done():
				cancel()
			case <-waitCtx.Done():
			}
		}()
		decision, timedOut := s.deps.Approvals.Wait(waitCtx, aprReq.RequestID, time.Duration(timeoutSec)*time.Second)
		cancel()

		s.deps.Machine.SetApproval(s.deps.Approvals.Current(), "")
		s.deps.Machine.SetPendingApprovalCount(s.deps.Approvals.PendingCount())
		s.deps.Hub.Broadcast("approval_resolved", model.ApprovalResolved{
			RequestID: aprReq.RequestID,
			Decision:  decision,
		})

		if decision != "allow" {
			dLabel := "denied"
			status := http.StatusForbidden
			msg := "用户拒绝了桌面控制操作：" + eval.Summary
			if timedOut {
				dLabel = "timeout"
				status = http.StatusRequestTimeout
				msg = "桌面控制确认超时，已自动取消：" + eval.Summary
			}
			log.Printf("desktop control %s: req=%s action=%s target=%s timedOut=%v", dLabel, aprReq.RequestID, req.Action, eval.TargetApp, timedOut)
			s.deps.ControlAudit.RecordDesktop(req.Source, req, eval, dLabel, false, "")
			s.deps.Machine.SetState(model.StateIdle, msg, model.EmotionNeutral, 4200, "status", 0)
			writeJSON(w, status, control.DesktopExecutionResult{
				OK:       false,
				Action:   req.Action,
				Decision: dLabel,
				Risk:     eval.Risk,
				Summary:  eval.Summary,
				Denied:   !timedOut,
				TimedOut: timedOut,
				Error:    msg,
			})
			return
		}
		auditDecision = "confirmed"
		s.deps.Machine.SetState(model.StateWorking, "⏳ 正在执行："+eval.Summary, model.EmotionNeutral, 10000, "status", 0)
	}

	started := time.Now()
	outcome, err := s.deps.DesktopExec.ExecuteDesktop(r.Context(), req, eval)
	if err != nil {
		log.Printf("desktop control failed (%s): source=%s action=%s target=%s elapsed=%s err=%v hint=%q",
			auditDecision, req.Source, req.Action, eval.TargetApp, time.Since(started).Round(time.Millisecond), err, outcome.PermissionHint)
		s.deps.ControlAudit.RecordDesktop(req.Source, req, eval, auditDecision, false, err.Error())
		if auditDecision == "confirmed" {
			msg := "⚠️ " + err.Error()
			if outcome.PermissionHint != "" {
				msg += "\n" + outcome.PermissionHint
			}
			s.deps.Machine.SetState(model.StateError, msg, model.EmotionWorried, 8500, "error", 6*time.Second)
			s.emitCue(model.CueError, "", model.EmotionWorried, false)
		}
		writeJSON(w, http.StatusBadGateway, control.DesktopExecutionResult{
			OK:             false,
			Action:         req.Action,
			Decision:       auditDecision,
			Risk:           eval.Risk,
			Summary:        eval.Summary,
			Output:         outcome.Output,
			Truncated:      outcome.Truncated,
			Error:          err.Error(),
			PermissionHint: outcome.PermissionHint,
		})
		return
	}

	log.Printf("desktop control ok (%s): source=%s action=%s target=%s elapsed=%s truncated=%v",
		auditDecision, req.Source, req.Action, eval.TargetApp, time.Since(started).Round(time.Millisecond), outcome.Truncated)
	s.deps.ControlAudit.RecordDesktop(req.Source, req, eval, auditDecision, true, "")
	if auditDecision == "confirmed" {
		s.deps.Machine.SetState(model.StateHappy, "✨ "+outcome.Message, model.EmotionHappy, 4200, "status", 4*time.Second)
	}
	writeJSON(w, http.StatusOK, control.DesktopExecutionResult{
		OK:        true,
		Action:    req.Action,
		Decision:  auditDecision,
		Risk:      eval.Risk,
		Summary:   eval.Summary,
		Message:   outcome.Message,
		Output:    outcome.Output,
		Truncated: outcome.Truncated,
	})
}

type controlExecuteRequest struct {
	control.Action
	Text string `json:"text,omitempty"`
}

func (s *Server) handleControlExecute(w http.ResponseWriter, r *http.Request) {
	var req controlExecuteRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	action := req.Action
	if action.Type == "" && strings.TrimSpace(req.Text) != "" {
		parsed, ok := control.ParseLocalIntent(req.Text)
		if !ok {
			writeError(w, http.StatusBadRequest, "未能解析为明确的电脑控制指令")
			return
		}
		action = parsed
	}
	if action.Source == "" {
		action.Source = "api"
	}

	res := s.submitControlAction(action, false)
	status := http.StatusOK
	if res.RequiresConfirmation {
		status = http.StatusAccepted
	} else if res.Denied {
		status = http.StatusForbidden
	} else if !res.OK {
		status = http.StatusBadGateway
	}
	writeJSON(w, status, res)
}

func (s *Server) parseAndRunControlJSON(rawJSON, source string, announce bool) control.ExecutionResult {
	var action control.Action
	if err := json.Unmarshal([]byte(strings.TrimSpace(rawJSON)), &action); err != nil {
		log.Printf("control json parse failed: %v (raw=%q)", err, rawJSON)
		s.deps.Machine.ShowBubble("⚠️ 没听清具体的电脑控制参数，可以再说一次吗？", model.EmotionWorried, 4500, "error")
		return control.ExecutionResult{
			OK:    false,
			Error: "无效的电脑控制 JSON 指令",
		}
	}
	action.Source = source
	return s.submitControlAction(action, announce)
}

// submitControlAction evaluates policy/permissions, immediately runs allowed actions,
// blocks denied ones, and suspends confirm-gated actions behind the floating approval card.
func (s *Server) submitControlAction(action control.Action, announce bool) control.ExecutionResult {
	cfg := s.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	if action.Type == control.ActionCloseTab && strings.TrimSpace(action.App) == "" && strings.TrimSpace(action.Tab) == "" {
		if front := control.DetectFrontmostBrowser(); front != "" {
			action.App = front
		}
	}
	var contactRes *control.ContactResolution
	contactNote := ""
	if action.Type == control.ActionSendMessage && control.IsWeChatApp(action.App) && s.deps.Contacts != nil {
		rr := s.deps.Contacts.Resolve(action.Recipient)
		if rr.Matched || rr.Ambiguous {
			contactRes = &rr
		}
		if rr.Matched && !rr.Ambiguous && rr.Corrected {
			log.Printf("wechat contact auto-corrected: %q -> %q (%s, %.3f)", rr.Input, rr.Canonical, rr.MatchType, rr.Confidence)
			action.Recipient = rr.Canonical
			contactNote = "联系人已自动纠错: " + rr.Reason
		} else if rr.Ambiguous {
			log.Printf("wechat contact ambiguous: %q (%s)", rr.Input, rr.Reason)
			contactNote = "联系人提醒: " + rr.Reason
		}
	}
	eval := control.Evaluate(action, cfg, s.deps.ControlLimiter)
	if contactNote != "" && eval.Decision != control.PolicyDeny {
		eval.ContactNote = contactNote
		eval.Detail += "\n" + contactNote
	}

	if eval.Decision == control.PolicyDeny {
		log.Printf("control action blocked: source=%s action=%s target=%s reason=%s", action.Source, action.Type, eval.TargetApp, eval.Reason)
		s.deps.ControlAudit.Record(action.Source, action, eval, "blocked", false, eval.Reason)
		if announce {
			s.deps.Machine.SetState(model.StateIdle, "🛡️ "+eval.Reason, model.EmotionTsundere, 5200, "error", 0)
			s.emitCue(model.CueAlert, "", model.EmotionWorried, false)
		}
		return control.ExecutionResult{
			OK:                  false,
			Action:              action,
			Decision:            eval.Decision,
			Risk:                eval.Risk,
			Summary:             eval.Summary,
			Denied:              true,
			Error:               eval.Reason,
			RecipientResolution: contactRes,
		}
	}

	if eval.Decision == control.PolicyAllow {
		started := time.Now()
		outcome, err := s.deps.ControlExec.Execute(action, eval, cfg.ControlMsgAutoSend)
		if err != nil {
			log.Printf("control action failed (allow): source=%s action=%s target=%s elapsed=%s err=%v hint=%q",
				action.Source, action.Type, eval.TargetApp, time.Since(started).Round(time.Millisecond), err, outcome.PermissionHint)
			s.deps.ControlAudit.Record(action.Source, action, eval, "allow", false, err.Error())
			msg := "⚠️ " + err.Error()
			if outcome.PermissionHint != "" {
				msg += "\n" + outcome.PermissionHint
			}
			if announce {
				s.deps.Machine.SetState(model.StateError, msg, model.EmotionWorried, 7500, "error", 6*time.Second)
				s.emitCue(model.CueError, "", model.EmotionWorried, false)
			}
			return control.ExecutionResult{
				OK:                  false,
				Action:              action,
				Decision:            eval.Decision,
				Risk:                eval.Risk,
				Summary:             eval.Summary,
				Error:               err.Error(),
				PermissionHint:      outcome.PermissionHint,
				RecipientResolution: contactRes,
			}
		}
		log.Printf("control action ok (allow): source=%s action=%s target=%s elapsed=%s",
			action.Source, action.Type, eval.TargetApp, time.Since(started).Round(time.Millisecond))
		s.deps.ControlAudit.Record(action.Source, action, eval, "allow", true, "")
		outMsg := outcome.Message
		if contactRes != nil && contactRes.Corrected {
			outMsg += fmt.Sprintf("（已由「%s」自动纠错）", contactRes.Input)
		}
		if announce {
			s.deps.Machine.SetState(model.StateHappy, "✨ "+outMsg, p.EmotionForState(model.StateHappy), 4200, "status", 4*time.Second)
		}
		return control.ExecutionResult{
			OK:                  true,
			Action:              action,
			Decision:            eval.Decision,
			Risk:                eval.Risk,
			Summary:             eval.Summary,
			Message:             outMsg,
			RecipientResolution: contactRes,
		}
	}

	// PolicyConfirm: register an approval request and display the native confirmation card.
	timeoutSec := cfg.ApprovalTimeoutSec
	if timeoutSec < 10 {
		timeoutSec = 30
	}
	req := s.deps.Approvals.Create(eval.ToolName, eval.Summary, eval.Detail, "mac_control", timeoutSec)
	req.AgentID = control.ApprovalAgentID
	req.AgentName = control.ApprovalAgentName

	log.Printf("control action awaiting confirmation: req=%s source=%s action=%s target=%s timeout=%ds",
		req.RequestID, action.Source, action.Type, eval.TargetApp, timeoutSec)

	bubblePrompt := "🛡️ " + eval.Summary + "，请先确认一下哦~"
	if contactRes != nil && contactRes.Corrected {
		bubblePrompt = fmt.Sprintf("🛡️ %s（已由「%s」自动纠错），请先确认一下哦~", eval.Summary, contactRes.Input)
	} else if contactRes != nil && contactRes.Ambiguous {
		bubblePrompt = fmt.Sprintf("🛡️ %s（检测到多个相近联系人），请先核对一下哦~", eval.Summary)
	}
	s.deps.Machine.SetPendingApprovalCount(s.deps.Approvals.PendingCount())
	s.deps.Machine.SetApproval(&req, bubblePrompt)
	s.deps.Hub.Broadcast("approval_request", req)
	s.emitCue(model.CueAlert, "", model.EmotionWorried, true)

	go s.awaitAndRunConfirmedControl(req, action, eval, cfg.ControlMsgAutoSend, timeoutSec, contactRes)

	waitMsg := fmt.Sprintf("等待确认：%s", eval.Summary)
	if contactRes != nil && contactRes.Corrected {
		waitMsg += fmt.Sprintf("（已由「%s」自动纠错）", contactRes.Input)
	}
	return control.ExecutionResult{
		OK:                   true,
		Action:               action,
		Decision:             eval.Decision,
		Risk:                 eval.Risk,
		Summary:              eval.Summary,
		Message:              waitMsg,
		RequiresConfirmation: true,
		ApprovalRequestID:    req.RequestID,
		RecipientResolution:  contactRes,
	}
}

func (s *Server) awaitAndRunConfirmedControl(
	req model.ApprovalRequest,
	action control.Action,
	eval control.Evaluation,
	autoSend bool,
	timeoutSec int,
	contactRes *control.ContactResolution,
) {
	ctx, cancel := context.WithTimeout(s.closeCtx, time.Duration(timeoutSec)*time.Second)
	defer cancel()

	decision, timedOut := s.deps.Approvals.Wait(ctx, req.RequestID, time.Duration(timeoutSec)*time.Second)
	// Clear machine approval BEFORE updating count / broadcasting resolved,
	// otherwise the intermediate state snapshot still carries the resolved card and resurrects it in the UI.
	s.deps.Machine.SetApproval(s.deps.Approvals.Current(), "")
	s.deps.Machine.SetPendingApprovalCount(s.deps.Approvals.PendingCount())
	s.deps.Hub.Broadcast("approval_resolved", model.ApprovalResolved{
		RequestID: req.RequestID,
		Decision:  decision,
	})

	if decision != "allow" {
		auditDecision := "denied"
		bubbleMsg := "已取消电脑控制操作：" + eval.Summary
		if timedOut {
			auditDecision = "timeout"
			bubbleMsg = "确认超时，已自动取消：" + eval.Summary
		}
		log.Printf("control action %s: req=%s action=%s target=%s timedOut=%v",
			auditDecision, req.RequestID, action.Type, eval.TargetApp, timedOut)
		s.deps.ControlAudit.Record(action.Source, action, eval, auditDecision, false, "")
		s.deps.Machine.SetState(model.StateIdle, bubbleMsg, model.EmotionNeutral, 4200, "status", 0)
		return
	}

	// Surface immediate progress feedback before AppleScript / permission probe finishes.
	s.deps.Machine.SetState(model.StateWorking, "⏳ 正在执行："+eval.Summary, model.EmotionNeutral, 10000, "status", 0)

	started := time.Now()
	outcome, err := s.deps.ControlExec.Execute(action, eval, autoSend)
	if err != nil {
		log.Printf("control action failed (confirmed): req=%s source=%s action=%s target=%s elapsed=%s err=%v hint=%q",
			req.RequestID, action.Source, action.Type, eval.TargetApp, time.Since(started).Round(time.Millisecond), err, outcome.PermissionHint)
		s.deps.ControlAudit.Record(action.Source, action, eval, "confirmed", false, err.Error())
		msg := "⚠️ " + err.Error()
		if outcome.PermissionHint != "" {
			msg += "\n" + outcome.PermissionHint
		}
		s.deps.Machine.SetState(model.StateError, msg, model.EmotionWorried, 8500, "error", 6*time.Second)
		s.emitCue(model.CueError, "", model.EmotionWorried, false)
		return
	}

	log.Printf("control action ok (confirmed): req=%s source=%s action=%s target=%s elapsed=%s",
		req.RequestID, action.Source, action.Type, eval.TargetApp, time.Since(started).Round(time.Millisecond))
	s.deps.ControlAudit.Record(action.Source, action, eval, "confirmed", true, "")
	okMsg := outcome.Message
	if contactRes != nil && contactRes.Corrected {
		okMsg += fmt.Sprintf("（已由「%s」自动纠错）", contactRes.Input)
	}
	s.deps.Machine.SetState(model.StateHappy, "✨ "+okMsg, model.EmotionHappy, 4800, "status", 4*time.Second)
	s.emitCue(model.CueHappy, "", model.EmotionHappy, false)
}
