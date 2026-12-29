import XCTest
import WebKit
@testable import AgyPetApp

final class CoreBridgeAndSecurityTests: XCTestCase {

    // MARK: - Deterministic Mock URLProtocol

    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        struct Record: Sendable {
            let method: String
            let path: String
            let authorization: String?
        }

        private final class State: @unchecked Sendable {
            let lock = NSLock()
            var records: [Record] = []
            var handler: (@Sendable (URLRequest, Int) -> (Int, [String: String], Data))?
        }

        private static let state = State()

        static func configure(_ handler: @escaping @Sendable (URLRequest, Int) -> (Int, [String: String], Data)) {
            state.lock.lock()
            state.records.removeAll()
            state.handler = handler
            state.lock.unlock()
        }

        static func records() -> [Record] {
            state.lock.lock()
            defer { state.lock.unlock() }
            return state.records
        }

        static func makeSessionConfiguration() -> URLSessionConfiguration {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [StubURLProtocol.self]
            return cfg
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let idx: Int
            let handler: (@Sendable (URLRequest, Int) -> (Int, [String: String], Data))?
            Self.state.lock.lock()
            idx = Self.state.records.count
            Self.state.records.append(Record(
                method: request.httpMethod ?? "GET",
                path: request.url?.path ?? "",
                authorization: request.value(forHTTPHeaderField: "Authorization")
            ))
            handler = Self.state.handler
            Self.state.lock.unlock()

            let (code, headers, body) = handler?(request, idx) ?? (200, ["Content-Type": "application/json"], Data("{\"ok\":true}".utf8))
            let url = request.url ?? URL(string: "http://127.0.0.1:17388/")!
            var finalHeaders = headers
            if finalHeaders["Content-Type"] == nil {
                finalHeaders["Content-Type"] = "application/json"
            }
            let resp = HTTPURLResponse(url: url, statusCode: code, httpVersion: "HTTP/1.1", headerFields: finalHeaders)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    // MARK: - Fake WKURLSchemeTask

    private final class FakeSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        private(set) var response: URLResponse?
        private(set) var receivedData = Data()
        private(set) var finished = false
        private(set) var failedError: Error?
        var onFinish: (() -> Void)?

        init(url: URL, method: String = "GET", headers: [String: String] = [:]) {
            var req = URLRequest(url: url)
            req.httpMethod = method
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            self.request = req
            super.init()
        }

        func didReceive(_ response: URLResponse) {
            self.response = response
        }

        func didReceive(_ data: Data) {
            self.receivedData.append(data)
        }

        func didFinish() {
            self.finished = true
            onFinish?()
        }

        func didFailWithError(_ error: Error) {
            self.failedError = error
            onFinish?()
        }
    }

    // MARK: - Helper for isolated auth.token

    private func withTempAuthToken(_ initial: String, body: (URL) throws -> Void) rethrows {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agypet-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tokenURL = dir.appendingPathComponent("auth.token")
        let oldVal = getenv("AGY_PET_AUTH_TOKEN_PATH").map { String(cString: $0) }
        try? initial.write(to: tokenURL, atomically: true, encoding: .utf8)
        setenv("AGY_PET_AUTH_TOKEN_PATH", tokenURL.path, 1)
        _ = DaemonAuthTokenStore.shared.currentToken(forceReload: true)
        defer {
            if let old = oldVal {
                setenv("AGY_PET_AUTH_TOKEN_PATH", old, 1)
            } else {
                unsetenv("AGY_PET_AUTH_TOKEN_PATH")
            }
            try? FileManager.default.removeItem(at: dir)
        }
        try body(tokenURL)
    }

    // MARK: - 1. AgyPetSchemeHandler Tests

    @MainActor
    func testSchemeHandlerRejectsForeignOriginAndPathTraversal() {
        let handler = AgyPetSchemeHandler(
            daemonBaseURL: URL(string: "http://127.0.0.1:17388")!,
            sessionConfiguration: StubURLProtocol.makeSessionConfiguration()
        )
        let dummyWebView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())

        let blockedURLs = [
            URL(string: "https://evil.example/api/health")!,
            URL(string: "agypet://evil/settings.html")!,
            URL(string: "agypet://app/../../etc/passwd")!,
            URL(string: "agypet://app/%2e%2e/secret")!,
            URL(string: "agypet://app/sub\\..\\secret")!,
        ]

