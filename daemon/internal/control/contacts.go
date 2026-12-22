package control

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

const (
	MaxWeChatContacts       = 500
	MaxContactAliases       = 16
	MaxContactNoteRunes     = 80
	ContactAmbiguityGap     = 0.025
	ContactMinAutoScore     = 0.84
)

// WeChatContact stores a local WeChat remark/display name and optional spoken aliases.
type WeChatContact struct {
	ID        string    `json:"id"`
	Name      string    `json:"name"`
	Aliases   []string  `json:"aliases,omitempty"`
	Note      string    `json:"note,omitempty"`
	UpdatedAt time.Time `json:"updatedAt"`
}

// ContactCandidate describes one ranked fuzzy/homophone match candidate.
type ContactCandidate struct {
	ID          string  `json:"id"`
	Name        string  `json:"name"`
	MatchedTerm string  `json:"matchedTerm"`
	MatchType   string  `json:"matchType"` // exact | alias | segment | homophone | pinyin_input | fuzzy_pinyin | edit_distance
	Confidence  float64 `json:"confidence"`
}

// ContactResolution is the outcome of checking a voice-recognized recipient against local contacts.
type ContactResolution struct {
	Input       string             `json:"input"`
	Matched     bool               `json:"matched"`
	Corrected   bool               `json:"corrected"`
	Ambiguous   bool               `json:"ambiguous,omitempty"`
	Canonical   string             `json:"canonical"`
	MatchedTerm string             `json:"matchedTerm,omitempty"`
	MatchType   string             `json:"matchType,omitempty"`
	Confidence  float64            `json:"confidence,omitempty"`
	Reason      string             `json:"reason,omitempty"`
	Candidates  []ContactCandidate `json:"candidates,omitempty"`
}

// MatchTypeLabel returns a concise Chinese description for UI display and confirmation cards.
func MatchTypeLabel(matchType string) string {
	switch matchType {
	case "exact":
		return "精确匹配"
	case "alias":
		return "别名匹配"
	case "segment":
		return "备注名匹配"
	case "homophone":
		return "同音字纠错"
	case "pinyin_input":
		return "拼音匹配"
	case "fuzzy_pinyin":
		return "模糊拼音纠错"
	case "edit_distance":
		return "近音纠错"
	default:
		return "联系人匹配"
	}
}

// IsWeChatApp reports whether raw refers to WeChat (微信 / WeChat).
func IsWeChatApp(raw string) bool {
	for _, c := range AppCandidates(raw) {
		if strings.EqualFold(c, "WeChat") {
			return true
		}
	}
	return false
}

// ContactStore persists local WeChat contacts safely with 0600 permissions and atomic writes.
type ContactStore struct {
	mu       sync.RWMutex
	path     string
	contacts []WeChatContact
}

// NewContactStore loads existing contacts from path (or stays in memory when path is empty).
func NewContactStore(path string) (*ContactStore, error) {
	s := &ContactStore{
		path:     strings.TrimSpace(path),
		contacts: []WeChatContact{},
	}
	if s.path != "" {
		if err := s.load(); err != nil {
			return nil, err
		}
	}
	return s, nil
}

func (s *ContactStore) load() error {
	data, err := os.ReadFile(s.path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("read wechat contacts %s: %w", s.path, err)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return nil
	}
	var list []WeChatContact
	if err := json.Unmarshal(data, &list); err != nil {
		return fmt.Errorf("parse wechat contacts %s: %w", s.path, err)
	}
	cleaned := make([]WeChatContact, 0, len(list))
	seenID := make(map[string]bool, len(list))
	for _, c := range list {
		norm, err := normalizeContactInput(c)
		if err != nil {
			continue
		}
		if norm.ID == "" || seenID[norm.ID] {
			norm.ID = newContactID()
		}
		seenID[norm.ID] = true
		if norm.UpdatedAt.IsZero() {
			norm.UpdatedAt = time.Now()
		}
		cleaned = append(cleaned, norm)
		if len(cleaned) >= MaxWeChatContacts {
			break
		}
	}
	s.contacts = cleaned
	return nil
}

