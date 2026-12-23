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
    let toolName: String
    let summary: String
    let command: String
    let timeoutSec: Int
    let conversationId: String?

    init(requestId: String, toolName: String, summary: String, command: String, timeoutSec: Int = 30, conversationId: String? = nil) {
        self.requestId = requestId
        self.toolName = toolName
        self.summary = summary
        self.command = command
        self.timeoutSec = timeoutSec
        self.conversationId = conversationId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.requestId = (try? c.decode(String.self, forKey: .requestId)) ?? UUID().uuidString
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

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.url = (try? c.decode(String.self, forKey: .url)) ?? ""
        self.cue = try? c.decode(String.self, forKey: .cue)
        self.text = try? c.decode(String.self, forKey: .text)
        self.emotion = try? c.decode(String.self, forKey: .emotion)
        self.kind = try? c.decode(String.self, forKey: .kind)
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
    let usingDevVenv: Bool

    enum CodingKeys: String, CodingKey {
        case installed, ready, state, step, progress, message, error
        case platformBackend, dataDir, venvPath, modelsDir, diskUsageMB, usingDevVenv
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
        usingDevVenv: Bool = false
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
        self.usingDevVenv = usingDevVenv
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
        self.usingDevVenv = (try? c.decode(Bool.self, forKey: .usingDevVenv)) ?? false
    }
}

