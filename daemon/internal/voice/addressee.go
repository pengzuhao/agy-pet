package voice

import (
	"regexp"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"
)

// AddresseeAction represents the Layer-1 local addressee classification outcome
// for continuous open-mic chat utterances.
type AddresseeAction string

const (
	// AddresseeAllow means the utterance is clearly directed at the pet.
	AddresseeAllow AddresseeAction = "allow"
	// AddresseeAmbiguous means local rules are uncertain; let the CompanionBrain
	// judge with conversation memory and its [IGNORE] route enabled.
	AddresseeAmbiguous AddresseeAction = "ambiguous"
	// AddresseeIgnore means the utterance is high-confidence room/bystander chatter
	// and must be dropped BEFORE invoking any LLM or TTS.
	AddresseeIgnore AddresseeAction = "ignore"
)

// AddresseeContext provides active pet identity, acoustic multi-speaker cues,
// and recent dialogue state for local addressee gating.
type AddresseeContext struct {
	PackSelfName         string
	PackName             string
	WakeAliases          []string
	UserNickname         string
	GuestBypass          bool
	MultiSpeakerDetected bool
	DistinctSpeakers     int
	LastAssistantText    string
	LastTurnInterrupted  bool
	LastTurnRecent       bool
}

// AddresseeDecision is the result of Layer-1 local addressee filtering.
type AddresseeDecision struct {
	Action      AddresseeAction
	Reason      string
	CleanedText string
	Trimmed     bool
}

var (
	// Strong standalone phone/video call or messaging phrases (not directed at the pet).
	strongPhoneCallPhrases = []string{
		"打个电话",
		"先打电话",
		"接个电话",
		"接电话",
		"挂电话",
		"先挂了",
		"聊视频",
		"打视频",
		"打个视频",
		"视频通话",
		"给人家语音",
		"发个语音",
		"回个语音",
		"喂喂喂",
		"听得见吗",
		"信号不好",
		"打语音电话",
		"接个视频",
	}
	strongPhoneCallRegexes = []*regexp.Regexp{
		regexp.MustCompile(`给你们.{0,4}视频`),
		regexp.MustCompile(`和.{1,4}打个电话`),
		regexp.MustCompile(`跟.{1,4}打个电话`),
		regexp.MustCompile(`给.{1,4}打个电话`),
		regexp.MustCompile(`和.{1,4}打电话`),
		regexp.MustCompile(`跟.{1,4}打电话`),
		regexp.MustCompile(`给.{1,4}打电话`),
		regexp.MustCompile(`给.{1,4}发个?信息`),
		regexp.MustCompile(`给.{1,4}回个?信息`),
		regexp.MustCompile(`看谁发信息`),
	}
	// Secondary phone/messaging signals that indicate call chatter when >=2 co-occur.
	secondaryCallSignals = []string{
		"发个信息",
		"发信息",
		"回信息",
		"回个信息",
		"回微信",
		"发微信",
		"语音一下",
		"拜拜",
		"我关一下",
		"先挂",
		"挂了",
		"老二发信息",
		"谁发信息",
		"打完再",
		"等会再打",
	}
	// Explicit request to the pet to perform an action (prevents false drops on "帮我给妈妈写祝福").
	petActionAssistPrefixes = []string{
		"帮我打",
		"帮我发",
		"帮我回",
		"帮我给",
		"替我发",
		"替我回",
		"替我给",
		"帮我写",
		"帮我查",
		"帮我看",
		"帮我改",
		"帮我修",
		"帮我找",
	}
	// Phrases clearly talking to / instructing another human in the room.
	thirdPartyDirectivePhrases = []string{
		"你给他说",
		"你给她说",
		"你跟他说",
		"你跟她说",
		"你给爸爸",
		"你给妈妈",
		"你给老爸",
		"你给老妈",
		"你给姥姥",
		"你给奶奶",
		"你跟爸爸",
		"你跟妈妈",
		"你跟姥姥",
		"你跟奶奶",
		"去问爸爸",
		"去问妈妈",
		"去叫爸爸",
		"去叫妈妈",
		"喊爸爸",
		"喊妈妈",
	}
	// Kinship vocatives at the start of an utterance (e.g. "妈妈，你帮我...").
	leadingKinshipVocatives = []string{
		"爸爸", "老爸", "爸",
		"妈妈", "老妈", "妈",
		"姥姥", "外婆", "姥爷", "外公",
		"奶奶", "爷爷",
		"老公", "老婆",
		"老二", "老大",
	}
	// Short continuation phrases right after the pet was interrupted.
	interruptedContinuationPhrases = []string{
		"没事你说",
		"没事你继续",
		"你说吧",
		"你说",
		"继续说",
		"你继续说",
		"你继续",
		"继续",
		"接着说",
		"你接着说",
		"你讲吧",
		"没关系你说",
		"没事请说",
		"继续讲",
	}
	// Explicit computer/work task signals (protected against multi-speaker drops).
	workTaskSignals = []string{
		"代码", "bug", "报错", "日志", "电脑", "内存", "cpu", "磁盘", "终端",
		"部署", "提交", "测试", "编译", "重启", "集群", "pod", "k8s", "docker",
		"git", "pr", "api", "文件", "项目", "仓库", "脚本", "帮我",
	}
	// Short self-Q&A answer starters when someone answers a question within the same clip.
	selfQAAnswerStarters = []string{
		"吃完了", "买了", "买好了", "好了", "到了", "走了", "来了", "知道了",
		"没有", "没买", "没吃", "没呢", "还没", "不是", "是的", "对的",
		"好的", "好呀", "行", "嗯", "哦",
	}
	// Leading fillers allowed right before a direct pet call-name inside a clause.
	directPetLeadingFillers = []string{
		"我还", "喂", "嘿", "嗨", "哎", "诶", "欸", "那个", "这个", "你好", "您好", "哈喽",
		"请问", "对啦", "对了", "嗯", "啊", "哦", "呃", "额",
	}
)

