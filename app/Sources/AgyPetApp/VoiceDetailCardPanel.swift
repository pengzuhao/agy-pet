import Foundation
import AppKit
import QuartzCore
import UniformTypeIdentifiers

// MARK: - L3 Audio-Visual Separation Detail Card Panel (Scheme B)

/// Independent scrollable floating detail card for L2/L3 audio-visual separation (`VoiceDetailCard`).
/// Never displaced by regular bubbles (`maxVisibleBubbles = 2`), adapts to macOS Light/Dark appearance,
/// and provides 4 live-wired toolbar buttons: Copy, Pin, Read Aloud, and inline Follow-Up.
@MainActor
final class VoiceDetailCardPanelController: NSObject, NSTextFieldDelegate, NSWindowDelegate {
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
    private let maximizeButton = StudioPillButton(title: "⤢ 全屏", tone: .subtle, fontSize: 11.5, horizontalPadding: 8, verticalPadding: 3)
    private let closeButton = StudioPillButton(title: "×", tone: .subtle, fontSize: 13.0, horizontalPadding: 8, verticalPadding: 2)
    private let resizeGrip = CardResizeGripView()

    // 5 Real-Wired Toolbar Buttons (Markdown mode) + Worksheet Controls (Annotated Image mode)
    private let copyButton = StudioPillButton(title: "一键复制", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let toggleAnswersButton = StudioPillButton(title: "隐藏答案", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let inkToggleButton = StudioPillButton(title: "红笔", tone: .coral, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let zoomToggleButton = StudioPillButton(title: "原尺寸 1:1", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let viewModeToggleButton = StudioPillButton(title: "文字解析", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let saveButton = StudioPillButton(title: "保存 ▾", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let pinButton = StudioPillButton(title: "Pin 常驻", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let readAllButton = StudioPillButton(title: "朗读全文", tone: .subtle, fontSize: 11.5, horizontalPadding: 9, verticalPadding: 4)
    private let followUpButton = StudioPillButton(title: "追问", tone: .primary, fontSize: 11.5, horizontalPadding: 10, verticalPadding: 4)

    // Scrollable markdown / code content
    private let scrollView = NSScrollView()
    private let documentStack = NSStackView()

    // Original-image handwritten worksheet overlay canvas
    private let worksheetCanvas = AnnotatedWorksheetCanvasView()
    private let worksheetNoteBar = NSTextField(labelWithString: "拖动答案标签可微调位置 · 悬停查看解题提示")
    private(set) var isShowingAnnotatedImage = false
    private var currentBaseImage: NSImage?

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
    private var hasUserResized = false
    private(set) var isMaximized = false
    private var frameBeforeMaximize: NSRect?
    private var isProgrammaticResize = false
    private var lastReflowWidth: CGFloat = 0
    private var currentPanelWidth: CGFloat = 500
    private var petAnchorFrame: NSRect = .zero
    private var characterSelfName: String = "桌面伴侣"

    nonisolated(unsafe) private var autoFadeTimer: Timer?
    nonisolated(unsafe) private var copyFlashTimer: Timer?
    nonisolated(unsafe) private var saveFlashTimer: Timer?
    nonisolated(unsafe) private var reflowDebounceTimer: Timer?
    nonisolated(unsafe) private var activeSpaceObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenParamsObserver: NSObjectProtocol?
    let spaceReassertScheduler = SpaceReassertScheduler()
    private var visibilityAnimSeq: UInt64 = 0
    var hasPendingSpaceReassert: Bool { spaceReassertScheduler.hasPendingSettle }

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: 472, height: 320)
        self.panel = OverlayPanel(contentRect: initialRect)
        super.init()
        panel.styleMask.insert(.resizable)
        panel.minSize = NSSize(width: 420, height: 240)
        panel.maxSize = NSSize(width: 2400, height: 1800)
        panel.delegate = self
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
        saveFlashTimer?.invalidate()
        reflowDebounceTimer?.invalidate()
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

    func show(card: VoiceDetailCard, keepPinState: Bool = false, baseImage: NSImage? = nil) {
        currentCard = card
        currentBaseImage = baseImage
        if !keepPinState {
            isPinned = false
        }
        isReadingAloud = false
        readAllButton.setTitle("朗读全文")
        readAllButton.tone = .subtle
        syncPinUI()

        updateLevelBadge(for: card)
        let resolvedTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines)

        let canAnnotate = (card.renderMode == "annotated_image") && (baseImage != nil) && !card.annotations.isEmpty
        if canAnnotate, let img = baseImage {
            titleLabel.stringValue = resolvedTitle.isEmpty ? "原图手写批改" : resolvedTitle
            worksheetCanvas.configure(image: img, annotations: card.annotations, ink: .crimson, showAnswers: true)
            let hasGrading = Self.hasGradingAnnotations(card.annotations)
            toggleAnswersButton.setTitle(hasGrading ? "隐藏批改" : "隐藏答案")
            toggleAnswersButton.tone = .subtle
            inkToggleButton.setTitle("红笔")
            inkToggleButton.tone = .coral
            zoomToggleButton.setTitle("原尺寸 1:1")
            worksheetNoteBar.stringValue = Self.worksheetSummaryText(for: card.annotations)
            setAnnotatedModeActive(true, hasMarkdown: !card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if !card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                renderCardBody(card, keepCurrentWidth: true)
            }
            refreshThemeColors()

            if isMaximized {
                if let screen = currentPanelScreen() {
                    applyPanelFrameProgrammatically(screen.visibleFrame.insetBy(dx: 8, dy: 8))
                }
            } else if hasUserResized {
                clampFrameToVisibleScreen()
            } else {
                let screen = currentPanelScreen() ?? NSScreen.main
                let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
                let frame = CaptureGeometry.centeredStageFrame(
                    preferredSize: NSSize(width: 860, height: 660),
                    in: vf,
                    maxRatio: 0.86,
                    margin: 24
                )
                currentPanelWidth = frame.width
                applyPanelFrameProgrammatically(frame)
            }
        } else {
            titleLabel.stringValue = resolvedTitle.isEmpty ? "结构化详情卡" : resolvedTitle
            setAnnotatedModeActive(false, hasMarkdown: true)
            renderCardBody(card, keepCurrentWidth: isMaximized || hasUserResized)
            refreshThemeColors()

            if isMaximized {
                if let screen = currentPanelScreen() {
                    applyPanelFrameProgrammatically(screen.visibleFrame.insetBy(dx: 8, dy: 8))
                }
            } else if hasUserResized {
                clampFrameToVisibleScreen()
            } else {
                let dynamicHeight = computeDynamicPanelHeight()
                if !hasUserDragged {
                    positionNearPet(heightOverride: dynamicHeight)
                } else {
                    var f = panel.frame
                    let topY = f.maxY
                    f.size.width = currentPanelWidth
                    f.size.height = dynamicHeight
                    f.origin.y = (topY - dynamicHeight).rounded()
                    applyPanelFrameProgrammatically(f)
                    clampFrameToVisibleScreen()
                }
            }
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
        reflowDebounceTimer?.invalidate()
        reflowDebounceTimer = nil
        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        autoFadeTimer?.invalidate()
        autoFadeTimer = nil
        panel.allowsKeyWindow = false
        if isMaximized {
            isMaximized = false
            frameBeforeMaximize = nil
            syncMaximizeUI()
        }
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
            if self.isMaximized {
                self.isMaximized = false
                self.frameBeforeMaximize = nil
                self.syncMaximizeUI()
            }
            var f = self.panel.frame
            f.origin.x += dx
            f.origin.y += dy
            self.panel.setFrameOrigin(f.origin)
        }
        headerBar.onDoubleClick = { [weak self] in
            self?.toggleMaximize()
        }

        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        pinStatusBadge.isHidden = true

        let titleRowSpacer = NSView()
        titleRowSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let titleRow = NSStackView(views: [levelBadge, titleLabel, pinStatusBadge, titleRowSpacer, maximizeButton, closeButton])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 7
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        for btn in [copyButton, toggleAnswersButton, inkToggleButton, zoomToggleButton, viewModeToggleButton, saveButton, pinButton, readAllButton, followUpButton] {
            btn.setContentHuggingPriority(.required, for: .horizontal)
        }
        toggleAnswersButton.isHidden = true
        inkToggleButton.isHidden = true
        zoomToggleButton.isHidden = true
        viewModeToggleButton.isHidden = true

        let toolbarSpacer = NSView()
        toolbarSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        toolbarSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let toolbarRow = NSStackView(views: [copyButton, toggleAnswersButton, inkToggleButton, zoomToggleButton, viewModeToggleButton, saveButton, pinButton, readAllButton, followUpButton, toolbarSpacer])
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

        let mainVStack = NSStackView(views: [headerBar, headerDivider, worksheetCanvas, worksheetNoteBar, scrollView, footerDivider, followUpBar])
        worksheetCanvas.translatesAutoresizingMaskIntoConstraints = false
        worksheetCanvas.isHidden = true
        worksheetCanvas.onHoverNoteChanged = { [weak self] note in
            guard let self = self else { return }
            if let note = note, !note.isEmpty {
                self.worksheetNoteBar.stringValue = note
            } else {
                self.worksheetNoteBar.stringValue = Self.worksheetSummaryText(for: self.worksheetCanvas.currentAnnotations)
            }
        }
        worksheetNoteBar.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        worksheetNoteBar.textColor = .secondaryLabelColor
        worksheetNoteBar.alignment = .center
        worksheetNoteBar.lineBreakMode = .byTruncatingTail
        worksheetNoteBar.translatesAutoresizingMaskIntoConstraints = false
        worksheetNoteBar.isHidden = true
        mainVStack.orientation = .vertical
        mainVStack.alignment = .leading
        mainVStack.spacing = 0
        mainVStack.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(mainVStack)

        resizeGrip.translatesAutoresizingMaskIntoConstraints = false
        resizeGrip.onResizeDelta = { [weak self] dx, dy in
            self?.handleGripResize(dx: dx, dy: dy)
        }
        resizeGrip.onResizeEnd = { [weak self] in
            guard let self = self else { return }
            self.reflowBodyForPanelWidth(self.panel.frame.width, force: true)
        }
        cardContainer.addSubview(resizeGrip)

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

            worksheetCanvas.widthAnchor.constraint(equalTo: mainVStack.widthAnchor),
            worksheetCanvas.heightAnchor.constraint(greaterThanOrEqualToConstant: 180),
            worksheetNoteBar.widthAnchor.constraint(equalTo: mainVStack.widthAnchor, constant: -24),
            worksheetNoteBar.heightAnchor.constraint(equalToConstant: 24),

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
            followRow.bottomAnchor.constraint(equalTo: followUpBar.bottomAnchor, constant: -10),

            toolbarRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor),

            resizeGrip.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor, constant: -3),
            resizeGrip.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor, constant: -3),
            resizeGrip.widthAnchor.constraint(equalToConstant: 18),
            resizeGrip.heightAnchor.constraint(equalToConstant: 18)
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

        maximizeButton.onClick = { [weak self] in
            self?.toggleMaximize()
        }

        copyButton.onClick = { [weak self] in
            self?.handleCopyAll()
        }

        toggleAnswersButton.onClick = { [weak self] in
            guard let self = self else { return }
            let next = !self.worksheetCanvas.showAnswers
            self.worksheetCanvas.setShowAnswers(next)
            let hasGrading = Self.hasGradingAnnotations(self.worksheetCanvas.currentAnnotations)
            if hasGrading {
                self.toggleAnswersButton.setTitle(next ? "隐藏批改" : "显示批改")
            } else {
                self.toggleAnswersButton.setTitle(next ? "隐藏答案" : "显示答案")
            }
            self.toggleAnswersButton.tone = next ? .subtle : .amber
        }

        inkToggleButton.onClick = { [weak self] in
            guard let self = self else { return }
            let next = self.worksheetCanvas.inkColor.toggled()
            self.worksheetCanvas.setInkColor(next)
            self.inkToggleButton.setTitle(next.displayLabel)
            self.inkToggleButton.tone = (next == .crimson) ? .coral : .primary
        }

        zoomToggleButton.onClick = { [weak self] in
            guard let self = self else { return }
            let next = !self.worksheetCanvas.isActualSize
            self.worksheetCanvas.setActualSize(next)
            self.zoomToggleButton.setTitle(next ? "适应窗口" : "原尺寸 1:1")
        }

        viewModeToggleButton.onClick = { [weak self] in
            guard let self = self, let card = self.currentCard else { return }
            let hasMD = !card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            self.setAnnotatedModeActive(!self.isShowingAnnotatedImage, hasMarkdown: hasMD)
        }

        saveButton.onClick = { [weak self] in
            self?.presentSaveMenu()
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

    static func hasGradingAnnotations(_ annotations: [VisionCardAnnotation]) -> Bool {
        annotations.contains {
            let k = $0.kind.lowercased()
            return k == "correct" || k == "wrong"
        }
    }

    static func worksheetSummaryText(for annotations: [VisionCardAnnotation]) -> String {
        var correctCount = 0
        var wrongCount = 0
        var answerCount = 0
        var unclearCount = 0
        for ann in annotations {
            switch ann.kind.lowercased() {
            case "correct": correctCount += 1
            case "wrong": wrongCount += 1
            case "unclear": unclearCount += 1
            default: answerCount += 1
            }
        }
        if correctCount > 0 || wrongCount > 0 {
            var parts: [String] = []
            if correctCount > 0 { parts.append("对 \(correctCount)") }
            if wrongCount > 0 { parts.append("错 \(wrongCount)") }
            if answerCount > 0 { parts.append("待填 \(answerCount)") }
            if unclearCount > 0 { parts.append("看不清 \(unclearCount)") }
            return "批改：\(parts.joined(separator: " · ")) · 拖动可微调 · 悬停看解析"
        }
        if unclearCount > 0 {
            return "共标注 \(annotations.count) 处（含 \(unclearCount) 处看不清） · 拖动标签可微调位置 · 悬停查看提示"
        }
        return "共标注 \(annotations.count) 处 · 拖动标签可微调位置 · 悬停查看提示"
    }

    var currentWorksheetSummaryText: String {
        worksheetNoteBar.stringValue
    }

    private func setAnnotatedModeActive(_ active: Bool, hasMarkdown: Bool) {
        let canUseAnnotated = active && (currentBaseImage != nil) && !(currentCard?.annotations.isEmpty ?? true)
        isShowingAnnotatedImage = canUseAnnotated
        worksheetCanvas.isHidden = !canUseAnnotated
        worksheetNoteBar.isHidden = !canUseAnnotated
        scrollView.isHidden = canUseAnnotated

        copyButton.isHidden = canUseAnnotated
        toggleAnswersButton.isHidden = !canUseAnnotated
        inkToggleButton.isHidden = !canUseAnnotated
        zoomToggleButton.isHidden = !canUseAnnotated
        if let card = currentCard, (card.renderMode == "annotated_image") && (currentBaseImage != nil) && !card.annotations.isEmpty {
            viewModeToggleButton.isHidden = !hasMarkdown
            viewModeToggleButton.setTitle(canUseAnnotated ? "文字解析" : "返回原图")
        } else {
            viewModeToggleButton.isHidden = true
        }
    }

    private func presentSaveMenu() {
        guard currentCard != nil else { return }
        let menu = NSMenu()
        let isAnn = isShowingAnnotatedImage && (currentBaseImage != nil)
        let items: [(String, VoiceDetailCardExporter.Format)] = isAnn
            ? [
                ("保存批改后的原图（PNG）", .png),
                ("保存批改后的原图（PDF）", .pdf),
                ("保存文字解析（HTML）", .html),
                ("保存文字解析（.md）", .markdown)
            ]
            : [
                ("保存为完整长图（PNG）", .png),
                ("保存为可打印文档（PDF）", .pdf),
                ("保存为富文本文档（HTML）", .html),
                ("保存为 Markdown（.md）", .markdown)
            ]
        for (title, fmt) in items {
            let item = NSMenuItem(title: title, action: #selector(handleExportMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = fmt.rawValue
            menu.addItem(item)
        }
        autoFadeTimer?.invalidate()
        autoFadeTimer = nil
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: saveButton.bounds.height + 4), in: saveButton)
        scheduleAutoFadeIfNeeded()
    }

    @objc private func handleExportMenuItem(_ sender: NSMenuItem) {
        guard let card = currentCard,
              let raw = sender.representedObject as? String,
              let format = VoiceDetailCardExporter.Format(rawValue: raw) else {
            return
        }
        autoFadeTimer?.invalidate()
        autoFadeTimer = nil

        let savePanel = NSSavePanel()
        savePanel.canCreateDirectories = true
        savePanel.isExtensionHidden = false
        savePanel.nameFieldStringValue = VoiceDetailCardExporter.suggestedFilename(title: card.title, ext: format.rawValue)
        if let contentType = UTType(filenameExtension: format.rawValue) {
            savePanel.allowedContentTypes = [contentType]
        }
        savePanel.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)

        NSApp.activate(ignoringOtherApps: true)
        let response = savePanel.runModal()
        defer { scheduleAutoFadeIfNeeded() }
        guard response == .OK, let destURL = savePanel.url else { return }

        let data: Data?
        let useAnnotatedExport = isShowingAnnotatedImage && (currentBaseImage != nil)
        switch format {
        case .png:
            if useAnnotatedExport, let img = currentBaseImage {
                data = AnnotatedWorksheetRenderer.exportAnnotatedPNG(
                    baseImage: img,
                    annotations: worksheetCanvas.currentAnnotations,
                    ink: worksheetCanvas.inkColor,
                    showAnswers: worksheetCanvas.showAnswers
                )
            } else {
                data = VoiceDetailCardExporter.exportPNG(card: card, characterName: characterSelfName, width: 780)
            }
        case .pdf:
            if useAnnotatedExport, let img = currentBaseImage {
                data = AnnotatedWorksheetRenderer.exportAnnotatedPDF(
                    baseImage: img,
                    annotations: worksheetCanvas.currentAnnotations,
                    ink: worksheetCanvas.inkColor,
                    showAnswers: worksheetCanvas.showAnswers
                )
            } else {
                data = VoiceDetailCardExporter.exportPDF(card: card, characterName: characterSelfName, width: 780)
            }
        case .html:
            data = VoiceDetailCardExporter.exportHTML(card: card)
        case .markdown:
            data = VoiceDetailCardExporter.exportMarkdown(card: card)
        }

        guard let outData = data else {
            saveButton.setTitle("导出失败")
            saveButton.tone = .coral
            flashSaveButtonReset()
            return
        }
        do {
            try outData.write(to: destURL, options: .atomic)
            saveButton.setTitle("已保存 ✓")
            saveButton.tone = .emerald
        } catch {
            saveButton.setTitle("保存失败")
            saveButton.tone = .coral
        }
        flashSaveButtonReset()
    }

    private func flashSaveButtonReset() {
        saveFlashTimer?.invalidate()
        saveFlashTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.saveButton.setTitle("保存 ▾")
                self?.saveButton.tone = .subtle
            }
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

    func toggleMaximize() {
        guard let screen = currentPanelScreen() else { return }
        if isMaximized {
            isMaximized = false
            let target = frameBeforeMaximize ?? {
                let h = computeDynamicPanelHeight()
                return NSRect(
                    x: (screen.visibleFrame.midX - currentPanelWidth * 0.5).rounded(),
                    y: (screen.visibleFrame.midY - h * 0.5).rounded(),
                    width: currentPanelWidth,
                    height: h
                )
            }()
            frameBeforeMaximize = nil
            syncMaximizeUI()
            applyPanelFrameProgrammatically(target)
            clampFrameToVisibleScreen()
            reflowBodyForPanelWidth(panel.frame.width, force: true)
            scheduleAutoFadeIfNeeded()
        } else {
            frameBeforeMaximize = panel.frame
            isMaximized = true
            hasUserDragged = true
            autoFadeTimer?.invalidate()
            autoFadeTimer = nil
            syncMaximizeUI()
            let target = screen.visibleFrame.insetBy(dx: 8, dy: 8)
            applyPanelFrameProgrammatically(target)
            reflowBodyForPanelWidth(panel.frame.width, force: true)
        }
    }

    private func syncMaximizeUI() {
        maximizeButton.setTitle(isMaximized ? "⤡ 还原" : "⤢ 全屏")
        maximizeButton.tone = isMaximized ? .primary : .subtle
    }

    private func currentPanelScreen() -> NSScreen? {
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.visibleFrame.intersects(panel.frame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func applyPanelFrameProgrammatically(_ rect: NSRect) {
        isProgrammaticResize = true
        panel.setFrame(rect, display: true)
        isProgrammaticResize = false
    }

    private func handleGripResize(dx: CGFloat, dy: CGFloat) {
        guard let screen = currentPanelScreen() else { return }
        let vf = screen.visibleFrame
        hasUserResized = true
        hasUserDragged = true
        if isMaximized {
            isMaximized = false
            frameBeforeMaximize = nil
            syncMaximizeUI()
        }

        var f = panel.frame
        let topY = f.maxY
        let newW = max(panel.minSize.width, min(vf.width - 16, f.width + dx))
        // Screen Y increases upward: dragging bottom-right downward yields negative dy -> increase height.
        let newH = max(panel.minSize.height, min(vf.height - 16, f.height - dy))
        f.size.width = newW.rounded()
        f.size.height = newH.rounded()
        f.origin.y = (topY - f.size.height).rounded()
        applyPanelFrameProgrammatically(f)
        if abs(f.width - lastReflowWidth) >= 24 {
            reflowBodyForPanelWidth(f.width, force: false)
        }
    }

    func windowDidResize(_ notification: Notification) {
        guard !isProgrammaticResize, isVisible else { return }
        hasUserResized = true
        if isMaximized {
            isMaximized = false
            frameBeforeMaximize = nil
            syncMaximizeUI()
        }
        let w = panel.frame.width
        reflowDebounceTimer?.invalidate()
        reflowDebounceTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isVisible else { return }
                self.reflowBodyForPanelWidth(w, force: false)
            }
        }
    }

    private func reflowBodyForPanelWidth(_ panelWidth: CGFloat, force: Bool) {
        if isShowingAnnotatedImage { return }
        guard let card = currentCard else { return }
        guard force || abs(panelWidth - lastReflowWidth) >= 16 else { return }

        let clip = scrollView.contentView
        let oldDocH = max(1.0, (scrollView.documentView?.bounds.height ?? 1.0) - clip.bounds.height)
        let ratio = min(1.0, max(0.0, clip.bounds.origin.y / oldDocH))

        currentPanelWidth = max(panel.minSize.width, panelWidth)
        renderCardBody(card, keepCurrentWidth: true)
        scrollView.documentView?.layoutSubtreeIfNeeded()

        let newDocH = max(0.0, (scrollView.documentView?.bounds.height ?? 0.0) - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: (newDocH * ratio).rounded()))
        scrollView.reflectScrolledClipView(clip)
    }

    private func renderCardBody(_ card: VoiceDetailCard, keepCurrentWidth: Bool = false) {
        for sub in documentStack.arrangedSubviews {
            documentStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let summary = card.voiceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = body.isEmpty ? summary : body
        let blocks = VoiceDetailCardRenderer.parseBlocks(source)

        if !keepCurrentWidth {
            // Automatically widen card for multi-column / table layouts so original sheet structure reads cleanly.
            let desiredWidth: CGFloat = VoiceDetailCardRenderer.hasWideLayout(blocks) ? 680 : 500
            let screenVF = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            currentPanelWidth = min(desiredWidth, max(440, screenVF.width - 48))
        }
        lastReflowWidth = currentPanelWidth
        let contentWidth = max(280, currentPanelWidth - 64) // outer shadow 32 + doc padding 32

        if !summary.isEmpty && summary != body {
            let leadView = makeSummaryLeadView(summary, maxWidth: contentWidth)
            documentStack.addArrangedSubview(leadView)
            leadView.widthAnchor.constraint(equalTo: documentStack.widthAnchor).isActive = true
        }

        appendRenderedBlocks(blocks, into: documentStack, width: contentWidth)
        scrollView.contentView.scroll(to: .zero)
    }

    private func appendRenderedBlocks(_ blocks: [CardContentBlock], into stack: NSStackView, width: CGFloat) {
        for block in blocks {
            switch block {
            case let .code(language, code):
                let codeBox = makeCodeBlockView(language: language, code: code, maxWidth: width)
                stack.addArrangedSubview(codeBox)
                codeBox.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            case let .prose(text):
                let proseField = makeProseTextView(text, maxWidth: width)
                stack.addArrangedSubview(proseField)
                proseField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            case .divider:
                let rule = NSView()
                rule.wantsLayer = true
                rule.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: rule)
                rule.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(rule)
                rule.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                rule.heightAnchor.constraint(equalToConstant: 1.0).isActive = true
            case let .table(headers, rows):
                let tableView = makeTableView(headers: headers, rows: rows, width: width)
                stack.addArrangedSubview(tableView)
                tableView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            case let .columns(cols):
                guard !cols.isEmpty else { continue }
                let row = NSStackView()
                row.orientation = .horizontal
                row.alignment = .top
                row.distribution = .fillEqually
                row.spacing = 12
                row.translatesAutoresizingMaskIntoConstraints = false

                let colOuterW = max(140, floor((width - 12 * CGFloat(cols.count - 1)) / CGFloat(cols.count)))
                let colInnerW = max(116, colOuterW - 22)

                for col in cols {
                    let colBox = AdaptiveSurfaceBox(
                        fill: CompanionStudioTheme.subtleSurface,
                        border: CompanionStudioTheme.cardBorder,
                        radius: 10.0
                    )
                    let colStack = NSStackView()
                    colStack.orientation = .vertical
                    colStack.alignment = .leading
                    colStack.spacing = 8
                    colStack.translatesAutoresizingMaskIntoConstraints = false

                    if !col.title.isEmpty {
                        let badge = StudioBadgePillView(text: col.title, tone: .primary, fontSize: 11.5)
                        colStack.addArrangedSubview(badge)
                    }
                    appendRenderedBlocks(col.blocks, into: colStack, width: colInnerW)
                    colBox.addSubview(colStack)
                    NSLayoutConstraint.activate([
                        colStack.leadingAnchor.constraint(equalTo: colBox.leadingAnchor, constant: 11),
                        colStack.trailingAnchor.constraint(equalTo: colBox.trailingAnchor, constant: -11),
                        colStack.topAnchor.constraint(equalTo: colBox.topAnchor, constant: 10),
                        colStack.bottomAnchor.constraint(equalTo: colBox.bottomAnchor, constant: -10)
                    ])
                    row.addArrangedSubview(colBox)
                }
                stack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
        }
    }

    private func makeTableView(headers: [String], rows: [[String]], width: CGFloat) -> NSView {
        let colCount = max(1, headers.count)
        let cellW = max(60, floor(width / CGFloat(colCount)))
        let container = AdaptiveSurfaceBox(fill: CompanionStudioTheme.cardSurface, border: CompanionStudioTheme.cardBorder, radius: 8.0)
        let vStack = NSStackView()
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = 0
        vStack.translatesAutoresizingMaskIntoConstraints = false

        func makeRow(_ cells: [String], isHeader: Bool) -> NSView {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .top
            row.spacing = 0
            row.wantsLayer = true
            if isHeader {
                row.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.subtleSurface, for: row)
            }
            for cIdx in 0..<colCount {
                let raw = cIdx < cells.count ? cells[cIdx] : ""
                let tf = NSTextField(wrappingLabelWithString: "")
                let attr = VoiceDetailCardRenderer.styledProseAttributedString(raw)
                if isHeader {
                    let boldAttr = NSMutableAttributedString(attributedString: attr)
                    boldAttr.addAttribute(.font, value: NSFont.systemFont(ofSize: 12.2, weight: .semibold), range: NSRange(location: 0, length: boldAttr.length))
                    tf.attributedStringValue = boldAttr
                } else {
                    tf.attributedStringValue = attr
                }
                tf.isSelectable = true
                tf.preferredMaxLayoutWidth = max(48, cellW - 14)
                tf.translatesAutoresizingMaskIntoConstraints = false

                let cellBox = NSView()
                cellBox.translatesAutoresizingMaskIntoConstraints = false
                cellBox.addSubview(tf)
                NSLayoutConstraint.activate([
                    tf.leadingAnchor.constraint(equalTo: cellBox.leadingAnchor, constant: 7),
                    tf.trailingAnchor.constraint(equalTo: cellBox.trailingAnchor, constant: -7),
                    tf.topAnchor.constraint(equalTo: cellBox.topAnchor, constant: 6),
                    tf.bottomAnchor.constraint(equalTo: cellBox.bottomAnchor, constant: -6),
                    cellBox.widthAnchor.constraint(equalToConstant: cellW)
                ])
                row.addArrangedSubview(cellBox)
            }
            return row
        }

        vStack.addArrangedSubview(makeRow(headers, isHeader: true))
        for r in rows {
            vStack.addArrangedSubview(makeRow(r, isHeader: false))
        }
        container.addSubview(vStack)
        NSLayoutConstraint.activate([
            vStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            vStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            vStack.topAnchor.constraint(equalTo: container.topAnchor),
            vStack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private func makeSummaryLeadView(_ summary: String, maxWidth: CGFloat) -> NSView {
        let box = AdaptiveSurfaceBox(fill: CompanionStudioTheme.primaryTintFill, border: CompanionStudioTheme.primaryTintBorder, radius: 12.0)
        let label = NSTextField(wrappingLabelWithString: "🎙️ 语音摘要：\(summary)")
        label.font = NSFont.systemFont(ofSize: 12.0, weight: .medium)
        label.textColor = .labelColor
        label.isSelectable = true
        label.preferredMaxLayoutWidth = max(120, maxWidth - 22)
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

    private func makeProseTextView(_ prose: String, maxWidth: CGFloat) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: "")
        field.attributedStringValue = VoiceDetailCardRenderer.styledProseAttributedString(prose)
        field.isSelectable = true
        field.allowsEditingTextAttributes = false
        field.preferredMaxLayoutWidth = max(120, maxWidth)
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }

    private func makeCodeBlockView(language: String, code: String, maxWidth: CGFloat) -> NSView {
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
        codeLabel.attributedStringValue = VoiceDetailCardRenderer.highlightedCodeAttributedString(code)
        codeLabel.isSelectable = true
        codeLabel.preferredMaxLayoutWidth = max(120, maxWidth - 24)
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
        return min(620.0, max(220.0, total.rounded(.up)))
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
        let width: CGFloat = currentPanelWidth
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
        guard isVisible, !isPinned, !isMaximized, !isHovering, !isFollowUpExpanded else { return }
        autoFadeTimer = Timer.scheduledTimer(withTimeInterval: 45.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isPinned, !self.isMaximized, !self.isHovering, !self.isFollowUpExpanded else { return }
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
    var onDoubleClick: (() -> Void)?
    private var lastDragScreenPoint: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            lastDragScreenPoint = nil
            onDoubleClick?()
            return
        }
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
final class CardResizeGripView: NSView {
    var onResizeDelta: ((CGFloat, CGFloat) -> Void)?
    var onResizeEnd: (() -> Void)?
    private var lastScreenPoint: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let color = NSColor.secondaryLabelColor.withAlphaComponent(0.55)
        color.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1.25
        path.lineCapStyle = .round
        let maxX = bounds.maxX - 3
        let minY = bounds.minY + 3
        for offset in [0.0, 4.5, 9.0] as [CGFloat] {
            path.move(to: NSPoint(x: maxX - offset - 3.5, y: minY))
            path.line(to: NSPoint(x: maxX, y: minY + offset + 3.5))
        }
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        lastScreenPoint = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard let prev = lastScreenPoint else { return }
        let cur = NSEvent.mouseLocation
        lastScreenPoint = cur
        onResizeDelta?(cur.x - prev.x, cur.y - prev.y)
    }

    override func mouseUp(with event: NSEvent) {
        lastScreenPoint = nil
        onResizeEnd?()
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
