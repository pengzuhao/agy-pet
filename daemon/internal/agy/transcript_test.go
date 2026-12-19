package agy

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestExtractLastAssistantSummary(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "transcript.jsonl")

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

	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}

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
	dir := t.TempDir()
	path := filepath.Join(dir, "transcript.jsonl")
	content := strings.Join([]string{
		`{"step_index":0,"type":"USER_INPUT","content":"查下端口"}`,
		`{"step_index":1,"type":"PLANNER_RESPONSE","response":"已确认 17388 端口正常监听。"}`,
	}, "\n")
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	got := ExtractLastAssistantSummary(path, 90)
	if got != "已确认 17388 端口正常监听。" {
		t.Fatalf("unexpected summary from response field: %q", got)
	}
}
