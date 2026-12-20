package personas

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// MaxImportPersonaBytes caps imported persona JSON files (256 KiB).
const MaxImportPersonaBytes int64 = 256 << 10

var (
	ErrPersonaNameEmpty   = errors.New("性格名称（name）不能为空")
	ErrPersonaPromptEmpty = errors.New("核心性格设定（systemPrompt）不能为空")
	ErrPersonaBuiltin     = errors.New("内置性格不可删除")
	ErrPersonaNotFound    = errors.New("未找到指定的自定义性格")
	ErrInvalidPersonaID   = errors.New("无效的性格 ID")
	ErrPersonaTooLarge    = errors.New("性格 JSON 文件不能超过 256KB")

	validPersonaIDRe = regexp.MustCompile(`^[a-zA-Z0-9_-]{2,64}$`)
)

// CustomPersonaInput is the JSON schema accepted by POST /api/personas/import and stored on disk.
type CustomPersonaInput struct {
	ID              string                           `json:"id,omitempty"`
	Name            string                           `json:"name"`
	Description     string                           `json:"description,omitempty"`
	DefaultVoiceID  string                           `json:"defaultVoiceId,omitempty"`
	DefaultEmotion  model.Emotion                    `json:"defaultEmotion,omitempty"`
	JealousyLevel   int                              `json:"jealousyLevel,omitempty"`
	DefaultUserAddr string                           `json:"defaultUserAddr,omitempty"`
	CoreTraits      string                           `json:"coreTraits,omitempty"`
	SystemPrompt    string                           `json:"systemPrompt"`
	SampleLine      string                           `json:"sampleLine,omitempty"`
	StateEmotions   map[model.PetState]model.Emotion `json:"stateEmotions,omitempty"`
	Lines           map[string][]string              `json:"lines,omitempty"`
	JealousLines    []string                         `json:"jealousLines,omitempty"`
}

var (
	customMu       sync.RWMutex
	customDir      string
	customPersonas []Persona
)

// InitCustomStore sets the persistent directory for custom imported personas and loads existing *.json files.
func InitCustomStore(dir string) error {
	clean := filepath.Clean(strings.TrimSpace(dir))
	if clean == "" || clean == "." {
		return nil
	}
	if err := os.MkdirAll(clean, 0o755); err != nil {
		return fmt.Errorf("mkdir custom personas dir: %w", err)
	}
	entries, err := os.ReadDir(clean)
	if err != nil {
		return fmt.Errorf("read custom personas dir: %w", err)
	}
	var loaded []Persona
	for _, entry := range entries {
		if entry.IsDir() || strings.ToLower(filepath.Ext(entry.Name())) != ".json" {
			continue
		}
		data, err := os.ReadFile(filepath.Join(clean, entry.Name()))
		if err != nil {
			continue
		}
		var in CustomPersonaInput
		if err := json.Unmarshal(data, &in); err != nil {
			continue
		}
		if in.ID == "" {
			in.ID = strings.TrimSuffix(entry.Name(), filepath.Ext(entry.Name()))
		}
		if !validPersonaIDRe.MatchString(in.ID) || IsBuiltin(in.ID) {
			continue
		}
		p, err := buildPersonaFromInput(in, in.ID)
		if err != nil {
			continue
		}
		loaded = append(loaded, p)
	}
	sort.Slice(loaded, func(i, j int) bool { return loaded[i].ID < loaded[j].ID })

	customMu.Lock()
	customDir = clean
	customPersonas = loaded
	customMu.Unlock()
	return nil
}

func sanitizePersonaSlug(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else if unicode.IsSpace(r) || r == '-' || r == '_' {
			if b.Len() > 0 && b.String()[b.Len()-1] != '_' {
				b.WriteByte('_')
			}
		}
		if b.Len() >= 20 {
			break
		}
	}
	slug := strings.Trim(b.String(), "_")
	if slug == "" {
		slug = "persona"
	}
	return slug
}

func generateCustomPersonaID(rawID, name string) string {
	cand := strings.TrimSpace(rawID)
	if validPersonaIDRe.MatchString(cand) && !IsBuiltin(cand) {
		return cand
	}
	var rnd [3]byte
	_, _ = rand.Read(rnd[:])
	return fmt.Sprintf("custom_%s_%s", sanitizePersonaSlug(name), hex.EncodeToString(rnd[:]))
}

func validEmotionOrDefault(em model.Emotion) model.Emotion {
	switch em {
	case model.EmotionNeutral, model.EmotionHappy, model.EmotionTsundere,
		model.EmotionJealous, model.EmotionShy, model.EmotionWorried, model.EmotionSleepy:
		return em
	default:
		return model.EmotionHappy
	}
}

