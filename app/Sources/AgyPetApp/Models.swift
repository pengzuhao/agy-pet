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
            description: "肉乎乎带闷鼻音的憨憨搞怪卡通少女女声，傻乎乎慢半拍超可爱",
            archetype: "moe",
            tags: ["憨憨女声", "闷鼻呆萌", "憨批豆包"],
            defaultSample: "老大老大，俺刚才想跟你说啥来着……全忘光光啦哦嚯嚯~",
            emoji: "🤤"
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

// MARK: - Daemon HTTP / SSE Models (DESIGN.md Section 4)

struct PackIdleMotionConfig: Codable, Equatable {
    var mode: String // "default" | "pinned" | "carousel"
    var pin: String?
    var clips: [String]?

    static let `default` = PackIdleMotionConfig(mode: "default", pin: nil, clips: nil)

    var normalizedMode: String {
        switch mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "pinned":
            if let p = pin?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                return "pinned"
            }
            return "default"
        case "carousel":
            if let list = clips, !list.isEmpty {
                return "carousel"
            }
            return "default"
        default:
            return "default"
        }
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = ["mode": normalizedMode]
        if let p = pin, !p.isEmpty { d["pin"] = p }
        if let list = clips, !list.isEmpty { d["clips"] = list }
        return d
    }
}

struct AppConfig: Codable, Equatable {
    var packId: String
    var runtimeMode: String
    var preferredAgent: String
    var packIdleMotions: [String: PackIdleMotionConfig]
    var packClipSpeeds: [String: [String: Double]]
    var packSignatureClips: [String: [String]]
    var scale: Double
    var bubbleScale: Double
    var bubbleScaleLinked: Bool
    var personaId: String
    var voiceId: String
    var userNickname: String
    var chatterLevel: String
    var autoMatchPackPersona: Bool
    var ttsEnabled: Bool
    var ttsIdleUnloadSec: Int
    var sttBackend: String
    var sttHotwords: [String]
    var sttSilenceTimeoutSec: Double
    var sttFinalizeTimeoutSec: Double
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
    var controlEnabled: Bool
    var controlPeekabooEnabled: Bool
    var controlPolicies: [String: String]
    var controlAppAllowlist: [String]
    var controlAppDenylist: [String]
    var controlDomainDenylist: [String]
    var controlMsgAutoSend: Bool
    var controlMsgRateLimitPerMin: Int

    static let defaultControlPolicies: [String: String] = [
        "open_app": "allow",
        "close_app": "confirm",
        "close_tab": "confirm",
        "open_url": "allow",
        "web_search": "allow",
        "send_message": "confirm",
        "desktop_read": "allow",
        "desktop_act": "confirm"
    ]

