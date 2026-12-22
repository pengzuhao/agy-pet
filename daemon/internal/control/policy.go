package control

import (
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	MaxMessageRunes = 1000
	MaxQueryRunes   = 200
	MaxTabRunes     = 120
	MaxURLRunes     = 2048
	MaxAppNameRunes = 64
	MaxRecipRunes   = 80
)

// ProtectedApps are core macOS system processes and AGY-Pet itself; closing them is always blocked.
var protectedApps = map[string]bool{
	"finder":         true,
	"访达":             true,
	"loginwindow":    true,
	"windowserver":   true,
	"systemuiserver": true,
	"dock":           true,
	"launchd":        true,
	"kernel_task":    true,
	"agypet":         true,
	"agypetapp":      true,
	"agy-pet":        true,
	"agy-petd":       true,
}

// AppAlias maps common Chinese/English names to canonical macOS application names.
var appAliases = map[string][]string{
	"微信":       {"WeChat"},
	"wechat":   {"WeChat"},
	"企业微信":     {"企业微信", "WeCom"},
	"wecom":    {"WeCom", "企业微信"},
	"飞书":       {"Feishu", "Lark"},
	"feishu":   {"Feishu", "Lark"},
	"lark":     {"Lark", "Feishu"},
	"钉钉":       {"DingTalk"},
	"dingtalk": {"DingTalk"},
	"qq":       {"QQ"},
	"slack":    {"Slack"},
	"telegram": {"Telegram"},
	"信息":       {"Messages"},
	"短信":       {"Messages"},
	"imessage": {"Messages"},
	"messages": {"Messages"},
	"safari":   {"Safari"},
	"浏览器":      {"Safari"},
	"chrome":   {"Google Chrome"},
	"谷歌浏览器":    {"Google Chrome"},
	"google chrome": {"Google Chrome"},
	"edge":           {"Microsoft Edge"},
	"microsoft edge": {"Microsoft Edge"},
	"brave":          {"Brave Browser"},
	"brave browser":  {"Brave Browser"},
	"chromium":       {"Chromium"},
	"firefox":        {"Firefox"},
	"arc":            {"Arc"},
	"备忘录":      {"Notes"},
	"notes":    {"Notes"},
	"日历":       {"Calendar"},
	"calendar": {"Calendar"},
	"提醒事项":     {"Reminders"},
	"邮件":       {"Mail"},
	"mail":     {"Mail"},
	"计算器":      {"Calculator"},
	"终端":       {"Terminal"},
	"terminal": {"Terminal"},
	"iterm":    {"iTerm"},
	"iterm2":   {"iTerm"},
	"访达":       {"Finder"},
	"finder":   {"Finder"},
	"系统设置":     {"System Settings"},
	"设置":       {"System Settings"},
	"音乐":       {"Music"},
	"网易云音乐":    {"NetEaseMusic"},
	"网易云":      {"NetEaseMusic"},
	"qq音乐":     {"QQMusic"},
	"vscode":   {"Visual Studio Code"},
	"vs code":  {"Visual Studio Code"},
	"cursor":   {"Cursor"},
	"antigravity": {"Antigravity"},
	"notion":   {"Notion"},
	"obsidian": {"Obsidian"},
	"xcode":    {"Xcode"},
	"腾讯会议":     {"TencentMeeting"},
	"zoom":     {"zoom.us"},
}

// SupportedMessagingApps lists messaging apps supported by send_message.
var SupportedMessagingApps = []string{
	"WeChat", "Feishu", "Lark", "DingTalk", "WeCom", "QQ", "Slack", "Telegram", "Messages",
}

// SupportedBrowsers lists macOS browsers supported by close_tab.
var SupportedBrowsers = []string{
	"Google Chrome", "Safari", "Microsoft Edge", "Brave Browser", "Arc", "Chromium", "Firefox",
}

var browserBundleIDs = map[string]string{
	"com.google.chrome":          "Google Chrome",
	"com.apple.safari":           "Safari",
	"com.microsoft.edgemac":      "Microsoft Edge",
	"com.brave.browser":          "Brave Browser",
	"company.thebrowser.browser": "Arc",
	"org.chromium.chromium":      "Chromium",
	"org.mozilla.firefox":        "Firefox",
}

var browserDisplayNames = map[string]string{
	"google chrome":  "Google Chrome",
	"safari":         "Safari",
	"safari浏览器":      "Safari",
	"microsoft edge": "Microsoft Edge",
	"brave browser":  "Brave Browser",
	"arc":            "Arc",
	"chromium":       "Chromium",
	"firefox":        "Firefox",
}

