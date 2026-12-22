//go:build darwin

package control

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

var (
	reLSAppName     = regexp.MustCompile(`^"([^"]+)"\s+ASN:`)
	reLSAppBundleID = regexp.MustCompile(`bundleID="([^"]+)"`)
)

type darwinExecutor struct{}

// NewExecutor returns the native macOS computer control executor.
func NewExecutor() Executor {
	return &darwinExecutor{}
}

func (e *darwinExecutor) Execute(action Action, eval Evaluation, autoSend bool) (ExecOutcome, error) {
	switch action.Type {
	case ActionOpenApp:
		return openApp(action.App)
	case ActionCloseApp:
		return closeApp(action.App)
	case ActionCloseTab:
		return closeTab(eval.TargetApp, action.Tab, eval.AllowedBrowsers)
	case ActionOpenURL:
		return openURL(eval.TargetURL, eval.TargetApp)
	case ActionWebSearch:
		return openURL(eval.TargetURL, eval.TargetApp)
	case ActionSendMessage:
		return sendMessage(action.App, action.Recipient, action.Message, autoSend)
	default:
		return ExecOutcome{}, fmt.Errorf("不支持的动作：%s", action.Type)
	}
}

func resolveInstalledApp(raw string) string {
	cands := AppCandidates(raw)
	if len(cands) == 0 {
		return strings.TrimSpace(raw)
	}
	if len(cands) == 1 {
		return cands[0]
	}
	home, _ := os.UserHomeDir()
	searchDirs := []string{"/Applications", "/System/Applications", "/System/Applications/Utilities"}
	if home != "" {
		searchDirs = append(searchDirs, filepath.Join(home, "Applications"))
	}
	for _, cand := range cands {
		bundle := cand + ".app"
		for _, dir := range searchDirs {
			if _, err := os.Stat(filepath.Join(dir, bundle)); err == nil {
				return cand
			}
		}
	}
	return cands[0]
}

func openApp(raw string) (ExecOutcome, error) {
	appName := resolveInstalledApp(raw)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	// Try resolved app first, then remaining alias candidates without invoking a shell.
	cands := append([]string{appName}, AppCandidates(raw)...)
	seen := make(map[string]bool, len(cands))
	var lastErr string
	for _, cand := range cands {
		key := strings.ToLower(cand)
		if cand == "" || seen[key] {
			continue
		}
		seen[key] = true
		cmd := exec.CommandContext(ctx, "open", "-a", cand)
		var stderr bytes.Buffer
		cmd.Stderr = &stderr
		if err := cmd.Run(); err == nil {
			return ExecOutcome{Message: fmt.Sprintf("已打开 %s", cand)}, nil
		} else {
			lastErr = strings.TrimSpace(stderr.String())
			if lastErr == "" {
				lastErr = err.Error()
			}
		}
	}
	return ExecOutcome{}, fmt.Errorf("未能打开应用「%s」：%s", appName, lastErr)
}

func closeApp(raw string) (ExecOutcome, error) {
	appName := resolveInstalledApp(raw)
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	script := []string{
		"-e", "on run argv",
		"-e", "tell application (item 1 of argv) to quit",
		"-e", "end run",
		"--", appName,
	}
	cmd := exec.CommandContext(ctx, "osascript", script...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		errText := strings.TrimSpace(stderr.String())
		if outcome, pErr := tccPermissionError("退出 "+appName+" 失败", errText, appName); pErr != nil {
			return outcome, pErr
		}
		if strings.Contains(strings.ToLower(errText), "can’t get application") ||
			strings.Contains(strings.ToLower(errText), "application isn’t running") ||
			strings.Contains(errText, "-600") {
			return ExecOutcome{Message: fmt.Sprintf("%s 当前未在运行", appName)}, nil
		}
		if errText == "" {
			errText = err.Error()
		}
		return ExecOutcome{}, fmt.Errorf("退出 %s 失败：%s", appName, errText)
	}
	return ExecOutcome{Message: fmt.Sprintf("已优雅退出 %s", appName)}, nil
}

func parseLSAppInfo(raw string) (displayName, bundleID string) {
	for _, line := range strings.Split(raw, "\n") {
		t := strings.TrimSpace(line)
		if displayName == "" {
			if m := reLSAppName.FindStringSubmatch(t); len(m) == 2 {
				displayName = m[1]
			}
		}
		if bundleID == "" {
			if m := reLSAppBundleID.FindStringSubmatch(t); len(m) == 2 {
				bundleID = m[1]
			}
		}
	}
	return displayName, bundleID
}

func parseFrontmostAppInfo(raw string) (displayName, bundleID string) {
	return parseLSAppInfo(raw)
}

func parseRunningBrowsersFromList(raw string) []string {
	var out []string
	seen := make(map[string]bool)
	var curName string
	for _, line := range strings.Split(raw, "\n") {
		t := strings.TrimSpace(line)
		if idx := strings.Index(t, ") "); idx > 0 && strings.Contains(t, "ASN:") {
			rest := strings.TrimSpace(t[idx+2:])
			if m := reLSAppName.FindStringSubmatch(rest); len(m) == 2 {
				curName = m[1]
			} else {
				curName = ""
			}
			continue
		}
		if strings.HasPrefix(t, "bundleID=") {
			bid := ""
			if m := reLSAppBundleID.FindStringSubmatch(t); len(m) == 2 {
				bid = m[1]
			}
			if b := CanonicalBrowserForBundleOrName(bid, curName); b != "" && !seen[b] {
				seen[b] = true
				out = append(out, b)
			}
			curName = ""
		}
	}
	return out
}

func detectFrontmostApp(ctx context.Context) (displayName, bundleID string) {
	frontCmd := exec.CommandContext(ctx, "lsappinfo", "front")
	asnOut, err := frontCmd.Output()
	if err != nil {
		return "", ""
	}
	asn := strings.TrimSpace(string(asnOut))
	if asn == "" {
		return "", ""
	}
	infoCmd := exec.CommandContext(ctx, "lsappinfo", "info", "-only", "name", "-only", "bundleid", asn)
	infoOut, err := infoCmd.Output()
	if err != nil {
		return "", ""
	}
	return parseFrontmostAppInfo(string(infoOut))
}

// DetectFrontmostBrowser returns the canonical browser name if the frontmost macOS app is a supported browser.
func DetectFrontmostBrowser() string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	name, bid := detectFrontmostApp(ctx)
	return CanonicalBrowserForBundleOrName(bid, name)
}

func detectRunningBrowsers(ctx context.Context) []string {
	out, err := exec.CommandContext(ctx, "lsappinfo", "list").Output()
	if err != nil {
		return nil
	}
	return parseRunningBrowsersFromList(string(out))
}

func buildCloseTabScript(browserName string, hasKeyword bool) (string, bool) {
	var literal, tabProp, titleProp string
	switch browserName {
	case "Safari":
		literal = "Safari"
		tabProp = "current tab"
		titleProp = "name"
	case "Google Chrome":
		literal = "Google Chrome"
		tabProp = "active tab"
		titleProp = "title"
	case "Microsoft Edge":
		literal = "Microsoft Edge"
		tabProp = "active tab"
		titleProp = "title"
	case "Brave Browser":
		literal = "Brave Browser"
		tabProp = "active tab"
		titleProp = "title"
	case "Arc":
		literal = "Arc"
		tabProp = "active tab"
		titleProp = "title"
	case "Chromium":
		literal = "Chromium"
		tabProp = "active tab"
		titleProp = "title"
	default:
		return "", false
	}

	if !hasKeyword {
		return fmt.Sprintf(`if not (application %q is running) then return "__NOT_RUNNING__"
tell application %q
	if (count of windows) is 0 then return "__NO_WINDOW__"
	set t to %s of front window
	set tLabel to ""
	try
		set v to %s of t
		if v is not missing value then set tLabel to (v as text)
	end try
	if tLabel is "" then
		try
			set v to URL of t
			if v is not missing value then set tLabel to (v as text)
		end try
	end if
	close t
	return tLabel
end tell`, literal, literal, tabProp, titleProp), true
	}

	return fmt.Sprintf(`on run argv
	set kw to item 1 of argv
	if not (application %q is running) then return "__NOT_RUNNING__"
	tell application %q
		if (count of windows) is 0 then return "__NO_WINDOW__"
		ignoring case
			repeat with w in windows
				repeat with t in tabs of w
					set tTitle to ""
					set tURL to ""
					try
						set v to %s of t
						if v is not missing value then set tTitle to (v as text)
					end try
					try
						set v to URL of t
						if v is not missing value then set tURL to (v as text)
					end try
					if (tTitle contains kw) or (tURL contains kw) then
						set tLabel to tTitle
						if tLabel is "" then set tLabel to tURL
						close t
						return tLabel
					end if
				end repeat
			end repeat
		end ignoring
		return "__NOT_FOUND__"
	end tell
end run`, literal, literal, titleProp), true
}

