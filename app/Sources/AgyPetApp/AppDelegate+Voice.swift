import Foundation
import AppKit

@MainActor
extension AppDelegate {
    // MARK: - Audio & Stale-Turn Filtering Helpers

    /// Rejects stale SSE WAV playback from an already-completed or superseded voice turn generation.
    nonisolated static func shouldDropStaleAudioPlay(
        eventGen: Int64?,
        activeVoiceTurnGen: UInt64,
        lastCompletedVoiceTurnGen: UInt64
    ) -> Bool {
        guard let g = eventGen, g > 0 else { return false }
        let gen = UInt64(g)
        if gen <= lastCompletedVoiceTurnGen {
            return true
        }
        if activeVoiceTurnGen > 0 && gen < activeVoiceTurnGen {
            return true
        }
        return false
    }

    func cacheDetailCard(_ card: VoiceDetailCard) {
        if detailCardCache[card.id] == nil {
            detailCardCacheOrder.append(card.id)
        }
        detailCardCache[card.id] = card
        while detailCardCacheOrder.count > Self.maxDetailCardCacheCount {
            let oldest = detailCardCacheOrder.removeFirst()
            detailCardCache.removeValue(forKey: oldest)
        }
    }

    // MARK: - Voice & Audio Wiring (Zero AVAudioEngine During Playback or Idle)

    func wireVoiceCallbacks() {
        audioManager.shouldPollMeters = { [weak self] in
            guard let self = self else { return false }
            return !self.petController.isUsingMetal
        }

        audioManager.onSpeakingChanged = { [weak self] speaking, event in
            guard let self = self else { return }
            self.isAudioSpeaking = speaking
            self.petController.setSpeaking(speaking)
            self.detailCardController.setReadingState(speaking)
            if speaking {
                self.petController.setState(.speaking, emotion: event?.emotion)
                self.statusBarController.updateIcon(state: .speaking, connected: self.daemonConnected)
            } else {
                self.petController.setAudioAmplitude(0.0)
                if self.activeVoiceMode == nil && !self.isDictationRecording {
                    self.petController.setState(self.lastDaemonState)
                }
                self.statusBarController.updateIcon(state: self.lastDaemonState, connected: self.daemonConnected)
            }
            self.syncAppNapPrevention()
        }

        audioManager.onAudioStarted = { [weak self] event in
            guard let self = self else { return }
            if let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                let resolvedKind = (event.kind == "report") ? "report" : "speech"
                self.bubbleController.pushBubble(BubblePayload(
                    id: "audio-\(event.id)",
                    text: text,
                    emotion: event.emotion ?? "neutral",
                    ttlMs: dynamicTTL,
                    kind: resolvedKind,
                    projectName: event.projectName,
                    sessionTitle: event.sessionTitle,
                    agentName: event.agentName,
                    conversationId: event.conversationId
                ), audioID: event.id)
                let turnGen = UInt64(max(0, event.gen ?? 0))
                self.recordAssistantTranscriptChunk(gen: turnGen, text: text, level: nil)
            }
        }

        audioManager.onPlaybackStateChanged = { [weak self] state in
            guard let self = self else { return }
            self.bubbleController.updatePlaybackState(state)
            self.petController.setSpeechActive(state.isActive)
            self.statusBarController.isSpeechActive = state.isActive
            self.statusBarController.isSpeechPaused = state.isPaused
            self.syncAppNapPrevention()
        }

        audioManager.onAmplitudeUpdate = { [weak self] amp in
            self?.petController.setAudioAmplitude(amp)
        }

