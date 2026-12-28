import Foundation
import AppKit
import QuartzCore

// MARK: - Companion Studio (Scheme B) Adaptive Semantic Theme

/// Dynamic macOS Light/Dark semantic palette implementing Scheme B (Companion Studio).
/// Uses system semantic colors and `NSColor(name:dynamicProvider:)` — zero hardcoded dead-black or dead-white.
enum CompanionStudioTheme {
    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    static func adaptive(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            isDark(appearance) ? dark : light
        }
    }

    /// Warm card background (translucent over NSVisualEffectView)
    static let cardSurface = adaptive(
        light: NSColor(srgbRed: 0.996, green: 0.992, blue: 0.988, alpha: 0.94),
        dark: NSColor(srgbRed: 0.145, green: 0.135, blue: 0.175, alpha: 0.92)
    )

    /// Subtle nested container surface
    static let subtleSurface = adaptive(
        light: NSColor(srgbRed: 0.962, green: 0.955, blue: 0.972, alpha: 0.92),
        dark: NSColor(srgbRed: 0.196, green: 0.184, blue: 0.235, alpha: 0.88)
    )

    /// Speech-bubble pod surface (primary 5% blended with card)
    static let podSurface = adaptive(
        light: NSColor(srgbRed: 0.985, green: 0.978, blue: 0.998, alpha: 0.96),
        dark: NSColor(srgbRed: 0.170, green: 0.155, blue: 0.215, alpha: 0.94)
    )

    /// Code block high-contrast inset surface
    static let codeSurface = adaptive(
        light: NSColor(srgbRed: 0.945, green: 0.941, blue: 0.960, alpha: 1.0),
        dark: NSColor(srgbRed: 0.105, green: 0.098, blue: 0.138, alpha: 1.0)
    )

    /// Soft 1px card border
    static let cardBorder = adaptive(
        light: NSColor.separatorColor.withAlphaComponent(0.32),
        dark: NSColor.white.withAlphaComponent(0.14)
    )

    /// Pod accent border
    static let podBorder = adaptive(
        light: NSColor.controlAccentColor.withAlphaComponent(0.28),
        dark: NSColor.controlAccentColor.withAlphaComponent(0.36)
    )

    /// Soft shadow color
    static let shadowColor = adaptive(
        light: NSColor(srgbRed: 0.18, green: 0.14, blue: 0.28, alpha: 0.22),
        dark: NSColor(srgbRed: 0.02, green: 0.01, blue: 0.05, alpha: 0.52)
    )

    /// Semantic primary accent
    static let primary = NSColor.controlAccentColor

    static let primaryTintFill = adaptive(
        light: NSColor.controlAccentColor.withAlphaComponent(0.12),
        dark: NSColor.controlAccentColor.withAlphaComponent(0.20)
    )
    static let primaryTintBorder = adaptive(
        light: NSColor.controlAccentColor.withAlphaComponent(0.34),
        dark: NSColor.controlAccentColor.withAlphaComponent(0.46)
    )

    /// Emerald (Listening / Ready / Success)
    static let emerald = NSColor.systemGreen
    static let emeraldTintFill = adaptive(
        light: NSColor.systemGreen.withAlphaComponent(0.13),
        dark: NSColor.systemGreen.withAlphaComponent(0.20)
    )
    static let emeraldTintBorder = adaptive(
        light: NSColor.systemGreen.withAlphaComponent(0.36),
        dark: NSColor.systemGreen.withAlphaComponent(0.46)
    )

    /// Amber (WaitMore / Degraded / Pinned / Undo)
    static let amber = NSColor.systemOrange
    static let amberTintFill = adaptive(
        light: NSColor.systemOrange.withAlphaComponent(0.14),
        dark: NSColor.systemOrange.withAlphaComponent(0.20)
    )
    static let amberTintBorder = adaptive(
        light: NSColor.systemOrange.withAlphaComponent(0.38),
        dark: NSColor.systemOrange.withAlphaComponent(0.48)
    )

    /// Coral Red (Interrupted / Error / Cancel)
    static let coral = NSColor.systemRed
    static let coralTintFill = adaptive(
        light: NSColor.systemRed.withAlphaComponent(0.13),
        dark: NSColor.systemRed.withAlphaComponent(0.20)
    )
    static let coralTintBorder = adaptive(
        light: NSColor.systemRed.withAlphaComponent(0.36),
        dark: NSColor.systemRed.withAlphaComponent(0.46)
    )

    /// Keycap background
    static let keycapFill = adaptive(
        light: NSColor.labelColor.withAlphaComponent(0.06),
        dark: NSColor.white.withAlphaComponent(0.09)
    )

    static let cornerRadius: CGFloat = 22.0
    static let innerCornerRadius: CGFloat = 14.0

    /// Resolves an `NSColor` to `CGColor` under a specific view's `effectiveAppearance`.
    @MainActor
    static func cgColor(_ color: NSColor, for view: NSView) -> CGColor {
        var resolved: CGColor = color.cgColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = color.cgColor
        }
        return resolved
    }
}

// MARK: - Reusable Companion Studio Pill Button (Adaptive Light/Dark)

@MainActor
final class StudioPillButton: NSView {
    enum Tone {
        case subtle
        case primary
        case emerald
        case amber
        case coral
        case solidPrimary
    }

    var onClick: (() -> Void)?
    var tone: Tone { didSet { refreshColors() } }
    var isSelectedPill: Bool = false { didSet { refreshColors() } }

