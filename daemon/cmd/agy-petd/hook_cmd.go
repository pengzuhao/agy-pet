package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/mcp"
	"github.com/pengzuhao/agy-pet/daemon/internal/server"
)

func attachDaemonAuth(req *http.Request) {
	if req == nil {
		return
	}
	if tok, err := server.LoadAuthToken(""); err == nil && tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
}

// runSubcommand checks if os.Args[1] is a cross-platform CLI subcommand ("hook", "install-agent",
// "uninstall-agent", "agents") and handles it directly without starting the HTTP daemon.
// Returns true if a subcommand was executed.
func runSubcommand(args []string) bool {
	if len(args) < 2 {
		return false
	}
	switch args[1] {
	case "hook":
		runHookCLI(args[2:])
		return true
	case "connect-ls":
		runConnectLSCLI(args[2:])
		return true
	case "install-agent":
		runInstallAgentCLI(args[2:], true)
		return true
	case "uninstall-agent":
		runInstallAgentCLI(args[2:], false)
		return true
	case "agents":
		runListAgentsCLI(args[2:])
		return true
	default:
		return false
	}
}

func runHookCLI(args []string) {
	fs := flag.NewFlagSet("hook", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	agentID := fs.String("agent", "agy", "Source AI agent ID (agy|claude|codex|cursor|workbuddy|dsh|generic)")
	event := fs.String("event", "", "Hook event name")
	daemonURL := fs.String("daemon-url", mcp.DefaultDaemonURL, "Local agy-petd HTTP URL")
	_ = fs.Parse(args)

	// Read JSON payload from stdin (or trailing positional arg for Codex notify)
	var body []byte
	if rest := fs.Args(); len(rest) > 0 && strings.HasPrefix(strings.TrimSpace(rest[len(rest)-1]), "{") {
		body = []byte(rest[len(rest)-1])
	} else {
		stat, err := os.Stdin.Stat()
		if err == nil && (stat.Mode()&os.ModeCharDevice) == 0 {
			body, _ = io.ReadAll(io.LimitReader(os.Stdin, 2<<20))
		}
	}
	if len(bytes.TrimSpace(body)) == 0 {
		body = []byte("{}")
	}

	canonAgent := agents.NormalizeAgentID(*agentID)
	if canonAgent == "auto" {
		canonAgent = agents.AgentGeneric
	}
	canonEvent := agents.NormalizeEventName(canonAgent, *event)
	if canonEvent == "" {
		canonEvent = "Notification"
	}

	timeout := 3 * time.Second
	if canonEvent == "PreToolUse" {
		timeout = 35 * time.Second
	}

	target := strings.TrimRight(*daemonURL, "/") + "/api/agents/" + canonAgent + "/hook/" + canonEvent
	req, err := http.NewRequest(http.MethodPost, target, bytes.NewReader(body))
	if err != nil {
		writeHookFailOpen(canonAgent, canonEvent)
		return
	}
	req.Header.Set("Content-Type", "application/json")
	attachDaemonAuth(req)
	// Forward LS context via HTTP headers directly from environment (never exposed in ps argv!)
	if v := strings.TrimSpace(os.Getenv("ANTIGRAVITY_LS_ADDRESS")); v != "" {
		req.Header.Set("X-AGY-LS-Address", v)
	}
	if v := strings.TrimSpace(os.Getenv("ANTIGRAVITY_CSRF_TOKEN")); v != "" {
		req.Header.Set("X-AGY-CSRF-Token", v)
	}
	if v := strings.TrimSpace(os.Getenv("ANTIGRAVITY_PROJECT_ID")); v != "" {
		req.Header.Set("X-AGY-Project-Id", v)
	}

	client := &http.Client{Timeout: timeout}
	resp, err := client.Do(req)
	if err != nil || resp == nil {
		writeHookFailOpen(canonAgent, canonEvent)
		return
	}
	defer resp.Body.Close()
	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 256<<10))
	if resp.StatusCode >= 200 && resp.StatusCode < 300 && len(bytes.TrimSpace(respBytes)) > 0 {
		_, _ = os.Stdout.Write(respBytes)
		if respBytes[len(respBytes)-1] != '\n' {
			_, _ = os.Stdout.Write([]byte("\n"))
		}
		return
	}
	writeHookFailOpen(canonAgent, canonEvent)
}

func writeHookFailOpen(agentID, canonEvent string) {
	if canonEvent == "PreToolUse" {
		b, _ := json.Marshal(agents.FormatApprovalResponse(agentID, "allow", ""))
		_, _ = os.Stdout.Write(append(b, '\n'))
		return
	}
	_, _ = os.Stdout.Write([]byte("{}\n"))
}

