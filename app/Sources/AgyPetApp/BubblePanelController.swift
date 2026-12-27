import Foundation
import AppKit
import QuartzCore

// MARK: - Native AppKit Bubble Panel Controller (Zero WebKit)

@MainActor
final class BubblePanelController: NSObject {
    struct StackedBubbleItem {
        let id: String
        let text: String
        let emotion: String
        let kind: String
        let audioId: String?
        var isSpeaking: Bool
        var isPaused: Bool
    }

    enum VoiceChatStageState: Equatable {
        case idle
        case listening(transcript: String)
        case waitMore(transcript: String)
        case thinking(hint: String)
        case speaking(text: String, progress: Double)
        case interrupted(spokenPrefix: String, unspokenSuffix: String, percent: Int, newTranscript: String)
    }

    enum ActiveContent {
        case none
        case bubbleStack
        case toast(text: String)
        case listening(mode: VoiceHotkeyMode, transcript: String, chatMode: Bool)
        case voiceChatStage(VoiceChatStageState)
        case approval(ApprovalRequest)
        case quota(QuotaData, isRefreshing: Bool)
        case systemMonitor(SystemMetrics, isRefreshing: Bool)
    }

    enum BubbleVisualCategory: Equatable {
        case casualThought
        case casualChat
        case taskReport
        case systemCard

        var isCasualCute: Bool {
            self == .casualThought || self == .casualChat
        }
    }

