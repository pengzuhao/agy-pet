import Foundation
import AppKit
import QuartzCore

// MARK: - Click-Through Full-Screen Stage FX Panel

private final class StageFXPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isMovableByWindowBackground = false
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = false
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        sharingType = enabled ? .none : .readOnly
    }
}

private final class StageFXCanvasView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - ScreenFXOverlayController (Zero-Idle-Cost 60fps CoreAnimation Stage FX)

@MainActor
final class ScreenFXOverlayController {
    private let panel: StageFXPanel
    private let canvasView: StageFXCanvasView
    private var antiScreenshareEnabled: Bool = false

    private var sessionSeq: UInt64 = 0
    private var activeScreenFrame: NSRect = .zero
    private var activeVisibleLocal: NSRect = .zero
    private var activeBackingScale: CGFloat = 2.0
    private var activeEffectName: String = ""
    private var activeAccentColor: NSColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
    private var isOverlayShown: Bool = false

    // Live-tracking FX state (active ONLY during an ongoing effect; 0% CPU when idle)
    private nonisolated(unsafe) var liveTimer: Timer?
    private var delayWorkItem: DispatchWorkItem?
    private var autoHideWorkItem: DispatchWorkItem?
    private var livePetLocalFrame: NSRect = .zero
    private var livePetFacing: Int = 1

    // Iron Man flight contrail state
    private var trailPoints: [CGPoint] = []
    private weak var trailBloomLayer: CAShapeLayer?
    private weak var trailCoreLayer: CAShapeLayer?
    private weak var trailEmitter: CAEmitterLayer?

    // Spider-Man swing / Black Widow grapple tether state
    private var tetherAnchorLocal: CGPoint = .zero
    private weak var tetherOuterLayer: CAShapeLayer?
    private weak var tetherCoreLayer: CAShapeLayer?
    private weak var tetherSparkEmitter: CAEmitterLayer?
    private var tetherIsWeb: Bool = false

    // Wanda chaos beam live wave state
    private weak var chaosRibbonA: CAShapeLayer?
    private weak var chaosRibbonB: CAShapeLayer?
    private weak var chaosMistLayer: CAShapeLayer?
    private var chaosOrigin: CGPoint = .zero
    private var chaosEnd: CGPoint = .zero
    private var chaosPhase: CGFloat = 0
    private var chaosStartAt: CFTimeInterval = 0
    private var chaosDuration: Double = 1.8

    // Black Widow shock batons live lightning state
    private var shockLayers: [(outer: CAShapeLayer, core: CAShapeLayer)] = []
    private var shockStartAt: CFTimeInterval = 0
    private var shockDuration: Double = 1.5

    // Iori Yagami Oniyaki live emitter state
    private weak var oniyakiEmitter: CAEmitterLayer?

    // Huawei HIMA 896-Line LiDAR live 60fps pure 30-degree forward cone state
    private weak var lidarFanGradientLayer: CAGradientLayer?
    private weak var lidarFanMaskLayer: CAShapeLayer?
    private weak var lidarRangeArcsLayer: CAShapeLayer?
    private weak var lidarInnerHairlineLayer: CAShapeLayer?
    private weak var lidarBoundaryLayer: CAShapeLayer?
    private weak var lidarEmitterCoreLayer: CALayer?
    private var lidarOriginPoint: CGPoint = .zero
    private var lidarRayLen: CGFloat = 550.0
    private var lidarStartAt: CFTimeInterval = 0
    private var lidarDuration: Double = 3.6
    private var lidarSweepStartAngle: CGFloat = 2.8972 // 166° (forward-left upper pitch)
    private var lidarSweepEndAngle: CGFloat = 3.5256   // 202° (forward-left lower pitch)

    // Cached procedural radial glow sprites for CAEmitterLayer
    private var softOrbSprite: CGImage?
    private var sharpSparkSprite: CGImage?
    private var mistPuffSprite: CGImage?

    init() {
        self.panel = StageFXPanel()
        self.canvasView = StageFXCanvasView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        self.canvasView.autoresizingMask = [.width, .height]
        self.panel.contentView = self.canvasView
        self.panel.orderOut(nil)
    }

    deinit {
        liveTimer?.invalidate()
        liveTimer = nil
    }

    // MARK: - Public Lifecycle & Configuration

    func applyAntiScreenshare(_ enabled: Bool) {
        antiScreenshareEnabled = enabled
        panel.applyAntiScreenshare(enabled)
    }

    func shutdown() {
        cancelAll()
        panel.close()
    }

    func cancelAll() {
        sessionSeq &+= 1
        delayWorkItem?.cancel()
        delayWorkItem = nil
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        liveTimer?.invalidate()
        liveTimer = nil

        activeEffectName = ""
        trailPoints.removeAll()
        trailBloomLayer = nil
        trailCoreLayer = nil
        trailEmitter = nil
        tetherOuterLayer = nil
        tetherCoreLayer = nil
        tetherSparkEmitter = nil
        chaosRibbonA = nil
        chaosRibbonB = nil
        chaosMistLayer = nil
        shockLayers.removeAll()
        oniyakiEmitter = nil
        lidarFanGradientLayer = nil
        lidarFanMaskLayer = nil
        lidarRangeArcsLayer = nil
        lidarInnerHairlineLayer = nil
        lidarBoundaryLayer = nil
        lidarEmitterCoreLayer = nil

        if let root = canvasView.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.sublayers?.forEach {
                $0.removeAllAnimations()
                $0.removeFromSuperlayer()
            }
            CATransaction.commit()
        }