    static func normalizeRuntimeMode(_ raw: String?) -> String {
        switch (raw ?? "super").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "minimal", "lite", "eco", "no-voice": return "minimal"
        default: return "super"
        }
    }

    var isMinimalMode: Bool {
        return Self.normalizeRuntimeMode(runtimeMode) == "minimal"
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
        packClipSpeeds: [:],
        packSignatureClips: [:],
        scale: 1.0,
        bubbleScale: 1.0,
        bubbleScaleLinked: true,
        personaId: "genki_helper",
        voiceId: "mochi_moe",
        userNickname: "",
        chatterLevel: "normal",
        autoMatchPackPersona: true,
        ttsEnabled: true,
        ttsIdleUnloadSec: 180,
        sttBackend: STTBackendMode.qwen3ASR.rawValue,
        sttHotwords: AppConfig.defaultSTTHotwords,
        sttSilenceTimeoutSec: 2.8,
        sttFinalizeTimeoutSec: 1.2,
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
        ],
        controlEnabled: false,
        controlPeekabooEnabled: false,
        controlPolicies: AppConfig.defaultControlPolicies,
        controlAppAllowlist: [],
        controlAppDenylist: [],
        controlDomainDenylist: [],
        controlMsgAutoSend: false,
        controlMsgRateLimitPerMin: 6
    )

    init(
        packId: String,
        runtimeMode: String = "super",
        preferredAgent: String = "auto",
        packIdleMotions: [String: PackIdleMotionConfig] = [:],
        packClipSpeeds: [String: [String: Double]] = [:],
        packSignatureClips: [String: [String]] = [:],
        scale: Double,
        bubbleScale: Double,
        bubbleScaleLinked: Bool = true,
        personaId: String,
        voiceId: String,
        userNickname: String = "",
        chatterLevel: String = "normal",
        autoMatchPackPersona: Bool = true,
        ttsEnabled: Bool,
        ttsIdleUnloadSec: Int,
        sttBackend: String = STTBackendMode.qwen3ASR.rawValue,
        sttHotwords: [String] = AppConfig.defaultSTTHotwords,
        sttSilenceTimeoutSec: Double = 2.8,
        sttFinalizeTimeoutSec: Double = 1.2,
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
        highRiskPatterns: [String],
        controlEnabled: Bool = false,
        controlPeekabooEnabled: Bool = false,
        controlPolicies: [String: String] = AppConfig.defaultControlPolicies,
        controlAppAllowlist: [String] = [],
        controlAppDenylist: [String] = [],
        controlDomainDenylist: [String] = [],
        controlMsgAutoSend: Bool = false,
        controlMsgRateLimitPerMin: Int = 6
    ) {
        self.packId = packId
        self.runtimeMode = Self.normalizeRuntimeMode(runtimeMode)
        self.preferredAgent = Self.normalizePreferredAgent(preferredAgent)
        self.packIdleMotions = packIdleMotions
        self.packClipSpeeds = packClipSpeeds
        self.packSignatureClips = packSignatureClips
        self.scale = scale
        self.bubbleScale = bubbleScale
        self.bubbleScaleLinked = bubbleScaleLinked
        self.personaId = personaId
        self.voiceId = Self.normalizeVoiceId(voiceId)
        self.userNickname = userNickname
        self.chatterLevel = Self.normalizeChatterLevel(chatterLevel)
        self.autoMatchPackPersona = autoMatchPackPersona
        self.ttsEnabled = ttsEnabled
        self.ttsIdleUnloadSec = ttsIdleUnloadSec
        self.sttBackend = Self.normalizeSTTBackend(sttBackend)
        self.sttHotwords = sttHotwords
        self.sttSilenceTimeoutSec = min(8.0, max(1.0, sttSilenceTimeoutSec))
        self.sttFinalizeTimeoutSec = min(3.0, max(0.4, sttFinalizeTimeoutSec))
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
        self.controlEnabled = controlEnabled
        self.controlPeekabooEnabled = controlPeekabooEnabled
        self.controlPolicies = controlPolicies
        self.controlAppAllowlist = controlAppAllowlist
        self.controlAppDenylist = controlAppDenylist
        self.controlDomainDenylist = controlDomainDenylist
        self.controlMsgAutoSend = controlMsgAutoSend
        self.controlMsgRateLimitPerMin = max(1, min(30, controlMsgRateLimitPerMin))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppConfig.default
        self.packId = (try? c.decode(String.self, forKey: .packId)) ?? d.packId
        self.runtimeMode = Self.normalizeRuntimeMode(try? c.decode(String.self, forKey: .runtimeMode))
        self.preferredAgent = Self.normalizePreferredAgent(try? c.decode(String.self, forKey: .preferredAgent))
        self.packIdleMotions = (try? c.decode([String: PackIdleMotionConfig].self, forKey: .packIdleMotions)) ?? [:]
        self.packClipSpeeds = (try? c.decode([String: [String: Double]].self, forKey: .packClipSpeeds)) ?? [:]
        self.packSignatureClips = (try? c.decode([String: [String]].self, forKey: .packSignatureClips)) ?? [:]
        self.scale = ScalePreset.clamp((try? c.decode(Double.self, forKey: .scale)) ?? d.scale)
        self.bubbleScaleLinked = (try? c.decode(Bool.self, forKey: .bubbleScaleLinked)) ?? d.bubbleScaleLinked
        let rawBubbleScale = (try? c.decode(Double.self, forKey: .bubbleScale)) ?? (self.bubbleScaleLinked ? self.scale : d.bubbleScale)
        self.bubbleScale = ScalePreset.clampBubble(rawBubbleScale)
        self.personaId = (try? c.decode(String.self, forKey: .personaId)) ?? d.personaId
        self.voiceId = Self.normalizeVoiceId((try? c.decode(String.self, forKey: .voiceId)) ?? d.voiceId)
        self.userNickname = (try? c.decode(String.self, forKey: .userNickname)) ?? d.userNickname
        self.chatterLevel = Self.normalizeChatterLevel((try? c.decode(String.self, forKey: .chatterLevel)) ?? d.chatterLevel)
        self.autoMatchPackPersona = (try? c.decode(Bool.self, forKey: .autoMatchPackPersona)) ?? d.autoMatchPackPersona
        self.ttsEnabled = (try? c.decode(Bool.self, forKey: .ttsEnabled)) ?? d.ttsEnabled
        self.ttsIdleUnloadSec = (try? c.decode(Int.self, forKey: .ttsIdleUnloadSec)) ?? d.ttsIdleUnloadSec
        self.sttBackend = Self.normalizeSTTBackend((try? c.decode(String.self, forKey: .sttBackend)) ?? d.sttBackend)
        self.sttHotwords = (try? c.decode([String].self, forKey: .sttHotwords)) ?? d.sttHotwords
        let rawSilence = (try? c.decode(Double.self, forKey: .sttSilenceTimeoutSec)) ?? d.sttSilenceTimeoutSec
        self.sttSilenceTimeoutSec = min(8.0, max(1.0, rawSilence > 0 ? rawSilence : d.sttSilenceTimeoutSec))
        let rawFinalize = (try? c.decode(Double.self, forKey: .sttFinalizeTimeoutSec)) ?? d.sttFinalizeTimeoutSec
        self.sttFinalizeTimeoutSec = min(3.0, max(0.4, rawFinalize > 0 ? rawFinalize : d.sttFinalizeTimeoutSec))
        self.taskReportMode = (try? c.decode(String.self, forKey: .taskReportMode)) ?? d.taskReportMode
        self.jealousyEnabled = (try? c.decode(Bool.self, forKey: .jealousyEnabled)) ?? d.jealousyEnabled
        self.jealousyCooldownSec = (try? c.decode(Int.self, forKey: .jealousyCooldownSec)) ?? d.jealousyCooldownSec
        self.antiScreenshare = (try? c.decode(Bool.self, forKey: .antiScreenshare)) ?? d.antiScreenshare
        self.sceneBackground = (try? c.decode(Bool.self, forKey: .sceneBackground)) ?? d.sceneBackground
        self.autonomousLife = (try? c.decode(Bool.self, forKey: .autonomousLife)) ?? d.autonomousLife
        self.patrolEnabled = (try? c.decode(Bool.self, forKey: .patrolEnabled)) ?? d.patrolEnabled
        self.systemMonitorEnabled = (try? c.decode(Bool.self, forKey: .systemMonitorEnabled)) ?? d.systemMonitorEnabled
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
        self.controlEnabled = (try? c.decode(Bool.self, forKey: .controlEnabled)) ?? d.controlEnabled
        self.controlPeekabooEnabled = (try? c.decode(Bool.self, forKey: .controlPeekabooEnabled)) ?? d.controlPeekabooEnabled
        self.controlPolicies = (try? c.decode([String: String].self, forKey: .controlPolicies)) ?? d.controlPolicies
        self.controlAppAllowlist = (try? c.decode([String].self, forKey: .controlAppAllowlist)) ?? d.controlAppAllowlist
        self.controlAppDenylist = (try? c.decode([String].self, forKey: .controlAppDenylist)) ?? d.controlAppDenylist
        self.controlDomainDenylist = (try? c.decode([String].self, forKey: .controlDomainDenylist)) ?? d.controlDomainDenylist
        self.controlMsgAutoSend = (try? c.decode(Bool.self, forKey: .controlMsgAutoSend)) ?? d.controlMsgAutoSend
        let rawRate = (try? c.decode(Int.self, forKey: .controlMsgRateLimitPerMin)) ?? d.controlMsgRateLimitPerMin
        self.controlMsgRateLimitPerMin = max(1, min(30, rawRate > 0 ? rawRate : d.controlMsgRateLimitPerMin))
    }

    func idleMotion(for packId: String) -> PackIdleMotionConfig {
        return packIdleMotions[packId] ?? .default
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

struct BubbleAction: Codable, Equatable {
    let id: String
    let label: String
    let style: String?
    let kind: String
    let value: String?

    init(id: String, label: String, style: String? = "secondary", kind: String, value: String? = nil) {
        self.id = id
        self.label = label
        self.style = style
        self.kind = kind
        self.value = value
    }
}

struct BubblePayload: Codable, Equatable {
    let id: String
    let text: String
    let emotion: String
    let ttlMs: Int
    let kind: String
    let systemEvent: String?
    let category: String?
    let actions: [String]?
    let richActions: [BubbleAction]?

    enum CodingKeys: String, CodingKey {
        case id, text, emotion, ttlMs, kind, systemEvent, category, actions
    }

    init(
        id: String = UUID().uuidString,
        text: String,
        emotion: String = "neutral",
        ttlMs: Int = 5000,
        kind: String = "status",
        systemEvent: String? = nil,
        category: String? = nil,
        actions: [String]? = nil,
        richActions: [BubbleAction]? = nil
    ) {
        self.id = id
        self.text = text
        self.emotion = emotion
        self.ttlMs = ttlMs
        self.kind = kind
        self.systemEvent = systemEvent
        self.category = category
        self.actions = actions
        self.richActions = richActions
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.text = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.emotion = (try? c.decode(String.self, forKey: .emotion)) ?? "neutral"
        self.ttlMs = (try? c.decode(Int.self, forKey: .ttlMs)) ?? 5000
        self.kind = (try? c.decode(String.self, forKey: .kind)) ?? "status"
        self.systemEvent = try? c.decode(String.self, forKey: .systemEvent)
        self.category = try? c.decode(String.self, forKey: .category)

        if let strActions = try? c.decode([String].self, forKey: .actions) {
            self.actions = strActions
            self.richActions = nil
        } else if let objActions = try? c.decode([BubbleAction].self, forKey: .actions) {
            self.richActions = objActions
            self.actions = objActions.map { act in
                switch act.kind {
                case "processes", "top_procs": return "top_procs"
                case "snooze", "snooze_1h": return "snooze_1h"
                default: return act.kind
                }
            }
        } else {
            self.actions = nil
            self.richActions = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(text, forKey: .text)
        try c.encode(emotion, forKey: .emotion)
        try c.encode(ttlMs, forKey: .ttlMs)
        try c.encode(kind, forKey: .kind)
        try c.encodeIfPresent(systemEvent, forKey: .systemEvent)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(actions, forKey: .actions)
    }
}

struct ProcessStat: Codable, Equatable {
    let name: String
    let cpuPercent: Double
    let memPercent: Double
}

struct SystemMetrics: Codable, Equatable {
    var cpuPercent: Int
    var memoryPercent: Int
    var swapUsedMB: Int
    var thermalState: String        // nominal | fair | serious | critical
    var thermalLabel: String        // 正常 | 温热 | 发烫 | 过热降频
    var hasBattery: Bool
    var batteryPercent: Int
    var isCharging: Bool
    var isPluggedIn: Bool
    var isOnline: Bool
    var networkType: String         // wifi | wired | other | offline
    var inMeeting: Bool
    var meetingReason: String       // "" | "mic" | "camera" | "app"
    var audioPlaying: Bool
    var audioOutputName: String
    var headphonesConnected: Bool
    var displayCount: Int
    var externalDisplayConnected: Bool
    var activeScene: String         // coding_focus | music | video_chill | meeting | browser | chat | idle
    var activeAppName: String
    var mood: String                // normal | overheat | mem_stress | low_battery | charging | offline | meeting | music | wellness
    var badges: [String]            // e.g. ["meeting", "overheat", "low_battery", "offline", "music"]
    var topProcesses: [ProcessStat]
    var activeMinutes: Int
    var updatedAt: String

    static let initial = SystemMetrics(
        cpuPercent: 0,
        memoryPercent: 0,
        swapUsedMB: 0,
        thermalState: "nominal",
        thermalLabel: "正常",
        hasBattery: false,
        batteryPercent: 100,
        isCharging: false,
        isPluggedIn: true,
        isOnline: true,
        networkType: "wifi",
        inMeeting: false,
        meetingReason: "",
        audioPlaying: false,
        audioOutputName: "",
        headphonesConnected: false,
        displayCount: 1,
        externalDisplayConnected: false,
        activeScene: "idle",
        activeAppName: "",
        mood: "normal",
        badges: [],
        topProcesses: [],
        activeMinutes: 0,
        updatedAt: ""
    )
}

struct SystemEventResponse: Codable {
    let ok: Bool
    let eventType: String?
    let state: String?
    let mood: String?
    let effect: String?
    let bubble: BubblePayload?
    let cue: String?
    let suppressed: Bool?
    let reason: String?
}

struct ApprovalRequest: Codable, Equatable {
    let requestId: String
    let agentId: String?
    let agentName: String?
    let toolName: String
    let summary: String
    let command: String
    let timeoutSec: Int
    let conversationId: String?

    var isComputerControl: Bool {
        return agentId == "mac_control" || toolName.hasPrefix("control_")
    }

    init(
        requestId: String,
        toolName: String,
        summary: String,
        command: String,
        timeoutSec: Int = 30,
        conversationId: String? = nil,
        agentId: String? = nil,
        agentName: String? = nil
    ) {
        self.requestId = requestId
        self.agentId = agentId
        self.agentName = agentName
        self.toolName = toolName
        self.summary = summary
        self.command = command
        self.timeoutSec = timeoutSec
        self.conversationId = conversationId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.requestId = (try? c.decode(String.self, forKey: .requestId)) ?? UUID().uuidString
        self.agentId = try? c.decode(String.self, forKey: .agentId)
        self.agentName = try? c.decode(String.self, forKey: .agentName)
        self.toolName = (try? c.decode(String.self, forKey: .toolName)) ?? "run_command"
        self.summary = (try? c.decode(String.self, forKey: .summary)) ?? "高风险命令请求"
        self.command = (try? c.decode(String.self, forKey: .command)) ?? ""
        self.timeoutSec = (try? c.decode(Int.self, forKey: .timeoutSec)) ?? 30
        self.conversationId = try? c.decode(String.self, forKey: .conversationId)
    }
}

struct ApprovalResolved: Codable, Equatable {
    let requestId: String
    let decision: String
}

struct AudioPlayEvent: Codable, Equatable {
    let id: String
    let url: String
    let cue: String?
    let text: String?
    let emotion: String?
    let interrupt: Bool

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.url = (try? c.decode(String.self, forKey: .url)) ?? ""
        self.cue = try? c.decode(String.self, forKey: .cue)
        self.text = try? c.decode(String.self, forKey: .text)
        self.emotion = try? c.decode(String.self, forKey: .emotion)
        self.interrupt = (try? c.decode(Bool.self, forKey: .interrupt)) ?? false
    }
}

struct AudioStopEvent: Codable, Equatable {
    let reason: String?
}

enum ChatModePhase: String, Codable, Equatable {
    case off
    case listening
    case thinking
    case speaking
    case paused
}

struct VoiceTurnDoneEvent: Codable, Equatable {
    let gen: UInt64
    let hasAudio: Bool
    let route: String

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.gen = (try? c.decode(UInt64.self, forKey: .gen)) ?? 0
        self.hasAudio = (try? c.decode(Bool.self, forKey: .hasAudio)) ?? false
        self.route = (try? c.decode(String.self, forKey: .route)) ?? ""
    }
}

