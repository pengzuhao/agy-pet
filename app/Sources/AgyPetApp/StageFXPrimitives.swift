import Foundation
import AppKit
import QuartzCore

// MARK: - Declarative Stage FX Specification

enum StageFXPrimitiveKind: String, Codable, Sendable, Equatable, CaseIterable {
    case beam = "beam", arcBurst = "arc_burst", webSplat = "web_splat", slashCombo = "slash_combo"
    case radarScan = "radar_scan", pulseRing = "pulse_ring", particleBurst = "particle_burst", screenTint = "screen_tint"

    init?(flexible raw: String) {
        self.init(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_"))
    }
}

enum StageFXVariant: String, Codable, Sendable, Equatable {
    case standard, wave, contrail, tether, vortex, silkTether = "silk_tether"
    case groundShockwave = "ground_shockwave", risingPillar = "rising_pillar", groundWave = "ground_wave"

    init?(flexible raw: String) {
        self.init(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "-", with: "_"))
    }
}

enum StageFXAnchor: String, Codable, Sendable, Equatable {
    case center, front, foot, top, screen

    init?(flexible raw: String) {
        self.init(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

/// Data-driven, pack-agnostic FX spec decodable directly from `pack.json` `stageFx`
/// (`primitive` or `type`, colors, timing, intensity, count, anchor, optional label)
/// while remaining 100% backward-compatible with legacy `effect`/`move`/`delayMs`/`durationMs`/`color` entries.
struct StageFXSpec: Decodable, Sendable, Equatable {
    let primitive: StageFXPrimitiveKind, variant: StageFXVariant, primaryColorHex: String, secondaryColorHex: String?
    let durationSec: Double, delaySec: Double, intensity: Double, count: Int?
    let anchor: StageFXAnchor, label: String?, orderBelowPet: Bool, move: String?
    let effectKey: String?, hasVisualEffect: Bool

    init(
        primitive: StageFXPrimitiveKind,
        variant: StageFXVariant = .standard,
        primaryColorHex: String,
        secondaryColorHex: String? = nil,
        durationSec: Double = 2.0,
        delaySec: Double = 0.0,
        intensity: Double = 1.0,
        count: Int? = nil,
        anchor: StageFXAnchor = .center,
        label: String? = nil,
        orderBelowPet: Bool = false,
        move: String? = nil,
        effectKey: String? = nil,
        hasVisualEffect: Bool = true
    ) {
        self.primitive = primitive; self.variant = variant; self.primaryColorHex = primaryColorHex; self.secondaryColorHex = secondaryColorHex
        self.durationSec = max(0.35, min(5.0, durationSec)); self.delaySec = max(0.0, min(2.0, delaySec)); self.intensity = max(0.25, min(2.0, intensity))
        self.count = count; self.anchor = anchor; self.label = label; self.orderBelowPet = orderBelowPet; self.move = move
        self.effectKey = effectKey; self.hasVisualEffect = hasVisualEffect
    }

    private enum CodingKeys: String, CodingKey {
        case primitive, type, effect, variant, color, primaryColor, secondaryColor, durationMs, duration, delayMs, delay, intensity, count, anchor, label, orderBelowPet, move
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let pKey = try c.decodeIfPresent(String.self, forKey: .primitive)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tKey = try c.decodeIfPresent(String.self, forKey: .type)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawEffect = try c.decodeIfPresent(String.self, forKey: .effect)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEffect = (rawEffect?.isEmpty == false) ? rawEffect : nil
        let preset = cleanEffect.flatMap { StageFXPresetRegistry.resolve(key: $0) }
        let explicitPrimitiveKey = (pKey?.isEmpty == false ? pKey : nil) ?? (tKey?.isEmpty == false ? tKey : nil)
        let hasVisual = (explicitPrimitiveKey != nil) || (cleanEffect != nil)
        let rawVariant = try c.decodeIfPresent(String.self, forKey: .variant)
        let rawAnchor = try c.decodeIfPresent(String.self, forKey: .anchor)
        let pColor = try c.decodeIfPresent(String.self, forKey: .primaryColor)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let color = try c.decodeIfPresent(String.self, forKey: .color)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPrimary = (pColor?.isEmpty == false ? pColor : nil) ?? (color?.isEmpty == false ? color : nil) ?? preset?.primaryColorHex ?? "#38BDF8"
        let durMs = try c.decodeIfPresent(Int.self, forKey: .durationMs), durS = try c.decodeIfPresent(Double.self, forKey: .duration)
        let delMs = try c.decodeIfPresent(Int.self, forKey: .delayMs), delS = try c.decodeIfPresent(Double.self, forKey: .delay)
        self.init(
            primitive: explicitPrimitiveKey.flatMap { StageFXPrimitiveKind(flexible: $0) } ?? preset?.primitive ?? .pulseRing,
            variant: rawVariant.flatMap { StageFXVariant(flexible: $0) } ?? preset?.variant ?? .standard,
            primaryColorHex: resolvedPrimary,
            secondaryColorHex: (try c.decodeIfPresent(String.self, forKey: .secondaryColor)) ?? preset?.secondaryColorHex,
            durationSec: durMs.map { Double($0) / 1000.0 } ?? durS ?? preset?.durationSec ?? 2.0,
            delaySec: delMs.map { Double($0) / 1000.0 } ?? delS ?? preset?.delaySec ?? 0.0,
            intensity: (try c.decodeIfPresent(Double.self, forKey: .intensity)) ?? preset?.intensity ?? 1.0,
            count: (try c.decodeIfPresent(Int.self, forKey: .count)) ?? preset?.count,
            anchor: rawAnchor.flatMap { StageFXAnchor(flexible: $0) } ?? preset?.anchor ?? .center,
            label: try c.decodeIfPresent(String.self, forKey: .label),
            orderBelowPet: (try c.decodeIfPresent(Bool.self, forKey: .orderBelowPet)) ?? preset?.orderBelowPet ?? false,
            move: try c.decodeIfPresent(String.self, forKey: .move),
            effectKey: cleanEffect,
            hasVisualEffect: hasVisual
        )
    }

    static func decodePackStageFX(from data: Data) -> [String: StageFXSpec] {
        struct Wrapper: Decodable { let stageFx: [String: StageFXSpec]? }
        if let wrapped = try? JSONDecoder().decode(Wrapper.self, from: data), let map = wrapped.stageFx { return map }
        return (try? JSONDecoder().decode([String: StageFXSpec].self, from: data)) ?? [:]
    }
}

// MARK: - Generic Preset Registry

enum StageFXPresetRegistry {
    static let presets: [String: StageFXSpec] = [
        "energy-beam":      StageFXSpec(primitive: .beam, primaryColorHex: "#38BDF8", secondaryColorHex: "#F0FBFF", anchor: .front),
        "chaos-wave":       StageFXSpec(primitive: .beam, variant: .wave, primaryColorHex: "#EF4444", secondaryColorHex: "#FF9EAE", anchor: .front),
        "web-trap":         StageFXSpec(primitive: .webSplat, primaryColorHex: "#F8FAFC", secondaryColorHex: "#CBD5E1", anchor: .front),
        "flame-slash":      StageFXSpec(primitive: .slashCombo, primaryColorHex: "#A855F7", secondaryColorHex: "#F0266B", anchor: .front),
        "lidar-sweep":      StageFXSpec(primitive: .radarScan, primaryColorHex: "#00E5FF", secondaryColorHex: "#E6FCFF", durationSec: 3.6, anchor: .top),
        "spark-burst":      StageFXSpec(primitive: .arcBurst, primaryColorHex: "#38BDF8", secondaryColorHex: "#E6FAFF"),
        "celebration":      StageFXSpec(primitive: .particleBurst, primaryColorHex: "#FBBF24", secondaryColorHex: "#FFF2AD", count: 30),
        "flight-trail":     StageFXSpec(primitive: .beam, variant: .contrail, primaryColorHex: "#38BDF8", secondaryColorHex: "#FFD15C", orderBelowPet: true),
        "tether-cable":     StageFXSpec(primitive: .beam, variant: .tether, primaryColorHex: "#60A5FA", secondaryColorHex: "#D1E0F5", anchor: .front, orderBelowPet: true),
        "tether-silk":      StageFXSpec(primitive: .beam, variant: .silkTether, primaryColorHex: "#F8FAFC", secondaryColorHex: "#DCE6F5", anchor: .front, orderBelowPet: true),
        "vortex-burst":     StageFXSpec(primitive: .pulseRing, variant: .vortex, primaryColorHex: "#DC2626", secondaryColorHex: "#FFA6B8", durationSec: 0.8),
        "ground-shockwave": StageFXSpec(primitive: .pulseRing, variant: .groundShockwave, primaryColorHex: "#F59E0B", secondaryColorHex: "#FFFFFF", durationSec: 0.8, anchor: .foot),
        "ground-wave":      StageFXSpec(primitive: .slashCombo, variant: .groundWave, primaryColorHex: "#A855F7", secondaryColorHex: "#D946EF", anchor: .foot),
        "rising-pillar":    StageFXSpec(primitive: .particleBurst, variant: .risingPillar, primaryColorHex: "#A855F7", secondaryColorHex: "#D946EF", anchor: .foot),
        "screen-tint":      StageFXSpec(primitive: .screenTint, primaryColorHex: "#1E1B4B", secondaryColorHex: "#6366F1", durationSec: 1.4, anchor: .screen),
    ]

    static let legacyAliases: [String: String] = [
        "iori-yaotome": "flame-slash",
        "iori-oniyaki": "rising-pillar",
        "iori-yami-barai": "ground-wave",
    ]

    static func resolve(key rawKey: String) -> StageFXSpec? {
        let s = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }
        let normalized = s.replacingOccurrences(of: "_", with: "-")
        if let exact = presets[normalized] { return exact }
        if let aliased = legacyAliases[normalized], let spec = presets[aliased] { return spec }
        if let kind = StageFXPrimitiveKind(flexible: s) { return defaultSpec(for: kind) }
        let tokens: [([String], String)] = [
            (["lidar", "radar", "scan"], "lidar-sweep"), (["splat"], "web-trap"), (["swing", "silk"], "tether-silk"),
            (["grapple", "tether"], "tether-cable"), (["fly", "trail", "contrail"], "flight-trail"), (["chaos", "ribbon"], "chaos-wave"),
            (["laser", "beam"], "energy-beam"), (["shock", "bolt", "lightning", "arc"], "spark-burst"), (["teleport", "vortex", "portal"], "vortex-burst"),
            (["slam", "impact", "drop"], "ground-shockwave"), (["pillar", "uppercut", "oniyaki"], "rising-pillar"), (["wave", "sweep", "yami_barai", "yami-barai", "barai"], "ground-wave"),
            (["slash", "combo", "claw", "yaotome"], "flame-slash"), (["firefl", "celebrat", "spark", "confetti"], "celebration"), (["tint", "flash", "dim"], "screen-tint"),
        ]
        for (keys, preset) in tokens where keys.contains(where: { s.contains($0) }) { return presets[preset] }
        return StageFXSpec(primitive: .pulseRing, primaryColorHex: "#38BDF8")
    }

    static func resolve(config: NativeStageFXConfig) -> StageFXSpec? {
        guard let rawKey = config.effect?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty else { return nil }
        if rawKey.hasPrefix("{"), let data = rawKey.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(StageFXSpec.self, from: data) { return decoded }
        let base = resolve(key: rawKey) ?? StageFXSpec(primitive: .pulseRing, primaryColorHex: "#38BDF8")
        let color = config.color?.trimmingCharacters(in: .whitespacesAndNewlines)
        return StageFXSpec(primitive: base.primitive, variant: base.variant, primaryColorHex: (color?.isEmpty == false ? color! : base.primaryColorHex), secondaryColorHex: base.secondaryColorHex, durationSec: config.durationMs.map { max(0.8, min(4.5, Double($0) / 1000.0)) } ?? base.durationSec, delaySec: config.delayMs.map { max(0.0, min(2.0, Double($0) / 1000.0)) } ?? base.delaySec, intensity: base.intensity, count: base.count, anchor: base.anchor, label: base.label, orderBelowPet: base.orderBelowPet, move: config.move)
    }

    private static func defaultSpec(for kind: StageFXPrimitiveKind) -> StageFXSpec {
        let map: [StageFXPrimitiveKind: String] = [.beam: "energy-beam", .arcBurst: "spark-burst", .webSplat: "web-trap", .slashCombo: "flame-slash", .radarScan: "lidar-sweep", .particleBurst: "celebration", .screenTint: "screen-tint"]
        return map[kind].flatMap { presets[$0] } ?? StageFXSpec(primitive: .pulseRing, primaryColorHex: "#38BDF8")
    }
}

// MARK: - StageFX Cooldown Policy

enum StageFXCooldownPolicy {
    static func cooldownSeconds(for fxLevel: String) -> TimeInterval {
        switch fxLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off": return .infinity
        case "ambient": return 15.0
        default: return 30.0 // "minimal" and default
        }
    }

    static func shouldTrigger(
        now: TimeInterval,
        lastTriggeredAt: TimeInterval?,
        fxLevel: String,
        bypassCooldown: Bool
    ) -> Bool {
        let normalized = fxLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized != "off" else { return false }
        if bypassCooldown { return true }
        guard let last = lastTriggeredAt else { return true }
        return (now - last) >= cooldownSeconds(for: normalized)
    }
}

// MARK: - Render Context & Live Session

struct StageFXRenderContext {
    let root: CALayer, screenSize: CGSize, visibleLocal: CGRect, petFrame: CGRect, facing: Int, customAnchor: CGPoint?
    var openDir: CGFloat { (visibleLocal.maxX - petFrame.midX) >= (petFrame.midX - visibleLocal.minX) ? 1.0 : -1.0 }
    func openRoom(dir: CGFloat) -> CGFloat { dir >= 0 ? max(120, visibleLocal.maxX - petFrame.midX - 32) : max(120, petFrame.midX - visibleLocal.minX - 32) }
    func clamp(_ pt: CGPoint, insetX: CGFloat = 32, insetY: CGFloat = 36) -> CGPoint {
        CGPoint(x: min(max(pt.x, visibleLocal.minX + insetX), visibleLocal.maxX - insetX), y: min(max(pt.y, visibleLocal.minY + insetY), visibleLocal.maxY - insetY))
    }
}

@MainActor
final class StageFXSession {
    private nonisolated(unsafe) var timer: Timer?
    private var workItems: [DispatchWorkItem] = [], emitters: [CAEmitterLayer] = [], cancelled = false
    var onUpdatePetFrame: ((CGRect, Int) -> Void)?

