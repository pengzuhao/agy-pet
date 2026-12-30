package agents

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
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

func TestInstallAGYUsesOfficialSchemaAndTracksLSConnected(t *testing.T) {
	fakeHome := t.TempDir()
	fakeBin := filepath.Join(fakeHome, "bin", "agy-petd")

	res, err := Install(AgentAGY, fakeBin, fakeHome, fakeHome)
	if err != nil || !res.OK {
		t.Fatalf("Install(agy) failed: err=%v res=%+v", err, res)
	}

	// Verify official Antigravity hooks.json top-level "agy-pet" schema (not legacy Claude "hooks" wrapper).
	hooksBytes, err := os.ReadFile(filepath.Join(fakeHome, ".gemini", "config", "hooks.json"))
	if err != nil {
		t.Fatalf("read hooks.json: %v", err)
	}
	var hooksObj map[string]any
	if err := json.Unmarshal(hooksBytes, &hooksObj); err != nil {
		t.Fatalf("unmarshal hooks.json: %v", err)
	}
	if _, ok := hooksObj["agy-pet"]; !ok {
		t.Fatalf("expected top-level agy-pet key in hooks.json, got: %s", string(hooksBytes))
	}
	if _, hasLegacy := hooksObj["hooks"]; hasLegacy {
		t.Fatalf("unexpected legacy 'hooks' wrapper in Antigravity hooks.json: %s", string(hooksBytes))
	}

	// Verify official MCP config path ~/.gemini/config/mcp_config.json and /pet-connect skill.
	if _, err := os.Stat(filepath.Join(fakeHome, ".gemini", "config", "mcp_config.json")); err != nil {
		t.Fatalf("expected ~/.gemini/config/mcp_config.json to exist: %v", err)
	}
	if _, err := os.Stat(filepath.Join(fakeHome, ".gemini", "config", "skills", "pet-connect", "SKILL.md")); err != nil {
		t.Fatalf("expected /pet-connect SKILL.md to exist: %v", err)
	}

	// Verify DetectAll separates LSConnected from HookInstalled/MCPInstalled.
	stOff := DetectAll(fakeHome, false, nil)[0]
	if stOff.ID != AgentAGY || !stOff.HookInstalled || !stOff.MCPInstalled || stOff.LSConnected {
		t.Fatalf("expected HookInstalled=true MCPInstalled=true LSConnected=false, got %+v", stOff)
	}
	stOn := DetectAll(fakeHome, true, nil)[0]
	if !stOn.LSConnected {
		t.Fatalf("expected LSConnected=true when lsConnected=true, got %+v", stOn)
	}
}

func TestInstallAGYSkipsGlobalMCPWhenPluginInstalled(t *testing.T) {
	fakeHome := t.TempDir()
	fakeBin := filepath.Join(fakeHome, "bin", "agy-petd")

	pluginMCPPath := filepath.Join(fakeHome, ".gemini", "config", "plugins", "agy-pet", "mcp_config.json")
	if err := os.MkdirAll(filepath.Dir(pluginMCPPath), 0o755); err != nil {
		t.Fatalf("mkdir plugin dir: %v", err)
	}
	pluginMCP := `{"mcpServers":{"agy-pet":{"serverUrl":"http://127.0.0.1:17388/mcp"}}}`
	if err := os.WriteFile(pluginMCPPath, []byte(pluginMCP), 0o644); err != nil {
		t.Fatalf("write plugin mcp_config.json: %v", err)
	}

	// Case 1: pre-existing duplicate global agy-pet entry should be removed while keeping other MCP servers.
	globalMCPPath := filepath.Join(fakeHome, ".gemini", "config", "mcp_config.json")
	globalMCP := `{"mcpServers":{"agy-pet":{"url":"http://127.0.0.1:17388/mcp"},"other-mcp":{"url":"http://127.0.0.1:9999/mcp"}}}`
	if err := os.WriteFile(globalMCPPath, []byte(globalMCP), 0o644); err != nil {
		t.Fatalf("write global mcp_config.json: %v", err)
	}

	res, err := Install(AgentAGY, fakeBin, fakeHome, fakeHome)
	if err != nil || !res.OK {
		t.Fatalf("Install(agy) failed: err=%v res=%+v", err, res)
	}

	gotBytes, err := os.ReadFile(globalMCPPath)
	if err != nil {
		t.Fatalf("read global mcp_config.json: %v", err)
	}
	var gotObj map[string]any
	if err := json.Unmarshal(gotBytes, &gotObj); err != nil {
		t.Fatalf("unmarshal global mcp_config.json: %v", err)
	}
	servers, _ := gotObj["mcpServers"].(map[string]any)
	if _, exists := servers["agy-pet"]; exists {
		t.Fatalf("expected duplicate global agy-pet MCP entry to be removed, got: %s", string(gotBytes))
	}
	if _, exists := servers["other-mcp"]; !exists {
		t.Fatalf("expected unrelated other-mcp entry to be preserved, got: %s", string(gotBytes))
	}

	if _, err := os.Stat(filepath.Join(fakeHome, ".gemini", "config", "hooks.json")); err != nil {
		t.Fatalf("expected hooks.json to exist: %v", err)
	}
	if _, err := os.Stat(filepath.Join(fakeHome, ".gemini", "config", "skills", "pet-connect", "SKILL.md")); err != nil {
		t.Fatalf("expected /pet-connect SKILL.md to exist: %v", err)
	}
	st := DetectAll(fakeHome, false, nil)[0]
	if st.ID != AgentAGY || !st.HookInstalled || !st.MCPInstalled {
		t.Fatalf("expected HookInstalled=true MCPInstalled=true via plugin, got %+v", st)
	}

	// Case 2: fresh install with plugin present and no global mcp_config.json should not create one.
	freshHome := t.TempDir()
	freshPluginMCP := filepath.Join(freshHome, ".gemini", "config", "plugins", "agy-pet", "mcp_config.json")
	if err := os.MkdirAll(filepath.Dir(freshPluginMCP), 0o755); err != nil {
		t.Fatalf("mkdir fresh plugin dir: %v", err)
	}
	if err := os.WriteFile(freshPluginMCP, []byte(pluginMCP), 0o644); err != nil {
		t.Fatalf("write fresh plugin mcp_config.json: %v", err)
	}
	freshRes, err := Install(AgentAGY, fakeBin, freshHome, freshHome)
	if err != nil || !freshRes.OK {
		t.Fatalf("Install(agy) fresh failed: err=%v res=%+v", err, freshRes)
	}
	if _, err := os.Stat(filepath.Join(freshHome, ".gemini", "config", "mcp_config.json")); !os.IsNotExist(err) {
		t.Fatalf("expected global mcp_config.json not to be created when plugin is installed, err=%v", err)
	}
}

func TestBoundedBufferCapsOutputWithoutError(t *testing.T) {
	b := &boundedBuffer{max: 16}
	n, err := b.Write([]byte("0123456789abcdefXYZ"))
	if err != nil || n != 19 {
		t.Fatalf("expected (19, nil), got (%d, %v)", n, err)
	}
	n2, err := b.Write([]byte(strings.Repeat("Q", 100)))
	if err != nil || n2 != 100 {
		t.Fatalf("expected (100, nil), got (%d, %v)", n2, err)
	}
	if got := b.String(); got != "0123456789abcdef" {
		t.Fatalf("unexpected bounded output: %q", got)
	}
}
