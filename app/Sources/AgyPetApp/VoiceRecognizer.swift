import Foundation
import AVFoundation
import Speech

private final class VoiceTapBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recentBuffers: [AVAudioPCMBuffer] = []
    private let maxCachedBuffers = 200 // ~4.5s at 1024 frames / 44.1-48kHz

    func reset(request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        currentRequest = request
        recentBuffers.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func appendAndRecord(_ buffer: AVAudioPCMBuffer) {
        let copy = Self.cloneBuffer(buffer)
        lock.lock()
        let req = currentRequest
        if let copy = copy {
            recentBuffers.append(copy)
            if recentBuffers.count > maxCachedBuffers {
                recentBuffers.removeFirst(recentBuffers.count - maxCachedBuffers)
            }
        }
        lock.unlock()
        req?.append(buffer)
    }

    func swapRequestAndReplay(_ newRequest: SFSpeechAudioBufferRecognitionRequest, endAudioImmediately: Bool) {
        lock.lock()
        currentRequest = endAudioImmediately ? nil : newRequest
        let snapshot = recentBuffers
        lock.unlock()

        for buf in snapshot {
            newRequest.append(buf)
        }
        if endAudioImmediately {
            newRequest.endAudio()
        }
    }

    func endCurrentAudio() {
        lock.lock()
        let req = currentRequest
        currentRequest = nil
        lock.unlock()
        req?.endAudio()
    }

    func clear() {
        lock.lock()
        let req = currentRequest
        currentRequest = nil
        recentBuffers.removeAll(keepingCapacity: false)
        lock.unlock()
        req?.endAudio()
    }

    private static func cloneBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return nil
        }
        copy.frameLength = buffer.frameLength
        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            for ch in 0..<channelCount {
                dst[ch].update(from: src[ch], count: frameCount)
            }
            return copy
        }
        if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            for ch in 0..<channelCount {
                dst[ch].update(from: src[ch], count: frameCount)
            }
            return copy
        }
        return nil
    }
}

@MainActor
final class VoiceRecognizer {
    private let recognizer: SFSpeechRecognizer?
    private let audioEngine = AVAudioEngine()
    private let tapBridge = VoiceTapBridge()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private(set) var isListening = false
    private(set) var latestTranscript = ""
    private var pendingFinalizeContinuation: CheckedContinuation<String, Never>?
    private var lastLevelEmitTime: TimeInterval = 0
    private var activeSessionID: UInt64 = 0
    private var activeTaskGen: UInt64 = 0
    private var didRetryOnlineInSession = false

    var onPartialTranscript: ((String) -> Void)?
    var onLevelUpdate: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    /// Fired when SFSpeechRecognizer finishes or terminates while `isListening` is still true
    /// (e.g. macOS ~60s recognition timeout or silence termination in continuous chat mode).
    var onSessionEnded: ((Bool) -> Void)?

