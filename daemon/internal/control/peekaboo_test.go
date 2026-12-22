package control

import (
	"path/filepath"
	"strings"
	"testing"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func TestEvaluateDesktopOptInAndHardSafetyInvariants(t *testing.T) {
	cfg := model.DefaultConfig()

	// Disabled by default (both master switch and Peekaboo opt-in start false).
	ev := EvaluateDesktop(DesktopRequest{Action: ActionDesktopSee}, cfg)
	if ev.Decision != PolicyDeny {
		t.Fatalf("expected deny when control & peekaboo disabled, got %+v", ev)
	}

	// Master control enabled alone still keeps Peekaboo denied until explicitly opted in.
	cfg.ControlEnabled = true
	ev = EvaluateDesktop(DesktopRequest{Action: ActionDesktopSee}, cfg)
	if ev.Decision != PolicyDeny || !strings.Contains(ev.Reason, "未开启") {
		t.Fatalf("expected deny when peekaboo disabled, got %+v", ev)
	}

	// Enable Peekaboo.
	cfg.ControlPeekabooEnabled = true

	// Read action allowed by default; write action requires confirmation by default.
	ev = EvaluateDesktop(DesktopRequest{Action: ActionDesktopList, Scope: "windows", App: "Safari"}, cfg)
	if ev.Decision != PolicyAllow || ev.Risk != RiskLow || ev.TargetApp != "Safari" {
		t.Fatalf("expected allow/low/Safari for desktop_list, got %+v", ev)
	}
	ev = EvaluateDesktop(DesktopRequest{Action: ActionDesktopClick, App: "Safari", ElementID: "B1"}, cfg)
	if ev.Decision != PolicyConfirm || ev.Risk != RiskHigh {
		t.Fatalf("expected confirm/high for desktop_click, got %+v", ev)
	}

	// Hard-block sensitive credential apps on BOTH read and write even when policies are allow.
	allowAll := cfg
	allowAll.ControlPolicies = map[string]string{
		"desktop_read": "allow",
		"desktop_act":  "allow",
	}
	for _, sensitive := range []string{"1Password", "Keychain Access", "钥匙串访问", "Bitwarden", "Passwords", "SecurityAgent"} {
		if ev := EvaluateDesktop(DesktopRequest{Action: ActionDesktopSee, App: sensitive}, allowAll); ev.Decision != PolicyDeny {
			t.Fatalf("expected hard deny reading sensitive app %q, got %+v", sensitive, ev)
		}
		if ev := EvaluateDesktop(DesktopRequest{Action: ActionDesktopClick, App: sensitive, ElementID: "B1"}, allowAll); ev.Decision != PolicyDeny {
			t.Fatalf("expected hard deny clicking sensitive app %q, got %+v", sensitive, ev)
		}
	}

	// Anti-self-click: protected apps (including AGY-Pet itself) cannot receive desktop writes.
	for _, prot := range []string{"AgyPet", "agy-pet", "Finder"} {
		if ev := EvaluateDesktop(DesktopRequest{Action: ActionDesktopClick, App: prot, ElementID: "B1"}, allowAll); ev.Decision != PolicyDeny {
			t.Fatalf("expected hard deny clicking protected app %q, got %+v", prot, ev)
		}
	}

	// Input validation rejects malformed coords, elementId, hotkeys, and missing fields.
	badReqs := []DesktopRequest{
		{Action: ActionDesktopClick},
		{Action: ActionDesktopClick, Coords: "100,200;rm"},
		{Action: ActionDesktopClick, ElementID: "../bad"},
		{Action: ActionDesktopHotkey, Keys: "cmd;rm -rf /"},
		{Action: ActionDesktopMenu, MenuPath: "File > Quit"}, // missing app
		{Action: ActionDesktopList, Scope: "menus"},          // missing app
		{Action: ActionDesktopList, Scope: "windows"},        // missing app
		{Action: ActionDesktopList, Scope: "invalid"},
		{Action: ActionDesktopType, Text: "   "},
	}
	for _, req := range badReqs {
		if ev := EvaluateDesktop(req, allowAll); ev.Decision != PolicyDeny {
			t.Fatalf("expected deny for bad desktop request %+v, got %+v", req, ev)
		}
	}

	// Allowlist / denylist honored.
	cfg.ControlAppAllowlist = []string{"Safari"}
	cfg.ControlAppDenylist = []string{"Terminal"}
	if ev := EvaluateDesktop(DesktopRequest{Action: ActionDesktopSee, App: "Notes"}, cfg); ev.Decision != PolicyDeny {
		t.Fatalf("expected allowlist deny for Notes, got %+v", ev)
	}
	if ev := EvaluateDesktop(DesktopRequest{Action: ActionDesktopSee, App: "Terminal"}, cfg); ev.Decision != PolicyDeny {
		t.Fatalf("expected denylist deny for Terminal, got %+v", ev)
	}
}

func TestBuildPeekabooArgsSafeFlags(t *testing.T) {
	args, err := BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopType, App: "Notes", Text: "--not-a-flag", Clear: true}, "Notes")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(type): %v", err)
	}
	want := []string{"type", "--text", "--not-a-flag", "--app", "Notes", "--clear", "--json"}
	if strings.Join(args, "|") != strings.Join(want, "|") {
		t.Fatalf("got %v, want %v", args, want)
	}

	args, err = BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopClick, App: "Safari", ElementID: "B3", SnapshotID: "snap-1"}, "Safari")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(click): %v", err)
	}
	wantClick := []string{"click", "--app", "Safari", "--snapshot", "snap-1", "--on", "B3", "--json"}
	if strings.Join(args, "|") != strings.Join(wantClick, "|") {
		t.Fatalf("got %v, want %v", args, wantClick)
	}

	args, err = BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopMenu, App: "Safari", MenuPath: "File > Close Tab"}, "Safari")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(menu): %v", err)
	}
	wantMenu := []string{"menu", "click", "--app", "Safari", "--path", "File > Close Tab", "--json"}
	if strings.Join(args, "|") != strings.Join(wantMenu, "|") {
		t.Fatalf("got %v, want %v", args, wantMenu)
	}

	args, err = BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopHotkey, Keys: "Cmd,Shift,T"}, "")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(hotkey): %v", err)
	}
	wantHot := []string{"press", "--key", "cmd+shift+t", "--foreground", "--json"}
	if strings.Join(args, "|") != strings.Join(wantHot, "|") {
		t.Fatalf("got %v, want %v", args, wantHot)
	}

	args, err = BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopHotkey, App: "Safari", Keys: "cmd+c", SnapshotID: "ps1_abc123"}, "Safari")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(hotkey snapshot): %v", err)
	}
	wantHotSnap := []string{"press", "--key", "cmd+c", "--app", "Safari", "--snapshot", "ps1_abc123", "--json"}
	if strings.Join(args, "|") != strings.Join(wantHotSnap, "|") {
		t.Fatalf("got %v, want %v", args, wantHotSnap)
	}

	args, err = BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopSee, App: "Google Chrome"}, "Google Chrome")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(see default): %v", err)
	}
	wantSeeDefault := []string{"see", "--app", "Google Chrome", "--tree", "--no-screenshot", "--json"}
	if strings.Join(args, "|") != strings.Join(wantSeeDefault, "|") {
		t.Fatalf("got %v, want %v", args, wantSeeDefault)
	}

	annotate := true
	args, err = BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopSee, App: "System Settings", Annotate: &annotate}, "System Settings")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(see annotate + System Settings): %v", err)
	}
	wantSeeAnnotate := []string{"see", "--app", "com.apple.systempreferences", "--annotate", "--json"}
	if strings.Join(args, "|") != strings.Join(wantSeeAnnotate, "|") {
		t.Fatalf("got %v, want %v", args, wantSeeAnnotate)
	}

	args, err = BuildPeekabooArgs(DesktopRequest{Action: ActionDesktopList, Scope: "windows", App: "系统设置"}, "System Settings")
	if err != nil {
		t.Fatalf("BuildPeekabooArgs(window list System Settings): %v", err)
	}
	wantWinList := []string{"window", "list", "--app", "com.apple.systempreferences", "--json"}
	if strings.Join(args, "|") != strings.Join(wantWinList, "|") {
		t.Fatalf("got %v, want %v", args, wantWinList)
	}
}

func TestAuditLogRedactsDesktopTypeText(t *testing.T) {
	log := NewAuditLog(filepath.Join(t.TempDir(), "audit.jsonl"))
	secret := "MyTopSecretPassphrase999"
	entry := log.RecordDesktop("mcp", DesktopRequest{
		Action: ActionDesktopType,
		App:    "Notes",
		Text:   secret,
	}, Evaluation{Risk: RiskHigh, TargetApp: "Notes"}, "confirmed", true, "")
	if strings.Contains(entry.Detail, secret) || strings.Contains(entry.Target, secret) {
		t.Fatalf("desktop_type audit leaked secret text: %+v", entry)
	}
	if !strings.Contains(entry.Detail, "已脱敏输入文本") {
		t.Fatalf("expected redaction marker, got %q", entry.Detail)
	}
}
