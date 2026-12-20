package packs

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

const packListCacheTTL = 2 * time.Second

var (
	ErrInvalidPath = errors.New("invalid pack asset path")
	ErrNotFound    = errors.New("pack asset not found")
)

// Loader discovers packs under <repoRoot>/packs and resolves asset paths safely.
type Loader struct {
	packsDir string

	cacheMu     sync.RWMutex
	cachedList  []model.PackManifest
	cachedAt    time.Time
	cachedMtime time.Time
	cacheValid  bool
}

// NewLoader creates a Loader rooted at <repoRoot>/packs.
func NewLoader(repoRoot string) *Loader {
	return &Loader{
		packsDir: filepath.Join(repoRoot, "packs"),
	}
}

// InvalidateCache clears the cached pack list so subsequent List/Get calls rescan disk.
func (l *Loader) InvalidateCache() {
	l.cacheMu.Lock()
	l.cachedList = nil
	l.cachedAt = time.Time{}
	l.cachedMtime = time.Time{}
	l.cacheValid = false
	l.cacheMu.Unlock()
}

// List scans <packsDir>/*/pack.json and returns all valid manifests sorted by ID.
// Results are cached in memory keyed on <packsDir> mtime with a short TTL (2s)
// and explicitly invalidated on Import3D.
func (l *Loader) List() []model.PackManifest {
	dirInfo, statErr := os.Stat(l.packsDir)
	if statErr != nil {
		return []model.PackManifest{}
	}
	dirMtime := dirInfo.ModTime()

	l.cacheMu.RLock()
	if l.cacheValid && l.cachedMtime.Equal(dirMtime) && time.Since(l.cachedAt) < packListCacheTTL {
		cp := make([]model.PackManifest, len(l.cachedList))
		copy(cp, l.cachedList)
		l.cacheMu.RUnlock()
		return cp
	}
	l.cacheMu.RUnlock()

	entries, err := os.ReadDir(l.packsDir)
	if err != nil {
		return []model.PackManifest{}
	}
	out := make([]model.PackManifest, 0, len(entries))
	for _, entry := range entries {
		if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") || strings.HasPrefix(entry.Name(), "_") {
			continue
		}
		packDir := filepath.Join(l.packsDir, entry.Name())
		manifestPath := filepath.Join(packDir, "pack.json")
		raw, err := os.ReadFile(manifestPath)
		if err != nil {
			continue
		}
		var m model.PackManifest
		if err := json.Unmarshal(raw, &m); err != nil {
			continue
		}
		if m.ID == "" {
			m.ID = entry.Name()
		}
		m.Model = strings.TrimSpace(m.Model)
		m.ModelURL = strings.TrimSpace(m.ModelURL)
		m.TextureSource = strings.TrimSpace(m.TextureSource)
		m.CompanionProp = strings.TrimSpace(m.CompanionProp)
		if m.ModelURL == "" && m.Model != "" {
			m.ModelURL = m.Model
		}
		if m.Model == "" && m.ModelURL != "" {
			m.Model = m.ModelURL
		}
		m.Engine = normalizeEngine(m.Engine, m.Model)
		if m.Customization != nil && m.Customization.Accessories == nil {
			m.Customization.Accessories = []string{}
		}
		if m.States == nil {
			m.States = map[string]model.PackStateAsset{}
		}
		fillPackDefaults(&m)
		if err := l.ValidatePackAssets(entry.Name(), m); err != nil {
			continue
		}
		if st, err := os.Stat(filepath.Join(packDir, "preview.png")); err == nil {
			m.PreviewURL = fmt.Sprintf("/packs/%s/preview.png?v=%d", entry.Name(), st.ModTime().Unix())
		}
		out = append(out, m)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].ID < out[j].ID
	})

	cp := make([]model.PackManifest, len(out))
	copy(cp, out)
	l.cacheMu.Lock()
	l.cachedList = cp
	l.cachedAt = time.Now()
	l.cachedMtime = dirMtime
	l.cacheValid = true
	l.cacheMu.Unlock()

	return out
}

func normalizeEngine(engine, modelRel string) string {
	e := strings.ToLower(strings.TrimSpace(engine))
	switch e {
	case "video", "vrm", "live2d", "sprite":
		return e
	case "glb", "fbx", "3d":
		return "vrm"
	}
	lowerModel := strings.ToLower(strings.TrimSpace(modelRel))
	switch {
	case strings.HasSuffix(lowerModel, ".vrm"), strings.HasSuffix(lowerModel, ".glb"), strings.HasSuffix(lowerModel, ".fbx"):
		return "vrm"
	case strings.HasSuffix(lowerModel, ".model3.json"), strings.HasSuffix(lowerModel, ".model.json"):
		return "live2d"
	default:
		return "sprite"
	}
}

