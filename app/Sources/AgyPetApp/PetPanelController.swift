import Foundation
import AppKit
import WebKit

enum SpaceOverlayVisibilityPolicy {
    static var requiredCollectionBehavior: NSWindow.CollectionBehavior {
        [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    static let reassertDelaysSec: [TimeInterval] = [0.0, 0.18]
    static let settleDelaySec: TimeInterval = 0.18

    nonisolated static func shouldReassertOverlayOnActiveSpaceChange(
        isVisible: Bool,
        isSuppressed: Bool
    ) -> Bool {
        isVisible && !isSuppressed
    }

    nonisolated static func ensureAllSpacesCollectionBehavior(
        _ current: NSWindow.CollectionBehavior
    ) -> NSWindow.CollectionBehavior {
        current.union(requiredCollectionBehavior)
    }
}

@MainActor
final class SpaceReassertScheduler {
    private var seq: UInt64 = 0
    private nonisolated(unsafe) var pendingTask: Task<Void, Never>?
    private(set) var executedCount: Int = 0

    var hasPendingSettle: Bool { pendingTask != nil }

    deinit {
        pendingTask?.cancel()
    }

    func cancel() {
        seq &+= 1
        pendingTask?.cancel()
        pendingTask = nil
    }

    func trigger(
        shouldReassert: @escaping @MainActor () -> Bool,
        perform: @escaping @MainActor () -> Void,
        scheduleSettlePass: Bool = true,
        settleDelaySec: TimeInterval = SpaceOverlayVisibilityPolicy.settleDelaySec
    ) {
        cancel()
        guard shouldReassert() else { return }
        executedCount += 1
        perform()

        guard scheduleSettlePass else { return }
        let currentSeq = seq
        let delayNs = UInt64(max(0.0, settleDelaySec) * 1_000_000_000)
        pendingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self = self, self.seq == currentSeq else { return }
            self.pendingTask = nil
            guard shouldReassert() else { return }
            self.executedCount += 1
            perform()
        }
    }
}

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
    let stageFXController = ScreenFXOverlayController()
    private(set) var webView: PetInteractiveWebView?
    private(set) var isUsingMetal: Bool = true
    var needsAudioAmplitudeMetering: Bool { !isUsingMetal }
    private var isMetalLoaded: Bool = false

    private var isRendererReady: Bool {
        isUsingMetal ? isMetalLoaded : isWebLoaded
    }

    private let baseCanvasSize: CGFloat = 220.0 // Clean pure-transparent desktop pet canvas
    private(set) var scale: Double = 1.0
    private(set) var packId: String = "gemini-chan"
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
    private var packSelfName: String = "Gemini 娘"
    private var packIdleThoughts: [PackIdleThought] = []
    private var personaIdleThoughts: [String: [PackIdleThought]] = [:]
    private var lastTopPillMode: String = "abnormal"
    private var lastManualMood: String = ""
    private var lastFxLevel: String = "minimal"
    private var lastMotionSpeed: String = "lively"
    private var lastDaemonBaseURL: String = "http://127.0.0.1:17388"

    private struct PendingJSCall {
        let script: String
        let arguments: [String: Any]
    }

    private var isWebLoaded = false
    private var pendingJS: [PendingJSCall] = []
    private var isHovering = false
    private(set) var isHoveringQuotaButton = false
    private var isBusyKeepingVisible = false
    private(set) var isShowcaseActive = false
    private nonisolated(unsafe) var hidePeekTimer: Timer?
    private nonisolated(unsafe) var edgeDwellTimer: Timer?
    private var pendingDockEdge: DockedEdge = .none
    private var edgeDwellStartAt: TimeInterval = 0
    private let edgeDwellDuration: TimeInterval = 2.0
    private let edgeSnapThreshold: CGFloat = 24.0
    private var isDisabledByConfig = false
    private var isManuallyHidden = false
    private var isAutoHidden = false
    private var isWindowOccluded = false
    private var isScreenAsleepOrLocked = false
    private var lastAppliedVisibility: Bool? = nil
    private var lastAppliedRenderPaused: Bool? = nil

    // Shimeji Desktop Physics & Autonomous Patrol State
    private var behavior: ShimejiBehavior = .none
    private var facing: Int = 1 // 1 = right, -1 = left
    private var isDragging = false
    private var lastDragTimestamp: TimeInterval = 0
    private var smoothedDragVx: CGFloat = 0
    private var smoothedDragVy: CGFloat = 0

    // Magnetic edge-rail sliding & peel-off drag state
    private var railDragEdge: DockedEdge = .none
    private var railDragScreen: NSScreen?
    private var railDragStartMouse: NSPoint = .zero
    private var railDragBaseX: CGFloat = 0
    private var railPeelBlendStartAt: TimeInterval = 0
    private var railPeelBlendOffset: NSPoint = .zero
    private let railPeelHintThreshold: CGFloat = 28.0
    private let railPeelOffThreshold: CGFloat = 72.0
    private let railPeelBlendDuration: TimeInterval = 0.11

    // 60Hz active physics timer (runs ONLY during patrol/scamper/falling; 0% CPU when idle!)
    private nonisolated(unsafe) var physicsTimer: Timer?
    private var lastPhysicsTick: TimeInterval = 0
    private nonisolated(unsafe) var patrolScheduleTimer: Timer?
    private nonisolated(unsafe) var landSettleTimer: Timer?
    private nonisolated(unsafe) var autoPeekReturnTimer: Timer?

