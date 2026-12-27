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
    let kind: String?
    let interrupt: Bool
    let gen: Int64?

    init(
        id: String = UUID().uuidString,
        url: String,
        cue: String? = nil,
        text: String? = nil,
        emotion: String? = nil,
        kind: String? = nil,
        interrupt: Bool = false,
        gen: Int64? = nil
    ) {
        self.id = id
        self.url = url
        self.cue = cue
        self.text = text
        self.emotion = emotion
        self.kind = kind
        self.interrupt = interrupt
        self.gen = gen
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
    let agentId: String?
    let agentName: String?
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
    let systemMonitorEnabled: Bool?
    let runtimeMode: String?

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
        systemMonitorEnabled: Bool? = nil,
        runtimeMode: String? = nil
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
        self.systemMonitorEnabled = systemMonitorEnabled
        self.runtimeMode = runtimeMode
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
    let hasSpeech: Bool?
    let speechSec: Double?
    let speechRatio: Double?
    let speakerScore: Double?
    let threshold: Double?
    let lockState: String?
    let enrolledSpeechSec: Double?
    let rejectedStreak: Int?
    let ownerEnrolled: Bool?
    let ownerSpeechSec: Double?
    let lockSource: String?
    let guestWakeMatched: String?
    let overlapSliced: Bool?
    let tseApplied: Bool?
    let tseBackend: String?
    let tseLatencyMs: Int?
    let multiSpeakerDetected: Bool?
    let distinctSpeakers: Int?

    enum CodingKeys: String, CodingKey {
        case ok, text, rawText, raw_text, backend, engine
        case durationSec, duration_sec, durationMs, duration_ms
        case trimmedMs, trimmed_ms, latencyMs, latency_ms
        case language, emotion, degraded
        case filtered, filterReason, filter_reason
        case hasSpeech, has_speech
        case speechSec, speech_sec
        case speechRatio, speech_ratio
        case speakerScore, speaker_score
        case threshold
        case lockState, lock_state
        case enrolledSpeechSec, enrolled_speech_sec
        case rejectedStreak, rejected_streak
        case ownerEnrolled, owner_enrolled
        case ownerSpeechSec, owner_speech_sec
        case lockSource, lock_source
        case guestWakeMatched, guest_wake_matched
        case overlapSliced, overlap_sliced
        case tseApplied, tse_applied
        case tseBackend, tse_backend
        case tseLatencyMs, tse_latency_ms
        case multiSpeakerDetected, multi_speaker_detected
        case distinctSpeakers, distinct_speakers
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
        filterReason: String? = nil,
        hasSpeech: Bool? = nil,
        speechSec: Double? = nil,
        speechRatio: Double? = nil,
        speakerScore: Double? = nil,
        threshold: Double? = nil,
        lockState: String? = nil,
        enrolledSpeechSec: Double? = nil,
        rejectedStreak: Int? = nil,
        ownerEnrolled: Bool? = nil,
        ownerSpeechSec: Double? = nil,
        lockSource: String? = nil,
        guestWakeMatched: String? = nil,
        overlapSliced: Bool? = nil,
        tseApplied: Bool? = nil,
        tseBackend: String? = nil,
        tseLatencyMs: Int? = nil,
        multiSpeakerDetected: Bool? = nil,
        distinctSpeakers: Int? = nil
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
        self.hasSpeech = hasSpeech
        self.speechSec = speechSec
        self.speechRatio = speechRatio
        self.speakerScore = speakerScore
        self.threshold = threshold
        self.lockState = lockState
        self.enrolledSpeechSec = enrolledSpeechSec
        self.rejectedStreak = rejectedStreak
        self.ownerEnrolled = ownerEnrolled
        self.ownerSpeechSec = ownerSpeechSec
        self.lockSource = lockSource
        self.guestWakeMatched = guestWakeMatched
        self.overlapSliced = overlapSliced
        self.tseApplied = tseApplied
        self.tseBackend = tseBackend
        self.tseLatencyMs = tseLatencyMs
        self.multiSpeakerDetected = multiSpeakerDetected
        self.distinctSpeakers = distinctSpeakers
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
        self.hasSpeech = (try? c.decode(Bool.self, forKey: .hasSpeech))
            ?? (try? c.decode(Bool.self, forKey: .has_speech))
        self.speechSec = (try? c.decode(Double.self, forKey: .speechSec))
            ?? (try? c.decode(Double.self, forKey: .speech_sec))
        self.speechRatio = (try? c.decode(Double.self, forKey: .speechRatio))
            ?? (try? c.decode(Double.self, forKey: .speech_ratio))
        self.speakerScore = (try? c.decode(Double.self, forKey: .speakerScore))
            ?? (try? c.decode(Double.self, forKey: .speaker_score))
        self.threshold = try? c.decode(Double.self, forKey: .threshold)
        self.lockState = (try? c.decode(String.self, forKey: .lockState))
            ?? (try? c.decode(String.self, forKey: .lock_state))
        self.enrolledSpeechSec = (try? c.decode(Double.self, forKey: .enrolledSpeechSec))
            ?? (try? c.decode(Double.self, forKey: .enrolled_speech_sec))
        self.rejectedStreak = (try? c.decode(Int.self, forKey: .rejectedStreak))
            ?? (try? c.decode(Int.self, forKey: .rejected_streak))
        self.ownerEnrolled = (try? c.decode(Bool.self, forKey: .ownerEnrolled))
            ?? (try? c.decode(Bool.self, forKey: .owner_enrolled))
        self.ownerSpeechSec = (try? c.decode(Double.self, forKey: .ownerSpeechSec))
            ?? (try? c.decode(Double.self, forKey: .owner_speech_sec))
        let rawLockSource = (try? c.decode(String.self, forKey: .lockSource))
            ?? (try? c.decode(String.self, forKey: .lock_source))
        self.lockSource = (rawLockSource?.isEmpty == false) ? rawLockSource : nil
        let rawGuestWake = (try? c.decode(String.self, forKey: .guestWakeMatched))
            ?? (try? c.decode(String.self, forKey: .guest_wake_matched))
        self.guestWakeMatched = (rawGuestWake?.isEmpty == false) ? rawGuestWake : nil
        self.overlapSliced = (try? c.decode(Bool.self, forKey: .overlapSliced))
            ?? (try? c.decode(Bool.self, forKey: .overlap_sliced))
        self.tseApplied = (try? c.decode(Bool.self, forKey: .tseApplied))
            ?? (try? c.decode(Bool.self, forKey: .tse_applied))
        let rawTseBackend = (try? c.decode(String.self, forKey: .tseBackend))
            ?? (try? c.decode(String.self, forKey: .tse_backend))
        self.tseBackend = (rawTseBackend?.isEmpty == false) ? rawTseBackend : nil
        self.tseLatencyMs = (try? c.decode(Int.self, forKey: .tseLatencyMs))
            ?? (try? c.decode(Int.self, forKey: .tse_latency_ms))
        self.multiSpeakerDetected = (try? c.decode(Bool.self, forKey: .multiSpeakerDetected))
            ?? (try? c.decode(Bool.self, forKey: .multi_speaker_detected))
        self.distinctSpeakers = (try? c.decode(Int.self, forKey: .distinctSpeakers))
            ?? (try? c.decode(Int.self, forKey: .distinct_speakers))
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
        try c.encodeIfPresent(hasSpeech, forKey: .hasSpeech)
        try c.encodeIfPresent(speechSec, forKey: .speechSec)
        try c.encodeIfPresent(speechRatio, forKey: .speechRatio)
        try c.encodeIfPresent(speakerScore, forKey: .speakerScore)
        try c.encodeIfPresent(threshold, forKey: .threshold)
        try c.encodeIfPresent(lockState, forKey: .lockState)
        try c.encodeIfPresent(enrolledSpeechSec, forKey: .enrolledSpeechSec)
        try c.encodeIfPresent(rejectedStreak, forKey: .rejectedStreak)
        try c.encodeIfPresent(ownerEnrolled, forKey: .ownerEnrolled)
        try c.encodeIfPresent(ownerSpeechSec, forKey: .ownerSpeechSec)
        try c.encodeIfPresent(lockSource, forKey: .lockSource)
        try c.encodeIfPresent(guestWakeMatched, forKey: .guestWakeMatched)
        try c.encodeIfPresent(overlapSliced, forKey: .overlapSliced)
        try c.encodeIfPresent(tseApplied, forKey: .tseApplied)
        try c.encodeIfPresent(tseBackend, forKey: .tseBackend)
        try c.encodeIfPresent(tseLatencyMs, forKey: .tseLatencyMs)
    }
}