func (s *ContactStore) saveLocked() error {
	if s.path == "" {
		return nil
	}
	dir := filepath.Dir(s.path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fmt.Errorf("mkdir contacts dir: %w", err)
	}
	data, err := json.MarshalIndent(s.contacts, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal wechat contacts: %w", err)
	}
	data = append(data, '\n')
	tmp := s.path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return fmt.Errorf("write temp contacts file: %w", err)
	}
	if err := os.Rename(tmp, s.path); err != nil {
		_ = os.Remove(tmp)
		return fmt.Errorf("commit contacts file: %w", err)
	}
	return nil
}

func newContactID() string {
	var b [6]byte
	_, _ = rand.Read(b[:])
	return "wc-" + hex.EncodeToString(b[:])
}

func normalizeContactInput(in WeChatContact) (WeChatContact, error) {
	name := strings.TrimSpace(in.Name)
	if name == "" {
		return WeChatContact{}, fmt.Errorf("联系人名称不能为空")
	}
	if len([]rune(name)) > MaxRecipRunes || containsControlChar(name) {
		return WeChatContact{}, fmt.Errorf("联系人名称过长（最多 %d 字）或包含非法字符", MaxRecipRunes)
	}
	note := strings.TrimSpace(in.Note)
	if containsControlChar(note) {
		note = ""
	}
	if r := []rune(note); len(r) > MaxContactNoteRunes {
		note = string(r[:MaxContactNoteRunes])
	}
	aliases := make([]string, 0, len(in.Aliases))
	seen := map[string]bool{strings.ToLower(name): true}
	for _, raw := range in.Aliases {
		a := strings.TrimSpace(raw)
		if a == "" || containsControlChar(a) || len([]rune(a)) > MaxRecipRunes {
			continue
		}
		k := strings.ToLower(a)
		if seen[k] {
			continue
		}
		seen[k] = true
		aliases = append(aliases, a)
		if len(aliases) >= MaxContactAliases {
			break
		}
	}
	return WeChatContact{
		ID:        strings.TrimSpace(in.ID),
		Name:      name,
		Aliases:   aliases,
		Note:      note,
		UpdatedAt: in.UpdatedAt,
	}, nil
}

func cloneContact(c WeChatContact) WeChatContact {
	if len(c.Aliases) > 0 {
		c.Aliases = append([]string(nil), c.Aliases...)
	}
	return c
}

// List returns a copy of all saved WeChat contacts.
func (s *ContactStore) List() []WeChatContact {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]WeChatContact, len(s.contacts))
	for i, c := range s.contacts {
		out[i] = cloneContact(c)
	}
	return out
}

// Count returns the number of saved contacts.
func (s *ContactStore) Count() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.contacts)
}

// Upsert inserts or updates a contact (matching by ID if provided, otherwise case-insensitive exact Name).
func (s *ContactStore) Upsert(in WeChatContact) (WeChatContact, bool, error) {
	norm, err := normalizeContactInput(in)
	if err != nil {
		return WeChatContact{}, false, err
	}
	norm.UpdatedAt = time.Now()

	s.mu.Lock()
	defer s.mu.Unlock()

	idx := -1
	if norm.ID != "" {
		for i := range s.contacts {
			if s.contacts[i].ID == norm.ID {
				idx = i
				break
			}
		}
	}
	if idx < 0 {
		want := strings.ToLower(norm.Name)
		for i := range s.contacts {
			if strings.ToLower(s.contacts[i].Name) == want {
				idx = i
				break
			}
		}
	}

	if idx >= 0 {
		norm.ID = s.contacts[idx].ID
		s.contacts[idx] = norm
		if err := s.saveLocked(); err != nil {
			return WeChatContact{}, false, err
		}
		return cloneContact(norm), false, nil
	}

	if len(s.contacts) >= MaxWeChatContacts {
		return WeChatContact{}, false, fmt.Errorf("联系人数量已达上限（最多 %d 个）", MaxWeChatContacts)
	}
	if norm.ID == "" {
		norm.ID = newContactID()
	}
	s.contacts = append(s.contacts, norm)
	if err := s.saveLocked(); err != nil {
		return WeChatContact{}, false, err
	}
	return cloneContact(norm), true, nil
}

