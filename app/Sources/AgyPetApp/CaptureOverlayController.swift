import Foundation
import AppKit
import QuartzCore
@preconcurrency import AVFoundation

// MARK: - Overlay Protocol (for headless unit testing)

@MainActor
protocol CaptureOverlayControlling: AnyObject {
    var onSystemInterrupt: ((String) -> Void)? { get set }
    var isAnyOverlayVisible: Bool { get }
    var activeWindowNumbers: [Int] { get }

    func applyAntiScreenshare(_ enabled: Bool)
    func updatePetAnchor(petFrame: NSRect)

    func showConfirmationStrip(
        tip: String,
        timeoutSec: TimeInterval,
        onCamera: @escaping () -> Void,
        onScreen: @escaping () -> Void,
        onTextOnly: @escaping () -> Void,
        onCancel: @escaping () -> Void
    )

    func showPermissionGuide(
        source: CaptureSource,
        message: String,
        primaryActionTitle: String?,
        showOpenSettings: Bool,
        timeoutSec: TimeInterval,
        onPrimaryAction: (() -> Void)?,
        onOpenSettings: @escaping () -> Void,
        onTextOnly: @escaping () -> Void,
        onCancel: @escaping () -> Void
    )

    func showCameraViewfinder(
        previewLayer: AVCaptureVideoPreviewLayer?,
        framingTip: String,
        statusMessage: String,
        timeoutSec: TimeInterval,
        onStartCountdown: @escaping () -> Void,
        onSnapNow: @escaping () -> Void,
        onResetCountdown: @escaping () -> Void,
        onCancel: @escaping () -> Void
    )
    func setCameraCountdownActive(_ active: Bool)
    func updateCameraCountdown(_ seconds: Int?)
    func updateCameraStatus(_ text: String)

    func showCameraPhotoReview(
        image: NSImage?,
        infoText: String,
        timeoutSec: TimeInterval,
        onConfirmSend: @escaping () -> Void,
        onRetake: @escaping () -> Void,
        onCancel: @escaping () -> Void
    )

    func showScreenHighlight(
        display: DisplayDescriptor,
        tip: String,
        durationSec: TimeInterval,
        canSwitchDisplay: Bool,
        onCaptureNow: @escaping () -> Void,
        onSwitchDisplay: @escaping () -> Void,
        onStartCrop: @escaping () -> Void,
        onCancel: @escaping () -> Void
    )

    func showScreenPicker(
        displays: [DisplayDescriptor],
        thumbnails: [CGDirectDisplayID: CGImage],
        sensitiveDisplayIDs: Set<CGDirectDisplayID>,
        tip: String,
        timeoutSec: TimeInterval,
        onSelectDisplay: @escaping (CGDirectDisplayID) -> Void,
        onStartCrop: @escaping (CGDirectDisplayID) -> Void,
        onCancel: @escaping () -> Void
    )

    func showFreezeCrop(
        display: DisplayDescriptor,
        frozenImage: CGImage,
        tip: String,
        onCropComplete: @escaping (CGRect) -> Void,
        onCancel: @escaping () -> Void
    )

    func showRetakeStrip(
        thumbnail: NSImage?,
        source: CaptureSource,
        infoText: String,
        durationSec: TimeInterval,
        onSendNow: @escaping () -> Void,
        onRetake: @escaping () -> Void,
        onCancel: @escaping () -> Void
    )

    func hideAll()
}

// MARK: - Native High-Contrast HUD Building Blocks

private final class HUDPlateView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = CaptureConstants.hudBackgroundColor.cgColor
        layer?.cornerRadius = 14
        layer?.borderWidth = 1
        layer?.borderColor = CaptureConstants.hudBorderColor.cgColor
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }
}

private final class HUDButton: NSButton {
    private let onClick: () -> Void
    private let style: Style

    init(title: String, style: Style = .secondary, fontSize: CGFloat = 12, onClick: @escaping () -> Void) {
        self.onClick = onClick
        self.style = style
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        wantsLayer = true
        font = .systemFont(ofSize: fontSize, weight: .semibold)
        focusRingType = .none
        target = self
        action = #selector(handlePress)
        layer?.cornerRadius = 8
        layer?.masksToBounds = true

        switch style {
        case .primary:
            layer?.backgroundColor = CaptureConstants.hudAccentFillColor.cgColor
            layer?.borderWidth = 0
        case .danger:
            layer?.backgroundColor = NSColor(calibratedRed: 0.45, green: 0.14, blue: 0.16, alpha: 0.92).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = CaptureConstants.hudDangerColor.withAlphaComponent(0.55).cgColor
        case .ghost:
            layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.08).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.12).cgColor
        case .secondary:
            layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.14).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.18).cgColor
        }
        setTitleText(title)
    }

    func setTitleText(_ newTitle: String) {
        self.title = newTitle
        let fg: NSColor = (style == .ghost) ? CaptureConstants.hudSecondaryTextColor : CaptureConstants.hudTextColor
        attributedTitle = NSAttributedString(
            string: newTitle,
            attributes: [
                .foregroundColor: fg,
                .font: font ?? .systemFont(ofSize: 12, weight: .semibold)
            ]
        )
        invalidateIntrinsicContentSize()
    }

    enum Style {
        case primary
        case secondary
        case ghost
        case danger
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: max(56, base.width + 20), height: max(28, base.height + 10))
    }

    @objc private func handlePress() {
        onClick()
    }
}

private final class HUDProgressBar: NSView {
    private let fillLayer = CALayer()

