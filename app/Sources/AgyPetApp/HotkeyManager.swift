import Foundation
import Carbon

enum VoiceHotkeyMode: String, Sendable {
    case auto = "auto"
    case dispatch = "dispatch"
}

/// Global voice hotkey manager using Carbon RegisterEventHotKey.
/// - ⌥Space      -> mode = "auto" (push-to-talk: companion brain decides chat / status / dispatch)
/// - ⌥⇧Space     -> mode = "dispatch" (push-to-talk: force dispatch task to Antigravity sidebar)
/// - ⌥⌃Space     -> toggle continuous hands-free chat mode
/// Works without requiring macOS Accessibility permissions and supports both press & release.
@MainActor
final class HotkeyManager {
    nonisolated(unsafe) private var hotKeyRefs: [EventHotKeyRef] = []
    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    private var activeMode: VoiceHotkeyMode?
    private var activeModePressedAt: TimeInterval = 0
    private(set) var registrationStatuses: [HotkeyRegistrationStatus] = []

    var onPress: ((VoiceHotkeyMode) -> Void)?
    var onRelease: ((VoiceHotkeyMode) -> Void)?
    var onToggleChatMode: (() -> Void)?

    private static let signature: OSType = 0x41475950 // 'AGYP'
    private static let idAuto: UInt32 = 1
    private static let idDispatch: UInt32 = 2
    private static let idChatModeToggle: UInt32 = 3

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    func resetActiveMode() {
        activeMode = nil
        activeModePressedAt = 0
    }

    func register() {
        unregister()
        registrationStatuses = []

        var eventTypes = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData = userData, let event = event else { return OSStatus(eventNotHandledErr) }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    manager.handleCarbonEvent(event)
                }
            },
            eventTypes.count,
            &eventTypes,
            selfPtr,
            &eventHandlerRef
        )

        guard status == noErr else {
            let errMsg = "系统事件监听器安装失败（错误码 \(status)）"
            registrationStatuses = [
                HotkeyRegistrationStatus(id: "chat_mode", shortcut: "⌥ ⌃ Space", label: "开启/关闭连续聊天模式（免唤醒）", registered: false, statusCode: status, message: errMsg),
                HotkeyRegistrationStatus(id: "voice_auto", shortcut: "⌥ Space", label: "按住语音对话（自动判断）", registered: false, statusCode: status, message: errMsg),
                HotkeyRegistrationStatus(id: "voice_dispatch", shortcut: "⌥ ⇧ Space", label: "按住直发侧边栏任务", registered: false, statusCode: status, message: errMsg)
            ]
            return
        }

        // 3) Option + Control + Space -> toggle hands-free continuous chat mode
        registerSingle(
            keyCode: UInt32(kVK_Space),
            modifiers: UInt32(optionKey | controlKey),
            id: Self.idChatModeToggle,
            metaId: "chat_mode",
            shortcut: "⌥ ⌃ Space",
            label: "开启/关闭连续聊天模式（免唤醒）"
        )
        // 1) Option + Space -> auto
        registerSingle(
            keyCode: UInt32(kVK_Space),
            modifiers: UInt32(optionKey),
            id: Self.idAuto,
            metaId: "voice_auto",
            shortcut: "⌥ Space",
            label: "按住语音对话（自动判断）"
        )
        // 2) Option + Shift + Space -> dispatch
        registerSingle(
            keyCode: UInt32(kVK_Space),
            modifiers: UInt32(optionKey | shiftKey),
            id: Self.idDispatch,
            metaId: "voice_dispatch",
            shortcut: "⌥ ⇧ Space",
            label: "按住直发侧边栏任务"
        )
    }

    private func registerSingle(
        keyCode: UInt32,
        modifiers: UInt32,
        id: UInt32,
        metaId: String,
        shortcut: String,
        label: String
    ) {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref = ref {
            hotKeyRefs.append(ref)
            registrationStatuses.append(HotkeyRegistrationStatus(
                id: metaId,
                shortcut: shortcut,
                label: label,
                registered: true,
                statusCode: 0,
                message: "已生效"
            ))
        } else {
            let reason = (status == OSStatus(eventHotKeyExistsErr))
                ? "快捷键冲突（已被输入法/Spotlight 或其他应用占用）"
                : "注册失败（错误码 \(status)，可能与系统或第三方快捷键冲突）"
            registrationStatuses.append(HotkeyRegistrationStatus(
                id: metaId,
                shortcut: shortcut,
                label: label,
                registered: false,
                statusCode: status,
                message: reason
            ))
        }
    }

    func unregister() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        activeMode = nil
        activeModePressedAt = 0
    }

    private func handleCarbonEvent(_ event: EventRef) -> OSStatus {
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        guard status == noErr, hotKeyID.signature == Self.signature else {
            return OSStatus(eventNotHandledErr)
        }

        let kind = GetEventKind(event)
        if hotKeyID.id == Self.idChatModeToggle {
            if kind == UInt32(kEventHotKeyPressed) {
                onToggleChatMode?()
            }
            return noErr
        }

        let mode: VoiceHotkeyMode
        switch hotKeyID.id {
        case Self.idAuto:
            mode = .auto
        case Self.idDispatch:
            mode = .dispatch
        default:
            return OSStatus(eventNotHandledErr)
        }

        if kind == UInt32(kEventHotKeyPressed) {
            let now = ProcessInfo.processInfo.systemUptime
            if activeMode == nil || (now - activeModePressedAt) > 60.0 {
                activeMode = mode
                activeModePressedAt = now
                onPress?(mode)
            }
            return noErr
        } else if kind == UInt32(kEventHotKeyReleased) {
            if let current = activeMode {
                activeMode = nil
                activeModePressedAt = 0
                onRelease?(current)
            }
            return noErr
        }

        return OSStatus(eventNotHandledErr)
    }
}
