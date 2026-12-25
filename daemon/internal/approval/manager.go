package approval

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

var (
	ErrNotFound        = errors.New("approval request not found or already resolved")
	ErrInvalidDecision = errors.New("decision must be allow, deny, or ask")
)

type pendingEntry struct {
	req     model.ApprovalRequest
	ch      chan string
	waiting bool
	seq     uint64
}

// Manager evaluates high-risk PreToolUse calls and suspends them until resolved or timed out.
type Manager struct {
	mu       sync.Mutex
	nextSeq  uint64
	pending  map[string]*pendingEntry
	resolved map[string]string
}

// NewManager creates an Approval Manager.
func NewManager() *Manager {
	return &Manager{
		pending:  make(map[string]*pendingEntry),
		resolved: make(map[string]string),
	}
}

// IsHighRisk determines whether a PreToolUse toolCall matches high-risk rules:
// 1) args contains BypassSandbox: true (case-insensitive key, bool true or "true"), OR
// 2) toolName matches config.HighRiskTools AND (patterns empty OR extracted command matches any pattern).
func IsHighRisk(tc *model.ToolCall, cfg model.Config) (bool, string, string) {
	if tc == nil {
		return false, "", ""
	}
	cmd := ExtractCommand(tc)
	cmdLower := strings.ToLower(cmd)

	// Explicit BypassSandbox: true always triggers approval.
	if hasBypassSandbox(tc.Args) {
		summary := fmt.Sprintf("沙箱外执行 %s", tc.Name)
		if cmd != "" {
			summary = fmt.Sprintf("沙箱外执行: %s", truncate(cmd, 80))
		}
		return true, summary, cmd
	}

	if !toolMatchesHighRisk(tc.Name, cfg.HighRiskTools) {
		return false, "", cmd
	}

	if len(cfg.HighRiskPatterns) == 0 {
		return true, fmt.Sprintf("高风险工具 %s", tc.Name), cmd
	}
	for _, pat := range cfg.HighRiskPatterns {
		p := strings.TrimSpace(pat)
		if p == "" {
			continue
		}
		// Match ONLY against the extracted command string — NEVER raw argsJSON keys
		// (prevents "BypassSandbox": false from false-positiving on every run_command!).
		if matchesHighRiskPattern(cmdLower, strings.ToLower(p)) {
			summary := fmt.Sprintf("命中高风险规则「%s」", p)
			return true, summary, cmd
		}
	}
	return false, "", cmd
}

func matchesHighRiskPattern(cmdLower, patLower string) bool {
	if !strings.HasSuffix(patLower, "/") {
		return strings.Contains(cmdLower, patLower)
	}
	// Root-path patterns such as "rm -rf /" must match "/" itself (end-of-string, space, *, ;, &, |),
	// not benign subdirectory paths like "rm -rf /tmp/build-cache".
	rest := cmdLower
	for {
		idx := strings.Index(rest, patLower)
		if idx < 0 {
			return false
		}
		after := idx + len(patLower)
		if after >= len(rest) {
			return true
		}
		switch rest[after] {
		case ' ', '\t', '\n', '*', ';', '&', '|', '"', '\'':
			return true
		}
		rest = rest[after:]
	}
}

// NeedsUserApproval detects tool calls that unconditionally pause for interactive
// user input in the host IDE even when AGY-Pet's own popup approval is disabled.
// It intentionally does NOT guess on run_command / HighRiskPatterns / BypassSandbox
// because Antigravity Auto / Always-Allow executes those immediately without prompting;
// genuine IDE command approval dialogs are caught accurately via LS RUN_STATE_IDLE +
// transcript tail inspection in reconcileSessionsOnce.
func NeedsUserApproval(tc *model.ToolCall, _ model.Config) (bool, string, string) {
	if tc == nil {
		return false, "", ""
	}
	nameLower := strings.ToLower(strings.TrimSpace(tc.Name))
	if nameLower == "ask_question" || nameLower == "askuserquestion" {
		return true, "等待回答问题", ExtractCommand(tc)
	}
	if hasBoolArg(tc.Args, "BlockedOnUser", true) {
		return true, "等待用户确认", ExtractCommand(tc)
	}
	return false, "", ""
}

func hasBoolArg(args map[string]any, key string, want bool) bool {
	for k, v := range args {
		if !strings.EqualFold(k, key) {
			continue
		}
		switch val := v.(type) {
		case bool:
			return val == want
		case string:
			if want && strings.EqualFold(strings.TrimSpace(val), "true") {
				return true
			}
			if !want && strings.EqualFold(strings.TrimSpace(val), "false") {
				return true
			}
		}
	}
	return false
}