    static func visualCategory(forKind kind: String) -> BubbleVisualCategory {
        switch kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "thought":
            return .casualThought
        case "chat", "speech", "speech_sync", "interact", "jealous", "voice_echo", "showcase":
            return .casualChat
        case "report":
            return .taskReport
        default:
            return .systemCard
        }
    }

    enum TailSide: String {
        case bottom
        case top
        case left
        case right
        case bottomLeft
        case bottomRight
        case topLeft
        case topRight
        case none
    }

    enum TailStyle: Equatable {
        case glassTriangle
        case cuteSpeech(fill: NSColor, border: NSColor)
        case cuteThought(fill: NSColor, border: NSColor)
    }

    let panel: OverlayPanel
    let rootView: BubbleRootView

    private var petFrame: NSRect = .zero
    private var bubbleOffsetY: CGFloat = 14.0
    var bubbleScale: Double = 1.0
    private var bubblePosition: String = "smart_vertical"
    private var desiredSize: NSSize = NSSize(width: 320, height: 100)

    var activeContent: ActiveContent = .none
    var isVisible = false
    var isSuppressed = false
    var isSpeechBubbleMutedForEdgeDock = false
    var isListening = false
    var isShowingVoiceChatStage: Bool {
        if case .voiceChatStage = activeContent { return true }
        return false
    }
    var activeVoiceChatStage: VoiceChatStageState? {
        if case let .voiceChatStage(stage) = activeContent { return stage }
        return nil
    }
    var micGuardBannerText: String?
    var sttDegradedReason: String?
    var speakerRelockBannerText: String?
    var isShowingQuota = false
    var isQuotaPinned = false
    var isShowingSystem = false
    var isHoveringBubble = false
    var isHoveringQuotaTrigger = false
    let quotaHoverGraceSec: TimeInterval = 0.55
    var characterSelfName: String = "大肥鱼"
    var characterEmoji: String = "✦"
    var activeApproval: ApprovalRequest?
    var approvalDeadline: Date?
    var approvalTotalSec: TimeInterval = 30.0
    var approvalQueueIndex: Int = 1
    var approvalQueueTotal: Int = 1
    var activeApprovalAgent: String?
    var activeApprovalWorkspace: String?
    var onJumpToApprovalAgent: ((String, String?) -> Void)?

    private weak var approvalQueueBadgeView: ApprovalQueueBadgeView?
    private var lastTriageFetchedRequestID: String?
    private var approvalTriageTask: Task<Void, Never>?
    /// Shared daemon client injected by `AppDelegate` (avoids spawning duplicate `URLSession`s).
    var daemonClient: DaemonClient?
    private static let approvalEnhancedCardID = NSUserInterfaceItemIdentifier("agypet.approval.triageEnhanced")

    nonisolated(unsafe) var dismissTimer: Timer?
    nonisolated(unsafe) var quotaHoverHideTimer: Timer?
    nonisolated(unsafe) var quotaCountdownTimer: Timer?
    nonisolated(unsafe) var approvalCountdownTimer: Timer?
    nonisolated(unsafe) private var globalClickMonitor: Any?
    nonisolated(unsafe) private var localClickMonitor: Any?
    nonisolated(unsafe) private var activeSpaceObserver: NSObjectProtocol?
    let spaceReassertScheduler = SpaceReassertScheduler()
    private var visibilityAnimSeq: UInt64 = 0
    var hasPendingSpaceReassert: Bool { spaceReassertScheduler.hasPendingSettle }

    var bubbleStack: [StackedBubbleItem] = []
    var renderedBubbleIDs: Set<String> = []
    let maxVisibleBubbles = 2
    private var lastTailSide: TailSide = .bottom
    private var lastTailOffsetX: CGFloat = 140
    private var lastTailOffsetY: CGFloat = 24
    private var lastDiagonalOnLeft: Bool? = nil
    var lastBubbleTTLMs: Int = 6500
    var playbackState: AudioPlaybackState = .idle
    var ttsEnabled: Bool = true

    // Live subview references for flicker-free incremental updates
    weak var listeningWaveformView: ListeningWaveformView?
    weak var listeningTranscriptLabel: WrappingLabel?
    weak var listeningCardWidthConstraint: NSLayoutConstraint?
    var listeningChatMode: Bool = false

    // Live subview references for 6-state Full-Duplex Voice Chat Stage
    weak var chatStageTranscriptLabel: WrappingLabel?
    weak var chatStageWaveformView: ListeningWaveformView?
    weak var chatStageProgressBarTrack: NSView?
    weak var chatStageProgressBarFill: NSView?
    weak var chatStageProgressBarWidthConstraint: NSLayoutConstraint?
    weak var chatStageProgressPercentLabel: NSTextField?
    weak var chatStageFallbackControlsRow: NSView?

    weak var approvalCountdownLabel: NSTextField?
    weak var approvalProgressBar: GradientProgressBar?

    var currentQuotaData: QuotaData?
    var quotaCountdownBindings: [(item: QuotaItem, label: NSTextField)] = []
    weak var quotaRefreshButton: BubblePillButton?
    weak var quotaPinButton: BubblePillButton?
    weak var systemRefreshButton: BubblePillButton?

    // Public callbacks (100% signature-compatible with AppDelegate)
    var onApprovalDecision: ((String, String) -> Void)?
    var onQuotaRefreshRequested: (() -> Void)?
    var onSystemRefreshRequested: (() -> Void)?
    var onSystemMonitorRefreshRequested: (() -> Void)?
    var onSystemMonitorCloseRequested: (() -> Void)?
    var onListeningCancelRequested: (() -> Void)?
    var onStopSpeechRequested: (() -> Void)?
    var onManualCommitUtteranceRequested: (() -> Void)?
    var onManualExtendWaitRequested: (() -> Void)?
    var onOpenTranscriptDrawerRequested: (() -> Void)?
    var onResetSpeakerLockRequested: (() -> Void)?
    var onToggleSpeakerGuestBypassRequested: (() -> Void)?
    var shouldIgnoreQuotaOutsideClick: (() -> Bool)?
    var onQuotaStateChanged: ((_ visible: Bool, _ pinned: Bool) -> Void)?

    // Minimal owner-lock / temporary guest-window / guest-mode indicator state for Voice Chat Stage
    enum SpeakerStagePillState: Equatable, Sendable {
        case hidden
        case guestActive
        case guestBypass
        case ownerLocked

        var title: String {
            switch self {
            case .hidden: return ""
            case .guestActive: return "客串对话中"
            case .guestBypass: return "访客模式"
            case .ownerLocked: return "主人锁"
            }
        }

        var isHighlighted: Bool {
            switch self {
            case .guestActive, .guestBypass: return true
            case .hidden, .ownerLocked: return false
            }
        }

        var toolTip: String {
            switch self {
            case .hidden:
                return ""
            case .guestActive:
                return "旁人已通过称呼临时解锁（30秒客串窗口），点击立即恢复仅听主人"
            case .guestBypass:
                return "访客模式已开启：临时放行所有说话人，点击恢复主人声纹锁"
            case .ownerLocked:
                return "已启用主人声纹锁（对话即锁），点击临时切换为访客模式"
            }
        }
    }

    enum SpeakerStagePillAction: Equatable, Sendable {
        case none
        case resetSpeakerLock
        case toggleGuestBypass
    }

    nonisolated static func resolveSpeakerStagePillState(
        speakerLockEnabled: Bool,
        ownerEnrolled: Bool,
        guestBypass: Bool,
        chatSpeakerLockState: String
    ) -> SpeakerStagePillState {
        guard speakerLockEnabled else { return .hidden }
        if guestBypass { return .guestBypass }
        if chatSpeakerLockState == "guest_active" { return .guestActive }
        if ownerEnrolled { return .ownerLocked }
        return .hidden
    }

    nonisolated static func resolveSpeakerStagePillClickAction(for state: SpeakerStagePillState) -> SpeakerStagePillAction {
        switch state {
        case .hidden: return .none
        case .guestActive: return .resetSpeakerLock
        case .guestBypass, .ownerLocked: return .toggleGuestBypass
        }
    }

    var speakerLockEnabledForStage: Bool = true
    var ownerVoiceprintEnrolledForStage: Bool = false
    var speakerGuestBypassForStage: Bool = false
    var chatSpeakerLockStateForStage: String = "unlocked"

    // ISO-8601 formatters (MainActor-isolated)
    static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static let isoFormatterBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: 320, height: 110)
        self.panel = OverlayPanel(contentRect: initialRect)
        self.rootView = BubbleRootView(frame: NSRect(origin: .zero, size: initialRect.size))
        super.init()

        rootView.autoresizingMask = [.width, .height]
        rootView.onHoverChanged = { [weak self] hovering in
            self?.handleHoverChanged(hovering)
        }
        panel.contentView = rootView
        panel.alphaValue = 0.0
        panel.orderOut(nil)

        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reassertVisibilityForActiveSpace()
            }
        }
    }

    deinit {
        if let obs = activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        dismissTimer?.invalidate()
        quotaHoverHideTimer?.invalidate()
        quotaCountdownTimer?.invalidate()
        approvalCountdownTimer?.invalidate()
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // MARK: - Configuration & Anchoring

    func applyAntiScreenshare(_ enabled: Bool) {
        panel.applyAntiScreenshare(enabled)
    }

    func setSuppressed(_ suppressed: Bool) {
        isSuppressed = suppressed
        if suppressed {
            spaceReassertScheduler.cancel()
            if isShowingQuota || isShowingSystem {
                hidePanel()
            } else {
                panel.orderOut(nil)
            }
        } else if isVisible {
            let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
            if panel.collectionBehavior != requiredBehavior {
                panel.collectionBehavior = requiredBehavior
            }
            reposition()
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
    }

    func reassertVisibilityForActiveSpace(
        scheduleSettlePass: Bool = true,
        settleDelaySec: TimeInterval = SpaceOverlayVisibilityPolicy.settleDelaySec
    ) {
        spaceReassertScheduler.trigger(
            shouldReassert: { [weak self] in
                guard let self = self else { return false }
                return SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                    isVisible: self.isVisible,
                    isSuppressed: self.isSuppressed
                )
            },
            perform: { [weak self] in
                self?.performActiveSpaceVisibilityReassert()
            },
            scheduleSettlePass: scheduleSettlePass,
            settleDelaySec: settleDelaySec
        )
    }

    private func performActiveSpaceVisibilityReassert() {
        guard SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
            isVisible: isVisible,
            isSuppressed: isSuppressed
        ) else { return }

        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }
        reposition()
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    func setEdgeDockedSpeechMuted(_ muted: Bool) {
        isSpeechBubbleMutedForEdgeDock = muted
        guard muted else { return }
        // Immediately hide any currently visible speech / status / toast bubble when docked at edge.
        switch activeContent {
        case .bubbleStack, .toast:
            bubbleStack.removeAll()
            renderedBubbleIDs.removeAll()
            dismissTimer?.invalidate()
            dismissTimer = nil
            hidePanel()
        default:
            break
        }
    }

    func setBubbleScale(_ newScale: Double, force: Bool = false) {
        let clamped = ScalePreset.clampBubble(newScale)
        if !force && abs(clamped - bubbleScale) < 0.0001 {
            return
        }
        bubbleScale = clamped
        if isVisible {
            rerenderActiveContent(animatePopIn: false)
            reposition()
        }
    }

    func setBubblePosition(_ newPos: String, force: Bool = false) {
        let normalized = AppConfig.normalizeBubblePosition(newPos)
        if !force && normalized == bubblePosition {
            return
        }
        bubblePosition = normalized
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func setCharacterIdentity(selfName: String, emoji: String? = nil, force: Bool = false) {
        let trimmed = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextName = trimmed.isEmpty ? characterSelfName : trimmed
        let nextEmoji = (emoji != nil && !emoji!.isEmpty) ? emoji! : characterEmoji
        if !force && nextName == characterSelfName && nextEmoji == characterEmoji {
            return
        }
        characterSelfName = nextName
        characterEmoji = nextEmoji
    }

    func updateAnchor(petFrame: NSRect, bubbleOffsetY: CGFloat) {
        self.petFrame = petFrame
        self.bubbleOffsetY = bubbleOffsetY
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func setTTSEnabled(_ enabled: Bool) {
        guard ttsEnabled != enabled else { return }
        ttsEnabled = enabled
        if !bubbleStack.isEmpty && !isListening && !isShowingQuota && !isShowingSystem && activeApproval == nil {
            renderBubbleStack(animateNewOnly: true)
        }
    }

    func updatePlaybackState(_ state: AudioPlaybackState) {
        guard playbackState != state else { return }
        playbackState = state
        syncSpeakingFlagsOnStack()
        if !bubbleStack.isEmpty && !isListening && !isShowingQuota && !isShowingSystem && activeApproval == nil {
            renderBubbleStack(animateNewOnly: true)
            if state.isActive {
                dismissTimer?.invalidate()
                dismissTimer = nil
            } else {
                scheduleBubbleDismissIfNeeded(ttlMs: max(4500, lastBubbleTTLMs))
            }
        }
    }


    // MARK: - Panel Visibility, Hover & Outside-Click Monitors

    private func handleHoverChanged(_ hovering: Bool) {
        isHoveringBubble = hovering
        if let fallbackRow = chatStageFallbackControlsRow {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                fallbackRow.animator().alphaValue = hovering ? 1.0 : 0.84
            }
        }
        if hovering {
            quotaHoverHideTimer?.invalidate()
            quotaHoverHideTimer = nil
            if !isShowingQuota && !isShowingSystem && !isListening && !isShowingVoiceChatStage && activeApproval == nil && !bubbleStack.isEmpty {
                dismissTimer?.invalidate()
                dismissTimer = nil
            }
        } else {
            scheduleQuotaHoverHideIfNeeded()
            scheduleBubbleDismissIfNeeded()
        }
    }

    func scheduleQuotaHoverHideIfNeeded() {
        quotaHoverHideTimer?.invalidate()
        quotaHoverHideTimer = nil
        guard isShowingQuota, !isQuotaPinned, !isHoveringQuotaTrigger, !isHoveringBubble else { return }
        quotaHoverHideTimer = Timer.scheduledTimer(withTimeInterval: quotaHoverGraceSec, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let mouseLoc = NSEvent.mouseLocation
                let insideBubble = self.panel.frame.insetBy(dx: -4, dy: -4).contains(mouseLoc)
                if insideBubble {
                    self.isHoveringBubble = true
                    return
                }
                if self.isShowingQuota && !self.isQuotaPinned && !self.isHoveringQuotaTrigger && !self.isHoveringBubble {
                    self.hidePanel()
                }
            }
        }
    }

    func installQuotaOutsideClickMonitors() {
        removeQuotaOutsideClickMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, (self.isShowingQuota || self.isShowingSystem) else { return }
                if !self.panel.frame.contains(NSEvent.mouseLocation) {
                    self.hidePanel()
                }
            }
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self = self, (self.isShowingQuota || self.isShowingSystem) else { return }
                if event.window === self.panel { return }
                if self.shouldIgnoreQuotaOutsideClick?() == true { return }
                self.hidePanel()
            }
            return event
        }
    }

    func removeQuotaOutsideClickMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
    }

    func clearQuotaState() {
        quotaHoverHideTimer?.invalidate()
        quotaHoverHideTimer = nil
        quotaCountdownTimer?.invalidate()
        quotaCountdownTimer = nil
        removeQuotaOutsideClickMonitors()
        isShowingSystem = false
        currentQuotaData = nil
        quotaCountdownBindings.removeAll()
        if isShowingQuota || isQuotaPinned {
            isShowingQuota = false
            isQuotaPinned = false
            onQuotaStateChanged?(false, false)
        }
    }

    func stopModeTimers() {
        quotaCountdownTimer?.invalidate()
        quotaCountdownTimer = nil
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil
        approvalTriageTask?.cancel()
        approvalTriageTask = nil
    }

    func clearLiveRefs() {
        listeningWaveformView = nil
        listeningTranscriptLabel = nil
        listeningCardWidthConstraint = nil
        chatStageTranscriptLabel = nil
        chatStageWaveformView = nil
        chatStageProgressBarTrack = nil
        chatStageProgressBarFill = nil
        chatStageProgressBarWidthConstraint = nil
        chatStageProgressPercentLabel = nil
        chatStageFallbackControlsRow = nil
        approvalCountdownLabel = nil
        approvalProgressBar = nil
        approvalQueueBadgeView = nil
        quotaCountdownBindings.removeAll()
        quotaRefreshButton = nil
        quotaPinButton = nil
        systemRefreshButton = nil
    }

    private func rerenderActiveContent(animatePopIn: Bool) {
        switch activeContent {
        case .none:
            break
        case .bubbleStack:
            renderBubbleStack(animateNewOnly: false)
        case let .toast(text):
            renderToast(text: text, animatePopIn: animatePopIn)
        case let .listening(mode, transcript, chatMode):
            renderListening(mode: mode, transcript: transcript, chatMode: chatMode, animatePopIn: animatePopIn)
        case let .voiceChatStage(stage):
            renderVoiceChatStage(stage, animatePopIn: animatePopIn)
        case let .approval(req):
            renderApproval(req, animatePopIn: animatePopIn)
        case let .quota(data, isRefreshing):
            renderQuota(data, isRefreshing: isRefreshing, animatePopIn: animatePopIn)
        case let .systemMonitor(metrics, isRefreshing):
            renderSystemMonitor(metrics, isRefreshing: isRefreshing, animatePopIn: animatePopIn)
        }
    }

    func hidePanel() {
        spaceReassertScheduler.cancel()
        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        dismissTimer?.invalidate()
        dismissTimer = nil
        stopModeTimers()
        clearQuotaState()
        lastTriageFetchedRequestID = nil
        isHoveringBubble = false
        activeContent = .none
        renderedBubbleIDs.removeAll()
        guard isVisible else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.0
                panel.animator().alphaValue = 0.0
            }
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            return
        }
        isVisible = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self,
                      !self.isVisible,
                      self.visibilityAnimSeq == seq else { return }
                self.panel.alphaValue = 0.0
                self.panel.orderOut(nil)
            }
        }
    }

    func presentPanel() {
        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        isVisible = true
        guard !isSuppressed else { return }
        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }
        reposition()
        // Cancel any in-flight hidePanel() fade-out animation before fading back in.
        let currentAlpha = panel.alphaValue
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.0
            panel.animator().alphaValue = currentAlpha
        }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self,
                      self.isVisible,
                      !self.isSuppressed,
                      self.visibilityAnimSeq == seq else { return }
                self.panel.alphaValue = 1.0
            }
        }
    }

    // MARK: - Sizing & Smart Vertical/Side Positioning

    func updateDesiredSizeFromLayout() {
        if case let .approval(req) = activeContent {
            enhanceApprovalCardIfNeeded(for: req)
        }
        rootView.layoutSubtreeIfNeeded()
        let fit = rootView.fittingSize
        if fit.width > 20, fit.height > 20 {
            desiredSize = NSSize(width: ceil(fit.width), height: ceil(fit.height))
        }
    }

    // MARK: - Approval Queue Counter Badge & 1-Click Jump Enhancement

    /// Updates the live approval queue position (`Needs You (k/N)`) and agent/workspace target.
    func updateApprovalTriageContext(from snapshot: TriageSnapshot) {
        guard case let .approval(req) = activeContent else { return }
        let items = snapshot.needsYou
        let total = max(1, items.count)
        var idx = 1
        var matched: TriageItem?
        for (i, item) in items.enumerated() {
            if item.requestId == req.requestId || item.id == req.requestId {
                idx = i + 1
                matched = item
                break
            }
            if let conv = req.conversationId, !conv.isEmpty, item.conversationId == conv {
                idx = i + 1
                matched = item
                break
            }
        }
        approvalQueueIndex = idx
        approvalQueueTotal = total
        if let m = matched {
            if !m.agent.isEmpty { activeApprovalAgent = m.agent }
            if !m.workspace.isEmpty { activeApprovalWorkspace = m.workspace }
        }
        applyApprovalQueueBadgeDisplay()
    }

    private func applyApprovalQueueBadgeDisplay() {
        guard let badge = approvalQueueBadgeView else { return }
        let shouldShow = approvalQueueTotal > 1
        badge.isHidden = !shouldShow
        if shouldShow {
            badge.setText("Needs You (\(approvalQueueIndex)/\(approvalQueueTotal))")
        }
        rootView.layoutSubtreeIfNeeded()
        let fit = rootView.fittingSize
        if fit.width > 20, fit.height > 20 {
            desiredSize = NSSize(width: ceil(fit.width), height: ceil(fit.height))
        }
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    private func resolvedApprovalAgent(for req: ApprovalRequest) -> String {
        if let explicit = activeApprovalAgent, !explicit.isEmpty { return explicit }
        if let aid = req.agentId, !aid.isEmpty { return aid }
        if let aname = req.agentName, !aname.isEmpty { return aname }
        if let conv = req.conversationId, let colonIdx = conv.firstIndex(of: ":") {
            let prefix = String(conv[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty { return prefix }
        }
        return "agy"
    }

    private func enhanceApprovalCardIfNeeded(for req: ApprovalRequest) {
        guard let card = rootView.currentContentView as? GlassCardView else { return }
        let s = CGFloat(bubbleScale)

        if card.identifier != Self.approvalEnhancedCardID {
            card.identifier = Self.approvalEnhancedCardID

            // Give the 4-button action bar (Allow / Deny / IDE / Jump) generous width so labels never clip.
            for constraint in card.constraints where constraint.firstAttribute == .width && constraint.relation == .equal {
                constraint.constant = max(constraint.constant, (392.0 * s).rounded())
            }

            if let bodyStack = card.bodyView.subviews.first as? NSStackView {
                // 1. Insert queue count badge ("Needs You (1/N)") into headerRow
                if let headerRow = bodyStack.arrangedSubviews.first as? NSStackView {
                    let queueBadge = ApprovalQueueBadgeView(
                        text: "Needs You (\(approvalQueueIndex)/\(max(2, approvalQueueTotal)))",
                        scale: s
                    )
                    queueBadge.isHidden = (approvalQueueTotal <= 1)
                    let insertIdx = min(1, headerRow.arrangedSubviews.count)
                    headerRow.insertArrangedSubview(queueBadge, at: insertIdx)
                    approvalQueueBadgeView = queueBadge
                }

                // 2. Append compact 1-click "↗ Jump" button to btnRow without altering Allow/Deny flow
                if let btnRow = bodyStack.arrangedSubviews.last as? NSStackView {
                    let jumpBtn = BubbleActionButton(title: "↗ Jump", style: .neutral, scale: s)
                    jumpBtn.toolTip = "跳转到对应 IDE / 终端窗口（不中断审批流程）"
                    jumpBtn.onClick = { [weak self] in
                        guard let self = self else { return }
                        let agent = self.resolvedApprovalAgent(for: req)
                        let workspace = self.activeApprovalWorkspace
                        if let cb = self.onJumpToApprovalAgent {
                            cb(agent, workspace)
                        } else {
                            DaemonClient.focusAgentApp(agent: agent, workspace: workspace)
                        }
                    }
                    btnRow.distribution = .fill
                    btnRow.spacing = 6.0
                    btnRow.addArrangedSubview(jumpBtn)
                    let buttons = btnRow.arrangedSubviews
                    if buttons.count == 4 {
                        buttons[0].widthAnchor.constraint(equalTo: buttons[1].widthAnchor).isActive = true
                        buttons[2].widthAnchor.constraint(equalToConstant: (68.0 * s).rounded()).isActive = true
                        buttons[3].widthAnchor.constraint(equalToConstant: (66.0 * s).rounded()).isActive = true
                    }
                }
            }
        }

        // Kick off a single live /api/triage fetch per approval request to populate 1/N queue badge & workspace
        if lastTriageFetchedRequestID != req.requestId {
            lastTriageFetchedRequestID = req.requestId
            activeApprovalAgent = req.agentId ?? req.agentName
            activeApprovalWorkspace = nil
            approvalTriageTask?.cancel()
            approvalTriageTask = Task { @MainActor [weak self] in
                guard let self = self, let client = self.daemonClient else { return }
                guard let snap = await client.fetchTriage(timeout: 3.0), !Task.isCancelled else {
                    return
                }
                guard self.activeApproval?.requestId == req.requestId else { return }
                self.updateApprovalTriageContext(from: snap)
            }
        }
    }

    private func shouldUseDiagonalHeadPlacement() -> Bool {
        guard case .bubbleStack = activeContent, let latest = bubbleStack.last else {
            return false
        }
        guard Self.visualCategory(forKind: latest.kind).isCasualCute else {
            return false
        }
        return bubblePosition != "top" && bubblePosition != "bottom"
    }

    func reposition() {
        guard petFrame.width > 0 else { return }

        let center = NSPoint(x: petFrame.midX, y: petFrame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let margin: CGFloat = 12.0
        let sideGap: CGFloat = 6.0
        let topClearance: CGFloat = 12.0
        let bottomClearance: CGFloat = 10.0
        let maxWidth = min(800, max(460, vf.width - margin * 2))
        let width = max(120, min(maxWidth, desiredSize.width.rounded(.up)))
        let height = max(44, min(680, desiredSize.height.rounded(.up)))

        var originX: CGFloat
        var originY: CGFloat
        var tailSide: TailSide

        if shouldUseDiagonalHeadPlacement() {
            // Cute thought & casual chat: anchor at 45° upper-left / upper-right of the pet's head,
            // automatically flipping left/right based on screen edge proximity and pet horizontal position.
            let inset = rootView.outerInset
            let cardW = max(80, width - inset * 2)
            let headSideOffset = petFrame.width * 0.25
            let rightPanelX = (petFrame.midX + headSideOffset) - inset
            let leftPanelX = (petFrame.midX - headSideOffset - cardW) - inset

            let fitsRight = (rightPanelX + width <= vf.maxX - margin)
            let fitsLeft = (leftPanelX >= vf.minX + margin)
            let availLeft = (petFrame.midX - headSideOffset) - (vf.minX + margin)
            let availRight = (vf.maxX - margin) - (petFrame.midX + headSideOffset)

            // Hysteresis around screen horizontal center to avoid rapid left/right flipping while patrolling
            let preferLeft: Bool
            if let prevLeft = lastDiagonalOnLeft {
                let hysteresis: CGFloat = 28.0
                if prevLeft {
                    preferLeft = petFrame.midX >= (vf.midX - hysteresis)
                } else {
                    preferLeft = petFrame.midX > (vf.midX + hysteresis)
                }
            } else {
                preferLeft = (petFrame.midX >= vf.midX)
            }

            let placeLeft: Bool
            if preferLeft {
                if fitsLeft { placeLeft = true }
                else if fitsRight { placeLeft = false }
                else { placeLeft = (availLeft >= availRight) }
            } else {
                if fitsRight { placeLeft = false }
                else if fitsLeft { placeLeft = true }
                else { placeLeft = (availLeft > availRight) }
            }
            lastDiagonalOnLeft = placeLeft

            let rawX = placeLeft ? leftPanelX : rightPanelX
            originX = min(max(rawX, vf.minX + margin), vf.maxX - width - margin)

            // 45° upper diagonal from head (~76% height of pet canvas)
            let idealCardBottomY = petFrame.minY + petFrame.height * 0.76
            let abovePanelY = idealCardBottomY - inset
            if abovePanelY + height <= vf.maxY - margin {
                originY = abovePanelY
                tailSide = placeLeft ? .bottomRight : .bottomLeft
            } else {
                // Near top screen edge: smoothly lower within visible bounds and aim tail toward head
                let clampedTopY = max(vf.minY + margin, vf.maxY - height - margin)
                let headCenterY = petFrame.minY + petFrame.height * 0.72
                let bubbleCenterY = clampedTopY + height * 0.5
                if bubbleCenterY >= headCenterY + 6 {
                    originY = clampedTopY
                    tailSide = placeLeft ? .bottomRight : .bottomLeft
                } else if bubbleCenterY <= headCenterY - 26 {
                    originY = clampedTopY
                    tailSide = placeLeft ? .topRight : .topLeft
                } else {
                    originY = clampedTopY
                    tailSide = placeLeft ? .right : .left
                }
            }
        } else {
            let spaceLeft = petFrame.minX - sideGap - (vf.minX + margin)
            let spaceRight = (vf.maxX - margin) - (petFrame.maxX + sideGap)

            enum Placement { case top, bottom, left, right }
            let placement: Placement
            switch bubblePosition {
            case "top":
                placement = .top
            case "bottom":
                placement = .bottom
            case "smart_side":
                let preferLeft = (petFrame.midX >= vf.midX)
                if preferLeft {
                    if spaceLeft >= width { placement = .left }
                    else if spaceRight >= width { placement = .right }
                    else { placement = (petFrame.midY <= vf.midY) ? .top : .bottom }
                } else {
                    if spaceRight >= width { placement = .right }
                    else if spaceLeft >= width { placement = .left }
                    else { placement = (petFrame.midY <= vf.midY) ? .top : .bottom }
                }
            default: // smart_vertical: lower half of screen -> directly above; upper half -> directly below
                placement = (petFrame.midY <= vf.midY) ? .top : .bottom
            }

            switch placement {
            case .left:
                originX = max(vf.minX + margin, petFrame.minX - sideGap - width)
                let shoulderY = petFrame.minY + petFrame.height * 0.56
                originY = min(max(shoulderY, vf.minY + margin), vf.maxY - height - margin)
                tailSide = .right
            case .right:
                originX = min(vf.maxX - width - margin, petFrame.maxX + sideGap)
                let shoulderY = petFrame.minY + petFrame.height * 0.56
                originY = min(max(shoulderY, vf.minY + margin), vf.maxY - height - margin)
                tailSide = .left
            case .top:
                originX = petFrame.midX - width / 2.0
                originX = min(max(originX, vf.minX + margin), vf.maxX - width - margin)
                let aboveY = petFrame.maxY + topClearance
                if aboveY + height <= vf.maxY - margin {
                    originY = aboveY
                    tailSide = .bottom
                } else {
                    originY = max(vf.minY + margin, petFrame.minY - height - bottomClearance)
                    tailSide = .top
                }
            case .bottom:
                originX = petFrame.midX - width / 2.0
                originX = min(max(originX, vf.minX + margin), vf.maxX - width - margin)
                let belowY = petFrame.minY - height - bottomClearance
                if belowY >= vf.minY + margin {
                    originY = belowY
                    tailSide = .top
                } else {
                    originY = min(vf.maxY - height - margin, petFrame.maxY + topClearance)
                    tailSide = .bottom
                }
            }
        }

        let newFrame = NSRect(x: originX.rounded(), y: originY.rounded(), width: width, height: height)
        if panel.frame != newFrame {
            panel.setFrame(newFrame, display: true)
        }

        let tailOffsetX = min(max(petFrame.midX - newFrame.minX, 28), width - 28).rounded()
        let faceY = petFrame.minY + petFrame.height * 0.74
        let tailOffsetY = max(18, (faceY - (newFrame.minY + rootView.outerInset)).rounded())

        lastTailSide = tailSide
        lastTailOffsetX = tailOffsetX
        lastTailOffsetY = tailOffsetY

        rootView.layoutSubtreeIfNeeded()
        rootView.updateTail(side: tailSide, offsetX: tailOffsetX, offsetYFromBottom: tailOffsetY)
    }
}


// MARK: - Design Tokens

enum BubblePalette {
    static let glassTop = NSColor(srgbRed: 0.106, green: 0.078, blue: 0.188, alpha: 0.86)
    static let glassBottom = NSColor(srgbRed: 0.176, green: 0.110, blue: 0.282, alpha: 0.82)
    static let glassBorder = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.000, alpha: 0.34)
    static let topHighlight = NSColor(srgbRed: 1.000, green: 1.000, blue: 1.000, alpha: 0.22)
    static let shadowColor = NSColor(srgbRed: 0.067, green: 0.039, blue: 0.149, alpha: 1.00)

    static let speakingBorder = NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: 0.75)
    static let pausedBorder = NSColor(srgbRed: 0.992, green: 0.878, blue: 0.278, alpha: 0.62)
    static let approvalBorder = NSColor(srgbRed: 0.984, green: 0.749, blue: 0.141, alpha: 0.50)
    static let reportSuccessBorder = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 0.52)
    static let reportErrorBorder = NSColor(srgbRed: 0.984, green: 0.443, blue: 0.522, alpha: 0.56)

    // Cute Casual Bubble Palette (soft cloud / pastel comic bubbles — clearly distinct from dark glass task cards)
    static let cuteThoughtTop = NSColor(srgbRed: 1.000, green: 0.992, blue: 0.996, alpha: 0.97)
    static let cuteThoughtBottom = NSColor(srgbRed: 0.953, green: 0.922, blue: 1.000, alpha: 0.96)
    static let cuteThoughtBorder = NSColor(srgbRed: 0.824, green: 0.706, blue: 0.980, alpha: 0.88)

    static let cuteChatTop = NSColor(srgbRed: 1.000, green: 0.984, blue: 0.994, alpha: 0.97)
    static let cuteChatBottom = NSColor(srgbRed: 0.988, green: 0.925, blue: 0.984, alpha: 0.96)
    static let cuteChatBorder = NSColor(srgbRed: 0.933, green: 0.667, blue: 0.855, alpha: 0.86)

    static let cuteJealousTop = NSColor(srgbRed: 1.000, green: 0.965, blue: 0.976, alpha: 0.97)
    static let cuteJealousBottom = NSColor(srgbRed: 1.000, green: 0.898, blue: 0.937, alpha: 0.96)
    static let cuteJealousBorder = NSColor(srgbRed: 0.976, green: 0.549, blue: 0.710, alpha: 0.90)

    static let cuteVoiceEchoTop = NSColor(srgbRed: 0.965, green: 0.984, blue: 1.000, alpha: 0.97)
    static let cuteVoiceEchoBottom = NSColor(srgbRed: 0.906, green: 0.953, blue: 1.000, alpha: 0.96)
    static let cuteVoiceEchoBorder = NSColor(srgbRed: 0.580, green: 0.776, blue: 0.992, alpha: 0.86)

    static let cuteSpeakingBorder = NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: 0.96)
    static let cutePausedBorder = NSColor(srgbRed: 0.961, green: 0.620, blue: 0.043, alpha: 0.88)
    static let cuteTextMain = NSColor(srgbRed: 0.227, green: 0.137, blue: 0.325, alpha: 1.00)
    static let cuteTextJealous = NSColor(srgbRed: 0.310, green: 0.102, blue: 0.212, alpha: 1.00)
    static let cuteTextEcho = NSColor(srgbRed: 0.122, green: 0.235, blue: 0.388, alpha: 1.00)
    static let cuteShadowColor = NSColor(srgbRed: 0.322, green: 0.196, blue: 0.490, alpha: 1.00)
    static let cuteSpeakingShadow = NSColor(srgbRed: 0.910, green: 0.329, blue: 0.624, alpha: 1.00)

    static let tailFill = NSColor(srgbRed: 0.145, green: 0.098, blue: 0.243, alpha: 0.92)

    static let textMain = NSColor(srgbRed: 0.980, green: 0.961, blue: 1.000, alpha: 1.00)
    static let toastText = NSColor(srgbRed: 0.961, green: 0.953, blue: 1.000, alpha: 1.00)
    static let textSub = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.000, alpha: 0.78)
    static let textMuted = NSColor(srgbRed: 0.847, green: 0.706, blue: 0.996, alpha: 0.64)
    static let approvalSummary = NSColor(srgbRed: 0.988, green: 0.906, blue: 0.953, alpha: 1.00)

    static let accentLav = NSColor(srgbRed: 0.655, green: 0.545, blue: 0.980, alpha: 1.00)
    static let accentPink = NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: 1.00)
    static let accentGold = NSColor(srgbRed: 0.992, green: 0.902, blue: 0.541, alpha: 1.00)

    static let emeraldLight = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 1.00)
    static let emerald = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.00)
    static let emeraldDark = NSColor(srgbRed: 0.020, green: 0.588, blue: 0.412, alpha: 1.00)

    static let amber = NSColor(srgbRed: 0.961, green: 0.620, blue: 0.043, alpha: 1.00)
    static let yellowBright = NSColor(srgbRed: 0.992, green: 0.878, blue: 0.278, alpha: 1.00)

    static let roseLight = NSColor(srgbRed: 0.992, green: 0.643, blue: 0.686, alpha: 1.00)
    static let rose = NSColor(srgbRed: 0.984, green: 0.443, blue: 0.522, alpha: 1.00)
    static let redBright = NSColor(srgbRed: 0.937, green: 0.267, blue: 0.267, alpha: 1.00)
    static let crimson = NSColor(srgbRed: 0.882, green: 0.114, blue: 0.282, alpha: 1.00)

    static let skyBlue = NSColor(srgbRed: 0.220, green: 0.741, blue: 0.973, alpha: 1.00)

    static let insetDarkBg = NSColor(srgbRed: 0.059, green: 0.039, blue: 0.118, alpha: 0.48)
    static let insetBorder = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.000, alpha: 0.18)
    static let codeBg = NSColor(srgbRed: 0.039, green: 0.027, blue: 0.086, alpha: 0.72)
    static let codeBorder = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.000, alpha: 0.22)
    static let procRowBg = NSColor(srgbRed: 0.059, green: 0.039, blue: 0.118, alpha: 0.42)
}

