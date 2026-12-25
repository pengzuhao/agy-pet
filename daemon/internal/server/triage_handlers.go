package server

import (
	"fmt"
	"net/http"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// TriageItem represents one actionable or observable item in the multi-agent triage queue.
type TriageItem struct {
	ID             string `json:"id"`
	Agent          string `json:"agent"`
	AgentName      string `json:"agentName"`
	Title          string `json:"title"`
	Summary        string `json:"summary"`
	Workspace      string `json:"workspace"`
	AgeSec         int    `json:"ageSec"`
	RequestID      string `json:"requestId,omitempty"`
	CanApprove     bool   `json:"canApprove"`
	Status         string `json:"status,omitempty"`
	ToolName       string `json:"toolName,omitempty"`
	ConversationID string `json:"conversationId,omitempty"`
}

// TriageCounts summarizes the item counts across all triage priority groups.
type TriageCounts struct {
	NeedsYou int `json:"needsYou"`
	Errored  int `json:"errored"`
	Working  int `json:"working"`
	Done     int `json:"done"`
	Total    int `json:"total"`
}

// TriageSnapshot is returned by GET /api/triage with items grouped in strict priority order:
// needsYou > errored > working > done.
type TriageSnapshot struct {
	OK          bool         `json:"ok"`
	GeneratedAt string       `json:"generatedAt"`
	NeedsYou    []TriageItem `json:"needsYou"`
	Errored     []TriageItem `json:"errored"`
	Working     []TriageItem `json:"working"`
	Done        []TriageItem `json:"done"`
	Counts      TriageCounts `json:"counts"`
}

var (
	triageBearerRe   = regexp.MustCompile(`(?i)\b(bearer)\s+[A-Za-z0-9._\-~+/]+=*`)
	triageEnvKeyRe   = regexp.MustCompile(`(?i)\b([A-Z0-9_]*(?:API_?KEY|TOKEN|SECRET|PASSWORD|PASSWD|AUTH)[A-Z0-9_]*)\s*([=:])\s*("[^"]*"|'[^']*'|\S+)`)
	triageTokenLitRe = regexp.MustCompile(`\b(?:sk-[A-Za-z0-9_\-]{12,}|gh[pousr]_[A-Za-z0-9_]{16,}|xox[a-z]-[A-Za-z0-9\-]{12,}|AKIA[0-9A-Z]{16})\b`)
)

type approvalLister interface {
	List() []model.ApprovalRequest
}

func (s *Server) handleTriage(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.buildTriageSnapshot(time.Now()))
}

