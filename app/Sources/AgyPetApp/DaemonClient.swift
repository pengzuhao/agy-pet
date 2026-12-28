import Foundation
import AppKit

/// Thread-safe loader/cache for the per-instance `auth.token` file written by `agy-petd` (0600).
/// Shared by `DaemonClient`, `AgyPetSchemeHandler`, and `SettingsWindowController`.
final class DaemonAuthTokenStore: @unchecked Sendable {
    static let shared = DaemonAuthTokenStore()

    private let lock = NSLock()
    private var cachedToken: String?
    private var cachedMtime: Date?
    private var cachedPath: String?

    private static func resolveTokenPath() -> String {
        let env = ProcessInfo.processInfo.environment
        if let explicit = env["AGY_PET_AUTH_TOKEN_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if let dataDir = env["AGY_PET_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !dataDir.isEmpty {
            return URL(fileURLWithPath: dataDir, isDirectory: true)
                .appendingPathComponent("auth.token").path
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/agy-pet/auth.token").path
    }

    func currentToken(forceReload: Bool = false) -> String? {
        let path = Self.resolveTokenPath()
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let mtime = attrs?[.modificationDate] as? Date

        lock.lock()
        if !forceReload,
           cachedPath == path,
           let tok = cachedToken, !tok.isEmpty,
           cachedMtime == mtime {
            lock.unlock()
            return tok
        }
        lock.unlock()

        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            lock.lock()
            cachedToken = nil
            cachedMtime = nil
            cachedPath = path
            lock.unlock()
            return nil
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        cachedToken = token.isEmpty ? nil : token
        cachedMtime = mtime
        cachedPath = path
        lock.unlock()
        return token.isEmpty ? nil : token
    }

    func applyAuth(to request: inout URLRequest, forceReload: Bool = false) {
        if let token = currentToken(forceReload: forceReload), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }
}

final class DaemonClient: @unchecked Sendable {
    let baseURL: URL
    private let session: URLSession
    private let sseSession: URLSession
    private let wsSession: URLSession
    private let stateLock = NSLock()
    private var _sseTask: Task<Void, Never>?
    private var _voiceWSLoopTask: Task<Void, Never>?
    private var _voiceWSTask: URLSessionWebSocketTask?
    private var _voiceWSConnected = false
    private var _isStopped = false
    private var _isShuttingDown = false
    private var _hasCompletedShutdownSync = false
    private var _managedDaemonProcess: Process?
    private var _daemonRestartTimestamps: [Date] = []

    var isVoiceWebSocketConnected: Bool {
        stateLock.withLock { _voiceWSConnected }
    }

    private var isStopped: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isStopped
        }
        set {
            stateLock.lock()
            _isStopped = newValue
            stateLock.unlock()
        }
    }