// CanonicalBrowserForBundleOrName resolves an exact browser bundle ID or display name.
func CanonicalBrowserForBundleOrName(bundleID, displayName string) string {
	if b, ok := browserBundleIDs[strings.ToLower(strings.TrimSpace(bundleID))]; ok {
		return b
	}
	if b, ok := browserDisplayNames[strings.ToLower(strings.TrimSpace(displayName))]; ok {
		return b
	}
	return ""
}

// IsSupportedBrowser reports whether app matches one of SupportedBrowsers.
func IsSupportedBrowser(app string) bool {
	for _, c := range AppCandidates(app) {
		for _, b := range SupportedBrowsers {
			if strings.EqualFold(c, b) {
				return true
			}
		}
	}
	return false
}

func allowedBrowsersForConfig(cfg model.Config) []string {
	out := make([]string, 0, len(SupportedBrowsers))
	for _, b := range SupportedBrowsers {
		if matchesAppList(cfg.ControlAppDenylist, b, b) {
			continue
		}
		if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, b, b) {
			continue
		}
		out = append(out, b)
	}
	return out
}

// RateLimiter tracks recent send_message timestamps in a sliding 1-minute window.
type RateLimiter struct {
	mu     sync.Mutex
	events []time.Time
	nowFn  func() time.Time
}

// NewRateLimiter creates a RateLimiter using time.Now (or custom clock in tests).
func NewRateLimiter(nowFn func() time.Time) *RateLimiter {
	if nowFn == nil {
		nowFn = time.Now
	}
	return &RateLimiter{nowFn: nowFn}
}

// AllowAndRecord returns true if a send_message call is allowed under limitPerMin and records it.
func (r *RateLimiter) AllowAndRecord(limitPerMin int) bool {
	if r == nil {
		return true
	}
	if limitPerMin <= 0 {
		limitPerMin = 6
	}
	now := r.nowFn()
	cutoff := now.Add(-1 * time.Minute)
	r.mu.Lock()
	defer r.mu.Unlock()

	kept := r.events[:0]
	for _, ts := range r.events {
		if ts.After(cutoff) {
			kept = append(kept, ts)
		}
	}
	r.events = kept
	if len(r.events) >= limitPerMin {
		return false
	}
	r.events = append(r.events, now)
	return true
}

// AppCandidates returns canonical macOS app name candidates for raw input.
func AppCandidates(raw string) []string {
	cleaned := strings.TrimSpace(raw)
	if cleaned == "" {
		return nil
	}
	if list, ok := appAliases[strings.ToLower(cleaned)]; ok {
		out := make([]string, len(list))
		copy(out, list)
		return out
	}
	return []string{cleaned}
}

// IsSafeAppName checks that an app name contains no path traversal, separators, or control chars.
func IsSafeAppName(name string) bool {
	name = strings.TrimSpace(name)
	if name == "" || len([]rune(name)) > MaxAppNameRunes {
		return false
	}
	if strings.Contains(name, "..") || strings.ContainsAny(name, `/\:`+"\"'`$;|&<>") {
		return false
	}
	for _, r := range name {
		if unicode.IsControl(r) {
			return false
		}
	}
	return true
}

// NormalizeSearchURL builds a safe https search URL for the requested engine.
func NormalizeSearchURL(query, engine string) (string, string, error) {
	q := strings.TrimSpace(query)
	if q == "" {
		return "", "", fmt.Errorf("搜索关键词不能为空")
	}
	if len([]rune(q)) > MaxQueryRunes {
		return "", "", fmt.Errorf("搜索关键词过长（最多 %d 字）", MaxQueryRunes)
	}
	for _, r := range q {
		if unicode.IsControl(r) {
			return "", "", fmt.Errorf("搜索关键词包含非法控制字符")
		}
	}
	eng := strings.ToLower(strings.TrimSpace(engine))
	esc := url.QueryEscape(q)
	switch eng {
	case "", "google", "谷歌":
		return "https://www.google.com/search?q=" + esc, "Google", nil
	case "bing", "必应":
		return "https://www.bing.com/search?q=" + esc, "Bing", nil
	case "baidu", "百度":
		return "https://www.baidu.com/s?wd=" + esc, "百度", nil
	case "github":
		return "https://github.com/search?q=" + esc, "GitHub", nil
	default:
		return "https://www.google.com/search?q=" + esc, "Google", nil
	}
}

