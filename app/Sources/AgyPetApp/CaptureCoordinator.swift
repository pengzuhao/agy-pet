import Foundation
import AppKit
import Carbon

struct CaptureTimings: Sendable {
    var confirmTimeoutSec: TimeInterval = CaptureConstants.confirmTimeoutSec
    var screenPickerTimeoutSec: TimeInterval = CaptureConstants.screenPickerTimeoutSec
    var cameraTimeoutSec: TimeInterval = CaptureConstants.cameraTimeoutSec
    var cameraReviewTimeoutSec: TimeInterval = CaptureConstants.cameraReviewTimeoutSec
    var cameraCountdownSeconds: Int = CaptureConstants.cameraCountdownSeconds
    var cameraCountdownStepSec: TimeInterval = 1.0
    var screenHighlightAutoCaptureSec: TimeInterval = CaptureConstants.screenHighlightAutoCaptureSec
    var retakeWindowSec: TimeInterval = CaptureConstants.retakeWindowSec
}

enum CaptureState: Equatable, Sendable {
    case idle
    case confirming(gen: UInt64)
    case cameraPermissionPrompt(gen: UInt64)
    case cameraPreparing(gen: UInt64)
    case cameraPreview(gen: UInt64, countdown: Int?)
    case cameraPhotoReview(gen: UInt64)
    case screenPermissionPrompt(gen: UInt64)
    case screenHighlight(gen: UInt64, displayID: CGDirectDisplayID)
    case screenPicking(gen: UInt64)
    case screenCropping(gen: UInt64, displayID: CGDirectDisplayID)
    case retakeWindow(gen: UInt64, source: CaptureSource)
}

/// Plan A native capture coordinator & state machine:
/// - Coordinates lazy TCC checks, mirrored camera preview (3-2-1 after first frame),
///   screen highlight (1.5s auto-capture), multi-screen picker (12s), frozen-frame crop (<16px ignored),
///   and post-capture retake/undo window (1.5s, R valid ONLY here).
/// - Guarantees zero silent camera opening, immediate teardown on cancel/complete/system interrupt,
///   and strict generation guarding against stale callbacks or daemon events.
@MainActor
final class CaptureCoordinator {
    // MARK: - Public Callbacks (Wired in Wave 2)

    var sendCaptureResult: ((CaptureResultPayload) async -> Int)?
    var extendCaptureDeadline: ((UInt64, String, Int) async -> Int)?
    var onImageCommitted: ((UInt64, Data) -> Void)?
    var showToast: ((String, Double) -> Void)?
    var activeTurnGenProvider: (() -> UInt64)?
    var lastCompletedTurnGenProvider: (() -> UInt64)?

    // MARK: - Public State

    private(set) var state: CaptureState = .idle

    var isOverlayActive: Bool {
        state != .idle
    }

    var isRetakeWindowActive: Bool {
        switch state {
        case .retakeWindow, .cameraPhotoReview:
            return true
        default:
            return false
        }
    }

    var activeGen: UInt64? {
        generationGuard.activeGen
    }

    // MARK: - Dependencies

    private let cameraService: CameraCaptureServicing
    private let screenService: ScreenCaptureServicing
    private let overlay: CaptureOverlayControlling
    private let timings: CaptureTimings
    private let foregroundSensitivityInspector: @MainActor () -> CaptureSensitivityResult
    private let displaySensitiveScanner: (CGRect, pid_t) -> [String]
    private let currentPID: pid_t
    private let openSystemSettings: (CaptureSource) -> Void

    // MARK: - Internal Session State

    private var generationGuard = CaptureGenerationGuard()
    private var activeRequest: CaptureRequestEvent?
    private var activeDisplays: [DisplayDescriptor] = []
    private var lastScreenHint: CaptureTargetHint = .focusedScreen
    private var lastScreenTip: String?
    private var lastCameraTip: String?
    private var lastRetakeSource: CaptureSource?
    private var lastRetakeDisplayID: CGDirectDisplayID?
    private var pendingEncoded: EncodedCaptureImage?
    private var pendingEncodedDisplayID: CGDirectDisplayID?
    private var frozenCropOutput: ScreenCaptureOutput?
    private var petAnchorFrame: NSRect?
    private var antiScreenshareEnabled = false

    private var isCameraCapturing = false
    private var isScreenCapturing = false
    private var countdownStarted = false

    private var timeoutWorkItem: DispatchWorkItem?
    private var countdownWorkItem: DispatchWorkItem?
    private var highlightWorkItem: DispatchWorkItem?
    private var retakeWorkItem: DispatchWorkItem?
    private var activeAsyncTask: Task<Void, Never>?

