package agy

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// CompanionPromptMarker is embedded in companion brain user messages so hooks
// firing with transcriptPath containing "antigravity-cli/" can be identified and
// filtered immediately, even before stdout yields the companion's conversationId.
const CompanionPromptMarker = "[AGY-PET-COMPANION]"

// TaskReportSummaryMarker marks standalone task-report summarization prompts sent
// to CompanionBrain so callers/tests can distinguish them from chat turns.
const TaskReportSummaryMarker = "[TASK-REPORT-SUMMARY]"

// TaskReportSummaryRequest carries context for generating a short, colloquial
// spoken summary of a finished agent task.
type TaskReportSummaryRequest struct {
	PackSelfName  string
	PersonaName   string
	PersonaTraits string
	UserNickname  string
	AgentName     string
	UserPrompt    string
	RawOutput     string
	IsError       bool
	WasDispatched bool
}

// CompanionReply represents the outcome of one companion brain turn.
type CompanionReply struct {
	IsDispatch     bool
	IsShowcase     bool
	IsIgnored      bool
	DispatchPrompt string
	SpokenText     string
	Level          string // L0 | L1 | L2 | L3
	CardTitle      string
	CardMarkdown   string
	HasCard        bool
	TextOnly       bool
}

// CompanionContext carries dynamic pack identity, live system status, verbosity settings, and clock context into CompanionBrain.
type CompanionContext struct {
	PackSelfName         string
	PackBio              string
	SystemSummary        string
	SessionsSummary      string
	ActiveWorkspace      string
	IDEContextSummary    string
	IDEContextWorkspace  string
	KnowledgeReadEnabled *bool
	IdeContextEnabled    *bool
	ProfileEnabled       *bool
	VoiceVerbosity       string // auto | concise | balanced | text_only
	VerbosityOverride    string // L0 | L1 | L2 | L3 (optional per-turn voice command override)
	ForceTextOnly        bool
	IsContinuousChat     bool
	GuestBypassActive    bool
	MultiSpeakerHint     bool
	Now                  time.Time
}

// DualTrackReply represents the parsed L0-L3 voice + optional detail card output.
type DualTrackReply struct {
	Level        string
	VoiceText    string
	CardTitle    string
	CardMarkdown string
	HasCard      bool
}

// DetectVerbosityCommand recognizes real-time user voice commands that override output verbosity for the current turn.
// Examples:
//   - "一句话" / "最简" -> ("L0", false)
//   - "简短点" / "说重点" / "长话短说" -> ("L1", false)
//   - "展开说说" / "详细讲讲" / "细说" -> ("L3", false)
//   - "只看文字" / "别念了" / "静音回复" -> ("L3", true)
func DetectVerbosityCommand(userText string) (levelOverride string, textOnly bool) {
	lower := strings.ToLower(strings.TrimSpace(userText))
	if lower == "" {
		return "", false
	}
	textOnlyPhrases := []string{
		"只看文字", "别念了", "不要念", "不用念", "静音回复", "文字发我", "发文字就行", "别读出来", "text only",
	}
	for _, p := range textOnlyPhrases {
		if strings.Contains(lower, p) {
			return "L3", true
		}
	}
	l0Phrases := []string{"一句话", "最简短", "给个结论", "直接给结论"}
	for _, p := range l0Phrases {
		if strings.Contains(lower, p) {
			return "L0", false
		}
	}
	l1Phrases := []string{"简短点", "简短一点", "说重点", "长话短说", "简单说", "别啰嗦", "少说点", "concise"}
	for _, p := range l1Phrases {
		if strings.Contains(lower, p) {
			return "L1", false
		}
	}
	l3Phrases := []string{"展开说说", "详细讲讲", "详细说说", "详细一点", "细说", "展开讲", "多说点", "完整版", "给详细步骤", "detailed"}
	for _, p := range l3Phrases {
		if strings.Contains(lower, p) {
			return "L3", false
		}
	}
	l2Phrases := []string{"分点说", "结构化", "列几条", "条理说"}
	for _, p := range l2Phrases {
		if strings.Contains(lower, p) {
			return "L2", false
		}
	}
	return "", false
}

// ParseDualTrackReply parses structured [LEVEL:L0|L1|L2|L3] / [VOICE] / [CARD] replies
// while remaining 100% backward-compatible with plain-text LLM replies.
func ParseDualTrackReply(raw string) DualTrackReply {
	s := strings.TrimSpace(strings.ReplaceAll(raw, "\r\n", "\n"))
	if s == "" {
		return DualTrackReply{Level: "L1"}
	}

	level := ""
	rest := s
	for _, lvl := range []string{"L0", "L1", "L2", "L3"} {
		tag := "[LEVEL:" + lvl + "]"
		if idx := strings.Index(strings.ToUpper(rest), tag); idx >= 0 {
			level = lvl
			rest = strings.TrimSpace(rest[:idx] + rest[idx+len(tag):])
			break
		}
	}

	voicePart := rest
	cardPart := ""
	hasCard := false

	upperRest := strings.ToUpper(rest)
	cardIdx := strings.Index(upperRest, "[CARD]")
	if cardIdx >= 0 {
		voicePart = strings.TrimSpace(rest[:cardIdx])
		cardPart = strings.TrimSpace(rest[cardIdx+len("[CARD]"):])
		hasCard = cardPart != ""
	}

	upperVoice := strings.ToUpper(voicePart)
	if vIdx := strings.Index(upperVoice, "[VOICE]"); vIdx >= 0 {
		voicePart = strings.TrimSpace(voicePart[vIdx+len("[VOICE]"):])
	}

	// Backward-compatible auto-upgrade: plain-text response with fenced code block splits into voice summary + L3 card.
	if !hasCard && strings.Contains(voicePart, "```") {
		cardPart = voicePart
		hasCard = true
		if level == "" {
			level = "L3"
		}
		if before, _, ok := strings.Cut(voicePart, "```"); ok {
			summary := strings.TrimSpace(before)
			if summary == "" {
				summary = "详细代码和说明已经整理到屏幕卡片里啦，你可以直接查看或复制。"
			}
			voicePart = summary
		}
	}

	if level == "" {
		if hasCard {
			level = "L3"
		} else {
			rc := len([]rune(voicePart))
			switch {
			case rc <= 18:
				level = "L0"
			case rc <= 75:
				level = "L1"
			default:
				level = "L2"
			}
		}
	}

	cardTitle := ""
	if hasCard {
		cardTitle = extractMarkdownTitle(cardPart)
	}

	return DualTrackReply{
		Level:        level,
		VoiceText:    strings.TrimSpace(voicePart),
		CardTitle:    cardTitle,
		CardMarkdown: cardPart,
		HasCard:      hasCard,
	}
}

func extractMarkdownTitle(md string) string {
	for _, ln := range strings.Split(md, "\n") {
		t := strings.TrimSpace(ln)
		if t == "" || strings.HasPrefix(t, "```") {
			continue
		}
		t = strings.TrimLeft(t, "#*-> ")
		t = strings.Trim(t, "*` ")
		if t == "" {
			continue
		}
		rs := []rune(t)
		if len(rs) > 36 {
			return string(rs[:36]) + "…"
		}
		return t
	}
	return "详细回复"
}

// CompanionBackend abstracts a turn against the companion brain for easy unit testing.
type CompanionBackend interface {
	SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (convID string, err error)
	Close()
}

// CompanionMemoryTurn stores one historical user <-> pet turn so the pet remembers
// multi-turn conversations even across barge-in interruptions, idle unloads, and restarts.
type CompanionMemoryTurn struct {
	Time      string `json:"time"`
	Character string `json:"character,omitempty"`
	User      string `json:"user"`
	Assistant string `json:"assistant"`
}

const (
	maxCompanionMemoryTurns   = 16
	maxOwnConvIDs             = 1024
	defaultSummaryIdleTimeout = 60 * time.Second
)

// CompanionBrain maintains a persistent `agy --input-format stream-json --output-format stream-json`
// process (with auto-restart, model fallback & idle management), an independent summary backend so
// background task summarization never blocks foreground voice chat, persistent multi-turn memory
// with barge-in truncation, and tracks its own conversation IDs to prevent hook self-loops.
type CompanionBrain struct {
	mu                       sync.Mutex
	agyBin                   string
	preferredModel           string
	backend                  CompanionBackend
	summaryBackend           CompanionBackend
	directLLM                *DirectLLMBackend
	ownConvIDs               map[string]struct{}
	ownConvOrder             []string
	memoryTurns              []CompanionMemoryTurn
	memoryPath               string
	profileStore             *ProfileStore
	knowledgeStore           *ReadOnlyKnowledgeStore
	knowledgeReadEnabled     bool
	ideContextEnabled        bool
	profileEnabled           bool
	lastKnowledgeRecallCount int
	lastIdeContextWorkspace  string
	inFlightUser             string
	inFlightChar             string
	inFlightTime             time.Time
	inFlightRecorded         bool
	activeTurns              int
	summaryActiveTurns       int
	activeAGYTurns           int
	lastAGYTurnEndedAt       time.Time
	idleTimeout              time.Duration
	idleTimer                *time.Timer
	summaryIdleTimeout       time.Duration
	summaryIdleTimer         *time.Timer
	closed                   bool
	lsConnectedFn            func() bool
	dispatchInfoFn           func() (lsConnected bool, preferredAgent string, resolvedTarget string)
}

// EnablePersistentMemory loads rolling conversation history from filePath and persists future turns atomically.
func (c *CompanionBrain) EnablePersistentMemory(filePath string) {
	filePath = strings.TrimSpace(filePath)
	if filePath == "" {
		return
	}
	var loaded []CompanionMemoryTurn
	if raw, err := os.ReadFile(filePath); err == nil && len(raw) > 0 {
		_ = json.Unmarshal(raw, &loaded)
		if len(loaded) > maxCompanionMemoryTurns {
			loaded = loaded[len(loaded)-maxCompanionMemoryTurns:]
		}
	}
	c.mu.Lock()
	c.memoryPath = filePath
	if len(loaded) > 0 {
		c.memoryTurns = loaded
	}
	c.mu.Unlock()
}

