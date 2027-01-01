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
	ProjectName   string
	SessionTitle  string
	UserPrompt    string
	RawOutput     string
	IsError       bool
	WasDispatched bool
}

// CompanionReply represents the outcome of one companion brain turn.
type CompanionReply struct {
	IsDispatch        bool
	IsShowcase        bool
	DispatchPrompt    string
	CaptureMode       string // "" | camera | screen | ask
	CaptureTargetHint string // "" | active_window | focused_screen | ambiguous
	CaptureFramingTip string
	SpokenText        string
	Level             string // L0 | L1 | L2 | L3
	CardTitle         string
	CardMarkdown      string
	RenderMode        string
	Annotations       []model.VisionCardAnnotation
	HasCard           bool
	TextOnly          bool
}

// CompanionContext carries dynamic pack identity, verbosity settings, active sessions, and clock context into CompanionBrain.
type CompanionContext struct {
	PackSelfName          string
	PackBio               string
	SessionsSummary       string
	VoiceVerbosity        string // auto | concise | balanced | text_only
	VerbosityOverride     string // L0 | L1 | L2 | L3 (optional per-turn voice command override)
	ForceTextOnly         bool
	DisableCaptureRouting bool
	Now                   time.Time
}

// DualTrackReply represents the parsed L0-L3 voice + optional detail card / annotated image output.
type DualTrackReply struct {
	Level        string
	VoiceText    string
	CardTitle    string
	CardMarkdown string
	RenderMode   string
	Annotations  []model.VisionCardAnnotation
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
	annotationsPart := ""
	hasCard := false

	// Split out [CARD] and [ANNOTATIONS] in whichever order the model emitted them.
	upperRest := strings.ToUpper(rest)
	cardIdx := strings.Index(upperRest, "[CARD]")
	annIdx := strings.Index(upperRest, "[ANNOTATIONS]")

	if cardIdx >= 0 && annIdx >= 0 {
		if annIdx < cardIdx {
			voicePart = strings.TrimSpace(rest[:annIdx])
			annotationsPart = strings.TrimSpace(rest[annIdx+len("[ANNOTATIONS]"):cardIdx])
			cardPart = strings.TrimSpace(rest[cardIdx+len("[CARD]"):])
		} else {
			voicePart = strings.TrimSpace(rest[:cardIdx])
			cardPart = strings.TrimSpace(rest[cardIdx+len("[CARD]"):annIdx])
			annotationsPart = strings.TrimSpace(rest[annIdx+len("[ANNOTATIONS]"):])
		}
		hasCard = cardPart != ""
	} else if cardIdx >= 0 {
		voicePart = strings.TrimSpace(rest[:cardIdx])
		cardPart = strings.TrimSpace(rest[cardIdx+len("[CARD]"):])
		hasCard = cardPart != ""
	} else if annIdx >= 0 {
		voicePart = strings.TrimSpace(rest[:annIdx])
		annotationsPart = strings.TrimSpace(rest[annIdx+len("[ANNOTATIONS]"):])
	}

	var parsedAnns []model.VisionCardAnnotation
	annTitle := ""
	renderMode := ""
	if annotationsPart != "" {
		annTitle, parsedAnns = parseAnnotationsBlock(annotationsPart)
		if len(parsedAnns) > 0 {
			renderMode = "annotated_image"
			hasCard = true
		}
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
		if annTitle != "" {
			cardTitle = annTitle
		} else if cardPart != "" {
			cardTitle = extractMarkdownTitle(cardPart)
		} else if len(parsedAnns) > 0 {
			cardTitle = "原图手写批改"
		}
	}

	return DualTrackReply{
		Level:        level,
		VoiceText:    strings.TrimSpace(voicePart),
		CardTitle:    cardTitle,
		CardMarkdown: cardPart,
		RenderMode:   renderMode,
		Annotations:  parsedAnns,
		HasCard:      hasCard,
	}
}