func runOSAScriptWithOutput(ctx context.Context, args []string) (stdoutStr, stderrStr string, err error) {
	cmd := exec.CommandContext(ctx, "osascript", args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err = cmd.Run()
	return strings.TrimSpace(stdout.String()), strings.TrimSpace(stderr.String()), err
}

func closeFirefoxCurrentTab(ctx context.Context) (ExecOutcome, error) {
	if status, hint, detail := probeAccessibility(ctx); status == "denied" {
		errMsg := "关闭 Firefox 标签页失败：缺少辅助功能权限"
		if detail != "" {
			errMsg += "（" + detail + "）"
		}
		return ExecOutcome{PermissionHint: hint}, fmt.Errorf("%s", errMsg)
	}
	script := []string{
		"-e", `if not (application "Firefox" is running) then return "__NOT_RUNNING__"`,
		"-e", `tell application "Firefox" to activate`,
		"-e", "delay 0.2",
		"-e", `tell application "System Events" to keystroke "w" using command down`,
		"-e", `return "__OK__"`,
	}
	out, errText, err := runOSAScriptWithOutput(ctx, script)
	if err != nil {
		if outcome, pErr := tccPermissionError("关闭 Firefox 标签页失败", errText, "Firefox"); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("关闭 Firefox 当前标签页失败：%s", firstNonEmpty(errText, err.Error()))
	}
	if out == "__NOT_RUNNING__" {
		return ExecOutcome{}, fmt.Errorf("Firefox 当前未在运行")
	}
	return ExecOutcome{Message: "已向 Firefox 发送关闭当前标签页快捷键 (⌘W)"}, nil
}

func closeTabInBrowser(ctx context.Context, browserName, keyword string) (ExecOutcome, string, error) {
	kw := strings.TrimSpace(keyword)
	if browserName == "Firefox" {
		if kw != "" {
			return ExecOutcome{}, "unsupported", fmt.Errorf("Firefox 暂不支持按关键词查找并关闭标签页（未暴露 AppleScript 标签字典），请先切到目标标签页后说「关闭 Firefox 当前标签页」")
		}
		out, err := closeFirefoxCurrentTab(ctx)
		if err != nil {
			return out, "error", err
		}
		return out, "ok", nil
	}

	scriptSrc, ok := buildCloseTabScript(browserName, kw != "")
	if !ok {
		return ExecOutcome{}, "unsupported", fmt.Errorf("暂不支持关闭「%s」的标签页", browserName)
	}
	args := []string{"-e", scriptSrc}
	if kw != "" {
		args = append(args, "--", kw)
	}
	out, errText, err := runOSAScriptWithOutput(ctx, args)
	if err != nil {
		if outcome, pErr := tccPermissionError("关闭 "+browserName+" 标签页失败", errText, browserName); pErr != nil {
			return outcome, "permission", pErr
		}
		return ExecOutcome{}, "error", fmt.Errorf("关闭 %s 标签页失败：%s", browserName, firstNonEmpty(errText, err.Error()))
	}
	switch out {
	case "__NOT_RUNNING__":
		return ExecOutcome{}, "not_running", fmt.Errorf("%s 当前未在运行", browserName)
	case "__NO_WINDOW__":
		return ExecOutcome{}, "no_window", fmt.Errorf("%s 当前没有打开的窗口", browserName)
	case "__NOT_FOUND__":
		return ExecOutcome{}, "not_found", fmt.Errorf("未在 %s 中找到包含「%s」的标签页", browserName, kw)
	default:
		label := truncateRunes(strings.TrimSpace(out), 48)
		if label != "" {
			return ExecOutcome{Message: fmt.Sprintf("已关闭 %s 标签页「%s」", browserName, label)}, "ok", nil
		}
		return ExecOutcome{Message: fmt.Sprintf("已关闭 %s 当前标签页", browserName)}, "ok", nil
	}
}

func closeTab(targetBrowser, keyword string, allowedBrowsers []string) (ExecOutcome, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	kw := strings.TrimSpace(keyword)
	if targetBrowser != "" {
		out, _, err := closeTabInBrowser(ctx, targetBrowser, kw)
		return out, err
	}

	allowed := make(map[string]bool, len(allowedBrowsers))
	for _, b := range allowedBrowsers {
		allowed[b] = true
	}

	frontName, frontBid := detectFrontmostApp(ctx)
	frontBrowser := CanonicalBrowserForBundleOrName(frontBid, frontName)

	// Without a keyword, strictly act on the frontmost browser so we never close a hidden background tab.
	if kw == "" {
		if frontBrowser == "" {
			frontLabel := firstNonEmpty(frontName, "未知应用")
			return ExecOutcome{}, fmt.Errorf("当前前台应用是「%s」，不是支持的浏览器，请说明要关闭哪个浏览器（如 Chrome / Safari / Edge）的标签页", frontLabel)
		}
		if len(allowed) > 0 && !allowed[frontBrowser] {
			return ExecOutcome{}, fmt.Errorf("前台浏览器「%s」不在当前允许名单中", frontBrowser)
		}
		out, _, err := closeTabInBrowser(ctx, frontBrowser, "")
		return out, err
	}

	// With a keyword, search frontmost browser first, then other running allowed browsers.
	candidates := make([]string, 0, len(SupportedBrowsers))
	seen := make(map[string]bool)
	addCand := func(b string) {
		if b == "" || seen[b] {
			return
		}
		if len(allowed) > 0 && !allowed[b] {
			return
		}
		seen[b] = true
		candidates = append(candidates, b)
	}
	addCand(frontBrowser)
	for _, b := range detectRunningBrowsers(ctx) {
		addCand(b)
	}
	if len(candidates) == 0 {
		return ExecOutcome{}, fmt.Errorf("当前没有正在运行且被允许的浏览器")
	}

	var tried []string
	var lastPermOutcome ExecOutcome
	var lastPermErr error
	for _, b := range candidates {
		// Skip Firefox during implicit multi-browser keyword scan so we still search Chrome/Safari/Edge.
		if b == "Firefox" {
			continue
		}
		tried = append(tried, b)
		out, status, err := closeTabInBrowser(ctx, b, kw)
		if status == "ok" {
			return out, nil
		}
		if status == "permission" {
			lastPermOutcome = out
			lastPermErr = err
		}
	}
	if lastPermErr != nil {
		return lastPermOutcome, lastPermErr
	}
	if len(tried) == 0 {
		return ExecOutcome{}, fmt.Errorf("当前运行中的浏览器暂不支持按关键词查找并关闭标签页")
	}
	return ExecOutcome{}, fmt.Errorf("未在 %s 中找到包含「%s」的标签页", strings.Join(tried, " / "), kw)
}

func openURL(targetURL, rawBrowser string) (ExecOutcome, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()

	args := []string{}
	browserName := ""
	if strings.TrimSpace(rawBrowser) != "" {
		browserName = resolveInstalledApp(rawBrowser)
		args = append(args, "-a", browserName)
	}
	args = append(args, targetURL)

	cmd := exec.CommandContext(ctx, "open", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		errText := strings.TrimSpace(stderr.String())
		if errText == "" {
			errText = err.Error()
		}
		return ExecOutcome{}, fmt.Errorf("打开网页失败：%s", errText)
	}
	if browserName != "" {
		return ExecOutcome{Message: fmt.Sprintf("已在 %s 中打开网页", browserName)}, nil
	}
	return ExecOutcome{Message: "已在默认浏览器中打开网页"}, nil
}

func searchShortcutForApp(appName string) string {
	switch strings.ToLower(strings.TrimSpace(appName)) {
	case "feishu", "lark", "slack", "telegram":
		return "k"
	default:
		return "f"
	}
}

const (
	weChatBundleID      = "com.tencent.xinWeChat"
	weChatValDelimiter  = "<<AGYPET_VAL>>"
	weChatRowDelimiter  = "<<AGYPET_ROW>>"
	weChatColDelimiter  = "<<AGYPET_COL>>"
	weChatChatMinHeight = 40
	weChatSearchMaxH    = 36
	weChatHeaderMaxH    = 29
	weChatChatRowMinH   = 44
)

type weChatUIState struct {
	Frontmost     bool
	SearchEnabled bool
	FocusRole     string
	FocusHeight   int
	WindowCount   int
	PopupWindow   string // non-empty when WeChat opened a secondary popup such as "微信 (窗口)"
	HasSearchDrop bool   // true while WeChat's AXDialog search dropdown window is open
	Value         string
}

type weChatSearchRow struct {
	Title string
	X     int
	Y     int
	W     int
	H     int
}

type weChatRect struct {
	X int
	Y int
	W int
	H int
}

func (r weChatRect) containsPoint(x, y int) bool {
	if r.W <= 0 || r.H <= 0 {
		return true
	}
	return x >= r.X && x <= r.X+r.W && y >= r.Y && y <= r.Y+r.H
}

func parseWeChatSearchRows(raw string) (dialogRect weChatRect, rows []weChatSearchRow, hasDialog bool) {
	for _, chunk := range strings.Split(raw, weChatRowDelimiter) {
		chunk = strings.TrimSpace(chunk)
		if chunk == "" {
			continue
		}
		if strings.HasPrefix(chunk, "DIALOG=") {
			hasDialog = true
			var x, y, w, h int
			if _, err := fmt.Sscanf(strings.TrimPrefix(chunk, "DIALOG="), "%d,%d,%d,%d", &x, &y, &w, &h); err == nil {
				dialogRect = weChatRect{X: x, Y: y, W: w, H: h}
			}
			continue
		}
		parts := strings.Split(chunk, weChatColDelimiter)
		if len(parts) != 5 {
			continue
		}
		var x, y, w, h int
		if _, err := fmt.Sscanf(strings.TrimSpace(parts[1]), "%d", &x); err != nil {
			continue
		}
		if _, err := fmt.Sscanf(strings.TrimSpace(parts[2]), "%d", &y); err != nil {
			continue
		}
		if _, err := fmt.Sscanf(strings.TrimSpace(parts[3]), "%d", &w); err != nil {
			continue
		}
		if _, err := fmt.Sscanf(strings.TrimSpace(parts[4]), "%d", &h); err != nil {
			continue
		}
		rows = append(rows, weChatSearchRow{
			Title: strings.TrimSpace(parts[0]),
			X:     x,
			Y:     y,
			W:     w,
			H:     h,
		})
	}
	return dialogRect, rows, hasDialog
}

func isExcludedWeChatSection(section string) bool {
	switch strings.TrimSpace(section) {
	case "搜索网络结果", "聊天记录", "收藏", "小程序", "视频号", "搜一搜", "服务号动态", "表情", "朋友圈":
		return true
	default:
		return false
	}
}

func weChatSectionPriority(section string) int {
	switch strings.TrimSpace(section) {
	case "联系人":
		return 100
	case "最常使用", "最近使用", "最近聊天":
		return 90
	case "功能":
		return 85
	case "群聊":
		return 75
	case "公众号", "企业微信联系人", "服务号":
		return 60
	default:
		return 50
	}
}

// pickWeChatSearchRow chooses the best clickable chat row inside WeChat 4.1.0's AXDialog search list.
// It always ignores web-search suggestions ("搜索网络结果"), chat history, favorites, and 28-30px headers/footers.
func pickWeChatSearchRow(dialogRect weChatRect, rows []weChatSearchRow, recipient string, allowFallback bool) (row weChatSearchRow, section string, ok bool) {
	want := strings.ToLower(strings.TrimSpace(recipient))
	curSection := ""
	bestScore := -1
	for _, r := range rows {
		if r.H > 0 && r.H <= weChatHeaderMaxH && r.Title != "" {
			curSection = r.Title
			continue
		}
		if r.H < weChatChatRowMinH || r.W <= 0 || r.Title == "" {
			continue
		}
		if isExcludedWeChatSection(curSection) {
			continue
		}
		cx := r.X + r.W/2
		cy := r.Y + r.H/2
		if !dialogRect.containsPoint(cx, cy) {
			continue
		}
		secPri := weChatSectionPriority(curSection)
		titleLow := strings.ToLower(strings.TrimSpace(r.Title))
		matchScore := 0
		switch {
		case want != "" && titleLow == want:
			matchScore = 1000
		case want != "" && strings.HasPrefix(titleLow, want):
			matchScore = 220
		case want != "" && strings.Contains(titleLow, want):
			matchScore = 200
		case allowFallback && secPri >= 75:
			// Supports pinyin/phone/alias queries whose displayed name does not literally contain the query text.
			matchScore = 1
		default:
			continue
		}
		score := matchScore + secPri
		if score > bestScore {
			bestScore = score
			row = r
			section = curSection
			ok = true
		}
	}
	return row, section, ok
}

func parseWeChatStateOutput(raw string) (weChatUIState, bool) {
	if strings.TrimSpace(raw) == "" {
		return weChatUIState{}, false
	}
	meta := raw
	val := ""
	if idx := strings.Index(raw, weChatValDelimiter); idx >= 0 {
		meta = raw[:idx]
		val = raw[idx+len(weChatValDelimiter):]
		val = strings.TrimPrefix(val, "\n")
	}
	var st weChatUIState
	st.Value = val
	parsedAny := false
	for _, line := range strings.Split(meta, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		parsedAny = true
		switch strings.TrimSpace(k) {
		case "frontmost":
			st.Frontmost = strings.EqualFold(strings.TrimSpace(v), "true")
		case "searchEnabled":
			st.SearchEnabled = strings.EqualFold(strings.TrimSpace(v), "true")
		case "role":
			st.FocusRole = strings.TrimSpace(v)
		case "height":
			var h int
			if _, err := fmt.Sscanf(strings.TrimSpace(v), "%d", &h); err == nil {
				st.FocusHeight = h
			}
		case "wins":
			var n int
			if _, err := fmt.Sscanf(strings.TrimSpace(v), "%d", &n); err == nil {
				st.WindowCount = n
			}
		case "popup":
			st.PopupWindow = strings.TrimSpace(v)
		case "searchDrop":
			st.HasSearchDrop = strings.EqualFold(strings.TrimSpace(v), "true")
		}
	}
	return st, parsedAny
}

func (s weChatUIState) isChatInputFocused() bool {
	return s.Frontmost && s.FocusRole == "AXTextArea" && s.FocusHeight >= weChatChatMinHeight && !s.HasSearchDrop && s.PopupWindow == ""
}

func (s weChatUIState) isSearchBoxFocused() bool {
	return s.Frontmost && (s.FocusRole == "AXTextArea" || s.FocusRole == "AXTextField") && s.FocusHeight > 0 && s.FocusHeight <= weChatSearchMaxH
}

func normalizeLineEndings(s string) string {
	s = strings.ReplaceAll(s, "\r\n", "\n")
	s = strings.ReplaceAll(s, "\r", "\n")
	return s
}

func weChatMatchNeedle(message string) string {
	for _, line := range strings.Split(normalizeLineEndings(message), "\n") {
		if t := strings.TrimSpace(line); t != "" {
			return t
		}
	}
	return strings.TrimSpace(normalizeLineEndings(message))
}

func weChatInputContainsMessage(afterVal, beforeVal, message string) bool {
	normMsg := strings.TrimSpace(normalizeLineEndings(message))
	if normMsg == "" {
		return false
	}
	normAfter := normalizeLineEndings(afterVal)
	normBefore := normalizeLineEndings(beforeVal)
	if !strings.Contains(normAfter, normMsg) {
		return false
	}
	if normBefore == "" {
		return true
	}
	return len([]rune(normAfter)) > len([]rune(normBefore)) || normAfter != normBefore
}

func weChatInputClearedAfterSend(postVal, pastedVal, message string) bool {
	normPost := strings.TrimSpace(normalizeLineEndings(postVal))
	if normPost == "" {
		return true
	}
	normMsg := strings.TrimSpace(normalizeLineEndings(message))
	normPasted := strings.TrimSpace(normalizeLineEndings(pastedVal))
	return normMsg != "" && !strings.Contains(normPost, normMsg) && len([]rune(normPost)) < len([]rune(normPasted))
}

func openAppByBundleID(ctx context.Context, bundleID string) error {
	cmd := exec.CommandContext(ctx, "open", "-b", bundleID)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s", firstNonEmpty(strings.TrimSpace(stderr.String()), err.Error()))
	}
	return nil
}

