#!/usr/bin/env swift
// Asset refiner, halo/white-fringe/hole/peek fixer, pixel-locked Nano Banana facial
// feather compositor, quantitative QA auditor, and dual-background QA sheet generator.
//
// Build (sandbox-safe module cache):
//   swiftc -O -module-cache-path /tmp/swift-module-cache scripts/fix_assets.swift -o /tmp/fix_assets
//
// Commands:
//   fix_assets --audit <packs_dir>
//   fix_assets --inspect <packs_dir>
//   fix_assets --fix-known <packs_dir>
//   fix_assets --compose-face <idle.png> <ref.jpg> <out.png> [--mode blink|mouth] [--roi x0,y0,x1,y1]
//   fix_assets --compose-all <packs_dir> <ref_dir>
//   fix_assets --qa-sheets <packs_dir> <out_dir>

import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Core RGBA Image Representation (Unpremultiplied Float [0,1])

struct RGBAImage {
    let width: Int
    let height: Int
    var r: [Float]
    var g: [Float]
    var b: [Float]
    var a: [Float]

    var count: Int { width * height }

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        let c = width * height
        self.r = [Float](repeating: 0, count: c)
        self.g = [Float](repeating: 0, count: c)
        self.b = [Float](repeating: 0, count: c)
        self.a = [Float](repeating: 0, count: c)
    }

    static func load(url: URL, resizeTo: (Int, Int)? = nil) -> RGBAImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return fromCGImage(cg, resizeTo: resizeTo)
    }

    static func fromCGImage(_ cg: CGImage, resizeTo: (Int, Int)? = nil) -> RGBAImage? {
        let w = resizeTo?.0 ?? cg.width
        let h = resizeTo?.1 ?? cg.height
        let cs = CGColorSpaceCreateDeviceRGB()
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var img = RGBAImage(width: w, height: h)
        for i in 0..<(w * h) {
            let off = i * 4
            let alpha = Float(bytes[off + 3]) / 255.0
            img.a[i] = alpha
            if alpha > 1e-4 {
                img.r[i] = min(1.0, (Float(bytes[off]) / 255.0) / alpha)
                img.g[i] = min(1.0, (Float(bytes[off + 1]) / 255.0) / alpha)
                img.b[i] = min(1.0, (Float(bytes[off + 2]) / 255.0) / alpha)
            }
        }
        return img
    }

    func toCGImage() -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<count {
            let alpha = clamp01(a[i])
            let off = i * 4
            if alpha > 1e-4 {
                bytes[off]     = UInt8(clamp01(r[i] * alpha) * 255.0 + 0.5)
                bytes[off + 1] = UInt8(clamp01(g[i] * alpha) * 255.0 + 0.5)
                bytes[off + 2] = UInt8(clamp01(b[i] * alpha) * 255.0 + 0.5)
                bytes[off + 3] = UInt8(alpha * 255.0 + 0.5)
            }
        }
        guard let ctx = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        return ctx.makeImage()
    }

    func savePNG(to url: URL) throws {
        guard let cg = toCGImage() else {
            throw NSError(domain: "fix_assets", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to build CGImage"])
        }
        try saveCGPNG(cg, to: url)
    }

    func sampleBilinear(x: Float, y: Float) -> (Float, Float, Float, Float) {
        let cx = max(0, min(Float(width - 1), x))
        let cy = max(0, min(Float(height - 1), y))
        let x0 = Int(floor(cx))
        let y0 = Int(floor(cy))
        let x1 = min(width - 1, x0 + 1)
        let y1 = min(height - 1, y0 + 1)
        let fx = cx - Float(x0)
        let fy = cy - Float(y0)
        let i00 = y0 * width + x0
        let i10 = y0 * width + x1
        let i01 = y1 * width + x0
        let i11 = y1 * width + x1
        let w00 = (1 - fx) * (1 - fy)
        let w10 = fx * (1 - fy)
        let w01 = (1 - fx) * fy
        let w11 = fx * fy
        return (
            r[i00]*w00 + r[i10]*w10 + r[i01]*w01 + r[i11]*w11,
            g[i00]*w00 + g[i10]*w10 + g[i01]*w01 + g[i11]*w11,
            b[i00]*w00 + b[i10]*w10 + b[i01]*w01 + b[i11]*w11,
            a[i00]*w00 + a[i10]*w10 + a[i01]*w01 + a[i11]*w11
        )
    }

    func distanceToBG(maxDist: Int = 8, bgAlphaThresh: Float = 0.05) -> [Int] {
        var dist = [Int](repeating: maxDist + 1, count: count)
        var q = [Int]()
        q.reserveCapacity(count / 3)
        for i in 0..<count {
            if a[i] <= bgAlphaThresh {
                dist[i] = 0
                q.append(i)
            }
        }
        var head = 0
        while head < q.count {
            let cur = q[head]; head += 1
            let d = dist[cur]
            if d >= maxDist { continue }
            let nd = d + 1
            let x = cur % width
            let y = cur / width
            if x > 0 && nd < dist[cur - 1] { dist[cur - 1] = nd; q.append(cur - 1) }
            if x + 1 < width && nd < dist[cur + 1] { dist[cur + 1] = nd; q.append(cur + 1) }
            if y > 0 && nd < dist[cur - width] { dist[cur - width] = nd; q.append(cur - width) }
            if y + 1 < height && nd < dist[cur + width] { dist[cur + width] = nd; q.append(cur + width) }
        }
        return dist
    }

    func visibleBBox(alphaThresh: Float = 0.06) -> (minX: Int, minY: Int, maxX: Int, maxY: Int) {
        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                if a[row + x] >= alphaThresh {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        return (minX, minY, maxX, maxY)
    }
}

func saveCGPNG(_ cg: CGImage, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "fix_assets", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot create PNG destination \(url.path)"])
    }
    CGImageDestinationAddImage(dest, cg, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "fix_assets", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cannot finalize PNG \(url.path)"])
    }
}

@inline(__always) func clamp01(_ x: Float) -> Float { max(0.0, min(1.0, x)) }

@inline(__always) func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
    let t = clamp01((x - e0) / max(1e-5, e1 - e0))
    return t * t * (3.0 - 2.0 * t)
}

@inline(__always) func lum(_ r: Float, _ g: Float, _ b: Float) -> Float {
    0.299 * r + 0.587 * g + 0.114 * b
}

@inline(__always) func rgbToHSV(_ r: Float, _ g: Float, _ b: Float) -> (h: Float, s: Float, v: Float) {
    let maxC = max(r, max(g, b))
    let minC = min(r, min(g, b))
    let delta = maxC - minC
    let s: Float = maxC > 1e-5 ? (delta / maxC) : 0
    var h: Float = 0
    if delta > 1e-5 {
        if maxC == r { h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0)) }
        else if maxC == g { h = 60.0 * (((b - r) / delta) + 2.0) }
        else { h = 60.0 * (((r - g) / delta) + 4.0) }
        if h < 0 { h += 360.0 }
    }
    return (h, s, maxC)
}

// MARK: - Quantitative Metrics & Audit

struct SpriteMetrics {
    let borderOpaque: Int
    let residualGreen: Int
    let edgePixels: Int
    let magentaEdgePct: Double
    let whiteEdgePct: Double
    let enclosedHolePixels: Int
    let opaquePct: Double
}

