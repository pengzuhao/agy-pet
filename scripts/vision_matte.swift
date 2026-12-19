import Foundation
import AVFoundation
import Vision
import CoreImage
import CoreGraphics

// Usage: vision_matte <input.mp4> <output_alpha_raw_path> <fps> <max_dim>
// Outputs JSON metadata to stdout: {"width": W, "height": H, "frames": N}
// And writes N frames of W*H uint8 grayscale alpha bytes to <output_alpha_raw_path>
// plus N frames of W*H*3 uint8 RGB bytes to <output_alpha_raw_path>.rgb

guard CommandLine.arguments.count >= 5 else {
    fputs("Usage: vision_matte <input.mp4> <out_prefix> <fps> <max_dim>\n", stderr)
    exit(1)
}

let inputPath = CommandLine.arguments[1]
let outPrefix = CommandLine.arguments[2]
let targetFPS = Double(CommandLine.arguments[3]) ?? 24.0
let maxDim = Int(CommandLine.arguments[4]) ?? 960

let url = URL(fileURLWithPath: inputPath)
let asset = AVURLAsset(url: url)

let sem = DispatchSemaphore(value: 0)
var videoTrack: AVAssetTrack?
var durationSec: Double = 0
var natSize = CGSize.zero
var preferredTransform = CGAffineTransform.identity

Task {
    do {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        videoTrack = tracks.first
        let dur = try await asset.load(.duration)
        durationSec = CMTimeGetSeconds(dur)
        if let vt = videoTrack {
            natSize = try await vt.load(.naturalSize)
            preferredTransform = try await vt.load(.preferredTransform)
        }
    } catch {
        fputs("Asset load error: \(error)\n", stderr)
    }
    sem.signal()
}
sem.wait()

guard let track = videoTrack else {
    fputs("No video track found\n", stderr)
    exit(2)
}

// Compute oriented dimensions
let transformed = natSize.applying(preferredTransform)
let srcW = abs(transformed.width)
let srcH = abs(transformed.height)
var outW = Int(srcW)
var outH = Int(srcH)
if max(outW, outH) > maxDim {
    if outH >= outW {
        outH = maxDim
        outW = Int((Double(srcW) * Double(maxDim) / Double(srcH) / 2.0).rounded()) * 2
    } else {
        outW = maxDim
        outH = Int((Double(srcH) * Double(maxDim) / Double(srcW) / 2.0).rounded()) * 2
    }
}

let gen = AVAssetImageGenerator(asset: asset)
gen.appliesPreferredTrackTransform = true
gen.requestedTimeToleranceBefore = CMTime(seconds: 0.015, preferredTimescale: 600)
gen.requestedTimeToleranceAfter = CMTime(seconds: 0.015, preferredTimescale: 600)
gen.maximumSize = CGSize(width: outW, height: outH)

let ciContext = CIContext(options: [.useSoftwareRenderer: false])
let alphaPath = outPrefix + ".alpha"
let rgbPath = outPrefix + ".rgb"
FileManager.default.createFile(atPath: alphaPath, contents: nil)
FileManager.default.createFile(atPath: rgbPath, contents: nil)
guard let alphaFH = FileHandle(forWritingAtPath: alphaPath),
      let rgbFH = FileHandle(forWritingAtPath: rgbPath) else {
    fputs("Failed to open output files\n", stderr)
    exit(3)
}

let totalFrames = max(1, Int((durationSec * targetFPS).rounded()))
let colorSpaceRGB = CGColorSpaceCreateDeviceRGB()
let colorSpaceGray = CGColorSpaceCreateDeviceGray()

var actualW = 0
var actualH = 0
var written = 0

for i in 0..<totalFrames {
    let t = min(max(0.0, Double(i) / targetFPS), max(0.0, durationSec - 0.01))
    let cmTime = CMTime(seconds: t, preferredTimescale: 600)
    guard let cgImg = try? gen.copyCGImage(at: cmTime, actualTime: nil) else {
        continue
    }
    if actualW == 0 {
        actualW = cgImg.width
        actualH = cgImg.height
    }
    let w = actualW
    let h = actualH

    // Render RGB into RGBA buffer then pack RGB24
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    if let ctx = CGContext(
        data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
        space: colorSpaceRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) {
        ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    var rgb24 = [UInt8](repeating: 0, count: w * h * 3)
    for p in 0..<(w * h) {
        rgb24[p * 3] = rgba[p * 4]
        rgb24[p * 3 + 1] = rgba[p * 4 + 1]
        rgb24[p * 3 + 2] = rgba[p * 4 + 2]
    }

    // Run Apple Vision VNGenerateForegroundInstanceMaskRequest
    var alphaBuf = [UInt8](repeating: 0, count: w * h)
    let request = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
    do {
        try handler.perform([request])
        if let result = request.results?.first {
            let allInstances = result.allInstances
            if !allInstances.isEmpty {
                let maskPixelBuffer = try result.generateScaledMaskForImage(forInstances: allInstances, from: handler)
                let maskCI = CIImage(cvPixelBuffer: maskPixelBuffer)
                let scaleX = CGFloat(w) / maskCI.extent.width
                let scaleY = CGFloat(h) / maskCI.extent.height
                let scaledMask = maskCI.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                if let maskCG = ciContext.createCGImage(scaledMask, from: CGRect(x: 0, y: 0, width: w, height: h)) {
                    if let gctx = CGContext(
                        data: &alphaBuf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                        space: colorSpaceGray, bitmapInfo: CGImageAlphaInfo.none.rawValue
                    ) {
                        gctx.draw(maskCG, in: CGRect(x: 0, y: 0, width: w, height: h))
                    }
                }
            }
        }
    } catch {
        fputs("Vision error frame \(i): \(error)\n", stderr)
    }

    rgbFH.write(Data(rgb24))
    alphaFH.write(Data(alphaBuf))
    written += 1
}

try? alphaFH.close()
try? rgbFH.close()
print("{\"width\":\(actualW),\"height\":\(actualH),\"frames\":\(written)}")
