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

    enum ActiveContent {
        case none
        case bubbleStack
        case toast(text: String)
        case listening(mode: VoiceHotkeyMode, transcript: String, chatMode: Bool)
        case approval(ApprovalRequest)
        case quota(QuotaData, isRefreshing: Bool)
        case systemMonitor(SystemMetrics, isRefreshing: Bool)
    }

    enum TailSide: String {
        case bottom
        case top
        case left
        case right
        case none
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

    nonisolated(unsafe) var dismissTimer: Timer?
    nonisolated(unsafe) var quotaHoverHideTimer: Timer?
    nonisolated(unsafe) var quotaCountdownTimer: Timer?
    nonisolated(unsafe) var approvalCountdownTimer: Timer?
    nonisolated(unsafe) private var globalClickMonitor: Any?
    nonisolated(unsafe) private var localClickMonitor: Any?

    var bubbleStack: [StackedBubbleItem] = []
    var renderedBubbleIDs: Set<String> = []
    let maxVisibleBubbles = 2
    private var lastTailSide: TailSide = .bottom
    private var lastTailOffsetX: CGFloat = 140
    private var lastTailOffsetY: CGFloat = 24
    var lastBubbleTTLMs: Int = 6500
    var playbackState: AudioPlaybackState = .idle
    var ttsEnabled: Bool = true

    // Live subview references for flicker-free incremental updates
    weak var listeningWaveformView: ListeningWaveformView?
    weak var listeningTranscriptLabel: WrappingLabel?
    weak var listeningCardWidthConstraint: NSLayoutConstraint?
    var listeningChatMode: Bool = false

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
    var shouldIgnoreQuotaOutsideClick: (() -> Bool)?
    var onQuotaStateChanged: ((_ visible: Bool, _ pinned: Bool) -> Void)?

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
    }

    deinit {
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
            if isShowingQuota || isShowingSystem {
                hidePanel()
            } else {
                panel.orderOut(nil)
            }
        } else if isVisible {
            reposition()
            panel.orderFrontRegardless()
        }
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
        if hovering {
            quotaHoverHideTimer?.invalidate()
            quotaHoverHideTimer = nil
            if !isShowingQuota && !isShowingSystem && !isListening && activeApproval == nil && !bubbleStack.isEmpty {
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
    }

    func clearLiveRefs() {
        listeningWaveformView = nil
        listeningTranscriptLabel = nil
        listeningCardWidthConstraint = nil
        approvalCountdownLabel = nil
        approvalProgressBar = nil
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
        case let .approval(req):
            renderApproval(req, animatePopIn: animatePopIn)
        case let .quota(data, isRefreshing):
            renderQuota(data, isRefreshing: isRefreshing, animatePopIn: animatePopIn)
        case let .systemMonitor(metrics, isRefreshing):
            renderSystemMonitor(metrics, isRefreshing: isRefreshing, animatePopIn: animatePopIn)
        }
    }

    func hidePanel() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        stopModeTimers()
        clearQuotaState()
        isHoveringBubble = false
        activeContent = .none
        renderedBubbleIDs.removeAll()
        guard isVisible else {
            panel.orderOut(nil)
            return
        }
        isVisible = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isVisible else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    func presentPanel() {
        isVisible = true
        guard !isSuppressed else { return }
        reposition()
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }
    }

    // MARK: - Sizing & Smart Vertical/Side Positioning

    func updateDesiredSizeFromLayout() {
        rootView.layoutSubtreeIfNeeded()
        let fit = rootView.fittingSize
        if fit.width > 20, fit.height > 20 {
            desiredSize = NSSize(width: ceil(fit.width), height: ceil(fit.height))
        }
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

        var originX: CGFloat
        var originY: CGFloat
        var tailSide: TailSide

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

        let newFrame = NSRect(x: originX.rounded(), y: originY.rounded(), width: width, height: height)
        if panel.frame != newFrame {
            panel.setFrame(newFrame, display: true)
        }

        let tailOffsetX = min(max(petFrame.midX - newFrame.minX, 28), width - 28).rounded()
        let faceY = petFrame.minY + petFrame.height * 0.76
        let tailOffsetY = max(18, (faceY - (newFrame.minY + 8)).rounded())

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
    private let tailView = BubbleTailView()
    private var tailEnabled: Bool = false
    private var tailAnchorCards: [GlassCardView] = []
    private let outerInset: CGFloat = 14.0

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

    func setContentView(_ view: NSView?, tailEnabled: Bool, tailAnchorCards: [GlassCardView] = []) {
        contentHolder.subviews.forEach { $0.removeFromSuperview() }
        self.tailEnabled = tailEnabled
        self.tailAnchorCards = tailAnchorCards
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
        guard let targetCard = (side == .top) ? tailAnchorCards.first : tailAnchorCards.last else {
            tailView.isHidden = true
            return
        }

        let cardRect = convert(targetCard.bounds, from: targetCard)
        guard cardRect.width > 10, cardRect.height > 10 else {
            tailView.isHidden = true
            return
        }

        tailView.isHidden = false
        let baseLen: CGFloat = 14.0
        let depth: CGFloat = 8.0

        switch side {
        case .bottom:
            let cx = min(max(offsetX, cardRect.minX + 20), cardRect.maxX - 20)
            tailView.direction = .down
            tailView.frame = NSRect(x: (cx - baseLen / 2).rounded(), y: (cardRect.maxY - 1).rounded(), width: baseLen, height: depth)
        case .top:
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

// MARK: - Vector Crystal Speech Tail

final class BubbleTailView: NSView {
    enum Direction { case down, up, left, right }
    var direction: Direction = .down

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

        let fillPath = NSBezierPath()
        let strokePath = NSBezierPath()

        switch direction {
        case .down:
            fillPath.move(to: NSPoint(x: 0, y: 0))
            fillPath.line(to: NSPoint(x: w, y: 0))
            fillPath.line(to: NSPoint(x: w / 2, y: h))
            fillPath.close()

            strokePath.move(to: NSPoint(x: 0.5, y: 0.5))
            strokePath.line(to: NSPoint(x: w / 2, y: h - 0.5))
            strokePath.line(to: NSPoint(x: w - 0.5, y: 0.5))
        case .up:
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

