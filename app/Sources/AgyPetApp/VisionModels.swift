import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Shared Plan A Constants & Palette

enum CaptureConstants {
    static let confirmTimeoutSec: TimeInterval = 6.0
    static let screenPickerTimeoutSec: TimeInterval = 12.0
    static let cameraTimeoutSec: TimeInterval = 60.0
    static let cameraReviewTimeoutSec: TimeInterval = 60.0
    static let cameraCountdownSeconds: Int = 3
    static let cameraFirstFrameFallbackSec: TimeInterval = 1.2
    static let screenHighlightAutoCaptureSec: TimeInterval = 1.5
    static let retakeWindowSec: TimeInterval = 1.5
    static let minCropDimensionPx: CGFloat = 16.0
    static let maxImageLongEdgePx: CGFloat = 1600.0
    static let jpegQuality: CGFloat = 0.85

    static let hudBackgroundColor = NSColor(calibratedRed: 0.063, green: 0.078, blue: 0.110, alpha: 0.92)
    static let hudCardColor = NSColor(calibratedRed: 0.095, green: 0.116, blue: 0.160, alpha: 0.96)
    static let hudBorderColor = NSColor(calibratedWhite: 1.0, alpha: 0.16)
    static let hudTextColor = NSColor(calibratedRed: 0.953, green: 0.957, blue: 0.965, alpha: 1.0)
    static let hudSecondaryTextColor = NSColor(calibratedRed: 0.76, green: 0.80, blue: 0.86, alpha: 1.0)
    static let hudAccentColor = NSColor(calibratedRed: 0.28, green: 0.67, blue: 0.99, alpha: 1.0)
    static let hudAccentFillColor = NSColor(calibratedRed: 0.18, green: 0.50, blue: 0.86, alpha: 0.95)
    static let hudDangerColor = NSColor(calibratedRed: 0.95, green: 0.36, blue: 0.36, alpha: 1.0)
    static let hudWarningColor = NSColor(calibratedRed: 0.96, green: 0.72, blue: 0.24, alpha: 1.0)
}

// MARK: - Wire Contract Models (Locked with Go Daemon)

enum CaptureMode: String, Codable, Equatable, Sendable {
    case camera
    case screen
    case ask
}

enum CaptureTargetHint: String, Codable, Equatable, Sendable {
    case activeWindow = "active_window"
    case focusedScreen = "focused_screen"
    case ambiguous
}

enum CaptureSource: String, Codable, Equatable, Sendable {
    case camera
    case screen
}

enum CaptureResultStatus: String, Codable, Equatable, Sendable {
    case ok
    case textOnly = "text_only"
    case cancelled
    case denied
    case timeout
    case blockedSensitive = "blocked_sensitive"
    case error
}

struct CaptureRequestEvent: Codable, Equatable, Sendable {
    let eventId: String
    let gen: UInt64
    let mode: String
    let targetHint: String?
    let framingTip: String?
    let originalText: String?
    let expiresInMs: Int?

    var resolvedMode: CaptureMode {
        CaptureMode(rawValue: mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .ask
    }

    var resolvedTargetHint: CaptureTargetHint {
        guard let raw = targetHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              let hint = CaptureTargetHint(rawValue: raw) else {
            return .focusedScreen
        }
        return hint
    }

    var resolvedTimeoutSec: TimeInterval {
        if let ms = expiresInMs, ms > 0 {
            return max(1.0, min(60.0, Double(ms) / 1000.0))
        }
        switch resolvedMode {
        case .ask:
            return CaptureConstants.confirmTimeoutSec
        case .camera:
            return CaptureConstants.cameraTimeoutSec
        case .screen:
            return CaptureConstants.screenPickerTimeoutSec
        }
    }
}

struct CaptureCancelEvent: Codable, Equatable, Sendable {
    let eventId: String
    let gen: UInt64
    let reason: String
}

struct CaptureMeta: Codable, Equatable, Sendable {
    let displayId: UInt32?
    let width: Int
    let height: Int
}

struct CaptureResultPayload: Codable, Equatable, Sendable {
    let gen: UInt64
    let status: String
    let source: String?
    let mimeType: String?
    let imageBase64: String?
    let reason: String?
    let meta: CaptureMeta?

    static func ok(
        gen: UInt64,
        source: CaptureSource,
        encoded: EncodedCaptureImage,
        displayId: CGDirectDisplayID? = nil
    ) -> CaptureResultPayload {
        CaptureResultPayload(
            gen: gen,
            status: CaptureResultStatus.ok.rawValue,
            source: source.rawValue,
            mimeType: encoded.mimeType,
            imageBase64: encoded.base64,
            reason: "",
            meta: CaptureMeta(
                displayId: displayId.map { UInt32($0) },
                width: encoded.width,
                height: encoded.height
            )
        )
    }

