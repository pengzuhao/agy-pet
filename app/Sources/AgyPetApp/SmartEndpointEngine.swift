import Foundation

/// Four-tier semantic + prosodic + adaptive-cadence End-of-Turn (EOT) engine for continuous chat mode.
///
/// Goals:
/// 1. Slow / deliberative speakers & mid-sentence pauses are NEVER cut off prematurely:
///    - Tracks real frame-level VAD speech activity (hard guard: never commits while speaking).
///    - Measures intra-utterance pause inertia & speaking rate (chars/sec) to adapt dynamically.
///    - Checks Chinese/English incomplete tails on punctuation-stripped text BEFORE trusting
///      Apple SFSpeechRecognizer's auto-inserted periods ('。').
/// 2. Crisp, finished utterances respond promptly without awkward dead air:
///    - Unambiguous short confirmations, greetings, terminal particles, and complete questions
///      commit cleanly in ~0.65s–0.85s (faster for brisk speakers).
///    - Async `/api/voice/turn-detect` only accelerates high-confidence non-incomplete turns and
///      NEVER shortens waits when recommending more time.
final class SmartEndpointEngine {

    enum TurnCompleteness: String, Equatable {
        /// Unambiguous finished utterance (short command/greeting, clear question, terminal particle).
        case completeCrisp
        /// Substantive declarative clause without explicit terminal particle.
        case completeNormal
        /// Short 3–5 char phrase without terminal cue (often a subject fragment like "今天天气").
        case tentativeShort
        /// Clearly mid-sentence (conjunction, filler, dangling verb/preposition, comma, <=2 chars).
        case holdingForContinuation
    }

    struct Decision: Equatable {
        let shouldCommit: Bool
        let commitBySemantic: Bool
        let shouldShowWaitMore: Bool
        let waitMoreHint: String
        let shouldQueryTurnDetect: Bool
        let completeness: TurnCompleteness
        let cadenceScale: Double
        let requiredAudioQuietSec: TimeInterval
        let requiredTextQuietSec: TimeInterval
        let sinceSpeechAudioSec: TimeInterval
        let sinceTextChangeSec: TimeInterval
    }

    // MARK: - Cross-Turn Adaptive Session State

    /// Gently adapts to the user's natural speaking cadence within a chat session (`0.85 ... 1.45`).
    private(set) var sessionCadenceScale: Double = 1.0

    // MARK: - Per-Utterance State

    private(set) var transcript: String = ""
    private(set) var utteranceStartedAt: Date = .distantPast
    private(set) var firstSpeechAt: Date?
    private(set) var lastTranscriptChangeAt: Date = .distantPast
    private(set) var lastSpeechAudioAt: Date = .distantPast
    private(set) var isSpeechActive: Bool = false

    private var currentBurstStartAt: Date?
    private var lastSpeechEndedAt: Date?
    private(set) var speechActiveDurationSec: TimeInterval = 0
    private(set) var speechBurstCount: Int = 0
    private(set) var maxObservedIntraPauseSec: TimeInterval = 0

    /// Additional audio-silence floor pushed upward by `/api/voice/turn-detect` when incomplete.
    private(set) var externalMinAudioQuietSec: TimeInterval?
    /// Optional accelerated audio-silence target when `/api/voice/turn-detect` reports high confidence.
    private(set) var externalAcceleratedAudioQuietSec: TimeInterval?
    /// Explicit manual hold window when user taps Space ("继续说").
    private(set) var manualHoldUntil: Date?
    /// Tracks whether `waitMore` was already displayed during the current pause (for cadence learning).
    var didShowWaitMoreInCurrentPause: Bool = false

    // MARK: - Lifecycle

    func resetSession() {
        sessionCadenceScale = 1.0
        beginUtterance(at: Date())
    }

    func beginUtterance(at now: Date = Date()) {
        transcript = ""
        utteranceStartedAt = now
        firstSpeechAt = nil
        lastTranscriptChangeAt = .distantPast
        lastSpeechAudioAt = .distantPast
        isSpeechActive = false
        currentBurstStartAt = nil
        lastSpeechEndedAt = nil
        speechActiveDurationSec = 0
        speechBurstCount = 0
        maxObservedIntraPauseSec = 0
        externalMinAudioQuietSec = nil
        externalAcceleratedAudioQuietSec = nil
        manualHoldUntil = nil
        didShowWaitMoreInCurrentPause = false
    }

