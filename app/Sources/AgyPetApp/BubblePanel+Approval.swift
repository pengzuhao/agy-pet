import Foundation
import AppKit
import QuartzCore

@MainActor
extension BubblePanelController {
    // MARK: - Mode 4: High-Risk Approval Confirmation Card

    func showApproval(_ request: ApprovalRequest, preserveExistingDeadline: Bool = false) {
        if preserveExistingDeadline,
           activeApproval?.requestId == request.requestId,
           let existingDeadline = approvalDeadline {
            if existingDeadline.timeIntervalSinceNow <= 0 {
                clearApproval()
                return
            }
        } else {
            activeApproval = request
            approvalTotalSec = TimeInterval(max(5, request.timeoutSec))
            approvalDeadline = Date().addingTimeInterval(approvalTotalSec)
        }
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard !isListening else { return }

        renderedBubbleIDs.removeAll()
        activeContent = .approval(request)
        renderApproval(request, animatePopIn: true)
        presentPanel()
        startApprovalCountdownTimer()
    }

    func resolveApproval(requestId: String) {
        if activeApproval?.requestId == requestId {
            clearApproval()
        }
    }

    func clearApproval() {
        activeApproval = nil
        approvalDeadline = nil
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil
        if !isListening {
            hidePanel()
        }
    }

    private func sendApprovalDecision(_ decision: String, requestId: String) {
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil
        activeApproval = nil
        approvalDeadline = nil
        hidePanel()
        onApprovalDecision?(requestId, decision)
    }

    func renderApproval(_ req: ApprovalRequest, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = max(316.0, (392.0 * s).rounded())
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let innerWidth = cardWidth - padH * 2

        let card = GlassCardView(style: .approval, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        // Header
        let badge = BubbleBadgeView(text: "🛡️ 高风险审批 · \(req.toolName)", style: .worried, scale: s)
        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = "交给 IDE"
        let reqID = req.requestId
        closeBtn.onClick = { [weak self] in
            self?.sendApprovalDecision("ask", requestId: reqID)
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

        let cmdContainer = AdaptiveSurfaceBox(
            fill: BubblePalette.codeBg,
            border: BubblePalette.codeBorder,
            radius: (10.0 * s).rounded()
        )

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
        let cdHint = makeSingleLineLabel("超时将自动回退至 IDE 确认", font: NSFont.systemFont(ofSize: 11.0 * s, weight: .regular), color: BubblePalette.textSub)
        let cdLabel = makeSingleLineLabel("\(Int(ceil(remainSec)))s", font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .semibold), color: BubblePalette.textSub)
        cdLabel.alignment = .right
        approvalCountdownLabel = cdLabel

        let cdRow = NSStackView(views: [cdHint, makeSpacer(), cdLabel])
        cdRow.orientation = .horizontal
        cdRow.alignment = .centerY
        cdRow.translatesAutoresizingMaskIntoConstraints = false

        let cdBar = GradientProgressBar(height: 5.0)
        cdBar.setProgress(CGFloat(remainSec / max(1, approvalTotalSec)), colors: [BubblePalette.amber, CompanionStudioTheme.primary], animated: false)
        cdBar.translatesAutoresizingMaskIntoConstraints = false
        approvalProgressBar = cdBar

        // Action buttons: Allow / Deny / IDE (compact labels on small scale to prevent clipping)
        let allowTitle = (s < 0.85) ? "✓ 允许" : "✓ 允许 Allow"
        let denyTitle = (s < 0.85) ? "✕ 拒绝" : "✕ 拒绝 Deny"
        let ideTitle = (s < 0.85) ? "IDE" : "交给 IDE"

        let allowBtn = BubbleActionButton(title: allowTitle, style: .allow, scale: s)
        allowBtn.onClick = { [weak self] in
            self?.sendApprovalDecision("allow", requestId: reqID)
        }

        let denyBtn = BubbleActionButton(title: denyTitle, style: .deny, scale: s)
        denyBtn.onClick = { [weak self] in
            self?.sendApprovalDecision("deny", requestId: reqID)
        }

        let ideBtn = BubbleActionButton(title: ideTitle, style: .neutral, scale: s)
        ideBtn.onClick = { [weak self] in
            self?.sendApprovalDecision("ask", requestId: reqID)
        }

        let btnRow = NSStackView(views: [allowBtn, denyBtn, ideBtn])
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
            btnRow.heightAnchor.constraint(equalToConstant: max(26.0, (30.0 * s).rounded()))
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
                self.approvalProgressBar?.setProgress(ratio, colors: [BubblePalette.amber, CompanionStudioTheme.primary], animated: true)
                if remain <= 0 {
                    self.sendApprovalDecision("ask", requestId: req.requestId)
                }
            }
        }
    }
}