func parseAnnotationsBlock(raw string) (title string, out []model.VisionCardAnnotation) {
	cleaned := strings.TrimSpace(raw)
	if cleaned == "" {
		return "", nil
	}
	if strings.HasPrefix(cleaned, "```") {
		if nl := strings.Index(cleaned, "\n"); nl >= 0 {
			cleaned = cleaned[nl+1:]
		}
		if end := strings.LastIndex(cleaned, "```"); end >= 0 {
			cleaned = cleaned[:end]
		}
		cleaned = strings.TrimSpace(cleaned)
	}
	startObj := strings.Index(cleaned, "{")
	startArr := strings.Index(cleaned, "[")
	if startObj >= 0 && (startArr < 0 || startObj < startArr) {
		if endObj := strings.LastIndex(cleaned, "}"); endObj > startObj {
			cleaned = cleaned[startObj : endObj+1]
		}
	} else if startArr >= 0 {
		if endArr := strings.LastIndex(cleaned, "]"); endArr > startArr {
			cleaned = cleaned[startArr : endArr+1]
		}
	}

	type rawAnnotation struct {
		ID              string `json:"id"`
		Kind            string `json:"kind"`
		Text            string `json:"text"`
		Ans             string `json:"ans"`
		Label           string `json:"label"`
		Note            string `json:"note"`
		Q               string `json:"q"`
		Box2D           []int  `json:"box_2d"`
		Box             []int  `json:"box2d"`
		CorrectionBox2D []int  `json:"correction_box_2d"`
		CorrectionBox   []int  `json:"correctionBox2d"`
	}
	type rawWrapper struct {
		Title       string          `json:"title"`
		Annotations []rawAnnotation `json:"annotations"`
		Items       []rawAnnotation `json:"items"`
	}

	var items []rawAnnotation
	if strings.HasPrefix(cleaned, "[") {
		if err := json.Unmarshal([]byte(cleaned), &items); err != nil {
			return "", nil
		}
	} else {
		var w rawWrapper
		if err := json.Unmarshal([]byte(cleaned), &w); err != nil {
			return "", nil
		}
		title = strings.TrimSpace(w.Title)
		if len(w.Annotations) > 0 {
			items = w.Annotations
		} else {
			items = w.Items
		}
	}

	clamp := func(v int) int {
		if v < 0 {
			return 0
		}
		if v > 1000 {
			return 1000
		}
		return v
	}

	parseBox := func(coords []int) ([4]int, bool) {
		if len(coords) != 4 {
			return [4]int{}, false
		}
		ymin, xmin, ymax, xmax := clamp(coords[0]), clamp(coords[1]), clamp(coords[2]), clamp(coords[3])
		if ymin >= ymax || xmin >= xmax {
			return [4]int{}, false
		}
		return [4]int{ymin, xmin, ymax, xmax}, true
	}

	out = make([]model.VisionCardAnnotation, 0, len(items))
	for idx, it := range items {
		coords := it.Box2D
		if len(coords) != 4 {
			coords = it.Box
		}
		box, ok := parseBox(coords)
		if !ok {
			continue
		}
		text := strings.TrimSpace(it.Text)
		if text == "" {
			text = strings.TrimSpace(it.Ans)
		}
		if text == "" {
			text = strings.TrimSpace(it.Label)
		}
		kind := strings.ToLower(strings.TrimSpace(it.Kind))
		switch kind {
		case "answer", "unclear", "note":
		case "correct", "right", "check":
			kind = "correct"
		case "wrong", "incorrect", "error":
			kind = "wrong"
		default:
			if strings.Contains(text, "看不清") {
				kind = "unclear"
			} else {
				kind = "answer"
			}
		}
		if text == "" {
			if kind == "correct" {
				text = "✓"
			} else {
				continue
			}
		}
		var corrBoxPtr *[4]int
		corrCoords := it.CorrectionBox2D
		if len(corrCoords) != 4 {
			corrCoords = it.CorrectionBox
		}
		if cb, ok := parseBox(corrCoords); ok {
			cbCopy := cb
			corrBoxPtr = &cbCopy
		}
		note := strings.TrimSpace(it.Note)
		if note == "" {
			note = strings.TrimSpace(it.Q)
		}
		id := strings.TrimSpace(it.ID)
		if id == "" {
			id = fmt.Sprintf("ann-%d", idx+1)
		}
		out = append(out, model.VisionCardAnnotation{
			ID:              id,
			Kind:            kind,
			Text:            text,
			Box2D:           box,
			CorrectionBox2D: corrBoxPtr,
			Note:            note,
		})
	}
	return title, out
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

const (
	maxOwnConvIDs = 1024
)

// CompanionBrain provides stateless/lightweight Q&A and task report summarization
// via an optional DirectLLM channel or a single persistent `agy` CLI backend
// (with auto-restart, model fallback, idle reaping, and own-conversation self-loop filtering).
type CompanionBrain struct {
	mu                 sync.Mutex
	agyBin             string
	preferredModel     string
	backend            CompanionBackend
	visionBackend      CompanionBackend
	directLLM          *DirectLLMBackend
	ownConvIDs         map[string]struct{}
	ownConvOrder       []string
	activeTurns        int
	activeAGYTurns     int
	lastAGYTurnEndedAt time.Time
	idleTimeout        time.Duration
	idleTimer          *time.Timer
	closed             bool
	lsConnectedFn      func() bool
	dispatchInfoFn     func() (lsConnected bool, preferredAgent string, resolvedTarget string)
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

// NewCompanionBrain creates a lightweight CompanionBrain backed by a single persistent agy CLI backend.
func NewCompanionBrain(agyBin string, idleTimeout time.Duration) *CompanionBrain {
	if strings.TrimSpace(agyBin) == "" {
		agyBin = "agy"
	}
	if idleTimeout <= 0 {
		idleTimeout = 10 * time.Minute
	}
	cb := &CompanionBrain{
		agyBin:      agyBin,
		ownConvIDs:  make(map[string]struct{}),
		idleTimeout: idleTimeout,
	}
	cb.backend = newPersistentAGYProcess(agyBin, cb.RegisterOwnConversation)
	cb.visionBackend = newPersistentAGYProcessWithCandidates(agyBin, visionModelCandidates, cb.RegisterOwnConversation)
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
func (c *CompanionBrain) SetPreferredModel(modelID string) {
	modelID = strings.TrimSpace(modelID)
	c.mu.Lock()
	c.preferredModel = modelID
	backend := c.backend
	visionBackend := c.visionBackend
	c.mu.Unlock()
	if setter, ok := backend.(interface{ SetPreferredModel(string) }); ok {
		setter.SetPreferredModel(modelID)
	}
	if setter, ok := visionBackend.(interface{ SetPreferredModel(string) }); ok {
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
		backend:     backend,
		ownConvIDs:  make(map[string]struct{}),
		idleTimeout: 10 * time.Minute,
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
		if c.activeTurns == 0 && !c.closed && c.idleTimeout > 0 {
			c.armMainIdleTimerLocked()
		}
		c.mu.Unlock()
	}()

	c.mu.Lock()
	lsFn := c.lsConnectedFn
	dispatchFn := c.dispatchInfoFn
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
			dispatchChannelDesc = fmt.Sprintf("- 当前未连接 Antigravity 桌面端侧边栏（LS 未连接），但本机已检测到 %s CLI 可作为备选派活通道。如果对方明确要求在 Antigravity IDE 里新开会话，请不要输出 `[DISPATCH]`，用人设口吻清晰提醒对方：只需在 Antigravity 左侧 AI 对话输入框里发一句 `/pet-connect` 就能 1 秒热接通；如果对方只是让你直接把活派出去执行，你可以输出 `[DISPATCH]` 交给 %s 执行。", resolvedTarget, resolvedTarget)
		} else {
			dispatchChannelDesc = "- 当前未连接 Antigravity 桌面端侧边栏（LS 未连接）：本宠物已禁止通过后台 `agy -p` 执行任务，只允许通过 Antigravity 新开侧边栏会话执行。如果对方要求你改代码、修 Bug、跑命令或新开 IDE 会话，请不要输出 `[DISPATCH]`，直接用人设口吻如实提醒对方：当前尚未同步到 Antigravity 侧边栏令牌，只需切到 Antigravity 左侧 AI 对话输入框发一句 `/pet-connect` 即可 1 秒热接通，无需重启桌宠！"
		}
	}

	timePeriod := companionTimePeriod(now)
	timeLine := fmt.Sprintf("现在是%s %02d:%02d（%04d-%02d-%02d）", timePeriod, now.Hour(), now.Minute(), now.Year(), now.Month(), now.Day())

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

	captureRoutingDesc := ""
	if !rtCtx.DisableCaptureRouting {
		captureRoutingDesc = "- 如果对方想让你通过摄像头拍照看实物，请第一行严格输出 `[CAPTURE:CAMERA|<一句贴合语境的构图提示>]`，不要编造画面内容。\n" +
			"- 如果对方想让你截屏看屏幕、窗口或报错，请第一行严格输出 `[CAPTURE:SCREEN|<active_window或focused_screen或ambiguous>|<一句提示>]`，不要编造画面内容。\n" +
			"- 如果对方说“帮我看看这个”等模糊表述、不确定要拍照还是截屏，请第一行严格输出 `[CAPTURE_ASK:BOTH|<一句简短确认提示>]`。\n"
	}

	fullPrompt := fmt.Sprintf(
		"%s\n[角色设定]\n%s%s\n[自身运行与权限能力]\n"+
			"- 你是深度集成在 Google Antigravity 里的原生桌面伴侣，支持按键问答与 `[DISPATCH]` 语音派活。\n"+
			"%s\n"+
			"- 当对方问简单问题时，请直接用简短自然的口语回复；当对方派发改代码、修 Bug、跑测试、复杂分析等任务时，请第一行严格输出 `[DISPATCH] <清晰完整的任务指令>`，换行后再用人设口吻简短确认收到。\n"+
			"- 如果对方让你演示、展示或轮播你的桌面宠物所有表情和动作，请第一行严格输出 `[SHOWCASE]`，换行后再用人设口吻简短说一句开演台词（不要用 `[DISPATCH]` 派发）。\n"+
			"%s\n"+
			"[当前时间]\n- %s\n\n"+
			"[当前 AGY 任务状态]\n%s\n\n[对方刚才说]\n%s\n",
		CompanionPromptMarker,
		strings.TrimSpace(personaPrompt),
		packIdentityBlock,
		dispatchChannelDesc,
		captureRoutingDesc,
		timeLine,
		sessionsSummary,
		strings.TrimSpace(userText),
	)

	var (
		prefixBuf         strings.Builder
		routeDecided      bool
		isDispatch        bool
		isShowcase        bool
		dispatchPrompt    string
		captureMode       string
		captureTargetHint string
		captureFramingTip string
	)

	textOnly := rtCtx.ForceTextOnly || strings.EqualFold(strings.TrimSpace(rtCtx.VoiceVerbosity), "text_only")
	if _, cmdTextOnly := DetectVerbosityCommand(userText); cmdTextOnly {
		textOnly = true
	}

	streamer := newDualTrackStreamer(textOnly, onTextDelta)

	emitBody := func(s string) {
		if captureMode != "" {
			return
		}
		streamer.Emit(s)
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

		// Wait until we can decide whether it starts with [DISPATCH], [SHOWCASE], [CHAT], or [CAPTURE...].
		if strings.HasPrefix(upperTrimmed, "[") && !strings.Contains(trimmed, "\n") && !final {
			if strings.HasPrefix(upperTrimmed, "[DISPATCH]") {
				return
			}
			if !rtCtx.DisableCaptureRouting {
				if (strings.HasPrefix(upperTrimmed, "[CAPTURE") && !strings.Contains(trimmed, "]")) ||
					strings.HasPrefix("[CAPTURE:CAMERA]", upperTrimmed) ||
					strings.HasPrefix("[CAPTURE:SCREEN]", upperTrimmed) ||
					strings.HasPrefix("[CAPTURE_ASK:BOTH]", upperTrimmed) {
					return
				}
			}
			if len(upperTrimmed) < len("[SHOWCASE]") &&
				(strings.HasPrefix("[DISPATCH]", upperTrimmed) ||
					strings.HasPrefix("[SHOWCASE]", upperTrimmed) ||
					strings.HasPrefix("[CHAT]", upperTrimmed)) {
				return
			}
		}

		routeDecided = true

		if !rtCtx.DisableCaptureRouting {
			if mode, hint, tip, ok := parseCaptureTag(trimmed); ok {
				captureMode = mode
				captureTargetHint = hint
				captureFramingTip = tip
				routeName := "capture_" + mode
				payload := tip
				if mode == CaptureModeScreen {
					payload = hint + "|" + tip
				}
				if onRouteDecided != nil {
					onRouteDecided(routeName, payload)
				}
				return
			}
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

	var reply CompanionReply
	if captureMode != "" {
		reply = CompanionReply{
			CaptureMode:       captureMode,
			CaptureTargetHint: captureTargetHint,
			CaptureFramingTip: captureFramingTip,
			TextOnly:          textOnly,
		}
	} else {
		parsed, spokenFinal := streamer.Finalize()
		reply = CompanionReply{
			IsDispatch:     isDispatch,
			IsShowcase:     isShowcase,
			DispatchPrompt: dispatchPrompt,
			SpokenText:     spokenFinal,
			Level:          parsed.Level,
			CardTitle:      parsed.CardTitle,
			CardMarkdown:   parsed.CardMarkdown,
			HasCard:        parsed.HasCard,
			TextOnly:       textOnly,
		}
	}
	if err != nil {
		return reply, err
	}
	if ctx.Err() != nil {
		return reply, ctx.Err()
	}
	return reply, nil
}

// ChatWithImages runs a multimodal companion turn with attached JPEG/PNG images.
// Prefers DirectLLMBackend (pure in-memory base64, zero disk writes); on non-canceled failure
// (including HTTP 400 / unsupported vision model), invokes onDegraded and falls back to the
// persistent agy CLI backend's SendVisionTurn (0600 temp file + read_file + strict defer cleanup).
func (c *CompanionBrain) ChatWithImages(
	ctx context.Context,
	personaPrompt string,
	rtCtx CompanionContext,
	userText string,
	images []ImageAttachment,
	onDegraded func(reason string),
	onTextDelta func(delta string),
) (CompanionReply, error) {
	if len(images) == 0 {
		rtCtx.DisableCaptureRouting = true
		return c.ChatWithContext(ctx, personaPrompt, rtCtx, userText, nil, onTextDelta)
	}

	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return CompanionReply{}, errors.New("companion brain closed")
	}
	c.activeTurns++
	if c.idleTimer != nil {
		c.idleTimer.Stop()
	}
	direct := c.directLLM
	fallbackBackend := c.visionBackend
	if fallbackBackend == nil {
		fallbackBackend = c.backend
	}
	now := rtCtx.Now
	if now.IsZero() {
		now = time.Now()
	}
	c.mu.Unlock()

	agyTurnActive := false
	defer func() {
		c.mu.Lock()
		c.activeTurns--
		if agyTurnActive {
			if c.activeAGYTurns > 0 {
				c.activeAGYTurns--
			}
			c.lastAGYTurnEndedAt = time.Now()
		}
		if c.activeTurns == 0 && !c.closed && c.idleTimeout > 0 {
			c.armMainIdleTimerLocked()
		}
		c.mu.Unlock()
	}()

	timePeriod := companionTimePeriod(now)
	timeLine := fmt.Sprintf("现在是%s %02d:%02d（%04d-%02d-%02d）", timePeriod, now.Hour(), now.Minute(), now.Year(), now.Month(), now.Day())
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

	fullPrompt := fmt.Sprintf(
		"%s\n[角色设定]\n%s%s\n[看图回答要求]\n"+
			"- 对方刚刚为你拍了照片或截取了屏幕画面，请结合图片真实内容直接回答。\n"+
			"- 严禁输出 [CAPTURE:...]、[CAPTURE_ASK:...]、[DISPATCH] 或 [SHOWCASE] 控制标签。\n"+
			"- **如果图片是试卷、作业、练习题、填表或含插图作答的页面**：请保留原图原样，不要用 Markdown 重抄整张试卷！改为输出 `[VOICE]`（1-2句口语总结，包含批改/解答概况）后紧接 `[ANNOTATIONS]`，给出紧凑合法 JSON：\n"+
			"  [ANNOTATIONS]\n"+
			"  {\"title\":\"试卷标题\",\"annotations\":[{\"kind\":\"answer\",\"text\":\"15\",\"box_2d\":[363,361,382,374],\"note\":\"9+6=15\"},{\"kind\":\"correct\",\"text\":\"✓\",\"box_2d\":[510,560,535,595],\"correction_box_2d\":[508,600,536,632],\"note\":\"6+8=14 答对了\"},{\"kind\":\"wrong\",\"text\":\"16\",\"box_2d\":[540,560,565,595],\"correction_box_2d\":[538,602,566,645],\"note\":\"写成15了，7+9=16\"},{\"kind\":\"unclear\",\"text\":\"看不清：铅笔支数\",\"box_2d\":[720,600,820,900],\"note\":\"右边铅笔太小较模糊，建议拉近重拍确认\"}]}\n"+
			"  坐标与批改规则（请忽略画面四周的桌面、人脸或杂物，所有坐标为相对整张原图的 0-1000 归一化整数 `[ymin, xmin, ymax, xmax]`）：\n"+
			"  1) **空白未作答**：`kind:\"answer\"`，`text` 仅写要填的简短答案，`box_2d` 必须严丝合缝套在印刷的空白方框 `□`、括号 `(  )`、横线或等号右侧空白内部，绝不能偏到上方标题、题干或插图上！\n"+
			"  2) **小朋友已手写作答且答对**：`kind:\"correct\"`，`text:\"✓\"`，`box_2d` 框住小朋友写的正确答案，`correction_box_2d` 框住紧挨其右侧或右上角的空白处（不要盖住孩子笔迹）。\n"+
			"  3) **小朋友已手写作答但答错**：`kind:\"wrong\"`，`text` 写正确答案，`box_2d` 框住小朋友写错的内容（画浅红叉），`correction_box_2d` 框住紧挨其右侧或上方的空白处（不要盖住孩子笔迹，用来写订正答案），`note` 写明原答案与正确答案。\n"+
			"  4) **模糊/反光/遮挡/数不清**：严禁瞎猜！必须用 `kind:\"unclear\"` 框住实际模糊区域，`text` 保持简短（<=10字，如 `看不清：铅笔支数`），完整原因和重拍建议写进 `note`。\n"+
			"  每空一条独立标注；如有需要可在 `[ANNOTATIONS]` 后附简短 `[CARD]` 解题要点。\n"+
			"- **如果图片是普通代码报错、终端日志或纯文字截图（无空白填答）**：按 `[VOICE]` + `[CARD]` 输出；如果原图是左右双栏/多栏排版且需文字整理，可用 `:::columns` / `:::col 标题` / `:::end`，答案用 `==答案内容==` 包裹，模糊处用 `[[看不清：原因]]` 标注。\n\n"+
			"[当前时间]\n- %s\n\n"+
			"[当前 AGY 任务状态]\n%s\n\n[对方刚才说]\n%s\n",
		CompanionPromptMarker,
		strings.TrimSpace(personaPrompt),
		packIdentityBlock,
		timeLine,
		sessionsSummary,
		strings.TrimSpace(userText),
	)

	textOnly := rtCtx.ForceTextOnly || strings.EqualFold(strings.TrimSpace(rtCtx.VoiceVerbosity), "text_only")
	if _, cmdTextOnly := DetectVerbosityCommand(userText); cmdTextOnly {
		textOnly = true
	}

	runVisionWithBackend := func(vb VisionCompanionBackend) (CompanionReply, error) {
		streamer := newDualTrackStreamer(textOnly, onTextDelta)
		convID, err := vb.SendVisionTurn(ctx, fullPrompt, images, streamer.Emit)
		if convID != "" {
			c.RegisterOwnConversation(convID)
		}
		parsed, spokenFinal := streamer.Finalize()
		reply := CompanionReply{
			SpokenText:   spokenFinal,
			Level:        parsed.Level,
			CardTitle:    parsed.CardTitle,
			CardMarkdown: parsed.CardMarkdown,
			RenderMode:   parsed.RenderMode,
			Annotations:  parsed.Annotations,
			HasCard:      parsed.HasCard,
			TextOnly:     textOnly,
		}
		if err != nil {
			return reply, err
		}
		if ctx.Err() != nil {
			return reply, ctx.Err()
		}
		return reply, nil
	}

	if direct != nil && direct.Enabled() {
		reply, err := runVisionWithBackend(direct)
		if err == nil {
			return reply, nil
		}
		if ctx.Err() != nil {
			return reply, ctx.Err()
		}
		vb, ok := fallbackBackend.(VisionCompanionBackend)
		if !ok {
			return reply, err
		}
		if onDegraded != nil {
			reason := "direct_llm_vision_failed"
			if strings.Contains(err.Error(), "HTTP 400") {
				reason = "direct_llm_vision_http_400"
			}
			onDegraded(reason)
		}
		c.mu.Lock()
		c.activeAGYTurns++
		agyTurnActive = true
		c.mu.Unlock()
		return runVisionWithBackend(vb)
	}

	vb, ok := fallbackBackend.(VisionCompanionBackend)
	if !ok {
		return CompanionReply{}, errors.New("companion backend does not support vision turns")
	}
	c.mu.Lock()
	c.activeAGYTurns++
	agyTurnActive = true
	c.mu.Unlock()
	return runVisionWithBackend(vb)
}

type dualTrackStreamer struct {
	textOnly       bool
	onTextDelta    func(delta string)
	rawBody        strings.Builder
	voiceStreamBuf strings.Builder
	inCardSection  bool
	spokenAll      strings.Builder
}

func newDualTrackStreamer(textOnly bool, onTextDelta func(delta string)) *dualTrackStreamer {
	return &dualTrackStreamer{
		textOnly:    textOnly,
		onTextDelta: onTextDelta,
	}
}

func (ds *dualTrackStreamer) Emit(s string) {
	if s == "" {
		return
	}
	ds.rawBody.WriteString(s)
	if !ds.inCardSection {
		ds.voiceStreamBuf.WriteString(s)
		ds.flush(false)
	}
}

func (ds *dualTrackStreamer) flush(final bool) {
	if ds.inCardSection {
		ds.voiceStreamBuf.Reset()
		return
	}
	cur := ds.voiceStreamBuf.String()
	if cur == "" {
		return
	}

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
		if !final && strings.HasPrefix(trimmed, "[") && len(trimmed) < len("[ANNOTATIONS]") {
			if strings.HasPrefix("[LEVEL:L0]", upper) ||
				strings.HasPrefix("[LEVEL:L1]", upper) ||
				strings.HasPrefix("[LEVEL:L2]", upper) ||
				strings.HasPrefix("[LEVEL:L3]", upper) ||
				strings.HasPrefix("[VOICE]", upper) ||
				strings.HasPrefix("[CARD]", upper) ||
				strings.HasPrefix("[ANNOTATIONS]", upper) {
				ds.voiceStreamBuf.Reset()
				ds.voiceStreamBuf.WriteString(cur)
				return
			}
		}
		break
	}

	upper := strings.ToUpper(cur)
	cutIdx := -1
	if idx := strings.Index(upper, "[CARD]"); idx >= 0 {
		cutIdx = idx
	}
	if aIdx := strings.Index(upper, "[ANNOTATIONS]"); aIdx >= 0 && (cutIdx < 0 || aIdx < cutIdx) {
		cutIdx = aIdx
	}
	if cutIdx >= 0 {
		before := strings.TrimRight(cur[:cutIdx], " \t\r\n")
		if before != "" {
			ds.spokenAll.WriteString(before)
			if !ds.textOnly && ds.onTextDelta != nil {
				ds.onTextDelta(before)
			}
		}
		ds.inCardSection = true
		ds.voiceStreamBuf.Reset()
		return
	}

	emitEnd := len(cur)
	if !final {
		if lastBracket := strings.LastIndex(cur, "["); lastBracket >= 0 && len(cur)-lastBracket < len("[ANNOTATIONS]") {
			tailUpper := strings.ToUpper(cur[lastBracket:])
			if strings.HasPrefix("[CARD]", tailUpper) ||
				strings.HasPrefix("[ANNOTATIONS]", tailUpper) ||
				strings.HasPrefix("[VOICE]", tailUpper) ||
				strings.HasPrefix("[LEVEL:", tailUpper) {
				emitEnd = lastBracket
			}
		}
	}

	toEmit := cur[:emitEnd]
	rem := cur[emitEnd:]
	ds.voiceStreamBuf.Reset()
	ds.voiceStreamBuf.WriteString(rem)

	if toEmit != "" {
		ds.spokenAll.WriteString(toEmit)
		if !ds.textOnly && ds.onTextDelta != nil {
			ds.onTextDelta(toEmit)
		}
	}
}

func (ds *dualTrackStreamer) Finalize() (DualTrackReply, string) {
	ds.flush(true)
	parsed := ParseDualTrackReply(ds.rawBody.String())
	spokenFinal := strings.TrimSpace(parsed.VoiceText)
	if spokenFinal == "" {
		spokenFinal = strings.TrimSpace(ds.spokenAll.String())
	}
	if ds.textOnly && !parsed.HasCard && spokenFinal != "" {
		parsed.HasCard = true
		parsed.CardMarkdown = spokenFinal
		parsed.CardTitle = extractMarkdownTitle(spokenFinal)
		parsed.Level = "L3"
	}
	return parsed, spokenFinal
}

func parseCaptureTag(trimmed string) (mode, targetHint, framingTip string, ok bool) {
	upper := strings.ToUpper(trimmed)
	if !strings.HasPrefix(upper, "[CAPTURE") {
		return "", "", "", false
	}
	endIdx := strings.Index(trimmed, "]")
	if endIdx < 0 {
		return "", "", "", false
	}
	inner := strings.TrimSpace(trimmed[1:endIdx])
	innerUpper := strings.ToUpper(inner)

	if strings.HasPrefix(innerUpper, "CAPTURE_ASK") {
		parts := strings.SplitN(inner, "|", 2)
		tip := ""
		if len(parts) == 2 {
			tip = strings.TrimSpace(parts[1])
		}
		if tip == "" {
			tip = "要我拍照看实物，还是截屏看当前屏幕？"
		}
		return CaptureModeAsk, CaptureTargetAmbiguous, tip, true
	}

	if strings.HasPrefix(innerUpper, "CAPTURE:CAMERA") {
		parts := strings.SplitN(inner, "|", 2)
		tip := ""
		if len(parts) == 2 {
			tip = strings.TrimSpace(parts[1])
		}
		if tip == "" {
			tip = "请把物体放在画面中央，保持光线充足、避免逆光"
		}
		return CaptureModeCamera, "", tip, true
	}

	if strings.HasPrefix(innerUpper, "CAPTURE:SCREEN") {
		parts := strings.SplitN(inner, "|", 3)
		hint := CaptureTargetFocusedScreen
		tip := ""
		if len(parts) >= 2 {
			switch strings.ToLower(strings.TrimSpace(parts[1])) {
			case CaptureTargetActiveWindow:
				hint = CaptureTargetActiveWindow
			case CaptureTargetAmbiguous:
				hint = CaptureTargetAmbiguous
			case CaptureTargetFocusedScreen:
				hint = CaptureTargetFocusedScreen
			}
		}
		if len(parts) >= 3 {
			tip = strings.TrimSpace(parts[2])
		}
		if tip == "" {
			tip = screenFramingTipForHint("", hint)
		}
		return CaptureModeScreen, hint, tip, true
	}

	return "", "", "", false
}

// SummarizeTaskReport converts a raw completed/failed agent reply into a short,
// natural colloquial Chinese voice report (1-2 sentences) in the active persona's tone.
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
	if c.directLLM != nil && c.directLLM.Enabled() {
		backend = c.directLLM
		usingDirectLLM = true
	} else {
		c.activeAGYTurns++
		backend = c.backend
		c.activeTurns++
		if c.idleTimer != nil {
			c.idleTimer.Stop()
			c.idleTimer = nil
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
		if c.activeTurns > 0 {
			c.activeTurns--
		}
		if c.activeTurns == 0 && !c.closed && c.idleTimeout > 0 {
			c.armMainIdleTimerLocked()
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
	sourceMetaLines := ""
	if proj := strings.TrimSpace(req.ProjectName); proj != "" {
		sourceMetaLines += fmt.Sprintf("- 所属项目/仓库：%s\n", proj)
	}
	if title := PrepareTextForSummary(req.SessionTitle, 80); title != "" {
		sourceMetaLines += fmt.Sprintf("- 会话主题：%s\n", title)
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
			"%s"+
			"- 任务最后生成的回复原文：\n%s\n\n"+
			"[输出硬性要求]\n"+
			"1. 先读懂原文核心结论，再用 1～2 句简短、顺口的中文大白话做口语化总结（建议 20～65 字），直接输出可朗读的最终台词。\n"+
			"2. 当提供了所属项目/仓库（或会话主题）时，必须在第一句开头自然点出项目名或主题名（如「nginx-model 那边已经测完了」「agy-pet 刚修好误报」），让听众光听声音就能分辨是哪个窗口的任务；绝不念完整路径、UUID 或生硬的“项目名：”前缀。\n"+
			"3. 严禁直接照搬截断原文，严禁念出 Markdown 标题/符号、文件路径、URL、代码块、命令片段或逐项罗列清单。\n"+
			"4. 重点讲清楚“做成了什么 / 核心结论是什么 / 测试或验证情况”；如果失败，讲清楚“大致卡在哪类原因、下一步建议看哪”。\n"+
			"5. 自然融入你的角色口癖，禁用客服播报腔（如“为您汇报”“任务已成功执行完毕”“已妥善处理”），也不要啰嗦抢戏、加引号、前缀标签（如 [CHAT]、[DISPATCH]、[SHOWCASE]）或任何解释。",
		CompanionPromptMarker,
		TaskReportSummaryMarker,
		selfName,
		personaName,
		traits,
		addrLine,
		source,
		outcome,
		sourceMetaLines,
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
			if vproc, ok := c.visionBackend.(*persistentAGYProcess); ok {
				vproc.stopLocked()
			}
		}
		c.mu.Unlock()
	})
}

// Status reports whether the companion brain subprocess or an active turn is currently running ("running" | "sleeping").
func (c *CompanionBrain) Status() string {
	c.mu.Lock()
	active := c.activeTurns > 0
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
	backend := c.backend
	visionBackend := c.visionBackend
	c.mu.Unlock()
	if backend != nil {
		backend.Close()
	}
	if visionBackend != nil {
		visionBackend.Close()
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
	backend := c.backend
	visionBackend := c.visionBackend
	c.mu.Unlock()
	if backend != nil {
		backend.Close()
	}
	if visionBackend != nil {
		visionBackend.Close()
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

// visionModelCandidates prioritizes Gemini 4 Neon (Low) for multimodal spatial localization
// (empirically 14/14 accurate inside dense worksheet blanks), falling back cleanly if unavailable.
var visionModelCandidates = []string{
	"gemini-4-neon-low",
	"gemini-helium-medium",
	"gemini-4-neon-medium",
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
	mu                sync.Mutex
	turnMu            sync.Mutex
	agyBin            string
	onConv            func(string)
	defaultCandidates []string
	preferredModel    string
	modelIdx          int
	maxTurns          int
	turnsSent         int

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
	return newPersistentAGYProcessWithCandidates(agyBin, nil, onConv)
}

func newPersistentAGYProcessWithCandidates(agyBin string, candidates []string, onConv func(string)) *persistentAGYProcess {
	if agyBin == "" {
		agyBin = "agy"
	}
	var copied []string
	if len(candidates) > 0 {
		copied = append([]string(nil), candidates...)
	}
	return &persistentAGYProcess{
		agyBin:            agyBin,
		onConv:            onConv,
		defaultCandidates: copied,
		maxTurns:          defaultMaxPersistentTurns,
	}
}

func (p *persistentAGYProcess) candidateModelsLocked() []string {
	base := p.defaultCandidates
	if len(base) == 0 {
		base = companionModelCandidates
	}
	pref := strings.TrimSpace(p.preferredModel)
	if pref == "" {
		return base
	}
	out := make([]string, 0, 1+len(base))
	out = append(out, pref)
	for _, cand := range base {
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
		convID, err := p.sendTurnOnce(ctx, prompt, onDelta, false)
		if err != nil && isInvalidModelSelectionErr(err) && ctx.Err() == nil {
			p.stopLocked()
			if p.advanceModelCandidate() {
				continue
			}
		}
		return convID, err
	}
}

// SendVisionTurn persists images to 0600 temp files strictly for the duration of this turn,
// instructs `agy` CLI to inspect them via `read_file`, and removes all temp files strictly
// after SendTurn finishes or ctx cancellation + synchronous killAGYProcessGroup completes.
func (p *persistentAGYProcess) SendVisionTurn(ctx context.Context, prompt string, images []ImageAttachment, onDelta func(delta string)) (string, error) {
	paths := make([]string, 0, len(images))
	var cleanupOnce sync.Once
	cleanup := func() {
		cleanupOnce.Do(func() {
			for _, path := range paths {
				_ = os.Remove(path)
			}
		})
	}
	defer cleanup()

	var fullPrompt strings.Builder
	fullPrompt.WriteString(strings.TrimSpace(prompt))
	if len(images) > 0 {
		fullPrompt.WriteString("\n\n[附带图片文件]\n")
		for i, img := range images {
			_, ext, ok := NormalizeImageMIME(img.MIMEType, img.Data)
			if !ok {
				return "", fmt.Errorf("invalid image attachment %d mime=%q", i+1, img.MIMEType)
			}
			tmp, err := os.CreateTemp("", captureTempPrefix+"*"+ext)
			if err != nil {
				return "", fmt.Errorf("create temp capture file: %w", err)
			}
			path := tmp.Name()
			paths = append(paths, path)
			if err := tmp.Chmod(0o600); err != nil {
				_ = tmp.Close()
				return "", fmt.Errorf("chmod temp capture file: %w", err)
			}
			if _, err := tmp.Write(img.Data); err != nil {
				_ = tmp.Close()
				return "", fmt.Errorf("write temp capture file: %w", err)
			}
			if err := tmp.Close(); err != nil {
				return "", fmt.Errorf("close temp capture file: %w", err)
			}
			fmt.Fprintf(&fullPrompt, "- 图片 %d: %s\n", i+1, path)
		}
		fullPrompt.WriteString("请先调用 read_file 读取上述图片绝对路径后再回答用户问题；严禁在回复中输出临时文件路径。")
	}

	p.turnMu.Lock()
	defer p.turnMu.Unlock()

	for {
		convID, err := p.sendTurnOnce(ctx, fullPrompt.String(), onDelta, len(images) > 0)
		if err != nil && isInvalidModelSelectionErr(err) && ctx.Err() == nil {
			p.stopLocked()
			if p.advanceModelCandidate() {
				continue
			}
		}
		return convID, err
	}
}

func (p *persistentAGYProcess) sendTurnOnce(ctx context.Context, prompt string, onDelta func(delta string), syncKillOnCancel bool) (string, error) {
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
			if syncKillOnCancel {
				// Vision turns synchronously kill the subprocess group before defer removes 0600 temp images.
				p.stopLocked()
			} else {
				// Detach and asynchronously reclaim process on barge-in cancellation so next turn starts immediately.
				p.detachAndKillAsync()
			}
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
