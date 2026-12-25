import Foundation
import AVFoundation
import Speech

// MARK: - External VAD Plugin Slot (e.g. TEN-VAD ONNX)

/// Protocol slot allowing a neural VAD implementation (such as TEN-VAD ONNX)
/// to be plugged into both `VoiceRecognizer` and `VoiceSessionEngine`.
protocol ExternalVADProcessor: AnyObject, Sendable {
    /// Evaluates a single 16kHz mono PCM16 frame (typically 20ms / 320 samples).
    /// Returns speech probability in `0.0 ... 1.0`.
    func process(pcm16Frame: UnsafeBufferPointer<Int16>, sampleRate: Int) -> Float
    /// Resets any recurrent/internal hidden state between utterances.
    func reset()
}

// MARK: - Anti-Aliased 16kHz Mono PCM16 Converter (Apple AVAudioConverter)

/// High-quality sample-rate and channel converter using Apple's native `AVAudioConverter`
/// with hardware anti-aliasing low-pass filtering. Replaces raw linear interpolation and
/// handles mono/stereo/multi-channel Float32 and Int16 inputs accurately while reusing
/// both the converter and scratch output buffer across callbacks.
final class PCM16kAntiAliasedConverter: @unchecked Sendable {
    static let targetSampleRate: Double = 16000.0
    static let targetFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: targetSampleRate,
        channels: 1,
        interleaved: true
    )!

    private struct FormatKey: Equatable {
        let sampleRate: Double
        let channels: AVAudioChannelCount
        let commonFormat: AVAudioCommonFormat
        let interleaved: Bool
    }

    private var converter: AVAudioConverter?
    private var lastFormatKey: FormatKey?
    private var scratchOutputBuffer: AVAudioPCMBuffer?

    func reset() {
        converter?.reset()
    }

    func releaseResources() {
        converter = nil
        lastFormatKey = nil
        scratchOutputBuffer = nil
    }

    /// Converts an arbitrary input `AVAudioPCMBuffer` into 16kHz mono Int16 samples.
    func convertTo16kMonoPCM16(_ inputBuffer: AVAudioPCMBuffer) -> [Int16] {
        let frameCount = Int(inputBuffer.frameLength)
        let srcFormat = inputBuffer.format
        guard frameCount > 0, srcFormat.sampleRate > 0, srcFormat.channelCount > 0 else {
            return []
        }

        // Fast path if input is already 16kHz mono Int16
        if abs(srcFormat.sampleRate - Self.targetSampleRate) < 0.5,
           srcFormat.channelCount == 1,
           srcFormat.commonFormat == .pcmFormatInt16,
           let int16Data = inputBuffer.int16ChannelData {
            return Array(UnsafeBufferPointer(start: int16Data[0], count: frameCount))
        }

        let key = FormatKey(
            sampleRate: srcFormat.sampleRate,
            channels: srcFormat.channelCount,
            commonFormat: srcFormat.commonFormat,
            interleaved: srcFormat.isInterleaved
        )
        if converter == nil || lastFormatKey != key {
            guard let newConverter = AVAudioConverter(from: srcFormat, to: Self.targetFormat) else {
                return Self.fallbackDownmixAndPack(inputBuffer)
            }
            newConverter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            newConverter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
            newConverter.primeMethod = .normal
            newConverter.downmix = true
            converter = newConverter
            lastFormatKey = key
        }

        guard let activeConverter = converter else {
            return []
        }

        let ratio = Self.targetSampleRate / srcFormat.sampleRate
        let expectedFrames = max(64, AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 64)
        let outputBuffer: AVAudioPCMBuffer
        if let scratch = scratchOutputBuffer, scratch.frameCapacity >= expectedFrames {
            outputBuffer = scratch
        } else {
            guard let allocated = AVAudioPCMBuffer(
                pcmFormat: Self.targetFormat,
                frameCapacity: expectedFrames
            ) else {
                return []
            }
            scratchOutputBuffer = allocated
            outputBuffer = allocated
        }
        outputBuffer.frameLength = 0

        var error: NSError?
        var providedInput = false
        let status = activeConverter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if providedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            providedInput = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard error == nil,
              status == .haveData || status == .inputRanDry || status == .endOfStream,
              outputBuffer.frameLength > 0,
              let outChannel = outputBuffer.int16ChannelData else {
            return []
        }

        return Array(UnsafeBufferPointer(start: outChannel[0], count: Int(outputBuffer.frameLength)))
    }

    /// Defensive fallback only if `AVAudioConverter` refuses an exotic hardware format.
    /// Properly averages all channels for both Float32 and Int16 inputs.
    private static func fallbackDownmixAndPack(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let frameCount = Int(buffer.frameLength)
        let channels = max(1, Int(buffer.format.channelCount))
        guard frameCount > 0 else { return [] }

        var mono = [Float](repeating: 0, count: frameCount)
        if let floatData = buffer.floatChannelData {
            let inv = 1.0 / Float(channels)
            for i in 0..<frameCount {
                var sum: Float = 0
                for ch in 0..<channels { sum += floatData[ch][i] }
                mono[i] = sum * inv
            }
        } else if let int16Data = buffer.int16ChannelData {
            let inv = 1.0 / (Float(channels) * 32768.0)
            for i in 0..<frameCount {
                var sum: Float = 0
                for ch in 0..<channels { sum += Float(int16Data[ch][i]) }
                mono[i] = sum * inv
            }
        } else {
            return []
        }

        return mono.map { s in
            Int16((max(-1.0, min(1.0, s)) * 32767.0).rounded())
        }
    }
}

