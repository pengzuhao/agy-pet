//go:build darwin

package control

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestTCCPermissionErrorClassificationAndDetailPreserved(t *testing.T) {
	autoStderr := "execution error: Not authorized to send Apple events to WeChat. (-1743)"
	outcome, err := tccPermissionError("操作 WeChat 失败", autoStderr, "WeChat")
	if err == nil || !strings.Contains(err.Error(), "自动化权限") || !strings.Contains(err.Error(), "-1743") {
		t.Fatalf("expected automation error with raw stderr, got err=%v", err)
	}
	if !strings.Contains(outcome.PermissionHint, "自动化") {
		t.Fatalf("expected automation hint, got %q", outcome.PermissionHint)
	}

	axStderr := "osascript is not allowed to send keystrokes. (1002)"
	outcome, err = tccPermissionError("操作 WeChat 失败", axStderr, "WeChat")
	if err == nil || !strings.Contains(err.Error(), "辅助功能权限") || !strings.Contains(err.Error(), "1002") {
		t.Fatalf("expected accessibility error with raw stderr, got err=%v", err)
	}
	if !strings.Contains(outcome.PermissionHint, "辅助功能") {
		t.Fatalf("expected accessibility hint, got %q", outcome.PermissionHint)
	}

	if _, err = tccPermissionError("操作 WeChat 失败", "some other error", "WeChat"); err != nil {
		t.Fatalf("expected nil error for non-TCC stderr, got %v", err)
	}
}

func TestParseLSAppInfoAndRunningBrowsers(t *testing.T) {
	name, bid := parseLSAppInfo(`"Google Chrome" ASN:0x0-0xaea5e9b: (in front)
    bundleID="com.google.Chrome"`)
	if name != "Google Chrome" || bid != "com.google.Chrome" {
		t.Fatalf("unexpected parseLSAppInfo: name=%q bid=%q", name, bid)
	}
	if b := CanonicalBrowserForBundleOrName(bid, name); b != "Google Chrome" {
		t.Fatalf("expected Google Chrome, got %q", b)
	}

	name, bid = parseLSAppInfo(`"Safari浏览器" ASN:0x0-0x123: (in front)
    bundleID=[ NULL ]`)
	if b := CanonicalBrowserForBundleOrName(bid, name); b != "Safari" {
		t.Fatalf("expected Safari display-name fallback, got %q", b)
	}

	sampleList := `
 84) "自动填充 (Grok Build)" ASN:0x0-0xaaedae3:
    bundleID="com.apple.SafariPlatformSupport.Helper"
 97) "Google Chrome" ASN:0x0-0xaea5e9b:
    bundleID="com.google.Chrome"
 99) "Google Chrome Helper (Aperitif)" ASN:0x0-0xaea8e9e:
    bundleID="com.google.Chrome.helper"
 100) "Microsoft Edge" ASN:0x0-0xbbbb:
    bundleID="com.microsoft.edgemac"
 101) "Google Chrome" ASN:0x0-0xcccc:
    bundleID="com.google.Chrome"
`
	got := parseRunningBrowsersFromList(sampleList)
	if len(got) != 2 || got[0] != "Google Chrome" || got[1] != "Microsoft Edge" {
		t.Fatalf("unexpected running browsers: %v", got)
	}
}

func TestBuildCloseTabScriptSafetyAndDialects(t *testing.T) {
	safariCur, ok := buildCloseTabScript("Safari", false)
	if !ok || !strings.Contains(safariCur, "current tab of front window") || !strings.Contains(safariCur, `application "Safari" is running`) {
		t.Fatalf("unexpected Safari current-tab script: ok=%v src=%s", ok, safariCur)
	}
	chromeKw, ok := buildCloseTabScript("Google Chrome", true)
	if !ok || !strings.Contains(chromeKw, "on run argv") || !strings.Contains(chromeKw, "title of t") || !strings.Contains(chromeKw, "missing value") {
		t.Fatalf("unexpected Chrome keyword script: ok=%v src=%s", ok, chromeKw)
	}
	if _, ok := buildCloseTabScript("Firefox", true); ok {
		t.Fatalf("expected Firefox keyword script to be unsupported")
	}
	if _, ok := buildCloseTabScript(`Safari"; do shell script "id`, false); ok {
		t.Fatalf("expected unsafe browser name to be rejected")
	}
}

