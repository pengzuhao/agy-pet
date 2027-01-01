import Foundation

// MARK: - Daemon HTTP / SSE State & Runtime Models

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
    let category: String?
    let actions: [String]?
    let richActions: [BubbleAction]?
    let projectName: String?
    let sessionTitle: String?
    let agentName: String?
    let conversationId: String?

    enum CodingKeys: String, CodingKey {
        case id, text, emotion, ttlMs, kind, category, actions
        case projectName, sessionTitle, agentName, conversationId
    }

    init(
        id: String = UUID().uuidString,
        text: String,
        emotion: String = "neutral",
        ttlMs: Int = 5000,
        kind: String = "status",
        category: String? = nil,
        actions: [String]? = nil,
        richActions: [BubbleAction]? = nil,
        projectName: String? = nil,
        sessionTitle: String? = nil,
        agentName: String? = nil,
        conversationId: String? = nil
    ) {
        self.id = id
        self.text = text
        self.emotion = emotion
        self.ttlMs = ttlMs
        self.kind = kind
        self.category = category
        self.actions = actions
        self.richActions = richActions
        self.projectName = projectName
        self.sessionTitle = sessionTitle
        self.agentName = agentName
        self.conversationId = conversationId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.text = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.emotion = (try? c.decode(String.self, forKey: .emotion)) ?? "neutral"
        self.ttlMs = (try? c.decode(Int.self, forKey: .ttlMs)) ?? 5000
        self.kind = (try? c.decode(String.self, forKey: .kind)) ?? "status"
        self.category = try? c.decode(String.self, forKey: .category)
        self.projectName = try? c.decodeIfPresent(String.self, forKey: .projectName)
        self.sessionTitle = try? c.decodeIfPresent(String.self, forKey: .sessionTitle)
        self.agentName = try? c.decodeIfPresent(String.self, forKey: .agentName)
        self.conversationId = try? c.decodeIfPresent(String.self, forKey: .conversationId)

        if let strActions = try? c.decode([String].self, forKey: .actions) {
            self.actions = strActions
            self.richActions = nil
        } else if let objActions = try? c.decode([BubbleAction].self, forKey: .actions) {
            self.richActions = objActions
            self.actions = objActions.map(\.kind)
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
        try c.encodeIfPresent(category, forKey: .category)
        try c.encodeIfPresent(actions, forKey: .actions)
        try c.encodeIfPresent(projectName, forKey: .projectName)
        try c.encodeIfPresent(sessionTitle, forKey: .sessionTitle)
        try c.encodeIfPresent(agentName, forKey: .agentName)
        try c.encodeIfPresent(conversationId, forKey: .conversationId)
    }
}

struct AudioPlayEvent: Codable, Equatable {
    let id: String
    let url: String
    let cue: String?
    let text: String?
    let emotion: String?
    let kind: String?
    let interrupt: Bool
    let gen: Int64?
    let projectName: String?
    let sessionTitle: String?
    let agentName: String?
    let conversationId: String?

    init(
        id: String = UUID().uuidString,
        url: String,
        cue: String? = nil,
        text: String? = nil,
        emotion: String? = nil,
        kind: String? = nil,
        interrupt: Bool = false,
        gen: Int64? = nil,
        projectName: String? = nil,
        sessionTitle: String? = nil,
        agentName: String? = nil,
        conversationId: String? = nil
    ) {
        self.id = id
        self.url = url
        self.cue = cue
        self.text = text
        self.emotion = emotion
        self.kind = kind
        self.interrupt = interrupt
        self.gen = gen
        self.projectName = projectName
        self.sessionTitle = sessionTitle
        self.agentName = agentName
        self.conversationId = conversationId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.url = (try? c.decode(String.self, forKey: .url)) ?? ""
        self.cue = try? c.decode(String.self, forKey: .cue)
        self.text = try? c.decode(String.self, forKey: .text)
        self.emotion = try? c.decode(String.self, forKey: .emotion)
        self.kind = try? c.decode(String.self, forKey: .kind)
        self.interrupt = (try? c.decode(Bool.self, forKey: .interrupt)) ?? false
        self.gen = try? c.decode(Int64.self, forKey: .gen)
        self.projectName = try? c.decodeIfPresent(String.self, forKey: .projectName)
        self.sessionTitle = try? c.decodeIfPresent(String.self, forKey: .sessionTitle)
        self.agentName = try? c.decodeIfPresent(String.self, forKey: .agentName)
        self.conversationId = try? c.decodeIfPresent(String.self, forKey: .conversationId)
    }
}