var (
	execOSAScriptWithOutput = runOSAScriptWithOutput
	execOpenByBundleID      = openAppByBundleID
	execReadClipboard       = readClipboardText
	execWriteClipboard      = writeClipboardText
)

// weChatReadStateHandler provides shared AppleScript helpers for WeChat 4.1.0:
//   - readWeChatReadyState(): one-shot pre-flight check including menu bar Search availability
//   - readWeChatState(): fast loop state check without expensive menu bar traversal
const weChatReadStateHandler = `
on readWeChatReadyState()
	tell application "System Events"
		if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then
			return "frontmost=false" & linefeed & "searchEnabled=false" & linefeed & "wins=0"
		end if
		set p to first process whose bundle identifier is "com.tencent.xinWeChat"
		set isFront to false
		try
			set isFront to frontmost of p
		end try
		set searchEn to false
		try
			set searchEn to enabled of menu item "搜索" of menu 1 of menu bar item "编辑" of menu bar 1 of p
		on error
			try
				set searchEn to enabled of menu item "Search" of menu 1 of menu bar item "Edit" of menu bar 1 of p
			end try
		end try
		set winCnt to 0
		try
			set winCnt to count of windows of p
		end try
		return "frontmost=" & isFront & linefeed & "searchEnabled=" & searchEn & linefeed & "wins=" & winCnt
	end tell
end readWeChatReadyState

on readWeChatState()
	tell application "System Events"
		if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then
			return "frontmost=false" & linefeed & "wins=0"
		end if
		set p to first process whose bundle identifier is "com.tencent.xinWeChat"
		set isFront to false
		try
			set isFront to frontmost of p
		end try
		set focRole to ""
		set focHeight to 0
		set focVal to ""
		try
			set f to value of attribute "AXFocusedUIElement" of p
			try
				set focRole to role of f
			end try
			try
				set sz to size of f
				set focHeight to (item 2 of sz) as integer
			end try
			try
				set v to value of f
				if v is not missing value then set focVal to (v as text)
			end try
		end try
		set winCnt to 0
		set popupName to ""
		set hasDrop to false
		try
			set ws to windows of p
			set winCnt to count of ws
			repeat with w in ws
				set wn to ""
				set wsub to ""
				try
					set wn to name of w
				end try
				try
					set wsub to subrole of w as text
				end try
				if wsub is "AXDialog" then
					set hasDrop to true
				else if wn is not "" and wn is not "微信" and wn is not "WeChat" then
					if popupName is "" then set popupName to wn
				end if
			end repeat
		end try
		set isChatInput to (isFront and (focRole is "AXTextArea") and (focHeight >= 40) and (not hasDrop) and (popupName is ""))
		return "frontmost=" & isFront & linefeed & "role=" & focRole & linefeed & "height=" & focHeight & linefeed & "wins=" & winCnt & linefeed & "popup=" & popupName & linefeed & "searchDrop=" & hasDrop & linefeed & "chatInput=" & isChatInput & linefeed & "<<AGYPET_VAL>>" & linefeed & focVal
	end tell
end readWeChatState

on readWeChatFocusedValue()
	tell application "System Events"
		if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then return ""
		set p to first process whose bundle identifier is "com.tencent.xinWeChat"
		try
			set f to value of attribute "AXFocusedUIElement" of p
			set v to value of f
			if v is not missing value then return (v as text)
		end try
		return ""
	end tell
end readWeChatFocusedValue

on readWeChatFocusedHeight()
	tell application "System Events"
		if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then return 0
		set p to first process whose bundle identifier is "com.tencent.xinWeChat"
		try
			set f to value of attribute "AXFocusedUIElement" of p
			set r to role of f
			if r is "AXTextArea" or r is "AXTextField" then
				set sz to size of f
				return (item 2 of sz) as integer
			end if
		end try
		return 0
	end tell
end readWeChatFocusedHeight

on closeWeChatPopups()
	tell application "System Events"
		if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then return
		set p to first process whose bundle identifier is "com.tencent.xinWeChat"
		try
			repeat with w in windows of p
				set wn to ""
				set wsub to ""
				try
					set wn to name of w
				end try
				try
					set wsub to subrole of w as text
				end try
				if wsub is not "AXDialog" and wn is not "微信" and wn is not "WeChat" and wn is not "" then
					try
						click (first button of w whose subrole is "AXCloseButton")
					end try
				end if
			end repeat
		end try
	end tell
end closeWeChatPopups
`

