package voice

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// DefaultMaxSTTHotwords caps hotwords sent to local small ASR models (e.g. Qwen3-ASR 0.6B)
// to avoid prompt over-biasing.
const DefaultMaxSTTHotwords = 15

// coreHotwords is the Single Source of Truth (SSOT) for default developer & companion vocabulary.
var coreHotwords = []string{
	"Antigravity", "AGY-Pet", "大肥鱼", "DeepSeek",
	"Claude", "Gemini", "GPT", "Qwen", "Qwen3",
	"Kubernetes", "K8s", "Docker", "GitHub", "API", "MCP",
	"Swift", "Go", "Python", "MLX", "Daemon", "Cursor",
	"PR", "CPU", "RAM", "SSE", "Pod", "Bug", "Commit", "Deploy",
	"Grok", "Grok 娘", "Claude 大小姐", "Gemini 娘", "GPT 大小姐", "G姐",
	"千问娘", "美女豆姐", "豆姐", "憨批豆包", "豆包",
	"阿虾", "OpenClaw", "禅豚大师", "小麦机",
}

// DefaultHotwords returns a fresh copy of the canonical SSOT vocabulary.
func DefaultHotwords() []string {
	out := make([]string, len(coreHotwords))
	copy(out, coreHotwords)
	return out
}

// SelectHotwords dynamically selects up to maxCount (default 15) prioritized hotwords for STT.
// Priority order:
//  1. Active character pack name (when provided)
//  2. User custom hotwords (non-default additions first, then remaining user list)
//  3. Context-matched hotwords inferred from activeApp / windowTitle
//  4. Core high-frequency developer/pet terms
func SelectHotwords(userCustom []string, packName string, contextHint string, maxCount int) []string {
	if maxCount <= 0 {
		maxCount = DefaultMaxSTTHotwords
	}
	seen := make(map[string]struct{}, maxCount)
	out := make([]string, 0, maxCount)
	add := func(term string) bool {
		t := strings.TrimSpace(term)
		if t == "" {
			return len(out) < maxCount
		}
		key := strings.ToLower(t)
		if _, ok := seen[key]; ok {
			return len(out) < maxCount
		}
		seen[key] = struct{}{}
		out = append(out, t)
		return len(out) < maxCount
	}

	if packName != "" {
		if !add(packName) {
			return out
		}
	}

	// Build default set to detect user-added custom terms and prioritize them first.
	defaultSet := make(map[string]struct{}, len(coreHotwords))
	for _, w := range coreHotwords {
		defaultSet[strings.ToLower(w)] = struct{}{}
	}
	for _, w := range userCustom {
		if _, isDefault := defaultSet[strings.ToLower(strings.TrimSpace(w))]; !isDefault {
			if !add(w) {
				return out
			}
		}
	}

	// Context-sensitive boost based on active app / window title.
	hintLower := strings.ToLower(contextHint)
	for _, term := range contextualHotwords(hintLower) {
		if !add(term) {
			return out
		}
	}

	// Fill remaining slots from userCustom list (preserving user order).
	for _, w := range userCustom {
		if !add(w) {
			return out
		}
	}

	// Finally fill from core SSOT list.
	for _, w := range coreHotwords {
		if !add(w) {
			return out
		}
	}
	return out
}

func contextualHotwords(hintLower string) []string {
	if hintLower == "" {
		return nil
	}
	var out []string
	if containsAny(hintLower, "xcode", "swift", ".swift", "macos", "appkit") {
		out = append(out, "Swift", "AVAudioEngine", "Xcode", "macOS", "AppKit")
	}
	if containsAny(hintLower, "terminal", "iterm", "warp", "ghostty", "zsh", "bash", "k8s", "kubectl") {
		out = append(out, "K8s", "Kubernetes", "Docker", "Pod", "Commit", "Deploy", "Daemon")
	}
	if containsAny(hintLower, "code", "cursor", "antigravity", "goland", "pycharm", ".go", ".py", "daemon") {
		out = append(out, "Antigravity", "AGY-Pet", "Go", "Python", "API", "MCP", "Bug", "PR")
	}
	if containsAny(hintLower, "github", "gitlab", "chrome", "safari", "arc", "browser") {
		out = append(out, "GitHub", "PR", "Claude", "Gemini", "DeepSeek", "Qwen3")
	}
	return out
}

func containsAny(s string, subs ...string) bool {
	for _, sub := range subs {
		if strings.Contains(s, sub) {
			return true
		}
	}
	return false
}