struct AudioStopEvent: Codable, Equatable {
    let reason: String?
    let gen: UInt64?

    init(reason: String? = nil, gen: UInt64? = nil) {
        self.reason = reason
        self.gen = gen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.reason = try? c.decode(String.self, forKey: .reason)
        self.gen = try? c.decode(UInt64.self, forKey: .gen)
    }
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
    let agentId: String?
    let agentName: String?
    let modelName: String?
    let cwd: String?
    let lastTool: String?
    let lastUserInput: String?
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
    let quota: QuotaData?
    let activeSessions: [ActiveSessionInfo]?
    let completedTasks: [CompletedTaskInfo]?
    let config: AppConfig?
    let showcaseActive: Bool?
    let showcaseStep: Int?
    let showcaseTotal: Int?

    enum CodingKeys: String, CodingKey {
        case state, bubble, quota, activeSessions, completedTasks, config
        case showcaseActive, showcaseStep, showcaseTotal
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.state = (try? c.decode(String.self, forKey: .state)) ?? "idle"
        self.bubble = try? c.decode(BubblePayload.self, forKey: .bubble)
        self.quota = try? c.decode(QuotaData.self, forKey: .quota)
        self.activeSessions = try? c.decode([ActiveSessionInfo].self, forKey: .activeSessions)
        self.completedTasks = try? c.decode([CompletedTaskInfo].self, forKey: .completedTasks)
        self.config = try? c.decode(AppConfig.self, forKey: .config)
        self.showcaseActive = try? c.decode(Bool.self, forKey: .showcaseActive)
        self.showcaseStep = try? c.decode(Int.self, forKey: .showcaseStep)
        self.showcaseTotal = try? c.decode(Int.self, forKey: .showcaseTotal)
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

struct LifecycleEvent: Codable, Equatable {
    let action: String
    let reason: String?
}

struct HealthResponse: Codable {
    let ok: Bool
    let version: String?
    let pid: Int?
    let parentPid: Int?
    let exePath: String?
    let lsConnected: Bool?
    let ttsStatus: String?
    let sttStatus: String?
    let companionStatus: String?
    let petWindowEnabled: Bool?
    let runtimeMode: String?
    let realtimeProvider: String?

    init(
        ok: Bool,
        version: String? = nil,
        pid: Int? = nil,
        parentPid: Int? = nil,
        exePath: String? = nil,
        lsConnected: Bool? = nil,
        ttsStatus: String? = nil,
        sttStatus: String? = nil,
        companionStatus: String? = nil,
        petWindowEnabled: Bool? = nil,
        runtimeMode: String? = nil,
        realtimeProvider: String? = nil
    ) {
        self.ok = ok
        self.version = version
        self.pid = pid
        self.parentPid = parentPid
        self.exePath = exePath
        self.lsConnected = lsConnected
        self.ttsStatus = ttsStatus
        self.sttStatus = sttStatus
        self.companionStatus = companionStatus
        self.petWindowEnabled = petWindowEnabled
        self.runtimeMode = runtimeMode
        self.realtimeProvider = realtimeProvider
    }
}

struct VoiceInputResponse: Codable {
    let ok: Bool
    let route: String?
    let conversationId: String?
    let gen: UInt64?
    let filterReason: String?

    enum CodingKeys: String, CodingKey {
        case ok, route, conversationId, gen, filterReason, filter_reason
    }

    init(ok: Bool, route: String? = nil, conversationId: String? = nil, gen: UInt64? = nil, filterReason: String? = nil) {
        self.ok = ok
        self.route = route
        self.conversationId = conversationId
        self.gen = gen
        self.filterReason = filterReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? false
        self.route = try? c.decode(String.self, forKey: .route)
        self.conversationId = try? c.decode(String.self, forKey: .conversationId)
        self.gen = try? c.decode(UInt64.self, forKey: .gen)
        let rawReason = (try? c.decode(String.self, forKey: .filterReason))
            ?? (try? c.decode(String.self, forKey: .filter_reason))
        self.filterReason = (rawReason?.isEmpty == false) ? rawReason : nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encodeIfPresent(route, forKey: .route)
        try c.encodeIfPresent(conversationId, forKey: .conversationId)
        try c.encodeIfPresent(gen, forKey: .gen)
        try c.encodeIfPresent(filterReason, forKey: .filterReason)
    }
}

struct VoiceTranscribeResponse: Codable {
    let ok: Bool
    let text: String
    let rawText: String?
    let backend: String?
    let engine: String?
    let durationSec: Double?
    let trimmedMs: Int?
    let latencyMs: Int?
    let language: String?
    let emotion: String?
    let degraded: Bool
    let filtered: Bool
    let filterReason: String?

