package control

import (
	"fmt"
	"regexp"
	"strings"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	MaxDesktopQueryRunes  = 200
	MaxDesktopHotkeyRunes = 64
	MaxDesktopOutputBytes = 32 * 1024
)

var (
	reDesktopCoords    = regexp.MustCompile(`^\d{1,5},\d{1,5}$`)
	reDesktopElementID = regexp.MustCompile(`^[A-Za-z0-9_:-]{1,64}$`)
	reDesktopHotkey    = regexp.MustCompile(`^[a-z0-9_+-]+(,[a-z0-9_+-]+)*$`)
)

// sensitiveDesktopApps are hard-blocked from BOTH Peekaboo read (screenshot/AX) and write
// so an autonomous agent can never read credentials or click security dialogs / AGY-Pet's own approval card.
var sensitiveDesktopApps = map[string]bool{
	"keychain access":     true,
	"钥匙串访问":               true,
	"passwords":           true,
	"密码":                  true,
	"1password":           true,
	"1password 7":         true,
	"bitwarden":           true,
	"keepassxc":           true,
	"dashlane":            true,
	"lastpass":            true,
	"enpass":              true,
	"vaultwarden":         true,
	"securityagent":       true,
	"coreservicesuiagent": true,
	"loginwindow":         true,
	"windowserver":        true,
}

func isSensitiveDesktopApp(rawApp, resolvedApp string) bool {
	if sensitiveDesktopApps[normalizeAppKey(rawApp)] || sensitiveDesktopApps[normalizeAppKey(resolvedApp)] {
		return true
	}
	for _, c := range AppCandidates(rawApp) {
		if sensitiveDesktopApps[normalizeAppKey(c)] {
			return true
		}
	}
	return false
}

// IsDesktopAction reports whether action is one of the 6 Peekaboo desktop control primitives.
func IsDesktopAction(action string) bool {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case ActionDesktopList, ActionDesktopSee, ActionDesktopClick, ActionDesktopType, ActionDesktopHotkey, ActionDesktopMenu:
		return true
	default:
		return false
	}
}

// IsDesktopWriteAction reports whether action mutates desktop UI state.
func IsDesktopWriteAction(action string) bool {
	switch strings.ToLower(strings.TrimSpace(action)) {
	case ActionDesktopClick, ActionDesktopType, ActionDesktopHotkey, ActionDesktopMenu:
		return true
	default:
		return false
	}
}

