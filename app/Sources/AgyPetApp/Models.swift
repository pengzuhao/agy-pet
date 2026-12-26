import Foundation

// MARK: - Core Enums (DESIGN.md Section 3)

enum PetState: String, Codable, CaseIterable {
    case idle
    case thinking
    case working
    case speaking
    case approval
    case happy
    case jealous
    case error
    case sleeping

    var displayLabel: String {
        switch self {
        case .idle: return "待机"
        case .thinking: return "思考中"
        case .working: return "工作中"
        case .speaking: return "说话中"
        case .approval: return "等待审批"
        case .happy: return "开心"
        case .jealous: return "吃醋中"
        case .error: return "出错啦"
        case .sleeping: return "打盹中"
        }
    }
}

// MARK: - Presets & Metadata

struct PersonaPreset: Codable, Identifiable {
    let id: String
    let name: String
    let tagline: String
    let traits: [String]
    let sampleQuote: String
    let sampleLine: String
    let defaultVoiceId: String?
    let emoji: String
    let isCustom: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, tagline, description, traits, sampleQuote, sampleLine, sample, quote, defaultVoiceId, emoji, isCustom
    }

    init(
        id: String,
        name: String,
        tagline: String,
        traits: [String],
        sampleQuote: String,
        defaultVoiceId: String? = nil,
        emoji: String,
        isCustom: Bool = false
    ) {
        self.id = id
        self.name = name
        self.tagline = tagline
        self.traits = traits
        self.sampleQuote = sampleQuote
        self.sampleLine = sampleQuote
        self.defaultVoiceId = defaultVoiceId
        self.emoji = emoji
        self.isCustom = isCustom
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let fallback = PersonaPreset.defaults.first { $0.id == id }
        self.id = id
        self.name = (try? c.decode(String.self, forKey: .name)) ?? fallback?.name ?? id
        self.tagline = (try? c.decode(String.self, forKey: .tagline))
            ?? (try? c.decode(String.self, forKey: .description))
            ?? fallback?.tagline ?? ""
        self.traits = (try? c.decode([String].self, forKey: .traits)) ?? fallback?.traits ?? []
        let resolvedLine = (try? c.decode(String.self, forKey: .sampleLine))
            ?? (try? c.decode(String.self, forKey: .sampleQuote))
            ?? (try? c.decode(String.self, forKey: .sample))
            ?? (try? c.decode(String.self, forKey: .quote))
            ?? fallback?.sampleQuote ?? ""
        self.sampleQuote = resolvedLine
        self.sampleLine = resolvedLine
        self.defaultVoiceId = (try? c.decode(String.self, forKey: .defaultVoiceId)) ?? fallback?.defaultVoiceId
        self.emoji = (try? c.decode(String.self, forKey: .emoji)) ?? fallback?.emoji ?? "✨"
        self.isCustom = (try? c.decode(Bool.self, forKey: .isCustom)) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(tagline, forKey: .tagline)
        try c.encode(traits, forKey: .traits)
        try c.encode(sampleQuote, forKey: .sampleQuote)
        try c.encode(sampleLine, forKey: .sampleLine)
        try c.encodeIfPresent(defaultVoiceId, forKey: .defaultVoiceId)
        try c.encode(emoji, forKey: .emoji)
        try c.encode(isCustom, forKey: .isCustom)
    }

    static let defaults: [PersonaPreset] = [
        PersonaPreset(
            id: "tsundere_cat",
            name: "傲娇吃醋猫娘",
            tagline: "嘴硬心软超护短，看到你切去用别的 AI 会立刻炸毛盯人",
            traits: ["嘴硬心软", "吃醋哈气", "护短"],
            sampleQuote: "哼，才不是特意留在这里陪你写代码的呢！……别偷偷去用 Cursor 啊笨蛋！",
            defaultVoiceId: "neko_sweet",
            emoji: "🐱"
        ),
        PersonaPreset(
            id: "genki_helper",
            name: "元气粘人小助手",
            tagline: "元气满满、真诚夸夸、积极汇报每一个好消息，永远是你的头号应援团",
            traits: ["元气夸夸", "超粘人", "正能量"],
            sampleQuote: "太棒啦！刚刚这段代码写得像魔法一样漂亮，今天也要一起冲鸭✨",
            defaultVoiceId: "mochi_moe",
            emoji: "🌟"
        ),
        PersonaPreset(
            id: "gentle_sister",
            name: "温柔治愈大姐姐",
            tagline: "轻声细语、关心你别熬夜，遇到报错时温柔安抚帮你理清思路",
            traits: ["温柔治愈", "贴心叮嘱", "情绪价值"],
            sampleQuote: "辛苦啦，先喝口温水休息一分钟好不好？这个报错我们慢慢看，没关系的～",
            defaultVoiceId: "lazy_oneesan",
            emoji: "🌙"
        ),
        PersonaPreset(
            id: "sarcastic_buddy",
            name: "毒舌吐槽搭子",
            tagline: "精准犀利但不失可爱的程序员吐槽搭子，专治各种玄学 Bug",
            traits: ["精准吐槽", "极客梗", "刀子嘴豆腐心"],
            sampleQuote: "哦豁，又在生产环境边缘疯狂试探？行吧，报错栈发我，我帮你兜底。",
            defaultVoiceId: "genki_girl",
            emoji: "⚡"
        ),
        PersonaPreset(
            id: "kuudere_senpai",
            name: "高冷反差学姐",
            tagline: "平时简短冷静逻辑满分，被夸或完成大任务时会突然脸红反差萌",
            traits: ["冷静可靠", "反差害羞", "低糖高甜"],
            sampleQuote: "……任务完成了。别一直盯着我看，只是顺手帮检查了一下边界条件而已。",
            defaultVoiceId: "cool_queen",
            emoji: "❄️"
        ),
        PersonaPreset(
            id: "silly_goof",
            name: "傻憨呆瓜",
            tagline: "蜡笔小新式憨憨闷鼻腔调，满嘴“哦嚯嚯/哔哔哔/俺忘啦”傻气口头禅，呆头呆脑超搞笑",
            traits: ["憨憨口头禅", "清澈愚蠢", "搞笑耍宝"],
            sampleQuote: "老大老大，俺刚才想跟你说个大事来着……呃，说啥来着？忘光光啦哦嚯嚯~",
            defaultVoiceId: "hanpi_doubao",
            emoji: "🤤"
        )
    ]
}

