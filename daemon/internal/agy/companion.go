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
	"path/filepath"
	"strings"
	"sync"
	"time"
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
	IsControl      bool
	DispatchPrompt string
	ControlJSON    string
	SpokenText     string
}

// CompanionContext carries dynamic pack identity, live system status, and clock context into CompanionBrain.
type CompanionContext struct {
	PackSelfName    string
	PackBio         string
	SystemSummary   string
	SessionsSummary string
	Now             time.Time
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

const maxCompanionMemoryTurns = 16

// CompanionBrain maintains a persistent `agy --input-format stream-json --output-format stream-json`
// process (with auto-restart, model fallback & idle management), persistent multi-turn conversation memory,
// and tracks its own conversation IDs to prevent hook self-loops.
type CompanionBrain struct {
	mu               sync.Mutex
	backend          CompanionBackend
	ownConvIDs       map[string]struct{}
	memoryTurns      []CompanionMemoryTurn
	memoryPath       string
	activeTurns      int
	idleTimeout      time.Duration
	idleTimer        *time.Timer
	closed           bool
	lsConnectedFn    func() bool
	dispatchInfoFn   func() (lsConnected bool, preferredAgent string, resolvedTarget string)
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
		if turn.Time != "" {
			sb.WriteString(fmt.Sprintf("- [%s] 主人：%s\n  %s：%s\n", turn.Time, turn.User, charTag, turn.Assistant))
		} else {
			sb.WriteString(fmt.Sprintf("- 主人：%s\n  %s：%s\n", turn.User, charTag, turn.Assistant))
		}
	}
	return sb.String()
}

func (c *CompanionBrain) recordMemoryTurn(now time.Time, character, userText, assistantText string) {
	u := strings.TrimSpace(userText)
	a := strings.TrimSpace(assistantText)
	if u == "" || a == "" {
		return
	}
	c.mu.Lock()
	c.memoryTurns = append(c.memoryTurns, CompanionMemoryTurn{
		Time:      now.Format("15:04"),
		Character: strings.TrimSpace(character),
		User:      u,
		Assistant: a,
	})
	if len(c.memoryTurns) > maxCompanionMemoryTurns {
		c.memoryTurns = append([]CompanionMemoryTurn(nil), c.memoryTurns[len(c.memoryTurns)-maxCompanionMemoryTurns:]...)
	}
	memPath := c.memoryPath
	var snapshot []CompanionMemoryTurn
	if memPath != "" {
		snapshot = make([]CompanionMemoryTurn, len(c.memoryTurns))
		copy(snapshot, c.memoryTurns)
	}
	c.mu.Unlock()

	if memPath != "" && len(snapshot) > 0 {
		if data, err := json.MarshalIndent(snapshot, "", "  "); err == nil {
			_ = os.MkdirAll(filepath.Dir(memPath), 0o755)
			tmp := memPath + ".tmp"
			if err := os.WriteFile(tmp, data, 0o644); err == nil {
				_ = os.Rename(tmp, memPath)
			}
		}
	}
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

// NewCompanionBrain creates a CompanionBrain backed by persistent agy flash_lite CLI.
func NewCompanionBrain(agyBin string, idleTimeout time.Duration) *CompanionBrain {
	if idleTimeout <= 0 {
		idleTimeout = 10 * time.Minute
	}
	cb := &CompanionBrain{
		ownConvIDs:  make(map[string]struct{}),
		idleTimeout: idleTimeout,
	}
	cb.backend = newPersistentAGYProcess(agyBin, cb.RegisterOwnConversation)
	return cb
}

// NewCompanionBrainWithBackend creates a CompanionBrain with a custom/mock backend (for unit tests).
func NewCompanionBrainWithBackend(backend CompanionBackend) *CompanionBrain {
	return &CompanionBrain{
		backend:     backend,
		ownConvIDs:  make(map[string]struct{}),
		idleTimeout: 10 * time.Minute,
	}
}

// RegisterOwnConversation records a conversationId belonging to the companion brain.
func (c *CompanionBrain) RegisterOwnConversation(convID string) {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return
	}
	c.mu.Lock()
	c.ownConvIDs[convID] = struct{}{}
	c.mu.Unlock()
}