        // Simplex VoiceRecognizer (destroy-on-stop VoiceAudioController only)
        voiceRecognizer.onPartialTranscript = { [weak self] text in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.setDictationState(.recording(
                    locked: self.hotkeyManager.isDictationLocked,
                    target: self.dictationTarget,
                    draft: text
                ))
                return
            }
            guard self.activeVoiceMode != nil else { return }
            self.bubbleController.updateListeningPartial(text)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                self.clickCaptureSawSpeech = true
                self.clickCaptureLastActivityAt = Date()
            }
        }

        voiceRecognizer.onLevelUpdate = { [weak self] level in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.voiceCapsuleController.updateAudioLevel(level)
                return
            }
            guard self.activeVoiceMode != nil else { return }
            self.bubbleController.updateListeningLevel(level)
        }

        voiceRecognizer.onVADTelemetry = { [weak self] telemetry in
            guard let self = self, self.isClickVoiceCapture, self.activeVoiceMode != nil else { return }
            if telemetry.isSpeech || telemetry.hasDetectedSpeech {
                self.clickCaptureSawSpeech = true
                if telemetry.isSpeech {
                    self.clickCaptureLastActivityAt = Date()
                }
            }
        }

        voiceRecognizer.onError = { [weak self] message in
            guard let self = self else { return }
            if self.isDictationRecording {
                self.isDictationRecording = false
                self.hotkeyManager.resetDictationGestureState()
                self.setDictationState(.error(message))
                self.syncAppNapPrevention()
                return
            }
            self.activeVoiceMode = nil
            self.isClickVoiceCapture = false
            self.clickCaptureSilenceTimer?.invalidate()
            self.clickCaptureSilenceTimer = nil
            self.hotkeyManager.resetActiveMode()
            self.bubbleController.endListening()
            self.petController.setBusyKeepingVisible(false)
            self.petController.setState(self.lastDaemonState)
            self.bubbleController.showBubble(BubblePayload(
                text: message,
                emotion: "worried",
                ttlMs: 5200,
                kind: "status"
            ))
            self.syncAppNapPrevention()
        }

        // Global Hotkeys (⌥Space PTT Q&A, ⌥⇧Space Dispatch, Right-Option Dictation, ⌥⌃Space Realtime entry)
        hotkeyManager.isRecordingActiveProvider = { [weak self] in
            guard let self = self else { return false }
            return self.activeVoiceMode != nil || self.isDictationRecording || self.voiceRecognizer.isListening
        }

        hotkeyManager.isCaptureOverlayActiveProvider = { [weak self] in
            self?.captureCoordinator.isOverlayActive ?? false
        }

        hotkeyManager.onCaptureKeyDown = { [weak self] event in
            self?.captureCoordinator.handleKeyDown(event) ?? false
        }

        captureCoordinator.sendCaptureResult = { [weak self] payload in
            await self?.daemon.sendCaptureResult(payload) ?? 0
        }

        captureCoordinator.extendCaptureDeadline = { [weak self] gen, stage, extendMs in
            await self?.daemon.extendCaptureDeadline(gen: gen, stage: stage, extendMs: extendMs) ?? 0
        }

        captureCoordinator.onImageCommitted = { [weak self] gen, data in
            guard let self = self, gen > 0 else { return }
            self.capturedVisionImagesByGen[gen] = data
            self.capturedVisionImageOrder.removeAll(where: { $0 == gen })
            self.capturedVisionImageOrder.append(gen)
            while self.capturedVisionImageOrder.count > Self.maxVisionImageCacheCount {
                let oldest = self.capturedVisionImageOrder.removeFirst()
                self.capturedVisionImagesByGen.removeValue(forKey: oldest)
            }
        }

        captureCoordinator.showToast = { [weak self] text, dur in
            self?.bubbleController.showToast(text, duration: dur, forceShow: true)
        }

        captureCoordinator.activeTurnGenProvider = { [weak self] in
            self?.activeVoiceTurnGen ?? 0
        }

        captureCoordinator.lastCompletedTurnGenProvider = { [weak self] in
            self?.lastCompletedVoiceTurnGen ?? 0
        }

        hotkeyManager.onPress = { [weak self] mode in
            self?.beginVoiceCapture(mode: mode)
        }

        hotkeyManager.onRelease = { [weak self] mode in
            self?.endVoiceCapture(mode: mode)
        }

        hotkeyManager.onRealtimeVoiceEntry = { [weak self] in
            self?.triggerRealtimeVoiceEntry(source: .hotkey)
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
            }
        }

        wireVoicePanels()
    }

    // MARK: - Stop One-Way TTS Playback (AudioManager only)

    func stopAllSpeech(clearBubbles: Bool) {
        captureCoordinator.cancel(reason: "barge_in", notifyDaemon: false)
        if activeVoiceTurnGen > lastCompletedVoiceTurnGen {
            lastCompletedVoiceTurnGen = activeVoiceTurnGen
        }
        audioManager.bargeIn()
        if clearBubbles {
            bubbleController.clearBubbleStack()
        }
        petController.setSpeaking(false)
        petController.setAudioAmplitude(0.0)
        if activeVoiceMode == nil && !isDictationRecording {
            petController.setState(lastDaemonState)
        }
        syncAppNapPrevention()
    }

    // MARK: - Reserved Future Realtime Voice Entry (⌥⌃Space / Hover Dock / Menu Bar)

    func triggerRealtimeVoiceEntry(source: RealtimeVoiceEntrySource = .unknown) {
        let provider = config.resolvedRealtimeProvider
        VoiceDiagnostics.log("realtime_entry", fields: "source=\(source.rawValue) provider=\(provider.rawValue)")

        if !provider.isConfigured {
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let response: RealtimeVoiceSessionResponse
                if self.daemonConnected, let daemonResp = await self.daemon.requestRealtimeVoiceSession() {
                    response = daemonResp
                } else {
                    response = await self.realtimeVoiceSession.start()
                }
                self.bubbleController.showToast("🎙️ \(response.message)", duration: 4.2, forceShow: true)
            }
            return
        }

        // Future native realtime provider hook (when realtimeVoiceProvider != "none")
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let resp: RealtimeVoiceSessionResponse
            if let daemonResp = await self.daemon.requestRealtimeVoiceSession() {
                resp = daemonResp
            } else {
                resp = await self.realtimeVoiceSession.start()
            }
            self.bubbleController.showToast("🎙️ \(resp.message)", duration: 4.0, forceShow: true)
        }
    }

    // MARK: - Simplex Push-to-Talk Voice Capture (⌥Space / ⌥⇧Space)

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
        captureCoordinator.cancel(reason: "barge_in", notifyDaemon: false)

        stopLocalShowcase()
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil

        // Stop any active one-way TTS playback before opening microphone
        if audioManager.isBusy {
            stopAllSpeech(clearBubbles: false)
        }

        Task {
            await daemon.sendVoiceWarmup()
        }

        voiceCaptureToken &+= 1
        let captureToken = voiceCaptureToken
        activeVoiceMode = mode
        isClickVoiceCapture = isClickToggle
        clickCaptureStartedAt = Date()
        clickCaptureLastActivityAt = clickCaptureStartedAt
        clickCaptureSawSpeech = false

        petController.setBusyKeepingVisible(true)
        petController.setState(.thinking)
        bubbleController.showListening(mode: mode, transcript: "")
        syncAppNapPrevention()

        Task {
            let started = await voiceRecognizer.startListening()
            guard self.voiceCaptureToken == captureToken, self.activeVoiceMode != nil else {
                if started {
                    self.voiceRecognizer.cancel()
                }
                return
            }
            if !started {
                self.activeVoiceMode = nil
                self.isClickVoiceCapture = false
                self.petController.setBusyKeepingVisible(false)
                self.petController.setState(self.lastDaemonState)
                self.syncAppNapPrevention()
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
        clickCaptureSilenceTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isClickVoiceCapture, let mode = self.activeVoiceMode else {
                    self?.clickCaptureSilenceTimer?.invalidate()
                    self?.clickCaptureSilenceTimer = nil
                    return
                }
                let now = Date()
                let quietLimit = max(1.4, min(6.0, self.config.sttSilenceTimeoutSec))
                if self.clickCaptureSawSpeech {
                    if now.timeIntervalSince(self.clickCaptureLastActivityAt) >= quietLimit {
                        self.endVoiceCapture(mode: mode, fastAfterSilence: true)
                    }
                } else if now.timeIntervalSince(self.clickCaptureStartedAt) >= max(6.0, quietLimit + 3.0) {
                    self.endVoiceCapture(mode: mode, fastAfterSilence: true)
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
    }

    nonisolated static func resolveSTTRefinementOutcome(
        sttBackend: String,
        packId: String,
        daemonConnected: Bool,
        appleDraft: String,
        hasValidWAV: Bool,
        durationSec: Double,
        timeoutSec: TimeInterval,
        response: VoiceTranscribeResponse?
    ) -> STTRefinementOutcome {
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
                filterReason: nil
            )
        }

        guard daemonConnected else {
            return STTRefinementOutcome(
                text: draft,
                rawText: appleDraft,
                degraded: true,
                engine: "apple_fallback",
                degradedReason: "本地 Daemon 未连接，已降级为系统离线识别",
                filtered: false,
                filterReason: nil
            )
        }

        guard hasValidWAV, durationSec >= 0.22 else {
            return STTRefinementOutcome(
                text: draft,
                rawText: appleDraft,
                degraded: false,
                engine: "apple",
                degradedReason: nil,
                filtered: false,
                filterReason: nil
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
            if resp.ok && resp.filtered {
                return STTRefinementOutcome(
                    text: "",
                    rawText: "",
                    degraded: false,
                    engine: resp.engine ?? sttBackend,
                    degradedReason: nil,
                    filtered: true,
                    filterReason: resp.filterReason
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
                    filterReason: nil
                )
            }
        }

        return STTRefinementOutcome(
            text: draft,
            rawText: appleDraft,
            degraded: true,
            engine: "apple_fallback",
            degradedReason: reason,
            filtered: false,
            filterReason: nil
        )
    }

    private func resolveSTTRefinementTimeoutSec() -> TimeInterval {
        let sttStatus = (latestHealth?.sttStatus ?? "").lowercased()
        let isColdByHealth = (sttStatus == "sleeping" || sttStatus == "starting")
        let isColdByIdle = Date().timeIntervalSince(lastSTTRefineSuccessAt) > 270.0
        return (isColdByHealth || isColdByIdle) ? 22.0 : 8.0
    }

    private func refineTranscriptIfNeeded(
        appleDraft: String,
        wavData: Data?,
        durationSec: Double,
        source: String = "ptt"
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
                source: source.isEmpty ? nil : source,
                timeout: timeoutSec
            )
        }

        let outcome = Self.resolveSTTRefinementOutcome(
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
            onVoiceDegraded?(true, outcome.degradedReason ?? "本地精转引擎已降级（\(outcome.engine)）")
        } else if shouldCallDaemon {
            if !outcome.filtered && !outcome.text.isEmpty {
                lastSTTRefineSuccessAt = Date()
            }
            onVoiceDegraded?(false, nil)
        }

        return outcome
    }

    func endVoiceCapture(mode: VoiceHotkeyMode, fastAfterSilence: Bool = false) {
        guard activeVoiceMode != nil else { return }
        voiceCaptureToken &+= 1
        let effectiveMode = activeVoiceMode ?? mode
        let wasClick = isClickVoiceCapture
        activeVoiceMode = nil
        hotkeyManager.resetActiveMode()
        isClickVoiceCapture = false
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil

        Task {
            let tailGrace = fastAfterSilence ? 0.0 : VoiceRecognizer.pushToTalkTailGraceSec
            let useLocalRefinement = (self.config.sttBackend != STTBackendMode.apple.rawValue) && self.daemonConnected
            let appleDraft = await voiceRecognizer.stopAndFinalize(
                tailGraceSec: tailGrace,
                fastAfterSilence: fastAfterSilence || useLocalRefinement,
                skipAppleWaitWhenEmpty: useLocalRefinement
            )
            let wavData = voiceRecognizer.lastRecordedWAV
            let wavDur = voiceRecognizer.lastRecordedDurationSec
            voiceRecognizer.clearRecordedWAV()
            let outcome = await self.refineTranscriptIfNeeded(
                appleDraft: appleDraft,
                wavData: wavData,
                durationSec: wavDur,
                source: wasClick ? "click" : "ptt"
            )
            VoiceDiagnostics.log(
                "refine_result",
                fields: "mode=\(wasClick ? "click" : "ptt") engine=\(outcome.engine) degraded=\(outcome.degraded) wavSec=\(String(format: "%.2f", wavDur)) draftLen=\(appleDraft.count) finalLen=\(outcome.text.count)"
            )
            let transcript = outcome.text
            self.bubbleController.endListening()
            self.petController.setBusyKeepingVisible(false)
            self.syncAppNapPrevention()

            if outcome.filtered {
                self.petController.setState(self.lastDaemonState)
                return
            }

            guard !transcript.isEmpty else {
                self.petController.setState(self.lastDaemonState)
                self.bubbleController.showBubble(BubblePayload(
                    text: "刚刚没听清哦~ 请按住 ⌥Space 提问（或按住 ⌥⇧Space 直发任务），并确认已允许麦克风权限",
                    emotion: "worried",
                    ttlMs: 4200,
                    kind: "status"
                ))
                return
            }

            self.recordUserTranscript(text: transcript, degraded: outcome.degraded, engine: outcome.engine)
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
        hotkeyManager.resetActiveMode()
        isClickVoiceCapture = false
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        voiceRecognizer.cancel()
        bubbleController.endListening()
        petController.setBusyKeepingVisible(false)
        petController.setState(lastDaemonState)
        syncAppNapPrevention()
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

        let ctx = dictationInjector.inspectForegroundContext()
        if ctx.isBlockedSensitiveContext {
            let reason = ctx.blockedReason ?? "检测到密码输入框或敏感应用，已自动跳过短输入上屏"
            hotkeyManager.resetDictationGestureState()
            setDictationState(.blocked(reason: reason))
            bubbleController.showToast("🔒 \(reason)", duration: 3.4, forceShow: true)
            return
        }

        if activeVoiceMode != nil {
            cancelVoiceCapture()
        }
        captureCoordinator.cancel(reason: "barge_in", notifyDaemon: false)
        if audioManager.isBusy {
            stopAllSpeech(clearBubbles: false)
        }

        dictationCaptureToken &+= 1
        let captureToken = dictationCaptureToken
        dictationContext = ctx
        dictationTarget = .typeAtCursor
        isDictationRecording = true

        let activePetFrame = (config.petWindowEnabled && !isManuallyHidden)
            ? petController.panel.frame
            : .zero
        voiceCapsuleController.updateAnchor(petFrame: activePetFrame)
        voiceCapsuleController.setBubblePosition(config.bubblePosition)
        voiceCapsuleController.updateForegroundAppHint(ctx.activeAppName)
        setDictationState(.recording(locked: locked, target: dictationTarget, draft: ""))
        syncAppNapPrevention()

        Task {
            await daemon.sendVoiceWarmup()
        }
        Task {
            let started = await voiceRecognizer.startListening()
            guard self.dictationCaptureToken == captureToken, self.isDictationRecording else {
                if started {
                    self.voiceRecognizer.cancel()
                }
                return
            }
            if !started {
                self.isDictationRecording = false
                self.hotkeyManager.resetDictationGestureState()
                self.setDictationState(.error("无法启动麦克风录音"))
                self.syncAppNapPrevention()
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
        hotkeyManager.resetDictationGestureState()
        voiceRecognizer.cancel()
        setDictationState(.cancelled)
        syncAppNapPrevention()
    }

    func endDictationCapture() {
        guard isDictationRecording else { return }
        dictationCaptureToken &+= 1
        isDictationRecording = false
        hotkeyManager.resetDictationGestureState()
        syncAppNapPrevention()

        let target = dictationTarget
        let probedCtx = dictationContext

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let appleDraft = await self.voiceRecognizer.stopAndFinalize(
                tailGraceSec: VoiceRecognizer.pushToTalkTailGraceSec,
                fastAfterSilence: false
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
                    let fallback = await self.refineTranscriptIfNeeded(
                        appleDraft: appleDraft,
                        wavData: wavData,
                        durationSec: wavDur,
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

    @discardableResult
    func undoLastDictation() -> Bool {
        let undone = dictationInjector.undoLastInjection()
        if undone {
            setDictationState(.idle)
            bubbleController.showToast("↩️ 已撤回上次语音上屏", duration: 2.0)
        }
        return undone
    }

    // MARK: - Transcript History Management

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

    // MARK: - Voice Capsule, Detail Card & Transcript Drawer Wiring

    func wireVoicePanels() {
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

        transcriptDrawerController.onResumeUnspokenRequested = { [weak self] _, unspokenText in
            guard let self = self else { return }
            let trimmed = unspokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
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
                let baseImg = self.capturedVisionImagesByGen[card.gen].flatMap { NSImage(data: $0) }
                self.detailCardController.show(card: card, keepPinState: true, baseImage: baseImg)
            } else {
                self.bubbleController.showToast("该轮次的详情卡缓存已过期", duration: 2.0)
            }
        }
        transcriptDrawerController.onVisibilityChanged = { [weak self] visible in
            self?.statusBarController.isTranscriptDrawerVisible = visible
        }

        onDictationStateChanged = { [weak self] state in
            guard let self = self else { return }
            self.voiceCapsuleController.updateState(state, contextApp: self.dictationContext?.activeAppName)
        }

        onVoiceDetailCardReceived = { [weak self] card in
            guard let self = self else { return }
            self.cacheDetailCard(card)
            self.detailCardController.updateAnchor(petFrame: self.petController.panel.frame)
            let baseImg = self.capturedVisionImagesByGen[card.gen].flatMap { NSImage(data: $0) }
            self.detailCardController.show(card: card, baseImage: baseImg)
        }

        onVoiceTranscriptUpdated = { [weak self] entries in
            guard let self = self else { return }
            self.transcriptDrawerController.updateEntries(entries)
            let userCount = entries.filter { $0.role == "user" }.count
            self.statusBarController.voiceTranscriptTurnCount = max(userCount, entries.count > 0 ? 1 : 0)
        }

        onVoiceDegraded = { [weak self] degraded, reason in
            guard let self = self else { return }
            if degraded, let msg = reason, !msg.isEmpty, !self.bubbleController.isListening {
                self.bubbleController.showToast("⚠️ \(msg)", duration: 3.2, forceShow: true)
            }
        }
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
}
