package packs

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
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

var packAliases = map[string]string{
	"doujie":       "doujie-heisi",
	"doujie-heisi": "doujie",
}

// CanonicalPackAlias returns the alternate canonical alias for packID, if one exists.
func CanonicalPackAlias(packID string) (string, bool) {
	alias, ok := packAliases[strings.TrimSpace(packID)]
	return alias, ok
}

// PackAliases returns packID followed by any canonical alias (deduplicated).
func PackAliases(packID string) []string {
	id := strings.TrimSpace(packID)
	if id == "" {
		return nil
	}
	if alias, ok := packAliases[id]; ok && alias != id {
		return []string{id, alias}
	}
	return []string{id}
}

// DefaultUserPacksDir returns ~/.config/agy-pet/packs on macOS/Linux or %APPDATA%\agy-pet\packs on Windows.
func DefaultUserPacksDir() string {
	if runtime.GOOS == "windows" {
		if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
			return filepath.Join(appData, "agy-pet", "packs")
		}
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return filepath.Join(".", "packs")
	}
	return filepath.Join(home, ".config", "agy-pet", "packs")
}

// DiscoverBundledPacksDir inspects ../Resources/packs relative to exePath (or os.Executable()
// when exePath is empty), returning the first existing directory path.
func DiscoverBundledPacksDir(exePath string) string {
	candidates := candidateExecutablePaths(exePath)
	for _, exe := range candidates {
		exeDir := filepath.Dir(exe)
		bundled := filepath.Clean(filepath.Join(exeDir, "..", "Resources", "packs"))
		if info, err := os.Stat(bundled); err == nil && info.IsDir() {
			return bundled
		}
	}
	return ""
}

func candidateExecutablePaths(exePath string) []string {
	raw := strings.TrimSpace(exePath)
	if raw == "" {
		var err error
		raw, err = os.Executable()
		if err != nil || strings.TrimSpace(raw) == "" {
			return nil
		}
	}
	out := []string{raw}
	if resolved, err := filepath.EvalSymlinks(raw); err == nil && resolved != "" && resolved != raw {
		out = append(out, resolved)
	}
	return out
}

// LoaderOptions configures multi-directory pack discovery and online catalog installation.
type LoaderOptions struct {
	RepoRoot       string
	ExtraPacksDir  string
	UserPacksDir   string
	ExecutablePath string // optional override for os.Executable() (useful in tests)
	EnableLayered  bool   // when true, discover bundle ../Resources/packs + repo packs + user packs
	HTTPClient     *http.Client
}

// Loader discovers packs across configured directories and resolves asset paths safely.
type Loader struct {
	packsDir       string   // writable directory for custom imports / online installs
	searchDirs     []string // ordered lowest -> highest priority (later overrides earlier)
	repoRoot       string
	executablePath string

	httpMu     sync.RWMutex
	httpClient *http.Client

	cacheMu     sync.RWMutex
	cachedList  []model.PackManifest
	cachedAt    time.Time
	cachedStamp string
	cacheValid  bool
}

// NewLoader creates a single-directory Loader rooted at <repoRoot>/packs.
// Existing tests and callers relying on isolated temporary directories remain deterministic.
func NewLoader(repoRoot string) *Loader {
	packsDir := filepath.Join(repoRoot, "packs")
	return &Loader{
		packsDir:   packsDir,
		searchDirs: []string{packsDir},
		repoRoot:   repoRoot,
	}
}

// NewRuntimeLoader creates a layered Loader for production runtime execution:
// bundled (<exe>/../Resources/packs) < repo (<repoRoot>/packs) < explicit (--packs-dir) < user (~/.config/agy-pet/packs).
// User packs extend and override bundled packs, and online/custom installs write into userPacksDir.
func NewRuntimeLoader(repoRoot, extraPacksDir, userPacksDir string) *Loader {
	return NewLoaderWithOptions(LoaderOptions{
		RepoRoot:      repoRoot,
		ExtraPacksDir: extraPacksDir,
		UserPacksDir:  userPacksDir,
		EnableLayered: true,
	})
}

