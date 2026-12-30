package agents

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

const agyPetMarker = "agy-pet"

// InstallResult describes what was configured for an agent.
type InstallResult struct {
	AgentID       string   `json:"agentId"`
	OK            bool     `json:"ok"`
	ModifiedFiles []string `json:"modifiedFiles"`
	Message       string   `json:"message"`
}

func backupFileIfExists(path string) error {
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	bak := path + ".agypet.bak"
	if _, err := os.Stat(bak); errors.Is(err, os.ErrNotExist) {
		_ = os.WriteFile(bak, raw, 0o600)
	}
	return nil
}

func readJSONObject(path string) (map[string]any, error) {
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) || len(strings.TrimSpace(string(raw))) == 0 {
		return map[string]any{}, nil
	}
	if err != nil {
		return nil, err
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return nil, fmt.Errorf("parse %s: %w", path, err)
	}
	if obj == nil {
		obj = map[string]any{}
	}
	return obj, nil
}

func writeJSONObjectAtomic(path string, obj map[string]any) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(obj, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	tmp := path + ".agypet.tmp"
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func quoteHookCommand(daemonBin, agentID, event string) string {
	escaped := strings.ReplaceAll(daemonBin, `"`, `\"`)
	return fmt.Sprintf(`"%s" hook --agent %s --event %s`, escaped, agentID, event)
}

func entryMentionsAgyPet(v any) bool {
	b, _ := json.Marshal(v)
	s := string(b)
	return strings.Contains(s, "agy-petd") || strings.Contains(s, "hook-bridge.sh") || strings.Contains(s, "agy-pet")
}

// Install configures hooks, MCP servers, and/or skills for the requested agent on macOS.
func Install(agentID, daemonBin, repoRoot, homeOverride string) (InstallResult, error) {
	canon := NormalizeAgentID(agentID)
	home := homeDirOrFallback(homeOverride)
	if strings.TrimSpace(daemonBin) == "" {
		if exe, err := os.Executable(); err == nil {
			daemonBin = exe
		} else {
			daemonBin = "agy-petd"
		}
	}

	switch canon {
	case AgentAGY:
		return installAGY(home, daemonBin)
	case AgentClaude:
		return installClaude(home, daemonBin)
	case AgentCodex:
		return installCodex(home, daemonBin)
	case AgentCursor:
		return installCursor(home, daemonBin)
	case AgentWorkBuddy:
		return installWorkBuddy(home, daemonBin)
	case AgentDSH:
		return installDSH(home, daemonBin)
	default:
		return InstallResult{}, fmt.Errorf("unsupported agent for auto-install: %q", agentID)
	}
}

// Uninstall cleanly removes AGY Pet hooks, MCP server entries, and skills for an agent without touching user entries.
func Uninstall(agentID, homeOverride string) (InstallResult, error) {
	canon := NormalizeAgentID(agentID)
	home := homeDirOrFallback(homeOverride)

	switch canon {
	case AgentAGY:
		return uninstallAGY(home)
	case AgentClaude:
		return uninstallClaude(home)
	case AgentCodex:
		return uninstallCodex(home)
	case AgentCursor:
		return uninstallCursor(home)
	case AgentWorkBuddy:
		return uninstallWorkBuddy(home)
	case AgentDSH:
		return uninstallDSH(home)
	default:
		return InstallResult{}, fmt.Errorf("unsupported agent for uninstall: %q", agentID)
	}
}

// --- 1. Antigravity (AGY) ---

func installAGY(home, daemonBin string) (InstallResult, error) {
	hooksPath := filepath.Join(home, ".gemini", "config", "hooks.json")
	if err := backupFileIfExists(hooksPath); err != nil {
		return InstallResult{}, err
	}
	root, err := readJSONObject(hooksPath)
	if err != nil {
		return InstallResult{}, err
	}
	// Clean any legacy Claude-style nested "hooks" entries previously written for agy-pet.
	if legacyHooks, ok := root["hooks"].(map[string]any); ok {
		for ev, rawList := range legacyHooks {
			if arr, ok := rawList.([]any); ok {
				kept := make([]any, 0, len(arr))
				for _, item := range arr {
					if !entryMentionsAgyPet(item) {
						kept = append(kept, item)
					}
				}
				if len(kept) == 0 {
					delete(legacyHooks, ev)
				} else {
					legacyHooks[ev] = kept
				}
			}
		}
		if len(legacyHooks) == 0 {
			delete(root, "hooks")
		} else {
			root["hooks"] = legacyHooks
		}
	}

	// Official Antigravity hooks.json schema: top-level named hook map ("agy-pet").
	root["agy-pet"] = map[string]any{
		"enabled": true,
		"SessionStart": []any{
			map[string]any{"type": "command", "command": quoteHookCommand(daemonBin, AgentAGY, "SessionStart"), "timeout": 2},
		},
		"PreInvocation": []any{
			map[string]any{"type": "command", "command": quoteHookCommand(daemonBin, AgentAGY, "PreInvocation"), "timeout": 2},
		},
		"PreToolUse": []any{
			map[string]any{
				"matcher": "*",
				"hooks": []any{
					map[string]any{"type": "command", "command": quoteHookCommand(daemonBin, AgentAGY, "PreToolUse"), "timeout": 35},
				},
			},
		},
		"PostToolUse": []any{
			map[string]any{
				"matcher": "*",
				"hooks": []any{
					map[string]any{"type": "command", "command": quoteHookCommand(daemonBin, AgentAGY, "PostToolUse"), "timeout": 2},
				},
			},
		},
		"PostInvocation": []any{
			map[string]any{"type": "command", "command": quoteHookCommand(daemonBin, AgentAGY, "PostInvocation"), "timeout": 2},
		},
		"Stop": []any{
			map[string]any{"type": "command", "command": quoteHookCommand(daemonBin, AgentAGY, "Stop"), "timeout": 2},
		},
	}
	if err := writeJSONObjectAtomic(hooksPath, root); err != nil {
		return InstallResult{}, err
	}

	mcpPath := filepath.Join(home, ".gemini", "config", "mcp_config.json")
	pluginMCPPath := filepath.Join(home, ".gemini", "config", "plugins", "agy-pet", "mcp_config.json")
	modifiedFiles := []string{hooksPath}
	message := "已配置 Antigravity Hooks、MCP Server 与 /pet-connect 侧边栏接通指令"
	if fileContainsMarker(pluginMCPPath, "agy-pet") {
		if removeMCPServerJSON(mcpPath) {
			modifiedFiles = append(modifiedFiles, mcpPath)
		}
		message = "已配置 Antigravity Hooks 与 /pet-connect 侧边栏接通指令（检测到插件版 MCP，已跳过全局重复注册）"
	} else {
		if err := upsertMCPServerURLJSON(mcpPath, "http://127.0.0.1:17388/mcp"); err != nil {
			return InstallResult{}, err
		}
		modifiedFiles = append(modifiedFiles, mcpPath)
	}

	skillPath := filepath.Join(home, ".gemini", "config", "skills", "pet-connect", "SKILL.md")
	if err := writeAGYConnectSkill(skillPath, daemonBin); err != nil {
		return InstallResult{}, err
	}
	modifiedFiles = append(modifiedFiles, skillPath)

	return InstallResult{
		AgentID:       AgentAGY,
		OK:            true,
		ModifiedFiles: modifiedFiles,
		Message:       message,
	}, nil
}

func uninstallAGY(home string) (InstallResult, error) {
	hooksPath := filepath.Join(home, ".gemini", "config", "hooks.json")
	var modified []string
	if root, err := readJSONObject(hooksPath); err == nil {
		changed := false
		if _, ok := root["agy-pet"]; ok {
			delete(root, "agy-pet")
			changed = true
		}
		if changed && writeJSONObjectAtomic(hooksPath, root) == nil {
			modified = append(modified, hooksPath)
		}
	}
	if cleanNestedHooksJSON(hooksPath, "hooks") {
		if len(modified) == 0 || modified[len(modified)-1] != hooksPath {
			modified = append(modified, hooksPath)
		}
	}
	mcpPath := filepath.Join(home, ".gemini", "config", "mcp_config.json")
	if removeMCPServerJSON(mcpPath) {
		modified = append(modified, mcpPath)
	}
	legacyMCPPath := filepath.Join(home, ".gemini", "antigravity", "mcp_config.json")
	if removeMCPServerJSON(legacyMCPPath) {
		modified = append(modified, legacyMCPPath)
	}
	skillDir := filepath.Join(home, ".gemini", "config", "skills", "pet-connect")
	if dirExists(skillDir) {
		_ = os.RemoveAll(skillDir)
		modified = append(modified, skillDir)
	}
	return InstallResult{AgentID: AgentAGY, OK: true, ModifiedFiles: modified, Message: "已移除 Antigravity 钩子、MCP 与 /pet-connect 技能"}, nil
}

func writeAGYConnectSkill(path, daemonBin string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	content := fmt.Sprintf(`---
name: pet-connect
description: >-
  Connect the running local AGY Pet desktop companion to the active Antigravity
  Desktop App sidebar (ConversationService LS). Use when the user invokes
  /pet-connect or says the pet is not connected to Antigravity / cannot create
  IDE conversations.
---

# Connect AGY Pet to Antigravity Sidebar

Antigravity only exposes `+"`ANTIGRAVITY_LS_ADDRESS`"+` and `+"`ANTIGRAVITY_CSRF_TOKEN`"+`
to shell commands executed by the Antigravity AI agent (not to normal shells or
the IDE bottom Terminal panel).

Run this single command via `+"`run_command`"+` to hot-sync the active Antigravity
Language Server context into the running local `+"`agy-petd`"+` daemon (in-memory only,
never printed or persisted):

`+"```bash\n\"%s\" connect-ls\n```"+`

If `+"`agy-petd`"+` is not running yet, start it with `+"`agy-pet start`"+` or `+"`./scripts/start.sh`"+`
inside this Antigravity chat, then confirm `+"`lsConnected: true`"+` and reply briefly to the user.
`, daemonBin)
	return os.WriteFile(path, []byte(content), 0o644)
}

// --- 2. Claude Code ---

func installClaude(home, daemonBin string) (InstallResult, error) {
	settingsPath := filepath.Join(home, ".claude", "settings.json")
	if err := backupFileIfExists(settingsPath); err != nil {
		return InstallResult{}, err
	}
	root, err := readJSONObject(settingsPath)
	if err != nil {
		return InstallResult{}, err
	}
	hooksMap, _ := root["hooks"].(map[string]any)
	if hooksMap == nil {
		hooksMap = map[string]any{}
	}
	events := []string{"UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "Notification"}
	for _, ev := range events {
		arr, _ := hooksMap[ev].([]any)
		filtered := make([]any, 0, len(arr)+1)
		for _, item := range arr {
			if !entryMentionsAgyPet(item) {
				filtered = append(filtered, item)
			}
		}
		entry := map[string]any{
			"hooks": []any{
				map[string]any{
					"type":    "command",
					"command": quoteHookCommand(daemonBin, AgentClaude, ev),
				},
			},
		}
		if ev == "PreToolUse" || ev == "PostToolUse" {
			entry["matcher"] = "*"
		}
		filtered = append(filtered, entry)
		hooksMap[ev] = filtered
	}
	root["hooks"] = hooksMap
	if err := writeJSONObjectAtomic(settingsPath, root); err != nil {
		return InstallResult{}, err
	}

	mcpPath := filepath.Join(home, ".claude.json")
	_ = upsertMCPServerJSON(mcpPath, daemonBin)

	return InstallResult{
		AgentID:       AgentClaude,
		OK:            true,
		ModifiedFiles: []string{settingsPath, mcpPath},
		Message:       "已配置 Claude Code Hooks (~/.claude/settings.json) 与 MCP (~/.claude.json)",
	}, nil
}

func uninstallClaude(home string) (InstallResult, error) {
	settingsPath := filepath.Join(home, ".claude", "settings.json")
	var modified []string
	if cleanNestedHooksJSON(settingsPath, "hooks") {
		modified = append(modified, settingsPath)
	}
	mcpPath := filepath.Join(home, ".claude.json")
	if removeMCPServerJSON(mcpPath) {
		modified = append(modified, mcpPath)
	}
	return InstallResult{AgentID: AgentClaude, OK: true, ModifiedFiles: modified, Message: "已移除 Claude Code 钩子与 MCP 配置"}, nil
}

// --- 3. OpenAI Codex / GPT ---

const (
	codexBeginMarker = "# >>> agy-pet managed block >>>"
	codexEndMarker   = "# <<< agy-pet managed block <<<"
)

func installCodex(home, daemonBin string) (InstallResult, error) {
	cfgPath := filepath.Join(home, ".codex", "config.toml")
	if err := os.MkdirAll(filepath.Dir(cfgPath), 0o755); err != nil {
		return InstallResult{}, err
	}
	if err := backupFileIfExists(cfgPath); err != nil {
		return InstallResult{}, err
	}
	raw, _ := os.ReadFile(cfgPath)
	cleaned := stripManagedTOMLBlock(string(raw))

	escapedBin := strings.ReplaceAll(daemonBin, `\`, `\\`)
	escapedBin = strings.ReplaceAll(escapedBin, `"`, `\"`)

	// Only add top-level `notify = [...]` if user does not already define a custom notify key
	var block strings.Builder
	block.WriteString("\n")
	block.WriteString(codexBeginMarker + "\n")
	if !hasTopLevelTOMLKey(cleaned, "notify") {
		block.WriteString(fmt.Sprintf("notify = [\"%s\", \"hook\", \"--agent\", \"codex\", \"--event\", \"Stop\"]\n", escapedBin))
	}
	block.WriteString("[mcp_servers.agy-pet]\n")
	block.WriteString(fmt.Sprintf("command = \"%s\"\n", escapedBin))
	block.WriteString("args = [\"--mcp\"]\n")
	block.WriteString(codexEndMarker + "\n")

	// Insert top-level notify BEFORE first [table] header if needed, or append MCP table at end.
	var finalContent string
	if !hasTopLevelTOMLKey(cleaned, "notify") {
		notifyLine := fmt.Sprintf("%s\nnotify = [\"%s\", \"hook\", \"--agent\", \"codex\", \"--event\", \"Stop\"]\n%s\n",
			"# agy-pet notify", escapedBin, "# /agy-pet notify")
		mcpBlock := fmt.Sprintf("\n%s\n[mcp_servers.agy-pet]\ncommand = \"%s\"\nargs = [\"--mcp\"]\n%s\n",
			codexBeginMarker, escapedBin, codexEndMarker)
		cleaned = stripCodexNotifyBlock(cleaned)
		finalContent = notifyLine + strings.TrimLeft(cleaned, "\n")
		if !strings.HasSuffix(finalContent, "\n") && finalContent != "" {
			finalContent += "\n"
		}
		finalContent += mcpBlock
	} else {
		finalContent = strings.TrimRight(cleaned, "\n") + "\n" +
			fmt.Sprintf("\n%s\n[mcp_servers.agy-pet]\ncommand = \"%s\"\nargs = [\"--mcp\"]\n%s\n",
				codexBeginMarker, escapedBin, codexEndMarker)
	}

	tmp := cfgPath + ".agypet.tmp"
	if err := os.WriteFile(tmp, []byte(finalContent), 0o644); err != nil {
		return InstallResult{}, err
	}
	if err := os.Rename(tmp, cfgPath); err != nil {
		return InstallResult{}, err
	}
	return InstallResult{
		AgentID:       AgentCodex,
		OK:            true,
		ModifiedFiles: []string{cfgPath},
		Message:       "已配置 Codex / GPT config.toml notify 回调与 [mcp_servers.agy-pet]",
	}, nil
}

func uninstallCodex(home string) (InstallResult, error) {
	cfgPath := filepath.Join(home, ".codex", "config.toml")
	raw, err := os.ReadFile(cfgPath)
	if err != nil {
		return InstallResult{AgentID: AgentCodex, OK: true, Message: "未检测到 Codex 配置"}, nil
	}
	next := stripCodexNotifyBlock(stripManagedTOMLBlock(string(raw)))
	if next == string(raw) {
		return InstallResult{AgentID: AgentCodex, OK: true, Message: "Codex 配置中无 AGY Pet 条目"}, nil
	}
	tmp := cfgPath + ".agypet.tmp"
	if err := os.WriteFile(tmp, []byte(next), 0o644); err != nil {
		return InstallResult{}, err
	}
	if err := os.Rename(tmp, cfgPath); err != nil {
		return InstallResult{}, err
	}
	return InstallResult{AgentID: AgentCodex, OK: true, ModifiedFiles: []string{cfgPath}, Message: "已移除 Codex config.toml 中的 AGY Pet 配置"}, nil
}

func hasTopLevelTOMLKey(content, key string) bool {
	for _, line := range strings.Split(content, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		if strings.HasPrefix(trimmed, "[") {
			return false
		}
		if strings.HasPrefix(trimmed, key) {
			rest := strings.TrimSpace(strings.TrimPrefix(trimmed, key))
			if strings.HasPrefix(rest, "=") {
				return true
			}
		}
	}
	return false
}

func stripManagedTOMLBlock(content string) string {
	start := strings.Index(content, codexBeginMarker)
	if start < 0 {
		return content
	}
	end := strings.Index(content[start:], codexEndMarker)
	if end < 0 {
		return content
	}
	after := start + end + len(codexEndMarker)
	if after < len(content) && content[after] == '\n' {
		after++
	}
	return strings.TrimRight(content[:start], "\n") + "\n" + strings.TrimLeft(content[after:], "\n")
}

func stripCodexNotifyBlock(content string) string {
	const sMark = "# agy-pet notify"
	const eMark = "# /agy-pet notify"
	start := strings.Index(content, sMark)
	if start < 0 {
		return content
	}
	end := strings.Index(content[start:], eMark)
	if end < 0 {
		return content
	}
	after := start + end + len(eMark)
	if after < len(content) && content[after] == '\n' {
		after++
	}
	return content[:start] + content[after:]
}

// --- 4. Cursor ---

func installCursor(home, daemonBin string) (InstallResult, error) {
	hooksPath := filepath.Join(home, ".cursor", "hooks.json")
	if err := backupFileIfExists(hooksPath); err != nil {
		return InstallResult{}, err
	}
	root, err := readJSONObject(hooksPath)
	if err != nil {
		return InstallResult{}, err
	}
	if _, ok := root["version"]; !ok {
		root["version"] = 1
	}
	hooksMap, _ := root["hooks"].(map[string]any)
	if hooksMap == nil {
		hooksMap = map[string]any{}
	}
	cursorEvents := map[string]string{
		"beforeSubmitPrompt":   "UserPromptSubmit",
		"beforeShellExecution": "PreToolUse",
		"preToolUse":           "PreToolUse",
		"afterFileEdit":        "PostToolUse",
		"stop":                 "Stop",
	}
	for cursorEv, canonEv := range cursorEvents {
		arr, _ := hooksMap[cursorEv].([]any)
		filtered := make([]any, 0, len(arr)+1)
		for _, item := range arr {
			if !entryMentionsAgyPet(item) {
				filtered = append(filtered, item)
			}
		}
		filtered = append(filtered, map[string]any{
			"command": quoteHookCommand(daemonBin, AgentCursor, canonEv),
		})
		hooksMap[cursorEv] = filtered
	}
	root["hooks"] = hooksMap
	if err := writeJSONObjectAtomic(hooksPath, root); err != nil {
		return InstallResult{}, err
	}

	mcpPath := filepath.Join(home, ".cursor", "mcp.json")
	_ = upsertMCPServerJSON(mcpPath, daemonBin)

	return InstallResult{
		AgentID:       AgentCursor,
		OK:            true,
		ModifiedFiles: []string{hooksPath, mcpPath},
		Message:       "已配置 Cursor hooks.json 与 mcp.json",
	}, nil
}

func uninstallCursor(home string) (InstallResult, error) {
	hooksPath := filepath.Join(home, ".cursor", "hooks.json")
	var modified []string
	if cleanNestedHooksJSON(hooksPath, "hooks") {
		modified = append(modified, hooksPath)
	}
	mcpPath := filepath.Join(home, ".cursor", "mcp.json")
	if removeMCPServerJSON(mcpPath) {
		modified = append(modified, mcpPath)
	}
	return InstallResult{AgentID: AgentCursor, OK: true, ModifiedFiles: modified, Message: "已移除 Cursor 钩子与 MCP 配置"}, nil
}

// --- 5. WorkBuddy ---

func installWorkBuddy(home, daemonBin string) (InstallResult, error) {
	mcpPath := filepath.Join(home, ".workbuddy", "mcp.json")
	if err := upsertMCPServerJSON(mcpPath, daemonBin); err != nil {
		return InstallResult{}, err
	}
	skillPath := filepath.Join(home, ".workbuddy", "skills", "agy-pet", "SKILL.md")
	if err := writeUniversalAgentSkill(skillPath, "WorkBuddy", AgentWorkBuddy, daemonBin); err != nil {
		return InstallResult{}, err
	}
	return InstallResult{
		AgentID:       AgentWorkBuddy,
		OK:            true,
		ModifiedFiles: []string{mcpPath, skillPath},
		Message:       "已配置 WorkBuddy MCP (~/.workbuddy/mcp.json) 与 AGY Pet 联动技能",
	}, nil
}

func uninstallWorkBuddy(home string) (InstallResult, error) {
	mcpPath := filepath.Join(home, ".workbuddy", "mcp.json")
	var modified []string
	if removeMCPServerJSON(mcpPath) {
		modified = append(modified, mcpPath)
	}
	skillDir := filepath.Join(home, ".workbuddy", "skills", "agy-pet")
	if dirExists(skillDir) {
		_ = os.RemoveAll(skillDir)
		modified = append(modified, skillDir)
	}
	return InstallResult{AgentID: AgentWorkBuddy, OK: true, ModifiedFiles: modified, Message: "已移除 WorkBuddy MCP 与联动技能"}, nil
}

// --- 6. DSH ---

func installDSH(home, daemonBin string) (InstallResult, error) {
	skillPath := filepath.Join(home, ".dsh", "skills", "agy-pet", "SKILL.md")
	if err := writeUniversalAgentSkill(skillPath, "DSH", AgentDSH, daemonBin); err != nil {
		return InstallResult{}, err
	}
	return InstallResult{
		AgentID:       AgentDSH,
		OK:            true,
		ModifiedFiles: []string{skillPath},
		Message:       "已安装 DSH AGY Pet 联动技能 (~/.dsh/skills/agy-pet/SKILL.md)",
	}, nil
}

func uninstallDSH(home string) (InstallResult, error) {
	skillDir := filepath.Join(home, ".dsh", "skills", "agy-pet")
	var modified []string
	if dirExists(skillDir) {
		_ = os.RemoveAll(skillDir)
		modified = append(modified, skillDir)
	}
	return InstallResult{AgentID: AgentDSH, OK: true, ModifiedFiles: modified, Message: "已移除 DSH AGY Pet 联动技能"}, nil
}

// --- Shared JSON MCP / Skill Helpers ---

func upsertMCPServerURLJSON(path, mcpURL string) error {
	if err := backupFileIfExists(path); err != nil {
		return err
	}
	root, err := readJSONObject(path)
	if err != nil {
		return err
	}
	servers, _ := root["mcpServers"].(map[string]any)
	if servers == nil {
		servers = map[string]any{}
	}
	servers["agy-pet"] = map[string]any{
		"url": mcpURL,
	}
	root["mcpServers"] = servers
	return writeJSONObjectAtomic(path, root)
}

func upsertMCPServerJSON(path, daemonBin string) error {
	if err := backupFileIfExists(path); err != nil {
		return err
	}
	root, err := readJSONObject(path)
	if err != nil {
		return err
	}
	servers, _ := root["mcpServers"].(map[string]any)
	if servers == nil {
		servers = map[string]any{}
	}
	servers["agy-pet"] = map[string]any{
		"command": daemonBin,
		"args":    []string{"--mcp"},
	}
	root["mcpServers"] = servers
	return writeJSONObjectAtomic(path, root)
}

func removeMCPServerJSON(path string) bool {
	root, err := readJSONObject(path)
	if err != nil {
		return false
	}
	servers, _ := root["mcpServers"].(map[string]any)
	if servers == nil {
		return false
	}
	if _, ok := servers["agy-pet"]; !ok {
		return false
	}
	delete(servers, "agy-pet")
	root["mcpServers"] = servers
	return writeJSONObjectAtomic(path, root) == nil
}

func cleanNestedHooksJSON(path, field string) bool {
	root, err := readJSONObject(path)
	if err != nil {
		return false
	}
	hooksMap, _ := root[field].(map[string]any)
	if hooksMap == nil {
		return false
	}
	changed := false
	for ev, rawList := range hooksMap {
		arr, ok := rawList.([]any)
		if !ok {
			continue
		}
		kept := make([]any, 0, len(arr))
		for _, item := range arr {
			if entryMentionsAgyPet(item) {
				changed = true
				continue
			}
			kept = append(kept, item)
		}
		if len(kept) == 0 {
			delete(hooksMap, ev)
		} else {
			hooksMap[ev] = kept
		}
	}
	if !changed {
		return false
	}
	root[field] = hooksMap
	return writeJSONObjectAtomic(path, root) == nil
}

func writeUniversalAgentSkill(path, displayName, agentID, daemonBin string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	content := fmt.Sprintf(`---
name: agy-pet
description: Connect %s to the local AGY Pet desktop companion via MCP tools or local hook CLI / HTTP webhook.
---

# AGY Pet Companion Bridge for %s

AGY Pet runs locally at `+"`http://127.0.0.1:17388`"+` (100%% offline, macOS native).

## Available Interactions
1. **MCP Tools** (if MCP server `+"`agy-pet`"+` is connected):
   - `+"`pet_status`"+`, `+"`pet_switch_character`"+`, `+"`pet_play_motion`"+`, `+"`pet_set_idle_mode`"+`, `+"`pet_speak`"+`, `+"`pet_app_state`"+`
2. **Real-Time Task State Sync (CLI or HTTP Webhook)**:
   - Start thinking: `+"`\"%s\" hook --agent %s --event UserPromptSubmit`"+`
   - Tool execution: `+"`\"%s\" hook --agent %s --event PostToolUse`"+`
   - Task finished:  `+"`\"%s\" hook --agent %s --event Stop`"+`
   - Or direct HTTP:
     `+"`POST http://127.0.0.1:17388/api/agents/%s/event`"+` with JSON:
     `+"`{\"status\":\"thinking|working|done|error\",\"summary\":\"简短任务汇报\",\"conversationId\":\"session-1\"}`"+`
`, displayName, displayName, daemonBin, agentID, daemonBin, agentID, daemonBin, agentID, agentID)
	return os.WriteFile(path, []byte(content), 0o644)
}