func TestParsePeekabooPermissionsJSONAndLimitedBuffer(t *testing.T) {
	// Peekaboo v4 array format (with leading stray warning line).
	v4Denied := `warning line
{"data":{"permissions":[{"name":"Screen Recording","isGranted":false,"isRequired":true},{"name":"Accessibility","isGranted":true,"isRequired":true},{"name":"Event Synthesizing","isGranted":false,"isRequired":false}]},"success":true}`
	st, hint := parsePeekabooPermissionsJSON(v4Denied, nil)
	if st != "denied" || !strings.Contains(hint, "屏幕录制") || strings.Contains(hint, "辅助功能") {
		t.Fatalf("expected v4 denied screen recording only, got status=%q hint=%q", st, hint)
	}
	v4Granted := `{"data":{"permissions":[{"name":"Screen Recording","isGranted":true,"isRequired":true},{"name":"Accessibility","isGranted":true,"isRequired":true}]},"success":true}`
	st, hint = parsePeekabooPermissionsJSON(v4Granted, nil)
	if st != "granted" || !strings.Contains(hint, "就绪") {
		t.Fatalf("expected v4 granted, got status=%q hint=%q", st, hint)
	}

	// Legacy map fallback.
	st, hint = parsePeekabooPermissionsJSON(`{"screen_recording": true, "accessibility": true}`, nil)
	if st != "granted" || !strings.Contains(hint, "就绪") {
		t.Fatalf("expected granted, got status=%q hint=%q", st, hint)
	}
	st, hint = parsePeekabooPermissionsJSON(`{"permissions":{"screenRecording":false,"accessibility":true}}`, nil)
	if st != "denied" || !strings.Contains(hint, "屏幕录制") {
		t.Fatalf("expected denied screen recording, got status=%q hint=%q", st, hint)
	}

	var lb limitedBuffer
	lb.limit = 5
	_, _ = lb.Write([]byte("abcdefg"))
	if lb.String() != "abcde" || !lb.overflow {
		t.Fatalf("expected limitedBuffer cap at 5 with overflow, got %q overflow=%v", lb.String(), lb.overflow)
	}
}

func TestParseWeChatStateOutputAndFocusClassification(t *testing.T) {
	chatRaw := strings.Join([]string{
		"frontmost=true",
		"searchEnabled=true",
		"role=AXTextArea",
		"height=197",
		"wins=1",
		"popup=",
		"searchDrop=false",
		weChatValDelimiter,
		"第一行，含逗号\n第二行",
	}, "\n")
	st, ok := parseWeChatStateOutput(chatRaw)
	if !ok {
		t.Fatalf("expected valid parse")
	}
	if !st.isChatInputFocused() || st.isSearchBoxFocused() {
		t.Fatalf("expected chat input focused, got %+v", st)
	}
	if st.Value != "第一行，含逗号\n第二行" {
		t.Fatalf("multiline value corrupted: %q", st.Value)
	}

	searchRaw := strings.Join([]string{
		"frontmost=true",
		"searchEnabled=true",
		"role=AXTextArea",
		"height=18",
		"wins=2",
		"popup=",
		"searchDrop=true",
		weChatValDelimiter,
		"王卓阳",
	}, "\n")
	st, ok = parseWeChatStateOutput(searchRaw)
	if !ok || !st.isSearchBoxFocused() || st.isChatInputFocused() {
		t.Fatalf("expected search box focused only, got ok=%v st=%+v", ok, st)
	}

	notFoundRaw := strings.Join([]string{
		"frontmost=true",
		"searchEnabled=true",
		"role=",
		"height=0",
		"wins=2",
		"popup=微信 (窗口)",
		"searchDrop=false",
		weChatValDelimiter,
		"",
	}, "\n")
	st, ok = parseWeChatStateOutput(notFoundRaw)
	if !ok || st.isChatInputFocused() || st.PopupWindow != "微信 (窗口)" {
		t.Fatalf("expected popup detected and not chat focused, got ok=%v st=%+v", ok, st)
	}
}