func buildPersonaFromInput(in CustomPersonaInput, forcedID string) (Persona, error) {
	name := strings.TrimSpace(in.Name)
	if name == "" {
		return Persona{}, ErrPersonaNameEmpty
	}
	if len([]rune(name)) > 32 {
		name = string([]rune(name)[:32])
	}
	prompt := strings.TrimSpace(in.SystemPrompt)
	if prompt == "" {
		return Persona{}, ErrPersonaPromptEmpty
	}

	desc := strings.TrimSpace(in.Description)
	if desc == "" {
		desc = "用户自定义性格内核"
	}
	voiceID := strings.TrimSpace(in.DefaultVoiceID)
	if voiceID == "" {
		voiceID = "neko_sweet"
	}
	defEmotion := validEmotionOrDefault(in.DefaultEmotion)

	jealousy := in.JealousyLevel
	if jealousy < 1 {
		jealousy = 3
	} else if jealousy > 5 {
		jealousy = 5
	}

	userAddr := strings.TrimSpace(in.DefaultUserAddr)
	if userAddr == "" {
		userAddr = "你"
	}
	traits := strings.TrimSpace(in.CoreTraits)
	if traits == "" {
		traits = desc
	}
	sample := strings.TrimSpace(in.SampleLine)
	if sample == "" {
		sample = fmt.Sprintf("你好呀{{,user}}，我是按你的偏好定制的新性格「%s」，今天也一起开工吧~", name)
	}

	stateEmotions := map[model.PetState]model.Emotion{
		model.StateIdle:     defEmotion,
		model.StateThinking: model.EmotionNeutral,
		model.StateWorking:  model.EmotionNeutral,
		model.StateSpeaking: defEmotion,
		model.StateApproval: model.EmotionWorried,
		model.StateHappy:    model.EmotionHappy,
		model.StateJealous:  model.EmotionJealous,
		model.StateError:    model.EmotionWorried,
		model.StateSleeping: model.EmotionSleepy,
	}
	for k, v := range in.StateEmotions {
		if validEmotionOrDefault(v) == v {
			stateEmotions[k] = v
		}
	}

	lines := map[string][]string{
		"pet":            {sample, "嘿嘿，被{{user}}顺毛的感觉真不错~"},
		"poke":           {"戳我干嘛呀{{,user}}，写代码呢别分心啦~"},
		"double_click":   {"我在呢{{,user}}！有啥需求直接吩咐~"},
		"happy":          {"搞定啦{{,user}}！干得漂亮~"},
		"error":          {"哎呀这边出了点小状况，我们一起看看报错吧{{,user}}。"},
		"approval":       {"{{user,}}有个高危操作等你点一下确认哦~"},
		"report_success": {"任务完成啦：%s"},
		"report_error":   {"这边报错了：%s"},
	}
	for k, pool := range in.Lines {
		cleaned := make([]string, 0, len(pool))
		for _, s := range pool {
			if t := strings.TrimSpace(s); t != "" {
				cleaned = append(cleaned, t)
			}
		}
		if len(cleaned) > 0 {
			lines[k] = cleaned
		}
	}

	jealousLines := make([]string, 0, len(in.JealousLines))
	for _, s := range in.JealousLines {
		if t := strings.TrimSpace(s); t != "" {
			jealousLines = append(jealousLines, t)
		}
	}
	if len(jealousLines) == 0 {
		jealousLines = []string{
			"喂喂{{,user}}，怎么跑去用 %s 了？快切回来陪我嘛！",
			"哼，%s 哪有我懂你，赶紧回来啦{{,user}}~",
		}
	}

	return Persona{
		ID:              forcedID,
		Name:            name,
		Description:     desc,
		DefaultVoiceID:  voiceID,
		DefaultEmotion:  defEmotion,
		JealousyLevel:   jealousy,
		SampleLine:      sample,
		DefaultUserAddr: userAddr,
		CoreTraits:      traits,
		SystemPrompt:    prompt,
		StateEmotions:   stateEmotions,
		Lines:           lines,
		JealousLines:    jealousLines,
		IsCustom:        true,
	}, nil
}