struct QuotaItem: Codable, Equatable {
    let group: String?
    let label: String
    let percent: Double
    let resetAt: String?
    let resetTimestamp: String?
    let resetIn: String?

    init(
        label: String,
        percent: Double,
        resetAt: String? = nil,
        group: String? = nil,
        resetTimestamp: String? = nil,
        resetIn: String? = nil
    ) {
        self.group = group
        self.label = label
        self.percent = percent
        self.resetAt = resetAt
        self.resetTimestamp = resetTimestamp
        self.resetIn = resetIn
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.group = try? c.decode(String.self, forKey: .group)
        self.label = (try? c.decode(String.self, forKey: .label)) ?? "配额"
        if let d = try? c.decode(Double.self, forKey: .percent) {
            self.percent = d
        } else if let i = try? c.decode(Int.self, forKey: .percent) {
            self.percent = Double(i)
        } else {
            self.percent = 0
        }
        self.resetAt = try? c.decode(String.self, forKey: .resetAt)
        self.resetTimestamp = try? c.decode(String.self, forKey: .resetTimestamp)
        self.resetIn = try? c.decode(String.self, forKey: .resetIn)
    }
}

struct ActiveSessionInfo: Codable, Equatable {
    let conversationId: String
    let modelName: String?
    let cwd: String?
    let lastTool: String?
    let lastUserInput: String?
    let approvalSummary: String?
    let status: String
    let startedAt: String?
    let updatedAt: String?
}