extension Set where Element == String {
    func hasElement(_ value: String) -> Bool {
        contains(value)
    }
}

// MARK: - Root Container View (Hover Tracking + Tail Overlay)

final class BubbleRootView: NSView {
    var onHoverChanged: ((Bool) -> Void)?

    private var hoverTrackingArea: NSTrackingArea?
    private let contentHolder = NSView()
    var currentContentView: NSView? { contentHolder.subviews.first }
    private let tailView = BubbleTailView()
    private var tailEnabled: Bool = false
    private var tailAnchorCards: [NSView] = []
    private var tailStyle: BubblePanelController.TailStyle = .glassTriangle
    let outerInset: CGFloat = 18.0

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        contentHolder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentHolder)
        addSubview(tailView)
        tailView.isHidden = true

        NSLayoutConstraint.activate([
            contentHolder.leadingAnchor.constraint(equalTo: leadingAnchor, constant: outerInset),
            contentHolder.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -outerInset),
            contentHolder.topAnchor.constraint(equalTo: topAnchor, constant: outerInset),
            contentHolder.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -outerInset)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setContentView(
        _ view: NSView?,
        tailEnabled: Bool,
        tailAnchorCards: [NSView] = [],
        tailStyle: BubblePanelController.TailStyle = .glassTriangle
    ) {
        contentHolder.subviews.forEach { $0.removeFromSuperview() }
        self.tailEnabled = tailEnabled
        self.tailAnchorCards = tailAnchorCards
        self.tailStyle = tailStyle
        tailView.tailStyle = tailStyle
        tailView.isHidden = !tailEnabled

        guard let view = view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        contentHolder.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: contentHolder.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentHolder.trailingAnchor),
            view.topAnchor.constraint(equalTo: contentHolder.topAnchor),
            view.bottomAnchor.constraint(equalTo: contentHolder.bottomAnchor)
        ])
    }

    func updateTail(side: BubblePanelController.TailSide, offsetX: CGFloat, offsetYFromBottom: CGFloat) {
        guard tailEnabled, side != .none, !tailAnchorCards.isEmpty else {
            tailView.isHidden = true
            return
        }
        let isTopAnchor = (side == .top || side == .topLeft || side == .topRight)
        guard let targetCard = isTopAnchor ? tailAnchorCards.first : tailAnchorCards.last else {
            tailView.isHidden = true
            return
        }

        let cardRect = convert(targetCard.bounds, from: targetCard)
        guard cardRect.width > 10, cardRect.height > 10 else {
            tailView.isHidden = true
            return
        }

        tailView.isHidden = false
        tailView.tailStyle = tailStyle

        switch tailStyle {
        case .cuteThought:
            let box: CGFloat = 22.0
            switch side {
            case .bottomLeft:
                tailView.direction = .bottomLeft
                tailView.frame = NSRect(x: (cardRect.minX - 6).rounded(), y: (cardRect.maxY - 6).rounded(), width: box, height: box)
            case .bottomRight:
                tailView.direction = .bottomRight
                tailView.frame = NSRect(x: (cardRect.maxX - box + 6).rounded(), y: (cardRect.maxY - 6).rounded(), width: box, height: box)
            case .topLeft:
                tailView.direction = .topLeft
                tailView.frame = NSRect(x: (cardRect.minX - 6).rounded(), y: (cardRect.minY - box + 6).rounded(), width: box, height: box)
            case .topRight:
                tailView.direction = .topRight
                tailView.frame = NSRect(x: (cardRect.maxX - box + 6).rounded(), y: (cardRect.minY - box + 6).rounded(), width: box, height: box)
            case .bottom:
                let cx = min(max(offsetX, cardRect.minX + 22), cardRect.maxX - 22)
                tailView.direction = .down
                tailView.frame = NSRect(x: (cx - 10).rounded(), y: (cardRect.maxY - 2).rounded(), width: 20, height: 18)
            case .top:
                let cx = min(max(offsetX, cardRect.minX + 22), cardRect.maxX - 22)
                tailView.direction = .up
                tailView.frame = NSRect(x: (cx - 10).rounded(), y: (cardRect.minY - 16).rounded(), width: 20, height: 18)
            case .left:
                let cyFromBottom = min(max(offsetYFromBottom, 18), max(18, cardRect.height - 18))
                let cy = cardRect.maxY - cyFromBottom
                tailView.direction = .left
                tailView.frame = NSRect(x: (cardRect.minX - 16).rounded(), y: (cy - 10).rounded(), width: 18, height: 20)
            case .right:
                let cyFromBottom = min(max(offsetYFromBottom, 18), max(18, cardRect.height - 18))
                let cy = cardRect.maxY - cyFromBottom
                tailView.direction = .right
                tailView.frame = NSRect(x: (cardRect.maxX - 2).rounded(), y: (cy - 10).rounded(), width: 18, height: 20)
            case .none:
                tailView.isHidden = true
            }

        case .cuteSpeech:
            switch side {
            case .bottomLeft:
                tailView.direction = .bottomLeft
                let insetX = min(14.0, max(6.0, cardRect.width * 0.10))
                tailView.frame = NSRect(x: (cardRect.minX + insetX).rounded(), y: (cardRect.maxY - 4).rounded(), width: 20, height: 15)
            case .bottomRight:
                tailView.direction = .bottomRight
                let insetX = min(14.0, max(6.0, cardRect.width * 0.10))
                tailView.frame = NSRect(x: (cardRect.maxX - insetX - 20).rounded(), y: (cardRect.maxY - 4).rounded(), width: 20, height: 15)
            case .topLeft:
                tailView.direction = .topLeft
                let insetX = min(14.0, max(6.0, cardRect.width * 0.10))
                tailView.frame = NSRect(x: (cardRect.minX + insetX).rounded(), y: (cardRect.minY - 11).rounded(), width: 20, height: 15)
            case .topRight:
                tailView.direction = .topRight
                let insetX = min(14.0, max(6.0, cardRect.width * 0.10))
                tailView.frame = NSRect(x: (cardRect.maxX - insetX - 20).rounded(), y: (cardRect.minY - 11).rounded(), width: 20, height: 15)
            case .bottom:
                let cx = min(max(offsetX, cardRect.minX + 24), cardRect.maxX - 24)
                tailView.direction = .down
                tailView.frame = NSRect(x: (cx - 10).rounded(), y: (cardRect.maxY - 4).rounded(), width: 20, height: 14)
            case .top:
                let cx = min(max(offsetX, cardRect.minX + 24), cardRect.maxX - 24)
                tailView.direction = .up
                tailView.frame = NSRect(x: (cx - 10).rounded(), y: (cardRect.minY - 10).rounded(), width: 20, height: 14)
            case .left:
                let cyFromBottom = min(max(offsetYFromBottom, 18), max(18, cardRect.height - 18))
                let cy = cardRect.maxY - cyFromBottom
                tailView.direction = .left
                tailView.frame = NSRect(x: (cardRect.minX - 11).rounded(), y: (cy - 10).rounded(), width: 15, height: 20)
            case .right:
                let cyFromBottom = min(max(offsetYFromBottom, 18), max(18, cardRect.height - 18))
                let cy = cardRect.maxY - cyFromBottom
                tailView.direction = .right
                tailView.frame = NSRect(x: (cardRect.maxX - 4).rounded(), y: (cy - 10).rounded(), width: 15, height: 20)
            case .none:
                tailView.isHidden = true
            }

        case .glassTriangle:
            let baseLen: CGFloat = 14.0
            let depth: CGFloat = 8.0
            switch side {
            case .bottom, .bottomLeft, .bottomRight:
                let cx = min(max(offsetX, cardRect.minX + 20), cardRect.maxX - 20)
                tailView.direction = .down
                tailView.frame = NSRect(x: (cx - baseLen / 2).rounded(), y: (cardRect.maxY - 1).rounded(), width: baseLen, height: depth)
            case .top, .topLeft, .topRight:
                let cx = min(max(offsetX, cardRect.minX + 20), cardRect.maxX - 20)
                tailView.direction = .up
                tailView.frame = NSRect(x: (cx - baseLen / 2).rounded(), y: (cardRect.minY - depth + 1).rounded(), width: baseLen, height: depth)
            case .left:
                let cyFromBottom = min(max(offsetYFromBottom, 18), max(18, cardRect.height - 18))
                let cy = cardRect.maxY - cyFromBottom
                tailView.direction = .left
                tailView.frame = NSRect(x: (cardRect.minX - depth + 1).rounded(), y: (cy - baseLen / 2).rounded(), width: depth, height: baseLen)
            case .right:
                let cyFromBottom = min(max(offsetYFromBottom, 18), max(18, cardRect.height - 18))
                let cy = cardRect.maxY - cyFromBottom
                tailView.direction = .right
                tailView.frame = NSRect(x: (cardRect.maxX - 1).rounded(), y: (cy - baseLen / 2).rounded(), width: depth, height: baseLen)
            case .none:
                tailView.isHidden = true
            }
        }
        tailView.needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
            hoverTrackingArea = nil
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

// MARK: - Vector Crystal / Cute Comic / Thought-Cloud Speech Tail

final class BubbleTailView: NSView {
    enum Direction {
        case down, up, left, right
        case bottomLeft, bottomRight, topLeft, topRight
    }

    var direction: Direction = .down
    var tailStyle: BubblePanelController.TailStyle = .glassTriangle

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width
        let h = bounds.height
        guard w > 2, h > 2 else { return }

        switch tailStyle {
        case .glassTriangle:
            drawGlassTriangle(w: w, h: h)
        case let .cuteSpeech(fill, border):
            drawCuteSpeechTail(w: w, h: h, fill: fill, border: border)
        case let .cuteThought(fill, border):
            drawCuteThoughtDots(w: w, h: h, fill: fill, border: border)
        }
    }

    private func drawGlassTriangle(w: CGFloat, h: CGFloat) {
        let fillPath = NSBezierPath()
        let strokePath = NSBezierPath()

        switch direction {
        case .down, .bottomLeft, .bottomRight:
            fillPath.move(to: NSPoint(x: 0, y: 0))
            fillPath.line(to: NSPoint(x: w, y: 0))
            fillPath.line(to: NSPoint(x: w / 2, y: h))
            fillPath.close()

            strokePath.move(to: NSPoint(x: 0.5, y: 0.5))
            strokePath.line(to: NSPoint(x: w / 2, y: h - 0.5))
            strokePath.line(to: NSPoint(x: w - 0.5, y: 0.5))
        case .up, .topLeft, .topRight:
            fillPath.move(to: NSPoint(x: 0, y: h))
            fillPath.line(to: NSPoint(x: w, y: h))
            fillPath.line(to: NSPoint(x: w / 2, y: 0))
            fillPath.close()

            strokePath.move(to: NSPoint(x: 0.5, y: h - 0.5))
            strokePath.line(to: NSPoint(x: w / 2, y: 0.5))
            strokePath.line(to: NSPoint(x: w - 0.5, y: h - 0.5))
        case .left:
            fillPath.move(to: NSPoint(x: w, y: 0))
            fillPath.line(to: NSPoint(x: w, y: h))
            fillPath.line(to: NSPoint(x: 0, y: h / 2))
            fillPath.close()

            strokePath.move(to: NSPoint(x: w - 0.5, y: 0.5))
            strokePath.line(to: NSPoint(x: 0.5, y: h / 2))
            strokePath.line(to: NSPoint(x: w - 0.5, y: h - 0.5))
        case .right:
            fillPath.move(to: NSPoint(x: 0, y: 0))
            fillPath.line(to: NSPoint(x: 0, y: h))
            fillPath.line(to: NSPoint(x: w, y: h / 2))
            fillPath.close()

            strokePath.move(to: NSPoint(x: 0.5, y: 0.5))
            strokePath.line(to: NSPoint(x: w - 0.5, y: h / 2))
            strokePath.line(to: NSPoint(x: 0.5, y: h - 0.5))
        }

        BubblePalette.tailFill.setFill()
        fillPath.fill()

        BubblePalette.glassBorder.setStroke()
        strokePath.lineWidth = 1.0
        strokePath.lineJoinStyle = .round
        strokePath.stroke()
    }

    private func drawCuteSpeechTail(w: CGFloat, h: CGFloat, fill: NSColor, border: NSColor) {
        let fillPath = NSBezierPath()
        let strokePath = NSBezierPath()

        switch direction {
        case .bottomLeft:
            // Curved comic tail extending diagonally down-left toward the pet's head
            let p0 = NSPoint(x: 5.5, y: 1.5)
            let p1 = NSPoint(x: w - 1.5, y: 1.5)
            let tip = NSPoint(x: 1.8, y: h - 1.5)
            let s0 = NSPoint(x: 5.3, y: 3.6)
            let s1 = NSPoint(x: w - 2.4, y: 3.6)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: 5.2, y: h * 0.54), controlPoint2: NSPoint(x: 3.2, y: h * 0.78))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w * 0.50, y: h * 0.88), controlPoint2: NSPoint(x: w * 0.80, y: h * 0.56))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: 5.0, y: h * 0.60), controlPoint2: NSPoint(x: 3.2, y: h * 0.80))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w * 0.50, y: h * 0.88), controlPoint2: NSPoint(x: w * 0.78, y: h * 0.60))

        case .bottomRight:
            // Mirrored curved comic tail extending diagonally down-right
            let p0 = NSPoint(x: 1.5, y: 1.5)
            let p1 = NSPoint(x: w - 5.5, y: 1.5)
            let tip = NSPoint(x: w - 1.8, y: h - 1.5)
            let s0 = NSPoint(x: 2.4, y: 3.6)
            let s1 = NSPoint(x: w - 5.3, y: 3.6)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.20, y: h * 0.56), controlPoint2: NSPoint(x: w * 0.50, y: h * 0.88))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w - 3.2, y: h * 0.78), controlPoint2: NSPoint(x: w - 5.2, y: h * 0.54))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.22, y: h * 0.60), controlPoint2: NSPoint(x: w * 0.50, y: h * 0.88))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w - 3.2, y: h * 0.80), controlPoint2: NSPoint(x: w - 5.0, y: h * 0.60))

        case .topLeft:
            let p0 = NSPoint(x: 5.5, y: h - 1.5)
            let p1 = NSPoint(x: w - 1.5, y: h - 1.5)
            let tip = NSPoint(x: 1.8, y: 1.5)
            let s0 = NSPoint(x: 5.3, y: h - 3.6)
            let s1 = NSPoint(x: w - 2.4, y: h - 3.6)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: 5.2, y: h * 0.46), controlPoint2: NSPoint(x: 3.2, y: h * 0.22))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w * 0.50, y: h * 0.12), controlPoint2: NSPoint(x: w * 0.80, y: h * 0.44))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: 5.0, y: h * 0.40), controlPoint2: NSPoint(x: 3.2, y: h * 0.20))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w * 0.50, y: h * 0.12), controlPoint2: NSPoint(x: w * 0.78, y: h * 0.40))

        case .topRight:
            let p0 = NSPoint(x: 1.5, y: h - 1.5)
            let p1 = NSPoint(x: w - 5.5, y: h - 1.5)
            let tip = NSPoint(x: w - 1.8, y: 1.5)
            let s0 = NSPoint(x: 2.4, y: h - 3.6)
            let s1 = NSPoint(x: w - 5.3, y: h - 3.6)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.20, y: h * 0.44), controlPoint2: NSPoint(x: w * 0.50, y: h * 0.12))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w - 3.2, y: h * 0.22), controlPoint2: NSPoint(x: w - 5.2, y: h * 0.46))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.22, y: h * 0.40), controlPoint2: NSPoint(x: w * 0.50, y: h * 0.12))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w - 3.2, y: h * 0.20), controlPoint2: NSPoint(x: w - 5.0, y: h * 0.40))

        case .down:
            let p0 = NSPoint(x: 2.0, y: 1.5)
            let p1 = NSPoint(x: w - 2.0, y: 1.5)
            let tip = NSPoint(x: w * 0.42, y: h - 1.5)
            let s0 = NSPoint(x: 2.6, y: 3.6)
            let s1 = NSPoint(x: w - 2.6, y: 3.6)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.22, y: h * 0.60), controlPoint2: NSPoint(x: w * 0.30, y: h * 0.85))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w * 0.65, y: h * 0.80), controlPoint2: NSPoint(x: w * 0.82, y: h * 0.52))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.24, y: h * 0.62), controlPoint2: NSPoint(x: w * 0.31, y: h * 0.86))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w * 0.64, y: h * 0.80), controlPoint2: NSPoint(x: w * 0.80, y: h * 0.56))

        case .up:
            let p0 = NSPoint(x: 2.0, y: h - 1.5)
            let p1 = NSPoint(x: w - 2.0, y: h - 1.5)
            let tip = NSPoint(x: w * 0.42, y: 1.5)
            let s0 = NSPoint(x: 2.6, y: h - 3.6)
            let s1 = NSPoint(x: w - 2.6, y: h - 3.6)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.22, y: h * 0.40), controlPoint2: NSPoint(x: w * 0.30, y: h * 0.15))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w * 0.65, y: h * 0.20), controlPoint2: NSPoint(x: w * 0.82, y: h * 0.48))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.24, y: h * 0.38), controlPoint2: NSPoint(x: w * 0.31, y: h * 0.14))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w * 0.64, y: h * 0.20), controlPoint2: NSPoint(x: w * 0.80, y: h * 0.44))

        case .left:
            let p0 = NSPoint(x: w - 1.5, y: 2.0)
            let p1 = NSPoint(x: w - 1.5, y: h - 2.0)
            let tip = NSPoint(x: 1.5, y: h * 0.62)
            let s0 = NSPoint(x: w - 3.6, y: 2.8)
            let s1 = NSPoint(x: w - 3.6, y: h - 2.8)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.44, y: h * 0.26), controlPoint2: NSPoint(x: w * 0.18, y: h * 0.46))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w * 0.34, y: h * 0.82), controlPoint2: NSPoint(x: w * 0.62, y: h * 0.84))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.42, y: h * 0.28), controlPoint2: NSPoint(x: w * 0.18, y: h * 0.46))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w * 0.36, y: h * 0.80), controlPoint2: NSPoint(x: w * 0.62, y: h * 0.82))

        case .right:
            let p0 = NSPoint(x: 1.5, y: 2.0)
            let p1 = NSPoint(x: 1.5, y: h - 2.0)
            let tip = NSPoint(x: w - 1.5, y: h * 0.62)
            let s0 = NSPoint(x: 3.6, y: 2.8)
            let s1 = NSPoint(x: 3.6, y: h - 2.8)

            fillPath.move(to: p0)
            fillPath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.56, y: h * 0.26), controlPoint2: NSPoint(x: w * 0.82, y: h * 0.46))
            fillPath.curve(to: p1, controlPoint1: NSPoint(x: w * 0.66, y: h * 0.82), controlPoint2: NSPoint(x: w * 0.38, y: h * 0.84))
            fillPath.close()

            strokePath.move(to: s0)
            strokePath.curve(to: tip, controlPoint1: NSPoint(x: w * 0.58, y: h * 0.28), controlPoint2: NSPoint(x: w * 0.82, y: h * 0.46))
            strokePath.curve(to: s1, controlPoint1: NSPoint(x: w * 0.64, y: h * 0.80), controlPoint2: NSPoint(x: w * 0.38, y: h * 0.82))
        }

        fill.setFill()
        fillPath.fill()

        border.setStroke()
        strokePath.lineWidth = 1.35
        strokePath.lineCapStyle = .round
        strokePath.lineJoinStyle = .round
        strokePath.stroke()
    }

    private func drawCuteThoughtDots(w: CGFloat, h: CGFloat, fill: NSColor, border: NSColor) {
        let bigCenter: NSPoint
        let smallCenter: NSPoint
        let bigRadius: CGFloat = 4.8
        let smallRadius: CGFloat = 3.0

        switch direction {
        case .bottomLeft:
            bigCenter = NSPoint(x: w - 7.5, y: 6.2)
            smallCenter = NSPoint(x: 5.4, y: h - 5.6)
        case .bottomRight:
            bigCenter = NSPoint(x: 7.5, y: 6.2)
            smallCenter = NSPoint(x: w - 5.4, y: h - 5.6)
        case .topLeft:
            bigCenter = NSPoint(x: w - 7.5, y: h - 6.2)
            smallCenter = NSPoint(x: 5.4, y: 5.6)
        case .topRight:
            bigCenter = NSPoint(x: 7.5, y: h - 6.2)
            smallCenter = NSPoint(x: w - 5.4, y: 5.6)
        case .down:
            bigCenter = NSPoint(x: w * 0.52, y: 5.5)
            smallCenter = NSPoint(x: w * 0.42, y: h - 4.2)
        case .up:
            bigCenter = NSPoint(x: w * 0.52, y: h - 5.5)
            smallCenter = NSPoint(x: w * 0.42, y: 4.2)
        case .left:
            bigCenter = NSPoint(x: w - 5.5, y: h * 0.48)
            smallCenter = NSPoint(x: 4.2, y: h * 0.62)
        case .right:
            bigCenter = NSPoint(x: 5.5, y: h * 0.48)
            smallCenter = NSPoint(x: w - 4.2, y: h * 0.62)
        }

        for (c, r) in [(bigCenter, bigRadius), (smallCenter, smallRadius)] {
            let rect = NSRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            let oval = NSBezierPath(ovalIn: rect)
            fill.setFill()
            oval.fill()
            border.setStroke()
            oval.lineWidth = 1.25
            oval.stroke()

            // Tiny glossy highlight dot on upper-left of each thought bubble
            let hr = max(1.0, r * 0.30)
            let hRect = NSRect(x: c.x - r * 0.46, y: c.y - r * 0.48, width: hr * 1.4, height: hr * 1.1)
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(ovalIn: hRect).fill()
        }
    }
}

