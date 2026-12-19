#!/usr/bin/env swift
// Neural foreground cutout & consistent alignment tool for AGY-Pet sprites.
// Uses macOS native Vision VNGenerateForegroundInstanceMaskRequest + CoreImage
// for hair-strand-accurate alpha transparency without eating white hair/clothes.

import Foundation
import AppKit
import CoreImage
import Vision
import ImageIO
import UniformTypeIdentifiers

func usage() -> Never {
    fputs("Usage: cutout <input.png> <output.png> [--size 512] [--mode sprite|scene]\n", stderr)
    exit(2)
}

var args = CommandLine.arguments.dropFirst()
guard let inputPath = args.popFirst(), let outputPath = args.popFirst() else {
    usage()
}

var targetSize = 512
var mode = "sprite"
while let flag = args.popFirst() {
    if flag == "--size", let val = args.popFirst(), let n = Int(val) {
        targetSize = n
    } else if flag == "--mode", let val = args.popFirst() {
        mode = val
    }
}

let inputURL = URL(fileURLWithPath: inputPath)
let outputURL = URL(fileURLWithPath: outputPath)
let ciContext = CIContext(options: [.useSoftwareRenderer: false])

func savePNG(_ cgImage: CGImage, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "cutout", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    if !CGImageDestinationFinalize(dest) {
        throw NSError(domain: "cutout", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
}

guard let srcSource = CGImageSourceCreateWithURL(inputURL as CFURL, nil),
      let srcCG = CGImageSourceCreateImageAtIndex(srcSource, 0, nil) else {
    fputs("Error: could not read image \(inputPath)\n", stderr)
    exit(1)
}

if mode == "scene" {
    // Center-crop square and resize cleanly to targetSize x targetSize RGBA
    let w = srcCG.width
    let h = srcCG.height
    let side = min(w, h)
    let cropRect = CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side)
    let cropped = srcCG.cropping(to: cropRect) ?? srcCG
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: targetSize,
        height: targetSize,
        bitsPerComponent: 8,
        bytesPerRow: targetSize * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { exit(1) }
    ctx.interpolationQuality = .high
    ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetSize, height: targetSize))
    guard let outImg = ctx.makeImage() else { exit(1) }
    try savePNG(outImg, to: outputURL)
    exit(0)
}

// Sprite mode: Vision neural foreground matting + gentle white halo defringe + bottom-aligned framing
var maskedCG: CGImage? = nil

if #available(macOS 14.0, *) {
    let request = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: srcCG, options: [:])
    do {
        try handler.perform([request])
        if let result = request.results?.first {
            let maskPixelBuffer = try result.generateScaledMaskForImage(forInstances: result.allInstances, from: handler)
            let srcCI = CIImage(cgImage: srcCG)
            let maskCI = CIImage(cvPixelBuffer: maskPixelBuffer)
            let emptyCI = CIImage(color: .clear).cropped(to: srcCI.extent)

            let blend = CIFilter(name: "CIBlendWithMask")!
            blend.setValue(srcCI, forKey: kCIInputImageKey)
            blend.setValue(emptyCI, forKey: kCIInputBackgroundImageKey)
            blend.setValue(maskCI, forKey: kCIInputMaskImageKey)

            if let outputCI = blend.outputImage {
                maskedCG = ciContext.createCGImage(outputCI, from: srcCI.extent)
            }
        }
    } catch {
        fputs("Vision mask warning for \(inputPath): \(error)\n", stderr)
    }
}

guard let workCG = maskedCG ?? Optional(srcCG) else {
    fputs("Error: no image to process\n", stderr)
    exit(1)
}

let w = workCG.width
let h = workCG.height
let bytesPerRow = w * 4
var pixels = [UInt8](repeating: 0, count: h * bytesPerRow)
let colorSpace = CGColorSpaceCreateDeviceRGB()

guard let rawCtx = CGContext(
    data: &pixels,
    width: w,
    height: h,
    bitsPerComponent: 8,
    bytesPerRow: bytesPerRow,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }
rawCtx.draw(workCG, in: CGRect(x: 0, y: 0, width: w, height: h))

// Border-seeded white cleanup: only cleans residual pure-white exterior fringe pixels touching edges/transparent space,
// so interior white hair/aprons/socks remain 100% intact!
var visited = [Bool](repeating: false, count: w * h)
var queue = [Int]()
queue.reserveCapacity(w * 4)

