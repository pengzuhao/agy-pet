import Foundation
import AppKit

// MARK: - Handwritten Ink Palette

enum WorksheetInkColor: String, Equatable, Sendable {
    case crimson
    case blue

    var color: NSColor {
        switch self {
        case .crimson:
            return NSColor(calibratedRed: 0.788, green: 0.165, blue: 0.165, alpha: 1.0) // #C92A2A
        case .blue:
            return NSColor(calibratedRed: 0.114, green: 0.306, blue: 0.847, alpha: 1.0) // #1D4ED8
        }
    }

    var displayLabel: String {
        switch self {
        case .crimson: return "红笔"
        case .blue: return "蓝笔"
        }
    }

    func toggled() -> WorksheetInkColor {
        self == .crimson ? .blue : .crimson
    }
}

// MARK: - Pure Coordinate Mapping & Vector Composite Exporter

@MainActor
enum AnnotatedWorksheetRenderer {

    /// Maps normalized `[ymin, xmin, ymax, xmax]` (0..1000, top-left origin) into `imageRect`.
    static func normalizedBoxToRect(_ box2d: [Int], in imageRect: CGRect, flipped: Bool) -> CGRect {
        guard box2d.count == 4, imageRect.width > 0, imageRect.height > 0 else { return .zero }
        let ymin = CGFloat(max(0, min(1000, box2d[0]))) / 1000.0
        let xmin = CGFloat(max(0, min(1000, box2d[1]))) / 1000.0
        let ymax = CGFloat(max(0, min(1000, box2d[2]))) / 1000.0
        let xmax = CGFloat(max(0, min(1000, box2d[3]))) / 1000.0
        guard ymin < ymax, xmin < xmax else { return .zero }

        let x = imageRect.minX + xmin * imageRect.width
        let w = (xmax - xmin) * imageRect.width
        let h = (ymax - ymin) * imageRect.height
        let y: CGFloat
        if flipped {
            y = imageRect.minY + ymin * imageRect.height
        } else {
            y = imageRect.maxY - ymax * imageRect.height
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Converts a drawn rect back into normalized `[ymin, xmin, ymax, xmax]` (0..1000).
    static func rectToNormalizedBox(_ rect: CGRect, in imageRect: CGRect, flipped: Bool) -> [Int] {
        guard imageRect.width > 0, imageRect.height > 0 else { return [0, 0, 100, 100] }
        let xmin = max(0, min(1, (rect.minX - imageRect.minX) / imageRect.width))
        let xmax = max(xmin + 0.01, min(1, (rect.maxX - imageRect.minX) / imageRect.width))
        let ymin: CGFloat
        let ymax: CGFloat
        if flipped {
            ymin = max(0, min(1, (rect.minY - imageRect.minY) / imageRect.height))
            ymax = max(ymin + 0.01, min(1, (rect.maxY - imageRect.minY) / imageRect.height))
        } else {
            ymin = max(0, min(1, (imageRect.maxY - rect.maxY) / imageRect.height))
            ymax = max(ymin + 0.01, min(1, (imageRect.maxY - rect.minY) / imageRect.height))
        }
        return [
            Int((ymin * 1000).rounded()),
            Int((xmin * 1000).rounded()),
            Int((ymax * 1000).rounded()),
            Int((xmax * 1000).rounded())
        ]
    }

    /// Resolves where a teacher's `✓` or corrected answer pill should sit beside `wrongBox`
    /// without covering the child's handwriting. Uses `explicitBox2d` when valid.
    static func resolveCorrectionRect(
        wrongBox: CGRect,
        explicitBox2d: [Int]?,
        in imageRect: CGRect,
        badgeSize: CGSize,
        flipped: Bool
    ) -> CGRect {
        let bw = badgeSize.width
        let bh = badgeSize.height
        let clampX: (CGFloat) -> CGFloat = { x in
            max(imageRect.minX + 2, min(imageRect.maxX - bw - 2, x))
        }
        let clampY: (CGFloat) -> CGFloat = { y in
            max(imageRect.minY + 2, min(imageRect.maxY - bh - 2, y))
        }

        if let explicit = explicitBox2d, explicit.count == 4 {
            let target = normalizedBoxToRect(explicit, in: imageRect, flipped: flipped)
            if !target.isEmpty {
                return CGRect(
                    x: clampX(target.midX - bw * 0.5),
                    y: clampY(target.midY - bh * 0.5),
                    width: bw,
                    height: bh
                )
            }
        }

        // Preferred: immediately to the right of the child's answer.
        let rightX = wrongBox.maxX + 4
        if rightX + bw <= imageRect.maxX - 2 {
            return CGRect(x: rightX, y: clampY(wrongBox.midY - bh * 0.5), width: bw, height: bh)
        }

        // Fallback 1: above the child's answer.
        let aboveY = flipped ? (wrongBox.minY - bh - 4) : (wrongBox.maxY + 4)
        let aboveFits = flipped ? (aboveY >= imageRect.minY + 2) : (aboveY + bh <= imageRect.maxY - 2)
        if aboveFits {
            return CGRect(x: clampX(wrongBox.midX - bw * 0.5), y: aboveY, width: bw, height: bh)
        }

        // Fallback 2: immediately to the left of the child's answer.
        let leftX = wrongBox.minX - bw - 4
        return CGRect(x: clampX(leftX), y: clampY(wrongBox.midY - bh * 0.5), width: bw, height: bh)
    }

    /// Shifts a warning badge cleanly clear of previously placed `unclear` badges.
    static func resolveNonOverlappingBadgeRect(
        preferred: CGRect,
        box: CGRect,
        in imageRect: CGRect,
        existing: [CGRect],
        flipped: Bool
    ) -> CGRect {
        let bw = preferred.width
        let bh = preferred.height
        let clamp: (CGFloat, CGFloat) -> CGRect = { x, y in
            CGRect(
                x: max(imageRect.minX + 4, min(imageRect.maxX - bw - 4, x)),
                y: max(imageRect.minY + 4, min(imageRect.maxY - bh - 4, y)),
                width: bw,
                height: bh
            )
        }
        let collides: (CGRect) -> Bool = { cand in
            existing.contains { $0.insetBy(dx: -3, dy: -3).intersects(cand) }
        }

        let start = clamp(preferred.minX, preferred.minY)
        if !collides(start) {
            return start
        }

        var candidates: [CGRect] = []
        let aboveY = flipped ? (box.minY - bh - 4) : (box.maxY + 4)
        let belowY = flipped ? (box.maxY + 4) : (box.minY - bh - 4)
        candidates.append(clamp(box.minX, aboveY))
        candidates.append(clamp(box.minX, belowY))
        candidates.append(clamp(box.maxX + 6, box.midY - bh * 0.5))
        candidates.append(clamp(box.minX - bw - 6, box.midY - bh * 0.5))

        let step = bh + 6
        for i in 1...6 {
            let offset = CGFloat(i) * step
            candidates.append(clamp(start.minX, start.minY - offset))
            candidates.append(clamp(start.minX, start.minY + offset))
        }

        if let open = candidates.first(where: { !collides($0) }) {
            return open
        }
        return start
    }

    static func compactUnclearLabel(_ text: String, maxChars: Int = 12) -> String {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("⚠") {
            cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if cleaned.isEmpty {
            return "⚠ 看不清"
        }
        if cleaned.count > maxChars {
            cleaned = String(cleaned.prefix(maxChars)) + "…"
        }
        return "⚠ \(cleaned)"
    }

    static func drawAnnotations(
        _ annotations: [VisionCardAnnotation],
        in imageRect: CGRect,
        ink: WorksheetInkColor,
        showAnswers: Bool,
        flipped: Bool,
        highlightedID: String? = nil
    ) {
        guard !annotations.isEmpty else { return }

        var placedUnclearBadges: [CGRect] = []
        for ann in annotations {
            let kind = ann.kind.lowercased()
            let isUnclear = (kind == "unclear")
            if !isUnclear && !showAnswers { continue }

            let box = normalizedBoxToRect(ann.box2d, in: imageRect, flipped: flipped)
            guard !box.isEmpty else { continue }

            let isHi = (ann.id == highlightedID)
            switch kind {
            case "unclear":
                let badgeRect = drawUnclearCallout(
                    text: ann.text,
                    box: box,
                    imageRect: imageRect,
                    flipped: flipped,
                    isHighlighted: isHi,
                    existingBadges: placedUnclearBadges
                )
                placedUnclearBadges.append(badgeRect)
            case "correct":
                drawCorrectCheckmark(
                    box: box,
                    explicitBox2d: ann.correctionBox2d,
                    imageRect: imageRect,
                    flipped: flipped,
                    isHighlighted: isHi
                )
            case "wrong":
                drawWrongCrossAndCorrection(
                    text: ann.text,
                    box: box,
                    explicitBox2d: ann.correctionBox2d,
                    imageRect: imageRect,
                    ink: ink,
                    flipped: flipped,
                    isHighlighted: isHi
                )
            default:
                drawAnswerOverlay(text: ann.text, box: box, imageRect: imageRect, ink: ink, isHighlighted: isHi)
            }
        }
    }

    fileprivate static func correctionPillMetrics(text: String, box: CGRect) -> (fontSize: CGFloat, textSize: CGSize, pillSize: CGSize, padX: CGFloat, padY: CGFloat, attrs: [NSAttributedString.Key: Any]) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var fontSize = max(12.0, min(36.0, box.height * 0.80))
        let maxTextW = max(box.width * 1.4, fontSize * 2.2)
        var attrs: [NSAttributedString.Key: Any] = [
            .font: VoiceDetailCardRenderer.answerFont(size: fontSize),
            .foregroundColor: NSColor(calibratedRed: 0.788, green: 0.165, blue: 0.165, alpha: 1.0)
        ]
        var textSize = (trimmed as NSString).size(withAttributes: attrs)
        while textSize.width > maxTextW && fontSize > 10.5 {
            fontSize -= 1.0
            attrs[.font] = VoiceDetailCardRenderer.answerFont(size: fontSize)
            textSize = (trimmed as NSString).size(withAttributes: attrs)
        }
        let padX: CGFloat = max(4, fontSize * 0.20)
        let padY: CGFloat = max(1.5, fontSize * 0.07)
        return (fontSize, textSize, CGSize(width: textSize.width + padX * 2, height: textSize.height + padY * 2), padX, padY, attrs)
    }

    fileprivate static func correctCheckSize(for box: CGRect) -> CGFloat {
        max(14.0, min(38.0, max(box.width, box.height) * 0.92))
    }

    private static func drawAnswerOverlay(
        text: String,
        box: CGRect,
        imageRect: CGRect,
        ink: WorksheetInkColor,
        isHighlighted: Bool
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Adapt Kaiti SC Bold font size cleanly to sit inside the target blank box.
        var fontSize = max(11.0, min(40.0, box.height * 0.82))
        let maxTextW = max(box.width * 1.10, fontSize * 1.15)
        var attrs: [NSAttributedString.Key: Any] = [
            .font: VoiceDetailCardRenderer.answerFont(size: fontSize),
            .foregroundColor: ink.color
        ]
        var textSize = (trimmed as NSString).size(withAttributes: attrs)
        while textSize.width > maxTextW && fontSize > 10.0 {
            fontSize -= 1.0
            attrs[.font] = VoiceDetailCardRenderer.answerFont(size: fontSize)
            textSize = (trimmed as NSString).size(withAttributes: attrs)
        }

        let padX: CGFloat = max(3, fontSize * 0.16)
        let padY: CGFloat = max(1, fontSize * 0.05)
        let pillW = textSize.width + padX * 2
        let pillH = textSize.height + padY * 2
        var pillX = box.midX - pillW * 0.5
        var pillY = box.midY - pillH * 0.5
        pillX = max(imageRect.minX + 2, min(imageRect.maxX - pillW - 2, pillX))
        pillY = max(imageRect.minY + 2, min(imageRect.maxY - pillH - 2, pillY))
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)

        let path = NSBezierPath(roundedRect: pillRect, xRadius: min(5, pillH * 0.32), yRadius: min(5, pillH * 0.32))
        NSColor(calibratedRed: 1.0, green: 0.992, blue: 0.972, alpha: 0.78).setFill()
        path.fill()

        if isHighlighted {
            ink.color.withAlphaComponent(0.75).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }

        let drawOrigin = NSPoint(x: pillRect.minX + padX, y: pillRect.midY - textSize.height * 0.5)
        (trimmed as NSString).draw(at: drawOrigin, withAttributes: attrs)
    }

    private static func drawCorrectCheckmark(
        box: CGRect,
        explicitBox2d: [Int]?,
        imageRect: CGRect,
        flipped: Bool,
        isHighlighted: Bool
    ) {
        let s = correctCheckSize(for: box)
        let checkRect = resolveCorrectionRect(
            wrongBox: box,
            explicitBox2d: explicitBox2d,
            in: imageRect,
            badgeSize: CGSize(width: s, height: s),
            flipped: flipped
        )

        if isHighlighted {
            let ring = NSBezierPath(roundedRect: box.insetBy(dx: -2, dy: -2), xRadius: 4, yRadius: 4)
            NSColor(calibratedRed: 0.082, green: 0.502, blue: 0.239, alpha: 0.65).setStroke()
            ring.lineWidth = 1.4
            let dash: [CGFloat] = [4, 3]
            ring.setLineDash(dash, count: dash.count, phase: 0)
            ring.stroke()
        }

        let path = NSBezierPath()
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        if flipped {
            path.move(to: NSPoint(x: checkRect.minX + s * 0.14, y: checkRect.minY + s * 0.54))
            path.line(to: NSPoint(x: checkRect.minX + s * 0.42, y: checkRect.minY + s * 0.82))
            path.line(to: NSPoint(x: checkRect.minX + s * 0.90, y: checkRect.minY + s * 0.20))
        } else {
            path.move(to: NSPoint(x: checkRect.minX + s * 0.14, y: checkRect.minY + s * 0.46))
            path.line(to: NSPoint(x: checkRect.minX + s * 0.42, y: checkRect.minY + s * 0.18))
            path.line(to: NSPoint(x: checkRect.minX + s * 0.90, y: checkRect.minY + s * 0.80))
        }

        // Subtle white halo keeps the checkmark crisp on dark/gray worksheet photos without covering handwriting.
        NSColor(calibratedWhite: 1.0, alpha: 0.82).setStroke()
        path.lineWidth = max(4.5, s * 0.24)
        path.stroke()

        NSColor(calibratedRed: 0.082, green: 0.502, blue: 0.239, alpha: 0.96).setStroke() // #15803D
        path.lineWidth = max(2.4, s * 0.13)
        path.stroke()
    }

    private static func drawWrongCrossAndCorrection(
        text: String,
        box: CGRect,
        explicitBox2d: [Int]?,
        imageRect: CGRect,
        ink: WorksheetInkColor,
        flipped: Bool,
        isHighlighted: Bool
    ) {
        let crimson = NSColor(calibratedRed: 0.863, green: 0.149, blue: 0.149, alpha: 0.85) // #DC2626
        let pad = min(box.width, box.height) * 0.12
        let crossRect = box.insetBy(dx: pad, dy: pad)
        let crossPath = NSBezierPath()
        crossPath.lineCapStyle = .round
        crossPath.move(to: NSPoint(x: crossRect.minX, y: crossRect.minY))
        crossPath.line(to: NSPoint(x: crossRect.maxX, y: crossRect.maxY))
        crossPath.move(to: NSPoint(x: crossRect.minX, y: crossRect.maxY))
        crossPath.line(to: NSPoint(x: crossRect.maxX, y: crossRect.minY))

        NSColor(calibratedWhite: 1.0, alpha: 0.65).setStroke()
        crossPath.lineWidth = max(3.6, min(box.width, box.height) * 0.20)
        crossPath.stroke()

        crimson.setStroke()
        crossPath.lineWidth = max(2.0, min(box.width, box.height) * 0.11)
        crossPath.stroke()

        if isHighlighted {
            let outline = NSBezierPath(roundedRect: box.insetBy(dx: -2, dy: -2), xRadius: 4, yRadius: 4)
            crimson.withAlphaComponent(0.6).setStroke()
            outline.lineWidth = 1.4
            outline.stroke()
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        var metrics = correctionPillMetrics(text: trimmed, box: box)
        metrics.attrs[.foregroundColor] = ink.color
        let pillRect = resolveCorrectionRect(
            wrongBox: box,
            explicitBox2d: explicitBox2d,
            in: imageRect,
            badgeSize: metrics.pillSize,
            flipped: flipped
        )

        let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: min(6, pillRect.height * 0.35), yRadius: min(6, pillRect.height * 0.35))
        NSColor(calibratedRed: 1.0, green: 0.96, blue: 0.96, alpha: 0.92).setFill()
        pillPath.fill()
        crimson.withAlphaComponent(isHighlighted ? 0.95 : 0.72).setStroke()
        pillPath.lineWidth = isHighlighted ? 1.8 : 1.1
        pillPath.stroke()

        let drawOrigin = NSPoint(x: pillRect.minX + metrics.padX, y: pillRect.midY - metrics.textSize.height * 0.5)
        (trimmed as NSString).draw(at: drawOrigin, withAttributes: metrics.attrs)
    }

    private static func drawUnclearCallout(
        text: String,
        box: CGRect,
        imageRect: CGRect,
        flipped: Bool,
        isHighlighted: Bool,
        existingBadges: [CGRect]
    ) -> CGRect {
        let amber = NSColor(calibratedRed: 0.851, green: 0.467, blue: 0.024, alpha: 1.0) // #D97706
        let fill = NSColor(calibratedRed: 0.996, green: 0.953, blue: 0.780, alpha: isHighlighted ? 0.34 : 0.22)

        let rectPath = NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6)
        fill.setFill()
        rectPath.fill()

        amber.setStroke()
        rectPath.lineWidth = isHighlighted ? 2.5 : 2.0
        let pattern: [CGFloat] = [6, 4]
        rectPath.setLineDash(pattern, count: pattern.count, phase: 0)
        rectPath.stroke()

        // Compact badge on canvas (<= 12 chars); full reason displays on hover in bottom note bar.
        let badgeText = compactUnclearLabel(text, maxChars: 12)
        let fontSize = max(10.5, min(14.5, imageRect.width * 0.012))
        let maxBadgeW = max(96, imageRect.width * 0.24)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor(calibratedRed: 0.471, green: 0.208, blue: 0.059, alpha: 1.0) // #78350F
        ]
        let rawSize = (badgeText as NSString).boundingRect(
            with: NSSize(width: maxBadgeW, height: 60),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        ).size
        let padX: CGFloat = 6
        let padY: CGFloat = 3
        let bw = ceil(rawSize.width) + padX * 2
        let bh = ceil(rawSize.height) + padY * 2