// EvaluateDesktop enforces opt-in toggle, sensitive/protected app blocks, allowlist/denylist,
// input validation, and read/write confirmation policy for Peekaboo desktop control requests.
func EvaluateDesktop(req DesktopRequest, cfg model.Config) Evaluation {
	act := strings.ToLower(strings.TrimSpace(req.Action))
	if !IsDesktopAction(act) {
		return Evaluation{
			Decision: PolicyDeny,
			Risk:     RiskHigh,
			Reason:   fmt.Sprintf("不支持的通用桌面控制动作：%q", req.Action),
			Summary:  "已拦截未知桌面控制动作",
			ToolName: "control_desktop_unknown",
		}
	}
	toolName := "control_" + act

	if !cfg.ControlEnabled {
		return Evaluation{
			Decision: PolicyDeny,
			Risk:     RiskMedium,
			Reason:   "电脑控制能力已在设置中心关闭",
			Summary:  "电脑控制已关闭",
			ToolName: toolName,
		}
	}
	if !cfg.ControlPeekabooEnabled {
		return Evaluation{
			Decision: PolicyDeny,
			Risk:     RiskMedium,
			Reason:   "Peekaboo 通用桌面控制未开启（请在「设置中心 → 电脑控制」手动启用实验性开关）",
			Summary:  "Peekaboo 通用桌面控制未开启",
			ToolName: toolName,
		}
	}

	isWrite := IsDesktopWriteAction(act)

	// Validate optional/required target app against sensitive list, protected list, and allow/deny lists.
	targetApp := ""
	if rawApp := strings.TrimSpace(req.App); rawApp != "" {
		if !IsSafeAppName(rawApp) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "目标应用名称包含非法字符",
				Summary:  "应用名校验失败",
				ToolName: toolName,
			}
		}
		targetApp = AppCandidates(rawApp)[0]
		if isSensitiveDesktopApp(rawApp, targetApp) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("出于凭证与系统安全保护，禁止通过 Peekaboo 访问敏感应用「%s」", targetApp),
				Summary:   fmt.Sprintf("已拦截访问敏感应用 %s", targetApp),
				ToolName:  toolName,
				TargetApp: targetApp,
			}
		}
		if isWrite && isProtectedApp(rawApp, targetApp) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("出于防自我点击与系统保护，禁止向「%s」发送桌面交互操作", targetApp),
				Summary:   fmt.Sprintf("已保护 %s 免受桌面点击/输入", targetApp),
				ToolName:  toolName,
				TargetApp: targetApp,
			}
		}
		if matchesAppList(cfg.ControlAppDenylist, rawApp, targetApp) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("应用「%s」在禁止名单中", targetApp),
				Summary:   fmt.Sprintf("已拦截受限应用 %s", targetApp),
				ToolName:  toolName,
				TargetApp: targetApp,
			}
		}
		if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, rawApp, targetApp) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskMedium,
				Reason:    fmt.Sprintf("应用「%s」不在允许名单中", targetApp),
				Summary:   fmt.Sprintf("已拦截非白名单应用 %s", targetApp),
				ToolName:  toolName,
				TargetApp: targetApp,
			}
		}
	}

	switch act {
	case ActionDesktopList:
		scope := strings.ToLower(strings.TrimSpace(req.Scope))
		if scope == "" {
			scope = "apps"
		}
		switch scope {
		case "apps", "windows", "screens", "menus":
		default:
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskMedium,
				Reason:   fmt.Sprintf("不支持的 desktop_list scope：%q（仅支持 apps | windows | screens | menus）", req.Scope),
				Summary:  "桌面枚举参数无效",
				ToolName: toolName,
			}
		}
		if (scope == "menus" || scope == "windows") && targetApp == "" {
			label := "应用菜单"
			if scope == "windows" {
				label = "应用窗口"
			}
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskMedium,
				Reason:   fmt.Sprintf("列出%s（scope=%s）必须指定目标 app", label, scope),
				Summary:  "缺少目标应用名",
				ToolName: toolName,
			}
		}
		pol := policyForAction(cfg, PolicyKeyDesktopRead)
		summary := fmt.Sprintf("读取桌面信息 (%s)", scope)
		if targetApp != "" {
			summary = fmt.Sprintf("读取 %s 的桌面信息 (%s)", targetApp, scope)
		}
		return Evaluation{
			Decision:  pol,
			Risk:      RiskLow,
			Summary:   summary,
			Detail:    fmt.Sprintf("动作: Peekaboo 只读枚举 (%s)\n目标应用: %s", scope, firstNonEmptyStr(targetApp, "全部")),
			ToolName:  toolName,
			TargetApp: targetApp,
		}

	case ActionDesktopSee:
		pol := policyForAction(cfg, PolicyKeyDesktopRead)
		modeLabel := "AX 元素树"
		if req.Annotate != nil && *req.Annotate {
			modeLabel = "截图+标注"
		}
		summary := "读取屏幕无障碍元素树 (Peekaboo see)"
		if targetApp != "" {
			summary = fmt.Sprintf("读取 %s 界面无障碍元素树", targetApp)
		}
		return Evaluation{
			Decision:  pol,
			Risk:      RiskLow,
			Summary:   summary,
			Detail:    fmt.Sprintf("动作: Peekaboo 界面观测 (see, %s)\n目标应用: %s", modeLabel, firstNonEmptyStr(targetApp, "当前屏幕/前台窗口")),
			ToolName:  toolName,
			TargetApp: targetApp,
		}

	case ActionDesktopClick:
		elemID := strings.TrimSpace(req.ElementID)
		query := strings.TrimSpace(req.Query)
		coords := strings.TrimSpace(req.Coords)
		snapID := strings.TrimSpace(req.SnapshotID)
		if elemID == "" && query == "" && coords == "" {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "desktop_click 必须提供 elementId、query 或 coords 之一",
				Summary:  "缺少点击目标",
				ToolName: toolName,
			}
		}
		if elemID != "" && !reDesktopElementID.MatchString(elemID) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "elementId 格式无效",
				Summary:  "点击元素 ID 无效",
				ToolName: toolName,
			}
		}
		if snapID != "" && !reDesktopElementID.MatchString(snapID) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "snapshotId 格式无效",
				Summary:  "快照 ID 无效",
				ToolName: toolName,
			}
		}
		if query != "" && (len([]rune(query)) > MaxDesktopQueryRunes || containsControlChar(query)) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "点击目标关键词过长或包含非法控制字符",
				Summary:  "点击目标校验失败",
				ToolName: toolName,
			}
		}
		if coords != "" && !reDesktopCoords.MatchString(coords) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "坐标 coords 格式无效（应为 \"x,y\" 非负整数）",
				Summary:  "点击坐标校验失败",
				ToolName: toolName,
			}
		}
		targetDesc := elemID
		if targetDesc == "" {
			targetDesc = query
		}
		if targetDesc == "" {
			targetDesc = "(" + coords + ")"
		}
		pol := policyForAction(cfg, PolicyKeyDesktopAct)
		appLabel := firstNonEmptyStr(targetApp, "前台窗口")
		return Evaluation{
			Decision:  pol,
			Risk:      RiskHigh,
			Summary:   fmt.Sprintf("在 %s 点击「%s」", appLabel, truncateRunes(targetDesc, 32)),
			Detail:    fmt.Sprintf("动作: Peekaboo 鼠标点击\n目标应用: %s\n点击目标: %s", appLabel, truncateRunes(targetDesc, 80)),
			ToolName:  toolName,
			TargetApp: targetApp,
		}

	case ActionDesktopType:
		text := req.Text
		if strings.TrimSpace(text) == "" || len([]rune(text)) > MaxMessageRunes || containsControlChar(text) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   fmt.Sprintf("输入文本为空、包含控制字符或超过 %d 字上限", MaxMessageRunes),
				Summary:  "输入文本校验失败",
				ToolName: toolName,
			}
		}
		pol := policyForAction(cfg, PolicyKeyDesktopAct)
		appLabel := firstNonEmptyStr(targetApp, "当前焦点输入框")
		return Evaluation{
			Decision:  pol,
			Risk:      RiskHigh,
			Summary:   fmt.Sprintf("向 %s 输入文本（%d 字）", appLabel, len([]rune(text))),
			Detail:    fmt.Sprintf("动作: Peekaboo 文本输入\n目标应用: %s\n清空原内容: %v\n内容预览: %s", appLabel, req.Clear, truncateRunes(text, 120)),
			ToolName:  toolName,
			TargetApp: targetApp,
		}

	case ActionDesktopHotkey:
		keys := strings.ToLower(strings.TrimSpace(req.Keys))
		if keys == "" || len(keys) > MaxDesktopHotkeyRunes || !reDesktopHotkey.MatchString(keys) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "快捷键 keys 格式无效（示例：\"cmd,shift,t\" 或 \"return\"）",
				Summary:  "快捷键校验失败",
				ToolName: toolName,
			}
		}
		pol := policyForAction(cfg, PolicyKeyDesktopAct)
		appLabel := firstNonEmptyStr(targetApp, "前台窗口")
		return Evaluation{
			Decision:  pol,
			Risk:      RiskHigh,
			Summary:   fmt.Sprintf("向 %s 发送快捷键 [%s]", appLabel, keys),
			Detail:    fmt.Sprintf("动作: Peekaboo 快捷键\n目标应用: %s\n按键组合: %s", appLabel, keys),
			ToolName:  toolName,
			TargetApp: targetApp,
		}

	case ActionDesktopMenu:
		if targetApp == "" {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "desktop_menu 必须指定目标应用 app",
				Summary:  "缺少目标应用名",
				ToolName: toolName,
			}
		}
		menuPath := strings.TrimSpace(req.MenuPath)
		if menuPath == "" || len([]rune(menuPath)) > MaxDesktopQueryRunes || containsControlChar(menuPath) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "菜单路径 menuPath 为空、过长或包含非法字符",
				Summary:  "菜单路径校验失败",
				ToolName: toolName,
			}
		}
		pol := policyForAction(cfg, PolicyKeyDesktopAct)
		return Evaluation{
			Decision:  pol,
			Risk:      RiskHigh,
			Summary:   fmt.Sprintf("点击 %s 菜单「%s」", targetApp, truncateRunes(menuPath, 36)),
			Detail:    fmt.Sprintf("动作: Peekaboo 菜单栏点击\n目标应用: %s\n菜单项: %s", targetApp, menuPath),
			ToolName:  toolName,
			TargetApp: targetApp,
		}
	}

	return Evaluation{
		Decision: PolicyDeny,
		Risk:     RiskHigh,
		Reason:   "未知桌面控制动作",
		ToolName: toolName,
	}
}