// Get returns the validated PackManifest for packID, if present on disk.
func (l *Loader) Get(packID string) (model.PackManifest, bool) {
	packID = strings.TrimSpace(packID)
	if packID == "" {
		return model.PackManifest{}, false
	}
	for _, m := range l.List() {
		if m.ID == packID {
			return m, true
		}
	}
	return model.PackManifest{}, false
}

type packIdentityDefault struct {
	SelfName             string
	CharacterBio         string
	Archetype            string
	RecommendedPersonaID string
	RecommendedVoiceID   string
	IdleThoughts         []model.PackIdleThought
}

var knownPackDefaults = map[string]packIdentityDefault{
	"dafeiyu": {
		SelfName:             "大肥鱼",
		CharacterBio:         "抱着巨无霸满锅电饭煲的软萌糯米团子大肥鱼，最爱干饭也超认真陪写代码，自带热乎乎饭香治愈力。",
		Archetype:            "moe",
		RecommendedPersonaID: "genki_helper",
		RecommendedVoiceID:   "mochi_moe",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "🍚", Text: "电饭煲又冒热气啦，一会儿一起干饭~", Prop: "steam"},
			{Icon: "🍜", Text: "写完这段要不要加个荷包蛋犒劳自己？", Prop: "ramen"},
			{Icon: "🧋", Text: "怀里的米饭还暖暖的，你也要记得喝水呀", Prop: "boba"},
		},
	},
	"gemini-chan": {
		SelfName:             "Gemini 娘",
		CharacterBio:         "紫发猫耳、粉金异瞳的二次元星光猫娘，傲娇又护短，耳朵和尾巴总是偷偷暴露真实心情。",
		Archetype:            "moe",
		RecommendedPersonaID: "tsundere_cat",
		RecommendedVoiceID:   "neko_sweet",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "✨", Text: "才不是在等你摸头呢，只是在数星星……", Prop: "stars"},
			{Icon: "🎵", Text: "耳朵抖了？那一定是空调风吹的喵。", Prop: "music"},
			{Icon: "💤", Text: "再发呆的话，我就蜷在桌角打盹了哦。", Prop: "zzz"},
		},
	},
	"doubao-hanpi": {
		SelfName:             "憨批豆包",
		CharacterBio:         "偏分深棕短发、肉嘟嘟胖脸蛋、围着厚红围巾穿藏青卫衣的傻憨憨豆包。眼神清澈又愚蠢，嘴角常年挂着晶莹口水丝，单核大脑经常转到一半就宕机发呆，却总是笨拙又黏人地蹲在桌角陪你。",
		Archetype:            "moe",
		RecommendedPersonaID: "silly_goof",
		RecommendedVoiceID:   "hanpi_doubao",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "🤤", Text: "俺刚才想说啥来着……全忘光啦哦嚯嚯~", Prop: "boba"},
			{Icon: "🧣", Text: "动感光波——哔哔哔~ 诶不对，红围巾捂得俺好困哦…", Prop: "zzz"},
			{Icon: "🍜", Text: "嘴角不是口水，是俺在想香喷喷的大肉包嘿嘿~", Prop: "ramen"},
		},
	},
	"claude-ojou": {
		SelfName:             "Claude 大小姐",
		CharacterBio:         "怀抱金向日葵精装典籍、举止优雅略带小骄傲的维多利亚大小姐，讲究代码洁癖与逻辑美感，嘴硬挑剔但其实比谁都在意你。",
		Archetype:            "ojou",
		RecommendedPersonaID: "tsundere_cat",
		RecommendedVoiceID:   "ojou_tsun",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "☕", Text: "红茶配优雅的重构，这才是体面的下午。", Prop: "coffee"},
			{Icon: "📖", Text: "刚才那段函数命名……算了，勉强过关吧。", Prop: "book"},
			{Icon: "✨", Text: "别误会，我只是路过顺便看一眼进度。", Prop: "stars"},
		},
	},
	"doujie-heisi": {
		SelfName:             "美女豆姐",
		CharacterBio:         "慵懒从容、气场温柔的成熟御姐，语调慢条斯理却总能在最慌的时候把节奏稳住。",
		Archetype:            "ojou",
		RecommendedPersonaID: "gentle_sister",
		RecommendedVoiceID:   "lazy_oneesan",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "☕", Text: "别紧绷着肩膀啦，喝口热茶喘口气。", Prop: "coffee"},
			{Icon: "🎵", Text: "放点轻音乐，按自己的步调慢慢写就好。", Prop: "music"},
			{Icon: "💤", Text: "累了就靠一会儿，剩下的我替你盯着。", Prop: "zzz"},
		},
	},
	"gpt-dragon": {
		SelfName:             "GPT 大小姐",
		CharacterBio:         "外冷内热、气场清冽的白龙女王 GPT 大小姐（G 姐），平时寡言克制、直指核心，被夸奖或近距离互动时会悄悄耳尖泛红。",
		Archetype:            "ojou",
		RecommendedPersonaID: "kuudere_senpai",
		RecommendedVoiceID:   "cool_queen",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "📖", Text: "……在复盘刚才的调用链，别打岔。", Prop: "book"},
			{Icon: "✨", Text: "状态还算稳定。需要帮忙就直接开口。", Prop: "stars"},
			{Icon: "☕", Text: "黑咖啡放凉了。……我也给你留了一杯。", Prop: "coffee"},
		},
	},
	"qwen-chan": {
		SelfName:             "千问娘",
		CharacterBio:         "蓝紫麻花辫青花白裙国风少女，披金纹深蓝广袖披风、执青白折扇的开源国风才女，博学通透又护短。",
		Archetype:            "moe",
		RecommendedPersonaID: "genki_helper",
		RecommendedVoiceID:   "genki_girl",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "🪭", Text: "青花折扇轻摇，今日开源吉象，写代码必能一遍过~", Prop: "stars"},
			{Icon: "✨", Text: "有难懂的架构文档尽管丢给千问娘，本才女摇扇三秒为你划重点！", Prop: "stars"},
			{Icon: "🍵", Text: "伏案太久伤神，先饮一盏清茶再战下一段逻辑吧~", Prop: "coffee"},
		},
	},
	"gemini-violet": {
		SelfName:             "Gemini 娘",
		CharacterBio:         "紫罗兰波浪长发配星芒贝雷帽、暗紫花瓣披肩与紫白渐变星坠纱裙，白丝配紫色双带玛丽珍，星光满格的全身 Gemini 娘。",
		Archetype:            "moe",
		RecommendedPersonaID: "tsundere_cat",
		RecommendedVoiceID:   "neko_sweet",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "🔮", Text: "百万上下文星光充能 100%！今天也要一起冲出全绿测试鸭✨", Prop: "stars"},
			{Icon: "🌟", Text: "刚刚扶正了星芒贝雷帽，Gemini 娘的灵感信号瞬间满格啦！", Prop: "stars"},
			{Icon: "🧋", Text: "写完这个 PR 奖励自己一杯紫薯芋泥波波奶茶好不好~", Prop: "boba"},
		},
	},
	"grok-chan": {
		SelfName:             "Grok 娘",
		CharacterBio:         "金色高马尾精灵耳配黑金哥特礼裙、小恶魔蝠翼、极细网眼黑网袜与金属扣哥特厚底短靴，毒舌又撩人的暗夜搭子。",
		Archetype:            "ojou",
		RecommendedPersonaID: "sarcastic_buddy",
		RecommendedVoiceID:   "lazy_oneesan",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "🦇", Text: "实话实说，你刚才那段 if-else 嵌套看得本魅魔翅膀都皱起来了😈", Prop: "stars"},
			{Icon: "🥾", Text: "别只盯着终端发呆呀，偶尔也欣赏下极细网袜配金属扣哥特厚底短靴嘛~", Prop: "stars"},
			{Icon: "☕", Text: "深夜加班还敢不喝咖啡？行吧，报错栈甩过来，本搭子替你兜底。", Prop: "coffee"},
		},
	},
}