const weChatReadyScript = weChatReadStateHandler + `
tell application "System Events"
	repeat 20 times
		if exists (first process whose bundle identifier is "com.tencent.xinWeChat") then
			set p to first process whose bundle identifier is "com.tencent.xinWeChat"
			try
				if not (frontmost of p) then set frontmost of p to true
			end try
			if (frontmost of p) and ((count of windows of p) > 0) then exit repeat
		end if
		delay 0.1
	end repeat
end tell
my closeWeChatPopups()
delay 0.12
return my readWeChatReadyState()
`

const weChatSearchPasteScript = weChatReadStateHandler + `
on run argv
	set wantRecip to item 1 of argv
	tell application "System Events"
		if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then
			return "__LOST_FOCUS__" & linefeed & my readWeChatState()
		end if
		set p to first process whose bundle identifier is "com.tencent.xinWeChat"
		if not (frontmost of p) then
			return "__LOST_FOCUS__" & linefeed & my readWeChatState()
		end if
		keystroke "f" using command down
		set searchFocused to false
		repeat 15 times
			delay 0.08
			set h to my readWeChatFocusedHeight()
			if h > 0 and h <= 36 then
				set searchFocused to true
				exit repeat
			end if
		end repeat
		if not searchFocused then
			key code 53
			return "__SEARCH_NOT_FOCUSED__" & linefeed & my readWeChatState()
		end if
		keystroke "a" using command down
		delay 0.05
		keystroke "v" using command down
		set pastedOK to false
		repeat 12 times
			delay 0.08
			set curVal to my readWeChatFocusedValue()
			if curVal contains wantRecip then
				set pastedOK to true
				exit repeat
			end if
		end repeat
		if not pastedOK then
			key code 53
			return "__SEARCH_PASTE_FAILED__" & linefeed & my readWeChatState()
		end if
		return "__SEARCH_PASTED__" & linefeed & my readWeChatState()
	end tell
end run
`