        let prefX = max(imageRect.minX + 4, min(imageRect.maxX - bw - 4, box.minX))
        let prefY: CGFloat
        if flipped {
            prefY = (box.minY - bh - 4 >= imageRect.minY + 4) ? (box.minY - bh - 4) : min(imageRect.maxY - bh - 4, box.maxY + 4)
        } else {
            prefY = (box.maxY + bh + 4 <= imageRect.maxY - 4) ? (box.maxY + 4) : max(imageRect.minY + 4, box.minY - bh - 4)
        }

        let badgeRect = resolveNonOverlappingBadgeRect(
            preferred: CGRect(x: prefX, y: prefY, width: bw, height: bh),
            box: box,
            in: imageRect,
            existing: existingBadges,
            flipped: flipped
        )
        let badgePath = NSBezierPath(roundedRect: badgeRect, xRadius: 6, yRadius: 6)
        NSColor(calibratedRed: 1.0, green: 0.969, blue: 0.859, alpha: 0.96).setFill()
        badgePath.fill()
        amber.setStroke()
        badgePath.lineWidth = isHighlighted ? 1.8 : 1.25
        badgePath.stroke()

        let textRect = CGRect(x: badgeRect.minX + padX, y: badgeRect.minY + padY, width: rawSize.width, height: rawSize.height)
        (badgeText as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs)
        return badgeRect
    }

    static func exportAnnotatedPNG(
        baseImage: NSImage,
        annotations: [VisionCardAnnotation],
        ink: WorksheetInkColor,
        showAnswers: Bool
    ) -> Data? {
        guard let cg = baseImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let pxW = cg.width
        let pxH = cg.height
        guard pxW > 0, pxH > 0 else { return nil }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        let size = NSSize(width: CGFloat(pxW), height: CGFloat(pxH))
        rep.size = size

        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        let imageRect = CGRect(origin: .zero, size: size)
        baseImage.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        drawAnnotations(annotations, in: imageRect, ink: ink, showAnswers: showAnswers, flipped: false)
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    static func exportAnnotatedPDF(
        baseImage: NSImage,
        annotations: [VisionCardAnnotation],
        ink: WorksheetInkColor,
        showAnswers: Bool
    ) -> Data? {
        let size = baseImage.size
        guard size.width > 0, size.height > 0 else { return nil }

        final class PDFCompositeView: NSView {
            let baseImage: NSImage
            let annotations: [VisionCardAnnotation]
            let ink: WorksheetInkColor
            let showAnswers: Bool

            init(frame: NSRect, baseImage: NSImage, annotations: [VisionCardAnnotation], ink: WorksheetInkColor, showAnswers: Bool) {
                self.baseImage = baseImage
                self.annotations = annotations
                self.ink = ink
                self.showAnswers = showAnswers
                super.init(frame: frame)
            }

            required init?(coder: NSCoder) { fatalError() }

            override func draw(_ dirtyRect: NSRect) {
                super.draw(dirtyRect)
                baseImage.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)
                AnnotatedWorksheetRenderer.drawAnnotations(annotations, in: bounds, ink: ink, showAnswers: showAnswers, flipped: false)
            }
        }

        let view = PDFCompositeView(frame: NSRect(origin: .zero, size: size), baseImage: baseImage, annotations: annotations, ink: ink, showAnswers: showAnswers)
        return view.dataWithPDF(inside: view.bounds)
    }
}