struct SpeakerProbeResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let available: Bool
    let hasSpeech: Bool
    let speechSec: Double
    let speechRatio: Double
    let allowed: Bool
    let filtered: Bool
    let filterReason: String?
    let speakerScore: Double?
    let threshold: Double?
    let lockState: String
    let enrolledSpeechSec: Double
    let rejectedStreak: Int
    let latencyMs: Int
    let ownerEnrolled: Bool?
    let ownerSpeechSec: Double?
    let lockSource: String?

    enum CodingKeys: String, CodingKey {
        case ok, available
        case hasSpeech, has_speech
        case speechSec, speech_sec
        case speechRatio, speech_ratio
        case allowed, filtered
        case filterReason, filter_reason
        case speakerScore, speaker_score
        case threshold
        case lockState, lock_state
        case enrolledSpeechSec, enrolled_speech_sec
        case rejectedStreak, rejected_streak
        case latencyMs, latency_ms
        case ownerEnrolled, owner_enrolled
        case ownerSpeechSec, owner_speech_sec
        case lockSource, lock_source
    }

    init(
        ok: Bool = true,
        available: Bool = false,
        hasSpeech: Bool = true,
        speechSec: Double = 0,
        speechRatio: Double = 0,
        allowed: Bool = true,
        filtered: Bool = false,
        filterReason: String? = nil,
        speakerScore: Double? = nil,
        threshold: Double? = nil,
        lockState: String = "unlocked",
        enrolledSpeechSec: Double = 0,
        rejectedStreak: Int = 0,
        latencyMs: Int = 0,
        ownerEnrolled: Bool? = nil,
        ownerSpeechSec: Double? = nil,
        lockSource: String? = nil
    ) {
        self.ok = ok
        self.available = available
        self.hasSpeech = hasSpeech
        self.speechSec = speechSec
        self.speechRatio = speechRatio
        self.allowed = allowed
        self.filtered = filtered
        self.filterReason = filterReason
        self.speakerScore = speakerScore
        self.threshold = threshold
        self.lockState = lockState
        self.enrolledSpeechSec = enrolledSpeechSec
        self.rejectedStreak = rejectedStreak
        self.latencyMs = latencyMs
        self.ownerEnrolled = ownerEnrolled
        self.ownerSpeechSec = ownerSpeechSec
        self.lockSource = lockSource
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? true
        self.available = (try? c.decode(Bool.self, forKey: .available)) ?? false
        self.hasSpeech = (try? c.decode(Bool.self, forKey: .hasSpeech))
            ?? (try? c.decode(Bool.self, forKey: .has_speech)) ?? true
        self.speechSec = (try? c.decode(Double.self, forKey: .speechSec))
            ?? (try? c.decode(Double.self, forKey: .speech_sec)) ?? 0
        self.speechRatio = (try? c.decode(Double.self, forKey: .speechRatio))
            ?? (try? c.decode(Double.self, forKey: .speech_ratio)) ?? 0
        self.filtered = (try? c.decode(Bool.self, forKey: .filtered)) ?? false
        self.allowed = (try? c.decode(Bool.self, forKey: .allowed)) ?? !self.filtered
        let rawReason = (try? c.decode(String.self, forKey: .filterReason))
            ?? (try? c.decode(String.self, forKey: .filter_reason))
        self.filterReason = (rawReason?.isEmpty == false) ? rawReason : nil
        self.speakerScore = (try? c.decode(Double.self, forKey: .speakerScore))
            ?? (try? c.decode(Double.self, forKey: .speaker_score))
        self.threshold = try? c.decode(Double.self, forKey: .threshold)
        self.lockState = (try? c.decode(String.self, forKey: .lockState))
            ?? (try? c.decode(String.self, forKey: .lock_state)) ?? "unlocked"
        self.enrolledSpeechSec = (try? c.decode(Double.self, forKey: .enrolledSpeechSec))
            ?? (try? c.decode(Double.self, forKey: .enrolled_speech_sec)) ?? 0
        self.rejectedStreak = (try? c.decode(Int.self, forKey: .rejectedStreak))
            ?? (try? c.decode(Int.self, forKey: .rejected_streak)) ?? 0
        self.latencyMs = (try? c.decode(Int.self, forKey: .latencyMs))
            ?? (try? c.decode(Int.self, forKey: .latency_ms)) ?? 0
        self.ownerEnrolled = (try? c.decode(Bool.self, forKey: .ownerEnrolled))
            ?? (try? c.decode(Bool.self, forKey: .owner_enrolled))
        self.ownerSpeechSec = (try? c.decode(Double.self, forKey: .ownerSpeechSec))
            ?? (try? c.decode(Double.self, forKey: .owner_speech_sec))
        let rawLockSource = (try? c.decode(String.self, forKey: .lockSource))
            ?? (try? c.decode(String.self, forKey: .lock_source))
        self.lockSource = (rawLockSource?.isEmpty == false) ? rawLockSource : nil
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(available, forKey: .available)
        try c.encode(hasSpeech, forKey: .hasSpeech)
        try c.encode(speechSec, forKey: .speechSec)
        try c.encode(speechRatio, forKey: .speechRatio)
        try c.encode(allowed, forKey: .allowed)
        try c.encode(filtered, forKey: .filtered)
        try c.encodeIfPresent(filterReason, forKey: .filterReason)
        try c.encodeIfPresent(speakerScore, forKey: .speakerScore)
        try c.encodeIfPresent(threshold, forKey: .threshold)
        try c.encode(lockState, forKey: .lockState)
        try c.encode(enrolledSpeechSec, forKey: .enrolledSpeechSec)
        try c.encode(rejectedStreak, forKey: .rejectedStreak)
        try c.encode(latencyMs, forKey: .latencyMs)
        try c.encodeIfPresent(ownerEnrolled, forKey: .ownerEnrolled)
        try c.encodeIfPresent(ownerSpeechSec, forKey: .ownerSpeechSec)
        try c.encodeIfPresent(lockSource, forKey: .lockSource)
    }
}

