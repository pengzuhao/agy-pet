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

    /// Temporary silent VPIO keepalive engine so macOS Control Center displays the
    /// orange Microphone Mode icon in the menu bar when the user clicks the Settings
    /// button while the mic is idle. macOS silently ignores
    /// `AVCaptureDevice.showSystemUserInterface(.microphoneModes)` unless the app has
    /// an active Voice Processing IO capture stream — and on recent macOS releases
    /// users may still need to click the orange mic icon in the top-right menu bar.
    @MainActor
    private static var probeEngine: AVAudioEngine?
    @MainActor
    private static var probeTask: Task<Void, Never>?
    @MainActor
    private static var probeStateCallback: (@MainActor ([String: Any]) -> Void)?

    @MainActor
    static var isPickerSessionActive: Bool {
        probeTask != nil || (probeEngine?.isRunning == true)
    }

    @MainActor
    static func stopPickerSession(notifyIdle: Bool = false) {
        let wasActive = isPickerSessionActive
        probeTask?.cancel()
        probeTask = nil
        if let engine = probeEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            try? engine.inputNode.setVoiceProcessingEnabled(false)
            engine.reset()
            probeEngine = nil
        }
        if wasActive {
            VoiceDiagnostics.log("mic_isolation_picker", fields: "action=stop mode=\(currentMicrophoneMode().rawValue)")
        }
        if notifyIdle, let cb = probeStateCallback {
            let mode = currentMicrophoneMode()
            cb([
                "active": false,
                "remainingSec": 0,
                "mode": mode.rawValue,
                "kind": mode == .voiceIsolation ? "ok" : "info",
                "message": mode == .voiceIsolation ? "系统「语音突显」已开启（Mac 3麦阵列定向收音已生效）" : ""
            ])
        }
        probeStateCallback = nil
    }

    @MainActor
    private static func startTemporaryVPIOSession() throws {
        if let existing = probeEngine, existing.isRunning {
            return
        }
        stopPickerSession(notifyIdle: false)

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        try inputNode.setVoiceProcessingEnabled(true)
        inputNode.isVoiceProcessingBypassed = false
        // Touch mainMixerNode at zero volume so macOS builds the full VPAUAggregateAudioDevice
        // (matching VoiceSessionEngine) and surfaces the orange menu-bar mic indicator reliably.
        engine.mainMixerNode.outputVolume = 0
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
            // Intentional no-op: keep VPIO audio stream active only while user switches Mic Mode.
        }
        engine.prepare()
        try engine.start()
        probeEngine = engine
        VoiceDiagnostics.log(
            "mic_isolation_picker",
            fields: "action=vpio_started actualVPIO=\(inputNode.isVoiceProcessingEnabled) sr=\(Int(format.sampleRate)) ch=\(format.channelCount)"
        )
    }

    /// Activates a temporary silent VPIO stream (if not already capturing), invokes macOS's
    /// native Microphone Modes picker, and streams live status + countdown updates so the
    /// Settings UI can guide the user straight to the orange menu-bar microphone icon.
    @MainActor
    static func openSystemMicrophoneModePicker(
        hasExternalCapture: Bool = false,
        onModeChanged: (@MainActor (MicIsolationMode) -> Void)? = nil,
        onStateChanged: (@MainActor ([String: Any]) -> Void)? = nil
    ) {
        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        VoiceDiagnostics.log(
            "mic_isolation_picker",
            fields: "action=click auth=\(authStatus.rawValue) hasExternalCapture=\(hasExternalCapture) curMode=\(currentMicrophoneMode().rawValue)"
        )
        switch authStatus {
        case .denied, .restricted:
            onStateChanged?([
                "active": false,
                "remainingSec": 0,
                "mode": currentMicrophoneMode().rawValue,
                "kind": "err",
                "message": "请先在「系统设置 → 隐私与安全性 → 麦克风」中允许 AGY-Pet 使用麦克风"
            ])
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
                        onStateChanged: onStateChanged
                    )
                } else {
                    onStateChanged?([
                        "active": false,
                        "remainingSec": 0,
                        "mode": currentMicrophoneMode().rawValue,
                        "kind": "err",
                        "message": "未获得麦克风权限，无法唤起系统语音突显设置"
                    ])
                }
            }
            return
        case .authorized:
            break
        @unknown default:
            break
        }

        guard #available(macOS 14.0, *) else {
            onStateChanged?([
                "active": false,
                "remainingSec": 0,
                "mode": currentMicrophoneMode().rawValue,
                "kind": "info",
                "message": "已打开系统声音设置，请在顶部控制中心开启「语音突显」"
            ])
            if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            return
        }

        probeTask?.cancel()
        probeStateCallback = onStateChanged
        probeTask = Task { @MainActor in
            var startedTempEngine = false
            if !hasExternalCapture {
                onStateChanged?([
                    "active": true,
                    "remainingSec": 30,
                    "mode": currentMicrophoneMode().rawValue,
                    "kind": "info",
                    "message": "正在临时激活麦克风，以便系统顶部菜单栏显示「麦克风模式」入口…"
                ])
                do {
                    try startTemporaryVPIOSession()
                    startedTempEngine = true
                    // Give macOS Control Center time to register the active VPIO audio session.
                    try? await Task.sleep(nanoseconds: 350_000_000)
                } catch {
                    VoiceDiagnostics.log("mic_isolation_picker", fields: "action=vpio_error err=\(error.localizedDescription)")
                    stopPickerSession(notifyIdle: false)
                    onStateChanged?([
                        "active": false,
                        "remainingSec": 0,
                        "mode": currentMicrophoneMode().rawValue,
                        "kind": "err",
                        "message": "无法临时激活麦克风（\(error.localizedDescription)），已打开系统声音设置"
                    ])
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                    return
                }
            }

            guard !Task.isCancelled else {
                if startedTempEngine { stopPickerSession(notifyIdle: false) }
                return
            }

            NSApp.activate(ignoringOtherApps: true)
            AVCaptureDevice.showSystemUserInterface(.microphoneModes)

            let guideMsg = "🟠 麦克风已激活：请点击屏幕右上角菜单栏的「橙色麦克风图标」→「麦克风模式」→ 选择「语音突显」（选完后本页自动变绿并关闭麦克风）"
            var lastMode = currentMicrophoneMode()
            onModeChanged?(lastMode)
            onStateChanged?([
                "active": true,
                "remainingSec": 30,
                "mode": lastMode.rawValue,
                "kind": "info",
                "message": guideMsg
            ])

            let totalSeconds = 30
            // Poll every 500ms for up to 30s so switching to Voice Isolation reflects within <0.5s.
            for step in 1...(totalSeconds * 2) {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { break }
                let mode = currentMicrophoneMode()
                if mode != lastMode {
                    lastMode = mode
                    onModeChanged?(mode)
                    VoiceDiagnostics.log("mic_isolation_picker", fields: "action=mode_changed mode=\(mode.rawValue)")
                }
                if mode == .voiceIsolation {
                    onStateChanged?([
                        "active": false,
                        "remainingSec": 0,
                        "mode": mode.rawValue,
                        "kind": "ok",
                        "message": "✓ 系统「语音突显」已开启（Mac 3麦阵列定向收音已生效）"
                    ])
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    break
                }
                if step % 2 == 0 {
                    let remaining = max(0, totalSeconds - (step / 2))
                    onStateChanged?([
                        "active": remaining > 0,
                        "remainingSec": remaining,
                        "mode": mode.rawValue,
                        "kind": "info",
                        "message": remaining > 0 ? guideMsg : "临时麦克风已自动关闭；如需再设置可随时重新点击，或在连续聊天时点右上角橙色麦克风图标选择「语音突显」"
                    ])
                }
            }

            if startedTempEngine {
                stopPickerSession(notifyIdle: false)
            } else {
                probeTask = nil
                probeStateCallback = nil
            }
        }
    }
}