struct CompletedTaskInfo: Codable, Equatable {
    let conversationId: String
    let summary: String
    let status: String
    let completedAt: String?
    let durationSec: Int?
}

struct MotionPlayEvent: Codable, Equatable {
    let clip: String
    let label: String?
    let packId: String?
}

struct QuotaData: Codable, Equatable {
    let updatedAt: String
    let summary: String
    let items: [QuotaItem]

    init(updatedAt: String, summary: String, items: [QuotaItem]) {
        self.updatedAt = updatedAt
        self.summary = summary
        self.items = items
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.updatedAt = (try? c.decode(String.self, forKey: .updatedAt)) ?? ""
        self.summary = (try? c.decode(String.self, forKey: .summary)) ?? "未知"
        self.items = (try? c.decode([QuotaItem].self, forKey: .items)) ?? []
    }
}

struct DaemonStateSnapshot: Codable {
    let state: String
    let bubble: BubblePayload?
    let approval: ApprovalRequest?
    let quota: QuotaData?
    let activeSessions: [ActiveSessionInfo]?
    let pendingApprovals: Int?
    let completedTasks: [CompletedTaskInfo]?
    let config: AppConfig?
    let showcaseActive: Bool?
    let showcaseStep: Int?
    let showcaseTotal: Int?
    let snoozedCategoryNames: [String]?

    enum CodingKeys: String, CodingKey {
        case state, bubble, approval, quota, activeSessions, pendingApprovals, completedTasks, config
        case showcaseActive, showcaseStep, showcaseTotal, snoozedCategories
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.state = (try? c.decode(String.self, forKey: .state)) ?? "idle"
        self.bubble = try? c.decode(BubblePayload.self, forKey: .bubble)
        self.approval = try? c.decode(ApprovalRequest.self, forKey: .approval)
        self.quota = try? c.decode(QuotaData.self, forKey: .quota)
        self.activeSessions = try? c.decode([ActiveSessionInfo].self, forKey: .activeSessions)
        self.pendingApprovals = try? c.decode(Int.self, forKey: .pendingApprovals)
        self.completedTasks = try? c.decode([CompletedTaskInfo].self, forKey: .completedTasks)
        self.config = try? c.decode(AppConfig.self, forKey: .config)
        self.showcaseActive = try? c.decode(Bool.self, forKey: .showcaseActive)
        self.showcaseStep = try? c.decode(Int.self, forKey: .showcaseStep)
        self.showcaseTotal = try? c.decode(Int.self, forKey: .showcaseTotal)
        if let arr = try? c.decode([String].self, forKey: .snoozedCategories) {
            self.snoozedCategoryNames = arr
        } else if let strMap = try? c.decode([String: String].self, forKey: .snoozedCategories) {
            self.snoozedCategoryNames = Array(strMap.keys)
        } else if let numMap = try? c.decode([String: Double].self, forKey: .snoozedCategories) {
            self.snoozedCategoryNames = Array(numMap.keys)
        } else {
            self.snoozedCategoryNames = nil
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(state, forKey: .state)
        try c.encodeIfPresent(bubble, forKey: .bubble)
        try c.encodeIfPresent(approval, forKey: .approval)
        try c.encodeIfPresent(quota, forKey: .quota)
        try c.encodeIfPresent(activeSessions, forKey: .activeSessions)
        try c.encodeIfPresent(pendingApprovals, forKey: .pendingApprovals)
        try c.encodeIfPresent(completedTasks, forKey: .completedTasks)
        try c.encodeIfPresent(config, forKey: .config)
        try c.encodeIfPresent(showcaseActive, forKey: .showcaseActive)
        try c.encodeIfPresent(showcaseStep, forKey: .showcaseStep)
        try c.encodeIfPresent(showcaseTotal, forKey: .showcaseTotal)
        try c.encodeIfPresent(snoozedCategoryNames, forKey: .snoozedCategories)
    }
}

struct Import3DPackResponse: Codable {
    let ok: Bool
    let pack: PackInfo?
    let error: String?

    init(ok: Bool, pack: PackInfo? = nil, error: String? = nil) {
        self.ok = ok
        self.pack = pack
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        self.pack = try? c.decode(PackInfo.self, forKey: .pack)
        self.error = try? c.decode(String.self, forKey: .error)
    }
}

struct ShowcaseResponse: Codable {
    let ok: Bool
    let showcaseActive: Bool?
    let totalSteps: Int?
    let stepMs: Int?
    let state: String?
    let suppressed: Bool?
    let reason: String?
}

struct HealthResponse: Codable {
    let ok: Bool
    let version: String?
    let lsConnected: Bool?
    let ttsStatus: String?
    let runtimeMode: String?
}

struct VoiceInputResponse: Codable {
    let ok: Bool
    let route: String?
    let conversationId: String?
}

struct VoiceTranscribeResponse: Codable {
    let ok: Bool
    let text: String
    let backend: String?
    let durationSec: Double?
    let latencyMs: Int?
    let language: String?
    let emotion: String?
}

struct PackStateAsset: Codable {
    let asset: String
    let frames: [String]?
    let fps: Double?
    let blink: String?
    let mode: String?
    let type: String?
    let motion: String?

    enum CodingKeys: String, CodingKey {
        case asset, file, frames, fps, blink, mode, type, motion
    }

    init(
        asset: String,
        frames: [String]? = nil,
        fps: Double? = nil,
        blink: String? = nil,
        mode: String? = nil,
        type: String? = nil,
        motion: String? = nil
    ) {
        self.asset = asset
        self.frames = frames
        self.fps = fps
        self.blink = blink
        self.mode = mode
        self.type = type
        self.motion = motion
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let str = try? single.decode(String.self) {
            self.asset = str
            self.frames = nil
            self.fps = nil
            self.blink = nil
            self.mode = nil
            let ext = URL(fileURLWithPath: str).pathExtension.lowercased()
            self.type = (ext == "mov" || ext == "webm" || ext == "mp4") ? "video" : "image"
            self.motion = nil
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedFrames = try? c.decode([String].self, forKey: .frames)
        let resolved = (try? c.decode(String.self, forKey: .asset))
            ?? (try? c.decode(String.self, forKey: .file))
            ?? decodedFrames?.first
            ?? ""
        self.asset = resolved
        self.frames = decodedFrames
        self.fps = try? c.decode(Double.self, forKey: .fps)
        self.blink = try? c.decode(String.self, forKey: .blink)
        self.mode = try? c.decode(String.self, forKey: .mode)
        if let t = try? c.decode(String.self, forKey: .type), !t.isEmpty {
            self.type = t
        } else {
            let ext = URL(fileURLWithPath: resolved).pathExtension.lowercased()
            self.type = (ext == "mov" || ext == "webm" || ext == "mp4") ? "video" : "image"
        }
        self.motion = try? c.decode(String.self, forKey: .motion)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(asset, forKey: .asset)
        try c.encodeIfPresent(frames, forKey: .frames)
        try c.encodeIfPresent(fps, forKey: .fps)
        try c.encodeIfPresent(blink, forKey: .blink)
        try c.encodeIfPresent(mode, forKey: .mode)
        try c.encodeIfPresent(type, forKey: .type)
        try c.encodeIfPresent(motion, forKey: .motion)
    }
}

struct PackBaseSize: Codable {
    let width: Double
    let height: Double
}

struct PackAnchor: Codable {
    let bubbleOffsetY: Double?
}

struct PackIdleThought: Codable, Equatable {
    let icon: String
    let text: String
    let prop: String?

