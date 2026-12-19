#!/usr/bin/env swift
// Studio-grade Vision + Enclosed-Hole + Floor-Shadow + White-Unmix cutout tool
// for high-res white-background AI 大小姐 anime illustrations.
//
// Usage:
//   ai_lady_cutout <in.jpg> <out.png> [--size 768] [--preview <preview.png>] [--hole-mode strict|conservative] [--shadow-trim 0.05]
//   ai_lady_cutout --qa <pack_list_or_dir> <out_dark.png> <out_light.png>

import Foundation
import AppKit
import CoreImage
import CoreGraphics
import Vision
import ImageIO
import UniformTypeIdentifiers

// MARK: - Helpers

func savePNG(_ cgImage: CGImage, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "ai_lady_cutout", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "ai_lady_cutout", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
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

func downscaleIfNeeded(_ src: CGImage, maxDim: Int) -> CGImage {
    let w = src.width, h = src.height
    let longest = max(w, h)
    if longest <= maxDim { return src }
    let scale = Double(maxDim) / Double(longest)
    let nw = max(1, Int(round(Double(w) * scale)))
    let nh = max(1, Int(round(Double(h) * scale)))
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: nw * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return src }
    ctx.interpolationQuality = .high
    ctx.draw(src, in: CGRect(x: 0, y: 0, width: nw, height: nh))
    return ctx.makeImage() ?? src
}

// MARK: - Core Cutout Pipeline

struct LadyOptions {
    var targetSize: Int = 768
    var previewSize: Int = 512
    var holeMode: String = "strict" // "strict" or "conservative"
    var shadowTrimFrac: Double = 0.055
    var padBottomFrac: Double = 0.055
    var maxHeightFrac: Double = 0.88
    var padSideFrac: Double = 0.065
    var workMaxDim: Int = 1600
}

