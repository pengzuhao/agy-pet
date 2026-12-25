import XCTest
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
}