    init(icon: String, text: String, prop: String? = nil) {
        self.icon = icon
        self.text = text
        self.prop = prop
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.icon = (try? c.decode(String.self, forKey: .icon)) ?? "💭"
        self.text = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.prop = try? c.decode(String.self, forKey: .prop)
    }
}

struct PackFraming: Codable, Equatable {
    var scale: Double?
    var offsetY: Double?
    var cameraZ: Double?
    var lookAtY: Double?
    var fov: Double?

    init(
        scale: Double? = nil,
        offsetY: Double? = nil,
        cameraZ: Double? = nil,
        lookAtY: Double? = nil,
        fov: Double? = nil
    ) {
        self.scale = scale
        self.offsetY = offsetY
        self.cameraZ = cameraZ
        self.lookAtY = lookAtY
        self.fov = fov
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.scale = try? c.decode(Double.self, forKey: .scale)
        self.offsetY = try? c.decode(Double.self, forKey: .offsetY)
        self.cameraZ = try? c.decode(Double.self, forKey: .cameraZ)
        self.lookAtY = try? c.decode(Double.self, forKey: .lookAtY)
        self.fov = try? c.decode(Double.self, forKey: .fov)
    }
}

struct PackCustomization: Codable, Equatable {
    var proportionPreset: String?
    var hairTint: String?
    var eyeLeftTint: String?
    var eyeRightTint: String?
    var accessories: [String]?
    var lightingPreset: String?

    init(
        proportionPreset: String? = nil,
        hairTint: String? = nil,
        eyeLeftTint: String? = nil,
        eyeRightTint: String? = nil,
        accessories: [String]? = nil,
        lightingPreset: String? = nil
    ) {
        self.proportionPreset = proportionPreset
        self.hairTint = hairTint
        self.eyeLeftTint = eyeLeftTint
        self.eyeRightTint = eyeRightTint
        self.accessories = accessories
        self.lightingPreset = lightingPreset
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.proportionPreset = try? c.decode(String.self, forKey: .proportionPreset)
        self.hairTint = try? c.decode(String.self, forKey: .hairTint)
        self.eyeLeftTint = try? c.decode(String.self, forKey: .eyeLeftTint)
        self.eyeRightTint = try? c.decode(String.self, forKey: .eyeRightTint)
        self.accessories = try? c.decode([String].self, forKey: .accessories)
        self.lightingPreset = try? c.decode(String.self, forKey: .lightingPreset)
    }
}

private struct DynamicStringCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

struct PackMotionItem: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let emoji: String?
    let category: String?
}

struct PackInfo: Codable, Identifiable {
    let id: String
    let name: String
    let selfName: String?
    let characterBio: String?
    let engine: String?
    let model: String?
    let modelUrl: String?
    let textureSource: String?
    let flipTextureY: Bool?
    let companionProp: String?
    let framing: PackFraming?
    let customization: PackCustomization?
    let animations: [String: [String]]?
    let dailyIdlePool: [String]?
    let motionCatalog: [PackMotionItem]?
    let videos: [String: String]?
    let clipSpeeds: [String: Double]?
    let switchExitLines: [String]?
    let switchEnterLines: [String]?
    let archetype: String?
    let recommendedPersonaId: String?
    let recommendedVoiceId: String?
    let idleThoughts: [PackIdleThought]?
    let tagline: String?
    let emoji: String?
    let category: String?
    let tags: [String]?
    let accent: [String]?
    let author: String?
    let defaultScale: Double?
    let baseSize: PackBaseSize?
    let anchor: PackAnchor?
    let states: [String: PackStateAsset]?
    let previewUrl: String?

    enum CodingKeys: String, CodingKey {
        case id, name, selfName, characterBio, engine, model, modelUrl
        case textureSource, flipTextureY, companionProp
        case framing, customization, animations, dailyIdlePool, motionCatalog, videos, clipSpeeds, switchExitLines, switchEnterLines, archetype
        case recommendedPersonaId, recommendedVoiceId, idleThoughts
        case tagline, emoji, category, tags, accent, author
        case defaultScale, baseSize, anchor, states, previewUrl
    }