    // MARK: - Signal Ingestion

    /// Feeds real-time 20ms frame-level VAD telemetry from `VoiceRecognizer.onVADTelemetry`.
    func ingestVAD(isSpeech: Bool, at now: Date = Date()) {
        if isSpeech {
            if !isSpeechActive {
                isSpeechActive = true
                if firstSpeechAt == nil {
                    firstSpeechAt = now
                }
                if let prevEnd = lastSpeechEndedAt {
                    let gap = now.timeIntervalSince(prevEnd)
                    // Meaningful mid-utterance thinking pause (ignore tiny <220ms plosive dips)
                    if gap >= 0.22 && gap <= 8.0 {
                        maxObservedIntraPauseSec = max(maxObservedIntraPauseSec, gap)
                    }
                }
                currentBurstStartAt = now
                speechBurstCount += 1
                // User resumed speaking -> clear stale turn-detect advice for the previous pause
                externalMinAudioQuietSec = nil
                externalAcceleratedAudioQuietSec = nil
                if didShowWaitMoreInCurrentPause && !transcript.isEmpty {
                    // They genuinely had more to say after pausing -> slightly increase patience
                    sessionCadenceScale = min(1.45, sessionCadenceScale + 0.05)
                    didShowWaitMoreInCurrentPause = false
                }
            }
            lastSpeechAudioAt = now
        } else {
            if isSpeechActive {
                isSpeechActive = false
                if let start = currentBurstStartAt {
                    let burstDur = max(0, now.timeIntervalSince(start))
                    speechActiveDurationSec += burstDur
                }
                currentBurstStartAt = nil
                lastSpeechEndedAt = now
                // Anchor trailing silence accurately to the exact moment speech ended
                if lastSpeechAudioAt < now {
                    lastSpeechAudioAt = now
                }
            }
        }
    }

    /// Fallback audio-activity ping (e.g., if level meter detects speech before/alongside VAD).
    func noteSpeechAudioActivity(at now: Date = Date()) {
        if firstSpeechAt == nil {
            firstSpeechAt = now
        }
        if lastSpeechAudioAt < now {
            lastSpeechAudioAt = now
        }
    }

    /// Feeds updated live transcript from `VoiceRecognizer.onPartialTranscript`.
    /// Returns `true` if transcript text actually changed.
    @discardableResult
    func ingestPartialTranscript(_ text: String, at now: Date = Date()) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != transcript else { return false }

        // If user already had text, paused into waitMore, and new words arrived -> learn slower cadence
        if !transcript.isEmpty && didShowWaitMoreInCurrentPause {
            sessionCadenceScale = min(1.45, sessionCadenceScale + 0.06)
        }
        didShowWaitMoreInCurrentPause = false

        // Estimate intra-utterance pause from text bursts if VAD didn't catch a soft breath pause
        if !transcript.isEmpty && lastTranscriptChangeAt != .distantPast {
            let textGap = now.timeIntervalSince(lastTranscriptChangeAt)
            if !isSpeechActive && textGap >= 0.70 && textGap <= 6.0 {
                maxObservedIntraPauseSec = max(maxObservedIntraPauseSec, textGap * 0.75)
            }
        }