    private let titleField: NSTextField
    private let keycapField: NSTextField?
    private let keycapHolder: NSView?
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { refreshColors() } }
    private var isPressed = false { didSet { refreshColors() } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(
        title: String,
        keycap: String? = nil,
        tone: Tone = .subtle,
        fontSize: CGFloat = 11.5,
        horizontalPadding: CGFloat = 10,
        verticalPadding: CGFloat = 4
    ) {
        self.tone = tone

        let tf = NSTextField(labelWithString: title)
        tf.font = NSFont.systemFont(ofSize: fontSize, weight: .medium)
        tf.drawsBackground = false
        tf.isBezeled = false
        tf.isEditable = false
        tf.isSelectable = false
        tf.lineBreakMode = .byTruncatingTail
        tf.translatesAutoresizingMaskIntoConstraints = false
        self.titleField = tf

        if let keycap = keycap, !keycap.isEmpty {
            let kf = NSTextField(labelWithString: keycap)
            kf.font = NSFont.monospacedSystemFont(ofSize: max(10.0, fontSize - 1.0), weight: .semibold)
            kf.drawsBackground = false
            kf.isBezeled = false
            kf.isEditable = false
            kf.isSelectable = false
            kf.translatesAutoresizingMaskIntoConstraints = false
            self.keycapField = kf

            let holder = NSView()
            holder.wantsLayer = true
            holder.layer?.cornerRadius = 5.0
            holder.layer?.borderWidth = 0.75
            holder.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(kf)
            NSLayoutConstraint.activate([
                kf.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 4.5),
                kf.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -4.5),
                kf.topAnchor.constraint(equalTo: holder.topAnchor, constant: 1),
                kf.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -1)
            ])
            self.keycapHolder = holder
        } else {
            self.keycapField = nil
            self.keycapHolder = nil
        }

        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        var items: [NSView] = []
        if let holder = keycapHolder { items.append(holder) }
        items.append(titleField)

        let stack = NSStackView(views: items)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalPadding),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalPadding),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: verticalPadding),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalPadding)
        ])

        refreshColors()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ text: String) {
        titleField.stringValue = text
        invalidateIntrinsicContentSize()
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
        let effectiveTone: Tone = isSelectedPill ? .primary : tone
        let hoverBoost: CGFloat = isPressed ? 0.14 : (isHovered ? 0.08 : 0.0)

        let bg: NSColor
        let border: NSColor
        let text: NSColor

        switch effectiveTone {
        case .subtle:
            bg = CompanionStudioTheme.subtleSurface.blended(withFraction: hoverBoost, of: .labelColor) ?? CompanionStudioTheme.subtleSurface
            border = isHovered ? CompanionStudioTheme.primaryTintBorder : CompanionStudioTheme.cardBorder
            text = .labelColor
        case .primary:
            bg = CompanionStudioTheme.primary.withAlphaComponent(0.14 + hoverBoost)
            border = CompanionStudioTheme.primary.withAlphaComponent(0.38 + hoverBoost)
            text = CompanionStudioTheme.primary
        case .emerald:
            bg = CompanionStudioTheme.emerald.withAlphaComponent(0.14 + hoverBoost)
            border = CompanionStudioTheme.emerald.withAlphaComponent(0.38 + hoverBoost)
            text = CompanionStudioTheme.emerald
        case .amber:
            bg = CompanionStudioTheme.amber.withAlphaComponent(0.15 + hoverBoost)
            border = CompanionStudioTheme.amber.withAlphaComponent(0.40 + hoverBoost)
            text = CompanionStudioTheme.amber
        case .coral:
            bg = CompanionStudioTheme.coral.withAlphaComponent(0.14 + hoverBoost)
            border = CompanionStudioTheme.coral.withAlphaComponent(0.38 + hoverBoost)
            text = CompanionStudioTheme.coral
        case .solidPrimary:
            bg = CompanionStudioTheme.primary.withAlphaComponent(isPressed ? 0.85 : (isHovered ? 0.92 : 1.0))
            border = .clear
            text = .white
        }

        layer?.backgroundColor = CompanionStudioTheme.cgColor(bg, for: self)
        layer?.borderColor = CompanionStudioTheme.cgColor(border, for: self)
        titleField.textColor = text
        titleField.font = NSFont.systemFont(
            ofSize: titleField.font?.pointSize ?? 11.5,
            weight: (isSelectedPill || effectiveTone == .solidPrimary) ? .semibold : .medium
        )

        if let kh = keycapHolder, let kf = keycapField {
            kh.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.keycapFill, for: self)
            kh.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: self)
            kf.textColor = (effectiveTone == .solidPrimary) ? .white : .labelColor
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

// MARK: - Compact 45° Rotated Speech-Bubble Connector Pod (Scheme B)