// EnablePersistentProfile initializes the isolated pet long-term notebook store (0600 atomic JSON).
func (c *CompanionBrain) EnablePersistentProfile(filePath string) {
	p := strings.TrimSpace(filePath)
	if p == "" {
		p = DefaultProfilePath()
	}
	store := NewProfileStore(p)
	c.mu.Lock()
	c.profileStore = store
	c.mu.Unlock()
}

// EnableReadOnlyKnowledge attaches a strictly read-only work knowledge vault store (e.g. ~/.memloom/vault).
func (c *CompanionBrain) EnableReadOnlyKnowledge(vaultDir string) {
	store := NewReadOnlyKnowledgeStore(vaultDir)
	c.mu.Lock()
	c.knowledgeStore = store
	c.mu.Unlock()
}

// SetMemoryOptions updates the runtime feature flags for read-through knowledge/IDE context and pet profile.
func (c *CompanionBrain) SetMemoryOptions(knowledgeRead, ideContext, profile bool) {
	c.mu.Lock()
	c.knowledgeReadEnabled = knowledgeRead
	c.ideContextEnabled = ideContext
	c.profileEnabled = profile
	c.mu.Unlock()
}

// ProfileNotes returns a copy of all notes stored in the isolated pet notebook.
func (c *CompanionBrain) ProfileNotes() []ProfileNote {
	c.mu.Lock()
	ps := c.profileStore
	c.mu.Unlock()
	if ps == nil {
		return []ProfileNote{}
	}
	return ps.List()
}

// UpsertProfileNote adds or updates a note in the isolated pet notebook (never writes to external vaults).
func (c *CompanionBrain) UpsertProfileNote(text string) (ProfileNote, error) {
	c.mu.Lock()
	if c.profileStore == nil {
		c.profileStore = NewProfileStore("")
	}
	ps := c.profileStore
	c.mu.Unlock()
	note, _, err := ps.Upsert(text)
	return note, err
}

// DeleteProfileNote deletes a note by ID from the isolated pet notebook.
func (c *CompanionBrain) DeleteProfileNote(id string) (bool, error) {
	c.mu.Lock()
	ps := c.profileStore
	c.mu.Unlock()
	if ps == nil {
		return false, nil
	}
	return ps.Delete(id)
}

// ClearMemory clears the requested pet-only store ("profile" | "recent" | "all", default "profile").
// Strictly NEVER touches the external read-only knowledge vault.
func (c *CompanionBrain) ClearMemory(scope string) error {
	norm := strings.ToLower(strings.TrimSpace(scope))
	if norm == "" {
		norm = "profile"
	}
	switch norm {
	case "profile", "recent", "all":
	default:
		return fmt.Errorf("invalid clear scope %q (expected profile, recent, or all)", scope)
	}

	var ps *ProfileStore
	c.mu.Lock()
	ps = c.profileStore
	if norm == "recent" || norm == "all" {
		c.memoryTurns = make([]CompanionMemoryTurn, 0)
		c.persistMemoryLocked()
	}
	c.mu.Unlock()

	if (norm == "profile" || norm == "all") && ps != nil {
		if err := ps.Clear(); err != nil {
			return err
		}
	}
	return nil
}

// MemorySnapshot returns the complete read-through / write-split companion memory status payload.
func (c *CompanionBrain) MemorySnapshot() model.CompanionMemoryResponse {
	c.mu.Lock()
	turns := make([]model.CompanionRecentTurn, len(c.memoryTurns))
	for i, t := range c.memoryTurns {
		turns[i] = model.CompanionRecentTurn{
			Time:      t.Time,
			Character: t.Character,
			User:      t.User,
			Assistant: t.Assistant,
		}
	}
	ps := c.profileStore
	ks := c.knowledgeStore
	lastRecall := c.lastKnowledgeRecallCount
	lastWS := c.lastIdeContextWorkspace
	c.mu.Unlock()

	notes := []model.CompanionProfileNote{}
	if ps != nil {
		notes = ps.List()
	}

	vaultStatus := KnowledgeVaultStatus{
		Available:   false,
		Source:      "none",
		ActiveCount: 0,
	}
	if ks != nil {
		vaultStatus = ks.Status()
	}

	return model.CompanionMemoryResponse{
		OK:                       true,
		RecentTurnsCount:         len(turns),
		RecentTurns:              turns,
		ProfileNotes:             notes,
		KnowledgeVaultAvailable:  vaultStatus.Available,
		KnowledgeVaultSource:     vaultStatus.Source,
		KnowledgeActiveCount:     vaultStatus.ActiveCount,
		LastKnowledgeRecallCount: lastRecall,
		LastIdeContextWorkspace:  lastWS,
	}
}

func (c *CompanionBrain) formatRecentMemoryBlock(maxTurns int) string {
	c.mu.Lock()
	if len(c.memoryTurns) == 0 {
		c.mu.Unlock()
		return ""
	}
	start := 0
	if maxTurns > 0 && len(c.memoryTurns) > maxTurns {
		start = len(c.memoryTurns) - maxTurns
	}
	snapshot := make([]CompanionMemoryTurn, len(c.memoryTurns)-start)
	copy(snapshot, c.memoryTurns[start:])
	c.mu.Unlock()

	var sb strings.Builder
	sb.WriteString("\n[近期聊天记忆（请自然记住主人之前说过的信息并承接上下文，严禁机械复读上一句原话）]\n")
	for _, turn := range snapshot {
		charTag := turn.Character
		if charTag == "" {
			charTag = "你"
		}
		assistantBrief := truncateRunes(turn.Assistant, 160)
		if turn.Time != "" {
			sb.WriteString(fmt.Sprintf("- [%s] 主人：%s\n  %s：%s\n", turn.Time, turn.User, charTag, assistantBrief))
		} else {
			sb.WriteString(fmt.Sprintf("- 主人：%s\n  %s：%s\n", turn.User, charTag, assistantBrief))
		}
	}
	return sb.String()
}

func truncateRunes(s string, maxRunes int) string {
	s = strings.TrimSpace(s)
	if maxRunes <= 0 {
		return s
	}
	rs := []rune(s)
	if len(rs) <= maxRunes {
		return s
	}
	return strings.TrimSpace(string(rs[:maxRunes])) + "…"
}

func (c *CompanionBrain) persistMemoryLocked() {
	memPath := c.memoryPath
	if memPath == "" {
		return
	}
	snapshot := make([]CompanionMemoryTurn, len(c.memoryTurns))
	copy(snapshot, c.memoryTurns)
	_ = writeJSONAtomic0600(memPath, snapshot)
}

func (c *CompanionBrain) recordMemoryTurn(ctx context.Context, now time.Time, character, userText, assistantText string) {
	u := strings.TrimSpace(userText)
	a := strings.TrimSpace(assistantText)
	if u == "" || a == "" {
		return
	}
	c.mu.Lock()
	if (ctx != nil && ctx.Err() != nil) || c.inFlightRecorded {
		c.mu.Unlock()
		return
	}
	c.memoryTurns = append(c.memoryTurns, CompanionMemoryTurn{
		Time:      now.Format("15:04"),
		Character: strings.TrimSpace(character),
		User:      u,
		Assistant: a,
	})
	if len(c.memoryTurns) > maxCompanionMemoryTurns {
		c.memoryTurns = append([]CompanionMemoryTurn(nil), c.memoryTurns[len(c.memoryTurns)-maxCompanionMemoryTurns:]...)
	}
	c.inFlightRecorded = true
	c.inFlightUser = ""
	c.inFlightChar = ""
	c.persistMemoryLocked()
	c.mu.Unlock()
}

// MemoryTurns returns a snapshot of the rolling conversation memory (useful for inspection & tests).
func (c *CompanionBrain) MemoryTurns() []CompanionMemoryTurn {
	c.mu.Lock()
	defer c.mu.Unlock()
	out := make([]CompanionMemoryTurn, len(c.memoryTurns))
	copy(out, c.memoryTurns)
	return out
}

// LastMemoryTurn returns the most recent recorded conversation turn, if any.
func (c *CompanionBrain) LastMemoryTurn() (CompanionMemoryTurn, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.memoryTurns) == 0 {
		return CompanionMemoryTurn{}, false
	}
	return c.memoryTurns[len(c.memoryTurns)-1], true
}

// DiscardInFlightTurn clears an unplayed in-flight user turn (for example when the user
// adds supplemental speech while the companion is still in `.thinking`) without writing an
// "[interrupted]" placeholder entry into persistent memory.
func (c *CompanionBrain) DiscardInFlightTurn() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	hadInFlight := !c.inFlightRecorded && strings.TrimSpace(c.inFlightUser) != ""
	c.inFlightUser = ""
	c.inFlightChar = ""
	c.inFlightRecorded = true
	return hadInFlight
}

// TruncateLastAssistantTurn accurately truncates the most recent assistant reply in memoryTurns
// on user barge-in and appends "[interrupted]" so subsequent turns remember only what was actually heard.
// Handles both post-generation playback interruption and mid-stream interruption.
func (c *CompanionBrain) TruncateLastAssistantTurn(spokenChars int, playedMs int, partialText string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()

	partial := strings.TrimSpace(partialText)

	// Case 1: Barge-in happened mid-stream before recordMemoryTurn ran for the in-flight user utterance.
	if !c.inFlightRecorded && strings.TrimSpace(c.inFlightUser) != "" {
		if partial == "" {
			partial = "（回复未说完即被打断）"
		}
		if !strings.HasSuffix(partial, "[interrupted]") {
			partial = partial + " [interrupted]"
		}
		t := c.inFlightTime
		if t.IsZero() {
			t = time.Now()
		}
		c.memoryTurns = append(c.memoryTurns, CompanionMemoryTurn{
			Time:      t.Format("15:04"),
			Character: strings.TrimSpace(c.inFlightChar),
			User:      strings.TrimSpace(c.inFlightUser),
			Assistant: partial,
		})
		if len(c.memoryTurns) > maxCompanionMemoryTurns {
			c.memoryTurns = append([]CompanionMemoryTurn(nil), c.memoryTurns[len(c.memoryTurns)-maxCompanionMemoryTurns:]...)
		}
		c.inFlightRecorded = true
		c.persistMemoryLocked()
		return true
	}

	if len(c.memoryTurns) == 0 {
		return false
	}
	idx := len(c.memoryTurns) - 1
	orig := strings.TrimSpace(strings.TrimSuffix(c.memoryTurns[idx].Assistant, "[interrupted]"))

	var truncated string
	switch {
	case partial != "":
		truncated = partial
	case spokenChars > 0:
		rs := []rune(orig)
		if spokenChars < len(rs) {
			truncated = strings.TrimSpace(string(rs[:spokenChars]))
		} else {
			truncated = orig
		}
	case playedMs > 0:
		// Approximate spoken rate (~4.5 Chinese chars / second) when only playedMs is reported.
		estChars := (playedMs * 45) / 10000
		if estChars < 4 {
			estChars = 4
		}
		rs := []rune(orig)
		if estChars < len(rs) {
			truncated = strings.TrimSpace(string(rs[:estChars]))
		} else {
			truncated = orig
		}
	default:
		truncated = orig
	}

	if truncated == "" {
		truncated = "（回复被打断）"
	}
	if !strings.HasSuffix(truncated, "[interrupted]") {
		truncated += " [interrupted]"
	}
	c.memoryTurns[idx].Assistant = truncated
	c.persistMemoryLocked()
	return true
}

