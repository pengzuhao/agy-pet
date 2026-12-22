import Foundation
import AppKit
import WebKit

enum DockedEdge: String {
    case none
    case left
    case right
}

enum ShimejiBehavior: String {
    case none
    case patrol
    case dragged
    case falling
    case landed
    case peekLeft = "peek_left"
    case peekRight = "peek_right"
}

@MainActor
final class PetPanelController: NSObject, WKNavigationDelegate {
    let panel: OverlayPanel
    let metalView: NativeMetalPetView
    private(set) var webView: PetInteractiveWebView?
    private var isUsingMetal: Bool = true
    var needsAudioAmplitudeMetering: Bool { !isUsingMetal }
    private var isMetalLoaded: Bool = false

    private var isRendererReady: Bool {
        isUsingMetal ? isMetalLoaded : isWebLoaded
    }

    private let baseCanvasSize: CGFloat = 220.0 // Clean pure-transparent desktop pet canvas
    private(set) var scale: Double = 1.0
    private(set) var packId: String = "dafeiyu"
    private(set) var activeEngine: String = "video"
    private(set) var archetype: String = "moe" // ojou | moe | genki
    private(set) var currentState: PetState = .idle
    private(set) var bubbleOffsetY: CGFloat = -10.0
    private(set) var dockedEdge: DockedEdge = .none
    private(set) var isPeekingHidden: Bool = false
    private(set) var sceneBackgroundEnabled: Bool = false
    private(set) var autonomousLifeEnabled: Bool = true
    private(set) var patrolEnabled: Bool = true
    private(set) var chatterLevel: String = "normal"
    private var packSelfName: String = "大肥鱼"
    private var packIdleThoughts: [PackIdleThought] = []
    private var lastSystemMetrics: SystemMetrics = .initial
    private var lastSystemMonitorEnabled: Bool = true
    private var lastTopPillMode: String = "abnormal"
    private var lastManualMood: String = ""
    private var lastFxLevel: String = "minimal"
    private var lastMotionSpeed: String = "lively"
    private var lastDaemonBaseURL: String = "http://127.0.0.1:17388"

    private var isWebLoaded = false
    private var pendingJS: [String] = []
    private var isHovering = false
    private(set) var isHoveringQuotaButton = false
    private var isBusyKeepingVisible = false
    private(set) var isShowcaseActive = false
    private(set) var isChatModeActive = false
    private nonisolated(unsafe) var hidePeekTimer: Timer?
    private nonisolated(unsafe) var edgeDwellTimer: Timer?
    private var pendingDockEdge: DockedEdge = .none
    private var edgeDwellStartAt: TimeInterval = 0
    private let edgeDwellDuration: TimeInterval = 2.0
    private let edgeSnapThreshold: CGFloat = 24.0
    private var isManuallyHidden = false
    private var isAutoHidden = false

    // Shimeji Desktop Physics & Autonomous Patrol State
    private var behavior: ShimejiBehavior = .none
    private var facing: Int = 1 // 1 = right, -1 = left
    private var isDragging = false
    private var lastDragTimestamp: TimeInterval = 0
    private var smoothedDragVx: CGFloat = 0
    private var smoothedDragVy: CGFloat = 0

    // 60Hz active physics timer (runs ONLY during patrol/scamper/falling; 0% CPU when idle!)
    private nonisolated(unsafe) var physicsTimer: Timer?
    private var lastPhysicsTick: TimeInterval = 0
    private nonisolated(unsafe) var patrolScheduleTimer: Timer?
    private nonisolated(unsafe) var landSettleTimer: Timer?
    private nonisolated(unsafe) var autoPeekReturnTimer: Timer?

    // Patrol & Dodge kinematics (smooth trapezoidal ease-in/ease-out)
    private var patrolTargetX: CGFloat = 0
    private var patrolMaxSpeed: CGFloat = 74.0
    private var patrolElapsed: TimeInterval = 0
    private var patrolWillPeekEdge: DockedEdge = .none
    private var lastPushedSpeedRatio: CGFloat = -1.0

    // Gravity drop kinematics
    private var fallVx: CGFloat = 0
    private var fallVy: CGFloat = 0
    private var fallHasBounced = false

    // Playful multi-click dodge tracker (4+ clicks within 2.0s)
    private var recentClickTimestamps: [TimeInterval] = []
    private var lastDodgeAt: TimeInterval = 0

    // Global mouse gaze monitors
    private nonisolated(unsafe) var globalMouseMonitor: Any?
    private nonisolated(unsafe) var localMouseMonitor: Any?
    private var lastPointerPushAt: TimeInterval = 0
    private var lastPointerNX: CGFloat = 0
    private var lastPointerNY: CGFloat = 0
    private var lastIdleMotionPackId: String = ""
    private var lastIdleMotionConfig: PackIdleMotionConfig = .default
    private var lastClipSpeedOverridesPackId: String = ""
    private var lastClipSpeedOverrides: [String: Double] = [:]
    private var lastSignatureClipsPackId: String = ""
    private var lastSignatureClipsOverride: [String]? = nil
    private var lastActiveTasks: [ActiveSessionInfo] = []
    private var lastPendingApprovals: Int = 0
    private var lastCompletedTasks: [CompletedTaskInfo] = []
    private var lastChatModePhase: ChatModePhase = .off
    private var lastSpeechActive: Bool = false
    private var lastQuotaActive: Bool = false

    private let posXKey = "agypet.pet.originX"
    private let posYKey = "agypet.pet.originY"
    private let dockKey = "agypet.pet.dockedEdge"

    var hasLoadedPetMedia: Bool {
        if !isUsingMetal { return true }
        return metalView.hasLoadedManifest
    }