    static func textOnly(gen: UInt64, reason: String) -> CaptureResultPayload {
        CaptureResultPayload(
            gen: gen,
            status: CaptureResultStatus.textOnly.rawValue,
            source: nil,
            mimeType: nil,
            imageBase64: nil,
            reason: reason,
            meta: nil
        )
    }

    static func cancelled(gen: UInt64, reason: String, source: CaptureSource? = nil) -> CaptureResultPayload {
        CaptureResultPayload(
            gen: gen,
            status: CaptureResultStatus.cancelled.rawValue,
            source: source?.rawValue,
            mimeType: nil,
            imageBase64: nil,
            reason: reason,
            meta: nil
        )
    }

    static func denied(gen: UInt64, source: CaptureSource, reason: String) -> CaptureResultPayload {
        CaptureResultPayload(
            gen: gen,
            status: CaptureResultStatus.denied.rawValue,
            source: source.rawValue,
            mimeType: nil,
            imageBase64: nil,
            reason: reason,
            meta: nil
        )
    }

    static func timeout(gen: UInt64, source: CaptureSource? = nil, reason: String) -> CaptureResultPayload {
        CaptureResultPayload(
            gen: gen,
            status: CaptureResultStatus.timeout.rawValue,
            source: source?.rawValue,
            mimeType: nil,
            imageBase64: nil,
            reason: reason,
            meta: nil
        )
    }

    static func blockedSensitive(gen: UInt64, source: CaptureSource, reason: String) -> CaptureResultPayload {
        CaptureResultPayload(
            gen: gen,
            status: CaptureResultStatus.blockedSensitive.rawValue,
            source: source.rawValue,
            mimeType: nil,
            imageBase64: nil,
            reason: reason,
            meta: nil
        )
    }

    static func error(gen: UInt64, source: CaptureSource? = nil, reason: String) -> CaptureResultPayload {
        CaptureResultPayload(
            gen: gen,
            status: CaptureResultStatus.error.rawValue,
            source: source?.rawValue,
            mimeType: nil,
            imageBase64: nil,
            reason: reason,
            meta: nil
        )
    }
}

// MARK: - Multi-Display Coordinate Conversion

enum CaptureGeometry {
    /// Converts a global AppKit rect (origin at bottom-left of primary screen)
    /// into a global ScreenCaptureKit / Quartz rect (origin at top-left of primary screen).
    static func appKitToScreenCaptureRect(_ appKitRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let flippedY = primaryScreenHeight - (appKitRect.origin.y + appKitRect.size.height)
        return CGRect(
            x: appKitRect.origin.x,
            y: flippedY,
            width: max(0, appKitRect.size.width),
            height: max(0, appKitRect.size.height)
        )
    }

    /// Converts a global AppKit rect into a display-local top-left rect (points) for SCStreamConfiguration.sourceRect.
    static func appKitToDisplayLocalRect(_ appKitRect: CGRect, displayFrameAppKit: CGRect) -> CGRect {
        let clipped = appKitRect.intersection(displayFrameAppKit)
        guard !clipped.isNull, !clipped.isEmpty else { return .zero }
        let localX = clipped.origin.x - displayFrameAppKit.origin.x
        let localY = displayFrameAppKit.maxY - clipped.maxY
        return CGRect(x: localX, y: localY, width: clipped.width, height: clipped.height)
    }

    /// Converts an AppKit view-local rect inside a non-flipped NSView covering the display
    /// into a display-local top-left rect (points).
    static func viewLocalToDisplayLocalTopLeft(_ viewRect: CGRect, displaySizePoints: CGSize) -> CGRect {
        let clampedX = max(0, min(displaySizePoints.width, viewRect.minX))
        let clampedMaxX = max(clampedX, min(displaySizePoints.width, viewRect.maxX))
        let clampedMinY = max(0, min(displaySizePoints.height, viewRect.minY))
        let clampedMaxY = max(clampedMinY, min(displaySizePoints.height, viewRect.maxY))
        return CGRect(
            x: clampedX,
            y: displaySizePoints.height - clampedMaxY,
            width: clampedMaxX - clampedX,
            height: clampedMaxY - clampedMinY
        )
    }