// SetSummaryBackend injects a dedicated backend for background task report summarization
// so background summaries never contend with foreground voice chat.
func (c *CompanionBrain) SetSummaryBackend(b CompanionBackend) {
	c.mu.Lock()
	c.summaryBackend = b
	c.mu.Unlock()
}

// SetDirectLLMBackend configures an optional direct OpenAI-compatible streaming LLM channel.
func (c *CompanionBrain) SetDirectLLMBackend(d *DirectLLMBackend) {
	c.mu.Lock()
	c.directLLM = d
	c.mu.Unlock()
}

// DirectLLMEnabled reports whether an opt-in direct streaming LLM backend is currently active.
func (c *CompanionBrain) DirectLLMEnabled() bool {
	c.mu.Lock()
	d := c.directLLM
	c.mu.Unlock()
	return d != nil && d.Enabled()
}

// SetSummaryIdleTimeout configures the independent idle reap timeout for CLI summaryBackend.
func (c *CompanionBrain) SetSummaryIdleTimeout(d time.Duration) {
	c.mu.Lock()
	c.summaryIdleTimeout = d
	c.mu.Unlock()
}

// SetLSConnectedProvider injects a live check for whether Antigravity Desktop App sidebar LS is connected.
func (c *CompanionBrain) SetLSConnectedProvider(fn func() bool) {
	c.mu.Lock()
	c.lsConnectedFn = fn
	c.mu.Unlock()
}

// SetDispatchInfoProvider injects live dispatch routing metadata (LS connection + preferred/resolved Agent).
func (c *CompanionBrain) SetDispatchInfoProvider(fn func() (lsConnected bool, preferredAgent string, resolvedTarget string)) {
	c.mu.Lock()
	c.dispatchInfoFn = fn
	c.mu.Unlock()
}

// NewCompanionBrain creates a CompanionBrain backed by persistent agy flash_lite CLI,
// with a separate summaryBackend so background task summaries never block foreground voice chat.
func NewCompanionBrain(agyBin string, idleTimeout time.Duration) *CompanionBrain {
	if strings.TrimSpace(agyBin) == "" {
		agyBin = "agy"
	}
	if idleTimeout <= 0 {
		idleTimeout = 10 * time.Minute
	}
	cb := &CompanionBrain{
		agyBin:               agyBin,
		ownConvIDs:           make(map[string]struct{}),
		idleTimeout:          idleTimeout,
		summaryIdleTimeout:   defaultSummaryIdleTimeout,
		knowledgeReadEnabled: true,
		ideContextEnabled:    true,
		profileEnabled:       true,
	}
	cb.backend = newPersistentAGYProcess(agyBin, cb.RegisterOwnConversation)
	cb.summaryBackend = newPersistentAGYProcess(agyBin, cb.RegisterOwnConversation)
	return cb
}

// AGYBin returns the configured agy CLI binary path/name (default "agy").
func (c *CompanionBrain) AGYBin() string {
	c.mu.Lock()
	bin := strings.TrimSpace(c.agyBin)
	c.mu.Unlock()
	if bin == "" {
		return "agy"
	}
	return bin
}

// SetPreferredModel updates the preferred chat brain model ID ("" = Auto fastest).
// When backed by persistentAGYProcess and the selection changes, the running subprocess is
// detached and killed asynchronously so the next chat turn spawns immediately on the new model
// while keeping companion_memory.json intact.
func (c *CompanionBrain) SetPreferredModel(modelID string) {
	modelID = strings.TrimSpace(modelID)
	c.mu.Lock()
	c.preferredModel = modelID
	backend := c.backend
	c.mu.Unlock()
	if setter, ok := backend.(interface{ SetPreferredModel(string) }); ok {
		setter.SetPreferredModel(modelID)
	}
}

// PreferredModel returns the configured preferred model ID ("" means Auto fastest).
func (c *CompanionBrain) PreferredModel() string {
	c.mu.Lock()
	pref := c.preferredModel
	backend := c.backend
	c.mu.Unlock()
	if getter, ok := backend.(interface{ PreferredModel() string }); ok {
		return getter.PreferredModel()
	}
	return pref
}

// EffectiveModel returns the concrete model ID currently targeted for chat turns.
func (c *CompanionBrain) EffectiveModel() string {
	c.mu.Lock()
	pref := c.preferredModel
	backend := c.backend
	c.mu.Unlock()
	if getter, ok := backend.(interface{ EffectiveModel() string }); ok {
		if eff := strings.TrimSpace(getter.EffectiveModel()); eff != "" {
			return eff
		}
	}
	if pref != "" {
		return pref
	}
	return DefaultCompanionModelID
}

// NewCompanionBrainWithBackend creates a CompanionBrain with a custom/mock backend (for unit tests).
func NewCompanionBrainWithBackend(backend CompanionBackend) *CompanionBrain {
	return &CompanionBrain{
		backend:              backend,
		ownConvIDs:           make(map[string]struct{}),
		idleTimeout:          10 * time.Minute,
		summaryIdleTimeout:   defaultSummaryIdleTimeout,
		knowledgeReadEnabled: true,
		ideContextEnabled:    true,
		profileEnabled:       true,
	}
}

func (c *CompanionBrain) registerOwnConvLocked(convID string) {
	if convID == "" {
		return
	}
	if c.ownConvIDs == nil {
		c.ownConvIDs = make(map[string]struct{})
	}
	if _, exists := c.ownConvIDs[convID]; exists {
		return
	}
	c.ownConvIDs[convID] = struct{}{}
	c.ownConvOrder = append(c.ownConvOrder, convID)
	for len(c.ownConvIDs) > maxOwnConvIDs && len(c.ownConvOrder) > 0 {
		oldest := c.ownConvOrder[0]
		c.ownConvOrder = c.ownConvOrder[1:]
		delete(c.ownConvIDs, oldest)
	}
}

// RegisterOwnConversation records a conversationId belonging to the companion brain.
func (c *CompanionBrain) RegisterOwnConversation(convID string) {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return
	}
	c.mu.Lock()
	c.registerOwnConvLocked(convID)
	c.mu.Unlock()
}

// IsOwnHook reports whether an incoming AGY hook event originated from the companion brain itself.
// Matches known companion conversationId, companion prompt markers in lastUserInput or transcript file,
// or an in-flight antigravity-cli hook racing ahead of stdout conversationId delivery.
func (c *CompanionBrain) IsOwnHook(convID, transcriptPath, lastUserInput string) bool {
	convID = strings.TrimSpace(convID)
	transcriptPath = strings.TrimSpace(transcriptPath)

	recordOwn := func(id string) {
		if id == "" {
			return
		}
		c.mu.Lock()
		c.registerOwnConvLocked(id)
		c.mu.Unlock()
	}

	c.mu.Lock()
	if convID != "" {
		if _, ok := c.ownConvIDs[convID]; ok {
			c.mu.Unlock()
			return true
		}
	}
	c.mu.Unlock()

	if containsCompanionMarker(lastUserInput) {
		recordOwn(convID)
		return true
	}

	transcriptCheckedNonEmpty := false
	if transcriptPath != "" {
		hasMarker, nonEmpty := inspectTranscriptForCompanionMarker(transcriptPath)
		if hasMarker {
			recordOwn(convID)
			return true
		}
		transcriptCheckedNonEmpty = nonEmpty
	}

	// Race guard: Stop/PreToolUse hook from our own `agy -p=` / SummarizeTaskReport subprocess
	// may arrive before stdout delivers conversation_id and with empty/truncated lastUserInput.
	if strings.Contains(transcriptPath, "antigravity-cli/") && strings.TrimSpace(lastUserInput) == "" && !transcriptCheckedNonEmpty {
		c.mu.Lock()
		ownActiveOrRecent := c.activeAGYTurns > 0 ||
			(!c.lastAGYTurnEndedAt.IsZero() && time.Since(c.lastAGYTurnEndedAt) < 5*time.Second)
		if ownActiveOrRecent && convID != "" {
			c.registerOwnConvLocked(convID)
		}
		c.mu.Unlock()
		if ownActiveOrRecent {
			return true
		}
	}

	return false
}

func containsCompanionMarker(s string) bool {
	return strings.Contains(s, CompanionPromptMarker) || strings.Contains(s, TaskReportSummaryMarker)
}