// EvaluateChatAddressee performs zero-latency (<1ms) Layer-1 filtering on continuous
// chat mode utterances to block obvious multi-person room chatter, phone/video calls,
// third-person talk about the pet, and self-contained bystander Q&A before any LLM call.
func EvaluateChatAddressee(text string, ctx AddresseeContext) AddresseeDecision {
	raw := strings.TrimSpace(text)
	if raw == "" {
		return AddresseeDecision{Action: AddresseeIgnore, Reason: "empty"}
	}

	petNames := collectPetCallNames(ctx)
	clauses := splitChatClauses(raw)
	if len(clauses) == 0 {
		return AddresseeDecision{Action: AddresseeIgnore, Reason: "empty"}
	}

	// 1. Scan clauses for direct pet vocative vs. third-person mention about the pet.
	directIdx := -1
	directMatchOffset := -1
	hasThirdPersonPetMention := false

	for i, cl := range clauses {
		if isThirdPersonPetMention(cl, petNames) {
			hasThirdPersonPetMention = true
			continue
		}
		if off := findDirectPetAddressOffset(cl, petNames); off >= 0 {
			directIdx = i
			directMatchOffset = off
			break
		}
	}

	// 2. If a direct pet vocative was found, handle clean pass or mixed-utterance trimming.
	if directIdx >= 0 {
		// Trim trailing phone/video-call takeover clauses if present after the pet-addressed clause.
		endIdx := len(clauses)
		trimmedTail := false
		for endIdx > directIdx+1 && isClausePhoneOrThirdParty(clauses[endIdx-1], ctx.UserNickname) {
			endIdx--
			trimmedTail = true
		}

		// Trim bystander prefix clauses if the pet was only addressed mid-utterance.
		if directIdx > 0 {
			prefix := strings.TrimSpace(strings.Join(clauses[:directIdx], ""))
			prefixRunes := utf8.RuneCountInString(stripPunctuationRunes(prefix))
			prefixIsBystander := hasThirdPersonPetMention ||
				ctx.MultiSpeakerDetected ||
				hasPhoneCallChatter(prefix) ||
				hasThirdPartyDirective(prefix, ctx.UserNickname) ||
				hasSelfContainedQA(clauses[:directIdx]) ||
				prefixRunes >= 16
			if prefixIsBystander {
				focusedClauses := make([]string, 0, endIdx-directIdx)
				firstClause := clauses[directIdx]
				if directMatchOffset > 0 && directMatchOffset < len(firstClause) {
					firstClause = strings.TrimSpace(firstClause[directMatchOffset:])
				}
				focusedClauses = append(focusedClauses, firstClause)
				focusedClauses = append(focusedClauses, clauses[directIdx+1:endIdx]...)
				cleaned := strings.TrimSpace(strings.Join(focusedClauses, ""))
				if cleaned != "" {
					return AddresseeDecision{
						Action:      AddresseeAllow,
						Reason:      "trimmed_to_pet_address",
						CleanedText: cleaned,
						Trimmed:     true,
					}
				}
			}
		}

		if trimmedTail {
			cleaned := strings.TrimSpace(strings.Join(clauses[:endIdx], ""))
			if cleaned != "" {
				return AddresseeDecision{
					Action:      AddresseeAllow,
					Reason:      "trimmed_call_tail",
					CleanedText: cleaned,
					Trimmed:     true,
				}
			}
		}

		return AddresseeDecision{
			Action:      AddresseeAllow,
			Reason:      "direct_pet_address",
			CleanedText: raw,
		}
	}

	// 3. No direct pet vocative: check short continuation right after an interrupted reply.
	if ctx.LastTurnInterrupted && isInterruptedContinuation(raw) && !hasPhoneCallChatter(raw) && !hasThirdPartyDirective(raw, ctx.UserNickname) {
		return AddresseeDecision{
			Action:      AddresseeAllow,
			Reason:      "interrupted_continuation",
			CleanedText: raw,
		}
	}

	// 4. Third-person talk ABOUT the pet (e.g. "哪有大肥鱼啊？就是我老爸电脑上面的").
	if hasThirdPersonPetMention {
		return AddresseeDecision{
			Action: AddresseeIgnore,
			Reason: "bystander_third_person_pet",
		}
	}

	// 5. Phone / video call / messaging chatter (excluding explicit "帮我给...写/发" requests to the pet).
	if !hasPetActionAssistRequest(raw) && hasPhoneCallChatter(raw) {
		return AddresseeDecision{
			Action: AddresseeIgnore,
			Reason: "bystander_phone_call",
		}
	}

	// 6. Explicit third-party human directive / kinship side-talk.
	if !hasPetActionAssistRequest(raw) && hasThirdPartyDirective(raw, ctx.UserNickname) {
		return AddresseeDecision{
			Action: AddresseeIgnore,
			Reason: "bystander_third_party",
		}
	}

	// 7. Self-contained multi-person Q&A within a single utterance ("吃完了没有？吃完了").
	if hasSelfContainedQA(clauses) && !hasTopicOverlap(raw, ctx.LastAssistantText) {
		return AddresseeDecision{
			Action: AddresseeIgnore,
			Reason: "bystander_self_qa",
		}
	}

	// 8. Acoustic multi-speaker clip (CAM++ confirmed >=2 speakers) with no pet address,
	// no recent topic continuity, and no work/computer task signal.
	if ctx.MultiSpeakerDetected && !hasWorkTaskSignal(raw) && !hasTopicOverlap(raw, ctx.LastAssistantText) {
		return AddresseeDecision{
			Action: AddresseeIgnore,
			Reason: "bystander_multi_speaker",
		}
	}

	return AddresseeDecision{
		Action:      AddresseeAmbiguous,
		Reason:      "ambiguous",
		CleanedText: raw,
	}
}