struct SpeakerStatusResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let available: Bool
    let vadAvailable: Bool
    let speakerAvailable: Bool
    let vadBackend: String?
    let speakerBackend: String?
    let modelLoaded: Bool
    let sessionId: String
    let lockState: String
    let enrolledSpeechSec: Double
    let rejectedStreak: Int
    let mode: String
    let ownerEnrolled: Bool?
    let ownerSpeechSec: Double?
    let lockSource: String?
    let guestBypass: Bool?
    let guestWakeMatched: String?
    let overlapSliced: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, available
        case vadAvailable, vad_available
        case speakerAvailable, speaker_available
        case vadBackend, vad_backend
        case speakerBackend, speaker_backend
        case modelLoaded, model_loaded
        case sessionId, session_id
        case lockState, lock_state
        case enrolledSpeechSec, enrolled_speech_sec
        case rejectedStreak, rejected_streak
        case mode
        case ownerEnrolled, owner_enrolled
        case ownerSpeechSec, owner_speech_sec
        case lockSource, lock_source
        case guestBypass, guest_bypass
        case guestWakeMatched, guest_wake_matched
        case overlapSliced, overlap_sliced
    }

    init(
        ok: Bool = true,
        available: Bool = false,
        vadAvailable: Bool = false,
        speakerAvailable: Bool = false,
        vadBackend: String? = nil,
        speakerBackend: String? = nil,
        modelLoaded: Bool = false,
        sessionId: String = "",
        lockState: String = "unlocked",
        enrolledSpeechSec: Double = 0,
        rejectedStreak: Int = 0,
        mode: String = "balanced",
        ownerEnrolled: Bool? = nil,
        ownerSpeechSec: Double? = nil,
        lockSource: String? = nil,
        guestBypass: Bool? = nil,
        guestWakeMatched: String? = nil,
        overlapSliced: Bool? = nil
    ) {
        self.ok = ok
        self.available = available
        self.vadAvailable = vadAvailable
        self.speakerAvailable = speakerAvailable
        self.vadBackend = vadBackend
        self.speakerBackend = speakerBackend
        self.modelLoaded = modelLoaded
        self.sessionId = sessionId
        self.lockState = lockState
        self.enrolledSpeechSec = enrolledSpeechSec
        self.rejectedStreak = rejectedStreak
        self.mode = mode
        self.ownerEnrolled = ownerEnrolled
        self.ownerSpeechSec = ownerSpeechSec
        self.lockSource = lockSource
        self.guestBypass = guestBypass
        self.guestWakeMatched = guestWakeMatched
        self.overlapSliced = overlapSliced
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? true
        self.available = (try? c.decode(Bool.self, forKey: .available)) ?? false
        self.vadAvailable = (try? c.decode(Bool.self, forKey: .vadAvailable))
            ?? (try? c.decode(Bool.self, forKey: .vad_available)) ?? false
        self.speakerAvailable = (try? c.decode(Bool.self, forKey: .speakerAvailable))
            ?? (try? c.decode(Bool.self, forKey: .speaker_available)) ?? false
        self.vadBackend = (try? c.decode(String.self, forKey: .vadBackend))
            ?? (try? c.decode(String.self, forKey: .vad_backend))
        self.speakerBackend = (try? c.decode(String.self, forKey: .speakerBackend))
            ?? (try? c.decode(String.self, forKey: .speaker_backend))
        self.modelLoaded = (try? c.decode(Bool.self, forKey: .modelLoaded))
            ?? (try? c.decode(Bool.self, forKey: .model_loaded)) ?? false
        self.sessionId = (try? c.decode(String.self, forKey: .sessionId))
            ?? (try? c.decode(String.self, forKey: .session_id)) ?? ""
        self.lockState = (try? c.decode(String.self, forKey: .lockState))
            ?? (try? c.decode(String.self, forKey: .lock_state)) ?? "unlocked"
        self.enrolledSpeechSec = (try? c.decode(Double.self, forKey: .enrolledSpeechSec))
            ?? (try? c.decode(Double.self, forKey: .enrolled_speech_sec)) ?? 0
        self.rejectedStreak = (try? c.decode(Int.self, forKey: .rejectedStreak))
            ?? (try? c.decode(Int.self, forKey: .rejected_streak)) ?? 0
        self.mode = (try? c.decode(String.self, forKey: .mode)) ?? "balanced"
        self.ownerEnrolled = (try? c.decode(Bool.self, forKey: .ownerEnrolled))
            ?? (try? c.decode(Bool.self, forKey: .owner_enrolled))
        self.ownerSpeechSec = (try? c.decode(Double.self, forKey: .ownerSpeechSec))
            ?? (try? c.decode(Double.self, forKey: .owner_speech_sec))
        let rawLockSource = (try? c.decode(String.self, forKey: .lockSource))
            ?? (try? c.decode(String.self, forKey: .lock_source))
        self.lockSource = (rawLockSource?.isEmpty == false) ? rawLockSource : nil
        self.guestBypass = (try? c.decode(Bool.self, forKey: .guestBypass))
            ?? (try? c.decode(Bool.self, forKey: .guest_bypass))
        let rawGuestWake = (try? c.decode(String.self, forKey: .guestWakeMatched))
            ?? (try? c.decode(String.self, forKey: .guest_wake_matched))
        self.guestWakeMatched = (rawGuestWake?.isEmpty == false) ? rawGuestWake : nil
        self.overlapSliced = (try? c.decode(Bool.self, forKey: .overlapSliced))
            ?? (try? c.decode(Bool.self, forKey: .overlap_sliced))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(available, forKey: .available)
        try c.encode(vadAvailable, forKey: .vadAvailable)
        try c.encode(speakerAvailable, forKey: .speakerAvailable)
        try c.encodeIfPresent(vadBackend, forKey: .vadBackend)
        try c.encodeIfPresent(speakerBackend, forKey: .speakerBackend)
        try c.encode(modelLoaded, forKey: .modelLoaded)
        try c.encode(sessionId, forKey: .sessionId)
        try c.encode(lockState, forKey: .lockState)
        try c.encode(enrolledSpeechSec, forKey: .enrolledSpeechSec)
        try c.encode(rejectedStreak, forKey: .rejectedStreak)
        try c.encode(mode, forKey: .mode)
        try c.encodeIfPresent(ownerEnrolled, forKey: .ownerEnrolled)
        try c.encodeIfPresent(ownerSpeechSec, forKey: .ownerSpeechSec)
        try c.encodeIfPresent(lockSource, forKey: .lockSource)
        try c.encodeIfPresent(guestBypass, forKey: .guestBypass)
        try c.encodeIfPresent(guestWakeMatched, forKey: .guestWakeMatched)
        try c.encodeIfPresent(overlapSliced, forKey: .overlapSliced)
    }
}