    enum CodingKeys: String, CodingKey {
        case ok, text, rawText, raw_text, backend, engine
        case durationSec, duration_sec, durationMs, duration_ms
        case trimmedMs, trimmed_ms, latencyMs, latency_ms
        case language, emotion, degraded
        case filtered, filterReason, filter_reason
    }

    init(
        ok: Bool,
        text: String,
        rawText: String? = nil,
        backend: String? = nil,
        engine: String? = nil,
        durationSec: Double? = nil,
        trimmedMs: Int? = nil,
        latencyMs: Int? = nil,
        language: String? = nil,
        emotion: String? = nil,
        degraded: Bool = false,
        filtered: Bool = false,
        filterReason: String? = nil
    ) {
        self.ok = ok
        self.text = text
        self.rawText = rawText
        self.backend = backend
        self.engine = engine
        self.durationSec = durationSec
        self.trimmedMs = trimmedMs
        self.latencyMs = latencyMs
        self.language = language
        self.emotion = emotion
        self.degraded = degraded
        self.filtered = filtered
        self.filterReason = filterReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.text = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.filtered = (try? c.decode(Bool.self, forKey: .filtered)) ?? false
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? (!self.text.isEmpty || self.filtered)
        self.rawText = (try? c.decode(String.self, forKey: .rawText))
            ?? (try? c.decode(String.self, forKey: .raw_text))
        self.backend = try? c.decode(String.self, forKey: .backend)
        self.engine = (try? c.decode(String.self, forKey: .engine)) ?? self.backend
        if let d = try? c.decode(Double.self, forKey: .durationSec) {
            self.durationSec = d
        } else if let d = try? c.decode(Double.self, forKey: .duration_sec) {
            self.durationSec = d
        } else if let ms = try? c.decode(Int.self, forKey: .durationMs) {
            self.durationSec = Double(ms) / 1000.0
        } else if let ms = try? c.decode(Int.self, forKey: .duration_ms) {
            self.durationSec = Double(ms) / 1000.0
        } else {
            self.durationSec = nil
        }
        self.trimmedMs = (try? c.decode(Int.self, forKey: .trimmedMs))
            ?? (try? c.decode(Int.self, forKey: .trimmed_ms))
        self.latencyMs = (try? c.decode(Int.self, forKey: .latencyMs))
            ?? (try? c.decode(Int.self, forKey: .latency_ms))
        self.language = try? c.decode(String.self, forKey: .language)
        self.emotion = try? c.decode(String.self, forKey: .emotion)
        self.degraded = (try? c.decode(Bool.self, forKey: .degraded)) ?? false
        let rawReason = (try? c.decode(String.self, forKey: .filterReason))
            ?? (try? c.decode(String.self, forKey: .filter_reason))
        self.filterReason = (rawReason?.isEmpty == false) ? rawReason : nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(text, forKey: .text)
        try c.encodeIfPresent(rawText, forKey: .rawText)
        try c.encodeIfPresent(backend, forKey: .backend)
        try c.encodeIfPresent(engine, forKey: .engine)
        try c.encodeIfPresent(durationSec, forKey: .durationSec)
        try c.encodeIfPresent(trimmedMs, forKey: .trimmedMs)
        try c.encodeIfPresent(latencyMs, forKey: .latencyMs)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encodeIfPresent(emotion, forKey: .emotion)
        try c.encode(degraded, forKey: .degraded)
        try c.encode(filtered, forKey: .filtered)
        try c.encodeIfPresent(filterReason, forKey: .filterReason)
    }
}

// MARK: - Voice L0-L3 Detail Card, Providers, Transcript & Dictation Models

enum VoiceVerbosity: String, Codable, CaseIterable, Sendable {
    case auto = "auto"
    case concise = "concise"
    case balanced = "balanced"
    case textOnly = "text_only"

