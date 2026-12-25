package agy

import (
	"bufio"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// TranscriptTailState summarizes the live execution status inferred from the tail
// of an Antigravity conversation's transcript.jsonl file.
type TranscriptTailState struct {
	Found                bool
	ModTime              time.Time
	LastStepType         string
	LastStepStatus       string
	HasPendingToolCall   bool
	ExplicitApprovalTool bool
	IsPassiveWait        bool
	ToolName             string
	ToolSummary          string
	IsTerminal           bool
	IsCanceled           bool
}

type transcriptCacheEntry struct {
	path    string
	modTime time.Time
	size    int64
	state   TranscriptTailState
}

var (
	transcriptCacheMu sync.Mutex
	transcriptCache   = make(map[string]transcriptCacheEntry)
)

const inspectTranscriptTailBytes = 48 * 1024

// InspectConversationTranscript inspects the last step of an Antigravity conversation's
// transcript.jsonl to detect approval-blocked tool calls (where Antigravity LS reports
// RUN_STATE_IDLE even though a tool call is awaiting user Allow/Deny/Submit) as well as
// canceled or completed turns. Results are cached by (path, mtime, size) for ~0 I/O overhead.
func InspectConversationTranscript(convID string) TranscriptTailState {
	p := FindTranscriptPath(convID)
	if p == "" {
		return TranscriptTailState{}
	}
	return InspectTranscriptFile(p)
}

// InspectTranscriptFile inspects a specific transcript.jsonl file (exported for testing).
func InspectTranscriptFile(path string) TranscriptTailState {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		return TranscriptTailState{}
	}
	modTime := info.ModTime()
	size := info.Size()

	transcriptCacheMu.Lock()
	if cached, ok := transcriptCache[path]; ok && cached.size == size && cached.modTime.Equal(modTime) {
		st := cached.state
		transcriptCacheMu.Unlock()
		return st
	}
	transcriptCacheMu.Unlock()

	st := parseTranscriptTail(path, size, modTime)

	transcriptCacheMu.Lock()
	if len(transcriptCache) > 256 {
		transcriptCache = make(map[string]transcriptCacheEntry, 64)
	}
	transcriptCache[path] = transcriptCacheEntry{
		path:    path,
		modTime: modTime,
		size:    size,
		state:   st,
	}
	transcriptCacheMu.Unlock()
	return st
}

func parseTranscriptTail(path string, size int64, modTime time.Time) TranscriptTailState {
	f, err := os.Open(path)
	if err != nil {
		return TranscriptTailState{}
	}
	defer f.Close()

	offset := int64(0)
	if size > inspectTranscriptTailBytes {
		offset = size - inspectTranscriptTailBytes
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return TranscriptTailState{}
		}
	}

	rawBytes, err := io.ReadAll(io.LimitReader(f, inspectTranscriptTailBytes+4096))
	if err != nil || len(rawBytes) == 0 {
		return TranscriptTailState{}
	}
	text := string(rawBytes)
	if offset > 0 {
		if idx := strings.IndexByte(text, '\n'); idx >= 0 {
			text = text[idx+1:]
		}
	}

	lines := strings.Split(text, "\n")
	var lastLine string
	for i := len(lines) - 1; i >= 0; i-- {
		if trimmed := strings.TrimSpace(lines[i]); trimmed != "" {
			lastLine = trimmed
			break
		}
	}
	if lastLine == "" {
		return TranscriptTailState{Found: true, ModTime: modTime}
	}

	var obj map[string]any
	if err := json.Unmarshal([]byte(lastLine), &obj); err != nil {
		return TranscriptTailState{Found: true, ModTime: modTime}
	}

	out := TranscriptTailState{
		Found:   true,
		ModTime: modTime,
	}
	typ, _ := obj["type"].(string)
	status, _ := obj["status"].(string)
	out.LastStepType = strings.TrimSpace(typ)
	out.LastStepStatus = strings.TrimSpace(status)

	if strings.EqualFold(out.LastStepStatus, "CANCELED") || strings.EqualFold(out.LastStepStatus, "CANCELLED") {
		out.IsTerminal = true
		out.IsCanceled = true
		return out
	}
	if strings.EqualFold(out.LastStepStatus, "ERROR") {
		out.IsTerminal = true
		return out
	}

	if out.LastStepType == "PLANNER_RESPONSE" {
		rawTCs, _ := obj["tool_calls"].([]any)
		if len(rawTCs) == 0 {
			if !isInProgressStepStatus(out.LastStepStatus) {
				out.IsTerminal = true
			}
			return out
		}
		var firstToolName, firstToolSummary string
		hasActionableTool := false
		hasPassiveWaitTool := false
		explicitApproval := false
		for _, item := range rawTCs {
			tc, ok := item.(map[string]any)
			if !ok {
				continue
			}
			name := strings.TrimSpace(asString(tc["name"]))
			nameLower := strings.ToLower(name)
			// Passive swarm park tool is not a user approval wait.
			if isPassiveWaitTool(nameLower) {
				hasPassiveWaitTool = true
				continue
			}
			hasActionableTool = true
			args, _ := tc["args"].(map[string]any)
			summary := extractTranscriptToolSummary(name, args)
			if firstToolName == "" {
				firstToolName = name
				firstToolSummary = summary
			}
			if isExplicitApprovalToolCall(nameLower, args) {
				explicitApproval = true
				firstToolName = name
				firstToolSummary = summary
			}
		}
		out.HasPendingToolCall = hasActionableTool
		out.IsPassiveWait = !hasActionableTool && hasPassiveWaitTool
		out.ExplicitApprovalTool = explicitApproval
		out.ToolName = firstToolName
		out.ToolSummary = firstToolSummary
	}
	// Non-PLANNER_RESPONSE steps (e.g. GENERIC with status == "DONE") are intentionally NOT
	// marked IsTerminal here because mid-turn tool results and internal steps share GENERIC/DONE;
	// callers can inspect LastStepType and LastStepStatus directly when needed.
	return out
}