final class GradientFillView: NSView {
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

final class BubbleActionButton: NSView {
    enum Style { case allow, deny, neutral }
    var onClick: (() -> Void)?

    private let style: Style
    private let fillView = GradientFillView()
    private let titleLabel: NSTextField
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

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

        titleLabel.font = NSFont.systemFont(ofSize: max(10.5, 11.8 * s), weight: .semibold)
        titleLabel.textColor = (style == .neutral) ? NSColor.labelColor : .white
        titleLabel.alignment = .center
        titleLabel.drawsBackground = false
        titleLabel.isBezeled = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.lineBreakMode = .byClipping
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        let padH: CGFloat = max(6.0, (8.0 * s).rounded())
        NSLayoutConstraint.activate([
            fillView.leadingAnchor.constraint(equalTo: leadingAnchor),
            fillView.trailingAnchor.constraint(equalTo: trailingAnchor),
            fillView.topAnchor.constraint(equalTo: topAnchor),
            fillView.bottomAnchor.constraint(equalTo: bottomAnchor),

            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: padH),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -padH)
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let boost: CGFloat = isPressed ? 0.16 : (isHovered ? 0.08 : 0.0)
        switch style {
        case .allow:
            let base1 = CompanionStudioTheme.cgColor(BubblePalette.emerald, for: self)
            let base2 = CompanionStudioTheme.cgColor(BubblePalette.emeraldDark, for: self)
            let c1 = (NSColor(cgColor: base1) ?? BubblePalette.emerald).blended(withFraction: boost, of: .white) ?? BubblePalette.emerald
            let c2 = (NSColor(cgColor: base2) ?? BubblePalette.emeraldDark).blended(withFraction: boost, of: .white) ?? BubblePalette.emeraldDark
            fillView.setColors([c1.cgColor, c2.cgColor])
            layer?.borderWidth = 0
        case .deny:
            let base1 = CompanionStudioTheme.cgColor(BubblePalette.rose, for: self)
            let base2 = CompanionStudioTheme.cgColor(BubblePalette.crimson, for: self)
            let c1 = (NSColor(cgColor: base1) ?? BubblePalette.rose).blended(withFraction: boost, of: .white) ?? BubblePalette.rose
            let c2 = (NSColor(cgColor: base2) ?? BubblePalette.crimson).blended(withFraction: boost, of: .white) ?? BubblePalette.crimson
            fillView.setColors([c1.cgColor, c2.cgColor])
            layer?.borderWidth = 0
        case .neutral:
            let bgColor: NSColor
            if isPressed {
                bgColor = CompanionStudioTheme.adaptive(
                    light: NSColor.labelColor.withAlphaComponent(0.14),
                    dark: NSColor.white.withAlphaComponent(0.20)
                )
            } else if isHovered {
                bgColor = CompanionStudioTheme.adaptive(
                    light: NSColor.labelColor.withAlphaComponent(0.09),
                    dark: NSColor.white.withAlphaComponent(0.14)
                )
            } else {
                bgColor = CompanionStudioTheme.subtleSurface
            }
            let cg = CompanionStudioTheme.cgColor(bgColor, for: self)
            fillView.setColors([cg, cg])
            layer?.borderWidth = 1.0
            layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: self)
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