// MARK: - Interactive Draggable Worksheet Canvas

private final class AnnotatedWorksheetDrawView: NSView {
    var baseImage: NSImage?
    var annotations: [VisionCardAnnotation] = []
    var ink: WorksheetInkColor = .crimson
    var showAnswers: Bool = true
    var isActualSize: Bool = false

    var onAnnotationsChanged: (([VisionCardAnnotation]) -> Void)?
    var onHoverNoteChanged: ((String?) -> Void)?

    private enum DragTarget {
        case mainBox
        case correctionBox
    }

    private var draggingIndex: Int?
    private var draggingTarget: DragTarget = .mainBox
    private var dragStartPoint: NSPoint = .zero
    private var dragStartBox: [Int] = []
    private var hoveredID: String?
    private var trackingArea: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func currentImageRect() -> CGRect {
        guard let image = baseImage, image.size.width > 0, image.size.height > 0 else { return .zero }
        if isActualSize {
            return CGRect(
                x: round((bounds.width - image.size.width) * 0.5),
                y: round((bounds.height - image.size.height) * 0.5),
                width: image.size.width,
                height: image.size.height
            )
        }
        let avail = bounds.insetBy(dx: 10, dy: 10)
        guard avail.width > 4, avail.height > 4 else { return .zero }
        let scale = min(avail.width / image.size.width, avail.height / image.size.height)
        let w = image.size.width * scale
        let h = image.size.height * scale
        return CGRect(
            x: round(avail.midX - w * 0.5),
            y: round(avail.midY - h * 0.5),
            width: w,
            height: h
        )
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let imgRect = currentImageRect()
        guard let image = baseImage, !imgRect.isEmpty else { return }

        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: imgRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        AnnotatedWorksheetRenderer.drawAnnotations(
            annotations,
            in: imgRect,
            ink: ink,
            showAnswers: showAnswers,
            flipped: false,
            highlightedID: hoveredID
        )
    }

