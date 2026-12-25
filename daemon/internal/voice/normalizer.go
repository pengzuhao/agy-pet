package voice

import (
	"path"
	"regexp"
	"strings"
)

var (
	reFencedCode   = regexp.MustCompile("(?s)```[a-zA-Z0-9_-]*\\n?.*?```")
	reInlineCode   = regexp.MustCompile("`([^`\n]+)`")
	reMDLink       = regexp.MustCompile(`\[([^\]]+)\]\(([^)]+)\)`)
	reMDImage      = regexp.MustCompile(`!\[([^\]]*)\]\(([^)]+)\)`)
	reURL          = regexp.MustCompile(`(?i)\b(?:https?|wss?|file)://[^\s<>()\[\]"'，。！？；：、]+`)
	reUnixPath     = regexp.MustCompile(`(?:^|[\s（(「【，。：:])((?:~|/)?(?:[a-zA-Z0-9._-]+/){2,}[a-zA-Z0-9._-]+(?:#L\d+(?:-L\d+)?)?)`)
	reWinPath      = regexp.MustCompile(`(?:^|[\s（(「【，。：:])([A-Za-z]:\\(?:[^\\\s<>:"|?*]+\\)+[^\\\s<>:"|?*]+)`)
	reHTMLTag      = regexp.MustCompile(`</?[a-zA-Z][a-zA-Z0-9-]*(?:\s+[^>]*)?>`)
	reHeading      = regexp.MustCompile(`(?m)^\s{0,3}#{1,6}\s+`)
	reBlockquote   = regexp.MustCompile(`(?m)^\s*>\s?`)
	reListBullet   = regexp.MustCompile(`(?m)^\s*(?:[-*+]|\d+[.)])\s+`)
	reHRule        = regexp.MustCompile(`(?m)^\s*[-*_=]{3,}\s*$`)
	reBoldItalic   = regexp.MustCompile(`\*{1,3}|_{2,3}|~~`)
	reMultiSpace   = regexp.MustCompile(`[ \t]{2,}`)
	reMultiNewline = regexp.MustCompile(`\n{2,}`)
	reSymbolRun    = regexp.MustCompile(`[|~^\\{}[\]<>]{2,}`)
)

// NormalizeForSpeech cleans LLM or system text into natural spoken text suitable for TTS:
//   - strips fenced code blocks (so TTS never reads code syntax aloud)
//   - converts URLs to "这个链接"
//   - shortens deep file paths to their basename (e.g. "/a/b/c/server.go" -> "server.go")
//   - removes Markdown formatting, HTML tags, list bullets, and raw symbol clutter
func NormalizeForSpeech(text string) string {
	s := strings.ReplaceAll(text, "\r\n", "\n")
	s = strings.TrimSpace(s)
	if s == "" {
		return ""
	}

	// 1. Replace fenced code blocks with empty string (or concise spoken cue if whole message was code).
	hadCode := reFencedCode.MatchString(s)
	s = reFencedCode.ReplaceAllString(s, " ")

	// 2. Replace Markdown images and links: keep human-readable label.
	s = reMDImage.ReplaceAllString(s, "$1")
	s = reMDLink.ReplaceAllStringFunc(s, func(m string) string {
		sub := reMDLink.FindStringSubmatch(m)
		if len(sub) < 2 {
			return "这个链接"
		}
		label := strings.TrimSpace(sub[1])
		if label == "" || reURL.MatchString(label) {
			return "这个链接"
		}
		return label
	})

	// 3. Replace raw URLs with natural spoken phrase.
	s = reURL.ReplaceAllString(s, "这个链接")

	// 4. Unwrap inline code spans, simplifying paths inside backticks as well.
	s = reInlineCode.ReplaceAllStringFunc(s, func(m string) string {
		sub := reInlineCode.FindStringSubmatch(m)
		if len(sub) < 2 {
			return ""
		}
		inner := strings.TrimSpace(sub[1])
		if inner == "" {
			return ""
		}
		if reURL.MatchString(inner) {
			return "这个链接"
		}
		if looksLikeDeepPath(inner) {
			return simplifyPathToBase(inner)
		}
		return inner
	})

	// 5. Shorten long Unix and Windows file paths to basename.
	s = reUnixPath.ReplaceAllStringFunc(s, func(m string) string {
		sub := reUnixPath.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		p := sub[1]
		idx := strings.Index(m, p)
		prefix := m[:idx]
		return prefix + simplifyPathToBase(p)
	})
	s = reWinPath.ReplaceAllStringFunc(s, func(m string) string {
		sub := reWinPath.FindStringSubmatch(m)
		if len(sub) < 2 {
			return m
		}
		p := sub[1]
		idx := strings.Index(m, p)
		prefix := m[:idx]
		return prefix + simplifyPathToBase(p)
	})

	// 6. Strip Markdown block & inline syntax.
	s = reHRule.ReplaceAllString(s, "")
	s = reHeading.ReplaceAllString(s, "")
	s = reBlockquote.ReplaceAllString(s, "")
	s = reListBullet.ReplaceAllString(s, "")
	s = reHTMLTag.ReplaceAllString(s, "")
	s = reBoldItalic.ReplaceAllString(s, "")
	s = reSymbolRun.ReplaceAllString(s, " ")
	s = strings.ReplaceAll(s, "|", " ")
	s = strings.ReplaceAll(s, "`", "")

	// 7. Convert line breaks into natural pauses and collapse spaces.
	s = reMultiNewline.ReplaceAllString(s, "\n")
	lines := strings.Split(s, "\n")
	cleanedLines := make([]string, 0, len(lines))
	for _, ln := range lines {
		ln = strings.TrimSpace(reMultiSpace.ReplaceAllString(ln, " "))
		if ln == "" {
			continue
		}
		cleanedLines = append(cleanedLines, ln)
	}
	var sb strings.Builder
	for i, ln := range cleanedLines {
		if i > 0 {
			prev := cleanedLines[i-1]
			if !endsWithPausePunct(prev) {
				sb.WriteString("，")
			}
		}
		sb.WriteString(ln)
	}
	out := strings.TrimSpace(sb.String())

	// Tidy duplicate punctuation & spaces while preserving sentence-ending periods.
	for {
		prev := out
		out = strings.ReplaceAll(out, "，，", "，")
		out = strings.ReplaceAll(out, "。。", "。")
		out = strings.ReplaceAll(out, "，。", "。")
		out = strings.ReplaceAll(out, "。，", "。")
		if out == prev {
			break
		}
	}
	out = strings.TrimLeft(out, "，,、;；")
	out = strings.TrimSpace(out)

	if out == "" && hadCode {
		return "代码内容已经放在卡片里了，你可以直接看屏幕。"
	}
	return out
}

func looksLikeDeepPath(s string) bool {
	if strings.Count(s, "/") >= 2 || strings.Count(s, `\`) >= 2 {
		return !strings.Contains(s, " ")
	}
	return false
}

func simplifyPathToBase(p string) string {
	// Strip line anchor like #L10-L20
	if idx := strings.Index(p, "#L"); idx > 0 {
		p = p[:idx]
	}
	norm := strings.ReplaceAll(p, `\`, "/")
	norm = strings.TrimRight(norm, "/")
	base := path.Base(norm)
	if base == "" || base == "." || base == "/" {
		return p
	}
	return base
}

func endsWithPausePunct(s string) bool {
	runes := []rune(s)
	if len(runes) == 0 {
		return false
	}
	switch runes[len(runes)-1] {
	case '。', '！', '？', '，', '；', '：', '～', '.', '!', '?', ',', ';', ':', '~':
		return true
	default:
		return false
	}
}