func (s *Server) buildTriageSnapshot(now time.Time) TriageSnapshot {
	if now.IsZero() {
		now = time.Now()
	}

	needsYou := make([]TriageItem, 0)
	errored := make([]TriageItem, 0)
	working := make([]TriageItem, 0)
	done := make([]TriageItem, 0)

	var snap model.StateSnapshot
	if s.deps.Machine != nil {
		snap = s.deps.Machine.Snapshot()
	}

	// Index active sessions by conversationId so hook-blocked approvals inherit workspace/title/age.
	sessionByConv := make(map[string]model.ActiveSession, len(snap.ActiveSessions))
	for _, sess := range snap.ActiveSessions {
		if cid := strings.TrimSpace(sess.ConversationID); cid != "" {
			sessionByConv[cid] = sess
		}
	}

	// 1. Gather all hook-blocked pending approvals (canApprove: true) from Approvals manager & snapshot.
	pendingReqs := make([]model.ApprovalRequest, 0, 2)
	seenReqIDs := make(map[string]bool)
	appendReq := func(req model.ApprovalRequest) {
		rid := strings.TrimSpace(req.RequestID)
		if rid == "" || seenReqIDs[rid] {
			return
		}
		seenReqIDs[rid] = true
		pendingReqs = append(pendingReqs, req)
	}
	if s.deps.Approvals != nil {
		if lister, ok := any(s.deps.Approvals).(approvalLister); ok {
			for _, req := range lister.List() {
				appendReq(req)
			}
		} else if cur := s.deps.Approvals.Current(); cur != nil {
			appendReq(*cur)
		}
	}
	if snap.Approval != nil {
		appendReq(*snap.Approval)
	}

	handledConvInNeedsYou := make(map[string]bool)

	for _, req := range pendingReqs {
		cid := strings.TrimSpace(req.ConversationID)
		sess, hasSess := sessionByConv[cid]
		if cid != "" {
			handledConvInNeedsYou[cid] = true
		}

		agentID, agentName := resolveTriageAgent(
			firstNonEmpty(req.AgentID, sess.AgentID),
			firstNonEmpty(req.AgentName, sess.AgentName),
			cid,
			sess.ModelName,
			req.Summary,
		)

		toolName := strings.TrimSpace(req.ToolName)
		if toolName == "" && hasSess {
			toolName = strings.TrimSpace(sess.LastTool)
		}

		title := sanitizeTriageOneLine(stripAgentTag(firstNonEmpty(sess.LastUserInput, req.Summary, toolName)), 64)
		if title == "" {
			title = "等待审批确认"
		}

		summary := formatApprovalTriageSummary(toolName, req.Command, req.Summary)
		workspace := strings.TrimSpace(sess.Cwd)

		ageSec := 0
		if hasSess {
			ageSec = computeAgeSec(now, sess.UpdatedAt, sess.StartedAt)
		}

		needsYou = append(needsYou, TriageItem{
			ID:             req.RequestID,
			Agent:          agentID,
			AgentName:      agentName,
			Title:          title,
			Summary:        summary,
			Workspace:      workspace,
			AgeSec:         ageSec,
			RequestID:      req.RequestID,
			CanApprove:     true,
			Status:         "needs_you",
			ToolName:       toolName,
			ConversationID: cid,
		})
	}

	// 2. Partition remaining active sessions into needsYou (local-DB/IDE waiting approvals), errored, and working.
	erroredConvIDs := make(map[string]bool)
	activeConvIDs := make(map[string]bool)

	for _, sess := range snap.ActiveSessions {
		cid := strings.TrimSpace(sess.ConversationID)
		if cid != "" {
			activeConvIDs[cid] = true
		}
		st := strings.ToLower(strings.TrimSpace(sess.Status))

		if st == "approval" {
			if cid != "" && handledConvInNeedsYou[cid] {
				continue
			}
			if cid != "" {
				handledConvInNeedsYou[cid] = true
			}
			agentID, agentName := resolveTriageAgent(sess.AgentID, sess.AgentName, cid, sess.ModelName, sess.ApprovalSummary)
			toolName := strings.TrimSpace(sess.LastTool)
			title := sanitizeTriageOneLine(stripAgentTag(firstNonEmpty(sess.LastUserInput, toolName, "等待 IDE 确认")), 64)
			summary := formatApprovalTriageSummary(toolName, "", sess.ApprovalSummary)
			if summary == "" {
				summary = "等待 IDE 确认"
			}
			itemID := cid
			if itemID == "" {
				itemID = fmt.Sprintf("approval-%d", len(needsYou)+1)
			}
			needsYou = append(needsYou, TriageItem{
				ID:             itemID,
				Agent:          agentID,
				AgentName:      agentName,
				Title:          title,
				Summary:        summary,
				Workspace:      strings.TrimSpace(sess.Cwd),
				AgeSec:         computeAgeSec(now, sess.UpdatedAt, sess.StartedAt),
				CanApprove:     false,
				Status:         "needs_you",
				ToolName:       toolName,
				ConversationID: cid,
			})
			continue
		}

		if st == "error" || st == "errored" || st == "failed" {
			if cid != "" {
				erroredConvIDs[cid] = true
			}
			agentID, agentName := resolveTriageAgent(sess.AgentID, sess.AgentName, cid, sess.ModelName, sess.ApprovalSummary)
			title := sanitizeTriageOneLine(stripAgentTag(firstNonEmpty(sess.LastUserInput, workspaceBaseName(sess.Cwd), "任务异常")), 64)
			summary := sanitizeTriageOneLine(stripAgentTag(firstNonEmpty(sess.ApprovalSummary, sess.LastUserInput, "执行出错")), 96)
			itemID := cid
			if itemID == "" {
				itemID = fmt.Sprintf("err-%d", len(errored)+1)
			}
			errored = append(errored, TriageItem{
				ID:             itemID,
				Agent:          agentID,
				AgentName:      agentName,
				Title:          title,
				Summary:        summary,
				Workspace:      strings.TrimSpace(sess.Cwd),
				AgeSec:         computeAgeSec(now, sess.UpdatedAt, sess.StartedAt),
				CanApprove:     false,
				Status:         "errored",
				ToolName:       strings.TrimSpace(sess.LastTool),
				ConversationID: cid,
			})
			continue
		}

		if cid != "" && handledConvInNeedsYou[cid] {
			continue
		}

		agentID, agentName := resolveTriageAgent(sess.AgentID, sess.AgentName, cid, sess.ModelName, sess.LastUserInput)
		toolName := strings.TrimSpace(sess.LastTool)
		title := sanitizeTriageOneLine(stripAgentTag(firstNonEmpty(sess.LastUserInput, workspaceBaseName(sess.Cwd), "运行中")), 64)
		summary := formatWorkingTriageSummary(toolName, title, st)
		itemID := cid
		if itemID == "" {
			itemID = fmt.Sprintf("work-%d", len(working)+1)
		}
		working = append(working, TriageItem{
			ID:             itemID,
			Agent:          agentID,
			AgentName:      agentName,
			Title:          title,
			Summary:        summary,
			Workspace:      strings.TrimSpace(sess.Cwd),
			AgeSec:         computeAgeSec(now, sess.StartedAt, sess.UpdatedAt),
			CanApprove:     false,
			Status:         "working",
			ToolName:       toolName,
			ConversationID: cid,
		})
	}

	// 3. Partition recently completed tasks into errored vs done (skipping any currently active conv).
	for idx, ct := range snap.CompletedTasks {
		cid := strings.TrimSpace(ct.ConversationID)
		if cid != "" && (handledConvInNeedsYou[cid] || activeConvIDs[cid] || erroredConvIDs[cid]) {
			continue
		}
		agentID, agentName := resolveTriageAgent(ct.AgentID, ct.AgentName, cid, "", ct.Summary)
		cleanSummary := sanitizeTriageOneLine(stripAgentTag(ct.Summary), 96)
		title := sanitizeTriageOneLine(cleanSummary, 64)
		ageSec := computeAgeSec(now, ct.CompletedAt, time.Time{})
		itemID := cid
		if itemID == "" {
			itemID = fmt.Sprintf("task-%d", idx+1)
		}
		workspace := ""
		if s.deps.Machine != nil && cid != "" {
			workspace = s.deps.Machine.SessionCwd(cid)
		}

		st := strings.ToLower(strings.TrimSpace(ct.Status))
		if st == "error" || st == "failed" {
			if cid != "" {
				erroredConvIDs[cid] = true
			}
			if title == "" {
				title = "任务执行失败"
			}
			if cleanSummary == "" {
				cleanSummary = "任务执行出错"
			}
			errored = append(errored, TriageItem{
				ID:             itemID,
				Agent:          agentID,
				AgentName:      agentName,
				Title:          title,
				Summary:        cleanSummary,
				Workspace:      workspace,
				AgeSec:         ageSec,
				CanApprove:     false,
				Status:         "errored",
				ConversationID: cid,
			})
			continue
		}

		if title == "" {
			title = "已完成任务"
		}
		if cleanSummary == "" {
			cleanSummary = "任务已完成"
		}
		done = append(done, TriageItem{
			ID:             itemID,
			Agent:          agentID,
			AgentName:      agentName,
			Title:          title,
			Summary:        cleanSummary,
			Workspace:      workspace,
			AgeSec:         ageSec,
			CanApprove:     false,
			Status:         "done",
			ConversationID: cid,
		})
	}

	// 4. Deterministic priority sorting within each bucket.
	// needsYou: interactive canApprove items first, then longest-waiting first, tie-break by ID.
	sort.Slice(needsYou, func(i, j int) bool {
		if needsYou[i].CanApprove != needsYou[j].CanApprove {
			return needsYou[i].CanApprove
		}
		if needsYou[i].AgeSec != needsYou[j].AgeSec {
			return needsYou[i].AgeSec > needsYou[j].AgeSec
		}
		return needsYou[i].ID < needsYou[j].ID
	})
	// errored & done: most recent first (smallest AgeSec first), tie-break by ID.
	sort.Slice(errored, func(i, j int) bool {
		if errored[i].AgeSec != errored[j].AgeSec {
			return errored[i].AgeSec < errored[j].AgeSec
		}
		return errored[i].ID < errored[j].ID
	})
	// working: longest-running or active first? Most recently updated/shortest age first keeps newest work visible, tie-break by ID.
	sort.Slice(working, func(i, j int) bool {
		if working[i].AgeSec != working[j].AgeSec {
			return working[i].AgeSec < working[j].AgeSec
		}
		return working[i].ID < working[j].ID
	})
	sort.Slice(done, func(i, j int) bool {
		if done[i].AgeSec != done[j].AgeSec {
			return done[i].AgeSec < done[j].AgeSec
		}
		return done[i].ID < done[j].ID
	})

	counts := TriageCounts{
		NeedsYou: len(needsYou),
		Errored:  len(errored),
		Working:  len(working),
		Done:     len(done),
		Total:    len(needsYou) + len(errored) + len(working) + len(done),
	}

	return TriageSnapshot{
		OK:          true,
		GeneratedAt: now.UTC().Format(time.RFC3339),
		NeedsYou:    needsYou,
		Errored:     errored,
		Working:     working,
		Done:        done,
		Counts:      counts,
	}
}