const weChatSearchRowsScript = `
on sanitizeCol(txt)
	if txt is missing value then return ""
	set s to txt as text
	set prevTID to AppleScript's text item delimiters
	set AppleScript's text item delimiters to {return, linefeed, "<<AGYPET_ROW>>", "<<AGYPET_COL>>"}
	set parts to text items of s
	set AppleScript's text item delimiters to " "
	set clean to parts as text
	set AppleScript's text item delimiters to prevTID
	return clean
end sanitizeCol

tell application "System Events"
	if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then
		return "__LOST_FOCUS__"
	end if
	set p to first process whose bundle identifier is "com.tencent.xinWeChat"
	if not (frontmost of p) then
		return "__LOST_FOCUS__"
	end if
	set dw to missing value
	repeat with w in windows of p
		set wsub to ""
		try
			set wsub to subrole of w as text
		end try
		if wsub is "AXDialog" then
			set dw to w
			exit repeat
		end if
	end repeat
	if dw is missing value then
		return "__NO_DIALOG_ROWS__"
	end if
	set ls to missing value
	try
		set ls to list 1 of dw
	end try
	if ls is missing value then
		return "__NO_DIALOG_ROWS__"
	end if
	set dp to {0, 0}
	set ds to {0, 0}
	try
		set dp to position of dw
		set ds to size of dw
	end try
	set out to "DIALOG=" & ((item 1 of dp) as integer) & "," & ((item 2 of dp) as integer) & "," & ((item 1 of ds) as integer) & "," & ((item 2 of ds) as integer)
	repeat with itEl in (UI elements of ls)
		set t to ""
		try
			set t to my sanitizeCol(title of itEl)
		end try
		try
			set ep to position of itEl
			set es to size of itEl
			set out to out & "<<AGYPET_ROW>>" & t & "<<AGYPET_COL>>" & ((item 1 of ep) as integer) & "<<AGYPET_COL>>" & ((item 2 of ep) as integer) & "<<AGYPET_COL>>" & ((item 1 of es) as integer) & "<<AGYPET_COL>>" & ((item 2 of es) as integer)
		end try
	end repeat
	return out
end tell
`

// weChatClickPointScript posts a real HID left click via CoreGraphics (JXA) so WeChat 4.1.0's
// Qt layer-3 AXDialog receives it reliably without requiring cgo or external binaries.
const weChatClickPointScript = `
ObjC.import("AppKit");
ObjC.import("CoreGraphics");
function run(argv) {
	const x = Number(argv[0]);
	const y = Number(argv[1]);
	if (!Number.isFinite(x) || !Number.isFinite(y)) {
		return "__BAD_COORDS__";
	}
	const app = $.NSWorkspace.sharedWorkspace.frontmostApplication;
	const bid = app ? ObjC.unwrap(app.bundleIdentifier) : "";
	if (bid !== "com.tencent.xinWeChat") {
		return "__LOST_FOCUS__";
	}
	const pt = { x: x, y: y };
	const move = $.CGEventCreateMouseEvent(null, $.kCGEventMouseMoved, pt, $.kCGMouseButtonLeft);
	const down = $.CGEventCreateMouseEvent(null, $.kCGEventLeftMouseDown, pt, $.kCGMouseButtonLeft);
	const up = $.CGEventCreateMouseEvent(null, $.kCGEventLeftMouseUp, pt, $.kCGMouseButtonLeft);
	$.CGEventPost($.kCGHIDEventTap, move);
	delay(0.03);
	$.CGEventPost($.kCGHIDEventTap, down);
	delay(0.03);
	$.CGEventPost($.kCGHIDEventTap, up);
	return "__CLICKED__";
}
`

const weChatFallbackEnterScript = weChatReadStateHandler + `
tell application "System Events"
	if not (exists (first process whose bundle identifier is "com.tencent.xinWeChat")) then
		return "__LOST_FOCUS__" & linefeed & my readWeChatState()
	end if
	set p to first process whose bundle identifier is "com.tencent.xinWeChat"
	if not (frontmost of p) then
		return "__LOST_FOCUS__" & linefeed & my readWeChatState()
	end if
	key code 36
	repeat 8 times
		delay 0.1
		set stateText to my readWeChatState()
		if (stateText does not contain ("popup=" & linefeed)) and (stateText contains "popup=") then
			my closeWeChatPopups()
			key code 53
			return "__CONTACT_NOT_FOUND__" & linefeed & stateText
		end if
		if stateText contains "frontmost=false" then
			return "__LOST_FOCUS__" & linefeed & stateText
		end if
		if stateText contains "chatInput=true" then
			return "__CHAT_READY__" & linefeed & stateText
		end if
	end repeat
	key code 53
	my closeWeChatPopups()
	return "__CHAT_NOT_FOCUSED__" & linefeed & my readWeChatState()
end tell
`

const weChatConfirmChatScript = weChatReadStateHandler + `
tell application "System Events"
	repeat 8 times
		set stateText to my readWeChatState()
		if (stateText does not contain ("popup=" & linefeed)) and (stateText contains "popup=") then
			my closeWeChatPopups()
			key code 53
			return "__CONTACT_NOT_FOUND__" & linefeed & stateText
		end if
		if stateText contains "frontmost=false" then
			return "__LOST_FOCUS__" & linefeed & stateText
		end if
		if stateText contains "chatInput=true" then
			return "__CHAT_READY__" & linefeed & stateText
		end if
		delay 0.1
	end repeat
	set stateText to my readWeChatState()
	if stateText contains "searchDrop=false" and stateText contains ("popup=" & linefeed) then
		try
			set p to first process whose bundle identifier is "com.tencent.xinWeChat"
			set mainWin to first window of p whose subrole is "AXStandardWindow"
			set outerSG to splitter group 1 of group 1 of mainWin
			set innerSG to splitter group 1 of group 2 of outerSG
			set rightSG to splitter group 1 of innerSG
			set ta to first text area of rightSG
			set tp to position of ta
			set ts to size of ta
			if (item 2 of ts) >= 40 then
				set cx to ((item 1 of tp) + ((item 1 of ts) div 2)) as integer
				set cy to ((item 2 of tp) + ((item 2 of ts) div 2)) as integer
				return "__NEED_FOCUS_CLICK__ " & cx & "," & cy & linefeed & stateText
			end if
		end try
	end if
	return "__CHAT_NOT_FOCUSED__" & linefeed & stateText
end tell
`

const weChatDismissSearchScript = weChatReadStateHandler + `
tell application "System Events"
	try
		key code 53
	end try
	my closeWeChatPopups()
end tell
`

const weChatPasteVerifyScript = weChatReadStateHandler + `
on run argv
	set wantNeedle to item 1 of argv
	tell application "System Events"
		set stateBefore to my readWeChatState()
		if stateBefore contains "frontmost=false" then return "__LOST_FOCUS__" & linefeed & stateBefore
		if stateBefore does not contain "chatInput=true" then return "__CHAT_NOT_FOCUSED__" & linefeed & stateBefore
		keystroke "v" using command down
		repeat 10 times
			delay 0.08
			set curVal to my readWeChatFocusedValue()
			if curVal contains wantNeedle then
				return "__PASTED__" & linefeed & my readWeChatState()
			end if
		end repeat
		return "__PASTE_TIMEOUT__" & linefeed & my readWeChatState()
	end tell
end run
`

const weChatSendVerifyScript = weChatReadStateHandler + `
on run argv
	set wantNeedle to item 1 of argv
	tell application "System Events"
		set stateBefore to my readWeChatState()
		if stateBefore contains "frontmost=false" then return "__LOST_FOCUS__" & linefeed & stateBefore
		if stateBefore does not contain "chatInput=true" then return "__CHAT_NOT_FOCUSED__" & linefeed & stateBefore
		key code 36
		repeat 10 times
			delay 0.08
			set curVal to my readWeChatFocusedValue()
			if curVal does not contain wantNeedle then
				return "__SENT__" & linefeed & my readWeChatState()
			end if
		end repeat
		return "__SEND_NOT_CLEARED__" & linefeed & my readWeChatState()
	end tell
end run
`

func weChatSleep(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}

