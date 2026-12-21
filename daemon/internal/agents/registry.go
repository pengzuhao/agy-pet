package agents

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

// AgentID identifies a supported AI coding / desktop agent.
const (
	AgentAGY       = "agy"
	AgentClaude    = "claude"
	AgentCodex     = "codex"
	AgentCursor    = "cursor"
	AgentWorkBuddy = "workbuddy"
	AgentDSH       = "dsh"
	AgentGeneric   = "generic"
)

// AgentSpec describes static metadata and capabilities for a supported agent.
type AgentSpec struct {
	ID           string   `json:"id"`
	Name         string   `json:"name"`
	Vendor       string   `json:"vendor"`
	Emoji        string   `json:"emoji"`
	Description  string   `json:"description"`
	Capabilities []string `json:"capabilities"` // hooks | mcp | dispatch | approval | skill | webhook
	HookConfig   string   `json:"hookConfig,omitempty"`
	MCPConfig    string   `json:"mcpConfig,omitempty"`
	CLIHint      string   `json:"cliHint,omitempty"`
}

// AgentStatus combines static spec with live local detection and integration state.
type AgentStatus struct {
	AgentSpec
	Detected      bool   `json:"detected"`
	CLIAvailable  bool   `json:"cliAvailable"`
	CLIPath       string `json:"cliPath,omitempty"`
	HookInstalled bool   `json:"hookInstalled"`
	MCPInstalled  bool   `json:"mcpInstalled"`
	Connected     bool   `json:"connected"` // true if hook or MCP or LS is active
	LSConnected   bool   `json:"lsConnected,omitempty"`
	ActiveTasks   int    `json:"activeTasks"`
	Platform      string `json:"platform"`
}

var catalog = []AgentSpec{
	{
		ID:           AgentAGY,
		Name:         "Antigravity (AGY)",
		Vendor:       "Google",
		Emoji:        "✦",
		Description:  "原生侧边栏 LS 直连 + Hooks + MCP + 额度查询",
		Capabilities: []string{"hooks", "mcp", "dispatch", "approval"},
		HookConfig:   "~/.gemini/config/hooks.json",
		MCPConfig:    "~/.gemini/config/mcp_config.json",
		CLIHint:      "agy",
	},
	{
		ID:           AgentClaude,
		Name:         "Claude Code",
		Vendor:       "Anthropic",
		Emoji:        "📖",
		Description:  "支持 ~/.claude/settings.json 生命周期 Hook、审批弹窗、MCP 与 claude -p 语音派活",
		Capabilities: []string{"hooks", "mcp", "dispatch", "approval"},
		HookConfig:   "~/.claude/settings.json",
		MCPConfig:    "~/.claude.json",
		CLIHint:      "claude",
	},
	{
		ID:           AgentCodex,
		Name:         "Codex / GPT",
		Vendor:       "OpenAI",
		Emoji:        "🐉",
		Description:  "支持 ~/.codex/config.toml notify 回调、MCP Server 与 codex exec 语音派活",
		Capabilities: []string{"hooks", "mcp", "dispatch"},
		HookConfig:   "~/.codex/config.toml",
		MCPConfig:    "~/.codex/config.toml",
		CLIHint:      "codex",
	},
	{
		ID:           AgentCursor,
		Name:         "Cursor",
		Vendor:       "Anysphere",
		Emoji:        "⚡",
		Description:  "支持 ~/.cursor/hooks.json 生命周期钩子、高危命令审批、MCP 与 agent CLI 派活",
		Capabilities: []string{"hooks", "mcp", "dispatch", "approval"},
		HookConfig:   "~/.cursor/hooks.json",
		MCPConfig:    "~/.cursor/mcp.json",
		CLIHint:      "cursor",
	},
	{
		ID:           AgentWorkBuddy,
		Name:         "WorkBuddy",
		Vendor:       "WorkBuddy",
		Emoji:        "🤝",
		Description:  "支持 ~/.workbuddy/mcp.json MCP 面板直连、Skill 联动与任务状态 Webhook",
		Capabilities: []string{"mcp", "skill", "webhook"},
		MCPConfig:    "~/.workbuddy/mcp.json",
		CLIHint:      "workbuddy",
	},
	{
		ID:           AgentDSH,
		Name:         "DSH",
		Vendor:       "DSH",
		Emoji:        "🧭",
		Description:  "支持 ~/.dsh/skills 联动、通用 MCP 与 agy-petd hook / Webhook 实时状态同步",
		Capabilities: []string{"skill", "mcp", "webhook"},
		MCPConfig:    "~/.dsh/skills/agy-pet/SKILL.md",
		CLIHint:      "dsh",
	},
	{
		ID:           AgentGeneric,
		Name:         "通用 MCP / Webhook Agent",
		Vendor:       "Universal",
		Emoji:        "🔌",
		Description:  "兼容 Windsurf / Cline / OpenClaw / Kiro / 自定义脚本（标准 MCP stdio + HTTP Hook API）",
		Capabilities: []string{"mcp", "webhook", "hooks"},
	},
}

