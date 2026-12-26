import Foundation
import AppKit
import WebKit
import UniformTypeIdentifiers

private final class SettingsTitlebarDragView: NSView {
    override var mouseDownCanMoveWindow: Bool {
        !(window?.styleMask.contains(.fullScreen) ?? false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if window?.styleMask.contains(.fullScreen) == true {
            return nil
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        guard let win = window, !win.styleMask.contains(.fullScreen) else { return }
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
    private var didPushInitialBootstrap = false
    private var lastPushedConfig: AppConfig?
    private var lastBootstrapSignature: String = ""
    private var activeWebTab: String = "general"
    private var idleTeardownTimer: Timer?
    private var latestPreviewReqId: String = ""

    private var config: AppConfig = .default
    private var personas: [PersonaPreset] = PersonaPreset.defaults
    private var voices: [VoicePreset] = VoicePreset.defaults
    private var packs: [PackInfo] = PackInfo.defaults
    private var companionModels: [CompanionModelOption] = CompanionModelOption.defaults
    private var companionEffectiveModel: String = CompanionModelOption.defaultEffectiveModel
    private var companionModelsSource: String = ""
    private var latestCompanionMemoryStatus: CompanionMemoryStatus?
    private var daemonConnected: Bool = false
    private var isShowcaseActive: Bool = false
    private var health: HealthResponse?
    private var latestMetrics: SystemMetrics = .initial
    private var hotkeyStatuses: [HotkeyRegistrationStatus] = []
    private var daemonBaseURL: String = "http://127.0.0.1:17388"
    private var latestVoiceRuntimeStatus: VoiceRuntimeStatus?
    private var latestOwnerVoiceprintStatus: OwnerVoiceprintStatus?
    private var latestMicIsolationMode: String = VoiceIsolationHelper.currentMicrophoneMode().rawValue
    private var pendingTab: String?
    private var showInDock: Bool = true
    private var launchAtLogin: Bool = false

    var onSetShowInDockRequested: ((Bool) -> Void)?
    var onToggleLaunchAtLoginRequested: ((Bool?) -> Void)?
    var onRelaunchAppRequested: (() -> Void)?
    var onQuitAppRequested: (() -> Void)?

    var onConfigPatch: (([String: Any]) -> Void)?
    var onRefreshCompanionModelsRequested: (() -> Void)?
    var onRefreshCompanionMemoryRequested: (() -> Void)?
    var onAddCompanionProfileNoteRequested: ((_ text: String) -> Void)?
    var onDeleteCompanionProfileNoteRequested: ((_ id: String) -> Void)?
    var onClearCompanionMemoryRequested: ((_ scope: String) -> Void)?
    var onResetSpeakerLockRequested: (() -> Void)?
    var onFetchOwnerVoiceprintStatusRequested: (() -> Void)?
    var onStartOwnerVoiceEnrollRequested: (() -> Void)?
    var onFinishOwnerVoiceEnrollRequested: (() -> Void)?
    var onCancelOwnerVoiceEnrollRequested: (() -> Void)?
    var onDeleteOwnerVoiceprintRequested: (() -> Void)?
    var isVoiceCaptureActive: (() -> Bool)?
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
    var onPauseMotionPreviewRequested: ((_ label: String, _ packId: String) -> Void)?
    var onResumeMotionPreviewRequested: ((_ clip: String, _ label: String, _ packId: String) -> Void)?
    var onStopMotionPreviewRequested: ((_ announce: Bool) -> Void)?
    var onImport3DModelRequested: ((_ filePath: String, _ name: String, _ selfName: String, _ archetype: String, _ accessories: [String]) -> Void)?
    var onPack3DImportedFromWeb: ((_ packId: String?) -> Void)?
    var onImportGeneralPackRequested: ((_ path: String, _ isDirectory: Bool, _ name: String, _ archetype: String) -> Void)?
    var onImportVoiceRequested: ((_ filePath: String, _ name: String, _ refText: String, _ speed: Double, _ archetype: String) -> Void)?
    var onImportPersonaRequested: ((_ filePath: String) -> Void)?
    var onRefreshCatalogRequested: (() -> Void)?
    var onFetchPackCatalogRequested: (() -> Void)?
    var onInstallPackRequested: ((_ packId: String) -> Void)?
    var onLoadAgentsRequested: (() -> Void)?
    var onAgentMutationRequested: ((_ agentId: String, _ action: String) -> Void)?
    var onFetchVoiceRuntimeRequested: (() -> Void)?
    var onStartVoiceSetupRequested: ((_ downloadModels: Bool, _ mirror: String) -> Void)?
    var onStopVoiceProcessRequested: (() -> Void)?
    var onWarmupVoiceProcessRequested: (() -> Void)?
    var onUninstallVoiceRuntimeRequested: ((_ removeModels: Bool, _ keepRuntime: Bool) -> Void)?

    func show(tab: String? = nil) {
        idleTeardownTimer?.invalidate()
        idleTeardownTimer = nil
        if let tab = tab, !tab.isEmpty {
            pendingTab = tab
        }
        let created = (window == nil)
        if created {
            createWindow()
        }
        guard let window = window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if !created && isWebLoaded {
            pushBootstrapState(force: false)
            refreshMicIsolationMode()
        }
        flushPendingTabIfNeeded()
    }

    private func flushPendingTabIfNeeded() {
        guard isWebLoaded, let tab = pendingTab, !tab.isEmpty else { return }
        pendingTab = nil
        callSettingsMethod("selectTab", value: tab)
    }

    func updateData(
        config: AppConfig,
        personas: [PersonaPreset],
        voices: [VoicePreset],
        packs: [PackInfo],
        daemonConnected: Bool,
        health: HealthResponse?,
        hotkeyStatuses: [HotkeyRegistrationStatus] = [],
        daemonBaseURL: String = "http://127.0.0.1:17388",
        companionModels: [CompanionModelOption]? = nil,
        companionEffectiveModel: String? = nil,
        companionModelsSource: String? = nil,
        companionMemory: CompanionMemoryStatus? = nil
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
        if let models = companionModels, !models.isEmpty {
            self.companionModels = models
        }
        if let eff = companionEffectiveModel, !eff.isEmpty {
            self.companionEffectiveModel = eff
        }
        if let src = companionModelsSource {
            self.companionModelsSource = src
        }
        if let memory = companionMemory {
            self.latestCompanionMemoryStatus = memory
        }
        if isWebLoaded && window?.isVisible == true {
            pushBootstrapState(force: false)
        }
    }

    func updateCompanionModels(
        models: [CompanionModelOption],
        effectiveModel: String,
        source: String = "",
        loading: Bool = false,
        message: String? = nil,
        error: String? = nil
    ) {
        if !models.isEmpty {
            self.companionModels = models
        }
        if !effectiveModel.isEmpty {
            self.companionEffectiveModel = effectiveModel
        }
        self.companionModelsSource = source
        guard isWebLoaded, window?.isVisible == true else { return }
        let enc = JSONBridge.encoder
        let modelsObj = (try? JSONSerialization.jsonObject(with: enc.encode(self.companionModels))) ?? []
        var payload: [String: Any] = [
            "models": modelsObj,
            "effectiveModel": self.companionEffectiveModel,
            "source": self.companionModelsSource,
            "loading": loading
        ]
        if let message = message, !message.isEmpty {
            payload["message"] = message
        }
        if let error = error, !error.isEmpty {
            payload["error"] = error
        }
        if let json = JSONBridge.dictToJSONString(payload) {
            callSettingsMethod("updateCompanionModels", jsonString: json)
        }
    }

    func updateCompanionMemory(
        _ status: CompanionMemoryStatus?,
        loading: Bool = false,
        message: String? = nil,
        error: String? = nil
    ) {
        if let status = status {
            self.latestCompanionMemoryStatus = status
        }
        guard isWebLoaded, window?.isVisible == true else { return }
        let enc = JSONBridge.encoder
        var statusObj: Any = NSNull()
        if let current = self.latestCompanionMemoryStatus,
           let data = try? enc.encode(current),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            statusObj = obj
        }
        var payload: [String: Any] = [
            "status": statusObj,
            "loading": loading
        ]
        if let message = message, !message.isEmpty {
            payload["message"] = message
        }
        if let error = error, !error.isEmpty {
            payload["error"] = error
        }
        if let json = JSONBridge.dictToJSONString(payload) {
            callSettingsMethod("updateCompanionMemory", jsonString: json)
        }
    }

    func updateConfig(_ config: AppConfig) {
        self.config = config
        guard isWebLoaded, window?.isVisible == true else { return }
        if lastPushedConfig == config { return }
        lastPushedConfig = config
        if let json = JSONBridge.encodeToString(config) {
            callSettingsMethod("updateConfig", jsonString: json)
        }
    }

    func notifyAuditionResult(ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["ok": ok, "message": message]) {
            callSettingsMethod("onAuditionDone", jsonString: json)
        }
    }

    func notifySpeakerLockResetResult(ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["ok": ok, "message": message]) {
            callSettingsMethod("onSpeakerLockResetDone", jsonString: json)
        }
    }