    private func correctionRectForAnnotation(_ ann: VisionCardAnnotation, in imgRect: CGRect) -> CGRect {
        let box = AnnotatedWorksheetRenderer.normalizedBoxToRect(ann.box2d, in: imgRect, flipped: false)
        guard !box.isEmpty else { return .zero }
        let kind = ann.kind.lowercased()
        if kind == "correct" {
            let s = AnnotatedWorksheetRenderer.correctCheckSize(for: box)
            return AnnotatedWorksheetRenderer.resolveCorrectionRect(
                wrongBox: box,
                explicitBox2d: ann.correctionBox2d,
                in: imgRect,
                badgeSize: CGSize(width: s, height: s),
                flipped: false
            )
        } else if kind == "wrong" {
            let metrics = AnnotatedWorksheetRenderer.correctionPillMetrics(text: ann.text, box: box)
            return AnnotatedWorksheetRenderer.resolveCorrectionRect(
                wrongBox: box,
                explicitBox2d: ann.correctionBox2d,
                in: imgRect,
                badgeSize: metrics.pillSize,
                flipped: false
            )
        }
        return .zero
    }

    private func hitTestAnnotation(at point: NSPoint) -> (index: Int, target: DragTarget)? {
        let imgRect = currentImageRect()
        guard !imgRect.isEmpty else { return nil }
        for idx in annotations.indices.reversed() {
            let ann = annotations[idx]
            let kind = ann.kind.lowercased()
            if kind != "unclear" && !showAnswers { continue }
            if kind == "wrong" || kind == "correct" {
                let corrRect = correctionRectForAnnotation(ann, in: imgRect)
                if !corrRect.isEmpty && corrRect.insetBy(dx: -6, dy: -6).contains(point) {
                    return (idx, .correctionBox)
                }
            }
            let box = AnnotatedWorksheetRenderer.normalizedBoxToRect(ann.box2d, in: imgRect, flipped: false)
            if box.insetBy(dx: -8, dy: -6).contains(point) {
                return (idx, .mainBox)
            }
        }
        return nil
    }