    /// Returns the CGDirectDisplayID associated with an NSScreen.
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(num.uint32Value)
        }
        return CGMainDisplayID()
    }

    /// Height of the primary display (the screen anchored at origin (0, 0) in AppKit coordinates).
    static func primaryScreenHeight(screens: [NSScreen] = NSScreen.screens) -> CGFloat {
        if let primary = screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return screens.first?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height
    }

    /// Chooses the most natural target screen: mouse cursor screen -> pet anchor screen -> main -> first.
    static func focusedScreen(for petFrame: NSRect?, screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        if let byMouse = screens.first(where: { $0.frame.contains(mouse) }) {
            return byMouse
        }
        if let petFrame = petFrame {
            let center = NSPoint(x: petFrame.midX, y: petFrame.midY)
            if let byPet = screens.first(where: { $0.frame.contains(center) }) {
                return byPet
            }
        }
        return NSScreen.main ?? screens.first
    }

    /// Keeps an overlay panel strictly inside the given visible frame with margin.
    static func clampFrame(_ frame: NSRect, within visibleFrame: NSRect, margin: CGFloat = 12) -> NSRect {
        let maxW = max(120, visibleFrame.width - margin * 2)
        let maxH = max(48, visibleFrame.height - margin * 2)
        let width = min(frame.width, maxW)
        let height = min(frame.height, maxH)
        let minX = visibleFrame.minX + margin
        let maxX = visibleFrame.maxX - width - margin
        let minY = visibleFrame.minY + margin
        let maxY = visibleFrame.maxY - height - margin
        let x = max(minX, min(maxX, frame.origin.x))
        let y = max(minY, min(maxY, frame.origin.y))
        return NSRect(x: round(x), y: round(y), width: round(width), height: round(height))
    }

    /// Computes a centered, spacious stage frame clamped strictly inside visible bounds with safe margins.
    static func centeredStageFrame(
        preferredSize: NSSize,
        in visibleFrame: NSRect,
        maxRatio: CGFloat = 0.84,
        margin: CGFloat = 24
    ) -> NSRect {
        let maxW = max(320, min(visibleFrame.width - margin * 2, visibleFrame.width * maxRatio))
        let maxH = max(240, min(visibleFrame.height - margin * 2, visibleFrame.height * maxRatio))
        let width = min(preferredSize.width, maxW)
        let height = min(preferredSize.height, maxH)
        let x = visibleFrame.midX - width * 0.5
        let y = visibleFrame.midY - height * 0.5
        return clampFrame(NSRect(x: x, y: y, width: width, height: height), within: visibleFrame, margin: margin)
    }

    /// Computes a non-occluding HUD slot near the pet window, clamped to visible bounds.
    static func hudOriginNearPet(size: NSSize, petFrame: NSRect?, on screen: NSScreen) -> NSRect {
        let visible = screen.visibleFrame
        let rawOrigin: NSPoint
        if let pet = petFrame, screen.frame.intersects(pet) {
            let preferLeft = pet.midX > visible.midX
            let x = preferLeft ? (pet.minX - size.width - 14) : (pet.maxX + 14)
            let y = pet.midY - size.height * 0.5
            rawOrigin = NSPoint(x: x, y: y)
        } else {
            rawOrigin = NSPoint(
                x: visible.midX - size.width * 0.5,
                y: visible.minY + 86
            )
        }
        return clampFrame(NSRect(origin: rawOrigin, size: size), within: visible, margin: 16)
    }
}

// MARK: - Privacy & Sensitive Window Guard

struct CaptureSensitivityResult: Equatable, Sendable {
    let blocked: Bool
    let reason: String?
    let matchedTarget: String?

    static let allowed = CaptureSensitivityResult(blocked: false, reason: nil, matchedTarget: nil)
}

enum CapturePrivacy {
    /// Mirrors DictationInjector's bundle blacklist for non-MainActor display scanning and pure checks.
    static let sensitiveBundlePrefixes: [String] = [
        "com.1password.",
        "com.agilebits.onepassword",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "com.bitwarden.",
        "com.lastpass.",
        "org.keepassxc.keepassxc",
        "com.dashlane.",
        "com.apple.securityagent",
        "com.apple.localauthentication",
        "com.apple.authkit"
    ]

    /// Lowercased app owner name keywords for secondary-display CGWindowList scanning.
    static let sensitiveAppNameKeywords: [String] = [
        "1password",
        "bitwarden",
        "keychain",
        "钥匙串",
        "keepassxc",
        "lastpass",
        "dashlane",
        "securityagent",
        "passwords",
        "密码"
    ]

    /// Pure sensitive-app check by bundle ID and/or app name.
    static func isSensitiveApp(bundleID: String, appName: String) -> Bool {
        let lowerBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerBundle.isEmpty && sensitiveBundlePrefixes.contains(where: { lowerBundle.hasPrefix($0) }) {
            return true
        }
        let lowerName = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerName.isEmpty && sensitiveAppNameKeywords.contains(where: { lowerName.contains($0) }) {
            return true
        }
        return false
    }