// ImportContacts merges a batch of structured contacts.
func (s *ContactStore) ImportContacts(items []WeChatContact) (added, updated int, err error) {
	if len(items) == 0 {
		return 0, 0, fmt.Errorf("没有可导入的联系人")
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now()
	changed := false
	for _, raw := range items {
		norm, nErr := normalizeContactInput(raw)
		if nErr != nil {
			continue
		}
		norm.UpdatedAt = now
		want := strings.ToLower(norm.Name)
		idx := -1
		for i := range s.contacts {
			if strings.ToLower(s.contacts[i].Name) == want {
				idx = i
				break
			}
		}
		if idx >= 0 {
			// Merge aliases rather than wiping existing spoken aliases on batch import.
			merged := mergeAliases(s.contacts[idx].Name, s.contacts[idx].Aliases, norm.Aliases)
			s.contacts[idx].Aliases = merged
			if norm.Note != "" {
				s.contacts[idx].Note = norm.Note
			}
			s.contacts[idx].UpdatedAt = now
			updated++
			changed = true
			continue
		}
		if len(s.contacts) >= MaxWeChatContacts {
			break
		}
		norm.ID = newContactID()
		s.contacts = append(s.contacts, norm)
		added++
		changed = true
	}
	if !changed {
		return 0, 0, fmt.Errorf("未识别到有效的联系人条目")
	}
	if err := s.saveLocked(); err != nil {
		return 0, 0, err
	}
	return added, updated, nil
}

// ImportText parses newline-separated contact entries:
//   - "中工-王卓阳"
//   - "中工-王卓阳 | 卓阳, 小王"
//   - "中工-王卓阳 | 卓阳, 小王 | 项目负责人"
func (s *ContactStore) ImportText(raw string) (added, updated int, err error) {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	items := make([]WeChatContact, 0, len(lines))
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		// Normalize fullwidth pipe to ASCII pipe before splitting fields.
		normLine := strings.ReplaceAll(line, "｜", "|")
		parts := strings.SplitN(normLine, "|", 3)
		name := strings.TrimSpace(parts[0])
		if name == "" {
			continue
		}
		var aliases []string
		var note string
		if len(parts) >= 2 {
			aliases = splitAliasText(parts[1])
		}
		if len(parts) == 3 {
			note = strings.TrimSpace(parts[2])
		}
		items = append(items, WeChatContact{
			Name:    name,
			Aliases: aliases,
			Note:    note,
		})
	}
	return s.ImportContacts(items)
}

func splitAliasText(raw string) []string {
	var out []string
	for _, p := range strings.FieldsFunc(raw, func(r rune) bool {
		return r == ',' || r == '，' || r == '、' || r == ';' || r == '；' || r == '\t'
	}) {
		t := strings.TrimSpace(p)
		if t != "" {
			out = append(out, t)
		}
	}
	return out
}

func mergeAliases(name string, existing, incoming []string) []string {
	seen := map[string]bool{strings.ToLower(strings.TrimSpace(name)): true}
	out := make([]string, 0, len(existing)+len(incoming))
	for _, list := range [][]string{existing, incoming} {
		for _, a := range list {
			t := strings.TrimSpace(a)
			if t == "" || containsControlChar(t) || len([]rune(t)) > MaxRecipRunes {
				continue
			}
			k := strings.ToLower(t)
			if seen[k] {
				continue
			}
			seen[k] = true
			out = append(out, t)
			if len(out) >= MaxContactAliases {
				return out
			}
		}
	}
	return out
}