func TestWeChatPasteAndSendVerificationHelpers(t *testing.T) {
	if !weChatInputContainsMessage("你好世界", "", "你好世界") {
		t.Fatalf("expected empty->message paste to match")
	}
	if weChatInputContainsMessage("", "", "你好世界") {
		t.Fatalf("empty input must not count as pasted")
	}
	if !weChatInputContainsMessage("旧草稿你好世界", "旧草稿", "你好世界") {
		t.Fatalf("expected appended message with existing draft to match")
	}
	if weChatInputContainsMessage("旧草稿", "旧草稿", "旧草稿") {
		t.Fatalf("unchanged pre-existing draft must not count as newly pasted")
	}
	if !weChatInputContainsMessage("第一行\r\n第二行", "", "第一行\n第二行") {
		t.Fatalf("expected CRLF/LF normalization to match")
	}

	if !weChatInputClearedAfterSend("", "你好世界", "你好世界") {
		t.Fatalf("expected empty post-send value to count as sent")
	}
	if !weChatInputClearedAfterSend("  \n ", "你好世界", "你好世界") {
		t.Fatalf("expected whitespace-only post-send value to count as sent")
	}
	if weChatInputClearedAfterSend("你好世界", "你好世界", "你好世界") {
		t.Fatalf("unchanged message after Return must be rejected as not sent")
	}
	if got := weChatMatchNeedle("\n  \n第一行正文\n第二行"); got != "第一行正文" {
		t.Fatalf("unexpected match needle: %q", got)
	}
}

