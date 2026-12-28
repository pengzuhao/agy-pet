import Foundation
import AppKit
import AVFoundation
import Metal
import MetalKit
import CoreVideo
import QuartzCore

// MARK: - Pack Video Manifest (Parsed directly from packs/<id>/pack.json)

struct NativeMotionCatalogItem: Decodable {
    let id: String
    let name: String?
}

struct NativeClipAlignConfig: Decodable {
    let refFootY: Double?
    let targetH: Double?
    let clips: [String: [Double]]?
}

struct NativeStageFXConfig: Decodable, Sendable, Equatable {
    let effect: String?
    let move: String?
    let delayMs: Int?
    let durationMs: Int?
    let color: String?
}

struct NativePackManifest: Decodable {
    let id: String?
    let name: String?
    let selfName: String?
    let engine: String?
    let archetype: String?
    let videos: [String: String]?
    let animations: [String: [String]]?
    let dailyIdlePool: [String]?
    let motionCatalog: [NativeMotionCatalogItem]?
    let idleThoughts: [PackIdleThought]?
    let anchor: PackAnchor?
    let clipAlign: NativeClipAlignConfig?
    let clipSpeeds: [String: Double]?
    let stageFx: [String: StageFXSpec]?
}

// MARK: - Metal Uniforms (64 bytes, 16-byte aligned)

private struct MetalVideoUniforms {
    var alignA: SIMD4<Float>    // (scale, cx, footY, hasA)
    var alignB: SIMD4<Float>    // (scale, cx, footY, hasB)
    var params: SIMD4<Float>    // (mixVal, flipX, refFootY, 0)
    var colorMeta: SIMD4<Float> // (fullRangeA, bt709A, fullRangeB, bt709B)
}

private let kStackedAlphaMetalShader = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct Uniforms {
    float4 alignA;
    float4 alignB;
    float4 params;
    float4 colorMeta;
};

vertex VertexOut stackedVideoVertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    float2 p = positions[vid];
    VertexOut out;
    out.position = float4(p, 0.0, 1.0);
    out.uv = float2(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5);
    return out;
}

static inline float3 ycbcrToRGB(float ySample, float2 cbcrSample, bool isFullRange, bool isBT709) {
    float y;
    float2 cbcr;
    if (isFullRange) {
        y = ySample;
        cbcr = cbcrSample - float2(128.0 / 255.0);
    } else {
        y = (ySample - (16.0 / 255.0)) * (255.0 / 219.0);
        cbcr = (cbcrSample - float2(128.0 / 255.0)) * (255.0 / 224.0);
    }
    float cb = cbcr.x;
    float cr = cbcr.y;
    float3 rgb;
    if (isBT709) {
        rgb = float3(
            y + 1.574800 * cr,
            y - 0.187324 * cb - 0.468124 * cr,
            y + 1.855600 * cb
        );
    } else {
        rgb = float3(
            y + 1.402000 * cr,
            y - 0.344136 * cb - 0.714136 * cr,
            y + 1.772000 * cb
        );
    }
    return clamp(rgb, 0.0, 1.0);
}

static inline float4 sampleStackedAligned(
    texture2d<float> texY,
    texture2d<float> texCbCr,
    sampler s,
    float2 uv,
    float4 al,
    float refFootY,
    bool isFullRange,
    bool isBT709
) {
    float sc = max(0.25, al.x);
    float2 suv = float2((uv.x - 0.5) / sc + al.y, (uv.y - refFootY) / sc + al.z);
    if (suv.x < 0.002 || suv.x > 0.998 || suv.y < 0.002 || suv.y > 0.998) {
        return float4(0.0);
    }
    float2 rgbUV = float2(suv.x, suv.y * 0.5);
    float ySample = texY.sample(s, rgbUV).r;
    float2 cbcrSample = texCbCr.sample(s, rgbUV).rg;
    float3 rgb = ycbcrToRGB(ySample, cbcrSample, isFullRange, isBT709);

    float aY = texY.sample(s, float2(suv.x, 0.5 + suv.y * 0.5)).r;
    float a = isFullRange ? aY : ((aY - (16.0 / 255.0)) * (255.0 / 219.0));
    a = smoothstep(0.02, 0.98, clamp(a, 0.0, 1.0));
    return float4(rgb * a, a);
}

