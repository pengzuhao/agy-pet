import Foundation
import AppKit
import AVFoundation

/// Dedicated serial-queue recorder for Guided Owner Voiceprint Enrollment over the shared
/// macOS `VoiceSessionEngine` VPIO pipeline. Captures 16kHz mono PCM16 with zero realtime-tap locking
/// and tracks live normalized level & voiced speech duration via `FrameVADTrimmer`.
final class OwnerVoiceEnrollRecorder: @unchecked Sendable {
    static let targetSampleRate: Int = 16000
    static let maxCaptureSamples: Int = 16000 * 12 // 12s safety cap (~384 KB)

    private struct BoxedPCMBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    private let processingQueue = DispatchQueue(label: "com.agypet.voice.owner.enroll", qos: .userInitiated)
    private let metricsLock = NSLock()
    private let converter = PCM16kAntiAliasedConverter()
    private let vadTrimmer = FrameVADTrimmer()
    private var samples: [Int16] = []
    private var isStopped: Bool = false

    private var _latestLevel: Double = 0.0
    private var _voicedSec: Double = 0.0
    private var _capturedSec: Double = 0.0

    init() {
        samples.reserveCapacity(Self.targetSampleRate * 9)
        vadTrimmer.reset(skipCalibration: false)
    }

    var latestMetrics: (level: Double, voicedSec: Double, capturedSec: Double) {
        metricsLock.withLock { (_latestLevel, _voicedSec, _capturedSec) }
    }

    /// Safe to invoke directly on CoreAudio realtime tap thread.
    func enqueueTapBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let mono = PCM16kAntiAliasedConverter.normalizeToStandardMono(buffer) else { return }
        let boxed = BoxedPCMBuffer(buffer: mono)
        processingQueue.async { [weak self] in
            guard let self = self, !self.isStopped else { return }
            let pcm16 = self.converter.convertTo16kMonoPCM16(boxed.buffer)
            guard !pcm16.isEmpty else { return }
            let remaining = max(0, Self.maxCaptureSamples - self.samples.count)
            if remaining > 0 {
                if pcm16.count <= remaining {
                    self.samples.append(contentsOf: pcm16)
                } else {
                    self.samples.append(contentsOf: pcm16.prefix(remaining))
                }
            }
            let telemetry = self.vadTrimmer.ingest(pcm16Samples: pcm16)
            let voiced = Double(telemetry.speechDurationMs) / 1000.0
            let captured = Double(self.samples.count) / Double(Self.targetSampleRate)
            self.metricsLock.withLock {
                self._latestLevel = telemetry.normalizedRMS
                self._voicedSec = voiced
                self._capturedSec = captured
            }
        }
    }

    /// Stops accepting new frames, encodes all captured 16kHz mono PCM16 into WAV, and releases buffers.
    func finalizeWAV() async -> (wavData: Data, voicedSec: Double, capturedSec: Double) {
        await withCheckedContinuation { cont in
            processingQueue.async { [weak self] in
                guard let self = self else {
                    cont.resume(returning: (Data(), 0, 0))
                    return
                }
                self.isStopped = true
                let capturedSamples = self.samples
                let capturedSec = Double(capturedSamples.count) / Double(Self.targetSampleRate)
                let voicedSec = self.metricsLock.withLock { self._voicedSec }
                let wavData = capturedSamples.isEmpty
                    ? Data()
                    : AppDelegate.encodeOwnerEnrollWAV(pcm16Samples: capturedSamples, sampleRate: Self.targetSampleRate)
                self.samples.removeAll(keepingCapacity: false)
                self.converter.releaseResources()
                self.vadTrimmer.releaseStorage()
                self.metricsLock.withLock {
                    self._latestLevel = 0.0
                }
                cont.resume(returning: (wavData, voicedSec, capturedSec))
            }
        }
    }

    func clear() {
        processingQueue.async { [weak self] in
            guard let self = self else { return }
            self.isStopped = true
            self.samples.removeAll(keepingCapacity: false)
            self.converter.releaseResources()
            self.vadTrimmer.releaseStorage()
            self.metricsLock.withLock {
                self._latestLevel = 0.0
                self._voicedSec = 0.0
                self._capturedSec = 0.0
            }
        }
    }
}

@MainActor
extension AppDelegate {
    /// Resolves the initial `chatSpeakerLockState` at t=0s when entering continuous voice chat,
    /// resetting speaker lock, or toggling `speakerGuestBypass` / `speakerLockEnabled`.
    nonisolated static func resolveInitialChatSpeakerLockState(
        speakerLockEnabled: Bool,
        speakerGuestBypass: Bool,
        ownerEnrolled: Bool
    ) -> String {
        guard speakerLockEnabled else {
            return "unlocked"
        }
        if speakerGuestBypass {
            return "guest_bypass"
        }
        return ownerEnrolled ? "locked" : "unlocked"
    }

    /// Determines whether CAM++ speaker-lock verification should run during full-duplex barge-in
    /// or mid-utterance L1 probing. Always disabled when `speakerGuestBypass` is active.
    nonisolated static func shouldRunSpeakerLockInBargeIn(
        speakerLockEnabled: Bool,
        speakerGuestBypass: Bool,
        chatSpeakerLockState: String
    ) -> Bool {
        return speakerLockEnabled && !speakerGuestBypass && chatSpeakerLockState == "locked"
    }

    /// Pure utterance stitching helper combining an interrupted `.thinking` question with
    /// newly captured supplemental speech, eliminating overlap duplicates and preserving natural punctuation.
    nonisolated static func stitchSupplementalUtterances(_ parts: [String]) -> String {
        let cleanedParts = parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleanedParts.isEmpty else { return "" }

        let terminalPunct: Set<Character> = ["。", "！", "？", "!", "?", "，", ",", "；", ";", "：", ":", "、", "…"]
        var result = cleanedParts[0]
        for next in cleanedParts.dropFirst() {
            let curCore = stripPunctuationAndWhitespace(result)
            let nextCore = stripPunctuationAndWhitespace(next)
            if nextCore.isEmpty { continue }
            if curCore == nextCore { continue }
            if !curCore.isEmpty && nextCore.hasPrefix(curCore) {
                result = next
                continue
            }
            if let last = result.last, terminalPunct.contains(last) {
                result += next
            } else if let last = result.last, let first = next.first, last.isASCII && last.isLetter && first.isASCII && first.isLetter {
                result += " \(next)"
            } else {
                result += "，\(next)"
            }
        }
        return result
    }

    /// Evaluates a `/api/voice/speaker/probe` response for barge-in / thinking-supplement gating.
    /// Requires BOTH `r.ok && r.available && r.allowed` to permit interruption; when speaker lock is
    /// active, an unavailable or failed probe (`available == false` or `nil`) MUST fail-closed.
    nonisolated static func resolveSpeakerProbeBargeInOutcome(
        response: SpeakerProbeResponse?,
        speakerLockActive: Bool
    ) -> VoiceSessionEngine.BargeInValidationOutcome {
        guard let r = response else {
            return speakerLockActive ? .rejectedMismatch : .allowed
        }
        guard r.ok && r.available else {
            return speakerLockActive ? .rejectedMismatch : .allowed
        }
        if r.allowed {
            return .allowed
        }
        if r.filterReason == "insufficient_speech" {
            return .rejectedInsufficientSpeech
        }
        return .rejectedMismatch
    }

    /// Determines whether live Apple partial text in continuous chat may reset the 45s/90s idle clock.
    /// Prevents unverified pre-L1 room noise / bystander partials from infinitely extending chat mode.
    nonisolated static func shouldResetChatIdleClockOnLivePartial(
        isChatListening: Bool,
        speakerLockEnforced: Bool,
        l1AllowedInTurn: Bool,
        vadHasSpeech: Bool,
        vadSpeechDurationMs: Int,
        coreTextLength: Int
    ) -> Bool {
        guard isChatListening else { return true }
        if speakerLockEnforced {
            return l1AllowedInTurn
        }
        return l1AllowedInTurn || (vadHasSpeech && vadSpeechDurationMs >= 300 && coreTextLength >= 2)
    }

    /// Final safety net before sending any chat utterance to the LLM: rejects empty text,
    /// punctuation/symbol-only strings, isolated ASCII noise letters, and meaningless filler vocalizations.
    nonisolated static func shouldDropChatUtterance(_ text: String) -> Bool {
        let cleaned = stripPunctuationAndWhitespace(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return true }
        let lower = cleaned.lowercased()

        // Single ASCII letter (e.g. "a", "e", "x") or repeated single ASCII letter (e.g. "mmm", "aaa", "sss")
        let asciiLettersOnly = lower.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.letters.contains($0) }
        if asciiLettersOnly {
            if lower.count == 1 { return true }
            if Set(lower).count == 1 { return true }
        }

