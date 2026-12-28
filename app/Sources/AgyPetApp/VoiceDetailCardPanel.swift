import Foundation
import AppKit
import QuartzCore

// MARK: - L3 Audio-Visual Separation Detail Card Panel (Scheme B)

/// Independent scrollable floating detail card for L2/L3 audio-visual separation (`VoiceDetailCard`).
/// Never displaced by regular bubbles (`maxVisibleBubbles = 2`), adapts to macOS Light/Dark appearance,
/// and provides 4 live-wired toolbar buttons: Copy, Pin, Read Aloud, and inline Follow-Up.
@MainActor
final class VoiceDetailCardPanelController: NSObject, NSTextFieldDelegate {
    let panel: OverlayPanel
    private let cardContainer = NSView()
    private let effectView = NSVisualEffectView()
    private let surfaceFillView = NSView()
    private let headerBar = DraggableHeaderBarView()
    private let headerDivider = NSView()
    private let footerDivider = NSView()

    private let levelBadge = StudioBadgePillView(text: "L3", tone: .primary)
    private let titleLabel = NSTextField(labelWithString: "详细卡片")
    private let pinStatusBadge = StudioBadgePillView(text: "已 Pin 常驻", tone: .amber)
    private let closeButton = StudioPillButton(title: "×", tone: .subtle, fontSize: 13.0, horizontalPadding: 8, verticalPadding: 2)

