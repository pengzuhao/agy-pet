import Foundation
import AppKit
import CoreGraphics
import IOKit.ps
import Network
import CoreAudio
import CoreMediaIO
import Darwin

/// Native macOS Plan B ("灵动伴侣版") full hardware & desktop scene sensor:
/// zero extra sensitive permissions, hysteresis & cooldowns, <0.5% background CPU overhead.
@MainActor
final class SystemMonitor {
    struct SystemEventTrigger {
        let eventType: String
        let category: String
        let detail: String
        let severity: String
        let inMeeting: Bool
        let topProcess: String?
    }

    var config: AppConfig = .default {
        didSet {
            recomputeMoodAndPublish()
        }
    }

    /// True while AGY-Pet itself is capturing microphone audio (avoids false meeting detection).
    var isSelfRecordingVoice: Bool = false {
        didSet {
            if oldValue && !isSelfRecordingVoice {
                lastSelfRecordingEndedAt = Date()
            }
        }
    }
    /// Live query into VoiceRecognizer.isListening / chat listening state.
    var isSelfRecordingChecker: (() -> Bool)?
    /// True while AGY-Pet itself is speaking TTS/cue audio (avoids false music detection).
    var isSelfPlayingAudio: Bool = false

    private var lastSelfRecordingEndedAt: Date = .distantPast
    private var externalMicFirstSeenAt: Date?

    private(set) var metrics: SystemMetrics = .initial
    private(set) var isRunning: Bool = false

    var onMetricsUpdated: ((SystemMetrics) -> Void)?
    var onMeetingStateChanged: ((Bool) -> Void)?
    var onSystemEvent: ((SystemEventTrigger) -> Void)?
    /// Optional predicate returning true when a live metrics viewer (System card / Settings Security tab) is visible.
    var hasActiveMetricsConsumer: (() -> Bool)?

    private let sampleIntervalSec: TimeInterval = 2.5 // 4 samples = 10.0s exact window for CPU > 80%
    private nonisolated(unsafe) var sampleTimer: Timer?
    private nonisolated(unsafe) var sceneFocusTimer: Timer?
    private nonisolated(unsafe) var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.agypet.network.monitor", qos: .utility)
    private let hardwareSampleQueue = DispatchQueue(label: "com.agypet.sysmon.hardware", qos: .utility)
    private var isHardwareSampleInFlight = false
    private var hardwareSampleGeneration: UInt64 = 0
    private var lastRawExternalMicRunning = false
    private var lastCameraRunning = false
    private nonisolated(unsafe) var offlineDebounceTimer: Timer?
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var audioOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var runningMusicAppPIDs: Set<pid_t> = []
    private var lastPublishedSignature: String = ""
    private var lastPublishedCPU: Int = -100
    private var lastPublishedMem: Int = -100

    private static let musicBundlePrefixes: [String] = [
        "com.apple.music", "com.spotify.client", "com.netease.163music",
        "com.tencent.qqmusic", "com.luna.music", "com.bytedance.soda"
    ]