// phoneticRule represents a curated bilingual/homophone ASR correction rule.
type phoneticRule struct {
	wrong string
	right string
}

// builtinPhoneticRules fixes frequent Chinese/English mixed-speech ASR homophone errors.
// Ordered longest-first at init time to avoid partial-match collisions.
var builtinPhoneticRules = []phoneticRule{
	// Product & pet terms
	{"安提格拉维提", "Antigravity"},
	{"安迪格拉维提", "Antigravity"},
	{"安替格拉维提", "Antigravity"},
	{"反重力", "Antigravity"},
	{"阿吉派特", "AGY-Pet"},
	{"阿鸡配特", "AGY-Pet"},
	{"agy pet", "AGY-Pet"},
	{"agypet", "AGY-Pet"},
	{"大肥语", "大肥鱼"},
	{"大飞鱼", "大肥鱼"},
	// AI models & tools
	{"迪普西克", "DeepSeek"},
	{"蒂普西克", "DeepSeek"},
	{"deep seek", "DeepSeek"},
	{"克劳德", "Claude"},
	{"克洛德", "Claude"},
	{"杰米尼", "Gemini"},
	{"杰米奈", "Gemini"},
	{"吉米尼", "Gemini"},
	{"千问三", "Qwen3"},
	{"千问3", "Qwen3"},
	{"q文3", "Qwen3"},
	{"qwen 3", "Qwen3"},
	{"科瑟", "Cursor"},
	{"可瑟", "Cursor"},
	{"奥鹏克劳", "OpenClaw"},
	{"open claw", "OpenClaw"},
	// Engineering & devops terms
	{"库伯内蒂斯", "Kubernetes"},
	{"酷伯内提斯", "Kubernetes"},
	{"k8 s", "K8s"},
	{"k 8 s", "K8s"},
	{"道克", "Docker"},
	{"多克", "Docker"},
	{"给特哈布", "GitHub"},
	{"git hub", "GitHub"},
	{"派森", "Python"},
	{"拍森", "Python"},
	{"斯威夫特", "Swift"},
	{"单侧", "单测"},
	{"单元侧试", "单元测试"},
	{"达蒙", "Daemon"},
	{"呆萌进程", "Daemon进程"},
	{"没c p", "MCP"},
	{"m c p", "MCP"},
	{"s s e", "SSE"},
	{"a p i", "API"},
	{"c p u", "CPU"},
	{"r a m", "RAM"},
	{"p r", "PR"},
	{"波德日志", "Pod日志"},
	{"波德", "Pod"},
}

// asciiFuzzyTargets lists canonical ASCII tech tokens eligible for fast edit-distance-1/2 correction.
var asciiFuzzyTargets = []string{
	"Antigravity", "AGY-Pet", "DeepSeek", "Claude", "Gemini",
	"Qwen", "Qwen3", "Kubernetes", "Docker", "GitHub",
	"Python", "Swift", "Daemon", "Cursor", "OpenClaw",
	"Commit", "Deploy", "K8s", "MCP", "SSE", "API", "MLX", "Pod",
}

// CorrectTranscript applies lightweight phonetic homophone rules + fast fuzzy ASCII token
// correction against built-in and user custom hotwords (<1ms typical latency).
func CorrectTranscript(text string, userCustom []string) (string, int) {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return "", 0
	}

	out := trimmed
	replacements := 0

	// Stage 1: Case-insensitive curated homophone & mixed-language phrase replacement.
	for _, rule := range builtinPhoneticRules {
		if replaced, n := replaceCaseInsensitive(out, rule.wrong, rule.right); n > 0 {
			out = replaced
			replacements += n
		}
	}

	// Stage 2: Fast fuzzy ASCII token matching against SSOT + userCustom ASCII vocabulary.
	targets := buildASCIITargets(userCustom)
	if len(targets) > 0 {
		corrected, n := correctASCIITokens(out, targets)
		out = corrected
		replacements += n
	}

	// Stage 3: Chinese character fuzzy homophone match for user custom Chinese terms (>= 2 runes).
	zhCustom := extractChineseTerms(userCustom)
	if len(zhCustom) > 0 {
		corrected, n := correctChinesePhoneticTerms(out, zhCustom)
		out = corrected
		replacements += n
	}

	return out, replacements
}

