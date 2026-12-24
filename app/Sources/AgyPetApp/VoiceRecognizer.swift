import Foundation
import AVFoundation
import Speech

private final class VoiceTapBridge: @unchecked Sendable {
    private let lock = NSLock()
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recentBuffers: [AVAudioPCMBuffer] = []
    private let maxCachedBuffers = 200 // ~4.5s at 1024 frames / 44.1-48kHz

    // Compact 16kHz mono PCM16 accumulator for high-accuracy local ASR refinement (max 60s ~= 1.92 MB).
    private static let targetSampleRate: Double = 16000.0
    private static let maxRecordedSamples: Int = 16000 * 60
    private var recordedPCM16: [Int16] = []
    private var resamplePhase: Double = 0.0

    func reset(request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        currentRequest = request
        recentBuffers.removeAll(keepingCapacity: true)
        recordedPCM16.removeAll(keepingCapacity: true)
        resamplePhase = 0.0
        lock.unlock()
    }

    func appendAndRecord(_ buffer: AVAudioPCMBuffer) {
        let copy = Self.cloneBuffer(buffer)
        lock.lock()
        let pcm16Chunk = Self.extract16kMonoPCM16(from: buffer, phase: &resamplePhase)
        let req = currentRequest
        if let copy = copy {
            recentBuffers.append(copy)
            if recentBuffers.count > maxCachedBuffers {
                recentBuffers.removeFirst(recentBuffers.count - maxCachedBuffers)
            }
        }
        if !pcm16Chunk.isEmpty {
            recordedPCM16.append(contentsOf: pcm16Chunk)
            if recordedPCM16.count > Self.maxRecordedSamples {
                recordedPCM16.removeFirst(recordedPCM16.count - Self.maxRecordedSamples)
            }
        }
        lock.unlock()
        req?.append(buffer)
    }

    func exportRecordedWAV() -> (data: Data, durationSec: Double)? {
        lock.lock()
        let snapshot = recordedPCM16
        lock.unlock()
        guard !snapshot.isEmpty else { return nil }
        let durationSec = Double(snapshot.count) / Self.targetSampleRate
        let wav = Self.encodeWAV(pcm16: snapshot, sampleRate: UInt32(Self.targetSampleRate))
        return (wav, durationSec)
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
        recordedPCM16.removeAll(keepingCapacity: false)
        resamplePhase = 0.0
        lock.unlock()
        req?.endAudio()
    }

    private static func extract16kMonoPCM16(from buffer: AVAudioPCMBuffer, phase: inout Double) -> [Int16] {
        let frameCount = Int(buffer.frameLength)
        let srcRate = buffer.format.sampleRate
        guard frameCount > 0, srcRate > 0 else { return [] }

        var mono = [Float](repeating: 0, count: frameCount)
        let channels = max(1, Int(buffer.format.channelCount))
        if let floatData = buffer.floatChannelData {
            if channels == 1 {
                let src = floatData[0]
                for i in 0..<frameCount { mono[i] = src[i] }
            } else {
                let invCh = 1.0 / Float(channels)
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for ch in 0..<channels { sum += floatData[ch][i] }
                    mono[i] = sum * invCh
                }
            }
        } else if let int16Data = buffer.int16ChannelData {
            let scale: Float = 1.0 / 32768.0
            let src = int16Data[0]
            for i in 0..<frameCount { mono[i] = Float(src[i]) * scale }
        } else {
            return []
        }

        let step = srcRate / targetSampleRate
        if abs(step - 1.0) < 0.001 {
            return mono.map { s in
                let clamped = max(-1.0, min(1.0, s))
                return Int16((clamped * 32767.0).rounded())
            }
        }

        var out: [Int16] = []
        out.reserveCapacity(Int(Double(frameCount) / step) + 2)
        var pos = phase
        let limit = Double(frameCount - 1)
        while pos <= limit {
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let s0 = mono[idx]
            let s1 = (idx + 1 < frameCount) ? mono[idx + 1] : s0
            let interp = s0 + (s1 - s0) * frac
            let clamped = max(-1.0, min(1.0, interp))
            out.append(Int16((clamped * 32767.0).rounded()))
            pos += step
        }
        phase = pos - Double(frameCount)
        if phase < 0 { phase = 0 }
        return out
    }

    private static func encodeWAV(pcm16: [Int16], sampleRate: UInt32) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm16.count * MemoryLayout<Int16>.size)
        let riffSize = UInt32(36) + dataSize

        var data = Data(capacity: 44 + Int(dataSize))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        var leRiff = riffSize.littleEndian
        data.append(Data(bytes: &leRiff, count: 4))
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        var fmtSize = UInt32(16).littleEndian
        data.append(Data(bytes: &fmtSize, count: 4))
        var audioFormat = UInt16(1).littleEndian
        data.append(Data(bytes: &audioFormat, count: 2))
        var ch = numChannels.littleEndian
        data.append(Data(bytes: &ch, count: 2))
        var sr = sampleRate.littleEndian
        data.append(Data(bytes: &sr, count: 4))
        var br = byteRate.littleEndian
        data.append(Data(bytes: &br, count: 4))
        var ba = blockAlign.littleEndian
        data.append(Data(bytes: &ba, count: 2))
        var bps = bitsPerSample.littleEndian
        data.append(Data(bytes: &bps, count: 2))
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        var ds = dataSize.littleEndian
        data.append(Data(bytes: &ds, count: 4))
        pcm16.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                data.append(UnsafeBufferPointer(start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self), count: Int(dataSize)))
            }
        }
        return data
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