func sendMessageViaWeChat(ctx context.Context, recipient, message string, autoSend bool) (ExecOutcome, error) {
	// Best-effort backup of existing plain-text clipboard; restored synchronously after send/verify finishes.
	prevClip, hasPrevClip := execReadClipboard()
	if hasPrevClip {
		defer func() {
			_ = execWriteClipboard(prevClip)
		}()
	}

	// Step 1: Bring WeChat (com.tencent.xinWeChat) to front quickly without slow AppleScript app-name resolution.
	if err := execOpenByBundleID(ctx, weChatBundleID); err != nil {
		if _, fallbackErr := openApp("WeChat"); fallbackErr != nil {
			return ExecOutcome{}, fallbackErr
		}
	}

	// Verify WeChat is frontmost, has an active window, and Search is available (not locked/logged out).
	readyOut, readyErrText, err := execOSAScriptWithOutput(ctx, []string{"-e", weChatReadyScript})
	if err != nil {
		if outcome, pErr := tccPermissionError("操作 WeChat 失败", readyErrText, "WeChat"); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("激活 WeChat 失败：%s", firstNonEmpty(readyErrText, err.Error()))
	}
	readyState, ok := parseWeChatStateOutput(readyOut)
	if !ok || !readyState.Frontmost || readyState.WindowCount == 0 {
		return ExecOutcome{}, fmt.Errorf("未能将 WeChat 主窗口切到前台，请确认微信已打开且未最小化或锁定")
	}
	if !readyState.SearchEnabled {
		return ExecOutcome{}, fmt.Errorf("WeChat 当前无法使用搜索功能（可能未登录或已锁定），请先解锁微信")
	}

	// Step 2: Put recipient into clipboard, focus search box (Cmd+F), paste recipient, and verify search text landed.
	if err := execWriteClipboard(recipient); err != nil {
		return ExecOutcome{}, fmt.Errorf("写入剪贴板失败：%w", err)
	}

	searchOut, searchErrText, err := execOSAScriptWithOutput(ctx, []string{"-e", weChatSearchPasteScript, "--", recipient})
	if err != nil {
		if outcome, pErr := tccPermissionError("操作 WeChat 失败", searchErrText, "WeChat"); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("在 WeChat 中搜索联系人「%s」失败：%s", recipient, firstNonEmpty(searchErrText, err.Error()))
	}
	searchTag, _, _ := strings.Cut(searchOut, "\n")
	switch strings.TrimSpace(searchTag) {
	case "__SEARCH_NOT_FOCUSED__":
		return ExecOutcome{}, fmt.Errorf("未能打开 WeChat 搜索框（⌘F 未聚焦到搜索栏），请确认微信处于主界面")
	case "__SEARCH_PASTE_FAILED__":
		return ExecOutcome{}, fmt.Errorf("未能在 WeChat 搜索框中输入联系人「%s」，请确认微信处于正常聊天界面", recipient)
	case "__LOST_FOCUS__":
		return ExecOutcome{}, fmt.Errorf("打开 WeChat 搜索框时焦点离开微信，已中止发送")
	}

	// Step 2b: Inspect WeChat 4.1.0 AXDialog rows and click the real contact/group/function row directly
	// via HID CGEvent so async "搜索网络结果" headers can never swallow Return or open a web-search popup.
	var (
		targetRow    weChatSearchRow
		foundRow     bool
		useEnterFall bool
	)
	for attempt := 0; attempt < 8; attempt++ {
		if !weChatSleep(ctx, 200*time.Millisecond) {
			return ExecOutcome{}, fmt.Errorf("在 WeChat 中搜索联系人「%s」超时，已中止发送", recipient)
		}
		rowsOut, rowsErrText, err := execOSAScriptWithOutput(ctx, []string{"-e", weChatSearchRowsScript})
		if err != nil {
			if outcome, pErr := tccPermissionError("读取 WeChat 搜索结果失败", rowsErrText, "WeChat"); pErr != nil {
				return outcome, pErr
			}
			return ExecOutcome{}, fmt.Errorf("读取 WeChat 搜索结果失败：%s", firstNonEmpty(rowsErrText, err.Error()))
		}
		trimmed := strings.TrimSpace(rowsOut)
		if trimmed == "__LOST_FOCUS__" {
			return ExecOutcome{}, fmt.Errorf("读取 WeChat 搜索结果时焦点离开微信，已中止发送")
		}
		if trimmed == "__NO_DIALOG_ROWS__" {
			// Older WeChat 3.x layouts may not expose an AXDialog list; fall back to verified Return.
			if attempt >= 2 {
				useEnterFall = true
				break
			}
			continue
		}
		dialogRect, rows, _ := parseWeChatSearchRows(trimmed)
		allowFallback := attempt >= 4
		if row, _, matched := pickWeChatSearchRow(dialogRect, rows, recipient, allowFallback); matched {
			targetRow = row
			foundRow = true
			break
		}
	}

	var chatState weChatUIState
	if useEnterFall {
		enterOut, enterErrText, err := execOSAScriptWithOutput(ctx, []string{"-e", weChatFallbackEnterScript})
		if err != nil {
			if outcome, pErr := tccPermissionError("操作 WeChat 失败", enterErrText, "WeChat"); pErr != nil {
				return outcome, pErr
			}
			return ExecOutcome{}, fmt.Errorf("在 WeChat 中打开联系人「%s」失败：%s", recipient, firstNonEmpty(enterErrText, err.Error()))
		}
		tag, rest, _ := strings.Cut(enterOut, "\n")
		chatState, _ = parseWeChatStateOutput(rest)
		switch strings.TrimSpace(tag) {
		case "__CONTACT_NOT_FOUND__":
			return ExecOutcome{}, fmt.Errorf("在 WeChat 中未找到联系人「%s」（弹出了查找窗口，请核对联系人备注名或同音字）", recipient)
		case "__LOST_FOCUS__":
			return ExecOutcome{}, fmt.Errorf("打开 WeChat 会话时焦点离开微信，已中止发送")
		case "__CHAT_READY__":
			if !chatState.isChatInputFocused() {
				return ExecOutcome{}, fmt.Errorf("未能确认 WeChat 已聚焦到「%s」的聊天输入框，已中止发送", recipient)
			}
		default:
			return ExecOutcome{}, fmt.Errorf("未能在 WeChat 中进入「%s」的聊天输入框（可能未匹配到该联系人），已中止发送", recipient)
		}
	} else {
		if !foundRow {
			_, _, _ = execOSAScriptWithOutput(ctx, []string{"-e", weChatDismissSearchScript})
			return ExecOutcome{}, fmt.Errorf("在 WeChat 中未找到联系人「%s」（仅出现网络搜索/聊天记录或无匹配会话，请核对备注名或同音字）", recipient)
		}
		cx := targetRow.X + targetRow.W/2
		cy := targetRow.Y + targetRow.H/2
		clickOut, clickErrText, err := execOSAScriptWithOutput(ctx, []string{
			"-l", "JavaScript", "-e", weChatClickPointScript, "--", fmt.Sprintf("%d", cx), fmt.Sprintf("%d", cy),
		})
		if err != nil {
			if outcome, pErr := tccPermissionError("点击 WeChat 搜索结果失败", clickErrText, "WeChat"); pErr != nil {
				return outcome, pErr
			}
			return ExecOutcome{}, fmt.Errorf("点击 WeChat 搜索结果「%s」失败：%s", targetRow.Title, firstNonEmpty(clickErrText, err.Error()))
		}
		if strings.TrimSpace(clickOut) == "__LOST_FOCUS__" {
			return ExecOutcome{}, fmt.Errorf("选择 WeChat 联系人时焦点离开微信，已中止发送")
		}
		if strings.TrimSpace(clickOut) != "__CLICKED__" {
			return ExecOutcome{}, fmt.Errorf("点击 WeChat 搜索结果「%s」失败：%s", targetRow.Title, firstNonEmpty(strings.TrimSpace(clickOut), "未知错误"))
		}

		// Step 2c: Confirm search dropdown closed and chat input is focused (clicking input box once if unfocused).
		confirmOut, confirmErrText, err := execOSAScriptWithOutput(ctx, []string{"-e", weChatConfirmChatScript})
		if err != nil {
			if outcome, pErr := tccPermissionError("确认 WeChat 输入框失败", confirmErrText, "WeChat"); pErr != nil {
				return outcome, pErr
			}
			return ExecOutcome{}, fmt.Errorf("确认 WeChat 聊天输入框失败：%s", firstNonEmpty(confirmErrText, err.Error()))
		}
		tag, rest, _ := strings.Cut(confirmOut, "\n")
		tag = strings.TrimSpace(tag)
		chatState, _ = parseWeChatStateOutput(rest)
		if strings.HasPrefix(tag, "__NEED_FOCUS_CLICK__ ") {
			var fx, fy int
			if _, scanErr := fmt.Sscanf(strings.TrimPrefix(tag, "__NEED_FOCUS_CLICK__ "), "%d,%d", &fx, &fy); scanErr == nil && fx > 0 && fy > 0 {
				_, _, _ = execOSAScriptWithOutput(ctx, []string{
					"-l", "JavaScript", "-e", weChatClickPointScript, "--", fmt.Sprintf("%d", fx), fmt.Sprintf("%d", fy),
				})
				confirmOut, confirmErrText, err = execOSAScriptWithOutput(ctx, []string{"-e", weChatConfirmChatScript})
				if err != nil {
					return ExecOutcome{}, fmt.Errorf("聚焦 WeChat 聊天输入框失败：%s", firstNonEmpty(confirmErrText, err.Error()))
				}
				tag, rest, _ = strings.Cut(confirmOut, "\n")
				tag = strings.TrimSpace(tag)
				chatState, _ = parseWeChatStateOutput(rest)
			}
		}
		switch tag {
		case "__CONTACT_NOT_FOUND__":
			return ExecOutcome{}, fmt.Errorf("在 WeChat 中未找到联系人「%s」（弹出了查找窗口，请核对联系人备注名或同音字）", recipient)
		case "__LOST_FOCUS__":
			return ExecOutcome{}, fmt.Errorf("打开 WeChat 会话时焦点离开微信，已中止发送")
		case "__CHAT_READY__":
			if !chatState.isChatInputFocused() {
				return ExecOutcome{}, fmt.Errorf("未能确认 WeChat 已聚焦到「%s」的聊天输入框，已中止发送", recipient)
			}
		default:
			_, _, _ = execOSAScriptWithOutput(ctx, []string{"-e", weChatDismissSearchScript})
			return ExecOutcome{}, fmt.Errorf("未能在 WeChat 中进入「%s」的聊天输入框，已中止发送", recipient)
		}
	}

	beforeDraft := chatState.Value

	// Step 3: Put message body into clipboard, paste into verified chat input, and verify the text actually landed.
	if err := execWriteClipboard(message); err != nil {
		return ExecOutcome{}, fmt.Errorf("写入消息到剪贴板失败：%w", err)
	}

	needle := weChatMatchNeedle(message)
	pasteOut, pasteErrText, err := execOSAScriptWithOutput(ctx, []string{"-e", weChatPasteVerifyScript, "--", needle})
	if err != nil {
		if outcome, pErr := tccPermissionError("向 WeChat 粘贴消息失败", pasteErrText, "WeChat"); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("向 WeChat 粘贴消息失败：%s", firstNonEmpty(pasteErrText, err.Error()))
	}
	pasteTag, pasteRest, _ := strings.Cut(pasteOut, "\n")
	pastedState, _ := parseWeChatStateOutput(pasteRest)
	switch strings.TrimSpace(pasteTag) {
	case "__LOST_FOCUS__":
		return ExecOutcome{}, fmt.Errorf("粘贴消息前 WeChat 失去前台焦点，已中止发送")
	case "__CHAT_NOT_FOCUSED__":
		return ExecOutcome{}, fmt.Errorf("粘贴消息前 WeChat 聊天输入框失去焦点，已中止发送")
	}
	if !weChatInputContainsMessage(pastedState.Value, beforeDraft, message) {
		return ExecOutcome{}, fmt.Errorf("向 WeChat 聊天输入框粘贴消息未生效（输入框未收到消息正文），已中止发送")
	}

	if !autoSend {
		return ExecOutcome{Message: fmt.Sprintf("已在 WeChat 的「%s」输入框填入草稿，请核对后回车发送", recipient)}, nil
	}

	// Step 4: Press Return and verify the chat input actually cleared so we never report false ok=true.
	sendOut, sendErrText, err := execOSAScriptWithOutput(ctx, []string{"-e", weChatSendVerifyScript, "--", needle})
	if err != nil {
		if outcome, pErr := tccPermissionError("向 WeChat 发送消息失败", sendErrText, "WeChat"); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("向 WeChat 发送消息失败：%s", firstNonEmpty(sendErrText, err.Error()))
	}
	sendTag, sendRest, _ := strings.Cut(sendOut, "\n")
	postSendState, _ := parseWeChatStateOutput(sendRest)
	switch strings.TrimSpace(sendTag) {
	case "__LOST_FOCUS__":
		return ExecOutcome{}, fmt.Errorf("发送前 WeChat 失去前台焦点，消息可能未发出")
	case "__CHAT_NOT_FOCUSED__":
		return ExecOutcome{}, fmt.Errorf("发送前 WeChat 聊天输入框失去焦点，消息可能未发出")
	}
	if postSendState.FocusRole != "AXTextArea" || !weChatInputClearedAfterSend(postSendState.Value, pastedState.Value, message) {
		return ExecOutcome{}, fmt.Errorf("已在 WeChat 输入框填入消息，但按回车后输入框未清空（消息未确认发出，请检查微信发送快捷键是否为 Enter 或手动发送）")
	}

	return ExecOutcome{Message: fmt.Sprintf("已通过 WeChat 向「%s」发送消息", recipient)}, nil
}

