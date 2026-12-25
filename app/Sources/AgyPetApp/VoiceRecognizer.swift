import Foundation
import AVFoundation
import Speech

private struct UncheckedPCMBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

private struct UncheckedSpeechRequest: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest
}

/// Fixed-capacity O(1) circular ring buffer for 16kHz mono Int16 samples (eliminates O(N) `removeFirst` memmoves).
private struct PCM16RingBuffer {
    let capacity: Int
    private var storage: [Int16] = []
    private var writeIndex: Int = 0
    private(set) var count: Int = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    mutating func prepare() {
        if storage.count != capacity {
            storage = [Int16](repeating: 0, count: capacity)
        }
        writeIndex = 0
        count = 0
    }

    mutating func releaseStorage() {
        storage.removeAll(keepingCapacity: false)
        writeIndex = 0
        count = 0
    }

    mutating func append(_ src: UnsafePointer<Int16>, sampleCount: Int) {
        guard sampleCount > 0 else { return }
        if storage.count != capacity {
            storage = [Int16](repeating: 0, count: capacity)
        }
        var offset = 0
        var remaining = sampleCount
        if remaining >= capacity {
            offset = sampleCount - capacity
            remaining = capacity
            writeIndex = 0
            count = 0
        }

        storage.withUnsafeMutableBufferPointer { dstBuf in
            guard let dstBase = dstBuf.baseAddress else { return }
            while remaining > 0 {
                let chunk = min(remaining, capacity - writeIndex)
                dstBase.advanced(by: writeIndex).update(from: src.advanced(by: offset), count: chunk)
                writeIndex += chunk
                if writeIndex == capacity {
                    writeIndex = 0
                }
                offset += chunk
                remaining -= chunk
            }
        }
        count = min(capacity, count + sampleCount)
    }

    func snapshot() -> [Int16] {
        guard count > 0, storage.count == capacity else { return [] }
        var out = [Int16](repeating: 0, count: count)
        let start = (writeIndex - count + capacity) % capacity
        let firstPart = min(count, capacity - start)
        let secondPart = count - firstPart
        storage.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                dstBase.update(from: srcBase.advanced(by: start), count: firstPart)
                if secondPart > 0 {
                    dstBase.advanced(by: firstPart).update(from: srcBase, count: secondPart)
                }
            }
        }
        return out
    }
}

/// Fixed-capacity O(1) circular buffer for recent `AVAudioPCMBuffer` chunks used during online fallback replay.
private struct RecentBufferRing {
    let capacity: Int
    private var storage: [AVAudioPCMBuffer?]
    private var writeIndex: Int = 0
    private var count: Int = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.storage = [AVAudioPCMBuffer?](repeating: nil, count: max(1, capacity))
    }

    mutating func append(_ buffer: AVAudioPCMBuffer) {
        storage[writeIndex] = buffer
        writeIndex = (writeIndex + 1) % capacity
        if count < capacity {
            count += 1
        }
    }

    mutating func removeAll() {
        for i in 0..<capacity {
            storage[i] = nil
        }
        writeIndex = 0
        count = 0
    }

    func snapshot() -> [AVAudioPCMBuffer] {
        guard count > 0 else { return [] }
        var result: [AVAudioPCMBuffer] = []
        result.reserveCapacity(count)
        let start = (writeIndex - count + capacity) % capacity
        for i in 0..<count {
            if let buf = storage[(start + i) % capacity] {
                result.append(buf)
            }
        }
        return result
    }
}

private final class VoiceTapBridge: @unchecked Sendable {
    // Dedicated serial queue owns all mutable audio state: zero NSLock contention on the realtime tap thread.
    private let processingQueue = DispatchQueue(label: "com.agypet.voice.tap.processing", qos: .userInitiated)
    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recentBuffers = RecentBufferRing(capacity: 200) // ~4.5s at 1024 frames / 44.1-48kHz

