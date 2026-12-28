//go:build !windows

package agy

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

func TestValidateTranscriptPathRejectsFIFO(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	geminiDir := filepath.Join(home, ".gemini", "antigravity", "brain", "c1")
	if err := os.MkdirAll(geminiDir, 0o755); err != nil {
		t.Fatal(err)
	}

	// FIFO (named pipe) inside ~/.gemini must be rejected without blocking!
	fifoPath := filepath.Join(geminiDir, "pipe.jsonl")
	if err := syscall.Mkfifo(fifoPath, 0o600); err != nil {
		t.Fatalf("mkfifo failed: %v", err)
	}
	if _, err := ValidateTranscriptPath(fifoPath); err == nil {
		t.Fatal("expected FIFO to be rejected")
	}
	if got := ExtractLastAssistantSummary(fifoPath, 90); got != "" {
		t.Fatalf("expected empty summary for FIFO, got %q", got)
	}
	cb := NewCompanionBrainWithBackend(&mockCompanionBackend{})
	defer cb.Shutdown()
	if cb.IsOwnHook("fifo-conv", fifoPath, "") {
		t.Fatal("expected IsOwnHook to reject FIFO without blocking")
	}
}