    // 4 Real-Wired Toolbar Buttons
    private let copyButton = StudioPillButton(title: "一键复制", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let pinButton = StudioPillButton(title: "Pin 常驻", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let readAllButton = StudioPillButton(title: "朗读全文", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let followUpButton = StudioPillButton(title: "追问", tone: .primary, fontSize: 11.5, horizontalPadding: 10, verticalPadding: 4)

    // Scrollable markdown / code content
    private let scrollView = NSScrollView()
    private let documentStack = NSStackView()

    // Inline follow-up input bar (revealed when clicking 追问)
    private let followUpBar = NSView()
    private let followUpInput = NSTextField()
    private let followUpSendButton = StudioPillButton(title: "发送", tone: .solidPrimary, fontSize: 11.5, horizontalPadding: 12, verticalPadding: 4)

    // Wired callbacks (zero fake buttons)
    var onReadAllRequested: ((VoiceDetailCard) -> Void)?
    var onStopReadingRequested: (() -> Void)?
    var onFollowUpSubmitted: ((VoiceDetailCard, String) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?
    /// Optional provider returning the currently visible `BubblePanel` frame so detail cards offset cleanly without overlapping.
    var avoidOverlapFrameProvider: (() -> NSRect?)?

    private(set) var currentCard: VoiceDetailCard?
    private(set) var isVisible = false
    private(set) var isSuppressed = false
    private(set) var isPinned = false
    private var isReadingAloud = false
    private var isFollowUpExpanded = false
    private var isHovering = false
    private var hasUserDragged = false
    private var petAnchorFrame: NSRect = .zero
    private var characterSelfName: String = "桌面伴侣"

    nonisolated(unsafe) private var autoFadeTimer: Timer?
    nonisolated(unsafe) private var copyFlashTimer: Timer?
    nonisolated(unsafe) private var activeSpaceObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenParamsObserver: NSObjectProtocol?
    let spaceReassertScheduler = SpaceReassertScheduler()
    private var visibilityAnimSeq: UInt64 = 0
    var hasPendingSpaceReassert: Bool { spaceReassertScheduler.hasPendingSettle }

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: 472, height: 320)
        self.panel = OverlayPanel(contentRect: initialRect)
        super.init()
        panel.allowsKeyWindow = false
        panel.level = .floating
        panel.alphaValue = 0.0
        panel.orderOut(nil)

        buildViewHierarchy()
        wireActions()

        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reassertVisibilityForActiveSpace()
            }
        }

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isVisible else { return }
                self.clampFrameToVisibleScreen()
            }
        }
    }

    deinit {
        if let obs = activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let obs = screenParamsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        autoFadeTimer?.invalidate()
        copyFlashTimer?.invalidate()
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        panel.applyAntiScreenshare(enabled)
    }

    func setSuppressed(_ suppressed: Bool) {
        guard isSuppressed != suppressed else { return }
        isSuppressed = suppressed
        if suppressed {
            spaceReassertScheduler.cancel()
            autoFadeTimer?.invalidate()
            autoFadeTimer = nil
            panel.orderOut(nil)
        } else if isVisible {
            let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
            if panel.collectionBehavior != requiredBehavior {
                panel.collectionBehavior = requiredBehavior
            }
            if !hasUserDragged {
                positionNearPet()
            }
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
            scheduleAutoFadeIfNeeded()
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
        if !hasUserDragged {
            positionNearPet()
        }
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    func repositionIfVisible() {
        guard isVisible, !isSuppressed, !hasUserDragged else { return }
        positionNearPet()
    }

    func setCharacterIdentity(selfName: String) {
        let trimmed = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        characterSelfName = trimmed.isEmpty ? "桌面伴侣" : trimmed
        if let card = currentCard {
            updateLevelBadge(for: card)
        }
    }

    func updateAnchor(petFrame: NSRect) {
        petAnchorFrame = petFrame
        if isVisible && !hasUserDragged {
            positionNearPet()
        }
    }

    func setReadingState(_ reading: Bool) {
        isReadingAloud = reading
        readAllButton.setTitle(reading ? "停止朗读" : "朗读全文")
        readAllButton.tone = reading ? .coral : .subtle
    }

    func show(card: VoiceDetailCard, keepPinState: Bool = false) {
        currentCard = card
        if !keepPinState {
            isPinned = false
        }
        isReadingAloud = false
        readAllButton.setTitle("朗读全文")
        readAllButton.tone = .subtle
        syncPinUI()

        updateLevelBadge(for: card)
        let resolvedTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.stringValue = resolvedTitle.isEmpty ? "结构化详情卡" : resolvedTitle

        renderCardBody(card)
        refreshThemeColors()

        let dynamicHeight = computeDynamicPanelHeight()
        if !hasUserDragged {
            positionNearPet(heightOverride: dynamicHeight)
        } else {
            var f = panel.frame
            let topY = f.maxY
            f.size.height = dynamicHeight
            f.origin.y = (topY - dynamicHeight).rounded()
            panel.setFrame(f, display: true)
            clampFrameToVisibleScreen()
        }

        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }

        if isSuppressed {
            isVisible = true
            panel.orderOut(nil)
            return
        }

        if !isVisible {
            isVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.0
                panel.animator().alphaValue = 0.0
            }
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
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
            onVisibilityChanged?(true)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.0
                panel.animator().alphaValue = 1.0
            }
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
        scheduleAutoFadeIfNeeded()
    }

    func hide() {
        spaceReassertScheduler.cancel()
        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        autoFadeTimer?.invalidate()
        autoFadeTimer = nil
        panel.allowsKeyWindow = false
        if isFollowUpExpanded {
            setFollowUpExpanded(false)
        }
        guard isVisible else {
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            return
        }
        isVisible = false
        onVisibilityChanged?(false)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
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

    // MARK: - View Hierarchy

    private func buildViewHierarchy() {
        let hoverContainer = HoverObservingView()
        hoverContainer.onHoverChanged = { [weak self] hovering in
            guard let self = self else { return }
            self.isHovering = hovering
            if hovering {
                self.autoFadeTimer?.invalidate()
                self.autoFadeTimer = nil
            } else {
                self.scheduleAutoFadeIfNeeded()
            }
        }
        hoverContainer.onAppearanceChanged = { [weak self] in
            self?.refreshThemeColors()
        }
        hoverContainer.wantsLayer = true
        hoverContainer.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = hoverContainer

        cardContainer.wantsLayer = true
        cardContainer.layer?.cornerRadius = CompanionStudioTheme.cornerRadius
        cardContainer.layer?.masksToBounds = true
        cardContainer.layer?.borderWidth = 1.0
        cardContainer.translatesAutoresizingMaskIntoConstraints = false

        let shadowHost = NSView()
        shadowHost.wantsLayer = true
        shadowHost.layer?.masksToBounds = false
        shadowHost.translatesAutoresizingMaskIntoConstraints = false
        shadowHost.addSubview(cardContainer)
        hoverContainer.addSubview(shadowHost)
        self.shadowHostView = shadowHost

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(effectView)

        surfaceFillView.wantsLayer = true
        surfaceFillView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(surfaceFillView)

        // Header Bar (draggable)
        headerBar.wantsLayer = true
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.onDragDelta = { [weak self] dx, dy in
            guard let self = self else { return }
            self.hasUserDragged = true
            var f = self.panel.frame
            f.origin.x += dx
            f.origin.y += dy
            self.panel.setFrameOrigin(f.origin)
        }

        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        pinStatusBadge.isHidden = true

        let titleRowSpacer = NSView()
        titleRowSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let titleRow = NSStackView(views: [levelBadge, titleLabel, pinStatusBadge, titleRowSpacer, closeButton])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 7
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        let toolbarRow = NSStackView(views: [copyButton, pinButton, readAllButton, followUpButton])
        toolbarRow.orientation = .horizontal
        toolbarRow.alignment = .centerY
        toolbarRow.spacing = 6
        toolbarRow.translatesAutoresizingMaskIntoConstraints = false

        let headerStack = NSStackView(views: [titleRow, toolbarRow])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 8
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerStack)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false

        // Scrollable Body
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let flippedClip = FlippedDocumentHostView()
        flippedClip.translatesAutoresizingMaskIntoConstraints = false

        documentStack.orientation = .vertical
        documentStack.alignment = .leading
        documentStack.spacing = 10
        documentStack.translatesAutoresizingMaskIntoConstraints = false
        flippedClip.addSubview(documentStack)
        scrollView.documentView = flippedClip

        // Inline Follow-Up Bar
        footerDivider.wantsLayer = true
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        footerDivider.isHidden = true

        followUpBar.wantsLayer = true
        followUpBar.translatesAutoresizingMaskIntoConstraints = false
        followUpBar.isHidden = true

        followUpInput.placeholderString = "基于这张卡片继续追问，回车直接发送…"
        followUpInput.font = NSFont.systemFont(ofSize: 12.5)
        followUpInput.isBezeled = true
        followUpInput.bezelStyle = .roundedBezel
        followUpInput.focusRingType = .default
        followUpInput.delegate = self
        followUpInput.translatesAutoresizingMaskIntoConstraints = false

        let followRow = NSStackView(views: [followUpInput, followUpSendButton])
        followRow.orientation = .horizontal
        followRow.alignment = .centerY
        followRow.spacing = 8
        followRow.translatesAutoresizingMaskIntoConstraints = false
        followUpBar.addSubview(followRow)

        let mainVStack = NSStackView(views: [headerBar, headerDivider, scrollView, footerDivider, followUpBar])
        mainVStack.orientation = .vertical
        mainVStack.alignment = .leading
        mainVStack.spacing = 0
        mainVStack.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(mainVStack)

        NSLayoutConstraint.activate([
            shadowHost.leadingAnchor.constraint(equalTo: hoverContainer.leadingAnchor, constant: 16),
            shadowHost.trailingAnchor.constraint(equalTo: hoverContainer.trailingAnchor, constant: -16),
            shadowHost.topAnchor.constraint(equalTo: hoverContainer.topAnchor, constant: 14),
            shadowHost.bottomAnchor.constraint(equalTo: hoverContainer.bottomAnchor, constant: -18),

            cardContainer.leadingAnchor.constraint(equalTo: shadowHost.leadingAnchor),
            cardContainer.trailingAnchor.constraint(equalTo: shadowHost.trailingAnchor),
            cardContainer.topAnchor.constraint(equalTo: shadowHost.topAnchor),
            cardContainer.bottomAnchor.constraint(equalTo: shadowHost.bottomAnchor),

            effectView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            effectView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),

            surfaceFillView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            surfaceFillView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            surfaceFillView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            surfaceFillView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),

            mainVStack.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            mainVStack.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            mainVStack.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            mainVStack.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),

            headerBar.widthAnchor.constraint(equalTo: mainVStack.widthAnchor),
            headerStack.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 16),
            headerStack.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -14),
            headerStack.topAnchor.constraint(equalTo: headerBar.topAnchor, constant: 12),
            headerStack.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: -11),
            titleRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor),

            headerDivider.widthAnchor.constraint(equalTo: mainVStack.widthAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 0.75),

            scrollView.widthAnchor.constraint(equalTo: mainVStack.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),

            flippedClip.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            documentStack.leadingAnchor.constraint(equalTo: flippedClip.leadingAnchor, constant: 16),
            documentStack.trailingAnchor.constraint(equalTo: flippedClip.trailingAnchor, constant: -16),
            documentStack.topAnchor.constraint(equalTo: flippedClip.topAnchor, constant: 14),
            documentStack.bottomAnchor.constraint(equalTo: flippedClip.bottomAnchor, constant: -16),

            footerDivider.widthAnchor.constraint(equalTo: mainVStack.widthAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 0.75),

            followUpBar.widthAnchor.constraint(equalTo: mainVStack.widthAnchor),
            followRow.leadingAnchor.constraint(equalTo: followUpBar.leadingAnchor, constant: 14),
            followRow.trailingAnchor.constraint(equalTo: followUpBar.trailingAnchor, constant: -14),
            followRow.topAnchor.constraint(equalTo: followUpBar.topAnchor, constant: 10),
            followRow.bottomAnchor.constraint(equalTo: followUpBar.bottomAnchor, constant: -10)
        ])

        refreshThemeColors()
    }

    private weak var shadowHostView: NSView?

    private func refreshThemeColors() {
        guard let host = shadowHostView else { return }
        host.layer?.shadowColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.shadowColor, for: host)
        host.layer?.shadowOpacity = 1.0
        host.layer?.shadowRadius = 20.0
        host.layer?.shadowOffset = CGSize(width: 0, height: -8)

        cardContainer.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.podBorder, for: cardContainer)
        surfaceFillView.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardSurface, for: surfaceFillView)
        headerBar.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.subtleSurface, for: headerBar)
        headerDivider.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: headerDivider)
        footerDivider.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: footerDivider)
        followUpBar.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.subtleSurface, for: followUpBar)
    }

    // MARK: - Actions (100% Real-Wired)

    private func wireActions() {
        closeButton.onClick = { [weak self] in
            self?.hide()
        }

        copyButton.onClick = { [weak self] in
            self?.handleCopyAll()
        }

        pinButton.onClick = { [weak self] in
            guard let self = self else { return }
            self.isPinned.toggle()
            self.syncPinUI()
            if self.isPinned {
                self.autoFadeTimer?.invalidate()
                self.autoFadeTimer = nil
            } else {
                self.scheduleAutoFadeIfNeeded()
            }
        }

        readAllButton.onClick = { [weak self] in
            guard let self = self, let card = self.currentCard else { return }
            if self.isReadingAloud {
                self.setReadingState(false)
                self.onStopReadingRequested?()
            } else {
                self.setReadingState(true)
                self.onReadAllRequested?(card)
            }
        }

        followUpButton.onClick = { [weak self] in
            guard let self = self else { return }
            self.setFollowUpExpanded(!self.isFollowUpExpanded)
        }

        followUpSendButton.onClick = { [weak self] in
            self?.submitFollowUp()
        }
    }

    private func handleCopyAll() {
        guard let card = currentCard else { return }
        let body = card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let copyPayload = body.isEmpty ? card.voiceSummary : body
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(copyPayload, forType: .string)

        copyButton.setTitle("已复制 ✓")
        copyButton.tone = .emerald
        copyFlashTimer?.invalidate()
        copyFlashTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.copyButton.setTitle("一键复制")
                self?.copyButton.tone = .subtle
            }
        }
    }

    private func syncPinUI() {
        pinStatusBadge.isHidden = !isPinned
        pinButton.setTitle(isPinned ? "取消 Pin" : "Pin 常驻")
        pinButton.tone = isPinned ? .amber : .subtle
    }

    private func setFollowUpExpanded(_ expanded: Bool) {
        isFollowUpExpanded = expanded
        footerDivider.isHidden = !expanded
        followUpBar.isHidden = !expanded
        panel.allowsKeyWindow = expanded
        if isVisible {
            let nextH = computeDynamicPanelHeight()
            var f = panel.frame
            if abs(f.height - nextH) >= 1 {
                let topY = f.maxY
                f.size.height = nextH
                f.origin.y = (topY - nextH).rounded()
                panel.setFrame(f, display: true)
                clampFrameToVisibleScreen()
            }
        }
        if expanded {
            autoFadeTimer?.invalidate()
            autoFadeTimer = nil
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(followUpInput)
        } else {
            scheduleAutoFadeIfNeeded()
        }
    }

    private func submitFollowUp() {
        guard let card = currentCard else { return }
        let q = followUpInput.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        followUpInput.stringValue = ""

        // Append subtle inline confirmation bubble in card body
        let bubble = makeFollowUpConfirmationView(question: q)
        documentStack.addArrangedSubview(bubble)
        bubble.widthAnchor.constraint(equalTo: documentStack.widthAnchor).isActive = true
        scrollToBottom()

        onFollowUpSubmitted?(card, q)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            submitFollowUp()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            setFollowUpExpanded(false)
            return true
        }
        return false
    }

    // MARK: - Structured Markdown & Code Block Rendering

    private func updateLevelBadge(for card: VoiceDetailCard) {
        let lvl = card.level.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let tag = lvl.isEmpty ? "L3" : lvl
        levelBadge.setText("\(characterSelfName)笔记 · \(tag)")
    }

    private func renderCardBody(_ card: VoiceDetailCard) {
        for sub in documentStack.arrangedSubviews {
            documentStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let summary = card.voiceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines)

        if !summary.isEmpty && summary != body {
            let leadView = makeSummaryLeadView(summary)
            documentStack.addArrangedSubview(leadView)
            leadView.widthAnchor.constraint(equalTo: documentStack.widthAnchor).isActive = true
        }

        let source = body.isEmpty ? summary : body
        let blocks = Self.parseMarkdownBlocks(source)
        for block in blocks {
            switch block {
            case let .code(language, code):
                let codeBox = makeCodeBlockView(language: language, code: code)
                documentStack.addArrangedSubview(codeBox)
                codeBox.widthAnchor.constraint(equalTo: documentStack.widthAnchor).isActive = true
            case let .prose(text):
                let proseField = makeProseTextView(text)
                documentStack.addArrangedSubview(proseField)
                proseField.widthAnchor.constraint(equalTo: documentStack.widthAnchor).isActive = true
            }
        }

        scrollView.contentView.scroll(to: .zero)
    }

    private enum MarkdownBlock {
        case prose(String)
        case code(language: String, content: String)
    }

    private static func parseMarkdownBlocks(_ markdown: String) -> [MarkdownBlock] {
        let lines = markdown.components(separatedBy: .newlines)
        var blocks: [MarkdownBlock] = []
        var proseLines: [String] = []
        var codeLines: [String] = []
        var inCode = false
        var codeLang = ""

        func flushProse() {
            let joined = proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.prose(joined))
            }
            proseLines.removeAll()
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if !inCode {
                    flushProse()
                    inCode = true
                    codeLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLines.removeAll()
                } else {
                    inCode = false
                    let codeText = codeLines.joined(separator: "\n")
                    if !codeText.isEmpty {
                        blocks.append(.code(language: codeLang, content: codeText))
                    }
                    codeLines.removeAll()
                    codeLang = ""
                }
            } else if inCode {
                codeLines.append(line)
            } else {
                proseLines.append(line)
            }
        }
        if inCode && !codeLines.isEmpty {
            blocks.append(.code(language: codeLang, content: codeLines.joined(separator: "\n")))
        } else {
            flushProse()
        }
        return blocks
    }

    private func makeSummaryLeadView(_ summary: String) -> NSView {
        let box = AdaptiveSurfaceBox(fill: CompanionStudioTheme.primaryTintFill, border: CompanionStudioTheme.primaryTintBorder, radius: 12.0)
        let label = NSTextField(wrappingLabelWithString: "🎙️ 语音摘要：\(summary)")
        label.font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        label.textColor = .labelColor
        label.isSelectable = true
        label.preferredMaxLayoutWidth = 382
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 11),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -11),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8)
        ])
        return box
    }

    private func makeProseTextView(_ prose: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.attributedStringValue = Self.styledProseAttributedString(prose)
        field.isSelectable = true
        field.allowsEditingTextAttributes = false
        field.preferredMaxLayoutWidth = 404
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    private static func styledProseAttributedString(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 4.0
        para.paragraphSpacing = 4.0

        let lines = text.components(separatedBy: .newlines)
        for (idx, rawLine) in lines.enumerated() {
            var line = rawLine
            var baseFont = NSFont.systemFont(ofSize: 12.8, weight: .regular)
            if line.hasPrefix("### ") {
                line = String(line.dropFirst(4))
                baseFont = NSFont.systemFont(ofSize: 13.2, weight: .semibold)
            } else if line.hasPrefix("## ") {
                line = String(line.dropFirst(3))
                baseFont = NSFont.systemFont(ofSize: 13.8, weight: .bold)
            } else if line.hasPrefix("# ") {
                line = String(line.dropFirst(2))
                baseFont = NSFont.systemFont(ofSize: 14.5, weight: .bold)
            }

            let lineAttr = NSMutableAttributedString(
                string: line,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: para
                ]
            )

            // Style inline `code`
            if let codeRx = try? NSRegularExpression(pattern: #"`([^`]+)`"#) {
                let matches = codeRx.matches(in: lineAttr.string, range: NSRange(location: 0, length: lineAttr.length)).reversed()
                for m in matches {
                    let innerRange = m.range(at: 1)
                    let innerText = (lineAttr.string as NSString).substring(with: innerRange)
                    let replacement = NSAttributedString(string: " \(innerText) ", attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 11.8, weight: .medium),
                        .foregroundColor: CompanionStudioTheme.primary,
                        .backgroundColor: CompanionStudioTheme.codeSurface,
                        .paragraphStyle: para
                    ])
                    lineAttr.replaceCharacters(in: m.range, with: replacement)
                }
            }

            // Style **bold**
            if let boldRx = try? NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#) {
                let matches = boldRx.matches(in: lineAttr.string, range: NSRange(location: 0, length: lineAttr.length)).reversed()
                for m in matches {
                    let innerRange = m.range(at: 1)
                    let innerText = (lineAttr.string as NSString).substring(with: innerRange)
                    let replacement = NSAttributedString(string: innerText, attributes: [
                        .font: NSFont.systemFont(ofSize: baseFont.pointSize, weight: .semibold),
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: para
                    ])
                    lineAttr.replaceCharacters(in: m.range, with: replacement)
                }
            }

            result.append(lineAttr)
            if idx < lines.count - 1 {
                result.append(NSAttributedString(string: "\n"))
            }
        }
        return result
    }

    private func makeCodeBlockView(language: String, code: String) -> NSView {
        let box = AdaptiveSurfaceBox(fill: CompanionStudioTheme.codeSurface, border: CompanionStudioTheme.cardBorder, radius: 12.0)

        let langLabel = NSTextField(labelWithString: language.isEmpty ? "CODE" : language.uppercased())
        langLabel.font = NSFont.monospacedSystemFont(ofSize: 10.0, weight: .semibold)
        langLabel.textColor = .secondaryLabelColor
        langLabel.translatesAutoresizingMaskIntoConstraints = false

        let copyCodeBtn = StudioPillButton(title: "复制代码", tone: .subtle, fontSize: 10.5, horizontalPadding: 8, verticalPadding: 2)
        copyCodeBtn.onClick = { [weak copyCodeBtn] in
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(code, forType: .string)
            copyCodeBtn?.setTitle("已复制 ✓")
            copyCodeBtn?.tone = .emerald
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                copyCodeBtn?.setTitle("复制代码")
                copyCodeBtn?.tone = .subtle
            }
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let topBar = NSStackView(views: [langLabel, spacer, copyCodeBtn])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.translatesAutoresizingMaskIntoConstraints = false

        let codeLabel = NSTextField(wrappingLabelWithString: "")
        codeLabel.attributedStringValue = Self.highlightedCodeAttributedString(code)
        codeLabel.isSelectable = true
        codeLabel.preferredMaxLayoutWidth = 382
        codeLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [topBar, codeLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        box.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
            topBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            codeLabel.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return box
    }

    private static func highlightedCodeAttributedString(_ code: String) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3.5
        let baseFont = NSFont.monospacedSystemFont(ofSize: 12.0, weight: .regular)
        let attr = NSMutableAttributedString(string: code, attributes: [
            .font: baseFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para
        ])
        let fullRange = NSRange(location: 0, length: attr.length)

        // Numbers
        if let numRx = try? NSRegularExpression(pattern: #"\b\d+(?:\.\d+)?\b"#) {
            for m in numRx.matches(in: code, range: fullRange) {
                attr.addAttribute(.foregroundColor, value: CompanionStudioTheme.amber, range: m.range)
            }
        }
        // Keywords / CLI tools
        let kwPattern = #"\b(?:func|let|var|struct|class|enum|return|if|else|for|while|guard|async|await|import|def|const|export|from|SELECT|FROM|WHERE|kubectl|redis-cli|docker|git|curl|grep|awk|sed|go|swift|python3)\b"#
        if let kwRx = try? NSRegularExpression(pattern: kwPattern) {
            for m in kwRx.matches(in: code, range: fullRange) {
                attr.addAttributes([
                    .foregroundColor: CompanionStudioTheme.primary,
                    .font: NSFont.monospacedSystemFont(ofSize: 12.0, weight: .semibold)
                ], range: m.range)
            }
        }
        // Quoted strings
        if let strRx = try? NSRegularExpression(pattern: #""[^"\\]*(?:\\.[^"\\]*)*"|'[^'\\]*(?:\\.[^'\\]*)*'"#) {
            for m in strRx.matches(in: code, range: fullRange) {
                attr.addAttribute(.foregroundColor, value: CompanionStudioTheme.emerald, range: m.range)
            }
        }
        // Comments (# ... or // ...)
        if let cmRx = try? NSRegularExpression(pattern: #"(?:^|\s)(?:#|//).*$"#, options: .anchorsMatchLines) {
            for m in cmRx.matches(in: code, range: fullRange) {
                attr.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: m.range)
            }
        }
        return attr
    }

    private func makeFollowUpConfirmationView(question: String) -> NSView {
        let box = AdaptiveSurfaceBox(fill: CompanionStudioTheme.primaryTintFill, border: CompanionStudioTheme.primaryTintBorder, radius: 12.0)
        let title = NSTextField(wrappingLabelWithString: "追问已发送：\(question)")
        title.font = NSFont.systemFont(ofSize: 12.0, weight: .semibold)
        title.textColor = CompanionStudioTheme.primary
        title.preferredMaxLayoutWidth = 382
        title.translatesAutoresizingMaskIntoConstraints = false

        let hint = NSTextField(labelWithString: "正在等待 \(characterSelfName) 回复…")
        hint.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        hint.textColor = .secondaryLabelColor
        hint.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [title, hint])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 11),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -11),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8)
        ])
        return box
    }

    private func scrollToBottom() {
        guard let doc = scrollView.documentView else { return }
        doc.layoutSubtreeIfNeeded()
        let y = max(0, doc.bounds.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
    }

    // MARK: - Dynamic Height, Positioning & Screen Safety

    private func computeDynamicPanelHeight() -> CGFloat {
        panel.contentView?.layoutSubtreeIfNeeded()
        headerBar.layoutSubtreeIfNeeded()
        documentStack.layoutSubtreeIfNeeded()
        let headerH = max(72.0, ceil(headerBar.fittingSize.height))
        let docH = max(44.0, ceil(documentStack.fittingSize.height)) + 30.0 // top 14 + bottom 16 padding
        let followH: CGFloat = isFollowUpExpanded ? max(44.0, ceil(followUpBar.fittingSize.height)) + 1.0 : 0.0
        let outerShadowPadding: CGFloat = 32.0 // top 14 + bottom 18
        let total = headerH + 1.0 + docH + followH + outerShadowPadding
        return min(460.0, max(220.0, total.rounded(.up)))
    }

    private func clampFrameToVisibleScreen() {
        var frame = panel.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 18
        frame.size.width = min(frame.width, max(280, vf.width - margin * 2))
        frame.size.height = min(frame.height, max(220, vf.height - margin * 2))
        frame.origin.x = max(vf.minX + margin, min(frame.origin.x, vf.maxX - frame.width - margin)).rounded()
        frame.origin.y = max(vf.minY + margin, min(frame.origin.y, vf.maxY - frame.height - margin)).rounded()
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
    }

    private func positionNearPet(heightOverride: CGFloat? = nil) {
        let width: CGFloat = 472
        let height: CGFloat = heightOverride ?? computeDynamicPanelHeight()
        let center = petAnchorFrame.width > 0
            ? NSPoint(x: petAnchorFrame.midX, y: petAnchorFrame.midY)
            : NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 18

        func clampedRect(x: CGFloat, y: CGFloat) -> NSRect {
            let cx = max(vf.minX + margin, min(x, vf.maxX - width - margin))
            let cy = max(vf.minY + margin, min(y, vf.maxY - height - margin))
            return NSRect(x: cx.rounded(), y: cy.rounded(), width: width, height: height)
        }

        let preferLeft = petAnchorFrame.width > 0 ? (petAnchorFrame.midX >= vf.midX) : true
        let primaryRect: NSRect
        if petAnchorFrame.width > 0 {
            let ox = preferLeft ? (petAnchorFrame.minX - width - 16) : (petAnchorFrame.maxX + 16)
            let oy = petAnchorFrame.midY - height * 0.42
            primaryRect = clampedRect(x: ox, y: oy)
        } else {
            primaryRect = clampedRect(x: vf.maxX - width - margin, y: vf.minY + 84)
        }

        var chosen = primaryRect
        if let bubbleFrame = avoidOverlapFrameProvider?(), !bubbleFrame.isEmpty {
            let paddedBubble = bubbleFrame.insetBy(dx: -10, dy: -10)
            if chosen.intersects(paddedBubble) {
                var candidates: [NSRect] = []
                if petAnchorFrame.width > 0 {
                    // 1. Opposite horizontal side of pet
                    let altX = preferLeft ? (petAnchorFrame.maxX + 16) : (petAnchorFrame.minX - width - 16)
                    candidates.append(clampedRect(x: altX, y: petAnchorFrame.midY - height * 0.42))
                    // 2. Left or right of the visible bubble itself
                    candidates.append(clampedRect(x: bubbleFrame.minX - width - 14, y: primaryRect.origin.y))
                    candidates.append(clampedRect(x: bubbleFrame.maxX + 14, y: primaryRect.origin.y))
                    // 3. Above or below the visible bubble on the preferred side
                    candidates.append(clampedRect(x: primaryRect.origin.x, y: bubbleFrame.maxY + 14))
                    candidates.append(clampedRect(x: primaryRect.origin.x, y: bubbleFrame.minY - height - 14))
                } else {
                    candidates.append(clampedRect(x: bubbleFrame.minX - width - 14, y: primaryRect.origin.y))
                    candidates.append(clampedRect(x: bubbleFrame.maxX + 14, y: primaryRect.origin.y))
                    candidates.append(clampedRect(x: primaryRect.origin.x, y: bubbleFrame.maxY + 14))
                    candidates.append(clampedRect(x: primaryRect.origin.x, y: bubbleFrame.minY - height - 14))
                }

                let overlapPenalty: (NSRect) -> CGFloat = { rect in
                    let bInt = rect.intersection(paddedBubble)
                    let bArea = bInt.isNull ? 0 : (bInt.width * bInt.height)
                    let pInt = self.petAnchorFrame.width > 0 ? rect.intersection(self.petAnchorFrame.insetBy(dx: -6, dy: -6)) : .null
                    let pArea = pInt.isNull ? 0 : (pInt.width * pInt.height)
                    return bArea * 2.0 + pArea
                }

                var bestRect = chosen
                var bestScore = overlapPenalty(chosen)
                for cand in candidates {
                    let score = overlapPenalty(cand)
                    if score < bestScore {
                        bestScore = score
                        bestRect = cand
                        if bestScore <= 0.1 {
                            break
                        }
                    }
                }
                chosen = bestRect
            }
        }

        panel.setFrame(chosen, display: true)
    }

    private func scheduleAutoFadeIfNeeded() {
        autoFadeTimer?.invalidate()
        autoFadeTimer = nil
        guard isVisible, !isPinned, !isHovering, !isFollowUpExpanded else { return }
        autoFadeTimer = Timer.scheduledTimer(withTimeInterval: 45.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isPinned, !self.isHovering, !self.isFollowUpExpanded else { return }
                self.hide()
            }
        }
    }
}