    init(color: NSColor = CaptureConstants.hudAccentColor) {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 3))
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.12).cgColor
        layer?.cornerRadius = 1.5
        layer?.masksToBounds = true

        fillLayer.backgroundColor = color.cgColor
        fillLayer.anchorPoint = CGPoint(x: 0, y: 0.5)
        fillLayer.position = CGPoint(x: 0, y: 1.5)
        fillLayer.bounds = CGRect(x: 0, y: 0, width: 100, height: 3)
        layer?.addSublayer(fillLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.position = CGPoint(x: 0, y: bounds.height * 0.5)
        fillLayer.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        CATransaction.commit()
    }

    func startCountdown(duration: TimeInterval) {
        fillLayer.removeAllAnimations()
        guard duration > 0.05 else { return }
        let anim = CABasicAnimation(keyPath: "transform.scale.x")
        anim.fromValue = 1.0
        anim.toValue = 0.0
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        fillLayer.add(anim, forKey: "hud_countdown")
    }

    func stop() {
        fillLayer.removeAllAnimations()
    }
}

@MainActor
private func makeHUDLabel(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .medium, color: NSColor = CaptureConstants.hudTextColor, lines: Int = 2) -> NSTextField {
    let tf = NSTextField(labelWithString: text)
    tf.font = .systemFont(ofSize: size, weight: weight)
    tf.textColor = color
    tf.backgroundColor = .clear
    tf.isBezeled = false
    tf.isEditable = false
    tf.isSelectable = false
    tf.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
    tf.maximumNumberOfLines = lines
    return tf
}

// MARK: - Camera Preview Host View (Keeps AVCaptureVideoPreviewLayer Centered & Sized)

private final class CameraPreviewHostView: NSView {
    weak var previewLayer: AVCaptureVideoPreviewLayer?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.06, alpha: 1.0).cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func attachPreviewLayer(_ previewLayer: AVCaptureVideoPreviewLayer) {
        self.previewLayer?.removeFromSuperlayer()
        self.previewLayer = previewLayer
        previewLayer.videoGravity = .resizeAspectFill
        previewLayer.frame = bounds
        layer?.insertSublayer(previewLayer, at: 0)
    }

    override func layout() {
        super.layout()
        guard let previewLayer = previewLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        previewLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Scrollable Fit / 1:1 Photo Preview View (Zero NSImageView Intrinsic Size Blow-Up)

private final class PhotoDrawView: NSView {
    var image: NSImage?
    var isActualSize: Bool = false
    var onClickToggle: (() -> Void)?
    private var mouseDownPoint: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: isActualSize ? .openHand : .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let image = image, image.size.width > 0, image.size.height > 0 else { return }

        let targetRect: NSRect
        if isActualSize {
            let drawW = image.size.width
            let drawH = image.size.height
            targetRect = NSRect(
                x: round((bounds.width - drawW) * 0.5),
                y: round((bounds.height - drawH) * 0.5),
                width: drawW,
                height: drawH
            )
        } else {
            let avail = bounds.insetBy(dx: 8, dy: 8)
            guard avail.width > 4, avail.height > 4 else { return }
            let scale = min(avail.width / image.size.width, avail.height / image.size.height)
            let drawW = image.size.width * scale
            let drawH = image.size.height * scale
            targetRect = NSRect(
                x: round(avail.midX - drawW * 0.5),
                y: round(avail.midY - drawH * 0.5),
                width: drawW,
                height: drawH
            )
        }

        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: 1.0)
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = mouseDownPoint else { return }
        mouseDownPoint = nil
        let end = convert(event.locationInWindow, from: nil)
        let dist = hypot(end.x - start.x, end.y - start.y)
        if dist < 6 {
            onClickToggle?()
        }
    }
}

private final class PhotoZoomPreviewView: NSView {
    private let scrollView = NSScrollView()
    private let drawView = PhotoDrawView()
    private(set) var isActualSize: Bool = false
    var onZoomModeChanged: ((Bool) -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    init(frame frameRect: NSRect, image: NSImage?) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.03, green: 0.04, blue: 0.06, alpha: 1.0).cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = CaptureConstants.hudBorderColor.cgColor
        layer?.masksToBounds = true

        drawView.image = image
        drawView.onClickToggle = { [weak self] in
            self?.toggleZoomMode()
        }

        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.documentView = drawView
        addSubview(scrollView)
        updateDocumentLayout(centerScroll: true)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func layout() {
        super.layout()
        updateDocumentLayout(centerScroll: !isActualSize)
    }

    func toggleZoomMode() {
        setActualSize(!isActualSize)
    }

    func setActualSize(_ actual: Bool) {
        isActualSize = actual
        drawView.isActualSize = actual
        updateDocumentLayout(centerScroll: true)
        window?.invalidateCursorRects(for: drawView)
        onZoomModeChanged?(actual)
    }