func isPassiveWaitTool(nameLower string) bool {
	return nameLower == "swarm_wait"
}

func isInProgressStepStatus(status string) bool {
	switch strings.ToUpper(strings.TrimSpace(status)) {
	case "RUNNING", "PENDING", "IN_PROGRESS", "GENERATING":
		return true
	default:
		return false
	}
}

func asString(v any) string {
	s, ok := v.(string)
	if !ok {
		return ""
	}
	return s
}

func unquoteMaybe(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && strings.HasPrefix(s, `"`) && strings.HasSuffix(s, `"`) {
		var u string
		if err := json.Unmarshal([]byte(s), &u); err == nil {
			return strings.TrimSpace(u)
		}
		return strings.Trim(s, `"`)
	}
	return s
}

// isExplicitApprovalToolCall identifies tools that unconditionally block waiting for
// user input even while LS still reports RUN_STATE_RUNNING (e.g., ask_question).
// Command-execution flags like BypassSandbox / SafeToAutoRun are intentionally excluded
// here because an already-approved command runs under RUN_STATE_RUNNING while its
// PLANNER_RESPONSE remains the last transcript line until completion; genuine blocked
// command approvals transition LS to RUN_STATE_IDLE and are caught by HasPendingToolCall.
func isExplicitApprovalToolCall(nameLower string, args map[string]any) bool {
	if nameLower == "ask_question" || nameLower == "askuserquestion" {
		return true
	}
	for k, v := range args {
		if strings.EqualFold(strings.TrimSpace(k), "blockedonuser") && isTruthyArg(v) {
			return true
		}
	}
	return false
}

func isTruthyArg(v any) bool {
	switch val := v.(type) {
	case bool:
		return val
	case string:
		return strings.EqualFold(unquoteMaybe(val), "true")
	}
	return false
}

func extractTranscriptToolSummary(name string, args map[string]any) string {
	for _, key := range []string{"toolSummary", "ToolSummary", "CommandLine", "commandLine", "command", "Path", "path"} {
		if raw, ok := args[key]; ok {
			if s := unquoteMaybe(asString(raw)); s != "" {
				s = strings.ReplaceAll(s, "\n", " ")
				runes := []rune(strings.TrimSpace(s))
				if len(runes) > 52 {
					return string(runes[:52]) + "…"
				}
				return string(runes)
			}
		}
	}
	if name != "" {
		return "等待审批: " + name
	}
	return "等待用户审批"
}

var (
	ErrInvalidTranscriptPath = errors.New("invalid or out-of-scope transcript path")
)

const maxTranscriptTailBytes = 256 * 1024

var (
	reCodeFence      = regexp.MustCompile("(?s)```.*?```")
	reMarkdownImg    = regexp.MustCompile(`!\[[^\]]*\]\([^)]*\)`)
	reMarkdownLnk    = regexp.MustCompile(`\[([^\]]+)\]\([^)]*\)`)
	reHTMLTag        = regexp.MustCompile(`<[^>]+>`)
	reRawURL         = regexp.MustCompile(`(?:https?|file)://\S+`)
	reMarkdownPrefix = regexp.MustCompile(`^(?:#{1,6}\s*|[>*•-]+\s+|\d+[.、)]\s+)`)
	reMultiSpace     = regexp.MustCompile(`\s+`)
)

