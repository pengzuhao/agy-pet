package control

import (
	_ "embed"
	"strings"
	"sync"
	"unicode"
)

//go:embed pinyin_table.txt
var rawPinyinTable string

const (
	cjkStart rune = 0x4E00
	cjkEnd   rune = 0x9FFF
	cjkCount int  = int(cjkEnd-cjkStart) + 1
)

var (
	pinyinOnce  sync.Once
	pinyinTable [cjkCount]string
)

// polyphoneReadings supplies common Mandarin surname and given-name alternative readings
// where single-reading transliteration (e.g. ICU) can pick the non-surname pronunciation.
var polyphoneReadings = map[rune][]string{
	'曾': {"zeng", "ceng"},
	'解': {"xie", "jie"},
	'单': {"shan", "dan"},
	'区': {"ou", "qu"},
	'朴': {"piao", "pu"},
	'乐': {"yue", "le"},
	'仇': {"qiu", "chou"},
	'查': {"zha", "cha"},
	'繁': {"po", "fan"},
	'盖': {"ge", "gai"},
	'秘': {"bi", "mi"},
	'缪': {"miao", "mou"},
	'种': {"chong", "zhong"},
	'柏': {"bo", "bai"},
	'折': {"she", "zhe"},
	'员': {"yun", "yuan"},
	'宿': {"su", "xiu"},
	'能': {"nai", "neng"},
	'祭': {"zhai", "ji"},
	'洗': {"xian", "xi"},
	'冼': {"xian"},
	'乜': {"nie", "mie"},
	'翟': {"zhai", "di"},
	'尉': {"yu", "wei"},
	'句': {"gou", "ju"},
	'长': {"chang", "zhang"},
	'朝': {"chao", "zhao"},
	'重': {"chong", "zhong"},
	'行': {"xing", "hang"},
	'藏': {"zang", "cang"},
	'角': {"jue", "jiao"},
	'弹': {"tan", "dan"},
	'调': {"diao", "tiao"},
	'校': {"xiao", "jiao"},
	'传': {"chuan", "zhuan"},
	'参': {"can", "shen"},
	'会': {"hui", "kuai"},
	'茜': {"qian", "xi"},
	'娜': {"na", "nuo"},
	'奇': {"qi", "ji"},
	'筠': {"yun", "jun"},
	'蔚': {"yu", "wei"},
	'卜': {"bu", "bo"},
	'车': {"che", "ju"},
	'薄': {"bo", "bao"},
	'便': {"bian", "pian"},
	'差': {"chai", "cha"},
	'称': {"cheng", "chen"},
	'度': {"du", "duo"},
	'否': {"fou", "pi"},
	'还': {"huan", "hai"},
	'劲': {"jin", "jing"},
	'模': {"mo", "mu"},
	'扁': {"pian", "bian"},
	'率': {"lv", "shuai"},
	'塞': {"sai", "se"},
	'省': {"sheng", "xing"},
	'系': {"xi", "ji"},
	'粘': {"nian", "zhan"},
	'降': {"jiang", "xiang"},
	'阿': {"a", "e"},
	'吕': {"lv", "lu"},
	'绿': {"lv", "lu"},
	'女': {"nv", "nu"},
	'旅': {"lv", "lu"},
	'律': {"lv", "lu"},
	'虑': {"lv", "lu"},
	'葛': {"ge"},
	'任': {"ren"},
	'华': {"hua"},
	'过': {"guo"},
	'都': {"du", "dou"},
	'纪': {"ji"},
	'盛': {"sheng"},
	'陆': {"lu"},
	'贾': {"jia"},
	'沈': {"shen"},
	'曲': {"qu"},
	'强': {"qiang"},
	'宁': {"ning"},
	'应': {"ying"},
	'万': {"wan"},
	'燕': {"yan"},
	'范': {"fan"},
	'冯': {"feng"},
	'俞': {"yu"},
	'余': {"yu"},
	'于': {"yu"},
	'叶': {"ye"},
}

func initPinyinTable() {
	pinyinOnce.Do(func() {
		fields := strings.Fields(rawPinyinTable)
		limit := len(fields)
		if limit > cjkCount {
			limit = cjkCount
		}
		for i := 0; i < limit; i++ {
			if fields[i] != "-" {
				pinyinTable[i] = fields[i]
			}
		}
	})
}

func normalizePinyinASCII(s string) string {
	s = strings.ToLower(strings.TrimSpace(s))
	s = strings.ReplaceAll(s, "ü", "u")
	s = strings.ReplaceAll(s, "v", "u")
	return s
}

func lookupRunePinyins(r rune) []string {
	initPinyinTable()
	var out []string
	seen := make(map[string]bool, 3)
	add := func(s string) {
		n := normalizePinyinASCII(s)
		if n == "" || seen[n] {
			return
		}
		seen[n] = true
		out = append(out, n)
	}
	if alts, ok := polyphoneReadings[r]; ok {
		for _, a := range alts {
			add(a)
		}
	}
	if r >= cjkStart && r <= cjkEnd {
		if base := pinyinTable[int(r-cjkStart)]; base != "" {
			add(base)
		}
	}
	return out
}

type sylToken struct {
	raw     rune     // original rune when isHan is true
	options []string // normalized toneless pinyin or lowercase ASCII token
	isHan   bool
	isASCII bool
}

func isContactSeparator(r rune) bool {
	if unicode.IsSpace(r) {
		return true
	}
	switch r {
	case '-', '_', '·', '•', '.', '/', '\\', '|', '｜',
		'(', ')', '（', '）', '[', ']', '【', '】',
		':', '：', ',', '，', '、', '—', '–', '~', '@':
		return true
	default:
		return false
	}
}