    private func updateDocumentLayout(centerScroll: Bool) {
        let clipSize = scrollView.contentView.bounds.size
        guard clipSize.width > 4, clipSize.height > 4 else { return }

        let targetSize: NSSize
        if isActualSize, let imgSize = drawView.image?.size, imgSize.width > 0, imgSize.height > 0 {
            targetSize = NSSize(
                width: max(clipSize.width, ceil(imgSize.width)),
                height: max(clipSize.height, ceil(imgSize.height))
            )
        } else {
            targetSize = clipSize
        }

        drawView.frame = NSRect(origin: .zero, size: targetSize)
        drawView.needsDisplay = true

        if centerScroll {
            let scrollX = max(0, (targetSize.width - clipSize.width) * 0.5)
            let scrollY = max(0, (targetSize.height - clipSize.height) * 0.5)
            scrollView.contentView.scroll(to: NSPoint(x: scrollX, y: scrollY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}

// MARK: - Camera Framing Guide Overlay

private final class FramingGuideView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let inset = bounds.insetBy(dx: 22, dy: 18)
        let len: CGFloat = 18
        let path = NSBezierPath()
        path.lineWidth = 2.5
        path.lineCapStyle = .round

        // Top-left
        path.move(to: NSPoint(x: inset.minX, y: inset.maxY - len))
        path.line(to: NSPoint(x: inset.minX, y: inset.maxY))
        path.line(to: NSPoint(x: inset.minX + len, y: inset.maxY))
        // Top-right
        path.move(to: NSPoint(x: inset.maxX - len, y: inset.maxY))
        path.line(to: NSPoint(x: inset.maxX, y: inset.maxY))
        path.line(to: NSPoint(x: inset.maxX, y: inset.maxY - len))
        // Bottom-left
        path.move(to: NSPoint(x: inset.minX, y: inset.minY + len))
        path.line(to: NSPoint(x: inset.minX, y: inset.minY))
        path.line(to: NSPoint(x: inset.minX + len, y: inset.minY))
        // Bottom-right
        path.move(to: NSPoint(x: inset.maxX - len, y: inset.minY))
        path.line(to: NSPoint(x: inset.maxX, y: inset.minY))
        path.line(to: NSPoint(x: inset.maxX, y: inset.minY + len))

        CaptureConstants.hudTextColor.withAlphaComponent(0.75).setStroke()
        path.stroke()
    }
}

// MARK: - Full-Screen Screen Highlight Border View (Click-through except HUD pill)

private final class ScreenHighlightBorderView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderColor = CaptureConstants.hudAccentColor.withAlphaComponent(0.9).cgColor
        layer?.borderWidth = 5
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

// MARK: - Frozen-Frame Drag Crop View

private final class FreezeCropCanvasView: NSView {
    private let frozenImage: CGImage
    private let tip: String
    private let onCropComplete: (CGRect) -> Void
    private let onCancel: () -> Void

    private var dragStart: NSPoint?
    private var selectionRect: NSRect = .zero
    private let dimLabel = NSTextField(labelWithString: "")

    init(
        frame: NSRect,
        frozenImage: CGImage,
        tip: String,
        onCropComplete: @escaping (CGRect) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.frozenImage = frozenImage
        self.tip = tip
        self.onCropComplete = onCropComplete
        self.onCancel = onCancel
        super.init(frame: frame)
        wantsLayer = true
        setupHintUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override var acceptsFirstResponder: Bool { true }

    private func setupHintUI() {
        let banner = HUDPlateView(frame: .zero)
        let label = makeHUDLabel("\(tip) · 拖拽框选区域 · Esc 取消", size: 13, weight: .semibold, lines: 1)
        let cancelBtn = HUDButton(title: "取消 Esc", style: .ghost, fontSize: 12) { [weak self] in
            self?.onCancel()
        }
        let stack = NSStackView(views: [label, cancelBtn])
        stack.orientation = .horizontal
        stack.spacing = 12
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        banner.addSubview(stack)
        banner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(banner)

        dimLabel.isHidden = true
        dimLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        dimLabel.textColor = CaptureConstants.hudTextColor
        dimLabel.backgroundColor = CaptureConstants.hudBackgroundColor
        dimLabel.drawsBackground = true
        dimLabel.isBezeled = false
        dimLabel.isEditable = false
        dimLabel.alignment = .center
        dimLabel.wantsLayer = true
        dimLabel.layer?.cornerRadius = 6
        dimLabel.layer?.borderWidth = 1
        dimLabel.layer?.borderColor = CaptureConstants.hudBorderColor.cgColor

        addSubview(dimLabel)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: banner.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: banner.trailingAnchor),
            stack.topAnchor.constraint(equalTo: banner.topAnchor),
            stack.bottomAnchor.constraint(equalTo: banner.bottomAnchor),
            banner.centerXAnchor.constraint(equalTo: centerXAnchor),
            banner.topAnchor.constraint(equalTo: topAnchor, constant: 24)
        ])
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // Draw frozen screenshot full-bleed
        ctx.draw(frozenImage, in: bounds)

        // Dim outside selection area
        ctx.setFillColor(NSColor(calibratedWhite: 0.0, alpha: 0.42).cgColor)
        if selectionRect.width >= 1 && selectionRect.height >= 1 {
            let path = CGMutablePath()
            path.addRect(bounds)
            path.addRect(selectionRect)
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)

            ctx.setStrokeColor(CaptureConstants.hudAccentColor.cgColor)
            ctx.setLineWidth(2.0)
            ctx.stroke(selectionRect)
        } else {
            ctx.fill(bounds)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        dragStart = pt
        selectionRect = .zero
        dimLabel.isHidden = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let cur = convert(event.locationInWindow, from: nil)
        let rect = NSRect(
            x: min(start.x, cur.x),
            y: min(start.y, cur.y),
            width: abs(cur.x - start.x),
            height: abs(cur.y - start.y)
        ).intersection(bounds)
        selectionRect = rect

        if rect.width >= 2 && rect.height >= 2 {
            dimLabel.stringValue = " \(Int(round(rect.width))) × \(Int(round(rect.height))) "
            dimLabel.sizeToFit()
            let labelSize = NSSize(width: dimLabel.frame.width + 8, height: 22)
            let lx = max(8, min(bounds.width - labelSize.width - 8, rect.midX - labelSize.width * 0.5))
            let ly = (rect.minY > 34) ? (rect.minY - 28) : min(bounds.height - 30, rect.maxY + 6)
            dimLabel.frame = NSRect(origin: NSPoint(x: lx, y: ly), size: labelSize)
            dimLabel.isHidden = false
        } else {
            dimLabel.isHidden = true
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { dragStart = nil }
        let rect = selectionRect
        // Tiny drag < 16px automatically clears selection and dimension badge without completing
        guard rect.width >= CaptureConstants.minCropDimensionPx,
              rect.height >= CaptureConstants.minCropDimensionPx else {
            selectionRect = .zero
            dimLabel.isHidden = true
            needsDisplay = true
            return
        }
        let localTopLeft = CaptureGeometry.viewLocalToDisplayLocalTopLeft(rect, displaySizePoints: bounds.size)
        onCropComplete(localTopLeft)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onCancel()
            return
        }
        // Ignore Space/R while cropping so old screen is never accidentally captured
        if event.keyCode == 49 {
            return
        }
        super.keyDown(with: event)
    }
}

// MARK: - CaptureOverlayController

@MainActor
final class CaptureOverlayController: CaptureOverlayControlling {
    var onSystemInterrupt: ((String) -> Void)?

    private var antiScreenshareEnabled = false
    private var petAnchorFrame: NSRect?