func computeMetrics(_ img: RGBAImage) -> SpriteMetrics {
    let w = img.width, h = img.height
    let dist = img.distanceToBG(maxDist: 3)
    var borderOpaque = 0
    var residualGreen = 0
    var edgePixels = 0
    var magentaEdge = 0
    var whiteEdge = 0
    var solidPixels = 0

    for y in 0..<h {
        let row = y * w
        for x in 0..<w {
            let idx = row + x
            let alpha = img.a[idx]
            if (x == 0 || x == w - 1 || y == 0 || y == h - 1) && alpha > (5.0 / 255.0) {
                borderOpaque += 1
            }
            if alpha >= 16.0 / 255.0 { solidPixels += 1 }
            let r = img.r[idx], g = img.g[idx], b = img.b[idx]
            if alpha > 30.0 / 255.0 {
                if g > max(r, b) + 32.0 / 255.0 { residualGreen += 1 }
            }
            // Boundary ring (semi-transparent or 1..2px from background)
            if alpha > 0.04 && (alpha < 0.96 || dist[idx] <= 2) {
                edgePixels += 1
                let minRB = min(r, b)
                let (hue, sat, v) = rgbToHSV(r, g, b)
                if (minRB - g > 0.075 && sat > 0.16 && hue >= 270 && hue <= 345) || (minRB - g > 0.12) {
                    magentaEdge += 1
                }
                let l = lum(r, g, b)
                if alpha < 0.96 && l > 0.84 && sat < 0.14 && v > 0.85 {
                    whiteEdge += 1
                }
            }
        }
    }

    // Enclosed small holes (alpha < 0.5 not connected to image border, component size <= 600)
    let holes = findEnclosedHoles(img, alphaThresh: 0.55)
    let smallHolePx = holes.filter { $0.pixels.count <= 600 }.reduce(0) { $0 + $1.pixels.count }

    return SpriteMetrics(
        borderOpaque: borderOpaque,
        residualGreen: residualGreen,
        edgePixels: edgePixels,
        magentaEdgePct: edgePixels > 0 ? Double(magentaEdge) / Double(edgePixels) * 100.0 : 0,
        whiteEdgePct: edgePixels > 0 ? Double(whiteEdge) / Double(edgePixels) * 100.0 : 0,
        enclosedHolePixels: smallHolePx,
        opaquePct: Double(solidPixels) / Double(w * h) * 100.0
    )
}

func computeImageDiffPct(_ aImg: RGBAImage, _ bImg: RGBAImage) -> (opaqueDiffPct: Double, canvasDiffPct: Double, changedPixels: Int) {
    guard aImg.width == bImg.width && aImg.height == bImg.height else { return (100, 100, 0) }
    var opaqueCount = 0
    var changed = 0
    for i in 0..<aImg.count {
        let aa = aImg.a[i], ba = bImg.a[i]
        if aa > 0.05 || ba > 0.05 {
            opaqueCount += 1
            let d = max(abs(aImg.r[i] * aa - bImg.r[i] * ba),
                        max(abs(aImg.g[i] * aa - bImg.g[i] * ba),
                            max(abs(aImg.b[i] * aa - bImg.b[i] * ba), abs(aa - ba))))
            if d > 0.045 {
                changed += 1
            }
        }
    }
    let opPct = opaqueCount > 0 ? Double(changed) / Double(opaqueCount) * 100.0 : 0
    let cvPct = Double(changed) / Double(aImg.count) * 100.0
    return (opPct, cvPct, changed)
}

// MARK: - Enclosed Hole Detection & Inpainting

struct HoleComponent {
    let pixels: [Int]
    let minX: Int
    let minY: Int
    let maxX: Int
    let maxY: Int
}

func findEnclosedHoles(_ img: RGBAImage, alphaThresh: Float = 0.55) -> [HoleComponent] {
    let w = img.width, h = img.height
    var exterior = [Bool](repeating: false, count: img.count)
    var q = [Int]()
    q.reserveCapacity(img.count / 2)

    func seed(_ x: Int, _ y: Int) {
        let idx = y * w + x
        if !exterior[idx] && img.a[idx] < alphaThresh {
            exterior[idx] = true
            q.append(idx)
        }
    }
    for x in 0..<w { seed(x, 0); seed(x, h - 1) }
    for y in 0..<h { seed(0, y); seed(w - 1, y) }

    var head = 0
    while head < q.count {
        let cur = q[head]; head += 1
        let x = cur % w, y = cur / w
        if x > 0 { let n = cur - 1; if !exterior[n] && img.a[n] < alphaThresh { exterior[n] = true; q.append(n) } }
        if x + 1 < w { let n = cur + 1; if !exterior[n] && img.a[n] < alphaThresh { exterior[n] = true; q.append(n) } }
        if y > 0 { let n = cur - w; if !exterior[n] && img.a[n] < alphaThresh { exterior[n] = true; q.append(n) } }
        if y + 1 < h { let n = cur + w; if !exterior[n] && img.a[n] < alphaThresh { exterior[n] = true; q.append(n) } }
    }

    var visited = [Bool](repeating: false, count: img.count)
    var comps = [HoleComponent]()
    for i in 0..<img.count {
        if exterior[i] || visited[i] || img.a[i] >= alphaThresh { continue }
        var comp = [Int]()
        var cq = [i]
        visited[i] = true
        var ch = 0
        var minX = w, maxX = -1, minY = h, maxY = -1
        while ch < cq.count {
            let cur = cq[ch]; ch += 1
            comp.append(cur)
            let x = cur % w, y = cur / w
            if x < minX { minX = x }; if x > maxX { maxX = x }
            if y < minY { minY = y }; if y > maxY { maxY = y }
            let neighbors = [
                x > 0 ? cur - 1 : -1,
                x + 1 < w ? cur + 1 : -1,
                y > 0 ? cur - w : -1,
                y + 1 < h ? cur + w : -1
            ]
            for n in neighbors where n >= 0 {
                if !exterior[n] && !visited[n] && img.a[n] < alphaThresh {
                    visited[n] = true
                    cq.append(n)
                }
            }
        }
        comps.append(HoleComponent(pixels: comp, minX: minX, minY: minY, maxX: maxX, maxY: maxY))
    }
    return comps.sorted { $0.pixels.count > $1.pixels.count }
}

func fillSkirtHoles(_ img: inout RGBAImage, maxHoleSize: Int = 550, minYFilter: Int = 220) -> Int {
    let w = img.width, h = img.height
    let holes = findEnclosedHoles(img, alphaThresh: 0.78)
    var fillMask = [Bool](repeating: false, count: img.count)
    var filledComps = 0

    for comp in holes {
        // Fill small/medium enclosed holes inside the lace dress skirt (never genuine wing/leg/arm gaps)
        if comp.pixels.count <= maxHoleSize && comp.minY >= minYFilter {
            filledComps += 1
            for idx in comp.pixels {
                fillMask[idx] = true
            }
            // Dilate 2px around the hole to cover ragged semi-transparent hole rim
            let y0 = max(0, comp.minY - 2), y1 = min(h - 1, comp.maxY + 2)
            let x0 = max(0, comp.minX - 2), x1 = min(w - 1, comp.maxX + 2)
            for y in y0...y1 {
                for x in x0...x1 {
                    let idx = y * w + x
                    if !fillMask[idx] && img.a[idx] < 0.94 {
                        // check 2px proximity to hole
                        var near = false
                        for dy in -2...2 where !near {
                            for dx in -2...2 {
                                let nx = x + dx, ny = y + dy
                                if nx >= 0 && nx < w && ny >= 0 && ny < h && fillMask[ny * w + nx] {
                                    near = true; break
                                }
                            }
                        }
                        if near { fillMask[idx] = true }
                    }
                }
            }
        }
    }

    if filledComps == 0 { return 0 }

    // Seed initial RGB inside fillMask using inverse-distance weighted clean solid neighbors
    let src = img
    for y in 0..<h {
        for x in 0..<w {
            let idx = y * w + x
            if !fillMask[idx] { continue }
            var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
            let rad = 14
            for dy in -rad...rad {
                let ny = y + dy
                if ny < 0 || ny >= h { continue }
                for dx in -rad...rad {
                    let nx = x + dx
                    if nx < 0 || nx >= w { continue }
                    let nidx = ny * w + nx
                    if fillMask[nidx] || src.a[nidx] < 0.92 { continue }
                    let d2 = Float(dx * dx + dy * dy)
                    if d2 == 0 || d2 > Float(rad * rad) { continue }
                    let wt = 1.0 / (d2 + 1.0)
                    sr += src.r[nidx] * wt
                    sg += src.g[nidx] * wt
                    sb += src.b[nidx] * wt
                    sw += wt
                }
            }
            if sw > 0 {
                img.r[idx] = sr / sw
                img.g[idx] = sg / sw
                img.b[idx] = sb / sw
                img.a[idx] = 1.0
            }
        }
    }

    // 12 iterations of harmonic smoothing inside fillMask for seamless lace texture blend
    for _ in 0..<12 {
        let curR = img.r, curG = img.g, curB = img.b
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let idx = y * w + x
                if !fillMask[idx] { continue }
                img.r[idx] = 0.25 * (curR[idx - 1] + curR[idx + 1] + curR[idx - w] + curR[idx + w])
                img.g[idx] = 0.25 * (curG[idx - 1] + curG[idx + 1] + curG[idx - w] + curG[idx + w])
                img.b[idx] = 0.25 * (curB[idx - 1] + curB[idx + 1] + curB[idx - w] + curB[idx + w])
            }
        }
    }

    return filledComps
}