func inspectTranscriptForCompanionMarker(transcriptPath string) (hasMarker bool, nonEmpty bool) {
	validPath, err := ValidateTranscriptPath(transcriptPath)
	if err != nil {
		return false, false
	}
	f, err := os.Open(validPath)
	if err != nil {
		return false, false
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil || info.IsDir() || info.Size() == 0 {
		return false, false
	}

	const maxChunk = 64 * 1024
	head := make([]byte, min(info.Size(), maxChunk))
	n, _ := io.ReadFull(f, head)
	if n > 0 {
		nonEmpty = true
		if containsCompanionMarker(string(head[:n])) {
			return true, true
		}
	}
	if info.Size() > maxChunk {
		tailSize := min(info.Size()-maxChunk, maxChunk)
		tail := make([]byte, tailSize)
		if _, err := f.Seek(info.Size()-tailSize, io.SeekStart); err == nil {
			if m, _ := io.ReadFull(f, tail); m > 0 {
				nonEmpty = true
				if containsCompanionMarker(string(tail[:m])) {
					return true, true
				}
			}
		}
	}
	return false, nonEmpty
}

// Chat sends a user utterance together with persona system prompt and active AGY context,
// streaming spoken text deltas to onTextDelta (stripping routing prefix `[CHAT]`, `[SHOWCASE]`, or `[DISPATCH] ...`)
// and invoking onRouteDecided once the first line clarifies the route ("chat", "dispatch", or "showcase").
func (c *CompanionBrain) Chat(
	ctx context.Context,
	personaPrompt string,
	sessionsSummary string,
	userText string,
	onRouteDecided func(route string, dispatchPrompt string),
	onTextDelta func(delta string),
) (CompanionReply, error) {
	return c.ChatWithContext(ctx, personaPrompt, CompanionContext{
		SessionsSummary: sessionsSummary,
		Now:             time.Now(),
	}, userText, onRouteDecided, onTextDelta)
}

// ChatWithContext sends a user utterance with full 4-layer persona prompt, active Pack identity,
// live hardware/system status summary, current time-of-day, and active AGY sessions.
func (c *CompanionBrain) ChatWithContext(
	ctx context.Context,
	personaPrompt string,
	rtCtx CompanionContext,
	userText string,
	onRouteDecided func(route string, dispatchPrompt string),
	onTextDelta func(delta string),
) (CompanionReply, error) {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return CompanionReply{}, errors.New("companion brain closed")
	}
	c.activeTurns++
	if c.idleTimer != nil {
		c.idleTimer.Stop()
	}
	var backend CompanionBackend = c.backend
	usingDirectLLM := false
	if c.directLLM != nil && c.directLLM.Enabled() {
		backend = c.directLLM
		usingDirectLLM = true
	} else {
		c.activeAGYTurns++
	}
	now := rtCtx.Now
	if now.IsZero() {
		now = time.Now()
	}
	c.inFlightUser = strings.TrimSpace(userText)
	c.inFlightChar = strings.TrimSpace(rtCtx.PackSelfName)
	c.inFlightTime = now
	c.inFlightRecorded = false
	c.mu.Unlock()

	defer func() {
		c.mu.Lock()
		c.activeTurns--
		if !usingDirectLLM {
			if c.activeAGYTurns > 0 {
				c.activeAGYTurns--
			}
			c.lastAGYTurnEndedAt = time.Now()
		}
		if c.activeTurns == 0 {
			c.inFlightUser = ""
			c.inFlightChar = ""
			c.inFlightRecorded = true
		}
		if c.activeTurns == 0 && !c.closed && c.idleTimeout > 0 {
			c.armMainIdleTimerLocked()
		}
		c.mu.Unlock()
	}()

	c.mu.Lock()
	lsFn := c.lsConnectedFn
	dispatchFn := c.dispatchInfoFn
	ps := c.profileStore
	ks := c.knowledgeStore
	knowledgeReadEnabled := c.knowledgeReadEnabled
	ideContextEnabled := c.ideContextEnabled
	profileEnabled := c.profileEnabled
	c.mu.Unlock()

	if rtCtx.KnowledgeReadEnabled != nil {
		knowledgeReadEnabled = *rtCtx.KnowledgeReadEnabled
	}
	if rtCtx.IdeContextEnabled != nil {
		ideContextEnabled = *rtCtx.IdeContextEnabled
	}
	if rtCtx.ProfileEnabled != nil {
		profileEnabled = *rtCtx.ProfileEnabled
	}

	profileBlock := ""
	pendingProfileNote := ""
	if profileEnabled && ps != nil {
		if extracted := ExtractProfileNote(userText); extracted != "" {
			if rtCtx.IsContinuousChat {
				// Defer notebook persistence until we confirm the utterance is not [IGNORE] bystander chatter.
				pendingProfileNote = extracted
			} else {
				_, _, _ = ps.Upsert(extracted)
			}
		}
		profileBlock = ps.FormatPromptBlock()
	}

	ideContextBlock := ""
	if ideContextEnabled && strings.TrimSpace(rtCtx.IDEContextSummary) != "" {
		ideContextBlock = FormatIDEContextPromptBlock(rtCtx.IDEContextSummary)
		wsName := cleanWorkspaceBase(rtCtx.IDEContextWorkspace)
		if wsName == "" {
			wsName = cleanWorkspaceBase(rtCtx.ActiveWorkspace)
		}
		c.mu.Lock()
		c.lastIdeContextWorkspace = wsName
		c.mu.Unlock()
	} else if !ideContextEnabled {
		c.mu.Lock()
		c.lastIdeContextWorkspace = ""
		c.mu.Unlock()
	}

	knowledgeBlock := ""
	recallCount := 0
	if knowledgeReadEnabled && ks != nil && ShouldRecallWorkKnowledge(userText) {
		wsHint := strings.TrimSpace(rtCtx.ActiveWorkspace)
		if wsHint == "" {
			wsHint = strings.TrimSpace(rtCtx.IDEContextWorkspace)
		}
		hits := ks.Recall(userText, wsHint, defaultKnowledgeTopK)
		recallCount = len(hits)
		knowledgeBlock = FormatKnowledgePromptBlock(hits, defaultKnowledgeMaxRunes)
	}
	c.mu.Lock()
	c.lastKnowledgeRecallCount = recallCount
	c.mu.Unlock()
	lsConnected := true
	preferredAgent := "auto"
	resolvedTarget := "agy"
	if dispatchFn != nil {
		lsConnected, preferredAgent, resolvedTarget = dispatchFn()
	} else if lsFn != nil {
		lsConnected = lsFn()
	}

	dispatchChannelDesc := "- 当前已连接 Antigravity 桌面端侧边栏（LS 已连接）：你通过 `[DISPATCH]` 派发的任务会直接在 Antigravity 左侧边栏新建会话并自动执行，完成后主动语音汇报。"
	if preferredAgent == "claude" || preferredAgent == "codex" || preferredAgent == "cursor" {
		dispatchChannelDesc = fmt.Sprintf("- 当前默认语音派活目标已设为 %s CLI：你通过 `[DISPATCH]` 派发的任务会直接交给 %s 执行，完成后主动语音汇报。", preferredAgent, preferredAgent)
	} else if !lsConnected {
		if resolvedTarget == "claude" || resolvedTarget == "codex" || resolvedTarget == "cursor" {
			dispatchChannelDesc = fmt.Sprintf("- 当前未连接 Antigravity 桌面端侧边栏（LS 未连接），但本机已检测到 %s CLI 可作为备选派活通道。如果对方明确要求在 Antigravity IDE 里新开会话，请不要输出 `[DISPATCH]`，用人设口吻清晰提醒对方：Antigravity 出于安全隔离不会给底部 Terminal 终端注入侧边栏令牌，只需在 Antigravity 左侧 AI 对话输入框里发一句 `/pet-connect`（或让 AI 帮忙运行一次 `agy-petd connect-ls`）就能 1 秒热接通；如果对方只是让你直接把活派出去执行，你可以输出 `[DISPATCH]` 交给 %s 执行。", resolvedTarget, resolvedTarget)
		} else {
			dispatchChannelDesc = "- 当前未连接 Antigravity 桌面端侧边栏（LS 未连接）：本宠物已禁止通过后台 `agy -p` 执行任务，只允许通过 Antigravity 新开侧边栏会话执行。如果对方要求你改代码、修 Bug、跑命令或新开 IDE 会话，请不要输出 `[DISPATCH]`，直接用人设口吻如实提醒对方：当前尚未同步到 Antigravity 侧边栏令牌（注意 IDE 底部 Terminal 终端里直接跑脚本拿不到令牌哦），只需切到 Antigravity 左侧 AI 对话输入框发一句 `/pet-connect`（或让 AI 帮你跑一次 `./scripts/start.sh`），1 秒就能热接通，无需重启桌宠！"
		}
	}

	// Note: now was initialized above while recording inFlightTime.
	timePeriod := companionTimePeriod(now)
	timeLine := fmt.Sprintf("现在是%s %02d:%02d（%04d-%02d-%02d）", timePeriod, now.Hour(), now.Minute(), now.Year(), now.Month(), now.Day())

	sysSummary := strings.TrimSpace(rtCtx.SystemSummary)
	if sysSummary == "" {
		sysSummary = "当前电脑硬件状态平稳，未收到过热、高负载或低电量异常。"
	}
	sessionsSummary := strings.TrimSpace(rtCtx.SessionsSummary)
	if sessionsSummary == "" {
		sessionsSummary = "当前没有正在运行的 AGY 任务，处于空闲状态。"
	}
	packIdentityBlock := ""
	if strings.TrimSpace(rtCtx.PackSelfName) != "" {
		bio := strings.TrimSpace(rtCtx.PackBio)
		if bio != "" {
			packIdentityBlock = fmt.Sprintf("\n[当前激活角色形象]\n你是「%s」——%s\n", strings.TrimSpace(rtCtx.PackSelfName), bio)
		} else {
			packIdentityBlock = fmt.Sprintf("\n[当前激活角色形象]\n你是「%s」\n", strings.TrimSpace(rtCtx.PackSelfName))
		}
	}

	memoryBlock := c.formatRecentMemoryBlock(8)
	extraContextBlocks := profileBlock + ideContextBlock + knowledgeBlock

	continuousChatGuardBlock := ""
	if rtCtx.IsContinuousChat {
		selfLabel := strings.TrimSpace(rtCtx.PackSelfName)
		if selfLabel == "" {
			selfLabel = "桌面伙伴"
		}
		roomHint := "房间里可能有多人在聊天"
		if rtCtx.MultiSpeakerHint {
			roomHint = "声纹检测显示这段语音内包含多位不同说话人，极可能是旁人在互相聊天"
		} else if rtCtx.GuestBypassActive {
			roomHint = "当前处于访客免锁开放麦状态，房间里可能有多人在互相聊天"
		}
		continuousChatGuardBlock = fmt.Sprintf(
			"\n[连续聊天模式 · 旁人闲聊过滤（极重要）]\n"+
				"- %s。请务必先结合[最近对话记忆]判断[对方刚才说]是不是在对你（%s）说话。\n"+
				"- 以下情况明显**不是**跟你说话，请第一行**仅输出** `[IGNORE]`（不要输出任何其他字、解释或标点）：\n"+
				"  1. 房间里别人在互相聊天、互相问答、聊家常/交代事务，或明显在喊别人的名字（非你的名字，如家人/朋友/同事称呼）；\n"+
				"  2. 在打电话、打视频、发/回微信语音消息，或与电话/视频另一头的人说话告别；\n"+
				"  3. 用第三人称向旁人介绍或提起你（例如“哪有%s啊？就是我老爸电脑上面的”），并非在直接与你对话；\n"+
				"  4. 与[最近对话记忆]毫无关联的碎片化背景闲聊、电视/视频/直播声音。\n"+
				"- 以下情况**是**在跟你说话，请正常自然回复（绝不要输出 `[IGNORE]`）：\n"+
				"  1. 直接呼唤你的名字（%s）向你提问、聊天或下达指令；\n"+
				"  2. 虽未喊你名字，但语义明显承接[最近对话记忆]里你上一轮的话（例如接着你刚聊的话题追问，或在你被打断后说“没事，你说/继续”）；\n"+
				"  3. 明显向桌面伙伴/AI 助手提问、倾诉或派发电脑/代码任务。\n"+
				"- 混合语音处理：若同一段话前半段是旁人杂谈、后半段明确转向对你说话，请自动忽略旁人杂谈，只自然回应后半段对你说的内容。\n",
			roomHint, selfLabel, selfLabel, selfLabel,
		)
	}

	fullPrompt := fmt.Sprintf(
		"%s\n[角色设定]\n%s%s\n[自身运行与权限能力（必须如实了解，严禁谎称无法查看本地代码或虚构不存在的会话）]\n"+
			"- 你是深度集成在 Google Antigravity 里的原生桌面伴侣，拥有完整的本地代码只读查看权限，也能通过 `[DISPATCH]` 派发完整权限任务。\n"+
			"%s\n"+
			"- 语音识别（STT）：macOS 本机实时预览 + 本机 Apple Silicon MLX Qwen3-ASR 0.6B（8bit，按需加载、闲置自动卸载）双轨中英混说高精度识别。\n"+
			"- 语音合成（TTS）：本机 Apple Silicon MLX 运行 Qwen3-TTS（固定声纹克隆锁定单一声线，按需加载、空闲自动卸载，支持 7 种声线与 7 种情绪）。\n"+
			"- 本地只读资源监控：下方 [当前时间与电脑实时状态] 中已经由守护进程直接采集并注入了本宠物自身各进程（AgyPetApp / agy-petd / voice-engine）及整机 CPU、内存、Swap、磁盘、高占用进程的实时只读数据；对方询问你占了多少内存/CPU 或电脑状态时，请直接引用这些实时数字自然回答，严禁谎称“被沙箱拦住看不到”，也不要为了查资源而派发任务。\n"+
			"- 推理大脑：Antigravity 集成的 Gemini 模型（轻聊秒回走 Gemini Helium，复杂派发任务由集成 Pro 模型在新会话中执行并完成后主动语音汇报），自带多轮持久化聊天记忆。\n"+
			"- 当对方问简单代码/配置问题时，你可以直接用本地只读工具查完简短口语回复；当对方派发改代码、修 Bug、跑测试、复杂分析等任务时，请第一行严格输出 `[DISPATCH] <清晰完整的任务指令>`，换行后再用人设口吻简短确认收到。\n"+
			"- 如果对方让你演示、展示或轮播你的桌面宠物所有表情和动作（例如“演示所有表情动作”“看看你的全套表情”“来个才艺表演”），请第一行严格输出 `[SHOWCASE]`，换行后再用人设口吻简短说一句开演台词（绝对不要把它当作写代码任务用 `[DISPATCH]` 派发）。%s\n\n"+
			"[当前时间与电脑实时状态]\n- 时间：%s\n- 电脑状态：%s\n\n"+
			"[当前 AGY 任务状态]\n%s\n%s%s\n[对方刚才说]\n%s\n",
		CompanionPromptMarker,
		strings.TrimSpace(personaPrompt),
		packIdentityBlock,
		dispatchChannelDesc,
		continuousChatGuardBlock,
		timeLine,
		sysSummary,
		sessionsSummary,
		extraContextBlocks,
		memoryBlock,
		strings.TrimSpace(userText),
	)

	var (
		prefixBuf      strings.Builder
		routeDecided   bool
		isDispatch     bool
		isShowcase     bool
		isIgnored      bool
		dispatchPrompt string
		rawBody        strings.Builder
		voiceStreamBuf strings.Builder
		inCardSection  bool
		spokenAll      strings.Builder
	)

	textOnly := rtCtx.ForceTextOnly || strings.EqualFold(strings.TrimSpace(rtCtx.VoiceVerbosity), "text_only")
	if _, cmdTextOnly := DetectVerbosityCommand(userText); cmdTextOnly {
		textOnly = true
	}

	// flushVoiceStream filters [LEVEL:Lx], [VOICE], and stops emitting to onTextDelta once [CARD] begins.
	flushVoiceStream := func(final bool) {
		if inCardSection {
			voiceStreamBuf.Reset()
			return
		}
		cur := voiceStreamBuf.String()
		if cur == "" {
			return
		}

		// Strip leading [LEVEL:Lx] / [VOICE] tags cleanly.
		for {
			trimmed := strings.TrimLeft(cur, " \t\r\n")
			upper := strings.ToUpper(trimmed)
			matchedTag := false
			for _, tag := range []string{"[LEVEL:L0]", "[LEVEL:L1]", "[LEVEL:L2]", "[LEVEL:L3]", "[VOICE]"} {
				if strings.HasPrefix(upper, tag) {
					cur = strings.TrimLeft(trimmed[len(tag):], " \t\r\n")
					matchedTag = true
					break
				}
			}
			if matchedTag {
				continue
			}
			// If buffer starts with a partial prefix of a known leading tag and isn't final yet, hold briefly.
			if !final && strings.HasPrefix(trimmed, "[") && len(trimmed) < len("[LEVEL:L3]") {
				if strings.HasPrefix("[LEVEL:L0]", upper) ||
					strings.HasPrefix("[LEVEL:L1]", upper) ||
					strings.HasPrefix("[LEVEL:L2]", upper) ||
					strings.HasPrefix("[LEVEL:L3]", upper) ||
					strings.HasPrefix("[VOICE]", upper) ||
					strings.HasPrefix("[CARD]", upper) {
					voiceStreamBuf.Reset()
					voiceStreamBuf.WriteString(cur)
					return
				}
			}
			break
		}

		// Detect [CARD] boundary anywhere in the stream so card Markdown is NEVER sent to TTS!
		upper := strings.ToUpper(cur)
		if idx := strings.Index(upper, "[CARD]"); idx >= 0 {
			before := strings.TrimRight(cur[:idx], " \t\r\n")
			if before != "" {
				spokenAll.WriteString(before)
				if !textOnly && onTextDelta != nil {
					onTextDelta(before)
				}
			}
			inCardSection = true
			voiceStreamBuf.Reset()
			return
		}

		// Hold trailing partial "[CARD" prefix across chunk boundaries until confirmed.
		emitEnd := len(cur)
		if !final {
			if lastBracket := strings.LastIndex(cur, "["); lastBracket >= 0 && len(cur)-lastBracket < len("[CARD]") {
				tailUpper := strings.ToUpper(cur[lastBracket:])
				if strings.HasPrefix("[CARD]", tailUpper) || strings.HasPrefix("[VOICE]", tailUpper) || strings.HasPrefix("[LEVEL:", tailUpper) {
					emitEnd = lastBracket
				}
			}
		}

		toEmit := cur[:emitEnd]
		rem := cur[emitEnd:]
		voiceStreamBuf.Reset()
		voiceStreamBuf.WriteString(rem)

		if toEmit != "" {
			spokenAll.WriteString(toEmit)
			if !textOnly && onTextDelta != nil {
				onTextDelta(toEmit)
			}
		}
	}

	emitBody := func(s string) {
		if s == "" || isIgnored {
			return
		}
		rawBody.WriteString(s)
		if !inCardSection {
			voiceStreamBuf.WriteString(s)
			flushVoiceStream(false)
		}
	}

	decideRoute := func(buf string, final bool) {
		if routeDecided {
			return
		}
		trimmed := strings.TrimLeft(buf, " \t\r\n`*")
		if trimmed == "" {
			if final {
				routeDecided = true
				if onRouteDecided != nil {
					onRouteDecided("chat", "")
				}
			}
			return
		}
		upperTrimmed := strings.ToUpper(trimmed)

		// Wait until we can decide whether it starts with [DISPATCH], [SHOWCASE], [IGNORE], or [CHAT]
		if strings.HasPrefix(upperTrimmed, "[") && !strings.Contains(trimmed, "\n") && !final {
			if strings.HasPrefix(upperTrimmed, "[DISPATCH]") {
				// Wait for newline to get full dispatch prompt line.
				return
			}
			if len(upperTrimmed) < len("[SHOWCASE]") &&
				(strings.HasPrefix("[DISPATCH]", upperTrimmed) ||
					strings.HasPrefix("[SHOWCASE]", upperTrimmed) ||
					strings.HasPrefix("[IGNORE]", upperTrimmed) ||
					strings.HasPrefix("[CHAT]", upperTrimmed)) {
				return
			}
		}

		routeDecided = true
		if rtCtx.IsContinuousChat && strings.HasPrefix(upperTrimmed, "[IGNORE]") {
			isIgnored = true
			if onRouteDecided != nil {
				onRouteDecided("ignored", "")
			}
			return
		}

		if strings.HasPrefix(upperTrimmed, "[DISPATCH]") {
			isDispatch = true
			rest := trimmed[len("[DISPATCH]"):]
			rest = strings.TrimLeft(rest, "`*")
			firstLine, after, hasNL := strings.Cut(rest, "\n")
			dispatchPrompt = strings.TrimSpace(strings.Trim(firstLine, "`*"))
			if dispatchPrompt == "" {
				dispatchPrompt = userText
			}
			if onRouteDecided != nil {
				onRouteDecided("dispatch", dispatchPrompt)
			}
			if hasNL && strings.TrimSpace(after) != "" {
				emitBody(strings.TrimLeft(after, " \t\r\n"))
			}
			return
		}

		if strings.HasPrefix(upperTrimmed, "[SHOWCASE]") {
			isShowcase = true
			rest := strings.TrimLeft(trimmed[len("[SHOWCASE]"):], " \t\r\n")
			if onRouteDecided != nil {
				onRouteDecided("showcase", "")
			}
			emitBody(rest)
			return
		}

		if strings.HasPrefix(upperTrimmed, "[CHAT]") {
			rest := strings.TrimLeft(trimmed[len("[CHAT]"):], " \t\r\n")
			if onRouteDecided != nil {
				onRouteDecided("chat", "")
			}
			emitBody(rest)
			return
		}

		if onRouteDecided != nil {
			onRouteDecided("chat", "")
		}
		emitBody(trimmed)
	}

	convID, err := backend.SendTurn(ctx, fullPrompt, func(delta string) {
		if !routeDecided {
			prefixBuf.WriteString(delta)
			decideRoute(prefixBuf.String(), false)
			return
		}
		emitBody(delta)
	})
	if convID != "" {
		c.RegisterOwnConversation(convID)
	}
	if !routeDecided {
		decideRoute(prefixBuf.String(), true)
	}
	flushVoiceStream(true)

	parsed := ParseDualTrackReply(rawBody.String())
	spokenFinal := strings.TrimSpace(parsed.VoiceText)
	if spokenFinal == "" {
		spokenFinal = strings.TrimSpace(spokenAll.String())
	}
	if textOnly && !parsed.HasCard && spokenFinal != "" {
		parsed.HasCard = true
		parsed.CardMarkdown = spokenFinal
		parsed.CardTitle = extractMarkdownTitle(spokenFinal)
		parsed.Level = "L3"
	}

	if isIgnored {
		if err != nil {
			return CompanionReply{IsIgnored: true}, err
		}
		if ctx.Err() != nil {
			return CompanionReply{IsIgnored: true}, ctx.Err()
		}
		// Never pollute rolling memory or profile notebook with ignored bystander chatter.
		c.DiscardInFlightTurn()
		return CompanionReply{IsIgnored: true}, nil
	}

	reply := CompanionReply{
		IsDispatch:     isDispatch,
		IsShowcase:     isShowcase,
		IsIgnored:      false,
		DispatchPrompt: dispatchPrompt,
		SpokenText:     spokenFinal,
		Level:          parsed.Level,
		CardTitle:      parsed.CardTitle,
		CardMarkdown:   parsed.CardMarkdown,
		HasCard:        parsed.HasCard,
		TextOnly:       textOnly,
	}
	if err != nil {
		return reply, err
	}
	if ctx.Err() != nil {
		return reply, ctx.Err()
	}
	if pendingProfileNote != "" && profileEnabled && ps != nil {
		_, _, _ = ps.Upsert(pendingProfileNote)
	}
	c.recordMemoryTurn(ctx, now, rtCtx.PackSelfName, userText, spokenFinal)
	return reply, nil
}