    deinit { timer?.invalidate(); timer = nil }
    func track(_ emitter: CAEmitterLayer) { emitters.append(emitter) }
    func finishEmission() { emitters.forEach { $0.birthRate = 0 } }

    func schedule(after delay: Double, _ block: @escaping @MainActor () -> Void) {
        let item = DispatchWorkItem { [weak self] in Task { @MainActor [weak self] in guard let self, !self.cancelled else { return }; block() } }
        workItems.append(item); DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: item)
    }

    func startTimer(fps: Double, duration: Double, tick: @escaping @MainActor (Double) -> Void) {
        timer?.invalidate(); let start = CACurrentMediaTime(); tick(0)
        let clampedFPS = min(30.0, max(1.0, fps))
        let t = Timer(timeInterval: 1.0 / clampedFPS, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled else { return }
                let elapsed = CACurrentMediaTime() - start
                if elapsed > duration + 0.05 { self.timer?.invalidate(); self.timer = nil; return }
                tick(elapsed)
            }
        }
        RunLoop.main.add(t, forMode: .default); timer = t
    }

    func cancel() {
        cancelled = true; timer?.invalidate(); timer = nil
        workItems.forEach { $0.cancel() }; workItems.removeAll(); emitters.removeAll(); onUpdatePetFrame = nil
    }
}

// MARK: - Quartz & CoreAnimation Drawing Kit

@MainActor
final class StageFXDrawKit {
    static let shared = StageFXDrawKit()
    private var orbImg: CGImage?, sparkImg: CGImage?, mistImg: CGImage?

    var softOrb: CGImage? { orbImg ?? { let img = Self.radialSprite(32, 1.0, 0.35, 0.55); orbImg = img; return img }() }
    var sharpSpark: CGImage? { sparkImg ?? { let img = Self.radialSprite(24, 1.0, 0.22, 0.72); sparkImg = img; return img }() }
    var mistPuff: CGImage? { mistImg ?? { let img = Self.radialSprite(48, 0.65, 0.48, 0.30); mistImg = img; return img }() }

    static func parseHex(_ raw: String?) -> NSColor? {
        guard var hex = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !hex.isEmpty else { return nil }
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6 || hex.count == 8, let v = UInt64(hex, radix: 16) else { return nil }
        let s: UInt64 = hex.count == 8 ? 8 : 0
        return NSColor(calibratedRed: CGFloat((v >> (16 + s)) & 0xFF) / 255, green: CGFloat((v >> (8 + s)) & 0xFF) / 255,
                       blue: CGFloat((v >> s) & 0xFF) / 255, alpha: hex.count == 8 ? CGFloat(v & 0xFF) / 255 : 1)
    }

    func glow(at center: CGPoint, r: CGFloat, inner: NSColor, mid: NSColor) -> CAGradientLayer {
        let g = CAGradientLayer(); g.type = .radial; g.frame = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        g.startPoint = CGPoint(x: 0.5, y: 0.5); g.endPoint = CGPoint(x: 1, y: 1)
        g.colors = [inner.cgColor, mid.cgColor, NSColor.clear.cgColor]; g.locations = [0, 0.42, 1]
        return g
    }

    func stroke(_ path: CGPath? = nil, color: NSColor, width: CGFloat, glow: NSColor? = nil, glowR: CGFloat = 12, fill: NSColor = .clear) -> CAShapeLayer {
        let l = CAShapeLayer(); l.path = path; l.fillColor = fill.cgColor; l.strokeColor = color.cgColor
        l.lineWidth = width; l.lineCap = .round; l.lineJoin = .round
        if let g = glow { l.shadowColor = g.cgColor; l.shadowRadius = glowR; l.shadowOpacity = 0.95; l.shadowOffset = .zero }
        return l
    }