// IsOwnHook reports whether an incoming AGY hook event originated from the companion brain itself.
// Matches either known companion conversationId OR transcriptPath containing "antigravity-cli/"
// coupled with the companion prompt marker (recording convID on first sight).
func (c *CompanionBrain) IsOwnHook(convID, transcriptPath, lastUserInput string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()

	if convID != "" {
		if _, ok := c.ownConvIDs[convID]; ok {
			return true
		}
	}
	if strings.Contains(transcriptPath, "antigravity-cli/") {
		if strings.Contains(lastUserInput, CompanionPromptMarker) {
			if convID != "" {
				c.ownConvIDs[convID] = struct{}{}
			}
			return true
		}
	}
	return false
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
	backend := c.backend
	c.mu.Unlock()

	defer func() {
		c.mu.Lock()
		c.activeTurns--
		if c.activeTurns == 0 && !c.closed && c.idleTimeout > 0 {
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
			dispatchChannelDesc = fmt.Sprintf("- 当前未连接 Antigravity 桌面端侧边栏（LS 未连接），但本机已检测到 %s CLI 可作为备选派活通道。如果对方明确要求在 Antigravity IDE 里新开会话，请不要输出 `[DISPATCH]`，用人设口吻清晰提醒对方：Antigravity 出于安全隔离不会给底部 Terminal 终端注入侧边栏令牌，只需在 Antigravity 左侧 AI 对话输入框里发一句 `/pet-connect`（或让 AI 帮忙运行一次 `agy-petd connect-ls`）就能 1 秒热接通；如果对方只是让你直接把活派出去执行，你可以输出 `[DISPATCH]` 交给 %s 执行。", resolvedTarget, resolvedTarget)
		} else {
			dispatchChannelDesc = "- 当前未连接 Antigravity 桌面端侧边栏（LS 未连接）：本宠物已禁止通过后台 `agy -p` 执行任务，只允许通过 Antigravity 新开侧边栏会话执行。如果对方要求你改代码、修 Bug、跑命令或新开 IDE 会话，请不要输出 `[DISPATCH]`，直接用人设口吻如实提醒对方：当前尚未同步到 Antigravity 侧边栏令牌（注意 IDE 底部 Terminal 终端里直接跑脚本拿不到令牌哦），只需切到 Antigravity 左侧 AI 对话输入框发一句 `/pet-connect`（或让 AI 帮你跑一次 `./scripts/start.sh`），1 秒就能热接通，无需重启桌宠！"
		}
	}

	now := rtCtx.Now
	if now.IsZero() {
		now = time.Now()
	}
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

	memoryBlock := c.formatRecentMemoryBlock(10)

	fullPrompt := fmt.Sprintf(
		"%s\n[角色设定]\n%s%s\n[自身运行与权限能力（必须如实了解，严禁谎称无法查看本地代码或虚构不存在的会话）]\n"+
			"- 你是深度集成在 Google Antigravity 里的原生桌面伴侣，拥有完整的本地代码只读查看权限，也能通过 `[DISPATCH]` 派发完整权限任务。\n"+
			"%s\n"+
			"- 语音识别（STT）：macOS 本机实时预览 + 本机 Apple Silicon MLX Qwen3-ASR 0.6B（8bit，按需加载、闲置自动卸载）双轨中英混说高精度识别。\n"+
			"- 语音合成（TTS）：本机 Apple Silicon MLX 运行 Qwen3-TTS（固定声纹克隆锁定单一声线，按需加载、空闲自动卸载，支持 7 种声线与 7 种情绪）。\n"+
			"- 本地只读资源监控：下方 [当前时间与电脑实时状态] 中已经由守护进程直接采集并注入了本宠物自身各进程（AgyPetApp / agy-petd / voice-engine）及整机 CPU、内存、Swap、磁盘、高占用进程的实时只读数据；对方询问你占了多少内存/CPU 或电脑状态时，请直接引用这些实时数字自然回答，严禁谎称“被沙箱拦住看不到”，也不要为了查资源而派发任务。\n"+
			"- 推理大脑：Antigravity 集成的 Gemini 模型（轻聊秒回走 Gemini Hydrogen，复杂派发任务由集成 Pro 模型在新会话中执行并完成后主动语音汇报），自带多轮持久化聊天记忆。\n"+
			"- 当对方问简单代码/配置问题时，你可以直接用本地只读工具查完简短口语回复；当对方派发改代码、修 Bug、跑测试、复杂分析等任务时，请第一行严格输出 `[DISPATCH] <清晰完整的任务指令>`，换行后再用人设口吻简短确认收到。\n"+
			"- 如果对方让你演示、展示或轮播你的桌面宠物所有表情和动作（例如“演示所有表情动作”“看看你的全套表情”“来个才艺表演”），请第一行严格输出 `[SHOWCASE]`，换行后再用人设口吻简短说一句开演台词（绝对不要把它当作写代码任务用 `[DISPATCH]` 派发）。\n"+
			"- 如果对方明确要求你操控 macOS 电脑（仅限：打开/关闭应用、关闭浏览器单个标签页、打开网页/搜索网页、通过微信/飞书/钉钉/企业微信/QQ/Slack/Telegram/信息给联系人发消息），请第一行严格输出单行 `[CONTROL] <JSON>`，换行后再用人设口吻简短回应（注：关闭应用、关闭标签页与发消息默认会在守护进程弹出安全确认卡，切勿声称已直接发出/关闭，可说“我先弹确认卡给你核对~”）。JSON 格式如下（严禁把改代码/查日志等开发任务写成 `[CONTROL]`）：\n"+
			"  • `{\"type\":\"open_app\",\"app\":\"WeChat\"}`\n"+
			"  • `{\"type\":\"close_app\",\"app\":\"Safari\"}`\n"+
			"  • `{\"type\":\"close_tab\",\"app\":\"Google Chrome\",\"tab\":\"github\"}`（app、tab 均可选；tab 为标题或网址关键词，省略则关闭前台浏览器当前标签页）\n"+
			"  • `{\"type\":\"open_url\",\"url\":\"https://github.com\",\"app\":\"Google Chrome\"}`（app 可选）\n"+
			"  • `{\"type\":\"web_search\",\"query\":\"关键词\",\"engine\":\"google\"}`（engine 可选 google|bing|baidu|github）\n"+
			"  • `{\"type\":\"send_message\",\"app\":\"WeChat\",\"recipient\":\"联系人\",\"message\":\"正文\"}`\n"+
			"  • 如对方要求复杂跨应用多步桌面 UI 操作（例如看屏幕找按钮点击、操作第三方应用菜单/设置项），请走 `[DISPATCH]` 派发给 IDE Agent，通过 AGY-Pet 受控桌面 MCP 工具（`desktop_list`/`desktop_see`/`desktop_click`/`desktop_type`/`desktop_hotkey`/`desktop_menu`）分步执行。\n\n"+
			"[当前时间与电脑实时状态]\n- 时间：%s\n- 电脑状态：%s\n\n"+
			"[当前 AGY 任务状态]\n%s\n%s\n[对方刚才说]\n%s\n",
		CompanionPromptMarker,
		strings.TrimSpace(personaPrompt),
		packIdentityBlock,
		dispatchChannelDesc,
		timeLine,
		sysSummary,
		sessionsSummary,
		memoryBlock,
		strings.TrimSpace(userText),
	)

	var (
		prefixBuf      strings.Builder
		routeDecided   bool
		isDispatch     bool
		isShowcase     bool
		isControl      bool
		dispatchPrompt string
		controlJSON    string
		spokenAll      strings.Builder
	)

	emitSpoken := func(s string) {
		if s == "" {
			return
		}
		spokenAll.WriteString(s)
		if onTextDelta != nil {
			onTextDelta(s)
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

		// Wait until we can decide whether it starts with [DISPATCH], [SHOWCASE], [CONTROL], or [CHAT]
		if strings.HasPrefix(trimmed, "[") && !strings.Contains(trimmed, "\n") && !final {
			if strings.HasPrefix(trimmed, "[DISPATCH]") || strings.HasPrefix(trimmed, "[CONTROL]") {
				// Wait for newline to get full single-line payload.
				return
			}
			if len(trimmed) < len("[SHOWCASE]") &&
				(strings.HasPrefix("[DISPATCH]", trimmed) ||
					strings.HasPrefix("[SHOWCASE]", trimmed) ||
					strings.HasPrefix("[CONTROL]", trimmed) ||
					strings.HasPrefix("[CHAT]", trimmed)) {
				return
			}
		}

		routeDecided = true
		if strings.HasPrefix(trimmed, "[CONTROL]") {
			isControl = true
			rest := strings.TrimPrefix(trimmed, "[CONTROL]")
			rest = strings.TrimLeft(rest, "`* ")
			firstLine, after, hasNL := strings.Cut(rest, "\n")
			controlJSON = strings.TrimSpace(strings.Trim(firstLine, "`*"))
			if onRouteDecided != nil {
				onRouteDecided("control", controlJSON)
			}
			if hasNL && strings.TrimSpace(after) != "" {
				emitSpoken(strings.TrimLeft(after, " \t\r\n"))
			}
			return
		}

		if strings.HasPrefix(trimmed, "[DISPATCH]") {
			isDispatch = true
			rest := strings.TrimPrefix(trimmed, "[DISPATCH]")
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
				emitSpoken(strings.TrimLeft(after, " \t\r\n"))
			}
			return
		}

		if strings.HasPrefix(trimmed, "[SHOWCASE]") {
			isShowcase = true
			rest := strings.TrimLeft(strings.TrimPrefix(trimmed, "[SHOWCASE]"), " \t\r\n")
			if onRouteDecided != nil {
				onRouteDecided("showcase", "")
			}
			emitSpoken(rest)
			return
		}

		if strings.HasPrefix(trimmed, "[CHAT]") {
			rest := strings.TrimLeft(strings.TrimPrefix(trimmed, "[CHAT]"), " \t\r\n")
			if onRouteDecided != nil {
				onRouteDecided("chat", "")
			}
			emitSpoken(rest)
			return
		}

		if onRouteDecided != nil {
			onRouteDecided("chat", "")
		}
		emitSpoken(trimmed)
	}

	convID, err := backend.SendTurn(ctx, fullPrompt, func(delta string) {
		if !routeDecided {
			prefixBuf.WriteString(delta)
			decideRoute(prefixBuf.String(), false)
			return
		}
		emitSpoken(delta)
	})
	if convID != "" {
		c.RegisterOwnConversation(convID)
	}
	if !routeDecided {
		decideRoute(prefixBuf.String(), true)
	}
	spokenFinal := strings.TrimSpace(spokenAll.String())
	if err != nil {
		return CompanionReply{
			IsDispatch:     isDispatch,
			IsShowcase:     isShowcase,
			IsControl:      isControl,
			DispatchPrompt: dispatchPrompt,
			ControlJSON:    controlJSON,
			SpokenText:     spokenFinal,
		}, err
	}
	c.recordMemoryTurn(now, rtCtx.PackSelfName, userText, spokenFinal)
	return CompanionReply{
		IsDispatch:     isDispatch,
		IsShowcase:     isShowcase,
		IsControl:      isControl,
		DispatchPrompt: dispatchPrompt,
		ControlJSON:    controlJSON,
		SpokenText:     spokenFinal,
	}, nil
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
	c.activeTurns++
	if c.idleTimer != nil {
		c.idleTimer.Stop()
	}
	backend := c.backend
	c.mu.Unlock()

	defer func() {
		c.mu.Lock()
		c.activeTurns--
		if c.activeTurns == 0 && !c.closed && c.idleTimeout > 0 {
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
	if strings.HasPrefix(s, "[DISPATCH]") || strings.HasPrefix(s, "[CONTROL]") {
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

// Close shuts down the companion brain backend.
func (c *CompanionBrain) Close() {
	c.mu.Lock()
	c.closed = true
	if c.idleTimer != nil {
		c.idleTimer.Stop()
	}
	backend := c.backend
	c.mu.Unlock()
	if backend != nil {
		backend.Close()
	}
}

// Warmup pre-spawns the persistent agy CLI process in the background so the first
// voice turn does not pay subprocess cold-start latency.
func (c *CompanionBrain) Warmup() {
	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return
	}
	backend := c.backend
	c.mu.Unlock()
	if proc, ok := backend.(*persistentAGYProcess); ok {
		_ = proc.ensureStarted()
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

// companionModelCandidates prioritizes the fastest Gemini Hydrogen (Low) model in Antigravity,
// using canonical CLI model IDs (which already encode low effort) and automatically stepping down
// to Helium, Neon, or CLI default ("") if model IDs change in future AGY releases.
var companionModelCandidates = []string{
	"gemini-4-hydrogen-low",
	"gemini-helium-low",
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

// persistentAGYProcess manages a long-lived `agy --input-format stream-json --output-format stream-json`.
type persistentAGYProcess struct {
	mu       sync.Mutex
	turnMu   sync.Mutex
	agyBin   string
	onConv   func(string)
	modelIdx int

	cmd     *exec.Cmd
	stdin   io.WriteCloser
	linesCh chan streamLine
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
		agyBin: agyBin,
		onConv: onConv,
	}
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
	modelID := ""
	if p.modelIdx >= 0 && p.modelIdx < len(companionModelCandidates) {
		modelID = companionModelCandidates[p.modelIdx]
	}
	args := buildCompanionAGYArgs(modelID)
	cmd := exec.Command(p.agyBin, args...)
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
	go func(c *exec.Cmd, r io.ReadCloser, ch chan streamLine) {
		defer close(ch)
		defer func() {
			_ = c.Wait()
			p.mu.Lock()
			if p.cmd == c {
				p.cmd = nil
				p.stdin = nil
				p.linesCh = nil
			}
			p.mu.Unlock()
		}()
		scanner := bufio.NewScanner(r)
		scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
		for scanner.Scan() {
			b := make([]byte, len(scanner.Bytes()))
			copy(b, scanner.Bytes())
			ch <- streamLine{data: b}
		}
		if err := scanner.Err(); err != nil {
			ch <- streamLine{err: err}
		}
	}(cmd, stdout, linesCh)

	p.cmd = cmd
	p.stdin = stdin
	p.linesCh = linesCh
	return nil
}

func (p *persistentAGYProcess) stopLocked() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.stdin != nil {
		_ = p.stdin.Close()
		p.stdin = nil
	}
	if p.cmd != nil && p.cmd.Process != nil {
		_ = p.cmd.Process.Kill()
		p.cmd = nil
	}
	p.linesCh = nil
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
	if p.modelIdx+1 < len(companionModelCandidates) {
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
		if _, err := stdin.Write(payload); err != nil {
			return "", err
		}
	}

	var convID string
	var gotAnyText bool
	for {
		select {
		case <-ctx.Done():
			// Restart process on barge-in cancellation so next turn starts cleanly without stale output.
			p.stopLocked()
			return convID, ctx.Err()
		case sl, ok := <-linesCh:
			if !ok {
				if gotAnyText {
					return convID, nil
				}
				return convID, io.EOF
			}
			if sl.err != nil {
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