func resolveTriageAgent(agentID, agentName, convID, modelName, taggedText string) (string, string) {
	explicitName := strings.TrimSpace(agentName)

	// 1. Explicit agentID
	if raw := strings.TrimSpace(agentID); raw != "" {
		norm := agents.NormalizeAgentID(raw)
		if norm != "auto" {
			return norm, resolveTriageAgentDisplayName(norm, explicitName)
		}
	}

	// 2. Namespaced conversation ID prefix (e.g. "claude:sess-1", "cursor:turn-2")
	//    or default agent session ID (e.g. "claude-session", "cursor-session").
	if idx := strings.Index(convID, ":"); idx > 0 {
		prefix := strings.TrimSpace(convID[:idx])
		if prefix != "" {
			norm := agents.NormalizeAgentID(prefix)
			if norm != "auto" {
				return norm, resolveTriageAgentDisplayName(norm, explicitName)
			}
		}
	} else if strings.HasSuffix(convID, "-session") {
		prefix := strings.TrimSpace(strings.TrimSuffix(convID, "-session"))
		if prefix != "" {
			norm := agents.NormalizeAgentID(prefix)
			if norm != "auto" {
				return norm, resolveTriageAgentDisplayName(norm, explicitName)
			}
		}
	}

	// 3. Explicit agentName or leading "[AgentName] " tag in summary
	if explicitName != "" {
		if norm := inferAgentFromLabel(explicitName); norm != "" {
			return norm, resolveTriageAgentDisplayName(norm, explicitName)
		}
	}
	if tag := extractAgentTag(taggedText); tag != "" {
		if norm := inferAgentFromLabel(tag); norm != "" {
			return norm, resolveTriageAgentDisplayName(norm, firstNonEmpty(explicitName, tag))
		}
	}

	// 4. Model name hint (e.g., "codex", "cursor")
	if mn := strings.TrimSpace(modelName); mn != "" {
		if norm := inferAgentFromLabel(mn); norm != "" {
			return norm, resolveTriageAgentDisplayName(norm, explicitName)
		}
	}

	// Default to native Antigravity (AGY)
	return agents.AgentAGY, resolveTriageAgentDisplayName(agents.AgentAGY, explicitName)
}

