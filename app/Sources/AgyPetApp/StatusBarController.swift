import Foundation
import AppKit

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var symbolImageCache: [String: NSImage] = [:]
    private var lastIconStateKey: String = ""

    var currentConfig: AppConfig = .default
    var currentState: PetState = .idle
    var daemonConnected: Bool = false
    var isPetHidden: Bool = false
    var isEdgeDocked: Bool = false
    var isShowInDockEnabled: Bool = true
    var isLaunchAtLoginEnabled: Bool = false
    var isShowcaseActive: Bool = false
    var isChatModeActive: Bool = false
    var isTranscriptDrawerVisible: Bool = false
    var voiceTranscriptTurnCount: Int = 0
    var isSpeechActive: Bool = false
    var isSpeechPaused: Bool = false
    var runningTaskCount: Int = 0 {
        didSet {
            if runningTaskCount != oldValue {
                scheduleTriageRefreshIfNeeded(minInterval: 0.8)
            }
        }
    }
    var pendingApprovalCount: Int = 0 {
        didSet {
            if pendingApprovalCount != oldValue {
                scheduleTriageRefreshIfNeeded(minInterval: 0.4)
            }
        }
    }
    var triageSnapshot: TriageSnapshot = .empty
    var personas: [PersonaPreset] = PersonaPreset.defaults
    var voices: [VoicePreset] = VoicePreset.defaults
    var packs: [PackInfo] = PackInfo.defaults

    /// Shared daemon client injected by `AppDelegate` (avoids spawning duplicate `URLSession`s).
    var daemonClient: DaemonClient?
    private var lastTriageFetchAt: Date = .distantPast
    private var triageFetchTask: Task<Void, Never>?
    private weak var openMenu: NSMenu?

    var onTriageApprovalDecision: ((String, String) -> Void)?
    var onTriageFocusAgent: ((String, String?) -> Void)?
    var onStartVoice: ((VoiceHotkeyMode) -> Void)?
    var onToggleChatMode: (() -> Void)?
    var onResetSpeakerLock: (() -> Void)?
    var onStopSpeech: (() -> Void)?
    var onTogglePauseSpeech: (() -> Void)?
    var onSkipSpeech: (() -> Void)?
    var onToggleTTS: (() -> Void)?
    var onSelectRuntimeMode: ((String) -> Void)?
    var onSelectTaskReportMode: ((String) -> Void)?
    var onSelectSTTBackend: ((String) -> Void)?
    var onSelectVoiceVerbosity: ((String) -> Void)?
    var onToggleTranscriptDrawer: (() -> Void)?
    var onShowQuota: (() -> Void)?
    var onShowSystemMonitor: (() -> Void)?
    var onToggleShowcase: (() -> Void)?
    var onUpdatePackIdleMotion: ((String, PackIdleMotionConfig) -> Void)?
    var onOpenMotionPickerInSettings: (() -> Void)?
    var onSelectScale: ((Double) -> Void)?
    var onSelectMood: ((String) -> Void)?
    var onSelectBubblePosition: ((String) -> Void)?
    var onSelectFxLevel: ((String) -> Void)?
    var onSelectMotionSpeed: ((String) -> Void)?
    var onSelectPack: ((String) -> Void)?
    var onSelectPersona: ((String) -> Void)?
    var onSelectVoice: ((String) -> Void)?
    var onToggleSceneBackground: (() -> Void)?
    var onTogglePatrol: (() -> Void)?
    var onNextDailyScene: (() -> Void)?
    var onToggleAntiScreenshare: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onTogglePetVisible: (() -> Void)?
    var onUndockFromEdge: (() -> Void)?
    var onToggleShowInDock: (() -> Void)?
    var onToggleLaunchAtLogin: (() -> Void)?
    var onRelaunchApp: (() -> Void)?
    var onQuit: (() -> Void)?

    override init() {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "AGY-Pet") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "✦"
            }
            button.toolTip = "AGY-Pet · 桌面伴侣"
        }

        menu.delegate = self
        statusItem.menu = menu
    }

    func updateIcon(state: PetState, connected: Bool) {
        self.currentState = state
        let wasConnected = self.daemonConnected
        self.daemonConnected = connected
        if connected && (!wasConnected || pendingApprovalCount > 0 || runningTaskCount > 0 || state == .approval) {
            scheduleTriageRefreshIfNeeded(minInterval: 1.5)
        } else if !connected {
            triageSnapshot = .empty
        }
        guard let button = statusItem.button else { return }

        let isApprovalAlert = pendingApprovalCount > 0 || state == .approval
        let symbolName: String
        if isApprovalAlert {
            symbolName = "exclamationmark.shield.fill"
        } else {
            switch state {
            case .speaking:
                symbolName = "waveform"
            case .jealous:
                symbolName = "bolt.heart.fill"
            case .sleeping:
                symbolName = "moon.zzz.fill"
            default:
                symbolName = "sparkles"
            }
        }

        let iconKey = "\(symbolName)|\(isApprovalAlert)|\(connected)"
        if iconKey == lastIconStateKey { return }
        lastIconStateKey = iconKey

        let tint: NSColor? = isApprovalAlert ? .systemOrange : nil
        if let img = symbolImage(symbolName, tint: tint, pointSize: 14.0) {
            button.image = img
            button.title = ""
        } else {
            button.title = "✦"
        }
    }

    func buildContextMenu() -> NSMenu {
        let context = NSMenu()
        context.autoenablesItems = false
        populate(menu: context)
        if daemonConnected {
            refreshTriageSnapshot(repopulateMenu: context, force: false)
        }
        return context
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        if daemonConnected {
            refreshTriageSnapshot(repopulateMenu: menu, force: true)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        if openMenu === menu {
            openMenu = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.autoenablesItems = false
        populate(menu: menu)
        if daemonConnected {
            refreshTriageSnapshot(repopulateMenu: menu, force: false)
        }
    }

    private func scheduleTriageRefreshIfNeeded(minInterval: TimeInterval) {
        guard daemonConnected else { return }
        if Date().timeIntervalSince(lastTriageFetchAt) < minInterval { return }
        refreshTriageSnapshot(repopulateMenu: openMenu, force: false)
    }

    func refreshTriageNow() {
        refreshTriageSnapshot(repopulateMenu: openMenu, force: true)
    }

    private func refreshTriageSnapshot(repopulateMenu targetMenu: NSMenu?, force: Bool) {
        guard daemonConnected, let client = daemonClient else { return }
        if !force && Date().timeIntervalSince(lastTriageFetchAt) < 1.0 { return }
        lastTriageFetchAt = Date()
        triageFetchTask?.cancel()
        triageFetchTask = Task { @MainActor [weak self, weak targetMenu] in
            guard let self = self else { return }
            guard let snap = await client.fetchTriage(timeout: 3.0), !Task.isCancelled else {
                return
            }
            let changed = (snap != self.triageSnapshot)
            self.triageSnapshot = snap
            let liveNeedsYou = snap.needsYou.count
            if liveNeedsYou != self.pendingApprovalCount {
                self.pendingApprovalCount = liveNeedsYou
            }
            if changed, let liveMenu = targetMenu, self.openMenu === liveMenu {
                self.populate(menu: liveMenu)
            }
        }
    }

    // MARK: - SF Symbol & Menu Helpers

    private func symbolImage(_ name: String, tint: NSColor? = nil, pointSize: CGFloat = 13.5) -> NSImage? {
        let cacheKey = "\(name)|\(pointSize)|\(tint?.description ?? "tpl")"
        if let cached = symbolImageCache[cacheKey] {
            return cached
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
            return nil
        }
        let result: NSImage
        if let tint = tint {
            let colored = base.withSymbolConfiguration(.init(hierarchicalColor: tint)) ?? base
            colored.isTemplate = false
            result = colored
        } else {
            base.isTemplate = true
            result = base
        }
        symbolImageCache[cacheKey] = result
        return result
    }

    private func makeItem(
        title: String,
        symbol: String? = nil,
        tint: NSColor? = nil,
        action: Selector? = nil,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        state: NSControl.StateValue = .off,
        representedObject: Any? = nil,
        toolTip: String? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.target = (action != nil) ? self : nil
        if !keyEquivalent.isEmpty && !modifiers.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        item.state = state
        item.representedObject = representedObject
        if let symbol = symbol {
            item.image = symbolImage(symbol, tint: tint)
        }
        if let toolTip = toolTip {
            item.toolTip = toolTip
        }
        return item
    }

    private func addSectionHeader(_ title: String, to targetMenu: NSMenu) {
        if #available(macOS 14.0, *) {
            targetMenu.addItem(NSMenuItem.sectionHeader(title: title))
        } else {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            targetMenu.addItem(item)
        }
    }

    // MARK: - Menu Population (Plan 1: Ultra-Clean Native macOS Layout)

    private func populate(menu: NSMenu) {
        menu.removeAllItems()

        // 1. Minimal Live Status Header (with live running / pending approval counts)
        let activePack = packs.first(where: { $0.id == currentConfig.packId })
        let packLabel = activePack?.selfName ?? activePack?.name ?? "AGY-Pet"
        let headerTitle: String
        if !daemonConnected {
            headerTitle = "\(packLabel) · 离线"
        } else if runningTaskCount > 0 || pendingApprovalCount > 0 {
            var parts: [String] = [packLabel]
            if runningTaskCount > 0 { parts.append("⚡\(runningTaskCount) 运行中") }
            if pendingApprovalCount > 0 { parts.append("🛡️\(pendingApprovalCount) 待审批") }
            headerTitle = parts.joined(separator: " · ")
        } else {
            let stateText = isChatModeActive ? "连续聊天中" : currentState.displayLabel
            headerTitle = "\(packLabel) · \(stateText)"
        }
        let headerTint: NSColor
        if !daemonConnected {
            headerTint = .tertiaryLabelColor
        } else if pendingApprovalCount > 0 {
            headerTint = .systemOrange
        } else {
            headerTint = .systemGreen
        }
        let header = makeItem(
            title: headerTitle,
            symbol: "circle.fill",
            tint: headerTint
        )
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        // 1.5 Multi-Agent Triage Queue ("You Are the Queue" interactive section)
        if populateTriageQueueSection(into: menu) {
            menu.addItem(.separator())
        }

        // 2. Dynamic Speech Controls (only shown while actively speaking)
        if isSpeechActive {
            menu.addItem(makeItem(
                title: "停止朗读",
                symbol: "stop.circle",
                action: #selector(handleStopSpeech)
            ))
            menu.addItem(makeItem(
                title: isSpeechPaused ? "继续朗读" : "暂停朗读",
                symbol: isSpeechPaused ? "play.circle" : "pause.circle",
                action: #selector(handleTogglePauseSpeech)
            ))
            menu.addItem(makeItem(
                title: "跳过本句",
                symbol: "forward.end",
                action: #selector(handleSkipSpeech)
            ))
            menu.addItem(.separator())
        }

        // 3. Primary Voice Actions (shown only when STT & AI Companion are enabled)
        if currentConfig.isVoiceChatAvailable {
            menu.addItem(makeItem(
                title: isChatModeActive ? "退出连续聊天" : "连续聊天模式",
                symbol: isChatModeActive ? "waveform.circle.fill" : "bubble.left.and.bubble.right",
                action: #selector(handleToggleChatMode),
                keyEquivalent: " ",
                modifiers: [.control, .option],
                state: isChatModeActive ? .on : .off,
                toolTip: "免唤醒多轮语音对话"
            ))

            if isChatModeActive {
                menu.addItem(makeItem(
                    title: "重锁说话人声纹",
                    symbol: "person.wave.2",
                    action: #selector(handleResetSpeakerLock),
                    toolTip: "清除当前连续聊天首音说话人声纹锁定，下次开口重新锁定"
                ))
            }

            menu.addItem(makeItem(
                title: "按住语音对话",
                symbol: "mic",
                action: #selector(handleVoiceAuto),
                keyEquivalent: " ",
                modifiers: [.option],
                toolTip: "按住说话或点击触发一次语音对话（⇧⌥Space 直发任务）"
            ))

            menu.addItem(buildVoiceVerbositySubmenu())

            let drawerTitle = voiceTranscriptTurnCount > 0
                ? "语音对话回顾抽屉（\(voiceTranscriptTurnCount)）"
                : "语音对话回顾抽屉"
            menu.addItem(makeItem(
                title: drawerTitle,
                symbol: "clock.arrow.circlepath",
                action: #selector(handleToggleTranscriptDrawer),
                state: isTranscriptDrawerVisible ? .on : .off,
                toolTip: "查看本次会话语音记录、被打断未播内容与 L3 详情卡"
            ))

            menu.addItem(.separator())
        } else {
            // Even when voice chat is disabled, allow inspecting existing session transcript if any
            if voiceTranscriptTurnCount > 0 || isTranscriptDrawerVisible {
                menu.addItem(makeItem(
                    title: "语音对话回顾抽屉（\(voiceTranscriptTurnCount)）",
                    symbol: "clock.arrow.circlepath",
                    action: #selector(handleToggleTranscriptDrawer),
                    state: isTranscriptDrawerVisible ? .on : .off
                ))
                menu.addItem(.separator())
            }
        }

        // 4. High-Frequency Core Actions
        menu.addItem(buildSwitchPackSubmenu(activeLabel: packLabel))

        menu.addItem(makeItem(
            title: "查看额度",
            symbol: "chart.bar",
            action: #selector(handleShowQuota)
        ))

        menu.addItem(makeItem(
            title: "电脑状态",
            symbol: "laptopcomputer",
            action: #selector(handleShowSystemMonitor)
        ))

        menu.addItem(.separator())

        // 5. 3-Tier Runtime Mode Switcher & Privacy Toggle
        menu.addItem(buildRuntimeModeSubmenu())

        menu.addItem(makeItem(
            title: "防录屏 / 共享屏幕隐身",
            symbol: "eye.trianglebadge.exclamationmark",
            action: #selector(handleToggleAntiScreenshare),
            state: currentConfig.antiScreenshare ? .on : .off
        ))

        menu.addItem(.separator())

        // 6. App Controls
        menu.addItem(makeItem(
            title: "设置…",
            symbol: "gearshape",
            action: #selector(handleOpenSettings),
            keyEquivalent: ",",
            modifiers: [.command]
        ))

        let effectivePetHidden = isPetHidden || !currentConfig.petWindowEnabled
        menu.addItem(makeItem(
            title: effectivePetHidden ? "显示桌宠" : "暂时隐藏桌宠",
            symbol: effectivePetHidden ? "eye" : "eye.slash",
            action: #selector(handleTogglePetVisible)
        ))

        if isEdgeDocked {
            menu.addItem(makeItem(
                title: "取消贴边",
                symbol: "arrow.left.and.right.square",
                action: #selector(handleUndockFromEdge),
                toolTip: "退出贴边模式回到桌面（贴边状态下也可向屏幕内侧直接拖出）"
            ))
        }

        menu.addItem(makeItem(
            title: "在程序坞显示图标",
            symbol: "dock.rectangle",
            action: #selector(handleToggleShowInDock),
            state: isShowInDockEnabled ? .on : .off,
            toolTip: "勾选后在程序坞常驻（可固定或右键退出）；取消后仅保留顶部菜单栏图标"
        ))

        menu.addItem(makeItem(
            title: "开机自动启动",
            symbol: "power",
            action: #selector(handleToggleLaunchAtLogin),
            state: isLaunchAtLoginEnabled ? .on : .off
        ))

        menu.addItem(.separator())

        // 7. Unified 2-Button Lifecycle Section
        menu.addItem(makeItem(
            title: "重启 AGY-Pet",
            symbol: "arrow.triangle.2.circlepath",
            action: #selector(handleRelaunchApp),
            toolTip: "重启 AGY-Pet 应用与后台服务"
        ))

        menu.addItem(makeItem(
            title: "退出 AGY-Pet",
            action: #selector(handleQuit),
            keyEquivalent: "q",
            modifiers: [.command]
        ))
    }

    // MARK: - Multi-Agent Triage Queue Section

    private struct TriageApprovalPayload {
        let requestId: String
        let decision: String
    }

    private struct TriageFocusPayload {
        let agent: String
        let workspace: String?
    }

    private func truncateTriageMenuText(_ text: String, maxChars: Int = 46) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxChars else { return trimmed }
        return String(trimmed.prefix(maxChars)) + "…"
    }

    private func populateTriageQueueSection(into menu: NSMenu) -> Bool {
        let snap = triageSnapshot
        let needsYouItems = snap.needsYou
        let erroredItems = snap.errored
        let workingItems = snap.working

        let hasLiveItems = !needsYouItems.isEmpty || !erroredItems.isEmpty || !workingItems.isEmpty
        let hasFallbackCounts = daemonConnected && (pendingApprovalCount > 0 || runningTaskCount > 0)
        guard hasLiveItems || hasFallbackCounts else {
            return false
        }

        // Group 1: Needs You (highest priority)
        if !needsYouItems.isEmpty {
            addSectionHeader("Needs You (\(needsYouItems.count))", to: menu)
            for item in needsYouItems.prefix(6) {
                let line = truncateTriageMenuText("[\(item.shortAgentLabel)] \(item.summary)", maxChars: 48)
                let wsTip = item.workspaceBaseName.isEmpty ? "" : "\n目录：\(item.workspace)"
                let ageTip = item.ageSec > 0 ? " · 已等待 \(item.formattedAge)" : ""
                let tip = "[\(item.agentName)] \(item.summary)\(ageTip)\(wsTip)"

                if item.canApprove, let reqID = item.requestId, !reqID.isEmpty {
                    let parent = makeItem(
                        title: line,
                        symbol: "exclamationmark.shield.fill",
                        tint: .systemOrange,
                        toolTip: tip
                    )
                    let sub = NSMenu()
                    sub.autoenablesItems = false

                    sub.addItem(makeItem(
                        title: "允许 Allow",
                        symbol: "checkmark.circle.fill",
                        tint: .systemGreen,
                        action: #selector(handleTriageApprovalAction(_:)),
                        representedObject: TriageApprovalPayload(requestId: reqID, decision: "allow")
                    ))
                    sub.addItem(makeItem(
                        title: "拒绝 Deny",
                        symbol: "xmark.circle.fill",
                        tint: .systemRed,
                        action: #selector(handleTriageApprovalAction(_:)),
                        representedObject: TriageApprovalPayload(requestId: reqID, decision: "deny")
                    ))
                    sub.addItem(makeItem(
                        title: "交给 IDE 确认",
                        symbol: "arrow.uturn.right",
                        action: #selector(handleTriageApprovalAction(_:)),
                        representedObject: TriageApprovalPayload(requestId: reqID, decision: "ask")
                    ))
                    sub.addItem(.separator())
                    sub.addItem(makeItem(
                        title: "跳转到 IDE / 终端（Jump to IDE）",
                        symbol: "arrow.up.forward.app",
                        tint: .systemBlue,
                        action: #selector(handleTriageFocusAgent(_:)),
                        representedObject: TriageFocusPayload(agent: item.agent, workspace: item.workspace.isEmpty ? nil : item.workspace)
                    ))
                    if !item.workspaceBaseName.isEmpty || item.ageSec > 0 {
                        sub.addItem(.separator())
                        var metaParts: [String] = []
                        if !item.workspaceBaseName.isEmpty { metaParts.append(item.workspaceBaseName) }
                        if item.ageSec > 0 { metaParts.append("等待 \(item.formattedAge)") }
                        let meta = NSMenuItem(title: metaParts.joined(separator: " · "), action: nil, keyEquivalent: "")
                        meta.isEnabled = false
                        sub.addItem(meta)
                    }
                    parent.submenu = sub
                    menu.addItem(parent)
                } else {
                    // Local-DB / IDE waiting approval: direct 1-click Jump to IDE
                    let jumpItem = makeItem(
                        title: "\(line)  ↗",
                        symbol: "exclamationmark.shield.fill",
                        tint: .systemOrange,
                        action: #selector(handleTriageFocusAgent(_:)),
                        representedObject: TriageFocusPayload(agent: item.agent, workspace: item.workspace.isEmpty ? nil : item.workspace),
                        toolTip: "\(tip)\n点击直接跳转到对应 IDE 处理确认"
                    )
                    menu.addItem(jumpItem)
                }
            }
        } else if pendingApprovalCount > 0 {
            addSectionHeader("Needs You (\(pendingApprovalCount))", to: menu)
            menu.addItem(makeItem(
                title: "正在同步待审批队列…（点击跳转 IDE）",
                symbol: "exclamationmark.shield.fill",
                tint: .systemOrange,
                action: #selector(handleTriageFocusAgent(_:)),
                representedObject: TriageFocusPayload(agent: "agy", workspace: nil)
            ))
        }

        // Group 2: Errored
        if !erroredItems.isEmpty {
            addSectionHeader("Errored (\(erroredItems.count))", to: menu)
            for item in erroredItems.prefix(4) {
                let line = truncateTriageMenuText("[\(item.shortAgentLabel)] \(item.summary)", maxChars: 48)
                menu.addItem(makeItem(
                    title: "\(line)  ↗",
                    symbol: "exclamationmark.triangle.fill",
                    tint: .systemRed,
                    action: #selector(handleTriageFocusAgent(_:)),
                    representedObject: TriageFocusPayload(agent: item.agent, workspace: item.workspace.isEmpty ? nil : item.workspace),
                    toolTip: "[\(item.agentName)] \(item.summary)\n点击跳转到对应 IDE 查看异常"
                ))
            }
        }

        // Group 3: Working
        if !workingItems.isEmpty {
            addSectionHeader("Working (\(workingItems.count))", to: menu)
            for item in workingItems.prefix(6) {
                let wsSuffix = item.workspaceBaseName.isEmpty ? "" : " · \(item.workspaceBaseName)"
                let line = truncateTriageMenuText("[\(item.shortAgentLabel)] \(item.summary)\(wsSuffix)", maxChars: 48)
                menu.addItem(makeItem(
                    title: "\(line)  ↗",
                    symbol: "bolt.fill",
                    tint: .systemGreen,
                    action: #selector(handleTriageFocusAgent(_:)),
                    representedObject: TriageFocusPayload(agent: item.agent, workspace: item.workspace.isEmpty ? nil : item.workspace),
                    toolTip: "[\(item.agentName)] \(item.summary)\n点击跳转到对应 IDE / 终端"
                ))
            }
        } else if runningTaskCount > 0 && needsYouItems.isEmpty {
            addSectionHeader("Working (\(runningTaskCount))", to: menu)
            menu.addItem(makeItem(
                title: "\(runningTaskCount) 个任务运行中（点击跳转 IDE）",
                symbol: "bolt.fill",
                tint: .systemGreen,
                action: #selector(handleTriageFocusAgent(_:)),
                representedObject: TriageFocusPayload(agent: "agy", workspace: nil)
            ))
        }

        return true
    }

    @objc private func handleTriageApprovalAction(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? TriageApprovalPayload else { return }
        if let cb = onTriageApprovalDecision {
            cb(payload.requestId, payload.decision)
        } else if let client = daemonClient {
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                _ = await client.resolveApproval(requestId: payload.requestId, decision: payload.decision)
                self.refreshTriageSnapshot(repopulateMenu: nil, force: true)
            }
        }
    }

    @objc private func handleTriageFocusAgent(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? TriageFocusPayload else { return }
        if let cb = onTriageFocusAgent {
            cb(payload.agent, payload.workspace)
        } else {
            DaemonClient.focusAgentApp(agent: payload.agent, workspace: payload.workspace)
        }
    }

    // MARK: - Voice Verbosity Submenu (L0-L3)

    private func buildVoiceVerbositySubmenu() -> NSMenuItem {
        let current = VoiceVerbosity.normalize(currentConfig.voiceVerbosity)
        let shortName: String
        switch current {
        case .auto: shortName = "智能自动"
        case .concise: shortName = "极简"
        case .balanced: shortName = "精讲"
        case .textOnly: shortName = "仅看文字"
        }
        let parent = makeItem(
            title: "语音输出量档位（\(shortName)）",
            symbol: "text.alignleft"
        )
        let sub = NSMenu()
        sub.autoenablesItems = false
        let options: [(VoiceVerbosity, String, String)] = [
            (.auto, "智能自动（L0–L3 声画分离）", "简单问题简短答，复杂代码自动弹出 L3 详情卡"),
            (.concise, "极简（≤L1 短口语）", "始终保持简短利落的一两句口播"),
            (.balanced, "精讲（L1–L2 结构要点）", "按分点清晰讲解重点内容"),
            (.textOnly, "仅看文字（静音卡片）", "静默不发声，仅在屏幕上展示文字与详情卡")
        ]
        for (lvl, title, tip) in options {
            sub.addItem(makeItem(
                title: title,
                action: #selector(handleSelectVoiceVerbosity(_:)),
                state: current == lvl ? .on : .off,
                representedObject: lvl.rawValue,
                toolTip: tip
            ))
        }
        parent.submenu = sub
        return parent
    }

    // MARK: - Plan 1 Lightweight Pack Switcher Submenu

    private func buildSwitchPackSubmenu(activeLabel: String) -> NSMenuItem {
        let parent = makeItem(title: "切换角色（\(activeLabel)）", symbol: "person.crop.circle")
        let sub = NSMenu()
        sub.autoenablesItems = false

        let sortedPacks = packs.sorted { a, b in
            let rank: (PackInfo) -> Int = { p in
                switch p.id {
                case "dafeiyu": return 0
                case "doujie-heisi": return 1
                case "claude-ojou": return 2
                case "gpt-dragon": return 3
                case "doubao-hanpi": return 4
                case "gemini-chan": return 5
                case "gemini-violet": return 6
                case "qwen-chan": return 7
                case "grok-chan": return 8
                default: return 9
                }
            }
            let ra = rank(a), rb = rank(b)
            return ra != rb ? ra < rb : a.id < b.id
        }

        for pk in sortedPacks {
            let suffix = pk.is3DModel ? "（3D）" : ""
            sub.addItem(makeItem(
                title: "\(pk.name)\(suffix)",
                action: #selector(handleSelectPack(_:)),
                state: pk.id == currentConfig.packId ? .on : .off,
                representedObject: pk.id
            ))
        }

        sub.addItem(.separator())
        sub.addItem(makeItem(
            title: "管理动作、倍速与招牌…",
            symbol: "slider.horizontal.3",
            action: #selector(handleOpenMotionPickerInSettings)
        ))

        parent.submenu = sub
        return parent
    }

    // MARK: - Submenu Builders

    private func buildRuntimeModeSubmenu() -> NSMenuItem {
        let mode = currentConfig.normalizedRuntimeMode
        let label: String
        let symbol: String
        let tint: NSColor
        switch mode {
        case "eco":
            label = "极省模式"
            symbol = "battery.25"
            tint = .systemTeal
        case "minimal":
            label = "轻量伴侣"
            symbol = "leaf"
            tint = .systemGreen
        case "custom":
            label = "自定义"
            symbol = "slider.horizontal.3"
            tint = .systemOrange
        default:
            label = "全能语音"
            symbol = "bolt.fill"
            tint = .systemPurple
        }

        let parent = makeItem(
            title: "运行模式（\(label)）",
            symbol: symbol,
            tint: tint
        )
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.addItem(makeItem(
            title: "🪫 极省模式 · 仅提醒",
            action: #selector(handleSelectRuntimeMode(_:)),
            state: mode == "eco" ? .on : .off,
            representedObject: "eco",
            toolTip: "仅留 AI 提醒与审批，关桌宠动画、语音与电脑感知（0 GPU，~30MB）"
        ))
        sub.addItem(makeItem(
            title: "🪶 轻量伴侣 · 零语音模型",
            action: #selector(handleSelectRuntimeMode(_:)),
            state: mode == "minimal" ? .on : .off,
            representedObject: "minimal",
            toolTip: "保留桌宠动画、互动与电脑感知，彻底关闭语音与 AI 伴侣进程（~80MB）"
        ))
        sub.addItem(makeItem(
            title: "🚀 全能语音 · 完整功能",
            action: #selector(handleSelectRuntimeMode(_:)),
            state: mode == "super" ? .on : .off,
            representedObject: "super",
            toolTip: "开启全部能力：桌宠动画、语音合成 TTS、语音识别 STT、AI 伴侣与电脑感知"
        ))
        if mode == "custom" {
            sub.addItem(.separator())
            let customItem = makeItem(
                title: "🎛️ 当前为自定义服务组合（在设置中心微调）",
                action: #selector(handleOpenSettings),
                state: .on
            )
            sub.addItem(customItem)
        }
        parent.submenu = sub
        return parent
    }

    private func buildMoodSubmenu() -> NSMenuItem {
        let curLabel = MoodPresetOption.displayLabel(for: currentConfig.manualMood, topPillMode: currentConfig.topPillMode)
        let isOff = (currentConfig.topPillMode == "hidden" || currentConfig.manualMood == "off")
        let parent = makeItem(title: "当前心情/状态（\(curLabel)）", symbol: isOff ? "tag.slash" : "face.smiling")
        let sub = NSMenu()
        sub.autoenablesItems = false

        sub.addItem(makeItem(
            title: "自动感知（推荐）",
            symbol: "sparkles",
            action: #selector(handleSelectMood(_:)),
            state: (!isOff && currentConfig.manualMood.isEmpty) ? .on : .off,
            representedObject: ""
        ))
        sub.addItem(makeItem(
            title: "关闭头顶状态胶囊",
            symbol: "eye.slash",
            action: #selector(handleSelectMood(_:)),
            state: isOff ? .on : .off,
            representedObject: "off"
        ))

        let groups = ["工作与专注", "摸鱼与生活", "情绪与陪伴"]
        for g in groups {
            sub.addItem(.separator())
            addSectionHeader(g, to: sub)
            for item in MoodPresetOption.all where item.group == g {
                sub.addItem(makeItem(
                    title: "\(item.emoji) \(item.label)",
                    action: #selector(handleSelectMood(_:)),
                    state: (!isOff && currentConfig.manualMood == item.id) ? .on : .off,
                    representedObject: item.id
                ))
            }
        }

        parent.submenu = sub
        return parent
    }

    private func buildAppearanceSubmenu() -> NSMenuItem {
        let parent = makeItem(title: "角色与外观", symbol: "person.crop.circle")
        let sub = NSMenu()
        sub.autoenablesItems = false

        addSectionHeader("切换角色", to: sub)
        let sortedPacks = packs.sorted { a, b in
            let rank: (PackInfo) -> Int = { p in
                switch p.id {
                case "dafeiyu": return 0
                case "doujie-heisi": return 1
                case "claude-ojou": return 2
                case "gpt-dragon": return 3
                case "doubao-hanpi": return 4
                case "gemini-chan": return 5
                case "gemini-violet": return 6
                case "qwen-chan": return 7
                case "grok-chan": return 8
                default: return 9
                }
            }
            let ra = rank(a), rb = rank(b)
            return ra != rb ? ra < rb : a.id < b.id
        }
        for pk in sortedPacks {
            let suffix = pk.is3DModel ? "（3D）" : ""
            sub.addItem(makeItem(
                title: "\(pk.name)\(suffix)",
                action: #selector(handleSelectPack(_:)),
                state: pk.id == currentConfig.packId ? .on : .off,
                representedObject: pk.id
            ))
        }

        sub.addItem(.separator())

        // Scale nested submenu
        let pct = Int((currentConfig.scale * 100).rounded())
        let sizeParent = makeItem(title: "人物大小（\(pct)%）", symbol: "arrow.up.left.and.arrow.down.right")
        let sizeMenu = NSMenu()
        sizeMenu.autoenablesItems = false
        for preset in ScalePreset.all {
            sizeMenu.addItem(makeItem(
                title: preset.label,
                action: #selector(handleSelectScale(_:)),
                state: abs(currentConfig.scale - preset.value) < 0.04 ? .on : .off,
                representedObject: preset.value
            ))
        }
        sizeMenu.addItem(.separator())
        let hintItem = NSMenuItem(title: "悬停宠物按 ⌘+滚轮 可无级缩放", action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        sizeMenu.addItem(hintItem)
        sizeParent.submenu = sizeMenu
        sub.addItem(sizeParent)

        sub.addItem(makeItem(
            title: "桌面微光投影",
            symbol: "sun.max",
            action: #selector(handleToggleSceneBackground),
            state: currentConfig.sceneBackground ? .on : .off
        ))

        // Bubble docking position submenu
        let bPosName: String
        switch currentConfig.bubblePosition {
        case "top": bPosName = "正上方"
        case "bottom": bPosName = "正下方"
        case "smart_side": bPosName = "智能侧边"
        default: bPosName = "智能上下"
        }
        let bPosParent = makeItem(title: "汇报卡片位置（\(bPosName)）", symbol: "text.bubble")
        let bPosMenu = NSMenu()
        bPosMenu.autoenablesItems = false
        let bPosOptions: [(String, String)] = [
            ("smart_vertical", "智能上下（默认；碎碎念/聊天自动头部 45° 斜上避边）"),
            ("top", "固定人物正上方"),
            ("bottom", "固定人物正下方"),
            ("smart_side", "智能左右侧边")
        ]
        for (val, title) in bPosOptions {
            bPosMenu.addItem(makeItem(
                title: title,
                action: #selector(handleSelectBubblePosition(_:)),
                state: currentConfig.bubblePosition == val ? .on : .off,
                representedObject: val
            ))
        }
        bPosParent.submenu = bPosMenu
        sub.addItem(bPosParent)

        // Ambient & interaction FX level submenu
        let fxName: String
        switch currentConfig.fxLevel {
        case "ambient": fxName = "轻氛围"
        case "off": fxName = "已关闭"
        default: fxName = "精致互动"
        }
        let fxParent = makeItem(title: "身边特效（\(fxName)）", symbol: "wand.and.rays")
        let fxMenu = NSMenu()
        fxMenu.autoenablesItems = false
        let fxOptions: [(String, String)] = [
            ("minimal", "✨ 精致互动（默认，平时零干扰）"),
            ("ambient", "🌌 精致互动 + 轻氛围微尘"),
            ("off", "🚫 关闭全部特效")
        ]
        for (val, title) in fxOptions {
            fxMenu.addItem(makeItem(
                title: title,
                action: #selector(handleSelectFxLevel(_:)),
                state: currentConfig.fxLevel == val ? .on : .off,
                representedObject: val
            ))
        }
        fxParent.submenu = fxMenu
        sub.addItem(fxParent)

        // Motion playback speed preset submenu
        let spdName: String
        switch currentConfig.motionSpeed {
        case "calm": spdName = "舒缓"
        case "fast": spdName = "快节奏"
        default: spdName = "灵动活力"
        }
        let spdParent = makeItem(title: "动作活力节奏（\(spdName)）", symbol: "gauge.with.needle")
        let spdMenu = NSMenu()
        spdMenu.autoenablesItems = false
        let spdOptions: [(String, String)] = [
            ("calm", "🌿 舒缓柔和（0.85×）"),
            ("lively", "✨ 灵动活力（默认，按动作智能提速）"),
            ("fast", "⚡ 元气快节奏（1.18× 叠加）")
        ]
        for (val, title) in spdOptions {
            spdMenu.addItem(makeItem(
                title: title,
                action: #selector(handleSelectMotionSpeed(_:)),
                state: currentConfig.motionSpeed == val ? .on : .off,
                representedObject: val
            ))
        }
        spdParent.submenu = spdMenu
        sub.addItem(spdParent)

        sub.addItem(makeItem(
            title: "防社死隐身",
            symbol: "shield",
            action: #selector(handleToggleAntiScreenshare),
            state: currentConfig.antiScreenshare ? .on : .off,
            toolTip: "共享屏幕或录屏时自动隐藏桌宠"
        ))

        parent.submenu = sub
        return parent
    }

    private func buildInteractionSubmenu() -> NSMenuItem {
        let activePack = packs.first(where: { $0.id == currentConfig.packId })
        let catalog = activePack?.motionCatalog ?? []
        let totalCount = catalog.count
        let motionCfg = currentConfig.idleMotion(for: currentConfig.packId)
        let activeMode = motionCfg.normalizedMode
        let selectedClips = motionCfg.clips ?? []
        let selectedSet = Set(selectedClips)

        // Build concise live summary on the submenu title
        let summaryText: String
        if activeMode == "pinned", let pinId = motionCfg.pin {
            let pinName = catalog.first(where: { $0.id == pinId })?.name ?? pinId
            let shortName = pinName.count > 8 ? String(pinName.prefix(8)) + "…" : pinName
            summaryText = "常驻：\(shortName)"
        } else if activeMode == "carousel" {
            summaryText = totalCount > 0 ? "轮播 \(selectedClips.count)/\(totalCount)" : "轮播 \(selectedClips.count)个"
        } else {
            summaryText = totalCount > 0 ? "默认 · \(totalCount)动作" : "默认"
        }

        let parent = makeItem(title: "动作与互动（\(summaryText)）", symbol: "sparkles")
        let sub = NSMenu()
        sub.autoenablesItems = false

        if !catalog.isEmpty {
            addSectionHeader("待机动作模式（本素材共 \(totalCount) 个动作）", to: sub)

            // 1. Default smart mode
            sub.addItem(makeItem(
                title: "智能默认（轮播全部 \(totalCount) 个动作）",
                symbol: "wand.and.stars",
                action: #selector(handleSetIdleMotionDefault),
                state: activeMode == "default" ? .on : .off,
                toolTip: "待机时自动轮播该角色全部动作"
            ))

            // 2. Pin single motion submenu
            let pinLabel: String
            if activeMode == "pinned", let pinId = motionCfg.pin,
               let match = catalog.first(where: { $0.id == pinId }) {
                pinLabel = "常驻单个动作（\(match.name)）"
            } else {
                pinLabel = "常驻单个动作（任选 1 / \(totalCount)）"
            }
            let pinParent = makeItem(
                title: pinLabel,
                symbol: "pin",
                state: activeMode == "pinned" ? .on : .off
            )
            let pinMenu = NSMenu()
            pinMenu.autoenablesItems = false
            for m in catalog {
                let prefix = (m.emoji?.isEmpty == false) ? "\(m.emoji!) " : ""
                let isCurrentPin = (activeMode == "pinned" && motionCfg.pin == m.id)
                pinMenu.addItem(makeItem(
                    title: "\(prefix)\(m.name)",
                    action: #selector(handlePinIdleMotion(_:)),
                    state: isCurrentPin ? .on : .off,
                    representedObject: m.id
                ))
            }
            pinParent.submenu = pinMenu
            sub.addItem(pinParent)

            // 3. Multi-select carousel submenu
            let carouselLabel: String
            if activeMode == "carousel" {
                carouselLabel = "自选多个轮播（已选 \(selectedClips.count) / \(totalCount) 个）"
            } else if !selectedClips.isEmpty {
                carouselLabel = "自选多个轮播（已保存 \(selectedClips.count) / \(totalCount) 个）"
            } else {
                carouselLabel = "自选多个轮播（勾选任意多个）"
            }
            let carouselParent = makeItem(
                title: carouselLabel,
                symbol: "repeat",
                state: activeMode == "carousel" ? .on : .off
            )
            let carouselMenu = NSMenu()
            carouselMenu.autoenablesItems = false

            if activeMode != "carousel" && !selectedClips.isEmpty {
                carouselMenu.addItem(makeItem(
                    title: "立即按已保存的 \(selectedClips.count) 个动作轮播",
                    symbol: "play.circle",
                    action: #selector(handleActivateSavedCarousel)
                ))
            }
            carouselMenu.addItem(makeItem(
                title: "全选全部动作（\(totalCount) 个）",
                symbol: "checkmark.circle",
                action: #selector(handleSelectAllCarousel)
            ))
            let dailyPool = effectiveSignaturePool(for: activePack)
            if !dailyPool.isEmpty {
                carouselMenu.addItem(makeItem(
                    title: "仅选招牌日常动作（推荐 \(dailyPool.count) 个）",
                    symbol: "star",
                    action: #selector(handleSelectDailyPoolCarousel)
                ))
            }
            let clearItem = makeItem(
                title: "清空勾选（恢复智能默认）",
                symbol: "arrow.uturn.backward",
                action: #selector(handleSetIdleMotionDefault)
            )
            clearItem.isEnabled = (activeMode == "carousel" || !selectedClips.isEmpty)
            carouselMenu.addItem(clearItem)

            carouselMenu.addItem(makeItem(
                title: "在设置中心批量勾选…",
                symbol: "checklist",
                action: #selector(handleOpenMotionPickerInSettings),
                toolTip: "打开面板一口气连续勾选多个轮播动作"
            ))

            carouselMenu.addItem(.separator())
            for m in catalog {
                let prefix = (m.emoji?.isEmpty == false) ? "\(m.emoji!) " : ""
                let isChecked = (activeMode == "carousel" && selectedSet.contains(m.id))
                    || (activeMode != "carousel" && selectedSet.contains(m.id))
                carouselMenu.addItem(makeItem(
                    title: "\(prefix)\(m.name)",
                    action: #selector(handleToggleCarouselMotion(_:)),
                    state: isChecked ? .on : .off,
                    representedObject: m.id
                ))
            }
            carouselParent.submenu = carouselMenu
            sub.addItem(carouselParent)

            sub.addItem(.separator())
        }

        addSectionHeader("临时演示与小剧场（可选）", to: sub)

        let showcaseTitle: String
        if isShowcaseActive {
            showcaseTitle = "停止演示全部动作动画"
        } else if totalCount > 0 {
            showcaseTitle = "演示全部动作动画（\(totalCount) 个全览）"
        } else {
            showcaseTitle = "演示全部动作动画"
        }
        sub.addItem(makeItem(
            title: showcaseTitle,
            symbol: isShowcaseActive ? "stop.circle" : "theatermasks",
            action: #selector(handleToggleShowcase),
            state: isShowcaseActive ? .on : .off,
            toolTip: "可选：按顺序快速预览当前素材的全部动作并附带台词"
        ))

        sub.addItem(makeItem(
            title: "换一个日常小剧场",
            symbol: "film",
            action: #selector(handleNextDailyScene),
            toolTip: "切换干饭、逛街、看书等桌面小剧场"
        ))

        sub.addItem(.separator())

        sub.addItem(makeItem(
            title: "桌面自由巡逻",
            symbol: "pawprint",
            action: #selector(handleTogglePatrol),
            state: currentConfig.patrolEnabled ? .on : .off,
            toolTip: "允许桌宠在桌面自由走动、重力下落与贴边偷看"
        ))

        parent.submenu = sub
        return parent
    }

    private func buildPersonaVoiceSubmenu() -> NSMenuItem {
        let parent = makeItem(title: "性格与语音", symbol: "waveform")
        let sub = NSMenu()
        sub.autoenablesItems = false

        // Persona nested submenu
        let curPersonaName = personas.first(where: { $0.id == currentConfig.personaId })?.name ?? currentConfig.personaId
        let personaParent = makeItem(title: "性格脾气（\(curPersonaName)）", symbol: "heart")
        let personaMenu = NSMenu()
        personaMenu.autoenablesItems = false
        for p in personas {
            personaMenu.addItem(makeItem(
                title: p.name,
                action: #selector(handleSelectPersona(_:)),
                state: p.id == currentConfig.personaId ? .on : .off,
                representedObject: p.id
            ))
        }
        personaParent.submenu = personaMenu
        sub.addItem(personaParent)

        // Voice nested submenu
        let curVoiceName = voices.first(where: { $0.id == currentConfig.voiceId })?.name ?? currentConfig.voiceId
        let voiceParent = makeItem(title: "萌系声线（\(curVoiceName)）", symbol: "music.note")
        let voiceMenu = NSMenu()
        voiceMenu.autoenablesItems = false
        for v in voices {
            voiceMenu.addItem(makeItem(
                title: v.name,
                action: #selector(handleSelectVoice(_:)),
                state: v.id == currentConfig.voiceId ? .on : .off,
                representedObject: v.id
            ))
        }
        voiceParent.submenu = voiceMenu
        sub.addItem(voiceParent)

        sub.addItem(.separator())

        // TTS toggle
        sub.addItem(makeItem(
            title: "语音朗读",
            symbol: currentConfig.ttsEnabled ? "speaker.wave.2" : "speaker.slash",
            action: #selector(handleToggleTTS),
            state: currentConfig.ttsEnabled ? .on : .off
        ))

        // Local STT backend switcher
        let curSTT = STTBackendMode(rawValue: currentConfig.sttBackend) ?? .qwen3ASR
        let sttParent = makeItem(title: "语音识别（\(curSTT.shortLabel)）", symbol: "mic.badge.plus")
        let sttMenu = NSMenu()
        sttMenu.autoenablesItems = false
        for mode in STTBackendMode.allCases {
            sttMenu.addItem(makeItem(
                title: mode.menuTitle,
                action: #selector(handleSelectSTTBackend(_:)),
                state: mode == curSTT ? .on : .off,
                representedObject: mode.rawValue
            ))
        }
        sttParent.submenu = sttMenu
        sub.addItem(sttParent)

        // Task completion report mode
        let curReportMode = TaskReportMode(rawValue: currentConfig.taskReportMode) ?? .dispatched
        let reportParent = makeItem(title: "任务完成汇报（\(curReportMode.shortLabel)）", symbol: "bell")
        let reportMenu = NSMenu()
        reportMenu.autoenablesItems = false
        let cleanReportTitles: [(TaskReportMode, String)] = [
            (.dispatched, "仅语音派发任务（推荐）"),
            (.all, "全部任务语音汇报"),
            (.bubbleOnly, "仅文字气泡（静音）"),
            (.off, "关闭任务汇报")
        ]
        for (mode, title) in cleanReportTitles {
            reportMenu.addItem(makeItem(
                title: title,
                action: #selector(handleSelectTaskReportMode(_:)),
                state: mode == curReportMode ? .on : .off,
                representedObject: mode.rawValue
            ))
        }
        reportParent.submenu = reportMenu
        sub.addItem(reportParent)

        parent.submenu = sub
        return parent
    }

    // MARK: - Actions

    @objc private func handleVoiceAuto() {
        onStartVoice?(.auto)
    }

    @objc private func handleStopSpeech() {
        onStopSpeech?()
    }

    @objc private func handleTogglePauseSpeech() {
        onTogglePauseSpeech?()
    }

    @objc private func handleSkipSpeech() {
        onSkipSpeech?()
    }

    @objc private func handleToggleTTS() {
        onToggleTTS?()
    }

    @objc private func handleSelectTaskReportMode(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String {
            onSelectTaskReportMode?(mode)
        }
    }

    @objc private func handleSelectSTTBackend(_ sender: NSMenuItem) {
        if let backend = sender.representedObject as? String {
            onSelectSTTBackend?(backend)
        }
    }

    @objc private func handleSelectVoiceVerbosity(_ sender: NSMenuItem) {
        if let verbosity = sender.representedObject as? String {
            onSelectVoiceVerbosity?(verbosity)
        }
    }

    @objc private func handleToggleTranscriptDrawer() {
        onToggleTranscriptDrawer?()
    }

    @objc private func handleToggleChatMode() {
        onToggleChatMode?()
    }

    @objc private func handleResetSpeakerLock() {
        onResetSpeakerLock?()
    }

    @objc private func handleVoiceDispatch() {
        onStartVoice?(.dispatch)
    }

    @objc private func handleShowQuota() {
        onShowQuota?()
    }

    @objc private func handleShowSystemMonitor() {
        onShowSystemMonitor?()
    }

    @objc private func handleToggleShowcase() {
        onToggleShowcase?()
    }

    @objc private func handleSetIdleMotionDefault() {
        let packId = currentConfig.packId
        onUpdatePackIdleMotion?(packId, PackIdleMotionConfig(mode: "default", pin: nil, clips: nil))
    }

    @objc private func handlePinIdleMotion(_ sender: NSMenuItem) {
        guard let clipId = sender.representedObject as? String, !clipId.isEmpty else { return }
        let packId = currentConfig.packId
        let existing = currentConfig.idleMotion(for: packId)
        let next = PackIdleMotionConfig(mode: "pinned", pin: clipId, clips: existing.clips)
        onUpdatePackIdleMotion?(packId, next)
    }

    @objc private func handleToggleCarouselMotion(_ sender: NSMenuItem) {
        guard let clipId = sender.representedObject as? String, !clipId.isEmpty else { return }
        let packId = currentConfig.packId
        let existing = currentConfig.idleMotion(for: packId)
        var list = existing.clips ?? []
        if let idx = list.firstIndex(of: clipId) {
            list.remove(at: idx)
        } else {
            list.append(clipId)
        }
        if list.isEmpty {
            onUpdatePackIdleMotion?(packId, PackIdleMotionConfig(mode: "default", pin: existing.pin, clips: nil))
        } else {
            onUpdatePackIdleMotion?(packId, PackIdleMotionConfig(mode: "carousel", pin: existing.pin, clips: list))
        }
    }

    @objc private func handleActivateSavedCarousel() {
        let packId = currentConfig.packId
        let existing = currentConfig.idleMotion(for: packId)
        guard let clips = existing.clips, !clips.isEmpty else { return }
        onUpdatePackIdleMotion?(packId, PackIdleMotionConfig(mode: "carousel", pin: existing.pin, clips: clips))
    }

    @objc private func handleSelectAllCarousel() {
        let packId = currentConfig.packId
        let activePack = packs.first(where: { $0.id == packId })
        let allIds = (activePack?.motionCatalog ?? []).map { $0.id }
        guard !allIds.isEmpty else { return }
        let existing = currentConfig.idleMotion(for: packId)
        onUpdatePackIdleMotion?(packId, PackIdleMotionConfig(mode: "carousel", pin: existing.pin, clips: allIds))
    }

    private func effectiveSignaturePool(for pack: PackInfo?) -> [String] {
        guard let pack = pack else { return [] }
        let catalog = pack.motionCatalog ?? []
        let catalogIds = Set(catalog.map { $0.id })
        if let custom = currentConfig.signatureClipsOverride(for: pack.id) {
            let valid = custom.filter { catalogIds.contains($0) }
            if !valid.isEmpty { return valid }
        }
        let daily = (pack.dailyIdlePool ?? []).filter { catalogIds.contains($0) }
        if !daily.isEmpty { return daily }
        return catalog.map { $0.id }
    }

    @objc private func handleSelectDailyPoolCarousel() {
        let packId = currentConfig.packId
        let activePack = packs.first(where: { $0.id == packId })
        let pool = effectiveSignaturePool(for: activePack)
        guard !pool.isEmpty else { return }
        let existing = currentConfig.idleMotion(for: packId)
        onUpdatePackIdleMotion?(packId, PackIdleMotionConfig(mode: "carousel", pin: existing.pin, clips: pool))
    }

    @objc private func handleOpenMotionPickerInSettings() {
        onOpenMotionPickerInSettings?()
    }

    @objc private func handleSelectRuntimeMode(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String {
            onSelectRuntimeMode?(mode)
        }
    }

    @objc private func handleSelectScale(_ sender: NSMenuItem) {
        if let val = sender.representedObject as? Double {
            onSelectScale?(val)
        }
    }

    @objc private func handleSelectMood(_ sender: NSMenuItem) {
        if let moodId = sender.representedObject as? String {
            onSelectMood?(moodId)
        }
    }

    @objc private func handleSelectBubblePosition(_ sender: NSMenuItem) {
        if let pos = sender.representedObject as? String {
            onSelectBubblePosition?(pos)
        }
    }

    @objc private func handleSelectFxLevel(_ sender: NSMenuItem) {
        if let level = sender.representedObject as? String {
            onSelectFxLevel?(level)
        }
    }

    @objc private func handleSelectMotionSpeed(_ sender: NSMenuItem) {
        if let speed = sender.representedObject as? String {
            onSelectMotionSpeed?(speed)
        }
    }

    @objc private func handleSelectPack(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            onSelectPack?(id)
        }
    }

    @objc private func handleToggleSceneBackground() {
        onToggleSceneBackground?()
    }

    @objc private func handleTogglePatrol() {
        onTogglePatrol?()
    }

    @objc private func handleNextDailyScene() {
        onNextDailyScene?()
    }

    @objc private func handleSelectPersona(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            onSelectPersona?(id)
        }
    }

    @objc private func handleSelectVoice(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            onSelectVoice?(id)
        }
    }

    @objc private func handleToggleAntiScreenshare() {
        onToggleAntiScreenshare?()
    }

    @objc private func handleOpenSettings() {
        onOpenSettings?()
    }

    @objc private func handleTogglePetVisible() {
        onTogglePetVisible?()
    }

    @objc private func handleUndockFromEdge() {
        onUndockFromEdge?()
    }

    @objc private func handleToggleShowInDock() {
        onToggleShowInDock?()
    }

    @objc private func handleToggleLaunchAtLogin() {
        onToggleLaunchAtLogin?()
    }

    @objc private func handleRelaunchApp() {
        onRelaunchApp?()
    }

    @objc private func handleQuit() {
        onQuit?()
    }
}
