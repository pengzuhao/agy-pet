import Foundation
import AppKit
import ApplicationServices
import Carbon

enum VoiceHotkeyMode: String, Sendable {
    case auto = "auto"
    case dispatch = "dispatch"
}

/// Global voice hotkey manager using Carbon RegisterEventHotKey + NSEvent monitors for Dictation:
/// - ⌥Space      -> mode = "auto" (push-to-talk: companion brain decides Q&A / status / dispatch)
/// - ⌥⇧Space     -> mode = "dispatch" (push-to-talk: force dispatch task to Antigravity sidebar)
/// - ⌥⌃Space     -> Realtime Voice entry (ONLY registered when a realtime voice provider is configured)
/// - Right-Option (hold) -> short-input Dictation (hold-to-talk, release to polish & inject at cursor)
/// - Right-Option (double-tap within 300ms) -> lock long-dictation mode (tap Right-Option again to finish)
/// - Esc (while recording) -> zero-residue cancel
/// - Tab (while dictating) -> cycle dictation target (打字上屏 / 问桌宠 / 派发任务)
@MainActor
final class HotkeyManager {
    nonisolated(unsafe) private var hotKeyRefs: [EventHotKeyRef] = []
    nonisolated(unsafe) private var eventHandlerRef: EventHandlerRef?
    nonisolated(unsafe) private var globalFlagsMonitor: Any?
    nonisolated(unsafe) private var localFlagsMonitor: Any?
    nonisolated(unsafe) private var globalKeyMonitor: Any?
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var workspaceActivateObserver: NSObjectProtocol?
    nonisolated(unsafe) private var appResignObserver: NSObjectProtocol?

    private var activeMode: VoiceHotkeyMode?
    private var activeModePressedAt: TimeInterval = 0
    private var isRegistered: Bool = false
    private(set) var realtimeVoiceConfigured: Bool = false
    private(set) var registrationStatuses: [HotkeyRegistrationStatus] = []

    // Dictation gesture state (Right-Option hold / 300ms double-tap lock / Esc cancel)
    var dictationHotkeyEnabled: Bool = true
    private var isRightOptionDown: Bool = false
    private var rightOptionDownAt: TimeInterval = 0
    private var rightOptionChordedWithOtherKey: Bool = false
    private var lastRightOptionTapUpAt: TimeInterval = 0
    private var dictationHoldTimer: Timer?
    private(set) var isDictationHoldActive: Bool = false
    private(set) var isDictationLocked: Bool = false
    private var ignoreNextRightOptionUp: Bool = false

    /// Optional query telling `HotkeyManager` whether any voice capture/dictation is currently recording
    /// so `Esc` can cleanly cancel active captures.
    var isRecordingActiveProvider: (() -> Bool)?
    /// Optional query telling `HotkeyManager` whether the Plan A capture overlay is active
    /// so transient capture hotkeys (`Esc`, `Space`, `R`, `1`-`9`, `Tab`) take precedence.
    var isCaptureOverlayActiveProvider: (() -> Bool)?

    // Voice callbacks
    var onPress: ((VoiceHotkeyMode) -> Void)?
    var onRelease: ((VoiceHotkeyMode) -> Void)?
    var onRealtimeVoiceEntry: (() -> Void)?

    // Dictation, Capture Overlay & Escape callbacks
    var onDictationStart: ((_ locked: Bool) -> Void)?
    var onDictationStop: (() -> Void)?
    var onDictationCancel: (() -> Void)?
    var onDictationCycleTarget: (() -> Void)?
    var onCaptureKeyDown: ((NSEvent) -> Bool)?
    var onEscapeCancel: (() -> Void)?

    private static let signature: OSType = 0x41475950 // 'AGYP'
    private static let idAuto: UInt32 = 1
    private static let idDispatch: UInt32 = 2
    private static let idRealtimeVoiceEntry: UInt32 = 3

