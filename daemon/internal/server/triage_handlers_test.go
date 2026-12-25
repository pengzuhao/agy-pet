package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func TestTriageAuthAndOriginEnforcement(t *testing.T) {
	h := newTestHarness(t, nil)

	// 1. Missing Bearer token -> 401 Unauthorized
	reqNoAuth := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage", nil)
	recNoAuth := httptest.NewRecorder()
	h.handler.ServeHTTP(recNoAuth, reqNoAuth)
	if recNoAuth.Code != http.StatusUnauthorized {
		t.Fatalf("GET /api/triage without Bearer: got %d, want 401 (body=%s)", recNoAuth.Code, recNoAuth.Body.String())
	}

	// 2. Wrong Bearer token -> 401 Unauthorized
	reqWrong := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage", nil)
	reqWrong.Header.Set("Authorization", "Bearer deadbeef-wrong-token")
	recWrong := httptest.NewRecorder()
	h.handler.ServeHTTP(recWrong, reqWrong)
	if recWrong.Code != http.StatusUnauthorized {
		t.Fatalf("GET /api/triage with wrong Bearer: got %d, want 401", recWrong.Code)
	}

	// 3. Query param token must NOT bypass header auth on /api/triage -> 401
	reqQuery := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage?token="+h.srv.AuthToken(), nil)
	recQuery := httptest.NewRecorder()
	h.handler.ServeHTTP(recQuery, reqQuery)
	if recQuery.Code != http.StatusUnauthorized {
		t.Fatalf("GET /api/triage with ?token= query param: got %d, want 401", recQuery.Code)
	}

	// 4. Origin: null -> 403 Forbidden (even with valid Bearer token!)
	reqNullOrigin := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage", nil)
	reqNullOrigin.Header.Set("Origin", "null")
	reqNullOrigin.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
	recNullOrigin := httptest.NewRecorder()
	h.handler.ServeHTTP(recNullOrigin, reqNullOrigin)
	if recNullOrigin.Code != http.StatusForbidden {
		t.Fatalf("GET /api/triage with Origin: null: got %d, want 403", recNullOrigin.Code)
	}

	// 5. Untrusted external Origin -> 403 Forbidden
	reqEvilOrigin := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage", nil)
	reqEvilOrigin.Header.Set("Origin", "https://evil.example")
	reqEvilOrigin.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
	recEvilOrigin := httptest.NewRecorder()
	h.handler.ServeHTTP(recEvilOrigin, reqEvilOrigin)
	if recEvilOrigin.Code != http.StatusForbidden {
		t.Fatalf("GET /api/triage with external Origin: got %d, want 403", recEvilOrigin.Code)
	}

	// 6. Valid Bearer token + trusted agypet://app Origin -> 200 OK with empty structured groups
	reqOK := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage", nil)
	reqOK.Header.Set("Origin", "agypet://app")
	reqOK.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
	recOK := httptest.NewRecorder()
	h.handler.ServeHTTP(recOK, reqOK)
	if recOK.Code != http.StatusOK {
		t.Fatalf("GET /api/triage with valid Bearer: got %d, want 200 (body=%s)", recOK.Code, recOK.Body.String())
	}

	var snap TriageSnapshot
	if err := json.Unmarshal(recOK.Body.Bytes(), &snap); err != nil {
		t.Fatalf("decode TriageSnapshot failed: %v", err)
	}
	if !snap.OK || snap.Counts.Total != 0 || snap.NeedsYou == nil || snap.Errored == nil || snap.Working == nil || snap.Done == nil {
		t.Fatalf("unexpected empty triage snapshot: %+v", snap)
	}
}

