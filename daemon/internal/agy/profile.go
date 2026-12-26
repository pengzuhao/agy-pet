package agy

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	// MaxProfileNotes caps the isolated pet notebook to keep prompt injection lightweight.
	MaxProfileNotes = 20
	// MaxProfileNoteRunes caps each pet notebook entry length.
	MaxProfileNoteRunes = 80
)

// ProfileNote aliases model.CompanionProfileNote so storage and API share one schema.
type ProfileNote = model.CompanionProfileNote

// DefaultProfilePath returns the isolated pet notebook file path
// (~/.config/agy-pet/companion_profile.json on macOS/Linux or %APPDATA%\agy-pet\companion_profile.json on Windows).
func DefaultProfilePath() string {
	if runtime.GOOS == "windows" {
		if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
			return filepath.Join(appData, "agy-pet", "companion_profile.json")
		}
	}
	home, err := os.UserHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		return "companion_profile.json"
	}
	return filepath.Join(home, ".config", "agy-pet", "companion_profile.json")
}

// ProfileStore manages the pet's isolated long-term notebook with atomic 0600 JSON persistence.
// It NEVER writes to any external knowledge vault (such as ~/.memloom/vault).
type ProfileStore struct {
	mu    sync.Mutex
	path  string
	notes []ProfileNote
	nowFn func() time.Time
}

// NewProfileStore loads existing notes from path (if present) and enforces the 20-note cap.
func NewProfileStore(path string) *ProfileStore {
	p := strings.TrimSpace(path)
	s := &ProfileStore{
		path:  p,
		notes: make([]ProfileNote, 0),
		nowFn: time.Now,
	}
	if p != "" {
		s.load()
	}
	return s
}

func (s *ProfileStore) load() {
	raw, err := os.ReadFile(s.path)
	if err != nil || len(raw) == 0 {
		return
	}
	var loaded []ProfileNote
	if err := json.Unmarshal(raw, &loaded); err != nil {
		return
	}
	cleaned := make([]ProfileNote, 0, len(loaded))
	seenKey := make(map[string]int, len(loaded))
	for _, n := range loaded {
		txt := sanitizeProfileNoteText(n.Text)
		if txt == "" {
			continue
		}
		key := normalizeProfileDedupKey(txt)
		if key == "" {
			continue
		}
		id := strings.TrimSpace(n.ID)
		if id == "" {
			id = generateProfileNoteID()
		}
		updatedAt := strings.TrimSpace(n.UpdatedAt)
		if updatedAt == "" {
			updatedAt = s.nowFn().UTC().Format(time.RFC3339)
		}
		note := ProfileNote{
			ID:        id,
			Text:      txt,
			UpdatedAt: updatedAt,
		}
		if idx, exists := seenKey[key]; exists {
			cleaned[idx] = note
		} else {
			seenKey[key] = len(cleaned)
			cleaned = append(cleaned, note)
		}
	}
	if len(cleaned) > MaxProfileNotes {
		cleaned = append([]ProfileNote(nil), cleaned[len(cleaned)-MaxProfileNotes:]...)
	}
	s.notes = cleaned
}

// Path returns the backing file path.
func (s *ProfileStore) Path() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.path
}

// List returns a non-nil copy of all stored notes.
func (s *ProfileStore) List() []ProfileNote {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := make([]ProfileNote, len(s.notes))
	copy(out, s.notes)
	return out
}

// Count returns the number of stored notes.
func (s *ProfileStore) Count() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.notes)
}

// Upsert inserts or updates a deduplicated preference note (capped at 20 notes, <= 80 runes)
// and persists atomically with 0600 permissions.
func (s *ProfileStore) Upsert(text string) (ProfileNote, bool, error) {
	cleaned := sanitizeProfileNoteText(text)
	if cleaned == "" {
		return ProfileNote{}, false, errors.New("profile note text is required")
	}
	dedupKey := normalizeProfileDedupKey(cleaned)
	if dedupKey == "" {
		return ProfileNote{}, false, errors.New("profile note text is required")
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	nowStr := s.nowFn().UTC().Format(time.RFC3339)
	for i := range s.notes {
		if normalizeProfileDedupKey(s.notes[i].Text) == dedupKey {
			s.notes[i].Text = cleaned
			s.notes[i].UpdatedAt = nowStr
			updated := s.notes[i]
			if err := s.persistLocked(); err != nil {
				return updated, false, err
			}
			return updated, false, nil
		}
	}

	note := ProfileNote{
		ID:        generateProfileNoteID(),
		Text:      cleaned,
		UpdatedAt: nowStr,
	}
	s.notes = append(s.notes, note)
	if len(s.notes) > MaxProfileNotes {
		s.notes = append([]ProfileNote(nil), s.notes[len(s.notes)-MaxProfileNotes:]...)
	}
	if err := s.persistLocked(); err != nil {
		return note, true, err
	}
	return note, true, nil
}

// Delete removes the note with the given ID and persists atomically.
func (s *ProfileStore) Delete(id string) (bool, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return false, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	idx := -1
	for i := range s.notes {
		if s.notes[i].ID == id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return false, nil
	}
	s.notes = append(s.notes[:idx], s.notes[idx+1:]...)
	if err := s.persistLocked(); err != nil {
		return true, err
	}
	return true, nil
}

// Clear removes all pet profile notes and persists an empty JSON array atomically.
func (s *ProfileStore) Clear() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.notes = make([]ProfileNote, 0)
	return s.persistLocked()
}