    init(
        id: String,
        name: String,
        selfName: String? = nil,
        characterBio: String? = nil,
        engine: String?,
        model: String? = nil,
        modelUrl: String? = nil,
        textureSource: String? = nil,
        flipTextureY: Bool? = nil,
        companionProp: String? = nil,
        framing: PackFraming? = nil,
        customization: PackCustomization? = nil,
        animations: [String: [String]]? = nil,
        dailyIdlePool: [String]? = nil,
        motionCatalog: [PackMotionItem]? = nil,
        videos: [String: String]? = nil,
        clipSpeeds: [String: Double]? = nil,
        switchExitLines: [String]? = nil,
        switchEnterLines: [String]? = nil,
        archetype: String? = nil,
        recommendedPersonaId: String? = nil,
        recommendedVoiceId: String? = nil,
        idleThoughts: [PackIdleThought]? = nil,
        tagline: String?,
        emoji: String?,
        category: String?,
        tags: [String]?,
        accent: [String]?,
        author: String?,
        defaultScale: Double?,
        baseSize: PackBaseSize?,
        anchor: PackAnchor?,
        states: [String: PackStateAsset]?,
        previewUrl: String?
    ) {
        self.id = id
        self.name = name
        self.selfName = selfName
        self.characterBio = characterBio
        self.engine = engine
        self.model = model ?? modelUrl
        self.modelUrl = modelUrl ?? model
        self.textureSource = textureSource
        self.flipTextureY = flipTextureY
        self.companionProp = companionProp
        self.framing = framing
        self.customization = customization
        self.animations = animations
        self.dailyIdlePool = dailyIdlePool
        self.motionCatalog = motionCatalog
        self.videos = videos
        self.clipSpeeds = clipSpeeds
        self.switchExitLines = switchExitLines
        self.switchEnterLines = switchEnterLines
        self.archetype = archetype
        self.recommendedPersonaId = recommendedPersonaId
        self.recommendedVoiceId = recommendedVoiceId
        self.idleThoughts = idleThoughts
        self.tagline = tagline
        self.emoji = emoji
        self.category = category
        self.tags = tags
        self.accent = accent
        self.author = author
        self.defaultScale = defaultScale
        self.baseSize = baseSize
        self.anchor = anchor
        self.states = states
        self.previewUrl = previewUrl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let fallback = PackInfo.defaults.first { $0.id == id }
        self.id = id
        self.name = (try? c.decode(String.self, forKey: .name)) ?? fallback?.name ?? id
        self.selfName = (try? c.decode(String.self, forKey: .selfName)) ?? fallback?.selfName
        self.characterBio = (try? c.decode(String.self, forKey: .characterBio)) ?? fallback?.characterBio
        self.engine = (try? c.decode(String.self, forKey: .engine)) ?? fallback?.engine
        let decodedModel = try? c.decode(String.self, forKey: .model)
        let decodedModelUrl = try? c.decode(String.self, forKey: .modelUrl)
        self.model = decodedModel ?? decodedModelUrl ?? fallback?.model
        self.modelUrl = decodedModelUrl ?? decodedModel ?? fallback?.modelUrl
        self.textureSource = (try? c.decode(String.self, forKey: .textureSource)) ?? fallback?.textureSource
        self.flipTextureY = (try? c.decode(Bool.self, forKey: .flipTextureY)) ?? fallback?.flipTextureY
        self.companionProp = (try? c.decode(String.self, forKey: .companionProp)) ?? fallback?.companionProp
        self.framing = (try? c.decode(PackFraming.self, forKey: .framing)) ?? fallback?.framing
        self.customization = (try? c.decode(PackCustomization.self, forKey: .customization)) ?? fallback?.customization

        if let animMap = try? c.decode([String: [String]].self, forKey: .animations) {
            self.animations = animMap
        } else if let animContainer = try? c.nestedContainer(keyedBy: DynamicStringCodingKey.self, forKey: .animations) {
            var parsed: [String: [String]] = [:]
            for key in animContainer.allKeys {
                if let list = try? animContainer.decode([String].self, forKey: key) {
                    parsed[key.stringValue] = list
                } else if let single = try? animContainer.decode(String.self, forKey: key), !single.isEmpty {
                    parsed[key.stringValue] = [single]
                }
            }
            self.animations = parsed.isEmpty ? fallback?.animations : parsed
        } else {
            self.animations = fallback?.animations
        }

        self.dailyIdlePool = (try? c.decode([String].self, forKey: .dailyIdlePool)) ?? fallback?.dailyIdlePool
        self.motionCatalog = (try? c.decode([PackMotionItem].self, forKey: .motionCatalog)) ?? fallback?.motionCatalog
        self.videos = (try? c.decode([String: String].self, forKey: .videos)) ?? fallback?.videos
        self.clipSpeeds = (try? c.decode([String: Double].self, forKey: .clipSpeeds)) ?? fallback?.clipSpeeds
        self.switchExitLines = (try? c.decode([String].self, forKey: .switchExitLines)) ?? fallback?.switchExitLines
        self.switchEnterLines = (try? c.decode([String].self, forKey: .switchEnterLines)) ?? fallback?.switchEnterLines
        self.archetype = (try? c.decode(String.self, forKey: .archetype)) ?? fallback?.archetype
        self.recommendedPersonaId = (try? c.decode(String.self, forKey: .recommendedPersonaId)) ?? fallback?.recommendedPersonaId
        let rawRecVoice = (try? c.decode(String.self, forKey: .recommendedVoiceId)) ?? fallback?.recommendedVoiceId
        self.recommendedVoiceId = rawRecVoice.map { AppConfig.normalizeVoiceId($0) }
        self.idleThoughts = (try? c.decode([PackIdleThought].self, forKey: .idleThoughts)) ?? fallback?.idleThoughts
        self.tagline = (try? c.decode(String.self, forKey: .tagline)) ?? fallback?.tagline
        self.emoji = (try? c.decode(String.self, forKey: .emoji)) ?? fallback?.emoji
        self.category = (try? c.decode(String.self, forKey: .category)) ?? fallback?.category
        self.tags = (try? c.decode([String].self, forKey: .tags)) ?? fallback?.tags
        self.accent = (try? c.decode([String].self, forKey: .accent)) ?? fallback?.accent
        self.author = (try? c.decode(String.self, forKey: .author)) ?? fallback?.author
        self.defaultScale = (try? c.decode(Double.self, forKey: .defaultScale)) ?? fallback?.defaultScale
        self.baseSize = (try? c.decode(PackBaseSize.self, forKey: .baseSize)) ?? fallback?.baseSize
        self.anchor = (try? c.decode(PackAnchor.self, forKey: .anchor)) ?? fallback?.anchor
        self.states = try? c.decode([String: PackStateAsset].self, forKey: .states)
        self.previewUrl = (try? c.decode(String.self, forKey: .previewUrl)) ?? fallback?.previewUrl
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encodeIfPresent(selfName, forKey: .selfName)
        try c.encodeIfPresent(characterBio, forKey: .characterBio)
        try c.encodeIfPresent(engine, forKey: .engine)
        try c.encodeIfPresent(model, forKey: .model)
        try c.encodeIfPresent(modelUrl, forKey: .modelUrl)
        try c.encodeIfPresent(textureSource, forKey: .textureSource)
        try c.encodeIfPresent(flipTextureY, forKey: .flipTextureY)
        try c.encodeIfPresent(companionProp, forKey: .companionProp)
        try c.encodeIfPresent(framing, forKey: .framing)
        try c.encodeIfPresent(customization, forKey: .customization)
        try c.encodeIfPresent(animations, forKey: .animations)
        try c.encodeIfPresent(dailyIdlePool, forKey: .dailyIdlePool)
        try c.encodeIfPresent(motionCatalog, forKey: .motionCatalog)
        try c.encodeIfPresent(videos, forKey: .videos)
        try c.encodeIfPresent(clipSpeeds, forKey: .clipSpeeds)
        try c.encodeIfPresent(switchExitLines, forKey: .switchExitLines)
        try c.encodeIfPresent(switchEnterLines, forKey: .switchEnterLines)
        try c.encodeIfPresent(archetype, forKey: .archetype)
        try c.encodeIfPresent(recommendedPersonaId, forKey: .recommendedPersonaId)
        try c.encodeIfPresent(recommendedVoiceId, forKey: .recommendedVoiceId)
        try c.encodeIfPresent(idleThoughts, forKey: .idleThoughts)
        try c.encodeIfPresent(tagline, forKey: .tagline)
        try c.encodeIfPresent(emoji, forKey: .emoji)
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(tags, forKey: .tags)
        try c.encodeIfPresent(accent, forKey: .accent)
        try c.encodeIfPresent(author, forKey: .author)
        try c.encodeIfPresent(defaultScale, forKey: .defaultScale)
        try c.encodeIfPresent(baseSize, forKey: .baseSize)
        try c.encodeIfPresent(anchor, forKey: .anchor)
        try c.encodeIfPresent(states, forKey: .states)
        try c.encodeIfPresent(previewUrl, forKey: .previewUrl)
    }

    var resolvedSelfName: String {
        if let s = selfName?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        switch id {
        case "dafeiyu": return "大肥鱼"
        case "gemini-chan": return "Gemini 娘"
        case "doubao-hanpi": return "憨批豆包"
        case "claude-ojou": return "Claude 大小姐"
        case "doujie-heisi": return "美女豆姐"
        case "gpt-dragon": return "GPT 大小姐"
        case "gemini-violet": return "Gemini 娘"
        case "qwen-chan": return "千问娘"
        case "grok-chan": return "Grok 娘"
        default: return name
        }
    }