private final class VoiceAudioController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.agypet.voice.audio", qos: .userInitiated)
    private let audioEngine = AVAudioEngine()
    private var tapInstalled = false

    func startCapture(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async -> Result<Void, Error> {
        await withCheckedContinuation { cont in
            queue.async { [weak self] in
                guard let self = self else {
                    cont.resume(returning: .failure(NSError(domain: "AgyPet.Voice", code: -1, userInfo: [NSLocalizedDescriptionKey: "录音控制器已释放"])))
                    return
                }
                if self.audioEngine.isRunning {
                    self.audioEngine.stop()
                }
                let inputNode = self.audioEngine.inputNode
                if self.tapInstalled {
                    inputNode.removeTap(onBus: 0)
                    self.tapInstalled = false
                }
                let format = inputNode.outputFormat(forBus: 0)
                guard format.sampleRate > 0 && format.channelCount > 0 else {
                    cont.resume(returning: .failure(NSError(domain: "AgyPet.Voice", code: -2, userInfo: [NSLocalizedDescriptionKey: "未检测到可用麦克风输入设备"])))
                    return
                }
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    onBuffer(buffer)
                }
                self.tapInstalled = true
                self.audioEngine.prepare()
                do {
                    try self.audioEngine.start()
                    cont.resume(returning: .success(()))
                } catch {
                    inputNode.removeTap(onBus: 0)
                    self.tapInstalled = false
                    if self.audioEngine.isRunning {
                        self.audioEngine.stop()
                    }
                    cont.resume(returning: .failure(error))
                }
            }
        }
    }

    func stopCapture() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.tapInstalled {
                self.audioEngine.inputNode.removeTap(onBus: 0)
                self.tapInstalled = false
            }
            if self.audioEngine.isRunning {
                self.audioEngine.stop()
            }
        }
    }
}

@MainActor
final class VoiceRecognizer {
    private let recognizer: SFSpeechRecognizer?
    private let audioController = VoiceAudioController()
    private let tapBridge = VoiceTapBridge()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    private(set) var isListening = false
    private var isStarting = false
    private(set) var latestTranscript = ""
    private(set) var lastRecordedWAV: Data?
    private(set) var lastRecordedDurationSec: Double = 0
    var contextualStrings: [String] = AppConfig.defaultSTTHotwords
    var activePackId: String = ""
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
        if isListening || isStarting { return isListening }

        guard let recognizer = recognizer, recognizer.isAvailable else {
            onError?("语音识别暂不可用，请检查系统语音设置")
            return false
        }

        isStarting = true
        activeSessionID &+= 1
        let sessionID = activeSessionID
        defer {
            if self.activeSessionID == sessionID {
                self.isStarting = false
            }
        }

        let granted = await requestPermissions()
        guard self.activeSessionID == sessionID else {
            return false
        }
        guard granted else {
            onError?("请在「系统设置 → 隐私与安全性」开启 AGY-Pet 的麦克风与语音识别权限哦~")
            return false
        }

        finishFinalizeIfWaiting()
        cleanupEngine()
        latestTranscript = ""
        lastRecordedWAV = nil
        lastRecordedDurationSec = 0
        didRetryOnlineInSession = false

        let request = makeRecognitionRequest(recognizer: recognizer, allowOnDevice: preferOnDevice)
        self.recognitionRequest = request
        tapBridge.reset(request: request)

        let bridge = self.tapBridge
        let startResult = await audioController.startCapture { [weak self] buffer in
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

        guard self.activeSessionID == sessionID else {
            audioController.stopCapture()
            return false
        }

        if case let .failure(error) = startResult {
            cleanupEngine()
            let msg = (error as NSError).domain == "AgyPet.Voice"
                ? error.localizedDescription
                : "无法启动麦克风录音：\(error.localizedDescription)"
            onError?(msg)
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
        if !contextualStrings.isEmpty {
            request.contextualStrings = contextualStrings
        }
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
                    let rawText = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    let text = AppConfig.applySTTCorrections(rawText, activePackId: self.activePackId)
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

        audioController.stopCapture()
        if let exported = tapBridge.exportRecordedWAV() {
            self.lastRecordedWAV = exported.data
            self.lastRecordedDurationSec = exported.durationSec
        } else {
            self.lastRecordedWAV = nil
            self.lastRecordedDurationSec = 0
        }
        tapBridge.endCurrentAudio()
        recognitionRequest?.endAudio()

        // When endpointing has already observed clean silence and partial text is non-empty,
        // keep a 0.38s post-endAudio grace window so the final Chinese syllable is never clipped.
        let configuredWait = min(3.0, max(0.35, finalizeTimeoutSec))
        let baseWait = (fastAfterSilence && !latestTranscript.isEmpty) ? min(0.38, configuredWait) : configuredWait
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

    func clearRecordedWAV() {
        lastRecordedWAV = nil
        lastRecordedDurationSec = 0
    }

    func cancel() {
        activeSessionID &+= 1
        activeTaskGen &+= 1
        isStarting = false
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
        audioController.stopCapture()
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