func collectPetCallNames(ctx AddresseeContext) []string {
	seen := make(map[string]struct{}, 16)
	out := make([]string, 0, 16)
	add := func(s string) {
		trimmed := strings.TrimSpace(s)
		norm := normalizeWakeToken(trimmed)
		if utf8.RuneCountInString(norm) < 2 {
			return
		}
		if _, ok := seen[norm]; ok {
			return
		}
		seen[norm] = struct{}{}
		out = append(out, trimmed)
	}
	add(ctx.PackSelfName)
	add(ctx.PackName)
	for _, a := range ctx.WakeAliases {
		add(a)
	}
	for _, t := range universalGuestWakeTerms {
		add(t)
	}
	sort.Slice(out, func(i, j int) bool {
		return utf8.RuneCountInString(out[i]) > utf8.RuneCountInString(out[j])
	})
	return out
}

func splitChatClauses(text string) []string {
	var clauses []string
	var cur strings.Builder
	for _, r := range text {
		cur.WriteRune(r)
		switch r {
		case '。', '！', '？', '!', '?', '；', ';', '\n':
			if s := strings.TrimSpace(cur.String()); s != "" {
				clauses = append(clauses, s)
			}
			cur.Reset()
		}
	}
	if s := strings.TrimSpace(cur.String()); s != "" {
		clauses = append(clauses, s)
	}
	return clauses
}