    var displayLabel: String {
        switch self {
        case .auto: return "智能自动（L0–L3）"
        case .concise: return "极简口语（≤L1）"
        case .balanced: return "结构精讲（L1–L2）"
        case .textOnly: return "仅看文字（静音）"
        }
    }

    static func normalize(_ raw: String?) -> VoiceVerbosity {
        switch (raw ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "concise", "short", "brief", "l0", "l1": return .concise
        case "balanced", "detail", "detailed", "l2": return .balanced
        case "text_only", "textonly", "silent", "card": return .textOnly
        default: return .auto
        }
    }
}

struct VisionCardAnnotation: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String          // answer | correct | wrong | unclear | note
    let text: String
    var box2d: [Int]          // [ymin, xmin, ymax, xmax] normalized 0..1000
    var correctionBox2d: [Int]? // optional adjacent target for ✓ or corrected answer
    let note: String

    enum CodingKeys: String, CodingKey {
        case id, kind, text, note
        case box2d
        case box_2d
        case correctionBox2d
        case correction_box_2d
    }

    init(
        id: String = UUID().uuidString,
        kind: String = "answer",
        text: String,
        box2d: [Int],
        correctionBox2d: [Int]? = nil,
        note: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.box2d = box2d
        self.correctionBox2d = correctionBox2d
        self.note = note
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.kind = (try? c.decode(String.self, forKey: .kind)) ?? "answer"
        self.text = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.box2d = (try? c.decode([Int].self, forKey: .box2d))
            ?? (try? c.decode([Int].self, forKey: .box_2d)) ?? []
        let corr = (try? c.decodeIfPresent([Int].self, forKey: .correctionBox2d))
            ?? (try? c.decodeIfPresent([Int].self, forKey: .correction_box_2d))
        self.correctionBox2d = (corr?.count == 4) ? corr : nil
        self.note = (try? c.decode(String.self, forKey: .note)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind, forKey: .kind)
        try c.encode(text, forKey: .text)
        try c.encode(box2d, forKey: .box2d)
        if let corr = correctionBox2d, corr.count == 4 {
            try c.encode(corr, forKey: .correctionBox2d)
        }
        if !note.isEmpty {
            try c.encode(note, forKey: .note)
        }
    }
}

struct VoiceDetailCard: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let gen: UInt64
    let level: String           // L0 | L1 | L2 | L3
    let title: String
    let voiceSummary: String
    let markdownBody: String
    let renderMode: String?     // nil | "annotated_image"
    let annotations: [VisionCardAnnotation]
    let timestamp: String

    enum CodingKeys: String, CodingKey {
        case id, gen, level, title
        case voiceSummary, voice_summary
        case markdownBody, markdown_body
        case renderMode, render_mode
        case annotations
        case timestamp
    }

    init(
        id: String = UUID().uuidString,
        gen: UInt64 = 0,
        level: String = "L3",
        title: String = "",
        voiceSummary: String = "",
        markdownBody: String = "",
        renderMode: String? = nil,
        annotations: [VisionCardAnnotation] = [],
        timestamp: String = ""
    ) {
        self.id = id
        self.gen = gen
        self.level = level
        self.title = title
        self.voiceSummary = voiceSummary
        self.markdownBody = markdownBody
        self.renderMode = renderMode
        self.annotations = annotations
        self.timestamp = timestamp
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.gen = (try? c.decode(UInt64.self, forKey: .gen)) ?? 0
        self.level = (try? c.decode(String.self, forKey: .level)) ?? "L3"
        self.title = (try? c.decode(String.self, forKey: .title)) ?? ""
        self.voiceSummary = (try? c.decode(String.self, forKey: .voiceSummary))
            ?? (try? c.decode(String.self, forKey: .voice_summary)) ?? ""
        self.markdownBody = (try? c.decode(String.self, forKey: .markdownBody))
            ?? (try? c.decode(String.self, forKey: .markdown_body)) ?? ""
        self.renderMode = (try? c.decodeIfPresent(String.self, forKey: .renderMode))
            ?? (try? c.decodeIfPresent(String.self, forKey: .render_mode))
        self.annotations = (try? c.decode([VisionCardAnnotation].self, forKey: .annotations)) ?? []
        self.timestamp = (try? c.decode(String.self, forKey: .timestamp)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(gen, forKey: .gen)
        try c.encode(level, forKey: .level)
        try c.encode(title, forKey: .title)
        try c.encode(voiceSummary, forKey: .voiceSummary)
        try c.encode(markdownBody, forKey: .markdownBody)
        try c.encodeIfPresent(renderMode, forKey: .renderMode)
        if !annotations.isEmpty {
            try c.encode(annotations, forKey: .annotations)
        }
        try c.encode(timestamp, forKey: .timestamp)
    }
}

struct VoiceProviderItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let kind: String            // local | cloud
    let enabled: Bool
    let configured: Bool
    let hasKey: Bool
    let maskedKey: String
    let baseURL: String
    let model: String
    let voiceId: String
    let status: String
    let error: String

