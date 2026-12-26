package agy

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	maxIDEContextRunes     = 320
	ideTranscriptTailBytes = 64 * 1024
)

type ideExchange struct {
	Role string // "user" | "assistant"
	Text string
}

type ideContextCacheEntry struct {
	modTime   time.Time
	size      int64
	isOwn     bool
	exchanges []ideExchange
}

var (
	ideCtxCacheMu sync.Mutex
	ideCtxCache   = make(map[string]ideContextCacheEntry)
)

// SummarizeActiveIDEContext produces a read-only, mtime-cached concise summary (<= 320 runes)
// of the user's most recently active IDE session (workspace basename + last 1-2 user/assistant exchanges).
// Strictly skips companion brain's own sessions via isOwnHookFn and CompanionPromptMarker.
func SummarizeActiveIDEContext(
	session model.LatestActiveSessionInfo,
	isOwnHookFn func(convID, transcriptPath, lastUserInput string) bool,
) (summary string, workspaceBase string) {
	convID := strings.TrimSpace(session.ConversationID)
	transcriptPath := strings.TrimSpace(session.TranscriptPath)
	lastUserInput := strings.TrimSpace(session.LastUserInput)
	workspace := strings.TrimSpace(session.Workspace)

	if convID == "" && transcriptPath == "" && workspace == "" && lastUserInput == "" {
		return "", ""
	}
	if strings.Contains(lastUserInput, CompanionPromptMarker) {
		return "", ""
	}
	if isOwnHookFn != nil && isOwnHookFn(convID, transcriptPath, lastUserInput) {
		return "", ""
	}

	wsBase := cleanWorkspaceBase(workspace)

	if transcriptPath == "" && convID != "" {
		transcriptPath = FindTranscriptPath(convID)
	}

	var exchanges []ideExchange
	if transcriptPath != "" {
		if isOwnHookFn != nil && isOwnHookFn(convID, transcriptPath, lastUserInput) {
			return "", ""
		}
		var isOwn bool
		exchanges, isOwn = readCachedIDETranscriptExchanges(transcriptPath)
		if isOwn {
			return "", ""
		}
	}

	var sb strings.Builder
	if wsBase != "" {
		sb.WriteString("项目：")
		sb.WriteString(wsBase)
	}
	if st := strings.TrimSpace(session.Status); st != "" {
		if sb.Len() > 0 {
			sb.WriteString(" | ")
		}
		sb.WriteString("状态：")
		sb.WriteString(st)
		if tool := strings.TrimSpace(session.LastTool); tool != "" {
			sb.WriteString("（")
			sb.WriteString(truncateRunes(tool, 24))
			sb.WriteString("）")
		}
	}

	if len(exchanges) > 0 {
		for _, ex := range exchanges {
			if sb.Len() > 0 {
				sb.WriteByte('\n')
			}
			label := "用户："
			if ex.Role == "assistant" {
				label = "助手："
			}
			sb.WriteString(label)
			sb.WriteString(truncateRunes(ex.Text, 85))
		}
	} else if lastUserInput != "" {
		if sb.Len() > 0 {
			sb.WriteByte('\n')
		}
		sb.WriteString("最近指令：")
		sb.WriteString(truncateRunes(CleanForSpeech(lastUserInput, 120), 120))
	}

	out := strings.TrimSpace(sb.String())
	if out == "" {
		return "", wsBase
	}
	return capToRunes(out, maxIDEContextRunes), wsBase
}

func capToRunes(s string, maxRunes int) string {
	rs := []rune(strings.TrimSpace(s))
	if maxRunes <= 0 || len(rs) <= maxRunes {
		return string(rs)
	}
	if maxRunes == 1 {
		return "…"
	}
	return strings.TrimSpace(string(rs[:maxRunes-1])) + "…"
}