struct OwnerVoiceprintStatus: Codable, Equatable, Sendable {
    let ok: Bool
    let enrolled: Bool
    let available: Bool
    let dim: Int
    let speechSec: Double
    let sampleCount: Int
    let rmsRef: Double
    let createdAt: String
    let updatedAt: String
    let model: String
    let voxlockAvailable: Bool?
    let voxlockRefReady: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, enrolled, available, dim
        case speechSec, speech_sec
        case sampleCount, sample_count
        case rmsRef, rms_ref
        case createdAt, created_at
        case updatedAt, updated_at
        case model
        case voxlockAvailable, voxlock_available
        case voxlockRefReady, voxlock_ref_ready
    }

    init(
        ok: Bool = true,
        enrolled: Bool = false,
        available: Bool = false,
        dim: Int = 0,
        speechSec: Double = 0,
        sampleCount: Int = 0,
        rmsRef: Double = 0,
        createdAt: String = "",
        updatedAt: String = "",
        model: String = "",
        voxlockAvailable: Bool? = nil,
        voxlockRefReady: Bool? = nil
    ) {
        self.ok = ok
        self.enrolled = enrolled
        self.available = available
        self.dim = dim
        self.speechSec = speechSec
        self.sampleCount = sampleCount
        self.rmsRef = rmsRef
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.model = model
        self.voxlockAvailable = voxlockAvailable
        self.voxlockRefReady = voxlockRefReady
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? true
        self.enrolled = (try? c.decode(Bool.self, forKey: .enrolled)) ?? false
        self.available = (try? c.decode(Bool.self, forKey: .available)) ?? self.enrolled
        self.dim = (try? c.decode(Int.self, forKey: .dim)) ?? 0
        self.speechSec = (try? c.decode(Double.self, forKey: .speechSec))
            ?? (try? c.decode(Double.self, forKey: .speech_sec)) ?? 0
        self.sampleCount = (try? c.decode(Int.self, forKey: .sampleCount))
            ?? (try? c.decode(Int.self, forKey: .sample_count)) ?? 0
        self.rmsRef = (try? c.decode(Double.self, forKey: .rmsRef))
            ?? (try? c.decode(Double.self, forKey: .rms_ref)) ?? 0
        self.createdAt = (try? c.decode(String.self, forKey: .createdAt))
            ?? (try? c.decode(String.self, forKey: .created_at)) ?? ""
        self.updatedAt = (try? c.decode(String.self, forKey: .updatedAt))
            ?? (try? c.decode(String.self, forKey: .updated_at)) ?? ""
        self.model = (try? c.decode(String.self, forKey: .model)) ?? ""
        self.voxlockAvailable = (try? c.decode(Bool.self, forKey: .voxlockAvailable))
            ?? (try? c.decode(Bool.self, forKey: .voxlock_available))
        self.voxlockRefReady = (try? c.decode(Bool.self, forKey: .voxlockRefReady))
            ?? (try? c.decode(Bool.self, forKey: .voxlock_ref_ready))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(enrolled, forKey: .enrolled)
        try c.encode(available, forKey: .available)
        try c.encode(dim, forKey: .dim)
        try c.encode(speechSec, forKey: .speechSec)
        try c.encode(sampleCount, forKey: .sampleCount)
        try c.encode(rmsRef, forKey: .rmsRef)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(model, forKey: .model)
        try c.encodeIfPresent(voxlockAvailable, forKey: .voxlockAvailable)
        try c.encodeIfPresent(voxlockRefReady, forKey: .voxlockRefReady)
    }

    static let empty = OwnerVoiceprintStatus()
}

