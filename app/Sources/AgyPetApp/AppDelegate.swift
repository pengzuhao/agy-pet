import Foundation
import AppKit
import OSLog

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let daemon = DaemonClient()
    private lazy var audioManager = AudioManager(daemon: daemon)
    private let voiceRecognizer = VoiceRecognizer(localeIdentifier: "zh-CN")
    private let hotkeyManager = HotkeyManager()
    private let appWatcher = AppWatcher()
    private let systemMonitor = SystemMonitor()

    private let petController = PetPanelController()
    private let bubbleController = BubblePanelController()
    private let settingsController = SettingsWindowController()
    private let statusBarController = StatusBarController()
    private let approvalLog = Logger(subsystem: "com.agypet.app", category: "approval")

    private var config: AppConfig = .default
    private var personas: [PersonaPreset] = PersonaPreset.defaults
    private var voices: [VoicePreset] = VoicePreset.defaults
    private var packs: [PackInfo] = PackInfo.defaults
    private var latestQuota: QuotaData?
    private var latestHealth: HealthResponse?
    private var daemonConnected = false

    private var lastDaemonState: PetState = .idle
    private var lastDisplayedBubbleID: String?
    private var isAudioSpeaking = false
    private var activeVoiceMode: VoiceHotkeyMode?
    private var isClickVoiceCapture = false
    private var clickCaptureSilenceTimer: Timer?
    private var userVoiceReplyGraceUntil: Date = .distantPast
    private var isManuallyHidden = false
    private var isAutoHidden = false
    private var isDaemonShowcaseActive = false
    private var localShowcaseTask: Task<Void, Never>?
    private var isShowcaseActive: Bool { isDaemonShowcaseActive || localShowcaseTask != nil }

    // Continuous Hands-Free Chat Mode & Smart Semantic + Prosodic Endpointing
    private enum STTSilenceTuning {
        /// Base fallback normalized RMS threshold; dynamically adapted via `ambientNoiseFloorRMS`.
        static let minSpeechThreshold: Double = 0.055
        static let maxSpeechThreshold: Double = 0.20
        static let pollIntervalSec: TimeInterval = 0.10
        static let idleWindowSec: TimeInterval = 45.0
        static let idleAutoExitTotalSec: TimeInterval = 90.0
        static let idleMaxRetries: Int = 6
    }

    private enum TurnCompleteness {
        case completeFast          // Explicit question / sentence-final particle (~0.92s silence)
        case completeNormal        // Complete declarative phrase (~1.45s silence)
        case holdingForContinuation // Mid-thought pause / connector / filler / fragment (~4.6s grace)
    }

    private var ambientNoiseFloorRMS: Double = 0.015
    private var chatShowingHoldHint: Bool = false

    private var chatModePhase: ChatModePhase = .off
    private var isChatModeActive: Bool { chatModePhase != .off }
    private var chatModeSessionToken: UInt64 = 0
    private var chatModeSilenceTimer: Timer?
    private var chatModeResumeTask: Task<Void, Never>?
    private var chatModeTurnTimeoutTask: Task<Void, Never>?
    private var chatListeningStartedAt: Date = .distantPast
    private var chatIdleSince: Date = .distantPast
    private var chatLastTranscriptText: String = ""
    private var chatLastTranscriptChangeAt: Date = .distantPast
    private var chatLastSpeechAudioAt: Date = .distantPast
    private var chatConsecutiveIdleWindows: Int = 0
    private var chatAwaitingDaemonTurn: Bool = false
    private var chatDaemonTurnDone: Bool = false
    private var chatTurnHadAudio: Bool = false
    private var pendingControlApprovalIDs: Set<String> = []
    private var resolvedApprovalIDs: Set<String> = []
    private var resolvedApprovalOrder: [String] = []

    private func markApprovalResolved(_ requestId: String) {
        guard !requestId.isEmpty, resolvedApprovalIDs.insert(requestId).inserted else { return }
        resolvedApprovalOrder.append(requestId)
        if resolvedApprovalOrder.count > 64 {
            let dropped = resolvedApprovalOrder.removeFirst()
            resolvedApprovalIDs.remove(dropped)
        }
    }

    private var activePack: PackInfo? {
        packs.first(where: { $0.id == config.packId })
            ?? PackInfo.defaults.first(where: { $0.id == config.packId })
    }

    private var activeSelfName: String {
        activePack?.resolvedSelfName ?? "桌面伴侣"
    }

    /// True while external mic/camera or meeting app triggers Plan B quiet DND mode.
    private var isQuietMeetingActive: Bool {
        config.systemMonitorEnabled && config.monitorSceneEnabled && systemMonitor.metrics.inMeeting
    }

    private func syncActivePackIdentity() {
        let pack = activePack
        let selfName = pack?.resolvedSelfName ?? "桌面伴侣"
        bubbleController.setCharacterIdentity(selfName: selfName, emoji: pack?.emoji)
        petController.setPackMeta(selfName: selfName, idleThoughts: pack?.idleThoughts)
    }

    private var scaleDebounceTask: Task<Void, Never>?
    private var bubbleScaleDebounceTask: Task<Void, Never>?
    private var previewMoodResetTask: Task<Void, Never>?
    private var quotaHoverOpenTimer: Timer?
    private var lastQuotaRefreshAt: Date?
    private var latestConfigPatchSeq: UInt64 = 0
    private var inFlightConfigPatches: Int = 0
    private var lastLocalConfigPatchAt: Date = .distantPast
    private var lastReplacedPackId: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        wireControllers()
        applyConfigLocally(config, updatePack: true)
        petController.show()

        hotkeyManager.register()
        appWatcher.start()
        systemMonitor.start()

        Task {
            await bootstrapDaemonConnection()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        quotaHoverOpenTimer?.invalidate()
        quotaHoverOpenTimer = nil
        chatModeSilenceTimer?.invalidate()
        chatModeSilenceTimer = nil
        clickCaptureSilenceTimer?.invalidate()
        clickCaptureSilenceTimer = nil
        chatModeResumeTask?.cancel()
        chatModeTurnTimeoutTask?.cancel()
        packSwitchFallbackTask?.cancel()
        packSwitchSpeechTask?.cancel()
        bubbleController.hidePanel()
        petController.stopMouseTracking()
        stopLocalShowcase()
        hotkeyManager.unregister()
        appWatcher.stop()
        systemMonitor.stop()
        previewMoodResetTask?.cancel()
        voiceRecognizer.cancel()
        audioManager.bargeIn()
        daemon.stop()
    }

    // MARK: - Wiring

    private func wireControllers() {
        // Pet -> Bubble anchor & interactions
        petController.onFrameChanged = { [weak self] frame in
            guard let self = self else { return }
            self.bubbleController.updateAnchor(petFrame: frame, bubbleOffsetY: self.petController.bubbleOffsetY)
        }

        petController.onScaleChangedByGesture = { [weak self] newScale in
            guard let self = self else { return }
            let clamped = ScalePreset.clamp(newScale)
            self.config.scale = clamped
            var patch: [String: Any] = ["scale": clamped]
            if self.config.bubbleScaleLinked {
                let bClamped = ScalePreset.clampBubble(clamped)
                self.config.bubbleScale = bClamped
                self.bubbleController.setBubbleScale(bClamped)
                patch["bubbleScale"] = bClamped
            }
            self.statusBarController.currentConfig = self.config
            self.settingsController.updateConfig(self.config)
            let suffix = self.config.bubbleScaleLinked ? "（气泡等比例联动）" : ""
            self.bubbleController.showToast("✦ 人物尺寸 \(Int((clamped * 100).rounded()))%\(suffix)", duration: 1.2)
            self.debounceScalePatch(patch)
        }

        petController.onInteract = { [weak self] action, count in
            guard let self = self else { return }
            self.stopLocalShowcase()
            Task {
                await self.daemon.sendInteract(action: action, count: count)
                if !self.daemonConnected {
                    self.showOfflineInteractionFeedback(action: action, count: count)
                }
            }
        }

        petController.onVoicePress = { [weak self] mode in
            self?.beginVoiceCapture(mode: mode)
        }

        petController.onVoiceRelease = { [weak self] mode in
            self?.endVoiceCapture(mode: mode)
        }

        petController.onToggleChatModeRequested = { [weak self] in
            self?.toggleChatMode()
        }

        petController.onQuickQuotaRequested = { [weak self] in
            guard let self = self else { return }
            self.quotaHoverOpenTimer?.invalidate()
            self.quotaHoverOpenTimer = nil
            if self.bubbleController.isShowingQuota && self.bubbleController.isQuotaPinned {
                self.bubbleController.hidePanel()
            } else {
                self.triggerShowQuota(forceRefresh: true, pinned: true)
            }
        }

        petController.onQuotaHoverChanged = { [weak self] hovering in
            guard let self = self else { return }
            self.bubbleController.setQuotaTriggerHovering(hovering)
            self.quotaHoverOpenTimer?.invalidate()
            self.quotaHoverOpenTimer = nil

            if hovering && !self.bubbleController.isShowingQuota {
                self.quotaHoverOpenTimer = Timer.scheduledTimer(withTimeInterval: 0.11, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        if self.petController.isHoveringQuotaButton && !self.bubbleController.isShowingQuota {
                            self.triggerShowQuota(forceRefresh: false, pinned: false)
                        }
                    }
                }
            }
        }

        petController.onPetHoverChanged = { [weak self] hovering in
            self?.bubbleController.setPetPanelHovering(hovering)
        }

        petController.onEdgeDockedChanged = { [weak self] docked in
            self?.bubbleController.setEdgeDockedSpeechMuted(docked)
        }
        bubbleController.setEdgeDockedSpeechMuted(petController.dockedEdge != .none)

        petController.onOpenSettingsRequested = { [weak self] in
            self?.openSettingsWindow()
        }

        petController.onStopSpeechRequested = { [weak self] in
            self?.stopAllSpeech(clearBubbles: false)
        }

        petController.onSystemMonitorRequested = { [weak self] in
            self?.triggerShowSystemMonitor(forceRefresh: true)
        }

        petController.onOpenMoreMenuRequested = { [weak self] in
            self?.petController.popMoreContextMenu()
        }

        petController.onAckTasksRequested = { [weak self] in
            Task { await self?.daemon.ackCompletedTasks() }
        }

        petController.onAutonomousThought = { [weak self] icon, text, durationMs in
            guard let self = self else { return }
            guard !self.isChatModeActive,
                  !self.audioManager.playbackState.isActive,
                  !self.bubbleController.isShowingQuota,
                  !self.bubbleController.isShowingSystem else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let payload = BubblePayload(
                text: "\(icon) \(trimmed)",
                emotion: "neutral",
                ttlMs: max(3600, min(6500, durationMs)),
                kind: "thought"
            )
            self.bubbleController.pushBubble(payload, replaceStack: true)
        }

        petController.onPackTransitionEvent = { [weak self] phase, _, switchId in
            self?.handlePackTransitionEvent(phase: phase, switchId: switchId)
        }

        petController.onContextMenuRequested = { [weak self] _ in
            return self?.statusBarController.buildContextMenu()
        }

        // Bubble actions
        bubbleController.onApprovalDecision = { [weak self] requestId, decision in
            guard let self = self else { return }
            Task {
                if requestId.hasPrefix("preview-") {
                    let msg = decision == "allow" ? "已允许（预览模式）✨" : (decision == "deny" ? "已拒绝（预览模式）🛡️" : "已交回 IDE 处理")
                    self.petController.setState(decision == "allow" ? .happy : .idle)
                    self.bubbleController.showBubble(BubblePayload(text: msg, emotion: decision == "allow" ? "happy" : "neutral", ttlMs: 2800))
                    return
                }
                self.markApprovalResolved(requestId)
                let ok = await self.daemon.resolveApproval(requestId: requestId, decision: decision)
                self.approvalLog.notice("approval decision submitted: req=\(requestId, privacy: .public) decision=\(decision, privacy: .public) ok=\(ok, privacy: .public)")
                if !ok {
                    self.pendingControlApprovalIDs.remove(requestId)
                    self.petController.setState(.idle)
                    self.bubbleController.showBubble(BubblePayload(
                        text: "⚠️ 确认指令提交失败，请检查本地 agy-petd 连接或确认卡是否已超时",
                        emotion: "worried",
                        ttlMs: 5000,
                        kind: "error"
                    ))
                }
            }
        }

        bubbleController.onQuotaRefreshRequested = { [weak self] in
            self?.triggerShowQuota(forceRefresh: true, pinned: true)
        }

        bubbleController.onSystemRefreshRequested = { [weak self] in
            self?.triggerShowSystemMonitor(forceRefresh: true)
        }

        bubbleController.shouldIgnoreQuotaOutsideClick = { [weak self] in
            return self?.petController.isHoveringQuotaButton ?? false
        }

        bubbleController.onQuotaStateChanged = { [weak self] visible, pinned in
            self?.petController.setQuotaButtonActive(visible && pinned)
        }

        bubbleController.onListeningCancelRequested = { [weak self] in
            guard let self = self else { return }
            if self.isChatModeActive {
                self.exitChatMode(reason: "好哒，已退出连续聊天模式～ 想聊随时按 ⌥⌃Space 或点 💬 叫我哦✨")
            } else {
                self.cancelVoiceCapture()
            }
        }

        bubbleController.onStopSpeechRequested = { [weak self] in
            self?.stopAllSpeech(clearBubbles: false)
        }

        audioManager.shouldPollMeters = { [weak self] in
            return self?.petController.needsAudioAmplitudeMetering ?? false
        }

        // Audio playback -> Pet speaking state, bubble sync & real-time lip-sync
        audioManager.onAudioStarted = { [weak self] event in
            guard let self = self else { return }
            if let text = event.text, !text.isEmpty {
                let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                self.bubbleController.pushBubble(
                    BubblePayload(
                        id: "audio-\(event.id)",
                        text: text,
                        emotion: event.emotion ?? "neutral",
                        ttlMs: dynamicTTL,
                        kind: "speech"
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

        // Foreground App Watcher
        appWatcher.onJealousyTriggered = { [weak self] appName in
            guard let self = self, !self.isShowcaseActive, !self.isQuietMeetingActive else { return }
            self.petController.setState(.jealous, emotion: "jealous")
            self.petController.triggerBurstEffect("jealous")
            Task {
                await self.daemon.sendInteract(action: "jealous", appName: appName, count: 1)
                if !self.daemonConnected {
                    self.bubbleController.showBubble(BubblePayload(
                        text: "哼！跑去用 \(appName) 了是吧？我可是有在盯着你的哦💢",
                        emotion: "jealous",
                        ttlMs: 5500,
                        kind: "jealous"
                    ))
                }
            }
        }

        appWatcher.onAutoHideChanged = { [weak self] hidden in
            guard let self = self else { return }
            self.isAutoHidden = hidden
            self.syncPanelVisibility()
        }

        appWatcher.onSceneChanged = { [weak self] scene, appName, isMeetingApp in
            self?.systemMonitor.updateForegroundScene(scene: scene, appName: appName, isMeetingApp: isMeetingApp)
        }

        // System Monitor (Plan B 8 hardware & scene sensors + quiet meeting DND)
        systemMonitor.isSelfRecordingChecker = { [weak self] in
            guard let self = self else { return false }
            return self.voiceRecognizer.isListening || self.activeVoiceMode != nil || self.chatModePhase == .listening
        }

        systemMonitor.onMeetingStateChanged = { [weak self] inMeeting in
            guard let self = self else { return }
            if inMeeting && self.config.systemMonitorEnabled && self.config.monitorSceneEnabled {
                // Immediately enter quiet companion mode: silence audio & dismiss non-approval bubbles!
                if self.audioManager.playbackState.isActive {
                    self.audioManager.bargeIn()
                    Task { await self.daemon.sendBargeIn() }
                }
                if !self.bubbleController.isShowingQuota && !self.bubbleController.isShowingSystem {
                    self.bubbleController.clearBubbleStack()
                }
            }
            if self.previewMoodResetTask == nil {
                self.petController.setSystemState(self.systemMonitor.metrics, enabled: self.config.systemMonitorEnabled)
            }
            let snapMetrics = self.systemMonitor.metrics
            Task { [weak self] in
                await self?.daemon.sendSystemSnapshot(snapMetrics)
            }
        }

        systemMonitor.onMetricsUpdated = { [weak self] metrics in
            guard let self = self else { return }
            if self.previewMoodResetTask == nil {
                self.petController.setSystemState(metrics, enabled: self.config.systemMonitorEnabled)
            }
            self.bubbleController.updateSystemMonitorIfShowing(metrics, isRefreshing: false)
            self.settingsController.updateSystemMetrics(metrics)
        }

        systemMonitor.onSystemEvent = { [weak self] trigger in
            self?.handleSystemEventTrigger(trigger)
        }

        // Menu Bar & Context Menu actions
        statusBarController.onStartVoice = { [weak self] mode in
            self?.toggleClickVoiceCapture(mode: mode)
        }

        statusBarController.onToggleChatMode = { [weak self] in
            self?.toggleChatMode()
        }

        statusBarController.onStopSpeech = { [weak self] in
            self?.stopAllSpeech(clearBubbles: false)
        }

        statusBarController.onTogglePauseSpeech = { [weak self] in
            self?.audioManager.togglePause()
        }

        statusBarController.onSkipSpeech = { [weak self] in
            self?.audioManager.skipCurrent()
        }

        statusBarController.onToggleTTS = { [weak self] in
            guard let self = self else { return }
            self.applyConfigPatch(["ttsEnabled": !self.config.ttsEnabled])
        }

        statusBarController.onSelectRuntimeMode = { [weak self] mode in
            guard let self = self else { return }
            let norm = AppConfig.normalizeRuntimeMode(mode)
            if norm == "minimal" {
                if self.isChatModeActive {
                    self.exitChatMode(reason: nil)
                }
                self.stopAllSpeech(clearBubbles: false)
                self.applyConfigPatch(["runtimeMode": "minimal", "ttsEnabled": false])
                self.bubbleController.showBubble(BubblePayload(
                    text: "🪶 已切到极简模式：语音交流与语音引擎已关闭，其余展示与互动全部保留~",
                    emotion: "happy",
                    ttlMs: 3600,
                    kind: "status"
                ))
            } else {
                self.applyConfigPatch(["runtimeMode": "super", "ttsEnabled": true])
                self.bubbleController.showBubble(BubblePayload(
                    text: "🚀 已切到超级模式：全部语音与互动功能已解锁！",
                    emotion: "happy",
                    ttlMs: 3400,
                    kind: "status"
                ))
            }
        }

        statusBarController.onSelectTaskReportMode = { [weak self] mode in
            self?.applyConfigPatch(["taskReportMode": mode])
        }

        statusBarController.onSelectSTTBackend = { [weak self] backend in
            self?.applyConfigPatch(["sttBackend": backend])
        }

        statusBarController.onShowQuota = { [weak self] in
            self?.triggerShowQuota()
        }

        statusBarController.onShowSystemMonitor = { [weak self] in
            self?.triggerShowSystemMonitor(forceRefresh: true)
        }

        statusBarController.onToggleShowcase = { [weak self] in
            self?.toggleShowcase()
        }

        statusBarController.onUpdatePackIdleMotion = { [weak self] packId, idleCfg in
            guard let self = self else { return }
            self.applyConfigPatch([
                "packIdleMotions": [packId: idleCfg.toDict()]
            ])
        }

        statusBarController.onOpenMotionPickerInSettings = { [weak self] in
            self?.openSettingsWindow(tab: "packs")
        }

        statusBarController.onSelectScale = { [weak self] scale in
            self?.applyConfigPatch(["scale": ScalePreset.clamp(scale)])
        }

        statusBarController.onSelectMood = { [weak self] moodId in
            guard let self = self else { return }
            if moodId == "off" {
                self.applyConfigPatch(["manualMood": "off", "topPillMode": "hidden"])
            } else if moodId.isEmpty {
                let nextPill = (self.config.topPillMode == "hidden") ? "abnormal" : self.config.topPillMode
                self.applyConfigPatch(["manualMood": "", "topPillMode": nextPill])
            } else {
                let nextPill = (self.config.topPillMode == "hidden") ? "abnormal" : self.config.topPillMode
                self.applyConfigPatch(["manualMood": moodId, "topPillMode": nextPill])
            }
        }

        statusBarController.onSelectBubblePosition = { [weak self] pos in
            self?.applyConfigPatch(["bubblePosition": AppConfig.normalizeBubblePosition(pos)])
        }

        statusBarController.onSelectFxLevel = { [weak self] level in
            self?.applyConfigPatch(["fxLevel": AppConfig.normalizeFxLevel(level)])
        }

        statusBarController.onSelectMotionSpeed = { [weak self] speed in
            self?.applyConfigPatch(["motionSpeed": AppConfig.normalizeMotionSpeed(speed)])
        }

        statusBarController.onSelectPack = { [weak self] packId in
            self?.applyConfigPatch(["packId": packId])
        }

        statusBarController.onToggleSceneBackground = { [weak self] in
            guard let self = self else { return }
            self.applyConfigPatch(["sceneBackground": !self.config.sceneBackground])
        }

        statusBarController.onTogglePatrol = { [weak self] in
            guard let self = self else { return }
            self.applyConfigPatch(["patrolEnabled": !self.config.patrolEnabled])
        }

        statusBarController.onNextDailyScene = { [weak self] in
            self?.petController.cycleNextDailyScene()
        }

        statusBarController.onSelectPersona = { [weak self] personaId in
            self?.applyConfigPatch(["personaId": personaId])
        }

        statusBarController.onSelectVoice = { [weak self] voiceId in
            self?.applyConfigPatch(["voiceId": voiceId])
        }

        statusBarController.onToggleAntiScreenshare = { [weak self] in
            guard let self = self else { return }
            self.applyConfigPatch(["antiScreenshare": !self.config.antiScreenshare])
        }

        statusBarController.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }

        statusBarController.onTogglePetVisible = { [weak self] in
            guard let self = self else { return }
            self.isManuallyHidden.toggle()
            self.statusBarController.isPetHidden = self.isManuallyHidden
            self.syncPanelVisibility()
        }

        statusBarController.onQuit = {
            NSApp.terminate(nil)
        }

        // Settings Window actions
        settingsController.onLiveScalePreview = { [weak self] scale in
            guard let self = self else { return }
            let clamped = ScalePreset.clamp(scale)
            self.config.scale = clamped
            self.petController.setScale(clamped)
            var patch: [String: Any] = ["scale": clamped]
            if self.config.bubbleScaleLinked {
                let bClamped = ScalePreset.clampBubble(clamped)
                self.config.bubbleScale = bClamped
                self.bubbleController.setBubbleScale(bClamped)
                patch["bubbleScale"] = bClamped
            }
            self.statusBarController.currentConfig = self.config
            self.debounceScalePatch(patch)
        }

        settingsController.onLiveBubbleScalePreview = { [weak self] scale in
            guard let self = self else { return }
            let clamped = ScalePreset.clampBubble(scale)
            self.config.bubbleScale = clamped
            var patch: [String: Any] = ["bubbleScale": clamped]
            if self.config.bubbleScaleLinked {
                self.config.bubbleScaleLinked = false
                patch["bubbleScaleLinked"] = false
            }
            self.bubbleController.setBubbleScale(clamped)
            self.debounceBubbleScalePatch(patch)
        }

        settingsController.onConfigPatch = { [weak self] patch in
            self?.applyConfigPatch(patch)
        }

        settingsController.onAuditionRequested = { [weak self] voiceId, emotion, text in
            guard let self = self else { return }
            Task {
                let ok = await self.daemon.auditionVoice(voiceId: voiceId, emotion: emotion, text: text)
                if ok {
                    self.settingsController.notifyAuditionResult(ok: true, message: "正在播放试听语音～")
                } else {
                    self.settingsController.notifyAuditionResult(ok: false, message: "Daemon 未连接或 TTS 暂不可用")
                }
            }
        }

        settingsController.onTestJealousRequested = { [weak self] in
            guard let self = self else { return }
            self.petController.setState(.jealous, emotion: "jealous")
            self.petController.triggerBurstEffect("jealous")
            Task {
                await self.daemon.sendInteract(action: "jealous", appName: "Cursor", count: 1)
                if !self.daemonConnected {
                    self.bubbleController.showBubble(BubblePayload(
                        text: "哼！被我抓到你在偷偷测试吃醋了吧？不许看别人，快回来看我💢",
                        emotion: "jealous",
                        ttlMs: 5000,
                        kind: "jealous"
                    ))
                }
            }
        }

        settingsController.onTestApprovalRequested = { [weak self] in
            guard let self = self else { return }
            let sample = ApprovalRequest(
                requestId: "preview-\(UUID().uuidString.prefix(6))",
                toolName: "run_command",
                summary: "高风险命令确认（界面预览）",
                command: "git push origin feat/swift-overlay --force-with-lease",
                timeoutSec: self.config.approvalTimeoutSec,
                conversationId: nil
            )
            self.petController.setState(.approval, emotion: "worried")
            self.bubbleController.showApproval(sample)
        }

        settingsController.onTestSystemEventRequested = { [weak self] eventType, detail in
            self?.triggerTestSystemEvent(eventType: eventType, detail: detail)
        }

        settingsController.onShowSystemMonitorRequested = { [weak self] in
            self?.triggerShowSystemMonitor(forceRefresh: true)
        }

        settingsController.onToggleShowcaseRequested = { [weak self] in
            self?.toggleShowcase()
        }

        settingsController.onRefreshQuotaRequested = { [weak self] in
            self?.triggerShowQuota(forceRefresh: true)
        }

        settingsController.onRefreshPacksRequested = { [weak self] in
            guard let self = self else { return }
            Task {
                self.packs = await self.daemon.fetchPacks()
                self.statusBarController.packs = self.packs
                self.pushSettingsData()
            }
        }

        settingsController.onPlayMotionRequested = { [weak self] clip, label, packId in
            guard let self = self else { return }
            if self.isShowcaseActive {
                self.stopShowcase()
            }
            if !packId.isEmpty && packId != self.config.packId {
                // Pass requested motion directly as the incoming pack's enter clip so it never collides with Act 1 exit.
                self.pendingCustomEnterClip = (packId: packId, clip: clip, label: label)
                self.applyConfigPatch(["packId": packId])
            } else {
                // Play directly in PetPanelController (avoid duplicate daemon SSE motion_play echo cancelling video load).
                self.petController.playMotionClip(clip, label: label)
            }
        }

        settingsController.onImport3DModelRequested = { [weak self] filePath, name, selfName, archetype, accessories in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let resp = await self.daemon.import3DPack(
                    filePath: filePath,
                    name: name,
                    selfName: selfName,
                    archetype: archetype,
                    accessories: accessories,
                    activate: true
                )
                guard let resp = resp, resp.ok else {
                    let errMsg = resp?.error ?? "导入失败，请确认本地 agy-petd 已启动且文件为合法 .vrm / .glb / .fbx"
                    self.settingsController.notifyImport3DResult(ok: false, message: "⚠️ \(errMsg)")
                    return
                }
                await self.activateImported3DPack(importedPack: resp.pack, fallbackPackId: resp.pack?.id)
            }
        }

        settingsController.onPack3DImportedFromWeb = { [weak self] packId in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.activateImported3DPack(importedPack: nil, fallbackPackId: packId)
            }
        }

        settingsController.onImportGeneralPackRequested = { [weak self] path, isDir, name, archetype in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let resp = await self.daemon.importGeneralPack(
                    filePath: isDir ? "" : path,
                    dirPath: isDir ? path : "",
                    name: name,
                    selfName: name,
                    archetype: archetype,
                    activate: true
                )
                guard let resp = resp, resp.ok else {
                    let errMsg = resp?.error ?? "素材包导入失败，请确认包含有效的 pack.json 或视频文件"
                    self.settingsController.notifyImport3DResult(ok: false, message: "⚠️ \(errMsg)")
                    return
                }
                await self.activateImported3DPack(importedPack: resp.pack, fallbackPackId: resp.pack?.id)
            }
        }

        settingsController.onImportVoiceRequested = { [weak self] filePath, name, refText, speed, archetype in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let res = await self.daemon.importCustomVoice(
                    filePath: filePath,
                    name: name,
                    refText: refText,
                    speed: speed,
                    archetype: archetype,
                    activate: true
                )
                await self.syncAllFromDaemon()
                self.settingsController.notifyCustomImportResult(kind: "voice", ok: res.ok, message: res.message)
            }
        }

        settingsController.onImportPersonaRequested = { [weak self] filePath in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let res = await self.daemon.importCustomPersona(filePath: filePath, activate: true)
                await self.syncAllFromDaemon()
                self.settingsController.notifyCustomImportResult(kind: "persona", ok: res.ok, message: res.message)
            }
        }

        settingsController.onRefreshCatalogRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.syncAllFromDaemon()
            }
        }

        settingsController.onLoadAgentsRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.fetchAgentsRaw(),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyAgentsLoaded(rawJSON: raw)
                } else {
                    self.settingsController.notifyAgentsLoadError("无法连接本地 agy-petd (127.0.0.1:17388)")
                }
            }
        }

        settingsController.onLoadControlHistoryRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.fetchControlHistoryRaw(),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyControlHistoryLoaded(rawJSON: raw)
                } else {
                    self.settingsController.notifyControlHistoryLoaded(rawJSON: #"{"ok":false,"error":"无法连接本地 agy-petd"}"#)
                }
            }
        }

        settingsController.onCheckControlPermissionsRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.checkControlPermissionsRaw(),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyControlPermissionsChecked(rawJSON: raw)
                } else {
                    self.settingsController.notifyControlPermissionsChecked(rawJSON: #"{"ok":false,"error":"无法连接本地 agy-petd"}"#)
                }
            }
        }

        settingsController.onLoadWeChatContactsRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.fetchWeChatContactsRaw(),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyWeChatContactsLoaded(rawJSON: raw)
                } else {
                    self.settingsController.notifyWeChatContactsLoaded(rawJSON: #"{"ok":false,"error":"无法连接本地 agy-petd"}"#)
                }
            }
        }

        settingsController.onSaveWeChatContactRequested = { [weak self] id, name, aliases, note in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.saveWeChatContactRaw(id: id, name: name, aliases: aliases, note: note),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyWeChatContactMutationDone(rawJSON: raw)
                } else {
                    self.settingsController.notifyWeChatContactMutationDone(rawJSON: #"{"ok":false,"error":"无法连接本地 agy-petd"}"#)
                }
            }
        }

        settingsController.onImportWeChatContactsRequested = { [weak self] text in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.importWeChatContactsRaw(text: text),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyWeChatContactMutationDone(rawJSON: raw)
                } else {
                    self.settingsController.notifyWeChatContactMutationDone(rawJSON: #"{"ok":false,"error":"无法连接本地 agy-petd"}"#)
                }
            }
        }

        settingsController.onDeleteWeChatContactRequested = { [weak self] id in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.deleteWeChatContactRaw(id: id),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyWeChatContactMutationDone(rawJSON: raw)
                } else {
                    self.settingsController.notifyWeChatContactMutationDone(rawJSON: #"{"ok":false,"error":"无法连接本地 agy-petd"}"#)
                }
            }
        }

        settingsController.onResolveWeChatContactRequested = { [weak self] recipient in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let data = await self.daemon.resolveWeChatContactRaw(recipient: recipient),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyWeChatContactResolved(rawJSON: raw)
                } else {
                    self.settingsController.notifyWeChatContactResolved(rawJSON: #"{"ok":false,"error":"无法连接本地 agy-petd"}"#)
                }
            }
        }

        settingsController.onOpenPrivacySettingsRequested = { pane in
            let urlStr: String
            switch pane {
            case "accessibility":
                urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            case "automation":
                urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
            case "screen_recording":
                urlStr = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            default:
                urlStr = "x-apple.systempreferences:com.apple.preference.security"
            }
            if let url = URL(string: urlStr) {
                NSWorkspace.shared.open(url)
            }
        }

        settingsController.onAgentMutationRequested = { [weak self] agentId, action in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let res = await self.daemon.mutateAgentRaw(agentId: agentId, action: action)
                var msg = action == "uninstall" ? "已卸载" : "接入成功"
                var ok = res.ok
                if let data = res.data,
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    if let errStr = obj["error"] as? String, !errStr.isEmpty {
                        ok = false
                        msg = errStr
                    } else {
                        let baseMsg = (obj["message"] as? String) ?? msg
                        if let files = obj["modifiedFiles"] as? [String], !files.isEmpty {
                            msg = "\(baseMsg) (\(files.joined(separator: ", ")))"
                        } else {
                            msg = baseMsg
                        }
                    }
                } else if !ok {
                    msg = res.statusCode > 0 ? "HTTP \(res.statusCode)" : "无法连接本地 agy-petd"
                }
                self.settingsController.notifyAgentMutationResult(agentId: agentId, ok: ok, message: msg)
                if let data = await self.daemon.fetchAgentsRaw(),
                   let raw = String(data: data, encoding: .utf8) {
                    self.settingsController.notifyAgentsLoaded(rawJSON: raw)
                }
            }
        }

        // Daemon SSE Callbacks
        daemon.onConnectionChanged = { [weak self] connected in
            guard let self = self else { return }
            self.daemonConnected = connected
            if !connected {
                self.isDaemonShowcaseActive = false
                self.syncShowcaseUI()
            }
            self.statusBarController.updateIcon(state: self.petController.currentState, connected: connected)
            if connected {
                Task {
                    await self.syncAllFromDaemon()
                }
            } else {
                self.pushSettingsData()
            }
        }

        daemon.onState = { [weak self] snapshot in
            self?.applyDaemonSnapshot(snapshot)
        }

        daemon.onBubble = { [weak self] bubble in
            guard let self = self else { return }
            if !bubble.id.isEmpty {
                self.lastDisplayedBubbleID = bubble.id
            }
            // Meeting quiet mode: never pop unsolicited disturbing bubbles while user is in a meeting,
            // but always allow replies to an explicit user-initiated voice turn!
            let inExplicitVoiceReply = self.activeVoiceMode != nil || self.isChatModeActive || Date() < self.userVoiceReplyGraceUntil
            if self.isQuietMeetingActive && !inExplicitVoiceReply {
                return
            }
            // When TTS is enabled, "speech_sync" bubbles are rendered right as AudioManager starts playing each clause.
            if self.config.ttsEnabled && bubble.kind == "speech_sync" {
                return
            }
            self.bubbleController.pushBubble(bubble)
        }

        daemon.onApprovalRequest = { [weak self] req in
            self?.presentApprovalRequest(req, via: "sse_approval_request")
        }

        daemon.onApprovalResolved = { [weak self] resolved in
            guard let self = self else { return }
            self.markApprovalResolved(resolved.requestId)
            let wasControlApproval = self.pendingControlApprovalIDs.remove(resolved.requestId) != nil
            self.approvalLog.notice("approval resolved event: req=\(resolved.requestId, privacy: .public) decision=\(resolved.decision, privacy: .public) control=\(wasControlApproval, privacy: .public)")
            self.bubbleController.resolveApproval(requestId: resolved.requestId)
            if self.chatModePhase == .paused && !self.isShowcaseActive {
                self.chatIdleSince = Date()
                // Give confirmed computer control actions time to surface progress/result/error bubbles
                // before resuming chat-mode listening (which otherwise hides incoming bubbles).
                let resumeDelay: TimeInterval = (wasControlApproval && resolved.decision == "allow") ? 4.5 : 0.65
                self.scheduleChatModeResumeListening(delay: resumeDelay)
            }
        }

        daemon.onAudioPlay = { [weak self] audio in
            guard let self = self else { return }
            // Meeting quiet mode: strict zero sound & zero unsolicited bubble during meetings,
            // but always allow audio replies to an explicit user-initiated voice turn!
            let inExplicitVoiceReply = self.activeVoiceMode != nil || self.isChatModeActive || Date() < self.userVoiceReplyGraceUntil
            if self.isQuietMeetingActive && !inExplicitVoiceReply {
                return
            }
            // Secondary Swift-side mute gate: never enqueue or play audio when TTS is disabled.
            if !self.config.ttsEnabled {
                if let text = audio.text, !text.isEmpty, audio.url.isEmpty {
                    let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                    self.bubbleController.pushBubble(BubblePayload(
                        id: "audio-\(audio.id)",
                        text: text,
                        emotion: audio.emotion ?? "neutral",
                        ttlMs: dynamicTTL,
                        kind: "speech"
                    ))
                }
                return
            }
            if self.isChatModeActive && self.chatAwaitingDaemonTurn && !audio.url.isEmpty {
                self.chatTurnHadAudio = true
                if self.chatModePhase == .thinking {
                    self.setChatModePhase(.speaking)
                }
            }
            if audio.url.isEmpty, let text = audio.text, !text.isEmpty {
                let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                self.bubbleController.pushBubble(BubblePayload(
                    id: "audio-\(audio.id)",
                    text: text,
                    emotion: audio.emotion ?? "neutral",
                    ttlMs: dynamicTTL,
                    kind: "speech"
                ))
                return
            }
            self.audioManager.enqueue(audio)
        }

        daemon.onAudioStop = { [weak self] _ in
            self?.audioManager.bargeIn()
        }

        daemon.onVoiceTurnDone = { [weak self] done in
            guard let self = self else { return }
            guard self.isChatModeActive && self.chatAwaitingDaemonTurn else { return }
            self.chatDaemonTurnDone = true
            if done.hasAudio {
                self.chatTurnHadAudio = true
            }
            if done.route == "showcase" {
                self.chatAwaitingDaemonTurn = false
                self.chatModeTurnTimeoutTask?.cancel()
                self.setChatModePhase(.paused)
                return
            }
            self.maybeResumeChatListeningAfterTurn()
        }

        daemon.onQuota = { [weak self] quota in
            self?.latestQuota = quota
            self?.lastQuotaRefreshAt = Date()
            self?.bubbleController.updateQuotaIfShowing(quota, isRefreshing: false)
        }

        daemon.onConfig = { [weak self] newCfg in
            guard let self = self, newCfg != self.config else { return }
            let packChanged = (newCfg.packId != self.config.packId)
            let isInLocalEchoWindow = self.inFlightConfigPatches > 0 || Date().timeIntervalSince(self.lastLocalConfigPatchAt) < 0.8
            if isInLocalEchoWindow {
                // Drop local patch echoes, but still allow an external pack switch (e.g. MCP/API) to a distinct packId.
                let isExternalDistinctPack = packChanged && newCfg.packId != self.lastReplacedPackId
                if !isExternalDistinctPack {
                    return
                }
            }
            let shouldAnimate = packChanged && !self.config.packId.isEmpty
            self.applyConfigLocally(newCfg, updatePack: packChanged, animatePackSwitch: shouldAnimate)
        }

        daemon.onMotionPlay = { [weak self] mp in
            self?.petController.playMotionClip(mp.clip, label: mp.label)
        }

        daemon.onLSStatusChanged = { [weak self] lsConnected in
            guard let self = self else { return }
            if let cur = self.latestHealth {
                self.latestHealth = HealthResponse(
                    ok: cur.ok,
                    version: cur.version,
                    lsConnected: lsConnected,
                    ttsStatus: cur.ttsStatus,
                    runtimeMode: cur.runtimeMode
                )
            }
            self.settingsController.updateLSConnected(lsConnected)
        }
    }

    // MARK: - Daemon Bootstrap

    private func bootstrapDaemonConnection() async {
        latestHealth = await daemon.ensureDaemonRunning()
        daemonConnected = (latestHealth?.ok == true)
        if daemonConnected {
            await syncAllFromDaemon()
            bubbleController.showBubble(BubblePayload(
                text: "\(activeSelfName)上线啦！按住 ⌥Space 或悬停点我身上的 🎙️ 就能跟我聊天哦✨",
                emotion: "happy",
                ttlMs: 6500,
                kind: "status"
            ))
        } else {
            syncActivePackIdentity()
            pushSettingsData()
            bubbleController.showBubble(BubblePayload(
                text: "嗨，我是\(activeSelfName)！正在等待本地伴侣核心连接，也可以先摸摸我或打开设置中心哦✨",
                emotion: "happy",
                ttlMs: 5200,
                kind: "status"
            ))
        }
        daemon.startSSE()
    }

    private func syncAllFromDaemon() async {
        async let healthTask = daemon.checkHealth()
        async let stateTask = daemon.fetchState()
        async let personasTask = daemon.fetchPersonas()
        async let voicesTask = daemon.fetchVoices()
        async let packsTask = daemon.fetchPacks()

        let (health, state, fetchedPersonas, fetchedVoices, fetchedPacks) = await (
            healthTask, stateTask, personasTask, voicesTask, packsTask
        )

        self.latestHealth = health
        self.personas = fetchedPersonas
        self.voices = fetchedVoices
        self.packs = fetchedPacks.isEmpty ? PackInfo.defaults : fetchedPacks
        self.statusBarController.personas = fetchedPersonas
        self.statusBarController.voices = fetchedVoices
        self.statusBarController.packs = self.packs

        if let snapshot = state {
            applyDaemonSnapshot(snapshot)
        }
        syncActivePackIdentity()
        pushSettingsData()
    }

    private func applyDaemonSnapshot(_ snapshot: DaemonStateSnapshot) {
        if let cfg = snapshot.config, cfg != config,
           inFlightConfigPatches == 0 && Date().timeIntervalSince(lastLocalConfigPatchAt) >= 0.8 {
            let packChanged = (cfg.packId != config.packId)
            applyConfigLocally(cfg, updatePack: packChanged)
        }

        if let quota = snapshot.quota {
            self.latestQuota = quota
        }
        let activeList = snapshot.activeSessions ?? []
        let pendingCount = snapshot.pendingApprovals ?? 0
        petController.setTasksState(
            active: activeList,
            pendingApprovals: pendingCount,
            completed: snapshot.completedTasks ?? []
        )
        statusBarController.runningTaskCount = activeList.filter { $0.status != "approval" }.count
        statusBarController.pendingApprovalCount = max(activeList.filter { $0.status == "approval" }.count, pendingCount)
        systemMonitor.syncSnoozedCategoriesFromDaemon(snapshot.snoozedCategoryNames)

        let daemonShowcase = snapshot.showcaseActive ?? false
        if daemonShowcase {
            stopLocalShowcase()
        }
        if isDaemonShowcaseActive != daemonShowcase {
            isDaemonShowcaseActive = daemonShowcase
            syncShowcaseUI()
        }

        let nextState = PetState(rawValue: snapshot.state) ?? .idle
        self.lastDaemonState = nextState
        if !isAudioSpeaking && nextState != petController.currentState {
            petController.setState(nextState)
            statusBarController.updateIcon(state: nextState, connected: daemonConnected)
        }

        if let approval = snapshot.approval {
            presentApprovalRequest(approval, via: "sse_state_snapshot")
        } else {
            bubbleController.clearApprovalIfNotPreview()
            if let bubble = snapshot.bubble, !bubble.text.isEmpty, !isQuietMeetingActive {
                if bubble.id.isEmpty || bubble.id != lastDisplayedBubbleID {
                    lastDisplayedBubbleID = bubble.id
                    if !(config.ttsEnabled && bubble.kind == "speech_sync") {
                        bubbleController.pushBubble(bubble)
                    }
                }
            }
        }
    }

    // MARK: - Config Sync

    private var packSwitchFallbackTask: Task<Void, Never>?
    private var packSwitchSpeechTask: Task<Void, Never>?
    private var packSwitchSpeechSeq: UInt64 = 0
    private var pendingCustomEnterClip: (packId: String, clip: String, label: String)?
    private var activePackSwitchId: String?
    private var activePackSwitchNewPack: PackInfo?
    private var packSwitchEnteredShown: Bool = false

    private static func switchExitCandidates(for packId: String) -> [String] {
        switch packId {
        case "claude-ojou":
            return ["ban_threat", "stomp_angry", "jealous"]
        case "gpt-dragon":
            return ["tail_lash_jealous", "arms_crossed_deny", "stomp_angry", "jealous"]
        case "doujie-heisi":
            return ["arms_crossed", "stomp_angry", "jealous"]
        case "doubao-hanpi":
            return ["butt_wiggle", "stomp_angry", "jealous"]
        case "dafeiyu":
            return ["server_busy_slump", "stomp_angry", "jealous"]
        case "qwen-chan":
            return ["stomp_angry", "shy_peek_fan", "jealous"]
        case "gemini-violet":
            return ["stomp_angry", "shy_fidget", "jealous"]
        case "grok-chan":
            return ["sarcastic_roast", "stomp_angry", "jealous"]
        default:
            return ["stomp_angry", "jealous"]
        }
    }

    private static func switchEnterCandidates(for packId: String) -> [String] {
        switch packId {
        case "gemini-chan":
            return ["spin_cheer", "cat_wave", "happy_bounce", "happy"]
        case "dafeiyu":
            return ["spin_cheer", "happy_bounce", "eat_gobble", "happy"]
        case "doubao-hanpi":
            return ["spin_dizzy", "happy_bounce", "happy"]
        case "doujie-heisi":
            return ["blow_kiss", "hair_flip", "happy"]
        case "claude-ojou":
            return ["curtsy_bow", "ban_threat", "happy"]
        case "gpt-dragon":
            return ["wing_hover", "arms_crossed_deny", "happy"]
        case "qwen-chan":
            return ["graceful_twirl", "fan_flutter", "two_hand_wave", "happy"]
        case "gemini-violet":
            return ["open_source_cheer", "twirl_skirt", "happy_bounce", "happy"]
        case "grok-chan":
            return ["wing_flutter_smirk", "blow_kiss_wink", "runway_turn", "happy"]
        default:
            return ["happy"]
        }
    }

    private func handlePackTransitionEvent(phase: String, switchId: String) {
        guard !switchId.isEmpty, switchId == activePackSwitchId else { return }
        if phase == "entered" {
            guard !packSwitchEnteredShown else { return }
            packSwitchEnteredShown = true
            syncActivePackIdentity()
            if let enterLines = activePackSwitchNewPack?.switchEnterLines,
               let enterLine = enterLines.randomElement(),
               !enterLine.isEmpty {
                bubbleController.showBubble(BubblePayload(
                    text: enterLine,
                    emotion: "happy",
                    ttlMs: 4200,
                    kind: "interact"
                ), replaceStack: true)

                let canSpeakGreeting = daemonConnected
                    && config.ttsEnabled
                    && !isQuietMeetingActive
                    && activeVoiceMode == nil
                    && !isChatModeActive
                    && petController.currentState != .approval
                if canSpeakGreeting {
                    let voiceId = config.voiceId
                    let speechSeq = packSwitchSpeechSeq
                    packSwitchSpeechTask?.cancel()
                    packSwitchSpeechTask = Task { @MainActor [weak self] in
                        defer {
                            if let self = self, self.packSwitchSpeechSeq == speechSeq {
                                self.packSwitchSpeechTask = nil
                            }
                        }
                        guard let self = self, !Task.isCancelled, self.packSwitchSpeechSeq == speechSeq else { return }
                        _ = await self.daemon.speak(
                            text: enterLine,
                            voiceId: voiceId,
                            emotion: "happy",
                            interrupt: true,
                            fallbackCue: true
                        )
                    }
                }
            }
        } else if phase == "finished" {
            packSwitchFallbackTask?.cancel()
            packSwitchFallbackTask = nil
            activePackSwitchId = nil
            activePackSwitchNewPack = nil
            packSwitchEnteredShown = false
            petController.resumePatrolAfterTransition()
        }
    }

    private func performPackSwitchDrama(from oldPackId: String, to newConfig: AppConfig) {
        packSwitchFallbackTask?.cancel()
        packSwitchSpeechSeq &+= 1
        let hadPriorSwitchAudio = (packSwitchSpeechTask != nil || activePackSwitchId != nil)
        packSwitchSpeechTask?.cancel()
        packSwitchSpeechTask = nil
        if hadPriorSwitchAudio && activeVoiceMode == nil && !isChatModeActive {
            audioManager.bargeIn()
            if daemonConnected {
                Task { await daemon.sendBargeIn() }
            }
        }

        let switchId = UUID().uuidString
        let oldPack = packs.first(where: { $0.id == oldPackId }) ?? PackInfo.defaults.first(where: { $0.id == oldPackId })
        let newPack = packs.first(where: { $0.id == newConfig.packId }) ?? PackInfo.defaults.first(where: { $0.id == newConfig.packId })

        activePackSwitchId = switchId
        activePackSwitchNewPack = newPack
        packSwitchEnteredShown = false

        var enterCandidates = Self.switchEnterCandidates(for: newConfig.packId)
        var enterLabel = "闪亮登场✨"
        if let custom = pendingCustomEnterClip {
            pendingCustomEnterClip = nil
            if custom.packId == newConfig.packId && !custom.clip.isEmpty {
                enterCandidates.removeAll(where: { $0 == custom.clip })
                enterCandidates.insert(custom.clip, at: 0)
                if !custom.label.isEmpty {
                    enterLabel = custom.label
                }
            }
        }

        // Act 1 bubble belongs to the outgoing character; web side orchestrates Act 1 -> stage transition -> Act 2 deterministically.
        if let exitLines = oldPack?.switchExitLines, let exitLine = exitLines.randomElement(), !exitLine.isEmpty {
            bubbleController.showBubble(BubblePayload(
                text: exitLine,
                emotion: "jealous",
                ttlMs: 2600,
                kind: "jealous"
            ), replaceStack: true)
        }

        petController.switchPackWithTransition(
            packId: newConfig.packId,
            archetype: newPack?.resolvedArchetype,
            daemonBaseURL: daemon.baseURL.absoluteString,
            switchId: switchId,
            exitCandidates: Self.switchExitCandidates(for: oldPackId),
            enterCandidates: enterCandidates,
            exitLabel: "退场生气中💢",
            enterLabel: enterLabel,
            exitHoldMs: 1150
        )

        // Safety fallback in case WKWebView ever fails to emit the completion event.
        packSwitchFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self = self, self.activePackSwitchId == switchId else { return }
            self.handlePackTransitionEvent(phase: "entered", switchId: switchId)
            self.handlePackTransitionEvent(phase: "finished", switchId: switchId)
        }
    }

    private func applyConfigLocally(_ newConfig: AppConfig, updatePack: Bool, animatePackSwitch: Bool = false, announceIdleMotion: Bool = false) {
        let oldPackId = self.config.packId
        self.config = newConfig
        appWatcher.config = newConfig
        systemMonitor.config = newConfig
        audioManager.isMuted = !newConfig.ttsEnabled
        petController.applyAntiScreenshare(newConfig.antiScreenshare)
        bubbleController.applyAntiScreenshare(newConfig.antiScreenshare)
        petController.setScale(newConfig.scale)
        petController.setSceneOptions(sceneBackground: newConfig.sceneBackground, autonomousLife: newConfig.autonomousLife)
        petController.setChatterLevel(newConfig.chatterLevel)
        petController.setPatrolEnabled(newConfig.patrolEnabled)
        petController.setIdleMotionConfig(newConfig.idleMotion(for: newConfig.packId), packId: newConfig.packId, announce: announceIdleMotion)
        petController.setSystemState(
            systemMonitor.metrics,
            enabled: newConfig.systemMonitorEnabled,
            topPillMode: newConfig.topPillMode,
            manualMood: newConfig.manualMood
        )
        petController.setFxLevel(newConfig.fxLevel)
        petController.setMotionSpeed(newConfig.motionSpeed)
        petController.setClipSpeedOverrides(newConfig.clipSpeedOverrides(for: newConfig.packId), packId: newConfig.packId)
        petController.setSignatureClipsOverride(newConfig.signatureClipsOverride(for: newConfig.packId), packId: newConfig.packId)
        bubbleController.setBubbleScale(newConfig.bubbleScale)
        bubbleController.setBubblePosition(newConfig.bubblePosition)
        bubbleController.setTTSEnabled(newConfig.ttsEnabled)
        voiceRecognizer.finalizeTimeoutSec = newConfig.sttFinalizeTimeoutSec
        voiceRecognizer.activePackId = newConfig.packId
        voiceRecognizer.contextualStrings = AppConfig.effectiveSTTHotwords(newConfig.sttHotwords, activePack: activePack)
        if !newConfig.ttsEnabled && audioManager.playbackState.isActive {
            audioManager.bargeIn()
        }
        var didStartAnimatedSwitch = false
        if updatePack {
            if animatePackSwitch && oldPackId != newConfig.packId && !oldPackId.isEmpty {
                didStartAnimatedSwitch = true
                performPackSwitchDrama(from: oldPackId, to: newConfig)
            } else {
                let resolvedArch = activePack?.resolvedArchetype
                petController.setPack(packId: newConfig.packId, archetype: resolvedArch, daemonBaseURL: daemon.baseURL.absoluteString)
            }
        }
        if !didStartAnimatedSwitch {
            syncActivePackIdentity()
        }
        statusBarController.currentConfig = newConfig
        settingsController.updateConfig(newConfig)
    }

    private func applyConfigPatch(_ patch: [String: Any]) {
        var next = config
        var packChanged = false

        var effectivePatch = patch
        if let linked = patch["bubbleScaleLinked"] as? Bool {
            next.bubbleScaleLinked = linked
        }
        if let s = patch["scale"] as? Double {
            next.scale = ScalePreset.clamp(s)
            if next.bubbleScaleLinked && patch["bubbleScale"] == nil {
                next.bubbleScale = ScalePreset.clampBubble(next.scale)
                effectivePatch["bubbleScale"] = next.bubbleScale
            }
        }
        if let bs = patch["bubbleScale"] as? Double {
            next.bubbleScale = ScalePreset.clampBubble(bs)
        } else if let linked = patch["bubbleScaleLinked"] as? Bool, linked {
            next.bubbleScale = ScalePreset.clampBubble(next.scale)
            effectivePatch["bubbleScale"] = next.bubbleScale
        }
        if let pid = patch["personaId"] as? String { next.personaId = pid }
        if let vid = patch["voiceId"] as? String { next.voiceId = AppConfig.normalizeVoiceId(vid) }
        if let nick = patch["userNickname"] as? String { next.userNickname = nick }
        if let chatter = patch["chatterLevel"] as? String { next.chatterLevel = AppConfig.normalizeChatterLevel(chatter) }
        if let autoMatch = patch["autoMatchPackPersona"] as? Bool { next.autoMatchPackPersona = autoMatch }
        if let pack = patch["packId"] as? String {
            packChanged = (pack != next.packId)
            if packChanged {
                lastReplacedPackId = next.packId
            }
            next.packId = pack
            if packChanged && next.autoMatchPackPersona {
                if let targetPack = packs.first(where: { $0.id == pack }) ?? PackInfo.defaults.first(where: { $0.id == pack }) {
                    if patch["personaId"] == nil, let recP = targetPack.recommendedPersonaId, !recP.isEmpty {
                        next.personaId = recP
                    }
                    if patch["voiceId"] == nil, let recV = targetPack.recommendedVoiceId, !recV.isEmpty {
                        next.voiceId = AppConfig.normalizeVoiceId(recV)
                    }
                }
            }
        }
        if let anti = patch["antiScreenshare"] as? Bool { next.antiScreenshare = anti }
        if let approval = patch["approvalEnabled"] as? Bool { next.approvalEnabled = approval }
        if let sceneBg = patch["sceneBackground"] as? Bool { next.sceneBackground = sceneBg }
        if let autoLife = patch["autonomousLife"] as? Bool { next.autonomousLife = autoLife }
        if let patrol = patch["patrolEnabled"] as? Bool { next.patrolEnabled = patrol }
        if let sysMon = patch["systemMonitorEnabled"] as? Bool { next.systemMonitorEnabled = sysMon }
        if let mPerf = patch["monitorPerfEnabled"] as? Bool { next.monitorPerfEnabled = mPerf }
        if let mPower = patch["monitorPowerEnabled"] as? Bool { next.monitorPowerEnabled = mPower }
        if let mNet = patch["monitorNetworkEnabled"] as? Bool { next.monitorNetworkEnabled = mNet }
        if let mWell = patch["monitorWellnessEnabled"] as? Bool { next.monitorWellnessEnabled = mWell }
        if let mScene = patch["monitorSceneEnabled"] as? Bool { next.monitorSceneEnabled = mScene }
        if let mSound = patch["monitorSoundEnabled"] as? Bool { next.monitorSoundEnabled = mSound }
        if let pillMode = patch["topPillMode"] as? String { next.topPillMode = pillMode }
        if let manMood = patch["manualMood"] as? String { next.manualMood = manMood }
        if let bPos = patch["bubblePosition"] as? String { next.bubblePosition = AppConfig.normalizeBubblePosition(bPos) }
        if let fx = patch["fxLevel"] as? String { next.fxLevel = AppConfig.normalizeFxLevel(fx) }
        if let ms = patch["motionSpeed"] as? String { next.motionSpeed = AppConfig.normalizeMotionSpeed(ms) }
        if let jealous = patch["jealousyEnabled"] as? Bool { next.jealousyEnabled = jealous }
        if let tts = patch["ttsEnabled"] as? Bool { next.ttsEnabled = tts }
        if let sttBackend = patch["sttBackend"] as? String {
            next.sttBackend = AppConfig.normalizeSTTBackend(sttBackend)
        }
        if let hotwords = patch["sttHotwords"] as? [String] {
            next.sttHotwords = hotwords
        }
        if let sttSilence = patch["sttSilenceTimeoutSec"] as? Double {
            next.sttSilenceTimeoutSec = min(8.0, max(1.0, sttSilence))
        }
        if let sttFinalize = patch["sttFinalizeTimeoutSec"] as? Double {
            next.sttFinalizeTimeoutSec = min(3.0, max(0.4, sttFinalize))
        }
        if let reportMode = patch["taskReportMode"] as? String { next.taskReportMode = reportMode }
        var idleMotionChangedForActivePack = false
        if let rawMotions = patch["packIdleMotions"] as? [String: Any] {
            var updatedMap = next.packIdleMotions
            for (pid, val) in rawMotions {
                guard let dict = val as? [String: Any] else { continue }
                let mode = ((dict["mode"] as? String) ?? "default").lowercased()
                let pin = (dict["pin"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let clips: [String]? = (dict["clips"] as? [Any])?.compactMap {
                    ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                let entry = PackIdleMotionConfig(mode: mode, pin: pin, clips: clips)
                if entry.normalizedMode == "default" {
                    updatedMap.removeValue(forKey: pid)
                } else {
                    updatedMap[pid] = entry
                }
                if pid == next.packId {
                    idleMotionChangedForActivePack = true
                }
            }
            next.packIdleMotions = updatedMap
            if idleMotionChangedForActivePack && isShowcaseActive {
                stopShowcase()
            }
        }
        if let rawSpeeds = patch["packClipSpeeds"] as? [String: Any] {
            var updatedSpeeds = next.packClipSpeeds
            for (pid, val) in rawSpeeds {
                guard let clipDict = val as? [String: Any] else { continue }
                if clipDict.isEmpty {
                    updatedSpeeds.removeValue(forKey: pid)
                    continue
                }
                var curPackMap = updatedSpeeds[pid] ?? [:]
                for (clipKey, rawVal) in clipDict {
                    let ck = clipKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !ck.isEmpty else { continue }
                    let num: Double?
                    if let d = rawVal as? Double { num = d }
                    else if let n = rawVal as? NSNumber { num = n.doubleValue }
                    else { num = nil }
                    guard let spd = num else { continue }
                    if spd <= 0 || !spd.isFinite {
                        curPackMap.removeValue(forKey: ck)
                    } else {
                        let clamped = (min(2.5, max(0.5, spd)) * 100.0).rounded() / 100.0
                        curPackMap[ck] = clamped
                    }
                }
                if curPackMap.isEmpty {
                    updatedSpeeds.removeValue(forKey: pid)
                } else {
                    updatedSpeeds[pid] = curPackMap
                }
            }
            next.packClipSpeeds = updatedSpeeds
        }
        if let rawSigs = patch["packSignatureClips"] as? [String: Any] {
            var updatedSigs = next.packSignatureClips
            for (pid, val) in rawSigs {
                guard let arr = val as? [Any] else { continue }
                let cleaned = arr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if cleaned.isEmpty {
                    updatedSigs.removeValue(forKey: pid)
                } else {
                    updatedSigs[pid] = cleaned
                }
            }
            next.packSignatureClips = updatedSigs
        }

        applyConfigLocally(next, updatePack: packChanged, animatePackSwitch: packChanged, announceIdleMotion: idleMotionChangedForActivePack)

        latestConfigPatchSeq &+= 1
        let patchSeq = latestConfigPatchSeq
        inFlightConfigPatches += 1
        lastLocalConfigPatchAt = Date()
        guard let patchData = try? JSONSerialization.data(withJSONObject: effectivePatch) else {
            inFlightConfigPatches = max(0, inFlightConfigPatches - 1)
            return
        }
        Task {
            defer { self.inFlightConfigPatches = max(0, self.inFlightConfigPatches - 1) }
            if let serverCfg = await daemon.updateConfigData(patchData) {
                guard patchSeq == self.latestConfigPatchSeq else { return }
                let serverPackChanged = (serverCfg.packId != self.config.packId)
                self.applyConfigLocally(serverCfg, updatePack: serverPackChanged)
            }
        }
    }

    private func debounceScalePatch(_ patch: [String: Any]) {
        guard let patchData = try? JSONSerialization.data(withJSONObject: patch) else { return }
        scaleDebounceTask?.cancel()
        scaleDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self = self else { return }
            _ = await self.daemon.updateConfigData(patchData)
        }
    }

    private func debounceBubbleScalePatch(_ patch: [String: Any]) {
        guard let patchData = try? JSONSerialization.data(withJSONObject: patch) else { return }
        bubbleScaleDebounceTask?.cancel()
        bubbleScaleDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self = self else { return }
            _ = await self.daemon.updateConfigData(patchData)
        }
    }

    // MARK: - Voice Capture & Hard Barge-in

    private func stopAllSpeech(clearBubbles: Bool) {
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

    private func beginVoiceCapture(mode: VoiceHotkeyMode, isClickToggle: Bool = false) {
        if config.isMinimalMode {
            bubbleController.showBubble(BubblePayload(
                text: "🪶 当前为极简模式，语音交流已关闭（可在菜单栏或设置中心切回超级模式）",
                emotion: "neutral",
                ttlMs: 3600,
                kind: "status"
            ))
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

    private func endVoiceCapture(mode: VoiceHotkeyMode, fastAfterSilence: Bool = false) {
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

    private func toggleClickVoiceCapture(mode: VoiceHotkeyMode) {
        if activeVoiceMode != nil {
            endVoiceCapture(mode: activeVoiceMode!)
        } else {
            beginVoiceCapture(mode: mode, isClickToggle: true)
        }
    }

    private func cancelVoiceCapture() {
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

    private func toggleChatMode() {
        if isChatModeActive {
            exitChatMode(reason: "好哒，已退出连续聊天模式～ 想聊随时按 ⌥⌃Space 或点 💬 叫我哦✨")
        } else {
            enterChatMode()
        }
    }

    private func enterChatMode() {
        if config.isMinimalMode {
            bubbleController.showBubble(BubblePayload(
                text: "🪶 当前为极简模式，连续语音聊天已关闭（可在菜单栏或设置中心切回超级模式）",
                emotion: "neutral",
                ttlMs: 3600,
                kind: "status"
            ))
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

    private func exitChatMode(reason: String?) {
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

    private func presentApprovalRequest(_ req: ApprovalRequest, via source: String) {
        if resolvedApprovalIDs.contains(req.requestId) {
            approvalLog.notice("approval skipped (already resolved): req=\(req.requestId, privacy: .public) via=\(source, privacy: .public)")
            return
        }
        if req.isComputerControl {
            pendingControlApprovalIDs.insert(req.requestId)
        }
        if isChatModeActive {
            pauseChatModeForInterruption()
        }
        stopLocalShowcase()
        isDaemonShowcaseActive = false
        syncShowcaseUI()
        lastDaemonState = .approval
        petController.setState(.approval, emotion: "worried")
        statusBarController.updateIcon(state: .approval, connected: daemonConnected)
        approvalLog.notice("approval dispatch to UI: req=\(req.requestId, privacy: .public) tool=\(req.toolName, privacy: .public) via=\(source, privacy: .public) chatPhase=\(String(describing: self.chatModePhase), privacy: .public) hidden=\(self.isManuallyHidden || self.isAutoHidden, privacy: .public)")
        bubbleController.showApproval(req)
    }

    private func pauseChatModeForInterruption() {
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
        if activeVoiceMode == nil {
            if voiceRecognizer.isListening {
                voiceRecognizer.cancel()
            }
            bubbleController.endListening()
        }
        systemMonitor.isSelfRecordingVoice = (activeVoiceMode != nil)
        if isChatModeActive {
            setChatModePhase(.paused)
        }
    }

    private func setChatModePhase(_ phase: ChatModePhase) {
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

    private func maybeResumeChatListeningAfterTurn() {
        guard isChatModeActive, chatAwaitingDaemonTurn, chatDaemonTurnDone else { return }
        guard !audioManager.isBusy, !isShowcaseActive, activeVoiceMode == nil else { return }

        chatAwaitingDaemonTurn = false
        chatModeTurnTimeoutTask?.cancel()
        chatModeTurnTimeoutTask = nil
        chatIdleSince = Date()

        let delay = chatTurnHadAudio ? 0.42 : 1.65
        scheduleChatModeResumeListening(delay: delay)
    }

    private func scheduleChatModeResumeListening(delay: TimeInterval) {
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

    // MARK: - Quota & Settings & Visibility

    private func triggerShowQuota(forceRefresh: Bool = false, pinned: Bool = true) {
        let stale: Bool
        if let last = lastQuotaRefreshAt {
            stale = Date().timeIntervalSince(last) > 30.0
        } else {
            stale = true
        }
        let shouldRefresh = forceRefresh || latestQuota == nil || stale

        if let cached = latestQuota {
            bubbleController.showQuota(cached, isRefreshing: shouldRefresh && daemonConnected, pinned: pinned)
        } else {
            let placeholder = QuotaData(
                updatedAt: "",
                summary: daemonConnected ? "查询中…" : "离线预览",
                items: [
                    QuotaItem(label: "5h 窗口", percent: 92, resetAt: "--:--"),
                    QuotaItem(label: "每日配额", percent: 84, resetAt: "次日 00:00")
                ]
            )
            bubbleController.showQuota(placeholder, isRefreshing: daemonConnected, pinned: pinned)
        }

        guard shouldRefresh else { return }
        lastQuotaRefreshAt = Date()

        Task {
            if let refreshed = await daemon.refreshQuota() {
                self.latestQuota = refreshed
                self.lastQuotaRefreshAt = Date()
                self.bubbleController.updateQuotaIfShowing(refreshed, isRefreshing: false)
            } else if let state = await daemon.fetchState(), let q = state.quota {
                self.latestQuota = q
                self.lastQuotaRefreshAt = Date()
                self.bubbleController.updateQuotaIfShowing(q, isRefreshing: false)
            } else if let cached = self.latestQuota {
                self.bubbleController.updateQuotaIfShowing(cached, isRefreshing: false)
            }
        }
    }

    private func triggerShowSystemMonitor(forceRefresh: Bool = true) {
        if isManuallyHidden {
            isManuallyHidden = false
            statusBarController.isPetHidden = false
            syncPanelVisibility()
        }
        bubbleController.showSystemMonitor(systemMonitor.metrics, isRefreshing: forceRefresh)
        Task { [weak self] in
            guard let self = self else { return }
            let updated = await self.systemMonitor.refreshTopProcesses(force: forceRefresh)
            self.bubbleController.updateSystemMonitorIfShowing(updated, isRefreshing: false)
        }
    }

    private func handleSystemEventTrigger(_ trigger: SystemMonitor.SystemEventTrigger) {
        guard config.systemMonitorEnabled, !isShowcaseActive else { return }
        // Meeting quiet mode: report `meeting` state silently to daemon, never pop disturbing bubbles or sounds!
        if trigger.inMeeting && trigger.eventType != "meeting" {
            return
        }
        Task { [weak self] in
            guard let self = self else { return }
            if let resp = await self.daemon.sendSystemEvent(
                eventType: trigger.eventType,
                detail: trigger.detail,
                severity: trigger.severity,
                inMeeting: trigger.inMeeting,
                topProcess: trigger.topProcess,
                metrics: self.systemMonitor.metrics,
                force: false
            ) {
                if resp.ok && resp.suppressed != true && !self.isQuietMeetingActive {
                    if let effect = resp.effect, !effect.isEmpty {
                        self.petController.triggerBurstEffect(effect)
                    }
                }
                return
            }
            if !self.daemonConnected && !self.isQuietMeetingActive && trigger.eventType != "meeting" {
                self.showOfflineSystemFeedback(
                    eventType: trigger.eventType,
                    detail: trigger.detail,
                    inMeeting: trigger.inMeeting
                )
            }
        }
    }

    private func triggerTestSystemEvent(eventType: String, detail: String) {
        if isManuallyHidden {
            isManuallyHidden = false
            statusBarController.isPetHidden = false
            syncPanelVisibility()
        }
        stopLocalShowcase()

        // Briefly apply matching visual mood so the user immediately sees the aura/badge/motion preview
        let previewMood: String
        let previewBadge: String?
        let previewEffect: String
        switch eventType {
        case "overheat", "thermal_throttle", "cpu_high", "thermal_high":
            previewMood = "overheat"; previewBadge = "overheat"; previewEffect = "overheat"
        case "mem_stress", "swap_stress", "mem_high":
            previewMood = "mem_stress"; previewBadge = "mem_stress"; previewEffect = "overheat"
        case "low_battery", "battery_critical", "battery_low":
            previewMood = "low_battery"; previewBadge = "low_battery"; previewEffect = "low_battery"
        case "power_plugged", "battery_full":
            previewMood = "charging"; previewBadge = nil; previewEffect = "charging"
        case "offline", "network_offline":
            previewMood = "offline"; previewBadge = "offline"; previewEffect = "offline"
        case "headphones_connected", "headphone_connected", "music":
            previewMood = "music"; previewBadge = "music"; previewEffect = "music"
        case "meeting", "meeting_started":
            previewMood = "meeting"; previewBadge = "meeting"; previewEffect = "sparkle"
        case "wellness", "late_night", "sedentary_break":
            previewMood = "wellness"; previewBadge = nil; previewEffect = "wellness"
        default:
            previewMood = "normal"; previewBadge = nil; previewEffect = "sparkle"
        }

        var previewMetrics = systemMonitor.metrics
        previewMetrics.mood = previewMood
        if let badge = previewBadge {
            previewMetrics.badges = [badge]
        }
        if eventType == "headphones_connected" || eventType == "headphone_connected" {
            previewMetrics.headphonesConnected = true
        }
        petController.setSystemState(previewMetrics, enabled: true)
        petController.triggerBurstEffect(previewEffect)

        previewMoodResetTask?.cancel()
        previewMoodResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_500_000_000)
            guard !Task.isCancelled, let self = self else { return }
            self.previewMoodResetTask = nil
            self.petController.setSystemState(self.systemMonitor.metrics, enabled: self.config.systemMonitorEnabled)
        }

        if eventType == "meeting" || eventType == "meeting_started" {
            // In quiet meeting mode, only top pill `🤫 开会静音中` is shown — zero disturbing bubble or audio!
            bubbleController.clearBubbleStack()
            return
        }

        let sampleTopProc = (eventType == "overheat" || eventType == "cpu_high")
            ? (systemMonitor.metrics.topProcesses.first?.name ?? "node")
            : nil

        Task { [weak self] in
            guard let self = self else { return }
            if let resp = await self.daemon.sendSystemEvent(
                eventType: eventType,
                detail: detail,
                severity: "warn",
                inMeeting: false,
                topProcess: sampleTopProc,
                metrics: self.systemMonitor.metrics,
                force: true
            ), resp.ok {
                return
            }
            self.showOfflineSystemFeedback(eventType: eventType, detail: detail, inMeeting: false)
        }
    }

    private func showOfflineSystemFeedback(eventType: String, detail: String, inMeeting: Bool) {
        guard !inMeeting, eventType != "meeting", eventType != "meeting_started" else { return }
        let msg: String
        let state: PetState
        let emotion: String
        let category = SystemMonitor.category(forEvent: eventType)
        let actions: [String] = (category == "perf")
            ? ["top_procs", "snooze_1h", "dismiss"]
            : ["snooze_1h", "dismiss"]

        switch eventType {
        case "overheat", "cpu_high":
            msg = "好烫好烫！CPU 负载飙高啦（\(detail.isEmpty ? "高负载" : detail)），快看看是谁在吃资源！"
            state = .error; emotion = "worried"
        case "thermal_throttle", "thermal_high":
            msg = "机身明显发烫触发降频啦（\(detail.isEmpty ? "过热降频" : detail)），让电脑歇口气吧🔥"
            state = .error; emotion = "worried"
        case "swap_stress", "mem_stress", "mem_high":
            msg = "内存与 Swap 吃紧啦（\(detail.isEmpty ? "高内存压力" : detail)），要不要关掉几个后台大户？"
            state = .error; emotion = "worried"
        case "battery_critical":
            msg = "紧急告警！电量跌破 10%（仅剩 \(detail.isEmpty ? "9%" : detail)），再不插电就要关机啦🪫"
            state = .error; emotion = "worried"
        case "low_battery", "battery_low":
            msg = "电量只剩 \(detail.isEmpty ? "低电量" : detail) 啦，快给电脑插上电源吧！"
            state = .error; emotion = "worried"
        case "power_plugged":
            msg = "⚡ 能量注入！插上电源满血复活啦~"
            state = .happy; emotion = "happy"
        case "power_unplugged":
            msg = "拔掉电源切到电池供电咯（\(detail.isEmpty ? "电池模式" : detail)），记得留意电量哦~"
            state = .idle; emotion = "neutral"
        case "battery_full":
            msg = "🔋 电量 100% 充满啦，随时可以带着电脑出发✨"
            state = .happy; emotion = "happy"
        case "offline", "network_offline":
            msg = "呜哇！断网啦，快检查一下 Wi-Fi 或代理吧！"
            state = .error; emotion = "worried"
        case "network_restored", "network_online":
            msg = "📶 网络恢复连接啦！我们继续冲鸭✨"
            state = .happy; emotion = "happy"
        case "headphones_connected", "headphone_connected":
            msg = "🎧 检测到连上 \(detail.isEmpty ? "蓝牙耳机" : detail) 啦！我也同步戴上小耳机陪你听~"
            state = .happy; emotion = "happy"
        case "display_connected":
            msg = "🖥️ 外接大屏接入成功（\(detail.isEmpty ? "多屏工作台" : detail)），视野瞬间开阔！"
            state = .happy; emotion = "happy"
        case "wake_greeting", "system_wake":
            msg = "\(detail.isEmpty ? "欢迎回来" : detail)！新的一段编码时光开始咯✨"
            state = .happy; emotion = "happy"
        case "welcome_back":
            msg = "你回来啦！等你好久咯，准备好继续大展身手了吗✨"
            state = .happy; emotion = "happy"
        case "wellness", "sedentary_break":
            msg = "已经连着专注 \(detail.isEmpty ? "90 分钟" : detail) 啦，起身喝口水活动一下肩膀吧☕"
            state = .idle; emotion = "shy"
        case "late_night":
            msg = "已经\(detail.isEmpty ? "凌晨一点多" : detail)啦…代码明天再写，快去睡觉养精神好不好🌙"
            state = .sleeping; emotion = "sleepy"
        default:
            msg = "检测到电脑状态变化：\(detail.isEmpty ? eventType : detail)"
            state = .idle; emotion = "neutral"
        }
        petController.setState(state, emotion: emotion)
        bubbleController.showBubble(BubblePayload(
            text: msg,
            emotion: emotion,
            ttlMs: 8500,
            kind: "system",
            systemEvent: eventType,
            category: category,
            actions: actions
        ))
    }

    private func activateImported3DPack(importedPack: PackInfo?, fallbackPackId: String?) async {
        // Refresh full packs & state from daemon so newly written pack.json is registered everywhere
        await syncAllFromDaemon()

        let targetPackId = importedPack?.id ?? fallbackPackId ?? config.packId
        if let importedPack = importedPack, !packs.contains(where: { $0.id == importedPack.id }) {
            packs.insert(importedPack, at: 0)
            statusBarController.packs = packs
        }

        guard !targetPackId.isEmpty else {
            pushSettingsData()
            return
        }

        let resolvedPack = packs.first(where: { $0.id == targetPackId }) ?? importedPack
        let displayName = resolvedPack?.name ?? targetPackId

        if config.packId != targetPackId {
            applyConfigPatch(["packId": targetPackId])
        } else {
            // Force reload on PetPanelController even if daemon already switched config.packId
            petController.setPack(
                packId: targetPackId,
                archetype: resolvedPack?.resolvedArchetype,
                daemonBaseURL: daemon.baseURL.absoluteString
            )
            syncActivePackIdentity()
        }

        pushSettingsData()
        settingsController.notifyImport3DResult(
            ok: true,
            message: "🎉 导入成功！已立即切换至 3D 桌宠「\(displayName)」",
            packId: targetPackId
        )

        if isManuallyHidden {
            isManuallyHidden = false
            statusBarController.isPetHidden = false
            syncPanelVisibility()
        }
        petController.triggerBurstEffect("happy")
        if !isQuietMeetingActive {
            bubbleController.showToast("🧊 已切换至 3D 桌宠：\(displayName)", duration: 2.6)
        }
    }

    private func openSettingsWindow(tab: String? = nil) {
        pushSettingsData()
        settingsController.show(tab: tab)
        Task {
            await syncAllFromDaemon()
        }
    }

    private func pushSettingsData() {
        settingsController.updateData(
            config: config,
            personas: personas,
            voices: voices,
            packs: packs,
            daemonConnected: daemonConnected,
            health: latestHealth,
            hotkeyStatuses: hotkeyManager.registrationStatuses,
            daemonBaseURL: daemon.baseURL.absoluteString
        )
    }

    private func syncPanelVisibility() {
        petController.setManuallyHidden(isManuallyHidden)
        petController.setAutoHidden(isAutoHidden)
        bubbleController.setSuppressed(isManuallyHidden || isAutoHidden)
    }

    private func showOfflineInteractionFeedback(action: String, count: Int) {
        switch action {
        case "poke":
            petController.setState(.jealous, emotion: "tsundere")
            bubbleController.showBubble(BubblePayload(
                text: count >= 4 ? "呜哇别一直戳人家啦！再戳要生气了哦💢" : "喂！戳我干嘛，代码写完了吗~",
                emotion: "tsundere",
                ttlMs: 3600
            ))
        case "double_click":
            triggerShowQuota()
        default:
            petController.setState(.happy, emotion: "shy")
            bubbleController.showBubble(BubblePayload(
                text: "摸摸头什么的……才、才没有很开心呢♥",
                emotion: "shy",
                ttlMs: 3600
            ))
        }
    }

    // MARK: - Expression & Motion Carousel Showcase

    private func toggleShowcase() {
        if isShowcaseActive {
            stopShowcase()
        } else {
            startShowcase()
        }
    }

    private func startShowcase() {
        if isManuallyHidden {
            isManuallyHidden = false
            statusBarController.isPetHidden = false
            syncPanelVisibility()
        }
        if activeVoiceMode != nil {
            cancelVoiceCapture()
        }
        audioManager.bargeIn()
        stopLocalShowcase()

        if daemonConnected {
            Task { [weak self] in
                guard let self = self else { return }
                let resp = await self.daemon.startShowcase()
                if let resp = resp, resp.ok {
                    if resp.suppressed == true && resp.reason == "approval_pending" {
                        self.bubbleController.showToast("🛡️ 请先处理当前审批确认卡", duration: 2.0)
                    }
                    return
                }
                self.startLocalShowcase()
            }
        } else {
            startLocalShowcase()
        }
    }

    private func stopShowcase() {
        let hadLocal = (localShowcaseTask != nil)
        stopLocalShowcase()
        if daemonConnected && isDaemonShowcaseActive {
            Task { [weak self] in
                _ = await self?.daemon.stopShowcase()
            }
        } else if hadLocal {
            petController.setState(lastDaemonState)
            statusBarController.updateIcon(state: lastDaemonState, connected: daemonConnected)
            bubbleController.showBubble(BubblePayload(
                text: "表情动作演示已停止~",
                emotion: "neutral",
                ttlMs: 2600,
                kind: "status"
            ))
        }
        syncShowcaseUI()
    }

    private func startLocalShowcase() {
        stopLocalShowcase()
        let steps: [(state: PetState, title: String, motion: String, line: String, emotion: String)] = [
            (.idle, "待机", "轻柔呼吸", "平时我就这样乖乖呼吸待命，等主人随时叫我哦~", "neutral"),
            (.thinking, "思考中", "歪头星环", "遇到问题时会轻轻歪头，头顶亮起星光努力思考！", "neutral"),
            (.working, "工作中", "雀跃弹跳", "工具跑起来的时候会哒哒哒弹跳，紧盯每一步进度~", "happy"),
            (.speaking, "说话中", "开口律动", "跟主人聊天时不仅会摇头晃脑，还会冒出小音符♪", "happy"),
            (.approval, "等待审批", "警觉跃起", "发现高风险命令会立刻警觉跃起，亮起金色警戒环🛡️", "worried"),
            (.happy, "开心", "欢呼跳跃", "任务大功告成或被摸头时，就会开心跳起来撒爱心啦♥", "happy"),
            (.jealous, "吃醋中", "炸毛抖动", "要是看见你偷偷切去用别的 AI，\(activeSelfName)当场炸毛盯人💢", "jealous"),
            (.error, "出错啦", "委屈垂头", "遇到报错会委屈垂下头冒冷汗，陪你一起排查💧", "worried"),
            (.sleeping, "打盹中", "闭目酣睡", "长时间没动静就会乖乖缩起来打盹冒 Zzz，随时叫醒我哦~", "sleepy")
        ]

        localShowcaseTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            self.syncShowcaseUI()

            for (index, step) in steps.enumerated() {
                if Task.isCancelled { return }
                self.petController.setState(step.state, emotion: step.emotion)
                self.statusBarController.updateIcon(state: step.state, connected: self.daemonConnected)
                self.bubbleController.showBubble(BubblePayload(
                    text: "【\(index + 1)/\(steps.count) \(step.title) · \(step.motion)】\(step.line)",
                    emotion: step.emotion,
                    ttlMs: 3200,
                    kind: "showcase"
                ))
                try? await Task.sleep(nanoseconds: 2_400_000_000)
                if Task.isCancelled { return }
            }

            self.localShowcaseTask = nil
            self.syncShowcaseUI()
            self.petController.setState(self.lastDaemonState)
            self.statusBarController.updateIcon(state: self.lastDaemonState, connected: self.daemonConnected)
            self.bubbleController.showBubble(BubblePayload(
                text: "✨ 全套 \(steps.count) 种表情动作展示完毕！摸摸头、戳一戳或按住 ⌥Space 随时叫\(self.activeSelfName)~",
                emotion: "happy",
                ttlMs: 4500,
                kind: "status"
            ))
        }
        syncShowcaseUI()
    }

    private func stopLocalShowcase() {
        if let task = localShowcaseTask {
            task.cancel()
            localShowcaseTask = nil
            syncShowcaseUI()
        }
    }

    private func syncShowcaseUI() {
        let active = isShowcaseActive
        petController.setShowcaseActive(active)
        statusBarController.isShowcaseActive = active
        settingsController.updateShowcaseActive(active)
    }
}
