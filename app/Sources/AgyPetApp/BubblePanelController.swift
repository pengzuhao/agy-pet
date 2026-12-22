import Foundation
import AppKit
import QuartzCore
import OSLog

// MARK: - Native AppKit Bubble Panel Controller (Zero WebKit)

@MainActor
final class BubblePanelController: NSObject {
    private struct StackedBubbleItem {
        let id: String
        let text: String
        let emotion: String
        let kind: String
        let audioId: String?
        var isSpeaking: Bool
        var isPaused: Bool
    }

    private enum ActiveContent {
        case none
        case bubbleStack
        case toast(text: String)
        case listening(mode: VoiceHotkeyMode, transcript: String, chatMode: Bool)
        case approval(ApprovalRequest)
        case quota(QuotaData, isRefreshing: Bool)
        case systemMonitor(SystemMetrics, isRefreshing: Bool)
    }

    fileprivate enum TailSide: String {
        case bottom
        case top
        case left
        case right
        case none
    }

    let panel: OverlayPanel
    private let rootView: BubbleRootView

    private var petFrame: NSRect = .zero
    private var bubbleOffsetY: CGFloat = 14.0
    private var bubbleScale: Double = 1.0
    private var bubblePosition: String = "smart_vertical"
    private var desiredSize: NSSize = NSSize(width: 320, height: 100)

    private var activeContent: ActiveContent = .none
    private var isVisible = false
    private var isSuppressed = false
    private var isSpeechBubbleMutedForEdgeDock = false
    private var isListening = false
    private(set) var isShowingQuota = false
    private(set) var isQuotaPinned = false
    private(set) var isShowingSystem = false
    private var isHoveringBubble = false
    private var isHoveringQuotaTrigger = false
    private let quotaHoverGraceSec: TimeInterval = 0.55
    private var characterSelfName: String = "大肥鱼"
    private var characterEmoji: String = "✦"
    private var activeApproval: ApprovalRequest?
    private var approvalDeadline: Date?
    private var approvalTotalSec: TimeInterval = 30.0
    private var approvalPresentedAt: Date?
    private let allowClickGuardSec: TimeInterval = 0.5
    private let approvalLog = Logger(subsystem: "com.agypet.app", category: "approval")

    nonisolated(unsafe) private var dismissTimer: Timer?
    nonisolated(unsafe) private var quotaHoverHideTimer: Timer?
    nonisolated(unsafe) private var quotaCountdownTimer: Timer?
    nonisolated(unsafe) private var approvalCountdownTimer: Timer?
    nonisolated(unsafe) private var globalClickMonitor: Any?
    nonisolated(unsafe) private var localClickMonitor: Any?

    private var bubbleStack: [StackedBubbleItem] = []
    private var renderedBubbleIDs: Set<String> = []
    private let maxVisibleBubbles = 2
    private var lastTailSide: TailSide = .bottom
    private var lastTailOffsetX: CGFloat = 140
    private var lastTailOffsetY: CGFloat = 24
    private var lastBubbleTTLMs: Int = 6500
    private var playbackState: AudioPlaybackState = .idle
    private var ttsEnabled: Bool = true

    // Live subview references for flicker-free incremental updates
    private weak var listeningWaveformView: ListeningWaveformView?
    private weak var listeningTranscriptLabel: WrappingLabel?
    private weak var listeningCardWidthConstraint: NSLayoutConstraint?
    private var listeningChatMode: Bool = false

    private weak var approvalCountdownLabel: NSTextField?
    private weak var approvalProgressBar: GradientProgressBar?

    private var currentQuotaData: QuotaData?
    private var quotaCountdownBindings: [(item: QuotaItem, label: NSTextField)] = []
    private weak var quotaRefreshButton: BubblePillButton?
    private weak var quotaPinButton: BubblePillButton?
    private weak var systemRefreshButton: BubblePillButton?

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
    private static let isoFormatterWithFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoFormatterBasic: ISO8601DateFormatter = {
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

    // MARK: - Mode 1: Minimal Speech Bubble Stack

    func showBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        pushBubble(bubble, audioID: audioID, replaceStack: replaceStack)
    }

    func pushBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        if isSpeechBubbleMutedForEdgeDock { return }
        let trimmed = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !isListening else { return }
        if activeApproval != nil { return } // Don't cover an active approval card

        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        if replaceStack || bubble.kind == "showcase" {
            bubbleStack.removeAll()
        }

        let itemID = bubble.id.isEmpty ? UUID().uuidString : bubble.id
        let isCurSpeaking = (audioID != nil && playbackState.activeAudioID == audioID && playbackState.isPlaying)
        let isCurPaused = (audioID != nil && playbackState.activeAudioID == audioID && playbackState.isPaused)