    func updateOwnerVoiceprintStatus(_ status: OwnerVoiceprintStatus) {
        self.latestOwnerVoiceprintStatus = status
        guard isWebLoaded, window?.isVisible == true else { return }
        if let json = JSONBridge.encodeToString(status) {
            callSettingsMethod("updateOwnerVoiceprintStatus", jsonString: json)
        }
    }

    func notifyOwnerEnrollProgress(_ payload: [String: Any]) {
        guard isWebLoaded else { return }
        if let json = JSONBridge.dictToJSONString(payload) {
            callSettingsMethod("onOwnerEnrollProgress", jsonString: json)
        }
    }

    func refreshMicIsolationMode() {
        let mode = VoiceIsolationHelper.currentMicrophoneMode().rawValue
        self.latestMicIsolationMode = mode
        guard isWebLoaded, window?.isVisible == true else { return }
        callSettingsMethod("updateMicIsolationMode", value: mode)
    }

    func notifyImport3DStarting(fileName: String) {
        if let json = JSONBridge.dictToJSONString([
            "busy": true,
            "message": "✨ 正在校验并导入 3D 模型：\(fileName)…"
        ]) {
            callSettingsMethod("onImport3DProgress", jsonString: json)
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
            callSettingsMethod("onImport3DDone", jsonString: json)
        }
    }

