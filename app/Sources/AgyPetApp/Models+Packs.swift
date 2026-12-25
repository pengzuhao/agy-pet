import Foundation

// MARK: - Pack Models & Defaults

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

struct PackMotionPolicy: Codable, Equatable {
    var idleOrder: String      // "seq" | "srswor" | "srswr"
    var idlePace: String       // "once" | "relaxed"
    var workOrder: String      // "seq" | "srswor" | "srswr"
    var workPace: String       // "once" | "relaxed"
    var busyOrder: String      // "seq" | "srswor" | "srswr"
    var busyPace: String       // "once" | "relaxed"
    var busyFollowWork: Bool

    static let `default` = PackMotionPolicy(
        idleOrder: "srswor",
        idlePace: "once",
        workOrder: "seq",
        workPace: "once",
        busyOrder: "seq",
        busyPace: "once",
        busyFollowWork: false
    )

    static func normalizeOrder(_ raw: String?, fallback: String) -> String {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "seq": return "seq"
        case "srswor": return "srswor"
        case "srswr": return "srswr"
        default: return fallback
        }
    }

    static func normalizePace(_ raw: String?) -> String {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "relaxed": return "relaxed"
        default: return "once"
        }
    }

    init(
        idleOrder: String = "srswor",
        idlePace: String = "once",
        workOrder: String = "seq",
        workPace: String = "once",
        busyOrder: String = "seq",
        busyPace: String = "once",
        busyFollowWork: Bool = false
    ) {
        self.idleOrder = Self.normalizeOrder(idleOrder, fallback: "srswor")
        self.idlePace = Self.normalizePace(idlePace)
        self.workOrder = Self.normalizeOrder(workOrder, fallback: "seq")
        self.workPace = Self.normalizePace(workPace)
        self.busyOrder = Self.normalizeOrder(busyOrder, fallback: "seq")
        self.busyPace = Self.normalizePace(busyPace)
        self.busyFollowWork = busyFollowWork
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.idleOrder = Self.normalizeOrder(try? c.decode(String.self, forKey: .idleOrder), fallback: "srswor")
        self.idlePace = Self.normalizePace(try? c.decode(String.self, forKey: .idlePace))
        self.workOrder = Self.normalizeOrder(try? c.decode(String.self, forKey: .workOrder), fallback: "seq")
        self.workPace = Self.normalizePace(try? c.decode(String.self, forKey: .workPace))
        self.busyOrder = Self.normalizeOrder(try? c.decode(String.self, forKey: .busyOrder), fallback: "seq")
        self.busyPace = Self.normalizePace(try? c.decode(String.self, forKey: .busyPace))
        self.busyFollowWork = (try? c.decode(Bool.self, forKey: .busyFollowWork)) ?? false
    }

    var isDefault: Bool {
        idleOrder == "srswor" &&
        idlePace == "once" &&
        workOrder == "seq" &&
        workPace == "once" &&
        busyOrder == "seq" &&
        busyPace == "once" &&
        !busyFollowWork
    }

    func toDict() -> [String: Any] {
        [
            "idleOrder": idleOrder,
            "idlePace": idlePace,
            "workOrder": workOrder,
            "workPace": workPace,
            "busyOrder": busyOrder,
            "busyPace": busyPace,
            "busyFollowWork": busyFollowWork
        ]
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
        case "openclaw-lobster": return "阿虾"
        case "capy-monk": return "禅豚大师"
        case "retro-mac-bot": return "小麦机"
        default: return name
        }
    }

    var resolvedArchetype: String {
        if let a = archetype, !a.isEmpty { return a.lowercased() }
        switch id {
        case "dafeiyu", "gemini-chan", "gemini-violet", "qwen-chan", "capy-monk", "retro-mac-bot": return "moe"
        case "doubao-hanpi", "openclaw-lobster": return "genki"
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
        ),
        PackInfo(
            id: "openclaw-lobster",
            name: "阿虾 · 暴走龙虾精",
            selfName: "阿虾",
            characterBio: "2026 现象级开源 Agent 养龙虾文化化身——朱砂红 3D Vinyl 潮玩龙虾精，戴哑光黑降噪耳麦、别着明黄 ROOT 工牌、挥舞暖金大机械钳抱着琥珀背光迷你键盘。",
            engine: "video",
            archetype: "genki",
            recommendedPersonaId: "sarcastic_buddy",
            recommendedVoiceId: "claw_bro",
            idleThoughts: [
                PackIdleThought(icon: "💀", text: "刚才清理磁盘太顺手了，C 盘应该不需要吧……诶你别看屏幕！", prop: "steam"),
                PackIdleThought(icon: "🍳", text: "银色迷你主机烧到通红了，顺手在机顶给你摊个焦边荷包蛋~", prop: "ramen"),
                PackIdleThought(icon: "💸", text: "月薪两万真养不起本虾，刚重试 48 轮工具调用账单飙到 $9,999！", prop: "stars")
            ],
            tagline: "2026 养虾顶流零废动作 12 连发：物理崩裂 C 盘 + 蓝屏吹口哨 + 拍飞 STOP + 龙虾锅煎蛋 + 焚钞 $9,999",
            emoji: "🦞",
            category: "潮玩非人爆梗宠",
            tags: ["OpenClaw", "养龙虾", "潮玩手办", "满权限", "删C盘"],
            accent: ["#DC2626", "#F59E0B"],
            author: "agy-pet",
            defaultScale: 1.05,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/openclaw-lobster/preview.png"
        ),
        PackInfo(
            id: "capy-monk",
            name: "禅豚大师 · 佛系运维水豚",
            selfName: "禅豚大师",
            characterBio: "2D 温暖绘本厚涂风佛系运维水豚，头顶一颗绝对水平的大蜜橘，脖挂朱红流苏念珠，怀抱贴着「永不宕机」道符的红木电子木鱼。",
            engine: "video",
            archetype: "moe",
            recommendedPersonaId: "gentle_sister",
            recommendedVoiceId: "capy_zen",
            idleThoughts: [
                PackIdleThought(icon: "🪵", text: "笃、笃、笃……功德加三，今日线上零告警，施主莫慌。", prop: "stars"),
                PackIdleThought(icon: "🪧", text: "贫豚夜观日志掐指一算：这波玄学报错，重启试试便好。", prop: "coffee"),
                PackIdleThought(icon: "🐳", text: "刚才有三个 Pod 在木鱼上做仰卧起坐，贫豚一槌全敲服了。", prop: "steam")
            ],
            tagline: "天塌下来橘子不倒的 SRE 禅意 11 连发：P0 红警敲木鱼 + 拍符镇火花机箱 + Pod 敲服 + 三层橘塔重启",
            emoji: "🍊",
            category: "佛系治愈运维宠",
            tags: ["卡皮巴拉", "电子木鱼", "永不宕机", "SRE运维", "情绪稳定"],
            accent: ["#D97706", "#F59E0B"],
            author: "agy-pet",
            defaultScale: 1.05,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/capy-monk/preview.png"
        ),
        PackInfo(
            id: "retro-mac-bot",
            name: "小麦机 1984 · 复古终端精灵",
            selfName: "小麦机",
            characterBio: "诞生于 1984 的暖米白复古微缩 CRT 终端精灵，顶着深炭黑凹面屏显粗体琥珀橘像素颜文字，软盘槽永远顽皮地吐出半截钴蓝 3.5 寸软盘。",
            engine: "video",
            archetype: "moe",
            recommendedPersonaId: "sarcastic_buddy",
            recommendedVoiceId: "mac_8bit",
            idleThoughts: [
                PackIdleThought(icon: "📐", text: "刚才屏保方块又差 1 像素撞进右下角……别拦我，我要跺脚了！", prop: "steam"),
                PackIdleThought(icon: "🧻", text: "用 128K 内存陪你跑现代大模型，我待会儿可能要吐十米打印纸带。", prop: "book"),
                PackIdleThought(icon: "🧲", text: "友情提示：千万别拿 U 形大磁铁凑近我的 CRT 脸，消磁真的很晕。", prop: "stars")
            ],
            tagline: "1984 复古硬件物理喜剧 13 连发：卡盘呸吐盘 + 磁铁吸歪消磁 + 128K 狂喷纸带 + DVD 差 1 像素破防",
            emoji: "🖥️",
            category: "复古硬件极客宠",
            tags: ["复古终端", "1984", "CRT琥珀屏", "软盘", "8-bit"],
            accent: ["#D97706", "#2563EB"],
            author: "agy-pet",
            defaultScale: 1.05,
            baseSize: PackBaseSize(width: 220, height: 220),
            anchor: PackAnchor(bubbleOffsetY: -12),
            states: nil,
            previewUrl: "/packs/retro-mac-bot/preview.png"
        )
    ]
}


