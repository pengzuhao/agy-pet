import XCTest
import AppKit
import CoreGraphics
import Carbon
@preconcurrency import AVFoundation
@testable import AgyPetApp

@MainActor
final class VisionCaptureTests: XCTestCase {

    // MARK: - Mocks

    private final class MockCameraService: CameraCaptureServicing {
        var status: CameraAccessStatus = .authorized
        var grantAccess = true
        var isRunning: Bool = false
        var startPreviewCount = 0
        var stopAndTeardownCount = 0
        var captureCount = 0
        var requestAccessCount = 0
        var photoData: Data = VisionCaptureTests.makeTestJPEGData(width: 1600, height: 1000)
        var capturedFirstFrameCallback: (@MainActor () -> Void)?

        func authorizationStatus() -> CameraAccessStatus { status }

        func requestAccess() async -> Bool {
            requestAccessCount += 1
            if grantAccess { status = .authorized }
            return grantAccess
        }

        func makePreviewLayer() -> AVCaptureVideoPreviewLayer? { nil }

        func startPreview(onFirstFrame: @escaping @MainActor () -> Void) throws {
            startPreviewCount += 1
            isRunning = true
            capturedFirstFrameCallback = onFirstFrame
        }

        func fireFirstFrame() {
            let cb = capturedFirstFrameCallback
            capturedFirstFrameCallback = nil
            cb?()
        }

        func capturePhotoData() async throws -> Data {
            captureCount += 1
            return photoData
        }

        func stopAndTeardown() {
            stopAndTeardownCount += 1
            isRunning = false
            capturedFirstFrameCallback = nil
        }
    }

    private final class MockScreenService: ScreenCaptureServicing {
        var permission = true
        var requestPermissionResult = true
        var requestPermissionCount = 0
        var displays: [DisplayDescriptor] = []
        var capturedDisplayIDs: [CGDirectDisplayID] = []
        var frozenDisplayIDs: [CGDirectDisplayID] = []
        var testImage: CGImage = VisionCaptureTests.makeTestCGImage(width: 2560, height: 1440)

        func hasPermission() -> Bool { permission }

        func requestPermission() -> Bool {
            requestPermissionCount += 1
            permission = requestPermissionResult
            return requestPermissionResult
        }

        func availableDisplays() -> [DisplayDescriptor] { displays }

        func captureDisplay(displayID: CGDirectDisplayID, excludingWindowIDs: [CGWindowID]) async throws -> ScreenCaptureOutput {
            capturedDisplayIDs.append(displayID)
            let d = displays.first(where: { $0.displayID == displayID })!
            return ScreenCaptureOutput(
                image: testImage,
                displayID: displayID,
                displaySizePoints: d.appKitFrame.size,
                sourceAppKitRect: d.appKitFrame
            )
        }

        func captureRegion(displayID: CGDirectDisplayID, localTopLeftRect: CGRect, excludingWindowIDs: [CGWindowID]) async throws -> ScreenCaptureOutput {
            try await captureDisplay(displayID: displayID, excludingWindowIDs: excludingWindowIDs)
        }

        func captureFrozenFrame(displayID: CGDirectDisplayID, excludingWindowIDs: [CGWindowID]) async throws -> ScreenCaptureOutput {
            frozenDisplayIDs.append(displayID)
            let d = displays.first(where: { $0.displayID == displayID })!
            return ScreenCaptureOutput(
                image: testImage,
                displayID: displayID,
                displaySizePoints: d.appKitFrame.size,
                sourceAppKitRect: d.appKitFrame
            )
        }
    }

    private final class SpyOverlayController: CaptureOverlayControlling {
        var onSystemInterrupt: ((String) -> Void)?
        var isAnyOverlayVisible = false
        var activeWindowNumbers: [Int] = [1001]

        var shownViews: [String] = []
        var hideAllCount = 0
        var lastAntiScreenshare: Bool?
        var lastCountdown: Int?

        var onCameraStartCountdown: (() -> Void)?
        var onCameraSnapNow: (() -> Void)?
        var onCameraResetCountdown: (() -> Void)?
        var isCameraCountdownActive = false
        var onReviewConfirmSend: (() -> Void)?
        var onReviewRetake: (() -> Void)?
        var onReviewCancel: (() -> Void)?
        var onConfirmCamera: (() -> Void)?
        var onConfirmScreen: (() -> Void)?
        var onConfirmTextOnly: (() -> Void)?
        var onConfirmCancel: (() -> Void)?
        var onHighlightStartCrop: (() -> Void)?
        var onCropComplete: ((CGRect) -> Void)?
        var onRetakeSendNow: (() -> Void)?
        var onRetakeAction: (() -> Void)?
        var onRetakeCancel: (() -> Void)?
        var onPermissionPrimary: (() -> Void)?

        func applyAntiScreenshare(_ enabled: Bool) { lastAntiScreenshare = enabled }
        func updatePetAnchor(petFrame: NSRect) {}