func tokenizeForPinyin(s string) []sylToken {
	var tokens []sylToken
	var asciiBuf strings.Builder
	flushASCII := func() {
		if asciiBuf.Len() == 0 {
			return
		}
		w := normalizePinyinASCII(asciiBuf.String())
		asciiBuf.Reset()
		if w != "" {
			tokens = append(tokens, sylToken{
				options: []string{w},
				isASCII: true,
			})
		}
	}

	for _, r := range strings.TrimSpace(s) {
		if isContactSeparator(r) {
			flushASCII()
			continue
		}
		if r >= cjkStart && r <= cjkEnd {
			flushASCII()
			opts := lookupRunePinyins(r)
			if len(opts) > 0 {
				tokens = append(tokens, sylToken{
					raw:     r,
					options: opts,
					isHan:   true,
				})
			}
			continue
		}
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == 'ü' || r == 'Ü' {
			asciiBuf.WriteRune(unicode.ToLower(r))
			continue
		}
		// Keep other non-ASCII letters/symbols out of pinyin tokens while splitting cleanly.
		flushASCII()
	}
	flushASCII()
	return tokens
}

// isPureASCIIAlphaQuery returns true when s contains only ASCII letters/ü and separators.
func isPureASCIIAlphaQuery(s string) (joined string, ok bool) {
	var b strings.Builder
	for _, r := range strings.TrimSpace(s) {
		if isContactSeparator(r) {
			continue
		}
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || r == 'ü' || r == 'Ü' {
			b.WriteRune(unicode.ToLower(r))
			continue
		}
		return "", false
	}
	joined = normalizePinyinASCII(b.String())
	if joined == "" {
		return "", false
	}
	return joined, true
}

// splitContactSegments returns the trimmed full string first followed by unique split segments
// (e.g. "中工-王卓阳" -> ["中工-王卓阳", "中工", "王卓阳"]).
func splitContactSegments(name string) []string {
	full := strings.TrimSpace(name)
	if full == "" {
		return nil
	}
	out := []string{full}
	seen := map[string]bool{strings.ToLower(full): true}
	var buf strings.Builder
	flush := func() {
		seg := strings.TrimSpace(buf.String())
		buf.Reset()
		if seg == "" {
			return
		}
		key := strings.ToLower(seg)
		if seen[key] {
			return
		}
		seen[key] = true
		out = append(out, seg)
	}
	for _, r := range full {
		if isContactSeparator(r) {
			flush()
			continue
		}
		buf.WriteRune(r)
	}
	flush()
	return out
}

// fuzzyCanonicalSyllable folds common Mandarin ASR confusions:
//   - retroflex/flat initials: zh->z, ch->c, sh->s
//   - front/back nasal finals: ang->an, eng->en, ing->in, iang->ian, uang->uan
//   - dialect confusions: l->n, f->h
//   - ü/v already folded to u in normalizePinyinASCII
func fuzzyCanonicalSyllable(syl string) string {
	s := normalizePinyinASCII(syl)
	if s == "" {
		return ""
	}
	switch {
	case strings.HasPrefix(s, "zh"):
		s = "z" + s[2:]
	case strings.HasPrefix(s, "ch"):
		s = "c" + s[2:]
	case strings.HasPrefix(s, "sh"):
		s = "s" + s[2:]
	case strings.HasPrefix(s, "l"):
		s = "n" + s[1:]
	case strings.HasPrefix(s, "f"):
		s = "h" + s[1:]
	}
	if strings.HasSuffix(s, "ng") && len(s) > 3 {
		// ang->an, eng->en, ing->in, iang->ian, uang->uan, ong->on
		s = s[:len(s)-1]
	}
	return s
}

func tokenSharesExact(a, b sylToken) bool {
	for _, oa := range a.options {
		for _, ob := range b.options {
			if oa == ob {
				return true
			}
		}
	}
	return false
}

func tokenSharesFuzzy(a, b sylToken) bool {
	for _, oa := range a.options {
		fa := fuzzyCanonicalSyllable(oa)
		for _, ob := range b.options {
			if fa != "" && fa == fuzzyCanonicalSyllable(ob) {
				return true
			}
		}
	}
	return false
}

func joinedPinyinVariants(tokens []sylToken, maxVariants int) []string {
	if len(tokens) == 0 {
		return nil
	}
	if maxVariants <= 0 {
		maxVariants = 32
	}
	variants := []string{""}
	for _, tok := range tokens {
		next := make([]string, 0, len(variants)*len(tok.options))
		for _, prefix := range variants {
			for _, opt := range tok.options {
				next = append(next, prefix+opt)
				if len(next) >= maxVariants {
					break
				}
			}
			if len(next) >= maxVariants {
				break
			}
		}
		variants = next
	}
	return variants
}

func levenshteinASCII(a, b string) int {
	if a == b {
		return 0
	}
	la, lb := len(a), len(b)
	if la == 0 {
		return lb
	}
	if lb == 0 {
		return la
	}
	prev := make([]int, lb+1)
	cur := make([]int, lb+1)
	for j := 0; j <= lb; j++ {
		prev[j] = j
	}
	for i := 1; i <= la; i++ {
		cur[0] = i
		ai := a[i-1]
		for j := 1; j <= lb; j++ {
			cost := 1
			if ai == b[j-1] {
				cost = 0
			}
			del := prev[j] + 1
			ins := cur[j-1] + 1
			sub := prev[j-1] + cost
			best := del
			if ins < best {
				best = ins
			}
			if sub < best {
				best = sub
			}
			cur[j] = best
		}
		prev, cur = cur, prev
	}
	return prev[lb]
}
