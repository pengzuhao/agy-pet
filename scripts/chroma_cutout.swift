#!/usr/bin/env swift
// Studio-grade global chroma-key matting, optical color unmixing + despill,
// baseline-consistent sprite framing, and dual-background (dark/light) QA generator.
//
// Modes:
//   1) Single sprite cutout:
//      chroma_cutout <input.png> <output.png> [--size 512] [--max-height 0.88] [--pad-bottom 0.055] [--pad-side 0.075]
//   2) Dual-background QA contact sheets + alpha stats:
//      chroma_cutout --qa <sprites_dir> <out_dark.png> <out_light.png>
//   3) Self-test synthetic torture verification:
//      chroma_cutout --selftest <scratch_dir>

import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Helpers

func savePNG(_ cgImage: CGImage, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "chroma_cutout", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "chroma_cutout", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
}

func loadCGImage(at url: URL) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

@inline(__always)
func clamp01(_ x: Float) -> Float {
    return max(0.0, min(1.0, x))
}

@inline(__always)
func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
    let t = clamp01((x - edge0) / max(1e-5, edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)
}

@inline(__always)
func rgbToHSV(_ r: Float, _ g: Float, _ b: Float) -> (h: Float, s: Float, v: Float) {
    let maxC = max(r, max(g, b))
    let minC = min(r, min(g, b))
    let delta = maxC - minC
    let v = maxC
    let s: Float = maxC > 1e-5 ? (delta / maxC) : 0.0
    var h: Float = 0.0
    if delta > 1e-5 {
        if maxC == r {
            h = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
        } else if maxC == g {
            h = 60.0 * (((b - r) / delta) + 2.0)
        } else {
            h = 60.0 * (((r - g) / delta) + 4.0)
        }
        if h < 0 { h += 360.0 }
    }
    return (h, s, v)
}

// MARK: - Core Chroma-Key Matting + Despill

struct CutoutOptions {
    var targetSize: Int = 512
    var maxHeightFrac: Double = 0.88
    var padBottomFrac: Double = 0.055
    var padSideFrac: Double = 0.075
    var lowThresh: Float = 0.035
    var highFactor: Float = 0.80
    var align: String = "bottom" // bottom | top | center | left | right
    var globalDespill: Bool = false
}

