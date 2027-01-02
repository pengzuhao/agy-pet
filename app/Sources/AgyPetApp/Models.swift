import Foundation

// MARK: - Core Enums (DESIGN.md Section 3)

enum PetState: String, Codable, CaseIterable {
    case idle
    case thinking
    case working
    case speaking
    case happy
    case error
    case sleeping

    var displayLabel: String {
        switch self {
        case .idle: return "待机"
        case .thinking: return "思考中"
        case .working: return "工作中"
        case .speaking: return "说话中"
        case .happy: return "开心"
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
    let defaultUserAddr: String?
    let idleThoughts: [String: [PackIdleThought]]?
    let emoji: String
    let isCustom: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, tagline, description, traits, sampleQuote, sampleLine, sample, quote, defaultVoiceId, defaultUserAddr, idleThoughts, emoji, isCustom
    }

    init(
        id: String,
        name: String,
        tagline: String,
        traits: [String],
        sampleQuote: String,
        defaultVoiceId: String? = nil,
        defaultUserAddr: String? = nil,
        idleThoughts: [String: [PackIdleThought]]? = nil,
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
        self.defaultUserAddr = defaultUserAddr
        self.idleThoughts = idleThoughts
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
        self.defaultUserAddr = (try? c.decodeIfPresent(String.self, forKey: .defaultUserAddr)) ?? fallback?.defaultUserAddr
        self.idleThoughts = (try? c.decodeIfPresent([String: [PackIdleThought]].self, forKey: .idleThoughts)) ?? fallback?.idleThoughts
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
        try c.encodeIfPresent(defaultUserAddr, forKey: .defaultUserAddr)
        try c.encodeIfPresent(idleThoughts, forKey: .idleThoughts)
        try c.encode(emoji, forKey: .emoji)
        try c.encode(isCustom, forKey: .isCustom)
    }

    static func applyUserNickname(_ line: String, defaultAddr: String?, userNickname: String) -> String {
        let nick = userNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDef = (defaultAddr ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let addr = nick.isEmpty ? (rawDef.isEmpty ? "你" : rawDef) : nick
        var out = line.replacingOccurrences(of: "{{user}}", with: addr)
        if !nick.isEmpty {
            out = out.replacingOccurrences(of: "{{user,}}", with: nick + "，")
            out = out.replacingOccurrences(of: "{{,user}}", with: "，" + nick)
        } else {
            out = out.replacingOccurrences(of: "{{user,}}", with: "")
            out = out.replacingOccurrences(of: "{{,user}}", with: "")
        }
        return out
    }

    func resolvedIdleThoughts(userNickname: String) -> [String: [PackIdleThought]] {
        guard let buckets = idleThoughts, !buckets.isEmpty else { return [:] }
        var out: [String: [PackIdleThought]] = [:]
        for (period, items) in buckets {
            let rendered = items.compactMap { item -> PackIdleThought? in
                let text = Self.applyUserNickname(item.text, defaultAddr: defaultUserAddr, userNickname: userNickname)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                return PackIdleThought(icon: item.icon.isEmpty ? "💭" : item.icon, text: text, prop: item.prop)
            }
            if !rendered.isEmpty {
                out[period] = rendered
            }
        }
        return out
    }

    static let defaults: [PersonaPreset] = [
        PersonaPreset(
            id: "tsundere_cat",
            name: "傲娇嘴硬派",
            tagline: "嘴硬心软超护短，爱面子常撇嘴，其实比谁都在意你有没有卡住或熬夜",
            traits: ["嘴硬心软", "才不是", "护短"],
            sampleQuote: "顺路蹲会儿，才不是在等你。有活直说。",
            defaultVoiceId: "neko_sweet",
            defaultUserAddr: "你",
            emoji: "🐱"
        ),
        PersonaPreset(
            id: "genki_helper",
            name: "松弛热乎搭子",
            tagline: "像坐在隔壁工位爱干饭的好朋友，松弛热乎、爱接梗打气，绝无客服腔",
            traits: ["松弛热乎", "爱干饭", "好聊"],
            sampleQuote: "这会儿手感看着不错呀，有啥事丢过来，咱俩一块搞定。",
            defaultVoiceId: "mochi_moe",
            defaultUserAddr: "你",
            emoji: "🌟"
        ),
        PersonaPreset(
            id: "gentle_sister",
            name: "从容松弛派",
            tagline: "情绪极稳、从容包容，懂得在急躁和疲惫时稳稳托住节奏，绝无官僚腔",
            traits: ["情绪稳定", "慢慢来", "托底"],
            sampleQuote: "不急，喝口温水慢慢来，急事难事都有我陪你看着。",
            defaultVoiceId: "lazy_oneesan",
            defaultUserAddr: "你",
            emoji: "🌙"
        ),
        PersonaPreset(
            id: "sarcastic_buddy",
            name: "毒舌冷幽默损友",
            tagline: "嘴毒心善、精准一刀、懂程序员日常梗，吐槽归吐槽但永远站你这边",
            traits: ["冷幽默", "极客梗", "刀子嘴豆腐心"],
            sampleQuote: "哟，先修昨天的遗留坑，还是直接开个新的？",
            defaultVoiceId: "genki_girl",
            defaultUserAddr: "老铁",
            emoji: "⚡"
        ),
        PersonaPreset(
            id: "kuudere_senpai",
            name: "清冷克制派",
            tagline: "寡言冷静、切中要害，暗地里默默照顾你，被夸或摸头时会瞬间破防反差萌",
            traits: ["冷静可靠", "极简克制", "反差萌"],
            sampleQuote: "嗯，我在。有事直说重点……夸奖等上线零报错再说。",
            defaultVoiceId: "cool_queen",
            defaultUserAddr: "你",
            emoji: "❄️"
        ),
        PersonaPreset(
            id: "silly_goof",
            name: "呆萌慢半拍",
            tagline: "眼神清澈又愚蠢、反应永远慢半拍，满嘴“呃……忘啦/阿巴”超解压",
            traits: ["慢半拍", "清澈愚蠢", "解压"],
            sampleQuote: "刚想说个大事……呃，忘光光啦嘿嘿。",
            defaultVoiceId: "hanpi_doubao",
            defaultUserAddr: "老大",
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
        ScalePreset(key: "XL", label: "XL (170%)", value: 1.70),
        ScalePreset(key: "2XL", label: "2XL (240%)", value: 2.40),
        ScalePreset(key: "3XL", label: "3XL (300%)", value: 3.00)
    ]

    static func clamp(_ scale: Double) -> Double {
        return min(3.0, max(0.6, (scale * 100).rounded() / 100))
    }

    static func clampBubble(_ scale: Double) -> Double {
        return min(2.0, max(0.6, (scale * 100).rounded() / 100))
    }

    static func clampRatio(_ ratio: Double) -> Double {
        guard ratio.isFinite, ratio > 0 else { return 1.0 }
        return min(3.35, max(0.20, (ratio * 1000).rounded() / 1000))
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
    var realtimeVoiceProvider: String
    var ttsIdleUnloadSec: Int
    var sttBackend: String
    var sttHotwords: [String]
    var sttSilenceTimeoutSec: Double
    var sttFinalizeTimeoutSec: Double
    var taskReportMode: String
    var antiScreenshare: Bool
    var sceneBackground: Bool
    var autonomousLife: Bool
    var patrolEnabled: Bool
    var topPillMode: String
    var manualMood: String
    var bubblePosition: String
    var fxLevel: String
    var motionSpeed: String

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
        companionEnabled: Bool
    ) -> String {
        if !petWindowEnabled && !ttsEnabled && !sttEnabled && !companionEnabled {
            return "eco"
        }
        if petWindowEnabled && !ttsEnabled && !sttEnabled && !companionEnabled {
            return "minimal"
        }
        if petWindowEnabled && ttsEnabled && sttEnabled && companionEnabled {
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
            runtimeMode = "eco"
        case "minimal":
            petWindowEnabled = true
            ttsEnabled = false
            sttEnabled = false
            companionEnabled = false
            runtimeMode = "minimal"
        case "super":
            petWindowEnabled = true
            ttsEnabled = true
            sttEnabled = true
            companionEnabled = true
            runtimeMode = "super"
        default:
            runtimeMode = Self.deriveRuntimeMode(
                petWindowEnabled: petWindowEnabled,
                ttsEnabled: ttsEnabled,
                sttEnabled: sttEnabled,
                companionEnabled: companionEnabled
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

    var resolvedRealtimeProvider: RealtimeVoiceProviderKind {
        RealtimeVoiceProviderKind.normalize(realtimeVoiceProvider)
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

    static func normalizeTopPillMode(_ raw: String?) -> String {
        switch (raw ?? "abnormal").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "hidden", "off", "none": return "hidden"
        case "hover": return "hover"
        default: return "abnormal"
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

    static func normalizeCompanionModel(_ raw: String?) -> String {
        return (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizeRealtimeVoiceProvider(_ raw: String?) -> String {
        return RealtimeVoiceProviderKind.normalize(raw).rawValue
    }

    static let defaultSTTHotwords: [String] = [
        "Antigravity", "AGY Pet", "大肥鱼", "DeepSeek",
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
            (#"(?i)(?<![A-Za-z0-9_])agy[\s-]*pet(?![A-Za-z0-9_])"#, "AGY Pet"),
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
        packId: "gemini-chan",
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
        personaId: "tsundere_cat",
        voiceId: "neko_sweet",
        userNickname: "",
        chatterLevel: "normal",
        voiceVerbosity: VoiceVerbosity.auto.rawValue,
        autoMatchPackPersona: true,
        petWindowEnabled: true,
        ttsEnabled: true,
        sttEnabled: true,
        companionEnabled: true,
        companionModel: "",
        realtimeVoiceProvider: RealtimeVoiceProviderKind.none.rawValue,
        ttsIdleUnloadSec: 180,
        sttBackend: STTBackendMode.qwen3ASR.rawValue,
        sttHotwords: AppConfig.defaultSTTHotwords,
        sttSilenceTimeoutSec: 2.8,
        sttFinalizeTimeoutSec: 1.2,
        taskReportMode: TaskReportMode.dispatched.rawValue,
        antiScreenshare: true,
        sceneBackground: false,
        autonomousLife: true,
        patrolEnabled: true,
        topPillMode: "abnormal",
        manualMood: "",
        bubblePosition: "smart_vertical",
        fxLevel: "minimal",
        motionSpeed: "lively"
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
        realtimeVoiceProvider: String = RealtimeVoiceProviderKind.none.rawValue,
        ttsIdleUnloadSec: Int,
        sttBackend: String = STTBackendMode.qwen3ASR.rawValue,
        sttHotwords: [String] = AppConfig.defaultSTTHotwords,
        sttSilenceTimeoutSec: Double = 2.8,
        sttFinalizeTimeoutSec: Double = 1.2,
        taskReportMode: String = TaskReportMode.dispatched.rawValue,
        antiScreenshare: Bool,
        sceneBackground: Bool = false,
        autonomousLife: Bool = true,
        patrolEnabled: Bool = true,
        topPillMode: String = "abnormal",
        manualMood: String = "",
        bubblePosition: String = "smart_vertical",
        fxLevel: String = "minimal",
        motionSpeed: String = "lively"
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
        self.realtimeVoiceProvider = Self.normalizeRealtimeVoiceProvider(realtimeVoiceProvider)
        self.ttsIdleUnloadSec = ttsIdleUnloadSec
        self.sttBackend = Self.normalizeSTTBackend(sttBackend)
        self.sttHotwords = sttHotwords
        self.sttSilenceTimeoutSec = min(8.0, max(1.0, sttSilenceTimeoutSec))
        self.sttFinalizeTimeoutSec = min(3.0, max(0.4, sttFinalizeTimeoutSec))
        self.taskReportMode = taskReportMode
        self.antiScreenshare = antiScreenshare
        self.sceneBackground = sceneBackground
        self.autonomousLife = autonomousLife
        self.patrolEnabled = patrolEnabled
        self.topPillMode = Self.normalizeTopPillMode(topPillMode)
        self.manualMood = manualMood
        self.bubblePosition = Self.normalizeBubblePosition(bubblePosition)
        self.fxLevel = Self.normalizeFxLevel(fxLevel)
        self.motionSpeed = Self.normalizeMotionSpeed(motionSpeed)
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

        switch self.runtimeMode {
        case "eco":
            self.petWindowEnabled = decodedPetWindow ?? false
            self.ttsEnabled = decodedTTS ?? false
            self.sttEnabled = decodedSTT ?? false
            self.companionEnabled = decodedCompanion ?? false
        case "minimal":
            self.petWindowEnabled = decodedPetWindow ?? true
            self.ttsEnabled = decodedTTS ?? false
            self.sttEnabled = decodedSTT ?? false
            self.companionEnabled = decodedCompanion ?? false
        default:
            let resolvedTTS = decodedTTS ?? d.ttsEnabled
            self.petWindowEnabled = decodedPetWindow ?? d.petWindowEnabled
            self.ttsEnabled = resolvedTTS
            self.sttEnabled = decodedSTT ?? (self.runtimeMode == "super" ? resolvedTTS : d.sttEnabled)
            self.companionEnabled = decodedCompanion ?? (self.runtimeMode == "super" ? resolvedTTS : d.companionEnabled)
        }
        let decodedCompanionModel = (try? c.decodeIfPresent(String.self, forKey: .companionModel)) ?? d.companionModel
        self.companionModel = Self.normalizeCompanionModel(decodedCompanionModel)
        let decodedRealtime = (try? c.decodeIfPresent(String.self, forKey: .realtimeVoiceProvider)) ?? d.realtimeVoiceProvider
        self.realtimeVoiceProvider = Self.normalizeRealtimeVoiceProvider(decodedRealtime)
        self.ttsIdleUnloadSec = (try? c.decode(Int.self, forKey: .ttsIdleUnloadSec)) ?? d.ttsIdleUnloadSec
        self.sttBackend = Self.normalizeSTTBackend((try? c.decode(String.self, forKey: .sttBackend)) ?? d.sttBackend)
        self.sttHotwords = (try? c.decode([String].self, forKey: .sttHotwords)) ?? d.sttHotwords
        let rawSilence = (try? c.decode(Double.self, forKey: .sttSilenceTimeoutSec)) ?? d.sttSilenceTimeoutSec
        self.sttSilenceTimeoutSec = min(8.0, max(1.0, rawSilence > 0 ? rawSilence : d.sttSilenceTimeoutSec))
        let rawFinalize = (try? c.decode(Double.self, forKey: .sttFinalizeTimeoutSec)) ?? d.sttFinalizeTimeoutSec
        self.sttFinalizeTimeoutSec = min(3.0, max(0.4, rawFinalize > 0 ? rawFinalize : d.sttFinalizeTimeoutSec))
        self.taskReportMode = (try? c.decode(String.self, forKey: .taskReportMode)) ?? d.taskReportMode
        self.antiScreenshare = (try? c.decode(Bool.self, forKey: .antiScreenshare)) ?? d.antiScreenshare
        self.sceneBackground = (try? c.decode(Bool.self, forKey: .sceneBackground)) ?? d.sceneBackground
        self.autonomousLife = (try? c.decode(Bool.self, forKey: .autonomousLife)) ?? d.autonomousLife
        self.patrolEnabled = (try? c.decode(Bool.self, forKey: .patrolEnabled)) ?? d.patrolEnabled
        self.topPillMode = Self.normalizeTopPillMode(try? c.decode(String.self, forKey: .topPillMode))
        self.manualMood = (try? c.decode(String.self, forKey: .manualMood)) ?? d.manualMood
        self.bubblePosition = Self.normalizeBubblePosition(try? c.decode(String.self, forKey: .bubblePosition))
        self.fxLevel = Self.normalizeFxLevel(try? c.decode(String.self, forKey: .fxLevel))
        self.motionSpeed = Self.normalizeMotionSpeed(try? c.decode(String.self, forKey: .motionSpeed))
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