    var resolvedArchetype: String {
        if let a = archetype, !a.isEmpty { return a.lowercased() }
        switch id {
        case "dafeiyu", "gemini-chan", "gemini-violet", "qwen-chan": return "moe"
        case "doubao-hanpi": return "genki"
        default: return "ojou"
        }
    }

    var is3DModel: Bool {
        let eng = (engine ?? "").lowercased()
        if eng == "video" { return false }
        if eng == "vrm" || eng == "glb" || eng == "fbx" || eng == "3d" { return true }
        let mdl = (model ?? modelUrl ?? "").lowercased()
        return mdl.hasSuffix(".vrm") || mdl.hasSuffix(".glb") || mdl.hasSuffix(".fbx")
    }

    var engineBadge: String {
        let eng = (engine ?? "sprite").lowercased()
        if eng == "video" { return "电影级动作" }
        if is3DModel { return "3D VRM" }
        switch eng {
        case "live2d": return "Live2D"
        default: return "2D灵动"
        }
    }

    static let fallback = PackInfo(
        id: "dafeiyu",
        name: "大肥鱼 · 干饭 DeepSeek",
        selfName: "大肥鱼",
        characterBio: "怀抱巨型电饭煲的软萌蓝鲸女仆大肥鱼，最爱干饭和陪写代码",
        engine: "video",
        customization: PackCustomization(
            proportionPreset: "chibi",
            accessories: ["rice_cooker", "whale_tail", "maid_headband"],
            lightingPreset: "soft_pastel"
        ),
        archetype: "moe",
        recommendedPersonaId: "genki_helper",
        recommendedVoiceId: "mochi_moe",
        idleThoughts: [
            PackIdleThought(icon: "🍚", text: "米饭焖好啦，写完这行一起干饭吧~", prop: "steam"),
            PackIdleThought(icon: "🍜", text: "热腾腾的拉面永远最治愈！", prop: "ramen"),
            PackIdleThought(icon: "🧋", text: "三分糖去冰奶茶，续命快乐水~", prop: "boba")
        ],
        tagline: "电影级动作软萌蓝鲸女仆大肥鱼：硬件解码真动作、干饭陪伴与贴边偷看",
        emoji: "🐋",
        category: "电影级动作",
        tags: ["电影级动作", "大肥鱼", "极致萌"],
        accent: ["#3B82F6", "#93C5FD"],
        author: "agy-pet",
        defaultScale: 1.0,
        baseSize: PackBaseSize(width: 220, height: 220),
        anchor: PackAnchor(bubbleOffsetY: -12),
        states: nil,
        previewUrl: "/packs/dafeiyu/preview.png"
    )