// SummarizeTaskReport converts a raw completed/failed agent reply into a short,
// natural colloquial Chinese voice report (1-2 sentences) in the active persona's tone.
// It uses the companion backend without recording into chat memory so task outputs
// never pollute persistent conversation history.
func (c *CompanionBrain) SummarizeTaskReport(ctx context.Context, req TaskReportSummaryRequest) (string, error) {
	rawOut := PrepareTextForSummary(req.RawOutput, 2000)
	if rawOut == "" {
		return "", errors.New("empty task output to summarize")
	}

	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return "", errors.New("companion brain closed")
	}
	var backend CompanionBackend
	usingDirectLLM := false
	usingSummaryBackend := false
	if c.directLLM != nil && c.directLLM.Enabled() {
		backend = c.directLLM
		usingDirectLLM = true
	} else {
		c.activeAGYTurns++
		if c.summaryBackend != nil {
			backend = c.summaryBackend
			usingSummaryBackend = true
			c.summaryActiveTurns++
			if c.summaryIdleTimer != nil {
				c.summaryIdleTimer.Stop()
				c.summaryIdleTimer = nil
			}
		} else {
			backend = c.backend
			c.activeTurns++
			if c.idleTimer != nil {
				c.idleTimer.Stop()
				c.idleTimer = nil
			}
		}
	}
	c.mu.Unlock()

	defer func() {
		if usingDirectLLM {
			return
		}
		c.mu.Lock()
		if c.activeAGYTurns > 0 {
			c.activeAGYTurns--
		}
		c.lastAGYTurnEndedAt = time.Now()
		if usingSummaryBackend {
			if c.summaryActiveTurns > 0 {
				c.summaryActiveTurns--
			}
			if c.summaryActiveTurns == 0 && !c.closed {
				c.armSummaryIdleTimerLocked()
			}
		} else {
			if c.activeTurns > 0 {
				c.activeTurns--
			}
			if c.activeTurns == 0 && !c.closed && c.idleTimeout > 0 {
				c.armMainIdleTimerLocked()
			}
		}
		c.mu.Unlock()
	}()

	selfName := strings.TrimSpace(req.PackSelfName)
	if selfName == "" {
		selfName = "桌面伙伴"
	}
	personaName := strings.TrimSpace(req.PersonaName)
	if personaName == "" {
		personaName = "自然贴心伙伴"
	}
	traits := strings.TrimSpace(req.PersonaTraits)
	if traits == "" {
		traits = "自然口语、简洁直白、亲切像桌边熟人"
	}
	addrLine := "默认用自然亲近的称呼（不要喊“用户”）。"
	if nick := strings.TrimSpace(req.UserNickname); nick != "" {
		addrLine = fmt.Sprintf("称呼对方为「%s」（自然带过即可，不要生硬重复）。", nick)
	}
	outcome := "已正常完成"
	if req.IsError {
		outcome = "执行失败/报错"
	}
	source := "当前 IDE 会话"
	if req.WasDispatched {
		source = "刚刚派发出去的任务"
	}
	if ag := strings.TrimSpace(req.AgentName); ag != "" && !strings.EqualFold(ag, "Antigravity") && !strings.EqualFold(ag, "agy") {
		source = fmt.Sprintf("%s 的%s", ag, source)
	}
	userPromptLine := ""
	if up := PrepareTextForSummary(req.UserPrompt, 240); up != "" {
		userPromptLine = fmt.Sprintf("- 原始任务需求：%s\n", up)
	}

	prompt := fmt.Sprintf(
		"%s\n%s\n"+
			"这是一次性的独立任务语音播报总结请求：请不要调用任何工具，不要延续之前的闲聊，也不要把本次内容当作聊天对话。\n\n"+
			"[你的角色与语气]\n"+
			"- 名字：%s（性格：%s）\n"+
			"- 语气特点：%s\n"+
			"- 称呼：%s\n\n"+
			"[待汇报任务]\n"+
			"- 任务来源：%s\n"+
			"- 任务结果：%s\n"+
			"%s"+
			"- 任务最后生成的回复原文：\n%s\n\n"+
			"[输出硬性要求]\n"+
			"1. 先读懂原文核心结论，再用 1～2 句简短、顺口的中文大白话做口语化总结（建议 20～65 字），直接输出可朗读的最终台词。\n"+
			"2. 严禁直接照搬截断原文，严禁念出 Markdown 标题/符号、文件路径、URL、代码块、命令片段或逐项罗列清单。\n"+
			"3. 重点讲清楚“做成了什么 / 核心结论是什么 / 测试或验证情况”；如果失败，讲清楚“大致卡在哪类原因、下一步建议看哪”。\n"+
			"4. 自然融入你的角色口吻，但不要啰嗦抢戏，不要加引号、前缀标签（如 [CHAT]、[DISPATCH]、[SHOWCASE]）或任何解释。",
		CompanionPromptMarker,
		TaskReportSummaryMarker,
		selfName,
		personaName,
		traits,
		addrLine,
		source,
		outcome,
		userPromptLine,
		rawOut,
	)

	var out strings.Builder
	convID, err := backend.SendTurn(ctx, prompt, func(delta string) {
		out.WriteString(delta)
	})
	if convID != "" {
		c.RegisterOwnConversation(convID)
	}
	if err != nil {
		return "", err
	}
	summary := sanitizeTaskReportSummary(out.String())
	if summary == "" {
		return "", errors.New("companion returned empty task report summary")
	}
	return summary, nil
}