func sendMessage(rawApp, recipient, message string, autoSend bool) (ExecOutcome, error) {
	appName := resolveInstalledApp(rawApp)
	if strings.EqualFold(appName, "Messages") {
		return sendViaMessagesApp(recipient, message, autoSend)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 22*time.Second)
	defer cancel()

	// Pre-flight Accessibility before activating the app or touching the clipboard.
	if status, hint, detail := probeAccessibility(ctx); status == "denied" {
		errMsg := fmt.Sprintf("操作 %s 失败：缺少辅助功能权限", appName)
		if detail != "" {
			errMsg += "（" + detail + "）"
		}
		return ExecOutcome{PermissionHint: hint}, fmt.Errorf("%s", errMsg)
	}

	if strings.EqualFold(appName, "WeChat") {
		return sendMessageViaWeChat(ctx, recipient, message, autoSend)
	}

	// Best-effort backup of existing plain-text clipboard so sending a message doesn't clobber user copy state.
	prevClip, hasPrevClip := readClipboardText()

	// Step 1: Launch/activate target messaging app cleanly.
	if _, err := openApp(appName); err != nil {
		return ExecOutcome{}, err
	}
	time.Sleep(550 * time.Millisecond)

	// Step 2: Put recipient into clipboard using pbcopy (preserves full Unicode/CJK/emoji safely).
	if err := writeClipboardText(recipient); err != nil {
		return ExecOutcome{}, fmt.Errorf("写入剪贴板失败：%w", err)
	}

	shortcut := searchShortcutForApp(appName)
	// Step 3: Trigger in-app search, paste recipient, press Enter to open top matching chat.
	searchScript := []string{
		"-e", "on run argv",
		"-e", "set targetApp to item 1 of argv",
		"-e", "set searchKey to item 2 of argv",
		"-e", "tell application targetApp to activate",
		"-e", "delay 0.35",
		"-e", `tell application "System Events"`,
		"-e", "keystroke searchKey using command down",
		"-e", "delay 0.35",
		"-e", `keystroke "a" using command down`,
		"-e", `keystroke "v" using command down`,
		"-e", "delay 0.75",
		"-e", "key code 36",
		"-e", "end tell",
		"-e", "end run",
		"--", appName, shortcut,
	}
	if errText, err := runOSAScript(ctx, searchScript); err != nil {
		if hasPrevClip {
			_ = writeClipboardText(prevClip)
		}
		if outcome, pErr := tccPermissionError("操作 "+appName+" 失败", errText, appName); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("在 %s 中搜索联系人「%s」失败：%s", appName, recipient, firstNonEmpty(errText, err.Error()))
	}

	time.Sleep(550 * time.Millisecond)

	// Step 4: Put message body into clipboard and paste into active chat input.
	if err := writeClipboardText(message); err != nil {
		return ExecOutcome{}, fmt.Errorf("写入消息到剪贴板失败：%w", err)
	}

	autoSendFlag := "0"
	if autoSend {
		autoSendFlag = "1"
	}
	sendScript := []string{
		"-e", "on run argv",
		"-e", "set doSend to item 1 of argv",
		"-e", `tell application "System Events"`,
		"-e", `keystroke "v" using command down`,
		"-e", "delay 0.45",
		"-e", `if doSend is "1" then key code 36`,
		"-e", "end tell",
		"-e", "end run",
		"--", autoSendFlag,
	}
	if errText, err := runOSAScript(ctx, sendScript); err != nil {
		if hasPrevClip {
			_ = writeClipboardText(prevClip)
		}
		if outcome, pErr := tccPermissionError("向 "+appName+" 粘贴消息失败", errText, appName); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("向 %s 发送消息失败：%s", appName, firstNonEmpty(errText, err.Error()))
	}

	// Restore previous plain-text clipboard after app finishes reading pasteboard.
	if hasPrevClip {
		go func(old string) {
			time.Sleep(1200 * time.Millisecond)
			_ = writeClipboardText(old)
		}(prevClip)
	}

	if autoSend {
		return ExecOutcome{Message: fmt.Sprintf("已通过 %s 向「%s」发送消息", appName, recipient)}, nil
	}
	return ExecOutcome{Message: fmt.Sprintf("已在 %s 的「%s」输入框填入草稿，请核对后回车发送", appName, recipient)}, nil
}