    /// Reuses DictationInjector.evaluateSensitivity on MainActor for foreground checks.
    @MainActor
    static func evaluateForeground(
        bundleID: String,
        appName: String,
        focusedRole: String = "",
        focusedSubrole: String = ""
    ) -> CaptureSensitivityResult {
        let base = DictationInjector.evaluateSensitivity(
            bundleID: bundleID,
            appName: appName,
            focusedRole: focusedRole,
            focusedSubrole: focusedSubrole
        )
        if base.blocked {
            let label = appName.isEmpty ? (bundleID.isEmpty ? focusedRole : bundleID) : appName
            return CaptureSensitivityResult(
                blocked: true,
                reason: "检测到敏感内容（\(label)），已阻止自动截屏；如需局部内容请手动框选非敏感区域",
                matchedTarget: label
            )
        }
        if isSensitiveApp(bundleID: bundleID, appName: appName) {
            let label = appName.isEmpty ? bundleID : appName
            return CaptureSensitivityResult(
                blocked: true,
                reason: "检测到敏感应用「\(label)」，已阻止自动截屏；如需局部内容请手动框选非敏感区域",
                matchedTarget: label
            )
        }
        return .allowed
    }

    /// Non-blocking foreground check (never prompts for Accessibility).
    @MainActor
    static func inspectForegroundWindow() -> CaptureSensitivityResult {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName ?? ""
        let bundleID = frontApp?.bundleIdentifier ?? ""

        let appCheck = evaluateForeground(bundleID: bundleID, appName: appName)
        if appCheck.blocked {
            return appCheck
        }

        if AXIsProcessTrusted() {
            let sysWide = AXUIElementCreateSystemWide()
            var focusedRef: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
            if err == .success, let focusedVal = focusedRef, CFGetTypeID(focusedVal) == AXUIElementGetTypeID() {
                let focusedEl = focusedVal as! AXUIElement
                var roleRef: CFTypeRef?
                var subroleRef: CFTypeRef?
                let role = (AXUIElementCopyAttributeValue(focusedEl, kAXRoleAttribute as CFString, &roleRef) == .success)
                    ? (roleRef as? String ?? "") : ""
                let subrole = (AXUIElementCopyAttributeValue(focusedEl, kAXSubroleAttribute as CFString, &subroleRef) == .success)
                    ? (subroleRef as? String ?? "") : ""
                return evaluateForeground(
                    bundleID: bundleID,
                    appName: appName,
                    focusedRole: role,
                    focusedSubrole: subrole
                )
            }
        }

        return .allowed
    }

    /// Scans visible on-screen windows intersecting `displayBoundsQuartz` for sensitive apps (covers secondary displays).
    static func findSensitiveWindowOwners(on displayBoundsQuartz: CGRect, excludingPID: pid_t) -> [String] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var found: [String] = []
        var seen = Set<String>()
        for info in list {
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            if pid == excludingPID || pid == 0 { continue }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 20, bounds.height >= 20,
                  bounds.intersects(displayBoundsQuartz) else {
                continue
            }

            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            if isSensitiveApp(bundleID: bundleID, appName: ownerName) {
                let label = ownerName.isEmpty ? bundleID : ownerName
                if seen.insert(label).inserted {
                    found.append(label)
                }
            }
        }
        return found
    }
}

// MARK: - In-Memory Image Scaling & JPEG Encoding (Zero Disk Writes)

struct EncodedCaptureImage: Equatable, Sendable {
    let data: Data
    let base64: String
    let mimeType: String
    let width: Int
    let height: Int
}

enum CaptureImageEncoder {
    /// Computes aspect-preserving target dimensions with long edge <= `maxLongEdge`. Never upscales.
    static func scaledSize(for size: CGSize, maxLongEdge: CGFloat = CaptureConstants.maxImageLongEdgePx) -> CGSize {
        let w = size.width
        let h = size.height
        guard w > 0, h > 0, maxLongEdge > 0 else { return .zero }
        let longEdge = max(w, h)
        if longEdge <= maxLongEdge {
            return CGSize(width: round(w), height: round(h))
        }
        let scale = maxLongEdge / longEdge
        return CGSize(width: max(1, round(w * scale)), height: max(1, round(h * scale)))
    }

