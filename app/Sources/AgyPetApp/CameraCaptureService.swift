import Foundation
import AppKit
@preconcurrency import AVFoundation
import CoreMedia

enum CameraAccessStatus: Equatable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted
    case unavailable
}

enum CameraCaptureError: Error, LocalizedError, Equatable, Sendable {
    case permissionDenied
    case unavailable
    case sessionNotRunning
    case captureFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "摄像头权限未授权"
        case .unavailable: return "未检测到可用摄像头"
        case .sessionNotRunning: return "摄像头取景会话未运行"
        case .captureFailed(let msg): return "拍照失败：\(msg)"
        case .cancelled: return "拍照已取消"
        }
    }
}

@MainActor
protocol CameraCaptureServicing: AnyObject {
    var isRunning: Bool { get }
    func authorizationStatus() -> CameraAccessStatus
    func requestAccess() async -> Bool
    func makePreviewLayer() -> AVCaptureVideoPreviewLayer?
    func startPreview(onFirstFrame: @escaping @MainActor () -> Void) throws
    func capturePhotoData() async throws -> Data
    func stopAndTeardown()
}

/// Lazy-initialized macOS camera service:
/// - Never triggers TCC prompts on init or authorizationStatus().
/// - Uses horizontally mirrored AVCaptureVideoPreviewLayer + AVCapturePhotoOutput single-frame capture.
/// - Immediately calls stopRunning() and removes all inputs/outputs on completion/cancel/exit so the green LED turns off.
@MainActor
final class CameraCaptureService: NSObject, CameraCaptureServicing {
    private final class SessionBox: @unchecked Sendable {
        let session = AVCaptureSession()
        var photoOutput: AVCapturePhotoOutput?
        var videoOutput: AVCaptureVideoDataOutput?
        var activePhotoDelegate: PhotoDelegateProxy?
        var firstFrameDelegate: FirstFrameDelegateProxy?
    }

    private final class FirstFrameDelegateProxy: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        private var callback: (@Sendable () -> Void)?

        init(callback: @escaping @Sendable () -> Void) {
            self.callback = callback
        }

        func invalidate() {
            lock.lock()
            fired = true
            callback = nil
            lock.unlock()
        }

