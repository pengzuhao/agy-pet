import Foundation
import AppKit

@MainActor
extension AppDelegate {
    func wireVoiceCallbacks() {
        audioManager.shouldPollMeters = { [weak self] in
            return self?.petController.needsAudioAmplitudeMetering ?? false
        }

        // Audio playback -> Pet speaking state, bubble sync & real-time lip-sync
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
            }
        }

        audioManager.onPlaybackStateChanged = { [weak self] state in
            guard let self = self else { return }
            self.bubbleController.updatePlaybackState(state)
            self.statusBarController.isSpeechActive = state.isActive
            self.statusBarController.isSpeechPaused = state.isPaused
            self.petController.setSpeechActive(state.isActive)
        }

        audioManager.onSpeakingChanged = { [weak self] speaking, event in
            guard let self = self else { return }
            self.isAudioSpeaking = speaking
            self.systemMonitor.isSelfPlayingAudio = speaking
            if speaking {
                self.petController.setState(.speaking, emotion: event?.emotion)
                self.statusBarController.updateIcon(state: .speaking, connected: self.daemonConnected)
                if self.isChatModeActive && self.chatAwaitingDaemonTurn {
                    self.setChatModePhase(.speaking)
                }
            } else {
                self.petController.setState(self.lastDaemonState)
                self.statusBarController.updateIcon(state: self.lastDaemonState, connected: self.daemonConnected)
                self.maybeResumeChatListeningAfterTurn()
            }
        }

        audioManager.onAmplitudeUpdate = { [weak self] amp in
            self?.petController.setSpeakingAmplitude(amp)
        }

        // Voice Recognizer live partial & audio level
        voiceRecognizer.onPartialTranscript = { [weak self] text in
            guard let self = self else { return }
            self.chatShowingHoldHint = false
            self.bubbleController.updateListeningTranscript(text)
            if (self.chatModePhase == .listening || self.isClickVoiceCapture) && text != self.chatLastTranscriptText {
                let now = Date()
                self.chatLastTranscriptText = text
                self.chatLastTranscriptChangeAt = now
                if self.chatLastSpeechAudioAt < now {
                    self.chatLastSpeechAudioAt = now
                }
                self.chatIdleSince = now
                self.chatConsecutiveIdleWindows = 0
            }
        }

        voiceRecognizer.onLevelUpdate = { [weak self] level in
            guard let self = self else { return }
            self.bubbleController.updateListeningLevel(level)
            guard self.chatModePhase == .listening || self.isClickVoiceCapture else { return }
            let dynThresh = max(
                STTSilenceTuning.minSpeechThreshold,
                min(STTSilenceTuning.maxSpeechThreshold, self.ambientNoiseFloorRMS * 2.35 + 0.035)
            )
            if level >= dynThresh {
                self.chatLastSpeechAudioAt = Date()
                // Very gentle upward drift cap so sustained talking never inflates background noise floor
                self.ambientNoiseFloorRMS = min(0.06, self.ambientNoiseFloorRMS * 0.995 + level * 0.005)
            } else {
                // Fast downward adaptation to room quiet floor
                self.ambientNoiseFloorRMS = max(0.005, self.ambientNoiseFloorRMS * 0.90 + level * 0.10)
            }
        }

        voiceRecognizer.onSessionEnded = { [weak self] hadText in
            guard let self = self else { return }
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
            self.systemMonitor.isSelfRecordingVoice = false
            if self.isChatModeActive {
                self.exitChatMode(reason: nil)
            }
            self.bubbleController.endListening()
            self.petController.setBusyKeepingVisible(false)
            self.bubbleController.showBubble(BubblePayload(text: msg, emotion: "worried", ttlMs: 4200, kind: "error"))
        }

        // Global Hotkeys (⌥Space / ⌥⇧Space / ⌥⌃Space) — hold-to-talk
        hotkeyManager.onPress = { [weak self] mode in
            self?.beginVoiceCapture(mode: mode, isClickToggle: false)
        }

        hotkeyManager.onRelease = { [weak self] mode in
            self?.endVoiceCapture(mode: mode)
        }

        hotkeyManager.onToggleChatMode = { [weak self] in
            self?.toggleChatMode()
        }
    }

    // MARK: - Voice Capture & Hard Barge-in

    func stopAllSpeech(clearBubbles: Bool) {
        audioManager.bargeIn()
        Task { await daemon.sendBargeIn() }
        if clearBubbles {
            bubbleController.clearBubbleStack()
        }
        if isChatModeActive && chatAwaitingDaemonTurn {
            chatAwaitingDaemonTurn = false
            chatDaemonTurnDone = false
            chatModeTurnTimeoutTask?.cancel()
            scheduleChatModeResumeListening(delay: 0.45)
        }
    }

    func beginVoiceCapture(mode: VoiceHotkeyMode, isClickToggle: Bool = false) {
        if !config.sttEnabled {
            bubbleController.showToast("🎙️ 语音识别（STT）已关闭，请在运行模式或设置中心开启后再说话", duration: 3.4, forceShow: true)
            return
        }
        if !config.companionEnabled {
            bubbleController.showToast("🤖 AI 伴侣引擎已关闭，请在运行模式或设置中心开启后再语音对话", duration: 3.4, forceShow: true)
            return
        }
        // Hard Barge-in: immediately silence current audio & notify daemon + pre-warm Gemini/MLX TTS!
        stopLocalShowcase()
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        if isChatModeActive {
            chatModeSilenceTimer?.invalidate()
            chatModeSilenceTimer = nil
            chatModeResumeTask?.cancel()
            chatModeTurnTimeoutTask?.cancel()
            chatAwaitingDaemonTurn = false
            chatDaemonTurnDone = false
            if chatModePhase == .listening {
                voiceRecognizer.cancel()
            }
            setChatModePhase(.paused)
        }
        audioManager.bargeIn()
        Task {
            await daemon.sendBargeIn()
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
            let started = await voiceRecognizer.startListening()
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

    /// Refines the Apple SFSpeechRecognizer draft with local MLX Qwen3-ASR / SenseVoice
    /// when configured and daemon is connected; seamlessly falls back to the Apple draft on timeout/error.
    private func refineTranscriptIfNeeded(appleDraft: String, wavData: Data?, durationSec: Double) async -> String {
        let draft = AppConfig.applySTTCorrections(
            appleDraft.trimmingCharacters(in: .whitespacesAndNewlines),
            activePackId: config.packId
        )
        guard config.sttBackend != STTBackendMode.apple.rawValue,
              daemonConnected,
              let wav = wavData,
              durationSec >= 0.25 else {
            return draft
        }

        let hint = draft.isEmpty ? "✨ 正在本地高精度识别…" : "\(draft)  ✨ 本地精转校对中…"
        bubbleController.updateListeningTranscript(hint)

        let hotwords = AppConfig.effectiveSTTHotwords(config.sttHotwords, activePack: activePack)
        if let resp = await daemon.transcribeAudio(
            wavData: wav,
            backend: config.sttBackend,
            hotwords: hotwords,
            language: "auto",
            timeout: 8.0
        ) {
            let refined = AppConfig.applySTTCorrections(
                resp.text.trimmingCharacters(in: .whitespacesAndNewlines),
                activePackId: config.packId
            )
            if resp.ok && !refined.isEmpty {
                return refined
            }
        }
        return draft
    }

    func endVoiceCapture(mode: VoiceHotkeyMode, fastAfterSilence: Bool = false) {
        guard activeVoiceMode != nil else { return }
        let effectiveMode = activeVoiceMode ?? mode
        activeVoiceMode = nil
        hotkeyManager.resetActiveMode()
        isClickVoiceCapture = false
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        systemMonitor.isSelfRecordingVoice = false

        Task {
            let tailGrace = fastAfterSilence ? 0.0 : VoiceRecognizer.pushToTalkTailGraceSec
            let useLocalRefinement = (self.config.sttBackend != STTBackendMode.apple.rawValue) && self.daemonConnected
            let appleDraft = await voiceRecognizer.stopAndFinalize(
                tailGraceSec: tailGrace,
                fastAfterSilence: fastAfterSilence || useLocalRefinement
            )
            let wavData = voiceRecognizer.lastRecordedWAV
            let wavDur = voiceRecognizer.lastRecordedDurationSec
            voiceRecognizer.clearRecordedWAV()
            let transcript = await self.refineTranscriptIfNeeded(
                appleDraft: appleDraft,
                wavData: wavData,
                durationSec: wavDur
            )
            self.bubbleController.endListening()
            self.petController.setBusyKeepingVisible(self.isChatModeActive)

            guard !transcript.isEmpty else {
                self.petController.setState(self.lastDaemonState)
                if self.isChatModeActive {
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

            if self.isChatModeActive {
                self.dispatchChatUtterance(transcript, mode: effectiveMode)
                return
            }

            self.userVoiceReplyGraceUntil = Date().addingTimeInterval(45)
            self.petController.setState(.thinking)
            let prefix = effectiveMode == .dispatch ? "🚀 已派发：" : "💬 "
            self.bubbleController.showBubble(BubblePayload(
                text: "\(prefix)\(transcript)",
                emotion: "neutral",
                ttlMs: 3600,
                kind: "voice_echo"
            ))

            let response = await self.daemon.sendVoiceInput(
                text: transcript,
                mode: effectiveMode.rawValue,
                target: "app_sidebar"
            )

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
        activeVoiceMode = nil
        hotkeyManager.resetActiveMode()
        isClickVoiceCapture = false
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        systemMonitor.isSelfRecordingVoice = false
        voiceRecognizer.cancel()
        bubbleController.endListening()
        petController.setBusyKeepingVisible(isChatModeActive)
        petController.setState(lastDaemonState)
    }

    // MARK: - Continuous Hands-Free Chat Mode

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
        audioManager.bargeIn()
        Task { await daemon.sendBargeIn() }

        chatModeSessionToken &+= 1
        chatConsecutiveIdleWindows = 0
        chatIdleSince = Date()
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
        chatModeResumeTask?.cancel()
        chatModeTurnTimeoutTask?.cancel()

        setChatModePhase(.listening)
        startChatModeListening()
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
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        chatTurnHadAudio = false
        chatConsecutiveIdleWindows = 0
        chatLastTranscriptText = ""

        if voiceRecognizer.isListening && activeVoiceMode == nil {
            voiceRecognizer.cancel()
            bubbleController.endListening()
        }
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil)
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
        chatAwaitingDaemonTurn = false
        chatDaemonTurnDone = false
        if voiceRecognizer.isListening && activeVoiceMode == nil {
            voiceRecognizer.cancel()
            bubbleController.endListening()
        }
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil)
        if isChatModeActive {
            setChatModePhase(.paused)
        }
    }

    func setChatModePhase(_ phase: ChatModePhase) {
        chatModePhase = phase
        statusBarController.isChatModeActive = (phase != .off)
        petController.setChatModeState(phase)
    }

    private func startChatModeListening() {
        guard isChatModeActive, activeVoiceMode == nil, !isShowcaseActive else { return }
        let token = chatModeSessionToken

        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatModeResumeTask?.cancel()
        chatModeResumeTask = nil
        chatLastTranscriptText = ""
        chatShowingHoldHint = false
        chatListeningStartedAt = Date()
        chatLastTranscriptChangeAt = .distantPast
        chatLastSpeechAudioAt = .distantPast

        setChatModePhase(.listening)
        systemMonitor.isSelfRecordingVoice = true
        petController.setState(.thinking)
        bubbleController.showListening(mode: .auto, transcript: "", chatMode: true)
        Task { await daemon.sendVoiceWarmup() }

        Task { @MainActor [weak self] in
            guard let self = self, self.chatModeSessionToken == token, self.chatModePhase == .listening else { return }
            let started = await self.voiceRecognizer.startListening()
            guard self.chatModeSessionToken == token, self.chatModePhase == .listening else {
                if started && self.activeVoiceMode == nil {
                    self.voiceRecognizer.cancel()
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

    /// Classifies live partial Chinese/English speech transcript into 3 turn-taking states so:
    /// - Complete questions/sentences commit crisply in ~0.92s (no 3-4s awkward stare!)
    /// - Mid-thought pauses ("我想问一下那个…", "如果把…", "但是，") hold open up to ~4.6s without cutting the user off!
    private static func classifyTurnCompleteness(_ rawText: String) -> TurnCompleteness {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .holdingForContinuation }

        // 1. Trailing mid-sentence punctuation -> user is clearly pausing mid-thought
        if let lastChar = trimmed.last, "，,、…：:;；—-".contains(lastChar) {
            return .holdingForContinuation
        }

        let core = stripPunctuationAndWhitespace(trimmed).lowercased()
        guard !core.isEmpty else { return .holdingForContinuation }

        // 2. Standalone complete short commands / greetings (1-3 chars that ARE complete utterances!)
        let standaloneShort: Set<String> = [
            "你好", "您好", "嗨", "哈喽", "在吗", "在不在", "早", "早安", "晚安", "午安",
            "谢谢", "多谢", "好的", "好哒", "行", "可以", "没问题", "停", "停下", "闭嘴",
            "别说了", "安静", "退出", "再见", "拜拜", "哈哈", "嘿嘿", "hi", "hello", "ok", "stop", "bye"
        ]
        if standaloneShort.contains(core) {
            return .completeFast
        }

        // 3. Trailing mid-sentence connectors, prepositions, auxiliary verbs, or hesitation fillers -> HOLD!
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

        // 4. Very short unfinished 1-3 char fragment ("我", "处理", "这个", "有问题") -> wait for rest of thought
        if core.count <= 3 {
            return .holdingForContinuation
        }

        // 5. Explicit question punctuation or genuinely closed question endings -> crisp commit
        // NOTE: Do NOT include loose clause-pause particles ("吧/啊/呀/呢/哦/啦") here because Mandarin
        // speakers routinely pause briefly after "帮我处理这个问题吧…" or "有问题啊…" before continuing!
        if let lastChar = trimmed.last, "？?".contains(lastChar) && core.count >= 4 {
            return .completeFast
        }
        let completeFastSuffixes = [
            "对不对", "好不好", "行不行", "是不是", "能不能", "可不可以", "有没有", "要不要",
            "怎么样", "怎么回事", "为什么", "干什么", "是什么", "叫什么", "吃什么", "做什么",
            "几点了", "多少钱", "在哪里", "在哪儿", "是谁", "可以吗", "行吗", "对吗", "好吗"
        ]
        if core.count >= 5 {
            for suf in completeFastSuffixes {
                if core.hasSuffix(suf) {
                    return .completeFast
                }
            }
        }

        return .completeNormal
    }

    private func shouldSmartEndpointNow(now: Date) -> Bool {
        guard !chatLastTranscriptText.isEmpty else { return false }
        let sinceTextChange = now.timeIntervalSince(chatLastTranscriptChangeAt)
        let sinceSpeechAudio = now.timeIntervalSince(chatLastSpeechAudioAt)

        // Respect user's configured `sttSilenceTimeoutSec` (default 2.8s -> scale 1.0) without premature 0.88s cutoffs.
        let userScale = min(2.2, max(0.65, config.sttSilenceTimeoutSec / 2.8))
        let completeness = Self.classifyTurnCompleteness(chatLastTranscriptText)

        let requiredTextQuiet: TimeInterval
        let requiredAudioQuiet: TimeInterval
        let maxSafetyCap: TimeInterval

        switch completeness {
        case .completeFast:
            requiredTextQuiet = 1.65 * userScale
            requiredAudioQuiet = 1.35 * userScale
            maxSafetyCap = 2.65 * userScale
        case .completeNormal:
            requiredTextQuiet = 2.45 * userScale
            requiredAudioQuiet = 2.00 * userScale
            maxSafetyCap = 3.60 * userScale
            if sinceTextChange >= 1.35 && !chatShowingHoldHint {
                chatShowingHoldHint = true
                bubbleController.updateListeningTranscript("\(chatLastTranscriptText)  💭停顿中，说完自动发送…")
            }
        case .holdingForContinuation:
            // User paused mid-sentence ("处理…", "我想问一下那个…", "如果…") — give generous ~4.8s thinking room!
            requiredTextQuiet = max(4.5, 4.8 * userScale)
            requiredAudioQuiet = max(3.6, 3.8 * userScale)
            maxSafetyCap = max(6.0, 6.2 * userScale)
            if sinceTextChange >= 1.1 && !chatShowingHoldHint {
                chatShowingHoldHint = true
                bubbleController.updateListeningTranscript("\(chatLastTranscriptText)  💭等你继续说…")
            }
        }

        // Hard text-quiet safety fallback guarantees continuous room/fan noise never blocks endpoint commit indefinitely.
        return (sinceTextChange >= requiredTextQuiet && sinceSpeechAudio >= requiredAudioQuiet)
            || (sinceTextChange >= maxSafetyCap && sinceSpeechAudio >= 1.1)
            || (sinceTextChange >= maxSafetyCap + 1.6)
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
        systemMonitor.isSelfRecordingVoice = false
        voiceRecognizer.cancel()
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
        systemMonitor.isSelfRecordingVoice = false
        setChatModePhase(.thinking)

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let appleDraft = await self.voiceRecognizer.stopAndFinalize(fastAfterSilence: true)
            let wavData = self.voiceRecognizer.lastRecordedWAV
            let wavDur = self.voiceRecognizer.lastRecordedDurationSec
            self.voiceRecognizer.clearRecordedWAV()
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            let transcript = await self.refineTranscriptIfNeeded(
                appleDraft: appleDraft,
                wavData: wavData,
                durationSec: wavDur
            )
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }

            self.bubbleController.endListening()

            let cleaned = Self.stripPunctuationAndWhitespace(transcript)
            guard !cleaned.isEmpty else {
                self.scheduleChatModeResumeListening(delay: 0.30)
                return
            }

            if Self.isChatExitIntent(cleaned) {
                self.petController.setState(.happy, emotion: "happy")
                self.exitChatMode(reason: "好哒，先不聊啦～ 有事随时按 ⌥⌃Space 或点 💬 叫我哦✨")
                return
            }

            self.dispatchChatUtterance(transcript, mode: .auto)
        }
    }

    private func dispatchChatUtterance(_ transcript: String, mode: VoiceHotkeyMode) {
        let token = chatModeSessionToken
        userVoiceReplyGraceUntil = Date().addingTimeInterval(45)
        chatConsecutiveIdleWindows = 0
        chatIdleSince = Date()
        chatAwaitingDaemonTurn = true
        chatDaemonTurnDone = false
        chatTurnHadAudio = false

        setChatModePhase(.thinking)
        petController.setState(.thinking)
        let prefix = mode == .dispatch ? "🚀 已派发：" : "💬 "
        bubbleController.showBubble(BubblePayload(
            text: "\(prefix)\(transcript)",
            emotion: "neutral",
            ttlMs: 3600,
            kind: "voice_echo"
        ))

        chatModeTurnTimeoutTask?.cancel()
        let initialTimeoutSec: TimeInterval = (config.ttsEnabled && (latestHealth?.ttsStatus == "starting" || latestHealth?.ttsStatus == "sleeping")) ? 45.0 : 25.0
        chatModeTurnTimeoutTask = Task { @MainActor [weak self] in
            let firstWaitNs = UInt64(initialTimeoutSec * 1_000_000_000)
            try? await Task.sleep(nanoseconds: firstWaitNs)
            guard !Task.isCancelled, let self = self else { return }
            guard self.chatModeSessionToken == token, self.isChatModeActive, self.chatAwaitingDaemonTurn else { return }

            // Cold-start protection: if TTS engine is still "starting", wait extra grace so we never reopen mic mid-TTS and cause echo feedback!
            if self.config.ttsEnabled && !self.audioManager.isBusy {
                var extraChecks = 0
                while extraChecks < 3 {
                    if let h = await self.daemon.checkHealth() {
                        self.latestHealth = h
                        if h.ttsStatus == "starting" {
                            extraChecks += 1
                            try? await Task.sleep(nanoseconds: 10_000_000_000)
                            guard !Task.isCancelled, self.chatModeSessionToken == token, self.isChatModeActive, self.chatAwaitingDaemonTurn else { return }
                            if self.audioManager.isBusy { return }
                            continue
                        }
                    }
                    break
                }
            }

            if !self.audioManager.isBusy {
                self.chatAwaitingDaemonTurn = false
                self.scheduleChatModeResumeListening(delay: 0.35)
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
        guard !audioManager.isBusy, !isShowcaseActive, activeVoiceMode == nil else { return }

        chatAwaitingDaemonTurn = false
        chatModeTurnTimeoutTask?.cancel()
        chatModeTurnTimeoutTask = nil
        chatIdleSince = Date()

        let delay = chatTurnHadAudio ? 0.42 : 1.65
        scheduleChatModeResumeListening(delay: delay)
    }

    func scheduleChatModeResumeListening(delay: TimeInterval) {
        guard isChatModeActive, activeVoiceMode == nil, !isShowcaseActive else { return }
        let token = chatModeSessionToken
        chatModeResumeTask?.cancel()
        chatModeResumeTask = Task { @MainActor [weak self] in
            let ns = UInt64(max(0.05, delay) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self = self else { return }
            guard self.chatModeSessionToken == token, self.isChatModeActive else { return }
            guard self.activeVoiceMode == nil, !self.isShowcaseActive, !self.audioManager.isBusy else { return }
            self.startChatModeListening()
        }
    }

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