// MARK: - Halo / Despill / White-Fringe Cleaners

/// Removes artificial bright magenta/pink halo caused by over-aggressive green despill on edges.
func cleanMagentaHalo(_ img: inout RGBAImage, maxEdgeDist: Int = 5, aggressive: Bool = false) -> Int {
    let w = img.width, h = img.height
    let dist = img.distanceToBG(maxDist: maxEdgeDist + 2)
    let src = img

    func isMagentaArtifact(_ idx: Int) -> Bool {
        let r = src.r[idx], g = src.g[idx], b = src.b[idx], a = src.a[idx]
        if a <= 0.02 { return false }
        let minRB = min(r, b)
        let deficit = minRB - g
        let (hue, sat, _) = rgbToHSV(r, g, b)
        // True magenta/purple-pink artifact: both R and B clearly exceed G, hue in purple-magenta-pink [265..348]
        if deficit > (aggressive ? 0.028 : 0.04) && sat > 0.12 && hue >= 265 && hue <= 348 {
            return true
        }
        if deficit > 0.075 { return true }
        // Semi-transparent pinkish-lavender glow on outer fringe
        if a < 0.85 && b > g + 0.03 && r > g + 0.03 && sat > 0.10 {
            return true
        }
        return false
    }

    var fixedCount = 0
    for y in 0..<h {
        for x in 0..<w {
            let idx = y * w + x
            let a = src.a[idx]
            if a <= 0.01 { continue }
            let d = dist[idx]
            guard d <= maxEdgeDist || a < 0.96 else { continue }
            guard isMagentaArtifact(idx) else { continue }

            // Find nearest clean interior foreground color within radius 6
            var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
            let rad = 6
            for dy in -rad...rad {
                let ny = y + dy
                if ny < 0 || ny >= h { continue }
                for dx in -rad...rad {
                    let nx = x + dx
                    if nx < 0 || nx >= w { continue }
                    let nidx = ny * w + nx
                    if src.a[nidx] < 0.92 { continue }
                    if isMagentaArtifact(nidx) { continue }
                    // Prefer deeper interior pixels (dist >= 2)
                    let depthBoost: Float = dist[nidx] >= 3 ? 2.5 : (dist[nidx] >= 2 ? 1.4 : 0.4)
                    let d2 = Float(dx * dx + dy * dy) + 0.5
                    let wt = depthBoost / d2
                    sr += src.r[nidx] * wt
                    sg += src.g[nidx] * wt
                    sb += src.b[nidx] * wt
                    sw += wt
                }
            }

            if sw > 0 {
                let nr = sr / sw, ng = sg / sw, nb = sb / sw
                let minRB = min(src.r[idx], src.b[idx])
                let deficit = max(0, minRB - src.g[idx])
                let blend: Float = (a < 0.90 || deficit > 0.09) ? 1.0 : smoothstep(0.025, 0.09, deficit)
                img.r[idx] = src.r[idx] * (1 - blend) + nr * blend
                img.g[idx] = src.g[idx] * (1 - blend) + ng * blend
                img.b[idx] = src.b[idx] * (1 - blend) + nb * blend
                // Gently trim faint outer neon fuzz alpha so dark/light edges look razor-clean
                if a < 0.45 && deficit > 0.12 {
                    img.a[idx] = a * smoothstep(0.08, 0.45, a) * 0.65
                }
                fixedCount += 1
            } else {
                // Fallback: lift G up to min(R, B) so magenta disappears cleanly
                let minRB = min(src.r[idx], src.b[idx])
                img.g[idx] = max(src.g[idx], minRB)
                if a < 0.35 { img.a[idx] = a * 0.4 }
                fixedCount += 1
            }
        }
    }
    return fixedCount
}

/// Removes green/olive chroma-spill halos and green fingertip specks on characters without green palettes.
func cleanGreenSpill(_ img: inout RGBAImage, maxEdgeDist: Int = 8, includeOlive: Bool = true) -> Int {
    let w = img.width, h = img.height
    let dist = img.distanceToBG(maxDist: maxEdgeDist + 2)
    let src = img

    func isGreenSpill(_ idx: Int) -> Bool {
        let r = src.r[idx], g = src.g[idx], b = src.b[idx], a = src.a[idx]
        if a <= 0.02 { return false }
        let maxRB = max(r, b)
        let (hue, sat, _) = rgbToHSV(r, g, b)
        if g > maxRB + 0.015 { return true }
        if includeOlive {
            // Olive-green spill on warm skin or red scarf tassels: hue 52..165 with noticeable saturation
            let naturalG = 0.56 * r + 0.44 * b
            if hue >= 52 && hue <= 165 && sat > 0.15 && g > naturalG + 0.018 {
                return true
            }
        }
        return false
    }

    var fixedCount = 0
    for y in 0..<h {
        for x in 0..<w {
            let idx = y * w + x
            let a = src.a[idx]
            if a <= 0.01 { continue }
            guard dist[idx] <= maxEdgeDist || a < 0.96 else { continue }
            guard isGreenSpill(idx) else { continue }

            let r = src.r[idx], g = src.g[idx], b = src.b[idx]
            let naturalG = max(min(r, b), 0.55 * r + 0.45 * b)

            // Look for clean non-green neighbor to pull warm skin / red scarf color naturally
            var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
            let rad = 6
            for dy in -rad...rad {
                let ny = y + dy
                if ny < 0 || ny >= h { continue }
                for dx in -rad...rad {
                    let nx = x + dx
                    if nx < 0 || nx >= w { continue }
                    let nidx = ny * w + nx
                    if src.a[nidx] < 0.90 || isGreenSpill(nidx) { continue }
                    let d2 = Float(dx * dx + dy * dy) + 0.5
                    let depthBoost: Float = dist[nidx] >= 2 ? 2.0 : 0.7
                    let wt = depthBoost / d2
                    sr += src.r[nidx] * wt
                    sg += src.g[nidx] * wt
                    sb += src.b[nidx] * wt
                    sw += wt
                }
            }

            let excess = max(0, g - naturalG)
            if sw > 0 && (excess > 0.04 || a < 0.85) {
                let nr = sr / sw, ng = sg / sw, nb = sb / sw
                let blend = min(1.0, (a < 0.85 ? 0.92 : smoothstep(0.02, 0.12, excess) * 0.95))
                img.r[idx] = r * (1 - blend) + nr * blend
                img.g[idx] = max(min(img.r[idx], b), g * (1 - blend) + ng * blend)
                img.b[idx] = b * (1 - blend) + nb * blend
                // Strictly prevent creating magenta!
                img.g[idx] = max(img.g[idx], min(img.r[idx], img.b[idx]))
            } else {
                img.g[idx] = max(min(r, b), naturalG)
            }
            if a < 0.30 && g > max(r, b) + 0.08 {
                img.a[idx] = a * 0.45
            }
            fixedCount += 1
        }
    }
    return fixedCount
}