func isThirdPersonPetMention(clause string, petNames []string) bool {
	if len(petNames) == 0 {
		return false
	}
	lower := strings.ToLower(clause)
	mentioned := false
	matchedName := ""
	for _, name := range petNames {
		ln := strings.ToLower(name)
		if ln != "" && strings.Contains(lower, ln) {
			mentioned = true
			matchedName = ln
			break
		}
	}
	if !mentioned {
		return false
	}

	thirdPersonAroundPet := []string{
		"哪有" + matchedName,
		"哪里有" + matchedName,
		"什么叫" + matchedName,
		"什么" + matchedName,
		"叫" + matchedName + "的",
		"这个" + matchedName,
		"那个" + matchedName,
		"你看" + matchedName,
		"给你看" + matchedName,
		"电脑上面的" + matchedName,
		"电脑上的" + matchedName,
		matchedName + "就是我",
		matchedName + "就是爸爸",
		matchedName + "就是老爸",
		matchedName + "是爸爸",
		matchedName + "是我爸",
		matchedName + "在电脑",
	}
	for _, pat := range thirdPersonAroundPet {
		if strings.Contains(lower, pat) {
			return true
		}
	}
	return false
}

// findDirectPetAddressOffset returns the byte offset of a direct pet vocative in clause,
// or -1 if the clause does not directly address the pet.
func findDirectPetAddressOffset(clause string, petNames []string) int {
	if len(petNames) == 0 {
		return -1
	}
	trimmed := strings.TrimLeftFunc(clause, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsPunct(r) || unicode.IsSymbol(r)
	})
	if trimmed == "" {
		return -1
	}

	// Check sentence-start (after optional brief filler like "我还" / "喂" / "那个").
	candidate := trimmed
	for i := 0; i < 2; i++ {
		stripped := false
		for _, f := range directPetLeadingFillers {
			if strings.HasPrefix(strings.ToLower(candidate), strings.ToLower(f)) {
				rest := candidate[len(f):]
				rest = strings.TrimLeftFunc(rest, func(r rune) bool {
					return unicode.IsSpace(r) || r == '，' || r == ',' || r == '、'
				})
				if rest != "" {
					candidate = rest
					stripped = true
					break
				}
			}
		}
		if !stripped {
			break
		}
	}

	lowerClause := strings.ToLower(clause)
	lowerCand := strings.ToLower(candidate)
	for _, name := range petNames {
		ln := strings.ToLower(name)
		if ln == "" {
			continue
		}
		if strings.HasPrefix(lowerCand, ln) {
			idx := strings.Index(lowerClause, ln)
			if idx >= 0 {
				return idx
			}
		}
		// Also accept mid-clause vocative preceded by comma/space and followed by comma/question/second-person "你".
		idx := strings.Index(lowerClause, ln)
		if idx > 0 {
			afterIdx := idx + len(ln)
			after := ""
			if afterIdx < len(clause) {
				after = clause[afterIdx:]
			}
			// Must be followed by comma/punctuation/pause or direct address ("你"/"帮"/"要"/"能"/"会").
			if after == "" || strings.HasPrefix(after, "，") || strings.HasPrefix(after, ",") ||
				strings.HasPrefix(after, "！") || strings.HasPrefix(after, "!") ||
				strings.HasPrefix(after, "你") || strings.HasPrefix(after, "帮") ||
				strings.HasPrefix(after, "要") || strings.HasPrefix(after, "能") ||
				strings.HasPrefix(after, "会") {
				return idx
			}
		}
	}
	return -1
}

func hasPetActionAssistRequest(text string) bool {
	lower := strings.ToLower(text)
	for _, p := range petActionAssistPrefixes {
		if strings.Contains(lower, p) {
			return true
		}
	}
	return false
}

func hasPhoneCallChatter(text string) bool {
	// Exclude past-tense return ("刚打完电话回来")
	if strings.Contains(text, "打完电话") || strings.Contains(text, "挂完电话") || strings.Contains(text, "接完电话") {
		return false
	}
	for _, p := range strongPhoneCallPhrases {
		if strings.Contains(text, p) {
			return true
		}
	}
	for _, re := range strongPhoneCallRegexes {
		if re.MatchString(text) {
			return true
		}
	}
	hits := 0
	for _, sig := range secondaryCallSignals {
		if strings.Contains(text, sig) {
			hits++
		}
	}
	return hits >= 2
}