        let noiseFillers: Set<String> = [
            "嗯", "啊", "哦", "呃", "额", "唉", "哎", "诶", "欸", "咦",
            "唔", "呜", "呵", "哈", "嘿", "哼", "啧", "哇", "呀", "啦",
            "呢", "吧", "嘛", "咯", "喽", "噢", "喔", "嘶", "噗", "咳",
            "嗯嗯", "啊啊", "哦哦", "呃呃", "额额", "咳咳", "嘶嘶", "唔唔",
            "uh", "um", "umm", "ah", "oh", "hm", "hmm", "eh", "er",
            "mm", "mmm", "sh", "shh", "tch", "tsk"
        ]
        return noiseFillers.contains(lower)
    }

    /// Bounds thinking-supplement concatenation under `speakerGuestBypass` so continuous
    /// multi-person room chatter cannot endlessly abort and stitch 40-60s transcripts together.
    nonisolated static func shouldSuppressGuestBypassThinkingSupplement(
        guestBypass: Bool,
        activeUtteranceCharCount: Int,
        pendingPartsCount: Int
    ) -> Bool {
        guard guestBypass else { return false }
        return activeUtteranceCharCount >= 45 || pendingPartsCount >= 1
    }

    /// Bounds recovery re-dispatch of pending thinking-supplement segments when the supplement
    /// is rejected by speaker-gate/VAD or transcribes empty, preventing infinite noise loops.
    nonisolated static func shouldRecoverPendingSupplementAfterFilter(
        pendingParts: [String],
        recoveryCount: Int,
        maxRecoveries: Int = AppDelegate.maxChatSupplementRecoveriesPerUtterance
    ) -> Bool {
        guard !pendingParts.isEmpty, recoveryCount < maxRecoveries else { return false }
        let stitched = stitchSupplementalUtterances(pendingParts)
        return !shouldDropChatUtterance(stitched)
    }

    /// Determines whether `onApprovalResolved` may auto-resume a paused continuous chat session.
    /// Only resumes when paused specifically for `.approval` and no other pause reason (meeting,
    /// screen lock, PTT, dictation, showcase) remains active.
    nonisolated static func shouldResumeChatAfterApprovalResolved(
        phase: ChatModePhase,
        pauseReasons: Set<ChatPauseReason>,
        isShowcaseActive: Bool,
        isQuietMeetingActive: Bool,
        isScreenLocked: Bool,
        hasActiveVoiceMode: Bool,
        isDictationRecording: Bool
    ) -> Bool {
        guard phase == .paused, pauseReasons.contains(.approval) else { return false }
        let remainingReasons = pauseReasons.subtracting([.approval])
        guard remainingReasons.isEmpty else { return false }
        return !isShowcaseActive && !isQuietMeetingActive && !isScreenLocked && !hasActiveVoiceMode && !isDictationRecording
    }

    /// Determines whether an incoming SSE `audio_play` event is stale relative to completed/active turn generations.
    nonisolated static func shouldDropStaleAudioPlay(
        eventGen: Int64?,
        activeVoiceTurnGen: UInt64,
        lastCompletedVoiceTurnGen: UInt64
    ) -> Bool {
        guard let g = eventGen, g > 0 else { return false }
        let genU64 = UInt64(g)
        if genU64 <= lastCompletedVoiceTurnGen {
            return true
        }
        if activeVoiceTurnGen > 0 && genU64 < activeVoiceTurnGen {
            return true
        }
        return false
    }

    /// Determines whether `AppWatcher` jealousy auto-trigger should be suppressed.
    nonisolated static func shouldSuppressJealousyTrigger(
        isShowcaseActive: Bool,
        isQuietMeetingActive: Bool,
        isChatModeActive: Bool,
        isScreenLocked: Bool,
        hasActiveVoiceMode: Bool,
        isDictationRecording: Bool
    ) -> Bool {
        return isShowcaseActive
            || isQuietMeetingActive
            || isChatModeActive
            || isScreenLocked
            || hasActiveVoiceMode
            || isDictationRecording
    }

    /// Determines whether an unsolicited background `kind == "report"` stream/audio must yield
    /// so it never kills an active recognizer, hijacks `chatAwaitingDaemonTurn`, or wipes thinking supplements.
    nonisolated static func shouldYieldBackgroundReport(
        kind: String?,
        isChatModeActive: Bool,
        chatModePhase: ChatModePhase,
        chatAwaitingDaemonTurn: Bool,
        userActivelySpeaking: Bool,
        hasActiveVoiceMode: Bool,
        isDictationRecording: Bool
    ) -> Bool {
        guard kind == "report" else { return false }
        if hasActiveVoiceMode || isDictationRecording {
            return true
        }
        guard isChatModeActive else { return false }
        if chatAwaitingDaemonTurn {
            return true
        }
        if chatModePhase == .listening && userActivelySpeaking {
            return true
        }
        return false
    }

    struct ChatL1MismatchUpdate: Equatable {
        let nextStreak: Int
        let shouldBlock: Bool
    }

    nonisolated static let chatL1RequiredConsecutiveMismatches: Int = 2

    /// Resolves mid-utterance L1 speaker probe mismatch streak transitions.
    /// Requires `requiredConsecutive` (default 2) consecutive explicit `speaker_mismatch` probes
    /// before engaging `chatL1Blocked`, resets cleanly on `allowed`, and never blocks on
    /// transient `non_speech` or `insufficient_speech` probes.
    nonisolated static func resolveChatL1MismatchUpdate(
        currentStreak: Int,
        isMismatch: Bool,
        isAllowed: Bool,
        requiredConsecutive: Int = chatL1RequiredConsecutiveMismatches
    ) -> ChatL1MismatchUpdate {
        let threshold = max(1, requiredConsecutive)
        if isAllowed {
            return ChatL1MismatchUpdate(nextStreak: 0, shouldBlock: false)
        }
        if isMismatch {
            let next = max(0, currentStreak) + 1
            return ChatL1MismatchUpdate(nextStreak: next, shouldBlock: next >= threshold)
        }
        return ChatL1MismatchUpdate(nextStreak: max(0, currentStreak), shouldBlock: false)
    }

    /// Determines whether an unsolicited background text-less cue (`gen == nil || gen == 0`,
    /// trimmed `text` empty, `kind != "speech"`) must yield so it never preempts continuous
    /// chat listening/thinking or PTT/dictation with an empty `.speaking` flash.
    nonisolated static func shouldYieldBackgroundCue(
        gen: Int64?,
        text: String?,
        cue: String?,
        kind: String?,
        isChatModeActive: Bool,
        chatModePhase: ChatModePhase,
        chatAwaitingDaemonTurn: Bool,
        hasActiveVoiceMode: Bool,
        isDictationRecording: Bool
    ) -> Bool {
        guard (gen ?? 0) == 0 else { return false }
        let trimmedText = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedText.isEmpty else { return false }
        let normalizedKind = (kind ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedKind != "speech" else { return false }
        let trimmedCue = (cue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCue.isEmpty || !chatAwaitingDaemonTurn else { return false }

        if hasActiveVoiceMode || isDictationRecording {
            return true
        }
        guard isChatModeActive, chatModePhase != .off else { return false }
        if chatModePhase == .listening || chatModePhase == .thinking || !chatAwaitingDaemonTurn {
            return true
        }
        return !trimmedCue.isEmpty
    }

    func syncVoiceEngineSpeakerLockFlag() {
        let active = isChatModeActive && Self.shouldRunSpeakerLockInBargeIn(
            speakerLockEnabled: config.speakerLockEnabled,
            speakerGuestBypass: config.speakerGuestBypass,
            chatSpeakerLockState: chatSpeakerLockState
        )
        voiceEngine.isSpeakerLockValidationActive = active
    }

    private func supplementListeningPreview(currentPartial: String) -> String {
        let partial = currentPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !chatPendingSupplementParts.isEmpty else { return partial }
        let prefixJoined = Self.stitchSupplementalUtterances(chatPendingSupplementParts)
        let prefixPreview = prefixJoined.count > 20 ? "…\(prefixJoined.suffix(20))" : prefixJoined
        if partial.isEmpty {
            return "（补充前文：\(prefixPreview)）"
        }
        return "（补充）\(prefixPreview) \(partial)"
    }

    private func maybeSendChatVoiceWarmup(force: Bool = false) {
        guard daemonConnected else { return }
        let now = Date()
        let isSleeping = (latestHealth?.ttsStatus == "sleeping" || latestHealth?.sttStatus == "sleeping")
        guard force || isSleeping || now.timeIntervalSince(lastChatVoiceWarmupAt) >= 90.0 else {
            return
        }
        lastChatVoiceWarmupAt = now
        Task { await daemon.sendVoiceWarmup() }
    }

    /// Sends abort over sub-ms `/ws/voice` when connected, falling back to HTTP only when WS is disconnected
    /// so we never double-send barge-in requests or spam stale-gen logs.
    private func sendSingleChannelVoiceAbort(
        gen: UInt64,
        playedMs: Int,
        spokenChars: Int = 0,
        partialSpokenText: String = "",
        reason: String? = nil
    ) {
        let sentViaWS = daemon.sendVoiceWSAbort(
            gen: gen,
            playedMs: playedMs,
            spokenChars: spokenChars,
            partialSpokenText: partialSpokenText,
            reason: reason
        )
        if !sentViaWS {
            Task {
                await daemon.sendBargeIn(
                    gen: gen,
                    playedMs: playedMs,
                    spokenChars: spokenChars,
                    partialSpokenText: partialSpokenText,
                    reason: reason
                )
            }
        }
    }

    /// Encodes 16kHz mono signed PCM16 samples into a standard RIFF WAVE payload for owner enrollment.
    nonisolated static func encodeOwnerEnrollWAV(
        pcm16Samples: [Int16],
        sampleRate: Int = 16000
    ) -> Data {
        let pcm16Data = FrameVADTrimmer.packPCM16Data(pcm16Samples)
        return FrameVADTrimmer.encodeWAV(pcm16Data: pcm16Data, sampleRate: UInt32(max(8000, sampleRate)))
    }
    enum ChatPostPlaybackAction: Equatable {
        case none
        case resumeListeningNow(delay: TimeInterval)
        case startTurnDoneWatchdog
    }

    static func resolvePostPlaybackChatAction(
        isChatModeActive: Bool,
        isAnyAudioBusy: Bool,
        isShowcaseActive: Bool,
        hasActiveVoiceMode: Bool,
        isDictationRecording: Bool,
        chatAwaitingDaemonTurn: Bool,
        chatDaemonTurnDone: Bool,
        chatPausedForExternalAudio: Bool,
        chatModePhase: ChatModePhase,
        isBubbleShowingSpeaking: Bool,
        chatTurnHadAudio: Bool
    ) -> ChatPostPlaybackAction {
        guard isChatModeActive,
              !isAnyAudioBusy,
              !isShowcaseActive,
              !hasActiveVoiceMode,
              !isDictationRecording else {
            return .none
        }
        if chatAwaitingDaemonTurn {
            if chatDaemonTurnDone {
                return .resumeListeningNow(delay: chatTurnHadAudio ? 0.55 : 1.15)
            }
            if chatTurnHadAudio || chatModePhase == .speaking || isBubbleShowingSpeaking {
                return .startTurnDoneWatchdog
            }
            return .none
        }
        if chatPausedForExternalAudio || chatModePhase == .speaking || isBubbleShowingSpeaking {
            return .resumeListeningNow(delay: 0.55)
        }
        return .none
    }

    private var isBubbleShowingSpeakingStage: Bool {
        if case .speaking = bubbleController.activeVoiceChatStage {
            return true
        }
        return false
    }

    private var isAnyAudioBusy: Bool {
        audioManager.isBusy || voiceEngine.isPlayingStream
    }

    private func syncCombinedSpeakingState(emotion: String? = nil, speechText: String? = nil) {
        let streamPlaying = voiceEngine.isPlayingStream
        let legacyPlaying = audioManager.playbackState.isPlaying
        let effectiveSpeaking = streamPlaying || legacyPlaying
        let combinedBusy = effectiveSpeaking || audioManager.isBusy

        voiceEngine.setExternalPlaybackActive(legacyPlaying)
        isAudioSpeaking = effectiveSpeaking
        systemMonitor.isSelfPlayingAudio = effectiveSpeaking
        statusBarController.isSpeechActive = combinedBusy
        statusBarController.isSpeechPaused = audioManager.playbackState.isPaused && !streamPlaying
        petController.setSpeechActive(combinedBusy)

        if effectiveSpeaking {
            petController.setState(.speaking, emotion: emotion)
            statusBarController.updateIcon(state: .speaking, connected: daemonConnected)
            if isChatModeActive && chatAwaitingDaemonTurn {
                setChatModePhase(.speaking)
                let text = (speechText?.isEmpty == false ? speechText! : activeStreamingSpeechText)
                if bubbleController.isShowingVoiceChatStage, case .speaking = bubbleController.activeVoiceChatStage {
                    if !text.isEmpty {
                        bubbleController.updateChatSpeakingText(text)
                    }
                } else {
                    bubbleController.showVoiceChatStage(.speaking(text: text, progress: streamPlaying ? 0.08 : 0.12))
                }
            }
        } else {
            detailCardController.setReadingState(false)
            petController.setState(lastDaemonState)
            let iconState: PetState = statusBarController.pendingApprovalCount > 0 ? .approval : lastDaemonState
            statusBarController.updateIcon(state: iconState, connected: daemonConnected)
        }
    }

    func cacheDetailCard(_ card: VoiceDetailCard) {
        if let idx = detailCardCacheOrder.firstIndex(of: card.id) {
            detailCardCacheOrder.remove(at: idx)
        }
        detailCardCacheOrder.append(card.id)
        detailCardCache[card.id] = card
        while detailCardCacheOrder.count > Self.maxDetailCardCacheCount {
            let evicted = detailCardCacheOrder.removeFirst()
            detailCardCache.removeValue(forKey: evicted)
        }
    }

    func wireVoiceCallbacks() {
        // Bind VoiceRecognizer to the unified single-graph VoiceSessionEngine
        voiceRecognizer.sharedSessionEngine = voiceEngine
        VoiceDiagnostics.log("voice_subsystem_ready", fields: "sttBackend=\(config.sttBackend) silenceSec=\(String(format: "%.2f", config.sttSilenceTimeoutSec))")

        // Wire Scheme B Native Voice v2 UI Panel Controllers & Callbacks (zero dangling callbacks)
        wireVoiceV2Panels()

        // Legacy / non-streaming AudioManager (cues & HTTP WAV fallback)
        audioManager.shouldPollMeters = { [weak self] in
            guard let self = self else { return false }
            return self.petController.needsAudioAmplitudeMetering || self.isChatModeActive
        }

        audioManager.onAudioStarted = { [weak self] event in
            guard let self = self else { return }
            if let text = event.text, !text.isEmpty {
                let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                let resolvedKind = (event.kind == "report") ? "report" : "speech"
                self.bubbleController.pushBubble(
                    BubblePayload(
                        id: "audio-\(event.id)",
                        text: text,
                        emotion: event.emotion ?? "neutral",
                        ttlMs: dynamicTTL,
                        kind: resolvedKind
                    ),
                    audioID: event.id
                )
                self.recordAssistantTranscriptChunk(gen: self.activeVoiceTurnGen, text: text, level: nil)
            }
        }

        audioManager.onPlaybackStateChanged = { [weak self] state in
            guard let self = self else { return }
            let combinedActive = state.isActive || self.voiceEngine.isPlayingStream
            self.bubbleController.updatePlaybackState(state)
            self.statusBarController.isSpeechActive = combinedActive
            self.statusBarController.isSpeechPaused = state.isPaused && !self.voiceEngine.isPlayingStream
            self.petController.setSpeechActive(combinedActive)
        }

        audioManager.onSpeakingChanged = { [weak self] speaking, event in
            guard let self = self else { return }
            if speaking {
                // Gate open mic during legacy AudioManager playback (SSE WAV / audition / read-aloud)
                // so speaker output cannot leak echo into SFSpeechRecognizer.
                // NEVER discard an utterance the user is actively speaking for an unsolicited background cue.
                if self.isChatModeActive && self.chatModePhase == .listening && self.activeVoiceMode == nil && !self.isDictationRecording {
                    let userActivelySpeaking = !self.chatLastTranscriptCoreText.isEmpty
                        || (self.chatVADHasDetectedSpeech && self.chatVADSpeechDurationMs >= 250)
                    if userActivelySpeaking && !self.chatAwaitingDaemonTurn {
                        VoiceDiagnostics.log(
                            "external_audio_yielded",
                            fields: "speechMs=\(self.chatVADSpeechDurationMs) textLen=\(self.chatLastTranscriptCoreText.count)"
                        )
                        self.audioManager.bargeIn()
                        return
                    }
                    self.chatPausedForExternalAudio = true
                    self.chatModeSilenceTimer?.invalidate()
                    self.chatModeSilenceTimer = nil
                    self.chatTurnDetectTask?.cancel()
                    self.chatTurnDetectTask = nil
                    self.chatTurnDetectInFlight = false
                    if self.voiceRecognizer.isListening {
                        self.voiceRecognizer.cancel(keepDuplexEngineRunning: true)
                    }
                    self.systemMonitor.isSelfRecordingVoice = false
                    self.setChatModePhase(.speaking)
                    let displayText = event?.text ?? self.activeStreamingSpeechText
                    self.bubbleController.showVoiceChatStage(.speaking(text: displayText, progress: 0.12))
                }
                self.syncCombinedSpeakingState(emotion: event?.emotion, speechText: event?.text)
            } else {
                self.syncCombinedSpeakingState()
                if self.chatPausedForExternalAudio && !self.isAnyAudioBusy {
                    self.chatPausedForExternalAudio = false
                    if self.isChatModeActive && !self.chatAwaitingDaemonTurn && !self.isShowcaseActive && self.activeVoiceMode == nil && !self.isDictationRecording {
                        self.scheduleChatModeResumeListening(delay: 0.55)
                    }
                }
                self.maybeResumeChatListeningAfterTurn()
            }
        }

        audioManager.onAmplitudeUpdate = { [weak self] amp in
            guard let self = self else { return }
            self.petController.setSpeakingAmplitude(amp)
            self.voiceEngine.setExternalOutputRMS(amp)
        }

        // Unified Single-Graph VoiceSessionEngine callbacks (Streaming PCM + Full-Duplex Barge-In + Mic Guard)
        voiceEngine.externalMeetingCheck = { [weak self] in
            self?.readVoiceEngineMeetingFlag() ?? false
        }

        voiceEngine.onTopologyChanged = { [weak self] topology, aecEnabled in
            guard let self = self else { return }
            if self.isChatModeActive {
                self.resetChatSpeakerLock(reason: "topology_change", notifyUser: true)
            }
            self.onAudioTopologyChanged?(topology, aecEnabled)
        }

        // Speaker-gate barge-in & `.thinking` supplement validator: active during continuous chat
        // when neural VAD or speaker lock is enabled. Distinguishes `insufficient_speech` (brief
        // 120ms retry) from `speaker_mismatch` (650ms cooldown), fail-closes on timeout while
        // locked, and logs probe latency for full observability.
        voiceEngine.detailedBargeInValidator = { [weak self] pcm16Data in
            guard let self = self else { return .allowed }
            let ctx: (active: Bool, sessionId: String, mode: String, neuralVad: Bool, speakerLock: Bool, client: DaemonClient) = await MainActor.run {
                let effectiveSpeakerLock = Self.shouldRunSpeakerLockInBargeIn(
                    speakerLockEnabled: self.config.speakerLockEnabled,
                    speakerGuestBypass: self.config.speakerGuestBypass,
                    chatSpeakerLockState: self.chatSpeakerLockState
                )
                let effectiveMode = self.config.speakerLockMode
                let effectiveNeuralVad = self.config.neuralVadEnabled
                let active = self.isChatModeActive
                    && self.daemonConnected
                    && (effectiveNeuralVad || effectiveSpeakerLock)
                    && !self.chatSpeakerSessionID.isEmpty
                return (
                    active,
                    self.chatSpeakerSessionID,
                    effectiveMode,
                    effectiveNeuralVad,
                    effectiveSpeakerLock,
                    self.daemon
                )
            }
            guard ctx.active else { return .allowed }
            let probeStart = ProcessInfo.processInfo.systemUptime
            let resp = await ctx.client.probeSpeaker(
                pcm16Data: pcm16Data,
                sampleRate: 16000,
                sessionId: ctx.sessionId,
                mode: ctx.mode,
                allowEnroll: false,
                neuralVad: ctx.neuralVad,
                speakerLock: ctx.speakerLock,
                timeout: 0.45
            )
            let probeMs = Int(((ProcessInfo.processInfo.systemUptime - probeStart) * 1000.0).rounded())
            let outcome = Self.resolveSpeakerProbeBargeInOutcome(
                response: resp,
                speakerLockActive: ctx.speakerLock
            )
            if let r = resp {
                VoiceDiagnostics.log(
                    "barge_in_probe",
                    fields: String(
                        format: "allowed=%@ available=%@ ok=%@ reason=%@ score=%.3f thresh=%.3f speechSec=%.2f probeMs=%d mode=%@ lock=%@",
                        (outcome == .allowed) ? "true" : "false",
                        r.available ? "true" : "false",
                        r.ok ? "true" : "false",
                        r.filterReason ?? "",
                        r.speakerScore ?? -1.0,
                        r.threshold ?? -1.0,
                        r.speechSec,
                        probeMs,
                        ctx.mode,
                        ctx.speakerLock ? "true" : "false"
                    )
                )
            } else {
                VoiceDiagnostics.log(
                    "barge_in_probe",
                    fields: "allowed=\(outcome == .allowed ? "true" : "false") available=false reason=probe_timeout probeMs=\(probeMs) mode=\(ctx.mode) lock=\(ctx.speakerLock ? "true" : "false")"
                )
            }
            return outcome
        }

        voiceEngine.onThinkingSupplementDetected = { [weak self] seedPCM16 in
            self?.handleThinkingSupplementDetected(seedPCM16: seedPCM16)
        }

        voiceEngine.onStreamPlaybackStateChanged = { [weak self] _, _ in
            guard let self = self else { return }
            self.syncCombinedSpeakingState(speechText: self.activeStreamingSpeechText)
        }

        voiceEngine.onStreamPlaybackFinished = { [weak self] gen, _ in
            guard let self = self else { return }
            self.detailCardController.setReadingState(false)
            if self.isChatModeActive && self.bubbleController.isShowingVoiceChatStage {
                self.bubbleController.updateChatSpeakingProgress(1.0)
            }
            self.activeStreamingSpeechText = ""
            // Daemon emits `stream_tts_end` ONCE after all sentences of the turn finish streaming.
            // Once all scheduled PCM buffers finish playing out locally, we can resume listening
            // immediately (~0.28s) instead of waiting 3.5s for daemon's trailing `voice_turn_done`.
            if self.isChatModeActive && self.chatAwaitingDaemonTurn && !self.isAnyAudioBusy {
                if gen == 0 || gen >= self.activeVoiceTurnGen {
                    self.chatDaemonTurnDone = true
                    self.chatTurnHadAudio = true
                }
            }
            self.maybeResumeChatListeningAfterTurn()
        }

        voiceEngine.onPlaybackProgress = { [weak self] playedMs, gen in
            guard let self = self else { return }
            self.daemon.sendVoiceWSPlayedProgress(gen: gen, playedMs: playedMs)
            if self.isChatModeActive && self.bubbleController.isShowingVoiceChatStage {
                let estTotalMs = max(1800.0, Double(max(6, self.activeStreamingSpeechText.count)) / 4.2 * 1000.0)
                let ratio = min(0.98, max(0.05, Double(playedMs) / estTotalMs))
                self.bubbleController.updateChatSpeakingProgress(ratio)
            }
        }

        voiceEngine.onAmplitudeUpdate = { [weak self] amp in
            self?.petController.setSpeakingAmplitude(amp)
        }

        voiceEngine.onBargeIn = { [weak self] playedMs, turnGen in
            self?.handleFullDuplexBargeIn(playedMs: playedMs, turnGen: turnGen)
        }

        voiceEngine.onMicGuardStateChanged = { [weak self] guardState, reason in
            guard let self = self else { return }
            self.onMicGuardStateChanged?(guardState, reason)
            switch guardState {
            case .suspendedForMeeting:
                if self.isChatModeActive {
                    self.pauseChatModeForInterruption(reason: .meeting)
                }
            case .suspendedForLock:
                if self.isChatModeActive {
                    self.pauseChatModeForInterruption(reason: .screenLock)
                }
                if self.isDictationRecording {
                    self.cancelDictationCapture()
                }
            case .hibernated:
                if self.isChatModeActive {
                    self.exitChatMode(reason: reason)
                }
            case .lowPowerWatch:
                // Guard against stale async delivery if speech already woke MicGuard back to `.active`.
                guard self.voiceEngine.currentMicGuardState == .lowPowerWatch else { break }
                // Pause SFSpeechRecognizer while VoiceSessionEngine keeps ultra-lightweight VAD armed
                if self.chatModePhase == .listening
                    && self.chatLastTranscriptText.isEmpty
                    && (!self.chatVADHasDetectedSpeech || self.chatVADSpeechDurationMs < 200) {
                    self.voiceRecognizer.cancel(keepDuplexEngineRunning: true)
                    self.chatModeSilenceTimer?.invalidate()
                    self.chatModeSilenceTimer = nil
                    self.bubbleController.showVoiceChatStage(.idle)
                }
            case .active:
                break
            }
        }

        voiceEngine.onWatchSpeechDetected = { [weak self] in
            guard let self = self else { return }
            if self.chatModePhase == .listening && !self.voiceRecognizer.isListening && self.activeVoiceMode == nil && !self.isDictationRecording {
                let seed = self.voiceEngine.consumePendingSeedPCM16()
                // Pass preserveIdleClock: true so a noise wake from lowPowerWatch NEVER resets the 90s auto-hibernate clock!
                self.startChatModeListening(seedPCM16: seed, preserveIdleClock: true)
            }
        }

        // Voice Recognizer live partial, waveform level & FrameVADTrimmer telemetry
        voiceRecognizer.onPartialTranscript = { [weak self] text in
            guard let self = self else { return }

            if self.isDictationRecording {
                self.chatShowingHoldHint = false
                self.voiceEngine.noteUserSpeechActivity()
                let locked = self.hotkeyManager.isDictationLocked
                self.setDictationState(.recording(locked: locked, target: self.dictationTarget, draft: text))
                return
            }

            if self.chatModePhase == .listening && self.activeVoiceMode == nil {
                if self.daemonConnected && (self.config.neuralVadEnabled || self.config.speakerLockEnabled) {
                    self.triggerChatL1SpeakerProbeIfNeeded()
                }
                if self.chatL1Blocked {
                    // Suppress noisy/bystander partial text flashes & avoid resetting silence timers
                    return
                }
            }

            guard self.chatModePhase == .listening || self.isClickVoiceCapture else { return }

            let newCore = Self.stripPunctuationAndWhitespace(text)
            guard !newCore.isEmpty else { return }

            let semanticChanged = (newCore != self.chatLastTranscriptCoreText)
            self.chatLastTranscriptText = text

            if semanticChanged {
                let now = Date()
                self.chatShowingHoldHint = false
                self.chatExtendBaselineAt = nil
                let isChatListening = (self.chatModePhase == .listening && self.activeVoiceMode == nil)
                let lockEnforced = isChatListening && Self.shouldRunSpeakerLockInBargeIn(
                    speakerLockEnabled: self.config.speakerLockEnabled,
                    speakerGuestBypass: self.config.speakerGuestBypass,
                    chatSpeakerLockState: self.chatSpeakerLockState
                )
                let mayResetIdleClock = Self.shouldResetChatIdleClockOnLivePartial(
                    isChatListening: isChatListening,
                    speakerLockEnforced: lockEnforced,
                    l1AllowedInTurn: self.chatL1LastAllowedInTurn,
                    vadHasSpeech: self.chatVADHasDetectedSpeech,
                    vadSpeechDurationMs: self.chatVADSpeechDurationMs,
                    coreTextLength: newCore.count
                )
                self.chatLastTranscriptCoreText = newCore
                self.chatLastTranscriptChangeAt = now
                if self.chatLastSpeechAudioAt == .distantPast {
                    self.chatLastSpeechAudioAt = now
                }
                self.smartEndpoint.ingestPartialTranscript(text, at: now)
                if mayResetIdleClock {
                    self.voiceEngine.noteUserSpeechActivity()
                    self.chatIdleSince = now
                    self.chatConsecutiveIdleWindows = 0
                }
                self.chatTurnDetectLastCoreText = ""
                self.chatTurnDetectTask?.cancel()
                self.chatTurnDetectTask = nil
                self.chatTurnDetectInFlight = false

                let displayTranscript = self.supplementListeningPreview(currentPartial: text)
                if self.chatModePhase == .listening, case .waitMore = self.bubbleController.activeVoiceChatStage {
                    self.bubbleController.showVoiceChatStage(.listening(transcript: displayTranscript))
                } else {
                    self.bubbleController.updateListeningTranscript(displayTranscript)
                }
            } else {
                // Punctuation/whitespace-only flicker: refresh visible transcript & classifier punctuation without resetting endpointing timers
                self.smartEndpoint.updatePunctuationOnly(text)
                self.bubbleController.updateListeningTranscript(self.supplementListeningPreview(currentPartial: text))
            }
        }

        // Waveform UI only — VAD speech state and Mic Guard activity are driven by onVADTelemetry below
        voiceRecognizer.onLevelUpdate = { [weak self] level in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.voiceCapsuleController.updateAudioLevel(level)
                return
            }
            self.bubbleController.updateListeningLevel(level)
        }

        voiceRecognizer.onVADTelemetry = { [weak self] telemetry in
            self?.handleVADTelemetry(telemetry)
        }

        voiceRecognizer.onSessionEnded = { [weak self] hadText in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.endDictationCapture()
                return
            }
            if self.isClickVoiceCapture, let mode = self.activeVoiceMode {
                let reason: EndpointCommitReason = hadText ? .normal : .vadNoPartial
                self.endVoiceCapture(mode: mode, fastAfterSilence: true, reason: reason)
                return
            }
            guard self.chatModePhase == .listening else { return }
            if hadText && !(self.chatL1Blocked && self.chatLastTranscriptCoreText.isEmpty) {
                self.commitCurrentChatUtterance(reason: .normal)
            } else if self.chatL1Blocked && self.chatLastTranscriptCoreText.isEmpty {
                self.recycleBlockedChatListeningSilently()
            } else if !self.chatL1Blocked && self.chatVADHasDetectedSpeech && self.chatVADSpeechDurationMs >= 200 {
                self.commitCurrentChatUtterance(reason: .vadNoPartial)
            } else {
                self.handleChatIdleWindowExpired()
            }
        }

        voiceRecognizer.onError = { [weak self] msg in
            guard let self = self else { return }
            self.activeVoiceMode = nil
            self.isDictationRecording = false
            self.hotkeyManager.resetDictationGestureState()
            if self.dictationState.isActive {
                self.setDictationState(.error(msg))
            }
            self.systemMonitor.isSelfRecordingVoice = false
            if self.isChatModeActive {
                self.exitChatMode(reason: nil)
            }
            self.bubbleController.endListening()
            self.petController.setBusyKeepingVisible(false)
            self.bubbleController.showBubble(BubblePayload(text: msg, emotion: "worried", ttlMs: 4200, kind: "error"))
        }

        // Global Hotkeys (⌥Space / ⌥⇧Space / ⌥⌃Space + Right-Option Dictation + Esc cancel)
        hotkeyManager.isRecordingActiveProvider = { [weak self] in
            guard let self = self else { return false }
            return self.activeVoiceMode != nil
                || self.isDictationRecording
                || self.voiceRecognizer.isListening
                || self.isChatModeActive
                || self.bubbleController.isShowingVoiceChatStage
        }

        hotkeyManager.onPress = { [weak self] mode in
            self?.beginVoiceCapture(mode: mode, isClickToggle: false)
        }

        hotkeyManager.onRelease = { [weak self] mode in
            self?.endVoiceCapture(mode: mode)
        }

        hotkeyManager.onToggleChatMode = { [weak self] in
            self?.toggleChatMode(source: .hotkey)
        }

        hotkeyManager.onDictationStart = { [weak self] locked in
            self?.beginDictationCapture(locked: locked)
        }

        hotkeyManager.onDictationStop = { [weak self] in
            self?.endDictationCapture()
        }

        hotkeyManager.onDictationCancel = { [weak self] in
            self?.cancelDictationCapture()
        }

        hotkeyManager.onDictationCycleTarget = { [weak self] in
            self?.cycleDictationTarget()
        }

        hotkeyManager.onEscapeCancel = { [weak self] in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.cancelDictationCapture()
            } else if self.activeVoiceMode != nil {
                self.cancelVoiceCapture()
            } else if self.isChatModeActive {
                self.exitChatMode(reason: "已取消语音录音并退出连续聊天模式")
            } else if self.bubbleController.isShowingVoiceChatStage {
                self.stopAllSpeech(clearBubbles: false)
                self.bubbleController.endVoiceChatStage()
            }
        }
    }

    // MARK: - Full-Duplex Barge-In, Thinking Supplement & Speech Stop

    private func handleThinkingSupplementDetected(seedPCM16: Data?) {
        guard isChatModeActive,
              chatModePhase == .thinking,
              activeVoiceMode == nil,
              !isDictationRecording,
              !isShowcaseActive,
              !isAnyAudioBusy else {
            return
        }
        // Prevent noise-driven thinking_supplement -> filter -> re-dispatch loops
        if Date() < chatSupplementSuppressUntil || chatSupplementRecoveryCount >= Self.maxChatSupplementRecoveriesPerUtterance {
            VoiceDiagnostics.log(
                "thinking_supplement_suppressed",
                fields: "recoveries=\(chatSupplementRecoveryCount) cooldownActive=\(Date() < chatSupplementSuppressUntil)"
            )
            return
        }

        // Prevent runaway room-chatter concatenation during `.thinking` when guest_bypass is open
        if Self.shouldSuppressGuestBypassThinkingSupplement(
            guestBypass: config.speakerGuestBypass,
            activeUtteranceCharCount: chatActiveThinkingUtterance.count,
            pendingPartsCount: chatPendingSupplementParts.count
        ) {
            VoiceDiagnostics.log(
                "thinking_supplement_suppressed",
                fields: "reason=guest_bypass_cap activeChars=\(chatActiveThinkingUtterance.count) parts=\(chatPendingSupplementParts.count)"
            )
            return
        }

        // Preserve any already-dispatched utterance in the supplement queue (capped to prevent runaway loops)
        let dispatchedText = chatActiveThinkingUtterance.trimmingCharacters(in: .whitespacesAndNewlines)
        if !dispatchedText.isEmpty && chatPendingSupplementParts.count < Self.maxChatSupplementSegments {
            chatPendingSupplementParts.append(dispatchedText)
        }
        chatActiveThinkingUtterance = ""

        // If Qwen3-ASR refinement for the prior utterance is still running, mark it for silent backfill
        // instead of discarding its high-accuracy transcription.
        if chatActiveRefineToken > 0 {
            chatRefiningInterruptedForSupplementToken = chatActiveRefineToken
        }

        // Invalidate any in-flight `sendVoiceInput` HTTP call and abort daemon thinking cleanly
        // with `reason: "thinking_supplement"` so companion_memory.json is never polluted.
        chatDispatchToken &+= 1
        let abortGen = chatAwaitingDaemonTurn ? activeVoiceTurnGen : 0
        if abortGen > 0 {
            voiceEngine.markPlaybackGenAborted(abortGen)
            if abortGen > lastCompletedVoiceTurnGen {
                lastCompletedVoiceTurnGen = abortGen
            }
        }
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
        chatPausedForExternalAudio = false
        chatModeTurnTimeoutTask?.cancel()
        chatModeTurnTimeoutTask = nil
        chatPostPlaybackWatchdogTask?.cancel()
        chatPostPlaybackWatchdogTask = nil
        activeStreamingSpeechText = ""

        sendSingleChannelVoiceAbort(
            gen: 0,
            playedMs: 0,
            spokenChars: 0,
            partialSpokenText: "",
            reason: "thinking_supplement"
        )

        VoiceDiagnostics.log(
            "thinking_supplement_trigger",
            fields: "parts=\(chatPendingSupplementParts.count) refiningBackfill=\(chatActiveRefineToken > 0) seedBytes=\(seedPCM16?.count ?? 0)"
        )

        startChatModeListening(seedPCM16: seedPCM16, afterBargeIn: false, isSupplement: true)
    }

    private func handleFullDuplexBargeIn(playedMs: Int, turnGen: UInt64) {
        let effectiveGen = (turnGen > 0) ? turnGen : activeVoiceTurnGen
        // Advance aborted/completed watermarks immediately so any lagging stream_tts_start,
        // PCM chunks, or voice_turn_done from the aborted turn are strictly dropped.
        if effectiveGen > 0 {
            voiceEngine.markPlaybackGenAborted(effectiveGen)
            if effectiveGen > lastCompletedVoiceTurnGen {
                lastCompletedVoiceTurnGen = effectiveGen
            }
        }
        // Clear external-audio pause & turn-awaiting flags BEFORE audioManager.bargeIn()
        // so its synchronous onSpeakingChanged(false) callback cannot schedule a duplicate
        // delayed resume colliding with immediate startChatModeListening() below.
        chatPausedForExternalAudio = false
        chatPostPlaybackWatchdogTask?.cancel()
        chatPostPlaybackWatchdogTask = nil
        chatActiveThinkingUtterance = ""
        chatPendingSupplementParts.removeAll()
        chatSupplementRecoveryCount = 0
        chatSupplementSuppressUntil = .distantPast
        if isChatModeActive {
            chatAwaitingDaemonTurn = false
            chatDaemonTurnDone = false
            chatModeTurnTimeoutTask?.cancel()
            chatModeTurnTimeoutTask = nil
        }
        // Also silence any legacy AudioManager cue
        audioManager.bargeIn()
        voiceEngine.setExternalPlaybackActive(false)

        // Estimate spoken chars from speech text & played duration (~4.2 Chinese chars/sec average)
        let fullSpoken = activeStreamingSpeechText.trimmingCharacters(in: .whitespacesAndNewlines)
        let estimatedChars: Int
        let partialText: String
        let unspokenText: String
        let spokenPercent: Int
        if !fullSpoken.isEmpty && playedMs > 0 {
            let est = max(1, min(fullSpoken.count, Int((Double(playedMs) / 1000.0 * 4.2).rounded())))
            estimatedChars = est
            partialText = String(fullSpoken.prefix(est))
            unspokenText = est < fullSpoken.count ? String(fullSpoken.dropFirst(est)) : ""
            spokenPercent = max(1, min(99, Int((Double(est) / Double(max(1, fullSpoken.count)) * 100.0).rounded())))
        } else {
            estimatedChars = 0
            partialText = ""
            unspokenText = fullSpoken
            spokenPercent = 0
        }

        markLatestAssistantInterrupted(gen: effectiveGen, playedMs: playedMs, spokenChars: estimatedChars)
        lastChatBargeInContext = (spoken: partialText, unspoken: unspokenText, percent: spokenPercent)
        activeStreamingSpeechText = ""

        // Notify Daemon over sub-ms WS (falling back to HTTP only when WS is disconnected)
        sendSingleChannelVoiceAbort(
            gen: effectiveGen,
            playedMs: playedMs,
            spokenChars: estimatedChars,
            partialSpokenText: partialText,
            reason: "barge_in"
        )

        if isChatModeActive {
            // Immediately transition back to listening and replay up to ~950ms barge-in opening speech
            let seed = voiceEngine.consumePendingSeedPCM16()
            startChatModeListening(seedPCM16: seed, afterBargeIn: true)
        }
    }

    func stopAllSpeech(clearBubbles: Bool) {
        let gen = activeVoiceTurnGen
        let playedMs = voiceEngine.stopStreamPlayback(reason: "manual_stop", abortedGen: gen)
        if gen > lastCompletedVoiceTurnGen {
            lastCompletedVoiceTurnGen = gen
        }
        activeStreamingSpeechText = ""
        chatActiveThinkingUtterance = ""
        chatPendingSupplementParts.removeAll()
        chatSupplementRecoveryCount = 0
        chatSupplementSuppressUntil = .distantPast
        audioManager.bargeIn()
        chatPostPlaybackWatchdogTask?.cancel()
        chatPostPlaybackWatchdogTask = nil
        // Use gen=0 for explicit user stop so daemon unconditionally cancels any in-flight
        // or newly-allocated turn (never rejected as stale if HTTP response hasn't updated activeVoiceTurnGen yet).
        sendSingleChannelVoiceAbort(gen: 0, playedMs: playedMs, reason: "manual_stop")
        if clearBubbles {
            bubbleController.clearBubbleStack()
        }
        if isChatModeActive {
            let needsResume = chatAwaitingDaemonTurn
                || chatPausedForExternalAudio
                || chatModePhase == .speaking
                || chatModePhase == .thinking
                || isBubbleShowingSpeakingStage
            chatAwaitingDaemonTurn = false
            chatDaemonTurnDone = false
            chatPausedForExternalAudio = false
            chatModeTurnTimeoutTask?.cancel()
            chatModeTurnTimeoutTask = nil
            if needsResume && chatModePhase != .listening {
                scheduleChatModeResumeListening(delay: 0.30)
            }
        }
    }

    // MARK: - Push-to-Talk Voice Capture (⌥Space / ⌥⇧Space)

    func beginVoiceCapture(mode: VoiceHotkeyMode, isClickToggle: Bool = false) {
        if !config.sttEnabled {
            bubbleController.showToast("🎙️ 语音识别（STT）已关闭，请在运行模式或设置中心开启后再说话", duration: 3.4, forceShow: true)
            return
        }
        if !config.companionEnabled {
            bubbleController.showToast("🤖 AI 伴侣引擎已关闭，请在运行模式或设置中心开启后再语音对话", duration: 3.4, forceShow: true)
            return
        }
        if isDictationRecording {
            cancelDictationCapture()
        }

        stopLocalShowcase()
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false

        // Remember whether chat mode was ALREADY `.paused` BEFORE this PTT press!
        // Fixes the bug where pressing `⌥⇧Space` while chat mode was `.paused` hijacked it back into chat!
        chatModeWasPausedBeforePTT = (chatModePhase == .paused)

        if isChatModeActive {
            chatModeSilenceTimer?.invalidate()
            chatModeSilenceTimer = nil
            chatModeResumeTask?.cancel()
            chatModeTurnTimeoutTask?.cancel()
            chatAwaitingDaemonTurn = false
            chatDaemonTurnDone = false
            if chatModePhase == .listening {
                voiceRecognizer.cancel(keepDuplexEngineRunning: true)
            }
            chatPauseReasons.insert(.ptt)
            setChatModePhase(.paused)
        }

        let gen = activeVoiceTurnGen
        let playedMs = voiceEngine.stopStreamPlayback(reason: "ptt_barge_in", abortedGen: gen)
        if gen > lastCompletedVoiceTurnGen {
            lastCompletedVoiceTurnGen = gen
        }
        audioManager.bargeIn()
        if gen > 0 || playedMs > 0 {
            sendSingleChannelVoiceAbort(
                gen: gen,
                playedMs: playedMs,
                reason: "ptt"
            )
        }
        Task {
            await daemon.sendVoiceWarmup()
        }

        voiceCaptureToken &+= 1
        let captureToken = voiceCaptureToken
        activeVoiceMode = mode
        isClickVoiceCapture = isClickToggle
        resetTurnVADAndEndpointState()
        systemMonitor.isSelfRecordingVoice = true
        petController.setBusyKeepingVisible(true)
        petController.setState(.thinking)
        bubbleController.showListening(mode: mode, transcript: "", chatMode: false)

        Task {
            let started = await voiceRecognizer.startListening(keepDuplexEngineRunning: self.isChatModeActive)
            // If user already released/cancelled before startListening finished, tear down mic immediately.
            guard self.voiceCaptureToken == captureToken, self.activeVoiceMode != nil else {
                if started {
                    self.voiceRecognizer.cancel(keepDuplexEngineRunning: self.isChatModeActive)
                }
                return
            }
            if !started {
                self.activeVoiceMode = nil
                self.isClickVoiceCapture = false
                self.systemMonitor.isSelfRecordingVoice = false
                self.petController.setBusyKeepingVisible(false)
                self.petController.setState(self.lastDaemonState)
                return
            }
            VoiceDiagnostics.log(
                "listen_start",
                fields: "mode=\(isClickToggle ? "click" : "ptt") hotkey=\(mode.rawValue) sttBackend=\(self.config.sttBackend)"
            )
            if isClickToggle {
                self.startClickCaptureSilenceTimer()
            }
        }
    }

    private func startClickCaptureSilenceTimer() {
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = Timer.scheduledTimer(withTimeInterval: STTSilenceTuning.pollIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isClickVoiceCapture, let mode = self.activeVoiceMode else {
                    self?.clickCaptureSilenceTimer?.invalidate()
                    self?.clickCaptureSilenceTimer = nil
                    return
                }
                if let reason = self.evaluateSmartEndpointReason(now: Date()) {
                    self.endVoiceCapture(mode: mode, fastAfterSilence: true, reason: reason)
                }
            }
        }
    }

    struct STTRefinementOutcome: Equatable {
        let text: String
        let rawText: String
        let degraded: Bool
        let engine: String
        let degradedReason: String?
        let filtered: Bool
        let filterReason: String?
        let speakerScore: Double?
        let lockState: String?
        let rejectedStreak: Int?
        let guestWakeMatched: String?
        let overlapSliced: Bool
        let tseApplied: Bool
        let tseBackend: String?
        let tseLatencyMs: Int?
        var multiSpeakerDetected: Bool = false
    }

    /// Pure decision engine for STT refinement results.
    /// In continuous hands-free chat mode (`source == "chat"`), enforces strict Fail-Closed whenever
    /// audio is too short (`< 0.22s`), the backend returns filtered or empty text (`resp.ok && (resp.filtered || refined.isEmpty)`),
    /// or the backend is disconnected / times out / returns an error — NEVER reviving an unverified `appleDraft`!
    /// Explicit push-to-talk / dictation (`source != "chat"`) retains offline Apple draft fallback when backend is unreachable.
    @inline(never)
    nonisolated static func resolveSTTRefinementOutcome(
        source: String,
        sttBackend: String,
        packId: String,
        daemonConnected: Bool,
        appleDraft: String,
        hasValidWAV: Bool,
        durationSec: Double,
        timeoutSec: TimeInterval,
        response: VoiceTranscribeResponse?
    ) -> STTRefinementOutcome {
        let isChatSource = (source == "chat")
        let draft = AppConfig.applySTTCorrections(
            appleDraft.trimmingCharacters(in: .whitespacesAndNewlines),
            activePackId: packId
        )

        guard sttBackend != STTBackendMode.apple.rawValue else {
            return STTRefinementOutcome(
                text: draft,
                rawText: appleDraft,
                degraded: false,
                engine: "apple",
                degradedReason: nil,
                filtered: false,
                filterReason: nil,
                speakerScore: nil,
                lockState: nil,
                rejectedStreak: nil,
                guestWakeMatched: nil,
                overlapSliced: false,
                tseApplied: false,
                tseBackend: nil,
                tseLatencyMs: nil
            )
        }

        guard daemonConnected else {
            let reason = "本地 Daemon 未连接，已降级为系统离线识别"
            if isChatSource {
                return STTRefinementOutcome(
                    text: "",
                    rawText: "",
                    degraded: true,
                    engine: "chat_fail_closed",
                    degradedReason: reason,
                    filtered: true,
                    filterReason: "daemon_disconnected",
                    speakerScore: nil,
                    lockState: nil,
                    rejectedStreak: nil,
                    guestWakeMatched: nil,
                    overlapSliced: false,
                    tseApplied: false,
                    tseBackend: nil,
                    tseLatencyMs: nil
                )
            }
            return STTRefinementOutcome(
                text: draft,
                rawText: appleDraft,
                degraded: true,
                engine: "apple_fallback",
                degradedReason: reason,
                filtered: false,
                filterReason: nil,
                speakerScore: nil,
                lockState: nil,
                rejectedStreak: nil,
                guestWakeMatched: nil,
                overlapSliced: false,
                tseApplied: false,
                tseBackend: nil,
                tseLatencyMs: nil
            )
        }

        guard hasValidWAV, durationSec >= 0.22 else {
            if isChatSource {
                return STTRefinementOutcome(
                    text: "",
                    rawText: "",
                    degraded: false,
                    engine: "chat_short_gate",
                    degradedReason: nil,
                    filtered: true,
                    filterReason: "audio_too_short",
                    speakerScore: nil,
                    lockState: nil,
                    rejectedStreak: nil,
                    guestWakeMatched: nil,
                    overlapSliced: false,
                    tseApplied: false,
                    tseBackend: nil,
                    tseLatencyMs: nil
                )
            }
            return STTRefinementOutcome(
                text: draft,
                rawText: appleDraft,
                degraded: false,
                engine: "apple",
                degradedReason: nil,
                filtered: false,
                filterReason: nil,
                speakerScore: nil,
                lockState: nil,
                rejectedStreak: nil,
                guestWakeMatched: nil,
                overlapSliced: false,
                tseApplied: false,
                tseBackend: nil,
                tseLatencyMs: nil
            )
        }

        let reason = timeoutSec >= 20.0
            ? "本地精转冷启动超时（>\(Int(timeoutSec))s），已降级为系统离线草稿"
            : "本地精转超时或不可用，已降级为系统离线草稿"

        if let resp = response {
            let refined = AppConfig.applySTTCorrections(
                resp.text.trimmingCharacters(in: .whitespacesAndNewlines),
                activePackId: packId
            )

            // CRITICAL: Filtered by neural VAD / speaker-lock -> NEVER mark degraded & NEVER fall back to appleDraft!
            if resp.ok && resp.filtered {
                return STTRefinementOutcome(
                    text: "",
                    rawText: "",
                    degraded: false,
                    engine: resp.engine ?? "speaker_gate",
                    degradedReason: nil,
                    filtered: true,
                    filterReason: resp.filterReason,
                    speakerScore: resp.speakerScore,
                    lockState: resp.lockState,
                    rejectedStreak: resp.rejectedStreak,
                    guestWakeMatched: resp.guestWakeMatched,
                    overlapSliced: resp.overlapSliced ?? false,
                    tseApplied: resp.tseApplied ?? false,
                    tseBackend: resp.tseBackend,
                    tseLatencyMs: resp.tseLatencyMs
                )
            }

            if resp.ok && !refined.isEmpty {
                return STTRefinementOutcome(
                    text: refined,
                    rawText: resp.rawText ?? appleDraft,
                    degraded: resp.degraded,
                    engine: resp.engine ?? sttBackend,
                    degradedReason: resp.degraded ? "本地精转返回降级结果" : nil,
                    filtered: false,
                    filterReason: nil,
                    speakerScore: resp.speakerScore,
                    lockState: resp.lockState,
                    rejectedStreak: resp.rejectedStreak,
                    guestWakeMatched: resp.guestWakeMatched,
                    overlapSliced: resp.overlapSliced ?? false,
                    tseApplied: resp.tseApplied ?? false,
                    tseBackend: resp.tseBackend,
                    tseLatencyMs: resp.tseLatencyMs,
                    multiSpeakerDetected: resp.multiSpeakerDetected ?? false
                )
            }

            // CRITICAL: Backend explicitly succeeded with empty text (e.g. Qwen3-ASR empty-speech rule or energy gate):
            // in chat mode MUST fail-closed instead of reviving an unverified appleDraft!
            if resp.ok && refined.isEmpty && isChatSource {
                return STTRefinementOutcome(
                    text: "",
                    rawText: "",
                    degraded: false,
                    engine: resp.engine ?? sttBackend,
                    degradedReason: nil,
                    filtered: true,
                    filterReason: resp.filterReason ?? "empty_transcript",
                    speakerScore: resp.speakerScore,
                    lockState: resp.lockState,
                    rejectedStreak: resp.rejectedStreak,
                    guestWakeMatched: resp.guestWakeMatched,
                    overlapSliced: resp.overlapSliced ?? false,
                    tseApplied: resp.tseApplied ?? false,
                    tseBackend: resp.tseBackend,
                    tseLatencyMs: resp.tseLatencyMs
                )
            }

            if isChatSource {
                return STTRefinementOutcome(
                    text: "",
                    rawText: "",
                    degraded: true,
                    engine: "chat_fail_closed",
                    degradedReason: reason,
                    filtered: true,
                    filterReason: "backend_error",
                    speakerScore: resp.speakerScore,
                    lockState: resp.lockState,
                    rejectedStreak: resp.rejectedStreak,
                    guestWakeMatched: resp.guestWakeMatched,
                    overlapSliced: resp.overlapSliced ?? false,
                    tseApplied: resp.tseApplied ?? false,
                    tseBackend: resp.tseBackend,
                    tseLatencyMs: resp.tseLatencyMs
                )
            }
        } else if isChatSource {
            // Backend timeout / 503 / network error:
            // Continuous chat mode MUST fail-closed so speaker-lock / neural VAD can never be bypassed!
            return STTRefinementOutcome(
                text: "",
                rawText: "",
                degraded: true,
                engine: "chat_fail_closed",
                degradedReason: reason,
                filtered: true,
                filterReason: "backend_timeout",
                speakerScore: nil,
                lockState: nil,
                rejectedStreak: nil,
                guestWakeMatched: nil,
                overlapSliced: false,
                tseApplied: false,
                tseBackend: nil,
                tseLatencyMs: nil
            )
        }

        return STTRefinementOutcome(
            text: draft,
            rawText: appleDraft,
            degraded: true,
            engine: "apple_fallback",
            degradedReason: reason,
            filtered: false,
            filterReason: nil,
            speakerScore: nil,
            lockState: nil,
            rejectedStreak: nil,
            guestWakeMatched: nil,
            overlapSliced: false,
            tseApplied: false,
            tseBackend: nil,
            tseLatencyMs: nil
        )
    }

    /// Distinguishes cold-start (22s) vs warm-state (8s) local STT refinement timeout.
    private func resolveSTTRefinementTimeoutSec() -> TimeInterval {
        let sttStatus = (latestHealth?.sttStatus ?? "").lowercased()
        let isColdByHealth = (sttStatus == "sleeping" || sttStatus == "starting")
        let isColdByIdle = Date().timeIntervalSince(lastSTTRefineSuccessAt) > 270.0
        return (isColdByHealth || isColdByIdle) ? 22.0 : 8.0
    }

    /// Refines the Apple SFSpeechRecognizer draft with local MLX Qwen3-ASR / SenseVoice (binary WAV upload,
    /// zero double Base64). Enforces Fail-Closed in continuous chat mode (`source == "chat"`) on short audio,
    /// filtered/empty backend responses, or backend unavailability; retains fallback only for explicit PTT/dictation.
    private func refineTranscriptIfNeeded(
        appleDraft: String,
        wavData: Data?,
        durationSec: Double,
        sessionId: String? = nil,
        source: String = "",
        speakerLockOverride: Bool? = nil
    ) async -> STTRefinementOutcome {
        let timeoutSec = resolveSTTRefinementTimeoutSec()
        let shouldCallDaemon = (config.sttBackend != STTBackendMode.apple.rawValue)
            && daemonConnected
            && (wavData != nil)
            && (durationSec >= 0.22)

        var response: VoiceTranscribeResponse?
        if shouldCallDaemon, let wav = wavData {
            let draft = AppConfig.applySTTCorrections(
                appleDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                activePackId: config.packId
            )
            let coldTag = (timeoutSec >= 20.0) ? "（首次冷启动预热中…）" : ""
            let hint = draft.isEmpty ? "✨ 正在本地高精度识别\(coldTag)…" : "\(draft)  ✨ 本地精转校对中\(coldTag)…"
            bubbleController.updateListeningTranscript(hint)

            let hotwords = AppConfig.effectiveSTTHotwords(config.sttHotwords, activePack: activePack)
            response = await daemon.transcribeAudio(
                wavData: wav,
                backend: config.sttBackend,
                hotwords: hotwords,
                language: "zh",
                sessionId: sessionId,
                source: source.isEmpty ? nil : source,
                speakerLock: speakerLockOverride,
                timeout: timeoutSec
            )

            if let resp = response, source == "chat" {
                if let ls = resp.lockState, !ls.isEmpty {
                    chatSpeakerLockState = ls
                    bubbleController.updateSpeakerLockBadgeState(
                        speakerLockEnabled: config.speakerLockEnabled,
                        ownerEnrolled: ownerVoiceprintStatus?.enrolled ?? false,
                        guestBypass: config.speakerGuestBypass,
                        chatSpeakerLockState: ls
                    )
                }
                if let streak = resp.rejectedStreak {
                    chatSpeakerRejectedStreak = streak
                }
            }
        }

        let outcome = Self.resolveSTTRefinementOutcome(
            source: source,
            sttBackend: config.sttBackend,
            packId: config.packId,
            daemonConnected: daemonConnected,
            appleDraft: appleDraft,
            hasValidWAV: wavData != nil,
            durationSec: durationSec,
            timeoutSec: timeoutSec,
            response: response
        )

        if outcome.degraded {
            notifySTTDegradedIfNeeded(reason: outcome.degradedReason ?? "本地精转引擎已降级（\(outcome.engine)）")
        } else if shouldCallDaemon {
            if !outcome.filtered && !outcome.text.isEmpty {
                lastSTTRefineSuccessAt = Date()
            }
            onVoiceDegraded?(false, nil)
        }

        return outcome
    }

    private func notifySTTDegradedIfNeeded(reason: String) {
        onVoiceDegraded?(true, reason)
    }

    func endVoiceCapture(mode: VoiceHotkeyMode, fastAfterSilence: Bool = false, reason: EndpointCommitReason = .manual) {
        guard activeVoiceMode != nil else { return }
        voiceCaptureToken &+= 1
        let effectiveMode = activeVoiceMode ?? mode
        let wasPausedBefore = chatModeWasPausedBeforePTT
        let wasClick = isClickVoiceCapture
        let speechMs = chatVADSpeechDurationMs
        let trailingMs = effectiveTrailingSilenceMs(now: Date())
        let textLen = chatLastTranscriptCoreText.count
        activeVoiceMode = nil
        chatModeWasPausedBeforePTT = false
        hotkeyManager.resetActiveMode()
        isClickVoiceCapture = false
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        systemMonitor.isSelfRecordingVoice = false

        VoiceDiagnostics.log(
            "commit",
            fields: "reason=\(reason.rawValue) mode=\(wasClick ? "click" : "ptt") speechMs=\(speechMs) trailingMs=\(trailingMs) textLen=\(textLen)"
        )

        Task {
            let tailGrace = fastAfterSilence ? 0.0 : VoiceRecognizer.pushToTalkTailGraceSec
            let useLocalRefinement = (self.config.sttBackend != STTBackendMode.apple.rawValue) && self.daemonConnected
            let appleDraft = await voiceRecognizer.stopAndFinalize(
                tailGraceSec: tailGrace,
                fastAfterSilence: fastAfterSilence || useLocalRefinement,
                keepDuplexEngineRunning: self.isChatModeActive && !wasPausedBefore,
                skipAppleWaitWhenEmpty: useLocalRefinement
            )
            let wavData = voiceRecognizer.lastRecordedWAV
            let wavDur = voiceRecognizer.lastRecordedDurationSec
            voiceRecognizer.clearRecordedWAV()
            let outcome = await self.refineTranscriptIfNeeded(
                appleDraft: appleDraft,
                wavData: wavData,
                durationSec: wavDur,
                sessionId: nil,
                source: "ptt"
            )
            VoiceDiagnostics.log(
                "refine_result",
                fields: "mode=\(wasClick ? "click" : "ptt") engine=\(outcome.engine) degraded=\(outcome.degraded) wavSec=\(String(format: "%.2f", wavDur)) draftLen=\(appleDraft.count) finalLen=\(outcome.text.count)"
            )
            let transcript = outcome.text
            self.bubbleController.endListening()
            self.petController.setBusyKeepingVisible(self.isChatModeActive && !wasPausedBefore)

            if outcome.filtered {
                self.petController.setState(self.lastDaemonState)
                if self.isChatModeActive && !wasPausedBefore {
                    self.scheduleChatModeResumeListening(delay: 0.25)
                }
                return
            }

            guard !transcript.isEmpty else {
                self.petController.setState(self.lastDaemonState)
                if self.isChatModeActive && !wasPausedBefore {
                    self.scheduleChatModeResumeListening(delay: 0.35)
                    return
                }
                self.bubbleController.showBubble(BubblePayload(
                    text: "刚刚没听清哦~ 请按住 ⌥Space 说话（或按 ⌥⌃Space 开启免唤醒连续聊天），并确认已允许麦克风权限",
                    emotion: "worried",
                    ttlMs: 4200,
                    kind: "status"
                ))
                return
            }

            self.recordUserTranscript(text: transcript, degraded: outcome.degraded, engine: outcome.engine)

            // Fix: Only route into continuous chat turn if chat mode was actively engaged (not `.paused`)
            // AND the user did NOT explicitly invoke `.dispatch` (`⌥⇧Space`).
            if self.isChatModeActive && !wasPausedBefore && effectiveMode == .auto {
                self.dispatchChatUtterance(transcript, mode: effectiveMode, source: wasClick ? "click" : "ptt")
                return
            }

            self.userVoiceReplyGraceUntil = Date().addingTimeInterval(45)
            self.petController.setState(.thinking)
            let prefix = effectiveMode == .dispatch ? "🚀 已派发：" : "💬 "
            let degBadge = outcome.degraded ? " [离线草稿]" : ""
            self.bubbleController.showBubble(BubblePayload(
                text: "\(prefix)\(transcript)\(degBadge)",
                emotion: "neutral",
                ttlMs: 3600,
                kind: "voice_echo"
            ))

            let response = await self.daemon.sendVoiceInput(
                text: transcript,
                mode: effectiveMode.rawValue,
                target: "app_sidebar",
                source: wasClick ? "click" : "ptt"
            )
            if let gen = response?.gen, gen > self.activeVoiceTurnGen {
                self.activeVoiceTurnGen = gen
            }

            if response == nil && !self.daemonConnected {
                self.petController.setState(.happy)
                self.bubbleController.showBubble(BubblePayload(
                    text: "听到啦：「\(transcript)」~ 等本地 Daemon 启动后我就能立刻帮你处理啦✨",
                    emotion: "happy",
                    ttlMs: 5000,
                    kind: "status"
                ))
            }

            // If chat mode was actively running before a `.dispatch` PTT, keep chat paused until user resumes or re-enter cleanly
            if self.isChatModeActive && wasPausedBefore {
                self.setChatModePhase(.paused)
            }
        }
    }

    func toggleClickVoiceCapture(mode: VoiceHotkeyMode) {
        if activeVoiceMode != nil {
            endVoiceCapture(mode: activeVoiceMode!)
        } else {
            beginVoiceCapture(mode: mode, isClickToggle: true)
        }
    }

    func cancelVoiceCapture() {
        voiceCaptureToken &+= 1
        activeVoiceMode = nil
        chatModeWasPausedBeforePTT = false
        hotkeyManager.resetActiveMode()
        isClickVoiceCapture = false
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        systemMonitor.isSelfRecordingVoice = false
        resetTurnVADAndEndpointState()
        voiceRecognizer.cancel(keepDuplexEngineRunning: isChatModeActive)
        bubbleController.endListening()
        if !isChatModeActive {
            bubbleController.endVoiceChatStage()
        }
        petController.setBusyKeepingVisible(isChatModeActive)
        petController.setState(lastDaemonState)
    }

    // MARK: - Short-Input Dictation Mode (Right-Option Hold / Double-Tap Lock / Esc Cancel)

    func setDictationState(_ next: DictationSessionState) {
        dictationState = next
        onDictationStateChanged?(next)
    }

    func beginDictationCapture(locked: Bool) {
        if !config.sttEnabled {
            bubbleController.showToast("🎙️ 语音识别（STT）已关闭，请在设置中心开启后再使用短输入上屏", duration: 3.2, forceShow: true)
            hotkeyManager.resetDictationGestureState()
            return
        }

        // Probe foreground AXUIElement focus & check strict password / 1Password / Keychain blacklist
        let ctx = dictationInjector.inspectForegroundContext()
        if ctx.isBlockedSensitiveContext {
            let reason = ctx.blockedReason ?? "检测到密码输入框或敏感应用，已自动跳过短输入上屏"
            hotkeyManager.resetDictationGestureState()
            setDictationState(.blocked(reason: reason))
            bubbleController.showToast("🔒 \(reason)", duration: 3.4, forceShow: true)
            return
        }

        // Pause any active chat or PTT capture cleanly
        if activeVoiceMode != nil {
            cancelVoiceCapture()
        }
        if isChatModeActive {
            pauseChatModeForInterruption(reason: .dictation)
        }

        dictationCaptureToken &+= 1
        let captureToken = dictationCaptureToken
        dictationContext = ctx
        dictationTarget = .typeAtCursor
        isDictationRecording = true
        systemMonitor.isSelfRecordingVoice = true
        let activePetFrame = (config.petWindowEnabled && !isManuallyHidden && !isAutoHidden)
            ? petController.panel.frame
            : .zero
        voiceCapsuleController.updateAnchor(petFrame: activePetFrame)
        voiceCapsuleController.setBubblePosition(config.bubblePosition)
        voiceCapsuleController.updateForegroundAppHint(ctx.activeAppName)
        setDictationState(.recording(locked: locked, target: dictationTarget, draft: ""))

        Task {
            await daemon.sendVoiceWarmup()
        }
        Task {
            let started = await voiceRecognizer.startListening(keepDuplexEngineRunning: false)
            guard self.dictationCaptureToken == captureToken, self.isDictationRecording else {
                if started {
                    self.voiceRecognizer.cancel(keepDuplexEngineRunning: false)
                }
                return
            }
            if !started {
                self.isDictationRecording = false
                self.systemMonitor.isSelfRecordingVoice = false
                self.hotkeyManager.resetDictationGestureState()
                self.setDictationState(.error("无法启动麦克风录音"))
            } else {
                VoiceDiagnostics.log("listen_start", fields: "mode=dictation locked=\(locked) sttBackend=\(self.config.sttBackend)")
            }
        }
    }

    func selectDictationTarget(_ target: DictationRouteTarget) {
        guard isDictationRecording else { return }
        dictationTarget = target
        let draft = voiceRecognizer.latestTranscript
        setDictationState(.recording(locked: hotkeyManager.isDictationLocked, target: dictationTarget, draft: draft))
    }

    func cycleDictationTarget() {
        guard isDictationRecording else { return }
        selectDictationTarget(dictationTarget.next())
    }

    func cancelDictationCapture() {
        dictationCaptureToken &+= 1
        guard isDictationRecording || dictationState.isActive else { return }
        isDictationRecording = false
        systemMonitor.isSelfRecordingVoice = false
        hotkeyManager.resetDictationGestureState()
        voiceRecognizer.cancel(keepDuplexEngineRunning: false)
        setDictationState(.cancelled)
    }

    func endDictationCapture() {
        guard isDictationRecording else { return }
        dictationCaptureToken &+= 1
        isDictationRecording = false
        systemMonitor.isSelfRecordingVoice = false
        hotkeyManager.resetDictationGestureState()

        let target = dictationTarget
        let probedCtx = dictationContext

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let appleDraft = await self.voiceRecognizer.stopAndFinalize(
                tailGraceSec: VoiceRecognizer.pushToTalkTailGraceSec,
                fastAfterSilence: false,
                keepDuplexEngineRunning: false
            )
            let wavData = self.voiceRecognizer.lastRecordedWAV
            let wavDur = self.voiceRecognizer.lastRecordedDurationSec
            self.voiceRecognizer.clearRecordedWAV()

            let cleanedDraft = AppConfig.applySTTCorrections(
                appleDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                activePackId: self.config.packId
            )
            self.setDictationState(.refining(draft: cleanedDraft, target: target))

            var finalText = cleanedDraft
            var rawText = appleDraft
            var degraded = false
            var engine = "apple"

            if self.daemonConnected && self.config.sttBackend != STTBackendMode.apple.rawValue {
                let timeoutSec = self.resolveSTTRefinementTimeoutSec()
                let hotwords = AppConfig.effectiveSTTHotwords(self.config.sttHotwords, activePack: self.activePack)

                if let resp = await self.daemon.sendDictation(
                    wavData: wavDur >= 0.20 ? wavData : nil,
                    text: cleanedDraft,
                    activeApp: probedCtx?.activeAppName ?? "",
                    activeBundleID: probedCtx?.activeAppBundleID ?? "",
                    windowTitle: probedCtx?.windowTitle ?? "",
                    routeHint: target.rawValue,
                    backend: self.config.sttBackend,
                    hotwords: hotwords,
                    timeout: timeoutSec
                ) {
                    if resp.ok && resp.filtered {
                        self.setDictationState(.cancelled)
                        return
                    }
                    if resp.ok && !resp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finalText = AppConfig.applySTTCorrections(
                            resp.text.trimmingCharacters(in: .whitespacesAndNewlines),
                            activePackId: self.config.packId
                        )
                        rawText = resp.rawText
                        degraded = resp.degraded
                        engine = resp.engine
                        if !degraded {
                            self.lastSTTRefineSuccessAt = Date()
                            self.onVoiceDegraded?(false, nil)
                        }
                    } else {
                        let fallback = await self.refineTranscriptIfNeeded(
                            appleDraft: appleDraft,
                            wavData: wavData,
                            durationSec: wavDur,
                            sessionId: nil,
                            source: "dictation"
                        )
                        if fallback.filtered {
                            self.setDictationState(.cancelled)
                            return
                        }
                        finalText = fallback.text
                        rawText = fallback.rawText
                        degraded = fallback.degraded
                        engine = fallback.engine
                    }
                } else {
                    // Graceful fallback to standard local refinement endpoint
                    let fallback = await self.refineTranscriptIfNeeded(
                        appleDraft: appleDraft,
                        wavData: wavData,
                        durationSec: wavDur,
                        sessionId: nil,
                        source: "dictation"
                    )
                    if fallback.filtered {
                        self.setDictationState(.cancelled)
                        return
                    }
                    finalText = fallback.text
                    rawText = fallback.rawText
                    degraded = fallback.degraded
                    engine = fallback.engine
                }
            }

            guard !finalText.isEmpty else {
                self.setDictationState(.error("没听到有效语音内容哦~"))
                return
            }

            switch target {
            case .typeAtCursor:
                let outcome = self.dictationInjector.injectText(
                    finalText,
                    rawText: rawText,
                    degraded: degraded,
                    engine: engine,
                    preProbedContext: probedCtx
                )
                switch outcome {
                case .injected(let entry):
                    self.setDictationState(.injected(entry: entry))
                case .blocked(let reason):
                    self.setDictationState(.blocked(reason: reason))
                case .failed(let reason):
                    self.setDictationState(.error(reason))
                }

            case .askPet, .dispatch:
                let mode: VoiceHotkeyMode = (target == .dispatch) ? .dispatch : .auto
                self.dictationInjector.recordRoutedEntry(
                    text: finalText,
                    rawText: rawText,
                    target: target,
                    context: probedCtx,
                    degraded: degraded,
                    engine: engine
                )
                self.recordUserTranscript(text: finalText, degraded: degraded, engine: engine)
                self.setDictationState(.idle)
                self.userVoiceReplyGraceUntil = Date().addingTimeInterval(45)
                self.petController.setState(.thinking)
                let prefix = (mode == .dispatch) ? "🚀 已派发：" : "💬 "
                self.bubbleController.showBubble(BubblePayload(
                    text: "\(prefix)\(finalText)",
                    emotion: "neutral",
                    ttlMs: 3600,
                    kind: "voice_echo"
                ))
                let resp = await self.daemon.sendVoiceInput(text: finalText, mode: mode.rawValue, target: "app_sidebar")
                if let gen = resp?.gen, gen > self.activeVoiceTurnGen {
                    self.activeVoiceTurnGen = gen
                }
            }
        }
    }

    /// Atomically undoes the last cursor dictation injection within 5 seconds via ⌘Z.
    @discardableResult
    func undoLastDictation() -> Bool {
        let undone = dictationInjector.undoLastInjection()
        if undone {
            setDictationState(.idle)
            bubbleController.showToast("↩️ 已撤回上次语音上屏", duration: 2.0)
        }
        return undone
    }

    // MARK: - Continuous Hands-Free Chat Mode (Full-Duplex)

    func toggleChatMode(source: ChatEntrySource = .unknown) {
        if isChatModeActive {
            exitChatMode(reason: "好哒，已退出连续聊天模式～ 想聊随时按 ⌥⌃Space 或点 💬 叫我哦✨")
        } else {
            enterChatMode(source: source)
        }
    }

    private func enterChatMode(source: ChatEntrySource) {
        if !config.sttEnabled {
            bubbleController.showToast("🎙️ 语音识别（STT）已关闭，无法开启连续聊天模式", duration: 3.4, forceShow: true)
            return
        }
        if !config.companionEnabled {
            bubbleController.showToast("🤖 AI 伴侣引擎已关闭，无法开启连续聊天模式", duration: 3.4, forceShow: true)
            return
        }
        if isManuallyHidden {
            isManuallyHidden = false
            statusBarController.isPetHidden = false
            syncPanelVisibility()
        }
        stopLocalShowcase()
        if activeVoiceMode != nil {
            cancelVoiceCapture()
        }
        if isDictationRecording {
            cancelDictationCapture()
        }
        let gen = activeVoiceTurnGen
        _ = voiceEngine.stopStreamPlayback(reason: "enter_chat", abortedGen: gen)
        if gen > lastCompletedVoiceTurnGen {
            lastCompletedVoiceTurnGen = gen
        }
        audioManager.bargeIn()
        sendSingleChannelVoiceAbort(gen: gen > 0 ? gen : 0, playedMs: 0, reason: "enter_chat")

        chatModeSessionToken &+= 1
        chatConsecutiveIdleWindows = 0
        chatIdleSince = Date()
        smartEndpoint.resetSession()
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
        chatPendingSupplementParts.removeAll()
        chatActiveThinkingUtterance = ""
        chatSupplementRecoveryCount = 0
        chatSupplementSuppressUntil = .distantPast
        chatPauseReasons.removeAll()
        chatActiveRefineToken = 0
        chatRefiningInterruptedForSupplementToken = 0
        chatModeResumeTask?.cancel()
        chatModeTurnTimeoutTask?.cancel()
        chatTurnDetectTask?.cancel()
        chatTurnDetectInFlight = false

        // Initialize speaker lock session for this continuous chat session:
        // t=0s owner lock when owner voiceprint is enrolled (unless guest bypass is active).
        let newSpeakerSessionID = UUID().uuidString
        chatSpeakerSessionID = newSpeakerSessionID
        chatSpeakerLockState = Self.resolveInitialChatSpeakerLockState(
            speakerLockEnabled: config.speakerLockEnabled,
            speakerGuestBypass: config.speakerGuestBypass,
            ownerEnrolled: ownerVoiceprintStatus?.enrolled ?? false
        )
        chatSpeakerRejectedStreak = 0
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1LastProbeAt = .distantPast
        chatL1Blocked = false
        chatL1MismatchStreak = 0
        chatL1LastAllowedInTurn = false
        chatSpeakerRelockHintShownAt = .distantPast
        bubbleController.updateSpeakerRelockBanner(text: nil)
        bubbleController.updateSpeakerLockBadgeState(
            speakerLockEnabled: config.speakerLockEnabled,
            ownerEnrolled: ownerVoiceprintStatus?.enrolled ?? false,
            guestBypass: config.speakerGuestBypass,
            chatSpeakerLockState: chatSpeakerLockState
        )
        Task { _ = await self.daemon.resetSpeakerLock(sessionId: newSpeakerSessionID, reason: "chat_enter") }

        VoiceDiagnostics.log(
            "chat_enter",
            fields: "source=\(source.rawValue) lockState=\(chatSpeakerLockState) ownerEnrolled=\(ownerVoiceprintStatus?.enrolled ?? false)"
        )

        // Pin unified full-duplex audio graph + start STT keepalive loop (keeps 300s idle model warm)
        voiceEngine.setDuplexSessionPinned(true)
        startChatSTTKeepaliveLoop()
        maybeSendChatVoiceWarmup(force: true)

        setChatModePhase(.listening)
        syncVoiceEngineSpeakerLockFlag()
        startChatModeListening()
    }

    func syncChatSpeakerLockStateForConfigOrOwnerChange() {
        let ownerEnrolled = ownerVoiceprintStatus?.enrolled ?? false
        if isChatModeActive {
            let resolved = Self.resolveInitialChatSpeakerLockState(
                speakerLockEnabled: config.speakerLockEnabled,
                speakerGuestBypass: config.speakerGuestBypass,
                ownerEnrolled: ownerEnrolled
            )
            // Preserve temporary `guest_active` window unless speaker lock was disabled or guest bypass enabled
            if !(chatSpeakerLockState == "guest_active" && config.speakerLockEnabled && !config.speakerGuestBypass && ownerEnrolled) {
                chatSpeakerLockState = resolved
            }
            if config.speakerGuestBypass || !config.speakerLockEnabled {
                chatL1ProbeTask?.cancel()
                chatL1ProbeTask = nil
                chatL1Blocked = false
                chatL1MismatchStreak = 0
                bubbleController.updateSpeakerRelockBanner(text: nil)
            }
        }
        bubbleController.updateSpeakerLockBadgeState(
            speakerLockEnabled: config.speakerLockEnabled,
            ownerEnrolled: ownerEnrolled,
            guestBypass: config.speakerGuestBypass,
            chatSpeakerLockState: chatSpeakerLockState
        )
        syncVoiceEngineSpeakerLockFlag()
    }

    func resetChatSpeakerLock(reason: String, notifyUser: Bool = false, completion: ((Bool) -> Void)? = nil) {
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatSpeakerLockState = Self.resolveInitialChatSpeakerLockState(
            speakerLockEnabled: config.speakerLockEnabled,
            speakerGuestBypass: config.speakerGuestBypass,
            ownerEnrolled: ownerVoiceprintStatus?.enrolled ?? false
        )
        chatSpeakerRejectedStreak = 0
        chatL1Blocked = false
        chatL1MismatchStreak = 0
        chatL1LastProbeAt = .distantPast
        chatSpeakerRelockHintShownAt = .distantPast
        bubbleController.updateSpeakerRelockBanner(text: nil)
        bubbleController.updateSpeakerLockBadgeState(
            speakerLockEnabled: config.speakerLockEnabled,
            ownerEnrolled: ownerVoiceprintStatus?.enrolled ?? false,
            guestBypass: config.speakerGuestBypass,
            chatSpeakerLockState: chatSpeakerLockState
        )
        syncVoiceEngineSpeakerLockFlag()

        let targetSessionID: String? = chatSpeakerSessionID.isEmpty ? nil : chatSpeakerSessionID
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let ok = await self.daemon.resetSpeakerLock(sessionId: targetSessionID, reason: reason)
            if notifyUser {
                let msg: String
                if reason == "topology_change" {
                    msg = "🎧 音频设备已切换，已自动重置说话人声纹锁"
                } else {
                    msg = "🔓 已重置当前说话人声纹，下次开口将重新锁定"
                }
                if !self.bubbleController.isShowingVoiceChatStage {
                    self.bubbleController.showToast(msg, duration: 2.6)
                }
            }
            completion?(ok)
        }
    }

    // MARK: - Guided Owner Voiceprint Enrollment (macOS VPIO Pipeline)

    private static let ownerEnrollTargetSec: TimeInterval = 8.0
    private static let ownerEnrollAutoFinishSec: TimeInterval = 8.5
    private static let ownerEnrollEarlyFinishMinVoicedSec: TimeInterval = 3.5

    func refreshOwnerVoiceprintStatus() {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            if let status = await self.daemon.fetchOwnerVoiceprintStatus() {
                self.ownerVoiceprintStatus = status
                self.settingsController.updateOwnerVoiceprintStatus(status)
                self.syncChatSpeakerLockStateForConfigOrOwnerChange()
            } else if let existing = self.ownerVoiceprintStatus {
                self.settingsController.updateOwnerVoiceprintStatus(existing)
            } else {
                self.settingsController.updateOwnerVoiceprintStatus(.empty)
            }
        }
    }

    private func requestMicrophonePermissionForEnrollment() async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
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
    }

    func startOwnerVoiceEnrollment() {
        guard daemonConnected else {
            settingsController.notifyOwnerEnrollProgress([
                "state": "error",
                "error": "本地语音服务未连接，请等待 Daemon 就绪后再录入主人声纹。"
            ])
            return
        }

        // Cleanly halt any active voice chat, PTT, dictation, or TTS playback before capturing
        if isChatModeActive {
            exitChatMode(reason: nil)
        }
        if activeVoiceMode != nil {
            cancelVoiceCapture()
        }
        if isDictationRecording {
            cancelDictationCapture()
        }
        stopAllSpeech(clearBubbles: false)
        teardownOwnerEnrollCaptureOnly()

        ownerEnrollSessionToken &+= 1
        let token = ownerEnrollSessionToken

        Task { @MainActor [weak self] in
            guard let self = self, self.ownerEnrollSessionToken == token else { return }

            let micGranted = await self.requestMicrophonePermissionForEnrollment()
            guard self.ownerEnrollSessionToken == token else { return }
            guard micGranted else {
                self.settingsController.notifyOwnerEnrollProgress([
                    "state": "error",
                    "error": "请在「系统设置 → 隐私与安全性 → 麦克风」开启 AGY-Pet 权限后再录入声纹。"
                ])
                return
            }

            let recorder = OwnerVoiceEnrollRecorder()
            self.ownerEnrollRecorder = recorder
            self.isOwnerVoiceEnrolling = true
            self.systemMonitor.isSelfRecordingVoice = true

            // Use the exact same macOS VPIO single-graph pipeline as continuous voice chat
            let startResult = await self.voiceEngine.startInputCapture(
                keepAliveForDuplex: false,
                consumer: { buffer in
                    recorder.enqueueTapBuffer(buffer)
                }
            )

            guard self.ownerEnrollSessionToken == token else {
                self.voiceEngine.detachInputConsumer(stopEngineIfIdle: true)
                recorder.clear()
                return
            }

            if case let .failure(err) = startResult {
                self.teardownOwnerEnrollCaptureOnly()
                self.settingsController.notifyOwnerEnrollProgress([
                    "state": "error",
                    "error": "无法启动麦克风录音：\(err.localizedDescription)"
                ])
                return
            }

            self.ownerEnrollStartedAt = Date()
            VoiceDiagnostics.log("owner_enroll_start", fields: "topology=\(self.voiceEngine.topology.rawValue) aec=\(self.voiceEngine.isAECEnabled)")

            self.settingsController.notifyOwnerEnrollProgress([
                "state": "recording",
                "elapsedSec": 0.0,
                "targetSec": Self.ownerEnrollTargetSec,
                "level": 0.0,
                "voicedSec": 0.0,
                "canFinishEarly": false
            ])

            self.ownerEnrollTimer?.invalidate()
            self.ownerEnrollTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.tickOwnerVoiceEnrollment(token: token)
                }
            }
        }
    }

    private func tickOwnerVoiceEnrollment(token: UInt64) {
        guard isOwnerVoiceEnrolling, ownerEnrollSessionToken == token, let recorder = ownerEnrollRecorder else {
            ownerEnrollTimer?.invalidate()
            ownerEnrollTimer = nil
            return
        }
        let elapsed = max(0.0, Date().timeIntervalSince(ownerEnrollStartedAt))
        let metrics = recorder.latestMetrics
        let canFinishEarly = metrics.voicedSec >= Self.ownerEnrollEarlyFinishMinVoicedSec

        settingsController.notifyOwnerEnrollProgress([
            "state": "recording",
            "elapsedSec": min(elapsed, Self.ownerEnrollTargetSec),
            "targetSec": Self.ownerEnrollTargetSec,
            "level": max(0.0, min(1.0, metrics.level)),
            "voicedSec": metrics.voicedSec,
            "canFinishEarly": canFinishEarly
        ])

        if elapsed >= Self.ownerEnrollAutoFinishSec {
            finishOwnerVoiceEnrollment(token: token)
        }
    }

    func finishOwnerVoiceEnrollmentEarly() {
        guard isOwnerVoiceEnrolling else { return }
        finishOwnerVoiceEnrollment(token: ownerEnrollSessionToken)
    }

    private func finishOwnerVoiceEnrollment(token: UInt64) {
        guard isOwnerVoiceEnrolling, ownerEnrollSessionToken == token, let recorder = ownerEnrollRecorder else { return }
        ownerEnrollTimer?.invalidate()
        ownerEnrollTimer = nil
        ownerEnrollRecorder = nil
        voiceEngine.detachInputConsumer(stopEngineIfIdle: true)
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil || isDictationRecording || chatModePhase == .listening)

        let elapsed = max(0.0, Date().timeIntervalSince(ownerEnrollStartedAt))
        let preMetrics = recorder.latestMetrics
        settingsController.notifyOwnerEnrollProgress([
            "state": "uploading",
            "elapsedSec": min(elapsed, Self.ownerEnrollTargetSec),
            "targetSec": Self.ownerEnrollTargetSec,
            "level": 0.0,
            "voicedSec": preMetrics.voicedSec,
            "canFinishEarly": false
        ])

        ownerEnrollUploadTask?.cancel()
        ownerEnrollUploadTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            let finalized = await recorder.finalizeWAV()
            guard !Task.isCancelled, self.ownerEnrollSessionToken == token else { return }

            guard !finalized.wavData.isEmpty else {
                self.isOwnerVoiceEnrolling = false
                self.settingsController.notifyOwnerEnrollProgress([
                    "state": "error",
                    "error": "未录到有效音频，请确认麦克风未静音后重试。"
                ])
                return
            }

            let result = await self.daemon.enrollOwnerVoiceprint(
                wavData: finalized.wavData,
                sampleRate: OwnerVoiceEnrollRecorder.targetSampleRate,
                append: false,
                minSpeechSec: 3.0
            )
            guard !Task.isCancelled, self.ownerEnrollSessionToken == token else { return }
            self.isOwnerVoiceEnrolling = false

            if result.ok, let status = result.status {
                self.ownerVoiceprintStatus = status
                self.settingsController.updateOwnerVoiceprintStatus(status)
                self.syncChatSpeakerLockStateForConfigOrOwnerChange()
                VoiceDiagnostics.log(
                    "owner_enroll_done",
                    fields: String(format: "speechSec=%.2f sampleCount=%d rmsRef=%.4f", status.speechSec, status.sampleCount, status.rmsRef)
                )
                self.settingsController.notifyOwnerEnrollProgress([
                    "state": "done",
                    "elapsedSec": Self.ownerEnrollTargetSec,
                    "targetSec": Self.ownerEnrollTargetSec,
                    "level": 0.0,
                    "voicedSec": status.speechSec,
                    "canFinishEarly": false,
                    "message": String(format: "主人声纹录入完成（有效人声 %.1fs），连续聊天开局即锁。", status.speechSec)
                ])
            } else {
                let errText: String
                if result.code == "insufficient_speech" {
                    let detected = result.speechSec ?? finalized.voicedSec
                    errText = String(format: "有效人声时长不足（检测到 %.1fs，至少需要 3.0s），请靠近麦克风清晰朗读示例文本后重试。", detected)
                } else if result.code == "unavailable" {
                    errText = "本地声纹模型暂不可用，请先在「通用 → 离线语音运行时」确认语音环境已安装就绪。"
                } else if let raw = result.error, !raw.isEmpty {
                    errText = raw
                } else {
                    errText = "主人声纹录入失败，请检查本地语音服务状态后重试。"
                }
                VoiceDiagnostics.log("owner_enroll_error", fields: "code=\(result.code ?? "")")
                self.settingsController.notifyOwnerEnrollProgress([
                    "state": "error",
                    "error": errText
                ])
            }
        }
    }

    func cancelOwnerVoiceEnrollment() {
        let wasActive = isOwnerVoiceEnrolling || ownerEnrollRecorder != nil || ownerEnrollTimer != nil || ownerEnrollUploadTask != nil
        ownerEnrollSessionToken &+= 1
        teardownOwnerEnrollCaptureOnly()
        if wasActive {
            settingsController.notifyOwnerEnrollProgress([
                "state": "idle",
                "elapsedSec": 0.0,
                "targetSec": Self.ownerEnrollTargetSec,
                "level": 0.0,
                "voicedSec": 0.0,
                "canFinishEarly": false
            ])
        }
    }

    private func teardownOwnerEnrollCaptureOnly() {
        ownerEnrollTimer?.invalidate()
        ownerEnrollTimer = nil
        ownerEnrollUploadTask?.cancel()
        ownerEnrollUploadTask = nil
        if let rec = ownerEnrollRecorder {
            ownerEnrollRecorder = nil
            voiceEngine.detachInputConsumer(stopEngineIfIdle: true)
            rec.clear()
        } else if isOwnerVoiceEnrolling {
            voiceEngine.detachInputConsumer(stopEngineIfIdle: true)
        }
        isOwnerVoiceEnrolling = false
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil || isDictationRecording || chatModePhase == .listening)
    }

    func deleteOwnerVoiceprint() {
        cancelOwnerVoiceEnrollment()
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let ok = await self.daemon.deleteOwnerVoiceprint()
            if ok {
                let updated = OwnerVoiceprintStatus(
                    ok: true,
                    enrolled: false,
                    available: self.ownerVoiceprintStatus?.available ?? true,
                    voxlockAvailable: self.ownerVoiceprintStatus?.voxlockAvailable,
                    voxlockRefReady: false
                )
                self.ownerVoiceprintStatus = updated
                self.settingsController.updateOwnerVoiceprintStatus(updated)
                self.syncChatSpeakerLockStateForConfigOrOwnerChange()
                self.settingsController.notifyOwnerEnrollProgress([
                    "state": "idle",
                    "message": "已删除主人声纹，已恢复为首句动态锁定。"
                ])
            } else {
                self.settingsController.notifyOwnerEnrollProgress([
                    "state": "error",
                    "error": "删除主人声纹失败，请检查本地 Daemon 连接状态。"
                ])
            }
        }
    }

    private func triggerChatL1SpeakerProbeIfNeeded() {
        // Only run mid-utterance L1 speaker blocking AFTER a speaker is firmly locked and we have
        // collected enough voiced speech (>= 650ms) for a reliable CAM++ embedding.
        // Never block short onset clips (100-350ms) or unlocked/provisional sessions.
        guard chatModePhase == .listening,
              activeVoiceMode == nil,
              !isDictationRecording,
              daemonConnected,
              Self.shouldRunSpeakerLockInBargeIn(
                  speakerLockEnabled: config.speakerLockEnabled,
                  speakerGuestBypass: config.speakerGuestBypass,
                  chatSpeakerLockState: chatSpeakerLockState
              ),
              chatVADSpeechDurationMs >= 650,
              !chatSpeakerSessionID.isEmpty,
              !voiceEngine.isWithinTTSPostGraceWindow else {
            return
        }
        guard chatL1ProbeTask == nil else { return }
        let now = Date()
        guard now.timeIntervalSince(chatL1LastProbeAt) >= 0.35 else { return }

        guard let pcm = voiceRecognizer.snapshotRecentPCM16(maxSeconds: 1.4), pcm.count >= 16000 else {
            return
        }

        chatL1LastProbeAt = now
        let token = chatModeSessionToken
        let sid = chatSpeakerSessionID
        let mode = config.speakerLockMode
        let neuralVad = config.neuralVadEnabled

        chatL1ProbeTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { self.chatL1ProbeTask = nil }

            guard let resp = await self.daemon.probeSpeaker(
                pcm16Data: pcm,
                sampleRate: 16000,
                sessionId: sid,
                mode: mode,
                allowEnroll: false,
                neuralVad: neuralVad,
                speakerLock: true,
                timeout: 0.45
            ) else {
                return
            }

            guard !Task.isCancelled,
                  self.chatModeSessionToken == token,
                  self.chatModePhase == .listening else {
                return
            }
            guard resp.ok && resp.available else { return }

            self.chatSpeakerLockState = resp.lockState
            self.syncVoiceEngineSpeakerLockFlag()
            self.bubbleController.updateSpeakerLockBadgeState(
                speakerLockEnabled: self.config.speakerLockEnabled,
                ownerEnrolled: self.ownerVoiceprintStatus?.enrolled ?? false,
                guestBypass: self.config.speakerGuestBypass,
                chatSpeakerLockState: resp.lockState
            )
            // Only engage L1 block after consecutive explicit `speaker_mismatch` probes (verified bystander);
            // NEVER block partial transcription on transient `non_speech` or `insufficient_speech` probes.
            let isMismatch = resp.filtered && resp.filterReason == "speaker_mismatch"
            let isAllowed = resp.allowed
            let update = Self.resolveChatL1MismatchUpdate(
                currentStreak: self.chatL1MismatchStreak,
                isMismatch: isMismatch,
                isAllowed: isAllowed
            )
            self.chatL1MismatchStreak = update.nextStreak

            if isMismatch {
                if update.shouldBlock {
                    self.chatL1Blocked = true
                    self.chatL1LastAllowedInTurn = false
                    VoiceDiagnostics.log(
                        "l1_speaker_block",
                        fields: String(
                            format: "reason=%@ score=%.3f lockState=%@ speechMs=%d streak=%d",
                            resp.filterReason ?? "",
                            resp.speakerScore ?? -1.0,
                            resp.lockState,
                            self.chatVADSpeechDurationMs,
                            update.nextStreak
                        )
                    )
                } else {
                    VoiceDiagnostics.log(
                        "l1_speaker_mismatch_pending",
                        fields: String(
                            format: "reason=%@ score=%.3f lockState=%@ speechMs=%d streak=%d/%d",
                            resp.filterReason ?? "",
                            resp.speakerScore ?? -1.0,
                            resp.lockState,
                            self.chatVADSpeechDurationMs,
                            update.nextStreak,
                            Self.chatL1RequiredConsecutiveMismatches
                        )
                    )
                }
            } else if isAllowed {
                let wasBlocked = self.chatL1Blocked
                self.chatL1Blocked = false
                self.chatL1LastAllowedInTurn = true
                let now = Date()
                self.chatIdleSince = now
                self.chatConsecutiveIdleWindows = 0
                self.voiceEngine.noteUserSpeechActivity()
                if wasBlocked {
                    self.chatLastSpeechAudioAt = now
                    self.smartEndpoint.noteSpeechAudioActivity(at: now)
                }
            }
        }
    }

    private func startChatSTTKeepaliveLoop() {
        chatSTTKeepaliveTask?.cancel()
        let token = chatModeSessionToken
        chatSTTKeepaliveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000_000) // every 120s
                guard !Task.isCancelled, let self = self,
                      self.isChatModeActive, self.chatModeSessionToken == token else { return }
                if self.daemonConnected && self.config.sttBackend != STTBackendMode.apple.rawValue {
                    await self.daemon.sendSTTKeepalive()
                }
            }
        }
    }

    func exitChatMode(reason: String?) {
        VoiceDiagnostics.log("chat_exit", fields: "reason=\(reason ?? "silent")")
        chatModeSessionToken &+= 1
        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatModeResumeTask?.cancel()
        chatModeResumeTask = nil
        chatModeTurnTimeoutTask?.cancel()
        chatModeTurnTimeoutTask = nil
        chatPostPlaybackWatchdogTask?.cancel()
        chatPostPlaybackWatchdogTask = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1Blocked = false
        chatL1MismatchStreak = 0
        chatL1LastAllowedInTurn = false
        chatL1LastProbeAt = .distantPast
        chatPendingSupplementParts.removeAll()
        chatActiveThinkingUtterance = ""
        chatSupplementRecoveryCount = 0
        chatSupplementSuppressUntil = .distantPast
        chatPauseReasons.removeAll()
        chatActiveRefineToken = 0
        chatRefiningInterruptedForSupplementToken = 0
        let oldSpeakerSessionID = chatSpeakerSessionID
        chatSpeakerSessionID = ""
        chatSpeakerLockState = "unlocked"
        chatSpeakerRejectedStreak = 0
        chatSpeakerRelockHintShownAt = .distantPast
        bubbleController.updateSpeakerRelockBanner(text: nil)
        if !oldSpeakerSessionID.isEmpty {
            Task { _ = await self.daemon.resetSpeakerLock(sessionId: oldSpeakerSessionID, reason: "chat_exit") }
        }
        chatSTTKeepaliveTask?.cancel()
        chatSTTKeepaliveTask = nil
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
        chatConsecutiveIdleWindows = 0
        resetTurnVADAndEndpointState()
        chatPausedForExternalAudio = false

        // Stop any active or queued TTS playback cleanly so trailing sentences cannot re-pop
        // a speech bubble right after the user explicitly exits continuous chat mode.
        let exitGen = activeVoiceTurnGen
        let exitPlayedMs = voiceEngine.stopStreamPlayback(reason: "exit_chat", abortedGen: exitGen)
        if exitGen > lastCompletedVoiceTurnGen {
            lastCompletedVoiceTurnGen = exitGen
        }
        activeStreamingSpeechText = ""
        audioManager.bargeIn()
        sendSingleChannelVoiceAbort(gen: 0, playedMs: exitPlayedMs, reason: "exit_chat")

        voiceEngine.setDuplexSessionPinned(false)
        voiceEngine.isSpeakerLockValidationActive = false
        lastChatBargeInContext = nil
        if voiceRecognizer.isListening && activeVoiceMode == nil && !isDictationRecording {
            voiceRecognizer.cancel(keepDuplexEngineRunning: false)
        }
        bubbleController.endVoiceChatStage()
        bubbleController.endListening()
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil || isDictationRecording)
        setChatModePhase(.off)
        petController.setState(lastDaemonState)

        if let reason = reason, !reason.isEmpty {
            bubbleController.showBubble(BubblePayload(
                text: reason,
                emotion: "happy",
                ttlMs: 3600,
                kind: "status"
            ))
        }

        if daemonConnected && config.sttBackend != STTBackendMode.apple.rawValue {
            Task { [weak self] in
                await self?.daemon.unloadVoiceModels(target: "stt")
            }
        }
    }

    func pauseChatModeForInterruption(reason: ChatPauseReason = .other) {
        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatModeResumeTask?.cancel()
        chatModeResumeTask = nil
        chatModeTurnTimeoutTask?.cancel()
        chatModeTurnTimeoutTask = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        chatPendingSupplementParts.removeAll()
        chatActiveThinkingUtterance = ""
        chatSupplementRecoveryCount = 0
        chatSupplementSuppressUntil = .distantPast
        if voiceRecognizer.isListening && activeVoiceMode == nil && !isDictationRecording {
            voiceRecognizer.cancel(keepDuplexEngineRunning: false)
            bubbleController.endListening()
        }
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil || isDictationRecording)
        if isChatModeActive {
            chatPauseReasons.insert(reason)
            setChatModePhase(.paused)
        }
    }

    func setChatModePhase(_ phase: ChatModePhase) {
        chatModePhase = phase
        if phase != .paused {
            chatPauseReasons.removeAll()
        }
        statusBarController.isChatModeActive = (phase != .off)
        petController.setChatModeState(phase)
        voiceEngine.setTurnProcessing(phase == .thinking)
    }

    func startChatModeListening(
        seedPCM16: Data? = nil,
        afterBargeIn: Bool = false,
        isSupplement: Bool = false,
        preserveIdleClock: Bool = false
    ) {
        guard isChatModeActive, activeVoiceMode == nil, !isDictationRecording, !isShowcaseActive else { return }
        let token = chatModeSessionToken

        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatModeResumeTask?.cancel()
        chatModeResumeTask = nil
        chatPostPlaybackWatchdogTask?.cancel()
        chatPostPlaybackWatchdogTask = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1Blocked = false
        chatL1MismatchStreak = 0
        chatL1LastAllowedInTurn = isSupplement
        chatL1LastProbeAt = .distantPast
        chatUtteranceFollowedBargeIn = afterBargeIn
        if !isSupplement {
            chatPendingSupplementParts.removeAll()
            chatActiveThinkingUtterance = ""
        }
        resetTurnVADAndEndpointState()
        chatListeningStartedAt = Date()

        setChatModePhase(.listening)
        syncVoiceEngineSpeakerLockFlag()
        systemMonitor.isSelfRecordingVoice = true
        petController.setState(.thinking)
        if let bargeIn = lastChatBargeInContext {
            lastChatBargeInContext = nil
            bubbleController.showVoiceChatStage(.interrupted(
                spokenPrefix: bargeIn.spoken,
                unspokenSuffix: bargeIn.unspoken,
                percent: bargeIn.percent,
                newTranscript: ""
            ))
        } else {
            let initialPreview = isSupplement ? supplementListeningPreview(currentPartial: "") : ""
            bubbleController.showVoiceChatStage(.listening(transcript: initialPreview))
        }
        maybeSendChatVoiceWarmup(force: false)

        Task { @MainActor [weak self] in
            guard let self = self, self.chatModeSessionToken == token, self.chatModePhase == .listening else { return }
            let started = await self.voiceRecognizer.startListening(
                keepDuplexEngineRunning: true,
                seedPCM16: seedPCM16,
                preserveIdleClock: preserveIdleClock
            )
            guard self.chatModeSessionToken == token, self.chatModePhase == .listening else {
                if started && self.activeVoiceMode == nil && !self.isDictationRecording {
                    self.voiceRecognizer.cancel(keepDuplexEngineRunning: self.isChatModeActive)
                }
                return
            }
            if !started {
                self.exitChatMode(reason: nil)
                return
            }
            self.chatListeningStartedAt = Date()
            VoiceDiagnostics.log(
                "listen_start",
                fields: "mode=chat sttBackend=\(self.config.sttBackend) seedBytes=\(seedPCM16?.count ?? 0) afterBargeIn=\(afterBargeIn) isSupplement=\(isSupplement)"
            )
            self.startChatSilenceTimer()
        }
    }

    private func resetTurnVADAndEndpointState() {
        let now = Date()
        chatLastTranscriptText = ""
        chatLastTranscriptCoreText = ""
        chatLastTranscriptChangeAt = .distantPast
        chatLastSpeechAudioAt = .distantPast
        chatExtendBaselineAt = nil
        chatShowingHoldHint = false
        chatTurnDetectLastText = ""
        chatTurnDetectLastCoreText = ""
        chatVADHasDetectedSpeech = false
        chatVADSpeechDurationMs = 0
        chatVADTrailingSilenceMs = 0
        chatVADIsSpeech = false
        chatVADLastNormalizedRMS = 0.0
        chatVADLastNoiseFloorRMS = 0.0
        chatLoggedFirstSpeechOnset = false
        chatLastVADLogAt = .distantPast
        smartEndpoint.beginUtterance(at: now)
    }

    private func handleVADTelemetry(_ telemetry: VADFrameTelemetry) {
        guard !isDictationRecording else { return }
        guard chatModePhase == .listening || isClickVoiceCapture else { return }

        let now = Date()
        chatVADHasDetectedSpeech = telemetry.hasDetectedSpeech
        chatVADSpeechDurationMs = telemetry.speechDurationMs
        chatVADTrailingSilenceMs = telemetry.trailingSilenceMs
        chatVADIsSpeech = telemetry.isSpeech
        chatVADLastNormalizedRMS = telemetry.normalizedRMS
        chatVADLastNoiseFloorRMS = telemetry.noiseFloorRMS
        ambientNoiseFloorRMS = telemetry.noiseFloorRMS

        if telemetry.isSpeech && chatModePhase == .listening && activeVoiceMode == nil {
            if daemonConnected && (config.neuralVadEnabled || config.speakerLockEnabled) {
                triggerChatL1SpeakerProbeIfNeeded()
            }
        }

        let effectiveSpeech = telemetry.isSpeech && !(chatModePhase == .listening && activeVoiceMode == nil && chatL1Blocked)
        smartEndpoint.ingestVAD(isSpeech: effectiveSpeech, at: now)

        if effectiveSpeech {
            chatLastSpeechAudioAt = now
            chatExtendBaselineAt = nil
            // When speaker lock is enforced, do NOT let unverified ambient noise / pre-L1 bystander frames
            // (or unverified Apple partials) keep resetting MicGuard's 45s/90s auto-hibernate timers;
            // wait for verified L1 allow before resetting the idle clock.
            let lockEnforced = (chatModePhase == .listening && activeVoiceMode == nil) && Self.shouldRunSpeakerLockInBargeIn(
                speakerLockEnabled: config.speakerLockEnabled,
                speakerGuestBypass: config.speakerGuestBypass,
                chatSpeakerLockState: chatSpeakerLockState
            )
            if !lockEnforced || chatL1LastAllowedInTurn {
                voiceEngine.noteUserSpeechActivity()
            }
            // User resumed talking while in amber waitMore -> smoothly return to active green listening
            if chatShowingHoldHint {
                chatShowingHoldHint = false
                if chatModePhase == .listening, case .waitMore = bubbleController.activeVoiceChatStage {
                    bubbleController.showVoiceChatStage(.listening(transcript: supplementListeningPreview(currentPartial: chatLastTranscriptText)))
                }
            }
        }

        if telemetry.hasDetectedSpeech && !chatLoggedFirstSpeechOnset {
            chatLoggedFirstSpeechOnset = true
            VoiceDiagnostics.log(
                "speech_onset",
                fields: String(
                    format: "rms=%.3f floor=%.3f prob=%.2f speechMs=%d",
                    telemetry.normalizedRMS,
                    telemetry.noiseFloorRMS,
                    telemetry.speechProbability,
                    telemetry.speechDurationMs
                )
            )
        }

        if now.timeIntervalSince(chatLastVADLogAt) >= 1.0 {
            chatLastVADLogAt = now
            VoiceDiagnostics.log(
                "vad_state",
                fields: String(
                    format: "rms=%.3f floor=%.3f isSpeech=%d hasSpeech=%d speechMs=%d trailingMs=%d textLen=%d",
                    telemetry.normalizedRMS,
                    telemetry.noiseFloorRMS,
                    telemetry.isSpeech ? 1 : 0,
                    telemetry.hasDetectedSpeech ? 1 : 0,
                    telemetry.speechDurationMs,
                    effectiveTrailingSilenceMs(now: now),
                    chatLastTranscriptCoreText.count
                )
            )
        }
    }

    /// Authoritative trailing silence in ms derived from `FrameVADTrimmer` telemetry,
    /// respecting explicit manual wait extension (`extendCurrentChatWait`).
    private func effectiveTrailingSilenceMs(now: Date) -> Int {
        let baseMs: Int
        if chatVADHasDetectedSpeech {
            baseMs = max(0, chatVADTrailingSilenceMs)
        } else if chatLastSpeechAudioAt != .distantPast {
            baseMs = Int((max(0.0, now.timeIntervalSince(chatLastSpeechAudioAt)) * 1000.0).rounded())
        } else {
            baseMs = 0
        }
        if let extendAt = chatExtendBaselineAt {
            let sinceExtendMs = Int((max(0.0, now.timeIntervalSince(extendAt)) * 1000.0).rounded())
            return min(baseMs, sinceExtendMs)
        }
        return baseMs
    }

    private func startChatSilenceTimer() {
        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = Timer.scheduledTimer(withTimeInterval: STTSilenceTuning.pollIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickChatModeSilence()
            }
        }
    }

    // MARK: - Adaptive Semantic + Prosodic End-of-Turn Endpointing

    /// Evaluates 4-tier semantic completeness + real frame-level VAD + adaptive speaking cadence
    /// + intra-utterance pause inertia, paired with safe async `/api/voice/turn-detect`.
    /// Also auto-commits via VAD (`vad_no_partial`) when speech was detected but Apple SFSpeech
    /// emitted no partial transcript, preventing 45s stalls.
    private func evaluateSmartEndpointReason(now: Date) -> EndpointCommitReason? {
        // Honor explicit manual wait extension ("Space 继续说") across both VAD-only and partial-text paths
        if let extendAt = chatExtendBaselineAt, now.timeIntervalSince(extendAt) < 3.0 {
            return nil
        }

        let userScale = min(2.20, max(0.65, config.sttSilenceTimeoutSec / 2.8))
        let trailingMs = effectiveTrailingSilenceMs(now: now)
        let trailingSec = Double(trailingMs) / 1000.0

        // Path A: SFSpeech has not emitted partial text yet, but FrameVADTrimmer captured real speech (>= 200ms).
        // Respect both user silence slider and observed slow-speaker cadence/intra-pauses so slow talkers
        // are not clipped while offline STT catches up.
        if chatLastTranscriptCoreText.isEmpty {
            if chatModePhase == .listening && activeVoiceMode == nil && chatL1Blocked {
                return nil
            }
            guard chatVADHasDetectedSpeech, chatVADSpeechDurationMs >= 200, !chatVADIsSpeech else {
                return nil
            }
            let intraCushion = (smartEndpoint.maxObservedIntraPauseSec >= 0.45)
                ? min(1.0, smartEndpoint.maxObservedIntraPauseSec * 0.60)
                : 0.0
            let vadOnlyThresholdSec = min(3.4, max(1.5, 1.75 * userScale * smartEndpoint.sessionCadenceScale + intraCushion))
            return trailingSec >= vadOnlyThresholdSec ? .vadNoPartial : nil
        }

        // Path B: We have partial transcript text. Delegate to SmartEndpointEngine with authoritative
        // FrameVADTrimmer trailing silence & speech duration.
        let overrideAudioQuiet: TimeInterval? = (chatVADHasDetectedSpeech || chatLastSpeechAudioAt != .distantPast)
            ? trailingSec
            : nil
        let vadSpeechSec: TimeInterval? = (chatVADSpeechDurationMs > 0)
            ? (Double(chatVADSpeechDurationMs) / 1000.0)
            : nil

        let decision = smartEndpoint.evaluate(
            now: now,
            userSilenceTimeoutSec: config.sttSilenceTimeoutSec,
            overrideAudioQuietSec: overrideAudioQuiet,
            vadSpeechDurationSec: vadSpeechSec
        )

        if decision.shouldShowWaitMore && !chatShowingHoldHint {
            chatShowingHoldHint = true
            smartEndpoint.didShowWaitMoreInCurrentPause = true
            if isChatModeActive {
                bubbleController.showVoiceChatStage(.waitMore(transcript: chatLastTranscriptText))
            } else if !decision.waitMoreHint.isEmpty {
                bubbleController.updateListeningTranscript("\(chatLastTranscriptText)  💭\(decision.waitMoreHint)")
            }
        }

        if decision.shouldQueryTurnDetect {
            let silenceMsForBackend = Int((decision.sinceSpeechAudioSec * 1000.0).rounded())
            triggerSemanticTurnDetectIfNeeded(silenceMs: silenceMsForBackend)
        }

        guard decision.shouldCommit else { return nil }
        if decision.commitBySemantic {
            return .semantic
        }
        return decision.completeness == .completeCrisp ? .fast : .normal
    }

    private func triggerSemanticTurnDetectIfNeeded(silenceMs: Int) {
        guard daemonConnected, !chatTurnDetectInFlight, !chatVADIsSpeech, !smartEndpoint.isSpeechActive else { return }
        let currentText = chatLastTranscriptText
        let currentCore = chatLastTranscriptCoreText
        guard !currentCore.isEmpty, currentCore != chatTurnDetectLastCoreText else { return }

        chatTurnDetectInFlight = true
        chatTurnDetectLastText = currentText
        chatTurnDetectLastCoreText = currentCore
        let token = chatModeSessionToken
        let isClick = isClickVoiceCapture
        let clickMode = activeVoiceMode
        let pcmSnapshot = voiceRecognizer.snapshotRecentPCM16(maxSeconds: 3.5)
        let clampedSilenceMs = max(0, silenceMs)

        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { self.chatTurnDetectInFlight = false }

            guard let resp = await self.daemon.detectTurnEnd(
                pcm16Data: pcmSnapshot,
                sampleRate: 16000,
                partialText: currentText,
                silenceMs: clampedSilenceMs,
                timeout: 0.85
            ) else {
                VoiceDiagnostics.log("turn_detect", fields: "result=nil silenceMs=\(clampedSilenceMs) textLen=\(currentCore.count)")
                return
            }

            VoiceDiagnostics.log(
                "turn_detect",
                fields: String(
                    format: "complete=%d prob=%.2f waitMs=%d silenceMs=%d engine=%@ textLen=%d",
                    resp.complete ? 1 : 0,
                    resp.probability,
                    resp.recommendedWaitMs,
                    clampedSilenceMs,
                    resp.engine,
                    currentCore.count
                )
            )

            // Ensure semantic core text hasn't changed, user didn't resume talking, and no manual hold is active
            guard !Task.isCancelled,
                  self.chatLastTranscriptCoreText == currentCore,
                  !self.chatVADIsSpeech,
                  !self.smartEndpoint.isSpeechActive else { return }
            if let extendAt = self.chatExtendBaselineAt, Date().timeIntervalSince(extendAt) < 3.0 {
                return
            }

            let liveTrailingSec = Double(self.effectiveTrailingSilenceMs(now: Date())) / 1000.0
            let readyNow = self.smartEndpoint.applyTurnDetectResult(
                forTranscript: currentText,
                complete: resp.complete,
                probability: resp.probability,
                recommendedWaitMs: resp.recommendedWaitMs,
                overrideAudioQuietSec: liveTrailingSec,
                at: Date()
            )
            if readyNow {
                if isClick, let mode = clickMode, self.isClickVoiceCapture {
                    self.endVoiceCapture(mode: mode, fastAfterSilence: true, reason: .semantic)
                } else if self.chatModePhase == .listening && self.chatModeSessionToken == token {
                    self.commitCurrentChatUtterance(reason: .semantic)
                }
            }
        }
    }

    private func tickChatModeSilence() {
        guard chatModePhase == .listening else {
            chatModeSilenceTimer?.invalidate()
            chatModeSilenceTimer = nil
            return
        }
        let now = Date()
        if chatL1Blocked && activeVoiceMode == nil && chatLastTranscriptCoreText.isEmpty && !chatVADIsSpeech {
            let vadTrailingSec = Double(effectiveTrailingSilenceMs(now: now)) / 1000.0
            let fallbackQuietSec: TimeInterval = (!chatVADHasDetectedSpeech && chatL1LastProbeAt != .distantPast)
                ? max(0.0, now.timeIntervalSince(chatL1LastProbeAt))
                : 0.0
            if max(vadTrailingSec, fallbackQuietSec) >= 1.2 {
                recycleBlockedChatListeningSilently()
                return
            }
        }
        if let reason = evaluateSmartEndpointReason(now: now) {
            commitCurrentChatUtterance(reason: reason)
        } else if chatLastTranscriptCoreText.isEmpty && now.timeIntervalSince(chatListeningStartedAt) >= STTSilenceTuning.idleWindowSec {
            handleChatIdleWindowExpired()
        }
    }

    /// Silently recycles listening after L1 neural VAD / speaker-lock blocked non-speech or
    /// bystander audio and the channel has gone quiet again. Avoids flashing `.thinking` or
    /// uploading blocked audio to L2, clears stale audio in `FrameVADTrimmer`, and keeps
    /// `lowPowerWatch` eligible.
    private func recycleBlockedChatListeningSilently() {
        guard isChatModeActive,
              chatModePhase == .listening,
              activeVoiceMode == nil,
              !isDictationRecording,
              !isShowcaseActive else {
            return
        }
        let token = chatModeSessionToken
        let speechMs = chatVADSpeechDurationMs
        let trailingMs = effectiveTrailingSilenceMs(now: Date())
        VoiceDiagnostics.log(
            "l1_blocked_recycle",
            fields: "speechMs=\(speechMs) trailingMs=\(trailingMs)"
        )

        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        chatModeResumeTask?.cancel()
        chatModeResumeTask = nil
        chatPostPlaybackWatchdogTask?.cancel()
        chatPostPlaybackWatchdogTask = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1Blocked = false
        chatL1MismatchStreak = 0
        chatL1LastAllowedInTurn = false
        chatL1LastProbeAt = .distantPast

        voiceRecognizer.cancel(keepDuplexEngineRunning: true)
        resetTurnVADAndEndpointState()

        if case .listening(let existing) = bubbleController.activeVoiceChatStage, existing.isEmpty {
            // Already displaying clean `.listening(transcript: "")` — no redraw needed
        } else {
            bubbleController.showVoiceChatStage(.listening(transcript: ""))
        }

        Task { @MainActor [weak self] in
            guard let self = self,
                  self.chatModeSessionToken == token,
                  self.chatModePhase == .listening,
                  self.activeVoiceMode == nil,
                  !self.isDictationRecording,
                  !self.isShowcaseActive else {
                return
            }
            // preserveIdleClock: true ensures blocked ambient noise / bystanders never reset 45s/90s auto-exit!
            let started = await self.voiceRecognizer.startListening(
                keepDuplexEngineRunning: true,
                preserveIdleClock: true
            )
            guard self.chatModeSessionToken == token,
                  self.chatModePhase == .listening,
                  self.activeVoiceMode == nil,
                  !self.isDictationRecording else {
                if started && self.activeVoiceMode == nil && !self.isDictationRecording {
                    self.voiceRecognizer.cancel(keepDuplexEngineRunning: self.isChatModeActive)
                }
                return
            }
            if !started {
                self.exitChatMode(reason: nil)
                return
            }
            self.startChatSilenceTimer()
        }
    }

    private func handleChatIdleWindowExpired() {
        guard chatModePhase == .listening else { return }
        let elapsed = Date().timeIntervalSince(chatListeningStartedAt)
        VoiceDiagnostics.log(
            "commit",
            fields: String(
                format: "reason=idle mode=chat elapsedSec=%.1f speechMs=%d trailingMs=%d retries=%d",
                elapsed,
                chatVADSpeechDurationMs,
                effectiveTrailingSilenceMs(now: Date()),
                chatConsecutiveIdleWindows + 1
            )
        )
        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        // Always clear pending thinking-supplement fragments on idle window expiration so stale
        // prior questions can never leak into a later unrelated turn.
        chatPendingSupplementParts.removeAll()
        chatActiveThinkingUtterance = ""
        chatSupplementRecoveryCount = 0
        chatSupplementSuppressUntil = .distantPast
        systemMonitor.isSelfRecordingVoice = false
        voiceRecognizer.cancel(keepDuplexEngineRunning: true)
        bubbleController.endListening()

        chatConsecutiveIdleWindows += 1
        let idleElapsed = Date().timeIntervalSince(chatIdleSince)
        if idleElapsed >= STTSilenceTuning.idleAutoExitTotalSec || chatConsecutiveIdleWindows >= STTSilenceTuning.idleMaxRetries {
            exitChatMode(reason: "好久没听到声音啦，我先退出连续聊天模式省电咯～ 想聊随时按 ⌥⌃Space 叫我✨")
            return
        }
        chatPauseReasons.insert(.idleRetry)
        setChatModePhase(.paused)
        scheduleChatModeResumeListening(delay: 0.30)
    }

    private func commitCurrentChatUtterance(reason: EndpointCommitReason = .normal) {
        guard chatModePhase == .listening else { return }
        let token = chatModeSessionToken
        let speechMs = chatVADSpeechDurationMs
        let trailingMs = effectiveTrailingSilenceMs(now: Date())
        let textLen = chatLastTranscriptCoreText.count
        let followedBargeIn = chatUtteranceFollowedBargeIn
        chatUtteranceFollowedBargeIn = false

        VoiceDiagnostics.log(
            "commit",
            fields: "reason=\(reason.rawValue) mode=chat speechMs=\(speechMs) trailingMs=\(trailingMs) textLen=\(textLen) afterBargeIn=\(followedBargeIn)"
        )

        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1Blocked = false
        chatL1MismatchStreak = 0
        chatL1LastAllowedInTurn = false
        systemMonitor.isSelfRecordingVoice = false
        chatActiveRefineToken &+= 1
        let refineToken = chatActiveRefineToken
        setChatModePhase(.thinking)
        bubbleController.showVoiceChatStage(.thinking(hint: "正在收口定稿与精转校对…"))

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer {
                if self.chatActiveRefineToken == refineToken {
                    self.chatActiveRefineToken = 0
                }
            }
            let useLocalRefinement = (self.config.sttBackend != STTBackendMode.apple.rawValue) && self.daemonConnected
            let refineStart = ProcessInfo.processInfo.systemUptime
            let appleDraft = await self.voiceRecognizer.stopAndFinalize(
                fastAfterSilence: true,
                keepDuplexEngineRunning: true,
                skipAppleWaitWhenEmpty: useLocalRefinement
            )
            let wavData = self.voiceRecognizer.lastRecordedWAV
            let wavDur = self.voiceRecognizer.lastRecordedDurationSec
            self.voiceRecognizer.clearRecordedWAV()
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            // Always keep speaker-lock active on L2 chat STT (including post-barge-in turns)
            // so bystander / other-computer audio can never bypass voiceprint protection or
            // prevent the primary speaker's voiceprint from enrolling & upgrading to `locked`.
            let outcome = await self.refineTranscriptIfNeeded(
                appleDraft: appleDraft,
                wavData: wavData,
                durationSec: wavDur,
                sessionId: self.chatSpeakerSessionID.isEmpty ? nil : self.chatSpeakerSessionID,
                source: "chat"
            )
            let refineMs = Int(((ProcessInfo.processInfo.systemUptime - refineStart) * 1000.0).rounded())
            let scoreStr = outcome.speakerScore.map { String(format: "%.3f", $0) } ?? "nil"
            let tseLatStr = outcome.tseLatencyMs.map(String.init) ?? "0"
            VoiceDiagnostics.log(
                "refine_result",
                fields: "mode=chat engine=\(outcome.engine) refineMs=\(refineMs) degraded=\(outcome.degraded) filtered=\(outcome.filtered) filterReason=\(outcome.filterReason ?? "") score=\(scoreStr) lockState=\(outcome.lockState ?? "") overlapSliced=\(outcome.overlapSliced) tseApplied=\(outcome.tseApplied) tseBackend=\(outcome.tseBackend ?? "") tseLatencyMs=\(tseLatStr) guestWakeMatched=\(outcome.guestWakeMatched ?? "") multiSpeaker=\(outcome.multiSpeakerDetected) wavSec=\(String(format: "%.2f", wavDur)) draftLen=\(appleDraft.count) finalLen=\(outcome.text.count)"
            )
            self.syncVoiceEngineSpeakerLockFlag()
            let transcript = outcome.text
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            // If user already interrupted this refinement mid-flight to add supplemental speech,
            // do NOT dispatch now — silently backfill the refined first half into `chatPendingSupplementParts`!
            if self.chatRefiningInterruptedForSupplementToken == refineToken {
                self.chatRefiningInterruptedForSupplementToken = 0
                let cleanedBackfill = Self.stripPunctuationAndWhitespace(transcript)
                if !outcome.filtered && !cleanedBackfill.isEmpty && self.chatPendingSupplementParts.count < Self.maxChatSupplementSegments {
                    self.chatPendingSupplementParts.append(transcript)
                    VoiceDiagnostics.log("thinking_supplement_backfill", fields: "len=\(transcript.count) parts=\(self.chatPendingSupplementParts.count)")
                    if self.chatModePhase == .listening {
                        self.bubbleController.updateListeningTranscript(
                            self.supplementListeningPreview(currentPartial: self.chatLastTranscriptText)
                        )
                    }
                }
                return
            }

            if outcome.filtered {
                let streak = outcome.rejectedStreak ?? self.chatSpeakerRejectedStreak
                if outcome.filterReason == "speaker_mismatch" && (streak >= 2 || appleDraft.count >= 3) {
                    let now = Date()
                    if now.timeIntervalSince(self.chatSpeakerRelockHintShownAt) >= 8.0 {
                        self.chatSpeakerRelockHintShownAt = now
                        self.bubbleController.updateSpeakerRelockBanner(
                            text: "声纹未匹配已忽略 · 若为您本人请点此重锁说话人"
                        )
                    }
                } else if let reason = outcome.filterReason, reason.hasPrefix("bystander_") {
                    VoiceDiagnostics.log("bystander_filtered", fields: "stage=stt reason=\(reason) multiSpeaker=\(outcome.multiSpeakerDetected)")
                }
                // Recover a valid first-half question AT MOST ONCE with a supplement cooldown so
                // repeated noise/speaker-gate rejections can never enter an infinite re-dispatch loop.
                if Self.shouldRecoverPendingSupplementAfterFilter(
                    pendingParts: self.chatPendingSupplementParts,
                    recoveryCount: self.chatSupplementRecoveryCount
                ) {
                    let recovered = Self.stitchSupplementalUtterances(self.chatPendingSupplementParts)
                    self.chatPendingSupplementParts.removeAll()
                    self.chatSupplementRecoveryCount += 1
                    self.chatSupplementSuppressUntil = Date().addingTimeInterval(Self.chatSupplementRecoveryCooldownSec)
                    self.dispatchChatUtterance(recovered, mode: .auto, degraded: false)
                    return
                }
                self.chatPendingSupplementParts.removeAll()
                self.scheduleChatModeResumeListening(delay: 0.18)
                return
            }

            // Track Apple SFSpeech partial health on real speech turns to auto-recover multi-turn stalls
            self.voiceRecognizer.noteUtterancePartialHealth(hadPartial: !appleDraft.isEmpty)

            let cleaned = Self.stripPunctuationAndWhitespace(transcript)
            guard !cleaned.isEmpty, !Self.shouldDropChatUtterance(transcript) else {
                if Self.shouldRecoverPendingSupplementAfterFilter(
                    pendingParts: self.chatPendingSupplementParts,
                    recoveryCount: self.chatSupplementRecoveryCount
                ) {
                    let recovered = Self.stitchSupplementalUtterances(self.chatPendingSupplementParts)
                    self.chatPendingSupplementParts.removeAll()
                    self.chatSupplementRecoveryCount += 1
                    self.chatSupplementSuppressUntil = Date().addingTimeInterval(Self.chatSupplementRecoveryCooldownSec)
                    self.dispatchChatUtterance(recovered, mode: .auto, degraded: false)
                    return
                }
                self.chatPendingSupplementParts.removeAll()
                self.scheduleChatModeResumeListening(delay: 0.25)
                return
            }

            self.bubbleController.updateSpeakerRelockBanner(text: nil)

            if Self.isChatExitIntent(cleaned) {
                self.chatPendingSupplementParts.removeAll()
                self.chatActiveThinkingUtterance = ""
                self.chatSupplementRecoveryCount = 0
                self.chatSupplementSuppressUntil = .distantPast
                self.petController.setState(.happy, emotion: "happy")
                self.exitChatMode(reason: "好哒，先不聊啦～ 有事随时按 ⌥⌃Space 或点 💬 叫我哦✨")
                return
            }

            let hadPendingParts = !self.chatPendingSupplementParts.isEmpty
            let finalUtterance: String
            if hadPendingParts {
                finalUtterance = Self.stitchSupplementalUtterances(self.chatPendingSupplementParts + [transcript])
                self.chatPendingSupplementParts.removeAll()
                VoiceDiagnostics.log(
                    "thinking_supplement_stitched",
                    fields: "finalLen=\(finalUtterance.count) supplementLen=\(transcript.count)"
                )
            } else {
                finalUtterance = transcript
            }
            self.chatSupplementRecoveryCount = 0
            self.chatSupplementSuppressUntil = .distantPast

            self.recordUserTranscript(text: finalUtterance, degraded: outcome.degraded, engine: outcome.engine, replaceLatestUser: hadPendingParts)
            self.dispatchChatUtterance(finalUtterance, mode: .auto, degraded: outcome.degraded, multiSpeaker: outcome.multiSpeakerDetected)
        }
    }

    private func dispatchChatUtterance(_ transcript: String, mode: VoiceHotkeyMode, degraded: Bool = false, multiSpeaker: Bool = false, source: String = "chat") {
        // Final safety net: never send empty, punctuation-only, or meaningless noise fillers to the LLM.
        if Self.shouldDropChatUtterance(transcript) {
            VoiceDiagnostics.log("chat_dispatch_dropped", fields: "reason=noise_or_empty len=\(transcript.count)")
            chatAwaitingDaemonTurn = false
            chatActiveThinkingUtterance = ""
            scheduleChatModeResumeListening(delay: 0.25)
            return
        }

        let token = chatModeSessionToken
        chatDispatchToken &+= 1
        let dispatchToken = chatDispatchToken
        userVoiceReplyGraceUntil = Date().addingTimeInterval(45)
        chatConsecutiveIdleWindows = 0
        chatIdleSince = Date()
        voiceEngine.noteUserSpeechActivity()
        chatAwaitingDaemonTurn = true
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
        chatActiveThinkingUtterance = transcript
        activeStreamingSpeechText = ""

        setChatModePhase(.thinking)
        petController.setState(.thinking)
        let prefix = mode == .dispatch ? "🚀 已派发：" : "💬 "
        let degTag = degraded ? " [离线草稿]" : ""
        bubbleController.showVoiceChatStage(.thinking(hint: "\(prefix)\(transcript)\(degTag)"))

        chatModeTurnTimeoutTask?.cancel()
        let initialTimeoutSec: TimeInterval = (config.ttsEnabled && (latestHealth?.ttsStatus == "starting" || latestHealth?.ttsStatus == "sleeping")) ? 45.0 : 25.0
        chatModeTurnTimeoutTask = Task { @MainActor [weak self] in
            let firstWaitNs = UInt64(initialTimeoutSec * 1_000_000_000)
            try? await Task.sleep(nanoseconds: firstWaitNs)
            guard !Task.isCancelled, let self = self else { return }
            guard self.chatModeSessionToken == token, self.chatDispatchToken == dispatchToken, self.isChatModeActive, self.chatAwaitingDaemonTurn else { return }

            if self.config.ttsEnabled && !self.isAnyAudioBusy {
                var extraChecks = 0
                while extraChecks < 3 {
                    if let h = await self.daemon.checkHealth() {
                        self.latestHealth = h
                        if h.ttsStatus == "starting" {
                            extraChecks += 1
                            try? await Task.sleep(nanoseconds: 10_000_000_000)
                            guard !Task.isCancelled, self.chatModeSessionToken == token, self.chatDispatchToken == dispatchToken, self.isChatModeActive, self.chatAwaitingDaemonTurn else { return }
                            if self.isAnyAudioBusy { return }
                            continue
                        }
                    }
                    break
                }
            }

            if !self.isAnyAudioBusy {
                self.chatAwaitingDaemonTurn = false
                self.chatActiveThinkingUtterance = ""
                self.scheduleChatModeResumeListening(delay: 0.30)
            }
        }

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let response = await self.daemon.sendVoiceInput(
                text: transcript,
                mode: mode.rawValue,
                target: "app_sidebar",
                source: source,
                multiSpeaker: multiSpeaker
            )
            // Race guard: if a thinking supplement interrupted this dispatch while HTTP was in flight,
            // immediately abort the newly allocated gen on daemon and do not overwrite listening state.
            if self.chatDispatchToken != dispatchToken {
                if let gen = response?.gen, gen > 0 {
                    self.voiceEngine.markPlaybackGenAborted(gen)
                    if gen > self.lastCompletedVoiceTurnGen {
                        self.lastCompletedVoiceTurnGen = gen
                    }
                    self.sendSingleChannelVoiceAbort(gen: gen, playedMs: 0, reason: "thinking_supplement")
                }
                return
            }
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            if let gen = response?.gen, gen > self.activeVoiceTurnGen {
                self.activeVoiceTurnGen = gen
            }

            if response == nil && !self.daemonConnected {
                self.chatAwaitingDaemonTurn = false
                self.chatActiveThinkingUtterance = ""
                self.chatModeTurnTimeoutTask?.cancel()
                self.petController.setState(.happy)
                self.bubbleController.showBubble(BubblePayload(
                    text: "听到啦：「\(transcript)」~ 等本地 Daemon 启动后我就能立刻帮你处理啦✨",
                    emotion: "happy",
                    ttlMs: 4200,
                    kind: "status"
                ))
                self.scheduleChatModeResumeListening(delay: 2.2)
                return
            }

            if response?.route == "ignored" {
                self.chatAwaitingDaemonTurn = false
                self.chatActiveThinkingUtterance = ""
                self.chatModeTurnTimeoutTask?.cancel()
                self.chatModeTurnTimeoutTask = nil
                self.removeLatestUserTranscriptIfMatches(transcript)
                self.petController.setState(self.lastDaemonState)
                VoiceDiagnostics.log(
                    "bystander_filtered",
                    fields: "stage=llm reason=\(response?.filterReason ?? "companion_ignore") len=\(transcript.count)"
                )
                self.scheduleChatModeResumeListening(delay: 0.22)
                return
            }

            if response?.route == "showcase" {
                self.chatAwaitingDaemonTurn = false
                self.chatActiveThinkingUtterance = ""
                self.chatModeTurnTimeoutTask?.cancel()
                self.chatPauseReasons.insert(.showcase)
                self.setChatModePhase(.paused)
            }
        }
    }

    func maybeResumeChatListeningAfterTurn() {
        let action = Self.resolvePostPlaybackChatAction(
            isChatModeActive: isChatModeActive,
            isAnyAudioBusy: isAnyAudioBusy,
            isShowcaseActive: isShowcaseActive,
            hasActiveVoiceMode: activeVoiceMode != nil,
            isDictationRecording: isDictationRecording,
            chatAwaitingDaemonTurn: chatAwaitingDaemonTurn,
            chatDaemonTurnDone: chatDaemonTurnDone,
            chatPausedForExternalAudio: chatPausedForExternalAudio,
            chatModePhase: chatModePhase,
            isBubbleShowingSpeaking: isBubbleShowingSpeakingStage,
            chatTurnHadAudio: chatTurnHadAudio
        )

        switch action {
        case .none:
            return
        case .resumeListeningNow(let delay):
            chatPostPlaybackWatchdogTask?.cancel()
            chatPostPlaybackWatchdogTask = nil
            chatAwaitingDaemonTurn = false
            chatDaemonTurnDone = false
            chatPausedForExternalAudio = false
            chatModeTurnTimeoutTask?.cancel()
            chatModeTurnTimeoutTask = nil
            chatIdleSince = Date()
            scheduleChatModeResumeListening(delay: delay)
        case .startTurnDoneWatchdog:
            // Playback finished cleanly, waiting briefly for `voice_turn_done`. If it never arrives
            // (dropped/reordered SSE+WS), recover automatically instead of staying stuck at 100% speaking!
            let token = chatModeSessionToken
            chatPostPlaybackWatchdogTask?.cancel()
            chatPostPlaybackWatchdogTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled, let self = self else { return }
                guard self.chatModeSessionToken == token,
                      self.isChatModeActive,
                      !self.isAnyAudioBusy,
                      !self.isShowcaseActive,
                      self.activeVoiceMode == nil,
                      !self.isDictationRecording else {
                    return
                }
                VoiceDiagnostics.log(
                    "chat_resume_watchdog",
                    fields: "phase=\(self.chatModePhase.rawValue) awaiting=\(self.chatAwaitingDaemonTurn) turnDone=\(self.chatDaemonTurnDone)"
                )
                self.chatAwaitingDaemonTurn = false
                self.chatDaemonTurnDone = false
                self.chatPausedForExternalAudio = false
                self.chatModeTurnTimeoutTask?.cancel()
                self.chatModeTurnTimeoutTask = nil
                self.chatIdleSince = Date()
                self.scheduleChatModeResumeListening(delay: 0.20)
            }
        }
    }

    func scheduleChatModeResumeListening(delay: TimeInterval) {
        guard isChatModeActive, activeVoiceMode == nil, !isDictationRecording, !isShowcaseActive else { return }
        let token = chatModeSessionToken
        chatModeResumeTask?.cancel()
        chatModeResumeTask = Task { @MainActor [weak self] in
            let ns = UInt64(max(0.05, delay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self = self else { return }
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }
            guard self.activeVoiceMode == nil, !self.isDictationRecording, !self.isShowcaseActive, !self.isAnyAudioBusy else { return }
            self.startChatModeListening()
        }
    }

    // MARK: - Transcript History Management (for Transcript Drawer UI)

    func recordUserTranscript(text: String, degraded: Bool, engine: String?, replaceLatestUser: Bool = false) {
        let entry = VoiceTranscriptEntry(
            gen: activeVoiceTurnGen,
            role: "user",
            text: text,
            degraded: degraded,
            engine: engine
        )
        if replaceLatestUser, let last = voiceTranscriptHistory.last, last.role == "user" {
            voiceTranscriptHistory[voiceTranscriptHistory.count - 1] = entry
            onVoiceTranscriptUpdated?(voiceTranscriptHistory)
            return
        }
        appendTranscriptEntry(entry)
    }

    func removeLatestUserTranscriptIfMatches(_ text: String) {
        let target = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty,
              let last = voiceTranscriptHistory.last,
              last.role == "user",
              last.text.trimmingCharacters(in: .whitespacesAndNewlines) == target else {
            return
        }
        voiceTranscriptHistory.removeLast()
        onVoiceTranscriptUpdated?(voiceTranscriptHistory)
    }

    func recordAssistantTranscriptChunk(gen: UInt64, text: String, level: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let idx = voiceTranscriptHistory.lastIndex(where: { $0.role == "assistant" && $0.gen == gen && gen > 0 }) {
            let existing = voiceTranscriptHistory[idx]
            if !existing.text.contains(trimmed) {
                voiceTranscriptHistory[idx].text = "\(existing.text) \(trimmed)"
                voiceTranscriptHistory[idx].spokenText = voiceTranscriptHistory[idx].text
                if let level = level { voiceTranscriptHistory[idx].level = level }
                onVoiceTranscriptUpdated?(voiceTranscriptHistory)
            }
        } else {
            let entry = VoiceTranscriptEntry(
                gen: gen,
                role: "assistant",
                text: trimmed,
                spokenText: trimmed,
                level: level
            )
            appendTranscriptEntry(entry)
        }
    }

    func markLatestAssistantInterrupted(gen: UInt64, playedMs: Int, spokenChars: Int) {
        guard let idx = voiceTranscriptHistory.lastIndex(where: {
            $0.role == "assistant" && (gen == 0 || $0.gen == gen)
        }) else { return }

        var entry = voiceTranscriptHistory[idx]
        entry.interrupted = true
        entry.playedMs = playedMs
        if spokenChars > 0 && spokenChars < entry.text.count {
            entry.spokenText = String(entry.text.prefix(spokenChars))
            entry.unspokenText = String(entry.text.dropFirst(spokenChars))
        }
        voiceTranscriptHistory[idx] = entry
        onVoiceTranscriptUpdated?(voiceTranscriptHistory)
    }

    func attachDetailCardToTranscript(_ card: VoiceDetailCard) {
        if let idx = voiceTranscriptHistory.lastIndex(where: {
            $0.role == "assistant" && (card.gen == 0 || $0.gen == card.gen)
        }) {
            voiceTranscriptHistory[idx].cardId = card.id
            voiceTranscriptHistory[idx].level = card.level
            onVoiceTranscriptUpdated?(voiceTranscriptHistory)
        } else {
            let summary = card.voiceSummary.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackText = summary.isEmpty ? card.title : summary
            let entry = VoiceTranscriptEntry(
                gen: card.gen,
                role: "assistant",
                text: fallbackText.isEmpty ? "已生成结构化详情卡" : fallbackText,
                spokenText: fallbackText.isEmpty ? "已生成结构化详情卡" : fallbackText,
                level: card.level,
                cardId: card.id
            )
            appendTranscriptEntry(entry)
        }
    }

    // MARK: - Scheme B Voice v2 UI Panel Wiring & Manual Fallback Controls

    func wireVoiceV2Panels() {
        // 1. Short-Input Dynamic Island Capsule
        voiceCapsuleController.onSelectTarget = { [weak self] target in
            self?.selectDictationTarget(target)
        }
        voiceCapsuleController.onCancelRequested = { [weak self] in
            self?.cancelDictationCapture()
        }
        voiceCapsuleController.onCommitRequested = { [weak self] in
            self?.endDictationCapture()
        }
        voiceCapsuleController.onUndoRequested = { [weak self] in
            _ = self?.undoLastDictation()
        }

        // 2. L3 Audio-Visual Separation Detail Card
        detailCardController.avoidOverlapFrameProvider = { [weak self] in
            guard let self = self, self.bubbleController.isVisible, !self.bubbleController.isSuppressed else {
                return nil
            }
            return self.bubbleController.panel.frame
        }
        detailCardController.onReadAllRequested = { [weak self] card in
            guard let self = self else { return }
            let rawText = card.markdownBody.trimmingCharacters(in: .whitespacesAndNewlines)
            let speakText = Self.stripMarkdownForSpeech(rawText.isEmpty ? card.voiceSummary : rawText)
            guard !speakText.isEmpty else {
                self.detailCardController.setReadingState(false)
                return
            }
            self.userVoiceReplyGraceUntil = Date().addingTimeInterval(60)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let ok = await self.daemon.speak(
                    text: speakText,
                    voiceId: self.config.voiceId,
                    emotion: "neutral",
                    interrupt: true,
                    fallbackCue: false
                )
                if !ok {
                    self.detailCardController.setReadingState(false)
                    self.bubbleController.showToast("⚠️ 无法朗读全文：本地语音服务暂不可用", duration: 2.6, forceShow: true)
                }
            }
        }
        detailCardController.onStopReadingRequested = { [weak self] in
            self?.stopAllSpeech(clearBubbles: false)
        }
        detailCardController.onFollowUpSubmitted = { [weak self] card, question in
            guard let self = self else { return }
            let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.recordUserTranscript(text: trimmed, degraded: false, engine: "text_followup")
            self.userVoiceReplyGraceUntil = Date().addingTimeInterval(45)
            self.petController.setState(.thinking)

            let contextualPrompt = card.title.isEmpty
                ? trimmed
                : "关于「\(card.title)」继续追问：\(trimmed)"
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let resp = await self.daemon.sendVoiceInput(
                    text: contextualPrompt,
                    mode: VoiceHotkeyMode.auto.rawValue,
                    target: "app_sidebar"
                )
                if let gen = resp?.gen, gen > self.activeVoiceTurnGen {
                    self.activeVoiceTurnGen = gen
                }
                if resp == nil && !self.daemonConnected {
                    self.bubbleController.showToast("⚠️ Daemon 未连接，追问未能发送", duration: 2.6, forceShow: true)
                }
            }
        }

        // 3. Session Voice Transcript Drawer
        transcriptDrawerController.onResumeUnspokenRequested = { [weak self] _, unspokenText in
            guard let self = self else { return }
            let trimmed = unspokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.userVoiceReplyGraceUntil = Date().addingTimeInterval(60)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let ok = await self.daemon.speak(
                    text: trimmed,
                    voiceId: self.config.voiceId,
                    emotion: "neutral",
                    interrupt: true,
                    fallbackCue: false
                )
                if !ok {
                    self.bubbleController.showToast("⚠️ 续读失败：本地语音服务暂不可用", duration: 2.6, forceShow: true)
                }
            }
        }
        transcriptDrawerController.onOpenDetailCardRequested = { [weak self] cardId in
            guard let self = self else { return }
            if let card = self.detailCardCache[cardId] ?? (self.latestDetailCard?.id == cardId ? self.latestDetailCard : nil) {
                self.detailCardController.updateAnchor(petFrame: self.petController.panel.frame)
                self.detailCardController.show(card: card, keepPinState: true)
            } else {
                self.bubbleController.showToast("该轮次的详情卡缓存已过期", duration: 2.0)
            }
        }
        transcriptDrawerController.onVisibilityChanged = { [weak self] visible in
            self?.statusBarController.isTranscriptDrawerVisible = visible
        }

        // 4. Bind all 6 AppDelegate Voice v2 engine/state hooks (zero dangling callbacks)
        onDictationStateChanged = { [weak self] state in
            guard let self = self else { return }
            self.voiceCapsuleController.updateState(state, contextApp: self.dictationContext?.activeAppName)
        }

        onVoiceDetailCardReceived = { [weak self] card in
            guard let self = self else { return }
            self.cacheDetailCard(card)
            guard !self.isQuietMeetingActive || self.isChatModeActive || Date() < self.userVoiceReplyGraceUntil else { return }
            self.detailCardController.updateAnchor(petFrame: self.petController.panel.frame)
            self.detailCardController.show(card: card)
        }

        onVoiceTranscriptUpdated = { [weak self] entries in
            guard let self = self else { return }
            self.transcriptDrawerController.updateEntries(entries)
            let userCount = entries.filter { $0.role == "user" }.count
            self.statusBarController.voiceTranscriptTurnCount = max(userCount, entries.count > 0 ? 1 : 0)
        }

        onVoiceDegraded = { [weak self] degraded, reason in
            guard let self = self else { return }
            self.bubbleController.updateDegradedBadge(degraded: degraded, reason: reason)
            if degraded, let msg = reason, !msg.isEmpty, !self.bubbleController.isShowingVoiceChatStage && !self.bubbleController.isListening {
                self.bubbleController.showToast("⚠️ \(msg)", duration: 3.2, forceShow: true)
            }
        }

        onAudioTopologyChanged = { [weak self] _, _ in
            // Audio topology transitions are reflected cleanly without noisy popups;
            // keep hook wired so VoiceSessionEngine notifications never dangle.
            guard let self = self else { return }
            if self.isChatModeActive && self.chatModePhase == .listening {
                self.bubbleController.updateListeningLevel(0.0)
            }
        }

        onMicGuardStateChanged = { [weak self] guardState, reason in
            guard let self = self else { return }
            self.bubbleController.updateMicGuardBanner(state: guardState, reason: reason)
            switch guardState {
            case .suspendedForMeeting, .suspendedForLock:
                if self.isChatModeActive {
                    self.bubbleController.showVoiceChatStage(.idle)
                }
            case .active:
                break
            case .lowPowerWatch, .hibernated:
                break
            }
        }
    }

    /// Manual fallback control ("Enter 说完了"): immediately commits the current utterance without waiting for silence.
    func forceCommitCurrentChatUtterance() {
        guard isChatModeActive && chatModePhase == .listening else { return }
        smartEndpoint.noteManualForceCommit()
        if chatLastTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let latest = voiceRecognizer.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !latest.isEmpty {
                chatLastTranscriptText = latest
                chatLastTranscriptCoreText = Self.stripPunctuationAndWhitespace(latest)
            }
        }
        commitCurrentChatUtterance(reason: .manual)
    }

    /// Manual fallback control ("Space 继续说"): extends waiting time by +3.0s and holds in amber WaitMore state.
    func extendCurrentChatWait() {
        guard isChatModeActive && chatModePhase == .listening else { return }
        let now = Date()
        chatLastTranscriptChangeAt = now
        chatLastSpeechAudioAt = now
        chatExtendBaselineAt = now
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        smartEndpoint.extendWaitManually(extraSec: 3.0, at: now)
        chatShowingHoldHint = true
        let currentText = chatLastTranscriptText.isEmpty ? voiceRecognizer.latestTranscript : chatLastTranscriptText
        bubbleController.showVoiceChatStage(.waitMore(transcript: currentText))
    }

    func toggleTranscriptDrawer() {
        transcriptDrawerController.updateEntries(voiceTranscriptHistory)
        transcriptDrawerController.toggle()
    }

    func openTranscriptDrawer(initialFilter: VoiceTranscriptDrawerPanelController.Filter? = nil) {
        transcriptDrawerController.updateEntries(voiceTranscriptHistory)
        transcriptDrawerController.show(initialFilter: initialFilter)
    }

    private static func stripMarkdownForSpeech(_ raw: String) -> String {
        var text = raw
        // Strip fenced code block delimiters while keeping short commands/prose readable
        text = text.replacingOccurrences(of: "```[A-Za-z0-9_-]*", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "```", with: "")
        text = text.replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "`", with: "")
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func appendTranscriptEntry(_ entry: VoiceTranscriptEntry) {
        voiceTranscriptHistory.append(entry)
        if voiceTranscriptHistory.count > 40 {
            voiceTranscriptHistory.removeFirst(voiceTranscriptHistory.count - 40)
        }
        onVoiceTranscriptUpdated?(voiceTranscriptHistory)
    }

    // MARK: - Text Helpers

    nonisolated private static func stripPunctuationAndWhitespace(_ text: String) -> String {
        let disallowed = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        return text.unicodeScalars.filter { !disallowed.contains($0) }.map(String.init).joined()
    }

    private static func isChatExitIntent(_ cleanedText: String) -> Bool {
        let lower = cleanedText.lowercased()
        guard lower.count <= 12 else { return false }
        let exactMatches: Set<String> = [
            "退出", "退下", "退下吧", "拜拜", "拜拜啦", "拜拜了", "再见", "再见啦",
            "闭嘴", "闭嘴吧", "静音", "休息吧", "先休息吧", "不聊了", "先不聊了",
            "聊完了", "好了不聊了", "goodbye", "bye", "stopchat", "exitchat"
        ]
        if exactMatches.contains(lower) {
            return true
        }
        let keywords = [
            "退出聊天", "结束聊天", "关闭聊天", "停止聊天", "退出对话", "结束对话", "关闭对话", "停止对话",
            "不聊了", "先不聊了", "别聊了", "不用聊了", "退下", "拜拜", "再见", "先这样", "没事了", "去休息", "下去吧"
        ]
        return keywords.contains { lower.contains($0) }
    }
}