// ValidateHTTPURL parses and verifies that raw is strictly http:// or https:// with a non-empty host.
func ValidateHTTPURL(raw string) (*url.URL, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, fmt.Errorf("网址不能为空")
	}
	if len([]rune(trimmed)) > MaxURLRunes {
		return nil, fmt.Errorf("网址过长")
	}
	for _, r := range trimmed {
		if unicode.IsControl(r) || unicode.IsSpace(r) {
			return nil, fmt.Errorf("网址包含非法空白或控制字符")
		}
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return nil, fmt.Errorf("网址格式无效：%w", err)
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "http" && scheme != "https" {
		return nil, fmt.Errorf("仅允许打开 http:// 或 https:// 网址（已拦截 %s:）", u.Scheme)
	}
	if u.Host == "" || u.Hostname() == "" {
		return nil, fmt.Errorf("网址缺少有效域名")
	}
	return u, nil
}

func normalizeAppKey(s string) string {
	return strings.ToLower(strings.TrimSpace(s))
}

func matchesAppList(list []string, rawApp, resolvedApp string) bool {
	if len(list) == 0 {
		return false
	}
	rawKey := normalizeAppKey(rawApp)
	resKey := normalizeAppKey(resolvedApp)
	rawCands := AppCandidates(rawApp)
	for _, item := range list {
		ik := normalizeAppKey(item)
		if ik == "" {
			continue
		}
		if ik == rawKey || ik == resKey {
			return true
		}
		for _, cand := range rawCands {
			if ik == normalizeAppKey(cand) {
				return true
			}
		}
		for _, cand := range AppCandidates(item) {
			ck := normalizeAppKey(cand)
			if ck == rawKey || ck == resKey {
				return true
			}
		}
	}
	return false
}

func isProtectedApp(rawApp, resolvedApp string) bool {
	if protectedApps[normalizeAppKey(rawApp)] || protectedApps[normalizeAppKey(resolvedApp)] {
		return true
	}
	for _, c := range AppCandidates(rawApp) {
		if protectedApps[normalizeAppKey(c)] {
			return true
		}
	}
	return false
}

func matchesDomainDenylist(host string, denylist []string) (string, bool) {
	h := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(host), "."))
	for _, entry := range denylist {
		d := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(entry), "."))
		d = strings.TrimPrefix(d, "http://")
		d = strings.TrimPrefix(d, "https://")
		if idx := strings.IndexByte(d, '/'); idx >= 0 {
			d = d[:idx]
		}
		d = strings.TrimPrefix(d, "*.")
		if d == "" {
			continue
		}
		if h == d || strings.HasSuffix(h, "."+d) {
			return d, true
		}
	}
	return "", false
}

func policyForAction(cfg model.Config, actionType string) string {
	if cfg.ControlPolicies != nil {
		if raw, ok := cfg.ControlPolicies[actionType]; ok {
			p := strings.ToLower(strings.TrimSpace(raw))
			if ValidPolicy(p) {
				return p
			}
		}
	}
	if def, ok := model.DefaultControlPolicies()[actionType]; ok {
		return def
	}
	// Fail-safe default for unknown/missing entries: require explicit confirmation.
	return PolicyConfirm
}

func isSupportedMessagingApp(app string) bool {
	for _, c := range AppCandidates(app) {
		for _, s := range SupportedMessagingApps {
			if strings.EqualFold(c, s) {
				return true
			}
		}
	}
	return false
}