@MainActor
final class CompanionPodSurfaceView: NSView {
    let bodyView = NSView()
    private let effectView = NSVisualEffectView()
    private let fillView = NSView()
    private let tailView = DiagonalBubbleTailView()
    var borderColor: NSColor = CompanionStudioTheme.podBorder { didSet { refreshAppearance() } }

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        tailView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tailView)

        let cardClip = NSView()
        cardClip.wantsLayer = true
        cardClip.layer?.cornerRadius = CompanionStudioTheme.cornerRadius
        cardClip.layer?.masksToBounds = true
        cardClip.layer?.borderWidth = 1.0
        cardClip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(cardClip)
        self.fillViewContainer = cardClip

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false
        cardClip.addSubview(effectView)

        fillView.wantsLayer = true
        fillView.translatesAutoresizingMaskIntoConstraints = false
        cardClip.addSubview(fillView)

        bodyView.translatesAutoresizingMaskIntoConstraints = false
        cardClip.addSubview(bodyView)

        NSLayoutConstraint.activate([
            tailView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tailView.topAnchor.constraint(equalTo: topAnchor, constant: 20),
            tailView.widthAnchor.constraint(equalToConstant: 14),
            tailView.heightAnchor.constraint(equalToConstant: 14),

            cardClip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            cardClip.trailingAnchor.constraint(equalTo: trailingAnchor),
            cardClip.topAnchor.constraint(equalTo: topAnchor),
            cardClip.bottomAnchor.constraint(equalTo: bottomAnchor),

            effectView.leadingAnchor.constraint(equalTo: cardClip.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: cardClip.trailingAnchor),
            effectView.topAnchor.constraint(equalTo: cardClip.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: cardClip.bottomAnchor),

            fillView.leadingAnchor.constraint(equalTo: cardClip.leadingAnchor),
            fillView.trailingAnchor.constraint(equalTo: cardClip.trailingAnchor),
            fillView.topAnchor.constraint(equalTo: cardClip.topAnchor),
            fillView.bottomAnchor.constraint(equalTo: cardClip.bottomAnchor),

            bodyView.leadingAnchor.constraint(equalTo: cardClip.leadingAnchor),
            bodyView.trailingAnchor.constraint(equalTo: cardClip.trailingAnchor),
            bodyView.topAnchor.constraint(equalTo: cardClip.topAnchor),
            bodyView.bottomAnchor.constraint(equalTo: cardClip.bottomAnchor)
        ])

        refreshAppearance()
    }

    private weak var fillViewContainer: NSView?

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        layer?.shadowColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.shadowColor, for: self)
        layer?.shadowOpacity = 1.0
        layer?.shadowRadius = 18.0
        layer?.shadowOffset = CGSize(width: 0, height: -6)

        fillView.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.podSurface, for: self)
        fillViewContainer?.layer?.borderColor = CompanionStudioTheme.cgColor(borderColor, for: self)
        tailView.fillColor = CompanionStudioTheme.podSurface
        tailView.strokeColor = borderColor
        tailView.needsDisplay = true
    }
}

/// Draws the 45° rotated speech-bubble tail matching `.pet-speech-bubble::before` in Scheme B.
final class DiagonalBubbleTailView: NSView {
    var fillColor: NSColor = CompanionStudioTheme.podSurface
    var strokeColor: NSColor = CompanionStudioTheme.podBorder

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width
        let h = bounds.height
        let path = NSBezierPath()
        // Diamond rotated 45° on the left edge of the pod
        path.move(to: NSPoint(x: w * 0.52, y: 1.5))
        path.line(to: NSPoint(x: 1.5, y: h * 0.5))
        path.line(to: NSPoint(x: w * 0.52, y: h - 1.5))
        path.line(to: NSPoint(x: w, y: h * 0.5))
        path.close()

        fillColor.setFill()
        path.fill()

        let edge = NSBezierPath()
        edge.move(to: NSPoint(x: w * 0.52, y: 1.5))
        edge.line(to: NSPoint(x: 1.5, y: h * 0.5))
        edge.line(to: NSPoint(x: w * 0.52, y: h - 1.5))
        strokeColor.setStroke()
        edge.lineWidth = 1.15
        edge.lineJoinStyle = .round
        edge.stroke()
    }
}

// MARK: - Companion Medallion Avatar with Breathing Ring

@MainActor
final class CompanionAvatarMedallionView: NSView {
    enum RingState {
        case idle
        case recordingHold
        case recordingLocked
        case refining
        case success
        case error
    }

    private let ringLayer = CAShapeLayer()
    private let pulseLayer = CAShapeLayer()
    private let circleBg = NSView()
    private let emojiLabel = NSTextField(labelWithString: "✦")
    private let namePill = NSView()
    private let nameLabel = NSTextField(labelWithString: "小团子")
    private var ringState: RingState = .idle

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        circleBg.wantsLayer = true
        circleBg.layer?.cornerRadius = 26.0
        circleBg.layer?.borderWidth = 1.5
        circleBg.translatesAutoresizingMaskIntoConstraints = false
        addSubview(circleBg)

        emojiLabel.font = NSFont.systemFont(ofSize: 23.0)
        emojiLabel.alignment = .center
        emojiLabel.drawsBackground = false
        emojiLabel.isBezeled = false
        emojiLabel.isEditable = false
        emojiLabel.isSelectable = false
        emojiLabel.translatesAutoresizingMaskIntoConstraints = false
        circleBg.addSubview(emojiLabel)

        namePill.wantsLayer = true
        namePill.layer?.cornerRadius = 8.5
        namePill.layer?.borderWidth = 0.8
        namePill.translatesAutoresizingMaskIntoConstraints = false
        addSubview(namePill)

        nameLabel.font = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.drawsBackground = false
        nameLabel.isBezeled = false
        nameLabel.isEditable = false
        nameLabel.isSelectable = false
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        namePill.addSubview(nameLabel)

        pulseLayer.fillColor = NSColor.clear.cgColor
        pulseLayer.lineWidth = 2.0
        layer?.addSublayer(pulseLayer)

