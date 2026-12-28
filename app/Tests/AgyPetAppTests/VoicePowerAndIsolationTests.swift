import XCTest
import AVFoundation
import Darwin
@testable import AgyPetApp

final class VoicePowerAndIsolationTests: XCTestCase {

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T

        init(_ value: T) {
            self.value = value
        }

        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.lock()
            defer { lock.unlock() }
            return body(&value)
        }

        var current: T {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    private func makeSynthetic16kMonoPCMBuffer(
        amplitude: Float,
        frequencyHz: Double = 440.0,
        frameCount: Int = 320,
        phaseOffset: inout Double
    ) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000.0,
            channels: 1,
            interleaved: false
        )!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let samples = buffer.floatChannelData![0]
        let twoPiOverSR = (2.0 * Double.pi * frequencyHz) / 16000.0
        for i in 0..<frameCount {
            samples[i] = amplitude * Float(sin(phaseOffset))
            phaseOffset += twoPiOverSR
        }
        return buffer
    }

    private func waitUntil(
        timeout: TimeInterval,
        pollIntervalNs: UInt64 = 15_000_000,
        _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return condition()
    }

    // MARK: - 1. VPIO Policy & Low-Power Watch Lifecycle

    func testShouldEnableVPIOPolicyMatrix() {
        XCTAssertEqual(VoiceSessionEngine.lowPowerWatchSilenceSec, 45.0)
        XCTAssertEqual(VoiceSessionEngine.hibernateSilenceSec, 90.0)

        // Built-in speaker+mic: enabled during active capture or any playback, disabled in silent lowPowerWatch
        XCTAssertTrue(VoiceSessionEngine.shouldEnableVPIO(
            topology: .builtInSpeakerAndMic,
            micGuardState: .active,
            isPlaybackActive: false
        ))
        XCTAssertTrue(VoiceSessionEngine.shouldEnableVPIO(
            topology: .builtInSpeakerAndMic,
            micGuardState: .active,
            isPlaybackActive: true
        ))
        XCTAssertFalse(VoiceSessionEngine.shouldEnableVPIO(
            topology: .builtInSpeakerAndMic,
            micGuardState: .lowPowerWatch,
            isPlaybackActive: false
        ))
        XCTAssertTrue(VoiceSessionEngine.shouldEnableVPIO(
            topology: .builtInSpeakerAndMic,
            micGuardState: .lowPowerWatch,
            isPlaybackActive: true
        ))
        // One-way speaker-only playback (no mic tap / full-duplex capture) must NEVER enable VPIO
        // so CoreAudio mic hardware is not opened during autonomous task reports.
        XCTAssertFalse(VoiceSessionEngine.shouldEnableVPIO(
            topology: .builtInSpeakerAndMic,
            micGuardState: .active,
            isPlaybackActive: true,
            isInputCaptureNeeded: false
        ))

        // Non-built-in topologies always keep VPIO disabled
        for topo in [
            VoiceSessionEngine.AudioTopology.bluetoothHeadset,
            .wiredHeadphones,
            .heterogeneous
        ] {
            XCTAssertFalse(VoiceSessionEngine.shouldEnableVPIO(
                topology: topo,
                micGuardState: .active,
                isPlaybackActive: false
            ))
            XCTAssertFalse(VoiceSessionEngine.shouldEnableVPIO(
                topology: topo,
                micGuardState: .lowPowerWatch,
                isPlaybackActive: true
            ))
        }
    }

    func testLowPowerWatchAt15sDisablesVPIOAndSpeechWakeupRestoresWithoutExtraRebuild() async {
        let engine = VoiceSessionEngine(disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let vpioTransitions = LockedBox<[Bool]>([])
        engine.vpioTransitionHookForTesting = { enabled in
            vpioTransitions.withLock { $0.append(enabled) }
        }

        let watchWakeCount = LockedBox<Int>(0)
        engine.onWatchSpeechDetected = {
            watchWakeCount.withLock { $0 += 1 }
        }

        let startRes = await engine.startInputCapture(keepAliveForDuplex: true) { _ in }
        if case .failure(let err) = startRes {
            XCTFail("startInputCapture failed unexpectedly: \(err)")
        }
        XCTAssertEqual(vpioTransitions.current, [true])

        // Normal conversation turn transition (detach consumer keeping duplex alive -> re-attach)
        // must NOT toggle or rebuild VPIO.
        engine.detachInputConsumer(stopEngineIfIdle: false)
        let restartRes = await engine.startInputCapture(keepAliveForDuplex: true) { _ in }
        if case .failure(let err) = restartRes {
            XCTFail("second startInputCapture failed unexpectedly: \(err)")
        }
        XCTAssertEqual(vpioTransitions.current, [true], "Normal turns must not toggle VPIO")

        let baseUptime = ProcessInfo.processInfo.systemUptime
        engine.setLastUserSpeechUptimeForTesting(baseUptime)

        // At 44s silence: stay active with VPIO still on
        engine.runMicGuardTickForTesting(nowUptime: baseUptime + 44.0)
        XCTAssertEqual(engine.currentMicGuardState, .active)
        XCTAssertEqual(vpioTransitions.current, [true])

        // At 45.1s silence: transition to lowPowerWatch and turn VPIO off
        engine.runMicGuardTickForTesting(nowUptime: baseUptime + 45.1)
        XCTAssertEqual(engine.currentMicGuardState, .lowPowerWatch)
        let downgraded = await waitUntil(timeout: 2.0) { vpioTransitions.current == [true, false] }
        XCTAssertTrue(downgraded, "Expected VPIO downgrade on lowPowerWatch; got \(vpioTransitions.current)")

        // Simulate low-power non-VPIO watch: 6 quiet raw-mic frames (~0.0008 RMS)
        var phase = 0.0
        for _ in 0..<6 {
            let quiet = makeSynthetic16kMonoPCMBuffer(amplitude: 0.001, phaseOffset: &phase)
            engine.processTapBufferForTesting(quiet, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }
        XCTAssertEqual(engine.currentMicGuardState, .lowPowerWatch)

        // Brief / low-energy noise burst (4 frames @ 0.010 amplitude) must NOT wake hardened lowPowerWatch
        for _ in 0..<4 {
            let lowNoise = makeSynthetic16kMonoPCMBuffer(amplitude: 0.010, phaseOffset: &phase)
            engine.processTapBufferForTesting(lowNoise, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }
        XCTAssertEqual(engine.currentMicGuardState, .lowPowerWatch)

        // Sustained clear speech (10+ frames = 200ms @ 0.025 amplitude -> ~0.0177 RMS) wakes lowPowerWatch
        for _ in 0..<12 {
            let speech = makeSynthetic16kMonoPCMBuffer(amplitude: 0.025, phaseOffset: &phase)
            engine.processTapBufferForTesting(speech, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }

        let wokeAndRestored = await waitUntil(timeout: 2.0) {
            engine.currentMicGuardState == .active
                && watchWakeCount.current == 1
                && vpioTransitions.current == [true, false, true]
        }
        XCTAssertTrue(
            wokeAndRestored,
            "Expected speech wakeup to restore active state and VPIO; state=\(engine.currentMicGuardState) wakes=\(watchWakeCount.current) vpio=\(vpioTransitions.current)"
        )

        // 90s silence still auto-hibernates
        let hibernateBase = ProcessInfo.processInfo.systemUptime
        engine.setLastUserSpeechUptimeForTesting(hibernateBase)
        engine.runMicGuardTickForTesting(nowUptime: hibernateBase + 90.5)
        XCTAssertEqual(engine.currentMicGuardState, .hibernated)
    }

    func testPlaybackDuringLowPowerWatchRestoresVPIOAndReDowngradesOnEnd() async {
        let engine = VoiceSessionEngine(disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let vpioTransitions = LockedBox<[Bool]>([])
        engine.vpioTransitionHookForTesting = { enabled in
            vpioTransitions.withLock { $0.append(enabled) }
        }

        _ = await engine.startInputCapture(keepAliveForDuplex: true) { _ in }
        let baseUptime = ProcessInfo.processInfo.systemUptime
        engine.setLastUserSpeechUptimeForTesting(baseUptime)
        engine.runMicGuardTickForTesting(nowUptime: baseUptime + 46.0)

        let enteredWatch = await waitUntil(timeout: 2.0) { vpioTransitions.current == [true, false] }
        XCTAssertTrue(enteredWatch, "vpio=\(vpioTransitions.current)")

        // 1. Streaming TTS playback during lowPowerWatch restores VPIO, then re-downgrades on finish
        engine.beginStreamPlayback(gen: 1, sampleRate: 24000, channels: 1, interrupt: true)
        let restoredForStream = await waitUntil(timeout: 2.0) { vpioTransitions.current == [true, false, true] }
        XCTAssertTrue(restoredForStream, "Expected VPIO restore for beginStreamPlayback; vpio=\(vpioTransitions.current)")

        engine.finishStreamPlayback(gen: 1)
        let redowngradedAfterStream = await waitUntil(timeout: 2.0) { vpioTransitions.current == [true, false, true, false] }
        XCTAssertTrue(redowngradedAfterStream, "Expected VPIO re-downgrade after stream finished in watch; vpio=\(vpioTransitions.current)")

        // 2. External playback during lowPowerWatch restores VPIO, then re-downgrades on end
        engine.setExternalPlaybackActive(true)
        let restoredForExternal = await waitUntil(timeout: 2.0) { vpioTransitions.current == [true, false, true, false, true] }
        XCTAssertTrue(restoredForExternal, "Expected VPIO restore for setExternalPlaybackActive(true); vpio=\(vpioTransitions.current)")

        engine.setExternalPlaybackActive(false)
        let redowngradedAfterExternal = await waitUntil(timeout: 2.0) { vpioTransitions.current == [true, false, true, false, true, false] }
        XCTAssertTrue(redowngradedAfterExternal, "Expected VPIO re-downgrade after external playback ended; vpio=\(vpioTransitions.current)")

        // 3. Direct noteUserSpeechActivity() wakes up and restores VPIO
        engine.noteUserSpeechActivity()
        let restoredByNote = await waitUntil(timeout: 2.0) {
            engine.currentMicGuardState == .active
                && vpioTransitions.current == [true, false, true, false, true, false, true]
        }
        XCTAssertTrue(restoredByNote, "Expected noteUserSpeechActivity() to wake and restore VPIO; vpio=\(vpioTransitions.current)")
    }

    // MARK: - 2. Event-Driven NSWorkspace Meeting App Cache

    func testWorkspaceMeetingAppCacheEventDrivenTransitions() async {
        let engine = VoiceSessionEngine(disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        XCTAssertNil(engine.cachedActiveMeetingAppName)

        // General IM apps (Feishu/Lark/DingTalk) must NOT suspend voice chat merely by focusing
        engine.handleWorkspaceAppEvent(.didActivate, pid: 1000, bundleIdentifier: "com.bytedance.feishu", localizedName: "Feishu")
        XCTAssertNil(engine.cachedActiveMeetingAppName)
        engine.handleWorkspaceAppEvent(.didActivate, pid: 1003, bundleIdentifier: "com.electron.lark", localizedName: "Lark")
        XCTAssertNil(engine.cachedActiveMeetingAppName)

        // Frontmost conference app (Microsoft Teams) activates -> cached
        engine.handleWorkspaceAppEvent(.didActivate, pid: 1001, bundleIdentifier: "com.microsoft.teams2", localizedName: "Microsoft Teams")
        XCTAssertEqual(engine.cachedActiveMeetingAppName, "Microsoft Teams")

        // Switching to a non-meeting app clears non-dedicated frontmost meeting app
        engine.handleWorkspaceAppEvent(.didActivate, pid: 1002, bundleIdentifier: "com.apple.dt.Xcode", localizedName: "Xcode")
        XCTAssertNil(engine.cachedActiveMeetingAppName)

        // Dedicated meeting app (Zoom) launches visibly -> cached even when Xcode activates
        engine.handleWorkspaceAppEvent(.didLaunch, pid: 2001, bundleIdentifier: "us.zoom.xos", localizedName: "zoom.us", isHidden: false)
        XCTAssertEqual(engine.cachedActiveMeetingAppName, "zoom.us")

        engine.handleWorkspaceAppEvent(.didActivate, pid: 1002, bundleIdentifier: "com.apple.dt.Xcode", localizedName: "Xcode")
        XCTAssertEqual(engine.cachedActiveMeetingAppName, "zoom.us")

        // Hiding Zoom clears cache; unhiding restores it; terminating clears it
        engine.handleWorkspaceAppEvent(.didHide, pid: 2001, bundleIdentifier: "us.zoom.xos", localizedName: "zoom.us", isHidden: true)
        XCTAssertNil(engine.cachedActiveMeetingAppName)

        engine.handleWorkspaceAppEvent(.didUnhide, pid: 2001, bundleIdentifier: "us.zoom.xos", localizedName: "zoom.us", isHidden: false)
        XCTAssertEqual(engine.cachedActiveMeetingAppName, "zoom.us")

        // Mic Guard tick suspends directly from cachedActiveMeetingApp (zero NSWorkspace polling)
        engine.setDuplexSessionPinned(true)
        engine.runMicGuardTickForTesting()
        XCTAssertEqual(engine.currentMicGuardState, .suspendedForMeeting)

        engine.handleWorkspaceAppEvent(.didTerminate, pid: 2001, bundleIdentifier: "us.zoom.xos", localizedName: "zoom.us")
        XCTAssertNil(engine.cachedActiveMeetingAppName)
    }

    func testTurnProcessingPausesLowPowerWatchAndWakeCapturesSeedPCM() async {
        let engine = VoiceSessionEngine(disableHardwareAudioGraph: true)
        defer { engine.shutdown() }

        let wakeCount = LockedBox<Int>(0)
        engine.onWatchSpeechDetected = {
            wakeCount.withLock { $0 += 1 }
        }

        _ = await engine.startInputCapture(keepAliveForDuplex: true) { _ in }
        let baseUptime = ProcessInfo.processInfo.systemUptime
        engine.setLastUserSpeechUptimeForTesting(baseUptime)

        // While waiting for LLM/TTS (.thinking), 50s elapsed must NOT enter lowPowerWatch
        engine.setTurnProcessing(true)
        engine.runMicGuardTickForTesting(nowUptime: baseUptime + 50.0)
        XCTAssertEqual(engine.currentMicGuardState, .active)

        // Once processing ends, 45s silence transitions to lowPowerWatch
        engine.setTurnProcessing(false)
        let afterBase = ProcessInfo.processInfo.systemUptime
        engine.setLastUserSpeechUptimeForTesting(afterBase)
        engine.runMicGuardTickForTesting(nowUptime: afterBase + 45.5)
        XCTAssertEqual(engine.currentMicGuardState, .lowPowerWatch)

        // Sustained speech during lowPowerWatch (10+ frames = 200ms @ 0.025 amplitude) wakes and captures seed PCM
        var phase = 0.0
        for _ in 0..<6 {
            let quiet = makeSynthetic16kMonoPCMBuffer(amplitude: 0.001, phaseOffset: &phase)
            engine.processTapBufferForTesting(quiet, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }
        for _ in 0..<12 {
            let speech = makeSynthetic16kMonoPCMBuffer(amplitude: 0.025, phaseOffset: &phase)
            engine.processTapBufferForTesting(speech, topology: .builtInSpeakerAndMic, aecEnabled: false)
        }

        let woke = await waitUntil(timeout: 2.0) { wakeCount.current == 1 }
        XCTAssertTrue(woke)
        let seed = engine.consumePendingSeedPCM16()
        XCTAssertNotNil(seed, "Low-power watch wakeup must preserve buffered opening speech PCM")
        XCTAssertGreaterThan(seed?.count ?? 0, 1280)
        XCTAssertNil(engine.consumePendingSeedPCM16(), "Seed PCM should be consumed once")
    }

    @MainActor
    func testSFSpeechSegmentRolloverPreservesEarlierTranscript() {
        var committed = ""
        var current = ""

        // Normal incremental growth
        let r1 = VoiceRecognizer.mergeSegmentTranscript(
            committedPrefix: &committed,
            currentSegment: &current,
            incoming: "帮我检查一下今天线上的日志报错"
        )
        XCTAssertFalse(r1.rolledOver)
        XCTAssertEqual(r1.merged, "帮我检查一下今天线上的日志报错")

        // Normal refinement sharing prefix should NOT duplicate
        let r2 = VoiceRecognizer.mergeSegmentTranscript(
            committedPrefix: &committed,
            currentSegment: &current,
            incoming: "帮我检查一下今天线上的日志报错情况"
        )
        XCTAssertFalse(r2.rolledOver)
        XCTAssertEqual(r2.merged, "帮我检查一下今天线上的日志报错情况")

        // Sudden SFSpeech on-device reset to a new short clause -> archive previous segment!
        let r3 = VoiceRecognizer.mergeSegmentTranscript(
            committedPrefix: &committed,
            currentSegment: &current,
            incoming: "还有"
        )
        XCTAssertTrue(r3.rolledOver)
        XCTAssertEqual(r3.merged, "帮我检查一下今天线上的日志报错情况还有")

        // Subsequent growth in the new segment appends cleanly onto archived prefix
        let r4 = VoiceRecognizer.mergeSegmentTranscript(
            committedPrefix: &committed,
            currentSegment: &current,
            incoming: "还有昨天晚上的告警记录"
        )
        XCTAssertFalse(r4.rolledOver)
        XCTAssertEqual(r4.merged, "帮我检查一下今天线上的日志报错情况还有昨天晚上的告警记录")
    }

    @MainActor
    func testPostPlaybackChatResumeActionPreventsStuckSpeakingStage() {
        // 1. Normal turn completed with audio -> resume after 0.55s (> 0.35s post-grace + speaker/BT tail)
        XCTAssertEqual(
            AppDelegate.resolvePostPlaybackChatAction(
                isChatModeActive: true,
                isAnyAudioBusy: false,
                isShowcaseActive: false,
                hasActiveVoiceMode: false,
                isDictationRecording: false,
                chatAwaitingDaemonTurn: true,
                chatDaemonTurnDone: true,
                chatPausedForExternalAudio: false,
                chatModePhase: .speaking,
                isBubbleShowingSpeaking: true,
                chatTurnHadAudio: true
            ),
            .resumeListeningNow(delay: 0.55)
        )

        // 2. Unawaited streaming speech (e.g. background task report or delayed reply after stop/timeout)
        // finishes while chat stage is parked in .speaking -> MUST resume listening after 0.55s instead of deadlocking!
        XCTAssertEqual(
            AppDelegate.resolvePostPlaybackChatAction(
                isChatModeActive: true,
                isAnyAudioBusy: false,
                isShowcaseActive: false,
                hasActiveVoiceMode: false,
                isDictationRecording: false,
                chatAwaitingDaemonTurn: false,
                chatDaemonTurnDone: false,
                chatPausedForExternalAudio: false,
                chatModePhase: .speaking,
                isBubbleShowingSpeaking: true,
                chatTurnHadAudio: false
            ),
            .resumeListeningNow(delay: 0.55)
        )

        // 3. Playback finished cleanly while awaiting voice_turn_done -> arm short watchdog to self-heal
        XCTAssertEqual(
            AppDelegate.resolvePostPlaybackChatAction(
                isChatModeActive: true,
                isAnyAudioBusy: false,
                isShowcaseActive: false,
                hasActiveVoiceMode: false,
                isDictationRecording: false,
                chatAwaitingDaemonTurn: true,
                chatDaemonTurnDone: false,
                chatPausedForExternalAudio: false,
                chatModePhase: .speaking,
                isBubbleShowingSpeaking: true,
                chatTurnHadAudio: true
            ),
            .startTurnDoneWatchdog
        )

        // 4. Audio still playing -> never reopen mic prematurely
        XCTAssertEqual(
            AppDelegate.resolvePostPlaybackChatAction(
                isChatModeActive: true,
                isAnyAudioBusy: true,
                isShowcaseActive: false,
                hasActiveVoiceMode: false,
                isDictationRecording: false,
                chatAwaitingDaemonTurn: true,
                chatDaemonTurnDone: true,
                chatPausedForExternalAudio: false,
                chatModePhase: .speaking,
                isBubbleShowingSpeaking: true,
                chatTurnHadAudio: true
            ),
            .none
        )
    }

    // MARK: - 3. DaemonClient.unloadVoiceModels HTTP Contract

    private final class MockHTTPServer: @unchecked Sendable {
        struct CapturedRequest: Sendable {
            let method: String
            let path: String
            let body: Data
        }

        private let lock = NSLock()
        private let listenFD: Int32
        let port: UInt16
        private let statusCode: Int
        private var stopped = false
        private var _requests: [CapturedRequest] = []
        private let queue = DispatchQueue(label: "com.agypet.tests.mock-http", qos: .userInitiated)

        var requests: [CapturedRequest] {
            lock.withLock { _requests }
        }

        init(statusCode: Int = 200) throws {
            self.statusCode = statusCode
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            var yes: Int32 = 1
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, Darwin.listen(fd, 8) == 0 else {
                let err = Int(errno)
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: err)
            }

            var bound = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.getsockname(fd, sockPtr, &boundLen)
                }
            }
            guard nameRes == 0 else {
                let err = Int(errno)
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: err)
            }

            self.listenFD = fd
            self.port = UInt16(bigEndian: bound.sin_port)

            queue.async { [weak self] in
                self?.acceptLoop()
            }
        }

        deinit {
            stop()
        }

        func stop() {
            let shouldClose = lock.withLock { () -> Bool in
                guard !stopped else { return false }
                stopped = true
                return true
            }
            if shouldClose {
                _ = Darwin.shutdown(listenFD, SHUT_RDWR)
                _ = Darwin.close(listenFD)
            }
        }

        private func acceptLoop() {
            while true {
                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.accept(listenFD, sockPtr, &clientLen)
                    }
                }
                if cfd < 0 { break }
                handleClient(fd: cfd)
                _ = Darwin.shutdown(cfd, SHUT_RDWR)
                _ = Darwin.close(cfd)
            }
        }

        private func handleClient(fd: Int32) {
            var raw = Data()
            var buf = [UInt8](repeating: 0, count: 2048)
            let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
            var headerEnd: Data.Index?
            var contentLength = 0

            while raw.count < 65_536 {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                raw.append(contentsOf: buf[0..<n])
                if headerEnd == nil, let range = raw.range(of: sep) {
                    headerEnd = range.upperBound
                    if let hdrText = String(data: raw[..<range.lowerBound], encoding: .utf8) {
                        for line in hdrText.components(separatedBy: "\r\n") {
                            if line.lowercased().hasPrefix("content-length:") {
                                let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                                contentLength = Int(val) ?? 0
                            }
                        }
                    }
                }
                if let end = headerEnd, raw.count - end >= contentLength {
                    break
                }
            }

            if let end = headerEnd,
               let hdrText = String(data: raw[..<end], encoding: .utf8),
               let requestLine = hdrText.components(separatedBy: "\r\n").first {
                let parts = requestLine.split(separator: " ")
                if parts.count >= 2 {
                    let method = String(parts[0])
                    let path = String(parts[1])
                    let body = Data(raw[end..<min(raw.count, end + contentLength)])
                    lock.withLock {
                        _requests.append(CapturedRequest(method: method, path: path, body: body))
                    }
                }
            }

            let respBody = #"{"ok":true}"#
            let resp = "HTTP/1.1 \(statusCode) OK\r\nContent-Type: application/json\r\nContent-Length: \(respBody.utf8.count)\r\nConnection: close\r\n\r\n\(respBody)"
            let data = Data(resp.utf8)
            _ = data.withUnsafeBytes { ptr in
                Darwin.send(fd, ptr.baseAddress, data.count, 0)
            }
        }
    }

    func testUnloadVoiceModelsSendsExpectedPostRequest() async throws {
        let server = try MockHTTPServer(statusCode: 200)
        defer { server.stop() }

        let client = DaemonClient(baseURLString: "http://127.0.0.1:\(server.port)")
        defer { client.stop() }

        let ok = await client.unloadVoiceModels(target: "stt")
        XCTAssertTrue(ok)

        let reqs = server.requests
        XCTAssertEqual(reqs.count, 1)
        XCTAssertEqual(reqs.first?.method, "POST")
        XCTAssertEqual(reqs.first?.path, "/api/voice/unload")
        let bodyObj = (try? JSONSerialization.jsonObject(with: reqs[0].body)) as? [String: Any]
        XCTAssertEqual(bodyObj?["target"] as? String, "stt")

        // Error response is handled best-effort without throwing
        let errServer = try MockHTTPServer(statusCode: 500)
        defer { errServer.stop() }
        let errClient = DaemonClient(baseURLString: "http://127.0.0.1:\(errServer.port)")
        defer { errClient.stop() }
        let errOK = await errClient.unloadVoiceModels()
        XCTAssertFalse(errOK)
    }

    // MARK: - 4. XCTest Diagnostic Log Isolation

    func testXCTestDiagnosticLogIsolationPreservesExplicitCustomURL() throws {
        XCTAssertTrue(VoiceDiagnostics.isRunningUnderXCTest)
        XCTAssertNil(
            VoiceDiagnostics.resolvedLogFileURL,
            "VoiceDiagnostics must skip writing to ~/Library/Application Support/AgyPet/logs/voice.log under XCTest"
        )

        // Default BargeInDiagnosticLogger() skips writing to real user logs directory under XCTest
        let defaultLogger = VoiceSessionEngine.BargeInDiagnosticLogger()
        XCTAssertNil(defaultLogger.effectiveLogURL)
        defaultLogger.log(VoiceSessionEngine.BargeInDiagRecord(
            timestampEpochSec: 1700000000.0,
            event: .vadTick,
            topology: .builtInSpeakerAndMic,
            aecEnabled: true,
            normRMS: 0.1,
            outputRMS: 0.2,
            effectiveThresh: 0.12,
            noiseFloor: 0.003,
            speechFrames: 1,
            gen: 1,
            playedMs: 100,
            detail: nil
        ))
        defaultLogger.flushForTesting()

        // Explicit custom logURL continues to write normally for tests
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agypet-diag-isolation-\(UUID().uuidString)", isDirectory: true)
        let customURL = tmpDir.appendingPathComponent("custom-bargein.log")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let customLogger = VoiceSessionEngine.BargeInDiagnosticLogger(logURL: customURL)
        XCTAssertEqual(customLogger.effectiveLogURL, customURL)
        customLogger.log(VoiceSessionEngine.BargeInDiagRecord(
            timestampEpochSec: 1700000001.0,
            event: .bargeInTrigger,
            topology: .builtInSpeakerAndMic,
            aecEnabled: true,
            normRMS: 0.25,
            outputRMS: 0.50,
            effectiveThresh: 0.12,
            noiseFloor: 0.003,
            speechFrames: 12,
            gen: 2,
            playedMs: 420,
            detail: nil
        ))
        customLogger.flushForTesting()

        let contents = try String(contentsOf: customURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("event=barge_in_trigger"))
        XCTAssertTrue(contents.contains("gen=2"))
    }

    // MARK: - Idle & Output-Only Playback Must Never Touch inputNode or Run Guard Timer

    func testIdleAndOutputOnlyPlaybackNeverTouchesInputNodeOrLeavesGuardTimerRunning() {
        let engine = VoiceSessionEngine(
            diagLogger: VoiceSessionEngine.BargeInDiagnosticLogger(logURL: nil),
            disableHardwareAudioGraph: true
        )
        defer { engine.shutdown() }

        // 1. Fresh idle engine: never touches inputNode, no guard timer running
        XCTAssertFalse(engine.hasTouchedInputNodeForTesting, "Idle engine must not touch inputNode")
        XCTAssertFalse(engine.isGuardTimerRunningForTesting, "Idle engine must not run Mic Guard timer")

        // 2. Output-only streaming playback lifecycle: begin -> enqueue -> finish -> drain
        engine.beginStreamPlayback(gen: 101, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 80)
        var pcm = Data(capacity: 2400 * 2)
        for i in 0..<2400 {
            var s = Int16(sin(Double(i) * 0.1) * 8000.0).littleEndian
            withUnsafeBytes(of: &s) { pcm.append(contentsOf: $0) }
        }
        engine.enqueueStreamPCM(pcm, gen: 101)
        engine.finishStreamPlayback(gen: 101)
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.hasTouchedInputNodeForTesting, "Output-only stream playback must never touch inputNode")

        engine.completeAllScheduledBuffersForTesting()
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.isPlayingStream)
        XCTAssertFalse(engine.hasTouchedInputNodeForTesting, "Completed output-only playback must never touch inputNode")
        XCTAssertFalse(engine.isGuardTimerRunningForTesting, "Idle engine after output-only playback must not keep guard timer running")

        // 3. Explicit stopStreamPlayback on output-only session also stays inputNode-free and timer-free
        engine.beginStreamPlayback(gen: 102, sampleRate: 24000, channels: 1, interrupt: true, prebufferMs: 80)
        engine.enqueueStreamPCM(pcm, gen: 102)
        _ = engine.stopStreamPlayback(reason: "test_stop", abortedGen: 102)
        engine.flushAudioQueueForTesting()

        XCTAssertFalse(engine.hasTouchedInputNodeForTesting)
        XCTAssertFalse(engine.isGuardTimerRunningForTesting)
    }

    // MARK: - Voice Capsule Anchoring Above / Below Pet

    func testVoiceCapsuleAnchorsAboveOrBelowPetByVerticalHalf() {
        let vf = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 520, height: 124)

        // 1. Pet in lower half of screen -> capsule placed directly ABOVE pet
        let lowerPet = NSRect(x: 1180, y: 120, width: 220, height: 220)
        let aboveFrame = VoiceCapsulePanelController.computeAnchoredFrame(
            size: size,
            petFrame: lowerPet,
            visibleFrame: vf,
            bubblePosition: "smart_vertical"
        )
        XCTAssertGreaterThanOrEqual(aboveFrame.minY, lowerPet.maxY, "Pet in lower half must place capsule above pet")
        XCTAssertLessThanOrEqual(aboveFrame.maxX, vf.maxX - 12, "Capsule must clamp within right screen edge")

        // 2. Pet in upper half of screen (e.g. docked right at y=509) -> capsule placed directly BELOW pet
        let upperPet = NSRect(x: 1388, y: 509, width: 220, height: 220)
        let belowFrame = VoiceCapsulePanelController.computeAnchoredFrame(
            size: size,
            petFrame: upperPet,
            visibleFrame: vf,
            bubblePosition: "smart_vertical"
        )
        XCTAssertLessThanOrEqual(belowFrame.maxY, upperPet.minY, "Pet in upper half must place capsule below pet")
        XCTAssertLessThanOrEqual(belowFrame.maxX, vf.maxX - 12)

        // 3. Explicit "top" when pet is near top edge -> flips cleanly below instead of clipping off-screen
        let topEdgePet = NSRect(x: 600, y: 700, width: 200, height: 190)
        let flippedFrame = VoiceCapsulePanelController.computeAnchoredFrame(
            size: size,
            petFrame: topEdgePet,
            visibleFrame: vf,
            bubblePosition: "top"
        )
        XCTAssertLessThanOrEqual(flippedFrame.maxY, topEdgePet.minY, "Near top edge should flip below pet")

        // 4. Hidden pet (.zero frame) -> graceful fallback centered at bottom of screen
        let fallbackFrame = VoiceCapsulePanelController.computeAnchoredFrame(
            size: size,
            petFrame: .zero,
            visibleFrame: vf,
            bubblePosition: "smart_vertical"
        )
        XCTAssertEqual(fallbackFrame.minX, (vf.midX - size.width / 2.0).rounded())
        XCTAssertEqual(fallbackFrame.minY, 30.0)
    }
}
