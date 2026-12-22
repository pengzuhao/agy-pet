//go:build darwin

package control

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	maxPeekabooRawOutputBytes = 256 * 1024
	maxPeekabooErrorRunes     = 400
)

type darwinDesktopExecutor struct {
	binOverride string
}

// NewDesktopExecutor returns the macOS Peekaboo CLI executor.
func NewDesktopExecutor() DesktopExecutor {
	return &darwinDesktopExecutor{}
}

func (e *darwinDesktopExecutor) resolveBinary() (string, error) {
	if strings.TrimSpace(e.binOverride) != "" {
		return e.binOverride, nil
	}
	if p, err := exec.LookPath("peekaboo"); err == nil {
		return p, nil
	}
	for _, cand := range []string{"/opt/homebrew/bin/peekaboo", "/usr/local/bin/peekaboo"} {
		if info, err := os.Stat(cand); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return cand, nil
		}
	}
	return "", fmt.Errorf("未检测到 peekaboo CLI，请先执行 `brew install openclaw/tap/peekaboo` 安装并在系统设置授予「屏幕录制」与「辅助功能」权限")
}

func (e *darwinDesktopExecutor) ExecuteDesktop(ctx context.Context, req DesktopRequest, eval Evaluation) (DesktopExecOutcome, error) {
	bin, err := e.resolveBinary()
	if err != nil {
		return DesktopExecOutcome{
			PermissionHint: "请先安装 Peekaboo：brew install openclaw/tap/peekaboo",
		}, err
	}

	// Defense-in-depth: when app is omitted, verify the current frontmost app is neither
	// a sensitive credential app nor AGY-Pet itself (prevents self-clicking confirmation cards).
	if eval.TargetApp == "" && req.Action != ActionDesktopList {
		frontName, frontBid := detectFrontmostApp(ctx)
		if isSensitiveDesktopApp(frontName, frontName) || isSensitiveDesktopApp(frontBid, frontBid) {
			return DesktopExecOutcome{}, fmt.Errorf("当前前台为敏感应用「%s」，已拦截 Peekaboo 操作", firstNonEmpty(frontName, frontBid))
		}
		if IsDesktopWriteAction(req.Action) && (isProtectedApp(frontName, frontName) || isProtectedApp(frontBid, frontBid)) {
			return DesktopExecOutcome{}, fmt.Errorf("当前前台为受保护应用「%s」，已拦截 Peekaboo 交互操作", firstNonEmpty(frontName, frontBid))
		}
	}

	args, err := BuildPeekabooArgs(req, eval.TargetApp)
	if err != nil {
		return DesktopExecOutcome{}, err
	}

	runCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	cmd := exec.CommandContext(runCtx, bin, args...)
	var stdoutBuf, stderrBuf limitedBuffer
	// Read a larger bounded raw buffer so pretty-printed Peekaboo JSON (e.g. ~34KB Chrome AX tree)
	// can be compacted without debug_logs before enforcing the 32KB output limit.
	stdoutBuf.limit = maxPeekabooRawOutputBytes
	stderrBuf.limit = 32 * 1024
	cmd.Stdout = &stdoutBuf
	cmd.Stderr = &stderrBuf

	runErr := cmd.Run()
	rawOut := strings.TrimSpace(stdoutBuf.String())
	rawErr := strings.TrimSpace(stderrBuf.String())

	env := parsePeekabooEnvelope(rawOut)
	if !env.isJSON || (!env.failed && rawErr != "") {
		if errEnv := parsePeekabooEnvelope(rawErr); errEnv.isJSON && (errEnv.failed || !env.isJSON) {
			env = errEnv
		}
	}

	outStr := compactPeekabooJSON(rawOut)
	outStr, outTruncated := truncateUTF8Bytes(outStr, MaxDesktopOutputBytes)
	truncated := outTruncated || (stdoutBuf.overflow && !env.isJSON)

	// Peekaboo v4 can exit 0 while still emitting {"success": false, "error": {...}}.
	if runErr != nil || env.failed {
		errMsg := env.errSummary
		permTarget := env.permText
		if errMsg == "" {
			combined := firstNonEmpty(rawErr, outStr)
			if runErr != nil {
				errMsg = firstNonEmpty(combined, runErr.Error())
			} else {
				errMsg = firstNonEmpty(combined, "Peekaboo 返回 success=false")
			}
			permTarget = combined
		}
		hint := detectPeekabooPermissionHint(permTarget)
		if hint != "" {
			return DesktopExecOutcome{
				Output:         outStr,
				Truncated:      truncated,
				PermissionHint: hint,
			}, fmt.Errorf("Peekaboo 执行失败：缺少 macOS 权限（%s）", truncateRunes(errMsg, maxPeekabooErrorRunes))
		}
		return DesktopExecOutcome{
			Output:    outStr,
			Truncated: truncated,
		}, fmt.Errorf("Peekaboo 执行失败：%s", truncateRunes(errMsg, maxPeekabooErrorRunes))
	}

	return DesktopExecOutcome{
		Message:   eval.Summary,
		Output:    outStr,
		Truncated: truncated,
	}, nil
}