        ringLayer.fillColor = NSColor.clear.cgColor
        ringLayer.lineWidth = 2.0
        layer?.addSublayer(ringLayer)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 62),
            heightAnchor.constraint(equalToConstant: 64),

            circleBg.centerXAnchor.constraint(equalTo: centerXAnchor),
            circleBg.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            circleBg.widthAnchor.constraint(equalToConstant: 52),
            circleBg.heightAnchor.constraint(equalToConstant: 52),

            emojiLabel.centerXAnchor.constraint(equalTo: circleBg.centerXAnchor),
            emojiLabel.centerYAnchor.constraint(equalTo: circleBg.centerYAnchor),

            namePill.centerXAnchor.constraint(equalTo: centerXAnchor),
            namePill.bottomAnchor.constraint(equalTo: bottomAnchor),
            namePill.widthAnchor.constraint(lessThanOrEqualToConstant: 64),

            nameLabel.leadingAnchor.constraint(equalTo: namePill.leadingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: namePill.trailingAnchor, constant: -6),
            nameLabel.topAnchor.constraint(equalTo: namePill.topAnchor, constant: 1.5),
            nameLabel.bottomAnchor.constraint(equalTo: namePill.bottomAnchor, constant: -1.5)
        ])

        refreshAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setIdentity(name: String, emoji: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        nameLabel.stringValue = trimmedName.isEmpty ? "伴侣" : String(trimmedName.prefix(6))
        emojiLabel.stringValue = emoji.isEmpty ? "✦" : emoji
    }

    func setRingState(_ state: RingState) {
        ringState = state
        refreshAppearance()
    }

    override func layout() {
        super.layout()
        let ringRect = CGRect(x: 2, y: -1, width: 58, height: 58)
        let circlePath = CGPath(ellipseIn: ringRect, transform: nil)
        ringLayer.frame = bounds
        ringLayer.path = circlePath
        pulseLayer.frame = bounds
        pulseLayer.path = circlePath
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        circleBg.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardSurface, for: self)
        circleBg.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.primaryTintBorder, for: self)
        namePill.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardSurface, for: self)
        namePill.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: self)
        nameLabel.textColor = .labelColor

        pulseLayer.removeAllAnimations()
        ringLayer.removeAllAnimations()

        let stroke: NSColor
        var shouldPulse = false
        var shouldBreathe = false

        switch ringState {
        case .idle:
            stroke = .clear
        case .recordingHold:
            stroke = CompanionStudioTheme.emerald
            shouldPulse = true
        case .recordingLocked:
            stroke = CompanionStudioTheme.primary
            shouldPulse = true
        case .refining:
            stroke = CompanionStudioTheme.amber
            shouldBreathe = true
        case .success:
            stroke = CompanionStudioTheme.emerald
        case .error:
            stroke = CompanionStudioTheme.coral
        }

        let cgStroke = CompanionStudioTheme.cgColor(stroke, for: self)
        ringLayer.strokeColor = cgStroke
        pulseLayer.strokeColor = cgStroke
        pulseLayer.opacity = shouldPulse ? 0.75 : 0.0

        if shouldPulse {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.96
            scale.toValue = 1.24
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.72
            fade.toValue = 0.0
            let grp = CAAnimationGroup()
            grp.animations = [scale, fade]
            grp.duration = 1.55
            grp.repeatCount = .infinity
            grp.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            pulseLayer.add(grp, forKey: "capsulePulse")
        } else if shouldBreathe {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.40
            breathe.toValue = 1.0
            breathe.duration = 0.85
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            ringLayer.add(breathe, forKey: "capsuleBreathe")
        }
    }
}

// MARK: - Mini Reactive Wave Indicator for Capsule

@MainActor
final class CapsuleWaveMiniView: NSView {
    private let barCount = 7
    private var barLayers: [CALayer] = []
    private var barColor: NSColor = CompanionStudioTheme.emerald
    private var level: Double = 0.0
    private var active: Bool = false

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        for _ in 0..<barCount {
            let l = CALayer()
            l.cornerRadius = 1.5
            layer?.addSublayer(l)
            barLayers.append(l)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 36),
            heightAnchor.constraint(equalToConstant: 18)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setActive(_ isActive: Bool, color: NSColor) {
        active = isActive
        barColor = color
        updateBars(animated: false)
    }

    func updateLevel(_ newLevel: Double) {
        level = max(0.0, min(1.0, newLevel))
        updateBars(animated: true)
    }