func resolveTriageAgentDisplayName(canonID, explicitName string) string {
	if explicitName != "" {
		return explicitName
	}
	return agents.DisplayName(canonID)
}

func inferAgentFromLabel(label string) string {
	l := strings.ToLower(strings.TrimSpace(label))
	switch {
	case l == "":
		return ""
	case strings.Contains(l, "antigravity") || l == "agy" || strings.Contains(l, "(agy)"):
		return agents.AgentAGY
	case strings.Contains(l, "claude"):
		return agents.AgentClaude
	case strings.Contains(l, "cursor"):
		return agents.AgentCursor
	case strings.Contains(l, "codex") || strings.Contains(l, "openai") || l == "gpt":
		return agents.AgentCodex
	case strings.Contains(l, "workbuddy"):
		return agents.AgentWorkBuddy
	case l == "dsh" || strings.HasPrefix(l, "dsh "):
		return agents.AgentDSH
	case strings.Contains(l, "windsurf") || strings.Contains(l, "generic"):
		return agents.AgentGeneric
	default:
		return ""
	}
}

func extractAgentTag(s string) string {
	s = strings.TrimSpace(s)
	if !strings.HasPrefix(s, "[") {
		return ""
	}
	end := strings.Index(s, "]")
	if end <= 1 || end > 36 {
		return ""
	}
	return strings.TrimSpace(s[1:end])
}

