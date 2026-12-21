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
)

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
	// Forward LS context via HTTP headers directly from environment (never exposed in ps argv!)
	if v := strings.TrimSpace(os.Getenv("ANTIGRAVITY_LS_ADDRESS")); v != "" {
		req.Header.Set("X-AGY-LS-Address", v)
	}
	if v := strings.TrimSpace(os.Getenv("ANTIGRAVITY_CSRF_TOKEN")); v != "" {
		req.Header.Set("X-AGY-CSRF-Token", v)
	}
	if v := strings.TrimSpace(os.Getenv("ANTIGRAVITY_LS_SCHEME")); v != "" {
		req.Header.Set("X-AGY-LS-Scheme", v)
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