    private func hoverNoteText(for ann: VisionCardAnnotation) -> String {
        switch ann.kind.lowercased() {
        case "correct":
            return ann.note.isEmpty ? "✓ 答对了" : "✓ 答对了 · \(ann.note)"
        case "wrong":
            return ann.note.isEmpty ? "✗ 正确答案：\(ann.text)" : "✗ 正确答案：\(ann.text)（\(ann.note)）"
        case "unclear":
            if !ann.note.isEmpty && ann.note != ann.text {
                return "\(ann.text) · \(ann.note)"
            }
            return ann.text
        default:
            return !ann.note.isEmpty ? "\(ann.note) → \(ann.text)" : ann.text
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = hitTestAnnotation(at: pt) {
            let ann = annotations[hit.index]
            if hoveredID != ann.id {
                hoveredID = ann.id
                needsDisplay = true
                onHoverNoteChanged?(hoverNoteText(for: ann))
            }
        } else if hoveredID != nil {
            hoveredID = nil
            needsDisplay = true
            onHoverNoteChanged?(nil)
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredID != nil {
            hoveredID = nil
            needsDisplay = true
            onHoverNoteChanged?(nil)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let hit = hitTestAnnotation(at: pt) {
            let ann = annotations[hit.index]
            let imgRect = currentImageRect()
            draggingIndex = hit.index
            draggingTarget = hit.target
            dragStartPoint = pt
            if hit.target == .correctionBox {
                if let existing = ann.correctionBox2d, existing.count == 4 {
                    dragStartBox = existing
                } else {
                    let corrRect = correctionRectForAnnotation(ann, in: imgRect)
                    dragStartBox = AnnotatedWorksheetRenderer.rectToNormalizedBox(corrRect, in: imgRect, flipped: false)
                }
            } else {
                dragStartBox = ann.box2d
            }
            hoveredID = ann.id
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let idx = draggingIndex, idx < annotations.count else { return }
        let imgRect = currentImageRect()
        guard !imgRect.isEmpty else { return }
        let cur = convert(event.locationInWindow, from: nil)
        let startRect = AnnotatedWorksheetRenderer.normalizedBoxToRect(dragStartBox, in: imgRect, flipped: false)
        var moved = startRect.offsetBy(dx: cur.x - dragStartPoint.x, dy: cur.y - dragStartPoint.y)
        moved.origin.x = max(imgRect.minX, min(imgRect.maxX - moved.width, moved.origin.x))
        moved.origin.y = max(imgRect.minY, min(imgRect.maxY - moved.height, moved.origin.y))
        let norm = AnnotatedWorksheetRenderer.rectToNormalizedBox(moved, in: imgRect, flipped: false)
        if draggingTarget == .correctionBox {
            annotations[idx].correctionBox2d = norm
        } else {
            annotations[idx].box2d = norm
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if draggingIndex != nil {
            draggingIndex = nil
            onAnnotationsChanged?(annotations)
        }
    }
}

@MainActor
final class AnnotatedWorksheetCanvasView: NSView {
    private let scrollView = NSScrollView()
    private let drawView = AnnotatedWorksheetDrawView()

    private(set) var baseImage: NSImage?
    private(set) var currentAnnotations: [VisionCardAnnotation] = []
    private(set) var inkColor: WorksheetInkColor = .crimson
    private(set) var showAnswers: Bool = true
    private(set) var isActualSize: Bool = false

    var onAnnotationsChanged: (([VisionCardAnnotation]) -> Void)?
    var onHoverNoteChanged: ((String?) -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.09, blue: 0.12, alpha: 0.92).cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        drawView.onAnnotationsChanged = { [weak self] updated in
            guard let self = self else { return }
            self.currentAnnotations = updated
            self.onAnnotationsChanged?(updated)
        }
        drawView.onHoverNoteChanged = { [weak self] note in
            self?.onHoverNoteChanged?(note)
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
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func configure(image: NSImage, annotations: [VisionCardAnnotation], ink: WorksheetInkColor = .crimson, showAnswers: Bool = true) {
        self.baseImage = image
        self.currentAnnotations = annotations
        self.inkColor = ink
        self.showAnswers = showAnswers
        self.isActualSize = false

        drawView.baseImage = image
        drawView.annotations = annotations
        drawView.ink = ink
        drawView.showAnswers = showAnswers
        drawView.isActualSize = false
        updateDocumentLayout(centerScroll: true)
    }

    func setShowAnswers(_ show: Bool) {
        showAnswers = show
        drawView.showAnswers = show
        drawView.needsDisplay = true
    }

    func setInkColor(_ ink: WorksheetInkColor) {
        inkColor = ink
        drawView.ink = ink
        drawView.needsDisplay = true
    }

    func setActualSize(_ actual: Bool) {
        isActualSize = actual
        drawView.isActualSize = actual
        updateDocumentLayout(centerScroll: true)
    }

    override func layout() {
        super.layout()
        updateDocumentLayout(centerScroll: !isActualSize)
    }

    private func updateDocumentLayout(centerScroll: Bool) {
        let clipSize = scrollView.contentView.bounds.size
        guard clipSize.width > 4, clipSize.height > 4 else { return }

        let targetSize: NSSize
        if isActualSize, let imgSize = baseImage?.size, imgSize.width > 0, imgSize.height > 0 {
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
            let sx = max(0, (targetSize.width - clipSize.width) * 0.5)
            let sy = max(0, (targetSize.height - clipSize.height) * 0.5)
            scrollView.contentView.scroll(to: NSPoint(x: sx, y: sy))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}