// peekabooAppArg maps localized/English names that break Peekaboo v4's strict
// observation selector check to their stable bundle identifier.
func peekabooAppArg(targetApp string) string {
	switch strings.ToLower(strings.TrimSpace(targetApp)) {
	case "system settings", "系统设置":
		return "com.apple.systempreferences"
	default:
		return targetApp
	}
}

// BuildPeekabooArgs builds argv for the native peekaboo CLI without invoking any shell.
func BuildPeekabooArgs(req DesktopRequest, targetApp string) ([]string, error) {
	act := strings.ToLower(strings.TrimSpace(req.Action))
	cliApp := peekabooAppArg(targetApp)
	switch act {
	case ActionDesktopList:
		scope := strings.ToLower(strings.TrimSpace(req.Scope))
		if scope == "" {
			scope = "apps"
		}
		switch scope {
		case "apps":
			return []string{"app", "list", "--json"}, nil
		case "windows":
			if cliApp == "" {
				return nil, fmt.Errorf("scope=windows 需要指定 app")
			}
			return []string{"window", "list", "--app", cliApp, "--json"}, nil
		case "screens":
			return []string{"screen", "list", "--json"}, nil
		case "menus":
			if cliApp == "" {
				return nil, fmt.Errorf("scope=menus 需要指定 app")
			}
			return []string{"menu", "list", "--app", cliApp, "--json"}, nil
		default:
			return nil, fmt.Errorf("不支持的 scope: %s", scope)
		}

	case ActionDesktopSee:
		args := []string{"see"}
		if cliApp != "" {
			args = append(args, "--app", cliApp)
		}
		// Default to fast AX-only tree mode (--tree --no-screenshot): avoids Peekaboo 4.9.x
		// screenshot+AX observation pipeline mismatches on Chrome and localized System Settings
		// while still returning valid snapshot_id + elem_* IDs for mutations.
		if req.Annotate != nil && *req.Annotate {
			args = append(args, "--annotate")
		} else {
			args = append(args, "--tree", "--no-screenshot")
		}
		return append(args, "--json"), nil

	case ActionDesktopClick:
		args := []string{"click"}
		if cliApp != "" {
			args = append(args, "--app", cliApp)
		}
		if snap := strings.TrimSpace(req.SnapshotID); snap != "" {
			args = append(args, "--snapshot", snap)
		}
		switch {
		case strings.TrimSpace(req.ElementID) != "":
			args = append(args, "--on", strings.TrimSpace(req.ElementID), "--json")
		case strings.TrimSpace(req.Coords) != "":
			args = append(args, "--at", strings.TrimSpace(req.Coords), "--json")
		case strings.TrimSpace(req.Query) != "":
			args = append(args, "--json", "--", strings.TrimSpace(req.Query))
		default:
			return nil, fmt.Errorf("desktop_click 缺少目标参数")
		}
		return args, nil

	case ActionDesktopType:
		args := []string{"type", "--text", req.Text}
		if cliApp != "" {
			args = append(args, "--app", cliApp)
		}
		if snap := strings.TrimSpace(req.SnapshotID); snap != "" {
			args = append(args, "--snapshot", snap)
		}
		if cliApp == "" && strings.TrimSpace(req.SnapshotID) == "" {
			args = append(args, "--foreground")
		}
		if req.Clear {
			args = append(args, "--clear")
		}
		return append(args, "--json"), nil

	case ActionDesktopHotkey:
		// Peekaboo v4 replaced `hotkey` with `press` using '+'-joined chords (e.g. cmd+shift+t).
		chord := strings.ReplaceAll(strings.ToLower(strings.TrimSpace(req.Keys)), ",", "+")
		args := []string{"press", "--key", chord}
		if cliApp != "" {
			args = append(args, "--app", cliApp)
		}
		if snap := strings.TrimSpace(req.SnapshotID); snap != "" {
			args = append(args, "--snapshot", snap)
		} else {
			args = append(args, "--foreground")
		}
		return append(args, "--json"), nil

	case ActionDesktopMenu:
		if cliApp == "" {
			return nil, fmt.Errorf("desktop_menu 需要指定 app")
		}
		menuPath := strings.TrimSpace(req.MenuPath)
		args := []string{"menu", "click", "--app", cliApp}
		if strings.Contains(menuPath, ">") {
			args = append(args, "--path", menuPath)
		} else {
			args = append(args, "--item", menuPath)
		}
		return append(args, "--json"), nil

	default:
		return nil, fmt.Errorf("不支持的桌面控制动作: %s", req.Action)
	}
}
