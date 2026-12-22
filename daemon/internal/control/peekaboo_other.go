//go:build !darwin

package control

import (
	"context"
	"fmt"
	"runtime"
)

type otherDesktopExecutor struct{}

// NewDesktopExecutor returns a stub Peekaboo executor on non-macOS systems.
func NewDesktopExecutor() DesktopExecutor {
	return &otherDesktopExecutor{}
}

func (e *otherDesktopExecutor) ExecuteDesktop(_ context.Context, _ DesktopRequest, _ Evaluation) (DesktopExecOutcome, error) {
	return DesktopExecOutcome{}, fmt.Errorf("Peekaboo 通用桌面控制仅支持 macOS（当前系统：%s）", runtime.GOOS)
}

func (e *otherDesktopExecutor) PeekabooStatus() PermissionItem {
	return PermissionItem{
		Key:    "peekaboo",
		Label:  "Peekaboo 通用桌面控制",
		Status: "unsupported",
		Hint:   "Peekaboo 仅支持 macOS 15+。",
	}
}