// CleanDictationFillers removes common spoken hesitation fillers and stutters for dictation output.
func CleanDictationFillers(text string) string {
	s := strings.TrimSpace(text)
	if s == "" {
		return ""
	}
	// Strip leading punctuated hesitation fillers ("呃，", "嗯，", "那个，", "就是说，", "然后呢，").
	leadingPunctFillers := []string{
		"呃那个，", "呃那个,", "嗯那个，", "嗯那个,", "额那个，", "额那个,",
		"呃，", "呃,", "呃 ", "嗯，", "嗯,", "嗯 ",
		"那个，", "那个,", "就是说，", "就是说,", "然后呢，", "然后呢,",
		"额，", "额,", "额 ", "啊，", "啊,",
	}
	// Strip leading punctuationless hesitation prefixes (e.g. "呃那个帮我看下...") only when
	// meaningful content (>= 2 runes) remains after stripping.
	leadingBareFillers := []string{
		"呃那个", "嗯那个", "额那个", "那个啥", "就是说", "呃", "嗯", "额",
	}
	for {
		changed := false
		for _, f := range leadingPunctFillers {
			if strings.HasPrefix(s, f) {
				s = strings.TrimSpace(strings.TrimPrefix(s, f))
				changed = true
			}
		}
		for _, f := range leadingBareFillers {
			if strings.HasPrefix(s, f) {
				rem := strings.TrimSpace(strings.TrimPrefix(s, f))
				if utf8.RuneCountInString(rem) >= 2 {
					s = rem
					changed = true
				}
			}
		}
		if !changed {
			break
		}
	}

	// Collapse mid-sentence hesitation interjections.
	midFillers := []string{"，呃，", "，嗯，", "，额，", "，那个，", ",呃,", ",嗯,"}
	for _, f := range midFillers {
		s = strings.ReplaceAll(s, f, "，")
	}

	// Collapse immediate 2-4 rune Chinese stutter repetitions (e.g. "帮我帮我查一下" -> "帮我查一下").
	runes := []rune(s)
	out := make([]rune, 0, len(runes))
	for i := 0; i < len(runes); {
		deduped := false
		for w := 3; w >= 2; w-- {
			if i+2*w <= len(runes) && allHan(runes[i:i+w]) && runesEqual(runes[i:i+w], runes[i+w:i+2*w]) {
				out = append(out, runes[i:i+w]...)
				i += 2 * w
				deduped = true
				break
			}
		}
		if !deduped {
			out = append(out, runes[i])
			i++
		}
	}
	s = strings.TrimSpace(string(out))

	// Tidy duplicate punctuation.
	for _, dup := range []string{"，，", "。。", "？？", "！！"} {
		single := string([]rune(dup)[0])
		for strings.Contains(s, dup) {
			s = strings.ReplaceAll(s, dup, single)
		}
	}
	return s
}

func allHan(rs []rune) bool {
	for _, r := range rs {
		if !unicode.Is(unicode.Han, r) {
			return false
		}
	}
	return len(rs) > 0
}

func runesEqual(a, b []rune) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func replaceCaseInsensitive(s, wrong, right string) (string, int) {
	if wrong == "" || wrong == right {
		return s, 0
	}
	// Fast check for pure-non-ASCII rules (Chinese strings).
	if !hasASCIIAlpha(wrong) {
		n := strings.Count(s, wrong)
		if n == 0 {
			return s, 0
		}
		return strings.ReplaceAll(s, wrong, right), n
	}

	lowerS := strings.ToLower(s)
	lowerW := strings.ToLower(wrong)
	if !strings.Contains(lowerS, lowerW) {
		return s, 0
	}
	// Note: ToLower on mixed UTF-8 can change byte offsets only for rare non-ASCII runes,
	// so operate safely on rune slices when replacing ASCII phrases.
	sRunes := []rune(s)
	wRunes := []rune(lowerW)
	wLen := len(wRunes)
	var sb strings.Builder
	count := 0
	for i := 0; i < len(sRunes); {
		if i+wLen <= len(sRunes) && matchLowerRunes(sRunes[i:i+wLen], wRunes) {
			// Respect ASCII word boundaries so "pr" doesn't corrupt "print".
			prevOK := i == 0 || !isASCIITokenChar(sRunes[i-1])
			nextOK := i+wLen == len(sRunes) || !isASCIITokenChar(sRunes[i+wLen])
			if prevOK && nextOK {
				sb.WriteString(right)
				i += wLen
				count++
				continue
			}
		}
		sb.WriteRune(sRunes[i])
		i++
	}
	return sb.String(), count
}

func matchLowerRunes(a, lowerTarget []rune) bool {
	if len(a) != len(lowerTarget) {
		return false
	}
	for i := range a {
		if unicode.ToLower(a[i]) != lowerTarget[i] {
			return false
		}
	}
	return true
}