fragment float4 stackedVideoFragment(
    VertexOut in [[stage_in]],
    constant Uniforms &u [[buffer(0)]],
    texture2d<float> texYA [[texture(0)]],
    texture2d<float> texCbCrA [[texture(1)]],
    texture2d<float> texYB [[texture(2)]],
    texture2d<float> texCbCrB [[texture(3)]]
) {
    constexpr sampler s(address::clamp_to_edge, filter::linear);
    float2 uv = float2(u.params.y > 0.5 ? (1.0 - in.uv.x) : in.uv.x, in.uv.y);
    float refFootY = u.params.z;
    float4 ca = (u.alignA.w > 0.5)
        ? sampleStackedAligned(texYA, texCbCrA, s, uv, u.alignA, refFootY, u.colorMeta.x > 0.5, u.colorMeta.y > 0.5)
        : float4(0.0);
    float4 cb = (u.alignB.w > 0.5)
        ? sampleStackedAligned(texYB, texCbCrB, s, uv, u.alignB, refFootY, u.colorMeta.z > 0.5, u.colorMeta.w > 0.5)
        : float4(0.0);
    return mix(ca, cb, clamp(u.params.x, 0.0, 1.0));
}
"""

// MARK: - Dual Hardware Video Slot

@MainActor
private final class MetalVideoSlot {
    let player: AVPlayer
    var item: AVPlayerItem?
    var videoOutput: AVPlayerItemVideoOutput?
    var statusObs: NSKeyValueObservation?
    var endObserver: NSObjectProtocol?
    var clipName: String = ""
    var duration: Double = 4.83
    var loop: Bool = true
    var playbackRate: Float = 1.0
    var token: Int = 0
    var endFired: Bool = false
    var onCycleFinished: (@MainActor @Sendable () -> Void)? = nil
    var hasFrame: Bool = false
    var lastItemTime: Double = -1
    var cvTexY: CVMetalTexture?
    var mtlTexY: MTLTexture?
    var cvTexCbCr: CVMetalTexture?
    var mtlTexCbCr: MTLTexture?
    var isFullRange: Bool = false
    var isBT709: Bool = false

    init() {
        let p = AVPlayer()
        p.isMuted = true
        p.automaticallyWaitsToMinimizeStalling = false
        p.actionAtItemEnd = .none
        self.player = p
    }

    func releaseMedia() {
        statusObs?.invalidate()
        statusObs = nil
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
        player.pause()
        if let it = item, let out = videoOutput {
            it.remove(out)
        }
        player.replaceCurrentItem(with: nil)
        item = nil
        videoOutput = nil
        clipName = ""
        endFired = false
        onCycleFinished = nil
        hasFrame = false
        lastItemTime = -1
        cvTexY = nil
        mtlTexY = nil
        cvTexCbCr = nil
        mtlTexCbCr = nil
        isFullRange = false
        isBT709 = false
    }
}

// MARK: - Pass-Through MTKView (Never Swallows Mouse/Drag/Click Events)

private final class PassThroughMTKView: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Hold-to-Talk & Hover-Aware Native Pill Buttons

private final class HoldMicButton: NSButton {
    var onPress: ((VoiceHotkeyMode) -> Void)?
    var onRelease: ((VoiceHotkeyMode) -> Void)?
    private var activeMode: VoiceHotkeyMode?
    nonisolated(unsafe) private var resignObservers: [NSObjectProtocol] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installResignObservers()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installResignObservers()
    }

    deinit {
        for obs in resignObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    private func installResignObservers() {
        let center = NotificationCenter.default
        let winObs = center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            let resignedObjID = (note.object as AnyObject?).map(ObjectIdentifier.init)
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let rid = resignedObjID, let myWin = self.window, ObjectIdentifier(myWin) != rid { return }
                self.finishPressIfNeeded()
            }
        }
        let appObs = center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishPressIfNeeded()
            }
        }
        resignObservers = [winObs, appObs]
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            finishPressIfNeeded()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func finishPressIfNeeded() {
        guard let mode = activeMode else { return }
        activeMode = nil
        layer?.backgroundColor = NSColor.clear.cgColor
        onRelease?(mode)
    }

    override func mouseDown(with event: NSEvent) {
        finishPressIfNeeded()
        let mode: VoiceHotkeyMode = event.modifierFlags.contains(.shift) ? .dispatch : .auto
        activeMode = mode
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.25, blue: 0.37, alpha: 0.85).cgColor
        onPress?(mode)
    }

    override func mouseUp(with event: NSEvent) {
        finishPressIfNeeded()
    }
}

private final class HoverAwareButton: NSButton {
    var onHoverChanged: ((Bool) -> Void)?
    private var area: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let a = area { removeTrackingArea(a) }
        let a = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(a)
        area = a
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

// MARK: - NativeMetalPetView (0-WebKit Hardware AVPlayer + Metal Renderer)

@MainActor
final class NativeMetalPetView: NSView, MTKViewDelegate {
    // Public Callbacks (1:1 parity with PetInteractiveWebView + pet.html JS bridge)
    var onDragBegan: (() -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    var onCommandScrollZoom: ((CGFloat) -> Void)?
    var onHoverChanged: ((Bool) -> Void)?
    var onContextMenuRequested: ((NSEvent) -> NSMenu?)?

    var onInteract: ((String, Int) -> Void)?
    var onVoicePress: ((VoiceHotkeyMode) -> Void)?
    var onVoiceRelease: ((VoiceHotkeyMode) -> Void)?
    var onToggleChatModeRequested: (() -> Void)?
    var onQuickQuotaRequested: (() -> Void)?
    var onQuotaHoverChanged: ((Bool) -> Void)?
    var onOpenSettingsRequested: (() -> Void)?
    var onStopSpeechRequested: (() -> Void)?
    var onSystemMonitorRequested: (() -> Void)?
    var onOpenMoreMenuRequested: (() -> Void)?
    var onAckTasksRequested: (() -> Void)?
    var onAutonomousThought: ((_ icon: String, _ text: String, _ durationMs: Int) -> Void)?
    var onPackLoaded: ((_ packId: String, _ engine: String, _ archetype: String, _ bubbleOffsetY: CGFloat) -> Void)?
    var onRequiresWebFallback: ((_ packId: String, _ baseURL: String) -> Void)?
    var onPackTransitionEvent: ((_ phase: String, _ packId: String, _ switchId: String) -> Void)?
    var onStageFXTriggered: ((_ clipName: String, _ spec: StageFXSpec) -> Void)?

    // Metal Rendering Core
    private var metalDevice: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private var dummyTexY: MTLTexture?
    private var dummyTexCbCr: MTLTexture?
    private let mtkView: PassThroughMTKView
    private var isRenderPausedByVisibility: Bool = false

    private let slotA = MetalVideoSlot()
    private let slotB = MetalVideoSlot()
    private var activeSlot: Int = 0
    private var fading: Bool = false
    private var fadeT: Float = 0
    private let fadeDuration: Float = 0.30
    private var currentFadeDuration: Float = 0.30
    private var fadeWaitingForFrame: Bool = false
    private var pendingTargetSlot: Int = -1
    private var fadeWaitElapsed: Double = 0
    private var lastDrawTime: CFTimeInterval = CACurrentMediaTime()
    private var lastDrawnMix: Float = -1
    private var lastDrawnFlip: Bool?
    private var isSleepThrottled: Bool = false
    private var isInsideDraw: Bool = false
    private var framesSinceTextureCacheFlush: Int = 0
    private var isVoiceChatAvailable: Bool = true
    private var isQuotaButtonHighlighted: Bool = false
    private var sleepTargetClip: String = ""
    private var fxActiveUntil: CFTimeInterval = 0

    // Pack & Playback State
    private var packId: String = "dafeiyu"
    private var daemonBaseURL: String = "http://127.0.0.1:17388"
    private var localRepoRoot: URL?
    private var manifest: NativePackManifest?
    private var videosMap: [String: String] = [:]
    private var assetCache: [URL: AVURLAsset] = [:]
    private var clipAlignMap: [String: [Double]] = [:]
    private var clipSpeedsMap: [String: Double] = [:]
    private var stageFxMap: [String: StageFXSpec] = [:]
    private var clipSpeedOverridesPackId: String = ""
    private var clipSpeedOverridesMap: [String: Double] = [:]
    private var signatureClipsPackId: String = ""
    private var signatureClipsOverride: [String]? = nil
    private var refFootY: Float = 0.935

    private var currentClip: String = ""
    private var currentState: PetState = .idle
    private var currentBehavior: ShimejiBehavior = .none
    private var flipX: Bool = false
    private var stageFlipXOverride: Bool? = nil
    private var stageAirborneOverride: Bool = false
    private var isDragging: Bool = false
    private var isHovering: Bool = false
    private var isShowcase: Bool = false
    private var isSwitchingPack: Bool = false
    private var edgeDocked: Bool = false
    private var dockedEdgeSide: DockedEdge = .none
    private var edgePeekingHidden: Bool = false
    private var edgeDwellSide: DockedEdge = .none
    private var edgeDwellProgress: CGFloat = 0
    private var edgeDwellClipInset: CGFloat = 0
    private var edgeRailSide: DockedEdge = .none
    private var edgeRailPullProgress: CGFloat = 0
    private var edgeRailShowPeelHint: Bool = false
    private var speechActive: Bool = false
    private var chatModePhase: ChatModePhase = .off
    private var sceneBackgroundEnabled: Bool = false
    private var autonomousLifeEnabled: Bool = true
    private var chatterLevel: String = "normal"
    private var fxLevel: String = "minimal"
    private var motionSpeedPreset: String = "lively"

    // System Mood & Task Badge State
    private var systemMonitorEnabled: Bool = true
    private var topPillMode: String = "abnormal"
    private var manualMood: String = ""
    private var systemMetrics: SystemMetrics = .initial
    private var activeTasks: [ActiveSessionInfo] = []
    private var pendingApprovalCount: Int = 0
    private var completedTasks: [CompletedTaskInfo] = []
    private var tasksHydrated: Bool = false
    private var seenCompletedIds: Set<String> = []
    private var packIdleThoughts: [PackIdleThought] = []

    // Idle/Work/Busy Motion, Shuffle-Bag & Work Phase Director
    private var idleMotionPackId: String = ""
    private var idleMotionConfig: PackIdleMotionConfig = .default
    private var workMotionsPackId: String = ""
    private var workMotionsOverride: [String]? = nil
    private var busyMotionsPackId: String = ""
    private var busyMotionsOverride: [String]? = nil
    private var motionPolicyPackId: String = ""
    private var motionPolicy: PackMotionPolicy = .default
    private var phaseSeqCursors: [String: Int] = [:]
    private struct ShuffleBagState {
        var sig: String
        var queue: [String]
        var lastPlayed: String
    }
    private var shuffleBags: [String: ShuffleBagState] = [:]
    private var workPhase: String = ""
    private var workPhaseIdx: Int = 0
    private var taskEventActive: Bool = false
    private var pendingStateTransition: Bool = false
    private var pendingTaskEvent: String? = nil
    private var taskEventCycleIdx: [String: Int] = [:]
    private var pendingToken: Int = 0
    private var loadSeq: Int = 0
    private var switchSeq: Int = 0

    private struct EarlyEndHook {
        let token: Int
        let slot: Int
        let leadSec: Double
        var fired: Bool
        let callback: () -> Void
    }
    private var activeEarlyEnd: EarlyEndHook?
    private var carouselTimer: Timer?
    private var workRetryTimer: Timer?
    private var oneShotFallbackTimer: Timer?
    private var previewActive: Bool = false
    private var manualPreviewLocked: Bool = false
    private var manualPreviewPaused: Bool = false
    private var manualPreviewClip: String = ""
    private var autonomousThoughtTimer: Timer?
    private var lastThoughtText: String = ""
    private var flashHideTimer: Timer?
    private var ambientFxTimer: Timer?

    // Mouse / Drag / Click Tracking
    private var trackingArea: NSTrackingArea?
    private var hoverStayTimer: Timer?
    private var hoverExitTimer: Timer?
    private var hoverAnimSeq: UInt64 = 0
    private var mouseDownScreenPoint: NSPoint = .zero
    private var windowOriginAtMouseDown: NSPoint = .zero
    private var didMoveBeyondDragThreshold: Bool = false
    private var ignoreDragUntilMouseUp: Bool = false
    private var singleClickTimer: Timer?
    private var lastMouseDownAt: TimeInterval = 0

    // Native AppKit / CALayer Micro-UI Overlays
    private let fxHostLayer = CALayer()
    private let softGlowLayer = CAGradientLayer()
    private let shadowLayer = CAShapeLayer()
    private let chatHaloLayer = CAShapeLayer()
    private let edgeGuideTrackLayer = CALayer()
    private let edgeGuideFillLayer = CAGradientLayer()

    private let moodPillBtn = NSButton()
    private let taskBadgeBtn = NSButton()
    private let flashChipLabel = NSTextField(labelWithString: "")
    private let dwellChipLabel = NSTextField(labelWithString: "")
    private let hoverDock = NSView()
    private let dockChatBtn = NSButton()
    private let dockMicBtn = HoldMicButton()
    private let dockStopBtn = NSButton()
    private let dockQuotaBtn = HoverAwareButton()
    private let dockSettingsBtn = NSButton()
    private let dockMoreBtn = NSButton()

    private static let moodCatalog: [String: (label: String, bg: NSColor, border: NSColor)] = [
        "coding":     ("💻 写代码中",   NSColor(calibratedRed: 0.04, green: 0.35, blue: 0.28, alpha: 0.84), NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.55)),
        "focus":      ("🔥 深度心流",   NSColor(calibratedRed: 0.04, green: 0.35, blue: 0.28, alpha: 0.84), NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.55)),
        "debug":      ("🐛 Debug 救火", NSColor(calibratedRed: 0.58, green: 0.20, blue: 0.09, alpha: 0.86), NSColor(calibratedRed: 0.98, green: 0.57, blue: 0.24, alpha: 0.62)),
        "ai_sprint":  ("⚡ AI 狂飙中",  NSColor(calibratedRed: 0.04, green: 0.35, blue: 0.28, alpha: 0.84), NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.55)),
        "dnd":        ("🤫 开会勿扰",   NSColor(calibratedRed: 0.20, green: 0.18, blue: 0.50, alpha: 0.86), NSColor(calibratedRed: 0.50, green: 0.55, blue: 0.97, alpha: 0.58)),
        "meeting":    ("🤫 开会静音中", NSColor(calibratedRed: 0.20, green: 0.18, blue: 0.50, alpha: 0.86), NSColor(calibratedRed: 0.50, green: 0.55, blue: 0.97, alpha: 0.58)),
        "eating":     ("🍚 干饭时间",   NSColor(calibratedRed: 0.14, green: 0.11, blue: 0.26, alpha: 0.84), NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.44)),
        "coffee":     ("☕ 咖啡续命",   NSColor(calibratedRed: 0.14, green: 0.11, blue: 0.26, alpha: 0.84), NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.44)),
        "music":      ("🎧 听歌放松",   NSColor(calibratedRed: 0.14, green: 0.11, blue: 0.26, alpha: 0.84), NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.44)),
        "boba":       ("🧋 奶茶续命",   NSColor(calibratedRed: 0.14, green: 0.11, blue: 0.26, alpha: 0.84), NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.44)),
        "late_night": ("🌙 深夜修仙",   NSColor(calibratedRed: 0.20, green: 0.18, blue: 0.50, alpha: 0.86), NSColor(calibratedRed: 0.50, green: 0.55, blue: 0.97, alpha: 0.58)),
        "happy":      ("✨ 心情超好",   NSColor(calibratedRed: 0.36, green: 0.11, blue: 0.30, alpha: 0.84), NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 0.52)),
        "need_pet":   ("🥺 求摸摸头",   NSColor(calibratedRed: 0.36, green: 0.11, blue: 0.30, alpha: 0.84), NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 0.52)),
        "busy_grump": ("💢 勿cue",     NSColor(calibratedRed: 0.58, green: 0.20, blue: 0.09, alpha: 0.86), NSColor(calibratedRed: 0.98, green: 0.57, blue: 0.24, alpha: 0.62)),
        "sleepy":     ("💤 犯困充电",   NSColor(calibratedRed: 0.14, green: 0.11, blue: 0.26, alpha: 0.84), NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.44))
    ]

    override init(frame frameRect: NSRect) {
        let dev = MTLCreateSystemDefaultDevice()
        self.metalDevice = dev
        self.mtkView = PassThroughMTKView(frame: NSRect(origin: .zero, size: frameRect.size), device: dev)
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        localRepoRoot = Self.detectLocalRepoRoot()
        setupMetal()
        setupLayersAndOverlays()
        scheduleAutonomousThought(isInitial: true)
        syncAmbientFxTimer()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        MainActor.assumeIsolated {
            shutdown()
        }
    }

    func shutdown() {
        mtkView.isPaused = true
        mtkView.delegate = nil
        clearTimers()
        autonomousThoughtTimer?.invalidate()
        autonomousThoughtTimer = nil
        ambientFxTimer?.invalidate()
        ambientFxTimer = nil
        flashHideTimer?.invalidate()
        flashHideTimer = nil
        singleClickTimer?.invalidate()
        singleClickTimer = nil
        hoverStayTimer?.invalidate()
        hoverStayTimer = nil
        hoverExitTimer?.invalidate()
        hoverExitTimer = nil
        slotA.releaseMedia()
        slotB.releaseMedia()
        assetCache.removeAll()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        textureCache = nil
    }

    func setRenderPaused(_ paused: Bool) {
        guard isRenderPausedByVisibility != paused else { return }
        isRenderPausedByVisibility = paused
        if paused {
            isSleepThrottled = false
            mtkView.isPaused = true
            slotA.player.pause()
            slotB.player.pause()
            clearTimers()
            autonomousThoughtTimer?.invalidate()
            autonomousThoughtTimer = nil
            ambientFxTimer?.invalidate()
            ambientFxTimer = nil
            flashHideTimer?.invalidate()
            flashHideTimer = nil
            singleClickTimer?.invalidate()
            singleClickTimer = nil
            hoverStayTimer?.invalidate()
            hoverStayTimer = nil
            hoverExitTimer?.invalidate()
            hoverExitTimer = nil
            previewActive = false
            pendingStateTransition = false
            if fading || fadeWaitingForFrame {
                let targetIdx = (fadeWaitingForFrame && (pendingTargetSlot == 0 || pendingTargetSlot == 1))
                    ? pendingTargetSlot
                    : (1 - activeSlot)
                let targetSlot = (targetIdx == 0) ? slotA : slotB
                let curSlot = (activeSlot == 0) ? slotA : slotB
                if fading && fadeT >= 0.5 && targetSlot.hasFrame && targetIdx != activeSlot {
                    activeSlot = targetIdx
                    curSlot.releaseMedia()
                } else if targetIdx != activeSlot {
                    targetSlot.releaseMedia()
                }
                fading = false
                fadeT = 0
                fadeWaitingForFrame = false
                pendingTargetSlot = -1
                fadeWaitElapsed = 0
            }
            if let cache = textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
        } else {
            isSleepThrottled = false
            mtkView.preferredFramesPerSecond = preferredFPSForCurrentState()
            mtkView.isPaused = false
            lastDrawnMix = -1
            let active = (activeSlot == 0) ? slotA : slotB
            if active.item != nil && !active.endFired {
                active.player.rate = active.playbackRate
            }
            if autonomousLifeEnabled {
                scheduleAutonomousThought(isInitial: false)
            }
            syncAmbientFxTimer()
            updateChatHalo()
            if manifest != nil && !isSwitchingPack && !isShowcase {
                taskEventActive = false
                previewActive = false
                pendingStateTransition = false
                resumeCurrentState(immediate: active.item == nil)
            }
            syncSleepEnergyThrottle()
        }
    }

    var hasActiveChatHaloAnimation: Bool {
        chatHaloLayer.animation(forKey: "breath") != nil && chatHaloLayer.opacity > 0
    }

    func refreshChatHaloIfNeeded() {
        guard !isRenderPausedByVisibility else { return }
        if fxLevel == "off" || chatModePhase == .off {
            if chatHaloLayer.opacity != 0 || chatHaloLayer.animation(forKey: "breath") != nil {
                updateChatHalo()
            }
            return
        }
        updateChatHalo()
    }

    // MARK: - Sleeping Energy Throttling (2fps MTKView + Zero Hardware Decode)

    private var isFXActive: Bool {
        CACurrentMediaTime() < fxActiveUntil
    }

    private var shouldThrottleForSleep: Bool {
        guard !isRenderPausedByVisibility else { return false }
        guard currentState == .sleeping else { return false }
        guard !fading && !fadeWaitingForFrame else { return false }
        guard !isDragging && !isHovering && !isShowcase && !isSwitchingPack else { return false }
        guard !speechActive && !previewActive && !taskEventActive && !pendingStateTransition else { return false }
        guard chatModePhase == .off && currentBehavior == .none && !edgeDocked else { return false }
        guard !isFXActive else { return false }
        let active = (activeSlot == 0) ? slotA : slotB
        guard active.item != nil, active.hasFrame, active.mtlTexY != nil, active.mtlTexCbCr != nil else {
            return false
        }
        if !sleepTargetClip.isEmpty && active.clipName != sleepTargetClip {
            return false
        }
        return true
    }

    private func preferredFPSForCurrentState() -> Int {
        if isSleepThrottled {
            return 1
        }
        if fading || fadeWaitingForFrame {
            return 24
        }
        let curSlot = (activeSlot == 0) ? slotA : slotB
        if curSlot.clipName == "idle" || curSlot.clipName == "sleeping" {
            return 12
        }
        let isCalmDailyIdle = (currentState == .idle)
            && !speechActive
            && !previewActive
            && !taskEventActive
            && !isShowcase
            && chatModePhase == .off
            && currentBehavior == .none
            && defaultDailyPool().contains(curSlot.clipName)
        if isCalmDailyIdle {
            return 18
        }
        return 24
    }

    private func engageSleepThrottle() {
        guard !isSleepThrottled, shouldThrottleForSleep else { return }
        isSleepThrottled = true
        slotA.player.pause()
        slotB.player.pause()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
            framesSinceTextureCacheFlush = 0
        }
        mtkView.isPaused = true
        if !isInsideDraw {
            mtkView.draw()
        }
    }

    private func wakeFromSleepThrottle(resumeActivePlayback: Bool = true) {
        guard isSleepThrottled else { return }
        isSleepThrottled = false
        mtkView.preferredFramesPerSecond = preferredFPSForCurrentState()
        if !isRenderPausedByVisibility {
            mtkView.isPaused = false
            if resumeActivePlayback {
                let active = (activeSlot == 0) ? slotA : slotB
                if active.item != nil && !active.endFired {
                    active.player.playImmediately(atRate: active.playbackRate)
                }
            }
        }
    }

    private func syncSleepEnergyThrottle() {
        if isRenderPausedByVisibility {
            isSleepThrottled = false
            return
        }
        if shouldThrottleForSleep {
            if lastDrawnMix >= 0 {
                engageSleepThrottle()
            }
        } else if isSleepThrottled {
            wakeFromSleepThrottle(resumeActivePlayback: true)
        }
    }

    private static func detectLocalRepoRoot() -> URL? {
        let fm = FileManager.default
        // 1. Standalone .app bundle: Contents/Resources/packs/dafeiyu/pack.json
        if let resURL = Bundle.main.resourceURL,
           fm.fileExists(atPath: resURL.appendingPathComponent("packs/dafeiyu/pack.json").path) {
            return resURL
        }
        // 2. Dev checkout: <repo>/app/dist/AgyPet.app -> <repo>
        var cur = Bundle.main.bundleURL
        for _ in 0..<6 {
            cur = cur.deletingLastPathComponent()
            let packsDir = cur.appendingPathComponent("packs")
            if fm.fileExists(atPath: packsDir.appendingPathComponent("dafeiyu/pack.json").path) {
                return cur
            }
        }
        return nil
    }

    private func localPacksDirectories() -> [URL] {
        var dirs: [URL] = []
        let fm = FileManager.default
        let userPacks = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agy-pet/packs", isDirectory: true)
            .standardizedFileURL
        dirs.append(userPacks)
        if let resURL = Bundle.main.resourceURL {
            dirs.append(resURL.appendingPathComponent("packs", isDirectory: true).standardizedFileURL)
        }
        if let root = localRepoRoot {
            let repoPacks = root.appendingPathComponent("packs", isDirectory: true).standardizedFileURL
            if !dirs.contains(repoPacks) {
                dirs.append(repoPacks)
            }
        }
        return dirs
    }

    var hasLoadedManifest: Bool {
        manifest != nil
    }

    // MARK: - Metal Setup

    private func setupMetal() {
        mtkView.wantsLayer = true
        mtkView.autoresizingMask = [.width, .height]
        mtkView.layer?.isOpaque = false
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.isOpaque = false
            metalLayer.maximumDrawableCount = 2
        }
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mtkView.colorPixelFormat = .bgra8Unorm
        mtkView.framebufferOnly = true
        mtkView.sampleCount = 1
        mtkView.preferredFramesPerSecond = 24
        mtkView.enableSetNeedsDisplay = false
        mtkView.isPaused = false
        mtkView.delegate = self

        addSubview(mtkView)

        guard let dev = metalDevice else { return }
        commandQueue = dev.makeCommandQueue()

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        textureCache = cache

        let dummyYDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        dummyYDesc.usage = [.shaderRead]
        if let dtY = dev.makeTexture(descriptor: dummyYDesc) {
            var zeroY: UInt8 = 16 // TV-range black (maps to 0.0 luma / 0.0 alpha)
            dtY.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeroY, bytesPerRow: 1)
            dummyTexY = dtY
        }

        let dummyCbCrDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg8Unorm, width: 1, height: 1, mipmapped: false)
        dummyCbCrDesc.usage = [.shaderRead]
        if let dtCbCr = dev.makeTexture(descriptor: dummyCbCrDesc) {
            var neutralCbCr: [UInt8] = [128, 128] // Neutral chroma
            dtCbCr.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &neutralCbCr, bytesPerRow: 2)
            dummyTexCbCr = dtCbCr
        }

        do {
            let lib = try dev.makeLibrary(source: kStackedAlphaMetalShader, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = lib.makeFunction(name: "stackedVideoVertex")
            desc.fragmentFunction = lib.makeFunction(name: "stackedVideoFragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = false
            pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("[NativeMetalPetView] Metal shader compile failed: \(error)")
        }
    }

    // MARK: - Native AppKit / CoreAnimation Overlays

    private func setupLayersAndOverlays() {
        // Optional whisper-soft radial glow (off by default)
        softGlowLayer.type = .radial
        softGlowLayer.colors = [
            NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.22).cgColor,
            NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 0.10).cgColor,
            NSColor.clear.cgColor
        ]
        softGlowLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
        softGlowLayer.endPoint = CGPoint(x: 1.0, y: 1.0)
        softGlowLayer.opacity = 0
        layer?.insertSublayer(softGlowLayer, at: 0)

        // Subtle contact shadow under feet
        shadowLayer.fillColor = NSColor(calibratedWhite: 0.0, alpha: 0.14).cgColor
        layer?.insertSublayer(shadowLayer, at: 1)

        // Ground chat-mode breathing halo under feet
        chatHaloLayer.fillColor = NSColor.clear.cgColor
        chatHaloLayer.strokeColor = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.62).cgColor
        chatHaloLayer.lineWidth = 1.5
        chatHaloLayer.opacity = 0
        layer?.insertSublayer(chatHaloLayer, at: 2)

        // FX particle / ripple layer above MTKView
        fxHostLayer.masksToBounds = false
        layer?.addSublayer(fxHostLayer)

        // Edge-dwell progress guide bar (2.0s countdown along left/right screen border)
        edgeGuideTrackLayer.backgroundColor = NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.22).cgColor
        edgeGuideTrackLayer.cornerRadius = 2.0
        edgeGuideTrackLayer.isHidden = true
        layer?.addSublayer(edgeGuideTrackLayer)

        edgeGuideFillLayer.colors = [
            NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 0.95).cgColor,
            NSColor(calibratedRed: 0.66, green: 0.33, blue: 0.97, alpha: 0.95).cgColor
        ]
        edgeGuideFillLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        edgeGuideFillLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
        edgeGuideFillLayer.cornerRadius = 2.0
        edgeGuideTrackLayer.addSublayer(edgeGuideFillLayer)

        dwellChipLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        dwellChipLabel.textColor = NSColor.white
        dwellChipLabel.alignment = .center
        dwellChipLabel.wantsLayer = true
        dwellChipLabel.layer?.backgroundColor = NSColor(calibratedRed: 0.12, green: 0.09, blue: 0.24, alpha: 0.88).cgColor
        dwellChipLabel.layer?.borderColor = NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.55).cgColor
        dwellChipLabel.layer?.borderWidth = 1
        dwellChipLabel.layer?.cornerRadius = 9
        dwellChipLabel.isHidden = true
        addSubview(dwellChipLabel)

        // 1. Top Mood / System Status Micro-Pill
        configurePillButton(moodPillBtn, fontSize: 10.5)
        moodPillBtn.target = self
        moodPillBtn.action = #selector(handleMoodPillClick)
        moodPillBtn.isHidden = true
        addSubview(moodPillBtn)

        // 2. Right-Shoulder Multi-Task Micro-Badge
        configurePillButton(taskBadgeBtn, fontSize: 10.5)
        taskBadgeBtn.target = self
        taskBadgeBtn.action = #selector(handleTaskBadgeClick)
        taskBadgeBtn.isHidden = true
        addSubview(taskBadgeBtn)

        // 3. Brief Flash Chip (pack switch / idle mode change)
        flashChipLabel.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        flashChipLabel.textColor = .labelColor
        flashChipLabel.alignment = .center
        flashChipLabel.wantsLayer = true
        flashChipLabel.layer?.borderWidth = 1
        flashChipLabel.layer?.cornerRadius = 9
        flashChipLabel.isHidden = true
        addSubview(flashChipLabel)

        // 4. Compact Bottom Hover Dock
        hoverDock.wantsLayer = true
        hoverDock.layer?.borderWidth = 1
        hoverDock.layer?.cornerRadius = 15
        hoverDock.alphaValue = 0
        hoverDock.isHidden = true
        addSubview(hoverDock)

        configureDockBtn(dockChatBtn, title: "💬", tip: "连续聊天模式 (⌥⌃Space)", action: #selector(handleDockChat))
        configureDockBtn(dockMicBtn, title: "🎤", tip: "按住说话 (⌥Space / ⇧派活)", action: nil)
        dockMicBtn.onPress = { [weak self] mode in self?.onVoicePress?(mode) }
        dockMicBtn.onRelease = { [weak self] mode in self?.onVoiceRelease?(mode) }

        configureDockBtn(dockStopBtn, title: "⏹", tip: "停止朗读", action: #selector(handleDockStop))
        dockStopBtn.isHidden = true

        configureDockBtn(dockQuotaBtn, title: "✦", tip: "查看 AGY 实时额度", action: #selector(handleDockQuota))
        dockQuotaBtn.onHoverChanged = { [weak self] h in
            guard let self = self else { return }
            if h { self.enterHoverIfNeeded() }
            self.onQuotaHoverChanged?(h)
        }

        configureDockBtn(dockSettingsBtn, title: "⚙", tip: "设置中心", action: #selector(handleDockSettings))
        configureDockBtn(dockMoreBtn, title: "⋯", tip: "更多菜单", action: #selector(handleDockMore))

        for btn in [dockChatBtn, dockMicBtn, dockStopBtn, dockQuotaBtn, dockSettingsBtn, dockMoreBtn] {
            hoverDock.addSubview(btn)
        }
        refreshOverlayThemeColors()
        layoutOverlays()
    }

    private func setStyledTitle(_ btn: NSButton, _ text: String, fontSize: CGFloat, weight: NSFont.Weight = .semibold, color: NSColor = .white) {
        btn.attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: fontSize, weight: weight),
                .foregroundColor: color
            ]
        )
    }

    private func configurePillButton(_ btn: NSButton, fontSize: CGFloat) {
        btn.isBordered = false
        btn.wantsLayer = true
        btn.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        btn.layer?.cornerRadius = 10
        btn.layer?.borderWidth = 1
        btn.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardSurface, for: self)
        btn.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: self)
    }

    private func configureDockBtn(_ btn: NSButton, title: String, tip: String, action: Selector?) {
        btn.isBordered = false
        btn.wantsLayer = true
        btn.identifier = NSUserInterfaceItemIdentifier(title)
        setStyledTitle(btn, title, fontSize: 13, weight: .regular, color: .labelColor)
        btn.toolTip = tip
        btn.layer?.cornerRadius = 12
        btn.target = self
        btn.action = action
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshOverlayThemeColors()
    }

    private func refreshOverlayThemeColors() {
        hoverDock.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardSurface, for: self)
        hoverDock.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: self)
        flashChipLabel.textColor = .labelColor
        flashChipLabel.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardSurface, for: self)
        flashChipLabel.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: self)
        dockQuotaBtn.layer?.backgroundColor = isQuotaButtonHighlighted
            ? CompanionStudioTheme.cgColor(CompanionStudioTheme.primaryTintFill, for: self)
            : NSColor.clear.cgColor
        updateDockButtonTitles(fontSize: currentDockIconFontSize)
    }

    private var currentDockIconFontSize: CGFloat = 13

    private func updateDockButtonTitles(fontSize: CGFloat) {
        currentDockIconFontSize = fontSize
        let buttons: [(NSButton, String)] = [
            (dockChatBtn, "💬"),
            (dockMicBtn, "🎤"),
            (dockStopBtn, "⏹"),
            (dockQuotaBtn, "✦"),
            (dockSettingsBtn, "⚙"),
            (dockMoreBtn, "⋯")
        ]
        for (btn, glyph) in buttons {
            setStyledTitle(btn, glyph, fontSize: fontSize, weight: .regular, color: .labelColor)
        }
    }

    override func layout() {
        super.layout()
        if let ml = mtkView.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ml.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            ml.frame = bounds
            CATransaction.commit()
        }
        mtkView.frame = bounds
        layoutOverlays()
    }

    private func layoutOverlays() {
        let w = bounds.width
        let h = bounds.height
        guard w > 10, h > 10 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fxHostLayer.frame = bounds
        softGlowLayer.frame = bounds.insetBy(dx: w * 0.05, dy: h * 0.05)

        let shW = w * 0.42
        let shH = max(6, h * 0.042)
        shadowLayer.path = CGPath(ellipseIn: CGRect(x: (w - shW) * 0.5, y: h * 0.045, width: shW, height: shH), transform: nil)

        let haloW = w * 0.54
        let haloH = max(12, h * 0.10)
        chatHaloLayer.path = CGPath(ellipseIn: CGRect(x: (w - haloW) * 0.5, y: h * 0.04, width: haloW, height: haloH), transform: nil)
        CATransaction.commit()

        // Top Mood Pill (AppKit Y-up: top is h - height - 4)
        var topStackCursorY: CGFloat = h - 4
        if !moodPillBtn.isHidden {
            moodPillBtn.sizeToFit()
            let pw = min(w - 16, moodPillBtn.frame.width + 18)
            let ph: CGFloat = 21
            let py = (topStackCursorY - ph).rounded()
            moodPillBtn.frame = NSRect(x: ((w - pw) * 0.5).rounded(), y: py, width: pw.rounded(), height: ph)
            topStackCursorY = py - 4
        }

        // Top-Centered Task Badge (hugs visible screen edge at top when edge-docked)
        if !taskBadgeBtn.isHidden {
            taskBadgeBtn.sizeToFit()
            let maxW: CGFloat = (edgeDocked && edgePeekingHidden) ? (w * 0.50) : (w - 16)
            let tw = min(maxW, taskBadgeBtn.frame.width + 14)
            let th: CGFloat = 20
            let by = (topStackCursorY - th).rounded()
            let bx: CGFloat
            if dockedEdgeSide == .right {
                // Hug the exact visible right screen edge (never drift into screen center)
                let visibleRight = edgePeekingHidden ? (w * 0.56) : w
                bx = max(4, visibleRight - tw - 6)
            } else if dockedEdgeSide == .left {
                // Hug the exact visible left screen edge
                let visibleLeft = edgePeekingHidden ? (w * 0.44) : 0
                bx = min(w - tw - 4, visibleLeft + 6)
            } else {
                // Normal mode: centered directly above the pet's head (no side overhang)
                bx = ((w - tw) * 0.5).rounded()
            }
            taskBadgeBtn.frame = NSRect(x: bx.rounded(), y: by, width: tw.rounded(), height: th)
            topStackCursorY = by - 4
        }

        // Edge-dwell 2.0s vertical guide bar or docked rail-slide guide bar & pill
        let activeGuideSide: DockedEdge = (edgeDwellSide != .none) ? edgeDwellSide : edgeRailSide
        if activeGuideSide != .none {
            let isRailMode = (edgeDwellSide == .none && edgeRailSide != .none)
            let barH = (h * (isRailMode ? 0.62 : 0.54)).rounded()
            let barY = ((h - barH) * 0.5).rounded()
            let inset = isRailMode ? 0 : max(0, min(w * 0.45, edgeDwellClipInset))
            let visibleRightX = (w - inset).rounded()
            let visibleLeftX = inset.rounded()
            let barX: CGFloat = (activeGuideSide == .right) ? max(2, visibleRightX - 5) : min(w - 6, visibleLeftX + 1)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            edgeGuideTrackLayer.frame = CGRect(x: barX, y: barY, width: 4, height: barH)
            if isRailMode {
                // Soft full-height rail bar that subtly dims as user pulls inward toward peel-off
                edgeGuideFillLayer.frame = CGRect(x: 0, y: 0, width: 4, height: barH)
                edgeGuideFillLayer.opacity = Float(max(0.28, 0.78 - edgeRailPullProgress * 0.50))
            } else {
                let fillH = max(4, (barH * min(1, max(0, edgeDwellProgress))).rounded())
                edgeGuideFillLayer.frame = CGRect(x: 0, y: 0, width: 4, height: fillH)
                edgeGuideFillLayer.opacity = 1.0
            }
            CATransaction.commit()

            if !dwellChipLabel.isHidden {
                dwellChipLabel.sizeToFit()
                let dw = min(max(60, w - inset - 14), dwellChipLabel.frame.width + 14)
                let dh: CGFloat = 20
                let dx: CGFloat = (activeGuideSide == .right)
                    ? max(4, visibleRightX - dw - 10)
                    : min(w - dw - 4, visibleLeftX + 10)
                // Stack cleanly below top mood/task pills so the pill never overlaps taskBadgeBtn
                let dy = max(42, min((h - dh - 10).rounded(), (topStackCursorY - dh).rounded()))
                dwellChipLabel.frame = NSRect(x: dx.rounded(), y: dy, width: dw.rounded(), height: dh)
                topStackCursorY = dy - 4
            }
        }

        // Brief Flash Chip (stacks neatly below top mood/task pills so nothing overlaps)
        if !flashChipLabel.isHidden {
            flashChipLabel.sizeToFit()
            let fw = min(w - 16, flashChipLabel.frame.width + 18)
            let fh: CGFloat = 20
            let fy = min((h - fh - 28).rounded(), (topStackCursorY - fh).rounded())
            flashChipLabel.frame = NSRect(x: ((w - fw) * 0.5).rounded(), y: max(42, fy), width: fw.rounded(), height: fh)
        }

        // Compact Bottom Hover Dock (proportionally shrinks on small scales like 0.6x so buttons never clip)
        let visibleBtns = [dockChatBtn, dockMicBtn, dockStopBtn, dockQuotaBtn, dockSettingsBtn, dockMoreBtn].filter { !$0.isHidden }
        let baseBtnSize: CGFloat = 24
        let baseGap: CGFloat = 3
        let basePadX: CGFloat = 7
        let baseDockH: CGFloat = 30
        let rawDockW = CGFloat(visibleBtns.count) * baseBtnSize + CGFloat(max(0, visibleBtns.count - 1)) * baseGap + basePadX * 2
        let maxAllowedW = max(44, w - 8)
        let dockScale: CGFloat = (rawDockW > maxAllowedW) ? max(0.55, maxAllowedW / max(1, rawDockW)) : 1.0

        let padX = max(3, (basePadX * dockScale).rounded(.down))
        let gap = max(1, (baseGap * dockScale).rounded(.down))
        let countF = CGFloat(max(1, visibleBtns.count))
        let fittedBtnSize = ((maxAllowedW - padX * 2 - CGFloat(max(0, visibleBtns.count - 1)) * gap) / countF).rounded(.down)
        let btnSize = min(baseBtnSize, max(14, (dockScale < 1.0) ? fittedBtnSize : baseBtnSize))
        let dockW = min(maxAllowedW, CGFloat(visibleBtns.count) * btnSize + CGFloat(max(0, visibleBtns.count - 1)) * gap + padX * 2)
        let dockH = max(22, (baseDockH * dockScale).rounded())
        hoverDock.layer?.cornerRadius = dockH * 0.5
        hoverDock.frame = NSRect(x: max(4, ((w - dockW) * 0.5).rounded()), y: 6, width: dockW, height: dockH)

        let targetFontSize = max(9.5, (13.0 * dockScale).rounded())
        if abs(targetFontSize - currentDockIconFontSize) >= 0.5 {
            updateDockButtonTitles(fontSize: targetFontSize)
        }
        var x = padX
        for b in visibleBtns {
            b.layer?.cornerRadius = btnSize * 0.5
            b.frame = NSRect(x: x, y: ((dockH - btnSize) * 0.5).rounded(), width: btnSize, height: btnSize)
            x += btnSize + gap
        }
    }

    // MARK: - Dock & Pill Actions

    @objc private func handleMoodPillClick() { onSystemMonitorRequested?() }
    @objc private func handleTaskBadgeClick() {
        if !completedTasks.isEmpty {
            completedTasks = []
            updateTaskBadge()
            onAckTasksRequested?()
        }
    }
    @objc private func handleDockChat() { onToggleChatModeRequested?() }
    @objc private func handleDockStop() { onStopSpeechRequested?() }
    @objc private func handleDockQuota() { onQuickQuotaRequested?() }
    @objc private func handleDockSettings() { onOpenSettingsRequested?() }
    @objc private func handleDockMore() { onOpenMoreMenuRequested?() }

    // MARK: - Mouse / Drag / Click / Scroll / Context Menu

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = trackingArea { removeTrackingArea(area) }
        // Include .mouseMoved so entering across transparent (alpha==0) window margins onto opaque
        // character pixels always triggers hover even when WindowServer skipped border mouseEntered.
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func isPointerInsidePanelFrame(pad: CGFloat = 0) -> Bool {
        guard let win = window, win.isVisible else { return false }
        return win.frame.insetBy(dx: -pad, dy: -pad).contains(NSEvent.mouseLocation)
    }

    func syncHoverWithCurrentPointer() {
        if isPointerInsidePanelFrame(pad: 0) {
            enterHoverIfNeeded()
        } else if isHovering {
            scheduleHoverExit()
        }
    }

    private func enterHoverIfNeeded() {
        hoverExitTimer?.invalidate()
        hoverExitTimer = nil
        if !isHovering {
            setHover(true)
            onHoverChanged?(true)
        }
        startHoverStayMonitorIfNeeded()
    }

    private func startHoverStayMonitorIfNeeded() {
        guard hoverStayTimer == nil else { return }
        // Runs ONLY while actively hovering (0% CPU when mouse is away) so crossing transparent
        // gaps inside the 220x220 canvas between the character and bottom dock never drops hover.
        let t = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if !self.isHovering {
                    self.stopHoverStayMonitor()
                    return
                }
                if self.isDragging {
                    return
                }
                if !self.isPointerInsidePanelFrame(pad: 6) {
                    self.stopHoverStayMonitor()
                    self.scheduleHoverExit()
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        hoverStayTimer = t
    }

    private func stopHoverStayMonitor() {
        hoverStayTimer?.invalidate()
        hoverStayTimer = nil
    }

    private func scheduleHoverExit() {
        guard isHovering else { return }
        if hoverExitTimer != nil { return }
        hoverExitTimer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.hoverExitTimer = nil
                if self.isPointerInsidePanelFrame(pad: 4) {
                    self.startHoverStayMonitorIfNeeded()
                    return
                }
                self.stopHoverStayMonitor()
                if self.isHovering {
                    self.setHover(false)
                    self.onHoverChanged?(false)
                }
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        enterHoverIfNeeded()
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        enterHoverIfNeeded()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        // Transparent gaps between the character silhouette and the bottom hoverDock can trigger
        // spurious WindowServer mouseExited while the cursor is still inside the pet's panel frame.
        if isPointerInsidePanelFrame(pad: 4) {
            startHoverStayMonitorIfNeeded()
            return
        }
        scheduleHoverExit()
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = onContextMenuRequested?(event) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04)
            if abs(delta) > 0.001 {
                onCommandScrollZoom?(delta)
            }
            return
        }
        super.scrollWheel(with: event)
    }

    func cancelActiveDrag() {
        ignoreDragUntilMouseUp = true
        didMoveBeyondDragThreshold = false
        isDragging = false
        singleClickTimer?.invalidate()
        singleClickTimer = nil
        hoverStayTimer?.invalidate()
        hoverStayTimer = nil
        hoverExitTimer?.invalidate()
        hoverExitTimer = nil
        updateShadowAndPillVisibility()
        syncSleepEnergyThrottle()
    }

    override func mouseDown(with event: NSEvent) {
        ignoreDragUntilMouseUp = false
        let loc = convert(event.locationInWindow, from: nil)
        // Let native buttons handle their own clicks cleanly
        if (!hoverDock.isHidden && hoverDock.frame.contains(loc)) ||
           (!moodPillBtn.isHidden && moodPillBtn.frame.contains(loc)) ||
           (!taskBadgeBtn.isHidden && taskBadgeBtn.frame.contains(loc)) {
            super.mouseDown(with: event)
            return
        }
        mouseDownScreenPoint = NSEvent.mouseLocation
        windowOriginAtMouseDown = window?.frame.origin ?? .zero
        didMoveBeyondDragThreshold = false
    }

    override func mouseDragged(with event: NSEvent) {
        if ignoreDragUntilMouseUp { return }
        let cur = NSEvent.mouseLocation
        let dx = cur.x - mouseDownScreenPoint.x
        let dy = cur.y - mouseDownScreenPoint.y
        if !didMoveBeyondDragThreshold {
            if hypot(dx, dy) >= 4.0 {
                didMoveBeyondDragThreshold = true
                singleClickTimer?.invalidate()
                singleClickTimer = nil
                isDragging = true
                if manualPreviewLocked {
                    manualPreviewLocked = false
                    manualPreviewPaused = false
                    manualPreviewClip = ""
                    previewActive = false
                }
                updateShadowAndPillVisibility()
                syncSleepEnergyThrottle()
                onDragBegan?()
            } else {
                return
            }
        }
        let proposed = NSPoint(x: windowOriginAtMouseDown.x + dx, y: windowOriginAtMouseDown.y + dy)
        onDragMoved?(proposed)
    }

    override func mouseUp(with event: NSEvent) {
        if ignoreDragUntilMouseUp {
            ignoreDragUntilMouseUp = false
            return
        }
        if didMoveBeyondDragThreshold {
            didMoveBeyondDragThreshold = false
            isDragging = false
            updateShadowAndPillVisibility()
            syncSleepEnergyThrottle()
            onDragEnded?()
            return
        }
        let loc = convert(event.locationInWindow, from: nil)
        if (!hoverDock.isHidden && hoverDock.frame.contains(loc)) ||
           (!moodPillBtn.isHidden && moodPillBtn.frame.contains(loc)) ||
           (!taskBadgeBtn.isHidden && taskBadgeBtn.frame.contains(loc)) {
            super.mouseUp(with: event)
            return
        }

        // Single vs double click separation (220ms), upper 45% = pet, lower 55% = poke
        let now = ProcessInfo.processInfo.systemUptime
        let relYFromTop = 1.0 - (loc.y / max(1, bounds.height))
        if event.clickCount >= 2 || (now - lastMouseDownAt) < 0.25 {
            lastMouseDownAt = 0
            singleClickTimer?.invalidate()
            singleClickTimer = nil
            triggerBurstEffect("happy", at: loc)
            onInteract?("double_click", 2)
        } else {
            lastMouseDownAt = now
            let action = (relYFromTop < 0.45) ? "pet" : "poke"
            singleClickTimer?.invalidate()
            singleClickTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.singleClickTimer = nil
                    self.triggerBurstEffect(action == "poke" ? "poke" : "pet", at: loc)
                    self.onInteract?(action, 1)
                }
            }
        }
    }

    // MARK: - Path Safety Helpers

    private static func isValidPackId(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        for scalar in id.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39) || // 0-9
                     (v >= 0x41 && v <= 0x5A) || // A-Z
                     (v >= 0x61 && v <= 0x7A) || // a-z
                     v == 0x5F || v == 0x2D      // _ -
            if !ok { return false }
        }
        return true
    }

    private static func isSafeRelativePackPath(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.hasPrefix("\\") else { return false }
        for seg in rel.split(separator: "/", omittingEmptySubsequences: false) {
            if seg == ".." || seg == "." || seg.isEmpty { return false }
        }
        return true
    }

    private func validatedPackFileURL(packId: String, relativePath: String) -> URL? {
        guard Self.isValidPackId(packId), Self.isSafeRelativePackPath(relativePath) else {
            return nil
        }
        var candidateIDs = [packId]
        if packId == "doujie" {
            candidateIDs.append("doujie-heisi")
        } else if packId == "doujie-heisi" {
            candidateIDs.append("doujie")
        }
        let fm = FileManager.default
        for packsRoot in localPacksDirectories() {
            for cid in candidateIDs {
                let packDir = packsRoot
                    .appendingPathComponent(cid, isDirectory: true)
                    .standardizedFileURL
                let candidate = packDir.appendingPathComponent(relativePath).standardizedFileURL
                let packDirPrefix = packDir.path.hasSuffix("/") ? packDir.path : packDir.path + "/"
                guard candidate.path.hasPrefix(packDirPrefix) else { continue }
                guard fm.fileExists(atPath: candidate.path) else { continue }
                let resolvedDir = packDir.resolvingSymlinksInPath().path
                let resolvedPrefix = resolvedDir.hasSuffix("/") ? resolvedDir : resolvedDir + "/"
                let resolvedCandidate = candidate.resolvingSymlinksInPath().path
                if resolvedCandidate.hasPrefix(resolvedPrefix) {
                    return candidate
                }
            }
        }
        return nil
    }

    // MARK: - Pack Loading & Lifecycle API

    func loadPack(
        packId: String,
        baseURL: String,
        enterCandidates: [String]? = nil,
        onManifestReady: (() -> Void)? = nil,
        onFallbackOrFailed: (() -> Void)? = nil,
        onEnterFinished: (() -> Void)? = nil
    ) {
        self.packId = packId
        self.daemonBaseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        loadSeq += 1
        let seq = loadSeq

        guard Self.isValidPackId(packId) else {
            NSLog("[NativeMetalPetView] Rejected invalid packId: %@", packId)
            self.isSwitchingPack = false
            self.mtkView.alphaValue = 1.0
            onFallbackOrFailed?()
            return
        }

        Task { @MainActor [weak self] in
            guard let self = self else { return }
            guard let loaded = await self.fetchPackManifest(packId: packId) else {
                guard seq == self.loadSeq else { return }
                self.isSwitchingPack = false
                self.mtkView.alphaValue = 1.0
                onFallbackOrFailed?()
                self.onRequiresWebFallback?(packId, baseURL)
                return
            }
            guard seq == self.loadSeq else { return }

            let eng = (loaded.engine ?? "").lowercased()
            let hasVideos = !(loaded.videos ?? [:]).isEmpty
            if eng != "video" || !hasVideos {
                // Non-video 3D/VRM/Live2D custom pack -> seamlessly hand off to lazy WKWebView
                self.mtkView.isPaused = true
                self.slotA.releaseMedia()
                self.slotB.releaseMedia()
                self.assetCache.removeAll()
                if let cache = self.textureCache {
                    CVMetalTextureCacheFlush(cache, 0)
                }
                self.isSwitchingPack = false
                self.mtkView.alphaValue = 1.0
                onFallbackOrFailed?()
                self.onRequiresWebFallback?(packId, baseURL)
                return
            }

            self.mtkView.isPaused = self.isRenderPausedByVisibility
            self.applyLoadedManifest(
                loaded,
                packId: packId,
                enterCandidates: enterCandidates,
                onManifestReady: onManifestReady,
                onEnterFinished: onEnterFinished
            )
        }
    }

    func switchPackWithTransition(
        packId: String,
        baseURL: String,
        switchId: String,
        exitCandidates: [String],
        enterCandidates: [String],
        exitLabel: String,
        enterLabel: String,
        exitHoldMs: Int
    ) {
        self.packId = packId
        self.daemonBaseURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        switchSeq += 1
        let mySeq = switchSeq
        isSwitchingPack = true
        manualPreviewLocked = false
        manualPreviewPaused = false
        manualPreviewClip = ""
        previewActive = false
        wakeFromSleepThrottle(resumeActivePlayback: false)
        clearTimers()
        taskEventActive = false
        pendingStateTransition = false
        pendingTaskEvent = nil

        if !exitLabel.isEmpty { flashChip(exitLabel) }
        let exitClip = resolveBestClip(exitCandidates, fallbackState: "jealous", preferNonIdle: true)
        if !exitClip.isEmpty {
            playClip(exitClip, loop: false, immediate: false, forceReplay: true, onFinished: nil)
        }

        let holdSec = max(0.35, min(1.8, Double(exitHoldMs) / 1000.0))
        DispatchQueue.main.asyncAfter(deadline: .now() + holdSec) { [weak self] in
            guard let self = self, mySeq == self.switchSeq else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                self.mtkView.animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self = self, mySeq == self.switchSeq else { return }
                    self.loadPack(
                        packId: packId,
                        baseURL: baseURL,
                        enterCandidates: enterCandidates,
                        onManifestReady: { [weak self] in
                            guard let self = self, mySeq == self.switchSeq else { return }
                            if !enterLabel.isEmpty { self.flashChip(enterLabel) }
                            self.triggerBurstEffect("sparkle")
                            NSAnimationContext.runAnimationGroup { ctx in
                                ctx.duration = 0.26
                                self.mtkView.animator().alphaValue = 1.0
                            }
                            self.onPackTransitionEvent?("entered", packId, switchId)
                        },
                        onFallbackOrFailed: { [weak self] in
                            guard let self = self, mySeq == self.switchSeq else { return }
                            self.isSwitchingPack = false
                            self.mtkView.alphaValue = 1.0
                            self.onPackTransitionEvent?("entered", packId, switchId)
                            self.onPackTransitionEvent?("finished", packId, switchId)
                        },
                        onEnterFinished: { [weak self] in
                            guard let self = self, mySeq == self.switchSeq else { return }
                            self.isSwitchingPack = false
                            self.onPackTransitionEvent?("finished", packId, switchId)
                        }
                    )
                }
            })
        }
    }

    private func fetchPackManifest(packId: String) async -> NativePackManifest? {
        guard Self.isValidPackId(packId) else { return nil }
        // 1. Fast local disk read (0 HTTP overhead!)
        if let localPath = validatedPackFileURL(packId: packId, relativePath: "pack.json") {
            if let data = try? Data(contentsOf: localPath),
               let parsed = try? JSONDecoder().decode(NativePackManifest.self, from: data) {
                return parsed
            }
        }
        // 2. HTTP fallback from local daemon
        guard let url = URL(string: "\(daemonBaseURL)/packs/\(packId)/pack.json") else { return nil }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
        req.httpMethod = "GET"
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let parsed = try? JSONDecoder().decode(NativePackManifest.self, from: data) else {
            return nil
        }
        return parsed
    }

    private func applyLoadedManifest(
        _ m: NativePackManifest,
        packId: String,
        enterCandidates: [String]?,
        onManifestReady: (() -> Void)? = nil,
        onEnterFinished: (() -> Void)? = nil
    ) {
        clearTimers()
        slotA.releaseMedia()
        slotB.releaseMedia()
        assetCache.removeAll()
        if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }

        self.manifest = m
        self.packId = packId
        self.videosMap = m.videos ?? [:]
        self.refFootY = Float(m.clipAlign?.refFootY ?? 0.935)
        self.clipAlignMap = m.clipAlign?.clips ?? [:]
        self.clipSpeedsMap = m.clipSpeeds ?? [:]
        self.stageFxMap = Self.mergedStageFx(manifestStageFx: m.stageFx, packId: packId)
        if let thoughts = m.idleThoughts, !thoughts.isEmpty {
            self.packIdleThoughts = thoughts
        }

        self.activeSlot = 0
        self.fading = false
        self.fadeT = 0
        self.fadeWaitingForFrame = false
        self.pendingTargetSlot = -1
        self.currentClip = ""
        self.workPhase = ""
        self.workPhaseIdx = 0
        self.phaseSeqCursors.removeAll()
        self.manualPreviewLocked = false
        self.manualPreviewPaused = false
        self.manualPreviewClip = ""
        self.previewActive = false
        self.taskEventActive = false
        self.pendingStateTransition = false
        self.pendingTaskEvent = nil
        self.flipX = false
        self.stageFlipXOverride = nil
        self.stageAirborneOverride = false
        self.lastDrawnMix = -1
        self.isSleepThrottled = false
        self.sleepTargetClip = ""

        let arch = (m.archetype ?? "moe").lowercased()
        let offsetY = CGFloat(m.anchor?.bubbleOffsetY ?? 12.0)
        onPackLoaded?(packId, "video", arch, offsetY)

        if let enter = enterCandidates, !enter.isEmpty {
            let enterClip = resolveBestClip(enter, fallbackState: "happy", preferNonIdle: true)
            if !enterClip.isEmpty && enterClip != "idle" {
                playClip(enterClip, loop: false, immediate: true, forceReplay: true) { [weak self] in
                    onEnterFinished?()
                    if self?.isSwitchingPack == false {
                        self?.resumeCurrentState(immediate: false)
                    }
                }
                if let onManifestReady {
                    onManifestReady()
                } else {
                    mtkView.alphaValue = 1.0
                }
                return
            }
        }
        if let onManifestReady {
            onManifestReady()
        } else {
            mtkView.alphaValue = 1.0
        }
        if isSwitchingPack {
            isSwitchingPack = false
            onEnterFinished?()
        }
        resumeCurrentState(immediate: true)
    }

    // MARK: - Public Controls (Called by PetPanelController)

    func setState(_ state: PetState) {
        let prevState = currentState
        currentState = state
        if state != .sleeping {
            sleepTargetClip = ""
        }
        updateTaskBadge()
        if isSwitchingPack || isShowcase || edgeDocked {
            syncSleepEnergyThrottle()
            return
        }
        if currentBehavior == .patrol {
            syncSleepEnergyThrottle()
            return
        }
        if prevState == .sleeping && state != .sleeping {
            // Wake up instantaneously with zero visual glitch: smoothly crossfade directly
            // from the retained sleeping keyframe texture into the new active state.
            wakeFromSleepThrottle(resumeActivePlayback: false)
            clearTimers()
            pendingStateTransition = false
            resumeCurrentState(immediate: false)
            return
        }
        if prevState == state && !currentClip.isEmpty {
            syncSleepEnergyThrottle()
            return
        }
        requestSmoothTransition()
        syncSleepEnergyThrottle()
    }

    func setBehavior(_ behavior: ShimejiBehavior, facing: Int) {
        let prevBehavior = currentBehavior
        currentBehavior = behavior
        updateShadowAndPillVisibility()
        if isSwitchingPack { return }
        if behavior == .patrol {
            taskEventActive = false
            pendingStateTransition = false
            pendingTaskEvent = nil
            clearTimers()
            workPhase = ""
            flipX = (facing < 0)
            let walkClip = resolveBestClip([], fallbackState: "walk", preferNonIdle: true)
            if !walkClip.isEmpty {
                playClip(walkClip, loop: true, immediate: false, forceReplay: false, onFinished: nil)
            }
        } else {
            flipX = false
            if !isShowcase && !edgeDocked && !isSwitchingPack {
                if prevBehavior == .patrol {
                    resumeCurrentState(immediate: false)
                } else if behavior == .none && prevBehavior != .none {
                    if let (slot, _) = activeOrPendingSlotInfo() {
                        if isSlotCompletedOrStopped(slot) || pendingStateTransition || pendingTaskEvent != nil {
                            executePendingOrResumeState()
                        }
                    } else if manifest != nil {
                        executePendingOrResumeState()
                    }
                }
            }
        }
        syncSleepEnergyThrottle()
    }

    func setStageFlipXOverride(_ flip: Bool?) {
        stageFlipXOverride = flip
    }

    var isHorizontallyFlipped: Bool {
        stageFlipXOverride ?? flipX
    }

    func setStageAirborne(_ airborne: Bool) {
        guard stageAirborneOverride != airborne else { return }
        stageAirborneOverride = airborne
        updateShadowAndPillVisibility()
    }

    func setShowcase(_ active: Bool) {
        let was = isShowcase
        isShowcase = active
        if active {
            manualPreviewLocked = false
            manualPreviewPaused = false
            manualPreviewClip = ""
            previewActive = false
            wakeFromSleepThrottle(resumeActivePlayback: true)
        }
        if was && !active {
            previewActive = false
            resumeCurrentState(immediate: false)
        }
        syncSleepEnergyThrottle()
    }

    func setChatMode(_ phase: ChatModePhase) {
        chatModePhase = phase
        updateChatHalo()
        syncSleepEnergyThrottle()
    }

    func setVoiceChatAvailable(_ available: Bool) {
        guard isVoiceChatAvailable != available else { return }
        isVoiceChatAvailable = available
        dockChatBtn.isHidden = !available
        dockMicBtn.isHidden = !available
        layoutOverlays()
    }

    func setSpeechActive(_ active: Bool) {
        speechActive = active
        dockStopBtn.isHidden = !active
        layoutOverlays()
        syncSleepEnergyThrottle()
    }

    func setQuotaButtonActive(_ active: Bool) {
        isQuotaButtonHighlighted = active
        dockQuotaBtn.layer?.backgroundColor = active
            ? CompanionStudioTheme.cgColor(CompanionStudioTheme.primaryTintFill, for: self)
            : NSColor.clear.cgColor
    }

    func setSceneOptions(sceneBackground: Bool, autonomousLife: Bool) {
        sceneBackgroundEnabled = sceneBackground
        softGlowLayer.opacity = sceneBackground ? 0.85 : 0.0
        autonomousLifeEnabled = autonomousLife
        if autonomousLife {
            scheduleAutonomousThought(isInitial: false)
        } else {
            autonomousThoughtTimer?.invalidate()
            autonomousThoughtTimer = nil
        }
    }

    func setChatterLevel(_ level: String) {
        chatterLevel = AppConfig.normalizeChatterLevel(level)
        scheduleAutonomousThought(isInitial: false)
    }

    func setPackMeta(selfName: String, idleThoughts: [PackIdleThought]?) {
        _ = selfName
        if let t = idleThoughts, !t.isEmpty { packIdleThoughts = t }
    }

    func setFxLevel(_ level: String) {
        fxLevel = AppConfig.normalizeFxLevel(level)
        updateChatHalo()
        if fxLevel == "off" {
            fxHostLayer.sublayers?.forEach { $0.removeFromSuperlayer() }
        }
        syncAmbientFxTimer()
    }

    func setMotionSpeed(_ speed: String) {
        motionSpeedPreset = AppConfig.normalizeMotionSpeed(speed)
        refreshActiveSlotPlaybackRates()
    }

    func setClipSpeedOverrides(_ overrides: [String: Double], packId: String) {
        clipSpeedOverridesPackId = packId
        clipSpeedOverridesMap = overrides
        refreshActiveSlotPlaybackRates()
    }

    func setSignatureClipsOverride(_ clips: [String]?, packId: String) {
        let changed = (signatureClipsPackId != packId || signatureClipsOverride != clips)
        signatureClipsPackId = packId
        signatureClipsOverride = clips
        if changed {
            shuffleBags.removeValue(forKey: "\(self.packId):default_daily")
        }
    }

    private func refreshActiveSlotPlaybackRates() {
        if !slotA.clipName.isEmpty {
            let r = effectivePlaybackRate(for: slotA.clipName)
            slotA.playbackRate = r
            if slotA.player.timeControlStatus == .playing { slotA.player.rate = r }
        }
        if !slotB.clipName.isEmpty {
            let r = effectivePlaybackRate(for: slotB.clipName)
            slotB.playbackRate = r
            if slotB.player.timeControlStatus == .playing { slotB.player.rate = r }
        }
    }

    func setSystemState(_ metrics: SystemMetrics, enabled: Bool, topPillMode: String, manualMood: String) {
        self.systemMetrics = metrics
        self.systemMonitorEnabled = enabled
        self.topPillMode = topPillMode
        self.manualMood = manualMood.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        updateMoodPill()
    }

    // MARK: - Plan 4 Edge-Docking (2s Dwell UI, Pendulum Swing, Carousel Pause)

    enum EdgeHangSwingStyle {
        case dock
        case resnap
        case peek
    }

    func setEdgeDwell(edge: DockedEdge, progress: CGFloat, remainingSec: TimeInterval, edgeClipInset: CGFloat = 0) {
        edgeDwellSide = edge
        edgeDwellProgress = progress
        edgeDwellClipInset = edgeClipInset
        if edge == .none {
            if edgeRailSide == .none {
                edgeGuideTrackLayer.isHidden = true
                dwellChipLabel.isHidden = true
            }
            return
        }
        edgeRailSide = .none
        edgeRailPullProgress = 0
        edgeRailShowPeelHint = false
        edgeGuideTrackLayer.isHidden = false
        dwellChipLabel.isHidden = false
        dwellChipLabel.stringValue = String(format: " 按住贴边 %.1fs ", max(0.0, remainingSec))
        layoutOverlays()
    }

    func setEdgeRailSlide(edge: DockedEdge, pullProgress: CGFloat, showPeelHint: Bool) {
        edgeRailSide = edge
        edgeRailPullProgress = max(0, min(1, pullProgress))
        edgeRailShowPeelHint = showPeelHint
        if edge == .none {
            if edgeDwellSide == .none {
                edgeGuideTrackLayer.isHidden = true
                dwellChipLabel.isHidden = true
            }
            return
        }
        edgeGuideTrackLayer.isHidden = false
        if showPeelHint {
            dwellChipLabel.isHidden = false
            dwellChipLabel.stringValue = (edge == .right) ? " ← 拉出取消贴边 " : " 拉出取消贴边 → "
        } else {
            dwellChipLabel.isHidden = true
        }
        layoutOverlays()
    }

    func setEdgeDocked(_ docked: Bool, edge: DockedEdge, peekingHidden: Bool) {
        let wasDocked = edgeDocked
        edgeDocked = docked
        dockedEdgeSide = docked ? edge : .none
        edgePeekingHidden = docked && peekingHidden

        updateShadowAndPillVisibility()
        updateTaskBadge()
        layoutOverlays()

        if docked && !wasDocked {
            // Stop idle carousel & autonomous thoughts while docked at screen edge
            clearTimers()
            autonomousThoughtTimer?.invalidate()
            autonomousThoughtTimer = nil
            taskEventActive = false
            pendingStateTransition = false
            pendingTaskEvent = nil
            manualPreviewLocked = false
            manualPreviewPaused = false
            manualPreviewClip = ""
            previewActive = false
            if manifest != nil && !isSwitchingPack && !isShowcase {
                let calmClip = resolveBestClip(["idle"], fallbackState: "idle", preferNonIdle: false)
                if !calmClip.isEmpty {
                    playClip(calmClip, loop: true, immediate: false, forceReplay: false, onFinished: nil)
                }
            }
        } else if !docked && wasDocked {
            // Reset any residual pendulum transform/anchor and resume normal idle/work motion
            if let ml = mtkView.layer {
                ml.removeAnimation(forKey: "edgeHangSwing")
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                ml.anchorPoint = CGPoint(x: 0.5, y: 0.5)
                ml.frame = bounds
                CATransaction.commit()
            }
            if autonomousLifeEnabled {
                scheduleAutonomousThought(isInitial: false)
            }
            if manifest != nil && !isSwitchingPack && !isShowcase {
                resumeCurrentState(immediate: false)
            }
        }
        syncSleepEnergyThrottle()
    }

    /// Plays Plan 4 ("挂边摇摆吊坠") damped physical pendulum swing around the screen-edge anchor
    /// on `mtkView.layer` only, keeping status badges upright and crisp at the bezel.
    func playEdgeHangSwing(edge: DockedEdge, style: EdgeHangSwingStyle) {
        guard edge != .none, let targetLayer = mtkView.layer else { return }
        targetLayer.removeAnimation(forKey: "edgeHangSwing")

        let oldBounds = targetLayer.bounds
        let newAnchor = (edge == .right) ? CGPoint(x: 0.90, y: 0.75) : CGPoint(x: 0.10, y: 0.75)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targetLayer.anchorPoint = newAnchor
        targetLayer.position = CGPoint(
            x: oldBounds.width * newAnchor.x,
            y: oldBounds.height * newAnchor.y
        )
        CATransaction.commit()

        // CSS positive rotate is clockwise; AppKit Y-up Z-rotation clockwise is negative radians.
        let sign: Double = (edge == .right) ? -1.0 : 1.0
        let deg2rad = Double.pi / 180.0
        let anim = CAKeyframeAnimation(keyPath: "transform.rotation.z")

        switch style {
        case .dock:
            anim.values = [0.0, 15.0, -9.0, 4.5, -2.0, 0.0].map { $0 * sign * deg2rad }
            anim.keyTimes = [0.0, 0.24, 0.48, 0.68, 0.84, 1.0]
            anim.duration = 0.95
        case .resnap:
            anim.values = [0.0, 8.5, -4.0, 1.8, 0.0].map { $0 * sign * deg2rad }
            anim.keyTimes = [0.0, 0.30, 0.58, 0.82, 1.0]
            anim.duration = 0.62
        case .peek:
            anim.values = [0.0, -5.5, 2.2, 0.0].map { $0 * sign * deg2rad }
            anim.keyTimes = [0.0, 0.36, 0.72, 1.0]
            anim.duration = 0.38
        }

        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.timingFunctions = Array(repeating: ease, count: max(1, (anim.values?.count ?? 2) - 1))
        anim.isRemovedOnCompletion = true
        targetLayer.add(anim, forKey: "edgeHangSwing")
    }

    func setTasksState(active: [ActiveSessionInfo], pendingApprovals: Int = 0, completed: [CompletedTaskInfo]) {
        let prevActiveCount = activeTasks.count
        var newlyCompleted: [CompletedTaskInfo] = []
        for item in completed {
            let key = "\(item.conversationId):\(item.completedAt ?? "")"
            if !seenCompletedIds.contains(key) {
                seenCompletedIds.insert(key)
                if tasksHydrated { newlyCompleted.append(item) }
            }
        }
        if completed.isEmpty { seenCompletedIds.removeAll() }
        tasksHydrated = true

        activeTasks = active
        pendingApprovalCount = max(0, pendingApprovals)
        completedTasks = completed
        updateTaskBadge()

        // While docked at edge, keep status badge live-updated but do NOT rotate/switch character clips.
        if edgeDocked {
            return
        }

        let hasSuccess = newlyCompleted.contains { $0.status != "error" }
        if hasSuccess {
            let eventKind = activeTasks.isEmpty ? "all_done" : "subtask_done"
            if pendingTaskEvent != "all_done" || eventKind == "all_done" {
                pendingTaskEvent = eventKind
            }
            requestSmoothTransition()
        } else if (prevActiveCount >= 2) != (activeTasks.count >= 2) {
            if (currentState == .working || currentState == .thinking) && currentBehavior == .none && !isSwitchingPack && !isShowcase && !taskEventActive {
                let nextPhase = resolveWorkPhase(currentState)
                if !nextPhase.isEmpty && nextPhase != workPhase {
                    requestSmoothTransition()
                }
            }
        }
    }

    func setWorkMotionsOverride(_ clips: [String]?, packId: String, announce: Bool) {
        let changed = (workMotionsPackId != packId || workMotionsOverride != clips)
        workMotionsPackId = packId
        workMotionsOverride = clips
        if changed {
            shuffleBags.removeValue(forKey: "\(self.packId):phase_working")
            phaseSeqCursors.removeValue(forKey: "\(self.packId):phase_working")
            if effectiveMotionPolicy().busyFollowWork {
                shuffleBags.removeValue(forKey: "\(self.packId):phase_busy")
                phaseSeqCursors.removeValue(forKey: "\(self.packId):phase_busy")
            }
        }

        if announce && (packId.isEmpty || packId == self.packId) {
            let total = max(manifest?.motionCatalog?.count ?? 0, clips?.count ?? 0)
            if let list = clips, !list.isEmpty {
                flashChip(list.count == 1 ? "⚡ 任务中常驻 1 动作" : "⚡ 任务中自选（\(list.count)/\(total)）")
            } else {
                flashChip("✨ 任务中已恢复默认")
            }
        }
        if changed && (packId.isEmpty || packId == self.packId) && !isSwitchingPack && !isShowcase && !edgeDocked && !manualPreviewLocked {
            let activePhase = resolveWorkPhase(currentState)
            if activePhase == "working" || workPhase == "working" || workPhase == "thinking" || (effectiveMotionPolicy().busyFollowWork && (activePhase == "busy" || workPhase == "busy")) {
                workPhaseIdx = 0
                requestSmoothTransition()
            }
        }
    }

    func setBusyMotionsOverride(_ clips: [String]?, packId: String, announce: Bool) {
        let changed = (busyMotionsPackId != packId || busyMotionsOverride != clips)
        busyMotionsPackId = packId
        busyMotionsOverride = clips
        if changed {
            shuffleBags.removeValue(forKey: "\(self.packId):phase_busy")
            phaseSeqCursors.removeValue(forKey: "\(self.packId):phase_busy")
        }

        if announce && (packId.isEmpty || packId == self.packId) {
            let total = max(manifest?.motionCatalog?.count ?? 0, clips?.count ?? 0)
            if let list = clips, !list.isEmpty {
                flashChip(list.count == 1 ? "🔥 繁忙常驻 1 动作" : "🔥 繁忙自选（\(list.count)/\(total)）")
            } else {
                flashChip("✨ 繁忙已恢复默认")
            }
        }
        if changed && (packId.isEmpty || packId == self.packId) && !isSwitchingPack && !isShowcase && !edgeDocked && !manualPreviewLocked {
            let activePhase = resolveWorkPhase(currentState)
            if activePhase == "busy" || workPhase == "busy" {
                workPhaseIdx = 0
                requestSmoothTransition()
            }
        }
    }

    func setIdleMotionConfig(_ config: PackIdleMotionConfig, packId: String, announce: Bool) {
        let prevClips = idleMotionConfig.clips ?? []
        let prevMode = idleMotionConfig.normalizedMode
        let prevPin = idleMotionConfig.pin ?? ""

        idleMotionPackId = packId
        idleMotionConfig = config

        let nextMode = config.normalizedMode
        let nextClips = config.clips ?? []
        let nextPin = config.pin ?? ""
        let changed = (prevMode != nextMode || prevPin != nextPin || prevClips != nextClips)

        var addedClip = ""
        if nextMode == "carousel" && !nextClips.isEmpty {
            if let added = nextClips.first(where: { !prevClips.contains($0) }) {
                addedClip = added
            }
        }
        if changed {
            shuffleBags.removeValue(forKey: "\(self.packId):carousel")
            shuffleBags.removeValue(forKey: "\(self.packId):idle")
            phaseSeqCursors.removeValue(forKey: "\(self.packId):idle")
        }

        if announce && (packId.isEmpty || packId == self.packId) {
            let catalog = manifest?.motionCatalog ?? []
            let labelFor: (String) -> String = { id in catalog.first(where: { $0.id == id })?.name ?? id }
            if nextMode == "pinned", !nextPin.isEmpty {
                flashChip("📌 常驻：\(labelFor(nextPin))")
            } else if nextMode == "carousel", !nextClips.isEmpty {
                if nextClips.count == 1 {
                    flashChip("📌 常驻：\(labelFor(nextClips[0]))")
                } else {
                    flashChip("🔁 待机自选（\(nextClips.count)/\(max(nextClips.count, catalog.count))）")
                }
            } else {
                flashChip("✨ 待机已恢复默认")
            }
        }

        if (changed || announce) && (packId.isEmpty || packId == self.packId) && !isSwitchingPack && !isShowcase && !taskEventActive && !manualPreviewLocked {
            if currentState == .idle && currentBehavior == .none {
                previewActive = false
                playIdleFromConfig(immediate: false, preferredFirst: addedClip)
            } else if announce {
                let preview = (nextMode == "pinned" && !nextPin.isEmpty) ? nextPin : (!addedClip.isEmpty ? addedClip : (nextClips.first ?? "idle"))
                if videosMap[preview] != nil {
                    playMotionClip(preview, label: nil)
                }
            }
        }
    }

    func setMotionPolicy(_ policy: PackMotionPolicy, packId: String, announce: Bool) {
        let changed = (motionPolicyPackId != packId || motionPolicy != policy)
        motionPolicyPackId = packId
        motionPolicy = policy
        if changed {
            let prefix = "\(self.packId):"
            shuffleBags = shuffleBags.filter { !$0.key.hasPrefix(prefix) }
            phaseSeqCursors = phaseSeqCursors.filter { !$0.key.hasPrefix(prefix) }
        }
        if announce && changed && (packId.isEmpty || packId == self.packId) {
            flashChip("🎛️ 动作播放策略已更新")
        }
        if changed && (packId.isEmpty || packId == self.packId) && !isSwitchingPack && !isShowcase && !edgeDocked && !manualPreviewLocked {
            if currentState == .idle || currentState == .working || currentState == .thinking {
                requestSmoothTransition()
            }
        }
    }

    func playMotionClip(_ clip: String, label: String?) {
        let target = resolveBestClip([clip], fallbackState: clip, preferNonIdle: clip != "idle")
        guard !target.isEmpty else { return }
        // Immediately preempt any in-flight timers, smooth-transition deferral, or task events
        // so clicking animations always responds right away without waiting for the previous clip.
        clearTimers()
        wakeFromSleepThrottle(resumeActivePlayback: false)
        manualPreviewLocked = false
        manualPreviewPaused = false
        manualPreviewClip = ""
        taskEventActive = false
        pendingStateTransition = false
        pendingTaskEvent = nil
        if let lbl = label, !lbl.isEmpty { flashChip("🎬 \(lbl)") }
        previewActive = !isShowcase
        playClip(target, loop: isShowcase, immediate: false, forceReplay: true, fadeDuration: 0.10) { [weak self] in
            guard let self = self else { return }
            self.previewActive = false
            if !self.isShowcase {
                self.executePendingOrResumeState()
            }
        }
    }

    /// Synced Settings-panel preview: immediately interrupts/pauses the current desktop motion
    /// and loops the selected clip until paused or exited.
    func playMotionPreview(_ clip: String, label: String?) {
        let target = resolveBestClip([clip], fallbackState: clip, preferNonIdle: clip != "idle")
        guard !target.isEmpty else { return }
        clearTimers()
        wakeFromSleepThrottle(resumeActivePlayback: false)
        // Immediately stop any active desktop playback before switching into the selected clip.
        slotA.player.pause()
        slotB.player.pause()
        taskEventActive = false
        pendingStateTransition = false
        pendingTaskEvent = nil
        previewActive = true
        manualPreviewLocked = true
        manualPreviewPaused = false
        manualPreviewClip = target
        if let lbl = label, !lbl.isEmpty { flashChip("▶ 预览：\(lbl)") }
        playClip(target, loop: true, immediate: false, forceReplay: true, fadeDuration: 0.08, onFinished: nil)
    }

    func pauseMotionPreview(label: String?) {
        clearTimers()
        manualPreviewLocked = true
        manualPreviewPaused = true
        previewActive = true
        // If we are still waiting for the very first frame of a newly requested preview clip,
        // let draw(in:) pull frame 0 and pause right after so we never freeze on the old/blank frame.
        if !fadeWaitingForFrame {
            slotA.player.pause()
            slotB.player.pause()
        }
        if let lbl = label, !lbl.isEmpty {
            flashChip("⏸ 已暂停：\(lbl)")
        } else {
            flashChip("⏸ 已暂停预览")
        }
    }

    func resumeMotionPreview(clip: String?, label: String?) {
        let requested = (clip ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !requested.isEmpty {
            let target = resolveBestClip([requested], fallbackState: requested, preferNonIdle: requested != "idle")
            if !target.isEmpty && (!manualPreviewLocked || manualPreviewClip != target || activeOrPendingSlotInfo() == nil) {
                playMotionPreview(target, label: label)
                return
            }
        }
        guard let (slot, _) = activeOrPendingSlotInfo() else {
            if !manualPreviewClip.isEmpty {
                playMotionPreview(manualPreviewClip, label: label)
            }
            return
        }
        clearTimers()
        wakeFromSleepThrottle(resumeActivePlayback: false)
        manualPreviewLocked = true
        manualPreviewPaused = false
        previewActive = true
        slot.loop = true
        slot.onCycleFinished = nil
        if !isRenderPausedByVisibility {
            slot.player.rate = slot.playbackRate
        }
        if let lbl = label, !lbl.isEmpty {
            flashChip("▶ 预览：\(lbl)")
        }
    }

    func stopMotionPreview(announce: Bool) {
        guard manualPreviewLocked || manualPreviewPaused || previewActive else { return }
        manualPreviewLocked = false
        manualPreviewPaused = false
        manualPreviewClip = ""
        previewActive = false
        if announce {
            flashChip("✨ 已恢复自动播放")
        }
        executePendingOrResumeState()
    }

    func cycleNextDailyScene() {
        triggerAutonomousThought(isManual: true)
        scheduleAutonomousThought(isInitial: false)
    }

    // MARK: - Hover, Mood Pill, Task Badge & Flash Chip

    private func setHover(_ hovering: Bool) {
        isHovering = hovering
        hoverAnimSeq &+= 1
        let seq = hoverAnimSeq
        updateMoodPill()
        syncSleepEnergyThrottle()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            if hovering {
                hoverDock.isHidden = false
                hoverDock.animator().alphaValue = 1.0
            } else {
                hoverDock.animator().alphaValue = 0.0
            }
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, self.hoverAnimSeq == seq, !self.isHovering else { return }
                self.hoverDock.isHidden = true
            }
        }
    }

    private func updateShadowAndPillVisibility() {
        let airborne = stageAirborneOverride || isDragging || currentBehavior == .dragged || currentBehavior == .falling || currentBehavior == .peekLeft || currentBehavior == .peekRight
        shadowLayer.opacity = airborne ? 0.0 : 1.0
        updateMoodPill()
    }

    private func updateMoodPill() {
        let wasHidden = moodPillBtn.isHidden
        let moodRaw = systemMetrics.mood.lowercased()
        if topPillMode == "hidden" || manualMood == "off" || moodRaw == "off" {
            moodPillBtn.isHidden = true
            if !wasHidden { layoutOverlays() }
            return
        }
        let hasManual = !manualMood.isEmpty && Self.moodCatalog[manualMood] != nil
        if !hasManual && !systemMonitorEnabled {
            moodPillBtn.isHidden = true
            if !wasHidden { layoutOverlays() }
            return
        }
        let effectiveMood = hasManual ? manualMood : (moodRaw.isEmpty ? "normal" : moodRaw)
        let isAbnormalOrManual = hasManual || (effectiveMood != "normal" && effectiveMood != "off")
        let allowed = (topPillMode == "hover") ? (isHovering || isAbnormalOrManual) : isAbnormalOrManual
        let show = allowed && !isDragging && currentBehavior != .peekLeft && currentBehavior != .peekRight
        guard show else {
            moodPillBtn.isHidden = true
            if !wasHidden { layoutOverlays() }
            return
        }

        var label = "💻 \(systemMetrics.cpuPercent)% · 内存 \(systemMetrics.memoryPercent)%"
        var bg = NSColor(calibratedRed: 0.10, green: 0.08, blue: 0.20, alpha: 0.84)
        var border = NSColor(calibratedRed: 0.85, green: 0.71, blue: 1.0, alpha: 0.36)

        if let info = Self.moodCatalog[effectiveMood] {
            label = info.label
            bg = info.bg
            border = info.border
        } else if effectiveMood == "overheat" {
            label = "🔥 CPU \(systemMetrics.cpuPercent)% · 发烫"
            bg = NSColor(calibratedRed: 0.58, green: 0.20, blue: 0.09, alpha: 0.86)
            border = NSColor(calibratedRed: 0.98, green: 0.57, blue: 0.24, alpha: 0.62)
        } else if effectiveMood == "mem_stress" {
            label = "🧠 内存 \(systemMetrics.memoryPercent)% 偏高"
            bg = NSColor(calibratedRed: 0.58, green: 0.20, blue: 0.09, alpha: 0.86)
            border = NSColor(calibratedRed: 0.98, green: 0.57, blue: 0.24, alpha: 0.62)
        } else if effectiveMood == "low_battery" {
            label = "🪫 电量 \(systemMetrics.batteryPercent)%"
            bg = NSColor(calibratedRed: 0.58, green: 0.20, blue: 0.09, alpha: 0.86)
            border = NSColor(calibratedRed: 0.98, green: 0.57, blue: 0.24, alpha: 0.62)
        } else if effectiveMood == "charging" {
            label = "⚡ 充电中 \(systemMetrics.batteryPercent)%"
            bg = NSColor(calibratedRed: 0.04, green: 0.35, blue: 0.28, alpha: 0.84)
            border = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.55)
        } else if effectiveMood == "offline" {
            label = "📡 网络已断开"
            bg = NSColor(calibratedRed: 0.58, green: 0.20, blue: 0.09, alpha: 0.86)
            border = NSColor(calibratedRed: 0.98, green: 0.57, blue: 0.24, alpha: 0.62)
        } else if effectiveMood == "wellness" {
            label = "☕ 已专注 \(max(30, systemMetrics.activeMinutes))m"
        }

        setStyledTitle(moodPillBtn, label, fontSize: 10.5)
        moodPillBtn.layer?.backgroundColor = bg.cgColor
        moodPillBtn.layer?.borderColor = border.cgColor
        moodPillBtn.isHidden = false
        layoutOverlays()
    }

    private func updateTaskBadge() {
        taskBadgeBtn.alphaValue = 1.0

        let runningTasks = activeTasks.filter { $0.status != "approval" }
        let approvalTasks = activeTasks.filter { $0.status == "approval" }
        let runningCount = runningTasks.count
        let approvalCount = max(approvalTasks.count, pendingApprovalCount)
        let successDoneCount = completedTasks.filter { $0.status != "error" }.count
        let errorDoneCount = completedTasks.filter { $0.status == "error" }.count
        let doneCount = completedTasks.count
        let compactEdge = edgeDocked && edgePeekingHidden

        if runningCount == 0 && approvalCount == 0 && doneCount == 0 {
            if currentState == .thinking {
                setStyledTitle(taskBadgeBtn, "…", fontSize: 10.5)
                taskBadgeBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.22, green: 0.16, blue: 0.44, alpha: 0.86).cgColor
                taskBadgeBtn.toolTip = "思考中…"
                taskBadgeBtn.isHidden = false
                layoutOverlays()
            } else {
                taskBadgeBtn.toolTip = nil
                taskBadgeBtn.isHidden = true
            }
            return
        }

        // Strict display order: 进行中 (⚡) · 审批中 (🛡️) · 未读完成 (✓) / 出错 (⚠️)
        // Retention policy:
        // - 进行中 & 审批中: persistent until resolved (never fade out)
        // - 未读已完成/出错: persistent until viewed/archived in IDE (Antigravity annotations)
        //   or manually acknowledged by clicking the task badge
        if runningCount == 0 && approvalCount == 0 {
            let txt: String
            if errorDoneCount > 0 && successDoneCount == 0 {
                txt = compactEdge
                    ? "⚠️\(errorDoneCount)"
                    : (errorDoneCount > 1 ? "⚠️ \(errorDoneCount)项出错" : "⚠️ 任务出错")
                taskBadgeBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.56, green: 0.12, blue: 0.16, alpha: 0.90).cgColor
                taskBadgeBtn.layer?.borderColor = NSColor(calibratedRed: 0.97, green: 0.44, blue: 0.44, alpha: 0.70).cgColor
            } else if errorDoneCount > 0 && successDoneCount > 0 {
                txt = "✓\(successDoneCount) · ⚠️\(errorDoneCount)"
                taskBadgeBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.57, green: 0.25, blue: 0.05, alpha: 0.90).cgColor
                taskBadgeBtn.layer?.borderColor = NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.14, alpha: 0.68).cgColor
            } else {
                txt = compactEdge
                    ? "✓\(successDoneCount)"
                    : "✓ \(successDoneCount)项未读"
                taskBadgeBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.38, blue: 0.28, alpha: 0.88).cgColor
                taskBadgeBtn.layer?.borderColor = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.58).cgColor
            }
            setStyledTitle(taskBadgeBtn, txt, fontSize: 10.5)
        } else if runningCount == 0 && doneCount == 0 {
            let txt = compactEdge ? "🛡️\(approvalCount)" : "🛡️ \(approvalCount)项待审批"
            setStyledTitle(taskBadgeBtn, txt, fontSize: 10.5)
            taskBadgeBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.57, green: 0.25, blue: 0.05, alpha: 0.92).cgColor
            taskBadgeBtn.layer?.borderColor = NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.14, alpha: 0.75).cgColor
        } else {
            var parts: [String] = []
            if runningCount > 0 { parts.append("⚡\(runningCount)") }
            if approvalCount > 0 { parts.append("🛡️\(approvalCount)") }
            if successDoneCount > 0 { parts.append("✓\(successDoneCount)") }
            if errorDoneCount > 0 { parts.append("⚠️\(errorDoneCount)") }
            let txt = parts.joined(separator: " · ")
            setStyledTitle(taskBadgeBtn, txt, fontSize: 10.5)
            if approvalCount > 0 {
                taskBadgeBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.57, green: 0.25, blue: 0.05, alpha: 0.92).cgColor
                taskBadgeBtn.layer?.borderColor = NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.14, alpha: 0.75).cgColor
            } else {
                taskBadgeBtn.layer?.backgroundColor = NSColor(calibratedRed: 0.30, green: 0.16, blue: 0.52, alpha: 0.88).cgColor
                taskBadgeBtn.layer?.borderColor = NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.55).cgColor
            }
        }

        // Detailed hover tooltip: pending approvals first (never silently dropped), then running, then unread completed
        var tipLines: [String] = ["进行中 \(runningCount) · 审批中 \(approvalCount) · 未读完成 \(doneCount)"]

        let maxApprovalsShown = 6
        let shownApprovals = Array(approvalTasks.prefix(maxApprovalsShown))
        for s in shownApprovals {
            tipLines.append("🛡️ \(formatApprovalTooltipLabel(s))")
        }
        let remainingApprovals = approvalCount - shownApprovals.count
        if remainingApprovals > 0 {
            if shownApprovals.isEmpty {
                tipLines.append("🛡️ 等待审批（共 \(approvalCount) 项）")
            } else {
                tipLines.append("🛡️ …及其他 \(remainingApprovals) 项")
            }
        }

        let maxRunningShown = 4
        let shownRunning = Array(runningTasks.prefix(maxRunningShown))
        for s in shownRunning {
            let input = cleanTooltipText(s.lastUserInput)
            let tool = cleanTooltipText(s.lastTool)
            let raw = !input.isEmpty ? input : (!tool.isEmpty ? tool : "处理中")
            tipLines.append("⚡ \(truncateTooltipText(raw, maxLength: 36))")
        }
        let remainingRunning = runningCount - shownRunning.count
        if remainingRunning > 0 {
            tipLines.append("⚡ …及其他 \(remainingRunning) 项")
        }

        let maxCompletedShown = 6
        let shownCompleted = Array(completedTasks.suffix(maxCompletedShown).reversed())
        for d in shownCompleted {
            let icon = d.status == "error" ? "⚠️" : "✓"
            let summary = cleanTooltipText(d.summary)
            let raw = summary.isEmpty ? (d.status == "error" ? "任务出错" : "已完成") : summary
            tipLines.append("\(icon) \(truncateTooltipText(raw, maxLength: 36))")
        }
        let remainingCompleted = doneCount - shownCompleted.count
        if remainingCompleted > 0 {
            tipLines.append("…及其他 \(remainingCompleted) 项")
        }
        if doneCount > 0 {
            tipLines.append("点击胶囊标为已读")
        }

        taskBadgeBtn.toolTip = tipLines.joined(separator: "\n")

        taskBadgeBtn.isHidden = false
        layoutOverlays()
    }

    private func cleanTooltipText(_ text: String?) -> String {
        guard let text else { return "" }
        return text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func truncateTooltipText(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    private func formatApprovalTooltipLabel(_ session: ActiveSessionInfo) -> String {
        let title = cleanTooltipText(session.lastUserInput)
        let summary = cleanTooltipText(session.approvalSummary)
        let tool = cleanTooltipText(session.lastTool)

        if !title.isEmpty && !summary.isEmpty {
            if title.caseInsensitiveCompare(summary) == .orderedSame {
                return truncateTooltipText(summary, maxLength: 42)
            }
            return "\(truncateTooltipText(title, maxLength: 18)) · \(truncateTooltipText(summary, maxLength: 24))"
        }
        if !summary.isEmpty {
            return truncateTooltipText(summary, maxLength: 42)
        }
        if !title.isEmpty && !tool.isEmpty {
            return "\(truncateTooltipText(title, maxLength: 18)) · \(truncateTooltipText(tool, maxLength: 24))"
        }
        if !title.isEmpty {
            return truncateTooltipText(title, maxLength: 42)
        }
        if !tool.isEmpty {
            return truncateTooltipText(tool, maxLength: 42)
        }
        return "等待审批"
    }

    private func flashChip(_ text: String) {
        flashChipLabel.stringValue = "  \(text)  "
        flashChipLabel.isHidden = false
        flashChipLabel.alphaValue = 0.95
        layoutOverlays()
        flashHideTimer?.invalidate()
        flashHideTimer = Timer.scheduledTimer(withTimeInterval: 2.4, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.25
                    self.flashChipLabel.animator().alphaValue = 0.0
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in self?.flashChipLabel.isHidden = true }
                })
            }
        }
    }

    // MARK: - CoreAnimation Cinema Bokeh & Hairline Ripple FX (Zero CPU Polling!)

    private func updateChatHalo() {
        chatHaloLayer.removeAllAnimations()
        if fxLevel == "off" || chatModePhase == .off {
            chatHaloLayer.opacity = 0
            return
        }
        let col: NSColor
        switch chatModePhase {
        case .listening: col = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 0.65)
        case .thinking:  col = NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.62)
        case .speaking:  col = NSColor(calibratedRed: 0.96, green: 0.45, blue: 0.71, alpha: 0.65)
        case .paused:    col = NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.14, alpha: 0.50)
        case .off:       col = .clear
        }
        chatHaloLayer.strokeColor = col.cgColor
        chatHaloLayer.opacity = 0.9

        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.45
        pulse.toValue = 0.95
        pulse.duration = 1.1
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        chatHaloLayer.add(pulse, forKey: "breath")
    }

    private func characterFxColors() -> [NSColor] {
        switch packId {
        case "dafeiyu":
            return [NSColor(calibratedRed: 0.73, green: 0.90, blue: 0.99, alpha: 0.85), NSColor(calibratedRed: 0.88, green: 0.95, blue: 1.0, alpha: 0.80)]
        case "qwen-chan":
            return [NSColor(calibratedRed: 0.58, green: 0.77, blue: 0.99, alpha: 0.82), NSColor(calibratedRed: 0.99, green: 0.90, blue: 0.54, alpha: 0.78)]
        case "gemini-violet", "gemini-chan":
            return [NSColor(calibratedRed: 0.85, green: 0.71, blue: 1.0, alpha: 0.85), NSColor(calibratedRed: 0.98, green: 0.66, blue: 0.83, alpha: 0.75)]
        case "grok-chan":
            return [NSColor(calibratedRed: 0.98, green: 0.75, blue: 0.14, alpha: 0.80), NSColor(calibratedRed: 0.96, green: 0.25, blue: 0.37, alpha: 0.72)]
        default:
            return [NSColor(calibratedRed: 0.99, green: 0.90, blue: 0.54, alpha: 0.85), NSColor(calibratedRed: 0.85, green: 0.71, blue: 1.0, alpha: 0.75)]
        }
    }

    func triggerBurstEffect(_ kind: String, at point: NSPoint? = nil) {
        guard fxLevel != "off" else { return }
        fxActiveUntil = max(fxActiveUntil, CACurrentMediaTime() + 1.0)
        wakeFromSleepThrottle(resumeActivePlayback: true)
        let origin = point ?? NSPoint(x: bounds.midX, y: bounds.height * 0.62)
        let palette = characterFxColors()

        // Hairline expanding ripple ring
        let ring = CAShapeLayer()
        let ringColor: NSColor = (kind == "poke" || kind == "jealous")
            ? NSColor(calibratedRed: 0.98, green: 0.44, blue: 0.52, alpha: 0.75)
            : palette[0]
        ring.fillColor = NSColor.clear.cgColor
        ring.strokeColor = ringColor.cgColor
        ring.lineWidth = 1.3
        ring.frame = CGRect(x: origin.x - 1, y: origin.y - 1, width: 2, height: 2)
        ring.path = CGPath(ellipseIn: CGRect(x: -16, y: -16, width: 32, height: 32), transform: nil)
        fxHostLayer.addSublayer(ring)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.25
        scaleAnim.toValue = 1.65
        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = 0.75
        fadeAnim.toValue = 0.0
        let grp = CAAnimationGroup()
        grp.animations = [scaleAnim, fadeAnim]
        grp.duration = 0.58
        grp.timingFunction = CAMediaTimingFunction(name: .easeOut)
        grp.fillMode = .forwards
        grp.isRemovedOnCompletion = false
        ring.add(grp, forKey: "ripple")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.62) { ring.removeFromSuperlayer() }

        // Soft outer-halo bokeh orbs (4-5 subtle drifting orbs)
        let count = (kind == "poke" || kind == "jealous") ? 3 : 5
        for i in 0..<count {
            let side: CGFloat = (i % 2 == 0) ? -1 : 1
            let sx = origin.x + side * CGFloat.random(in: 14...32)
            let sy = origin.y + CGFloat.random(in: -10...14)
            let rad = CGFloat.random(in: 3.5...6.0)
            spawnBokehOrb(at: CGPoint(x: sx, y: sy), radius: rad, dx: side * CGFloat.random(in: 6...16), dy: CGFloat.random(in: 20...38), duration: Double.random(in: 0.65...0.95), color: palette[i % palette.count])
        }
    }

    private func spawnBokehOrb(at pos: CGPoint, radius: CGFloat, dx: CGFloat, dy: CGFloat, duration: Double, color: NSColor) {
        let dot = CALayer()
        dot.frame = CGRect(x: pos.x - radius, y: pos.y - radius, width: radius * 2, height: radius * 2)
        dot.cornerRadius = radius
        dot.backgroundColor = color.cgColor
        dot.shadowColor = color.cgColor
        dot.shadowRadius = radius * 1.4
        dot.shadowOpacity = 0.85
        dot.shadowOffset = .zero
        fxHostLayer.addSublayer(dot)

        let move = CABasicAnimation(keyPath: "position")
        move.fromValue = dot.position
        move.toValue = CGPoint(x: dot.position.x + dx, y: dot.position.y + dy)
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0.0, 0.75, 0.0]
        fade.keyTimes = [0.0, 0.22, 1.0]
        let grp = CAAnimationGroup()
        grp.animations = [move, fade]
        grp.duration = duration
        grp.timingFunction = CAMediaTimingFunction(name: .easeOut)
        grp.fillMode = .forwards
        grp.isRemovedOnCompletion = false
        dot.add(grp, forKey: "bokeh")
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { dot.removeFromSuperlayer() }
    }

    private func syncAmbientFxTimer() {
        ambientFxTimer?.invalidate()
        ambientFxTimer = nil
        guard fxLevel == "ambient", !isRenderPausedByVisibility else { return }
        ambientFxTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.fxLevel == "ambient", !self.isDragging, self.currentBehavior == .none, self.currentState != .sleeping else { return }
                let w = self.bounds.width
                let h = self.bounds.height
                guard w > 40, h > 40 else { return }
                let onRight = Bool.random()
                let x = onRight ? w * CGFloat.random(in: 0.78...0.90) : w * CGFloat.random(in: 0.10...0.22)
                let y = h * CGFloat.random(in: 0.28...0.68)
                let palette = self.characterFxColors()
                self.spawnBokehOrb(at: CGPoint(x: x, y: y), radius: CGFloat.random(in: 2.6...4.2), dx: CGFloat.random(in: -4...4), dy: CGFloat.random(in: 18...32), duration: Double.random(in: 2.2...3.0), color: palette.randomElement() ?? palette[0])
            }
        }
    }

    // MARK: - Autonomous Idle Thoughts

    private func scheduleAutonomousThought(isInitial: Bool) {
        autonomousThoughtTimer?.invalidate()
        autonomousThoughtTimer = nil
        guard autonomousLifeEnabled, !isRenderPausedByVisibility else { return }
        let range: ClosedRange<Double>
        switch chatterLevel {
        case "quiet": range = isInitial ? 24.0...38.0 : 55.0...80.0
        case "lively": range = isInitial ? 6.0...11.0 : 14.0...24.0
        default: range = isInitial ? 12.0...18.0 : 26.0...42.0
        }
        autonomousThoughtTimer = Timer.scheduledTimer(withTimeInterval: Double.random(in: range), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.autonomousLifeEnabled && self.currentState == .idle && self.currentBehavior == .none && !self.isDragging && !self.speechActive && !self.isShowcase && self.chatModePhase == .off && self.systemMetrics.mood != "meeting" {
                    self.triggerAutonomousThought(isManual: false)
                }
                self.scheduleAutonomousThought(isInitial: false)
            }
        }
    }

    private func triggerAutonomousThought(isManual: Bool) {
        let pool = packIdleThoughts.filter { !$0.text.isEmpty }
        guard !pool.isEmpty else { return }
        let candidates = pool.filter { $0.text != lastThoughtText }
        let chosen = (candidates.isEmpty ? pool : candidates).randomElement() ?? pool[0]
        lastThoughtText = chosen.text
        onAutonomousThought?(chosen.icon, chosen.text, isManual ? 5200 : 5400)
        if isManual { triggerBurstEffect("sparkle") }
    }

    // MARK: - Shuffle-Bag & 6-Phase Work Director

    private func effectiveIdleMotion() -> (mode: String, pin: String, clips: [String]) {
        if !idleMotionPackId.isEmpty && idleMotionPackId != packId {
            return ("default", "", [])
        }
        let mode = idleMotionConfig.normalizedMode
        if mode == "pinned", let pin = idleMotionConfig.pin, videosMap[pin] != nil {
            return ("pinned", pin, [])
        }
        if mode == "carousel", let clips = idleMotionConfig.clips {
            let valid = clips.filter { videosMap[$0] != nil }
            if !valid.isEmpty { return ("carousel", "", valid) }
        }
        return ("default", "", [])
    }

    private func fisherYatesShuffle(_ items: [String], avoidFirst: String) -> [String] {
        var arr = items
        if arr.count > 1 {
            for i in stride(from: arr.count - 1, through: 1, by: -1) {
                let j = Int.random(in: 0...i)
                arr.swapAt(i, j)
            }
            if !avoidFirst.isEmpty && arr[0] == avoidFirst {
                let swapIdx = Int.random(in: 1..<arr.count)
                arr.swapAt(0, swapIdx)
            }
        }
        return arr
    }

    private func drawFromShuffleBag(bagKey: String, rawPool: [String], preferredFirst: String = "") -> String {
        var unique: [String] = []
        var seen = Set<String>()
        for c in rawPool where videosMap[c] != nil && !seen.contains(c) {
            seen.insert(c)
            unique.append(c)
        }
        guard !unique.isEmpty else { return "" }
        if unique.count == 1 { return unique[0] }

        let fullKey = "\(packId):\(bagKey)"
        let sig = unique.sorted().joined(separator: "|")
        var bag = shuffleBags[fullKey]
        if bag == nil || bag?.sig != sig {
            let prevLast = bag?.lastPlayed ?? ""
            bag = ShuffleBagState(sig: sig, queue: fisherYatesShuffle(unique, avoidFirst: prevLast), lastPlayed: prevLast)
        }
        var current = bag!

        if !preferredFirst.isEmpty && seen.contains(preferredFirst) {
            if let pos = current.queue.firstIndex(of: preferredFirst) {
                current.queue.remove(at: pos)
            } else {
                current.queue = fisherYatesShuffle(unique.filter { $0 != preferredFirst }, avoidFirst: preferredFirst)
            }
            current.lastPlayed = preferredFirst
            shuffleBags[fullKey] = current
            return preferredFirst
        }

        if current.queue.isEmpty {
            current.queue = fisherYatesShuffle(unique, avoidFirst: current.lastPlayed)
        }
        let picked = current.queue.removeFirst()
        current.lastPlayed = picked
        shuffleBags[fullKey] = current
        return picked
    }

    private func defaultDailyPool() -> [String] {
        if (signatureClipsPackId.isEmpty || signatureClipsPackId == packId), let custom = signatureClipsOverride {
            let valid = custom.filter { videosMap[$0] != nil }
            if !valid.isEmpty { return valid }
        }
        let raw = (manifest?.dailyIdlePool ?? []).filter { videosMap[$0] != nil }
        if !raw.isEmpty { return raw }
        let catalogAll = (manifest?.motionCatalog ?? []).map { $0.id }.filter { videosMap[$0] != nil }
        if !catalogAll.isEmpty { return catalogAll }
        return videosMap.keys.sorted()
    }

    private func customWorkClips() -> [String] {
        guard workMotionsPackId.isEmpty || workMotionsPackId == packId,
              let custom = workMotionsOverride else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        for c in custom where videosMap[c] != nil && !seen.contains(c) {
            seen.insert(c)
            out.append(c)
        }
        return out
    }

    private func customBusyClips() -> [String] {
        guard busyMotionsPackId.isEmpty || busyMotionsPackId == packId,
              let custom = busyMotionsOverride else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        for c in custom where videosMap[c] != nil && !seen.contains(c) {
            seen.insert(c)
            out.append(c)
        }
        return out
    }

    private func effectiveMotionPolicy() -> PackMotionPolicy {
        if !motionPolicyPackId.isEmpty && motionPolicyPackId != packId {
            return .default
        }
        return motionPolicy
    }

    private func orderAndPace(for phase: String) -> (order: String, pace: String) {
        let pol = effectiveMotionPolicy()
        switch phase {
        case "idle":
            return (pol.idleOrder, pol.idlePace)
        case "working":
            return (pol.workOrder, pol.workPace)
        case "busy":
            if pol.busyFollowWork {
                return (pol.workOrder, pol.workPace)
            }
            return (pol.busyOrder, pol.busyPace)
        default:
            return ("seq", "once")
        }
    }

    private func pickNextClip(phaseKey: String, rawPool: [String], order: String, preferredFirst: String = "") -> String {
        var unique: [String] = []
        var seen = Set<String>()
        for c in rawPool where videosMap[c] != nil && !seen.contains(c) {
            seen.insert(c)
            unique.append(c)
        }
        guard !unique.isEmpty else { return "" }
        if unique.count == 1 { return unique[0] }

        switch order {
        case "seq":
            let fullKey = "\(packId):\(phaseKey)"
            if !preferredFirst.isEmpty, let idx = unique.firstIndex(of: preferredFirst) {
                phaseSeqCursors[fullKey] = (idx + 1) % unique.count
                return preferredFirst
            }
            let idx = (phaseSeqCursors[fullKey] ?? 0) % unique.count
            phaseSeqCursors[fullKey] = (idx + 1) % unique.count
            return unique[idx]
        case "srswr":
            if !preferredFirst.isEmpty && seen.contains(preferredFirst) {
                return preferredFirst
            }
            return unique.randomElement() ?? unique[0]
        default:
            return drawFromShuffleBag(bagKey: phaseKey, rawPool: unique, preferredFirst: preferredFirst)
        }
    }

    private func playClipWithPace(
        _ clip: String,
        pace: String,
        immediate: Bool,
        expectedPack: String,
        onAllDone: @escaping @MainActor @Sendable () -> Void
    ) {
        let totalCycles = (pace == "relaxed") ? 2 : 1
        func runCycle(_ remaining: Int, isFirst: Bool) {
            playClip(clip, loop: false, immediate: isFirst ? immediate : false, forceReplay: true) { [weak self] in
                guard let self = self, self.packId == expectedPack else { return }
                if remaining > 1
                    && !self.pendingStateTransition
                    && self.pendingTaskEvent == nil
                    && !self.manualPreviewLocked
                    && !self.isShowcase
                    && !self.isSwitchingPack
                    && !self.taskEventActive
                    && !self.isDragging
                    && self.currentBehavior == .none {
                    runCycle(remaining - 1, isFirst: false)
                } else {
                    onAllDone()
                }
            }
        }
        runCycle(totalCycles, isFirst: true)
    }

    private func phaseClips(_ phase: String) -> [String] {
        if phase == "working" {
            let custom = customWorkClips()
            if !custom.isEmpty { return custom }
        } else if phase == "busy" {
            if effectiveMotionPolicy().busyFollowWork {
                return phaseClips("working")
            }
            let custom = customBusyClips()
            if !custom.isEmpty { return custom }
        }
        let anims = manifest?.animations ?? [:]
        func pick(_ arr: [String]?) -> [String] {
            var out: [String] = []
            var seen = Set<String>()
            for c in arr ?? [] where videosMap[c] != nil && !seen.contains(c) {
                seen.insert(c)
                out.append(c)
            }
            return out
        }
        var list = pick(anims[phase])
        if !list.isEmpty { return list }
        if phase == "busy" { list = pick(anims["working"]) }
        else if phase == "subtask_done" { list = pick(anims["approval"]); if list.isEmpty { list = pick(anims["happy"]) } }
        else if phase == "all_done" { list = pick(anims["happy"]) }
        if !list.isEmpty { return list }
        let fb = resolveBestClip([], fallbackState: phase == "busy" ? "working" : phase, preferNonIdle: true)
        return fb.isEmpty ? [] : [fb]
    }

    private func resolveWorkPhase(_ state: PetState) -> String {
        switch state {
        case .working:
            return activeTasks.count >= 2 ? "busy" : "working"
        case .thinking:
            if activeTasks.count >= 2 { return "busy" }
            if !customWorkClips().isEmpty { return "working" }
            return "thinking"
        case .approval:
            return "approval"
        case .error:
            return "error"
        default:
            return ""
        }
    }

    private func resolveBestClip(_ candidates: [String], fallbackState: String, preferNonIdle: Bool) -> String {
        for c in candidates where videosMap[c] != nil {
            if !preferNonIdle || c != "idle" { return c }
        }
        if let anims = manifest?.animations?[fallbackState] {
            for c in anims where videosMap[c] != nil {
                if !preferNonIdle || c != "idle" { return c }
            }
        }
        if videosMap[fallbackState] != nil { return fallbackState }
        if videosMap["idle"] != nil { return "idle" }
        return videosMap.keys.sorted().first ?? ""
    }

    private func clearTimers() {
        carouselTimer?.invalidate(); carouselTimer = nil
        workRetryTimer?.invalidate(); workRetryTimer = nil
        oneShotFallbackTimer?.invalidate(); oneShotFallbackTimer = nil
        activeEarlyEnd = nil
    }

    private func resumeCurrentState(immediate: Bool) {
        guard !isRenderPausedByVisibility, manifest != nil, !isSwitchingPack, !isShowcase, !taskEventActive, !manualPreviewLocked else { return }
        if edgeDocked {
            clearTimers()
            workPhase = ""
            flipX = false
            let calmClip = resolveBestClip(["idle"], fallbackState: "idle", preferNonIdle: false)
            if !calmClip.isEmpty {
                playClip(calmClip, loop: true, immediate: immediate, forceReplay: false, onFinished: nil)
            }
            return
        }
        if currentBehavior == .patrol {
            let walkClip = resolveBestClip([], fallbackState: "walk", preferNonIdle: true)
            if !walkClip.isEmpty { playClip(walkClip, loop: true, immediate: immediate, forceReplay: false, onFinished: nil) }
            return
        }
        flipX = false
        if currentState == .idle {
            playIdleFromConfig(immediate: immediate)
            return
        }
        let wp = resolveWorkPhase(currentState)
        if !wp.isEmpty {
            playWorkPhaseLoop(wp, immediate: immediate)
            return
        }
        clearTimers()
        workPhase = ""
        let clip = resolveBestClip([], fallbackState: currentState.rawValue, preferNonIdle: false)
        sleepTargetClip = (currentState == .sleeping) ? clip : ""
        if !clip.isEmpty {
            playClip(clip, loop: true, immediate: immediate, forceReplay: false, onFinished: nil)
        }
    }

    private func activeOrPendingSlotInfo() -> (slot: MetalVideoSlot, idx: Int)? {
        if fadeWaitingForFrame, pendingTargetSlot == 0 || pendingTargetSlot == 1 {
            let s = (pendingTargetSlot == 0) ? slotA : slotB
            if s.item != nil { return (s, pendingTargetSlot) }
        }
        if fading {
            let targetIdx = 1 - activeSlot
            let s = (targetIdx == 0) ? slotA : slotB
            if s.item != nil { return (s, targetIdx) }
        }
        let cur = (activeSlot == 0) ? slotA : slotB
        if cur.item != nil { return (cur, activeSlot) }
        return nil
    }

    private func isSlotCompletedOrStopped(_ slot: MetalVideoSlot) -> Bool {
        if slot.item == nil || slot.endFired { return true }
        if slot.statusObs != nil { return false }
        if slot.token != pendingToken { return true }
        if !slot.loop {
            let curSec = slot.player.currentTime().seconds
            if curSec.isFinite && slot.duration.isFinite && slot.duration > 0.3 && curSec >= slot.duration - 0.05 {
                return true
            }
        }
        return false
    }

    /// Defers state/phase/event transitions until the currently playing clip finishes its cycle,
    /// eliminating abrupt mid-motion cuts ("twitching") when rapid IDE hook events arrive.
    private func requestSmoothTransition() {
        guard !isRenderPausedByVisibility, manifest != nil, !isSwitchingPack, !isShowcase, !edgeDocked, currentBehavior != .patrol, !manualPreviewLocked else { return }
        guard let (slot, idx) = activeOrPendingSlotInfo(), !currentClip.isEmpty, !isSlotCompletedOrStopped(slot) else {
            clearTimers()
            pendingStateTransition = false
            executePendingOrResumeState()
            return
        }
        pendingStateTransition = true
        carouselTimer?.invalidate()
        carouselTimer = nil
        workRetryTimer?.invalidate()
        workRetryTimer = nil

        // If the current/incoming clip is already an in-flight one-shot clip, let it finish naturally;
        // ensure its completion hooks are still armed so it can never stall on the final frame.
        if !slot.loop {
            if slot.statusObs == nil && activeEarlyEnd == nil && oneShotFallbackTimer == nil {
                if slot.onCycleFinished == nil {
                    slot.onCycleFinished = { [weak self] in
                        self?.executePendingOrResumeState()
                    }
                }
                armEndHooksForRemainingCycle(slot: slot, slotIdx: idx)
            }
            return
        }

        // Current/incoming clip is looping: finish THIS cycle cleanly, then transition.
        slot.loop = false
        slot.onCycleFinished = { [weak self] in
            self?.executePendingOrResumeState()
        }
        if slot.statusObs == nil {
            armEndHooksForRemainingCycle(slot: slot, slotIdx: idx)
        }
    }

    private func finishCurrentLoopCycleThen(_ callback: @escaping @MainActor @Sendable () -> Void) {
        guard let (slot, idx) = activeOrPendingSlotInfo(), slot.loop, !isSlotCompletedOrStopped(slot) else {
            callback()
            return
        }
        slot.loop = false
        slot.onCycleFinished = callback
        if slot.statusObs == nil {
            armEndHooksForRemainingCycle(slot: slot, slotIdx: idx)
        }
    }

    private func armEndHooksForRemainingCycle(slot: MetalVideoSlot, slotIdx: Int) {
        let token = slot.token
        guard !isRenderPausedByVisibility, token == pendingToken, !slot.endFired else { return }
        let curSec = slot.player.currentTime().seconds
        let dur = (slot.duration.isFinite && slot.duration > 0.3) ? slot.duration : 4.83
        let played = curSec.isFinite ? max(0.0, min(dur, curSec)) : 0.0
        let remMedia = max(0.0, dur - played)
        let rate = Double(max(0.5, slot.playbackRate))
        let remWall = remMedia / rate

        activeEarlyEnd = EarlyEndHook(token: token, slot: slotIdx, leadSec: 0.34, fired: false) { [weak self, weak slot] in
            guard let self = self, let slot = slot else { return }
            self.handleSlotCycleEnded(slot: slot, token: token)
        }
        let fallbackSec = min(10.0, max(0.35, remWall + 0.35))
        oneShotFallbackTimer?.invalidate()
        oneShotFallbackTimer = Timer.scheduledTimer(withTimeInterval: fallbackSec, repeats: false) { [weak self, weak slot] _ in
            Task { @MainActor [weak self, weak slot] in
                guard let self = self, let slot = slot else { return }
                self.handleSlotCycleEnded(slot: slot, token: token)
            }
        }
    }

    private func handleSlotCycleEnded(slot: MetalVideoSlot, token: Int) {
        guard !slot.endFired, token == pendingToken else { return }
        slot.endFired = true
        oneShotFallbackTimer?.invalidate()
        oneShotFallbackTimer = nil
        activeEarlyEnd = nil
        let cb = slot.onCycleFinished
        slot.onCycleFinished = nil
        if let cb {
            cb()
        } else {
            executePendingOrResumeState()
        }
    }

    private func executePendingOrResumeState() {
        pendingStateTransition = false
        guard !isRenderPausedByVisibility, manifest != nil, !isSwitchingPack, !isShowcase, !manualPreviewLocked else { return }
        if edgeDocked {
            previewActive = false
            resumeCurrentState(immediate: false)
            return
        }
        if currentBehavior == .patrol {
            let walkClip = resolveBestClip([], fallbackState: "walk", preferNonIdle: true)
            if !walkClip.isEmpty { playClip(walkClip, loop: true, immediate: false, forceReplay: false, onFinished: nil) }
            return
        }
        if let ev = pendingTaskEvent, !ev.isEmpty {
            pendingTaskEvent = nil
            if !isDragging {
                playTaskEvent(ev)
                return
            }
        }
        if taskEventActive {
            return
        }
        previewActive = false
        resumeCurrentState(immediate: false)
    }

    private func playIdleFromConfig(immediate: Bool, preferredFirst: String = "") {
        clearTimers()
        workPhase = ""
        guard !isRenderPausedByVisibility, manifest != nil, !isSwitchingPack, !isShowcase, !taskEventActive, !edgeDocked, !manualPreviewLocked, currentState == .idle else { return }
        if currentBehavior != .none {
            if currentBehavior != .patrol {
                carouselTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.executePendingOrResumeState() }
                }
            }
            return
        }

        let pref = effectiveIdleMotion()
        let expectedPack = packId
        let (order, pace) = orderAndPace(for: "idle")

        if pref.mode == "pinned" {
            playClip(pref.pin, loop: true, immediate: immediate, forceReplay: false, onFinished: nil)
            return
        }

        let pool: [String]
        let phaseKey: String
        if pref.mode == "carousel" {
            pool = pref.clips
            phaseKey = "idle_custom"
        } else {
            let daily = defaultDailyPool()
            if daily.isEmpty {
                let idleClip = resolveBestClip([], fallbackState: "idle", preferNonIdle: false)
                if !idleClip.isEmpty { playClip(idleClip, loop: true, immediate: immediate, forceReplay: false, onFinished: nil) }
                return
            }
            pool = daily
            phaseKey = "idle_default"
        }

        if pool.count == 1 {
            playClip(pool[0], loop: true, immediate: immediate, forceReplay: false, onFinished: nil)
            return
        }

        let clip = pickNextClip(phaseKey: phaseKey, rawPool: pool, order: order, preferredFirst: preferredFirst)
        guard !clip.isEmpty else { return }
        playClipWithPace(clip, pace: pace, immediate: immediate, expectedPack: expectedPack) { [weak self] in
            guard let self = self, self.packId == expectedPack else { return }
            if self.manualPreviewLocked { return }
            if self.pendingTaskEvent != nil || self.pendingStateTransition || self.currentState != .idle {
                self.executePendingOrResumeState()
                return
            }
            if self.isSwitchingPack || self.isShowcase || self.taskEventActive || self.currentBehavior != .none || self.isDragging || self.speechActive || self.previewActive {
                self.carouselTimer?.invalidate()
                self.carouselTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.executePendingOrResumeState() }
                }
                return
            }
            self.playIdleFromConfig(immediate: false)
        }
    }

    private func playWorkPhaseLoop(_ phase: String, immediate: Bool) {
        clearTimers()
        guard !isRenderPausedByVisibility, manifest != nil, !isSwitchingPack, !isShowcase, !taskEventActive, !edgeDocked, !manualPreviewLocked, currentBehavior != .patrol else { return }
        let list = phaseClips(phase)
        guard !list.isEmpty else { return }
        if workPhase != phase {
            workPhase = phase
            let fullKey = "\(packId):phase_\(phase)"
            phaseSeqCursors[fullKey] = (list.count > 1 && list[0] == currentClip) ? 1 : 0
        }
        if list.count == 1 {
            playClip(list[0], loop: true, immediate: immediate, forceReplay: false, onFinished: nil)
            return
        }
        let expectedPack = packId
        let (order, pace) = orderAndPace(for: phase)
        let clip = pickNextClip(phaseKey: "phase_\(phase)", rawPool: list, order: order)
        guard !clip.isEmpty else { return }
        playClipWithPace(clip, pace: pace, immediate: immediate, expectedPack: expectedPack) { [weak self] in
            guard let self = self, self.packId == expectedPack else { return }
            guard !self.isSwitchingPack, !self.isShowcase, !self.edgeDocked, !self.manualPreviewLocked, self.currentBehavior != .patrol else { return }
            if let ev = self.pendingTaskEvent, !ev.isEmpty {
                self.pendingTaskEvent = nil
                self.pendingStateTransition = false
                if !self.isDragging {
                    self.playTaskEvent(ev)
                    return
                }
            }
            if self.taskEventActive { return }
            self.pendingStateTransition = false
            let activePhase = self.resolveWorkPhase(self.currentState)
            if activePhase.isEmpty {
                self.resumeCurrentState(immediate: false)
                return
            }
            if self.isDragging || self.previewActive {
                self.workRetryTimer?.invalidate()
                self.workRetryTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in self?.playWorkPhaseLoop(activePhase, immediate: false) }
                }
                return
            }
            if activePhase != phase {
                self.workPhase = activePhase
                let nextList = self.phaseClips(activePhase)
                self.phaseSeqCursors["\(self.packId):phase_\(activePhase)"] = (nextList.count > 1 && nextList[0] == self.currentClip) ? 1 : 0
                self.playWorkPhaseLoop(activePhase, immediate: false)
                return
            }
            self.playWorkPhaseLoop(phase, immediate: false)
        }
    }

    private func playTaskEvent(_ eventKind: String) {
        guard !isRenderPausedByVisibility, manifest != nil, !isSwitchingPack, !isShowcase, !isDragging, currentBehavior != .patrol else { return }
        let list = phaseClips(eventKind)
        guard !list.isEmpty else { return }
        let key = "\(packId):\(eventKind)"
        let idx = (taskEventCycleIdx[key] ?? 0) % list.count
        taskEventCycleIdx[key] = (idx + 1) % list.count
        let clip = list[idx]

        clearTimers()
        previewActive = false
        taskEventActive = true
        pendingStateTransition = false
        let expectedPack = packId
        triggerBurstEffect(eventKind == "all_done" ? "happy" : "sparkle")

        playClip(clip, loop: false, immediate: false, forceReplay: true) { [weak self] in
            guard let self = self else { return }
            self.taskEventActive = false
            guard self.packId == expectedPack else { return }
            self.executePendingOrResumeState()
        }
    }

    // MARK: - Pack Stage FX (Manifest-Driven)

    /// Returns manifest-defined `stageFx` directly so pack FX stay purely data-driven.
    private static func mergedStageFx(
        manifestStageFx: [String: StageFXSpec]?,
        packId: String
    ) -> [String: StageFXSpec] {
        _ = packId
        return manifestStageFx ?? [:]
    }

    // MARK: - Dual-Slot Hardware Video Playback

    private func effectivePlaybackRate(for clipName: String) -> Float {
        let overrideVal: Double? = (clipSpeedOverridesPackId.isEmpty || clipSpeedOverridesPackId == packId)
            ? clipSpeedOverridesMap[clipName]
            : nil
        let base = overrideVal ?? clipSpeedsMap[clipName] ?? 1.15
        let mult: Double = (motionSpeedPreset == "calm") ? 0.85 : ((motionSpeedPreset == "fast") ? 1.18 : 1.0)
        return Float(max(0.50, min(2.50, base * mult)))
    }

    private func resolveVideoURL(for clipName: String) -> URL? {
        guard Self.isValidPackId(packId), let rel = videosMap[clipName], !rel.isEmpty else { return nil }
        if rel.hasPrefix("http://") || rel.hasPrefix("https://") {
            guard let url = URL(string: rel),
                  let base = URL(string: daemonBaseURL),
                  url.scheme == base.scheme,
                  url.host == base.host,
                  url.port == base.port else {
                return nil
            }
            return url
        }
        guard Self.isSafeRelativePackPath(rel) else { return nil }
        // Prefer direct local file URL (zero HTTP / zero socket overhead!)
        if let fileURL = validatedPackFileURL(packId: packId, relativePath: rel) {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                return fileURL
            }
        }
        return URL(string: "\(daemonBaseURL)/packs/\(packId)/\(rel)")
    }

    private func playClip(_ clipName: String, loop: Bool, immediate: Bool, forceReplay: Bool, fadeDuration overrideFadeDuration: Float? = nil, onFinished: (@MainActor @Sendable () -> Void)?) {
        guard let url = resolveVideoURL(for: clipName) else {
            onFinished?()
            return
        }
        if !forceReplay && clipName == currentClip && !fading && !fadeWaitingForFrame {
            let cur = (activeSlot == 0) ? slotA : slotB
            if cur.item != nil && cur.token == pendingToken {
                cur.loop = loop
                cur.onCycleFinished = onFinished
                cur.endFired = false
                if loop {
                    activeEarlyEnd = nil
                    oneShotFallbackTimer?.invalidate()
                    oneShotFallbackTimer = nil
                    let curSec = cur.player.currentTime().seconds
                    if !curSec.isFinite || curSec >= cur.duration - 0.15 {
                        let expectedToken = cur.token
                        cur.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak cur] _ in
                            Task { @MainActor [weak self, weak cur] in
                                guard let self = self, !self.isRenderPausedByVisibility, !self.isSleepThrottled, let s = cur, s.token == expectedToken else { return }
                                if let cache = self.textureCache {
                                    CVMetalTextureCacheFlush(cache, 0)
                                    self.framesSinceTextureCacheFlush = 0
                                }
                                s.player.rate = s.playbackRate
                            }
                        }
                    } else if !isRenderPausedByVisibility && !isSleepThrottled {
                        cur.player.rate = cur.playbackRate
                    }
                } else if cur.statusObs == nil {
                    armEndHooksForRemainingCycle(slot: cur, slotIdx: activeSlot)
                }
                return
            }
        }

        pendingToken += 1
        let token = pendingToken
        oneShotFallbackTimer?.invalidate()
        oneShotFallbackTimer = nil
        activeEarlyEnd = nil

        if !immediate {
            let fadingSlotIdx = 1 - activeSlot
            let fadingSlot = (fadingSlotIdx == 0) ? slotA : slotB
            if fading && fadeT >= 0.5 && fadingSlot.hasFrame {
                let prevSlot = (activeSlot == 0) ? slotA : slotB
                activeSlot = fadingSlotIdx
                prevSlot.releaseMedia()
            }
            fading = false
            fadeT = 0
            currentFadeDuration = max(0.05, overrideFadeDuration ?? fadeDuration)
            fadeWaitingForFrame = false
            pendingTargetSlot = -1
            fadeWaitElapsed = 0
        } else {
            currentFadeDuration = fadeDuration
        }

        let targetIdx = immediate ? activeSlot : (1 - activeSlot)
        let slot = (targetIdx == 0) ? slotA : slotB
        slot.releaseMedia()

        let asset: AVURLAsset
        if let cached = assetCache[url] {
            asset = cached
        } else {
            let created = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
            assetCache[url] = created
            asset = created
        }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 0.5
        let attrs: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)

        let rate = effectivePlaybackRate(for: clipName)
        slot.item = item
        slot.videoOutput = output
        slot.clipName = clipName
        slot.loop = loop
        slot.playbackRate = rate
        slot.token = token
        slot.endFired = false
        slot.onCycleFinished = onFinished
        slot.duration = 4.83

        slot.endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self, weak slot] _ in
            Task { @MainActor [weak self, weak slot] in
                guard let self = self, let slot = slot, slot.token == token else { return }
                if slot.loop && !self.pendingStateTransition && self.pendingTaskEvent == nil {
                    let weakSlot = slot
                    weakSlot.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak weakSlot] _ in
                        Task { @MainActor [weak self, weak weakSlot] in
                            guard let self = self, !self.isRenderPausedByVisibility, !self.isSleepThrottled, !(self.manualPreviewLocked && self.manualPreviewPaused), let s = weakSlot, s.token == token else { return }
                            if let cache = self.textureCache {
                                CVMetalTextureCacheFlush(cache, 0)
                                self.framesSinceTextureCacheFlush = 0
                            }
                            s.player.rate = s.playbackRate
                        }
                    }
                } else {
                    self.handleSlotCycleEnded(slot: slot, token: token)
                }
            }
        }

        slot.statusObs = item.observe(\.status, options: [.new, .initial]) { [weak self, weak slot] observedItem, _ in
            Task { @MainActor [weak self, weak slot] in
                guard let self = self, let slot = slot, slot.token == token else { return }
                if observedItem.status == .readyToPlay {
                    slot.statusObs?.invalidate()
                    slot.statusObs = nil
                    let dur = observedItem.duration.seconds
                    if dur.isFinite && dur > 0.3 {
                        slot.duration = dur
                    }
                    self.beginSlotPlayback(slot: slot, targetIdx: targetIdx, immediate: immediate, token: token)
                } else if observedItem.status == .failed {
                    slot.statusObs?.invalidate()
                    slot.statusObs = nil
                    self.handleSlotCycleEnded(slot: slot, token: token)
                }
            }
        }

        slot.player.replaceCurrentItem(with: item)
    }

    private func beginSlotPlayback(
        slot: MetalVideoSlot,
        targetIdx: Int,
        immediate: Bool,
        token: Int
    ) {
        guard token == pendingToken else { return }
        if isSleepThrottled {
            wakeFromSleepThrottle(resumeActivePlayback: false)
        }
        if !isRenderPausedByVisibility && !(manualPreviewLocked && manualPreviewPaused) {
            slot.player.playImmediately(atRate: slot.playbackRate)
        } else if manualPreviewLocked && manualPreviewPaused {
            slot.player.pause()
        }
        currentClip = slot.clipName
        if !isRenderPausedByVisibility, let fxSpec = stageFxMap[slot.clipName] {
            let totalSec = max(0.6, fxSpec.delaySec + fxSpec.durationSec)
            fxActiveUntil = max(fxActiveUntil, CACurrentMediaTime() + totalSec)
            onStageFXTriggered?(slot.clipName, fxSpec)
        }

        if immediate {
            activeSlot = targetIdx
            fading = false
            fadeT = 0
            fadeWaitingForFrame = false
            pendingTargetSlot = -1
            let other = (targetIdx == 0) ? slotB : slotA
            other.releaseMedia()
            if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
        } else {
            fading = false
            fadeT = 0
            fadeWaitingForFrame = true
            pendingTargetSlot = targetIdx
            fadeWaitElapsed = 0
        }
        mtkView.preferredFramesPerSecond = preferredFPSForCurrentState()

        if !slot.loop || pendingStateTransition || pendingTaskEvent != nil {
            slot.loop = false
            armEndHooksForRemainingCycle(slot: slot, slotIdx: targetIdx)
        }
    }

    // MARK: - MTKViewDelegate (Zero-Copy Hardware Metal Frame Loop)

    private func alignVector(for slot: MetalVideoSlot) -> SIMD4<Float> {
        let has: Float = (slot.hasFrame && slot.mtlTexY != nil && slot.mtlTexCbCr != nil) ? 1.0 : 0.0
        guard has > 0.5, let entry = clipAlignMap[slot.clipName], entry.count >= 6 else {
            return SIMD4<Float>(1.0, 0.5, refFootY, has)
        }
        let dScale = entry[3] - entry[0]
        let dCx = entry[4] - entry[1]
        let dFootY = entry[5] - entry[2]
        if abs(dScale) < 1e-6 && abs(dCx) < 1e-6 && abs(dFootY) < 1e-6 {
            return SIMD4<Float>(Float(entry[0]), Float(entry[1]), Float(entry[2]), 1.0)
        }
        let cur: Double
        if slot.lastItemTime.isFinite && slot.lastItemTime >= 0 {
            cur = slot.lastItemTime
        } else {
            cur = slot.player.currentTime().seconds
        }
        let p: Double = (cur.isFinite && slot.duration > 0.1) ? max(0.0, min(1.0, cur / slot.duration)) : 0.0
        let sc = Float(entry[0] + dScale * p)
        let cx = Float(entry[1] + dCx * p)
        let fy = Float(entry[2] + dFootY * p)
        return SIMD4<Float>(sc, cx, fy, 1.0)
    }

    private func refreshTexture(for slot: MetalVideoSlot, hostTime: CFTimeInterval = CACurrentMediaTime()) -> Bool {
        guard let output = slot.videoOutput, let cache = textureCache else { return false }
        let hostItemTime = output.itemTime(forHostTime: hostTime)
        var resolvedTime = hostItemTime
        var shouldCopy = hostItemTime.isValid && output.hasNewPixelBuffer(forItemTime: hostItemTime)
        if !shouldCopy && !slot.hasFrame {
            // Pull frame 0 immediately on clip switches even if host-time mapping hasn't crossed the first frame boundary yet.
            let curTime = slot.player.currentTime()
            if curTime.isValid && (output.hasNewPixelBuffer(forItemTime: curTime) || slot.item?.status == .readyToPlay) {
                resolvedTime = curTime
                shouldCopy = true
            }
        }
        guard shouldCopy else {
            return false
        }
        guard let pb = output.copyPixelBuffer(forItemTime: resolvedTime, itemTimeForDisplay: nil) else {
            return false
        }
        guard CVPixelBufferGetPlaneCount(pb) >= 2 else { return false }
        let wY = CVPixelBufferGetWidthOfPlane(pb, 0)
        let hY = CVPixelBufferGetHeightOfPlane(pb, 0)
        let wCbCr = CVPixelBufferGetWidthOfPlane(pb, 1)
        let hCbCr = CVPixelBufferGetHeightOfPlane(pb, 1)
        guard wY > 0, hY > 0, wCbCr > 0, hCbCr > 0 else { return false }

        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isFullRange = (fmt == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let isBT709: Bool
        if let matrixRef = CVBufferCopyAttachment(pb, kCVImageBufferYCbCrMatrixKey, nil) {
            isBT709 = CFEqual(matrixRef, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        } else {
            isBT709 = false
        }

        var cvTexY: CVMetalTexture?
        let statusY = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pb,
            nil,
            .r8Unorm,
            wY,
            hY,
            0,
            &cvTexY
        )
        var cvTexCbCr: CVMetalTexture?
        let statusCbCr = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pb,
            nil,
            .rg8Unorm,
            wCbCr,
            hCbCr,
            1,
            &cvTexCbCr
        )
        if statusY == kCVReturnSuccess,
           statusCbCr == kCVReturnSuccess,
           let ctY = cvTexY, let mtY = CVMetalTextureGetTexture(ctY),
           let ctCbCr = cvTexCbCr, let mtCbCr = CVMetalTextureGetTexture(ctCbCr) {
            slot.cvTexY = ctY
            slot.mtlTexY = mtY
            slot.cvTexCbCr = ctCbCr
            slot.mtlTexCbCr = mtCbCr
            slot.isFullRange = isFullRange
            slot.isBT709 = isBT709
            slot.hasFrame = true
            slot.lastItemTime = resolvedTime.seconds
            framesSinceTextureCacheFlush += 1
            if framesSinceTextureCacheFlush >= 60 {
                CVMetalTextureCacheFlush(cache, 0)
                framesSinceTextureCacheFlush = 0
            }
            return true
        }
        return false
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lastDrawnMix = -1
    }

    func draw(in view: MTKView) {
        guard !isRenderPausedByVisibility else { return }
        isInsideDraw = true
        defer { isInsideDraw = false }

        let now = CACurrentMediaTime()
        let dt = min(0.08, max(0.001, now - lastDrawTime))
        lastDrawTime = now

        let effectiveFlipX = stageFlipXOverride ?? flipX
        if isSleepThrottled {
            if !shouldThrottleForSleep {
                wakeFromSleepThrottle(resumeActivePlayback: true)
            } else if lastDrawnMix >= 0 && effectiveFlipX == lastDrawnFlip {
                return
            }
        }

        let needA = (activeSlot == 0) || fading || fadeWaitingForFrame
        let needB = (activeSlot == 1) || fading || fadeWaitingForFrame

        let updatedA = needA ? refreshTexture(for: slotA, hostTime: now) : false
        let updatedB = needB ? refreshTexture(for: slotB, hostTime: now) : false
        let hasA = needA && slotA.hasFrame && slotA.mtlTexY != nil && slotA.mtlTexCbCr != nil
        let hasB = needB && slotB.hasFrame && slotB.mtlTexY != nil && slotB.mtlTexCbCr != nil
        guard hasA || hasB else { return }

        if fadeWaitingForFrame {
            let targetReady = (pendingTargetSlot == 0) ? hasA : hasB
            if targetReady {
                fadeWaitingForFrame = false
                pendingTargetSlot = -1
                fadeWaitElapsed = 0
                fading = true
                fadeT = 0
            } else {
                fadeWaitElapsed += dt
                if fadeWaitElapsed > 1.2 {
                    // Never silently abandon the requested clip on slow first-frame decode; commit the swap cleanly.
                    let targetSlotIdx = pendingTargetSlot
                    fadeWaitingForFrame = false
                    pendingTargetSlot = -1
                    fadeWaitElapsed = 0
                    if targetSlotIdx == 0 || targetSlotIdx == 1 {
                        let targetSlot = (targetSlotIdx == 0) ? slotA : slotB
                        if targetSlot.item != nil && targetSlotIdx != activeSlot {
                            let oldSlot = (activeSlot == 0) ? slotA : slotB
                            activeSlot = targetSlotIdx
                            fading = false
                            fadeT = 0
                            oldSlot.releaseMedia()
                            if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
                            lastDrawnMix = -1
                        }
                    }
                }
            }
        }

        if fading {
            let targetReady = (activeSlot == 0) ? hasB : hasA
            if targetReady {
                fadeT += Float(dt) / max(0.05, currentFadeDuration)
                if fadeT >= 1.0 {
                    let oldSlot = (activeSlot == 0) ? slotA : slotB
                    activeSlot = 1 - activeSlot
                    fading = false
                    fadeT = 0
                    oldSlot.releaseMedia()
                    if manualPreviewLocked && manualPreviewPaused {
                        let newSlot = (activeSlot == 0) ? slotA : slotB
                        newSlot.player.pause()
                    }
                    if let cache = textureCache { CVMetalTextureCacheFlush(cache, 0) }
                    mtkView.preferredFramesPerSecond = preferredFPSForCurrentState()
                }
            }
        }

        // Lookahead early-trigger overlap (~0.34s wall-clock before ended)
        if !fading && !fadeWaitingForFrame, var ae = activeEarlyEnd, !ae.fired {
            if ae.token == pendingToken && ae.slot == activeSlot {
                let activeS = (activeSlot == 0) ? slotA : slotB
                let curSec = activeS.player.currentTime().seconds
                if curSec.isFinite && activeS.duration > 1.0 {
                    let remWall = (activeS.duration - curSec) / Double(max(0.5, activeS.playbackRate))
                    if remWall <= ae.leadSec && remWall > -0.15 {
                        ae.fired = true
                        activeEarlyEnd = ae
                        ae.callback()
                    }
                }
            }
        }

        let rawT = min(1.0, max(0.0, fadeT))
        let easedT = rawT * rawT * (3.0 - 2.0 * rawT)
        let mixVal: Float = (activeSlot == 0) ? (fading ? easedT : 0.0) : (fading ? (1.0 - easedT) : 1.0)

        // Skip GPU submit, drawable acquisition, and alignVector completely when no new decoded video frame arrived and mix/flip unchanged
        if !updatedA && !updatedB && mixVal == lastDrawnMix && effectiveFlipX == lastDrawnFlip {
            if !isSleepThrottled && shouldThrottleForSleep {
                engageSleepThrottle()
            }
            return
        }

        guard let pipeline = pipelineState,
              let queue = commandQueue,
              let fallbackTexY = dummyTexY,
              let fallbackTexCbCr = dummyTexCbCr,
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmdBuf = queue.makeCommandBuffer(),
              let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        lastDrawnMix = mixVal
        lastDrawnFlip = effectiveFlipX

        let alignA = hasA ? alignVector(for: slotA) : SIMD4<Float>(1.0, 0.5, refFootY, 0.0)
        let alignB = hasB ? alignVector(for: slotB) : SIMD4<Float>(1.0, 0.5, refFootY, 0.0)

        var uniforms = MetalVideoUniforms(
            alignA: alignA,
            alignB: alignB,
            params: SIMD4<Float>(mixVal, effectiveFlipX ? 1.0 : 0.0, refFootY, 0.0),
            colorMeta: SIMD4<Float>(
                slotA.isFullRange ? 1.0 : 0.0,
                slotA.isBT709 ? 1.0 : 0.0,
                slotB.isFullRange ? 1.0 : 0.0,
                slotB.isBT709 ? 1.0 : 0.0
            )
        )

        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<MetalVideoUniforms>.stride, index: 0)
        enc.setFragmentTexture(slotA.mtlTexY ?? fallbackTexY, index: 0)
        enc.setFragmentTexture(slotA.mtlTexCbCr ?? fallbackTexCbCr, index: 1)
        enc.setFragmentTexture(slotB.mtlTexY ?? fallbackTexY, index: 2)
        enc.setFragmentTexture(slotB.mtlTexCbCr ?? fallbackTexCbCr, index: 3)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()

        cmdBuf.present(drawable)
        cmdBuf.commit()

        // Once the sleeping clip settles on a clean rendered keyframe, drop to 2fps & pause decode
        if !isSleepThrottled && shouldThrottleForSleep {
            engageSleepThrottle()
        }
    }
}