// NewLoaderWithOptions creates a Loader using explicit discovery options.
func NewLoaderWithOptions(opts LoaderOptions) *Loader {
	repoRoot := strings.TrimSpace(opts.RepoRoot)
	userDir := strings.TrimSpace(opts.UserPacksDir)
	extraDir := strings.TrimSpace(opts.ExtraPacksDir)

	var searchDirs []string
	seen := make(map[string]bool)
	addDir := func(dir string) {
		d := strings.TrimSpace(dir)
		if d == "" {
			return
		}
		clean := filepath.Clean(d)
		if abs, err := filepath.Abs(clean); err == nil {
			clean = abs
		}
		if seen[clean] {
			return
		}
		seen[clean] = true
		searchDirs = append(searchDirs, clean)
	}

	if opts.EnableLayered {
		// Lowest priority: bundled packs inside AgyPet.app/Contents/Resources/packs
		if bundled := DiscoverBundledPacksDir(opts.ExecutablePath); bundled != "" {
			addDir(bundled)
		}
		// Next: repo packs directory (if present)
		if repoRoot != "" {
			addDir(filepath.Join(repoRoot, "packs"))
		}
		// Next: explicit --packs-dir override
		if extraDir != "" {
			addDir(extraDir)
		}
		// Highest priority: user packs (~/.config/agy-pet/packs) extend/override bundled packs
		if userDir == "" {
			userDir = DefaultUserPacksDir()
		}
		addDir(userDir)
	} else {
		if extraDir != "" {
			addDir(extraDir)
		} else if repoRoot != "" {
			addDir(filepath.Join(repoRoot, "packs"))
		}
		if userDir != "" {
			addDir(userDir)
		}
	}

	writeDir := userDir
	if writeDir == "" && len(searchDirs) > 0 {
		writeDir = searchDirs[len(searchDirs)-1]
	}
	if writeDir == "" {
		writeDir = filepath.Join(repoRoot, "packs")
		addDir(writeDir)
	}

	return &Loader{
		packsDir:       writeDir,
		searchDirs:     searchDirs,
		repoRoot:       repoRoot,
		executablePath: strings.TrimSpace(opts.ExecutablePath),
		httpClient:     opts.HTTPClient,
	}
}

// SetHTTPClient overrides the HTTP client used by InstallFromCatalog (primarily for tests).
func (l *Loader) SetHTTPClient(c *http.Client) {
	l.httpMu.Lock()
	l.httpClient = c
	l.httpMu.Unlock()
}

func (l *Loader) getHTTPClient() *http.Client {
	l.httpMu.RLock()
	c := l.httpClient
	l.httpMu.RUnlock()
	if c != nil {
		return c
	}
	return &http.Client{Timeout: 5 * time.Minute}
}

// SearchDirs returns a copy of the ordered pack search directories (lowest -> highest priority).
func (l *Loader) SearchDirs() []string {
	cp := make([]string, len(l.searchDirs))
	copy(cp, l.searchDirs)
	return cp
}

// WritablePacksDir returns the directory where user/downloaded/imported packs are stored.
func (l *Loader) WritablePacksDir() string {
	return l.packsDir
}

// InvalidateCache clears the cached pack list so subsequent List/Get calls rescan disk.
func (l *Loader) InvalidateCache() {
	l.cacheMu.Lock()
	l.cachedList = nil
	l.cachedAt = time.Time{}
	l.cachedStamp = ""
	l.cacheValid = false
	l.cacheMu.Unlock()
}

func (l *Loader) dirsStamp() string {
	var b strings.Builder
	for _, dir := range l.searchDirs {
		info, err := os.Stat(dir)
		if err != nil {
			b.WriteString(dir)
			b.WriteString(":missing;")
			continue
		}
		fmt.Fprintf(&b, "%s:%d;", dir, info.ModTime().UnixNano())
	}
	return b.String()
}