// MARK: - O(1) Circular Ring Buffers (Eliminate O(N) `removeFirst` Memmoves)

/// Fixed-capacity O(1) circular ring buffer for 16kHz mono Int16 samples.
/// Allocates backing storage lazily on `prepare()` / first write and releases memory when idle.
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

    mutating func clearKeepingCapacity() {
        writeIndex = 0
        count = 0
    }

    mutating func releaseStorage() {
        storage.removeAll(keepingCapacity: false)
        writeIndex = 0
        count = 0
    }

    /// Appends samples in O(sampleCount) time and returns how many oldest samples were overwritten.
    @discardableResult
    mutating func append(_ src: UnsafePointer<Int16>, sampleCount: Int) -> Int {
        guard sampleCount > 0 else { return 0 }
        if storage.count != capacity {
            storage = [Int16](repeating: 0, count: capacity)
        }
        let overflow = max(0, count + sampleCount - capacity)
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
        return overflow
    }

    @discardableResult
    mutating func append(_ samples: [Int16]) -> Int {
        guard !samples.isEmpty else { return 0 }
        return samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return 0 }
            return append(base, sampleCount: samples.count)
        }
    }

    func snapshot() -> [Int16] {
        return snapshotSuffix(maxCount: count)
    }

    func snapshotSuffix(maxCount: Int) -> [Int16] {
        let take = min(count, max(0, maxCount))
        guard take > 0, storage.count == capacity else { return [] }
        var out = [Int16](repeating: 0, count: take)
        let start = (writeIndex - take + capacity) % capacity
        let firstPart = min(take, capacity - start)
        let secondPart = take - firstPart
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

// MARK: - Lightweight Frame-Level Real-Time VAD & Silence Trimmer (180ms Padding)

struct VADFrameTelemetry: Sendable {
    let isSpeech: Bool
    let speechProbability: Float
    let normalizedRMS: Double
    let noiseFloorRMS: Double
}

struct ExportedSpeechAudio: Sendable {
    let wavData: Data
    let pcm16Data: Data
    let durationSec: Double
    let trimmedLeadingMs: Int
    let trimmedTrailingMs: Int
    let hasSpeech: Bool
}

/// Processes 16kHz mono PCM16 audio in 20ms frames (320 samples):
/// - Never accumulates leading silence into the active 60s recording buffer (keeps 180ms O(1) pre-roll ring).
/// - Uses O(1) `PCM16RingBuffer` for both pre-roll and active 60s capture (eliminating O(N) `removeFirst` memmoves).
/// - Tracks last active speech frame so trailing silence beyond 180ms is trimmed cleanly on export.
/// - Supports plugging in an `ExternalVADProcessor` (e.g. TEN-VAD ONNX) with automatic built-in fallback.
final class FrameVADTrimmer: @unchecked Sendable {
    static let sampleRate: Int = 16000
    static let frameSamples: Int = 320            // 20ms @ 16kHz
    static let paddingSamples: Int = 2880         // 180ms @ 16kHz pre/post padding
    static let maxActiveSamples: Int = 16000 * 60 // 60s of active speech (~1.92 MB)

    var externalVAD: ExternalVADProcessor?

    private var frameAccumulator: [Int16] = []
    private var preRollRing = PCM16RingBuffer(capacity: paddingSamples)
    private var recordedRing = PCM16RingBuffer(capacity: maxActiveSamples)

    private var hasDetectedSpeech: Bool = false
    private var consecutiveSpeechFrames: Int = 0
    private var hangoverFramesRemaining: Int = 0
    private var totalRecordedSamples: Int = 0
    private var lastSpeechEndTotalSample: Int = 0
    private var droppedLeadingSamples: Int = 0

    // Adaptive ambient floor in linear amplitude (0.0 ... 1.0)
    private var noiseFloorLinear: Float = 0.006
    private var lastTelemetry = VADFrameTelemetry(
        isSpeech: false,
        speechProbability: 0,
        normalizedRMS: 0,
        noiseFloorRMS: 0.006
    )

    init() {
        frameAccumulator.reserveCapacity(Self.frameSamples * 2)
    }

    func reset() {
        frameAccumulator.removeAll(keepingCapacity: true)
        preRollRing.prepare()
        recordedRing.prepare()
        resetStateFields()
    }

    func releaseStorage() {
        frameAccumulator.removeAll(keepingCapacity: false)
        preRollRing.releaseStorage()
        recordedRing.releaseStorage()
        resetStateFields()
    }

    private func resetStateFields() {
        hasDetectedSpeech = false
        consecutiveSpeechFrames = 0
        hangoverFramesRemaining = 0
        totalRecordedSamples = 0
        lastSpeechEndTotalSample = 0
        droppedLeadingSamples = 0
        noiseFloorLinear = 0.006
        externalVAD?.reset()
        lastTelemetry = VADFrameTelemetry(
            isSpeech: false,
            speechProbability: 0,
            normalizedRMS: 0,
            noiseFloorRMS: 0.006
        )
    }

    @discardableResult
    func ingest(pcm16Samples: [Int16]) -> VADFrameTelemetry {
        guard !pcm16Samples.isEmpty else { return lastTelemetry }
        frameAccumulator.append(contentsOf: pcm16Samples)

        var offset = 0
        let total = frameAccumulator.count
        while total - offset >= Self.frameSamples {
            let slice = Array(frameAccumulator[offset..<(offset + Self.frameSamples)])
            offset += Self.frameSamples
            processSingleFrame(slice)
        }
        if offset > 0 {
            frameAccumulator.removeFirst(offset)
        }
        return lastTelemetry
    }

    private func processSingleFrame(_ frame: [Int16]) {
        // Compute linear RMS and Zero-Crossing Rate (ZCR)
        var sumSq: Float = 0
        var zeroCrossings = 0
        var prevSample: Int16 = frame[0]
        let invScale: Float = 1.0 / 32768.0
        for i in 0..<frame.count {
            let cur = frame[i]
            let f = Float(cur) * invScale
            sumSq += f * f
            if i > 0 && ((cur >= 0 && prevSample < 0) || (cur < 0 && prevSample >= 0)) {
                zeroCrossings += 1
            }
            prevSample = cur
        }
        let rms = sqrt(sumSq / Float(frame.count))
        let zcr = Float(zeroCrossings) / Float(frame.count)
        let normalizedRMS = min(1.0, max(0.0, Double(rms * 8.5)))

        let speechProb: Float
        let frameIsSpeech: Bool

        if let ext = externalVAD {
            let p = frame.withUnsafeBufferPointer { ptr in
                ext.process(pcm16Frame: ptr, sampleRate: Self.sampleRate)
            }
            speechProb = max(0, min(1, p))
            frameIsSpeech = speechProb >= 0.48
        } else {
            // Adaptive threshold: tracks quiet room floor down quickly, drifts up very slowly
            let dynThreshold = max(0.011, min(0.065, noiseFloorLinear * 2.45 + 0.0075))
            let zcrVoiceLike = (zcr >= 0.008 && zcr <= 0.48)
            let energyRatio = rms / max(0.001, dynThreshold)
            let rawActive = (rms >= dynThreshold) && (zcrVoiceLike || rms >= dynThreshold * 1.9)
            speechProb = max(0.0, min(1.0, (energyRatio - 0.55) * 0.85))
            frameIsSpeech = rawActive

            if rawActive {
                noiseFloorLinear = min(0.025, noiseFloorLinear * 0.996 + rms * 0.004)
            } else {
                noiseFloorLinear = max(0.0025, noiseFloorLinear * 0.92 + rms * 0.08)
            }
        }

        if frameIsSpeech {
            consecutiveSpeechFrames += 1
            hangoverFramesRemaining = 5 // 100ms hangover bridges plosives & short dips
        } else {
            consecutiveSpeechFrames = 0
            if hangoverFramesRemaining > 0 {
                hangoverFramesRemaining -= 1
            }
        }

        let effectiveSpeech = frameIsSpeech || hangoverFramesRemaining > 0
        lastTelemetry = VADFrameTelemetry(
            isSpeech: effectiveSpeech,
            speechProbability: speechProb,
            normalizedRMS: normalizedRMS,
            noiseFloorRMS: Double(noiseFloorLinear * 8.5)
        )

        if !hasDetectedSpeech {
            // Keep only 180ms O(1) pre-roll ring while waiting for speech onset (eliminates leading silence)
            let overflow = preRollRing.append(frame)
            droppedLeadingSamples += overflow
            // Confirm speech onset after 2 consecutive speech frames (40ms) or strong single frame
            if consecutiveSpeechFrames >= 2 || (frameIsSpeech && speechProb >= 0.85) {
                hasDetectedSpeech = true
                let preRoll = preRollRing.snapshot()
                preRollRing.clearKeepingCapacity()
                let activeOverflow = recordedRing.append(preRoll)
                droppedLeadingSamples += activeOverflow
                totalRecordedSamples += preRoll.count
                lastSpeechEndTotalSample = totalRecordedSamples
            }
        } else {
            let overflow = recordedRing.append(frame)
            droppedLeadingSamples += overflow
            totalRecordedSamples += frame.count
            if effectiveSpeech {
                lastSpeechEndTotalSample = totalRecordedSamples
            }
        }
    }

    /// Exports trailing-trimmed 16kHz mono WAV + raw PCM16 with 180ms pre/post padding.
    func exportTrimmedAudio() -> ExportedSpeechAudio? {
        let samplesToExport: [Int16]
        let trimmedTrailingSamples: Int

        if hasDetectedSpeech && recordedRing.count > 0 {
            let snapshot = recordedRing.snapshot()
            let droppedFromActive = max(0, totalRecordedSamples - snapshot.count)
            let lastSpeechRelIdx = max(0, lastSpeechEndTotalSample - droppedFromActive)
            let endIdx = min(snapshot.count, max(Self.frameSamples, lastSpeechRelIdx + Self.paddingSamples))
            trimmedTrailingSamples = max(0, snapshot.count - endIdx)
            samplesToExport = endIdx == snapshot.count ? snapshot : Array(snapshot[0..<endIdx])
        } else if preRollRing.count > 0 {
            // Very short whisper that didn't trigger 2-frame onset; still export pre-roll so caller decides
            trimmedTrailingSamples = 0
            samplesToExport = preRollRing.snapshot()
        } else {
            return nil
        }

        guard !samplesToExport.isEmpty else { return nil }
        let durationSec = Double(samplesToExport.count) / Double(Self.sampleRate)
        let pcm16Data = Self.packPCM16Data(samplesToExport)
        let wavData = Self.encodeWAV(pcm16Data: pcm16Data, sampleRate: UInt32(Self.sampleRate))
        let leadingMs = Int((Double(droppedLeadingSamples) / Double(Self.sampleRate) * 1000.0).rounded())
        let trailingMs = Int((Double(trimmedTrailingSamples) / Double(Self.sampleRate) * 1000.0).rounded())

        return ExportedSpeechAudio(
            wavData: wavData,
            pcm16Data: pcm16Data,
            durationSec: durationSec,
            trimmedLeadingMs: leadingMs,
            trimmedTrailingMs: trailingMs,
            hasSpeech: hasDetectedSpeech
        )
    }

    /// Returns up to the most recent `maxSeconds` of 16kHz mono PCM16 (for `/api/voice/turn-detect`).
    func exportRecentPCM16(maxSeconds: Double = 4.0) -> Data? {
        let maxCount = max(Self.frameSamples, Int(maxSeconds * Double(Self.sampleRate)))
        let slice = hasDetectedSpeech
            ? recordedRing.snapshotSuffix(maxCount: maxCount)
            : preRollRing.snapshotSuffix(maxCount: maxCount)
        guard !slice.isEmpty else { return nil }
        return Self.packPCM16Data(slice)
    }

    static func packPCM16Data(_ pcm16: [Int16]) -> Data {
        var data = Data(capacity: pcm16.count * MemoryLayout<Int16>.size)
        pcm16.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                let raw = UnsafeBufferPointer(
                    start: UnsafeRawPointer(base).assumingMemoryBound(to: UInt8.self),
                    count: pcm16.count * MemoryLayout<Int16>.size
                )
                data.append(raw)
            }
        }
        return data
    }

    static func encodeWAV(pcm16Data: Data, sampleRate: UInt32) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm16Data.count)
        let riffSize = UInt32(36) + dataSize

        var data = Data(capacity: 44 + pcm16Data.count)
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
        data.append(pcm16Data)
        return data
    }
}