// Evaluate applies all hard safety invariants and user-configurable policies to an Action.
func Evaluate(action Action, cfg model.Config, limiter *RateLimiter) Evaluation {
	action.Type = strings.ToLower(strings.TrimSpace(action.Type))
	if !ValidActionType(action.Type) {
		return Evaluation{
			Decision: PolicyDeny,
			Risk:     RiskHigh,
			Reason:   fmt.Sprintf("不支持的电脑控制动作：%q", action.Type),
			Summary:  "已拦截未知控制动作",
			ToolName: "control_unknown",
		}
	}

	if !cfg.ControlEnabled {
		return Evaluation{
			Decision: PolicyDeny,
			Risk:     RiskMedium,
			Reason:   "电脑控制能力已在设置中心关闭",
			Summary:  "电脑控制已关闭",
			ToolName: "control_" + action.Type,
		}
	}

	switch action.Type {
	case ActionOpenApp:
		rawApp := strings.TrimSpace(action.App)
		if !IsSafeAppName(rawApp) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "应用名称为空或包含非法字符",
				Summary:  "应用名校验失败",
				ToolName: "control_open_app",
			}
		}
		cands := AppCandidates(rawApp)
		target := cands[0]
		if matchesAppList(cfg.ControlAppDenylist, rawApp, target) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("应用「%s」在禁止名单中", target),
				Summary:   fmt.Sprintf("已拦截打开受限应用 %s", target),
				ToolName:  "control_open_app",
				TargetApp: target,
			}
		}
		if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, rawApp, target) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskMedium,
				Reason:    fmt.Sprintf("应用「%s」不在允许名单中", target),
				Summary:   fmt.Sprintf("已拦截非白名单应用 %s", target),
				ToolName:  "control_open_app",
				TargetApp: target,
			}
		}
		pol := policyForAction(cfg, ActionOpenApp)
		return Evaluation{
			Decision:  pol,
			Risk:      RiskLow,
			Summary:   fmt.Sprintf("打开应用：%s", target),
			Detail:    fmt.Sprintf("动作: 打开应用 (open -a)\n目标应用: %s", target),
			ToolName:  "control_open_app",
			TargetApp: target,
		}

	case ActionCloseApp:
		rawApp := strings.TrimSpace(action.App)
		if !IsSafeAppName(rawApp) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "应用名称为空或包含非法字符",
				Summary:  "应用名校验失败",
				ToolName: "control_close_app",
			}
		}
		cands := AppCandidates(rawApp)
		target := cands[0]
		if isProtectedApp(rawApp, target) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("出于安全保护，禁止关闭系统核心或桌宠自身进程「%s」", target),
				Summary:   fmt.Sprintf("已保护 %s 不被关闭", target),
				ToolName:  "control_close_app",
				TargetApp: target,
			}
		}
		if matchesAppList(cfg.ControlAppDenylist, rawApp, target) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("应用「%s」在禁止名单中", target),
				Summary:   fmt.Sprintf("已拦截关闭受限应用 %s", target),
				ToolName:  "control_close_app",
				TargetApp: target,
			}
		}
		if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, rawApp, target) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskMedium,
				Reason:    fmt.Sprintf("应用「%s」不在允许名单中", target),
				Summary:   fmt.Sprintf("已拦截非白名单应用 %s", target),
				ToolName:  "control_close_app",
				TargetApp: target,
			}
		}
		pol := policyForAction(cfg, ActionCloseApp)
		return Evaluation{
			Decision:  pol,
			Risk:      RiskMedium,
			Summary:   fmt.Sprintf("退出应用：%s（可能会丢失未保存内容）", target),
			Detail:    fmt.Sprintf("动作: 优雅退出应用 (AppleScript quit)\n目标应用: %s", target),
			ToolName:  "control_close_app",
			TargetApp: target,
		}

	case ActionCloseTab:
		tabKw := strings.TrimSpace(action.Tab)
		if len([]rune(tabKw)) > MaxTabRunes || containsControlChar(tabKw) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskMedium,
				Reason:   fmt.Sprintf("标签页关键词过长（最多 %d 字）或包含非法控制字符", MaxTabRunes),
				Summary:  "标签页关键词校验失败",
				ToolName: "control_close_tab",
			}
		}
		targetBrowser := ""
		var allowedBrowsers []string
		if rawApp := strings.TrimSpace(action.App); rawApp != "" {
			if !IsSafeAppName(rawApp) {
				return Evaluation{
					Decision: PolicyDeny,
					Risk:     RiskHigh,
					Reason:   "浏览器名称包含非法字符",
					Summary:  "浏览器名校验失败",
					ToolName: "control_close_tab",
				}
			}
			targetBrowser = AppCandidates(rawApp)[0]
			if !IsSupportedBrowser(rawApp) {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskHigh,
					Reason:    fmt.Sprintf("暂不支持关闭「%s」的标签页（支持：%s）", targetBrowser, strings.Join(SupportedBrowsers, " / ")),
					Summary:   fmt.Sprintf("不支持的浏览器 %s", targetBrowser),
					ToolName:  "control_close_tab",
					TargetApp: targetBrowser,
				}
			}
			if matchesAppList(cfg.ControlAppDenylist, rawApp, targetBrowser) {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskHigh,
					Reason:    fmt.Sprintf("浏览器「%s」在禁止名单中", targetBrowser),
					Summary:   fmt.Sprintf("已拦截受限浏览器 %s", targetBrowser),
					ToolName:  "control_close_tab",
					TargetApp: targetBrowser,
				}
			}
			if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, rawApp, targetBrowser) {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskMedium,
					Reason:    fmt.Sprintf("浏览器「%s」不在允许名单中", targetBrowser),
					Summary:   fmt.Sprintf("已拦截非白名单浏览器 %s", targetBrowser),
					ToolName:  "control_close_tab",
					TargetApp: targetBrowser,
				}
			}
			allowedBrowsers = []string{targetBrowser}
		} else {
			allowedBrowsers = allowedBrowsersForConfig(cfg)
			if len(allowedBrowsers) == 0 {
				return Evaluation{
					Decision: PolicyDeny,
					Risk:     RiskMedium,
					Reason:   "当前允许/禁止名单下没有可操作标签页的浏览器",
					Summary:  "已拦截关闭标签页",
					ToolName: "control_close_tab",
				}
			}
		}
		pol := policyForAction(cfg, ActionCloseTab)
		browserLabel := targetBrowser
		if browserLabel == "" {
			browserLabel = "前台/运行中浏览器"
		}
		summary := fmt.Sprintf("关闭 %s 当前标签页", browserLabel)
		detail := fmt.Sprintf("动作: 关闭单个标签页 (当前活动标签页)\n目标浏览器: %s", browserLabel)
		if tabKw != "" {
			shortKw := truncateRunes(tabKw, 32)
			summary = fmt.Sprintf("关闭 %s 包含「%s」的标签页", browserLabel, shortKw)
			detail = fmt.Sprintf("动作: 关闭匹配标签页 (标题/URL 包含关键词)\n目标浏览器: %s\n关键词: %s", browserLabel, tabKw)
		}
		return Evaluation{
			Decision:        pol,
			Risk:            RiskMedium,
			Summary:         summary,
			Detail:          detail,
			ToolName:        "control_close_tab",
			TargetApp:       targetBrowser,
			AllowedBrowsers: allowedBrowsers,
		}

	case ActionOpenURL:
		u, err := ValidateHTTPURL(action.URL)
		if err != nil {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   err.Error(),
				Summary:  "已拦截不安全网址",
				ToolName: "control_open_url",
			}
		}
		if blocked, hit := matchesDomainDenylist(u.Hostname(), cfg.ControlDomainDenylist); hit {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("域名「%s」在禁止名单中", blocked),
				Summary:   fmt.Sprintf("已拦截受限域名 %s", u.Hostname()),
				ToolName:  "control_open_url",
				TargetURL: u.String(),
			}
		}
		targetBrowser := ""
		if rawApp := strings.TrimSpace(action.App); rawApp != "" {
			if !IsSafeAppName(rawApp) {
				return Evaluation{
					Decision: PolicyDeny,
					Risk:     RiskHigh,
					Reason:   "浏览器名称包含非法字符",
					Summary:  "浏览器名校验失败",
					ToolName: "control_open_url",
				}
			}
			targetBrowser = AppCandidates(rawApp)[0]
			if matchesAppList(cfg.ControlAppDenylist, rawApp, targetBrowser) {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskHigh,
					Reason:    fmt.Sprintf("浏览器「%s」在禁止名单中", targetBrowser),
					Summary:   fmt.Sprintf("已拦截受限浏览器 %s", targetBrowser),
					ToolName:  "control_open_url",
					TargetApp: targetBrowser,
					TargetURL: u.String(),
				}
			}
			if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, rawApp, targetBrowser) {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskMedium,
					Reason:    fmt.Sprintf("浏览器「%s」不在允许名单中", targetBrowser),
					Summary:   fmt.Sprintf("已拦截非白名单浏览器 %s", targetBrowser),
					ToolName:  "control_open_url",
					TargetApp: targetBrowser,
					TargetURL: u.String(),
				}
			}
		}
		pol := policyForAction(cfg, ActionOpenURL)
		detail := fmt.Sprintf("动作: 打开网页\n网址: %s", u.String())
		if targetBrowser != "" {
			detail += fmt.Sprintf("\n浏览器: %s", targetBrowser)
		}
		return Evaluation{
			Decision:  pol,
			Risk:      RiskLow,
			Summary:   fmt.Sprintf("打开网页：%s", u.Hostname()),
			Detail:    detail,
			ToolName:  "control_open_url",
			TargetApp: targetBrowser,
			TargetURL: u.String(),
		}

	case ActionWebSearch:
		searchURL, engineLabel, err := NormalizeSearchURL(action.Query, action.Engine)
		if err != nil {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskMedium,
				Reason:   err.Error(),
				Summary:  "搜索参数无效",
				ToolName: "control_web_search",
			}
		}
		u, _ := url.Parse(searchURL)
		if u != nil {
			if blocked, hit := matchesDomainDenylist(u.Hostname(), cfg.ControlDomainDenylist); hit {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskHigh,
					Reason:    fmt.Sprintf("搜索引擎域名「%s」在禁止名单中", blocked),
					Summary:   fmt.Sprintf("已拦截搜索引擎 %s", engineLabel),
					ToolName:  "control_web_search",
					TargetURL: searchURL,
				}
			}
		}
		targetBrowser := ""
		if rawApp := strings.TrimSpace(action.App); rawApp != "" {
			if !IsSafeAppName(rawApp) {
				return Evaluation{
					Decision: PolicyDeny,
					Risk:     RiskHigh,
					Reason:   "浏览器名称包含非法字符",
					Summary:  "浏览器名校验失败",
					ToolName: "control_web_search",
				}
			}
			targetBrowser = AppCandidates(rawApp)[0]
			if matchesAppList(cfg.ControlAppDenylist, rawApp, targetBrowser) {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskHigh,
					Reason:    fmt.Sprintf("浏览器「%s」在禁止名单中", targetBrowser),
					Summary:   fmt.Sprintf("已拦截受限浏览器 %s", targetBrowser),
					ToolName:  "control_web_search",
					TargetApp: targetBrowser,
					TargetURL: searchURL,
				}
			}
			if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, rawApp, targetBrowser) {
				return Evaluation{
					Decision:  PolicyDeny,
					Risk:      RiskMedium,
					Reason:    fmt.Sprintf("浏览器「%s」不在允许名单中", targetBrowser),
					Summary:   fmt.Sprintf("已拦截非白名单浏览器 %s", targetBrowser),
					ToolName:  "control_web_search",
					TargetApp: targetBrowser,
					TargetURL: searchURL,
				}
			}
		}
		pol := policyForAction(cfg, ActionWebSearch)
		return Evaluation{
			Decision:  pol,
			Risk:      RiskLow,
			Summary:   fmt.Sprintf("%s 搜索：%s", engineLabel, truncateRunes(strings.TrimSpace(action.Query), 40)),
			Detail:    fmt.Sprintf("动作: 网页搜索 (%s)\n关键词: %s\nURL: %s", engineLabel, strings.TrimSpace(action.Query), searchURL),
			ToolName:  "control_web_search",
			TargetApp: targetBrowser,
			TargetURL: searchURL,
		}

	case ActionSendMessage:
		rawApp := strings.TrimSpace(action.App)
		if rawApp == "" {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "未指定社交应用（如 微信 / 飞书 / Slack / 信息）",
				Summary:  "缺少目标社交应用",
				ToolName: "control_send_message",
			}
		}
		if !IsSafeAppName(rawApp) {
			return Evaluation{
				Decision: PolicyDeny,
				Risk:     RiskHigh,
				Reason:   "应用名称包含非法字符",
				Summary:  "应用名校验失败",
				ToolName: "control_send_message",
			}
		}
		target := AppCandidates(rawApp)[0]
		if !isSupportedMessagingApp(rawApp) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("暂不支持通过「%s」发消息（支持：%s）", target, strings.Join(SupportedMessagingApps, " / ")),
				Summary:   fmt.Sprintf("不支持的社交应用 %s", target),
				ToolName:  "control_send_message",
				TargetApp: target,
			}
		}
		if matchesAppList(cfg.ControlAppDenylist, rawApp, target) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("应用「%s」在禁止名单中", target),
				Summary:   fmt.Sprintf("已拦截受限应用 %s", target),
				ToolName:  "control_send_message",
				TargetApp: target,
			}
		}
		if len(cfg.ControlAppAllowlist) > 0 && !matchesAppList(cfg.ControlAppAllowlist, rawApp, target) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("应用「%s」不在允许名单中", target),
				Summary:   fmt.Sprintf("已拦截非白名单应用 %s", target),
				ToolName:  "control_send_message",
				TargetApp: target,
			}
		}
		recipient := strings.TrimSpace(action.Recipient)
		msg := strings.TrimSpace(action.Message)
		if recipient == "" || len([]rune(recipient)) > MaxRecipRunes || containsControlChar(recipient) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    "联系人名称为空、过长或包含非法字符",
				Summary:   "收件人校验失败",
				ToolName:  "control_send_message",
				TargetApp: target,
			}
		}
		if msg == "" || len([]rune(msg)) > MaxMessageRunes {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("消息内容为空或超过 %d 字上限", MaxMessageRunes),
				Summary:   "消息内容校验失败",
				ToolName:  "control_send_message",
				TargetApp: target,
			}
		}
		pol := policyForAction(cfg, ActionSendMessage)
		if pol != PolicyDeny && limiter != nil && !limiter.AllowAndRecord(cfg.ControlMsgRateLimitPerMin) {
			return Evaluation{
				Decision:  PolicyDeny,
				Risk:      RiskHigh,
				Reason:    fmt.Sprintf("发消息过于频繁（每分钟上限 %d 条），已自动拦截防误发", cfg.ControlMsgRateLimitPerMin),
				Summary:   "触发发消息频率限制",
				ToolName:  "control_send_message",
				TargetApp: target,
			}
		}
		modeNote := "确认后自动按回车发送（请核对搜索首项联系人）"
		if !cfg.ControlMsgAutoSend {
			modeNote = "确认后仅填入输入框作为草稿（不自动回车发送）"
		}
		detail := fmt.Sprintf("应用: %s\n联系人: %s\n内容: %s\n模式: %s", target, recipient, msg, modeNote)
		return Evaluation{
			Decision:  pol,
			Risk:      RiskHigh,
			Summary:   fmt.Sprintf("通过 %s 给「%s」发消息", target, recipient),
			Detail:    detail,
			ToolName:  "control_send_message",
			TargetApp: target,
		}
	}

	return Evaluation{
		Decision: PolicyDeny,
		Risk:     RiskHigh,
		Reason:   "未知控制动作",
		ToolName: "control_unknown",
	}
}

