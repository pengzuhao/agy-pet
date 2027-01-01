import Foundation
import AppKit

@MainActor
extension AppDelegate {
    func wirePetAndBubbleCallbacks() {
        // Pet -> Bubble, VoiceCapsule & DetailCard anchor & interactions
        petController.onFrameChanged = { [weak self] frame in
            guard let self = self else { return }
            self.bubbleController.updateAnchor(petFrame: frame, bubbleOffsetY: self.petController.bubbleOffsetY)
            self.voiceCapsuleController.updateAnchor(petFrame: frame)
            self.detailCardController.updateAnchor(petFrame: frame)
            self.captureCoordinator.updatePetAnchor(petFrame: frame)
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
            self.petController.resetAutonomousThoughtTimer()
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

        petController.onRealtimeVoiceEntryRequested = { [weak self] in
            self?.triggerRealtimeVoiceEntry(source: .petButton)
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

        petController.onOpenMoreMenuRequested = { [weak self] in
            self?.petController.popMoreContextMenu()
        }

        petController.onAckTasksRequested = { [weak self] in
            Task { await self?.daemon.ackCompletedTasks() }
        }

        petController.onAutonomousThought = { [weak self] icon, text, durationMs in
            guard let self = self else { return }
            guard !self.bubbleController.shouldSuppressAutonomousThought(isAudioActive: self.audioManager.playbackState.isActive),
                  self.activeVoiceMode == nil else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let payload = BubblePayload(
                text: "\(icon) \(trimmed)",
                emotion: "neutral",
                ttlMs: max(3600, min(6500, durationMs)),
                kind: "thought"
            )
            self.bubbleController.pushBubble(payload)
        }

        petController.onPackTransitionEvent = { [weak self] phase, _, switchId in
            self?.handlePackTransitionEvent(phase: phase, switchId: switchId)
        }

        petController.onContextMenuRequested = { [weak self] _ in
            return self?.statusBarController.buildContextMenu()
        }

        // Bubble actions
        bubbleController.onQuotaRefreshRequested = { [weak self] in
            self?.triggerShowQuota(forceRefresh: true, pinned: true)
        }

        bubbleController.shouldIgnoreQuotaOutsideClick = { [weak self] in
            return self?.petController.isHoveringQuotaButton ?? false
        }

        bubbleController.onQuotaStateChanged = { [weak self] visible, pinned in
            self?.petController.setQuotaButtonActive(visible && pinned)
        }

        bubbleController.onListeningCancelRequested = { [weak self] in
            guard let self = self else { return }
            self.cancelVoiceCapture()
            self.stopAllSpeech(clearBubbles: false)
        }

        bubbleController.onStopSpeechRequested = { [weak self] in
            self?.stopAllSpeech(clearBubbles: false)
        }

        bubbleController.onOpenTranscriptDrawerRequested = { [weak self] in
            self?.openTranscriptDrawer()
        }
    }

    func wireDaemonCallbacks() {
        daemon.onConnectionChanged = { [weak self] connected in
            guard let self = self else { return }
            self.daemonConnected = connected
            if !connected {
                self.isDaemonShowcaseActive = false
                self.syncShowcaseUI()
                self.activeVoiceTurnGen = 0
                self.lastCompletedVoiceTurnGen = 0
                self.captureCoordinator.cancel(reason: "disconnect", notifyDaemon: false)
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
            // When TTS is enabled, "speech_sync" bubbles are rendered right as AudioManager starts playing.
            if self.config.ttsEnabled && bubble.kind == "speech_sync" {
                return
            }
            self.bubbleController.pushBubble(bubble)
        }

        daemon.onAudioPlay = { [weak self] audio in
            guard let self = self else { return }
            if Self.shouldDropStaleAudioPlay(
                eventGen: audio.gen,
                activeVoiceTurnGen: self.activeVoiceTurnGen,
                lastCompletedVoiceTurnGen: self.lastCompletedVoiceTurnGen
            ) {
                return
            }
            if let g = audio.gen, g > 0 {
                let genU64 = UInt64(g)
                if genU64 > self.activeVoiceTurnGen {
                    self.activeVoiceTurnGen = genU64
                }
            }
            if !self.config.ttsEnabled {
                if let text = audio.text, !text.isEmpty, audio.url.isEmpty {
                    let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                    let resolvedKind = (audio.kind == "report") ? "report" : "speech"
                    self.bubbleController.pushBubble(BubblePayload(
                        id: "audio-\(audio.id)",
                        text: text,
                        emotion: audio.emotion ?? "neutral",
                        ttlMs: dynamicTTL,
                        kind: resolvedKind,
                        projectName: audio.projectName,
                        sessionTitle: audio.sessionTitle,
                        agentName: audio.agentName,
                        conversationId: audio.conversationId
                    ))
                }
                return
            }
            if audio.url.isEmpty, let text = audio.text, !text.isEmpty {
                let dynamicTTL = max(6500, min(16000, text.count * 200 + 3000))
                let resolvedKind = (audio.kind == "report") ? "report" : "speech"
                self.bubbleController.pushBubble(BubblePayload(
                    id: "audio-\(audio.id)",
                    text: text,
                    emotion: audio.emotion ?? "neutral",
                    ttlMs: dynamicTTL,
                    kind: resolvedKind,
                    projectName: audio.projectName,
                    sessionTitle: audio.sessionTitle,
                    agentName: audio.agentName,
                    conversationId: audio.conversationId
                ))
                return
            }
            // One-way TTS playback exclusively via AudioManager (ZERO AVAudioEngine / ZERO mic touch)
            self.audioManager.enqueue(audio)
        }

        daemon.onAudioStop = { [weak self] stop in
            guard let self = self else { return }
            if let stopGen = stop.gen, stopGen > 0 {
                if self.activeVoiceTurnGen > 0 && stopGen < self.activeVoiceTurnGen {
                    return
                }
                if stopGen > self.lastCompletedVoiceTurnGen {
                    self.lastCompletedVoiceTurnGen = stopGen
                }
            }
            self.audioManager.bargeIn()
        }

        daemon.onVoiceDetailCard = { [weak self] card in
            guard let self = self else { return }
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
            let msg = evt.message.isEmpty ? "本地语音引擎已降级" : evt.message
            self.onVoiceDegraded?(true, msg)
        }

        daemon.onCaptureRequest = { [weak self] req in
            guard let self = self else { return }
            let prevActiveGen = self.activeVoiceTurnGen
            self.captureCoordinator.handleCaptureRequest(req)
            if self.captureCoordinator.activeGen == req.gen && req.gen > prevActiveGen {
                self.activeVoiceTurnGen = req.gen
            }
        }

        daemon.onCaptureCancel = { [weak self] cancel in
            self?.captureCoordinator.handleCaptureCancel(cancel)
        }

        daemon.onVoiceTurnDone = { [weak self] done in
            guard let self = self else { return }
            if done.gen > 0 && done.gen > self.lastCompletedVoiceTurnGen {
                self.lastCompletedVoiceTurnGen = done.gen
            }
            self.petController.resetAutonomousThoughtTimer()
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
                    runtimeMode: cur.runtimeMode,
                    realtimeProvider: cur.realtimeProvider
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

        daemon.onLifecycleEvent = { [weak self] action in
            self?.handleLifecycleEvent(action)
        }
    }

    // MARK: - Offline Interaction Feedback

    func showOfflineInteractionFeedback(action: String, count: Int) {
        switch action {
        case "poke":
            petController.setState(.thinking, emotion: "tsundere")
            bubbleController.showBubble(BubblePayload(
                text: count >= 4 ? "停手啦，连点器成精了吗！" : "戳我干嘛，有事直说就行。",
                emotion: "tsundere",
                ttlMs: 3600,
                kind: "interact"
            ))
        case "double_click":
            triggerShowQuota()
        default:
            petController.setState(.happy, emotion: "shy")
            bubbleController.showBubble(BubblePayload(
                text: "嗯……行吧，准你多摸两秒。",
                emotion: "shy",
                ttlMs: 3600,
                kind: "interact"
            ))
        }
    }
}