func TestWeChatSearchRowParsingAndSelection(t *testing.T) {
	// Real WeChat 4.1.0 case where async "搜索网络结果" renders ABOVE "功能" for 文件传输助手.
	raw := strings.Join([]string{
		"DIALOG=48,369,368,610",
		"搜索网络结果" + weChatColDelimiter + "73" + weChatColDelimiter + "378" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"文件传输助手" + weChatColDelimiter + "73" + weChatColDelimiter + "406" + weChatColDelimiter + "318" + weChatColDelimiter + "30",
		"文件传输助手打开" + weChatColDelimiter + "73" + weChatColDelimiter + "436" + weChatColDelimiter + "318" + weChatColDelimiter + "30",
		"功能" + weChatColDelimiter + "73" + weChatColDelimiter + "556" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"文件传输助手" + weChatColDelimiter + "73" + weChatColDelimiter + "584" + weChatColDelimiter + "318" + weChatColDelimiter + "56",
		"聊天记录" + weChatColDelimiter + "73" + weChatColDelimiter + "640" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"文件传输助手" + weChatColDelimiter + "73" + weChatColDelimiter + "668" + weChatColDelimiter + "318" + weChatColDelimiter + "56",
	}, weChatRowDelimiter)
	rect, rows, hasDialog := parseWeChatSearchRows(raw)
	if !hasDialog || rect.W != 368 || len(rows) != 7 {
		t.Fatalf("unexpected parseWeChatSearchRows: hasDialog=%v rect=%+v len=%d", hasDialog, rect, len(rows))
	}
	picked, sec, ok := pickWeChatSearchRow(rect, rows, "文件传输助手", false)
	if !ok || sec != "功能" || picked.Y != 584 || picked.H != 56 {
		t.Fatalf("expected 功能/y=584 row, got ok=%v sec=%q row=%+v", ok, sec, picked)
	}

	// Partial contact remark match ("王卓阳" -> "中工-王卓阳") prefers 联系人 over 群聊.
	rawContact := strings.Join([]string{
		"DIALOG=48,369,368,610",
		"群聊" + weChatColDelimiter + "73" + weChatColDelimiter + "378" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"王卓阳项目群" + weChatColDelimiter + "73" + weChatColDelimiter + "406" + weChatColDelimiter + "318" + weChatColDelimiter + "56",
		"联系人" + weChatColDelimiter + "73" + weChatColDelimiter + "462" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"中工-王卓阳" + weChatColDelimiter + "73" + weChatColDelimiter + "490" + weChatColDelimiter + "318" + weChatColDelimiter + "56",
	}, weChatRowDelimiter)
	rect, rows, _ = parseWeChatSearchRows(rawContact)
	picked, sec, ok = pickWeChatSearchRow(rect, rows, "王卓阳", false)
	if !ok || sec != "联系人" || picked.Title != "中工-王卓阳" {
		t.Fatalf("expected 联系人/中工-王卓阳, got ok=%v sec=%q row=%+v", ok, sec, picked)
	}

	// Web-search / chat-history only results must NEVER be selected even with fallback enabled.
	rawOnlyWeb := strings.Join([]string{
		"DIALOG=48,369,368,400",
		"搜索网络结果" + weChatColDelimiter + "73" + weChatColDelimiter + "378" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"不存在的人" + weChatColDelimiter + "73" + weChatColDelimiter + "406" + weChatColDelimiter + "318" + weChatColDelimiter + "30",
		"聊天记录" + weChatColDelimiter + "73" + weChatColDelimiter + "436" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"不存在的人" + weChatColDelimiter + "73" + weChatColDelimiter + "464" + weChatColDelimiter + "318" + weChatColDelimiter + "56",
	}, weChatRowDelimiter)
	rect, rows, _ = parseWeChatSearchRows(rawOnlyWeb)
	if picked, sec, ok = pickWeChatSearchRow(rect, rows, "不存在的人", true); ok {
		t.Fatalf("must not pick web/history rows, got sec=%q row=%+v", sec, picked)
	}

	// Pinyin/alias query: no literal match waits until allowFallback=true, then selects top 联系人 row.
	rawPinyin := strings.Join([]string{
		"DIALOG=48,369,368,400",
		"联系人" + weChatColDelimiter + "73" + weChatColDelimiter + "378" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"中工-王卓阳" + weChatColDelimiter + "73" + weChatColDelimiter + "406" + weChatColDelimiter + "318" + weChatColDelimiter + "56",
	}, weChatRowDelimiter)
	rect, rows, _ = parseWeChatSearchRows(rawPinyin)
	if _, _, ok = pickWeChatSearchRow(rect, rows, "wangzhuoyang", false); ok {
		t.Fatalf("expected non-literal query to wait before fallback")
	}
	if picked, sec, ok = pickWeChatSearchRow(rect, rows, "wangzhuoyang", true); !ok || sec != "联系人" || picked.Title != "中工-王卓阳" {
		t.Fatalf("expected fallback to pick 联系人/中工-王卓阳, got ok=%v sec=%q row=%+v", ok, sec, picked)
	}
}

