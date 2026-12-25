import Foundation
import AppKit

@MainActor
extension AppDelegate {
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
                if self.isChatModeActive && self.chatModePhase == .listening && self.activeVoiceMode == nil && !self.isDictationRecording {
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
                        self.scheduleChatModeResumeListening(delay: 0.35)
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

        // Speaker-gate barge-in validator: active only during continuous chat when neural VAD or speaker lock is enabled.
        // On open-speaker topologies (builtInSpeakerAndMic / heterogeneous), residual TTS playback echo
        // and VPIO double-talk nonlinearities mix with the user's interrupting voice and can drop CAM++
        // cosine similarity below the lock threshold, falsely rejecting the user's own barge-in.
        // Therefore we skip CAM++ speaker-lock during barge-in on speaker topologies (relying on
        // VPIO AEC + energy gate + neural VAD to reject bangs/keystrokes/residual echo, while post-barge-in
        // L1/L2 STT speaker-lock still guards the recognized utterance), and keep speaker-lock enabled
        // on isolated headphone topologies where speaker echo bleed is negligible.
        voiceEngine.bargeInValidator = { [weak self] pcm16Data in
            guard let self = self else { return true }
            let topology = self.voiceEngine.topology
            let ctx: (active: Bool, sessionId: String, mode: String, neuralVad: Bool, speakerLock: Bool, client: DaemonClient) = await MainActor.run {
                let speakerTopology = (topology == .builtInSpeakerAndMic || topology == .heterogeneous)
                let effectiveSpeakerLock = self.config.speakerLockEnabled && !speakerTopology
                let effectiveNeuralVad = self.config.neuralVadEnabled
                let active = self.isChatModeActive
                    && self.daemonConnected
                    && (effectiveNeuralVad || effectiveSpeakerLock)
                    && !self.chatSpeakerSessionID.isEmpty
                return (
                    active,
                    self.chatSpeakerSessionID,
                    self.config.speakerLockMode,
                    effectiveNeuralVad,
                    effectiveSpeakerLock,
                    self.daemon
                )
            }
            guard ctx.active else { return true }
            let resp = await ctx.client.probeSpeaker(
                pcm16Data: pcm16Data,
                sampleRate: 16000,
                sessionId: ctx.sessionId,
                mode: ctx.mode,
                allowEnroll: false,
                neuralVad: ctx.neuralVad,
                speakerLock: ctx.speakerLock,
                timeout: 0.14
            )
            return resp?.allowed ?? true
        }

        voiceEngine.onStreamPlaybackStateChanged = { [weak self] _, _ in
            guard let self = self else { return }
            self.syncCombinedSpeakingState(speechText: self.activeStreamingSpeechText)
        }

        voiceEngine.onStreamPlaybackFinished = { [weak self] _, _ in
            guard let self = self else { return }
            self.detailCardController.setReadingState(false)
            if self.isChatModeActive && self.bubbleController.isShowingVoiceChatStage {
                self.bubbleController.updateChatSpeakingProgress(1.0)
            }
            self.activeStreamingSpeechText = ""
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
                    self.pauseChatModeForInterruption()
                }
            case .suspendedForLock:
                if self.isChatModeActive {
                    self.pauseChatModeForInterruption()
                }
                if self.isDictationRecording {
                    self.cancelDictationCapture()
                }
            case .hibernated:
                if self.isChatModeActive {
                    self.exitChatMode(reason: reason)
                }
            case .lowPowerWatch:
                // Pause SFSpeechRecognizer while VoiceSessionEngine keeps ultra-lightweight VAD armed
                if self.chatModePhase == .listening && self.chatLastTranscriptText.isEmpty {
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
                self.startChatModeListening()
            }
        }

        // Voice Recognizer live partial & audio level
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

            self.chatShowingHoldHint = false
            self.voiceEngine.noteUserSpeechActivity()