// AllSpecs returns a copy of all supported agent specifications.
func AllSpecs() []AgentSpec {
	out := make([]AgentSpec, len(catalog))
	copy(out, catalog)
	return out
}

// GetSpec looks up an agent spec by normalized ID.
func GetSpec(id string) (AgentSpec, bool) {
	norm := NormalizeAgentID(id)
	for _, s := range catalog {
		if s.ID == norm {
			return s, true
		}
	}
	return AgentSpec{}, false
}

// NormalizeAgentID maps common aliases (e.g. "gpt" -> "codex", "antigravity" -> "agy") to canonical IDs.
func NormalizeAgentID(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "auto":
		return "auto"
	case "agy", "antigravity", "gemini":
		return AgentAGY
	case "claude", "claude-code", "claudecode", "anthropic":
		return AgentClaude
	case "codex", "gpt", "chatgpt", "openai", "openai-codex":
		return AgentCodex
	case "cursor", "cursor-ide", "cursor-agent":
		return AgentCursor
	case "workbuddy", "wb":
		return AgentWorkBuddy
	case "dsh":
		return AgentDSH
	default:
		return AgentGeneric
	}
}

// DisplayName returns a concise human-readable label for an agent ID.
func DisplayName(id string) string {
	if spec, ok := GetSpec(id); ok {
		return spec.Name
	}
	if s := strings.TrimSpace(id); s != "" {
		return s
	}
	return "AI Agent"
}

// ValidPreferredAgent reports whether raw is a valid preferredAgent config value.
func ValidPreferredAgent(raw string) bool {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "auto", AgentAGY, AgentClaude, AgentCodex, AgentCursor, AgentWorkBuddy, AgentDSH, AgentGeneric:
		return true
	default:
		return false
	}
}

func homeDirOrFallback(overrideHome string) string {
	if strings.TrimSpace(overrideHome) != "" {
		return filepath.Clean(overrideHome)
	}
	h, _ := os.UserHomeDir()
	return h
}

func dirExists(p string) bool {
	info, err := os.Stat(p)
	return err == nil && info.IsDir()
}

func fileContainsMarker(p, marker string) bool {
	raw, err := os.ReadFile(p)
	if err != nil {
		return false
	}
	return strings.Contains(string(raw), marker)
}

func lookPathAny(names ...string) string {
	for _, n := range names {
		if p, err := exec.LookPath(n); err == nil && p != "" {
			return p
		}
	}
	return ""
}