func fillPackDefaults(m *model.PackManifest) {
	def, known := knownPackDefaults[m.ID]
	if m.SelfName == "" {
		if known && def.SelfName != "" {
			m.SelfName = def.SelfName
		} else if m.Name != "" {
			// Strip optional " · subtitle" suffix for concise badge/prompt naming.
			if base, _, ok := strings.Cut(m.Name, "·"); ok && strings.TrimSpace(base) != "" {
				m.SelfName = strings.TrimSpace(base)
			} else {
				m.SelfName = strings.TrimSpace(m.Name)
			}
		} else {
			m.SelfName = m.ID
		}
	}
	if m.Archetype == "" {
		if known && def.Archetype != "" {
			m.Archetype = def.Archetype
		} else {
			m.Archetype = "moe"
		}
	}
	if m.CharacterBio == "" {
		if known && def.CharacterBio != "" {
			m.CharacterBio = def.CharacterBio
		} else if strings.TrimSpace(m.Tagline) != "" {
			m.CharacterBio = strings.TrimSpace(m.Tagline)
		} else {
			m.CharacterBio = fmt.Sprintf("陪伴在你桌面的专属二次元伙伴「%s」，既能日常互动也能帮你盯着开发任务。", m.SelfName)
		}
	}
	if m.RecommendedPersonaID == "" {
		if known && def.RecommendedPersonaID != "" {
			m.RecommendedPersonaID = def.RecommendedPersonaID
		} else {
			switch m.Archetype {
			case "genki":
				m.RecommendedPersonaID = "sarcastic_buddy"
			case "ojou":
				m.RecommendedPersonaID = "gentle_sister"
			default:
				m.RecommendedPersonaID = "genki_helper"
			}
		}
	}
	if m.RecommendedVoiceID == "" {
		if known && def.RecommendedVoiceID != "" {
			m.RecommendedVoiceID = def.RecommendedVoiceID
		} else {
			switch m.Archetype {
			case "genki":
				m.RecommendedVoiceID = "genki_girl"
			case "ojou":
				m.RecommendedVoiceID = "lazy_oneesan"
			default:
				m.RecommendedVoiceID = "mochi_moe"
			}
		}
	} else {
		m.RecommendedVoiceID = voices.ResolveVoiceID(m.RecommendedVoiceID)
	}
	if m.DefaultScale <= 0 {
		m.DefaultScale = 1.0
	}
	if m.BaseSize.Width <= 0 {
		m.BaseSize.Width = 220
	}
	if m.BaseSize.Height <= 0 {
		m.BaseSize.Height = 220
	}
	if len(m.IdleThoughts) == 0 {
		if known && len(def.IdleThoughts) > 0 {
			m.IdleThoughts = append([]model.PackIdleThought{}, def.IdleThoughts...)
		} else {
			m.IdleThoughts = []model.PackIdleThought{
				{Icon: "✨", Text: "今天也顺顺利利，写完这段休息一下吧~", Prop: "stars"},
				{Icon: "☕", Text: "记得喝口水，活动一下肩膀哦。", Prop: "coffee"},
			}
		}
	}
}

