package control

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const maxAuditEntries = 100

// AuditLog maintains a thread-safe bounded ring buffer of control action audit entries
// and optionally appends them as JSONL to a 0600 file in the daemon config directory.
type AuditLog struct {
	mu      sync.Mutex
	entries []AuditEntry
	path    string
}

// NewAuditLog initializes an AuditLog. If path is empty, entries remain in memory only.
func NewAuditLog(path string) *AuditLog {
	return &AuditLog{
		entries: make([]AuditEntry, 0, maxAuditEntries),
		path:    path,
	}
}

// Record appends a new entry, redacting private message bodies to length + short safe hint.
func (l *AuditLog) Record(source string, action Action, eval Evaluation, decision string, ok bool, errMsg string) AuditEntry {
	idBytes := make([]byte, 6)
	_, _ = rand.Read(idBytes)

	target := eval.TargetApp
	switch action.Type {
	case ActionOpenURL, ActionWebSearch:
		if eval.TargetURL != "" {
			target = eval.TargetURL
		} else {
			target = action.URL
		}
	case ActionCloseTab:
		target = firstNonEmptyStr(eval.TargetApp, "前台浏览器")
	case ActionSendMessage:
		target = eval.TargetApp + " → " + action.Recipient
	}

	detail := ""
	switch action.Type {
	case ActionSendMessage:
		msgLen := len([]rune(action.Message))
		detail = formatMessageRedacted(msgLen)
		if eval.ContactNote != "" {
			detail += " · " + truncateRunes(eval.ContactNote, 80)
		}
	case ActionWebSearch:
		detail = truncateRunes(action.Query, 60)
	case ActionCloseTab:
		if action.Tab != "" {
			detail = "关键词: " + truncateRunes(action.Tab, 60)
		} else {
			detail = "当前标签页"
		}
	}

	entry := AuditEntry{
		ID:        "ctl-" + hex.EncodeToString(idBytes),
		Timestamp: time.Now(),
		Source:    firstNonEmptyStr(source, "api"),
		Action:    action.Type,
		Target:    truncateRunes(target, 160),
		Decision:  decision,
		Risk:      eval.Risk,
		OK:        ok,
		Detail:    detail,
		Error:     truncateRunes(errMsg, 200),
	}

	l.mu.Lock()
	l.entries = append(l.entries, entry)
	if len(l.entries) > maxAuditEntries {
		l.entries = append([]AuditEntry(nil), l.entries[len(l.entries)-maxAuditEntries:]...)
	}
	filePath := l.path
	l.mu.Unlock()

	if filePath != "" {
		l.appendJSONL(filePath, entry)
	}
	return entry
}

// RecordDesktop appends an audit entry for a Peekaboo desktop control call,
// redacting typed text bodies just like private chat messages.
func (l *AuditLog) RecordDesktop(source string, req DesktopRequest, eval Evaluation, decision string, ok bool, errMsg string) AuditEntry {
	idBytes := make([]byte, 6)
	_, _ = rand.Read(idBytes)

	target := firstNonEmptyStr(eval.TargetApp, "当前屏幕/前台")
	detail := ""
	switch strings.ToLower(strings.TrimSpace(req.Action)) {
	case ActionDesktopList:
		detail = "scope=" + firstNonEmptyStr(strings.TrimSpace(req.Scope), "apps")
	case ActionDesktopSee:
		detail = "AX/界面观测"
	case ActionDesktopClick:
		detail = firstNonEmptyStr(strings.TrimSpace(req.ElementID), firstNonEmptyStr(strings.TrimSpace(req.Query), strings.TrimSpace(req.Coords)))
		detail = truncateRunes(detail, 60)
	case ActionDesktopType:
		detail = "[已脱敏输入文本，共 " + itoaSmall(len([]rune(req.Text))) + " 字]"
	case ActionDesktopHotkey:
		detail = "keys=" + truncateRunes(strings.TrimSpace(req.Keys), 40)
	case ActionDesktopMenu:
		detail = truncateRunes(strings.TrimSpace(req.MenuPath), 60)
	}

	entry := AuditEntry{
		ID:        "ctl-" + hex.EncodeToString(idBytes),
		Timestamp: time.Now(),
		Source:    firstNonEmptyStr(source, "mcp"),
		Action:    strings.ToLower(strings.TrimSpace(req.Action)),
		Target:    truncateRunes(target, 160),
		Decision:  decision,
		Risk:      eval.Risk,
		OK:        ok,
		Detail:    detail,
		Error:     truncateRunes(errMsg, 400),
	}

	l.mu.Lock()
	l.entries = append(l.entries, entry)
	if len(l.entries) > maxAuditEntries {
		l.entries = append([]AuditEntry(nil), l.entries[len(l.entries)-maxAuditEntries:]...)
	}
	filePath := l.path
	l.mu.Unlock()

	if filePath != "" {
		l.appendJSONL(filePath, entry)
	}
	return entry
}

// Recent returns up to limit entries in newest-first order.
func (l *AuditLog) Recent(limit int) []AuditEntry {
	if limit <= 0 || limit > maxAuditEntries {
		limit = 50
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	n := len(l.entries)
	if limit > n {
		limit = n
	}
	out := make([]AuditEntry, 0, limit)
	for i := n - 1; i >= n-limit; i-- {
		out = append(out, l.entries[i])
	}
	return out
}

// Count returns the number of entries retained in memory.
func (l *AuditLog) Count() int {
	l.mu.Lock()
	defer l.mu.Unlock()
	return len(l.entries)
}

func (l *AuditLog) appendJSONL(path string, entry AuditEntry) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return
	}
	line, err := json.Marshal(entry)
	if err != nil {
		return
	}
	line = append(line, '\n')
	f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	_, _ = f.Write(line)
}

func formatMessageRedacted(runeCount int) string {
	return "[已脱敏消息正文，共 " + itoaSmall(runeCount) + " 字]"
}

func itoaSmall(n int) string {
	if n <= 0 {
		return "0"
	}
	var buf [20]byte
	i := len(buf)
	for n > 0 {
		i--
		buf[i] = byte('0' + n%10)
		n /= 10
	}
	return string(buf[i:])
}

func firstNonEmptyStr(a, b string) string {
	if a != "" {
		return a
	}
	return b
}
