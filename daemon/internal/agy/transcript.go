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
)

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
	validPath, err := ValidateTranscriptPath(transcriptPath)
	if err != nil {
		return ""
	}
	if maxRunes <= 0 {
		maxRunes = 95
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
		text := extractAssistantTextFromTranscriptLine([]byte(lines[i]))
		if text != "" {
			cleaned := CleanForSpeech(text, maxRunes)
			if cleaned != "" {
				return cleaned
			}
		}
	}
	return ""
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