        transcript = trimmed
        lastTranscriptChangeAt = now
        if firstSpeechAt == nil {
            firstSpeechAt = now
        }
        // Only pull `lastSpeechAudioAt` forward if we have never seen audio yet, so we don't
        // erase genuine trailing silence when SFSpeech flushes a slightly delayed final token.
        if lastSpeechAudioAt == .distantPast {
            lastSpeechAudioAt = now
        }
        externalMinAudioQuietSec = nil
        externalAcceleratedAudioQuietSec = nil
        return true
    }

    /// Updates visible punctuation (e.g. Apple SFSpeech adding '？' or '，') without resetting silence timers.
    func updatePunctuationOnly(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !transcript.isEmpty else { return }
        transcript = trimmed
    }

    /// User explicitly tapped Space ("继续说") -> hold patiently and nudge session cadence up.
    func extendWaitManually(extraSec: TimeInterval = 3.0, at now: Date = Date()) {
        manualHoldUntil = now.addingTimeInterval(max(1.0, extraSec))
        lastTranscriptChangeAt = now
        lastSpeechAudioAt = now
        externalAcceleratedAudioQuietSec = nil
        sessionCadenceScale = min(1.45, sessionCadenceScale + 0.08)
        didShowWaitMoreInCurrentPause = true
    }

    /// User explicitly tapped Enter ("说完了") -> nudge session cadence slightly crisper.
    func noteManualForceCommit() {
        sessionCadenceScale = max(0.85, sessionCadenceScale - 0.08)
    }

    /// Integrates an asynchronous `/api/voice/turn-detect` response safely.
    ///
    /// Rules:
    /// - Ignored if `forTranscript != transcript` or if user is currently speaking (`isSpeechActive`).
    /// - When `complete == false`: treats `recommendedWaitMs` as ADDITIONAL wait from `now` and ONLY
    ///   extends `externalMinAudioQuietSec` (never shortens an already-patient wait!).
    /// - When `complete == true`: only allows acceleration when `probability >= 0.78`, local syntax is
    ///   NOT `.holdingForContinuation`, and the user has NOT already demonstrated heavy mid-utterance
    ///   thinking pauses (`maxObservedIntraPauseSec < 0.85s`).
    /// Returns `true` if the turn is eligible to commit immediately.
    @discardableResult
    func applyTurnDetectResult(
        forTranscript: String,
        complete: Bool,
        probability: Double,
        recommendedWaitMs: Int,
        overrideAudioQuietSec: TimeInterval? = nil,
        at now: Date = Date()
    ) -> Bool {
        if let holdUntil = manualHoldUntil, now < holdUntil {
            return false
        }
        let trimmed = forTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        let incomingCore = Self.stripCore(trimmed)
        let currentCore = Self.stripCore(transcript)
        guard !incomingCore.isEmpty, incomingCore == currentCore, !isSpeechActive else {
            return false
        }

        let sinceAudio = max(0, overrideAudioQuietSec ?? now.timeIntervalSince(lastSpeechAudioAt))
        let sinceText = max(0, now.timeIntervalSince(lastTranscriptChangeAt))
        let completeness = Self.classifyCompleteness(transcript)
        let recWaitSec = max(0.0, Double(recommendedWaitMs) / 1000.0)

        if complete && probability >= 0.78 && completeness != .holdingForContinuation {
            let minAudioGuard: TimeInterval = (completeness == .tentativeShort) ? 1.05 : 0.72
            let minTextGuard: TimeInterval = (completeness == .tentativeShort) ? 0.95 : 0.65
            // If user already paused >= 0.85s earlier in this same sentence, respect their slow cadence
            // instead of letting a heuristic short-circuit their thinking breath.
            if maxObservedIntraPauseSec < 0.85 {
                let targetAudioQuiet = max(minAudioGuard, sinceAudio + recWaitSec)
                externalAcceleratedAudioQuietSec = targetAudioQuiet
                if recommendedWaitMs <= 60 && sinceAudio >= minAudioGuard && sinceText >= minTextGuard {
                    return true
                }
            }
            return false
        }

        // Incomplete or moderate-confidence response -> extend floor using additional wait from NOW.
        let additionalSec = max(0.45, min(2.20, recWaitSec > 0 ? recWaitSec : 0.75))
        let targetAudioFloor = sinceAudio + additionalSec
        externalMinAudioQuietSec = max(externalMinAudioQuietSec ?? 0.0, targetAudioFloor)
        externalAcceleratedAudioQuietSec = nil
        return false
    }

    // MARK: - Core Adaptive Decision

    func evaluate(
        now: Date = Date(),
        userSilenceTimeoutSec: Double = 2.8,
        overrideAudioQuietSec: TimeInterval? = nil,
        vadSpeechDurationSec: TimeInterval? = nil
    ) -> Decision {
        guard !transcript.isEmpty else {
            return Decision(
                shouldCommit: false,
                commitBySemantic: false,
                shouldShowWaitMore: false,
                waitMoreHint: "",
                shouldQueryTurnDetect: false,
                completeness: .holdingForContinuation,
                cadenceScale: sessionCadenceScale,
                requiredAudioQuietSec: 0,
                requiredTextQuietSec: 0,
                sinceSpeechAudioSec: 0,
                sinceTextChangeSec: 0
            )
        }

        let sinceText = max(0, now.timeIntervalSince(lastTranscriptChangeAt))
        let effectiveAudioAnchor = (lastSpeechAudioAt == .distantPast) ? lastTranscriptChangeAt : lastSpeechAudioAt
        let sinceAudio = isSpeechActive
            ? 0.0
            : max(0, overrideAudioQuietSec ?? now.timeIntervalSince(effectiveAudioAnchor))
        let rawCompleteness = Self.classifyCompleteness(transcript)
        let draftLaggingBehindSpeech = (lastSpeechAudioAt != .distantPast && lastTranscriptChangeAt != .distantPast)
            && (lastSpeechAudioAt.timeIntervalSince(lastTranscriptChangeAt) >= 0.40)
        let unitCount = Self.countSpeechUnits(transcript)
        // Only allow ultra-fast 0.68s `.completeCrisp` for short, single/two-burst utterances whose
        // live transcript is NOT lagging behind VAD speech. Multi-clause storytelling, deliberative
        // speakers (intra-pause >= 0.45s or >= 3 bursts), or lagging SFSpeech drafts are demoted to
        // `.completeNormal` so mid-sentence breaths after "呀/啊/！" never cut off the speaker!
        let completeness: TurnCompleteness
        if rawCompleteness == .completeCrisp && (
            draftLaggingBehindSpeech
            || unitCount > 12
            || maxObservedIntraPauseSec >= 0.45
            || speechBurstCount >= 3
        ) {
            completeness = .completeNormal
        } else {
            completeness = rawCompleteness
        }

        // Hard Guard 1: User is actively speaking right now -> NEVER commit or query turn-detect!
        if isSpeechActive {
            return Decision(
                shouldCommit: false,
                commitBySemantic: false,
                shouldShowWaitMore: false,
                waitMoreHint: "",
                shouldQueryTurnDetect: false,
                completeness: completeness,
                cadenceScale: sessionCadenceScale,
                requiredAudioQuietSec: 0,
                requiredTextQuietSec: 0,
                sinceSpeechAudioSec: 0,
                sinceTextChangeSec: sinceText
            )
        }

        // Hard Guard 2: Explicit manual "Space 继续说" hold window
        if let holdUntil = manualHoldUntil, now < holdUntil {
            return Decision(
                shouldCommit: false,
                commitBySemantic: false,
                shouldShowWaitMore: true,
                waitMoreHint: "等你继续说…",
                shouldQueryTurnDetect: false,
                completeness: completeness,
                cadenceScale: sessionCadenceScale,
                requiredAudioQuietSec: max(sinceAudio + 0.5, holdUntil.timeIntervalSince(effectiveAudioAnchor)),
                requiredTextQuietSec: max(sinceText + 0.5, holdUntil.timeIntervalSince(lastTranscriptChangeAt)),
                sinceSpeechAudioSec: sinceAudio,
                sinceTextChangeSec: sinceText
            )
        }

        // Scale meaningfully with user's configured slider (default 2.8s -> 1.0)
        let userScale = min(2.20, max(0.65, userSilenceTimeoutSec / 2.8))

        // Estimate current utterance speaking rate (CJK chars + English words per active speech sec)
        let rateFactor = computeSpeakingRateFactor(now: now, vadSpeechDurationSec: vadSpeechDurationSec)
        let cadence = min(1.65, max(0.80, sessionCadenceScale * rateFactor))

        // Intra-utterance pause inertia: if user already paused >=0.45s mid-sentence and kept speaking,
        // automatically give them proportional breathing room on subsequent pauses in this utterance.
        let intraPauseCushion: TimeInterval = (maxObservedIntraPauseSec >= 0.45)
            ? min(1.30, maxObservedIntraPauseSec * 0.65)
            : 0.0

        var requiredAudioQuiet: TimeInterval
        var requiredTextQuiet: TimeInterval
        var maxSafetyCap: TimeInterval
        let waitMoreTriggerAudioSec: TimeInterval
        let waitMoreHint: String
        let turnDetectTriggerAudioSec: TimeInterval?

        switch completeness {
        case .completeCrisp:
            // Crisp finished sentence / question / short reply -> snappy, don't stall!
            requiredAudioQuiet = 0.68 * userScale * cadence + intraPauseCushion * 0.25
            requiredTextQuiet = 0.72 * userScale * cadence + intraPauseCushion * 0.25
            maxSafetyCap = max(1.35, 1.45 * userScale * cadence)
            waitMoreTriggerAudioSec = 99.0 // Never flash waitMore for crisp finished replies
            waitMoreHint = ""
            turnDetectTriggerAudioSec = nil

        case .completeNormal:
            // Normal declarative sentence -> balanced patience + acoustic turn-detect refinement
            requiredAudioQuiet = 1.35 * userScale * cadence + intraPauseCushion * 0.70
            requiredTextQuiet = 1.42 * userScale * cadence + intraPauseCushion * 0.70
            maxSafetyCap = max(2.45, 2.65 * userScale * cadence + intraPauseCushion * 0.65)
            waitMoreTriggerAudioSec = 99.0 // Keep calm green listening during normal declarative pauses
            waitMoreHint = ""
            turnDetectTriggerAudioSec = 0.78

        case .tentativeShort:
            // Short 3–5 char phrase without terminal particle (e.g. "今天天气", "这个项目") -> gentle hold
            requiredAudioQuiet = 1.85 * userScale * cadence + intraPauseCushion * 0.85
            requiredTextQuiet = 1.92 * userScale * cadence + intraPauseCushion * 0.85
            maxSafetyCap = max(3.10, 3.30 * userScale * cadence + intraPauseCushion * 0.80)
            waitMoreTriggerAudioSec = 0.85
            waitMoreHint = "等你继续说…"
            turnDetectTriggerAudioSec = 1.15

        case .holdingForContinuation:
            // Clearly incomplete phrase / hesitation / conjunction / dangling verb -> calm patience
            requiredAudioQuiet = max(2.25, 2.65 * userScale * cadence) + intraPauseCushion
            requiredTextQuiet = max(2.35, 2.75 * userScale * cadence) + intraPauseCushion
            maxSafetyCap = max(3.90, 4.30 * userScale * cadence + intraPauseCushion)
            waitMoreTriggerAudioSec = 0.75
            waitMoreHint = "等你继续说…"
            turnDetectTriggerAudioSec = 1.60
        }

        // Apply turn-detect feedback safely:
        // - `externalMinAudioQuietSec` ONLY extends (never shortens!)
        // - `externalAcceleratedAudioQuietSec` only applies for non-holding high-confidence turns
        var usedSemanticAdjust = false
        if let minFloor = externalMinAudioQuietSec {
            requiredAudioQuiet = min(maxSafetyCap, max(requiredAudioQuiet, minFloor))
            requiredTextQuiet = min(maxSafetyCap, max(requiredTextQuiet, minFloor))
            usedSemanticAdjust = true
        } else if let accel = externalAcceleratedAudioQuietSec, completeness != .holdingForContinuation {
            requiredAudioQuiet = min(requiredAudioQuiet, max(0.65, accel))
            requiredTextQuiet = min(requiredTextQuiet, max(0.65, accel))
            usedSemanticAdjust = true
        }

        // When SFSpeechRecognizer's draft text froze/lagged behind newer VAD speech (`draftLaggingBehindSpeech`),
        // `sinceText` grows artificially large while the user is still speaking (e.g. 16s storytelling where
        // SFSpeech stopped updating at char 23). NEVER let stale `sinceText >= maxSafetyCap` short-circuit
        // `sinceAudio` down to 0.85s — wait patiently for full audio quietness (+ cushion) so the speaker can
        // finish their thought (e.g. after pausing on "但是…")!
        if draftLaggingBehindSpeech {
            let minLagAudioQuiet = max(1.65 * userScale * cadence + intraPauseCushion * 0.80, requiredAudioQuiet)
            requiredAudioQuiet = min(max(maxSafetyCap, 3.60), minLagAudioQuiet)
        }

        let standardAgreement = (sinceAudio >= requiredAudioQuiet && sinceText >= requiredTextQuiet)
        let safetyAudioFloor = max(1.35, requiredAudioQuiet * 0.85)
        let shouldCommit =
            standardAgreement
            || (!draftLaggingBehindSpeech && sinceText >= maxSafetyCap && sinceAudio >= safetyAudioFloor)
            || (!draftLaggingBehindSpeech && sinceText >= maxSafetyCap + 1.35 && sinceAudio >= 1.05)

        let shouldShowWaitMore = !shouldCommit && (sinceAudio >= waitMoreTriggerAudioSec && sinceText >= waitMoreTriggerAudioSec * 0.85)
        let shouldQueryTurnDetect: Bool
        if !shouldCommit, let tdTrigger = turnDetectTriggerAudioSec {
            shouldQueryTurnDetect = (sinceAudio >= tdTrigger && sinceText >= tdTrigger * 0.80)
        } else {
            shouldQueryTurnDetect = false
        }

        return Decision(
            shouldCommit: shouldCommit,
            commitBySemantic: standardAgreement && usedSemanticAdjust,
            shouldShowWaitMore: shouldShowWaitMore,
            waitMoreHint: waitMoreHint,
            shouldQueryTurnDetect: shouldQueryTurnDetect,
            completeness: completeness,
            cadenceScale: cadence,
            requiredAudioQuietSec: requiredAudioQuiet,
            requiredTextQuietSec: requiredTextQuiet,
            sinceSpeechAudioSec: sinceAudio,
            sinceTextChangeSec: sinceText
        )
    }

    // MARK: - Speaking Rate Estimation

    private func computeSpeakingRateFactor(now: Date, vadSpeechDurationSec: TimeInterval? = nil) -> Double {
        let units = Self.countSpeechUnits(transcript)
        guard units >= 4 else { return 1.0 }

        var activeSec = speechActiveDurationSec
        if isSpeechActive, let start = currentBurstStartAt {
            activeSec += max(0, now.timeIntervalSince(start))
        }
        if let vadDur = vadSpeechDurationSec, vadDur > activeSec {
            activeSec = vadDur
        }
        // Fallback when VAD duration isn't available yet: use span from first speech to last speech/text
        if activeSec < 0.35, let first = firstSpeechAt {
            let endAnchor = max(lastSpeechAudioAt, lastTranscriptChangeAt)
            if endAnchor > first {
                activeSec = max(0, endAnchor.timeIntervalSince(first) - maxObservedIntraPauseSec)
            }
        }
        guard activeSec >= 0.75 else { return 1.0 }

        let unitsPerSec = Double(units) / activeSec
        if unitsPerSec < 2.1 {
            return 1.38
        }
        if unitsPerSec < 3.0 {
            return 1.15 + (3.0 - unitsPerSec) * 0.25
        }
        if unitsPerSec > 5.0 && maxObservedIntraPauseSec < 0.35 {
            return 0.86
        }
        return 1.0
    }

    /// Counts spoken units: each CJK character = 1 unit, each English word = 1.5 units.
    static func countSpeechUnits(_ rawText: String) -> Int {
        var cjkCount = 0
        var inLatinWord = false
        var latinWords = 0
        for scalar in rawText.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                cjkCount += 1
                inLatinWord = false
            } else if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) {
                if !inLatinWord {
                    latinWords += 1
                    inLatinWord = true
                }
            } else {
                inLatinWord = false
            }
        }
        return cjkCount + Int((Double(latinWords) * 1.5).rounded())
    }

    // MARK: - 4-Tier Semantic Completeness Classifier

    static func classifyCompleteness(_ rawText: String) -> TurnCompleteness {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .holdingForContinuation }

        // 1. Explicit mid-sentence punctuation or unclosed brackets/quotes -> HOLD
        if let lastChar = trimmed.last, "，,、…：:;；—-([（【/\\".contains(lastChar) {
            return .holdingForContinuation
        }
        if trimmed.hasSuffix("...") || hasUnclosedBracket(trimmed) {
            return .holdingForContinuation
        }

        let core = stripTrailingPunctuation(trimmed)
        let coreLower = core.lowercased()
        let unitCount = countSpeechUnits(core)
        guard !core.isEmpty else { return .holdingForContinuation }

        // 2. Standalone complete short commands / confirmations / greetings -> CRISP
        if standaloneCompleteShort.contains(coreLower) {
            return .completeCrisp
        }

        // 3. Trailing mid-sentence connectors, prepositions, fillers, or dangling starters
        // Checked on `core` BEFORE trusting terminal punctuation (guards Apple SFSpeech's auto '。'!).
        for suf in zhIncompleteSuffixes {
            if core.hasSuffix(suf) {
                if suf == "把" && isNounBaEnding(core) {
                    continue
                }
                return .holdingForContinuation
            }
        }
        if let lastEnWord = trailingEnglishWord(coreLower), enIncompleteWords.contains(lastEnWord) {
            return .holdingForContinuation
        }

        // 4. Very short 1–2 char fragment not in standaloneShort -> HOLD
        if unitCount <= 2 {
            return .holdingForContinuation
        }

        // 5. Explicit unambiguous Chinese question endings / terminal particles -> CRISP
        for suf in zhCompleteCrispSuffixes {
            if core.hasSuffix(suf) {
                // Guard hesitation filler + particle combos like "那个吧" / "就是吧" / "然后呢"
                if core.count <= 3 {
                    let prefix2 = String(core.prefix(2))
                    if ["那个", "这个", "就是", "然后", "但是", "所以", "因为", "或者"].contains(prefix2) {
                        return .holdingForContinuation
                    }
                }
                return .completeCrisp
            }
        }

        // 6. Strong terminal question/exclamation punctuation on substantive clause (>=4 units) -> CRISP
        if let lastChar = trimmed.last, "？?！!".contains(lastChar), unitCount >= 4 {
            return .completeCrisp
        }

        // 7. Short 3–5 unit phrase without terminal particle (e.g. "今天天气", "这个服务", "昨天晚上") -> TENTATIVE HOLD
        // (Even if Apple SFSpeech auto-appended a '。' after a brief breath!)
        if unitCount <= 5 {
            return .tentativeShort
        }

        // 8. Substantive declarative phrase (>=6 units) with no incomplete tail -> NORMAL
        return .completeNormal
    }

    // MARK: - Linguistic Tables & Helpers

    private static func stripCore(_ text: String) -> String {
        let disallowed = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        return text.unicodeScalars.filter { !disallowed.contains($0) }.map(String.init).joined()
    }

    private static func stripTrailingPunctuation(_ text: String) -> String {
        let trailingChars = CharacterSet(charactersIn: "。！？.!?，,、：:;；…\"'”’）)】] \t\n\r")
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            let ch = text[prev]
            if ch.unicodeScalars.allSatisfy({ trailingChars.contains($0) }) {
                end = prev
            } else {
                break
            }
        }
        return String(text[..<end])
    }

    private static func hasUnclosedBracket(_ text: String) -> Bool {
        let pairs: [(Character, Character)] = [("（", "）"), ("(", ")"), ("「", "」"), ("《", "》"), ("“", "”")]
        for (l, r) in pairs {
            let lc = text.filter { $0 == l }.count
            let rc = text.filter { $0 == r }.count
            if lc > rc { return true }
        }
        return false
    }

    private static func isNounBaEnding(_ text: String) -> Bool {
        let nounBa = ["一把", "两把", "几把", "拖把", "扫把", "火把", "手把", "车把", "门把", "握把", "刀把", "枪把", "伞把"]
        return nounBa.contains { text.hasSuffix($0) }
    }

    private static func trailingEnglishWord(_ lower: String) -> String? {
        var idx = lower.endIndex
        var chars: [Character] = []
        while idx > lower.startIndex {
            let prev = lower.index(before: idx)
            let c = lower[prev]
            if c.isASCII && c.isLetter {
                chars.append(c)
                idx = prev
            } else {
                break
            }
        }
        guard !chars.isEmpty else { return nil }
        return String(chars.reversed())
    }

    private static let standaloneCompleteShort: Set<String> = [
        "你好", "您好", "嗨", "哈喽", "在吗", "在不在", "早", "早安", "晚安", "午安",
        "好", "好的", "好哒", "行", "行吧", "对", "对的", "是的", "没错", "可以", "没问题",
        "明白", "懂了", "知道", "知道了", "谢谢", "谢了", "多谢", "不用", "不用了", "算了",
        "不是", "不对", "停", "停下", "停止", "闭嘴", "别说了", "安静", "继续", "开始", "取消",
        "退出", "再见", "拜拜", "哈哈", "嘿嘿",
        "hi", "hello", "ok", "okay", "yes", "yeah", "yep", "no", "nope",
        "thanks", "thank you", "stop", "cancel", "done", "sure", "got it", "bye"
    ]

    private static let zhIncompleteSuffixes: [String] = [
        // Multi-char hesitation / conjunction / dangling starters
        "换句话说", "也就是说", "那个什么", "比如说", "就是说", "如果说", "要不然", "怎么说呢", "问题在于",
        "帮我查一下", "帮我看一下", "我想问一下", "让我想想", "我想一下", "我想想",
        "查一下", "看一下", "问一下", "说一下", "讲一下", "找一下", "试一下", "看下", "查下",
        "帮我把", "给我把", "请你把", "请把", "先把", "再把", "要把", "想把", "请帮我",
        "帮我查", "帮我看", "帮我找", "帮我写", "帮我改", "帮我看看",
        "能不能把", "可不可以把", "能不能", "可不可以", "是不是", "有没有", "要不要",
        "主要是", "大概是", "好像是", "应该是", "意思是", "但是呢", "然后就是", "那个就是",
        "但是", "不过", "可是", "然而", "只是", "因为", "由于", "所以", "然后", "于是",
        "而且", "并且", "同时", "如果", "要是", "假如", "倘若", "虽然", "尽管",
        "哪怕", "即使", "只要", "除非", "既然", "不管", "无论",
        "就是", "那个", "这个", "这种", "那种", "哪种", "哪个", "哪些", "一个", "两个", "几个", "一些", "一点",
        "或者", "还是", "以及", "还有", "另外", "此外", "接着", "其实", "顺便", "对了", "等等", "稍等",
        "首先", "其次", "第一", "第二", "第三", "比如", "例如", "譬如",
        "关于", "对于", "针对", "按照", "根据", "通过", "为了", "除了",
        "帮我", "我想", "我要", "我想问", "我想让", "我准备", "我打算", "我觉得", "我认为",
        "我记得", "我看到", "我发现", "我需要", "我把", "你把", "给我", "让你", "请问",
        "正在", "已经", "打算", "准备", "需要", "应该", "必须", "想要", "希望", "刚才", "刚刚",
        "啊这", "嗯", "呃", "额", "唔",
        "这", "那", "把", "被", "给", "让", "向", "往", "从", "跟", "和", "与", "的", "地", "得"
    ]

    private static let zhCompleteCrispSuffixes: [String] = [
        // Unambiguous terminal question phrases & particles
        "对不对", "好不好", "行不行", "可以吗", "行吗", "对吗", "好吗", "懂了吗", "知道吗", "明白吗",
        "怎么样", "怎么回事", "怎么办", "为什么", "干什么", "是什么", "叫什么", "吃什么", "做什么",
        "几点了", "多少钱", "在哪里", "在哪儿", "去哪里", "是谁",
        "谢谢", "谢了", "没问题", "不用了", "算了",
        "简短点", "展开说说", "只看文字", "详细讲讲",
        "吗", "呢", "吧", "呀", "啦", "哦", "嘛", "呗"
    ]

    private static let enIncompleteWords: Set<String> = [
        "and", "or", "but", "because", "so", "if", "when", "while", "that", "which", "who", "where",
        "what", "how", "why", "to", "for", "with", "of", "in", "on", "at", "from", "by", "about",
        "the", "a", "an", "my", "your", "this", "these", "those",
        "is", "are", "was", "were", "can", "could", "would", "should", "will", "want", "need",
        "like", "well", "actually", "basically", "please", "let", "help", "um", "uh", "er", "hmm"
    ]
}