    static let defaults: [PackInfo] = [
        fallback,
        PackInfo(
            id: "doujie-heisi",
            name: "美女豆姐 · 御姐豆包",
            selfName: "美女豆姐",
            characterBio: "从容优雅的红围巾黑丝御姐，温柔体贴又带点成熟反差感",
            engine: "video",
            customization: PackCustomization(
                proportionPreset: "tall_queen",
                accessories: ["red_scarf"],
                lightingPreset: "warm_anime"
            ),
            archetype: "ojou",
            recommendedPersonaId: "gentle_sister",
            recommendedVoiceId: "lazy_oneesan",
            idleThoughts: [
                PackIdleThought(icon: "☕", text: "先喝口热咖啡，别把脖子坐僵啦~", prop: "coffee"),
                PackIdleThought(icon: "🎧", text: "放首轻音乐，慢慢把需求理顺吧", prop: "music"),
                PackIdleThought(icon: "📖", text: "我在旁边静静看着你写代码哦", prop: "book")
            ],
            tagline: "电影级动作红围巾黑丝御姐：优雅日常动作陪伴与贴边偷看",
            emoji: "🧣",
            category: "电影级动作",
            tags: ["电影级动作", "美女豆姐", "御姐"],
            accent: ["#DC2626", "#FB7185"],
            author: "agy-pet",
            defaultScale: 1.0,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/doujie-heisi/preview.png"
        ),
        PackInfo(
            id: "claude-ojou",
            name: "Claude 大小姐",
            selfName: "Claude 大小姐",
            characterBio: "怀抱金向日葵精装典籍的焦糖橙发维多利亚蕾丝大小姐，优雅嘴硬但关键时刻绝对可靠",
            engine: "video",
            customization: PackCustomization(
                proportionPreset: "standard",
                accessories: ["sunflower_pin"],
                lightingPreset: "warm_anime"
            ),
            archetype: "ojou",
            recommendedPersonaId: "tsundere_cat",
            recommendedVoiceId: "ojou_tsun",
            idleThoughts: [
                PackIdleThought(icon: "☕", text: "下午茶时间，本小姐准你休息三分钟", prop: "coffee"),
                PackIdleThought(icon: "📖", text: "这段架构还算优雅，勉强给个好评", prop: "book"),
                PackIdleThought(icon: "✨", text: "哼，才不是在偷偷关心你的进度呢", prop: "stars")
            ],
            tagline: "电影级动作铜橘长发维多利亚宫廷大小姐：向日葵典籍与优雅陪伴",
            emoji: "🌻",
            category: "电影级动作",
            tags: ["电影级动作", "Claude", "御姐"],
            accent: ["#F59E0B", "#FB923C"],
            author: "agy-pet",
            defaultScale: 1.0,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/claude-ojou/preview.png"
        ),
        PackInfo(
            id: "gpt-dragon",
            name: "GPT 大小姐 · 白龙女王",
            selfName: "GPT 大小姐",
            characterBio: "银发龙角双龙翼的高冷白龙女王 GPT 大小姐，冷静克制但对你的工程质量极其上心",
            engine: "video",
            customization: PackCustomization(
                proportionPreset: "tall_queen",
                accessories: ["dragon_horns", "dragon_wings", "dragon_tail"],
                lightingPreset: "cool_cel"
            ),
            archetype: "ojou",
            recommendedPersonaId: "kuudere_senpai",
            recommendedVoiceId: "cool_queen",
            idleThoughts: [
                PackIdleThought(icon: "✦", text: "……星轨平稳，今天不会出线上事故", prop: "stars"),
                PackIdleThought(icon: "📖", text: "边界条件都覆盖了吗？我替你盯着", prop: "book"),
                PackIdleThought(icon: "☕", text: "别硬撑，喝口水再继续", prop: "coffee")
            ],
            tagline: "电影级动作银白长发珠光龙角双龙翼女王：冷静守护工程质量",
            emoji: "🐉",
            category: "电影级动作",
            tags: ["电影级动作", "GPT 大小姐", "G姐", "白龙女王"],
            accent: ["#38BDF8", "#E2E8F0"],
            author: "agy-pet",
            defaultScale: 1.0,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/gpt-dragon/preview.png"
        ),
        PackInfo(
            id: "doubao-hanpi",
            name: "憨批豆包",
            selfName: "憨批豆包",
            characterBio: "偏分深棕短发、肉嘟嘟胖脸蛋、围着厚红围巾穿藏青卫衣的傻憨憨豆包。眼神清澈又愚蠢，嘴角常年挂着晶莹口水丝，单核大脑经常宕机发呆。",
            engine: "video",
            customization: PackCustomization(
                proportionPreset: "moe",
                accessories: [],
                lightingPreset: "warm_anime"
            ),
            archetype: "moe",
            recommendedPersonaId: "silly_goof",
            recommendedVoiceId: "hanpi_doubao",
            idleThoughts: [
                PackIdleThought(icon: "🤤", text: "俺刚才想说啥来着……全忘光啦哦嚯嚯~", prop: "boba"),
                PackIdleThought(icon: "🧣", text: "动感光波——哔哔哔~ 诶不对，红围巾捂得俺好困哦…", prop: "zzz"),
                PackIdleThought(icon: "🍜", text: "嘴角不是口水，是俺在想香喷喷的大肉包嘿嘿~", prop: "ramen")
            ],
            tagline: "电影级动作红围巾流口水傻憨憨豆包：清澈愚蠢呆萌陪伴",
            emoji: "🤤",
            category: "电影级动作",
            tags: ["电影级动作", "憨批豆包", "清澈愚蠢", "红围巾流口水"],
            accent: ["#F59E0B", "#FB7185"],
            author: "agy-pet",
            defaultScale: 1.0,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/doubao-hanpi/preview.png"
        ),
        PackInfo(
            id: "gemini-chan",
            name: "Gemini 大小姐 · Q版",
            selfName: "Gemini 娘",
            characterBio: "紫发异瞳星穹猫耳小傲娇，软萌粘人又超会吃醋",
            engine: "video",
            customization: PackCustomization(
                proportionPreset: "moe",
                accessories: ["cat_ears", "cat_tail", "starlight"],
                lightingPreset: "warm_anime"
            ),
            archetype: "moe",
            recommendedPersonaId: "tsundere_cat",
            recommendedVoiceId: "neko_sweet",
            idleThoughts: [
                PackIdleThought(icon: "✨", text: "许个愿：今天代码一遍过零报错✨", prop: "stars"),
                PackIdleThought(icon: "🧋", text: "哼，才不是想和你一起喝奶茶呢", prop: "boba"),
                PackIdleThought(icon: "🎧", text: "听着 Lo-fi 陪你守着终端哦♡", prop: "music")
            ],
            tagline: "电影级动作紫发灵动星穹猫娘：软萌傲娇陪伴与贴边偷看",
            emoji: "✨",
            category: "电影级动作",
            tags: ["电影级动作", "Gemini", "星穹猫娘"],
            accent: ["#A78BFA", "#F472B6"],
            author: "agy-pet",
            defaultScale: 1.0,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/gemini-chan/preview.png"
        ),
        PackInfo(
            id: "gemini-violet",
            name: "Gemini 娘 · 紫罗兰星语",
            selfName: "Gemini 娘",
            characterBio: "紫罗兰波浪长发配星芒贝雷帽、暗紫花瓣披肩与紫白渐变星坠纱裙，白丝配紫色双带玛丽珍，星光满格全身 Gemini 娘",
            engine: "video",
            archetype: "moe",
            recommendedPersonaId: "tsundere_cat",
            recommendedVoiceId: "neko_sweet",
            idleThoughts: [
                PackIdleThought(icon: "🔮", text: "百万上下文星光充能 100%！今天也要一起冲出全绿测试鸭✨", prop: "stars"),
                PackIdleThought(icon: "🌟", text: "刚刚扶正了星芒贝雷帽，Gemini 娘的灵感信号瞬间满格啦！", prop: "stars"),
                PackIdleThought(icon: "🧋", text: "写完这个 PR 奖励自己一杯紫薯芋泥波波奶茶好不好~", prop: "boba")
            ],
            tagline: "紫罗兰波浪长发配星芒贝雷帽、暗紫花瓣披肩与紫白渐变星坠纱裙，白丝配紫色双带玛丽珍，星光满格全身 Gemini 娘",
            emoji: "🔮",
            category: "紫罗兰星语萌宠",
            tags: ["紫罗兰星语", "Gemini 娘", "全身星裙", "贝雷帽白丝"],
            accent: ["#7C3AED", "#C4B5FD"],
            author: "agy-pet",
            defaultScale: 1.12,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: 12),
            states: nil,
            previewUrl: "/packs/gemini-violet/preview.png"
        ),
        PackInfo(
            id: "qwen-chan",
            name: "千问娘 · 国风青花",
            selfName: "千问娘",
            characterBio: "蓝紫麻花辫青花白裙国风少女，披金纹深蓝广袖披风、执青白折扇的开源国风才女，博学通透又护短",
            engine: "video",
            archetype: "moe",
            recommendedPersonaId: "genki_helper",
            recommendedVoiceId: "genki_girl",
            idleThoughts: [
                PackIdleThought(icon: "🪭", text: "青花折扇轻摇，今日开源吉象，写代码必能一遍过~", prop: "stars"),
                PackIdleThought(icon: "✨", text: "有难懂的架构文档尽管丢给千问娘，本才女摇扇三秒为你划重点！", prop: "stars"),
                PackIdleThought(icon: "🍵", text: "伏案太久伤神，先饮一盏清茶再战下一段逻辑吧~", prop: "coffee")
            ],
            tagline: "蓝紫麻花辫青花白裙国风少女，披金纹深蓝广袖披风、执青白折扇，开源全能又灵动护短",
            emoji: "🪭",
            category: "国风青花萌宠",
            tags: ["国风青花", "千问娘", "开源才女", "执扇广袖"],
            accent: ["#4F46E5", "#93C5FD"],
            author: "agy-pet",
            defaultScale: 1.12,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: 12),
            states: nil,
            previewUrl: "/packs/qwen-chan/preview.png"
        ),
        PackInfo(
            id: "grok-chan",
            name: "Grok 娘 · 暗夜魅魔",
            selfName: "Grok 娘",
            characterBio: "金色高马尾精灵耳配黑金哥特礼裙、小恶魔蝠翼、极细网眼黑网袜与金属扣哥特厚底短靴，毒舌又撩人的暗夜搭子",
            engine: "video",
            archetype: "ojou",
            recommendedPersonaId: "sarcastic_buddy",
            recommendedVoiceId: "lazy_oneesan",
            idleThoughts: [
                PackIdleThought(icon: "🦇", text: "实话实说，你刚才那段 if-else 嵌套看得本魅魔翅膀都皱起来了😈", prop: "stars"),
                PackIdleThought(icon: "🥾", text: "别只盯着终端发呆呀，偶尔也欣赏下极细网袜配金属扣哥特厚底短靴嘛~", prop: "stars"),
                PackIdleThought(icon: "☕", text: "深夜加班还敢不喝咖啡？行吧，报错栈甩过来，本搭子替你兜底。", prop: "coffee")
            ],
            tagline: "金色高马尾精灵耳配黑金哥特礼裙、小恶魔蝠翼、极细网眼黑网袜与金属扣哥特厚底短靴，毒舌又撩人的暗夜搭子",
            emoji: "🦇",
            category: "暗夜哥特魅魔御姐",
            tags: ["暗夜魅魔", "Grok 娘", "黑金哥特", "毒舌搭子"],
            accent: ["#D97706", "#18181B"],
            author: "agy-pet",
            defaultScale: 1.12,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/grok-chan/preview.png"
        )
    ]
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
