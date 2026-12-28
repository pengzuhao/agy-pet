import Foundation
import AppKit

/// Lock-protected mirror of `AppDelegate.activeStreamingSpeechGen` so `@Sendable` binary
/// WebSocket PCM callbacks read the current turn generation without hopping to `MainActor`.
private final class ThreadSafeStreamGen: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func get() -> UInt64 {
        lock.withLock { value }
    }

    func set(_ newValue: UInt64) {
        lock.withLock { value = newValue }
    }
}

@MainActor
extension AppDelegate {
    nonisolated static func streamPrebufferMs(forKind kind: String?) -> Int {
        if kind == "report" {
            return 800
        }
        return 240
    }

    func wirePetAndBubbleCallbacks() {
        // Pet -> Bubble, VoiceCapsule & DetailCard anchor & interactions
        petController.onFrameChanged = { [weak self] frame in
            guard let self = self else { return }
            self.bubbleController.updateAnchor(petFrame: frame, bubbleOffsetY: self.petController.bubbleOffsetY)
            self.voiceCapsuleController.updateAnchor(petFrame: frame)
            self.detailCardController.updateAnchor(petFrame: frame)
        }

        petController.onScaleChangedByGesture = { [weak self] newScale in
            guard let self = self else { return }
            let clamped = ScalePreset.clamp(newScale)
            self.config.scale = clamped
            var patch: [String: Any] = ["scale": clamped]
            if self.config.bubbleScaleLinked {
                let bClamped = ScalePreset.scaledBubble(scale: clamped, ratio: self.config.bubbleScaleRatio)
                self.config.bubbleScale = bClamped
                self.bubbleController.setBubbleScale(bClamped)
                patch["bubbleScale"] = bClamped
                patch["bubbleScaleRatio"] = self.config.bubbleScaleRatio
            }
            self.statusBarController.currentConfig = self.config
            self.settingsController.updateConfig(self.config)
            let petPct = Int((clamped * 100).rounded())
            let bubblePct = Int((self.config.bubbleScale * 100).rounded())
            let msg: String
            if self.config.bubbleScaleLinked {
                msg = (abs(self.config.bubbleScaleRatio - 1.0) >= 0.02)
                    ? "✦ 人物 \(petPct)% · 气泡 \(bubblePct)%（自定义比例联动）"
                    : "✦ 人物尺寸 \(petPct)%（气泡等比例联动）"
            } else {
                msg = "✦ 人物尺寸 \(petPct)%"
            }
            self.bubbleController.showToast(msg, duration: 1.2)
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
            self?.toggleChatMode(source: .petButton)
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
            self?.statusBarController.isEdgeDocked = docked
        }
        let initiallyDocked = (petController.dockedEdge != .none)
        bubbleController.setEdgeDockedSpeechMuted(initiallyDocked)
        statusBarController.isEdgeDocked = initiallyDocked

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
            self?.resolveApprovalAndRefresh(requestId: requestId, decision: decision)
        }

