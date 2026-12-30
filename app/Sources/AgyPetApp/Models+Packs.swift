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
        workOrder: "srswor",
        workPace: "once",
        busyOrder: "srswor",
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
        workOrder: String = "srswor",
        workPace: String = "once",
        busyOrder: String = "srswor",
        busyPace: String = "once",
        busyFollowWork: Bool = false
    ) {
        self.idleOrder = Self.normalizeOrder(idleOrder, fallback: "srswor")
        self.idlePace = Self.normalizePace(idlePace)
        self.workOrder = Self.normalizeOrder(workOrder, fallback: "srswor")
        self.workPace = Self.normalizePace(workPace)
        self.busyOrder = Self.normalizeOrder(busyOrder, fallback: "srswor")
        self.busyPace = Self.normalizePace(busyPace)
        self.busyFollowWork = busyFollowWork
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.idleOrder = Self.normalizeOrder(try? c.decode(String.self, forKey: .idleOrder), fallback: "srswor")
        self.idlePace = Self.normalizePace(try? c.decode(String.self, forKey: .idlePace))
        self.workOrder = Self.normalizeOrder(try? c.decode(String.self, forKey: .workOrder), fallback: "srswor")
        self.workPace = Self.normalizePace(try? c.decode(String.self, forKey: .workPace))
        self.busyOrder = Self.normalizeOrder(try? c.decode(String.self, forKey: .busyOrder), fallback: "srswor")
        self.busyPace = Self.normalizePace(try? c.decode(String.self, forKey: .busyPace))
        self.busyFollowWork = (try? c.decode(Bool.self, forKey: .busyFollowWork)) ?? false
    }

    var isDefault: Bool {
        idleOrder == "srswor" &&
        idlePace == "once" &&
        workOrder == "srswor" &&
        workPace == "once" &&
        busyOrder == "srswor" &&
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
        return "2D灵动"
    }

    static let fallback = PackInfo(
        id: "gemini-chan",
        name: "Gemini 大小姐 · 星穹 3D",
        selfName: "Gemini 娘",
        characterBio: "紫发异瞳星穹猫耳小傲娇，3D VRM 灵动陪伴，日常陪写代码超护短",
        engine: "vrm",
        customization: PackCustomization(
            proportionPreset: "moe",
            accessories: ["cat_ears", "cat_tail", "starlight"],
            lightingPreset: "warm_anime"
        ),
        archetype: "moe",
        recommendedPersonaId: "tsundere_cat",
        recommendedVoiceId: "neko_sweet",
        idleThoughts: [
            PackIdleThought(icon: "✨", text: "顺路许个愿，今天一遍全绿。", prop: "stars"),
            PackIdleThought(icon: "🧋", text: "才不是想和你喝奶茶呢。", prop: "boba"),
            PackIdleThought(icon: "🎧", text: "放首轻音乐，陪你守着终端。", prop: "music")
        ],
        tagline: "默认内置 3D VRM 星穹猫娘：轻盈 3D 骨骼动作与贴心语音陪伴",
        emoji: "✨",
        category: "3D VRM",
        tags: ["3D VRM", "Gemini", "星穹猫娘"],
        accent: ["#A78BFA", "#F472B6"],
        author: "agy-pet",
        defaultScale: 1.0,
        baseSize: PackBaseSize(width: 220, height: 220),
        anchor: PackAnchor(bubbleOffsetY: -12),
        states: nil,
        previewUrl: "/packs/gemini-chan/preview.png"
    )

    static let defaults: [PackInfo] = [
        fallback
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
