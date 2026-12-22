//go:build windows

package main

import (
	"syscall"
	"unsafe"
)

const (
	processQueryLimitedInformation = 0x1000
	stillActive                    = 259
)

var (
	kernel32DLL         = syscall.NewLazyDLL("kernel32.dll")
	procGetExitCodeProc = kernel32DLL.NewProc("GetExitCodeProcess")
)

func isParentProcessAlive(targetPID int) bool {
	if targetPID <= 0 {
		return false
	}
	handle, err := syscall.OpenProcess(processQueryLimitedInformation, false, uint32(targetPID))
	if err != nil {
		return false
	}
	defer syscall.CloseHandle(handle)
	var exitCode uint32
	r1, _, _ := procGetExitCodeProc.Call(uintptr(handle), uintptr(unsafe.Pointer(&exitCode)))
	if r1 == 0 {
		return false
	}
	return exitCode == stillActive
}