        if let existingIdx = bubbleStack.firstIndex(where: { $0.id == itemID || ($0.text == trimmed && $0.kind == bubble.kind) }) {
            bubbleStack[existingIdx] = StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                audioId: audioID ?? bubbleStack[existingIdx].audioId,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused
            )
        } else {
            bubbleStack.append(StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                audioId: audioID,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused
            ))
            while bubbleStack.count > maxVisibleBubbles {
                bubbleStack.removeFirst()
            }
        }

        syncSpeakingFlagsOnStack()
        lastBubbleTTLMs = max(2400, bubble.ttlMs)
        activeContent = .bubbleStack
        renderBubbleStack(animateNewOnly: true)
        presentPanel()
        scheduleBubbleDismissIfNeeded(ttlMs: lastBubbleTTLMs)
    }

    func dismissBubble(id: String? = nil) {
        if let id = id {
            bubbleStack.removeAll(where: { $0.id == id })
        } else {
            bubbleStack.removeAll()
        }
        onStopSpeechRequested?()
        if bubbleStack.isEmpty {
            renderedBubbleIDs.removeAll()
            hidePanel()
        } else {
            activeContent = .bubbleStack
            renderBubbleStack(animateNewOnly: true)
            reposition()
            scheduleBubbleDismissIfNeeded()
        }
    }

    func clearBubbleStack() {
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        hidePanel()
    }

    private func syncSpeakingFlagsOnStack() {
        for idx in bubbleStack.indices {
            let aid = bubbleStack[idx].audioId
            let matched = (aid != nil && aid == playbackState.activeAudioID)
            bubbleStack[idx].isSpeaking = matched && playbackState.isPlaying
            bubbleStack[idx].isPaused = matched && playbackState.isPaused
        }
    }

    private func renderBubbleStack(animateNewOnly: Bool) {
        clearLiveRefs()
        guard !bubbleStack.isEmpty else {
            renderedBubbleIDs.removeAll()
            rootView.setContentView(nil, tailEnabled: false)
            return
        }

        let s = CGFloat(bubbleScale)
        let prevIDs = renderedBubbleIDs
        var nextIDs = Set<String>()

        let stackView = NSStackView()
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = (7.0 * s).rounded()
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let isMulti = bubbleStack.count > 1
        let maxCardWidth = (304.0 * s).rounded()
        let minCardWidth = (156.0 * s).rounded()
        let padH = (12.0 * s).rounded()
        let padV = (10.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let rowGap: CGFloat = 8.0
        let font = NSFont.systemFont(ofSize: 13.5 * s, weight: .regular)

        // Compute consistent width across stacked cards; compact width for short single cards
        let cardWidth: CGFloat
        if isMulti {
            cardWidth = maxCardWidth
        } else {
            let text = bubbleStack[0].text
            let singleLineW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
            let needed = singleLineW + padH * 2 + closeSize + rowGap + 6
            cardWidth = min(maxCardWidth, max(minCardWidth, needed))
        }

        let textMaxWidth = max(60, cardWidth - padH * 2 - closeSize - rowGap)
        var cards: [GlassCardView] = []

        for (idx, item) in bubbleStack.enumerated() {
            nextIDs.insert(item.id)
            let isNew = !prevIDs.hasElement(item.id)
            let isLast = (idx == bubbleStack.count - 1)

            let style: GlassCardView.Style
            if item.isSpeaking {
                style = .speakingActive
            } else if item.isPaused {
                style = .speakingPaused
            } else if !isLast {
                style = .older
            } else {
                style = .normal
            }

            let card = GlassCardView(style: style, cornerRadius: (17.0 * s).rounded())
            card.translatesAutoresizingMaskIntoConstraints = false
            card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

            // Minimal speech row: ONLY text + top-right × close button (user iron rule)
            let label = WrappingLabel(text: item.text, font: font, color: BubblePalette.textMain, maxWidth: textMaxWidth)
            label.translatesAutoresizingMaskIntoConstraints = false

            let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
            closeBtn.toolTip = "关闭并停止说话"
            let targetID = item.id
            closeBtn.onClick = { [weak self] in
                self?.dismissBubble(id: targetID)
            }

            card.bodyView.addSubview(label)
            card.bodyView.addSubview(closeBtn)

            let cardPadV = (style == .older) ? (8.5 * s).rounded() : padV
            let labelBottomFit = label.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -cardPadV)
            labelBottomFit.priority = .defaultHigh
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
                label.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: cardPadV),
                label.bottomAnchor.constraint(lessThanOrEqualTo: card.bodyView.bottomAnchor, constant: -cardPadV),
                labelBottomFit,
                label.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -rowGap),

                closeBtn.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
                closeBtn.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: cardPadV),
                closeBtn.bottomAnchor.constraint(lessThanOrEqualTo: card.bodyView.bottomAnchor, constant: -cardPadV)
            ])

            stackView.addArrangedSubview(card)
            cards.append(card)

            if animateNewOnly && isNew {
                card.playPopIn()
            }
        }

        renderedBubbleIDs = nextIDs
        rootView.setContentView(stackView, tailEnabled: true, tailAnchorCards: cards)
        updateDesiredSizeFromLayout()
    }

    private func scheduleBubbleDismissIfNeeded(ttlMs: Int? = nil) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard !bubbleStack.isEmpty, !isListening, !isShowingQuota, !isShowingSystem, activeApproval == nil else { return }
        guard !isHoveringBubble, !playbackState.isActive else { return }
        let ttl = max(2000, ttlMs ?? lastBubbleTTLMs)
        dismissTimer = Timer.scheduledTimer(withTimeInterval: Double(ttl) / 1000.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard !self.isHoveringBubble, !self.playbackState.isActive else { return }
                self.bubbleStack.removeAll()
                self.renderedBubbleIDs.removeAll()
                self.hidePanel()
            }
        }
    }

    // MARK: - Mode 2: Toast Pill

    func showToast(_ text: String, duration: TimeInterval = 1.6) {
        if isSpeechBubbleMutedForEdgeDock { return }
        guard !isListening, activeApproval == nil else { return }
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        activeContent = .toast(text: text)
        renderToast(text: text, animatePopIn: true)
        presentPanel()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hidePanel()
            }
        }
    }

    private func renderToast(text: String, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let font = NSFont.systemFont(ofSize: 12.5 * s, weight: .semibold)
        let padH = (16.0 * s).rounded()
        let padV = (8.0 * s).rounded()
        let maxTextW = (340.0 * s).rounded()

        let singleW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let textW = min(maxTextW, max((90.0 * s).rounded(), singleW + 4))

        let label = WrappingLabel(text: text, font: font, color: BubblePalette.toastText, maxWidth: textW)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        let card = GlassCardView(style: .toast, cornerRadius: 18.0)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.bodyView.addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            label.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            label.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            label.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV)
        ])

        rootView.setContentView(card, tailEnabled: false)
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    // MARK: - Mode 3: Real-time Voice Listening Card

    func showListening(mode: VoiceHotkeyMode, transcript: String = "", chatMode: Bool = false) {
        isListening = true
        listeningChatMode = chatMode
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        activeContent = .listening(mode: mode, transcript: transcript, chatMode: chatMode)
        renderListening(mode: mode, transcript: transcript, chatMode: chatMode, animatePopIn: true)
        presentPanel()
    }

    func updateListeningPartial(_ text: String) {
        updateListeningTranscript(text)
    }

    func updateListeningTranscript(_ text: String) {
        guard isListening else { return }
        if case let .listening(mode, _, chatMode) = activeContent {
            activeContent = .listening(mode: mode, transcript: text, chatMode: chatMode)
        }
        guard let label = listeningTranscriptLabel else { return }
        let s = CGFloat(bubbleScale)
        if text.isEmpty {
            label.font = NSFont.systemFont(ofSize: 12.0 * s, weight: .regular)
            label.textColor = BubblePalette.textMuted
            label.stringValue = listeningChatMode
                ? "直接开口说话即可，停顿片刻自动发送（说“退出聊天”或点 × 结束）"
                : "正在聆听…"
        } else {
            label.font = NSFont.systemFont(ofSize: 13.0 * s, weight: .regular)
            label.textColor = BubblePalette.toastText
            label.stringValue = text
        }
        label.invalidateIntrinsicContentSize()
        updateDesiredSizeFromLayout()
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func updateListeningLevel(_ level: Double) {
        guard isListening else { return }
        let clamped = max(0.0, min(1.0, level))
        listeningWaveformView?.updateLevel(clamped)
    }

    func endListening() {
        guard isListening else { return }
        isListening = false
        listeningWaveformView = nil
        listeningTranscriptLabel = nil
        if let approval = activeApproval {
            showApproval(approval)
        } else {
            hidePanel()
        }
    }

    private func renderListening(mode: VoiceHotkeyMode, transcript: String, chatMode: Bool, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (304.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()

        let isDispatch = (mode == .dispatch)
        let badgeStyle: BubbleBadgeView.Style = isDispatch ? .dispatch : .happy
        let dotColor = chatMode ? BubblePalette.emerald : BubblePalette.rose
        let badgeText = chatMode
            ? "连续聊天中 · 说完自动发送"
            : (isDispatch ? "直发侧边栏任务 · ⌥⇧Space" : "语音对话中 · ⌥Space")
        let placeholder = chatMode
            ? "直接开口说话即可，停顿片刻自动发送（说“退出聊天”或点 × 结束）"
            : "松开快捷键即发送，正在聆听…"

        let card = GlassCardView(style: .normal, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        let widthC = card.widthAnchor.constraint(equalToConstant: cardWidth)
        widthC.isActive = true
        listeningCardWidthConstraint = widthC

        // Header: pulsing dot inside badge + close button
        let badge = BubbleBadgeView(text: badgeText, style: badgeStyle, scale: s, pulsingDotColor: dotColor)
        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = chatMode ? "退出连续聊天模式（⌥⌃Space）" : "取消"
        closeBtn.onClick = { [weak self] in
            self?.onListeningCancelRequested?()
        }

        let headerRow = NSStackView(views: [badge, makeSpacer(), closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Waveform
        let waveform = ListeningWaveformView(scale: s)
        waveform.translatesAutoresizingMaskIntoConstraints = false
        listeningWaveformView = waveform

        // Transcript box
        let transcriptBox = NSView()
        transcriptBox.wantsLayer = true
        transcriptBox.layer?.backgroundColor = BubblePalette.insetDarkBg.cgColor
        transcriptBox.layer?.borderColor = BubblePalette.insetBorder.cgColor
        transcriptBox.layer?.borderWidth = 1.0
        transcriptBox.layer?.cornerRadius = (10.0 * s).rounded()
        transcriptBox.translatesAutoresizingMaskIntoConstraints = false

        let boxPadH = (10.0 * s).rounded()
        let boxPadV = (7.5 * s).rounded()
        let textMaxWidth = max(80, cardWidth - padH * 2 - boxPadH * 2)

        let displayText = transcript.isEmpty ? placeholder : transcript
        let displayFont = NSFont.systemFont(ofSize: (transcript.isEmpty ? 12.0 : 13.0) * s, weight: .regular)
        let displayColor = transcript.isEmpty ? BubblePalette.textMuted : BubblePalette.toastText

        let transcriptLabel = WrappingLabel(text: displayText, font: displayFont, color: displayColor, maxWidth: textMaxWidth)
        transcriptLabel.translatesAutoresizingMaskIntoConstraints = false
        listeningTranscriptLabel = transcriptLabel

        transcriptBox.addSubview(transcriptLabel)
        NSLayoutConstraint.activate([
            transcriptLabel.leadingAnchor.constraint(equalTo: transcriptBox.leadingAnchor, constant: boxPadH),
            transcriptLabel.trailingAnchor.constraint(equalTo: transcriptBox.trailingAnchor, constant: -boxPadH),
            transcriptLabel.topAnchor.constraint(equalTo: transcriptBox.topAnchor, constant: boxPadV),
            transcriptLabel.bottomAnchor.constraint(equalTo: transcriptBox.bottomAnchor, constant: -boxPadV)
        ])

        let bodyStack = NSStackView(views: [headerRow, waveform, transcriptBox])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (8.0 * s).rounded()
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            waveform.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            waveform.heightAnchor.constraint(equalToConstant: (28.0 * s).rounded()),
            transcriptBox.widthAnchor.constraint(equalTo: bodyStack.widthAnchor)
        ])

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    // MARK: - Mode 4: High-Risk Approval Confirmation Card

    func showApproval(_ request: ApprovalRequest) {
        if activeApproval?.requestId == request.requestId,
           !isListening,
           isVisible,
           case .approval = activeContent {
            approvalLog.debug("approval already visible, skipping duplicate render: req=\(request.requestId, privacy: .public)")
            return
        }
        let isNewRequest = (activeApproval?.requestId != request.requestId)
        activeApproval = request
        if isNewRequest || approvalDeadline == nil {
            approvalTotalSec = TimeInterval(max(5, request.timeoutSec))
            approvalDeadline = Date().addingTimeInterval(approvalTotalSec)
        }
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard !isListening else {
            approvalLog.notice("approval deferred while listening: req=\(request.requestId, privacy: .public) tool=\(request.toolName, privacy: .public)")
            return
        }

        renderedBubbleIDs.removeAll()
        activeContent = .approval(request)
        if isNewRequest || approvalPresentedAt == nil {
            approvalPresentedAt = Date()
        }
        renderApproval(request, animatePopIn: true)
        presentPanel()
        startApprovalCountdownTimer()
        let f = panel.frame
        approvalLog.notice("approval shown: req=\(request.requestId, privacy: .public) tool=\(request.toolName, privacy: .public) control=\(request.isComputerControl, privacy: .public) suppressed=\(self.isSuppressed, privacy: .public) frame=(\(Int(f.origin.x), privacy: .public),\(Int(f.origin.y), privacy: .public),\(Int(f.size.width), privacy: .public)x\(Int(f.size.height), privacy: .public))")
    }

    func resolveApproval(requestId: String) {
        if activeApproval?.requestId == requestId {
            clearApproval()
        }
    }

    func clearApproval() {
        if let prev = activeApproval {
            approvalLog.notice("approval cleared: req=\(prev.requestId, privacy: .public) isListening=\(self.isListening, privacy: .public)")
        }
        activeApproval = nil
        approvalDeadline = nil
        approvalPresentedAt = nil
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil
        if !isListening {
            hidePanel()
        }
    }

    func clearApprovalIfNotPreview() {
        guard let active = activeApproval, !active.requestId.hasPrefix("preview-") else { return }
        clearApproval()
    }

    private func sendApprovalDecision(_ decision: String, requestId: String, source: String) {
        if decision == "allow", let shownAt = approvalPresentedAt {
            let elapsed = Date().timeIntervalSince(shownAt)
            if elapsed < allowClickGuardSec {
                approvalLog.notice("approval allow ignored by misclick guard: req=\(requestId, privacy: .public) source=\(source, privacy: .public) elapsedMs=\(Int(elapsed * 1000), privacy: .public)")
                return
            }
        }
        let elapsedMs = approvalPresentedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? -1
        approvalLog.notice("approval decision triggered: req=\(requestId, privacy: .public) decision=\(decision, privacy: .public) source=\(source, privacy: .public) elapsedMs=\(elapsedMs, privacy: .public)")
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil
        activeApproval = nil
        approvalDeadline = nil
        approvalPresentedAt = nil
        hidePanel()
        onApprovalDecision?(requestId, decision)
    }

    private func renderApproval(_ req: ApprovalRequest, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (344.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let innerWidth = cardWidth - padH * 2

        let card = GlassCardView(style: .approval, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        let isControl = req.isComputerControl
        let reqID = req.requestId
        let displayTool = isControl ? req.toolName.replacingOccurrences(of: "control_", with: "") : req.toolName
        let badgeTitle = isControl ? "🛡️ 电脑控制确认 · \(displayTool)" : "🛡️ 高风险审批 · \(req.toolName)"
        let badge = BubbleBadgeView(text: badgeTitle, style: .worried, scale: s)
        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = isControl ? "取消执行" : "交给 IDE"
        closeBtn.onClick = { [weak self] in
            self?.sendApprovalDecision(isControl ? "deny" : "ask", requestId: reqID, source: "close_btn")
        }

        let headerRow = NSStackView(views: [badge, makeSpacer(), closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Summary
        let summaryText = req.summary.isEmpty ? "请确认是否执行以下高风险操作" : req.summary
        let summaryLabel = WrappingLabel(
            text: summaryText,
            font: NSFont.systemFont(ofSize: 12.5 * s, weight: .medium),
            color: BubblePalette.approvalSummary,
            maxWidth: innerWidth
        )
        summaryLabel.translatesAutoresizingMaskIntoConstraints = false

        // Monospace scrollable command box
        let cmdText = req.command.isEmpty ? "(无命令详情)" : req.command
        let cmdFont = NSFont.monospacedSystemFont(ofSize: 11.5 * s, weight: .regular)
        let cmdBoxPadH = (10.0 * s).rounded()
        let cmdBoxPadV = (8.0 * s).rounded()
        let maxCmdHeight = (112.0 * s).rounded()
        let cmdInnerW = max(80, innerWidth - cmdBoxPadH * 2)

        let measuredCmdRect = (cmdText as NSString).boundingRect(
            with: NSSize(width: cmdInnerW, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: cmdFont]
        )
        let cmdHeight = min(maxCmdHeight, max((34.0 * s).rounded(), ceil(measuredCmdRect.height) + cmdBoxPadV * 2 + 4))

        let cmdContainer = NSView()
        cmdContainer.wantsLayer = true
        cmdContainer.layer?.backgroundColor = BubblePalette.codeBg.cgColor
        cmdContainer.layer?.borderColor = BubblePalette.codeBorder.cgColor
        cmdContainer.layer?.borderWidth = 1.0
        cmdContainer.layer?.cornerRadius = (10.0 * s).rounded()
        cmdContainer.translatesAutoresizingMaskIntoConstraints = false

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: cmdInnerW, height: cmdHeight))
        textView.drawsBackground = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = cmdFont
        textView.textColor = BubblePalette.accentGold
        textView.textContainerInset = NSSize(width: cmdBoxPadH - 4, height: cmdBoxPadV)
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.string = cmdText
        scrollView.documentView = textView

        cmdContainer.addSubview(scrollView)
        NSLayoutConstraint.activate([
            cmdContainer.heightAnchor.constraint(equalToConstant: cmdHeight),
            scrollView.leadingAnchor.constraint(equalTo: cmdContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: cmdContainer.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: cmdContainer.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: cmdContainer.bottomAnchor)
        ])

        // Countdown meta row + track
        let remainSec = max(0, (approvalDeadline ?? Date().addingTimeInterval(approvalTotalSec)).timeIntervalSinceNow)
        let cdHintText = isControl ? "超时将自动取消执行" : "超时将自动回退至 IDE 确认"
        let cdHint = makeSingleLineLabel(cdHintText, font: NSFont.systemFont(ofSize: 11.0 * s, weight: .regular), color: BubblePalette.textSub)
        let cdLabel = makeSingleLineLabel("\(Int(ceil(remainSec)))s", font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .semibold), color: BubblePalette.textSub)
        cdLabel.alignment = .right
        approvalCountdownLabel = cdLabel

        let cdRow = NSStackView(views: [cdHint, makeSpacer(), cdLabel])
        cdRow.orientation = .horizontal
        cdRow.alignment = .centerY
        cdRow.translatesAutoresizingMaskIntoConstraints = false

        let cdBar = GradientProgressBar(height: 5.0)
        cdBar.setProgress(CGFloat(remainSec / max(1, approvalTotalSec)), colors: [BubblePalette.accentPink, BubblePalette.amber, BubblePalette.accentLav], animated: false)
        cdBar.translatesAutoresizingMaskIntoConstraints = false
        approvalProgressBar = cdBar

        // Action buttons: Allow / Deny / IDE
        let allowBtn = BubbleActionButton(title: "✓ 允许 Allow", style: .allow, scale: s)
        allowBtn.onClick = { [weak self] in
            self?.sendApprovalDecision("allow", requestId: reqID, source: "allow_btn")
        }

        let denyBtn = BubbleActionButton(title: "✕ 拒绝 Deny", style: .deny, scale: s)
        denyBtn.onClick = { [weak self] in
            self?.sendApprovalDecision("deny", requestId: reqID, source: "deny_btn")
        }

        let btnViews: [NSView]
        if isControl {
            btnViews = [allowBtn, denyBtn]
        } else {
            let ideBtn = BubbleActionButton(title: "交给 IDE", style: .neutral, scale: s)
            ideBtn.onClick = { [weak self] in
                self?.sendApprovalDecision("ask", requestId: reqID, source: "ide_btn")
            }
            btnViews = [allowBtn, denyBtn, ideBtn]
        }

        let btnRow = NSStackView(views: btnViews)
        btnRow.orientation = .horizontal
        btnRow.distribution = .fillEqually
        btnRow.spacing = 7.0
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = NSStackView(views: [headerRow, summaryLabel, cmdContainer, cdRow, cdBar, btnRow])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (8.0 * s).rounded()
        bodyStack.setCustomSpacing(4.0, after: cdRow)
        bodyStack.setCustomSpacing((10.0 * s).rounded(), after: cdBar)
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            cmdContainer.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            cdRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            cdBar.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            btnRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            btnRow.heightAnchor.constraint(equalToConstant: (30.0 * s).rounded())
        ])

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    private func startApprovalCountdownTimer() {
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, let req = self.activeApproval, let deadline = self.approvalDeadline else {
                    self?.approvalCountdownTimer?.invalidate()
                    self?.approvalCountdownTimer = nil
                    return
                }
                let remain = max(0.0, deadline.timeIntervalSinceNow)
                let ratio = CGFloat(remain / max(1.0, self.approvalTotalSec))
                self.approvalCountdownLabel?.stringValue = "\(Int(ceil(remain)))s"
                self.approvalProgressBar?.setProgress(ratio, colors: [BubblePalette.accentPink, BubblePalette.amber, BubblePalette.accentLav], animated: true)
                if remain <= 0 {
                    self.sendApprovalDecision(req.isComputerControl ? "deny" : "ask", requestId: req.requestId, source: "timeout")
                }
            }
        }
    }

    // MARK: - Mode 5: AGY Live Quota Card (1s Live Reset Countdown)

    func showQuota(_ quota: QuotaData, isRefreshing: Bool = false, pinned: Bool = true) {
        guard !isListening, activeApproval == nil else { return }
        let wasShowingQuota = isShowingQuota
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        dismissTimer?.invalidate()
        dismissTimer = nil
        quotaHoverHideTimer?.invalidate()
        quotaHoverHideTimer = nil
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil

        isShowingSystem = false
        isShowingQuota = true
        isQuotaPinned = pinned
        currentQuotaData = quota
        activeContent = .quota(quota, isRefreshing: isRefreshing)

        renderQuota(quota, isRefreshing: isRefreshing, animatePopIn: !wasShowingQuota)
        presentPanel()
        installQuotaOutsideClickMonitors()
        startQuotaCountdownTimer()
        onQuotaStateChanged?(true, pinned)

        if !pinned && !isHoveringQuotaTrigger && !isHoveringBubble {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    func updateQuotaIfShowing(_ quota: QuotaData, isRefreshing: Bool = false) {
        guard isShowingQuota, !isListening, activeApproval == nil else { return }
        currentQuotaData = quota
        activeContent = .quota(quota, isRefreshing: isRefreshing)
        renderQuota(quota, isRefreshing: isRefreshing, animatePopIn: false)
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func hideQuota() {
        guard isShowingQuota else { return }
        hidePanel()
    }

    func setQuotaTriggerHovering(_ hovering: Bool) {
        isHoveringQuotaTrigger = hovering
        if hovering {
            quotaHoverHideTimer?.invalidate()
            quotaHoverHideTimer = nil
        } else {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    func setPetPanelHovering(_ hovering: Bool) {
        if !hovering && isShowingQuota && !isQuotaPinned && !isHoveringBubble && !isHoveringQuotaTrigger {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    private func toggleQuotaPin() {
        guard isShowingQuota else { return }
        isQuotaPinned.toggle()
        quotaPinButton?.setHighlightedState(isQuotaPinned)
        quotaPinButton?.setTitle(isQuotaPinned ? "📌 已固定" : "📌 固定")
        if isQuotaPinned {
            quotaHoverHideTimer?.invalidate()
            quotaHoverHideTimer = nil
        } else {
            scheduleQuotaHoverHideIfNeeded()
        }
        onQuotaStateChanged?(true, isQuotaPinned)
    }

    private func renderQuota(_ quota: QuotaData, isRefreshing: Bool, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (436.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let innerWidth = cardWidth - padH * 2

        let card = GlassCardView(style: .normal, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        // Header
        let summaryText = quota.summary.isEmpty ? "未知" : quota.summary
        let badge = BubbleBadgeView(text: "✦ 实时额度 · \(summaryText)", style: .happy, scale: s)

        let refreshBtn = BubblePillButton(icon: "↻", title: "刷新", scale: s)
        refreshBtn.setSpinning(isRefreshing)
        refreshBtn.onClick = { [weak self, weak refreshBtn] in
            refreshBtn?.setSpinning(true)
            self?.onQuotaRefreshRequested?()
        }
        quotaRefreshButton = refreshBtn

        let pinBtn = BubblePillButton(icon: nil, title: isQuotaPinned ? "📌 已固定" : "📌 固定", scale: s)
        pinBtn.setHighlightedState(isQuotaPinned)
        pinBtn.toolTip = "固定/取消固定额度浮窗"
        pinBtn.onClick = { [weak self] in
            self?.toggleQuotaPin()
        }
        quotaPinButton = pinBtn

        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = "关闭"
        closeBtn.onClick = { [weak self] in
            self?.hidePanel()
        }

        let rightControls = NSStackView(views: [refreshBtn, pinBtn, closeBtn])
        rightControls.orientation = .horizontal
        rightControls.alignment = .centerY
        rightControls.spacing = 6
        rightControls.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSStackView(views: [badge, makeSpacer(), rightControls])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Items stack
        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = (9.0 * s).rounded()
        listStack.translatesAutoresizingMaskIntoConstraints = false

        var bindings: [(item: QuotaItem, label: NSTextField)] = []
        let now = Date()

        if quota.items.isEmpty {
            let emptyLabel = WrappingLabel(
                text: "暂无详细配额条目",
                font: NSFont.systemFont(ofSize: 13.0 * s, weight: .regular),
                color: BubblePalette.textSub,
                maxWidth: innerWidth
            )
            listStack.addArrangedSubview(emptyLabel)
        } else {
            for item in quota.items {
                let pct = max(0, min(100, Int(item.percent.rounded())))
                let nameLabel = makeSingleLineLabel(item.label, font: NSFont.systemFont(ofSize: 12.0 * s, weight: .semibold), color: BubblePalette.textMain)
                nameLabel.lineBreakMode = .byTruncatingTail
                nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let resetStr = Self.formatLiveCountdown(for: item, pct: pct, now: now)
                let resetLabel = makeSingleLineLabel(resetStr, font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .regular), color: BubblePalette.textSub)
                resetLabel.alignment = .right
                resetLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                resetLabel.setContentHuggingPriority(.required, for: .horizontal)
                bindings.append((item: item, label: resetLabel))

                let pctLabel = makeSingleLineLabel("\(pct)%", font: NSFont.monospacedDigitSystemFont(ofSize: 11.5 * s, weight: .bold), color: Self.quotaPercentColor(for: pct))
                pctLabel.alignment = .right
                pctLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                pctLabel.setContentHuggingPriority(.required, for: .horizontal)
                pctLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: (34.0 * s).rounded()).isActive = true

                let metaStack = NSStackView(views: [resetLabel, pctLabel])
                metaStack.orientation = .horizontal
                metaStack.alignment = .centerY
                metaStack.spacing = (8.0 * s).rounded()

                let topRow = NSStackView(views: [nameLabel, makeSpacer(), metaStack])
                topRow.orientation = .horizontal
                topRow.alignment = .centerY
                topRow.spacing = (8.0 * s).rounded()
                topRow.translatesAutoresizingMaskIntoConstraints = false

                let bar = GradientProgressBar(height: max(6.0, (7.0 * s).rounded()))
                bar.setProgress(CGFloat(pct) / 100.0, colors: Self.quotaBarColors(for: pct), animated: false)
                bar.translatesAutoresizingMaskIntoConstraints = false

                let itemStack = NSStackView(views: [topRow, bar])
                itemStack.orientation = .vertical
                itemStack.alignment = .leading
                itemStack.spacing = 4.0
                itemStack.translatesAutoresizingMaskIntoConstraints = false

                listStack.addArrangedSubview(itemStack)
                NSLayoutConstraint.activate([
                    itemStack.widthAnchor.constraint(equalTo: listStack.widthAnchor),
                    topRow.widthAnchor.constraint(equalTo: itemStack.widthAnchor),
                    bar.widthAnchor.constraint(equalTo: itemStack.widthAnchor)
                ])
            }
        }

        quotaCountdownBindings = bindings

        // Footer
        let updatedLabel = quota.updatedAt.isEmpty
            ? "刚刚"
            : quota.updatedAt.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "")
        let footLeft = makeSingleLineLabel("AGY Usage", font: NSFont.systemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footRight = makeSingleLineLabel("更新：\(updatedLabel)", font: NSFont.monospacedDigitSystemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footerRow = NSStackView(views: [footLeft, makeSpacer(), footRight])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = NSStackView(views: [headerRow, listStack, footerRow])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (9.0 * s).rounded()
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            listStack.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor)
        ])

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    private func startQuotaCountdownTimer() {
        quotaCountdownTimer?.invalidate()
        quotaCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isShowingQuota, !self.quotaCountdownBindings.isEmpty else {
                    self?.quotaCountdownTimer?.invalidate()
                    self?.quotaCountdownTimer = nil
                    return
                }
                let now = Date()
                for binding in self.quotaCountdownBindings {
                    let pct = max(0, min(100, Int(binding.item.percent.rounded())))
                    let nextStr = Self.formatLiveCountdown(for: binding.item, pct: pct, now: now)
                    if binding.label.stringValue != nextStr {
                        binding.label.stringValue = nextStr
                    }
                }
            }
        }
    }

    private static func quotaBarColors(for pct: Int) -> [NSColor] {
        if pct >= 55 {
            return [BubblePalette.emeraldLight, BubblePalette.emerald]
        } else if pct >= 25 {
            return [BubblePalette.amber, BubblePalette.yellowBright]
        } else {
            return [BubblePalette.rose, BubblePalette.redBright]
        }
    }

    private static func quotaPercentColor(for pct: Int) -> NSColor {
        if pct >= 55 {
            return BubblePalette.emeraldLight
        } else if pct >= 25 {
            return BubblePalette.accentGold
        } else {
            return BubblePalette.roseLight
        }
    }

    private static func parseResetDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let d = isoFormatterWithFractional.date(from: raw) { return d }
        if let d = isoFormatterBasic.date(from: raw) { return d }
        return nil
    }

    private static func formatLiveCountdown(for item: QuotaItem, pct: Int, now: Date) -> String {
        if let target = parseResetDate(item.resetTimestamp) {
            let diffSec = Int(ceil(target.timeIntervalSince(now)))
            let remText: String
            if diffSec <= 0 {
                remText = "即将重置"
            } else if diffSec < 60 {
                remText = "\(diffSec)秒后重置"
            } else if diffSec < 3600 {
                let mins = diffSec / 60
                let secs = diffSec % 60
                remText = String(format: "%d分%02d秒后重置", mins, secs)
            } else if diffSec < 86400 {
                let hours = diffSec / 3600
                let mins = (diffSec % 3600) / 60
                if mins > 0 {
                    remText = "\(hours)小时\(mins)分后重置"
                } else {
                    remText = "\(hours)小时后重置"
                }
            } else {
                let days = diffSec / 86400
                let hours = (diffSec % 86400) / 3600
                remText = hours > 0 ? "\(days)天\(hours)小时后重置" : "\(days)天后重置"
            }
            if let resetAt = item.resetAt, !resetAt.isEmpty {
                return "\(remText) (\(resetAt))"
            }
            return remText
        }

        if let fallbackIn = item.resetIn, !fallbackIn.isEmpty {
            if fallbackIn == "满额未消耗" { return "满额未消耗" }
            if let resetAt = item.resetAt, !resetAt.isEmpty {
                return "\(fallbackIn)重置 (\(resetAt))"
            }
            return "\(fallbackIn)重置"
        }
        if let resetAt = item.resetAt, !resetAt.isEmpty {
            return "重置 \(resetAt)"
        }
        return pct >= 100 ? "满额未消耗" : ""
    }

    // MARK: - Mode 6: Live System Health Monitor Card

    func showSystemMonitor(_ metrics: SystemMetrics, isRefreshing: Bool = false) {
        guard !isListening, activeApproval == nil else { return }
        let wasShowingSystem = isShowingSystem
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        isShowingSystem = true
        activeContent = .systemMonitor(metrics, isRefreshing: isRefreshing)
        renderSystemMonitor(metrics, isRefreshing: isRefreshing, animatePopIn: !wasShowingSystem)
        presentPanel()
        installQuotaOutsideClickMonitors()
    }

    func updateSystemMonitorIfShowing(_ metrics: SystemMetrics, isRefreshing: Bool = false) {
        guard isShowingSystem, !isListening, activeApproval == nil else { return }
        activeContent = .systemMonitor(metrics, isRefreshing: isRefreshing)
        renderSystemMonitor(metrics, isRefreshing: isRefreshing, animatePopIn: false)
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    private func renderSystemMonitor(_ m: SystemMetrics, isRefreshing: Bool, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (344.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let innerWidth = cardWidth - padH * 2

        let card = GlassCardView(style: .normal, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        let sceneNames: [String: String] = [
            "coding_focus": "专注写代码",
            "coding": "写代码",
            "music": "听音乐",
            "video_chill": "看视频放松",
            "video": "看视频",
            "meeting": "开会静音",
            "browser": "浏览网页",
            "chat": "沟通聊天",
            "idle": "桌面空闲"
        ]
        let sceneText = sceneNames[m.activeScene] ?? "日常使用"

        // Header
        let badge = BubbleBadgeView(text: "💻 电脑实时状态 · \(sceneText)", style: .happy, scale: s)
        let refreshBtn = BubblePillButton(icon: "↻", title: "刷新", scale: s)
        refreshBtn.setSpinning(isRefreshing)
        refreshBtn.onClick = { [weak self, weak refreshBtn] in
            refreshBtn?.setSpinning(true)
            self?.onSystemRefreshRequested?()
            self?.onSystemMonitorRefreshRequested?()
        }
        systemRefreshButton = refreshBtn

        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = "关闭"
        closeBtn.onClick = { [weak self] in
            self?.onSystemMonitorCloseRequested?()
            self?.hidePanel()
        }

        let rightControls = NSStackView(views: [refreshBtn, closeBtn])
        rightControls.orientation = .horizontal
        rightControls.alignment = .centerY
        rightControls.spacing = 6

        let headerRow = NSStackView(views: [badge, makeSpacer(), rightControls])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Status chips
        var chipViews: [NSView] = []
        let thermalWarn = (m.thermalState == "serious" || m.thermalState == "critical")
        let thermalText = m.thermalLabel.isEmpty ? "正常" : m.thermalLabel
        chipViews.append(BubbleChipView(text: "🌡️ \(thermalText)", style: thermalWarn ? .warn : .normal, scale: s))

        if m.hasBattery {
            let bat = max(0, min(100, m.batteryPercent))
            let batWarn = !m.isPluggedIn && bat <= 20
            let batIcon = m.isCharging ? "⚡" : (batWarn ? "🪫" : "🔋")
            let batStyle: BubbleChipView.Style = batWarn ? .warn : (m.isCharging ? .good : .normal)
            chipViews.append(BubbleChipView(text: "\(batIcon) \(bat)%\(m.isCharging ? " 充电中" : "")", style: batStyle, scale: s))
        }

        let netText = !m.isOnline ? "📡 离线" : (m.networkType == "wired" ? "🔌 有线在线" : "📶 Wi-Fi 在线")
        chipViews.append(BubbleChipView(text: netText, style: m.isOnline ? .good : .warn, scale: s))

        if m.inMeeting {
            chipViews.append(BubbleChipView(text: "🤫 开会静音中", style: .meeting, scale: s))
        } else if m.headphonesConnected {
            let outName = m.audioOutputName.isEmpty ? "蓝牙耳机" : m.audioOutputName
            chipViews.append(BubbleChipView(text: "🎧 \(outName)", style: .good, scale: s))
        } else if m.audioPlaying {
            chipViews.append(BubbleChipView(text: "🎵 音频播放中", style: .normal, scale: s))
        }

        let chipsWrap = ChipWrapView(chips: chipViews, maxWidth: innerWidth, hSpacing: 5, vSpacing: 5)
        chipsWrap.translatesAutoresizingMaskIntoConstraints = false

        // CPU & Memory metrics
        let cpu = max(0, min(100, m.cpuPercent))
        let mem = max(0, min(100, m.memoryPercent))
        let cpuColors: [NSColor] = cpu >= 80
            ? [BubblePalette.rose, BubblePalette.redBright]
            : (cpu >= 55 ? [BubblePalette.amber, BubblePalette.yellowBright] : [BubblePalette.accentLav, BubblePalette.accentPink])
        let memColors: [NSColor] = mem >= 85
            ? [BubblePalette.rose, BubblePalette.redBright]
            : (mem >= 70 ? [BubblePalette.amber, BubblePalette.yellowBright] : [BubblePalette.skyBlue, BubblePalette.accentLav])

        let cpuRow = makeMetricBarBlock(title: "CPU 负载", extraMeta: nil, percent: cpu, colors: cpuColors, scale: s)
        let swapText = m.swapUsedMB >= 256 ? String(format: "Swap %.1fG", Double(m.swapUsedMB) / 1024.0) : nil
        let memRow = makeMetricBarBlock(title: "内存压力", extraMeta: swapText, percent: mem, colors: memColors, scale: s)

        // Divider + Top 3 processes
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.16).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1.0).isActive = true

        let procTitle = makeSingleLineLabel("🔥 资源占用 Top 3 进程", font: NSFont.systemFont(ofSize: 11.0 * s, weight: .semibold), color: BubblePalette.textSub)
        let procList = NSStackView()
        procList.orientation = .vertical
        procList.alignment = .leading
        procList.spacing = 4.0
        procList.translatesAutoresizingMaskIntoConstraints = false

        if m.topProcesses.isEmpty {
            let emptyRow = makeProcessRow(name: "正在采样 Top 进程…", metricsText: nil, scale: s)
            procList.addArrangedSubview(emptyRow)
            emptyRow.widthAnchor.constraint(equalTo: procList.widthAnchor).isActive = true
        } else {
            for proc in m.topProcesses.prefix(3) {
                let metricStr = String(format: "CPU %.1f%%   MEM %.1f%%", proc.cpuPercent, proc.memPercent)
                let row = makeProcessRow(name: proc.name, metricsText: metricStr, scale: s)
                procList.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: procList.widthAnchor).isActive = true
            }
        }

        // Footer
        let updatedText = m.updatedAt.isEmpty ? "刚刚" : m.updatedAt
        let footLeft = makeSingleLineLabel("连续专注 \(max(0, m.activeMinutes))m · \(max(1, m.displayCount)) 屏", font: NSFont.monospacedDigitSystemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footRight = makeSingleLineLabel("更新：\(updatedText)", font: NSFont.monospacedDigitSystemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footerRow = NSStackView(views: [footLeft, makeSpacer(), footRight])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = NSStackView(views: [headerRow, chipsWrap, cpuRow, memRow, divider, procTitle, procList, footerRow])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (8.0 * s).rounded()
        bodyStack.setCustomSpacing(5.0, after: procTitle)
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            chipsWrap.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            cpuRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            memRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            procList.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor)
        ])

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    private func makeMetricBarBlock(title: String, extraMeta: String?, percent: Int, colors: [NSColor], scale s: CGFloat) -> NSStackView {
        let titleLabel = makeSingleLineLabel(title, font: NSFont.systemFont(ofSize: 12.0 * s, weight: .semibold), color: BubblePalette.textMain)
        let pctLabel = makeSingleLineLabel("\(percent)%", font: NSFont.monospacedDigitSystemFont(ofSize: 11.5 * s, weight: .bold), color: BubblePalette.accentGold)
        pctLabel.alignment = .right

        var rightViews: [NSView] = []
        if let extra = extraMeta, !extra.isEmpty {
            let extraLabel = makeSingleLineLabel(extra, font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .regular), color: BubblePalette.textSub)
            rightViews.append(extraLabel)
        }
        rightViews.append(pctLabel)

        let metaStack = NSStackView(views: rightViews)
        metaStack.orientation = .horizontal
        metaStack.alignment = .centerY
        metaStack.spacing = 8

        let topRow = NSStackView(views: [titleLabel, makeSpacer(), metaStack])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let bar = GradientProgressBar(height: max(6.0, (7.0 * s).rounded()))
        bar.setProgress(CGFloat(percent) / 100.0, colors: colors, animated: false)
        bar.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [topRow, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return stack
    }

    private func makeProcessRow(name: String, metricsText: String?, scale s: CGFloat) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = BubblePalette.procRowBg.cgColor
        container.layer?.cornerRadius = 8.0
        container.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = makeSingleLineLabel(name, font: NSFont.systemFont(ofSize: 11.5 * s, weight: .semibold), color: BubblePalette.textMain)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var rowViews: [NSView] = [nameLabel, makeSpacer()]
        if let metricsText = metricsText {
            let mLabel = makeSingleLineLabel(metricsText, font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .medium), color: BubblePalette.accentGold)
            mLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            mLabel.setContentHuggingPriority(.required, for: .horizontal)
            rowViews.append(mLabel)
        }

        let row = NSStackView(views: rowViews)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 4.5),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4.5)
        ])
        return container
    }

    private func makeSingleLineLabel(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let tf = NSTextField(labelWithString: text)
        tf.font = font
        tf.textColor = color
        tf.drawsBackground = false
        tf.isBezeled = false
        tf.isEditable = false
        tf.isSelectable = false
        tf.usesSingleLineMode = true
        tf.translatesAutoresizingMaskIntoConstraints = false
        return tf
    }

    private func makeSpacer() -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        spacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return spacer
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

    private func scheduleQuotaHoverHideIfNeeded() {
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

    private func installQuotaOutsideClickMonitors() {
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

    private func removeQuotaOutsideClickMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
    }

    private func clearQuotaState() {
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

    private func stopModeTimers() {
        quotaCountdownTimer?.invalidate()
        quotaCountdownTimer = nil
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil
    }

    private func clearLiveRefs() {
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

    private func presentPanel() {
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

    private func updateDesiredSizeFromLayout() {
        rootView.layoutSubtreeIfNeeded()
        let fit = rootView.fittingSize
        if fit.width > 20, fit.height > 20 {
            desiredSize = NSSize(width: ceil(fit.width), height: ceil(fit.height))
        }
    }

    private func reposition() {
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

private enum BubblePalette {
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

private extension Set where Element == String {
    func hasElement(_ value: String) -> Bool {
        contains(value)
    }
}

// MARK: - Root Container View (Hover Tracking + Tail Overlay)

private final class BubbleRootView: NSView {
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

private final class BubbleTailView: NSView {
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

private final class GlassOverlayView: NSView {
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

private final class GlassCardView: NSView {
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

private final class WrappingLabel: NSTextField {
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

// MARK: - Interactive Native Buttons

private final class BubbleIconButton: NSView {
    var onClick: (() -> Void)?

    private let diameter: CGFloat
    private let label: NSTextField
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(symbol: String, diameter: CGFloat, fontSize: CGFloat) {
        self.diameter = diameter
        self.label = NSTextField(labelWithString: symbol)
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))

        wantsLayer = true
        layer?.cornerRadius = diameter / 2.0
        translatesAutoresizingMaskIntoConstraints = false

        label.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        label.alignment = .center
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -0.5)
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        let activeAlpha: CGFloat = isPressed ? 0.55 : 0.38
        layer?.backgroundColor = isHovered
            ? NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: activeAlpha).cgColor
            : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.09).cgColor
        label.textColor = isHovered
            ? NSColor.white
            : NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.74)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        let loc = convert(event.locationInWindow, from: nil)
        if wasPressed && bounds.contains(loc) {
            onClick?()
        }
    }
}

private final class SpinIconView: NSView {
    private let glyphLayer = CATextLayer()
    private let side: CGFloat

    init(symbol: String, fontSize: CGFloat) {
        self.side = ceil(fontSize + 4)
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        glyphLayer.string = symbol
        glyphLayer.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        glyphLayer.fontSize = fontSize
        glyphLayer.foregroundColor = NSColor(srgbRed: 0.953, green: 0.910, blue: 1.0, alpha: 1.0).cgColor
        glyphLayer.alignmentMode = .center
        glyphLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        glyphLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer?.addSublayer(glyphLayer)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyphLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        glyphLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    func setSpinning(_ spinning: Bool) {
        if spinning {
            guard glyphLayer.animation(forKey: "spin360") == nil else { return }
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = 0.0
            anim.toValue = -Double.pi * 2.0
            anim.duration = 0.8
            anim.repeatCount = .infinity
            glyphLayer.add(anim, forKey: "spin360")
        } else {
            glyphLayer.removeAnimation(forKey: "spin360")
        }
    }
}

private final class BubblePillButton: NSView {
    var onClick: (() -> Void)?

    private let spinIconView: SpinIconView?
    private let titleLabel: NSTextField
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }
    private var isHighlightedState = false { didSet { updateAppearance() } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(icon: String?, title: String, scale s: CGFloat) {
        if let icon = icon {
            self.spinIconView = SpinIconView(symbol: icon, fontSize: 11.0 * s)
        } else {
            self.spinIconView = nil
        }

        let tl = NSTextField(labelWithString: title)
        tl.font = NSFont.systemFont(ofSize: 11.0 * s, weight: .semibold)
        tl.textColor = NSColor(srgbRed: 0.953, green: 0.910, blue: 1.0, alpha: 1.0)
        tl.drawsBackground = false
        tl.isBezeled = false
        tl.isEditable = false
        tl.isSelectable = false
        tl.translatesAutoresizingMaskIntoConstraints = false
        self.titleLabel = tl

        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        var arranged: [NSView] = []
        if let iv = spinIconView { arranged.append(iv) }
        arranged.append(titleLabel)

        let stack = NSStackView(views: arranged)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ text: String) {
        titleLabel.stringValue = text
    }

    func setHighlightedState(_ highlighted: Bool) {
        isHighlightedState = highlighted
    }

    func setSpinning(_ spinning: Bool) {
        spinIconView?.setSpinning(spinning)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }

    private func updateAppearance() {
        let pressBoost: CGFloat = isPressed ? 0.12 : 0.0
        if isHighlightedState {
            layer?.backgroundColor = NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: (isHovered ? 0.38 : 0.28) + pressBoost).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.976, green: 0.659, blue: 0.831, alpha: 0.55).cgColor
        } else {
            layer?.backgroundColor = NSColor(srgbRed: 0.769, green: 0.710, blue: 0.992, alpha: (isHovered ? 0.34 : 0.18) + pressBoost).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.28).cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        let loc = convert(event.locationInWindow, from: nil)
        if wasPressed && bounds.contains(loc) {
            onClick?()
        }
    }
}

private final class GradientFillView: NSView {
    private let gradientLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        gradientLayer.startPoint = CGPoint(x: 0.0, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        layer?.addSublayer(gradientLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setColors(_ colors: [CGColor]) {
        gradientLayer.colors = colors
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }
}

private final class BubbleActionButton: NSView {
    enum Style { case allow, deny, neutral }
    var onClick: (() -> Void)?

    private let style: Style
    private let fillView = GradientFillView()
    private let titleLabel: NSTextField
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    init(title: String, style: Style, scale s: CGFloat) {
        self.style = style
        self.titleLabel = NSTextField(labelWithString: title)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 10.0
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        fillView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(fillView)

        titleLabel.font = NSFont.systemFont(ofSize: 12.0 * s, weight: .semibold)
        titleLabel.textColor = (style == .neutral) ? NSColor(srgbRed: 0.953, green: 0.910, blue: 1.0, alpha: 1.0) : .white
        titleLabel.alignment = .center
        titleLabel.drawsBackground = false
        titleLabel.isBezeled = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            fillView.leadingAnchor.constraint(equalTo: leadingAnchor),
            fillView.trailingAnchor.constraint(equalTo: trailingAnchor),
            fillView.topAnchor.constraint(equalTo: topAnchor),
            fillView.bottomAnchor.constraint(equalTo: bottomAnchor),

            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -6)
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        let boost: CGFloat = isPressed ? 0.18 : (isHovered ? 0.10 : 0.0)
        switch style {
        case .allow:
            let c1 = BubblePalette.emerald.blended(withFraction: boost, of: .white) ?? BubblePalette.emerald
            let c2 = BubblePalette.emeraldDark.blended(withFraction: boost, of: .white) ?? BubblePalette.emeraldDark
            fillView.setColors([c1.cgColor, c2.cgColor])
            layer?.borderWidth = 0
        case .deny:
            let c1 = BubblePalette.rose.blended(withFraction: boost, of: .white) ?? BubblePalette.rose
            let c2 = BubblePalette.crimson.blended(withFraction: boost, of: .white) ?? BubblePalette.crimson
            fillView.setColors([c1.cgColor, c2.cgColor])
            layer?.borderWidth = 0
        case .neutral:
            let alpha: CGFloat = isPressed ? 0.36 : (isHovered ? 0.28 : 0.16)
            let c = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: alpha)
            fillView.setColors([c.cgColor, c.cgColor])
            layer?.borderWidth = 1.0
            layer?.borderColor = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.30).cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        let loc = convert(event.locationInWindow, from: nil)
        if wasPressed && bounds.contains(loc) {
            onClick?()
        }
    }
}

// MARK: - Badge, Status Chip & Flow Wrap View

private final class BubbleBadgeView: NSView {
    enum Style { case happy, worried, dispatch }

    init(text: String, style: Style, scale s: CGFloat, pulsingDotColor: NSColor? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        let textColor: NSColor
        switch style {
        case .happy:
            layer?.backgroundColor = NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: 0.22).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.976, green: 0.659, blue: 0.831, alpha: 0.42).cgColor
            textColor = NSColor(srgbRed: 0.988, green: 0.906, blue: 0.953, alpha: 1.0)
        case .worried:
            layer?.backgroundColor = NSColor(srgbRed: 0.984, green: 0.749, blue: 0.141, alpha: 0.22).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.992, green: 0.878, blue: 0.278, alpha: 0.42).cgColor
            textColor = NSColor(srgbRed: 0.996, green: 0.953, blue: 0.780, alpha: 1.0)
        case .dispatch:
            layer?.backgroundColor = NSColor(srgbRed: 0.925, green: 0.282, blue: 0.600, alpha: 0.34).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.976, green: 0.659, blue: 0.831, alpha: 0.52).cgColor
            textColor = NSColor(srgbRed: 1.0, green: 0.945, blue: 0.949, alpha: 1.0)
        }

        var items: [NSView] = []
        if let dotColor = pulsingDotColor {
            items.append(PulsingDotView(color: dotColor, diameter: max(7, (8.0 * s).rounded())))
        }

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11.0 * s, weight: .semibold)
        label.textColor = textColor
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        items.append(label)

        let stack = NSStackView(views: items)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }
}

