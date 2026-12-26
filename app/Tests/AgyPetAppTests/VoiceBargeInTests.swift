import XCTest
import AVFoundation
@testable import AgyPetApp

final class VoiceBargeInTests: XCTestCase {

    // MARK: - 1. AEC-Aware Threshold Math

    func testBuiltInSpeakerWithAECAllowsNormalSpeechAndRejectsResidualEcho() {
        let tuning = VoiceSessionEngine.BargeInTuning()
        let quietFloor: Float = 0.0035

        // Across loud TTS playback (outputRMS 0.7..1.0), effective threshold stays in 0.115..0.160
        for outputRMS in [0.0, 0.5, 0.7, 0.85, 1.0] {
            let thresh = tuning.effectiveThreshold(
                topology: .builtInSpeakerAndMic,
                aecEnabled: true,
                outputRMS: outputRMS,
                noiseFloorLinear: quietFloor
            )
            XCTAssertGreaterThanOrEqual(thresh, 0.115, "outputRMS=\(outputRMS)")
            XCTAssertLessThanOrEqual(thresh, 0.165, "outputRMS=\(outputRMS)")

            // Normal speaking voice (~linear RMS 0.02..0.045 -> normRMS 0.17..0.3825) reliably breaks through
            let softSpeechNorm = Double(Float(0.020) * 8.5) // 0.17
            let normalSpeechNorm = Double(Float(0.035) * 8.5) // 0.2975
            XCTAssertGreaterThan(softSpeechNorm, thresh, "Soft speech must exceed threshold at outputRMS=\(outputRMS)")
            XCTAssertGreaterThan(normalSpeechNorm, thresh, "Normal speech must exceed threshold at outputRMS=\(outputRMS)")

            // Typical VPIO residual echo (~linear RMS 0.004..0.011 -> normRMS 0.034..0.0935) stays below
            let residualEchoNorm = Double(Float(0.011) * 8.5) // 0.0935
            XCTAssertLessThan(residualEchoNorm, thresh, "Residual echo must stay below threshold at outputRMS=\(outputRMS)")
        }
    }

    func testBuiltInSpeakerWithoutAECPreservesHighEchoProtection() {
        let tuning = VoiceSessionEngine.BargeInTuning()
        let quietFloor: Float = 0.0035

        let threshAt08 = tuning.effectiveThreshold(
            topology: .builtInSpeakerAndMic,
            aecEnabled: false,
            outputRMS: 0.8,
            noiseFloorLinear: quietFloor
        )
        let threshAt10 = tuning.effectiveThreshold(
            topology: .builtInSpeakerAndMic,
            aecEnabled: false,
            outputRMS: 1.0,
            noiseFloorLinear: quietFloor
        )
        XCTAssertEqual(threshAt08, 0.44, accuracy: 0.001)
        XCTAssertEqual(threshAt10, 0.55, accuracy: 0.001)
    }

    func testHeadphonesUseLowThresholdIndependentOfPlaybackRMS() {
        let tuning = VoiceSessionEngine.BargeInTuning()
        let quietFloor: Float = 0.002

        for topo in [VoiceSessionEngine.AudioTopology.bluetoothHeadset, .wiredHeadphones] {
            let base = tuning.baseThreshold(topology: topo, aecEnabled: false, outputRMS: 1.0)
            XCTAssertEqual(base, tuning.headphoneRMSThreshold, accuracy: 0.0001)

            let eff = tuning.effectiveThreshold(
                topology: topo,
                aecEnabled: false,
                outputRMS: 1.0,
                noiseFloorLinear: quietFloor
            )
            XCTAssertLessThan(eff, 0.08)
        }
    }

    // MARK: - 2. Noise Floor Freeze (No Self-Reinforcing Ratchet)