    var onFrameChanged: ((NSRect) -> Void)?
    var onScaleChangedByGesture: ((Double) -> Void)?
    var onInteract: ((String, Int) -> Void)?
    var onVoicePress: ((VoiceHotkeyMode) -> Void)?
    var onVoiceRelease: ((VoiceHotkeyMode) -> Void)?
    var onToggleChatModeRequested: (() -> Void)?
    var onQuickQuotaRequested: (() -> Void)?
    var onQuotaHoverChanged: ((Bool) -> Void)?
    var onPetHoverChanged: ((Bool) -> Void)?
    var onEdgeDockedChanged: ((Bool) -> Void)?
    var onOpenSettingsRequested: (() -> Void)?
    var onStopSpeechRequested: (() -> Void)?
    var onSystemMonitorRequested: (() -> Void)?
    var onOpenMoreMenuRequested: (() -> Void)?
    var onAckTasksRequested: (() -> Void)?
    var onAutonomousThought: ((_ icon: String, _ text: String, _ durationMs: Int) -> Void)?
    var onPackTransitionEvent: ((_ phase: String, _ packId: String, _ switchId: String) -> Void)?
    var onContextMenuRequested: ((NSEvent) -> NSMenu?)?

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: baseCanvasSize, height: baseCanvasSize)
        self.panel = OverlayPanel(contentRect: initialRect)
        self.metalView = NativeMetalPetView(frame: NSRect(origin: .zero, size: initialRect.size))
        super.init()

        metalView.autoresizingMask = [.width, .height]
        panel.contentView = metalView

        wireMetalViewCallbacks()
        restoreSavedPosition()
        syncMouseTrackingForEngine()
    }

    deinit {
        hidePeekTimer?.invalidate()
        edgeDwellTimer?.invalidate()
        physicsTimer?.invalidate()
        patrolScheduleTimer?.invalidate()
        landSettleTimer?.invalidate()
        autoPeekReturnTimer?.invalidate()
        if let gm = globalMouseMonitor {
            NSEvent.removeMonitor(gm)
        }
        if let lm = localMouseMonitor {
            NSEvent.removeMonitor(lm)
        }
    }

    func stopMouseTracking() {
        stopAllPhysicsAndTimers()
        metalView.shutdown()
        if let gm = globalMouseMonitor {
            NSEvent.removeMonitor(gm)
            globalMouseMonitor = nil
        }
        if let lm = localMouseMonitor {
            NSEvent.removeMonitor(lm)
            localMouseMonitor = nil
        }
    }

    private func stopAllPhysicsAndTimers() {
        hidePeekTimer?.invalidate()
        hidePeekTimer = nil
        edgeDwellTimer?.invalidate()
        edgeDwellTimer = nil
        pendingDockEdge = .none
        physicsTimer?.invalidate()
        physicsTimer = nil
        patrolScheduleTimer?.invalidate()
        patrolScheduleTimer = nil
        landSettleTimer?.invalidate()
        landSettleTimer = nil
        autoPeekReturnTimer?.invalidate()
        autoPeekReturnTimer = nil
    }

    private func syncMouseTrackingForEngine() {
        if activeEngine == "video" {
            if let gm = globalMouseMonitor { NSEvent.removeMonitor(gm); globalMouseMonitor = nil }
            if let lm = localMouseMonitor { NSEvent.removeMonitor(lm); localMouseMonitor = nil }
            return
        }
        if globalMouseMonitor == nil {
            globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.pushGlobalMouseGaze()
                }
            }
        }
        if localMouseMonitor == nil {
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.pushGlobalMouseGaze()
                }
                return event
            }
        }
    }

    private func pushGlobalMouseGaze() {
        // Video engine uses pre-rendered 24fps MP4s and does not use eye gaze — skip 30Hz JS IPC completely!
        guard isVisible, !isUsingMetal, isWebLoaded, activeEngine != "video" else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPointerPushAt >= 0.05 else { return } // ~20Hz throttle for VRM/Live2D/sprite

        let mouseLoc = NSEvent.mouseLocation
        let frame = panel.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        let radius = max(360.0, frame.width * 2.2)

        let nx = max(-1.0, min(1.0, (mouseLoc.x - center.x) / radius))
        let ny = max(-1.0, min(1.0, (center.y - mouseLoc.y) / radius))

        if abs(nx - lastPointerNX) < 0.008 && abs(ny - lastPointerNY) < 0.008 {
            return
        }
        lastPointerPushAt = now
        lastPointerNX = nx
        lastPointerNY = ny
        evalJS("window.agyPet && window.agyPet.setPointer(\(String(format: "%.3f", nx)), \(String(format: "%.3f", ny)))")
    }

    private func wireMetalViewCallbacks() {
        metalView.onContextMenuRequested = { [weak self] event in
            return self?.onContextMenuRequested?(event)
        }
        metalView.onDragBegan = { [weak self] in self?.handleDragBegan() }
        metalView.onDragMoved = { [weak self] origin in self?.handleDragMoved(origin) }
        metalView.onDragEnded = { [weak self] in self?.handleDragEnded() }
        metalView.onCommandScrollZoom = { [weak self] delta in self?.handleCommandScrollZoom(delta) }
        metalView.onHoverChanged = { [weak self] hovering in self?.handleHoverChanged(hovering) }

        metalView.onInteract = { [weak self] action, count in
            self?.recordInteractionClick()
            self?.onInteract?(action, count)
        }
        metalView.onVoicePress = { [weak self] mode in self?.onVoicePress?(mode) }
        metalView.onVoiceRelease = { [weak self] mode in self?.onVoiceRelease?(mode) }
        metalView.onToggleChatModeRequested = { [weak self] in self?.onToggleChatModeRequested?() }
        metalView.onQuickQuotaRequested = { [weak self] in self?.onQuickQuotaRequested?() }
        metalView.onQuotaHoverChanged = { [weak self] hovering in
            guard let self = self else { return }
            if self.isHoveringQuotaButton != hovering {
                self.isHoveringQuotaButton = hovering
                self.onQuotaHoverChanged?(hovering)
            }
        }
        metalView.onOpenSettingsRequested = { [weak self] in self?.onOpenSettingsRequested?() }
        metalView.onStopSpeechRequested = { [weak self] in self?.onStopSpeechRequested?() }
        metalView.onSystemMonitorRequested = { [weak self] in self?.onSystemMonitorRequested?() }
        metalView.onOpenMoreMenuRequested = { [weak self] in self?.onOpenMoreMenuRequested?() }
        metalView.onAckTasksRequested = { [weak self] in self?.onAckTasksRequested?() }
        metalView.onAutonomousThought = { [weak self] icon, text, dur in
            self?.onAutonomousThought?(icon, text, dur)
        }
        metalView.onPackTransitionEvent = { [weak self] phase, eventPackId, switchId in
            self?.onPackTransitionEvent?(phase, eventPackId, switchId)
        }
        metalView.onPackLoaded = { [weak self] _, engine, archetype, offsetY in
            guard let self = self else { return }
            self.isMetalLoaded = true
            self.activeEngine = engine
            self.archetype = archetype
            self.bubbleOffsetY = offsetY
            self.syncMouseTrackingForEngine()
            self.onFrameChanged?(self.panel.frame)
            self.scheduleNextPatrol(delayRange: 4.5...9.0)
        }
        metalView.onRequiresWebFallback = { [weak self] packId, baseURL in
            self?.switchToWebFallback(packId: packId, baseURL: baseURL)
        }
    }

    private func switchToWebFallback(packId: String, baseURL: String) {
        self.packId = packId
        self.lastDaemonBaseURL = baseURL
        isUsingMetal = false
        metalView.setRenderPaused(true)

        if webView == nil {
            let size = panel.contentView?.bounds.size ?? panel.frame.size
            let wv = PetInteractiveWebView(frame: NSRect(origin: .zero, size: size)) { [weak self] name, body in
                Task { @MainActor [weak self] in
                    self?.handleJSMessage(name: name, body: body)
                }
            }
            wv.autoresizingMask = [.width, .height]
            wv.navigationDelegate = self
            wireWebViewCallbacks(wv)
            self.webView = wv
            self.isWebLoaded = false
            self.pendingJS.removeAll()
            panel.contentView = wv
            loadHTML()
        } else if let wv = webView {
            wv.frame = NSRect(origin: .zero, size: panel.frame.size)
            panel.contentView = wv
            if isWebLoaded {
                if let payload = JSONBridge.dictToJSONString(["packId": packId, "baseUrl": baseURL]) {
                    evalJS("window.agyPet && window.agyPet.loadPack(\(payload))")
                }
            }
        }
    }

    private func switchToMetalIfNeeded() {
        guard !isUsingMetal else { return }
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.loadHTMLString("", baseURL: nil)
            webView = nil
        }
        isWebLoaded = false
        pendingJS.removeAll()
        isUsingMetal = true
        metalView.frame = NSRect(origin: .zero, size: panel.frame.size)
        panel.contentView = metalView
        metalView.setRenderPaused(!isVisible)

        // Sync cached state into NativeMetalPetView
        metalView.setSceneOptions(sceneBackground: sceneBackgroundEnabled, autonomousLife: autonomousLifeEnabled)
        metalView.setChatterLevel(chatterLevel)
        metalView.setPackMeta(selfName: packSelfName, idleThoughts: packIdleThoughts)
        metalView.setIdleMotionConfig(lastIdleMotionConfig, packId: lastIdleMotionPackId.isEmpty ? packId : lastIdleMotionPackId, announce: false)
        metalView.setSystemState(lastSystemMetrics, enabled: lastSystemMonitorEnabled, topPillMode: lastTopPillMode, manualMood: lastManualMood)
        metalView.setFxLevel(lastFxLevel)
        metalView.setMotionSpeed(lastMotionSpeed)
        metalView.setClipSpeedOverrides(lastClipSpeedOverrides, packId: lastClipSpeedOverridesPackId.isEmpty ? packId : lastClipSpeedOverridesPackId)
        metalView.setSignatureClipsOverride(lastSignatureClipsOverride, packId: lastSignatureClipsPackId.isEmpty ? packId : lastSignatureClipsPackId)
        metalView.setTasksState(active: lastActiveTasks, pendingApprovals: lastPendingApprovals, completed: lastCompletedTasks)
        metalView.setEdgeDocked(dockedEdge != .none, edge: dockedEdge, peekingHidden: isPeekingHidden)
        metalView.setChatMode(lastChatModePhase)
        metalView.setSpeechActive(lastSpeechActive)
        metalView.setQuotaButtonActive(lastQuotaActive)
        metalView.setState(currentState)
    }

    private func handleDragBegan() {
        stopActivePhysics()
        patrolScheduleTimer?.invalidate()
        landSettleTimer?.invalidate()
        autoPeekReturnTimer?.invalidate()
        hidePeekTimer?.invalidate()
        cancelPendingEdgeDwell()
        let wasDocked = (dockedEdge != .none)
        isPeekingHidden = false
        dockedEdge = .none
        isDragging = true
        lastDragTimestamp = ProcessInfo.processInfo.systemUptime
        smoothedDragVx = 0
        smoothedDragVy = 0
        if isUsingMetal {
            if wasDocked {
                metalView.setEdgeDocked(false, edge: .none, peekingHidden: false)
            }
        } else {
            evalJS("window.agyPet && window.agyPet.setDragging(true)")
            evalJS("window.agyPet && window.agyPet.setPeekSide('none')")
            evalJS("window.agyPet && window.agyPet.setPeeking(false)")
        }
        if wasDocked {
            onEdgeDockedChanged?(false)
        }
        setBehavior(.dragged, facing: facing)
    }

    private func handleDragMoved(_ proposedOrigin: NSPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = max(0.004, min(0.1, now - lastDragTimestamp))
        let prevOrigin = panel.frame.origin
        let clamped = clampOriginForDrag(proposedOrigin)
        let dx = clamped.x - prevOrigin.x
        let dy = clamped.y - prevOrigin.y

        let instVx = dx / CGFloat(dt)
        let instVy = dy / CGFloat(dt)
        smoothedDragVx = smoothedDragVx * 0.65 + instVx * 0.35
        smoothedDragVy = smoothedDragVy * 0.65 + instVy * 0.35
        lastDragTimestamp = now

        if abs(smoothedDragVx) > 220 {
            facing = smoothedDragVx >= 0 ? 1 : -1
        }

        panel.setFrameOrigin(clamped)
        updateEdgeDwellDuringDrag(for: panel.frame)
        if !isUsingMetal {
            evalJS("window.agyPet && window.agyPet.setDragVelocity(\(String(format: "%.1f", smoothedDragVx)))")
            evalJS("window.agyPet && window.agyPet.onDragDelta(\(String(format: "%.2f", dx)), \(String(format: "%.2f", -dy)))")
        }
        onFrameChanged?(panel.frame)
    }

    private func handleDragEnded() {
        isDragging = false
        if !isUsingMetal {
            evalJS("window.agyPet && window.agyPet.setDragging(false)")
            evalJS("window.agyPet && window.agyPet.setDragVelocity(0)")
        }

        // Releasing before holding at the edge for 2.0s never enters edge-dock mode:
        // cancel the dwell guide and place the full character cleanly flush inside screen bounds.
        cancelPendingEdgeDwell()

        let frame = panel.frame
        if let screen = screenContaining(frame: frame) ?? NSScreen.main {
            let vf = screen.visibleFrame
            let clampedX = min(max(frame.origin.x, vf.minX), vf.maxX - frame.width)
            let clampedY = min(max(frame.origin.y, vf.minY), vf.maxY - frame.height)
            if abs(clampedX - frame.origin.x) > 0.5 || abs(clampedY - frame.origin.y) > 0.5 {
                panel.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
            }

            // Gravity drop if released above the bottom edge when patrol/physics is enabled
            let updatedFrame = panel.frame
            if patrolEnabled && updatedFrame.minY > vf.minY + 10.0 {
                let throwVx = max(-900, min(900, smoothedDragVx * 0.45))
                let throwVy = max(-400, min(420, smoothedDragVy * 0.25))
                startGravityDrop(vx: throwVx, vy: throwVy)
                return
            }
            if abs(updatedFrame.minY - vf.minY) <= 10.0 && updatedFrame.minY != vf.minY {
                panel.setFrameOrigin(NSPoint(x: updatedFrame.origin.x, y: vf.minY))
            }
        }

        setBehavior(.none, facing: facing)
        savePosition()
        onFrameChanged?(panel.frame)
        if isUsingMetal {
            metalView.syncHoverWithCurrentPointer()
        }
        scheduleNextPatrol()
    }

    private func handleCommandScrollZoom(_ delta: CGFloat) {
        let next = ScalePreset.clamp(scale + Double(delta))
        guard abs(next - scale) >= 0.01 else { return }
        setScale(next, notifyGesture: true)
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovering = hovering
        onPetHoverChanged?(hovering)
        if !isUsingMetal {
            evalJS("window.agyPet && window.agyPet.setHover(\(hovering ? "true" : "false"))")
        }
        if hovering {
            hidePeekTimer?.invalidate()
            autoPeekReturnTimer?.invalidate()
            if behavior == .patrol {
                pausePatrol()
            }
            if isPeekingHidden {
                revealFromEdge()
            }
        } else {
            if isHoveringQuotaButton {
                isHoveringQuotaButton = false
                onQuotaHoverChanged?(false)
            }
            if dockedEdge != .none {
                scheduleEdgePeekIfDocked()
            } else {
                scheduleNextPatrol()
            }
        }
    }

    private func wireWebViewCallbacks(_ wv: PetInteractiveWebView) {
        wv.onContextMenuRequested = { [weak self] event in
            return self?.onContextMenuRequested?(event)
        }
        wv.onDragBegan = { [weak self] in self?.handleDragBegan() }
        wv.onDragMoved = { [weak self] origin in self?.handleDragMoved(origin) }
        wv.onDragEnded = { [weak self] in self?.handleDragEnded() }
        wv.onCommandScrollZoom = { [weak self] delta in self?.handleCommandScrollZoom(delta) }
        wv.onHoverChanged = { [weak self] hovering in self?.handleHoverChanged(hovering) }
        wv.onPointerMoved = { [weak self] nx, ny in
            guard let self = self, !self.isUsingMetal else { return }
            self.evalJS("window.agyPet && window.agyPet.setPointer(\(String(format: "%.3f", nx)), \(String(format: "%.3f", ny)))")
        }
    }

    private func loadHTML() {
        if let url = WebResources.url(forPage: "pet.html"), let wv = webView {
            wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    // MARK: - Behavior Bridge

    private func setBehavior(_ next: ShimejiBehavior, facing newFacing: Int) {
        self.behavior = next
        self.facing = newFacing >= 0 ? 1 : -1
        if isUsingMetal {
            metalView.setBehavior(next, facing: self.facing)
        } else {
            evalJS("window.agyPet && window.agyPet.setBehavior('\(next.rawValue)', \(self.facing))")
        }
    }

    private func stopActivePhysics() {
        physicsTimer?.invalidate()
        physicsTimer = nil
    }

    // MARK: - Shimeji Autonomous Bottom-Edge Patrol

    func setPatrolEnabled(_ enabled: Bool) {
        self.patrolEnabled = enabled
        if !enabled {
            patrolScheduleTimer?.invalidate()
            patrolScheduleTimer = nil
            autoPeekReturnTimer?.invalidate()
            autoPeekReturnTimer = nil
            if behavior == .patrol {
                pausePatrol()
            }
        } else {
            scheduleNextPatrol()
        }
    }

    private func canStartPatrol() -> Bool {
        return patrolEnabled
            && isVisible
            && isRendererReady
            && currentState == .idle
            && !isHovering
            && !isDragging
            && !isPeekingHidden
            && !isShowcaseActive
            && !isChatModeActive
            && dockedEdge == .none
            && pendingDockEdge == .none
            && behavior == .none
    }

    private func scheduleNextPatrol(delayRange: ClosedRange<Double> = 7.0...16.0) {
        patrolScheduleTimer?.invalidate()
        patrolScheduleTimer = nil
        guard canStartPatrol() else { return }
        let wait = Double.random(in: delayRange)
        patrolScheduleTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.beginAutonomousPatrol()
            }
        }
    }

    private func archetypePatrolSpeed() -> CGFloat {
        switch archetype {
        case "ojou": return 64.0   // Graceful catwalk glide
        case "genki": return 104.0 // Energetic cartoon skip/jog
        default: return 74.0       // Adorable mochi waddle
        }
    }

    private func archetypeBounceFactor() -> CGFloat {
        switch archetype {
        case "ojou": return 0.18   // Graceful subtle settle
        case "genki": return 0.42  // Lively boing!
        default: return 0.32       // Soft mochi cushion
        }
    }

    private func pushPatrolSpeedRatio(_ ratio: CGFloat, force: Bool = false) {
        guard !isUsingMetal else { return }
        let clamped = max(0.0, min(1.5, ratio))
        if !force && abs(clamped - lastPushedSpeedRatio) < 0.04 { return }
        lastPushedSpeedRatio = clamped
        evalJS("window.agyPet && window.agyPet.setPatrolSpeed(\(String(format: "%.3f", clamped)))")
    }

    private func beginAutonomousPatrol() {
        guard canStartPatrol() else { return }
        let frame = panel.frame
        guard let screen = screenContaining(frame: frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let minX = vf.minX + 12.0
        let maxX = max(minX, vf.maxX - frame.width - 12.0)
        guard maxX - minX > 80.0 else { return }

        // 18% chance to stroll to a screen edge and peek briefly!
        let doEdgePeek = Double.random(in: 0...1) < 0.18
        if doEdgePeek {
            let goLeft = Bool.random()
            patrolWillPeekEdge = goLeft ? .left : .right
            patrolTargetX = goLeft ? vf.minX : (vf.maxX - frame.width)
        } else {
            patrolWillPeekEdge = .none
            var candidate = CGFloat.random(in: minX...maxX)
            if abs(candidate - frame.minX) < 110.0 {
                let leftRoom = frame.minX - minX
                let rightRoom = maxX - frame.minX
                candidate = rightRoom >= leftRoom
                    ? min(maxX, frame.minX + CGFloat.random(in: 120...260))
                    : max(minX, frame.minX - CGFloat.random(in: 120...260))
            }
            patrolTargetX = candidate
        }

        startWalkLoop(targetX: patrolTargetX, speed: archetypePatrolSpeed(), willPeekEdge: patrolWillPeekEdge)
    }

    private func startWalkLoop(targetX: CGFloat, speed: CGFloat, willPeekEdge: DockedEdge) {
        stopActivePhysics()
        patrolScheduleTimer?.invalidate()
        landSettleTimer?.invalidate()
        autoPeekReturnTimer?.invalidate()

        let frame = panel.frame
        patrolTargetX = targetX
        patrolMaxSpeed = max(30.0, speed)
        patrolElapsed = 0
        patrolWillPeekEdge = willPeekEdge
        lastPushedSpeedRatio = -1.0
        let dir = targetX >= frame.minX ? 1 : -1
        setBehavior(.patrol, facing: dir)
        pushPatrolSpeedRatio(0.08, force: true)
        lastPhysicsTick = ProcessInfo.processInfo.systemUptime

        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepWalkPhysics()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        physicsTimer = timer
    }

    private func stepWalkPhysics() {
        guard behavior == .patrol, !isDragging else {
            stopActivePhysics()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = CGFloat(max(0.001, min(0.05, now - lastPhysicsTick)))
        lastPhysicsTick = now
        patrolElapsed += TimeInterval(dt)

        let frame = panel.frame
        guard let screen = screenContaining(frame: frame) ?? NSScreen.main else {
            pausePatrol()
            return
        }
        let vf = screen.visibleFrame
        let dx = patrolTargetX - frame.origin.x
        let remDist = abs(dx)

        // Smootherstep trapezoidal velocity profile: soft ease-in (0.42s) & gentle ease-out to near-stop
        let easeInT = CGFloat(min(1.0, patrolElapsed / 0.42))
        let easeInFactor = easeInT * easeInT * easeInT * (easeInT * (easeInT * 6.0 - 15.0) + 10.0)
        let decelDist = max(32.0, patrolMaxSpeed * 0.58)
        let easeOutT = min(1.0, remDist / decelDist)
        let easeOutFactor = easeOutT * easeOutT * easeOutT * (easeOutT * (easeOutT * 6.0 - 15.0) + 10.0)

        let speedFactor = max(0.06, min(easeInFactor, easeOutFactor))
        let currentSpeed = patrolMaxSpeed * speedFactor
        let step = currentSpeed * dt
        pushPatrolSpeedRatio(speedFactor)

        // Gently settle Y onto bottom edge while walking
        var nextY = frame.origin.y
        if abs(nextY - vf.minY) > 1.0 {
            nextY += (vf.minY - nextY) * min(1.0, dt * 8.0)
        } else {
            nextY = vf.minY
        }

        if remDist <= step + 1.0 {
            panel.setFrameOrigin(NSPoint(x: patrolTargetX, y: vf.minY))
            stopActivePhysics()
            pushPatrolSpeedRatio(0.0, force: true)
            savePosition()
            onFrameChanged?(panel.frame)

            if patrolWillPeekEdge != .none {
                let edge = patrolWillPeekEdge
                patrolWillPeekEdge = .none
                enterBriefAutonomousPeek(edge: edge)
            } else {
                setBehavior(.none, facing: facing)
                scheduleNextPatrol()
            }
            return
        }

        let dir: CGFloat = dx >= 0 ? 1.0 : -1.0
        let nextX = frame.origin.x + dir * step
        panel.setFrameOrigin(NSPoint(x: nextX, y: nextY))
        onFrameChanged?(panel.frame)
    }

    private func pausePatrol() {
        stopActivePhysics()
        patrolWillPeekEdge = .none
        if behavior == .patrol {
            pushPatrolSpeedRatio(0.0, force: true)
            setBehavior(.none, facing: facing)
            savePosition()
        }
    }

    // MARK: - Gravity Drop & Elastic Bounce Landing

    private func startGravityDrop(vx: CGFloat, vy: CGFloat) {
        stopActivePhysics()
        patrolScheduleTimer?.invalidate()
        landSettleTimer?.invalidate()

        fallVx = vx
        fallVy = vy
        fallHasBounced = false
        setBehavior(.falling, facing: facing)
        lastPhysicsTick = ProcessInfo.processInfo.systemUptime

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepGravityPhysics()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        physicsTimer = timer
    }

    private func stepGravityPhysics() {
        guard behavior == .falling, !isDragging else {
            stopActivePhysics()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = CGFloat(max(0.001, min(0.04, now - lastPhysicsTick)))
        lastPhysicsTick = now

        let frame = panel.frame
        guard let screen = screenContaining(frame: frame) ?? NSScreen.main else {
            stopActivePhysics()
            setBehavior(.none, facing: facing)
            return
        }
        let vf = screen.visibleFrame

        // Gravity acceleration (2200 pt/s^2) + horizontal air damping
        fallVy -= 2200.0 * dt
        fallVx *= CGFloat(pow(0.35, Double(dt)))

        var nextX = frame.origin.x + fallVx * dt
        var nextY = frame.origin.y + fallVy * dt

        // Keep cleanly inside horizontal screen bounds (soft wall bounce)
        if nextX < vf.minX {
            nextX = vf.minX
            fallVx = abs(fallVx) * 0.45
            facing = 1
        } else if nextX > vf.maxX - frame.width {
            nextX = vf.maxX - frame.width
            fallVx = -abs(fallVx) * 0.45
            facing = -1
        }
        nextY = min(nextY, vf.maxY - frame.height)

        // Check bottom-edge touchdown
        if nextY <= vf.minY {
            nextY = vf.minY
            panel.setFrameOrigin(NSPoint(x: nextX, y: nextY))
            onFrameChanged?(panel.frame)

            if !fallHasBounced && abs(fallVy) > 320.0 {
                // Archetype-tuned elastic bounce on drop! (ojou 0.18 / moe 0.32 / genki 0.42)
                fallHasBounced = true
                fallVy = abs(fallVy) * archetypeBounceFactor()
                fallVx *= 0.5
                evalJS("window.agyPet && window.agyPet.setBehavior('landed', \(facing))")
                return
            }

            stopActivePhysics()
            setBehavior(.landed, facing: facing)
            savePosition()

            landSettleTimer?.invalidate()
            landSettleTimer = Timer.scheduledTimer(withTimeInterval: 0.34, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self, self.behavior == .landed else { return }
                    self.setBehavior(.none, facing: self.facing)
                    self.scheduleNextPatrol()
                }
            }
            return
        }

        panel.setFrameOrigin(NSPoint(x: nextX, y: nextY))
        onFrameChanged?(panel.frame)
    }

    // MARK: - Playful Multi-Click Dodge (4+ clicks within 2s)

    private func recordInteractionClick() {
        if isPeekingHidden {
            revealFromEdge()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        recentClickTimestamps = recentClickTimestamps.filter { now - $0 <= 2.0 }
        recentClickTimestamps.append(now)

        guard patrolEnabled,
              recentClickTimestamps.count >= 4,
              now - lastDodgeAt > 3.5,
              !isDragging,
              behavior != .falling else {
            return
        }
        recentClickTimestamps.removeAll()
        lastDodgeAt = now
        triggerPlayfulDodgeScamper()
    }

    private func triggerPlayfulDodgeScamper() {
        let frame = panel.frame
        guard let screen = screenContaining(frame: frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let minX = vf.minX + 12.0
        let maxX = max(minX, vf.maxX - frame.width - 12.0)

        let dodgeDist: CGFloat = 140.0
        let canGoLeft = (frame.origin.x - dodgeDist) >= minX
        let canGoRight = (frame.origin.x + dodgeDist) <= maxX
        let targetX: CGFloat
        if canGoLeft && canGoRight {
            targetX = Bool.random() ? (frame.origin.x - dodgeDist) : (frame.origin.x + dodgeDist)
        } else if canGoLeft {
            targetX = max(minX, frame.origin.x - dodgeDist)
        } else {
            targetX = min(maxX, frame.origin.x + dodgeDist)
        }

        triggerBurstEffect("jealous")
        startWalkLoop(targetX: targetX, speed: 185.0, willPeekEdge: .none)
    }

    // MARK: - Visibility & Sizing

    func show() {
        isManuallyHidden = false
        updatePanelVisibility()
    }

    func setManuallyHidden(_ hidden: Bool) {
        isManuallyHidden = hidden
        updatePanelVisibility()
    }

    func setAutoHidden(_ hidden: Bool) {
        isAutoHidden = hidden
        updatePanelVisibility()
    }

    var isVisible: Bool {
        !isManuallyHidden && !isAutoHidden
    }

    private func updatePanelVisibility() {
        if isVisible {
            if isUsingMetal { metalView.setRenderPaused(false) }
            panel.orderFrontRegardless()
            onFrameChanged?(panel.frame)
            if isUsingMetal {
                metalView.syncHoverWithCurrentPointer()
            }
            scheduleNextPatrol()
        } else {
            pausePatrol()
            patrolScheduleTimer?.invalidate()
            if isUsingMetal { metalView.setRenderPaused(true) }
            panel.orderOut(nil)
        }
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        panel.applyAntiScreenshare(enabled)
    }

    func setScale(_ newScale: Double, notifyGesture: Bool = false, force: Bool = false) {
        let clamped = ScalePreset.clamp(newScale)
        let oldFrame = panel.frame
        let scaleUnchanged = abs(clamped - self.scale) < 0.0001
        self.scale = clamped

        let side = (baseCanvasSize * CGFloat(clamped)).rounded()
        let newOriginX = (oldFrame.midX - side / 2.0).rounded()
        let newOriginY = oldFrame.minY.rounded()
        var newFrame = NSRect(x: newOriginX, y: newOriginY, width: side, height: side)

        if let screen = screenContaining(frame: oldFrame) ?? NSScreen.main {
            let vf = screen.visibleFrame
            if dockedEdge == .left {
                newFrame.origin.x = isPeekingHidden ? vf.minX - side * 0.44 : vf.minX
            } else if dockedEdge == .right {
                newFrame.origin.x = isPeekingHidden ? vf.maxX - side * 0.56 : vf.maxX - side
            } else {
                newFrame.origin.x = min(max(newFrame.origin.x, vf.minX), vf.maxX - side)
            }
            newFrame.origin.y = min(max(newFrame.origin.y, vf.minY), vf.maxY - side)
        }

        let frameChanged = abs(newFrame.origin.x - oldFrame.origin.x) > 0.5
            || abs(newFrame.origin.y - oldFrame.origin.y) > 0.5
            || abs(newFrame.size.width - oldFrame.size.width) > 0.5
            || abs(newFrame.size.height - oldFrame.size.height) > 0.5

        if !force && scaleUnchanged && !frameChanged {
            return
        }

        if frameChanged {
            panel.setFrame(newFrame, display: true)
        }
        if force || !scaleUnchanged {
            evalJS("window.agyPet && window.agyPet.setScale(\(clamped))")
        }
        if frameChanged || force {
            onFrameChanged?(panel.frame)
        }

        if notifyGesture {
            onScaleChangedByGesture?(clamped)
        }
    }

    func setPack(packId: String, archetype: String? = nil, daemonBaseURL: String = "http://127.0.0.1:17388") {
        self.packId = packId
        self.lastDaemonBaseURL = daemonBaseURL
        if let arch = archetype, !arch.isEmpty {
            self.archetype = arch.lowercased()
        } else {
            switch packId {
            case "dafeiyu", "gemini-chan": self.archetype = "moe"
            case "doubao-hanpi": self.archetype = "genki"
            default: self.archetype = "ojou"
            }
        }
        switchToMetalIfNeeded()
        metalView.loadPack(packId: packId, baseURL: daemonBaseURL)
    }

    func switchPackWithTransition(
        packId: String,
        archetype: String? = nil,
        daemonBaseURL: String = "http://127.0.0.1:17388",
        switchId: String,
        exitCandidates: [String],
        enterCandidates: [String],
        exitLabel: String,
        enterLabel: String,
        exitHoldMs: Int = 1150
    ) {
        self.packId = packId
        self.lastDaemonBaseURL = daemonBaseURL
        if let arch = archetype, !arch.isEmpty {
            self.archetype = arch.lowercased()
        } else {
            switch packId {
            case "dafeiyu", "gemini-chan": self.archetype = "moe"
            case "doubao-hanpi": self.archetype = "genki"
            default: self.archetype = "ojou"
            }
        }
        pausePatrol()
        patrolScheduleTimer?.invalidate()
        patrolScheduleTimer = nil

        if !isUsingMetal {
            switchToMetalIfNeeded()
        }

        guard isMetalLoaded else {
            setPack(packId: packId, archetype: archetype, daemonBaseURL: daemonBaseURL)
            onPackTransitionEvent?("entered", packId, switchId)
            onPackTransitionEvent?("finished", packId, switchId)
            return
        }

        metalView.switchPackWithTransition(
            packId: packId,
            baseURL: daemonBaseURL,
            switchId: switchId,
            exitCandidates: exitCandidates,
            enterCandidates: enterCandidates,
            exitLabel: exitLabel,
            enterLabel: enterLabel,
            exitHoldMs: exitHoldMs
        )
    }

    func resumePatrolAfterTransition() {
        scheduleNextPatrol()
    }

    func setState(_ state: PetState, emotion: String? = nil) {
        let prevState = self.currentState
        self.currentState = state
        if isUsingMetal {
            metalView.setState(state)
        } else {
            var dict: [String: Any] = ["state": state.rawValue]
            if let emotion = emotion {
                dict["emotion"] = emotion
            }
            if let payload = JSONBridge.dictToJSONString(dict) {
                evalJS("window.agyPet && window.agyPet.setState(\(payload))")
            }
        }

        if state != prevState {
            if state != .idle {
                if behavior == .patrol {
                    pausePatrol()
                }
                patrolScheduleTimer?.invalidate()
            } else {
                scheduleNextPatrol()
            }
        }

        let keepVisible = isShowcaseActive || isChatModeActive || state == .approval
        setBusyKeepingVisible(keepVisible)
    }

    func setShowcaseActive(_ active: Bool) {
        guard isShowcaseActive != active else { return }
        isShowcaseActive = active
        if isUsingMetal {
            metalView.setShowcase(active)
        } else {
            evalJS("window.agyPet && window.agyPet.setShowcase(\(active ? "true" : "false"))")
        }
        if active {
            pausePatrol()
            patrolScheduleTimer?.invalidate()
        } else {
            scheduleNextPatrol()
        }
        let keepVisible = isShowcaseActive || isChatModeActive || currentState == .approval
        setBusyKeepingVisible(keepVisible)
    }

    func setChatModeState(_ phase: ChatModePhase) {
        let active = (phase != .off)
        isChatModeActive = active
        lastChatModePhase = phase
        if isUsingMetal {
            metalView.setChatMode(phase)
        } else if let json = JSONBridge.dictToJSONString([
            "active": active,
            "phase": phase.rawValue
        ]) {
            evalJS("window.agyPet && window.agyPet.setChatMode(\(json))")
        }
        if active {
            pausePatrol()
            patrolScheduleTimer?.invalidate()
        } else {
            scheduleNextPatrol()
        }
        let keepVisible = isShowcaseActive || isChatModeActive || currentState == .approval
        setBusyKeepingVisible(keepVisible)
    }

    func setSpeakingAmplitude(_ amplitude: Double) {
        guard !isUsingMetal else { return }
        let clamped = max(0.0, min(1.0, amplitude))
        evalJS("window.agyPet && window.agyPet.setAmplitude(\(String(format: "%.3f", clamped)))")
    }

    func triggerBurstEffect(_ kind: String) {
        if isUsingMetal {
            metalView.triggerBurstEffect(kind)
        } else if let payload = JSONBridge.dictToJSONString(["kind": kind]) {
            evalJS("window.agyPet && window.agyPet.triggerEffect(\(payload))")
        }
    }

    func setSceneOptions(sceneBackground: Bool, autonomousLife: Bool) {
        self.sceneBackgroundEnabled = sceneBackground
        self.autonomousLifeEnabled = autonomousLife
        if isUsingMetal {
            metalView.setSceneOptions(sceneBackground: sceneBackground, autonomousLife: autonomousLife)
        } else if let payload = JSONBridge.dictToJSONString([
            "sceneBackground": sceneBackground,
            "autonomousLife": autonomousLife
        ]) {
            evalJS("window.agyPet && window.agyPet.setSceneOptions(\(payload))")
        }
    }

    func setChatterLevel(_ level: String) {
        let normalized = AppConfig.normalizeChatterLevel(level)
        self.chatterLevel = normalized
        if isUsingMetal {
            metalView.setChatterLevel(normalized)
        } else if let payload = JSONBridge.dictToJSONString(["chatterLevel": normalized]) {
            evalJS("window.agyPet && window.agyPet.setChatterLevel(\(payload))")
        }
    }

    func setPackMeta(selfName: String, idleThoughts: [PackIdleThought]?) {
        let trimmed = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            self.packSelfName = trimmed
        }
        if let thoughts = idleThoughts {
            self.packIdleThoughts = thoughts
        }
        if isUsingMetal {
            metalView.setPackMeta(selfName: self.packSelfName, idleThoughts: self.packIdleThoughts)
            return
        }
        var dict: [String: Any] = ["selfName": self.packSelfName]
        if let data = try? JSONBridge.encoder.encode(self.packIdleThoughts),
           let arr = try? JSONSerialization.jsonObject(with: data) {
            dict["idleThoughts"] = arr
        }
        if let payload = JSONBridge.dictToJSONString(dict) {
            evalJS("window.agyPet && window.agyPet.setPackMeta(\(payload))")
        }
    }

    func cycleNextDailyScene() {
        if isUsingMetal {
            metalView.cycleNextDailyScene()
        } else {
            evalJS("window.agyPet && window.agyPet.nextScene()")
        }
    }

    func setQuotaButtonActive(_ active: Bool) {
        lastQuotaActive = active
        if isUsingMetal {
            metalView.setQuotaButtonActive(active)
        } else {
            evalJS("window.agyPet && window.agyPet.setQuotaActive(\(active ? "true" : "false"))")
        }
    }

    func setSpeechActive(_ active: Bool) {
        lastSpeechActive = active
        if isUsingMetal {
            metalView.setSpeechActive(active)
        } else {
            evalJS("window.agyPet && window.agyPet.setSpeechActive(\(active ? "true" : "false"))")
        }
    }

    func setSystemState(_ metrics: SystemMetrics, enabled: Bool, topPillMode: String? = nil, manualMood: String? = nil) {
        self.lastSystemMetrics = metrics
        self.lastSystemMonitorEnabled = enabled
        if let mode = topPillMode, !mode.isEmpty {
            self.lastTopPillMode = mode
        }
        if let mm = manualMood {
            self.lastManualMood = mm
        }
        if isUsingMetal {
            metalView.setSystemState(metrics, enabled: enabled, topPillMode: self.lastTopPillMode, manualMood: self.lastManualMood)
            return
        }
        if let data = try? JSONBridge.encoder.encode(metrics),
           let metricsObj = try? JSONSerialization.jsonObject(with: data),
           let payload = JSONBridge.dictToJSONString([
               "enabled": enabled,
               "topPillMode": self.lastTopPillMode,
               "manualMood": self.lastManualMood,
               "metrics": metricsObj
           ]) {
            evalJS("window.agyPet && window.agyPet.setSystemState(\(payload))")
        }
        setPeripherals(
            headphones: metrics.headphonesConnected,
            externalDisplay: metrics.externalDisplayConnected
        )
    }

    func setFxLevel(_ level: String) {
        let normalized = AppConfig.normalizeFxLevel(level)
        self.lastFxLevel = normalized
        if isUsingMetal {
            metalView.setFxLevel(normalized)
        } else if let payload = JSONBridge.dictToJSONString(["fxLevel": normalized]) {
            evalJS("window.agyPet && window.agyPet.setFxLevel(\(payload))")
        }
    }

    func setMotionSpeed(_ speed: String) {
        let normalized = AppConfig.normalizeMotionSpeed(speed)
        self.lastMotionSpeed = normalized
        if isUsingMetal {
            metalView.setMotionSpeed(normalized)
        }
    }

    func setClipSpeedOverrides(_ overrides: [String: Double], packId: String) {
        self.lastClipSpeedOverridesPackId = packId
        self.lastClipSpeedOverrides = overrides
        if isUsingMetal {
            metalView.setClipSpeedOverrides(overrides, packId: packId)
        }
    }

    func setSignatureClipsOverride(_ clips: [String]?, packId: String) {
        self.lastSignatureClipsPackId = packId
        self.lastSignatureClipsOverride = clips
        if isUsingMetal {
            metalView.setSignatureClipsOverride(clips, packId: packId)
        }
    }

    func setTasksState(active: [ActiveSessionInfo], pendingApprovals: Int = 0, completed: [CompletedTaskInfo]) {
        self.lastActiveTasks = active
        self.lastPendingApprovals = pendingApprovals
        self.lastCompletedTasks = completed
        if isUsingMetal {
            metalView.setTasksState(active: active, pendingApprovals: pendingApprovals, completed: completed)
            return
        }
        guard let aData = try? JSONBridge.encoder.encode(active),
              let cData = try? JSONBridge.encoder.encode(completed),
              let aObj = try? JSONSerialization.jsonObject(with: aData),
              let cObj = try? JSONSerialization.jsonObject(with: cData),
              let payload = JSONBridge.dictToJSONString(["active": aObj, "pendingApprovals": pendingApprovals, "completed": cObj]) else {
            return
        }
        evalJS("window.agyPet && window.agyPet.setTasksState(\(payload))")
    }

    func playMotionClip(_ clip: String, label: String? = nil) {
        if isUsingMetal {
            metalView.playMotionClip(clip, label: label)
        } else if let payload = JSONBridge.dictToJSONString(["clip": clip, "label": label ?? clip]) {
            evalJS("window.agyPet && window.agyPet.playMotionClip(\(payload))")
        }
    }

    func setIdleMotionConfig(_ config: PackIdleMotionConfig, packId: String, announce: Bool = false) {
        self.lastIdleMotionPackId = packId
        self.lastIdleMotionConfig = config
        if isUsingMetal {
            metalView.setIdleMotionConfig(config, packId: packId, announce: announce)
        }
    }

    func popMoreContextMenu() {
        guard let event = NSApp.currentEvent, let menu = onContextMenuRequested?(event) else { return }
        let targetView: NSView = isUsingMetal ? metalView : (webView ?? metalView)
        NSMenu.popUpContextMenu(menu, with: event, for: targetView)
    }

    func setPeripherals(headphones: Bool, externalDisplay: Bool) {
        guard !isUsingMetal else { return }
        if let payload = JSONBridge.dictToJSONString([
            "headphones": headphones,
            "externalDisplay": externalDisplay
        ]) {
            evalJS("window.agyPet?.setPeripherals?.(\(payload))")
        }
    }

    func setBusyKeepingVisible(_ busy: Bool) {
        isBusyKeepingVisible = busy
        if busy {
            hidePeekTimer?.invalidate()
            autoPeekReturnTimer?.invalidate()
            if isPeekingHidden {
                revealFromEdge()
            }
        } else if dockedEdge != .none {
            scheduleEdgePeekIfDocked()
        }
    }

    // MARK: - Magnetic Screen-Edge Docking (2.0s Dwell + Plan 4 Hang Pendulum Swing)

    private func clampOriginForDrag(_ origin: NSPoint) -> NSPoint {
        let frameSize = panel.frame.size
        let probeCenter = NSPoint(x: origin.x + frameSize.width / 2, y: origin.y + frameSize.height / 2)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(probeCenter) }) ?? NSScreen.main else {
            return origin
        }
        let vf = screen.visibleFrame
        let x = min(max(origin.x, vf.minX - frameSize.width * 0.25), vf.maxX - frameSize.width * 0.75)
        let y = min(max(origin.y, vf.minY), vf.maxY - frameSize.height)
        return NSPoint(x: x, y: y)
    }

    private func detectNearEdge(for frame: NSRect, hysteresis: CGFloat = 0) -> DockedEdge {
        guard let screen = screenContaining(frame: frame) ?? NSScreen.main else { return .none }
        let vf = screen.visibleFrame
        let thresh = edgeSnapThreshold + hysteresis
        if frame.minX <= vf.minX + thresh {
            return .left
        } else if frame.maxX >= vf.maxX - thresh {
            return .right
        }
        return .none
    }

    private func updateEdgeDwellDuringDrag(for frame: NSRect) {
        let edge = detectNearEdge(for: frame, hysteresis: pendingDockEdge != .none ? 10.0 : 0.0)
        if edge == .none {
            if pendingDockEdge != .none {
                cancelPendingEdgeDwell()
            }
            return
        }
        if pendingDockEdge != edge {
            pendingDockEdge = edge
            edgeDwellStartAt = ProcessInfo.processInfo.systemUptime
            startEdgeDwellProgressTimer()
        } else {
            tickEdgeDwellProgress()
        }
    }

    private func startEdgeDwellProgressTimer() {
        edgeDwellTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickEdgeDwellProgress()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        edgeDwellTimer = timer
        tickEdgeDwellProgress()
    }

    private func tickEdgeDwellProgress() {
        guard pendingDockEdge != .none else {
            edgeDwellTimer?.invalidate()
            edgeDwellTimer = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = max(0.0, now - edgeDwellStartAt)
        let progress = min(1.0, elapsed / edgeDwellDuration)
        let remaining = max(0.0, edgeDwellDuration - elapsed)

        if isUsingMetal {
            let frame = panel.frame
            let vf = (screenContaining(frame: frame) ?? NSScreen.main)?.visibleFrame ?? frame
            let clippedRight = max(0.0, frame.maxX - vf.maxX)
            let clippedLeft = max(0.0, vf.minX - frame.minX)
            let edgeInset = (pendingDockEdge == .right) ? clippedRight : clippedLeft
            metalView.setEdgeDwell(edge: pendingDockEdge, progress: CGFloat(progress), remainingSec: remaining, edgeClipInset: edgeInset)
        }

        if !isDragging {
            cancelPendingEdgeDwell()
            return
        }

        if elapsed >= edgeDwellDuration {
            let edge = pendingDockEdge
            isDragging = false
            cancelPendingEdgeDwell()
            if isUsingMetal {
                metalView.cancelActiveDrag()
            } else {
                evalJS("window.agyPet && window.agyPet.setDragging(false)")
                evalJS("window.agyPet && window.agyPet.setDragVelocity(0)")
            }
            commitEdgeDock(edge: edge)
        }
    }

    private func cancelPendingEdgeDwell() {
        edgeDwellTimer?.invalidate()
        edgeDwellTimer = nil
        pendingDockEdge = .none
        if isUsingMetal {
            metalView.setEdgeDwell(edge: .none, progress: 0, remainingSec: 0, edgeClipInset: 0)
        }
    }

    private func commitEdgeDock(edge: DockedEdge) {
        guard edge != .none else { return }
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let frame = panel.frame

        dockedEdge = edge
        isPeekingHidden = true
        let targetX: CGFloat = (edge == .left)
            ? (vf.minX - frame.width * 0.44)
            : (vf.maxX - frame.width * 0.56)

        if isUsingMetal {
            metalView.setEdgeDocked(true, edge: edge, peekingHidden: true)
            metalView.playEdgeHangSwing(edge: edge, style: .dock)
        } else {
            evalJS("window.agyPet && window.agyPet.setPeekSide('\(edge.rawValue)')")
            evalJS("window.agyPet && window.agyPet.setPeeking(true)")
        }
        animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y), duration: 0.26)
        setBehavior(edge == .left ? .peekLeft : .peekRight, facing: edge == .left ? 1 : -1)
        onEdgeDockedChanged?(true)
        savePosition()
    }

    private func enterBriefAutonomousPeek(edge: DockedEdge) {
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let frame = panel.frame
        dockedEdge = edge
        isPeekingHidden = true

        let targetX = (edge == .left) ? (vf.minX - frame.width * 0.44) : (vf.maxX - frame.width * 0.56)
        if isUsingMetal {
            metalView.setEdgeDocked(true, edge: edge, peekingHidden: true)
            metalView.playEdgeHangSwing(edge: edge, style: .dock)
        } else {
            evalJS("window.agyPet && window.agyPet.setPeekSide('\(edge.rawValue)')")
            evalJS("window.agyPet && window.agyPet.setPeeking(true)")
        }
        animateOrigin(to: NSPoint(x: targetX, y: vf.minY), duration: 0.26)
        setBehavior(edge == .left ? .peekLeft : .peekRight, facing: edge == .left ? 1 : -1)
        onEdgeDockedChanged?(true)

        // Slide smoothly back out after a cute 5–8s peek!
        autoPeekReturnTimer?.invalidate()
        autoPeekReturnTimer = Timer.scheduledTimer(withTimeInterval: Double.random(in: 5.0...8.0), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isPeekingHidden, !self.isHovering else { return }
                self.dockedEdge = .none
                self.revealFromEdge(undock: true)
            }
        }
    }

    private func scheduleEdgePeekIfDocked() {
        hidePeekTimer?.invalidate()
        guard dockedEdge != .none, !isHovering, !isBusyKeepingVisible else { return }
        hidePeekTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hideToEdge()
            }
        }
    }

    private func hideToEdge() {
        guard dockedEdge != .none, !isPeekingHidden, !isHovering, !isBusyKeepingVisible else { return }
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let frame = panel.frame
        isPeekingHidden = true

        let targetX: CGFloat = (dockedEdge == .left)
            ? vf.minX - frame.width * 0.44
            : vf.maxX - frame.width * 0.56
        if isUsingMetal {
            metalView.setEdgeDocked(true, edge: dockedEdge, peekingHidden: true)
            metalView.playEdgeHangSwing(edge: dockedEdge, style: .resnap)
        } else {
            evalJS("window.agyPet && window.agyPet.setPeeking(true)")
        }
        animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y), duration: 0.28)
        setBehavior(dockedEdge == .left ? .peekLeft : .peekRight, facing: dockedEdge == .left ? 1 : -1)
    }

    private func revealFromEdge(undock: Bool = false) {
        let edge = dockedEdge
        guard edge != .none || isPeekingHidden else { return }
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let frame = panel.frame
        isPeekingHidden = false
        if undock {
            dockedEdge = .none
            if isUsingMetal {
                metalView.setEdgeDocked(false, edge: .none, peekingHidden: false)
            } else {
                evalJS("window.agyPet && window.agyPet.setPeekSide('none')")
            }
            onEdgeDockedChanged?(false)
        } else if isUsingMetal {
            metalView.setEdgeDocked(true, edge: edge, peekingHidden: false)
            metalView.playEdgeHangSwing(edge: edge, style: .peek)
        }

        let targetX: CGFloat
        if edge == .left || frame.minX < vf.minX {
            targetX = vf.minX + 8.0
        } else {
            targetX = vf.maxX - frame.width - 8.0
        }
        animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y), duration: 0.30)
        if !isUsingMetal {
            evalJS("window.agyPet && window.agyPet.setPeeking(false)")
        }
        setBehavior(.none, facing: edge == .left ? 1 : -1)
        if undock {
            scheduleNextPatrol()
        }
    }

    private func animateOrigin(to target: NSPoint, duration: TimeInterval = 0.34) {
        let newFrame = NSRect(origin: target, size: panel.frame.size)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
            panel.animator().setFrame(newFrame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.onFrameChanged?(self.panel.frame)
            }
        }
    }

    // MARK: - Persistence

    private func savePosition() {
        let defaults = UserDefaults.standard
        defaults.set(Double(panel.frame.origin.x), forKey: posXKey)
        defaults.set(Double(panel.frame.origin.y), forKey: posYKey)
        defaults.set(dockedEdge.rawValue, forKey: dockKey)
    }

    private func restoreSavedPosition() {
        let defaults = UserDefaults.standard
        let side = (baseCanvasSize * CGFloat(scale)).rounded()

        if defaults.object(forKey: posXKey) != nil && defaults.object(forKey: posYKey) != nil {
            let x = CGFloat(defaults.double(forKey: posXKey))
            let y = CGFloat(defaults.double(forKey: posYKey))
            let savedDock = DockedEdge(rawValue: defaults.string(forKey: dockKey) ?? "none") ?? .none
            let candidate = NSRect(x: x, y: y, width: side, height: side)
            if let screen = screenContaining(frame: candidate) {
                let vf = screen.visibleFrame
                var clampedX = min(max(x, vf.minX), vf.maxX - side)
                if savedDock == .left {
                    clampedX = vf.minX - side * 0.44
                    isPeekingHidden = true
                }
                if savedDock == .right {
                    clampedX = vf.maxX - side * 0.56
                    isPeekingHidden = true
                }
                let clampedY = min(max(y, vf.minY), vf.maxY - side)
                dockedEdge = savedDock
                panel.setFrame(NSRect(x: clampedX, y: clampedY, width: side, height: side), display: true)
                if savedDock != .none {
                    metalView.setEdgeDocked(true, edge: savedDock, peekingHidden: true)
                }
                return
            }
        }

        // Default placement: standing cleanly on bottom-right edge of main screen
        if let vf = NSScreen.main?.visibleFrame {
            let x = vf.maxX - side - 36
            let y = vf.minY
            panel.setFrame(NSRect(x: x, y: y, width: side, height: side), display: true)
        }
    }

    private func screenContaining(frame: NSRect) -> NSScreen? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) })
    }

    // MARK: - JS Bridge

    private func handleJSMessage(name: String, body: Any) {
        guard name == "agyPet", let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "interact":
            let action = (dict["action"] as? String) ?? "pet"
            let count = (dict["count"] as? Int) ?? 1
            recordInteractionClick()
            onInteract?(action, count)
        case "voiceDown":
            let modeStr = (dict["mode"] as? String) ?? "auto"
            let mode = VoiceHotkeyMode(rawValue: modeStr) ?? .auto
            onVoicePress?(mode)
        case "voiceUp":
            let modeStr = (dict["mode"] as? String) ?? "auto"
            let mode = VoiceHotkeyMode(rawValue: modeStr) ?? .auto
            onVoiceRelease?(mode)
        case "toggleChatMode":
            onToggleChatModeRequested?()
        case "quickQuota":
            onQuickQuotaRequested?()
        case "quotaHover":
            let hovering = (dict["hovering"] as? Bool) ?? false
            if isHoveringQuotaButton != hovering {
                isHoveringQuotaButton = hovering
                onQuotaHoverChanged?(hovering)
            }
        case "openSettings":
            onOpenSettingsRequested?()
        case "stopSpeech":
            onStopSpeechRequested?()
        case "openSystemMonitor":
            onSystemMonitorRequested?()
        case "openMoreMenu":
            onOpenMoreMenuRequested?()
        case "ackTasks":
            onAckTasksRequested?()
        case "autonomousThought":
            let icon = (dict["icon"] as? String) ?? "💭"
            let text = (dict["text"] as? String) ?? ""
            let dur = (dict["durationMs"] as? Int) ?? 5200
            if !text.isEmpty {
                onAutonomousThought?(icon, text, dur)
            }
        case "packLoaded":
            if let eng = dict["engine"] as? String, !eng.isEmpty {
                self.activeEngine = eng.lowercased()
                self.syncMouseTrackingForEngine()
            }
            if let arch = dict["archetype"] as? String, !arch.isEmpty {
                self.archetype = arch.lowercased()
            }
            if let offsetY = dict["bubbleOffsetY"] as? Double {
                self.bubbleOffsetY = CGFloat(offsetY)
                self.onFrameChanged?(self.panel.frame)
            }
        default:
            break
        }
    }

    private func evalJS(_ script: String) {
        guard !isUsingMetal else { return }
        guard isWebLoaded, let wv = webView else {
            pendingJS.append(script)
            return
        }
        wv.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isUsingMetal else { return }
        isWebLoaded = true
        let queued = pendingJS
        pendingJS.removeAll()
        for js in queued {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
        evalJS("window.agyPet && window.agyPet.setScale(\(scale))")
        setSceneOptions(sceneBackground: sceneBackgroundEnabled, autonomousLife: autonomousLifeEnabled)
        setChatterLevel(chatterLevel)
        setPackMeta(selfName: packSelfName, idleThoughts: packIdleThoughts)
        setIdleMotionConfig(lastIdleMotionConfig, packId: lastIdleMotionPackId.isEmpty ? packId : lastIdleMotionPackId, announce: false)
        if let payload = JSONBridge.dictToJSONString(["packId": packId, "baseUrl": lastDaemonBaseURL]) {
            evalJS("window.agyPet && window.agyPet.loadPack(\(payload))")
        }
        setState(currentState)
        setSystemState(lastSystemMetrics, enabled: lastSystemMonitorEnabled, topPillMode: lastTopPillMode, manualMood: lastManualMood)
        setFxLevel(lastFxLevel)
        setMotionSpeed(lastMotionSpeed)
        setTasksState(active: lastActiveTasks, completed: lastCompletedTasks)
        setChatModeState(lastChatModePhase)
        setSpeechActive(lastSpeechActive)
        setQuotaButtonActive(lastQuotaActive)
        scheduleNextPatrol(delayRange: 4.5...9.0)
    }
}