// PeekabooStatus probes whether peekaboo is installed and checks its macOS permission JSON.
func (e *darwinDesktopExecutor) PeekabooStatus() PermissionItem {
	bin, err := e.resolveBinary()
	if err != nil {
		return PermissionItem{
			Key:    "peekaboo",
			Label:  "Peekaboo 通用桌面控制（可选）",
			Status: "unknown",
			Hint:   "尚未安装 peekaboo CLI。如需启用实验性通用桌面控制，请先运行 `brew install openclaw/tap/peekaboo`。",
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, "permissions", "status", "--json")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err = cmd.Run()
	raw := strings.TrimSpace(stdout.String())
	if raw == "" {
		raw = strings.TrimSpace(stderr.String())
	}
	status, hint := parsePeekabooPermissionsJSON(raw, err)
	return PermissionItem{
		Key:    "peekaboo",
		Label:  "Peekaboo 通用桌面控制（屏幕录制 + 辅助功能）",
		Status: status,
		Hint:   hint,
	}
}

func parsePeekabooPermissionsJSON(raw string, runErr error) (status, hint string) {
	if raw == "" {
		if runErr != nil {
			return "unknown", "检测到 peekaboo，但读取权限状态失败，请运行 `peekaboo permissions status` 检查。"
		}
		return "unknown", "请运行 `peekaboo permissions status` 确认屏幕录制与辅助功能权限。"
	}
	jsonText := raw
	if idx := strings.IndexByte(raw, '{'); idx >= 0 {
		jsonText = raw[idx:]
	}

	// Peekaboo v4 schema: {"data":{"permissions":[{"name":"Screen Recording","isGranted":bool,"isRequired":bool},...]},"success":true}
	var v4 struct {
		Data struct {
			Permissions []struct {
				Name       string `json:"name"`
				IsGranted  bool   `json:"isGranted"`
				IsRequired bool   `json:"isRequired"`
			} `json:"permissions"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(jsonText), &v4); err == nil && len(v4.Data.Permissions) > 0 {
		var missing []string
		for _, p := range v4.Data.Permissions {
			if !p.IsRequired || p.IsGranted {
				continue
			}
			switch strings.ToLower(strings.TrimSpace(p.Name)) {
			case "screen recording":
				missing = append(missing, "屏幕录制")
			case "accessibility":
				missing = append(missing, "辅助功能")
			default:
				missing = append(missing, p.Name)
			}
		}
		if len(missing) > 0 {
			return "denied", fmt.Sprintf("Peekaboo 缺少「%s」权限，请在系统设置 → 隐私与安全性中授权（或运行 `peekaboo permissions grant`）。", strings.Join(missing, "」「"))
		}
		return "granted", "Peekaboo CLI 已安装，屏幕录制与辅助功能均已就绪。"
	}

	var payload map[string]any
	if err := json.Unmarshal([]byte(jsonText), &payload); err == nil {
		screenOK, hasScreen := extractBoolRecursive(payload, "screen_recording", "screenRecording", "screen")
		axOK, hasAX := extractBoolRecursive(payload, "accessibility", "ax")
		if hasScreen || hasAX {
			var missing []string
			if hasScreen && !screenOK {
				missing = append(missing, "屏幕录制")
			}
			if hasAX && !axOK {
				missing = append(missing, "辅助功能")
			}
			if len(missing) > 0 {
				return "denied", fmt.Sprintf("Peekaboo 缺少「%s」权限，请在系统设置 → 隐私与安全性中授权，或运行 `peekaboo permissions grant`。", strings.Join(missing, "」「"))
			}
			if (!hasScreen || screenOK) && (!hasAX || axOK) {
				return "granted", "Peekaboo CLI 已安装，屏幕录制与辅助功能均已就绪。"
			}
		}
	}
	lower := strings.ToLower(raw)
	if strings.Contains(lower, "denied") || strings.Contains(lower, "missing") || strings.Contains(lower, "not granted") {
		return "denied", "Peekaboo 缺少屏幕录制或辅助功能权限，请运行 `peekaboo permissions status` 查看详情。"
	}
	if runErr != nil {
		return "unknown", "检测到 peekaboo，但权限自检返回异常：" + truncateRunes(raw, 120)
	}
	return "granted", "Peekaboo CLI 已就绪。"
}

func extractBoolRecursive(m map[string]any, keys ...string) (bool, bool) {
	for k, v := range m {
		kl := strings.ToLower(k)
		for _, want := range keys {
			if kl == strings.ToLower(want) {
				switch val := v.(type) {
				case bool:
					return val, true
				case string:
					vl := strings.ToLower(strings.TrimSpace(val))
					if vl == "granted" || vl == "true" || vl == "ok" {
						return true, true
					}
					if vl == "denied" || vl == "false" || vl == "missing" {
						return false, true
					}
				case map[string]any:
					if b, ok := extractBoolRecursive(val, "granted", "enabled", "status"); ok {
						return b, true
					}
				}
			}
		}
		if sub, ok := v.(map[string]any); ok {
			if b, found := extractBoolRecursive(sub, keys...); found {
				return b, true
			}
		}
	}
	return false, false
}

type peekabooEnvelopeInfo struct {
	isJSON     bool
	failed     bool
	errSummary string
	permText   string
}

func extractJSONObject(raw string) string {
	idx := strings.IndexByte(raw, '{')
	if idx < 0 {
		return ""
	}
	return raw[idx:]
}

func parsePeekabooEnvelope(raw string) peekabooEnvelopeInfo {
	jsonText := extractJSONObject(raw)
	if jsonText == "" {
		return peekabooEnvelopeInfo{}
	}
	var env struct {
		Success *bool `json:"success"`
		Error   *struct {
			Code    string `json:"code"`
			Message string `json:"message"`
			Hint    string `json:"hint"`
			Details string `json:"details"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(jsonText), &env); err != nil {
		return peekabooEnvelopeInfo{}
	}
	info := peekabooEnvelopeInfo{isJSON: true}
	if env.Success != nil && !*env.Success {
		info.failed = true
	}
	if env.Error != nil {
		code := strings.TrimSpace(env.Error.Code)
		msg := strings.TrimSpace(env.Error.Message)
		hint := strings.TrimSpace(env.Error.Hint)
		details := strings.TrimSpace(env.Error.Details)

		var parts []string
		if code != "" {
			parts = append(parts, "["+code+"]")
		}
		if msg != "" {
			parts = append(parts, msg)
		}
		summary := strings.Join(parts, " ")
		if details != "" && !strings.Contains(summary, details) {
			if summary != "" {
				summary += " — " + details
			} else {
				summary = details
			}
		}
		if hint != "" && !strings.Contains(summary, hint) {
			if summary != "" {
				summary += " (" + hint + ")"
			} else {
				summary = hint
			}
		}
		info.errSummary = summary
		info.permText = strings.Join([]string{code, msg, hint, details}, " ")
		if summary != "" && env.Success == nil {
			info.failed = true
		}
	}
	return info
}

func compactPeekabooJSON(raw string) string {
	jsonText := extractJSONObject(raw)
	if jsonText == "" {
		return raw
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(jsonText), &obj); err != nil {
		return raw
	}
	delete(obj, "debug_logs")
	compact, err := json.Marshal(obj)
	if err != nil {
		return raw
	}
	return string(compact)
}

func truncateUTF8Bytes(s string, maxBytes int) (string, bool) {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s, false
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut], true
}

func detectPeekabooPermissionHint(text string) string {
	lower := strings.ToLower(text)
	switch {
	case strings.Contains(lower, "screen recording") || strings.Contains(lower, "screencapture") || strings.Contains(lower, "cgpreflightscreencaptureaccess"):
		return "请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许 Peekaboo / 终端 / AGY-Pet，并重启对应进程。"
	case strings.Contains(lower, "accessibility") || strings.Contains(lower, "axistrusted") || strings.Contains(lower, "assistive"):
		return "请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Peekaboo / agy-petd / AGY-Pet。"
	default:
		return ""
	}
}

// limitedBuffer caps retained bytes in memory so huge AX dumps never trigger OOM.
type limitedBuffer struct {
	buf      bytes.Buffer
	limit    int
	overflow bool
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	if b.limit <= 0 {
		return len(p), nil
	}
	remain := b.limit - b.buf.Len()
	if remain <= 0 {
		b.overflow = true
		return len(p), nil
	}
	if len(p) > remain {
		b.overflow = true
		_, _ = b.buf.Write(p[:remain])
		return len(p), nil
	}
	_, _ = b.buf.Write(p)
	return len(p), nil
}

func (b *limitedBuffer) String() string {
	return b.buf.String()
}

var _ io.Writer = (*limitedBuffer)(nil)