    func notifyCustomImportResult(kind: String, ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["kind": kind, "ok": ok, "message": message]) {
            callSettingsMethod("onCustomImportResult", jsonString: json)
        }
    }

    func notifyAgentsLoaded(rawJSON: String) {
        callSettingsMethod("onAgentsLoaded", jsonString: rawJSON)
    }

    func notifyAgentsLoadError(_ message: String) {
        if let json = JSONBridge.dictToJSONString(["error": message]) {
            callSettingsMethod("onAgentsLoaded", jsonString: json)
        }
    }

    func notifyAgentMutationResult(agentId: String, ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["agentId": agentId, "ok": ok, "message": message]) {
            callSettingsMethod("onAgentMutationDone", jsonString: json)
        }
    }

    func notifyPackCatalogLoaded(rawJSON: String) {
        callSettingsMethod("onPackCatalogLoaded", jsonString: rawJSON)
    }

    func notifyPackInstallResult(packId: String, ok: Bool, message: String) {
        if let json = JSONBridge.dictToJSONString(["packId": packId, "ok": ok, "message": message]) {
            callSettingsMethod("onPackInstallDone", jsonString: json)
        }
    }

    func updateShowcaseActive(_ active: Bool) {
        self.isShowcaseActive = active
        callSettingsMethod("setShowcaseActive", value: active)
    }

    func updateLSConnected(_ connected: Bool) {
        if let cur = self.health {
            self.health = HealthResponse(
                ok: cur.ok,
                version: cur.version,
                pid: cur.pid,
                parentPid: cur.parentPid,
                exePath: cur.exePath,
                lsConnected: connected,
                ttsStatus: cur.ttsStatus,
                sttStatus: cur.sttStatus,
                companionStatus: cur.companionStatus,
                petWindowEnabled: cur.petWindowEnabled,
                systemMonitorEnabled: cur.systemMonitorEnabled,
                runtimeMode: cur.runtimeMode
            )
        }
        callSettingsMethod("updateLSConnected", value: connected)
    }

    func updateSystemMetrics(_ metrics: SystemMetrics) {
        self.latestMetrics = metrics
        guard isWebLoaded, window?.isVisible == true, activeWebTab == "security" else { return }
        if let json = JSONBridge.encodeToString(metrics) {
            callSettingsMethod("updateSystemMetrics", jsonString: json)
        }
    }

    func updateAppPrefs(showInDock: Bool, launchAtLogin: Bool) {
        self.showInDock = showInDock
        self.launchAtLogin = launchAtLogin
        guard isWebLoaded else { return }
        if let json = JSONBridge.dictToJSONString([
            "showInDock": showInDock,
            "launchAtLogin": launchAtLogin
        ]) {
            callSettingsMethod("updateAppPrefs", jsonString: json)
        }
    }

    func updateVoiceRuntimeStatus(_ status: VoiceRuntimeStatus) {
        self.latestVoiceRuntimeStatus = status
        guard isWebLoaded else { return }
        if let json = JSONBridge.encodeToString(status) {
            callGlobalJSON("__applyVoiceRuntimeStatus", jsonString: json)
        }
    }

    private func createWindow() {
        let minWindowSize = NSSize(width: 900, height: 640)
        let preferredSize = NSSize(width: 960, height: 700)
        var initialSize = preferredSize
        if let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            let maxW = max(minWindowSize.width, floor(visibleFrame.width - 40))
            let maxH = max(minWindowSize.height, floor(visibleFrame.height - 40))
            initialSize.width = min(preferredSize.width, maxW)
            initialSize.height = min(preferredSize.height, maxH)
        }
        let rect = NSRect(origin: .zero, size: initialSize)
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
        win.minSize = minWindowSize
        win.collectionBehavior.insert(.fullScreenPrimary)
        win.tabbingMode = .disallowed
        win.backgroundColor = .windowBackgroundColor
        win.isOpaque = true
        win.center()
        win.isReleasedWhenClosed = false
        win.delegate = self

        let container = NSView(frame: NSRect(origin: .zero, size: rect.size))
        container.autoresizingMask = [.width, .height]

        let daemonURL = URL(string: daemonBaseURL) ?? URL(string: "http://127.0.0.1:17388")!
        let wv = TransparentWKWebView(
            frame: container.bounds,
            opaqueBackground: true,
            enableHoverTracking: false,
            daemonBaseURL: daemonURL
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

        // Native drag zone over the top-left AGY-Pet brand header (strictly above the first nav button).
        let brandDragZone = SettingsTitlebarDragView(frame: NSRect(
            x: 0,
            y: rect.height - 90,
            width: 204,
            height: 54
        ))
        brandDragZone.autoresizingMask = [.maxXMargin, .minYMargin]
        container.addSubview(brandDragZone)

        win.contentView = container

        self.window = win
        self.webView = wv
        self.isWebLoaded = false

        wv.load(URLRequest(url: WebResources.appURL(forPage: "settings.html")))
    }

    private func computeBootstrapSignature() -> String {
        let packSig = packs.map { "\($0.id):\($0.name):\($0.motionCatalog?.count ?? 0)" }.joined(separator: ",")
        let personaSig = personas.map(\.id).joined(separator: ",")
        let voiceSig = voices.map(\.id).joined(separator: ",")
        let modelSig = companionModels.map { "\($0.id):\($0.label)" }.joined(separator: ",")
        let hkSig = hotkeyStatuses.map { "\($0.id):\($0.registered)" }.joined(separator: ",")
        let healthSig = "\(health?.ok ?? false):\(health?.lsConnected ?? false):\(health?.ttsStatus ?? ""):\(health?.sttStatus ?? ""):\(health?.runtimeMode ?? "")"
        let ownerSig = "\(latestOwnerVoiceprintStatus?.enrolled ?? false):\(latestOwnerVoiceprintStatus?.speechSec ?? 0):\(latestOwnerVoiceprintStatus?.updatedAt ?? ""):\(latestOwnerVoiceprintStatus?.voxlockAvailable ?? false):\(latestOwnerVoiceprintStatus?.voxlockRefReady ?? false)"
        let memorySig = "\(latestCompanionMemoryStatus?.recentTurnsCount ?? -1):\(latestCompanionMemoryStatus?.profileNotes.count ?? -1):\(latestCompanionMemoryStatus?.knowledgeVaultAvailable ?? false):\(latestCompanionMemoryStatus?.knowledgeActiveCount ?? 0):\(latestCompanionMemoryStatus?.lastIdeContextWorkspace ?? "")"
        let micSig = latestMicIsolationMode
        let cfgStr = JSONBridge.encodeToString(config) ?? ""
        return "\(daemonConnected)|\(isShowcaseActive)|\(showInDock)|\(launchAtLogin)|\(daemonBaseURL)|\(healthSig)|\(ownerSig)|\(memorySig)|\(micSig)|\(hkSig)|\(packSig)|\(personaSig)|\(voiceSig)|\(companionEffectiveModel)|\(companionModelsSource)|\(modelSig)|\(cfgStr)"
    }

    private func pushBootstrapState(force: Bool = true) {
        guard isWebLoaded, window?.isVisible == true else { return }
        let sig = computeBootstrapSignature()
        if !force && didPushInitialBootstrap && sig == lastBootstrapSignature {
            return
        }
        lastBootstrapSignature = sig
        didPushInitialBootstrap = true
        lastPushedConfig = config
        let enc = JSONBridge.encoder
        let cfgObj = (try? JSONSerialization.jsonObject(with: enc.encode(config))) ?? [:]
        let personasObj = (try? JSONSerialization.jsonObject(with: enc.encode(personas))) ?? []
        let voicesObj = (try? JSONSerialization.jsonObject(with: enc.encode(voices))) ?? []
        let packsObj = (try? JSONSerialization.jsonObject(with: enc.encode(packs))) ?? []
        let companionModelsObj = (try? JSONSerialization.jsonObject(with: enc.encode(companionModels))) ?? []
        var healthObj: Any = NSNull()
        if let h = health, let data = try? enc.encode(h), let obj = try? JSONSerialization.jsonObject(with: data) {
            healthObj = obj
        }

        let metricsObj = (try? JSONSerialization.jsonObject(with: enc.encode(latestMetrics))) ?? [:]
        let hotkeysObj = (try? JSONSerialization.jsonObject(with: enc.encode(hotkeyStatuses))) ?? []
        var ownerVPObj: Any = NSNull()
        if let vp = latestOwnerVoiceprintStatus,
           let data = try? enc.encode(vp),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            ownerVPObj = obj
        }
        var companionMemoryObj: Any = NSNull()
        if let mem = latestCompanionMemoryStatus,
           let data = try? enc.encode(mem),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            companionMemoryObj = obj
        }

        latestMicIsolationMode = VoiceIsolationHelper.currentMicrophoneMode().rawValue

        let payload: [String: Any] = [
            "config": cfgObj,
            "personas": personasObj,
            "voices": voicesObj,
            "packs": packsObj,
            "companionModels": companionModelsObj,
            "companionEffectiveModel": companionEffectiveModel,
            "companionModelsSource": companionModelsSource,
            "companionMemory": companionMemoryObj,
            "connected": daemonConnected,
            "showcaseActive": isShowcaseActive,
            "health": healthObj,
            "ownerVoiceprint": ownerVPObj,
            "micIsolationMode": latestMicIsolationMode,
            "metrics": metricsObj,
            "hotkeys": hotkeysObj,
            "baseUrl": AgyPetSchemeHandler.origin,
            "appPrefs": [
                "showInDock": showInDock,
                "launchAtLogin": launchAtLogin
            ]
        ]
        if let json = JSONBridge.dictToJSONString(payload) {
            callSettingsMethod("bootstrap", jsonString: json)
        }
        if let voiceStatus = latestVoiceRuntimeStatus,
           let vJson = JSONBridge.encodeToString(voiceStatus) {
            callGlobalJSON("__applyVoiceRuntimeStatus", jsonString: vJson)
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
            if !didPushInitialBootstrap {
                pushBootstrapState(force: true)
            }
        case "tabChanged":
            if let tab = dict["tab"] as? String, !tab.isEmpty {
                activeWebTab = tab
                if tab == "security", let json = JSONBridge.encodeToString(latestMetrics) {
                    callSettingsMethod("updateSystemMetrics", jsonString: json)
                }
            }
        case "startWindowDrag":
            if let win = window,
               !win.styleMask.contains(.fullScreen),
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
        case "fetchPackCatalog":
            onFetchPackCatalogRequested?()
        case "installPack":
            let packId = ((dict["id"] as? String) ?? (dict["packId"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !packId.isEmpty {
                onInstallPackRequested?(packId)
            }
        case "loadAgents":
            onLoadAgentsRequested?()
        case "agentMutation":
            let agentId = (dict["agentId"] as? String) ?? ""
            let action = (dict["action"] as? String) ?? "install"
            if !agentId.isEmpty {
                onAgentMutationRequested?(agentId, action)
            }
        case "fetchVoiceRuntime":
            onFetchVoiceRuntimeRequested?()
        case "startVoiceSetup":
            let downloadModels = (dict["downloadModels"] as? Bool) ?? true
            let rawMirror = ((dict["mirror"] as? String) ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
            onStartVoiceSetupRequested?(downloadModels, rawMirror.isEmpty ? "auto" : rawMirror)
        case "stopVoiceProcess":
            onStopVoiceProcessRequested?()
        case "warmupVoiceProcess":
            onWarmupVoiceProcessRequested?()
        case "uninstallVoiceRuntime":
            let removeModels = (dict["removeModels"] as? Bool) ?? true
            let keepRuntime = (dict["keepRuntime"] as? Bool) ?? false
            onUninstallVoiceRuntimeRequested?(removeModels, keepRuntime)
        case "pack3DImported":
            let packId = dict["packId"] as? String
            onPack3DImportedFromWeb?(packId)
        case "previewScale":
            if let s = dict["scale"] as? Double {
                lastPushedConfig = nil
                onLiveScalePreview?(s)
            }
        case "previewBubbleScale":
            if let s = dict["bubbleScale"] as? Double {
                lastPushedConfig = nil
                onLiveBubbleScalePreview?(s)
            }
        case "setShowInDock":
            let visible = (dict["visible"] as? Bool) ?? true
            onSetShowInDockRequested?(visible)
        case "toggleLaunchAtLogin":
            onToggleLaunchAtLoginRequested?(dict["enabled"] as? Bool)
        case "relaunchApp":
            onRelaunchAppRequested?()
        case "quitApp":
            onQuitAppRequested?()
        case "updateConfig":
            if let patch = dict["patch"] as? [String: Any] {
                onConfigPatch?(patch)
            }
        case "refreshCompanionModels":
            onRefreshCompanionModelsRequested?()
        case "refreshCompanionMemory":
            onRefreshCompanionMemoryRequested?()
        case "addCompanionProfileNote":
            let text = ((dict["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                onAddCompanionProfileNoteRequested?(text)
            }
        case "deleteCompanionProfileNote":
            let id = ((dict["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty {
                onDeleteCompanionProfileNoteRequested?(id)
            }
        case "clearCompanionMemory":
            let rawScope = ((dict["scope"] as? String) ?? "profile").trimmingCharacters(in: .whitespacesAndNewlines)
            onClearCompanionMemoryRequested?(rawScope.isEmpty ? "profile" : rawScope)
        case "resetSpeakerLock":
            onResetSpeakerLockRequested?()
        case "fetchOwnerVoiceprintStatus":
            onFetchOwnerVoiceprintStatusRequested?()
        case "startOwnerVoiceEnroll":
            onStartOwnerVoiceEnrollRequested?()
        case "finishOwnerVoiceEnroll":
            onFinishOwnerVoiceEnrollRequested?()
        case "cancelOwnerVoiceEnroll":
            onCancelOwnerVoiceEnrollRequested?()
        case "deleteOwnerVoiceprint":
            onDeleteOwnerVoiceprintRequested?()
        case "openMicModePicker":
            if VoiceIsolationHelper.isPickerSessionActive {
                VoiceIsolationHelper.stopPickerSession(notifyIdle: true)
                return
            }
            let capturing = isVoiceCaptureActive?() ?? false
            VoiceIsolationHelper.openSystemMicrophoneModePicker(
                hasExternalCapture: capturing,
                onModeChanged: { [weak self] mode in
                    self?.latestMicIsolationMode = mode.rawValue
                    if self?.isWebLoaded == true, self?.window?.isVisible == true {
                        self?.callSettingsMethod("updateMicIsolationMode", value: mode.rawValue)
                    }
                },
                onStateChanged: { [weak self] payload in
                    if let self = self, self.isWebLoaded, self.window?.isVisible == true,
                       let json = JSONBridge.dictToJSONString(payload) {
                        self.callSettingsMethod("onMicIsolationPickerState", jsonString: json)
                    }
                }
            )
        case "refreshMicIsolationMode":
            refreshMicIsolationMode()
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
        case "pauseMotionPreview":
            let label = (dict["label"] as? String) ?? ""
            let packId = (dict["packId"] as? String) ?? ""
            onPauseMotionPreviewRequested?(label, packId)
        case "resumeMotionPreview":
            let clip = (dict["clip"] as? String) ?? ""
            let label = (dict["label"] as? String) ?? clip
            let packId = (dict["packId"] as? String) ?? ""
            onResumeMotionPreviewRequested?(clip, label, packId)
        case "stopMotionPreview":
            let announce = (dict["announce"] as? Bool) ?? false
            onStopMotionPreviewRequested?(announce)
        case "loadPreviewVideo":
            let reqId = (dict["reqId"] as? String) ?? ""
            let packId = (dict["packId"] as? String) ?? ""
            let rel = (dict["rel"] as? String) ?? ""
            if !reqId.isEmpty && !packId.isEmpty && !rel.isEmpty {
                loadPreviewVideoForWeb(reqId: reqId, packId: packId, rel: rel)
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

    private func loadPreviewVideoForWeb(reqId: String, packId: String, rel: String) {
        guard Self.isSafePreviewSegment(packId), Self.isSafePreviewSegment(rel) else {
            guard let wv = self.webView, self.isWebLoaded else { return }
            let js = "if (window.agySettings && window.agySettings.onPreviewVideoData) { window.agySettings.onPreviewVideoData(reqId, b64, errMsg); }"
            wv.callAsyncJavaScript(
                js,
                arguments: ["reqId": reqId, "b64": "", "errMsg": "非法的动作视频路径"],
                in: nil,
                in: .page,
                completionHandler: nil
            )
            return
        }
        latestPreviewReqId = reqId
        let baseURL = self.daemonBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        Task.detached(priority: .userInitiated) { [weak self] in
            var data = Self.readLocalPackVideoData(packId: packId, rel: rel)
            if data == nil {
                data = await Self.fetchDaemonPackVideoData(baseURL: baseURL, packId: packId, rel: rel)
            }
            let isStillLatest = await MainActor.run { [weak self] in
                self?.latestPreviewReqId == reqId
            }
            guard isStillLatest else { return }
            let b64 = data?.base64EncodedString() ?? ""
            let errMsg = (data == nil || b64.isEmpty) ? "无法读取动作视频" : ""
            await MainActor.run { [weak self] in
                guard let self = self, self.latestPreviewReqId == reqId, let wv = self.webView, self.isWebLoaded else { return }
                let js = "if (window.agySettings && window.agySettings.onPreviewVideoData) { window.agySettings.onPreviewVideoData(reqId, b64, errMsg); }"
                wv.callAsyncJavaScript(
                    js,
                    arguments: ["reqId": reqId, "b64": b64, "errMsg": errMsg],
                    in: nil,
                    in: .page,
                    completionHandler: nil
                )
            }
        }
    }

    private nonisolated static func isSafePreviewSegment(_ s: String) -> Bool {
        guard !s.isEmpty, !s.hasPrefix("/"), !s.hasPrefix("\\") else { return false }
        for seg in s.split(separator: "/", omittingEmptySubsequences: false) {
            if seg == ".." || seg == "." || seg.isEmpty { return false }
        }
        return true
    }

    private nonisolated static func readLocalPackVideoData(packId: String, rel: String) -> Data? {
        guard isSafePreviewSegment(packId), isSafePreviewSegment(rel) else { return nil }
        let fm = FileManager.default
        var roots: [URL] = [
            fm.homeDirectoryForCurrentUser.appendingPathComponent(".config/agy-pet/packs", isDirectory: true)
        ]
        if let resURL = Bundle.main.resourceURL {
            roots.append(resURL.appendingPathComponent("packs", isDirectory: true))
        }
        var cur = Bundle.main.bundleURL
        for _ in 0..<6 {
            cur = cur.deletingLastPathComponent()
            let candidate = cur.appendingPathComponent("packs", isDirectory: true)
            if fm.fileExists(atPath: candidate.path) {
                roots.append(candidate)
                break
            }
        }
        var packIDs = [packId]
        if packId == "doujie" { packIDs.append("doujie-heisi") }
        else if packId == "doujie-heisi" { packIDs.append("doujie") }

        for root in roots {
            for pid in packIDs {
                let packDir = root.appendingPathComponent(pid, isDirectory: true).standardizedFileURL
                let fileURL = packDir.appendingPathComponent(rel).standardizedFileURL
                let prefix = packDir.path.hasSuffix("/") ? packDir.path : packDir.path + "/"
                guard fileURL.path.hasPrefix(prefix), fm.fileExists(atPath: fileURL.path) else { continue }
                if let bytes = try? Data(contentsOf: fileURL), !bytes.isEmpty {
                    return bytes
                }
            }
        }
        return nil
    }

    private nonisolated static func fetchDaemonPackVideoData(baseURL: String, packId: String, rel: String) async -> Data? {
        guard isSafePreviewSegment(packId), isSafePreviewSegment(rel) else { return nil }
        guard let encodedPack = packId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        let encodedRelSegs = rel.split(separator: "/").compactMap {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        }
        guard !encodedRelSegs.isEmpty,
              let url = URL(string: "\(baseURL)/packs/\(encodedPack)/\(encodedRelSegs.joined(separator: "/"))") else {
            return nil
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5.0)
        req.httpMethod = "GET"
        DaemonAuthTokenStore.shared.applyAuth(to: &req)
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              !data.isEmpty else {
            return nil
        }
        return data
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

    private func callSettingsMethod(_ method: String, jsonString: String) {
        guard isWebLoaded, let wv = webView else { return }
        let js = "try { const fn = window.agySettings && window.agySettings[method]; if (typeof fn === 'function') { fn(JSON.parse(raw)); } } catch {}"
        wv.callAsyncJavaScript(js, arguments: ["method": method, "raw": jsonString], in: nil, in: .page, completionHandler: nil)
    }

    private func callSettingsMethod(_ method: String, value: Any) {
        guard isWebLoaded, let wv = webView else { return }
        let js = "const fn = window.agySettings && window.agySettings[method]; if (typeof fn === 'function') { fn(arg); }"
        wv.callAsyncJavaScript(js, arguments: ["method": method, "arg": value], in: nil, in: .page, completionHandler: nil)
    }

    private func callSettingsNoArg(_ method: String) {
        guard isWebLoaded, let wv = webView else { return }
        let js = "const fn = window.agySettings && window.agySettings[method]; if (typeof fn === 'function') { fn(); }"
        wv.callAsyncJavaScript(js, arguments: ["method": method], in: nil, in: .page, completionHandler: nil)
    }

    private func callGlobalJSON(_ name: String, jsonString: String) {
        guard isWebLoaded, let wv = webView else { return }
        let js = "try { const fn = window[name]; if (typeof fn === 'function') { fn(JSON.parse(raw)); } } catch {}"
        wv.callAsyncJavaScript(js, arguments: ["name": name, "raw": jsonString], in: nil, in: .page, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isWebLoaded = true
        if !didPushInitialBootstrap {
            pushBootstrapState(force: true)
        }
        flushPendingTabIfNeeded()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshMicIsolationMode()
    }

    func windowWillClose(_ notification: Notification) {
        // Keep WKWebView warm for 120s so reopening Settings is instant (0ms cold start),
        // then release the WebContent process automatically if idle to stay memory-frugal.
        if isWebLoaded {
            callSettingsNoArg("onWindowHidden")
        }
        onCancelOwnerVoiceEnrollRequested?()
        VoiceIsolationHelper.stopPickerSession()
        onStopMotionPreviewRequested?(false)
        latestPreviewReqId = ""
        idleTeardownTimer?.invalidate()
        idleTeardownTimer = Timer.scheduledTimer(withTimeInterval: 120.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.window?.isVisible != true else { return }
                self.teardownWebViewAndWindow()
            }
        }
    }

    private func teardownWebViewAndWindow() {
        idleTeardownTimer?.invalidate()
        idleTeardownTimer = nil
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
        didPushInitialBootstrap = false
        lastPushedConfig = nil
        lastBootstrapSignature = ""
        activeWebTab = "general"
        latestPreviewReqId = ""
    }
}