// DetectAll inspects the local machine (macOS / Windows / Linux) for every supported agent.
func DetectAll(homeOverride string, lsConnected bool, activeByAgent map[string]int) []AgentStatus {
	home := homeDirOrFallback(homeOverride)
	out := make([]AgentStatus, 0, len(catalog))

	for _, spec := range catalog {
		st := AgentStatus{
			AgentSpec:   spec,
			ActiveTasks: activeByAgent[spec.ID],
			Platform:    runtime.GOOS,
		}
		switch spec.ID {
		case AgentAGY:
			st.CLIPath = lookPathAny("agy")
			st.CLIAvailable = st.CLIPath != ""
			st.Detected = st.CLIAvailable || dirExists(filepath.Join(home, ".gemini"))
			st.HookInstalled = fileContainsMarker(filepath.Join(home, ".gemini", "config", "hooks.json"), "agy-pet") ||
				fileContainsMarker(filepath.Join(home, ".gemini", "config", "hooks.json"), "hook-bridge")
			st.MCPInstalled = fileContainsMarker(filepath.Join(home, ".gemini", "config", "mcp_config.json"), "agy-pet") ||
				fileContainsMarker(filepath.Join(home, ".gemini", "config", "plugins", "agy-pet", "mcp_config.json"), "agy-pet")
			st.LSConnected = lsConnected
			st.Connected = lsConnected || st.HookInstalled || st.MCPInstalled

		case AgentClaude:
			st.CLIPath = lookPathAny("claude")
			st.CLIAvailable = st.CLIPath != ""
			st.Detected = st.CLIAvailable || dirExists(filepath.Join(home, ".claude"))
			st.HookInstalled = fileContainsMarker(filepath.Join(home, ".claude", "settings.json"), "agy-pet")
			st.MCPInstalled = fileContainsMarker(filepath.Join(home, ".claude.json"), "agy-pet")
			st.Connected = st.HookInstalled || st.MCPInstalled

		case AgentCodex:
			st.CLIPath = lookPathAny("codex")
			st.CLIAvailable = st.CLIPath != ""
			st.Detected = st.CLIAvailable || dirExists(filepath.Join(home, ".codex"))
			codexCfg := filepath.Join(home, ".codex", "config.toml")
			st.HookInstalled = fileContainsMarker(codexCfg, "agy-petd") && fileContainsMarker(codexCfg, "notify")
			st.MCPInstalled = fileContainsMarker(codexCfg, "[mcp_servers.agy-pet]")
			st.Connected = st.HookInstalled || st.MCPInstalled

		case AgentCursor:
			st.CLIPath = lookPathAny("cursor-agent", "agent", "cursor")
			st.CLIAvailable = st.CLIPath != ""
			st.Detected = st.CLIAvailable || dirExists(filepath.Join(home, ".cursor"))
			st.HookInstalled = fileContainsMarker(filepath.Join(home, ".cursor", "hooks.json"), "agy-pet")
			st.MCPInstalled = fileContainsMarker(filepath.Join(home, ".cursor", "mcp.json"), "agy-pet")
			st.Connected = st.HookInstalled || st.MCPInstalled

		case AgentWorkBuddy:
			st.CLIPath = lookPathAny("workbuddy")
			st.CLIAvailable = st.CLIPath != ""
			st.Detected = st.CLIAvailable || dirExists(filepath.Join(home, ".workbuddy")) ||
				(runtime.GOOS == "darwin" && dirExists("/Applications/WorkBuddy.app"))
			st.MCPInstalled = fileContainsMarker(filepath.Join(home, ".workbuddy", "mcp.json"), "agy-pet")
			st.HookInstalled = fileContainsMarker(filepath.Join(home, ".workbuddy", "skills", "agy-pet", "SKILL.md"), "agy-pet")
			st.Connected = st.MCPInstalled || st.HookInstalled

		case AgentDSH:
			st.CLIPath = lookPathAny("dsh")
			st.CLIAvailable = st.CLIPath != ""
			st.Detected = st.CLIAvailable || dirExists(filepath.Join(home, ".dsh"))
			st.HookInstalled = fileContainsMarker(filepath.Join(home, ".dsh", "skills", "agy-pet", "SKILL.md"), "agy-pet")
			st.MCPInstalled = st.HookInstalled
			st.Connected = st.HookInstalled

		case AgentGeneric:
			st.Detected = true
			st.Connected = true
		}

		out = append(out, st)
	}
	return out
}