/// Removes bright white matte halo on semi-transparent / outer 1-2px silhouette edges
/// (designed specifically for light-colored characters like gpt-dragon/sleeping.png so ivory dress & silver hair stay intact!).
func cleanWhiteHalo(_ img: inout RGBAImage) -> Int {
    let w = img.width, h = img.height
    let dist = img.distanceToBG(maxDist: 4)
    let src = img
    var fixedCount = 0

    for y in 0..<h {
        for x in 0..<w {
            let idx = y * w + x
            let a = src.a[idx]
            if a <= 0.01 { continue }
            let d = dist[idx]
            guard a < 0.96 || d <= 2 else { continue }

            let r = src.r[idx], g = src.g[idx], b = src.b[idx]
            let l = lum(r, g, b)
            let (_, sat, _) = rgbToHSV(r, g, b)

            // Sample clean solid interior neighbors (d >= 2, a >= 0.95)
            var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
            let rad = 5
            for dy in -rad...rad {
                let ny = y + dy
                if ny < 0 || ny >= h { continue }
                for dx in -rad...rad {
                    let nx = x + dx
                    if nx < 0 || nx >= w { continue }
                    let nidx = ny * w + nx
                    if src.a[nidx] < 0.95 || dist[nidx] < 2 { continue }
                    let d2 = Float(dx * dx + dy * dy) + 0.5
                    let wt: Float = (dist[nidx] >= 3 ? 2.0 : 1.0) / d2
                    sr += src.r[nidx] * wt
                    sg += src.g[nidx] * wt
                    sb += src.b[nidx] * wt
                    sw += wt
                }
            }

            guard sw > 0 else {
                if a < 0.35 && l > 0.85 { img.a[idx] = 0; fixedCount += 1 }
                continue
            }

            let nr = sr / sw, ng = sg / sw, nb = sb / sw
            let nLum = lum(nr, ng, nb)

            // Case A: Semi-transparent anti-aliased edge pixel contaminated by white background bleed
            if a < 0.96 {
                // Optical unmix from white background (1,1,1): F = (C - (1 - a)) / a
                let invA = 1.0 / max(a, 0.25)
                let bg = 1.0 - a
                let ur = clamp01((r - bg) * invA)
                let ug = clamp01((g - bg) * invA)
                let ub = clamp01((b - bg) * invA)

                if l > 0.78 && sat < 0.18 {
                    // Replace white-contaminated straight RGB with clean interior neighbor color (slightly blended with unmixed)
                    // This completely eliminates glowing white edges on #1E1E1E while keeping natural ivory/silver color!
                    let wN: Float = 0.85
                    img.r[idx] = nr * wN + ur * (1 - wN)
                    img.g[idx] = ng * wN + ug * (1 - wN)
                    img.b[idx] = nb * wN + ub * (1 - wN)
                    // Slightly tighten very faint outer white haze (< 0.28)
                    if a < 0.28 && l > 0.84 {
                        img.a[idx] = a * smoothstep(0.06, 0.28, a)
                    }
                    fixedCount += 1
                } else if l > nLum + 0.04 {
                    img.r[idx] = nr * 0.7 + r * 0.3
                    img.g[idx] = ng * 0.7 + g * 0.3
                    img.b[idx] = nb * 0.7 + b * 0.3
                    fixedCount += 1
                }
            } else if d == 1 && l > 0.85 && sat < 0.12 && l > nLum + 0.05 {
                // Case B: Opaque 1px white matte crust sitting outside darker dress/wing/tail contour
                img.r[idx] = nr * 0.80 + r * 0.20
                img.g[idx] = ng * 0.80 + g * 0.20
                img.b[idx] = nb * 0.80 + b * 0.20
                img.a[idx] = 0.85
                fixedCount += 1
            }
        }
    }
    return fixedCount
}

/// Horizontally shifts doubao-hanpi/peek.png flush to the left canvas edge.
func fixDoubaoPeek(_ img: inout RGBAImage) -> Int {
    let w = img.width, h = img.height
    // Find the vertical cut line on the left side (upper hand + left leg/shoe form a sharp vertical cut)
    // Inspect bottom half (y in 320..470) where the cut-off left leg & shoe sit
    var legMinX = w
    for y in Int(Double(h) * 0.62)..<Int(Double(h) * 0.92) {
        for x in 0..<(w / 2) {
            if img.a[y * w + x] >= 0.20 {
                if x < legMinX { legMinX = x }
                break
            }
        }
    }
    // Also find overall leftmost opaque pixel (lower fingers stick slightly past the vertical cut wall)
    let bbox = img.visibleBBox(alphaThresh: 0.08)
    // Shift left by legMinX so the cut-off leg/shoe and upper palm sit flush against the left edge!
    // Keep x == 0 at alpha = 0 (1px feather at x = 1) so borderOpaque == 0 strictly while visually flush at x = 0!
    // Wait: let's shift by (legMinX - 1) so legMinX lands at x = 1 (0.4pt at 220pt display = flush to screen edge!)
    // and clip any fingers that would go to x <= 0 cleanly at x = 1 (matching peeking from behind the left edge!).
    let shiftX = max(0, legMinX - 1)
    if shiftX == 0 { return 0 }

    var out = RGBAImage(width: w, height: h)
    for y in 0..<h {
        for x in 1..<w {
            let sx = x + shiftX
            if sx < w {
                let dst = y * w + x
                let srcIdx = y * w + sx
                out.r[dst] = img.r[srcIdx]
                out.g[dst] = img.g[srcIdx]
                out.b[dst] = img.b[srcIdx]
                // Gentle 1px AA right on x == 1 only where cut edge meets screen edge
                out.a[dst] = img.a[srcIdx]
            }
        }
    }
    // Ensure x=0, x=w-1, y=0, y=h-1 remain strictly transparent (borderOpaque == 0)
    for y in 0..<h {
        out.a[y * w] = 0
        out.a[y * w + (w - 1)] = 0
    }
    for x in 0..<w {
        out.a[x] = 0
        out.a[(h - 1) * w + x] = 0
    }
    img = out
    print("  [peek] bbox.minX=\(bbox.minX) legCutX=\(legMinX) -> shifted left by \(shiftX)px (flush to x=1, borderOpaque=0)")
    return shiftX
}

// MARK: - Pixel-Locked Facial Region Feathering Compositor (Nano Banana -> idle.png)

struct FaceComposeResult {
    let bestDX: Float
    let bestDY: Float
    let maskPixels: Int
    let maskBBox: (Int, Int, Int, Int)
    let opaqueDiffPct: Double
    let canvasDiffPct: Double
}

func gaussianBlurSeparable(_ input: [Float], w: Int, h: Int, sigma: Float) -> [Float] {
    let radius = max(1, Int(ceil(sigma * 2.5)))
    var kernel = [Float](repeating: 0, count: radius * 2 + 1)
    var ksum: Float = 0
    for i in -radius...radius {
        let v = exp(-(Float(i * i)) / (2.0 * sigma * sigma))
        kernel[i + radius] = v
        ksum += v
    }
    for i in 0..<kernel.count { kernel[i] /= ksum }

    var tmp = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
        let row = y * w
        for x in 0..<w {
            var acc: Float = 0
            for k in -radius...radius {
                let nx = max(0, min(w - 1, x + k))
                acc += input[row + nx] * kernel[k + radius]
            }
            tmp[row + x] = acc
        }
    }
    var out = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            var acc: Float = 0
            for k in -radius...radius {
                let ny = max(0, min(h - 1, y + k))
                acc += tmp[ny * w + x] * kernel[k + radius]
            }
            out[y * w + x] = acc
        }
    }
    return out
}

