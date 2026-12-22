import Foundation
import AppKit
import WebKit
import UniformTypeIdentifiers

private final class SettingsTitlebarDragView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let win = window else { return }
        if event.clickCount == 2 {
            win.performZoom(nil)
        } else {
            win.performDrag(with: event)
        }
    }
}

@MainActor
final class SettingsWindowController: NSObject, WKNavigationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private var webView: TransparentWKWebView?
    private var isWebLoaded = false

    private var config: AppConfig = .default
    private var personas: [PersonaPreset] = PersonaPreset.defaults
    private var voices: [VoicePreset] = VoicePreset.defaults
    private var packs: [PackInfo] = PackInfo.defaults
    private var daemonConnected: Bool = false
    private var isShowcaseActive: Bool = false
    private var health: HealthResponse?
    private var latestMetrics: SystemMetrics = .initial
    private var hotkeyStatuses: [HotkeyRegistrationStatus] = []
    private var daemonBaseURL: String = "http://127.0.0.1:17388"
    private var pendingTab: String?

    var onConfigPatch: (([String: Any]) -> Void)?
    var onLiveScalePreview: ((Double) -> Void)?
    var onLiveBubbleScalePreview: ((Double) -> Void)?
    var onAuditionRequested: ((String, String, String) -> Void)?
    var onTestJealousRequested: (() -> Void)?
    var onTestApprovalRequested: (() -> Void)?
    var onTestSystemEventRequested: ((String, String) -> Void)?
    var onShowSystemMonitorRequested: (() -> Void)?
    var onToggleShowcaseRequested: (() -> Void)?
    var onRefreshQuotaRequested: (() -> Void)?
    var onRefreshPacksRequested: (() -> Void)?
    var onPlayMotionRequested: ((_ clip: String, _ label: String, _ packId: String) -> Void)?
    var onImport3DModelRequested: ((_ filePath: String, _ name: String, _ selfName: String, _ archetype: String, _ accessories: [String]) -> Void)?
    var onPack3DImportedFromWeb: ((_ packId: String?) -> Void)?
    var onImportGeneralPackRequested: ((_ path: String, _ isDirectory: Bool, _ name: String, _ archetype: String) -> Void)?
    var onImportVoiceRequested: ((_ filePath: String, _ name: String, _ refText: String, _ speed: Double, _ archetype: String) -> Void)?
    var onImportPersonaRequested: ((_ filePath: String) -> Void)?
    var onRefreshCatalogRequested: (() -> Void)?
    var onLoadAgentsRequested: (() -> Void)?
    var onAgentMutationRequested: ((_ agentId: String, _ action: String) -> Void)?
    var onLoadControlHistoryRequested: (() -> Void)?
    var onCheckControlPermissionsRequested: (() -> Void)?
    var onLoadWeChatContactsRequested: (() -> Void)?
    var onSaveWeChatContactRequested: ((_ id: String, _ name: String, _ aliases: [String], _ note: String) -> Void)?
    var onImportWeChatContactsRequested: ((_ text: String) -> Void)?
    var onDeleteWeChatContactRequested: ((_ id: String) -> Void)?
    var onResolveWeChatContactRequested: ((_ recipient: String) -> Void)?
    var onOpenPrivacySettingsRequested: ((_ pane: String) -> Void)?

    func show(tab: String? = nil) {
        if let tab = tab, !tab.isEmpty {
            pendingTab = tab
        }
        if window == nil {
            createWindow()
        }
        guard let window = window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        pushBootstrapState()
        flushPendingTabIfNeeded()
    }

    private func flushPendingTabIfNeeded() {
        guard isWebLoaded, let tab = pendingTab, !tab.isEmpty else { return }
        pendingTab = nil
        if let json = JSONBridge.dictToJSONString(["tab": tab]) {
            evalJS("window.agySettings && window.agySettings.selectTab && window.agySettings.selectTab(\(json).tab)")
        }
    }

    func updateData(
        config: AppConfig,
        personas: [PersonaPreset],
        voices: [VoicePreset],
        packs: [PackInfo],
        daemonConnected: Bool,
        health: HealthResponse?,
        hotkeyStatuses: [HotkeyRegistrationStatus] = [],
        daemonBaseURL: String = "http://127.0.0.1:17388"
    ) {
        self.config = config
        self.personas = personas
        self.voices = voices
        self.packs = packs
        self.daemonConnected = daemonConnected
        self.health = health
        if !hotkeyStatuses.isEmpty {
            self.hotkeyStatuses = hotkeyStatuses
        }
        self.daemonBaseURL = daemonBaseURL
        pushBootstrapState()
    }

    func updateConfig(_ config: AppConfig) {
        self.config = config
        if let json = JSONBridge.encodeToString(config) {
            evalJS("window.agySettings && window.agySettings.updateConfig(\(json))")
        }
    }

    func notifyAuditionResult(ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["ok": ok, "message": message]) {
            evalJS("window.agySettings && window.agySettings.onAuditionDone(\(json))")
        }
    }

    func notifyImport3DStarting(fileName: String) {
        if let json = JSONBridge.dictToJSONString([
            "busy": true,
            "message": "✨ 正在校验并导入 3D 模型：\(fileName)…"
        ]) {
            evalJS("window.agySettings && window.agySettings.onImport3DProgress(\(json))")
        }
    }

    func notifyImport3DResult(ok: Bool, message: String, packId: String? = nil) {
        var payload: [String: Any] = [
            "ok": ok,
            "message": message
        ]
        if let packId = packId, !packId.isEmpty {
            payload["packId"] = packId
        }
        if let json = JSONBridge.dictToJSONString(payload) {
            evalJS("window.agySettings && window.agySettings.onImport3DDone(\(json))")
        }
    }

    func notifyCustomImportResult(kind: String, ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["kind": kind, "ok": ok, "message": message]) {
            evalJS("window.agySettings && window.agySettings.onCustomImportResult && window.agySettings.onCustomImportResult(\(json))")
        }
    }

    func notifyAgentsLoaded(rawJSON: String) {
        evalJS("window.agySettings && window.agySettings.onAgentsLoaded && window.agySettings.onAgentsLoaded(\(rawJSON))")
    }

    func notifyAgentsLoadError(_ message: String) {
        if let json = JSONBridge.dictToJSONString(["error": message]) {
            evalJS("window.agySettings && window.agySettings.onAgentsLoaded && window.agySettings.onAgentsLoaded(\(json))")
        }
    }

    func notifyAgentMutationResult(agentId: String, ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["agentId": agentId, "ok": ok, "message": message]) {
            evalJS("window.agySettings && window.agySettings.onAgentMutationDone && window.agySettings.onAgentMutationDone(\(json))")
        }
    }

    func notifyControlHistoryLoaded(rawJSON: String) {
        evalJS("window.agySettings && window.agySettings.onControlHistoryLoaded && window.agySettings.onControlHistoryLoaded(\(rawJSON))")
    }

    func notifyControlPermissionsChecked(rawJSON: String) {
        evalJS("window.agySettings && window.agySettings.onControlPermissionsChecked && window.agySettings.onControlPermissionsChecked(\(rawJSON))")
    }

    func notifyWeChatContactsLoaded(rawJSON: String) {
        evalJS("window.agySettings && window.agySettings.onWeChatContactsLoaded && window.agySettings.onWeChatContactsLoaded(\(rawJSON))")
    }

    func notifyWeChatContactMutationDone(rawJSON: String) {
        evalJS("window.agySettings && window.agySettings.onWeChatContactMutationDone && window.agySettings.onWeChatContactMutationDone(\(rawJSON))")
    }

    func notifyWeChatContactResolved(rawJSON: String) {
        evalJS("window.agySettings && window.agySettings.onWeChatContactResolved && window.agySettings.onWeChatContactResolved(\(rawJSON))")
    }

    func updateShowcaseActive(_ active: Bool) {
        self.isShowcaseActive = active
        evalJS("window.agySettings && window.agySettings.setShowcaseActive(\(active ? "true" : "false"))")
    }

    func updateLSConnected(_ connected: Bool) {
        if let cur = self.health {
            self.health = HealthResponse(
                ok: cur.ok,
                version: cur.version,
                lsConnected: connected,
                ttsStatus: cur.ttsStatus,
                runtimeMode: cur.runtimeMode
            )
        }
        evalJS("window.agySettings && window.agySettings.updateLSConnected && window.agySettings.updateLSConnected(\(connected ? "true" : "false"))")
    }

    func updateSystemMetrics(_ metrics: SystemMetrics) {
        self.latestMetrics = metrics
        guard isWebLoaded, window?.isVisible == true else { return }
        if let json = JSONBridge.encodeToString(metrics) {
            evalJS("window.agySettings && window.agySettings.updateSystemMetrics(\(json))")
        }
    }

    private func createWindow() {
        let rect = NSRect(x: 0, y: 0, width: 820, height: 680)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "AGY-Pet · 设置"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = false
        win.minSize = NSSize(width: 740, height: 580)
        win.backgroundColor = .windowBackgroundColor
        win.isOpaque = true
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self

        let container = NSView(frame: NSRect(origin: .zero, size: rect.size))
        container.autoresizingMask = [.width, .height]

        let wv = TransparentWKWebView(
            frame: container.bounds,
            opaqueBackground: true,
            enableHoverTracking: false
        ) { [weak self] name, body in
            Task { @MainActor [weak self] in
                self?.handleJSMessage(name: name, body: body)
            }
        }
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        container.addSubview(wv)

        // Native macOS titlebar drag strip (clear of the red/yellow/green traffic lights at x: 0..78).
        let topDragBar = SettingsTitlebarDragView(frame: NSRect(
            x: 78,
            y: rect.height - 36,
            width: max(0, rect.width - 78),
            height: 36
        ))
        topDragBar.autoresizingMask = [.width, .minYMargin]
        container.addSubview(topDragBar)

        // Native drag zone over the top-left AGY-Pet brand header (above the first nav button).
        let brandDragZone = SettingsTitlebarDragView(frame: NSRect(
            x: 0,
            y: rect.height - 96,
            width: 204,
            height: 60
        ))
        brandDragZone.autoresizingMask = [.minYMargin]
        container.addSubview(brandDragZone)

        win.contentView = container

        self.window = win
        self.webView = wv
        self.isWebLoaded = false

        if let url = WebResources.url(forPage: "settings.html") {
            wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    private func pushBootstrapState() {
        guard isWebLoaded else { return }
        let enc = JSONBridge.encoder
        let cfgObj = (try? JSONSerialization.jsonObject(with: enc.encode(config))) ?? [:]
        let personasObj = (try? JSONSerialization.jsonObject(with: enc.encode(personas))) ?? []
        let voicesObj = (try? JSONSerialization.jsonObject(with: enc.encode(voices))) ?? []
        let packsObj = (try? JSONSerialization.jsonObject(with: enc.encode(packs))) ?? []
        var healthObj: Any = NSNull()
        if let h = health, let data = try? enc.encode(h), let obj = try? JSONSerialization.jsonObject(with: data) {
            healthObj = obj
        }

        let metricsObj = (try? JSONSerialization.jsonObject(with: enc.encode(latestMetrics))) ?? [:]
        let hotkeysObj = (try? JSONSerialization.jsonObject(with: enc.encode(hotkeyStatuses))) ?? []

        let payload: [String: Any] = [
            "config": cfgObj,
            "personas": personasObj,
            "voices": voicesObj,
            "packs": packsObj,
            "connected": daemonConnected,
            "showcaseActive": isShowcaseActive,
            "health": healthObj,
            "metrics": metricsObj,
            "hotkeys": hotkeysObj,
            "baseUrl": daemonBaseURL
        ]
        if let json = JSONBridge.dictToJSONString(payload) {
            evalJS("window.agySettings && window.agySettings.bootstrap(\(json))")
        }
    }

    private func handleJSMessage(name: String, body: Any) {
        if name == "pick3DModel" {
            let dict = (body as? [String: Any]) ?? [:]
            present3DModelOpenPanel(options: dict)
            return
        }

        guard name == "agyPet", let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "ready":
            pushBootstrapState()
        case "startWindowDrag":
            if let win = window,
               let ev = NSApp.currentEvent,
               ev.type == .leftMouseDown || ev.type == .leftMouseDragged {
                win.performDrag(with: ev)
            }
        case "pick3DModel":
            present3DModelOpenPanel(options: dict)
        case "pickGeneralPack":
            presentGeneralPackOpenPanel(options: dict)
        case "pickVoiceFile":
            presentVoiceOpenPanel(options: dict)
        case "pickPersonaFile":
            presentPersonaOpenPanel()
        case "refreshCatalog":
            onRefreshCatalogRequested?()
        case "loadAgents":
            onLoadAgentsRequested?()
        case "agentMutation":
            let agentId = (dict["agentId"] as? String) ?? ""
            let action = (dict["action"] as? String) ?? "install"
            if !agentId.isEmpty {
                onAgentMutationRequested?(agentId, action)
            }
        case "loadControlHistory":
            onLoadControlHistoryRequested?()
        case "checkControlPermissions":
            onCheckControlPermissionsRequested?()
        case "loadWeChatContacts":
            onLoadWeChatContactsRequested?()
        case "saveWeChatContact":
            let id = (dict["id"] as? String) ?? ""
            let cname = (dict["name"] as? String) ?? ""
            let aliases = (dict["aliases"] as? [String]) ?? []
            let note = (dict["note"] as? String) ?? ""
            onSaveWeChatContactRequested?(id, cname, aliases, note)
        case "importWeChatContacts":
            let text = (dict["text"] as? String) ?? ""
            onImportWeChatContactsRequested?(text)
        case "deleteWeChatContact":
            let id = (dict["id"] as? String) ?? ""
            if !id.isEmpty {
                onDeleteWeChatContactRequested?(id)
            }
        case "resolveWeChatContact":
            let recipient = (dict["recipient"] as? String) ?? ""
            onResolveWeChatContactRequested?(recipient)
        case "openPrivacySettings":
            let pane = (dict["pane"] as? String) ?? ""
            onOpenPrivacySettingsRequested?(pane)
        case "pack3DImported":
            let packId = dict["packId"] as? String
            onPack3DImportedFromWeb?(packId)
        case "previewScale":
            if let s = dict["scale"] as? Double {
                onLiveScalePreview?(s)
            }
        case "previewBubbleScale":
            if let s = dict["bubbleScale"] as? Double {
                onLiveBubbleScalePreview?(s)
            }
        case "updateConfig":
            if let patch = dict["patch"] as? [String: Any] {
                onConfigPatch?(patch)
            }
        case "audition":
            let voiceId = (dict["voiceId"] as? String) ?? config.voiceId
            let emotion = (dict["emotion"] as? String) ?? "tsundere"
            let text = (dict["text"] as? String) ?? "哼，才不是特意来陪你写代码的呢~"
            onAuditionRequested?(voiceId, emotion, text)
        case "testJealous":
            onTestJealousRequested?()
        case "testApproval":
            onTestApprovalRequested?()
        case "testSystemEvent":
            let ev = (dict["eventType"] as? String) ?? "overheat"
            let detail = (dict["detail"] as? String) ?? ""
            onTestSystemEventRequested?(ev, detail)
        case "showSystemMonitor":
            onShowSystemMonitorRequested?()
        case "toggleShowcase":
            onToggleShowcaseRequested?()
        case "refreshQuota":
            onRefreshQuotaRequested?()
        case "refreshPacks":
            onRefreshPacksRequested?()
        case "playMotion":
            let clip = (dict["clip"] as? String) ?? ""
            let label = (dict["label"] as? String) ?? clip
            let packId = (dict["packId"] as? String) ?? ""
            if !clip.isEmpty {
                onPlayMotionRequested?(clip, label, packId)
            }
        case "copyText":
            if let text = dict["text"] as? String, !text.isEmpty {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
        case "openExternalURL":
            if let raw = (dict["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let url = URL(string: raw),
               let scheme = url.scheme?.lowercased(),
               (scheme == "https" || scheme == "http"),
               let host = url.host, !host.isEmpty {
                NSWorkspace.shared.open(url)
            }
        default:
            break
        }
    }

    private func present3DModelOpenPanel(options: [String: Any]) {
        let rawName = ((options["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSelfName = ((options["selfName"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let archetype = ((options["archetype"] as? String) ?? "moe").lowercased()
        let accessories: [String]
        if let arr = options["accessories"] as? [String] {
            accessories = arr.filter { !$0.isEmpty }
        } else if let csv = options["accessories"] as? String {
            accessories = csv.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else {
            accessories = []
        }

        let panel = NSOpenPanel()
        panel.title = "选择本地 3D 模型文件（.vrm / .glb / .fbx）"
        panel.message = "支持 VRoid / Booth VRM 0.x & 1.0 模型，以及混元 3D / 通用骨骼 GLB / FBX 模型"
        panel.prompt = "导入并切换为桌宠"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false

        let allowedTypes = [
            UTType(filenameExtension: "vrm"),
            UTType(filenameExtension: "glb"),
            UTType(filenameExtension: "fbx")
        ].compactMap { $0 }
        if !allowedTypes.isEmpty {
            panel.allowedContentTypes = allowedTypes
        }

        let handleChoice: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self else { return }
            guard response == .OK, let url = panel.url else {
                return
            }
            let ext = url.pathExtension.lowercased()
            guard ext == "vrm" || ext == "glb" || ext == "fbx" else {
                self.notifyImport3DResult(ok: false, message: "请选择 .vrm、.glb 或 .fbx 格式的 3D 模型文件")
                return
            }

            let baseFileName = url.deletingPathExtension().lastPathComponent
            let effectiveName = rawName.isEmpty ? baseFileName : rawName
            let effectiveSelfName = rawSelfName.isEmpty ? effectiveName : rawSelfName

            self.notifyImport3DStarting(fileName: url.lastPathComponent)
            self.onImport3DModelRequested?(
                url.path,
                effectiveName,
                effectiveSelfName,
                archetype,
                accessories
            )
        }

        if let win = window, win.isVisible {
            panel.beginSheetModal(for: win, completionHandler: handleChoice)
        } else {
            panel.begin(completionHandler: handleChoice)
        }
    }

    private func presentGeneralPackOpenPanel(options: [String: Any]) {
        let rawName = ((options["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let archetype = ((options["archetype"] as? String) ?? "moe").lowercased()

        let panel = NSOpenPanel()
        panel.title = "选择本地角色素材包（.zip / 素材文件夹 / .mp4）"
        panel.message = "支持完整角色 .zip 包、含 pack.json 的本地文件夹，或单条 512×1024 上下拼合透明 .mp4"
        panel.prompt = "导入并激活角色"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.allowedContentTypes = [UTType.zip, UTType.mpeg4Movie]

        let handleChoice: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self, response == .OK, let url = panel.url else { return }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            self.notifyImport3DStarting(fileName: url.lastPathComponent)
            self.onImportGeneralPackRequested?(url.path, isDir.boolValue, rawName, archetype)
        }
        if let win = window, win.isVisible {
            panel.beginSheetModal(for: win, completionHandler: handleChoice)
        } else {
            panel.begin(completionHandler: handleChoice)
        }
    }

    private func presentVoiceOpenPanel(options: [String: Any]) {
        let rawName = ((options["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let refText = ((options["refText"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let speed = (options["speed"] as? Double) ?? 1.0
        let archetype = ((options["archetype"] as? String) ?? "moe").lowercased()

        let panel = NSOpenPanel()
        panel.title = "选择自定义音色参考音频（.wav）"
        panel.message = "推荐 4–10 秒干净单人干声 WAV（无背景音乐），Qwen3-TTS 将本地零样本克隆该声线"
        panel.prompt = "导入并切换音色"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.wav]

        let handleChoice: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self, response == .OK, let url = panel.url else { return }
            let base = url.deletingPathExtension().lastPathComponent
            let effectiveName = rawName.isEmpty ? base : rawName
            self.onImportVoiceRequested?(url.path, effectiveName, refText, speed, archetype)
        }
        if let win = window, win.isVisible {
            panel.beginSheetModal(for: win, completionHandler: handleChoice)
        } else {
            panel.begin(completionHandler: handleChoice)
        }
    }

    private func presentPersonaOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择自定义性格配置文件（.json）"
        panel.message = "导入符合 AGY-Pet 性格格式的 .json 文件（可先在设置页下载标准模板修改）"
        panel.prompt = "导入并切换性格"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.json]

        let handleChoice: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self = self, response == .OK, let url = panel.url else { return }
            self.onImportPersonaRequested?(url.path)
        }
        if let win = window, win.isVisible {
            panel.beginSheetModal(for: win, completionHandler: handleChoice)
        } else {
            panel.begin(completionHandler: handleChoice)
        }
    }

    private func evalJS(_ script: String) {
        guard isWebLoaded else { return }
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isWebLoaded = true
        pushBootstrapState()
        flushPendingTabIfNeeded()
    }

    func windowWillClose(_ notification: Notification) {
        // Release WKWebView/WebContent process when Settings closes to avoid idle memory bloat.
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.removeFromSuperview()
        }
        window?.contentView = nil
        window?.delegate = nil
        webView = nil
        window = nil
        isWebLoaded = false
    }
}