    private(set) var hudPanel: OverlayPanel?
    private var highlightBorderPanel: OverlayPanel?
    private var cropPanel: OverlayPanel?

    private var activeProgressBar: HUDProgressBar?
    private var cameraPreviewLayer: AVCaptureVideoPreviewLayer?
    private var cameraCountdownLabel: NSTextField?
    private var cameraStatusLabel: NSTextField?
    private var cameraReadyButtonsRow: NSStackView?
    private var cameraCountdownButtonsRow: NSStackView?

    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var appObservers: [NSObjectProtocol] = []

    var isAnyOverlayVisible: Bool {
        (hudPanel?.isVisible ?? false) || (highlightBorderPanel?.isVisible ?? false) || (cropPanel?.isVisible ?? false)
    }

    var activeWindowNumbers: [Int] {
        [hudPanel, highlightBorderPanel, cropPanel].compactMap { panel in
            guard let panel = panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
            return panel.windowNumber
        }
    }

    init() {
        registerSystemObservers()
    }

    deinit {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        let appCenter = NotificationCenter.default
        for obs in appObservers {
            appCenter.removeObserver(obs)
        }
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        antiScreenshareEnabled = enabled
        hudPanel?.applyAntiScreenshare(enabled)
        highlightBorderPanel?.applyAntiScreenshare(enabled)
        cropPanel?.applyAntiScreenshare(enabled)
    }

    func updatePetAnchor(petFrame: NSRect) {
        petAnchorFrame = petFrame
    }

    // MARK: - 1. Confirmation Strip (6s)