func composeFaceFromRef(
    idle: RGBAImage,
    refRaw: RGBAImage,
    mode: String, // "blink" | "mouth"
    customROI: (Int, Int, Int, Int)? = nil
) -> (RGBAImage, FaceComposeResult) {
    let w = idle.width, h = idle.height
    let dist = idle.distanceToBG(maxDist: 4)
    let bbox = idle.visibleBBox(alphaThresh: 0.2)
    let charH = max(1, bbox.maxY - bbox.minY)
    let charW = max(1, bbox.maxX - bbox.minX)

    // Step 1: Coarse-to-fine alignment search (dx, dy) minimizing truncated L1 MAE on opaque interior of idle.png
    // Truncated L1 (cap 0.20 per pixel) makes alignment completely immune to the eye/mouth expression change!
    func evalShift(_ dx: Float, _ dy: Float, step: Int) -> Float {
        var total: Float = 0
        var cnt: Float = 0
        for y in stride(from: bbox.minY, through: bbox.maxY, by: step) {
            let row = y * w
            for x in stride(from: bbox.minX, through: bbox.maxX, by: step) {
                let idx = row + x
                if idle.a[idx] < 0.98 || dist[idx] < 3 { continue }
                let (rr, rg, rb, _) = refRaw.sampleBilinear(x: Float(x) + dx, y: Float(y) + dy)
                let err = min(0.20, abs(rr - idle.r[idx]) + abs(rg - idle.g[idx]) + abs(rb - idle.b[idx]))
                total += err
                cnt += 1
            }
        }
        return cnt > 0 ? total / cnt : 999
    }

    var bestDX: Float = 0, bestDY: Float = 0, bestErr: Float = 999
    for dy in -4...4 {
        for dx in -4...4 {
            let e = evalShift(Float(dx), Float(dy), step: 3)
            if e < bestErr {
                bestErr = e; bestDX = Float(dx); bestDY = Float(dy)
            }
        }
    }
    // Half-pixel refinement
    let baseDX = bestDX, baseDY = bestDY
    for dyStep in -2...2 {
        for dxStep in -2...2 {
            let cdx = baseDX + Float(dxStep) * 0.25
            let cdy = baseDY + Float(dyStep) * 0.25
            let e = evalShift(cdx, cdy, step: 2)
            if e < bestErr {
                bestErr = e; bestDX = cdx; bestDY = cdy
            }
        }
    }

    // Resample aligned reference into 512x512
    var ref = RGBAImage(width: w, height: h)
    for y in 0..<h {
        for x in 0..<w {
            let idx = y * w + x
            let (rr, rg, rb, ra) = refRaw.sampleBilinear(x: Float(x) + bestDX, y: Float(y) + bestDY)
            ref.r[idx] = rr; ref.g[idx] = rg; ref.b[idx] = rb; ref.a[idx] = ra
        }
    }

    // Step 2: Determine face search ROI
    let roi: (x0: Int, y0: Int, x1: Int, y1: Int)
    if let r = customROI {
        roi = (max(0, r.0), max(0, r.1), min(w - 1, r.2), min(h - 1, r.3))
    } else {
        // Generous head/face zone covering all proportions (from 1.5-head chibi to 7.5-head tall ojou)
        // Always centered horizontally around character midline, top 2%..64% of character height
        let cx = (bbox.minX + bbox.maxX) / 2
        let halfW = Int(Double(charW) * 0.42)
        let rx0 = max(0, cx - halfW)
        let rx1 = min(w - 1, cx + halfW)
        let ry0 = max(0, bbox.minY + Int(Double(charH) * (mode == "blink" ? 0.04 : 0.08)))
        let ry1 = min(h - 1, bbox.minY + Int(Double(charH) * (mode == "blink" ? 0.62 : 0.68)))
        roi = (rx0, ry0, rx1, ry1)
    }

    // Step 3: Perceptual color difference map inside opaque interior within ROI
    var diffMap = [Float](repeating: 0, count: w * h)
    var maxDiff: Float = 0
    for y in roi.y0...roi.y1 {
        let row = y * w
        for x in roi.x0...roi.x1 {
            let idx = row + x
            // Strictly stay inside solid interior of idle.png (>=2px away from transparent silhouette)
            if idle.a[idx] < 0.96 || dist[idx] < 2 { continue }
            let dr = ref.r[idx] - idle.r[idx]
            let dg = ref.g[idx] - idle.g[idx]
            let db = ref.b[idx] - idle.b[idx]
            let d = sqrt(0.30 * dr * dr + 0.59 * dg * dg + 0.11 * db * db)
            diffMap[idx] = d
            if d > maxDiff { maxDiff = d }
        }
    }

    // Smooth diffMap slightly (sigma 1.2) to suppress 1px JPEG ringing
    let smoothDiff = gaussianBlurSeparable(diffMap, w: w, h: h, sigma: 1.2)

    // Adaptive threshold: core facial change pixels (high diff relative to JPEG baseline)
    let coreThresh = max(0.055, min(0.11, maxDiff * 0.24))
    var coreMask = [Bool](repeating: false, count: w * h)
    for y in roi.y0...roi.y1 {
        let row = y * w
        for x in roi.x0...roi.x1 {
            let idx = row + x
            if idle.a[idx] >= 0.96 && dist[idx] >= 2 && smoothDiff[idx] >= coreThresh {
                coreMask[idx] = true
            }
        }
    }

    // Bridge tiny gaps (3px dilation) before connected-component clustering so eyelashes/eyelids merge cleanly
    var bridged = [Bool](repeating: false, count: w * h)
    let bridgeR = 3
    for y in roi.y0...roi.y1 {
        for x in roi.x0...roi.x1 {
            if !coreMask[y * w + x] { continue }
            for dy in -bridgeR...bridgeR {
                let ny = y + dy
                if ny < roi.y0 || ny > roi.y1 { continue }
                for dx in -bridgeR...bridgeR {
                    let nx = x + dx
                    if nx < roi.x0 || nx > roi.x1 { continue }
                    if dx * dx + dy * dy <= bridgeR * bridgeR {
                        bridged[ny * w + nx] = true
                    }
                }
            }
        }
    }

    // Connected components scored by integrated diff energy (not just pixel area!)
    struct DiffComp {
        var pixels: [Int]
        var energy: Float
        var cx: Float
        var cy: Float
        var minX: Int
        var maxX: Int
        var minY: Int
        var maxY: Int
    }

    var visited = [Bool](repeating: false, count: w * h)
    var comps = [DiffComp]()
    for y in roi.y0...roi.y1 {
        for x in roi.x0...roi.x1 {
            let start = y * w + x
            if !bridged[start] || visited[start] { continue }
            var q = [start]
            visited[start] = true
            var head = 0
            var energy: Float = 0
            var sx: Float = 0, sy: Float = 0
            var cMinX = w, cMaxX = -1, cMinY = h, cMaxY = -1
            while head < q.count {
                let cur = q[head]; head += 1
                let cx = cur % w, cy = cur / w
                energy += smoothDiff[cur]
                sx += Float(cx); sy += Float(cy)
                if cx < cMinX { cMinX = cx }; if cx > cMaxX { cMaxX = cx }
                if cy < cMinY { cMinY = cy }; if cy > cMaxY { cMaxY = cy }
                for dy in -1...1 {
                    for dx in -1...1 where !(dx == 0 && dy == 0) {
                        let nx = cx + dx, ny = cy + dy
                        if nx >= roi.x0 && nx <= roi.x1 && ny >= roi.y0 && ny <= roi.y1 {
                            let nidx = ny * w + nx
                            if bridged[nidx] && !visited[nidx] {
                                visited[nidx] = true
                                q.append(nidx)
                            }
                        }
                    }
                }
            }
            let n = Float(q.count)
            comps.append(DiffComp(pixels: q, energy: energy, cx: sx / n, cy: sy / n,
                                  minX: cMinX, maxX: cMaxX, minY: cMinY, maxY: cMaxY))
        }
    }

    comps.sort { $0.energy > $1.energy }

    // Select primary facial feature component(s):
    // - For "blink": keep top component + any second eye component at similar Y (within 22px vertically) and decent energy (>=18% of #1)
    // - For "mouth": keep top component + any nearby lip/chin shadow component within 16px of #1
    var selectedMask = [Bool](repeating: false, count: w * h)
    if let top = comps.first {
        for idx in top.pixels { selectedMask[idx] = true }
        if mode == "blink" {
            for comp in comps.dropFirst() {
                let yDiff = abs(comp.cy - top.cy)
                let xDiff = abs(comp.cx - top.cx)
                // Second eye is roughly horizontal neighbor of first eye
                if comp.energy >= top.energy * 0.16 && yDiff <= max(24.0, Float(top.maxY - top.minY) * 0.85) && xDiff <= Float(charW) * 0.65 {
                    for idx in comp.pixels { selectedMask[idx] = true }
                }
            }
        } else {
            // Mouth mode: only accept tiny nearby secondary piece (e.g. lower lip shadow) right next to top mouth
            for comp in comps.dropFirst() {
                let dx = max(0, max(top.minX - comp.maxX, comp.minX - top.maxX))
                let dy = max(0, max(top.minY - comp.maxY, comp.minY - top.maxY))
                if comp.energy >= top.energy * 0.15 && dx <= 12 && dy <= 12 {
                    for idx in comp.pixels { selectedMask[idx] = true }
                }
            }
        }
    }

    // Dilate selected mask by 3px to capture soft lash/eyelid/lip edges, then feather with Gaussian blur sigma 2.6
    var dilated = [Float](repeating: 0, count: w * h)
    let dilR = 3
    for y in roi.y0...roi.y1 {
        for x in roi.x0...roi.x1 {
            if !selectedMask[y * w + x] { continue }
            for dy in -dilR...dilR {
                let ny = y + dy
                if ny < 0 || ny >= h { continue }
                for dx in -dilR...dilR {
                    let nx = x + dx
                    if nx < 0 || nx >= w { continue }
                    if dx * dx + dy * dy <= dilR * dilR {
                        let nidx = ny * w + nx
                        if idle.a[nidx] >= 0.96 && dist[nidx] >= 2 {
                            dilated[nidx] = 1.0
                        }
                    }
                }
            }
        }
    }

    var weight = gaussianBlurSeparable(dilated, w: w, h: h, sigma: 2.6)
    // Remap slightly so core interior stays 100% crisp 1.0 while outer 3-5px feathers smoothly to 0
    for i in 0..<(w * h) {
        if idle.a[i] < 0.96 || dist[i] < 2 {
            weight[i] = 0
        } else {
            weight[i] = smoothstep(0.06, 0.72, weight[i])
        }
    }

    // Step 4: Subtle local tone-match on the thin ring (0.01 < w < 0.35 or 3..6px outside mask)
    var biasR: Float = 0, biasG: Float = 0, biasB: Float = 0, biasN: Float = 0
    for y in max(0, roi.y0 - 8)...min(h - 1, roi.y1 + 8) {
        for x in max(0, roi.x0 - 8)...min(w - 1, roi.x1 + 8) {
            let idx = y * w + x
            if weight[idx] > 0.02 && weight[idx] < 0.35 && smoothDiff[idx] < 0.045 {
                biasR += (ref.r[idx] - idle.r[idx])
                biasG += (ref.g[idx] - idle.g[idx])
                biasB += (ref.b[idx] - idle.b[idx])
                biasN += 1
            }
        }
    }
    if biasN >= 10 {
        biasR = max(-0.028, min(0.028, biasR / biasN))
        biasG = max(-0.028, min(0.028, biasG / biasN))
        biasB = max(-0.028, min(0.028, biasB / biasN))
    } else {
        biasR = 0; biasG = 0; biasB = 0
    }

    // Step 5: Composite ONLY weighted facial region onto exact copy of idle.png (100% bit-exact alpha!)
    var out = idle
    var maskPx = 0
    var mMinX = w, mMaxX = -1, mMinY = h, mMaxY = -1
    for y in 0..<h {
        let row = y * w
        for x in 0..<w {
            let idx = row + x
            let wt = weight[idx]
            if wt <= 0.001 { continue }
            maskPx += 1
            if x < mMinX { mMinX = x }; if x > mMaxX { mMaxX = x }
            if y < mMinY { mMinY = y }; if y > mMaxY { mMaxY = y }
            let rr = clamp01(ref.r[idx] - biasR)
            let rg = clamp01(ref.g[idx] - biasG)
            let rb = clamp01(ref.b[idx] - biasB)
            out.r[idx] = idle.r[idx] * (1 - wt) + rr * wt
            out.g[idx] = idle.g[idx] * (1 - wt) + rg * wt
            out.b[idx] = idle.b[idx] * (1 - wt) + rb * wt
            // out.a[idx] stays 100% identical to idle.a[idx]!
        }
    }

    let diff = computeImageDiffPct(idle, out)
    let res = FaceComposeResult(
        bestDX: bestDX, bestDY: bestDY,
        maskPixels: maskPx,
        maskBBox: (mMinX, mMinY, mMaxX, mMaxY),
        opaqueDiffPct: diff.opaqueDiffPct,
        canvasDiffPct: diff.canvasDiffPct
    )
    return (out, res)
}

