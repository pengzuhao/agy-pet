//go:build windows

package tts

import (
	"fmt"
	"os/exec"
	"syscall"
	"time"
)

const createNewProcessGroup = 0x00000200

func configureSubprocessGroup(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CreationFlags: createNewProcessGroup,
	}
}

func terminateSubprocessGroup(cmd *exec.Cmd, exitCh <-chan struct{}) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	pid := cmd.Process.Pid
	if pid > 0 {
		// Kill entire Windows process tree (/T) forcefully (/F).
		_ = exec.Command("taskkill", "/T", "/F", "/PID", fmt.Sprintf("%d", pid)).Run()
	}
	_ = cmd.Process.Kill()
	if exitCh != nil {
		select {
		case <-exitCh:
		case <-time.After(500 * time.Millisecond):
		}
	}
}