    func showConfirmationStrip(
        tip: String,
        timeoutSec: TimeInterval,
        onCamera: @escaping () -> Void,
        onScreen: @escaping () -> Void,
        onTextOnly: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()
        guard let screen = CaptureGeometry.focusedScreen(for: petAnchorFrame) else { return }

        let size = NSSize(width: 380, height: 108)
        let frame = CaptureGeometry.hudOriginNearPet(size: size, petFrame: petAnchorFrame, on: screen)
        let panel = makeHUDPanel(frame: frame)

        let plate = HUDPlateView(frame: NSRect(origin: .zero, size: size))
        let titleLabel = makeHUDLabel(tip, size: 13, weight: .semibold, lines: 2)
        let closeBtn = HUDButton(title: "×", style: .ghost, fontSize: 13, onClick: onCancel)
        let header = NSStackView(views: [titleLabel, closeBtn])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.distribution = .fill
        header.spacing = 8

        let camBtn = HUDButton(title: "拍照", style: .primary, onClick: onCamera)
        let scrBtn = HUDButton(title: "截屏", style: .secondary, onClick: onScreen)
        let txtBtn = HUDButton(title: "仅文字", style: .ghost, onClick: onTextOnly)
        let buttons = NSStackView(views: [camBtn, scrBtn, txtBtn])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.distribution = .fillEqually

        let progress = HUDProgressBar()
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let root = NSStackView(views: [header, buttons, progress])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        plate.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            root.topAnchor.constraint(equalTo: plate.topAnchor),
            root.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            header.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            buttons.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            progress.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            closeBtn.widthAnchor.constraint(equalToConstant: 32)
        ])

        panel.contentView = plate
        panel.orderFrontRegardless()
        hudPanel = panel
        activeProgressBar = progress
        progress.startCountdown(duration: timeoutSec)
    }

    // MARK: - TCC Permission Guide (Lazy Camera / Screen Prompt)

    func showPermissionGuide(
        source: CaptureSource,
        message: String,
        primaryActionTitle: String?,
        showOpenSettings: Bool,
        timeoutSec: TimeInterval,
        onPrimaryAction: (() -> Void)?,
        onOpenSettings: @escaping () -> Void,
        onTextOnly: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()
        guard let screen = CaptureGeometry.focusedScreen(for: petAnchorFrame) else { return }

        let size = NSSize(width: 390, height: 136)
        let frame = CaptureGeometry.hudOriginNearPet(size: size, petFrame: petAnchorFrame, on: screen)
        let panel = makeHUDPanel(frame: frame)

        let plate = HUDPlateView(frame: NSRect(origin: .zero, size: size))
        let badgeText = source == .camera ? "需要摄像头权限" : "需要屏幕录制权限"
        let badge = makeHUDLabel(badgeText, size: 13, weight: .bold, color: CaptureConstants.hudWarningColor, lines: 1)
        let closeBtn = HUDButton(title: "×", style: .ghost, fontSize: 13, onClick: onCancel)
        let header = NSStackView(views: [badge, NSView(), closeBtn])
        header.orientation = .horizontal
        header.alignment = .centerY

        let msgLabel = makeHUDLabel(message, size: 12, weight: .regular, color: CaptureConstants.hudSecondaryTextColor, lines: 3)

        var actionViews: [NSView] = []
        if let primaryTitle = primaryActionTitle, let onPrimary = onPrimaryAction {
            actionViews.append(HUDButton(title: primaryTitle, style: .primary, onClick: onPrimary))
        }
        if showOpenSettings {
            actionViews.append(HUDButton(title: "打开系统设置", style: .secondary, onClick: onOpenSettings))
        }
        actionViews.append(HUDButton(title: "改用文字", style: .ghost, onClick: onTextOnly))
        let actions = NSStackView(views: actionViews)
        actions.orientation = .horizontal
        actions.spacing = 8

        let progress = HUDProgressBar(color: CaptureConstants.hudWarningColor)
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let root = NSStackView(views: [header, msgLabel, actions, progress])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 9
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        plate.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            root.topAnchor.constraint(equalTo: plate.topAnchor),
            root.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            header.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            msgLabel.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            progress.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28),
            closeBtn.widthAnchor.constraint(equalToConstant: 32)
        ])

        panel.contentView = plate
        panel.orderFrontRegardless()
        hudPanel = panel
        activeProgressBar = progress
        progress.startCountdown(duration: timeoutSec)
    }

    // MARK: - 2. Camera Mirrored Viewfinder (Centered Spacious Stage, Draggable)

    func showCameraViewfinder(
        previewLayer: AVCaptureVideoPreviewLayer?,
        framingTip: String,
        statusMessage: String,
        timeoutSec: TimeInterval,
        onStartCountdown: @escaping () -> Void,
        onSnapNow: @escaping () -> Void,
        onResetCountdown: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()
        guard let screen = CaptureGeometry.focusedScreen(for: petAnchorFrame) else { return }

        let frame = CaptureGeometry.centeredStageFrame(
            preferredSize: NSSize(width: 900, height: 616),
            in: screen.visibleFrame,
            maxRatio: 0.84,
            margin: 24
        )
        let panel = makeHUDPanel(frame: frame)
        let plate = HUDPlateView(frame: NSRect(origin: .zero, size: frame.size))
        plate.autoresizingMask = [.width, .height]

        let innerWidth = frame.size.width - 28
        let tipLabel = makeHUDLabel(framingTip, size: 13, weight: .semibold, lines: 1)
        let dragHint = makeHUDLabel("可拖动顶栏", size: 11, weight: .regular, color: CaptureConstants.hudSecondaryTextColor, lines: 1)
        let closeBtn = HUDButton(title: "×", style: .ghost, fontSize: 13, onClick: onCancel)
        let header = NSStackView(views: [tipLabel, NSView(), dragHint, closeBtn])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let previewHeight = max(240, frame.size.height - 134)
        let previewContainer = CameraPreviewHostView(frame: NSRect(x: 0, y: 0, width: innerWidth, height: previewHeight))
        previewContainer.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        previewContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        previewContainer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        if let previewLayer = previewLayer {
            previewContainer.attachPreviewLayer(previewLayer)
            cameraPreviewLayer = previewLayer
        }

        let guide = FramingGuideView(frame: previewContainer.bounds)
        guide.autoresizingMask = [.width, .height]
        previewContainer.addSubview(guide)

        let countdownBadge = makeHUDLabel("", size: 58, weight: .heavy, color: CaptureConstants.hudTextColor, lines: 1)
        countdownBadge.alignment = .center
        countdownBadge.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.08, blue: 0.11, alpha: 0.72)
        countdownBadge.drawsBackground = true
        countdownBadge.wantsLayer = true
        countdownBadge.layer?.cornerRadius = 18
        countdownBadge.isHidden = true
        countdownBadge.translatesAutoresizingMaskIntoConstraints = false
        previewContainer.addSubview(countdownBadge)
        cameraCountdownLabel = countdownBadge

        let statusLabel = makeHUDLabel(statusMessage, size: 12, weight: .medium, color: CaptureConstants.hudSecondaryTextColor, lines: 1)
        cameraStatusLabel = statusLabel

        // Ready state controls: start 3s countdown, instant snap, or cancel
        let startCountdownBtn = HUDButton(title: "拍摄 (3s) Space", style: .primary, fontSize: 13, onClick: onStartCountdown)
        let snapBtnReady = HUDButton(title: "立即拍", style: .secondary, fontSize: 13, onClick: onSnapNow)
        let cancelBtnReady = HUDButton(title: "取消 Esc", style: .ghost, fontSize: 13, onClick: onCancel)
        let readyRow = NSStackView(views: [statusLabel, NSView(), startCountdownBtn, snapBtnReady, cancelBtnReady])
        readyRow.orientation = .horizontal
        readyRow.alignment = .centerY
        readyRow.spacing = 10
        cameraReadyButtonsRow = readyRow

        // Countdown state controls: snap now, reset back to preview, or cancel
        let statusLabelCounting = makeHUDLabel("倒计时中 · 按 Space 立即拍，按 R 重置", size: 12, weight: .medium, color: CaptureConstants.hudWarningColor, lines: 1)
        let snapBtnCounting = HUDButton(title: "立即拍 Space", style: .primary, fontSize: 13, onClick: onSnapNow)
        let resetBtn = HUDButton(title: "重来 R", style: .secondary, fontSize: 13, onClick: onResetCountdown)
        let cancelBtnCounting = HUDButton(title: "取消 Esc", style: .ghost, fontSize: 13, onClick: onCancel)
        let countingRow = NSStackView(views: [statusLabelCounting, NSView(), snapBtnCounting, resetBtn, cancelBtnCounting])
        countingRow.orientation = .horizontal
        countingRow.alignment = .centerY
        countingRow.spacing = 10
        countingRow.isHidden = true
        cameraCountdownButtonsRow = countingRow

        let progress = HUDProgressBar()
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let root = NSStackView(views: [header, previewContainer, readyRow, countingRow, progress])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        plate.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            root.topAnchor.constraint(equalTo: plate.topAnchor),
            root.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            header.widthAnchor.constraint(equalToConstant: innerWidth),
            closeBtn.widthAnchor.constraint(equalToConstant: 32),
            previewContainer.widthAnchor.constraint(equalToConstant: innerWidth),
            previewContainer.heightAnchor.constraint(equalToConstant: previewHeight),
            readyRow.widthAnchor.constraint(equalToConstant: innerWidth),
            countingRow.widthAnchor.constraint(equalToConstant: innerWidth),
            progress.widthAnchor.constraint(equalToConstant: innerWidth),
            countdownBadge.centerXAnchor.constraint(equalTo: previewContainer.centerXAnchor),
            countdownBadge.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            countdownBadge.widthAnchor.constraint(equalToConstant: 96),
            countdownBadge.heightAnchor.constraint(equalToConstant: 82)
        ])

        panel.contentView = plate
        panel.orderFrontRegardless()
        hudPanel = panel
        activeProgressBar = progress
        progress.startCountdown(duration: timeoutSec)
    }

    func setCameraCountdownActive(_ active: Bool) {
        cameraReadyButtonsRow?.isHidden = active
        cameraCountdownButtonsRow?.isHidden = !active
    }

    func updateCameraCountdown(_ seconds: Int?) {
        guard let label = cameraCountdownLabel else { return }
        if let s = seconds, s > 0 {
            label.stringValue = "\(s)"
            label.isHidden = false
        } else {
            label.isHidden = true
        }
    }

    func updateCameraStatus(_ text: String) {
        cameraStatusLabel?.stringValue = text
    }

    // MARK: - 2b. Camera Photo Review (Centered Spacious Stage, Fit / 1:1 Original Size, Draggable)

    func showCameraPhotoReview(
        image: NSImage?,
        infoText: String,
        timeoutSec: TimeInterval,
        onConfirmSend: @escaping () -> Void,
        onRetake: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()
        guard let screen = CaptureGeometry.focusedScreen(for: petAnchorFrame) else { return }

        let frame = CaptureGeometry.centeredStageFrame(
            preferredSize: NSSize(width: 920, height: 648),
            in: screen.visibleFrame,
            maxRatio: 0.86,
            margin: 24
        )
        let panel = makeHUDPanel(frame: frame)
        panel.allowsKeyWindow = true
        let plate = HUDPlateView(frame: NSRect(origin: .zero, size: frame.size))
        plate.autoresizingMask = [.width, .height]

        let innerWidth = frame.size.width - 28
        let imageHeight = max(260, frame.size.height - 140)
        let zoomView = PhotoZoomPreviewView(
            frame: NSRect(x: 0, y: 0, width: innerWidth, height: imageHeight),
            image: image
        )
        zoomView.translatesAutoresizingMaskIntoConstraints = false
        zoomView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        zoomView.setContentHuggingPriority(.defaultLow, for: .vertical)
        zoomView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        zoomView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let titleLabel = makeHUDLabel("拍照预览 · 确认清晰后发送（摄像头已关闭 · 可拖动）", size: 13, weight: .semibold, lines: 1)
        let zoomBtn = HUDButton(title: "原尺寸 1:1", style: .secondary, fontSize: 12) { [weak zoomView] in
            zoomView?.toggleZoomMode()
        }
        let closeBtn = HUDButton(title: "×", style: .ghost, fontSize: 13, onClick: onCancel)
        let header = NSStackView(views: [titleLabel, NSView(), zoomBtn, closeBtn])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let infoLabel = makeHUDLabel("\(infoText) · 点图片或右上角切换原尺寸 1:1", size: 12, weight: .regular, color: CaptureConstants.hudSecondaryTextColor, lines: 1)
        zoomView.onZoomModeChanged = { [weak zoomBtn, weak infoLabel] isActual in
            zoomBtn?.setTitleText(isActual ? "适应窗口" : "原尺寸 1:1")
            infoLabel?.stringValue = isActual
                ? "\(infoText) · 原尺寸 1:1（可滚动查看细节，点图片返回适应窗口）"
                : "\(infoText) · 点图片或右上角切换原尺寸 1:1"
        }

        let sendBtn = HUDButton(title: "发送分析 Enter", style: .primary, fontSize: 13, onClick: onConfirmSend)
        let retakeBtn = HUDButton(title: "重拍 R", style: .secondary, fontSize: 13, onClick: onRetake)
        let cancelBtn = HUDButton(title: "取消 Esc", style: .ghost, fontSize: 13, onClick: onCancel)
        let btnRow = NSStackView(views: [infoLabel, NSView(), sendBtn, retakeBtn, cancelBtn])
        btnRow.orientation = .horizontal
        btnRow.alignment = .centerY
        btnRow.spacing = 10

        let progress = HUDProgressBar()
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let root = NSStackView(views: [header, zoomView, btnRow, progress])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        plate.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            root.topAnchor.constraint(equalTo: plate.topAnchor),
            root.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            header.widthAnchor.constraint(equalToConstant: innerWidth),
            closeBtn.widthAnchor.constraint(equalToConstant: 32),
            zoomView.widthAnchor.constraint(equalToConstant: innerWidth),
            zoomView.heightAnchor.constraint(equalToConstant: imageHeight),
            btnRow.widthAnchor.constraint(equalToConstant: innerWidth),
            progress.widthAnchor.constraint(equalToConstant: innerWidth)
        ])

        panel.contentView = plate
        panel.orderFrontRegardless()
        hudPanel = panel
        activeProgressBar = progress
        progress.startCountdown(duration: timeoutSec)
    }

    // MARK: - 3. Screen Highlight Frame (1.5s auto capture)

    func showScreenHighlight(
        display: DisplayDescriptor,
        tip: String,
        durationSec: TimeInterval,
        canSwitchDisplay: Bool,
        onCaptureNow: @escaping () -> Void,
        onSwitchDisplay: @escaping () -> Void,
        onStartCrop: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()

        // Click-through accent border spanning target display
        let borderPanel = OverlayPanel(contentRect: display.appKitFrame)
        borderPanel.ignoresMouseEvents = true
        borderPanel.allowsKeyWindow = false
        borderPanel.applyAntiScreenshare(antiScreenshareEnabled)
        borderPanel.contentView = ScreenHighlightBorderView(frame: NSRect(origin: .zero, size: display.appKitFrame.size))
        borderPanel.orderFrontRegardless()
        highlightBorderPanel = borderPanel

        // Compact interactive control pill anchored bottom-center of the target display
        let width: CGFloat = canSwitchDisplay ? 500 : 410
        let size = NSSize(width: width, height: 84)
        let origin = NSPoint(
            x: display.appKitFrame.midX - width * 0.5,
            y: display.appKitFrame.minY + 64
        )
        let pillFrame = CaptureGeometry.clampFrame(
            NSRect(origin: origin, size: size),
            within: display.appKitFrame,
            margin: 20
        )
        let panel = makeHUDPanel(frame: pillFrame)
        let plate = HUDPlateView(frame: NSRect(origin: .zero, size: pillFrame.size))

        let title = makeHUDLabel("屏幕 \(display.index)（\(display.localizedName)）· \(tip)", size: 12, weight: .semibold, lines: 1)
        var btns: [NSView] = [
            HUDButton(title: "立即截 Space", style: .primary, onClick: onCaptureNow),
            HUDButton(title: "框选", style: .secondary, onClick: onStartCrop)
        ]
        if canSwitchDisplay {
            btns.append(HUDButton(title: "切屏 Tab", style: .secondary, onClick: onSwitchDisplay))
        }
        btns.append(HUDButton(title: "取消 Esc", style: .ghost, onClick: onCancel))

        let btnRow = NSStackView(views: btns)
        btnRow.orientation = .horizontal
        btnRow.spacing = 8

        let progress = HUDProgressBar()
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let root = NSStackView(views: [title, btnRow, progress])
        root.orientation = .vertical
        root.alignment = .centerX
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 10, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        plate.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            root.topAnchor.constraint(equalTo: plate.topAnchor),
            root.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            progress.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -28)
        ])

        panel.contentView = plate
        panel.orderFrontRegardless()
        hudPanel = panel
        activeProgressBar = progress
        progress.startCountdown(duration: durationSec)
    }

    // MARK: - 4. Multi-Screen Picker Strip (12s)

    func showScreenPicker(
        displays: [DisplayDescriptor],
        thumbnails: [CGDirectDisplayID: CGImage],
        sensitiveDisplayIDs: Set<CGDirectDisplayID>,
        tip: String,
        timeoutSec: TimeInterval,
        onSelectDisplay: @escaping (CGDirectDisplayID) -> Void,
        onStartCrop: @escaping (CGDirectDisplayID) -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()
        guard let screen = CaptureGeometry.focusedScreen(for: petAnchorFrame) else { return }

        let visibleCount = max(1, min(displays.count, 4))
        let cardWidth: CGFloat = 168
        let totalWidth = max(360, CGFloat(visibleCount) * (cardWidth + 10) + 32)
        let size = NSSize(width: totalWidth, height: 196)
        let origin = NSPoint(
            x: screen.visibleFrame.midX - size.width * 0.5,
            y: screen.visibleFrame.minY + 86
        )
        let frame = CaptureGeometry.clampFrame(NSRect(origin: origin, size: size), within: screen.visibleFrame, margin: 16)
        let panel = makeHUDPanel(frame: frame)
        let plate = HUDPlateView(frame: NSRect(origin: .zero, size: frame.size))

        let titleLabel = makeHUDLabel("\(tip)（按 1-\(displays.count) 直选）", size: 13, weight: .semibold, lines: 1)
        let firstDisplayID = displays.first?.displayID
        let cropBtn = HUDButton(title: "框选", style: .secondary, onClick: {
            if let id = firstDisplayID { onStartCrop(id) }
        })
        let cancelBtn = HUDButton(title: "取消 Esc", style: .ghost, onClick: onCancel)
        let header = NSStackView(views: [titleLabel, NSView(), cropBtn, cancelBtn])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        var cards: [NSView] = []
        for display in displays.prefix(4) {
            let isSensitive = sensitiveDisplayIDs.contains(display.displayID)
            let card = NSView(frame: .zero)
            card.wantsLayer = true
            card.layer?.backgroundColor = CaptureConstants.hudCardColor.cgColor
            card.layer?.cornerRadius = 10
            card.layer?.borderWidth = 1
            card.layer?.borderColor = (isSensitive ? CaptureConstants.hudWarningColor : CaptureConstants.hudBorderColor).cgColor
            card.translatesAutoresizingMaskIntoConstraints = false
            card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true
            card.heightAnchor.constraint(equalToConstant: 118).isActive = true

            let thumbView = NSImageView(frame: .zero)
            thumbView.imageScaling = .scaleProportionallyUpOrDown
            thumbView.wantsLayer = true
            thumbView.layer?.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.08, alpha: 1.0).cgColor
            thumbView.layer?.cornerRadius = 6
            thumbView.layer?.masksToBounds = true
            thumbView.translatesAutoresizingMaskIntoConstraints = false
            if !isSensitive, let cg = thumbnails[display.displayID] {
                thumbView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }

            let btnTitle = isSensitive ? "[\(display.index)] 敏感窗口已保护" : "[\(display.index)] \(display.localizedName)"
            let selectBtn = HUDButton(title: btnTitle, style: isSensitive ? .danger : .secondary, fontSize: 12) {
                onSelectDisplay(display.displayID)
            }
            selectBtn.translatesAutoresizingMaskIntoConstraints = false

            let subLabel = makeHUDLabel(
                isSensitive ? "禁止自动截屏" : display.resolutionLabel,
                size: 11,
                weight: .regular,
                color: isSensitive ? CaptureConstants.hudWarningColor : CaptureConstants.hudSecondaryTextColor,
                lines: 1
            )
            subLabel.alignment = .center
            subLabel.translatesAutoresizingMaskIntoConstraints = false

            card.addSubview(thumbView)
            card.addSubview(selectBtn)
            card.addSubview(subLabel)
            NSLayoutConstraint.activate([
                thumbView.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
                thumbView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
                thumbView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
                thumbView.heightAnchor.constraint(equalToConstant: 58),
                selectBtn.topAnchor.constraint(equalTo: thumbView.bottomAnchor, constant: 6),
                selectBtn.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
                selectBtn.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
                selectBtn.heightAnchor.constraint(equalToConstant: 24),
                subLabel.topAnchor.constraint(equalTo: selectBtn.bottomAnchor, constant: 2),
                subLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 6),
                subLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -6)
            ])
            cards.append(card)
        }

        let cardRow = NSStackView(views: cards)
        cardRow.orientation = .horizontal
        cardRow.spacing = 10
        cardRow.alignment = .top

        let progress = HUDProgressBar()
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let root = NSStackView(views: [header, cardRow, progress])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false

        plate.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            root.topAnchor.constraint(equalTo: plate.topAnchor),
            root.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            header.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32),
            progress.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32)
        ])

        panel.contentView = plate
        panel.orderFrontRegardless()
        hudPanel = panel
        activeProgressBar = progress
        progress.startCountdown(duration: timeoutSec)
    }

    // MARK: - 5. Frozen-Frame Drag Crop Layer

    func showFreezeCrop(
        display: DisplayDescriptor,
        frozenImage: CGImage,
        tip: String,
        onCropComplete: @escaping (CGRect) -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()
        let panel = OverlayPanel(contentRect: display.appKitFrame)
        panel.allowsKeyWindow = true
        panel.ignoresMouseEvents = false
        panel.level = .screenSaver
        panel.applyAntiScreenshare(antiScreenshareEnabled)

        let canvas = FreezeCropCanvasView(
            frame: NSRect(origin: .zero, size: display.appKitFrame.size),
            frozenImage: frozenImage,
            tip: tip,
            onCropComplete: onCropComplete,
            onCancel: onCancel
        )
        panel.contentView = canvas
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(canvas)
        cropPanel = panel
    }

    // MARK: - 6. Post-Capture Retake / Undo Strip (1.5s)

    func showRetakeStrip(
        thumbnail: NSImage?,
        source: CaptureSource,
        infoText: String,
        durationSec: TimeInterval,
        onSendNow: @escaping () -> Void,
        onRetake: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        hideAll()
        guard let screen = CaptureGeometry.focusedScreen(for: petAnchorFrame) else { return }

        let size = NSSize(width: 400, height: 86)
        let frame = CaptureGeometry.hudOriginNearPet(size: size, petFrame: petAnchorFrame, on: screen)
        let panel = makeHUDPanel(frame: frame)
        let plate = HUDPlateView(frame: NSRect(origin: .zero, size: size))

        let thumbView = NSImageView(frame: NSRect(x: 0, y: 0, width: 58, height: 50))
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.image = thumbnail
        thumbView.wantsLayer = true
        thumbView.layer?.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.05, blue: 0.08, alpha: 1.0).cgColor
        thumbView.layer?.cornerRadius = 6
        thumbView.layer?.borderWidth = 1
        thumbView.layer?.borderColor = CaptureConstants.hudBorderColor.cgColor
        thumbView.layer?.masksToBounds = true
        thumbView.translatesAutoresizingMaskIntoConstraints = false
        thumbView.widthAnchor.constraint(equalToConstant: 58).isActive = true
        thumbView.heightAnchor.constraint(equalToConstant: 50).isActive = true

        let badgeTitle = source == .camera ? "已拍照片 · 即将发送" : "已截屏幕 · 即将发送"
        let titleLabel = makeHUDLabel(badgeTitle, size: 12, weight: .semibold, lines: 1)
        let subLabel = makeHUDLabel(infoText, size: 11, weight: .regular, color: CaptureConstants.hudSecondaryTextColor, lines: 1)
        let textCol = NSStackView(views: [titleLabel, subLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 2

        let sendBtn = HUDButton(title: "立即发 Space", style: .primary, onClick: onSendNow)
        let retakeBtn = HUDButton(title: "重拍 R", style: .secondary, onClick: onRetake)
        let cancelBtn = HUDButton(title: "取消 Esc", style: .ghost, onClick: onCancel)
        let btnRow = NSStackView(views: [sendBtn, retakeBtn, cancelBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 6

        let rightCol = NSStackView(views: [textCol, btnRow])
        rightCol.orientation = .vertical
        rightCol.alignment = .leading
        rightCol.spacing = 6

        let contentRow = NSStackView(views: [thumbView, rightCol])
        contentRow.orientation = .horizontal
        contentRow.alignment = .centerY
        contentRow.spacing = 10

        let progress = HUDProgressBar()
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.heightAnchor.constraint(equalToConstant: 3).isActive = true

        let root = NSStackView(views: [contentRow, progress])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        root.translatesAutoresizingMaskIntoConstraints = false

        plate.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: plate.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: plate.trailingAnchor),
            root.topAnchor.constraint(equalTo: plate.topAnchor),
            root.bottomAnchor.constraint(equalTo: plate.bottomAnchor),
            contentRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            progress.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24)
        ])

        panel.contentView = plate
        panel.orderFrontRegardless()
        hudPanel = panel
        activeProgressBar = progress
        progress.startCountdown(duration: durationSec)
    }

    // MARK: - Synchronous Teardown (Deadlock-Free)

    func hideAll() {
        activeProgressBar?.stop()
        activeProgressBar = nil
        cameraCountdownLabel = nil
        cameraStatusLabel = nil
        cameraReadyButtonsRow = nil
        cameraCountdownButtonsRow = nil
        cameraPreviewLayer?.session = nil
        cameraPreviewLayer?.removeFromSuperlayer()
        cameraPreviewLayer = nil

        if let panel = hudPanel {
            panel.orderOut(nil)
            panel.contentView = nil
            hudPanel = nil
        }
        if let panel = highlightBorderPanel {
            panel.orderOut(nil)
            panel.contentView = nil
            highlightBorderPanel = nil
        }
        if let panel = cropPanel {
            panel.allowsKeyWindow = false
            panel.orderOut(nil)
            panel.contentView = nil
            cropPanel = nil
        }
    }

    // MARK: - Internal Helpers

    private func makeHUDPanel(frame: NSRect) -> OverlayPanel {
        let panel = OverlayPanel(contentRect: frame)
        panel.allowsKeyWindow = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.minSize = frame.size
        panel.maxSize = frame.size
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 3)
        panel.applyAntiScreenshare(antiScreenshareEnabled)
        return panel
    }

    private func registerSystemObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let wsEvents: [(NSNotification.Name, String)] = [
            (NSWorkspace.activeSpaceDidChangeNotification, "space_change"),
            (NSWorkspace.willSleepNotification, "sleep"),
            (NSWorkspace.screensDidSleepNotification, "screen_sleep")
        ]
        for (name, reason) in wsEvents {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.hideAll()
                    self.onSystemInterrupt?(reason)
                }
            }
            workspaceObservers.append(obs)
        }

        let obs = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.hideAll()
                self.onSystemInterrupt?("screen_params")
            }
        }
        appObservers.append(obs)
    }
}
