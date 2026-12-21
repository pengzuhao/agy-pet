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

	// BypassSandbox: true always high risk even for non-matching command
	ok, _, _ = IsHighRisk(&model.ToolCall{
		Name: "run_command",
		Args: map[string]any{"CommandLine": "ls", "BypassSandbox": true},
	}, cfg)
	if !ok {
		t.Fatal("BypassSandbox: true must trigger high risk")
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