    func testNoiseFloorIsStrictlyFrozenDuringActivePlayback() {
        let tuning = VoiceSessionEngine.BargeInTuning()
        var evaluator = VoiceSessionEngine.BargeInFrameEvaluator()
        let initialFloor = evaluator.noiseFloorLinear

        // Feed 200 non-voice frames with elevated residual echo / sub-threshold energy during loud playback
        for _ in 0..<200 {
            let decision = evaluator.evaluateBargeInFrame(
                linearRMS: 0.014, // normRMS = 0.119 < 0.136 at outputRMS=0.85
                zcr: 0.10,
                extSpeechProb: nil,
                topology: .builtInSpeakerAndMic,
                aecEnabled: true,
                outputRMS: 0.85,
                tuning: tuning
            )
            XCTAssertFalse(decision.isVoiceFrame)
            XCTAssertFalse(decision.triggered)
        }
        XCTAssertEqual(evaluator.noiseFloorLinear, initialFloor, accuracy: 1e-6)

        // Direct ambient updater must also refuse updates while playbackActive == true
        evaluator.updateAmbientNoiseFloor(linearRMS: 0.012, playbackActive: true)
        XCTAssertEqual(evaluator.noiseFloorLinear, initialFloor, accuracy: 1e-6)

        // When playback is inactive, quiet ambient noise adapts smoothly, while loud speech is ignored
        evaluator.updateAmbientNoiseFloor(linearRMS: 0.040, playbackActive: false)
        XCTAssertEqual(evaluator.noiseFloorLinear, initialFloor, accuracy: 1e-6)

        for _ in 0..<30 {
            evaluator.updateAmbientNoiseFloor(linearRMS: 0.0022, playbackActive: false)
        }
        XCTAssertLessThan(evaluator.noiseFloorLinear, initialFloor)
        XCTAssertGreaterThanOrEqual(evaluator.noiseFloorLinear, VoiceSessionEngine.BargeInFrameEvaluator.minNoiseFloorLinear)
    }

    // MARK: - 3. Frame Timing & Gap Tolerance for Short Chinese Interjections

    func testShortChineseInterjectionWithSyllableGapsTriggersBargeIn() {
        let tuning = VoiceSessionEngine.BargeInTuning()
        XCTAssertEqual(tuning.sustainedSpeechMs, 240)
        XCTAssertEqual(tuning.requiredSpeechFrames, 12)
        XCTAssertEqual(tuning.maxGapFrames, 6)

        var evaluator = VoiceSessionEngine.BargeInFrameEvaluator()

        // Simulate "等一下": 5 speech frames (100ms), 5 gap frames (100ms <= 120ms),
        // 4 speech frames (80ms), 4 gap frames (80ms <= 120ms), 3 speech frames (60ms) -> 12 frames total!
        let pattern: [(voice: Bool, count: Int)] = [
            (true, 5),
            (false, 5),
            (true, 4),
            (false, 4),
            (true, 3)
        ]

        var triggeredAtStep = -1
        var step = 0
        for segment in pattern {
            for _ in 0..<segment.count {
                step += 1
                let decision = evaluator.evaluateBargeInFrame(
                    linearRMS: segment.voice ? 0.025 : 0.005, // 0.2125 normRMS vs 0.0425
                    zcr: 0.12,
                    extSpeechProb: nil,
                    topology: .builtInSpeakerAndMic,
                    aecEnabled: true,
                    outputRMS: 0.90,
                    tuning: tuning
                )
                if decision.triggered && triggeredAtStep < 0 {
                    triggeredAtStep = step
                }
            }
        }
        XCTAssertEqual(triggeredAtStep, 21, "Should trigger on the 12th accumulated speech frame across brief syllable gaps")
    }

    func testTransientCoughOrKeystrokeResetsCleanlyWithoutTriggering() {
        let tuning = VoiceSessionEngine.BargeInTuning()
        var evaluator = VoiceSessionEngine.BargeInFrameEvaluator()

        // 5 voice frames (100ms burst) followed by 7 silent frames (140ms > maxGapFrames 6)
        for _ in 0..<5 {
            let d = evaluator.evaluateBargeInFrame(
                linearRMS: 0.035,
                zcr: 0.12,
                extSpeechProb: nil,
                topology: .builtInSpeakerAndMic,
                aecEnabled: true,
                outputRMS: 0.85,
                tuning: tuning
            )
            XCTAssertFalse(d.triggered)
        }
        XCTAssertEqual(evaluator.speechFrames, 5)

        for _ in 0..<7 {
            let d = evaluator.evaluateBargeInFrame(
                linearRMS: 0.004,
                zcr: 0.12,
                extSpeechProb: nil,
                topology: .builtInSpeakerAndMic,
                aecEnabled: true,
                outputRMS: 0.85,
                tuning: tuning
            )
            XCTAssertFalse(d.triggered)
        }
        XCTAssertEqual(evaluator.speechFrames, 0)
        XCTAssertEqual(evaluator.gapFrames, 0)
    }

    // MARK: - 4. Stale-PCM / Stale-Start / Stale-End Race Guards