    /// Resizes `cgImage` in memory (if long edge > `maxLongEdge`) and encodes JPEG at `quality`.
    static func encodeJPEG(
        _ cgImage: CGImage,
        maxLongEdge: CGFloat = CaptureConstants.maxImageLongEdgePx,
        quality: CGFloat = CaptureConstants.jpegQuality
    ) -> EncodedCaptureImage? {
        let srcSize = CGSize(width: cgImage.width, height: cgImage.height)
        let dstSize = scaledSize(for: srcSize, maxLongEdge: maxLongEdge)
        let dstW = Int(dstSize.width)
        let dstH = Int(dstSize.height)
        guard dstW > 0, dstH > 0 else { return nil }

        let targetImage: CGImage
        if dstW == cgImage.width && dstH == cgImage.height {
            targetImage = cgImage
        } else {
            guard let resized = resize(cgImage, toWidth: dstW, height: dstH) else {
                return nil
            }
            targetImage = resized
        }

        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            outData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let clampedQuality = max(0.1, min(1.0, quality))
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality
        ]
        CGImageDestinationAddImage(dest, targetImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }

        let data = outData as Data
        return EncodedCaptureImage(
            data: data,
            base64: data.base64EncodedString(),
            mimeType: "image/jpeg",
            width: targetImage.width,
            height: targetImage.height
        )
    }

    /// Decodes raw image bytes (e.g. from AVCapturePhoto), honors EXIF orientation, resizes and JPEG-encodes in memory.
    static func encodeJPEG(
        from imageData: Data,
        maxLongEdge: CGFloat = CaptureConstants.maxImageLongEdgePx,
        quality: CGFloat = CaptureConstants.jpegQuality
    ) -> EncodedCaptureImage? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(1, round(maxLongEdge)))
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return encodeJPEG(thumb, maxLongEdge: maxLongEdge, quality: quality)
    }

    /// Crops a display CGImage using a display-local top-left rectangle expressed in points.
    static func cropDisplayImage(
        _ cgImage: CGImage,
        localTopLeftRect: CGRect,
        displaySizePoints: CGSize
    ) -> CGImage? {
        guard displaySizePoints.width > 0, displaySizePoints.height > 0 else { return nil }
        let scaleX = CGFloat(cgImage.width) / displaySizePoints.width
        let scaleY = CGFloat(cgImage.height) / displaySizePoints.height
        let pixelRect = CGRect(
            x: localTopLeftRect.origin.x * scaleX,
            y: localTopLeftRect.origin.y * scaleY,
            width: localTopLeftRect.width * scaleX,
            height: localTopLeftRect.height * scaleY
        ).integral.intersection(CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
        guard !pixelRect.isNull, pixelRect.width >= 1, pixelRect.height >= 1 else { return nil }
        return cgImage.cropping(to: pixelRect)
    }

    static func makeNSImage(from encoded: EncodedCaptureImage) -> NSImage? {
        NSImage(data: encoded.data)
    }

    private static func resize(_ image: CGImage, toWidth width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}

// MARK: - Generation Guard (Stale Event & Post-Cancel Defense)

struct CaptureGenerationGuard: Equatable, Sendable {
    private(set) var activeGen: UInt64?
    private(set) var lastCancelledGen: UInt64 = 0

    mutating func begin(gen: UInt64) {
        activeGen = gen
    }

    mutating func cancel(gen: UInt64?) {
        if let gen = gen, gen > 0 {
            lastCancelledGen = max(lastCancelledGen, gen)
            if activeGen == gen {
                activeGen = nil
            }
        } else if let current = activeGen {
            lastCancelledGen = max(lastCancelledGen, current)
            activeGen = nil
        }
    }

    mutating func complete(gen: UInt64) {
        if activeGen == gen {
            activeGen = nil
        }
    }

    mutating func clear() {
        activeGen = nil
    }

    /// Returns true if an incoming capture request for `gen` is fresh and should be processed.
    func shouldAccept(gen: UInt64, activeTurnGen: UInt64, lastCompletedTurnGen: UInt64) -> Bool {
        guard gen > 0 else { return false }
        if gen <= lastCompletedTurnGen {
            return false
        }
        if activeTurnGen > 0 && gen < activeTurnGen {
            return false
        }
        if gen == lastCancelledGen {
            return false
        }
        return true
    }

    /// Returns true if a callback/timer still belongs to the currently active capture generation.
    func isCurrent(gen: UInt64) -> Bool {
        guard let activeGen = activeGen, activeGen > 0 else { return false }
        return activeGen == gen
    }
}

// MARK: - Thread-Safe One-Shot Continuation

final class OneShotContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        let cont = take()
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont = take()
        cont?.resume(throwing: error)
    }

    private func take() -> CheckedContinuation<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let cont = continuation
        continuation = nil
        return cont
    }
}