    enum CodingKeys: String, CodingKey {
        case id, name, kind, type, enabled, configured
        case hasKey, has_key
        case maskedKey, masked_key, apiKeyMask, api_key_mask
        case baseURL, base_url
        case model
        case voiceId, voice_id
        case status, error
    }

    init(
        id: String,
        name: String,
        kind: String = "local",
        enabled: Bool = false,
        configured: Bool = false,
        hasKey: Bool = false,
        maskedKey: String = "",
        baseURL: String = "",
        model: String = "",
        voiceId: String = "",
        status: String = "idle",
        error: String = ""
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.enabled = enabled
        self.configured = configured
        self.hasKey = hasKey
        self.maskedKey = maskedKey
        self.baseURL = baseURL
        self.model = model
        self.voiceId = voiceId
        self.status = status
        self.error = error
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? ""
        self.name = (try? c.decode(String.self, forKey: .name)) ?? self.id
        self.kind = (try? c.decode(String.self, forKey: .kind))
            ?? (try? c.decode(String.self, forKey: .type))
            ?? (self.id == "local" ? "local" : "cloud")
        self.enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? false
        self.configured = (try? c.decode(Bool.self, forKey: .configured)) ?? false
        self.hasKey = (try? c.decode(Bool.self, forKey: .hasKey))
            ?? (try? c.decode(Bool.self, forKey: .has_key)) ?? false
        self.maskedKey = (try? c.decode(String.self, forKey: .maskedKey))
            ?? (try? c.decode(String.self, forKey: .masked_key))
            ?? (try? c.decode(String.self, forKey: .apiKeyMask))
            ?? (try? c.decode(String.self, forKey: .api_key_mask)) ?? ""
        self.baseURL = (try? c.decode(String.self, forKey: .baseURL))
            ?? (try? c.decode(String.self, forKey: .base_url)) ?? ""
        self.model = (try? c.decode(String.self, forKey: .model)) ?? ""
        self.voiceId = (try? c.decode(String.self, forKey: .voiceId))
            ?? (try? c.decode(String.self, forKey: .voice_id)) ?? ""
        self.status = (try? c.decode(String.self, forKey: .status)) ?? "idle"
        self.error = (try? c.decode(String.self, forKey: .error)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(kind, forKey: .kind)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(configured, forKey: .configured)
        try c.encode(hasKey, forKey: .hasKey)
        try c.encode(maskedKey, forKey: .maskedKey)
        try c.encode(baseURL, forKey: .baseURL)
        try c.encode(model, forKey: .model)
        try c.encode(voiceId, forKey: .voiceId)
        try c.encode(status, forKey: .status)
        try c.encode(error, forKey: .error)
    }
}

struct VoiceProviderStatus: Codable, Equatable, Sendable {
    let cloudEnabled: Bool
    let sttProvider: String
    let ttsProvider: String
    let fallbackToLocal: Bool
    let providers: [VoiceProviderItem]

    enum CodingKeys: String, CodingKey {
        case cloudEnabled, cloud_enabled
        case sttProvider, stt_provider
        case ttsProvider, tts_provider
        case fallbackToLocal, fallback_to_local
        case providers
    }