        func showConfirmationStrip(
            tip: String,
            timeoutSec: TimeInterval,
            onCamera: @escaping () -> Void,
            onScreen: @escaping () -> Void,
            onTextOnly: @escaping () -> Void,
            onCancel: @escaping () -> Void
        ) {
            isAnyOverlayVisible = true
            shownViews.append("confirm")
            onConfirmCamera = onCamera
            onConfirmScreen = onScreen
            onConfirmTextOnly = onTextOnly
            onConfirmCancel = onCancel
        }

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
            isAnyOverlayVisible = true
            shownViews.append("permission_\(source.rawValue)")
            onPermissionPrimary = onPrimaryAction
        }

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
            isAnyOverlayVisible = true
            isCameraCountdownActive = false
            shownViews.append("camera")
            onCameraStartCountdown = onStartCountdown
            onCameraSnapNow = onSnapNow
            onCameraResetCountdown = onResetCountdown
        }

        func setCameraCountdownActive(_ active: Bool) {
            isCameraCountdownActive = active
        }

        func updateCameraCountdown(_ seconds: Int?) {
            lastCountdown = seconds
        }

        func updateCameraStatus(_ text: String) {}

        func showCameraPhotoReview(
            image: NSImage?,
            infoText: String,
            timeoutSec: TimeInterval,
            onConfirmSend: @escaping () -> Void,
            onRetake: @escaping () -> Void,
            onCancel: @escaping () -> Void
        ) {
            isAnyOverlayVisible = true
            shownViews.append("camera_review")
            onReviewConfirmSend = onConfirmSend
            onReviewRetake = onRetake
            onReviewCancel = onCancel
        }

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
            isAnyOverlayVisible = true
            shownViews.append("highlight_\(display.displayID)")
            onHighlightStartCrop = onStartCrop
        }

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
            isAnyOverlayVisible = true
            shownViews.append("picker")
        }

        func showFreezeCrop(
            display: DisplayDescriptor,
            frozenImage: CGImage,
            tip: String,
            onCropComplete: @escaping (CGRect) -> Void,
            onCancel: @escaping () -> Void
        ) {
            isAnyOverlayVisible = true
            shownViews.append("crop_\(display.displayID)")
            self.onCropComplete = onCropComplete
        }

        func showRetakeStrip(
            thumbnail: NSImage?,
            source: CaptureSource,
            infoText: String,
            durationSec: TimeInterval,
            onSendNow: @escaping () -> Void,
            onRetake: @escaping () -> Void,
            onCancel: @escaping () -> Void
        ) {
            isAnyOverlayVisible = true
            shownViews.append("retake_\(source.rawValue)")
            onRetakeSendNow = onSendNow
            onRetakeAction = onRetake
            onRetakeCancel = onCancel
        }

        func hideAll() {
            isAnyOverlayVisible = false
            hideAllCount += 1
        }
    }

    // MARK: - Image Helpers

    private nonisolated static func makeTestCGImage(width: Int, height: Int) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(red: 1.0, green: 0.85, blue: 0.1, alpha: 1.0))
        ctx.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        return ctx.makeImage()!
    }

    private nonisolated static func makeTestJPEGData(width: Int, height: Int) -> Data {
        let img = makeTestCGImage(width: width, height: height)
        return CaptureImageEncoder.encodeJPEG(img, maxLongEdge: 4000, quality: 0.85)!.data
    }

    private static let sampleDisplays: [DisplayDescriptor] = [
        DisplayDescriptor(
            displayID: 1,
            index: 1,
            localizedName: "内置视网膜显示器",
            appKitFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            quartzFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            backingScaleFactor: 2.0,
            isPrimary: true
        ),
        DisplayDescriptor(
            displayID: 2,
            index: 2,
            localizedName: "Studio Display",
            appKitFrame: CGRect(x: 1440, y: -180, width: 2560, height: 1440),
            quartzFrame: CGRect(x: 1440, y: -360, width: 2560, height: 1440),
            backingScaleFactor: 2.0,
            isPrimary: false
        )
    ]

    private func waitAsync(_ seconds: TimeInterval = 0.08) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: - 1. Multi-Display Geometry Tests

    func testAppKitToScreenCaptureRectPrimaryAndSecondary() {
        let primaryH: CGFloat = 900

        // Primary full screen: AppKit (0,0,1440,900) -> Quartz (0,0,1440,900)
        let p = CaptureGeometry.appKitToScreenCaptureRect(CGRect(x: 0, y: 0, width: 1440, height: 900), primaryScreenHeight: primaryH)
        XCTAssertEqual(p, CGRect(x: 0, y: 0, width: 1440, height: 900))

        // Top-left box on primary screen: AppKit y=700, h=200 -> Quartz y=0
        let topBox = CaptureGeometry.appKitToScreenCaptureRect(CGRect(x: 100, y: 700, width: 300, height: 200), primaryScreenHeight: primaryH)
        XCTAssertEqual(topBox, CGRect(x: 100, y: 0, width: 300, height: 200))

        // Secondary display to the right & extending below/above primary
        let sec = CaptureGeometry.appKitToScreenCaptureRect(CGRect(x: 1440, y: -180, width: 2560, height: 1440), primaryScreenHeight: primaryH)
        XCTAssertEqual(sec, CGRect(x: 1440, y: -360, width: 2560, height: 1440))

        // Secondary display stacked directly above primary: AppKit y=900, h=1080 -> Quartz y=-1080
        let above = CaptureGeometry.appKitToScreenCaptureRect(CGRect(x: 0, y: 900, width: 1920, height: 1080), primaryScreenHeight: primaryH)
        XCTAssertEqual(above, CGRect(x: 0, y: -1080, width: 1920, height: 1080))
    }

    func testDisplayLocalRectConversions() {
        let displayFrame = CGRect(x: 1440, y: -180, width: 2560, height: 1440)
        let appKitSel = CGRect(x: 1540, y: 960, width: 400, height: 300) // top edge = 1260 = display maxY
        let local = CaptureGeometry.appKitToDisplayLocalRect(appKitSel, displayFrameAppKit: displayFrame)
        XCTAssertEqual(local, CGRect(x: 100, y: 0, width: 400, height: 300))

        let viewTopLeft = CaptureGeometry.viewLocalToDisplayLocalTopLeft(
            CGRect(x: 50, y: 700, width: 200, height: 100),
            displaySizePoints: CGSize(width: 1440, height: 900)
        )
        XCTAssertEqual(viewTopLeft, CGRect(x: 50, y: 100, width: 200, height: 100))
    }

    // MARK: - 2. JPEG Scaling & Encoding Tests

    func testImageEncoderScalesDownAndPreservesAspect() {
        let s1 = CaptureImageEncoder.scaledSize(for: CGSize(width: 2560, height: 1440), maxLongEdge: 1280)
        XCTAssertEqual(s1, CGSize(width: 1280, height: 720))

        let s2 = CaptureImageEncoder.scaledSize(for: CGSize(width: 1000, height: 2000), maxLongEdge: 1280)
        XCTAssertEqual(s2, CGSize(width: 640, height: 1280))

        // Never upscale smaller images
        let s3 = CaptureImageEncoder.scaledSize(for: CGSize(width: 640, height: 480), maxLongEdge: 1280)
        XCTAssertEqual(s3, CGSize(width: 640, height: 480))

        let large = Self.makeTestCGImage(width: 2560, height: 1440)
        let encoded = CaptureImageEncoder.encodeJPEG(large, maxLongEdge: 1280, quality: 0.8)
        XCTAssertNotNil(encoded)
        XCTAssertEqual(encoded?.mimeType, "image/jpeg")
        XCTAssertEqual(encoded?.width, 1280)
        XCTAssertEqual(encoded?.height, 720)
        XCTAssertGreaterThan(encoded?.base64.count ?? 0, 100)
        // JPEG magic bytes: 0xFF 0xD8
        let bytes = Array(encoded!.data.prefix(2))
        XCTAssertEqual(bytes, [0xFF, 0xD8])
    }

    // MARK: - 3. Privacy & Sensitivity Tests

    func testSensitivityDetectionCoversPasswordManagersAndSecureField() {
        XCTAssertTrue(CapturePrivacy.isSensitiveApp(bundleID: "com.1password.1password", appName: "1Password"))
        XCTAssertTrue(CapturePrivacy.isSensitiveApp(bundleID: "com.apple.keychainaccess", appName: "Keychain Access"))
        XCTAssertTrue(CapturePrivacy.isSensitiveApp(bundleID: "com.bitwarden.desktop", appName: "Bitwarden"))
        XCTAssertTrue(CapturePrivacy.isSensitiveApp(bundleID: "com.apple.Passwords", appName: "Passwords"))
        XCTAssertTrue(CapturePrivacy.isSensitiveApp(bundleID: "", appName: "钥匙串访问"))
        XCTAssertFalse(CapturePrivacy.isSensitiveApp(bundleID: "com.apple.dt.Xcode", appName: "Xcode"))

        XCTAssertTrue(CapturePrivacy.evaluateForeground(bundleID: "com.1password.1password", appName: "1Password").blocked)
        XCTAssertTrue(CapturePrivacy.evaluateForeground(bundleID: "com.apple.keychainaccess", appName: "Keychain").blocked)
        XCTAssertTrue(CapturePrivacy.evaluateForeground(bundleID: "com.bitwarden.desktop", appName: "Bitwarden").blocked)
        XCTAssertTrue(CapturePrivacy.evaluateForeground(
            bundleID: "com.google.Chrome",
            appName: "Chrome",
            focusedRole: "AXSecureTextField"
        ).blocked)
        XCTAssertFalse(CapturePrivacy.evaluateForeground(
            bundleID: "com.google.Chrome",
            appName: "Chrome",
            focusedRole: "AXTextField"
        ).blocked)
    }

    // MARK: - 4. Generation Guard Tests

    func testGenerationGuardRejectsStaleAndCancelledGenerations() {
        var guardState = CaptureGenerationGuard()
        XCTAssertFalse(guardState.shouldAccept(gen: 0, activeTurnGen: 0, lastCompletedTurnGen: 0))
        XCTAssertFalse(guardState.shouldAccept(gen: 5, activeTurnGen: 10, lastCompletedTurnGen: 4))
        XCTAssertFalse(guardState.shouldAccept(gen: 8, activeTurnGen: 0, lastCompletedTurnGen: 8))
        XCTAssertTrue(guardState.shouldAccept(gen: 12, activeTurnGen: 12, lastCompletedTurnGen: 10))

        guardState.begin(gen: 12)
        XCTAssertTrue(guardState.isCurrent(gen: 12))
        XCTAssertFalse(guardState.isCurrent(gen: 11))

        guardState.cancel(gen: 12)
        XCTAssertFalse(guardState.isCurrent(gen: 12))
        XCTAssertFalse(guardState.shouldAccept(gen: 12, activeTurnGen: 12, lastCompletedTurnGen: 10))
        XCTAssertTrue(guardState.shouldAccept(gen: 13, activeTurnGen: 13, lastCompletedTurnGen: 10))
    }

    // MARK: - 5. Wire Contract Round-Trip

    func testWireContractCodableRoundTrip() throws {
        let reqJSON = #"{"eventId":"cap-1","gen":42,"mode":"camera","targetHint":"active_window","framingTip":"正对标签","originalText":"拍一下看看","expiresInMs":20000}"#
        let req = try JSONDecoder().decode(CaptureRequestEvent.self, from: Data(reqJSON.utf8))
        XCTAssertEqual(req.gen, 42)
        XCTAssertEqual(req.resolvedMode, .camera)
        XCTAssertEqual(req.resolvedTargetHint, .activeWindow)
        XCTAssertEqual(req.resolvedTimeoutSec, 20.0)

        let cancelJSON = #"{"eventId":"capcancel-1","gen":42,"reason":"barge_in"}"#
        let cancel = try JSONDecoder().decode(CaptureCancelEvent.self, from: Data(cancelJSON.utf8))
        XCTAssertEqual(cancel.gen, 42)
        XCTAssertEqual(cancel.reason, "barge_in")

        let encoded = CaptureImageEncoder.encodeJPEG(Self.makeTestCGImage(width: 640, height: 360))!
        let payload = CaptureResultPayload.ok(gen: 42, source: .screen, encoded: encoded, displayId: 1)
        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(CaptureResultPayload.self, from: data)
        XCTAssertEqual(decoded.gen, 42)
        XCTAssertEqual(decoded.status, "ok")
        XCTAssertEqual(decoded.source, "screen")
        XCTAssertEqual(decoded.mimeType, "image/jpeg")
        XCTAssertEqual(decoded.meta?.displayId, 1)
        XCTAssertEqual(decoded.meta?.width, 640)
        XCTAssertEqual(decoded.meta?.height, 360)
    }

    // MARK: - 6. Coordinator State Machine Tests

    func testConfirmationStripChoosesTextOnlyAndTimeout() async {
        let cam = MockCameraService()
        let scr = MockScreenService()
        scr.displays = Self.sampleDisplays
        let overlay = SpyOverlayController()
        var payloads: [CaptureResultPayload] = []

        let coord = CaptureCoordinator(
            cameraService: cam,
            screenService: scr,
            overlay: overlay,
            timings: CaptureTimings(confirmTimeoutSec: 0.12),
            foregroundSensitivityInspector: { .allowed },
            displaySensitiveScanner: { _, _ in [] }
        )
        coord.sendCaptureResult = { p in payloads.append(p); return 200 }

        coord.handleCaptureRequest(CaptureRequestEvent(
            eventId: "cap-1", gen: 10, mode: "ask", targetHint: nil, framingTip: "要看哪边？", originalText: "看看这个", expiresInMs: nil
        ))
        XCTAssertEqual(coord.state, .confirming(gen: 10))
        // R must do nothing outside retake window
        XCTAssertFalse(coord.handleKey(keyCode: UInt16(kVK_ANSI_R), characters: "r"))
        XCTAssertEqual(cam.startPreviewCount, 0)

        overlay.onConfirmTextOnly?()
        await waitAsync()
        XCTAssertEqual(coord.state, .idle)
        XCTAssertEqual(payloads.last?.status, "text_only")
        XCTAssertNil(payloads.last?.imageBase64)
        XCTAssertEqual(cam.startPreviewCount, 0)
    }

    func testScreenSwitchAndCropSwallowsSpace() async {
        let cam = MockCameraService()
        let scr = MockScreenService()
        scr.displays = Self.sampleDisplays
        let overlay = SpyOverlayController()
        var payloads: [CaptureResultPayload] = []

        let coord = CaptureCoordinator(
            cameraService: cam,
            screenService: scr,
            overlay: overlay,
            timings: CaptureTimings(screenHighlightAutoCaptureSec: 5.0, retakeWindowSec: 5.0),
            foregroundSensitivityInspector: { .allowed },
            displaySensitiveScanner: { _, _ in [] }
        )
        coord.sendCaptureResult = { p in payloads.append(p); return 200 }

        coord.handleCaptureRequest(CaptureRequestEvent(
            eventId: "cap-2", gen: 20, mode: "screen", targetHint: "focused_screen", framingTip: nil, originalText: "看屏幕", expiresInMs: nil
        ))
        guard case .screenHighlight(let g1, let d1) = coord.state else {
            return XCTFail("expected screenHighlight, got \(coord.state)")
        }
        XCTAssertEqual(g1, 20)

        // Press Tab -> switches to the other display
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_Tab), characters: "\t"))
        guard case .screenHighlight(_, let d2) = coord.state else {
            return XCTFail("expected screenHighlight after Tab")
        }
        XCTAssertNotEqual(d1, d2)

        // Press '1' -> switches directly to display 1
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_ANSI_1), characters: "1"))
        XCTAssertEqual(coord.state, .screenHighlight(gen: 20, displayID: 1))

        // Enter freeze crop
        overlay.onHighlightStartCrop?()
        await waitAsync()
        XCTAssertEqual(coord.state, .screenCropping(gen: 20, displayID: 1))

        // Space in crop mode MUST NOT capture old screen
        let countBefore = scr.capturedDisplayIDs.count
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_Space), characters: " "))
        await waitAsync()
        XCTAssertEqual(scr.capturedDisplayIDs.count, countBefore)
        XCTAssertEqual(coord.state, .screenCropping(gen: 20, displayID: 1))

        // Valid crop enters retake window
        overlay.onCropComplete?(CGRect(x: 100, y: 100, width: 400, height: 300))
        await waitAsync()
        XCTAssertEqual(coord.state, .retakeWindow(gen: 20, source: .screen))
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_Space), characters: " "))
        await waitAsync()
        XCTAssertEqual(payloads.last?.status, "ok")
        XCTAssertEqual(payloads.last?.source, "screen")
        XCTAssertEqual(payloads.last?.meta?.displayId, 1)
    }

    func testCameraPreviewFirstManualCountdownResetReviewAndRetake() async {
        let cam = MockCameraService()
        let scr = MockScreenService()
        let overlay = SpyOverlayController()
        var payloads: [CaptureResultPayload] = []

        let coord = CaptureCoordinator(
            cameraService: cam,
            screenService: scr,
            overlay: overlay,
            timings: CaptureTimings(cameraTimeoutSec: 60.0, cameraReviewTimeoutSec: 60.0, cameraCountdownSeconds: 3, cameraCountdownStepSec: 1.0, retakeWindowSec: 0.2),
            foregroundSensitivityInspector: { .allowed },
            displaySensitiveScanner: { _, _ in [] }
        )
        coord.sendCaptureResult = { p in payloads.append(p); return 200 }

        // R in idle does nothing
        XCTAssertFalse(coord.handleKey(keyCode: UInt16(kVK_ANSI_R), characters: "r"))
        XCTAssertEqual(cam.startPreviewCount, 0)

        coord.handleCaptureRequest(CaptureRequestEvent(
            eventId: "cap-3", gen: 30, mode: "camera", targetHint: nil, framingTip: "正对镜头", originalText: "拍一下", expiresInMs: nil
        ))
        XCTAssertEqual(cam.startPreviewCount, 1)
        XCTAssertTrue(cam.isRunning)

        // First frame arrives -> MUST stay in preview-ready WITHOUT auto countdown!
        cam.fireFirstFrame()
        XCTAssertEqual(coord.state, .cameraPreview(gen: 30, countdown: nil))
        XCTAssertNil(overlay.lastCountdown)
        XCTAssertFalse(overlay.isCameraCountdownActive)
        // R in ready preview (before countdown) does nothing
        XCTAssertFalse(coord.handleKey(keyCode: UInt16(kVK_ANSI_R), characters: "r"))

        // User clicks 拍摄 (or presses Space) -> NOW 3s countdown starts
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_Space), characters: " "))
        XCTAssertEqual(coord.state, .cameraPreview(gen: 30, countdown: 3))
        XCTAssertEqual(overlay.lastCountdown, 3)
        XCTAssertTrue(overlay.isCameraCountdownActive)

        // R during active countdown resets back to preview-ready WITHOUT closing camera
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_ANSI_R), characters: "r"))
        XCTAssertEqual(coord.state, .cameraPreview(gen: 30, countdown: nil))
        XCTAssertNil(overlay.lastCountdown)
        XCTAssertFalse(overlay.isCameraCountdownActive)
        XCTAssertTrue(cam.isRunning)
        XCTAssertEqual(cam.startPreviewCount, 1)

        // Start countdown again -> Space skips countdown to snap photo immediately
        overlay.onCameraStartCountdown?()
        XCTAssertEqual(coord.state, .cameraPreview(gen: 30, countdown: 3))
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_Space), characters: " "))
        await waitAsync()

        // Green LED MUST already be off during photo review, and NO auto-send after retakeWindowSec!
        XCTAssertFalse(cam.isRunning)
        XCTAssertEqual(coord.state, .cameraPhotoReview(gen: 30))
        XCTAssertTrue(payloads.isEmpty)
        await waitAsync(0.30)
        XCTAssertEqual(coord.state, .cameraPhotoReview(gen: 30))
        XCTAssertTrue(payloads.isEmpty)

        // R inside photo review reopens camera preview for the same gen
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_ANSI_R), characters: "r"))
        XCTAssertEqual(cam.startPreviewCount, 2)
        XCTAssertTrue(cam.isRunning)

        // Snap second photo -> Enter sends explicitly
        cam.fireFirstFrame()
        overlay.onCameraSnapNow?()
        await waitAsync()
        XCTAssertEqual(coord.state, .cameraPhotoReview(gen: 30))
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_Return), characters: "\r"))
        await waitAsync()
        XCTAssertEqual(coord.state, .idle)
        XCTAssertEqual(payloads.last?.status, "ok")
        XCTAssertEqual(payloads.last?.source, "camera")

        // After completion, R MUST do nothing and never reopen camera
        XCTAssertFalse(coord.handleKey(keyCode: UInt16(kVK_ANSI_R), characters: "r"))
        XCTAssertEqual(cam.startPreviewCount, 2)
    }

    func testSensitiveDisplayBlocksAutoCaptureWithZeroBytes() async {
        let cam = MockCameraService()
        let scr = MockScreenService()
        scr.displays = Self.sampleDisplays
        let overlay = SpyOverlayController()
        var payloads: [CaptureResultPayload] = []

        let coord = CaptureCoordinator(
            cameraService: cam,
            screenService: scr,
            overlay: overlay,
            foregroundSensitivityInspector: { .allowed },
            displaySensitiveScanner: { _, _ in ["1Password"] }
        )
        coord.sendCaptureResult = { p in payloads.append(p); return 200 }

        coord.handleCaptureRequest(CaptureRequestEvent(
            eventId: "cap-4", gen: 40, mode: "screen", targetHint: "focused_screen", framingTip: nil, originalText: "看屏幕", expiresInMs: nil
        ))
        await waitAsync()
        XCTAssertEqual(coord.state, .idle)
        XCTAssertTrue(scr.capturedDisplayIDs.isEmpty)
        XCTAssertEqual(payloads.last?.status, "blocked_sensitive")
        XCTAssertNil(payloads.last?.imageBase64)
    }

    func testDaemonCancelDoesNotPostBackAndClearsOverlay() async {
        let cam = MockCameraService()
        let scr = MockScreenService()
        let overlay = SpyOverlayController()
        var payloads: [CaptureResultPayload] = []

        let coord = CaptureCoordinator(
            cameraService: cam,
            screenService: scr,
            overlay: overlay,
            foregroundSensitivityInspector: { .allowed },
            displaySensitiveScanner: { _, _ in [] }
        )
        coord.sendCaptureResult = { p in payloads.append(p); return 200 }

        coord.handleCaptureRequest(CaptureRequestEvent(
            eventId: "cap-5", gen: 50, mode: "camera", targetHint: nil, framingTip: nil, originalText: nil, expiresInMs: nil
        ))
        XCTAssertTrue(cam.isRunning)

        coord.handleCaptureCancel(CaptureCancelEvent(eventId: "capcancel-1", gen: 50, reason: "barge_in"))
        await waitAsync()
        XCTAssertFalse(cam.isRunning)
        XCTAssertFalse(overlay.isAnyOverlayVisible)
        XCTAssertEqual(coord.state, .idle)
        XCTAssertTrue(payloads.isEmpty)
    }

    func testExtendCaptureDeadlineSentOnTransitions() async {
        let cam = MockCameraService()
        let scr = MockScreenService()
        scr.displays = Self.sampleDisplays
        let overlay = SpyOverlayController()
        var extends: [(gen: UInt64, stage: String, extendMs: Int)] = []

        let coord = CaptureCoordinator(
            cameraService: cam,
            screenService: scr,
            overlay: overlay,
            timings: CaptureTimings(cameraTimeoutSec: 20.0, cameraCountdownSeconds: 3, cameraCountdownStepSec: 1.0, retakeWindowSec: 5.0),
            foregroundSensitivityInspector: { .allowed },
            displaySensitiveScanner: { _, _ in [] }
        )
        coord.extendCaptureDeadline = { gen, stage, ms in
            extends.append((gen, stage, ms))
            return 200
        }
        coord.sendCaptureResult = { _ in 200 }

        // ask (6s) -> user clicks 拍照 -> MUST extend daemon deadline for camera stage
        coord.handleCaptureRequest(CaptureRequestEvent(
            eventId: "cap-ext-1", gen: 60, mode: "ask", targetHint: "ambiguous", framingTip: "要拍照还是截屏？", originalText: "帮我看看这个", expiresInMs: 6000
        ))
        overlay.onConfirmCamera?()
        await waitAsync()
        XCTAssertTrue(extends.contains { $0.gen == 60 && $0.stage == "camera" && $0.extendMs >= 20_000 })

        // Capture via manual snap -> cameraPhotoReview -> press R to retake -> MUST extend again
        cam.fireFirstFrame()
        overlay.onCameraSnapNow?()
        await waitAsync()
        XCTAssertTrue(extends.contains { $0.gen == 60 && $0.stage == "camera_review" && $0.extendMs >= 60_000 })
        let camExtendsBefore = extends.filter { $0.stage == "camera" }.count
        XCTAssertTrue(coord.handleKey(keyCode: UInt16(kVK_ANSI_R), characters: "r"))
        await waitAsync()
        XCTAssertEqual(extends.filter { $0.stage == "camera" }.count, camExtendsBefore + 1)

        // Screen highlight -> freeze crop -> MUST extend for screen_crop
        coord.handleCaptureRequest(CaptureRequestEvent(
            eventId: "cap-ext-2", gen: 61, mode: "screen", targetHint: "focused_screen", framingTip: nil, originalText: "看屏幕", expiresInMs: 12000
        ))
        overlay.onHighlightStartCrop?()
        await waitAsync()
        XCTAssertTrue(extends.contains { $0.gen == 61 && $0.stage == "screen_crop" && $0.extendMs >= 30_000 })
        coord.cancel(reason: "test_done", notifyDaemon: false)
    }

    func testCenteredStageFrameNeverExceedsVisibleScreen() {
        let screens: [NSRect] = [
            NSRect(x: 0, y: 0, width: 1280, height: 760),
            NSRect(x: 0, y: 0, width: 1512, height: 944),
            NSRect(x: 0, y: 0, width: 2560, height: 1440)
        ]
        for visible in screens {
            let f = CaptureGeometry.centeredStageFrame(
                preferredSize: NSSize(width: 920, height: 648),
                in: visible,
                maxRatio: 0.86,
                margin: 24
            )
            XCTAssertGreaterThanOrEqual(f.minX, visible.minX + 24)
            XCTAssertGreaterThanOrEqual(f.minY, visible.minY + 24)
            XCTAssertLessThanOrEqual(f.maxX, visible.maxX - 24)
            XCTAssertLessThanOrEqual(f.maxY, visible.maxY - 24)
            XCTAssertEqual(f.midX, visible.midX, accuracy: 2.0)
            XCTAssertEqual(f.midY, visible.midY, accuracy: 2.0)
        }
    }

    func testPhotoReviewOverlayStaysClampedAndDraggable() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return
        }
        let controller = CaptureOverlayController()
        let img = NSImage(cgImage: Self.makeTestCGImage(width: 1280, height: 720), size: NSSize(width: 1280, height: 720))
        controller.showCameraPhotoReview(
            image: img,
            infoText: "1280×720",
            timeoutSec: 60.0,
            onConfirmSend: {},
            onRetake: {},
            onCancel: {}
        )
        defer { controller.hideAll() }

        XCTAssertTrue(controller.isAnyOverlayVisible)
        guard let panel = controller.hudPanel else {
            return XCTFail("expected hudPanel to be created")
        }
        let visible = screen.visibleFrame
        XCTAssertLessThanOrEqual(panel.frame.width, visible.width - 24)
        XCTAssertLessThanOrEqual(panel.frame.height, visible.height - 24)
        XCTAssertGreaterThanOrEqual(panel.frame.minX, visible.minX)
        XCTAssertLessThanOrEqual(panel.frame.maxX, visible.maxX)
        XCTAssertTrue(panel.isMovableByWindowBackground)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.floating.rawValue)
    }

    func testDetailCardRichLayoutParsingStylingAndFourFormatExport() {
        let sampleMD = """
        :::columns
        :::col 左栏：9 加几
        #### 一、算一算
        1. 9 + 3 = ==12==
        ---
        2. 看图列式：[[看不清：小圆点太糊，请拉近重拍]]
        :::col 右栏：8、7、6 加几
        | 算式 | 答案 |
        | --- | --- |
        | 8 + 4 | ==12== |
        :::end
        ```swift
        let sum = 8 + 4
        ```
        """
        let blocks = VoiceDetailCardRenderer.parseBlocks(sampleMD)
        XCTAssertTrue(VoiceDetailCardRenderer.hasWideLayout(blocks))
        guard case .columns(let cols) = blocks.first else {
            return XCTFail("expected first block to be .columns, got \(blocks)")
        }
        XCTAssertEqual(cols.count, 2)
        XCTAssertEqual(cols[0].title, "左栏：9 加几")
        XCTAssertTrue(cols[0].blocks.contains(.divider))
        XCTAssertTrue(cols[1].blocks.contains {
            if case .table(let h, let r) = $0 { return h == ["算式", "答案"] && r.count == 1 }
            return false
        })

        // Styling test: ####, ==12== (Kaiti/red), [[看不清：...]] (amber), raw markers stripped
        let styled = VoiceDetailCardRenderer.styledProseAttributedString("#### 一、算一算\n9 + 3 = ==12==\n[[看不清：小圆点太糊]]", printableLight: true)
        let plain = styled.string
        XCTAssertFalse(plain.contains("####"))
        XCTAssertFalse(plain.contains("=="))
        XCTAssertFalse(plain.contains("[["))
        XCTAssertFalse(plain.contains("]]"))
        XCTAssertTrue(plain.contains("⚠ 看不清：小圆点太糊"))

        let nsPlain = plain as NSString
        let ansRange = nsPlain.range(of: "12")
        XCTAssertNotEqual(ansRange.location, NSNotFound)
        let ansFont = styled.attribute(.font, at: ansRange.location, effectiveRange: nil) as? NSFont
        let ansColor = styled.attribute(.foregroundColor, at: ansRange.location, effectiveRange: nil) as? NSColor
        XCTAssertNotNil(ansFont)
        XCTAssertNotEqual(ansFont?.fontName, NSFont.systemFont(ofSize: 13.0).fontName)
        XCTAssertEqual(ansColor, VoiceDetailCardRenderer.answerForegroundColor(printableLight: true))

        let warnRange = nsPlain.range(of: "看不清：小圆点太糊")
        XCTAssertNotEqual(warnRange.location, NSNotFound)
        let warnColor = styled.attribute(.foregroundColor, at: warnRange.location, effectiveRange: nil) as? NSColor
        XCTAssertEqual(warnColor, VoiceDetailCardRenderer.illegibleForegroundColor(printableLight: true))

        // Export tests
        XCTAssertEqual(VoiceDetailCardExporter.suggestedFilename(title: "第五单元: 20以内/加法?", ext: "png"), "第五单元- 20以内-加法.png")
        XCTAssertEqual(VoiceDetailCardExporter.suggestedFilename(title: "  ", ext: "pdf"), "agy-pet-note.pdf")

        let card = VoiceDetailCard(
            id: "card-test-1",
            gen: 1,
            level: "L3",
            title: "第五单元：20 以内的进位加法",
            voiceSummary: "左右两栏都帮你整理好啦，有一处小圆点看不清。",
            markdownBody: sampleMD,
            timestamp: "2027-01-01T09:45:00Z"
        )

        let mdText = String(decoding: VoiceDetailCardExporter.exportMarkdown(card: card), as: UTF8.self)
        XCTAssertTrue(mdText.contains("## 左栏：9 加几"))
        XCTAssertTrue(mdText.contains("**【答】12**"))
        XCTAssertTrue(mdText.contains("⚠️ 看不清：小圆点太糊"))

        let htmlText = String(decoding: VoiceDetailCardExporter.exportHTML(card: card), as: UTF8.self)
        XCTAssertTrue(htmlText.contains("class=\"columns\""))
        XCTAssertTrue(htmlText.contains("class=\"answer\""))
        XCTAssertTrue(htmlText.contains("class=\"illegible\""))

        guard let pngData = VoiceDetailCardExporter.exportPNG(card: card, characterName: "大肥鱼") else {
            return XCTFail("exportPNG returned nil")
        }
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertGreaterThan(pngData.count, 1024)

        guard let pdfData = VoiceDetailCardExporter.exportPDF(card: card, characterName: "大肥鱼") else {
            return XCTFail("exportPDF returned nil")
        }
        XCTAssertTrue(String(decoding: pdfData.prefix(5), as: UTF8.self).hasPrefix("%PDF-"))
        XCTAssertGreaterThan(pdfData.count, 1024)
    }

    func testDetailCardSupportsResizeAndMaximizeToggle() {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            return
        }
        let controller = VoiceDetailCardPanelController()
        XCTAssertTrue(controller.panel.styleMask.contains(.resizable))
        XCTAssertLessThanOrEqual(controller.panel.minSize.width, 460)

        let card = VoiceDetailCard(
            id: "card-resize-1",
            gen: 2,
            level: "L3",
            title: "双栏试卷",
            voiceSummary: "测试拉伸与全屏",
            markdownBody: ":::columns\n:::col 左栏\n1. 9 + 5 = ==14==\n:::col 右栏\n2. 8 + 4 = ==12==\n:::end",
            timestamp: "2027-01-01T09:52:00Z"
        )
        controller.show(card: card)
        defer { controller.hide() }

        let beforeFrame = controller.panel.frame
        XCTAssertFalse(controller.isMaximized)

        controller.toggleMaximize()
        XCTAssertTrue(controller.isMaximized)
        let expected = screen.visibleFrame.insetBy(dx: 8, dy: 8)
        XCTAssertEqual(controller.panel.frame.width, expected.width, accuracy: 2.0)
        XCTAssertEqual(controller.panel.frame.height, expected.height, accuracy: 2.0)
        XCTAssertGreaterThan(controller.panel.frame.width, beforeFrame.width)

        controller.toggleMaximize()
        XCTAssertFalse(controller.isMaximized)
        XCTAssertEqual(controller.panel.frame.width, beforeFrame.width, accuracy: 2.0)
        XCTAssertEqual(controller.panel.frame.height, beforeFrame.height, accuracy: 2.0)
    }

    func testAnnotatedWorksheetDecodingMappingExportAndPanelMode() throws {
        // 1. Codable decoding accepts both box_2d and box2d
        let json = """
        {"id":"c-ann-1","gen":77,"level":"L3","title":"数学小测","voice_summary":"都标好啦","markdown_body":"","render_mode":"annotated_image","annotations":[{"id":"a1","kind":"answer","text":"14","box_2d":[200,300,260,420],"note":"9+5=14"},{"id":"a2","kind":"unclear","text":"看不清：右下角模糊","box2d":[700,600,820,900]}],"timestamp":"2027-01-01T10:00:00Z"}
        """
        let card = try JSONDecoder().decode(VoiceDetailCard.self, from: Data(json.utf8))
        XCTAssertEqual(card.renderMode, "annotated_image")
        XCTAssertEqual(card.annotations.count, 2)
        XCTAssertEqual(card.annotations[0].box2d, [200, 300, 260, 420])
        XCTAssertEqual(card.annotations[1].box2d, [700, 600, 820, 900])

        // 2. Coordinate mapping (non-flipped AppKit vs flipped)
        let imgRect = CGRect(x: 0, y: 0, width: 1000, height: 500)
        let mapped = AnnotatedWorksheetRenderer.normalizedBoxToRect([200, 300, 400, 500], in: imgRect, flipped: false)
        XCTAssertEqual(mapped, CGRect(x: 300, y: 300, width: 200, height: 100))
        let back = AnnotatedWorksheetRenderer.rectToNormalizedBox(mapped, in: imgRect, flipped: false)
        XCTAssertEqual(back, [200, 300, 400, 500])

        // 3. Composite PNG & PDF export actually draw over the base image
        let baseCG = Self.makeTestCGImage(width: 800, height: 600)
        let baseImg = NSImage(cgImage: baseCG, size: NSSize(width: 800, height: 600))
        let barePNG = AnnotatedWorksheetRenderer.exportAnnotatedPNG(baseImage: baseImg, annotations: [], ink: .crimson, showAnswers: false)!
        let markedPNG = AnnotatedWorksheetRenderer.exportAnnotatedPNG(baseImage: baseImg, annotations: card.annotations, ink: .crimson, showAnswers: true)!
        XCTAssertEqual(Array(markedPNG.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertNotEqual(barePNG, markedPNG)

        let pdfData = AnnotatedWorksheetRenderer.exportAnnotatedPDF(baseImage: baseImg, annotations: card.annotations, ink: .blue, showAnswers: true)!
        XCTAssertTrue(String(decoding: pdfData.prefix(5), as: UTF8.self).hasPrefix("%PDF-"))

        // 4. Panel automatically enters annotated original-image mode (not Markdown list)
        guard NSScreen.main ?? NSScreen.screens.first != nil else { return }
        let controller = VoiceDetailCardPanelController()
        controller.show(card: card, baseImage: baseImg)
        defer { controller.hide() }
        XCTAssertTrue(controller.isShowingAnnotatedImage)
    }

    func testWorksheetGradingAnnotationsCollisionAvoidanceAndSummaryBar() throws {
        // 1. Decoding correct, wrong, correction_box_2d, and unclear
        let json = """
        {"id":"c-grade-1","gen":88,"level":"L3","title":"一年级批改","voice_summary":"对1错1待填1看不清2","markdown_body":"","render_mode":"annotated_image","annotations":[{"id":"g1","kind":"correct","text":"✓","box_2d":[300,300,350,350],"note":"6+8=14"},{"id":"g2","kind":"wrong","text":"16","box_2d":[400,300,450,350],"correction_box_2d":[400,370,450,430],"note":"写成15了"},{"id":"g3","kind":"answer","text":"15","box_2d":[500,300,550,350],"note":"9+6=15"},{"id":"u1","kind":"unclear","text":"看不清：右边铅笔数量太小较模糊建议拉近","box_2d":[700,550,760,700]},{"id":"u2","kind":"unclear","text":"看不清：右下角小动物重叠模糊","box_2d":[700,560,760,710]}],"timestamp":"2027-01-01T10:15:00Z"}
        """
        let card = try JSONDecoder().decode(VoiceDetailCard.self, from: Data(json.utf8))
        XCTAssertEqual(card.annotations.count, 5)
        XCTAssertEqual(card.annotations[0].kind, "correct")
        XCTAssertEqual(card.annotations[1].kind, "wrong")
        XCTAssertEqual(card.annotations[1].correctionBox2d, [400, 370, 450, 430])
        XCTAssertTrue(VoiceDetailCardPanelController.hasGradingAnnotations(card.annotations))

        // 2. resolveCorrectionRect: explicit vs right-side vs right-edge fallback
        let imgRect = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let explicit = AnnotatedWorksheetRenderer.resolveCorrectionRect(
            wrongBox: CGRect(x: 300, y: 300, width: 50, height: 30),
            explicitBox2d: [400, 370, 450, 430],
            in: imgRect,
            badgeSize: CGSize(width: 40, height: 24),
            flipped: false
        )
        // Explicit center is x=400, y=600 - 425*0.6 = 345
        XCTAssertEqual(explicit.midX, 400, accuracy: 1.0)
        XCTAssertEqual(explicit.midY, 345, accuracy: 1.0)

        let autoRight = AnnotatedWorksheetRenderer.resolveCorrectionRect(
            wrongBox: CGRect(x: 300, y: 300, width: 50, height: 30),
            explicitBox2d: nil,
            in: imgRect,
            badgeSize: CGSize(width: 40, height: 24),
            flipped: false
        )
        XCTAssertGreaterThan(autoRight.minX, 350)

        let edgeFallback = AnnotatedWorksheetRenderer.resolveCorrectionRect(
            wrongBox: CGRect(x: 945, y: 300, width: 50, height: 30),
            explicitBox2d: nil,
            in: imgRect,
            badgeSize: CGSize(width: 40, height: 24),
            flipped: false
        )
        XCTAssertLessThanOrEqual(edgeFallback.maxX, imgRect.maxX - 2)
        XCTAssertGreaterThan(edgeFallback.minY, 330) // falls back above in non-flipped AppKit

        // 3. resolveNonOverlappingBadgeRect separates colliding unclear badges
        let box1 = CGRect(x: 550, y: 150, width: 150, height: 40)
        let pref1 = CGRect(x: 550, y: 194, width: 160, height: 24)
        let pref2 = CGRect(x: 560, y: 194, width: 160, height: 24)
        let placed2 = AnnotatedWorksheetRenderer.resolveNonOverlappingBadgeRect(
            preferred: pref2,
            box: box1,
            in: imgRect,
            existing: [pref1],
            flipped: false
        )
        XCTAssertFalse(pref1.intersects(placed2))
        XCTAssertLessThanOrEqual(AnnotatedWorksheetRenderer.compactUnclearLabel("看不清：右边铅笔数量太小较模糊建议拉近", maxChars: 12).count, 16)

        // 4. Composite PNG & PDF export render grading symbols over base image
        let baseCG = Self.makeTestCGImage(width: 1000, height: 600)
        let baseImg = NSImage(cgImage: baseCG, size: NSSize(width: 1000, height: 600))
        let barePNG = AnnotatedWorksheetRenderer.exportAnnotatedPNG(baseImage: baseImg, annotations: [], ink: .crimson, showAnswers: false)!
        let gradedPNG = AnnotatedWorksheetRenderer.exportAnnotatedPNG(baseImage: baseImg, annotations: card.annotations, ink: .crimson, showAnswers: true)!
        XCTAssertEqual(Array(gradedPNG.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertNotEqual(barePNG, gradedPNG)

        let pdfData = AnnotatedWorksheetRenderer.exportAnnotatedPDF(baseImage: baseImg, annotations: card.annotations, ink: .crimson, showAnswers: true)!
        XCTAssertTrue(String(decoding: pdfData.prefix(5), as: UTF8.self).hasPrefix("%PDF-"))

        // 5. Summary bar reports grading counts cleanly
        guard NSScreen.main ?? NSScreen.screens.first != nil else { return }
        let controller = VoiceDetailCardPanelController()
        controller.show(card: card, baseImage: baseImg)
        defer { controller.hide() }
        XCTAssertTrue(controller.currentWorksheetSummaryText.contains("对 1"))
        XCTAssertTrue(controller.currentWorksheetSummaryText.contains("错 1"))
        XCTAssertTrue(controller.currentWorksheetSummaryText.contains("待填 1"))
        XCTAssertTrue(controller.currentWorksheetSummaryText.contains("看不清 2"))
    }
}