// ValidatePackAssets verifies that a pack's primary model (for vrm/live2d) and any declared
// sprite frame/blink/state assets exist safely inside the pack directory without path traversal.
func (l *Loader) ValidatePackAssets(packID string, m model.PackManifest) error {
	engine := normalizeEngine(m.Engine, m.Model)
	if engine == "video" {
		if len(m.Videos) == 0 {
			return errors.New("video pack requires at least one clip in videos map")
		}
		for clipID, rel := range m.Videos {
			if _, err := l.ResolveAsset(packID, rel); err != nil {
				return fmt.Errorf("video %q (%q): %w", clipID, rel, err)
			}
		}
	} else if engine == "vrm" || engine == "live2d" {
		modelRel := strings.TrimSpace(m.Model)
		if modelRel == "" {
			modelRel = strings.TrimSpace(m.ModelURL)
		}
		if modelRel == "" {
			return fmt.Errorf("engine %q requires a non-empty model path", engine)
		}
		if engine == "vrm" {
			lowerModel := strings.ToLower(modelRel)
			if !strings.HasSuffix(lowerModel, ".vrm") && !strings.HasSuffix(lowerModel, ".glb") && !strings.HasSuffix(lowerModel, ".fbx") {
				return fmt.Errorf("model %q: unsupported 3D extension (expected .vrm, .glb, or .fbx)", modelRel)
			}
		}
		if _, err := l.ResolveAsset(packID, modelRel); err != nil {
			return fmt.Errorf("model %q: %w", modelRel, err)
		}
	} else if len(m.States) == 0 {
		return errors.New("sprite pack requires at least one state asset")
	}

	if comp := strings.TrimSpace(m.CompanionProp); comp != "" {
		if _, err := l.ResolveAsset(packID, comp); err != nil {
			return fmt.Errorf("companionProp %q: %w", comp, err)
		}
	}
	if texSrc := strings.TrimSpace(m.TextureSource); texSrc != "" {
		if _, err := l.ResolveAsset(packID, texSrc); err != nil {
			return fmt.Errorf("textureSource %q: %w", texSrc, err)
		}
	}

	for animKey, clips := range m.Animations {
		for i, clipPath := range clips {
			if strings.Contains(clipPath, "..") || strings.ContainsRune(clipPath, '\\') || strings.ContainsRune(clipPath, 0) {
				return fmt.Errorf("animation %q[%d] invalid path %q: %w", animKey, i, clipPath, ErrInvalidPath)
			}
		}
	}

	for stateName, st := range m.States {
		if st.File != "" {
			if _, err := l.ResolveAsset(packID, st.File); err != nil {
				return fmt.Errorf("state %q file %q: %w", stateName, st.File, err)
			}
		} else if st.Asset != "" {
			if _, err := l.ResolveAsset(packID, st.Asset); err != nil {
				return fmt.Errorf("state %q asset %q: %w", stateName, st.Asset, err)
			}
		}
		if st.Blink != "" {
			if _, err := l.ResolveAsset(packID, st.Blink); err != nil {
				return fmt.Errorf("state %q blink %q: %w", stateName, st.Blink, err)
			}
		}
		for i, frame := range st.Frames {
			if frame == "" {
				return fmt.Errorf("state %q frame[%d] is empty", stateName, i)
			}
			if _, err := l.ResolveAsset(packID, frame); err != nil {
				return fmt.Errorf("state %q frame[%d] %q: %w", stateName, i, frame, err)
			}
		}
	}
	return nil
}