@inline(__always)
func isNearWhiteOrClear(_ idx: Int) -> Bool {
    let off = idx * 4
    let a = Int(pixels[off + 3])
    if a < 22 { return true }
    // Unpremultiply safely
    let r = min(255, Int(pixels[off]) * 255 / max(1, a))
    let g = min(255, Int(pixels[off + 1]) * 255 / max(1, a))
    let b = min(255, Int(pixels[off + 2]) * 255 / max(1, a))
    let minC = min(r, min(g, b))
    let maxC = max(r, max(g, b))
    return minC >= 240 && (maxC - minC) <= 14
}

for x in 0..<w {
    for y in [0, h - 1] {
        let idx = y * w + x
        if !visited[idx] && isNearWhiteOrClear(idx) {
            visited[idx] = true
            queue.append(idx)
        }
    }
}
for y in 0..<h {
    for x in [0, w - 1] {
        let idx = y * w + x
        if !visited[idx] && isNearWhiteOrClear(idx) {
            visited[idx] = true
            queue.append(idx)
        }
    }
}

var head = 0
while head < queue.count {
    let idx = queue[head]
    head += 1
    let off = idx * 4
    pixels[off] = 0
    pixels[off + 1] = 0
    pixels[off + 2] = 0
    pixels[off + 3] = 0

    let x = idx % w
    let y = idx / w
    if x > 0 {
        let n = idx - 1
        if !visited[n] && isNearWhiteOrClear(n) { visited[n] = true; queue.append(n) }
    }
    if x + 1 < w {
        let n = idx + 1
        if !visited[n] && isNearWhiteOrClear(n) { visited[n] = true; queue.append(n) }
    }
    if y > 0 {
        let n = idx - w
        if !visited[n] && isNearWhiteOrClear(n) { visited[n] = true; queue.append(n) }
    }
    if y + 1 < h {
        let n = idx + w
        if !visited[n] && isNearWhiteOrClear(n) { visited[n] = true; queue.append(n) }
    }
}

// Gentle 1px white-fringe attenuation on semi-transparent boundary pixels
for y in 1..<(h - 1) {
    for x in 1..<(w - 1) {
        let idx = y * w + x
        let off = idx * 4
        let a = Int(pixels[off + 3])
        if a > 0 && a < 235 {
            let r = min(255, Int(pixels[off]) * 255 / a)
            let g = min(255, Int(pixels[off + 1]) * 255 / a)
            let b = min(255, Int(pixels[off + 2]) * 255 / a)
            if min(r, min(g, b)) > 225 {
                let newA = max(0, Int(Double(a) * 0.45))
                pixels[off] = UInt8(min(255, r * newA / 255))
                pixels[off + 1] = UInt8(min(255, g * newA / 255))
                pixels[off + 2] = UInt8(min(255, b * newA / 255))
                pixels[off + 3] = UInt8(newA)
            }
        }
    }
}

// Find tight bounding box of visible pixels (alpha >= 20)
var minX = w, maxX = 0, minY = h, maxY = 0
for y in 0..<h {
    for x in 0..<w {
        let a = pixels[(y * w + x) * 4 + 3]
        if a >= 20 {
            if x < minX { minX = x }
            if x > maxX { maxX = x }
            if y < minY { minY = y }
            if y > maxY { maxY = y }
        }
    }
}

if minX >= maxX || minY >= maxY {
    minX = 0; maxX = w - 1; minY = 0; maxY = h - 1
}

guard let cleanedFull = rawCtx.makeImage() else { exit(1) }
let cropRect = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
let cropped = cleanedFull.cropping(to: cropRect) ?? cleanedFull

// Render into targetSize x targetSize canvas, centered horizontally, bottom-aligned with 6% bottom margin
// and 6% side/top safety margin so WebGL mesh sway never clips!
let padSide = Double(targetSize) * 0.075
let padTop = Double(targetSize) * 0.065
let padBottom = Double(targetSize) * 0.055
let availW = Double(targetSize) - padSide * 2
let availH = Double(targetSize) - padTop - padBottom
let scale = min(availW / Double(cropped.width), availH / Double(cropped.height))
let drawW = Double(cropped.width) * scale
let drawH = Double(cropped.height) * scale
let drawX = (Double(targetSize) - drawW) * 0.5
let drawY = padBottom // CoreGraphics origin is bottom-left!

guard let outCtx = CGContext(
    data: nil,
    width: targetSize,
    height: targetSize,
    bitsPerComponent: 8,
    bytesPerRow: targetSize * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }

outCtx.clear(CGRect(x: 0, y: 0, width: targetSize, height: targetSize))
outCtx.interpolationQuality = .high
outCtx.draw(cropped, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))

guard let finalCG = outCtx.makeImage() else { exit(1) }
try savePNG(finalCG, to: outputURL)
