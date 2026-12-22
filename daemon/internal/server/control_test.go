package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/control"
)

type fakeControlExecutor struct {
	mu      sync.Mutex
	calls   []control.Action
	autoSnd []bool
	err     error
}

func (f *fakeControlExecutor) Execute(action control.Action, eval control.Evaluation, autoSend bool) (control.ExecOutcome, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, action)
	f.autoSnd = append(f.autoSnd, autoSend)
	if f.err != nil {
		return control.ExecOutcome{}, f.err
	}
	return control.ExecOutcome{Message: "执行成功: " + eval.Summary}, nil
}

func (f *fakeControlExecutor) CheckPermissions() control.PermissionReport {
	return control.PermissionReport{
		Platform:    "darwin",
		Supported:   true,
		CheckedAt:   time.Now(),
		SummaryText: "mock ok",
		Items:       []control.PermissionItem{{Key: "accessibility", Label: "辅助功能", Status: "granted"}},
	}
}

func (f *fakeControlExecutor) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

func TestControlExecuteAllowConfirmDenyAndVoiceRoute(t *testing.T) {
	fakeExec := &fakeControlExecutor{}
	h := newTestHarness(t, &stubCompanion{
		convID: "comp-ctl-1",
		chunks: []string{"[CONTROL] {\"type\":\"open_url\",\"url\":\"https://golang.org\"}\n好的，马上打开 Go 官网~"},
	})
	h.srv.deps.ControlExec = fakeExec

	// 0. Opt-in safe default: controlEnabled=false blocks open_app with 403 until enabled.
	preBody, _ := json.Marshal(map[string]any{"type": "open_app", "app": "Safari"})
	preResp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(preBody))
	if err != nil {
		t.Fatalf("pre open_app POST failed: %v", err)
	}
	preResp.Body.Close()
	if preResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 by default while controlEnabled=false, got %d", preResp.StatusCode)
	}
	enBody, _ := json.Marshal(map[string]any{"controlEnabled": true})
	enResp, err := h.client.Post(h.baseURL+"/api/config", "application/json", bytes.NewReader(enBody))
	if err != nil || enResp.StatusCode != http.StatusOK {
		t.Fatalf("enable controlEnabled failed: err=%v resp=%v", err, enResp)
	}
	enResp.Body.Close()

	// 1. Direct open_app executes immediately (default policy: allow).
	body, _ := json.Marshal(map[string]any{"type": "open_app", "app": "Safari"})
	resp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(body))
	if err != nil {
		t.Fatalf("open_app POST failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for allowed open_app, got %d", resp.StatusCode)
	}
	if fakeExec.count() != 1 {
		t.Fatalf("expected 1 execution, got %d", fakeExec.count())
	}

	// 2. Dangerous URL is blocked with 403 and never executes.
	badBody, _ := json.Marshal(map[string]any{"type": "open_url", "url": "javascript:alert(1)"})
	badResp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(badBody))
	if err != nil {
		t.Fatalf("bad open_url POST failed: %v", err)
	}
	defer badResp.Body.Close()
	if badResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for blocked scheme, got %d", badResp.StatusCode)
	}
	if fakeExec.count() != 1 {
		t.Fatalf("expected blocked action not to execute, got %d", fakeExec.count())
	}

	// 3. send_message pauses behind confirmation card (202 Accepted) until user allows.
	msgBody, _ := json.Marshal(map[string]any{
		"type":      "send_message",
		"app":       "飞书",
		"recipient": "张三",
		"message":   "下午三点开会",
	})
	msgResp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(msgBody))
	if err != nil {
		t.Fatalf("send_message POST failed: %v", err)
	}
	defer msgResp.Body.Close()
	if msgResp.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202 for confirm-gated send_message, got %d", msgResp.StatusCode)
	}
	var execRes control.ExecutionResult
	if err := json.NewDecoder(msgResp.Body).Decode(&execRes); err != nil {
		t.Fatalf("decode send_message resp: %v", err)
	}
	if !execRes.RequiresConfirmation || execRes.ApprovalRequestID == "" {
		t.Fatalf("expected approvalRequestId, got %+v", execRes)
	}
	if fakeExec.count() != 1 {
		t.Fatalf("send_message must not run before approval, got %d", fakeExec.count())
	}

	// Approve via existing POST /api/approval/{requestId}.
	aprBody, _ := json.Marshal(map[string]any{"decision": "allow"})
	aprResp, err := h.client.Post(h.baseURL+"/api/approval/"+execRes.ApprovalRequestID, "application/json", bytes.NewReader(aprBody))
	if err != nil {
		t.Fatalf("approval POST failed: %v", err)
	}
	defer aprResp.Body.Close()
	if aprResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 resolving approval, got %d", aprResp.StatusCode)
	}

	deadline := time.Now().Add(2 * time.Second)
	for fakeExec.count() < 2 && time.Now().Before(deadline) {
		time.Sleep(15 * time.Millisecond)
	}
	if fakeExec.count() != 2 {
		t.Fatalf("expected send_message to execute after approval, got %d", fakeExec.count())
	}

	// 4. Denied close_app must not execute.
	closeBody, _ := json.Marshal(map[string]any{"type": "close_app", "app": "WeChat"})
	closeResp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(closeBody))
	if err != nil {
		t.Fatalf("close_app POST failed: %v", err)
	}
	defer closeResp.Body.Close()
	var closeRes control.ExecutionResult
	_ = json.NewDecoder(closeResp.Body).Decode(&closeRes)
	denyBody, _ := json.Marshal(map[string]any{"decision": "deny"})
	denyResp, _ := h.client.Post(h.baseURL+"/api/approval/"+closeRes.ApprovalRequestID, "application/json", bytes.NewReader(denyBody))
	if denyResp != nil {
		denyResp.Body.Close()
	}
	time.Sleep(60 * time.Millisecond)
	if fakeExec.count() != 2 {
		t.Fatalf("denied close_app must not execute, got %d", fakeExec.count())
	}

	// 5. Voice input routes through [CONTROL] directive cleanly.
	vBody, _ := json.Marshal(map[string]any{"text": "帮我看看 Go 官网", "mode": "auto"})
	vResp, err := h.client.Post(h.baseURL+"/api/voice/input", "application/json", bytes.NewReader(vBody))
	if err != nil {
		t.Fatalf("voice/input POST failed: %v", err)
	}
	defer vResp.Body.Close()
	var vr voiceInputResponse
	_ = json.NewDecoder(vResp.Body).Decode(&vr)
	if vr.Route != "control" {
		t.Fatalf("expected voice route control, got %q", vr.Route)
	}
	deadline = time.Now().Add(2 * time.Second)
	for fakeExec.count() < 3 && time.Now().Before(deadline) {
		time.Sleep(15 * time.Millisecond)
	}
	if fakeExec.count() != 3 {
		t.Fatalf("expected companion [CONTROL] action to execute, got %d", fakeExec.count())
	}

	// 6. Status, history & permissions endpoints respond cleanly.
	stResp, err := h.client.Get(h.baseURL + "/api/control/status")
	if err != nil || stResp.StatusCode != http.StatusOK {
		t.Fatalf("control/status failed: err=%v status=%v", err, stResp)
	}
	stResp.Body.Close()

	histResp, err := h.client.Get(h.baseURL + "/api/control/history")
	if err != nil || histResp.StatusCode != http.StatusOK {
		t.Fatalf("control/history failed: err=%v status=%v", err, histResp)
	}
	var histPayload struct {
		OK      bool                 `json:"ok"`
		Entries []control.AuditEntry `json:"entries"`
	}
	_ = json.NewDecoder(histResp.Body).Decode(&histPayload)
	histResp.Body.Close()
	if !histPayload.OK || len(histPayload.Entries) < 4 {
		t.Fatalf("expected >=4 audit entries, got %+v", histPayload)
	}

	permResp, err := h.client.Post(h.baseURL+"/api/control/permissions/check", "application/json", bytes.NewReader([]byte("{}")))
	if err != nil || permResp.StatusCode != http.StatusOK {
		t.Fatalf("control/permissions/check failed: err=%v status=%v", err, permResp)
	}
	permResp.Body.Close()

	// 7. close_tab pauses behind confirmation card (202) and runs after approval.
	tabBody, _ := json.Marshal(map[string]any{"type": "close_tab", "app": "Google Chrome", "tab": "github"})
	tabResp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(tabBody))
	if err != nil {
		t.Fatalf("close_tab POST failed: %v", err)
	}
	defer tabResp.Body.Close()
	if tabResp.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202 for confirm-gated close_tab, got %d", tabResp.StatusCode)
	}
	var tabRes control.ExecutionResult
	if err := json.NewDecoder(tabResp.Body).Decode(&tabRes); err != nil {
		t.Fatalf("decode close_tab resp: %v", err)
	}
	if !tabRes.RequiresConfirmation || tabRes.ApprovalRequestID == "" {
		t.Fatalf("expected approvalRequestId for close_tab, got %+v", tabRes)
	}
	tabApproveBody, _ := json.Marshal(map[string]any{"decision": "allow"})
	tabApproveResp, err := h.client.Post(h.baseURL+"/api/approval/"+tabRes.ApprovalRequestID, "application/json", bytes.NewReader(tabApproveBody))
	if err != nil {
		t.Fatalf("approve close_tab failed: %v", err)
	}
	tabApproveResp.Body.Close()
	deadline = time.Now().Add(2 * time.Second)
	for fakeExec.count() < 4 && time.Now().Before(deadline) {
		time.Sleep(15 * time.Millisecond)
	}
	if fakeExec.count() != 4 {
		t.Fatalf("expected close_tab to execute after approval, got %d", fakeExec.count())
	}
}