// FindTranscriptPath locates the transcript.jsonl for a conversation ID across
// Antigravity Desktop App (`~/.gemini/antigravity/brain/<id>/...`) and CLI directories.
func FindTranscriptPath(convID string) string {
	convID = strings.TrimSpace(convID)
	if convID == "" || strings.Contains(convID, "/") || strings.Contains(convID, "..") {
		return ""
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	candidates := []string{
		filepath.Join(home, ".gemini", "antigravity", "brain", convID, ".system_generated", "logs", "transcript.jsonl"),
		filepath.Join(home, ".gemini", "antigravity-ide", "brain", convID, ".system_generated", "logs", "transcript.jsonl"),
		filepath.Join(home, ".gemini", "antigravity-cli", "brain", convID, ".system_generated", "logs", "transcript.jsonl"),
	}
	for _, p := range candidates {
		if validPath, err := ValidateTranscriptPath(p); err == nil {
			return validPath
		}
	}
	return ""
}

// ValidateTranscriptPath verifies that rawPath cleans and symlink-resolves to a regular file
// strictly inside the user's ~/.gemini/ directory, rejecting directory traversal, symlinks
// escaping ~/.gemini/, FIFOs, device files, and directories.
func ValidateTranscriptPath(rawPath string) (string, error) {
	rawPath = strings.TrimSpace(rawPath)
	if rawPath == "" || strings.ContainsRune(rawPath, 0) {
		return "", ErrInvalidTranscriptPath
	}
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return "", ErrInvalidTranscriptPath
	}
	geminiRoot := filepath.Join(home, ".gemini")
	realGeminiRoot, err := filepath.EvalSymlinks(geminiRoot)
	if err != nil {
		return "", ErrInvalidTranscriptPath
	}

	cleaned := filepath.Clean(rawPath)
	realPath, err := filepath.EvalSymlinks(cleaned)
	if err != nil {
		return "", ErrInvalidTranscriptPath
	}
	rel, err := filepath.Rel(realGeminiRoot, realPath)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) || filepath.IsAbs(rel) {
		return "", ErrInvalidTranscriptPath
	}

	info, err := os.Lstat(realPath)
	if err != nil || !info.Mode().IsRegular() {
		return "", ErrInvalidTranscriptPath
	}
	return realPath, nil
}

// ExtractLastAssistantSummary reads the tail of a transcript.jsonl file and returns
// a clean, speech-friendly Chinese/English summary of the assistant's final visible reply.
func ExtractLastAssistantSummary(transcriptPath string, maxRunes int) string {
	text := readLastAssistantRawText(transcriptPath)
	if text == "" {
		return ""
	}
	return CleanForSpeech(text, maxRunes)
}

// ExtractLastAssistantText reads the tail of a transcript.jsonl file and returns
// the assistant's final visible reply stripped of heavy markdown/code/URL noise,
// preserving head and tail context up to maxRunes for LLM voice summarization.
func ExtractLastAssistantText(transcriptPath string, maxRunes int) string {
	text := readLastAssistantRawText(transcriptPath)
	if text == "" {
		return ""
	}
	return PrepareTextForSummary(text, maxRunes)
}

func readLastAssistantRawText(transcriptPath string) string {
	validPath, err := ValidateTranscriptPath(transcriptPath)
	if err != nil {
		return ""
	}

	f, err := os.Open(validPath)
	if err != nil {
		return ""
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 {
		return ""
	}

	offset := int64(0)
	if info.Size() > maxTranscriptTailBytes {
		offset = info.Size() - maxTranscriptTailBytes
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return ""
		}
	}

	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)

	var lines []string
	first := true
	for scanner.Scan() {
		line := scanner.Text()
		if first && offset > 0 {
			// Discard partial first line when seeking mid-file.
			first = false
			continue
		}
		first = false
		if strings.TrimSpace(line) != "" {
			lines = append(lines, line)
		}
	}

	for i := len(lines) - 1; i >= 0; i-- {
		if text := extractAssistantTextFromTranscriptLine([]byte(lines[i])); text != "" {
			return text
		}
	}
	return ""
}