func sendViaMessagesApp(recipient, message string, autoSend bool) (ExecOutcome, error) {
	if !autoSend {
		return ExecOutcome{}, fmt.Errorf("macOS「信息」原生接口不支持仅填入草稿，请改用微信/飞书或开启自动发送")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()

	// All parameters passed strictly via argv — zero string concatenation into AppleScript source.
	script := []string{
		"-e", "on run argv",
		"-e", "set targetHandle to item 1 of argv",
		"-e", "set msgBody to item 2 of argv",
		"-e", `tell application "Messages"`,
		"-e", "set targetService to 1st account whose service type = iMessage",
		"-e", "set targetBuddy to participant targetHandle of targetService",
		"-e", "send msgBody to targetBuddy",
		"-e", "end tell",
		"-e", "end run",
		"--", recipient, message,
	}
	if errText, err := runOSAScript(ctx, script); err != nil {
		if outcome, pErr := tccPermissionError("发送 iMessage 失败", errText, "Messages"); pErr != nil {
			return outcome, pErr
		}
		return ExecOutcome{}, fmt.Errorf("通过「信息」发送失败：%s（请确认收件人为有效的 iMessage 手机号或邮箱）", firstNonEmpty(errText, err.Error()))
	}
	return ExecOutcome{Message: fmt.Sprintf("已通过「信息」向「%s」发送消息", recipient)}, nil
}

func runOSAScript(ctx context.Context, args []string) (string, error) {
	cmd := exec.CommandContext(ctx, "osascript", args...)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	err := cmd.Run()
	return strings.TrimSpace(stderr.String()), err
}

func readClipboardText() (string, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "pbpaste").Output()
	if err != nil {
		return "", false
	}
	return string(out), true
}

func writeClipboardText(text string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "pbcopy")
	cmd.Stdin = strings.NewReader(text)
	return cmd.Run()
}

func tccPermissionError(prefix, stderr, appName string) (ExecOutcome, error) {
	hint := detectTCCPermissionHint(stderr, appName)
	if hint == "" {
		return ExecOutcome{}, nil
	}
	kind := classifyTCCPermissionKind(stderr)
	msg := fmt.Sprintf("%s：缺少%s", prefix, kind)
	if s := strings.TrimSpace(stderr); s != "" {
		msg += "（" + s + "）"
	}
	return ExecOutcome{PermissionHint: hint}, fmt.Errorf("%s", msg)
}

func classifyTCCPermissionKind(stderr string) string {
	lower := strings.ToLower(stderr)
	switch {
	case strings.Contains(stderr, "-1743"), strings.Contains(lower, "not authorized to send apple events"):
		return "自动化权限"
	case strings.Contains(stderr, "1002"), strings.Contains(lower, "not allowed to send keystrokes"), strings.Contains(lower, "not allowed assistive access"):
		return "辅助功能权限"
	default:
		return "辅助功能或自动化权限"
	}
}

func detectTCCPermissionHint(stderr, appName string) string {
	lower := strings.ToLower(stderr)
	switch {
	case strings.Contains(stderr, "-1743"), strings.Contains(lower, "not authorized to send apple events"):
		return fmt.Sprintf("请在「系统设置 → 隐私与安全性 → 自动化」中允许 AgyPet / agy-petd / 终端控制「%s」与「System Events」。", appName)
	case strings.Contains(stderr, "1002"), strings.Contains(lower, "not allowed to send keystrokes"), strings.Contains(lower, "not allowed assistive access"):
		return "请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 agy-petd（或启动它的终端 / Antigravity / AgyPet）。"
	default:
		return ""
	}
}

func probeAccessibility(ctx context.Context) (status, hint, detail string) {
	probeCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()

	cmd := exec.CommandContext(probeCtx, "osascript", "-e", `tell application "System Events" to return UI elements enabled`)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	err := cmd.Run()
	out := strings.TrimSpace(strings.ToLower(stdout.String()))
	errStr := strings.TrimSpace(stderr.String())
	if err == nil && out == "true" {
		return "granted", "", ""
	}
	if h := detectTCCPermissionHint(errStr, "System Events"); h != "" {
		return "denied", h, errStr
	}
	if out == "false" {
		return "denied", "请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 agy-petd（或启动它的终端 / Antigravity / AgyPet）。", "UI elements enabled = false"
	}
	return "unknown", firstNonEmpty(errStr, "未能确认辅助功能状态，请在「系统设置 → 隐私与安全性 → 辅助功能」中检查。"), errStr
}

func firstNonEmpty(a, b string) string {
	if strings.TrimSpace(a) != "" {
		return a
	}
	return b
}

func (e *darwinExecutor) CheckPermissions() PermissionReport {
	items := []PermissionItem{}
	status, hint, _ := probeAccessibility(context.Background())
	items = append(items, PermissionItem{
		Key:    "accessibility",
		Label:  "辅助功能（发消息模拟按键粘贴/回车）",
		Status: status,
		Hint:   hint,
	})

	items = append(items, PermissionItem{
		Key:    "open_app_and_url",
		Label:  "打开应用 / 浏览网页（open 命令）",
		Status: "granted",
		Hint:   "无需额外系统授权，开箱可用。",
	})

	items = append(items, PermissionItem{
		Key:    "automation",
		Label:  "自动化（退出应用 / 关闭浏览器标签页 / 发消息）",
		Status: "unknown",
		Hint:   "首次执行「关闭应用」「关闭标签页」或「发消息」时 macOS 会自动弹窗询问授权，可在「系统设置 → 隐私与安全性 → 自动化」中管理。",
	})

	summary := "基础控制就绪"
	for _, it := range items {
		if it.Key == "accessibility" && it.Status == "denied" {
			summary = "缺少「辅助功能」权限，发消息前请先在系统设置中勾选授权"
		}
	}

	return PermissionReport{
		Platform:    "darwin",
		Supported:   true,
		CheckedAt:   time.Now(),
		Items:       items,
		SummaryText: summary,
	}
}
