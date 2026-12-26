import XCTest
@testable import AgyPetApp

final class SmartEndpointEngineTests: XCTestCase {

    private let baseTime = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - 1. Crisp Short Confirmations & Complete Questions Commit Quickly

    func testCrispShortConfirmationsAndQuestionsCommitQuickly() {
        let samples = ["好的", "今天天气怎么样", "帮我查一下日志吧"]
        for phrase in samples {
            XCTAssertEqual(
                SmartEndpointEngine.classifyCompleteness(phrase),
                .completeCrisp,
                "Expected crisp completeness for '\(phrase)'"
            )

            let engine = SmartEndpointEngine()
            engine.beginUtterance(at: baseTime)
            engine.ingestVAD(isSpeech: true, at: baseTime)
            engine.ingestPartialTranscript(phrase, at: baseTime.addingTimeInterval(0.30))
            engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(0.35))

            // Still too early at +0.50s after speech ended -> must not commit or flash waitMore
            let early = engine.evaluate(now: baseTime.addingTimeInterval(0.85))
            XCTAssertFalse(early.shouldCommit, "Should not commit too early for '\(phrase)'")
            XCTAssertFalse(early.shouldShowWaitMore, "Crisp phrase '\(phrase)' should not flash waitMore")
            XCTAssertFalse(early.shouldQueryTurnDetect, "Crisp phrase '\(phrase)' should not need turn-detect")

            // Commits promptly once audio & text quiet pass ~0.72s
            let ready = engine.evaluate(now: baseTime.addingTimeInterval(1.10))
            XCTAssertTrue(ready.shouldCommit, "Expected quick commit for '\(phrase)'")
            XCTAssertEqual(ready.completeness, .completeCrisp)
            XCTAssertFalse(ready.shouldShowWaitMore)
        }
    }

    // MARK: - 2. Incomplete Tails & Apple Auto-Period Hold Patiently

    func testIncompleteTailsAndAppleAutoPeriodHoldPatiently() {
        let incompleteSamples = [
            "因为",
            "帮我把",
            "你看看这个是不是",
            "我想问一下。",
            "明天我们去公园，",
            "帮我查一下（生产环境",
            "请看一下《发布文档",
            "check the logs and",
            "please open the",
            "那个吧",
            "然后呢"
        ]

        for phrase in incompleteSamples {
            XCTAssertEqual(
                SmartEndpointEngine.classifyCompleteness(phrase),
                .holdingForContinuation,
                "Expected holdingForContinuation for '\(phrase)'"
            )

            let engine = SmartEndpointEngine()
            engine.beginUtterance(at: baseTime)
            engine.ingestVAD(isSpeech: true, at: baseTime)
            engine.ingestPartialTranscript(phrase, at: baseTime.addingTimeInterval(0.30))
            engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(0.35))

            // At +1.50s quiet, must still hold patiently and show waitMore hint
            let midPause = engine.evaluate(now: baseTime.addingTimeInterval(1.85))
            XCTAssertFalse(midPause.shouldCommit, "Incomplete '\(phrase)' must not commit at 1.5s")
            XCTAssertTrue(midPause.shouldShowWaitMore, "Incomplete '\(phrase)' should show waitMore at 1.5s")
            XCTAssertEqual(midPause.waitMoreHint, "等你继续说…")
            XCTAssertGreaterThanOrEqual(midPause.requiredAudioQuietSec, 2.60)
        }
    }

    // MARK: - 3. Noun-"把" Does Not Falsely Hold

    func testNounBaEndingsDoNotFalselyHold() {
        XCTAssertEqual(
            SmartEndpointEngine.classifyCompleteness("客厅里放着一把拖把"),
            .completeNormal,
            "Noun '拖把' must not trigger dangling-preposition '把' hold"
        )
        XCTAssertEqual(
            SmartEndpointEngine.classifyCompleteness("我刚才买了一把"),
            .completeNormal,
            "Noun '一把' in a >=6-unit clause must not trigger '把' hold"
        )
        XCTAssertEqual(
            SmartEndpointEngine.classifyCompleteness("帮我拿一把"),
            .tentativeShort,
            "Short phrase ending in noun '一把' should be tentativeShort, not holdingForContinuation"
        )
        // Contrast: true dangling preposition '把' still holds
        XCTAssertEqual(
            SmartEndpointEngine.classifyCompleteness("帮我把"),
            .holdingForContinuation
        )
    }

    // MARK: - 4. Active VAD Speech Hard Guard

    func testActiveVADSpeechHardGuardNeverCommitsOrQueriesTurnDetect() {
        let engine = SmartEndpointEngine()
        engine.beginUtterance(at: baseTime)
        engine.ingestVAD(isSpeech: true, at: baseTime)
        engine.ingestPartialTranscript("好的", at: baseTime.addingTimeInterval(0.20))

        // Even 10 seconds later while VAD still reports active speech, NEVER commit or query turn-detect
        let whileSpeaking = engine.evaluate(now: baseTime.addingTimeInterval(10.0))
        XCTAssertFalse(whileSpeaking.shouldCommit)
        XCTAssertFalse(whileSpeaking.shouldQueryTurnDetect)
        XCTAssertFalse(whileSpeaking.shouldShowWaitMore)
        XCTAssertEqual(whileSpeaking.sinceSpeechAudioSec, 0.0, accuracy: 1e-6)

        // Turn-detect completion is also ignored while speaking
        let tdReady = engine.applyTurnDetectResult(
            forTranscript: "好的",
            complete: true,
            probability: 0.99,
            recommendedWaitMs: 0,
            at: baseTime.addingTimeInterval(10.0)
        )
        XCTAssertFalse(tdReady)

        // Once final text arrives and speech ends at t+10.0s, trailing silence counts from t+10.0s
        engine.ingestPartialTranscript("好哒", at: baseTime.addingTimeInterval(10.0))
        engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(10.0))
        let justAfterEnd = engine.evaluate(now: baseTime.addingTimeInterval(10.30))
        XCTAssertFalse(justAfterEnd.shouldCommit)
        XCTAssertEqual(justAfterEnd.sinceSpeechAudioSec, 0.30, accuracy: 0.01)

        let afterQuiet = engine.evaluate(now: baseTime.addingTimeInterval(10.80))
        XCTAssertTrue(afterQuiet.shouldCommit)
    }

    // MARK: - 5. Slow Speaking Rate Extends Thresholds

    func testSlowSpeakingRateExtendsRequiredQuietThreshold() {
        let sentence = "今天天气真的很不错" // 8 CJK units -> .completeNormal

        let slowEngine = SmartEndpointEngine()
        slowEngine.beginUtterance(at: baseTime)
        slowEngine.ingestVAD(isSpeech: true, at: baseTime)
        slowEngine.ingestPartialTranscript(sentence, at: baseTime.addingTimeInterval(4.0))
        slowEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(4.5))
        // 8 units / 4.5s = 1.78 units/sec (< 2.1 -> rateFactor 1.38)
        let slowDecision = slowEngine.evaluate(
            now: baseTime.addingTimeInterval(5.5),
            vadSpeechDurationSec: 4.5
        )

        let fastEngine = SmartEndpointEngine()
        fastEngine.beginUtterance(at: baseTime)
        fastEngine.ingestVAD(isSpeech: true, at: baseTime)
        fastEngine.ingestPartialTranscript(sentence, at: baseTime.addingTimeInterval(1.1))
        fastEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(1.2))
        // 8 units / 1.2s = 6.67 units/sec (> 5.0 -> rateFactor 0.86)
        let fastDecision = fastEngine.evaluate(
            now: baseTime.addingTimeInterval(2.2),
            vadSpeechDurationSec: 1.2
        )

        XCTAssertGreaterThan(slowDecision.cadenceScale, 1.30)
        XCTAssertLessThan(fastDecision.cadenceScale, 0.90)
        XCTAssertGreaterThan(slowDecision.requiredAudioQuietSec, fastDecision.requiredAudioQuietSec + 0.50)
        XCTAssertFalse(slowDecision.shouldCommit, "Slow speaker should still be held at 1.0s pause")
    }

    // MARK: - 6. Intra-Utterance Pause Inertia Extends Thresholds

    func testIntraUtterancePauseInertiaExtendsSubsequentPauseThreshold() {
        let sentence = "我打算明天去北京出差"

        let steadyEngine = SmartEndpointEngine()
        steadyEngine.beginUtterance(at: baseTime)
        steadyEngine.ingestVAD(isSpeech: true, at: baseTime)
        steadyEngine.ingestPartialTranscript(sentence, at: baseTime.addingTimeInterval(1.8))
        steadyEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(2.0))
        let steadyDecision = steadyEngine.evaluate(
            now: baseTime.addingTimeInterval(3.0),
            vadSpeechDurationSec: 2.0
        )

        let pausingEngine = SmartEndpointEngine()
        pausingEngine.beginUtterance(at: baseTime)
        // First burst: 0.0 -> 1.0s
        pausingEngine.ingestVAD(isSpeech: true, at: baseTime)
        pausingEngine.ingestPartialTranscript("我打算明天", at: baseTime.addingTimeInterval(0.9))
        pausingEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(1.0))
        // Mid-sentence thinking pause of 1.2s, then second burst: 2.2 -> 3.2s
        pausingEngine.ingestVAD(isSpeech: true, at: baseTime.addingTimeInterval(2.2))
        pausingEngine.ingestPartialTranscript(sentence, at: baseTime.addingTimeInterval(3.0))
        pausingEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(3.2))

        XCTAssertEqual(pausingEngine.maxObservedIntraPauseSec, 1.2, accuracy: 0.01)

        let pausingDecision = pausingEngine.evaluate(
            now: baseTime.addingTimeInterval(4.2),
            vadSpeechDurationSec: 2.0
        )
        XCTAssertGreaterThan(pausingDecision.requiredAudioQuietSec, steadyDecision.requiredAudioQuietSec + 0.45)
        XCTAssertFalse(pausingDecision.shouldCommit)
    }

    // MARK: - 7. applyTurnDetectResult(complete: false) Only Extends Floor (Never Shortens)

    func testTurnDetectIncompleteOnlyExtendsExternalMinAudioQuietSec() {
        let engine = SmartEndpointEngine()
        engine.beginUtterance(at: baseTime)
        engine.ingestVAD(isSpeech: true, at: baseTime)
        engine.ingestPartialTranscript("我打算明天去北京出差", at: baseTime.addingTimeInterval(1.2))
        engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(1.2))

        // First incomplete advice: silence=0.90s + 1.80s = 2.70s floor
        let firstReady = engine.applyTurnDetectResult(
            forTranscript: "我打算明天去北京出差",
            complete: false,
            probability: 0.22,
            recommendedWaitMs: 1800,
            overrideAudioQuietSec: 0.90,
            at: baseTime.addingTimeInterval(2.10)
        )
        XCTAssertFalse(firstReady)
        XCTAssertEqual(engine.externalMinAudioQuietSec ?? 0.0, 2.70, accuracy: 0.001)

        // Subsequent shorter advice: silence=1.00s + 0.50s = 1.50s -> MUST NOT shorten 2.70s floor!
        let secondReady = engine.applyTurnDetectResult(
            forTranscript: "我打算明天去北京出差",
            complete: false,
            probability: 0.45,
            recommendedWaitMs: 500,
            overrideAudioQuietSec: 1.00,
            at: baseTime.addingTimeInterval(2.20)
        )
        XCTAssertFalse(secondReady)
        XCTAssertEqual(engine.externalMinAudioQuietSec ?? 0.0, 2.70, accuracy: 0.001)

        // At 1.60s quiet (above baseline 1.35s normal threshold), engine still waits because floor was extended
        let evalAt160 = engine.evaluate(
            now: baseTime.addingTimeInterval(2.80),
            overrideAudioQuietSec: 1.60
        )
        XCTAssertFalse(evalAt160.shouldCommit)
        XCTAssertGreaterThan(evalAt160.requiredAudioQuietSec, 2.0)
    }

    // MARK: - 8. applyTurnDetectResult(complete: true) Acceleration Guards

    func testTurnDetectCompleteAcceleratesOnlyWhenHighProbNotHoldingAndLowIntraPause() {
        // 8a. Valid acceleration: .completeNormal, prob >= 0.78, no heavy intra-pause
        let okEngine = SmartEndpointEngine()
        okEngine.beginUtterance(at: baseTime)
        okEngine.ingestVAD(isSpeech: true, at: baseTime)
        okEngine.ingestPartialTranscript("我打算明天去北京出差", at: baseTime.addingTimeInterval(1.0))
        okEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(1.0))

        let readyNow = okEngine.applyTurnDetectResult(
            forTranscript: "我打算明天去北京出差",
            complete: true,
            probability: 0.85,
            recommendedWaitMs: 0,
            overrideAudioQuietSec: 0.85,
            at: baseTime.addingTimeInterval(1.85)
        )
        XCTAssertTrue(readyNow, "High-confidence complete normal turn should accelerate immediately")
        XCTAssertNotNil(okEngine.externalAcceleratedAudioQuietSec)

        // 8b. Rejected when probability < 0.78
        let lowProbEngine = SmartEndpointEngine()
        lowProbEngine.beginUtterance(at: baseTime)
        lowProbEngine.ingestVAD(isSpeech: true, at: baseTime)
        lowProbEngine.ingestPartialTranscript("我打算明天去北京出差", at: baseTime.addingTimeInterval(1.0))
        lowProbEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(1.0))

        let lowProbReady = lowProbEngine.applyTurnDetectResult(
            forTranscript: "我打算明天去北京出差",
            complete: true,
            probability: 0.77,
            recommendedWaitMs: 0,
            overrideAudioQuietSec: 0.85,
            at: baseTime.addingTimeInterval(1.85)
        )
        XCTAssertFalse(lowProbReady, "prob < 0.78 must not accelerate")
        XCTAssertNil(lowProbEngine.externalAcceleratedAudioQuietSec)
        XCTAssertNotNil(lowProbEngine.externalMinAudioQuietSec)

        // 8c. Rejected when local syntax is .holdingForContinuation
        let holdingEngine = SmartEndpointEngine()
        holdingEngine.beginUtterance(at: baseTime)
        holdingEngine.ingestVAD(isSpeech: true, at: baseTime)
        holdingEngine.ingestPartialTranscript("我想问一下。", at: baseTime.addingTimeInterval(0.8))
        holdingEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(0.8))

        let holdingReady = holdingEngine.applyTurnDetectResult(
            forTranscript: "我想问一下。",
            complete: true,
            probability: 0.96,
            recommendedWaitMs: 0,
            overrideAudioQuietSec: 1.0,
            at: baseTime.addingTimeInterval(1.8)
        )
        XCTAssertFalse(holdingReady, "holdingForContinuation must never be accelerated by turn-detect")
        XCTAssertNil(holdingEngine.externalAcceleratedAudioQuietSec)

        // 8d. Rejected when maxObservedIntraPauseSec >= 0.85
        let intraPauseEngine = SmartEndpointEngine()
        intraPauseEngine.beginUtterance(at: baseTime)
        intraPauseEngine.ingestVAD(isSpeech: true, at: baseTime)
        intraPauseEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(0.6))
        intraPauseEngine.ingestVAD(isSpeech: true, at: baseTime.addingTimeInterval(1.6)) // 1.0s intra-pause
        intraPauseEngine.ingestPartialTranscript("我打算明天去北京出差", at: baseTime.addingTimeInterval(2.0))
        intraPauseEngine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(2.0))
        XCTAssertGreaterThanOrEqual(intraPauseEngine.maxObservedIntraPauseSec, 0.85)

        let intraReady = intraPauseEngine.applyTurnDetectResult(
            forTranscript: "我打算明天去北京出差",
            complete: true,
            probability: 0.95,
            recommendedWaitMs: 0,
            overrideAudioQuietSec: 0.90,
            at: baseTime.addingTimeInterval(2.90)
        )
        XCTAssertFalse(intraReady, "Turn with intra-pause >= 0.85s must not be short-circuited")
        XCTAssertNil(intraPauseEngine.externalAcceleratedAudioQuietSec)
    }

    // MARK: - 9. extendWaitManually ("Space 继续说") Holds 3.0s & Blocks Turn-Detect

    func testExtendWaitManuallyHoldsThreeSecondsAndBlocksTurnDetect() {
        let engine = SmartEndpointEngine()
        engine.beginUtterance(at: baseTime)
        engine.ingestVAD(isSpeech: true, at: baseTime)
        engine.ingestPartialTranscript("好的", at: baseTime.addingTimeInterval(0.2))
        engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(0.2))

        let extendAt = baseTime.addingTimeInterval(0.5)
        engine.extendWaitManually(extraSec: 3.0, at: extendAt)
        XCTAssertEqual(engine.sessionCadenceScale, 1.08, accuracy: 0.001)

        // Mid-hold at +2.0s after extend: holds with waitMore, does not commit, blocks turn-detect
        let midHoldTime = extendAt.addingTimeInterval(2.0)
        let midDecision = engine.evaluate(now: midHoldTime)
        XCTAssertFalse(midDecision.shouldCommit)
        XCTAssertTrue(midDecision.shouldShowWaitMore)
        XCTAssertFalse(midDecision.shouldQueryTurnDetect)

        let tdDuringHold = engine.applyTurnDetectResult(
            forTranscript: "好的",
            complete: true,
            probability: 0.99,
            recommendedWaitMs: 0,
            overrideAudioQuietSec: 2.0,
            at: midHoldTime
        )
        XCTAssertFalse(tdDuringHold, "Manual hold must block applyTurnDetectResult")

        // After the 3.0s hold expires, crisp utterance commits normally
        let afterHold = engine.evaluate(now: extendAt.addingTimeInterval(3.1))
        XCTAssertTrue(afterHold.shouldCommit)
    }

    // MARK: - 10. noteManualForceCommit ("Enter 说完了") Clamps Session Cadence Within [0.85, 1.45]

    func testManualForceCommitAndExtendClampSessionCadenceWithinBounds() {
        let engine = SmartEndpointEngine()
        XCTAssertEqual(engine.sessionCadenceScale, 1.0, accuracy: 1e-6)

        engine.noteManualForceCommit()
        XCTAssertEqual(engine.sessionCadenceScale, 0.92, accuracy: 0.001)

        for _ in 0..<10 {
            engine.noteManualForceCommit()
        }
        XCTAssertEqual(engine.sessionCadenceScale, 0.85, accuracy: 1e-6, "Lower bound must clamp at 0.85")

        for i in 0..<15 {
            engine.extendWaitManually(extraSec: 3.0, at: baseTime.addingTimeInterval(Double(i)))
        }
        XCTAssertEqual(engine.sessionCadenceScale, 1.45, accuracy: 1e-6, "Upper bound must clamp at 1.45")
    }

    // MARK: - 11. Tentative Short Phrase Holds Gently & Queries Turn-Detect

    func testTentativeShortPhraseHoldsIntoWaitMoreAndQueriesTurnDetect() {
        XCTAssertEqual(SmartEndpointEngine.classifyCompleteness("今天天气"), .tentativeShort)
        XCTAssertEqual(SmartEndpointEngine.classifyCompleteness("今天天气。"), .tentativeShort)

        let engine = SmartEndpointEngine()
        engine.beginUtterance(at: baseTime)
        engine.ingestVAD(isSpeech: true, at: baseTime)
        engine.ingestPartialTranscript("今天天气。", at: baseTime.addingTimeInterval(0.4))
        engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(0.4))

        // At +0.95s quiet: shows waitMore, does not commit yet
        let at095 = engine.evaluate(now: baseTime.addingTimeInterval(1.35))
        XCTAssertFalse(at095.shouldCommit)
        XCTAssertTrue(at095.shouldShowWaitMore)
        XCTAssertFalse(at095.shouldQueryTurnDetect)

        // At +1.25s quiet: triggers acoustic turn-detect query while still holding
        let at125 = engine.evaluate(now: baseTime.addingTimeInterval(1.65))
        XCTAssertFalse(at125.shouldCommit)
        XCTAssertTrue(at125.shouldQueryTurnDetect)
    }

    // MARK: - 12. Punctuation-Only Update Preserves Timers & Upgrades Completeness

    func testPunctuationOnlyUpdatePreservesSilenceAnchors() {
        let engine = SmartEndpointEngine()
        engine.beginUtterance(at: baseTime)
        let tTranscript = baseTime.addingTimeInterval(0.5)
        engine.ingestVAD(isSpeech: true, at: baseTime)
        engine.ingestPartialTranscript("这个方案可以", at: tTranscript)
        engine.ingestVAD(isSpeech: false, at: tTranscript)

        XCTAssertEqual(SmartEndpointEngine.classifyCompleteness(engine.transcript), .completeNormal)

        // Apple SFSpeech appends '?' later without new words -> timers must NOT reset
        engine.updatePunctuationOnly("这个方案可以？")
        XCTAssertEqual(engine.lastTranscriptChangeAt, tTranscript)
        XCTAssertEqual(engine.lastSpeechAudioAt, tTranscript)
        XCTAssertEqual(SmartEndpointEngine.classifyCompleteness(engine.transcript), .completeCrisp)

        let decision = engine.evaluate(now: tTranscript.addingTimeInterval(0.80))
        XCTAssertTrue(decision.shouldCommit)
        XCTAssertEqual(decision.completeness, .completeCrisp)
    }

    // MARK: - 13. Lagging SFSpeech Draft & Multi-Clause Storytelling Must Not Cut Off Early

    func testLaggingSFSpeechDraftDoesNotShortCircuitCommitAt880ms() {
        let engine = SmartEndpointEngine()
        engine.beginUtterance(at: baseTime)

        // Speaker starts talking; SFSpeech emits an early clause ending in '！' then stalls/lags
        engine.ingestVAD(isSpeech: true, at: baseTime)
        engine.ingestPartialTranscript("但是我这几天掉牙有点离谱啊！", at: baseTime.addingTimeInterval(3.0))
        // Speaker keeps talking for 7 more seconds while SFSpeech draft lags behind
        engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(5.0))
        engine.ingestVAD(isSpeech: true, at: baseTime.addingTimeInterval(5.6))
        engine.ingestVAD(isSpeech: false, at: baseTime.addingTimeInterval(10.0))

        // At +0.88s silence after speech stopped (when sinceText is already 7.88s > maxSafetyCap!),
        // must NOT commit prematurely!
        let at880ms = engine.evaluate(now: baseTime.addingTimeInterval(10.88))
        XCTAssertFalse(at880ms.shouldCommit, "Lagging SFSpeech draft must not short-circuit commit at 0.88s")
        XCTAssertEqual(at880ms.completeness, .completeNormal, "Stale lagging draft must not use crisp 0.68s tier")
        XCTAssertGreaterThanOrEqual(at880ms.requiredAudioQuietSec, 1.65)

        // Once speaker stays genuinely silent past the patient audio threshold, commit succeeds
        let afterFullQuiet = engine.evaluate(now: baseTime.addingTimeInterval(13.8))
        XCTAssertTrue(afterFullQuiet.shouldCommit)
    }

    func testDanglingDemonstrativeAndShortActionPhrasesHoldForContinuation() {
        for phrase in ["查一下这。", "看一下那", "帮我查一下", "问一下"] {
            XCTAssertEqual(
                SmartEndpointEngine.classifyCompleteness(phrase),
                .holdingForContinuation,
                "Expected holdingForContinuation for dangling phrase '\(phrase)'"
            )
        }
    }
}
