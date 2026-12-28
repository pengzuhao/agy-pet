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
    var isTranscriptDrawerVisible: Bool = false
    var voiceTranscriptTurnCount: Int = 0
    var isSpeechActive: Bool = false
    var isSpeechPaused: Bool = false
    var runningTaskCount: Int = 0
    var personas: [PersonaPreset] = PersonaPreset.defaults
    var voices: [VoicePreset] = VoicePreset.defaults
    var packs: [PackInfo] = PackInfo.defaults

    var onStartVoice: ((VoiceHotkeyMode) -> Void)?
    var onRealtimeVoiceEntry: (() -> Void)?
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
        self.daemonConnected = connected
        guard let button = statusItem.button else { return }

        let symbolName: String
        switch state {
        case .speaking:
            symbolName = "waveform"
        case .sleeping:
            symbolName = "moon.zzz.fill"
        default:
            symbolName = "sparkles"
        }

        let iconKey = "\(symbolName)|\(connected)"
        if iconKey == lastIconStateKey { return }
        lastIconStateKey = iconKey

        if let img = symbolImage(symbolName, tint: nil, pointSize: 14.0) {
            button.image = img
            button.title = ""
        } else {
            button.title = "✦"
        }
    }

    func buildContextMenu() -> NSMenu {
        let context = NSMenu()
        context.autoenablesItems = false
        context.delegate = self
        populate(menu: context)
        return context
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.autoenablesItems = false
        populate(menu: menu)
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

    // MARK: - Menu Population

    private func populate(menu: NSMenu) {
        menu.removeAllItems()

        // 1. Live Status Header
        let activePack = packs.first(where: { $0.id == currentConfig.packId })
        let packLabel = activePack?.selfName ?? activePack?.name ?? "AGY-Pet"
        let headerTitle: String
        if !daemonConnected {
            headerTitle = "\(packLabel) · 离线"
        } else if runningTaskCount > 0 {
            headerTitle = "\(packLabel) · ⚡\(runningTaskCount) 运行中"
        } else {
            headerTitle = "\(packLabel) · \(currentState.displayLabel)"
        }
        let headerTint: NSColor = daemonConnected ? .systemGreen : .tertiaryLabelColor
        let header = makeItem(title: headerTitle, symbol: "circle.fill", tint: headerTint)
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        // 2. Dynamic One-Way TTS Playback Controls (only shown while speaking)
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

        // 3. Simplex Voice Actions & Reserved Realtime Entry
        if currentConfig.isVoiceChatAvailable {
            menu.addItem(makeItem(
                title: "按住语音问答",
                symbol: "mic",
                action: #selector(handleVoiceAuto),
                keyEquivalent: " ",
                modifiers: [.option],
                toolTip: "按住 ⌥Space 语音问答，或按住 ⌥⇧Space 直发侧边栏任务"
            ))

            menu.addItem(makeItem(
                title: "语音直发任务",
                symbol: "paperplane",
                action: #selector(handleVoiceDispatch),
                keyEquivalent: " ",
                modifiers: [.option, .shift],
                toolTip: "按住 ⌥⇧Space 直接派发任务至侧边栏"
            ))

            let rtProvider = currentConfig.resolvedRealtimeProvider
            let rtTitle = rtProvider.isConfigured
                ? "实时语音（\(rtProvider.displayLabel)）"
                : "实时语音（待接入实时模型）"
            menu.addItem(makeItem(
                title: rtTitle,
                symbol: "waveform.and.mic",
                action: #selector(handleRealtimeVoiceEntry),
                keyEquivalent: " ",
                modifiers: [.control, .option],
                toolTip: "预留原生实时语音模型入口（Gemini Live / Realtime API）"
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
                toolTip: "查看本次会话语音问答记录与 L3 详情卡"
            ))

            menu.addItem(.separator())
        } else if voiceTranscriptTurnCount > 0 || isTranscriptDrawerVisible {
            menu.addItem(makeItem(
                title: "语音对话回顾抽屉（\(voiceTranscriptTurnCount)）",
                symbol: "clock.arrow.circlepath",
                action: #selector(handleToggleTranscriptDrawer),
                state: isTranscriptDrawerVisible ? .on : .off
            ))
            menu.addItem(.separator())
        }

        // 4. High-Frequency Core Actions
        menu.addItem(buildSwitchPackSubmenu(activeLabel: packLabel))

        menu.addItem(makeItem(
            title: "查看额度",
            symbol: "chart.bar",
            action: #selector(handleShowQuota)
        ))

        menu.addItem(.separator())

        // 5. Runtime Mode & Privacy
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
                toolTip: "退出贴边模式回到桌面"
            ))
        }

        menu.addItem(makeItem(
            title: "在程序坞显示图标",
            symbol: "dock.rectangle",
            action: #selector(handleToggleShowInDock),
            state: isShowInDockEnabled ? .on : .off
        ))

        menu.addItem(makeItem(
            title: "开机自动启动",
            symbol: "power",
            action: #selector(handleToggleLaunchAtLogin),
            state: isLaunchAtLoginEnabled ? .on : .off
        ))

        menu.addItem(.separator())

        // 7. Lifecycle
        menu.addItem(makeItem(
            title: "重启 AGY-Pet",
            symbol: "arrow.triangle.2.circlepath",
            action: #selector(handleRelaunchApp)
        ))

        menu.addItem(makeItem(
            title: "退出 AGY-Pet",
            action: #selector(handleQuit),
            keyEquivalent: "q",
            modifiers: [.command]
        ))
    }

    // MARK: - Submenu Builders

    private func buildVoiceVerbositySubmenu() -> NSMenuItem {
        let current = VoiceVerbosity.normalize(currentConfig.voiceVerbosity)
        let shortName: String
        switch current {
        case .auto: shortName = "智能自动"
        case .concise: shortName = "极简"
        case .balanced: shortName = "精讲"
        case .textOnly: shortName = "仅看文字"
        }
        let parent = makeItem(title: "语音输出量档位（\(shortName)）", symbol: "text.alignleft")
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

    private func buildSwitchPackSubmenu(activeLabel: String) -> NSMenuItem {
        let parent = makeItem(title: "切换角色（\(activeLabel)）", symbol: "person.crop.circle")
        let sub = NSMenu()
        sub.autoenablesItems = false

        let sortedPacks = packs.sorted { a, b in
            if a.id == "gemini-chan" && b.id != "gemini-chan" { return true }
            if b.id == "gemini-chan" && a.id != "gemini-chan" { return false }
            return a.id < b.id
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
            title: "管理角色包与动作…",
            symbol: "slider.horizontal.3",
            action: #selector(handleOpenMotionPickerInSettings)
        ))

        parent.submenu = sub
        return parent
    }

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

        let parent = makeItem(title: "运行模式（\(label)）", symbol: symbol, tint: tint)
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.addItem(makeItem(
            title: "🪫 极省模式 · 仅提醒",
            action: #selector(handleSelectRuntimeMode(_:)),
            state: mode == "eco" ? .on : .off,
            representedObject: "eco",
            toolTip: "关闭桌宠渲染与语音（0 GPU，~30MB）"
        ))
        sub.addItem(makeItem(
            title: "🪶 轻量伴侣 · 零语音模型",
            action: #selector(handleSelectRuntimeMode(_:)),
            state: mode == "minimal" ? .on : .off,
            representedObject: "minimal",
            toolTip: "保留桌宠动画与互动，关闭语音与 AI 伴侣进程"
        ))
        sub.addItem(makeItem(
            title: "🚀 全能语音 · 完整功能",
            action: #selector(handleSelectRuntimeMode(_:)),
            state: mode == "super" ? .on : .off,
            representedObject: "super",
            toolTip: "开启桌宠动画、任务完成语音播报与按键问答/派活"
        ))
        if mode == "custom" {
            sub.addItem(.separator())
            sub.addItem(makeItem(
                title: "🎛️ 当前为自定义服务组合（在设置中心微调）",
                action: #selector(handleOpenSettings),
                state: .on
            ))
        }
        parent.submenu = sub
        return parent
    }

    // MARK: - Actions

    @objc private func handleVoiceAuto() { onStartVoice?(.auto) }
    @objc private func handleVoiceDispatch() { onStartVoice?(.dispatch) }
    @objc private func handleRealtimeVoiceEntry() { onRealtimeVoiceEntry?() }
    @objc private func handleStopSpeech() { onStopSpeech?() }
    @objc private func handleTogglePauseSpeech() { onTogglePauseSpeech?() }
    @objc private func handleSkipSpeech() { onSkipSpeech?() }
    @objc private func handleToggleTTS() { onToggleTTS?() }
    @objc private func handleToggleTranscriptDrawer() { onToggleTranscriptDrawer?() }
    @objc private func handleShowQuota() { onShowQuota?() }
    @objc private func handleToggleShowcase() { onToggleShowcase?() }
    @objc private func handleOpenMotionPickerInSettings() { onOpenMotionPickerInSettings?() }
    @objc private func handleToggleAntiScreenshare() { onToggleAntiScreenshare?() }
    @objc private func handleOpenSettings() { onOpenSettings?() }
    @objc private func handleTogglePetVisible() { onTogglePetVisible?() }
    @objc private func handleUndockFromEdge() { onUndockFromEdge?() }
    @objc private func handleToggleShowInDock() { onToggleShowInDock?() }
    @objc private func handleToggleLaunchAtLogin() { onToggleLaunchAtLogin?() }
    @objc private func handleRelaunchApp() { onRelaunchApp?() }
    @objc private func handleQuit() { onQuit?() }

    @objc private func handleSelectVoiceVerbosity(_ sender: NSMenuItem) {
        if let verbosity = sender.representedObject as? String {
            onSelectVoiceVerbosity?(verbosity)
        }
    }

    @objc private func handleSelectRuntimeMode(_ sender: NSMenuItem) {
        if let mode = sender.representedObject as? String {
            onSelectRuntimeMode?(mode)
        }
    }

    @objc private func handleSelectPack(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String {
            onSelectPack?(id)
        }
    }
}