func containsControlChar(s string) bool {
	for _, r := range s {
		if unicode.IsControl(r) {
			return true
		}
	}
	return false
}

func truncateRunes(s string, max int) string {
	r := []rune(s)
	if len(r) <= max {
		return s
	}
	return string(r[:max]) + "…"
}

var (
	rePrefixTrim = regexp.MustCompile(`^(?:请|麻烦|帮我|给我|帮忙|快|立刻|马上|顺便)?\s*`)
	reSuffixTrim = regexp.MustCompile(`[。！!？?～~、,\s]+$`)

	reSendMsgPattern1 = regexp.MustCompile(`^(?:给|向)\s*([^，,：:\s发向给]{1,30}?)\s*(?:发个|发一条|发条|发送一条|发送|发)\s*(微信|飞书|钉钉|企业微信|QQ|qq|Slack|slack|Telegram|telegram|信息|短信)\s*(?:消息)?\s*(?:说|内容是|内容为|[：:，,])\s*(.+)$`)
	reSendMsgPattern2 = regexp.MustCompile(`^(?:用|通过|在)\s*(微信|飞书|钉钉|企业微信|QQ|qq|Slack|slack|Telegram|telegram|信息|短信)\s*(?:给|向)\s*([^，,：:\s发]{1,30}?)\s*(?:发个|发一条|发条|发送一条|发送|发)(?:消息)?\s*(?:说|内容是|内容为|[：:，,])\s*(.+)$`)
	reOpenURL         = regexp.MustCompile(`^(?:打开|访问|浏览)\s*(https?://[^\s]+)$`)
	reSearchBaidu     = regexp.MustCompile(`^(?:百度一下|用百度搜索|用百度搜一下|用百度搜)\s*(.+)$`)
	reSearchBing      = regexp.MustCompile(`^(?:必应搜索|用必应搜一下|用必应搜|bing\s+search)\s*(.+)$`)
	reSearchGitHub    = regexp.MustCompile(`^(?:github\s*搜索|在\s*github\s*上?搜(?:一下|索)?)\s*(.+)$`)
	reSearchGoogle    = regexp.MustCompile(`^(?:谷歌一下|用谷歌搜(?:一下|索)?|搜一下|搜索一下|搜索|上网搜(?:一下)?|上网查(?:一下)?|查一下网页)\s*(.+)$`)
	reCloseTabKw      = regexp.MustCompile(`(?i)^(?:关闭|关掉)\s*(?:(Google\s+Chrome|Microsoft\s+Edge|Brave\s+Browser|Chrome|Safari|Edge|Brave|Arc|Chromium|Firefox|谷歌浏览器|浏览器)\s*(?:里|中|上|的)?)?\s*(?:包含|含有|匹配)?\s*(.+?)\s*(?:这个|那个|的)?\s*(?:标签页|标签|tab)$`)
	reCloseTabCurrent = regexp.MustCompile(`(?i)^(?:关闭|关掉)\s*(?:(Google\s+Chrome|Microsoft\s+Edge|Brave\s+Browser|Chrome|Safari|Edge|Brave|Arc|Chromium|Firefox|谷歌浏览器|浏览器)\s*(?:里|中|上|的)?)?\s*(?:当前|这个|此|活动)?\s*(?:标签页|标签|tab)$`)
	reCloseApp        = regexp.MustCompile(`^(?:关闭|退出|关掉)\s*([A-Za-z0-9\p{Han}\s.+-]{1,32})$`)
	reOpenApp         = regexp.MustCompile(`^(?:打开|启动|开启|打开一下|启动一下)\s*([A-Za-z0-9\p{Han}\s.+-]{1,32})$`)
)