    override func layout() {
        super.layout()
        updateBars(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBars(animated: false)
    }

    private func updateBars(animated: Bool) {
        let barW: CGFloat = 3.0
        let gap: CGFloat = 2.5
        let maxH = max(6.0, bounds.height)
        let now = CACurrentMediaTime() * 11.0
        let cg = CompanionStudioTheme.cgColor(active ? barColor : .tertiaryLabelColor, for: self)

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated { CATransaction.setAnimationDuration(0.07) }
        for (i, lyr) in barLayers.enumerated() {
            lyr.backgroundColor = cg
            let centerW = 1.0 - abs(Double(i) - 3.0) / 3.8
            let osc = 0.55 + 0.45 * sin(now + Double(i) * 0.95)
            let pct: Double = active
                ? max(0.22, min(1.0, 0.24 + level * 0.85 * centerW * osc))
                : 0.22
            let h = max(3.5, (maxH * CGFloat(pct)).rounded())
            let x = CGFloat(i) * (barW + gap)
            let y = (maxH - h) / 2.0
            lyr.frame = CGRect(x: x, y: y, width: barW, height: h)
        }
        CATransaction.commit()
    }
}

// MARK: - Short-Input Dynamic Island Capsule Panel Controller (Scheme B)

/// Non-activating floating Companion Studio pod for Short-Input Dictation:
/// - Bound to `DictationSessionState`, `HotkeyManager`, and `DictationInjector`.
/// - Displays live hold/locked status, 0.1s monospaced timer, live transcript preview, polishing transition,
///   clickable route pills (`打字上屏` / `问宠` / `派活`) synced with `Tab`, `Esc` zero-residue cancel,
///   and a 5-second post-commit `⌘Z` undo countdown bar.
@MainActor
final class VoiceCapsulePanelController: NSObject {
    let panel: OverlayPanel
    private let rootView = NSView()
    private let avatarView = CompanionAvatarMedallionView()
    private let podView = CompanionPodSurfaceView()

    private let statusLabel = NSTextField(labelWithString: "我在听哦 · 按住说话")
    private let timerLabel = NSTextField(labelWithString: "0.0s")
    private let waveView = CapsuleWaveMiniView()
    private let liveTextLabel = NSTextField(wrappingLabelWithString: "")

    private let routeTypePill = StudioPillButton(title: "打字上屏", tone: .subtle, fontSize: 11.0, horizontalPadding: 9, verticalPadding: 3)
    private let routeAskPill = StudioPillButton(title: "问宠", tone: .subtle, fontSize: 11.0, horizontalPadding: 9, verticalPadding: 3)
    private let routeDispatchPill = StudioPillButton(title: "派活", tone: .subtle, fontSize: 11.0, horizontalPadding: 9, verticalPadding: 3)

    private let footerDivider = NSView()
    private let footerStack = NSStackView()
    private let contextHintLabel = NSTextField(labelWithString: "")
    private let commitPill = StudioPillButton(title: "完成提交", tone: .emerald, fontSize: 11.0, horizontalPadding: 9, verticalPadding: 3)
    private let cancelPill = StudioPillButton(title: "零残留取消", keycap: "Esc", tone: .coral, fontSize: 11.0, horizontalPadding: 8, verticalPadding: 3)
    private let undoPill = StudioPillButton(title: "撤回本次上屏 (5s)", keycap: "⌘Z", tone: .amber, fontSize: 11.5, horizontalPadding: 10, verticalPadding: 4)
    private let tabHintPill = NSTextField(labelWithString: "Tab 切去向")

    // Wired callbacks (zero fake buttons)
    var onSelectTarget: ((DictationRouteTarget) -> Void)?
    var onCancelRequested: (() -> Void)?
    var onCommitRequested: (() -> Void)?
    var onUndoRequested: (() -> Void)?

    private var currentState: DictationSessionState = .idle
    private var currentTarget: DictationRouteTarget = .typeAtCursor
    private var currentContextAppName: String = ""
    private var petAnchorFrame: NSRect = .zero
    private var bubblePosition: String = "smart_vertical"
    private var isVisible = false
    private var recordingStartedAt: Date?

    nonisolated(unsafe) private var elapsedTimer: Timer?
    nonisolated(unsafe) private var undoCountdownTimer: Timer?
    nonisolated(unsafe) private var autoHideTimer: Timer?
    nonisolated(unsafe) private var activeSpaceObserver: NSObjectProtocol?
    let spaceReassertScheduler = SpaceReassertScheduler()
    private var visibilityAnimSeq: UInt64 = 0
    var hasPendingSpaceReassert: Bool { spaceReassertScheduler.hasPendingSettle }
    private var undoSecondsLeft: Int = 5

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: 520, height: 124)
        self.panel = OverlayPanel(contentRect: initialRect)
        super.init()
        panel.allowsKeyWindow = false
        panel.level = .statusBar
        panel.alphaValue = 0.0
        panel.orderOut(nil)