// PrepareTextForSummary cleans markdown/code/URL noise while preserving structure
// and keeping both head and tail when the text exceeds maxRunes so an LLM summarizer
// sees both the opening result and closing conclusions.
func PrepareTextForSummary(raw string, maxRunes int) string {
	if maxRunes <= 0 {
		maxRunes = 2000
	}
	s := reCodeFence.ReplaceAllString(raw, " [代码块] ")
	s = reMarkdownImg.ReplaceAllString(s, " ")
	s = reMarkdownLnk.ReplaceAllString(s, "$1")
	s = reHTMLTag.ReplaceAllString(s, " ")
	s = reRawURL.ReplaceAllString(s, " ")

	var lines []string
	for _, line := range strings.Split(s, "\n") {
		l := strings.TrimSpace(line)
		if l == "" || strings.HasPrefix(l, "---") || strings.HasPrefix(l, "|---") || strings.HasPrefix(l, "| ---") {
			continue
		}
		l = strings.ReplaceAll(l, "**", "")
		l = strings.ReplaceAll(l, "__", "")
		l = strings.ReplaceAll(l, "`", "")
		l = strings.TrimSpace(reMultiSpace.ReplaceAllString(l, " "))
		if l != "" {
			lines = append(lines, l)
		}
	}

	out := strings.TrimSpace(strings.Join(lines, "\n"))
	runes := []rune(out)
	if len(runes) <= maxRunes {
		return out
	}
	headLen := maxRunes / 2
	tailLen := maxRunes - headLen
	return strings.TrimSpace(string(runes[:headLen])) + "\n…\n" + strings.TrimSpace(string(runes[len(runes)-tailLen:]))
}

func extractAssistantTextFromTranscriptLine(line []byte) string {
	var raw map[string]any
	if err := json.Unmarshal(line, &raw); err != nil {
		return ""
	}
	typ, _ := raw["type"].(string)
	ev, _ := raw["event"].(string)

	switch {
	case typ == "PLANNER_RESPONSE":
		for _, key := range []string{"content", "response", "text"} {
			if s := strings.TrimSpace(extractTextFromContent(raw[key])); s != "" {
				return s
			}
		}
	case typ == "assistant" || typ == "message":
		if msgObj, ok := raw["message"].(map[string]any); ok {
			if s := strings.TrimSpace(extractTextFromContent(msgObj["content"])); s != "" {
				return s
			}
		}
		for _, key := range []string{"content", "text"} {
			if s := strings.TrimSpace(extractTextFromContent(raw[key])); s != "" {
				return s
			}
		}
	case ev == "step_update":
		if su, ok := raw["step_update"].(map[string]any); ok {
			if stepType, _ := su["step_type"].(string); stepType == "agent_response" {
				if td, _ := su["text_delta"].(string); strings.TrimSpace(td) != "" {
					return strings.TrimSpace(td)
				}
			}
		}
	}
	return ""
}

// CleanForSpeech strips markdown/code/URLs from an agent reply and returns a crisp
// spoken summary trimmed cleanly to maxRunes.
func CleanForSpeech(raw string, maxRunes int) string {
	if maxRunes <= 0 {
		maxRunes = 95
	}
	s := reCodeFence.ReplaceAllString(raw, " ")
	s = reMarkdownImg.ReplaceAllString(s, " ")
	s = reMarkdownLnk.ReplaceAllString(s, "$1")
	s = reHTMLTag.ReplaceAllString(s, " ")
	s = reRawURL.ReplaceAllString(s, " ")

	// Strip common markdown punctuation while preserving Chinese & sentence punctuation.
	var sb strings.Builder
	for _, line := range strings.Split(s, "\n") {
		l := strings.TrimSpace(line)
		if l == "" || strings.HasPrefix(l, "|") || strings.HasPrefix(l, "---") {
			continue
		}
		for {
			next := reMarkdownPrefix.ReplaceAllString(l, "")
			if next == l {
				break
			}
			l = strings.TrimSpace(next)
		}
		l = strings.ReplaceAll(l, "**", "")
		l = strings.ReplaceAll(l, "__", "")
		l = strings.ReplaceAll(l, "`", "")
		l = strings.TrimSpace(l)
		if l == "" {
			continue
		}
		if sb.Len() > 0 {
			sb.WriteString(" ")
		}
		sb.WriteString(l)
		if len([]rune(sb.String())) >= maxRunes+30 {
			break
		}
	}

	out := strings.TrimSpace(reMultiSpace.ReplaceAllString(sb.String(), " "))
	runes := []rune(out)
	if len(runes) <= maxRunes {
		return out
	}

	// Prefer trimming at a natural sentence boundary inside the last half of maxRunes.
	cut := runes[:maxRunes]
	for i := len(cut) - 1; i >= maxRunes/2; i-- {
		switch cut[i] {
		case '。', '！', '？', '!', '?', '；', ';':
			return strings.TrimSpace(string(cut[:i+1]))
		}
	}
	return strings.TrimSpace(string(cut)) + "…"
}
