import Foundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let daemon = DaemonClient()
    lazy var audioManager = AudioManager(daemon: daemon)
    let voiceEngine = VoiceSessionEngine()
    let voiceRecognizer = VoiceRecognizer(localeIdentifier: "zh-CN")
    let dictationInjector = DictationInjector()
    let hotkeyManager = HotkeyManager()
    let appWatcher = AppWatcher()
    let systemMonitor = SystemMonitor()

    let petController = PetPanelController()
    let bubbleController = BubblePanelController()
    let voiceCapsuleController = VoiceCapsulePanelController()
    let detailCardController = VoiceDetailCardPanelController()
    let transcriptDrawerController = VoiceTranscriptDrawerPanelController()
    let settingsController = SettingsWindowController()
    let statusBarController = StatusBarController()

    var config: AppConfig = .default
    var personas: [PersonaPreset] = PersonaPreset.defaults
    var voices: [VoicePreset] = VoicePreset.defaults
    var packs: [PackInfo] = PackInfo.defaults
    var companionModels: [CompanionModelOption] = CompanionModelOption.defaults
    var companionEffectiveModel: String = CompanionModelOption.defaultEffectiveModel
    var companionAutoEffectiveModel: String = CompanionModelOption.defaultEffectiveModel
    var companionModelsSource: String = ""
    var hasFetchedCompanionModels: Bool = false
    var isFetchingCompanionModels: Bool = false
    var companionMemoryStatus: CompanionMemoryStatus?
    var isFetchingCompanionMemory: Bool = false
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
    var voiceCaptureToken: UInt64 = 0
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

    enum ChatEntrySource: String {
        case hotkey
        case petButton = "pet_button"
        case menuBar = "menu_bar"
        case unknown
    }

    enum EndpointCommitReason: String {
        case fast
        case normal
        case semantic
        case vadNoPartial = "vad_no_partial"
        case manual
        case idle
    }

    let smartEndpoint = SmartEndpointEngine()
    var ambientNoiseFloorRMS: Double = 0.015
    var chatShowingHoldHint: Bool = false

    enum ChatPauseReason: String, Hashable, Equatable {
        case approval
        case meeting
        case screenLock = "screen_lock"
        case ptt
        case dictation
        case showcase
        case idleRetry = "idle_retry"
        case other
    }

    var chatModePhase: ChatModePhase = .off
    var chatPauseReasons: Set<ChatPauseReason> = []
    var isChatModeActive: Bool { chatModePhase != .off }
    var chatModeSessionToken: UInt64 = 0
    var chatModeSilenceTimer: Timer?
    var chatModeResumeTask: Task<Void, Never>?
    var chatModeTurnTimeoutTask: Task<Void, Never>?
    var chatPostPlaybackWatchdogTask: Task<Void, Never>?
    var chatListeningStartedAt: Date = .distantPast
    var chatIdleSince: Date = .distantPast
    var chatLastTranscriptText: String = ""
    var chatLastTranscriptCoreText: String = ""
    var chatLastTranscriptChangeAt: Date = .distantPast
    var chatLastSpeechAudioAt: Date = .distantPast
    var chatExtendBaselineAt: Date?
    var chatConsecutiveIdleWindows: Int = 0
    var chatAwaitingDaemonTurn: Bool = false
    var chatDaemonTurnDone: Bool = false
    var chatTurnHadAudio: Bool = false
    var chatModeWasPausedBeforePTT: Bool = false

    // Per-turn VAD telemetry state (driven by FrameVADTrimmer via VoiceRecognizer.onVADTelemetry)
    var chatVADHasDetectedSpeech: Bool = false
    var chatVADSpeechDurationMs: Int = 0
    var chatVADTrailingSilenceMs: Int = 0
    var chatVADIsSpeech: Bool = false
    var chatVADLastNormalizedRMS: Double = 0.0
    var chatVADLastNoiseFloorRMS: Double = 0.0
    var chatLoggedFirstSpeechOnset: Bool = false
    var chatLastVADLogAt: Date = .distantPast

    // Voice v2: turn generation guards, semantic turn detection, full-duplex streaming & dictation state
    var activeVoiceTurnGen: UInt64 = 0
    var lastCompletedVoiceTurnGen: UInt64 = 0
    var lastSTTRefineSuccessAt: Date = .distantPast
    var chatTurnDetectInFlight: Bool = false
    var chatTurnDetectLastText: String = ""
    var chatTurnDetectLastCoreText: String = ""
    var chatTurnDetectTask: Task<Void, Never>?
    var chatSTTKeepaliveTask: Task<Void, Never>?
    var activeStreamingSpeechText: String = ""
    var activeStreamingSpeechGen: UInt64 = 0

    // Short-Input Dictation state
    var dictationState: DictationSessionState = .idle
    var dictationTarget: DictationRouteTarget = .typeAtCursor
    var dictationContext: DictationContext?
    var isDictationRecording: Bool = false
    var dictationCaptureToken: UInt64 = 0

    // Transcript history, L3 Detail Card & Provider status
    static let maxDetailCardCacheCount = 40
    var voiceTranscriptHistory: [VoiceTranscriptEntry] = []
    var latestDetailCard: VoiceDetailCard?
    var detailCardCache: [String: VoiceDetailCard] = [:]
    var detailCardCacheOrder: [String] = []
    var voiceProviderStatus: VoiceProviderStatus?
    var lastChatBargeInContext: (spoken: String, unspoken: String, percent: Int)?

    // Dual SSE + /ws/voice deduplication & AudioManager/VoiceSessionEngine coordination
    var lastHandledAudioStopKey: String = ""
    var lastHandledAudioStopAt: Date = .distantPast
    var lastHandledVoiceDegradedKey: String = ""
    var lastHandledVoiceDegradedAt: Date = .distantPast
    var lastHandledZeroGenTurnDoneKey: String = ""
    var lastHandledZeroGenTurnDoneAt: Date = .distantPast
    var chatPausedForExternalAudio: Bool = false

    // Continuous Chat Speaker-Lock & Neural VAD Gate state
    var chatSpeakerSessionID: String = ""
    var chatSpeakerLockState: String = "unlocked"
    var chatSpeakerRejectedStreak: Int = 0
    var chatL1ProbeTask: Task<Void, Never>?
    var chatL1LastProbeAt: Date = .distantPast
    var chatL1Blocked: Bool = false
    var chatL1MismatchStreak: Int = 0
    var chatL1LastAllowedInTurn: Bool = false
    var chatSpeakerRelockHintShownAt: Date = .distantPast
    var chatUtteranceFollowedBargeIn: Bool = false

    // Thinking-phase supplemental speech capture & utterance stitching state
    static let maxChatSupplementSegments: Int = 4
    nonisolated static let maxChatSupplementRecoveriesPerUtterance: Int = 1
    nonisolated static let chatSupplementRecoveryCooldownSec: TimeInterval = 6.0
    var chatPendingSupplementParts: [String] = []
    var chatActiveThinkingUtterance: String = ""
    var chatSupplementRecoveryCount: Int = 0
    var chatSupplementSuppressUntil: Date = .distantPast
    var chatActiveRefineToken: UInt64 = 0
    var chatRefiningInterruptedForSupplementToken: UInt64 = 0
    var chatDispatchToken: UInt64 = 0
    var lastChatVoiceWarmupAt: Date = .distantPast

    // Persistent Owner Voiceprint & Guided VPIO Enrollment state
    var ownerVoiceprintStatus: OwnerVoiceprintStatus?
    var isOwnerVoiceEnrolling: Bool = false
    var ownerEnrollSessionToken: UInt64 = 0
    var ownerEnrollRecorder: OwnerVoiceEnrollRecorder?
    var ownerEnrollTimer: Timer?
    var ownerEnrollStartedAt: Date = .distantPast
    var ownerEnrollUploadTask: Task<Void, Never>?

    // UI-ready callbacks for Voice v2 (keeps BubblePanel*.swift decoupled until UI prototype is approved)
    var onDictationStateChanged: ((DictationSessionState) -> Void)?
    var onVoiceDetailCardReceived: ((VoiceDetailCard) -> Void)?
    var onVoiceTranscriptUpdated: (([VoiceTranscriptEntry]) -> Void)?
    var onVoiceDegraded: ((Bool, String?) -> Void)?
    var onAudioTopologyChanged: ((VoiceSessionEngine.AudioTopology, Bool) -> Void)?
    var onMicGuardStateChanged: ((VoiceSessionEngine.MicGuardState, String) -> Void)?

    // Thread-safe meeting flag bridge for VoiceSessionEngine Mic Guard
    private let meetingFlagLock = NSLock()
    private nonisolated(unsafe) var _meetingGuardFlag: Bool = false

    func updateVoiceEngineMeetingFlag(_ inMeeting: Bool) {
        meetingFlagLock.withLock { _meetingGuardFlag = inMeeting }
    }

    nonisolated func readVoiceEngineMeetingFlag() -> Bool {
        meetingFlagLock.withLock { _meetingGuardFlag }
    }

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
        voiceCapsuleController.setCharacterIdentity(selfName: selfName, emoji: pack?.emoji)
        detailCardController.setCharacterIdentity(selfName: selfName)
        transcriptDrawerController.setCharacterIdentity(selfName: selfName)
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
        bubbleController.daemonClient = daemon
        statusBarController.daemonClient = daemon
        wirePetAndBubbleCallbacks()
        wireVoiceCallbacks()
        wireMonitorCallbacks()
        wireStatusBarAndSettingsCallbacks()
        wireDaemonCallbacks()
    }
}