    init(
        cameraService: CameraCaptureServicing? = nil,
        screenService: ScreenCaptureServicing? = nil,
        overlay: CaptureOverlayControlling? = nil,
        timings: CaptureTimings = CaptureTimings(),
        foregroundSensitivityInspector: (@MainActor () -> CaptureSensitivityResult)? = nil,
        displaySensitiveScanner: ((CGRect, pid_t) -> [String])? = nil,
        currentPID: pid_t = NSRunningApplication.current.processIdentifier,
        openSystemSettings: ((CaptureSource) -> Void)? = nil
    ) {
        self.cameraService = cameraService ?? CameraCaptureService()
        self.screenService = screenService ?? ScreenCaptureService()
        self.overlay = overlay ?? CaptureOverlayController()
        self.timings = timings
        self.foregroundSensitivityInspector = foregroundSensitivityInspector ?? { CapturePrivacy.inspectForegroundWindow() }
        self.displaySensitiveScanner = displaySensitiveScanner ?? { CapturePrivacy.findSensitiveWindowOwners(on: $0, excludingPID: $1) }
        self.currentPID = currentPID
        self.openSystemSettings = openSystemSettings ?? Self.defaultOpenSystemSettings

        self.overlay.onSystemInterrupt = { [weak self] reason in
            guard let self = self, self.state != .idle else { return }
            self.cancel(reason: reason, notifyDaemon: true)
        }
    }

    // MARK: - Public API

    func applyAntiScreenshare(_ enabled: Bool) {
        antiScreenshareEnabled = enabled
        overlay.applyAntiScreenshare(enabled)
    }

    func updatePetAnchor(petFrame: NSRect) {
        petAnchorFrame = petFrame
        overlay.updatePetAnchor(petFrame: petFrame)
    }

    func handleCaptureRequest(_ event: CaptureRequestEvent) {
        let activeTurn = activeTurnGenProvider?() ?? 0
        let lastCompleted = lastCompletedTurnGenProvider?() ?? 0
        guard generationGuard.shouldAccept(
            gen: event.gen,
            activeTurnGen: activeTurn,
            lastCompletedTurnGen: lastCompleted
        ) else {
            return
        }

        // Tear down any previous capture session cleanly before starting new generation
        teardownLocalSession(cancelAsync: true)
        generationGuard.begin(gen: event.gen)
        activeRequest = event

        switch event.resolvedMode {
        case .ask:
            enterConfirmationStrip(gen: event.gen, request: event)
        case .camera:
            beginCameraFlow(gen: event.gen, tip: event.framingTip)
        case .screen:
            beginScreenFlow(gen: event.gen, hint: event.resolvedTargetHint, tip: event.framingTip)
        }
    }

    func handleCaptureCancel(_ event: CaptureCancelEvent) {
        guard state != .idle else { return }
        if event.gen != 0 && generationGuard.activeGen != event.gen {
            return
        }
        cancel(reason: event.reason.isEmpty ? "daemon_cancel" : event.reason, notifyDaemon: false)
    }

    func cancel(reason: String, notifyDaemon: Bool) {
        let genToNotify = generationGuard.activeGen
        let currentSource = currentActiveSource()

        generationGuard.cancel(gen: genToNotify)
        teardownLocalSession(cancelAsync: true)
        state = .idle

        if notifyDaemon, let gen = genToNotify, gen > 0 {
            let payload = CaptureResultPayload.cancelled(gen: gen, reason: reason, source: currentSource)
            dispatchResult(payload)
        }
    }

    func shutdown() {
        generationGuard.clear()
        teardownLocalSession(cancelAsync: true)
        state = .idle
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard state != .idle else { return false }
        return handleKey(keyCode: event.keyCode, characters: event.charactersIgnoringModifiers)
    }

    /// Testable key router matching `handleKeyDown(_:)`.
    func handleKey(keyCode: UInt16, characters: String?) -> Bool {
        guard state != .idle else { return false }

        // Escape always cancels immediately with zero bytes leaving device
        if keyCode == UInt16(kVK_Escape) {
            cancel(reason: "user_cancelled", notifyDaemon: true)
            return true
        }

        // Space: context-dependent action (start countdown / snap now / confirm send); safely swallowed during cropping
        if keyCode == UInt16(kVK_Space) {
            switch state {
            case .cameraPreview(let gen, let countdown):
                if countdown == nil {
                    startCameraCountdown(gen: gen)
                } else {
                    triggerCameraShutter(gen: gen)
                }
                return true
            case .cameraPhotoReview(let gen):
                commitPendingUpload(gen: gen)
                return true
            case .screenHighlight(let gen, let displayID):
                triggerScreenCapture(gen: gen, displayID: displayID)
                return true
            case .retakeWindow(let gen, _):
                commitPendingUpload(gen: gen)
                return true
            case .screenCropping:
                // Never accidentally capture old screen when pressing Space in crop mode
                return true
            default:
                return false
            }
        }

        // Enter / Return: confirm send during photo review or retake window
        if keyCode == UInt16(kVK_Return) || keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            switch state {
            case .cameraPhotoReview(let gen), .retakeWindow(let gen, _):
                commitPendingUpload(gen: gen)
                return true
            default:
                return false
            }
        }

        // R: reset active countdown OR retake during photo review / retake window
        let lowerChar = characters?.lowercased()
        if keyCode == UInt16(kVK_ANSI_R) || lowerChar == "r" {
            switch state {
            case .cameraPreview(let gen, let countdown) where countdown != nil:
                resetCameraCountdown(gen: gen)
                return true
            case .cameraPhotoReview(let gen):
                triggerRetake(gen: gen, source: .camera)
                return true
            case .retakeWindow(let gen, let source):
                triggerRetake(gen: gen, source: source)
                return true
            default:
                return false
            }
        }