func hasASCIIAlpha(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') {
			return true
		}
	}
	return false
}

func isASCIITokenChar(r rune) bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_'
}

type asciiTarget struct {
	canonical string
	lower     string
	skeleton  string
}

func buildASCIITargets(userCustom []string) []asciiTarget {
	seen := make(map[string]struct{}, len(asciiFuzzyTargets)+len(userCustom))
	out := make([]asciiTarget, 0, len(asciiFuzzyTargets)+len(userCustom))
	add := func(term string) {
		t := strings.TrimSpace(term)
		if len(t) < 2 || !isPureASCIITerm(t) {
			return
		}
		low := strings.ToLower(t)
		if _, ok := seen[low]; ok {
			return
		}
		seen[low] = struct{}{}
		out = append(out, asciiTarget{
			canonical: t,
			lower:     low,
			skeleton:  phoneticSkeletonASCII(low),
		})
	}
	for _, t := range userCustom {
		add(t)
	}
	for _, t := range asciiFuzzyTargets {
		add(t)
	}
	return out
}

func isPureASCIITerm(s string) bool {
	hasAlpha := false
	for _, r := range s {
		if r > 127 || !isASCIITokenChar(r) {
			return false
		}
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') {
			hasAlpha = true
		}
	}
	return hasAlpha
}

// phoneticSkeletonASCII produces a lightweight Soundex-like consonant skeleton for fuzzy phonetic matching.
func phoneticSkeletonASCII(low string) string {
	var b strings.Builder
	var prev byte
	for i := 0; i < len(low); i++ {
		c := low[i]
		if c == '-' || c == '_' {
			continue
		}
		// Normalize phonetically confusable letters
		switch c {
		case 'k', 'q':
			c = 'c'
		case 'z':
			c = 's'
		case 'v':
			c = 'f'
		case 'y':
			c = 'i'
		}
		if i > 0 && (c == 'a' || c == 'e' || c == 'i' || c == 'o' || c == 'u' || c == 'h') {
			continue
		}
		if c != prev {
			b.WriteByte(c)
			prev = c
		}
	}
	return b.String()
}

func correctASCIITokens(text string, targets []asciiTarget) (string, int) {
	runes := []rune(text)
	var sb strings.Builder
	sb.Grow(len(text))
	replacements := 0

	for i := 0; i < len(runes); {
		if !isASCIITokenChar(runes[i]) {
			sb.WriteRune(runes[i])
			i++
			continue
		}
		j := i
		for j < len(runes) && isASCIITokenChar(runes[j]) {
			j++
		}
		tok := string(runes[i:j])
		i = j

		if repl, ok := matchASCIITarget(tok, targets); ok && repl != tok {
			sb.WriteString(repl)
			replacements++
		} else {
			sb.WriteString(tok)
		}
	}
	return sb.String(), replacements
}

func matchASCIITarget(tok string, targets []asciiTarget) (string, bool) {
	low := strings.ToLower(tok)
	// Exact case normalization (e.g. "k8s" -> "K8s", "github" -> "GitHub").
	for _, t := range targets {
		if t.lower == low {
			return t.canonical, true
		}
	}
	// Only fuzzy-correct tokens of length >= 4 to avoid mutating short English words ("go", "is", "to", "for").
	if len(low) < 4 {
		return "", false
	}
	// Skip very common English words that happen to be close to tech terms.
	switch low {
	case "code", "core", "come", "port", "post", "push", "pull", "mode", "node", "good", "look", "work", "word", "open", "close", "clean", "clear", "cloud", "swiftly", "dockerize":
		return "", false
	}
	tokSkel := phoneticSkeletonASCII(low)
	bestDist := 99
	bestCanon := ""
	for _, t := range targets {
		if len(t.lower) < 4 {
			continue
		}
		maxDist := 1
		if len(t.lower) >= 7 {
			maxDist = 2
		}
		if absInt(len(low)-len(t.lower)) > maxDist {
			continue
		}
		d := damerauLevenshtein(low, t.lower)
		if d <= maxDist && (d < bestDist || (d == bestDist && tokSkel == t.skeleton)) {
			// Require matching first letter OR identical phonetic skeleton to prevent false positives.
			if low[0] == t.lower[0] || tokSkel == t.skeleton {
				bestDist = d
				bestCanon = t.canonical
			}
		}
	}
	if bestCanon != "" {
		return bestCanon, true
	}
	return "", false
}