    deinit {
        sampleTimer?.invalidate()
        sceneFocusTimer?.invalidate()
        offlineDebounceTimer?.invalidate()
        pathMonitor?.cancel()
        if let block = audioOutputListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                hardwareSampleQueue,
                block
            )
        }
        let nc = NotificationCenter.default
        for obs in observers { nc.removeObserver(obs) }
        let wnc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wnc.removeObserver(obs) }
    }

    private struct HardwareSampleSnapshot: Sendable {
        let hasBattery: Bool
        let batteryPercent: Int
        let isCharging: Bool
        let isPluggedIn: Bool
        let audioOutputName: String
        let audioOutputRunning: Bool
        let audioOutputIsHeadphones: Bool
        let rawExternalMicRunning: Bool
        let cameraRunning: Bool
    }

    // Local 1-hour category snooze table (perf | power | network | wellness | scene | all)
    private var snoozedCategoriesUntil: [String: Date] = [:]

    // CPU delta state
    private var prevCPUTicks: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?

    // Hysteresis counters & edge-trigger states
    private var cpuHighStreak = 0
    private var cpuHighActive = false
    private var memHighStreak = 0
    private var memHighActive = false
    private var swapHighStreak = 0
    private var swapStressActive = false
    private var baselineSwapMB = 0
    private var hasInitialSwapBaseline = false
    private var thermalHighStreak = 0
    private var thermalHighActive = false

    private var hasInitialPowerSnapshot = false
    private var prevPluggedIn = true
    private var prevBatteryPercent = 100
    private var batteryLow20Alerted = false
    private var batteryCritical10Alerted = false
    private var batteryFullAlerted = false

    private var hasInitialNetworkSnapshot = false
    private var confirmedOnline = true

    private var hasInitialAudioOutput = false
    private var prevAudioOutputName = ""
    private var prevHeadphonesConnected = false

    private var hasInitialDisplayCount = false
    private var prevDisplayCount = 1

    private var prevInMeeting = false
    private var foregroundScene = "idle"
    private var foregroundAppName = ""
    private var foregroundIsMeetingApp = false
    private var lastSceneEventAt: [String: Date] = [:]

    // Sleep/Wake & Wellness tracking
    private var continuousActiveSeconds: Double = 0
    private var wasAwayOver45Min = false
    private var lastWakeGreetingAt: Date = .distantPast
    private var lastWelcomeBackAt: Date = .distantPast
    private var lastWellnessAlertAt: Date = .distantPast
    private var lastLateNightAlertAt: Date = .distantPast
    private var lastSampleDate = Date()

    // Cached top processes to avoid spawning `ps` unnecessarily
    private var lastProcessRefreshAt: Date = .distantPast

    // MARK: - Category Mapping & Local Snooze

    static func category(forEvent eventType: String) -> String {
        switch eventType.lowercased() {
        case "overheat", "thermal_throttle", "mem_stress", "swap_stress",
             "cpu_high", "mem_high", "thermal_high":
            return "perf"
        case "low_battery", "battery_critical", "power_plugged", "power_unplugged",
             "battery_full", "headphones_connected", "display_connected",
             "battery_low", "headphone_connected":
            return "power"
        case "offline", "network_restored", "network_offline", "network_online":
            return "network"
        case "wake_greeting", "welcome_back", "wellness", "late_night",
             "system_wake", "sedentary_break":
            return "wellness"
        case "meeting", "music", "coding_focus", "video_chill", "meeting_started":
            return "scene"
        default:
            return "perf"
        }
    }

    func snoozeCategory(_ rawCategory: String, duration: TimeInterval = 3600) {
        let key = rawCategory.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        let mapped = ["perf", "power", "network", "wellness", "scene", "all"].contains(key)
            ? key
            : Self.category(forEvent: key)
        snoozedCategoriesUntil[mapped] = Date().addingTimeInterval(max(60, duration))
    }

    func syncSnoozedCategoriesFromDaemon(_ names: [String]?) {
        guard let names = names, !names.isEmpty else { return }
        let now = Date()
        for raw in names {
            let key = raw.lowercased()
            if (snoozedCategoriesUntil[key] ?? .distantPast) <= now {
                snoozedCategoriesUntil[key] = now.addingTimeInterval(3600)
            }
        }
    }

    func isCategorySnoozed(_ category: String) -> Bool {
        let now = Date()
        if let allUntil = snoozedCategoriesUntil["all"], allUntil > now {
            return true
        }
        if let catUntil = snoozedCategoriesUntil[category.lowercased()], catUntil > now {
            return true
        }
        return false
    }

    private func isCategoryEnabledInConfig(_ category: String) -> Bool {
        guard config.systemMonitorEnabled else { return false }
        switch category {
        case "perf": return config.monitorPerfEnabled
        case "power": return config.monitorPowerEnabled
        case "network": return config.monitorNetworkEnabled
        case "wellness": return config.monitorWellnessEnabled
        case "scene": return config.monitorSceneEnabled
        default: return true
        }
    }

    // MARK: - Lifecycle

    func start() {
        stop()
        isRunning = true
        lastSampleDate = Date()
        registerObservers()
        registerCoreAudioOutputListener()
        startNetworkMonitor()

        // Immediate baseline sample
        performSample(isInitial: true)

        sampleTimer = Timer.scheduledTimer(withTimeInterval: sampleIntervalSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performSample(isInitial: false)
            }
        }
    }

    func stop() {
        isRunning = false
        hardwareSampleGeneration &+= 1
        isHardwareSampleInFlight = false
        lastRawExternalMicRunning = false
        lastCameraRunning = false
        sampleTimer?.invalidate()
        sampleTimer = nil
        sceneFocusTimer?.invalidate()
        sceneFocusTimer = nil
        offlineDebounceTimer?.invalidate()
        offlineDebounceTimer = nil
        externalMicFirstSeenAt = nil
        if metrics.inMeeting {
            metrics.inMeeting = false
            metrics.meetingReason = ""
            prevInMeeting = false
        }

        pathMonitor?.cancel()
        pathMonitor = nil

        unregisterCoreAudioOutputListener()

        let nc = NotificationCenter.default
        for obs in observers { nc.removeObserver(obs) }
        observers.removeAll()

        let wnc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wnc.removeObserver(obs) }
        workspaceObservers.removeAll()
        runningMusicAppPIDs.removeAll()
        lastPublishedSignature = ""
    }

    /// Updates foreground app scene reported by AppWatcher.
    func updateForegroundScene(scene: String, appName: String, isMeetingApp: Bool) {
        let sceneChanged = (scene != foregroundScene)
        foregroundScene = scene
        foregroundAppName = appName
        foregroundIsMeetingApp = isMeetingApp
        metrics.activeScene = scene
        metrics.activeAppName = appName

        evaluateMeetingState(rawMicRunning: lastRawExternalMicRunning, camRunning: lastCameraRunning)
        recomputeMoodAndPublish()

        if sceneChanged {
            scheduleForegroundSceneEventIfNeeded(scene: scene, appName: appName)
        }
    }

    private func scheduleForegroundSceneEventIfNeeded(scene: String, appName: String) {
        sceneFocusTimer?.invalidate()
        sceneFocusTimer = nil

        guard config.systemMonitorEnabled, config.monitorSceneEnabled else { return }
        // `meeting` is handled immediately by evaluateMeetingState(); debounce focus/chill/music by 4.5s
        // so quick Cmd+Tab app switching never spams scene reactions.
        guard scene == "coding_focus" || scene == "video_chill" || scene == "music" else { return }

        let targetScene = scene
        let targetApp = appName
        sceneFocusTimer = Timer.scheduledTimer(withTimeInterval: 4.5, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard self.foregroundScene == targetScene, !self.metrics.inMeeting else { return }
                let cooldown: TimeInterval = (targetScene == "coding_focus") ? 35 * 60 : 20 * 60
                let now = Date()
                let lastAt = self.lastSceneEventAt[targetScene] ?? .distantPast
                guard now.timeIntervalSince(lastAt) >= cooldown else { return }
                self.lastSceneEventAt[targetScene] = now
                self.emitEvent(type: targetScene, detail: targetApp, severity: "info")
            }
        }
    }

    /// On-demand refresh of Top 3 resource-consuming processes for the System Monitor card / bubble drawer.
    func refreshTopProcesses(force: Bool = false) async -> SystemMetrics {
        if !force && Date().timeIntervalSince(lastProcessRefreshAt) < 2.5 && !metrics.topProcesses.isEmpty {
            return metrics
        }
        let procs = await Self.fetchTopProcesses()
        lastProcessRefreshAt = Date()
        metrics.topProcesses = procs
        metrics.updatedAt = Self.formattedNow()
        onMetricsUpdated?(metrics)
        return metrics
    }

    // MARK: - Notification Observers, CoreAudio Listener & Network Monitor

    private func registerObservers() {
        let nc = NotificationCenter.default
        let wnc = NSWorkspace.shared.notificationCenter

        let thermalObs = nc.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleThermal(isInitial: false)
                self?.recomputeMoodAndPublish()
            }
        }

        let screenObs = nc.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sampleDisplays(isInitial: false)
                self?.recomputeMoodAndPublish()
            }
        }

        observers = [thermalObs, screenObs]

        let handleWake: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemOrScreenWake()
            }
        }

        let sysWakeObs = wnc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main,
            using: handleWake
        )
        let screenWakeObs = wnc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main,
            using: handleWake
        )

        // Seed and track running music player apps via NSWorkspace launch/terminate notifications
        // instead of scanning NSWorkspace.shared.runningApplications on every 2.5s tick.
        seedRunningMusicApps()
        let appLaunchObs = wnc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            let bid = (app?.bundleIdentifier ?? "").lowercased()
            Task { @MainActor [weak self] in
                guard let self = self, let pid = pid, Self.isMusicBundleIdentifier(bid) else { return }
                self.runningMusicAppPIDs.insert(pid)
            }
        }
        let appTermObs = wnc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            Task { @MainActor [weak self] in
                guard let self = self, let pid = pid else { return }
                self.runningMusicAppPIDs.remove(pid)
            }
        }

        workspaceObservers = [sysWakeObs, screenWakeObs, appLaunchObs, appTermObs]
    }

    private static func isMusicBundleIdentifier(_ lowercasedBundleID: String) -> Bool {
        musicBundlePrefixes.contains(where: { lowercasedBundleID.hasPrefix($0) })
    }

    private func seedRunningMusicApps() {
        var pids = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications {
            let bid = (app.bundleIdentifier ?? "").lowercased()
            if Self.isMusicBundleIdentifier(bid) {
                pids.insert(app.processIdentifier)
            }
        }
        runningMusicAppPIDs = pids
    }

    private func handleSystemOrScreenWake() {
        continuousActiveSeconds = 0
        wasAwayOver45Min = false
        let now = Date()
        // Deduplicate didWakeNotification + screensDidWakeNotification firing together
        guard now.timeIntervalSince(lastWakeGreetingAt) >= 5 * 60 else { return }
        lastWakeGreetingAt = now
        emitEvent(
            type: "wake_greeting",
            detail: Self.timeOfDayGreeting(),
            severity: "info"
        )
    }

    private func registerCoreAudioOutputListener() {
        unregisterCoreAudioOutputListener()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            // Execute CoreAudio HAL property queries off the main thread on hardwareSampleQueue.
            let outputInfo = SystemMonitor.queryDefaultOutputAudio()
            Task { @MainActor [weak self] in
                guard let self = self, self.isRunning else { return }
                self.applyAudioOutputSnapshot(outputInfo, isInitial: false)
                self.recomputeMoodAndPublish()
            }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, hardwareSampleQueue, block) == noErr {
            audioOutputListenerBlock = block
        }
    }

    private func unregisterCoreAudioOutputListener() {
        guard let block = audioOutputListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, hardwareSampleQueue, block)
        audioOutputListenerBlock = nil
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isOnline = (path.status == .satisfied)
            let netType: String
            if !isOnline {
                netType = "offline"
            } else if path.usesInterfaceType(.wifi) {
                netType = "wifi"
            } else if path.usesInterfaceType(.wiredEthernet) {
                netType = "wired"
            } else {
                netType = "other"
            }

            Task { @MainActor [weak self] in
                self?.handleNetworkUpdate(isOnline: isOnline, networkType: netType)
            }
        }
        monitor.start(queue: pathQueue)
        self.pathMonitor = monitor
    }

    private func handleNetworkUpdate(isOnline: Bool, networkType: String) {
        metrics.networkType = networkType
        if !hasInitialNetworkSnapshot {
            hasInitialNetworkSnapshot = true
            confirmedOnline = isOnline
            metrics.isOnline = isOnline
            recomputeMoodAndPublish()
            return
        }

        if isOnline {
            offlineDebounceTimer?.invalidate()
            offlineDebounceTimer = nil
            let wasOffline = !confirmedOnline
            confirmedOnline = true
            metrics.isOnline = true
            if wasOffline {
                emitEvent(type: "network_restored", detail: "网络已恢复连接", severity: "info")
            }
            recomputeMoodAndPublish()
        } else {
            // Debounce brief Wi-Fi roam drops for 2.2s before raising offline alert.
            guard confirmedOnline, offlineDebounceTimer == nil else { return }
            offlineDebounceTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.offlineDebounceTimer = nil
                    self.confirmedOnline = false
                    self.metrics.isOnline = false
                    self.metrics.networkType = "offline"
                    self.emitEvent(type: "offline", detail: "网络已断开", severity: "urgent")
                    self.recomputeMoodAndPublish()
                }
            }
        }
    }

    // MARK: - Periodic Sampling (2.5s -> <0.15% CPU)

    private func performSample(isInitial: Bool) {
        let now = Date()
        let elapsed = max(0.5, min(15.0, now.timeIntervalSince(lastSampleDate)))
        lastSampleDate = now

        sampleCPU(isInitial: isInitial)
        sampleMemoryAndSwap(isInitial: isInitial)
        sampleThermal(isInitial: isInitial)
        sampleDisplays(isInitial: isInitial)
        sampleWellness(elapsedSec: elapsed, isInitial: isInitial)

        metrics.updatedAt = Self.formattedNow()

        // Offload blocking IOKit/CoreAudio/CoreMediaIO HAL IPC to background queue so MainActor never stalls.
        // Publish once after the async hardware snapshot lands (avoid double recomputeMoodAndPublish per tick).
        if !scheduleAsyncHardwareSample(isInitial: isInitial) {
            recomputeMoodAndPublish()
        }
    }

    @discardableResult
    private func scheduleAsyncHardwareSample(isInitial: Bool) -> Bool {
        guard isRunning, !isHardwareSampleInFlight else { return false }
        isHardwareSampleInFlight = true
        let gen = hardwareSampleGeneration
        let skipMicCheck = isCurrentlySelfRecordingOrInTeardownGrace()
        let checkPower = config.monitorPowerEnabled || isInitial
        let checkAudioAndMeeting = config.monitorPowerEnabled || config.monitorSceneEnabled || isInitial

        hardwareSampleQueue.async { [weak self] in
            let snap = SystemMonitor.collectHardwareSnapshot(
                skipExternalMicCheck: skipMicCheck,
                checkPower: checkPower,
                checkAudioAndMeeting: checkAudioAndMeeting
            )
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.isHardwareSampleInFlight = false
                guard self.isRunning, self.hardwareSampleGeneration == gen else { return }
                if checkPower {
                    self.applyPowerSnapshot(
                        foundBattery: snap.hasBattery,
                        batteryPct: snap.batteryPercent,
                        isCharging: snap.isCharging,
                        isPluggedIn: snap.isPluggedIn,
                        isInitial: isInitial
                    )
                }
                if checkAudioAndMeeting {
                    self.applyAudioOutputSnapshot(
                        (snap.audioOutputName, snap.audioOutputRunning, snap.audioOutputIsHeadphones),
                        isInitial: isInitial
                    )
                    let stillSelfRecording = self.isCurrentlySelfRecordingOrInTeardownGrace()
                    let rawMic = !stillSelfRecording && snap.rawExternalMicRunning
                    self.lastRawExternalMicRunning = rawMic
                    self.lastCameraRunning = snap.cameraRunning
                    self.evaluateMeetingState(rawMicRunning: rawMic, camRunning: snap.cameraRunning)
                }
                self.metrics.updatedAt = Self.formattedNow()
                self.recomputeMoodAndPublish()
            }
        }
        return true
    }

    private nonisolated static func collectHardwareSnapshot(
        skipExternalMicCheck: Bool,
        checkPower: Bool,
        checkAudioAndMeeting: Bool
    ) -> HardwareSampleSnapshot {
        let power = checkPower ? queryPowerSnapshot() : (hasBattery: false, batteryPercent: 100, isCharging: false, isPluggedIn: true)
        let audio = checkAudioAndMeeting ? queryDefaultOutputAudio() : (name: "", isRunning: false, isHeadphones: false)
        let rawMic = (checkAudioAndMeeting && !skipExternalMicCheck) ? isAnyInputAudioRunning() : false
        let cam = checkAudioAndMeeting ? isAnyCameraRunning() : false
        return HardwareSampleSnapshot(
            hasBattery: power.hasBattery,
            batteryPercent: power.batteryPercent,
            isCharging: power.isCharging,
            isPluggedIn: power.isPluggedIn,
            audioOutputName: audio.name,
            audioOutputRunning: audio.isRunning,
            audioOutputIsHeadphones: audio.isHeadphones,
            rawExternalMicRunning: rawMic,
            cameraRunning: cam
        )
    }

    // MARK: - CPU (>80% for 10s -> overheat + topProcess) & Memory / Swap (swap_stress)

    private func sampleCPU(isInitial: Bool) {
        var numCPUsU: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let result = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUsU,
            &cpuInfo,
            &numCPUInfo
        )
        guard result == KERN_SUCCESS, let info = cpuInfo else { return }
        defer {
            let byteSize = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteSize)
        }

        var user: UInt64 = 0
        var system: UInt64 = 0
        var idle: UInt64 = 0
        var nice: UInt64 = 0
        let cpuCount = Int(numCPUsU)
        for i in 0..<cpuCount {
            let base = i * Int(CPU_STATE_MAX)
            user += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            system += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            idle += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            nice += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
        }

        if let prev = prevCPUTicks {
            let dUser = user >= prev.user ? user - prev.user : 0
            let dSys = system >= prev.system ? system - prev.system : 0
            let dIdle = idle >= prev.idle ? idle - prev.idle : 0
            let dNice = nice >= prev.nice ? nice - prev.nice : 0
            let total = dUser + dSys + dIdle + dNice
            if total > 0 {
                let busy = Double(dUser + dSys + dNice) / Double(total)
                metrics.cpuPercent = max(0, min(100, Int((busy * 100.0).rounded())))
            }
        }
        prevCPUTicks = (user, system, idle, nice)

        guard !isInitial else { return }

        // CPU > 80% sustained for 10s (4 consecutive 2.5s samples) -> collect Top 1 CPU process & emit `overheat`
        if metrics.cpuPercent > 80 {
            cpuHighStreak += 1
            if cpuHighStreak >= 4 && !cpuHighActive {
                cpuHighActive = true
                let pct = metrics.cpuPercent
                Task { [weak self] in
                    guard let self = self else { return }
                    let procs = await Self.fetchTopProcesses()
                    self.lastProcessRefreshAt = Date()
                    self.metrics.topProcesses = procs
                    let top1Name = procs.first?.name ?? ""
                    let topStr = procs.first.map { "\($0.name) \(Int($0.cpuPercent.rounded()))%" } ?? "高负载"
                    self.emitEvent(
                        type: "overheat",
                        detail: "CPU \(pct)% · \(topStr)",
                        severity: "urgent",
                        topProcess: top1Name.isEmpty ? nil : top1Name
                    )
                }
            }
        } else {
            cpuHighStreak = 0
            if metrics.cpuPercent < 62 {
                cpuHighActive = false
            }
        }
    }

    private func sampleMemoryAndSwap(isInitial: Bool) {
        var vmStats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let hostPort = mach_host_self()
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }

        if kr == KERN_SUCCESS {
            var pageSize: vm_size_t = 0
            host_page_size(hostPort, &pageSize)
            let ps = UInt64(pageSize)
            let total = ProcessInfo.processInfo.physicalMemory
            let used = (UInt64(vmStats.active_count) + UInt64(vmStats.wire_count) + UInt64(vmStats.compressor_page_count)) * ps
            if total > 0 {
                let pct = Int(((Double(used) / Double(total)) * 100.0).rounded())
                metrics.memoryPercent = max(0, min(100, pct))
            }
        }

        // Swap usage via sysctlbyname("vm.swapusage", ...)
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.stride
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) == 0 {
            metrics.swapUsedMB = Int(swap.xsu_used / (1024 * 1024))
        }

        if !hasInitialSwapBaseline || isInitial {
            hasInitialSwapBaseline = true
            baselineSwapMB = metrics.swapUsedMB
            return
        }

        // Track downward swap recovery so future surges are accurately detected
        if metrics.swapUsedMB < baselineSwapMB {
            baselineSwapMB = metrics.swapUsedMB
        }

        // Swap surge (>= +2048MB jump with >= 3072MB used & RAM >= 84%) OR sustained heavy swap (>= 6144MB & RAM >= 86%)
        let swapSurged = (metrics.swapUsedMB - baselineSwapMB >= 2048) && (metrics.swapUsedMB >= 3072) && (metrics.memoryPercent >= 84)
        let swapHeavy = (metrics.swapUsedMB >= 6144) && (metrics.memoryPercent >= 86)
        if swapSurged || swapHeavy {
            swapHighStreak += 1
            if swapHighStreak >= 3 && !swapStressActive {
                swapStressActive = true
                baselineSwapMB = metrics.swapUsedMB
                let swapGB = String(format: "%.1fGB", Double(metrics.swapUsedMB) / 1024.0)
                let memPct = metrics.memoryPercent
                Task { [weak self] in
                    guard let self = self else { return }
                    let procs = await Self.fetchTopProcesses()
                    self.lastProcessRefreshAt = Date()
                    self.metrics.topProcesses = procs
                    let top1 = procs.first?.name
                    self.emitEvent(
                        type: "swap_stress",
                        detail: "Swap \(swapGB) · 内存 \(memPct)%",
                        severity: "warn",
                        topProcess: top1
                    )
                }
            }
        } else {
            swapHighStreak = 0
            if metrics.swapUsedMB < 3072 || metrics.memoryPercent < 80 {
                swapStressActive = false
            }
        }

        // Physical RAM pressure (>= 88% sustained) -> mem_stress
        if metrics.memoryPercent >= 88 {
            memHighStreak += 1
            if memHighStreak >= 4 && !memHighActive {
                memHighActive = true
                let memPct = metrics.memoryPercent
                Task { [weak self] in
                    guard let self = self else { return }
                    let procs = await Self.fetchTopProcesses()
                    self.lastProcessRefreshAt = Date()
                    self.metrics.topProcesses = procs
                    let top1 = procs.first?.name
                    self.emitEvent(
                        type: "mem_stress",
                        detail: "内存 \(memPct)%",
                        severity: "warn",
                        topProcess: top1
                    )
                }
            }
        } else {
            memHighStreak = 0
            if metrics.memoryPercent < 82 {
                memHighActive = false
            }
        }
    }

    // MARK: - Thermal State (.serious / .critical -> thermal_throttle)

    private func sampleThermal(isInitial: Bool) {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal:
            metrics.thermalState = "nominal"
            metrics.thermalLabel = "正常"
            thermalHighStreak = 0
            thermalHighActive = false
        case .fair:
            metrics.thermalState = "fair"
            metrics.thermalLabel = "温热"
            thermalHighStreak = 0
            thermalHighActive = false
        case .serious:
            metrics.thermalState = "serious"
            metrics.thermalLabel = "发烫"
            if !isInitial {
                thermalHighStreak += 1
                if thermalHighStreak >= 2 && !thermalHighActive {
                    thermalHighActive = true
                    emitEvent(type: "thermal_throttle", detail: "机身明显发烫", severity: "urgent")
                }
            }
        case .critical:
            metrics.thermalState = "critical"
            metrics.thermalLabel = "过热降频"
            if !isInitial && !thermalHighActive {
                thermalHighActive = true
                emitEvent(type: "thermal_throttle", detail: "严重过热触发降频", severity: "urgent")
            }
        @unknown default:
            metrics.thermalState = "nominal"
            metrics.thermalLabel = "正常"
        }
    }

    // MARK: - Power & Battery (<20% low_battery, <10% battery_critical, plugged, unplugged, 100% battery_full)

    private nonisolated static func queryPowerSnapshot() -> (hasBattery: Bool, batteryPercent: Int, isCharging: Bool, isPluggedIn: Bool) {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return (false, 100, false, true)
        }

        var foundBattery = false
        var batteryPct = 100
        var isCharging = false
        var isPluggedIn = true

        for ps in sources {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            let type = desc[kIOPSTypeKey as String] as? String ?? ""
            if type == kIOPSInternalBatteryType as String || desc[kIOPSCurrentCapacityKey as String] != nil {
                foundBattery = true
                let cur = desc[kIOPSCurrentCapacityKey as String] as? Int ?? 100
                let maxCap = max(1, desc[kIOPSMaxCapacityKey as String] as? Int ?? 100)
                batteryPct = max(0, min(100, Int((Double(cur) / Double(maxCap) * 100.0).rounded())))
                isCharging = (desc[kIOPSIsChargingKey as String] as? Bool) ?? false
                let powerState = desc[kIOPSPowerSourceStateKey as String] as? String ?? ""
                isPluggedIn = (powerState == kIOPSACPowerValue as String) || isCharging
                break
            }
        }
        return (foundBattery, batteryPct, isCharging, isPluggedIn)
    }

    private func applyPowerSnapshot(
        foundBattery: Bool,
        batteryPct: Int,
        isCharging: Bool,
        isPluggedIn: Bool,
        isInitial: Bool
    ) {
        metrics.hasBattery = foundBattery
        metrics.batteryPercent = batteryPct
        metrics.isCharging = isCharging
        metrics.isPluggedIn = isPluggedIn

        guard foundBattery else { return }

        if !hasInitialPowerSnapshot || isInitial {
            hasInitialPowerSnapshot = true
            prevPluggedIn = isPluggedIn
            prevBatteryPercent = batteryPct
            if batteryPct >= 100 { batteryFullAlerted = true }
            if batteryPct < 20 && !isPluggedIn { batteryLow20Alerted = true }
            if batteryPct < 10 && !isPluggedIn { batteryCritical10Alerted = true }
            return
        }

        // Plugged / unplugged edge transitions
        if isPluggedIn && !prevPluggedIn {
            batteryLow20Alerted = false
            batteryCritical10Alerted = false
            if batteryPct < 100 { batteryFullAlerted = false }
            emitEvent(type: "power_plugged", detail: "电量 \(batteryPct)%", severity: "info")
        } else if !isPluggedIn && prevPluggedIn {
            batteryFullAlerted = false
            emitEvent(type: "power_unplugged", detail: "剩余 \(batteryPct)%", severity: "info")
        }

        // Distinguish <10% (battery_critical) vs <20% (low_battery), and 100% (battery_full)
        if !isPluggedIn {
            if batteryPct < 10 && !batteryCritical10Alerted {
                batteryCritical10Alerted = true
                batteryLow20Alerted = true
                emitEvent(type: "battery_critical", detail: "\(batteryPct)%", severity: "urgent")
            } else if batteryPct < 20 && !batteryLow20Alerted {
                batteryLow20Alerted = true
                emitEvent(type: "low_battery", detail: "\(batteryPct)%", severity: "warn")
            }
        } else {
            if batteryPct >= 25 {
                batteryLow20Alerted = false
                batteryCritical10Alerted = false
            }
            if batteryPct >= 100 && prevBatteryPercent < 100 && !batteryFullAlerted {
                batteryFullAlerted = true
                emitEvent(type: "battery_full", detail: "100%", severity: "info")
            }
        }

        prevPluggedIn = isPluggedIn
        prevBatteryPercent = batteryPct
    }

    // MARK: - CoreAudio Output (AirPods / Bluetooth Headphones) & Mic / Camera Meeting Quiet Mode

    private func applyAudioOutputSnapshot(_ outputInfo: (name: String, isRunning: Bool, isHeadphones: Bool), isInitial: Bool) {
        metrics.audioOutputName = outputInfo.name
        metrics.audioPlaying = outputInfo.isRunning && !isSelfPlayingAudio
        metrics.headphonesConnected = outputInfo.isHeadphones

        if !hasInitialAudioOutput || isInitial {
            hasInitialAudioOutput = true
            prevAudioOutputName = outputInfo.name
            prevHeadphonesConnected = outputInfo.isHeadphones
        } else {
            let newlyConnectedHeadphones = outputInfo.isHeadphones && (!prevHeadphonesConnected || outputInfo.name != prevAudioOutputName)
            prevAudioOutputName = outputInfo.name
            prevHeadphonesConnected = outputInfo.isHeadphones
            if newlyConnectedHeadphones {
                emitEvent(
                    type: "headphones_connected",
                    detail: outputInfo.name.isEmpty ? "蓝牙耳机" : outputInfo.name,
                    severity: "info"
                )
            }
        }
    }

    private func isCurrentlySelfRecordingOrInTeardownGrace() -> Bool {
        if isSelfRecordingVoice || isSelfRecordingChecker?() == true {
            lastSelfRecordingEndedAt = Date()
            return true
        }
        // 1.5s teardown grace after VoiceRecognizer / VoiceSessionEngine stops so CoreAudio HAL
        // release latency never triggers a false 1-tick microphone meeting spike!
        if Date().timeIntervalSince(lastSelfRecordingEndedAt) < 1.5 { return true }
        return false
    }

    private func evaluateMeetingState(rawMicRunning: Bool, camRunning: Bool) {
        let selfRecording = isCurrentlySelfRecordingOrInTeardownGrace()
        let effectiveRawMic = !selfRecording && rawMicRunning

        // Require >= 2.5s sustained external mic usage so transient system probes never falsely trigger meeting mode.
        let now = Date()
        let micRunning: Bool
        if effectiveRawMic {
            if externalMicFirstSeenAt == nil {
                externalMicFirstSeenAt = now
            }
            micRunning = now.timeIntervalSince(externalMicFirstSeenAt ?? now) >= 2.5
        } else {
            externalMicFirstSeenAt = nil
            micRunning = false
        }

        let inMeeting: Bool
        let reason: String
        if camRunning {
            inMeeting = true
            reason = "camera"
        } else if micRunning {
            inMeeting = true
            reason = "mic"
        } else if foregroundIsMeetingApp {
            inMeeting = true
            reason = "app"
        } else {
            inMeeting = false
            reason = ""
        }

        let changed = (inMeeting != prevInMeeting)
        metrics.inMeeting = inMeeting
        metrics.meetingReason = reason
        prevInMeeting = inMeeting

        if changed {
            onMeetingStateChanged?(inMeeting)
            if inMeeting && config.monitorSceneEnabled {
                emitEvent(type: "meeting", detail: reason, severity: "info")
            }
        }
    }

    // MARK: - External Displays (display_connected)

    private func sampleDisplays(isInitial: Bool) {
        let count = max(1, NSScreen.screens.count)
        metrics.displayCount = count
        metrics.externalDisplayConnected = (count > 1)
        if !hasInitialDisplayCount || isInitial {
            hasInitialDisplayCount = true
            prevDisplayCount = count
            return
        }
        if count > prevDisplayCount {
            emitEvent(type: "display_connected", detail: "\(count) 块屏幕", severity: "info")
        }
        prevDisplayCount = count
    }

    // MARK: - Wellness (Away >45m -> welcome_back, 90m active -> wellness, 01:00–05:00 -> late_night)

    private func sampleWellness(elapsedSec: Double, isInitial: Bool) {
        let idleSec = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)

        if isInitial {
            continuousActiveSeconds = 0
            metrics.activeMinutes = 0
            return
        }

        // Away >= 5 min resets continuous sitting counter; away > 45 min arms welcome_back greeting.
        if idleSec >= 5 * 60 {
            continuousActiveSeconds = 0
            if idleSec > 45 * 60 {
                wasAwayOver45Min = true
            }
        } else {
            if wasAwayOver45Min && idleSec < 15 {
                wasAwayOver45Min = false
                let now = Date()
                if now.timeIntervalSince(lastWelcomeBackAt) >= 30 * 60 {
                    lastWelcomeBackAt = now
                    emitEvent(type: "welcome_back", detail: "离开超过 45 分钟归来", severity: "info")
                }
            }
            continuousActiveSeconds += elapsedSec
        }

        metrics.activeMinutes = Int(continuousActiveSeconds / 60.0)

        let now = Date()
        // 90 minutes continuous active -> `wellness` (75 min cooldown)
        if continuousActiveSeconds >= 90 * 60 && now.timeIntervalSince(lastWellnessAlertAt) >= 75 * 60 {
            lastWellnessAlertAt = now
            let mins = max(90, metrics.activeMinutes)
            emitEvent(type: "wellness", detail: "\(mins) 分钟", severity: "info")
        }

        // Local time 01:00–05:00 sustained active (>= 2 min active, idleSec < 60, 90 min cooldown) -> `late_night`
        if idleSec < 60 && continuousActiveSeconds >= 120 && now.timeIntervalSince(lastLateNightAlertAt) >= 90 * 60 {
            let comps = Calendar.current.dateComponents([.hour, .minute], from: now)
            let hour = comps.hour ?? 12
            let minute = comps.minute ?? 0
            if hour >= 1 && hour < 5 {
                lastLateNightAlertAt = now
                let hhmm = String(format: "%02d:%02d", hour, minute)
                emitEvent(type: "late_night", detail: "凌晨 \(hhmm)", severity: "info")
            }
        }
    }

    // MARK: - Mood Computation & Event Emission

    private func recomputeMoodAndPublish(forcePublish: Bool = false) {
        var badges: [String] = []
        var mood = "normal"

        if !config.systemMonitorEnabled {
            metrics.mood = "normal"
            metrics.badges = []
            publishMetricsIfNeeded(force: forcePublish)
            return
        }

        let manual = config.manualMood.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !manual.isEmpty {
            switch manual {
            case "off":
                metrics.mood = "off"
                metrics.badges = []
            case "dnd":
                metrics.mood = "meeting"
                metrics.badges = ["meeting"]
            case "coding", "focus", "debug", "ai_sprint", "eating", "coffee",
                 "music", "boba", "late_night", "happy", "need_pet", "busy_grump", "sleepy":
                metrics.mood = manual
                metrics.badges = [manual]
            default:
                metrics.mood = "normal"
                metrics.badges = []
            }
            publishMetricsIfNeeded(force: forcePublish)
            return
        }

        if config.monitorSceneEnabled && metrics.inMeeting {
            badges.append("meeting")
            mood = "meeting"
        }
        if config.monitorPerfEnabled && (thermalHighActive || cpuHighActive) {
            badges.append("overheat")
            if mood == "normal" { mood = "overheat" }
        }
        if config.monitorPerfEnabled && (memHighActive || swapStressActive) {
            badges.append("mem_stress")
            if mood == "normal" { mood = "mem_stress" }
        }
        if config.monitorPowerEnabled && metrics.hasBattery && !metrics.isPluggedIn && metrics.batteryPercent < 20 {
            badges.append("low_battery")
            if mood == "normal" { mood = "low_battery" }
        }
        if config.monitorNetworkEnabled && !metrics.isOnline {
            badges.append("offline")
            if mood == "normal" { mood = "offline" }
        }
        // Only tag "music" when an actual music player app is running AND playing audio (never random browser/IM sound).
        if config.monitorSceneEnabled && !metrics.inMeeting && metrics.audioPlaying && (metrics.activeScene == "music" || isMusicPlayerRunning()) {
            badges.append("music")
            if mood == "normal" { mood = "music" }
        }

        metrics.mood = mood
        metrics.badges = badges
        publishMetricsIfNeeded(force: forcePublish)
    }

    private func publishMetricsIfNeeded(force: Bool) {
        let consumerActive = hasActiveMetricsConsumer?() ?? false
        let sig = "\(metrics.mood)|\(metrics.badges.joined(separator: ","))|\(metrics.inMeeting)|\(metrics.meetingReason)|\(metrics.activeScene)|\(metrics.activeAppName)|\(metrics.thermalState)|\(metrics.hasBattery)|\(metrics.batteryPercent)|\(metrics.isCharging)|\(metrics.isPluggedIn)|\(metrics.isOnline)|\(metrics.networkType)|\(metrics.headphonesConnected)|\(metrics.audioPlaying)|\(metrics.displayCount)"
        let significantPerfDelta = abs(metrics.cpuPercent - lastPublishedCPU) >= 5
            || abs(metrics.memoryPercent - lastPublishedMem) >= 5
        guard force || consumerActive || sig != lastPublishedSignature || significantPerfDelta else {
            return
        }
        lastPublishedSignature = sig
        lastPublishedCPU = metrics.cpuPercent
        lastPublishedMem = metrics.memoryPercent
        onMetricsUpdated?(metrics)
    }

    private func isMusicPlayerRunning() -> Bool {
        !runningMusicAppPIDs.isEmpty
    }

    private func emitEvent(type: String, detail: String, severity: String, topProcess: String? = nil) {
        let cat = Self.category(forEvent: type)
        guard isCategoryEnabledInConfig(cat) else { return }
        guard !isCategorySnoozed(cat) else { return }
        // In quiet meeting mode, suppress non-meeting disturbance triggers at sensor level too
        if metrics.inMeeting && type != "meeting" {
            return
        }
        onSystemEvent?(SystemEventTrigger(
            eventType: type,
            category: cat,
            detail: detail,
            severity: severity,
            inMeeting: metrics.inMeeting,
            topProcess: topProcess
        ))
    }

    // MARK: - Low-Level CoreAudio / CoreMediaIO / Top Processes Helpers

    private nonisolated static func queryDefaultOutputAudio() -> (name: String, isRunning: Bool, isHeadphones: Bool) {
        var deviceID = AudioDeviceID(0)
        var propSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &propSize, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return ("", false, false)
        }

        // 1. Device name
        var nameRef: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devName = ""
        if AudioObjectGetPropertyData(deviceID, &nameAddr, 0, nil, &nameSize, &nameRef) == noErr,
           let cfName = nameRef?.takeRetainedValue() {
            devName = cfName as String
        }

        // 2. Transport type (Bluetooth / BluetoothLE)
        var transportType: UInt32 = 0
        var transSize = UInt32(MemoryLayout<UInt32>.size)
        var transAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let hasTransport = AudioObjectGetPropertyData(deviceID, &transAddr, 0, nil, &transSize, &transportType) == noErr
        let isBluetooth = hasTransport && (
            transportType == kAudioDeviceTransportTypeBluetooth ||
            transportType == kAudioDeviceTransportTypeBluetoothLE
        )

        // 3. Wired headphone data source ('hdpn' = 0x6864706E)
        var dataSource: UInt32 = 0
        var dsSize = UInt32(MemoryLayout<UInt32>.size)
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let isWiredHeadphoneJack = (AudioObjectGetPropertyData(deviceID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr)
            && (dataSource == 0x6864706E)

        let isHeadphones = isBluetooth || isWiredHeadphoneJack || looksLikeHeadphones(devName)

        // 4. Running somewhere (indicates active audio playback)
        var running: UInt32 = 0
        var runSize = UInt32(MemoryLayout<UInt32>.size)
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var isRunning = (AudioObjectGetPropertyData(deviceID, &runAddr, 0, nil, &runSize, &running) == noErr && running != 0)
        if !isRunning {
            var globalRunAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var globalRunning: UInt32 = 0
            var globalSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(deviceID, &globalRunAddr, 0, nil, &globalSize, &globalRunning) == noErr && globalRunning != 0 {
                // Only count global running if device has output streams
                isRunning = deviceHasStreams(deviceID, scope: kAudioObjectPropertyScopeOutput)
            }
        }

        return (devName, isRunning, isHeadphones)
    }

    private nonisolated static func deviceHasStreams(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var streamAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamSize: UInt32 = 0
        return AudioObjectGetPropertyDataSize(deviceID, &streamAddr, 0, nil, &streamSize) == noErr && streamSize > 0
    }

    private nonisolated static func isInputDeviceRunning(_ deviceID: AudioDeviceID) -> Bool {
        guard deviceID != kAudioObjectUnknown,
              deviceHasStreams(deviceID, scope: kAudioObjectPropertyScopeInput) else {
            return false
        }

        var running: UInt32 = 0
        var runSize = UInt32(MemoryLayout<UInt32>.size)
        var inputRunAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(deviceID, &inputRunAddr, 0, nil, &runSize, &running) == noErr && running != 0 {
            return true
        }

        // For pure input-only hardware (no output streams), also check global scope fallback
        if !deviceHasStreams(deviceID, scope: kAudioObjectPropertyScopeOutput) {
            var globalRunning: UInt32 = 0
            var globalSize = UInt32(MemoryLayout<UInt32>.size)
            var globalRunAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectGetPropertyData(deviceID, &globalRunAddr, 0, nil, &globalSize, &globalRunning) == noErr && globalRunning != 0 {
                return true
            }
        }
        return false
    }

    /// Queries BOTH default input device and ALL CoreAudio input devices for `kAudioDevicePropertyDeviceIsRunningSomewhere`.
    private nonisolated static func isAnyInputAudioRunning() -> Bool {
        // Fast path: check default input device first
        var defaultInputID = AudioDeviceID(0)
        var defSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSize, &defaultInputID) == noErr,
           isInputDeviceRunning(defaultInputID) {
            return true
        }

        // Check all audio hardware devices with input streams (catches non-default mic selected inside Zoom/Feishu/Browser)
        var listAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = Array(repeating: AudioDeviceID(0), count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &listAddr, 0, nil, &dataSize, &devices) == noErr else {
            return false
        }

        for dev in devices where dev != defaultInputID {
            if isInputDeviceRunning(dev) {
                return true
            }
        }
        return false
    }

    /// Traverses `kCMIOHardwarePropertyDevices` via `CMIOObjectGetPropertyData` to detect active camera capture.
    private nonisolated static func isAnyCameraRunning() -> Bool {
        var propAddress = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &propAddress, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }
        let count = Int(dataSize) / MemoryLayout<CMIODeviceID>.size
        var devices = Array(repeating: CMIODeviceID(0), count: count)
        var dataUsed: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &propAddress, 0, nil, dataSize, &dataUsed, &devices) == noErr else {
            return false
        }

        var runAddr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        for dev in devices {
            var isRunning: UInt32 = 0
            var used: UInt32 = 0
            let status = CMIOObjectGetPropertyData(dev, &runAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &isRunning)
            if status == noErr && isRunning != 0 {
                return true
            }
        }
        return false
    }

    private nonisolated static func looksLikeHeadphones(_ name: String) -> Bool {
        let lower = name.lowercased()
        let keywords = ["airpods", "headphone", "earpod", "buds", "beats", "sony", "bose", "wh-", "wf-", "sennheiser", "bluetooth", "耳机", "头戴"]
        return keywords.contains(where: { lower.contains($0) })
    }

    private static func fetchTopProcesses() async -> [ProcessStat] {
        await Task.detached(priority: .utility) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/ps")
            proc.arguments = ["-Aceo", "pcpu=,pmem=,comm=", "-r"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice

            do {
                try proc.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                guard let output = String(data: data, encoding: .utf8) else { return [] }
                var stats: [ProcessStat] = []
                for line in output.split(separator: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard !trimmed.isEmpty else { continue }
                    let parts = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                    guard parts.count == 3,
                          let cpu = Double(parts[0]),
                          let mem = Double(parts[1]) else { continue }
                    let rawName = String(parts[2])
                    let name = URL(fileURLWithPath: rawName).lastPathComponent
                    if name == "ps" || name == "kernel_task" { continue }
                    stats.append(ProcessStat(name: name, cpuPercent: cpu, memPercent: mem))
                    if stats.count >= 3 { break }
                }
                return stats
            } catch {
                return []
            }
        }.value
    }

    private static func timeOfDayGreeting() -> String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<11: return "早上好呀"
        case 11..<14: return "中午好呀"
        case 14..<18: return "下午好呀"
        case 18..<23: return "晚上好呀"
        default: return "夜深了呢"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    private static func formattedNow() -> String {
        return timeFormatter.string(from: Date())
    }
}