// MARK: - Dual-Background QA Contact Sheet Renderer

func renderQASheet(
    items: [(label: String, image: CGImage)],
    cols: Int,
    cellSize: Int,
    bgRGB: (CGFloat, CGFloat, CGFloat),
    labelRGB: (CGFloat, CGFloat, CGFloat),
    title: String,
    to url: URL
) throws {
    let actualCols = min(cols, max(1, items.count))
    let rows = (items.count + actualCols - 1) / actualCols
    let pad = 16
    let headerH = 48
    let labelH = 28
    let cellW = cellSize + 12
    let cellH = cellSize + labelH + 12
    let totalW = actualCols * cellW + (actualCols + 1) * pad
    let totalH = headerH + rows * cellH + (rows + 1) * pad

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: totalW, pixelsHigh: totalH,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: totalW * 4, bitsPerPixel: 32
    )!

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext

    cg.setFillColor(red: bgRGB.0, green: bgRGB.1, blue: bgRGB.2, alpha: 1.0)
    cg.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

    let textColor = NSColor(calibratedRed: labelRGB.0, green: labelRGB.1, blue: labelRGB.2, alpha: 0.94)
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: 18),
        .foregroundColor: textColor
    ]
    let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold),
        .foregroundColor: textColor
    ]

    (title as NSString).draw(at: NSPoint(x: CGFloat(pad), y: CGFloat(totalH - headerH + 12)), withAttributes: titleAttrs)

    let borderColor = CGColor(red: labelRGB.0, green: labelRGB.1, blue: labelRGB.2, alpha: 0.14)
    for (idx, item) in items.enumerated() {
        let col = idx % actualCols
        let row = idx / actualCols
        let x = pad + col * (cellW + pad)
        let y = totalH - headerH - pad - (row + 1) * cellH - row * pad

        cg.setStrokeColor(borderColor)
        cg.setLineWidth(1.0)
        cg.stroke(CGRect(x: x, y: y, width: cellW, height: cellH))

        let imgRect = CGRect(x: x + 6, y: y + labelH + 4, width: cellSize, height: cellSize)
        cg.interpolationQuality = .high
        cg.draw(item.image, in: imgRect)

        (item.label as NSString).draw(at: NSPoint(x: CGFloat(x + 8), y: CGFloat(y + 7)), withAttributes: labelAttrs)
    }

    NSGraphicsContext.restoreGraphicsState()
    guard let finalCG = rep.cgImage else {
        throw NSError(domain: "fix_assets", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create QA sheet"])
    }
    try saveCGPNG(finalCG, to: url)
}

func cropFaceZoom(_ cg: CGImage, faceBox: CGRect) -> CGImage {
    return cg.cropping(to: faceBox) ?? cg
}

// MARK: - Pack List & CLI

let ALL_PACKS = ["dafeiyu", "gemini-chan", "doubao-hanpi", "claude-ojou", "doujie-heisi", "gpt-dragon"]

// Approximate face crop rects (top-left origin on 512x512) for zoomed-in QA face verification
let FACE_ZOOM_RECTS: [String: CGRect] = [
    "dafeiyu":      CGRect(x: 156, y: 120, width: 200, height: 200),
    "gemini-chan":  CGRect(x: 156, y: 110, width: 200, height: 200),
    "doubao-hanpi": CGRect(x: 164, y: 80,  width: 190, height: 190),
    "claude-ojou":  CGRect(x: 196, y: 24,  width: 120, height: 120),
    "doujie-heisi": CGRect(x: 196, y: 24,  width: 120, height: 120),
    "gpt-dragon":   CGRect(x: 192, y: 28,  width: 128, height: 128),
]

func runAudit(packsDir: URL) {
    print("=== QUANTITATIVE ASSET AUDIT ===")
    for pack in ALL_PACKS {
        let dir = packsDir.appendingPathComponent(pack).appendingPathComponent("sprites")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter({ $0.pathExtension.lowercased() == "png" })
            .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) else { continue }
        print("\n[\(pack)]")
        let idleImg = RGBAImage.load(url: dir.appendingPathComponent("idle.png"))
        for f in files {
            guard let img = RGBAImage.load(url: f) else { continue }
            let m = computeMetrics(img)
            var extra = ""
            if let idle = idleImg, (f.lastPathComponent == "idle_blink.png" || f.lastPathComponent == "speaking_mouth.png") {
                let d = computeImageDiffPct(idle, img)
                extra = String(format: " | diffIdle(op=%.2f%% cv=%.2f%% px=%d)", d.opaqueDiffPct, d.canvasDiffPct, d.changedPixels)
            }
            let flag = (m.borderOpaque > 0 || m.residualGreen > 10 || m.magentaEdgePct > 5.0 || m.whiteEdgePct > 15.0 || m.enclosedHolePixels > 30) ? "WARN" : "OK  "
            print(String(format: "  [%@] %-18s brd=%-3d grn=%-4d mag=%5.1f%% wht=%5.1f%% holes=%-4d op=%4.1f%%%@",
                         flag, (f.lastPathComponent as NSString).utf8String!,
                         m.borderOpaque, m.residualGreen, m.magentaEdgePct, m.whiteEdgePct,
                         m.enclosedHolePixels, m.opaquePct, extra))
        }
    }
}