// MARK: - Soft Cute Cloud / Comic Bubble Card (Thought & Casual Chat)

final class CuteBubbleCardView: NSView {
    enum Variant {
        case thought
        case chat
        case jealous
        case voiceEcho
    }

    let bodyView = NSView()
    let tailFillColor: NSColor
    let tailBorderColor: NSColor

    private let variant: Variant
    private let isOlder: Bool
    private let isSpeaking: Bool
    private let isPaused: Bool
    private let maxRadius: CGFloat
    private let clipContainer = NSView()
    private let gradientLayer = CAGradientLayer()
    private let glossLayer = CALayer()
    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(
        variant: Variant,
        isOlder: Bool = false,
        isSpeaking: Bool = false,
        isPaused: Bool = false,
        maxCornerRadius: CGFloat = 22.0
    ) {
        self.variant = variant
        self.isOlder = isOlder
        self.isSpeaking = isSpeaking
        self.isPaused = isPaused
        self.maxRadius = maxCornerRadius

        let topCol: NSColor
        let botCol: NSColor
        let baseBorder: NSColor
        switch variant {
        case .thought:
            topCol = BubblePalette.cuteThoughtTop
            botCol = BubblePalette.cuteThoughtBottom
            baseBorder = BubblePalette.cuteThoughtBorder
        case .chat:
            topCol = BubblePalette.cuteChatTop
            botCol = BubblePalette.cuteChatBottom
            baseBorder = BubblePalette.cuteChatBorder
        case .jealous:
            topCol = BubblePalette.cuteJealousTop
            botCol = BubblePalette.cuteJealousBottom
            baseBorder = BubblePalette.cuteJealousBorder
        case .voiceEcho:
            topCol = BubblePalette.cuteVoiceEchoTop
            botCol = BubblePalette.cuteVoiceEchoBottom
            baseBorder = BubblePalette.cuteVoiceEchoBorder
        }

        let resolvedBorder: NSColor
        if isSpeaking {
            resolvedBorder = BubblePalette.cuteSpeakingBorder
        } else if isPaused {
            resolvedBorder = BubblePalette.cutePausedBorder
        } else {
            resolvedBorder = baseBorder
        }

        self.tailFillColor = botCol
        self.tailBorderColor = resolvedBorder

        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = isSpeaking ? BubblePalette.cuteSpeakingShadow.cgColor : BubblePalette.cuteShadowColor.cgColor
        layer?.shadowOpacity = isOlder ? 0.16 : (isSpeaking ? 0.34 : 0.24)
        layer?.shadowRadius = isOlder ? 7.0 : (isSpeaking ? 13.0 : 10.0)
        layer?.shadowOffset = CGSize(width: 0, height: -3)

        if isOlder {
            alphaValue = 0.85
        }

        clipContainer.wantsLayer = true
        clipContainer.layer?.masksToBounds = true
        clipContainer.layer?.borderWidth = isSpeaking ? 1.65 : 1.35
        clipContainer.layer?.borderColor = resolvedBorder.cgColor
        clipContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(clipContainer)

        gradientLayer.colors = [topCol.cgColor, botCol.cgColor]
        gradientLayer.startPoint = CGPoint(x: 0.2, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 0.8, y: 1.0)
        clipContainer.layer?.addSublayer(gradientLayer)

        // Subtle candy-like top sheen highlight
        glossLayer.backgroundColor = NSColor.white.withAlphaComponent(0.70).cgColor
        clipContainer.layer?.addSublayer(glossLayer)

        bodyView.translatesAutoresizingMaskIntoConstraints = false
        clipContainer.addSubview(bodyView)

        NSLayoutConstraint.activate([
            clipContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            clipContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            clipContainer.topAnchor.constraint(equalTo: topAnchor),
            clipContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            bodyView.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            bodyView.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),
            bodyView.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            bodyView.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let radius = min(bounds.height / 2.0, maxRadius)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipContainer.layer?.cornerRadius = radius
        gradientLayer.frame = clipContainer.bounds
        gradientLayer.cornerRadius = radius
        let glossW = max(0, clipContainer.bounds.width - radius * 1.4)
        glossLayer.frame = CGRect(
            x: radius * 0.7,
            y: 1.5,
            width: glossW,
            height: 2.0
        )
        glossLayer.cornerRadius = 1.0
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverArea {
            removeTrackingArea(existing)
            hoverArea = nil
        }
        guard isOlder else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if isOlder {
            animator().alphaValue = 1.0
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if isOlder {
            animator().alphaValue = 0.85
        }
    }

    func playPopIn() {
        guard let lyr = layer else { return }
        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.0
        opacityAnim.toValue = Float(alphaValue)
        opacityAnim.duration = 0.20
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let moveAnim = CABasicAnimation(keyPath: "transform.translation.y")
        moveAnim.fromValue = 6.0
        moveAnim.toValue = 0.0
        moveAnim.duration = 0.24
        moveAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.15, 0.36, 1.0)

        lyr.add(opacityAnim, forKey: "cutePopOpacity")
        lyr.add(moveAnim, forKey: "cutePopFloat")
    }
}

// MARK: - Frosted Deep-Violet Glass Card

final class GlassOverlayView: NSView {
    private let gradientLayer = CAGradientLayer()
    private let topHighlightLayer = CALayer()
    var cornerRadius: CGFloat = 18.0 { didSet { updateLayerFrames() } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true

        gradientLayer.colors = [BubblePalette.glassTop.cgColor, BubblePalette.glassBottom.cgColor]
        gradientLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        layer?.addSublayer(gradientLayer)

        topHighlightLayer.backgroundColor = BubblePalette.topHighlight.cgColor
        layer?.addSublayer(topHighlightLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updateLayerFrames()
    }

    private func updateLayerFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        gradientLayer.cornerRadius = cornerRadius
        topHighlightLayer.frame = CGRect(
            x: cornerRadius * 0.5,
            y: 0.5,
            width: max(0, bounds.width - cornerRadius),
            height: 0.75
        )
        CATransaction.commit()
    }
}

final class GlassCardView: NSView {
    enum Style {
        case normal
        case older
        case speakingActive
        case speakingPaused
        case approval
        case toast
        case reportSuccess
        case reportError
    }