        for url in blockedURLs {
            let task = FakeSchemeTask(url: url)
            handler.webView(dummyWebView, start: task)
            XCTAssertTrue(task.finished, "Expected immediate finish for \(url)")
            let status = (task.response as? HTTPURLResponse)?.statusCode
            XCTAssertEqual(status, 403, "Expected 403 for \(url), got \(String(describing: status))")
        }
    }

    @MainActor
    func testSchemeHandlerProxiesAndRetriesOn401WithReloadedToken() {
        withTempAuthToken("stale-token") { tokenURL in
            StubURLProtocol.configure { _, attempt in
                if attempt == 0 {
                    // Simulate rotated token written to disk before retry
                    try? "fresh-token".write(to: tokenURL, atomically: true, encoding: .utf8)
                    return (401, [:], Data("{\"error\":\"unauthorized\"}".utf8))
                }
                return (200, [:], Data("{\"ok\":true,\"retried\":true}".utf8))
            }

            let handler = AgyPetSchemeHandler(
                daemonBaseURL: URL(string: "http://127.0.0.1:17388")!,
                sessionConfiguration: StubURLProtocol.makeSessionConfiguration()
            )
            let dummyWebView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let task = FakeSchemeTask(
                url: URL(string: "agypet://app/api/config")!,
                headers: ["Authorization": "Bearer spoofed-by-js", "Origin": "https://evil.example"]
            )
            let exp = expectation(description: "scheme proxy completed")
            task.onFinish = { exp.fulfill() }
            handler.webView(dummyWebView, start: task)
            wait(for: [exp], timeout: 5.0)

            let http = task.response as? HTTPURLResponse
            XCTAssertEqual(http?.statusCode, 200)
            XCTAssertEqual(http?.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), AgyPetSchemeHandler.origin)

            let recs = StubURLProtocol.records()
            XCTAssertEqual(recs.count, 2, "Expected 1 initial request + 1 retry after 401")
            XCTAssertEqual(recs[0].authorization, "Bearer stale-token", "JS Authorization header must be stripped")
            XCTAssertEqual(recs[1].authorization, "Bearer fresh-token", "Retry must use reloaded auth.token")
        }
    }

    // MARK: - 2. DaemonClient Lifecycle & Shutdown Tests

    func testDaemonClientShutdownIsIdempotentAndPostsShutdown() {
        StubURLProtocol.configure { _, _ in
            (200, [:], Data("{\"ok\":true}".utf8))
        }
        let client = DaemonClient(
            baseURLString: "http://127.0.0.1:17388",
            sessionConfiguration: StubURLProtocol.makeSessionConfiguration()
        )
        client.shutdownManagedDaemonSync()
        client.shutdownManagedDaemonSync()

        let shutdownCalls = StubURLProtocol.records().filter { $0.method == "POST" && $0.path == "/api/shutdown" }
        XCTAssertEqual(shutdownCalls.count, 1, "shutdownManagedDaemonSync must send POST /api/shutdown exactly once")
    }

    func testDaemonClientEnsureDaemonKeepsOwnedHealthyDaemon() async {
        let myPID = Int(ProcessInfo.processInfo.processIdentifier)
        let healthJSON = "{\"ok\":true,\"version\":\"0.2.1\",\"pid\":9999,\"parentPid\":\(myPID),\"exePath\":\"/tmp/agy-petd\"}"
        StubURLProtocol.configure { req, _ in
            if req.url?.path == "/api/health" {
                return (200, [:], Data(healthJSON.utf8))
            }
            return (200, [:], Data("{\"ok\":true}".utf8))
        }
        let client = DaemonClient(
            baseURLString: "http://127.0.0.1:17388",
            sessionConfiguration: StubURLProtocol.makeSessionConfiguration()
        )
        client.launchPlanResolver = {
            DaemonClient.DaemonLaunchPlan(
                executableURL: URL(fileURLWithPath: "/tmp/agy-petd"),
                arguments: [],
                workingDirectoryURL: nil
            )
        }
        let health = await client.ensureDaemonRunning()
        XCTAssertEqual(health?.ok, true)
        XCTAssertEqual(health?.parentPid, myPID)
        let shutdowns = StubURLProtocol.records().filter { $0.path == "/api/shutdown" }
        XCTAssertEqual(shutdowns.count, 0, "Must not shut down already-owned matching daemon")
    }

    // MARK: - 3. DictationInjector Sensitivity Guards

    @MainActor
    func testDictationInjectorBlocksSensitiveAppsAndPasswordFields() {
        let sensitiveBundles = [
            ("com.1password.1password", "1Password"),
            ("com.agilebits.onepassword7", "1Password 7"),
            ("com.apple.keychainaccess", "Keychain Access"),
            ("com.apple.passwords", "Passwords"),
            ("com.bitwarden.desktop", "Bitwarden"),
            ("org.keepassxc.keepassxc", "KeePassXC"),
            ("com.apple.securityagent", "SecurityAgent"),
        ]
        for (bundle, name) in sensitiveBundles {
            let res = DictationInjector.evaluateSensitivity(bundleID: bundle, appName: name)
            XCTAssertTrue(res.blocked, "Expected \(bundle) to be blocked")
            XCTAssertNotNil(res.reason)
        }

        // Password field inside an otherwise allowed editor/browser must be blocked.
        let secureRole = DictationInjector.evaluateSensitivity(
            bundleID: "com.google.chrome",
            appName: "Chrome",
            focusedRole: "AXSecureTextField"
        )
        XCTAssertTrue(secureRole.blocked)

        let secureSubrole = DictationInjector.evaluateSensitivity(
            bundleID: "com.microsoft.vscode",
            appName: "VS Code",
            focusedRole: "AXTextField",
            focusedSubrole: "AXSecureTextField"
        )
        XCTAssertTrue(secureSubrole.blocked)

        // Normal editable field in Notes must be allowed.
        let allowed = DictationInjector.evaluateSensitivity(
            bundleID: "com.apple.notes",
            appName: "Notes",
            focusedRole: "AXTextArea"
        )
        XCTAssertFalse(allowed.blocked)
        XCTAssertNil(allowed.reason)

        // Empty dictation text must fail gracefully.
        let injector = DictationInjector()
        let emptyOutcome = injector.injectText("   \n  ")
        if case .failed = emptyOutcome {
            // expected
        } else {
            XCTFail("Expected .failed for empty text, got \(emptyOutcome)")
        }
    }

    // MARK: - 4. AudioManager Mute Gate & Barge-In

    @MainActor
    func testAudioManagerMuteGateDropsEventsAndBargeInClearsQueue() {
        let daemon = DaemonClient(
            baseURLString: "http://127.0.0.1:17388",
            sessionConfiguration: StubURLProtocol.makeSessionConfiguration()
        )
        let manager = AudioManager(daemon: daemon)
        var speakingEvents: [Bool] = []
        manager.onSpeakingChanged = { speaking, _ in
            speakingEvents.append(speaking)
        }

        // Mute gate silently drops incoming audio events.
        manager.isMuted = true
        manager.enqueue(AudioPlayEvent(id: "m1", url: "/audio/m1.wav"))
        XCTAssertFalse(manager.isBusy)
        XCTAssertEqual(manager.playbackState.queuedCount, 0)
        XCTAssertNil(manager.playbackState.activeAudioID)

        // Unmute and enqueue multiple clips, then bargeIn clears everything cleanly.
        StubURLProtocol.configure { _, _ in
            // Delay/invalid payload isn't needed; bargeIn runs synchronously before download finishes.
            (200, [:], Data())
        }
        manager.isMuted = false
        manager.enqueue(AudioPlayEvent(id: "a1", url: "/audio/a1.wav"))
        manager.enqueue(AudioPlayEvent(id: "a2", url: "/audio/a2.wav"))
        manager.enqueue(AudioPlayEvent(id: "a3", url: "/audio/a3.wav"))
        XCTAssertTrue(manager.isBusy)
        XCTAssertEqual(manager.playbackState.queuedCount, 2)

        manager.bargeIn()
        XCTAssertFalse(manager.isBusy)
        XCTAssertEqual(manager.playbackState.queuedCount, 0)
        XCTAssertNil(manager.playbackState.activeAudioID)
        XCTAssertFalse(manager.playbackState.isPlaying)
        XCTAssertEqual(speakingEvents.last, false)

        // Muting while busy triggers bargeIn automatically.
        manager.enqueue(AudioPlayEvent(id: "b1", url: "/audio/b1.wav"))
        manager.enqueue(AudioPlayEvent(id: "b2", url: "/audio/b2.wav"))
        XCTAssertTrue(manager.isBusy)
        manager.isMuted = true
        XCTAssertFalse(manager.isBusy)
        XCTAssertEqual(manager.playbackState.queuedCount, 0)
    }
}