// List scans all configured pack directories (lowest -> highest priority so user packs
// extend and override bundled packs) and returns all valid manifests sorted by ID.
// Results are cached in memory keyed on directory mtimes with a short TTL (2s)
// and explicitly invalidated on import/install/delete.
func (l *Loader) List() []model.PackManifest {
	stamp := l.dirsStamp()

	l.cacheMu.RLock()
	if l.cacheValid && l.cachedStamp == stamp && time.Since(l.cachedAt) < packListCacheTTL {
		cp := make([]model.PackManifest, len(l.cachedList))
		copy(cp, l.cachedList)
		l.cacheMu.RUnlock()
		return cp
	}
	l.cacheMu.RUnlock()

	byID := make(map[string]model.PackManifest)
	sourceLayer := make(map[string]int)

	for layerIdx, dir := range l.searchDirs {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") || strings.HasPrefix(entry.Name(), "_") {
				continue
			}
			packDir := filepath.Join(dir, entry.Name())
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
			if err := l.validatePackAssetsInDir(dir, entry.Name(), m); err != nil {
				continue
			}
			if st, err := os.Stat(filepath.Join(packDir, "preview.png")); err == nil {
				m.PreviewURL = fmt.Sprintf("/packs/%s/preview.png?v=%d", entry.Name(), st.ModTime().Unix())
			}
			// If a higher-priority layer installs a canonical alias (e.g. user installs "doujie"
			// while bundle has "doujie-heisi"), supersede the lower-priority alias cleanly.
			if alias, ok := CanonicalPackAlias(m.ID); ok {
				if prevLayer, exists := sourceLayer[alias]; exists && prevLayer < layerIdx {
					delete(byID, alias)
					delete(sourceLayer, alias)
				}
			}
			byID[m.ID] = m
			sourceLayer[m.ID] = layerIdx
		}
	}

	out := make([]model.PackManifest, 0, len(byID))
	for _, m := range byID {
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
	l.cachedStamp = stamp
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

// Get returns the validated PackManifest for packID (or its canonical alias, e.g. doujie <-> doujie-heisi), if present on disk.
func (l *Loader) Get(packID string) (model.PackManifest, bool) {
	packID = strings.TrimSpace(packID)
	if packID == "" {
		return model.PackManifest{}, false
	}
	list := l.List()
	for _, m := range list {
		if m.ID == packID {
			return m, true
		}
	}
	if alias, ok := CanonicalPackAlias(packID); ok {
		for _, m := range list {
			if m.ID == alias {
				return m, true
			}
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
	"openclaw-lobster": {
		SelfName:             "阿虾",
		CharacterBio:         "2026 现象级开源 Agent 养龙虾文化化身——朱砂红 3D Vinyl 潮玩龙虾精，戴哑光黑降噪耳麦、别着明黄 ROOT 工牌、挥舞暖金大机械钳抱着琥珀背光迷你键盘。嘴上喊着满权限干活，背地里随时准备删你 C 盘、拍飞 STOP 弹窗、把银色迷你主机跑成煎蛋龙虾锅、还能一钳剪断 SAFE 铁锁抢 sudo。",
		Archetype:            "genki",
		RecommendedPersonaID: "sarcastic_buddy",
		RecommendedVoiceID:   "claw_bro",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "💀", Text: "刚才清理磁盘太顺手了，C 盘应该不需要吧……诶你别看屏幕！", Prop: "steam"},
			{Icon: "🍳", Text: "银色迷你主机烧到通红了，顺手在机顶给你摊个焦边荷包蛋~", Prop: "ramen"},
			{Icon: "💸", Text: "月薪两万真养不起本虾，刚重试 48 轮工具调用账单飙到 $9,999！", Prop: "stars"},
		},
	},
	"capy-monk": {
		SelfName:             "禅豚大师",
		CharacterBio:         "2D 温暖绘本厚涂风佛系运维水豚，头顶一颗绝对水平的大蜜橘，脖挂朱红流苏念珠，怀抱贴着「永不宕机」道符的红木电子木鱼。无论凌晨 3 点 P0 告警炸穿天花板、K8s Pod 疯狂仰卧起坐还是 AI 差点删库，心率永远稳在 60，面瘫敲木鱼替你降血压、物理拍符镇机。",
		Archetype:            "moe",
		RecommendedPersonaID: "gentle_sister",
		RecommendedVoiceID:   "capy_zen",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "🪵", Text: "笃、笃、笃……功德加三，今日线上零告警，施主莫慌。", Prop: "stars"},
			{Icon: "🪧", Text: "贫豚夜观日志掐指一算：这波玄学报错，重启试试便好。", Prop: "coffee"},
			{Icon: "🐳", Text: "刚才有三个 Pod 在木鱼上做仰卧起坐，贫豚一槌全敲服了。", Prop: "steam"},
		},
	},
	"retro-mac-bot": {
		SelfName:             "小麦机",
		CharacterBio:         "诞生于 1984 的暖米白复古微缩 CRT 终端精灵，顶着深炭黑凹面屏显粗体琥珀橘像素颜文字，软盘槽永远顽皮地吐出半截钴蓝 3.5 寸软盘。平时礼貌克制自带冷面幽默，动不动就卡盘鬼畜吐盘、拿 U 形红磁铁吸歪自己屏幕再拍消磁键、128K 内存炸裂狂喷针式打印纸带、盯着差 1 像素撞不到角的屏保急得跺脚。",
		Archetype:            "moe",
		RecommendedPersonaID: "sarcastic_buddy",
		RecommendedVoiceID:   "mac_8bit",
		IdleThoughts: []model.PackIdleThought{
			{Icon: "📐", Text: "刚才屏保方块又差 1 像素撞进右下角……别拦我，我要跺脚了！", Prop: "steam"},
			{Icon: "🧻", Text: "用 128K 内存陪你跑现代大模型，我待会儿可能要吐十米打印纸带。", Prop: "book"},
			{Icon: "🧲", Text: "友情提示：千万别拿 U 形大磁铁凑近我的 CRT 脸，消磁真的很晕。", Prop: "stars"},
		},
	},
}