// MARK: - Shared Adaptive Helpers for Detail Card & Transcript Drawer

@MainActor
final class StudioBadgePillView: NSView {
    enum Tone { case primary, emerald, amber, coral, subtle }

    private let label = NSTextField(labelWithString: "")
    private var tone: Tone

    init(text: String, tone: Tone, fontSize: CGFloat = 11.0) {
        self.tone = tone
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = text
        label.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2.5),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2.5)
        ])
        refreshColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setText(_ text: String) {
        label.stringValue = text
        invalidateIntrinsicContentSize()
    }

    func setTone(_ newTone: Tone) {
        tone = newTone
        refreshColors()
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        let bg: NSColor
        let border: NSColor
        let fg: NSColor
        switch tone {
        case .primary:
            bg = CompanionStudioTheme.primaryTintFill
            border = CompanionStudioTheme.primaryTintBorder
            fg = CompanionStudioTheme.primary
        case .emerald:
            bg = CompanionStudioTheme.emeraldTintFill
            border = CompanionStudioTheme.emeraldTintBorder
            fg = CompanionStudioTheme.emerald
        case .amber:
            bg = CompanionStudioTheme.amberTintFill
            border = CompanionStudioTheme.amberTintBorder
            fg = CompanionStudioTheme.amber
        case .coral:
            bg = CompanionStudioTheme.coralTintFill
            border = CompanionStudioTheme.coralTintBorder
            fg = CompanionStudioTheme.coral
        case .subtle:
            bg = CompanionStudioTheme.subtleSurface
            border = CompanionStudioTheme.cardBorder
            fg = .secondaryLabelColor
        }
        layer?.backgroundColor = CompanionStudioTheme.cgColor(bg, for: self)
        layer?.borderColor = CompanionStudioTheme.cgColor(border, for: self)
        label.textColor = fg
    }
}

@MainActor
final class AdaptiveSurfaceBox: NSView {
    private let fillColor: NSColor
    private let borderColor: NSColor

    override var isFlipped: Bool { true }

    init(fill: NSColor, border: NSColor, radius: CGFloat) {
        self.fillColor = fill
        self.borderColor = border
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false
        refreshColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        layer?.backgroundColor = CompanionStudioTheme.cgColor(fillColor, for: self)
        layer?.borderColor = CompanionStudioTheme.cgColor(borderColor, for: self)
    }
}

final class FlippedDocumentHostView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class DraggableHeaderBarView: NSView {
    var onDragDelta: ((CGFloat, CGFloat) -> Void)?
    private var lastDragScreenPoint: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        lastDragScreenPoint = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard let prev = lastDragScreenPoint else { return }
        let cur = NSEvent.mouseLocation
        lastDragScreenPoint = cur
        onDragDelta?(cur.x - prev.x, cur.y - prev.y)
    }

    override func mouseUp(with event: NSEvent) {
        lastDragScreenPoint = nil
    }
}

@MainActor
final class HoverObservingView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onAppearanceChanged: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }
}