private final class PulsingDotView: NSView {
    private let dotLayer = CALayer()
    private let haloLayer = CALayer()
    private let diameter: CGFloat

    init(color: NSColor, diameter: CGFloat) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        haloLayer.backgroundColor = color.withAlphaComponent(0.55).cgColor
        haloLayer.cornerRadius = diameter / 2.0
        haloLayer.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        layer?.addSublayer(haloLayer)

        dotLayer.backgroundColor = color.cgColor
        dotLayer.cornerRadius = diameter / 2.0
        dotLayer.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        layer?.addSublayer(dotLayer)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 1.0
        scaleAnim.toValue = 2.1
        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = 0.75
        fadeAnim.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scaleAnim, fadeAnim]
        group.duration = 1.15
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        haloLayer.add(group, forKey: "pulse")

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class BubbleChipView: NSView {
    enum Style { case normal, warn, good, meeting }

    init(text: String, style: Style, scale s: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        let textColor: NSColor
        switch style {
        case .normal:
            layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.09).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.22).cgColor
            textColor = NSColor(srgbRed: 0.953, green: 0.910, blue: 1.0, alpha: 1.0)
        case .warn:
            layer?.backgroundColor = NSColor(srgbRed: 0.976, green: 0.451, blue: 0.086, alpha: 0.24).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.984, green: 0.573, blue: 0.235, alpha: 0.50).cgColor
            textColor = NSColor(srgbRed: 1.0, green: 0.929, blue: 0.835, alpha: 1.0)
        case .good:
            layer?.backgroundColor = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 0.22).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 0.45).cgColor
            textColor = NSColor(srgbRed: 0.820, green: 0.980, blue: 0.898, alpha: 1.0)
        case .meeting:
            layer?.backgroundColor = NSColor(srgbRed: 0.388, green: 0.400, blue: 0.945, alpha: 0.26).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.50).cgColor
            textColor = NSColor(srgbRed: 0.878, green: 0.906, blue: 1.0, alpha: 1.0)
        }

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 10.5 * s, weight: .semibold)
        label.textColor = textColor
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }
}