func sanitizeTaskReportSummary(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.TrimLeft(s, "`*")
	if strings.HasPrefix(s, "[DISPATCH]") {
		if _, after, ok := strings.Cut(s, "\n"); ok {
			s = after
		} else {
			return ""
		}
	} else if strings.HasPrefix(s, "[SHOWCASE]") {
		s = strings.TrimPrefix(s, "[SHOWCASE]")
	} else if strings.HasPrefix(s, "[CHAT]") {
		s = strings.TrimPrefix(s, "[CHAT]")
	}
	s = strings.TrimSpace(s)
	s = strings.Trim(s, "\"“”'`")
	return CleanForSpeech(s, 160)
}

func (c *CompanionBrain) armMainIdleTimerLocked() {
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
	if c.activeTurns != 0 || c.closed || c.idleTimeout <= 0 {
		return
	}
	c.idleTimer = time.AfterFunc(c.idleTimeout, func() {
		c.mu.Lock()
		if c.activeTurns == 0 && !c.closed {
			if proc, ok := c.backend.(*persistentAGYProcess); ok {
				proc.stopLocked()
			}
		}
		c.mu.Unlock()
	})
}

func (c *CompanionBrain) armSummaryIdleTimerLocked() {
	if c.summaryIdleTimer != nil {
		c.summaryIdleTimer.Stop()
		c.summaryIdleTimer = nil
	}
	if c.summaryActiveTurns != 0 || c.closed {
		return
	}
	timeout := c.summaryIdleTimeout
	if timeout <= 0 {
		timeout = defaultSummaryIdleTimeout
	}
	c.summaryIdleTimer = time.AfterFunc(timeout, func() {
		c.mu.Lock()
		if c.summaryActiveTurns == 0 && !c.closed {
			if proc, ok := c.summaryBackend.(*persistentAGYProcess); ok {
				proc.stopLocked()
			}
		}
		c.mu.Unlock()
	})
}