    private var isShuttingDown: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _isShuttingDown
        }
        set {
            stateLock.lock()
            _isShuttingDown = newValue
            stateLock.unlock()
        }
    }

    var onConnectionChanged: ((Bool) -> Void)?
    var onDaemonRecovered: (() -> Void)?
    var onState: ((DaemonStateSnapshot) -> Void)?
    var onBubble: ((BubblePayload) -> Void)?
    var onApprovalRequest: ((ApprovalRequest) -> Void)?
    var onApprovalResolved: ((ApprovalResolved) -> Void)?
    var onAudioPlay: ((AudioPlayEvent) -> Void)?
    var onAudioStop: ((AudioStopEvent) -> Void)?
    var onVoiceTurnDone: ((VoiceTurnDoneEvent) -> Void)?
    var onQuota: ((QuotaData) -> Void)?
    var onConfig: ((AppConfig) -> Void)?
    var onMotionPlay: ((MotionPlayEvent) -> Void)?
    var onLSStatusChanged: ((Bool) -> Void)?
    var onVoiceSetupProgress: ((VoiceRuntimeStatus) -> Void)?
    var onLifecycleEvent: ((String) -> Void)?
    var onVoiceWSConnectedChanged: ((Bool) -> Void)?
    var onStreamTTSStart: ((StreamTTSStartEvent) -> Void)?
    var onStreamTTSEnd: ((StreamTTSEndEvent) -> Void)?
    /// High-priority audio PCM callback invoked directly from WebSocket receive loop (24kHz mono PCM16 LE).
    var onVoiceStreamPCMChunk: (@Sendable (Data) -> Void)?
    var onVoiceDetailCard: ((VoiceDetailCard) -> Void)?
    var onVoiceDegraded: ((VoiceDegradedEvent) -> Void)?
    var onOwnerVoiceprintStatus: ((OwnerVoiceprintStatus) -> Void)?

    private static let fallbackBaseURL: URL = {
        var comps = URLComponents()
        comps.scheme = "http"
        comps.host = "127.0.0.1"
        comps.port = 17388
        return comps.url ?? URL(fileURLWithPath: "/")
    }()

    init(baseURLString: String = "http://127.0.0.1:17388") {
        if let parsed = URL(string: baseURLString), parsed.scheme != nil, parsed.host != nil {
            self.baseURL = parsed
        } else {
            self.baseURL = Self.fallbackBaseURL
        }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)

        let sseCfg = URLSessionConfiguration.default
        sseCfg.timeoutIntervalForRequest = 300
        sseCfg.timeoutIntervalForResource = 60 * 60 * 24
        sseCfg.waitsForConnectivity = false
        sseCfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        self.sseSession = URLSession(configuration: sseCfg)

        let wsCfg = URLSessionConfiguration.default
        wsCfg.timeoutIntervalForRequest = 30
        wsCfg.timeoutIntervalForResource = 60 * 60 * 24
        wsCfg.waitsForConnectivity = false
        self.wsSession = URLSession(configuration: wsCfg)
    }

    deinit {
        stop()
    }

    func stop() {
        stateLock.lock()
        _isStopped = true
        let task = _sseTask
        _sseTask = nil
        let wsLoop = _voiceWSLoopTask
        _voiceWSLoopTask = nil
        let wsTask = _voiceWSTask
        _voiceWSTask = nil
        _voiceWSConnected = false
        stateLock.unlock()
        task?.cancel()
        wsLoop?.cancel()
        wsTask?.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
        sseSession.invalidateAndCancel()
        wsSession.invalidateAndCancel()
    }

    struct DaemonLaunchPlan: Sendable {
        let executableURL: URL
        let arguments: [String]
        let workingDirectoryURL: URL?
    }

    /// Optional hook set by AppDelegate+Lifecycle to resolve standalone `.app` bundle launch parameters.
    var launchPlanResolver: (() -> DaemonLaunchPlan?)?

    // MARK: - Daemon Auto-Launch, Ownership & Graceful Shutdown

    func ensureDaemonRunning() async -> HealthResponse? {
        let myPID = Int(ProcessInfo.processInfo.processIdentifier)
        let expectedExe = expectedDaemonExecutablePath()

        if let health = await checkHealth(), health.ok {
            let exeMatches: Bool = {
                guard let expected = expectedExe, let actual = health.exePath, !actual.isEmpty else {
                    return true
                }
                let stdExpected = URL(fileURLWithPath: expected).resolvingSymlinksInPath().path
                let stdActual = URL(fileURLWithPath: actual).resolvingSymlinksInPath().path
                return stdExpected == stdActual
            }()
            let ownedByUs = (health.parentPid == myPID)
            // If an existing daemon is already owned by us with matching binary, keep it.
            // If it is a stale/dev binary or unowned orphan (parentPid != myPID), replace it cleanly
            // so the --parent-pid watchdog guarantees zero orphans on exit or crash.
            if exeMatches && ownedByUs {
                return health
            }
            await shutdownExistingDaemonAsync()
        }

        // Attempt to spawn agy-petd from bundled Helpers or common relative locations
        if trySpawnDaemon() {
            for _ in 0..<32 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if let health = await checkHealth(), health.ok {
                    return health
                }
                if !isManagedDaemonRunning() {
                    break
                }
            }
        }
        return await checkHealth()
    }

    /// Cleanly restarts the managed agy-petd (and its voice-engine subprocess) from inside the App.
    func restartDaemon() async -> HealthResponse? {
        let oldSSE: Task<Void, Never>? = stateLock.withLock {
            _isShuttingDown = true
            let task = _sseTask
            _sseTask = nil
            return task
        }
        oldSSE?.cancel()
        stopVoiceWebSocket()
        await notifyVoiceWSConnectedIfNeeded(false)

        await shutdownExistingDaemonAsync()
        terminateManagedProcessIfNeeded()

        stateLock.withLock {
            _isShuttingDown = false
            _isStopped = false
            _hasCompletedShutdownSync = false
        }

        let health = await ensureDaemonRunning()
        startSSE()
        startVoiceWebSocket()
        return health
    }

    /// Synchronously stops agy-petd (and its child voice-engine process group) during App termination.
    func shutdownManagedDaemonSync() {
        let alreadyDone: Bool = stateLock.withLock {
            let done = _hasCompletedShutdownSync
            _isShuttingDown = true
            _isStopped = true
            _hasCompletedShutdownSync = true
            return done
        }
        let task: Task<Void, Never>? = stateLock.withLock {
            let t = _sseTask
            _sseTask = nil
            return t
        }
        task?.cancel()
        if alreadyDone {
            terminateManagedProcessIfNeeded()
            stop()
            return
        }

        // 1. Graceful HTTP shutdown so agy-petd stops voice-engine process group & flushes memory.
        sendShutdownRequestSync(timeoutSec: 1.8)

        // 2. Ensure any managed process handle has exited cleanly; escalate SIGTERM -> SIGKILL if stuck.
        terminateManagedProcessIfNeeded()
        stop()
    }

    private func expectedDaemonExecutablePath() -> String? {
        if let plan = launchPlanResolver?() {
            return plan.executableURL.standardizedFileURL.path
        }
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/agy-petd")
            .standardizedFileURL
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled.path
        }
        return nil
    }

    private func isManagedDaemonRunning() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _managedDaemonProcess?.isRunning == true
    }

    private func performDataRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        var req = request
        DaemonAuthTokenStore.shared.applyAuth(to: &req)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
            var retryReq = request
            DaemonAuthTokenStore.shared.applyAuth(to: &retryReq, forceReload: true)
            return try await session.data(for: retryReq)
        }
        return (data, resp)
    }

    private func shutdownExistingDaemonAsync() async {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/shutdown"))
        req.httpMethod = "POST"
        req.timeoutInterval = 2.0
        _ = try? await performDataRequest(req)

        // Wait up to 1.8s for graceful shutdown to release port 17388.
        for _ in 0..<12 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if await checkHealth() == nil {
                terminateManagedProcessIfNeeded()
                return
            }
        }

        // Fallback for legacy/hung agy-petd lacking POST /api/shutdown:
        // safely terminate ONLY a verified `agy-petd` listening on our port.
        await terminateStaleAgyPetdOnPort()
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if await checkHealth() == nil {
                break
            }
        }
        terminateManagedProcessIfNeeded()
    }

    private func terminateStaleAgyPetdOnPort() async {
        let port = baseURL.port ?? 17388
        let targetPIDs: [Int32] = await Task.detached(priority: .utility) {
            let lsof = Process()
            lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            lsof.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"]
            let pipe = Pipe()
            lsof.standardOutput = pipe
            lsof.standardError = FileHandle.nullDevice
            guard (try? lsof.run()) != nil else { return [] }
            let outData = pipe.fileHandleForReading.readDataToEndOfFile()
            lsof.waitUntilExit()
            let out = String(data: outData, encoding: .utf8) ?? ""
            let pids = out.split(whereSeparator: \.isNewline).compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            var matched: [Int32] = []
            for pid in pids where pid > 1 {
                // Verify command name is literally agy-petd before signaling.
                let ps = Process()
                ps.executableURL = URL(fileURLWithPath: "/bin/ps")
                ps.arguments = ["-p", "\(pid)", "-o", "comm="]
                let psPipe = Pipe()
                ps.standardOutput = psPipe
                ps.standardError = FileHandle.nullDevice
                guard (try? ps.run()) != nil else { continue }
                let psData = psPipe.fileHandleForReading.readDataToEndOfFile()
                ps.waitUntilExit()
                let comm = (String(data: psData, encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if comm.hasSuffix("agy-petd") {
                    matched.append(pid)
                }
            }
            return matched
        }.value

        for pid in targetPIDs {
            _ = kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(1.0)
            while kill(pid, 0) == 0 && Date() < deadline {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            if kill(pid, 0) == 0 {
                _ = kill(pid, SIGKILL)
            }
        }
    }

    private func sendShutdownRequestSync(timeoutSec: TimeInterval) {
        let sem = DispatchSemaphore(value: 0)
        var req = URLRequest(url: baseURL.appendingPathComponent("api/shutdown"))
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSec
        DaemonAuthTokenStore.shared.applyAuth(to: &req, forceReload: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSec
        cfg.timeoutIntervalForResource = timeoutSec
        let tmpSession = URLSession(configuration: cfg)
        let dataTask = tmpSession.dataTask(with: req) { _, _, _ in
            sem.signal()
        }
        dataTask.resume()
        _ = sem.wait(timeout: .now() + timeoutSec)
        tmpSession.invalidateAndCancel()
    }

    private func terminateManagedProcessIfNeeded() {
        stateLock.lock()
        let proc = _managedDaemonProcess
        _managedDaemonProcess = nil
        stateLock.unlock()

        guard let proc = proc else { return }
        // Wait briefly for POST /api/shutdown to finish cleanly.
        let gracefulDeadline = Date().addingTimeInterval(2.0)
        while proc.isRunning && Date() < gracefulDeadline {
            Thread.sleep(forTimeInterval: 0.08)
        }
        if proc.isRunning {
            proc.terminate()
            let termDeadline = Date().addingTimeInterval(0.8)
            while proc.isRunning && Date() < termDeadline {
                Thread.sleep(forTimeInterval: 0.08)
            }
        }
        if proc.isRunning {
            let pid = proc.processIdentifier
            if pid > 0 {
                _ = kill(pid, SIGKILL)
            }
        }
    }

    private func trySpawnDaemon() -> Bool {
        let fm = FileManager.default

        // 1. Prefer explicit standalone `.app` launch plan if provided by AppDelegate+Lifecycle
        if let plan = launchPlanResolver?(),
           fm.isExecutableFile(atPath: plan.executableURL.path) {
            if launchDaemonProcess(
                executableURL: plan.executableURL,
                arguments: plan.arguments,
                workingDirectoryURL: plan.workingDirectoryURL
            ) {
                return true
            }
        }

        var candidates: [URL] = []

        if let envBin = ProcessInfo.processInfo.environment["AGY_PETD_BIN"], !envBin.isEmpty {
            candidates.append(URL(fileURLWithPath: envBin))
        }

        // Standalone .app bundle Contents/Helpers/agy-petd (e.g. /Applications/AgyPet.app)
        let bundledHelper = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/agy-petd")
            .standardizedFileURL
        candidates.append(bundledHelper)

        // Relative to executable / .app bundle
        let execURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let execDir = execURL.deletingLastPathComponent()
        candidates.append(execDir.appendingPathComponent("agy-petd"))
        candidates.append(execDir.appendingPathComponent("../Helpers/agy-petd").standardizedFileURL)
        candidates.append(execDir.appendingPathComponent("../Resources/agy-petd").standardizedFileURL)

        // Walk up to 6 parent directories looking for daemon/bin/agy-petd (dev checkout)
        var probeDir = execDir
        for _ in 0..<6 {
            candidates.append(probeDir.appendingPathComponent("daemon/bin/agy-petd"))
            candidates.append(probeDir.appendingPathComponent("agy-petd"))
            probeDir = probeDir.deletingLastPathComponent()
        }

        // Relative to CWD and Homebrew/local paths
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("daemon/bin/agy-petd"))
        candidates.append(cwd.appendingPathComponent("../daemon/bin/agy-petd").standardizedFileURL)
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/agy-petd"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/agy-petd"))

        var seen = Set<String>()
        for url in candidates {
            let path = url.standardizedFileURL.path
            guard !seen.contains(path) else { continue }
            seen.insert(path)
            if fm.isExecutableFile(atPath: path) {
                let (args, workDir) = Self.resolveLaunchOptions(for: URL(fileURLWithPath: path))
                if launchDaemonProcess(
                    executableURL: URL(fileURLWithPath: path),
                    arguments: args,
                    workingDirectoryURL: workDir
                ) {
                    return true
                }
            }
        }
        return false
    }

    static func defaultAppSupportDirectory() -> URL? {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = base.appendingPathComponent("AgyPet", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func resolveLaunchOptions(for binaryURL: URL) -> (arguments: [String], workingDirectory: URL?) {
        let fm = FileManager.default
        let stdPath = binaryURL.standardizedFileURL.path
        let parentBin = binaryURL.deletingLastPathComponent()

        // Dev checkout: .../daemon/bin/agy-petd -> repo root as CWD
        if parentBin.lastPathComponent == "bin" && parentBin.deletingLastPathComponent().lastPathComponent == "daemon" {
            let repoRoot = parentBin.deletingLastPathComponent().deletingLastPathComponent()
            return ([], repoRoot)
        }

        // Standalone .app bundle: Contents/Helpers/agy-petd (no git repo on disk)
        let isBundledHelper = stdPath.contains(".app/Contents/Helpers/")
            || (Bundle.main.bundleURL.pathExtension == "app" && stdPath.hasPrefix(Bundle.main.bundleURL.standardizedFileURL.path))
        if isBundledHelper {
            let workDir = defaultAppSupportDirectory() ?? Bundle.main.resourceURL
            // Only pass verified agy-petd CLI flags (--repo-root); let agy-petd auto-discover
            // Contents/Resources/packs + ~/.config/agy-pet/packs.
            var args: [String] = []
            if let resURL = Bundle.main.resourceURL {
                let bundledPacks = resURL.appendingPathComponent("packs", isDirectory: true)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: bundledPacks.path, isDirectory: &isDir), isDir.boolValue {
                    args.append(contentsOf: ["--repo-root", resURL.path])
                }
            }
            return (args, workDir)
        }

        return ([], defaultAppSupportDirectory())
    }

    private static func enrichedEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.bun/bin",
            "\(home)/.cargo/bin"
        ]
        var parts = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        var seen = Set(parts)
        for dir in extra where !seen.contains(dir) {
            if FileManager.default.fileExists(atPath: dir) {
                parts.append(dir)
                seen.insert(dir)
            }
        }
        env["PATH"] = parts.joined(separator: ":")
        return env
    }

    private static func openDaemonLogFileHandle() -> FileHandle? {
        guard let supportDir = defaultAppSupportDirectory() else { return nil }
        let logsDir = supportDir.appendingPathComponent("logs", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: logsDir.path) {
            try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
        }
        let logURL = logsDir.appendingPathComponent("daemon.log")
        if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > 5 * 1024 * 1024 {
            try? Data().write(to: logURL)
        }
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return nil }
        handle.seekToEndOfFile()
        return handle
    }

    private func recordRestartAllowed() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        let cutoff = Date().addingTimeInterval(-60)
        _daemonRestartTimestamps.removeAll { $0 < cutoff }
        guard _daemonRestartTimestamps.count < 3 else { return false }
        _daemonRestartTimestamps.append(Date())
        return true
    }

    private func launchDaemonProcess(executableURL: URL, arguments: [String], workingDirectoryURL: URL?) -> Bool {
        let proc = Process()
        proc.executableURL = executableURL
        var finalArgs = arguments
        if !finalArgs.contains("--parent-pid") {
            finalArgs.append(contentsOf: ["--parent-pid", String(ProcessInfo.processInfo.processIdentifier)])
        }
        proc.arguments = finalArgs
        proc.environment = Self.enrichedEnvironment()
        if let workDir = workingDirectoryURL {
            proc.currentDirectoryURL = workDir
        }
        if let logHandle = Self.openDaemonLogFileHandle() {
            proc.standardOutput = logHandle
            proc.standardError = logHandle
        } else {
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
        }
        proc.terminationHandler = { [weak self] exited in
            guard let self = self else { return }
            self.stateLock.lock()
            if self._managedDaemonProcess === exited {
                self._managedDaemonProcess = nil
            }
            let shuttingDown = self._isShuttingDown || self._isStopped
            self.stateLock.unlock()
            guard !shuttingDown, self.recordRestartAllowed() else { return }
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let self = self, !self.isShuttingDown, !self.isStopped else { return }
                if let health = await self.ensureDaemonRunning(), health.ok {
                    await MainActor.run { [weak self] in
                        self?.onDaemonRecovered?()
                    }
                }
            }
        }
        do {
            try proc.run()
            stateLock.lock()
            _managedDaemonProcess = proc
            stateLock.unlock()
            return true
        } catch {
            return false
        }
    }

    // MARK: - SSE Event Loop

    func startSSE() {
        stateLock.lock()
        _isStopped = false
        let oldTask = _sseTask
        stateLock.unlock()
        oldTask?.cancel()

        let task = Task { [weak self] in
            var backoffSec: Double = 1.0
            var consecutiveFailures = 0
            while let self = self, !self.isStopped, !Task.isCancelled {
                do {
                    try await self.runSSEOnce(onConnected: {
                        backoffSec = 1.0
                        consecutiveFailures = 0
                    })
                } catch {
                    consecutiveFailures += 1
                }
                await MainActor.run { [weak self] in
                    self?.onConnectionChanged?(false)
                }
                if self.isStopped || self.isShuttingDown || Task.isCancelled { break }
                // Auto-heal if daemon vanished mid-run
                if consecutiveFailures >= 2 && self.recordRestartAllowed() {
                    if let health = await self.ensureDaemonRunning(), health.ok {
                        consecutiveFailures = 0
                        backoffSec = 1.0
                        await MainActor.run { [weak self] in
                            self?.onDaemonRecovered?()
                        }
                        continue
                    }
                }
                try? await Task.sleep(nanoseconds: UInt64(backoffSec * 1_000_000_000))
                backoffSec = min(backoffSec * 1.6, 5.0)
            }
        }
        stateLock.lock()
        _sseTask = task
        stateLock.unlock()
    }

    private func runSSEOnce(onConnected: () -> Void) async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/events"))
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.timeoutInterval = 60 * 60 * 24
        DaemonAuthTokenStore.shared.applyAuth(to: &req)

        var (bytes, response) = try await sseSession.bytes(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode == 401 {
            var retryReq = req
            DaemonAuthTokenStore.shared.applyAuth(to: &retryReq, forceReload: true)
            (bytes, response) = try await sseSession.bytes(for: retryReq)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        onConnected()
        await MainActor.run { [weak self] in
            self?.onConnectionChanged?(true)
        }

        // Parse SSE at the raw byte level because Foundation's AsyncBytes.lines
        // skips empty lines ("\n\n"), which would swallow SSE event delimiters!
        var eventName = "message"
        var dataLines: [String] = []
        var lineBuffer: [UInt8] = []
        lineBuffer.reserveCapacity(1024)

        for try await byte in bytes {
            if isStopped || Task.isCancelled { break }
            if byte == 0x0A { // '\n'
                if lineBuffer.last == 0x0D { // strip trailing '\r'
                    lineBuffer.removeLast()
                }
                let line = String(decoding: lineBuffer, as: UTF8.self)
                lineBuffer.removeAll(keepingCapacity: true)

                if line.isEmpty {
                    if !dataLines.isEmpty {
                        let payload = dataLines.joined(separator: "\n")
                        let currentEvent = eventName
                        eventName = "message"
                        dataLines.removeAll(keepingCapacity: true)
                        await dispatchSSE(event: currentEvent, data: payload)
                    } else {
                        eventName = "message"
                    }
                    continue
                }

                if line.hasPrefix(":") {
                    continue
                }

                if line.hasPrefix("event:") {
                    eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    let value = line.dropFirst(5)
                    if value.hasPrefix(" ") {
                        dataLines.append(String(value.dropFirst()))
                    } else {
                        dataLines.append(String(value))
                    }
                }
            } else {
                lineBuffer.append(byte)
            }
        }
    }

    private func dispatchSSE(event: String, data: String) async {
        guard let jsonData = data.data(using: .utf8) else { return }
        let decoder = JSONBridge.decoder

        switch event {
        case "state":
            if let snapshot = try? decoder.decode(DaemonStateSnapshot.self, from: jsonData) {
                await MainActor.run { self.onState?(snapshot) }
            }
        case "bubble":
            if let bubble = try? decoder.decode(BubblePayload.self, from: jsonData) {
                await MainActor.run { self.onBubble?(bubble) }
            }
        case "approval_request":
            if let req = try? decoder.decode(ApprovalRequest.self, from: jsonData) {
                await MainActor.run { self.onApprovalRequest?(req) }
            }
        case "approval_resolved":
            if let resolved = try? decoder.decode(ApprovalResolved.self, from: jsonData) {
                await MainActor.run { self.onApprovalResolved?(resolved) }
            }
        case "audio_play":
            if let audio = try? decoder.decode(AudioPlayEvent.self, from: jsonData) {
                await MainActor.run { self.onAudioPlay?(audio) }
            }
        case "audio_stop":
            let stop = (try? decoder.decode(AudioStopEvent.self, from: jsonData)) ?? AudioStopEvent(reason: "barge_in")
            await MainActor.run { self.onAudioStop?(stop) }
        case "voice_turn_done":
            if let done = try? decoder.decode(VoiceTurnDoneEvent.self, from: jsonData) {
                await MainActor.run { self.onVoiceTurnDone?(done) }
            }
        case "voice_detail_card", "detail_card":
            if let card = try? decoder.decode(VoiceDetailCard.self, from: jsonData) {
                await MainActor.run { self.onVoiceDetailCard?(card) }
            }
        case "degraded", "voice_degraded":
            if let deg = try? decoder.decode(VoiceDegradedEvent.self, from: jsonData) {
                await MainActor.run { self.onVoiceDegraded?(deg) }
            }
        case "quota":
            if let quota = try? decoder.decode(QuotaData.self, from: jsonData) {
                await MainActor.run { self.onQuota?(quota) }
            }
        case "config":
            if let cfg = try? decoder.decode(AppConfig.self, from: jsonData) {
                await MainActor.run { self.onConfig?(cfg) }
            }
        case "motion_play":
            if let mp = try? decoder.decode(MotionPlayEvent.self, from: jsonData) {
                await MainActor.run { self.onMotionPlay?(mp) }
            }
        case "ls_status":
            struct LSStatusPayload: Decodable { let lsConnected: Bool }
            if let ls = try? decoder.decode(LSStatusPayload.self, from: jsonData) {
                await MainActor.run { self.onLSStatusChanged?(ls.lsConnected) }
            }
        case "voice_setup_progress":
            if let status = try? decoder.decode(VoiceRuntimeStatus.self, from: jsonData) {
                await MainActor.run { self.onVoiceSetupProgress?(status) }
            }
        case "owner_voiceprint":
            if let status = try? decoder.decode(OwnerVoiceprintStatus.self, from: jsonData) {
                await MainActor.run { self.onOwnerVoiceprintStatus?(status) }
            }
        case "lifecycle":
            if let evt = try? decoder.decode(LifecycleEvent.self, from: jsonData) {
                let action = evt.action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !action.isEmpty else { return }
                if action == "quit_app" {
                    // Immediately disarm watchdog & SSE reconnect before agy-petd's 250ms self-exit races us.
                    stateLock.withLock {
                        _isShuttingDown = true
                        _isStopped = true
                    }
                } else if action == "restart_daemon" {
                    // Prevent terminationHandler auto-revive from racing restartManagedDaemon().
                    stateLock.withLock {
                        _isShuttingDown = true
                    }
                }
                await MainActor.run { self.onLifecycleEvent?(action) }
            }
        default:
            break
        }
    }

    // MARK: - REST Endpoints

    func checkHealth() async -> HealthResponse? {
        return await getJSON(path: "api/health", as: HealthResponse.self, timeout: 1.5)
    }

    func fetchState() async -> DaemonStateSnapshot? {
        return await getJSON(path: "api/state", as: DaemonStateSnapshot.self)
    }

    /// Fetches the priority-sorted multi-agent triage queue (`GET /api/triage`) with Bearer auth.
    func fetchTriage(timeout: TimeInterval = 4) async -> TriageSnapshot? {
        return await getJSON(path: "api/triage", as: TriageSnapshot.self, timeout: timeout)
    }

    // MARK: - 1-Click Native macOS Focus Jump (Zero Shell / Zero AppleScript)

    private struct FocusAppMatcher {
        let bundleTokens: [String]
        let nameTokens: [String]

        func matches(_ app: NSRunningApplication) -> Bool {
            let bundle = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            for token in bundleTokens where !token.isEmpty {
                if bundle == token || bundle.contains(token) {
                    return true
                }
            }
            for token in nameTokens where !token.isEmpty {
                if name == token || name.contains(token) {
                    return true
                }
            }
            return false
        }
    }

    /// Brings the target agent's IDE or terminal application to the foreground using native
    /// `NSWorkspace.shared.runningApplications` bundle-ID / localizedName matching.
    @MainActor
    @discardableResult
    static func focusAgentApp(agent: String, workspace: String? = nil) -> Bool {
        let antigravity = FocusAppMatcher(bundleTokens: ["antigravity"], nameTokens: ["antigravity"])
        let cursor = FocusAppMatcher(bundleTokens: ["com.todesktop.230313mzl4w4u92", "cursor"], nameTokens: ["cursor"])
        let claude = FocusAppMatcher(bundleTokens: ["com.anthropic.claudefordesktop", "claude"], nameTokens: ["claude"])
        let windsurf = FocusAppMatcher(bundleTokens: ["com.exafunction.windsurf", "windsurf"], nameTokens: ["windsurf"])
        let vscode = FocusAppMatcher(bundleTokens: ["com.microsoft.vscode", "com.vscodium"], nameTokens: ["visual studio code", "code"])
        let iterm2 = FocusAppMatcher(bundleTokens: ["com.googlecode.iterm2", "iterm"], nameTokens: ["iterm2", "iterm"])
        let warp = FocusAppMatcher(bundleTokens: ["dev.warp.warp"], nameTokens: ["warp"])
        let ghostty = FocusAppMatcher(bundleTokens: ["com.mitchellh.ghostty", "ghostty"], nameTokens: ["ghostty"])
        let terminal = FocusAppMatcher(bundleTokens: ["com.apple.terminal"], nameTokens: ["terminal", "终端"])
        let workbuddy = FocusAppMatcher(bundleTokens: ["workbuddy"], nameTokens: ["workbuddy"])
        let codex = FocusAppMatcher(bundleTokens: ["com.openai.codex", "codex"], nameTokens: ["codex"])

        let norm = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var matchers: [FocusAppMatcher]
        switch norm {
        case "agy", "antigravity", "gemini":
            matchers = [antigravity, vscode, windsurf, cursor, iterm2, warp, ghostty, terminal]
        case "cursor", "cursor-ide", "cursor-agent":
            matchers = [cursor, vscode, antigravity, windsurf, iterm2, warp, ghostty, terminal]
        case "claude", "claude-code", "claudecode", "anthropic":
            matchers = [claude, iterm2, ghostty, warp, terminal, cursor, antigravity, vscode, windsurf]
        case "codex", "gpt", "openai":
            matchers = [codex, iterm2, ghostty, warp, terminal, cursor, antigravity, vscode, windsurf]
        case "windsurf":
            matchers = [windsurf, vscode, cursor, antigravity, iterm2, warp, ghostty, terminal]
        case "workbuddy", "wb":
            matchers = [workbuddy, antigravity, cursor, vscode, iterm2, warp, ghostty, terminal]
        case "dsh":
            matchers = [iterm2, ghostty, warp, terminal, antigravity, cursor, vscode, windsurf]
        default:
            var list: [FocusAppMatcher] = []
            if !norm.isEmpty && norm != "generic" && norm != "auto" {
                list.append(FocusAppMatcher(bundleTokens: [norm], nameTokens: [norm]))
            }
            list.append(contentsOf: [antigravity, cursor, claude, windsurf, vscode, iterm2, warp, ghostty, terminal])
            matchers = list
        }

        _ = workspace // Reserved for future AXUIElement window-title disambiguation without AppleScript/shell.
        let candidates = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.activationPolicy == .regular
        }

        for matcher in matchers {
            if let app = candidates.first(where: { matcher.matches($0) }) {
                if app.isHidden {
                    app.unhide()
                }
                return app.activate(options: [.activateAllWindows])
            }
        }
        return false
    }

    @MainActor
    @discardableResult
    func focusAgentApp(agent: String, workspace: String? = nil) -> Bool {
        Self.focusAgentApp(agent: agent, workspace: workspace)
    }

    @MainActor
    @discardableResult
    func focusAgentWindow(agent: String, workspace: String? = nil) -> Bool {
        Self.focusAgentApp(agent: agent, workspace: workspace)
    }

    @discardableResult
    func updateConfig(_ patch: [String: Any]) async -> AppConfig? {
        guard let data = await postJSON(path: "api/config", body: patch) else { return nil }
        return Self.decodeConfig(from: data)
    }

    @discardableResult
    func updateConfigData(_ jsonData: Data) async -> AppConfig? {
        guard let data = await postRawJSON(path: "api/config", jsonData: jsonData) else { return nil }
        return Self.decodeConfig(from: data)
    }

    func fetchPersonas() async -> [PersonaPreset] {
        guard let data = await getRaw(path: "api/personas") else { return PersonaPreset.defaults }
        if let list = try? JSONBridge.decoder.decode([PersonaPreset].self, from: data), !list.isEmpty {
            return list
        }
        struct Wrapped: Decodable { let personas: [PersonaPreset]? }
        if let w = try? JSONBridge.decoder.decode(Wrapped.self, from: data), let list = w.personas, !list.isEmpty {
            return list
        }
        return PersonaPreset.defaults
    }

    func fetchVoices() async -> [VoicePreset] {
        guard let data = await getRaw(path: "api/voices") else { return VoicePreset.defaults }
        if let list = try? JSONBridge.decoder.decode([VoicePreset].self, from: data), !list.isEmpty {
            return list
        }
        struct Wrapped: Decodable { let voices: [VoicePreset]? }
        if let w = try? JSONBridge.decoder.decode(Wrapped.self, from: data), let list = w.voices, !list.isEmpty {
            return list
        }
        return VoicePreset.defaults
    }

    func fetchPacks() async -> [PackInfo] {
        guard let data = await getRaw(path: "api/packs") else { return PackInfo.defaults }
        if let list = try? JSONBridge.decoder.decode([PackInfo].self, from: data), !list.isEmpty {
            return list
        }
        struct Wrapped: Decodable { let packs: [PackInfo]? }
        if let w = try? JSONBridge.decoder.decode(Wrapped.self, from: data), let list = w.packs, !list.isEmpty {
            return list
        }
        return PackInfo.defaults
    }

    func fetchPackCatalogRaw() async -> Data? {
        return await getRaw(path: "api/packs/catalog", timeout: 8)
    }

    func fetchPackCatalog() async -> [PackCatalogEntry] {
        guard let data = await fetchPackCatalogRaw() else { return [] }
        if let wrapped = try? JSONBridge.decoder.decode(PackCatalogResponse.self, from: data) {
            return wrapped.packs
        }
        if let list = try? JSONBridge.decoder.decode([PackCatalogEntry].self, from: data) {
            return list
        }
        return []
    }

    @discardableResult
    func installPack(id: String) async -> PackInstallResponse {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return PackInstallResponse(ok: false, error: "角色包 ID 不能为空")
        }
        guard let jsonData = try? JSONSerialization.data(withJSONObject: ["id": trimmed]) else {
            return PackInstallResponse(ok: false, error: "请求编码失败")
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/packs/install"))
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData

        do {
            let (data, resp) = try await performDataRequest(req)
            let statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let decoded = try? JSONBridge.decoder.decode(PackInstallResponse.self, from: data) {
                if (200...299).contains(statusCode) {
                    if decoded.ok || decoded.packs != nil || decoded.pack != nil {
                        return PackInstallResponse(
                            ok: true,
                            id: decoded.id ?? trimmed,
                            pack: decoded.pack,
                            packs: decoded.packs,
                            message: decoded.message,
                            error: nil
                        )
                    }
                }
                return decoded
            }
            if (200...299).contains(statusCode) {
                return PackInstallResponse(ok: true, id: trimmed, message: "角色包安装成功")
            }
            let errText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return PackInstallResponse(
                ok: false,
                id: trimmed,
                error: errText?.isEmpty == false ? errText : "HTTP \(statusCode)"
            )
        } catch {
            return PackInstallResponse(ok: false, id: trimmed, error: error.localizedDescription)
        }
    }

    @discardableResult
    func import3DPack(
        filePath: String,
        name: String = "",
        selfName: String = "",
        archetype: String = "moe",
        accessories: [String] = [],
        activate: Bool = true
    ) async -> Import3DPackResponse? {
        var body: [String: Any] = [
            "filePath": filePath,
            "archetype": archetype,
            "accessories": accessories,
            "activate": activate
        ]
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            body["name"] = trimmedName
        }
        let trimmedSelf = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSelf.isEmpty {
            body["selfName"] = trimmedSelf
        } else if !trimmedName.isEmpty {
            body["selfName"] = trimmedName
        }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/packs/import-3d"))
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData

        do {
            let (data, resp) = try await performDataRequest(req)
            if let decoded = try? JSONBridge.decoder.decode(Import3DPackResponse.self, from: data) {
                return decoded
            }
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let errText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return Import3DPackResponse(ok: false, pack: nil, error: errText?.isEmpty == false ? errText : "HTTP \(http.statusCode)")
            }
            return nil
        } catch {
            return Import3DPackResponse(ok: false, pack: nil, error: error.localizedDescription)
        }
    }

    @discardableResult
    func importGeneralPack(
        filePath: String = "",
        dirPath: String = "",
        name: String = "",
        selfName: String = "",
        archetype: String = "moe",
        activate: Bool = true
    ) async -> Import3DPackResponse? {
        var body: [String: Any] = [
            "archetype": archetype,
            "activate": activate
        ]
        if !filePath.isEmpty { body["filePath"] = filePath }
        if !dirPath.isEmpty { body["dirPath"] = dirPath }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty { body["name"] = trimmedName }
        let trimmedSelf = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSelf.isEmpty { body["selfName"] = trimmedSelf }

        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/packs/import-pack"))
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData

        do {
            let (data, resp) = try await performDataRequest(req)
            if let decoded = try? JSONBridge.decoder.decode(Import3DPackResponse.self, from: data) {
                return decoded
            }
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let errText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return Import3DPackResponse(ok: false, pack: nil, error: errText?.isEmpty == false ? errText : "HTTP \(http.statusCode)")
            }
            return nil
        } catch {
            return Import3DPackResponse(ok: false, pack: nil, error: error.localizedDescription)
        }
    }

    @discardableResult
    func importCustomVoice(
        filePath: String,
        name: String,
        refText: String,
        speed: Double,
        archetype: String = "moe",
        activate: Bool = true
    ) async -> (ok: Bool, message: String) {
        let body: [String: Any] = [
            "filePath": filePath,
            "name": name,
            "refText": refText,
            "speed": speed,
            "archetype": archetype,
            "activate": activate
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
            return (false, "编码请求失败")
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/voices/import"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData
        do {
            let (data, resp) = try await performDataRequest(req)
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let ok = (obj?["ok"] as? Bool) ?? false
            if ok, let voiceObj = obj?["voice"] as? [String: Any], let vName = voiceObj["name"] as? String {
                return (true, "🎉 自定义音色「\(vName)」已导入并激活！点击下方即可试听克隆效果")
            }
            let errMsg = (obj?["error"] as? String) ?? ((resp as? HTTPURLResponse).map { "HTTP \($0.statusCode)" } ?? "导入失败")
            return (false, "⚠️ \(errMsg)")
        } catch {
            return (false, "⚠️ \(error.localizedDescription)")
        }
    }

    @discardableResult
    func importCustomPersona(filePath: String, activate: Bool = true) async -> (ok: Bool, message: String) {
        let body: [String: Any] = [
            "filePath": filePath,
            "activate": activate
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
            return (false, "编码请求失败")
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/personas/import"))
        req.httpMethod = "POST"
        req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData
        do {
            let (data, resp) = try await performDataRequest(req)
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let ok = (obj?["ok"] as? Bool) ?? false
            if ok, let pObj = obj?["persona"] as? [String: Any], let pName = pObj["name"] as? String {
                return (true, "🎉 自定义性格「\(pName)」已导入并立即生效！")
            }
            let errMsg = (obj?["error"] as? String) ?? ((resp as? HTTPURLResponse).map { "HTTP \($0.statusCode)" } ?? "导入失败")
            return (false, "⚠️ \(errMsg)")
        } catch {
            return (false, "⚠️ \(error.localizedDescription)")
        }
    }

    // MARK: - Bidirectional Voice WebSocket (/ws/voice)

    private enum VoiceWebSocketError: Error {
        case invalidURL
        case handshakeTimeout(TimeInterval)
        case stopped
    }

    private final class VoiceWSHandshakeGate: @unchecked Sendable {
        private enum State {
            case pending
            case completed
            case timedOut
        }
        private let lock = NSLock()
        private var state: State = .pending

        func markCompleted() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard state == .pending else { return false }
            state = .completed
            return true
        }

        func markTimedOut() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard state == .pending else { return false }
            state = .timedOut
            return true
        }

        var isTimedOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return state == .timedOut
        }
    }

    private var _voiceWSGeneration: UInt64 = 0
    private var _voiceWSNotifiedConnected = false
    private var _voiceWSHandshakeTimeoutSec: TimeInterval = 10.0
    private var _voiceWSInitialBackoffSec: TimeInterval = 1.0
    private var _voiceWSMaxBackoffSec: TimeInterval = 6.0

    var voiceWSHandshakeTimeoutSec: TimeInterval {
        get { stateLock.withLock { _voiceWSHandshakeTimeoutSec } }
        set { stateLock.withLock { _voiceWSHandshakeTimeoutSec = max(0.05, newValue) } }
    }

    var voiceWSInitialBackoffSec: TimeInterval {
        get { stateLock.withLock { _voiceWSInitialBackoffSec } }
        set { stateLock.withLock { _voiceWSInitialBackoffSec = max(0.02, newValue) } }
    }

    var voiceWSMaxBackoffSec: TimeInterval {
        get { stateLock.withLock { _voiceWSMaxBackoffSec } }
        set { stateLock.withLock { _voiceWSMaxBackoffSec = max(0.05, newValue) } }
    }

    private var voiceWebSocketURL: URL? {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = (comps.scheme == "https") ? "wss" : "ws"
        comps.path = "/ws/voice"
        return comps.url
    }

    private static func sanitizeVoiceWSURLForLog(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "/ws/voice"
        }
        comps.user = nil
        comps.password = nil
        comps.query = nil
        comps.fragment = nil
        return comps.string ?? "/ws/voice"
    }

    private static func describeVoiceWSError(_ error: Error) -> String {
        if let wsErr = error as? VoiceWebSocketError {
            switch wsErr {
            case .invalidURL:
                return "invalid_url"
            case .handshakeTimeout(let sec):
                return "handshake_timeout(\(String(format: "%.2f", sec))s)"
            case .stopped:
                return "stopped"
            }
        }
        if error is CancellationError {
            return "cancelled"
        }
        let nsErr = error as NSError
        return "\(nsErr.domain)#\(nsErr.code)"
    }

    private static func describeFirstVoiceWSFrame(_ message: URLSessionWebSocketTask.Message) -> String {
        switch message {
        case .data(let data):
            return "binary(\(data.count)B)"
        case .string(let text):
            if let rawData = text.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any],
               let rawType = (obj["type"] as? String) ?? (obj["event"] as? String) {
                let norm = rawType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !norm.isEmpty {
                    return "text(\(norm))"
                }
            }
            return "text(\(text.count)c)"
        @unknown default:
            return "unknown"
        }
    }

    @MainActor
    private func notifyVoiceWSConnectedIfNeeded(_ connected: Bool, expectedGeneration: UInt64? = nil) {
        let shouldFire: Bool = stateLock.withLock {
            if connected {
                if let gen = expectedGeneration, _voiceWSGeneration != gen { return false }
                guard _voiceWSConnected, !_voiceWSNotifiedConnected else { return false }
                _voiceWSNotifiedConnected = true
                return true
            } else {
                guard !_voiceWSConnected, _voiceWSNotifiedConnected else { return false }
                _voiceWSNotifiedConnected = false
                return true
            }
        }
        if shouldFire {
            onVoiceWSConnectedChanged?(connected)
        }
    }

    func startVoiceWebSocket() {
        let (oldLoop, oldWS, wasConnected, generation): (Task<Void, Never>?, URLSessionWebSocketTask?, Bool, UInt64) = stateLock.withLock {
            let l = _voiceWSLoopTask
            let w = _voiceWSTask
            let prevConn = _voiceWSConnected
            _voiceWSGeneration &+= 1
            let gen = _voiceWSGeneration
            _voiceWSLoopTask = nil
            _voiceWSTask = nil
            _voiceWSConnected = false
            return (l, w, prevConn, gen)
        }
        oldLoop?.cancel()
        oldWS?.cancel(with: .normalClosure, reason: nil)
        if wasConnected {
            Task { @MainActor [weak self] in
                self?.notifyVoiceWSConnectedIfNeeded(false)
            }
        }

        let loopTask = Task { [weak self] in
            guard let self = self else { return }
            var backoffSec = self.voiceWSInitialBackoffSec
            var attempt = 0
            while !self.isStopped, !self.isShuttingDown, !Task.isCancelled {
                let isCurrentGen = self.stateLock.withLock { self._voiceWSGeneration == generation }
                if !isCurrentGen { break }

                attempt += 1
                var disconnectReason = "eof"
                do {
                    try await self.runVoiceWebSocketOnce(generation: generation) {
                        backoffSec = self.voiceWSInitialBackoffSec
                        attempt = 0
                    }
                } catch {
                    disconnectReason = Self.describeVoiceWSError(error)
                }

                let (wasConnectedNow, stillCurrent): (Bool, Bool) = self.stateLock.withLock {
                    guard self._voiceWSGeneration == generation else {
                        return (false, false)
                    }
                    let prev = self._voiceWSConnected
                    self._voiceWSConnected = false
                    self._voiceWSTask = nil
                    return (prev, true)
                }
                if !stillCurrent { break }

                let stopping = self.isStopped || self.isShuttingDown || Task.isCancelled
                if wasConnectedNow {
                    VoiceDiagnostics.log("voice_ws", fields: "action=disconnected wasConnected=true reason=\(disconnectReason)")
                    await self.notifyVoiceWSConnectedIfNeeded(false)
                } else if !stopping {
                    VoiceDiagnostics.log("voice_ws", fields: "action=connect_failed attempt=\(attempt) reason=\(disconnectReason)")
                }

                if stopping { break }

                let delay = backoffSec
                let maxBackoff = self.voiceWSMaxBackoffSec
                VoiceDiagnostics.log("voice_ws", fields: "action=retry_backoff attempt=\(attempt) backoffSec=\(String(format: "%.2f", delay))")
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                } catch {
                    break
                }
                backoffSec = min(backoffSec * 1.7, maxBackoff)
            }
        }
        stateLock.withLock {
            if _voiceWSGeneration == generation {
                _voiceWSLoopTask = loopTask
            } else {
                loopTask.cancel()
            }
        }
    }

    func stopVoiceWebSocket() {
        let (oldLoop, oldWS, wasConnected): (Task<Void, Never>?, URLSessionWebSocketTask?, Bool) = stateLock.withLock {
            let l = _voiceWSLoopTask
            let w = _voiceWSTask
            let prevConn = _voiceWSConnected
            _voiceWSGeneration &+= 1
            _voiceWSLoopTask = nil
            _voiceWSTask = nil
            _voiceWSConnected = false
            return (l, w, prevConn)
        }
        oldLoop?.cancel()
        oldWS?.cancel(with: .goingAway, reason: nil)
        VoiceDiagnostics.log("voice_ws", fields: "action=stopped wasConnected=\(wasConnected)")
        if wasConnected {
            Task { @MainActor [weak self] in
                self?.notifyVoiceWSConnectedIfNeeded(false)
            }
        }
    }

    private func runVoiceWebSocketOnce(generation: UInt64, onConnected: () -> Void) async throws {
        guard let wsURL = voiceWebSocketURL else {
            throw VoiceWebSocketError.invalidURL
        }
        let endpointDesc = Self.sanitizeVoiceWSURLForLog(wsURL)
        let handshakeTimeoutSec = voiceWSHandshakeTimeoutSec

        var req = URLRequest(url: wsURL)
        // Use a generous HTTP request timeout so idle WebSocket connections across
        // periodic RFC 6455 Ping/Pong keepalives are not prematurely terminated;
        // bounded handshake completion is enforced explicitly by `handshakeTimer` below.
        req.timeoutInterval = max(60, handshakeTimeoutSec + 10)
        DaemonAuthTokenStore.shared.applyAuth(to: &req, forceReload: true)

        let wsTask = wsSession.webSocketTask(with: req)
        let registered: Bool = stateLock.withLock {
            guard !self._isStopped, !self._isShuttingDown, self._voiceWSGeneration == generation else {
                return false
            }
            self._voiceWSTask = wsTask
            return true
        }
        guard registered else {
            wsTask.cancel(with: .goingAway, reason: nil)
            throw VoiceWebSocketError.stopped
        }

        VoiceDiagnostics.log("voice_ws", fields: "action=connecting endpoint=\(endpointDesc) handshakeTimeoutSec=\(String(format: "%.2f", handshakeTimeoutSec))")
        let connectStart = Date()
        let handshakeGate = VoiceWSHandshakeGate()

        wsTask.resume()

        // Bounded handshake / first-frame timeout: if the server never completes the upgrade
        // or stalls without sending its initial frame (e.g. `hello`), cancel wsTask so receive()
        // unblocks cleanly and the reconnect loop never hangs forever.
        let timeoutNs = UInt64(handshakeTimeoutSec * 1_000_000_000)
        let handshakeTimer = Task { [weak wsTask] in
            do {
                try await Task.sleep(nanoseconds: timeoutNs)
            } catch {
                return
            }
            if handshakeGate.markTimedOut() {
                VoiceDiagnostics.log("voice_ws", fields: "action=handshake_timeout endpoint=\(endpointDesc) timeoutSec=\(String(format: "%.2f", handshakeTimeoutSec))")
                wsTask?.cancel(with: .goingAway, reason: nil)
            }
        }

        defer {
            handshakeTimer.cancel()
            wsTask.cancel(with: .normalClosure, reason: nil)
            stateLock.withLock {
                if self._voiceWSTask === wsTask {
                    self._voiceWSTask = nil
                }
            }
        }

        // Enter wsTask.receive() immediately after resume() (never block on sendPing() first):
        // on macOS URLSessionWebSocketTask, a server-initiated `hello` frame arriving before
        // receive() is active stalls sendPing() and suppresses automatic Pong replies.
        try await withTaskCancellationHandler {
            while !isStopped && !isShuttingDown && !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await wsTask.receive()
                } catch {
                    if handshakeGate.isTimedOut {
                        throw VoiceWebSocketError.handshakeTimeout(handshakeTimeoutSec)
                    }
                    throw error
                }

                if handshakeGate.markCompleted() {
                    handshakeTimer.cancel()
                    let handshakeMs = max(0, Int(Date().timeIntervalSince(connectStart) * 1000.0))
                    let firstFrameDesc = Self.describeFirstVoiceWSFrame(message)
                    let stillActive: Bool = stateLock.withLock {
                        guard !self._isStopped, !self._isShuttingDown,
                              self._voiceWSGeneration == generation,
                              self._voiceWSTask === wsTask else {
                            return false
                        }
                        self._voiceWSConnected = true
                        return true
                    }
                    guard stillActive else {
                        throw VoiceWebSocketError.stopped
                    }
                    onConnected()
                    VoiceDiagnostics.log("voice_ws", fields: "action=connected endpoint=\(endpointDesc) firstFrame=\(firstFrameDesc) handshakeMs=\(handshakeMs)")
                    await notifyVoiceWSConnectedIfNeeded(true, expectedGeneration: generation)
                }

                switch message {
                case .data(let binaryData):
                    if !binaryData.isEmpty {
                        onVoiceStreamPCMChunk?(binaryData)
                    }
                case .string(let text):
                    await handleVoiceWSControlText(text)
                @unknown default:
                    break
                }
            }
        } onCancel: {
            handshakeTimer.cancel()
            wsTask.cancel(with: .goingAway, reason: nil)
        }
    }

    private func handleVoiceWSControlText(_ text: String) async {
        guard let rawData = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return
        }
        let rawType = ((obj["type"] as? String) ?? (obj["event"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !rawType.isEmpty else { return }

        // Support both flat envelope {"type":"detail_card", ...} and nested {"type":"detail_card","data":{...}}
        let payloadData: Data
        if let nested = obj["data"] ?? obj["payload"],
           JSONSerialization.isValidJSONObject(nested),
           let nestedBytes = try? JSONSerialization.data(withJSONObject: nested) {
            payloadData = nestedBytes
        } else {
            payloadData = rawData
        }

        let decoder = JSONBridge.decoder
        switch rawType {
        case "stream_tts_start", "tts_stream_start":
            if let evt = try? decoder.decode(StreamTTSStartEvent.self, from: payloadData) {
                await MainActor.run { self.onStreamTTSStart?(evt) }
            }
        case "stream_tts_end", "tts_stream_end":
            let evt = (try? decoder.decode(StreamTTSEndEvent.self, from: payloadData)) ?? StreamTTSEndEvent()
            await MainActor.run { self.onStreamTTSEnd?(evt) }
        case "detail_card", "voice_detail_card":
            if let card = try? decoder.decode(VoiceDetailCard.self, from: payloadData) {
                await MainActor.run { self.onVoiceDetailCard?(card) }
            }
        case "voice_turn_done":
            if let done = try? decoder.decode(VoiceTurnDoneEvent.self, from: payloadData) {
                await MainActor.run { self.onVoiceTurnDone?(done) }
            }
        case "degraded", "voice_degraded":
            if let deg = try? decoder.decode(VoiceDegradedEvent.self, from: payloadData) {
                await MainActor.run { self.onVoiceDegraded?(deg) }
            }
        case "audio_stop":
            let stop = (try? decoder.decode(AudioStopEvent.self, from: payloadData)) ?? AudioStopEvent(reason: "barge_in")
            await MainActor.run { self.onAudioStop?(stop) }
        default:
            break
        }
    }

    var isVoiceWSConnected: Bool {
        stateLock.withLock { _voiceWSConnected && _voiceWSTask != nil }
    }

    @discardableResult
    func sendVoiceWSAbort(
        gen: UInt64,
        playedMs: Int,
        spokenChars: Int = 0,
        partialSpokenText: String = "",
        reason: String? = nil
    ) -> Bool {
        let wsTask = stateLock.withLock { _voiceWSConnected ? _voiceWSTask : nil }
        guard let wsTask = wsTask else { return false }
        var body: [String: Any] = [
            "type": "abort",
            "gen": gen,
            "played_ms": max(0, playedMs),
            "playedMs": max(0, playedMs)
        ]
        if spokenChars > 0 {
            body["spoken_chars"] = spokenChars
            body["spokenChars"] = spokenChars
        }
        if !partialSpokenText.isEmpty {
            body["partial_spoken_text"] = partialSpokenText
            body["partialSpokenText"] = partialSpokenText
        }
        if let reason = reason, !reason.isEmpty {
            body["reason"] = reason
        }
        guard let str = JSONBridge.dictToJSONString(body) else { return false }
        wsTask.send(.string(str)) { _ in }
        return true
    }

    func sendVoiceWSPlayedProgress(gen: UInt64, playedMs: Int) {
        let wsTask = stateLock.withLock { _voiceWSConnected ? _voiceWSTask : nil }
        guard let wsTask = wsTask else { return }
        let body: [String: Any] = [
            "type": "played_progress",
            "gen": gen,
            "played_ms": max(0, playedMs),
            "playedMs": max(0, playedMs)
        ]
        guard let str = JSONBridge.dictToJSONString(body) else { return }
        wsTask.send(.string(str)) { _ in }
    }

    @discardableResult
    func sendVoiceInput(
        text: String,
        mode: String,
        target: String = "app_sidebar",
        source: String? = nil,
        multiSpeaker: Bool? = nil
    ) async -> VoiceInputResponse? {
        var body: [String: Any] = [
            "text": text,
            "mode": mode,
            "target": target
        ]
        if let source = source, !source.isEmpty {
            body["source"] = source
        }
        if let multiSpeaker = multiSpeaker, multiSpeaker {
            body["multiSpeaker"] = true
        }
        guard let data = await postJSON(path: "api/voice/input", body: body, timeout: 20) else { return nil }
        return try? JSONBridge.decoder.decode(VoiceInputResponse.self, from: data)
    }

    func sendBargeIn(
        gen: UInt64? = nil,
        playedMs: Int? = nil,
        spokenChars: Int? = nil,
        partialSpokenText: String? = nil,
        reason: String? = nil
    ) async {
        var body: [String: Any] = [:]
        if let gen = gen {
            body["gen"] = gen
        }
        if let playedMs = playedMs {
            body["played_ms"] = max(0, playedMs)
            body["playedMs"] = max(0, playedMs)
        }
        if let spokenChars = spokenChars {
            body["spoken_chars"] = max(0, spokenChars)
            body["spokenChars"] = max(0, spokenChars)
        }
        if let partial = partialSpokenText, !partial.isEmpty {
            body["partial_spoken_text"] = partial
            body["partialSpokenText"] = partial
        }
        if let reason = reason, !reason.isEmpty {
            body["reason"] = reason
        }
        _ = await postJSON(path: "api/voice/barge-in", body: body, timeout: 3)
    }

    func sendVoiceWarmup() async {
        _ = await postJSON(path: "api/voice/warmup", body: [:], timeout: 4)
    }

    func sendSTTKeepalive() async {
        _ = await postJSON(path: "api/voice/warmup", body: ["target": "stt", "keepalive": true], timeout: 4)
    }

    /// Requests lightweight best-effort unload of voice models (e.g. `"stt"` on chat exit)
    /// to reclaim unified memory immediately without waiting for the daemon idle TTL.
    @discardableResult
    func unloadVoiceModels(target: String = "stt") async -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTarget = trimmed.isEmpty ? "stt" : trimmed
        return await postJSON(path: "api/voice/unload", body: ["target": resolvedTarget], timeout: 3) != nil
    }

    @discardableResult
    func warmupVoiceProcess() async -> Bool {
        return await postJSON(path: "api/voice/warmup", body: ["target": "both"], timeout: 6) != nil
    }

    @discardableResult
    func stopVoiceProcess() async -> VoiceRuntimeStatus? {
        return await postVoiceRuntimeAction(path: "api/voice/stop", body: [:], timeout: 10)
    }

    func fetchVoiceRuntime() async -> VoiceRuntimeStatus? {
        return await getJSON(path: "api/voice/runtime", as: VoiceRuntimeStatus.self, timeout: 6)
    }

    /// Fetches available companion chat models (`GET /api/companion/models`, optional `?refresh=1`).
    func fetchCompanionModels(refresh: Bool = false) async -> CompanionModelsResponse? {
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/companion/models"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        if refresh {
            comps.queryItems = [URLQueryItem(name: "refresh", value: "1")]
        }
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = refresh ? 12.0 : 6.0
        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try? JSONBridge.decoder.decode(CompanionModelsResponse.self, from: data)
        } catch {
            return nil
        }
    }

    /// Fetches isolated pet memory & read-only work knowledge vault summary (`GET /api/companion/memory`).
    func fetchCompanionMemory() async -> CompanionMemoryStatus? {
        return await getJSON(path: "api/companion/memory", as: CompanionMemoryStatus.self, timeout: 6.0)
    }

    /// Adds or updates a note in the isolated pet notebook (`POST /api/companion/profile/note`).
    func addCompanionProfileNote(text: String) async -> CompanionMemoryStatus? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = await postJSON(
            path: "api/companion/profile/note",
            body: ["text": trimmed],
            timeout: 6.0
        ) else {
            return nil
        }
        return try? JSONBridge.decoder.decode(CompanionMemoryStatus.self, from: data)
    }

    /// Deletes a note by ID from the isolated pet notebook (`DELETE /api/companion/profile/note/{id}`).
    func deleteCompanionProfileNote(id: String) async -> CompanionMemoryStatus? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              let encodedId = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/companion/profile/note/\(encodedId)"))
        req.httpMethod = "DELETE"
        req.timeoutInterval = 6.0
        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try? JSONBridge.decoder.decode(CompanionMemoryStatus.self, from: data)
        } catch {
            return nil
        }
    }

    /// Clears isolated pet memory (`POST /api/companion/profile/clear` with `{"scope": scope}`).
    /// Never touches any external work knowledge vault.
    func clearCompanionMemory(scope: String) async -> CompanionMemoryStatus? {
        let norm = scope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let resolvedScope: String
        switch norm {
        case "recent", "all":
            resolvedScope = norm
        default:
            resolvedScope = "profile"
        }
        guard let data = await postJSON(
            path: "api/companion/profile/clear",
            body: ["scope": resolvedScope],
            timeout: 6.0
        ) else {
            return nil
        }
        return try? JSONBridge.decoder.decode(CompanionMemoryStatus.self, from: data)
    }

    @discardableResult
    func startVoiceSetup(downloadModels: Bool = true, mirror: String = "auto") async -> VoiceRuntimeStatus? {
        let body: [String: Any] = [
            "downloadModels": downloadModels,
            "mirror": mirror
        ]
        return await postVoiceRuntimeAction(path: "api/voice/setup", body: body, timeout: 15)
    }

    @discardableResult
    func uninstallVoiceRuntime(removeModels: Bool = true, keepRuntime: Bool = false) async -> VoiceRuntimeStatus? {
        let body: [String: Any] = [
            "removeModels": removeModels,
            "keepRuntime": keepRuntime
        ]
        return await postVoiceRuntimeAction(path: "api/voice/uninstall", body: body, timeout: 30)
    }

    private func postVoiceRuntimeAction(path: String, body: [String: Any], timeout: TimeInterval) async -> VoiceRuntimeStatus? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData
        do {
            let (data, resp) = try await performDataRequest(req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let status = try? JSONBridge.decoder.decode(VoiceRuntimeStatus.self, from: data) {
                if (200...299).contains(code) || !status.error.isEmpty || status.state == "installing" {
                    return status
                }
                return VoiceRuntimeStatus(
                    installed: status.installed,
                    ready: status.ready,
                    state: "error",
                    step: status.step,
                    progress: status.progress,
                    message: status.message,
                    error: "HTTP \(code)",
                    platformBackend: status.platformBackend,
                    dataDir: status.dataDir,
                    venvPath: status.venvPath,
                    modelsDir: status.modelsDir,
                    diskUsageMB: status.diskUsageMB,
                    usingDevVenv: status.usingDevVenv
                )
            }
            if !(200...299).contains(code) {
                let errObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let errText = (errObj?["error"] as? String)
                    ?? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                return VoiceRuntimeStatus(
                    state: "error",
                    error: (errText?.isEmpty == false ? errText! : "HTTP \(code)")
                )
            }
            return nil
        } catch {
            return nil
        }
    }

    /// Transcribes trimmed 16kHz mono WAV via binary `audio/wav` POST (eliminating double Base64!).
    /// Automatically falls back to legacy JSON `{audioBase64}` only if an older daemon rejects binary `audio/wav`.
    func transcribeAudio(
        wavData: Data,
        backend: String,
        hotwords: [String],
        language: String = "zh",
        sessionId: String? = nil,
        source: String? = nil,
        speakerLock: Bool? = nil,
        timeout: TimeInterval = 8.0
    ) async -> VoiceTranscribeResponse? {
        // Keep hotwords concise (<= 15) so small local ASR models (0.6B) aren't over-biased
        let compactHotwords = Array(hotwords.prefix(15))
        let trimmedSessionId = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedSource = source?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 1. Preferred zero-Base64 binary upload
        if var comps = URLComponents(url: baseURL.appendingPathComponent("api/voice/transcribe"), resolvingAgainstBaseURL: false) {
            var q: [URLQueryItem] = [
                URLQueryItem(name: "backend", value: backend),
                URLQueryItem(name: "language", value: language),
                URLQueryItem(name: "trim_silence", value: "true")
            ]
            if !compactHotwords.isEmpty {
                q.append(URLQueryItem(name: "hotwords", value: compactHotwords.joined(separator: ",")))
            }
            if !trimmedSessionId.isEmpty {
                q.append(URLQueryItem(name: "session_id", value: trimmedSessionId))
            }
            if !trimmedSource.isEmpty {
                q.append(URLQueryItem(name: "source", value: trimmedSource))
            }
            if let lockOverride = speakerLock {
                q.append(URLQueryItem(name: "speaker_lock", value: lockOverride ? "true" : "false"))
            }
            comps.queryItems = q
            if let url = comps.url {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = timeout
                req.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
                if !trimmedSessionId.isEmpty {
                    req.setValue(trimmedSessionId, forHTTPHeaderField: "X-STT-Session-Id")
                }
                if !trimmedSource.isEmpty {
                    req.setValue(trimmedSource, forHTTPHeaderField: "X-STT-Source")
                }
                if let lockOverride = speakerLock {
                    req.setValue(lockOverride ? "true" : "false", forHTTPHeaderField: "X-STT-Speaker-Lock")
                }
                req.httpBody = wavData
                do {
                    let (data, resp) = try await performDataRequest(req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if (200...299).contains(code) {
                        return try? JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: data)
                    }
                    // If daemon explicitly rejected binary Content-Type (400/415), fall through to legacy JSON
                    if code != 400 && code != 415 {
                        return nil
                    }
                } catch {
                    return nil
                }
            }
        }

        // 2. Legacy JSON fallback for older daemon binaries
        var body: [String: Any] = [
            "audioBase64": wavData.base64EncodedString(),
            "backend": backend,
            "language": language,
            "hotwords": compactHotwords
        ]
        if !trimmedSessionId.isEmpty {
            body["session_id"] = trimmedSessionId
            body["sessionId"] = trimmedSessionId
        }
        if !trimmedSource.isEmpty {
            body["source"] = trimmedSource
        }
        guard let data = await postJSON(path: "api/voice/transcribe", body: body, timeout: timeout) else {
            return nil
        }
        return try? JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: data)
    }

    /// Lightweight live neural VAD + first-speaker verification probe (`POST /api/voice/speaker/probe`).
    /// Accepts raw 16kHz mono PCM16 (`audio/pcm`) with query parameters and short timeout.
    func probeSpeaker(
        pcm16Data: Data,
        sampleRate: Int = 16000,
        sessionId: String,
        mode: String,
        allowEnroll: Bool = false,
        neuralVad: Bool = true,
        speakerLock: Bool = true,
        timeout: TimeInterval = 0.55
    ) async -> SpeakerProbeResponse? {
        guard !pcm16Data.isEmpty else { return nil }
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/voice/speaker/probe"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        let trimmedSid = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        let normMode = AppConfig.normalizeSpeakerLockMode(mode)
        var q: [URLQueryItem] = [
            URLQueryItem(name: "sample_rate", value: String(max(8000, sampleRate))),
            URLQueryItem(name: "mode", value: normMode),
            URLQueryItem(name: "allow_enroll", value: allowEnroll ? "true" : "false"),
            URLQueryItem(name: "neural_vad", value: neuralVad ? "true" : "false"),
            URLQueryItem(name: "speaker_lock", value: speakerLock ? "true" : "false")
        ]
        if !trimmedSid.isEmpty {
            q.append(URLQueryItem(name: "session_id", value: trimmedSid))
        }
        comps.queryItems = q
        guard let url = comps.url else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("audio/pcm", forHTTPHeaderField: "Content-Type")
        if !trimmedSid.isEmpty {
            req.setValue(trimmedSid, forHTTPHeaderField: "X-STT-Session-Id")
        }
        req.setValue(normMode, forHTTPHeaderField: "X-STT-Lock-Mode")
        req.setValue(allowEnroll ? "true" : "false", forHTTPHeaderField: "X-STT-Allow-Enroll")
        req.setValue(neuralVad ? "true" : "false", forHTTPHeaderField: "X-STT-Neural-Vad")
        req.setValue(speakerLock ? "true" : "false", forHTTPHeaderField: "X-STT-Speaker-Lock")
        req.httpBody = pcm16Data

        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try? JSONBridge.decoder.decode(SpeakerProbeResponse.self, from: data)
        } catch {
            return nil
        }
    }

    /// Resets the first-speaker voiceprint lock (`POST /api/voice/speaker/reset`).
    @discardableResult
    func resetSpeakerLock(sessionId: String?, reason: String) async -> Bool {
        var body: [String: Any] = ["reason": reason]
        if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            body["session_id"] = sid
            body["sessionId"] = sid
        }
        guard let data = await postJSON(path: "api/voice/speaker/reset", body: body, timeout: 2.5) else {
            return false
        }
        if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let ok = obj["ok"] as? Bool {
            return ok
        }
        return true
    }

    /// Queries the current speaker-lock / neural VAD status (`GET /api/voice/speaker/status`).
    func fetchSpeakerStatus(sessionId: String?) async -> SpeakerStatusResponse? {
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/voice/speaker/status"),
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        if let sid = sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            comps.queryItems = [URLQueryItem(name: "session_id", value: sid)]
        }
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 3.0
        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try? JSONBridge.decoder.decode(SpeakerStatusResponse.self, from: data)
        } catch {
            return nil
        }
    }

    /// Queries the persistent owner voiceprint metadata (`GET /api/voice/speaker/owner/status`).
    func fetchOwnerVoiceprintStatus() async -> OwnerVoiceprintStatus? {
        return await getJSON(path: "api/voice/speaker/owner/status", as: OwnerVoiceprintStatus.self, timeout: 4.0)
    }

    /// Enrolls (or replaces/appends) the persistent owner voiceprint via raw 16kHz mono WAV upload
    /// (`POST /api/voice/speaker/owner/enroll`).
    func enrollOwnerVoiceprint(
        wavData: Data,
        sampleRate: Int = 16000,
        append: Bool = false,
        minSpeechSec: Double = 3.0
    ) async -> OwnerEnrollResult {
        guard !wavData.isEmpty else {
            return OwnerEnrollResult(ok: false, code: "empty_audio", error: "录音数据为空，请重新录制")
        }
        guard var comps = URLComponents(
            url: baseURL.appendingPathComponent("api/voice/speaker/owner/enroll"),
            resolvingAgainstBaseURL: false
        ) else {
            return OwnerEnrollResult(ok: false, code: "invalid_url", error: "无效的本地服务地址")
        }
        comps.queryItems = [
            URLQueryItem(name: "sample_rate", value: String(max(8000, sampleRate))),
            URLQueryItem(name: "append", value: append ? "true" : "false"),
            URLQueryItem(name: "min_speech_sec", value: String(format: "%.1f", max(1.0, minSpeechSec)))
        ]
        guard let url = comps.url else {
            return OwnerEnrollResult(ok: false, code: "invalid_url", error: "无效的本地服务地址")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 28.0
        req.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        req.httpBody = wavData

        do {
            let (data, resp) = try await performDataRequest(req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) {
                if let status = try? JSONBridge.decoder.decode(OwnerVoiceprintStatus.self, from: data), status.ok {
                    return OwnerEnrollResult(
                        ok: true,
                        status: status,
                        code: nil,
                        error: nil,
                        speechSec: status.speechSec
                    )
                }
            }

            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let errCode = (obj["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let errMsg = (obj["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let spSec = (obj["speechSec"] as? Double)
                    ?? (obj["speech_sec"] as? Double)
                    ?? (obj["speechSec"] as? NSNumber)?.doubleValue
                    ?? (obj["speech_sec"] as? NSNumber)?.doubleValue
                return OwnerEnrollResult(
                    ok: false,
                    status: nil,
                    code: (errCode?.isEmpty == false) ? errCode : (code == 503 ? "unavailable" : "http_\(code)"),
                    error: (errMsg?.isEmpty == false) ? errMsg : "声纹录入失败（HTTP \(code)）",
                    speechSec: spSec
                )
            }

            let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OwnerEnrollResult(
                ok: false,
                status: nil,
                code: code == 503 ? "unavailable" : "http_\(code)",
                error: (rawText?.isEmpty == false) ? rawText : "声纹录入失败（HTTP \(code)）",
                speechSec: nil
            )
        } catch {
            return OwnerEnrollResult(
                ok: false,
                status: nil,
                code: "network_error",
                error: error.localizedDescription,
                speechSec: nil
            )
        }
    }

    /// Deletes the persisted owner voiceprint (`DELETE /api/voice/speaker/owner`).
    @discardableResult
    func deleteOwnerVoiceprint() async -> Bool {
        var req = URLRequest(url: baseURL.appendingPathComponent("api/voice/speaker/owner"))
        req.httpMethod = "DELETE"
        req.timeoutInterval = 6.0
        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return false
            }
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let ok = obj["ok"] as? Bool {
                return ok
            }
            return true
        } catch {
            return false
        }
    }

    /// Short-input Dictation endpoint (`POST /api/voice/dictation`):
    /// prefers binary WAV upload with foreground context headers/query, or JSON text fallback.
    func sendDictation(
        wavData: Data?,
        text: String? = nil,
        activeApp: String = "",
        activeBundleID: String = "",
        windowTitle: String = "",
        routeHint: String = "type",
        backend: String = "qwen3_asr",
        language: String = "zh",
        hotwords: [String] = [],
        timeout: TimeInterval = 12.0
    ) async -> VoiceDictationResponse? {
        let compactHotwords = Array(hotwords.prefix(15))

        if let wav = wavData, !wav.isEmpty,
           var comps = URLComponents(url: baseURL.appendingPathComponent("api/voice/dictation"), resolvingAgainstBaseURL: false) {
            var q: [URLQueryItem] = [
                URLQueryItem(name: "backend", value: backend),
                URLQueryItem(name: "language", value: language),
                URLQueryItem(name: "route_hint", value: routeHint)
            ]
            if !activeApp.isEmpty { q.append(URLQueryItem(name: "active_app", value: activeApp)) }
            if !activeBundleID.isEmpty { q.append(URLQueryItem(name: "active_bundle_id", value: activeBundleID)) }
            if !windowTitle.isEmpty { q.append(URLQueryItem(name: "window_title", value: String(windowTitle.prefix(120)))) }
            if !compactHotwords.isEmpty { q.append(URLQueryItem(name: "hotwords", value: compactHotwords.joined(separator: ","))) }
            if let draft = text, !draft.isEmpty { q.append(URLQueryItem(name: "draft_text", value: draft)) }
            comps.queryItems = q
            if let url = comps.url {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = timeout
                req.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
                req.httpBody = wav
                if let (data, resp) = try? await performDataRequest(req),
                   let http = resp as? HTTPURLResponse {
                    if (200...299).contains(http.statusCode),
                       let decoded = try? JSONBridge.decoder.decode(VoiceDictationResponse.self, from: data) {
                        return decoded
                    }
                    if http.statusCode != 400 && http.statusCode != 415 {
                        return nil
                    }
                }
            }
        }

        var body: [String: Any] = [
            "active_app": activeApp,
            "activeApp": activeApp,
            "active_bundle_id": activeBundleID,
            "window_title": String(windowTitle.prefix(120)),
            "windowTitle": String(windowTitle.prefix(120)),
            "route_hint": routeHint,
            "routeHint": routeHint,
            "backend": backend,
            "language": language,
            "hotwords": compactHotwords
        ]
        if let text = text, !text.isEmpty {
            body["text"] = text
        }
        if let wav = wavData, !wav.isEmpty {
            body["audio_b64"] = wav.base64EncodedString()
            body["audioBase64"] = wav.base64EncodedString()
        }
        guard let data = await postJSON(path: "api/voice/dictation", body: body, timeout: timeout) else {
            return nil
        }
        return try? JSONBridge.decoder.decode(VoiceDictationResponse.self, from: data)
    }

    /// Semantic End-of-Turn detection (`POST /api/voice/turn-detect`).
    /// Uses a strict short timeout so endpointing stays snappy even if backend is busy.
    func detectTurnEnd(
        pcm16Data: Data?,
        sampleRate: Int = 16000,
        partialText: String,
        silenceMs: Int,
        timeout: TimeInterval = 0.9
    ) async -> VoiceTurnDetectResponse? {
        if let pcm = pcm16Data, !pcm.isEmpty,
           var comps = URLComponents(url: baseURL.appendingPathComponent("api/voice/turn-detect"), resolvingAgainstBaseURL: false) {
            comps.queryItems = [
                URLQueryItem(name: "sample_rate", value: String(sampleRate)),
                URLQueryItem(name: "partial_text", value: partialText),
                URLQueryItem(name: "silence_ms", value: String(max(0, silenceMs)))
            ]
            if let url = comps.url {
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                req.timeoutInterval = timeout
                req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                req.httpBody = pcm
                if let (data, resp) = try? await performDataRequest(req),
                   let http = resp as? HTTPURLResponse {
                    if (200...299).contains(http.statusCode),
                       let decoded = try? JSONBridge.decoder.decode(VoiceTurnDetectResponse.self, from: data) {
                        return decoded
                    }
                    if http.statusCode != 400 && http.statusCode != 415 {
                        return nil
                    }
                }
            }
        }

        var body: [String: Any] = [
            "sample_rate": sampleRate,
            "sampleRate": sampleRate,
            "partial_text": partialText,
            "partialText": partialText,
            "silence_ms": max(0, silenceMs),
            "silenceMs": max(0, silenceMs)
        ]
        if let pcm = pcm16Data, !pcm.isEmpty {
            let b64 = pcm.base64EncodedString()
            body["audio_b64"] = b64
            body["audio_base64"] = b64
        }
        guard let data = await postJSON(path: "api/voice/turn-detect", body: body, timeout: timeout) else {
            return nil
        }
        return try? JSONBridge.decoder.decode(VoiceTurnDetectResponse.self, from: data)
    }

    /// Fetches voice provider statuses & masked configs (`GET /api/voice/providers`).
    func fetchVoiceProviders() async -> VoiceProviderStatus? {
        return await getJSON(path: "api/voice/providers", as: VoiceProviderStatus.self, timeout: 6)
    }

    /// Tests connectivity for a configured voice provider (`POST /api/voice/providers/test`).
    /// Preserves non-2xx JSON error bodies (HTTP 400 / 502) so real backend diagnostics are surfaced.
    func testVoiceProvider(providerId: String) async -> (ok: Bool, message: String) {
        let body: [String: Any] = [
            "provider": providerId,
            "provider_id": providerId,
            "id": providerId
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else {
            return (false, "请求编码失败")
        }
        var req = URLRequest(url: baseURL.appendingPathComponent("api/voice/providers/test"))
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData

        do {
            let (data, resp) = try await performDataRequest(req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let ok = ((obj["ok"] as? Bool) ?? false) && (200...299).contains(code)
                let msg = (obj["message"] as? String)
                    ?? (obj["error"] as? String)
                    ?? (ok ? "连通性测试通过" : "连通性测试未通过（HTTP \(code)）")
                return (ok, msg)
            }
            if (200...299).contains(code) {
                return (true, "连通性测试通过")
            }
            let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, (rawText?.isEmpty == false) ? rawText! : "连通性测试失败（HTTP \(code)）")
        } catch {
            return (false, "测试连通性失败：\(error.localizedDescription)")
        }
    }

    func auditionVoice(voiceId: String, emotion: String, text: String) async -> Bool {
        let body: [String: Any] = [
            "voiceId": voiceId,
            "emotion": emotion,
            "text": text
        ]
        return await postJSON(path: "api/voice/audition", body: body, timeout: 45) != nil
    }

    @discardableResult
    func speak(
        text: String,
        voiceId: String,
        emotion: String = "happy",
        interrupt: Bool = true,
        fallbackCue: Bool = true
    ) async -> Bool {
        let body: [String: Any] = [
            "text": text,
            "voiceId": voiceId,
            "emotion": emotion,
            "interrupt": interrupt,
            "fallbackCue": fallbackCue
        ]
        return await postJSON(path: "api/voice/speak", body: body, timeout: 30) != nil
    }

    func sendInteract(action: String, appName: String? = nil, count: Int = 1) async {
        var body: [String: Any] = [
            "action": action,
            "count": count
        ]
        if let appName = appName {
            body["appName"] = appName
        }
        _ = await postJSON(path: "api/interact", body: body, timeout: 6)
    }

    @discardableResult
    func sendSystemEvent(
        eventType: String,
        detail: String = "",
        severity: String = "info",
        inMeeting: Bool = false,
        topProcess: String? = nil,
        metrics: SystemMetrics? = nil,
        force: Bool = false
    ) async -> SystemEventResponse? {
        var body: [String: Any] = [
            "eventType": eventType,
            "detail": detail,
            "severity": severity,
            "inMeeting": inMeeting,
            "force": force
        ]
        if let topProcess = topProcess, !topProcess.isEmpty {
            body["topProcess"] = topProcess
        }
        if let m = metrics {
            body["snapshot"] = Self.makeSnapshotPayload(from: m, inMeetingOverride: inMeeting, topProcess: topProcess)
        } else {
            body["snapshot"] = ["inMeeting": inMeeting]
        }
        guard let data = await postJSON(path: "api/system/event", body: body, timeout: 6) else { return nil }
        return try? JSONBridge.decoder.decode(SystemEventResponse.self, from: data)
    }

    func sendSystemSnapshot(_ metrics: SystemMetrics) async {
        let body = Self.makeSnapshotPayload(from: metrics, inMeetingOverride: metrics.inMeeting, topProcess: metrics.topProcesses.first?.name)
        _ = await postJSON(path: "api/system/snapshot", body: body, timeout: 4)
    }

    private static func makeSnapshotPayload(from m: SystemMetrics, inMeetingOverride: Bool, topProcess: String?) -> [String: Any] {
        var snap: [String: Any] = [
            "cpuPercent": Double(m.cpuPercent),
            "memPercent": Double(m.memoryPercent),
            "thermalState": m.thermalState,
            "batteryPercent": m.batteryPercent,
            "pluggedIn": m.isPluggedIn,
            "networkOnline": m.isOnline,
            "inMeeting": inMeetingOverride,
            "foregroundApp": m.activeAppName,
            "foregroundScene": m.activeScene,
            "mood": m.mood
        ]
        if let tp = topProcess, !tp.isEmpty {
            snap["topProcess"] = tp
        }
        return snap
    }

    @discardableResult
    func startShowcase(stepMs: Int? = nil) async -> ShowcaseResponse? {
        var body: [String: Any] = [:]
        if let stepMs = stepMs {
            body["stepMs"] = stepMs
        }
        guard let data = await postJSON(path: "api/showcase/start", body: body, timeout: 6) else { return nil }
        return try? JSONBridge.decoder.decode(ShowcaseResponse.self, from: data)
    }

    @discardableResult
    func stopShowcase() async -> ShowcaseResponse? {
        guard let data = await postJSON(path: "api/showcase/stop", body: [:], timeout: 5) else { return nil }
        return try? JSONBridge.decoder.decode(ShowcaseResponse.self, from: data)
    }

    func resolveApproval(requestId: String, decision: String) async -> Bool {
        let encodedId = requestId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? requestId
        let body: [String: Any] = ["decision": decision]
        return await postJSON(path: "api/approval/\(encodedId)", body: body, timeout: 5) != nil
    }

    @discardableResult
    func refreshQuota() async -> QuotaData? {
        guard let data = await postJSON(path: "api/quota/refresh", body: [:], timeout: 15) else { return nil }
        if let q = try? JSONBridge.decoder.decode(QuotaData.self, from: data) {
            return q
        }
        struct Wrapped: Decodable { let quota: QuotaData? }
        return (try? JSONBridge.decoder.decode(Wrapped.self, from: data))?.quota
    }

    func ackCompletedTasks() async {
        _ = await postJSON(path: "api/tasks/ack", body: [:], timeout: 4)
    }

    func fetchAgentsRaw() async -> Data? {
        return await getRaw(path: "api/agents", timeout: 6)
    }

    func mutateAgentRaw(agentId: String, action: String) async -> (ok: Bool, statusCode: Int, data: Data?) {
        let safeAgent = agentId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? agentId
        let safeAction = (action == "uninstall") ? "uninstall" : "install"
        var req = URLRequest(url: baseURL.appendingPathComponent("api/agents/\(safeAgent)/\(safeAction)"))
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)
        do {
            let (data, resp) = try await performDataRequest(req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return ((200...299).contains(code), code, data)
        } catch {
            return (false, 0, nil)
        }
    }

    private static func decodeConfig(from data: Data) -> AppConfig? {
        if let cfg = try? JSONBridge.decoder.decode(AppConfig.self, from: data) {
            return cfg
        }
        struct Wrapped: Decodable { let config: AppConfig? }
        return (try? JSONBridge.decoder.decode(Wrapped.self, from: data))?.config
    }

    func downloadAudio(urlString: String) async -> Data? {
        let targetURL: URL
        if urlString.hasPrefix("http://") || urlString.hasPrefix("https://") {
            guard let parsed = URL(string: urlString),
                  parsed.scheme == baseURL.scheme,
                  parsed.host == baseURL.host,
                  parsed.port == baseURL.port else {
                return nil
            }
            targetURL = parsed
        } else {
            guard !urlString.contains("://") else { return nil }
            let trimmed = urlString.hasPrefix("/") ? String(urlString.dropFirst()) : urlString
            guard !trimmed.isEmpty, !trimmed.contains("..") else { return nil }
            targetURL = baseURL.appendingPathComponent(trimmed)
        }

        var req = URLRequest(url: targetURL)
        req.timeoutInterval = 12
        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    // MARK: - Internal HTTP Helpers

    private func getRaw(path: String, timeout: TimeInterval = 6) async -> Data? {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private func getJSON<T: Decodable>(path: String, as type: T.Type, timeout: TimeInterval = 6) async -> T? {
        guard let data = await getRaw(path: path, timeout: timeout) else { return nil }
        return try? JSONBridge.decoder.decode(T.self, from: data)
    }

    private func postJSON(path: String, body: [String: Any], timeout: TimeInterval = 8) async -> Data? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        return await postRawJSON(path: path, jsonData: jsonData, timeout: timeout)
    }

    private func postRawJSON(path: String, jsonData: Data, timeout: TimeInterval = 8) async -> Data? {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = jsonData
        do {
            let (data, resp) = try await performDataRequest(req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }
}
