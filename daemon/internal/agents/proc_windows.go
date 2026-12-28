//go:build windows

package agents

import (
	"fmt"
	"os/exec"
	"syscall"
	"time"
)

const createNewProcessGroup = 0x00000200

func configureCLIProcessGroup(cmd *exec.Cmd) {
	if cmd == nil {
		return
	}
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CreationFlags: createNewProcessGroup,
	}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		pid := cmd.Process.Pid
		if pid > 0 {
			_ = exec.Command("taskkill", "/T", "/F", "/PID", fmt.Sprintf("%d", pid)).Run()
		}
		return cmd.Process.Kill()
	}
	cmd.WaitDelay = 2 * time.Second
}