        if isOverlayShown {
            isOverlayShown = false
            panel.orderOut(nil)
        }
    }

    // MARK: - Main Trigger Entry Point

    /// Plays a full-screen stage effect anchored to the pet's live panel frame.
    /// `anchorScreenPoint` can be passed by trajectories (e.g. ceiling anchor for web_swing or grapple_zip).
    func playEffect(
        _ config: NativeStageFXConfig,
        petFrame: NSRect,
        petWindowNumber: Int,
        screen: NSScreen,
        facing: Int = 1,
        anchorScreenPoint: NSPoint? = nil
    ) {
        let effectKey = (config.effect ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !effectKey.isEmpty else { return }

        cancelAll()
        let mySeq = sessionSeq

        let delaySec = max(0.0, min(2.0, Double(config.delayMs ?? 0) / 1000.0))
        let durationSec = max(0.8, min(4.5, Double(config.durationMs ?? 2000) / 1000.0))
        let accent = Self.parseHexColor(config.color) ?? Self.defaultAccentColor(for: effectKey)

        activeEffectName = effectKey
        activeAccentColor = accent
        activeScreenFrame = screen.frame
        activeVisibleLocal = CGRect(
            x: screen.visibleFrame.origin.x - screen.frame.origin.x,
            y: screen.visibleFrame.origin.y - screen.frame.origin.y,
            width: screen.visibleFrame.width,
            height: screen.visibleFrame.height
        )
        livePetLocalFrame = toLocalRect(petFrame)
        livePetFacing = facing >= 0 ? 1 : -1

        let orderBelowPet = (effectKey == "ironman_fly" || effectKey == "spider_swing" || effectKey == "widow_grapple")

        let startBlock: @MainActor () -> Void = { [weak self] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            self.prepareOverlayOnScreen(screen, petWindowNumber: petWindowNumber, orderBelowPet: orderBelowPet)
            let localAnchor = anchorScreenPoint.map { self.toLocalPoint($0) }
            self.dispatchEffect(effectKey, duration: durationSec, accent: accent, customAnchor: localAnchor)
            self.scheduleAutoHide(after: durationSec + 0.45, expectedSeq: mySeq)
        }

        if delaySec > 0.01 {
            let work = DispatchWorkItem { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self = self, self.sessionSeq == mySeq else { return }
                    startBlock()
                }
            }
            delayWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delaySec, execute: work)
        } else {
            startBlock()
        }
    }

    /// Updates live pet position at 60fps during flight / swing / grapple / shock animations.
    func updateLivePetFrame(_ petFrame: NSRect, facing: Int) {
        guard isOverlayShown, !activeEffectName.isEmpty else { return }
        livePetLocalFrame = toLocalRect(petFrame)
        livePetFacing = facing >= 0 ? 1 : -1

        switch activeEffectName {
        case "ironman_fly":
            updateIronManContrail()
        case "spider_swing", "widow_grapple":
            updateTetherLine()
        case "iori_oniyaki":
            updateIoriOniyakiTrail()
        case "hima_lidar_896":
            let newOrigin = currentHimaLidarOrigin()
            let newRayLen = max(livePetLocalFrame.width, livePetLocalFrame.height) * 2.5
            lidarOriginPoint = newOrigin
            lidarRayLen = newRayLen
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            lidarEmitterCoreLayer?.position = newOrigin
            lidarFanGradientLayer?.frame = CGRect(
                x: newOrigin.x - newRayLen,
                y: newOrigin.y - newRayLen,
                width: newRayLen * 2.0,
                height: newRayLen * 2.0
            )
            CATransaction.commit()
        default:
            break
        }
    }

    /// Triggers a sonic boom expanding shock ring at the pet's current position (used during supersonic flight).
    func triggerSonicBoom(at petFrame: NSRect, colorHex: String? = nil) {
        guard isOverlayShown, let root = canvasView.layer else { return }
        let localRect = toLocalRect(petFrame)
        let center = CGPoint(x: localRect.midX, y: localRect.midY)
        let accent = Self.parseHexColor(colorHex) ?? activeAccentColor
        spawnSonicBoomRing(in: root, at: center, accent: accent, scaleMax: 3.2)
    }

    /// Triggers a crimson mist vortex burst at departure or arrival coordinates during `teleport_hop`.
    func triggerTeleportBurst(
        at petFrame: NSRect,
        screen: NSScreen,
        petWindowNumber: Int,
        colorHex: String? = nil,
        isArrival: Bool
    ) {
        let accent = Self.parseHexColor(colorHex) ?? Self.defaultAccentColor(for: "wanda_teleport")
        if !isOverlayShown {
            activeScreenFrame = screen.frame
            activeVisibleLocal = CGRect(
                x: screen.visibleFrame.origin.x - screen.frame.origin.x,
                y: screen.visibleFrame.origin.y - screen.frame.origin.y,
                width: screen.visibleFrame.width,
                height: screen.visibleFrame.height
            )
            prepareOverlayOnScreen(screen, petWindowNumber: petWindowNumber, orderBelowPet: false)
        }
        guard let root = canvasView.layer else { return }
        let localRect = toLocalRect(petFrame)
        let center = CGPoint(x: localRect.midX, y: localRect.midY)
        spawnWandaVortex(in: root, at: center, accent: accent, radius: max(localRect.width, localRect.height) * 0.62, isArrival: isArrival)
        scheduleAutoHide(after: 1.05, expectedSeq: sessionSeq)
    }

    /// Triggers a ground impact shockwave ring + upward sparks at the pet's feet (used on `hero_drop` / `grapple_zip` landing).
    func triggerGroundImpact(
        at petFrame: NSRect,
        screen: NSScreen,
        petWindowNumber: Int,
        colorHex: String? = nil
    ) {
        let accent = Self.parseHexColor(colorHex) ?? Self.defaultAccentColor(for: "hero_slam")
        if !isOverlayShown {
            activeScreenFrame = screen.frame
            activeVisibleLocal = CGRect(
                x: screen.visibleFrame.origin.x - screen.frame.origin.x,
                y: screen.visibleFrame.origin.y - screen.frame.origin.y,
                width: screen.visibleFrame.width,
                height: screen.visibleFrame.height
            )
            prepareOverlayOnScreen(screen, petWindowNumber: petWindowNumber, orderBelowPet: false)
        }
        guard let root = canvasView.layer else { return }
        let localRect = toLocalRect(petFrame)
        let footPoint = CGPoint(x: localRect.midX, y: localRect.minY + localRect.height * 0.08)
        spawnHeroGroundShockwave(in: root, at: footPoint, accent: accent, span: max(220, localRect.width * 1.4))
        scheduleAutoHide(after: 0.95, expectedSeq: sessionSeq)
    }

    /// Gracefully stops live emitter birthRate right before landing so particles fade out cleanly.
    func finishLiveTrailEmission() {
        trailEmitter?.birthRate = 0
        tetherSparkEmitter?.birthRate = 0
        oniyakiEmitter?.birthRate = 0
    }

    // MARK: - Overlay Window Management

    private func prepareOverlayOnScreen(_ screen: NSScreen, petWindowNumber: Int, orderBelowPet: Bool) {
        activeScreenFrame = screen.frame
        activeBackingScale = max(1.0, screen.backingScaleFactor)
        panel.applyAntiScreenshare(antiScreenshareEnabled)
        panel.setFrame(screen.frame, display: false)
        canvasView.frame = NSRect(origin: .zero, size: screen.frame.size)
        if let root = canvasView.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            root.frame = canvasView.bounds
            CATransaction.commit()
        }
        if petWindowNumber > 0 {
            panel.order(orderBelowPet ? .below : .above, relativeTo: petWindowNumber)
        } else {
            panel.orderFrontRegardless()
        }
        isOverlayShown = true
    }

    private func scheduleAutoHide(after seconds: Double, expectedSeq: UInt64) {
        autoHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, self.sessionSeq == expectedSeq else { return }
                self.cancelAll()
            }
        }
        autoHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.3, seconds), execute: work)
    }

    // MARK: - Coordinate & Direction Helpers

    private func toLocalPoint(_ globalPt: NSPoint) -> CGPoint {
        CGPoint(x: globalPt.x - activeScreenFrame.origin.x, y: globalPt.y - activeScreenFrame.origin.y)
    }

    private func toLocalRect(_ globalRect: NSRect) -> CGRect {
        CGRect(
            x: globalRect.origin.x - activeScreenFrame.origin.x,
            y: globalRect.origin.y - activeScreenFrame.origin.y,
            width: globalRect.width,
            height: globalRect.height
        )
    }

    /// Returns +1 (shoot right) or -1 (shoot left) toward whichever half of the screen has more open room.
    private func openDirection(from rect: CGRect) -> CGFloat {
        let rightRoom = activeVisibleLocal.maxX - rect.midX
        let leftRoom = rect.midX - activeVisibleLocal.minX
        return rightRoom >= leftRoom ? 1.0 : -1.0
    }

    private func openHorizontalRoom(from rect: CGRect, dir: CGFloat) -> CGFloat {
        if dir >= 0 {
            return max(120, activeVisibleLocal.maxX - rect.midX - 32)
        } else {
            return max(120, rect.midX - activeVisibleLocal.minX - 32)
        }
    }

    // MARK: - Effect Dispatcher

    private func dispatchEffect(_ effectKey: String, duration: Double, accent: NSColor, customAnchor: CGPoint?) {
        guard let root = canvasView.layer else { return }
        switch effectKey {
        case "ironman_laser":
            playIronManLaser(in: root, duration: duration, accent: accent)
        case "ironman_fly":
            playIronManFly(in: root, duration: duration, accent: accent)
        case "wanda_chaos_beam":
            playWandaChaosBeam(in: root, duration: duration, accent: accent)
        case "wanda_teleport":
            let center = CGPoint(x: livePetLocalFrame.midX, y: livePetLocalFrame.midY)
            spawnWandaVortex(in: root, at: center, accent: accent, radius: max(livePetLocalFrame.width, livePetLocalFrame.height) * 0.62, isArrival: false)
        case "widow_grapple":
            playTetherEffect(in: root, duration: duration, accent: accent, customAnchor: customAnchor, isWeb: false)
        case "widow_shock":
            playWidowShock(in: root, duration: duration, accent: accent)
        case "spider_swing":
            playTetherEffect(in: root, duration: duration, accent: accent, customAnchor: customAnchor, isWeb: true)
        case "spider_web_splat":
            playSpiderWebSplat(in: root, duration: duration, accent: accent)
        case "groot_fireflies":
            playGrootFireflies(in: root, duration: duration, accent: accent)
        case "hero_slam":
            let foot = CGPoint(x: livePetLocalFrame.midX, y: livePetLocalFrame.minY + livePetLocalFrame.height * 0.08)
            spawnHeroGroundShockwave(in: root, at: foot, accent: accent, span: max(220, livePetLocalFrame.width * 1.45))
        case "iori_yami_barai":
            playIoriYamiBarai(in: root, duration: duration, accent: accent)
        case "iori_oniyaki":
            playIoriOniyaki(in: root, duration: duration, accent: accent)
        case "iori_yaotome":
            playIoriYaotome(in: root, duration: duration, accent: accent)
        case "hima_lidar_896":
            playHimaLidar896(in: root, duration: duration, accent: accent)
        default:
            break
        }
    }

    // MARK: - 1. Iron Man Unibeam Laser (`ironman_laser`)

    private func playIronManLaser(in root: CALayer, duration: Double, accent: NSColor) {
        let pet = livePetLocalFrame
        let dir = openDirection(from: pet)
        let room = openHorizontalRoom(from: pet, dir: dir)
        let beamLen = min(850.0, max(550.0, room * 0.88))

        let origin = CGPoint(
            x: pet.midX + dir * pet.width * 0.08,
            y: pet.minY + pet.height * 0.56
        )
        // Slight heroic upward/horizontal angle while staying comfortably inside screen
        let angleLift = min(90.0, max(-60.0, (activeVisibleLocal.midY - origin.y) * 0.22 + 24.0))
        let tip = CGPoint(
            x: min(max(origin.x + dir * beamLen, activeVisibleLocal.minX + 28), activeVisibleLocal.maxX - 28),
            y: min(max(origin.y + angleLift, activeVisibleLocal.minY + 36), activeVisibleLocal.maxY - 36)
        )

        let beamPath = CGMutablePath()
        beamPath.move(to: origin)
        beamPath.addLine(to: tip)

        let whiteCore = NSColor(calibratedRed: 0.96, green: 0.99, blue: 1.0, alpha: 1.0)
        let brightCyan = accent.blended(withFraction: 0.25, of: .white) ?? accent

        // 1A. Charge-up radial glow & expanding concentric ring at chest origin
        let originGlow = makeRadialGlowLayer(
            center: origin,
            radius: 68,
            innerColor: whiteCore.withAlphaComponent(0.95),
            midColor: accent.withAlphaComponent(0.60)
        )
        root.addSublayer(originGlow)
        addFadeEnvelope(to: originGlow, duration: duration, fadeIn: 0.12, fadeOut: 0.28, peakOpacity: 1.0)
        addScalePulse(to: originGlow, from: 0.55, to: 1.18, duration: 0.22, repeatCount: Float(duration / 0.22))

        let originRing = CAShapeLayer()
        originRing.position = origin
        originRing.path = CGPath(ellipseIn: CGRect(x: -22, y: -22, width: 44, height: 44), transform: nil)
        originRing.fillColor = NSColor.clear.cgColor
        originRing.strokeColor = brightCyan.cgColor
        originRing.lineWidth = 2.6
        originRing.shadowColor = accent.cgColor
        originRing.shadowRadius = 10
        originRing.shadowOpacity = 0.9
        originRing.shadowOffset = .zero
        root.addSublayer(originRing)
        animateExpandingRing(originRing, fromScale: 0.4, toScale: 2.8, duration: 0.42)

        // 1B. Outer bloom energy beam
        let outerBeam = CAShapeLayer()
        outerBeam.path = beamPath
        outerBeam.strokeColor = accent.withAlphaComponent(0.32).cgColor
        outerBeam.lineWidth = 60
        outerBeam.lineCap = .round
        outerBeam.shadowColor = accent.cgColor
        outerBeam.shadowRadius = 26
        outerBeam.shadowOpacity = 0.95
        outerBeam.shadowOffset = .zero
        root.addSublayer(outerBeam)

        // 1C. Mid plasma beam
        let midBeam = CAShapeLayer()
        midBeam.path = beamPath
        midBeam.strokeColor = brightCyan.withAlphaComponent(0.84).cgColor
        midBeam.lineWidth = 24
        midBeam.lineCap = .round
        midBeam.shadowColor = accent.cgColor
        midBeam.shadowRadius = 14
        midBeam.shadowOpacity = 0.95
        midBeam.shadowOffset = .zero
        root.addSublayer(midBeam)

        // 1D. Incandescent white core beam
        let coreBeam = CAShapeLayer()
        coreBeam.path = beamPath
        coreBeam.strokeColor = whiteCore.cgColor
        coreBeam.lineWidth = 9.5
        coreBeam.lineCap = .round
        coreBeam.shadowColor = whiteCore.cgColor
        coreBeam.shadowRadius = 6
        coreBeam.shadowOpacity = 1.0
        coreBeam.shadowOffset = .zero
        root.addSublayer(coreBeam)

        // Rapid shoot-out + pulsing width + crisp collapse
        let shootDur = 0.14
        for (layer, baseW, peakW) in [(outerBeam, CGFloat(54), CGFloat(72)), (midBeam, CGFloat(20), CGFloat(30)), (coreBeam, CGFloat(8), CGFloat(13))] {
            let strokeOut = CABasicAnimation(keyPath: "strokeEnd")
            strokeOut.fromValue = 0.0
            strokeOut.toValue = 1.0
            strokeOut.duration = shootDur
            strokeOut.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(strokeOut, forKey: "shoot")

            let widthAnim = CAKeyframeAnimation(keyPath: "lineWidth")
            widthAnim.values = [baseW * 0.35, peakW, baseW, peakW * 0.95, baseW * 1.06, peakW * 0.92, baseW * 0.95, 0.0]
            widthAnim.keyTimes = [0.0, 0.12, 0.25, 0.42, 0.58, 0.74, 0.86, 1.0]
            widthAnim.duration = duration
            widthAnim.fillMode = .forwards
            widthAnim.isRemovedOnCompletion = false
            layer.add(widthAnim, forKey: "widthPulse")

            addFadeEnvelope(to: layer, duration: duration, fadeIn: 0.06, fadeOut: 0.22, peakOpacity: 1.0)
        }

        // 1E. Staggered energy shock-rings rushing down the beam
        let beamAngle = atan2(tip.y - origin.y, tip.x - origin.x)
        let ringCount = 5
        for i in 0..<ringCount {
            let rLayer = CAShapeLayer()
            rLayer.path = CGPath(ellipseIn: CGRect(x: -10, y: -26, width: 20, height: 52), transform: nil)
            rLayer.fillColor = NSColor.clear.cgColor
            rLayer.strokeColor = whiteCore.withAlphaComponent(0.88).cgColor
            rLayer.lineWidth = 2.4
            rLayer.shadowColor = accent.cgColor
            rLayer.shadowRadius = 8
            rLayer.shadowOpacity = 0.9
            rLayer.shadowOffset = .zero
            rLayer.position = origin
            rLayer.opacity = 0
            rLayer.setAffineTransform(CGAffineTransform(rotationAngle: beamAngle))
            root.addSublayer(rLayer)

            let delay = shootDur * 0.5 + Double(i) * (duration * 0.14)
            let travelDur = min(0.42, duration * 0.30)

            let move = CABasicAnimation(keyPath: "position")
            move.fromValue = origin
            move.toValue = tip
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.0, 0.95, 0.85, 0.0]
            fade.keyTimes = [0.0, 0.15, 0.80, 1.0]

            let grp = CAAnimationGroup()
            grp.animations = [move, fade]
            grp.beginTime = CACurrentMediaTime() + delay
            grp.duration = travelDur
            grp.timingFunction = CAMediaTimingFunction(name: .easeOut)
            grp.fillMode = .forwards
            grp.isRemovedOnCompletion = false
            rLayer.add(grp, forKey: "travelRing")
        }

        // 1F. Impact starburst flare & spark emitter at beam tip
        let tipGlow = makeRadialGlowLayer(
            center: tip,
            radius: 92,
            innerColor: whiteCore.withAlphaComponent(0.98),
            midColor: accent.withAlphaComponent(0.70)
        )
        tipGlow.opacity = 0
        root.addSublayer(tipGlow)
        addDelayedFadeEnvelope(to: tipGlow, delay: shootDur * 0.8, duration: max(0.3, duration - shootDur), fadeIn: 0.08, fadeOut: 0.30, peakOpacity: 1.0)
        addScalePulse(to: tipGlow, from: 0.72, to: 1.30, duration: 0.18, repeatCount: Float(duration / 0.18))

        let sparkEmitter = CAEmitterLayer()
        sparkEmitter.emitterPosition = tip
        sparkEmitter.emitterSize = CGSize(width: 14, height: 14)
        sparkEmitter.emitterShape = .point
        sparkEmitter.renderMode = .additive

        let cyanSpark = CAEmitterCell()
        cyanSpark.contents = getSharpSparkSprite()
        cyanSpark.birthRate = 95
        cyanSpark.lifetime = 0.55
        cyanSpark.lifetimeRange = 0.25
        cyanSpark.velocity = 260
        cyanSpark.velocityRange = 160
        cyanSpark.emissionLongitude = beamAngle + .pi
        cyanSpark.emissionRange = .pi * 0.85
        cyanSpark.yAcceleration = -280
        cyanSpark.scale = 0.42
        cyanSpark.scaleRange = 0.25
        cyanSpark.scaleSpeed = -0.55
        cyanSpark.alphaSpeed = -1.6
        cyanSpark.color = brightCyan.cgColor

        let goldSpark = CAEmitterCell()
        goldSpark.contents = getSharpSparkSprite()
        goldSpark.birthRate = 45
        goldSpark.lifetime = 0.48
        goldSpark.lifetimeRange = 0.20
        goldSpark.velocity = 210
        goldSpark.velocityRange = 130
        goldSpark.emissionLongitude = beamAngle + .pi
        goldSpark.emissionRange = .pi * 1.1
        goldSpark.yAcceleration = -320
        goldSpark.scale = 0.34
        goldSpark.scaleRange = 0.18
        goldSpark.scaleSpeed = -0.45
        goldSpark.alphaSpeed = -1.8
        goldSpark.color = NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.42, alpha: 1.0).cgColor

        sparkEmitter.emitterCells = [cyanSpark, goldSpark]
        sparkEmitter.birthRate = 0
        root.addSublayer(sparkEmitter)

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + shootDur * 0.8) { [weak self, weak sparkEmitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            sparkEmitter?.birthRate = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.25, duration - 0.32)) { [weak self, weak sparkEmitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            sparkEmitter?.birthRate = 0.0
        }
    }

    // MARK: - 2. Iron Man Supersonic Flight Contrail (`ironman_fly`)

    private func playIronManFly(in root: CALayer, duration: Double, accent: NSColor) {
        trailPoints.removeAll()
        let startPt = CGPoint(x: livePetLocalFrame.midX, y: livePetLocalFrame.minY + livePetLocalFrame.height * 0.30)
        trailPoints.append(startPt)

        let bloom = CAShapeLayer()
        bloom.fillColor = NSColor.clear.cgColor
        bloom.strokeColor = accent.withAlphaComponent(0.36).cgColor
        bloom.lineWidth = 28
        bloom.lineCap = .round
        bloom.lineJoin = .round
        bloom.shadowColor = accent.cgColor
        bloom.shadowRadius = 16
        bloom.shadowOpacity = 0.9
        bloom.shadowOffset = .zero
        root.addSublayer(bloom)
        trailBloomLayer = bloom

        let core = CAShapeLayer()
        core.fillColor = NSColor.clear.cgColor
        core.strokeColor = NSColor(calibratedRed: 0.88, green: 0.97, blue: 1.0, alpha: 0.92).cgColor
        core.lineWidth = 7.5
        core.lineCap = .round
        core.lineJoin = .round
        core.shadowColor = accent.cgColor
        core.shadowRadius = 8
        core.shadowOpacity = 1.0
        core.shadowOffset = .zero
        root.addSublayer(core)
        trailCoreLayer = core

        let emitter = CAEmitterLayer()
        emitter.emitterPosition = startPt
        emitter.emitterSize = CGSize(width: 12, height: 12)
        emitter.emitterShape = .circle
        emitter.renderMode = .additive

        let jetCyan = CAEmitterCell()
        jetCyan.contents = getSoftOrbSprite()
        jetCyan.birthRate = 75
        jetCyan.lifetime = 0.50
        jetCyan.lifetimeRange = 0.20
        jetCyan.velocity = 95
        jetCyan.velocityRange = 60
        jetCyan.emissionRange = .pi * 2
        jetCyan.scale = 0.40
        jetCyan.scaleRange = 0.22
        jetCyan.scaleSpeed = -0.60
        jetCyan.alphaSpeed = -1.75
        jetCyan.color = accent.cgColor

        let jetGold = CAEmitterCell()
        jetGold.contents = getSharpSparkSprite()
        jetGold.birthRate = 48
        jetGold.lifetime = 0.42
        jetGold.lifetimeRange = 0.16
        jetGold.velocity = 140
        jetGold.velocityRange = 70
        jetGold.emissionRange = .pi * 2
        jetGold.yAcceleration = -120
        jetGold.scale = 0.30
        jetGold.scaleRange = 0.16
        jetGold.scaleSpeed = -0.50
        jetGold.alphaSpeed = -2.0
        jetGold.color = NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.36, alpha: 1.0).cgColor

        emitter.emitterCells = [jetCyan, jetGold]
        root.addSublayer(emitter)
        trailEmitter = emitter

        // Launch sonic boom ring!
        spawnSonicBoomRing(in: root, at: CGPoint(x: livePetLocalFrame.midX, y: livePetLocalFrame.midY), accent: accent, scaleMax: 3.1)

        // Smooth fade out at end of flight
        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.3, duration - 0.45)) { [weak self, weak bloom, weak core, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
            for l in [bloom, core].compactMap({ $0 }) {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = l.presentation()?.opacity ?? l.opacity
                fade.toValue = 0.0
                fade.duration = 0.45
                fade.fillMode = .forwards
                fade.isRemovedOnCompletion = false
                l.add(fade, forKey: "trailFadeOut")
            }
        }
    }

    private func updateIronManContrail() {
        let thrusterPt = CGPoint(
            x: livePetLocalFrame.midX - CGFloat(livePetFacing) * livePetLocalFrame.width * 0.10,
            y: livePetLocalFrame.minY + livePetLocalFrame.height * 0.30
        )
        if let last = trailPoints.last, hypot(thrusterPt.x - last.x, thrusterPt.y - last.y) < 3.0 {
            return
        }
        trailPoints.append(thrusterPt)
        if trailPoints.count > 26 {
            trailPoints.removeFirst(trailPoints.count - 26)
        }

        let path = Self.makeSmoothPath(points: trailPoints)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trailBloomLayer?.path = path
        trailCoreLayer?.path = path
        trailEmitter?.emitterPosition = thrusterPt
        CATransaction.commit()
    }

    private func spawnSonicBoomRing(in root: CALayer, at center: CGPoint, accent: NSColor, scaleMax: CGFloat) {
        let ring = CAShapeLayer()
        ring.position = center
        ring.path = CGPath(ellipseIn: CGRect(x: -36, y: -22, width: 72, height: 44), transform: nil)
        ring.fillColor = NSColor.clear.cgColor
        ring.strokeColor = NSColor(calibratedRed: 0.90, green: 0.98, blue: 1.0, alpha: 0.92).cgColor
        ring.lineWidth = 4.5
        ring.shadowColor = accent.cgColor
        ring.shadowRadius = 14
        ring.shadowOpacity = 0.95
        ring.shadowOffset = .zero
        root.addSublayer(ring)
        animateExpandingRing(ring, fromScale: 0.25, toScale: scaleMax, duration: 0.56)
    }

    // MARK: - 3. Wanda Chaos Magic Beam (`wanda_chaos_beam`)

    private func playWandaChaosBeam(in root: CALayer, duration: Double, accent: NSColor) {
        let pet = livePetLocalFrame
        let dir = openDirection(from: pet)
        let room = openHorizontalRoom(from: pet, dir: dir)
        let beamLen = min(750.0, max(500.0, room * 0.84))

        let origin = CGPoint(
            x: pet.midX + dir * pet.width * 0.14,
            y: pet.minY + pet.height * 0.56
        )
        let tip = CGPoint(
            x: min(max(origin.x + dir * beamLen, activeVisibleLocal.minX + 32), activeVisibleLocal.maxX - 32),
            y: min(max(origin.y + 16, activeVisibleLocal.minY + 48), activeVisibleLocal.maxY - 48)
        )

        chaosOrigin = origin
        chaosEnd = tip
        chaosPhase = 0
        chaosStartAt = CACurrentMediaTime()
        chaosDuration = duration

        let deepCrimson = NSColor(calibratedRed: 0.80, green: 0.08, blue: 0.14, alpha: 1.0)
        let hotPink = NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.68, alpha: 1.0)

        // Crimson palm aura + rotating eldritch hex ring
        let palmGlow = makeRadialGlowLayer(
            center: origin,
            radius: 66,
            innerColor: hotPink.withAlphaComponent(0.90),
            midColor: accent.withAlphaComponent(0.55)
        )
        root.addSublayer(palmGlow)
        addFadeEnvelope(to: palmGlow, duration: duration, fadeIn: 0.15, fadeOut: 0.32, peakOpacity: 0.95)

        let hexRing = CAShapeLayer()
        hexRing.position = origin
        hexRing.path = Self.makeHexagonPath(radius: 34)
        hexRing.fillColor = NSColor.clear.cgColor
        hexRing.strokeColor = accent.withAlphaComponent(0.88).cgColor
        hexRing.lineWidth = 2.2
        hexRing.shadowColor = accent.cgColor
        hexRing.shadowRadius = 10
        hexRing.shadowOpacity = 0.95
        hexRing.shadowOffset = .zero
        root.addSublayer(hexRing)
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0.0
        spin.toValue = Double.pi * 2.0 * Double(dir)
        spin.duration = 1.6
        spin.repeatCount = .infinity
        hexRing.add(spin, forKey: "spin")
        addFadeEnvelope(to: hexRing, duration: duration, fadeIn: 0.14, fadeOut: 0.28, peakOpacity: 0.90)

        // Mist envelope behind the dual ribbons
        let mist = CAShapeLayer()
        mist.fillColor = NSColor.clear.cgColor
        mist.strokeColor = deepCrimson.withAlphaComponent(0.28).cgColor
        mist.lineWidth = 54
        mist.lineCap = .round
        mist.shadowColor = accent.cgColor
        mist.shadowRadius = 26
        mist.shadowOpacity = 0.95
        mist.shadowOffset = .zero
        root.addSublayer(mist)
        chaosMistLayer = mist

        // Dual intertwined crimson ribbons
        let ribA = CAShapeLayer()
        ribA.fillColor = NSColor.clear.cgColor
        ribA.strokeColor = accent.withAlphaComponent(0.92).cgColor
        ribA.lineWidth = 10.5
        ribA.lineCap = .round
        ribA.lineJoin = .round
        ribA.shadowColor = accent.cgColor
        ribA.shadowRadius = 14
        ribA.shadowOpacity = 1.0
        ribA.shadowOffset = .zero
        root.addSublayer(ribA)
        chaosRibbonA = ribA

        let ribB = CAShapeLayer()
        ribB.fillColor = NSColor.clear.cgColor
        ribB.strokeColor = hotPink.withAlphaComponent(0.88).cgColor
        ribB.lineWidth = 6.5
        ribB.lineCap = .round
        ribB.lineJoin = .round
        ribB.shadowColor = accent.cgColor
        ribB.shadowRadius = 10
        ribB.shadowOpacity = 0.95
        ribB.shadowOffset = .zero
        root.addSublayer(ribB)
        chaosRibbonB = ribB

        // Scarlet rune / chaos particles emitted along the beam line
        let midPt = CGPoint(x: (origin.x + tip.x) * 0.5, y: (origin.y + tip.y) * 0.5)
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = midPt
        emitter.emitterSize = CGSize(width: abs(tip.x - origin.x) * 0.85, height: 34)
        emitter.emitterShape = .rectangle
        emitter.renderMode = .additive

        let runeCell = CAEmitterCell()
        runeCell.contents = getSoftOrbSprite()
        runeCell.birthRate = 52
        runeCell.lifetime = 0.85
        runeCell.lifetimeRange = 0.35
        runeCell.velocity = 65
        runeCell.velocityRange = 45
        runeCell.emissionRange = .pi * 2
        runeCell.yAcceleration = 38
        runeCell.scale = 0.36
        runeCell.scaleRange = 0.22
        runeCell.scaleSpeed = -0.25
        runeCell.alphaSpeed = -1.1
        runeCell.color = accent.cgColor

        let wispCell = CAEmitterCell()
        wispCell.contents = getMistPuffSprite()
        wispCell.birthRate = 28
        wispCell.lifetime = 0.95
        wispCell.lifetimeRange = 0.30
        wispCell.velocity = 40
        wispCell.velocityRange = 30
        wispCell.emissionRange = .pi * 2
        wispCell.scale = 0.72
        wispCell.scaleRange = 0.35
        wispCell.scaleSpeed = 0.25
        wispCell.alphaSpeed = -1.0
        wispCell.color = deepCrimson.withAlphaComponent(0.70).cgColor

        emitter.emitterCells = [runeCell, wispCell]
        root.addSublayer(emitter)

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.3, duration - 0.38)) { [weak self, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
        }

        // 60fps wave animator strictly bounded to `duration`
        updateChaosRibbonsFrame()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateChaosRibbonsFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
    }

    private func updateChaosRibbonsFrame() {
        let elapsed = CACurrentMediaTime() - chaosStartAt
        guard elapsed <= chaosDuration + 0.05 else {
            liveTimer?.invalidate()
            liveTimer = nil
            return
        }

        let progress = max(0.0, min(1.0, elapsed / max(0.1, chaosDuration)))
        let extendT = min(1.0, elapsed / 0.24)
        let fadeOutT = progress > 0.78 ? max(0.0, 1.0 - (progress - 0.78) / 0.22) : 1.0
        chaosPhase += 0.24

        let dx = chaosEnd.x - chaosOrigin.x
        let dy = chaosEnd.y - chaosOrigin.y
        let totalLen = max(1.0, hypot(dx, dy))
        let nx = -dy / totalLen
        let ny = dx / totalLen

        let steps = 40
        let pathA = CGMutablePath()
        let pathB = CGMutablePath()
        let pathMid = CGMutablePath()

        for i in 0...steps {
            let u = CGFloat(i) / CGFloat(steps) * CGFloat(extendT)
            let bx = chaosOrigin.x + dx * u
            let by = chaosOrigin.y + dy * u
            // Amplitude tapers from tight at palms to sweeping waves across screen
            let env = sin(u * .pi * 0.92) * 30.0 + u * 12.0
            let wave1 = sin(u * .pi * 5.2 - chaosPhase) * env
            let wave2 = sin(u * .pi * 5.2 - chaosPhase + .pi) * env * 0.85

            let pA = CGPoint(x: bx + nx * wave1, y: by + ny * wave1)
            let pB = CGPoint(x: bx + nx * wave2, y: by + ny * wave2)
            let pM = CGPoint(x: bx + nx * (wave1 * 0.25), y: by + ny * (wave1 * 0.25))

            if i == 0 {
                pathA.move(to: pA)
                pathB.move(to: pB)
                pathMid.move(to: pM)
            } else {
                pathA.addLine(to: pA)
                pathB.addLine(to: pB)
                pathMid.addLine(to: pM)
            }
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chaosRibbonA?.path = pathA
        chaosRibbonB?.path = pathB
        chaosMistLayer?.path = pathMid
        let op = Float(fadeOutT)
        chaosRibbonA?.opacity = op
        chaosRibbonB?.opacity = op
        chaosMistLayer?.opacity = op
        CATransaction.commit()
    }

    // MARK: - 4. Wanda Crimson Mist Vortex (`wanda_teleport`)

    private func spawnWandaVortex(in root: CALayer, at center: CGPoint, accent: NSColor, radius: CGFloat, isArrival: Bool) {
        let deepCrimson = NSColor(calibratedRed: 0.72, green: 0.05, blue: 0.12, alpha: 1.0)
        let hotPink = NSColor(calibratedRed: 1.0, green: 0.65, blue: 0.72, alpha: 1.0)
        let dur = 0.78

        // Deep radial crimson flash
        let nebula = makeRadialGlowLayer(
            center: center,
            radius: radius * 1.15,
            innerColor: hotPink.withAlphaComponent(0.92),
            midColor: accent.withAlphaComponent(0.68)
        )
        root.addSublayer(nebula)
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = isArrival ? [1.35, 0.95, 0.40] : [0.25, 1.25, 0.55]
        scale.keyTimes = [0.0, 0.35, 1.0]
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 0.96, 0.0]
        fade.keyTimes = [0.0, 0.22, 1.0]
        let nGrp = CAAnimationGroup()
        nGrp.animations = [scale, fade]
        nGrp.duration = dur
        nGrp.timingFunction = CAMediaTimingFunction(name: .easeOut)
        nGrp.fillMode = .forwards
        nGrp.isRemovedOnCompletion = false
        nebula.add(nGrp, forKey: "nebula")

        // 3 nested swirling vortex arc rings
        for i in 0..<3 {
            let r = radius * (0.48 + CGFloat(i) * 0.26)
            let arc = CAShapeLayer()
            arc.position = center
            let p = CGMutablePath()
            p.addArc(center: .zero, radius: r, startAngle: 0, endAngle: .pi * 1.45, clockwise: false)
            arc.path = p
            arc.fillColor = NSColor.clear.cgColor
            arc.strokeColor = (i == 0 ? hotPink : accent).withAlphaComponent(0.92).cgColor
            arc.lineWidth = CGFloat(6.0 - Double(i) * 1.4)
            arc.lineCap = .round
            arc.shadowColor = deepCrimson.cgColor
            arc.shadowRadius = 14
            arc.shadowOpacity = 1.0
            arc.shadowOffset = .zero
            root.addSublayer(arc)

            let rot = CABasicAnimation(keyPath: "transform.rotation.z")
            rot.fromValue = Double(i) * 1.8
            rot.toValue = Double(i) * 1.8 + (i % 2 == 0 ? 1.0 : -1.0) * Double.pi * 3.4
            let sc = CABasicAnimation(keyPath: "transform.scale")
            sc.fromValue = isArrival ? 1.45 : 0.35
            sc.toValue = isArrival ? 0.45 : 1.55
            let op = CAKeyframeAnimation(keyPath: "opacity")
            op.values = [0.0, 0.95, 0.0]
            op.keyTimes = [0.0, 0.25, 1.0]

            let grp = CAAnimationGroup()
            grp.animations = [rot, sc, op]
            grp.duration = dur
            grp.timingFunction = CAMediaTimingFunction(name: .easeOut)
            grp.fillMode = .forwards
            grp.isRemovedOnCompletion = false
            arc.add(grp, forKey: "vortexArc")
        }

        // Swirling crimson mist & ember burst
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = center
        emitter.emitterSize = CGSize(width: radius * 0.55, height: radius * 0.55)
        emitter.emitterShape = .circle
        emitter.renderMode = .additive

        let mist = CAEmitterCell()
        mist.contents = getMistPuffSprite()
        mist.birthRate = 60
        mist.lifetime = 0.65
        mist.lifetimeRange = 0.20
        mist.velocity = 130
        mist.velocityRange = 65
        mist.emissionRange = .pi * 2
        mist.scale = 0.85
        mist.scaleRange = 0.40
        mist.scaleSpeed = 0.35
        mist.alphaSpeed = -1.45
        mist.color = accent.withAlphaComponent(0.75).cgColor

        let embers = CAEmitterCell()
        embers.contents = getSoftOrbSprite()
        embers.birthRate = 75
        embers.lifetime = 0.58
        embers.lifetimeRange = 0.22
        embers.velocity = 185
        embers.velocityRange = 90
        embers.emissionRange = .pi * 2
        embers.scale = 0.35
        embers.scaleRange = 0.20
        embers.scaleSpeed = -0.45
        embers.alphaSpeed = -1.65
        embers.color = hotPink.cgColor

        emitter.emitterCells = [mist, embers]
        root.addSublayer(emitter)

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
        }
    }

    // MARK: - 5 & 7. Black Widow Grapple Cable (`widow_grapple`) & Spider-Man Web Tether (`spider_swing`)

    private func playTetherEffect(in root: CALayer, duration: Double, accent: NSColor, customAnchor: CGPoint?, isWeb: Bool) {
        tetherIsWeb = isWeb
        let pet = livePetLocalFrame
        let dir = openDirection(from: pet)

        if let anchor = customAnchor {
            tetherAnchorLocal = anchor
        } else {
            let offsetX = dir * min(380, openHorizontalRoom(from: pet, dir: dir) * 0.62)
            tetherAnchorLocal = CGPoint(
                x: min(max(pet.midX + offsetX, activeVisibleLocal.minX + 32), activeVisibleLocal.maxX - 32),
                y: activeVisibleLocal.maxY - 2
            )
        }

        let handPt = currentHandPointLocal()

        // Ceiling latch visual (web splat dot OR metallic grapple reticle spark)
        let latch = CAShapeLayer()
        latch.position = tetherAnchorLocal
        if isWeb {
            latch.path = Self.makeMiniWebDotPath(radius: 14)
            latch.fillColor = NSColor(calibratedWhite: 0.98, alpha: 0.85).cgColor
            latch.strokeColor = NSColor.white.cgColor
            latch.lineWidth = 1.4
        } else {
            latch.path = CGPath(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18), transform: nil)
            latch.fillColor = accent.withAlphaComponent(0.35).cgColor
            latch.strokeColor = accent.cgColor
            latch.lineWidth = 2.2
            latch.shadowColor = accent.cgColor
            latch.shadowRadius = 10
            latch.shadowOpacity = 1.0
            latch.shadowOffset = .zero
        }
        root.addSublayer(latch)
        addDelayedFadeEnvelope(to: latch, delay: 0.12, duration: max(0.3, duration - 0.12), fadeIn: 0.06, fadeOut: 0.22, peakOpacity: 0.95)

        // Outer glow/sheen stroke
        let outer = CAShapeLayer()
        outer.fillColor = NSColor.clear.cgColor
        outer.strokeColor = isWeb
            ? NSColor(calibratedRed: 0.85, green: 0.90, blue: 0.96, alpha: 0.42).cgColor
            : accent.withAlphaComponent(0.55).cgColor
        outer.lineWidth = isWeb ? 4.4 : 6.0
        outer.lineCap = .round
        outer.shadowColor = isWeb ? NSColor.white.cgColor : accent.cgColor
        outer.shadowRadius = isWeb ? 5 : 10
        outer.shadowOpacity = 0.9
        outer.shadowOffset = .zero
        root.addSublayer(outer)
        tetherOuterLayer = outer

        // Crisp core cable / web filament
        let core = CAShapeLayer()
        core.fillColor = NSColor.clear.cgColor
        core.strokeColor = isWeb
            ? NSColor(calibratedWhite: 0.99, alpha: 0.96).cgColor
            : NSColor(calibratedRed: 0.82, green: 0.88, blue: 0.96, alpha: 0.96).cgColor
        core.lineWidth = isWeb ? 2.1 : 2.4
        core.lineCap = .round
        root.addSublayer(core)
        tetherCoreLayer = core

        updateTetherLine()

        // Fast shoot-up animation (0 -> 1 in 0.14s)
        for l in [outer, core] {
            let shoot = CABasicAnimation(keyPath: "strokeEnd")
            shoot.fromValue = 0.0
            shoot.toValue = 1.0
            shoot.duration = 0.14
            shoot.timingFunction = CAMediaTimingFunction(name: .easeOut)
            l.add(shoot, forKey: "tetherShoot")
        }

        // Electric zip sparks (Black Widow) or silk breeze micro-sparks (Spider-Man)
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = handPt
        emitter.emitterSize = CGSize(width: 14, height: 14)
        emitter.emitterShape = .point
        emitter.renderMode = .additive

        let spark = CAEmitterCell()
        spark.contents = isWeb ? getSoftOrbSprite() : getSharpSparkSprite()
        spark.birthRate = isWeb ? 26 : 68
        spark.lifetime = isWeb ? 0.36 : 0.42
        spark.lifetimeRange = 0.16
        spark.velocity = isWeb ? 75 : 175
        spark.velocityRange = isWeb ? 40 : 95
        spark.emissionRange = .pi * 2
        spark.yAcceleration = isWeb ? -40 : -210
        spark.scale = isWeb ? 0.20 : 0.34
        spark.scaleRange = 0.14
        spark.scaleSpeed = -0.45
        spark.alphaSpeed = -2.2
        spark.color = isWeb ? NSColor(calibratedWhite: 0.98, alpha: 0.85).cgColor : accent.cgColor

        emitter.emitterCells = [spark]
        root.addSublayer(emitter)
        tetherSparkEmitter = emitter

        // Release tether smoothly near the end of swing/zip
        let releaseAt = max(0.35, duration * (isWeb ? 0.88 : 0.62))
        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + releaseAt) { [weak self, weak outer, weak core, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
            for l in [outer, core].compactMap({ $0 }) {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1.0
                fade.toValue = 0.0
                fade.duration = 0.22
                fade.fillMode = .forwards
                fade.isRemovedOnCompletion = false
                l.add(fade, forKey: "tetherRelease")
            }
        }
    }

    private func currentHandPointLocal() -> CGPoint {
        CGPoint(
            x: livePetLocalFrame.midX + CGFloat(livePetFacing) * livePetLocalFrame.width * 0.12,
            y: livePetLocalFrame.minY + livePetLocalFrame.height * 0.72
        )
    }

    private func updateTetherLine() {
        let handPt = currentHandPointLocal()
        let path = CGMutablePath()
        path.move(to: handPt)
        if tetherIsWeb {
            // Very subtle silk tension curve for Spider-Man web
            let midX = (handPt.x + tetherAnchorLocal.x) * 0.5
            let midY = (handPt.y + tetherAnchorLocal.y) * 0.5
            let dx = tetherAnchorLocal.x - handPt.x
            let bowX = midX - dx * 0.04
            path.addQuadCurve(to: tetherAnchorLocal, control: CGPoint(x: bowX, y: midY))
        } else {
            // Razor-taut metallic grapple cable for Black Widow
            path.addLine(to: tetherAnchorLocal)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tetherOuterLayer?.path = path
        tetherCoreLayer?.path = path
        tetherSparkEmitter?.emitterPosition = handPt
        CATransaction.commit()
    }

    // MARK: - 6. Black Widow High-Voltage Shock Batons (`widow_shock`)

    private func playWidowShock(in root: CALayer, duration: Double, accent: NSColor) {
        shockLayers.removeAll()
        shockStartAt = CACurrentMediaTime()
        shockDuration = duration

        let electricCore = NSColor(calibratedRed: 0.90, green: 0.98, blue: 1.0, alpha: 1.0)
        let center = CGPoint(x: livePetLocalFrame.midX, y: livePetLocalFrame.midY)

        // Electric ambient aura pulse around pet
        let aura = makeRadialGlowLayer(
            center: center,
            radius: max(110, livePetLocalFrame.width * 0.78),
            innerColor: electricCore.withAlphaComponent(0.35),
            midColor: accent.withAlphaComponent(0.28)
        )
        root.addSublayer(aura)
        addFadeEnvelope(to: aura, duration: duration, fadeIn: 0.08, fadeOut: 0.25, peakOpacity: 0.92)
        addScalePulse(to: aura, from: 0.85, to: 1.18, duration: 0.14, repeatCount: Float(duration / 0.14))

        // 5 procedural jagged lightning arc pairs (outer glow + sharp white-cyan core)
        for _ in 0..<5 {
            let outer = CAShapeLayer()
            outer.fillColor = NSColor.clear.cgColor
            outer.strokeColor = accent.withAlphaComponent(0.62).cgColor
            outer.lineWidth = 7.0
            outer.lineCap = .round
            outer.lineJoin = .miter
            outer.shadowColor = accent.cgColor
            outer.shadowRadius = 12
            outer.shadowOpacity = 1.0
            outer.shadowOffset = .zero
            root.addSublayer(outer)

            let core = CAShapeLayer()
            core.fillColor = NSColor.clear.cgColor
            core.strokeColor = electricCore.cgColor
            core.lineWidth = 1.9
            core.lineCap = .round
            core.lineJoin = .miter
            root.addSublayer(core)

            shockLayers.append((outer: outer, core: core))
        }

        // High-voltage crackle sparks
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = center
        emitter.emitterSize = CGSize(width: livePetLocalFrame.width * 0.75, height: livePetLocalFrame.height * 0.75)
        emitter.emitterShape = .rectangle
        emitter.renderMode = .additive

        let spark = CAEmitterCell()
        spark.contents = getSharpSparkSprite()
        spark.birthRate = 65
        spark.lifetime = 0.34
        spark.lifetimeRange = 0.16
        spark.velocity = 175
        spark.velocityRange = 110
        spark.emissionRange = .pi * 2
        spark.yAcceleration = -160
        spark.scale = 0.32
        spark.scaleRange = 0.18
        spark.scaleSpeed = -0.65
        spark.alphaSpeed = -2.4
        spark.color = electricCore.cgColor

        emitter.emitterCells = [spark]
        root.addSublayer(emitter)

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.25, duration - 0.28)) { [weak self, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
        }

        // 22fps jagged lightning re-synthesis strictly for `duration`
        updateShockLightningFrame()
        let timer = Timer(timeInterval: 1.0 / 22.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateShockLightningFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
    }

    private func updateShockLightningFrame() {
        let elapsed = CACurrentMediaTime() - shockStartAt
        guard elapsed <= shockDuration + 0.04 else {
            liveTimer?.invalidate()
            liveTimer = nil
            return
        }
        let progress = max(0.0, min(1.0, elapsed / max(0.1, shockDuration)))
        let fadeOut: Float = progress > 0.80 ? Float(max(0.0, 1.0 - (progress - 0.80) / 0.20)) : 1.0

        let pet = livePetLocalFrame
        let center = CGPoint(x: pet.midX, y: pet.midY)
        let baseR = max(pet.width, pet.height) * 0.48

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (idx, pair) in shockLayers.enumerated() {
            let startAngle = CGFloat.random(in: 0...(2 * .pi))
            let arcSweep = CGFloat.random(in: 0.75...1.95) * (idx % 2 == 0 ? 1.0 : -1.0)
            let rStart = baseR * CGFloat.random(in: 0.32...0.68)
            let rEnd = baseR * CGFloat.random(in: 0.92...1.52)

            let p0 = CGPoint(x: center.x + cos(startAngle) * rStart, y: center.y + sin(startAngle) * rStart)
            let p1 = CGPoint(x: center.x + cos(startAngle + arcSweep) * rEnd, y: center.y + sin(startAngle + arcSweep) * rEnd)
            let bolt = Self.makeJaggedLightningPath(from: p0, to: p1, segments: 7, jitter: 22.0, addBranch: idx < 3)
            pair.outer.path = bolt
            pair.core.path = bolt
            let flicker = Float.random(in: 0.72...1.0) * fadeOut
            pair.outer.opacity = flicker
            pair.core.opacity = flicker
        }
        CATransaction.commit()
    }

    // MARK: - 8. Spider-Man Triple Web Shot + Geometric Web Splat Decal (`spider_web_splat`)

    private func playSpiderWebSplat(in root: CALayer, duration: Double, accent: NSColor) {
        let pet = livePetLocalFrame
        let dir = openDirection(from: pet)
        let room = openHorizontalRoom(from: pet, dir: dir)
        let dist = min(640.0, max(360.0, room * 0.72))

        let wristOrigin = CGPoint(
            x: pet.midX + dir * pet.width * 0.14,
            y: pet.minY + pet.height * 0.56
        )
        let targetCenter = CGPoint(
            x: min(max(wristOrigin.x + dir * dist, activeVisibleLocal.minX + 120), activeVisibleLocal.maxX - 120),
            y: min(max(wristOrigin.y + CGFloat.random(in: 70...175), activeVisibleLocal.minY + 130), activeVisibleLocal.maxY - 130)
        )

        let webWhite = accent.blended(withFraction: 0.5, of: .white) ?? NSColor.white

        // 3 rapid staggered web strands whipping across screen
        let strandOffsets: [CGPoint] = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: -22 * dir, y: 26),
            CGPoint(x: 18 * dir, y: -20)
        ]

        for (i, off) in strandOffsets.enumerated() {
            let strandEnd = CGPoint(x: targetCenter.x + off.x, y: targetCenter.y + off.y)
            let strandPath = CGMutablePath()
            strandPath.move(to: wristOrigin)
            let ctrl = CGPoint(
                x: (wristOrigin.x + strandEnd.x) * 0.5,
                y: (wristOrigin.y + strandEnd.y) * 0.5 + CGFloat(i - 1) * 18.0
            )
            strandPath.addQuadCurve(to: strandEnd, control: ctrl)

            let strand = CAShapeLayer()
            strand.path = strandPath
            strand.fillColor = NSColor.clear.cgColor
            strand.strokeColor = webWhite.withAlphaComponent(0.95).cgColor
            strand.lineWidth = i == 0 ? 3.2 : 2.2
            strand.lineCap = .round
            strand.shadowColor = NSColor.white.cgColor
            strand.shadowRadius = 6
            strand.shadowOpacity = 0.85
            strand.shadowOffset = .zero
            strand.strokeEnd = 0
            root.addSublayer(strand)

            let startDelay = Double(i) * 0.09
            let whipDur = 0.14

            let shootEnd = CABasicAnimation(keyPath: "strokeEnd")
            shootEnd.fromValue = 0.0
            shootEnd.toValue = 1.0
            shootEnd.duration = whipDur
            shootEnd.beginTime = 0.0
            shootEnd.timingFunction = CAMediaTimingFunction(name: .easeOut)
            shootEnd.fillMode = .forwards

            let releaseStart = CABasicAnimation(keyPath: "strokeStart")
            releaseStart.fromValue = 0.0
            releaseStart.toValue = 1.0
            releaseStart.duration = 0.16
            releaseStart.beginTime = whipDur + 0.05
            releaseStart.timingFunction = CAMediaTimingFunction(name: .easeIn)
            releaseStart.fillMode = .forwards

            let grp = CAAnimationGroup()
            grp.animations = [shootEnd, releaseStart]
            grp.beginTime = CACurrentMediaTime() + startDelay
            grp.duration = whipDur + 0.24
            grp.fillMode = .forwards
            grp.isRemovedOnCompletion = false
            strand.add(grp, forKey: "webWhip")
        }

        // Geometric translucent spiderweb decal blooming at impact point
        let webRadius: CGFloat = 108.0
        let impactDelay = 0.13
        let decalDur = max(0.8, duration - impactDelay)

        let decalContainer = CALayer()
        decalContainer.position = targetCenter
        decalContainer.opacity = 0
        root.addSublayer(decalContainer)

        // Subtle frosted glow backing
        let webGlow = makeRadialGlowLayer(
            center: .zero,
            radius: webRadius * 1.05,
            innerColor: NSColor(calibratedWhite: 1.0, alpha: 0.24),
            midColor: NSColor(calibratedRed: 0.85, green: 0.92, blue: 1.0, alpha: 0.10)
        )
        decalContainer.addSublayer(webGlow)

        // Geometric spiderweb spokes + scalloped rings
        let webLayer = CAShapeLayer()
        webLayer.path = Self.makeSpiderWebDecalPath(radius: webRadius, spokes: 9, rings: 5)
        webLayer.fillColor = NSColor.clear.cgColor
        webLayer.strokeColor = webWhite.withAlphaComponent(0.86).cgColor
        webLayer.lineWidth = 2.0
        webLayer.lineCap = .round
        webLayer.lineJoin = .round
        webLayer.shadowColor = NSColor(calibratedWhite: 0.0, alpha: 0.45).cgColor
        webLayer.shadowRadius = 4
        webLayer.shadowOpacity = 0.55
        webLayer.shadowOffset = CGSize(width: 0, height: -1)
        decalContainer.addSublayer(webLayer)

        // Sticky center splat hub
        let hubLayer = CAShapeLayer()
        hubLayer.path = Self.makeMiniWebDotPath(radius: 13)
        hubLayer.fillColor = webWhite.withAlphaComponent(0.82).cgColor
        hubLayer.strokeColor = NSColor.white.cgColor
        hubLayer.lineWidth = 1.2
        decalContainer.addSublayer(hubLayer)

        // Elastic splat pop-open + hold + smooth fade out
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [0.12, 1.08, 0.97, 1.0, 1.03]
        pop.keyTimes = [0.0, 0.10, 0.16, 0.24, 1.0]
        pop.duration = decalDur
        pop.beginTime = CACurrentMediaTime() + impactDelay
        pop.fillMode = .forwards
        pop.isRemovedOnCompletion = false
        decalContainer.add(pop, forKey: "splatPop")

        addDelayedFadeEnvelope(to: decalContainer, delay: impactDelay, duration: decalDur, fadeIn: 0.06, fadeOut: 0.55, peakOpacity: 0.92)

        // Impact silk droplets
        let droplets = CAEmitterLayer()
        droplets.emitterPosition = targetCenter
        droplets.emitterSize = CGSize(width: 18, height: 18)
        droplets.emitterShape = .circle
        let drop = CAEmitterCell()
        drop.contents = getSoftOrbSprite()
        drop.birthRate = 55
        drop.lifetime = 0.45
        drop.lifetimeRange = 0.15
        drop.velocity = 170
        drop.velocityRange = 80
        drop.emissionRange = .pi * 2
        drop.yAcceleration = -180
        drop.scale = 0.24
        drop.scaleRange = 0.12
        drop.scaleSpeed = -0.35
        drop.alphaSpeed = -1.9
        drop.color = webWhite.cgColor
        droplets.emitterCells = [drop]
        droplets.birthRate = 0
        root.addSublayer(droplets)

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + impactDelay) { [weak self, weak droplets] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            droplets?.birthRate = 1.0
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + impactDelay + 0.18) { [weak self, weak droplets] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            droplets?.birthRate = 0.0
        }
    }

    // MARK: - 9. Baby Groot Warm Golden Fireflies (`groot_fireflies`)

    private func playGrootFireflies(in root: CALayer, duration: Double, accent: NSColor) {
        let pet = livePetLocalFrame
        let center = CGPoint(x: pet.midX, y: pet.midY)
        let warmGold = accent
        let softAmber = NSColor(calibratedRed: 1.0, green: 0.95, blue: 0.68, alpha: 1.0)

        // Warm golden body aura shimmer
        let aura = makeRadialGlowLayer(
            center: center,
            radius: max(135, pet.width * 0.95),
            innerColor: softAmber.withAlphaComponent(0.32),
            midColor: warmGold.withAlphaComponent(0.18)
        )
        root.addSublayer(aura)
        addFadeEnvelope(to: aura, duration: duration, fadeIn: 0.35, fadeOut: 0.55, peakOpacity: 0.95)

        // 32 glowing golden firefly orbs drifting gently upward in a wide organic radius
        let count = 32
        for i in 0..<count {
            let spreadX = CGFloat.random(in: -300...300)
            let startX = min(max(center.x + spreadX, activeVisibleLocal.minX + 24), activeVisibleLocal.maxX - 24)
            let startY = min(max(pet.minY + CGFloat.random(in: 10...(pet.height * 1.15)), activeVisibleLocal.minY + 18), activeVisibleLocal.maxY - 60)
            let riseY = CGFloat.random(in: 190...390)
            let endY = min(activeVisibleLocal.maxY - 24, startY + riseY)

            let orbRadius = CGFloat.random(in: 4.0...8.5)
            let orb = CALayer()
            orb.frame = CGRect(x: startX - orbRadius, y: startY - orbRadius, width: orbRadius * 2, height: orbRadius * 2)
            orb.cornerRadius = orbRadius
            orb.backgroundColor = (i % 3 == 0 ? softAmber : warmGold).cgColor
            orb.shadowColor = warmGold.cgColor
            orb.shadowRadius = orbRadius * 2.2
            orb.shadowOpacity = 1.0
            orb.shadowOffset = .zero
            orb.opacity = 0
            root.addSublayer(orb)

            let orbDelay = Double.random(in: 0.0...(duration * 0.28))
            let orbDur = max(1.1, duration - orbDelay)

            // Gentle sinusoidal upward drift path
            let swayA = CGFloat.random(in: -48...48)
            let swayB = CGFloat.random(in: -52...52)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: startX, y: startY))
            path.addCurve(
                to: CGPoint(x: min(max(startX + swayB * 0.6, activeVisibleLocal.minX + 20), activeVisibleLocal.maxX - 20), y: endY),
                control1: CGPoint(x: startX + swayA, y: startY + (endY - startY) * 0.35),
                control2: CGPoint(x: startX - swayA * 0.7, y: startY + (endY - startY) * 0.72)
            )

            let move = CAKeyframeAnimation(keyPath: "position")
            move.path = path
            move.calculationMode = .paced

            let twinkle = CAKeyframeAnimation(keyPath: "opacity")
            twinkle.values = [0.0, 0.95, 0.35, 1.0, 0.45, 0.90, 0.0]
            twinkle.keyTimes = [0.0, 0.14, 0.32, 0.52, 0.70, 0.84, 1.0]

            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [0.45, 1.15, 0.80, 1.25, 0.75, 0.40]
            scale.keyTimes = [0.0, 0.20, 0.42, 0.65, 0.85, 1.0]

            let grp = CAAnimationGroup()
            grp.animations = [move, twinkle, scale]
            grp.beginTime = CACurrentMediaTime() + orbDelay
            grp.duration = orbDur
            grp.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            grp.fillMode = .forwards
            grp.isRemovedOnCompletion = false
            orb.add(grp, forKey: "fireflyDrift")
        }

        // Fine warm golden stardust pollen emitter
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = CGPoint(x: center.x, y: pet.minY + pet.height * 0.45)
        emitter.emitterSize = CGSize(width: min(440, activeVisibleLocal.width * 0.45), height: pet.height * 0.8)
        emitter.emitterShape = .rectangle
        emitter.renderMode = .additive

        let dust = CAEmitterCell()
        dust.contents = getSoftOrbSprite()
        dust.birthRate = 28
        dust.lifetime = 1.65
        dust.lifetimeRange = 0.55
        dust.velocity = 42
        dust.velocityRange = 25
        dust.emissionLongitude = .pi * 0.5
        dust.emissionRange = .pi * 0.55
        dust.yAcceleration = 24
        dust.scale = 0.22
        dust.scaleRange = 0.12
        dust.alphaSpeed = -0.58
        dust.color = softAmber.cgColor

        emitter.emitterCells = [dust]
        root.addSublayer(emitter)

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.4, duration - 0.65)) { [weak self, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
        }
    }

    // MARK: - 10. Hero Slam Ground Shockwave (`hero_slam`)

    private func spawnHeroGroundShockwave(in root: CALayer, at footPoint: CGPoint, accent: NSColor, span: CGFloat) {
        let dur = 0.68

        // Primary flattened elliptical shockwave ring at feet
        let ring = CAShapeLayer()
        ring.position = footPoint
        ring.path = CGPath(ellipseIn: CGRect(x: -span * 0.22, y: -span * 0.065, width: span * 0.44, height: span * 0.13), transform: nil)
        ring.fillColor = NSColor.clear.cgColor
        ring.strokeColor = accent.withAlphaComponent(0.95).cgColor
        ring.lineWidth = 5.0
        ring.shadowColor = accent.cgColor
        ring.shadowRadius = 14
        ring.shadowOpacity = 1.0
        ring.shadowOffset = .zero
        root.addSublayer(ring)
        animateExpandingRing(ring, fromScale: 0.25, toScale: 2.65, duration: dur)

        // Inner bright flash ring
        let inner = CAShapeLayer()
        inner.position = footPoint
        inner.path = CGPath(ellipseIn: CGRect(x: -span * 0.15, y: -span * 0.045, width: span * 0.30, height: span * 0.09), transform: nil)
        inner.fillColor = NSColor.clear.cgColor
        inner.strokeColor = NSColor.white.withAlphaComponent(0.92).cgColor
        inner.lineWidth = 3.0
        root.addSublayer(inner)
        animateExpandingRing(inner, fromScale: 0.20, toScale: 2.1, duration: dur * 0.72)

        // Upward impact spark debris
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = footPoint
        emitter.emitterSize = CGSize(width: span * 0.3, height: 6)
        emitter.emitterShape = .line
        emitter.renderMode = .additive

        let spark = CAEmitterCell()
        spark.contents = getSharpSparkSprite()
        spark.birthRate = 90
        spark.lifetime = 0.50
        spark.lifetimeRange = 0.20
        spark.velocity = 220
        spark.velocityRange = 120
        spark.emissionLongitude = .pi * 0.5
        spark.emissionRange = .pi * 0.75
        spark.yAcceleration = -420
        spark.scale = 0.34
        spark.scaleRange = 0.18
        spark.scaleSpeed = -0.50
        spark.alphaSpeed = -1.9
        spark.color = accent.cgColor

        emitter.emitterCells = [spark]
        root.addSublayer(emitter)

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
        }
    }

    // MARK: - 11. Iori Yagami Yami Barai Ground Purple Flame Wave (`iori_yami_barai`)

    private func playIoriYamiBarai(in root: CALayer, duration: Double, accent: NSColor) {
        let pet = livePetLocalFrame
        let dir = openDirection(from: pet)
        let room = openHorizontalRoom(from: pet, dir: dir)
        let travelDist = min(920.0, max(520.0, room * 0.90))

        let startX = pet.midX + dir * pet.width * 0.22
        let endX = min(max(startX + dir * travelDist, activeVisibleLocal.minX + 36), activeVisibleLocal.maxX - 36)
        let groundY = max(activeVisibleLocal.minY + 14.0, pet.minY + pet.height * 0.06)

        let deepViolet = NSColor(calibratedRed: 0.42, green: 0.11, blue: 0.85, alpha: 1.0)
        let brightFuchsia = NSColor(calibratedRed: 0.85, green: 0.27, blue: 0.94, alpha: 1.0)
        let whiteCore = NSColor(calibratedRed: 0.98, green: 0.92, blue: 1.0, alpha: 1.0)

        let travelDur = min(1.05, max(0.65, duration * 0.52))
        let totalDur = max(1.3, duration)

        // 1. Ground scorch purple energy rail stretching behind the wave
        let railPath = CGMutablePath()
        railPath.move(to: CGPoint(x: startX, y: groundY))
        railPath.addLine(to: CGPoint(x: endX, y: groundY))

        let scorchGlow = CAShapeLayer()
        scorchGlow.path = railPath
        scorchGlow.fillColor = NSColor.clear.cgColor
        scorchGlow.strokeColor = deepViolet.withAlphaComponent(0.75).cgColor
        scorchGlow.lineWidth = 22.0
        scorchGlow.lineCap = .round
        scorchGlow.shadowColor = accent.cgColor
        scorchGlow.shadowRadius = 20
        scorchGlow.shadowOpacity = 1.0
        scorchGlow.shadowOffset = .zero
        scorchGlow.strokeEnd = 0
        root.addSublayer(scorchGlow)

        let scorchCore = CAShapeLayer()
        scorchCore.path = railPath
        scorchCore.fillColor = NSColor.clear.cgColor
        scorchCore.strokeColor = whiteCore.withAlphaComponent(0.92).cgColor
        scorchCore.lineWidth = 5.5
        scorchCore.lineCap = .round
        scorchCore.strokeEnd = 0
        root.addSublayer(scorchCore)

        for (idx, layer) in [scorchGlow, scorchCore].enumerated() {
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0.0
            draw.toValue = 1.0
            draw.duration = travelDur
            draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
            draw.fillMode = .forwards
            draw.isRemovedOnCompletion = false
            layer.add(draw, forKey: "drawRail")

            let clear = CABasicAnimation(keyPath: "strokeStart")
            clear.fromValue = 0.0
            clear.toValue = 1.0
            clear.beginTime = CACurrentMediaTime() + travelDur * 0.35
            clear.duration = max(0.45, totalDur - travelDur * 0.35)
            clear.timingFunction = CAMediaTimingFunction(name: .easeIn)
            clear.fillMode = .forwards
            clear.isRemovedOnCompletion = false
            layer.add(clear, forKey: "clearRail")

            addFadeEnvelope(to: layer, duration: totalDur, fadeIn: 0.06, fadeOut: 0.35, peakOpacity: idx == 0 ? 0.92 : 1.0)
        }

        // 2. Jagged leaping purple flame tongue ribbon surging along the ground
        let flamePointsCount = 26
        var outerPts: [CGPoint] = []
        var corePts: [CGPoint] = []
        for i in 0...flamePointsCount {
            let frac = CGFloat(i) / CGFloat(flamePointsCount)
            let x = startX + (endX - startX) * frac
            let lick = abs(sin(frac * .pi * 7.5)) * 56.0 + abs(cos(frac * .pi * 13.0)) * 22.0
            let env = sin(frac * .pi)
            outerPts.append(CGPoint(x: x, y: groundY + lick * (0.35 + 0.65 * env)))
            corePts.append(CGPoint(x: x, y: groundY + lick * (0.20 + 0.42 * env)))
        }

        let flameOuter = CAShapeLayer()
        flameOuter.path = Self.makeSmoothPath(points: outerPts)
        flameOuter.fillColor = NSColor.clear.cgColor
        flameOuter.strokeColor = brightFuchsia.withAlphaComponent(0.92).cgColor
        flameOuter.lineWidth = 14.0
        flameOuter.lineCap = .round
        flameOuter.lineJoin = .round
        flameOuter.shadowColor = accent.cgColor
        flameOuter.shadowRadius = 18
        flameOuter.shadowOpacity = 1.0
        flameOuter.shadowOffset = .zero
        flameOuter.strokeEnd = 0
        root.addSublayer(flameOuter)

        let flameCore = CAShapeLayer()
        flameCore.path = Self.makeSmoothPath(points: corePts)
        flameCore.fillColor = NSColor.clear.cgColor
        flameCore.strokeColor = whiteCore.withAlphaComponent(0.95).cgColor
        flameCore.lineWidth = 4.5
        flameCore.lineCap = .round
        flameCore.lineJoin = .round
        flameCore.strokeEnd = 0
        root.addSublayer(flameCore)

        for layer in [flameOuter, flameCore] {
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            draw.fromValue = 0.0
            draw.toValue = 1.0
            draw.duration = travelDur
            draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
            draw.fillMode = .forwards
            draw.isRemovedOnCompletion = false
            layer.add(draw, forKey: "waveAdvance")

            let trail = CABasicAnimation(keyPath: "strokeStart")
            trail.fromValue = 0.0
            trail.toValue = 1.0
            trail.beginTime = CACurrentMediaTime() + travelDur * 0.28
            trail.duration = max(0.45, totalDur - travelDur * 0.30)
            trail.timingFunction = CAMediaTimingFunction(name: .easeIn)
            trail.fillMode = .forwards
            trail.isRemovedOnCompletion = false
            layer.add(trail, forKey: "waveTrail")

            addFadeEnvelope(to: layer, duration: totalDur, fadeIn: 0.05, fadeOut: 0.30, peakOpacity: 1.0)
        }

        // 3. Surging crescent flame crest riding the front edge of the wave
        let crest = CAShapeLayer()
        let crestPath = CGMutablePath()
        crestPath.move(to: CGPoint(x: -dir * 38, y: 0))
        crestPath.addQuadCurve(to: CGPoint(x: dir * 24, y: 72), control: CGPoint(x: dir * 40, y: 24))
        crestPath.addQuadCurve(to: CGPoint(x: -dir * 12, y: 98), control: CGPoint(x: dir * 14, y: 92))
        crestPath.addQuadCurve(to: CGPoint(x: -dir * 46, y: 12), control: CGPoint(x: -dir * 14, y: 46))
        crestPath.closeSubpath()
        crest.path = crestPath
        crest.position = CGPoint(x: startX, y: groundY)
        crest.fillColor = accent.withAlphaComponent(0.92).cgColor
        crest.strokeColor = whiteCore.withAlphaComponent(0.95).cgColor
        crest.lineWidth = 3.5
        crest.shadowColor = deepViolet.cgColor
        crest.shadowRadius = 24
        crest.shadowOpacity = 1.0
        crest.shadowOffset = .zero
        root.addSublayer(crest)

        let crestMove = CABasicAnimation(keyPath: "position.x")
        crestMove.fromValue = startX
        crestMove.toValue = endX
        crestMove.duration = travelDur
        crestMove.timingFunction = CAMediaTimingFunction(name: .easeOut)
        crestMove.fillMode = .forwards
        crestMove.isRemovedOnCompletion = false
        crest.add(crestMove, forKey: "crestSweep")

        let crestScale = CAKeyframeAnimation(keyPath: "transform.scale")
        crestScale.values = [0.45, 1.18, 1.05, 1.32, 0.25]
        crestScale.keyTimes = [0.0, 0.16, 0.72, 0.90, 1.0]
        crestScale.duration = travelDur + 0.22
        crestScale.fillMode = .forwards
        crestScale.isRemovedOnCompletion = false
        crest.add(crestScale, forKey: "crestScale")
        addFadeEnvelope(to: crest, duration: travelDur + 0.24, fadeIn: 0.05, fadeOut: 0.22, peakOpacity: 1.0)

        // 4. Sweeping purple ember emitter following the wave front
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = CGPoint(x: startX, y: groundY + 18)
        emitter.emitterSize = CGSize(width: 28, height: 22)
        emitter.emitterShape = .rectangle
        emitter.renderMode = .additive

        let flamePuff = CAEmitterCell()
        flamePuff.contents = getSoftOrbSprite()
        flamePuff.birthRate = 95
        flamePuff.lifetime = 0.58
        flamePuff.lifetimeRange = 0.22
        flamePuff.velocity = 155
        flamePuff.velocityRange = 80
        flamePuff.emissionLongitude = dir >= 0 ? (.pi * 0.68) : (.pi * 0.32)
        flamePuff.emissionRange = .pi * 0.45
        flamePuff.yAcceleration = 260
        flamePuff.scale = 0.62
        flamePuff.scaleRange = 0.32
        flamePuff.scaleSpeed = -0.65
        flamePuff.alphaSpeed = -1.65
        flamePuff.color = accent.cgColor

        let ember = CAEmitterCell()
        ember.contents = getSharpSparkSprite()
        ember.birthRate = 120
        ember.lifetime = 0.72
        ember.lifetimeRange = 0.28
        ember.velocity = 240
        ember.velocityRange = 130
        ember.emissionLongitude = .pi * 0.5
        ember.emissionRange = .pi * 0.65
        ember.yAcceleration = 180
        ember.scale = 0.28
        ember.scaleRange = 0.15
        ember.alphaSpeed = -1.35
        ember.color = whiteCore.cgColor

        emitter.emitterCells = [flamePuff, ember]
        root.addSublayer(emitter)

        let emitMove = CABasicAnimation(keyPath: "emitterPosition.x")
        emitMove.fromValue = startX
        emitMove.toValue = endX
        emitMove.duration = travelDur
        emitMove.timingFunction = CAMediaTimingFunction(name: .easeOut)
        emitMove.fillMode = .forwards
        emitMove.isRemovedOnCompletion = false
        emitter.add(emitMove, forKey: "emitterSweep")

        // 5. Launch ignition ring at hand & purple burst at end of sweep
        spawnHeroGroundShockwave(in: root, at: CGPoint(x: startX, y: groundY), accent: accent, span: max(180, pet.width * 1.15))

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + travelDur) { [weak self, weak emitter, weak root] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
            if let root = root {
                self.spawnHeroGroundShockwave(in: root, at: CGPoint(x: endX, y: groundY), accent: brightFuchsia, span: 260)
            }
        }
    }

    // MARK: - 12. Iori Yagami Oniyaki Rising Purple Flame Pillar (`iori_oniyaki`)

    private func playIoriOniyaki(in root: CALayer, duration: Double, accent: NSColor) {
        let pet = livePetLocalFrame
        let foot = CGPoint(x: pet.midX, y: max(activeVisibleLocal.minY + 10.0, pet.minY + pet.height * 0.08))
        let maxTopY = min(activeVisibleLocal.maxY - 24.0, foot.y + max(460.0, min(680.0, activeVisibleLocal.height * 0.62)))
        let pillarHeight = max(280.0, maxTopY - foot.y)

        let deepViolet = NSColor(calibratedRed: 0.43, green: 0.11, blue: 0.88, alpha: 1.0)
        let brightFuchsia = NSColor(calibratedRed: 0.86, green: 0.29, blue: 0.96, alpha: 1.0)
        let whiteCore = NSColor(calibratedRed: 0.98, green: 0.93, blue: 1.0, alpha: 1.0)

        let riseDur = min(0.55, max(0.32, duration * 0.28))
        let totalDur = max(1.4, duration)

        // 1. Base eruption ground shockwave
        spawnHeroGroundShockwave(in: root, at: foot, accent: accent, span: max(240, pet.width * 1.45))

        // 2. Central incandescent vertical violet flame column
        let columnRect = CGRect(x: foot.x - 42, y: foot.y, width: 84, height: pillarHeight)
        let columnGrad = CAGradientLayer()
        columnGrad.frame = columnRect
        columnGrad.colors = [
            whiteCore.withAlphaComponent(0.90).cgColor,
            brightFuchsia.withAlphaComponent(0.82).cgColor,
            deepViolet.withAlphaComponent(0.60).cgColor,
            NSColor.clear.cgColor
        ]
        columnGrad.locations = [0.0, 0.25, 0.72, 1.0]
        columnGrad.startPoint = CGPoint(x: 0.5, y: 0.0)
        columnGrad.endPoint = CGPoint(x: 0.5, y: 1.0)
        columnGrad.cornerRadius = 36
        columnGrad.anchorPoint = CGPoint(x: 0.5, y: 0.0)
        columnGrad.position = foot
        columnGrad.shadowColor = accent.cgColor
        columnGrad.shadowRadius = 26
        columnGrad.shadowOpacity = 1.0
        columnGrad.shadowOffset = .zero
        root.addSublayer(columnGrad)

        let colScaleY = CAKeyframeAnimation(keyPath: "transform.scale.y")
        colScaleY.values = [0.05, 1.08, 0.98, 1.04, 0.15]
        colScaleY.keyTimes = [0.0, NSNumber(value: riseDur / totalDur), 0.55, 0.75, 1.0]
        colScaleY.duration = totalDur
        colScaleY.fillMode = .forwards
        colScaleY.isRemovedOnCompletion = false
        columnGrad.add(colScaleY, forKey: "pillarScaleY")

        let colScaleX = CAKeyframeAnimation(keyPath: "transform.scale.x")
        colScaleX.values = [0.35, 1.15, 0.86, 1.02, 0.18]
        colScaleX.keyTimes = [0.0, 0.22, 0.50, 0.72, 1.0]
        colScaleX.duration = totalDur
        colScaleX.fillMode = .forwards
        colScaleX.isRemovedOnCompletion = false
        columnGrad.add(colScaleX, forKey: "pillarScaleX")
        addFadeEnvelope(to: columnGrad, duration: totalDur, fadeIn: 0.06, fadeOut: 0.42, peakOpacity: 0.88)

        // 3. Dual counter-rotating rising spiral flame ribbons wrapping the uppercut pillar
        let steps = 40
        for helixIdx in 0..<2 {
            let phaseOffset: CGFloat = helixIdx == 0 ? 0.0 : .pi
            var pts: [CGPoint] = []
            for i in 0...steps {
                let frac = CGFloat(i) / CGFloat(steps)
                let y = foot.y + pillarHeight * frac
                let radius = (58.0 + 26.0 * sin(frac * .pi)) * (1.0 - frac * 0.25)
                let angle = frac * .pi * 5.2 + phaseOffset
                let x = foot.x + sin(angle) * radius
                pts.append(CGPoint(x: x, y: y))
            }
            let spiralOuter = CAShapeLayer()
            spiralOuter.path = Self.makeSmoothPath(points: pts)
            spiralOuter.fillColor = NSColor.clear.cgColor
            spiralOuter.strokeColor = (helixIdx == 0 ? accent : brightFuchsia).withAlphaComponent(0.95).cgColor
            spiralOuter.lineWidth = helixIdx == 0 ? 15.0 : 11.0
            spiralOuter.lineCap = .round
            spiralOuter.shadowColor = deepViolet.cgColor
            spiralOuter.shadowRadius = 18
            spiralOuter.shadowOpacity = 1.0
            spiralOuter.shadowOffset = .zero
            spiralOuter.strokeEnd = 0
            root.addSublayer(spiralOuter)

            let spiralCore = CAShapeLayer()
            spiralCore.path = spiralOuter.path
            spiralCore.fillColor = NSColor.clear.cgColor
            spiralCore.strokeColor = whiteCore.withAlphaComponent(0.95).cgColor
            spiralCore.lineWidth = 4.0
            spiralCore.lineCap = .round
            spiralCore.strokeEnd = 0
            root.addSublayer(spiralCore)

            for layer in [spiralOuter, spiralCore] {
                let shoot = CABasicAnimation(keyPath: "strokeEnd")
                shoot.fromValue = 0.0
                shoot.toValue = 1.0
                shoot.duration = riseDur
                shoot.timingFunction = CAMediaTimingFunction(name: .easeOut)
                shoot.fillMode = .forwards
                shoot.isRemovedOnCompletion = false
                layer.add(shoot, forKey: "spiralRise")

                let evaporate = CABasicAnimation(keyPath: "strokeStart")
                evaporate.fromValue = 0.0
                evaporate.toValue = 1.0
                evaporate.beginTime = CACurrentMediaTime() + totalDur * 0.38
                evaporate.duration = totalDur * 0.58
                evaporate.timingFunction = CAMediaTimingFunction(name: .easeIn)
                evaporate.fillMode = .forwards
                evaporate.isRemovedOnCompletion = false
                layer.add(evaporate, forKey: "spiralEvap")

                addFadeEnvelope(to: layer, duration: totalDur, fadeIn: 0.05, fadeOut: 0.35, peakOpacity: 1.0)
            }
        }

        // 4. Live upward swirling flame-ember emitter tracking the rising pet
        let emitter = CAEmitterLayer()
        emitter.emitterPosition = CGPoint(x: pet.midX, y: pet.midY)
        emitter.emitterSize = CGSize(width: max(68, pet.width * 0.42), height: 24)
        emitter.emitterShape = .rectangle
        emitter.renderMode = .additive

        let plume = CAEmitterCell()
        plume.contents = getSoftOrbSprite()
        plume.birthRate = 110
        plume.lifetime = 0.65
        plume.lifetimeRange = 0.24
        plume.velocity = 175
        plume.velocityRange = 95
        plume.emissionLongitude = .pi * 0.5
        plume.emissionRange = .pi * 0.42
        plume.yAcceleration = 320
        plume.scale = 0.65
        plume.scaleRange = 0.30
        plume.scaleSpeed = -0.68
        plume.alphaSpeed = -1.55
        plume.color = accent.cgColor

        let spark = CAEmitterCell()
        spark.contents = getSharpSparkSprite()
        spark.birthRate = 135
        spark.lifetime = 0.78
        spark.lifetimeRange = 0.30
        spark.velocity = 270
        spark.velocityRange = 140
        spark.emissionLongitude = .pi * 0.5
        spark.emissionRange = .pi * 0.55
        spark.yAcceleration = 220
        spark.scale = 0.30
        spark.scaleRange = 0.16
        spark.alphaSpeed = -1.30
        spark.color = whiteCore.cgColor

        emitter.emitterCells = [plume, spark]
        root.addSublayer(emitter)
        oniyakiEmitter = emitter

        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.45, totalDur - 0.50)) { [weak self, weak emitter] in
            guard let self = self, self.sessionSeq == mySeq else { return }
            emitter?.birthRate = 0
        }
    }

    private func updateIoriOniyakiTrail() {
        guard let emitter = oniyakiEmitter else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emitter.emitterPosition = CGPoint(x: livePetLocalFrame.midX, y: livePetLocalFrame.minY + livePetLocalFrame.height * 0.36)
        CATransaction.commit()
    }

    // MARK: - 13. Iori Yagami Yaotome Full-Screen Slash & Purple Eruption (`iori_yaotome`)

    private func playIoriYaotome(in root: CALayer, duration: Double, accent: NSColor) {
        let pet = livePetLocalFrame
        let dir = openDirection(from: pet)
        let room = openHorizontalRoom(from: pet, dir: dir)
        let targetCenter = CGPoint(
            x: min(max(pet.midX + dir * min(290.0, max(160.0, room * 0.48)), activeVisibleLocal.minX + 160), activeVisibleLocal.maxX - 160),
            y: min(max(pet.midY + 26.0, activeVisibleLocal.minY + 150), activeVisibleLocal.maxY - 170)
        )

        let deepViolet = NSColor(calibratedRed: 0.38, green: 0.08, blue: 0.82, alpha: 1.0)
        let crimsonSlash = NSColor(calibratedRed: 0.94, green: 0.15, blue: 0.42, alpha: 1.0)
        let whiteCore = NSColor(calibratedRed: 0.99, green: 0.94, blue: 1.0, alpha: 1.0)
        let totalDur = max(1.9, duration)

        // 1. Classic KOF Super-Move brief dramatic dark-violet stage dim backdrop
        let dimBackdrop = CALayer()
        dimBackdrop.frame = CGRect(origin: .zero, size: activeScreenFrame.size)
        dimBackdrop.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.01, blue: 0.11, alpha: 0.42).cgColor
        dimBackdrop.opacity = 0
        root.addSublayer(dimBackdrop)
        addFadeEnvelope(to: dimBackdrop, duration: totalDur, fadeIn: 0.10, fadeOut: 0.45, peakOpacity: 1.0)

        // 2. Super-move activation starburst flash centered on Iori
        let superOrigin = CGPoint(x: pet.midX, y: pet.midY)
        let superGlow = makeRadialGlowLayer(
            center: superOrigin,
            radius: 170,
            innerColor: whiteCore.withAlphaComponent(0.95),
            midColor: accent.withAlphaComponent(0.65)
        )
        root.addSublayer(superGlow)
        addFadeEnvelope(to: superGlow, duration: 0.42, fadeIn: 0.04, fadeOut: 0.28, peakOpacity: 1.0)
        spawnSonicBoomRing(in: root, at: superOrigin, accent: accent, scaleMax: 3.4)

        // 3. Five-beat ferocious triple-claw slash barrage across the target zone
        struct SlashSpec {
            let delay: Double
            let angleDeg: CGFloat
            let length: CGFloat
            let offsetX: CGFloat
            let offsetY: CGFloat
            let color: NSColor
        }
        let slashes: [SlashSpec] = [
            SlashSpec(delay: 0.24, angleDeg: -34 * dir, length: 340, offsetX: -28, offsetY: 36, color: accent),
            SlashSpec(delay: 0.42, angleDeg: 38 * dir, length: 360, offsetX: 30, offsetY: -12, color: crimsonSlash),
            SlashSpec(delay: 0.60, angleDeg: -14 * dir, length: 400, offsetX: -12, offsetY: 16, color: accent),
            SlashSpec(delay: 0.78, angleDeg: 52 * dir, length: 380, offsetX: 18, offsetY: 22, color: crimsonSlash),
            SlashSpec(delay: 0.96, angleDeg: -56 * dir, length: 440, offsetX: 0, offsetY: -6, color: accent),
        ]

        for s in slashes {
            let rad = s.angleDeg * .pi / 180.0
            let dx = cos(rad) * (s.length * 0.5)
            let dy = sin(rad) * (s.length * 0.5)
            let nx = -sin(rad)
            let ny = cos(rad)
            let center = CGPoint(x: targetCenter.x + s.offsetX, y: targetCenter.y + s.offsetY)

            // 3 parallel curved razor claw marks per slash
            for clawIdx in -1...1 {
                let spacing = CGFloat(clawIdx) * 18.0
                let clawScale: CGFloat = clawIdx == 0 ? 1.0 : 0.84
                let p0 = CGPoint(x: center.x - dx * clawScale + nx * spacing, y: center.y - dy * clawScale + ny * spacing)
                let p1 = CGPoint(x: center.x + dx * clawScale + nx * spacing, y: center.y + dy * clawScale + ny * spacing)
                let ctrl = CGPoint(x: center.x + nx * (spacing + 26.0), y: center.y + ny * (spacing + 26.0))

                let clawPath = CGMutablePath()
                clawPath.move(to: p0)
                clawPath.addQuadCurve(to: p1, control: ctrl)

                let outerSlash = CAShapeLayer()
                outerSlash.path = clawPath
                outerSlash.fillColor = NSColor.clear.cgColor
                outerSlash.strokeColor = s.color.withAlphaComponent(0.95).cgColor
                outerSlash.lineWidth = clawIdx == 0 ? 11.0 : 7.5
                outerSlash.lineCap = .round
                outerSlash.shadowColor = s.color.cgColor
                outerSlash.shadowRadius = 16
                outerSlash.shadowOpacity = 1.0
                outerSlash.shadowOffset = .zero
                outerSlash.strokeEnd = 0
                outerSlash.opacity = 0
                root.addSublayer(outerSlash)

                let innerSlash = CAShapeLayer()
                innerSlash.path = clawPath
                innerSlash.fillColor = NSColor.clear.cgColor
                innerSlash.strokeColor = whiteCore.withAlphaComponent(0.98).cgColor
                innerSlash.lineWidth = clawIdx == 0 ? 3.8 : 2.4
                innerSlash.lineCap = .round
                innerSlash.strokeEnd = 0
                innerSlash.opacity = 0
                root.addSublayer(innerSlash)

                for layer in [outerSlash, innerSlash] {
                    let cut = CABasicAnimation(keyPath: "strokeEnd")
                    cut.fromValue = 0.0
                    cut.toValue = 1.0
                    cut.beginTime = CACurrentMediaTime() + s.delay
                    cut.duration = 0.11
                    cut.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    cut.fillMode = .forwards
                    cut.isRemovedOnCompletion = false
                    layer.add(cut, forKey: "clawCut")

                    addDelayedFadeEnvelope(to: layer, delay: s.delay, duration: 0.52, fadeIn: 0.03, fadeOut: 0.30, peakOpacity: 1.0)
                }
            }
        }

        // 4. Climactic Yaotome Purple Flame Detonation Pillar + Shock Rings
        let detonateDelay = min(1.16, totalDur * 0.56)
        let mySeq = sessionSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + detonateDelay) { [weak self, weak root] in
            guard let self = self, self.sessionSeq == mySeq, let root = root else { return }

            // Expanding multi-ring purple detonation shockwaves
            self.spawnSonicBoomRing(in: root, at: targetCenter, accent: accent, scaleMax: 4.5)
            self.spawnSonicBoomRing(in: root, at: targetCenter, accent: crimsonSlash, scaleMax: 3.1)

            // Blazing radial core flash
            let coreFlash = self.makeRadialGlowLayer(
                center: targetCenter,
                radius: 230,
                innerColor: whiteCore.withAlphaComponent(0.98),
                midColor: accent.withAlphaComponent(0.75)
            )
            root.addSublayer(coreFlash)
            self.addFadeEnvelope(to: coreFlash, duration: 0.72, fadeIn: 0.04, fadeOut: 0.52, peakOpacity: 1.0)

            // Vertical eruption flame blast at impact center
            let blastH = min(540.0, activeVisibleLocal.height * 0.58)
            let blastBase = CGPoint(x: targetCenter.x, y: max(activeVisibleLocal.minY + 12, targetCenter.y - 120))
            let blastCol = CAGradientLayer()
            blastCol.frame = CGRect(x: blastBase.x - 66, y: blastBase.y, width: 132, height: blastH)
            blastCol.colors = [
                whiteCore.withAlphaComponent(0.92).cgColor,
                accent.withAlphaComponent(0.86).cgColor,
                deepViolet.withAlphaComponent(0.55).cgColor,
                NSColor.clear.cgColor
            ]
            blastCol.locations = [0.0, 0.28, 0.72, 1.0]
            blastCol.cornerRadius = 56
            blastCol.anchorPoint = CGPoint(x: 0.5, y: 0.0)
            blastCol.position = blastBase
            blastCol.shadowColor = accent.cgColor
            blastCol.shadowRadius = 28
            blastCol.shadowOpacity = 1.0
            blastCol.shadowOffset = .zero
            root.addSublayer(blastCol)

            let bScale = CAKeyframeAnimation(keyPath: "transform.scale.y")
            bScale.values = [0.1, 1.15, 0.95, 0.2]
            bScale.keyTimes = [0.0, 0.20, 0.55, 1.0]
            bScale.duration = 0.76
            bScale.fillMode = .forwards
            bScale.isRemovedOnCompletion = false
            blastCol.add(bScale, forKey: "blastRise")
            self.addFadeEnvelope(to: blastCol, duration: 0.78, fadeIn: 0.04, fadeOut: 0.48, peakOpacity: 0.95)

            // Explosive scatter of purple & white-hot embers
            let burstEmitter = CAEmitterLayer()
            burstEmitter.emitterPosition = targetCenter
            burstEmitter.emitterSize = CGSize(width: 48, height: 48)
            burstEmitter.emitterShape = .circle
            burstEmitter.renderMode = .additive

            let purpleOrb = CAEmitterCell()
            purpleOrb.contents = self.getSoftOrbSprite()
            purpleOrb.birthRate = 180
            purpleOrb.lifetime = 0.85
            purpleOrb.lifetimeRange = 0.30
            purpleOrb.velocity = 320
            purpleOrb.velocityRange = 180
            purpleOrb.emissionRange = .pi * 2.0
            purpleOrb.yAcceleration = 90
            purpleOrb.scale = 0.60
            purpleOrb.scaleRange = 0.28
            purpleOrb.scaleSpeed = -0.60
            purpleOrb.alphaSpeed = -1.25
            purpleOrb.color = accent.cgColor

            let hotSpark = CAEmitterCell()
            hotSpark.contents = self.getSharpSparkSprite()
            hotSpark.birthRate = 220
            hotSpark.lifetime = 0.90
            hotSpark.lifetimeRange = 0.35
            hotSpark.velocity = 440
            hotSpark.velocityRange = 220
            hotSpark.emissionRange = .pi * 2.0
            hotSpark.yAcceleration = -120
            hotSpark.scale = 0.32
            hotSpark.scaleRange = 0.16
            hotSpark.alphaSpeed = -1.15
            hotSpark.color = whiteCore.cgColor

            burstEmitter.emitterCells = [purpleOrb, hotSpark]
            root.addSublayer(burstEmitter)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self, weak burstEmitter] in
                guard let self = self, self.sessionSeq == mySeq else { return }
                burstEmitter?.birthRate = 0
            }
        }
    }

    // MARK: - 14. Huawei HIMA 896-Line Pure 30° Forward Automotive Roof-LiDAR Cone (`hima_lidar_896`)

    private func currentHimaLidarOrigin() -> CGPoint {
        let pet = livePetLocalFrame
        // Measured directly on Metal-aligned upgraded `m9_lidar_896.mp4` (`clipAlign=[1.0283, 0.4971, 0.9414]`, `refFootY=0.935`):
        // Default car faces LEFT (`livePetFacing <= 0`) with glowing cyan roof watchtower LiDAR lens at (rx = 0.489, ry = 0.529).
        // If horizontally flipped right (`livePetFacing > 0`), mirror rx to (1.0 - 0.489 = 0.511).
        let rx: CGFloat = (livePetFacing > 0) ? (1.0 - 0.489) : 0.489
        return CGPoint(
            x: pet.minX + pet.width * rx,
            y: pet.minY + pet.height * 0.529
        )
    }

    private func playHimaLidar896(in root: CALayer, duration: Double, accent: NSColor) {
        let lidarOrigin = currentHimaLidarOrigin()
        let rayLen = max(livePetLocalFrame.width, livePetLocalFrame.height) * 2.5

        lidarOriginPoint = lidarOrigin
        lidarRayLen = rayLen
        lidarStartAt = CACurrentMediaTime()
        lidarDuration = max(2.0, duration)
        let totalDur = lidarDuration

        // Strictly FORWARD automotive LiDAR pitch sweep in front of the car's nose:
        // - Default (car faces LEFT, nose = π / 180°): sweeps smoothly between 166° (2.8972 rad) and 202° (3.5256 rad).
        // - Mirrored (car faces RIGHT, nose = 0°): exact horizontal mirror between -22° (-0.3840 rad) and +14° (+0.2443 rad).
        if livePetFacing > 0 {
            lidarSweepStartAngle = -22.0 * .pi / 180.0 // -0.3840 rad (-22°)
            lidarSweepEndAngle = 14.0 * .pi / 180.0    // +0.2443 rad (+14°)
        } else {
            lidarSweepStartAngle = 166.0 * .pi / 180.0 // 2.8972 rad (166°)
            lidarSweepEndAngle = 202.0 * .pi / 180.0   // 3.5256 rad (202°)
        }

        let electricCyan = accent
        let iceWhite = NSColor(calibratedRed: 0.90, green: 0.99, blue: 1.0, alpha: 1.0)

        // 1. Clean translucent electric-cyan 30° radial gradient wedge (GPU-masked, fades smoothly out to 2.5x pet length)
        let fanGrad = CAGradientLayer()
        fanGrad.type = .radial
        fanGrad.frame = CGRect(
            x: lidarOrigin.x - rayLen,
            y: lidarOrigin.y - rayLen,
            width: rayLen * 2.0,
            height: rayLen * 2.0
        )
        fanGrad.startPoint = CGPoint(x: 0.5, y: 0.5)
        fanGrad.endPoint = CGPoint(x: 1.0, y: 1.0)
        fanGrad.colors = [
            iceWhite.withAlphaComponent(0.36).cgColor,
            electricCyan.withAlphaComponent(0.24).cgColor,
            electricCyan.withAlphaComponent(0.09).cgColor,
            NSColor.clear.cgColor
        ]
        fanGrad.locations = [0.0, 0.24, 0.72, 1.0]

        let fanMask = CAShapeLayer()
        fanMask.fillColor = NSColor.white.cgColor
        fanMask.strokeColor = NSColor.clear.cgColor
        fanGrad.mask = fanMask
        root.addSublayer(fanGrad)
        lidarFanGradientLayer = fanGrad
        lidarFanMaskLayer = fanMask

        // 2. Two subtle sweeping concentric range arcs strictly clipped inside the 30° cone
        let rangeArcs = CAShapeLayer()
        rangeArcs.fillColor = NSColor.clear.cgColor
        rangeArcs.strokeColor = electricCyan.withAlphaComponent(0.52).cgColor
        rangeArcs.lineWidth = 1.4
        rangeArcs.lineDashPattern = [7, 6]
        rangeArcs.shadowColor = electricCyan.cgColor
        rangeArcs.shadowRadius = 6
        rangeArcs.shadowOpacity = 0.80
        rangeArcs.shadowOffset = .zero
        root.addSublayer(rangeArcs)
        lidarRangeArcsLayer = rangeArcs

        // 3. One subtle sweeping inner hairline beam strictly inside the 30° cone (zero starburst spokes)
        let innerHairline = CAShapeLayer()
        innerHairline.fillColor = NSColor.clear.cgColor
        innerHairline.strokeColor = electricCyan.withAlphaComponent(0.70).cgColor
        innerHairline.lineWidth = 1.25
        innerHairline.lineCap = .round
        innerHairline.shadowColor = electricCyan.cgColor
        innerHairline.shadowRadius = 6
        innerHairline.shadowOpacity = 0.85
        innerHairline.shadowOffset = .zero
        root.addSublayer(innerHairline)
        lidarInnerHairlineLayer = innerHairline

        // 4. Two crisp razor-sharp outer boundary laser beams framing exact -15° and +15° edges of the 30° cone
        let boundaryLayer = CAShapeLayer()
        boundaryLayer.fillColor = NSColor.clear.cgColor
        boundaryLayer.strokeColor = iceWhite.withAlphaComponent(0.94).cgColor
        boundaryLayer.lineWidth = 2.4
        boundaryLayer.lineCap = .round
        boundaryLayer.shadowColor = electricCyan.cgColor
        boundaryLayer.shadowRadius = 11
        boundaryLayer.shadowOpacity = 1.0
        boundaryLayer.shadowOffset = .zero
        root.addSublayer(boundaryLayer)
        lidarBoundaryLayer = boundaryLayer

        // 5. Tiny r=14 glowing cyan optical lens point right on the roof LiDAR turret
        let coreGlow = makeRadialGlowLayer(
            center: lidarOrigin,
            radius: 14,
            innerColor: iceWhite.withAlphaComponent(0.98),
            midColor: electricCyan.withAlphaComponent(0.75)
        )
        root.addSublayer(coreGlow)
        lidarEmitterCoreLayer = coreGlow
        addFadeEnvelope(to: coreGlow, duration: totalDur, fadeIn: 0.06, fadeOut: 0.26, peakOpacity: 1.0)
        addScalePulse(to: coreGlow, from: 0.82, to: 1.18, duration: 0.20, repeatCount: Float(totalDur / 0.20))

        // 6. Drive smooth 60fps forward pitch sweep (strictly bounded to `totalDur`, 0% idle CPU)
        updateHimaLidarFrame()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateHimaLidarFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
    }

    private func updateHimaLidarFrame() {
        let elapsed = CACurrentMediaTime() - lidarStartAt
        guard elapsed <= lidarDuration + 0.04 else {
            liveTimer?.invalidate()
            liveTimer = nil
            return
        }

        let t = max(0.0, min(1.0, elapsed / max(0.2, lidarDuration)))
        let fadeIn = min(1.0, elapsed / 0.08)
        let fadeOut = t > 0.85 ? max(0.0, 1.0 - (t - 0.85) / 0.15) : 1.0
        let alpha = Float(fadeIn * fadeOut)

        let origin = lidarOriginPoint
        let rayLen = lidarRayLen

        // Gentle smooth automotive forward pitch sweep (two full down-and-up road scan passes)
        let phase = CGFloat(t) * .pi * 2.5
        let sweepProgress = 0.5 - 0.5 * cos(phase)
        let centerAngle = lidarSweepStartAngle + (lidarSweepEndAngle - lidarSweepStartAngle) * sweepProgress

        // STRICT 30-degree forward cone (total = 30.0° = π/6, halfFan = 15.0° = π/12)
        let halfFan: CGFloat = CGFloat.pi / 12.0
        let leftEdgeAngle = centerAngle - halfFan
        let rightEdgeAngle = centerAngle + halfFan

        // 1. 30° pie-wedge mask in `lidarFanGradientLayer` local bounds (centered at `(rayLen, rayLen)`)
        let maskCenter = CGPoint(x: rayLen, y: rayLen)
        let maskPath = CGMutablePath()
        maskPath.move(to: maskCenter)
        maskPath.addArc(center: maskCenter, radius: rayLen, startAngle: leftEdgeAngle, endAngle: rightEdgeAngle, clockwise: false)
        maskPath.closeSubpath()

        // 2. Two subtle outward-gliding concentric range arcs strictly inside the 30° cone
        let arcsPath = CGMutablePath()
        let baseFrac = CGFloat((elapsed * 0.72).truncatingRemainder(dividingBy: 1.0))
        for k in 0..<2 {
            let f = (baseFrac + CGFloat(k) * 0.5).truncatingRemainder(dividingBy: 1.0)
            let r = rayLen * (0.18 + f * 0.74)
            arcsPath.move(to: CGPoint(x: origin.x + cos(leftEdgeAngle) * r, y: origin.y + sin(leftEdgeAngle) * r))
            arcsPath.addArc(center: origin, radius: r, startAngle: leftEdgeAngle, endAngle: rightEdgeAngle, clockwise: false)
        }

        // 3. Single subtle inner hairline scan ray sweeping smoothly inside [-11° .. +11°] of the 30° cone
        let innerOsc = sin(CGFloat(elapsed) * 7.5) * (halfFan * 0.74)
        let innerAngle = centerAngle + innerOsc
        let innerPath = CGMutablePath()
        innerPath.move(to: origin)
        innerPath.addLine(to: CGPoint(x: origin.x + cos(innerAngle) * (rayLen * 0.96), y: origin.y + sin(innerAngle) * (rayLen * 0.96)))

        // 4. Two razor-sharp outer boundary laser beams framing exact -15° and +15° edges
        let boundaryPath = CGMutablePath()
        boundaryPath.move(to: origin)
        boundaryPath.addLine(to: CGPoint(x: origin.x + cos(leftEdgeAngle) * rayLen, y: origin.y + sin(leftEdgeAngle) * rayLen))
        boundaryPath.move(to: origin)
        boundaryPath.addLine(to: CGPoint(x: origin.x + cos(rightEdgeAngle) * rayLen, y: origin.y + sin(rightEdgeAngle) * rayLen))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lidarFanMaskLayer?.path = maskPath
        lidarRangeArcsLayer?.path = arcsPath
        lidarInnerHairlineLayer?.path = innerPath
        lidarBoundaryLayer?.path = boundaryPath

        lidarFanGradientLayer?.opacity = alpha
        lidarRangeArcsLayer?.opacity = alpha * 0.85
        lidarInnerHairlineLayer?.opacity = alpha * 0.80
        lidarBoundaryLayer?.opacity = alpha
        CATransaction.commit()
    }

    // MARK: - CoreAnimation & Geometry Helpers

    private func makeRadialGlowLayer(center: CGPoint, radius: CGFloat, innerColor: NSColor, midColor: NSColor) -> CAGradientLayer {
        let g = CAGradientLayer()
        g.type = .radial
        g.frame = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1.0, y: 1.0)
        g.colors = [innerColor.cgColor, midColor.cgColor, NSColor.clear.cgColor]
        g.locations = [0.0, 0.42, 1.0]
        return g
    }

    private func addFadeEnvelope(to layer: CALayer, duration: Double, fadeIn: Double, fadeOut: Double, peakOpacity: Float) {
        let t1 = NSNumber(value: min(0.4, fadeIn / max(0.1, duration)))
        let t2 = NSNumber(value: max(0.5, 1.0 - fadeOut / max(0.1, duration)))
        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [0.0, peakOpacity, peakOpacity, 0.0]
        anim.keyTimes = [0.0, t1, t2, 1.0]
        anim.duration = duration
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        layer.add(anim, forKey: "fadeEnvelope")
    }

    private func addDelayedFadeEnvelope(to layer: CALayer, delay: Double, duration: Double, fadeIn: Double, fadeOut: Double, peakOpacity: Float) {
        let t1 = NSNumber(value: min(0.4, fadeIn / max(0.1, duration)))
        let t2 = NSNumber(value: max(0.5, 1.0 - fadeOut / max(0.1, duration)))
        let anim = CAKeyframeAnimation(keyPath: "opacity")
        anim.values = [0.0, peakOpacity, peakOpacity, 0.0]
        anim.keyTimes = [0.0, t1, t2, 1.0]
        anim.beginTime = CACurrentMediaTime() + delay
        anim.duration = duration
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        layer.add(anim, forKey: "delayedFadeEnvelope")
    }

    private func addScalePulse(to layer: CALayer, from: CGFloat, to: CGFloat, duration: Double, repeatCount: Float) {
        let pulse = CABasicAnimation(keyPath: "transform.scale")
        pulse.fromValue = from
        pulse.toValue = to
        pulse.duration = duration
        pulse.autoreverses = true
        pulse.repeatCount = max(1, repeatCount)
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(pulse, forKey: "scalePulse")
    }

    private func animateExpandingRing(_ layer: CAShapeLayer, fromScale: CGFloat, toScale: CGFloat, duration: Double) {
        let sc = CABasicAnimation(keyPath: "transform.scale")
        sc.fromValue = fromScale
        sc.toValue = toScale
        let op = CAKeyframeAnimation(keyPath: "opacity")
        op.values = [0.0, 0.95, 0.0]
        op.keyTimes = [0.0, 0.14, 1.0]
        let lw = CABasicAnimation(keyPath: "lineWidth")
        lw.fromValue = layer.lineWidth
        lw.toValue = 0.6

        let grp = CAAnimationGroup()
        grp.animations = [sc, op, lw]
        grp.duration = duration
        grp.timingFunction = CAMediaTimingFunction(name: .easeOut)
        grp.fillMode = .forwards
        grp.isRemovedOnCompletion = false
        layer.add(grp, forKey: "expandRing")
    }

    private static func makeSmoothPath(points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        guard points.count > 2 else { return path }
        for i in 1..<(points.count - 1) {
            let mid = CGPoint(
                x: (points[i].x + points[i + 1].x) * 0.5,
                y: (points[i].y + points[i + 1].y) * 0.5
            )
            path.addQuadCurve(to: mid, control: points[i])
        }
        if let last = points.last {
            path.addLine(to: last)
        }
        return path
    }

    private static func makeHexagonPath(radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for i in 0..<6 {
            let a = CGFloat(i) * (.pi / 3.0)
            let pt = CGPoint(x: cos(a) * radius, y: sin(a) * radius)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }

    private static func makeJaggedLightningPath(
        from start: CGPoint,
        to end: CGPoint,
        segments: Int,
        jitter: CGFloat,
        addBranch: Bool
    ) -> CGPath {
        let path = CGMutablePath()
        let dx = end.x - start.x
        let dy = end.y - start.y
        let len = max(1.0, hypot(dx, dy))
        let nx = -dy / len
        let ny = dx / len

        var pts: [CGPoint] = [start]
        for i in 1..<segments {
            let t = CGFloat(i) / CGFloat(segments)
            let offset = CGFloat.random(in: -jitter...jitter) * sin(t * .pi)
            pts.append(CGPoint(
                x: start.x + dx * t + nx * offset,
                y: start.y + dy * t + ny * offset
            ))
        }
        pts.append(end)

        path.move(to: pts[0])
        for p in pts.dropFirst() {
            path.addLine(to: p)
        }

        if addBranch && pts.count >= 4 {
            let branchRoot = pts[pts.count / 2]
            let branchAngle = atan2(dy, dx) + CGFloat.random(in: -0.9...0.9)
            let branchLen = len * CGFloat.random(in: 0.28...0.48)
            let mid = CGPoint(
                x: branchRoot.x + cos(branchAngle) * branchLen * 0.5 + CGFloat.random(in: -10...10),
                y: branchRoot.y + sin(branchAngle) * branchLen * 0.5 + CGFloat.random(in: -10...10)
            )
            let tip = CGPoint(
                x: branchRoot.x + cos(branchAngle) * branchLen,
                y: branchRoot.y + sin(branchAngle) * branchLen
            )
            path.move(to: branchRoot)
            path.addLine(to: mid)
            path.addLine(to: tip)
        }
        return path
    }

    private static func makeSpiderWebDecalPath(radius: CGFloat, spokes: Int, rings: Int) -> CGPath {
        let path = CGMutablePath()
        var angles: [CGFloat] = []
        let step = (2.0 * .pi) / CGFloat(spokes)
        for i in 0..<spokes {
            // Slight organic asymmetry per spoke
            let jitter = (i % 2 == 0 ? 0.06 : -0.05) * step
            angles.append(CGFloat(i) * step + jitter)
        }

        // Radial spokes extending slightly past outer ring
        for a in angles {
            let spokeLen = radius * (0.96 + 0.10 * abs(sin(a * 2.3)))
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: cos(a) * spokeLen, y: sin(a) * spokeLen))
        }

        // Concentric scalloped catenary silk rings
        for rIdx in 1...rings {
            let frac = CGFloat(rIdx) / CGFloat(rings)
            let r = radius * (0.18 + 0.78 * pow(frac, 1.05))
            for i in 0..<spokes {
                let a0 = angles[i]
                let a1 = angles[(i + 1) % spokes]
                let p0 = CGPoint(x: cos(a0) * r, y: sin(a0) * r)
                let p1 = CGPoint(x: cos(a1) * r, y: sin(a1) * r)
                // Inward scallop curve toward web center
                let midX = (p0.x + p1.x) * 0.5 * 0.86
                let midY = (p0.y + p1.y) * 0.5 * 0.86
                path.move(to: p0)
                path.addQuadCurve(to: p1, control: CGPoint(x: midX, y: midY))
            }
        }
        return path
    }

    private static func makeMiniWebDotPath(radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let lobes = 7
        for i in 0..<(lobes * 2) {
            let a = CGFloat(i) * (.pi / CGFloat(lobes))
            let r = (i % 2 == 0) ? radius : radius * 0.58
            let pt = CGPoint(x: cos(a) * r, y: sin(a) * r)
            if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
        }
        path.closeSubpath()
        return path
    }

    // MARK: - Procedural Luminous Particle Sprites (Cached)

    private func getSoftOrbSprite() -> CGImage? {
        if let cached = softOrbSprite { return cached }
        softOrbSprite = Self.renderRadialSprite(size: 32, innerAlpha: 1.0, midStop: 0.35, midAlpha: 0.55)
        return softOrbSprite
    }

    private func getSharpSparkSprite() -> CGImage? {
        if let cached = sharpSparkSprite { return cached }
        sharpSparkSprite = Self.renderRadialSprite(size: 24, innerAlpha: 1.0, midStop: 0.22, midAlpha: 0.72)
        return sharpSparkSprite
    }

    private func getMistPuffSprite() -> CGImage? {
        if let cached = mistPuffSprite { return cached }
        mistPuffSprite = Self.renderRadialSprite(size: 48, innerAlpha: 0.65, midStop: 0.48, midAlpha: 0.30)
        return mistPuffSprite
    }

    private static func renderRadialSprite(size: Int, innerAlpha: CGFloat, midStop: CGFloat, midAlpha: CGFloat) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        let colors: [CGColor] = [
            NSColor(calibratedWhite: 1.0, alpha: innerAlpha).cgColor,
            NSColor(calibratedWhite: 1.0, alpha: midAlpha).cgColor,
            NSColor(calibratedWhite: 1.0, alpha: 0.0).cgColor
        ]
        let locs: [CGFloat] = [0.0, midStop, 1.0]
        guard let grad = CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: locs) else { return nil }
        let center = CGPoint(x: CGFloat(size) * 0.5, y: CGFloat(size) * 0.5)
        ctx.drawRadialGradient(
            grad,
            startCenter: center,
            startRadius: 0,
            endCenter: center,
            endRadius: CGFloat(size) * 0.5,
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        return ctx.makeImage()
    }

    // MARK: - Color Parsing

    private static func defaultAccentColor(for effectKey: String) -> NSColor {
        switch effectKey {
        case "ironman_laser", "ironman_fly", "widow_shock":
            return NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0) // #38BDF8
        case "wanda_chaos_beam":
            return NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1.0) // #EF4444
        case "wanda_teleport":
            return NSColor(calibratedRed: 0.86, green: 0.15, blue: 0.15, alpha: 1.0) // #DC2626
        case "widow_grapple":
            return NSColor(calibratedRed: 0.38, green: 0.65, blue: 0.98, alpha: 1.0) // #60A5FA
        case "spider_swing", "spider_web_splat":
            return NSColor(calibratedRed: 0.97, green: 0.98, blue: 0.99, alpha: 1.0) // #F8FAFC
        case "groot_fireflies":
            return NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.14, alpha: 1.0) // #FBBF24
        case "hero_slam":
            return NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1.0) // #F59E0B
        case "iori_yami_barai", "iori_oniyaki", "iori_yaotome":
            return NSColor(calibratedRed: 0.66, green: 0.33, blue: 0.97, alpha: 1.0) // #A855F7
        case "hima_lidar_896":
            return NSColor(calibratedRed: 0.00, green: 0.90, blue: 1.00, alpha: 1.0) // #00E5FF
        default:
            return NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
        }
    }

    private static func parseHexColor(_ raw: String?) -> NSColor? {
        guard var hex = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !hex.isEmpty else { return nil }
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6 || hex.count == 8, let val = UInt64(hex, radix: 16) else { return nil }
        if hex.count == 6 {
            let r = CGFloat((val >> 16) & 0xFF) / 255.0
            let g = CGFloat((val >> 8) & 0xFF) / 255.0
            let b = CGFloat(val & 0xFF) / 255.0
            return NSColor(calibratedRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((val >> 24) & 0xFF) / 255.0
            let g = CGFloat((val >> 16) & 0xFF) / 255.0
            let b = CGFloat((val >> 8) & 0xFF) / 255.0
            let a = CGFloat(val & 0xFF) / 255.0
            return NSColor(calibratedRed: r, green: g, blue: b, alpha: a)
        }
    }
}
