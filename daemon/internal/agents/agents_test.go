package agents

import (
	"os"
	"path/filepath"
	"testing"
)

func TestNormalizeHookPayloadAllAgents(t *testing.T) {
	// Claude Code PreToolUse
	ev := NormalizeHookPayload("claude", "PreToolUse", []byte(`{
		"session_id": "sess-123",
		"tool_name": "Bash",
		"tool_input": {"command": "rm -rf /tmp/foo"},
		"cwd": "/tmp"
	}`))
	if ev.AgentID != AgentClaude || ev.Event != "PreToolUse" || ev.Command != "rm -rf /tmp/foo" || ev.ConversationID != "claude:sess-123" {
		t.Fatalf("unexpected claude event: %+v", ev)
	}

	// Cursor beforeShellExecution
	cur := NormalizeHookPayload("cursor", "beforeShellExecution", []byte(`{
		"conversation_id": "cur-9",
		"command": "npm test",
		"workspace_roots": ["/repo"]
	}`))
	if cur.AgentID != AgentCursor || cur.Event != "PreToolUse" || cur.ToolName != "shell" || cur.Cwd != "/repo" {
		t.Fatalf("unexpected cursor event: %+v", cur)
	}

	// Codex notify JSON
	cdx := NormalizeHookPayload("gpt", "notify", []byte(`{
		"type": "agent-turn-complete",
		"thread-id": "th-7",
		"last-assistant-message": "All unit tests passed."
	}`))
	if cdx.AgentID != AgentCodex || cdx.Event != "Stop" || cdx.Summary != "All unit tests passed." {
		t.Fatalf("unexpected codex event: %+v", cdx)
	}

	// Approval dialects
	clResp := FormatApprovalResponse("claude", "allow", "ok")
	hso, ok := clResp["hookSpecificOutput"].(map[string]any)
	if !ok || hso["permissionDecision"] != "allow" {
		t.Fatalf("unexpected claude approval response: %+v", clResp)
	}
	curResp := FormatApprovalResponse("cursor", "deny", "blocked")
	if curResp["permission"] != "deny" {
		t.Fatalf("unexpected cursor approval response: %+v", curResp)
	}
	agyResp := FormatApprovalResponse("agy", "allow", "")
	if agyResp["decision"] != "allow" {
		t.Fatalf("unexpected agy approval response: %+v", agyResp)
	}
}

func TestInstallAndUninstallAllSixAgents(t *testing.T) {
	fakeHome := t.TempDir()
	fakeBin := filepath.Join(fakeHome, "bin", "agy-petd")

	for _, id := range []string{AgentAGY, AgentClaude, AgentCodex, AgentCursor, AgentWorkBuddy, AgentDSH} {
		res, err := Install(id, fakeBin, fakeHome, fakeHome)
		if err != nil || !res.OK {
			t.Fatalf("Install(%s) failed: err=%v res=%+v", id, err, res)
		}
		if len(res.ModifiedFiles) == 0 {
			t.Fatalf("Install(%s) expected modified files", id)
		}
		for _, f := range res.ModifiedFiles {
			if _, err := os.Stat(f); err != nil {
				t.Fatalf("Install(%s) missing file %s: %v", id, f, err)
			}
		}

		// Idempotent second install
		if _, err := Install(id, fakeBin, fakeHome, fakeHome); err != nil {
			t.Fatalf("second Install(%s) failed: %v", id, err)
		}

		// Verify DetectAll sees it connected
		statuses := DetectAll(fakeHome, false, nil)
		found := false
		for _, st := range statuses {
			if st.ID == id {
				found = true
				if !st.Connected {
					t.Fatalf("expected agent %s Connected=true after Install, got %+v", id, st)
				}
			}
		}
		if !found {
			t.Fatalf("agent %s missing from DetectAll", id)
		}

		// Uninstall cleanly
		ures, err := Uninstall(id, fakeHome)
		if err != nil || !ures.OK {
			t.Fatalf("Uninstall(%s) failed: err=%v res=%+v", id, err, ures)
		}
	}
}