            if self.chatModePhase == .listening, case .waitMore = self.bubbleController.activeVoiceChatStage {
                self.bubbleController.showVoiceChatStage(.listening(transcript: text))
            } else {
                self.bubbleController.updateListeningTranscript(text)
            }
            if (self.chatModePhase == .listening || self.isClickVoiceCapture) && text != self.chatLastTranscriptText {
                let now = Date()
                self.chatLastTranscriptText = text
                self.chatLastTranscriptChangeAt = now
                if self.chatLastSpeechAudioAt < now {
                    self.chatLastSpeechAudioAt = now
                }
                self.chatIdleSince = now
                self.chatConsecutiveIdleWindows = 0
                self.chatTurnDetectRecommendedWaitSec = nil
                self.chatTurnDetectTask?.cancel()
                self.chatTurnDetectTask = nil
                self.chatTurnDetectInFlight = false
            }
        }

        voiceRecognizer.onLevelUpdate = { [weak self] level in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.voiceCapsuleController.updateAudioLevel(level)
                return
            }
            self.bubbleController.updateListeningLevel(level)
            guard self.chatModePhase == .listening || self.isClickVoiceCapture else { return }
            let dynThresh = max(
                STTSilenceTuning.minSpeechThreshold,
                min(STTSilenceTuning.maxSpeechThreshold, self.ambientNoiseFloorRMS * 2.35 + 0.035)
            )
            if level >= dynThresh {
                if self.chatModePhase == .listening && self.activeVoiceMode == nil {
                    if self.daemonConnected && (self.config.neuralVadEnabled || self.config.speakerLockEnabled) {
                        self.triggerChatL1SpeakerProbeIfNeeded()
                    }
                    if !self.chatL1Blocked {
                        self.chatLastSpeechAudioAt = Date()
                        self.voiceEngine.noteUserSpeechActivity()
                    }
                } else {
                    self.chatLastSpeechAudioAt = Date()
                    self.voiceEngine.noteUserSpeechActivity()
                }
                self.ambientNoiseFloorRMS = min(0.06, self.ambientNoiseFloorRMS * 0.995 + level * 0.005)
            } else {
                self.ambientNoiseFloorRMS = max(0.005, self.ambientNoiseFloorRMS * 0.90 + level * 0.10)
            }
        }

        voiceRecognizer.onSessionEnded = { [weak self] hadText in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.endDictationCapture()
                return
            }
            if self.isClickVoiceCapture, let mode = self.activeVoiceMode {
                self.endVoiceCapture(mode: mode, fastAfterSilence: true)
                return
            }
            guard self.chatModePhase == .listening else { return }
            if hadText {
                self.commitCurrentChatUtterance()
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
            return self.activeVoiceMode != nil || self.isDictationRecording || self.voiceRecognizer.isListening
        }

        hotkeyManager.onPress = { [weak self] mode in
            self?.beginVoiceCapture(mode: mode, isClickToggle: false)
        }

        hotkeyManager.onRelease = { [weak self] mode in
            self?.endVoiceCapture(mode: mode)
        }

        hotkeyManager.onToggleChatMode = { [weak self] in
            self?.toggleChatMode()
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
            } else if self.chatModePhase == .listening {
                self.exitChatMode(reason: "已取消语音录音并退出连续聊天模式")
            }
        }
    }

    // MARK: - Full-Duplex Barge-In & Speech Stop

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

        // Notify Daemon over both WS (sub-ms) and HTTP POST /api/voice/barge-in (with played_ms)
        daemon.sendVoiceWSAbort(
            gen: effectiveGen,
            playedMs: playedMs,
            spokenChars: estimatedChars,
            partialSpokenText: partialText
        )
        Task {
            await daemon.sendBargeIn(
                gen: effectiveGen,
                playedMs: playedMs,
                spokenChars: estimatedChars,
                partialSpokenText: partialText
            )
        }

        if isChatModeActive {
            // Immediately transition back to listening for the user's interrupting utterance
            startChatModeListening()
        }
    }

    func stopAllSpeech(clearBubbles: Bool) {
        let gen = activeVoiceTurnGen
        let playedMs = voiceEngine.stopStreamPlayback(reason: "manual_stop", abortedGen: gen)
        if gen > lastCompletedVoiceTurnGen {
            lastCompletedVoiceTurnGen = gen
        }
        activeStreamingSpeechText = ""
        audioManager.bargeIn()
        daemon.sendVoiceWSAbort(gen: gen, playedMs: playedMs)
        Task { await daemon.sendBargeIn(gen: gen, playedMs: playedMs) }
        if clearBubbles {
            bubbleController.clearBubbleStack()
        }
        if isChatModeActive && chatAwaitingDaemonTurn {
            chatAwaitingDaemonTurn = false
            chatDaemonTurnDone = false
            chatModeTurnTimeoutTask?.cancel()
            scheduleChatModeResumeListening(delay: 0.35)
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
            setChatModePhase(.paused)
        }

        let gen = activeVoiceTurnGen
        let playedMs = voiceEngine.stopStreamPlayback(reason: "ptt_barge_in", abortedGen: gen)
        if gen > lastCompletedVoiceTurnGen {
            lastCompletedVoiceTurnGen = gen
        }
        audioManager.bargeIn()
        if playedMs > 0 {
            daemon.sendVoiceWSAbort(gen: gen, playedMs: playedMs)
        }
        Task {
            await daemon.sendBargeIn(gen: gen > 0 ? gen : nil, playedMs: playedMs > 0 ? playedMs : nil)
            await daemon.sendVoiceWarmup()
        }

        activeVoiceMode = mode
        isClickVoiceCapture = isClickToggle
        chatLastTranscriptText = ""
        chatLastTranscriptChangeAt = .distantPast
        chatLastSpeechAudioAt = .distantPast
        chatShowingHoldHint = false
        systemMonitor.isSelfRecordingVoice = true
        petController.setBusyKeepingVisible(true)
        petController.setState(.thinking)
        bubbleController.showListening(mode: mode, transcript: "", chatMode: false)

        Task {
            let started = await voiceRecognizer.startListening(keepDuplexEngineRunning: self.isChatModeActive)
            if !started {
                self.activeVoiceMode = nil
                self.isClickVoiceCapture = false
                self.systemMonitor.isSelfRecordingVoice = false
                self.petController.setBusyKeepingVisible(false)
                self.petController.setState(self.lastDaemonState)
                return
            }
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
                if self.shouldSmartEndpointNow(now: Date()) {
                    self.endVoiceCapture(mode: mode, fastAfterSilence: true)
                }
            }
        }
    }

    private struct STTRefinementOutcome {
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
    }

    /// Distinguishes cold-start (22s) vs warm-state (8s) local STT refinement timeout.
    private func resolveSTTRefinementTimeoutSec() -> TimeInterval {
        let sttStatus = (latestHealth?.sttStatus ?? "").lowercased()
        let isColdByHealth = (sttStatus == "sleeping" || sttStatus == "starting")
        let isColdByIdle = Date().timeIntervalSince(lastSTTRefineSuccessAt) > 270.0
        return (isColdByHealth || isColdByIdle) ? 22.0 : 8.0
    }

    /// Refines the Apple SFSpeechRecognizer draft with local MLX Qwen3-ASR / SenseVoice (binary WAV upload,
    /// zero double Base64). Explicitly surfaces `degraded = true` when forced to fall back to Apple draft,
    /// and NEVER falls back to `appleDraft` when Neural VAD / Speaker Lock explicitly filters audio!
    private func refineTranscriptIfNeeded(
        appleDraft: String,
        wavData: Data?,
        durationSec: Double,
        sessionId: String? = nil,
        source: String = ""
    ) async -> STTRefinementOutcome {
        let draft = AppConfig.applySTTCorrections(
            appleDraft.trimmingCharacters(in: .whitespacesAndNewlines),
            activePackId: config.packId
        )

        guard config.sttBackend != STTBackendMode.apple.rawValue else {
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
                rejectedStreak: nil
            )
        }

        guard daemonConnected else {
            let reason = "本地 Daemon 未连接，已降级为系统离线识别"
            notifySTTDegradedIfNeeded(reason: reason)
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
                rejectedStreak: nil
            )
        }

        guard let wav = wavData, durationSec >= 0.22 else {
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
                rejectedStreak: nil
            )
        }

        let timeoutSec = resolveSTTRefinementTimeoutSec()
        let coldTag = (timeoutSec >= 20.0) ? "（首次冷启动预热中…）" : ""
        let hint = draft.isEmpty ? "✨ 正在本地高精度识别\(coldTag)…" : "\(draft)  ✨ 本地精转校对中\(coldTag)…"
        bubbleController.updateListeningTranscript(hint)

        let hotwords = AppConfig.effectiveSTTHotwords(config.sttHotwords, activePack: activePack)
        if let resp = await daemon.transcribeAudio(
            wavData: wav,
            backend: config.sttBackend,
            hotwords: hotwords,
            language: "auto",
            sessionId: sessionId,
            source: source.isEmpty ? nil : source,
            timeout: timeoutSec
        ) {
            if source == "chat" {
                if let ls = resp.lockState, !ls.isEmpty {
                    chatSpeakerLockState = ls
                }
                if let streak = resp.rejectedStreak {
                    chatSpeakerRejectedStreak = streak
                }
            }

            // CRITICAL: Filtered by neural VAD / speaker-lock -> never mark degraded & NEVER fall back to appleDraft!
            if resp.ok && resp.filtered {
                onVoiceDegraded?(false, nil)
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
                    rejectedStreak: resp.rejectedStreak
                )
            }

            let refined = AppConfig.applySTTCorrections(
                resp.text.trimmingCharacters(in: .whitespacesAndNewlines),
                activePackId: config.packId
            )
            if resp.ok && !refined.isEmpty {
                if !resp.degraded {
                    lastSTTRefineSuccessAt = Date()
                    onVoiceDegraded?(false, nil)
                } else {
                    notifySTTDegradedIfNeeded(reason: "本地精转引擎已降级（\(resp.engine ?? "fallback")）")
                }
                return STTRefinementOutcome(
                    text: refined,
                    rawText: resp.rawText ?? appleDraft,
                    degraded: resp.degraded,
                    engine: resp.engine ?? config.sttBackend,
                    degradedReason: resp.degraded ? "本地精转返回降级结果" : nil,
                    filtered: false,
                    filterReason: nil,
                    speakerScore: resp.speakerScore,
                    lockState: resp.lockState,
                    rejectedStreak: resp.rejectedStreak
                )
            }
        }

        // Forced fallback to Apple offline draft -> NEVER swallow silently!
        let reason = timeoutSec >= 20.0
            ? "本地精转冷启动超时（>\(Int(timeoutSec))s），已降级为系统离线草稿"
            : "本地精转超时或不可用，已降级为系统离线草稿"
        notifySTTDegradedIfNeeded(reason: reason)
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
            rejectedStreak: nil
        )
    }

    private func notifySTTDegradedIfNeeded(reason: String) {
        onVoiceDegraded?(true, reason)
    }

    func endVoiceCapture(mode: VoiceHotkeyMode, fastAfterSilence: Bool = false) {
        guard activeVoiceMode != nil else { return }
        let effectiveMode = activeVoiceMode ?? mode
        let wasPausedBefore = chatModeWasPausedBeforePTT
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

        Task {
            let tailGrace = fastAfterSilence ? 0.0 : VoiceRecognizer.pushToTalkTailGraceSec
            let useLocalRefinement = (self.config.sttBackend != STTBackendMode.apple.rawValue) && self.daemonConnected
            let appleDraft = await voiceRecognizer.stopAndFinalize(
                tailGraceSec: tailGrace,
                fastAfterSilence: fastAfterSilence || useLocalRefinement,
                keepDuplexEngineRunning: self.isChatModeActive && !wasPausedBefore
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
                self.dispatchChatUtterance(transcript, mode: effectiveMode)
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
                target: "app_sidebar"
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
        voiceRecognizer.cancel(keepDuplexEngineRunning: isChatModeActive)
        bubbleController.endListening()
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
            pauseChatModeForInterruption()
        }

        dictationContext = ctx
        dictationTarget = .typeAtCursor
        isDictationRecording = true
        systemMonitor.isSelfRecordingVoice = true
        voiceCapsuleController.updateForegroundAppHint(ctx.activeAppName)
        setDictationState(.recording(locked: locked, target: dictationTarget, draft: ""))

        Task {
            await daemon.sendVoiceWarmup()
            let started = await voiceRecognizer.startListening(keepDuplexEngineRunning: false)
            if !started {
                self.isDictationRecording = false
                self.systemMonitor.isSelfRecordingVoice = false
                self.hotkeyManager.resetDictationGestureState()
                self.setDictationState(.error("无法启动麦克风录音"))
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
        guard isDictationRecording || dictationState.isActive else { return }
        isDictationRecording = false
        systemMonitor.isSelfRecordingVoice = false
        hotkeyManager.resetDictationGestureState()
        voiceRecognizer.cancel(keepDuplexEngineRunning: false)
        setDictationState(.cancelled)
    }

    func endDictationCapture() {
        guard isDictationRecording else { return }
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

    func toggleChatMode() {
        if isChatModeActive {
            exitChatMode(reason: "好哒，已退出连续聊天模式～ 想聊随时按 ⌥⌃Space 或点 💬 叫我哦✨")
        } else {
            enterChatMode()
        }
    }

    private func enterChatMode() {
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
        Task { await daemon.sendBargeIn(gen: gen > 0 ? gen : nil) }

        chatModeSessionToken &+= 1
        chatConsecutiveIdleWindows = 0
        chatIdleSince = Date()
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
        chatModeResumeTask?.cancel()
        chatModeTurnTimeoutTask?.cancel()
        chatTurnDetectTask?.cancel()
        chatTurnDetectInFlight = false

        // Initialize fresh first-speaker lock session for this continuous chat session
        let newSpeakerSessionID = UUID().uuidString
        chatSpeakerSessionID = newSpeakerSessionID
        chatSpeakerLockState = "unlocked"
        chatSpeakerRejectedStreak = 0
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1LastProbeAt = .distantPast
        chatL1Blocked = false
        chatSpeakerRelockHintShownAt = .distantPast
        bubbleController.updateSpeakerRelockBanner(text: nil)
        Task { _ = await self.daemon.resetSpeakerLock(sessionId: newSpeakerSessionID, reason: "chat_enter") }

        // Pin unified full-duplex audio graph + start STT keepalive loop (keeps 300s idle model warm)
        voiceEngine.setDuplexSessionPinned(true)
        startChatSTTKeepaliveLoop()

        setChatModePhase(.listening)
        startChatModeListening()
    }

    func resetChatSpeakerLock(reason: String, notifyUser: Bool = false, completion: ((Bool) -> Void)? = nil) {
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatSpeakerLockState = "unlocked"
        chatSpeakerRejectedStreak = 0
        chatL1Blocked = false
        chatL1LastProbeAt = .distantPast
        chatSpeakerRelockHintShownAt = .distantPast
        bubbleController.updateSpeakerRelockBanner(text: nil)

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

    private func triggerChatL1SpeakerProbeIfNeeded() {
        guard chatModePhase == .listening,
              activeVoiceMode == nil,
              !isDictationRecording,
              daemonConnected,
              config.neuralVadEnabled || config.speakerLockEnabled,
              !chatSpeakerSessionID.isEmpty,
              !voiceEngine.isWithinTTSPostGraceWindow else {
            return
        }
        guard chatL1ProbeTask == nil else { return }
        let now = Date()
        guard now.timeIntervalSince(chatL1LastProbeAt) >= 0.25 else { return }

        guard let pcm = voiceRecognizer.snapshotRecentPCM16(maxSeconds: 1.2), pcm.count >= 6400 else {
            return
        }

        chatL1LastProbeAt = now
        let token = chatModeSessionToken
        let sid = chatSpeakerSessionID
        let mode = config.speakerLockMode
        let neuralVad = config.neuralVadEnabled
        let speakerLock = config.speakerLockEnabled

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
                speakerLock: speakerLock,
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
            if resp.filtered {
                self.chatL1Blocked = true
            } else if resp.allowed {
                let wasBlocked = self.chatL1Blocked
                self.chatL1Blocked = false
                if wasBlocked {
                    self.chatLastSpeechAudioAt = Date()
                    self.voiceEngine.noteUserSpeechActivity()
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
        chatModeSessionToken &+= 1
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
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1Blocked = false
        chatL1LastProbeAt = .distantPast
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
        chatLastTranscriptText = ""
        chatPausedForExternalAudio = false

        voiceEngine.setDuplexSessionPinned(false)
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
    }

    func pauseChatModeForInterruption() {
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
        if voiceRecognizer.isListening && activeVoiceMode == nil && !isDictationRecording {
            voiceRecognizer.cancel(keepDuplexEngineRunning: false)
            bubbleController.endListening()
        }
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil || isDictationRecording)
        if isChatModeActive {
            setChatModePhase(.paused)
        }
    }

    func setChatModePhase(_ phase: ChatModePhase) {
        chatModePhase = phase
        statusBarController.isChatModeActive = (phase != .off)
        petController.setChatModeState(phase)
    }

    func startChatModeListening() {
        guard isChatModeActive, activeVoiceMode == nil, !isDictationRecording, !isShowcaseActive else { return }
        let token = chatModeSessionToken

        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatModeResumeTask?.cancel()
        chatModeResumeTask = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        chatL1ProbeTask?.cancel()
        chatL1ProbeTask = nil
        chatL1Blocked = false
        chatL1LastProbeAt = .distantPast
        chatTurnDetectLastText = ""
        chatTurnDetectRecommendedWaitSec = nil
        chatLastTranscriptText = ""
        chatShowingHoldHint = false
        chatListeningStartedAt = Date()
        chatLastTranscriptChangeAt = .distantPast
        chatLastSpeechAudioAt = .distantPast

        setChatModePhase(.listening)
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
            bubbleController.showVoiceChatStage(.listening(transcript: ""))
        }
        Task { await daemon.sendVoiceWarmup() }

        Task { @MainActor [weak self] in
            guard let self = self, self.chatModeSessionToken == token, self.chatModePhase == .listening else { return }
            let started = await self.voiceRecognizer.startListening(keepDuplexEngineRunning: true)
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
            self.startChatSilenceTimer()
        }
    }

    private func startChatSilenceTimer() {
        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = Timer.scheduledTimer(withTimeInterval: STTSilenceTuning.pollIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickChatModeSilence()
            }
        }
    }

    // MARK: - Crisp Semantic + Prosodic End-of-Turn Endpointing

    private static func classifyTurnCompleteness(_ rawText: String) -> TurnCompleteness {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .holdingForContinuation }

        // 1. Trailing mid-sentence punctuation -> user is pausing mid-thought
        if let lastChar = trimmed.last, "，,、…：:;；—-".contains(lastChar) {
            return .holdingForContinuation
        }

        let core = stripPunctuationAndWhitespace(trimmed).lowercased()
        guard !core.isEmpty else { return .holdingForContinuation }

        // 2. Standalone complete short commands / greetings
        let standaloneShort: Set<String> = [
            "你好", "您好", "嗨", "哈喽", "在吗", "在不在", "早", "早安", "晚安", "午安",
            "谢谢", "多谢", "好的", "好哒", "行", "可以", "没问题", "停", "停下", "闭嘴",
            "别说了", "安静", "退出", "再见", "拜拜", "哈哈", "嘿嘿", "hi", "hello", "ok", "stop", "bye"
        ]
        if standaloneShort.contains(core) {
            return .completeFast
        }

        // 3. Trailing mid-sentence connectors, prepositions, or hesitation fillers -> HOLD
        let incompleteSuffixes = [
            "就是说", "比如说", "帮我把", "帮我看", "我想问", "我想让", "我准备", "我觉得", "如果说", "要不然",
            "那个", "就是", "然后", "但是", "不过", "因为", "所以", "如果", "要是", "假如", "虽然", "尽管",
            "而且", "并且", "或者", "还是", "接着", "另外", "还有", "以及", "关于", "比如", "例如", "对于",
            "帮我", "我想", "我要", "我把", "你把", "给我", "让你", "请问", "能不能把", "可不可以把",
            "啊这", "呃", "嗯", "额", "唔", "把", "被", "给", "让", "向", "往", "从", "跟", "和", "与",
            "的", "地", "得"
        ]
        for suf in incompleteSuffixes {
            if core.hasSuffix(suf) {
                return .holdingForContinuation
            }
        }
        let enIncompleteSuffixes = [
            " and", " or", " but", " because", " so", " if", " when", " while", " that", " which",
            " to", " for", " with", " in", " on", " at", " from", " by", " about", " the", " a", " an",
            " um", " uh", " like", " please"
        ]
        for suf in enIncompleteSuffixes {
            if core.hasSuffix(suf) {
                return .holdingForContinuation
            }
        }

        // 4. Very short unfinished 1-2 char fragment -> wait briefly for continuation
        if core.count <= 2 {
            return .holdingForContinuation
        }

        // 5. Explicit sentence/question endings -> crisp commit
        if let lastChar = trimmed.last, "？?！!。.".contains(lastChar) && core.count >= 3 {
            return .completeFast
        }
        let completeFastSuffixes = [
            "对不对", "好不好", "行不行", "是不是", "能不能", "可不可以", "有没有", "要不要",
            "怎么样", "怎么回事", "为什么", "干什么", "是什么", "叫什么", "吃什么", "做什么",
            "几点了", "多少钱", "在哪里", "在哪儿", "是谁", "可以吗", "行吗", "对吗", "好吗",
            "简短点", "展开说说", "只看文字", "详细讲讲"
        ]
        if core.count >= 3 {
            for suf in completeFastSuffixes {
                if core.hasSuffix(suf) {
                    return .completeFast
                }
            }
        }

        return .completeNormal
    }

    /// Tightened endpointing thresholds (replacing old sluggish 2.45s / 4.8s / 7.8s waits)
    /// paired with asynchronous Daemon semantic turn detection (`POST /api/voice/turn-detect`).
    private func shouldSmartEndpointNow(now: Date) -> Bool {
        guard !chatLastTranscriptText.isEmpty else { return false }
        let sinceTextChange = now.timeIntervalSince(chatLastTranscriptChangeAt)
        let sinceSpeechAudio = now.timeIntervalSince(chatLastSpeechAudioAt)

        // Respect user's configured silence scale gently (clamped tight so chat never feels sluggish)
        let userScale = min(1.45, max(0.70, config.sttSilenceTimeoutSec / 2.8))
        let completeness = Self.classifyTurnCompleteness(chatLastTranscriptText)

        var requiredTextQuiet: TimeInterval
        var requiredAudioQuiet: TimeInterval
        var maxSafetyCap: TimeInterval

        switch completeness {
        case .completeFast:
            requiredTextQuiet = 0.62 * userScale
            requiredAudioQuiet = 0.50 * userScale
            maxSafetyCap = 1.15 * userScale
        case .completeNormal:
            requiredTextQuiet = 1.05 * userScale
            requiredAudioQuiet = 0.85 * userScale
            maxSafetyCap = 1.75 * userScale
            if sinceTextChange >= 0.52 {
                triggerSemanticTurnDetectIfNeeded(silenceMs: Int(sinceSpeechAudio * 1000.0))
            }
            if sinceTextChange >= 0.85 && !chatShowingHoldHint {
                chatShowingHoldHint = true
                if isChatModeActive {
                    bubbleController.showVoiceChatStage(.waitMore(transcript: chatLastTranscriptText))
                } else {
                    bubbleController.updateListeningTranscript("\(chatLastTranscriptText)  💭停顿中…")
                }
            }
        case .holdingForContinuation:
            // Give reasonable ~2.15s thinking room (down from 4.8s/7.8s) and consult semantic detector!
            requiredTextQuiet = max(1.85, 2.15 * userScale)
            requiredAudioQuiet = max(1.50, 1.75 * userScale)
            maxSafetyCap = max(2.80, 3.10 * userScale)
            if sinceTextChange >= 0.78 {
                triggerSemanticTurnDetectIfNeeded(silenceMs: Int(sinceSpeechAudio * 1000.0))
            }
            if sinceTextChange >= 0.75 && !chatShowingHoldHint {
                chatShowingHoldHint = true
                if isChatModeActive {
                    bubbleController.showVoiceChatStage(.waitMore(transcript: chatLastTranscriptText))
                } else {
                    bubbleController.updateListeningTranscript("\(chatLastTranscriptText)  💭等你继续说…")
                }
            }
        }

        // Apply semantic turn-detect dynamic wait recommendation when available
        if let semWait = chatTurnDetectRecommendedWaitSec {
            requiredTextQuiet = min(maxSafetyCap, max(0.35, semWait))
            requiredAudioQuiet = min(requiredAudioQuiet, requiredTextQuiet * 0.85)
        }

        return (sinceTextChange >= requiredTextQuiet && sinceSpeechAudio >= requiredAudioQuiet)
            || (sinceTextChange >= maxSafetyCap && sinceSpeechAudio >= 0.75)
            || (sinceTextChange >= maxSafetyCap + 0.60)
    }

    private func triggerSemanticTurnDetectIfNeeded(silenceMs: Int) {
        guard daemonConnected, !chatTurnDetectInFlight else { return }
        let currentText = chatLastTranscriptText
        guard !currentText.isEmpty, currentText != chatTurnDetectLastText else { return }

        chatTurnDetectInFlight = true
        chatTurnDetectLastText = currentText
        let token = chatModeSessionToken
        let isClick = isClickVoiceCapture
        let clickMode = activeVoiceMode
        let pcmSnapshot = voiceRecognizer.snapshotRecentPCM16(maxSeconds: 3.5)

        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { self.chatTurnDetectInFlight = false }

            guard let resp = await self.daemon.detectTurnEnd(
                pcm16Data: pcmSnapshot,
                sampleRate: 16000,
                partialText: currentText,
                silenceMs: max(0, silenceMs),
                timeout: 0.85
            ) else {
                return
            }

            // Ensure transcript hasn't changed while turn-detect was in flight
            guard !Task.isCancelled, self.chatLastTranscriptText == currentText else { return }

            if resp.complete && resp.probability >= 0.65 {
                if isClick, let mode = clickMode, self.isClickVoiceCapture {
                    self.endVoiceCapture(mode: mode, fastAfterSilence: true)
                } else if self.chatModePhase == .listening && self.chatModeSessionToken == token {
                    self.commitCurrentChatUtterance()
                }
            } else if resp.recommendedWaitMs > 0 {
                let recSec = min(2.60, max(0.55, Double(resp.recommendedWaitMs) / 1000.0))
                self.chatTurnDetectRecommendedWaitSec = recSec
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
        if !chatLastTranscriptText.isEmpty {
            if shouldSmartEndpointNow(now: now) {
                commitCurrentChatUtterance()
            }
        } else if now.timeIntervalSince(chatListeningStartedAt) >= STTSilenceTuning.idleWindowSec {
            handleChatIdleWindowExpired()
        }
    }

    private func handleChatIdleWindowExpired() {
        guard chatModePhase == .listening else { return }
        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatTurnDetectTask?.cancel()
        chatTurnDetectTask = nil
        chatTurnDetectInFlight = false
        systemMonitor.isSelfRecordingVoice = false
        voiceRecognizer.cancel(keepDuplexEngineRunning: true)
        bubbleController.endListening()

        chatConsecutiveIdleWindows += 1
        let idleElapsed = Date().timeIntervalSince(chatIdleSince)
        if idleElapsed >= STTSilenceTuning.idleAutoExitTotalSec || chatConsecutiveIdleWindows >= STTSilenceTuning.idleMaxRetries {
            exitChatMode(reason: "好久没听到声音啦，我先退出连续聊天模式省电咯～ 想聊随时按 ⌥⌃Space 叫我✨")
            return
        }
        setChatModePhase(.paused)
        scheduleChatModeResumeListening(delay: 0.30)
    }

    private func commitCurrentChatUtterance() {
        guard chatModePhase == .listening else { return }
        let token = chatModeSessionToken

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
        systemMonitor.isSelfRecordingVoice = false
        setChatModePhase(.thinking)
        bubbleController.showVoiceChatStage(.thinking(hint: "正在收口定稿与精转校对…"))

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let appleDraft = await self.voiceRecognizer.stopAndFinalize(
                fastAfterSilence: true,
                keepDuplexEngineRunning: true
            )
            let wavData = self.voiceRecognizer.lastRecordedWAV
            let wavDur = self.voiceRecognizer.lastRecordedDurationSec
            self.voiceRecognizer.clearRecordedWAV()
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            let outcome = await self.refineTranscriptIfNeeded(
                appleDraft: appleDraft,
                wavData: wavData,
                durationSec: wavDur,
                sessionId: self.chatSpeakerSessionID.isEmpty ? nil : self.chatSpeakerSessionID,
                source: "chat"
            )
            let transcript = outcome.text
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            if outcome.filtered {
                let streak = outcome.rejectedStreak ?? self.chatSpeakerRejectedStreak
                if outcome.filterReason == "speaker_mismatch" && streak >= 3 {
                    let now = Date()
                    if now.timeIntervalSince(self.chatSpeakerRelockHintShownAt) >= 12.0 {
                        self.chatSpeakerRelockHintShownAt = now
                        self.bubbleController.updateSpeakerRelockBanner(
                            text: "已忽略其他声音 · 若需换人请点此重锁说话人"
                        )
                    }
                }
                self.scheduleChatModeResumeListening(delay: 0.18)
                return
            }

            let cleaned = Self.stripPunctuationAndWhitespace(transcript)
            guard !cleaned.isEmpty else {
                self.scheduleChatModeResumeListening(delay: 0.25)
                return
            }

            self.bubbleController.updateSpeakerRelockBanner(text: nil)

            if Self.isChatExitIntent(cleaned) {
                self.petController.setState(.happy, emotion: "happy")
                self.exitChatMode(reason: "好哒，先不聊啦～ 有事随时按 ⌥⌃Space 或点 💬 叫我哦✨")
                return
            }

            self.recordUserTranscript(text: transcript, degraded: outcome.degraded, engine: outcome.engine)
            self.dispatchChatUtterance(transcript, mode: .auto, degraded: outcome.degraded)
        }
    }

    private func dispatchChatUtterance(_ transcript: String, mode: VoiceHotkeyMode, degraded: Bool = false) {
        let token = chatModeSessionToken
        userVoiceReplyGraceUntil = Date().addingTimeInterval(45)
        chatConsecutiveIdleWindows = 0
        chatIdleSince = Date()
        chatAwaitingDaemonTurn = true
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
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
            guard self.chatModeSessionToken == token, self.isChatModeActive, self.chatAwaitingDaemonTurn else { return }

            if self.config.ttsEnabled && !self.isAnyAudioBusy {
                var extraChecks = 0
                while extraChecks < 3 {
                    if let h = await self.daemon.checkHealth() {
                        self.latestHealth = h
                        if h.ttsStatus == "starting" {
                            extraChecks += 1
                            try? await Task.sleep(nanoseconds: 10_000_000_000)
                            guard !Task.isCancelled, self.chatModeSessionToken == token, self.isChatModeActive, self.chatAwaitingDaemonTurn else { return }
                            if self.isAnyAudioBusy { return }
                            continue
                        }
                    }
                    break
                }
            }

            if !self.isAnyAudioBusy {
                self.chatAwaitingDaemonTurn = false
                self.scheduleChatModeResumeListening(delay: 0.30)
            }
        }

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let response = await self.daemon.sendVoiceInput(
                text: transcript,
                mode: mode.rawValue,
                target: "app_sidebar"
            )
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            if let gen = response?.gen, gen > self.activeVoiceTurnGen {
                self.activeVoiceTurnGen = gen
            }

            if response == nil && !self.daemonConnected {
                self.chatAwaitingDaemonTurn = false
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

            if response?.route == "showcase" {
                self.chatAwaitingDaemonTurn = false
                self.chatModeTurnTimeoutTask?.cancel()
                self.setChatModePhase(.paused)
            }
        }
    }

    func maybeResumeChatListeningAfterTurn() {
        guard isChatModeActive, chatAwaitingDaemonTurn, chatDaemonTurnDone else { return }
        guard !isAnyAudioBusy, !isShowcaseActive, activeVoiceMode == nil, !isDictationRecording else { return }

        chatAwaitingDaemonTurn = false
        chatModeTurnTimeoutTask?.cancel()
        chatModeTurnTimeoutTask = nil
        chatIdleSince = Date()

        let delay = chatTurnHadAudio ? 0.32 : 1.15
        scheduleChatModeResumeListening(delay: delay)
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

    func recordUserTranscript(text: String, degraded: Bool, engine: String?) {
        let entry = VoiceTranscriptEntry(
            gen: activeVoiceTurnGen,
            role: "user",
            text: text,
            degraded: degraded,
            engine: engine
        )
        appendTranscriptEntry(entry)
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
        if chatLastTranscriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let latest = voiceRecognizer.latestTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !latest.isEmpty {
                chatLastTranscriptText = latest
            }
        }
        commitCurrentChatUtterance()
    }

    /// Manual fallback control ("Space 继续说"): extends waiting time by +2.5s and holds in amber WaitMore state.
    func extendCurrentChatWait() {
        guard isChatModeActive && chatModePhase == .listening else { return }
        let now = Date()
        chatLastTranscriptChangeAt = now
        chatLastSpeechAudioAt = now
        chatTurnDetectRecommendedWaitSec = 2.6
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

    private static func stripPunctuationAndWhitespace(_ text: String) -> String {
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
            "不聊了", "先不聊了", "别聊了"
        ]
        return keywords.contains { lower.contains($0) }
    }
}