func runInspect(packsDir: URL) {
    // Detailed hole inspection for gpt-dragon/dragged_1.png
    let dragURL = packsDir.appendingPathComponent("gpt-dragon/sprites/dragged_1.png")
    if let img = RGBAImage.load(url: dragURL) {
        let holes = findEnclosedHoles(img, alphaThresh: 0.78)
        print("gpt-dragon/dragged_1.png enclosed holes (\(holes.count)):")
        for (i, c) in holes.enumerated() {
            print("  #\(i): px=\(c.pixels.count) bbox=(\(c.minX)..\(c.maxX), \(c.minY)..\(c.maxY))")
        }
    }
    // Detailed left-edge inspection for doubao-hanpi/peek.png
    let peekURL = packsDir.appendingPathComponent("doubao-hanpi/sprites/peek.png")
    if let img = RGBAImage.load(url: peekURL) {
        let bbox = img.visibleBBox(alphaThresh: 0.08)
        print("doubao-hanpi/peek.png bbox=(\(bbox.minX)..\(bbox.maxX), \(bbox.minY)..\(bbox.maxY))")
        for y in stride(from: 100, through: 480, by: 20) {
            var firstX = -1
            for x in 0..<img.width {
                if img.a[y * img.width + x] >= 0.2 { firstX = x; break }
            }
            print("  y=\(y): firstOpaqueX=\(firstX)")
        }
    }
}

func runFixKnown(packsDir: URL) throws {
    print("=== APPLYING TARGETED ASSET FIXES ===")

    // 1. De-magenta halo targets
    let magentaTargets: [(String, Bool)] = [
        ("claude-ojou/sprites/sleeping.png", true),
        ("doujie-heisi/sprites/sleeping.png", true),
        ("dafeiyu/sprites/sleeping.png", true),
        ("gpt-dragon/sprites/working_1.png", true),
        ("gpt-dragon/sprites/dragged_1.png", false),
        ("gpt-dragon/sprites/sleeping.png", false),
    ]
    for (rel, agg) in magentaTargets {
        let url = packsDir.appendingPathComponent(rel)
        guard var img = RGBAImage.load(url: url) else { continue }
        let before = computeMetrics(img)
        let n = cleanMagentaHalo(&img, maxEdgeDist: agg ? 6 : 4, aggressive: agg)
        try img.savePNG(to: url)
        let after = computeMetrics(img)
        print(String(format: "  [de-magenta] %-36s px=%-5d mag: %.1f%% -> %.1f%% | brd=%d",
                     (rel as NSString).utf8String!, n, before.magentaEdgePct, after.magentaEdgePct, after.borderOpaque))
    }

    // 2. De-green spill & fingertip green dot targets
    let greenTargets: [(String, Int, Bool)] = [
        ("doujie-heisi/sprites/walk_1.png", 10, true),
        ("doujie-heisi/sprites/walk_2.png", 10, true),
        ("doujie-heisi/sprites/peek.png", 12, true),
        ("doubao-hanpi/sprites/speaking.png", 10, true),
    ]
    for (rel, dist, olive) in greenTargets {
        let url = packsDir.appendingPathComponent(rel)
        guard var img = RGBAImage.load(url: url) else { continue }
        let before = computeMetrics(img)
        let n = cleanGreenSpill(&img, maxEdgeDist: dist, includeOlive: olive)
        let m = cleanMagentaHalo(&img, maxEdgeDist: 4, aggressive: false)
        try img.savePNG(to: url)
        let after = computeMetrics(img)
        print(String(format: "  [de-green]   %-36s gPx=%-5d mPx=%-4d grn: %d -> %d | mag: %.1f%% -> %.1f%%",
                     (rel as NSString).utf8String!, n, m, before.residualGreen, after.residualGreen, before.magentaEdgePct, after.magentaEdgePct))
    }

    // 3. De-white halo on gpt-dragon/sprites/sleeping.png
    do {
        let rel = "gpt-dragon/sprites/sleeping.png"
        let url = packsDir.appendingPathComponent(rel)
        if var img = RGBAImage.load(url: url) {
            let before = computeMetrics(img)
            let n = cleanWhiteHalo(&img)
            let m = cleanMagentaHalo(&img, maxEdgeDist: 4, aggressive: false)
            try img.savePNG(to: url)
            let after = computeMetrics(img)
            print(String(format: "  [de-white]   %-36s wPx=%-5d mPx=%-4d wht: %.1f%% -> %.1f%% | mag: %.1f%% -> %.1f%%",
                         (rel as NSString).utf8String!, n, m, before.whiteEdgePct, after.whiteEdgePct, before.magentaEdgePct, after.magentaEdgePct))
        }
    }

    // 4. Fill skirt holes on gpt-dragon/sprites/dragged_1.png
    do {
        let rel = "gpt-dragon/sprites/dragged_1.png"
        let url = packsDir.appendingPathComponent(rel)
        if var img = RGBAImage.load(url: url) {
            let before = computeMetrics(img)
            let comps = fillSkirtHoles(&img, maxHoleSize: 150, minYFilter: 240)
            try img.savePNG(to: url)
            let after = computeMetrics(img)
            print(String(format: "  [fill-holes] %-36s comps=%d holes: %d -> %d | brd=%d",
                         (rel as NSString).utf8String!, comps, before.enclosedHolePixels, after.enclosedHolePixels, after.borderOpaque))
        }
    }

    // 5. Left-align doubao-hanpi/sprites/peek.png
    do {
        let rel = "doubao-hanpi/sprites/peek.png"
        let url = packsDir.appendingPathComponent(rel)
        if var img = RGBAImage.load(url: url) {
            _ = fixDoubaoPeek(&img)
            try img.savePNG(to: url)
            let after = computeMetrics(img)
            print(String(format: "  [align-peek] %-36s brd=%d", (rel as NSString).utf8String!, after.borderOpaque))
        }
    }
}

func runComposeAll(packsDir: URL, refDir: URL) throws {
    print("=== COMPOSING PIXEL-LOCKED BLINK & SPEAKING_MOUTH FROM NANO BANANA REFS ===")
    for pack in ALL_PACKS {
        let spritesDir = packsDir.appendingPathComponent(pack).appendingPathComponent("sprites")
        let idleURL = spritesDir.appendingPathComponent("idle.png")
        guard let idle = RGBAImage.load(url: idleURL) else {
            fputs("Missing \(idleURL.path)\n", stderr)
            continue
        }

        // 1) idle_blink.png
        var blinkEyeBottomY: Int? = nil
        let blinkRefURL = refDir.appendingPathComponent("\(pack)_blink.jpg")
        if let ref = RGBAImage.load(url: blinkRefURL, resizeTo: (idle.width, idle.height)) {
            let (out, res) = composeFaceFromRef(idle: idle, refRaw: ref, mode: "blink")
            let outURL = spritesDir.appendingPathComponent("idle_blink.png")
            try out.savePNG(to: outURL)
            blinkEyeBottomY = res.maskBBox.3
            let m = computeMetrics(out)
            print(String(format: "  [blink] %-14s shift=(%+.2f,%+.2f) mask=%-5d bbox=(%d..%d,%d..%d) diffOp=%.2f%% diffCv=%.2f%% brd=%d",
                         (pack as NSString).utf8String!, res.bestDX, res.bestDY, res.maskPixels,
                         res.maskBBox.0, res.maskBBox.2, res.maskBBox.1, res.maskBBox.3,
                         res.opaqueDiffPct, res.canvasDiffPct, m.borderOpaque))
        } else {
            fputs("Missing blink ref: \(blinkRefURL.path)\n", stderr)
        }

        // 2) speaking_mouth.png — constrain mouth search strictly below detected eye band so eyebrows never hijack mouth!
        let mouthRefURL = refDir.appendingPathComponent("\(pack)_mouth.jpg")
        if let ref = RGBAImage.load(url: mouthRefURL, resizeTo: (idle.width, idle.height)) {
            var mouthROI: (Int, Int, Int, Int)? = nil
            if let eyeBot = blinkEyeBottomY {
                let bbox = idle.visibleBBox(alphaThresh: 0.2)
                let cx = (bbox.minX + bbox.maxX) / 2
                let halfW = max(30, Int(Double(bbox.maxX - bbox.minX) * 0.28))
                let y0 = max(0, eyeBot - 6)
                let y1 = min(idle.height - 1, eyeBot + max(36, Int(Double(bbox.maxY - bbox.minY) * 0.22)))
                mouthROI = (max(0, cx - halfW), y0, min(idle.width - 1, cx + halfW), y1)
            }
            let (out, res) = composeFaceFromRef(idle: idle, refRaw: ref, mode: "mouth", customROI: mouthROI)
            let outURL = spritesDir.appendingPathComponent("speaking_mouth.png")
            try out.savePNG(to: outURL)
            let m = computeMetrics(out)
            print(String(format: "  [mouth] %-14s shift=(%+.2f,%+.2f) mask=%-5d bbox=(%d..%d,%d..%d) diffOp=%.2f%% diffCv=%.2f%% brd=%d",
                         (pack as NSString).utf8String!, res.bestDX, res.bestDY, res.maskPixels,
                         res.maskBBox.0, res.maskBBox.2, res.maskBBox.1, res.maskBBox.3,
                         res.opaqueDiffPct, res.canvasDiffPct, m.borderOpaque))
        } else {
            fputs("Missing mouth ref: \(mouthRefURL.path)\n", stderr)
        }
    }
}

