import Foundation
import AppKit

@MainActor
extension AppDelegate {
    func wireStatusBarAndSettingsCallbacks() {
        // Menu Bar & Context Menu actions
        statusBarController.onTriageApprovalDecision = { [weak self] requestId, decision in
            self?.resolveApprovalAndRefresh(requestId: requestId, decision: decision)
        }

        statusBarController.onTriageFocusAgent = { [weak self] agent, workspace in
            guard let self = self else { return }
            self.daemon.focusAgentApp(agent: agent, workspace: workspace)
        }

        statusBarController.onStartVoice = { [weak self] mode in
            self?.toggleClickVoiceCapture(mode: mode)
        }

        statusBarController.onToggleChatMode = { [weak self] in
            self?.toggleChatMode(source: .menuBar)
        }

        statusBarController.onResetSpeakerLock = { [weak self] in
            self?.resetChatSpeakerLock(reason: "manual", notifyUser: true)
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
            switch norm {
            case "eco":
                if self.isChatModeActive {
                    self.exitChatMode(reason: nil)
                }
                if self.activeVoiceMode != nil {
                    self.cancelVoiceCapture()
                }
                self.stopAllSpeech(clearBubbles: false)
                self.stopLocalShowcase()
                self.applyConfigPatch(["runtimeMode": "eco"])
                self.bubbleController.showToast("🪫 已切到极省模式：桌宠渲染、语音与监控已停止，仅保留提醒与审批（0 GPU）", duration: 3.6)
            case "minimal":
                if self.isChatModeActive {
                    self.exitChatMode(reason: nil)
                }
                if self.activeVoiceMode != nil {
                    self.cancelVoiceCapture()
                }
                self.stopAllSpeech(clearBubbles: false)
                self.applyConfigPatch(["runtimeMode": "minimal"])
                self.bubbleController.showToast("🪶 已切到轻量伴侣模式：语音与伴侣进程已关闭，保留桌宠动画与电脑感知~", duration: 3.4)
            default:
                self.applyConfigPatch(["runtimeMode": "super"])
                self.bubbleController.showToast("🚀 已切到全能语音模式：桌宠动画、语音与 AI 伴侣全部开启！", duration: 3.4)
            }
        }

        statusBarController.onSelectTaskReportMode = { [weak self] mode in
            self?.applyConfigPatch(["taskReportMode": mode])
        }

        statusBarController.onSelectSTTBackend = { [weak self] backend in
            self?.applyConfigPatch(["sttBackend": backend])
        }

        statusBarController.onSelectVoiceVerbosity = { [weak self] verbosity in
            guard let self = self else { return }
            let normalized = VoiceVerbosity.normalize(verbosity)
            self.applyConfigPatch(["voiceVerbosity": normalized.rawValue])
            self.bubbleController.showToast("🎙️ 语音输出量档位已切至：\(normalized.displayLabel)", duration: 2.2)
        }

        statusBarController.onToggleTranscriptDrawer = { [weak self] in
            self?.toggleTranscriptDrawer()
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
            self?.togglePetVisibilityFromUser()
        }

        statusBarController.onUndockFromEdge = { [weak self] in
            self?.petController.undockFromEdge()
        }

        statusBarController.onToggleShowInDock = { [weak self] in
            guard let self = self else { return }
            self.applyDockVisibility(!self.showInDock, persist: true, showFeedback: true)
        }

        statusBarController.onToggleLaunchAtLogin = { [weak self] in
            self?.toggleLaunchAtLogin()
        }

        statusBarController.onRelaunchApp = { [weak self] in
            self?.relaunchApplication()
        }

        statusBarController.onQuit = {
            NSApp.terminate(nil)
        }

        // Settings Window app lifecycle actions
        settingsController.onSetShowInDockRequested = { [weak self] visible in
            self?.applyDockVisibility(visible, persist: true, showFeedback: true)
        }

        settingsController.onToggleLaunchAtLoginRequested = { [weak self] enabled in
            self?.toggleLaunchAtLogin(targetEnabled: enabled)
        }

        settingsController.onRelaunchAppRequested = { [weak self] in
            self?.relaunchApplication()
        }

        settingsController.onQuitAppRequested = {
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
                let bClamped = ScalePreset.scaledBubble(scale: clamped, ratio: self.config.bubbleScaleRatio)
                self.config.bubbleScale = bClamped
                self.bubbleController.setBubbleScale(bClamped)
                patch["bubbleScale"] = bClamped
                patch["bubbleScaleRatio"] = self.config.bubbleScaleRatio
            }
            self.statusBarController.currentConfig = self.config
            self.debounceScalePatch(patch)
        }