    // 60fps Full-Screen Stage FX & Trajectory Driver State
    private nonisolated(unsafe) var trajectoryTimer: Timer?
    private var trajectoryDelayWorkItem: DispatchWorkItem?
    private var trajectorySeq: UInt64 = 0
    private var isStageTrajectoryActive: Bool = false
    private var stageTrajectoryMove: String = ""
    private var stageTrajectoryStartAt: TimeInterval = 0
    private var stageTrajectoryDuration: TimeInterval = 2.0
    private var stageTrajectoryOrigin: NSPoint = .zero
    private var stageTrajectoryTarget: NSPoint = .zero
    private var stageTrajectoryAnchor: NSPoint = .zero
    private var stageTrajectoryOpenDir: CGFloat = 1.0
    private var stageTrajectoryVisibleFrame: NSRect = .zero
    private var stageTrajectoryScreen: NSScreen?
    private var stageTrajectoryColorHex: String?
    private var stageTrajectoryEffectName: String = ""
    private var stageTrajectoryLastX: CGFloat = 0
    private var stageTrajectoryLastTick: TimeInterval = 0
    private var stageTrajectoryFacing: Int = 1
    private var stageTrajectoryPhaseFired: Set<Int> = []
    private var lastStageFXTriggeredAt: [String: TimeInterval] = [:]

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
    private nonisolated(unsafe) var screenParamsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?
    private nonisolated(unsafe) var activeSpaceObserver: NSObjectProtocol?
    private nonisolated(unsafe) var workspaceSleepObservers: [NSObjectProtocol] = []
    let spaceReassertScheduler = SpaceReassertScheduler()
    var hasPendingSpaceReassert: Bool { spaceReassertScheduler.hasPendingSettle }
    private var lastPointerPushAt: TimeInterval = 0
    private var lastPointerNX: CGFloat = 0
    private var lastPointerNY: CGFloat = 0
    private var lastIdleMotionPackId: String = ""
    private var lastIdleMotionConfig: PackIdleMotionConfig = .default
    private var lastWorkMotionsPackId: String = ""
    private var lastWorkMotionsOverride: [String]? = nil
    private var lastBusyMotionsPackId: String = ""
    private var lastBusyMotionsOverride: [String]? = nil
    private var lastMotionPolicyPackId: String = ""
    private var lastMotionPolicy: PackMotionPolicy = .default
    private var lastClipSpeedOverridesPackId: String = ""
    private var lastClipSpeedOverrides: [String: Double] = [:]
    private var lastSignatureClipsPackId: String = ""
    private var lastSignatureClipsOverride: [String]? = nil
    private var lastActiveTasks: [ActiveSessionInfo] = []
    private var lastCompletedTasks: [CompletedTaskInfo] = []
    private var lastSpeechActive: Bool = false
    private var lastVoiceChatAvailable: Bool = true
    private var lastRealtimeVoiceConfigured: Bool = false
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
    var onRealtimeVoiceEntryRequested: (() -> Void)?
    var onQuickQuotaRequested: (() -> Void)?
    var onQuotaHoverChanged: ((Bool) -> Void)?
    var onPetHoverChanged: ((Bool) -> Void)?
    var onEdgeDockedChanged: ((Bool) -> Void)?
    var onOpenSettingsRequested: (() -> Void)?
    var onStopSpeechRequested: (() -> Void)?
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

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcilePositionForCurrentScreens()
            }
        }

        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isVisible, self.panel.isVisible else { return }
                let occluded = !self.panel.occlusionState.contains(.visible)
                if self.isWindowOccluded != occluded {
                    self.isWindowOccluded = occluded
                    self.syncEffectiveRenderPaused()
                }
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepObs = wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setScreenAsleepOrLocked(true)
            }
        }
        let wakeObs = wsCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setScreenAsleepOrLocked(false)
            }
        }
        let resignObs = wsCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setScreenAsleepOrLocked(true)
            }
        }
        let activeObs = wsCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setScreenAsleepOrLocked(false)
            }
        }
        workspaceSleepObservers = [sleepObs, wakeObs, resignObs, activeObs]

        activeSpaceObserver = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reassertVisibilityForActiveSpace()
            }
        }
    }

    deinit {
        if let obs = screenParamsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let obs = activeSpaceObserver {
            wsCenter.removeObserver(obs)
        }
        for obs in workspaceSleepObservers {
            wsCenter.removeObserver(obs)
        }
        hidePeekTimer?.invalidate()
        edgeDwellTimer?.invalidate()
        physicsTimer?.invalidate()
        trajectoryTimer?.invalidate()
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
        spaceReassertScheduler.cancel()
        cancelStageFXAndTrajectory(restoreOrigin: false)
        stageFXController.shutdown()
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
        if let obs = screenParamsObserver {
            NotificationCenter.default.removeObserver(obs)
            screenParamsObserver = nil
        }
        if let obs = occlusionObserver {
            NotificationCenter.default.removeObserver(obs)
            occlusionObserver = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let obs = activeSpaceObserver {
            wsCenter.removeObserver(obs)
            activeSpaceObserver = nil
        }
        for obs in workspaceSleepObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceSleepObservers.removeAll()
    }

    func shutdownStageFX() {
        cancelStageFXAndTrajectory(restoreOrigin: false)
        stageFXController.shutdown()
    }

    private func stopAllPhysicsAndTimers() {
        hidePeekTimer?.invalidate()
        hidePeekTimer = nil
        edgeDwellTimer?.invalidate()
        edgeDwellTimer = nil
        pendingDockEdge = .none
        railDragEdge = .none
        railDragScreen = nil
        railPeelBlendStartAt = 0
        railPeelBlendOffset = .zero
        if isUsingMetal {
            metalView.setEdgeRailSlide(edge: .none, pullProgress: 0, showPeelHint: false)
        }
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
        callPetMethod("setPointer", args: [Double(nx), Double(ny)])
    }

    private func wireMetalViewCallbacks() {
        metalView.onContextMenuRequested = { [weak self] event in
            return self?.onContextMenuRequested?(event)
        }
        metalView.onContextMenuWillOpen = { [weak self] in
            self?.stageFXController.cancelAll()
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
        metalView.onRealtimeVoiceEntryRequested = { [weak self] in self?.onRealtimeVoiceEntryRequested?() }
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
        metalView.onOpenMoreMenuRequested = { [weak self] in self?.onOpenMoreMenuRequested?() }
        metalView.onAckTasksRequested = { [weak self] in self?.onAckTasksRequested?() }
        metalView.onAutonomousThought = { [weak self] icon, text, dur in
            self?.onAutonomousThought?(icon, text, dur)
        }
        metalView.onPackTransitionEvent = { [weak self] phase, eventPackId, switchId in
            self?.onPackTransitionEvent?(phase, eventPackId, switchId)
        }
        metalView.onStageFXTriggered = { [weak self] clipName, fxSpec in
            self?.handleStageFXTriggered(clipName: clipName, spec: fxSpec)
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
            let daemonURL = URL(string: baseURL) ?? URL(string: "http://127.0.0.1:17388")!
            let wv = PetInteractiveWebView(frame: NSRect(origin: .zero, size: size), daemonBaseURL: daemonURL) { [weak self] name, body in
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
                if let payload = JSONBridge.dictToJSONString(["packId": packId, "baseUrl": AgyPetSchemeHandler.origin]) {
                    callPetMethodJSON("loadPack", jsonString: payload)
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
        lastAppliedRenderPaused = shouldPauseRender
        metalView.setRenderPaused(shouldPauseRender)

        // Sync cached state into NativeMetalPetView
        metalView.setSceneOptions(sceneBackground: sceneBackgroundEnabled, autonomousLife: autonomousLifeEnabled)
        metalView.setChatterLevel(chatterLevel)
        metalView.setPackMeta(selfName: packSelfName, idleThoughts: packIdleThoughts, personaIdleThoughts: personaIdleThoughts)
        metalView.setIdleMotionConfig(lastIdleMotionConfig, packId: lastIdleMotionPackId.isEmpty ? packId : lastIdleMotionPackId, announce: false)
        metalView.setWorkMotionsOverride(lastWorkMotionsOverride, packId: lastWorkMotionsPackId.isEmpty ? packId : lastWorkMotionsPackId, announce: false)
        metalView.setBusyMotionsOverride(lastBusyMotionsOverride, packId: lastBusyMotionsPackId.isEmpty ? packId : lastBusyMotionsPackId, announce: false)
        metalView.setMotionPolicy(lastMotionPolicy, packId: lastMotionPolicyPackId.isEmpty ? packId : lastMotionPolicyPackId, announce: false)
        metalView.setTopPillMode(lastTopPillMode)
        metalView.setManualMood(lastManualMood)
        metalView.setFxLevel(lastFxLevel)
        metalView.setMotionSpeed(lastMotionSpeed)
        metalView.setClipSpeedOverrides(lastClipSpeedOverrides, packId: lastClipSpeedOverridesPackId.isEmpty ? packId : lastClipSpeedOverridesPackId)
        metalView.setSignatureClipsOverride(lastSignatureClipsOverride, packId: lastSignatureClipsPackId.isEmpty ? packId : lastSignatureClipsPackId)
        metalView.setTasksState(active: lastActiveTasks, completed: lastCompletedTasks)
        metalView.setEdgeDocked(dockedEdge != .none, edge: dockedEdge, peekingHidden: isPeekingHidden)
        metalView.setVoiceChatAvailable(lastVoiceChatAvailable)
        metalView.setRealtimeVoiceConfigured(lastRealtimeVoiceConfigured)
        metalView.setSpeechActive(lastSpeechActive)
        metalView.setQuotaButtonActive(lastQuotaActive)
        metalView.setState(currentState)
    }

    private func handleDragBegan() {
        cancelStageFXAndTrajectory(restoreOrigin: false)
        stopActivePhysics()
        patrolScheduleTimer?.invalidate()
        landSettleTimer?.invalidate()
        autoPeekReturnTimer?.invalidate()
        hidePeekTimer?.invalidate()
        cancelPendingEdgeDwell()
        railPeelBlendStartAt = 0
        railPeelBlendOffset = .zero
        isDragging = true
        lastDragTimestamp = ProcessInfo.processInfo.systemUptime
        smoothedDragVx = 0
        smoothedDragVy = 0

        // When already docked at a screen edge, enter magnetic rail-slide mode instead of
        // immediately undocking: vertical dragging adjusts docked height smoothly, while
        // pulling inward past the peel threshold detaches back into free desktop dragging.
        if dockedEdge != .none {
            let edge = dockedEdge
            let anchorScreen = screenContaining(frame: panel.frame) ?? NSScreen.main
            railDragEdge = edge
            railDragScreen = anchorScreen
            railDragStartMouse = NSEvent.mouseLocation
            if let vf = anchorScreen?.visibleFrame {
                railDragBaseX = (edge == .left)
                    ? (vf.minX + 8.0)
                    : (vf.maxX - panel.frame.width - 8.0)
            } else {
                railDragBaseX = panel.frame.origin.x
            }

            // Cancel any in-flight reveal/hide panel frame animation before taking direct control
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0
                panel.animator().setFrameOrigin(panel.frame.origin)
            }

            isPeekingHidden = false
            if isUsingMetal {
                metalView.setEdgeDocked(true, edge: edge, peekingHidden: false)
                metalView.setEdgeRailSlide(edge: edge, pullProgress: 0, showPeelHint: false)
            } else {
                callPetMethod("setPeeking", args: [false])
            }
            setBehavior(.none, facing: edge == .left ? 1 : -1)
            return
        }

        railDragEdge = .none
        railDragScreen = nil
        if !isUsingMetal {
            callPetMethod("setDragging", args: [true])
            callPetMethod("setPeekSide", args: ["none"])
            callPetMethod("setPeeking", args: [false])
        }
        setBehavior(.dragged, facing: facing)
    }

    private func peelOffFromRail(proposedOrigin: NSPoint) {
        let currentOrigin = panel.frame.origin
        let targetClamped = clampOriginForDrag(proposedOrigin)
        railPeelBlendOffset = NSPoint(
            x: currentOrigin.x - targetClamped.x,
            y: currentOrigin.y - targetClamped.y
        )
        railPeelBlendStartAt = ProcessInfo.processInfo.systemUptime

        railDragEdge = .none
        railDragScreen = nil
        dockedEdge = .none
        isPeekingHidden = false

        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        if isUsingMetal {
            metalView.setEdgeRailSlide(edge: .none, pullProgress: 0, showPeelHint: false)
            metalView.setEdgeDocked(false, edge: .none, peekingHidden: false)
        } else {
            callPetMethod("setDragging", args: [true])
            callPetMethod("setPeekSide", args: ["none"])
            callPetMethod("setPeeking", args: [false])
        }
        onEdgeDockedChanged?(false)
        setBehavior(.dragged, facing: facing)
    }

    private func handleDragMoved(_ proposedOrigin: NSPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = max(0.004, min(0.1, now - lastDragTimestamp))
        let prevOrigin = panel.frame.origin

        // 1. Magnetic Edge-Rail Sliding Mode (adjust docked Y freely; peel inward to undock)
        if railDragEdge != .none {
            let edge = railDragEdge
            let curMouse = NSEvent.mouseLocation
            let pullInward: CGFloat = (edge == .left)
                ? (curMouse.x - railDragStartMouse.x)
                : (railDragStartMouse.x - curMouse.x)
            let peelThreshold = max(railPeelOffThreshold, panel.frame.width * 0.32)

            // Also allow peeling outward cleanly if the user drags across a multi-monitor seam
            // into an adjacent display.
            let pullOutward = -pullInward
            let outwardCrossedOtherScreen: Bool
            if pullOutward >= peelThreshold, let anchorScreen = railDragScreen {
                let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(curMouse) })
                outwardCrossedOtherScreen = (mouseScreen != nil && mouseScreen != anchorScreen)
            } else {
                outwardCrossedOtherScreen = false
            }

            if pullInward >= peelThreshold || outwardCrossedOtherScreen {
                peelOffFromRail(proposedOrigin: proposedOrigin)
                // Fall through to free-drag positioning with short smooth blend
            } else {
                let clampedPull = max(0, min(peelThreshold, pullInward))
                let pullProgress = clampedPull / peelThreshold
                let rubberShift = min(16.0, clampedPull * 0.22)
                let dirInward: CGFloat = (edge == .left) ? 1.0 : -1.0
                let targetX = railDragBaseX + dirInward * rubberShift

                let vf = (railDragScreen ?? screenContaining(frame: panel.frame) ?? NSScreen.main)?.visibleFrame ?? panel.frame
                let clampedY = min(max(proposedOrigin.y, vf.minY), vf.maxY - panel.frame.height)
                let curX = panel.frame.origin.x
                let smoothX = abs(targetX - curX) > 1.0 ? (curX + (targetX - curX) * 0.42) : targetX

                lastDragTimestamp = now
                panel.setFrameOrigin(NSPoint(x: smoothX, y: clampedY))
                if isUsingMetal {
                    metalView.setEdgeRailSlide(
                        edge: edge,
                        pullProgress: pullProgress,
                        showPeelHint: pullInward >= railPeelHintThreshold
                    )
                }
                onFrameChanged?(panel.frame)
                return
            }
        }

        // 2. Free Desktop Dragging (with optional short post-peel blend to prevent position jump)
        var effectiveProposed = proposedOrigin
        if railPeelBlendStartAt > 0 {
            let elapsed = now - railPeelBlendStartAt
            if elapsed >= railPeelBlendDuration {
                railPeelBlendStartAt = 0
                railPeelBlendOffset = .zero
            } else {
                let t = max(0.0, min(1.0, elapsed / railPeelBlendDuration))
                let remain = CGFloat((1.0 - t) * (1.0 - t))
                effectiveProposed = NSPoint(
                    x: proposedOrigin.x + railPeelBlendOffset.x * remain,
                    y: proposedOrigin.y + railPeelBlendOffset.y * remain
                )
            }
        }

        let clamped = clampOriginForDrag(effectiveProposed)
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
            callPetMethod("setDragVelocity", args: [Double(smoothedDragVx)])
            callPetMethod("onDragDelta", args: [Double(dx), Double(-dy)])
        }
        onFrameChanged?(panel.frame)
    }

    private func handleDragEnded() {
        isDragging = false
        railPeelBlendStartAt = 0
        railPeelBlendOffset = .zero

        // Released while still on the magnetic edge rail: keep docked mode, snap cleanly
        // back to the edge alignment at the new Y height, persist, and skip gravity drop.
        if railDragEdge != .none {
            let edge = railDragEdge
            let anchorScreen = railDragScreen ?? screenContaining(frame: panel.frame) ?? NSScreen.main
            railDragEdge = .none
            railDragScreen = nil
            if isUsingMetal {
                metalView.setEdgeRailSlide(edge: .none, pullProgress: 0, showPeelHint: false)
            }

            let frame = panel.frame
            var finalOrigin = frame.origin
            if let vf = anchorScreen?.visibleFrame {
                let alignedX: CGFloat = (edge == .left)
                    ? (vf.minX + 8.0)
                    : (vf.maxX - frame.width - 8.0)
                let alignedY = min(max(frame.origin.y, vf.minY), vf.maxY - frame.height)
                finalOrigin = NSPoint(x: alignedX, y: alignedY)
                if abs(alignedX - frame.origin.x) > 0.5 || abs(alignedY - frame.origin.y) > 0.5 {
                    animateOrigin(to: finalOrigin, duration: 0.18)
                }
            }

            if isUsingMetal {
                metalView.playEdgeHangSwing(edge: edge, style: .resnap)
                metalView.syncHoverWithCurrentPointer()
            }
            setBehavior(.none, facing: edge == .left ? 1 : -1)
            savePosition(origin: finalOrigin)
            onFrameChanged?(NSRect(origin: finalOrigin, size: frame.size))
            if !isHovering {
                scheduleEdgePeekIfDocked()
            }
            return
        }

        if !isUsingMetal {
            callPetMethod("setDragging", args: [false])
            callPetMethod("setDragVelocity", args: [0.0])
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
            callPetMethod("setHover", args: [hovering])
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
            self.callPetMethod("setPointer", args: [Double(nx), Double(ny)])
        }
    }

    private func loadHTML() {
        if let wv = webView {
            wv.load(URLRequest(url: WebResources.appURL(forPage: "pet.html")))
        }
    }

    // MARK: - Behavior Bridge

    private func setBehavior(_ next: ShimejiBehavior, facing newFacing: Int) {
        self.behavior = next
        self.facing = newFacing >= 0 ? 1 : -1
        if isUsingMetal {
            metalView.setBehavior(next, facing: self.facing)
        } else {
            callPetMethod("setBehavior", args: [next.rawValue, self.facing])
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
            && !shouldPauseRender
            && isRendererReady
            && currentState == .idle
            && !isHovering
            && !isDragging
            && !isPeekingHidden
            && !isShowcaseActive
            && !isStageTrajectoryActive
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
        callPetMethod("setPatrolSpeed", args: [Double(clamped)])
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
        cancelStageFXAndTrajectory(restoreOrigin: false)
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
        cancelStageFXAndTrajectory(restoreOrigin: false)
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
                callPetMethod("setBehavior", args: ["landed", facing])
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

        triggerBurstEffect("poke")
        startWalkLoop(targetX: targetX, speed: 185.0, willPeekEdge: .none)
    }

    // MARK: - Visibility & Sizing

    func show() {
        isManuallyHidden = false
        updatePanelVisibility(force: true)
    }

    func setManuallyHidden(_ hidden: Bool) {
        guard isManuallyHidden != hidden else { return }
        isManuallyHidden = hidden
        updatePanelVisibility()
    }

    func setAutoHidden(_ hidden: Bool) {
        guard isAutoHidden != hidden else { return }
        isAutoHidden = hidden
        updatePanelVisibility()
    }

    func setDisabledByConfig(_ disabled: Bool) {
        guard isDisabledByConfig != disabled else { return }
        isDisabledByConfig = disabled
        updatePanelVisibility()
    }

    var isVisible: Bool {
        !isDisabledByConfig && !isManuallyHidden && !isAutoHidden
    }

    private var shouldPauseRender: Bool {
        !isVisible || isWindowOccluded || isScreenAsleepOrLocked
    }

    private func setScreenAsleepOrLocked(_ asleep: Bool) {
        guard isScreenAsleepOrLocked != asleep else { return }
        isScreenAsleepOrLocked = asleep
        syncEffectiveRenderPaused()
    }

    private func syncEffectiveRenderPaused(force: Bool = false) {
        let paused = shouldPauseRender
        guard force || lastAppliedRenderPaused != paused else { return }
        lastAppliedRenderPaused = paused
        if paused {
            cancelStageFXAndTrajectory(restoreOrigin: true)
            pausePatrol()
            stopAllPhysicsAndTimers()
            if isUsingMetal {
                metalView.setRenderPaused(true)
            } else {
                callPetMethod("setRenderPaused", args: [true])
            }
        } else {
            if isUsingMetal {
                metalView.setRenderPaused(false)
            } else {
                callPetMethod("setRenderPaused", args: [false])
            }
            scheduleNextPatrol()
        }
    }

    private func updatePanelVisibility(force: Bool = false) {
        let visible = isVisible
        guard force || lastAppliedVisibility != visible else { return }
        lastAppliedVisibility = visible
        if visible {
            isWindowOccluded = false
            let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
            if panel.collectionBehavior != requiredBehavior {
                panel.collectionBehavior = requiredBehavior
            }
            panel.orderFrontRegardless()
            onFrameChanged?(panel.frame)
            if isUsingMetal {
                metalView.syncHoverWithCurrentPointer()
            }
            syncEffectiveRenderPaused(force: force)
        } else {
            spaceReassertScheduler.cancel()
            isWindowOccluded = false
            syncEffectiveRenderPaused(force: force)
            panel.orderOut(nil)
        }
    }

    func reassertVisibilityForActiveSpace(
        scheduleSettlePass: Bool = true,
        settleDelaySec: TimeInterval = SpaceOverlayVisibilityPolicy.settleDelaySec
    ) {
        spaceReassertScheduler.trigger(
            shouldReassert: { [weak self] in
                guard let self = self else { return false }
                return SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                    isVisible: self.isVisible,
                    isSuppressed: false
                )
            },
            perform: { [weak self] in
                self?.performActiveSpaceVisibilityReassert()
            },
            scheduleSettlePass: scheduleSettlePass,
            settleDelaySec: settleDelaySec
        )
    }

    private func performActiveSpaceVisibilityReassert() {
        guard SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
            isVisible: isVisible,
            isSuppressed: false
        ) else { return }

        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }
        panel.orderFrontRegardless()
        if isWindowOccluded && !isScreenAsleepOrLocked {
            isWindowOccluded = false
            syncEffectiveRenderPaused()
        }
        onFrameChanged?(panel.frame)
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        panel.applyAntiScreenshare(enabled)
        stageFXController.applyAntiScreenshare(enabled)
    }

    func setScale(_ newScale: Double, notifyGesture: Bool = false, force: Bool = false) {
        if isStageTrajectoryActive {
            cancelStageFXAndTrajectory(restoreOrigin: true)
        }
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
            callPetMethod("setScale", args: [clamped])
        }
        if frameChanged || force {
            onFrameChanged?(panel.frame)
        }

        if notifyGesture {
            onScaleChangedByGesture?(clamped)
        }
    }

    func setPack(packId: String, archetype: String? = nil, daemonBaseURL: String = "http://127.0.0.1:17388") {
        cancelStageFXAndTrajectory(restoreOrigin: true)
        lastStageFXTriggeredAt.removeAll()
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
        cancelStageFXAndTrajectory(restoreOrigin: true)
        lastStageFXTriggeredAt.removeAll()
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
                callPetMethodJSON("setState", jsonString: payload)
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

        setBusyKeepingVisible(isShowcaseActive)
    }

    func setShowcaseActive(_ active: Bool) {
        guard isShowcaseActive != active else { return }
        isShowcaseActive = active
        if isUsingMetal {
            metalView.setShowcase(active)
        } else {
            callPetMethod("setShowcase", args: [active])
        }
        if active {
            pausePatrol()
            patrolScheduleTimer?.invalidate()
        } else {
            cancelStageFXAndTrajectory(restoreOrigin: true)
            scheduleNextPatrol()
        }
        setBusyKeepingVisible(isShowcaseActive)
    }

    func setSpeaking(_ speaking: Bool) {
        setSpeechActive(speaking)
    }

    func setAudioAmplitude(_ amplitude: Double) {
        setSpeakingAmplitude(amplitude)
    }

    func setSpeakingAmplitude(_ amplitude: Double) {
        guard !isUsingMetal else { return }
        let clamped = max(0.0, min(1.0, amplitude))
        callPetMethod("setAmplitude", args: [clamped])
    }

    func triggerBurstEffect(_ kind: String) {
        if isUsingMetal {
            metalView.triggerBurstEffect(kind)
        } else if let payload = JSONBridge.dictToJSONString(["kind": kind]) {
            callPetMethodJSON("triggerEffect", jsonString: payload)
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
            callPetMethodJSON("setSceneOptions", jsonString: payload)
        }
    }

    func setChatterLevel(_ level: String) {
        let normalized = AppConfig.normalizeChatterLevel(level)
        self.chatterLevel = normalized
        if isUsingMetal {
            metalView.setChatterLevel(normalized)
        } else if let payload = JSONBridge.dictToJSONString(["chatterLevel": normalized]) {
            callPetMethodJSON("setChatterLevel", jsonString: payload)
        }
    }

    func setPackMeta(selfName: String, idleThoughts: [PackIdleThought]?, personaIdleThoughts: [String: [PackIdleThought]]? = nil) {
        let trimmed = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            self.packSelfName = trimmed
        }
        if let thoughts = idleThoughts {
            self.packIdleThoughts = thoughts
        }
        if let pThoughts = personaIdleThoughts {
            self.personaIdleThoughts = pThoughts
        }
        if isUsingMetal {
            metalView.setPackMeta(selfName: self.packSelfName, idleThoughts: self.packIdleThoughts, personaIdleThoughts: self.personaIdleThoughts)
            return
        }
        var dict: [String: Any] = ["selfName": self.packSelfName]
        if let data = try? JSONBridge.encoder.encode(self.packIdleThoughts),
           let arr = try? JSONSerialization.jsonObject(with: data) {
            dict["idleThoughts"] = arr
        }
        if let pData = try? JSONBridge.encoder.encode(self.personaIdleThoughts),
           let pObj = try? JSONSerialization.jsonObject(with: pData) {
            dict["personaIdleThoughts"] = pObj
        }
        if let payload = JSONBridge.dictToJSONString(dict) {
            callPetMethodJSON("setPackMeta", jsonString: payload)
        }
    }

    func resetAutonomousThoughtTimer() {
        if isUsingMetal {
            metalView.resetAutonomousThoughtTimer()
        } else {
            callPetMethod("resetThoughtTimer")
        }
    }

    func cycleNextDailyScene() {
        if isUsingMetal {
            metalView.cycleNextDailyScene()
        } else {
            callPetMethod("nextScene")
        }
    }

    func setQuotaButtonActive(_ active: Bool) {
        lastQuotaActive = active
        if isUsingMetal {
            metalView.setQuotaButtonActive(active)
        } else {
            callPetMethod("setQuotaActive", args: [active])
        }
    }

    func setVoiceChatAvailable(_ available: Bool) {
        lastVoiceChatAvailable = available
        if isUsingMetal {
            metalView.setVoiceChatAvailable(available)
        }
    }

    func setRealtimeVoiceConfigured(_ configured: Bool) {
        lastRealtimeVoiceConfigured = configured
        if isUsingMetal {
            metalView.setRealtimeVoiceConfigured(configured)
        }
    }

    func setSpeechActive(_ active: Bool) {
        lastSpeechActive = active
        if isUsingMetal {
            metalView.setSpeechActive(active)
        } else {
            callPetMethod("setSpeechActive", args: [active])
        }
    }

    func setTopPillMode(_ mode: String) {
        let norm = AppConfig.normalizeTopPillMode(mode)
        self.lastTopPillMode = norm
        if isUsingMetal {
            metalView.setTopPillMode(norm)
        }
    }

    func setManualMood(_ manualMood: String) {
        self.lastManualMood = manualMood
        if isUsingMetal {
            metalView.setManualMood(manualMood)
            return
        }
        if let payload = JSONBridge.dictToJSONString([
            "enabled": false,
            "topPillMode": manualMood.isEmpty ? "hidden" : "abnormal",
            "manualMood": manualMood
        ]) {
            callPetMethodJSON("setSystemState", jsonString: payload)
        }
    }

    func setFxLevel(_ level: String) {
        let normalized = AppConfig.normalizeFxLevel(level)
        self.lastFxLevel = normalized
        if normalized == "off" {
            cancelStageFXAndTrajectory(restoreOrigin: true)
        }
        if isUsingMetal {
            metalView.setFxLevel(normalized)
        } else if let payload = JSONBridge.dictToJSONString(["fxLevel": normalized]) {
            callPetMethodJSON("setFxLevel", jsonString: payload)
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

    func setTasksState(active: [ActiveSessionInfo], completed: [CompletedTaskInfo]) {
        self.lastActiveTasks = active
        self.lastCompletedTasks = completed
        if isUsingMetal {
            metalView.setTasksState(active: active, completed: completed)
            return
        }
        guard let aData = try? JSONBridge.encoder.encode(active),
              let cData = try? JSONBridge.encoder.encode(completed),
              let aObj = try? JSONSerialization.jsonObject(with: aData),
              let cObj = try? JSONSerialization.jsonObject(with: cData),
              let payload = JSONBridge.dictToJSONString(["active": aObj, "completed": cObj]) else {
            return
        }
        callPetMethodJSON("setTasksState", jsonString: payload)
    }

    func playMotionClip(_ clip: String, label: String? = nil) {
        // Preempt any running Stage FX / trajectory or autonomous patrol so manual playback reacts immediately.
        if isStageTrajectoryActive {
            cancelStageFXAndTrajectory(restoreOrigin: true)
        } else {
            stageFXController.cancelAll()
        }
        if behavior == .patrol {
            pausePatrol()
        }
        if isUsingMetal {
            metalView.playMotionClip(clip, label: label)
        } else if let payload = JSONBridge.dictToJSONString(["clip": clip, "label": label ?? clip]) {
            callPetMethodJSON("playMotionClip", jsonString: payload)
        }
    }

    func playMotionPreview(_ clip: String, label: String? = nil) {
        if isStageTrajectoryActive {
            cancelStageFXAndTrajectory(restoreOrigin: true)
        } else {
            stageFXController.cancelAll()
        }
        if behavior == .patrol {
            pausePatrol()
        }
        if isUsingMetal {
            metalView.playMotionPreview(clip, label: label)
        } else if let payload = JSONBridge.dictToJSONString(["clip": clip, "label": label ?? clip]) {
            callPetMethodJSON("playMotionClip", jsonString: payload)
        }
    }

    func pauseMotionPreview(label: String? = nil) {
        if isUsingMetal {
            metalView.pauseMotionPreview(label: label)
        }
    }

    func resumeMotionPreview(clip: String? = nil, label: String? = nil) {
        if isStageTrajectoryActive {
            cancelStageFXAndTrajectory(restoreOrigin: true)
        } else {
            stageFXController.cancelAll()
        }
        if behavior == .patrol {
            pausePatrol()
        }
        if isUsingMetal {
            metalView.resumeMotionPreview(clip: clip, label: label)
        } else if let clip = clip, !clip.isEmpty, let payload = JSONBridge.dictToJSONString(["clip": clip, "label": label ?? clip]) {
            callPetMethodJSON("playMotionClip", jsonString: payload)
        }
    }

    func stopMotionPreview(announce: Bool = false) {
        if isUsingMetal {
            metalView.stopMotionPreview(announce: announce)
        }
    }

    func setMotionPolicy(_ policy: PackMotionPolicy, packId: String, announce: Bool = false) {
        self.lastMotionPolicyPackId = packId
        self.lastMotionPolicy = policy
        if isUsingMetal {
            metalView.setMotionPolicy(policy, packId: packId, announce: announce)
        }
    }

    func setIdleMotionConfig(_ config: PackIdleMotionConfig, packId: String, announce: Bool = false) {
        self.lastIdleMotionPackId = packId
        self.lastIdleMotionConfig = config
        if isUsingMetal {
            metalView.setIdleMotionConfig(config, packId: packId, announce: announce)
        }
    }

    func setWorkMotionsOverride(_ clips: [String]?, packId: String, announce: Bool = false) {
        self.lastWorkMotionsPackId = packId
        self.lastWorkMotionsOverride = clips
        if isUsingMetal {
            metalView.setWorkMotionsOverride(clips, packId: packId, announce: announce)
        }
    }

    func setBusyMotionsOverride(_ clips: [String]?, packId: String, announce: Bool = false) {
        self.lastBusyMotionsPackId = packId
        self.lastBusyMotionsOverride = clips
        if isUsingMetal {
            metalView.setBusyMotionsOverride(clips, packId: packId, announce: announce)
        }
    }

    func popMoreContextMenu() {
        stageFXController.cancelAll()
        let targetView: NSView = isUsingMetal ? metalView : (webView ?? metalView)
        let screenPoint = NSEvent.mouseLocation
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        let rawLocal = targetView.convert(windowPoint, from: nil)
        let b = targetView.bounds
        let anchorPoint = NSPoint(
            x: min(max(rawLocal.x, b.minX + 4), max(b.minX + 4, b.maxX - 4)),
            y: min(max(rawLocal.y, b.minY + 4), max(b.minY + 4, b.maxY - 4))
        )
        let event = NSApp.currentEvent ?? NativeMetalPetView.fallbackContextEvent(in: panel, localPoint: anchorPoint)
        guard let event, let menu = onContextMenuRequested?(event) else { return }
        menu.popUp(positioning: nil, at: anchorPoint, in: targetView)
    }

    func setPeripherals(headphones: Bool, externalDisplay: Bool) {
        guard !isUsingMetal else { return }
        if let payload = JSONBridge.dictToJSONString([
            "headphones": headphones,
            "externalDisplay": externalDisplay
        ]) {
            callPetMethodJSON("setPeripherals", jsonString: payload)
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
                callPetMethod("setDragging", args: [false])
                callPetMethod("setDragVelocity", args: [0.0])
            }
            commitEdgeDock(edge: edge)
        }
    }

    private func cancelPendingEdgeDwell() {
        edgeDwellTimer?.invalidate()
        edgeDwellTimer = nil
        pendingDockEdge = .none
        railDragEdge = .none
        railDragScreen = nil
        railPeelBlendStartAt = 0
        railPeelBlendOffset = .zero
        if isUsingMetal {
            metalView.setEdgeRailSlide(edge: .none, pullProgress: 0, showPeelHint: false)
        }
        if isUsingMetal {
            metalView.setEdgeDwell(edge: .none, progress: 0, remainingSec: 0, edgeClipInset: 0)
        }
    }

    private func commitEdgeDock(edge: DockedEdge) {
        guard edge != .none else { return }
        cancelStageFXAndTrajectory(restoreOrigin: false)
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
            callPetMethod("setPeekSide", args: [edge.rawValue])
            callPetMethod("setPeeking", args: [true])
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
            callPetMethod("setPeekSide", args: [edge.rawValue])
            callPetMethod("setPeeking", args: [true])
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
        guard dockedEdge != .none, !isDragging, !isHovering, !isBusyKeepingVisible else { return }
        hidePeekTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hideToEdge()
            }
        }
    }

    private func hideToEdge() {
        guard dockedEdge != .none, !isDragging, !isPeekingHidden, !isHovering, !isBusyKeepingVisible else { return }
        cancelStageFXAndTrajectory(restoreOrigin: false)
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
            callPetMethod("setPeeking", args: [true])
        }
        animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y), duration: 0.28)
        setBehavior(dockedEdge == .left ? .peekLeft : .peekRight, facing: dockedEdge == .left ? 1 : -1)
    }

    func undockFromEdge() {
        guard dockedEdge != .none || isPeekingHidden else { return }
        hidePeekTimer?.invalidate()
        autoPeekReturnTimer?.invalidate()
        cancelPendingEdgeDwell()
        let edge = dockedEdge
        revealFromEdge(undock: true, insetX: 36.0)
        if let screen = screenContaining(frame: panel.frame) ?? NSScreen.main {
            let vf = screen.visibleFrame
            let targetX: CGFloat = (edge == .left)
                ? (vf.minX + 36.0)
                : (vf.maxX - panel.frame.width - 36.0)
            let clampedY = min(max(panel.frame.origin.y, vf.minY), vf.maxY - panel.frame.height)
            savePosition(origin: NSPoint(x: targetX, y: clampedY))
        } else {
            savePosition()
        }
    }

    private func revealFromEdge(undock: Bool = false, insetX: CGFloat = 8.0) {
        let edge = dockedEdge
        guard edge != .none || isPeekingHidden else { return }
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let frame = panel.frame
        isPeekingHidden = false
        if undock {
            dockedEdge = .none
            if isUsingMetal {
                metalView.setEdgeRailSlide(edge: .none, pullProgress: 0, showPeelHint: false)
                metalView.setEdgeDocked(false, edge: .none, peekingHidden: false)
            } else {
                callPetMethod("setPeekSide", args: ["none"])
            }
            onEdgeDockedChanged?(false)
        } else if isUsingMetal {
            metalView.setEdgeDocked(true, edge: edge, peekingHidden: false)
            metalView.playEdgeHangSwing(edge: edge, style: .peek)
        }

        let targetX: CGFloat
        if edge == .left || frame.minX < vf.minX {
            targetX = vf.minX + insetX
        } else {
            targetX = vf.maxX - frame.width - insetX
        }
        animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y), duration: 0.30)
        if !isUsingMetal {
            callPetMethod("setPeeking", args: [false])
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

    private func savePosition(origin: NSPoint? = nil) {
        let pt = origin ?? panel.frame.origin
        let defaults = UserDefaults.standard
        defaults.set(Double(pt.x), forKey: posXKey)
        defaults.set(Double(pt.y), forKey: posYKey)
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

    /// Keeps pet & edge-docked coordinates safely inside active displays when external monitors attach/detach.
    func reconcilePositionForCurrentScreens() {
        let frame = panel.frame
        let targetScreen = screenContaining(frame: frame) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen = targetScreen else { return }
        let vf = screen.visibleFrame
        let side = frame.size

        let targetOrigin: NSPoint
        if dockedEdge != .none {
            let y = min(max(frame.origin.y, vf.minY), max(vf.minY, vf.maxY - side.height))
            let x: CGFloat
            if isPeekingHidden {
                x = (dockedEdge == .left) ? (vf.minX - side.width * 0.44) : (vf.maxX - side.width * 0.56)
            } else {
                x = (dockedEdge == .left) ? (vf.minX + 8.0) : (vf.maxX - side.width - 8.0)
            }
            targetOrigin = NSPoint(x: x, y: y)
        } else {
            targetOrigin = clampOriginStrictlyInsideVisibleFrame(frame.origin, size: side, visibleFrame: vf)
        }

        if abs(targetOrigin.x - frame.origin.x) > 1.0 || abs(targetOrigin.y - frame.origin.y) > 1.0 {
            panel.setFrameOrigin(targetOrigin)
            savePosition(origin: targetOrigin)
            onFrameChanged?(panel.frame)
        }
    }

    private func screenContaining(frame: NSRect) -> NSScreen? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) })
    }

    // MARK: - Full-Screen Stage FX & 60fps Trajectory Driver

    private func clampOriginStrictlyInsideVisibleFrame(_ origin: NSPoint, size: NSSize, visibleFrame vf: NSRect) -> NSPoint {
        let minX = vf.minX
        let maxX = max(minX, vf.maxX - size.width)
        let minY = vf.minY
        let maxY = max(minY, vf.maxY - size.height)
        return NSPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }

    func cancelStageFXAndTrajectory(restoreOrigin: Bool) {
        trajectorySeq &+= 1
        trajectoryDelayWorkItem?.cancel()
        trajectoryDelayWorkItem = nil
        trajectoryTimer?.invalidate()
        trajectoryTimer = nil

        let wasMoving = isStageTrajectoryActive
        let savedOrigin = stageTrajectoryOrigin
        let savedVF = stageTrajectoryVisibleFrame

        isStageTrajectoryActive = false
        stageTrajectoryMove = ""
        stageTrajectoryPhaseFired.removeAll()
        stageTrajectoryScreen = nil

        stageFXController.cancelAll()

        if panel.alphaValue < 0.999 {
            panel.alphaValue = 1.0
        }
        metalView.setStageFlipXOverride(nil)
        metalView.setStageAirborne(false)

        if wasMoving {
            if restoreOrigin && savedVF.width > 0 && savedVF.height > 0 {
                let clamped = clampOriginStrictlyInsideVisibleFrame(savedOrigin, size: panel.frame.size, visibleFrame: savedVF)
                panel.setFrameOrigin(clamped)
            } else if let screen = screenContaining(frame: panel.frame) ?? NSScreen.main {
                let clamped = clampOriginStrictlyInsideVisibleFrame(panel.frame.origin, size: panel.frame.size, visibleFrame: screen.visibleFrame)
                panel.setFrameOrigin(clamped)
            }
            onFrameChanged?(panel.frame)
            scheduleNextPatrol()
        }
    }

    private func handleStageFXTriggered(clipName: String, spec: StageFXSpec) {
        guard isVisible, !isDragging, !isPeekingHidden, lastFxLevel != "off" else { return }
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let fxCooldownKey = "\(packId):\(clipName)"
        let bypassCooldown = isShowcaseActive || metalView.isManualPreviewActive
        guard StageFXCooldownPolicy.shouldTrigger(
            now: now,
            lastTriggeredAt: lastStageFXTriggeredAt[fxCooldownKey],
            fxLevel: lastFxLevel,
            bypassCooldown: bypassCooldown
        ) else {
            return
        }

        let effectKey = (spec.effectKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let moveKey = (spec.move ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard spec.hasVisualEffect || !moveKey.isEmpty else { return }
        lastStageFXTriggeredAt[fxCooldownKey] = now

        // Cancel any previous stage FX cleanly; if already mid-trajectory, snap cleanly back to origin before relaunching
        if isStageTrajectoryActive {
            cancelStageFXAndTrajectory(restoreOrigin: true)
        } else {
            stageFXController.cancelAll()
        }

        // Strict edge-dock safety guard: skip window-moving trajectories while docked,
        // while still allowing non-moving beams/bolts/fireflies when unlocked & visible.
        let allowMove = !moveKey.isEmpty && dockedEdge == .none && pendingDockEdge == .none

        let frame = panel.frame
        let vf = screen.visibleFrame
        let rightRoom = vf.maxX - frame.midX
        let leftRoom = frame.midX - vf.minX
        let openDir: CGFloat = (rightRoom >= leftRoom) ? 1.0 : -1.0

        var computedAnchor: NSPoint? = nil
        if allowMove {
            computedAnchor = computeTrajectoryAnchor(move: moveKey, frame: frame, vf: vf, openDir: openDir)
        }

        // Start full-screen visual FX overlay (unless teleport_hop / hero_drop drives its own timed phase bursts)
        let isVortexPreset = (spec.primitive == .pulseRing && spec.variant == .vortex)
            || effectKey == "wanda_teleport"
            || effectKey == "vortex-burst"
            || effectKey == "vortex_burst"
        let isGroundShockwavePreset = (spec.primitive == .pulseRing && spec.variant == .groundShockwave)
            || effectKey == "hero_slam"
            || effectKey == "ground-shockwave"
            || effectKey == "ground_shockwave"
        let deferredByMove = allowMove && (
            (moveKey == "teleport_hop" && isVortexPreset) ||
            (moveKey == "hero_drop" && isGroundShockwavePreset)
        )
        if spec.hasVisualEffect && !deferredByMove {
            let isRadarFacing = (spec.primitive == .radarScan)
                || effectKey == "lidar-sweep"
                || effectKey == "lidar_sweep"
            let effectFacing: Int = isRadarFacing
                ? (metalView.isHorizontallyFlipped ? 1 : -1)
                : (openDir >= 0 ? 1 : -1)
            stageFXController.playEffect(
                spec,
                petFrame: frame,
                petWindowNumber: panel.windowNumber,
                screen: screen,
                facing: effectFacing,
                anchorScreenPoint: computedAnchor
            )
        }

        guard allowMove else { return }

        let delaySec = max(0.0, min(2.0, spec.delaySec))
        let durationSec = max(0.9, min(4.2, spec.durationSec))

        trajectorySeq &+= 1
        let mySeq = trajectorySeq

        let launchMove: @MainActor () -> Void = { [weak self] in
            guard let self = self, self.trajectorySeq == mySeq else { return }
            guard self.isVisible, !self.isDragging, self.dockedEdge == .none else { return }
            self.startStageTrajectory(
                move: moveKey,
                effectName: effectKey.isEmpty ? spec.primitive.rawValue : effectKey,
                duration: durationSec,
                colorHex: spec.primaryColorHex,
                screen: screen,
                openDir: openDir,
                anchor: computedAnchor
            )
        }

        if delaySec > 0.01 {
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self = self, self.trajectorySeq == mySeq else { return }
                    launchMove()
                }
            }
            trajectoryDelayWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: work)
        } else {
            launchMove()
        }
    }

    private func computeTrajectoryAnchor(move: String, frame: NSRect, vf: NSRect, openDir: CGFloat) -> NSPoint? {
        switch move {
        case "web_swing":
            let span = min(max(vf.width * 0.52, 420.0), vf.width * 0.62)
            let rawAnchorX = frame.midX + openDir * (span * 0.50)
            let clampedAnchorX = min(max(rawAnchorX, vf.minX + frame.width * 0.6), vf.maxX - frame.width * 0.6)
            return NSPoint(x: clampedAnchorX, y: vf.maxY - 2.0)
        case "grapple_zip":
            let span = min(max(vf.width * 0.48, 380.0), vf.width * 0.60)
            let rawAnchorX = frame.midX + openDir * span
            let clampedAnchorX = min(max(rawAnchorX, vf.minX + 36.0), vf.maxX - 36.0)
            return NSPoint(x: clampedAnchorX, y: vf.maxY - 4.0)
        default:
            return nil
        }
    }

    private func startStageTrajectory(
        move: String,
        effectName: String,
        duration: TimeInterval,
        colorHex: String?,
        screen: NSScreen,
        openDir: CGFloat,
        anchor: NSPoint?
    ) {
        pausePatrol()
        stopActivePhysics()
        patrolScheduleTimer?.invalidate()
        patrolScheduleTimer = nil

        let vf = screen.visibleFrame
        let origin = clampOriginStrictlyInsideVisibleFrame(panel.frame.origin, size: panel.frame.size, visibleFrame: vf)
        let size = panel.frame.size

        isStageTrajectoryActive = true
        stageTrajectoryMove = move
        stageTrajectoryEffectName = effectName
        stageTrajectoryColorHex = colorHex
        stageTrajectoryStartAt = ProcessInfo.processInfo.systemUptime
        stageTrajectoryLastTick = stageTrajectoryStartAt
        stageTrajectoryDuration = duration
        stageTrajectoryOrigin = origin
        stageTrajectoryOpenDir = openDir
        stageTrajectoryVisibleFrame = vf
        stageTrajectoryScreen = screen
        stageTrajectoryLastX = origin.x
        stageTrajectoryFacing = openDir >= 0 ? 1 : -1
        stageTrajectoryPhaseFired.removeAll()

        // Precompute destination / anchor points clamped strictly inside screen.visibleFrame
        switch move {
        case "fly_loop":
            let spanX = min(max(vf.width * 0.58, 440.0), vf.width * 0.70)
            let liftY = min(max(vf.height * 0.48, 280.0), vf.height * 0.64)
            stageTrajectoryTarget = clampOriginStrictlyInsideVisibleFrame(
                NSPoint(x: origin.x + openDir * spanX, y: origin.y + liftY),
                size: size,
                visibleFrame: vf
            )
            metalView.setStageAirborne(true)
            metalView.setStageFlipXOverride(openDir < 0)

        case "web_swing":
            let spanX = min(max(vf.width * 0.52, 400.0), vf.width * 0.60)
            let liftY = min(max(vf.height * 0.34, 220.0), vf.height * 0.48)
            stageTrajectoryTarget = clampOriginStrictlyInsideVisibleFrame(
                NSPoint(x: origin.x + openDir * spanX, y: origin.y + liftY),
                size: size,
                visibleFrame: vf
            )
            stageTrajectoryAnchor = anchor ?? NSPoint(x: (origin.x + stageTrajectoryTarget.x + size.width) * 0.5, y: vf.maxY - 2.0)
            metalView.setStageAirborne(true)
            metalView.setStageFlipXOverride(openDir < 0)

        case "teleport_hop":
            let hopX = min(max(vf.width * 0.44, 340.0), vf.width * 0.56)
            let hopY = min(140.0, max(50.0, vf.height * 0.14))
            stageTrajectoryTarget = clampOriginStrictlyInsideVisibleFrame(
                NSPoint(x: origin.x + openDir * hopX, y: origin.y + hopY),
                size: size,
                visibleFrame: vf
            )

        case "grapple_zip":
            let spanX = min(max(vf.width * 0.46, 360.0), vf.width * 0.58)
            let liftY = min(max(vf.height * 0.54, 300.0), vf.height * 0.68)
            stageTrajectoryTarget = clampOriginStrictlyInsideVisibleFrame(
                NSPoint(x: origin.x + openDir * spanX, y: origin.y + liftY),
                size: size,
                visibleFrame: vf
            )
            stageTrajectoryAnchor = anchor ?? NSPoint(x: stageTrajectoryTarget.x + size.width * 0.5, y: vf.maxY - 4.0)
            metalView.setStageAirborne(true)
            metalView.setStageFlipXOverride(openDir < 0)

        case "hero_drop":
            let liftY = min(max(vf.height * 0.36, 240.0), 380.0)
            stageTrajectoryTarget = clampOriginStrictlyInsideVisibleFrame(
                NSPoint(x: origin.x, y: origin.y + liftY),
                size: size,
                visibleFrame: vf
            )
            metalView.setStageAirborne(true)

        default:
            isStageTrajectoryActive = false
            return
        }

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepStageTrajectory()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trajectoryTimer = timer
        stepStageTrajectory()
    }

    private func stepStageTrajectory() {
        guard isStageTrajectoryActive, !isDragging, isVisible, dockedEdge == .none else {
            cancelStageFXAndTrajectory(restoreOrigin: false)
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let dt = max(0.001, min(0.05, now - stageTrajectoryLastTick))
        stageTrajectoryLastTick = now

        let elapsed = now - stageTrajectoryStartAt
        let t = max(0.0, min(1.0, elapsed / max(0.2, stageTrajectoryDuration)))
        let vf = stageTrajectoryVisibleFrame
        let size = panel.frame.size
        let origin = stageTrajectoryOrigin
        let target = stageTrajectoryTarget
        let screen = stageTrajectoryScreen ?? screenContaining(frame: panel.frame) ?? NSScreen.main

        var nextPos = origin

        switch stageTrajectoryMove {
        case "fly_loop":
            // Sweeping supersonic figure-arc loop: fast diagonal launch -> high banking sweep -> graceful dive back to origin
            let theta = CGFloat(t) * .pi
            let dx = target.x - origin.x
            let dy = target.y - origin.y
            // Smooth forward-and-back horizontal sweep with slight figure-8 loop curve
            let xCurve = pow(sin(theta), 0.88)
            let yCurve = sin(theta) + 0.24 * sin(theta * 2.0)
            nextPos = NSPoint(
                x: origin.x + dx * xCurve,
                y: origin.y + max(0.0, dy * yCurve)
            )
            // Mid-flight sonic boom burst near peak speed / turnaround
            if t >= 0.44 && !stageTrajectoryPhaseFired.contains(1) {
                stageTrajectoryPhaseFired.insert(1)
                stageFXController.triggerSonicBoom(at: panel.frame, colorHex: stageTrajectoryColorHex)
            }
            if t >= 0.86 && !stageTrajectoryPhaseFired.contains(2) {
                stageTrajectoryPhaseFired.insert(2)
                stageFXController.finishLiveTrailEmission()
            }

        case "web_swing":
            // Natural pendulum arc: quick launch -> sweeping forward swing -> sweeping return swing -> crisp drop landing
            let dx = target.x - origin.x
            let dy = target.y - origin.y
            if t < 0.14 {
                let p = CGFloat(t / 0.14)
                let ease = p * p * (3.0 - 2.0 * p)
                nextPos = NSPoint(x: origin.x + dx * 0.06 * ease, y: origin.y + 42.0 * ease)
            } else if t < 0.56 {
                // Forward pendulum sweep dipping low in the middle and rising high on the far end
                let p = CGFloat((t - 0.14) / 0.42)
                let ease = 0.5 - 0.5 * cos(p * .pi)
                let dip = -sin(p * .pi) * min(90.0, dy * 0.35)
                nextPos = NSPoint(
                    x: origin.x + dx * (0.06 + 0.94 * ease),
                    y: origin.y + 42.0 * (1.0 - ease) + dy * ease + max(0.0, dip + 48.0) - 48.0
                )
            } else if t < 0.90 {
                // Return pendulum sweep back toward origin
                let p = CGFloat((t - 0.56) / 0.34)
                let ease = 0.5 - 0.5 * cos(p * .pi)
                let dip = -sin(p * .pi) * min(75.0, dy * 0.28)
                nextPos = NSPoint(
                    x: target.x - dx * ease,
                    y: origin.y + dy * (1.0 - ease) + 28.0 * ease + dip * 0.5
                )
            } else {
                // Crisp release drop & soft settle onto origin
                let p = CGFloat((t - 0.90) / 0.10)
                let ease = 1.0 - pow(1.0 - p, 2.0)
                let settleBounce = sin(p * .pi) * 8.0 * (1.0 - p)
                nextPos = NSPoint(
                    x: origin.x,
                    y: origin.y + 28.0 * (1.0 - ease) + settleBounce
                )
                if !stageTrajectoryPhaseFired.contains(1) {
                    stageTrajectoryPhaseFired.insert(1)
                    stageFXController.finishLiveTrailEmission()
                }
            }

        case "teleport_hop":
            // Phase 1 (0..0.18): crimson departure vortex + rapid fade-out
            // Phase 2 (0.18..0.36): instant jump + arrival vortex + materialize
            // Phase 3 (0.36..0.76): ~0.6s hovering pose at open spot
            // Phase 4 (0.76..1.00): quick return blink back to origin
            if t < 0.18 {
                if !stageTrajectoryPhaseFired.contains(1) {
                    stageTrajectoryPhaseFired.insert(1)
                    if let sc = screen {
                        stageFXController.triggerTeleportBurst(
                            at: panel.frame,
                            screen: sc,
                            petWindowNumber: panel.windowNumber,
                            colorHex: stageTrajectoryColorHex,
                            isArrival: false
                        )
                    }
                }
                let p = CGFloat(t / 0.18)
                panel.alphaValue = max(0.0, 1.0 - p * p)
                nextPos = NSPoint(x: origin.x, y: origin.y + p * 14.0)
            } else if t < 0.36 {
                let p = CGFloat((t - 0.18) / 0.18)
                nextPos = target
                if !stageTrajectoryPhaseFired.contains(2) {
                    stageTrajectoryPhaseFired.insert(2)
                    panel.setFrameOrigin(clampOriginStrictlyInsideVisibleFrame(target, size: size, visibleFrame: vf))
                    if let sc = screen {
                        stageFXController.triggerTeleportBurst(
                            at: panel.frame,
                            screen: sc,
                            petWindowNumber: panel.windowNumber,
                            colorHex: stageTrajectoryColorHex,
                            isArrival: true
                        )
                    }
                }
                panel.alphaValue = min(1.0, p)
                metalView.setStageAirborne(target.y > vf.minY + 12.0)
            } else if t < 0.76 {
                // ~0.6s levitating pause at arrival spot
                let p = CGFloat((t - 0.36) / 0.40)
                panel.alphaValue = 1.0
                nextPos = NSPoint(x: target.x, y: target.y + sin(p * .pi * 2.0) * 6.0)
            } else if t < 0.88 {
                if !stageTrajectoryPhaseFired.contains(3) {
                    stageTrajectoryPhaseFired.insert(3)
                    if let sc = screen {
                        stageFXController.triggerTeleportBurst(
                            at: panel.frame,
                            screen: sc,
                            petWindowNumber: panel.windowNumber,
                            colorHex: stageTrajectoryColorHex,
                            isArrival: false
                        )
                    }
                }
                let p = CGFloat((t - 0.76) / 0.12)
                panel.alphaValue = max(0.0, 1.0 - p)
                nextPos = target
            } else {
                let p = CGFloat((t - 0.88) / 0.12)
                nextPos = origin
                if !stageTrajectoryPhaseFired.contains(4) {
                    stageTrajectoryPhaseFired.insert(4)
                    panel.setFrameOrigin(clampOriginStrictlyInsideVisibleFrame(origin, size: size, visibleFrame: vf))
                    if let sc = screen {
                        stageFXController.triggerTeleportBurst(
                            at: panel.frame,
                            screen: sc,
                            petWindowNumber: panel.windowNumber,
                            colorHex: stageTrajectoryColorHex,
                            isArrival: true
                        )
                    }
                }
                panel.alphaValue = min(1.0, p)
                metalView.setStageAirborne(false)
            }

        case "grapple_zip":
            // 0..0.15: grapple fires up; 0.15..0.52: fast diagonal zip; 0.52..0.64: aerial apex;
            // 0.64..0.90: athletic dive back to origin; 0.90..1.00: crisp superhero landing bounce
            let dx = target.x - origin.x
            let dy = target.y - origin.y
            if t < 0.15 {
                let p = CGFloat(t / 0.15)
                nextPos = NSPoint(x: origin.x, y: origin.y + 12.0 * sin(p * .pi))
            } else if t < 0.52 {
                let p = CGFloat((t - 0.15) / 0.37)
                let ease = p < 0.5 ? 4.0 * p * p * p : 1.0 - pow(-2.0 * p + 2.0, 3.0) / 2.0
                nextPos = NSPoint(x: origin.x + dx * ease, y: origin.y + dy * ease)
            } else if t < 0.64 {
                let p = CGFloat((t - 0.52) / 0.12)
                nextPos = NSPoint(x: target.x, y: target.y + sin(p * .pi) * 18.0)
            } else if t < 0.90 {
                let p = CGFloat((t - 0.64) / 0.26)
                let easeX = p * p * (3.0 - 2.0 * p)
                let easeY = pow(p, 1.8)
                nextPos = NSPoint(x: target.x - dx * easeX, y: target.y - dy * easeY)
            } else {
                let p = CGFloat((t - 0.90) / 0.10)
                if !stageTrajectoryPhaseFired.contains(1) {
                    stageTrajectoryPhaseFired.insert(1)
                    stageFXController.finishLiveTrailEmission()
                    if let sc = screen {
                        stageFXController.triggerGroundImpact(
                            at: NSRect(origin: origin, size: size),
                            screen: sc,
                            petWindowNumber: panel.windowNumber,
                            colorHex: stageTrajectoryColorHex ?? "#60A5FA"
                        )
                    }
                }
                let bounce = abs(sin(p * .pi)) * 12.0 * (1.0 - p)
                nextPos = NSPoint(x: origin.x, y: origin.y + bounce)
            }

        case "hero_drop":
            // 0..0.30: quick upward zip; 0.30..0.44: hang apex; 0.44..0.64: fast vertical slam; 0.64..1.00: damped ground bounce
            let lift = target.y - origin.y
            if t < 0.30 {
                let p = CGFloat(t / 0.30)
                let ease = 1.0 - pow(1.0 - p, 2.6)
                nextPos = NSPoint(x: origin.x, y: origin.y + lift * ease)
            } else if t < 0.44 {
                let p = CGFloat((t - 0.30) / 0.14)
                nextPos = NSPoint(x: origin.x, y: target.y + sin(p * .pi) * 10.0)
            } else if t < 0.64 {
                let p = CGFloat((t - 0.44) / 0.20)
                let slam = pow(p, 2.4)
                nextPos = NSPoint(x: origin.x, y: target.y - lift * slam)
            } else {
                let p = CGFloat((t - 0.64) / 0.36)
                if !stageTrajectoryPhaseFired.contains(1) {
                    stageTrajectoryPhaseFired.insert(1)
                    if let sc = screen {
                        stageFXController.triggerGroundImpact(
                            at: NSRect(origin: origin, size: size),
                            screen: sc,
                            petWindowNumber: panel.windowNumber,
                            colorHex: stageTrajectoryColorHex ?? "#F59E0B"
                        )
                    }
                }
                let dampedBounce = abs(sin(p * .pi * 2.0)) * CGFloat(exp(-Double(p) * 4.2)) * 20.0
                nextPos = NSPoint(x: origin.x, y: origin.y + dampedBounce)
            }

        default:
            break
        }

        let clamped = clampOriginStrictlyInsideVisibleFrame(nextPos, size: size, visibleFrame: vf)

        // Auto-flip character facing along horizontal velocity (with deadzone to prevent jitter at turnarounds)
        if stageTrajectoryMove == "fly_loop" || stageTrajectoryMove == "web_swing" || stageTrajectoryMove == "grapple_zip" {
            let vx = (clamped.x - stageTrajectoryLastX) / CGFloat(dt)
            if vx > 45.0 {
                stageTrajectoryFacing = 1
                metalView.setStageFlipXOverride(false)
            } else if vx < -45.0 {
                stageTrajectoryFacing = -1
                metalView.setStageFlipXOverride(true)
            }
        }
        stageTrajectoryLastX = clamped.x

        panel.setFrameOrigin(clamped)
        stageFXController.updateLivePetFrame(panel.frame, facing: stageTrajectoryFacing)
        onFrameChanged?(panel.frame)

        if t >= 1.0 {
            finishStageTrajectoryCleanly()
        }
    }

    private func finishStageTrajectoryCleanly() {
        trajectoryTimer?.invalidate()
        trajectoryTimer = nil
        isStageTrajectoryActive = false

        let vf = stageTrajectoryVisibleFrame
        if vf.width > 0 && vf.height > 0 {
            let finalOrigin = clampOriginStrictlyInsideVisibleFrame(stageTrajectoryOrigin, size: panel.frame.size, visibleFrame: vf)
            panel.setFrameOrigin(finalOrigin)
        }
        panel.alphaValue = 1.0
        metalView.setStageFlipXOverride(nil)
        metalView.setStageAirborne(false)
        stageTrajectoryMove = ""
        stageTrajectoryPhaseFired.removeAll()
        stageTrajectoryScreen = nil

        onFrameChanged?(panel.frame)
        scheduleNextPatrol()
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
        case "toggleChatMode", "realtimeVoice":
            onRealtimeVoiceEntryRequested?()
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

    private func callJS(_ script: String, arguments: [String: Any] = [:]) {
        guard !isUsingMetal else { return }
        guard isWebLoaded, let wv = webView else {
            pendingJS.append(PendingJSCall(script: script, arguments: arguments))
            return
        }
        wv.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page, completionHandler: nil)
    }

    private func callPetMethod(_ method: String, args: [Any] = []) {
        let js = "const fn = window.agyPet && window.agyPet[method]; if (typeof fn === 'function') { fn(...args); }"
        callJS(js, arguments: ["method": method, "args": args])
    }

    private func callPetMethodJSON(_ method: String, jsonString: String) {
        let js = "try { const fn = window.agyPet && window.agyPet[method]; if (typeof fn === 'function') { fn(JSON.parse(raw)); } } catch {}"
        callJS(js, arguments: ["method": method, "raw": jsonString])
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isUsingMetal else { return }
        isWebLoaded = true
        let queued = pendingJS
        pendingJS.removeAll()
        for call in queued {
            webView.callAsyncJavaScript(call.script, arguments: call.arguments, in: nil, in: .page, completionHandler: nil)
        }
        callPetMethod("setScale", args: [scale])
        setSceneOptions(sceneBackground: sceneBackgroundEnabled, autonomousLife: autonomousLifeEnabled)
        setChatterLevel(chatterLevel)
        setPackMeta(selfName: packSelfName, idleThoughts: packIdleThoughts, personaIdleThoughts: personaIdleThoughts)
        setIdleMotionConfig(lastIdleMotionConfig, packId: lastIdleMotionPackId.isEmpty ? packId : lastIdleMotionPackId, announce: false)
        if let payload = JSONBridge.dictToJSONString(["packId": packId, "baseUrl": AgyPetSchemeHandler.origin]) {
            callPetMethodJSON("loadPack", jsonString: payload)
        }
        setState(currentState)
        setManualMood(lastManualMood)
        setFxLevel(lastFxLevel)
        setMotionSpeed(lastMotionSpeed)
        setTasksState(active: lastActiveTasks, completed: lastCompletedTasks)
        setSpeechActive(lastSpeechActive)
        setQuotaButtonActive(lastQuotaActive)
        if shouldPauseRender {
            callPetMethod("setRenderPaused", args: [true])
        } else {
            scheduleNextPatrol(delayRange: 4.5...9.0)
        }
    }
}