func TestTriagePriorityGroupingAndSanitization(t *testing.T) {
	h := newTestHarness(t, nil)
	machine := h.srv.deps.Machine

	// 1. Hook-blocked pending approval (canApprove: true) with secret in command + multiline whitespace
	machine.UpsertSession("claude:sess-hook", "claude-sonnet", "/Users/dev/work/agy-pet", "Bash", "Deploy staging release", "working")
	apr := h.srv.deps.Approvals.CreateWithAgent(
		"claude",
		"Claude Code",
		"Bash",
		"[Claude Code] 命中高风险规则「git push」",
		"API_KEY=supersecret123 git push origin main\n--force-with-lease",
		"claude:sess-hook",
		45,
	)
	machine.SetSessionApproval("claude:sess-hook", "Bash", "[Claude Code] git push origin main")
	machine.SetPendingApprovalCount(h.srv.deps.Approvals.PendingCount())
	machine.SetApproval(&apr, "[Claude Code] 高危确认")

	// 2. Local-DB / IDE-detected waiting approval (canApprove: false, no requestId)
	machine.UpsertSession("agy-ide-wait-1", "gemini-2.5-pro", "/Users/dev/work/infra-repo", "run_command", "Apply terraform plan", "working")
	machine.SetSessionApproval("agy-ide-wait-1", "run_command", "terraform apply -auto-approve")

	// 3. Active working session (Cursor)
	machine.UpsertSession("cursor:sess-work-1", "cursor-sonnet", "/Users/dev/work/web-ui", "edit_file", "Refactor sidebar layout", "working")

	// 4. Errored completed session (Codex)
	machine.UpsertSession("codex:sess-err-1", "codex", "/Users/dev/work/api", "shell", "Run integration tests", "working")
	machine.CompleteSession("codex:sess-err-1", "[Codex / GPT] exit status 1: Bearer secret_token_xyz failed", "error")

	// 5. Recently completed done session (AGY)
	machine.UpsertSession("agy-done-1", "gemini-2.5-pro", "/Users/dev/work/docs", "write_file", "Update README", "working")
	machine.CompleteSession("agy-done-1", "Updated README installation guide", "done")

	// Call GET /api/triage with Bearer auth
	req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage", nil)
	req.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
	rec := httptest.NewRecorder()
	h.handler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/triage: got %d, want 200 (body=%s)", rec.Code, rec.Body.String())
	}

	var snap TriageSnapshot
	if err := json.Unmarshal(rec.Body.Bytes(), &snap); err != nil {
		t.Fatalf("decode triage snapshot: %v", err)
	}

	// Verify exact priority counts: 2 needsYou (1 hook + 1 IDE), 1 errored, 1 working, 1 done = 5 total
	if snap.Counts.NeedsYou != 2 || snap.Counts.Errored != 1 || snap.Counts.Working != 1 || snap.Counts.Done != 1 || snap.Counts.Total != 5 {
		t.Fatalf("unexpected triage counts: %+v\nsnapshot=%+v", snap.Counts, snap)
	}

	// Verify needsYou priority order: hook-blocked (canApprove=true) MUST come before IDE-only (canApprove=false)
	first := snap.NeedsYou[0]
	if !first.CanApprove || first.RequestID != apr.RequestID || first.Agent != "claude" || first.AgentName != "Claude Code" {
		t.Fatalf("expected hook-blocked Claude approval first, got %+v", first)
	}
	if first.Workspace != "/Users/dev/work/agy-pet" {
		t.Fatalf("expected workspace inherited from active session, got %q", first.Workspace)
	}
	if strings.Contains(first.Summary, "\n") || strings.Contains(first.Summary, "supersecret123") {
		t.Fatalf("expected single-line sanitized summary without secret, got %q", first.Summary)
	}
	if !strings.Contains(first.Summary, "API_KEY=***") || !strings.Contains(first.Summary, "Bash:") {
		t.Fatalf("expected tool name + redacted command in summary, got %q", first.Summary)
	}

	second := snap.NeedsYou[1]
	if second.CanApprove || second.RequestID != "" || second.ID != "agy-ide-wait-1" || second.Agent != "agy" {
		t.Fatalf("expected IDE waiting approval second with canApprove=false, got %+v", second)
	}
	if second.Workspace != "/Users/dev/work/infra-repo" {
		t.Fatalf("expected IDE approval workspace, got %q", second.Workspace)
	}
	if !strings.Contains(second.Summary, "run_command:") || !strings.Contains(second.Summary, "terraform apply") {
		t.Fatalf("unexpected IDE approval summary: %q", second.Summary)
	}

	// Verify errored group with secret redaction, agent tag stripping, and preserved workspace
	errItem := snap.Errored[0]
	if errItem.Agent != "codex" || errItem.CanApprove {
		t.Fatalf("unexpected errored item: %+v", errItem)
	}
	if errItem.Workspace != "/Users/dev/work/api" {
		t.Fatalf("expected errored item to preserve workspace, got %q", errItem.Workspace)
	}
	if strings.Contains(errItem.Summary, "secret_token_xyz") || strings.HasPrefix(errItem.Summary, "[Codex") {
		t.Fatalf("expected redacted/stripped error summary, got %q", errItem.Summary)
	}

	// Verify working group
	workItem := snap.Working[0]
	if workItem.Agent != "cursor" || workItem.AgentName != "Cursor" || workItem.Workspace != "/Users/dev/work/web-ui" {
		t.Fatalf("unexpected working item: %+v", workItem)
	}
	if !strings.Contains(workItem.Summary, "edit_file") || !strings.Contains(workItem.Summary, "Refactor sidebar layout") {
		t.Fatalf("expected tool + title in working summary, got %q", workItem.Summary)
	}

	// Verify done group preserves workspace
	doneItem := snap.Done[0]
	if doneItem.Agent != "agy" || doneItem.CanApprove || !strings.Contains(doneItem.Summary, "Updated README") {
		t.Fatalf("unexpected done item: %+v", doneItem)
	}
	if doneItem.Workspace != "/Users/dev/work/docs" {
		t.Fatalf("expected done item to preserve workspace, got %q", doneItem.Workspace)
	}

	// Verify generatedAt parses as RFC3339
	if _, err := time.Parse(time.RFC3339, snap.GeneratedAt); err != nil {
		t.Fatalf("invalid generatedAt %q: %v", snap.GeneratedAt, err)
	}
}

