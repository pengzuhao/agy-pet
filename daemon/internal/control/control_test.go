package control

import (
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func TestEvaluateDefaultPoliciesAndHardInvariants(t *testing.T) {
	cfg := model.DefaultConfig()
	limiter := NewRateLimiter(nil)

	// Safe-by-default: computer control and message auto-send start disabled until opted in.
	if cfg.ControlEnabled || cfg.ControlPeekabooEnabled || cfg.ControlMsgAutoSend {
		t.Fatalf("expected opt-in safe defaults (controlEnabled/peekaboo/msgAutoSend=false), got %+v", cfg)
	}
	if ev := Evaluate(Action{Type: ActionOpenApp, App: "Safari"}, cfg, limiter); ev.Decision != PolicyDeny {
		t.Fatalf("expected deny by default while controlEnabled=false, got %+v", ev)
	}

	// Enable computer control to verify per-action default policies and hard invariants.
	cfg.ControlEnabled = true

	// open_app allowed by default with alias resolution.
	ev := Evaluate(Action{Type: ActionOpenApp, App: "微信"}, cfg, limiter)
	if ev.Decision != PolicyAllow || ev.TargetApp != "WeChat" {
		t.Fatalf("expected allow/WeChat, got %+v", ev)
	}

	// close_app requires confirmation by default.
	ev = Evaluate(Action{Type: ActionCloseApp, App: "Safari"}, cfg, limiter)
	if ev.Decision != PolicyConfirm || ev.Risk != RiskMedium {
		t.Fatalf("expected confirm/medium for close_app, got %+v", ev)
	}

	// Protected core/self apps cannot be closed even if policy is changed to allow.
	allowAllCfg := cfg
	allowAllCfg.ControlPolicies = map[string]string{
		"open_app":     "allow",
		"close_app":    "allow",
		"close_tab":    "allow",
		"open_url":     "allow",
		"web_search":   "allow",
		"send_message": "allow",
	}
	for _, protected := range []string{"Finder", "访达", "loginwindow", "WindowServer", "AgyPet", "agy-petd"} {
		ev = Evaluate(Action{Type: ActionCloseApp, App: protected}, allowAllCfg, limiter)
		if ev.Decision != PolicyDeny {
			t.Fatalf("expected hard deny closing protected app %q, got %+v", protected, ev)
		}
	}

	// Dangerous app name injection attempts must be blocked.
	for _, badApp := range []string{"Safari; rm -rf /", "../EvilApp", "WeChat\" & do shell script"} {
		ev = Evaluate(Action{Type: ActionOpenApp, App: badApp}, allowAllCfg, limiter)
		if ev.Decision != PolicyDeny {
			t.Fatalf("expected deny for unsafe app name %q, got %+v", badApp, ev)
		}
	}

	// Dangerous URL schemes must be blocked.
	for _, badURL := range []string{"file:///etc/passwd", "javascript:alert(1)", "applescript://run", "data:text/html,hi"} {
		ev = Evaluate(Action{Type: ActionOpenURL, URL: badURL}, allowAllCfg, limiter)
		if ev.Decision != PolicyDeny {
			t.Fatalf("expected deny for unsafe URL %q, got %+v", badURL, ev)
		}
	}

	// Safe https URL allowed.
	ev = Evaluate(Action{Type: ActionOpenURL, URL: "https://github.com/pengzuhao/agy-pet"}, cfg, limiter)
	if ev.Decision != PolicyAllow || !strings.HasPrefix(ev.TargetURL, "https://github.com/") {
		t.Fatalf("expected allow for safe https URL, got %+v", ev)
	}

	// send_message requires confirmation by default.
	ev = Evaluate(Action{Type: ActionSendMessage, App: "飞书", Recipient: "张三", Message: "晚上吃饭吗"}, cfg, limiter)
	if ev.Decision != PolicyConfirm || ev.Risk != RiskHigh || ev.TargetApp != "Feishu" {
		t.Fatalf("expected confirm/high/Feishu for send_message, got %+v", ev)
	}
	if !strings.Contains(ev.Detail, "张三") || !strings.Contains(ev.Detail, "晚上吃饭吗") {
		t.Fatalf("expected confirmation detail to show recipient and message, got %q", ev.Detail)
	}

	// Unsupported messaging app blocked.
	ev = Evaluate(Action{Type: ActionSendMessage, App: "Safari", Recipient: "张三", Message: "hi"}, allowAllCfg, limiter)
	if ev.Decision != PolicyDeny {
		t.Fatalf("expected deny for unsupported messaging app, got %+v", ev)
	}

	// close_tab requires confirmation by default, resolves alias, and rejects non-browser apps.
	ev = Evaluate(Action{Type: ActionCloseTab, App: "谷歌浏览器", Tab: "github"}, cfg, limiter)
	if ev.Decision != PolicyConfirm || ev.Risk != RiskMedium || ev.TargetApp != "Google Chrome" {
		t.Fatalf("expected confirm/medium/Google Chrome for close_tab, got %+v", ev)
	}
	if !strings.Contains(ev.Detail, "github") || !strings.Contains(ev.Summary, "Google Chrome") {
		t.Fatalf("unexpected close_tab summary/detail: %+v", ev)
	}
	ev = Evaluate(Action{Type: ActionCloseTab, App: "WeChat"}, allowAllCfg, limiter)
	if ev.Decision != PolicyDeny {
		t.Fatalf("expected deny for close_tab on non-browser app, got %+v", ev)
	}
	ev = Evaluate(Action{Type: ActionCloseTab, Tab: strings.Repeat("a", MaxTabRunes+1)}, allowAllCfg, limiter)
	if ev.Decision != PolicyDeny {
		t.Fatalf("expected deny for overlong close_tab keyword, got %+v", ev)
	}
	ev = Evaluate(Action{Type: ActionCloseTab, Tab: "docs"}, cfg, limiter)
	if ev.Decision != PolicyConfirm || len(ev.AllowedBrowsers) != len(SupportedBrowsers) {
		t.Fatalf("expected implicit close_tab to allow all supported browsers by default, got %+v", ev)
	}
}

func TestEvaluateMasterSwitchListsAndRateLimit(t *testing.T) {
	now := time.Date(2026, 12, 21, 10, 0, 0, 0, time.UTC)
	limiter := NewRateLimiter(func() time.Time { return now })

	cfg := model.DefaultConfig()
	cfg.ControlEnabled = false
	if ev := Evaluate(Action{Type: ActionOpenApp, App: "Safari"}, cfg, limiter); ev.Decision != PolicyDeny {
		t.Fatalf("expected deny when control disabled, got %+v", ev)
	}

	cfg.ControlEnabled = true
	cfg.ControlAppAllowlist = []string{"WeChat", "Safari"}
	cfg.ControlAppDenylist = []string{"Terminal"}
	cfg.ControlDomainDenylist = []string{"blocked.example"}

	if ev := Evaluate(Action{Type: ActionOpenApp, App: "Notes"}, cfg, limiter); ev.Decision != PolicyDeny {
		t.Fatalf("expected deny for app outside allowlist, got %+v", ev)
	}
	if ev := Evaluate(Action{Type: ActionOpenApp, App: "微信"}, cfg, limiter); ev.Decision != PolicyAllow {
		t.Fatalf("expected alias 微信 to match allowlisted WeChat, got %+v", ev)
	}
	if ev := Evaluate(Action{Type: ActionOpenURL, URL: "https://sub.blocked.example/path"}, cfg, limiter); ev.Decision != PolicyDeny {
		t.Fatalf("expected domain denylist to block subdomain, got %+v", ev)
	}
	if ev := Evaluate(Action{Type: ActionOpenURL, URL: "https://github.com", App: "Terminal"}, cfg, limiter); ev.Decision != PolicyDeny {
		t.Fatalf("expected denylisted browser to be blocked on open_url, got %+v", ev)
	}
	if ev := Evaluate(Action{Type: ActionCloseTab, App: "Google Chrome"}, cfg, limiter); ev.Decision != PolicyDeny {
		t.Fatalf("expected non-allowlisted browser to be blocked on close_tab, got %+v", ev)
	}
	if ev := Evaluate(Action{Type: ActionCloseTab, Tab: "github"}, cfg, limiter); ev.Decision != PolicyConfirm || len(ev.AllowedBrowsers) != 1 || ev.AllowedBrowsers[0] != "Safari" {
		t.Fatalf("expected implicit close_tab to restrict AllowedBrowsers to [Safari], got %+v", ev)
	}

	// Rate limit send_message at 2/min.
	cfg.ControlMsgRateLimitPerMin = 2
	msg := Action{Type: ActionSendMessage, App: "微信", Recipient: "小明", Message: "你好"}
	if ev := Evaluate(msg, cfg, limiter); ev.Decision != PolicyConfirm {
		t.Fatalf("1st msg expected confirm, got %+v", ev)
	}
	if ev := Evaluate(msg, cfg, limiter); ev.Decision != PolicyConfirm {
		t.Fatalf("2nd msg expected confirm, got %+v", ev)
	}
	if ev := Evaluate(msg, cfg, limiter); ev.Decision != PolicyDeny {
		t.Fatalf("3rd msg expected rate limit deny, got %+v", ev)
	}
	now = now.Add(61 * time.Second)
	if ev := Evaluate(msg, cfg, limiter); ev.Decision != PolicyConfirm {
		t.Fatalf("expected rate limit window reset after 61s, got %+v", ev)
	}
}

func TestParseLocalIntent(t *testing.T) {
	cases := []struct {
		input  string
		wantOK bool
		wantTy string
		app    string
		tab    string
		recip  string
		msg    string
		query  string
	}{
		{"打开微信", true, ActionOpenApp, "微信", "", "", "", ""},
		{"帮我退出 Safari。", true, ActionCloseApp, "Safari", "", "", "", ""},
		{"关闭 Chrome", true, ActionCloseApp, "Chrome", "", "", "", ""},
		{"关闭当前标签页", true, ActionCloseTab, "", "", "", "", ""},
		{"关掉这个标签", true, ActionCloseTab, "", "", "", "", ""},
		{"关闭浏览器标签页", true, ActionCloseTab, "", "", "", "", ""},
		{"关闭 chrome 当前标签页", true, ActionCloseTab, "chrome", "", "", "", ""},
		{"帮我关掉 Safari 的当前标签页", true, ActionCloseTab, "Safari", "", "", "", ""},
		{"关闭谷歌浏览器里包含 github 的标签页", true, ActionCloseTab, "谷歌浏览器", "github", "", "", ""},
		{"关掉百度那个标签页", true, ActionCloseTab, "", "百度", "", "", ""},
		{"关闭包含 B站 的 tab", true, ActionCloseTab, "", "B站", "", "", ""},
		{"打开 https://github.com", true, ActionOpenURL, "", "", "", "", ""},
		{"百度一下 Go 1.24 新特性", true, ActionWebSearch, "", "", "", "", "Go 1.24 新特性"},
		{"给张三发微信说晚上一起吃饭", true, ActionSendMessage, "微信", "", "张三", "晚上一起吃饭", ""},
		{"用飞书给李四发消息：明天十点开会", true, ActionSendMessage, "飞书", "", "李四", "明天十点开会", ""},
		{"帮我打开代码文件看看怎么修", false, "", "", "", "", "", ""},
		{"帮我关闭当前标签页的代码", false, "", "", "", "", "", ""},
		{"为什么打不开微信？", false, "", "", "", "", "", ""},
		{"演示所有表情动作", false, "", "", "", "", "", ""},
	}
	for _, tc := range cases {
		act, ok := ParseLocalIntent(tc.input)
		if ok != tc.wantOK {
			t.Fatalf("ParseLocalIntent(%q) ok=%v, want %v (act=%+v)", tc.input, ok, tc.wantOK, act)
		}
		if !ok {
			continue
		}
		if act.Type != tc.wantTy || act.App != tc.app || act.Tab != tc.tab || act.Recipient != tc.recip || act.Message != tc.msg || act.Query != tc.query {
			t.Fatalf("ParseLocalIntent(%q) = %+v, want type=%s app=%s tab=%s recip=%s msg=%s query=%s", tc.input, act, tc.wantTy, tc.app, tc.tab, tc.recip, tc.msg, tc.query)
		}
	}
}

func TestAuditLogRedactsMessageBody(t *testing.T) {
	auditPath := filepath.Join(t.TempDir(), "audit.jsonl")
	log := NewAuditLog(auditPath)
	secretBody := "超级私密的验证码123456"
	entry := log.Record("voice", Action{
		Type:      ActionSendMessage,
		App:       "WeChat",
		Recipient: "张三",
		Message:   secretBody,
	}, Evaluation{Risk: RiskHigh, TargetApp: "WeChat"}, "confirmed", true, "")

	if strings.Contains(entry.Detail, secretBody) || strings.Contains(entry.Target, secretBody) {
		t.Fatalf("audit entry leaked private message body: %+v", entry)
	}
	recent := log.Recent(10)
	if len(recent) != 1 || recent[0].ID != entry.ID {
		t.Fatalf("unexpected recent audit entries: %+v", recent)
	}
}