    // Compact 16kHz mono PCM16 ring buffer for high-accuracy local ASR refinement (max 60s ~= 1.92 MB).
    private static let targetSampleRate: Double = 16000.0
    private static let maxRecordedSamples: Int = 16000 * 60
    private static let levelThrottleIntervalNs: UInt64 = 40_000_000 // 0.04s
    private static let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: false
    )!

    private var recordedRing = PCM16RingBuffer(capacity: maxRecordedSamples)
    private var audioConverter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var convertedScratchBuffer: AVAudioPCMBuffer?
    private var lastLevelEmitUptimeNs: UInt64 = 0
    private var onThrottledLevel: (@Sendable (Double) -> Void)?

    func reset(
        request: SFSpeechAudioBufferRecognitionRequest?,
        onLevel: (@Sendable (Double) -> Void)?
    ) {
        let boxedRequest = request.map(UncheckedSpeechRequest.init)
        processingQueue.async {
            self.currentRequest = boxedRequest?.request
            self.onThrottledLevel = onLevel
            self.recentBuffers.removeAll()
            self.recordedRing.prepare()
            self.audioConverter?.reset()
            self.lastLevelEmitUptimeNs = 0
        }
    }

    /// Invoked on the AVAudioEngine tap thread: performs only a minimal PCM copy and immediately hands off
    /// to `processingQueue` — no locks, no resampling, no `removeFirst`, and no `@MainActor Task` spawning here.
    func enqueueTapBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let copy = Self.cloneBuffer(buffer) else { return }
        let boxed = UncheckedPCMBuffer(buffer: copy)
        processingQueue.async {
            self.processBufferOnQueue(boxed.buffer)
        }
    }

    func finalizeAndExportWAV() async -> (data: Data, durationSec: Double)? {
        await withCheckedContinuation { cont in
            processingQueue.async {
                let req = self.currentRequest
                self.currentRequest = nil
                self.onThrottledLevel = nil
                req?.endAudio()

                let snapshot = self.recordedRing.snapshot()
                guard !snapshot.isEmpty else {
                    cont.resume(returning: nil)
                    return
                }
                let durationSec = Double(snapshot.count) / Self.targetSampleRate
                let wav = Self.encodeWAV(pcm16: snapshot, sampleRate: UInt32(Self.targetSampleRate))
                cont.resume(returning: (wav, durationSec))
            }
        }
    }

    func swapRequestAndReplay(_ newRequest: SFSpeechAudioBufferRecognitionRequest, endAudioImmediately: Bool) {
        let boxedRequest = UncheckedSpeechRequest(request: newRequest)
        processingQueue.async {
            let req = boxedRequest.request
            self.currentRequest = endAudioImmediately ? nil : req
            let snapshot = self.recentBuffers.snapshot()
            for buf in snapshot {
                req.append(buf)
            }
            if endAudioImmediately {
                req.endAudio()
            }
        }
    }

    func clear() {
        processingQueue.async {
            let req = self.currentRequest
            self.currentRequest = nil
            self.onThrottledLevel = nil
            self.recentBuffers.removeAll()
            self.recordedRing.releaseStorage()
            self.audioConverter = nil
            self.converterInputFormat = nil
            self.convertedScratchBuffer = nil
            self.lastLevelEmitUptimeNs = 0
            req?.endAudio()
        }
    }

    private func processBufferOnQueue(_ buffer: AVAudioPCMBuffer) {
        if let req = currentRequest {
            req.append(buffer)
        }
        recentBuffers.append(buffer)
        appendConverted16kMonoPCM16(from: buffer)

        // Evaluate 0.04s throttle on the serial audio queue BEFORE computing RMS or spawning any @MainActor Task.
        if let onLevel = onThrottledLevel {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if lastLevelEmitUptimeNs == 0 || nowNs &- lastLevelEmitUptimeNs >= Self.levelThrottleIntervalNs {
                lastLevelEmitUptimeNs = nowNs
                let rms = Self.computeRMS(buffer: buffer)
                onLevel(rms)
            }
        }
    }

    private func appendConverted16kMonoPCM16(from buffer: AVAudioPCMBuffer) {
        let frameCount = Int(buffer.frameLength)
        let srcFormat = buffer.format
        guard frameCount > 0, srcFormat.sampleRate > 0, srcFormat.channelCount > 0 else { return }

        // Fast path when input is already 16kHz mono Int16.
        if abs(srcFormat.sampleRate - Self.targetSampleRate) < 0.01,
           srcFormat.channelCount == 1,
           srcFormat.commonFormat == .pcmFormatInt16,
           let int16Data = buffer.int16ChannelData {
            recordedRing.append(int16Data[0], sampleCount: frameCount)
            return
        }

        // Reuse AVAudioConverter across buffers so its anti-aliasing polyphase low-pass filter stays continuous.
        if audioConverter == nil || converterInputFormat != srcFormat {
            guard let converter = AVAudioConverter(from: srcFormat, to: Self.targetFormat) else {
                return
            }
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            converter.downmix = true
            audioConverter = converter
            converterInputFormat = srcFormat
        }
        guard let converter = audioConverter else { return }

        let ratio = Self.targetSampleRate / srcFormat.sampleRate
        let neededFrames = max(64, AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 64)
        let outBuffer: AVAudioPCMBuffer
        if let scratch = convertedScratchBuffer, scratch.frameCapacity >= neededFrames {
            outBuffer = scratch
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: Self.targetFormat, frameCapacity: neededFrames) else {
                return
            }
            convertedScratchBuffer = allocated
            outBuffer = allocated
        }
        outBuffer.frameLength = 0

        var didSupplyInput = false
        var convertError: NSError?
        let status = converter.convert(to: outBuffer, error: &convertError) { _, outStatus in
            if didSupplyInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            didSupplyInput = true
            outStatus.pointee = .haveData
            return buffer
        }

        if status == .error || convertError != nil {
            return
        }
        let produced = Int(outBuffer.frameLength)
        if produced > 0, let outSamples = outBuffer.int16ChannelData {
            recordedRing.append(outSamples[0], sampleCount: produced)
        }
    }

    private static func computeRMS(buffer: AVAudioPCMBuffer) -> Double {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0.0 }
        var sum: Float = 0.0
        if let channelData = buffer.floatChannelData {
            let samples = channelData[0]
            for i in 0..<frameCount {
                let s = samples[i]
                sum += s * s
            }
        } else if let int16Data = buffer.int16ChannelData {
            let samples = int16Data[0]
            let scale: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                let s = Float(samples[i]) * scale
                sum += s * s
            }
        } else {
            return 0.0
        }
        let rms = sqrt(sum / Float(frameCount))
        // Map typical voice RMS (0.005..0.15) cleanly into 0.0..1.0
        return min(1.0, max(0.0, Double(rms * 8.5)))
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
        let isInterleaved = buffer.format.isInterleaved
        let copyCount = isInterleaved ? frameCount * channelCount : frameCount
        let planeCount = isInterleaved ? 1 : channelCount

        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            for ch in 0..<planeCount {
                dst[ch].update(from: src[ch], count: copyCount)
            }
            return copy
        }
        if let src = buffer.int16ChannelData, let dst = copy.int16ChannelData {
            for ch in 0..<planeCount {
                dst[ch].update(from: src[ch], count: copyCount)
            }
            return copy
        }
        if let src = buffer.int32ChannelData, let dst = copy.int32ChannelData {
            for ch in 0..<planeCount {
                dst[ch].update(from: src[ch], count: copyCount)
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
            self?.stopCaptureLocked()
        }
    }

    func stopCaptureAsync() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [weak self] in
                self?.stopCaptureLocked()
                cont.resume()
            }
        }
    }

    private func stopCaptureLocked() {
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning {
            audioEngine.stop()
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
        tapBridge.reset(request: request) { [weak self] rms in
            Task { @MainActor [weak self] in
                guard let self = self, self.isListening, self.activeSessionID == sessionID else { return }
                self.onLevelUpdate?(rms)
            }
        }

        let bridge = self.tapBridge
        let startResult = await audioController.startCapture { buffer in
            bridge.enqueueTapBuffer(buffer)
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

        await audioController.stopCaptureAsync()
        guard self.activeSessionID == sessionID else {
            return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let exported = await tapBridge.finalizeAndExportWAV() {
            guard self.activeSessionID == sessionID else {
                return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.lastRecordedWAV = exported.data
            self.lastRecordedDurationSec = exported.durationSec
        } else {
            guard self.activeSessionID == sessionID else {
                return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.lastRecordedWAV = nil
            self.lastRecordedDurationSec = 0
        }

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
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }
}
