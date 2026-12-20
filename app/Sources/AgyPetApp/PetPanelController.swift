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
    let webView: PetInteractiveWebView

    private let baseCanvasSize: CGFloat = 220.0 // Clean pure-transparent desktop pet canvas
    private(set) var scale: Double = 1.0
    private(set) var packId: String = "dafeiyu"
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
    private var hidePeekTimer: Timer?
    private var isManuallyHidden = false
    private var isAutoHidden = false

    // Shimeji Desktop Physics & Autonomous Patrol State
    private var behavior: ShimejiBehavior = .none
    private var facing: Int = 1 // 1 = right, -1 = left
    private var isDragging = false
    private var lastDragTimestamp: TimeInterval = 0
    private var lastDragOrigin: NSPoint = .zero
    private var smoothedDragVx: CGFloat = 0
    private var smoothedDragVy: CGFloat = 0

    // 60Hz active physics timer (runs ONLY during patrol/scamper/falling; 0% CPU when idle!)
    private var physicsTimer: Timer?
    private var lastPhysicsTick: TimeInterval = 0
    private var patrolScheduleTimer: Timer?
    private var landSettleTimer: Timer?
    private var autoPeekReturnTimer: Timer?

    // Patrol & Dodge kinematics (smooth trapezoidal ease-in/ease-out)
    private var patrolStartX: CGFloat = 0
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

    private let posXKey = "agypet.pet.originX"
    private let posYKey = "agypet.pet.originY"
    private let dockKey = "agypet.pet.dockedEdge"

    var onFrameChanged: ((NSRect) -> Void)?
    var onScaleChangedByGesture: ((Double) -> Void)?
    var onInteract: ((String, Int) -> Void)?
    var onVoicePress: ((VoiceHotkeyMode) -> Void)?
    var onVoiceRelease: ((VoiceHotkeyMode) -> Void)?
    var onToggleChatModeRequested: (() -> Void)?
    var onQuickQuotaRequested: (() -> Void)?
    var onQuotaHoverChanged: ((Bool) -> Void)?
    var onPetHoverChanged: ((Bool) -> Void)?
    var onOpenSettingsRequested: (() -> Void)?
    var onToggleShowcaseRequested: (() -> Void)?
    var onStopSpeechRequested: (() -> Void)?
    var onToggleSceneBackgroundRequested: (() -> Void)?
    var onNextPackRequested: (() -> Void)?
    var onSystemMonitorRequested: (() -> Void)?
    var onOpenMoreMenuRequested: (() -> Void)?
    var onAckTasksRequested: (() -> Void)?
    var onAutonomousThought: ((_ icon: String, _ text: String, _ durationMs: Int) -> Void)?
    var onPackTransitionEvent: ((_ phase: String, _ packId: String, _ switchId: String) -> Void)?
    var onContextMenuRequested: ((NSEvent) -> NSMenu?)?

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: baseCanvasSize, height: baseCanvasSize)
        self.panel = OverlayPanel(contentRect: initialRect)
        var messageHandlerRef: ((String, Any) -> Void)?
        self.webView = PetInteractiveWebView(frame: NSRect(origin: .zero, size: initialRect.size)) { name, body in
            messageHandlerRef?(name, body)
        }
        super.init()

        messageHandlerRef = { [weak self] name, body in
            Task { @MainActor [weak self] in
                self?.handleJSMessage(name: name, body: body)
            }
        }

        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        panel.contentView = webView

        wireWebViewCallbacks()
        restoreSavedPosition()
        loadHTML()
        startGlobalMouseTracking()
    }

    deinit {
        if let gm = globalMouseMonitor {
            NSEvent.removeMonitor(gm)
        }
        if let lm = localMouseMonitor {
            NSEvent.removeMonitor(lm)
        }
    }

    func stopMouseTracking() {
        stopAllPhysicsAndTimers()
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
        physicsTimer?.invalidate()
        physicsTimer = nil
        patrolScheduleTimer?.invalidate()
        patrolScheduleTimer = nil
        landSettleTimer?.invalidate()
        landSettleTimer = nil
        autoPeekReturnTimer?.invalidate()
        autoPeekReturnTimer = nil
    }

    private func startGlobalMouseTracking() {
        if let gm = globalMouseMonitor { NSEvent.removeMonitor(gm); globalMouseMonitor = nil }
        if let lm = localMouseMonitor { NSEvent.removeMonitor(lm); localMouseMonitor = nil }
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pushGlobalMouseGaze()
            }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.pushGlobalMouseGaze()
            }
            return event
        }
    }

    private func pushGlobalMouseGaze() {
        guard isVisible, isWebLoaded else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPointerPushAt >= 0.033 else { return } // ~30Hz throttle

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

    private func wireWebViewCallbacks() {
        webView.onContextMenuRequested = { [weak self] event in
            return self?.onContextMenuRequested?(event)
        }

        webView.onDragBegan = { [weak self] in
            guard let self = self else { return }
            self.stopActivePhysics()
            self.patrolScheduleTimer?.invalidate()
            self.landSettleTimer?.invalidate()
            self.autoPeekReturnTimer?.invalidate()
            self.hidePeekTimer?.invalidate()
            self.isPeekingHidden = false
            self.dockedEdge = .none
            self.isDragging = true
            self.lastDragTimestamp = ProcessInfo.processInfo.systemUptime
            self.lastDragOrigin = self.panel.frame.origin
            self.smoothedDragVx = 0
            self.smoothedDragVy = 0
            self.evalJS("window.agyPet && window.agyPet.setDragging(true)")
            self.evalJS("window.agyPet && window.agyPet.setPeekSide('none')")
            self.evalJS("window.agyPet && window.agyPet.setPeeking(false)")
            self.setBehavior(.dragged, facing: self.facing)
        }

        webView.onDragMoved = { [weak self] proposedOrigin in
            guard let self = self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let dt = max(0.004, min(0.1, now - self.lastDragTimestamp))
            let prevOrigin = self.panel.frame.origin
            let clamped = self.clampOriginForDrag(proposedOrigin)
            let dx = clamped.x - prevOrigin.x
            let dy = clamped.y - prevOrigin.y

            let instVx = dx / CGFloat(dt)
            let instVy = dy / CGFloat(dt)
            self.smoothedDragVx = self.smoothedDragVx * 0.65 + instVx * 0.35
            self.smoothedDragVy = self.smoothedDragVy * 0.65 + instVy * 0.35
            self.lastDragTimestamp = now
            self.lastDragOrigin = clamped

            if abs(self.smoothedDragVx) > 220 {
                self.facing = self.smoothedDragVx >= 0 ? 1 : -1
            }

            self.panel.setFrameOrigin(clamped)
            self.evalJS("window.agyPet && window.agyPet.setDragVelocity(\(String(format: "%.1f", self.smoothedDragVx)))")
            self.evalJS("window.agyPet && window.agyPet.onDragDelta(\(String(format: "%.2f", dx)), \(String(format: "%.2f", -dy)))")
            self.onFrameChanged?(self.panel.frame)
        }

        webView.onDragEnded = { [weak self] in
            guard let self = self else { return }
            self.isDragging = false
            self.evalJS("window.agyPet && window.agyPet.setDragging(false)")
            self.evalJS("window.agyPet && window.agyPet.setDragVelocity(0)")

            if self.tryDockEdgePeekOnRelease() {
                self.savePosition()
                self.onFrameChanged?(self.panel.frame)
                return
            }

            // Gravity drop if released above the bottom edge!
            let frame = self.panel.frame
            if let screen = self.screenContaining(frame: frame) ?? NSScreen.main {
                let vf = screen.visibleFrame
                if self.patrolEnabled && frame.minY > vf.minY + 10.0 {
                    let throwVx = max(-900, min(900, self.smoothedDragVx * 0.45))
                    let throwVy = max(-400, min(420, self.smoothedDragVy * 0.25))
                    self.startGravityDrop(vx: throwVx, vy: throwVy)
                    return
                }
                if abs(frame.minY - vf.minY) <= 10.0 && frame.minY != vf.minY {
                    self.panel.setFrameOrigin(NSPoint(x: frame.origin.x, y: vf.minY))
                }
            }

            self.setBehavior(.none, facing: self.facing)
            self.savePosition()
            self.onFrameChanged?(self.panel.frame)
            self.scheduleNextPatrol()
        }

        webView.onCommandScrollZoom = { [weak self] delta in
            guard let self = self else { return }
            let next = ScalePreset.clamp(self.scale + Double(delta))
            guard abs(next - self.scale) >= 0.01 else { return }
            self.setScale(next, notifyGesture: true)
        }

        webView.onHoverChanged = { [weak self] hovering in
            guard let self = self else { return }
            self.isHovering = hovering
            self.onPetHoverChanged?(hovering)
            self.evalJS("window.agyPet && window.agyPet.setHover(\(hovering ? "true" : "false"))")
            if hovering {
                self.hidePeekTimer?.invalidate()
                self.autoPeekReturnTimer?.invalidate()
                if self.behavior == .patrol {
                    self.pausePatrol()
                }
                if self.isPeekingHidden {
                    self.revealFromEdge()
                }
            } else {
                if self.isHoveringQuotaButton {
                    self.isHoveringQuotaButton = false
                    self.onQuotaHoverChanged?(false)
                }
                if self.dockedEdge != .none {
                    self.scheduleEdgePeekIfDocked()
                } else {
                    self.scheduleNextPatrol()
                }
            }
        }

        webView.onPointerMoved = { [weak self] nx, ny in
            guard let self = self else { return }
            self.evalJS("window.agyPet && window.agyPet.setPointer(\(String(format: "%.3f", nx)), \(String(format: "%.3f", ny)))")
        }
    }

    private func loadHTML() {
        if let url = WebResources.url(forPage: "pet.html") {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    // MARK: - Behavior Bridge

    private func setBehavior(_ next: ShimejiBehavior, facing newFacing: Int) {
        self.behavior = next
        self.facing = newFacing >= 0 ? 1 : -1
        evalJS("window.agyPet && window.agyPet.setBehavior('\(next.rawValue)', \(self.facing))")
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
            && isWebLoaded
            && currentState == .idle
            && !isHovering
            && !isDragging
            && !isPeekingHidden
            && !isShowcaseActive
            && !isChatModeActive
            && dockedEdge == .none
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
        patrolStartX = frame.origin.x
        patrolTargetX = targetX
        patrolMaxSpeed = max(30.0, speed)
        patrolElapsed = 0
        patrolWillPeekEdge = willPeekEdge
        lastPushedSpeedRatio = -1.0
        let dir = targetX >= frame.minX ? 1 : -1
        setBehavior(.patrol, facing: dir)
        pushPatrolSpeedRatio(0.08, force: true)
        lastPhysicsTick = ProcessInfo.processInfo.systemUptime

        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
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
            panel.orderFrontRegardless()
            onFrameChanged?(panel.frame)
            scheduleNextPatrol()
        } else {
            pausePatrol()
            patrolScheduleTimer?.invalidate()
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
        if let payload = JSONBridge.dictToJSONString(["packId": packId, "baseUrl": daemonBaseURL]) {
            evalJS("window.agyPet && window.agyPet.loadPack(\(payload))")
        }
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

        guard isWebLoaded else {
            setPack(packId: packId, archetype: archetype, daemonBaseURL: daemonBaseURL)
            onPackTransitionEvent?("entered", packId, switchId)
            onPackTransitionEvent?("finished", packId, switchId)
            return
        }

        let dict: [String: Any] = [
            "packId": packId,
            "baseUrl": daemonBaseURL,
            "switchId": switchId,
            "exitCandidates": exitCandidates,
            "enterCandidates": enterCandidates,
            "exitLabel": exitLabel,
            "enterLabel": enterLabel,
            "exitHoldMs": exitHoldMs
        ]
        if let payload = JSONBridge.dictToJSONString(dict) {
            evalJS("window.agyPet && window.agyPet.switchPackWithTransition(\(payload))")
        }
    }

    func resumePatrolAfterTransition() {
        scheduleNextPatrol()
    }

    func setState(_ state: PetState, emotion: String? = nil) {
        let prevState = self.currentState
        self.currentState = state
        var dict: [String: Any] = ["state": state.rawValue]
        if let emotion = emotion {
            dict["emotion"] = emotion
        }
        if let payload = JSONBridge.dictToJSONString(dict) {
            evalJS("window.agyPet && window.agyPet.setState(\(payload))")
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

        let keepVisible = isShowcaseActive || isChatModeActive || (state == .speaking || state == .approval || state == .jealous || state == .happy)
        setBusyKeepingVisible(keepVisible)
    }

    func setShowcaseActive(_ active: Bool) {
        guard isShowcaseActive != active else { return }
        isShowcaseActive = active
        evalJS("window.agyPet && window.agyPet.setShowcase(\(active ? "true" : "false"))")
        if active {
            pausePatrol()
            patrolScheduleTimer?.invalidate()
        } else {
            scheduleNextPatrol()
        }
        let keepVisible = isShowcaseActive || isChatModeActive || (currentState == .speaking || currentState == .approval || currentState == .jealous || currentState == .happy)
        setBusyKeepingVisible(keepVisible)
    }

    func setChatModeState(_ phase: ChatModePhase) {
        let active = (phase != .off)
        isChatModeActive = active
        if let json = JSONBridge.dictToJSONString([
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
        let keepVisible = isShowcaseActive || isChatModeActive || (currentState == .speaking || currentState == .approval || currentState == .jealous || currentState == .happy)
        setBusyKeepingVisible(keepVisible)
    }

    func setSpeakingAmplitude(_ amplitude: Double) {
        let clamped = max(0.0, min(1.0, amplitude))
        evalJS("window.agyPet && window.agyPet.setAmplitude(\(String(format: "%.3f", clamped)))")
    }

    func triggerBurstEffect(_ kind: String) {
        if let payload = JSONBridge.dictToJSONString(["kind": kind]) {
            evalJS("window.agyPet && window.agyPet.triggerEffect(\(payload))")
        }
    }

    func setSceneOptions(sceneBackground: Bool, autonomousLife: Bool) {
        self.sceneBackgroundEnabled = sceneBackground
        self.autonomousLifeEnabled = autonomousLife
        if let payload = JSONBridge.dictToJSONString([
            "sceneBackground": sceneBackground,
            "autonomousLife": autonomousLife
        ]) {
            evalJS("window.agyPet && window.agyPet.setSceneOptions(\(payload))")
        }
    }

    func setChatterLevel(_ level: String) {
        let normalized = AppConfig.normalizeChatterLevel(level)
        self.chatterLevel = normalized
        if let payload = JSONBridge.dictToJSONString(["chatterLevel": normalized]) {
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
        evalJS("window.agyPet && window.agyPet.nextScene()")
    }

    func setQuotaButtonActive(_ active: Bool) {
        evalJS("window.agyPet && window.agyPet.setQuotaActive(\(active ? "true" : "false"))")
    }

    func setSpeechActive(_ active: Bool) {
        evalJS("window.agyPet && window.agyPet.setSpeechActive(\(active ? "true" : "false"))")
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
        if let payload = JSONBridge.dictToJSONString(["fxLevel": normalized]) {
            evalJS("window.agyPet && window.agyPet.setFxLevel(\(payload))")
        }
    }

    func setMotionSpeed(_ speed: String) {
        let normalized = AppConfig.normalizeMotionSpeed(speed)
        self.lastMotionSpeed = normalized
        if let payload = JSONBridge.dictToJSONString(["motionSpeed": normalized]) {
            evalJS("window.agyPet && window.agyPet.setMotionSpeed(\(payload))")
        }
    }

    func setTasksState(active: [ActiveSessionInfo], completed: [CompletedTaskInfo]) {
        guard let aData = try? JSONBridge.encoder.encode(active),
              let cData = try? JSONBridge.encoder.encode(completed),
              let aObj = try? JSONSerialization.jsonObject(with: aData),
              let cObj = try? JSONSerialization.jsonObject(with: cData),
              let payload = JSONBridge.dictToJSONString(["active": aObj, "completed": cObj]) else {
            return
        }
        evalJS("window.agyPet && window.agyPet.setTasksState(\(payload))")
    }

    func playMotionClip(_ clip: String, label: String? = nil) {
        if let payload = JSONBridge.dictToJSONString(["clip": clip, "label": label ?? clip]) {
            evalJS("window.agyPet && window.agyPet.playMotionClip(\(payload))")
        }
    }

    func setIdleMotionConfig(_ config: PackIdleMotionConfig, packId: String, announce: Bool = false) {
        self.lastIdleMotionPackId = packId
        self.lastIdleMotionConfig = config
        var dict = config.toDict()
        dict["packId"] = packId
        dict["announce"] = announce
        if let payload = JSONBridge.dictToJSONString(dict) {
            evalJS("window.agyPet && window.agyPet.setIdleMotionConfig(\(payload))")
        }
    }

    func popMoreContextMenu() {
        guard let event = NSApp.currentEvent, let menu = onContextMenuRequested?(event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: webView)
    }

    func setPeripherals(headphones: Bool, externalDisplay: Bool) {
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

    // MARK: - Magnetic Screen-Edge Docking & Peeking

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

    private func tryDockEdgePeekOnRelease() -> Bool {
        let frame = panel.frame
        guard let screen = screenContaining(frame: frame) ?? NSScreen.main else { return false }
        let vf = screen.visibleFrame
        let snapThreshold: CGFloat = 22.0

        if frame.minX <= vf.minX + snapThreshold {
            dockedEdge = .left
            isPeekingHidden = true
            let targetX = vf.minX - frame.width * 0.44
            animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y))
            evalJS("window.agyPet && window.agyPet.setPeekSide('left')")
            evalJS("window.agyPet && window.agyPet.setPeeking(true)")
            setBehavior(.peekLeft, facing: 1)
            return true
        } else if frame.maxX >= vf.maxX - snapThreshold {
            dockedEdge = .right
            isPeekingHidden = true
            let targetX = vf.maxX - frame.width * 0.56
            animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y))
            evalJS("window.agyPet && window.agyPet.setPeekSide('right')")
            evalJS("window.agyPet && window.agyPet.setPeeking(true)")
            setBehavior(.peekRight, facing: -1)
            return true
        } else {
            dockedEdge = .none
            isPeekingHidden = false
            evalJS("window.agyPet && window.agyPet.setPeekSide('none')")
            evalJS("window.agyPet && window.agyPet.setPeeking(false)")
            return false
        }
    }

    private func enterBriefAutonomousPeek(edge: DockedEdge) {
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let frame = panel.frame
        dockedEdge = edge
        isPeekingHidden = true

        let targetX = (edge == .left) ? (vf.minX - frame.width * 0.44) : (vf.maxX - frame.width * 0.56)
        animateOrigin(to: NSPoint(x: targetX, y: vf.minY))
        evalJS("window.agyPet && window.agyPet.setPeekSide('\(edge.rawValue)')")
        evalJS("window.agyPet && window.agyPet.setPeeking(true)")
        setBehavior(edge == .left ? .peekLeft : .peekRight, facing: edge == .left ? 1 : -1)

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
        guard dockedEdge != .none, !isHovering, !isBusyKeepingVisible else { return }
        guard let screen = screenContaining(frame: panel.frame) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let frame = panel.frame
        isPeekingHidden = true

        let targetX: CGFloat = (dockedEdge == .left)
            ? vf.minX - frame.width * 0.44
            : vf.maxX - frame.width * 0.56
        animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y))
        evalJS("window.agyPet && window.agyPet.setPeeking(true)")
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
            evalJS("window.agyPet && window.agyPet.setPeekSide('none')")
        }

        let targetX: CGFloat
        if edge == .left || frame.minX < vf.minX {
            targetX = vf.minX + 12.0
        } else {
            targetX = vf.maxX - frame.width - 12.0
        }
        animateOrigin(to: NSPoint(x: targetX, y: frame.origin.y))
        evalJS("window.agyPet && window.agyPet.setPeeking(false)")
        setBehavior(.none, facing: edge == .left ? 1 : -1)
        if undock {
            scheduleNextPatrol()
        }
    }

    private func animateOrigin(to target: NSPoint) {
        let newFrame = NSRect(origin: target, size: panel.frame.size)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.34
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
                if savedDock == .left { clampedX = vf.minX }
                if savedDock == .right { clampedX = vf.maxX - side }
                let clampedY = min(max(y, vf.minY), vf.maxY - side)
                dockedEdge = savedDock
                panel.setFrame(NSRect(x: clampedX, y: clampedY, width: side, height: side), display: true)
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
        case "toggleShowcase":
            onToggleShowcaseRequested?()
        case "stopSpeech":
            onStopSpeechRequested?()
        case "toggleSceneBg":
            onToggleSceneBackgroundRequested?()
        case "nextPack":
            onNextPackRequested?()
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
            if let arch = dict["archetype"] as? String, !arch.isEmpty {
                self.archetype = arch.lowercased()
            }
            if let offsetY = dict["bubbleOffsetY"] as? Double {
                self.bubbleOffsetY = CGFloat(offsetY)
                self.onFrameChanged?(self.panel.frame)
            }
        case "packTransitionEvent":
            let phase = (dict["phase"] as? String) ?? ""
            let eventPackId = (dict["packId"] as? String) ?? self.packId
            let switchId = (dict["switchId"] as? String) ?? ""
            if !phase.isEmpty {
                onPackTransitionEvent?(phase, eventPackId, switchId)
            }
        default:
            break
        }
    }

    private func evalJS(_ script: String) {
        guard isWebLoaded else {
            pendingJS.append(script)
            return
        }
        webView.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isWebLoaded = true
        let queued = pendingJS
        pendingJS.removeAll()
        for js in queued {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
        setScale(scale, force: true)
        setSceneOptions(sceneBackground: sceneBackgroundEnabled, autonomousLife: autonomousLifeEnabled)
        setChatterLevel(chatterLevel)
        setPackMeta(selfName: packSelfName, idleThoughts: packIdleThoughts)
        setIdleMotionConfig(lastIdleMotionConfig, packId: lastIdleMotionPackId.isEmpty ? packId : lastIdleMotionPackId, announce: false)
        setPack(packId: packId, archetype: archetype, daemonBaseURL: lastDaemonBaseURL)
        setState(currentState)
        setSystemState(lastSystemMetrics, enabled: lastSystemMonitorEnabled, topPillMode: lastTopPillMode, manualMood: lastManualMood)
        setFxLevel(lastFxLevel)
        setMotionSpeed(lastMotionSpeed)
        scheduleNextPatrol(delayRange: 4.5...9.0)
    }
}