func TestWeChatAppleScriptsHaveValidSyntax(t *testing.T) {
	scripts := map[string]string{
		"ready":   weChatReadyScript,
		"search":  weChatSearchPasteScript,
		"rows":    weChatSearchRowsScript,
		"enter":   weChatFallbackEnterScript,
		"confirm": weChatConfirmChatScript,
		"dismiss": weChatDismissSearchScript,
		"paste":   weChatPasteVerifyScript,
		"send":    weChatSendVerifyScript,
	}
	dir := t.TempDir()
	for name, src := range scripts {
		if strings.Contains(src, "set st ") || strings.Contains(src, " st ") {
			t.Fatalf("script %s uses AppleScript reserved ordinal token 'st'", name)
		}
		outPath := filepath.Join(dir, name+".scpt")
		cmd := exec.Command("osacompile", "-o", outPath, "-e", src)
		if out, err := cmd.CombinedOutput(); err != nil {
			// Skip only if sandbox blocks osacompile IPC; syntax errors (-2741/-2740) always fail.
			msg := string(out)
			if strings.Contains(msg, "syntax error") || strings.Contains(msg, "-2741") || strings.Contains(msg, "-2740") {
				t.Fatalf("AppleScript %s syntax error: %v (%s)", name, err, msg)
			}
			t.Logf("osacompile %s skipped in restricted environment: %v (%s)", name, err, msg)
		}
	}
	jxaOut := filepath.Join(dir, "click.scpt")
	cmd := exec.Command("osacompile", "-l", "JavaScript", "-o", jxaOut, "-e", weChatClickPointScript)
	if out, err := cmd.CombinedOutput(); err != nil {
		msg := string(out)
		if strings.Contains(msg, "syntax error") || strings.Contains(msg, "-2741") || strings.Contains(msg, "-2740") {
			t.Fatalf("JXA click script syntax error: %v (%s)", err, msg)
		}
		t.Logf("osacompile JXA skipped in restricted environment: %v (%s)", err, msg)
	}
}