    func keyAnim(_ key: String, values: [Any], times: [NSNumber], duration: Double = 0, delay: Double = 0) -> CAKeyframeAnimation {
        let a = CAKeyframeAnimation(keyPath: key); a.values = values; a.keyTimes = times
        if duration > 0 { a.duration = duration; a.fillMode = .forwards; a.isRemovedOnCompletion = false }
        if delay > 0.001 { a.beginTime = CACurrentMediaTime() + delay }
        return a
    }

    func basicAnim(_ key: String, from: Any, to: Any, duration: Double = 0, beginOffset: Double = 0, timing: CAMediaTimingFunctionName = .easeOut) -> CABasicAnimation {
        let a = CABasicAnimation(keyPath: key); a.fromValue = from; a.toValue = to; a.timingFunction = CAMediaTimingFunction(name: timing)
        if duration > 0 { a.duration = duration; a.fillMode = .forwards; a.isRemovedOnCompletion = false }
        if beginOffset > 0 { a.beginTime = beginOffset }
        return a
    }

    func addGroup(_ layer: CALayer, _ anims: [CAAnimation], duration: Double, delay: Double = 0, timing: CAMediaTimingFunctionName = .easeOut, key: String) {
        let g = CAAnimationGroup(); g.animations = anims; g.duration = duration; g.timingFunction = CAMediaTimingFunction(name: timing)
        if delay > 0.001 { g.beginTime = CACurrentMediaTime() + delay }
        g.fillMode = .forwards; g.isRemovedOnCompletion = false
        layer.add(g, forKey: key)
    }

    func fade(_ layer: CALayer, delay: Double = 0, duration: Double, in fi: Double, out fo: Double, peak: Float = 1.0) {
        let d = max(0.1, duration)
        layer.add(keyAnim("opacity", values: [0.0, peak, peak, 0.0], times: [0, NSNumber(value: min(0.4, fi / d)), NSNumber(value: max(0.5, 1 - fo / d)), 1], duration: d, delay: delay), forKey: delay > 0 ? "dFade" : "fade")
    }

    func basic(_ layer: CALayer, key: String, from: Any, to: Any, duration: Double, delay: Double = 0, timing: CAMediaTimingFunctionName = .easeOut, autoreverse: Bool = false, repeatCount: Float = 1) {
        let a = basicAnim(key, from: from, to: to, duration: duration, timing: timing)
        a.autoreverses = autoreverse; a.repeatCount = max(1, repeatCount)
        if delay > 0.001 { a.beginTime = CACurrentMediaTime() + delay }
        layer.add(a, forKey: "\(key)_\(Int(delay * 1000))")
    }

    func expandRing(_ layer: CAShapeLayer, from: CGFloat, to: CGFloat, duration: Double) {
        addGroup(layer, [basicAnim("transform.scale", from: from, to: to), keyAnim("opacity", values: [0, 0.95, 0], times: [0, 0.14, 1]), basicAnim("lineWidth", from: layer.lineWidth, to: 0.6)], duration: duration, key: "expandRing")
    }

    func emitter(at pos: CGPoint, size: CGSize = CGSize(width: 14, height: 14), shape: CAEmitterLayerEmitterShape = .point, cells: [CAEmitterCell]) -> CAEmitterLayer {
        let e = CAEmitterLayer(); e.emitterPosition = pos; e.emitterSize = size; e.emitterShape = shape; e.renderMode = .additive; e.emitterCells = cells
        return e
    }

    func cell(_ sprite: CGImage?, rate: Float, life: Float, vel: CGFloat, scale: CGFloat, color: NSColor, yAcc: CGFloat = 0, lon: CGFloat = 0, range: CGFloat = .pi * 2) -> CAEmitterCell {
        let c = CAEmitterCell(); c.contents = sprite; c.birthRate = rate; c.lifetime = life; c.lifetimeRange = life * 0.35
        c.velocity = vel; c.velocityRange = vel * 0.55; c.emissionLongitude = lon; c.emissionRange = range; c.yAcceleration = yAcc
        c.scale = scale; c.scaleRange = scale * 0.5; c.scaleSpeed = -scale * 0.9; c.alphaSpeed = -1 / max(0.2, life); c.color = color.cgColor
        return c
    }

    func drawAndFade(_ layers: [CAShapeLayer], in root: CALayer, draw: Double, clearDelay: Double, clearDur: Double, total: Double) {
        for l in layers {
            l.strokeEnd = 0; root.addSublayer(l)
            basic(l, key: "strokeEnd", from: 0.0, to: 1.0, duration: draw)
            basic(l, key: "strokeStart", from: 0.0, to: 1.0, duration: clearDur, delay: clearDelay, timing: .easeIn)
            fade(l, duration: total, in: 0.05, out: 0.32)
        }
    }

    func smoothPath(_ pts: [CGPoint]) -> CGPath {
        let p = CGMutablePath(); guard let first = pts.first else { return p }; p.move(to: first)
        if pts.count == 2 { p.addLine(to: pts[1]); return p }
        for i in 1..<max(1, pts.count - 1) { p.addQuadCurve(to: CGPoint(x: (pts[i].x + pts[i + 1].x) * 0.5, y: (pts[i].y + pts[i + 1].y) * 0.5), control: pts[i]) }
        if pts.count > 2, let last = pts.last { p.addLine(to: last) }
        return p
    }

    func polygon(sides: Int, r: CGFloat, starInner: CGFloat? = nil) -> CGPath {
        let p = CGMutablePath(), total = starInner == nil ? sides : sides * 2
        for i in 0..<total {
            let a = CGFloat(i) * (2.0 * .pi / CGFloat(total)), rad = (starInner != nil && i % 2 == 1) ? starInner! : r
            let pt = CGPoint(x: cos(a) * rad, y: sin(a) * rad); if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath(); return p
    }

    func boltPath(from a: CGPoint, to b: CGPoint, segs: Int, jitter: CGFloat, branch: Bool) -> CGPath {
        let p = CGMutablePath(), dx = b.x - a.x, dy = b.y - a.y, len = max(1, hypot(dx, dy)), nx = -dy / len, ny = dx / len
        var pts = [a]
        for i in 1..<segs {
            let t = CGFloat(i) / CGFloat(segs), off = CGFloat.random(in: -jitter...jitter) * sin(t * .pi)
            pts.append(CGPoint(x: a.x + dx * t + nx * off, y: a.y + dy * t + ny * off))
        }
        pts.append(b); p.move(to: pts[0]); pts.dropFirst().forEach { p.addLine(to: $0) }
        if branch && pts.count >= 4 {
            let r = pts[pts.count / 2], ang = atan2(dy, dx) + CGFloat.random(in: -0.9...0.9), bl = len * CGFloat.random(in: 0.28...0.48)
            p.move(to: r); p.addLine(to: CGPoint(x: r.x + cos(ang) * bl * 0.5, y: r.y + sin(ang) * bl * 0.5)); p.addLine(to: CGPoint(x: r.x + cos(ang) * bl, y: r.y + sin(ang) * bl))
        }
        return p
    }

    func webPath(r: CGFloat, spokes: Int, rings: Int) -> CGPath {
        let p = CGMutablePath(), step = 2.0 * .pi / CGFloat(spokes)
        let angles = (0..<spokes).map { CGFloat($0) * step + ($0 % 2 == 0 ? 0.06 : -0.05) * step }
        for a in angles { let l = r * (0.96 + 0.1 * abs(sin(a * 2.3))); p.move(to: .zero); p.addLine(to: CGPoint(x: cos(a) * l, y: sin(a) * l)) }
        for ri in 1...rings {
            let rad = r * (0.18 + 0.78 * pow(CGFloat(ri) / CGFloat(rings), 1.05))
            for i in 0..<spokes {
                let p0 = CGPoint(x: cos(angles[i]) * rad, y: sin(angles[i]) * rad), p1 = CGPoint(x: cos(angles[(i + 1) % spokes]) * rad, y: sin(angles[(i + 1) % spokes]) * rad)
                p.move(to: p0); p.addQuadCurve(to: p1, control: CGPoint(x: (p0.x + p1.x) * 0.43, y: (p0.y + p1.y) * 0.43))
            }
        }
        return p
    }

    private static func radialSprite(_ size: Int, _ a0: CGFloat, _ mid: CGFloat, _ a1: CGFloat) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let grad = CGGradient(colorsSpace: cs, colors: [NSColor(calibratedWhite: 1, alpha: a0).cgColor, NSColor(calibratedWhite: 1, alpha: a1).cgColor, NSColor(calibratedWhite: 1, alpha: 0).cgColor] as CFArray, locations: [0, mid, 1]) else { return nil }
        let c = CGPoint(x: CGFloat(size) * 0.5, y: CGFloat(size) * 0.5)
        ctx.drawRadialGradient(grad, startCenter: c, startRadius: 0, endCenter: c, endRadius: c.x, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        return ctx.makeImage()
    }
}

// MARK: - Primitive Render Engine

@MainActor
enum StageFXPrimitiveEngine {
    private static var k: StageFXDrawKit { .shared }