    let bodyView = NSView()
    private let style: Style
    private let requestedRadius: CGFloat
    private let clipContainer = NSView()
    private let effectView = NSVisualEffectView()
    private let overlayView = GlassOverlayView()
    private var hoverArea: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(style: Style, cornerRadius: CGFloat) {
        self.style = style
        self.requestedRadius = cornerRadius
        super.init(frame: .zero)

        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowColor = BubblePalette.shadowColor.cgColor
        layer?.shadowOpacity = (style == .older) ? 0.36 : 0.52
        layer?.shadowRadius = (style == .older) ? 8.0 : 12.0
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        if style == .older {
            alphaValue = 0.84
        }

        clipContainer.wantsLayer = true
        clipContainer.layer?.masksToBounds = true
        clipContainer.layer?.borderWidth = 1.0
        clipContainer.layer?.borderColor = borderColor(for: style).cgColor
        clipContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(clipContainer)

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.wantsLayer = true
        effectView.layer?.masksToBounds = true
        effectView.translatesAutoresizingMaskIntoConstraints = false
        clipContainer.addSubview(effectView)

        overlayView.cornerRadius = cornerRadius
        overlayView.translatesAutoresizingMaskIntoConstraints = false
        clipContainer.addSubview(overlayView)

        bodyView.translatesAutoresizingMaskIntoConstraints = false
        clipContainer.addSubview(bodyView)

        NSLayoutConstraint.activate([
            clipContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            clipContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            clipContainer.topAnchor.constraint(equalTo: topAnchor),
            clipContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            effectView.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),
            effectView.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor),

            overlayView.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            overlayView.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),
            overlayView.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            overlayView.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor),

