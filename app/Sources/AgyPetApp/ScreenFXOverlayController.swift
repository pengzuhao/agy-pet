import Foundation
import AppKit
import QuartzCore

// MARK: - Click-Through Full-Screen Stage FX Panel

private final class StageFXPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false; backgroundColor = .clear; hasShadow = false
        isFloatingPanel = true; hidesOnDeactivate = false; becomesKeyOnlyIfNeeded = false
        level = .floating; collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isMovableByWindowBackground = false; ignoresMouseEvents = true; acceptsMouseMovedEvents = false
    }

    func applyAntiScreenshare(_ enabled: Bool) { sharingType = enabled ? .none : .readOnly }
}

private final class StageFXCanvasView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true; layer?.backgroundColor = NSColor.clear.cgColor; layer?.masksToBounds = true; layer?.drawsAsynchronously = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - ScreenFXOverlayController (Declarative Zero-Idle-Cost 60fps CoreAnimation Stage FX)

@MainActor
final class ScreenFXOverlayController {
    private let panel: StageFXPanel, canvasView: StageFXCanvasView
    private var antiScreenshareEnabled = false, isOverlayShown = false, sessionSeq: UInt64 = 0
    private var activeScreenFrame: NSRect = .zero, activeVisibleLocal: NSRect = .zero
    private var activeAccentColor = NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
    private var activeSession: StageFXSession?, delayWorkItem: DispatchWorkItem?, autoHideWorkItem: DispatchWorkItem?

    init() {
        self.panel = StageFXPanel()
        self.canvasView = StageFXCanvasView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        self.canvasView.autoresizingMask = [.width, .height]
        self.panel.contentView = self.canvasView
        self.panel.orderOut(nil)
    }

    // MARK: - Lifecycle & Anti-Screenshare

    func applyAntiScreenshare(_ enabled: Bool) { antiScreenshareEnabled = enabled; panel.applyAntiScreenshare(enabled) }
    func shutdown() { cancelAll(); panel.close() }

    func cancelAll() {
        sessionSeq &+= 1
        delayWorkItem?.cancel(); delayWorkItem = nil
        autoHideWorkItem?.cancel(); autoHideWorkItem = nil
        activeSession?.cancel(); activeSession = nil

        if let root = canvasView.layer {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            root.sublayers?.forEach { $0.removeAllAnimations(); $0.removeFromSuperlayer() }
            CATransaction.commit()
        }
        if isOverlayShown { isOverlayShown = false; panel.orderOut(nil) }
    }

    // MARK: - Public Trigger API

    func playEffect(_ config: NativeStageFXConfig, petFrame: NSRect, petWindowNumber: Int, screen: NSScreen, facing: Int = 1, anchorScreenPoint: NSPoint? = nil) {
        guard let spec = StageFXPresetRegistry.resolve(config: config) else { return }
        playEffect(spec, petFrame: petFrame, petWindowNumber: petWindowNumber, screen: screen, facing: facing, anchorScreenPoint: anchorScreenPoint)
    }

    func playEffect(_ spec: StageFXSpec, petFrame: NSRect, petWindowNumber: Int, screen: NSScreen, facing: Int = 1, anchorScreenPoint: NSPoint? = nil) {
        cancelAll()
        let mySeq = sessionSeq
        activeAccentColor = StageFXDrawKit.parseHex(spec.primaryColorHex) ?? NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1.0)
        updateScreenBounds(screen)

        let localPet = toLocalRect(petFrame)
        let clampedFacing = facing >= 0 ? 1 : -1

        let start: @MainActor () -> Void = { [weak self] in
            guard let self, self.sessionSeq == mySeq else { return }
            self.prepareOverlay(screen, petWindowNumber: petWindowNumber, orderBelowPet: spec.orderBelowPet)
            guard let root = self.canvasView.layer else { return }
            let ctx = StageFXRenderContext(
                root: root, screenSize: screen.frame.size, visibleLocal: self.activeVisibleLocal,
                petFrame: localPet, facing: clampedFacing, customAnchor: anchorScreenPoint.map { self.toLocalPoint($0) }
            )
            self.activeSession = StageFXPrimitiveEngine.render(spec: spec, in: ctx)
            self.scheduleAutoHide(after: spec.durationSec + 0.45, expectedSeq: mySeq)
        }