    private static let dictationHoldDisambiguationSec: TimeInterval = 0.16
    private static let dictationDoubleTapWindowSec: TimeInterval = 0.30
    private static let dictationQuickTapMaxSec: TimeInterval = 0.28

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m) }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m) }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m) }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        if let obs = workspaceActivateObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        if let obs = appResignObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func resetActiveMode() {
        activeMode = nil
        activeModePressedAt = 0
    }

    func resetDictationGestureState() {
        dictationHoldTimer?.invalidate()
        dictationHoldTimer = nil
        isDictationHoldActive = false
        isDictationLocked = false
        isRightOptionDown = false
        rightOptionChordedWithOtherKey = false
        ignoreNextRightOptionUp = false
    }

    func setRealtimeVoiceConfigured(_ configured: Bool) {
        guard realtimeVoiceConfigured != configured else { return }
        realtimeVoiceConfigured = configured
        if isRegistered {
            register()
        }
    }

    func register(realtimeVoiceConfigured: Bool? = nil) {
        if let realtimeVoiceConfigured = realtimeVoiceConfigured {
            self.realtimeVoiceConfigured = realtimeVoiceConfigured
        }
        unregister()
        isRegistered = true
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

        if status != noErr {
            let errMsg = "系统事件监听器安装失败（错误码 \(status)）"
            registrationStatuses = [
                HotkeyRegistrationStatus(id: "voice_auto", shortcut: "⌥ Space", label: "按住语音问答（自动判断）", registered: false, statusCode: status, message: errMsg),
                HotkeyRegistrationStatus(id: "voice_dispatch", shortcut: "⌥ ⇧ Space", label: "按住直发侧边栏任务", registered: false, statusCode: status, message: errMsg)
            ]
            if self.realtimeVoiceConfigured {
                registrationStatuses.append(HotkeyRegistrationStatus(
                    id: "realtime_voice",
                    shortcut: "⌥ ⌃ Space",
                    label: "实时语音",
                    registered: false,
                    statusCode: status,
                    message: errMsg
                ))
            }
        } else {
            // 1) Option + Space -> auto
            registerSingle(
                keyCode: UInt32(kVK_Space),
                modifiers: UInt32(optionKey),
                id: Self.idAuto,
                metaId: "voice_auto",
                shortcut: "⌥ Space",
                label: "按住语音问答（自动判断）"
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
            // 3) Option + Control + Space -> realtime voice entry (only registered when configured)
            if self.realtimeVoiceConfigured {
                registerSingle(
                    keyCode: UInt32(kVK_Space),
                    modifiers: UInt32(optionKey | controlKey),
                    id: Self.idRealtimeVoiceEntry,
                    metaId: "realtime_voice",
                    shortcut: "⌥ ⌃ Space",
                    label: "实时语音"
                )
            }
        }

        installDictationMonitors()
    }

    private func installDictationMonitors() {
        removeDictationMonitors()

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleFlagsChanged(event)
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleKeyDown(event)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = self?.handleKeyDown(event) ?? false
            return consumed ? nil : event
        }

        workspaceActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileRightOptionStateAfterFocusChange()
            }
        }
        appResignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileRightOptionStateAfterFocusChange()
            }
        }

        let axTrusted = AXIsProcessTrusted()
        let monitorsActive = (globalFlagsMonitor != nil && globalKeyMonitor != nil)
        let dictationRegistered = axTrusted && monitorsActive
        let dictationMsg: String
        if dictationRegistered {
            dictationMsg = "已生效"
        } else if !axTrusted {
            dictationMsg = "需授予「隐私与安全性 → 辅助功能」权限后才能全局监听与上屏"
        } else {
            dictationMsg = "全局按键监听器安装失败"
        }

        registrationStatuses.append(HotkeyRegistrationStatus(
            id: "voice_dictation",
            shortcut: "右 ⌥",
            label: "短输入上屏（按住说 / 双击锁定 / Esc 取消）",
            registered: dictationRegistered,
            statusCode: dictationRegistered ? 0 : -1,
            message: dictationMsg
        ))
    }

    private func removeDictationMonitors() {
        if let m = globalFlagsMonitor {
            NSEvent.removeMonitor(m)
            globalFlagsMonitor = nil
        }
        if let m = localFlagsMonitor {
            NSEvent.removeMonitor(m)
            localFlagsMonitor = nil
        }
        if let m = globalKeyMonitor {
            NSEvent.removeMonitor(m)
            globalKeyMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
        if let obs = workspaceActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceActivateObserver = nil
        }
        if let obs = appResignObserver {
            NotificationCenter.default.removeObserver(obs)
            appResignObserver = nil
        }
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
        isRegistered = false
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        removeDictationMonitors()
        resetActiveMode()
        resetDictationGestureState()
    }

    // MARK: - Right-Option Dictation & Esc/Tab Monitors

    private func reconcileRightOptionStateAfterFocusChange() {
        guard isRightOptionDown else { return }
        let physicalOptionHeld = CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate)
            || NSEvent.modifierFlags.contains(.option)
        if !physicalOptionHeld {
            completeRightOptionRelease(now: ProcessInfo.processInfo.systemUptime, allowDoubleTapArm: false)
        }
    }

    private func completeRightOptionRelease(now: TimeInterval, allowDoubleTapArm: Bool) {
        isRightOptionDown = false
        cancelPendingDictationHold()

        if ignoreNextRightOptionUp {
            ignoreNextRightOptionUp = false
            rightOptionChordedWithOtherKey = false
            return
        }

        if isDictationHoldActive {
            isDictationHoldActive = false
            rightOptionChordedWithOtherKey = false
            onDictationStop?()
            return
        }

        if allowDoubleTapArm {
            let heldSec = now - rightOptionDownAt
            if !rightOptionChordedWithOtherKey && heldSec <= Self.dictationQuickTapMaxSec {
                lastRightOptionTapUpAt = now
            } else {
                lastRightOptionTapUpAt = 0
            }
        } else {
            lastRightOptionTapUpAt = 0
        }
        rightOptionChordedWithOtherKey = false
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard dictationHotkeyEnabled else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let optionDown = event.modifierFlags.contains(.option)

        // Guard against missed Right-Option key-up when switching apps or releasing modifiers out of order
        if isRightOptionDown && !optionDown {
            completeRightOptionRelease(
                now: now,
                allowDoubleTapArm: event.keyCode == UInt16(kVK_RightOption)
            )
            return
        }

        // Only react to Right-Option (keyCode 61)
        guard event.keyCode == UInt16(kVK_RightOption) else {
            // Another modifier (Shift/Ctrl/Cmd) pressed while Right-Option is down -> treat as chord, not Dictation!
            if isRightOptionDown {
                cancelPendingDictationHold()
                rightOptionChordedWithOtherKey = true
            }
            return
        }

        let otherMods = event.modifierFlags.intersection([.command, .control, .shift])

        if optionDown && !isRightOptionDown {
            isRightOptionDown = true
            rightOptionDownAt = now
            rightOptionChordedWithOtherKey = !otherMods.isEmpty

            if rightOptionChordedWithOtherKey {
                return
            }

            // If currently in locked long-dictation mode, tapping Right-Option stops & commits!
            if isDictationLocked {
                isDictationLocked = false
                isDictationHoldActive = false
                ignoreNextRightOptionUp = true
                lastRightOptionTapUpAt = 0
                onDictationStop?()
                return
            }

            // Check 300ms double-tap window -> enter locked long-dictation mode immediately!
            if lastRightOptionTapUpAt > 0 && (now - lastRightOptionTapUpAt) <= Self.dictationDoubleTapWindowSec {
                lastRightOptionTapUpAt = 0
                cancelPendingDictationHold()
                isDictationLocked = true
                isDictationHoldActive = false
                ignoreNextRightOptionUp = true
                onDictationStart?(true)
                return
            }

            // Otherwise schedule short chord-disambiguation timer (160ms) before starting hold-to-talk
            cancelPendingDictationHold()
            dictationHoldTimer = Timer.scheduledTimer(
                withTimeInterval: Self.dictationHoldDisambiguationSec,
                repeats: false
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self,
                          self.isRightOptionDown,
                          !self.rightOptionChordedWithOtherKey,
                          !self.isDictationLocked,
                          self.activeMode == nil else { return }
                    self.dictationHoldTimer = nil
                    self.isDictationHoldActive = true
                    self.onDictationStart?(false)
                }
            }
        }
    }

    @discardableResult
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        // Any key pressed while Right-Option is held disqualifies Right-Option hold-to-talk (e.g. Right-Option + Space)
        if isRightOptionDown && !isDictationHoldActive && !isDictationLocked {
            cancelPendingDictationHold()
            rightOptionChordedWithOtherKey = true
        }

        // Plan A capture overlay transient hotkeys take precedence over dictation/voice Esc handling
        if isCaptureOverlayActiveProvider?() == true, onCaptureKeyDown?(event) == true {
            return true
        }

        let keyCode = Int(event.keyCode)

        // Esc during active dictation or voice recording -> zero-residue cancel!
        if keyCode == kVK_Escape {
            if isDictationHoldActive || isDictationLocked {
                resetDictationGestureState()
                onDictationCancel?()
                return true
            }
            if activeMode != nil || (isRecordingActiveProvider?() == true) {
                resetActiveMode()
                onEscapeCancel?()
                return true
            }
            return false
        }

        // Tab while actively dictating -> cycle dictation route target (打字上屏 / 问桌宠 / 派发任务)
        if keyCode == kVK_Tab && (isDictationHoldActive || isDictationLocked) {
            onDictationCycleTarget?()
            return true
        }

        return false
    }

    private func cancelPendingDictationHold() {
        dictationHoldTimer?.invalidate()
        dictationHoldTimer = nil
    }

    // MARK: - Carbon Global Hotkey Handler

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

        // A Carbon combo hotkey fired (e.g. Right-Option + Space) -> ensure Dictation hold doesn't trigger
        if isRightOptionDown {
            cancelPendingDictationHold()
            rightOptionChordedWithOtherKey = true
        }

        let kind = GetEventKind(event)
        if hotKeyID.id == Self.idRealtimeVoiceEntry {
            if kind == UInt32(kEventHotKeyPressed) {
                onRealtimeVoiceEntry?()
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