    init(
        cloudEnabled: Bool = false,
        sttProvider: String = "local",
        ttsProvider: String = "local",
        fallbackToLocal: Bool = true,
        providers: [VoiceProviderItem] = []
    ) {
        self.cloudEnabled = cloudEnabled
        self.sttProvider = sttProvider
        self.ttsProvider = ttsProvider
        self.fallbackToLocal = fallbackToLocal
        self.providers = providers
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.cloudEnabled = (try? c.decode(Bool.self, forKey: .cloudEnabled))
            ?? (try? c.decode(Bool.self, forKey: .cloud_enabled)) ?? false
        self.sttProvider = (try? c.decode(String.self, forKey: .sttProvider))
            ?? (try? c.decode(String.self, forKey: .stt_provider)) ?? "local"
        self.ttsProvider = (try? c.decode(String.self, forKey: .ttsProvider))
            ?? (try? c.decode(String.self, forKey: .tts_provider)) ?? "local"
        self.fallbackToLocal = (try? c.decode(Bool.self, forKey: .fallbackToLocal))
            ?? (try? c.decode(Bool.self, forKey: .fallback_to_local)) ?? true
        if let arr = try? c.decode([VoiceProviderItem].self, forKey: .providers) {
            self.providers = arr
        } else if let map = try? c.decode([String: VoiceProviderItem].self, forKey: .providers) {
            self.providers = map.values.sorted { $0.id < $1.id }
        } else {
            self.providers = []
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cloudEnabled, forKey: .cloudEnabled)
        try c.encode(sttProvider, forKey: .sttProvider)
        try c.encode(ttsProvider, forKey: .ttsProvider)
        try c.encode(fallbackToLocal, forKey: .fallbackToLocal)
        try c.encode(providers, forKey: .providers)
    }
}

struct VoiceTranscriptEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let gen: UInt64
    let role: String            // user | assistant
    var text: String
    var spokenText: String
    var unspokenText: String
    var interrupted: Bool
    var playedMs: Int
    var level: String?
    var degraded: Bool
    var engine: String?
    var cardId: String?
    let timestamp: Date

    init(
        id: String = UUID().uuidString,
        gen: UInt64 = 0,
        role: String,
        text: String,
        spokenText: String? = nil,
        unspokenText: String = "",
        interrupted: Bool = false,
        playedMs: Int = 0,
        level: String? = nil,
        degraded: Bool = false,
        engine: String? = nil,
        cardId: String? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.gen = gen
        self.role = role
        self.text = text
        self.spokenText = spokenText ?? text
        self.unspokenText = unspokenText
        self.interrupted = interrupted
        self.playedMs = playedMs
        self.level = level
        self.degraded = degraded
        self.engine = engine
        self.cardId = cardId
        self.timestamp = timestamp
    }
}

enum DictationRouteTarget: String, Codable, CaseIterable, Sendable {
    case typeAtCursor = "type"
    case askPet = "ask_pet"
    case dispatch = "dispatch"

    var label: String {
        switch self {
        case .typeAtCursor: return "打字上屏"
        case .askPet: return "问桌宠"
        case .dispatch: return "派发任务"
        }
    }

    func next() -> DictationRouteTarget {
        switch self {
        case .typeAtCursor: return .askPet
        case .askPet: return .dispatch
        case .dispatch: return .typeAtCursor
        }
    }
}

struct DictationHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let text: String
    let rawText: String
    let activeApp: String
    let activeBundleID: String
    let windowTitle: String
    let target: DictationRouteTarget
    let injectedAt: Date
    let degraded: Bool
    let engine: String?

    init(
        id: String = UUID().uuidString,
        text: String,
        rawText: String = "",
        activeApp: String = "",
        activeBundleID: String = "",
        windowTitle: String = "",
        target: DictationRouteTarget = .typeAtCursor,
        injectedAt: Date = Date(),
        degraded: Bool = false,
        engine: String? = nil
    ) {
        self.id = id
        self.text = text
        self.rawText = rawText.isEmpty ? text : rawText
        self.activeApp = activeApp
        self.activeBundleID = activeBundleID
        self.windowTitle = windowTitle
        self.target = target
        self.injectedAt = injectedAt
        self.degraded = degraded
        self.engine = engine
    }
}

enum DictationSessionState: Equatable, Sendable {
    case idle
    case recording(locked: Bool, target: DictationRouteTarget, draft: String)
    case refining(draft: String, target: DictationRouteTarget)
    case injected(entry: DictationHistoryEntry)
    case blocked(reason: String)
    case cancelled
    case error(String)

    var isActive: Bool {
        switch self {
        case .recording, .refining:
            return true
        default:
            return false
        }
    }
}