        if spec.delaySec > 0.01 {
            let work = DispatchWorkItem { [weak self] in Task { @MainActor [weak self] in guard let self, self.sessionSeq == mySeq else { return }; start() } }
            delayWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + spec.delaySec, execute: work)
        } else {
            start()
        }
    }

    func updateLivePetFrame(_ petFrame: NSRect, facing: Int) {
        guard isOverlayShown, let session = activeSession else { return }
        session.onUpdatePetFrame?(toLocalRect(petFrame), facing >= 0 ? 1 : -1)
    }

    func triggerSonicBoom(at petFrame: NSRect, colorHex: String? = nil) {
        guard isOverlayShown, let root = canvasView.layer else { return }
        let local = toLocalRect(petFrame)
        StageFXPrimitiveEngine.spawnPulseRing(in: root, at: CGPoint(x: local.midX, y: local.midY), primary: StageFXDrawKit.parseHex(colorHex) ?? activeAccentColor, scaleMax: 3.2)
    }

    func triggerTeleportBurst(at petFrame: NSRect, screen: NSScreen, petWindowNumber: Int, colorHex: String? = nil, isArrival: Bool) {
        let accent = StageFXDrawKit.parseHex(colorHex) ?? NSColor(calibratedRed: 0.86, green: 0.15, blue: 0.15, alpha: 1.0)
        ensureOverlayVisible(screen: screen, petWindowNumber: petWindowNumber)
        guard let root = canvasView.layer else { return }
        let local = toLocalRect(petFrame)
        let session = activeSession ?? { let s = StageFXSession(); activeSession = s; return s }()
        StageFXPrimitiveEngine.spawnVortexBurst(in: root, at: CGPoint(x: local.midX, y: local.midY), primary: accent, secondary: accent.blended(withFraction: 0.65, of: .white) ?? .white, radius: max(local.width, local.height) * 0.62, isArrival: isArrival, session: session)
        scheduleAutoHide(after: 1.05, expectedSeq: sessionSeq)
    }

    func triggerGroundImpact(at petFrame: NSRect, screen: NSScreen, petWindowNumber: Int, colorHex: String? = nil) {
        let accent = StageFXDrawKit.parseHex(colorHex) ?? NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1.0)
        ensureOverlayVisible(screen: screen, petWindowNumber: petWindowNumber)
        guard let root = canvasView.layer else { return }
        let local = toLocalRect(petFrame)
        let session = activeSession ?? { let s = StageFXSession(); activeSession = s; return s }()
        StageFXPrimitiveEngine.spawnGroundShockwave(in: root, at: CGPoint(x: local.midX, y: local.minY + local.height * 0.08), primary: accent, span: max(220, local.width * 1.4), session: session)
        scheduleAutoHide(after: 0.95, expectedSeq: sessionSeq)
    }

    func finishLiveTrailEmission() { activeSession?.finishEmission() }

    // MARK: - Window & Coordinate Helpers

    private func updateScreenBounds(_ screen: NSScreen) {
        activeScreenFrame = screen.frame
        activeVisibleLocal = CGRect(x: screen.visibleFrame.origin.x - screen.frame.origin.x, y: screen.visibleFrame.origin.y - screen.frame.origin.y, width: screen.visibleFrame.width, height: screen.visibleFrame.height)
    }

    private func ensureOverlayVisible(screen: NSScreen, petWindowNumber: Int) {
        guard !isOverlayShown else { return }
        updateScreenBounds(screen)
        prepareOverlay(screen, petWindowNumber: petWindowNumber, orderBelowPet: false)
    }

    private func prepareOverlay(_ screen: NSScreen, petWindowNumber: Int, orderBelowPet: Bool) {
        activeScreenFrame = screen.frame
        panel.applyAntiScreenshare(antiScreenshareEnabled)
        if panel.frame != screen.frame {
            panel.setFrame(screen.frame, display: false)
        }
        canvasView.frame = NSRect(origin: .zero, size: screen.frame.size)
        if let root = canvasView.layer { CATransaction.begin(); CATransaction.setDisableActions(true); root.frame = canvasView.bounds; CATransaction.commit() }
        if petWindowNumber > 0 { panel.order(orderBelowPet ? .below : .above, relativeTo: petWindowNumber) } else { panel.orderFrontRegardless() }
        isOverlayShown = true
    }

    private func scheduleAutoHide(after seconds: Double, expectedSeq: UInt64) {
        autoHideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { @MainActor [weak self] in guard let self, self.sessionSeq == expectedSeq else { return }; self.cancelAll() } }
        autoHideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.3, seconds), execute: work)
    }

    private func toLocalPoint(_ pt: NSPoint) -> CGPoint { CGPoint(x: pt.x - activeScreenFrame.origin.x, y: pt.y - activeScreenFrame.origin.y) }
    private func toLocalRect(_ r: NSRect) -> CGRect { CGRect(x: r.origin.x - activeScreenFrame.origin.x, y: r.origin.y - activeScreenFrame.origin.y, width: r.width, height: r.height) }
}
