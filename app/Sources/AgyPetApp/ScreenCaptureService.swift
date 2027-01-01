import Foundation
import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
@preconcurrency import ScreenCaptureKit

struct DisplayDescriptor: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    let index: Int
    let localizedName: String
    let appKitFrame: CGRect
    let quartzFrame: CGRect
    let backingScaleFactor: CGFloat
    let isPrimary: Bool

    var resolutionLabel: String {
        let pxW = Int(round(appKitFrame.width * backingScaleFactor))
        let pxH = Int(round(appKitFrame.height * backingScaleFactor))
        return "\(pxW)×\(pxH)"
    }
}

struct ScreenCaptureOutput: Sendable {
    let image: CGImage
    let displayID: CGDirectDisplayID
    let displaySizePoints: CGSize
    let sourceAppKitRect: CGRect
}

enum ScreenCaptureError: Error, LocalizedError, Equatable, Sendable {
    case permissionDenied
    case displayNotFound
    case captureFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "屏幕录制权限未授权"
        case .displayNotFound: return "未找到目标显示器"
        case .captureFailed(let msg): return "截屏失败：\(msg)"
        case .cancelled: return "截屏已取消"
        }
    }
}

@MainActor
protocol ScreenCaptureServicing: AnyObject {
    func hasPermission() -> Bool
    func requestPermission() -> Bool
    func availableDisplays() -> [DisplayDescriptor]
    func captureDisplay(displayID: CGDirectDisplayID, excludingWindowIDs: [CGWindowID]) async throws -> ScreenCaptureOutput
    func captureRegion(displayID: CGDirectDisplayID, localTopLeftRect: CGRect, excludingWindowIDs: [CGWindowID]) async throws -> ScreenCaptureOutput
    func captureFrozenFrame(displayID: CGDirectDisplayID, excludingWindowIDs: [CGWindowID]) async throws -> ScreenCaptureOutput
}

/// Lazy macOS 13+ screen capture service:
/// - Never triggers Screen Recording TCC prompts until requestPermission() is explicitly invoked.
/// - Excludes NSRunningApplication.current (pet + HUD overlays) and known sensitive apps from SCContentFilter.
/// - Uses SCScreenshotManager on macOS 14+ and single-frame SCStream (with CGDisplayCreateImage fallback) on macOS 13.
@MainActor
final class ScreenCaptureService: ScreenCaptureServicing {
    private final class SingleFrameStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
        private let lock = NSLock()
        private var captured = false
        private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        private let continuation: OneShotContinuation<CGImage>

