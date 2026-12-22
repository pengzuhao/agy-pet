import Foundation
import AppKit
import ServiceManagement

private let kAgyPetReopenNotification = Notification.Name("com.agypet.app.reopen")

@MainActor
extension AppDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Atomic kernel-level single-instance lock (immune to LaunchServices / open -n races).
        if !acquireSingleInstanceLock() {
            isDuplicateInstance = true
            DistributedNotificationCenter.default().postNotificationName(
                kAgyPetReopenNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: kAgyPetReopenNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let appSelf = self else { return }
            Task { @MainActor in
                appSelf.isManuallyHidden = false
                appSelf.statusBarController.isPetHidden = false
                appSelf.syncPanelVisibility()
                appSelf.petController.panel.orderFrontRegardless()
                appSelf.bubbleController.showToast("\(appSelf.activeSelfName)已经在这里陪你啦✨", duration: 2.6)
            }
        }

        daemon.launchPlanResolver = { Self.resolveStandaloneAppDaemonLaunchPlan() }
        daemon.onDaemonRecovered = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.daemonConnected = true
                await self.syncAllFromDaemon()
            }
        }
        statusBarController.isLaunchAtLoginEnabled = Self.isLaunchAtLoginEnabled()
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
        if let observer = reopenObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            reopenObserver = nil
        }
        // Duplicate instance exits immediately without touching the primary instance's daemon.
        if isDuplicateInstance {
            return
        }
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
        petController.shutdownStageFX()
        petController.stopMouseTracking()
        stopLocalShowcase()
        hotkeyManager.unregister()
        appWatcher.stop()
        systemMonitor.stop()
        previewMoodResetTask?.cancel()
        voiceRecognizer.cancel()
        audioManager.bargeIn()
        // Synchronously tear down agy-petd + voice-engine process group so zero orphan processes remain.
        daemon.shutdownManagedDaemonSync()
        releaseSingleInstanceLock()
    }

    private func acquireSingleInstanceLock() -> Bool {
        guard let dir = DaemonClient.defaultAppSupportDirectory() else { return true }
        let lockPath = dir.appendingPathComponent("app.lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return true }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        let pidStr = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = ftruncate(fd, 0)
        _ = pidStr.withCString { write(fd, $0, strlen($0)) }
        instanceLockFD = fd
        return true
    }

    private func releaseSingleInstanceLock() {
        if instanceLockFD >= 0 {
            _ = flock(instanceLockFD, LOCK_UN)
            close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    // MARK: - Launch at Login & In-App Restart

    static func isLaunchAtLoginEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    func toggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else {
            bubbleController.showToast("需要 macOS 13 或更高版本支持开机启动", duration: 3.0)
            return
        }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                statusBarController.isLaunchAtLoginEnabled = false
                bubbleController.showToast("已关闭开机自动启动", duration: 2.4)
            } else {
                try SMAppService.mainApp.register()
                statusBarController.isLaunchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
                bubbleController.showToast("已开启开机自动启动 ✨", duration: 2.6)
            }
        } catch {
            statusBarController.isLaunchAtLoginEnabled = Self.isLaunchAtLoginEnabled()
            bubbleController.showToast("开机启动设置失败：请确保 AgyPet.app 位于 /Applications", duration: 3.8)
        }
    }

    func restartManagedDaemon() {
        bubbleController.showToast("正在重启后台服务…", duration: 2.5)
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            let health = await self.daemon.restartDaemon()
            self.latestHealth = health
            self.daemonConnected = (health?.ok == true)
            if self.daemonConnected {
                await self.syncAllFromDaemon()
                self.bubbleController.showToast("后台服务已重启并重新连接 ✨", duration: 2.8)
            } else {
                self.bubbleController.showToast("后台服务重启失败，请查看 logs/daemon.log", duration: 4.2)
            }
        }
    }


    // MARK: - Standalone .app Daemon & Resource Discovery

    nonisolated static func resolveStandaloneAppDaemonLaunchPlan() -> DaemonClient.DaemonLaunchPlan? {
        // Honor explicit developer override first
        if let envBin = ProcessInfo.processInfo.environment["AGY_PETD_BIN"], !envBin.isEmpty {
            return nil
        }
        let fm = FileManager.default
        let bundledHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/agy-petd")
            .standardizedFileURL
        guard fm.isExecutableFile(atPath: bundledHelper.path) else {
            return nil
        }

        let workDir = DaemonClient.defaultAppSupportDirectory() ?? Bundle.main.resourceURL
        // Only pass verified agy-petd flags (`--repo-root` when Contents/Resources/packs exists);
        // agy-petd also auto-discovers Contents/Resources/packs and ~/.config/agy-pet/packs.
        var args: [String] = []
        if let resURL = Bundle.main.resourceURL {
            let bundledPacks = resURL.appendingPathComponent("packs", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: bundledPacks.path, isDirectory: &isDir), isDir.boolValue {
                args.append(contentsOf: ["--repo-root", resURL.path])
            }
        }
        return DaemonClient.DaemonLaunchPlan(
            executableURL: bundledHelper,
            arguments: args,
            workingDirectoryURL: workDir
        )
    }

    // MARK: - Daemon Bootstrap

    func bootstrapDaemonConnection() async {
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

    func syncAllFromDaemon() async {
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
        // Defense-in-depth: if initial pack load ran before daemon was reachable, reload pack now.
        if !petController.hasLoadedPetMedia {
            petController.setPack(packId: config.packId, archetype: activePack?.archetype, daemonBaseURL: daemon.baseURL.absoluteString)
        }
        syncActivePackIdentity()
        pushSettingsData()
    }

    func applyDaemonSnapshot(_ snapshot: DaemonStateSnapshot) {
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
            bubbleController.showApproval(approval)
        } else if let bubble = snapshot.bubble, !bubble.text.isEmpty, !isQuietMeetingActive {
            if bubble.id.isEmpty || bubble.id != lastDisplayedBubbleID {
                lastDisplayedBubbleID = bubble.id
                if !(config.ttsEnabled && bubble.kind == "speech_sync") {
                    bubbleController.pushBubble(bubble)
                }
            }
        }
    }


    // MARK: - Config Sync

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

    func handlePackTransitionEvent(phase: String, switchId: String) {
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

    func applyConfigLocally(_ newConfig: AppConfig, updatePack: Bool, animatePackSwitch: Bool = false, announceIdleMotion: Bool = false) {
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

    func applyConfigPatch(_ patch: [String: Any]) {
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

    func debounceScalePatch(_ patch: [String: Any]) {
        guard let patchData = try? JSONSerialization.data(withJSONObject: patch) else { return }
        scaleDebounceTask?.cancel()
        scaleDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self = self else { return }
            _ = await self.daemon.updateConfigData(patchData)
        }
    }

    func debounceBubbleScalePatch(_ patch: [String: Any]) {
        guard let patchData = try? JSONSerialization.data(withJSONObject: patch) else { return }
        bubbleScaleDebounceTask?.cancel()
        bubbleScaleDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self = self else { return }
            _ = await self.daemon.updateConfigData(patchData)
        }
    }

}
