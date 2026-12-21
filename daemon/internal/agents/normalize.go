package agents

import (
	"encoding/json"
	"fmt"
	"strings"
)

// NormalizedHookEvent is the canonical internal representation of any agent hook payload.
type NormalizedHookEvent struct {
	AgentID        string
	AgentName      string
	Event          string // UserPromptSubmit | PreToolUse | PostToolUse | Stop | Notification
	ConversationID string
	ToolName       string
	Command        string
	Summary        string
	Cwd            string
	ModelName      string
	TranscriptPath string
	Prompt         string
	Message        string
	Status         string // done | error | ""
	IsError        bool
	Raw            map[string]any
}

// NormalizeEventName maps agent-specific hook names to AGY-Pet's 5 canonical lifecycle events.
func NormalizeEventName(agentID, rawEvent string) string {
	ev := strings.ToLower(strings.TrimSpace(rawEvent))
	ev = strings.ReplaceAll(ev, "-", "_")
	switch ev {
	case "userpromptsubmit", "user_prompt_submit", "beforesubmitprompt", "before_submit_prompt", "prompt", "thinking":
		return "UserPromptSubmit"
	case "pretooluse", "pre_tool_use", "beforeshellexecution", "before_shell_execution",
		"beforemcpexecution", "before_mcp_execution", "beforereadfile", "before_read_file", "pre_tool":
		return "PreToolUse"
	case "posttooluse", "post_tool_use", "afterfileedit", "after_file_edit",
		"aftershellexecution", "after_shell_execution", "aftermcpexecution", "post_tool", "working":
		return "PostToolUse"
	case "stop", "agent_turn_complete", "turn_complete", "session_end", "task_complete", "done", "complete", "subagentstop":
		return "Stop"
	case "notification", "notify", "alert":
		return "Notification"
	default:
		// Codex notify sends JSON {"type":"agent-turn-complete", ...} with event omitted
		if NormalizeAgentID(agentID) == AgentCodex {
			return "Stop"
		}
		return rawEvent
	}
}

func firstNonEmptyString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k]; ok {
			if s, ok := v.(string); ok {
				if trimmed := strings.TrimSpace(s); trimmed != "" {
					return trimmed
				}
			}
		}
	}
	return ""
}

func extractNestedMap(m map[string]any, keys ...string) map[string]any {
	for _, k := range keys {
		if v, ok := m[k]; ok {
			if sub, ok := v.(map[string]any); ok {
				return sub
			}
		}
	}
	return nil
}

