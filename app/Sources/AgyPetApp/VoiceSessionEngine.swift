import Foundation
import AppKit
import AVFoundation
import CoreAudio

/// Unified single-graph full-duplex audio engine for AGY-Pet Voice v2:
/// - Single `AVAudioEngine` manages both `inputNode` (recording tap + frame-level VAD + barge-in detector)
///   and `AVAudioPlayerNode` (24kHz mono PCM16 true streaming playback).
/// - Topology-adaptive AEC guard: enables Apple `VoiceProcessingIO` ONLY when built-in speaker + built-in mic
///   are both active (with `@available(macOS 14.0, *)` moderate ducking). Automatically disables VPIO on
///   Bluetooth headsets (AirPods A2DP preservation), wired headphones, or heterogeneous external devices.
/// - Sub-50ms full-duplex barge-in: sustained human speech >240ms during playback immediately stops `playerNode`,
///   computes accurate `playedMs`, and triggers `onBargeIn(playedMs, gen)`.
/// - Mic Guard: auto-suspends on screen lock or active meeting apps (Zoom / Feishu / TencentMeeting),
///   downgrades to low-power watch (with VPIO disabled) after 15s silence, and auto-hibernates after 90s silence.
final class VoiceSessionEngine: @unchecked Sendable {

    // MARK: - Public Types

    enum AudioTopology: String, Equatable, Sendable {
        case builtInSpeakerAndMic = "builtin_speaker_mic"
        case bluetoothHeadset = "bluetooth_headset"
        case wiredHeadphones = "wired_headphones"
        case heterogeneous = "heterogeneous"

        var displayLabel: String {
            switch self {
            case .builtInSpeakerAndMic: return "内置扬声器 + 麦克风（硬件 AEC 开启）"
            case .bluetoothHeadset: return "蓝牙耳机（A2DP 保真 · VPIO 关闭）"
            case .wiredHeadphones: return "有线/外接耳机（VPIO 关闭）"
            case .heterogeneous: return "异构输入输出设备（VPIO 关闭）"
            }
        }
    }

    enum MicGuardState: String, Equatable, Sendable {
        case active = "active"
        case lowPowerWatch = "low_power_watch"
        case hibernated = "hibernated"
        case suspendedForMeeting = "suspended_meeting"
        case suspendedForLock = "suspended_lock"
    }

    enum BargeInValidationOutcome: Equatable, Sendable {
        case allowed
        case rejectedMismatch
        case rejectedInsufficientSpeech
    }

    struct BargeInTuning: Sendable, Equatable {
        /// Minimum sustained speech duration to trigger barge-in when no speaker-lock probe is active.
        var sustainedSpeechMs: Int = 240
        /// Minimum sustained speech duration to trigger barge-in when CAM++ speaker-lock validation is active.
        /// Aligned above speaker_gate's 0.35s minimum voiced-speech threshold so the FIRST probe carries
        /// enough voiced speech to pass in one shot instead of hitting `insufficient_speech` + cooldown.
        var sustainedSpeechWithSpeakerLockMs: Int = 360
        /// Minimum sustained speech duration to trigger supplemental-speech interruption during `.thinking`.
        var thinkingSupplementSpeechMs: Int = 380
        /// Brief dip tolerance inside a sustained utterance (e.g. syllable / plosive stop: 6 frames = 120ms).
        var maxGapFrames: Int = 6
        /// Normalized RMS threshold when wearing headphones (low threshold for natural interruption).
        var headphoneRMSThreshold: Double = 0.048
        /// Base normalized RMS threshold on built-in speaker+mic when hardware VPIO AEC is active.
        var speakerAECRMSThreshold: Double = 0.115
        /// Gentle playback-level margin when hardware VPIO AEC is active.
        var speakerAECPlaybackRatio: Double = 0.16
        /// Upper cap for AEC-enabled speaker base threshold so normal speech (~0.17..0.38 normRMS) breaks through.
        var speakerAECMaxBaseThreshold: Double = 0.165
        /// Base normalized RMS threshold on speakers when hardware AEC is disabled.
        var speakerNoAECRMSThreshold: Double = 0.115
        /// Conservative ratio over current playback amplitude when hardware AEC is disabled (echo protection).
        var speakerNoAECPlaybackRatio: Double = 0.55

        var requiredSpeechFrames: Int {
            max(1, sustainedSpeechMs / 20)
        }

        var requiredSpeechFramesWithSpeakerLock: Int {
            max(requiredSpeechFrames, sustainedSpeechWithSpeakerLockMs / 20)
        }

        var requiredThinkingSupplementFrames: Int {
            max(1, thinkingSupplementSpeechMs / 20)
        }

        func baseThreshold(topology: AudioTopology, aecEnabled: Bool, outputRMS: Double) -> Double {
            let clampedOutput = max(0.0, min(1.0, outputRMS))
            switch topology {
            case .bluetoothHeadset, .wiredHeadphones:
                return headphoneRMSThreshold
            case .builtInSpeakerAndMic, .heterogeneous:
                if aecEnabled {
                    let aecScaled = max(speakerAECRMSThreshold, clampedOutput * speakerAECPlaybackRatio)
                    return min(speakerAECMaxBaseThreshold, aecScaled)
                } else {
                    return max(speakerNoAECRMSThreshold, clampedOutput * speakerNoAECPlaybackRatio)
                }
            }
        }

        func effectiveThreshold(
            topology: AudioTopology,
            aecEnabled: Bool,
            outputRMS: Double,
            noiseFloorLinear: Float
        ) -> Double {
            let base = baseThreshold(topology: topology, aecEnabled: aecEnabled, outputRMS: outputRMS)
            let adaptiveFloorNorm = Double(max(0.0, noiseFloorLinear) * 8.5)
            return max(base, adaptiveFloorNorm * 2.1 + 0.025)
        }
    }

    struct BargeInFrameDecision: Sendable, Equatable {
        let normRMS: Double
        let baseThreshold: Double
        let effectiveThreshold: Double
        let isVoiceFrame: Bool
        let speechFrames: Int
        let gapFrames: Int
        let triggered: Bool
        let noiseFloorLinear: Float
    }

    /// Pure, lock-free frame-level barge-in VAD state machine.
    /// Noise floor adaptation is strictly frozen while playback is active so residual echo
    /// or sub-threshold speech can never ratchet `effectiveThreshold` upward.
    struct BargeInFrameEvaluator: Sendable {
        static let initialNoiseFloorLinear: Float = 0.0035
        static let minNoiseFloorLinear: Float = 0.002
        static let maxNoiseFloorLinear: Float = 0.015

        var noiseFloorLinear: Float = BargeInFrameEvaluator.initialNoiseFloorLinear
        private(set) var speechFrames: Int = 0
        private(set) var gapFrames: Int = 0

        mutating func resetCounters() {
            speechFrames = 0
            gapFrames = 0
        }

        /// Adapts ambient room noise floor ONLY when playback is inactive and frame energy is
        /// below active speech levels (`1e-5 < linearRMS < 0.015`).
        mutating func updateAmbientNoiseFloor(linearRMS: Float, playbackActive: Bool) {
            guard !playbackActive else { return }
            guard linearRMS > 1e-5, linearRMS < Self.maxNoiseFloorLinear else { return }
            noiseFloorLinear = max(
                Self.minNoiseFloorLinear,
                min(Self.maxNoiseFloorLinear, noiseFloorLinear * 0.94 + linearRMS * 0.06)
            )
        }

        mutating func evaluateBargeInFrame(
            linearRMS: Float,
            zcr: Float,
            extSpeechProb: Float?,
            topology: AudioTopology,
            aecEnabled: Bool,
            outputRMS: Double,
            tuning: BargeInTuning,
            requiredFramesOverride: Int? = nil
        ) -> BargeInFrameDecision {
            let normRMS = min(1.0, Double(max(0, linearRMS) * 8.5))
            let zcrSpeechBand = (zcr >= 0.01 && zcr <= 0.45)
            let baseThreshold = tuning.baseThreshold(
                topology: topology,
                aecEnabled: aecEnabled,
                outputRMS: outputRMS
            )
            let effectiveThresh = tuning.effectiveThreshold(
                topology: topology,
                aecEnabled: aecEnabled,
                outputRMS: outputRMS,
                noiseFloorLinear: noiseFloorLinear
            )

            let isVoiceFrame: Bool
            if let prob = extSpeechProb {
                isVoiceFrame = (prob >= 0.55) && (normRMS >= baseThreshold * 0.85)
            } else {
                isVoiceFrame = (normRMS >= effectiveThresh) && zcrSpeechBand
            }

            if isVoiceFrame {
                speechFrames += 1
                gapFrames = 0
            } else {
                // Intentionally DO NOT update `noiseFloorLinear` here: playback is active.
                if speechFrames > 0 {
                    gapFrames += 1
                    if gapFrames > tuning.maxGapFrames {
                        speechFrames = 0
                        gapFrames = 0
                    }
                }
            }

            let reqFrames = max(1, requiredFramesOverride ?? tuning.requiredSpeechFrames)
            let triggered = speechFrames >= reqFrames
            return BargeInFrameDecision(
                normRMS: normRMS,
                baseThreshold: baseThreshold,
                effectiveThreshold: effectiveThresh,
                isVoiceFrame: isVoiceFrame,
                speechFrames: speechFrames,
                gapFrames: gapFrames,
                triggered: triggered,
                noiseFloorLinear: noiseFloorLinear
            )
        }
    }

    enum BargeInDiagEvent: String, Sendable {
        case vadTick = "vad_tick"
        case bargeInTrigger = "barge_in_trigger"
        case bargeInRejected = "barge_in_rejected"
        case topologyChange = "topology_change"
        case staleDrop = "stale_drop"
    }

    struct BargeInDiagRecord: Sendable {
        let timestampEpochSec: TimeInterval
        let event: BargeInDiagEvent
        let topology: AudioTopology
        let aecEnabled: Bool
        let normRMS: Double
        let outputRMS: Double
        let effectiveThresh: Double
        let noiseFloor: Float
        let speechFrames: Int
        let gen: UInt64
        let playedMs: Int
        let detail: StaticString?
    }

    /// Bounded, rotating, non-blocking diagnostic logger dispatched strictly OFF the CoreAudio
    /// realtime tap thread onto a dedicated `.utility` serial queue.
    final class BargeInDiagnosticLogger: @unchecked Sendable {
        static let defaultMaxBytes: Int = 512 * 1024 // 512 KB (+ 1 rotated backup = <= 1 MB)

        static var defaultLogURL: URL {
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/AgyPet/logs/voice-bargein.log", isDirectory: false)
        }

        private let ioQueue = DispatchQueue(label: "com.agypet.voice.bargein.diaglog", qos: .utility)
        private let logURL: URL?
        private let maxBytes: Int
        private var directoryReady: Bool = false
        private var currentBytes: Int = 0
        private var sizeInitialized: Bool = false
        private var isoFormatter: ISO8601DateFormatter?

        /// Effective disk log destination (`nil` when running under XCTest without an explicit `logURL`).
        var effectiveLogURL: URL? { logURL }

        init(logURL: URL? = nil, maxBytes: Int = BargeInDiagnosticLogger.defaultMaxBytes) {
            if let explicitURL = logURL {
                self.logURL = explicitURL
            } else if VoiceDiagnostics.isRunningUnderXCTest {
                self.logURL = nil
            } else {
                self.logURL = Self.defaultLogURL
            }
            self.maxBytes = max(4096, maxBytes)
        }

        /// Safe to call from CoreAudio realtime tap thread: performs zero I/O, zero locks,
        /// and zero string formatting on the caller thread.
        func log(_ record: BargeInDiagRecord) {
            guard logURL != nil else { return }
            ioQueue.async { [weak self] in
                self?.writeRecordOnIOQueue(record)
            }
        }

        /// Flushes queued writes (primarily for unit tests).
        func flushForTesting() {
            ioQueue.sync {}
        }

        private func writeRecordOnIOQueue(_ record: BargeInDiagRecord) {
            guard let logURL = logURL else { return }
            let fm = FileManager.default
            if !directoryReady {
                let dirURL = logURL.deletingLastPathComponent()
                do {
                    try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
                    directoryReady = true
                } catch {
                    return
                }
            }

            if !sizeInitialized {
                if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
                   let num = attrs[.size] as? NSNumber {
                    currentBytes = num.intValue
                } else {
                    currentBytes = 0
                }
                sizeInitialized = true
            }

            let line = formatLineOnIOQueue(record)
            guard let data = line.data(using: .utf8), !data.isEmpty else { return }

            if currentBytes + data.count > maxBytes {
                rotateOnIOQueue(fm: fm, logURL: logURL)
            }

            if !fm.fileExists(atPath: logURL.path) {
                fm.createFile(atPath: logURL.path, contents: data, attributes: nil)
                currentBytes = data.count
                return
            }

            do {
                let handle = try FileHandle(forWritingTo: logURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                currentBytes += data.count
            } catch {
                // Best-effort diagnostics only; never throw or impact audio pipeline
            }
        }

        private func rotateOnIOQueue(fm: FileManager, logURL: URL) {
            let backupURL = URL(fileURLWithPath: logURL.path + ".1")
            if fm.fileExists(atPath: backupURL.path) {
                try? fm.removeItem(at: backupURL)
            }
            if fm.fileExists(atPath: logURL.path) {
                try? fm.moveItem(at: logURL, to: backupURL)
            }
            currentBytes = 0
        }

        private func formatLineOnIOQueue(_ r: BargeInDiagRecord) -> String {
            let formatter: ISO8601DateFormatter
            if let existing = isoFormatter {
                formatter = existing
            } else {
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                isoFormatter = f
                formatter = f
            }
            let ts = formatter.string(from: Date(timeIntervalSince1970: r.timestampEpochSec))
            let base = String(
                format: "%@ event=%@ topology=%@ aec=%@ normRMS=%.4f outputRMS=%.4f effectiveThresh=%.4f noiseFloor=%.4f speechFrames=%d gen=%llu playedMs=%d",
                ts,
                r.event.rawValue,
                r.topology.rawValue,
                r.aecEnabled ? "true" : "false",
                r.normRMS,
                r.outputRMS,
                r.effectiveThresh,
                r.noiseFloor,
                r.speechFrames,
                r.gen,
                r.playedMs
            )
            if let detail = r.detail {
                return "\(base) detail=\(detail)\n"
            }
            return "\(base)\n"
        }
    }

    // MARK: - Callbacks (all invoked on MainActor except raw input consumer)

    var onTopologyChanged: (@MainActor @Sendable (AudioTopology, Bool) -> Void)?
    var onBargeIn: (@MainActor @Sendable (_ playedMs: Int, _ turnGen: UInt64) -> Void)?
    /// Fired when the locked speaker (or verified human speech when unlocked) begins adding
    /// supplemental speech during `.thinking` (before TTS playback starts). Passes up to 2.2s of
    /// pre-rolled 16kHz mono PCM16 so zero opening syllables are dropped during the transition.
    var onThinkingSupplementDetected: (@MainActor @Sendable (_ seedPCM16: Data?) -> Void)?
    var onStreamPlaybackStateChanged: (@MainActor @Sendable (_ playing: Bool, _ gen: UInt64) -> Void)?
    var onStreamPlaybackFinished: (@MainActor @Sendable (_ gen: UInt64, _ playedMs: Int) -> Void)?
    var onPlaybackProgress: (@MainActor @Sendable (_ playedMs: Int, _ gen: UInt64) -> Void)?
    var onAmplitudeUpdate: (@MainActor @Sendable (Double) -> Void)?
    var onMicGuardStateChanged: (@MainActor @Sendable (MicGuardState, String) -> Void)?
    var onWatchSpeechDetected: (@MainActor @Sendable () -> Void)?

    /// Optional external check for meeting state (wired to `SystemMonitor.metrics.inMeeting`).
    var externalMeetingCheck: (@Sendable () -> Bool)?

    /// Optional external neural VAD slot (e.g. TEN-VAD ONNX) used for barge-in & low-power watch.
    var externalVAD: ExternalVADProcessor? {
        get { stateLock.withLock { _externalVAD } }
        set { stateLock.withLock { _externalVAD = newValue } }
    }

    /// Optional async barge-in validation hook (neural VAD + first-speaker lock).
    /// When set, sustained speech during TTS playback is validated with a tight race timeout
    /// before halting `playerNode` and emitting `onBargeIn`.
    var bargeInValidator: (@Sendable (_ pcm16Data: Data) async -> Bool)? {
        get { stateLock.withLock { _bargeInValidator } }
        set { stateLock.withLock { _bargeInValidator = newValue } }
    }

    /// Rich async validation hook distinguishing `speaker_mismatch` (long cooldown) from
    /// `insufficient_speech` (short 120ms retry) for both playback barge-in and `.thinking` watch.
    var detailedBargeInValidator: (@Sendable (_ pcm16Data: Data) async -> BargeInValidationOutcome)? {
        get { stateLock.withLock { _detailedBargeInValidator } }
        set { stateLock.withLock { _detailedBargeInValidator = newValue } }
    }

    /// Indicates whether CAM++ speaker-lock enforcement is currently active, so barge-in aligns
    /// its initial trigger window (360ms) with CAM++'s 0.35s minimum voiced-speech duration.
    var isSpeakerLockValidationActive: Bool {
        get { stateLock.withLock { _isSpeakerLockValidationActive } }
        set { stateLock.withLock { _isSpeakerLockValidationActive = newValue } }
    }

    // MARK: - Internal Audio Graph State

    /// Silence duration before downgrading continuous chat to low-power non-VPIO watch.
    /// 45s preserves hot-mic responsiveness across natural multi-turn thinking pauses
    /// while still dropping VPIO CPU burn when the user leaves chat idle.
    static let lowPowerWatchSilenceSec: TimeInterval = 45.0
    /// Silence duration before auto-hibernating the microphone completely.
    static let hibernateSilenceSec: TimeInterval = 90.0

    /// Pure VPIO decision rule: enable Apple VoiceProcessingIO ONLY on co-located built-in
    /// speaker+mic when actively capturing or playing audio; disable during silent `lowPowerWatch`
    /// to stop idle `BNNSGraphContextExecute_v2` neural AEC CPU burn.
    static func shouldEnableVPIO(
        topology: AudioTopology,
        micGuardState: MicGuardState,
        isPlaybackActive: Bool,
        isInputCaptureNeeded: Bool = true
    ) -> Bool {
        guard isInputCaptureNeeded else { return false }
        guard topology == .builtInSpeakerAndMic else { return false }
        if micGuardState == .lowPowerWatch && !isPlaybackActive {
            return false
        }
        return true
    }

    enum WorkspaceAppEvent: Sendable {
        case didActivate
        case didLaunch
        case didTerminate
        case didHide
        case didUnhide
    }

