package voice

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// universalGuestWakeTerms contains ONLY unambiguous explicit desktop-pet call-names.
// Broad everyday nouns ("宠物", "小助手", etc.) are intentionally excluded to prevent
// false guest-wake triggers from background speech or TV/videos.
var universalGuestWakeTerms = []string{
	"小宠物",
	"桌宠",
}

// blockedDefaultGuestWakeTokens rejects broad generic words, bare AI model/product names,
// and descriptive persona/voice adjectives when auto-deriving default guest-wake aliases.
var blockedDefaultGuestWakeTokens = map[string]struct{}{
	// Generic words / role nouns
	"宠物":  {},
	"小助手": {},
	"助手":  {},
	"伙伴":  {},
	"大师":  {},
	"学姐":  {},
	"猫娘":  {},
	"龙娘":  {},
	"妹妹":  {},
	"宝宝":  {},
	"大小姐": {},
	"少女":  {},
	"萝莉":  {},
	"御姐":  {},
	"模型":  {},
	"大模型": {},
	"ai":  {},
	"bot": {},
	"llm": {},
	// Bare AI model / product names (too common in everyday tech discussion)
	"claude":      {},
	"gpt":         {},
	"chatgpt":     {},
	"openai":      {},
	"gemini":      {},
	"deepseek":    {},
	"qwen":        {},
	"千问":          {},
	"通义":          {},
	"通义千问":        {},
	"doubao":      {},
	"豆包":          {},
	"kimi":        {},
	"cursor":      {},
	"codex":       {},
	"antigravity": {},
	"agy":         {},
	"copilot":     {},
	"grok":        {},
	"llama":       {},
	"mistral":     {},
	"元宝":          {},
	"文心":          {},
	"混元":          {},
	// Descriptive voice/persona adjectives
	"傲娇":  {},
	"软萌":  {},
	"甜美":  {},
	"元气":  {},
	"高冷":  {},
	"温柔":  {},
	"毒舌":  {},
	"病娇":  {},
	"呆萌":  {},
	"腹黑":  {},
	"天然呆": {},
	"电波":  {},
	"社恐":  {},
	"中二":  {},
	"慵懒":  {},
	"飒爽":  {},
	"知性":  {},
	"可爱":  {},
	"优雅":  {},
	"自然":  {},
	"贴心":  {},
	"活泼":  {},
	"冷静":  {},
	"俏皮":  {},
	"清冷":  {},
}

// Leading conversational fillers stripped before checking sentence-start boundary match.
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
	"喂",
	"嘿",
	"嗨",
	"哎",
	"诶",
	"欸",
}

// BuildGuestWakeAliases dynamically derives strict, explicit guest-wake aliases from the active
// pack's explicit call-name, user-configured custom aliases, and unambiguous universal pet terms.
// Voice/persona display names, broad generic words, bare AI model names, and stripped adjectives
// are intentionally excluded to eliminate false triggers from background chatter.
func BuildGuestWakeAliases(packName, packSelfName, voiceName, personaName string, customAliases []string) []string {
	_ = voiceName
	_ = personaName

	seen := make(map[string]struct{}, 16)
	out := make([]string, 0, 16)

	add := func(raw string, allowBlocked bool) {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			return
		}
		norm := normalizeWakeToken(trimmed)
		if utf8.RuneCountInString(norm) < 2 {
			return
		}
		if !allowBlocked {
			if _, blocked := blockedDefaultGuestWakeTokens[norm]; blocked {
				return
			}
		}
		if _, exists := seen[norm]; exists {
			return
		}
		if len(out) >= 16 {
			return
		}
		seen[norm] = struct{}{}
		out = append(out, trimmed)
	}

	addFullPackName := func(raw string) {
		cleaned := cleanWakeSourceName(raw)
		if cleaned == "" {
			return
		}
		add(cleaned, false)
		collapsed := strings.ReplaceAll(cleaned, " ", "")
		if collapsed != cleaned {
			add(collapsed, false)
		}
	}

	// 1. Active pack explicit call-names only (no splitting into bare model names or suffix stripping).
	addFullPackName(packSelfName)
	addFullPackName(packName)

	// 2. User-configured custom wake aliases (explicit user intent).
	for _, entry := range customAliases {
		for _, piece := range splitCustomWakeEntry(entry) {
			cleaned := cleanWakeSourceName(piece)
			if cleaned != "" {
				add(cleaned, true)
			}
		}
	}

	// 3. Unambiguous universal pet-address terms.
	for _, term := range universalGuestWakeTerms {
		add(term, false)
	}

	return out
}

// MatchesGuestWake checks whether the utterance starts directly with one of the wake aliases
// (after stripping leading punctuation and at most two brief greeting fillers).
// Mid-sentence occurrences are strictly ignored to prevent background chatter false wakes.
func MatchesGuestWake(transcript string, aliases []string) (matched bool, keyword string) {
	if strings.TrimSpace(transcript) == "" || len(aliases) == 0 {
		return false, ""
	}
	trimmed := stripLeadingWakeFillers(transcript)
	if trimmed == "" {
		return false, ""
	}

	// Prefer longest matching alias first for clean UX feedback (e.g. "Claude 大小姐").
	bestAlias := ""
	bestLen := 0
	for _, rawAlias := range aliases {
		normAlias := normalizeWakeToken(rawAlias)
		aliasLen := utf8.RuneCountInString(normAlias)
		if aliasLen < 2 || aliasLen <= bestLen {
			continue
		}
		if matchWakeAtSentenceStart(trimmed, normAlias) {
			bestAlias = strings.TrimSpace(rawAlias)
			bestLen = aliasLen
		}
	}
	if bestAlias != "" {
		return true, bestAlias
	}
	return false, ""
}

// matchWakeAtSentenceStart verifies that trimmed starts immediately with normAlias (ignoring
// internal whitespace/separators inside multi-token aliases) and respects ASCII word boundaries
// at the end of ASCII aliases.
func matchWakeAtSentenceStart(trimmed, normAlias string) bool {
	if trimmed == "" || normAlias == "" {
		return false
	}
	aliasRunes := []rune(normAlias)
	ai := 0
	pos := 0
	for pos < len(trimmed) && ai < len(aliasRunes) {
		r, sz := utf8.DecodeRuneInString(trimmed[pos:])
		pos += sz
		if unicode.IsSpace(r) || r == '-' || r == '_' || r == '·' {
			// Allow spaces/separators only inside the alias (between matched characters), never skipping arbitrary words.
			if ai == 0 {
				continue
			}
			continue
		}
		if !unicode.IsLetter(r) && !unicode.IsDigit(r) {
			return false
		}
		if unicode.ToLower(r) != aliasRunes[ai] {
			return false
		}
		ai++
	}
	if ai < len(aliasRunes) {
		return false
	}
	// If the alias ends with an ASCII letter/digit, ensure it does not match a prefix of a longer ASCII word.
	lastAliasRune := aliasRunes[len(aliasRunes)-1]
	if isASCIILetterOrDigit(lastAliasRune) && pos < len(trimmed) {
		nextRune, _ := utf8.DecodeRuneInString(trimmed[pos:])
		if isASCIILetterOrDigit(nextRune) {
			return false
		}
	}
	return true
}

func stripLeadingWakeFillers(s string) string {
	cur := strings.TrimSpace(s)
	for iter := 0; iter < 3; iter++ {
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