func chromaCutoutTight(srcCG: CGImage, opts: CutoutOptions) -> CGImage? {
    let w = srcCG.width
    let h = srcCG.height
    let count = w * h
    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // Draw into RGBA8 premultiplied buffer (input is opaque PNG/JPG so premul == straight)
    var rawBytes = [UInt8](repeating: 0, count: count * 4)
    guard let readCtx = CGContext(
        data: &rawBytes,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    readCtx.draw(srcCG, in: CGRect(x: 0, y: 0, width: w, height: h))

    // Unpremultiply into float RGB [0,1] + original alpha
    var inR = [Float](repeating: 0, count: count)
    var inG = [Float](repeating: 0, count: count)
    var inB = [Float](repeating: 0, count: count)
    var inA = [Float](repeating: 1, count: count)

    for i in 0..<count {
        let off = i * 4
        let a = Float(rawBytes[off + 3]) / 255.0
        inA[i] = a
        if a > 1e-3 {
            inR[i] = min(1.0, (Float(rawBytes[off]) / 255.0) / a)
            inG[i] = min(1.0, (Float(rawBytes[off + 1]) / 255.0) / a)
            inB[i] = min(1.0, (Float(rawBytes[off + 2]) / 255.0) / a)
        }
    }

    // Step 1: Auto-calibrate chroma-green key color from outer border pixels
    var borderR = [Float]()
    var borderG = [Float]()
    var borderB = [Float]()
    borderR.reserveCapacity((w + h) * 4)
    borderG.reserveCapacity((w + h) * 4)
    borderB.reserveCapacity((w + h) * 4)

    func sampleBorder(_ x: Int, _ y: Int) {
        let idx = y * w + x
        if inA[idx] < 0.5 { return }
        let r = inR[idx], g = inG[idx], b = inB[idx]
        if g > max(r, b) + 0.15 {
            borderR.append(r)
            borderG.append(g)
            borderB.append(b)
        }
    }

    let borderBand = max(2, min(8, min(w, h) / 40))
    for y in 0..<borderBand {
        for x in 0..<w {
            sampleBorder(x, y)
            sampleBorder(x, h - 1 - y)
        }
    }
    for y in borderBand..<(h - borderBand) {
        for x in 0..<borderBand {
            sampleBorder(x, y)
            sampleBorder(w - 1 - x, y)
        }
    }

    func median(_ arr: [Float], fallback: Float) -> Float {
        guard !arr.isEmpty else { return fallback }
        let sorted = arr.sorted()
        return sorted[sorted.count / 2]
    }

    let keyR = median(borderR, fallback: 0.0)
    let keyG = median(borderG, fallback: 1.0)
    let keyB = median(borderB, fallback: 0.0)
    let keyExcess = max(0.35, keyG - max(keyR, keyB))

    // Step 2: Global per-pixel chroma-key alpha extraction (handles enclosed holes globally!)
    var alpha = [Float](repeating: 0, count: count)
    var relGreenArr = [Float](repeating: 0, count: count)
    var hueDistArr = [Float](repeating: 180, count: count)

    let lowT = opts.lowThresh
    let highT = max(lowT + 0.15, keyExcess * opts.highFactor)

    for i in 0..<count {
        if inA[i] < 0.02 {
            alpha[i] = 0.0
            continue
        }
        let r = inR[i], g = inG[i], b = inB[i]
        let maxRB = max(r, b)
        let greenExcess = g - maxRB
        let (hue, sat, _) = rgbToHSV(r, g, b)
        let hueDist = min(abs(hue - 120.0), 360.0 - abs(hue - 120.0))
        hueDistArr[i] = hueDist
        let relGreen = g > 0.02 ? (greenExcess / g) : 0.0
        relGreenArr[i] = relGreen

        if greenExcess <= lowT || hueDist >= 52.0 {
            alpha[i] = inA[i]
            continue
        }

        // Smooth hue gate centered on chroma green (120 deg)
        let hGate = 1.0 - smoothstep(26.0, 52.0, hueDist)

        // Primary optical green-excess matte
        let excessMatte = clamp01((greenExcess - lowT) / (highT - lowT))

        // Secondary shaded-green matte (kills darker green shadows cast on chroma backdrop)
        // Only triggers when pixel is strongly green-saturated (relGreen > 0.50 & sat > 0.45)
        let shadeMatte = smoothstep(0.48, 0.72, relGreen) * smoothstep(0.42, 0.65, sat) * smoothstep(0.06, 0.18, greenExcess)

        let bgFraction = max(excessMatte, shadeMatte) * hGate
        alpha[i] = clamp01(inA[i] * (1.0 - bgFraction))
    }

    // Step 3: Clean up soft green shadows / compression halo further than 2px from solid foreground
    var nearSolid = [Bool](repeating: false, count: count)
    var solidMask = [Bool](repeating: false, count: count)
    for i in 0..<count {
        if alpha[i] >= 0.86 { solidMask[i] = true }
    }
    let dilateR = 2
    for y in 0..<h {
        for x in 0..<w {
            let idx = y * w + x
            if solidMask[idx] {
                nearSolid[idx] = true
                continue
            }
            var found = false
            let y0 = max(0, y - dilateR), y1 = min(h - 1, y + dilateR)
            let x0 = max(0, x - dilateR), x1 = min(w - 1, x + dilateR)
            outer: for ny in y0...y1 {
                let rowOff = ny * w
                for nx in x0...x1 {
                    if solidMask[rowOff + nx] {
                        found = true
                        break outer
                    }
                }
            }
            nearSolid[idx] = found
        }
    }

    for i in 0..<count {
        if !nearSolid[i] && alpha[i] > 0.0 && alpha[i] < 0.84 {
            if relGreenArr[i] > 0.24 && hueDistArr[i] < 46.0 {
                alpha[i] = 0.0
            }
        }
        // Zero out tiny sub-threshold haze everywhere
        if alpha[i] < 0.03 {
            alpha[i] = 0.0
        }
    }

    // Step 4: Remove tiny isolated noise specks (< 24 pixels connected component)
    var visited = [Bool](repeating: false, count: count)
    var queue = [Int]()
    queue.reserveCapacity(1024)
    for i in 0..<count {
        if visited[i] || alpha[i] <= 0.05 { continue }
        queue.removeAll(keepingCapacity: true)
        visited[i] = true
        queue.append(i)
        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            let cx = cur % w
            let cy = cur / w
            if cx > 0 {
                let n = cur - 1
                if !visited[n] && alpha[n] > 0.05 { visited[n] = true; queue.append(n) }
            }
            if cx + 1 < w {
                let n = cur + 1
                if !visited[n] && alpha[n] > 0.05 { visited[n] = true; queue.append(n) }
            }
            if cy > 0 {
                let n = cur - w
                if !visited[n] && alpha[n] > 0.05 { visited[n] = true; queue.append(n) }
            }
            if cy + 1 < h {
                let n = cur + w
                if !visited[n] && alpha[n] > 0.05 { visited[n] = true; queue.append(n) }
            }
        }
        if queue.count < 24 {
            for idx in queue { alpha[idx] = 0.0 }
        }
    }

    // Step 5: Compute distance from transparent background (up to 6px) for boundary skin/bounce despill
    var distToBG = [Int](repeating: 99, count: count)
    var bq = [Int]()
    bq.reserveCapacity(count / 4)
    for i in 0..<count {
        if alpha[i] <= 0.02 {
            distToBG[i] = 0
            bq.append(i)
        }
    }
    var bHead = 0
    while bHead < bq.count {
        let cur = bq[bHead]
        bHead += 1
        let d = distToBG[cur]
        if d >= 6 { continue }
        let nd = d + 1
        let cx = cur % w
        let cy = cur / w
        if cx > 0 {
            let n = cur - 1
            if nd < distToBG[n] { distToBG[n] = nd; bq.append(n) }
        }
        if cx + 1 < w {
            let n = cur + 1
            if nd < distToBG[n] { distToBG[n] = nd; bq.append(n) }
        }
        if cy > 0 {
            let n = cur - w
            if nd < distToBG[n] { distToBG[n] = nd; bq.append(n) }
        }
        if cy + 1 < h {
            let n = cur + w
            if nd < distToBG[n] { distToBG[n] = nd; bq.append(n) }
        }
    }

    // Step 6: Optical foreground color unmixing + studio despill + boundary green-bounce removal
    // Eliminates BOTH dark/gray edge fringes on light backgrounds AND green/yellow-green halos on peach skin!
    var outBytes = [UInt8](repeating: 0, count: count * 4)

    for i in 0..<count {
        let a = alpha[i]
        if a <= 0.001 { continue }

        var fr = inR[i]
        var fg = inG[i]
        var fb = inB[i]

        let origR = fr
        let origG = fg
        let origB = fb
        // Preserve any pre-existing genuine magenta/red/pink deficit (min(R,B) - G),
        // but NEVER allow optical unmixing or green despill to push fg below min(fr, fb)
        // and manufacture artificial neon magenta/pink halos on edges!
        let origDeficit = max(0.0, min(origR, origB) - origG)

        // Optical unmixing on semi-transparent anti-aliased edge pixels:
        // C = a * F + (1 - a) * K  =>  F = (C - (1 - a) * K) / a
        if a < 0.995 {
            // Avoid extreme 1/a gain blow-up on very low-alpha pixels that turns faint tint into neon magenta
            let invA = 1.0 / max(a, 0.24)
            let bgContrib = 1.0 - a
            let unmixR = clamp01((fr - bgContrib * keyR) * invA)
            let unmixG = clamp01((fg - bgContrib * keyG) * invA)
            let unmixB = clamp01((fb - bgContrib * keyB) * invA)
            // Floor fg at min(unmixR, unmixB) - origDeficit so unmixing never creates artificial magenta
            let safeGFloor = max(0.0, min(unmixR, unmixB) - origDeficit)
            fr = unmixR
            fb = unmixB
            fg = max(unmixG, safeGFloor)
        }

        // Primary green-spill suppression (handles all green-dominant edge & bounce pixels)
        // Strictly forbids pushing fg below min(fr, fb) (prevents bright magenta/pink halo).
        let avgRB = 0.5 * (fr + fb)
        let maxRB = max(fr, fb)
        let minRB = min(fr, fb)
        let (fh, _, _) = rgbToHSV(fr, fg, fb)
        let fHueDist = min(abs(fh - 120.0), 360.0 - abs(fh - 120.0))

        // Preserve vibrant golden yellow props (e.g. stars: very bright R & G, very low B)
        let isVibrantGold = (fr > 0.85 && fg > 0.68 && fb < 0.36 && (fr - fg) > 0.05)

        if !isVibrantGold && fg > avgRB && fHueDist < 62.0 {
            let hueWeight = 1.0 - smoothstep(32.0, 62.0, fHueDist)
            // Target G stays safely in [minRB, maxRB] — never below min(fr, fb)!
            let rawTargetG: Float = (a < 0.96) ? avgRB : (0.55 * avgRB + 0.45 * maxRB)
            let targetG = max(minRB, rawTargetG)
            let spill = fg - targetG
            if spill > 0 {
                let strength: Float = (a < 0.96) ? 1.0 : smoothstep(0.005, 0.08, fg - maxRB) * 1.0
                let suppressed = spill * hueWeight * strength
                fg = max(minRB, fg - suppressed)
                // Gentle luminance recovery on R/B only up to current fg so R&B never jump above G into magenta
                let lumBoost = min(suppressed * 0.12 * (1.0 - a), max(0.0, fg - minRB) * 0.5)
                fr = clamp01(fr + lumBoost)
                fb = clamp01(fb + lumBoost)
                // Re-enforce invariant: despill never creates fg < min(fr, fb)
                fg = max(fg, min(fr, fb) - origDeficit)
            }
        }

        // Secondary bounce despill:
        // Default: 1..6px from transparency; with --global-despill: across entire foreground
        // (eliminates green bleed through sheer ivory lace / translucent wings on non-green characters!)
        let dBG = distToBG[i]
        if !isVibrantGold && (opts.globalDespill || dBG <= 6) {
            let prox: Float = opts.globalDespill ? 1.0 : (1.0 - Float(dBG - 1) / 6.0)
            let safeFloor = max(0.0, min(fr, fb) - origDeficit)
            let naturalG = max(safeFloor, 0.56 * fr + 0.44 * fb)
            if fg > naturalG {
                let excess = fg - naturalG
                let isBlueProp = (fb > fr + 0.12 && fb > fg)
                if !isBlueProp {
                    let pull = excess * prox * ((a < 0.95 || opts.globalDespill) ? 1.0 : 0.85)
                    fg = max(safeFloor, fg - pull)
                    if fr > fb + 0.06 && dBG <= 3 {
                        fr = clamp01(fr + pull * 0.14)
                    }
                    // Final magenta guard: fg must never drop below min(fr, fb) - origDeficit
                    fg = max(fg, max(0.0, min(fr, fb) - origDeficit))
                }
            }
        }

        // Write premultiplied RGBA8
        let off = i * 4
        outBytes[off]     = UInt8(clamp01(fr * a) * 255.0 + 0.5)
        outBytes[off + 1] = UInt8(clamp01(fg * a) * 255.0 + 0.5)
        outBytes[off + 2] = UInt8(clamp01(fb * a) * 255.0 + 0.5)
        outBytes[off + 3] = UInt8(clamp01(a) * 255.0 + 0.5)
    }

    // Step 6: Compute tight visible bounding box (alpha >= 16)
    var minX = w, maxX = -1, minY = h, maxY = -1
    for y in 0..<h {
        let rowOff = y * w
        for x in 0..<w {
            let a = outBytes[(rowOff + x) * 4 + 3]
            if a >= 16 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
    }

    if minX > maxX || minY > maxY {
        minX = 0; maxX = w - 1; minY = 0; maxY = h - 1
    } else {
        // 1px safety pad around tight crop so anti-aliased edge isn't clipped
        minX = max(0, minX - 1)
        minY = max(0, minY - 1)
        maxX = min(w - 1, maxX + 1)
        maxY = min(h - 1, maxY + 1)
    }

    guard let cleanedCtx = CGContext(
        data: &outBytes,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let cleanedFull = cleanedCtx.makeImage() else { return nil }

    let cropRect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    return cleanedFull.cropping(to: cropRect)
}

func frameSprite(_ cropped: CGImage, opts: CutoutOptions, fixedScale: Double? = nil) -> CGImage? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let size = opts.targetSize
    let padSide = Double(size) * opts.padSideFrac
    let padBottom = Double(size) * opts.padBottomFrac
    let availW = Double(size) - padSide * 2.0
    let availH = Double(size) * min(opts.maxHeightFrac, 1.0 - opts.padBottomFrac - 0.04)

    let autoScale = min(availW / Double(cropped.width), availH / Double(cropped.height))
    let scale = min(autoScale, fixedScale ?? autoScale)
    let drawW = Double(cropped.width) * scale
    let drawH = Double(cropped.height) * scale

    var drawX = (Double(size) - drawW) * 0.5
    var drawY = padBottom // CoreGraphics origin is bottom-left!
    switch opts.align {
    case "top":
        drawY = Double(size) - padBottom - drawH
    case "center":
        drawY = (Double(size) - drawH) * 0.5
    case "left":
        drawX = 0.0
        drawY = (Double(size) - drawH) * 0.5
    case "right":
        drawX = Double(size) - drawW
        drawY = (Double(size) - drawH) * 0.5
    default:
        break
    }

    guard let outCtx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    outCtx.clear(CGRect(x: 0, y: 0, width: size, height: size))
    outCtx.interpolationQuality = .high
    outCtx.draw(cropped, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
    return outCtx.makeImage()
}

func chromaCutout(srcCG: CGImage, opts: CutoutOptions) -> CGImage? {
    guard let tight = chromaCutoutTight(srcCG: srcCG, opts: opts) else { return nil }
    return frameSprite(tight, opts: opts)
}

/// Auto-locate the greenest horizontal & vertical split gutters near center [42%..58%] of a 2x2 sprite sheet,
/// slice into 4 quadrants with inner gutter trimming, run chroma matting, and frame with optional unified scale.
func slice2x2Sheet(inputURL: URL, outURLs: [URL], opts: CutoutOptions, sameScale: Bool, gutterFrac: Double) throws {
    guard outURLs.count == 4, let srcCG = loadCGImage(at: inputURL) else {
        throw NSError(domain: "chroma_cutout", code: 20, userInfo: [NSLocalizedDescriptionKey: "Failed to load 2x2 sheet \(inputURL.path)"])
    }
    let w = srcCG.width, h = srcCG.height
    let cs = CGColorSpaceCreateDeviceRGB()
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(
        data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { exit(1) }
    ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: w, height: h))

    // Score each candidate column x in [42%..58%] and row y in [42%..58%] by pure-green pixel count,
    // and pick the MIDPOINT of the widest green gap (never the first/last edge of the band!).
    var colScores = [(Int, Int)]()
    var maxXScore = -1
    for x in Int(Double(w) * 0.42)...Int(Double(w) * 0.58) {
        var score = 0
        for y in stride(from: 0, to: h, by: 2) {
            let off = (y * w + x) * 4
            let r = Int(bytes[off]), g = Int(bytes[off + 1]), b = Int(bytes[off + 2])
            if g > max(r, b) + 60 { score += 1 }
        }
        colScores.append((x, score))
        if score > maxXScore { maxXScore = score }
    }
    let bestXs = colScores.filter { $0.1 >= maxXScore - 2 }.map(\.0)
    let bestX = bestXs.isEmpty ? (w / 2) : (bestXs.first! + bestXs.last!) / 2

    var rowScores = [(Int, Int)]()
    var maxYScore = -1
    for y in Int(Double(h) * 0.42)...Int(Double(h) * 0.58) {
        var score = 0
        let rowOff = y * w
        for x in stride(from: 0, to: w, by: 2) {
            let off = (rowOff + x) * 4
            let r = Int(bytes[off]), g = Int(bytes[off + 1]), b = Int(bytes[off + 2])
            if g > max(r, b) + 60 { score += 1 }
        }
        rowScores.append((y, score))
        if score > maxYScore { maxYScore = score }
    }
    let bestYs = rowScores.filter { $0.1 >= maxYScore - 2 }.map(\.0)
    let bestY = bestYs.isEmpty ? (h / 2) : (bestYs.first! + bestYs.last!) / 2

    let gx = max(1, Int(Double(w) * gutterFrac))
    let gy = max(1, Int(Double(h) * gutterFrac))
    let outerPadX = max(1, Int(Double(w) * 0.004))
    let outerPadY = max(1, Int(Double(h) * 0.004))

    // CGImage.cropping uses top-left origin!
    let rects = [
        CGRect(x: outerPadX, y: outerPadY, width: max(10, bestX - gx - outerPadX), height: max(10, bestY - gy - outerPadY)), // TL
        CGRect(x: bestX + gx, y: outerPadY, width: max(10, w - outerPadX - (bestX + gx)), height: max(10, bestY - gy - outerPadY)), // TR
        CGRect(x: outerPadX, y: bestY + gy, width: max(10, bestX - gx - outerPadX), height: max(10, h - outerPadY - (bestY + gy))), // BL
        CGRect(x: bestX + gx, y: bestY + gy, width: max(10, w - outerPadX - (bestX + gx)), height: max(10, h - outerPadY - (bestY + gy))), // BR
    ]
    print(String(format: "SLICE-2x2 %@ (%dx%d) split=(%d, %d) gutter=(%d,%d) sameScale=%@",
                 inputURL.lastPathComponent, w, h, bestX, bestY, gx, gy, sameScale ? "true" : "false"))

    var tightImages = [CGImage]()
    for (idx, r) in rects.enumerated() {
        guard let qCG = srcCG.cropping(to: r),
              let tight = chromaCutoutTight(srcCG: qCG, opts: opts) else {
            throw NSError(domain: "chroma_cutout", code: 21, userInfo: [NSLocalizedDescriptionKey: "Failed to cutout quadrant \(idx)"])
        }
        tightImages.append(tight)
    }

    // If sameScale, compute one uniform scale across all 4 frames so head/body proportions stay rock-solid locked!
    var sharedScale: Double? = nil
    if sameScale {
        let size = opts.targetSize
        let availW = Double(size) * (1.0 - opts.padSideFrac * 2.0)
        let availH = Double(size) * min(opts.maxHeightFrac, 1.0 - opts.padBottomFrac - 0.04)
        let maxW = Double(tightImages.map(\.width).max() ?? 1)
        let maxH = Double(tightImages.map(\.height).max() ?? 1)
        sharedScale = min(availW / maxW, availH / maxH)
    }

    for (idx, tight) in tightImages.enumerated() {
        guard let framed = frameSprite(tight, opts: opts, fixedScale: sharedScale) else {
            throw NSError(domain: "chroma_cutout", code: 22, userInfo: [NSLocalizedDescriptionKey: "Failed to frame quadrant \(idx)"])
        }
        try savePNG(framed, to: outURLs[idx])
        let qa = analyzeSprite(name: outURLs[idx].deletingPathExtension().lastPathComponent, cg: framed)
        print(String(format: "  [%d] %-14s %dx%d | borderOpaque=%d | residualGreen=%d | solid=%.1f%% | bboxH=%.1f%% | bottom=%.1f%%",
                     idx, (qa.name as NSString).utf8String!, qa.width, qa.height, qa.opaqueBorderPixels, qa.residualGreenPixels, qa.opaquePct, qa.bboxHeightPct, qa.bottomMarginPct))
    }
}

// MARK: - QA Stats & Dual-Background Contact Sheet

struct SpriteQA {
    let name: String
    let width: Int
    let height: Int
    let opaqueBorderPixels: Int
    let residualGreenPixels: Int
    let opaquePct: Double
    let bboxHeightPct: Double
    let bottomMarginPct: Double
}

func analyzeSprite(name: String, cg: CGImage) -> SpriteQA {
    let w = cg.width, h = cg.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

    var borderOpaque = 0
    var residualGreen = 0
    var solidCount = 0
    var minY = h, maxY = -1

    for y in 0..<h {
        for x in 0..<w {
            let off = (y * w + x) * 4
            let a = Int(bytes[off + 3])
            if (x == 0 || x == w - 1 || y == 0 || y == h - 1) && a > 5 {
                borderOpaque += 1
            }
            if a >= 16 {
                solidCount += 1
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
            if a > 30 {
                let r = min(255, Int(bytes[off]) * 255 / a)
                let g = min(255, Int(bytes[off + 1]) * 255 / a)
                let b = min(255, Int(bytes[off + 2]) * 255 / a)
                if g > max(r, b) + 32 {
                    residualGreen += 1
                }
            }
        }
    }

    let bboxH = (maxY >= minY) ? Double(maxY - minY + 1) / Double(h) * 100.0 : 0.0
    // In top-down buffer coordinates, maxY is nearest bottom edge
    let bottomMargin = (maxY >= 0) ? Double(h - 1 - maxY) / Double(h) * 100.0 : 100.0
    let opaquePct = Double(solidCount) / Double(w * h) * 100.0

    return SpriteQA(
        name: name,
        width: w,
        height: h,
        opaqueBorderPixels: borderOpaque,
        residualGreenPixels: residualGreen,
        opaquePct: opaquePct,
        bboxHeightPct: bboxH,
        bottomMarginPct: bottomMargin
    )
}

func renderContactSheet(items: [(name: String, image: CGImage)], bgRGB: (CGFloat, CGFloat, CGFloat), labelRGB: (CGFloat, CGFloat, CGFloat), title: String, to url: URL) throws {
    let cols = min(3, max(1, items.count))
    let rows = (items.count + cols - 1) / cols
    let cellW = 360
    let cellH = 400
    let headerH = 54
    let pad = 20
    let totalW = cols * cellW + (cols + 1) * pad
    let totalH = headerH + rows * cellH + (rows + 1) * pad

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: totalW,
        pixelsHigh: totalH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: totalW * 4,
        bitsPerPixel: 32
    )!

    NSGraphicsContext.saveGraphicsState()
    let nsCtx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext

    // Fill background
    cg.setFillColor(red: bgRGB.0, green: bgRGB.1, blue: bgRGB.2, alpha: 1.0)
    cg.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

    let textColor = NSColor(calibratedRed: labelRGB.0, green: labelRGB.1, blue: labelRGB.2, alpha: 0.92)
    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: 20),
        .foregroundColor: textColor
    ]
    let labelAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 16, weight: .semibold),
        .foregroundColor: textColor
    ]

    // Draw title at top
    (title as NSString).draw(at: NSPoint(x: CGFloat(pad), y: CGFloat(totalH - headerH + 14)), withAttributes: titleAttrs)

    // Subtle cell border + baseline guide
    let borderAlpha: CGFloat = (bgRGB.0 < 0.5) ? 0.12 : 0.10
    let borderColor = CGColor(red: labelRGB.0, green: labelRGB.1, blue: labelRGB.2, alpha: borderAlpha)
    let guideColor = CGColor(red: 0.25, green: 0.65, blue: 1.0, alpha: 0.28)

    for (idx, item) in items.enumerated() {
        let col = idx % cols
        let row = idx / cols
        let x = pad + col * (cellW + pad)
        // CoreGraphics Y=0 is bottom
        let y = totalH - headerH - pad - (row + 1) * cellH - row * pad

        cg.setStrokeColor(borderColor)
        cg.setLineWidth(1.0)
        cg.stroke(CGRect(x: x, y: y, width: cellW, height: cellH))

        // Draw sprite in upper 340x340 square
        let spriteRect = CGRect(x: x + 10, y: y + 48, width: 340, height: 340)
        cg.draw(item.image, in: spriteRect)

        // Draw subtle baseline reference at 5.5% from sprite bottom
        let baseY = spriteRect.minY + spriteRect.height * 0.055
        cg.setStrokeColor(guideColor)
        cg.setLineWidth(1.0)
        cg.move(to: CGPoint(x: spriteRect.minX + 12, y: baseY))
        cg.addLine(to: CGPoint(x: spriteRect.maxX - 12, y: baseY))
        cg.strokePath()

        // Draw state label
        (item.name as NSString).draw(at: NSPoint(x: CGFloat(x + 14), y: CGFloat(y + 14)), withAttributes: labelAttrs)
    }

    NSGraphicsContext.restoreGraphicsState()
    guard let finalCG = rep.cgImage else {
        throw NSError(domain: "chroma_cutout", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to build contact sheet image"])
    }
    try savePNG(finalCG, to: url)
}