private final class ChipWrapView: NSView {
    private let chips: [NSView]
    private let maxWidth: CGFloat
    private let hSpacing: CGFloat
    private let vSpacing: CGFloat
    private var computedHeight: CGFloat = 20

    override var isFlipped: Bool { true }

    init(chips: [NSView], maxWidth: CGFloat, hSpacing: CGFloat, vSpacing: CGFloat) {
        self.chips = chips
        self.maxWidth = max(80, maxWidth)
        self.hSpacing = hSpacing
        self.vSpacing = vSpacing
        super.init(frame: .zero)
        for chip in chips {
            chip.translatesAutoresizingMaskIntoConstraints = true
            addSubview(chip)
        }
        positionChips()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func positionChips() {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for chip in chips {
            chip.layoutSubtreeIfNeeded()
            let size = chip.fittingSize
            let w = min(maxWidth, ceil(size.width))
            let h = ceil(size.height)
            if x > 0 && x + w > maxWidth {
                x = 0
                y += rowHeight + vSpacing
                rowHeight = 0
            }
            chip.frame = NSRect(x: x, y: y, width: w, height: h)
            x += w + hSpacing
            rowHeight = max(rowHeight, h)
        }
        computedHeight = max(1, y + rowHeight)
    }

    override func layout() {
        super.layout()
        positionChips()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: maxWidth, height: computedHeight)
    }
}