func TestConfirmedControlFailureSetsErrorBubbleAndHint(t *testing.T) {
	fakeExec := &fakeControlExecutor{
		err: errors.New("操作 WeChat 失败：缺少辅助功能权限（UI elements enabled = false）"),
	}
	h := newTestHarness(t, &stubCompanion{convID: "comp-ctl-fail"})
	h.srv.deps.ControlExec = fakeExec
	enBody, _ := json.Marshal(map[string]any{"controlEnabled": true})
	enResp, err := h.client.Post(h.baseURL+"/api/config", "application/json", bytes.NewReader(enBody))
	if err != nil || enResp.StatusCode != http.StatusOK {
		t.Fatalf("enable controlEnabled failed: err=%v resp=%v", err, enResp)
	}
	enResp.Body.Close()

	msgBody, _ := json.Marshal(map[string]any{
		"type":      "send_message",
		"app":       "WeChat",
		"recipient": "张三",
		"message":   "测试一下",
	})
	resp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(msgBody))
	if err != nil {
		t.Fatalf("send_message POST failed: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusAccepted {
		t.Fatalf("expected 202, got %d", resp.StatusCode)
	}
	var execRes control.ExecutionResult
	if err := json.NewDecoder(resp.Body).Decode(&execRes); err != nil {
		t.Fatalf("decode: %v", err)
	}

	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	aprBody, _ := json.Marshal(map[string]any{"decision": "allow"})
	aprResp, err := h.client.Post(h.baseURL+"/api/approval/"+execRes.ApprovalRequestID, "application/json", bytes.NewReader(aprBody))
	if err != nil {
		t.Fatalf("approval POST failed: %v", err)
	}
	aprResp.Body.Close()

	seenResolved := false
	seenError := false
	timeout := time.After(2 * time.Second)
	for !seenError {
		select {
		case ev := <-sseCh:
			switch ev.Type {
			case "approval_resolved":
				seenResolved = true
			case "state":
				var snap struct {
					State    string `json:"state"`
					Approval *struct {
						RequestID string `json:"requestId"`
					} `json:"approval"`
					Bubble *struct {
						Kind string `json:"kind"`
					} `json:"bubble"`
				}
				if err := json.Unmarshal(ev.Data, &snap); err != nil {
					t.Fatalf("decode sse state: %v", err)
				}
				if seenResolved && snap.Approval != nil && snap.Approval.RequestID == execRes.ApprovalRequestID {
					t.Fatalf("state snapshot after approval_resolved still carried resolved approval %s", execRes.ApprovalRequestID)
				}
				if snap.State == "error" && snap.Bubble != nil && snap.Bubble.Kind == "error" {
					seenError = true
				}
			}
		case <-timeout:
			t.Fatalf("timed out waiting for error state/bubble (seenResolved=%v)", seenResolved)
		}
	}
	if !seenResolved {
		t.Fatalf("expected approval_resolved SSE event before completion")
	}
}