    /// Conservative default normalized output amplitude used when external `AudioManager`
    /// playback is active without live metering (e.g., Native Metal video mode).
    static let defaultExternalOutputRMS: Double = 0.75
    /// Required consecutive 20ms speech frames (200ms) to wake from `lowPowerWatch`.
    static let lowPowerWatchRequiredSpeechFrames: Int = 10

    /// Tracks playback output RMS per scheduled `AVAudioPlayerNode` buffer (FIFO aligned with
    /// `.dataPlayedBack` completion callbacks) instead of updating at enqueue time.
    /// Prevents echo-protection threshold collapse when fast local MLX TTS finishes enqueuing
    /// trailing silence chunks seconds before `playerNode` finishes rendering loud speech.
    struct ScheduledOutputRMSTracker: Sendable {
        struct Entry: Sendable {
            let rms: Double
            let frames: Int64
        }

        private(set) var queue: [Entry] = []
        private var lastCompletedRMS: Double = 0.0
        private var lastCompletedUptime: TimeInterval = 0.0
        static let completedTailHoldSec: TimeInterval = 0.25

        mutating func reset() {
            queue.removeAll(keepingCapacity: true)
            lastCompletedRMS = 0.0
            lastCompletedUptime = 0.0
        }

        mutating func enqueue(rms: Double, frames: Int64) {
            let clamped = max(0.0, min(1.0, rms))
            queue.append(Entry(rms: clamped, frames: max(1, frames)))
        }

        mutating func dequeueCompleted(nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            guard !queue.isEmpty else { return }
            let finished = queue.removeFirst()
            lastCompletedRMS = max(finished.rms, decayedCompletedRMS(at: nowUptime))
            lastCompletedUptime = nowUptime
        }

        private func decayedCompletedRMS(at nowUptime: TimeInterval) -> Double {
            guard lastCompletedRMS > 0.0, lastCompletedUptime > 0.0 else { return 0.0 }
            let elapsed = max(0.0, nowUptime - lastCompletedUptime)
            guard elapsed < Self.completedTailHoldSec else { return 0.0 }
            let factor = 1.0 - (elapsed / Self.completedTailHoldSec)
            return lastCompletedRMS * factor
        }

        func currentRMS(
            sampleRate: Double = 24000.0,
            nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
        ) -> Double {
            let tailRMS = decayedCompletedRMS(at: nowUptime)
            guard !queue.isEmpty else {
                return tailRMS
            }
            let safeRate = max(8000.0, sampleRate)
            let windowFrames = max(Int64(1), Int64((safeRate * 0.25).rounded()))
            var coveredFrames: Int64 = 0
            var activePeak: Double = queue[0].rms
            for entry in queue {
                if entry.rms > activePeak {
                    activePeak = entry.rms
                }
                coveredFrames += entry.frames
                if coveredFrames >= windowFrames {
                    break
                }
            }
            return max(activePeak, tailRMS)
        }
    }

    /// Determines how much recent mic audio may be re-injected as seed PCM into `VoiceRecognizer`
    /// after barge-in. Under non-AEC topologies or external `AudioManager` playback (outside VPIO),
    /// returning `0` prevents re-feeding speaker echo back into SFSpeechRecognizer in a self-loop.
    static func bargeInSeedMaxSeconds(
        topology: AudioTopology,
        aecEnabled: Bool,
        wasExternalPlayback: Bool
    ) -> TimeInterval {
        guard aecEnabled, !wasExternalPlayback else {
            return 0.0
        }
        switch topology {
        case .builtInSpeakerAndMic:
            return 0.45
        case .bluetoothHeadset, .wiredHeadphones, .heterogeneous:
            return 0.0
        }
    }

    private struct BargeInValidationToken: Equatable {
        let streamNonce: UInt64
        let externalNonce: UInt64
        let forExternalOnly: Bool
    }

    private let audioQueue = DispatchQueue(label: "com.agypet.voice.session.engine", qos: .userInteractive)
    private let stateLock = NSLock()
    private let disableHardwareAudioGraph: Bool

    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var isPlayerAttached = false
    private var isTapInstalled = false
    private var hasTouchedInputNode = false
    private var isDuplexSessionPinned = false
    private var isScreenLocked = false

    /// Test-only visibility into whether the current `AVAudioEngine` instance ever touched `inputNode`.
    /// Must remain `false` for pure speaker playback and after idle teardown so macOS CoreAudio never
    /// creates or retains a bidirectional `CADefaultDeviceAggregate` that forces Bluetooth headsets into 16kHz HFP/SCO.
    var hasTouchedInputNodeForTesting: Bool {
        audioQueue.sync { hasTouchedInputNode }
    }

    /// Test-only visibility into whether the idle Mic Guard watchdog timer is currently armed.
    var isGuardTimerRunningForTesting: Bool {
        stateLock.withLock { guardTimer != nil }
    }

    private var currentTopology: AudioTopology = .builtInSpeakerAndMic
    private var aecEnabled: Bool = false
    private var micGuardState: MicGuardState = .active
    private var isMutedValue: Bool = false

    // Input consumer & DSP (accessed on audio tap thread under stateLock or tap serial execution)
    private var inputConsumer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var _externalVAD: ExternalVADProcessor?
    private let bargeInConverter = PCM16kAntiAliasedConverter()
    private let bargeInTuning = BargeInTuning()
    private var bargeInEvaluator = BargeInFrameEvaluator()
    private var bargeInFrameAccum: [Int16] = []
    private var bargeInTriggeredForCurrentGen: Bool = false
    private var lowPowerWatchSpeechFrames: Int = 0
    private var lowPowerWatchCalibFrames: Int = 0
    private var lowPowerWatchNoiseFloor: Float = 0.0012
    private var lastLowPowerWatchLogUptime: TimeInterval = 0
    private var needsBargeInDSPReset: Bool = false
    private var isExternalPlaybackActiveFlag: Bool = false
    private var externalOutputRMS: Double = 0.0
    private var hasExternalOutputRMS: Bool = false
    private var externalPlaybackSessionNonce: UInt64 = 0
    private var lastBargeInDiagLogUptime: TimeInterval = 0
    private var lastPCMStaleLogUptime: TimeInterval = 0
    private var lastPCMStaleLogGen: UInt64 = 0
    private let diagLogger: BargeInDiagnosticLogger

    // Streaming PCM playback state (guarded by stateLock / audioQueue)
    private var playbackFormat: AVAudioFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 24000.0,
        channels: 1,
        interleaved: false
    )!
    private var activePlaybackGen: UInt64 = 0
    private var abortedPlaybackGen: UInt64 = 0
    private var playbackSessionNonce: UInt64 = 0
    private var isStreamPlayingFlag: Bool = false
    private var isStreamDraining: Bool = false
    private var isStreamPrebufferingFlag: Bool = false
    private var prebufferTargetSamples: Int64 = 0
    private var hasStartedStreamPlayerFlag: Bool = false
    private var prebufferSafetyWorkItem: DispatchWorkItem?
    private var _prebufferSafetyTimeoutOverrideForTesting: TimeInterval?
    private var pendingTestBuffers: [(nonce: UInt64, activeGen: UInt64, frameCount: Int)] = []
    private var scheduledBuffersCount: Int = 0
    private var completedSamplesInTurn: Int64 = 0
    private var totalScheduledSamplesInTurn: Int64 = 0
    private var cachedRenderedSamplesAnchor: Int64 = 0
    private var cachedRenderedAnchorUptime: TimeInterval = 0
    private var currentOutputRMS: Double = 0.0
    private var outputRMSTracker = ScheduledOutputRMSTracker()
    private var streamPlaybackStartedAtUptime: TimeInterval = 0
    private var lastProgressEmitUptime: TimeInterval = 0
    private var lastAmplitudeEmitUptime: TimeInterval = 0
    private var currentStreamSampleRate: Double = 24000.0
    private var currentStreamChannels: Int = 1
    private var streamTailCarryByte: UInt8?

    // Observers & Watchdogs
    private var configChangeObserver: NSObjectProtocol?
    private var screenLockObserver: NSObjectProtocol?
    private var screenUnlockObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var configRebuildWorkItem: DispatchWorkItem?
    private var guardTimer: DispatchSourceTimer?
    private var lastUserSpeechUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var lastPlaybackEndUptime: TimeInterval = 0
    private var lastSelfVPIOToggleUptime: TimeInterval = 0
    private var isTurnProcessingFlag: Bool = false
    private var isShutDown: Bool = false

    // Event-driven NSWorkspace meeting-app cache (seeded once at init; zero 3s polling XPC)
    private var hasSeededMeetingAppCache: Bool = false
    private var frontmostMeetingApp: (pid: pid_t, name: String)?
    private var visibleDedicatedMeetingApps: [pid_t: String] = [:]
    private var cachedActiveMeetingApp: String?

    // Deterministic VPIO transition testing hook (only active in tests when set)
    private var _vpioTransitionHookForTesting: (@Sendable (Bool) -> Void)?
    private var lastTestingVPIOState: Bool?

    var vpioTransitionHookForTesting: (@Sendable (Bool) -> Void)? {
        get { stateLock.withLock { _vpioTransitionHookForTesting } }
        set {
            stateLock.withLock {
                _vpioTransitionHookForTesting = newValue
                lastTestingVPIOState = nil
            }
        }
    }

    /// Cached active meeting app name maintained by `NSWorkspace.shared.notificationCenter`.
    var cachedActiveMeetingAppName: String? {
        stateLock.withLock { cachedActiveMeetingApp }
    }

    // Speaker-gate barge-in, thinking-watch & low-power-watch recent 16kHz PCM16 ring buffer
    // (2.5s = 40,000 Int16 samples = ~80 KB allocated lazily and freed on engine stop).
    private static let bargeInRingCapacity: Int = 40_000
    private let bargeInRingLock = NSLock()
    private var bargeInRingStorage: [Int16] = []
    private var bargeInRingWriteIndex: Int = 0
    private var bargeInRingCount: Int = 0
    private var pendingSeedPCM16: Data?
    private var _bargeInValidator: (@Sendable (_ pcm16Data: Data) async -> Bool)?
    private var _detailedBargeInValidator: (@Sendable (_ pcm16Data: Data) async -> BargeInValidationOutcome)?
    private var _isSpeakerLockValidationActive: Bool = false
    private var isBargeInValidationInFlight: Bool = false
    private var bargeInRejectCooldownUntilUptime: TimeInterval = 0

    // `.thinking` supplemental-speech watch state (zero extra threads or engines)
    private var thinkingWatchNonce: UInt64 = 0
    private var thinkingWatchTriggeredForCurrentTurn: Bool = false
    private var isThinkingValidationInFlight: Bool = false
    private var thinkingRejectCooldownUntilUptime: TimeInterval = 0
    private var thinkingWatchSpeechFrames: Int = 0
    private var thinkingWatchGapFrames: Int = 0

    // Dedicated video-conference app bundle IDs for Mic Guard auto-suspend.
    // General IM apps (Feishu/Lark/DingTalk/WeChat) are intentionally excluded here so checking
    // text messages mid-conversation never kills active voice capture; real IM calls are caught
    // via camera / sustained external-mic activity through `externalMeetingCheck`.
    private static let meetingBundleIDs: Set<String> = [
        "us.zoom.xos",
        "com.tencent.meeting",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.cisco.webexmeetingsapp"
    ]

    // Dedicated meeting-only apps that suspend Mic Guard even when running visible in background
    private static let dedicatedMeetingBundleIDs: Set<String> = [
        "us.zoom.xos",
        "com.tencent.meeting"
    ]

    // MARK: - Computed Properties

    var topology: AudioTopology {
        stateLock.withLock { currentTopology }
    }

    var isAECEnabled: Bool {
        stateLock.withLock { aecEnabled }
    }

    var isPlayingStream: Bool {
        stateLock.withLock { isStreamPlayingFlag }
    }

    var isStreamPrebuffering: Bool {
        stateLock.withLock { isStreamPrebufferingFlag }
    }

    /// True once `playerNode.play()` has actually been started for the active streaming turn
    /// (mirrored deterministically in `disableHardwareAudioGraph` test mode).
    var isStreamPlayerStartedForTesting: Bool {
        stateLock.withLock { hasStartedStreamPlayerFlag }
    }

    var scheduledStreamBuffersCountForTesting: Int {
        stateLock.withLock { scheduledBuffersCount }
    }

    var totalScheduledStreamSamplesForTesting: Int64 {
        stateLock.withLock { totalScheduledSamplesInTurn }
    }

    var prebufferTargetSamplesForTesting: Int64 {
        stateLock.withLock { prebufferTargetSamples }
    }

    var prebufferSafetyTimeoutOverrideForTesting: TimeInterval? {
        get { stateLock.withLock { _prebufferSafetyTimeoutOverrideForTesting } }
        set { stateLock.withLock { _prebufferSafetyTimeoutOverrideForTesting = newValue } }
    }

    static func prebufferSafetyTimeoutSeconds(forPrebufferMs prebufferMs: Int) -> TimeInterval {
        max(0.6, Double(max(0, prebufferMs)) / 1000.0 + 0.4)
    }

    /// Drains pending work on `audioQueue` synchronously (for deterministic unit tests).
    func flushAudioQueueForTesting() {
        audioQueue.sync {}
    }

    /// Simulates `.dataPlayedBack` completion for all queued buffers in `disableHardwareAudioGraph` test mode.
    func completeAllScheduledBuffersForTesting() {
        let items: [(nonce: UInt64, activeGen: UInt64, frameCount: Int)] = audioQueue.sync {
            guard self.disableHardwareAudioGraph else { return [] }
            let queued = self.pendingTestBuffers
            self.pendingTestBuffers.removeAll(keepingCapacity: false)
            return queued
        }
        for item in items {
            handleScheduledBufferCompleted(nonce: item.nonce, activeGen: item.activeGen, frameCount: item.frameCount)
        }
    }

    var isExternalPlaybackActive: Bool {
        stateLock.withLock { isExternalPlaybackActiveFlag }
    }

    var isCapturing: Bool {
        stateLock.withLock { isTapInstalled && (inputConsumer != nil || isDuplexSessionPinned) }
    }

    var currentMicGuardState: MicGuardState {
        stateLock.withLock { micGuardState }
    }

    var isMuted: Bool {
        get { stateLock.withLock { isMutedValue } }
        set {
            let becameMuted = stateLock.withLock { () -> Bool in
                let changed = (!isMutedValue && newValue)
                isMutedValue = newValue
                return changed
            }
            if becameMuted {
                _ = stopStreamPlayback(reason: "muted")
            }
        }
    }

    /// Coordinates legacy `AudioManager` playback so open mic taps do not leak speaker echo
    /// into `inputConsumer` or falsely trigger low-power watch while `AVAudioPlayer` is active,
    /// while keeping controlled full-duplex barge-in armed when `isDuplexSessionPinned` is true.
    func setExternalPlaybackActive(_ active: Bool) {
        let action: (shouldEnsureTap: Bool, shouldReconcileLowPower: Bool) = stateLock.withLock {
            let wasActive = self.isExternalPlaybackActiveFlag
            self.isExternalPlaybackActiveFlag = active
            if active && !wasActive {
                self.externalPlaybackSessionNonce &+= 1
                self.externalOutputRMS = 0.0
                self.hasExternalOutputRMS = false
                self.bargeInTriggeredForCurrentGen = false
                self.isBargeInValidationInFlight = false
                self.needsBargeInDSPReset = true
                let shouldArm = self.isDuplexSessionPinned
                    && !self.isScreenLocked
                    && self.micGuardState != .suspendedForMeeting
                    && self.micGuardState != .suspendedForLock
                    && self.micGuardState != .hibernated
                return (shouldArm, false)
            } else if !active && wasActive {
                self.externalPlaybackSessionNonce &+= 1
                self.externalOutputRMS = 0.0
                self.hasExternalOutputRMS = false
                self.lastPlaybackEndUptime = ProcessInfo.processInfo.systemUptime
                if !self.isStreamPlayingFlag {
                    self.isBargeInValidationInFlight = false
                    self.needsBargeInDSPReset = true
                }
                let shouldDowngrade = !self.isStreamPlayingFlag
                    && self.micGuardState == .lowPowerWatch
                    && self.isDuplexSessionPinned
                    && !self.isScreenLocked
                return (false, shouldDowngrade)
            }
            return (false, false)
        }

        if action.shouldEnsureTap {
            audioQueue.async { [weak self] in
                guard let self = self else { return }
                let graphCheck = self.stateLock.withLock { () -> (stillNeedsTap: Bool, wantAEC: Bool) in
                    let needs = self.isExternalPlaybackActiveFlag
                        && self.isDuplexSessionPinned
                        && !self.isScreenLocked
                        && self.micGuardState != .suspendedForMeeting
                        && self.micGuardState != .suspendedForLock
                        && self.micGuardState != .hibernated
                    let want = Self.shouldEnableVPIO(
                        topology: self.currentTopology,
                        micGuardState: self.micGuardState,
                        isPlaybackActive: true
                    )
                    return (needs, want)
                }
                guard graphCheck.stillNeedsTap else { return }
                let needsVPIORestore = !self.disableHardwareAudioGraph
                    && (self.engine.inputNode.isVoiceProcessingEnabled != graphCheck.wantAEC)
                if self.disableHardwareAudioGraph || !self.engine.isRunning || !self.isTapInstalled || needsVPIORestore {
                    _ = self.ensureGraphRunningOnAudioQueue(needInputTap: true)
                }
            }
        } else if action.shouldReconcileLowPower {
            audioQueue.async { [weak self] in
                self?.reconcileVPIOForLowPowerWatchOnAudioQueue()
            }
        }
    }

    /// Updates the current normalized output amplitude (0.0...1.0) reported by external
    /// `AudioManager` playback so echo-protection threshold math stays accurate.
    func setExternalOutputRMS(_ rms: Double) {
        let clamped = max(0.0, min(1.0, rms))
        stateLock.withLock {
            guard self.isExternalPlaybackActiveFlag else {
                self.externalOutputRMS = 0.0
                self.hasExternalOutputRMS = false
                return
            }
            if self.hasExternalOutputRMS {
                self.externalOutputRMS = self.externalOutputRMS * 0.4 + clamped * 0.6
            } else {
                self.externalOutputRMS = clamped
                self.hasExternalOutputRMS = true
            }
        }
    }

    private func effectiveOutputRMSLocked() -> Double {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let streamRMS: Double
        if isStreamPlayingFlag && !isStreamPrebufferingFlag {
            let tracked = outputRMSTracker.currentRMS(sampleRate: currentStreamSampleRate, nowUptime: nowUptime)
            currentOutputRMS = tracked
            streamRMS = tracked
        } else {
            streamRMS = 0.0
        }
        let extRMS = isExternalPlaybackActiveFlag
            ? (hasExternalOutputRMS ? externalOutputRMS : Self.defaultExternalOutputRMS)
            : 0.0
        return max(streamRMS, extRMS)
    }