        func captureOutput(
            _ output: AVCaptureOutput,
            didOutput sampleBuffer: CMSampleBuffer,
            from connection: AVCaptureConnection
        ) {
            let cb: (@Sendable () -> Void)?
            lock.lock()
            if fired {
                cb = nil
            } else {
                fired = true
                cb = callback
                callback = nil
            }
            lock.unlock()
            cb?()
        }
    }

    private final class PhotoDelegateProxy: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
        private let continuation: OneShotContinuation<Data>
        private let onComplete: @Sendable () -> Void

        init(continuation: OneShotContinuation<Data>, onComplete: @escaping @Sendable () -> Void) {
            self.continuation = continuation
            self.onComplete = onComplete
        }

        func cancel() {
            continuation.resume(throwing: CameraCaptureError.cancelled)
            onComplete()
        }

        func photoOutput(
            _ output: AVCapturePhotoOutput,
            didFinishProcessingPhoto photo: AVCapturePhoto,
            error: Error?
        ) {
            defer { onComplete() }
            if let error = error {
                continuation.resume(throwing: CameraCaptureError.captureFailed(error.localizedDescription))
                return
            }
            guard let data = photo.fileDataRepresentation(), !data.isEmpty else {
                continuation.resume(throwing: CameraCaptureError.captureFailed("empty_photo_data"))
                return
            }
            continuation.resume(returning: data)
        }
    }

    private let sessionBox = SessionBox()
    private let sessionQueue = DispatchQueue(label: "com.agypet.camera.session", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "com.agypet.camera.sample", qos: .userInitiated)

    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var firstFrameFallbackWork: DispatchWorkItem?
    private var sessionToken: UInt64 = 0
    private(set) var isRunning: Bool = false

    deinit {
        let box = sessionBox
        sessionQueue.async {
            box.firstFrameDelegate?.invalidate()
            box.firstFrameDelegate = nil
            box.activePhotoDelegate?.cancel()
            box.activePhotoDelegate = nil
            Self.teardownSessionOnQueue(box)
        }
    }

    /// Reads TCC camera authorization status strictly without triggering any prompt or hardware access.
    func authorizationStatus() -> CameraAccessStatus {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .denied
        }
    }

    /// Requests camera access only after explicit user intent.
    func requestAccess() async -> Bool {
        await withCheckedContinuation { cont in
            AVCaptureDevice.requestAccess(for: .video) { granted in
                cont.resume(returning: granted)
            }
        }
    }

    /// Creates (or returns) a horizontally mirrored preview layer bound to the capture session.
    func makePreviewLayer() -> AVCaptureVideoPreviewLayer? {
        guard authorizationStatus() == .authorized else { return nil }
        if let existing = previewLayer {
            existing.session = sessionBox.session
            Self.applyMirroring(to: existing)
            return existing
        }
        let layer = AVCaptureVideoPreviewLayer(session: sessionBox.session)
        layer.videoGravity = .resizeAspectFill
        Self.applyMirroring(to: layer)
        previewLayer = layer
        return layer
    }

    /// Configures and starts the AVCaptureSession lazily. Fires `onFirstFrame` once when the first
    /// sample frame arrives, or after a 1.2s fallback if preview frames stall on edge hardware.
    func startPreview(onFirstFrame: @escaping @MainActor () -> Void) throws {
        guard authorizationStatus() == .authorized else {
            throw CameraCaptureError.permissionDenied
        }
        guard let device = AVCaptureDevice.default(for: .video) else {
            throw CameraCaptureError.unavailable
        }

        // Clean any prior run before starting fresh
        stopAndTeardown()

        sessionToken &+= 1
        let myToken = sessionToken
        isRunning = true

        // Track one-shot MainActor delivery across real frame callback and 1.2s fallback
        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func fireIfNeeded() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if fired { return false }
                fired = true
                return true
            }
        }
        let once = OnceFlag()
        let deliverFirstFrame: @Sendable () -> Void = { [weak self] in
            guard once.fireIfNeeded() else { return }
            Task { @MainActor [weak self] in
                guard let self = self, self.sessionToken == myToken, self.isRunning else { return }
                self.firstFrameFallbackWork?.cancel()
                self.firstFrameFallbackWork = nil
                onFirstFrame()
            }
        }

        let fallback = DispatchWorkItem {
            deliverFirstFrame()
        }
        firstFrameFallbackWork = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + CaptureConstants.cameraFirstFrameFallbackSec, execute: fallback)

        let box = sessionBox
        let sampleQ = sampleQueue

        sessionQueue.async { [weak self] in
            do {
                let input = try AVCaptureDeviceInput(device: device)
                let photoOutput = AVCapturePhotoOutput()
                let videoOutput = AVCaptureVideoDataOutput()
                videoOutput.alwaysDiscardsLateVideoFrames = true

                let frameProxy = FirstFrameDelegateProxy(callback: deliverFirstFrame)
                videoOutput.setSampleBufferDelegate(frameProxy, queue: sampleQ)

                let session = box.session
                session.beginConfiguration()
                if session.canSetSessionPreset(.high) {
                    session.sessionPreset = .high
                }
                for existing in session.inputs {
                    session.removeInput(existing)
                }
                for existing in session.outputs {
                    session.removeOutput(existing)
                }
                guard session.canAddInput(input) else {
                    session.commitConfiguration()
                    throw CameraCaptureError.captureFailed("cannot_add_video_input")
                }
                session.addInput(input)

                guard session.canAddOutput(photoOutput) else {
                    session.commitConfiguration()
                    throw CameraCaptureError.captureFailed("cannot_add_photo_output")
                }
                session.addOutput(photoOutput)

                if session.canAddOutput(videoOutput) {
                    session.addOutput(videoOutput)
                    box.videoOutput = videoOutput
                    box.firstFrameDelegate = frameProxy
                } else {
                    frameProxy.invalidate()
                }
                box.photoOutput = photoOutput
                session.commitConfiguration()

                session.startRunning()

                Task { @MainActor [weak self] in
                    guard let self = self, self.sessionToken == myToken else { return }
                    if let activeLayer = self.previewLayer {
                        activeLayer.session = box.session
                        Self.applyMirroring(to: activeLayer)
                    }
                }
            } catch {
                Self.teardownSessionOnQueue(box)
                Task { @MainActor [weak self] in
                    guard let self = self, self.sessionToken == myToken else { return }
                    self.isRunning = false
                    self.firstFrameFallbackWork?.cancel()
                    self.firstFrameFallbackWork = nil
                }
            }
        }
    }

    /// Captures a single still JPEG photo frame via AVCapturePhotoOutput.
    func capturePhotoData() async throws -> Data {
        guard isRunning else {
            throw CameraCaptureError.sessionNotRunning
        }

        let box = sessionBox
        return try await withCheckedThrowingContinuation { continuation in
            let oneShot = OneShotContinuation(continuation)
            sessionQueue.async {
                guard box.session.isRunning, let photoOutput = box.photoOutput else {
                    oneShot.resume(throwing: CameraCaptureError.sessionNotRunning)
                    return
                }
                // Cancel any stray previous request defensively
                box.activePhotoDelegate?.cancel()

                let settings: AVCapturePhotoSettings
                if photoOutput.availablePhotoCodecTypes.contains(.jpeg) {
                    settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                } else {
                    settings = AVCapturePhotoSettings()
                }
                if #available(macOS 13.0, *) {
                    let maxDims = photoOutput.maxPhotoDimensions
                    if maxDims.width > 0 && maxDims.height > 0 {
                        settings.maxPhotoDimensions = maxDims
                    }
                }

                let boxRef = box
                let proxy = PhotoDelegateProxy(continuation: oneShot) { [weak boxRef] in
                    boxRef?.activePhotoDelegate = nil
                }
                box.activePhotoDelegate = proxy
                photoOutput.capturePhoto(with: settings, delegate: proxy)
            }
        }
    }

    /// Immediately invalidates callbacks, cancels pending captures, detaches preview, stops the session,
    /// and removes all inputs/outputs so the hardware camera green indicator turns off promptly.
    func stopAndTeardown() {
        sessionToken &+= 1
        isRunning = false
        firstFrameFallbackWork?.cancel()
        firstFrameFallbackWork = nil

        if let layer = previewLayer {
            layer.session = nil
        }

        let box = sessionBox
        sessionQueue.async {
            box.firstFrameDelegate?.invalidate()
            box.firstFrameDelegate = nil
            box.activePhotoDelegate?.cancel()
            box.activePhotoDelegate = nil
            Self.teardownSessionOnQueue(box)
        }
    }

    private static func applyMirroring(to layer: AVCaptureVideoPreviewLayer) {
        if let connection = layer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    private nonisolated static func teardownSessionOnQueue(_ box: SessionBox) {
        let session = box.session
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        for input in session.inputs {
            session.removeInput(input)
        }
        for output in session.outputs {
            session.removeOutput(output)
        }
        session.commitConfiguration()
        box.photoOutput = nil
        box.videoOutput = nil
    }
}