// FormatPromptBlock formats stored notes for CompanionBrain prompt injection.
// Returns "" when the notebook is empty.
func (s *ProfileStore) FormatPromptBlock() string {
	notes := s.List()
	if len(notes) == 0 {
		return ""
	}
	var sb strings.Builder
	sb.WriteString("\n[宠物专属小本本（仅记录主人日常偏好与约定）]\n")
	for _, n := range notes {
		sb.WriteString("- ")
		sb.WriteString(n.Text)
		sb.WriteByte('\n')
	}
	return sb.String()
}

func (s *ProfileStore) persistLocked() error {
	if s.path == "" {
		return nil
	}
	notes := s.notes
	if notes == nil {
		notes = make([]ProfileNote, 0)
	}
	return writeJSONAtomic0600(s.path, notes)
}

func writeJSONAtomic0600(path string, v any) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("mkdir %s: %w", dir, err)
	}
	data, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')

	tmp, err := os.CreateTemp(dir, ".agy-pet-mem-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()

	if runtime.GOOS != "windows" {
		if err := tmp.Chmod(0o600); err != nil {
			_ = tmp.Close()
			return err
		}
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		if runtime.GOOS == "windows" {
			_ = os.Remove(path)
			if err2 := os.Rename(tmpName, path); err2 != nil {
				return err2
			}
		} else {
			return err
		}
	}
	cleanup = false
	if runtime.GOOS != "windows" {
		_ = os.Chmod(path, 0o600)
	}
	return nil
}

func generateProfileNoteID() string {
	var b [6]byte
	if _, err := rand.Read(b[:]); err == nil {
		return "pn-" + hex.EncodeToString(b[:])
	}
	return fmt.Sprintf("pn-%d", time.Now().UnixNano())
}

func sanitizeProfileNoteText(raw string) string {
	s := strings.ReplaceAll(raw, "\r", " ")
	s = strings.ReplaceAll(s, "\n", " ")
	s = strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
	if s == "" {
		return ""
	}
	runes := []rune(s)
	if len(runes) > MaxProfileNoteRunes {
		s = strings.TrimSpace(string(runes[:MaxProfileNoteRunes]))
	}
	return s
}

func normalizeProfileDedupKey(s string) string {
	var sb strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		if unicode.IsSpace(r) || unicode.IsPunct(r) || unicode.IsSymbol(r) {
			continue
		}
		sb.WriteRune(r)
	}
	return sb.String()
}