// MARK: - Animated Gradient Progress Bar

private final class GradientProgressBar: NSView {
    private let barHeight: CGFloat
    private let fillLayer = CAGradientLayer()
    private var progress: CGFloat = 0

    init(height: CGFloat) {
        self.barHeight = height
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.12).cgColor
        layer?.cornerRadius = height / 2.0
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        fillLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        fillLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        fillLayer.cornerRadius = height / 2.0
        layer?.addSublayer(fillLayer)

        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setProgress(_ value: CGFloat, colors: [NSColor], animated: Bool) {
        progress = max(0.0, min(1.0, value))
        fillLayer.colors = colors.map(\.cgColor)
        updateFillFrame(animated: animated)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
        fillLayer.cornerRadius = bounds.height / 2.0
        updateFillFrame(animated: false)
    }

    private func updateFillFrame(animated: Bool) {
        let targetW = bounds.width * progress
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.22)
        }
        fillLayer.frame = CGRect(x: 0, y: 0, width: targetW, height: bounds.height)
        CATransaction.commit()
    }
}

// MARK: - 16-Bar Live Voice Waveform View

private final class ListeningWaveformView: NSView {
    private let barCount = 16
    private let barWidth: CGFloat
    private let barGap: CGFloat
    private var barLayers: [CAGradientLayer] = []
    private var currentLevel: Double = 0.0

