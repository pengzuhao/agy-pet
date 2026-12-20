package voices

import (
	"strings"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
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
		Tagline:        "女配反串蜡笔小新风格，温暖圆润中音闷鼻卡通腔",
		Archetype:      "moe",
		Description:    "26岁成熟女配音员反串的经典蜡笔小新风格卡通声线，温暖圆润带厚实闷鼻音，锁死中音卡通区不漂男低音，憨批豆包专属",
		DefaultEmotion: model.EmotionHappy,
		Speed:          0.91,
		SampleText:     "老大老大，俺刚才想跟你说啥来着……一擦口水全忘光光啦哦嚯嚯~",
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

// All returns a copy of all built-in + custom imported voice presets.
func All() []model.VoicePreset {
	customMu.RLock()
	defer customMu.RUnlock()
	out := make([]model.VoicePreset, 0, len(BuiltinVoices)+len(customVoices))
	out = append(out, BuiltinVoices...)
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