func damerauLevenshtein(a, b string) int {
	la, lb := len(a), len(b)
	if la == 0 {
		return lb
	}
	if lb == 0 {
		return la
	}
	dp := make([][]int, la+1)
	for i := range dp {
		dp[i] = make([]int, lb+1)
		dp[i][0] = i
	}
	for j := 0; j <= lb; j++ {
		dp[0][j] = j
	}
	for i := 1; i <= la; i++ {
		for j := 1; j <= lb; j++ {
			cost := 1
			if a[i-1] == b[j-1] {
				cost = 0
			}
			m := min3(dp[i-1][j]+1, dp[i][j-1]+1, dp[i-1][j-1]+cost)
			if i > 1 && j > 1 && a[i-1] == b[j-2] && a[i-2] == b[j-1] {
				if trans := dp[i-2][j-2] + 1; trans < m {
					m = trans
				}
			}
			dp[i][j] = m
		}
	}
	return dp[la][lb]
}

func min3(a, b, c int) int {
	if b < a {
		a = b
	}
	if c < a {
		a = c
	}
	return a
}

func absInt(x int) int {
	if x < 0 {
		return -x
	}
	return x
}

// Lightweight homophone equivalence groups for Chinese user custom dictionary terms.
var zhHomophoneGroups = []string{
	"鱼渔余于愚娱语羽雨宇",
	"肥飞菲非霏",
	"测侧策册",
	"单丹担耽",
	"服符福伏副复",
	"库酷裤苦",
	"码马玛蚂",
	"云运匀允",
	"端段断锻",
	"音因阴殷银",
	"声生升胜省",
	"模魔莫末墨",
	"智志治制质",
	"能宁凝",
	"猫毛茅锚",
	"豆斗逗窦",
	"包保宝报暴",
	"虾夏下霞",
	"问文闻稳",
	"千迁签谦前",
	"团湍暖",
	"子紫资兹",
	"配佩培赔",
	"置志制质",
	"日入",
	"志致智治",
	"键建见件渐",
	"盘判盼",
	"检简减件见",
	"查察插茶",
	"构够购狗",
	"建件健渐",
	"部布步补",
	"署数树属",
	"框旷况",
	"架加家佳假",
	"链连联炼",
	"接节结街",
}

var zhRuneToGroup = func() map[rune]int {
	m := make(map[rune]int, 256)
	for idx, grp := range zhHomophoneGroups {
		for _, r := range grp {
			if _, exists := m[r]; !exists {
				m[r] = idx + 1
			}
		}
	}
	return m
}()

func extractChineseTerms(terms []string) []string {
	var out []string
	seen := make(map[string]struct{})
	for _, t := range terms {
		t = strings.TrimSpace(t)
		rc := utf8.RuneCountInString(t)
		if rc < 2 || rc > 8 {
			continue
		}
		if !allHan([]rune(t)) {
			continue
		}
		if _, ok := seen[t]; ok {
			continue
		}
		seen[t] = struct{}{}
		out = append(out, t)
	}
	return out
}

func correctChinesePhoneticTerms(text string, terms []string) (string, int) {
	runes := []rune(text)
	replacements := 0
	for _, term := range terms {
		tRunes := []rune(term)
		n := len(tRunes)
		if n < 2 || n > len(runes) {
			continue
		}
		for i := 0; i <= len(runes)-n; i++ {
			seg := runes[i : i+n]
			if runesEqual(seg, tRunes) {
				continue
			}
			if !allHan(seg) {
				continue
			}
			if isChinesePhoneticMatch(seg, tRunes) {
				copy(runes[i:i+n], tRunes)
				replacements++
				i += n - 1
			}
		}
	}
	if replacements == 0 {
		return text, 0
	}
	return string(runes), replacements
}

// isChinesePhoneticMatch returns true when every character matches either identically
// or within the same homophone group, with at least one exact match (for 2-char terms)
// or >= n-1 matching characters with all diffs in homophone groups.
func isChinesePhoneticMatch(seg, target []rune) bool {
	exact := 0
	homophone := 0
	for i := range seg {
		if seg[i] == target[i] {
			exact++
			continue
		}
		g1 := zhRuneToGroup[seg[i]]
		g2 := zhRuneToGroup[target[i]]
		if g1 != 0 && g1 == g2 {
			homophone++
			continue
		}
		return false
	}
	if homophone == 0 {
		return false
	}
	// For 2-char terms, require 1 exact char + 1 homophone char to avoid over-triggering.
	if len(seg) == 2 {
		return exact == 1 && homophone == 1
	}
	return exact >= 1
}