    static func render(spec: StageFXSpec, in ctx: StageFXRenderContext) -> StageFXSession {
        let session = StageFXSession()
        let p = StageFXDrawKit.parseHex(spec.primaryColorHex) ?? NSColor(calibratedRed: 0.22, green: 0.74, blue: 0.97, alpha: 1)
        let s = StageFXDrawKit.parseHex(spec.secondaryColorHex) ?? (p.blended(withFraction: 0.65, of: .white) ?? .white)

        switch spec.primitive {
        case .beam:
            switch spec.variant {
            case .wave: renderWaveBeam(spec, p, s, ctx, session)
            case .contrail: renderContrail(spec, p, s, ctx, session)
            case .tether, .silkTether: renderTether(spec, p, s, spec.variant == .silkTether, ctx, session)
            default: renderStraightBeam(spec, p, s, ctx, session)
            }
        case .arcBurst: renderArcBurst(spec, p, s, ctx, session)
        case .webSplat: renderWebSplat(spec, p, s, ctx, session)
        case .slashCombo:
            spec.variant == .groundWave ? renderGroundWave(spec, p, s, ctx, session) : renderSlashCombo(spec, p, s, ctx, session)
        case .radarScan: renderRadarScan(spec, p, s, ctx, session)
        case .pulseRing:
            let center = CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.midY)
            if spec.variant == .vortex {
                spawnVortexBurst(in: ctx.root, at: center, primary: p, secondary: s, radius: max(ctx.petFrame.width, ctx.petFrame.height) * 0.62, isArrival: false, session: session)
            } else if spec.variant == .groundShockwave {
                spawnGroundShockwave(in: ctx.root, at: CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.minY + ctx.petFrame.height * 0.08), primary: p, span: max(220, ctx.petFrame.width * 1.45), session: session)
            } else {
                spawnPulseRing(in: ctx.root, at: center, primary: p, scaleMax: 3.2 * CGFloat(spec.intensity))
                let fl = k.glow(at: center, r: 90, inner: s.withAlphaComponent(0.9), mid: p.withAlphaComponent(0.5))
                ctx.root.addSublayer(fl); k.fade(fl, duration: min(0.85, spec.durationSec), in: 0.05, out: 0.45)
            }
        case .particleBurst:
            spec.variant == .risingPillar ? renderRisingPillar(spec, p, s, ctx, session) : renderParticleOrbs(spec, p, s, ctx, session)
        case .screenTint:
            let wash = CALayer(); wash.frame = CGRect(origin: .zero, size: ctx.screenSize)
            wash.backgroundColor = p.withAlphaComponent(min(0.48, 0.28 * spec.intensity)).cgColor; wash.opacity = 0
            ctx.root.addSublayer(wash); k.fade(wash, duration: spec.durationSec, in: 0.14, out: 0.38)
            let halo = k.glow(at: CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.midY), r: max(180, ctx.petFrame.width * 1.4), inner: s.withAlphaComponent(0.32), mid: p.withAlphaComponent(0.14))
            halo.opacity = 0; ctx.root.addSublayer(halo); k.fade(halo, duration: spec.durationSec, in: 0.12, out: 0.42)
        }

        if let text = spec.label?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            let lbl = CATextLayer(); lbl.string = text; lbl.fontSize = 18; lbl.alignmentMode = .center; lbl.foregroundColor = NSColor.white.cgColor
            lbl.shadowColor = p.cgColor; lbl.shadowRadius = 10; lbl.shadowOpacity = 1; lbl.shadowOffset = .zero; lbl.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
            let w: CGFloat = min(320, max(120, CGFloat(text.count) * 14 + 32))
            lbl.frame = CGRect(x: ctx.petFrame.midX - w * 0.5, y: min(ctx.visibleLocal.maxY - 44, ctx.petFrame.maxY + 26), width: w, height: 28)
            lbl.opacity = 0; ctx.root.addSublayer(lbl); k.fade(lbl, duration: min(1.8, spec.durationSec), in: 0.12, out: 0.40)
        }
        return session
    }

    // MARK: Beam Renderers

    private static func renderStraightBeam(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let dir = ctx.openDir, dur = spec.durationSec, sc = CGFloat(spec.intensity)
        let origin = CGPoint(x: ctx.petFrame.midX + dir * ctx.petFrame.width * 0.08, y: ctx.petFrame.minY + ctx.petFrame.height * 0.56)
        let tip = ctx.clamp(CGPoint(x: origin.x + dir * min(850, max(520, ctx.openRoom(dir: dir) * 0.88)), y: origin.y + min(90, max(-60, (ctx.visibleLocal.midY - origin.y) * 0.22 + 24))))
        let path = CGMutablePath(); path.move(to: origin); path.addLine(to: tip)

        let oGlow = k.glow(at: origin, r: 66 * sc, inner: s.withAlphaComponent(0.95), mid: p.withAlphaComponent(0.6))
        ctx.root.addSublayer(oGlow); k.fade(oGlow, duration: dur, in: 0.12, out: 0.28)
        k.basic(oGlow, key: "transform.scale", from: 0.55, to: 1.18, duration: 0.22, timing: .easeInEaseOut, autoreverse: true, repeatCount: Float(dur / 0.22))

        for (l, bw, pw) in [(k.stroke(path, color: p.withAlphaComponent(0.34), width: 58 * sc, glow: p, glowR: 24), 52 * sc, 70 * sc),
                            (k.stroke(path, color: p.blended(withFraction: 0.25, of: .white)?.withAlphaComponent(0.85) ?? p, width: 22 * sc, glow: p, glowR: 14), 20 * sc, 28 * sc),
                            (k.stroke(path, color: s, width: 9 * sc, glow: s, glowR: 6), 8 * sc, 12 * sc)] {
            ctx.root.addSublayer(l); k.basic(l, key: "strokeEnd", from: 0.0, to: 1.0, duration: 0.14)
            l.add(k.keyAnim("lineWidth", values: [bw * 0.35, pw, bw, pw * 0.94, bw, 0], times: [0, 0.14, 0.32, 0.62, 0.86, 1], duration: dur), forKey: "w")
            k.fade(l, duration: dur, in: 0.06, out: 0.22)
        }
        let ang = atan2(tip.y - origin.y, tip.x - origin.x)
        for i in 0..<max(2, min(8, spec.count ?? 5)) {
            let rl = k.stroke(CGPath(ellipseIn: CGRect(x: -10, y: -24, width: 20, height: 48), transform: nil), color: s.withAlphaComponent(0.88), width: 2.3, glow: p, glowR: 8)
            rl.position = origin; rl.opacity = 0; rl.setAffineTransform(CGAffineTransform(rotationAngle: ang)); ctx.root.addSublayer(rl)
            k.addGroup(rl, [k.basicAnim("position", from: origin, to: tip), k.keyAnim("opacity", values: [0, 0.95, 0.85, 0], times: [0, 0.15, 0.8, 1])], duration: min(0.42, dur * 0.3), delay: 0.07 + Double(i) * dur * 0.14, key: "r")
        }
        let tGlow = k.glow(at: tip, r: 88 * sc, inner: s.withAlphaComponent(0.98), mid: p.withAlphaComponent(0.68)); tGlow.opacity = 0
        ctx.root.addSublayer(tGlow); k.fade(tGlow, delay: 0.11, duration: max(0.3, dur - 0.14), in: 0.08, out: 0.30)
        let em = k.emitter(at: tip, cells: [k.cell(k.sharpSpark, rate: Float(90 * spec.intensity), life: 0.52, vel: 250, scale: 0.40, color: p, yAcc: -280, lon: ang + .pi, range: .pi * 0.9)])
        em.birthRate = 0; ctx.root.addSublayer(em); session.track(em)
        session.schedule(after: 0.11) { em.birthRate = 1 }; session.schedule(after: max(0.25, dur - 0.32)) { em.birthRate = 0 }
    }

    private static func renderWaveBeam(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let dir = ctx.openDir, dur = spec.durationSec
        let origin = CGPoint(x: ctx.petFrame.midX + dir * ctx.petFrame.width * 0.14, y: ctx.petFrame.minY + ctx.petFrame.height * 0.56)
        let tip = ctx.clamp(CGPoint(x: origin.x + dir * min(750, max(480, ctx.openRoom(dir: dir) * 0.84)), y: origin.y + 16), insetY: 48)
        let sigil = k.stroke(k.polygon(sides: 6, r: 34), color: p.withAlphaComponent(0.88), width: 2.2, glow: p, glowR: 10)
        sigil.position = origin; ctx.root.addSublayer(sigil)
        k.basic(sigil, key: "transform.rotation.z", from: 0.0, to: Double.pi * 2 * Double(dir), duration: 1.6, timing: .linear, repeatCount: .infinity)
        k.fade(sigil, duration: dur, in: 0.12, out: 0.28, peak: 0.90)

        let mist = k.stroke(color: p.withAlphaComponent(0.26), width: 52, glow: nil)
        let ribA = k.stroke(color: p.withAlphaComponent(0.92), width: 10.5, glow: nil)
        let ribB = k.stroke(color: s.withAlphaComponent(0.88), width: 6.5, glow: nil)
        [mist, ribA, ribB].forEach { ctx.root.addSublayer($0) }

        let em = k.emitter(at: CGPoint(x: (origin.x + tip.x) * 0.5, y: (origin.y + tip.y) * 0.5), size: CGSize(width: abs(tip.x - origin.x) * 0.85, height: 34), shape: .rectangle, cells: [
            k.cell(k.softOrb, rate: Float(50 * spec.intensity), life: 0.85, vel: 65, scale: 0.36, color: p, yAcc: 35),
            k.cell(k.mistPuff, rate: Float(26 * spec.intensity), life: 0.95, vel: 40, scale: 0.72, color: p.withAlphaComponent(0.65)),
        ])
        ctx.root.addSublayer(em); session.track(em); session.schedule(after: max(0.3, dur - 0.36)) { em.birthRate = 0 }

        let dx = tip.x - origin.x, dy = tip.y - origin.y, len = max(1, hypot(dx, dy)), nx = -dy / len, ny = dx / len
        var phase: CGFloat = 0
        session.startTimer(fps: 24, duration: dur) { elapsed in
            phase += 0.60; let prog = max(0, min(1, elapsed / max(0.1, dur))), ext = CGFloat(min(1, elapsed / 0.24))
            let op = Float(prog > 0.78 ? max(0, 1 - (prog - 0.78) / 0.22) : 1)
            let pA = CGMutablePath(), pB = CGMutablePath(), pM = CGMutablePath()
            for i in 0...36 {
                let u = CGFloat(i) / 36 * ext, bx = origin.x + dx * u, by = origin.y + dy * u, env = sin(u * .pi * 0.92) * 30 + u * 12
                let w1 = sin(u * .pi * 5.2 - phase) * env, w2 = sin(u * .pi * 5.2 - phase + .pi) * env * 0.85
                let a = CGPoint(x: bx + nx * w1, y: by + ny * w1), b = CGPoint(x: bx + nx * w2, y: by + ny * w2), m = CGPoint(x: bx + nx * w1 * 0.25, y: by + ny * w1 * 0.25)
                if i == 0 { pA.move(to: a); pB.move(to: b); pM.move(to: m) } else { pA.addLine(to: a); pB.addLine(to: b); pM.addLine(to: m) }
            }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            ribA.path = pA; ribB.path = pB; mist.path = pM; ribA.opacity = op; ribB.opacity = op; mist.opacity = op
            CATransaction.commit()
        }
    }

    private static func renderContrail(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        var pts = [CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.minY + ctx.petFrame.height * 0.30)]
        let bloom = k.stroke(color: p.withAlphaComponent(0.36), width: 28, glow: p, glowR: 16)
        let core = k.stroke(color: NSColor(calibratedRed: 0.88, green: 0.97, blue: 1, alpha: 0.92), width: 7.5, glow: p, glowR: 8)
        ctx.root.addSublayer(bloom); ctx.root.addSublayer(core)
        let em = k.emitter(at: pts[0], size: CGSize(width: 12, height: 12), shape: .circle, cells: [
            k.cell(k.softOrb, rate: 72, life: 0.48, vel: 95, scale: 0.40, color: p),
            k.cell(k.sharpSpark, rate: 45, life: 0.40, vel: 140, scale: 0.30, color: s, yAcc: -120),
        ])
        ctx.root.addSublayer(em); session.track(em)
        spawnPulseRing(in: ctx.root, at: CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.midY), primary: p, scaleMax: 3.1)
        session.onUpdatePetFrame = { f, fa in
            let pt = CGPoint(x: f.midX - CGFloat(fa) * f.width * 0.10, y: f.minY + f.height * 0.30)
            if let last = pts.last, hypot(pt.x - last.x, pt.y - last.y) < 3 { return }
            pts.append(pt); if pts.count > 26 { pts.removeFirst(pts.count - 26) }
            let path = k.smoothPath(pts)
            CATransaction.begin(); CATransaction.setDisableActions(true); bloom.path = path; core.path = path; em.emitterPosition = pt; CATransaction.commit()
        }
        session.schedule(after: max(0.3, spec.durationSec - 0.45)) {
            em.birthRate = 0; [bloom, core].forEach { k.basic($0, key: "opacity", from: $0.presentation()?.opacity ?? $0.opacity, to: 0.0, duration: 0.45) }
        }
    }

    private static func renderTether(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ isSilk: Bool, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let dir = ctx.openDir
        let anchor = ctx.customAnchor ?? CGPoint(x: min(max(ctx.petFrame.midX + dir * min(380, ctx.openRoom(dir: dir) * 0.62), ctx.visibleLocal.minX + 32), ctx.visibleLocal.maxX - 32), y: ctx.visibleLocal.maxY - 2)
        let handOf: (CGRect, Int) -> CGPoint = { f, fa in CGPoint(x: f.midX + CGFloat(fa) * f.width * 0.12, y: f.minY + f.height * 0.72) }
        let latch = k.stroke(isSilk ? k.polygon(sides: 7, r: 13, starInner: 7.5) : CGPath(ellipseIn: CGRect(x: -9, y: -9, width: 18, height: 18), transform: nil),
                             color: isSilk ? .white : p, width: isSilk ? 1.4 : 2.2, glow: isSilk ? .white : p, glowR: 10, fill: isSilk ? NSColor(calibratedWhite: 0.98, alpha: 0.85) : p.withAlphaComponent(0.35))
        latch.position = anchor; ctx.root.addSublayer(latch); k.fade(latch, delay: 0.12, duration: max(0.3, spec.durationSec - 0.12), in: 0.06, out: 0.22, peak: 0.95)
        let outer = k.stroke(color: isSilk ? s.withAlphaComponent(0.45) : p.withAlphaComponent(0.55), width: isSilk ? 4.4 : 6, glow: isSilk ? .white : p, glowR: isSilk ? 5 : 10)
        let core = k.stroke(color: isSilk ? .white : s, width: 2.2); ctx.root.addSublayer(outer); ctx.root.addSublayer(core)
        let em = k.emitter(at: handOf(ctx.petFrame, ctx.facing), cells: [k.cell(isSilk ? k.softOrb : k.sharpSpark, rate: isSilk ? 26 : 64, life: 0.40, vel: isSilk ? 75 : 170, scale: isSilk ? 0.20 : 0.32, color: isSilk ? .white : p, yAcc: isSilk ? -40 : -200)])
        ctx.root.addSublayer(em); session.track(em)
        let update: (CGRect, Int) -> Void = { f, fa in
            let hand = handOf(f, fa), path = CGMutablePath(); path.move(to: hand)
            if isSilk { path.addQuadCurve(to: anchor, control: CGPoint(x: (hand.x + anchor.x) * 0.5 - (anchor.x - hand.x) * 0.04, y: (hand.y + anchor.y) * 0.5)) } else { path.addLine(to: anchor) }
            CATransaction.begin(); CATransaction.setDisableActions(true); outer.path = path; core.path = path; em.emitterPosition = hand; CATransaction.commit()
        }
        update(ctx.petFrame, ctx.facing); session.onUpdatePetFrame = update
        [outer, core].forEach { k.basic($0, key: "strokeEnd", from: 0.0, to: 1.0, duration: 0.14) }
        session.schedule(after: max(0.35, spec.durationSec * (isSilk ? 0.88 : 0.62))) {
            em.birthRate = 0; [outer, core].forEach { k.basic($0, key: "opacity", from: 1.0, to: 0.0, duration: 0.22) }
        }
    }

    // MARK: Arc Burst, Web Splat, Slash Combo & Ground Wave

    private static func renderArcBurst(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        var frame = ctx.petFrame; let dur = spec.durationSec
        let aura = k.glow(at: CGPoint(x: frame.midX, y: frame.midY), r: max(110, frame.width * 0.78), inner: s.withAlphaComponent(0.35), mid: p.withAlphaComponent(0.28))
        ctx.root.addSublayer(aura); k.fade(aura, duration: dur, in: 0.08, out: 0.25, peak: 0.92)
        k.basic(aura, key: "transform.scale", from: 0.85, to: 1.18, duration: 0.14, timing: .easeInEaseOut, autoreverse: true, repeatCount: Float(dur / 0.14))
        let pairs = (0..<max(3, min(8, spec.count ?? 5))).map { _ -> (CAShapeLayer, CAShapeLayer) in
            let o = k.stroke(color: p.withAlphaComponent(0.62), width: 7, glow: p, glowR: 12), c = k.stroke(color: s, width: 1.9)
            ctx.root.addSublayer(o); ctx.root.addSublayer(c); return (o, c)
        }
        let em = k.emitter(at: CGPoint(x: frame.midX, y: frame.midY), size: CGSize(width: frame.width * 0.75, height: frame.height * 0.75), shape: .rectangle, cells: [
            k.cell(k.sharpSpark, rate: Float(65 * spec.intensity), life: 0.34, vel: 175, scale: 0.32, color: s, yAcc: -160)
        ])
        ctx.root.addSublayer(em); session.track(em); session.schedule(after: max(0.25, dur - 0.28)) { em.birthRate = 0 }
        session.onUpdatePetFrame = { f, _ in frame = f; em.emitterPosition = CGPoint(x: f.midX, y: f.midY) }
        session.startTimer(fps: 22, duration: dur) { elapsed in
            let prog = max(0, min(1, elapsed / max(0.1, dur))), fade: Float = prog > 0.8 ? Float(max(0, 1 - (prog - 0.8) / 0.2)) : 1
            let c = CGPoint(x: frame.midX, y: frame.midY), r = max(frame.width, frame.height) * 0.48
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for (i, (o, core)) in pairs.enumerated() {
                let a = CGFloat.random(in: 0...(2 * .pi)), sw = CGFloat.random(in: 0.75...1.95) * (i % 2 == 0 ? 1 : -1)
                let p0 = CGPoint(x: c.x + cos(a) * r * CGFloat.random(in: 0.32...0.68), y: c.y + sin(a) * r * CGFloat.random(in: 0.32...0.68))
                let p1 = CGPoint(x: c.x + cos(a + sw) * r * CGFloat.random(in: 0.92...1.52), y: c.y + sin(a + sw) * r * CGFloat.random(in: 0.92...1.52))
                let bolt = k.boltPath(from: p0, to: p1, segs: 7, jitter: 22, branch: i < 3)
                o.path = bolt; core.path = bolt; let fl = Float.random(in: 0.72...1) * fade; o.opacity = fl; core.opacity = fl
            }
            CATransaction.commit()
        }
    }

    private static func renderWebSplat(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let dir = ctx.openDir, silk = p.blended(withFraction: 0.5, of: .white) ?? .white
        let origin = CGPoint(x: ctx.petFrame.midX + dir * ctx.petFrame.width * 0.14, y: ctx.petFrame.minY + ctx.petFrame.height * 0.56)
        let target = ctx.clamp(CGPoint(x: origin.x + dir * min(640, max(360, ctx.openRoom(dir: dir) * 0.72)), y: origin.y + CGFloat.random(in: 70...170)), insetX: 120, insetY: 130)
        for (i, off) in [CGPoint.zero, CGPoint(x: -22 * dir, y: 26), CGPoint(x: 18 * dir, y: -20)].enumerated() {
            let end = CGPoint(x: target.x + off.x, y: target.y + off.y)
            let path = CGMutablePath(); path.move(to: origin); path.addQuadCurve(to: end, control: CGPoint(x: (origin.x + end.x) * 0.5, y: (origin.y + end.y) * 0.5 + CGFloat(i - 1) * 18))
            let st = k.stroke(path, color: silk.withAlphaComponent(0.95), width: i == 0 ? 3.2 : 2.2, glow: .white, glowR: 6); st.strokeEnd = 0; ctx.root.addSublayer(st)
            k.addGroup(st, [k.basicAnim("strokeEnd", from: 0, to: 1, duration: 0.14), k.basicAnim("strokeStart", from: 0, to: 1, duration: 0.16, beginOffset: 0.19, timing: .easeIn)], duration: 0.38, delay: Double(i) * 0.09, key: "whip")
        }
        let decalDur = max(0.8, spec.durationSec - 0.13), r: CGFloat = 108 * CGFloat(spec.intensity)
        let box = CALayer(); box.position = target; box.opacity = 0; ctx.root.addSublayer(box)
        box.addSublayer(k.glow(at: .zero, r: r * 1.05, inner: NSColor(calibratedWhite: 1, alpha: 0.24), mid: s.withAlphaComponent(0.12)))
        box.addSublayer(k.stroke(k.webPath(r: r, spokes: spec.count ?? 9, rings: 5), color: silk.withAlphaComponent(0.86), width: 2))
        box.addSublayer(k.stroke(k.polygon(sides: 7, r: 13, starInner: 7.5), color: .white, width: 1.2, fill: silk.withAlphaComponent(0.82)))
        box.add(k.keyAnim("transform.scale", values: [0.12, 1.08, 0.97, 1, 1.03], times: [0, 0.1, 0.16, 0.24, 1], duration: decalDur, delay: 0.13), forKey: "pop")
        k.fade(box, delay: 0.13, duration: decalDur, in: 0.06, out: 0.55, peak: 0.92)
        let drop = k.emitter(at: target, size: CGSize(width: 18, height: 18), shape: .circle, cells: [k.cell(k.softOrb, rate: 55, life: 0.45, vel: 170, scale: 0.24, color: silk, yAcc: -180)])
        drop.birthRate = 0; ctx.root.addSublayer(drop); session.track(drop)
        session.schedule(after: 0.13) { drop.birthRate = 1 }; session.schedule(after: 0.31) { drop.birthRate = 0 }
    }

    private static func renderSlashCombo(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let dir = ctx.openDir, white = NSColor(calibratedRed: 0.99, green: 0.94, blue: 1, alpha: 1), dur = max(1.8, spec.durationSec)
        let target = ctx.clamp(CGPoint(x: ctx.petFrame.midX + dir * min(290, max(160, ctx.openRoom(dir: dir) * 0.48)), y: ctx.petFrame.midY + 26), insetX: 160, insetY: 160)
        let dim = CALayer(); dim.frame = CGRect(origin: .zero, size: ctx.screenSize)
        dim.backgroundColor = (p.blended(withFraction: 0.85, of: .black) ?? .black).withAlphaComponent(0.42).cgColor; dim.opacity = 0
        ctx.root.addSublayer(dim); k.fade(dim, duration: dur, in: 0.10, out: 0.45)

        let origin = CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.midY)
        let fl = k.glow(at: origin, r: 165, inner: white.withAlphaComponent(0.95), mid: p.withAlphaComponent(0.65)); ctx.root.addSublayer(fl); k.fade(fl, duration: 0.42, in: 0.04, out: 0.28)
        spawnPulseRing(in: ctx.root, at: origin, primary: p, scaleMax: 3.4)

        let beats: [(Double, CGFloat, CGFloat, CGPoint, NSColor)] = [
            (0.24, -34 * dir, 340, CGPoint(x: -28, y: 36), p), (0.42, 38 * dir, 360, CGPoint(x: 30, y: -12), s),
            (0.60, -14 * dir, 400, CGPoint(x: -12, y: 16), p), (0.78, 52 * dir, 380, CGPoint(x: 18, y: 22), s), (0.96, -56 * dir, 440, CGPoint(x: 0, y: -6), p),
        ]
        for (delay, deg, len, off, col) in beats.prefix(max(1, min(beats.count, spec.count ?? beats.count))) {
            let rad = deg * .pi / 180, dx = cos(rad) * len * 0.5, dy = sin(rad) * len * 0.5, nx = -sin(rad), ny = cos(rad), c = CGPoint(x: target.x + off.x, y: target.y + off.y)
            for claw in -1...1 {
                let sp = CGFloat(claw) * 18, sc: CGFloat = claw == 0 ? 1 : 0.84, path = CGMutablePath()
                path.move(to: CGPoint(x: c.x - dx * sc + nx * sp, y: c.y - dy * sc + ny * sp))
                path.addQuadCurve(to: CGPoint(x: c.x + dx * sc + nx * sp, y: c.y + dy * sc + ny * sp), control: CGPoint(x: c.x + nx * (sp + 26), y: c.y + ny * (sp + 26)))
                for l in [k.stroke(path, color: col.withAlphaComponent(0.95), width: claw == 0 ? 11 : 7.5, glow: col, glowR: 16), k.stroke(path, color: white, width: claw == 0 ? 3.8 : 2.4)] {
                    l.strokeEnd = 0; l.opacity = 0; ctx.root.addSublayer(l); k.basic(l, key: "strokeEnd", from: 0.0, to: 1.0, duration: 0.11, delay: delay); k.fade(l, delay: delay, duration: 0.52, in: 0.03, out: 0.30)
                }
            }
        }
        session.schedule(after: min(1.16, dur * 0.56)) {
            spawnPulseRing(in: ctx.root, at: target, primary: p, scaleMax: 4.4); spawnPulseRing(in: ctx.root, at: target, primary: s, scaleMax: 3.0)
            let cf = k.glow(at: target, r: 220, inner: white.withAlphaComponent(0.98), mid: p.withAlphaComponent(0.75)); ctx.root.addSublayer(cf); k.fade(cf, duration: 0.72, in: 0.04, out: 0.52)
            let col = makeColumn(base: CGPoint(x: target.x, y: max(ctx.visibleLocal.minY + 12, target.y - 120)), w: 132, h: min(520, ctx.visibleLocal.height * 0.56), primary: p, secondary: white)
            ctx.root.addSublayer(col); col.add(k.keyAnim("transform.scale.y", values: [0.1, 1.15, 0.95, 0.2], times: [0, 0.2, 0.55, 1], duration: 0.76), forKey: "b"); k.fade(col, duration: 0.78, in: 0.04, out: 0.48, peak: 0.95)
            let em = k.emitter(at: target, size: CGSize(width: 48, height: 48), shape: .circle, cells: [
                k.cell(k.softOrb, rate: 170, life: 0.82, vel: 310, scale: 0.58, color: p, yAcc: 90),
                k.cell(k.sharpSpark, rate: 210, life: 0.88, vel: 420, scale: 0.32, color: white, yAcc: -120),
            ])
            ctx.root.addSublayer(em); session.track(em); session.schedule(after: 0.18) { em.birthRate = 0 }
        }
    }

    private static func renderGroundWave(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let dir = ctx.openDir, white = NSColor(calibratedRed: 0.98, green: 0.92, blue: 1, alpha: 1)
        let sx = ctx.petFrame.midX + dir * ctx.petFrame.width * 0.22, gy = max(ctx.visibleLocal.minY + 14, ctx.petFrame.minY + ctx.petFrame.height * 0.06)
        let ex = min(max(sx + dir * min(900, max(500, ctx.openRoom(dir: dir) * 0.90)), ctx.visibleLocal.minX + 36), ctx.visibleLocal.maxX - 36)
        let total = max(1.3, spec.durationSec), travel = min(1.05, max(0.62, total * 0.52))
        let pts = (0...26).map { i -> (CGPoint, CGPoint) in
            let f = CGFloat(i) / 26, x = sx + (ex - sx) * f, lick = abs(sin(f * .pi * 7.5)) * 56 + abs(cos(f * .pi * 13)) * 22, env = sin(f * .pi)
            return (CGPoint(x: x, y: gy + lick * (0.35 + 0.65 * env)), CGPoint(x: x, y: gy + lick * (0.20 + 0.42 * env)))
        }
        k.drawAndFade([k.stroke(k.smoothPath(pts.map(\.0)), color: s.withAlphaComponent(0.92), width: 14, glow: p, glowR: 18), k.stroke(k.smoothPath(pts.map(\.1)), color: white, width: 4.5)], in: ctx.root, draw: travel, clearDelay: travel * 0.28, clearDur: max(0.45, total - travel * 0.30), total: total)
        let em = k.emitter(at: CGPoint(x: sx, y: gy + 18), size: CGSize(width: 28, height: 22), shape: .rectangle, cells: [
            k.cell(k.softOrb, rate: 95, life: 0.58, vel: 155, scale: 0.60, color: p, yAcc: 260, lon: .pi * 0.5, range: .pi * 0.55),
            k.cell(k.sharpSpark, rate: 115, life: 0.70, vel: 230, scale: 0.28, color: white, yAcc: 180, lon: .pi * 0.5, range: .pi * 0.65),
        ])
        ctx.root.addSublayer(em); session.track(em); k.basic(em, key: "emitterPosition.x", from: sx, to: ex, duration: travel)
        spawnGroundShockwave(in: ctx.root, at: CGPoint(x: sx, y: gy), primary: p, span: max(180, ctx.petFrame.width * 1.15), session: session)
        session.schedule(after: travel) { em.birthRate = 0; spawnGroundShockwave(in: ctx.root, at: CGPoint(x: ex, y: gy), primary: s, span: 250, session: session) }
    }

    // MARK: Radar Scan, Pulse Rings & Particle Bursts

    private static func renderRadarScan(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let originOf: (CGRect, Int) -> CGPoint = { f, fa in CGPoint(x: f.minX + f.width * (fa > 0 ? 0.511 : 0.489), y: f.minY + f.height * (spec.anchor == .center ? 0.50 : 0.529)) }
        var origin = originOf(ctx.petFrame, ctx.facing), ray = max(ctx.petFrame.width, ctx.petFrame.height) * 2.5 * CGFloat(spec.intensity)
        let dur = max(1.6, spec.durationSec), aStart: CGFloat = (ctx.facing > 0 ? -22.0 : 166.0) * .pi / 180, aEnd: CGFloat = (ctx.facing > 0 ? 14.0 : 202.0) * .pi / 180
        let fan = CAGradientLayer(); fan.type = .radial; fan.frame = CGRect(x: origin.x - ray, y: origin.y - ray, width: ray * 2, height: ray * 2)
        fan.startPoint = CGPoint(x: 0.5, y: 0.5); fan.endPoint = CGPoint(x: 1, y: 1)
        fan.colors = [s.withAlphaComponent(0.36).cgColor, p.withAlphaComponent(0.24).cgColor, p.withAlphaComponent(0.09).cgColor, NSColor.clear.cgColor]; fan.locations = [0, 0.24, 0.72, 1]
        let mask = CAShapeLayer(); mask.fillColor = NSColor.white.cgColor; fan.mask = mask; ctx.root.addSublayer(fan)
        let arcs = k.stroke(color: p.withAlphaComponent(0.52), width: 1.4, glow: nil); arcs.lineDashPattern = [7, 6]
        let hair = k.stroke(color: p.withAlphaComponent(0.72), width: 1.25, glow: nil)
        let edgeGlow = k.stroke(color: p.withAlphaComponent(0.28), width: 6.5, glow: nil)
        let edge = k.stroke(color: s.withAlphaComponent(0.94), width: 2.4, glow: nil)
        [arcs, hair, edgeGlow, edge].forEach { ctx.root.addSublayer($0) }
        let lens = k.glow(at: origin, r: 14, inner: s.withAlphaComponent(0.98), mid: p.withAlphaComponent(0.75))
        ctx.root.addSublayer(lens); k.fade(lens, duration: dur, in: 0.06, out: 0.26)
        k.basic(lens, key: "transform.scale", from: 0.82, to: 1.18, duration: 0.20, timing: .easeInEaseOut, autoreverse: true, repeatCount: Float(dur / 0.20))

        session.onUpdatePetFrame = { f, fa in
            origin = originOf(f, fa); ray = max(f.width, f.height) * 2.5 * CGFloat(spec.intensity)
            CATransaction.begin(); CATransaction.setDisableActions(true); lens.position = origin; fan.frame = CGRect(x: origin.x - ray, y: origin.y - ray, width: ray * 2, height: ray * 2); CATransaction.commit()
        }
        let half: CGFloat = .pi / 12.0 // strict 30° cone
        session.startTimer(fps: 24, duration: dur) { elapsed in
            let t = max(0, min(1, elapsed / max(0.2, dur))), alpha = Float(min(1, elapsed / 0.08) * (t > 0.85 ? max(0, 1 - (t - 0.85) / 0.15) : 1))
            let midA = aStart + (aEnd - aStart) * (0.5 - 0.5 * cos(CGFloat(t) * .pi * 2.5)), lA = midA - half, rA = midA + half
            let mc = CGPoint(x: ray, y: ray), mP = CGMutablePath(); mP.move(to: mc); mP.addArc(center: mc, radius: ray, startAngle: lA, endAngle: rA, clockwise: false); mP.closeSubpath()
            let aP = CGMutablePath(), bf = CGFloat((elapsed * 0.72).truncatingRemainder(dividingBy: 1))
            for i in 0..<2 {
                let rad = ray * (0.18 + ((bf + CGFloat(i) * 0.5).truncatingRemainder(dividingBy: 1)) * 0.74)
                aP.move(to: CGPoint(x: origin.x + cos(lA) * rad, y: origin.y + sin(lA) * rad)); aP.addArc(center: origin, radius: rad, startAngle: lA, endAngle: rA, clockwise: false)
            }
            let hA = midA + sin(CGFloat(elapsed) * 7.5) * half * 0.74
            let hP = CGMutablePath(); hP.move(to: origin); hP.addLine(to: CGPoint(x: origin.x + cos(hA) * ray * 0.96, y: origin.y + sin(hA) * ray * 0.96))
            let bP = CGMutablePath(); bP.move(to: origin); bP.addLine(to: CGPoint(x: origin.x + cos(lA) * ray, y: origin.y + sin(lA) * ray)); bP.move(to: origin); bP.addLine(to: CGPoint(x: origin.x + cos(rA) * ray, y: origin.y + sin(rA) * ray))
            CATransaction.begin(); CATransaction.setDisableActions(true)
            mask.path = mP; arcs.path = aP; hair.path = hP; edgeGlow.path = bP; edge.path = bP; fan.opacity = alpha; arcs.opacity = alpha * 0.85; hair.opacity = alpha * 0.80; edgeGlow.opacity = alpha; edge.opacity = alpha
            CATransaction.commit()
        }
    }

    static func spawnPulseRing(in root: CALayer, at center: CGPoint, primary: NSColor, scaleMax: CGFloat) {
        let ring = k.stroke(CGPath(ellipseIn: CGRect(x: -36, y: -22, width: 72, height: 44), transform: nil), color: NSColor(calibratedRed: 0.92, green: 0.98, blue: 1, alpha: 0.92), width: 4.5, glow: primary, glowR: 14)
        ring.position = center; root.addSublayer(ring); k.expandRing(ring, from: 0.25, to: scaleMax, duration: 0.56)
    }

    static func spawnVortexBurst(in root: CALayer, at center: CGPoint, primary: NSColor, secondary: NSColor, radius: CGFloat, isArrival: Bool, session: StageFXSession) {
        let dur = 0.78, neb = k.glow(at: center, r: radius * 1.15, inner: secondary.withAlphaComponent(0.92), mid: primary.withAlphaComponent(0.68))
        root.addSublayer(neb); k.addGroup(neb, [k.keyAnim("transform.scale", values: isArrival ? [1.35, 0.95, 0.4] : [0.25, 1.25, 0.55], times: [0, 0.35, 1]), k.keyAnim("opacity", values: [0, 0.96, 0], times: [0, 0.22, 1])], duration: dur, key: "neb")
        for i in 0..<3 {
            let p = CGMutablePath(); p.addArc(center: .zero, radius: radius * (0.48 + CGFloat(i) * 0.26), startAngle: 0, endAngle: .pi * 1.45, clockwise: false)
            let arc = k.stroke(p, color: (i == 0 ? secondary : primary).withAlphaComponent(0.92), width: CGFloat(6 - Double(i) * 1.4), glow: primary, glowR: 14)
            arc.position = center; root.addSublayer(arc)
            k.addGroup(arc, [k.basicAnim("transform.rotation.z", from: Double(i) * 1.8, to: Double(i) * 1.8 + (i % 2 == 0 ? 1.0 : -1.0) * .pi * 3.4), k.basicAnim("transform.scale", from: isArrival ? 1.45 : 0.35, to: isArrival ? 0.45 : 1.55), k.keyAnim("opacity", values: [0, 0.95, 0], times: [0, 0.25, 1])], duration: dur, key: "arc")
        }
        let em = k.emitter(at: center, size: CGSize(width: radius * 0.55, height: radius * 0.55), shape: .circle, cells: [
            k.cell(k.mistPuff, rate: 58, life: 0.65, vel: 130, scale: 0.85, color: primary.withAlphaComponent(0.75)),
            k.cell(k.softOrb, rate: 72, life: 0.58, vel: 185, scale: 0.35, color: secondary),
        ])
        root.addSublayer(em); session.track(em); session.schedule(after: 0.24) { em.birthRate = 0 }
    }

    static func spawnGroundShockwave(in root: CALayer, at foot: CGPoint, primary: NSColor, span: CGFloat, session: StageFXSession) {
        let r1 = k.stroke(CGPath(ellipseIn: CGRect(x: -span * 0.22, y: -span * 0.065, width: span * 0.44, height: span * 0.13), transform: nil), color: primary.withAlphaComponent(0.95), width: 5, glow: primary, glowR: 14)
        let r2 = k.stroke(CGPath(ellipseIn: CGRect(x: -span * 0.15, y: -span * 0.045, width: span * 0.30, height: span * 0.09), transform: nil), color: NSColor.white.withAlphaComponent(0.92), width: 3)
        r1.position = foot; r2.position = foot; root.addSublayer(r1); root.addSublayer(r2)
        k.expandRing(r1, from: 0.25, to: 2.65, duration: 0.68); k.expandRing(r2, from: 0.20, to: 2.1, duration: 0.49)
        let em = k.emitter(at: foot, size: CGSize(width: span * 0.3, height: 6), shape: .line, cells: [k.cell(k.sharpSpark, rate: 90, life: 0.50, vel: 220, scale: 0.34, color: primary, yAcc: -420, lon: .pi * 0.5, range: .pi * 0.75)])
        root.addSublayer(em); session.track(em); session.schedule(after: 0.15) { em.birthRate = 0 }
    }

    private static func renderParticleOrbs(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let center = CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.midY), dur = spec.durationSec
        let aura = k.glow(at: center, r: max(135, ctx.petFrame.width * 0.95), inner: s.withAlphaComponent(0.32), mid: p.withAlphaComponent(0.18))
        ctx.root.addSublayer(aura); k.fade(aura, duration: dur, in: 0.35, out: 0.55, peak: 0.95)
        for i in 0..<max(10, min(48, spec.count ?? 30)) {
            let sx = min(max(center.x + CGFloat.random(in: -300...300), ctx.visibleLocal.minX + 24), ctx.visibleLocal.maxX - 24)
            let sy = min(max(ctx.petFrame.minY + CGFloat.random(in: 10...(ctx.petFrame.height * 1.15)), ctx.visibleLocal.minY + 18), ctx.visibleLocal.maxY - 60)
            let ey = min(ctx.visibleLocal.maxY - 24, sy + CGFloat.random(in: 180...380)), r = CGFloat.random(in: 4.0...8.2)
            let orb = CALayer(); orb.frame = CGRect(x: sx - r, y: sy - r, width: r * 2, height: r * 2); orb.cornerRadius = r
            orb.backgroundColor = (i % 3 == 0 ? s : p).cgColor; orb.shadowColor = p.cgColor; orb.shadowRadius = r * 2.1; orb.shadowOpacity = 1; orb.shadowOffset = .zero; orb.opacity = 0; ctx.root.addSublayer(orb)
            let swA = CGFloat.random(in: -48...48), path = CGMutablePath(); path.move(to: CGPoint(x: sx, y: sy))
            path.addCurve(to: CGPoint(x: min(max(sx + CGFloat.random(in: -32...32), ctx.visibleLocal.minX + 20), ctx.visibleLocal.maxX - 20), y: ey), control1: CGPoint(x: sx + swA, y: sy + (ey - sy) * 0.35), control2: CGPoint(x: sx - swA * 0.7, y: sy + (ey - sy) * 0.72))
            let mv = CAKeyframeAnimation(keyPath: "position"); mv.path = path; mv.calculationMode = .paced
            let delay = Double.random(in: 0...(dur * 0.28))
            k.addGroup(orb, [mv, k.keyAnim("opacity", values: [0, 0.95, 0.35, 1, 0.45, 0], times: [0, 0.15, 0.38, 0.58, 0.80, 1]), k.keyAnim("transform.scale", values: [0.45, 1.15, 0.80, 1.22, 0.40], times: [0, 0.22, 0.48, 0.74, 1])], duration: max(1, dur - delay), delay: delay, timing: .easeInEaseOut, key: "orb")
        }
        let em = k.emitter(at: CGPoint(x: center.x, y: ctx.petFrame.minY + ctx.petFrame.height * 0.45), size: CGSize(width: min(440, ctx.visibleLocal.width * 0.45), height: ctx.petFrame.height * 0.8), shape: .rectangle, cells: [
            k.cell(k.softOrb, rate: Float(28 * spec.intensity), life: 1.6, vel: 42, scale: 0.22, color: s, yAcc: 24, lon: .pi * 0.5, range: .pi * 0.55)
        ])
        ctx.root.addSublayer(em); session.track(em); session.schedule(after: max(0.4, dur - 0.65)) { em.birthRate = 0 }
    }

    private static func renderRisingPillar(_ spec: StageFXSpec, _ p: NSColor, _ s: NSColor, _ ctx: StageFXRenderContext, _ session: StageFXSession) {
        let foot = CGPoint(x: ctx.petFrame.midX, y: max(ctx.visibleLocal.minY + 10, ctx.petFrame.minY + ctx.petFrame.height * 0.08))
        let h = max(280, min(660, ctx.visibleLocal.maxY - 24 - foot.y)), white = NSColor(calibratedRed: 0.98, green: 0.93, blue: 1, alpha: 1), dur = max(1.4, spec.durationSec), rise = min(0.55, max(0.32, dur * 0.28))
        spawnGroundShockwave(in: ctx.root, at: foot, primary: p, span: max(240, ctx.petFrame.width * 1.45), session: session)
        let col = makeColumn(base: foot, w: 84, h: h, primary: p, secondary: white); ctx.root.addSublayer(col)
        col.add(k.keyAnim("transform.scale.y", values: [0.05, 1.08, 0.98, 1.04, 0.15], times: [0, NSNumber(value: rise / dur), 0.55, 0.75, 1], duration: dur), forKey: "scY")
        k.fade(col, duration: dur, in: 0.06, out: 0.42, peak: 0.88)
        for helix in 0..<2 {
            let pts = (0...36).map { i -> CGPoint in let f = CGFloat(i) / 36, rad = (56 + 24 * sin(f * .pi)) * (1 - f * 0.25); return CGPoint(x: foot.x + sin(f * .pi * 5.2 + (helix == 0 ? 0 : .pi)) * rad, y: foot.y + h * f) }
            let path = k.smoothPath(pts)
            k.drawAndFade([k.stroke(path, color: (helix == 0 ? p : s).withAlphaComponent(0.95), width: helix == 0 ? 14 : 10, glow: p, glowR: 16), k.stroke(path, color: white, width: 3.8)], in: ctx.root, draw: rise, clearDelay: dur * 0.38, clearDur: dur * 0.58, total: dur)
        }
        let em = k.emitter(at: CGPoint(x: ctx.petFrame.midX, y: ctx.petFrame.midY), size: CGSize(width: max(68, ctx.petFrame.width * 0.42), height: 24), shape: .rectangle, cells: [
            k.cell(k.softOrb, rate: 105, life: 0.65, vel: 175, scale: 0.62, color: p, yAcc: 300, lon: .pi * 0.5, range: .pi * 0.42),
            k.cell(k.sharpSpark, rate: 130, life: 0.76, vel: 260, scale: 0.30, color: white, yAcc: 210, lon: .pi * 0.5, range: .pi * 0.55),
        ])
        ctx.root.addSublayer(em); session.track(em)
        session.onUpdatePetFrame = { f, _ in CATransaction.begin(); CATransaction.setDisableActions(true); em.emitterPosition = CGPoint(x: f.midX, y: f.minY + f.height * 0.36); CATransaction.commit() }
        session.schedule(after: max(0.45, dur - 0.50)) { em.birthRate = 0 }
    }

    private static func makeColumn(base: CGPoint, w: CGFloat, h: CGFloat, primary: NSColor, secondary: NSColor) -> CAGradientLayer {
        let g = CAGradientLayer(); g.frame = CGRect(x: base.x - w * 0.5, y: base.y, width: w, height: h)
        g.colors = [secondary.withAlphaComponent(0.92).cgColor, primary.withAlphaComponent(0.84).cgColor, primary.withAlphaComponent(0.45).cgColor, NSColor.clear.cgColor]
        g.locations = [0, 0.28, 0.72, 1]; g.startPoint = CGPoint(x: 0.5, y: 0); g.endPoint = CGPoint(x: 0.5, y: 1)
        g.cornerRadius = w * 0.42; g.anchorPoint = CGPoint(x: 0.5, y: 0); g.position = base
        g.shadowColor = primary.cgColor; g.shadowRadius = 26; g.shadowOpacity = 1; g.shadowOffset = .zero
        return g
    }
}
