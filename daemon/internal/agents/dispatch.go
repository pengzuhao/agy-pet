package agents

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strings"
	"time"
)

// DispatchResult represents the outcome of routing a voice task to a target AI agent.
type DispatchResult struct {
	AgentID        string `json:"agentId"`
	AgentName      string `json:"agentName"`
	ConversationID string `json:"conversationId,omitempty"`
	Output         string `json:"output,omitempty"`
	Via            string `json:"via"` // ls_sidebar | cli_headless | webhook_queue
}

// ResolveDispatchTarget picks the best available agent given preferredAgent ("auto" or specific ID).
func ResolveDispatchTarget(preferredAgent string, agyLSConnected bool) string {
	pref := NormalizeAgentID(preferredAgent)
	if pref != "auto" {
		return pref
	}
	if agyLSConnected {
		return AgentAGY
	}
	if lookPathAny("claude") != "" {
		return AgentClaude
	}
	if lookPathAny("codex") != "" {
		return AgentCodex
	}
	if lookPathAny("cursor-agent", "agent") != "" {
		return AgentCursor
	}
	if lookPathAny("agy") != "" {
		return AgentAGY
	}
	return AgentGeneric
}

// RunHeadlessCLITask executes a one-shot non-interactive task against Claude Code, Codex, or Cursor Agent CLI.
func RunHeadlessCLITask(ctx context.Context, agentID, prompt, workdir string) (DispatchResult, error) {
	canon := NormalizeAgentID(agentID)
	prompt = strings.TrimSpace(prompt)
	if prompt == "" {
		return DispatchResult{}, errors.New("empty dispatch prompt")
	}

	var bin string
	var args []string
	switch canon {
	case AgentClaude:
		bin = lookPathAny("claude")
		if bin == "" {
			return DispatchResult{}, errors.New("未检测到 claude CLI，请先安装 Claude Code CLI")
		}
		args = []string{"-p", prompt}
	case AgentCodex:
		bin = lookPathAny("codex")
		if bin == "" {
			return DispatchResult{}, errors.New("未检测到 codex CLI，请先安装 OpenAI Codex CLI")
		}
		args = []string{"exec", prompt}
	case AgentCursor:
		bin = lookPathAny("cursor-agent", "agent")
		if bin == "" {
			return DispatchResult{}, errors.New("未检测到 cursor-agent / agent CLI")
		}
		args = []string{"-p", prompt}
	default:
		return DispatchResult{}, fmt.Errorf("agent %q does not support headless CLI dispatch", canon)
	}

	runCtx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()

	cmd := exec.CommandContext(runCtx, bin, args...)
	if strings.TrimSpace(workdir) != "" {
		cmd.Dir = workdir
	}
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr

	err := cmd.Run()
	out := strings.TrimSpace(stdout.String())
	if out == "" {
		out = strings.TrimSpace(stderr.String())
	}
	if len([]rune(out)) > 2000 {
		out = string([]rune(out)[:2000]) + "…"
	}
	res := DispatchResult{
		AgentID:   canon,
		AgentName: DisplayName(canon),
		Output:    out,
		Via:       "cli_headless",
	}
	if err != nil {
		return res, fmt.Errorf("%s 执行失败: %w", DisplayName(canon), err)
	}
	return res, nil
}