func stripAgentTag(s string) string {
	s = strings.TrimSpace(s)
	if !strings.HasPrefix(s, "[") {
		return s
	}
	end := strings.Index(s, "]")
	if end <= 1 || end > 36 {
		return s
	}
	return strings.TrimSpace(s[end+1:])
}

func formatApprovalTriageSummary(toolName, command, rawSummary string) string {
	tool := sanitizeTriageOneLine(toolName, 32)
	cmd := sanitizeTriageOneLine(command, 80)
	sum := sanitizeTriageOneLine(stripAgentTag(rawSummary), 80)

	if cmd != "" {
		if tool != "" {
			return sanitizeTriageOneLine(tool+": "+cmd, 96)
		}
		return sanitizeTriageOneLine(cmd, 96)
	}
	if sum != "" {
		if tool != "" && !strings.Contains(strings.ToLower(sum), strings.ToLower(tool)) {
			return sanitizeTriageOneLine(tool+": "+sum, 96)
		}
		return sanitizeTriageOneLine(sum, 96)
	}
	if tool != "" {
		return sanitizeTriageOneLine(tool+": 等待审批确认", 96)
	}
	return "等待审批确认"
}

func formatWorkingTriageSummary(toolName, title, status string) string {
	tool := sanitizeTriageOneLine(toolName, 32)
	cleanTitle := sanitizeTriageOneLine(title, 72)
	if tool != "" && cleanTitle != "" && !strings.EqualFold(tool, cleanTitle) {
		return sanitizeTriageOneLine(tool+" · "+cleanTitle, 96)
	}
	if tool != "" {
		return sanitizeTriageOneLine(tool, 96)
	}
	if cleanTitle != "" {
		return sanitizeTriageOneLine(cleanTitle, 96)
	}
	if status == "thinking" {
		return "思考中"
	}
	return "执行中"
}

func sanitizeTriageOneLine(raw string, maxRunes int) string {
	if raw == "" {
		return ""
	}
	// Replace control characters / newlines / tabs with spaces and collapse runs.
	var b strings.Builder
	b.Grow(len(raw))
	prevSpace := true
	for _, r := range raw {
		if r == '\r' || r == '\n' || r == '\t' || unicode.IsControl(r) || unicode.IsSpace(r) {
			if !prevSpace {
				b.WriteByte(' ')
				prevSpace = true
			}
			continue
		}
		b.WriteRune(r)
		prevSpace = false
	}
	s := strings.TrimSpace(b.String())
	if s == "" {
		return ""
	}

	// Redact obvious inline secrets/tokens so triage menus and tooltips never leak credentials.
	s = triageBearerRe.ReplaceAllString(s, "$1 ***")
	s = triageEnvKeyRe.ReplaceAllString(s, "$1$2***")
	s = triageTokenLitRe.ReplaceAllString(s, "***")

	if maxRunes > 0 {
		runes := []rune(s)
		if len(runes) > maxRunes {
			return strings.TrimSpace(string(runes[:maxRunes])) + "…"
		}
	}
	return s
}

func computeAgeSec(now, primary, fallback time.Time) int {
	ref := primary
	if ref.IsZero() {
		ref = fallback
	}
	if ref.IsZero() {
		return 0
	}
	sec := int(now.Sub(ref).Seconds())
	if sec < 0 {
		return 0
	}
	return sec
}

func workspaceBaseName(cwd string) string {
	cwd = strings.TrimSpace(cwd)
	if cwd == "" {
		return ""
	}
	base := filepath.Base(cwd)
	if base == "." || base == "/" || base == `\` {
		return ""
	}
	return base
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if s := strings.TrimSpace(v); s != "" {
			return s
		}
	}
	return ""
}