// MARK: - VoiceTapBridge

private struct UncheckedPCMBuffer: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
}

private struct UncheckedSpeechRequest: @unchecked Sendable {
    let request: SFSpeechAudioBufferRecognitionRequest
}

private final class VoiceTapBridge: @unchecked Sendable {
    // Dedicated serial queue owns all mutable audio state: zero NSLock contention on the realtime tap thread.
    private let processingQueue = DispatchQueue(label: "com.agypet.voice.tap.processing", qos: .userInitiated)
    private static let levelThrottleIntervalNs: UInt64 = 40_000_000 // 0.04s

    private var currentRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recentBuffers = RecentBufferRing(capacity: 200) // ~4.5s at 1024 frames / 44.1-48kHz
    private let converter = PCM16kAntiAliasedConverter()
    private let vadTrimmer = FrameVADTrimmer()
    private var lastLevelEmitUptimeNs: UInt64 = 0
    private var onThrottledTelemetry: (@Sendable (VADFrameTelemetry) -> Void)?

    func setExternalVAD(_ vad: ExternalVADProcessor?) {
        processingQueue.async {
            self.vadTrimmer.externalVAD = vad
        }
    }

    func reset(
        request: SFSpeechAudioBufferRecognitionRequest?,
        onTelemetry: (@Sendable (VADFrameTelemetry) -> Void)?
    ) {
        let boxedRequest = request.map(UncheckedSpeechRequest.init)
        processingQueue.async {
            self.currentRequest = boxedRequest?.request
            self.onThrottledTelemetry = onTelemetry
            self.recentBuffers.removeAll()
            self.converter.reset()
            self.vadTrimmer.reset()
            self.lastLevelEmitUptimeNs = 0
        }
    }