// ExtractCommand extracts a human-readable command or argument summary from a ToolCall.
func ExtractCommand(tc *model.ToolCall) string {
	if tc == nil || len(tc.Args) == 0 {
		return ""
	}
	for _, key := range []string{"CommandLine", "commandLine", "command", "cmd", "Path", "path", "url", "URL"} {
		if v, ok := tc.Args[key]; ok {
			if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	raw, err := json.Marshal(tc.Args)
	if err != nil {
		return ""
	}
	return truncate(string(raw), 160)
}

func toolMatchesHighRisk(toolName string, highRiskTools []string) bool {
	name := strings.ToLower(strings.TrimSpace(toolName))
	if name == "" {
		return false
	}
	hasRunCommand := false
	for _, t := range highRiskTools {
		trimmed := strings.ToLower(strings.TrimSpace(t))
		if trimmed == "" {
			continue
		}
		if trimmed == name {
			return true
		}
		if trimmed == "run_command" {
			hasRunCommand = true
		}
	}
	if hasRunCommand {
		switch name {
		case "bash", "shell", "execute_command", "run_terminal_cmd":
			return true
		}
	}
	return false
}

func hasBypassSandbox(args map[string]any) bool {
	for k, v := range args {
		if !strings.EqualFold(k, "BypassSandbox") && !strings.EqualFold(k, "bypass_sandbox") {
			continue
		}
		switch val := v.(type) {
		case bool:
			if val {
				return true
			}
		case string:
			if strings.EqualFold(strings.TrimSpace(val), "true") {
				return true
			}
		}
	}
	return false
}

func truncate(s string, maxRunes int) string {
	r := []rune(s)
	if len(r) <= maxRunes {
		return s
	}
	return string(r[:maxRunes]) + "…"
}

func generateApprovalID() string {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		// crypto/rand.Read never fails on supported Go platforms; panic rather than issuing predictable IDs.
		panic(fmt.Sprintf("approval: crypto/rand failed: %v", err))
	}
	return "apr-" + hex.EncodeToString(raw[:])
}

// Create registers a new pending approval request and returns it.
func (m *Manager) Create(toolName, summary, command, conversationID string, timeoutSec int) model.ApprovalRequest {
	return m.CreateWithAgent("", "", toolName, summary, command, conversationID, timeoutSec)
}

// CreateWithAgent registers a new pending approval request carrying optional multi-agent
// identity (AgentID / AgentName) so Current() and Resolve() preserve it accurately.
func (m *Manager) CreateWithAgent(agentID, agentName, toolName, summary, command, conversationID string, timeoutSec int) model.ApprovalRequest {
	if timeoutSec <= 0 {
		timeoutSec = 30
	}
	id := generateApprovalID()
	req := model.ApprovalRequest{
		RequestID:      id,
		AgentID:        strings.TrimSpace(agentID),
		AgentName:      strings.TrimSpace(agentName),
		ToolName:       toolName,
		Summary:        summary,
		Command:        command,
		TimeoutSec:     timeoutSec,
		ConversationID: conversationID,
	}
	m.mu.Lock()
	m.nextSeq++
	m.pending[id] = &pendingEntry{
		req: req,
		ch:  make(chan string, 1),
		seq: m.nextSeq,
	}
	m.mu.Unlock()
	return req
}

// Wait blocks until Resolve is called for requestID, timeout expires, or ctx is canceled.
// On timeout or cancellation it cleans up and returns ("ask", true).
func (m *Manager) Wait(ctx context.Context, requestID string, timeout time.Duration) (decision string, timedOut bool) {
	m.mu.Lock()
	if dec, already := m.resolved[requestID]; already {
		delete(m.resolved, requestID)
		m.mu.Unlock()
		return dec, false
	}
	entry, ok := m.pending[requestID]
	if ok {
		entry.waiting = true
	}
	m.mu.Unlock()
	if !ok {
		return "ask", true
	}

	timer := time.NewTimer(timeout)
	defer timer.Stop()

	select {
	case dec := <-entry.ch:
		return dec, false
	case <-timer.C:
		m.remove(requestID)
		return "ask", true
	case <-ctx.Done():
		m.remove(requestID)
		return "ask", true
	}
}

// Resolve completes a pending approval with decision ("allow" | "deny" | "ask").
func (m *Manager) Resolve(requestID, decision string) (model.ApprovalRequest, error) {
	dec := strings.ToLower(strings.TrimSpace(decision))
	switch dec {
	case "allow", "deny", "ask":
	default:
		return model.ApprovalRequest{}, ErrInvalidDecision
	}

	m.mu.Lock()
	entry, ok := m.pending[requestID]
	if ok {
		delete(m.pending, requestID)
		if !entry.waiting {
			m.resolved[requestID] = dec
		}
	}
	m.mu.Unlock()

	if !ok {
		return model.ApprovalRequest{}, ErrNotFound
	}
	select {
	case entry.ch <- dec:
	default:
	}
	return entry.req, nil
}

// List returns all currently pending approval requests in deterministic FIFO creation order.
func (m *Manager) List() []model.ApprovalRequest {
	m.mu.Lock()
	defer m.mu.Unlock()
	if len(m.pending) == 0 {
		return nil
	}
	entries := make([]*pendingEntry, 0, len(m.pending))
	for _, entry := range m.pending {
		entries = append(entries, entry)
	}
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].seq != entries[j].seq {
			return entries[i].seq < entries[j].seq
		}
		return entries[i].req.RequestID < entries[j].req.RequestID
	})
	out := make([]model.ApprovalRequest, len(entries))
	for i, e := range entries {
		out[i] = e.req
	}
	return out
}

// Current returns the oldest currently pending approval request (if any) deterministically for state snapshots.
func (m *Manager) Current() *model.ApprovalRequest {
	m.mu.Lock()
	defer m.mu.Unlock()
	var oldest *pendingEntry
	for _, entry := range m.pending {
		if oldest == nil || entry.seq < oldest.seq || (entry.seq == oldest.seq && entry.req.RequestID < oldest.req.RequestID) {
			oldest = entry
		}
	}
	if oldest == nil {
		return nil
	}
	cp := oldest.req
	return &cp
}

// PendingCount returns the number of currently suspended approval requests.
func (m *Manager) PendingCount() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.pending)
}

func (m *Manager) remove(requestID string) {
	m.mu.Lock()
	delete(m.pending, requestID)
	m.mu.Unlock()
}