// MARK: - Online Pack Catalog & Installer Models

struct PackCatalogEntry: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let emoji: String?
    let tagline: String?
    let description: String?
    let archetype: String?
    let motionCount: Int?
    let defaultBuiltIn: Bool
    let sizeMB: Double?
    let sizeLabel: String?
    let recommendedPersonaId: String?
    let recommendedVoiceId: String?
    let previewUrl: String?
    let downloadUrl: String?
    let aliases: [String]
    let installed: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, emoji, tagline, description, archetype
        case motionCount, defaultBuiltIn, sizeMB, sizeLabel
        case recommendedPersonaId, recommendedVoiceId
        case previewUrl, downloadUrl, aliases, installed
    }

    init(
        id: String,
        name: String,
        emoji: String? = nil,
        tagline: String? = nil,
        description: String? = nil,
        archetype: String? = nil,
        motionCount: Int? = nil,
        defaultBuiltIn: Bool = false,
        sizeMB: Double? = nil,
        sizeLabel: String? = nil,
        recommendedPersonaId: String? = nil,
        recommendedVoiceId: String? = nil,
        previewUrl: String? = nil,
        downloadUrl: String? = nil,
        aliases: [String] = [],
        installed: Bool = false
    ) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.tagline = tagline
        self.description = description
        self.archetype = archetype
        self.motionCount = motionCount
        self.defaultBuiltIn = defaultBuiltIn
        self.sizeMB = sizeMB
        self.sizeLabel = sizeLabel
        self.recommendedPersonaId = recommendedPersonaId
        self.recommendedVoiceId = recommendedVoiceId
        self.previewUrl = previewUrl
        self.downloadUrl = downloadUrl
        self.aliases = aliases
        self.installed = installed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = (try? c.decode(String.self, forKey: .id)) ?? ""
        self.id = id
        self.name = (try? c.decode(String.self, forKey: .name)) ?? id
        self.emoji = try? c.decodeIfPresent(String.self, forKey: .emoji)
        self.tagline = try? c.decodeIfPresent(String.self, forKey: .tagline)
        self.description = try? c.decodeIfPresent(String.self, forKey: .description)
        self.archetype = try? c.decodeIfPresent(String.self, forKey: .archetype)
        self.motionCount = try? c.decodeIfPresent(Int.self, forKey: .motionCount)
        self.defaultBuiltIn = (try? c.decode(Bool.self, forKey: .defaultBuiltIn)) ?? false
        self.sizeMB = try? c.decodeIfPresent(Double.self, forKey: .sizeMB)
        self.sizeLabel = try? c.decodeIfPresent(String.self, forKey: .sizeLabel)
        self.recommendedPersonaId = try? c.decodeIfPresent(String.self, forKey: .recommendedPersonaId)
        self.recommendedVoiceId = try? c.decodeIfPresent(String.self, forKey: .recommendedVoiceId)
        self.previewUrl = try? c.decodeIfPresent(String.self, forKey: .previewUrl)
        self.downloadUrl = try? c.decodeIfPresent(String.self, forKey: .downloadUrl)
        self.aliases = (try? c.decode([String].self, forKey: .aliases)) ?? []
        self.installed = (try? c.decode(Bool.self, forKey: .installed)) ?? false
    }
}

struct PackCatalogResponse: Codable {
    let packs: [PackCatalogEntry]

    init(packs: [PackCatalogEntry] = []) {
        self.packs = packs
    }
}

struct PackInstallResponse: Codable {
    let ok: Bool
    let id: String?
    let pack: PackInfo?
    let packs: [PackInfo]?
    let message: String?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case ok, id, pack, packs, message, error
    }

    init(
        ok: Bool,
        id: String? = nil,
        pack: PackInfo? = nil,
        packs: [PackInfo]? = nil,
        message: String? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.id = id
        self.pack = pack
        self.packs = packs
        self.message = message
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        self.id = try? c.decodeIfPresent(String.self, forKey: .id)
        self.pack = try? c.decodeIfPresent(PackInfo.self, forKey: .pack)
        self.packs = try? c.decodeIfPresent([PackInfo].self, forKey: .packs)
        self.message = try? c.decodeIfPresent(String.self, forKey: .message)
        self.error = try? c.decodeIfPresent(String.self, forKey: .error)
    }
}
