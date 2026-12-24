import Foundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let daemon = DaemonClient()
    lazy var audioManager = AudioManager(daemon: daemon)
    let voiceRecognizer = VoiceRecognizer(localeIdentifier: "zh-CN")
    let hotkeyManager = HotkeyManager()
    let appWatcher = AppWatcher()
    let systemMonitor = SystemMonitor()

    let petController = PetPanelController()
    let bubbleController = BubblePanelController()
    let settingsController = SettingsWindowController()
    let statusBarController = StatusBarController()

    var config: AppConfig = .default
    var personas: [PersonaPreset] = PersonaPreset.defaults
    var voices: [VoicePreset] = VoicePreset.defaults
    var packs: [PackInfo] = PackInfo.defaults
    var latestQuota: QuotaData?
    var latestHealth: HealthResponse?
    var daemonConnected = false
    var isDuplicateInstance = false
    var instanceLockFD: Int32 = -1
    var reopenObserver: NSObjectProtocol?
    var appNapActivityToken: NSObjectProtocol?

    static let showInDockDefaultsKey = "agypet.app.showInDock"
    var showInDock: Bool = (UserDefaults.standard.object(forKey: AppDelegate.showInDockDefaultsKey) as? Bool) ?? true
    var isRelaunching = false
    var isRestartingDaemon = false

    var lastDaemonState: PetState = .idle
    var lastDisplayedBubbleID: String?
    var isAudioSpeaking = false
    var activeVoiceMode: VoiceHotkeyMode?
    var isClickVoiceCapture = false
    var clickCaptureSilenceTimer: Timer?
    var userVoiceReplyGraceUntil: Date = .distantPast
    var isManuallyHidden = false
    var isAutoHidden = false
    var isDaemonShowcaseActive = false
    var localShowcaseTask: Task<Void, Never>?
    var isShowcaseActive: Bool { isDaemonShowcaseActive || localShowcaseTask != nil }

    // Continuous Hands-Free Chat Mode & Smart Semantic + Prosodic Endpointing
    enum STTSilenceTuning {
        /// Base fallback normalized RMS threshold; dynamically adapted via `ambientNoiseFloorRMS`.
        static let minSpeechThreshold: Double = 0.055
        static let maxSpeechThreshold: Double = 0.20
        static let pollIntervalSec: TimeInterval = 0.10
        static let idleWindowSec: TimeInterval = 45.0
        static let idleAutoExitTotalSec: TimeInterval = 90.0
        static let idleMaxRetries: Int = 6
    }

    enum TurnCompleteness {
        case completeFast          // Explicit question / sentence-final particle (~0.92s silence)
        case completeNormal        // Complete declarative phrase (~1.45s silence)
        case holdingForContinuation // Mid-thought pause / connector / filler / fragment (~4.6s grace)
    }

    var ambientNoiseFloorRMS: Double = 0.015
    var chatShowingHoldHint: Bool = false

    var chatModePhase: ChatModePhase = .off
    var isChatModeActive: Bool { chatModePhase != .off }
    var chatModeSessionToken: UInt64 = 0
    var chatModeSilenceTimer: Timer?
    var chatModeResumeTask: Task<Void, Never>?
    var chatModeTurnTimeoutTask: Task<Void, Never>?
    var chatListeningStartedAt: Date = .distantPast
    var chatIdleSince: Date = .distantPast
    var chatLastTranscriptText: String = ""
    var chatLastTranscriptChangeAt: Date = .distantPast
    var chatLastSpeechAudioAt: Date = .distantPast
    var chatConsecutiveIdleWindows: Int = 0
    var chatAwaitingDaemonTurn: Bool = false
    var chatDaemonTurnDone: Bool = false
    var chatTurnHadAudio: Bool = false

    var activePack: PackInfo? {
        packs.first(where: { $0.id == config.packId })
            ?? PackInfo.defaults.first(where: { $0.id == config.packId })
    }

    var activeSelfName: String {
        activePack?.resolvedSelfName ?? "桌面伴侣"
    }

    /// True while external mic/camera or meeting app triggers Plan B quiet DND mode.
    var isQuietMeetingActive: Bool {
        config.systemMonitorEnabled && config.monitorSceneEnabled && systemMonitor.metrics.inMeeting
    }

    func syncActivePackIdentity() {
        let pack = activePack
        let selfName = pack?.resolvedSelfName ?? "桌面伴侣"
        bubbleController.setCharacterIdentity(selfName: selfName, emoji: pack?.emoji)
        petController.setPackMeta(selfName: selfName, idleThoughts: pack?.idleThoughts)
    }

    var scaleDebounceTask: Task<Void, Never>?
    var bubbleScaleDebounceTask: Task<Void, Never>?
    var previewMoodResetTask: Task<Void, Never>?
    var quotaHoverOpenTimer: Timer?
    var lastQuotaRefreshAt: Date?
    var latestConfigPatchSeq: UInt64 = 0
    var inFlightConfigPatches: Int = 0
    var lastLocalConfigPatchAt: Date = .distantPast
    var lastReplacedPackId: String?


    // Pack switch transition state
    var packSwitchFallbackTask: Task<Void, Never>?
    var packSwitchSpeechTask: Task<Void, Never>?
    var packSwitchSpeechSeq: UInt64 = 0
    var pendingCustomEnterClip: (packId: String, clip: String, label: String)?
    var activePackSwitchId: String?
    var activePackSwitchNewPack: PackInfo?
    var packSwitchEnteredShown: Bool = false

    // MARK: - Wiring

    func wireControllers() {
        wirePetAndBubbleCallbacks()
        wireVoiceCallbacks()
        wireMonitorCallbacks()
        wireStatusBarAndSettingsCallbacks()
        wireDaemonCallbacks()
    }
}
