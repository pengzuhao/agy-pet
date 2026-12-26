package voice

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

const guestWakeLeadingWindowRunes = 14

var universalGuestWakeTerms = []string{
	"小宠物",
	"桌宠",
	"小助手",
	"宠物",
}

// Common pet honorific / role suffixes stripped to derive short call-names dynamically
// (e.g. "千问娘" -> "千问", "Claude 大小姐" -> "Claude" + "大小姐").
var guestWakeDecorSuffixes = []string{
	"大小姐",
	"小助手",
	"大师",
	"学姐",
	"猫娘",
	"龙娘",
	"妹妹",
	"宝宝",
	"助手",
	"娘",
	"酱",
	"君",
	"桑",
	"姐",
	"哥",
}

// Leading conversational fillers stripped before checking the leading wake window.
// Ordered longest-first so multi-character phrases strip cleanly before single particles.
var guestWakeLeadingFillers = []string{
	"帮我问一下",
	"麻烦问一下",
	"我想问一下",
	"帮我问下",
	"麻烦问下",
	"我想问下",
	"请问一下",
	"请问",
	"你好",
	"您好",
	"哈喽",
	"hello",
	"hey",
	"hi",
	"那个",
	"这个",
	"哎呀",
	"喂",
	"嘿",
	"嗨",
	"哎",
	"诶",
	"欸",
	"嗯",
	"呃",
	"啊",
	"哦",
}

// BuildGuestWakeAliases dynamically derives clean guest-wake aliases from the active pack,
// voice, persona, universal pet terms, and user-configured custom aliases.
// No character pack names are hardcoded.
func BuildGuestWakeAliases(packName, packSelfName, voiceName, personaName string, customAliases []string) []string {
	seen := make(map[string]struct{}, 24)
	out := make([]string, 0, 24)

	add := func(raw string) {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			return
		}
		norm := normalizeWakeToken(trimmed)
		if utf8.RuneCountInString(norm) < 2 {
			return
		}
		if _, exists := seen[norm]; exists {
			return
		}
		if len(out) >= 32 {
			return
		}
		seen[norm] = struct{}{}
		out = append(out, trimmed)
	}

	extractFromName := func(raw string) {
		cleaned := cleanWakeSourceName(raw)
		if cleaned == "" {
			return
		}
		add(cleaned)
		collapsed := strings.ReplaceAll(cleaned, " ", "")
		if collapsed != cleaned {
			add(collapsed)
		}

		// Split on whitespace & common separators
		parts := strings.FieldsFunc(cleaned, func(r rune) bool {
			return unicode.IsSpace(r) || r == '-' || r == '_' || r == '/' || r == '·' || r == '|'
		})
		for _, part := range parts {
			add(part)
			addSplitScriptSegments(part, add)
			addStrippedSuffixes(part, add)
		}
		addSplitScriptSegments(collapsed, add)
		addStrippedSuffixes(collapsed, add)
	}

	// 1. Active pack names (highest priority)
	extractFromName(packSelfName)
	extractFromName(packName)

	// 2. User custom wake aliases
	for _, entry := range customAliases {
		for _, piece := range splitCustomWakeEntry(entry) {
			cleaned := cleanWakeSourceName(piece)
			if cleaned != "" {
				add(cleaned)
			}
		}
	}

	// 3. Active voice & persona display names
	extractFromName(voiceName)
	extractFromName(personaName)

	// 4. Universal pet-address terms
	for _, term := range universalGuestWakeTerms {
		add(term)
	}

	return out
}

// MatchesGuestWake checks whether any alias appears within the leading window (first 14 runes
// after stripping leading punctuation and conversational fillers).
func MatchesGuestWake(transcript string, aliases []string) (matched bool, keyword string) {
	if strings.TrimSpace(transcript) == "" || len(aliases) == 0 {
		return false, ""
	}
	trimmed := stripLeadingWakeFillers(transcript)
	if trimmed == "" {
		return false, ""
	}
	compact := normalizeWakeToken(trimmed)
	if compact == "" {
		return false, ""
	}
	leading := takeFirstRunes(compact, guestWakeLeadingWindowRunes)

	// Prefer longest matching alias first for clean UX feedback (e.g. "Claude 大小姐" over "Claude").
	bestAlias := ""
	bestLen := 0
	for _, rawAlias := range aliases {
		normAlias := normalizeWakeToken(rawAlias)
		aliasLen := utf8.RuneCountInString(normAlias)
		if aliasLen < 2 || aliasLen <= bestLen {
			continue
		}
		if matchWakeInLeading(leading, normAlias) {
			bestAlias = strings.TrimSpace(rawAlias)
			bestLen = aliasLen
		}
	}
	if bestAlias != "" {
		return true, bestAlias
	}
	return false, ""
}

