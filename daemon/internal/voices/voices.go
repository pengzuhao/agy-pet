package voices

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

var (
	localMu     sync.RWMutex
	localVoices []model.VoicePreset
)

// voiceAliases maps legacy voice IDs to their v2 canonical IDs.
var voiceAliases = map[string]string{
	"healing_loli": "mochi_moe",
}

// BuiltinVoices defines the 6 voice presets in contract v2.
var BuiltinVoices = []model.VoicePreset{
	{
		ID:             "neko_sweet",
		Name:           "软萌猫娘",
		Tagline:        "甜美娇俏猫系尾音，傲娇又软萌",
		Archetype:      "moe",
		Description:    "甜美带一点娇俏猫系尾音，适合 Gemini 娘与傲娇猫系人设",
		DefaultEmotion: model.EmotionTsundere,
		Speed:          1.0,
		SampleText:     "哼，我才不是特意蹲在这儿等你的呢……不过你要是写累了，摸两下耳朵也不是不行喵。",
	},
	{
		ID:             "mochi_moe",
		Name:           "软糯团子音",
		Tagline:        "绵软甜甜的糯米团子声线，超治愈",
		Archetype:      "moe",
		Description:    "软糯轻甜、自带贴贴治愈感，适配大肥鱼等软萌团子角色",
		DefaultEmotion: model.EmotionHappy,
		Speed:          0.96,
		SampleText:     "饭还没凉呢，代码写完这一小段就先歇口气吧，我端着小锅在旁边陪你~",
	},
	{
		ID:             "genki_girl",
		Name:           "元气甜妹",
		Tagline:        "清亮活泼、语速明快，自带吐槽笑点",
		Archetype:      "genki",
		Description:    "清亮有活力、节奏明快带笑意，适配憨批豆包与元气/吐槽搭子",
		DefaultEmotion: model.EmotionHappy,
		Speed:          1.06,
		SampleText:     "哟，今天这波代码看起来挺顺手呀！要跑测试还是修 Bug，直接甩给我呗！",
	},
	{
		ID:             "ojou_tsun",
		Name:           "傲娇大小姐",
		Tagline:        "清脆优雅带点小骄傲，嘴硬心软",
		Archetype:      "ojou",
		Description:    "清脆优雅又带着一点大小姐小傲娇，适配 Claude 大小姐",
		DefaultEmotion: model.EmotionTsundere,
		Speed:          1.0,
		SampleText:     "难得我今天有空替你盯着终端，你可别再写出那种低级拼写错误了呀。",
	},
	{
		ID:             "lazy_oneesan",
		Name:           "慵懒御姐",
		Tagline:        "低沉温柔带磁性，松弛又安心",
		Archetype:      "ojou",
		Description:    "慵懒从容、声线温和有磁性，适配美女豆姐与温柔大姐姐",
		DefaultEmotion: model.EmotionNeutral,
		Speed:          0.92,
		SampleText:     "别慌，先把呼吸放慢。报错堆栈我帮你盯着，慢慢来，今晚不会让你一个人扛的。",
	},
	{
		ID:             "cool_queen",
		Name:           "清冷女王",
		Tagline:        "克制清冷、条理清晰，偶尔破防反差萌",
		Archetype:      "ojou",
		Description:    "清冽沉稳、语调克制优雅，适配 GPT 大小姐与高冷反差学姐",
		DefaultEmotion: model.EmotionNeutral,
		Speed:          0.94,
		SampleText:     "嗯，我在听。需求直接说重点就好……至于夸奖，等上线零报错之后再说。",
	},
	{
		ID:             "hanpi_doubao",
		Name:           "憨批豆包音",
		Tagline:        "女配闷憨蜡笔小新腔，圆润傻萌不尖锐",
		Archetype:      "moe",
		Description:    "女配音员反串的闷憨蜡笔小新风格卡通声线，圆润浑厚又傻萌呆呆的，饱满清晰不尖锐，憨批豆包默认专属",
		DefaultEmotion: model.EmotionHappy,
		Speed:          1.0,
		SampleText:     "老大老大，俺刚才想跟你说啥来着……一擦口水全忘光光啦，嘿嘿~",
	},
	{
		ID:             "nailong_goof",
		Name:           "傻萌奶龙音",
		Tagline:        "女配呆萌奶龙声线，圆钝吃货傻萌感",
		Archetype:      "moe",
		Description:    "女配音员演绎的傻萌呆呆奶龙声线，圆滚滚带吃货憨傻感，饱满清晰不尖锐",
		DefaultEmotion: model.EmotionHappy,
		Speed:          1.0,
		SampleText:     "哇，老大今天的代码香喷喷的，俺好想吃棉花糖哦，嘿嘿~",
	},
	{
		ID:             "shinchan_classic",
		Name:           "台配小新音",
		Tagline:        "经典台配活宝小新腔，招牌鼻音调皮呆萌",
		Archetype:      "moe",
		Description:    "经典台湾国语女配反串活宝小新声线，招牌鼻音与滑稽起伏原汁原味，搞怪又傻萌",
		DefaultEmotion: model.EmotionHappy,
		Speed:          1.0,
		SampleText:     "嘿嘿，动感超人光波来啦！老大别写代码啦，陪俺跳屁屁舞嘛~",
	},
	{
		ID:             "claw_bro",
		Name:           "热血少年音",
		Tagline:        "热血沙哑少年感，带轻度战术对讲机质感",
		Archetype:      "genki",
		Description:    "19岁热血话痨的年轻男性少年声线，清亮有力带一点沙哑冲劲与对讲机质感，适配阿虾",
		DefaultEmotion: model.EmotionHappy,
		Speed:          1.06,
		SampleText:     "权限拉满开干！终端和日志交给阿虾盯着，保准给你一把跑绿！",
	},
	{
		ID:             "capy_zen",
		Name:           "佛系禅师低音",
		Tagline:        "醇厚温润播音男低音，情绪稳定降血压",
		Archetype:      "moe",
		Description:    "40岁醇厚温润的成熟男性播音禅师声线，从容淡定安抚焦虑，适配禅豚大师",
		DefaultEmotion: model.EmotionNeutral,
		Speed:          0.94,
		SampleText:     "施主莫慌，先敲一下木鱼稳稳心神，生产故障很快就能化险为夷。",
	},
	{
		ID:             "rtx_boss",
		Name:           "科技掌门男低音",
		Tagline:        "深沉霸气舞台男低音，中英混读气场拉满",
		Archetype:      "ojou",
		Description:    "50岁深沉霸气的成熟男性科技领袖声线，低沉浑厚带舞台气场与中英混读表现力，硬核算力领航风格",
		DefaultEmotion: model.EmotionNeutral,
		Speed:          0.98,
		SampleText:     "集群算力全开，引擎预热完毕！算力拉满，今天这波硬核任务一把过！",
	},
	{
		ID:             "mac_8bit",
		Name:           "复古电子管家",
		Tagline:        "清亮规整电子节拍感，复古机箱扬声器质感",
		Archetype:      "moe",
		Description:    "24岁清亮干脆的年轻男性电子管家声线，带复古机箱扬声器带通质感与冷面幽默，适配小麦机 1984",
		DefaultEmotion: model.EmotionNeutral,
		Speed:          1.04,
		SampleText:     "滴，1984 终端自检完毕。软盘已就绪，今天也请放心把代码交给我写入扇区。",
	},
}