type fakeDesktopExecutor struct {
	mu    sync.Mutex
	calls []control.DesktopRequest
	out   string
	err   error
}

func (f *fakeDesktopExecutor) ExecuteDesktop(_ context.Context, req control.DesktopRequest, eval control.Evaluation) (control.DesktopExecOutcome, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, req)
	if f.err != nil {
		return control.DesktopExecOutcome{}, f.err
	}
	return control.DesktopExecOutcome{Message: eval.Summary, Output: f.out}, nil
}

func (f *fakeDesktopExecutor) PeekabooStatus() control.PermissionItem {
	return control.PermissionItem{Key: "peekaboo", Label: "Peekaboo", Status: "granted", Hint: "ok"}
}

func (f *fakeDesktopExecutor) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

func TestControlDesktopExecuteOptInSyncApprovalAndAudit(t *testing.T) {
	fakeDesk := &fakeDesktopExecutor{out: `{"elements":[{"id":"B1","label":"Save"}]}`}
	h := newTestHarness(t, &stubCompanion{convID: "comp-desk-1"})
	h.srv.deps.DesktopExec = fakeDesk

	// 1. Blocked by default while controlPeekabooEnabled=false.
	seeBody, _ := json.Marshal(map[string]any{"action": "desktop_see", "app": "Safari"})
	resp, err := h.client.Post(h.baseURL+"/api/control/desktop/execute", "application/json", bytes.NewReader(seeBody))
	if err != nil {
		t.Fatalf("desktop/execute POST failed: %v", err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 when peekaboo disabled, got %d", resp.StatusCode)
	}

	// Enable controlEnabled + controlPeekabooEnabled via POST /api/config.
	cfgBody, _ := json.Marshal(map[string]any{"controlEnabled": true, "controlPeekabooEnabled": true})
	cfgResp, err := h.client.Post(h.baseURL+"/api/config", "application/json", bytes.NewReader(cfgBody))
	if err != nil || cfgResp.StatusCode != http.StatusOK {
		t.Fatalf("enable peekaboo failed: err=%v resp=%v", err, cfgResp)
	}
	cfgResp.Body.Close()

	// 2. Read-only desktop_see runs immediately (200 OK).
	seeResp, err := h.client.Post(h.baseURL+"/api/control/desktop/execute", "application/json", bytes.NewReader(seeBody))
	if err != nil {
		t.Fatalf("desktop_see POST failed: %v", err)
	}
	var seeRes control.DesktopExecutionResult
	_ = json.NewDecoder(seeResp.Body).Decode(&seeRes)
	seeResp.Body.Close()
	if seeResp.StatusCode != http.StatusOK || !seeRes.OK || !strings.Contains(seeRes.Output, "B1") {
		t.Fatalf("expected 200 ok with output, got status=%d res=%+v", seeResp.StatusCode, seeRes)
	}

	// 3. Write action desktop_click waits synchronously for floating approval card.
	sseCh, unsub := h.hub.Subscribe()
	defer unsub()

	type clickOutcome struct {
		status int
		res    control.DesktopExecutionResult
		err    error
	}
	doneCh := make(chan clickOutcome, 1)
	go func() {
		clickBody, _ := json.Marshal(map[string]any{"action": "desktop_click", "app": "Safari", "elementId": "B1"})
		r, e := h.client.Post(h.baseURL+"/api/control/desktop/execute", "application/json", bytes.NewReader(clickBody))
		if e != nil {
			doneCh <- clickOutcome{err: e}
			return
		}
		defer r.Body.Close()
		var out control.DesktopExecutionResult
		_ = json.NewDecoder(r.Body).Decode(&out)
		doneCh <- clickOutcome{status: r.StatusCode, res: out}
	}()

	// Wait for approval_request SSE and approve it.
	var reqID string
	deadline := time.After(2 * time.Second)
	for reqID == "" {
		select {
		case ev := <-sseCh:
			if ev.Type == "approval_request" {
				var apr struct {
					RequestID string `json:"requestId"`
				}
				_ = json.Unmarshal(ev.Data, &apr)
				reqID = apr.RequestID
			}
		case <-deadline:
			t.Fatalf("timed out waiting for desktop_click approval_request")
		}
	}
	if fakeDesk.count() != 1 {
		t.Fatalf("desktop_click must not execute before confirmation, got %d", fakeDesk.count())
	}

	aprBody, _ := json.Marshal(map[string]any{"decision": "allow"})
	aprResp, err := h.client.Post(h.baseURL+"/api/approval/"+reqID, "application/json", bytes.NewReader(aprBody))
	if err != nil || aprResp.StatusCode != http.StatusOK {
		t.Fatalf("approve desktop_click failed: err=%v resp=%v", err, aprResp)
	}
	aprResp.Body.Close()

	select {
	case out := <-doneCh:
		if out.err != nil || out.status != http.StatusOK || !out.res.OK || out.res.Decision != "confirmed" {
			t.Fatalf("expected confirmed 200 after approval, got %+v", out)
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for desktop_click HTTP response")
	}
	if fakeDesk.count() != 2 {
		t.Fatalf("expected 2 desktop executions after approval, got %d", fakeDesk.count())
	}

	// 4. Permissions check includes peekaboo item.
	pResp, err := h.client.Post(h.baseURL+"/api/control/permissions/check", "application/json", bytes.NewReader([]byte("{}")))
	if err != nil {
		t.Fatalf("permissions check failed: %v", err)
	}
	var pOut struct {
		OK     bool                     `json:"ok"`
		Report control.PermissionReport `json:"report"`
	}
	_ = json.NewDecoder(pResp.Body).Decode(&pOut)
	pResp.Body.Close()
	foundPK := false
	for _, it := range pOut.Report.Items {
		if it.Key == "peekaboo" {
			foundPK = true
		}
	}
	if !foundPK {
		t.Fatalf("expected peekaboo permission item in report, got %+v", pOut.Report.Items)
	}
}

func TestWeChatContactsCRUDAndSendAutoCorrection(t *testing.T) {
	fakeExec := &fakeControlExecutor{}
	h := newTestHarness(t, &stubCompanion{convID: "comp-wc-1"})
	h.srv.deps.ControlExec = fakeExec
	enBody, _ := json.Marshal(map[string]any{"controlEnabled": true})
	enResp, err := h.client.Post(h.baseURL+"/api/config", "application/json", bytes.NewReader(enBody))
	if err != nil || enResp.StatusCode != http.StatusOK {
		t.Fatalf("enable controlEnabled failed: err=%v resp=%v", err, enResp)
	}
	enResp.Body.Close()

	// 1. Batch import contacts including ambiguous pair 王涛 / 汪滔.
	impBody, _ := json.Marshal(map[string]any{
		"text": "中工-王卓阳 | 卓阳\n王涛\n汪滔\n文件传输助手",
	})
	impResp, err := h.client.Post(h.baseURL+"/api/control/contacts/import", "application/json", bytes.NewReader(impBody))
	if err != nil || impResp.StatusCode != http.StatusOK {
		t.Fatalf("import contacts failed: err=%v resp=%v", err, impResp)
	}
	var impOut struct {
		OK       bool                    `json:"ok"`
		Added    int                     `json:"added"`
		Contacts []control.WeChatContact `json:"contacts"`
	}
	_ = json.NewDecoder(impResp.Body).Decode(&impOut)
	impResp.Body.Close()
	if !impOut.OK || impOut.Added != 4 || len(impOut.Contacts) != 4 {
		t.Fatalf("unexpected import result: %+v", impOut)
	}

	// 2. Dry-run resolve confirms homophone correction.
	resBody, _ := json.Marshal(map[string]any{"recipient": "王卓扬"})
	resResp, err := h.client.Post(h.baseURL+"/api/control/contacts/resolve", "application/json", bytes.NewReader(resBody))
	if err != nil || resResp.StatusCode != http.StatusOK {
		t.Fatalf("resolve failed: err=%v resp=%v", err, resResp)
	}
	var resOut struct {
		OK         bool                      `json:"ok"`
		Resolution control.ContactResolution `json:"resolution"`
	}
	_ = json.NewDecoder(resResp.Body).Decode(&resOut)
	resResp.Body.Close()
	if !resOut.OK || !resOut.Resolution.Corrected || resOut.Resolution.Canonical != "中工-王卓阳" {
		t.Fatalf("expected homophone correction to 中工-王卓阳, got %+v", resOut)
	}

	// 3. send_message to homophone "王卓扬" auto-corrects to "中工-王卓阳" BEFORE confirmation card & execution.
	msgBody, _ := json.Marshal(map[string]any{
		"type":      "send_message",
		"app":       "微信",
		"recipient": "王卓扬",
		"message":   "下午同步一下进度",
	})
	msgResp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(msgBody))
	if err != nil || msgResp.StatusCode != http.StatusAccepted {
		t.Fatalf("send_message POST failed: err=%v resp=%v", err, msgResp)
	}
	var execRes control.ExecutionResult
	_ = json.NewDecoder(msgResp.Body).Decode(&execRes)
	msgResp.Body.Close()
	if execRes.Action.Recipient != "中工-王卓阳" || execRes.RecipientResolution == nil || !execRes.RecipientResolution.Corrected {
		t.Fatalf("expected auto-corrected recipient in ExecutionResult, got %+v", execRes)
	}
	if !strings.Contains(execRes.Message, "王卓扬") || !strings.Contains(execRes.Summary, "中工-王卓阳") {
		t.Fatalf("expected correction notice in summary/message, got %+v", execRes)
	}

	aprBody, _ := json.Marshal(map[string]any{"decision": "allow"})
	aprResp, err := h.client.Post(h.baseURL+"/api/approval/"+execRes.ApprovalRequestID, "application/json", bytes.NewReader(aprBody))
	if err != nil || aprResp.StatusCode != http.StatusOK {
		t.Fatalf("approve failed: err=%v resp=%v", err, aprResp)
	}
	aprResp.Body.Close()
	deadline := time.Now().Add(2 * time.Second)
	for fakeExec.count() < 1 && time.Now().Before(deadline) {
		time.Sleep(15 * time.Millisecond)
	}
	fakeExec.mu.Lock()
	gotRecip := ""
	if len(fakeExec.calls) == 1 {
		gotRecip = fakeExec.calls[0].Recipient
	}
	fakeExec.mu.Unlock()
	if gotRecip != "中工-王卓阳" {
		t.Fatalf("expected executor to receive corrected recipient 中工-王卓阳, got %q", gotRecip)
	}

	// 4. Ambiguous homophone "王滔" must NOT be rewritten blindly.
	ambBody, _ := json.Marshal(map[string]any{
		"type":      "send_message",
		"app":       "WeChat",
		"recipient": "王滔",
		"message":   "测试歧义提醒",
	})
	ambResp, err := h.client.Post(h.baseURL+"/api/control/execute", "application/json", bytes.NewReader(ambBody))
	if err != nil || ambResp.StatusCode != http.StatusAccepted {
		t.Fatalf("ambiguous send_message failed: err=%v resp=%v", err, ambResp)
	}
	var ambRes control.ExecutionResult
	_ = json.NewDecoder(ambResp.Body).Decode(&ambRes)
	ambResp.Body.Close()
	if ambRes.Action.Recipient != "王滔" || ambRes.RecipientResolution == nil || !ambRes.RecipientResolution.Ambiguous {
		t.Fatalf("expected ambiguous recipient preserved untouched, got %+v", ambRes)
	}
	denyBody, _ := json.Marshal(map[string]any{"decision": "deny"})
	denyResp, _ := h.client.Post(h.baseURL+"/api/approval/"+ambRes.ApprovalRequestID, "application/json", bytes.NewReader(denyBody))
	if denyResp != nil {
		denyResp.Body.Close()
	}

	// 5. Status reports contactCount, and DELETE removes contact cleanly.
	stResp, err := h.client.Get(h.baseURL + "/api/control/status")
	if err != nil || stResp.StatusCode != http.StatusOK {
		t.Fatalf("control/status failed: err=%v resp=%v", err, stResp)
	}
	var stOut struct {
		ContactCount int `json:"contactCount"`
	}
	_ = json.NewDecoder(stResp.Body).Decode(&stOut)
	stResp.Body.Close()
	if stOut.ContactCount != 4 {
		t.Fatalf("expected contactCount=4, got %d", stOut.ContactCount)
	}

	delReq, _ := http.NewRequest(http.MethodDelete, h.baseURL+"/api/control/contacts/"+impOut.Contacts[0].ID, nil)
	delResp, err := h.client.Do(delReq)
	if err != nil || delResp.StatusCode != http.StatusOK {
		t.Fatalf("delete contact failed: err=%v resp=%v", err, delResp)
	}
	delResp.Body.Close()
	if h.srv.deps.Contacts.Count() != 3 {
		t.Fatalf("expected 3 contacts after delete, got %d", h.srv.deps.Contacts.Count())
	}
}