    /// Snapshot of currently playing stream output RMS (for deterministic unit tests).
    var currentStreamOutputRMSForTesting: Double {
        stateLock.withLock {
            guard isStreamPlayingFlag && !isStreamPrebufferingFlag else { return 0.0 }
            let tracked = outputRMSTracker.currentRMS(sampleRate: currentStreamSampleRate)
            currentOutputRMS = tracked
            return tracked
        }
    }

    /// True while macOS screen is locked (tracked via `com.apple.screenIsLocked`).
    var isScreenLockedNow: Bool {
        stateLock.withLock { isScreenLocked }
    }

    /// Returns accurate played milliseconds in the current streaming turn.
    var currentPlayedMs: Int {
        stateLock.withLock { computePlayedMsLocked() }
    }

    var currentAbortedPlaybackGen: UInt64 {
        stateLock.withLock { abortedPlaybackGen }
    }

    /// Returns true if `gen` is the currently active, non-aborted streaming playback turn.
    func isActivePlayingGen(_ gen: UInt64) -> Bool {
        stateLock.withLock {
            guard isStreamPlayingFlag else { return false }
            if gen > 0 && gen <= abortedPlaybackGen { return false }
            return gen == 0 || activePlaybackGen == 0 || activePlaybackGen == gen
        }
    }

    /// Records `gen` as aborted so any delayed start/PCM/end frames for `<= gen` are rejected.
    func markPlaybackGenAborted(_ gen: UInt64) {
        guard gen > 0 else { return }
        stateLock.withLock {
            if gen > self.abortedPlaybackGen {
                self.abortedPlaybackGen = gen
            }
        }
    }

    /// Resets generation watermarks when the daemon disconnects so a restarted daemon's
    /// new generation sequence starting at 1 is not rejected as stale.
    func resetPlaybackGenerationState() {
        stateLock.withLock {
            self.abortedPlaybackGen = 0
            if !self.isStreamPlayingFlag {
                self.activePlaybackGen = 0
            }
        }
    }

    /// Logs a stale stream event dropped at the AppDelegate / transport layer into `voice-bargein.log`.
    func logStaleStreamEvent(_ detail: StaticString, gen: UInt64) {
        let snap = stateLock.withLock {
            (
                topology: self.currentTopology,
                aec: self.aecEnabled,
                outputRMS: self.currentOutputRMS,
                playedMs: self.computePlayedMsLocked()
            )
        }
        diagLogger.log(BargeInDiagRecord(
            timestampEpochSec: Date().timeIntervalSince1970,
            event: .staleDrop,
            topology: snap.topology,
            aecEnabled: snap.aec,
            normRMS: 0.0,
            outputRMS: snap.outputRMS,
            effectiveThresh: 0.0,
            noiseFloor: 0.0,
            speechFrames: 0,
            gen: gen,
            playedMs: snap.playedMs,
            detail: detail
        ))
    }