// Delete removes the contact with the given ID.
func (s *ContactStore) Delete(id string) error {
	id = strings.TrimSpace(id)
	if id == "" {
		return fmt.Errorf("联系人 ID 不能为空")
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	idx := -1
	for i := range s.contacts {
		if s.contacts[i].ID == id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return fmt.Errorf("未找到指定联系人")
	}
	s.contacts = append(s.contacts[:idx], s.contacts[idx+1:]...)
	return s.saveLocked()
}

// Resolve checks recipient against stored WeChat contacts using literal, alias, remark segment,
// toneless homophone (polyphone-aware), fuzzy Mandarin pinyin, and conservative edit distance.
func (s *ContactStore) Resolve(recipient string) ContactResolution {
	raw := strings.TrimSpace(recipient)
	res := ContactResolution{
		Input:     raw,
		Canonical: raw,
	}
	if raw == "" || s == nil {
		return res
	}

	contacts := s.List()
	if len(contacts) == 0 {
		return res
	}

	qLow := strings.ToLower(raw)
	qTokens := tokenizeForPinyin(raw)
	qASCII, isASCIIQuery := isPureASCIIAlphaQuery(raw)

	var candidates []ContactCandidate
	for _, c := range contacts {
		bestTerm, bestType, bestScore := scoreContact(raw, qLow, qTokens, qASCII, isASCIIQuery, c)
		if bestScore < ContactMinAutoScore {
			continue
		}
		candidates = append(candidates, ContactCandidate{
			ID:          c.ID,
			Name:        c.Name,
			MatchedTerm: bestTerm,
			MatchType:   bestType,
			Confidence:  roundConfidence(bestScore),
		})
	}

	if len(candidates) == 0 {
		return res
	}

	sort.SliceStable(candidates, func(i, j int) bool {
		if candidates[i].Confidence != candidates[j].Confidence {
			return candidates[i].Confidence > candidates[j].Confidence
		}
		// Tie-break shorter exact names ahead of long remark names when scores match identically.
		return len([]rune(candidates[i].Name)) < len([]rune(candidates[j].Name))
	})
	if len(candidates) > 5 {
		candidates = candidates[:5]
	}

	top := candidates[0]
	res.Candidates = candidates
	res.MatchedTerm = top.MatchedTerm
	res.MatchType = top.MatchType
	res.Confidence = top.Confidence

	// Exact literal match on canonical name always wins unambiguously.
	if top.MatchType == "exact" && strings.EqualFold(top.Name, raw) {
		res.Matched = true
		res.Corrected = false
		res.Canonical = top.Name
		return res
	}

	// Refuse blind auto-correction when multiple distinct contacts tie too closely.
	if len(candidates) >= 2 && top.Confidence-candidates[1].Confidence <= ContactAmbiguityGap {
		names := make([]string, 0, 3)
		for _, cand := range candidates {
			if top.Confidence-cand.Confidence <= ContactAmbiguityGap && len(names) < 3 {
				names = append(names, cand.Name)
			}
		}
		res.Matched = true
		res.Ambiguous = true
		res.Corrected = false
		res.Canonical = raw
		res.Reason = fmt.Sprintf("「%s」匹配到多个相近联系人（%s），未自动替换，请核对", raw, strings.Join(names, " / "))
		return res
	}

	res.Matched = true
	res.Canonical = top.Name
	res.Corrected = top.Name != raw
	if res.Corrected {
		res.Reason = fmt.Sprintf("「%s」→「%s」（%s）", raw, top.Name, MatchTypeLabel(top.MatchType))
	}
	return res
}

func scoreContact(raw, qLow string, qTokens []sylToken, qASCII string, isASCIIQuery bool, c WeChatContact) (term, matchType string, score float64) {
	// 1. Exact literal match on canonical contact name.
	if strings.ToLower(c.Name) == qLow {
		return c.Name, "exact", 1.0
	}

	best := func(candTerm, candType string, candScore float64) {
		if candScore > score {
			term = candTerm
			matchType = candType
			score = candScore
		}
	}

	// 2. Exact literal match on aliases.
	for _, a := range c.Aliases {
		if strings.ToLower(a) == qLow {
			best(a, "alias", 0.985)
		}
	}

	// 3. Evaluate full name, remark segments (e.g. "中工-王卓阳" -> "王卓阳"), and aliases.
	segs := splitContactSegments(c.Name)
	for i, seg := range segs {
		isFull := i == 0
		segPenalty := 0.0
		if !isFull {
			segPenalty = 0.004
		}
		if !isFull && strings.ToLower(seg) == qLow {
			best(seg, "segment", 0.982)
			continue
		}
		tType, tScore := scoreTermPinyin(raw, qTokens, qASCII, isASCIIQuery, seg)
		if tScore > 0 {
			best(seg, tType, tScore-segPenalty)
		}
	}
	for _, a := range c.Aliases {
		tType, tScore := scoreTermPinyin(raw, qTokens, qASCII, isASCIIQuery, a)
		if tScore > 0 {
			best(a, tType, tScore-0.002)
		}
	}

	return term, matchType, score
}

func scoreTermPinyin(raw string, qTokens []sylToken, qASCII string, isASCIIQuery bool, target string) (string, float64) {
	tTokens := tokenizeForPinyin(target)
	if len(tTokens) == 0 {
		return "", 0
	}

	// Pure ASCII pinyin input matching Chinese contact names/aliases (e.g. "wangzhuoyang" -> "王卓阳").
	if isASCIIQuery && len(qASCII) >= 4 && len(tTokens) >= 2 && hasHanToken(tTokens) {
		for _, v := range joinedPinyinVariants(tTokens, 32) {
			if qASCII == v {
				return "pinyin_input", 0.955
			}
		}
		// Fuzzy pinyin input for ASCII query (e.g. "wangzuoyang" -> "王卓阳").
		fuzzyQ := foldASCIIFuzzy(qASCII)
		for _, v := range joinedPinyinVariants(tTokens, 32) {
			if fuzzyQ != "" && fuzzyQ == foldASCIIFuzzy(v) {
				return "fuzzy_pinyin", 0.905
			}
		}
		return "", 0
	}

	// Syllable-based homophone, fuzzy Mandarin pinyin, and conservative edit distance require >= 2 syllables.
	if len(qTokens) < 2 || len(qTokens) != len(tTokens) {
		return "", 0
	}

	exactCount := 0
	fuzzyCount := 0
	sameHanzi := 0
	for i := range qTokens {
		if qTokens[i].isHan && tTokens[i].isHan && qTokens[i].raw == tTokens[i].raw {
			sameHanzi++
		}
		if tokenSharesExact(qTokens[i], tTokens[i]) {
			exactCount++
		} else if tokenSharesFuzzy(qTokens[i], tTokens[i]) {
			fuzzyCount++
		}
	}

	// Tier 3: Exact toneless pinyin homophone (polyphone-aware).
	if exactCount == len(qTokens) {
		bonus := float64(sameHanzi) * 0.004
		if bonus > 0.012 {
			bonus = 0.012
		}
		return "homophone", 0.96 + bonus
	}

	// Tier 5: Fuzzy Mandarin pinyin (zh/z, ch/c, sh/s, ang/an, eng/en, ing/in, l/n, f/h, v/u).
	if exactCount+fuzzyCount == len(qTokens) {
		// Guard 2-syllable names against double-fuzzy collisions (require at least 1 exact syllable).
		if len(qTokens) == 2 && exactCount == 0 {
			return "", 0
		}
		score := 0.925 - float64(fuzzyCount)*0.012 + float64(sameHanzi)*0.003
		if score > 0.945 {
			score = 0.945
		}
		return "fuzzy_pinyin", score
	}

	// Tier 6: Conservative Levenshtein distance on joined pinyin for >=3-syllable names
	// (requires matching first syllable so we never rewrite an unrelated surname).
	if len(qTokens) >= 3 && (tokenSharesExact(qTokens[0], tTokens[0]) || tokenSharesFuzzy(qTokens[0], tTokens[0])) {
		qVars := joinedPinyinVariants(qTokens, 16)
		tVars := joinedPinyinVariants(tTokens, 16)
		bestDist := 99
		bestLen := 0
		for _, qv := range qVars {
			for _, tv := range tVars {
				d := levenshteinASCII(qv, tv)
				if d < bestDist {
					bestDist = d
					bestLen = maxInt(len(qv), len(tv))
				}
			}
		}
		matchedSyl := exactCount + fuzzyCount
		if bestDist == 1 && bestLen >= 6 {
			return "edit_distance", 0.87 + float64(sameHanzi)*0.004
		}
		if bestDist == 2 && bestLen >= 10 && matchedSyl >= 2 {
			return "edit_distance", 0.845 + float64(sameHanzi)*0.004
		}
	}

	return "", 0
}

func hasHanToken(tokens []sylToken) bool {
	for _, t := range tokens {
		if t.isHan {
			return true
		}
	}
	return false
}

func foldASCIIFuzzy(s string) string {
	s = normalizePinyinASCII(s)
	s = strings.ReplaceAll(s, "zh", "z")
	s = strings.ReplaceAll(s, "ch", "c")
	s = strings.ReplaceAll(s, "sh", "s")
	s = strings.ReplaceAll(s, "ang", "an")
	s = strings.ReplaceAll(s, "eng", "en")
	s = strings.ReplaceAll(s, "ing", "in")
	return s
}

func roundConfidence(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return float64(int(v*1000+0.5)) / 1000
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
