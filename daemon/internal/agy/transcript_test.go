package agy

import (
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func createTestGeminiTranscript(t *testing.T, content string) string {
	t.Helper()
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	dir := filepath.Join(home, ".gemini", "antigravity", "brain", "conv-test", ".system_generated", "logs")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "transcript.jsonl")
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestExtractLastAssistantSummary(t *testing.T) {
	reply := "### 已完成\n\n已经把 [voices.json](file:///tmp/voices.json) 改成软萌猫娘，并重启了服务！\n```bash\ncurl http://127.0.0.1:17389/health\n```\n全部验收通过。"
	line3, err := json.Marshal(map[string]any{
		"step_index": 2,
		"type":       "PLANNER_RESPONSE",
		"content":    reply,
	})
	if err != nil {
		t.Fatal(err)
	}
	content := strings.Join([]string{
		`{"step_index":0,"type":"USER_INPUT","content":"帮我改音色"}`,
		`{"step_index":1,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"read_file"}]}`,
		string(line3),
	}, "\n")
	path := createTestGeminiTranscript(t, content)

	got := ExtractLastAssistantSummary(path, 90)
	if got == "" {
		t.Fatal("expected non-empty summary")
	}
	if strings.Contains(got, "```") || strings.Contains(got, "file:///") || strings.Contains(got, "###") {
		t.Fatalf("expected markdown stripped, got: %q", got)
	}
	if !strings.Contains(got, "软萌猫娘") {
		t.Fatalf("expected core reply content, got: %q", got)
	}
}

func TestCleanForSpeechTruncatesCleanly(t *testing.T) {
	raw := "第一句完成了所有单元测试。第二句这里有很多很长很长很长很长很长很长很长很长很长很长很长的细节内容。"
	got := CleanForSpeech(raw, 20)
	if !strings.HasPrefix(got, "第一句完成了所有单元测试。") {
		t.Fatalf("expected sentence-boundary trim, got: %q", got)
	}
}

func TestCleanForSpeechPreservesLeadingNumbers(t *testing.T) {
	raw := "### 1. 服务状态\n17388 端口已恢复，返回 200 OK。"
	got := CleanForSpeech(raw, 90)
	if !strings.Contains(got, "17388 端口已恢复") || !strings.Contains(got, "200 OK") {
		t.Fatalf("leading numbers were stripped unexpectedly: %q", got)
	}
	if strings.Contains(got, "###") || strings.HasPrefix(got, "1.") {
		t.Fatalf("markdown prefix should be stripped: %q", got)
	}
}

func TestExtractLastAssistantSummaryResponseField(t *testing.T) {
	content := strings.Join([]string{
		`{"step_index":0,"type":"USER_INPUT","content":"查下端口"}`,
		`{"step_index":1,"type":"PLANNER_RESPONSE","response":"已确认 17388 端口正常监听。"}`,
	}, "\n")
	path := createTestGeminiTranscript(t, content)
	got := ExtractLastAssistantSummary(path, 90)
	if got != "已确认 17388 端口正常监听。" {
		t.Fatalf("unexpected summary from response field: %q", got)
	}
}

func TestValidateTranscriptPathRejectsOutOfScopeSymlinkAndFIFO(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	geminiDir := filepath.Join(home, ".gemini", "antigravity", "brain", "c1")
	if err := os.MkdirAll(geminiDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// 1) File outside ~/.gemini must be rejected.
	outside := filepath.Join(home, "secret.jsonl")
	secretContent := `{"step_index":1,"type":"PLANNER_RESPONSE","response":"SECRET_LEAK"}`
	if err := os.WriteFile(outside, []byte(secretContent), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateTranscriptPath(outside); err == nil {
		t.Fatal("expected file outside ~/.gemini to be rejected")
	}
	if got := ExtractLastAssistantSummary(outside, 90); got != "" {
		t.Fatalf("expected empty summary for out-of-scope file, got %q", got)
	}

	// 2) Traversal out of ~/.gemini must be rejected.
	traversal := filepath.Join(geminiDir, "..", "..", "..", "..", "secret.jsonl")
	if _, err := ValidateTranscriptPath(traversal); err == nil {
		t.Fatal("expected traversal path to be rejected")
	}

	// 3) Symlink inside ~/.gemini pointing outside must be rejected.
	linkPath := filepath.Join(geminiDir, "link.jsonl")
	if err := os.Symlink(outside, linkPath); err != nil {
		if runtime.GOOS != "windows" {
			t.Fatal(err)
		}
	} else {
		if _, err := ValidateTranscriptPath(linkPath); err == nil {
			t.Fatal("expected symlink escaping ~/.gemini to be rejected")
		}
		if got := ExtractLastAssistantSummary(linkPath, 90); got != "" {
			t.Fatalf("expected empty summary for escaping symlink, got %q", got)
		}
	}

	// 4) Directory inside ~/.gemini must be rejected.
	if _, err := ValidateTranscriptPath(geminiDir); err == nil {
		t.Fatal("expected directory to be rejected")
	}
}

func TestInspectTranscriptExplicitApprovalAvoidsRunningCommandFalsePositives(t *testing.T) {
	// A run_command with BypassSandbox:true has HasPendingToolCall=true (caught when LS is IDLE)
	// but ExplicitApprovalTool=false (must NOT false-positive while LS is RUN_STATE_RUNNING).
	p1 := createTestGeminiTranscript(t, `{"step_index":1,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"run_command","args":{"CommandLine":"git push origin main","BypassSandbox":true}}]}`)
	st1 := InspectTranscriptFile(p1)
	if !st1.HasPendingToolCall || st1.ExplicitApprovalTool {
		t.Fatalf("expected HasPendingToolCall=true ExplicitApprovalTool=false for BypassSandbox run_command, got %+v", st1)
	}

	// ask_question unconditionally awaits user input even under RUN_STATE_RUNNING.
	p2 := createTestGeminiTranscript(t, `{"step_index":2,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"ask_question","args":{"questions":[]}}]}`)
	st2 := InspectTranscriptFile(p2)
	if !st2.HasPendingToolCall || !st2.ExplicitApprovalTool {
		t.Fatalf("expected HasPendingToolCall=true ExplicitApprovalTool=true for ask_question, got %+v", st2)
	}
}

func TestInspectTranscriptPassiveWaitAndGenericStep(t *testing.T) {
	// 1) PLANNER_RESPONSE with solely swarm_wait sets IsPassiveWait=true and HasPendingToolCall=false.
	pWait := createTestGeminiTranscript(t, `{"step_index":10,"type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"swarm_wait","args":{"since":4}}]}`)
	stWait := InspectTranscriptFile(pWait)
	if !stWait.Found || !stWait.IsPassiveWait || stWait.HasPendingToolCall || stWait.ExplicitApprovalTool || stWait.IsTerminal {
		t.Fatalf("expected IsPassiveWait=true and no pending approval for swarm_wait, got %+v", stWait)
	}
	if stWait.LastStepType != "PLANNER_RESPONSE" || stWait.LastStepStatus != "DONE" {
		t.Fatalf("expected LastStepType=PLANNER_RESPONSE LastStepStatus=DONE, got %+v", stWait)
	}

	// 2) PLANNER_RESPONSE with both swarm_wait and an actionable tool is NOT passive wait.
	pMixed := createTestGeminiTranscript(t, `{"step_index":11,"type":"PLANNER_RESPONSE","tool_calls":[{"name":"post_message","args":{"text":"hi"}},{"name":"swarm_wait","args":{"since":4}}]}`)
	stMixed := InspectTranscriptFile(pMixed)
	if stMixed.IsPassiveWait || !stMixed.HasPendingToolCall || stMixed.ToolName != "post_message" {
		t.Fatalf("expected IsPassiveWait=false HasPendingToolCall=true for mixed tool_calls, got %+v", stMixed)
	}

	// 3) Mid-turn GENERIC step with status DONE must NOT be falsely marked IsTerminal, while exposing LastStepType/LastStepStatus.
	pGen := createTestGeminiTranscript(t, `{"step_index":12,"type":"GENERIC","status":"DONE"}`)
	stGen := InspectTranscriptFile(pGen)
	if !stGen.Found || stGen.IsTerminal || stGen.HasPendingToolCall || stGen.IsPassiveWait {
		t.Fatalf("expected GENERIC/DONE not marked terminal/pending/passive, got %+v", stGen)
	}
	if stGen.LastStepType != "GENERIC" || stGen.LastStepStatus != "DONE" {
		t.Fatalf("expected LastStepType=GENERIC LastStepStatus=DONE, got %+v", stGen)
	}

	// 4) PLANNER_RESPONSE without tool_calls: DONE is terminal, RUNNING is not.
	pDone := createTestGeminiTranscript(t, `{"step_index":13,"type":"PLANNER_RESPONSE","status":"DONE","content":"All finished."}`)
	stDone := InspectTranscriptFile(pDone)
	if !stDone.IsTerminal || stDone.LastStepType != "PLANNER_RESPONSE" || stDone.LastStepStatus != "DONE" {
		t.Fatalf("expected PLANNER_RESPONSE/DONE without tool_calls to be terminal, got %+v", stDone)
	}

	pRunning := createTestGeminiTranscript(t, `{"step_index":14,"type":"PLANNER_RESPONSE","status":"RUNNING","content":"Still streaming..."}`)
	stRunning := InspectTranscriptFile(pRunning)
	if stRunning.IsTerminal || stRunning.LastStepType != "PLANNER_RESPONSE" || stRunning.LastStepStatus != "RUNNING" {
		t.Fatalf("expected PLANNER_RESPONSE/RUNNING without tool_calls not terminal, got %+v", stRunning)
	}

	// 5) CANCELED step preserves LastStepType/LastStepStatus.
	pCancel := createTestGeminiTranscript(t, `{"step_index":15,"type":"GENERIC","status":"CANCELED"}`)
	stCancel := InspectTranscriptFile(pCancel)
	if !stCancel.IsTerminal || !stCancel.IsCanceled || stCancel.LastStepType != "GENERIC" || stCancel.LastStepStatus != "CANCELED" {
		t.Fatalf("expected CANCELED terminal state with step metadata, got %+v", stCancel)
	}
}

func TestExtractLastAssistantTextPreservesHeadTailAndStripsNoise(t *testing.T) {
	middle := strings.Repeat("中间详细日志与分析内容。", 80)
	reply := "### 修改总结\n开头说明：已完成语音汇报逻辑重构。\n```go\nfmt.Println(\"noisy\")\n```\n查看 [server.go](file:///tmp/server.go) 和 https://example.com\n| col | val |\n|---|---|\n" + middle + "\n最终结论：所有单测已通过，可以直接使用。"
	line, err := json.Marshal(map[string]any{
		"step_index": 3,
		"type":       "PLANNER_RESPONSE",
		"content":    reply,
	})
	if err != nil {
		t.Fatal(err)
	}
	path := createTestGeminiTranscript(t, string(line))

	got := ExtractLastAssistantText(path, 220)
	if !strings.Contains(got, "已完成语音汇报逻辑重构") {
		t.Fatalf("expected head preserved, got: %q", got)
	}
	if !strings.Contains(got, "最终结论：所有单测已通过") {
		t.Fatalf("expected tail preserved, got: %q", got)
	}
	if strings.Contains(got, "fmt.Println") || strings.Contains(got, "file:///") || strings.Contains(got, "https://example.com") || strings.Contains(got, "|---|") {
		t.Fatalf("expected noise stripped, got: %q", got)
	}
	if !strings.Contains(got, "[代码块]") || !strings.Contains(got, "server.go") {
		t.Fatalf("expected code fence placeholder and link text preserved, got: %q", got)
	}
}