func runVisionMask(cgImage: CGImage, width: Int, height: Int) -> [Float]? {
    guard #available(macOS 14.0, *) else { return nil }
    let request = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
    do {
        try handler.perform([request])
        guard let result = request.results?.first else { return nil }
        let maskBuf = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
        let maskCI = CIImage(cvPixelBuffer: maskBuf)
        let ciCtx = CIContext(options: [.useSoftwareRenderer: false])
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let scaledCI = maskCI.transformed(by: CGAffineTransform(
            scaleX: CGFloat(width) / max(1, maskCI.extent.width),
            y: CGFloat(height) / max(1, maskCI.extent.height)
        ))
        guard let maskCG = ciCtx.createCGImage(scaledCI, from: extent) else { return nil }

        var gray = [UInt8](repeating: 0, count: width * height)
        let grayCS = CGColorSpaceCreateDeviceGray()
        guard let gCtx = CGContext(
            data: &gray, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: grayCS, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        gCtx.draw(maskCG, in: extent)
        return gray.map { Float($0) / 255.0 }
    } catch {
        fputs("Vision mask warning: \(error)\n", stderr)
        return nil
    }
}

func cutoutAILady(srcCG rawSrc: CGImage, opts: LadyOptions) -> (sprite: CGImage, preview: CGImage)? {
    // Work at up to 1600px longest side for crisp Vision segmentation + fast pixel ops
    let workCG = downscaleIfNeeded(rawSrc, maxDim: opts.workMaxDim)
    let w = workCG.width
    let h = workCG.height
    let count = w * h
    let cs = CGColorSpaceCreateDeviceRGB()

    var rawBytes = [UInt8](repeating: 0, count: count * 4)
    guard let readCtx = CGContext(
        data: &rawBytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    readCtx.draw(workCG, in: CGRect(x: 0, y: 0, width: w, height: h))

    var inR = [Float](repeating: 0, count: count)
    var inG = [Float](repeating: 0, count: count)
    var inB = [Float](repeating: 0, count: count)
    var inLum = [Float](repeating: 0, count: count)
    var inMinC = [Float](repeating: 0, count: count)
    var inSat = [Float](repeating: 0, count: count)

    for i in 0..<count {
        let off = i * 4
        let r = Float(rawBytes[off]) / 255.0
        let g = Float(rawBytes[off + 1]) / 255.0
        let b = Float(rawBytes[off + 2]) / 255.0
        inR[i] = r; inG[i] = g; inB[i] = b
        inLum[i] = 0.299 * r + 0.587 * g + 0.114 * b
        let minC = min(r, min(g, b))
        let maxC = max(r, max(g, b))
        inMinC[i] = minC
        inSat[i] = maxC - minC
    }

    // Step 1: Neural Vision foreground mask
    let visionAlpha = runVisionMask(cgImage: workCG, width: w, height: h) ?? [Float](repeating: 1.0, count: count)
    var alpha = visionAlpha

    // Step 2: Exterior border-seeded flood-fill of pure/near-white background & faint floor shadows
    // Cleans any exterior white pockets or soft gray shadows Vision kept around hair/shoes
    var visited = [Bool](repeating: false, count: count)
    var queue = [Int]()
    queue.reserveCapacity(count / 3)

    @inline(__always)
    func isExteriorWhiteOrClear(_ idx: Int) -> Bool {
        if alpha[idx] < 0.08 { return true }
        // Near-white low-saturation background pixel
        if inMinC[idx] >= 0.945 && inSat[idx] <= 0.055 { return true }
        // Slightly dimmer neutral white-grey only when Vision itself is already uncertain
        if alpha[idx] < 0.75 && inMinC[idx] >= 0.88 && inSat[idx] <= 0.07 { return true }
        return false
    }

    for x in 0..<w {
        for y in [0, h - 1] {
            let idx = y * w + x
            if !visited[idx] && isExteriorWhiteOrClear(idx) {
                visited[idx] = true; queue.append(idx)
            }
        }
    }
    for y in 0..<h {
        for x in [0, w - 1] {
            let idx = y * w + x
            if !visited[idx] && isExteriorWhiteOrClear(idx) {
                visited[idx] = true; queue.append(idx)
            }
        }
    }

    var head = 0
    while head < queue.count {
        let idx = queue[head]; head += 1
        alpha[idx] = 0.0
        let cx = idx % w, cy = idx / w
        if cx > 0 {
            let n = idx - 1
            if !visited[n] && isExteriorWhiteOrClear(n) { visited[n] = true; queue.append(n) }
        }
        if cx + 1 < w {
            let n = idx + 1
            if !visited[n] && isExteriorWhiteOrClear(n) { visited[n] = true; queue.append(n) }
        }
        if cy > 0 {
            let n = idx - w
            if !visited[n] && isExteriorWhiteOrClear(n) { visited[n] = true; queue.append(n) }
        }
        if cy + 1 < h {
            let n = idx + w
            if !visited[n] && isExteriorWhiteOrClear(n) { visited[n] = true; queue.append(n) }
        }
    }

    // Step 3: Enclosed interior white-background hole removal!
    // Finds enclosed flat pure-white canvas pockets (e.g. inside Grok's X-axe, between hair/arms/legs/ribbons)
    // WITHOUT punching holes in shaded white clothes/hair of GPT, Meta, Kimi, GLM, DeepSeek!
    let isConservative = (opts.holeMode == "conservative")
    let isMedium = (opts.holeMode == "medium")
    let holeMinC: Float = isConservative ? 0.984 : (isMedium ? 0.974 : 0.965)
    let holeMaxSat: Float = isConservative ? 0.018 : (isMedium ? 0.024 : 0.032)
    let minHoleArea = isConservative ? 28 : (isMedium ? 20 : 16)
    let darkBorderThreshold: Float = isConservative ? 0.58 : (isMedium ? 0.46 : 0.35)

    var holeVisited = [Bool](repeating: false, count: count)
    var comp = [Int]()
    comp.reserveCapacity(2048)
    var holesRemoved = 0

    for i in 0..<count {
        if holeVisited[i] || alpha[i] < 0.08 { continue }
        if inMinC[i] < holeMinC || inSat[i] > holeMaxSat { continue }

        comp.removeAll(keepingCapacity: true)
        holeVisited[i] = true
        comp.append(i)
        var cHead = 0
        var borderCount = 0
        var darkBorderCount = 0
        var visionLowCount = 0

        while cHead < comp.count {
            let cur = comp[cHead]; cHead += 1
            if visionAlpha[cur] < 0.78 { visionLowCount += 1 }
            let cx = cur % w, cy = cur / w
            let neighbors = [
                cx > 0 ? cur - 1 : -1,
                cx + 1 < w ? cur + 1 : -1,
                cy > 0 ? cur - w : -1,
                cy + 1 < h ? cur + w : -1
            ]
            for n in neighbors {
                if n < 0 { continue }
                if alpha[n] < 0.08 { continue }
                if inMinC[n] >= holeMinC && inSat[n] <= holeMaxSat {
                    if !holeVisited[n] {
                        holeVisited[n] = true
                        comp.append(n)
                    }
                } else {
                    // Immediate boundary pixel surrounding this pure-white pocket
                    borderCount += 1
                    // Check 2px deeper outward too to see if bounded by anime lineart/colored garment
                    if inLum[n] < 0.86 || inSat[n] > 0.06 {
                        darkBorderCount += 1
                    }
                }
            }
        }

        if comp.count < minHoleArea { continue }

        let darkRatio = borderCount > 0 ? Float(darkBorderCount) / Float(borderCount) : 0.0
        let visionLowRatio = Float(visionLowCount) / Float(comp.count)

        // Decision rule:
        // - If Vision itself already marks >25% of the pocket as low-confidence background, always remove.
        // - In strict mode: remove any enclosed pure-white pocket bounded by real lineart/color (darkRatio >= 0.35).
        // - In conservative mode: require stronger lineart perimeter (darkRatio >= 0.58) OR Vision low-confidence,
        //   protecting soft-shaded white dresses/hoodies/aprons!
        let shouldRemove: Bool
        if visionLowRatio > 0.25 {
            shouldRemove = true
        } else {
            shouldRemove = (darkRatio >= darkBorderThreshold)
        }

        if shouldRemove {
            holesRemoved += 1
            for idx in comp {
                alpha[idx] = 0.0
            }
            // Also soften the 1px near-white anti-alias rim directly touching the removed hole
            for idx in comp {
                let cx = idx % w, cy = idx / w
                let ns = [
                    cx > 0 ? idx - 1 : -1,
                    cx + 1 < w ? idx + 1 : -1,
                    cy > 0 ? idx - w : -1,
                    cy + 1 < h ? idx + w : -1
                ]
                for n in ns where n >= 0 {
                    if alpha[n] > 0.05 && inMinC[n] > 0.88 && inSat[n] < 0.06 {
                        let t = clamp01((0.975 - inMinC[n]) / 0.12)
                        alpha[n] = min(alpha[n], t)
                    }
                }
            }
        }
    }

    // Step 4: Bottom floor-shadow cleanup (removes soft pale-grey/blue-grey drop shadows under shoes!)
    var minYVis = h, maxYVis = -1
    for y in 0..<h {
        let rowOff = y * w
        for x in 0..<w {
            if alpha[rowOff + x] >= 0.5 {
                if y < minYVis { minYVis = y }
                if y > maxYVis { maxYVis = y }
            }
        }
    }
    if maxYVis > minYVis {
        let charH = maxYVis - minYVis + 1
        let shadowStartY = max(minYVis, maxYVis - Int(Double(charH) * opts.shadowTrimFrac))
        // Flood from transparent pixels in the bottom band into pale low-sat grey/blue-grey shadows
        var shVisited = [Bool](repeating: false, count: count)
        var shQ = [Int]()
        for y in shadowStartY...min(h - 1, maxYVis + 2) {
            for x in 0..<w {
                let idx = y * w + x
                if alpha[idx] < 0.08 {
                    shVisited[idx] = true
                    shQ.append(idx)
                }
            }
        }
        var shHead = 0
        while shHead < shQ.count {
            let cur = shQ[shHead]; shHead += 1
            let cx = cur % w, cy = cur / w
            let ns = [
                cx > 0 ? cur - 1 : -1,
                cx + 1 < w ? cur + 1 : -1,
                cy > shadowStartY ? cur - w : -1,
                cy + 1 <= min(h - 1, maxYVis + 2) ? cur + w : -1
            ]
            for n in ns where n >= 0 {
                if shVisited[n] { continue }
                // Soft floor shadow on white canvas: bright neutral/cool grey (lum > 0.74, low saturation <= 0.10)
                // Does NOT eat dark shoes/boots (lum < 0.50) or warm skin/pink shoes!
                let isCastShadow = (inLum[n] > 0.74 && inSat[n] <= 0.11 && (inB[n] >= inR[n] - 0.04))
                let isFaintEdge = (alpha[n] < 0.72 && inLum[n] > 0.65 && inSat[n] <= 0.12)
                if isCastShadow || isFaintEdge {
                    shVisited[n] = true
                    alpha[n] = 0.0
                    shQ.append(n)
                }
            }
        }
    }

    // Step 5: Remove tiny isolated noise specks (< 28 px)
    var spVisited = [Bool](repeating: false, count: count)
    var spQ = [Int]()
    for i in 0..<count {
        if spVisited[i] || alpha[i] <= 0.06 { continue }
        spQ.removeAll(keepingCapacity: true)
        spVisited[i] = true; spQ.append(i)
        var sHead = 0
        while sHead < spQ.count {
            let cur = spQ[sHead]; sHead += 1
            let cx = cur % w, cy = cur / w
            if cx > 0 { let n = cur - 1; if !spVisited[n] && alpha[n] > 0.06 { spVisited[n] = true; spQ.append(n) } }
            if cx + 1 < w { let n = cur + 1; if !spVisited[n] && alpha[n] > 0.06 { spVisited[n] = true; spQ.append(n) } }
            if cy > 0 { let n = cur - w; if !spVisited[n] && alpha[n] > 0.06 { spVisited[n] = true; spQ.append(n) } }
            if cy + 1 < h { let n = cur + w; if !spVisited[n] && alpha[n] > 0.06 { spVisited[n] = true; spQ.append(n) } }
        }
        if spQ.count < 28 {
            for idx in spQ { alpha[idx] = 0.0 }
        }
    }

    // Step 6: Optical White-Background Color Decontamination (eliminates white halo on dark #1E1E1E desktop!)
    // Compute distance from transparent space (1..3px)
    var distBG = [Int](repeating: 99, count: count)
    var dq = [Int]()
    dq.reserveCapacity(count / 4)
    for i in 0..<count {
        if alpha[i] <= 0.03 {
            distBG[i] = 0; dq.append(i)
        }
    }
    var dHead = 0
    while dHead < dq.count {
        let cur = dq[dHead]; dHead += 1
        let d = distBG[cur]
        if d >= 3 { continue }
        let nd = d + 1
        let cx = cur % w, cy = cur / w
        if cx > 0 { let n = cur - 1; if nd < distBG[n] { distBG[n] = nd; dq.append(n) } }
        if cx + 1 < w { let n = cur + 1; if nd < distBG[n] { distBG[n] = nd; dq.append(n) } }
        if cy > 0 { let n = cur - w; if nd < distBG[n] { distBG[n] = nd; dq.append(n) } }
        if cy + 1 < h { let n = cur + w; if nd < distBG[n] { distBG[n] = nd; dq.append(n) } }
    }

    var outBytes = [UInt8](repeating: 0, count: count * 4)

    for y in 0..<h {
        let rowOff = y * w
        for x in 0..<w {
            let i = rowOff + x
            var a = alpha[i]
            if a <= 0.02 { continue }

            var fr = inR[i]
            var fg = inG[i]
            var fb = inB[i]

            let d = distBG[i]
            if d <= 2 {
                // Sample average color of deeper solid interior neighbors (distBG >= 2 && alpha >= 0.92)
                var sr: Float = 0, sg: Float = 0, sb: Float = 0, sc: Float = 0
                let r0 = max(0, y - 2), r1 = min(h - 1, y + 2)
                let c0 = max(0, x - 2), c1 = min(w - 1, x + 2)
                for ny in r0...r1 {
                    let nRow = ny * w
                    for nx in c0...c1 {
                        let ni = nRow + nx
                        if distBG[ni] >= 2 && alpha[ni] >= 0.92 {
                            sr += inR[ni]; sg += inG[ni]; sb += inB[ni]; sc += 1
                        }
                    }
                }

                if a < 0.97 {
                    // Optical unmix against pure white #FFFFFF background:
                    // C = a * F + (1 - a) * 1.0  =>  F = (C - (1 - a)) / a
                    let invA = 1.0 / max(a, 0.16)
                    let bgW = 1.0 - a
                    let ur = clamp01((fr - bgW) * invA)
                    let ug = clamp01((fg - bgW) * invA)
                    let ub = clamp01((fb - bgW) * invA)

                    if sc > 0 {
                        let ir = sr / sc, ig = sg / sc, ib = sb / sc
                        // Blend optical unmix with solid interior color for silky anti-aliased edge
                        let blendInterior: Float = clamp01((0.85 - a) * 1.1)
                        fr = ur * (1 - blendInterior) + ir * blendInterior
                        fg = ug * (1 - blendInterior) + ig * blendInterior
                        fb = ub * (1 - blendInterior) + ib * blendInterior
                    } else {
                        fr = ur; fg = ug; fb = ub
                    }
                } else if d == 1 && sc > 0 {
                    // 1px opaque outer fringe pixel: if it's a white-matte-blended fringe around a darker outline,
                    // estimate its true alpha against the interior neighbor and pull RGB inward!
                    let ir = sr / sc, ig = sg / sc, ib = sb / sc
                    let intLum = 0.299 * ir + 0.587 * ig + 0.114 * ib
                    let curLum = inLum[i]
                    if curLum > intLum + 0.14 && inMinC[i] > 0.78 && inSat[i] < 0.10 {
                        let estA = clamp01((1.0 - curLum) / max(0.08, 1.0 - intLum))
                        a = max(0.0, min(a, estA))
                        fr = ir; fg = ig; fb = ib
                    }
                }
            }

            if a <= 0.02 { continue }
            let off = i * 4
            outBytes[off]     = UInt8(clamp01(fr * a) * 255.0 + 0.5)
            outBytes[off + 1] = UInt8(clamp01(fg * a) * 255.0 + 0.5)
            outBytes[off + 2] = UInt8(clamp01(fb * a) * 255.0 + 0.5)
            outBytes[off + 3] = UInt8(clamp01(a) * 255.0 + 0.5)
        }
    }

    // Step 7: Tight bounding box + uniform bottom-baseline framing
    var minX = w, maxX = -1, minY = h, maxY = -1
    for y in 0..<h {
        let rowOff = y * w
        for x in 0..<w {
            if outBytes[(rowOff + x) * 4 + 3] >= 18 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
    }
    guard minX <= maxX && minY <= maxY else { return nil }
    minX = max(0, minX - 2)
    minY = max(0, minY - 2)
    maxX = min(w - 1, maxX + 2)
    maxY = min(h - 1, maxY + 2)

    guard let cleanedCtx = CGContext(
        data: &outBytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let cleanedFull = cleanedCtx.makeImage(),
          let cropped = cleanedFull.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)) else {
        return nil
    }

    func frameImage(_ img: CGImage, size: Int) -> CGImage? {
        let padSide = Double(size) * opts.padSideFrac
        let padBottom = Double(size) * opts.padBottomFrac
        let availW = Double(size) - padSide * 2.0
        let availH = Double(size) * min(opts.maxHeightFrac, 1.0 - opts.padBottomFrac - 0.04)
        let scale = min(availW / Double(img.width), availH / Double(img.height))
        let drawW = Double(img.width) * scale
        let drawH = Double(img.height) * scale
        let drawX = (Double(size) - drawW) * 0.5
        let drawY = padBottom // CoreGraphics bottom-left origin

        guard let outCtx = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        outCtx.clear(CGRect(x: 0, y: 0, width: size, height: size))
        outCtx.interpolationQuality = .high
        outCtx.draw(img, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
        return outCtx.makeImage()
    }

    guard let spriteCG = frameImage(cropped, size: opts.targetSize),
          let previewCG = frameImage(cropped, size: opts.previewSize) else {
        return nil
    }
    print(String(format: "  holesRemoved=%d crop=%dx%d", holesRemoved, cropped.width, cropped.height))
    return (spriteCG, previewCG)
}

// MARK: - Dual-Background QA Sheet Renderer

func renderDualQA(entries: [(name: String, path: String)], darkOut: URL, lightOut: URL) throws {
    var items = [(String, CGImage)]()
    for e in entries {
        guard let cg = loadCGImage(at: URL(fileURLWithPath: e.path)) else { continue }
        items.append((e.name, cg))

        // Compute alpha/border QA metrics
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var borderOpaque = 0
        var solid = 0
        var minY = h, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let a = Int(bytes[(y * w + x) * 4 + 3])
                if (x == 0 || x == w - 1 || y == 0 || y == h - 1) && a > 5 { borderOpaque += 1 }
                if a >= 18 {
                    solid += 1
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        let bboxH = maxY >= minY ? Double(maxY - minY + 1) / Double(h) * 100.0 : 0
        let bottomPct = maxY >= 0 ? Double(h - 1 - maxY) / Double(h) * 100.0 : 100
        let solidPct = Double(solid) / Double(w * h) * 100.0
        let tag = borderOpaque == 0 ? "OK" : "FAIL"
        print(String(format: "[%@] %-14s %dx%d | borderOpaque=%d | solid=%.1f%% | bboxH=%.1f%% | bottom=%.1f%%",
                     tag, (e.name as NSString).utf8String!, w, h, borderOpaque, solidPct, bboxH, bottomPct))
    }

    func drawSheet(bgRGB: (CGFloat, CGFloat, CGFloat), labelRGB: (CGFloat, CGFloat, CGFloat), title: String, to url: URL) throws {
        let cols = 4
        let rows = max(1, (items.count + cols - 1) / cols)
        let cellW = 340
        let cellH = 385
        let headerH = 56
        let pad = 18
        let totalW = cols * cellW + (cols + 1) * pad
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

        let textColor = NSColor(calibratedRed: labelRGB.0, green: labelRGB.1, blue: labelRGB.2, alpha: 0.92)
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 20), .foregroundColor: textColor]
        let labelAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: textColor]

        (title as NSString).draw(at: NSPoint(x: CGFloat(pad), y: CGFloat(totalH - headerH + 14)), withAttributes: titleAttrs)

        let borderColor = CGColor(red: labelRGB.0, green: labelRGB.1, blue: labelRGB.2, alpha: bgRGB.0 < 0.5 ? 0.14 : 0.10)
        let guideColor = CGColor(red: 0.25, green: 0.65, blue: 1.0, alpha: 0.26)

        for (idx, item) in items.enumerated() {
            let col = idx % cols
            let row = idx / cols
            let x = pad + col * (cellW + pad)
            let y = totalH - headerH - pad - (row + 1) * cellH - row * pad

            cg.setStrokeColor(borderColor)
            cg.setLineWidth(1.0)
            cg.stroke(CGRect(x: x, y: y, width: cellW, height: cellH))

            let spriteRect = CGRect(x: x + 10, y: y + 45, width: 320, height: 320)
            cg.draw(item.1, in: spriteRect)

            let baseY = spriteRect.minY + spriteRect.height * 0.055
            cg.setStrokeColor(guideColor)
            cg.setLineWidth(1.0)
            cg.move(to: CGPoint(x: spriteRect.minX + 10, y: baseY))
            cg.addLine(to: CGPoint(x: spriteRect.maxX - 10, y: baseY))
            cg.strokePath()

            (item.0 as NSString).draw(at: NSPoint(x: CGFloat(x + 12), y: CGFloat(y + 13)), withAttributes: labelAttrs)
        }

        NSGraphicsContext.restoreGraphicsState()
        try savePNG(rep.cgImage!, to: url)
    }

    try drawSheet(bgRGB: (0.118, 0.118, 0.118), labelRGB: (0.94, 0.94, 0.96), title: "AI Ladies + Gemini-Chan Dual QA — Dark Desktop (#1E1E1E)", to: darkOut)
    try drawSheet(bgRGB: (0.961, 0.961, 0.969), labelRGB: (0.12, 0.12, 0.14), title: "AI Ladies + Gemini-Chan Dual QA — Light Desktop (#F5F5F7)", to: lightOut)
    print("Wrote dark QA:  \(darkOut.path)")
    print("Wrote light QA: \(lightOut.path)")
}

// MARK: - CLI

var args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty {
    fputs("Usage:\n  ai_lady_cutout <in.jpg> <out.png> [--size 768] [--preview <preview.png>] [--hole-mode strict|conservative] [--shadow-trim 0.055]\n  ai_lady_cutout --qa <dark.png> <light.png> <name1=path1> <name2=path2> ...\n", stderr)
    exit(2)
}

if args[0] == "--qa" {
    guard args.count >= 4 else { exit(2) }
    let darkURL = URL(fileURLWithPath: args[1])
    let lightURL = URL(fileURLWithPath: args[2])
    var entries = [(String, String)]()
    for pair in args.dropFirst(3) {
        let parts = pair.split(separator: "=", maxSplits: 1)
        if parts.count == 2 {
            entries.append((String(parts[0]), String(parts[1])))
        }
    }
    try renderDualQA(entries: entries, darkOut: darkURL, lightOut: lightURL)
    exit(0)
}

guard args.count >= 2 else { exit(2) }
let inputURL = URL(fileURLWithPath: args[0])
let outputURL = URL(fileURLWithPath: args[1])
var previewURL: URL? = nil
var opts = LadyOptions()

var i = 2
while i < args.count {
    let flag = args[i]
    if flag == "--size", i + 1 < args.count, let v = Int(args[i + 1]) {
        opts.targetSize = v; i += 2
    } else if flag == "--preview", i + 1 < args.count {
        previewURL = URL(fileURLWithPath: args[i + 1]); i += 2
    } else if flag == "--hole-mode", i + 1 < args.count {
        opts.holeMode = args[i + 1]; i += 2
    } else if flag == "--shadow-trim", i + 1 < args.count, let v = Double(args[i + 1]) {
        opts.shadowTrimFrac = v; i += 2
    } else {
        i += 1
    }
}

guard let srcCG = loadCGImage(at: inputURL) else {
    fputs("Error: could not read \(inputURL.path)\n", stderr)
    exit(1)
}
print("Processing \(inputURL.lastPathComponent) (holeMode=\(opts.holeMode))...")
guard let res = cutoutAILady(srcCG: srcCG, opts: opts) else {
    fputs("Error: cutout failed for \(inputURL.path)\n", stderr)
    exit(1)
}
try savePNG(res.sprite, to: outputURL)
if let pURL = previewURL {
    try savePNG(res.preview, to: pURL)
}