// MARK: - Synthetic Self-Test

func runSelfTest(scratchDir: URL) throws {
    try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
    let w = 512, h = 512
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

    // Pure #00FF00 background
    ctx.setFillColor(red: 0.0, green: 1.0, blue: 0.0, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

    // Subtle shaded green floor shadow (should be completely removed!)
    ctx.setFillColor(red: 0.03, green: 0.45, blue: 0.03, alpha: 1.0)
    ctx.fillEllipse(in: CGRect(x: 150, y: 38, width: 212, height: 30))

    // Draw a ring (to test ENCLOSED green hole!), black torso, white shoes, peach face, gold star, cyan sweatdrop
    ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1.0)
    ctx.fill(CGRect(x: 185, y: 110, width: 142, height: 150)) // black shirt
    // Enclosed green hole between arms and body (donut)
    ctx.setStrokeColor(red: 0.25, green: 0.15, blue: 0.10, alpha: 1.0)
    ctx.setLineWidth(24)
    ctx.strokeEllipse(in: CGRect(x: 150, y: 260, width: 212, height: 180)) // brown hair loop with green interior!
    // Peach head + white eyes inside
    ctx.setFillColor(red: 0.96, green: 0.80, blue: 0.70, alpha: 1.0)
    ctx.fillEllipse(in: CGRect(x: 195, y: 280, width: 122, height: 120))
    ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    ctx.fillEllipse(in: CGRect(x: 215, y: 325, width: 28, height: 28))
    ctx.fillEllipse(in: CGRect(x: 269, y: 325, width: 28, height: 28))
    // White shoes at bottom
    ctx.fill(CGRect(x: 195, y: 60, width: 48, height: 42))
    ctx.fill(CGRect(x: 269, y: 60, width: 48, height: 42))
    // Gold star & cyan sweatdrop
    ctx.setFillColor(red: 1.0, green: 0.84, blue: 0.12, alpha: 1.0)
    ctx.fillEllipse(in: CGRect(x: 375, y: 365, width: 40, height: 40))
    ctx.setFillColor(red: 0.35, green: 0.78, blue: 0.99, alpha: 1.0)
    ctx.fillEllipse(in: CGRect(x: 105, y: 365, width: 32, height: 44))

    let rawCG = ctx.makeImage()!
    let rawURL = scratchDir.appendingPathComponent("selftest_raw.png")
    let outURL = scratchDir.appendingPathComponent("selftest_out.png")
    try savePNG(rawCG, to: rawURL)

    guard let outCG = chromaCutout(srcCG: rawCG, opts: CutoutOptions()) else {
        fputs("Self-test FAILED: chromaCutout returned nil\n", stderr)
        exit(1)
    }
    try savePNG(outCG, to: outURL)

    let qa = analyzeSprite(name: "selftest", cg: outCG)
    print(String(format: "SELFTEST %dx%d borderOpaque=%d residualGreen=%d opaque=%.1f%% bboxH=%.1f%% bottomMargin=%.1f%%",
                 qa.width, qa.height, qa.opaqueBorderPixels, qa.residualGreenPixels, qa.opaquePct, qa.bboxHeightPct, qa.bottomMarginPct))

    if qa.opaqueBorderPixels != 0 || qa.residualGreenPixels > 5 {
        fputs("Self-test FAILED QA thresholds!\n", stderr)
        exit(1)
    }
    print("SELFTEST PASS")
}

