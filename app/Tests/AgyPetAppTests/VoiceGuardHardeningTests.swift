import XCTest
import AVFoundation
@testable import AgyPetApp

final class VoiceGuardHardeningTests: XCTestCase {

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }
        var current: T {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func makeSynthetic16kMonoPCMBuffer(
        amplitude: Float,
        frequencyHz: Double = 500.0,
        frameCount: Int = 320,
        phaseOffset: inout Double
    ) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000.0,
            channels: 1,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let samples = buffer.floatChannelData![0]
        let twoPiOverSR = (2.0 * Double.pi * frequencyHz) / 16000.0
        for i in 0..<frameCount {
            samples[i] = amplitude * Float(sin(phaseOffset))
            phaseOffset += twoPiOverSR
        }
        return buffer
    }

    private func makePCM16Samples(
        amplitude: Float,
        frequencyHz: Double = 440.0,
        sampleCount: Int,
        sampleRate: Double = 16000.0,
        phaseOffset: inout Double
    ) -> [Int16] {
        var out = [Int16](repeating: 0, count: sampleCount)
        let twoPiOverSR = (2.0 * Double.pi * frequencyHz) / sampleRate
        for i in 0..<sampleCount {
            let v = max(-1.0, min(1.0, amplitude * Float(sin(phaseOffset))))
            out[i] = Int16(v * 32767.0)
            phaseOffset += twoPiOverSR
        }
        return out
    }

    private func makePCM16Data(amplitude: Float, sampleCount: Int, sampleRate: Double = 24000.0) -> Data {
        var phase = 0.0
        let samples = makePCM16Samples(
            amplitude: amplitude,
            frequencyHz: 440.0,
            sampleCount: sampleCount,
            sampleRate: sampleRate,
            phaseOffset: &phase
        )
        var data = Data(capacity: samples.count * 2)
        for s in samples {
            var le = s.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    // MARK: - 1. ScheduledOutputRMSTracker & Streaming currentOutputRMS Non-Collapse

    func testScheduledOutputRMSTrackerDoesNotCollapseWhenTailSilenceEnqueuedEarly() {
        var tracker = VoiceSessionEngine.ScheduledOutputRMSTracker()

        // Fast local MLX TTS enqueues 2s of loud speech followed by 0.5s trailing silence in <0.1s
        tracker.enqueue(rms: 0.85, frames: 24_000) // 1.0s loud
        tracker.enqueue(rms: 0.80, frames: 24_000) // 1.0s loud
        tracker.enqueue(rms: 0.01, frames: 12_000) // 0.5s trailing silence

        // While first loud chunk is playing, RMS MUST remain 0.85 (NOT collapse to 0.01!)
        XCTAssertEqual(tracker.currentRMS(sampleRate: 24_000, nowUptime: 100.0), 0.85, accuracy: 0.001)

        // Chunk 0 completes playback -> Chunk 1 (0.80) is playing + brief tail hold from 0.85
        tracker.dequeueCompleted(nowUptime: 101.0)
        XCTAssertGreaterThanOrEqual(tracker.currentRMS(sampleRate: 24_000, nowUptime: 101.0), 0.80)
        XCTAssertEqual(tracker.currentRMS(sampleRate: 24_000, nowUptime: 101.30), 0.80, accuracy: 0.001)

        // Chunk 1 completes playback -> tail silence chunk is at head, but 250ms acoustic decay holds echo protection
        tracker.dequeueCompleted(nowUptime: 102.0)
        let midDecay = tracker.currentRMS(sampleRate: 24_000, nowUptime: 102.125)
        XCTAssertEqual(midDecay, 0.40, accuracy: 0.02)

        // After 250ms acoustic tail hold expires, drops cleanly to the silent chunk's RMS
        XCTAssertEqual(tracker.currentRMS(sampleRate: 24_000, nowUptime: 102.30), 0.01, accuracy: 0.001)

        // Final chunk completes and resets cleanly
        tracker.dequeueCompleted(nowUptime: 102.80)
        tracker.reset()
        XCTAssertEqual(tracker.currentRMS(sampleRate: 24_000, nowUptime: 103.0), 0.0, accuracy: 0.0001)
    }

    func testVoiceSessionEngineStreamOutputRMSStaysHighAfterSilentTailChunkEnqueued() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        engine.beginStreamPlayback(gen: 1, sampleRate: 24000, channels: 1, interrupt: true)
        let loudChunk = makePCM16Data(amplitude: 0.35, sampleCount: 24_000, sampleRate: 24000.0)
        let silentTail = makePCM16Data(amplitude: 0.0005, sampleCount: 12_000, sampleRate: 24000.0)
        engine.enqueueStreamPCM(loudChunk, gen: 1)
        engine.enqueueStreamPCM(silentTail, gen: 1)

        let drained = expectation(description: "audioQueue drained")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { drained.fulfill() }
        wait(for: [drained], timeout: 2.0)

        XCTAssertGreaterThan(
            engine.currentStreamOutputRMSForTesting,
            0.70,
            "Enqueuing trailing silent PCM must NOT collapse currentOutputRMS while earlier loud chunks remain scheduled"
        )
    }

    // MARK: - 2. inputConsumer Must Be Gated During Active Streaming Playback

    func testInputConsumerBlockedWhileStreamingPlaybackIsActive() async {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let receivedCount = LockedBox<Int>(0)
        _ = await engine.startInputCapture(keepAliveForDuplex: true) { _ in
            receivedCount.withLock { $0 += 1 }
        }

        // Start streaming playback: inputConsumer MUST NOT receive microphone buffers during playback
        engine.beginStreamPlayback(gen: 3, sampleRate: 24000, channels: 1, interrupt: true)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(engine.isPlayingStream)

        var phase = 0.0
        for _ in 0..<5 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.02, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        XCTAssertEqual(receivedCount.current, 0, "inputConsumer must never receive mic buffers while isPlayingStream is true")

        // Once playback stops, inputConsumer resumes receiving buffers normally
        _ = engine.stopStreamPlayback(reason: "test_done", abortedGen: 3)
        let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.02, phaseOffset: &phase)
        engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        XCTAssertEqual(receivedCount.current, 1)
    }

    // MARK: - 3. Non-AEC / External Barge-In Must Not Re-Inject Speaker Echo Seed PCM

    func testBargeInSeedDurationPolicyDropsSeedWithoutAECOrExternalPlayback() {
        XCTAssertEqual(
            VoiceSessionEngine.bargeInSeedMaxSeconds(topology: .builtInSpeakerAndMic, aecEnabled: true, wasExternalPlayback: false),
            0.45,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSessionEngine.bargeInSeedMaxSeconds(topology: .builtInSpeakerAndMic, aecEnabled: false, wasExternalPlayback: false),
            0.0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSessionEngine.bargeInSeedMaxSeconds(topology: .heterogeneous, aecEnabled: false, wasExternalPlayback: false),
            0.0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSessionEngine.bargeInSeedMaxSeconds(topology: .bluetoothHeadset, aecEnabled: false, wasExternalPlayback: false),
            0.0,
            accuracy: 0.001
        )
        XCTAssertEqual(
            VoiceSessionEngine.bargeInSeedMaxSeconds(topology: .builtInSpeakerAndMic, aecEnabled: true, wasExternalPlayback: true),
            0.0,
            accuracy: 0.001
        )
    }

    func testNonAECExternalBargeInLeavesPendingSeedPCMNil() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let fired = expectation(description: "barge-in fired")
        engine.onBargeIn = { _, _ in fired.fulfill() }

        engine.setDuplexSessionPinned(true)
        engine.setExternalPlaybackActive(true)
        engine.setExternalOutputRMS(0.40)

        var phase = 0.0
        for _ in 0..<18 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.09, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .heterogeneous, aecEnabled: false)
        }

        wait(for: [fired], timeout: 2.0)
        XCTAssertNil(
            engine.consumePendingSeedPCM16(),
            "Non-AEC / external playback barge-in must NOT re-feed echo-contaminated seed PCM into VoiceRecognizer"
        )
    }

    // MARK: - 4. Low-Power Watch Wake Preserves 90s Auto-Hibernate Clock

    func testLowPowerWatchWakePreservesIdleClockSo90sHibernateStillTriggers() async {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let woke = expectation(description: "lowPowerWatch woke on sustained energy")
        engine.onWatchSpeechDetected = { woke.fulfill() }

        _ = await engine.startInputCapture(keepAliveForDuplex: true) { _ in }
        let baseUptime = ProcessInfo.processInfo.systemUptime - 50.0
        engine.setLastUserSpeechUptimeForTesting(baseUptime)
        engine.runMicGuardTickForTesting(nowUptime: baseUptime + 46.0)
        XCTAssertEqual(engine.currentMicGuardState, .lowPowerWatch)

        var phase = 0.0
        for _ in 0..<6 {
            let quiet = makeSynthetic16kMonoPCMBuffer(amplitude: 0.001, phaseOffset: &phase)
            engine.processTapBufferForTesting(quiet, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }
        for _ in 0..<12 {
            let burst = makeSynthetic16kMonoPCMBuffer(amplitude: 0.025, phaseOffset: &phase)
            engine.processTapBufferForTesting(burst, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }
        await fulfillment(of: [woke], timeout: 2.0)
        XCTAssertEqual(engine.currentMicGuardState, .active)

        // Because lowPowerWatch wake used preserveIdleClock: true, at baseUptime + 91s it MUST still hibernate!
        engine.runMicGuardTickForTesting(nowUptime: baseUptime + 91.0)
        XCTAssertEqual(engine.currentMicGuardState, .hibernated)
    }

    // MARK: - 5. FrameVADTrimmer Short Transient Noise Reset

    func testFrameVADTrimmerResetsTransientClicksAndNeverAccumulatesTo200ms() {
        let trimmer = FrameVADTrimmer()
        trimmer.reset(skipCalibration: true)
        var phase = 0.0

        // Repeat 5 separated 60ms clicks (3 frames each = 15 frames total if sticky!) separated by 600ms silence
        for _ in 0..<5 {
            let click = makePCM16Samples(amplitude: 0.10, frequencyHz: 600.0, sampleCount: 320 * 3, phaseOffset: &phase)
            let onClick = trimmer.ingest(pcm16Samples: click)
            XCTAssertTrue(onClick.hasDetectedSpeech)
            XCTAssertLessThan(onClick.speechDurationMs, 200)

            let silence = [Int16](repeating: 0, count: 320 * 30) // 600ms silence (> 500ms reset threshold)
            let afterSilence = trimmer.ingest(pcm16Samples: silence)
            XCTAssertFalse(afterSilence.hasDetectedSpeech, "Transient <200ms click followed by >=500ms silence must reset hasDetectedSpeech")
            XCTAssertEqual(afterSilence.speechDurationMs, 0)
        }
    }

    func testFrameVADTrimmerPreservesConfirmedSustainedSpeechAcrossTrailingSilence() {
        let trimmer = FrameVADTrimmer()
        trimmer.reset(skipCalibration: true)
        var phase = 0.0

        // 300ms continuous speech (15 frames >= 10 minConfirmedSpeechFrames)
        let speech = makePCM16Samples(amplitude: 0.10, frequencyHz: 500.0, sampleCount: 320 * 15, phaseOffset: &phase)
        let duringSpeech = trimmer.ingest(pcm16Samples: speech)
        XCTAssertTrue(duringSpeech.hasDetectedSpeech)
        XCTAssertGreaterThanOrEqual(duringSpeech.speechDurationMs, 240)

        // 1.0s trailing silence MUST keep hasDetectedSpeech == true so endpointing commits normally
        let silence = [Int16](repeating: 0, count: 320 * 50)
        let afterSilence = trimmer.ingest(pcm16Samples: silence)
        XCTAssertTrue(afterSilence.hasDetectedSpeech)
        XCTAssertGreaterThanOrEqual(afterSilence.speechDurationMs, 240)
        XCTAssertGreaterThanOrEqual(afterSilence.trailingSilenceMs, 800)
    }

    // MARK: - 6. refineTranscriptIfNeeded Fail-Closed in Chat Mode

    private func decodeTranscribeResponse(_ json: String) throws -> VoiceTranscribeResponse {
        try JSONDecoder().decode(VoiceTranscribeResponse.self, from: Data(json.utf8))
    }

    func testSTTRefinementFailClosedInChatModeNeverRevivesAppleDraft() throws {
        // 1. Short audio (< 0.22s) in chat mode -> fail-closed
        let shortChat = AppDelegate.resolveSTTRefinementOutcome(
            source: "chat",
            sttBackend: "qwen3_asr",
            packId: "dafeiyu",
            daemonConnected: true,
            appleDraft: "大肥鱼",
            hasValidWAV: true,
            durationSec: 0.15,
            timeoutSec: 8.0,
            response: nil
        )
        XCTAssertTrue(shortChat.filtered)
        XCTAssertEqual(shortChat.text, "")
        XCTAssertEqual(shortChat.filterReason, "audio_too_short")

        // 2. Backend returns ok=true, filtered=false, text="" -> fail-closed in chat mode
        let emptyResp = try decodeTranscribeResponse(#"{"ok":true,"text":"","degraded":false,"filtered":false,"engine":"qwen3_asr"}"#)
        let emptyChat = AppDelegate.resolveSTTRefinementOutcome(
            source: "chat",
            sttBackend: "qwen3_asr",
            packId: "dafeiyu",
            daemonConnected: true,
            appleDraft: "嗯嗯",
            hasValidWAV: true,
            durationSec: 1.2,
            timeoutSec: 8.0,
            response: emptyResp
        )
        XCTAssertTrue(emptyChat.filtered)
        XCTAssertEqual(emptyChat.text, "")
        XCTAssertEqual(emptyChat.filterReason, "empty_transcript")

        // 3. Backend timeout / 503 (response == nil) in chat mode -> fail-closed
        let timeoutChat = AppDelegate.resolveSTTRefinementOutcome(
            source: "chat",
            sttBackend: "qwen3_asr",
            packId: "dafeiyu",
            daemonConnected: true,
            appleDraft: "电视背景音",
            hasValidWAV: true,
            durationSec: 1.5,
            timeoutSec: 8.0,
            response: nil
        )
        XCTAssertTrue(timeoutChat.filtered)
        XCTAssertEqual(timeoutChat.text, "")
        XCTAssertTrue(timeoutChat.degraded)
        XCTAssertEqual(timeoutChat.filterReason, "backend_timeout")

        // 4. Daemon disconnected in chat mode -> fail-closed
        let disconnectedChat = AppDelegate.resolveSTTRefinementOutcome(
            source: "chat",
            sttBackend: "qwen3_asr",
            packId: "dafeiyu",
            daemonConnected: false,
            appleDraft: "杂音草稿",
            hasValidWAV: true,
            durationSec: 1.5,
            timeoutSec: 8.0,
            response: nil
        )
        XCTAssertTrue(disconnectedChat.filtered)
        XCTAssertEqual(disconnectedChat.text, "")

        // 5. Explicit PTT mode retains Apple offline draft fallback when backend times out
        let timeoutPTT = AppDelegate.resolveSTTRefinementOutcome(
            source: "ptt",
            sttBackend: "qwen3_asr",
            packId: "dafeiyu",
            daemonConnected: true,
            appleDraft: "帮我查一下今天的日志",
            hasValidWAV: true,
            durationSec: 1.5,
            timeoutSec: 8.0,
            response: nil
        )
        XCTAssertFalse(timeoutPTT.filtered)
        XCTAssertTrue(timeoutPTT.degraded)
        XCTAssertEqual(timeoutPTT.text, "帮我查一下今天的日志")
    }

    // MARK: - 7. Speaker Probe Requires available && allowed

    private func decodeSpeakerProbe(_ json: String) throws -> SpeakerProbeResponse {
        try JSONDecoder().decode(SpeakerProbeResponse.self, from: Data(json.utf8))
    }

    func testSpeakerProbeRequiresAvailableAndAllowedWhenLocked() throws {
        // Go daemon fail-open payload (ok=true, available=false, allowed=true) MUST be blocked when locked
        let unavailableResp = try decodeSpeakerProbe(#"{"ok":true,"available":false,"has_speech":true,"speech_sec":0.5,"speech_ratio":0.5,"allowed":true,"filtered":false,"lock_state":"locked","enrolled_speech_sec":4.0,"rejected_streak":0,"latency_ms":10}"#)
        XCTAssertEqual(
            AppDelegate.resolveSpeakerProbeBargeInOutcome(response: unavailableResp, speakerLockActive: true),
            .rejectedMismatch
        )

        // Valid available=true & allowed=true -> allowed
        let validResp = try decodeSpeakerProbe(#"{"ok":true,"available":true,"has_speech":true,"speech_sec":0.6,"speech_ratio":0.6,"allowed":true,"filtered":false,"lock_state":"locked","enrolled_speech_sec":4.0,"rejected_streak":0,"latency_ms":12}"#)
        XCTAssertEqual(
            AppDelegate.resolveSpeakerProbeBargeInOutcome(response: validResp, speakerLockActive: true),
            .allowed
        )

        // Insufficient speech -> .rejectedInsufficientSpeech
        let shortResp = try decodeSpeakerProbe(#"{"ok":true,"available":true,"has_speech":true,"speech_sec":0.2,"speech_ratio":0.2,"allowed":false,"filtered":true,"filter_reason":"insufficient_speech","lock_state":"locked","enrolled_speech_sec":4.0,"rejected_streak":0,"latency_ms":12}"#)
        XCTAssertEqual(
            AppDelegate.resolveSpeakerProbeBargeInOutcome(response: shortResp, speakerLockActive: true),
            .rejectedInsufficientSpeech
        )

        // Timeout (nil) when locked -> .rejectedMismatch
        XCTAssertEqual(
            AppDelegate.resolveSpeakerProbeBargeInOutcome(response: nil, speakerLockActive: true),
            .rejectedMismatch
        )
    }

    // MARK: - 8. Chat Dispatch Safety Net & Pre-L1 Idle Clock Guard

    func testShouldDropChatUtteranceFiltersEmptyPunctuationAndNoiseFillers() {
        for noise in ["", "   ", "。。。？！", "嗯", "啊", "哦", "呃", "嗯嗯", "a", "E", "mmm", "uh", "hmm"] {
            XCTAssertTrue(AppDelegate.shouldDropChatUtterance(noise), "Expected '\(noise)' to be dropped")
        }
        for valid in ["停", "好", "ok", "stop", "帮我看一下日志", "重启服务吧"] {
            XCTAssertFalse(AppDelegate.shouldDropChatUtterance(valid), "Expected '\(valid)' to be kept")
        }
    }

    func testPreL1PartialNeverResetsIdleClockWhenLocked() {
        XCTAssertFalse(AppDelegate.shouldResetChatIdleClockOnLivePartial(
            isChatListening: true,
            speakerLockEnforced: true,
            l1AllowedInTurn: false,
            vadHasSpeech: true,
            vadSpeechDurationMs: 500,
            coreTextLength: 4
        ))
        XCTAssertTrue(AppDelegate.shouldResetChatIdleClockOnLivePartial(
            isChatListening: true,
            speakerLockEnforced: true,
            l1AllowedInTurn: true,
            vadHasSpeech: true,
            vadSpeechDurationMs: 700,
            coreTextLength: 4
        ))
        // Unlocked mode still rejects 1-char / <300ms stray partials
        XCTAssertFalse(AppDelegate.shouldResetChatIdleClockOnLivePartial(
            isChatListening: true,
            speakerLockEnforced: false,
            l1AllowedInTurn: false,
            vadHasSpeech: true,
            vadSpeechDurationMs: 120,
            coreTextLength: 1
        ))
    }

    // MARK: - 9. Thinking Supplement Non-Locked Rejection & Recovery Cap

    func testThinkingSupplementRejectsLowEnergyAmbientSoundWhenUnlocked() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let firedCount = LockedBox<Int>(0)
        engine.onThinkingSupplementDetected = { _ in
            firedCount.withLock { $0 += 1 }
        }
        engine.isSpeakerLockValidationActive = false
        engine.setDuplexSessionPinned(true)
        engine.setTurnProcessing(true)

        // Low-energy ambient sound (~0.0127 linear RMS -> ~0.108 normRMS < 0.18 unlocked threshold)
        var phase = 0.0
        for _ in 0..<30 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.018, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { settled.fulfill() }
        wait(for: [settled], timeout: 2.0)
        XCTAssertEqual(firedCount.current, 0, "Unlocked .thinking watch must ignore low-energy ambient sound")
    }

    func testPendingSupplementRecoveryCappedToPreventInfiniteLoop() {
        XCTAssertTrue(AppDelegate.shouldRecoverPendingSupplementAfterFilter(
            pendingParts: ["帮我查一下线上报错"],
            recoveryCount: 0
        ))
        XCTAssertFalse(AppDelegate.shouldRecoverPendingSupplementAfterFilter(
            pendingParts: ["帮我查一下线上报错"],
            recoveryCount: 1
        ))
        XCTAssertFalse(AppDelegate.shouldRecoverPendingSupplementAfterFilter(
            pendingParts: [],
            recoveryCount: 0
        ))
    }

    // MARK: - 10. AudioPlayEvent gen Decoding & Stale Filtering

    func testAudioPlayEventBackwardCompatibleGenDecodingAndStaleFilter() throws {
        let legacyJSON = #"{"id":"a1","url":"/api/audio/1","interrupt":false}"#
        let legacyEvt = try JSONDecoder().decode(AudioPlayEvent.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacyEvt.gen)
        XCTAssertFalse(AppDelegate.shouldDropStaleAudioPlay(
            eventGen: legacyEvt.gen,
            activeVoiceTurnGen: 5,
            lastCompletedVoiceTurnGen: 4
        ))

        let genJSON = #"{"id":"a2","url":"/api/audio/2","interrupt":true,"gen":4}"#
        let genEvt = try JSONDecoder().decode(AudioPlayEvent.self, from: Data(genJSON.utf8))
        XCTAssertEqual(genEvt.gen, 4)
        XCTAssertTrue(AppDelegate.shouldDropStaleAudioPlay(
            eventGen: genEvt.gen,
            activeVoiceTurnGen: 5,
            lastCompletedVoiceTurnGen: 4
        ))
        XCTAssertTrue(AppDelegate.shouldDropStaleAudioPlay(
            eventGen: 3,
            activeVoiceTurnGen: 5,
            lastCompletedVoiceTurnGen: 2
        ))
        XCTAssertFalse(AppDelegate.shouldDropStaleAudioPlay(
            eventGen: 5,
            activeVoiceTurnGen: 5,
            lastCompletedVoiceTurnGen: 4
        ))
    }

    // MARK: - 11. Pause Reason Isolation, Jealousy Suppression & Background Report Yielding

    func testApprovalResolvedOnlyResumesChatWhenPausedSolelyForApproval() {
        // Paused only for approval -> resume
        XCTAssertTrue(AppDelegate.shouldResumeChatAfterApprovalResolved(
            phase: .paused,
            pauseReasons: [.approval],
            isShowcaseActive: false,
            isQuietMeetingActive: false,
            isScreenLocked: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // Paused for meeting / screenLock / ptt / dictation -> NEVER resume on approval resolution
        for reason in [AppDelegate.ChatPauseReason.meeting, .screenLock, .ptt, .dictation, .showcase] {
            XCTAssertFalse(AppDelegate.shouldResumeChatAfterApprovalResolved(
                phase: .paused,
                pauseReasons: [reason],
                isShowcaseActive: false,
                isQuietMeetingActive: false,
                isScreenLocked: false,
                hasActiveVoiceMode: false,
                isDictationRecording: false
            ), "Must NOT resume when paused for \(reason)")
        }

        // Combined [.meeting, .approval] -> still paused for meeting, must NOT resume!
        XCTAssertFalse(AppDelegate.shouldResumeChatAfterApprovalResolved(
            phase: .paused,
            pauseReasons: [.meeting, .approval],
            isShowcaseActive: false,
            isQuietMeetingActive: false,
            isScreenLocked: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))
    }

    func testJealousySuppressedDuringChatMeetingOrLockScreen() {
        XCTAssertTrue(AppDelegate.shouldSuppressJealousyTrigger(
            isShowcaseActive: false, isQuietMeetingActive: false, isChatModeActive: true,
            isScreenLocked: false, hasActiveVoiceMode: false, isDictationRecording: false
        ))
        XCTAssertTrue(AppDelegate.shouldSuppressJealousyTrigger(
            isShowcaseActive: false, isQuietMeetingActive: true, isChatModeActive: false,
            isScreenLocked: false, hasActiveVoiceMode: false, isDictationRecording: false
        ))
        XCTAssertTrue(AppDelegate.shouldSuppressJealousyTrigger(
            isShowcaseActive: false, isQuietMeetingActive: false, isChatModeActive: false,
            isScreenLocked: true, hasActiveVoiceMode: false, isDictationRecording: false
        ))
        XCTAssertFalse(AppDelegate.shouldSuppressJealousyTrigger(
            isShowcaseActive: false, isQuietMeetingActive: false, isChatModeActive: false,
            isScreenLocked: false, hasActiveVoiceMode: false, isDictationRecording: false
        ))
    }

    func testBackgroundReportYieldsWhenUserSpeakingOrAwaitingDaemonTurn() {
        // Report while user actively speaking -> yield!
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundReport(
            kind: "report",
            isChatModeActive: true,
            chatModePhase: .listening,
            chatAwaitingDaemonTurn: false,
            userActivelySpeaking: true,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // Report while awaiting chat daemon reply -> yield!
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundReport(
            kind: "report",
            isChatModeActive: true,
            chatModePhase: .thinking,
            chatAwaitingDaemonTurn: true,
            userActivelySpeaking: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // Normal speech reply while awaiting daemon reply -> DO NOT yield
        XCTAssertFalse(AppDelegate.shouldYieldBackgroundReport(
            kind: "speech",
            isChatModeActive: true,
            chatModePhase: .thinking,
            chatAwaitingDaemonTurn: true,
            userActivelySpeaking: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // Report while chat is quiet/idle listening -> allowed
        XCTAssertFalse(AppDelegate.shouldYieldBackgroundReport(
            kind: "report",
            isChatModeActive: true,
            chatModePhase: .listening,
            chatAwaitingDaemonTurn: false,
            userActivelySpeaking: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))
    }

    // MARK: - 12. L1 Speaker Mismatch Streak Gating & Background Cue Yielding

    func testChatL1MismatchUpdateRequiresTwoConsecutiveMismatchesAndResetsOnAllowed() {
        // 1st speaker_mismatch -> increments streak to 1, must NOT block yet
        let first = AppDelegate.resolveChatL1MismatchUpdate(
            currentStreak: 0,
            isMismatch: true,
            isAllowed: false,
            requiredConsecutive: 2
        )
        XCTAssertEqual(first.nextStreak, 1)
        XCTAssertFalse(first.shouldBlock)

        // 2nd consecutive speaker_mismatch -> increments streak to 2, engages block
        let second = AppDelegate.resolveChatL1MismatchUpdate(
            currentStreak: first.nextStreak,
            isMismatch: true,
            isAllowed: false,
            requiredConsecutive: 2
        )
        XCTAssertEqual(second.nextStreak, 2)
        XCTAssertTrue(second.shouldBlock)

        // Subsequent allowed probe -> resets streak to 0 and unblocks
        let recovered = AppDelegate.resolveChatL1MismatchUpdate(
            currentStreak: second.nextStreak,
            isMismatch: false,
            isAllowed: true,
            requiredConsecutive: 2
        )
        XCTAssertEqual(recovered.nextStreak, 0)
        XCTAssertFalse(recovered.shouldBlock)

        // Allowed probe after 1 transient mismatch -> resets streak back to 0
        let resetAfterSingle = AppDelegate.resolveChatL1MismatchUpdate(
            currentStreak: 1,
            isMismatch: false,
            isAllowed: true,
            requiredConsecutive: 2
        )
        XCTAssertEqual(resetAfterSingle.nextStreak, 0)
        XCTAssertFalse(resetAfterSingle.shouldBlock)

        // Transient non_speech / insufficient_speech (neither mismatch nor allowed) -> NEVER blocks
        let neutralFromZero = AppDelegate.resolveChatL1MismatchUpdate(
            currentStreak: 0,
            isMismatch: false,
            isAllowed: false,
            requiredConsecutive: 2
        )
        XCTAssertEqual(neutralFromZero.nextStreak, 0)
        XCTAssertFalse(neutralFromZero.shouldBlock)

        let neutralFromOne = AppDelegate.resolveChatL1MismatchUpdate(
            currentStreak: 1,
            isMismatch: false,
            isAllowed: false,
            requiredConsecutive: 2
        )
        XCTAssertEqual(neutralFromOne.nextStreak, 1)
        XCTAssertFalse(neutralFromOne.shouldBlock)

        let neutralFromTwo = AppDelegate.resolveChatL1MismatchUpdate(
            currentStreak: 2,
            isMismatch: false,
            isAllowed: false,
            requiredConsecutive: 2
        )
        XCTAssertEqual(neutralFromTwo.nextStreak, 2)
        XCTAssertFalse(neutralFromTwo.shouldBlock)
    }

    func testBackgroundCueYieldsDuringChatPTTAndDictation() {
        // Unsolicited gen=0 / nil text-less cue during chat .listening -> yield!
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: "",
            cue: "alert",
            kind: nil,
            isChatModeActive: true,
            chatModePhase: .listening,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundCue(
            gen: nil,
            text: "   ",
            cue: "error",
            kind: "",
            isChatModeActive: true,
            chatModePhase: .listening,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // Unsolicited text-less cue during chat .thinking (even when awaiting daemon turn) -> yield!
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: nil,
            cue: "alert",
            kind: nil,
            isChatModeActive: true,
            chatModePhase: .thinking,
            chatAwaitingDaemonTurn: true,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // Text-less empty-cue audio when not awaiting a turn during chat .listening -> yield!
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: "",
            cue: "",
            kind: nil,
            isChatModeActive: true,
            chatModePhase: .listening,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // Unsolicited text-less cue during PTT or Dictation -> yield!
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: "",
            cue: "pet",
            kind: nil,
            isChatModeActive: false,
            chatModePhase: .off,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: true,
            isDictationRecording: false
        ))
        XCTAssertTrue(AppDelegate.shouldYieldBackgroundCue(
            gen: nil,
            text: "",
            cue: "happy",
            kind: nil,
            isChatModeActive: false,
            chatModePhase: .off,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: false,
            isDictationRecording: true
        ))

        // Negative cases: MUST NOT yield!
        // 1. Idle desktop (chat off, no PTT, no dictation) -> allow cue to play
        XCTAssertFalse(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: "",
            cue: "alert",
            kind: nil,
            isChatModeActive: false,
            chatModePhase: .off,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // 2. Explicit voice turn audio (gen > 0) -> never treated as unsolicited background cue
        XCTAssertFalse(AppDelegate.shouldYieldBackgroundCue(
            gen: 7,
            text: "",
            cue: "happy",
            kind: nil,
            isChatModeActive: true,
            chatModePhase: .thinking,
            chatAwaitingDaemonTurn: true,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // 3. Spoken audio with non-empty text -> allow
        XCTAssertFalse(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: "任务已完成",
            cue: "happy",
            kind: nil,
            isChatModeActive: true,
            chatModePhase: .listening,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // 4. Explicit kind == "speech" -> never dropped by cue guard
        XCTAssertFalse(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: "",
            cue: "",
            kind: "speech",
            isChatModeActive: true,
            chatModePhase: .listening,
            chatAwaitingDaemonTurn: false,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))

        // 5. Empty cue + empty text while actively awaiting a daemon turn -> allow legacy gen=0 turn audio
        XCTAssertFalse(AppDelegate.shouldYieldBackgroundCue(
            gen: 0,
            text: "",
            cue: "",
            kind: nil,
            isChatModeActive: true,
            chatModePhase: .thinking,
            chatAwaitingDaemonTurn: true,
            hasActiveVoiceMode: false,
            isDictationRecording: false
        ))
    }

    func testGuestBypassThinkingSupplementGuardAndIgnoredRouteDecoding() throws {
        // Under guest_bypass, suppress runaway thinking-supplement concatenation on long utterances or repeated parts.
        XCTAssertTrue(AppDelegate.shouldSuppressGuestBypassThinkingSupplement(
            guestBypass: true,
            activeUtteranceCharCount: 45,
            pendingPartsCount: 0
        ))
        XCTAssertTrue(AppDelegate.shouldSuppressGuestBypassThinkingSupplement(
            guestBypass: true,
            activeUtteranceCharCount: 12,
            pendingPartsCount: 1
        ))
        // Short single utterance under guest_bypass still allows one quick supplement.
        XCTAssertFalse(AppDelegate.shouldSuppressGuestBypassThinkingSupplement(
            guestBypass: true,
            activeUtteranceCharCount: 15,
            pendingPartsCount: 0
        ))
        // When guest_bypass is OFF (speaker-locked owner), normal supplement rules apply.
        XCTAssertFalse(AppDelegate.shouldSuppressGuestBypassThinkingSupplement(
            guestBypass: false,
            activeUtteranceCharCount: 80,
            pendingPartsCount: 2
        ))

        // VoiceInputResponse decodes route="ignored" and filterReason cleanly.
        let ignoredJSON = #"{"ok":true,"route":"ignored","filterReason":"bystander_phone_call"}"#
        let decoded = try JSONDecoder().decode(VoiceInputResponse.self, from: Data(ignoredJSON.utf8))
        XCTAssertTrue(decoded.ok)
        XCTAssertEqual(decoded.route, "ignored")
        XCTAssertEqual(decoded.filterReason, "bystander_phone_call")

        // VoiceTranscribeResponse decodes multiSpeakerDetected + distinctSpeakers and propagates to STTRefinementOutcome.
        let sttJSON = #"{"ok":true,"text":"测试内容","engine":"qwen3_asr","filtered":false,"multiSpeakerDetected":true,"distinctSpeakers":2}"#
        let sttResp = try JSONDecoder().decode(VoiceTranscribeResponse.self, from: Data(sttJSON.utf8))
        XCTAssertEqual(sttResp.multiSpeakerDetected, true)
        XCTAssertEqual(sttResp.distinctSpeakers, 2)

        let outcome = AppDelegate.resolveSTTRefinementOutcome(
            source: "chat",
            sttBackend: "qwen3_asr",
            packId: "dafeiyu",
            daemonConnected: true,
            appleDraft: "",
            hasValidWAV: true,
            durationSec: 3.2,
            timeoutSec: 8.0,
            response: sttResp
        )
        XCTAssertFalse(outcome.filtered)
        XCTAssertTrue(outcome.multiSpeakerDetected)
    }
}
