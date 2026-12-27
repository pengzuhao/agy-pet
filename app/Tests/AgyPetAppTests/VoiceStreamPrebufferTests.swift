import XCTest
import AVFoundation
@testable import AgyPetApp

final class VoiceStreamPrebufferTests: XCTestCase {

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func set(_ newValue: T) {
            lock.lock()
            defer { lock.unlock() }
            value = newValue
        }
        var current: T {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func makePCM16Data(amplitude: Float = 0.25, durationMs: Int, sampleRate: Int = 24000) -> Data {
        let sampleCount = max(1, (sampleRate * durationMs) / 1000)
        var data = Data(capacity: sampleCount * 2)
        let twoPiOverSR = (2.0 * Double.pi * 440.0) / Double(sampleRate)
        var phase = 0.0
        for _ in 0..<sampleCount {
            let v = max(-1.0, min(1.0, amplitude * Float(sin(phase))))
            var s = Int16(v * 32767.0).littleEndian
            withUnsafeBytes(of: &s) { data.append(contentsOf: $0) }
            phase += twoPiOverSR
        }
        return data
    }

    func testStreamPrebufferPolicyByKind() {
        XCTAssertEqual(AppDelegate.streamPrebufferMs(forKind: "report"), 800)
        XCTAssertEqual(AppDelegate.streamPrebufferMs(forKind: "speech"), 240)
        XCTAssertEqual(AppDelegate.streamPrebufferMs(forKind: "chat"), 240)
        XCTAssertEqual(AppDelegate.streamPrebufferMs(forKind: nil), 240)
        XCTAssertEqual(AppDelegate.streamPrebufferMs(forKind: ""), 240)

        XCTAssertEqual(VoiceSessionEngine.prebufferSafetyTimeoutSeconds(forPrebufferMs: 0), 0.6, accuracy: 0.001)
        XCTAssertEqual(VoiceSessionEngine.prebufferSafetyTimeoutSeconds(forPrebufferMs: 240), 0.64, accuracy: 0.001)
        XCTAssertEqual(VoiceSessionEngine.prebufferSafetyTimeoutSeconds(forPrebufferMs: 800), 1.2, accuracy: 0.001)
    }

    func testPrebufferHoldsBelowThresholdAndStartsAtThresholdWithoutReenteringOnContinuation() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        engine.beginStreamPlayback(gen: 1, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 240)
        engine.flushAudioQueueForTesting()

        XCTAssertTrue(engine.isPlayingStream)
        XCTAssertTrue(engine.isStreamPrebuffering)
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting)
        XCTAssertEqual(engine.prebufferTargetSamplesForTesting, 5760)
        XCTAssertEqual(engine.currentPlayedMs, 0)

        // Feed two 85ms frames (170ms total < 240ms threshold)
        let chunk85ms = makePCM16Data(durationMs: 85, sampleRate: 24000)
        engine.enqueueStreamPCM(chunk85ms, gen: 1)
        engine.enqueueStreamPCM(chunk85ms, gen: 1)
        engine.flushAudioQueueForTesting()

        // Sleep briefly to ensure wall-clock elapsed time does NOT inflate playedMs while prebuffering
        Thread.sleep(forTimeInterval: 0.06)