            bodyView.leadingAnchor.constraint(equalTo: clipContainer.leadingAnchor),
            bodyView.trailingAnchor.constraint(equalTo: clipContainer.trailingAnchor),
            bodyView.topAnchor.constraint(equalTo: clipContainer.topAnchor),
            bodyView.bottomAnchor.constraint(equalTo: clipContainer.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func borderColor(for style: Style) -> NSColor {
        switch style {
        case .speakingActive: return BubblePalette.speakingBorder
        case .speakingPaused: return BubblePalette.pausedBorder
        case .approval: return BubblePalette.approvalBorder
        case .reportSuccess: return BubblePalette.reportSuccessBorder
        case .reportError: return BubblePalette.reportErrorBorder
        case .normal, .older, .toast: return BubblePalette.glassBorder
        }
    }

    override func layout() {
        super.layout()
        let radius = (style == .toast) ? min(bounds.height / 2.0, 22.0) : requestedRadius
        clipContainer.layer?.cornerRadius = radius
        effectView.layer?.cornerRadius = radius
        overlayView.cornerRadius = radius
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverArea {
            removeTrackingArea(existing)
            hoverArea = nil
        }
        guard style == .older else { return }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if style == .older {
            animator().alphaValue = 1.0
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if style == .older {
            animator().alphaValue = 0.84
        }
    }

    func playPopIn() {
        guard let lyr = layer else { return }
        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.0
        opacityAnim.toValue = Float(alphaValue)
        opacityAnim.duration = 0.18
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        let moveAnim = CABasicAnimation(keyPath: "transform.translation.y")
        moveAnim.fromValue = 5.0
        moveAnim.toValue = 0.0
        moveAnim.duration = 0.20
        moveAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

        lyr.add(opacityAnim, forKey: "popInOpacity")
        lyr.add(moveAnim, forKey: "popInMove")
    }
}

// MARK: - Deterministic Wrapping Label

final class WrappingLabel: NSTextField {
    private let fixedMaxWidth: CGFloat

    init(text: String, font: NSFont, color: NSColor, maxWidth: CGFloat) {
        self.fixedMaxWidth = max(40, maxWidth)
        super.init(frame: .zero)
        self.stringValue = text
        self.font = font
        self.textColor = color
        self.drawsBackground = false
        self.isBezeled = false
        self.isBordered = false
        self.isEditable = false
        self.isSelectable = false
        self.usesSingleLineMode = false
        self.maximumNumberOfLines = 0
        self.lineBreakMode = .byWordWrapping
        self.cell?.wraps = true
        self.cell?.isScrollable = false
        self.preferredMaxLayoutWidth = self.fixedMaxWidth
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        guard let cell = self.cell else { return super.intrinsicContentSize }
        let measured = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: fixedMaxWidth, height: .greatestFiniteMagnitude))
        return NSSize(width: min(fixedMaxWidth, ceil(measured.width) + 2), height: ceil(measured.height) + 2)
    }
}

// MARK: - Dynamic Approval Queue Counter Badge ("Needs You (1/N)")

final class ApprovalQueueBadgeView: NSView {
    private let label: NSTextField

    init(text: String, scale s: CGFloat) {
        self.label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        layer?.backgroundColor = NSColor(srgbRed: 0.961, green: 0.451, blue: 0.086, alpha: 0.28).cgColor
        layer?.borderColor = NSColor(srgbRed: 0.992, green: 0.749, blue: 0.240, alpha: 0.58).cgColor
        translatesAutoresizingMaskIntoConstraints = false

        label.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5 * s, weight: .semibold)
        label.textColor = NSColor(srgbRed: 1.0, green: 0.945, blue: 0.800, alpha: 1.0)
        label.drawsBackground = false
        label.isBezeled = false
        label.isBordered = false
        label.isEditable = false
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        let padH = max(6.0, (7.0 * s).rounded())
        let padV = max(2.0, (3.0 * s).rounded())
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padH),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padH),
            label.topAnchor.constraint(equalTo: topAnchor, constant: padV),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padV)
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setText(_ text: String) {
        label.stringValue = text
        invalidateIntrinsicContentSize()
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }
}

