import Foundation
import AppKit
import AVFoundation

/// Lightweight read-only detector and system UI launcher for macOS Native Voice Isolation
/// (3-mic beamforming array on Apple Silicon / MacBooks).
/// Never starts microphone capture; safe to invoke in headless `swift test` environments.
enum VoiceIsolationHelper {
    enum MicIsolationMode: String, Codable, Equatable, Sendable {
        case voiceIsolation = "voiceIsolation"
        case standard = "standard"
        case wideSpectrum = "wideSpectrum"
        case unknown = "unknown"
    }

    /// Maps Apple's `AVCaptureDevice.MicrophoneMode` to a stable cross-bridge string enum.
    @available(macOS 12.0, *)
    static func mapMicrophoneMode(_ mode: AVCaptureDevice.MicrophoneMode) -> MicIsolationMode {
        switch mode {
        case .voiceIsolation:
            return .voiceIsolation
        case .standard:
            return .standard
        case .wideSpectrum:
            return .wideSpectrum
        @unknown default:
            return .unknown
        }
    }

    /// Maps raw `AVCaptureMicrophoneMode` integer values (0=standard, 1=wideSpectrum, 2=voiceIsolation)
    /// for deterministic unit testing across macOS versions.
    static func mapRawMicrophoneMode(_ rawValue: Int) -> MicIsolationMode {
        if #available(macOS 12.0, *),
           let mode = AVCaptureDevice.MicrophoneMode(rawValue: rawValue) {
            return mapMicrophoneMode(mode)
        }
        switch rawValue {
        case 0: return .standard
        case 1: return .wideSpectrum
        case 2: return .voiceIsolation
        default: return .unknown
        }
    }

    /// Resolves the effective display mode from active runtime mode and saved per-app preference.
    /// When the microphone is idle, macOS reports `activeMicrophoneMode == .standard` even if the
    /// user previously selected `.voiceIsolation` for this app in Control Center.
    static func resolveEffectiveMode(
        active: MicIsolationMode,
        preferred: MicIsolationMode
    ) -> MicIsolationMode {
        if active == .voiceIsolation || preferred == .voiceIsolation {
            return .voiceIsolation
        }
        if active != .standard && active != .unknown {
            return active
        }
        if preferred != .unknown {
            return preferred
        }
        return active
    }

    /// Reads the current system microphone mode without opening or activating any audio device.
    static func currentMicrophoneMode() -> MicIsolationMode {
        if #available(macOS 14.0, *) {
            let active = mapMicrophoneMode(AVCaptureDevice.activeMicrophoneMode)
            let preferred = mapMicrophoneMode(AVCaptureDevice.preferredMicrophoneMode)
            return resolveEffectiveMode(active: active, preferred: preferred)
        }
        return .unknown
    }
}