// Status reports whether the companion brain subprocess or an active turn is currently running ("running" | "sleeping").
func (c *CompanionBrain) Status() string {
	c.mu.Lock()
	active := c.activeTurns > 0 || c.summaryActiveTurns > 0
	backend := c.backend
	c.mu.Unlock()
	if active {
		return "running"
	}
	if proc, ok := backend.(*persistentAGYProcess); ok {
		if proc.isRunning() {
			return "running"
		}
		return "sleeping"
	}
	if checker, ok := backend.(interface{ IsRunning() bool }); ok {
		if checker.IsRunning() {
			return "running"
		}
	}
	return "sleeping"
}

// Close shuts down the companion brain subprocess and cancels any idle timer.
// It is safe to call repeatedly and allows subsequent turns if companion mode is re-enabled later.
func (c *CompanionBrain) Close() {
	c.mu.Lock()
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
	if c.summaryIdleTimer != nil {
		c.summaryIdleTimer.Stop()
		c.summaryIdleTimer = nil
	}
	backend := c.backend
	summaryBackend := c.summaryBackend
	c.mu.Unlock()
	if backend != nil {
		backend.Close()
	}
	if summaryBackend != nil && summaryBackend != backend {
		summaryBackend.Close()
	}
}

// Shutdown permanently closes the CompanionBrain during daemon shutdown, preventing
// any concurrent Warmup/Chat/Summarize calls from spawning new child processes.
func (c *CompanionBrain) Shutdown() {
	c.mu.Lock()
	c.closed = true
	if c.idleTimer != nil {
		c.idleTimer.Stop()
		c.idleTimer = nil
	}
	if c.summaryIdleTimer != nil {
		c.summaryIdleTimer.Stop()
		c.summaryIdleTimer = nil
	}
	backend := c.backend
	summaryBackend := c.summaryBackend
	c.mu.Unlock()
	if backend != nil {
		backend.Close()
	}
	if summaryBackend != nil && summaryBackend != backend {
		summaryBackend.Close()
	}
}

// Warmup pre-spawns the persistent agy CLI process in the background so the first
// voice turn does not pay subprocess cold-start latency. Skips spawning when DirectLLM
// is enabled and always arms the idle timer so an unused warmup process is reaped.
func (c *CompanionBrain) Warmup() {
	c.mu.Lock()
	if c.closed || (c.directLLM != nil && c.directLLM.Enabled()) {
		c.mu.Unlock()
		return
	}
	backend := c.backend
	c.mu.Unlock()
	if proc, ok := backend.(*persistentAGYProcess); ok {
		if err := proc.ensureStarted(); err == nil {
			c.mu.Lock()
			if c.closed {
				c.mu.Unlock()
				proc.stopLocked()
				return
			}
			c.armMainIdleTimerLocked()
			c.mu.Unlock()
		}
	}
}

func companionTimePeriod(t time.Time) string {
	h := t.Hour()
	switch {
	case h < 5:
		return "凌晨"
	case h < 9:
		return "早上"
	case h < 11:
		return "上午"
	case h < 14:
		return "午饭时段"
	case h < 18:
		return "下午"
	case h < 20:
		return "傍晚"
	case h < 23:
		return "晚上"
	default:
		return "深夜"
	}
}

// IsStopShowcaseIntent reports whether the user wants to stop a running expression/motion showcase.
func IsStopShowcaseIntent(text string) bool {
	lower := strings.ToLower(strings.TrimSpace(text))
	if lower == "" {
		return false
	}
	directStop := []string{
		"别演示", "别播了", "停止演示", "停下演示", "取消演示", "关闭演示", "结束演示",
		"停止轮播", "取消轮播", "关闭轮播", "结束轮播",
		"stop showcase", "cancel showcase", "stop demo",
	}
	for _, sw := range directStop {
		if strings.Contains(lower, sw) {
			return true
		}
	}
	stopVerbs := []string{"停止", "停下", "取消", "关闭", "结束", "别", "stop", "cancel"}
	subjects := []string{"演示", "轮播", "表演", "展示", "表情", "动作", "showcase"}
	hasStop := false
	for _, v := range stopVerbs {
		if strings.Contains(lower, v) {
			hasStop = true
			break
		}
	}
	if !hasStop {
		return false
	}
	for _, sub := range subjects {
		if strings.Contains(lower, sub) {
			return true
		}
	}
	return false
}

// IsShowcaseIntent detects conversational requests asking the desktop pet to demonstrate/carousel
// all of its expressions and motions, while carefully avoiding coding/implementation requests.
func IsShowcaseIntent(text string) bool {
	lower := strings.ToLower(strings.TrimSpace(text))
	if lower == "" || IsStopShowcaseIntent(lower) {
		return false
	}

	codingRejects := []string{
		"代码", "源码", "实现", "开发", "修改", "改动", "重构", "修复", "bug",
		"单测", "单元测试", "写个", "加个", "新增", "删除", "接口", "文件",
		"函数", "脚本", "编译", "打包", "部署", "提交", "排查", "报错",
		".go", ".swift", ".html", ".py", ".ts", ".js",
		"refactor", "implement", "fix ", "code", "debug", "commit",
	}
	for _, kw := range codingRejects {
		if strings.Contains(lower, kw) {
			return false
		}
	}

	// Reject troubleshooting / diagnostic questions ("为什么只展示3个？") so they route to CompanionBrain/dispatch instead of blindly triggering showcase.
	questionRejects := []string{
		"为什么", "为啥", "为何", "咋回事", "怎么只", "怎么才", "怎么没", "怎么不",
		"只给我", "只展示", "只演示", "只播", "只有", "少了", "不对", "有问题",
		"卡住", "坏了", "查一下", "查查", "原因", "是不是没", "没改",
		"why ", "how come", "only show", "doesn't work", "not working",
	}
	for _, kw := range questionRejects {
		if strings.Contains(lower, kw) {
			return false
		}
	}

	directPhrases := []string{
		"表情轮播", "动作轮播", "表情演示", "动作演示", "表情动作演示",
		"表情秀", "动作秀", "表情大赏", "全套表情", "全部表情", "所有表情",
		"所有动作", "全部动作", "全套动作", "showcase", "all expressions",
		"all motions", "all animations", "all emotes",
	}
	for _, phrase := range directPhrases {
		if strings.Contains(lower, phrase) {
			return true
		}
	}

	actionVerbs := []string{
		"演示", "展示", "轮播", "表演", "浏览", "预览", "看看", "看一遍", "看下",
		"放一遍", "走一遍", "播一遍", "来一遍", "来个", "来一次", "触发",
		"demo", "show", "play", "preview", "cycle",
	}
	subjects := []string{
		"表情", "动作", "姿势", "立绘", "特效", "动效", "神态",
		"expression", "motion", "animation", "pose", "emote",
	}
	hasVerb := false
	for _, v := range actionVerbs {
		if strings.Contains(lower, v) {
			hasVerb = true
			break
		}
	}
	if !hasVerb {
		return false
	}
	for _, s := range subjects {
		if strings.Contains(lower, s) {
			return true
		}
	}
	return false
}

// HeuristicShouldDispatch provides an offline fallback intent detector if `agy` is unavailable.
func HeuristicShouldDispatch(text string) bool {
	lower := strings.ToLower(strings.TrimSpace(text))
	keywords := []string{
		"帮我", "修改", "修复", "补个单测", "补单测", "写个", "重构", "排查",
		"查一下日志", "查日志", "运行测试", "跑测试", "部署", "提交代码", "创建",
		"fix ", "refactor", "test ", "debug", "build",
	}
	for _, kw := range keywords {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}

// companionModelCandidates prioritizes the fastest Gemini Helium (Low) model in Antigravity,
// using canonical CLI model IDs (which already encode low effort) and automatically stepping down
// to Hydrogen, Neon, or CLI default ("") if model IDs change in future AGY releases.
var companionModelCandidates = []string{
	"gemini-helium-low",
	"gemini-4-hydrogen-low",
	"gemini-4-neon-low",
	"",
}

func buildCompanionAGYArgs(modelID string) []string {
	args := []string{
		"-p=",
		"--input-format", "stream-json",
		"--output-format", "stream-json",
	}
	if m := strings.TrimSpace(modelID); m != "" {
		args = append(args, "--model", m)
	}
	args = append(args, "--disable-slash-commands")
	return args
}

// defaultMaxPersistentTurns caps how many consecutive turns reuse a single long-lived `agy`
// CLI subprocess before rotating cleanly between turns. Because CompanionBrain injects rolling
// persistent memory on every prompt, rotating prevents unbounded CLI context & RAM growth over
// 20-70+ turn sessions without losing conversational continuity or running two processes at once.
const defaultMaxPersistentTurns = 8

// persistentAGYProcess manages a long-lived `agy --input-format stream-json --output-format stream-json`.
type persistentAGYProcess struct {
	mu             sync.Mutex
	turnMu         sync.Mutex
	agyBin         string
	onConv         func(string)
	preferredModel string
	modelIdx       int
	maxTurns       int
	turnsSent      int

	cmd     *exec.Cmd
	stdin   io.WriteCloser
	linesCh chan streamLine
	stopCh  chan struct{}
}

type streamLine struct {
	data []byte
	err  error
}

func newPersistentAGYProcess(agyBin string, onConv func(string)) *persistentAGYProcess {
	if agyBin == "" {
		agyBin = "agy"
	}
	return &persistentAGYProcess{
		agyBin:   agyBin,
		onConv:   onConv,
		maxTurns: defaultMaxPersistentTurns,
	}
}

func (p *persistentAGYProcess) candidateModelsLocked() []string {
	pref := strings.TrimSpace(p.preferredModel)
	if pref == "" {
		return companionModelCandidates
	}
	out := make([]string, 0, 1+len(companionModelCandidates))
	out = append(out, pref)
	for _, cand := range companionModelCandidates {
		if cand != pref {
			out = append(out, cand)
		}
	}
	return out
}

func (p *persistentAGYProcess) SetPreferredModel(modelID string) {
	modelID = strings.TrimSpace(modelID)
	p.mu.Lock()
	if p.preferredModel == modelID {
		p.mu.Unlock()
		return
	}
	p.preferredModel = modelID
	p.modelIdx = 0
	p.mu.Unlock()
	p.detachAndKillAsync()
}

func (p *persistentAGYProcess) PreferredModel() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.preferredModel
}