func TestTriageConcurrentHookApprovalsAndApprovalPriority(t *testing.T) {
	h := newTestHarness(t, nil)
	approvalOn := true
	if _, err := h.srv.deps.ConfigStore.Update(model.ConfigPatch{ApprovalEnabled: &approvalOn}); err != nil {
		t.Fatalf("enable approvals: %v", err)
	}

	// Launch two concurrent PreToolUse hooks:
	// 1) Claude Code hook omitting session_id -> conversationId becomes "claude-session" (no colon!)
	// 2) Native AGY hook -> conversationId "agy-conv-2"
	claudeDone := make(chan int, 1)
	go func() {
		req := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:17388/api/agents/claude/hook/PreToolUse",
			strings.NewReader(`{"tool_name":"Bash","tool_input":{"command":"git push origin main"},"cwd":"/Users/dev/claude-repo"}`))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
		rec := httptest.NewRecorder()
		h.handler.ServeHTTP(rec, req)
		claudeDone <- rec.Code
	}()

	agyDone := make(chan int, 1)
	go func() {
		req := httptest.NewRequest(http.MethodPost, "http://127.0.0.1:17388/api/hooks/PreToolUse",
			strings.NewReader(`{"conversationId":"agy-conv-2","cwd":"/Users/dev/agy-repo","toolCall":{"name":"run_command","args":{"CommandLine":"kubectl delete pod foo"}}}`))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
		rec := httptest.NewRecorder()
		h.handler.ServeHTTP(rec, req)
		agyDone <- rec.Code
	}()

	deadline := time.Now().Add(2 * time.Second)
	for h.srv.deps.Approvals.PendingCount() < 2 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if got := h.srv.deps.Approvals.PendingCount(); got != 2 {
		t.Fatalf("expected 2 concurrent pending approvals, got %d", got)
	}

	// GET /api/triage must expose BOTH concurrent hook approvals with canApprove: true
	// and attribute "claude-session" to "claude" (NOT "agy").
	reqTriage := httptest.NewRequest(http.MethodGet, "http://127.0.0.1:17388/api/triage", nil)
	reqTriage.Header.Set("Authorization", "Bearer "+h.srv.AuthToken())
	recTriage := httptest.NewRecorder()
	h.handler.ServeHTTP(recTriage, reqTriage)
	if recTriage.Code != http.StatusOK {
		t.Fatalf("GET /api/triage failed: %d %s", recTriage.Code, recTriage.Body.String())
	}
	var snap TriageSnapshot
	if err := json.Unmarshal(recTriage.Body.Bytes(), &snap); err != nil {
		t.Fatalf("decode triage: %v", err)
	}
	if len(snap.NeedsYou) != 2 {
		t.Fatalf("expected 2 concurrent canApprove items in needsYou, got %+v", snap.NeedsYou)
	}
	var claudeReqID, agyReqID string
	for _, item := range snap.NeedsYou {
		if !item.CanApprove || item.RequestID == "" {
			t.Fatalf("expected canApprove=true with RequestID for %+v", item)
		}
		switch item.ConversationID {
		case "claude-session":
			if item.Agent != "claude" || item.Workspace != "/Users/dev/claude-repo" {
				t.Fatalf("claude-session misattributed or lost workspace: %+v", item)
			}
			claudeReqID = item.RequestID
		case "agy-conv-2":
			if item.Agent != "agy" || item.Workspace != "/Users/dev/agy-repo" {
				t.Fatalf("agy-conv-2 misattributed or lost workspace: %+v", item)
			}
			agyReqID = item.RequestID
		default:
			t.Fatalf("unexpected conversationId in needsYou: %+v", item)
		}
	}
	if claudeReqID == "" || agyReqID == "" {
		t.Fatalf("missing request IDs: claude=%q agy=%q", claudeReqID, agyReqID)
	}

	// Resolve Claude approval first: pet state MUST remain StateApproval while AGY approval is still pending!
	if _, err := h.srv.deps.Approvals.Resolve(claudeReqID, "allow"); err != nil {
		t.Fatalf("resolve claude approval: %v", err)
	}
	select {
	case code := <-claudeDone:
		if code != http.StatusOK {
			t.Fatalf("claude hook expected 200, got %d", code)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for claude hook response")
	}

	midSnap := h.machine.Snapshot()
	if midSnap.State != model.StateApproval || midSnap.PendingApprovals != 1 {
		t.Fatalf("expected StateApproval & PendingApprovals=1 while second approval pending, got state=%s pending=%d", midSnap.State, midSnap.PendingApprovals)
	}

	// Resolve second (AGY) approval: pet state now transitions cleanly to StateWorking!
	if _, err := h.srv.deps.Approvals.Resolve(agyReqID, "allow"); err != nil {
		t.Fatalf("resolve agy approval: %v", err)
	}
	select {
	case code := <-agyDone:
		if code != http.StatusOK {
			t.Fatalf("agy hook expected 200, got %d", code)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for agy hook response")
	}

	finalSnap := h.machine.Snapshot()
	if finalSnap.State != model.StateWorking || finalSnap.PendingApprovals != 0 {
		t.Fatalf("expected StateWorking & PendingApprovals=0 after all approvals resolved, got state=%s pending=%d", finalSnap.State, finalSnap.PendingApprovals)
	}

	// Verify notifyNewIDEApprovals suppresses duplicates across ALL concurrent pending hook approvals.
	apr1 := h.srv.deps.Approvals.CreateWithAgent("agy", "Antigravity", "run_command", "cmd1", "git push", "conv-dup-1", 30)
	apr2 := h.srv.deps.Approvals.CreateWithAgent("agy", "Antigravity", "run_command", "cmd2", "kubectl delete", "conv-dup-2", 30)
	defer func() {
		_, _ = h.srv.deps.Approvals.Resolve(apr1.RequestID, "allow")
		_, _ = h.srv.deps.Approvals.Resolve(apr2.RequestID, "allow")
	}()
	h.machine.SetSessionApproval("conv-dup-1", "run_command", "cmd1")
	h.machine.SetSessionApproval("conv-dup-2", "run_command", "cmd2")
	h.srv.notifyNewIDEApprovals([]model.ActiveSession{
		{ConversationID: "conv-dup-1", Status: "approval", LastTool: "run_command", ApprovalSummary: "cmd1"},
		{ConversationID: "conv-dup-2", Status: "approval", LastTool: "run_command", ApprovalSummary: "cmd2"},
	})
	tr := h.srv.getReconcileTracker()
	tr.mu.Lock()
	notified1 := tr.notifiedApprovals["conv-dup-1"]
	notified2 := tr.notifiedApprovals["conv-dup-2"]
	tr.mu.Unlock()
	if notified1 != "" || notified2 != "" {
		t.Fatalf("expected both concurrent hook approvals suppressed in notifyNewIDEApprovals, got notified1=%q notified2=%q", notified1, notified2)
	}
}
