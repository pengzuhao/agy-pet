//go:build !windows

package main

import (
	"os"
	"syscall"
)

// isParentProcessAlive checks whether the tracked parent GUI PID is still alive.
// On Unix, when the parent exits, our ppid reparents to PID 1 (launchd/init) or kill(pid, 0) fails with ESRCH.
func isParentProcessAlive(targetPID int) bool {
	if targetPID <= 1 {
		return false
	}
	if os.Getppid() == 1 {
		return false
	}
	err := syscall.Kill(targetPID, 0)
	return err == nil || err == syscall.EPERM
}