// ResolveValidPackID returns current if a valid pack with that ID exists on disk,
// otherwise falls back in priority order: "dafeiyu" -> "doujie-heisi" -> "claude-ojou" -> "gpt-dragon" -> "doubao-hanpi" -> "gemini-chan" -> "gemini-violet" -> "qwen-chan" -> "grok-chan" -> first available.
func (l *Loader) ResolveValidPackID(current string) string {
	avail := l.List()
	if len(avail) == 0 {
		return current
	}
	present := make(map[string]bool, len(avail))
	for _, p := range avail {
		if p.ID == current {
			return current
		}
		present[p.ID] = true
	}
	for _, preferred := range []string{"dafeiyu", "doujie-heisi", "claude-ojou", "gpt-dragon", "doubao-hanpi", "gemini-chan", "gemini-violet", "qwen-chan", "grok-chan"} {
		if present[preferred] {
			return preferred
		}
	}
	return avail[0].ID
}

// ResolveAsset validates packId and relPath against directory traversal and returns
// the absolute filesystem path to the requested file.
func (l *Loader) ResolveAsset(packID, relPath string) (string, error) {
	if packID == "" || relPath == "" {
		return "", ErrInvalidPath
	}
	if strings.ContainsAny(packID, `/\`) || packID == "." || packID == ".." || strings.ContainsRune(packID, 0) {
		return "", ErrInvalidPath
	}
	if strings.ContainsRune(relPath, 0) || strings.ContainsRune(relPath, '\\') || strings.HasPrefix(relPath, "/") {
		return "", ErrInvalidPath
	}
	for _, seg := range strings.Split(relPath, "/") {
		if seg == ".." {
			return "", ErrInvalidPath
		}
	}

	baseAbs, err := filepath.Abs(l.packsDir)
	if err != nil {
		return "", ErrInvalidPath
	}
	packRoot := filepath.Join(baseAbs, packID)
	target := filepath.Clean(filepath.Join(packRoot, filepath.FromSlash(relPath)))

	rel, err := filepath.Rel(packRoot, target)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
		return "", ErrInvalidPath
	}

	info, err := os.Stat(target)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return "", ErrNotFound
		}
		return "", err
	}
	if info.IsDir() {
		return "", ErrNotFound
	}

	// Verify symlink resolution also stays inside packRoot.
	realPackRoot, err := filepath.EvalSymlinks(packRoot)
	if err != nil {
		return "", ErrInvalidPath
	}
	realTarget, err := filepath.EvalSymlinks(target)
	if err != nil {
		return "", ErrInvalidPath
	}
	realRel, err := filepath.Rel(realPackRoot, realTarget)
	if err != nil || realRel == ".." || strings.HasPrefix(realRel, ".."+string(os.PathSeparator)) {
		return "", ErrInvalidPath
	}
	return realTarget, nil
}