// NormalizeHookPayload parses raw JSON from any supported agent (AGY, Claude Code, Cursor, Codex,
// WorkBuddy, DSH, Generic) into a single canonical NormalizedHookEvent.
func NormalizeHookPayload(agentID, rawEvent string, rawBody []byte) NormalizedHookEvent {
	canonAgent := NormalizeAgentID(agentID)
	if canonAgent == "auto" {
		canonAgent = AgentGeneric
	}
	var payload map[string]any
	if len(rawBody) > 0 {
		_ = json.Unmarshal(rawBody, &payload)
	}
	if payload == nil {
		payload = map[string]any{}
	}

	// Codex & generic webhooks may supply event type inside JSON ("type" / "hook_event_name" / "event")
	effectiveEvent := strings.TrimSpace(rawEvent)
	if effectiveEvent == "" || strings.EqualFold(effectiveEvent, "notify") || strings.EqualFold(effectiveEvent, "auto") {
		if inEv := firstNonEmptyString(payload, "hook_event_name", "event", "type"); inEv != "" {
			effectiveEvent = inEv
		}
	}
	canonEvent := NormalizeEventName(canonAgent, effectiveEvent)

	convID := firstNonEmptyString(payload,
		"conversation_id", "conversationId", "session_id", "sessionId",
		"thread-id", "thread_id", "turn-id", "turn_id", "generation_id",
	)
	if convID == "" {
		convID = fmt.Sprintf("%s-session", canonAgent)
	} else if !strings.Contains(convID, ":") && canonAgent != AgentAGY {
		// Namespace non-AGY conversation IDs to prevent collisions across agents
		convID = canonAgent + ":" + convID
	}

	toolName := firstNonEmptyString(payload, "tool_name", "toolName", "tool")
	toolInput := extractNestedMap(payload, "tool_input", "toolInput", "input", "args")

	command := firstNonEmptyString(payload, "command", "cmd")
	if command == "" && toolInput != nil {
		command = firstNonEmptyString(toolInput, "command", "CommandLine", "cmd", "file_path", "path", "TargetFile", "url")
	}
	if toolName == "" && strings.Contains(strings.ToLower(rawEvent), "shell") {
		toolName = "shell"
	} else if toolName == "" && strings.Contains(strings.ToLower(rawEvent), "edit") {
		toolName = "edit_file"
	} else if toolName == "" && strings.Contains(strings.ToLower(rawEvent), "mcp") {
		toolName = "mcp_tool"
	}

	prompt := firstNonEmptyString(payload, "prompt", "user_prompt", "userPrompt", "last-assistant-message")
	if prompt == "" {
		if arr, ok := payload["input-messages"].([]any); ok && len(arr) > 0 {
			if s, ok := arr[len(arr)-1].(string); ok {
				prompt = strings.TrimSpace(s)
			}
		}
	}

	summary := firstNonEmptyString(payload, "summary", "last-assistant-message", "message", "response", "text")
	if summary == "" && command != "" {
		summary = command
	}

	cwd := firstNonEmptyString(payload, "cwd", "workspace", "working_directory")
	if cwd == "" {
		if roots, ok := payload["workspace_roots"].([]any); ok && len(roots) > 0 {
			if s, ok := roots[0].(string); ok {
				cwd = strings.TrimSpace(s)
			}
		}
	}

	transcriptPath := firstNonEmptyString(payload, "transcript_path", "transcriptPath")
	modelName := firstNonEmptyString(payload, "model", "model_name", "modelName")
	status := strings.ToLower(firstNonEmptyString(payload, "status"))
	isError := status == "error" || status == "failed"
	if v, ok := payload["is_error"].(bool); ok && v {
		isError = true
	}
	if errStr := firstNonEmptyString(payload, "error", "errorMessage"); errStr != "" {
		isError = true
		if summary == "" {
			summary = errStr
		}
	}

	return NormalizedHookEvent{
		AgentID:        canonAgent,
		AgentName:      DisplayName(canonAgent),
		Event:          canonEvent,
		ConversationID: convID,
		ToolName:       toolName,
		Command:        command,
		Summary:        summary,
		Cwd:            cwd,
		ModelName:      modelName,
		TranscriptPath: transcriptPath,
		Prompt:         prompt,
		Message:        firstNonEmptyString(payload, "message", "title"),
		Status:         status,
		IsError:        isError,
		Raw:            payload,
	}
}

// FormatApprovalResponse converts AGY-Pet's canonical decision ("allow" | "deny" | "ask")
// into the exact JSON hook response dialect expected by each agent.
func FormatApprovalResponse(agentID, decision, reason string) map[string]any {
	canon := NormalizeAgentID(agentID)
	d := strings.ToLower(strings.TrimSpace(decision))
	if d != "allow" && d != "deny" {
		d = "ask"
	}

	switch canon {
	case AgentClaude:
		// Claude Code PreToolUse hookSpecificOutput protocol
		out := map[string]any{
			"hookEventName":      "PreToolUse",
			"permissionDecision": d,
		}
		if reason != "" {
			out["permissionDecisionReason"] = reason
		}
		return map[string]any{"hookSpecificOutput": out}

	case AgentCursor:
		// Cursor beforeShellExecution / preToolUse hook response protocol
		resp := map[string]any{
			"permission": d,
		}
		if reason != "" {
			resp["user_message"] = reason
		}
		return resp

	default:
		// Antigravity & generic dialect
		resp := map[string]any{
			"decision": d,
		}
		if reason != "" {
			resp["reason"] = reason
		}
		return resp
	}
}
