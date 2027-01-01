import Foundation
import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let daemon = DaemonClient()
    lazy var audioManager = AudioManager(daemon: daemon)
    let voiceRecognizer = VoiceRecognizer(localeIdentifier: "zh-CN")
    let dictationInjector = DictationInjector()
    let hotkeyManager = HotkeyManager()
    let captureCoordinator = CaptureCoordinator()
    var realtimeVoiceSession: any RealtimeVoiceSession = UnconfiguredRealtimeVoiceSession()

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
    var clickCaptureStartedAt: Date = .distantPast
    var clickCaptureLastActivityAt: Date = .distantPast
    var clickCaptureSawSpeech: Bool = false
    var isManuallyHidden = false
    var isDaemonShowcaseActive = false
    var localShowcaseTask: Task<Void, Never>?
    var isShowcaseActive: Bool { isDaemonShowcaseActive || localShowcaseTask != nil }

    // Simplex Voice turn tracking & STT cold-start awareness
    var activeVoiceTurnGen: UInt64 = 0
    var lastCompletedVoiceTurnGen: UInt64 = 0
    var lastSTTRefineSuccessAt: Date = .distantPast

    // Short-Input Dictation state
    var dictationState: DictationSessionState = .idle
    var dictationTarget: DictationRouteTarget = .typeAtCursor
    var dictationContext: DictationContext?
    var isDictationRecording: Bool = false
    var dictationCaptureToken: UInt64 = 0

    // Transcript history, L3 Detail Card & Provider status
    static let maxDetailCardCacheCount = 40
    static let maxVisionImageCacheCount = 6
    var voiceTranscriptHistory: [VoiceTranscriptEntry] = []
    var latestDetailCard: VoiceDetailCard?
    var detailCardCache: [String: VoiceDetailCard] = [:]
    var detailCardCacheOrder: [String] = []
    var capturedVisionImagesByGen: [UInt64: Data] = [:]
    var capturedVisionImageOrder: [UInt64] = []
    var voiceProviderStatus: VoiceProviderStatus?

    // UI callbacks for Voice panels
    var onDictationStateChanged: ((DictationSessionState) -> Void)?
    var onVoiceDetailCardReceived: ((VoiceDetailCard) -> Void)?
    var onVoiceTranscriptUpdated: (([VoiceTranscriptEntry]) -> Void)?
    var onVoiceDegraded: ((Bool, String?) -> Void)?

    var activePack: PackInfo? {
        packs.first(where: { $0.id == config.packId })
            ?? PackInfo.defaults.first(where: { $0.id == config.packId })
    }

    var activeSelfName: String {
        activePack?.resolvedSelfName ?? "Gemini 娘"
    }

    func syncActivePackIdentity() {
        let pack = activePack
        let selfName = pack?.resolvedSelfName ?? "Gemini 娘"
        let activePersona = personas.first(where: { $0.id == config.personaId })
            ?? PersonaPreset.defaults.first(where: { $0.id == config.personaId })
        let personaThoughts = activePersona?.resolvedIdleThoughts(userNickname: config.userNickname) ?? [:]
        bubbleController.setCharacterIdentity(selfName: selfName, emoji: pack?.emoji)
        voiceCapsuleController.setCharacterIdentity(selfName: selfName, emoji: pack?.emoji)
        detailCardController.setCharacterIdentity(selfName: selfName)
        transcriptDrawerController.setCharacterIdentity(selfName: selfName)
        petController.setPackMeta(selfName: selfName, idleThoughts: pack?.idleThoughts, personaIdleThoughts: personaThoughts)
    }

    var scaleDebounceTask: Task<Void, Never>?
    var bubbleScaleDebounceTask: Task<Void, Never>?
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
        wirePetAndBubbleCallbacks()
        wireVoiceCallbacks()
        wireStatusBarAndSettingsCallbacks()
        wireDaemonCallbacks()
    }
}