func runQASheets(packsDir: URL, outDir: URL) throws {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    // Sheet 1: All 10 fixed defect sprites (dark & light)
    let fixedList: [(String, String)] = [
        ("claude sleeping", "claude-ojou/sprites/sleeping.png"),
        ("doujie sleeping", "doujie-heisi/sprites/sleeping.png"),
        ("dafeiyu sleeping","dafeiyu/sprites/sleeping.png"),
        ("gpt sleeping",    "gpt-dragon/sprites/sleeping.png"),
        ("gpt dragged_1",   "gpt-dragon/sprites/dragged_1.png"),
        ("gpt working_1",   "gpt-dragon/sprites/working_1.png"),
        ("doujie walk_1",   "doujie-heisi/sprites/walk_1.png"),
        ("doujie walk_2",   "doujie-heisi/sprites/walk_2.png"),
        ("doujie peek",     "doujie-heisi/sprites/peek.png"),
        ("doubao speaking", "doubao-hanpi/sprites/speaking.png"),
        ("doubao peek",     "doubao-hanpi/sprites/peek.png"),
    ]
    var fixedItems = [(String, CGImage)]()
    for (lbl, rel) in fixedList {
        let u = packsDir.appendingPathComponent(rel)
        if let src = CGImageSourceCreateWithURL(u as CFURL, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            fixedItems.append((lbl, cg))
        }
    }
    try renderQASheet(items: fixedItems, cols: 5, cellSize: 280,
                      bgRGB: (0.118, 0.118, 0.118), labelRGB: (0.94, 0.94, 0.96),
                      title: "Fixed Sprites QA — Dark Desktop (#1E1E1E)",
                      to: outDir.appendingPathComponent("fixed_sprites_dark.png"))
    try renderQASheet(items: fixedItems, cols: 5, cellSize: 280,
                      bgRGB: (0.961, 0.961, 0.969), labelRGB: (0.12, 0.12, 0.14),
                      title: "Fixed Sprites QA — Light Desktop (#F5F5F7)",
                      to: outDir.appendingPathComponent("fixed_sprites_light.png"))

    // Sheet 2: All 6 characters full body (idle | idle_blink | speaking_mouth) dark & light
    var faceFullItems = [(String, CGImage)]()
    var faceZoomItems = [(String, CGImage)]()
    for pack in ALL_PACKS {
        let dir = packsDir.appendingPathComponent(pack).appendingPathComponent("sprites")
        let zoomRect = FACE_ZOOM_RECTS[pack] ?? CGRect(x: 156, y: 80, width: 200, height: 200)
        for state in ["idle", "idle_blink", "speaking_mouth"] {
            let u = dir.appendingPathComponent("\(state).png")
            if let src = CGImageSourceCreateWithURL(u as CFURL, nil),
               let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                faceFullItems.append(("\(pack) \(state)", cg))
                faceZoomItems.append(("\(pack) \(state)", cropFaceZoom(cg, faceBox: zoomRect)))
            }
        }
    }
    try renderQASheet(items: faceFullItems, cols: 3, cellSize: 280,
                      bgRGB: (0.118, 0.118, 0.118), labelRGB: (0.94, 0.94, 0.96),
                      title: "6 Packs Full Body (idle / blink / mouth) — Dark (#1E1E1E)",
                      to: outDir.appendingPathComponent("faces_full_dark.png"))
    try renderQASheet(items: faceFullItems, cols: 3, cellSize: 280,
                      bgRGB: (0.961, 0.961, 0.969), labelRGB: (0.12, 0.12, 0.14),
                      title: "6 Packs Full Body (idle / blink / mouth) — Light (#F5F5F7)",
                      to: outDir.appendingPathComponent("faces_full_light.png"))
    try renderQASheet(items: faceZoomItems, cols: 3, cellSize: 260,
                      bgRGB: (0.118, 0.118, 0.118), labelRGB: (0.94, 0.94, 0.96),
                      title: "6 Packs Face Zoom (idle / blink / mouth) — Dark (#1E1E1E)",
                      to: outDir.appendingPathComponent("faces_zoom_dark.png"))
    try renderQASheet(items: faceZoomItems, cols: 3, cellSize: 260,
                      bgRGB: (0.961, 0.961, 0.969), labelRGB: (0.12, 0.12, 0.14),
                      title: "6 Packs Face Zoom (idle / blink / mouth) — Light (#F5F5F7)",
                      to: outDir.appendingPathComponent("faces_zoom_light.png"))

    print("Wrote 6 QA sheets to \(outDir.path)")
}

// MARK: - Main

let cliArgs = Array(CommandLine.arguments.dropFirst())
if cliArgs.isEmpty {
    fputs("Usage:\n  fix_assets --audit <packs_dir>\n  fix_assets --inspect <packs_dir>\n  fix_assets --fix-known <packs_dir>\n  fix_assets --compose-face <idle.png> <ref.jpg> <out.png> [--mode blink|mouth] [--roi x0,y0,x1,y1]\n  fix_assets --compose-all <packs_dir> <ref_dir>\n  fix_assets --qa-sheets <packs_dir> <out_dir>\n", stderr)
    exit(2)
}

switch cliArgs[0] {
case "--audit":
    guard cliArgs.count >= 2 else { exit(2) }
    runAudit(packsDir: URL(fileURLWithPath: cliArgs[1]))

case "--inspect":
    guard cliArgs.count >= 2 else { exit(2) }
    runInspect(packsDir: URL(fileURLWithPath: cliArgs[1]))

case "--fix-known":
    guard cliArgs.count >= 2 else { exit(2) }
    try runFixKnown(packsDir: URL(fileURLWithPath: cliArgs[1]))

case "--compose-face":
    guard cliArgs.count >= 4 else { exit(2) }
    let idleURL = URL(fileURLWithPath: cliArgs[1])
    let refURL = URL(fileURLWithPath: cliArgs[2])
    let outURL = URL(fileURLWithPath: cliArgs[3])
    var mode = "blink"
    var roi: (Int, Int, Int, Int)? = nil
    var j = 4
    while j < cliArgs.count {
        if cliArgs[j] == "--mode", j + 1 < cliArgs.count { mode = cliArgs[j + 1]; j += 2 }
        else if cliArgs[j] == "--roi", j + 1 < cliArgs.count {
            let p = cliArgs[j + 1].split(separator: ",").compactMap { Int($0) }
            if p.count == 4 { roi = (p[0], p[1], p[2], p[3]) }
            j += 2
        } else { j += 1 }
    }
    guard let idle = RGBAImage.load(url: idleURL),
          let ref = RGBAImage.load(url: refURL, resizeTo: (idle.width, idle.height)) else {
        fputs("Failed to load images\n", stderr); exit(1)
    }
    let (out, res) = composeFaceFromRef(idle: idle, refRaw: ref, mode: mode, customROI: roi)
    try out.savePNG(to: outURL)
    print(String(format: "COMPOSED (%@) shift=(%+.2f,%+.2f) mask=%d bbox=(%d..%d,%d..%d) diffOp=%.2f%% diffCv=%.2f%%",
                 mode, res.bestDX, res.bestDY, res.maskPixels,
                 res.maskBBox.0, res.maskBBox.2, res.maskBBox.1, res.maskBBox.3,
                 res.opaqueDiffPct, res.canvasDiffPct))

case "--compose-all":
    guard cliArgs.count >= 3 else { exit(2) }
    try runComposeAll(packsDir: URL(fileURLWithPath: cliArgs[1]), refDir: URL(fileURLWithPath: cliArgs[2]))

case "--qa-sheets":
    guard cliArgs.count >= 3 else { exit(2) }
    try runQASheets(packsDir: URL(fileURLWithPath: cliArgs[1]), outDir: URL(fileURLWithPath: cliArgs[2]))

default:
    fputs("Unknown command: \(cliArgs[0])\n", stderr)
    exit(2)
}