        init(continuation: OneShotContinuation<CGImage>) {
            self.continuation = continuation
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen else { return }
            let shouldProcess: Bool
            lock.lock()
            if captured {
                shouldProcess = false
            } else {
                captured = true
                shouldProcess = true
            }
            lock.unlock()
            guard shouldProcess else { return }

            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                continuation.resume(throwing: ScreenCaptureError.captureFailed("missing_pixel_buffer"))
                return
            }
            let ciImage = CIImage(cvImageBuffer: pixelBuffer)
            guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
                continuation.resume(throwing: ScreenCaptureError.captureFailed("ciimage_render_failed"))
                return
            }
            continuation.resume(returning: cgImage)
        }
    }

    func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    func requestPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    func availableDisplays() -> [DisplayDescriptor] {
        let screens = NSScreen.screens
        let primaryH = CaptureGeometry.primaryScreenHeight(screens: screens)
        return screens.enumerated().map { idx, screen in
            let id = CaptureGeometry.displayID(for: screen)
            let quartz = CaptureGeometry.appKitToScreenCaptureRect(screen.frame, primaryScreenHeight: primaryH)
            let rawName = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.isEmpty ? "显示器 \(idx + 1)" : rawName
            return DisplayDescriptor(
                displayID: id,
                index: idx + 1,
                localizedName: name,
                appKitFrame: screen.frame,
                quartzFrame: quartz,
                backingScaleFactor: max(1.0, screen.backingScaleFactor),
                isPrimary: screen.frame.origin == .zero
            )
        }
    }

    func captureDisplay(
        displayID: CGDirectDisplayID,
        excludingWindowIDs: [CGWindowID] = []
    ) async throws -> ScreenCaptureOutput {
        try await performCapture(
            displayID: displayID,
            localTopLeftRect: nil,
            excludingWindowIDs: excludingWindowIDs
        )
    }

    func captureRegion(
        displayID: CGDirectDisplayID,
        localTopLeftRect: CGRect,
        excludingWindowIDs: [CGWindowID] = []
    ) async throws -> ScreenCaptureOutput {
        try await performCapture(
            displayID: displayID,
            localTopLeftRect: localTopLeftRect,
            excludingWindowIDs: excludingWindowIDs
        )
    }

    func captureFrozenFrame(
        displayID: CGDirectDisplayID,
        excludingWindowIDs: [CGWindowID] = []
    ) async throws -> ScreenCaptureOutput {
        try await performCapture(
            displayID: displayID,
            localTopLeftRect: nil,
            excludingWindowIDs: excludingWindowIDs
        )
    }

    // MARK: - Core Capture Pipeline

    private func performCapture(
        displayID: CGDirectDisplayID,
        localTopLeftRect: CGRect?,
        excludingWindowIDs: [CGWindowID]
    ) async throws -> ScreenCaptureOutput {
        guard hasPermission() else {
            throw ScreenCaptureError.permissionDenied
        }
        guard let descriptor = availableDisplays().first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.displayNotFound
        }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenCaptureError.displayNotFound
        }

        let currentPID = NSRunningApplication.current.processIdentifier
        let excludedApps = content.applications.filter { app in
            if app.processID == currentPID { return true }
            return CapturePrivacy.isSensitiveApp(bundleID: app.bundleIdentifier, appName: app.applicationName)
        }

        let excludedWindowSet = Set(excludingWindowIDs)
        let extraWindowsToExclude = content.windows.filter { excludedWindowSet.contains($0.windowID) }
        // SCContentFilter(display:excludingApplications:exceptingWindows:) excludes apps cleanly.
        // We also support explicit window exclusions via the display+excludingWindows initializer when needed.
        let filter: SCContentFilter
        if extraWindowsToExclude.isEmpty {
            filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
        } else {
            let excludedAppPIDs = Set(excludedApps.map(\.processID))
            let combinedExcludedWindows = content.windows.filter { win in
                if excludedWindowSet.contains(win.windowID) { return true }
                if let app = win.owningApplication, excludedAppPIDs.contains(app.processID) { return true }
                return false
            }
            filter = SCContentFilter(display: scDisplay, excludingWindows: combinedExcludedWindows)
        }

        let sourceRect: CGRect
        if let rect = localTopLeftRect {
            let full = CGRect(origin: .zero, size: descriptor.appKitFrame.size)
            let clipped = rect.intersection(full)
            guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else {
                throw ScreenCaptureError.captureFailed("invalid_crop_rect")
            }
            sourceRect = clipped
        } else {
            sourceRect = CGRect(origin: .zero, size: descriptor.appKitFrame.size)
        }

        // Capture slightly above 1280px cap when possible so downscaling remains crisp
        let pixelTarget = CaptureImageEncoder.scaledSize(
            for: CGSize(
                width: sourceRect.width * descriptor.backingScaleFactor,
                height: sourceRect.height * descriptor.backingScaleFactor
            ),
            maxLongEdge: 1920
        )

        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = max(1, Int(pixelTarget.width))
        config.height = max(1, Int(pixelTarget.height))
        config.showsCursor = false
        config.capturesAudio = false

        let cgImage: CGImage
        if #available(macOS 14.0, *) {
            cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } else {
            cgImage = try await captureSingleFrameFallback(
                displayID: displayID,
                filter: filter,
                config: config,
                localTopLeftRect: localTopLeftRect,
                displaySizePoints: descriptor.appKitFrame.size
            )
        }

        let appKitSource = CGRect(
            x: descriptor.appKitFrame.origin.x + sourceRect.origin.x,
            y: descriptor.appKitFrame.maxY - sourceRect.maxY,
            width: sourceRect.width,
            height: sourceRect.height
        )
        return ScreenCaptureOutput(
            image: cgImage,
            displayID: displayID,
            displaySizePoints: descriptor.appKitFrame.size,
            sourceAppKitRect: appKitSource
        )
    }

    private func captureSingleFrameFallback(
        displayID: CGDirectDisplayID,
        filter: SCContentFilter,
        config: SCStreamConfiguration,
        localTopLeftRect: CGRect?,
        displaySizePoints: CGSize
    ) async throws -> CGImage {
        do {
            return try await captureViaSingleFrameSCStream(filter: filter, config: config)
        } catch {
            // macOS 13 fallback to CGDisplayCreateImage if SCStream stalls
            guard let fullImage = CGDisplayCreateImage(displayID) else {
                throw ScreenCaptureError.captureFailed("scstream_and_cgdisplay_failed")
            }
            if let rect = localTopLeftRect,
               let cropped = CaptureImageEncoder.cropDisplayImage(
                   fullImage,
                   localTopLeftRect: rect,
                   displaySizePoints: displaySizePoints
               ) {
                return cropped
            }
            return fullImage
        }
    }

    private func captureViaSingleFrameSCStream(
        filter: SCContentFilter,
        config: SCStreamConfiguration
    ) async throws -> CGImage {
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let queue = DispatchQueue(label: "com.agypet.screen.singleframe", qos: .userInitiated)

        let image: CGImage = try await withCheckedThrowingContinuation { continuation in
            let oneShot = OneShotContinuation(continuation)
            let output = SingleFrameStreamOutput(continuation: oneShot)

            do {
                try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            } catch {
                oneShot.resume(throwing: error)
                return
            }

            stream.startCapture { err in
                if let err = err {
                    oneShot.resume(throwing: err)
                }
            }

            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2.0) {
                oneShot.resume(throwing: ScreenCaptureError.captureFailed("scstream_timeout"))
            }
        }

        try? await stream.stopCapture()
        return image
    }
}