    func testBarePCMNeverAutoStartsPlaybackWhenIdle() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-bargein-test-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL)
        let engine = VoiceSessionEngine(diagLogger: logger)
        defer { engine.shutdown() }

        let dummyPCM = Data(repeating: 0x01, count: 640)
        engine.enqueueStreamPCM(dummyPCM, gen: nil)
        engine.enqueueStreamPCM(dummyPCM, gen: 0)
        engine.enqueueStreamPCM(dummyPCM, gen: 5)

        // Allow audioQueue to drain
        let drained = expectation(description: "audioQueue drained")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            drained.fulfill()
        }
        wait(for: [drained], timeout: 2.0)

        XCTAssertFalse(engine.isPlayingStream, "Bare PCM must NEVER auto-start playback when not playing")
        logger.flushForTesting()

        let contents = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(contents.contains("event=stale_drop"))
        XCTAssertTrue(contents.contains("detail=pcm_not_playing"))
    }

    func testAbortedGenRejectsDelayedStartPCMAndEnd() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-bargein-test-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL)
        let engine = VoiceSessionEngine(diagLogger: logger)
        defer { engine.shutdown() }

        // Simulate barge-in / abort on turn gen 7
        _ = engine.stopStreamPlayback(reason: "barge_in", abortedGen: 7)
        XCTAssertEqual(engine.currentAbortedPlaybackGen, 7)
        XCTAssertFalse(engine.isActivePlayingGen(7))

        // Delayed next-sentence start, trailing PCM, and end for gen <= 7 must all be rejected
        engine.beginStreamPlayback(gen: 7, sampleRate: 24000, channels: 1, interrupt: false)
        engine.beginStreamPlayback(gen: 6, sampleRate: 24000, channels: 1, interrupt: true)
        engine.enqueueStreamPCM(Data(repeating: 0x02, count: 640), gen: 7)
        engine.finishStreamPlayback(gen: 7)

        let drained = expectation(description: "audioQueue drained")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            drained.fulfill()
        }
        wait(for: [drained], timeout: 2.0)

        XCTAssertFalse(engine.isPlayingStream, "Delayed stream_tts_start/PCM for aborted gen must not restart playback")
        logger.flushForTesting()

        let contents = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(contents.contains("detail=begin_aborted_gen"))
        XCTAssertTrue(contents.contains("detail=pcm_aborted_gen"))
        XCTAssertTrue(contents.contains("detail=end_aborted_gen"))

        // Reset generation state (e.g. daemon reconnect) clears aborted watermark cleanly
        engine.resetPlaybackGenerationState()
        XCTAssertEqual(engine.currentAbortedPlaybackGen, 0)
    }

    // MARK: - 5. Diagnostic Logger Bounded Rotation

    func testDiagnosticLoggerRotatesAndFormatsRequiredFields() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-diaglog-test-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        let backupURL = URL(fileURLWithPath: logURL.path + ".1")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL, maxBytes: 4096)
        for i in 0..<60 {
            logger.log(VoiceSessionEngine.BargeInDiagRecord(
                timestampEpochSec: 1700000000.0 + Double(i),
                event: i == 59 ? .bargeInTrigger : .vadTick,
                topology: .builtInSpeakerAndMic,
                aecEnabled: true,
                normRMS: 0.215,
                outputRMS: 0.820,
                effectiveThresh: 0.1312,
                noiseFloor: 0.0035,
                speechFrames: i % 12,
                gen: 9,
                playedMs: i * 100,
                detail: nil
            ))
        }
        logger.flushForTesting()

        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupURL.path), "Log should rotate once exceeding maxBytes")

        let attrs = try FileManager.default.attributesOfItem(atPath: logURL.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertLessThanOrEqual(size, 4096)

        let text = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(text.contains("event=barge_in_trigger"))
        XCTAssertTrue(text.contains("topology=builtin_speaker_mic"))
        XCTAssertTrue(text.contains("aec=true"))
        XCTAssertTrue(text.contains("normRMS=0.2150"))
        XCTAssertTrue(text.contains("outputRMS=0.8200"))
        XCTAssertTrue(text.contains("effectiveThresh=0.1312"))
        XCTAssertTrue(text.contains("noiseFloor=0.0035"))
        XCTAssertTrue(text.contains("speechFrames="))
        XCTAssertTrue(text.contains("gen=9"))
        XCTAssertTrue(text.contains("playedMs=5900"))
    }

    // MARK: - 6. External AudioManager Playback Full-Duplex Barge-In

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T

        init(_ value: T) {
            self.storage = value
        }

        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&storage)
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

    func testExternalPlaybackPinnedDuplexTriggersBargeInOnSustainedSpeech() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-ext-bargein-pos-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL)
        let engine = VoiceSessionEngine(diagLogger: logger, disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let fired = expectation(description: "onBargeIn invoked for external playback")
        let resultBox = LockedBox<(playedMs: Int, gen: UInt64)>((-1, 999))
        engine.onBargeIn = { playedMs, turnGen in
            resultBox.withLock { $0 = (playedMs, turnGen) }
            fired.fulfill()
        }

        engine.setDuplexSessionPinned(true)
        engine.setExternalPlaybackActive(true)
        engine.setExternalOutputRMS(0.70)

        // Allow audioQueue to arm the input tap
        let armed = expectation(description: "audioQueue armed tap")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
            armed.fulfill()
        }
        wait(for: [armed], timeout: 2.0)
        XCTAssertTrue(engine.isCapturing, "Pinned duplex session should arm input tap during external playback")
        XCTAssertTrue(engine.isExternalPlaybackActive)

        // Feed 16 x 20ms frames (320ms > 240ms sustainedSpeechMs) of clear speech (~0.36 normRMS)
        var phase = 0.0
        for _ in 0..<16 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }

        wait(for: [fired], timeout: 2.0)
        let res = resultBox.withLock { $0 }
        XCTAssertEqual(res.playedMs, 0)
        XCTAssertEqual(res.gen, 0)
        XCTAssertFalse(engine.isExternalPlaybackActive, "External playback flag must clear on barge-in commit")

        logger.flushForTesting()
        let contents = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(contents.contains("event=barge_in_trigger"))
        XCTAssertTrue(contents.contains("detail=external_playback"))
    }

    func testExternalPlaybackWithoutDuplexPinDoesNotTriggerBargeIn() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-ext-bargein-unpinned-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL)
        let engine = VoiceSessionEngine(diagLogger: logger, disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let countBox = LockedBox<Int>(0)
        engine.onBargeIn = { _, _ in
            countBox.withLock { $0 += 1 }
        }

        // Non-chat external playback (isDuplexSessionPinned == false)
        engine.setExternalPlaybackActive(true)

        var phase = 0.0
        for _ in 0..<25 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.08, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }

        let settled = expectation(description: "main actor drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            settled.fulfill()
        }
        wait(for: [settled], timeout: 2.0)

        XCTAssertEqual(countBox.withLock { $0 }, 0, "External playback without pinned duplex session must not trigger barge-in")
        XCTAssertTrue(engine.isExternalPlaybackActive)
        XCTAssertFalse(engine.isCapturing, "Non-chat external playback must not arm input tap")
    }

    func testExternalPlaybackRejectsResidualEchoAndAppliesDefaultOutputRMS() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-ext-bargein-echo-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL)
        let engine = VoiceSessionEngine(diagLogger: logger, disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let countBox = LockedBox<Int>(0)
        let loudFired = expectation(description: "loud speech breaks through non-AEC threshold")
        engine.onBargeIn = { _, _ in
            let next = countBox.withLock { count -> Int in
                count += 1
                return count
            }
            if next == 1 {
                loudFired.fulfill()
            }
        }

        engine.setDuplexSessionPinned(true)
        engine.setExternalPlaybackActive(true)
        engine.setExternalOutputRMS(0.85)

        // 1. Sub-threshold residual echo under VPIO AEC (normRMS ~0.072 < 0.136) must NOT trigger
        var phase = 0.0
        for _ in 0..<30 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.012, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }

        // 2. Without live metering (conservative default outputRMS = 0.75) and aecEnabled = false
        //    (effectiveThresh = 0.75 * 0.55 = 0.4125), moderate echo (~0.27 normRMS) must NOT trigger
        engine.setExternalPlaybackActive(false)
        engine.setExternalPlaybackActive(true)
        for _ in 0..<30 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.045, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }

        let quietSettled = expectation(description: "echo check drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
            quietSettled.fulfill()
        }
        wait(for: [quietSettled], timeout: 2.0)
        XCTAssertEqual(countBox.withLock { $0 }, 0, "Residual echo and sub-threshold noise must not trigger external barge-in")

        // 3. Strong near-field speech (~0.54 normRMS > 0.4125) DOES break through
        for _ in 0..<18 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.09, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }
        wait(for: [loudFired], timeout: 2.0)
        XCTAssertEqual(countBox.withLock { $0 }, 1)
    }

    func testExternalPlaybackBargeInDoesNotDoubleFireAndRearmsOnNextBurst() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-ext-bargein-once-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL)
        let engine = VoiceSessionEngine(diagLogger: logger, disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let countBox = LockedBox<Int>(0)
        let firstFire = expectation(description: "first external burst fires once")
        let secondFire = expectation(description: "second external burst re-arms and fires once")
        engine.onBargeIn = { _, _ in
            let next = countBox.withLock { count -> Int in
                count += 1
                return count
            }
            if next == 1 {
                firstFire.fulfill()
            } else if next == 2 {
                secondFire.fulfill()
            }
        }

        engine.setDuplexSessionPinned(true)
        engine.setExternalPlaybackActive(true)

        // Feed 40 x 20ms frames (800ms > 3x sustainedSpeechMs) continuously in the same burst
        var phase = 0.0
        for _ in 0..<40 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }

        wait(for: [firstFire], timeout: 2.0)
        let settleFirst = expectation(description: "verify no duplicate callback")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            settleFirst.fulfill()
        }
        wait(for: [settleFirst], timeout: 2.0)
        XCTAssertEqual(countBox.withLock { $0 }, 1, "Barge-in must not double-fire for the same external playback burst")

        // New external playback burst cleanly re-arms barge-in
        engine.setExternalPlaybackActive(false)
        engine.setExternalPlaybackActive(true)
        for _ in 0..<18 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        wait(for: [secondFire], timeout: 2.0)
        XCTAssertEqual(countBox.withLock { $0 }, 2)
    }

    func testExternalPlaybackRespectsAsyncBargeInValidator() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-ext-bargein-val-\(UUID().uuidString)", isDirectory: true)
        let logURL = tmpDir.appendingPathComponent("voice-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let logger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: logURL)
        let engine = VoiceSessionEngine(diagLogger: logger, disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let countBox = LockedBox<Int>(0)
        let allowExpectation = expectation(description: "validator allowed barge-in")
        engine.onBargeIn = { _, _ in
            countBox.withLock { $0 += 1 }
            allowExpectation.fulfill()
        }

        // First reject via validator (e.g., neural VAD rejects non-speech)
        let rejectCalled = expectation(description: "rejecting validator called")
        engine.bargeInValidator = { _ in
            rejectCalled.fulfill()
            return false
        }

        engine.setDuplexSessionPinned(true)
        engine.setExternalPlaybackActive(true)

        var phase = 0.0
        for _ in 0..<16 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        wait(for: [rejectCalled], timeout: 2.0)

        let afterReject = expectation(description: "settled after rejection")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            afterReject.fulfill()
        }
        wait(for: [afterReject], timeout: 2.0)
        XCTAssertEqual(countBox.withLock { $0 }, 0)
        XCTAssertTrue(engine.isExternalPlaybackActive, "Rejected validation must keep external playback armed")

        // Now allow via validator
        engine.bargeInValidator = { _ in true }
        for _ in 0..<16 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        wait(for: [allowExpectation], timeout: 2.0)
        XCTAssertEqual(countBox.withLock { $0 }, 1)

        logger.flushForTesting()
        let contents = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        XCTAssertTrue(contents.contains("event=barge_in_rejected"))
        XCTAssertTrue(contents.contains("event=barge_in_trigger"))
        XCTAssertTrue(contents.contains("detail=external_playback"))
    }

    func testThinkingSupplementWatchTriggersWithPreRollForLockedSpeaker() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let seedBox = LockedBox<Data?>(nil)
        let fired = expectation(description: "thinking supplement fired for locked owner")
        engine.onThinkingSupplementDetected = { seed in
            seedBox.withLock { $0 = seed }
            fired.fulfill()
        }
        engine.isSpeakerLockValidationActive = true
        engine.detailedBargeInValidator = { _ in .allowed }

        engine.setDuplexSessionPinned(true)
        engine.setTurnProcessing(true)

        var phase = 0.0
        // Feed 22 frames (~440ms, exceeding 380ms thinking supplement threshold)
        for _ in 0..<22 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }

        wait(for: [fired], timeout: 2.0)
        let capturedBytes = seedBox.withLock { $0?.count ?? 0 }
        // At 16kHz Int16 (32,000 bytes/sec), 440ms is ~14,080 bytes
        XCTAssertGreaterThanOrEqual(capturedBytes, 10_000, "Thinking supplement must preserve full opening pre-roll PCM16")
    }

    func testThinkingSupplementWatchIgnoresNonOwnerMismatch() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let firedCount = LockedBox<Int>(0)
        engine.onThinkingSupplementDetected = { _ in
            firedCount.withLock { $0 += 1 }
        }
        let validatorCalled = expectation(description: "validator called and rejected mismatch")
        engine.isSpeakerLockValidationActive = true
        engine.detailedBargeInValidator = { _ in
            validatorCalled.fulfill()
            return .rejectedMismatch
        }

        engine.setDuplexSessionPinned(true)
        engine.setTurnProcessing(true)

        var phase = 0.0
        for _ in 0..<22 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }

        wait(for: [validatorCalled], timeout: 2.0)
        let settle = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { settle.fulfill() }
        wait(for: [settle], timeout: 2.0)
        XCTAssertEqual(firedCount.withLock { $0 }, 0, "Non-owner mismatch during .thinking must NOT interrupt thinking")
    }

    func testSpeakerLockBargeInAlignsTo360msAndRetriesInsufficientSpeech() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let probeCalls = LockedBox<Int>(0)
        let firstReject = expectation(description: "first probe returned insufficient_speech")
        let bargeInAllowed = expectation(description: "second probe allowed barge-in")

        engine.isSpeakerLockValidationActive = true
        engine.detailedBargeInValidator = { _ in
            let n = probeCalls.withLock {
                $0 += 1
                return $0
            }
            if n == 1 {
                firstReject.fulfill()
                return .rejectedInsufficientSpeech
            }
            return .allowed
        }
        engine.onBargeIn = { _, _ in
            bargeInAllowed.fulfill()
        }

        engine.setDuplexSessionPinned(true)
        engine.setExternalPlaybackActive(true)

        // 12 frames (240ms) MUST NOT trigger probe yet while speakerLock is active (requires 18 frames = 360ms)
        var phase = 0.0
        for _ in 0..<12 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        XCTAssertEqual(probeCalls.withLock { $0 }, 0, "Speaker-locked barge-in should wait for 360ms before first probe")

        // 8 more frames (total 20 frames = 400ms) triggers probe #1 -> insufficient_speech
        for _ in 0..<8 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        wait(for: [firstReject], timeout: 2.0)

        // Another 20 frames triggers probe #2 -> allowed
        for _ in 0..<20 {
            let buf = makeSynthetic16kMonoPCMBuffer(amplitude: 0.06, phaseOffset: &phase)
            engine.processTapBufferForTesting(buf, topology: .builtInSpeakerAndMic, aecEnabled: true)
        }
        wait(for: [bargeInAllowed], timeout: 2.0)
        XCTAssertEqual(probeCalls.withLock { $0 }, 2)
    }

    func testStitchSupplementalUtterancesHandlesPunctuationAndOverlap() {
        XCTAssertEqual(
            AppDelegate.stitchSupplementalUtterances(["帮我查一下", "生产集群的支付日志"]),
            "帮我查一下，生产集群的支付日志"
        )
        XCTAssertEqual(
            AppDelegate.stitchSupplementalUtterances(["帮我查一下，", "最近十分钟的报错", "只要 500 的"]),
            "帮我查一下，最近十分钟的报错，只要 500 的"
        )
        XCTAssertEqual(
            AppDelegate.stitchSupplementalUtterances(["帮我查一下", "帮我查一下生产集群日志"]),
            "帮我查一下生产集群日志"
        )
        XCTAssertEqual(
            AppDelegate.stitchSupplementalUtterances(["check", "status"]),
            "check status"
        )
    }

    func testStartInputCapturePreserveIdleClockAllows90sHibernate() async {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let hibernated = expectation(description: "hibernated after 90s even after L1 silent recycle")
        engine.onMicGuardStateChanged = { state, _ in
            if state == .hibernated {
                hibernated.fulfill()
            }
        }

        _ = await engine.startInputCapture(keepAliveForDuplex: true, preserveIdleClock: false, consumer: { _ in })
        let baseUptime = ProcessInfo.processInfo.systemUptime
        engine.setLastUserSpeechUptimeForTesting(baseUptime - 95.0)

        // Simulate L1 bystander silent recycle with preserveIdleClock: true -> MUST NOT reset idle clock!
        _ = await engine.startInputCapture(keepAliveForDuplex: true, preserveIdleClock: true, consumer: { _ in })
        engine.runMicGuardTickForTesting(nowUptime: baseUptime)

        await fulfillment(of: [hibernated], timeout: 2.0)
        XCTAssertEqual(engine.currentMicGuardState, .hibernated)
    }
}
