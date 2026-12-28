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

        applyDockVisibility(showInDock, persist: false, showFeedback: false)
        installStandardMainMenu()

        reopenObserver = DistributedNotificationCenter.default().addObserver(
            forName: kAgyPetReopenNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let appSelf = self else { return }
            Task { @MainActor in
                appSelf.revealPetOnReopen()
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
        let launchEnabled = Self.isLaunchAtLoginEnabled()
        statusBarController.isLaunchAtLoginEnabled = launchEnabled
        statusBarController.isShowInDockEnabled = showInDock
        settingsController.updateAppPrefs(showInDock: showInDock, launchAtLogin: launchEnabled)
        wireControllers()
        bubbleController.updateAnchor(petFrame: petController.panel.frame, bubbleOffsetY: petController.bubbleOffsetY)
        voiceCapsuleController.updateAnchor(petFrame: petController.panel.frame)
        detailCardController.updateAnchor(petFrame: petController.panel.frame)
        applyConfigLocally(config, updatePack: true, forceAll: true)
        if config.petWindowEnabled {
            petController.show()
        }

        hotkeyManager.register()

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
        chatTurnDetectTask?.cancel()
        chatSTTKeepaliveTask?.cancel()
        packSwitchFallbackTask?.cancel()
        packSwitchSpeechTask?.cancel()
        bubbleController.hidePanel()
        voiceCapsuleController.hide()
        detailCardController.hide()
        transcriptDrawerController.hide()
        petController.shutdownStageFX()
        petController.stopMouseTracking()
        stopLocalShowcase()
        hotkeyManager.unregister()
        appWatcher.stop()
        systemMonitor.stop()
        previewMoodResetTask?.cancel()
        voiceRecognizer.cancel()
        voiceEngine.shutdown()
        audioManager.bargeIn()
        daemon.stopVoiceWebSocket()
        if !isRelaunching {
            // Synchronously tear down agy-petd + voice-engine process group so zero orphan processes remain.
            daemon.shutdownManagedDaemonSync()
            releaseSingleInstanceLock()
        }
        updateAppNapPrevention(active: false)
    }

    /// Acquires or releases macOS App Nap prevention dynamically so idle timers/GPU can be
    /// coalesced by macOS when no voice capture, voice chat, or audio playback is active.
    func updateAppNapPrevention(active: Bool, reason: String = "AGY-Pet active voice or audio session") {
        if active {
            guard appNapActivityToken == nil else { return }
            appNapActivityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: reason
            )
        } else if let token = appNapActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivityToken = nil
        }
    }

    /// Synchronizes App Nap prevention with live voice chat, recording, and playback states.
    func syncAppNapPrevention() {
        let shouldHold = isChatModeActive
            || activeVoiceMode != nil
            || isDictationRecording
            || isOwnerVoiceEnrolling
            || isAudioSpeaking
            || audioManager.playbackState.isActive
            || voiceEngine.isPlayingStream
            || voiceEngine.isCapturing
        updateAppNapPrevention(active: shouldHold)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        revealPetOnReopen()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let effectiveHidden = isManuallyHidden || !config.petWindowEnabled
        let togglePet = NSMenuItem(
            title: effectiveHidden ? "显示桌宠" : "暂时隐藏桌宠",
            action: #selector(handleDockTogglePet),
            keyEquivalent: ""
        )
        togglePet.target = self
        menu.addItem(togglePet)

        let openSettings = NSMenuItem(
            title: "打开设置…",
            action: #selector(handleDockOpenSettings),
            keyEquivalent: ""
        )
        openSettings.target = self
        menu.addItem(openSettings)

        menu.addItem(.separator())

        let hideDock = NSMenuItem(
            title: "隐藏程序坞图标（仅保留菜单栏）",
            action: #selector(handleDockHideFromDock),
            keyEquivalent: ""
        )
        hideDock.target = self
        menu.addItem(hideDock)

        let relaunch = NSMenuItem(
            title: "重启 AGY-Pet",
            action: #selector(handleDockRelaunch),
            keyEquivalent: ""
        )
        relaunch.target = self
        menu.addItem(relaunch)

        return menu
    }

    @objc private func handleDockTogglePet() {
        togglePetVisibilityFromUser()
    }

    @objc private func handleDockOpenSettings() {
        openSettingsWindow()
    }

    @objc private func handleDockHideFromDock() {
        applyDockVisibility(false, persist: true, showFeedback: true)
    }

    @objc private func handleDockRelaunch() {
        relaunchApplication()
    }

    @objc private func handleMenuOpenSettings() {
        openSettingsWindow()
    }

    @objc private func handleMenuToggleDock() {
        applyDockVisibility(!showInDock, persist: true, showFeedback: true)
    }

    @objc private func handleMenuRelaunch() {
        relaunchApplication()
    }

    func revealPetOnReopen() {
        isManuallyHidden = false
        if !config.petWindowEnabled {
            applyConfigPatch(["petWindowEnabled": true])
        } else {
            syncPanelVisibility()
        }
        petController.reconcilePositionForCurrentScreens()
        petController.panel.orderFrontRegardless()
        openSettingsWindow()
    }

    func togglePetVisibilityFromUser() {
        if !config.petWindowEnabled {
            isManuallyHidden = false
            applyConfigPatch(["petWindowEnabled": true])
            petController.panel.orderFrontRegardless()
            bubbleController.showToast("✨ 已恢复桌面悬浮动画", duration: 2.0)
            return
        }
        isManuallyHidden.toggle()
        syncPanelVisibility()
    }

    func handleLifecycleEvent(_ rawAction: String) {
        switch rawAction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "restart_daemon":
            restartManagedDaemon()
        case "quit_app":
            // Scheme 1: Stop DaemonClient watchdog FIRST so it NEVER revives agy-petd, then terminate cleanly.
            daemon.shutdownManagedDaemonSync()
            NSApp.terminate(nil)
        case "show_pet":
            isManuallyHidden = false
            if !config.petWindowEnabled {
                var next = config
                next.petWindowEnabled = true
                next.runtimeMode = AppConfig.deriveRuntimeMode(
                    petWindowEnabled: next.petWindowEnabled,
                    ttsEnabled: next.ttsEnabled,
                    sttEnabled: next.sttEnabled,
                    companionEnabled: next.companionEnabled,
                    systemMonitorEnabled: next.systemMonitorEnabled
                )
                applyConfigLocally(next, updatePack: false)
            } else {
                syncPanelVisibility()
            }
            if !petController.hasLoadedPetMedia {
                petController.setPack(packId: config.packId, archetype: activePack?.resolvedArchetype, daemonBaseURL: daemon.baseURL.absoluteString)
            }
            petController.panel.orderFrontRegardless()
            bubbleController.showToast("\(activeSelfName)已经回来啦✨", duration: 2.2)
        default:
            break
        }
    }

    func applyDockVisibility(_ visible: Bool, persist: Bool = true, showFeedback: Bool = false) {
        showInDock = visible
        if persist {
            UserDefaults.standard.set(visible, forKey: Self.showInDockDefaultsKey)
        }
        statusBarController.isShowInDockEnabled = visible
        settingsController.updateAppPrefs(showInDock: visible, launchAtLogin: Self.isLaunchAtLoginEnabled())

        let targetPolicy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        let policyChanged = (NSApp.activationPolicy() != targetPolicy)
        if policyChanged {
            NSApp.setActivationPolicy(targetPolicy)
        }
        if visible {
            // Re-affirm app visibility in Dock without stealing focus aggressively if pet is already active
            if let icon = NSImage(named: NSImage.applicationIconName) {
                NSApp.applicationIconImage = icon
            }
        } else if policyChanged {
            // Keep pet floating smoothly after runtime toggle hides Dock icon (skip at launch before anti-screenshare applies)
            if !isManuallyHidden && !isAutoHidden {
                petController.panel.orderFrontRegardless()
            }
        }

        if showFeedback {
            let msg = visible
                ? "已显示程序坞图标 ✨（可在程序坞固定或右键退出）"
                : "已隐藏程序坞图标（仅在顶部菜单栏运行）"
            bubbleController.showToast(msg, duration: 2.8)
        }
    }

    func installStandardMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "AGY-Pet")
        let settingsItem = NSMenuItem(title: "设置…", action: #selector(handleMenuOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)

        let dockItem = NSMenuItem(title: "切换程序坞图标显示/隐藏", action: #selector(handleMenuToggleDock), keyEquivalent: "")
        dockItem.target = self
        appMenu.addItem(dockItem)

        let relaunchItem = NSMenuItem(title: "重启 AGY-Pet", action: #selector(handleMenuRelaunch), keyEquivalent: "")
        relaunchItem.target = self
        appMenu.addItem(relaunchItem)

        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 AGY-Pet", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 AGY-Pet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Standard Edit Menu (so ⌘C / ⌘V / ⌘A work inside Settings inputs)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // Window Menu
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func relaunchApplication() {
        guard !isRelaunching else { return }
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension.lowercased() == "app" else {
            restartManagedDaemon()
            return
        }
        guard FileManager.default.fileExists(atPath: bundleURL.path) else {
            bubbleController.showToast("应用路径已移动，请从新位置重新打开 AGY-Pet", duration: 3.5)
            return
        }
        isRelaunching = true
        daemon.shutdownManagedDaemonSync()
        releaseSingleInstanceLock()

        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.activates = showInDock
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: cfg) { _, error in
            Task { @MainActor in
                if let error {
                    let alert = NSAlert()
                    alert.messageText = "重启 AGY-Pet 失败"
                    alert.informativeText = "无法拉起新实例（\(error.localizedDescription)），请手动重新打开应用。"
                    alert.alertStyle = .warning
                    alert.runModal()
                }
                NSApp.terminate(nil)
            }
        }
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

    func toggleLaunchAtLogin(targetEnabled: Bool? = nil) {
        guard #available(macOS 13.0, *) else {
            bubbleController.showToast("需要 macOS 13 或更高版本支持开机启动", duration: 3.0)
            return
        }
        let currentlyEnabled = (SMAppService.mainApp.status == .enabled)
        let wantEnabled = targetEnabled ?? !currentlyEnabled
        do {
            if !wantEnabled {
                if currentlyEnabled {
                    try SMAppService.mainApp.unregister()
                }
                let enabled = (SMAppService.mainApp.status == .enabled)
                statusBarController.isLaunchAtLoginEnabled = enabled
                settingsController.updateAppPrefs(showInDock: showInDock, launchAtLogin: enabled)
                bubbleController.showToast("已关闭开机自动启动", duration: 2.4)
            } else {
                try SMAppService.mainApp.register()
                let status = SMAppService.mainApp.status
                let enabled = (status == .enabled)
                statusBarController.isLaunchAtLoginEnabled = enabled
                settingsController.updateAppPrefs(showInDock: showInDock, launchAtLogin: enabled)
                if status == .requiresApproval {
                    bubbleController.showToast("请在「系统设置 → 登录项」中批准开机启动", duration: 3.6)
                } else {
                    bubbleController.showToast("已开启开机自动启动 ✨", duration: 2.6)
                }
            }
        } catch {
            let enabled = Self.isLaunchAtLoginEnabled()
            statusBarController.isLaunchAtLoginEnabled = enabled
            settingsController.updateAppPrefs(showInDock: showInDock, launchAtLogin: enabled)
            bubbleController.showToast("开机启动设置失败：请确保 AgyPet.app 位于 /Applications", duration: 3.8)
        }
    }

    func restartManagedDaemon() {
        guard !isRestartingDaemon else { return }
        isRestartingDaemon = true
        bubbleController.showToast("正在重启后台服务…", duration: 2.5)
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { self.isRestartingDaemon = false }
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
        daemon.startVoiceWebSocket()
    }

    func syncAllFromDaemon() async {
        async let healthTask = daemon.checkHealth()
        async let stateTask = daemon.fetchState()
        async let personasTask = daemon.fetchPersonas()
        async let voicesTask = daemon.fetchVoices()
        async let packsTask = daemon.fetchPacks()
        async let providersTask = daemon.fetchVoiceProviders()
        async let ownerVoiceprintTask = daemon.fetchOwnerVoiceprintStatus()

        let (health, state, fetchedPersonas, fetchedVoices, fetchedPacks, providers, ownerVP) = await (
            healthTask, stateTask, personasTask, voicesTask, packsTask, providersTask, ownerVoiceprintTask
        )

        self.latestHealth = health
        self.voiceProviderStatus = providers
        if let ownerVP = ownerVP {
            self.ownerVoiceprintStatus = ownerVP
            self.settingsController.updateOwnerVoiceprintStatus(ownerVP)
        }
        self.syncChatSpeakerLockStateForConfigOrOwnerChange()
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
        let effectiveApprovalCount = max(activeList.filter { $0.status == "approval" }.count, pendingCount)
        petController.setTasksState(
            active: activeList,
            pendingApprovals: pendingCount,
            completed: snapshot.completedTasks ?? []
        )
        statusBarController.runningTaskCount = activeList.filter { $0.status != "approval" }.count
        statusBarController.pendingApprovalCount = effectiveApprovalCount
        systemMonitor.syncSnoozedCategoriesFromDaemon(snapshot.snoozedCategoryNames)

        let daemonShowcase = snapshot.showcaseActive ?? false
        if daemonShowcase {
            stopLocalShowcase()
        }
        if isDaemonShowcaseActive != daemonShowcase {
            isDaemonShowcaseActive = daemonShowcase
            syncShowcaseUI()
        }

        let inExplicitVoiceReply = activeVoiceMode != nil || isChatModeActive || Date() < userVoiceReplyGraceUntil
        let rawState = PetState(rawValue: snapshot.state) ?? .idle
        let nextState: PetState = (isQuietMeetingActive && !inExplicitVoiceReply && rawState == .speaking)
            ? (activeList.isEmpty ? .idle : .working)
            : rawState
        self.lastDaemonState = nextState
        if !isAudioSpeaking && nextState != petController.currentState {
            petController.setState(nextState)
        }
        let iconState: PetState = effectiveApprovalCount > 0
            ? .approval
            : (isAudioSpeaking ? .speaking : nextState)
        statusBarController.updateIcon(state: iconState, connected: daemonConnected)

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

    func applyConfigLocally(
        _ newConfig: AppConfig,
        updatePack: Bool,
        animatePackSwitch: Bool = false,
        announceIdleMotion: Bool = false,
        announceWorkMotion: Bool = false,
        announceBusyMotion: Bool = false,
        announceMotionPolicy: Bool = false,
        forceAll: Bool = false
    ) {
        let prevConfig = self.config
        let oldPackId = prevConfig.packId
        let packIdChanged = (oldPackId != newConfig.packId)
        self.config = newConfig
        appWatcher.config = newConfig
        systemMonitor.config = newConfig
        audioManager.isMuted = !newConfig.ttsEnabled
        voiceEngine.isMuted = !newConfig.ttsEnabled

        if forceAll || prevConfig.antiScreenshare != newConfig.antiScreenshare {
            petController.applyAntiScreenshare(newConfig.antiScreenshare)
            bubbleController.applyAntiScreenshare(newConfig.antiScreenshare)
            voiceCapsuleController.applyAntiScreenshare(newConfig.antiScreenshare)
            detailCardController.applyAntiScreenshare(newConfig.antiScreenshare)
            transcriptDrawerController.applyAntiScreenshare(newConfig.antiScreenshare)
        }
        if forceAll || abs(prevConfig.scale - newConfig.scale) >= 0.0001 {
            petController.setScale(newConfig.scale)
        }
        if forceAll || prevConfig.sceneBackground != newConfig.sceneBackground || prevConfig.autonomousLife != newConfig.autonomousLife {
            petController.setSceneOptions(sceneBackground: newConfig.sceneBackground, autonomousLife: newConfig.autonomousLife)
        }
        if forceAll || prevConfig.chatterLevel != newConfig.chatterLevel {
            petController.setChatterLevel(newConfig.chatterLevel)
        }
        if forceAll || prevConfig.patrolEnabled != newConfig.patrolEnabled {
            petController.setPatrolEnabled(newConfig.patrolEnabled)
        }
        let nextIdleMotion = newConfig.idleMotion(for: newConfig.packId)
        if forceAll || packIdChanged || announceIdleMotion || prevConfig.idleMotion(for: oldPackId) != nextIdleMotion {
            petController.setIdleMotionConfig(nextIdleMotion, packId: newConfig.packId, announce: announceIdleMotion)
        }
        let nextWorkMotions = newConfig.workMotionsOverride(for: newConfig.packId)
        if forceAll || packIdChanged || announceWorkMotion || prevConfig.workMotionsOverride(for: oldPackId) != nextWorkMotions {
            petController.setWorkMotionsOverride(nextWorkMotions, packId: newConfig.packId, announce: announceWorkMotion)
        }
        let nextBusyMotions = newConfig.busyMotionsOverride(for: newConfig.packId)
        if forceAll || packIdChanged || announceBusyMotion || prevConfig.busyMotionsOverride(for: oldPackId) != nextBusyMotions {
            petController.setBusyMotionsOverride(nextBusyMotions, packId: newConfig.packId, announce: announceBusyMotion)
        }
        let nextMotionPolicy = newConfig.motionPolicy(for: newConfig.packId)
        if forceAll || packIdChanged || announceMotionPolicy || prevConfig.motionPolicy(for: oldPackId) != nextMotionPolicy {
            petController.setMotionPolicy(nextMotionPolicy, packId: newConfig.packId, announce: announceMotionPolicy)
        }
        if forceAll || prevConfig.systemMonitorEnabled != newConfig.systemMonitorEnabled
            || prevConfig.topPillMode != newConfig.topPillMode
            || prevConfig.manualMood != newConfig.manualMood {
            petController.setSystemState(
                systemMonitor.metrics,
                enabled: newConfig.systemMonitorEnabled,
                topPillMode: newConfig.topPillMode,
                manualMood: newConfig.manualMood
            )
        }
        if forceAll || prevConfig.fxLevel != newConfig.fxLevel {
            petController.setFxLevel(newConfig.fxLevel)
        }
        if forceAll || prevConfig.motionSpeed != newConfig.motionSpeed {
            petController.setMotionSpeed(newConfig.motionSpeed)
        }
        let nextClipSpeeds = newConfig.clipSpeedOverrides(for: newConfig.packId)
        if forceAll || packIdChanged || prevConfig.clipSpeedOverrides(for: oldPackId) != nextClipSpeeds {
            petController.setClipSpeedOverrides(nextClipSpeeds, packId: newConfig.packId)
        }
        let nextSigClips = newConfig.signatureClipsOverride(for: newConfig.packId)
        if forceAll || packIdChanged || prevConfig.signatureClipsOverride(for: oldPackId) != nextSigClips {
            petController.setSignatureClipsOverride(nextSigClips, packId: newConfig.packId)
        }
        if forceAll || abs(prevConfig.bubbleScale - newConfig.bubbleScale) >= 0.0001 {
            bubbleController.setBubbleScale(newConfig.bubbleScale)
        }
        if forceAll || prevConfig.bubblePosition != newConfig.bubblePosition {
            bubbleController.setBubblePosition(newConfig.bubblePosition)
            voiceCapsuleController.setBubblePosition(newConfig.bubblePosition)
        }
        if forceAll || prevConfig.ttsEnabled != newConfig.ttsEnabled {
            bubbleController.setTTSEnabled(newConfig.ttsEnabled)
        }
        if forceAll || prevConfig.sttFinalizeTimeoutSec != newConfig.sttFinalizeTimeoutSec {
            voiceRecognizer.finalizeTimeoutSec = newConfig.sttFinalizeTimeoutSec
        }
        if forceAll || packIdChanged || prevConfig.sttHotwords != newConfig.sttHotwords {
            voiceRecognizer.activePackId = newConfig.packId
            voiceRecognizer.contextualStrings = AppConfig.effectiveSTTHotwords(newConfig.sttHotwords, activePack: activePack)
        }
        if forceAll || prevConfig.speakerGuestBypass != newConfig.speakerGuestBypass || prevConfig.speakerLockEnabled != newConfig.speakerLockEnabled {
            syncChatSpeakerLockStateForConfigOrOwnerChange()
        }
        if forceAll || prevConfig.isVoiceChatAvailable != newConfig.isVoiceChatAvailable {
            petController.setVoiceChatAvailable(newConfig.isVoiceChatAvailable)
        }
        if !newConfig.ttsEnabled && (audioManager.playbackState.isActive || voiceEngine.isPlayingStream) {
            _ = voiceEngine.stopStreamPlayback(reason: "tts_disabled")
            audioManager.bargeIn()
        }
        if !newConfig.sttEnabled || !newConfig.companionEnabled {
            if isChatModeActive {
                exitChatMode(reason: nil)
            }
            if activeVoiceMode != nil {
                cancelVoiceCapture()
            }
        }
        syncAppNapPrevention()
        if forceAll || prevConfig.systemMonitorEnabled != newConfig.systemMonitorEnabled {
            if newConfig.systemMonitorEnabled {
                if !appWatcher.isRunning {
                    appWatcher.start()
                }
                if !systemMonitor.isRunning {
                    systemMonitor.start()
                }
            } else {
                if appWatcher.isRunning {
                    appWatcher.stop()
                }
                if systemMonitor.isRunning {
                    systemMonitor.stop()
                }
            }
        }
        if forceAll || prevConfig.petWindowEnabled != newConfig.petWindowEnabled {
            if !newConfig.petWindowEnabled {
                stopLocalShowcase()
            } else if !prevConfig.petWindowEnabled {
                isManuallyHidden = false
                if !petController.hasLoadedPetMedia {
                    petController.setPack(packId: newConfig.packId, archetype: activePack?.resolvedArchetype, daemonBaseURL: daemon.baseURL.absoluteString)
                }
            }
            syncPanelVisibility()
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
        if !didStartAnimatedSwitch && (forceAll || packIdChanged) {
            syncActivePackIdentity()
        }
        if forceAll || prevConfig.companionModel != newConfig.companionModel {
            companionEffectiveModel = newConfig.companionModel.isEmpty
                ? companionAutoEffectiveModel
                : newConfig.companionModel
            settingsController.updateCompanionModels(
                models: companionModels,
                effectiveModel: companionEffectiveModel,
                source: companionModelsSource,
                loading: isFetchingCompanionModels
            )
        }
        statusBarController.currentConfig = newConfig
        settingsController.updateConfig(newConfig)
    }

    func applyConfigPatch(_ patch: [String: Any]) {
        var next = config
        var packChanged = false

        var effectivePatch = patch
        let prevScale = next.scale
        let prevBubble = next.bubbleScale
        let prevLinked = next.bubbleScaleLinked

        let patchLinked = patch["bubbleScaleLinked"] as? Bool
        let patchScale = (patch["scale"] as? Double) ?? (patch["scale"] as? NSNumber)?.doubleValue
        let patchBubble = (patch["bubbleScale"] as? Double) ?? (patch["bubbleScale"] as? NSNumber)?.doubleValue
        let patchRatio = (patch["bubbleScaleRatio"] as? Double) ?? (patch["bubbleScaleRatio"] as? NSNumber)?.doubleValue

        if let linked = patchLinked {
            next.bubbleScaleLinked = linked
        }
        if let ratio = patchRatio {
            next.bubbleScaleRatio = ScalePreset.clampRatio(ratio)
        }
        if let s = patchScale {
            next.scale = ScalePreset.clamp(s)
        }
        if let bs = patchBubble {
            next.bubbleScale = ScalePreset.clampBubble(bs)
            if patchRatio == nil {
                next.bubbleScaleRatio = ScalePreset.clampRatio(next.bubbleScale / max(0.6, next.scale))
                effectivePatch["bubbleScaleRatio"] = next.bubbleScaleRatio
            }
        } else if let linked = patchLinked, linked && !prevLinked {
            if patchRatio == nil {
                next.bubbleScaleRatio = ScalePreset.clampRatio(prevBubble / max(0.6, prevScale))
                effectivePatch["bubbleScaleRatio"] = next.bubbleScaleRatio
            }
            if patchScale != nil || patchRatio != nil {
                next.bubbleScale = ScalePreset.scaledBubble(scale: next.scale, ratio: next.bubbleScaleRatio)
                effectivePatch["bubbleScale"] = next.bubbleScale
            }
        } else if next.bubbleScaleLinked && (patchScale != nil || patchRatio != nil) {
            next.bubbleScale = ScalePreset.scaledBubble(scale: next.scale, ratio: next.bubbleScaleRatio)
            effectivePatch["bubbleScale"] = next.bubbleScale
        }
        if let pid = patch["personaId"] as? String { next.personaId = pid }
        if let vid = patch["voiceId"] as? String { next.voiceId = AppConfig.normalizeVoiceId(vid) }
        if let nick = patch["userNickname"] as? String { next.userNickname = nick }
        if let chatter = patch["chatterLevel"] as? String { next.chatterLevel = AppConfig.normalizeChatterLevel(chatter) }
        if let verbosity = patch["voiceVerbosity"] as? String { next.voiceVerbosity = VoiceVerbosity.normalize(verbosity).rawValue }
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

        let patchRuntimeMode = (patch["runtimeMode"] as? String).map { AppConfig.normalizeRuntimeMode($0) }
        let patchPetWindow = patch["petWindowEnabled"] as? Bool
        let patchTTS = patch["ttsEnabled"] as? Bool
        let patchSTT = patch["sttEnabled"] as? Bool
        let patchCompanion = patch["companionEnabled"] as? Bool
        let patchSysMon = patch["systemMonitorEnabled"] as? Bool
        let hasIndividualServiceToggle = (patchPetWindow != nil || patchTTS != nil || patchSTT != nil || patchCompanion != nil || patchSysMon != nil)

        if let mode = patchRuntimeMode, mode != "custom" {
            next.applyRuntimeModePreset(mode)
        }
        if let petWin = patchPetWindow { next.petWindowEnabled = petWin }
        if let tts = patchTTS { next.ttsEnabled = tts }
        if let stt = patchSTT { next.sttEnabled = stt }
        if let comp = patchCompanion { next.companionEnabled = comp }
        if let rawCompanionModel = patch["companionModel"] as? String {
            let normalizedModel = AppConfig.normalizeCompanionModel(rawCompanionModel)
            next.companionModel = normalizedModel
            effectivePatch["companionModel"] = normalizedModel
            companionEffectiveModel = normalizedModel.isEmpty ? companionAutoEffectiveModel : normalizedModel
        }
        if let knowledgeRead = patch["companionKnowledgeReadEnabled"] as? Bool {
            next.companionKnowledgeReadEnabled = knowledgeRead
        }
        if let ideContext = patch["companionIdeContextEnabled"] as? Bool {
            next.companionIdeContextEnabled = ideContext
        }
        if let profileEnabled = patch["companionProfileEnabled"] as? Bool {
            next.companionProfileEnabled = profileEnabled
        }
        if let sysMon = patchSysMon { next.systemMonitorEnabled = sysMon }
        if hasIndividualServiceToggle || patchRuntimeMode == "custom" {
            next.runtimeMode = AppConfig.deriveRuntimeMode(
                petWindowEnabled: next.petWindowEnabled,
                ttsEnabled: next.ttsEnabled,
                sttEnabled: next.sttEnabled,
                companionEnabled: next.companionEnabled,
                systemMonitorEnabled: next.systemMonitorEnabled
            )
        }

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
        if let speakerLock = patch["speakerLockEnabled"] as? Bool {
            next.speakerLockEnabled = speakerLock
        }
        if let speakerMode = patch["speakerLockMode"] as? String {
            next.speakerLockMode = AppConfig.normalizeSpeakerLockMode(speakerMode)
        }
        if let guestBypass = patch["speakerGuestBypass"] as? Bool {
            next.speakerGuestBypass = guestBypass
        }
        if let guestWake = patch["speakerGuestWakeEnabled"] as? Bool {
            next.speakerGuestWakeEnabled = guestWake
        }
        if let wakeWords = patch["speakerGuestWakeWords"] as? [String] {
            next.speakerGuestWakeWords = wakeWords
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let overlapSep = patch["speakerOverlapSepEnabled"] as? Bool {
            next.speakerOverlapSepEnabled = overlapSep
        }
        if let neuralVad = patch["neuralVadEnabled"] as? Bool {
            next.neuralVadEnabled = neuralVad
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
        var workMotionChangedForActivePack = false
        if let rawWork = patch["packWorkMotions"] as? [String: Any] {
            var updatedWork = next.packWorkMotions
            for (pid, val) in rawWork {
                guard let arr = val as? [Any] else { continue }
                var seen = Set<String>()
                let cleaned = arr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
                if cleaned.isEmpty {
                    updatedWork.removeValue(forKey: pid)
                } else {
                    updatedWork[pid] = cleaned
                }
                if pid == next.packId {
                    workMotionChangedForActivePack = true
                }
            }
            next.packWorkMotions = updatedWork
        }
        var busyMotionChangedForActivePack = false
        if let rawBusy = patch["packBusyMotions"] as? [String: Any] {
            var updatedBusy = next.packBusyMotions
            for (pid, val) in rawBusy {
                guard let arr = val as? [Any] else { continue }
                var seen = Set<String>()
                let cleaned = arr.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && seen.insert($0).inserted }
                if cleaned.isEmpty {
                    updatedBusy.removeValue(forKey: pid)
                } else {
                    updatedBusy[pid] = cleaned
                }
                if pid == next.packId {
                    busyMotionChangedForActivePack = true
                }
            }
            next.packBusyMotions = updatedBusy
        }

        var motionPolicyChangedForActivePack = false
        if let rawPolicies = patch["packMotionPolicies"] as? [String: Any] {
            var updatedPolicies = next.packMotionPolicies
            for (pid, val) in rawPolicies {
                guard let dict = val as? [String: Any] else { continue }
                let existing = updatedPolicies[pid] ?? .default
                let entry = PackMotionPolicy(
                    idleOrder: (dict["idleOrder"] as? String) ?? existing.idleOrder,
                    idlePace: (dict["idlePace"] as? String) ?? existing.idlePace,
                    workOrder: (dict["workOrder"] as? String) ?? existing.workOrder,
                    workPace: (dict["workPace"] as? String) ?? existing.workPace,
                    busyOrder: (dict["busyOrder"] as? String) ?? existing.busyOrder,
                    busyPace: (dict["busyPace"] as? String) ?? existing.busyPace,
                    busyFollowWork: (dict["busyFollowWork"] as? Bool) ?? existing.busyFollowWork
                )
                if entry.isDefault {
                    updatedPolicies.removeValue(forKey: pid)
                } else {
                    updatedPolicies[pid] = entry
                }
                if pid == next.packId {
                    motionPolicyChangedForActivePack = true
                }
            }
            next.packMotionPolicies = updatedPolicies
        }

        applyConfigLocally(
            next,
            updatePack: packChanged,
            animatePackSwitch: packChanged,
            announceIdleMotion: idleMotionChangedForActivePack,
            announceWorkMotion: workMotionChangedForActivePack,
            announceBusyMotion: busyMotionChangedForActivePack,
            announceMotionPolicy: motionPolicyChangedForActivePack
        )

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
                guard serverCfg != self.config else { return }
                let serverPackChanged = (serverCfg.packId != self.config.packId)
                self.applyConfigLocally(serverCfg, updatePack: serverPackChanged)
            }
        }
    }

    func debounceScalePatch(_ patch: [String: Any]) {
        guard let patchData = try? JSONSerialization.data(withJSONObject: patch) else { return }
        lastLocalConfigPatchAt = Date()
        scaleDebounceTask?.cancel()
        scaleDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self = self else { return }
            self.inFlightConfigPatches += 1
            self.lastLocalConfigPatchAt = Date()
            defer {
                self.inFlightConfigPatches = max(0, self.inFlightConfigPatches - 1)
                self.lastLocalConfigPatchAt = Date()
            }
            _ = await self.daemon.updateConfigData(patchData)
        }
    }

    func debounceBubbleScalePatch(_ patch: [String: Any]) {
        guard let patchData = try? JSONSerialization.data(withJSONObject: patch) else { return }
        lastLocalConfigPatchAt = Date()
        bubbleScaleDebounceTask?.cancel()
        bubbleScaleDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled, let self = self else { return }
            self.inFlightConfigPatches += 1
            self.lastLocalConfigPatchAt = Date()
            defer {
                self.inFlightConfigPatches = max(0, self.inFlightConfigPatches - 1)
                self.lastLocalConfigPatchAt = Date()
            }
            _ = await self.daemon.updateConfigData(patchData)
        }
    }

}