struct VoicePreset: Codable, Identifiable {
    let id: String
    let name: String
    let description: String
    let archetype: String?
    let tags: [String]
    let defaultSample: String
    let sampleText: String
    let emoji: String
    let isCustom: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, description, tagline, archetype, tags, defaultSample, sampleText, sample, emoji, isCustom
    }

    init(
        id: String,
        name: String,
        description: String,
        archetype: String? = nil,
        tags: [String],
        defaultSample: String,
        emoji: String,
        isCustom: Bool = false
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.archetype = archetype
        self.tags = tags
        self.defaultSample = defaultSample
        self.sampleText = defaultSample
        self.emoji = emoji
        self.isCustom = isCustom
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = try c.decode(String.self, forKey: .id)
        let id = (rawId == "healing_loli") ? "mochi_moe" : rawId
        let fallback = VoicePreset.defaults.first { $0.id == id }
        self.id = id
        self.name = (try? c.decode(String.self, forKey: .name)) ?? fallback?.name ?? id
        self.description = (try? c.decode(String.self, forKey: .description))
            ?? (try? c.decode(String.self, forKey: .tagline))
            ?? fallback?.description ?? ""
        self.archetype = (try? c.decode(String.self, forKey: .archetype)) ?? fallback?.archetype
        self.tags = (try? c.decode([String].self, forKey: .tags)) ?? fallback?.tags ?? []
        let resolvedSample = (try? c.decode(String.self, forKey: .sampleText))
            ?? (try? c.decode(String.self, forKey: .defaultSample))
            ?? (try? c.decode(String.self, forKey: .sample))
            ?? fallback?.defaultSample ?? "随时可以叫我哦~"
        self.defaultSample = resolvedSample
        self.sampleText = resolvedSample
        self.emoji = (try? c.decode(String.self, forKey: .emoji)) ?? fallback?.emoji ?? "🎵"
        self.isCustom = (try? c.decode(Bool.self, forKey: .isCustom)) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(description, forKey: .description)
        try c.encodeIfPresent(archetype, forKey: .archetype)
        try c.encode(tags, forKey: .tags)
        try c.encode(defaultSample, forKey: .defaultSample)
        try c.encode(sampleText, forKey: .sampleText)
        try c.encode(emoji, forKey: .emoji)
        try c.encode(isCustom, forKey: .isCustom)
    }

    static let defaults: [VoicePreset] = [
        VoicePreset(
            id: "neko_sweet",
            name: "软萌猫娘",
            description: "甜美软萌带一点娇俏猫系尾音，日常陪伴最耐听",
            archetype: "moe",
            tags: ["软萌", "猫系尾音", "Gemini 娘"],
            defaultSample: "哼，才不是特意在等你回来写代码的呢~",
            emoji: "🎀"
        ),
        VoicePreset(
            id: "mochi_moe",
            name: "软糯团子音",
            description: "奶呼呼软糯治愈、贴贴感拉满，大肥鱼干饭专属萌音",
            archetype: "moe",
            tags: ["软糯", "治愈", "大肥鱼"],
            defaultSample: "写累了就歇一会儿嘛，热腾腾的米饭已经焖好啦~",
            emoji: "🍡"
        ),
        VoicePreset(
            id: "genki_girl",
            name: "元气甜妹",
            description: "清亮活泼、语速轻快，报喜与吐槽超有感染力",
            archetype: "genki",
            tags: ["清亮", "活泼", "元气搭子"],
            defaultSample: "耶！测试全部通过啦！今天状态也太神了吧！",
            emoji: "✨"
        ),
        VoicePreset(
            id: "ojou_tsun",
            name: "傲娇大小姐",
            description: "清脆灵动带点小骄傲语调，傲娇拌嘴拉满",
            archetype: "ojou",
            tags: ["清脆", "大小姐", "Claude"],
            defaultSample: "哼，这么简单的问题本小姐三秒就帮你搞定了，快夸我！",
            emoji: "👑"
        ),
        VoicePreset(
            id: "lazy_oneesan",
            name: "慵懒御姐",
            description: "温柔低沉带点磁性反差，深夜加班的最佳陪伴",
            archetype: "ojou",
            tags: ["温柔", "磁性", "美女豆姐"],
            defaultSample: "这么晚还在改需求呀？乖，喝口热茶，剩下的交给我陪你一起看。",
            emoji: "🔮"
        ),
        VoicePreset(
            id: "cool_queen",
            name: "清冷女王",
            description: "高贵克制、吐字利落，偶尔泄露出一点傲娇反差感",
            archetype: "ojou",
            tags: ["清冷", "克制", "GPT 大小姐"],
            defaultSample: "……任务已经处理完毕。不必道谢，不过是顺手而已。",
            emoji: "❄️"
        ),
        VoicePreset(
            id: "hanpi_doubao",
            name: "憨批豆包音",
            description: "女配闷憨蜡笔小新腔，圆润浑厚又傻萌呆呆的，饱满不尖锐，憨批豆包默认专属",
            archetype: "moe",
            tags: ["女配反串", "闷憨小新", "傻萌", "憨批豆包"],
            defaultSample: "老大老大，俺刚才想跟你说啥来着……一擦口水全忘光光啦，嘿嘿~",
            emoji: "🤤"
        ),
        VoicePreset(
            id: "nailong_goof",
            name: "傻萌奶龙音",
            description: "女配演绎的傻萌呆呆奶龙声线，圆滚滚带吃货憨傻感，饱满不尖锐",
            archetype: "moe",
            tags: ["女配反串", "傻萌", "奶龙", "吃货呆萌"],
            defaultSample: "哇，老大今天的代码香喷喷的，俺好想吃棉花糖哦，嘿嘿~",
            emoji: "🦖"
        ),
        VoicePreset(
            id: "shinchan_classic",
            name: "台配小新音",
            description: "经典台湾国语女配反串活宝小新声线，招牌鼻音与滑稽起伏原汁原味",
            archetype: "moe",
            tags: ["女配反串", "蜡笔小新", "台配", "傻萌"],
            defaultSample: "嘿嘿，动感超人光波来啦！老大别写代码啦，陪俺跳屁屁舞嘛~",
            emoji: "🖍️"
        )
    ]
}

struct HotkeyRegistrationStatus: Codable, Equatable {
    let id: String
    let shortcut: String
    let label: String
    let registered: Bool
    let statusCode: Int32
    let message: String
}

// MARK: - Scale Presets

struct ScalePreset {
    let key: String
    let label: String
    let value: Double

    static let all: [ScalePreset] = [
        ScalePreset(key: "S", label: "S (75%)", value: 0.75),
        ScalePreset(key: "M", label: "M (100%)", value: 1.00),
        ScalePreset(key: "L", label: "L (135%)", value: 1.35),
        ScalePreset(key: "XL", label: "XL (170%)", value: 1.70)
    ]

    static func clamp(_ scale: Double) -> Double {
        return min(2.0, max(0.6, (scale * 100).rounded() / 100))
    }

    static func clampBubble(_ scale: Double) -> Double {
        return min(2.0, max(0.6, (scale * 100).rounded() / 100))
    }

    static func clampRatio(_ ratio: Double) -> Double {
        guard ratio.isFinite, ratio > 0 else { return 1.0 }
        return min(3.35, max(0.30, (ratio * 1000).rounded() / 1000))
    }

    static func scaledBubble(scale: Double, ratio: Double) -> Double {
        return clampBubble(clamp(scale) * clampRatio(ratio))
    }
}

// MARK: - Task Report Mode & Audio Playback State

enum TaskReportMode: String, Codable, CaseIterable {
    case dispatched
    case all
    case bubbleOnly = "bubble_only"
    case off

    var shortLabel: String {
        switch self {
        case .dispatched: return "仅派发语音"
        case .all: return "全部语音"
        case .bubbleOnly: return "仅文字气泡"
        case .off: return "已关闭"
        }
    }
}

enum STTBackendMode: String, Codable, CaseIterable {
    case qwen3ASR = "qwen3_asr"
    case senseVoice = "sensevoice"
    case apple = "apple"

    var menuTitle: String {
        switch self {
        case .qwen3ASR: return "Qwen3-ASR 0.6B（本地精转 · 推荐）"
        case .senseVoice: return "SenseVoiceSmall（极速超轻）"
        case .apple: return "仅 macOS 系统原生"
        }
    }

    var shortLabel: String {
        switch self {
        case .qwen3ASR: return "Qwen3-ASR"
        case .senseVoice: return "SenseVoice"
        case .apple: return "系统原生"
        }
    }
}

struct AudioPlaybackState: Equatable {
    let isPlaying: Bool
    let isPaused: Bool
    let activeAudioID: String?
    let queuedCount: Int

    var isActive: Bool { isPlaying || isPaused || queuedCount > 0 }

    static let idle = AudioPlaybackState(isPlaying: false, isPaused: false, activeAudioID: nil, queuedCount: 0)
}


// MARK: - AppConfig & Mood Presets