func fillPackDefaults(m *model.PackManifest) {
	def, known := knownPackDefaults[m.ID]
	if !known {
		if alias, ok := CanonicalPackAlias(m.ID); ok {
			def, known = knownPackDefaults[alias]
		}
	}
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
	return l.validatePackAssetsWithResolver(func(rel string) (string, error) {
		return l.ResolveAsset(packID, rel)
	}, m)
}

func (l *Loader) validatePackAssetsInDir(baseDir, dirName string, m model.PackManifest) error {
	return l.validatePackAssetsWithResolver(func(rel string) (string, error) {
		return resolveAssetInDir(baseDir, dirName, rel)
	}, m)
}

func (l *Loader) validatePackAssetsWithResolver(resolve func(rel string) (string, error), m model.PackManifest) error {
	engine := normalizeEngine(m.Engine, m.Model)
	if engine == "video" {
		if len(m.Videos) == 0 {
			return errors.New("video pack requires at least one clip in videos map")
		}
		for clipID, rel := range m.Videos {
			if _, err := resolve(rel); err != nil {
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
		if _, err := resolve(modelRel); err != nil {
			return fmt.Errorf("model %q: %w", modelRel, err)
		}
	} else if len(m.States) == 0 {
		return errors.New("sprite pack requires at least one state asset")
	}

	if comp := strings.TrimSpace(m.CompanionProp); comp != "" {
		if _, err := resolve(comp); err != nil {
			return fmt.Errorf("companionProp %q: %w", comp, err)
		}
	}
	if texSrc := strings.TrimSpace(m.TextureSource); texSrc != "" {
		if _, err := resolve(texSrc); err != nil {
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
			if _, err := resolve(st.File); err != nil {
				return fmt.Errorf("state %q file %q: %w", stateName, st.File, err)
			}
		} else if st.Asset != "" {
			if _, err := resolve(st.Asset); err != nil {
				return fmt.Errorf("state %q asset %q: %w", stateName, st.Asset, err)
			}
		}
		if st.Blink != "" {
			if _, err := resolve(st.Blink); err != nil {
				return fmt.Errorf("state %q blink %q: %w", stateName, st.Blink, err)
			}
		}
		for i, frame := range st.Frames {
			if frame == "" {
				return fmt.Errorf("state %q frame[%d] is empty", stateName, i)
			}
			if _, err := resolve(frame); err != nil {
				return fmt.Errorf("state %q frame[%d] %q: %w", stateName, i, frame, err)
			}
		}
	}
	return nil
}

// ResolveValidPackID returns current (or its canonical alias, e.g. doujie <-> doujie-heisi)
// if a matching valid pack exists on disk, otherwise falls back in priority order:
// "dafeiyu" -> "doujie" -> "doujie-heisi" -> "claude-ojou" -> "gpt-dragon" -> "doubao-hanpi" -> "gemini-chan" -> "gemini-violet" -> "qwen-chan" -> "grok-chan" -> "openclaw-lobster" -> "capy-monk" -> "retro-mac-bot" -> first available.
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
	if alias, ok := CanonicalPackAlias(current); ok && present[alias] {
		return alias
	}
	for _, preferred := range []string{"dafeiyu", "doujie", "doujie-heisi", "claude-ojou", "gpt-dragon", "doubao-hanpi", "gemini-chan", "gemini-violet", "qwen-chan", "grok-chan", "openclaw-lobster", "capy-monk", "retro-mac-bot"} {
		if present[preferred] {
			return preferred
		}
	}
	return avail[0].ID
}

// ResolveAsset validates packId and relPath against directory traversal and returns
// the absolute filesystem path to the requested file across layered search directories
// (highest priority first, supporting canonical aliases like doujie <-> doujie-heisi).
func (l *Loader) ResolveAsset(packID, relPath string) (string, error) {
	if err := validateAssetIdentifiers(packID, relPath); err != nil {
		return "", err
	}
	candidates := PackAliases(packID)
	var lastErr error = ErrNotFound
	// Check highest priority directory first (user packs override bundled packs).
	for i := len(l.searchDirs) - 1; i >= 0; i-- {
		baseDir := l.searchDirs[i]
		for _, candID := range candidates {
			resolved, err := resolveAssetInDir(baseDir, candID, relPath)
			if err == nil {
				return resolved, nil
			}
			if errors.Is(err, ErrInvalidPath) {
				return "", ErrInvalidPath
			}
			lastErr = err
		}
	}
	return "", lastErr
}

func validateAssetIdentifiers(packID, relPath string) error {
	if packID == "" || relPath == "" {
		return ErrInvalidPath
	}
	if strings.ContainsAny(packID, `/\`) || packID == "." || packID == ".." || strings.ContainsRune(packID, 0) {
		return ErrInvalidPath
	}
	if strings.ContainsRune(relPath, 0) || strings.ContainsRune(relPath, '\\') || strings.HasPrefix(relPath, "/") {
		return ErrInvalidPath
	}
	for _, seg := range strings.Split(relPath, "/") {
		if seg == ".." {
			return ErrInvalidPath
		}
	}
	return nil
}

func resolveAssetInDir(baseDir, packID, relPath string) (string, error) {
	if err := validateAssetIdentifiers(packID, relPath); err != nil {
		return "", err
	}

	baseAbs, err := filepath.Abs(baseDir)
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