        bubbleController.onJumpToApprovalAgent = { [weak self] agent, workspace in
            guard let self = self else { return }
            self.daemon.focusAgentApp(agent: agent, workspace: workspace)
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
                self.stopAllSpeech(clearBubbles: false)
                self.bubbleController.endVoiceChatStage()
            }
        }

        bubbleController.onStopSpeechRequested = { [weak self] in
            self?.stopAllSpeech(clearBubbles: false)
        }

        bubbleController.onManualCommitUtteranceRequested = { [weak self] in
            self?.forceCommitCurrentChatUtterance()
        }

        bubbleController.onManualExtendWaitRequested = { [weak self] in
            self?.extendCurrentChatWait()
        }

        bubbleController.onOpenTranscriptDrawerRequested = { [weak self] in
            self?.openTranscriptDrawer(initialFilter: .interrupted)
        }

        bubbleController.onResetSpeakerLockRequested = { [weak self] in
            self?.resetChatSpeakerLock(reason: "manual", notifyUser: true)
        }

        bubbleController.onToggleSpeakerGuestBypassRequested = { [weak self] in
            guard let self = self else { return }
            let nextGuest = !self.config.speakerGuestBypass
            self.applyConfigPatch(["speakerGuestBypass": nextGuest])
        }
    }

    func wireMonitorCallbacks() {

        // Foreground App Watcher
        appWatcher.onJealousyTriggered = { [weak self] appName in
            guard let self = self,
                  !Self.shouldSuppressJealousyTrigger(
                      isShowcaseActive: self.isShowcaseActive,
                      isQuietMeetingActive: self.isQuietMeetingActive,
                      isChatModeActive: self.isChatModeActive,
                      isScreenLocked: self.voiceEngine.isScreenLockedNow,
                      hasActiveVoiceMode: self.activeVoiceMode != nil,
                      isDictationRecording: self.isDictationRecording
                  ) else {
                return
            }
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
            return self.voiceRecognizer.isListening
                || self.voiceEngine.isCapturing
                || self.voiceEngine.isPlayingStream
                || self.activeVoiceMode != nil
                || self.isDictationRecording
                || self.isOwnerVoiceEnrolling
                || self.chatModePhase == .listening
        }

        systemMonitor.onMeetingStateChanged = { [weak self] inMeeting in
            guard let self = self else { return }
            let quietMeeting = inMeeting && self.config.systemMonitorEnabled && self.config.monitorSceneEnabled
            self.updateVoiceEngineMeetingFlag(quietMeeting)
            if quietMeeting {
                // Immediately enter quiet companion mode: silence audio & dismiss non-approval bubbles!
                let meetingGen = self.activeVoiceTurnGen
                let streamPlayedMs = self.voiceEngine.stopStreamPlayback(reason: "meeting", abortedGen: meetingGen)
                if meetingGen > self.lastCompletedVoiceTurnGen {
                    self.lastCompletedVoiceTurnGen = meetingGen
                }
                if self.audioManager.playbackState.isActive || streamPlayedMs > 0 {
                    self.audioManager.bargeIn()
                    Task { await self.daemon.sendBargeIn(gen: meetingGen, playedMs: streamPlayedMs) }
                }
                if self.isChatModeActive {
                    self.pauseChatModeForInterruption(reason: .meeting)
                }
                if !self.bubbleController.isShowingQuota && !self.bubbleController.isShowingSystem {
                    self.bubbleController.clearBubbleStack()
                }
            } else {
                self.chatPauseReasons.remove(.meeting)
            }
            if self.previewMoodResetTask == nil {
                self.petController.setSystemState(self.systemMonitor.metrics, enabled: self.config.systemMonitorEnabled)
            }
            let snapMetrics = self.systemMonitor.metrics
            Task { [weak self] in
                await self?.daemon.sendSystemSnapshot(snapMetrics)
            }
        }

        systemMonitor.hasActiveMetricsConsumer = { [weak self] in
            guard let self = self else { return false }
            return self.bubbleController.isShowingSystem || self.settingsController.isShowingSecurityTab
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
    }

    func wireDaemonCallbacks() {
        let streamingGenMirror = ThreadSafeStreamGen()

        // Daemon SSE Callbacks
        daemon.onConnectionChanged = { [weak self] connected in
            guard let self = self else { return }
            self.daemonConnected = connected
            if !connected {
                self.isDaemonShowcaseActive = false
                self.syncShowcaseUI()
                self.activeVoiceTurnGen = 0
                self.lastCompletedVoiceTurnGen = 0
                self.activeStreamingSpeechGen = 0
                streamingGenMirror.set(0)
                self.voiceEngine.resetPlaybackGenerationState()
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
            guard let self = self else { return }
            if self.isChatModeActive {
                self.pauseChatModeForInterruption(reason: .approval)
            }
            self.stopLocalShowcase()
            self.isDaemonShowcaseActive = false
            self.syncShowcaseUI()
            self.lastDaemonState = .approval
            self.petController.setState(.approval, emotion: "worried")
            self.statusBarController.updateIcon(state: .approval, connected: self.daemonConnected)
            self.bubbleController.showApproval(req)
        }

        daemon.onApprovalResolved = { [weak self] resolved in
            guard let self = self else { return }
            self.bubbleController.resolveApproval(requestId: resolved.requestId)
            self.refreshApprovalsAfterResolution()
            let shouldResume = Self.shouldResumeChatAfterApprovalResolved(
                phase: self.chatModePhase,
                pauseReasons: self.chatPauseReasons,
                isShowcaseActive: self.isShowcaseActive,
                isQuietMeetingActive: self.isQuietMeetingActive,
                isScreenLocked: self.voiceEngine.isScreenLockedNow,
                hasActiveVoiceMode: self.activeVoiceMode != nil,
                isDictationRecording: self.isDictationRecording
            )
            self.chatPauseReasons.remove(.approval)
            if shouldResume {
                self.chatIdleSince = Date()
                self.scheduleChatModeResumeListening(delay: 0.65)
            }
        }

        daemon.onAudioPlay = { [weak self] audio in
            guard let self = self else { return }
            // Reject stale SSE WAV playback from an already-completed or superseded voice turn generation
            if Self.shouldDropStaleAudioPlay(
                eventGen: audio.gen,
                activeVoiceTurnGen: self.activeVoiceTurnGen,
                lastCompletedVoiceTurnGen: self.lastCompletedVoiceTurnGen
            ) {
                let staleGen = UInt64(max(0, audio.gen ?? 0))
                self.voiceEngine.logStaleStreamEvent("drop_audio_play_stale", gen: staleGen)
                VoiceDiagnostics.log(
                    "audio_play_dropped",
                    fields: "reason=stale_gen id=\(audio.id) gen=\(staleGen) activeGen=\(self.activeVoiceTurnGen) completedGen=\(self.lastCompletedVoiceTurnGen)"
                )
                return
            }
            // Meeting quiet mode: strict zero sound & zero unsolicited bubble during meetings,
            // but always allow audio replies to an explicit user-initiated voice turn!
            let inExplicitVoiceReply = self.activeVoiceMode != nil || self.isChatModeActive || Date() < self.userVoiceReplyGraceUntil
            if self.isQuietMeetingActive && !inExplicitVoiceReply {
                return
            }
            let userActivelySpeaking = !self.chatLastTranscriptCoreText.isEmpty
                || (self.chatVADHasDetectedSpeech && self.chatVADSpeechDurationMs >= 250)
            if Self.shouldYieldBackgroundReport(
                kind: audio.kind,
                isChatModeActive: self.isChatModeActive,
                chatModePhase: self.chatModePhase,
                chatAwaitingDaemonTurn: self.chatAwaitingDaemonTurn,
                userActivelySpeaking: userActivelySpeaking,
                hasActiveVoiceMode: self.activeVoiceMode != nil,
                isDictationRecording: self.isDictationRecording
            ) {
                VoiceDiagnostics.log(
                    "audio_play_dropped",
                    fields: "reason=report_yielded id=\(audio.id) awaiting=\(self.chatAwaitingDaemonTurn) speaking=\(userActivelySpeaking)"
                )
                return
            }
            if Self.shouldYieldBackgroundCue(
                gen: audio.gen,
                text: audio.text,
                cue: audio.cue,
                kind: audio.kind,
                isChatModeActive: self.isChatModeActive,
                chatModePhase: self.chatModePhase,
                chatAwaitingDaemonTurn: self.chatAwaitingDaemonTurn,
                hasActiveVoiceMode: self.activeVoiceMode != nil,
                isDictationRecording: self.isDictationRecording
            ) {
                VoiceDiagnostics.log(
                    "audio_play_dropped",
                    fields: "reason=background_cue_yielded id=\(audio.id) cue=\(audio.cue ?? "") phase=\(self.chatModePhase.rawValue)"
                )
                return
            }
            if let g = audio.gen, g > 0 {
                let genU64 = UInt64(g)
                if genU64 > self.activeVoiceTurnGen {
                    self.activeVoiceTurnGen = genU64
                }
            }
            let trimmedText = (audio.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedText.isEmpty, let text = audio.text {
                VoiceDiagnostics.log(
                    "audio_play",
                    fields: "id=\(audio.id) gen=\(audio.gen ?? 0) kind=\(audio.kind ?? "") cue=\(audio.cue ?? "") url=\(audio.url) text=\(text)"
                )
            } else if let cue = audio.cue, !cue.isEmpty {
                VoiceDiagnostics.log(
                    "audio_play",
                    fields: "id=\(audio.id) gen=\(audio.gen ?? 0) kind=\(audio.kind ?? "") cue=\(cue) url=\(audio.url)"
                )
            }
            // Secondary Swift-side mute gate: never enqueue or play audio when TTS is disabled.
            if !self.config.ttsEnabled {
                if let text = audio.text, !text.isEmpty, audio.url.isEmpty {
                    let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                    let resolvedKind = (audio.kind == "report") ? "report" : "speech"
                    self.bubbleController.pushBubble(BubblePayload(
                        id: "audio-\(audio.id)",
                        text: text,
                        emotion: audio.emotion ?? "neutral",
                        ttlMs: dynamicTTL,
                        kind: resolvedKind
                    ))
                }
                return
            }
            if self.isChatModeActive && self.chatAwaitingDaemonTurn && audio.kind != "report" && !audio.url.isEmpty {
                self.chatTurnHadAudio = true
                self.chatActiveThinkingUtterance = ""
                self.chatPendingSupplementParts.removeAll()
                self.chatSupplementRecoveryCount = 0
                self.chatSupplementSuppressUntil = .distantPast
                if self.chatModePhase == .thinking {
                    self.setChatModePhase(.speaking)
                }
            }
            if audio.url.isEmpty, let text = audio.text, !text.isEmpty {
                let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                let resolvedKind = (audio.kind == "report") ? "report" : "speech"
                self.bubbleController.pushBubble(BubblePayload(
                    id: "audio-\(audio.id)",
                    text: text,
                    emotion: audio.emotion ?? "neutral",
                    ttlMs: dynamicTTL,
                    kind: resolvedKind
                ))
                return
            }
            // Coordinate with VoiceSessionEngine so legacy SSE WAV playback never overlaps active PCM streaming
            if audio.interrupt && self.voiceEngine.isPlayingStream {
                _ = self.voiceEngine.stopStreamPlayback(reason: "legacy_audio_interrupt")
            }
            self.audioManager.enqueue(audio)
        }

        daemon.onAudioStop = { [weak self] stop in
            guard let self = self else { return }
            if let stopGen = stop.gen, stopGen > 0 {
                if self.activeVoiceTurnGen > 0 && stopGen < self.activeVoiceTurnGen {
                    self.voiceEngine.logStaleStreamEvent("drop_audio_stop_older", gen: stopGen)
                    return
                }
                if stopGen > self.lastCompletedVoiceTurnGen {
                    self.lastCompletedVoiceTurnGen = stopGen
                }
            }
            // Deduplicate dual SSE + /ws/voice audio_stop delivery
            let stopKey = "\(stop.gen ?? 0)|\(stop.reason ?? "barge_in")"
            let now = Date()
            if stopKey == self.lastHandledAudioStopKey && now.timeIntervalSince(self.lastHandledAudioStopAt) < 0.6 {
                return
            }
            self.lastHandledAudioStopKey = stopKey
            self.lastHandledAudioStopAt = now

            _ = self.voiceEngine.stopStreamPlayback(reason: stop.reason ?? "audio_stop", abortedGen: stop.gen)
            self.audioManager.bargeIn()
        }

        daemon.onStreamTTSStart = { [weak self] evt in
            guard let self = self else { return }
            let inExplicitVoiceReply = self.activeVoiceMode != nil || self.isChatModeActive || Date() < self.userVoiceReplyGraceUntil
            if self.isQuietMeetingActive && !inExplicitVoiceReply {
                streamingGenMirror.set(0)
                return
            }
            if !self.config.ttsEnabled {
                streamingGenMirror.set(0)
                if let text = evt.text, !text.isEmpty {
                    let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                    self.bubbleController.pushBubble(BubblePayload(
                        id: "stream-\(evt.id)",
                        text: text,
                        emotion: evt.emotion ?? "neutral",
                        ttlMs: dynamicTTL,
                        kind: evt.kind ?? "speech"
                    ))
                }
                return
            }
            // Reject stale streaming starts from an older or already-completed/aborted turn
            if evt.gen > 0 {
                if evt.gen <= self.lastCompletedVoiceTurnGen {
                    self.voiceEngine.logStaleStreamEvent("drop_stream_tts_start_completed", gen: evt.gen)
                    return
                }
                if self.activeVoiceTurnGen > 0 && evt.gen < self.activeVoiceTurnGen {
                    self.voiceEngine.logStaleStreamEvent("drop_stream_tts_start_older", gen: evt.gen)
                    return
                }
            }
            // Never let a background task report (`kind == "report"`) kill active user speech capture,
            // hijack `chatAwaitingDaemonTurn`, or wipe `chatActiveThinkingUtterance`/`chatPendingSupplementParts`.
            let userActivelySpeaking = !self.chatLastTranscriptCoreText.isEmpty
                || (self.chatVADHasDetectedSpeech && self.chatVADSpeechDurationMs >= 250)
            if Self.shouldYieldBackgroundReport(
                kind: evt.kind,
                isChatModeActive: self.isChatModeActive,
                chatModePhase: self.chatModePhase,
                chatAwaitingDaemonTurn: self.chatAwaitingDaemonTurn,
                userActivelySpeaking: userActivelySpeaking,
                hasActiveVoiceMode: self.activeVoiceMode != nil,
                isDictationRecording: self.isDictationRecording
            ) {
                streamingGenMirror.set(0)
                VoiceDiagnostics.log(
                    "stream_report_yielded",
                    fields: "gen=\(evt.gen) awaiting=\(self.chatAwaitingDaemonTurn) speaking=\(userActivelySpeaking) phase=\(self.chatModePhase.rawValue)"
                )
                return
            }

            if evt.gen > self.activeVoiceTurnGen {
                self.activeVoiceTurnGen = evt.gen
            }
            // Coordinate with legacy AudioManager so WAV clips never speak over streaming PCM
            if evt.interrupt && self.audioManager.isBusy {
                self.audioManager.bargeIn()
            }
            let isNewTurnSpeech = evt.interrupt || (evt.gen > 0 && evt.gen != self.activeStreamingSpeechGen)
            if isNewTurnSpeech {
                self.activeStreamingSpeechText = ""
            }
            self.activeStreamingSpeechGen = evt.gen
            streamingGenMirror.set(evt.gen)
            self.chatPostPlaybackWatchdogTask?.cancel()
            self.chatPostPlaybackWatchdogTask = nil

            // If an unsolicited streaming speech turn (e.g. completed background task report or
            // delayed reply) starts while continuous chat is actively listening (and user is NOT speaking),
            // pause mic capture cleanly and arm automatic post-playback resume so the chat stage NEVER
            // gets stuck in `.speaking` after playback ends.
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
            }

            if let rawText = evt.text?.trimmingCharacters(in: .whitespacesAndNewlines), !rawText.isEmpty {
                VoiceDiagnostics.log(
                    "tts_play",
                    fields: "gen=\(evt.gen) kind=\(evt.kind ?? "") voice=\(self.config.voiceId) sr=\(evt.sampleRate) text=\(rawText)"
                )
                if self.activeStreamingSpeechText.isEmpty {
                    self.activeStreamingSpeechText = rawText
                } else if !self.activeStreamingSpeechText.contains(rawText) {
                    self.activeStreamingSpeechText = "\(self.activeStreamingSpeechText) \(rawText)"
                }
                if self.bubbleController.isShowingVoiceChatStage {
                    // Keep multi-sentence streaming stage text cumulative and consistent with activeStreamingSpeechText
                    self.bubbleController.updateChatSpeakingText(self.activeStreamingSpeechText)
                } else {
                    let dynamicTTL = max(6500, min(16000, rawText.count * 200 + 3000))
                    self.bubbleController.pushBubble(BubblePayload(
                        id: "stream-\(evt.id)",
                        text: rawText,
                        emotion: evt.emotion ?? "neutral",
                        ttlMs: dynamicTTL,
                        kind: evt.kind ?? "speech"
                    ))
                }
                self.recordAssistantTranscriptChunk(gen: evt.gen, text: rawText, level: evt.level)
            }
            if self.isChatModeActive && self.chatAwaitingDaemonTurn && evt.kind != "report" {
                self.chatTurnHadAudio = true
                self.chatActiveThinkingUtterance = ""
                self.chatPendingSupplementParts.removeAll()
                self.chatSupplementRecoveryCount = 0
                self.chatSupplementSuppressUntil = .distantPast
                if self.chatModePhase == .thinking {
                    self.setChatModePhase(.speaking)
                }
            } else if self.isChatModeActive && self.chatModePhase != .speaking && self.activeVoiceMode == nil && !self.isDictationRecording {
                self.chatPausedForExternalAudio = true
                self.setChatModePhase(.speaking)
            }
            let prebufferMs = Self.streamPrebufferMs(forKind: evt.kind)
            self.voiceEngine.beginStreamPlayback(
                gen: evt.gen,
                sampleRate: evt.sampleRate,
                channels: evt.channels,
                interrupt: evt.interrupt,
                prebufferMs: prebufferMs
            )
            self.syncAppNapPrevention()
        }

        daemon.onVoiceStreamPCMChunk = { [weak self] pcmChunk in
            guard let self = self else { return }
            let streamGen = streamingGenMirror.get()
            guard streamGen > 0 else { return }
            self.voiceEngine.enqueueStreamPCM(pcmChunk, gen: streamGen)
        }

        daemon.onStreamTTSEnd = { [weak self] evt in
            guard let self = self else { return }
            if evt.gen > 0 {
                if self.activeVoiceTurnGen > 0 && evt.gen < self.activeVoiceTurnGen {
                    self.voiceEngine.logStaleStreamEvent("drop_stream_tts_end_older", gen: evt.gen)
                    return
                }
                if evt.gen <= self.lastCompletedVoiceTurnGen && !self.voiceEngine.isActivePlayingGen(evt.gen) {
                    self.voiceEngine.logStaleStreamEvent("drop_stream_tts_end_completed", gen: evt.gen)
                    return
                }
            }
            self.voiceEngine.finishStreamPlayback(gen: evt.gen)
            self.syncAppNapPrevention()
        }

        daemon.onVoiceDetailCard = { [weak self] card in
            guard let self = self else { return }
            // Deduplicate dual SSE + /ws/voice detail_card delivery
            if let existing = self.detailCardCache[card.id], existing == card {
                return
            }
            if let latest = self.latestDetailCard,
               card.gen > 0,
               latest.gen == card.gen,
               latest.title == card.title,
               latest.markdownBody == card.markdownBody {
                return
            }
            self.latestDetailCard = card
            self.cacheDetailCard(card)
            self.attachDetailCardToTranscript(card)
            self.onVoiceDetailCardReceived?(card)
        }

        daemon.onVoiceDegraded = { [weak self] evt in
            guard let self = self else { return }
            // Deduplicate dual SSE + /ws/voice degraded notifications
            let degKey = "\(evt.gen)|\(evt.reason)|\(evt.engine)|\(evt.message)"
            let now = Date()
            if degKey == self.lastHandledVoiceDegradedKey && now.timeIntervalSince(self.lastHandledVoiceDegradedAt) < 2.0 {
                return
            }
            self.lastHandledVoiceDegradedKey = degKey
            self.lastHandledVoiceDegradedAt = now

            let msg = evt.message.isEmpty ? "本地语音引擎已降级" : evt.message
            self.onVoiceDegraded?(true, msg)
        }

        daemon.onVoiceTurnDone = { [weak self] done in
            guard let self = self else { return }
            // Strict generation validation: reject stale or duplicate turn_done events (including dual SSE + WS)
            // so an old turn can NEVER reopen the mic prematurely or cause echo loops!
            if done.gen > 0 {
                if self.activeVoiceTurnGen > 0 && done.gen < self.activeVoiceTurnGen {
                    return
                }
                if done.gen <= self.lastCompletedVoiceTurnGen {
                    return
                }
                self.lastCompletedVoiceTurnGen = done.gen
            } else {
                let zeroKey = "\(done.hasAudio)|\(done.route)"
                let now = Date()
                if zeroKey == self.lastHandledZeroGenTurnDoneKey && now.timeIntervalSince(self.lastHandledZeroGenTurnDoneAt) < 0.8 {
                    return
                }
                self.lastHandledZeroGenTurnDoneKey = zeroKey
                self.lastHandledZeroGenTurnDoneAt = now
            }
            // Ensure streaming playback drains cleanly even if an earlier WS `stream_tts_end`
            // frame was dropped or reordered behind SSE `voice_turn_done`.
            if self.voiceEngine.isActivePlayingGen(done.gen) {
                self.voiceEngine.finishStreamPlayback(gen: done.gen)
            }
            self.chatPostPlaybackWatchdogTask?.cancel()
            self.chatPostPlaybackWatchdogTask = nil

            guard self.isChatModeActive else { return }
            if self.chatAwaitingDaemonTurn {
                self.chatDaemonTurnDone = true
                if done.hasAudio {
                    self.chatTurnHadAudio = true
                }
                if done.route == "ignored" {
                    self.chatAwaitingDaemonTurn = false
                    self.chatModeTurnTimeoutTask?.cancel()
                    self.chatModeTurnTimeoutTask = nil
                    let ignoredText = self.chatActiveThinkingUtterance
                    self.chatActiveThinkingUtterance = ""
                    if !ignoredText.isEmpty {
                        self.removeLatestUserTranscriptIfMatches(ignoredText)
                    }
                    self.petController.setState(self.lastDaemonState)
                    VoiceDiagnostics.log("bystander_filtered", fields: "stage=sse_done gen=\(done.gen)")
                    self.scheduleChatModeResumeListening(delay: 0.22)
                    return
                }
                if done.route == "showcase" {
                    self.chatAwaitingDaemonTurn = false
                    self.chatModeTurnTimeoutTask?.cancel()
                    self.chatPauseReasons.insert(.showcase)
                    self.setChatModePhase(.paused)
                    return
                }
                self.maybeResumeChatListeningAfterTurn()
            } else {
                // Non-awaited turn (e.g. background task report or delayed reply after stop/timeout):
                // if audio already finished and chat stage is still parked in `.speaking`, resume listening.
                self.maybeResumeChatListeningAfterTurn()
            }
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
                    pid: cur.pid,
                    parentPid: cur.parentPid,
                    exePath: cur.exePath,
                    lsConnected: lsConnected,
                    ttsStatus: cur.ttsStatus,
                    sttStatus: cur.sttStatus,
                    companionStatus: cur.companionStatus,
                    petWindowEnabled: cur.petWindowEnabled,
                    systemMonitorEnabled: cur.systemMonitorEnabled,
                    runtimeMode: cur.runtimeMode
                )
            }
            self.settingsController.updateLSConnected(lsConnected)
        }

        daemon.onVoiceSetupProgress = { [weak self] status in
            guard let self = self else { return }
            self.settingsController.updateVoiceRuntimeStatus(status)
            if status.state == "ready" && status.ready {
                Task { @MainActor [weak self] in
                    await self?.syncAllFromDaemon()
                }
            }
        }

        daemon.onOwnerVoiceprintStatus = { [weak self] status in
            guard let self = self else { return }
            self.ownerVoiceprintStatus = status
            self.settingsController.updateOwnerVoiceprintStatus(status)
            self.syncChatSpeakerLockStateForConfigOrOwnerChange()
        }

        daemon.onLifecycleEvent = { [weak self] action in
            self?.handleLifecycleEvent(action)
        }
    }

    // MARK: - System Events & Offline Feedback

    func handleSystemEventTrigger(_ trigger: SystemMonitor.SystemEventTrigger) {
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

    func triggerTestSystemEvent(eventType: String, detail: String) {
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


    func showOfflineInteractionFeedback(action: String, count: Int) {
        switch action {
        case "poke":
            petController.setState(.jealous, emotion: "tsundere")
            bubbleController.showBubble(BubblePayload(
                text: count >= 4 ? "呜哇别一直戳人家啦！再戳要生气了哦💢" : "喂！戳我干嘛，代码写完了吗~",
                emotion: "tsundere",
                ttlMs: 3600,
                kind: "interact"
            ))
        case "double_click":
            triggerShowQuota()
        default:
            petController.setState(.happy, emotion: "shy")
            bubbleController.showBubble(BubblePayload(
                text: "摸摸头什么的……才、才没有很开心呢♥",
                emotion: "shy",
                ttlMs: 3600,
                kind: "interact"
            ))
        }
    }

}