struct AppConfig: Codable, Equatable {
    var packId: String
    var runtimeMode: String
    var preferredAgent: String
    var packIdleMotions: [String: PackIdleMotionConfig]
    var packWorkMotions: [String: [String]]
    var packBusyMotions: [String: [String]]
    var packMotionPolicies: [String: PackMotionPolicy]
    var packClipSpeeds: [String: [String: Double]]
    var packSignatureClips: [String: [String]]
    var scale: Double
    var bubbleScale: Double
    var bubbleScaleLinked: Bool
    var bubbleScaleRatio: Double
    var personaId: String
    var voiceId: String
    var userNickname: String
    var chatterLevel: String
    var voiceVerbosity: String
    var autoMatchPackPersona: Bool
    var petWindowEnabled: Bool
    var ttsEnabled: Bool
    var sttEnabled: Bool
    var companionEnabled: Bool
    var companionModel: String
    var companionKnowledgeReadEnabled: Bool
    var companionIdeContextEnabled: Bool
    var companionProfileEnabled: Bool
    var ttsIdleUnloadSec: Int
    var sttBackend: String
    var sttHotwords: [String]
    var sttSilenceTimeoutSec: Double
    var sttFinalizeTimeoutSec: Double
    var speakerLockEnabled: Bool
    var speakerLockMode: String
    var speakerGuestBypass: Bool
    var speakerGuestWakeEnabled: Bool
    var speakerGuestWakeWords: [String]
    var speakerOverlapSepEnabled: Bool
    var neuralVadEnabled: Bool
    var taskReportMode: String
    var jealousyEnabled: Bool
    var jealousyCooldownSec: Int
    var antiScreenshare: Bool
    var sceneBackground: Bool
    var autonomousLife: Bool
    var patrolEnabled: Bool
    var systemMonitorEnabled: Bool
    var monitorPerfEnabled: Bool
    var monitorPowerEnabled: Bool
    var monitorNetworkEnabled: Bool
    var monitorWellnessEnabled: Bool
    var monitorSceneEnabled: Bool
    var monitorSoundEnabled: Bool
    var topPillMode: String
    var manualMood: String
    var bubblePosition: String
    var fxLevel: String
    var motionSpeed: String
    var hideOnFullscreenApps: [String]
    var approvalEnabled: Bool
    var approvalTimeoutSec: Int
    var highRiskTools: [String]
    var highRiskPatterns: [String]

