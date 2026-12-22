//go:build !darwin

package control

import (
	"fmt"
	"runtime"
	"time"
)

type otherExecutor struct{}

// NewExecutor returns a stub executor for non-macOS platforms.
func NewExecutor() Executor {
	return &otherExecutor{}
}

// DetectFrontmostBrowser is a no-op outside macOS.
func DetectFrontmostBrowser() string {
	return ""
}

func (e *otherExecutor) Execute(_ Action, _ Evaluation, _ bool) (ExecOutcome, error) {
	return ExecOutcome{}, fmt.Errorf("电脑控制能力当前仅支持 macOS（当前系统：%s）", runtime.GOOS)
}

func (e *otherExecutor) CheckPermissions() PermissionReport {
	return PermissionReport{
		Platform:    runtime.GOOS,
		Supported:   false,
		CheckedAt:   time.Now(),
		SummaryText: fmt.Sprintf("当前系统（%s）不支持 macOS 电脑控制能力", runtime.GOOS),
		Items: []PermissionItem{
			{
				Key:    "platform",
				Label:  "系统兼容性",
				Status: "unsupported",
				Hint:   "电脑控制执行器当前仅在 macOS 上启用。",
			},
		},
	}
}