func hasThirdPartyDirective(text string, userNickname string) bool {
	for _, p := range thirdPartyDirectivePhrases {
		if strings.Contains(text, p) {
			return true
		}
	}
	trimmed := strings.TrimLeftFunc(text, func(r rune) bool {
		return unicode.IsSpace(r) || unicode.IsPunct(r)
	})
	nick := strings.TrimSpace(userNickname)
	for _, kin := range leadingKinshipVocatives {
		if kin == nick {
			continue
		}
		if strings.HasPrefix(trimmed, kin+"，") || strings.HasPrefix(trimmed, kin+",") ||
			strings.HasPrefix(trimmed, kin+"你") {
			return true
		}
	}
	return false
}

func isClausePhoneOrThirdParty(clause string, userNickname string) bool {
	if hasPhoneCallChatter(clause) || hasThirdPartyDirective(clause, userNickname) {
		return true
	}
	for _, sig := range secondaryCallSignals {
		if strings.Contains(clause, sig) {
			return true
		}
	}
	return false
}

func isInterruptedContinuation(text string) bool {
	core := stripPunctuationRunes(text)
	if utf8.RuneCountInString(core) == 0 || utf8.RuneCountInString(core) > 12 {
		return false
	}
	for _, p := range interruptedContinuationPhrases {
		if core == p {
			return true
		}
	}
	return false
}

func hasSelfContainedQA(clauses []string) bool {
	if len(clauses) < 2 {
		return false
	}
	for i := 0; i < len(clauses)-1; i++ {
		q := strings.TrimSpace(clauses[i])
		if !(strings.HasSuffix(q, "？") || strings.HasSuffix(q, "?")) {
			continue
		}
		if !(strings.Contains(q, "没？") || strings.Contains(q, "没有？") ||
			strings.Contains(q, "吗？") || strings.Contains(q, "了没") ||
			strings.Contains(q, "了吗")) {
			continue
		}
		next := strings.TrimLeftFunc(clauses[i+1], func(r rune) bool {
			return unicode.IsSpace(r) || unicode.IsPunct(r)
		})
		for _, ans := range selfQAAnswerStarters {
			if strings.HasPrefix(next, ans) {
				return true
			}
		}
	}
	return false
}

func hasWorkTaskSignal(text string) bool {
	lower := strings.ToLower(text)
	for _, kw := range workTaskSignals {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}

// hasTopicOverlap checks whether text shares at least one meaningful 2-rune CJK bigram
// with the pet's most recent reply, preserving natural multi-turn continuations.
func hasTopicOverlap(text, lastAssistant string) bool {
	a := extractCJKContentRunes(text)
	b := extractCJKContentRunes(lastAssistant)
	if len(a) < 2 || len(b) < 2 {
		return false
	}
	stopBigrams := map[string]struct{}{
		"可以": {}, "好的": {}, "什么": {}, "怎么": {}, "这个": {}, "那个": {},
		"一下": {}, "一个": {}, "就是": {}, "不是": {}, "没有": {}, "我们": {},
		"你们": {}, "他们": {}, "主人": {}, "今天": {}, "现在": {}, "时候": {},
		"觉得": {}, "知道": {}, "这里": {}, "那里": {}, "不要": {}, "真的": {},
	}
	bSet := make(map[string]struct{}, len(b))
	for i := 0; i < len(b)-1; i++ {
		bg := string(b[i : i+2])
		if _, stop := stopBigrams[bg]; !stop {
			bSet[bg] = struct{}{}
		}
	}
	for i := 0; i < len(a)-1; i++ {
		bg := string(a[i : i+2])
		if _, ok := bSet[bg]; ok {
			return true
		}
	}
	return false
}

func extractCJKContentRunes(s string) []rune {
	out := make([]rune, 0, len(s)/3)
	for _, r := range s {
		if unicode.In(r, unicode.Han) {
			out = append(out, r)
		}
	}
	return out
}

func stripPunctuationRunes(s string) string {
	var sb strings.Builder
	for _, r := range s {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			sb.WriteRune(unicode.ToLower(r))
		}
	}
	return sb.String()
}