        XCTAssertTrue(engine.isStreamPrebuffering, "Expected engine to remain prebuffering at 170ms < 240ms")
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting, "Player must not start before threshold is met")
        XCTAssertEqual(engine.scheduledStreamBuffersCountForTesting, 2)
        XCTAssertEqual(engine.currentPlayedMs, 0, "playedMs MUST remain 0 while prebuffering")

        // Feed a third 85ms frame (255ms total >= 240ms threshold) -> releases prebuffer and starts playback
        engine.enqueueStreamPCM(chunk85ms, gen: 1)
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.isStreamPrebuffering, "Prebuffer must release once queued samples >= 240ms")
        XCTAssertTrue(engine.isStreamPlayerStartedForTesting, "Player must start immediately on threshold crossing")
        XCTAssertEqual(engine.scheduledStreamBuffersCountForTesting, 3)

        // Seamless multi-sentence continuation in the same gen must NOT re-enter prebuffering
        engine.beginStreamPlayback(gen: 1, sampleRate: 24000, channels: 1, interrupt: false, prebufferMs: 240)
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.isStreamPrebuffering, "Seamless continuation must not re-enter prebuffering")
        XCTAssertTrue(engine.isStreamPlayerStartedForTesting)
    }

    func testShortUtteranceReleasesPrebufferImmediatelyOnFinishAndCompletesCleanly() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        let finishedExp = expectation(description: "onStreamPlaybackFinished fired")
        let finishedBox = LockedBox<(gen: UInt64, playedMs: Int)>((0, -1))
        engine.onStreamPlaybackFinished = { gen, playedMs in
            finishedBox.set((gen, playedMs))
            finishedExp.fulfill()
        }

        // Start with 240ms prebuffer and enqueue only 100ms of audio
        engine.beginStreamPlayback(gen: 2, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 240)
        engine.enqueueStreamPCM(makePCM16Data(durationMs: 100, sampleRate: 24000), gen: 2)
        engine.flushAudioQueueForTesting()

        XCTAssertTrue(engine.isStreamPrebuffering)
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting)
        XCTAssertEqual(engine.currentPlayedMs, 0)

        // End-of-stream arrives before reaching 240ms -> must release prebuffer and start playback immediately
        engine.finishStreamPlayback(gen: 2)
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.isStreamPrebuffering, "Short utterance must exit prebuffering on finishStreamPlayback")
        XCTAssertTrue(engine.isStreamPlayerStartedForTesting, "Short utterance must start playing immediately before draining")
        XCTAssertTrue(engine.isPlayingStream, "Turn remains active until queued buffer finishes playing")

        // Simulate CoreAudio `.dataPlayedBack` completion callback
        engine.completeAllScheduledBuffersForTesting()
        wait(for: [finishedExp], timeout: 2.0)

        XCTAssertFalse(engine.isPlayingStream)
        XCTAssertFalse(engine.isStreamPrebuffering)
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting)
        XCTAssertEqual(finishedBox.current.gen, 2)
        XCTAssertEqual(finishedBox.current.playedMs, 100)
    }

    func testBargeInDuringPrebufferingResetsCleanlyAndStaleSafetyTimerDoesNotAffectNextTurn() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        // Turn 1: fast safety timer (80ms) while prebuffering 240ms
        engine.prebufferSafetyTimeoutOverrideForTesting = 0.08
        engine.beginStreamPlayback(gen: 10, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 240)
        engine.enqueueStreamPCM(makePCM16Data(durationMs: 100, sampleRate: 24000), gen: 10)
        engine.flushAudioQueueForTesting()

        Thread.sleep(forTimeInterval: 0.03)
        XCTAssertTrue(engine.isStreamPrebuffering)
        XCTAssertEqual(engine.currentPlayedMs, 0)

        // Barge-in / stop during prebuffering
        let interruptedPlayedMs = engine.stopStreamPlayback(reason: "barge_in", abortedGen: 10)
        engine.flushAudioQueueForTesting()

        XCTAssertEqual(interruptedPlayedMs, 0, "Barge-in during prebuffering must report playedMs == 0")
        XCTAssertFalse(engine.isPlayingStream)
        XCTAssertFalse(engine.isStreamPrebuffering)
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting)
        XCTAssertEqual(engine.scheduledStreamBuffersCountForTesting, 0)
        XCTAssertEqual(engine.currentPlayedMs, 0)

        // Immediately start Turn 2 with longer prebuffer (800ms) and longer safety timeout (600ms)
        engine.prebufferSafetyTimeoutOverrideForTesting = 0.60
        engine.beginStreamPlayback(gen: 11, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 800)
        engine.enqueueStreamPCM(makePCM16Data(durationMs: 100, sampleRate: 24000), gen: 11)
        engine.flushAudioQueueForTesting()

        // Wait past Turn 1's 80ms safety timer deadline (150ms < Turn 2's 600ms timeout)
        let waitPastTurn1Timer = expectation(description: "wait past Turn 1 safety timer")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
            waitPastTurn1Timer.fulfill()
        }
        wait(for: [waitPastTurn1Timer], timeout: 2.0)
        engine.flushAudioQueueForTesting()

        XCTAssertTrue(engine.isPlayingStream)
        XCTAssertTrue(engine.isStreamPrebuffering, "Turn 1's stale safety timer must NOT release Turn 2's prebuffer")
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting)
        XCTAssertEqual(engine.currentPlayedMs, 0)
    }

    func testSafetyTimerReleasesPrebufferWithBufferedChunkAndWithZeroChunks() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        // Case A: 1 buffered chunk (< threshold) -> safety timer releases and starts playback
        engine.prebufferSafetyTimeoutOverrideForTesting = 0.06
        engine.beginStreamPlayback(gen: 20, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 800)
        engine.enqueueStreamPCM(makePCM16Data(durationMs: 85, sampleRate: 24000), gen: 20)
        engine.flushAudioQueueForTesting()
        XCTAssertTrue(engine.isStreamPrebuffering)
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting)

        let timerAExp = expectation(description: "safety timer A fired")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { timerAExp.fulfill() }
        wait(for: [timerAExp], timeout: 2.0)
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.isStreamPrebuffering, "Safety timer must release prebuffer")
        XCTAssertTrue(engine.isStreamPlayerStartedForTesting, "Safety timer with >=1 buffered chunk must start player")

        _ = engine.stopStreamPlayback(reason: "next_case", abortedGen: 20)
        engine.flushAudioQueueForTesting()

        // Case B: 0 buffered chunks -> safety timer releases gate, keeping playedMs == 0 until first chunk plays immediately
        engine.prebufferSafetyTimeoutOverrideForTesting = 0.06
        engine.beginStreamPlayback(gen: 21, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 800)
        engine.flushAudioQueueForTesting()
        XCTAssertTrue(engine.isStreamPrebuffering)

        let timerBExp = expectation(description: "safety timer B fired")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { timerBExp.fulfill() }
        wait(for: [timerBExp], timeout: 2.0)
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.isStreamPrebuffering, "Safety timer must release prebuffer gate even with 0 chunks")
        XCTAssertFalse(engine.isStreamPlayerStartedForTesting, "Player waits for first PCM chunk")
        XCTAssertEqual(engine.currentPlayedMs, 0)

        engine.enqueueStreamPCM(makePCM16Data(durationMs: 85, sampleRate: 24000), gen: 21)
        engine.flushAudioQueueForTesting()
        XCTAssertTrue(engine.isStreamPlayerStartedForTesting, "Very next PCM chunk after gate release must play immediately")
    }
}