struct VoiceDictationResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let text: String
    let rawText: String
    let intent: String
    let degraded: Bool
    let engine: String
    let latencyMs: Int
    let filtered: Bool
    let filterReason: String?

    enum CodingKeys: String, CodingKey {
        case ok, text
        case rawText, raw_text
        case intent, degraded, engine
        case latencyMs, latency_ms
        case filtered, filterReason, filter_reason
    }

    init(
        ok: Bool = true,
        text: String,
        rawText: String = "",
        intent: String = "dictate",
        degraded: Bool = false,
        engine: String = "local",
        latencyMs: Int = 0,
        filtered: Bool = false,
        filterReason: String? = nil
    ) {
        self.ok = ok
        self.text = text
        self.rawText = rawText.isEmpty ? text : rawText
        self.intent = intent
        self.degraded = degraded
        self.engine = engine
        self.latencyMs = latencyMs
        self.filtered = filtered
        self.filterReason = filterReason
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.text = (try? c.decode(String.self, forKey: .text)) ?? ""
        self.filtered = (try? c.decode(Bool.self, forKey: .filtered)) ?? false
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? (!self.text.isEmpty || self.filtered)
        self.rawText = (try? c.decode(String.self, forKey: .rawText))
            ?? (try? c.decode(String.self, forKey: .raw_text)) ?? self.text
        self.intent = (try? c.decode(String.self, forKey: .intent)) ?? "dictate"
        self.degraded = (try? c.decode(Bool.self, forKey: .degraded)) ?? false
        self.engine = (try? c.decode(String.self, forKey: .engine)) ?? "local"
        self.latencyMs = (try? c.decode(Int.self, forKey: .latencyMs))
            ?? (try? c.decode(Int.self, forKey: .latency_ms)) ?? 0
        let rawReason = (try? c.decode(String.self, forKey: .filterReason))
            ?? (try? c.decode(String.self, forKey: .filter_reason))
        self.filterReason = (rawReason?.isEmpty == false) ? rawReason : nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(text, forKey: .text)
        try c.encode(rawText, forKey: .rawText)
        try c.encode(intent, forKey: .intent)
        try c.encode(degraded, forKey: .degraded)
        try c.encode(engine, forKey: .engine)
        try c.encode(latencyMs, forKey: .latencyMs)
        try c.encode(filtered, forKey: .filtered)
        try c.encodeIfPresent(filterReason, forKey: .filterReason)
    }
}

struct VoiceDegradedEvent: Codable, Equatable, Sendable {
    let gen: UInt64
    let reason: String
    let engine: String
    let provider: String
    let fallback: String
    let message: String

    enum CodingKeys: String, CodingKey {
        case gen, reason, engine, provider, fallback, message
    }

    init(
        gen: UInt64 = 0,
        reason: String = "",
        engine: String = "",
        provider: String = "",
        fallback: String = "",
        message: String = ""
    ) {
        self.gen = gen
        self.reason = reason
        self.engine = engine.isEmpty ? (fallback.isEmpty ? provider : fallback) : engine
        self.provider = provider
        self.fallback = fallback
        self.message = message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.gen = (try? c.decode(UInt64.self, forKey: .gen)) ?? 0
        self.reason = (try? c.decode(String.self, forKey: .reason)) ?? ""
        self.provider = (try? c.decode(String.self, forKey: .provider)) ?? ""
        self.fallback = (try? c.decode(String.self, forKey: .fallback)) ?? ""
        let decodedEngine = (try? c.decode(String.self, forKey: .engine)) ?? ""
        self.engine = !decodedEngine.isEmpty ? decodedEngine : (!self.fallback.isEmpty ? self.fallback : self.provider)
        let decodedMsg = (try? c.decode(String.self, forKey: .message)) ?? ""
        if !decodedMsg.isEmpty {
            self.message = decodedMsg
        } else if !self.provider.isEmpty && !self.fallback.isEmpty {
            self.message = self.reason.isEmpty
                ? "语音引擎已从 \(self.provider) 降级为 \(self.fallback)"
                : "语音引擎已从 \(self.provider) 降级为 \(self.fallback)（\(self.reason)）"
        } else if !self.reason.isEmpty {
            self.message = self.reason
        } else {
            self.message = "本地语音引擎已降级"
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(gen, forKey: .gen)
        try c.encode(reason, forKey: .reason)
        try c.encode(engine, forKey: .engine)
        try c.encode(provider, forKey: .provider)
        try c.encode(fallback, forKey: .fallback)
        try c.encode(message, forKey: .message)
    }
}

struct VoiceRuntimeStatus: Codable, Equatable, Sendable {
    let installed: Bool
    let ready: Bool
    let state: String           // idle | installing | ready | error
    let step: String
    let progress: Int           // 0-100
    let message: String
    let error: String
    let platformBackend: String // mlx | onnx
    let dataDir: String
    let venvPath: String
    let modelsDir: String
    let diskUsageMB: Double
    let modelsDiskUsageMB: Double
    let usingDevVenv: Bool
    let processStatus: String   // running | starting | sleeping
    let processPid: Int
    let processMemMB: Double