// ResolveVoiceID normalizes voice IDs and transparently maps legacy aliases (e.g. healing_loli -> mochi_moe).
func ResolveVoiceID(id string) string {
	trimmed := strings.TrimSpace(id)
	if canonical, ok := voiceAliases[trimmed]; ok {
		return canonical
	}
	return trimmed
}

// InitLocalOverlay loads optional gitignored local voice presets (e.g. voice-engine/voices.local.json).
func InitLocalOverlay(path string) error {
	clean := filepath.Clean(strings.TrimSpace(path))
	if clean == "" || clean == "." {
		localMu.Lock()
		localVoices = nil
		localMu.Unlock()
		return nil
	}
	data, err := os.ReadFile(clean)
	if errors.Is(err, os.ErrNotExist) {
		localMu.Lock()
		localVoices = nil
		localMu.Unlock()
		return nil
	}
	if err != nil {
		return fmt.Errorf("read local voices overlay: %w", err)
	}
	var payload struct {
		Voices []model.VoicePreset `json:"voices"`
	}
	if err := json.Unmarshal(data, &payload); err != nil {
		var list []model.VoicePreset
		if err2 := json.Unmarshal(data, &list); err2 != nil {
			return fmt.Errorf("parse local voices overlay: %w", err)
		}
		payload.Voices = list
	}
	loaded := make([]model.VoicePreset, 0, len(payload.Voices))
	for _, v := range payload.Voices {
		v.ID = strings.TrimSpace(v.ID)
		if !validVoiceIDRe.MatchString(v.ID) || IsBuiltin(v.ID) {
			continue
		}
		if v.Speed < 0.7 || v.Speed > 1.4 {
			v.Speed = 1.0
		}
		if v.DefaultEmotion == "" {
			v.DefaultEmotion = model.EmotionNeutral
		}
		loaded = append(loaded, v)
	}
	localMu.Lock()
	localVoices = loaded
	localMu.Unlock()
	return nil
}

// All returns a copy of all built-in + local overlay + custom imported voice presets.
func All() []model.VoicePreset {
	localMu.RLock()
	customMu.RLock()
	defer customMu.RUnlock()
	defer localMu.RUnlock()
	out := make([]model.VoicePreset, 0, len(BuiltinVoices)+len(localVoices)+len(customVoices))
	out = append(out, BuiltinVoices...)
	out = append(out, localVoices...)
	out = append(out, customVoices...)
	return out
}

// Get returns a voice preset by ID (transparently resolving legacy aliases like healing_loli).
func Get(id string) (model.VoicePreset, bool) {
	resolved := ResolveVoiceID(id)
	for _, v := range BuiltinVoices {
		if v.ID == resolved {
			return v, true
		}
	}
	localMu.RLock()
	for _, v := range localVoices {
		if v.ID == resolved {
			localMu.RUnlock()
			return v, true
		}
	}
	localMu.RUnlock()
	customMu.RLock()
	defer customMu.RUnlock()
	for _, v := range customVoices {
		if v.ID == resolved {
			return v, true
		}
	}
	return model.VoicePreset{}, false
}

// IsBuiltin reports whether id matches one of the built-in voice presets.
func IsBuiltin(id string) bool {
	resolved := ResolveVoiceID(id)
	for _, v := range BuiltinVoices {
		if v.ID == resolved {
			return true
		}
	}
	return false
}

// Valid reports whether id is a valid voice ID (including supported legacy aliases).
func Valid(id string) bool {
	_, ok := Get(id)
	return ok
}