func TestSendMessageViaWeChatStateMachineAndClipboardRestore(t *testing.T) {
	origOSA := execOSAScriptWithOutput
	origOpen := execOpenByBundleID
	origRead := execReadClipboard
	origWrite := execWriteClipboard
	t.Cleanup(func() {
		execOSAScriptWithOutput = origOSA
		execOpenByBundleID = origOpen
		execReadClipboard = origRead
		execWriteClipboard = origWrite
	})

	readyOK := "frontmost=true\nsearchEnabled=true\nwins=1"
	searchPasted := "__SEARCH_PASTED__\nfrontmost=true\nrole=AXTextArea\nheight=18\nwins=2\npopup=\nsearchDrop=true\n" + weChatValDelimiter + "\n文件传输助手"
	dialogWithWebFirst := strings.Join([]string{
		"DIALOG=48,369,368,610",
		"搜索网络结果" + weChatColDelimiter + "73" + weChatColDelimiter + "378" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"文件传输助手" + weChatColDelimiter + "73" + weChatColDelimiter + "406" + weChatColDelimiter + "318" + weChatColDelimiter + "30",
		"功能" + weChatColDelimiter + "73" + weChatColDelimiter + "556" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"文件传输助手" + weChatColDelimiter + "73" + weChatColDelimiter + "584" + weChatColDelimiter + "318" + weChatColDelimiter + "56",
	}, weChatRowDelimiter)
	clickedOK := "__CLICKED__"
	chatReady := "__CHAT_READY__\nfrontmost=true\nrole=AXTextArea\nheight=197\nwins=1\npopup=\nsearchDrop=false\n" + weChatValDelimiter + "\n"
	pastedOK := "__PASTED__\nfrontmost=true\nrole=AXTextArea\nheight=197\nwins=1\npopup=\nsearchDrop=false\n" + weChatValDelimiter + "\n你好测试"
	sentOK := "__SENT__\nfrontmost=true\nrole=AXTextArea\nheight=197\nwins=1\npopup=\nsearchDrop=false\n" + weChatValDelimiter + "\n"

	runCase := func(t *testing.T, recipient string, autoSend bool, responses []string) (ExecOutcome, error, string, [][]string) {
		t.Helper()
		clip := "original-user-clipboard"
		var recordedArgs [][]string
		execOpenByBundleID = func(context.Context, string) error { return nil }
		execReadClipboard = func() (string, bool) { return clip, true }
		execWriteClipboard = func(s string) error { clip = s; return nil }
		execOSAScriptWithOutput = func(_ context.Context, args []string) (string, string, error) {
			idx := len(recordedArgs)
			if idx >= len(responses) {
				t.Fatalf("unexpected osascript call #%d: %v", idx+1, args)
			}
			recordedArgs = append(recordedArgs, append([]string(nil), args...))
			return responses[idx], "", nil
		}
		out, err := sendMessageViaWeChat(context.Background(), recipient, "你好测试", autoSend)
		return out, err, clip, recordedArgs
	}

	// 1. Full happy path (autoSend=true): skips web-search row, HID-clicks 功能 row, pastes, verifies Enter cleared input, restores clipboard.
	out, err, clip, args := runCase(t, "文件传输助手", true, []string{readyOK, searchPasted, dialogWithWebFirst, clickedOK, chatReady, pastedOK, sentOK})
	if err != nil || !strings.Contains(out.Message, "已通过 WeChat") || len(args) != 7 {
		t.Fatalf("expected happy path success, got out=%+v err=%v calls=%d", out, err, len(args))
	}
	if clip != "original-user-clipboard" {
		t.Fatalf("clipboard not restored: %q", clip)
	}
	clickArgs := args[3]
	if clickArgs[0] != "-l" || clickArgs[1] != "JavaScript" || clickArgs[len(clickArgs)-2] != "232" || clickArgs[len(clickArgs)-1] != "612" {
		t.Fatalf("expected JXA click at (232,612) for 功能 row, got %v", clickArgs)
	}

	// 2. Draft mode (autoSend=false): stops after paste verification without pressing Return.
	out, err, clip, args = runCase(t, "文件传输助手", false, []string{readyOK, searchPasted, dialogWithWebFirst, clickedOK, chatReady, pastedOK})
	if err != nil || !strings.Contains(out.Message, "填入草稿") || len(args) != 6 || clip != "original-user-clipboard" {
		t.Fatalf("expected draft mode success, got out=%+v err=%v calls=%d clip=%q", out, err, len(args), clip)
	}

	// 3. Only web-search results after all polls must dismiss search and never click or paste.
	onlyWeb := strings.Join([]string{
		"DIALOG=48,369,368,400",
		"搜索网络结果" + weChatColDelimiter + "73" + weChatColDelimiter + "378" + weChatColDelimiter + "318" + weChatColDelimiter + "28",
		"不存在的人" + weChatColDelimiter + "73" + weChatColDelimiter + "406" + weChatColDelimiter + "318" + weChatColDelimiter + "30",
	}, weChatRowDelimiter)
	webResps := []string{readyOK, searchPasted, onlyWeb, onlyWeb, onlyWeb, onlyWeb, onlyWeb, onlyWeb, onlyWeb, onlyWeb, ""}
	_, err, clip, args = runCase(t, "不存在的人", true, webResps)
	if err == nil || !strings.Contains(err.Error(), "未找到联系人") || len(args) != 11 || clip != "original-user-clipboard" {
		t.Fatalf("expected not-found error without clicking/pasting, got err=%v calls=%d clip=%q", err, len(args), clip)
	}

	// 4. Legacy WeChat without AXDialog list falls back to Return and still verifies chatInput=true.
	legacyResps := []string{readyOK, searchPasted, "__NO_DIALOG_ROWS__", "__NO_DIALOG_ROWS__", "__NO_DIALOG_ROWS__", chatReady, pastedOK, sentOK}
	out, err, clip, args = runCase(t, "文件传输助手", true, legacyResps)
	if err != nil || !strings.Contains(out.Message, "已通过 WeChat") || len(args) != 8 || clip != "original-user-clipboard" {
		t.Fatalf("expected legacy Return fallback success, got out=%+v err=%v calls=%d clip=%q", out, err, len(args), clip)
	}

	// 5. Paste timeout (empty input after Cmd+V) must fail and never press Return.
	pasteMiss := "__PASTE_TIMEOUT__\nfrontmost=true\nrole=AXTextArea\nheight=197\nwins=1\npopup=\nsearchDrop=false\n" + weChatValDelimiter + "\n"
	_, err, clip, args = runCase(t, "文件传输助手", true, []string{readyOK, searchPasted, dialogWithWebFirst, clickedOK, chatReady, pasteMiss})
	if err == nil || !strings.Contains(err.Error(), "粘贴消息未生效") || len(args) != 6 || clip != "original-user-clipboard" {
		t.Fatalf("expected paste-timeout error, got err=%v calls=%d clip=%q", err, len(args), clip)
	}

	// 6. Return pressed but input did not clear (e.g. Cmd+Enter send mode) must fail instead of false ok=true.
	notCleared := "__SEND_NOT_CLEARED__\nfrontmost=true\nrole=AXTextArea\nheight=197\nwins=1\npopup=\nsearchDrop=false\n" + weChatValDelimiter + "\n你好测试"
	_, err, clip, args = runCase(t, "文件传输助手", true, []string{readyOK, searchPasted, dialogWithWebFirst, clickedOK, chatReady, pastedOK, notCleared})
	if err == nil || !strings.Contains(err.Error(), "输入框未清空") || len(args) != 7 || clip != "original-user-clipboard" {
		t.Fatalf("expected send-not-cleared error, got err=%v calls=%d clip=%q", err, len(args), clip)
	}

	// 7. Send step returning empty value with non-AXTextArea role must NOT be treated as sent.
	lostRole := "__SENT__\nfrontmost=true\nrole=AXWindow\nheight=650\nwins=1\npopup=\nsearchDrop=false\n" + weChatValDelimiter + "\n"
	_, err, clip, args = runCase(t, "文件传输助手", true, []string{readyOK, searchPasted, dialogWithWebFirst, clickedOK, chatReady, pastedOK, lostRole})
	if err == nil || !strings.Contains(err.Error(), "输入框未清空") || len(args) != 7 || clip != "original-user-clipboard" {
		t.Fatalf("expected lost-role send guard failure, got err=%v calls=%d clip=%q", err, len(args), clip)
	}
}