        buildViewHierarchy()
        wireButtonActions()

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
        elapsedTimer?.invalidate()
        undoCountdownTimer?.invalidate()
        autoHideTimer?.invalidate()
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
                    isSuppressed: false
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
        guard isVisible else { return }
        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        panel.applyAntiScreenshare(enabled)
    }

    func updateAnchor(petFrame: NSRect) {
        petAnchorFrame = petFrame
        if isVisible {
            repositionPanel()
        }
    }

    func setBubblePosition(_ position: String) {
        bubblePosition = position
        if isVisible {
            repositionPanel()
        }
    }

    /// Computes the dictation capsule frame anchored directly above or below the pet
    /// based on whether the pet sits in the lower or upper half of the screen
    /// (matching `BubblePanelController`'s `smart_vertical` contract).
    nonisolated static func computeAnchoredFrame(
        size: CGSize,
        petFrame: NSRect,
        visibleFrame vf: NSRect,
        bubblePosition: String
    ) -> NSRect {
        let margin: CGFloat = 12.0
        let topClearance: CGFloat = 12.0
        let bottomClearance: CGFloat = 10.0
        let width = min(size.width, max(280.0, vf.width - margin * 2))
        let height = min(size.height, max(100.0, vf.height - margin * 2))

        guard petFrame.width > 0 && petFrame.height > 0 else {
            let fallbackX = (vf.midX - width / 2.0).rounded()
            let fallbackY = (vf.minY + 30.0).rounded()
            return NSRect(
                x: max(vf.minX + margin, min(fallbackX, vf.maxX - width - margin)),
                y: max(vf.minY + margin, min(fallbackY, vf.maxY - height - margin)),
                width: width,
                height: height
            )
        }

        let preferTop: Bool
        switch bubblePosition {
        case "top":
            preferTop = true
        case "bottom":
            preferTop = false
        default:
            // Lower half of screen -> place above pet; upper half -> place below pet
            preferTop = (petFrame.midY <= vf.midY)
        }

        let rawX = petFrame.midX - width / 2.0
        let originX = min(max(rawX, vf.minX + margin), vf.maxX - width - margin).rounded()

        let originY: CGFloat
        if preferTop {
            let aboveY = petFrame.maxY + topClearance
            if aboveY + height <= vf.maxY - margin {
                originY = aboveY.rounded()
            } else {
                originY = max(vf.minY + margin, petFrame.minY - height - bottomClearance).rounded()
            }
        } else {
            let belowY = petFrame.minY - height - bottomClearance
            if belowY >= vf.minY + margin {
                originY = belowY.rounded()
            } else {
                originY = min(vf.maxY - height - margin, petFrame.maxY + topClearance).rounded()
            }
        }

        return NSRect(x: originX, y: originY, width: width, height: height)
    }

    func setCharacterIdentity(selfName: String, emoji: String?) {
        avatarView.setIdentity(name: selfName, emoji: emoji ?? "✦")
    }

    func updateForegroundAppHint(_ appName: String) {
        currentContextAppName = appName
        updateContextHint()
    }

    func updateAudioLevel(_ level: Double) {
        guard case .recording = currentState else { return }
        waveView.updateLevel(level)
    }

    func updateState(_ state: DictationSessionState, contextApp: String? = nil) {
        if let app = contextApp {
            currentContextAppName = app
        }
        let prevState = currentState
        currentState = state
        autoHideTimer?.invalidate()
        autoHideTimer = nil

        switch state {
        case .idle:
            stopElapsedTimer()
            stopUndoTimer()
            hide()

        case let .recording(locked, target, draft):
            stopUndoTimer()
            currentTarget = target
            if case .recording = prevState {
                // Keep existing timer running
            } else {
                recordingStartedAt = Date()
                startElapsedTimer()
            }
            avatarView.setRingState(locked ? .recordingLocked : .recordingHold)
            podView.borderColor = locked ? CompanionStudioTheme.primaryTintBorder : CompanionStudioTheme.emeraldTintBorder
            waveView.isHidden = false
            waveView.setActive(true, color: locked ? CompanionStudioTheme.primary : CompanionStudioTheme.emerald)
            statusLabel.stringValue = locked
                ? "已锁定长口述 · 再按右⌥完成"
                : "正在聆听 · 松手上屏"
            statusLabel.textColor = .labelColor
            if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                liveTextLabel.stringValue = target == .typeAtCursor
                    ? "请直接说话，松手后自动润色填入光标处（按 Tab 可切去向）"
                    : "请直接说话，松手后立即提交至「\(target.label)」…"
                liveTextLabel.textColor = .secondaryLabelColor
            } else {
                liveTextLabel.stringValue = draft
                liveTextLabel.textColor = .labelColor
            }
            setRoutePillsVisible(true)
            syncRoutePillHighlight(target)
            commitPill.isHidden = !locked
            cancelPill.isHidden = false
            undoPill.isHidden = true
            tabHintPill.isHidden = false
            updateContextHint()
            showOrReposition(animatePop: !isVisible)

        case let .refining(draft, target):
            stopElapsedTimer()
            stopUndoTimer()
            currentTarget = target
            avatarView.setRingState(.refining)
            podView.borderColor = CompanionStudioTheme.amberTintBorder
            waveView.setActive(false, color: CompanionStudioTheme.amber)
            statusLabel.stringValue = "正在润色与专词纠错…"
            statusLabel.textColor = CompanionStudioTheme.amber
            let cleaned = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            liveTextLabel.stringValue = cleaned.isEmpty
                ? "✨ 正在本地精转并清理口癖…"
                : "✨ 润色中：\(cleaned)"
            liveTextLabel.textColor = .labelColor
            setRoutePillsVisible(true)
            syncRoutePillHighlight(target)
            commitPill.isHidden = true
            cancelPill.isHidden = true
            undoPill.isHidden = true
            tabHintPill.isHidden = true
            contextHintLabel.stringValue = "原子提交准备中 · 去向：\(target.label)"
            showOrReposition(animatePop: !isVisible)

        case let .injected(entry):
            stopElapsedTimer()
            currentTarget = entry.target
            avatarView.setRingState(.success)
            podView.borderColor = CompanionStudioTheme.emeraldTintBorder
            waveView.isHidden = true
            let degTag = entry.degraded ? "（离线草稿）" : ""
            statusLabel.stringValue = "已原子上屏\(degTag) ✓"
            statusLabel.textColor = CompanionStudioTheme.emerald
            liveTextLabel.stringValue = entry.text
            liveTextLabel.textColor = .labelColor
            setRoutePillsVisible(false)
            commitPill.isHidden = true
            cancelPill.isHidden = true
            tabHintPill.isHidden = true
            undoPill.isHidden = false
            let appSuffix = entry.activeApp.isEmpty ? "" : " · \(entry.activeApp)"
            contextHintLabel.stringValue = "支持 5s 内一键撤回\(appSuffix)"
            startUndoCountdown(seconds: 5)
            showOrReposition(animatePop: !isVisible)

        case .cancelled:
            stopElapsedTimer()
            stopUndoTimer()
            avatarView.setRingState(.idle)
            podView.borderColor = CompanionStudioTheme.cardBorder
            waveView.isHidden = true
            statusLabel.stringValue = "已按 Esc 取消 · 光标处零残留"
            statusLabel.textColor = .secondaryLabelColor
            liveTextLabel.stringValue = "刚才那句已作废，随时可重新按住右⌥说话。"
            liveTextLabel.textColor = .secondaryLabelColor
            setRoutePillsVisible(false)
            commitPill.isHidden = true
            cancelPill.isHidden = true
            undoPill.isHidden = true
            tabHintPill.isHidden = true
            contextHintLabel.stringValue = "0 chars committed"
            showOrReposition(animatePop: !isVisible)
            scheduleAutoHide(after: 1.7)

        case let .blocked(reason):
            stopElapsedTimer()
            stopUndoTimer()
            avatarView.setRingState(.error)
            podView.borderColor = CompanionStudioTheme.amberTintBorder
            waveView.isHidden = true
            statusLabel.stringValue = "隐私安全保护 · 已跳过上屏"
            statusLabel.textColor = CompanionStudioTheme.amber
            liveTextLabel.stringValue = reason
            liveTextLabel.textColor = .labelColor
            setRoutePillsVisible(false)
            commitPill.isHidden = true
            cancelPill.isHidden = true
            undoPill.isHidden = true
            tabHintPill.isHidden = true
            contextHintLabel.stringValue = "密码框与敏感安全应用绝不注入"
            showOrReposition(animatePop: !isVisible)
            scheduleAutoHide(after: 3.0)

        case let .error(message):
            stopElapsedTimer()
            stopUndoTimer()
            avatarView.setRingState(.error)
            podView.borderColor = CompanionStudioTheme.coralTintBorder
            waveView.isHidden = true
            statusLabel.stringValue = "短输入未完成"
            statusLabel.textColor = CompanionStudioTheme.coral
            liveTextLabel.stringValue = message
            liveTextLabel.textColor = .labelColor
            setRoutePillsVisible(false)
            commitPill.isHidden = true
            cancelPill.isHidden = true
            undoPill.isHidden = true
            tabHintPill.isHidden = true
            contextHintLabel.stringValue = "可重新按住右⌥重试"
            showOrReposition(animatePop: !isVisible)
            scheduleAutoHide(after: 3.0)
        }
    }

    func hide() {
        spaceReassertScheduler.cancel()
        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        stopElapsedTimer()
        stopUndoTimer()
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        guard isVisible else {
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            return
        }
        isVisible = false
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

    // MARK: - View Construction

    private func buildViewHierarchy() {
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor.clear.cgColor
        rootView.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView = rootView

        podView.translatesAutoresizingMaskIntoConstraints = false

        let mainHStack = NSStackView(views: [avatarView, podView])
        mainHStack.orientation = .horizontal
        mainHStack.alignment = .top
        mainHStack.spacing = 6
        mainHStack.translatesAutoresizingMaskIntoConstraints = false
        rootView.addSubview(mainHStack)

        NSLayoutConstraint.activate([
            mainHStack.leadingAnchor.constraint(equalTo: rootView.leadingAnchor, constant: 18),
            mainHStack.trailingAnchor.constraint(equalTo: rootView.trailingAnchor, constant: -18),
            mainHStack.topAnchor.constraint(equalTo: rootView.topAnchor, constant: 14),
            mainHStack.bottomAnchor.constraint(equalTo: rootView.bottomAnchor, constant: -18),
            podView.widthAnchor.constraint(equalToConstant: 446)
        ])

        // Top Header Row inside Pod: Wave + Status + Timer | Route Pills
        statusLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        statusLabel.textColor = .labelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        timerLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        timerLabel.textColor = .secondaryLabelColor
        timerLabel.translatesAutoresizingMaskIntoConstraints = false

        let leftStatus = NSStackView(views: [waveView, statusLabel, timerLabel])
        leftStatus.orientation = .horizontal
        leftStatus.alignment = .centerY
        leftStatus.spacing = 7
        leftStatus.translatesAutoresizingMaskIntoConstraints = false

        let pillsRow = NSStackView(views: [routeTypePill, routeAskPill, routeDispatchPill])
        pillsRow.orientation = .horizontal
        pillsRow.alignment = .centerY
        pillsRow.spacing = 4
        pillsRow.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [leftStatus, spacer, pillsRow])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Live transcript preview
        liveTextLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        liveTextLabel.textColor = .labelColor
        liveTextLabel.maximumNumberOfLines = 4
        liveTextLabel.lineBreakMode = .byWordWrapping
        liveTextLabel.preferredMaxLayoutWidth = 412
        liveTextLabel.translatesAutoresizingMaskIntoConstraints = false

        // Divider + Footer micro-bar
        footerDivider.wantsLayer = true
        footerDivider.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: footerDivider)
        footerDivider.translatesAutoresizingMaskIntoConstraints = false

        contextHintLabel.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        contextHintLabel.textColor = .secondaryLabelColor
        contextHintLabel.lineBreakMode = .byTruncatingTail
        contextHintLabel.translatesAutoresizingMaskIntoConstraints = false

        tabHintPill.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        tabHintPill.textColor = .tertiaryLabelColor
        tabHintPill.translatesAutoresizingMaskIntoConstraints = false

        let footerSpacer = NSView()
        footerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 6
        footerStack.translatesAutoresizingMaskIntoConstraints = false
        footerStack.addArrangedSubview(contextHintLabel)
        footerStack.addArrangedSubview(footerSpacer)
        footerStack.addArrangedSubview(tabHintPill)
        footerStack.addArrangedSubview(undoPill)
        footerStack.addArrangedSubview(commitPill)
        footerStack.addArrangedSubview(cancelPill)
        undoPill.isHidden = true
        commitPill.isHidden = true

        let bodyStack = NSStackView(views: [headerRow, liveTextLabel, footerDivider, footerStack])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = 9
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        podView.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: podView.bodyView.leadingAnchor, constant: 16),
            bodyStack.trailingAnchor.constraint(equalTo: podView.bodyView.trailingAnchor, constant: -16),
            bodyStack.topAnchor.constraint(equalTo: podView.bodyView.topAnchor, constant: 13),
            bodyStack.bottomAnchor.constraint(equalTo: podView.bodyView.bottomAnchor, constant: -12),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            liveTextLabel.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            footerDivider.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            footerDivider.heightAnchor.constraint(equalToConstant: 0.75),
            footerStack.widthAnchor.constraint(equalTo: bodyStack.widthAnchor)
        ])
    }

    private func wireButtonActions() {
        routeTypePill.onClick = { [weak self] in
            self?.onSelectTarget?(.typeAtCursor)
        }
        routeAskPill.onClick = { [weak self] in
            self?.onSelectTarget?(.askPet)
        }
        routeDispatchPill.onClick = { [weak self] in
            self?.onSelectTarget?(.dispatch)
        }
        cancelPill.onClick = { [weak self] in
            self?.onCancelRequested?()
        }
        commitPill.onClick = { [weak self] in
            self?.onCommitRequested?()
        }
        undoPill.onClick = { [weak self] in
            self?.stopUndoTimer()
            self?.onUndoRequested?()
        }
    }

    private func setRoutePillsVisible(_ visible: Bool) {
        routeTypePill.isHidden = !visible
        routeAskPill.isHidden = !visible
        routeDispatchPill.isHidden = !visible
    }

    private func syncRoutePillHighlight(_ target: DictationRouteTarget) {
        routeTypePill.isSelectedPill = (target == .typeAtCursor)
        routeAskPill.isSelectedPill = (target == .askPet)
        routeDispatchPill.isSelectedPill = (target == .dispatch)
    }

    private func updateContextHint() {
        if currentTarget == .typeAtCursor {
            contextHintLabel.stringValue = currentContextAppName.isEmpty
                ? "焦点上下文就绪 · 原子上屏保护"
                : "焦点窗口：\(currentContextAppName)"
        } else {
            contextHintLabel.stringValue = "当前去向：\(currentTarget.label)"
        }
    }

    // MARK: - Timers & Positioning

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        timerLabel.stringValue = "0.0s"
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, let start = self.recordingStartedAt else { return }
                let sec = max(0.0, Date().timeIntervalSince(start))
                self.timerLabel.stringValue = String(format: "%.1fs", sec)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func startUndoCountdown(seconds: Int) {
        stopUndoTimer()
        undoSecondsLeft = seconds
        undoPill.setTitle("撤回本次上屏 (\(undoSecondsLeft)s)")
        undoCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.undoSecondsLeft -= 1
                if self.undoSecondsLeft <= 0 {
                    self.stopUndoTimer()
                    self.hide()
                } else {
                    self.undoPill.setTitle("撤回本次上屏 (\(self.undoSecondsLeft)s)")
                }
            }
        }
    }

    private func stopUndoTimer() {
        undoCountdownTimer?.invalidate()
        undoCountdownTimer = nil
    }

    private func scheduleAutoHide(after seconds: TimeInterval) {
        autoHideTimer?.invalidate()
        autoHideTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hide()
            }
        }
    }

    private func repositionPanel() {
        rootView.layoutSubtreeIfNeeded()
        let fit = rootView.fittingSize
        let width = max(520, ceil(fit.width))
        let height = max(112, min(260, ceil(fit.height)))

        let screen: NSScreen?
        if petAnchorFrame.width > 0 && petAnchorFrame.height > 0 {
            let center = NSPoint(x: petAnchorFrame.midX, y: petAnchorFrame.midY)
            screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        } else {
            let mouse = NSEvent.mouseLocation
            screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main
        }
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetFrame = Self.computeAnchoredFrame(
            size: CGSize(width: width, height: height),
            petFrame: petAnchorFrame,
            visibleFrame: vf,
            bubblePosition: bubblePosition
        )

        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func showOrReposition(animatePop: Bool) {
        footerDivider.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: footerDivider)
        podView.refreshAppearance()

        repositionPanel()

        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }

        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        if !isVisible {
            isVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.0
                panel.animator().alphaValue = 0.0
            }
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = animatePop ? 0.22 : 0.14
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().alphaValue = 1.0
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self = self,
                          self.isVisible,
                          self.visibilityAnimSeq == seq else { return }
                    self.panel.alphaValue = 1.0
                }
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.0
                panel.animator().alphaValue = 1.0
            }
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
    }
}