    init(localeIdentifier: String = "zh-CN") {
        self.recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))
    }

    func requestPermissions() async -> Bool {
        let speechOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let current = SFSpeechRecognizer.authorizationStatus()
            if current == .authorized {
                cont.resume(returning: true)
                return
            }
            if current == .denied || current == .restricted {
                cont.resume(returning: false)
                return
            }
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status == .authorized)
            }
        }
        guard speechOK else { return false }

        let micOK = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized:
                cont.resume(returning: true)
            case .denied, .restricted:
                cont.resume(returning: false)
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            @unknown default:
                cont.resume(returning: false)
            }
        }
        return micOK
    }

    /// Max seconds to wait after `endAudio()` for SFSpeechRecognizer's `isFinal` callback.
    /// Returns immediately once `isFinal` arrives; extending this prevents tail-word truncation
    /// when speaking slowly without slowing down normal fast finalization.
    var finalizeTimeoutSec: TimeInterval = 1.2

    /// Brief tail capture after push-to-talk key release so releasing the hotkey right as
    /// the last syllable finishes does not clip the final word.
    static let pushToTalkTailGraceSec: TimeInterval = 0.18

    private var preferOnDevice = true

    func startListening() async -> Bool {
        if isListening { return true }

        guard let recognizer = recognizer, recognizer.isAvailable else {
            onError?("语音识别暂不可用，请检查系统语音设置")
            return false
        }

        let granted = await requestPermissions()
        guard granted else {
            onError?("请在「系统设置 → 隐私与安全性」开启 AGY-Pet 的麦克风与语音识别权限哦~")
            return false
        }

        finishFinalizeIfWaiting()
        cleanupEngine()
        activeSessionID &+= 1
        let sessionID = activeSessionID
        latestTranscript = ""
        didRetryOnlineInSession = false

        let request = makeRecognitionRequest(recognizer: recognizer, allowOnDevice: preferOnDevice)
        self.recognitionRequest = request
        tapBridge.reset(request: request)

        let inputNode = audioEngine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            onError?("未检测到可用麦克风输入设备")
            return false
        }

        let bridge = self.tapBridge
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            bridge.appendAndRecord(buffer)
            let rms = Self.computeRMS(buffer: buffer)
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self = self, self.isListening, self.activeSessionID == sessionID else { return }
                if now - self.lastLevelEmitTime >= 0.04 {
                    self.lastLevelEmitTime = now
                    self.onLevelUpdate?(rms)
                }
            }
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            cleanupEngine()
            onError?("无法启动麦克风录音：\(error.localizedDescription)")
            return false
        }

        isListening = true
        startRecognitionTask(recognizer: recognizer, request: request, sessionID: sessionID)
        return true
    }

    private func makeRecognitionRequest(recognizer: SFSpeechRecognizer, allowOnDevice: Bool) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if #available(macOS 13.0, *), allowOnDevice, recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        } else if #available(macOS 13.0, *) {
            request.requiresOnDeviceRecognition = false
        }
        request.taskHint = .dictation
        return request
    }

    private func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        sessionID: UInt64
    ) {
        activeTaskGen &+= 1
        let taskGen = activeTaskGen
        let usedOnDevice: Bool
        if #available(macOS 13.0, *) {
            usedOnDevice = request.requiresOnDeviceRecognition
        } else {
            usedOnDevice = false
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self = self,
                      self.activeSessionID == sessionID,
                      self.activeTaskGen == taskGen else { return }

                if let result = result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        self.latestTranscript = text
                        self.onPartialTranscript?(text)
                    }
                    if result.isFinal {
                        if self.pendingFinalizeContinuation != nil {
                            self.finishFinalizeIfWaiting()
                        } else if self.isListening {
                            let hadText = !self.latestTranscript.isEmpty
                            self.onSessionEnded?(hadText)
                        }
                    }
                }

                if let error = error {
                    // Immediate same-session online fallback if local macOS offline zh-CN dictation pack is missing!
                    if usedOnDevice && self.latestTranscript.isEmpty && !self.didRetryOnlineInSession && (self.isListening || self.pendingFinalizeContinuation != nil) {
                        self.preferOnDevice = false
                        self.didRetryOnlineInSession = true
                        self.retryOnlineInCurrentSession(sessionID: sessionID)
                        _ = error
                        return
                    }

                    if self.pendingFinalizeContinuation != nil {
                        self.finishFinalizeIfWaiting()
                    } else if self.isListening {
                        let hadText = !self.latestTranscript.isEmpty
                        self.onSessionEnded?(hadText)
                    }
                    _ = error
                }
            }
        }
    }

    private func retryOnlineInCurrentSession(sessionID: UInt64) {
        guard let recognizer = recognizer, recognizer.isAvailable else {
            if pendingFinalizeContinuation != nil {
                finishFinalizeIfWaiting()
            } else if isListening {
                onSessionEnded?(false)
            }
            return
        }

        recognitionTask?.cancel()
        recognitionTask = nil

        let fallbackRequest = makeRecognitionRequest(recognizer: recognizer, allowOnDevice: false)
        self.recognitionRequest = fallbackRequest
        let endImmediately = !isListening
        tapBridge.swapRequestAndReplay(fallbackRequest, endAudioImmediately: endImmediately)
        startRecognitionTask(recognizer: recognizer, request: fallbackRequest, sessionID: sessionID)
    }

    func stopAndFinalize(tailGraceSec: TimeInterval = 0, fastAfterSilence: Bool = false) async -> String {
        guard isListening else { return latestTranscript }
        isListening = false
        let sessionID = activeSessionID
        onLevelUpdate?(0.0)

        if tailGraceSec > 0 {
            let graceNs = UInt64(min(0.6, tailGraceSec) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: graceNs)
            guard self.activeSessionID == sessionID else {
                return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        tapBridge.endCurrentAudio()
        recognitionRequest?.endAudio()

        // When endpointing has already observed >= 0.9s of clean silence and partial text is non-empty,
        // SFSpeechRecognizer has already decoded the speech frames — cap post-endAudio wait to 0.25s!
        let configuredWait = min(3.0, max(0.25, finalizeTimeoutSec))
        let baseWait = (fastAfterSilence && !latestTranscript.isEmpty) ? min(0.25, configuredWait) : configuredWait
        let waitSec = didRetryOnlineInSession ? max(baseWait, 1.5) : baseWait
        let waitNs = UInt64(waitSec * 1_000_000_000)

        let finalText = await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            self.pendingFinalizeContinuation = cont
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: waitNs)
                guard let self = self, self.activeSessionID == sessionID else { return }
                self.finishFinalizeIfWaiting()
            }
        }

        if self.activeSessionID == sessionID {
            cleanupEngine()
        }
        return finalText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func cancel() {
        activeSessionID &+= 1
        activeTaskGen &+= 1
        isListening = false
        finishFinalizeIfWaiting()
        cleanupEngine()
        onLevelUpdate?(0.0)
    }

    private func finishFinalizeIfWaiting() {
        if let cont = pendingFinalizeContinuation {
            pendingFinalizeContinuation = nil
            cont.resume(returning: latestTranscript)
        }
    }

    private func cleanupEngine() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        tapBridge.clear()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private nonisolated static func computeRMS(buffer: AVAudioPCMBuffer) -> Double {
        guard let channelData = buffer.floatChannelData else { return 0.0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0.0 }
        let samples = channelData[0]
        var sum: Float = 0.0
        for i in 0..<frameCount {
            let s = samples[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frameCount))
        // Map typical voice RMS (0.005..0.15) cleanly into 0.0..1.0
        let normalized = min(1.0, max(0.0, Double(rms * 8.5)))
        return normalized
    }
}