// MARK: - Pixel-Aligned Natural Blink Generator (from idle.png)

func makeBlinkSprite(idleURL: URL, outURL: URL, customROI: [Int]? = nil) throws {
    guard let srcCG = loadCGImage(at: idleURL) else {
        throw NSError(domain: "chroma_cutout", code: 10, userInfo: [NSLocalizedDescriptionKey: "Cannot load \(idleURL.path)"])
    }
    let w = srcCG.width, h = srcCG.height
    let cs = CGColorSpaceCreateDeviceRGB()
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(
        data: &bytes,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { exit(1) }
    ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: w, height: h))

    // Unpremultiply RGB for clean pixel analysis/editing (top-down row y = 0..h-1)
    func getRGB(_ x: Int, _ y: Int) -> (Float, Float, Float, Float) {
        let off = (y * w + x) * 4
        let a = Float(bytes[off + 3]) / 255.0
        if a < 1e-3 { return (0, 0, 0, 0) }
        return (
            min(1, Float(bytes[off]) / 255.0 / a),
            min(1, Float(bytes[off + 1]) / 255.0 / a),
            min(1, Float(bytes[off + 2]) / 255.0 / a),
            a
        )
    }

    func isSkin(_ r: Float, _ g: Float, _ b: Float, _ a: Float) -> Bool {
        if a < 0.9 { return false }
        // Warm peach 3D vinyl skin: R high, R > G > B, noticeable warmth (R - B > 0.08), not dark brown/black, not pure white sclera
        let sat = max(r, max(g, b)) - min(r, min(g, b))
        return r > 0.62 && g > 0.44 && b > 0.34 && (r - b) > 0.085 && (r - g) > 0.035 && sat > 0.09
    }

    // Detect each eye inside its face search ROI (scaled proportionally to 512x512),
    // staying strictly inside the face skin boundary so hair bangs are never touched.
    let sx = Double(w) / 512.0
    let sy = Double(h) / 512.0
    let rois: [(name: String, x0: Int, x1: Int, y0: Int, y1: Int, wingDir: CGFloat)]
    if let r = customROI, r.count == 8 {
        rois = [
            ("left",  Int(Double(r[0]) * sx), Int(Double(r[1]) * sx), Int(Double(r[2]) * sy), Int(Double(r[3]) * sy), -1.0),
            ("right", Int(Double(r[4]) * sx), Int(Double(r[5]) * sx), Int(Double(r[6]) * sy), Int(Double(r[7]) * sy),  1.0),
        ]
    } else {
        rois = [
            ("left",  Int(196 * sx), Int(246 * sx), Int(148 * sy), Int(188 * sy), -1.0),
            ("right", Int(274 * sx), Int(325 * sx), Int(148 * sy), Int(188 * sy),  1.0),
        ]
    }

    struct EyeBox {
        var cx: CGFloat
        var cy: CGFloat
        var rx: CGFloat
        var ry: CGFloat
        var minX: Int
        var maxX: Int
        var minY: Int
        var maxY: Int
        var wingDir: CGFloat
    }

    var eyeBoxes = [EyeBox]()

    // Work on a float copy of RGB so we can smoothly inpaint both eyes
    var outR = [Float](repeating: 0, count: w * h)
    var outG = [Float](repeating: 0, count: w * h)
    var outB = [Float](repeating: 0, count: w * h)
    var outA = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
        for x in 0..<w {
            let (r, g, b, a) = getRGB(x, y)
            let idx = y * w + x
            outR[idx] = r; outG[idx] = g; outB[idx] = b; outA[idx] = a
        }
    }

    for roi in rois {
        // Find non-skin eye pixels (sclera, dark iris, lash line) inside ROI
        var eyeMask = [Bool](repeating: false, count: w * h)
        var minX = roi.x1, maxX = roi.x0, minY = roi.y1, maxY = roi.y0
        for y in roi.y0...roi.y1 {
            for x in roi.x0...roi.x1 {
                let (r, g, b, a) = getRGB(x, y)
                if a < 0.9 { continue }
                let lum = 0.299 * r + 0.587 * g + 0.114 * b
                let isWhiteSclera = (r > 0.72 && g > 0.70 && b > 0.68 && (r - b) < 0.085)
                let isDarkEye = (lum < 0.52)
                if isWhiteSclera || isDarkEye || !isSkin(r, g, b, a) {
                    eyeMask[y * w + x] = true
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX > minX + 8 && maxY > minY + 6 else { continue }
        print(String(format: "BLINK eye=%@ bbox=(%d..%d, %d..%d)", roi.name, minX, maxX, minY, maxY))

        // Dilate eyeMask slightly (3px) to fully cover soft lash/crease shadow anti-aliasing
        var dilMask = [Bool](repeating: false, count: w * h)
        let pad = 3
        let yStart = max(roi.y0 - 4, minY - pad)
        let yEnd = min(roi.y1 + 4, maxY + pad)
        let xStart = max(roi.x0 - 4, minX - pad)
        let xEnd = min(roi.x1 + 4, maxX + pad)
        for y in yStart...yEnd {
            for x in xStart...xEnd {
                var hit = false
                outer: for dy in -pad...pad {
                    let ny = y + dy
                    if ny < 0 || ny >= h { continue }
                    for dx in -pad...pad {
                        let nx = x + dx
                        if nx < 0 || nx >= w { continue }
                        if dx*dx + dy*dy <= pad*pad && eyeMask[ny * w + nx] {
                            hit = true; break outer
                        }
                    }
                }
                dilMask[y * w + x] = hit
            }
        }

        // Compute smooth feathered weight mask (box-blur of dilMask radius 2)
        var weight = [Float](repeating: 0, count: w * h)
        for y in (yStart - 2)...(yEnd + 2) {
            for x in (xStart - 2)...(xEnd + 2) {
                var sum: Float = 0
                var cnt: Float = 0
                for dy in -2...2 {
                    for dx in -2...2 {
                        let nx = x + dx, ny = y + dy
                        if nx >= 0 && nx < w && ny >= 0 && ny < h {
                            sum += dilMask[ny * w + nx] ? 1.0 : 0.0
                            cnt += 1.0
                        }
                    }
                }
                weight[y * w + x] = sum / max(1, cnt)
            }
        }

        // For each column x, sample clean skin color directly above and directly below the eye mask
        var topCol = [(Float, Float, Float)](repeating: (0.93, 0.77, 0.68), count: w)
        var botCol = [(Float, Float, Float)](repeating: (0.92, 0.74, 0.65), count: w)
        var colTopY = [Int](repeating: yStart, count: w)
        var colBotY = [Int](repeating: yEnd, count: w)

        for x in (xStart - 2)...(xEnd + 2) {
            // Find topmost and bottommost masked pixel in this column
            var ty = yEnd, by = yStart
            for y in yStart...yEnd {
                if dilMask[y * w + x] {
                    if y < ty { ty = y }
                    if y > by { by = y }
                }
            }
            if ty > by { ty = minY; by = maxY }
            colTopY[x] = ty
            colBotY[x] = by

            // Sample average of 3 clean skin pixels above ty (skipping eyebrow if too high)
            var sr: Float = 0, sg: Float = 0, sb: Float = 0, sc: Float = 0
            for k in 1...6 {
                let sy = ty - k
                if sy >= 0 {
                    let (r, g, b, a) = getRGB(x, sy)
                    if isSkin(r, g, b, a) {
                        sr += r; sg += g; sb += b; sc += 1
                        if sc >= 3 { break }
                    }
                }
            }
            if sc > 0 { topCol[x] = (sr / sc, sg / sc, sb / sc) }

            // Sample average of 3 clean skin pixels below by
            sr = 0; sg = 0; sb = 0; sc = 0
            for k in 1...6 {
                let sy = by + k
                if sy < h {
                    let (r, g, b, a) = getRGB(x, sy)
                    if isSkin(r, g, b, a) {
                        sr += r; sg += g; sb += b; sc += 1
                        if sc >= 3 { break }
                    }
                }
            }
            if sc > 0 { botCol[x] = (sr / sc, sg / sc, sb / sc) }
        }

        // Horizontally smooth topCol / botCol (radius 4) for silky 3D skin continuity
        let rawTop = topCol, rawBot = botCol
        for x in (xStart - 2)...(xEnd + 2) {
            var tr: Float = 0, tg: Float = 0, tb: Float = 0
            var br: Float = 0, bg: Float = 0, bb: Float = 0
            var cnt: Float = 0
            for dx in -4...4 {
                let nx = max(xStart - 2, min(xEnd + 2, x + dx))
                tr += rawTop[nx].0; tg += rawTop[nx].1; tb += rawTop[nx].2
                br += rawBot[nx].0; bg += rawBot[nx].1; bb += rawBot[nx].2
                cnt += 1
            }
            topCol[x] = (tr / cnt, tg / cnt, tb / cnt)
            botCol[x] = (br / cnt, bg / cnt, bb / cnt)
        }

        // Blend vertically interpolated 3D skin across the eye region
        for y in (yStart - 2)...(yEnd + 2) {
            for x in (xStart - 2)...(xEnd + 2) {
                let idx = y * w + x
                let wgt = weight[idx]
                if wgt <= 0.001 { continue }
                let span = max(1, colBotY[x] - colTopY[x])
                let t = clamp01(Float(y - colTopY[x]) / Float(span))
                // Gentle spherical eyelid highlight in middle
                let eyelidBump: Float = sin(t * Float.pi) * 0.018
                let fillR = clamp01(topCol[x].0 * (1 - t) + botCol[x].0 * t + eyelidBump)
                let fillG = clamp01(topCol[x].1 * (1 - t) + botCol[x].1 * t + eyelidBump * 0.85)
                let fillB = clamp01(topCol[x].2 * (1 - t) + botCol[x].2 * t + eyelidBump * 0.72)

                outR[idx] = outR[idx] * (1 - wgt) + fillR * wgt
                outG[idx] = outG[idx] * (1 - wgt) + fillG * wgt
                outB[idx] = outB[idx] * (1 - wgt) + fillB * wgt
            }
        }

        eyeBoxes.append(EyeBox(
            cx: CGFloat(minX + maxX) * 0.5,
            cy: CGFloat(minY + maxY) * 0.5,
            rx: CGFloat(maxX - minX) * 0.5,
            ry: CGFloat(maxY - minY) * 0.5,
            minX: minX, maxX: maxX, minY: minY, maxY: maxY,
            wingDir: roi.wingDir
        ))
    }

    // Write skin-filled pixels back to CGContext
    for i in 0..<(w * h) {
        let a = outA[i]
        let off = i * 4
        bytes[off]     = UInt8(clamp01(outR[i] * a) * 255.0 + 0.5)
        bytes[off + 1] = UInt8(clamp01(outG[i] * a) * 255.0 + 0.5)
        bytes[off + 2] = UInt8(clamp01(outB[i] * a) * 255.0 + 0.5)
        bytes[off + 3] = UInt8(clamp01(a) * 255.0 + 0.5)
    }

    guard let baseCG = ctx.makeImage() else { exit(1) }

    // Draw smooth, 3D-shaded closed-eyelid lash curves on top using CoreGraphics (Y-flipped to top-down!)
    guard let drawCtx = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { exit(1) }

    drawCtx.draw(baseCG, in: CGRect(x: 0, y: 0, width: w, height: h))
    drawCtx.setAllowsAntialiasing(true)
    drawCtx.setShouldAntialias(true)

    // Convert top-down Y to CoreGraphics bottom-up Y
    func cgPt(_ x: CGFloat, _ yTop: CGFloat) -> CGPoint {
        return CGPoint(x: x, y: CGFloat(h) - yTop)
    }

    // Synchronize eye curve proportions so both closed eyelids feel balanced & native
    if eyeBoxes.count == 2 {
        let avgCy = (eyeBoxes[0].cy + eyeBoxes[1].cy) * 0.5
        let avgRx = min(eyeBoxes[0].rx, eyeBoxes[1].rx) * 0.96
        let avgRy = (eyeBoxes[0].ry + eyeBoxes[1].ry) * 0.5
        eyeBoxes[0].cy = avgCy
        eyeBoxes[1].cy = avgCy
        eyeBoxes[0].rx = avgRx
        eyeBoxes[1].rx = avgRx
        eyeBoxes[0].ry = avgRy
        eyeBoxes[1].ry = avgRy
    }

    for box in eyeBoxes {
        // Relaxed natural closed-eyelid curve matching sleeping.png's cute 3D clay lash arc
        let innerX = box.cx - box.wingDir * box.rx * 0.72
        let outerX = box.cx + box.wingDir * box.rx * 0.80
        let midY = box.cy + box.ry * 0.14
        let dipY = box.cy + box.ry * 0.42
        let outerLiftY = box.cy - box.ry * 0.04

        // 1) Whisper-soft warm eyelid crease shadow right below the closed lashes
        drawCtx.saveGState()
        drawCtx.setStrokeColor(red: 0.62, green: 0.40, blue: 0.34, alpha: 0.24)
        drawCtx.setLineWidth(max(2.0, box.rx * 0.24))
        drawCtx.setLineCap(.round)
        let shadowPath = CGMutablePath()
        shadowPath.move(to: cgPt(innerX, midY + 2.0))
        shadowPath.addQuadCurve(to: cgPt(outerX, outerLiftY + 2.5), control: cgPt(box.cx, dipY + 3.0))
        drawCtx.addPath(shadowPath)
        drawCtx.strokePath()
        drawCtx.restoreGState()

        // 2) Crisp dark-chocolate closed lash line matching Doubao's 3D upper eyelash color (#21140E)
        drawCtx.saveGState()
        drawCtx.setStrokeColor(red: 0.13, green: 0.08, blue: 0.055, alpha: 0.96)
        drawCtx.setLineWidth(max(3.6, box.rx * 0.22))
        drawCtx.setLineCap(.round)
        drawCtx.setLineJoin(.round)
        let lashPath = CGMutablePath()
        lashPath.move(to: cgPt(innerX, midY))
        lashPath.addQuadCurve(to: cgPt(outerX, outerLiftY), control: cgPt(box.cx, dipY))
        drawCtx.addPath(lashPath)
        drawCtx.strokePath()

        // 3) Subtle tiny outer lash flick matching idle.png
        drawCtx.setLineWidth(max(2.4, box.rx * 0.14))
        let wingPath = CGMutablePath()
        wingPath.move(to: cgPt(outerX - box.wingDir * 2.0, outerLiftY + 0.5))
        wingPath.addLine(to: cgPt(outerX + box.wingDir * box.rx * 0.18, outerLiftY - box.ry * 0.12))
        drawCtx.addPath(wingPath)
        drawCtx.strokePath()
        drawCtx.restoreGState()
    }

    guard let finalCG = drawCtx.makeImage() else { exit(1) }
    try savePNG(finalCG, to: outURL)
    print("Wrote pixel-aligned blink sprite: \(outURL.path)")
}

// MARK: - Elliptical Feathered Blink Generator (works for anime AND photorealistic faces!)

func makeEllipticalBlink(
    idleURL: URL, outURL: URL,
    lcx: Double, lcy: Double, rcx: Double, rcy: Double,
    rx: Double, ry: Double, lashWidth: Double, curveUp: Bool
) throws {
    guard let srcCG = loadCGImage(at: idleURL) else {
        throw NSError(domain: "chroma_cutout", code: 11, userInfo: [NSLocalizedDescriptionKey: "Cannot load \(idleURL.path)"])
    }
    let w = srcCG.width, h = srcCG.height
    let cs = CGColorSpaceCreateDeviceRGB()
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(
        data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { exit(1) }
    ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: w, height: h))

    var outR = [Float](repeating: 0, count: w * h)
    var outG = [Float](repeating: 0, count: w * h)
    var outB = [Float](repeating: 0, count: w * h)
    var outA = [Float](repeating: 0, count: w * h)
    for i in 0..<(w * h) {
        let off = i * 4
        let a = Float(bytes[off + 3]) / 255.0
        outA[i] = a
        if a > 1e-3 {
            outR[i] = min(1, Float(bytes[off]) / 255.0 / a)
            outG[i] = min(1, Float(bytes[off + 1]) / 255.0 / a)
            outB[i] = min(1, Float(bytes[off + 2]) / 255.0 / a)
        }
    }

    let eyes: [(cx: Double, cy: Double, wingDir: Double)] = [
        (lcx, lcy, -1.0),
        (rcx, rcy,  1.0),
    ]

    for eye in eyes {
        // Sample clean cheek/forehead skin color right below (cy + ry*1.15 .. cy + ry*1.55)
        // and right above (cy - ry*1.45 .. cy - ry*1.05) the eye ellipse
        var topR: Float = 0, topG: Float = 0, topB: Float = 0, topN: Float = 0
        var botR: Float = 0, botG: Float = 0, botB: Float = 0, botN: Float = 0

        let x0 = max(0, Int(floor(eye.cx - rx * 0.75)))
        let x1 = min(w - 1, Int(ceil(eye.cx + rx * 0.75)))
        let ty0 = max(0, Int(floor(eye.cy - ry * 1.45)))
        let ty1 = max(0, Int(ceil(eye.cy - ry * 1.05)))
        let by0 = min(h - 1, Int(floor(eye.cy + ry * 1.05)))
        let by1 = min(h - 1, Int(ceil(eye.cy + ry * 1.45)))

        func isFairOrWarmSkin(_ r: Float, _ g: Float, _ b: Float) -> Bool {
            // Excludes dark hair/eyebrows/purple bangs (where b > r or lum < 0.55)
            let lum = 0.299 * r + 0.587 * g + 0.114 * b
            return lum > 0.58 && r >= g - 0.01 && r >= b + 0.02 && g >= b - 0.02
        }

        for y in ty0...ty1 {
            for x in x0...x1 {
                let idx = y * w + x
                if outA[idx] > 0.9 && isFairOrWarmSkin(outR[idx], outG[idx], outB[idx]) {
                    topR += outR[idx]; topG += outG[idx]; topB += outB[idx]; topN += 1
                }
            }
        }
        for y in by0...by1 {
            for x in x0...x1 {
                let idx = y * w + x
                if outA[idx] > 0.9 && isFairOrWarmSkin(outR[idx], outG[idx], outB[idx]) {
                    botR += outR[idx]; botG += outG[idx]; botB += outB[idx]; botN += 1
                }
            }
        }

        // Fall back to bottom cheek skin if hair bangs cover the upper sample band
        let botAvg: (Float, Float, Float) = botN > 0 ? (botR / botN, botG / botN, botB / botN) : (0.94, 0.80, 0.73)
        let topAvg: (Float, Float, Float) = topN > 2 ? (topR / topN, topG / topN, topB / topN) : (
            min(1, botAvg.0 * 1.02), min(1, botAvg.1 * 1.01), min(1, botAvg.2 * 1.01)
        )

        // Smooth elliptical feather strictly inside (rx, ry) — never paints a box or touches bangs!
        let px0 = max(0, Int(floor(eye.cx - rx - 3)))
        let px1 = min(w - 1, Int(ceil(eye.cx + rx + 3)))
        let py0 = max(0, Int(floor(eye.cy - ry - 3)))
        let py1 = min(h - 1, Int(ceil(eye.cy + ry + 3)))

        for y in py0...py1 {
            for x in px0...px1 {
                let idx = y * w + x
                if outA[idx] < 0.8 { continue }
                let dx = (Double(x) - eye.cx) / rx
                let dy = (Double(y) - eye.cy) / ry
                let dist = sqrt(dx * dx + dy * dy)
                if dist >= 1.15 { continue }

                // Protect purple hair strands overlapping top of anime eye (purple has B > R > G; blue irises have B > G > R!)
                let isPurpleHair = (outB[idx] > outR[idx] + 0.05 && outR[idx] > outG[idx] + 0.02)
                if isPurpleHair && dy < -0.15 { continue }

                // Smooth feather: 1.0 inside dist <= 0.78, fading smoothly to 0.0 at dist == 1.15
                let wgt = 1.0 - smoothstep(0.78, 1.15, Float(dist))
                let t = clamp01(Float((dy + 1.0) * 0.5))
                let fillR = topAvg.0 * (1 - t) + botAvg.0 * t
                let fillG = topAvg.1 * (1 - t) + botAvg.1 * t
                let fillB = topAvg.2 * (1 - t) + botAvg.2 * t

                outR[idx] = outR[idx] * (1 - wgt) + fillR * wgt
                outG[idx] = outG[idx] * (1 - wgt) + fillG * wgt
                outB[idx] = outB[idx] * (1 - wgt) + fillB * wgt
            }
        }
    }

    for i in 0..<(w * h) {
        let a = outA[i]
        let off = i * 4
        bytes[off]     = UInt8(clamp01(outR[i] * a) * 255.0 + 0.5)
        bytes[off + 1] = UInt8(clamp01(outG[i] * a) * 255.0 + 0.5)
        bytes[off + 2] = UInt8(clamp01(outB[i] * a) * 255.0 + 0.5)
        bytes[off + 3] = UInt8(clamp01(a) * 255.0 + 0.5)
    }

    guard let baseCG = ctx.makeImage(),
          let drawCtx = CGContext(
              data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
              space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { exit(1) }

    drawCtx.draw(baseCG, in: CGRect(x: 0, y: 0, width: w, height: h))
    drawCtx.setAllowsAntialiasing(true)
    drawCtx.setShouldAntialias(true)

    func cgPt(_ x: Double, _ yTop: Double) -> CGPoint {
        return CGPoint(x: CGFloat(x), y: CGFloat(Double(h) - yTop))
    }

    for eye in eyes {
        let innerX = eye.cx - eye.wingDir * rx * 0.72
        let outerX = eye.cx + eye.wingDir * rx * 0.80
        let baseY = eye.cy + ry * 0.10
        let ctrlY = curveUp ? (eye.cy - ry * 0.42) : (eye.cy + ry * 0.42)
        let outerY = curveUp ? (eye.cy + ry * 0.14) : (eye.cy - ry * 0.04)

        // Subtle warm crease shadow
        drawCtx.saveGState()
        drawCtx.setStrokeColor(red: 0.48, green: 0.30, blue: 0.28, alpha: 0.22)
        drawCtx.setLineWidth(CGFloat(lashWidth * 1.45))
        drawCtx.setLineCap(.round)
        let sh = CGMutablePath()
        sh.move(to: cgPt(innerX, baseY + 1.0))
        sh.addQuadCurve(to: cgPt(outerX, outerY + 1.0), control: cgPt(eye.cx, ctrlY + 1.2))
        drawCtx.addPath(sh)
        drawCtx.strokePath()
        drawCtx.restoreGState()

        // Delicate natural closed lash curve
        drawCtx.saveGState()
        drawCtx.setStrokeColor(red: 0.18, green: 0.11, blue: 0.10, alpha: 0.92)
        drawCtx.setLineWidth(CGFloat(lashWidth))
        drawCtx.setLineCap(.round)
        let lp = CGMutablePath()
        lp.move(to: cgPt(innerX, baseY))
        lp.addQuadCurve(to: cgPt(outerX, outerY), control: cgPt(eye.cx, ctrlY))
        drawCtx.addPath(lp)
        drawCtx.strokePath()
        drawCtx.restoreGState()
    }

    guard let finalCG = drawCtx.makeImage() else { exit(1) }
    try savePNG(finalCG, to: outURL)
    print("Wrote elliptical blink sprite: \(outURL.path)")
}

// MARK: - CLI Entrypoint

var args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty {
    fputs("Usage:\n  chroma_cutout <in.png> <out.png> [--size 512] [--max-height 0.88] [--pad-bottom 0.055] [--pad-side 0.075] [--align bottom|top|center|left|right]\n  chroma_cutout --slice-2x2 <in.jpg> <tl.png> <tr.png> <bl.png> <br.png> [--size 512] [--max-height 0.88] [--same-scale] [--align bottom|top|center|left|right] [--gutter 0.018]\n  chroma_cutout --qa <sprites_dir> <out_dark.png> <out_light.png> [--title \"Label\"]\n  chroma_cutout --make-blink <idle.png> <idle_blink.png> [--eye-roi lx0,lx1,ly0,ly1,rx0,rx1,ry0,ry1]\n  chroma_cutout --selftest <scratch_dir>\n", stderr)
    exit(2)
}

if args[0] == "--slice-2x2" {
    guard args.count >= 6 else { exit(2) }
    let inURL = URL(fileURLWithPath: args[1])
    let outs = args[2...5].map { URL(fileURLWithPath: $0) }
    var opts = CutoutOptions()
    var sameScale = false
    var gutterFrac = 0.006
    var j = 6
    while j < args.count {
        let flag = args[j]
        if flag == "--size", j + 1 < args.count, let v = Int(args[j + 1]) { opts.targetSize = v; j += 2 }
        else if flag == "--max-height", j + 1 < args.count, let v = Double(args[j + 1]) { opts.maxHeightFrac = v; j += 2 }
        else if flag == "--pad-bottom", j + 1 < args.count, let v = Double(args[j + 1]) { opts.padBottomFrac = v; j += 2 }
        else if flag == "--pad-side", j + 1 < args.count, let v = Double(args[j + 1]) { opts.padSideFrac = v; j += 2 }
        else if flag == "--align", j + 1 < args.count { opts.align = args[j + 1]; j += 2 }
        else if flag == "--gutter", j + 1 < args.count, let v = Double(args[j + 1]) { gutterFrac = v; j += 2 }
        else if flag == "--same-scale" { sameScale = true; j += 1 }
        else if flag == "--global-despill" { opts.globalDespill = true; j += 1 }
        else { j += 1 }
    }
    try slice2x2Sheet(inputURL: inURL, outURLs: outs, opts: opts, sameScale: sameScale, gutterFrac: gutterFrac)
    exit(0)
}

if args[0] == "--make-blink-elliptical" {
    // --make-blink-elliptical <idle.png> <out.png> <lcx,lcy,rcx,rcy,rx,ry,lashWidth[,up|down]>
    guard args.count >= 4 else { exit(2) }
    let parts = args[3].split(separator: ",")
    guard parts.count >= 7,
          let lcx = Double(parts[0]), let lcy = Double(parts[1]),
          let rcx = Double(parts[2]), let rcy = Double(parts[3]),
          let rx = Double(parts[4]), let ry = Double(parts[5]),
          let lw = Double(parts[6]) else { exit(2) }
    let curveUp = (parts.count >= 8 && parts[7] == "up")
    try makeEllipticalBlink(
        idleURL: URL(fileURLWithPath: args[1]),
        outURL: URL(fileURLWithPath: args[2]),
        lcx: lcx, lcy: lcy, rcx: rcx, rcy: rcy,
        rx: rx, ry: ry, lashWidth: lw, curveUp: curveUp
    )
    exit(0)
}

if args[0] == "--make-blink" {
    guard args.count >= 3 else { exit(2) }
    var customROI: [Int]? = nil
    if args.count >= 5 && args[3] == "--eye-roi" {
        let nums = args[4].split(separator: ",").compactMap { Int($0) }
        if nums.count == 8 { customROI = nums }
    }
    try makeBlinkSprite(idleURL: URL(fileURLWithPath: args[1]), outURL: URL(fileURLWithPath: args[2]), customROI: customROI)
    exit(0)
}

if args[0] == "--selftest" {
    guard args.count >= 2 else { exit(2) }
    try runSelfTest(scratchDir: URL(fileURLWithPath: args[1]))
    exit(0)
}

if args[0] == "--qa" {
    guard args.count >= 4 else { exit(2) }
    let dirURL = URL(fileURLWithPath: args[1])
    let darkURL = URL(fileURLWithPath: args[2])
    let lightURL = URL(fileURLWithPath: args[3])

    let files = try FileManager.default.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension.lowercased() == "png" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }

    var items = [(String, CGImage)]()
    var anyFail = false
    for f in files {
        guard let cg = loadCGImage(at: f) else { continue }
        let name = f.deletingPathExtension().lastPathComponent
        items.append((name, cg))
        let qa = analyzeSprite(name: name, cg: cg)
        let status = (qa.opaqueBorderPixels == 0 && qa.residualGreenPixels <= 15) ? "OK" : "WARN"
        if qa.opaqueBorderPixels > 0 { anyFail = true }
        print(String(format: "[%@] %-10s %dx%d | borderOpaque=%d | residualGreen=%d | solid=%.1f%% | bboxH=%.1f%% | bottom=%.1f%%",
                     status, (name as NSString).utf8String!, qa.width, qa.height, qa.opaqueBorderPixels, qa.residualGreenPixels, qa.opaquePct, qa.bboxHeightPct, qa.bottomMarginPct))
    }

    let titlePrefix = (args.count >= 6 && args[4] == "--title") ? args[5] : dirURL.deletingLastPathComponent().lastPathComponent
    try renderContactSheet(items: items, bgRGB: (0.118, 0.118, 0.118), labelRGB: (0.94, 0.94, 0.96), title: "\(titlePrefix) Dual QA — Dark Desktop (#1E1E1E)", to: darkURL)
    try renderContactSheet(items: items, bgRGB: (0.961, 0.961, 0.969), labelRGB: (0.12, 0.12, 0.14), title: "\(titlePrefix) Dual QA — Light Desktop (#F5F5F7)", to: lightURL)
    print("Wrote dark QA sheet:  \(darkURL.path)")
    print("Wrote light QA sheet: \(lightURL.path)")
    exit(anyFail ? 1 : 0)
}

guard args.count >= 2 else { exit(2) }
let inputURL = URL(fileURLWithPath: args[0])
let outputURL = URL(fileURLWithPath: args[1])

var opts = CutoutOptions()
var i = 2
while i < args.count {
    let flag = args[i]
    if flag == "--size", i + 1 < args.count, let v = Int(args[i + 1]) {
        opts.targetSize = v; i += 2
    } else if flag == "--max-height", i + 1 < args.count, let v = Double(args[i + 1]) {
        opts.maxHeightFrac = v; i += 2
    } else if flag == "--pad-bottom", i + 1 < args.count, let v = Double(args[i + 1]) {
        opts.padBottomFrac = v; i += 2
    } else if flag == "--pad-side", i + 1 < args.count, let v = Double(args[i + 1]) {
        opts.padSideFrac = v; i += 2
    } else if flag == "--low-thresh", i + 1 < args.count, let v = Float(args[i + 1]) {
        opts.lowThresh = v; i += 2
    } else if flag == "--high-factor", i + 1 < args.count, let v = Float(args[i + 1]) {
        opts.highFactor = v; i += 2
    } else if flag == "--align", i + 1 < args.count {
        opts.align = args[i + 1]; i += 2
    } else if flag == "--global-despill" {
        opts.globalDespill = true; i += 1
    } else {
        i += 1
    }
}

guard let srcCG = loadCGImage(at: inputURL) else {
    fputs("Error: could not read image \(inputURL.path)\n", stderr)
    exit(1)
}
guard let outCG = chromaCutout(srcCG: srcCG, opts: opts) else {
    fputs("Error: chromaCutout failed for \(inputURL.path)\n", stderr)
    exit(1)
}
try savePNG(outCG, to: outputURL)
let qa = analyzeSprite(name: outputURL.deletingPathExtension().lastPathComponent, cg: outCG)
print(String(format: "CUTOUT %-10s %dx%d | borderOpaque=%d | residualGreen=%d | solid=%.1f%% | bboxH=%.1f%% | bottom=%.1f%%",
             (qa.name as NSString).utf8String!, qa.width, qa.height, qa.opaqueBorderPixels, qa.residualGreenPixels, qa.opaquePct, qa.bboxHeightPct, qa.bottomMarginPct))
