import Foundation
import AppKit
import CoreGraphics

@MainActor
final class AppWatcher {
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var jealousyTimer: Timer?
    private nonisolated(unsafe) var fullscreenPollTimer: Timer?
    private let windowProbeQueue = DispatchQueue(label: "com.agypet.appwatcher.windowprobe", qos: .utility)
    private var isWindowProbeInFlight = false
    private var pendingFullscreenReprobe = false
    private var probeGeneration: UInt64 = 0
    private var lastJealousyTriggerAt: Date = .distantPast
    private var isAutoHidden = false
    private(set) var isRunning = false

    deinit {
        jealousyTimer?.invalidate()
        fullscreenPollTimer?.invalidate()
        let center = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            center.removeObserver(obs)
        }
    }

    var config: AppConfig = .default {
        didSet {
            evaluateFullscreenAutoHide()
        }
    }

    var onJealousyTriggered: ((String) -> Void)?
    var onAutoHideChanged: ((Bool) -> Void)?
    var onSceneChanged: ((_ scene: String, _ appName: String, _ isMeetingApp: Bool) -> Void)?

    private var lastSceneKey: String = ""

    private struct RivalAppRule {
        let displayName: String
        let bundlePrefixes: [String]
        let nameKeywords: [String]
    }

    private let rivalApps: [RivalAppRule] = [
        RivalAppRule(displayName: "Cursor", bundlePrefixes: ["com.todesktop.230313mzl4w4u92", "com.cursor"], nameKeywords: ["cursor"]),
        RivalAppRule(displayName: "Claude", bundlePrefixes: ["com.anthropic.claudefordesktop", "com.anthropic.claude"], nameKeywords: ["claude"]),
        RivalAppRule(displayName: "ChatGPT", bundlePrefixes: ["com.openai.chat", "com.openai.chatgpt"], nameKeywords: ["chatgpt"]),
        RivalAppRule(displayName: "Windsurf", bundlePrefixes: ["com.exafunction.windsurf", "com.codeium.windsurf"], nameKeywords: ["windsurf"]),
        RivalAppRule(displayName: "Trae", bundlePrefixes: ["com.trae.app", "ai.trae"], nameKeywords: ["trae"])
    ]

    func start() {
        stop()
        isRunning = true
        let center = NSWorkspace.shared.notificationCenter

        let activateObs = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor [weak self] in
                self?.handleAppActivated(app)
            }
        }

        let spaceObs = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateFullscreenAutoHide()
            }
        }

        workspaceObservers = [activateObs, spaceObs]

        // Light periodic check (every 3.0s) ONLY when frontmost app is a browser or fullscreen-blacklisted app
        fullscreenPollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isRunning else { return }
                let front = NSWorkspace.shared.frontmostApplication
                let isBrowser = self.isBrowserApp(front)
                let isBlacklisted = self.isBlacklistedFullscreenApp(front)
                guard let front, isBrowser || isBlacklisted else {
                    if self.isAutoHidden {
                        self.setAutoHidden(false)
                    }
                    return
                }
                self.probeFullscreenAsync(for: front, isBlacklisted: isBlacklisted, isBrowser: isBrowser)
            }
        }

        handleAppActivated(NSWorkspace.shared.frontmostApplication)
    }

    func stop() {
        isRunning = false
        probeGeneration &+= 1
        isWindowProbeInFlight = false
        pendingFullscreenReprobe = false
        let center = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            center.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        jealousyTimer?.invalidate()
        jealousyTimer = nil
        fullscreenPollTimer?.invalidate()
        fullscreenPollTimer = nil
        if isAutoHidden {
            setAutoHidden(false)
        }
    }

    private func handleAppActivated(_ app: NSRunningApplication?) {
        jealousyTimer?.invalidate()
        jealousyTimer = nil

        evaluateFullscreenAutoHide()
        notifyForegroundScene(app)

        guard config.jealousyEnabled, let app = app else { return }
        if let rivalName = matchRivalApp(app) {
            // Wait 3 seconds of continuous focus in rival AI app before triggering jealousy
            jealousyTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self, self.config.jealousyEnabled else { return }
                    guard let front = NSWorkspace.shared.frontmostApplication,
                          self.matchRivalApp(front) == rivalName else { return }

                    let cooldown = TimeInterval(max(10, min(self.config.jealousyCooldownSec, 120)))
                    if Date().timeIntervalSince(self.lastJealousyTriggerAt) >= cooldown {
                        self.lastJealousyTriggerAt = Date()
                        self.onJealousyTriggered?(rivalName)
                    }
                }
            }
        }
    }

    private func matchRivalApp(_ app: NSRunningApplication) -> String? {
        let bundleId = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()

        // Never jealous of Antigravity or ourselves!
        if bundleId.contains("agypet") || bundleId.contains("antigravity") {
            return nil
        }

        for rule in rivalApps {
            if rule.bundlePrefixes.contains(where: { bundleId.hasPrefix($0) }) {
                return rule.displayName
            }
            if rule.nameKeywords.contains(where: { name == $0 || name.contains($0) }) {
                return rule.displayName
            }
        }
        return nil
    }

    private func isBrowserApp(_ app: NSRunningApplication?) -> Bool {
        guard let app = app else { return false }
        let bundleId = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()
        let browserBundles = [
            "com.google.chrome", "com.apple.safari", "company.thebrowser.browser",
            "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.browser",
            "com.vivaldi.vivaldi", "com.operasoftware.opera"
        ]
        return browserBundles.contains(where: { bundleId.hasPrefix($0) })
            || name.contains("chrome") || name.contains("safari") || name.contains("firefox") || name == "arc"
    }

    private func isBlacklistedFullscreenApp(_ app: NSRunningApplication?) -> Bool {
        guard let bundleId = app?.bundleIdentifier else { return false }
        return config.hideOnFullscreenApps.contains {
            $0.caseInsensitiveCompare(bundleId) == .orderedSame
        }
    }

    private func notifyForegroundScene(_ app: NSRunningApplication?, knownFullscreen: Bool? = nil) {
        let appName = app?.localizedName ?? ""
        let (scene, isMeeting) = classifyAppScene(app, knownFullscreen: knownFullscreen)
        let key = "\(scene)|\(appName)|\(isMeeting)"
        guard key != lastSceneKey else { return }
        lastSceneKey = key
        onSceneChanged?(scene, appName, isMeeting)
    }

    private func classifyAppScene(_ app: NSRunningApplication?, knownFullscreen: Bool? = nil) -> (scene: String, isMeeting: Bool) {
        guard let app = app else { return ("idle", false) }
        let bundleId = (app.bundleIdentifier ?? "").lowercased()
        let name = (app.localizedName ?? "").lowercased()

        // 1. Dedicated video-conference apps ONLY (Zoom / 腾讯会议 / FaceTime / Webex / VooV).
        //    General IM apps like Feishu/Lark/WeChat are NOT marked as meeting just for being focused;
        //    real Feishu/Lark calls are accurately caught by camera/external-mic detection in SystemMonitor!
        let meetingBundles = [
            "us.zoom.xos", "com.tencent.meeting",
            "com.apple.facetime", "com.cisco.webexmeetingsapp"
        ]
        let meetingKeywords = ["zoom.us", "tencent meeting", "腾讯会议", "facetime", "webex", "voov"]
        if meetingBundles.contains(where: { bundleId.hasPrefix($0) })
            || meetingKeywords.contains(where: { name.contains($0) }) {
            return ("meeting", true)
        }

        // 2. Music players (Apple Music / Spotify / 网易云 -> music)
        let musicBundles = ["com.apple.music", "com.spotify.client", "com.netease.163music", "com.tencent.qqmusic", "com.apple.podcasts"]
        let musicKeywords = ["spotify", "网易云", "qq音乐", "apple music", "music"]
        if musicBundles.contains(where: { bundleId.hasPrefix($0) })
            || musicKeywords.contains(where: { name == $0 || name.contains($0) }) {
            return ("music", false)
        }

        // 3. Video players (IINA / VLC / QuickTime / Bilibili -> video_chill)
        let videoBundles = ["com.colliderli.iina", "org.videolan.vlc", "com.apple.quicktimeplayerx", "com.bilibili.mac"]
        if videoBundles.contains(where: { bundleId.hasPrefix($0) })
            || name.contains("iina") || name.contains("vlc") || name.contains("bilibili") || name.contains("quicktime") {
            return ("video_chill", false)
        }

        // 4. Coding / Terminal / Dev tools (VS Code / Cursor / Xcode / Antigravity / iTerm2 / Terminal -> coding_focus)
        let codingBundles = [
            "com.apple.dt.xcode", "com.microsoft.vscode", "com.visualstudio.code",
            "com.todesktop.230313mzl4w4u92", "com.cursor", "com.googlecode.iterm2",
            "com.apple.terminal", "dev.warp.warp-stable", "com.mitchellh.ghostty",
            "com.jetbrains.", "com.google.antigravity", "com.exafunction.windsurf",
            "com.codeium.windsurf", "dev.zed.zed", "org.alacritty", "net.kovidgoyal.kitty",
            "com.github.wez.wezterm"
        ]
        if codingBundles.contains(where: { bundleId.hasPrefix($0) })
            || name.contains("antigravity") || name.contains("xcode") || name.contains("code")
            || name.contains("cursor") || name.contains("terminal") || name.contains("iterm")
            || name.contains("warp") || name.contains("ghostty") || name.contains("windsurf") {
            return ("coding_focus", false)
        }

        // 5. Browsers (detect browser fullscreen video -> video_chill, otherwise browser)
        if isBrowserApp(app) {
            if let fullscreen = knownFullscreen, fullscreen {
                return ("video_chill", false)
            }
            return ("browser", false)
        }

        // 6. Chat / IM
        let chatBundles = ["com.tencent.xinwechat", "com.tinyspeck.slackmacgap", "ru.keepcoder.telegram", "com.hnc.discord", "com.tencent.qq"]
        if chatBundles.contains(where: { bundleId.hasPrefix($0) }) {
            return ("chat", false)
        }

        return ("idle", false)
    }

    private func evaluateFullscreenAutoHide() {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            pendingFullscreenReprobe = false
            probeGeneration &+= 1
            setAutoHidden(false)
            return
        }
        let isBlacklisted = isBlacklistedFullscreenApp(front)
        let isBrowser = isBrowserApp(front)
        guard isBlacklisted || isBrowser else {
            pendingFullscreenReprobe = false
            probeGeneration &+= 1
            setAutoHidden(false)
            return
        }
        probeFullscreenAsync(for: front, isBlacklisted: isBlacklisted, isBrowser: isBrowser)
    }

    private func probeFullscreenAsync(for app: NSRunningApplication, isBlacklisted: Bool, isBrowser: Bool) {
        guard isRunning else { return }
        if isWindowProbeInFlight {
            pendingFullscreenReprobe = true
            return
        }
        isWindowProbeInFlight = true
        pendingFullscreenReprobe = false
        probeGeneration &+= 1
        let gen = probeGeneration
        let targetPID = app.processIdentifier
        let screenFrames = NSScreen.screens.map(\.frame)

        windowProbeQueue.async { [weak self] in
            let fullscreen = AppWatcher.isProcessFullscreen(pid: targetPID, screenFrames: screenFrames)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isWindowProbeInFlight = false
                let shouldReprobe = self.pendingFullscreenReprobe
                self.pendingFullscreenReprobe = false
                guard self.isRunning else { return }
                if self.probeGeneration == gen,
                   let currentFront = NSWorkspace.shared.frontmostApplication,
                   currentFront.processIdentifier == targetPID {
                    self.setAutoHidden(isBlacklisted && fullscreen)
                    if isBrowser {
                        self.notifyForegroundScene(currentFront, knownFullscreen: fullscreen)
                    }
                }
                if shouldReprobe {
                    self.evaluateFullscreenAutoHide()
                }
            }
        }
    }

    private nonisolated static func isProcessFullscreen(pid: pid_t, screenFrames: [CGRect]) -> Bool {
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }

        for info in windowList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID == pid else { continue }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }

            for screenFrame in screenFrames {
                // Consider fullscreen if window covers >= 98% of the screen width and height
                if rect.width >= screenFrame.width * 0.98 && rect.height >= screenFrame.height * 0.98 {
                    return true
                }
            }
        }
        return false
    }

    private func setAutoHidden(_ hidden: Bool) {
        guard hidden != isAutoHidden else { return }
        isAutoHidden = hidden
        onAutoHideChanged?(hidden)
    }
}