    /// Invoked on the AVAudioEngine tap thread (or shared VoiceSessionEngine tap): performs only
    /// a minimal PCM copy and immediately hands off to `processingQueue` — no locks, no resampling,
    /// no `removeFirst`, and no `@MainActor Task` spawning on the realtime audio thread.
    func enqueueTapBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let copy = Self.cloneBuffer(buffer) else { return }
        let boxed = UncheckedPCMBuffer(buffer: copy)
        processingQueue.async {
            self.processBufferOnQueue(boxed.buffer)
        }
    }

    func finalizeAndExportAudio() async -> ExportedSpeechAudio? {
        await withCheckedContinuation { cont in
            processingQueue.async {
                let req = self.currentRequest
                self.currentRequest = nil
                self.onThrottledTelemetry = nil
                req?.endAudio()
                let exported = self.vadTrimmer.exportTrimmedAudio()
                cont.resume(returning: exported)
            }
        }
    }

    func exportRecentPCM16(maxSeconds: Double = 4.0) -> Data? {
        processingQueue.sync {
            self.vadTrimmer.exportRecentPCM16(maxSeconds: maxSeconds)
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
            self.onThrottledTelemetry = nil
            self.recentBuffers.removeAll()
            self.converter.releaseResources()
            self.vadTrimmer.releaseStorage()
            self.lastLevelEmitUptimeNs = 0
            req?.endAudio()
        }
    }

    private func processBufferOnQueue(_ buffer: AVAudioPCMBuffer) {
        if let req = currentRequest {
            req.append(buffer)
        }
        recentBuffers.append(buffer)
        let pcm16Chunk = converter.convertTo16kMonoPCM16(buffer)
        let telemetry = vadTrimmer.ingest(pcm16Samples: pcm16Chunk)

        // Evaluate 0.04s throttle on the serial audio queue BEFORE spawning any @MainActor Task.
        if let onTelemetry = onThrottledTelemetry {
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if lastLevelEmitUptimeNs == 0 || nowNs &- lastLevelEmitUptimeNs >= Self.levelThrottleIntervalNs {
                lastLevelEmitUptimeNs = nowNs
                onTelemetry(telemetry)
            }
        }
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

// MARK: - Standalone Fallback Audio Capture Controller (used only when VoiceSessionEngine is not attached)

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

// MARK: - VoiceRecognizer

@MainActor
final class VoiceRecognizer {
    private let recognizer: SFSpeechRecognizer?
    private let audioController = VoiceAudioController()
    private let tapBridge = VoiceTapBridge()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    /// Optional shared single-graph `VoiceSessionEngine`. When attached, `VoiceRecognizer`
    /// consumes input buffers from the unified full-duplex audio graph instead of creating
    /// a competing `AVAudioEngine`.
    weak var sharedSessionEngine: VoiceSessionEngine?

    /// Optional external neural VAD slot (e.g., TEN-VAD ONNX) forwarded to `FrameVADTrimmer`.
    var externalVAD: ExternalVADProcessor? {
        didSet {
            tapBridge.setExternalVAD(externalVAD)
        }
    }

    private(set) var isListening = false
    private var isStarting = false
    private var usingSharedEngine = false
    private(set) var latestTranscript = ""
    private(set) var lastRecordedWAV: Data?
    private(set) var lastRecordedPCM16: Data?
    private(set) var lastRecordedDurationSec: Double = 0
    private(set) var lastTrimmedLeadingMs: Int = 0
    private(set) var lastTrimmedTrailingMs: Int = 0
    private(set) var lastHasDetectedSpeech: Bool = false

    var contextualStrings: [String] = AppConfig.defaultSTTHotwords
    var activePackId: String = ""
    private var pendingFinalizeContinuation: CheckedContinuation<String, Never>?
    private var activeSessionID: UInt64 = 0
    private var activeTaskGen: UInt64 = 0
    private var didRetryOnlineInSession = false

    var onPartialTranscript: ((String) -> Void)?
    var onLevelUpdate: ((Double) -> Void)?
    var onVADTelemetry: ((VADFrameTelemetry) -> Void)?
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
    var finalizeTimeoutSec: TimeInterval = 1.2

    /// Brief tail capture after push-to-talk key release so releasing the hotkey right as
    /// the last syllable finishes does not clip the final word.
    static let pushToTalkTailGraceSec: TimeInterval = 0.16

    private var preferOnDevice = true

    /// Exports the latest `maxSeconds` of 16kHz mono PCM16 while listening (for semantic turn-detect).
    func snapshotRecentPCM16(maxSeconds: Double = 3.5) -> Data? {
        return tapBridge.exportRecentPCM16(maxSeconds: maxSeconds)
    }

    /// Starts listening, using the shared `VoiceSessionEngine` full-duplex audio graph when attached.
    func startListening(keepDuplexEngineRunning: Bool = false) async -> Bool {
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
        cleanupEngine(stopSharedCapture: false)
        latestTranscript = ""
        clearRecordedWAV()
        didRetryOnlineInSession = false

        let request = makeRecognitionRequest(recognizer: recognizer, allowOnDevice: preferOnDevice)
        self.recognitionRequest = request
        tapBridge.reset(request: request) { [weak self] telemetry in
            Task { @MainActor [weak self] in
                guard let self = self, self.isListening, self.activeSessionID == sessionID else { return }
                self.onLevelUpdate?(telemetry.normalizedRMS)
                self.onVADTelemetry?(telemetry)
            }
        }

        let bridge = self.tapBridge
        let bufferHandler: @Sendable (AVAudioPCMBuffer) -> Void = { buffer in
            bridge.enqueueTapBuffer(buffer)
        }

        let startResult: Result<Void, Error>
        if let shared = sharedSessionEngine {
            usingSharedEngine = true
            startResult = await shared.startInputCapture(
                keepAliveForDuplex: keepDuplexEngineRunning,
                consumer: bufferHandler
            )
        } else {
            usingSharedEngine = false
            startResult = await audioController.startCapture(onBuffer: bufferHandler)
        }

        guard self.activeSessionID == sessionID else {
            if usingSharedEngine {
                sharedSessionEngine?.detachInputConsumer(stopEngineIfIdle: !keepDuplexEngineRunning)
            } else {
                audioController.stopCapture()
            }
            return false
        }

        if case let .failure(error) = startResult {
            cleanupEngine(stopSharedCapture: !keepDuplexEngineRunning)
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

    func stopAndFinalize(
        tailGraceSec: TimeInterval = 0,
        fastAfterSilence: Bool = false,
        keepDuplexEngineRunning: Bool = false
    ) async -> String {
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

        if usingSharedEngine {
            sharedSessionEngine?.detachInputConsumer(stopEngineIfIdle: !keepDuplexEngineRunning)
        } else {
            await audioController.stopCaptureAsync()
        }
        guard self.activeSessionID == sessionID else {
            return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if let exported = await tapBridge.finalizeAndExportAudio() {
            guard self.activeSessionID == sessionID else {
                return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.lastRecordedWAV = exported.wavData
            self.lastRecordedPCM16 = exported.pcm16Data
            self.lastRecordedDurationSec = exported.durationSec
            self.lastTrimmedLeadingMs = exported.trimmedLeadingMs
            self.lastTrimmedTrailingMs = exported.trimmedTrailingMs
            self.lastHasDetectedSpeech = exported.hasSpeech
        } else {
            guard self.activeSessionID == sessionID else {
                return latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            clearRecordedWAV()
        }

        let configuredWait = min(3.0, max(0.30, finalizeTimeoutSec))
        let baseWait = (fastAfterSilence && !latestTranscript.isEmpty) ? min(0.32, configuredWait) : configuredWait
        let waitSec = didRetryOnlineInSession ? max(baseWait, 1.4) : baseWait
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
            cleanupEngine(stopSharedCapture: !keepDuplexEngineRunning)
        }
        return finalText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func clearRecordedWAV() {
        lastRecordedWAV = nil
        lastRecordedPCM16 = nil
        lastRecordedDurationSec = 0
        lastTrimmedLeadingMs = 0
        lastTrimmedTrailingMs = 0
        lastHasDetectedSpeech = false
    }

    func cancel(keepDuplexEngineRunning: Bool = false) {
        activeSessionID &+= 1
        activeTaskGen &+= 1
        isStarting = false
        isListening = false
        finishFinalizeIfWaiting()
        cleanupEngine(stopSharedCapture: !keepDuplexEngineRunning)
        onLevelUpdate?(0.0)
    }

    private func finishFinalizeIfWaiting() {
        if let cont = pendingFinalizeContinuation {
            pendingFinalizeContinuation = nil
            cont.resume(returning: latestTranscript)
        }
    }

    private func cleanupEngine(stopSharedCapture: Bool) {
        if usingSharedEngine {
            sharedSessionEngine?.detachInputConsumer(stopEngineIfIdle: stopSharedCapture)
        } else {
            audioController.stopCapture()
        }
        tapBridge.clear()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }
}