        // Tab: cycle target display inside screen highlight
        if keyCode == UInt16(kVK_Tab) {
            if case .screenHighlight(let gen, let displayID) = state, activeDisplays.count > 1 {
                cycleHighlightDisplay(gen: gen, currentDisplayID: displayID)
                return true
            }
            return false
        }

        // 1..9: direct display selection in highlight / picker modes
        if let digit = Self.digitIndex(keyCode: keyCode, characters: lowerChar) {
            switch state {
            case .screenHighlight(let gen, _):
                if digit >= 1 && digit <= activeDisplays.count {
                    let target = activeDisplays[digit - 1]
                    enterScreenHighlight(gen: gen, display: target, tip: lastScreenTip)
                    return true
                }
                return false
            case .screenPicking(let gen):
                if digit >= 1 && digit <= activeDisplays.count {
                    let target = activeDisplays[digit - 1]
                    handleScreenPickerSelection(gen: gen, displayID: target.displayID)
                    return true
                }
                return false
            default:
                return false
            }
        }

        return false
    }

    // MARK: - 1. Confirmation Strip (6s)

    private func enterConfirmationStrip(gen: UInt64, request: CaptureRequestEvent) {
        state = .confirming(gen: gen)
        let tip = (request.framingTip?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "想让我拍照看实物，还是看当前屏幕？"
        let timeoutSec = request.expiresInMs != nil ? request.resolvedTimeoutSec : timings.confirmTimeoutSec

        scheduleTimeout(gen: gen, after: timeoutSec) { [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            self.finishWithPayload(.timeout(gen: gen, reason: "confirm_timeout"), toast: "确认已超时，本次仅按文字继续")
        }

        overlay.showConfirmationStrip(
            tip: tip,
            timeoutSec: timeoutSec,
            onCamera: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.invalidateTimers()
                self.beginCameraFlow(gen: gen, tip: request.framingTip)
            },
            onScreen: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.invalidateTimers()
                self.beginScreenFlow(gen: gen, hint: .focusedScreen, tip: request.framingTip)
            },
            onTextOnly: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.finishWithPayload(.textOnly(gen: gen, reason: "user_chose_text_only"))
            },
            onCancel: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.cancel(reason: "user_cancelled", notifyDaemon: true)
            }
        )
    }

    // MARK: - 2. Camera Flow (20s timeout, 3-2-1 after first frame)

    private func beginCameraFlow(gen: UInt64, tip: String?) {
        invalidateTimers()
        cameraService.stopAndTeardown()
        isCameraCapturing = false
        countdownStarted = false
        lastCameraTip = tip

        let resolvedTip = (tip?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "把物体举到框内，文字正对镜头"
        let timeoutSec = timings.cameraTimeoutSec

        let status = cameraService.authorizationStatus()
        switch status {
        case .unavailable:
            finishWithPayload(.error(gen: gen, source: .camera, reason: "camera_unavailable"), toast: "未检测到可用摄像头")
            return

        case .notDetermined:
            state = .cameraPermissionPrompt(gen: gen)
            notifyDaemonExtend(gen: gen, stage: "camera_permission", extendMs: 45_000)
            scheduleTimeout(gen: gen, after: timeoutSec) { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.finishWithPayload(.timeout(gen: gen, source: .camera, reason: "camera_permission_timeout"), toast: "摄像头授权超时，已取消")
            }
            overlay.showPermissionGuide(
                source: .camera,
                message: "仅在你语音请求拍照看图时使用摄像头，绝不后台静默开启，也不保存照片到本地。",
                primaryActionTitle: "授权并拍照",
                showOpenSettings: false,
                timeoutSec: timeoutSec,
                onPrimaryAction: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.requestCameraPermissionAndStart(gen: gen, tip: resolvedTip)
                },
                onOpenSettings: { [weak self] in
                    self?.openSystemSettings(.camera)
                },
                onTextOnly: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.finishWithPayload(.textOnly(gen: gen, reason: "user_chose_text_only"))
                },
                onCancel: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.cancel(reason: "user_cancelled", notifyDaemon: true)
                }
            )
            return

        case .denied, .restricted:
            state = .cameraPermissionPrompt(gen: gen)
            notifyDaemonExtend(gen: gen, stage: "camera_permission", extendMs: 45_000)
            scheduleTimeout(gen: gen, after: timeoutSec) { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.finishWithPayload(.denied(gen: gen, source: .camera, reason: "camera_permission_denied"), toast: "摄像头权限未授权")
            }
            overlay.showPermissionGuide(
                source: .camera,
                message: "摄像头权限被拒绝，请在「系统设置 → 隐私与安全性 → 摄像头」中允许 AGY Pet。",
                primaryActionTitle: nil,
                showOpenSettings: true,
                timeoutSec: timeoutSec,
                onPrimaryAction: nil,
                onOpenSettings: { [weak self] in
                    self?.openSystemSettings(.camera)
                },
                onTextOnly: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.finishWithPayload(.denied(gen: gen, source: .camera, reason: "camera_permission_denied"))
                },
                onCancel: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.cancel(reason: "user_cancelled", notifyDaemon: true)
                }
            )
            return

        case .authorized:
            startAuthorizedCameraPreview(gen: gen, tip: resolvedTip, timeoutSec: timeoutSec)
        }
    }

    private func requestCameraPermissionAndStart(gen: UInt64, tip: String) {
        activeAsyncTask?.cancel()
        activeAsyncTask = Task { @MainActor [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            let granted = await self.cameraService.requestAccess()
            guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
            if granted {
                self.startAuthorizedCameraPreview(gen: gen, tip: tip, timeoutSec: self.timings.cameraTimeoutSec)
            } else {
                self.finishWithPayload(
                    .denied(gen: gen, source: .camera, reason: "camera_permission_denied"),
                    toast: "未获得摄像头权限，已改为纯文字对话"
                )
            }
        }
    }

    private func startAuthorizedCameraPreview(gen: UInt64, tip: String, timeoutSec: TimeInterval) {
        state = .cameraPreparing(gen: gen)
        countdownStarted = false
        notifyDaemonExtend(gen: gen, stage: "camera", extendMs: max(20_000, Int(timeoutSec * 1000) + 5_000))
        let previewLayer = cameraService.makePreviewLayer()

        scheduleTimeout(gen: gen, after: timeoutSec) { [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            self.finishWithPayload(.timeout(gen: gen, source: .camera, reason: "camera_timeout"), toast: "拍照已超时，摄像头已关闭")
        }

        overlay.showCameraViewfinder(
            previewLayer: previewLayer,
            framingTip: tip,
            statusMessage: "摄像头预热中…",
            timeoutSec: timeoutSec,
            onStartCountdown: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.startCameraCountdown(gen: gen)
            },
            onSnapNow: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.triggerCameraShutter(gen: gen)
            },
            onResetCountdown: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.resetCameraCountdown(gen: gen)
            },
            onCancel: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.cancel(reason: "user_cancelled", notifyDaemon: true)
            }
        )

        do {
            try cameraService.startPreview { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.onCameraFirstFrameReady(gen: gen)
            }
            state = .cameraPreview(gen: gen, countdown: nil)
        } catch {
            finishWithPayload(
                .error(gen: gen, source: .camera, reason: error.localizedDescription),
                toast: "无法开启摄像头：\(error.localizedDescription)"
            )
        }
    }

    private func onCameraFirstFrameReady(gen: UInt64) {
        guard generationGuard.isCurrent(gen: gen), !countdownStarted, !isCameraCapturing else { return }
        state = .cameraPreview(gen: gen, countdown: nil)
        overlay.setCameraCountdownActive(false)
        overlay.updateCameraCountdown(nil)
        overlay.updateCameraStatus("取景就绪 · 点「拍摄」开始 \(max(1, timings.cameraCountdownSeconds)) 秒倒计时")
    }

    private func startCameraCountdown(gen: UInt64) {
        guard generationGuard.isCurrent(gen: gen), !isCameraCapturing, !countdownStarted else { return }
        countdownStarted = true
        notifyDaemonExtend(gen: gen, stage: "camera", extendMs: max(60_000, Int(timings.cameraTimeoutSec * 1000)))
        overlay.setCameraCountdownActive(true)
        let startCount = max(1, timings.cameraCountdownSeconds)
        stepCameraCountdown(gen: gen, remaining: startCount)
    }

    private func resetCameraCountdown(gen: UInt64) {
        guard generationGuard.isCurrent(gen: gen), !isCameraCapturing else { return }
        countdownWorkItem?.cancel()
        countdownWorkItem = nil
        countdownStarted = false
        state = .cameraPreview(gen: gen, countdown: nil)
        overlay.updateCameraCountdown(nil)
        overlay.setCameraCountdownActive(false)
        overlay.updateCameraStatus("已重置 · 点「拍摄」开始 \(max(1, timings.cameraCountdownSeconds)) 秒倒计时")
    }

    private func stepCameraCountdown(gen: UInt64, remaining: Int) {
        guard generationGuard.isCurrent(gen: gen), !isCameraCapturing else { return }
        if remaining <= 0 {
            overlay.updateCameraCountdown(nil)
            overlay.updateCameraStatus("拍摄中…")
            triggerCameraShutter(gen: gen)
            return
        }
        state = .cameraPreview(gen: gen, countdown: remaining)
        overlay.updateCameraCountdown(remaining)
        overlay.updateCameraStatus("\(remaining) 秒后自动拍摄")

        countdownWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.stepCameraCountdown(gen: gen, remaining: remaining - 1)
            }
        }
        countdownWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timings.cameraCountdownStepSec, execute: work)
    }

    private func triggerCameraShutter(gen: UInt64) {
        guard generationGuard.isCurrent(gen: gen), !isCameraCapturing else { return }
        isCameraCapturing = true
        countdownWorkItem?.cancel()
        countdownWorkItem = nil
        overlay.updateCameraCountdown(nil)
        overlay.updateCameraStatus("正在成像…")

        activeAsyncTask?.cancel()
        activeAsyncTask = Task { @MainActor [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            do {
                let rawData = try await self.cameraService.capturePhotoData()
                // Turn off camera green LED immediately once frame is captured
                self.cameraService.stopAndTeardown()
                guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
                self.isCameraCapturing = false

                guard let encoded = CaptureImageEncoder.encodeJPEG(from: rawData) else {
                    self.finishWithPayload(.error(gen: gen, source: .camera, reason: "jpeg_encode_failed"), toast: "图片编码失败")
                    return
                }
                self.enterCameraPhotoReview(gen: gen, encoded: encoded)
            } catch {
                self.cameraService.stopAndTeardown()
                guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
                self.isCameraCapturing = false
                self.finishWithPayload(
                    .error(gen: gen, source: .camera, reason: error.localizedDescription),
                    toast: "拍照失败：\(error.localizedDescription)"
                )
            }
        }
    }

    // MARK: - 3. Screen Flow (1.5s highlight / 12s picker / freeze crop)

    private func beginScreenFlow(gen: UInt64, hint: CaptureTargetHint, tip: String?) {
        invalidateTimers()
        cameraService.stopAndTeardown()
        frozenCropOutput = nil
        lastScreenHint = hint
        lastScreenTip = tip

        guard screenService.hasPermission() else {
            state = .screenPermissionPrompt(gen: gen)
            notifyDaemonExtend(gen: gen, stage: "screen_permission", extendMs: 45_000)
            let timeoutSec = timings.screenPickerTimeoutSec
            scheduleTimeout(gen: gen, after: timeoutSec) { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.finishWithPayload(.denied(gen: gen, source: .screen, reason: "screen_permission_denied"), toast: "屏幕录制权限未授权")
            }
            overlay.showPermissionGuide(
                source: .screen,
                message: "截屏需要「屏幕录制」权限。授权后仅在你主动请求看屏幕时单帧截取，绝不后台录屏。",
                primaryActionTitle: "去授权",
                showOpenSettings: true,
                timeoutSec: timeoutSec,
                onPrimaryAction: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    let granted = self.screenService.requestPermission()
                    if granted {
                        self.beginScreenFlow(gen: gen, hint: hint, tip: tip)
                    } else {
                        self.showToast?("请在系统设置中勾选 AGY Pet 后重试", 3.0)
                    }
                },
                onOpenSettings: { [weak self] in
                    self?.openSystemSettings(.screen)
                },
                onTextOnly: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.finishWithPayload(.denied(gen: gen, source: .screen, reason: "screen_permission_denied"))
                },
                onCancel: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.cancel(reason: "user_cancelled", notifyDaemon: true)
                }
            )
            return
        }

        let displays = screenService.availableDisplays()
        activeDisplays = displays
        guard let firstDisplay = displays.first else {
            finishWithPayload(.error(gen: gen, source: .screen, reason: "no_display_found"), toast: "未检测到可用显示器")
            return
        }

        if hint == .ambiguous && displays.count > 1 {
            notifyDaemonExtend(gen: gen, stage: "screen", extendMs: 20_000)
            enterScreenPicker(gen: gen, displays: displays, tip: tip)
        } else {
            notifyDaemonExtend(gen: gen, stage: "screen", extendMs: 20_000)
            let preferred = resolveFocusedDisplay(in: displays) ?? firstDisplay
            enterScreenHighlight(gen: gen, display: preferred, tip: tip)
        }
    }

    private func enterScreenHighlight(gen: UInt64, display: DisplayDescriptor, tip: String?) {
        invalidateTimers()

        // Privacy check BEFORE auto-capturing foreground or secondary displays
        if let blockedReason = checkDisplaySensitivity(display: display, checkForegroundAX: display.isPrimary || activeDisplays.count == 1) {
            finishWithPayload(
                .blockedSensitive(gen: gen, source: .screen, reason: blockedReason),
                toast: blockedReason
            )
            return
        }

        state = .screenHighlight(gen: gen, displayID: display.displayID)
        let resolvedTip = (tip?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(formatDuration(timings.screenHighlightAutoCaptureSec)) 后自动截屏"

        overlay.showScreenHighlight(
            display: display,
            tip: resolvedTip,
            durationSec: timings.screenHighlightAutoCaptureSec,
            canSwitchDisplay: activeDisplays.count > 1,
            onCaptureNow: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.triggerScreenCapture(gen: gen, displayID: display.displayID)
            },
            onSwitchDisplay: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.cycleHighlightDisplay(gen: gen, currentDisplayID: display.displayID)
            },
            onStartCrop: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.beginFreezeCrop(gen: gen, display: display)
            },
            onCancel: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.cancel(reason: "user_cancelled", notifyDaemon: true)
            }
        )

        highlightWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.triggerScreenCapture(gen: gen, displayID: display.displayID)
            }
        }
        highlightWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timings.screenHighlightAutoCaptureSec, execute: work)
    }

    private func cycleHighlightDisplay(gen: UInt64, currentDisplayID: CGDirectDisplayID) {
        guard activeDisplays.count > 1 else { return }
        let idx = activeDisplays.firstIndex(where: { $0.displayID == currentDisplayID }) ?? 0
        let next = activeDisplays[(idx + 1) % activeDisplays.count]
        enterScreenHighlight(gen: gen, display: next, tip: lastScreenTip)
    }

    private func enterScreenPicker(gen: UInt64, displays: [DisplayDescriptor], tip: String?) {
        invalidateTimers()
        state = .screenPicking(gen: gen)
        let timeoutSec = timings.screenPickerTimeoutSec
        let resolvedTip = (tip?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "想让我看哪一块屏幕？"

        var sensitiveIDs = Set<CGDirectDisplayID>()
        for display in displays {
            if checkDisplaySensitivity(display: display, checkForegroundAX: false) != nil {
                sensitiveIDs.insert(display.displayID)
            }
        }

        scheduleTimeout(gen: gen, after: timeoutSec) { [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            self.finishWithPayload(.timeout(gen: gen, source: .screen, reason: "screen_picker_timeout"), toast: "选屏已超时")
        }

        overlay.showScreenPicker(
            displays: displays,
            thumbnails: [:],
            sensitiveDisplayIDs: sensitiveIDs,
            tip: resolvedTip,
            timeoutSec: timeoutSec,
            onSelectDisplay: { [weak self] displayID in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.handleScreenPickerSelection(gen: gen, displayID: displayID)
            },
            onStartCrop: { [weak self] displayID in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                if let display = self.activeDisplays.first(where: { $0.displayID == displayID }) {
                    self.beginFreezeCrop(gen: gen, display: display)
                }
            },
            onCancel: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.cancel(reason: "user_cancelled", notifyDaemon: true)
            }
        )

        // Load lightweight thumbnails asynchronously for non-sensitive displays
        let excludeIDs = overlay.activeWindowNumbers.map { CGWindowID($0) }
        let safeDisplays = displays.filter { !sensitiveIDs.contains($0.displayID) }
        activeAsyncTask?.cancel()
        activeAsyncTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            var thumbs: [CGDirectDisplayID: CGImage] = [:]
            for display in safeDisplays {
                guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
                if let output = try? await self.screenService.captureDisplay(
                    displayID: display.displayID,
                    excludingWindowIDs: excludeIDs
                ) {
                    thumbs[display.displayID] = output.image
                }
            }
            guard !Task.isCancelled,
                  self.generationGuard.isCurrent(gen: gen),
                  case .screenPicking = self.state,
                  !thumbs.isEmpty else { return }
            self.overlay.showScreenPicker(
                displays: displays,
                thumbnails: thumbs,
                sensitiveDisplayIDs: sensitiveIDs,
                tip: resolvedTip,
                timeoutSec: timeoutSec,
                onSelectDisplay: { [weak self] displayID in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.handleScreenPickerSelection(gen: gen, displayID: displayID)
                },
                onStartCrop: { [weak self] displayID in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    if let display = self.activeDisplays.first(where: { $0.displayID == displayID }) {
                        self.beginFreezeCrop(gen: gen, display: display)
                    }
                },
                onCancel: { [weak self] in
                    guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                    self.cancel(reason: "user_cancelled", notifyDaemon: true)
                }
            )
        }
    }

    private func handleScreenPickerSelection(gen: UInt64, displayID: CGDirectDisplayID) {
        guard let display = activeDisplays.first(where: { $0.displayID == displayID }) else { return }
        if let blockedReason = checkDisplaySensitivity(display: display, checkForegroundAX: false) {
            finishWithPayload(
                .blockedSensitive(gen: gen, source: .screen, reason: blockedReason),
                toast: blockedReason
            )
            return
        }
        triggerScreenCapture(gen: gen, displayID: displayID)
    }

    private func triggerScreenCapture(gen: UInt64, displayID: CGDirectDisplayID) {
        guard generationGuard.isCurrent(gen: gen), !isScreenCapturing else { return }
        isScreenCapturing = true
        invalidateTimers()

        let excludeIDs = overlay.activeWindowNumbers.map { CGWindowID($0) }
        overlay.hideAll()
        notifyDaemonExtend(gen: gen, stage: "screen_crop", extendMs: 35_000)
        scheduleTimeout(gen: gen, after: 35.0) { [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            self.finishWithPayload(.timeout(gen: gen, source: .screen, reason: "screen_crop_timeout"), toast: "框选已超时")
        }

        activeAsyncTask?.cancel()
        activeAsyncTask = Task { @MainActor [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            do {
                let output = try await self.screenService.captureDisplay(
                    displayID: displayID,
                    excludingWindowIDs: excludeIDs
                )
                guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
                self.isScreenCapturing = false

                guard let encoded = CaptureImageEncoder.encodeJPEG(output.image) else {
                    self.finishWithPayload(.error(gen: gen, source: .screen, reason: "jpeg_encode_failed"), toast: "截图编码失败")
                    return
                }
                self.enterRetakeWindow(gen: gen, source: .screen, encoded: encoded, displayID: displayID)
            } catch {
                guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
                self.isScreenCapturing = false
                self.finishWithPayload(
                    .error(gen: gen, source: .screen, reason: error.localizedDescription),
                    toast: "截屏失败：\(error.localizedDescription)"
                )
            }
        }
    }

    private func beginFreezeCrop(gen: UInt64, display: DisplayDescriptor) {
        invalidateTimers()
        pendingEncoded = nil
        pendingEncodedDisplayID = nil
        frozenCropOutput = nil

        let excludeIDs = overlay.activeWindowNumbers.map { CGWindowID($0) }
        overlay.hideAll()
        notifyDaemonExtend(gen: gen, stage: "screen_crop", extendMs: 35_000)
        scheduleTimeout(gen: gen, after: 35.0) { [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            self.finishWithPayload(.timeout(gen: gen, source: .screen, reason: "screen_crop_timeout"), toast: "框选已超时")
        }

        activeAsyncTask?.cancel()
        activeAsyncTask = Task { @MainActor [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            do {
                let frozen = try await self.screenService.captureFrozenFrame(
                    displayID: display.displayID,
                    excludingWindowIDs: excludeIDs
                )
                guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
                self.frozenCropOutput = frozen
                self.state = .screenCropping(gen: gen, displayID: display.displayID)

                let tip = "屏幕 \(display.index) 已冻结"
                self.overlay.showFreezeCrop(
                    display: display,
                    frozenImage: frozen.image,
                    tip: tip,
                    onCropComplete: { [weak self] localTopLeftRect in
                        guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                        self.completeFreezeCrop(gen: gen, displayID: display.displayID, localTopLeftRect: localTopLeftRect)
                    },
                    onCancel: { [weak self] in
                        guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                        self.cancel(reason: "user_cancelled", notifyDaemon: true)
                    }
                )
            } catch {
                guard !Task.isCancelled, self.generationGuard.isCurrent(gen: gen) else { return }
                self.finishWithPayload(
                    .error(gen: gen, source: .screen, reason: error.localizedDescription),
                    toast: "冻帧失败：\(error.localizedDescription)"
                )
            }
        }
    }

    private func completeFreezeCrop(gen: UInt64, displayID: CGDirectDisplayID, localTopLeftRect: CGRect) {
        guard let frozen = frozenCropOutput else {
            finishWithPayload(.error(gen: gen, source: .screen, reason: "frozen_frame_missing"))
            return
        }
        guard let cropped = CaptureImageEncoder.cropDisplayImage(
            frozen.image,
            localTopLeftRect: localTopLeftRect,
            displaySizePoints: frozen.displaySizePoints
        ), let encoded = CaptureImageEncoder.encodeJPEG(cropped) else {
            finishWithPayload(.error(gen: gen, source: .screen, reason: "crop_encode_failed"), toast: "框选区域编码失败")
            return
        }
        frozenCropOutput = nil
        enterRetakeWindow(gen: gen, source: .screen, encoded: encoded, displayID: displayID)
    }

    // MARK: - 4a. Camera Photo Review (Manual Confirm / Retake, No Auto-Send)

    private func enterCameraPhotoReview(gen: UInt64, encoded: EncodedCaptureImage) {
        invalidateTimers()
        pendingEncoded = encoded
        pendingEncodedDisplayID = nil
        lastRetakeSource = .camera
        lastRetakeDisplayID = nil
        state = .cameraPhotoReview(gen: gen)

        let reviewTimeout = timings.cameraReviewTimeoutSec
        notifyDaemonExtend(gen: gen, stage: "camera_review", extendMs: max(60_000, Int(reviewTimeout * 1000)))
        scheduleTimeout(gen: gen, after: reviewTimeout) { [weak self] in
            guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
            self.finishWithPayload(.timeout(gen: gen, source: .camera, reason: "camera_review_timeout"), toast: "预览确认超时，已取消发送")
        }

        let image = CaptureImageEncoder.makeNSImage(from: encoded)
        let infoText = "\(encoded.width)×\(encoded.height) · 正向预览（未镜像），满意后点击发送，不满意点重拍"
        overlay.showCameraPhotoReview(
            image: image,
            infoText: infoText,
            timeoutSec: reviewTimeout,
            onConfirmSend: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.commitPendingUpload(gen: gen)
            },
            onRetake: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.triggerRetake(gen: gen, source: .camera)
            },
            onCancel: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.cancel(reason: "user_cancelled", notifyDaemon: true)
            }
        )
    }

    // MARK: - 4b. Post-Capture Retake / Undo Window (1.5s, Screen Capture)

    private func enterRetakeWindow(
        gen: UInt64,
        source: CaptureSource,
        encoded: EncodedCaptureImage,
        displayID: CGDirectDisplayID?
    ) {
        invalidateTimers()
        pendingEncoded = encoded
        pendingEncodedDisplayID = displayID
        lastRetakeSource = source
        lastRetakeDisplayID = displayID
        state = .retakeWindow(gen: gen, source: source)
        notifyDaemonExtend(gen: gen, stage: "retake", extendMs: 10_000)

        let thumbnail = CaptureImageEncoder.makeNSImage(from: encoded)
        let infoText = "\(encoded.width)×\(encoded.height) · \(formatDuration(timings.retakeWindowSec)) 后自动发送"

        overlay.showRetakeStrip(
            thumbnail: thumbnail,
            source: source,
            infoText: infoText,
            durationSec: timings.retakeWindowSec,
            onSendNow: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.commitPendingUpload(gen: gen)
            },
            onRetake: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.triggerRetake(gen: gen, source: source)
            },
            onCancel: { [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.cancel(reason: "user_cancelled", notifyDaemon: true)
            }
        )

        retakeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                self.commitPendingUpload(gen: gen)
            }
        }
        retakeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + timings.retakeWindowSec, execute: work)
    }

    private func triggerRetake(gen: UInt64, source: CaptureSource) {
        guard generationGuard.isCurrent(gen: gen) else { return }
        // Discard previous frame completely before re-entering capture
        pendingEncoded = nil
        pendingEncodedDisplayID = nil
        lastRetakeSource = nil
        invalidateTimers()

        switch source {
        case .camera:
            beginCameraFlow(gen: gen, tip: lastCameraTip)
        case .screen:
            beginScreenFlow(gen: gen, hint: lastScreenHint, tip: lastScreenTip)
        }
    }

    private func commitPendingUpload(gen: UInt64) {
        guard generationGuard.isCurrent(gen: gen),
              let encoded = pendingEncoded,
              let source = lastRetakeSource else {
            return
        }
        let displayID = pendingEncodedDisplayID ?? lastRetakeDisplayID
        let payload = CaptureResultPayload.ok(
            gen: gen,
            source: source,
            encoded: encoded,
            displayId: displayID
        )
        onImageCommitted?(gen, encoded.data)
        finishWithPayload(payload)
    }

    // MARK: - Helpers

    private func finishWithPayload(_ payload: CaptureResultPayload, toast: String? = nil) {
        let gen = payload.gen
        generationGuard.complete(gen: gen)
        teardownLocalSession(cancelAsync: false)
        state = .idle
        if let toast = toast, !toast.isEmpty {
            showToast?(toast, 3.5)
        }
        dispatchResult(payload)
    }

    private func notifyDaemonExtend(gen: UInt64, stage: String, extendMs: Int) {
        guard let extender = extendCaptureDeadline else { return }
        Task { @MainActor in
            _ = await extender(gen, stage, extendMs)
        }
    }

    private func dispatchResult(_ payload: CaptureResultPayload) {
        guard let sender = sendCaptureResult else { return }
        Task { @MainActor [weak self] in
            let code = await sender(payload)
            if code == 409 {
                // Stale generation safely rejected by daemon
                return
            }
            if code < 200 || code >= 300 {
                self?.showToast?("视觉结果回传失败（HTTP \(code)）", 3.0)
            }
        }
    }

    private func teardownLocalSession(cancelAsync: Bool) {
        invalidateTimers()
        if cancelAsync {
            activeAsyncTask?.cancel()
            activeAsyncTask = nil
        }
        cameraService.stopAndTeardown()
        overlay.hideAll()
        pendingEncoded = nil
        pendingEncodedDisplayID = nil
        frozenCropOutput = nil
        lastRetakeSource = nil
        lastRetakeDisplayID = nil
        isCameraCapturing = false
        isScreenCapturing = false
        countdownStarted = false
    }

    private func invalidateTimers() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        countdownWorkItem?.cancel()
        countdownWorkItem = nil
        highlightWorkItem?.cancel()
        highlightWorkItem = nil
        retakeWorkItem?.cancel()
        retakeWorkItem = nil
    }

    private func scheduleTimeout(gen: UInt64, after seconds: TimeInterval, action: @escaping @MainActor () -> Void) {
        timeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, self.generationGuard.isCurrent(gen: gen) else { return }
                action()
            }
        }
        timeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, seconds), execute: work)
    }

    private func checkDisplaySensitivity(display: DisplayDescriptor, checkForegroundAX: Bool) -> String? {
        if checkForegroundAX {
            let fg = foregroundSensitivityInspector()
            if fg.blocked {
                return fg.reason ?? "检测到敏感窗口，已阻止自动截屏"
            }
        }
        let owners = displaySensitiveScanner(display.quartzFrame, currentPID)
        if !owners.isEmpty {
            let list = owners.joined(separator: "、")
            return "检测到屏幕 \(display.index) 含敏感窗口（\(list)），已阻止自动截屏；如需局部内容请手动框选非敏感区域"
        }
        return nil
    }

    private func resolveFocusedDisplay(in displays: [DisplayDescriptor]) -> DisplayDescriptor? {
        if let screen = CaptureGeometry.focusedScreen(for: petAnchorFrame) {
            let id = CaptureGeometry.displayID(for: screen)
            if let match = displays.first(where: { $0.displayID == id }) {
                return match
            }
        }
        return displays.first(where: \.isPrimary) ?? displays.first
    }

    private func currentActiveSource() -> CaptureSource? {
        switch state {
        case .cameraPermissionPrompt, .cameraPreparing, .cameraPreview, .cameraPhotoReview:
            return .camera
        case .screenPermissionPrompt, .screenHighlight, .screenPicking, .screenCropping:
            return .screen
        case .retakeWindow(_, let source):
            return source
        case .idle, .confirming:
            return nil
        }
    }

    private func formatDuration(_ sec: TimeInterval) -> String {
        if sec.rounded() == sec {
            return "\(Int(sec))s"
        }
        return String(format: "%.1fs", sec)
    }

    private static func digitIndex(keyCode: UInt16, characters: String?) -> Int? {
        switch Int(keyCode) {
        case kVK_ANSI_1: return 1
        case kVK_ANSI_2: return 2
        case kVK_ANSI_3: return 3
        case kVK_ANSI_4: return 4
        case kVK_ANSI_5: return 5
        case kVK_ANSI_6: return 6
        case kVK_ANSI_7: return 7
        case kVK_ANSI_8: return 8
        case kVK_ANSI_9: return 9
        default: break
        }
        if let ch = characters, ch.count == 1, let v = Int(ch), (1...9).contains(v) {
            return v
        }
        return nil
    }

    private static func defaultOpenSystemSettings(source: CaptureSource) {
        let pane = source == .camera
            ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        if let url = URL(string: pane) {
            NSWorkspace.shared.open(url)
        }
    }
}