    override var isFlipped: Bool { true }

    init(scale s: CGFloat) {
        self.barWidth = max(3.0, (4.0 * s).rounded())
        self.barGap = max(2.5, (3.5 * s).rounded())
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        for _ in 0..<barCount {
            let lyr = CAGradientLayer()
            lyr.colors = [
                BubblePalette.accentGold.cgColor,
                BubblePalette.accentPink.cgColor,
                BubblePalette.accentLav.cgColor
            ]
            lyr.startPoint = CGPoint(x: 0.5, y: 0.0)
            lyr.endPoint = CGPoint(x: 0.5, y: 1.0)
            lyr.cornerRadius = barWidth / 2.0
            layer?.addSublayer(lyr)
            barLayers.append(lyr)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateLevel(_ level: Double) {
        currentLevel = max(0.0, min(1.0, level))
        layoutBars(animated: true)
    }

    override func layout() {
        super.layout()
        layoutBars(animated: false)
    }

    private func layoutBars(animated: Bool) {
        let totalW = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barGap
        let startX = max(0, (bounds.width - totalW) / 2.0)
        let maxH = max(8, bounds.height)
        let now = CACurrentMediaTime() * 12.0

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.065)
        }
        for (idx, lyr) in barLayers.enumerated() {
            let centerWeight = 1.0 - abs(Double(idx) - 7.5) / 8.5
            let harmonic = 0.55 + 0.45 * sin(now + Double(idx) * 0.85)
            let pct = max(0.18, min(1.0, 0.20 + currentLevel * 0.82 * centerWeight * harmonic))
            let h = max(4.0, (maxH * CGFloat(pct)).rounded())
            let x = startX + CGFloat(idx) * (barWidth + barGap)
            let y = (maxH - h) / 2.0
            lyr.frame = CGRect(x: x, y: y, width: barWidth, height: h)
        }
        CATransaction.commit()
    }
}