func runConnectLSCLI(args []string) {
	fs := flag.NewFlagSet("connect-ls", flag.ExitOnError)
	daemonURL := fs.String("daemon-url", mcp.DefaultDaemonURL, "Local agy-petd HTTP URL")
	_ = fs.Parse(args)

	base := strings.TrimRight(strings.TrimSpace(*daemonURL), "/")
	client := &http.Client{Timeout: 3 * time.Second}

	addr := strings.TrimSpace(os.Getenv("ANTIGRAVITY_LS_ADDRESS"))
	csrf := strings.TrimSpace(os.Getenv("ANTIGRAVITY_CSRF_TOKEN"))
	proj := strings.TrimSpace(os.Getenv("ANTIGRAVITY_PROJECT_ID"))

	if addr == "" || csrf == "" {
		// Check if daemon is already connected before reporting missing shell env.
		if resp, err := client.Get(base + "/api/health"); err == nil && resp != nil {
			var h struct {
				OK          bool `json:"ok"`
				LSConnected bool `json:"lsConnected"`
			}
			_ = json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&h)
			resp.Body.Close()
			if h.OK && h.LSConnected {
				fmt.Println("[agy-pet] LS status: connected (already synced with Antigravity sidebar)")
				return
			}
		}
		fmt.Fprintln(os.Stderr, "[agy-pet] LS status: NOT connected (missing ANTIGRAVITY_LS_ADDRESS / ANTIGRAVITY_CSRF_TOKEN in this shell)")
		fmt.Fprintln(os.Stderr, "[agy-pet] 说明: Antigravity 仅向「左侧 AI 对话框」中由 Agent 执行的命令注入侧边栏令牌，不会向普通终端或 IDE 底部 Terminal 注入。")
		fmt.Fprintln(os.Stderr, "[agy-pet] 解决: 请在 Antigravity AI 对话框发送 `/pet-connect`，或让 AI 执行 `agy-petd connect-ls`。")
		os.Exit(2)
	}

	req, err := http.NewRequest(http.MethodPost, base+"/api/ls/connect", nil)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[agy-pet] failed to build connect-ls request: %v\n", err)
		os.Exit(1)
	}
	req.Header.Set("X-AGY-LS-Address", addr)
	req.Header.Set("X-AGY-CSRF-Token", csrf)
	if proj != "" {
		req.Header.Set("X-AGY-Project-Id", proj)
	}
	attachDaemonAuth(req)
	resp, err := client.Do(req)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[agy-pet] agy-petd not reachable at %s: %v\n", base, err)
		os.Exit(1)
	}
	defer resp.Body.Close()
	var out struct {
		OK          bool   `json:"ok"`
		LSConnected bool   `json:"lsConnected"`
		Error       string `json:"error,omitempty"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&out)
	if resp.StatusCode >= 200 && resp.StatusCode < 300 && out.LSConnected {
		fmt.Println("[agy-pet] LS status: connected (Antigravity sidebar synced successfully)")
		return
	}
	fmt.Fprintf(os.Stderr, "[agy-pet] LS sync failed (HTTP %d): %s\n", resp.StatusCode, out.Error)
	os.Exit(1)
}

func runInstallAgentCLI(args []string, doInstall bool) {
	fs := flag.NewFlagSet("agent-setup", flag.ExitOnError)
	agentArg := fs.String("agent", "all", "Agent ID (agy|claude|codex|cursor|workbuddy|dsh|all)")
	daemonBin := fs.String("daemon-bin", "", "Absolute path to agy-petd binary (defaults to current executable)")
	_ = fs.Parse(args)

	binPath := strings.TrimSpace(*daemonBin)
	if binPath == "" {
		if exe, err := os.Executable(); err == nil {
			if abs, err := filepath.Abs(exe); err == nil {
				binPath = abs
			}
		}
	}

	targets := []string{agents.NormalizeAgentID(*agentArg)}
	if strings.EqualFold(strings.TrimSpace(*agentArg), "all") {
		targets = []string{
			agents.AgentAGY,
			agents.AgentClaude,
			agents.AgentCodex,
			agents.AgentCursor,
			agents.AgentWorkBuddy,
			agents.AgentDSH,
		}
	}

	repoRoot := detectRepoRoot()
	for _, id := range targets {
		if doInstall {
			res, err := agents.Install(id, binPath, repoRoot, "")
			if err != nil {
				fmt.Fprintf(os.Stderr, "[%s] install failed: %v\n", id, err)
				continue
			}
			fmt.Printf("[%s] OK: %s (%s)\n", id, res.Message, strings.Join(res.ModifiedFiles, ", "))
		} else {
			res, err := agents.Uninstall(id, "")
			if err != nil {
				fmt.Fprintf(os.Stderr, "[%s] uninstall failed: %v\n", id, err)
				continue
			}
			fmt.Printf("[%s] OK: %s\n", id, res.Message)
		}
	}
}

func runListAgentsCLI(args []string) {
	fs := flag.NewFlagSet("agents", flag.ExitOnError)
	jsonOut := fs.Bool("json", false, "Output JSON")
	_ = fs.Parse(args)

	list := agents.DetectAll("", false, nil)
	if *jsonOut {
		b, _ := json.MarshalIndent(list, "", "  ")
		fmt.Println(string(b))
		return
	}
	for _, st := range list {
		fmt.Printf("%-10s %-20s detected=%-5v hooks=%-5v mcp=%-5v cli=%s\n",
			st.ID, st.Name, st.Detected, st.HookInstalled, st.MCPInstalled, st.CLIPath)
	}
}