func readCachedIDETranscriptExchanges(rawPath string) ([]ideExchange, bool) {
	validPath, err := ValidateTranscriptPath(rawPath)
	if err != nil {
		return nil, false
	}
	info, err := os.Stat(validPath)
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		return nil, false
	}
	modTime := info.ModTime()
	size := info.Size()

	ideCtxCacheMu.Lock()
	if cached, ok := ideCtxCache[validPath]; ok && cached.size == size && cached.modTime.Equal(modTime) {
		ex := append([]ideExchange(nil), cached.exchanges...)
		isOwn := cached.isOwn
		ideCtxCacheMu.Unlock()
		return ex, isOwn
	}
	ideCtxCacheMu.Unlock()

	exchanges, isOwn := parseIDETranscriptExchanges(validPath, size)

	ideCtxCacheMu.Lock()
	if len(ideCtxCache) > 128 {
		ideCtxCache = make(map[string]ideContextCacheEntry, 32)
	}
	ideCtxCache[validPath] = ideContextCacheEntry{
		modTime:   modTime,
		size:      size,
		isOwn:     isOwn,
		exchanges: append([]ideExchange(nil), exchanges...),
	}
	ideCtxCacheMu.Unlock()

	return exchanges, isOwn
}

func parseIDETranscriptExchanges(path string, size int64) ([]ideExchange, bool) {
	f, err := os.Open(path)
	if err != nil {
		return nil, false
	}
	defer f.Close()

	offset := int64(0)
	if size > ideTranscriptTailBytes {
		offset = size - ideTranscriptTailBytes
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return nil, false
		}
	}

	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, 32*1024), 2*1024*1024)

	var lines []string
	first := true
	for scanner.Scan() {
		line := scanner.Text()
		if first && offset > 0 {
			first = false
			continue
		}
		first = false
		if strings.TrimSpace(line) != "" {
			lines = append(lines, line)
		}
	}

	var all []ideExchange
	for _, line := range lines {
		if strings.Contains(line, CompanionPromptMarker) {
			return nil, true
		}
		if u := extractUserTextFromTranscriptLine([]byte(line)); u != "" {
			if strings.Contains(u, CompanionPromptMarker) {
				return nil, true
			}
			clean := CleanForSpeech(u, 90)
			if clean != "" {
				all = append(all, ideExchange{Role: "user", Text: clean})
			}
			continue
		}
		if a := extractAssistantTextFromTranscriptLine([]byte(line)); a != "" {
			clean := CleanForSpeech(a, 100)
			if clean != "" {
				// Coalesce consecutive assistant chunks so we keep distinct turns.
				if len(all) > 0 && all[len(all)-1].Role == "assistant" {
					all[len(all)-1].Text = clean
				} else {
					all = append(all, ideExchange{Role: "assistant", Text: clean})
				}
			}
		}
	}

	// Keep the last 1-2 user/assistant exchanges (up to 4 entries, prioritizing latest 2-3 items).
	if len(all) > 3 {
		all = all[len(all)-3:]
	}
	return all, false
}

func extractUserTextFromTranscriptLine(line []byte) string {
	var raw map[string]any
	if err := json.Unmarshal(line, &raw); err != nil {
		return ""
	}
	typ, _ := raw["type"].(string)
	role, _ := raw["role"].(string)

	switch {
	case typ == "USER_INPUT" || typ == "user" || strings.EqualFold(role, "user"):
		if msgObj, ok := raw["message"].(map[string]any); ok {
			if s := strings.TrimSpace(extractTextFromContent(msgObj["content"])); s != "" {
				return s
			}
		}
		for _, key := range []string{"content", "text", "userInput", "input"} {
			if s := strings.TrimSpace(extractTextFromContent(raw[key])); s != "" {
				return s
			}
		}
	case typ == "message":
		if msgObj, ok := raw["message"].(map[string]any); ok {
			if r, _ := msgObj["role"].(string); strings.EqualFold(r, "user") {
				if s := strings.TrimSpace(extractTextFromContent(msgObj["content"])); s != "" {
					return s
				}
			}
		}
	}
	return ""
}

// FormatIDEContextPromptBlock wraps an IDE context summary for CompanionBrain prompt injection.
func FormatIDEContextPromptBlock(summary string) string {
	s := strings.TrimSpace(summary)
	if s == "" {
		return ""
	}
	return fmt.Sprintf("\n[当前 IDE 活跃上下文（只读摘要，帮助你了解主人此刻正在做什么）]\n%s\n", capToRunes(s, maxIDEContextRunes))
}