func TestParsePeekabooEnvelopeCompactAndUTF8Truncate(t *testing.T) {
	// Leading debug_logs containing "screen recording" must NOT pollute error summary or permission detection.
	rawErr := `{
  "debug_logs": [
    "[2026-12-21T14:33:54.792Z] DEBUG: Runtime host: remote onDemand via /Users/penghao/Library/Application Support/Peekaboo/daemon-f8a0e1f4df643e29.sock screen recording check ok",
    "[2026-12-21T14:33:54.800Z] VERBOSE: long noise ` + strings.Repeat("x", 400) + `"
  ],
  "success": false,
  "error": {
    "code": "INTERACTION_FAILED",
    "message": "The desktop observation provider returned inconsistent response evidence: window-context window title.",
    "hint": "Use --tree --no-screenshot for AX observation."
  }
}`
	env := parsePeekabooEnvelope(rawErr)
	if !env.isJSON || !env.failed {
		t.Fatalf("expected failed JSON envelope, got %+v", env)
	}
	if !strings.Contains(env.errSummary, "[INTERACTION_FAILED]") ||
		!strings.Contains(env.errSummary, "window-context window title") ||
		!strings.Contains(env.errSummary, "Use --tree --no-screenshot") {
		t.Fatalf("unexpected errSummary: %q", env.errSummary)
	}
	if strings.Contains(env.errSummary, "debug_logs") || detectPeekabooPermissionHint(env.permText) != "" {
		t.Fatalf("debug_logs leaked into error summary or permText: summary=%q perm=%q", env.errSummary, env.permText)
	}

	// Compaction strips debug_logs and keeps payload fields intact.
	pretty := "{\n  \"debug_logs\": [\"noise\"],\n  \"success\": true,\n  \"data\": {\n    \"snapshot_id\": \"ps1_abc\"\n  },\n  \"target_receipt\": {\n    \"window_id\": 42\n  }\n}"
	compact := compactPeekabooJSON(pretty)
	if strings.Contains(compact, "debug_logs") || strings.Contains(compact, "\n") {
		t.Fatalf("expected compact JSON without debug_logs, got %q", compact)
	}
	var parsed map[string]any
	if err := json.Unmarshal([]byte(compact), &parsed); err != nil {
		t.Fatalf("compact output is invalid JSON: %v (%q)", err, compact)
	}
	if parsed["success"] != true || parsed["target_receipt"] == nil {
		t.Fatalf("compact output dropped fields: %+v", parsed)
	}

	// UTF-8 safe truncation never splits multi-byte runes.
	zh := "你好世界abc"
	got, trunc := truncateUTF8Bytes(zh, 7) // "你好" = 6 bytes, 3rd rune starts at byte 6
	if !trunc || got != "你好" || !utf8.ValidString(got) {
		t.Fatalf("unexpected truncateUTF8Bytes result: got=%q trunc=%v valid=%v", got, trunc, utf8.ValidString(got))
	}
}