    static func normalizeRuntimeMode(_ raw: String?) -> String {
        switch (raw ?? "super").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "eco": return "eco"
        case "minimal", "lite", "no-voice": return "minimal"
        case "super", "full", "pro": return "super"
        case "custom": return "custom"
        default: return "super"
        }
    }

    static func deriveRuntimeMode(
        petWindowEnabled: Bool,
        ttsEnabled: Bool,
        sttEnabled: Bool,
        companionEnabled: Bool,
        systemMonitorEnabled: Bool
    ) -> String {
        if !petWindowEnabled && !ttsEnabled && !sttEnabled && !companionEnabled && !systemMonitorEnabled {
            return "eco"
        }
        if petWindowEnabled && !ttsEnabled && !sttEnabled && !companionEnabled && systemMonitorEnabled {
            return "minimal"
        }
        if petWindowEnabled && ttsEnabled && sttEnabled && companionEnabled && systemMonitorEnabled {
            return "super"
        }
        return "custom"
    }

    mutating func applyRuntimeModePreset(_ rawMode: String) {
        let mode = Self.normalizeRuntimeMode(rawMode)
        switch mode {
        case "eco":
            petWindowEnabled = false
            ttsEnabled = false
            sttEnabled = false
            companionEnabled = false
            systemMonitorEnabled = false
            runtimeMode = "eco"
        case "minimal":
            petWindowEnabled = true
            ttsEnabled = false
            sttEnabled = false
            companionEnabled = false
            systemMonitorEnabled = true
            runtimeMode = "minimal"
        case "super":
            petWindowEnabled = true
            ttsEnabled = true
            sttEnabled = true
            companionEnabled = true
            systemMonitorEnabled = true
            runtimeMode = "super"
        default:
            runtimeMode = Self.deriveRuntimeMode(
                petWindowEnabled: petWindowEnabled,
                ttsEnabled: ttsEnabled,
                sttEnabled: sttEnabled,
                companionEnabled: companionEnabled,
                systemMonitorEnabled: systemMonitorEnabled
            )
        }
    }

    var normalizedRuntimeMode: String {
        return Self.normalizeRuntimeMode(runtimeMode)
    }

    var isMinimalMode: Bool {
        return normalizedRuntimeMode == "minimal"
    }

    var isEcoMode: Bool {
        return normalizedRuntimeMode == "eco"
    }

    var isVoiceChatAvailable: Bool {
        return sttEnabled && companionEnabled
    }

    static func normalizePreferredAgent(_ raw: String?) -> String {
        switch (raw ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "agy", "antigravity": return "agy"
        case "claude", "claude-code": return "claude"
        case "codex", "gpt", "openai": return "codex"
        case "cursor": return "cursor"
        case "workbuddy": return "workbuddy"
        case "dsh": return "dsh"
        case "generic": return "generic"
        default: return "auto"
        }
    }

    static func normalizeChatterLevel(_ raw: String?) -> String {
        switch (raw ?? "normal").lowercased() {
        case "quiet": return "quiet"
        case "lively": return "lively"
        default: return "normal"
        }
    }

    static func normalizeBubblePosition(_ raw: String?) -> String {
        switch (raw ?? "smart_vertical").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "top": return "top"
        case "bottom": return "bottom"
        case "smart_side": return "smart_side"
        default: return "smart_vertical"
        }
    }

    static func normalizeFxLevel(_ raw: String?) -> String {
        switch (raw ?? "minimal").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ambient": return "ambient"
        case "off": return "off"
        default: return "minimal"
        }
    }

    static func normalizeMotionSpeed(_ raw: String?) -> String {
        switch (raw ?? "lively").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "calm": return "calm"
        case "fast": return "fast"
        default: return "lively"
        }
    }

    static func normalizeVoiceId(_ raw: String) -> String {
        return raw == "healing_loli" ? "mochi_moe" : raw
    }

    static func normalizeSTTBackend(_ raw: String?) -> String {
        switch (raw ?? "qwen3_asr").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "sensevoice": return "sensevoice"
        case "apple": return "apple"
        default: return "qwen3_asr"
        }
    }

    static func normalizeSpeakerLockMode(_ raw: String?) -> String {
        switch (raw ?? "balanced").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "relaxed": return "relaxed"
        case "strict": return "strict"
        default: return "balanced"
        }
    }

    static func normalizeCompanionModel(_ raw: String?) -> String {
        return (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let defaultSTTHotwords: [String] = [
        "Antigravity", "AGY-Pet", "大肥鱼", "DeepSeek",
        "Grok", "Grok 娘", "Claude", "Claude 大小姐",
        "Gemini", "Gemini 娘", "GPT", "GPT 大小姐", "G姐",
        "千问娘", "Qwen", "Qwen3", "美女豆姐", "豆姐", "憨批豆包", "豆包",
        "Kubernetes", "K8s", "Docker", "GitHub", "PR", "API", "CPU",
        "RAM", "MLX", "Daemon", "Cursor", "Bug", "Commit",
        "Deploy", "Swift", "Go", "Python", "SSE", "Pod", "MCP"
    ]

    private static let packHotwordBoost: [String: [String]] = [
        "dafeiyu": ["大肥鱼", "DeepSeek"],
        "grok-chan": ["Grok", "Grok 娘"],
        "claude-ojou": ["Claude", "Claude 大小姐"],
        "gemini-chan": ["Gemini", "Gemini 娘"],
        "gemini-violet": ["Gemini", "Gemini 娘"],
        "gpt-dragon": ["GPT", "GPT 大小姐", "G姐"],
        "qwen-chan": ["千问娘", "Qwen", "Qwen3"],
        "doujie-heisi": ["美女豆姐", "豆姐"],
        "doubao-hanpi": ["憨批豆包", "豆包"]
    ]

    static let sttCorrections: [(from: String, to: String)] = [
        // dafeiyu / DeepSeek
        ("大飞鱼", "大肥鱼"),
        ("大非鱼", "大肥鱼"),
        ("大费鱼", "大肥鱼"),
        ("大废鱼", "大肥鱼"),
        ("大菲鱼", "大肥鱼"),
        ("迪普西克", "DeepSeek"),
        ("迪普希克", "DeepSeek"),
        // grok-chan
        ("格儿呵", "Grok"),
        ("格尔呵", "Grok"),
        ("格而呵", "Grok"),
        ("格洛克", "Grok"),
        ("格罗克", "Grok"),
        ("格若克", "Grok"),
        ("格尔克", "Grok"),
        // claude-ojou
        ("克劳德", "Claude"),
        ("克洛德", "Claude"),
        ("克罗德", "Claude"),
        ("可劳德", "Claude"),
        // gemini-chan / gemini-violet
        ("杰米尼", "Gemini"),
        ("杰米奈", "Gemini"),
        ("吉米尼", "Gemini"),
        ("吉米奈", "Gemini"),
        ("洁米尼", "Gemini"),
        ("伽米尼", "Gemini"),
        ("格米尼", "Gemini"),
        ("哲米尼", "Gemini"),
        // gpt-dragon
        ("吉皮提", "GPT"),
        ("鸡皮提", "GPT"),
        ("基皮提", "GPT"),
        ("记皮提", "GPT"),
        ("极皮提", "GPT"),
        ("鸡屁踢", "GPT"),
        ("吉屁踢", "GPT"),
        // qwen-chan
        ("千文娘", "千问娘"),
        ("千吻娘", "千问娘"),
        ("千闻娘", "千问娘"),
        ("牵问娘", "千问娘"),
        ("浅问娘", "千问娘"),
        ("前问娘", "千问娘"),
        ("钱问娘", "千问娘"),
        ("通义千文", "通义千问"),
        // doujie-heisi
        ("美女逗姐", "美女豆姐"),
        ("美女斗姐", "美女豆姐"),
        ("美女窦姐", "美女豆姐"),
        ("逗姐", "豆姐"),
        ("斗姐", "豆姐"),
        ("窦姐", "豆姐"),
        // doubao-hanpi
        ("憨皮豆包", "憨批豆包"),
        ("汉批豆包", "憨批豆包"),
        ("韩批豆包", "憨批豆包"),
        ("含批豆包", "憨批豆包"),
        ("憨屁豆包", "憨批豆包"),
        ("憨逼豆包", "憨批豆包"),
        ("憨批豆宝", "憨批豆包")
    ]

    private static let googleProductFollowNeg = #"(?!\s*(?:浏览器|云|搜索|搜|翻译|地图|邮箱|账号|商店|文档|网盘|表格|幻灯片|相册|日历|学术|服务|官方|公司|模型|插件|输入法|框架|字体|分析|广告|地球|新闻|语音|助手|AI|Gemini|Chrome|Cloud|Drive|Docs|Mail|Maps?|Pay|Play|Pixel|Android|YouTube|Flutter))"#
    private static let cloudTechFollowNeg = #"(?!\s*(?:front|flare|native|run|build|sql|storage|watch|trail|formation|init|drive|sync|backup|server|service|computing|platform))"#

    private static let sttRegexCorrections: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            // Brand & bilingual core
            (#"(?i)(?<![A-Za-z0-9_])agy[\s-]*pet(?![A-Za-z0-9_])"#, "AGY-Pet"),
            (#"(?i)(?<![A-Za-z0-9_])anti\s*gravity(?![A-Za-z0-9_])"#, "Antigravity"),
            (#"(?i)(?<![A-Za-z0-9_])deep\s*(?:seek|sick)(?![A-Za-z0-9_])"#, "DeepSeek"),
            // grok-chan
            (#"(?i)gru\s*克"#, "Grok"),
            (#"(?i)(?<![A-Za-z0-9_])(?:grock|grook|grok)(?![A-Za-z0-9_])"#, "Grok"),
            (#"谷歌\s*娘"#, "Grok 娘"),
            (#"(?i)(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*谷歌"# + googleProductFollowNeg, "$1Grok"),
            // claude-ojou
            (#"(?i)(?<![A-Za-z0-9_])(?:claud|clode|claude)(?![A-Za-z0-9_])"#, "Claude"),
            (#"(?i)(?<![A-Za-z0-9_])cloud\s*大小姐"#, "Claude 大小姐"),
            (#"(?i)(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*cloud(?![A-Za-z0-9_])"# + cloudTechFollowNeg, "$1Claude"),
            // gemini-chan / gemini-violet
            (#"(?i)(?<![A-Za-z0-9_])(?:gemeni|jemini|geminy|geminai|gemini)(?![A-Za-z0-9_])"#, "Gemini"),
            // gpt-dragon
            (#"(?i)(?<![A-Za-z0-9_])chat\s*gpt(?![A-Za-z0-9_])"#, "ChatGPT"),
            (#"(?i)(?<![A-Za-z0-9_])(?:g\s*p\s*t|j\s*p\s*t)(?![A-Za-z0-9_])"#, "GPT"),
            (#"(?i)(?<![A-Za-z0-9_])gbt\s*大小姐"#, "GPT 大小姐"),
            (#"(?i)(?<![A-Za-z0-9_])g\s*姐"#, "G姐"),
            // qwen-chan
            (#"(?i)(?<![A-Za-z0-9_])q\s*wen\s*3(?![A-Za-z0-9_])"#, "Qwen3"),
            (#"(?i)(?<![A-Za-z0-9_])q\s*wen(?![A-Za-z0-9_])"#, "Qwen"),
            (#"(?i)(?<![A-Za-z0-9_])q\s*问\s*娘"#, "千问娘"),
            (#"(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*(?:千文|千闻|千吻|浅问|前问|钱问)(?!\s*(?:字|篇|条|行))"#, "$1千问"),
            // doujie-heisi / doubao-hanpi
            (#"美女\s*豆姐"#, "美女豆姐"),
            (#"憨批\s*豆包"#, "憨批豆包"),
            (#"(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*豆宝"#, "$1豆包")
        ]
        return specs.compactMap { pattern, template in
            guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (rx, template)
        }
    }()

    // Active-pack-scoped vocative rules for ambiguous words ("谷歌", "Cloud", "鸡姐", "千文"),
    // so general dev/product terms are never rewritten out of context.
    private static let packVocativeCorrections: [String: (regex: NSRegularExpression, template: String)] = {
        let prefix = #"^((?:嗨|嘿|喂|你好|哈喽|早安|晚安|哎|诶)?[，,、\s]*)"#
        let suffix = #"(?=(?:$|[，,。！!？?\s]|啊|呀|呐|呢|啦|嘛|你|帮我|给我|在吗|出来|过来|快))"#
        let specs: [String: (String, String)] = [
            "grok-chan": (#"(?i)"# + prefix + #"谷歌"# + suffix + googleProductFollowNeg, "$1Grok"),
            "claude-ojou": (#"(?i)"# + prefix + #"cloud(?![A-Za-z0-9_])"# + suffix + cloudTechFollowNeg, "$1Claude"),
            "gpt-dragon": (prefix + #"(?:鸡姐|基姐|吉姐|机姐)"# + suffix, "$1G姐"),
            "qwen-chan": (prefix + #"(?:千文|千闻|千吻|浅问|前问|钱问)"# + suffix + #"(?!\s*(?:字|篇|条|行))"#, "$1千问")
        ]
        var out: [String: (NSRegularExpression, String)] = [:]
        for (pid, pair) in specs {
            if let rx = try? NSRegularExpression(pattern: pair.0) {
                out[pid] = (rx, pair.1)
            }
        }
        return out
    }()

    private static let spacingNormalizations: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            (#"(?i)(?<![A-Za-z0-9_])grok\s*娘"#, "Grok 娘"),
            (#"(?i)(?<![A-Za-z0-9_])claude\s*大小姐"#, "Claude 大小姐"),
            (#"(?i)(?<![A-Za-z0-9_])gemini\s*娘"#, "Gemini 娘"),
            (#"(?i)(?<![A-Za-z0-9_])gemini\s*大小姐"#, "Gemini 大小姐"),
            (#"(?i)(?<![A-Za-z0-9_])gpt\s*大小姐"#, "GPT 大小姐")
        ]
        return specs.compactMap { pattern, template in
            guard let rx = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (rx, template)
        }
    }()

    static func effectiveSTTHotwords(_ configured: [String], activePack: PackInfo? = nil) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        func appendUnique(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { return }
            seen.insert(key)
            result.append(trimmed)
        }

        if let pack = activePack {
            if let boost = packHotwordBoost[pack.id.lowercased()] {
                for word in boost {
                    appendUnique(word)
                }
            }
            let selfName = pack.resolvedSelfName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !selfName.isEmpty {
                let asciiPrefix = selfName.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                if asciiPrefix.range(of: #"^[A-Za-z][A-Za-z0-9-]{1,}$"#, options: .regularExpression) != nil {
                    appendUnique(asciiPrefix)
                }
                appendUnique(selfName)
            }
        }

        let base = configured.isEmpty ? defaultSTTHotwords : configured
        for word in base {
            appendUnique(word)
        }
        return Array(result.prefix(48))
    }

    static func applySTTCorrections(_ text: String, activePackId: String = "") -> String {
        var result = text
        for pair in sttCorrections {
            result = result.replacingOccurrences(of: pair.from, with: pair.to)
        }
        for rule in sttRegexCorrections {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
        let normPackId = activePackId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let rule = packVocativeCorrections[normPackId] {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
        for rule in spacingNormalizations {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
        return result
    }

    static let `default` = AppConfig(
        packId: "dafeiyu",
        runtimeMode: "super",
        preferredAgent: "auto",
        packIdleMotions: [:],
        packWorkMotions: [:],
        packBusyMotions: [:],
        packMotionPolicies: [:],
        packClipSpeeds: [:],
        packSignatureClips: [:],
        scale: 1.0,
        bubbleScale: 1.0,
        bubbleScaleLinked: true,
        bubbleScaleRatio: 1.0,
        personaId: "genki_helper",
        voiceId: "mochi_moe",
        userNickname: "",
        chatterLevel: "normal",
        voiceVerbosity: VoiceVerbosity.auto.rawValue,
        autoMatchPackPersona: true,
        petWindowEnabled: true,
        ttsEnabled: true,
        sttEnabled: true,
        companionEnabled: true,
        companionModel: "",
        companionKnowledgeReadEnabled: true,
        companionIdeContextEnabled: true,
        companionProfileEnabled: true,
        ttsIdleUnloadSec: 180,
        sttBackend: STTBackendMode.qwen3ASR.rawValue,
        sttHotwords: AppConfig.defaultSTTHotwords,
        sttSilenceTimeoutSec: 2.8,
        sttFinalizeTimeoutSec: 1.2,
        speakerLockEnabled: true,
        speakerLockMode: "balanced",
        speakerGuestBypass: false,
        speakerGuestWakeEnabled: true,
        speakerGuestWakeWords: [],
        speakerOverlapSepEnabled: true,
        neuralVadEnabled: true,
        taskReportMode: TaskReportMode.dispatched.rawValue,
        jealousyEnabled: true,
        jealousyCooldownSec: 900,
        antiScreenshare: true,
        sceneBackground: false,
        autonomousLife: true,
        patrolEnabled: true,
        systemMonitorEnabled: true,
        monitorPerfEnabled: true,
        monitorPowerEnabled: true,
        monitorNetworkEnabled: true,
        monitorWellnessEnabled: true,
        monitorSceneEnabled: true,
        monitorSoundEnabled: true,
        topPillMode: "abnormal",
        manualMood: "",
        bubblePosition: "smart_vertical",
        fxLevel: "minimal",
        motionSpeed: "lively",
        hideOnFullscreenApps: [
            "com.apple.iWork.Keynote",
            "com.colliderli.iina",
            "org.videolan.vlc"
        ],
        approvalEnabled: false,
        approvalTimeoutSec: 30,
        highRiskTools: ["run_command"],
        highRiskPatterns: [
            "git push",
            "rm -rf /",
            "rm -rf ~",
            "kubectl delete",
            "kubectl apply",
            "drop table",
            "mkfs",
            "dd if="
        ]
    )

    init(
        packId: String,
        runtimeMode: String = "super",
        preferredAgent: String = "auto",
        packIdleMotions: [String: PackIdleMotionConfig] = [:],
        packWorkMotions: [String: [String]] = [:],
        packBusyMotions: [String: [String]] = [:],
        packMotionPolicies: [String: PackMotionPolicy] = [:],
        packClipSpeeds: [String: [String: Double]] = [:],
        packSignatureClips: [String: [String]] = [:],
        scale: Double,
        bubbleScale: Double,
        bubbleScaleLinked: Bool = true,
        bubbleScaleRatio: Double = 1.0,
        personaId: String,
        voiceId: String,
        userNickname: String = "",
        chatterLevel: String = "normal",
        voiceVerbosity: String = VoiceVerbosity.auto.rawValue,
        autoMatchPackPersona: Bool = true,
        petWindowEnabled: Bool = true,
        ttsEnabled: Bool,
        sttEnabled: Bool = true,
        companionEnabled: Bool = true,
        companionModel: String = "",
        companionKnowledgeReadEnabled: Bool = true,
        companionIdeContextEnabled: Bool = true,
        companionProfileEnabled: Bool = true,
        ttsIdleUnloadSec: Int,
        sttBackend: String = STTBackendMode.qwen3ASR.rawValue,
        sttHotwords: [String] = AppConfig.defaultSTTHotwords,
        sttSilenceTimeoutSec: Double = 2.8,
        sttFinalizeTimeoutSec: Double = 1.2,
        speakerLockEnabled: Bool = true,
        speakerLockMode: String = "balanced",
        speakerGuestBypass: Bool = false,
        speakerGuestWakeEnabled: Bool = true,
        speakerGuestWakeWords: [String] = [],
        speakerOverlapSepEnabled: Bool = true,
        neuralVadEnabled: Bool = true,
        taskReportMode: String = TaskReportMode.dispatched.rawValue,
        jealousyEnabled: Bool,
        jealousyCooldownSec: Int,
        antiScreenshare: Bool,
        sceneBackground: Bool = false,
        autonomousLife: Bool = true,
        patrolEnabled: Bool = true,
        systemMonitorEnabled: Bool = true,
        monitorPerfEnabled: Bool = true,
        monitorPowerEnabled: Bool = true,
        monitorNetworkEnabled: Bool = true,
        monitorWellnessEnabled: Bool = true,
        monitorSceneEnabled: Bool = true,
        monitorSoundEnabled: Bool = true,
        topPillMode: String = "abnormal",
        manualMood: String = "",
        bubblePosition: String = "smart_vertical",
        fxLevel: String = "minimal",
        motionSpeed: String = "lively",
        hideOnFullscreenApps: [String],
        approvalEnabled: Bool = false,
        approvalTimeoutSec: Int,
        highRiskTools: [String],
        highRiskPatterns: [String]
    ) {
        self.packId = packId
        self.runtimeMode = Self.normalizeRuntimeMode(runtimeMode)
        self.preferredAgent = Self.normalizePreferredAgent(preferredAgent)
        self.packIdleMotions = packIdleMotions
        self.packWorkMotions = packWorkMotions
        self.packBusyMotions = packBusyMotions
        self.packMotionPolicies = packMotionPolicies
        self.packClipSpeeds = packClipSpeeds
        self.packSignatureClips = packSignatureClips
        self.scale = scale
        self.bubbleScale = bubbleScale
        self.bubbleScaleLinked = bubbleScaleLinked
        self.bubbleScaleRatio = ScalePreset.clampRatio(bubbleScaleRatio)
        self.personaId = personaId
        self.voiceId = Self.normalizeVoiceId(voiceId)
        self.userNickname = userNickname
        self.chatterLevel = Self.normalizeChatterLevel(chatterLevel)
        self.voiceVerbosity = VoiceVerbosity.normalize(voiceVerbosity).rawValue
        self.autoMatchPackPersona = autoMatchPackPersona
        self.petWindowEnabled = petWindowEnabled
        self.ttsEnabled = ttsEnabled
        self.sttEnabled = sttEnabled
        self.companionEnabled = companionEnabled
        self.companionModel = Self.normalizeCompanionModel(companionModel)
        self.companionKnowledgeReadEnabled = companionKnowledgeReadEnabled
        self.companionIdeContextEnabled = companionIdeContextEnabled
        self.companionProfileEnabled = companionProfileEnabled
        self.ttsIdleUnloadSec = ttsIdleUnloadSec
        self.sttBackend = Self.normalizeSTTBackend(sttBackend)
        self.sttHotwords = sttHotwords
        self.sttSilenceTimeoutSec = min(8.0, max(1.0, sttSilenceTimeoutSec))
        self.sttFinalizeTimeoutSec = min(3.0, max(0.4, sttFinalizeTimeoutSec))
        self.speakerLockEnabled = speakerLockEnabled
        self.speakerLockMode = Self.normalizeSpeakerLockMode(speakerLockMode)
        self.speakerGuestBypass = speakerGuestBypass
        self.speakerGuestWakeEnabled = speakerGuestWakeEnabled
        self.speakerGuestWakeWords = speakerGuestWakeWords
        self.speakerOverlapSepEnabled = speakerOverlapSepEnabled
        self.neuralVadEnabled = neuralVadEnabled
        self.taskReportMode = taskReportMode
        self.jealousyEnabled = jealousyEnabled
        self.jealousyCooldownSec = jealousyCooldownSec
        self.antiScreenshare = antiScreenshare
        self.sceneBackground = sceneBackground
        self.autonomousLife = autonomousLife
        self.patrolEnabled = patrolEnabled
        self.systemMonitorEnabled = systemMonitorEnabled
        self.monitorPerfEnabled = monitorPerfEnabled
        self.monitorPowerEnabled = monitorPowerEnabled
        self.monitorNetworkEnabled = monitorNetworkEnabled
        self.monitorWellnessEnabled = monitorWellnessEnabled
        self.monitorSceneEnabled = monitorSceneEnabled
        self.monitorSoundEnabled = monitorSoundEnabled
        self.topPillMode = topPillMode
        self.manualMood = manualMood
        self.bubblePosition = Self.normalizeBubblePosition(bubblePosition)
        self.fxLevel = Self.normalizeFxLevel(fxLevel)
        self.motionSpeed = Self.normalizeMotionSpeed(motionSpeed)
        self.hideOnFullscreenApps = hideOnFullscreenApps
        self.approvalEnabled = approvalEnabled
        self.approvalTimeoutSec = approvalTimeoutSec
        self.highRiskTools = highRiskTools
        self.highRiskPatterns = highRiskPatterns
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig.default
        self.packId = (try? c.decode(String.self, forKey: .packId)) ?? d.packId
        self.runtimeMode = Self.normalizeRuntimeMode(try? c.decode(String.self, forKey: .runtimeMode))
        self.preferredAgent = Self.normalizePreferredAgent(try? c.decode(String.self, forKey: .preferredAgent))
        self.packIdleMotions = (try? c.decode([String: PackIdleMotionConfig].self, forKey: .packIdleMotions)) ?? [:]
        self.packWorkMotions = (try? c.decode([String: [String]].self, forKey: .packWorkMotions)) ?? [:]
        self.packBusyMotions = (try? c.decode([String: [String]].self, forKey: .packBusyMotions)) ?? [:]
        self.packMotionPolicies = (try? c.decode([String: PackMotionPolicy].self, forKey: .packMotionPolicies)) ?? [:]
        self.packClipSpeeds = (try? c.decode([String: [String: Double]].self, forKey: .packClipSpeeds)) ?? [:]
        self.packSignatureClips = (try? c.decode([String: [String]].self, forKey: .packSignatureClips)) ?? [:]
        self.scale = ScalePreset.clamp((try? c.decode(Double.self, forKey: .scale)) ?? d.scale)
        self.bubbleScaleLinked = (try? c.decode(Bool.self, forKey: .bubbleScaleLinked)) ?? d.bubbleScaleLinked
        let rawBubbleScale = (try? c.decode(Double.self, forKey: .bubbleScale)) ?? (self.bubbleScaleLinked ? self.scale : d.bubbleScale)
        self.bubbleScale = ScalePreset.clampBubble(rawBubbleScale)
        if let rawRatio = try? c.decode(Double.self, forKey: .bubbleScaleRatio), rawRatio.isFinite, rawRatio > 0 {
            self.bubbleScaleRatio = ScalePreset.clampRatio(rawRatio)
        } else {
            self.bubbleScaleRatio = ScalePreset.clampRatio(self.bubbleScale / max(0.6, self.scale))
        }
        self.personaId = (try? c.decode(String.self, forKey: .personaId)) ?? d.personaId
        self.voiceId = Self.normalizeVoiceId((try? c.decode(String.self, forKey: .voiceId)) ?? d.voiceId)
        self.userNickname = (try? c.decode(String.self, forKey: .userNickname)) ?? d.userNickname
        self.chatterLevel = Self.normalizeChatterLevel((try? c.decode(String.self, forKey: .chatterLevel)) ?? d.chatterLevel)
        self.voiceVerbosity = VoiceVerbosity.normalize(try? c.decode(String.self, forKey: .voiceVerbosity)).rawValue
        self.autoMatchPackPersona = (try? c.decode(Bool.self, forKey: .autoMatchPackPersona)) ?? d.autoMatchPackPersona
        let decodedPetWindow = try? c.decode(Bool.self, forKey: .petWindowEnabled)
        let decodedTTS = try? c.decode(Bool.self, forKey: .ttsEnabled)
        let decodedSTT = try? c.decode(Bool.self, forKey: .sttEnabled)
        let decodedCompanion = try? c.decode(Bool.self, forKey: .companionEnabled)
        let decodedSysMon = try? c.decode(Bool.self, forKey: .systemMonitorEnabled)

        switch self.runtimeMode {
        case "eco":
            self.petWindowEnabled = decodedPetWindow ?? false
            self.ttsEnabled = decodedTTS ?? false
            self.sttEnabled = decodedSTT ?? false
            self.companionEnabled = decodedCompanion ?? false
            self.systemMonitorEnabled = decodedSysMon ?? false
        case "minimal":
            self.petWindowEnabled = decodedPetWindow ?? true
            self.ttsEnabled = decodedTTS ?? false
            self.sttEnabled = decodedSTT ?? false
            self.companionEnabled = decodedCompanion ?? false
            self.systemMonitorEnabled = decodedSysMon ?? true
        default:
            let resolvedTTS = decodedTTS ?? d.ttsEnabled
            self.petWindowEnabled = decodedPetWindow ?? d.petWindowEnabled
            self.ttsEnabled = resolvedTTS
            self.sttEnabled = decodedSTT ?? (self.runtimeMode == "super" ? resolvedTTS : d.sttEnabled)
            self.companionEnabled = decodedCompanion ?? (self.runtimeMode == "super" ? resolvedTTS : d.companionEnabled)
            self.systemMonitorEnabled = decodedSysMon ?? d.systemMonitorEnabled
        }
        let decodedCompanionModel = (try? c.decodeIfPresent(String.self, forKey: .companionModel)) ?? d.companionModel
        self.companionModel = Self.normalizeCompanionModel(decodedCompanionModel)
        self.companionKnowledgeReadEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .companionKnowledgeReadEnabled)) ?? d.companionKnowledgeReadEnabled
        self.companionIdeContextEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .companionIdeContextEnabled)) ?? d.companionIdeContextEnabled
        self.companionProfileEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .companionProfileEnabled)) ?? d.companionProfileEnabled
        self.ttsIdleUnloadSec = (try? c.decode(Int.self, forKey: .ttsIdleUnloadSec)) ?? d.ttsIdleUnloadSec
        self.sttBackend = Self.normalizeSTTBackend((try? c.decode(String.self, forKey: .sttBackend)) ?? d.sttBackend)
        self.sttHotwords = (try? c.decode([String].self, forKey: .sttHotwords)) ?? d.sttHotwords
        let rawSilence = (try? c.decode(Double.self, forKey: .sttSilenceTimeoutSec)) ?? d.sttSilenceTimeoutSec
        self.sttSilenceTimeoutSec = min(8.0, max(1.0, rawSilence > 0 ? rawSilence : d.sttSilenceTimeoutSec))
        let rawFinalize = (try? c.decode(Double.self, forKey: .sttFinalizeTimeoutSec)) ?? d.sttFinalizeTimeoutSec
        self.sttFinalizeTimeoutSec = min(3.0, max(0.4, rawFinalize > 0 ? rawFinalize : d.sttFinalizeTimeoutSec))
        self.speakerLockEnabled = (try? c.decode(Bool.self, forKey: .speakerLockEnabled)) ?? d.speakerLockEnabled
        self.speakerLockMode = Self.normalizeSpeakerLockMode(try? c.decode(String.self, forKey: .speakerLockMode))
        self.speakerGuestBypass = (try? c.decode(Bool.self, forKey: .speakerGuestBypass)) ?? d.speakerGuestBypass
        self.speakerGuestWakeEnabled = (try? c.decode(Bool.self, forKey: .speakerGuestWakeEnabled)) ?? d.speakerGuestWakeEnabled
        self.speakerGuestWakeWords = (try? c.decode([String].self, forKey: .speakerGuestWakeWords)) ?? d.speakerGuestWakeWords
        self.speakerOverlapSepEnabled = (try? c.decode(Bool.self, forKey: .speakerOverlapSepEnabled)) ?? d.speakerOverlapSepEnabled
        self.neuralVadEnabled = (try? c.decode(Bool.self, forKey: .neuralVadEnabled)) ?? d.neuralVadEnabled
        self.taskReportMode = (try? c.decode(String.self, forKey: .taskReportMode)) ?? d.taskReportMode
        self.jealousyEnabled = (try? c.decode(Bool.self, forKey: .jealousyEnabled)) ?? d.jealousyEnabled
        self.jealousyCooldownSec = (try? c.decode(Int.self, forKey: .jealousyCooldownSec)) ?? d.jealousyCooldownSec
        self.antiScreenshare = (try? c.decode(Bool.self, forKey: .antiScreenshare)) ?? d.antiScreenshare
        self.sceneBackground = (try? c.decode(Bool.self, forKey: .sceneBackground)) ?? d.sceneBackground
        self.autonomousLife = (try? c.decode(Bool.self, forKey: .autonomousLife)) ?? d.autonomousLife
        self.patrolEnabled = (try? c.decode(Bool.self, forKey: .patrolEnabled)) ?? d.patrolEnabled
        self.monitorPerfEnabled = (try? c.decode(Bool.self, forKey: .monitorPerfEnabled)) ?? d.monitorPerfEnabled
        self.monitorPowerEnabled = (try? c.decode(Bool.self, forKey: .monitorPowerEnabled)) ?? d.monitorPowerEnabled
        self.monitorNetworkEnabled = (try? c.decode(Bool.self, forKey: .monitorNetworkEnabled)) ?? d.monitorNetworkEnabled
        self.monitorWellnessEnabled = (try? c.decode(Bool.self, forKey: .monitorWellnessEnabled)) ?? d.monitorWellnessEnabled
        self.monitorSceneEnabled = (try? c.decode(Bool.self, forKey: .monitorSceneEnabled)) ?? d.monitorSceneEnabled
        self.monitorSoundEnabled = (try? c.decode(Bool.self, forKey: .monitorSoundEnabled)) ?? d.monitorSoundEnabled
        self.topPillMode = (try? c.decode(String.self, forKey: .topPillMode)) ?? d.topPillMode
        self.manualMood = (try? c.decode(String.self, forKey: .manualMood)) ?? d.manualMood
        self.bubblePosition = Self.normalizeBubblePosition(try? c.decode(String.self, forKey: .bubblePosition))
        self.fxLevel = Self.normalizeFxLevel(try? c.decode(String.self, forKey: .fxLevel))
        self.motionSpeed = Self.normalizeMotionSpeed(try? c.decode(String.self, forKey: .motionSpeed))
        self.hideOnFullscreenApps = (try? c.decode([String].self, forKey: .hideOnFullscreenApps)) ?? d.hideOnFullscreenApps
        self.approvalEnabled = (try? c.decode(Bool.self, forKey: .approvalEnabled)) ?? d.approvalEnabled
        self.approvalTimeoutSec = (try? c.decode(Int.self, forKey: .approvalTimeoutSec)) ?? d.approvalTimeoutSec
        self.highRiskTools = (try? c.decode([String].self, forKey: .highRiskTools)) ?? d.highRiskTools
        self.highRiskPatterns = (try? c.decode([String].self, forKey: .highRiskPatterns)) ?? d.highRiskPatterns
    }

    func idleMotion(for packId: String) -> PackIdleMotionConfig {
        return packIdleMotions[packId] ?? .default
    }

    func workMotionsOverride(for packId: String) -> [String]? {
        guard let list = packWorkMotions[packId], !list.isEmpty else { return nil }
        return list
    }

    func busyMotionsOverride(for packId: String) -> [String]? {
        guard let list = packBusyMotions[packId], !list.isEmpty else { return nil }
        return list
    }

    func motionPolicy(for packId: String) -> PackMotionPolicy {
        return packMotionPolicies[packId] ?? .default
    }

    func clipSpeedOverrides(for packId: String) -> [String: Double] {
        return packClipSpeeds[packId] ?? [:]
    }

    func signatureClipsOverride(for packId: String) -> [String]? {
        guard let list = packSignatureClips[packId], !list.isEmpty else { return nil }
        return list
    }
}

struct MoodPresetOption {
    let id: String
    let emoji: String
    let label: String
    let group: String

    static let all: [MoodPresetOption] = [
        // 工作与专注
        MoodPresetOption(id: "coding", emoji: "💻", label: "写代码中", group: "工作与专注"),
        MoodPresetOption(id: "focus", emoji: "🔥", label: "深度心流", group: "工作与专注"),
        MoodPresetOption(id: "debug", emoji: "🐛", label: "Debug 救火", group: "工作与专注"),
        MoodPresetOption(id: "ai_sprint", emoji: "⚡", label: "AI 狂飙中", group: "工作与专注"),
        MoodPresetOption(id: "dnd", emoji: "🤫", label: "开会勿扰", group: "工作与专注"),
        // 摸鱼与生活
        MoodPresetOption(id: "eating", emoji: "🍚", label: "干饭时间", group: "摸鱼与生活"),
        MoodPresetOption(id: "coffee", emoji: "☕", label: "咖啡续命", group: "摸鱼与生活"),
        MoodPresetOption(id: "music", emoji: "🎧", label: "听歌放松", group: "摸鱼与生活"),
        MoodPresetOption(id: "boba", emoji: "🧋", label: "奶茶续命", group: "摸鱼与生活"),
        MoodPresetOption(id: "late_night", emoji: "🌙", label: "深夜修仙", group: "摸鱼与生活"),
        // 情绪与陪伴
        MoodPresetOption(id: "happy", emoji: "✨", label: "心情超好", group: "情绪与陪伴"),
        MoodPresetOption(id: "need_pet", emoji: "🥺", label: "求摸摸头", group: "情绪与陪伴"),
        MoodPresetOption(id: "busy_grump", emoji: "💢", label: "勿cue", group: "情绪与陪伴"),
        MoodPresetOption(id: "sleepy", emoji: "💤", label: "犯困充电", group: "情绪与陪伴")
    ]

    static func displayLabel(for moodId: String, topPillMode: String) -> String {
        if topPillMode == "hidden" || moodId == "off" {
            return "已关闭"
        }
        if moodId.isEmpty {
            return "自动感知"
        }
        if let m = all.first(where: { $0.id == moodId }) {
            return "\(m.emoji) \(m.label)"
        }
        return "自动感知"
    }
}


struct CompanionModelOption: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let recommended: Bool

    static let defaultEffectiveModel = "gemini-helium-low"

    static let defaults: [CompanionModelOption] = [
        CompanionModelOption(
            id: "",
            label: "自动最快（推荐 · Gemini Helium Low）",
            recommended: true
        ),
        CompanionModelOption(
            id: "gemini-helium-low",
            label: "Gemini Helium (Low)",
            recommended: false
        )
    ]

    enum CodingKeys: String, CodingKey {
        case id, label, recommended
    }

    init(id: String, label: String, recommended: Bool = false) {
        self.id = id
        self.label = label
        self.recommended = recommended
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedId = ((try? c.decodeIfPresent(String.self, forKey: .id)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = decodedId
        let decodedLabel = ((try? c.decodeIfPresent(String.self, forKey: .label)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.label = decodedLabel.isEmpty ? (decodedId.isEmpty ? "自动最快（推荐）" : decodedId) : decodedLabel
        self.recommended = (try? c.decodeIfPresent(Bool.self, forKey: .recommended)) ?? false
    }
}

struct CompanionModelsResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let currentModel: String
    let effectiveModel: String
    let source: String
    let models: [CompanionModelOption]

    enum CodingKeys: String, CodingKey {
        case ok, currentModel, effectiveModel, source, models
    }

    init(
        ok: Bool = true,
        currentModel: String = "",
        effectiveModel: String = CompanionModelOption.defaultEffectiveModel,
        source: String = "",
        models: [CompanionModelOption] = CompanionModelOption.defaults
    ) {
        self.ok = ok
        self.currentModel = AppConfig.normalizeCompanionModel(currentModel)
        let normEffective = AppConfig.normalizeCompanionModel(effectiveModel)
        self.effectiveModel = normEffective.isEmpty ? CompanionModelOption.defaultEffectiveModel : normEffective
        self.source = source
        self.models = models
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decodeIfPresent(Bool.self, forKey: .ok)) ?? true
        self.currentModel = AppConfig.normalizeCompanionModel(
            try? c.decodeIfPresent(String.self, forKey: .currentModel)
        )
        let decodedEffective = AppConfig.normalizeCompanionModel(
            try? c.decodeIfPresent(String.self, forKey: .effectiveModel)
        )
        self.effectiveModel = decodedEffective.isEmpty ? CompanionModelOption.defaultEffectiveModel : decodedEffective
        self.source = ((try? c.decodeIfPresent(String.self, forKey: .source)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.models = (try? c.decodeIfPresent([CompanionModelOption].self, forKey: .models)) ?? []
    }
}

struct CompanionProfileNote: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let text: String
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, text, updatedAt
    }

    init(id: String, text: String, updatedAt: String = "") {
        self.id = id
        self.text = text
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = ((try? c.decodeIfPresent(String.self, forKey: .id)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.text = ((try? c.decodeIfPresent(String.self, forKey: .text)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.updatedAt = ((try? c.decodeIfPresent(String.self, forKey: .updatedAt)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct CompanionRecentTurn: Codable, Equatable, Sendable {
    let time: String
    let character: String?
    let user: String
    let assistant: String

    enum CodingKeys: String, CodingKey {
        case time, character, user, assistant
    }

    init(time: String = "", character: String? = nil, user: String = "", assistant: String = "") {
        self.time = time
        self.character = character
        self.user = user
        self.assistant = assistant
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.time = ((try? c.decodeIfPresent(String.self, forKey: .time)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawChar = (try? c.decodeIfPresent(String.self, forKey: .character))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.character = (rawChar?.isEmpty == false) ? rawChar : nil
        self.user = (try? c.decodeIfPresent(String.self, forKey: .user)) ?? ""
        self.assistant = (try? c.decodeIfPresent(String.self, forKey: .assistant)) ?? ""
    }
}

struct CompanionMemoryStatus: Codable, Equatable, Sendable {
    let ok: Bool
    let recentTurnsCount: Int
    let recentTurns: [CompanionRecentTurn]
    let profileNotes: [CompanionProfileNote]
    let knowledgeVaultAvailable: Bool
    let knowledgeVaultSource: String
    let knowledgeActiveCount: Int
    let lastKnowledgeRecallCount: Int
    let lastIdeContextWorkspace: String

    enum CodingKeys: String, CodingKey {
        case ok
        case recentTurnsCount
        case recentTurns
        case profileNotes
        case knowledgeVaultAvailable
        case knowledgeVaultSource
        case knowledgeActiveCount
        case lastKnowledgeRecallCount
        case lastIdeContextWorkspace
    }

    init(
        ok: Bool = true,
        recentTurnsCount: Int = 0,
        recentTurns: [CompanionRecentTurn] = [],
        profileNotes: [CompanionProfileNote] = [],
        knowledgeVaultAvailable: Bool = false,
        knowledgeVaultSource: String = "none",
        knowledgeActiveCount: Int = 0,
        lastKnowledgeRecallCount: Int = 0,
        lastIdeContextWorkspace: String = ""
    ) {
        self.ok = ok
        self.recentTurnsCount = max(0, recentTurnsCount)
        self.recentTurns = recentTurns
        self.profileNotes = profileNotes
        self.knowledgeVaultAvailable = knowledgeVaultAvailable
        self.knowledgeVaultSource = knowledgeVaultSource
        self.knowledgeActiveCount = max(0, knowledgeActiveCount)
        self.lastKnowledgeRecallCount = max(0, lastKnowledgeRecallCount)
        self.lastIdeContextWorkspace = lastIdeContextWorkspace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decodeIfPresent(Bool.self, forKey: .ok)) ?? true
        let decodedTurns = (try? c.decodeIfPresent([CompanionRecentTurn].self, forKey: .recentTurns)) ?? []
        self.recentTurns = decodedTurns
        let decodedCount = try? c.decodeIfPresent(Int.self, forKey: .recentTurnsCount)
        self.recentTurnsCount = max(0, decodedCount ?? decodedTurns.count)
        self.profileNotes = (try? c.decodeIfPresent([CompanionProfileNote].self, forKey: .profileNotes)) ?? []
        self.knowledgeVaultAvailable = (try? c.decodeIfPresent(Bool.self, forKey: .knowledgeVaultAvailable)) ?? false
        let rawSource = ((try? c.decodeIfPresent(String.self, forKey: .knowledgeVaultSource)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.knowledgeVaultSource = rawSource.isEmpty
            ? (self.knowledgeVaultAvailable ? "memloom_readonly" : "none")
            : rawSource
        self.knowledgeActiveCount = max(0, (try? c.decodeIfPresent(Int.self, forKey: .knowledgeActiveCount)) ?? 0)
        self.lastKnowledgeRecallCount = max(0, (try? c.decodeIfPresent(Int.self, forKey: .lastKnowledgeRecallCount)) ?? 0)
        self.lastIdeContextWorkspace = ((try? c.decodeIfPresent(String.self, forKey: .lastIdeContextWorkspace)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - JSON Helpers

enum JSONBridge {
    static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        return enc
    }()

    static let decoder: JSONDecoder = {
        let dec = JSONDecoder()
        return dec
    }()

    static func encodeToString<T: Encodable>(_ value: T) -> String? {
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func dictToJSONString(_ dict: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(dict),
              let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
