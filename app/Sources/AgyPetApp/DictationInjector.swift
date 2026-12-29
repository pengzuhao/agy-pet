import Foundation
import AppKit
import ApplicationServices
import Carbon

/// Foreground context probed via Accessibility (`AXUIElement`) before dictation injection.
struct DictationContext: Equatable, Sendable {
    let activeAppName: String
    let activeAppBundleID: String
    let windowTitle: String
    let focusedRole: String
    let focusedSubrole: String
    let hasEditableFocus: Bool
    let isBlockedSensitiveContext: Bool
    let blockedReason: String?
    let accessibilityTrusted: Bool
}

enum DictationInjectionOutcome: Equatable, Sendable {
    case injected(entry: DictationHistoryEntry)
    case blocked(reason: String)
    case failed(reason: String)
}

/// Short-input Dictation injector for macOS:
/// - Inspects foreground `AXUIElement` focus + lightweight context (`activeApp`, `windowTitle`).
/// - Strictly blocks password fields (`AXSecureTextField`) and sensitive apps (1Password, Keychain, Apple Passwords, Bitwarden, etc.).
/// - Atomically injects text at cursor via "Snapshot NSPasteboard -> Write text -> Simulate ⌘V -> 180ms restore"
///   (preserving multi-type clipboard contents without pollution) or safe AX selected-text insertion.
/// - Maintains the last 5 dictation injections and supports atomic 5-second ⌘Z undo.
@MainActor
final class DictationInjector {
    private static let maxHistoryCount = 5
    private static let undoWindowSec: TimeInterval = 5.0
    private static let pasteboardRestoreDelayNs: UInt64 = 180_000_000 // 180ms (reliable across Electron/Chromium apps)

    private static let sensitiveBundlePrefixes: [String] = [
        "com.1password.",
        "com.agilebits.onepassword",
        "com.apple.keychainaccess",
        "com.apple.passwords",
        "com.bitwarden.",
        "com.lastpass.",
        "org.keepassxc.keepassxc",
        "com.dashlane.",
        "com.apple.securityagent",
        "com.apple.localauthentication",
        "com.apple.authkit"
    ]