func TestExecuteDesktopExitZeroJSONFailureAndLargePrettyCompact(t *testing.T) {
	dir := t.TempDir()

	// 1. Exit 0 with {"success":false} must return an error with clean extracted message.
	failScript := filepath.Join(dir, "peekaboo-fail.sh")
	failBody := `#!/bin/sh
cat <<'EOF'
{
  "debug_logs": ["` + strings.Repeat("d", 300) + `"],
  "success": false,
  "data": null,
  "error": {
    "code": "INTERACTION_FAILED",
    "message": "Application 'Safari' not found"
  }
}
EOF
exit 0
`
	if err := os.WriteFile(failScript, []byte(failBody), 0o755); err != nil {
		t.Fatal(err)
	}
	execFail := &darwinDesktopExecutor{binOverride: failScript}
	_, err := execFail.ExecuteDesktop(context.Background(), DesktopRequest{Action: ActionDesktopSee, App: "Safari"}, Evaluation{TargetApp: "Safari", Summary: "see Safari"})
	if err == nil {
		t.Fatalf("expected error for exit-0 success=false envelope")
	}
	if !strings.Contains(err.Error(), "[INTERACTION_FAILED] Application 'Safari' not found") {
		t.Fatalf("expected clean parsed error, got %q", err.Error())
	}
	if strings.Contains(err.Error(), "debug_logs") {
		t.Fatalf("error leaked debug_logs: %q", err.Error())
	}

	// 2. Pretty-printed JSON > 32KB raw that compacts < 32KB must succeed untruncated as valid JSON.
	var elements []map[string]any
	for i := 0; i < 360; i++ {
		elements = append(elements, map[string]any{"id": "elem_1", "role": "button", "label": "ok"})
	}
	rawLarge, _ := json.MarshalIndent(map[string]any{
		"success":    true,
		"debug_logs": []string{strings.Repeat("x", 4000)},
		"data": map[string]any{
			"snapshot_id": "ps1_large",
			"ui_elements": elements,
		},
	}, "", "  ")
	if len(rawLarge) <= MaxDesktopOutputBytes {
		t.Fatalf("expected raw fixture > %d bytes, got %d", MaxDesktopOutputBytes, len(rawLarge))
	}
	jsonFixture := filepath.Join(dir, "large.json")
	if err := os.WriteFile(jsonFixture, rawLarge, 0o644); err != nil {
		t.Fatal(err)
	}
	okScript := filepath.Join(dir, "peekaboo-ok.sh")
	if err := os.WriteFile(okScript, []byte("#!/bin/sh\ncat '"+jsonFixture+"'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	execOK := &darwinDesktopExecutor{binOverride: okScript}
	outcome, err := execOK.ExecuteDesktop(context.Background(), DesktopRequest{Action: ActionDesktopSee, App: "Google Chrome"}, Evaluation{TargetApp: "Google Chrome", Summary: "see Chrome"})
	if err != nil {
		t.Fatalf("expected large compactable JSON to succeed, got %v", err)
	}
	if outcome.Truncated {
		t.Fatalf("expected Truncated=false after compacting (len=%d)", len(outcome.Output))
	}
	if strings.Contains(outcome.Output, "debug_logs") {
		t.Fatalf("expected debug_logs stripped from output")
	}
	if !json.Valid([]byte(outcome.Output)) {
		t.Fatalf("expected valid JSON output")
	}
}