func matchWakeInLeading(leading, normAlias string) bool {
	idx := strings.Index(leading, normAlias)
	if idx < 0 {
		return false
	}
	if !isPureASCIIAlnum(normAlias) {
		return true
	}
	// For pure ASCII aliases (e.g. "claude", "gpt"), ensure we don't match inside a longer ASCII word.
	search := leading
	for {
		pos := strings.Index(search, normAlias)
		if pos < 0 {
			return false
		}
		beforeOK := true
		if pos > 0 {
			prevRune, _ := utf8.DecodeLastRuneInString(search[:pos])
			if isASCIILetterOrDigit(prevRune) {
				beforeOK = false
			}
		}
		afterIdx := pos + len(normAlias)
		afterOK := true
		if afterIdx < len(search) {
			nextRune, _ := utf8.DecodeRuneInString(search[afterIdx:])
			if isASCIILetterOrDigit(nextRune) {
				afterOK = false
			}
		}
		if beforeOK && afterOK {
			return true
		}
		if pos+1 >= len(search) {
			return false
		}
		search = search[pos+1:]
	}
}

func stripLeadingWakeFillers(s string) string {
	cur := strings.TrimSpace(s)
	for iter := 0; iter < 5; iter++ {
		cur = trimLeadingWakePunct(cur)
		if cur == "" {
			return ""
		}
		lower := strings.ToLower(cur)
		stripped := false
		for _, filler := range guestWakeLeadingFillers {
			if strings.HasPrefix(lower, filler) {
				rest := cur[len(filler):]
				// For ASCII fillers ("hi", "hey", "hello"), require a boundary so "high" isn't stripped.
				if isPureASCIIAlnum(filler) && rest != "" {
					nextRune, _ := utf8.DecodeRuneInString(rest)
					if isASCIILetterOrDigit(nextRune) {
						continue
					}
				}
				cur = rest
				stripped = true
				break
			}
		}
		if !stripped {
			break
		}
	}
	return trimLeadingWakePunct(cur)
}

func trimLeadingWakePunct(s string) string {
	return strings.TrimLeftFunc(s, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsPunct(r) || unicode.IsSymbol(r) || r == '\uFE0F' || r == '\u200D'
	})
}

func cleanWakeSourceName(raw string) string {
	if strings.TrimSpace(raw) == "" {
		return ""
	}
	// Strip parenthetical / bracketed annotations like "(默认)" or "【限定】"
	var b strings.Builder
	depth := 0
	for _, r := range raw {
		switch r {
		case '(', '（', '[', '【':
			depth++
			b.WriteRune(' ')
			continue
		case ')', '）', ']', '】':
			if depth > 0 {
				depth--
			}
			b.WriteRune(' ')
			continue
		}
		if depth > 0 {
			continue
		}
		if unicode.IsLetter(r) || unicode.IsDigit(r) || unicode.IsSpace(r) || r == '-' || r == '_' || r == '/' || r == '·' {
			b.WriteRune(r)
		} else {
			b.WriteRune(' ')
		}
	}
	return strings.Join(strings.Fields(b.String()), " ")
}

func normalizeWakeToken(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func takeFirstRunes(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	count := 0
	for i := range s {
		if count == maxRunes {
			return s[:i]
		}
		count++
	}
	return s
}

func addSplitScriptSegments(token string, add func(string)) {
	var asciiBuf, cjkBuf strings.Builder
	flush := func(buf *strings.Builder) {
		if buf.Len() > 0 {
			add(buf.String())
			buf.Reset()
		}
	}
	for _, r := range token {
		if isASCIILetterOrDigit(r) {
			flush(&cjkBuf)
			asciiBuf.WriteRune(r)
		} else if unicode.Is(unicode.Han, r) {
			flush(&asciiBuf)
			cjkBuf.WriteRune(r)
		} else {
			flush(&asciiBuf)
			flush(&cjkBuf)
		}
	}
	flush(&asciiBuf)
	flush(&cjkBuf)
}

func addStrippedSuffixes(token string, add func(string)) {
	for _, suf := range guestWakeDecorSuffixes {
		if strings.HasSuffix(token, suf) {
			stem := strings.TrimSpace(strings.TrimSuffix(token, suf))
			if utf8.RuneCountInString(normalizeWakeToken(stem)) >= 2 {
				add(stem)
			}
		}
	}
}

func splitCustomWakeEntry(raw string) []string {
	return strings.FieldsFunc(raw, func(r rune) bool {
		return r == ',' || r == '，' || r == ';' || r == '；' || r == '\n' || r == '\r'
	})
}

func isASCIILetterOrDigit(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9')
}

func isPureASCIIAlnum(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if !isASCIILetterOrDigit(r) {
			return false
		}
	}
	return true
}