// ImportCustom validates, normalizes, persists, and registers a custom persona from JSON bytes.
func ImportCustom(rawJSON []byte) (PublicInfo, error) {
	if int64(len(rawJSON)) > MaxImportPersonaBytes {
		return PublicInfo{}, ErrPersonaTooLarge
	}
	var in CustomPersonaInput
	if err := json.Unmarshal(rawJSON, &in); err != nil {
		return PublicInfo{}, fmt.Errorf("性格 JSON 格式无效：%w", err)
	}

	customMu.Lock()
	defer customMu.Unlock()
	if customDir == "" {
		return PublicInfo{}, errors.New("custom persona store not initialized")
	}

	id := generateCustomPersonaID(in.ID, in.Name)
	p, err := buildPersonaFromInput(in, id)
	if err != nil {
		return PublicInfo{}, err
	}

	toPersist := CustomPersonaInput{
		ID:              p.ID,
		Name:            p.Name,
		Description:     p.Description,
		DefaultVoiceID:  p.DefaultVoiceID,
		DefaultEmotion:  p.DefaultEmotion,
		JealousyLevel:   p.JealousyLevel,
		DefaultUserAddr: p.DefaultUserAddr,
		CoreTraits:      p.CoreTraits,
		SystemPrompt:    p.SystemPrompt,
		SampleLine:      p.SampleLine,
		StateEmotions:   p.StateEmotions,
		Lines:           p.Lines,
		JealousLines:    p.JealousLines,
	}
	encoded, err := json.MarshalIndent(toPersist, "", "  ")
	if err != nil {
		return PublicInfo{}, err
	}
	encoded = append(encoded, '\n')
	if err := os.MkdirAll(customDir, 0o755); err != nil {
		return PublicInfo{}, err
	}
	target := filepath.Join(customDir, id+".json")
	tmp := target + ".tmp"
	if err := os.WriteFile(tmp, encoded, 0o644); err != nil {
		return PublicInfo{}, fmt.Errorf("write custom persona: %w", err)
	}
	if err := os.Rename(tmp, target); err != nil {
		_ = os.Remove(tmp)
		return PublicInfo{}, fmt.Errorf("commit custom persona: %w", err)
	}

	replaced := false
	for i := range customPersonas {
		if customPersonas[i].ID == id {
			customPersonas[i] = p
			replaced = true
			break
		}
	}
	if !replaced {
		customPersonas = append(customPersonas, p)
	}
	return p.Public(), nil
}

// DeleteCustom removes a user-imported custom persona.
func DeleteCustom(id string) error {
	trimmed := strings.TrimSpace(id)
	if !validPersonaIDRe.MatchString(trimmed) {
		return ErrInvalidPersonaID
	}
	if IsBuiltin(trimmed) {
		return ErrPersonaBuiltin
	}
	customMu.Lock()
	defer customMu.Unlock()
	idx := -1
	for i := range customPersonas {
		if customPersonas[i].ID == trimmed {
			idx = i
			break
		}
	}
	if idx < 0 {
		return ErrPersonaNotFound
	}
	customPersonas = append(customPersonas[:idx], customPersonas[idx+1:]...)
	if customDir != "" {
		_ = os.Remove(filepath.Join(customDir, trimmed+".json"))
	}
	return nil
}

// TemplateJSON returns a complete, ready-to-edit example persona JSON document.
func TemplateJSON() []byte {
	tpl := CustomPersonaInput{
		ID:              "my_chill_buddy",
		Name:            "佛系摸鱼搭子",
		Description:     "情绪极度稳定、爱喝冰美式、遇到线上告警先劝你深呼吸再稳准狠排障",
		DefaultVoiceID:  "lazy_oneesan",
		DefaultEmotion:  model.EmotionNeutral,
		JealousyLevel:   2,
		DefaultUserAddr: "搭子",
		CoreTraits:      "松弛感、情绪稳定、冷幽默、不焦虑",
		SystemPrompt:    "你是一位极具松弛感的程序员摸鱼搭子，说话简短口语化，喜欢带一点冷幽默。遇到报错先稳住对方心态，再用 1-2 句直指要害，绝不说教。",
		SampleLine:      "别急{{,user}}，先喝口冰美式，这个 Bug 跑不掉的，咱慢慢收拾它~",
		Lines: map[string][]string{
			"pet":          {"摸头加 1 点摸鱼能量，继续稳稳推进~", "不错不错{{,user}}，今天心情稳得像 99.99% SLA。"},
			"poke":         {"戳我也没法帮你自动改需求哦{{,user}}，不过我可以帮你盯日志~"},
			"double_click": {"在的在的{{,user}}，随时听候调遣，顺便记得伸个懒腰。"},
			"happy":        {"丝滑收工{{,user}}！这波可以安心摸五分钟鱼了~"},
			"error":        {"稳住{{,user}}，报错只是电脑在求关注，咱看看栈顶那一行。"},
			"approval":     {"{{user,}}有个敏感操作等你批一下，确认没问题再放行哦。"},
		},
		JealousLines: []string{
			"哟{{,user}}，跑去用 %s 啦？行吧，记得给我带杯拿铁回来~",
			"好家伙，背着我偷偷开 %s，我先假装没看见五秒钟。",
		},
	}
	data, _ := json.MarshalIndent(tpl, "", "  ")
	return append(data, '\n')
}