func (p *persistentAGYProcess) EffectiveModel() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	candidates := p.candidateModelsLocked()
	if p.modelIdx >= 0 && p.modelIdx < len(candidates) {
		if m := strings.TrimSpace(candidates[p.modelIdx]); m != "" {
			return m
		}
	}
	if p.preferredModel != "" {
		return p.preferredModel
	}
	return DefaultCompanionModelID
}

func (p *persistentAGYProcess) ensureStarted() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.cmd != nil && p.stdin != nil && p.linesCh != nil {
		return nil
	}
	if _, err := exec.LookPath(p.agyBin); err != nil {
		return fmt.Errorf("agy binary not found: %w", err)
	}
	candidates := p.candidateModelsLocked()
	modelID := ""
	if p.modelIdx >= 0 && p.modelIdx < len(candidates) {
		modelID = candidates[p.modelIdx]
	}
	args := buildCompanionAGYArgs(modelID)
	cmd := exec.Command(p.agyBin, args...)
	configureAGYSubprocessGroup(cmd)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		stdin.Close()
		return err
	}
	cmd.Stderr = io.Discard
	if err := cmd.Start(); err != nil {
		stdin.Close()
		return err
	}

	linesCh := make(chan streamLine, 64)
	stopCh := make(chan struct{})
	go func(c *exec.Cmd, in io.WriteCloser, r io.ReadCloser, ch chan streamLine, stop <-chan struct{}) {
		defer close(ch)
		defer func() {
			_ = in.Close()
			_ = r.Close()
			_ = c.Wait()
			p.mu.Lock()
			if p.cmd == c {
				p.cmd = nil
				p.stdin = nil
				p.linesCh = nil
				p.stopCh = nil
			}
			p.mu.Unlock()
		}()
		scanner := bufio.NewScanner(r)
		scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
		for scanner.Scan() {
			b := make([]byte, len(scanner.Bytes()))
			copy(b, scanner.Bytes())
			select {
			case ch <- streamLine{data: b}:
			case <-stop:
				return
			}
		}
		if err := scanner.Err(); err != nil {
			// Terminate child process group before c.Wait() so >4MB scanner errors never hang waiting on a live child.
			_ = in.Close()
			killAGYProcessGroup(c)
			select {
			case ch <- streamLine{err: err}:
			case <-stop:
			}
		}
	}(cmd, stdin, stdout, linesCh, stopCh)

	p.cmd = cmd
	p.stdin = stdin
	p.linesCh = linesCh
	p.stopCh = stopCh
	p.turnsSent = 0
	return nil
}

func (p *persistentAGYProcess) isRunning() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.cmd != nil && p.stdin != nil
}

func (p *persistentAGYProcess) stopLocked() {
	p.mu.Lock()
	stdin := p.stdin
	cmd := p.cmd
	stopCh := p.stopCh
	p.stdin = nil
	p.cmd = nil
	p.linesCh = nil
	p.stopCh = nil
	p.turnsSent = 0
	p.mu.Unlock()
	if stopCh != nil {
		close(stopCh)
	}
	if stdin != nil {
		_ = stdin.Close()
	}
	killAGYProcessGroup(cmd)
}

// detachAndKillAsync detaches the current subprocess immediately and tears it down
// in a background goroutine so barge-in never blocks the main turn loop.
func (p *persistentAGYProcess) detachAndKillAsync() {
	p.mu.Lock()
	stdin := p.stdin
	cmd := p.cmd
	stopCh := p.stopCh
	p.stdin = nil
	p.cmd = nil
	p.linesCh = nil
	p.stopCh = nil
	p.turnsSent = 0
	p.mu.Unlock()
	if stopCh != nil {
		close(stopCh)
	}
	if stdin == nil && cmd == nil {
		return
	}
	go func() {
		if stdin != nil {
			_ = stdin.Close()
		}
		killAGYProcessGroup(cmd)
	}()
}

func (p *persistentAGYProcess) Close() {
	p.stopLocked()
}

func isInvalidModelSelectionErr(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "invalid model selection") || strings.Contains(msg, "not recognized as a known model")
}

func (p *persistentAGYProcess) advanceModelCandidate() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	candidates := p.candidateModelsLocked()
	if p.modelIdx+1 < len(candidates) {
		p.modelIdx++
		return true
	}
	return false
}

func (p *persistentAGYProcess) SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	p.turnMu.Lock()
	defer p.turnMu.Unlock()

	for {
		convID, err := p.sendTurnOnce(ctx, prompt, onDelta)
		if err != nil && isInvalidModelSelectionErr(err) && ctx.Err() == nil {
			p.stopLocked()
			if p.advanceModelCandidate() {
				continue
			}
		}
		return convID, err
	}
}

func (p *persistentAGYProcess) sendTurnOnce(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	if err := p.ensureStarted(); err != nil {
		return "", err
	}

	p.mu.Lock()
	stdin := p.stdin
	linesCh := p.linesCh
	p.mu.Unlock()

	if stdin == nil || linesCh == nil {
		return "", errors.New("companion process unavailable")
	}

	msg := map[string]any{
		"event": "user",
		"message": map[string]any{
			"content": prompt,
		},
	}
	payload, err := json.Marshal(msg)
	if err != nil {
		return "", err
	}
	payload = append(payload, '\n')
	if _, err := stdin.Write(payload); err != nil {
		// Process likely died; restart once and retry.
		p.stopLocked()
		if err := p.ensureStarted(); err != nil {
			return "", err
		}
		p.mu.Lock()
		stdin = p.stdin
		linesCh = p.linesCh
		p.mu.Unlock()
		if stdin == nil || linesCh == nil {
			return "", errors.New("companion process unavailable")
		}
		if _, err := stdin.Write(payload); err != nil {
			p.stopLocked()
			return "", err
		}
	}

	var convID string
	var gotAnyText bool
	for {
		select {
		case <-ctx.Done():
			// Detach and asynchronously reclaim process on barge-in cancellation so next turn starts immediately.
			p.detachAndKillAsync()
			return convID, ctx.Err()
		case sl, ok := <-linesCh:
			if !ok {
				p.stopLocked()
				if gotAnyText {
					return convID, nil
				}
				return convID, io.EOF
			}
			if sl.err != nil {
				p.stopLocked()
				return convID, sl.err
			}
			evConvID, textDelta, finalResp, isDone, evErr := parseStreamJSONEvent(sl.data)
			if evConvID != "" {
				convID = evConvID
				if p.onConv != nil {
					p.onConv(convID)
				}
			}
			if textDelta != "" {
				gotAnyText = true
				if onDelta != nil {
					onDelta(textDelta)
				}
			}
			if !gotAnyText && finalResp != "" {
				gotAnyText = true
				if onDelta != nil {
					onDelta(finalResp)
				}
			}
			if evErr != nil {
				return convID, evErr
			}
			if isDone {
				shouldRotate := false
				p.mu.Lock()
				p.turnsSent++
				if p.maxTurns > 0 && p.turnsSent >= p.maxTurns {
					shouldRotate = true
				}
				p.mu.Unlock()
				if shouldRotate {
					// Rotate between turns so the next turn starts with a clean, low-RAM CLI context
					// while avoiding keeping two `agy` processes alive simultaneously.
					p.detachAndKillAsync()
				}
				return convID, nil
			}
		}
	}
}

// parseStreamJSONEvent parses Antigravity CLI (`event`-based) and Claude-compatible (`type`-based) NDJSON stream events.
func parseStreamJSONEvent(line []byte) (convID string, textDelta string, finalResp string, done bool, evErr error) {
	var raw map[string]any
	if err := json.Unmarshal(line, &raw); err != nil {
		return "", "", "", false, nil
	}
	for _, k := range []string{"conversationId", "conversation_id", "session_id", "sessionId"} {
		if v, ok := raw[k].(string); ok && v != "" {
			convID = v
			break
		}
	}

	// 1) Official Antigravity CLI stream-json format (`"event": "init" | "step_update" | "result"`).
	if ev, ok := raw["event"].(string); ok && ev != "" {
		switch ev {
		case "step_update":
			if su, ok := raw["step_update"].(map[string]any); ok {
				if convID == "" {
					if v, ok := su["conversation_id"].(string); ok && v != "" {
						convID = v
					}
				}
				stepType, _ := su["step_type"].(string)
				if stepType == "agent_response" {
					if td, ok := su["text_delta"].(string); ok && td != "" {
						textDelta = td
					}
				}
			}
		case "result":
			done = true
			if res, ok := raw["result"].(map[string]any); ok {
				if convID == "" {
					if v, ok := res["conversation_id"].(string); ok && v != "" {
						convID = v
					}
				}
				status, _ := res["status"].(string)
				if strings.EqualFold(status, "ERROR") {
					errMsg, _ := res["error"].(string)
					if errMsg == "" {
						errMsg = "agy companion returned ERROR"
					}
					evErr = errors.New(errMsg)
				} else if resp, ok := res["response"].(string); ok && resp != "" {
					finalResp = resp
				}
			}
		}
		return convID, textDelta, finalResp, done, evErr
	}

	// 2) Fallback / legacy `type`-based NDJSON format.
	typ, _ := raw["type"].(string)
	switch typ {
	case "content_block_delta", "text_delta", "delta":
		if deltaObj, ok := raw["delta"].(map[string]any); ok {
			if t, ok := deltaObj["text"].(string); ok {
				textDelta = t
			}
		} else if t, ok := raw["text"].(string); ok {
			textDelta = t
		}
	case "assistant", "message":
		if msgObj, ok := raw["message"].(map[string]any); ok {
			textDelta = extractTextFromContent(msgObj["content"])
		} else if content, ok := raw["content"]; ok {
			textDelta = extractTextFromContent(content)
		} else if t, ok := raw["text"].(string); ok {
			textDelta = t
		}
	case "result", "turn_complete", "done":
		done = true
	}
	return convID, textDelta, finalResp, done, nil
}

func extractTextFromContent(content any) string {
	switch c := content.(type) {
	case string:
		return c
	case []any:
		var sb strings.Builder
		for _, item := range c {
			if obj, ok := item.(map[string]any); ok {
				if t, ok := obj["text"].(string); ok {
					sb.WriteString(t)
				}
			}
		}
		return sb.String()
	default:
		return ""
	}
}