// ParseLocalIntent performs a conservative deterministic fast-path parse for unambiguous
// macOS control commands so common commands respond immediately without waiting for the LLM.
// Ambiguous requests or coding queries return (Action{}, false) and fall through to CompanionBrain.
func ParseLocalIntent(text string) (Action, bool) {
	raw := strings.TrimSpace(text)
	if raw == "" {
		return Action{}, false
	}
	lower := strings.ToLower(raw)

	// Strictly reject questions, diagnostics, or coding tasks so fast-path never misfires.
	rejects := []string{
		"为什么", "为啥", "为何", "怎么", "如何", "能不能", "可以吗", "是不是",
		"代码", "源码", "函数", "文件", "接口", "日志", "配置", "测试", "单测",
		"报错", "bug", "提交", "部署", "重构", "修复", "修改", "新增", "实现",
		"演示", "轮播", "表情", "动作", "?", "？",
	}
	for _, r := range rejects {
		if strings.Contains(lower, r) {
			return Action{}, false
		}
	}

	cleaned := reSuffixTrim.ReplaceAllString(raw, "")
	cleaned = strings.TrimSpace(rePrefixTrim.ReplaceAllString(cleaned, ""))
	if cleaned == "" {
		return Action{}, false
	}

	if m := reSendMsgPattern1.FindStringSubmatch(cleaned); len(m) == 4 {
		return Action{
			Type:      ActionSendMessage,
			Recipient: strings.TrimSpace(m[1]),
			App:       strings.TrimSpace(m[2]),
			Message:   strings.TrimSpace(m[3]),
			Source:    "local",
		}, true
	}
	if m := reSendMsgPattern2.FindStringSubmatch(cleaned); len(m) == 4 {
		return Action{
			Type:      ActionSendMessage,
			App:       strings.TrimSpace(m[1]),
			Recipient: strings.TrimSpace(m[2]),
			Message:   strings.TrimSpace(m[3]),
			Source:    "local",
		}, true
	}
	if m := reOpenURL.FindStringSubmatch(cleaned); len(m) == 2 {
		return Action{
			Type:   ActionOpenURL,
			URL:    strings.TrimSpace(m[1]),
			Source: "local",
		}, true
	}
	if m := reSearchBaidu.FindStringSubmatch(cleaned); len(m) == 2 {
		return Action{Type: ActionWebSearch, Engine: "baidu", Query: strings.TrimSpace(m[1]), Source: "local"}, true
	}
	if m := reSearchBing.FindStringSubmatch(cleaned); len(m) == 2 {
		return Action{Type: ActionWebSearch, Engine: "bing", Query: strings.TrimSpace(m[1]), Source: "local"}, true
	}
	if m := reSearchGitHub.FindStringSubmatch(cleaned); len(m) == 2 {
		return Action{Type: ActionWebSearch, Engine: "github", Query: strings.TrimSpace(m[1]), Source: "local"}, true
	}
	if m := reSearchGoogle.FindStringSubmatch(cleaned); len(m) == 2 {
		q := strings.TrimSpace(m[1])
		if q != "" {
			return Action{Type: ActionWebSearch, Engine: "google", Query: q, Source: "local"}, true
		}
	}
	if m := reCloseTabCurrent.FindStringSubmatch(cleaned); len(m) == 2 {
		browser := strings.TrimSpace(m[1])
		// Keep generic "浏览器" unset so runtime picks the real frontmost browser instead of forcing Safari.
		if browser == "浏览器" {
			browser = ""
		}
		return Action{Type: ActionCloseTab, App: browser, Source: "local"}, true
	}
	if m := reCloseTabKw.FindStringSubmatch(cleaned); len(m) == 3 {
		browser := strings.TrimSpace(m[1])
		if browser == "浏览器" {
			browser = ""
		}
		kw := strings.TrimSpace(m[2])
		// Guard against filler-only matches like "当前" / "这个" if matched by the broader regex.
		switch kw {
		case "", "当前", "这个", "那个", "此", "活动", "浏览器":
			return Action{Type: ActionCloseTab, App: browser, Source: "local"}, true
		}
		return Action{Type: ActionCloseTab, App: browser, Tab: kw, Source: "local"}, true
	}
	if m := reCloseApp.FindStringSubmatch(cleaned); len(m) == 2 {
		name := strings.TrimSpace(m[1])
		// Only fast-path recognized desktop apps so phrases like "关闭通知" / "关闭音乐" still behave safely.
		if isKnownAppAlias(name) {
			return Action{Type: ActionCloseApp, App: name, Source: "local"}, true
		}
	}
	if m := reOpenApp.FindStringSubmatch(cleaned); len(m) == 2 {
		name := strings.TrimSpace(m[1])
		if isKnownAppAlias(name) {
			return Action{Type: ActionOpenApp, App: name, Source: "local"}, true
		}
	}
	return Action{}, false
}

func isKnownAppAlias(name string) bool {
	_, ok := appAliases[strings.ToLower(strings.TrimSpace(name))]
	return ok
}