struct OwnerEnrollResult: Equatable, Sendable {
    let ok: Bool
    let status: OwnerVoiceprintStatus?
    let code: String?
    let error: String?
    let speechSec: Double?

    init(
        ok: Bool,
        status: OwnerVoiceprintStatus? = nil,
        code: String? = nil,
        error: String? = nil,
        speechSec: Double? = nil
    ) {
        self.ok = ok
        self.status = status
        self.code = code
        self.error = error
        self.speechSec = speechSec
    }
}

// MARK: - Voice v2 Full-Duplex, L0-L3 Detail Card, Providers, Transcript & Dictation Models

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

struct VoiceDetailCard: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let gen: UInt64
    let level: String           // L0 | L1 | L2 | L3
    let title: String
    let voiceSummary: String
    let markdownBody: String
    let timestamp: String

    enum CodingKeys: String, CodingKey {
        case id, gen, level, title
        case voiceSummary, voice_summary
        case markdownBody, markdown_body
        case timestamp
    }

    init(
        id: String = UUID().uuidString,
        gen: UInt64 = 0,
        level: String = "L3",
        title: String = "",
        voiceSummary: String = "",
        markdownBody: String = "",
        timestamp: String = ""
    ) {
        self.id = id
        self.gen = gen
        self.level = level
        self.title = title
        self.voiceSummary = voiceSummary
        self.markdownBody = markdownBody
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

struct VoiceTurnDetectResponse: Codable, Equatable, Sendable {
    let complete: Bool
    let probability: Double
    let recommendedWaitMs: Int
    let engine: String

    enum CodingKeys: String, CodingKey {
        case complete, probability
        case recommendedWaitMs, recommended_wait_ms
        case engine
    }

    init(complete: Bool, probability: Double, recommendedWaitMs: Int, engine: String = "heuristic") {
        self.complete = complete
        self.probability = probability
        self.recommendedWaitMs = recommendedWaitMs
        self.engine = engine
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.complete = (try? c.decode(Bool.self, forKey: .complete)) ?? false
        self.probability = (try? c.decode(Double.self, forKey: .probability)) ?? 0.5
        self.recommendedWaitMs = (try? c.decode(Int.self, forKey: .recommendedWaitMs))
            ?? (try? c.decode(Int.self, forKey: .recommended_wait_ms)) ?? 900
        self.engine = (try? c.decode(String.self, forKey: .engine)) ?? "heuristic"
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(complete, forKey: .complete)
        try c.encode(probability, forKey: .probability)
        try c.encode(recommendedWaitMs, forKey: .recommendedWaitMs)
        try c.encode(engine, forKey: .engine)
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

struct StreamTTSStartEvent: Codable, Equatable, Sendable {
    let id: String
    let gen: UInt64
    let sampleRate: Int
    let channels: Int
    let bits: Int
    let text: String?
    let emotion: String?
    let level: String?
    let kind: String?
    let interrupt: Bool

    enum CodingKeys: String, CodingKey {
        case id, gen
        case sampleRate, sample_rate
        case channels, bits, text, emotion, level, kind, interrupt
    }

    init(
        id: String = UUID().uuidString,
        gen: UInt64 = 0,
        sampleRate: Int = 24000,
        channels: Int = 1,
        bits: Int = 16,
        text: String? = nil,
        emotion: String? = nil,
        level: String? = nil,
        kind: String? = nil,
        interrupt: Bool = true
    ) {
        self.id = id
        self.gen = gen
        self.sampleRate = sampleRate
        self.channels = channels
        self.bits = bits
        self.text = text
        self.emotion = emotion
        self.level = level
        self.kind = kind
        self.interrupt = interrupt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.gen = (try? c.decode(UInt64.self, forKey: .gen)) ?? 0
        self.sampleRate = (try? c.decode(Int.self, forKey: .sampleRate))
            ?? (try? c.decode(Int.self, forKey: .sample_rate)) ?? 24000
        self.channels = (try? c.decode(Int.self, forKey: .channels)) ?? 1
        self.bits = (try? c.decode(Int.self, forKey: .bits)) ?? 16
        self.text = try? c.decode(String.self, forKey: .text)
        self.emotion = try? c.decode(String.self, forKey: .emotion)
        self.level = try? c.decode(String.self, forKey: .level)
        self.kind = try? c.decode(String.self, forKey: .kind)
        self.interrupt = (try? c.decode(Bool.self, forKey: .interrupt)) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(gen, forKey: .gen)
        try c.encode(sampleRate, forKey: .sampleRate)
        try c.encode(channels, forKey: .channels)
        try c.encode(bits, forKey: .bits)
        try c.encodeIfPresent(text, forKey: .text)
        try c.encodeIfPresent(emotion, forKey: .emotion)
        try c.encodeIfPresent(level, forKey: .level)
        try c.encodeIfPresent(kind, forKey: .kind)
        try c.encode(interrupt, forKey: .interrupt)
    }
}

struct StreamTTSEndEvent: Codable, Equatable, Sendable {
    let id: String
    let gen: UInt64

    init(id: String = "", gen: UInt64 = 0) {
        self.id = id
        self.gen = gen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? ""
        self.gen = (try? c.decode(UInt64.self, forKey: .gen)) ?? 0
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

// MARK: - Multi-Agent Triage Queue Models (GET /api/triage)

struct TriageItem: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let agent: String
    let agentName: String
    let title: String
    let summary: String
    let workspace: String
    let ageSec: Int
    let requestId: String?
    let canApprove: Bool
    let status: String?
    let toolName: String?
    let conversationId: String?

    init(
        id: String,
        agent: String,
        agentName: String,
        title: String,
        summary: String,
        workspace: String = "",
        ageSec: Int = 0,
        requestId: String? = nil,
        canApprove: Bool = false,
        status: String? = nil,
        toolName: String? = nil,
        conversationId: String? = nil
    ) {
        self.id = id
        self.agent = agent
        self.agentName = agentName
        self.title = title
        self.summary = summary
        self.workspace = workspace
        self.ageSec = ageSec
        self.requestId = requestId
        self.canApprove = canApprove
        self.status = status
        self.toolName = toolName
        self.conversationId = conversationId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.agent = (try? c.decode(String.self, forKey: .agent)) ?? "agy"
        self.agentName = (try? c.decode(String.self, forKey: .agentName)) ?? self.agent
        self.title = (try? c.decode(String.self, forKey: .title)) ?? ""
        self.summary = (try? c.decode(String.self, forKey: .summary)) ?? self.title
        self.workspace = (try? c.decode(String.self, forKey: .workspace)) ?? ""
        self.ageSec = (try? c.decode(Int.self, forKey: .ageSec)) ?? 0
        let rawReq = try? c.decode(String.self, forKey: .requestId)
        self.requestId = (rawReq?.isEmpty == false) ? rawReq : nil
        self.canApprove = (try? c.decode(Bool.self, forKey: .canApprove)) ?? (self.requestId != nil)
        self.status = try? c.decode(String.self, forKey: .status)
        self.toolName = try? c.decode(String.self, forKey: .toolName)
        self.conversationId = try? c.decode(String.self, forKey: .conversationId)
    }

    var shortAgentLabel: String {
        switch agent.lowercased() {
        case "agy", "antigravity": return "AGY"
        case "claude", "claude-code": return "Claude"
        case "cursor": return "Cursor"
        case "codex", "gpt": return "Codex"
        case "workbuddy": return "WorkBuddy"
        case "dsh": return "DSH"
        default:
            let trimmed = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Agent" : trimmed
        }
    }

    var workspaceBaseName: String {
        let trimmed = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let last = URL(fileURLWithPath: trimmed).lastPathComponent
        return (last == "/" || last == ".") ? trimmed : last
    }

    var formattedAge: String {
        let s = max(0, ageSec)
        if s < 60 { return "\(s)s" }
        let m = s / 60
        if m < 60 { return "\(m)m" }
        return "\(m / 60)h"
    }
}

struct TriageCounts: Codable, Equatable, Sendable {
    let needsYou: Int
    let errored: Int
    let working: Int
    let done: Int
    let total: Int

    static let zero = TriageCounts(needsYou: 0, errored: 0, working: 0, done: 0, total: 0)

    init(needsYou: Int, errored: Int, working: Int, done: Int, total: Int) {
        self.needsYou = needsYou
        self.errored = errored
        self.working = working
        self.done = done
        self.total = total
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.needsYou = (try? c.decode(Int.self, forKey: .needsYou)) ?? 0
        self.errored = (try? c.decode(Int.self, forKey: .errored)) ?? 0
        self.working = (try? c.decode(Int.self, forKey: .working)) ?? 0
        self.done = (try? c.decode(Int.self, forKey: .done)) ?? 0
        self.total = (try? c.decode(Int.self, forKey: .total)) ?? (self.needsYou + self.errored + self.working + self.done)
    }
}

struct TriageSnapshot: Codable, Equatable, Sendable {
    let ok: Bool
    let generatedAt: String
    let needsYou: [TriageItem]
    let errored: [TriageItem]
    let working: [TriageItem]
    let done: [TriageItem]
    let counts: TriageCounts

    static let empty = TriageSnapshot(
        ok: true,
        generatedAt: "",
        needsYou: [],
        errored: [],
        working: [],
        done: [],
        counts: .zero
    )

    init(
        ok: Bool = true,
        generatedAt: String = "",
        needsYou: [TriageItem] = [],
        errored: [TriageItem] = [],
        working: [TriageItem] = [],
        done: [TriageItem] = [],
        counts: TriageCounts? = nil
    ) {
        self.ok = ok
        self.generatedAt = generatedAt
        self.needsYou = needsYou
        self.errored = errored
        self.working = working
        self.done = done
        self.counts = counts ?? TriageCounts(
            needsYou: needsYou.count,
            errored: errored.count,
            working: working.count,
            done: done.count,
            total: needsYou.count + errored.count + working.count + done.count
        )
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decode(Bool.self, forKey: .ok)) ?? true
        self.generatedAt = (try? c.decode(String.self, forKey: .generatedAt)) ?? ""
        self.needsYou = (try? c.decode([TriageItem].self, forKey: .needsYou)) ?? []
        self.errored = (try? c.decode([TriageItem].self, forKey: .errored)) ?? []
        self.working = (try? c.decode([TriageItem].self, forKey: .working)) ?? []
        self.done = (try? c.decode([TriageItem].self, forKey: .done)) ?? []
        self.counts = (try? c.decode(TriageCounts.self, forKey: .counts)) ?? TriageCounts(
            needsYou: self.needsYou.count,
            errored: self.errored.count,
            working: self.working.count,
            done: self.done.count,
            total: self.needsYou.count + self.errored.count + self.working.count + self.done.count
        )
    }
}

