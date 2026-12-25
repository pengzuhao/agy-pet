//go:build !windows

package tts

import (
	"os"
	"os/exec"
	"syscall"
	"time"
)

func configureSubprocessGroup(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
}

func terminateOrphanPID(pid int) {
	if pid <= 1 || pid == os.Getpid() {
		return
	}
	_ = syscall.Kill(-pid, syscall.SIGTERM)
	_ = syscall.Kill(pid, syscall.SIGTERM)
	time.Sleep(250 * time.Millisecond)
	_ = syscall.Kill(-pid, syscall.SIGKILL)
	_ = syscall.Kill(pid, syscall.SIGKILL)
}

func terminateSubprocessGroup(cmd *exec.Cmd, exitCh <-chan struct{}) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	pid := cmd.Process.Pid
	if pid <= 0 {
		return
	}
	// Graceful SIGTERM to the entire process group (Python + multiprocessing workers).
	_ = syscall.Kill(-pid, syscall.SIGTERM)
	if exitCh != nil {
		select {
		case <-exitCh:
			return
		case <-time.After(1500 * time.Millisecond):
		}
	}
	// Hard SIGKILL fallback to the entire process group so no orphan workers survive.
	_ = syscall.Kill(-pid, syscall.SIGKILL)
	_ = cmd.Process.Kill()
	if exitCh != nil {
		select {
		case <-exitCh:
		case <-time.After(500 * time.Millisecond):
		}
	}
}