        settingsController.onLiveBubbleScalePreview = { [weak self] scale in
            guard let self = self else { return }
            let clamped = ScalePreset.clampBubble(scale)
            let ratio = ScalePreset.clampRatio(clamped / max(0.6, self.config.scale))
            self.config.bubbleScale = clamped
            self.config.bubbleScaleRatio = ratio
            let patch: [String: Any] = [
                "bubbleScale": clamped,
                "bubbleScaleRatio": ratio
            ]
            self.bubbleController.setBubbleScale(clamped)
            self.statusBarController.currentConfig = self.config
            self.debounceBubbleScalePatch(patch)
        }

        settingsController.onConfigPatch = { [weak self] patch in
            self?.applyConfigPatch(patch)
        }

        settingsController.onRefreshCompanionModelsRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.fetchAndApplyCompanionModels(forceRefresh: true)
            }
        }

        settingsController.onRefreshCompanionMemoryRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.fetchAndApplyCompanionMemory(showFeedback: true)
            }
        }

        settingsController.onAddCompanionProfileNoteRequested = { [weak self] text in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.addCompanionProfileNoteAndNotify(text: text)
            }
        }

        settingsController.onDeleteCompanionProfileNoteRequested = { [weak self] id in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.deleteCompanionProfileNoteAndNotify(id: id)
            }
        }

        settingsController.onClearCompanionMemoryRequested = { [weak self] scope in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.clearCompanionMemoryAndNotify(scope: scope)
            }
        }

        settingsController.onResetSpeakerLockRequested = { [weak self] in
            guard let self = self else { return }
            self.resetChatSpeakerLock(reason: "manual", notifyUser: true) { ok in
                self.settingsController.notifySpeakerLockResetResult(
                    ok: ok,
                    message: ok ? "已重置当前说话人声纹，下次开口将重新锁定" : "说话人声纹已在本地重置"
                )
            }
        }

        settingsController.onFetchOwnerVoiceprintStatusRequested = { [weak self] in
            self?.refreshOwnerVoiceprintStatus()
        }

        settingsController.onStartOwnerVoiceEnrollRequested = { [weak self] in
            self?.startOwnerVoiceEnrollment()
        }

        settingsController.isVoiceCaptureActive = { [weak self] in
            guard let self = self else { return false }
            return self.voiceEngine.isCapturing || self.voiceRecognizer.isListening || self.isOwnerVoiceEnrolling
        }

        settingsController.onFinishOwnerVoiceEnrollRequested = { [weak self] in
            self?.finishOwnerVoiceEnrollmentEarly()
        }

        settingsController.onCancelOwnerVoiceEnrollRequested = { [weak self] in
            self?.cancelOwnerVoiceEnrollment()
        }

        settingsController.onDeleteOwnerVoiceprintRequested = { [weak self] in
            self?.deleteOwnerVoiceprint()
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
                // Immediately interrupt current desktop motion and loop selected preview motion in sync with Settings.
                self.petController.playMotionPreview(clip, label: label)
            }
        }

        settingsController.onPauseMotionPreviewRequested = { [weak self] label, packId in
            guard let self = self else { return }
            if packId.isEmpty || packId == self.config.packId {
                self.petController.pauseMotionPreview(label: label.isEmpty ? nil : label)
            }
        }

        settingsController.onResumeMotionPreviewRequested = { [weak self] clip, label, packId in
            guard let self = self else { return }
            if self.isShowcaseActive {
                self.stopShowcase()
            }
            if packId.isEmpty || packId == self.config.packId {
                self.petController.resumeMotionPreview(clip: clip.isEmpty ? nil : clip, label: label.isEmpty ? nil : label)
            }
        }

        settingsController.onStopMotionPreviewRequested = { [weak self] announce in
            guard let self = self else { return }
            self.petController.stopMotionPreview(announce: announce)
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

        settingsController.onFetchPackCatalogRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.fetchPackCatalogAndNotify()
            }
        }

        settingsController.onInstallPackRequested = { [weak self] packId in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                await self?.installPackFromCatalog(packId: packId)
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

        settingsController.onFetchVoiceRuntimeRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let status = await self.daemon.fetchVoiceRuntime() {
                    self.settingsController.updateVoiceRuntimeStatus(status)
                } else {
                    self.settingsController.updateVoiceRuntimeStatus(VoiceRuntimeStatus(
                        state: "error",
                        error: "无法连接本地 agy-petd (127.0.0.1:17388) 或当前守护进程版本暂不支持托管语音运行时"
                    ))
                }
            }
        }

        settingsController.onStartVoiceSetupRequested = { [weak self] downloadModels, mirror in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let status = await self.daemon.startVoiceSetup(downloadModels: downloadModels, mirror: mirror) {
                    self.settingsController.updateVoiceRuntimeStatus(status)
                } else {
                    self.settingsController.updateVoiceRuntimeStatus(VoiceRuntimeStatus(
                        state: "error",
                        error: "启动语音运行时安装失败，请确认本地 agy-petd 正在运行"
                    ))
                }
            }
        }

        settingsController.onStopVoiceProcessRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let status = await self.daemon.stopVoiceProcess() {
                    self.settingsController.updateVoiceRuntimeStatus(status)
                    await self.syncAllFromDaemon()
                } else {
                    self.settingsController.updateVoiceRuntimeStatus(VoiceRuntimeStatus(
                        state: "error",
                        error: "停止语音进程失败，请确认本地 agy-petd 正在运行"
                    ))
                }
            }
        }

        settingsController.onWarmupVoiceProcessRequested = { [weak self] in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let ok = await self.daemon.warmupVoiceProcess()
                if !ok {
                    if let status = await self.daemon.fetchVoiceRuntime() {
                        self.settingsController.updateVoiceRuntimeStatus(status)
                    }
                    await self.syncAllFromDaemon()
                    return
                }
                if let status = await self.daemon.fetchVoiceRuntime() {
                    self.settingsController.updateVoiceRuntimeStatus(status)
                }
                await self.syncAllFromDaemon()
                // Poll a few times while MLX/ONNX process warms up so PID/memory chip updates automatically.
                for delayMs in [900, 2200, 4500] {
                    try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                    guard let st = await self.daemon.fetchVoiceRuntime() else { break }
                    self.settingsController.updateVoiceRuntimeStatus(st)
                    await self.syncAllFromDaemon()
                    if st.processStatus == "running" {
                        break
                    }
                }
            }
        }

        settingsController.onUninstallVoiceRuntimeRequested = { [weak self] removeModels, keepRuntime in
            guard let self = self else { return }
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let status = await self.daemon.uninstallVoiceRuntime(removeModels: removeModels, keepRuntime: keepRuntime) {
                    self.settingsController.updateVoiceRuntimeStatus(status)
                    await self.syncAllFromDaemon()
                } else {
                    self.settingsController.updateVoiceRuntimeStatus(VoiceRuntimeStatus(
                        state: "error",
                        error: keepRuntime
                            ? "清理模型缓存失败，请确认本地 agy-petd 正在运行"
                            : "清理语音运行时失败，请确认本地 agy-petd 正在运行"
                    ))
                }
            }
        }
    }

    // MARK: - Quota & Settings & Visibility

    func triggerShowQuota(forceRefresh: Bool = false, pinned: Bool = true) {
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

    func triggerShowSystemMonitor(forceRefresh: Bool = true) {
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


    func activateImported3DPack(importedPack: PackInfo?, fallbackPackId: String?) async {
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

    var resolvedCompanionEffectiveModel: String {
        if !config.companionModel.isEmpty {
            return config.companionModel
        }
        if !companionEffectiveModel.isEmpty {
            return companionEffectiveModel
        }
        if !companionAutoEffectiveModel.isEmpty {
            return companionAutoEffectiveModel
        }
        return CompanionModelOption.defaultEffectiveModel
    }

    func fetchAndApplyCompanionModels(forceRefresh: Bool) async {
        guard !isFetchingCompanionModels else { return }
        isFetchingCompanionModels = true
        if forceRefresh {
            settingsController.updateCompanionModels(
                models: companionModels,
                effectiveModel: resolvedCompanionEffectiveModel,
                source: companionModelsSource,
                loading: true
            )
        }
        defer { isFetchingCompanionModels = false }

        guard let resp = await daemon.fetchCompanionModels(refresh: forceRefresh), resp.ok else {
            settingsController.updateCompanionModels(
                models: companionModels,
                effectiveModel: resolvedCompanionEffectiveModel,
                source: companionModelsSource,
                loading: false,
                error: forceRefresh ? "刷新失败，已保留当前列表" : nil
            )
            return
        }

        hasFetchedCompanionModels = true
        if !resp.models.isEmpty {
            companionModels = resp.models
        }
        if !resp.effectiveModel.isEmpty {
            if resp.currentModel.isEmpty {
                companionAutoEffectiveModel = resp.effectiveModel
            }
            companionEffectiveModel = config.companionModel.isEmpty ? resp.effectiveModel : config.companionModel
        }
        companionModelsSource = resp.source
        settingsController.updateCompanionModels(
            models: companionModels,
            effectiveModel: resolvedCompanionEffectiveModel,
            source: companionModelsSource,
            loading: false,
            message: forceRefresh ? "已刷新模型列表" : nil
        )
    }

    func fetchAndApplyCompanionMemory(showFeedback: Bool) async {
        guard !isFetchingCompanionMemory else { return }
        isFetchingCompanionMemory = true
        if showFeedback {
            settingsController.updateCompanionMemory(companionMemoryStatus, loading: true)
        }
        defer { isFetchingCompanionMemory = false }

        guard let status = await daemon.fetchCompanionMemory(), status.ok else {
            settingsController.updateCompanionMemory(
                companionMemoryStatus,
                loading: false,
                error: showFeedback ? "刷新失败，请确认本地 agy-petd 正在运行" : nil
            )
            return
        }
        companionMemoryStatus = status
        settingsController.updateCompanionMemory(
            status,
            loading: false,
            message: showFeedback ? "已刷新小本本与知识库状态" : nil
        )
    }

    func addCompanionProfileNoteAndNotify(text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settingsController.updateCompanionMemory(companionMemoryStatus, loading: true)
        guard let status = await daemon.addCompanionProfileNote(text: trimmed), status.ok else {
            settingsController.updateCompanionMemory(
                companionMemoryStatus,
                loading: false,
                error: "保存失败，请确认本地 agy-petd 正在运行"
            )
            return
        }
        companionMemoryStatus = status
        settingsController.updateCompanionMemory(status, loading: false, message: "已记入宠物小本本")
    }

    func deleteCompanionProfileNoteAndNotify(id: String) async {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settingsController.updateCompanionMemory(companionMemoryStatus, loading: true)
        guard let status = await daemon.deleteCompanionProfileNote(id: trimmed), status.ok else {
            settingsController.updateCompanionMemory(
                companionMemoryStatus,
                loading: false,
                error: "删除失败，请刷新后重试"
            )
            return
        }
        companionMemoryStatus = status
        settingsController.updateCompanionMemory(status, loading: false, message: "已删除该条记录")
    }

    func clearCompanionMemoryAndNotify(scope: String) async {
        let norm = scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        settingsController.updateCompanionMemory(companionMemoryStatus, loading: true)
        guard let status = await daemon.clearCompanionMemory(scope: norm), status.ok else {
            settingsController.updateCompanionMemory(
                companionMemoryStatus,
                loading: false,
                error: "清空失败，请确认本地 agy-petd 正在运行"
            )
            return
        }
        companionMemoryStatus = status
        let msg: String
        switch norm {
        case "recent": msg = "已清空近聊记录"
        case "all": msg = "已清空小本本与近聊记录"
        default: msg = "已清空宠物小本本"
        }
        settingsController.updateCompanionMemory(status, loading: false, message: msg)
    }

    func openSettingsWindow(tab: String? = nil) {
        pushSettingsData()
        settingsController.show(tab: tab)
        Task {
            await syncAllFromDaemon()
            if !hasFetchedCompanionModels {
                await fetchAndApplyCompanionModels(forceRefresh: false)
            }
            await fetchAndApplyCompanionMemory(showFeedback: false)
        }
    }

    func pushSettingsData() {
        let loginEnabled = Self.isLaunchAtLoginEnabled()
        statusBarController.isLaunchAtLoginEnabled = loginEnabled
        settingsController.updateAppPrefs(showInDock: showInDock, launchAtLogin: loginEnabled)
        if let ownerVP = ownerVoiceprintStatus {
            settingsController.updateOwnerVoiceprintStatus(ownerVP)
        }
        settingsController.updateData(
            config: config,
            personas: personas,
            voices: voices,
            packs: packs,
            daemonConnected: daemonConnected,
            health: latestHealth,
            hotkeyStatuses: hotkeyManager.registrationStatuses,
            daemonBaseURL: daemon.baseURL.absoluteString,
            companionModels: companionModels,
            companionEffectiveModel: resolvedCompanionEffectiveModel,
            companionModelsSource: companionModelsSource,
            companionMemory: companionMemoryStatus
        )
    }

    func syncPanelVisibility() {
        petController.setDisabledByConfig(!config.petWindowEnabled)
        petController.setManuallyHidden(isManuallyHidden)
        petController.setAutoHidden(isAutoHidden)
        statusBarController.isPetHidden = isManuallyHidden || !config.petWindowEnabled
        let suppressOverlays = isManuallyHidden || isAutoHidden
        bubbleController.setSuppressed(suppressOverlays)
        detailCardController.setSuppressed(suppressOverlays)
        transcriptDrawerController.setSuppressed(suppressOverlays)
    }

    func resolveApprovalAndRefresh(requestId: String, decision: String) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            if requestId.hasPrefix("preview-") {
                let msg = decision == "allow" ? "已允许（预览模式）✨" : (decision == "deny" ? "已拒绝（预览模式）🛡️" : "已交回 IDE 处理")
                self.petController.setState(decision == "allow" ? .happy : .idle)
                self.bubbleController.showBubble(BubblePayload(text: msg, emotion: decision == "allow" ? "happy" : "neutral", ttlMs: 2800))
                return
            }
            let ok = await self.daemon.resolveApproval(requestId: requestId, decision: decision)
            if ok {
                self.bubbleController.resolveApproval(requestId: requestId)
                self.refreshApprovalsAfterResolution()
            }
        }
    }

    func refreshApprovalsAfterResolution() {
        if statusBarController.pendingApprovalCount > 0 {
            statusBarController.pendingApprovalCount -= 1
            let nextIconState: PetState = statusBarController.pendingApprovalCount > 0
                ? .approval
                : (isAudioSpeaking ? .speaking : lastDaemonState)
            statusBarController.updateIcon(state: nextIconState, connected: daemonConnected)
        }
        statusBarController.refreshTriageNow()
        Task { @MainActor [weak self] in
            guard let self = self, self.daemonConnected else { return }
            if let snap = await self.daemon.fetchState() {
                self.applyDaemonSnapshot(snap)
            }
        }
    }



    // MARK: - Online Pack Catalog & On-Demand Installer

    func fetchPackCatalogAndNotify() async {
        if let data = await daemon.fetchPackCatalogRaw(),
           let raw = String(data: data, encoding: .utf8),
           !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settingsController.notifyPackCatalogLoaded(rawJSON: raw)
        } else {
            settingsController.notifyPackCatalogLoaded(rawJSON: "{\"packs\":[]}")
        }
    }

    func installPackFromCatalog(packId: String) async {
        let resp = await daemon.installPack(id: packId)
        guard resp.ok else {
            let errMsg = resp.error ?? "下载或安装失败，请检查网络或确认本地 agy-petd 支持在线角色包安装"
            settingsController.notifyPackInstallResult(packId: packId, ok: false, message: errMsg)
            return
        }

        await syncAllFromDaemon()
        await fetchPackCatalogAndNotify()
        let installedPack = packs.first(where: { $0.id == packId }) ?? resp.pack
        let displayName = installedPack?.name ?? packId
        settingsController.notifyPackInstallResult(
            packId: packId,
            ok: true,
            message: resp.message ?? "角色包「\(displayName)」已下载安装完成！"
        )
        if !isQuietMeetingActive {
            bubbleController.showToast("📦 角色包已安装：\(displayName)", duration: 2.6)
        }
    }

    // MARK: - Expression & Motion Carousel Showcase

    func toggleShowcase() {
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

    func stopShowcase() {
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

    func stopLocalShowcase() {
        if let task = localShowcaseTask {
            task.cancel()
            localShowcaseTask = nil
            syncShowcaseUI()
        }
    }

    func syncShowcaseUI() {
        let active = isShowcaseActive
        petController.setShowcaseActive(active)
        statusBarController.isShowcaseActive = active
        settingsController.updateShowcaseActive(active)
    }
}