    /// True while TTS playback is active or within the 350ms post-playback acoustic echo grace window,
    /// so callers never enroll speaker echo into voiceprint lock.
    var isWithinTTSPostGraceWindow: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return stateLock.withLock {
            self.isStreamPlayingFlag
                || self.isExternalPlaybackActiveFlag
                || (self.lastPlaybackEndUptime > 0 && (now - self.lastPlaybackEndUptime) < 0.35)
        }
    }

    /// Marks whether a chat turn is actively awaiting LLM/TTS processing (`.thinking`).
    /// Prevents Mic Guard from erroneously downgrading VPIO to `lowPowerWatch` while the
    /// assistant is still generating a reply, and arms/disarms lightweight thinking-phase
    /// supplemental-speech detection.
    func setTurnProcessing(_ active: Bool) {
        stateLock.withLock {
            let changed = (self.isTurnProcessingFlag != active)
            self.isTurnProcessingFlag = active
            if changed {
                self.thinkingWatchNonce &+= 1
                self.thinkingWatchTriggeredForCurrentTurn = false
                self.isThinkingValidationInFlight = false
                self.thinkingRejectCooldownUntilUptime = 0
                if active {
                    self.needsBargeInDSPReset = true
                }
            }
            if !active && changed {
                self.lastUserSpeechUptime = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    /// Consumes and clears the buffered 16kHz mono PCM16 audio captured immediately prior to a
    /// full-duplex barge-in or low-power watch wakeup, so `VoiceRecognizer` can replay the
    /// opening syllables instead of dropping them during audio-graph/SFSpeech transition.
    func consumePendingSeedPCM16() -> Data? {
        bargeInRingLock.withLock {
            let data = self.pendingSeedPCM16
            self.pendingSeedPCM16 = nil
            return data
        }
    }

    private func capturePendingSeedPCM16(maxSeconds: Double) {
        let snap = snapshotRecentBargeInPCM16(maxSeconds: maxSeconds)
        bargeInRingLock.withLock {
            self.pendingSeedPCM16 = snap
        }
    }

    /// Returns up to `maxSeconds` (capped at 2.5s) of recent 16kHz mono PCM16 audio captured during playback or thinking.
    func snapshotRecentBargeInPCM16(maxSeconds: Double = 0.8) -> Data? {
        let clampedSec = max(0.05, min(2.5, maxSeconds))
        let requested = max(FrameVADTrimmer.frameSamples, Int((clampedSec * Double(FrameVADTrimmer.sampleRate)).rounded()))
        let samples: [Int16] = bargeInRingLock.withLock {
            let cap = Self.bargeInRingCapacity
            let take = min(bargeInRingCount, requested)
            guard take > 0, bargeInRingStorage.count == cap else { return [] }
            var out = [Int16](repeating: 0, count: take)
            let start = (bargeInRingWriteIndex - take + cap) % cap
            let firstPart = min(take, cap - start)
            let secondPart = take - firstPart
            bargeInRingStorage.withUnsafeBufferPointer { srcBuf in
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
        guard !samples.isEmpty else { return nil }
        return FrameVADTrimmer.packPCM16Data(samples)
    }

    private func appendBargeInRingSamples(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        bargeInRingLock.withLock {
            let cap = Self.bargeInRingCapacity
            if bargeInRingStorage.count != cap {
                bargeInRingStorage = [Int16](repeating: 0, count: cap)
                bargeInRingWriteIndex = 0
                bargeInRingCount = 0
            }
            var offset = 0
            var remaining = samples.count
            if remaining >= cap {
                offset = samples.count - cap
                remaining = cap
                bargeInRingWriteIndex = 0
                bargeInRingCount = 0
            }
            samples.withUnsafeBufferPointer { srcBuf in
                bargeInRingStorage.withUnsafeMutableBufferPointer { dstBuf in
                    guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                    while remaining > 0 {
                        let chunk = min(remaining, cap - bargeInRingWriteIndex)
                        dstBase.advanced(by: bargeInRingWriteIndex).update(from: srcBase.advanced(by: offset), count: chunk)
                        bargeInRingWriteIndex += chunk
                        if bargeInRingWriteIndex == cap {
                            bargeInRingWriteIndex = 0
                        }
                        offset += chunk
                        remaining -= chunk
                    }
                }
            }
            bargeInRingCount = min(cap, bargeInRingCount + samples.count)
        }
    }

    private func clearBargeInRing(releaseStorage: Bool = false) {
        bargeInRingLock.withLock {
            bargeInRingWriteIndex = 0
            bargeInRingCount = 0
            if releaseStorage {
                bargeInRingStorage.removeAll(keepingCapacity: false)
            }
        }
    }
    // MARK: - Init / Deinit

    init(
        diagLogger: BargeInDiagnosticLogger = BargeInDiagnosticLogger(),
        disableHardwareAudioGraph: Bool = false
    ) {
        self.diagLogger = diagLogger
        self.disableHardwareAudioGraph = disableHardwareAudioGraph
        if !disableHardwareAudioGraph {
            installSystemObservers()
        }
    }

    deinit {
        shutdown()
    }

    func shutdown() {
        configRebuildWorkItem?.cancel()
        configRebuildWorkItem = nil
        guardTimer?.cancel()
        guardTimer = nil

        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        if let obs = screenLockObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            screenLockObserver = nil
        }
        if let obs = screenUnlockObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            screenUnlockObserver = nil
        }
        if !workspaceObservers.isEmpty {
            let wsCenter = NSWorkspace.shared.notificationCenter
            for obs in workspaceObservers {
                wsCenter.removeObserver(obs)
            }
            workspaceObservers.removeAll()
        }

        stateLock.withLock {
            isShutDown = true
            inputConsumer = nil
            isDuplexSessionPinned = false
            isStreamPlayingFlag = false
            isStreamDraining = false
            isStreamPrebufferingFlag = false
            prebufferTargetSamples = 0
            hasStartedStreamPlayerFlag = false
            streamPlaybackStartedAtUptime = 0
            isExternalPlaybackActiveFlag = false
            externalOutputRMS = 0.0
            hasExternalOutputRMS = false
            scheduledBuffersCount = 0
            cachedRenderedSamplesAnchor = 0
            cachedRenderedAnchorUptime = 0
            needsBargeInDSPReset = true
            frontmostMeetingApp = nil
            visibleDedicatedMeetingApps.removeAll()
            cachedActiveMeetingApp = nil
        }

        audioQueue.sync {
            self.cancelPrebufferSafetyTimerOnAudioQueue()
            self.pendingTestBuffers.removeAll(keepingCapacity: false)
            if !self.disableHardwareAudioGraph {
                self.teardownEngineOnAudioQueue(rebuildClean: false)
            } else {
                self.stateLock.withLock {
                    self.isTapInstalled = false
                }
            }
            self.bargeInFrameAccum.removeAll(keepingCapacity: false)
            self.bargeInConverter.releaseResources()
            self.clearBargeInRing(releaseStorage: true)
        }
    }

    // MARK: - Input Capture & Full-Duplex Session Control

    /// Starts or attaches to the unified input tap on `audioEngine`.
    /// When `keepAliveForDuplex` is true (continuous chat mode), the single graph stays alive
    /// across listening -> thinking -> streaming playback so full-duplex barge-in stays armed.
    /// Pass `preserveIdleClock: true` for silent L1-blocked recycles so ambient noise / bystanders
    /// never extend the 45s low-power watch or 90s auto-hibernate timers.
    func startInputCapture(
        keepAliveForDuplex: Bool,
        preserveIdleClock: Bool = false,
        consumer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) async -> Result<Void, Error> {
        let locked = stateLock.withLock { isScreenLocked }
        if locked {
            transitionMicGuard(to: .suspendedForLock, reason: "系统已锁屏，麦克风已自动暂停")
            return .failure(NSError(domain: "AgyPet.Voice", code: -10, userInfo: [NSLocalizedDescriptionKey: "系统已锁屏，麦克风已自动挂起"]))
        }

        if keepAliveForDuplex, await currentActiveMeetingAppForStart() != nil {
            transitionMicGuard(to: .suspendedForMeeting, reason: "检测到会议应用运行中，已自动暂停麦克风监听")
            return .failure(NSError(domain: "AgyPet.Voice", code: -11, userInfo: [NSLocalizedDescriptionKey: "检测到正在开会，已自动保护性暂停麦克风"]))
        }

        let wasPinnedBefore = stateLock.withLock { () -> Bool in
            let prevPinned = self.isDuplexSessionPinned
            self.inputConsumer = consumer
            if keepAliveForDuplex {
                self.isDuplexSessionPinned = true
            }
            if !preserveIdleClock {
                self.lastUserSpeechUptime = ProcessInfo.processInfo.systemUptime
            }
            self.micGuardState = .active
            self.lowPowerWatchSpeechFrames = 0
            return prevPinned
        }
        if keepAliveForDuplex {
            ensureGuardTimerRunning()
        }

        return await withCheckedContinuation { cont in
            audioQueue.async { [weak self] in
                guard let self = self else {
                    cont.resume(returning: .failure(NSError(domain: "AgyPet.Voice", code: -1, userInfo: [NSLocalizedDescriptionKey: "音频引擎已释放"])))
                    return
                }
                let result = self.ensureGraphRunningOnAudioQueue(needInputTap: true)
                if case .failure = result {
                    let shouldStopTimer: Bool = self.stateLock.withLock {
                        self.inputConsumer = nil
                        if keepAliveForDuplex && !wasPinnedBefore {
                            self.isDuplexSessionPinned = false
                        }
                        return !self.isDuplexSessionPinned
                    }
                    if shouldStopTimer {
                        self.stopGuardTimer()
                    }
                }
                cont.resume(returning: result)
            }
        }
    }

    /// Detaches the active SFSpeech input consumer. If `stopEngineIfIdle` is true and no stream
    /// playback is active, stops the audio engine cleanly to save battery.
    func detachInputConsumer(stopEngineIfIdle: Bool) {
        let state: (shouldStop: Bool, stillPinned: Bool) = stateLock.withLock {
            self.inputConsumer = nil
            if stopEngineIfIdle {
                self.isDuplexSessionPinned = false
            }
            return (stopEngineIfIdle && !self.isStreamPlayingFlag, self.isDuplexSessionPinned)
        }

        if !state.stillPinned {
            stopGuardTimer()
        }
        if state.shouldStop {
            audioQueue.async { [weak self] in
                self?.stopEngineOnAudioQueue()
            }
        }
    }

    /// Arms or disarms continuous full-duplex mode (keeps tap alive during TTS streaming or external playback for barge-in).
    func setDuplexSessionPinned(_ pinned: Bool) {
        let action: (shouldStop: Bool, shouldEnsureTap: Bool) = stateLock.withLock {
            let wasPinned = self.isDuplexSessionPinned
            self.isDuplexSessionPinned = pinned
            if pinned {
                self.lastUserSpeechUptime = ProcessInfo.processInfo.systemUptime
                self.micGuardState = .active
                if !wasPinned && self.isExternalPlaybackActiveFlag && !self.isStreamPlayingFlag {
                    self.bargeInTriggeredForCurrentGen = false
                    self.isBargeInValidationInFlight = false
                    self.needsBargeInDSPReset = true
                }
            }
            let shouldStop = !pinned && self.inputConsumer == nil && !self.isStreamPlayingFlag
            let shouldEnsureTap = pinned && self.isExternalPlaybackActiveFlag && !self.isScreenLocked
            return (shouldStop, shouldEnsureTap)
        }
        if pinned {
            ensureGuardTimerRunning()
        } else {
            stopGuardTimer()
        }
        if action.shouldStop {
            audioQueue.async { [weak self] in
                self?.stopEngineOnAudioQueue()
            }
        } else if action.shouldEnsureTap {
            audioQueue.async { [weak self] in
                guard let self = self else { return }
                let stillNeeds = self.stateLock.withLock {
                    self.isDuplexSessionPinned && self.isExternalPlaybackActiveFlag && !self.isScreenLocked
                }
                if stillNeeds && (self.disableHardwareAudioGraph || !self.engine.isRunning || !self.isTapInstalled) {
                    _ = self.ensureGraphRunningOnAudioQueue(needInputTap: true)
                }
            }
        }
    }

    /// Notifies Mic Guard that user speech activity occurred (resets 45s/90s silence watchdogs
    /// unless `preserveIdleClock` is true, and restores VPIO on `audioQueue` when waking from `lowPowerWatch`).
    func noteUserSpeechActivity(preserveIdleClock: Bool = false) {
        let wakeAction: (wasWatch: Bool, shouldRestoreGraph: Bool) = stateLock.withLock {
            if !preserveIdleClock {
                self.lastUserSpeechUptime = ProcessInfo.processInfo.systemUptime
            }
            if self.micGuardState == .lowPowerWatch {
                self.micGuardState = .active
                let needRestore = (self.isDuplexSessionPinned || self.inputConsumer != nil) && !self.isScreenLocked
                return (true, needRestore)
            }
            return (false, false)
        }
        if wakeAction.shouldRestoreGraph {
            audioQueue.async { [weak self] in
                guard let self = self else { return }
                let stillActive = self.stateLock.withLock {
                    (self.isDuplexSessionPinned || self.inputConsumer != nil)
                        && !self.isScreenLocked
                        && self.micGuardState == .active
                }
                guard stillActive else { return }
                _ = self.ensureGraphRunningOnAudioQueue(needInputTap: true)
            }
        }
        if wakeAction.wasWatch {
            notifyMicGuard(.active, reason: "检测到人声，已恢复全速监听")
        }
    }

    // MARK: - Streaming PCM16 Playback (24kHz mono default)

    /// Begins (or seamlessly continues) a streaming TTS turn on `AVAudioPlayerNode`.
    /// When `interrupt == false` and the same turn `gen` is already actively playing with
    /// matching format, preserves queued PCM buffers and cumulative `playedMs` counters so
    /// sentence 2..N append smoothly without truncating sentence 1!
    /// When `prebufferMs > 0` on a fresh start, defers `playerNode.play()` until queued PCM
    /// reaches `prebufferMs`, `finishStreamPlayback` arrives, or a nonce-guarded safety timer fires.
    func beginStreamPlayback(
        gen: UInt64,
        sampleRate: Int = 24000,
        channels: Int = 1,
        interrupt: Bool = true,
        prebufferMs: Int = 0
    ) {
        guard !isMuted else { return }
        let safeRate = Double(max(8000, min(48000, sampleRate)))
        let safeChannels = max(1, min(2, channels))
        let safePrebufferMs = max(0, min(5000, prebufferMs))
        let targetSamples: Int64 = safePrebufferMs > 0
            ? Int64(safeRate * Double(safePrebufferMs) / 1000.0)
            : 0

        audioQueue.async { [weak self] in
            guard let self = self else { return }

            enum BeginDecision {
                case rejectStale(StaticString)
                case continueSeamlessly(isPrebuffering: Bool, hasStartedPlayer: Bool)
                case startFresh(formatChanged: Bool, sessionNonce: UInt64, shouldPrebuffer: Bool)
            }

            let decisionInfo: (
                decision: BeginDecision,
                topology: AudioTopology,
                aec: Bool,
                outputRMS: Double,
                playedMs: Int
            ) = self.stateLock.withLock {
                if gen > 0 && gen <= self.abortedPlaybackGen {
                    return (
                        .rejectStale("begin_aborted_gen"),
                        self.currentTopology,
                        self.aecEnabled,
                        self.currentOutputRMS,
                        self.computePlayedMsLocked()
                    )
                }
                if gen > 0 && self.activePlaybackGen > 0 && gen < self.activePlaybackGen {
                    return (
                        .rejectStale("begin_older_gen"),
                        self.currentTopology,
                        self.aecEnabled,
                        self.currentOutputRMS,
                        self.computePlayedMsLocked()
                    )
                }

                let fmtChanged = (abs(self.currentStreamSampleRate - safeRate) > 1.0)
                    || (self.currentStreamChannels != safeChannels)
                if !interrupt && !fmtChanged && self.isStreamPlayingFlag && (gen == 0 || gen == self.activePlaybackGen) {
                    // Seamless multi-sentence continuation within the same turn: keep playerNode running & preserve counters!
                    // Never re-enter prebuffering once playback has started.
                    self.isStreamDraining = false
                    self.streamTailCarryByte = nil
                    return (
                        .continueSeamlessly(
                            isPrebuffering: self.isStreamPrebufferingFlag,
                            hasStartedPlayer: self.hasStartedStreamPlayerFlag
                        ),
                        self.currentTopology,
                        self.aecEnabled,
                        self.currentOutputRMS,
                        self.computePlayedMsLocked()
                    )
                }

                self.currentStreamSampleRate = safeRate
                self.currentStreamChannels = safeChannels
                self.activePlaybackGen = gen
                self.playbackSessionNonce &+= 1
                let nonce = self.playbackSessionNonce
                let shouldPrebuffer = targetSamples > 0
                self.isStreamPlayingFlag = true
                self.isStreamDraining = false
                self.isStreamPrebufferingFlag = shouldPrebuffer
                self.prebufferTargetSamples = targetSamples
                self.hasStartedStreamPlayerFlag = false
                self.scheduledBuffersCount = 0
                self.completedSamplesInTurn = 0
                self.totalScheduledSamplesInTurn = 0
                self.cachedRenderedSamplesAnchor = 0
                self.cachedRenderedAnchorUptime = 0
                self.currentOutputRMS = 0.0
                self.outputRMSTracker.reset()
                self.streamTailCarryByte = nil
                self.streamPlaybackStartedAtUptime = 0
                self.lastProgressEmitUptime = 0
                self.bargeInTriggeredForCurrentGen = false
                self.isBargeInValidationInFlight = false
                self.needsBargeInDSPReset = true
                return (
                    .startFresh(formatChanged: fmtChanged, sessionNonce: nonce, shouldPrebuffer: shouldPrebuffer),
                    self.currentTopology,
                    self.aecEnabled,
                    0.0,
                    0
                )
            }

            let formatChanged: Bool
            let sessionNonce: UInt64
            let shouldPrebuffer: Bool
            switch decisionInfo.decision {
            case .rejectStale(let reason):
                self.diagLogger.log(BargeInDiagRecord(
                    timestampEpochSec: Date().timeIntervalSince1970,
                    event: .staleDrop,
                    topology: decisionInfo.topology,
                    aecEnabled: decisionInfo.aec,
                    normRMS: 0.0,
                    outputRMS: decisionInfo.outputRMS,
                    effectiveThresh: 0.0,
                    noiseFloor: 0.0,
                    speechFrames: 0,
                    gen: gen,
                    playedMs: decisionInfo.playedMs,
                    detail: reason
                ))
                return
            case .continueSeamlessly(let isPrebuffering, let hasStartedPlayer):
                if !isPrebuffering && hasStartedPlayer {
                    if !self.disableHardwareAudioGraph && !self.playerNode.isPlaying && self.engine.isRunning {
                        self.playerNode.play()
                    }
                    self.refreshPlaybackTimelineAnchorOnAudioQueue()
                }
                return
            case .startFresh(let fmtChanged, let nonce, let prebuf):
                formatChanged = fmtChanged
                sessionNonce = nonce
                shouldPrebuffer = prebuf
            }

            self.cancelPrebufferSafetyTimerOnAudioQueue()
            self.pendingTestBuffers.removeAll(keepingCapacity: false)

            if !self.disableHardwareAudioGraph && self.playerNode.isPlaying {
                self.playerNode.stop()
            }

            if formatChanged {
                if let newFmt = AVAudioFormat(
                    commonFormat: .pcmFormatFloat32,
                    sampleRate: safeRate,
                    channels: AVAudioChannelCount(safeChannels),
                    interleaved: false
                ) {
                    self.playbackFormat = newFmt
                    if self.isPlayerAttached {
                        self.engine.disconnectNodeOutput(self.playerNode)
                        self.engine.connect(self.playerNode, to: self.engine.mainMixerNode, format: newFmt)
                    }
                }
            }

            let needTap = self.stateLock.withLock { self.isDuplexSessionPinned || self.inputConsumer != nil }
            let startRes = self.ensureGraphRunningOnAudioQueue(needInputTap: needTap)
            if case .failure = startRes {
                self.cancelPrebufferSafetyTimerOnAudioQueue()
                self.stateLock.withLock {
                    guard self.playbackSessionNonce == sessionNonce else { return }
                    self.isStreamPlayingFlag = false
                    self.isStreamDraining = false
                    self.isStreamPrebufferingFlag = false
                    self.prebufferTargetSamples = 0
                    self.hasStartedStreamPlayerFlag = false
                    self.streamPlaybackStartedAtUptime = 0
                    self.scheduledBuffersCount = 0
                    self.cachedRenderedSamplesAnchor = 0
                    self.cachedRenderedAnchorUptime = 0
                }
                return
            }

            if shouldPrebuffer {
                let armTimer: (shouldArm: Bool, timeoutOverride: TimeInterval?) = self.stateLock.withLock {
                    let active = (self.playbackSessionNonce == sessionNonce)
                        && self.isStreamPlayingFlag
                        && self.isStreamPrebufferingFlag
                    return (active, self._prebufferSafetyTimeoutOverrideForTesting)
                }
                if armTimer.shouldArm {
                    let delaySec = armTimer.timeoutOverride ?? Self.prebufferSafetyTimeoutSeconds(forPrebufferMs: safePrebufferMs)
                    self.schedulePrebufferSafetyTimerOnAudioQueue(nonce: sessionNonce, delaySec: delaySec)
                }
            } else {
                let stillActive = self.stateLock.withLock { () -> Bool in
                    guard self.playbackSessionNonce == sessionNonce, self.isStreamPlayingFlag else {
                        return false
                    }
                    self.isStreamPrebufferingFlag = false
                    self.hasStartedStreamPlayerFlag = true
                    self.streamPlaybackStartedAtUptime = ProcessInfo.processInfo.systemUptime
                    self.cachedRenderedSamplesAnchor = 0
                    self.cachedRenderedAnchorUptime = 0
                    return true
                }
                if stillActive {
                    if !self.disableHardwareAudioGraph && !self.playerNode.isPlaying {
                        self.playerNode.play()
                    }
                    self.refreshPlaybackTimelineAnchorOnAudioQueue()
                }
            }

            let cb = self.onStreamPlaybackStateChanged
            Task { @MainActor in
                cb?(true, gen)
            }
        }
    }

    private func schedulePrebufferSafetyTimerOnAudioQueue(nonce: UInt64, delaySec: TimeInterval) {
        cancelPrebufferSafetyTimerOnAudioQueue()
        let work = DispatchWorkItem { [weak self] in
            self?.handlePrebufferSafetyTimeoutOnAudioQueue(nonce: nonce)
        }
        prebufferSafetyWorkItem = work
        audioQueue.asyncAfter(deadline: .now() + max(0.01, delaySec), execute: work)
    }

    private func cancelPrebufferSafetyTimerOnAudioQueue() {
        prebufferSafetyWorkItem?.cancel()
        prebufferSafetyWorkItem = nil
    }

    private func handlePrebufferSafetyTimeoutOnAudioQueue(nonce: UInt64) {
        let action: (
            wasCurrentNonce: Bool,
            shouldStartPlayer: Bool,
            ampRMS: Double,
            gen: UInt64,
            bufferedMs: Int
        ) = stateLock.withLock {
            guard self.playbackSessionNonce == nonce,
                  self.isStreamPlayingFlag,
                  self.isStreamPrebufferingFlag else {
                return (false, false, 0.0, 0, 0)
            }
            self.isStreamPrebufferingFlag = false
            self.prebufferTargetSamples = 0
            let rate = max(1.0, self.currentStreamSampleRate)
            let bufferedMs = Int((Double(self.totalScheduledSamplesInTurn) / rate * 1000.0).rounded())
            if self.scheduledBuffersCount > 0 {
                self.hasStartedStreamPlayerFlag = true
                self.streamPlaybackStartedAtUptime = ProcessInfo.processInfo.systemUptime
                self.cachedRenderedSamplesAnchor = 0
                self.cachedRenderedAnchorUptime = 0
                let activeRMS = self.outputRMSTracker.currentRMS(sampleRate: self.currentStreamSampleRate)
                self.currentOutputRMS = activeRMS
                return (true, true, activeRMS, self.activePlaybackGen, bufferedMs)
            }
            // No buffer scheduled yet: release prebuffer gate so the very next PCM chunk plays immediately,
            // while keeping hasStartedStreamPlayerFlag == false and streamPlaybackStartedAtUptime == 0.
            return (true, false, 0.0, self.activePlaybackGen, 0)
        }
        guard action.wasCurrentNonce else { return }
        prebufferSafetyWorkItem = nil
        VoiceDiagnostics.log(
            "stream_prebuffer_release",
            fields: "gen=\(action.gen) reason=safety_timeout bufferedMs=\(action.bufferedMs) started=\(action.shouldStartPlayer)"
        )
        if action.shouldStartPlayer {
            if !disableHardwareAudioGraph && engine.isRunning && !playerNode.isPlaying {
                playerNode.play()
            }
            refreshPlaybackTimelineAnchorOnAudioQueue()
            if action.ampRMS > 0 {
                let ampCB = onAmplitudeUpdate
                Task { @MainActor in ampCB?(action.ampRMS) }
            }
        }
    }

    /// Enqueues a raw 16-bit signed little-endian PCM chunk directly onto `AVAudioPlayerNode`.
    func enqueueStreamPCM(_ rawData: Data, gen: UInt64? = nil) {
        guard !rawData.isEmpty, !isMuted else { return }

        audioQueue.async { [weak self] in
            guard let self = self else { return }

            let pcmGate: (
                allowed: Bool,
                rejectReason: StaticString?,
                activeGen: UInt64,
                nonce: UInt64,
                channels: Int,
                carryByte: UInt8?,
                topology: AudioTopology,
                aec: Bool,
                outputRMS: Double,
                playedMs: Int
            ) = self.stateLock.withLock {
                if let g = gen, g > 0 {
                    if g <= self.abortedPlaybackGen {
                        return (
                            false, "pcm_aborted_gen", self.activePlaybackGen, self.playbackSessionNonce,
                            self.currentStreamChannels, nil, self.currentTopology, self.aecEnabled,
                            self.currentOutputRMS, self.computePlayedMsLocked()
                        )
                    }
                    if self.activePlaybackGen > 0 && g != self.activePlaybackGen {
                        return (
                            false, "pcm_gen_mismatch", self.activePlaybackGen, self.playbackSessionNonce,
                            self.currentStreamChannels, nil, self.currentTopology, self.aecEnabled,
                            self.currentOutputRMS, self.computePlayedMsLocked()
                        )
                    }
                }
                // NEVER auto-start playback from bare PCM chunks: require an explicit non-aborted
                // `beginStreamPlayback` first so trailing in-flight PCM frames after barge-in are dropped.
                guard self.isStreamPlayingFlag else {
                    return (
                        false, "pcm_not_playing", self.activePlaybackGen, self.playbackSessionNonce,
                        self.currentStreamChannels, nil, self.currentTopology, self.aecEnabled,
                        self.currentOutputRMS, self.computePlayedMsLocked()
                    )
                }
                let carry = self.streamTailCarryByte
                self.streamTailCarryByte = nil
                return (
                    true, nil, self.activePlaybackGen, self.playbackSessionNonce,
                    self.currentStreamChannels, carry, self.currentTopology, self.aecEnabled,
                    self.currentOutputRMS, 0
                )
            }
            guard pcmGate.allowed else {
                let droppedGen = gen ?? pcmGate.activeGen
                let now = ProcessInfo.processInfo.systemUptime
                if droppedGen != self.lastPCMStaleLogGen || (now - self.lastPCMStaleLogUptime) >= 0.25 {
                    self.lastPCMStaleLogGen = droppedGen
                    self.lastPCMStaleLogUptime = now
                    self.diagLogger.log(BargeInDiagRecord(
                        timestampEpochSec: Date().timeIntervalSince1970,
                        event: .staleDrop,
                        topology: pcmGate.topology,
                        aecEnabled: pcmGate.aec,
                        normRMS: 0.0,
                        outputRMS: pcmGate.outputRMS,
                        effectiveThresh: 0.0,
                        noiseFloor: 0.0,
                        speechFrames: 0,
                        gen: droppedGen,
                        playedMs: pcmGate.playedMs,
                        detail: pcmGate.rejectReason ?? "pcm_stale"
                    ))
                }
                return
            }
            let activeGen = pcmGate.activeGen
            let nonce = pcmGate.nonce
            let channels = pcmGate.channels
            let carryByte = pcmGate.carryByte

            var payload: Data
            if let carry = carryByte {
                payload = Data(capacity: 1 + rawData.count)
                payload.append(carry)
                payload.append(rawData)
            } else {
                payload = rawData
            }

            // Ensure even byte count for Int16 frames; carry dangling odd byte to next chunk
            let bytesPerFrame = 2 * max(1, channels)
            let remainder = payload.count % bytesPerFrame
            if remainder != 0 {
                if remainder == 1, let lastByte = payload.last {
                    self.stateLock.withLock { self.streamTailCarryByte = lastByte }
                }
                payload = payload.prefix(payload.count - remainder)
            }
            let frameCount = payload.count / bytesPerFrame
            guard frameCount > 0 else { return }

            let needTap = self.stateLock.withLock { self.isDuplexSessionPinned || self.inputConsumer != nil }
            if !self.engine.isRunning {
                guard case .success = self.ensureGraphRunningOnAudioQueue(needInputTap: needTap) else { return }
            }

            guard let pcmBuf = AVAudioPCMBuffer(
                pcmFormat: self.playbackFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            ), let floatChannels = pcmBuf.floatChannelData else {
                return
            }
            pcmBuf.frameLength = AVAudioFrameCount(frameCount)

            var sumSq: Float = 0
            let scale: Float = 1.0 / 32768.0
            payload.withUnsafeBytes { rawPtr in
                let int16Ptr = rawPtr.bindMemory(to: Int16.self)
                if channels == 1 {
                    let dst = floatChannels[0]
                    for i in 0..<frameCount {
                        let sample = Float(Int16(littleEndian: int16Ptr[i])) * scale
                        dst[i] = sample
                        sumSq += sample * sample
                    }
                } else {
                    for i in 0..<frameCount {
                        for ch in 0..<channels {
                            let sample = Float(Int16(littleEndian: int16Ptr[i * channels + ch])) * scale
                            floatChannels[ch][i] = sample
                            if ch == 0 { sumSq += sample * sample }
                        }
                    }
                }
            }

            let chunkRMS = min(1.0, Double(sqrt(sumSq / Float(frameCount)) * 4.2))
            let enqueueAction: (
                accepted: Bool,
                playingRMS: Double,
                stillPrebuffering: Bool,
                releasedPrebuffer: Bool,
                bufferedMs: Int
            ) = self.stateLock.withLock {
                guard self.playbackSessionNonce == nonce, self.isStreamPlayingFlag else {
                    return (false, 0.0, false, false, 0)
                }
                self.scheduledBuffersCount += 1
                self.totalScheduledSamplesInTurn += Int64(frameCount)
                self.outputRMSTracker.enqueue(rms: chunkRMS, frames: Int64(frameCount))

                if self.isStreamPrebufferingFlag {
                    if self.totalScheduledSamplesInTurn >= self.prebufferTargetSamples {
                        self.isStreamPrebufferingFlag = false
                        self.prebufferTargetSamples = 0
                        self.hasStartedStreamPlayerFlag = true
                        self.streamPlaybackStartedAtUptime = ProcessInfo.processInfo.systemUptime
                        self.cachedRenderedSamplesAnchor = 0
                        self.cachedRenderedAnchorUptime = 0
                        let activeRMS = self.outputRMSTracker.currentRMS(sampleRate: self.currentStreamSampleRate)
                        self.currentOutputRMS = activeRMS
                        let rate = max(1.0, self.currentStreamSampleRate)
                        let bufferedMs = Int((Double(self.totalScheduledSamplesInTurn) / rate * 1000.0).rounded())
                        return (true, activeRMS, false, true, bufferedMs)
                    }
                    self.currentOutputRMS = 0.0
                    return (true, 0.0, true, false, 0)
                }

                let activeRMS = self.outputRMSTracker.currentRMS(sampleRate: self.currentStreamSampleRate)
                self.currentOutputRMS = activeRMS
                if !self.hasStartedStreamPlayerFlag {
                    self.hasStartedStreamPlayerFlag = true
                    self.streamPlaybackStartedAtUptime = ProcessInfo.processInfo.systemUptime
                    self.cachedRenderedSamplesAnchor = 0
                    self.cachedRenderedAnchorUptime = 0
                }
                return (true, activeRMS, false, false, 0)
            }
            guard enqueueAction.accepted else { return }

            // Schedule PCM onto playerNode BEFORE starting play() so all prebuffered chunks
            // are queued seamlessly when playback releases.
            if self.disableHardwareAudioGraph {
                self.pendingTestBuffers.append((nonce: nonce, activeGen: activeGen, frameCount: frameCount))
            } else {
                self.playerNode.scheduleBuffer(pcmBuf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                    self?.handleScheduledBufferCompleted(nonce: nonce, activeGen: activeGen, frameCount: frameCount)
                }
            }

            if enqueueAction.stillPrebuffering {
                return
            }

            if enqueueAction.releasedPrebuffer {
                self.cancelPrebufferSafetyTimerOnAudioQueue()
                VoiceDiagnostics.log(
                    "stream_prebuffer_release",
                    fields: "gen=\(activeGen) reason=threshold bufferedMs=\(enqueueAction.bufferedMs)"
                )
            }

            if !self.disableHardwareAudioGraph && !self.playerNode.isPlaying {
                self.playerNode.play()
            }
            self.refreshPlaybackTimelineAnchorOnAudioQueue()

            let now = ProcessInfo.processInfo.systemUptime
            let shouldEmitAmp = self.stateLock.withLock { () -> Bool in
                if now - self.lastAmplitudeEmitUptime >= 0.04 {
                    self.lastAmplitudeEmitUptime = now
                    return true
                }
                return false
            }
            if shouldEmitAmp {
                let ampCB = self.onAmplitudeUpdate
                let playingRMS = enqueueAction.playingRMS
                Task { @MainActor in ampCB?(playingRMS) }
            }
        }
    }

    private func handleScheduledBufferCompleted(nonce: UInt64, activeGen: UInt64, frameCount: Int) {
        let completionState: (finished: Bool, gen: UInt64, playedMs: Int, shouldDowngradeWatch: Bool, shouldStopIdleEngine: Bool) = self.stateLock.withLock {
            guard self.playbackSessionNonce == nonce else {
                return (false, activeGen, 0, false, false)
            }
            self.completedSamplesInTurn += Int64(frameCount)
            self.scheduledBuffersCount = max(0, self.scheduledBuffersCount - 1)
            let nowUptime = ProcessInfo.processInfo.systemUptime
            self.outputRMSTracker.dequeueCompleted(nowUptime: nowUptime)
            let done = self.isStreamDraining && self.scheduledBuffersCount == 0
            let ms = self.computePlayedMsLocked()
            var downgradeWatch = false
            var stopIdleEngine = false
            if done {
                self.isStreamPlayingFlag = false
                self.isStreamDraining = false
                self.isStreamPrebufferingFlag = false
                self.prebufferTargetSamples = 0
                self.hasStartedStreamPlayerFlag = false
                self.streamPlaybackStartedAtUptime = 0
                self.currentOutputRMS = 0.0
                self.outputRMSTracker.reset()
                self.cachedRenderedSamplesAnchor = 0
                self.cachedRenderedAnchorUptime = 0
                self.needsBargeInDSPReset = true
                self.lastPlaybackEndUptime = nowUptime
                downgradeWatch = (self.micGuardState == .lowPowerWatch)
                    && !self.isExternalPlaybackActiveFlag
                    && self.isDuplexSessionPinned
                    && !self.isScreenLocked
                stopIdleEngine = !self.isDuplexSessionPinned
                    && self.inputConsumer == nil
                    && !self.isExternalPlaybackActiveFlag
            } else {
                self.currentOutputRMS = self.outputRMSTracker.currentRMS(
                    sampleRate: self.currentStreamSampleRate,
                    nowUptime: nowUptime
                )
            }
            return (done, activeGen, ms, downgradeWatch, stopIdleEngine)
        }

        if completionState.shouldDowngradeWatch {
            self.audioQueue.async { [weak self] in
                self?.reconcileVPIOForLowPowerWatchOnAudioQueue()
            }
        } else if completionState.shouldStopIdleEngine {
            self.audioQueue.async { [weak self] in
                guard let self = self else { return }
                let stillIdle = self.stateLock.withLock {
                    !self.isDuplexSessionPinned
                        && self.inputConsumer == nil
                        && !self.isStreamPlayingFlag
                        && !self.isExternalPlaybackActiveFlag
                }
                if stillIdle && (self.engine.isRunning || self.hasTouchedInputNode || self.isPlayerAttached) {
                    self.stopEngineOnAudioQueue()
                }
            }
        }

        if completionState.finished {
            self.emitPlaybackEnded(gen: completionState.gen, playedMs: completionState.playedMs)
        }
    }

    /// Marks end-of-stream for the current TTS turn; once all scheduled PCM buffers finish playing,
    /// fires `onStreamPlaybackFinished(gen, playedMs)`.
    func finishStreamPlayback(gen: UInt64) {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            let finishResult: (
                done: Bool,
                playedMs: Int,
                staleReason: StaticString?,
                topology: AudioTopology,
                aec: Bool,
                outputRMS: Double,
                shouldDowngradeWatch: Bool,
                shouldStopIdleEngine: Bool,
                shouldReleasePrebufferAndPlay: Bool,
                releasedBufferedMs: Int,
                releasedAmpRMS: Double
            ) = self.stateLock.withLock {
                if gen > 0 && gen <= self.abortedPlaybackGen {
                    return (false, 0, "end_aborted_gen", self.currentTopology, self.aecEnabled, self.currentOutputRMS, false, false, false, 0, 0.0)
                }
                guard self.isStreamPlayingFlag else {
                    return (false, 0, nil, self.currentTopology, self.aecEnabled, self.currentOutputRMS, false, false, false, 0, 0.0)
                }
                guard gen == 0 || self.activePlaybackGen == 0 || self.activePlaybackGen == gen else {
                    return (false, 0, "end_gen_mismatch", self.currentTopology, self.aecEnabled, self.currentOutputRMS, false, false, false, 0, 0.0)
                }
                self.isStreamDraining = true
                if self.scheduledBuffersCount == 0 {
                    let ms = self.computePlayedMsLocked()
                    self.isStreamPlayingFlag = false
                    self.isStreamDraining = false
                    self.isStreamPrebufferingFlag = false
                    self.prebufferTargetSamples = 0
                    self.hasStartedStreamPlayerFlag = false
                    self.streamPlaybackStartedAtUptime = 0
                    self.currentOutputRMS = 0.0
                    self.outputRMSTracker.reset()
                    self.cachedRenderedSamplesAnchor = 0
                    self.cachedRenderedAnchorUptime = 0
                    self.needsBargeInDSPReset = true
                    self.lastPlaybackEndUptime = ProcessInfo.processInfo.systemUptime
                    let downgradeWatch = (self.micGuardState == .lowPowerWatch)
                        && !self.isExternalPlaybackActiveFlag
                        && self.isDuplexSessionPinned
                        && !self.isScreenLocked
                    let stopIdleEngine = !self.isDuplexSessionPinned
                        && self.inputConsumer == nil
                        && !self.isExternalPlaybackActiveFlag
                    return (true, ms, nil, self.currentTopology, self.aecEnabled, 0.0, downgradeWatch, stopIdleEngine, false, 0, 0.0)
                }
                if self.isStreamPrebufferingFlag || !self.hasStartedStreamPlayerFlag {
                    // CRITICAL: short utterance (< prebufferMs) MUST start playing immediately before draining!
                    self.isStreamPrebufferingFlag = false
                    self.prebufferTargetSamples = 0
                    self.hasStartedStreamPlayerFlag = true
                    self.streamPlaybackStartedAtUptime = ProcessInfo.processInfo.systemUptime
                    self.cachedRenderedSamplesAnchor = 0
                    self.cachedRenderedAnchorUptime = 0
                    let activeRMS = self.outputRMSTracker.currentRMS(sampleRate: self.currentStreamSampleRate)
                    self.currentOutputRMS = activeRMS
                    let rate = max(1.0, self.currentStreamSampleRate)
                    let bufferedMs = Int((Double(self.totalScheduledSamplesInTurn) / rate * 1000.0).rounded())
                    return (false, 0, nil, self.currentTopology, self.aecEnabled, activeRMS, false, false, true, bufferedMs, activeRMS)
                }
                return (false, 0, nil, self.currentTopology, self.aecEnabled, self.currentOutputRMS, false, false, false, 0, 0.0)
            }
            if let reason = finishResult.staleReason {
                self.diagLogger.log(BargeInDiagRecord(
                    timestampEpochSec: Date().timeIntervalSince1970,
                    event: .staleDrop,
                    topology: finishResult.topology,
                    aecEnabled: finishResult.aec,
                    normRMS: 0.0,
                    outputRMS: finishResult.outputRMS,
                    effectiveThresh: 0.0,
                    noiseFloor: 0.0,
                    speechFrames: 0,
                    gen: gen,
                    playedMs: 0,
                    detail: reason
                ))
                return
            }
            if finishResult.shouldReleasePrebufferAndPlay {
                self.cancelPrebufferSafetyTimerOnAudioQueue()
                VoiceDiagnostics.log(
                    "stream_prebuffer_release",
                    fields: "gen=\(gen) reason=finish bufferedMs=\(finishResult.releasedBufferedMs)"
                )
                if !self.disableHardwareAudioGraph && self.engine.isRunning && !self.playerNode.isPlaying {
                    self.playerNode.play()
                }
                self.refreshPlaybackTimelineAnchorOnAudioQueue()
                if finishResult.releasedAmpRMS > 0 {
                    let ampCB = self.onAmplitudeUpdate
                    let rms = finishResult.releasedAmpRMS
                    Task { @MainActor in ampCB?(rms) }
                }
                return
            }
            if finishResult.done {
                self.cancelPrebufferSafetyTimerOnAudioQueue()
            }
            if finishResult.shouldDowngradeWatch {
                self.reconcileVPIOForLowPowerWatchOnAudioQueue()
            } else if finishResult.shouldStopIdleEngine && (self.engine.isRunning || self.hasTouchedInputNode || self.isPlayerAttached) {
                self.stopEngineOnAudioQueue()
            }
            if finishResult.done {
                self.emitPlaybackEnded(gen: gen, playedMs: finishResult.playedMs)
            }
        }
    }

    /// Hard stop (<50ms): immediately halts `playerNode` on `audioQueue`, flushes all queued PCM buffers,
    /// records `abortedPlaybackGen` to reject stale in-flight frames, and returns exact `playedMs`
    /// achieved before interruption.
    @discardableResult
    func stopStreamPlayback(reason: String = "barge_in", abortedGen: UInt64? = nil) -> Int {
        let stopState: (
            ignoredOlder: Bool,
            wasPlaying: Bool,
            playedMs: Int,
            gen: UInt64,
            stopNonce: UInt64,
            topology: AudioTopology,
            aec: Bool,
            outputRMS: Double
        ) = stateLock.withLock {
            if let explicitGen = abortedGen, explicitGen > 0,
               self.activePlaybackGen > 0, explicitGen < self.activePlaybackGen {
                if explicitGen > self.abortedPlaybackGen {
                    self.abortedPlaybackGen = explicitGen
                }
                return (
                    true, false, 0, explicitGen, self.playbackSessionNonce,
                    self.currentTopology, self.aecEnabled, self.currentOutputRMS
                )
            }
            let ms = self.computePlayedMsLocked()
            let playing = self.isStreamPlayingFlag
            let g = self.activePlaybackGen
            let effectiveAborted = max(g, abortedGen ?? 0)
            if effectiveAborted > self.abortedPlaybackGen {
                self.abortedPlaybackGen = effectiveAborted
            }
            self.playbackSessionNonce &+= 1
            let nonce = self.playbackSessionNonce
            self.isStreamPlayingFlag = false
            self.isStreamDraining = false
            self.isStreamPrebufferingFlag = false
            self.prebufferTargetSamples = 0
            self.hasStartedStreamPlayerFlag = false
            self.streamPlaybackStartedAtUptime = 0
            self.scheduledBuffersCount = 0
            self.currentOutputRMS = 0.0
            self.outputRMSTracker.reset()
            self.streamTailCarryByte = nil
            self.cachedRenderedSamplesAnchor = 0
            self.cachedRenderedAnchorUptime = 0
            self.isBargeInValidationInFlight = false
            self.needsBargeInDSPReset = true
            self.lastPlaybackEndUptime = ProcessInfo.processInfo.systemUptime
            return (
                false, playing, ms, g, nonce,
                self.currentTopology, self.aecEnabled, 0.0
            )
        }

        if stopState.ignoredOlder {
            diagLogger.log(BargeInDiagRecord(
                timestampEpochSec: Date().timeIntervalSince1970,
                event: .staleDrop,
                topology: stopState.topology,
                aecEnabled: stopState.aec,
                normRMS: 0.0,
                outputRMS: stopState.outputRMS,
                effectiveThresh: 0.0,
                noiseFloor: 0.0,
                speechFrames: 0,
                gen: stopState.gen,
                playedMs: 0,
                detail: "stop_older_gen"
            ))
            return 0
        }

        // Stop playerNode exclusively on audioQueue (guarded by nonce so a newer turn is never stopped)
        let stopNonce = stopState.stopNonce
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            let stillStopped = self.stateLock.withLock { self.playbackSessionNonce == stopNonce }
            if stillStopped {
                self.cancelPrebufferSafetyTimerOnAudioQueue()
                self.pendingTestBuffers.removeAll(keepingCapacity: false)
                if !self.disableHardwareAudioGraph && self.playerNode.isPlaying {
                    self.playerNode.stop()
                }
            }
            let keepAlive = self.stateLock.withLock { self.isDuplexSessionPinned || self.inputConsumer != nil || self.isStreamPlayingFlag }
            if !keepAlive && (self.engine.isRunning || self.hasTouchedInputNode || self.isPlayerAttached) {
                self.stopEngineOnAudioQueue()
            }
        }

        if stopState.wasPlaying {
            let stateCB = onStreamPlaybackStateChanged
            let ampCB = onAmplitudeUpdate
            let gen = stopState.gen
            Task { @MainActor in
                ampCB?(0.0)
                stateCB?(false, gen)
            }
        }
        _ = reason
        return stopState.playedMs
    }

    // MARK: - Single Audio Graph Construction & Topology-Adaptive AEC

    private func ensureGraphRunningOnAudioQueue(needInputTap: Bool) -> Result<Void, Error> {
        if disableHardwareAudioGraph {
            let snap = stateLock.withLock {
                (
                    topology: self.currentTopology,
                    guardState: self.micGuardState,
                    playbackActive: self.isStreamPlayingFlag || self.isExternalPlaybackActiveFlag,
                    captureNeeded: self.isDuplexSessionPinned || self.inputConsumer != nil,
                    hook: self._vpioTransitionHookForTesting
                )
            }
            if needInputTap {
                stateLock.withLock {
                    self.isTapInstalled = true
                }
            }
            if let hook = snap.hook {
                let wantAEC = Self.shouldEnableVPIO(
                    topology: snap.topology,
                    micGuardState: snap.guardState,
                    isPlaybackActive: snap.playbackActive,
                    isInputCaptureNeeded: needInputTap || snap.captureNeeded
                )
                let changed = stateLock.withLock { () -> Bool in
                    guard self.lastTestingVPIOState != wantAEC else { return false }
                    self.lastTestingVPIOState = wantAEC
                    self.aecEnabled = wantAEC
                    return true
                }
                if changed {
                    hook(wantAEC)
                }
            }
            return .success(())
        }

        let detectedTopology = Self.queryCurrentAudioTopology()
        let (guardState, playbackActive, captureNeeded) = stateLock.withLock {
            (
                self.micGuardState,
                self.isStreamPlayingFlag || self.isExternalPlaybackActiveFlag,
                self.isDuplexSessionPinned || self.inputConsumer != nil
            )
        }
        let wantAEC = Self.shouldEnableVPIO(
            topology: detectedTopology,
            micGuardState: guardState,
            isPlaybackActive: playbackActive,
            isInputCaptureNeeded: needInputTap || captureNeeded
        )

        let hardwareTopologyChanged = stateLock.withLock { () -> Bool in
            let changed = (self.currentTopology != detectedTopology)
            self.currentTopology = detectedTopology
            return changed
        }

        // CRITICAL (Bluetooth A2DP / CoreAudio isolation):
        // Once an `AVAudioEngine` instance has touched `inputNode`, CoreAudio permanently binds it
        // to a bidirectional `CADefaultDeviceAggregate` (audio-in + audio-out). If we only need pure
        // speaker playback (e.g. background task reports when continuous chat is OFF), discard the
        // input-tainted engine and rebuild a clean output-only `AVAudioEngine` so Bluetooth headsets
        // are NEVER forced into 16kHz mono HFP/SCO call mode.
        let needInputHardware = needInputTap || captureNeeded
        if !needInputHardware && hasTouchedInputNode {
            teardownEngineOnAudioQueue(rebuildClean: true)
        }

        let shouldAccessInputNode = needInputHardware || hasTouchedInputNode
        var actualAEC = false
        var needVPIOToggle = false
        if shouldAccessInputNode {
            hasTouchedInputNode = true
            actualAEC = engine.inputNode.isVoiceProcessingEnabled
            needVPIOToggle = (actualAEC != wantAEC)
        }

        if (hardwareTopologyChanged || needVPIOToggle) && engine.isRunning {
            if isTapInstalled {
                engine.inputNode.removeTap(onBus: 0)
                isTapInstalled = false
            }
            if playerNode.isPlaying {
                playerNode.stop()
            }
            engine.stop()
            bargeInFrameAccum.removeAll(keepingCapacity: false)
            bargeInConverter.releaseResources()
            stateLock.withLock { self.needsBargeInDSPReset = true }
        }

        // Attach playerNode once
        if !isPlayerAttached {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: playbackFormat)
            isPlayerAttached = true
        }

        // Topology-adaptive & low-power-aware VoiceProcessingIO guard:
        // ONLY enable VPIO when built-in speaker + built-in mic are co-located AND either active
        // capture or playback is running. Disable in silent lowPowerWatch (eliminates idle
        // BNNSGraphContextExecute_v2 neural AEC CPU burn) and on Bluetooth AirPods / wired / heterogeneous setups!
        if needVPIOToggle {
            let inputNode = engine.inputNode
            if isTapInstalled {
                inputNode.removeTap(onBus: 0)
                isTapInstalled = false
            }
            if engine.isRunning {
                engine.stop()
            }
            lastSelfVPIOToggleUptime = ProcessInfo.processInfo.systemUptime
            do {
                try inputNode.setVoiceProcessingEnabled(wantAEC)
                actualAEC = inputNode.isVoiceProcessingEnabled
            } catch {
                actualAEC = inputNode.isVoiceProcessingEnabled
            }
            lastSelfVPIOToggleUptime = ProcessInfo.processInfo.systemUptime
            if isPlayerAttached && engine.outputConnectionPoints(for: playerNode, outputBus: 0).isEmpty {
                engine.connect(playerNode, to: engine.mainMixerNode, format: playbackFormat)
            }
            VoiceDiagnostics.log(
                "vpio_mode",
                fields: "want=\(wantAEC) actual=\(actualAEC) topology=\(detectedTopology.rawValue) guard=\(guardState.rawValue) playback=\(playbackActive)"
            )
        }

        if actualAEC {
            if #available(macOS 14.0, *) {
                let duckConfig = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                    enableAdvancedDucking: false,
                    duckingLevel: .min
                )
                engine.inputNode.voiceProcessingOtherAudioDuckingConfiguration = duckConfig
            }
        }

        stateLock.withLock {
            self.aecEnabled = actualAEC
        }

        if hardwareTopologyChanged {
            let activeGen = stateLock.withLock { self.activePlaybackGen }
            let playedMs = stateLock.withLock { self.computePlayedMsLocked() }
            diagLogger.log(BargeInDiagRecord(
                timestampEpochSec: Date().timeIntervalSince1970,
                event: .topologyChange,
                topology: detectedTopology,
                aecEnabled: actualAEC,
                normRMS: 0.0,
                outputRMS: 0.0,
                effectiveThresh: bargeInTuning.baseThreshold(
                    topology: detectedTopology,
                    aecEnabled: actualAEC,
                    outputRMS: 0.0
                ),
                noiseFloor: BargeInFrameEvaluator.initialNoiseFloorLinear,
                speechFrames: 0,
                gen: activeGen,
                playedMs: playedMs,
                detail: nil
            ))
            let topoCB = onTopologyChanged
            Task { @MainActor in
                topoCB?(detectedTopology, actualAEC)
            }
        }

        // Install single input tap if needed and not yet installed
        if needInputTap && !isTapInstalled {
            hasTouchedInputNode = true
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
                return .failure(NSError(domain: "AgyPet.Voice", code: -2, userInfo: [NSLocalizedDescriptionKey: "未检测到可用麦克风输入设备"]))
            }
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
                self?.handleAudioTapBuffer(buffer)
            }
            isTapInstalled = true
        }

        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                if isTapInstalled {
                    engine.inputNode.removeTap(onBus: 0)
                    isTapInstalled = false
                }
                return .failure(error)
            }
            if needVPIOToggle {
                lastSelfVPIOToggleUptime = ProcessInfo.processInfo.systemUptime
            }
        }

        return .success(())
    }

    /// Safely downgrades the audio graph to non-VPIO low-power watch while keeping the
    /// lightweight input tap armed for instant wake-on-speech.
    private func reconcileVPIOForLowPowerWatchOnAudioQueue() {
        let shouldDowngrade = stateLock.withLock {
            self.micGuardState == .lowPowerWatch
                && self.isDuplexSessionPinned
                && !self.isScreenLocked
                && !self.isStreamPlayingFlag
                && !self.isExternalPlaybackActiveFlag
        }
        guard shouldDowngrade else { return }
        _ = ensureGraphRunningOnAudioQueue(needInputTap: true)
    }

    private func rebindConfigChangeObserverOnAudioQueue() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        guard !disableHardwareAudioGraph, !stateLock.withLock({ self.isShutDown }) else { return }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleGraphRebuildAfterRouteChange()
        }
    }

    /// Fully tears down the active `AVAudioEngine` + `AVAudioPlayerNode` so macOS CoreAudio
    /// immediately destroys any `CADefaultDeviceAggregate` and releases all `audio-in`/`audio-out`
    /// hardware assertions. When `rebuildClean` is true, installs a brand-new output-only engine
    /// that has never touched `inputNode`.
    private func teardownEngineOnAudioQueue(rebuildClean: Bool) {
        if isTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            isTapInstalled = false
        }
        if playerNode.isPlaying {
            playerNode.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
        if hasTouchedInputNode && engine.inputNode.isVoiceProcessingEnabled {
            lastSelfVPIOToggleUptime = ProcessInfo.processInfo.systemUptime
            try? engine.inputNode.setVoiceProcessingEnabled(false)
        }
        engine.reset()
        isPlayerAttached = false
        hasTouchedInputNode = false
        if rebuildClean {
            engine = AVAudioEngine()
            playerNode = AVAudioPlayerNode()
            rebindConfigChangeObserverOnAudioQueue()
        } else if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
    }

    private func stopEngineOnAudioQueue() {
        cancelPrebufferSafetyTimerOnAudioQueue()
        if disableHardwareAudioGraph {
            bargeInFrameAccum.removeAll(keepingCapacity: false)
            bargeInConverter.releaseResources()
            stateLock.withLock {
                self.isTapInstalled = false
                self.hasTouchedInputNode = false
                self.needsBargeInDSPReset = true
                self.cachedRenderedSamplesAnchor = 0
                self.cachedRenderedAnchorUptime = 0
            }
            return
        }
        // Destroy & recreate a clean output-only `AVAudioEngine` on idle teardown so CoreAudio
        // completely drops `CADefaultDeviceAggregate` (`audio-in` + `audio-out`) rather than
        // keeping the mic/output device asserted when the pet is idle or only playing reports later.
        teardownEngineOnAudioQueue(rebuildClean: true)
        bargeInFrameAccum.removeAll(keepingCapacity: false)
        bargeInConverter.releaseResources()
        clearBargeInRing(releaseStorage: true)
        stateLock.withLock {
            self.aecEnabled = false
            self.needsBargeInDSPReset = true
            self.cachedRenderedSamplesAnchor = 0
            self.cachedRenderedAnchorUptime = 0
        }
    }

    // MARK: - Full-Duplex Input Tap (Consumer Forwarding + Barge-In Detector + Low-Power Watch)

    /// Feeds a synthetic PCM buffer directly into the audio tap pipeline (for deterministic unit tests
    /// without requiring CoreAudio microphone hardware).
    func processTapBufferForTesting(
        _ buffer: AVAudioPCMBuffer,
        topology: AudioTopology? = nil,
        aecEnabled: Bool? = nil
    ) {
        if topology != nil || aecEnabled != nil {
            stateLock.withLock {
                if let topo = topology { self.currentTopology = topo }
                if let aec = aecEnabled { self.aecEnabled = aec }
            }
        }
        handleAudioTapBuffer(buffer)
    }

    private func handleAudioTapBuffer(_ buffer: AVAudioPCMBuffer) {
        let snapshot: (
            consumer: (@Sendable (AVAudioPCMBuffer) -> Void)?,
            playing: Bool,
            externalPlaying: Bool,
            duplexPinned: Bool,
            turnProcessing: Bool,
            guardState: MicGuardState,
            topology: AudioTopology,
            aecEnabled: Bool,
            outputRMS: Double,
            gen: UInt64,
            playedMs: Int,
            alreadyTriggered: Bool,
            thinkingAlreadyTriggered: Bool,
            speakerLockActive: Bool,
            shouldResetDSP: Bool,
            extVAD: ExternalVADProcessor?
        ) = stateLock.withLock {
            let resetDSP = self.needsBargeInDSPReset
            if resetDSP {
                self.needsBargeInDSPReset = false
            }
            let playedMs = self.isStreamPlayingFlag ? self.computePlayedMsLocked() : 0
            let effectiveGen: UInt64 = self.isStreamPlayingFlag ? self.activePlaybackGen : 0
            return (
                self.inputConsumer,
                self.isStreamPlayingFlag,
                self.isExternalPlaybackActiveFlag,
                self.isDuplexSessionPinned,
                self.isTurnProcessingFlag,
                self.micGuardState,
                self.currentTopology,
                self.aecEnabled,
                self.effectiveOutputRMSLocked(),
                effectiveGen,
                playedMs,
                self.bargeInTriggeredForCurrentGen,
                self.thinkingWatchTriggeredForCurrentTurn,
                self._isSpeakerLockValidationActive,
                resetDSP,
                self._externalVAD
            )
        }

        if snapshot.shouldResetDSP {
            bargeInFrameAccum.removeAll(keepingCapacity: true)
            bargeInConverter.reset()
            bargeInEvaluator.resetCounters()
            clearBargeInRing(releaseStorage: false)
            lowPowerWatchSpeechFrames = 0
            lowPowerWatchCalibFrames = 0
            thinkingWatchSpeechFrames = 0
            thinkingWatchGapFrames = 0
        }

        // 1. Forward raw buffer to active VoiceRecognizer consumer ONLY when neither streaming PCM nor external legacy audio is playing
        if let consumer = snapshot.consumer, snapshot.guardState == .active, !snapshot.playing, !snapshot.externalPlaying {
            consumer(buffer)
        }

        // 2. Periodic playback progress callback (~250ms) during active streaming
        if snapshot.playing {
            let now = ProcessInfo.processInfo.systemUptime
            let progressInfo: (emit: Bool, playedMs: Int) = stateLock.withLock {
                if now - self.lastProgressEmitUptime >= 0.25 {
                    self.lastProgressEmitUptime = now
                    return (true, self.computePlayedMsLocked())
                }
                return (false, 0)
            }
            if progressInfo.emit {
                // Keep timeline anchor fresh exclusively on audioQueue without touching playerNode from tap thread
                audioQueue.async { [weak self] in
                    self?.refreshPlaybackTimelineAnchorOnAudioQueue()
                }
                let progCB = onPlaybackProgress
                Task { @MainActor in
                    progCB?(progressInfo.playedMs, snapshot.gen)
                }
            }
        }

        // 3. Run lightweight 16kHz frame VAD for:
        //    (a) full-duplex barge-in during stream playback or pinned external AudioManager playback,
        //    (b) `.thinking` supplemental-speech watch (zero-drop pre-roll + instant locked-speaker abort),
        //    (c) low-power watch wake-on-speech after 45s idle silence.
        //    When playback is quiet/inactive, passively adapt ambient noise floor (strictly frozen during playback).
        let needBargeIn = (snapshot.playing || (snapshot.externalPlaying && snapshot.duplexPinned)) && !snapshot.alreadyTriggered
        let isExternalPlaybackOnly = !snapshot.playing && snapshot.externalPlaying
        let needThinkingWatch = snapshot.turnProcessing
            && snapshot.duplexPinned
            && snapshot.consumer == nil
            && !snapshot.playing
            && !snapshot.externalPlaying
            && snapshot.guardState == .active
            && !snapshot.thinkingAlreadyTriggered
        let needLowPowerWatch = (snapshot.guardState == .lowPowerWatch) && !snapshot.playing && !snapshot.externalPlaying
        guard needBargeIn || needThinkingWatch || needLowPowerWatch else {
            if !snapshot.playing && !snapshot.externalPlaying {
                if let ambientRMS = Self.estimatePrimaryChannelLinearRMS(buffer) {
                    bargeInEvaluator.updateAmbientNoiseFloor(linearRMS: ambientRMS, playbackActive: false)
                }
            }
            if !bargeInFrameAccum.isEmpty {
                bargeInFrameAccum.removeAll(keepingCapacity: true)
                bargeInConverter.reset()
            }
            return
        }

        let pcm16 = bargeInConverter.convertTo16kMonoPCM16(buffer)
        guard !pcm16.isEmpty else { return }

        if needBargeIn || needThinkingWatch || needLowPowerWatch {
            appendBargeInRingSamples(pcm16)
        }

        bargeInFrameAccum.append(contentsOf: pcm16)
        let frameSize = FrameVADTrimmer.frameSamples // 320 samples = 20ms
        var offset = 0
        var bargeInFired = false
        while bargeInFrameAccum.count - offset >= frameSize {
            let frame = Array(bargeInFrameAccum[offset..<(offset + frameSize)])
            offset += frameSize
            if evaluateVADFrame(
                frame,
                forBargeIn: needBargeIn,
                isExternalPlaybackOnly: isExternalPlaybackOnly,
                forThinkingWatch: needThinkingWatch,
                forLowPowerWatch: needLowPowerWatch,
                speakerLockActive: snapshot.speakerLockActive,
                topology: snapshot.topology,
                aecEnabled: snapshot.aecEnabled,
                outputRMS: snapshot.outputRMS,
                activeGen: snapshot.gen,
                playedMs: snapshot.playedMs,
                extVAD: snapshot.extVAD
            ) {
                bargeInFired = true
                break
            }
        }
        if bargeInFired {
            bargeInFrameAccum.removeAll(keepingCapacity: true)
            bargeInConverter.reset()
        } else if offset > 0 {
            bargeInFrameAccum.removeFirst(offset)
        }
    }

    /// Lightweight, lock-free, allocation-free primary-channel RMS probe for quiet ambient noise-floor tracking.
    private static func estimatePrimaryChannelLinearRMS(_ buffer: AVAudioPCMBuffer) -> Float? {
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0, let floatData = buffer.floatChannelData else { return nil }
        let channels = Int(buffer.format.channelCount)
        guard channels > 0 else { return nil }
        let strideStep = buffer.format.isInterleaved ? channels : 1
        let ptr = floatData[0]
        var sumSq: Float = 0
        var idx = 0
        for _ in 0..<frameCount {
            let s = ptr[idx]
            sumSq += s * s
            idx += strideStep
        }
        return sqrt(sumSq / Float(frameCount))
    }

    /// Returns true if barge-in or thinking-supplement triggered on this frame so remaining frames in the buffer are discarded.
    @discardableResult
    private func evaluateVADFrame(
        _ frame: [Int16],
        forBargeIn: Bool,
        isExternalPlaybackOnly: Bool,
        forThinkingWatch: Bool,
        forLowPowerWatch: Bool,
        speakerLockActive: Bool,
        topology: AudioTopology,
        aecEnabled: Bool,
        outputRMS: Double,
        activeGen: UInt64,
        playedMs: Int,
        extVAD: ExternalVADProcessor?
    ) -> Bool {
        var sumSq: Float = 0
        var zc = 0
        var prev = frame[0]
        let invScale: Float = 1.0 / 32768.0
        for i in 0..<frame.count {
            let cur = frame[i]
            let f = Float(cur) * invScale
            sumSq += f * f
            if i > 0 && ((cur >= 0 && prev < 0) || (cur < 0 && prev >= 0)) {
                zc += 1
            }
            prev = cur
        }
        let linearRMS = sqrt(sumSq / Float(frame.count))
        let zcr = Float(zc) / Float(frame.count)

        let extSpeechProb: Float? = extVAD.map { vad in
            frame.withUnsafeBufferPointer { ptr in
                vad.process(pcm16Frame: ptr, sampleRate: FrameVADTrimmer.sampleRate)
            }
        }

        if forBargeIn {
            let reqFrames = speakerLockActive
                ? bargeInTuning.requiredSpeechFramesWithSpeakerLock
                : bargeInTuning.requiredSpeechFrames
            let decision = bargeInEvaluator.evaluateBargeInFrame(
                linearRMS: linearRMS,
                zcr: zcr,
                extSpeechProb: extSpeechProb,
                topology: topology,
                aecEnabled: aecEnabled,
                outputRMS: outputRMS,
                tuning: bargeInTuning,
                requiredFramesOverride: reqFrames
            )

            // Throttled (~500ms) non-blocking diagnostic telemetry during active playback
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if nowUptime - lastBargeInDiagLogUptime >= 0.5 {
                lastBargeInDiagLogUptime = nowUptime
                diagLogger.log(BargeInDiagRecord(
                    timestampEpochSec: Date().timeIntervalSince1970,
                    event: .vadTick,
                    topology: topology,
                    aecEnabled: aecEnabled,
                    normRMS: decision.normRMS,
                    outputRMS: outputRMS,
                    effectiveThresh: decision.effectiveThreshold,
                    noiseFloor: decision.noiseFloorLinear,
                    speechFrames: decision.speechFrames,
                    gen: activeGen,
                    playedMs: playedMs,
                    detail: isExternalPlaybackOnly ? "external_playback" : nil
                ))
            }

            if decision.triggered {
                bargeInEvaluator.resetCounters()

                let validatorInfo: (
                    canTrigger: Bool,
                    detailedValidator: (@Sendable (_ pcm16Data: Data) async -> BargeInValidationOutcome)?,
                    boolValidator: (@Sendable (_ pcm16Data: Data) async -> Bool)?,
                    token: BargeInValidationToken,
                    alreadyValidating: Bool
                ) = stateLock.withLock {
                    let streamActive = self.isStreamPlayingFlag
                    let externalActive = self.isExternalPlaybackActiveFlag && self.isDuplexSessionPinned
                    let token = BargeInValidationToken(
                        streamNonce: self.playbackSessionNonce,
                        externalNonce: self.externalPlaybackSessionNonce,
                        forExternalOnly: !streamActive && externalActive
                    )
                    guard (streamActive || externalActive), !self.bargeInTriggeredForCurrentGen else {
                        return (false, nil, nil, token, true)
                    }
                    let dv = self._detailedBargeInValidator
                    let bv = self._bargeInValidator
                    if dv != nil || bv != nil {
                        if self.isBargeInValidationInFlight {
                            return (true, dv, bv, token, true)
                        }
                        if !self.disableHardwareAudioGraph && nowUptime < self.bargeInRejectCooldownUntilUptime {
                            return (true, dv, bv, token, true)
                        }
                        self.isBargeInValidationInFlight = true
                        return (true, dv, bv, token, false)
                    }
                    return (true, nil, nil, token, false)
                }

                guard validatorInfo.canTrigger else { return false }

                if validatorInfo.detailedValidator != nil || validatorInfo.boolValidator != nil {
                    guard !validatorInfo.alreadyValidating else { return false }

                    let expectedToken = validatorInfo.token
                    if let pcmData = snapshotRecentBargeInPCM16(maxSeconds: 1.0), !pcmData.isEmpty {
                        let resolvedValidator: @Sendable (Data) async -> BargeInValidationOutcome
                        if let dv = validatorInfo.detailedValidator {
                            resolvedValidator = dv
                        } else if let bv = validatorInfo.boolValidator {
                            resolvedValidator = { data in
                                (await bv(data)) ? .allowed : .rejectedMismatch
                            }
                        } else {
                            resolvedValidator = { _ in .allowed }
                        }
                        let failOpen = !speakerLockActive
                        Task.detached(priority: .userInitiated) { [weak self] in
                            let outcome = await Self.runDetailedBargeInValidatorWithTimeout(
                                pcm16Data: pcmData,
                                timeoutNs: 550_000_000,
                                failOpenOnTimeout: failOpen,
                                validator: resolvedValidator
                            )
                            guard let self = self else { return }
                            self.completeAsyncBargeInValidation(
                                outcome: outcome,
                                expectedToken: expectedToken,
                                activeGen: activeGen,
                                topology: topology,
                                aecEnabled: aecEnabled,
                                outputRMS: outputRMS,
                                decision: decision
                            )
                        }
                        return false
                    } else {
                        stateLock.withLock { self.isBargeInValidationInFlight = false }
                    }
                }

                lastBargeInDiagLogUptime = nowUptime
                return commitBargeInStop(
                    expectedToken: nil,
                    activeGen: activeGen,
                    topology: topology,
                    aecEnabled: aecEnabled,
                    outputRMS: outputRMS,
                    decision: decision
                )
            }
        } else if forThinkingWatch {
            // Hardened quiet-room speech watch while `.thinking`:
            // - Raised RMS threshold to reject low-energy room noise/TV/keystrokes.
            // - Stricter threshold & duration when speaker lock is NOT firmly `locked`
            //   so unlocked/provisional/guest turns are never aborted by ambient sound.
            let normRMS = min(1.0, Double(max(0, linearRMS) * 8.5))
            let zcrSpeechBand = (zcr >= 0.01 && zcr <= 0.45)
            let adaptiveFloorNorm = Double(max(0.0, bargeInEvaluator.noiseFloorLinear) * 8.5)
            let quietThresh: Double
            if speakerLockActive {
                quietThresh = max(0.12, adaptiveFloorNorm * 2.6 + 0.045)
            } else {
                quietThresh = max(0.18, adaptiveFloorNorm * 3.0 + 0.065)
            }

            let isVoiceFrame: Bool
            if let prob = extSpeechProb {
                isVoiceFrame = (prob >= 0.58) && (normRMS >= quietThresh * 0.75)
            } else {
                isVoiceFrame = (normRMS >= quietThresh) && zcrSpeechBand
            }

            if isVoiceFrame {
                thinkingWatchSpeechFrames += 1
                thinkingWatchGapFrames = 0
            } else {
                bargeInEvaluator.updateAmbientNoiseFloor(linearRMS: linearRMS, playbackActive: false)
                if thinkingWatchSpeechFrames > 0 {
                    thinkingWatchGapFrames += 1
                    if thinkingWatchGapFrames > bargeInTuning.maxGapFrames {
                        thinkingWatchSpeechFrames = 0
                        thinkingWatchGapFrames = 0
                    }
                }
            }

            let validatorSnap: (
                hasValidator: Bool,
                detailedValidator: (@Sendable (_ pcm16Data: Data) async -> BargeInValidationOutcome)?,
                boolValidator: (@Sendable (_ pcm16Data: Data) async -> Bool)?,
                nonce: UInt64,
                canFire: Bool
            ) = stateLock.withLock {
                let dv = self._detailedBargeInValidator
                let bv = self._bargeInValidator
                let hasVal = (dv != nil || bv != nil)
                let stillThinking = self.isTurnProcessingFlag
                    && self.isDuplexSessionPinned
                    && self.inputConsumer == nil
                    && !self.isStreamPlayingFlag
                    && !self.isExternalPlaybackActiveFlag
                    && !self.thinkingWatchTriggeredForCurrentTurn
                return (hasVal, dv, bv, self.thinkingWatchNonce, stillThinking)
            }
            guard validatorSnap.canFire else { return false }

            // Require sustained speech (>= 380ms locked, >= 440ms when unlocked) before interrupting `.thinking`
            let reqFrames = speakerLockActive
                ? bargeInTuning.requiredThinkingSupplementFrames
                : max(bargeInTuning.requiredThinkingSupplementFrames, 22)
            guard thinkingWatchSpeechFrames >= reqFrames else { return false }

            thinkingWatchSpeechFrames = 0
            thinkingWatchGapFrames = 0

            let nowUptime = ProcessInfo.processInfo.systemUptime
            if validatorSnap.hasValidator {
                let claimed = stateLock.withLock { () -> Bool in
                    guard self.isTurnProcessingFlag,
                          self.thinkingWatchNonce == validatorSnap.nonce,
                          !self.thinkingWatchTriggeredForCurrentTurn,
                          !self.isThinkingValidationInFlight else {
                        return false
                    }
                    if !self.disableHardwareAudioGraph && nowUptime < self.thinkingRejectCooldownUntilUptime {
                        return false
                    }
                    self.isThinkingValidationInFlight = true
                    return true
                }
                guard claimed else { return false }

                guard let probePCM = snapshotRecentBargeInPCM16(maxSeconds: 1.2), !probePCM.isEmpty else {
                    stateLock.withLock { self.isThinkingValidationInFlight = false }
                    return false
                }
                let resolvedValidator: @Sendable (Data) async -> BargeInValidationOutcome
                if let dv = validatorSnap.detailedValidator {
                    resolvedValidator = dv
                } else if let bv = validatorSnap.boolValidator {
                    resolvedValidator = { data in
                        (await bv(data)) ? .allowed : .rejectedMismatch
                    }
                } else {
                    resolvedValidator = { _ in .allowed }
                }
                // Always fail-closed on probe timeout during `.thinking`: let the ongoing answer finish
                // rather than cancelling it on an unverified noise burst.
                let expectedNonce = validatorSnap.nonce
                Task.detached(priority: .userInitiated) { [weak self] in
                    let outcome = await Self.runDetailedBargeInValidatorWithTimeout(
                        pcm16Data: probePCM,
                        timeoutNs: 550_000_000,
                        failOpenOnTimeout: false,
                        validator: resolvedValidator
                    )
                    guard let self = self else { return }
                    self.completeAsyncThinkingSupplementValidation(
                        outcome: outcome,
                        expectedNonce: expectedNonce
                    )
                }
                return false
            }

            return commitThinkingSupplementTrigger(expectedNonce: validatorSnap.nonce)
        } else if forLowPowerWatch {
            let zcrSpeechBand = (zcr >= 0.01 && zcr <= 0.45)
            // Hardened thresholds & noise-floor margin for low-power watch so keyboard/mouse clicks,
            // fan hum, and distant room sounds cannot wake VPIO or keep 90s auto-hibernate alive.
            let minFloor: Float = aecEnabled ? 0.0025 : 0.0006
            let maxFloor: Float = aecEnabled ? 0.05 : 0.025
            let baseMinThreshold: Float = aecEnabled ? 0.022 : 0.0095
            let marginThreshold: Float = aecEnabled ? 0.012 : 0.0045
            let immediateCalibSpeech: Float = aecEnabled ? 0.055 : 0.020

            // Brief ~100ms (5 frames) calibration after VPIO teardown; loud immediate onset still counts!
            if lowPowerWatchCalibFrames < 5 {
                lowPowerWatchCalibFrames += 1
                if linearRMS >= immediateCalibSpeech && zcrSpeechBand {
                    lowPowerWatchSpeechFrames += 1
                } else {
                    let clamped = min(maxFloor, max(minFloor, linearRMS))
                    if lowPowerWatchCalibFrames == 1 {
                        lowPowerWatchNoiseFloor = clamped
                    } else if linearRMS <= lowPowerWatchNoiseFloor * 1.5 {
                        lowPowerWatchNoiseFloor = max(minFloor, min(maxFloor, lowPowerWatchNoiseFloor * 0.72 + linearRMS * 0.28))
                    }
                    lowPowerWatchSpeechFrames = 0
                }
                return false
            }

            let dynLinearThreshold = max(baseMinThreshold, min(Float(0.10), lowPowerWatchNoiseFloor * 2.8 + marginThreshold))
            let isVoiceFrame: Bool
            if let prob = extSpeechProb {
                isVoiceFrame = prob >= 0.55 && linearRMS >= baseMinThreshold * 0.75
            } else {
                isVoiceFrame = (linearRMS >= dynLinearThreshold) && zcrSpeechBand
            }
            if isVoiceFrame {
                lowPowerWatchSpeechFrames += 1
                if lowPowerWatchSpeechFrames >= Self.lowPowerWatchRequiredSpeechFrames { // 200ms sustained speech wakes low-power watch
                    lowPowerWatchSpeechFrames = 0
                    VoiceDiagnostics.log(
                        "watch_wake",
                        fields: String(
                            format: "rms=%.4f floor=%.4f thresh=%.4f aec=%@",
                            linearRMS,
                            lowPowerWatchNoiseFloor,
                            dynLinearThreshold,
                            aecEnabled ? "true" : "false"
                        )
                    )
                    capturePendingSeedPCM16(maxSeconds: 0.65)
                    // CRITICAL: preserveIdleClock: true so a false noise wake NEVER resets the 90s auto-hibernate clock!
                    noteUserSpeechActivity(preserveIdleClock: true)
                    let wakeCB = onWatchSpeechDetected
                    Task { @MainActor in
                        wakeCB?()
                    }
                }
            } else {
                lowPowerWatchNoiseFloor = max(minFloor, min(maxFloor, lowPowerWatchNoiseFloor * 0.90 + linearRMS * 0.10))
                lowPowerWatchSpeechFrames = 0
                bargeInEvaluator.updateAmbientNoiseFloor(linearRMS: linearRMS, playbackActive: false)
                let nowUptime = ProcessInfo.processInfo.systemUptime
                if nowUptime - lastLowPowerWatchLogUptime >= 5.0 {
                    lastLowPowerWatchLogUptime = nowUptime
                    VoiceDiagnostics.log(
                        "watch_idle",
                        fields: String(
                            format: "rms=%.4f floor=%.4f thresh=%.4f aec=%@",
                            linearRMS,
                            lowPowerWatchNoiseFloor,
                            dynLinearThreshold,
                            aecEnabled ? "true" : "false"
                        )
                    )
                }
            }
        }
        return false
    }

    private final class BargeInOutcomeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var settled = false
        private let continuation: CheckedContinuation<BargeInValidationOutcome, Never>

        init(continuation: CheckedContinuation<BargeInValidationOutcome, Never>) {
            self.continuation = continuation
        }

        func finish(_ value: BargeInValidationOutcome) {
            let shouldResume = lock.withLock { () -> Bool in
                guard !settled else { return false }
                settled = true
                return true
            }
            if shouldResume {
                continuation.resume(returning: value)
            }
        }
    }

    /// Races the async speaker-gate validator against a strict timeout.
    /// Fail-closed when speaker lock is active so transient TTS load never lets background voices break through;
    /// fail-open when speaker lock is inactive so the user can always interrupt cleanly.
    private static func runDetailedBargeInValidatorWithTimeout(
        pcm16Data: Data,
        timeoutNs: UInt64,
        failOpenOnTimeout: Bool,
        validator: @escaping @Sendable (_ pcm16Data: Data) async -> BargeInValidationOutcome
    ) async -> BargeInValidationOutcome {
        return await withCheckedContinuation { (cont: CheckedContinuation<BargeInValidationOutcome, Never>) in
            let gate = BargeInOutcomeGate(continuation: cont)
            let validatorTask = Task.detached(priority: .userInitiated) {
                let result = await validator(pcm16Data)
                gate.finish(result)
            }
            Task.detached(priority: .userInitiated) {
                try? await Task.sleep(nanoseconds: timeoutNs)
                validatorTask.cancel()
                gate.finish(failOpenOnTimeout ? .allowed : .rejectedMismatch)
            }
        }
    }

    private func completeAsyncThinkingSupplementValidation(
        outcome: BargeInValidationOutcome,
        expectedNonce: UInt64
    ) {
        if outcome != .allowed {
            let cooldownSec: TimeInterval = (outcome == .rejectedInsufficientSpeech) ? 0.12 : 0.65
            stateLock.withLock {
                self.isThinkingValidationInFlight = false
                if !self.disableHardwareAudioGraph {
                    self.thinkingRejectCooldownUntilUptime = ProcessInfo.processInfo.systemUptime + cooldownSec
                }
            }
            return
        }
        _ = commitThinkingSupplementTrigger(expectedNonce: expectedNonce)
    }

    @discardableResult
    private func commitThinkingSupplementTrigger(expectedNonce: UInt64) -> Bool {
        let shouldFire: Bool = stateLock.withLock {
            self.isThinkingValidationInFlight = false
            guard self.isTurnProcessingFlag,
                  self.isDuplexSessionPinned,
                  self.inputConsumer == nil,
                  !self.isStreamPlayingFlag,
                  !self.isExternalPlaybackActiveFlag,
                  self.thinkingWatchNonce == expectedNonce,
                  !self.thinkingWatchTriggeredForCurrentTurn else {
                return false
            }
            self.thinkingWatchTriggeredForCurrentTurn = true
            self.needsBargeInDSPReset = true
            self.lastUserSpeechUptime = ProcessInfo.processInfo.systemUptime
            return true
        }
        guard shouldFire else { return false }

        // Capture up to 2.2s of pre-rolled 16kHz PCM16 so the entire supplemental utterance
        // (including syllables spoken before and during the async speaker probe) is preserved.
        let seed = snapshotRecentBargeInPCM16(maxSeconds: 2.2)
        let cb = onThinkingSupplementDetected
        Task { @MainActor in
            cb?(seed)
        }
        return true
    }

    private func completeAsyncBargeInValidation(
        outcome: BargeInValidationOutcome,
        expectedToken: BargeInValidationToken,
        activeGen: UInt64,
        topology: AudioTopology,
        aecEnabled: Bool,
        outputRMS: Double,
        decision: BargeInFrameDecision
    ) {
        if outcome != .allowed {
            // Only apply the full 650ms cooldown on confirmed speaker mismatch; give `insufficient_speech`
            // a brief 120ms retry window so genuine interruptions are never penalized.
            let cooldownSec: TimeInterval = (outcome == .rejectedInsufficientSpeech) ? 0.12 : 0.65
            let snap = stateLock.withLock { () -> (playedMs: Int, gen: UInt64) in
                self.isBargeInValidationInFlight = false
                if !self.disableHardwareAudioGraph {
                    self.bargeInRejectCooldownUntilUptime = ProcessInfo.processInfo.systemUptime + cooldownSec
                }
                let ms = self.isStreamPlayingFlag ? self.computePlayedMsLocked() : 0
                let effectiveGen = expectedToken.forExternalOnly ? activeGen : max(self.activePlaybackGen, activeGen)
                return (ms, effectiveGen)
            }
            diagLogger.log(BargeInDiagRecord(
                timestampEpochSec: Date().timeIntervalSince1970,
                event: .bargeInRejected,
                topology: topology,
                aecEnabled: aecEnabled,
                normRMS: decision.normRMS,
                outputRMS: outputRMS,
                effectiveThresh: decision.effectiveThreshold,
                noiseFloor: decision.noiseFloorLinear,
                speechFrames: decision.speechFrames,
                gen: snap.gen,
                playedMs: snap.playedMs,
                detail: (outcome == .rejectedInsufficientSpeech) ? "insufficient_speech" : "speaker_gate_rejected"
            ))
            return
        }
        _ = commitBargeInStop(
            expectedToken: expectedToken,
            activeGen: activeGen,
            topology: topology,
            aecEnabled: aecEnabled,
            outputRMS: outputRMS,
            decision: decision
        )
    }

    @discardableResult
    private func commitBargeInStop(
        expectedToken: BargeInValidationToken?,
        activeGen: UInt64,
        topology: AudioTopology,
        aecEnabled: Bool,
        outputRMS: Double,
        decision: BargeInFrameDecision
    ) -> Bool {
        let triggerResult: (
            shouldFire: Bool,
            wasStreamPlaying: Bool,
            wasExternalPlayback: Bool,
            playedMs: Int,
            gen: UInt64,
            stopNonce: UInt64
        ) = stateLock.withLock {
            self.isBargeInValidationInFlight = false
            let streamActive = self.isStreamPlayingFlag
            let externalActive = self.isExternalPlaybackActiveFlag && self.isDuplexSessionPinned
            guard (streamActive || externalActive), !self.bargeInTriggeredForCurrentGen else {
                return (false, false, false, 0, activeGen, self.playbackSessionNonce)
            }
            if let expected = expectedToken {
                if expected.forExternalOnly {
                    guard !streamActive,
                          externalActive,
                          self.externalPlaybackSessionNonce == expected.externalNonce else {
                        return (false, false, false, 0, activeGen, self.playbackSessionNonce)
                    }
                } else {
                    guard streamActive,
                          self.playbackSessionNonce == expected.streamNonce else {
                        return (false, false, false, 0, activeGen, self.playbackSessionNonce)
                    }
                }
            }

            self.bargeInTriggeredForCurrentGen = true
            let now = ProcessInfo.processInfo.systemUptime
            self.needsBargeInDSPReset = true
            self.lastUserSpeechUptime = now
            self.lastPlaybackEndUptime = now
            if self.micGuardState == .lowPowerWatch {
                self.micGuardState = .active
            }

            if streamActive {
                let ms = self.computePlayedMsLocked()
                let effectiveGen = max(self.activePlaybackGen, activeGen)
                if effectiveGen > self.abortedPlaybackGen {
                    self.abortedPlaybackGen = effectiveGen
                }
                self.playbackSessionNonce &+= 1
                let nonce = self.playbackSessionNonce
                self.isStreamPlayingFlag = false
                self.isStreamDraining = false
                self.isStreamPrebufferingFlag = false
                self.prebufferTargetSamples = 0
                self.hasStartedStreamPlayerFlag = false
                self.streamPlaybackStartedAtUptime = 0
                self.scheduledBuffersCount = 0
                self.currentOutputRMS = 0.0
                self.outputRMSTracker.reset()
                self.streamTailCarryByte = nil
                self.cachedRenderedSamplesAnchor = 0
                self.cachedRenderedAnchorUptime = 0
                if self.isExternalPlaybackActiveFlag {
                    self.isExternalPlaybackActiveFlag = false
                    self.externalOutputRMS = 0.0
                    self.hasExternalOutputRMS = false
                    self.externalPlaybackSessionNonce &+= 1
                }
                return (true, true, false, ms, effectiveGen, nonce)
            } else {
                // External AudioManager playback barge-in
                self.isExternalPlaybackActiveFlag = false
                self.externalOutputRMS = 0.0
                self.hasExternalOutputRMS = false
                self.externalPlaybackSessionNonce &+= 1
                return (true, false, true, 0, activeGen, self.playbackSessionNonce)
            }
        }

        if triggerResult.shouldFire {
            // Only re-inject a tight pre-roll seed under AEC-enabled streaming playback;
            // under non-AEC topologies or external AudioManager playback, drop seed completely
            // so speaker echo is NEVER fed back into SFSpeechRecognizer in a self-loop.
            let seedMaxSec = Self.bargeInSeedMaxSeconds(
                topology: topology,
                aecEnabled: aecEnabled,
                wasExternalPlayback: triggerResult.wasExternalPlayback
            )
            if seedMaxSec > 0 {
                capturePendingSeedPCM16(maxSeconds: seedMaxSec)
            } else {
                stateLock.withLock { self.pendingSeedPCM16 = nil }
            }

            diagLogger.log(BargeInDiagRecord(
                timestampEpochSec: Date().timeIntervalSince1970,
                event: .bargeInTrigger,
                topology: topology,
                aecEnabled: aecEnabled,
                normRMS: decision.normRMS,
                outputRMS: outputRMS,
                effectiveThresh: decision.effectiveThreshold,
                noiseFloor: decision.noiseFloorLinear,
                speechFrames: decision.speechFrames,
                gen: triggerResult.gen,
                playedMs: triggerResult.playedMs,
                detail: triggerResult.wasExternalPlayback ? "external_playback" : nil
            ))

            if triggerResult.wasStreamPlaying {
                // Dispatch playerNode stop/flush cleanly onto audioQueue (NEVER call AVAudioPlayerNode from CoreAudio realtime tap thread)
                let stopNonce = triggerResult.stopNonce
                audioQueue.async { [weak self] in
                    guard let self = self else { return }
                    let stillCurrent = self.stateLock.withLock { self.playbackSessionNonce == stopNonce }
                    if stillCurrent {
                        self.cancelPrebufferSafetyTimerOnAudioQueue()
                        self.pendingTestBuffers.removeAll(keepingCapacity: false)
                        if !self.disableHardwareAudioGraph && self.playerNode.isPlaying {
                            self.playerNode.stop()
                        }
                    }
                }
            }

            let bargeCB = onBargeIn
            let stateCB = onStreamPlaybackStateChanged
            let ampCB = onAmplitudeUpdate
            let firedGen = triggerResult.gen
            let wasStream = triggerResult.wasStreamPlaying
            Task { @MainActor in
                if wasStream {
                    ampCB?(0.0)
                    stateCB?(false, firedGen)
                }
                bargeCB?(triggerResult.playedMs, firedGen)
            }
            return true
        }
        return false
    }

    // MARK: - Accurate `playedMs` Calculation (Zero Cross-Thread AVAudioPlayerNode Access)

    /// Samples `AVAudioPlayerNode` render timeline exclusively on `audioQueue` and caches
    /// the anchor under `stateLock` so realtime/UI callers never touch `playerNode` concurrently.
    private func refreshPlaybackTimelineAnchorOnAudioQueue() {
        guard !disableHardwareAudioGraph, engine.isRunning, isPlayerAttached, playerNode.isPlaying,
              let nodeTime = playerNode.lastRenderTime,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0,
              playerTime.sampleTime >= 0 else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.withLock {
            guard self.isStreamPlayingFlag,
                  !self.isStreamPrebufferingFlag,
                  self.hasStartedStreamPlayerFlag,
                  self.currentStreamSampleRate > 0 else { return }
            let renderedInStreamRate = Int64((Double(playerTime.sampleTime) / playerTime.sampleRate) * self.currentStreamSampleRate)
            self.cachedRenderedSamplesAnchor = max(self.cachedRenderedSamplesAnchor, renderedInStreamRate)
            self.cachedRenderedAnchorUptime = now
        }
    }

    private func computePlayedMsLocked() -> Int {
        guard currentStreamSampleRate > 0 else { return 0 }
        guard !isStreamPrebufferingFlag else { return 0 }
        var playedSamples = completedSamplesInTurn

        if isStreamPlayingFlag && hasStartedStreamPlayerFlag {
            let now = ProcessInfo.processInfo.systemUptime
            if cachedRenderedAnchorUptime > 0 {
                let deltaSec = max(0.0, now - cachedRenderedAnchorUptime)
                let estFromAnchor = cachedRenderedSamplesAnchor + Int64(deltaSec * currentStreamSampleRate)
                playedSamples = max(playedSamples, estFromAnchor)
            } else if streamPlaybackStartedAtUptime > 0 {
                let wallSec = max(0.0, now - streamPlaybackStartedAtUptime)
                let estSamples = Int64(wallSec * currentStreamSampleRate)
                playedSamples = max(playedSamples, estSamples)
            }
        }

        if totalScheduledSamplesInTurn > 0 {
            playedSamples = min(playedSamples, totalScheduledSamplesInTurn)
        }
        return max(0, Int((Double(playedSamples) / currentStreamSampleRate * 1000.0).rounded()))
    }

    private func emitPlaybackEnded(gen: UInt64, playedMs: Int) {
        let ampCB = onAmplitudeUpdate
        let stateCB = onStreamPlaybackStateChanged
        let finishCB = onStreamPlaybackFinished
        Task { @MainActor in
            ampCB?(0.0)
            stateCB?(false, gen)
            finishCB?(gen, playedMs)
        }
    }

    // MARK: - CoreAudio Hardware Topology Detection

    static func queryCurrentAudioTopology() -> AudioTopology {
        let inputID = defaultAudioDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let outputID = defaultAudioDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)

        let inTransport = inputID.flatMap { deviceTransportType($0) } ?? kAudioDeviceTransportTypeUnknown
        let outTransport = outputID.flatMap { deviceTransportType($0) } ?? kAudioDeviceTransportTypeUnknown

        let isBT: (UInt32) -> Bool = { t in
            t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
        }

        if isBT(inTransport) || isBT(outTransport) {
            return .bluetoothHeadset
        }

        if let outID = outputID, isOutputWiredHeadphones(deviceID: outID, transportType: outTransport) {
            return .wiredHeadphones
        }

        if inTransport == kAudioDeviceTransportTypeBuiltIn && outTransport == kAudioDeviceTransportTypeBuiltIn {
            return .builtInSpeakerAndMic
        }

        return .heterogeneous
    }

    private static func defaultAudioDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    private static func deviceTransportType(_ deviceID: AudioDeviceID) -> UInt32? {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return status == noErr ? transport : nil
    }

    private static func isOutputWiredHeadphones(deviceID: AudioDeviceID, transportType: UInt32) -> Bool {
        // Check built-in 3.5mm headphone jack data source ('hdpn' = 0x6864706E)
        var dataSource: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &dataSource) == noErr {
            // 'hdpn' = Headphones, 'line' = Line Out
            if dataSource == 0x6864706E || dataSource == 0x6C696E65 {
                return true
            }
        }

        // Check device name heuristic for USB-C / external wired headphones
        if transportType == kAudioDeviceTransportTypeUSB {
            if let name = audioDeviceName(deviceID)?.lowercased() {
                let keywords = ["headphone", "headset", "earphone", "earpods", "耳机", "头戴"]
                if keywords.contains(where: { name.contains($0) }) {
                    return true
                }
            }
        }
        return false
    }

    private static func audioDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &nameRef)
        guard status == noErr, let ref = nameRef else { return nil }
        return ref.takeRetainedValue() as String
    }

    // MARK: - Hot-Plug Configuration Change & Mic Guard Watchdog

    private func installSystemObservers() {
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleGraphRebuildAfterRouteChange()
        }

        let dnc = DistributedNotificationCenter.default()
        screenLockObserver = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleScreenLockChanged(locked: true)
        }
        screenUnlockObserver = dnc.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleScreenLockChanged(locked: false)
        }

        installWorkspaceMeetingObservers()
        Task { @MainActor [weak self] in
            self?.seedMeetingAppCacheOnMain()
        }
    }

    private func installWorkspaceMeetingObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let bindings: [(Notification.Name, WorkspaceAppEvent)] = [
            (NSWorkspace.didActivateApplicationNotification, .didActivate),
            (NSWorkspace.didLaunchApplicationNotification, .didLaunch),
            (NSWorkspace.didTerminateApplicationNotification, .didTerminate),
            (NSWorkspace.didHideApplicationNotification, .didHide),
            (NSWorkspace.didUnhideApplicationNotification, .didUnhide)
        ]
        for (name, event) in bindings {
            let obs = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let self = self,
                      let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                    return
                }
                self.handleWorkspaceAppEvent(
                    event,
                    pid: app.processIdentifier,
                    bundleIdentifier: app.bundleIdentifier,
                    localizedName: app.localizedName,
                    isHidden: app.isHidden
                )
            }
            workspaceObservers.append(obs)
        }
    }

    @MainActor
    private func seedMeetingAppCacheOnMain() {
        let stopped = stateLock.withLock { self.isShutDown }
        guard !stopped else { return }

        var frontMeeting: (pid: pid_t, name: String)?
        if let front = NSWorkspace.shared.frontmostApplication,
           let bid = front.bundleIdentifier,
           Self.meetingBundleIDs.contains(bid) {
            frontMeeting = (front.processIdentifier, front.localizedName ?? bid)
        }

        var visibleDedicated: [pid_t: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated,
                  !app.isHidden,
                  let bid = app.bundleIdentifier,
                  Self.dedicatedMeetingBundleIDs.contains(bid) else {
                continue
            }
            visibleDedicated[app.processIdentifier] = app.localizedName ?? bid
        }

        stateLock.withLock {
            guard !self.isShutDown else { return }
            self.frontmostMeetingApp = frontMeeting
            self.visibleDedicatedMeetingApps = visibleDedicated
            self.hasSeededMeetingAppCache = true
            self.recomputeCachedActiveMeetingAppLocked()
        }
    }

    private func currentActiveMeetingAppForStart() async -> String? {
        let cached = stateLock.withLock {
            (seeded: self.hasSeededMeetingAppCache, app: self.cachedActiveMeetingApp)
        }
        if cached.seeded || disableHardwareAudioGraph {
            return cached.app
        }
        await MainActor.run {
            self.seedMeetingAppCacheOnMain()
        }
        return stateLock.withLock { self.cachedActiveMeetingApp }
    }

    /// Updates `cachedActiveMeetingApp` incrementally from `NSWorkspace` lifecycle notifications
    /// without ever polling `NSWorkspace.shared.runningApplications`.
    func handleWorkspaceAppEvent(
        _ event: WorkspaceAppEvent,
        pid: pid_t,
        bundleIdentifier: String?,
        localizedName: String?,
        isHidden: Bool = false
    ) {
        let isMeeting = bundleIdentifier.map { Self.meetingBundleIDs.contains($0) } ?? false
        let isDedicated = bundleIdentifier.map { Self.dedicatedMeetingBundleIDs.contains($0) } ?? false
        let displayName = localizedName ?? bundleIdentifier ?? ""

        stateLock.withLock {
            guard !self.isShutDown else { return }
            switch event {
            case .didActivate:
                if isMeeting {
                    self.frontmostMeetingApp = (pid, displayName)
                } else {
                    self.frontmostMeetingApp = nil
                }
                if isDedicated {
                    if isHidden {
                        self.visibleDedicatedMeetingApps.removeValue(forKey: pid)
                    } else {
                        self.visibleDedicatedMeetingApps[pid] = displayName
                    }
                }
            case .didLaunch:
                if isDedicated && !isHidden {
                    self.visibleDedicatedMeetingApps[pid] = displayName
                }
            case .didTerminate:
                if self.frontmostMeetingApp?.pid == pid {
                    self.frontmostMeetingApp = nil
                }
                self.visibleDedicatedMeetingApps.removeValue(forKey: pid)
            case .didHide:
                if self.frontmostMeetingApp?.pid == pid {
                    self.frontmostMeetingApp = nil
                }
                self.visibleDedicatedMeetingApps.removeValue(forKey: pid)
            case .didUnhide:
                if isDedicated {
                    self.visibleDedicatedMeetingApps[pid] = displayName
                }
            }
            self.recomputeCachedActiveMeetingAppLocked()
        }
    }

    private func recomputeCachedActiveMeetingAppLocked() {
        if let front = frontmostMeetingApp {
            cachedActiveMeetingApp = front.name
        } else if let dedicated = visibleDedicatedMeetingApps.values.sorted().first {
            cachedActiveMeetingApp = dedicated
        } else {
            cachedActiveMeetingApp = nil
        }
    }

    private func scheduleGraphRebuildAfterRouteChange() {
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            self.configRebuildWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if !self.disableHardwareAudioGraph
                    && (now - self.lastSelfVPIOToggleUptime) < 0.5
                    && self.engine.isRunning {
                    let snap = self.stateLock.withLock {
                        (
                            topo: self.currentTopology,
                            guardState: self.micGuardState,
                            playing: self.isStreamPlayingFlag || self.isExternalPlaybackActiveFlag,
                            needTap: self.isDuplexSessionPinned || self.inputConsumer != nil
                        )
                    }
                    let liveTopo = Self.queryCurrentAudioTopology()
                    let expectedAEC = Self.shouldEnableVPIO(
                        topology: liveTopo,
                        micGuardState: snap.guardState,
                        isPlaybackActive: snap.playing,
                        isInputCaptureNeeded: snap.needTap
                    )
                    let currentAEC = self.hasTouchedInputNode ? self.engine.inputNode.isVoiceProcessingEnabled : false
                    if liveTopo == snap.topo
                        && currentAEC == expectedAEC
                        && (!snap.needTap || self.isTapInstalled) {
                        return
                    }
                }
                let routeReset: (needTap: Bool, wasPlaying: Bool, gen: UInt64, playedMs: Int) = self.stateLock.withLock {
                    let needTap = self.isDuplexSessionPinned || self.inputConsumer != nil
                    let wasPlaying = self.isStreamPlayingFlag
                    let gen = self.activePlaybackGen
                    let playedMs = wasPlaying ? self.computePlayedMsLocked() : 0
                    // Reset scheduled buffer count & playback flags cleanly because AVAudioEngine
                    // flushes playerNode on route/configuration change and completion handlers may never fire.
                    self.playbackSessionNonce &+= 1
                    self.isStreamPlayingFlag = false
                    self.isStreamDraining = false
                    self.isStreamPrebufferingFlag = false
                    self.prebufferTargetSamples = 0
                    self.hasStartedStreamPlayerFlag = false
                    self.streamPlaybackStartedAtUptime = 0
                    self.scheduledBuffersCount = 0
                    self.currentOutputRMS = 0.0
                    self.outputRMSTracker.reset()
                    self.streamTailCarryByte = nil
                    self.cachedRenderedSamplesAnchor = 0
                    self.cachedRenderedAnchorUptime = 0
                    self.needsBargeInDSPReset = true
                    if wasPlaying {
                        self.lastPlaybackEndUptime = ProcessInfo.processInfo.systemUptime
                    }
                    return (needTap, wasPlaying, gen, playedMs)
                }

                self.cancelPrebufferSafetyTimerOnAudioQueue()
                self.pendingTestBuffers.removeAll(keepingCapacity: false)

                if routeReset.needTap {
                    if self.isTapInstalled {
                        self.engine.inputNode.removeTap(onBus: 0)
                        self.isTapInstalled = false
                    }
                    if self.playerNode.isPlaying {
                        self.playerNode.stop()
                    }
                    if self.engine.isRunning {
                        self.engine.stop()
                    }
                    self.bargeInFrameAccum.removeAll(keepingCapacity: false)
                    self.bargeInConverter.releaseResources()
                    _ = self.ensureGraphRunningOnAudioQueue(needInputTap: true)
                } else {
                    self.stopEngineOnAudioQueue()
                }
                if routeReset.wasPlaying {
                    self.emitPlaybackEnded(gen: routeReset.gen, playedMs: routeReset.playedMs)
                }
            }
            self.configRebuildWorkItem = item
            self.audioQueue.asyncAfter(deadline: .now() + 0.16, execute: item)
        }
    }

    private func handleScreenLockChanged(locked: Bool) {
        stateLock.withLock { self.isScreenLocked = locked }
        if locked {
            let wasActive = stateLock.withLock { self.isDuplexSessionPinned || self.inputConsumer != nil }
            if wasActive {
                suspendMicForGuard(.suspendedForLock, reason: "检测到系统锁屏，已自动挂起麦克风保护隐私")
            }
        }
    }

    private func ensureGuardTimerRunning() {
        guard !disableHardwareAudioGraph else { return }
        stateLock.withLock {
            guard !isShutDown, guardTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + 3.0, repeating: 3.0, leeway: .milliseconds(500))
            timer.setEventHandler { [weak self] in
                self?.tickMicGuard()
            }
            timer.resume()
            guardTimer = timer
        }
    }

    private func stopGuardTimer() {
        let existing: DispatchSourceTimer? = stateLock.withLock {
            let t = guardTimer
            guardTimer = nil
            return t
        }
        existing?.cancel()
    }

    /// Deterministic testing helper for Mic Guard transitions (15s watch / 90s hibernate / cached meeting app).
    func setLastUserSpeechUptimeForTesting(_ uptime: TimeInterval) {
        stateLock.withLock {
            self.lastUserSpeechUptime = uptime
            self.lastPlaybackEndUptime = 0
        }
    }

    /// Runs a single Mic Guard tick synchronously on the caller's thread (zero NSWorkspace polling).
    func runMicGuardTickForTesting(nowUptime: TimeInterval? = nil) {
        tickMicGuard(nowUptime: nowUptime ?? ProcessInfo.processInfo.systemUptime)
    }

    private func tickMicGuard(nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let snap = stateLock.withLock {
            (
                pinned: self.isDuplexSessionPinned,
                playing: self.isStreamPlayingFlag || self.isExternalPlaybackActiveFlag,
                guardState: self.micGuardState,
                lastSpeech: self.lastUserSpeechUptime,
                lastPlayEnd: self.lastPlaybackEndUptime,
                locked: self.isScreenLocked,
                meetingApp: self.cachedActiveMeetingApp
            )
        }
        guard snap.pinned else { return }

        if snap.locked {
            if snap.guardState != .suspendedForLock {
                suspendMicForGuard(.suspendedForLock, reason: "系统已锁屏，麦克风已自动挂起")
            }
            return
        }

        if externalMeetingCheck?() == true {
            if snap.guardState != .suspendedForMeeting {
                suspendMicForGuard(.suspendedForMeeting, reason: "检测到正在开会，已自动暂停麦克风")
            }
            return
        }

        completeMicGuardTick(meetingApp: snap.meetingApp, nowUptime: nowUptime)
    }

    private func completeMicGuardTick(meetingApp: String?, nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let snap = stateLock.withLock {
            (
                pinned: self.isDuplexSessionPinned,
                playing: self.isStreamPlayingFlag || self.isExternalPlaybackActiveFlag,
                turnProcessing: self.isTurnProcessingFlag,
                guardState: self.micGuardState,
                lastSpeech: self.lastUserSpeechUptime,
                lastPlayEnd: self.lastPlaybackEndUptime,
                locked: self.isScreenLocked
            )
        }
        guard snap.pinned, !snap.locked else { return }

        if let meetingApp = meetingApp {
            if snap.guardState != .suspendedForMeeting {
                suspendMicForGuard(.suspendedForMeeting, reason: "检测到「\(meetingApp)」会议运行中，已自动暂停麦克风")
            }
            return
        }

        // Do not count silence while assistant is actively speaking or generating a reply
        guard !snap.playing && !snap.turnProcessing else { return }

        let silenceBase = max(snap.lastSpeech, snap.lastPlayEnd)
        let silentSec = max(0, nowUptime - silenceBase)

        if silentSec >= Self.hibernateSilenceSec && snap.guardState != .hibernated {
            suspendMicForGuard(.hibernated, reason: "超过 90 秒无人声，麦克风已自动休眠省电")
        } else if silentSec >= Self.lowPowerWatchSilenceSec && snap.guardState == .active {
            transitionMicGuard(to: .lowPowerWatch, reason: "45 秒无人声，已切入轻监听模式（开口即唤醒）")
        }
    }

    private func suspendMicForGuard(_ target: MicGuardState, reason: String) {
        stateLock.withLock {
            self.micGuardState = target
            self.isDuplexSessionPinned = false
            self.inputConsumer = nil
        }
        stopGuardTimer()
        audioQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.stateLock.withLock({ self.isStreamPlayingFlag }) {
                self.stopEngineOnAudioQueue()
            }
        }
        notifyMicGuard(target, reason: reason)
    }

    private func transitionMicGuard(to target: MicGuardState, reason: String) {
        let transition: (changed: Bool, shouldDowngradeVPIO: Bool) = stateLock.withLock {
            guard self.micGuardState != target else { return (false, false) }
            self.micGuardState = target
            if target == .lowPowerWatch {
                self.needsBargeInDSPReset = true
                let playbackActive = self.isStreamPlayingFlag || self.isExternalPlaybackActiveFlag
                let downgrade = !playbackActive && self.isDuplexSessionPinned && !self.isScreenLocked
                return (true, downgrade)
            }
            return (true, false)
        }
        if transition.changed {
            if transition.shouldDowngradeVPIO {
                audioQueue.async { [weak self] in
                    self?.reconcileVPIOForLowPowerWatchOnAudioQueue()
                }
            }
            notifyMicGuard(target, reason: reason)
        }
    }

    private func notifyMicGuard(_ state: MicGuardState, reason: String) {
        let cb = onMicGuardStateChanged
        Task { @MainActor in
            cb?(state, reason)
        }
    }
}
