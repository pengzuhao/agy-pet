import Foundation
import AppKit

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()

    var currentConfig: AppConfig = .default
    var currentState: PetState = .idle
    var daemonConnected: Bool = false
    var isPetHidden: Bool = false
    var isShowcaseActive: Bool = false
    var isChatModeActive: Bool = false
    var isSpeechActive: Bool = false
    var isSpeechPaused: Bool = false
    var personas: [PersonaPreset] = PersonaPreset.defaults
    var voices: [VoicePreset] = VoicePreset.defaults
    var packs: [PackInfo] = PackInfo.defaults

    var onStartVoice: ((VoiceHotkeyMode) -> Void)?
    var onToggleChatMode: (() -> Void)?
    var onStopSpeech: (() -> Void)?
    var onTogglePauseSpeech: (() -> Void)?
    var onSkipSpeech: (() -> Void)?
    var onToggleTTS: (() -> Void)?
    var onSelectTaskReportMode: ((String) -> Void)?
    var onShowQuota: (() -> Void)?
    var onShowSystemMonitor: (() -> Void)?
    var onToggleShowcase: (() -> Void)?
    var onSelectScale: ((Double) -> Void)?
    var onSelectPack: ((String) -> Void)?
    var onSelectPersona: ((String) -> Void)?
    var onSelectVoice: ((String) -> Void)?
    var onToggleSceneBackground: (() -> Void)?
    var onTogglePatrol: (() -> Void)?
    var onNextDailyScene: (() -> Void)?
    var onToggleAntiScreenshare: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onTogglePetVisible: (() -> Void)?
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
        case .approval:
            symbolName = "exclamationmark.shield.fill"
        case .speaking:
            symbolName = "waveform"
        case .jealous:
            symbolName = "bolt.heart.fill"
        case .sleeping:
            symbolName = "moon.zzz.fill"
        default:
            symbolName = "sparkles"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "AGY-Pet") {
            img.isTemplate = true
            button.image = img
            button.title = ""
        } else {
            button.title = "✦"
        }
    }

    func buildContextMenu() -> NSMenu {
        let context = NSMenu()
        populate(menu: context)
        return context
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        populate(menu: menu)
    }

    private func populate(menu: NSMenu) {
        menu.removeAllItems()

        let statusDot = daemonConnected ? "●" : "○"
        let activePack = packs.first(where: { $0.id == currentConfig.packId })
        let packLabel = activePack?.name ?? "桌面伴侣"
        let personaName = personas.first(where: { $0.id == currentConfig.personaId })?.name ?? currentConfig.personaId
        let header = NSMenuItem(
            title: "\(statusDot) \(packLabel) · \(currentState.displayLabel)（\(personaName)）",
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        // Active speech playback controls
        if isSpeechActive {
            let stopItem = NSMenuItem(title: "⏹️ 立即停止播报（闭嘴）", action: #selector(handleStopSpeech), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)

            let pauseTitle = isSpeechPaused ? "▶️ 继续朗读" : "⏸️ 暂停朗读"
            let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(handleTogglePauseSpeech), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)

            let skipItem = NSMenuItem(title: "⏭️ 跳过当前句", action: #selector(handleSkipSpeech), keyEquivalent: "")
            skipItem.target = self
            menu.addItem(skipItem)

            menu.addItem(.separator())
        }

        // Voice actions
        let chatModeTitle = isChatModeActive
            ? "⏹️ 退出连续聊天模式（⌥⌃Space）"
            : "💬 开启连续聊天模式（免唤醒 · ⌥⌃Space）"
        let chatModeItem = NSMenuItem(title: chatModeTitle, action: #selector(handleToggleChatMode), keyEquivalent: "")
        chatModeItem.target = self
        chatModeItem.state = isChatModeActive ? .on : .off
        menu.addItem(chatModeItem)

        let talkItem = NSMenuItem(title: "🎙️ 按住语音对话（⌥Space）", action: #selector(handleVoiceAuto), keyEquivalent: "")
        talkItem.target = self
        menu.addItem(talkItem)

        let dispatchItem = NSMenuItem(title: "🚀 语音直发侧边栏任务（⌥⇧Space）", action: #selector(handleVoiceDispatch), keyEquivalent: "")
        dispatchItem.target = self
        menu.addItem(dispatchItem)

        let quotaItem = NSMenuItem(title: "📊 查看实时额度", action: #selector(handleShowQuota), keyEquivalent: "")
        quotaItem.target = self
        menu.addItem(quotaItem)

        let sysItem = NSMenuItem(title: "💻 查看电脑实时状态", action: #selector(handleShowSystemMonitor), keyEquivalent: "")
        sysItem.target = self
        menu.addItem(sysItem)

        let showcaseTitle = isShowcaseActive ? "⏹️ 停止表情动作演示" : "🎭 演示全部表情与动作"
        let showcaseItem = NSMenuItem(title: showcaseTitle, action: #selector(handleToggleShowcase), keyEquivalent: "")
        showcaseItem.target = self
        menu.addItem(showcaseItem)

        menu.addItem(.separator())

        // Scale submenu
        let pct = Int((currentConfig.scale * 100).rounded())
        let sizeParent = NSMenuItem(title: "📐 人物大小（当前 \(pct)%）", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for preset in ScalePreset.all {
            let item = NSMenuItem(title: preset.label, action: #selector(handleSelectScale(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = preset.value
            if abs(currentConfig.scale - preset.value) < 0.04 {
                item.state = .on
            }
            sizeMenu.addItem(item)
        }
        sizeMenu.addItem(.separator())
        let hintItem = NSMenuItem(title: "提示：悬停宠物按 ⌘+滚轮 无级缩放", action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        sizeMenu.addItem(hintItem)
        sizeParent.submenu = sizeMenu
        menu.addItem(sizeParent)

        // Pack / Character submenu (6 studio-grade multi-frame Shimeji characters)
        let sortedPacks = packs.sorted { a, b in
            let rank: (PackInfo) -> Int = { p in
                switch p.id {
                case "dafeiyu": return 0
                case "doujie-heisi": return 1
                case "claude-ojou": return 2
                case "gpt-dragon": return 3
                case "doubao-hanpi": return 4
                case "gemini-chan": return 5
                default: return 6
                }
            }
            let ra = rank(a), rb = rank(b)
            return ra != rb ? ra < rb : a.id < b.id
        }
        let packParent = NSMenuItem(title: "🎨 切换桌宠角色（大肥鱼 / 黑丝豆姐 / Claude / G姐…）", action: nil, keyEquivalent: "")
        let packMenu = NSMenu()
        for pk in sortedPacks {
            let icon = pk.emoji ?? "✨"
            let item = NSMenuItem(title: "[\(pk.engineBadge)] \(icon) \(pk.name)", action: #selector(handleSelectPack(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pk.id
            if pk.id == currentConfig.packId {
                item.state = .on
            }
            packMenu.addItem(item)
        }
        packParent.submenu = packMenu
        menu.addItem(packParent)

        // Daily scene quick actions
        let nextSceneItem = NSMenuItem(title: "🎬 换一个日常小剧场（干饭/逛街/看书…）", action: #selector(handleNextDailyScene), keyEquivalent: "")
        nextSceneItem.target = self
        menu.addItem(nextSceneItem)

        let patrolItem = NSMenuItem(title: "🐾 桌面自由巡逻（走动 / 重力 / 贴边偷看）", action: #selector(handleTogglePatrol), keyEquivalent: "")
        patrolItem.target = self
        patrolItem.state = currentConfig.patrolEnabled ? .on : .off
        menu.addItem(patrolItem)

        let sceneBgItem = NSMenuItem(title: "✨ 桌面微光投影（极轻）", action: #selector(handleToggleSceneBackground), keyEquivalent: "")
        sceneBgItem.target = self
        sceneBgItem.state = currentConfig.sceneBackground ? .on : .off
        menu.addItem(sceneBgItem)

        menu.addItem(.separator())

        // Persona submenu
        let personaParent = NSMenuItem(title: "💖 切换性格脾气", action: nil, keyEquivalent: "")
        let personaMenu = NSMenu()
        for p in personas {
            let item = NSMenuItem(title: "\(p.emoji) \(p.name)", action: #selector(handleSelectPersona(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p.id
            if p.id == currentConfig.personaId {
                item.state = .on
            }
            personaMenu.addItem(item)
        }
        personaParent.submenu = personaMenu
        menu.addItem(personaParent)

        // Voice submenu
        let voiceParent = NSMenuItem(title: "🎵 切换萌系声线", action: nil, keyEquivalent: "")
        let voiceMenu = NSMenu()
        for v in voices {
            let item = NSMenuItem(title: "\(v.emoji) \(v.name)", action: #selector(handleSelectVoice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = v.id
            if v.id == currentConfig.voiceId {
                item.state = .on
            }
            voiceMenu.addItem(item)
        }
        voiceParent.submenu = voiceMenu
        menu.addItem(voiceParent)

        // TTS mute & task completion reporting mode
        let ttsItem = NSMenuItem(
            title: currentConfig.ttsEnabled ? "🔊 语音朗读已开启" : "🔇 已静音（仅显示文字气泡）",
            action: #selector(handleToggleTTS),
            keyEquivalent: ""
        )
        ttsItem.target = self
        ttsItem.state = currentConfig.ttsEnabled ? .on : .off
        menu.addItem(ttsItem)

        let curReportMode = TaskReportMode(rawValue: currentConfig.taskReportMode) ?? .dispatched
        let reportParent = NSMenuItem(title: "📢 任务结束汇报（\(curReportMode.shortLabel)）", action: nil, keyEquivalent: "")
        let reportMenu = NSMenu()
        for mode in TaskReportMode.allCases {
            let item = NSMenuItem(title: mode.menuTitle, action: #selector(handleSelectTaskReportMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            if mode == curReportMode {
                item.state = .on
            }
            reportMenu.addItem(item)
        }
        reportParent.submenu = reportMenu
        menu.addItem(reportParent)

        menu.addItem(.separator())

        // Anti-screenshare toggle
        let antiItem = NSMenuItem(title: "🛡️ 防社死隐身（共享屏幕不可见）", action: #selector(handleToggleAntiScreenshare), keyEquivalent: "")
        antiItem.target = self
        antiItem.state = currentConfig.antiScreenshare ? .on : .off
        menu.addItem(antiItem)

        // Settings window
        let settingsItem = NSMenuItem(title: "⚙️ 设置中心...", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        // Hide/Show Pet
        let toggleVisItem = NSMenuItem(
            title: isPetHidden ? "👀 显示桌宠" : "🫥 暂时隐藏桌宠",
            action: #selector(handleTogglePetVisible),
            keyEquivalent: ""
        )
        toggleVisItem.target = self
        menu.addItem(toggleVisItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 AGY-Pet", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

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

    @objc private func handleToggleChatMode() {
        onToggleChatMode?()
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

    @objc private func handleSelectScale(_ sender: NSMenuItem) {
        if let val = sender.representedObject as? Double {
            onSelectScale?(val)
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

    @objc private func handleQuit() {
        onQuit?()
    }
}