// ExtractProfileNote is a pure, zero-LLM deterministic extractor that recognizes explicit user
// preference/identity/habit cues ("以后叫我…", "叫我…就好", "记住我喜欢…", "我喜欢…", "我不喜欢…",
// "别叫我…", "以后回答尽量…", "记住…") while ignoring questions and casual noise.
func ExtractProfileNote(userText string) string {
	raw := strings.TrimSpace(userText)
	if raw == "" {
		return ""
	}
	// Flatten newlines for single-note extraction.
	raw = strings.ReplaceAll(raw, "\r", " ")
	raw = strings.ReplaceAll(raw, "\n", " ")
	raw = strings.Join(strings.Fields(raw), " ")
	if len([]rune(raw)) < 4 {
		return ""
	}

	// Reject explicit questions right away.
	if strings.HasSuffix(raw, "?") || strings.HasSuffix(raw, "？") {
		return ""
	}
	lowerRaw := strings.ToLower(raw)
	questionMarkers := []string{
		"吗", "么", "什么", "怎么", "为什么", "为啥", "为何",
		"是不是", "能不能", "可以吗", "好不好", "有没有", "记得吗", "你还记得",
		"哪一个", "哪个", "多少", "几点", "谁",
	}
	for _, qm := range questionMarkers {
		if strings.Contains(lowerRaw, qm) {
			return ""
		}
	}

	// Try cue-based extraction in priority order (more specific cues first).
	type cueSpec struct {
		prefix        string
		stripPrefix   bool
		requireSuffix []string // optional: at least one suffix must appear after prefix
		minBodyRunes  int
	}
	cues := []cueSpec{
		{prefix: "记住我喜欢", stripPrefix: false, minBodyRunes: 1},
		{prefix: "记住我不喜欢", stripPrefix: false, minBodyRunes: 1},
		{prefix: "以后回答尽量", stripPrefix: false, minBodyRunes: 2},
		{prefix: "以后回复尽量", stripPrefix: false, minBodyRunes: 2},
		{prefix: "以后说话尽量", stripPrefix: false, minBodyRunes: 2},
		{prefix: "以后叫我", stripPrefix: false, minBodyRunes: 1},
		{prefix: "以后称呼我", stripPrefix: false, minBodyRunes: 1},
		{prefix: "别叫我", stripPrefix: false, minBodyRunes: 1},
		{prefix: "不要叫我", stripPrefix: false, minBodyRunes: 1},
		{prefix: "别喊我", stripPrefix: false, minBodyRunes: 1},
		{prefix: "叫我", stripPrefix: false, requireSuffix: []string{"就好", "就行", "吧"}, minBodyRunes: 1},
		{prefix: "喊我", stripPrefix: false, requireSuffix: []string{"就好", "就行", "吧"}, minBodyRunes: 1},
		{prefix: "我比较喜欢", stripPrefix: false, minBodyRunes: 2},
		{prefix: "我喜欢", stripPrefix: false, minBodyRunes: 2},
		{prefix: "我不喜欢", stripPrefix: false, minBodyRunes: 2},
		{prefix: "我讨厌", stripPrefix: false, minBodyRunes: 2},
		{prefix: "帮我记住", stripPrefix: true, minBodyRunes: 3},
		{prefix: "请记住", stripPrefix: true, minBodyRunes: 3},
		{prefix: "记住", stripPrefix: false, minBodyRunes: 3},
	}

	for _, cue := range cues {
		idx := strings.Index(raw, cue.prefix)
		if idx < 0 {
			continue
		}
		// Avoid matching "你喜欢" when searching "我喜欢" (already distinct) or negations like "不要记住".
		if idx > 0 {
			before := raw[:idx]
			if strings.HasSuffix(before, "不要") || strings.HasSuffix(before, "别") || strings.HasSuffix(before, "没") || strings.HasSuffix(before, "不用") {
				continue
			}
		}

		candidate := raw[idx:]
		// Cut at sentence terminator if user appended unrelated second sentence.
		candidate = cutAtSentenceBoundary(candidate)
		candidate = trimProfileTrailingFillers(candidate)
		if candidate == "" {
			continue
		}

		body := strings.TrimPrefix(candidate, cue.prefix)
		body = strings.TrimLeft(body, "：:,， ")
		if len(cue.requireSuffix) > 0 {
			matchedSuffix := false
			for _, suf := range cue.requireSuffix {
				if strings.Contains(body, suf) {
					matchedSuffix = true
					// Trim anything after the required suffix.
					if sIdx := strings.Index(body, suf); sIdx >= 0 {
						trimmedBody := strings.TrimSpace(body[:sIdx])
						if len([]rune(trimmedBody)) < cue.minBodyRunes {
							matchedSuffix = false
						} else {
							candidate = cue.prefix + trimmedBody + suf
						}
					}
					break
				}
			}
			if !matchedSuffix {
				continue
			}
		} else {
			if len([]rune(strings.TrimSpace(body))) < cue.minBodyRunes {
				continue
			}
			if cue.stripPrefix {
				candidate = strings.TrimSpace(body)
			} else if strings.HasPrefix(candidate, "记住我喜欢") || strings.HasPrefix(candidate, "记住我不喜欢") {
				candidate = strings.TrimPrefix(candidate, "记住")
			} else if strings.HasPrefix(candidate, "记住") {
				bodyClean := strings.TrimLeft(strings.TrimPrefix(candidate, "记住"), "：:,， ")
				if bodyClean != "" {
					candidate = bodyClean
				}
			}
		}

		candidate = sanitizeProfileNoteText(trimProfileTrailingFillers(candidate))
		if len([]rune(candidate)) < 3 {
			continue
		}
		return candidate
	}
	return ""
}

func cutAtSentenceBoundary(s string) string {
	for i, r := range s {
		switch r {
		case '。', '！', '!', '；', ';':
			if i > 0 {
				return s[:i]
			}
		}
	}
	return s
}

func trimProfileTrailingFillers(s string) string {
	s = strings.TrimSpace(s)
	s = strings.TrimRight(s, "。！!~～,，、. ")
	for _, suf := range []string{"哦", "呀", "啦", "喔", "哈", "噢", "呗"} {
		if strings.HasSuffix(s, suf) && len([]rune(s)) > 4 {
			s = strings.TrimSuffix(s, suf)
			s = strings.TrimRight(s, "。！!~～,，、. ")
		}
	}
	return strings.TrimSpace(s)
}
