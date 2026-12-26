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

    /// Temporary silent VPIO keepalive engine so macOS Control Center actually displays the
    /// Microphone Modes picker when the user clicks the Settings button while the mic is idle.
    /// macOS silently ignores `AVCaptureDevice.showSystemUserInterface(.microphoneModes)` unless
    /// the calling app has an active Voice Processing IO capture stream.
    @MainActor
    private static var probeEngine: AVAudioEngine?
    @MainActor
    private static var probeTask: Task<Void, Never>?

    @MainActor
    static func stopPickerSession() {
        probeTask?.cancel()
        probeTask = nil
        if let engine = probeEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? engine.inputNode.setVoiceProcessingEnabled(false)
            engine.reset()
            probeEngine = nil
        }
    }

    @MainActor
    private static func startTemporaryVPIOSession() throws {
        if let existing = probeEngine, existing.isRunning {
            return
        }
        stopPickerSession()

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        try inputNode.setVoiceProcessingEnabled(true)
        inputNode.isVoiceProcessingBypassed = false
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            try? inputNode.setVoiceProcessingEnabled(false)
            throw NSError(
                domain: "VoiceIsolationHelper",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无可用麦克风输入格式"]
            )
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in
            // Intentional no-op: keep VPIO audio stream active only while Control Center picker is open.
        }
        engine.prepare()
        try engine.start()
        probeEngine = engine
    }

    /// Opens macOS Control Center's native Microphone Modes picker on macOS 14+,
    /// activating a brief silent VPIO stream if the app is not already capturing audio,
    /// and falling back to System Settings on older macOS or capture failure.
    @MainActor
    static func openSystemMicrophoneModePicker(
        hasExternalCapture: Bool = false,
        onModeChanged: (@MainActor (MicIsolationMode) -> Void)? = nil,
        onFeedback: (@MainActor (String) -> Void)? = nil
    ) {
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        switch authStatus {
        case .denied, .restricted:
            onFeedback?("请先在「系统设置 → 隐私与安全性 → 麦克风」中允许 AGY-Pet 使用麦克风")
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
            return
        case .notDetermined:
            probeTask?.cancel()
            probeTask = Task { @MainActor in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if granted {
                    openSystemMicrophoneModePicker(
                        hasExternalCapture: hasExternalCapture,
                        onModeChanged: onModeChanged,
                        onFeedback: onFeedback
                    )
                } else {
                    onFeedback?("未获得麦克风权限，无法唤起系统语音突显设置")
                }
            }
            return
        case .authorized:
            break
        @unknown default:
            break
        }

        guard #available(macOS 14.0, *) else {
            onFeedback?("已打开系统声音设置，请在控制中心开启「语音突显」")
            if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            return
        }

        probeTask?.cancel()
        probeTask = Task { @MainActor in
            var startedTempEngine = false
            if !hasExternalCapture {
                do {
                    try startTemporaryVPIOSession()
                    startedTempEngine = true
                    // Give macOS Control Center time to register the active VPIO audio session.
                    try? await Task.sleep(nanoseconds: 320_000_000)
                } catch {
                    stopPickerSession()
                    onFeedback?("无法临时激活麦克风（\(error.localizedDescription)），已打开系统声音设置")
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                    return
                }
            }

            guard !Task.isCancelled else {
                if startedTempEngine { stopPickerSession() }
                return
            }

            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.showSystemUserInterface(.microphoneModes)
            onFeedback?("已唤起系统「麦克风模式」菜单（也可点击顶部菜单栏橙色麦克风图标 → 选择「语音突显」）")

            var lastMode = currentMicrophoneMode()
            onModeChanged?(lastMode)

            // Keep the temporary VPIO stream alive up to 25s while the user selects Voice Isolation.
            for _ in 0..<50 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { break }
                let mode = currentMicrophoneMode()
                if mode != lastMode {
                    lastMode = mode
                    onModeChanged?(mode)
                }
                if mode == .voiceIsolation {
                    onFeedback?("系统「语音突显」已开启（Mac 3麦阵列定向收音已生效）")
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    break
                }
            }

            if startedTempEngine {
                stopPickerSession()
            }
        }
    }
}