    private static let editableAXRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXComboBox",
        "AXSearchField",
        "AXWebArea"
    ]

    /// Apps where Electron/WebView or terminal editors always accept ⌘V cleanly even when
    /// Accessibility exposes a generic container role.
    private static let knownEditorBundlePrefixes: [String] = [
        "com.microsoft.vscode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.apple.dt.xcode",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.github.wez.wezterm",
        "com.mitchellh.ghostty",
        "dev.warp.warp-stable",
        "com.tinyspeck.slackmacgap",
        "com.electron.lark",
        "com.bytedance.feishu",
        "com.tencent.xinwechat",
        "com.apple.notes",
        "notion.id",
        "md.obsidian",
        "com.google.chrome",
        "com.apple.safari",
        "company.thebrowser.browser" // Arc
    ]

    private(set) var recentHistory: [DictationHistoryEntry] = []
    private var pendingRestoreTask: Task<Void, Never>?

    var onHistoryUpdated: (([DictationHistoryEntry]) -> Void)?

    var lastInjectedEntry: DictationHistoryEntry? {
        recentHistory.first
    }

    var canUndoLastInjection: Bool {
        guard let last = recentHistory.first, last.target == .typeAtCursor else { return false }
        return Date().timeIntervalSince(last.injectedAt) <= Self.undoWindowSec
    }

    /// Checks whether macOS Accessibility permission is currently granted (non-blocking).
    static func isAccessibilityTrusted(promptIfNeeded: Bool = false) -> Bool {
        if promptIfNeeded {
            // Avoid referencing the global C symbol `kAXTrustedCheckOptionPrompt` directly under Swift 6 concurrency
            let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(opts)
        }
        return AXIsProcessTrusted()
    }

    /// Pure sensitivity check shared by `inspectForegroundContext()` and unit tests.
    static func evaluateSensitivity(
        bundleID: String,
        appName: String,
        focusedRole: String = "",
        focusedSubrole: String = ""
    ) -> (blocked: Bool, reason: String?) {
        let lowerBundle = bundleID.lowercased()
        if !lowerBundle.isEmpty && sensitiveBundlePrefixes.contains(where: { lowerBundle.hasPrefix($0) }) {
            return (
                true,
                "检测到敏感安全应用「\(appName.isEmpty ? bundleID : appName)」，已自动禁用语音上屏"
            )
        }
        if focusedRole == "AXSecureTextField" || focusedSubrole == "AXSecureTextField" {
            return (true, "检测到密码输入框（AXSecureTextField），已跳过语音上屏")
        }
        return (false, nil)
    }

    /// Inspects the current frontmost application, window title, and AX focused element.
    func inspectForegroundContext() -> DictationContext {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName ?? ""
        let bundleID = frontApp?.bundleIdentifier ?? ""
        let lowerBundle = bundleID.lowercased()
        let trusted = Self.isAccessibilityTrusted(promptIfNeeded: false)

        // 1. Strict bundle-level sensitive app blacklist (1Password / Keychain / Passwords / etc.)
        let appCheck = Self.evaluateSensitivity(bundleID: bundleID, appName: appName)
        if appCheck.blocked {
            return DictationContext(
                activeAppName: appName,
                activeAppBundleID: bundleID,
                windowTitle: "",
                focusedRole: "",
                focusedSubrole: "",
                hasEditableFocus: false,
                isBlockedSensitiveContext: true,
                blockedReason: appCheck.reason,
                accessibilityTrusted: trusted
            )
        }

        var windowTitle = ""
        var focusedRole = ""
        var focusedSubrole = ""
        var hasEditableFocus = false

        if trusted {
            let sysWide = AXUIElementCreateSystemWide()
            if let focusedEl = copyAXElement(sysWide, attribute: kAXFocusedUIElementAttribute as CFString) {
                focusedRole = copyAXString(focusedEl, attribute: kAXRoleAttribute as CFString) ?? ""
                focusedSubrole = copyAXString(focusedEl, attribute: kAXSubroleAttribute as CFString) ?? ""

                // 2. Strict password field guard (AXSecureTextField)
                let fieldCheck = Self.evaluateSensitivity(
                    bundleID: bundleID,
                    appName: appName,
                    focusedRole: focusedRole,
                    focusedSubrole: focusedSubrole
                )
                if fieldCheck.blocked {
                    return DictationContext(
                        activeAppName: appName,
                        activeAppBundleID: bundleID,
                        windowTitle: "",
                        focusedRole: focusedRole,
                        focusedSubrole: focusedSubrole,
                        hasEditableFocus: false,
                        isBlockedSensitiveContext: true,
                        blockedReason: fieldCheck.reason,
                        accessibilityTrusted: true
                    )
                }

                if Self.editableAXRoles.contains(focusedRole) {
                    if focusedRole == "AXWebArea" {
                        hasEditableFocus = isAXAttributeSettable(focusedEl, attribute: kAXSelectedTextAttribute as CFString)
                            || isAXAttributeSettable(focusedEl, attribute: kAXValueAttribute as CFString)
                            || Self.knownEditorBundlePrefixes.contains(where: { lowerBundle.hasPrefix($0) })
                    } else {
                        hasEditableFocus = true
                    }
                } else {
                    // Some custom controls expose settable AXSelectedText or AXValue
                    hasEditableFocus = isAXAttributeSettable(focusedEl, attribute: kAXSelectedTextAttribute as CFString)
                }
            }

            if let pid = frontApp?.processIdentifier {
                let appEl = AXUIElementCreateApplication(pid)
                if let winEl = copyAXElement(appEl, attribute: kAXFocusedWindowAttribute as CFString) {
                    windowTitle = copyAXString(winEl, attribute: kAXTitleAttribute as CFString) ?? ""
                }
            }
        } else {
            // Without AX trust, fall back conservatively to known editors/chat/browser apps
            hasEditableFocus = Self.knownEditorBundlePrefixes.contains(where: { lowerBundle.hasPrefix($0) })
        }

        return DictationContext(
            activeAppName: appName,
            activeAppBundleID: bundleID,
            windowTitle: windowTitle,
            focusedRole: focusedRole,
            focusedSubrole: focusedSubrole,
            hasEditableFocus: hasEditableFocus,
            isBlockedSensitiveContext: false,
            blockedReason: nil,
            accessibilityTrusted: trusted
        )
    }

    /// Atomically injects `text` at the current foreground cursor position.
    /// Re-verifies sensitive context right before writing so focus switches mid-recording
    /// into a password field can NEVER leak or paste into a secret input.
    func injectText(
        _ text: String,
        rawText: String = "",
        degraded: Bool = false,
        engine: String? = nil,
        preProbedContext: DictationContext? = nil
    ) -> DictationInjectionOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failed(reason: "识别文本为空")
        }

        // Always re-verify foreground security right before pasting!
        let liveCtx = inspectForegroundContext()
        if liveCtx.isBlockedSensitiveContext {
            return .blocked(reason: liveCtx.blockedReason ?? "当前焦点为密码输入框或敏感应用，已阻止上屏")
        }

        let effectiveCtx = liveCtx.activeAppBundleID.isEmpty ? (preProbedContext ?? liveCtx) : liveCtx

        // Prefer atomic Pasteboard Snapshot -> Write -> ⌘V -> 180ms Restore (works cleanly across
        // native macOS apps, Electron/VSCode/Cursor, Chrome/Safari, Slack/Feishu, and terminals).
        let pasteOK = injectViaPasteboardSnapshot(trimmed)
        guard pasteOK else {
            return .failed(reason: "无法发送粘贴事件（请检查「隐私与安全性 → 辅助功能」权限）")
        }

        let entry = DictationHistoryEntry(
            text: trimmed,
            rawText: rawText.isEmpty ? trimmed : rawText,
            activeApp: effectiveCtx.activeAppName,
            activeBundleID: effectiveCtx.activeAppBundleID,
            windowTitle: effectiveCtx.windowTitle,
            target: .typeAtCursor,
            injectedAt: Date(),
            degraded: degraded,
            engine: engine
        )
        recordHistory(entry)
        return .injected(entry: entry)
    }

    /// Records a non-type dictation entry (e.g. routed to Ask Pet or Dispatch) into recent history.
    func recordRoutedEntry(
        text: String,
        rawText: String = "",
        target: DictationRouteTarget,
        context: DictationContext?,
        degraded: Bool = false,
        engine: String? = nil
    ) {
        let entry = DictationHistoryEntry(
            text: text,
            rawText: rawText.isEmpty ? text : rawText,
            activeApp: context?.activeAppName ?? "",
            activeBundleID: context?.activeAppBundleID ?? "",
            windowTitle: context?.windowTitle ?? "",
            target: target,
            injectedAt: Date(),
            degraded: degraded,
            engine: engine
        )
        recordHistory(entry)
    }

    /// Atomically undoes the most recent cursor injection via ⌘Z if within the 5-second undo window.
    @discardableResult
    func undoLastInjection() -> Bool {
        guard canUndoLastInjection, let last = recentHistory.first else {
            return false
        }
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        if !last.activeBundleID.isEmpty && !frontBundle.isEmpty && frontBundle != last.activeBundleID {
            return false
        }
        let ok = postCommandKey(virtualKey: CGKeyCode(kVK_ANSI_Z))
        if ok {
            recentHistory.removeFirst()
            onHistoryUpdated?(recentHistory)
        }
        return ok
    }

    // MARK: - Atomic Pasteboard Snapshot & Restore

    private struct PasteboardItemSnapshot {
        let representations: [(NSPasteboard.PasteboardType, Data)]
    }

    private func snapshotPasteboard(_ pb: NSPasteboard) -> [PasteboardItemSnapshot] {
        guard let items = pb.pasteboardItems, !items.isEmpty else { return [] }
        var snapshots: [PasteboardItemSnapshot] = []
        snapshots.reserveCapacity(items.count)
        for item in items {
            var reps: [(NSPasteboard.PasteboardType, Data)] = []
            for type in item.types {
                if let data = item.data(forType: type) {
                    reps.append((type, data))
                }
            }
            if !reps.isEmpty {
                snapshots.append(PasteboardItemSnapshot(representations: reps))
            }
        }
        return snapshots
    }

    private func restorePasteboard(_ pb: NSPasteboard, snapshots: [PasteboardItemSnapshot]) {
        pb.clearContents()
        guard !snapshots.isEmpty else { return }
        var restoredItems: [NSPasteboardItem] = []
        restoredItems.reserveCapacity(snapshots.count)
        for snap in snapshots {
            let item = NSPasteboardItem()
            for (type, data) in snap.representations {
                item.setData(data, forType: type)
            }
            restoredItems.append(item)
        }
        pb.writeObjects(restoredItems)
    }

    private func injectViaPasteboardSnapshot(_ text: String) -> Bool {
        let pb = NSPasteboard.general
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil

        let savedSnapshot = snapshotPasteboard(pb)
        pb.clearContents()
        guard pb.setString(text, forType: .string) else {
            restorePasteboard(pb, snapshots: savedSnapshot)
            return false
        }
        let injectedChangeCount = pb.changeCount

        let posted = postCommandKey(virtualKey: CGKeyCode(kVK_ANSI_V))
        guard posted else {
            restorePasteboard(pb, snapshots: savedSnapshot)
            return false
        }

        // Restore original clipboard cleanly after 180ms if user hasn't copied anything else
        pendingRestoreTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.pasteboardRestoreDelayNs)
            guard !Task.isCancelled, let self = self else { return }
            let currentPB = NSPasteboard.general
            if currentPB.changeCount == injectedChangeCount {
                self.restorePasteboard(currentPB, snapshots: savedSnapshot)
            }
            self.pendingRestoreTask = nil
        }
        return true
    }

    private func postCommandKey(virtualKey: CGKeyCode) -> Bool {
        guard let src = CGEventSource(stateID: .combinedSessionState),
              let keyDown = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: false) else {
            return false
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    private func recordHistory(_ entry: DictationHistoryEntry) {
        recentHistory.insert(entry, at: 0)
        if recentHistory.count > Self.maxHistoryCount {
            recentHistory.removeLast(recentHistory.count - Self.maxHistoryCount)
        }
        onHistoryUpdated?(recentHistory)
    }

    // MARK: - AXUIElement Helpers

    private func copyAXElement(_ element: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success, let val = value, CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return (val as! AXUIElement)
    }

    private func copyAXString(_ element: AXUIElement, attribute: CFString) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard err == .success, let str = value as? String else { return nil }
        return str
    }

    private func isAXAttributeSettable(_ element: AXUIElement, attribute: CFString) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(element, attribute, &settable)
        return err == .success && settable.boolValue
    }
}