    enum CodingKeys: String, CodingKey {
        case installed, ready, state, step, progress, message, error
        case platformBackend, dataDir, venvPath, modelsDir, diskUsageMB, modelsDiskUsageMB, usingDevVenv
        case processStatus, processPid, processMemMB
    }

    init(
        installed: Bool = false,
        ready: Bool = false,
        state: String = "idle",
        step: String = "",
        progress: Int = 0,
        message: String = "",
        error: String = "",
        platformBackend: String = "mlx",
        dataDir: String = "",
        venvPath: String = "",
        modelsDir: String = "",
        diskUsageMB: Double = 0,
        modelsDiskUsageMB: Double = 0,
        usingDevVenv: Bool = false,
        processStatus: String = "sleeping",
        processPid: Int = 0,
        processMemMB: Double = 0
    ) {
        self.installed = installed
        self.ready = ready
        self.state = state
        self.step = step
        self.progress = progress
        self.message = message
        self.error = error
        self.platformBackend = platformBackend
        self.dataDir = dataDir
        self.venvPath = venvPath
        self.modelsDir = modelsDir
        self.diskUsageMB = diskUsageMB
        self.modelsDiskUsageMB = modelsDiskUsageMB
        self.usingDevVenv = usingDevVenv
        self.processStatus = processStatus
        self.processPid = processPid
        self.processMemMB = processMemMB
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.installed = (try? c.decode(Bool.self, forKey: .installed)) ?? false
        self.ready = (try? c.decode(Bool.self, forKey: .ready)) ?? false
        self.state = (try? c.decode(String.self, forKey: .state)) ?? "idle"
        self.step = (try? c.decode(String.self, forKey: .step)) ?? ""
        if let p = try? c.decode(Int.self, forKey: .progress) {
            self.progress = p
        } else if let pd = try? c.decode(Double.self, forKey: .progress) {
            self.progress = Int(pd.rounded())
        } else {
            self.progress = 0
        }
        self.message = (try? c.decode(String.self, forKey: .message)) ?? ""
        self.error = (try? c.decode(String.self, forKey: .error)) ?? ""
        self.platformBackend = (try? c.decode(String.self, forKey: .platformBackend)) ?? "mlx"
        self.dataDir = (try? c.decode(String.self, forKey: .dataDir)) ?? ""
        self.venvPath = (try? c.decode(String.self, forKey: .venvPath)) ?? ""
        self.modelsDir = (try? c.decode(String.self, forKey: .modelsDir)) ?? ""
        if let d = try? c.decode(Double.self, forKey: .diskUsageMB) {
            self.diskUsageMB = d
        } else if let i = try? c.decode(Int.self, forKey: .diskUsageMB) {
            self.diskUsageMB = Double(i)
        } else {
            self.diskUsageMB = 0
        }
        if let md = try? c.decode(Double.self, forKey: .modelsDiskUsageMB) {
            self.modelsDiskUsageMB = md
        } else if let mi = try? c.decode(Int.self, forKey: .modelsDiskUsageMB) {
            self.modelsDiskUsageMB = Double(mi)
        } else {
            self.modelsDiskUsageMB = 0
        }
        self.usingDevVenv = (try? c.decode(Bool.self, forKey: .usingDevVenv)) ?? false
        self.processStatus = (try? c.decode(String.self, forKey: .processStatus)) ?? "sleeping"
        self.processPid = (try? c.decode(Int.self, forKey: .processPid)) ?? 0
        if let pm = try? c.decode(Double.self, forKey: .processMemMB) {
            self.processMemMB = pm
        } else if let pmi = try? c.decode(Int.self, forKey: .processMemMB) {
            self.processMemMB = Double(pmi)
        } else {
            self.processMemMB = 0
        }
    }
}
