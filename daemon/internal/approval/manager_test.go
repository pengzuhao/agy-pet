package approval

import (
	"context"
	"regexp"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

var approvalIDPattern = regexp.MustCompile(`^apr-[0-9a-f]{32}$`)

func TestCreateGeneratesUnpredictableRandomIDs(t *testing.T) {
	mgr := NewManager()
	seen := make(map[string]bool, 32)
	for i := 0; i < 32; i++ {
		req := mgr.Create("run_command", "test", "git push", "conv-1", 5)
		if !approvalIDPattern.MatchString(req.RequestID) {
			t.Fatalf("expected apr-<32 hex chars>, got %q", req.RequestID)
		}
		if seen[req.RequestID] {
			t.Fatalf("duplicate approval ID generated: %q", req.RequestID)
		}
		seen[req.RequestID] = true
	}
}

func TestIsHighRiskDetection(t *testing.T) {
	cfg := model.DefaultConfig()

	// Safe run_command
	ok, _, _ := IsHighRisk(&model.ToolCall{
		Name: "run_command",
		Args: map[string]any{"CommandLine": "go test ./..."},
	}, cfg)
	if ok {
		t.Fatal("go test should not be high risk")
	}

	// Regression: BypassSandbox: false must NEVER match high-risk patterns (even if legacy "BypassSandbox" pattern exists)
	cfgWithLegacy := cfg
	cfgWithLegacy.HighRiskPatterns = append([]string{"BypassSandbox"}, cfg.HighRiskPatterns...)
	ok, _, _ = IsHighRisk(&model.ToolCall{
		Name: "run_command",
		Args: map[string]any{"CommandLine": "ls -la", "BypassSandbox": false},
	}, cfgWithLegacy)
	if ok {
		t.Fatal("ls -la with BypassSandbox: false must NOT be high risk")
	}

	// Safe local curl & tmp rm should not trigger default high-risk patterns
	for _, safeCmd := range []string{"curl http://127.0.0.1:17388/api/health", "rm -rf /tmp/build-cache"} {
		ok, _, _ = IsHighRisk(&model.ToolCall{
			Name: "run_command",
			Args: map[string]any{"CommandLine": safeCmd, "BypassSandbox": false},
		}, cfg)
		if ok {
			t.Fatalf("expected safe command %q to NOT be high risk", safeCmd)
		}
	}

	// Matching highRiskPattern with BypassSandbox: false
	ok, _, cmd := IsHighRisk(&model.ToolCall{
		Name: "run_command",
		Args: map[string]any{"CommandLine": "git push origin main", "BypassSandbox": false},
	}, cfg)
	if !ok || cmd != "git push origin main" {
		t.Fatalf("expected git push to be high risk, ok=%v cmd=%q", ok, cmd)
	}

	// Root deletion "rm -rf /" MUST be flagged across run_command, Bash, and shell,
	// whereas "rm -rf /tmp/build" MUST NOT be flagged.
	for _, tool := range []string{"run_command", "Bash", "shell"} {
		if ok, _, _ := IsHighRisk(&model.ToolCall{
			Name: tool,
			Args: map[string]any{"command": "rm -rf /tmp/build"},
		}, cfg); ok {
			t.Fatalf("expected %s 'rm -rf /tmp/build' to NOT be high risk", tool)
		}
		if ok, _, _ := IsHighRisk(&model.ToolCall{
			Name: tool,
			Args: map[string]any{"command": "rm -rf /"},
		}, cfg); !ok {
			t.Fatalf("expected %s 'rm -rf /' to BE high risk", tool)
		}
	}

	// Empty HighRiskPatterns defaults to flagging any configured HighRiskTools
	cfgEmptyPatterns := cfg
	cfgEmptyPatterns.HighRiskPatterns = nil
	if ok, _, _ := IsHighRisk(&model.ToolCall{
		Name: "Bash",
		Args: map[string]any{"command": "echo hi"},
	}, cfgEmptyPatterns); !ok {
		t.Fatal("expected empty HighRiskPatterns to flag matching HighRiskTools (Bash via run_command)")
	}

	// Empty HighRiskTools does NOT flag Bash/shell unless BypassSandbox is true
	cfgEmptyTools := cfg
	cfgEmptyTools.HighRiskTools = nil
	if ok, _, _ := IsHighRisk(&model.ToolCall{
		Name: "Bash",
		Args: map[string]any{"command": "rm -rf /"},
	}, cfgEmptyTools); ok {
		t.Fatal("expected empty HighRiskTools to NOT flag Bash without BypassSandbox")
	}

	// BypassSandbox: true (and snake_case bypass_sandbox: true) always high risk even for non-matching command/tool
	for _, args := range []map[string]any{
		{"CommandLine": "ls", "BypassSandbox": true},
		{"command": "ls", "bypass_sandbox": true},
	} {
		ok, _, _ = IsHighRisk(&model.ToolCall{
			Name: "custom_tool",
			Args: args,
		}, cfgEmptyTools)
		if !ok {
			t.Fatalf("expected BypassSandbox=true to trigger high risk for args=%+v", args)
		}
	}
}

func TestCreateWithAgentRetainsAgentIdentityInCurrentAndResolve(t *testing.T) {
	mgr := NewManager()
	req := mgr.CreateWithAgent("claude", "Claude Code", "Bash", "[Claude Code] rm -rf /", "rm -rf /", "claude:sess-1", 10)
	if req.AgentID != "claude" || req.AgentName != "Claude Code" {
		t.Fatalf("returned request missing agent identity: %+v", req)
	}
	cur := mgr.Current()
	if cur == nil {
		t.Fatal("expected non-nil Current()")
	}
	if cur.AgentID != "claude" || cur.AgentName != "Claude Code" {
		t.Fatalf("Current() dropped agent identity: %+v", cur)
	}
	resolved, err := mgr.Resolve(req.RequestID, "allow")
	if err != nil {
		t.Fatalf("Resolve failed: %v", err)
	}
	if resolved.AgentID != "claude" || resolved.AgentName != "Claude Code" {
		t.Fatalf("Resolve() dropped agent identity: %+v", resolved)
	}
}

func TestManagerResolveAndTimeout(t *testing.T) {
	mgr := NewManager()

	// Test immediate resolve
	req := mgr.Create("run_command", "test", "rm -rf /tmp/x", "conv-1", 5)
	done := make(chan string, 1)
	go func() {
		dec, timedOut := mgr.Wait(context.Background(), req.RequestID, 2*time.Second)
		if timedOut {
			done <- "TIMEOUT"
			return
		}
		done <- dec
	}()

	time.Sleep(20 * time.Millisecond)
	if _, err := mgr.Resolve(req.RequestID, "deny"); err != nil {
		t.Fatalf("Resolve failed: %v", err)
	}
	if got := <-done; got != "deny" {
		t.Fatalf("expected deny, got %q", got)
	}

	// Test timeout falls back to ask
	req2 := mgr.Create("run_command", "test", "kubectl delete pod", "conv-2", 1)
	dec, timedOut := mgr.Wait(context.Background(), req2.RequestID, 60*time.Millisecond)
	if !timedOut || dec != "ask" {
		t.Fatalf("expected timeout -> ask, got dec=%q timedOut=%v", dec, timedOut)
	}
}

func TestNeedsUserApprovalOnlyForUnconditionalPrompts(t *testing.T) {
	cfg := model.DefaultConfig()
	// Auto-runnable commands (even git push / BypassSandbox / SafeToAutoRun:false) must NOT
	// prematurely flash approval in PreToolUse when AGY-Pet popup approval is disabled.
	for _, tc := range []*model.ToolCall{
		{Name: "run_command", Args: map[string]any{"CommandLine": "git push origin main"}},
		{Name: "run_command", Args: map[string]any{"CommandLine": "docker ps", "BypassSandbox": true}},
		{Name: "run_command", Args: map[string]any{"CommandLine": "rm -rf /tmp/x", "SafeToAutoRun": false}},
	} {
		if ok, _, _ := NeedsUserApproval(tc, cfg); ok {
			t.Fatalf("expected NeedsUserApproval=false for %+v", tc)
		}
	}
	// Unconditional interactive prompts still mark approval immediately.
	for _, tc := range []*model.ToolCall{
		{Name: "ask_question", Args: map[string]any{}},
		{Name: "notify_user", Args: map[string]any{"BlockedOnUser": true}},
	} {
		if ok, _, _ := NeedsUserApproval(tc, cfg); !ok {
			t.Fatalf("expected NeedsUserApproval=true for %+v", tc)
		}
	}
}

func TestListDeterministicFIFOAndCurrent(t *testing.T) {
	mgr := NewManager()
	if got := mgr.List(); len(got) != 0 {
		t.Fatalf("expected empty List() initially, got %+v", got)
	}

	r1 := mgr.CreateWithAgent("claude", "Claude Code", "Bash", "cmd 1", "git push", "claude:1", 30)
	r2 := mgr.CreateWithAgent("agy", "Antigravity", "run_command", "cmd 2", "kubectl delete", "agy-2", 30)
	r3 := mgr.CreateWithAgent("cursor", "Cursor", "shell", "cmd 3", "rm -rf /", "cursor:3", 30)

	for i := 0; i < 10; i++ {
		list := mgr.List()
		if len(list) != 3 {
			t.Fatalf("expected 3 items, got %d", len(list))
		}
		if list[0].RequestID != r1.RequestID || list[1].RequestID != r2.RequestID || list[2].RequestID != r3.RequestID {
			t.Fatalf("non-deterministic or non-FIFO List() on iter %d: %+v", i, list)
		}
		cur := mgr.Current()
		if cur == nil || cur.RequestID != r1.RequestID {
			t.Fatalf("expected Current() to deterministically return oldest %s, got %+v", r1.RequestID, cur)
		}
	}

	if _, err := mgr.Resolve(r1.RequestID, "allow"); err != nil {
		t.Fatalf("resolve r1: %v", err)
	}
	list := mgr.List()
	if len(list) != 2 || list[0].RequestID != r2.RequestID || list[1].RequestID != r3.RequestID {
		t.Fatalf("expected [r2 r3] after resolving r1, got %+v", list)
	}
	if cur := mgr.Current(); cur == nil || cur.RequestID != r2.RequestID {
		t.Fatalf("expected Current()=%s after resolving r1, got %+v", r2.RequestID, cur)
	}
}
