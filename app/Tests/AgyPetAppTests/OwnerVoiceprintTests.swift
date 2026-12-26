import XCTest
import Darwin
@testable import AgyPetApp

final class OwnerVoiceprintTests: XCTestCase {

    // MARK: - 1. AppConfig Backward-Compatible Decoding of speakerGuestBypass

    func testAppConfigDecodesMissingSpeakerGuestBypassAsFalse() throws {
        let legacyJSON = #"{"packId":"dafeiyu","speakerLockEnabled":true,"speakerLockMode":"balanced"}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(cfg.speakerGuestBypass)
        XCTAssertTrue(cfg.speakerLockEnabled)
        XCTAssertEqual(cfg.speakerLockMode, "balanced")
    }

    func testAppConfigDecodesExplicitSpeakerGuestBypassTrueAndEncodesKey() throws {
        let json = #"{"packId":"dafeiyu","speakerGuestBypass":true}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertTrue(cfg.speakerGuestBypass)

        let encoded = try JSONBridge.encoder.encode(cfg)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["speakerGuestBypass"] as? Bool, true)
    }

    // MARK: - 2. OwnerVoiceprintStatus & Speaker Response Decoding

    func testOwnerVoiceprintStatusDecodingFullAndPartialPayloads() throws {
        let fullJSON = """
        {
          "ok": true,
          "enrolled": true,
          "available": true,
          "dim": 192,
          "speechSec": 6.4,
          "sampleCount": 2,
          "rmsRef": 0.145,
          "createdAt": "2026-12-26T04:00:00Z",
          "updatedAt": "2026-12-26T04:10:00Z",
          "model": "campplus"
        }
        """
        let full = try JSONBridge.decoder.decode(OwnerVoiceprintStatus.self, from: Data(fullJSON.utf8))
        XCTAssertTrue(full.ok)
        XCTAssertTrue(full.enrolled)
        XCTAssertTrue(full.available)
        XCTAssertEqual(full.dim, 192)
        XCTAssertEqual(full.speechSec, 6.4, accuracy: 0.0001)
        XCTAssertEqual(full.sampleCount, 2)
        XCTAssertEqual(full.rmsRef, 0.145, accuracy: 0.0001)
        XCTAssertEqual(full.createdAt, "2026-12-26T04:00:00Z")
        XCTAssertEqual(full.updatedAt, "2026-12-26T04:10:00Z")
        XCTAssertEqual(full.model, "campplus")

        // Minimal SSE delete payload {"ok": true, "enrolled": false} must decode cleanly
        let deletedJSON = #"{"ok":true,"enrolled":false}"#
        let deleted = try JSONBridge.decoder.decode(OwnerVoiceprintStatus.self, from: Data(deletedJSON.utf8))
        XCTAssertTrue(deleted.ok)
        XCTAssertFalse(deleted.enrolled)
        XCTAssertEqual(deleted.speechSec, 0.0)
        XCTAssertEqual(deleted.sampleCount, 0)
    }

    func testSpeakerResponsesDecodeOptionalOwnerAndGuestFieldsBackwardCompatibly() throws {
        let statusJSON = """
        {
          "ok": true,
          "available": true,
          "vadAvailable": true,
          "speakerAvailable": true,
          "lockState": "guest_bypass",
          "ownerEnrolled": true,
          "ownerSpeechSec": 5.8,
          "lockSource": "guest",
          "guestBypass": true
        }
        """
        let status = try JSONBridge.decoder.decode(SpeakerStatusResponse.self, from: Data(statusJSON.utf8))
        XCTAssertEqual(status.lockState, "guest_bypass")
        XCTAssertEqual(status.ownerEnrolled, true)
        XCTAssertEqual(status.ownerSpeechSec ?? 0, 5.8, accuracy: 0.001)
        XCTAssertEqual(status.lockSource, "guest")
        XCTAssertEqual(status.guestBypass, true)

        let probeJSON = """
        {
          "ok": true,
          "available": true,
          "allowed": true,
          "filtered": false,
          "lockState": "locked",
          "ownerEnrolled": true,
          "ownerSpeechSec": 6.1,
          "lockSource": "owner"
        }
        """
        let probe = try JSONBridge.decoder.decode(SpeakerProbeResponse.self, from: Data(probeJSON.utf8))
        XCTAssertEqual(probe.lockState, "locked")
        XCTAssertEqual(probe.ownerEnrolled, true)
        XCTAssertEqual(probe.ownerSpeechSec ?? 0, 6.1, accuracy: 0.001)
        XCTAssertEqual(probe.lockSource, "owner")

        let legacyTranscribeJSON = #"{"ok":true,"text":"你好","lockState":"unlocked"}"#
        let legacyTranscribe = try JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: Data(legacyTranscribeJSON.utf8))
        XCTAssertNil(legacyTranscribe.ownerEnrolled)
        XCTAssertNil(legacyTranscribe.lockSource)

        let ownerTranscribeJSON = #"{"ok":true,"text":"你好","lockState":"locked","ownerEnrolled":true,"ownerSpeechSec":7.2,"lockSource":"owner"}"#
        let ownerTranscribe = try JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: Data(ownerTranscribeJSON.utf8))
        XCTAssertEqual(ownerTranscribe.ownerEnrolled, true)
        XCTAssertEqual(ownerTranscribe.ownerSpeechSec ?? 0, 7.2, accuracy: 0.001)
        XCTAssertEqual(ownerTranscribe.lockSource, "owner")
    }

    // MARK: - 3. t=0s Initial Speaker Lock State Resolution Matrix

    func testResolveInitialChatSpeakerLockStateMatrix() {
        // speakerLockEnabled = true
        XCTAssertEqual(
            AppDelegate.resolveInitialChatSpeakerLockState(
                speakerLockEnabled: true,
                speakerGuestBypass: false,
                ownerEnrolled: true
            ),
            "locked"
        )
        XCTAssertEqual(
            AppDelegate.resolveInitialChatSpeakerLockState(
                speakerLockEnabled: true,
                speakerGuestBypass: false,
                ownerEnrolled: false
            ),
            "unlocked"
        )
        XCTAssertEqual(
            AppDelegate.resolveInitialChatSpeakerLockState(
                speakerLockEnabled: true,
                speakerGuestBypass: true,
                ownerEnrolled: true
            ),
            "guest_bypass"
        )
        XCTAssertEqual(
            AppDelegate.resolveInitialChatSpeakerLockState(
                speakerLockEnabled: true,
                speakerGuestBypass: true,
                ownerEnrolled: false
            ),
            "guest_bypass"
        )

        // speakerLockEnabled = false -> always "unlocked"
        for guest in [false, true] {
            for enrolled in [false, true] {
                XCTAssertEqual(
                    AppDelegate.resolveInitialChatSpeakerLockState(
                        speakerLockEnabled: false,
                        speakerGuestBypass: guest,
                        ownerEnrolled: enrolled
                    ),
                    "unlocked"
                )
            }
        }
    }

    // MARK: - 4. Barge-In Speaker Lock Gating under Guest Bypass vs Owner Locked

    func testBargeInSpeakerLockGatingMatrix() {
        // Owner locked + speaker lock enabled + NOT guest bypass -> enforce CAM++
        XCTAssertTrue(
            AppDelegate.shouldRunSpeakerLockInBargeIn(
                speakerLockEnabled: true,
                speakerGuestBypass: false,
                chatSpeakerLockState: "locked"
            )
        )

        // Guest bypass enabled -> NEVER run CAM++ rejection even if state was "locked" or "guest_bypass"
        XCTAssertFalse(
            AppDelegate.shouldRunSpeakerLockInBargeIn(
                speakerLockEnabled: true,
                speakerGuestBypass: true,
                chatSpeakerLockState: "locked"
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldRunSpeakerLockInBargeIn(
                speakerLockEnabled: true,
                speakerGuestBypass: true,
                chatSpeakerLockState: "guest_bypass"
            )
        )

        // Unlocked session (no owner voiceprint yet, before first speaker locks) -> do not reject
        XCTAssertFalse(
            AppDelegate.shouldRunSpeakerLockInBargeIn(
                speakerLockEnabled: true,
                speakerGuestBypass: false,
                chatSpeakerLockState: "unlocked"
            )
        )

        // Speaker lock disabled -> never enforce
        XCTAssertFalse(
            AppDelegate.shouldRunSpeakerLockInBargeIn(
                speakerLockEnabled: false,
                speakerGuestBypass: false,
                chatSpeakerLockState: "locked"
            )
        )
    }

    // MARK: - 5. PCM16 -> 16kHz Mono WAV Encoding Helper

    func testEncodeOwnerEnrollWAVProducesValid16kMonoRIFFHeaderAndPayload() {
        let samples: [Int16] = [0, 1000, -1000, 32767, -32768, 42]
        let wav = AppDelegate.encodeOwnerEnrollWAV(pcm16Samples: samples, sampleRate: 16000)

        let expectedPCMBytes = samples.count * MemoryLayout<Int16>.size
        XCTAssertEqual(wav.count, 44 + expectedPCMBytes)

        // Check RIFF / WAVE / fmt / data headers
        XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")

        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(wav[offset]) | (UInt16(wav[offset + 1]) << 8)
        }
        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(wav[offset])
                | (UInt32(wav[offset + 1]) << 8)
                | (UInt32(wav[offset + 2]) << 16)
                | (UInt32(wav[offset + 3]) << 24)
        }

        XCTAssertEqual(readUInt32LE(4), UInt32(36 + expectedPCMBytes)) // RIFF chunk size
        XCTAssertEqual(readUInt32LE(16), 16)                           // PCM fmt chunk size
        XCTAssertEqual(readUInt16LE(20), 1)                            // AudioFormat = PCM
        XCTAssertEqual(readUInt16LE(22), 1)                            // Channels = 1 (mono)
        XCTAssertEqual(readUInt32LE(24), 16000)                        // SampleRate = 16000
        XCTAssertEqual(readUInt32LE(28), 32000)                        // ByteRate = 16000 * 2
        XCTAssertEqual(readUInt16LE(32), 2)                            // BlockAlign = 2
        XCTAssertEqual(readUInt16LE(34), 16)                           // BitsPerSample = 16
        XCTAssertEqual(readUInt32LE(40), UInt32(expectedPCMBytes))     // Data chunk size

        // Verify sample payload matches exactly in little-endian Int16
        for (idx, expected) in samples.enumerated() {
            let offset = 44 + idx * 2
            let decoded = Int16(bitPattern: readUInt16LE(offset))
            XCTAssertEqual(decoded, expected)
        }
    }

    // MARK: - 6. DaemonClient Owner Voiceprint HTTP Endpoints

    private final class MockOwnerHTTPServer: @unchecked Sendable {
        struct CapturedRequest: Sendable {
            let method: String
            let path: String
            let contentType: String
            let body: Data
        }

        private let lock = NSLock()
        private let listenFD: Int32
        let port: UInt16
        private let handler: @Sendable (CapturedRequest) -> (status: Int, body: String)
        private var stopped = false
        private var _requests: [CapturedRequest] = []
        private let queue = DispatchQueue(label: "com.agypet.tests.mock-owner-http", qos: .userInitiated)

        var requests: [CapturedRequest] {
            lock.withLock { _requests }
        }

        init(handler: @escaping @Sendable (CapturedRequest) -> (status: Int, body: String)) throws {
            self.handler = handler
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

        deinit { stop() }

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
            var buf = [UInt8](repeating: 0, count: 4096)
            let sep = Data([0x0D, 0x0A, 0x0D, 0x0A])
            var headerEnd: Data.Index?
            var contentLength = 0
            var contentType = ""

            while raw.count < 512_000 {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                raw.append(contentsOf: buf[0..<n])
                if headerEnd == nil, let range = raw.range(of: sep) {
                    headerEnd = range.upperBound
                    if let hdrText = String(data: raw[..<range.lowerBound], encoding: .utf8) {
                        for line in hdrText.components(separatedBy: "\r\n") {
                            let lower = line.lowercased()
                            if lower.hasPrefix("content-length:") {
                                contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                            } else if lower.hasPrefix("content-type:") {
                                contentType = String(line.dropFirst("content-type:".count)).trimmingCharacters(in: .whitespaces)
                            }
                        }
                    }
                }
                if let end = headerEnd, raw.count - end >= contentLength {
                    break
                }
            }

            var captured = CapturedRequest(method: "", path: "", contentType: contentType, body: Data())
            if let end = headerEnd,
               let hdrText = String(data: raw[..<end], encoding: .utf8),
               let requestLine = hdrText.components(separatedBy: "\r\n").first {
                let parts = requestLine.split(separator: " ")
                if parts.count >= 2 {
                    captured = CapturedRequest(
                        method: String(parts[0]),
                        path: String(parts[1]),
                        contentType: contentType,
                        body: Data(raw[end..<min(raw.count, end + contentLength)])
                    )
                    lock.withLock { _requests.append(captured) }
                }
            }

            let out = handler(captured)
            let resp = "HTTP/1.1 \(out.status) OK\r\nContent-Type: application/json\r\nContent-Length: \(out.body.utf8.count)\r\nConnection: close\r\n\r\n\(out.body)"
            let data = Data(resp.utf8)
            _ = data.withUnsafeBytes { ptr in
                Darwin.send(fd, ptr.baseAddress, data.count, 0)
            }
        }
    }

    func testDaemonClientOwnerVoiceprintEndpoints() async throws {
        let server = try MockOwnerHTTPServer { req in
            if req.method == "GET" && req.path == "/api/voice/speaker/owner/status" {
                return (200, #"{"ok":true,"enrolled":true,"available":true,"dim":192,"speechSec":6.2,"sampleCount":1,"rmsRef":0.13,"createdAt":"2026-12-26T04:00:00Z","updatedAt":"2026-12-26T04:00:00Z","model":"campplus"}"#)
            }
            if req.method == "POST" && req.path.hasPrefix("/api/voice/speaker/owner/enroll") {
                if req.body.count < 100 {
                    return (400, #"{"ok":false,"code":"insufficient_speech","error":"语音时长不足","speechSec":1.4}"#)
                }
                return (200, #"{"ok":true,"enrolled":true,"available":true,"dim":192,"speechSec":5.5,"sampleCount":1,"rmsRef":0.15,"createdAt":"2026-12-26T04:12:00Z","updatedAt":"2026-12-26T04:12:00Z","model":"campplus"}"#)
            }
            if req.method == "DELETE" && req.path == "/api/voice/speaker/owner" {
                return (200, #"{"ok":true,"enrolled":false,"deleted":true}"#)
            }
            return (404, #"{"ok":false,"error":"not found"}"#)
        }
        defer { server.stop() }

        let client = DaemonClient(baseURLString: "http://127.0.0.1:\(server.port)")
        defer { client.stop() }

        // 1. GET status
        let status = await client.fetchOwnerVoiceprintStatus()
        XCTAssertEqual(status?.enrolled, true)
        XCTAssertEqual(status?.speechSec ?? 0, 6.2, accuracy: 0.001)
        XCTAssertEqual(status?.dim, 192)

        // 2. POST enroll -> HTTP 400 insufficient_speech
        let shortWAV = AppDelegate.encodeOwnerEnrollWAV(pcm16Samples: [10, 20, 30])
        let shortRes = await client.enrollOwnerVoiceprint(wavData: shortWAV)
        XCTAssertFalse(shortRes.ok)
        XCTAssertEqual(shortRes.code, "insufficient_speech")
        XCTAssertEqual(shortRes.speechSec ?? 0, 1.4, accuracy: 0.001)

        // 3. POST enroll -> HTTP 200 success
        let validWAV = AppDelegate.encodeOwnerEnrollWAV(pcm16Samples: Array(repeating: 500, count: 160))
        let okRes = await client.enrollOwnerVoiceprint(wavData: validWAV, sampleRate: 16000, append: false)
        XCTAssertTrue(okRes.ok)
        XCTAssertEqual(okRes.status?.enrolled, true)
        XCTAssertEqual(okRes.status?.speechSec ?? 0, 5.5, accuracy: 0.001)

        // 4. DELETE owner
        let deleted = await client.deleteOwnerVoiceprint()
        XCTAssertTrue(deleted)

        let reqs = server.requests
        XCTAssertEqual(reqs.count, 4)
        XCTAssertEqual(reqs[2].contentType, "audio/wav")
        XCTAssertTrue(reqs[2].path.contains("sample_rate=16000"))
        XCTAssertTrue(reqs[2].path.contains("append=false"))
        XCTAssertEqual(reqs[3].method, "DELETE")
        XCTAssertEqual(reqs[3].path, "/api/voice/speaker/owner")
    }

    // MARK: - 7. Phase A: Guest Wake Config Decoding, Temporary Guest Pill & VoiceIsolationHelper

    func testAppConfigDecodesGuestWakeFieldsBackwardCompatibly() throws {
        // Legacy JSON missing new keys -> speakerGuestWakeEnabled = true, speakerGuestWakeWords = []
        let legacyJSON = #"{"packId":"dafeiyu","speakerLockEnabled":true}"#
        let legacy = try JSONBridge.decoder.decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.speakerGuestWakeEnabled)
        XCTAssertEqual(legacy.speakerGuestWakeWords, [])

        // Explicit values round-trip cleanly
        let customJSON = #"{"packId":"dafeiyu","speakerGuestWakeEnabled":false,"speakerGuestWakeWords":["小可爱","搭档"]}"#
        let custom = try JSONBridge.decoder.decode(AppConfig.self, from: Data(customJSON.utf8))
        XCTAssertFalse(custom.speakerGuestWakeEnabled)
        XCTAssertEqual(custom.speakerGuestWakeWords, ["小可爱", "搭档"])

        let encoded = try JSONBridge.encoder.encode(custom)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["speakerGuestWakeEnabled"] as? Bool, false)
        XCTAssertEqual(obj["speakerGuestWakeWords"] as? [String], ["小可爱", "搭档"])
    }

    func testTranscribeAndSpeakerStatusDecodeGuestWakeAndOverlapFields() throws {
        let transcribeJSON = """
        {
          "ok": true,
          "text": "小宠物你好",
          "lockState": "guest_active",
          "lockSource": "guest_window",
          "guestWakeMatched": "小宠物",
          "overlapSliced": true
        }
        """
        let t = try JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: Data(transcribeJSON.utf8))
        XCTAssertEqual(t.lockState, "guest_active")
        XCTAssertEqual(t.lockSource, "guest_window")
        XCTAssertEqual(t.guestWakeMatched, "小宠物")
        XCTAssertEqual(t.overlapSliced, true)

        let snakeStatusJSON = """
        {
          "ok": true,
          "available": true,
          "lock_state": "guest_active",
          "guest_wake_matched": "桌宠",
          "overlap_sliced": false
        }
        """
        let s = try JSONBridge.decoder.decode(SpeakerStatusResponse.self, from: Data(snakeStatusJSON.utf8))
        XCTAssertEqual(s.lockState, "guest_active")
        XCTAssertEqual(s.guestWakeMatched, "桌宠")
        XCTAssertEqual(s.overlapSliced, false)
    }

    @MainActor
    func testGuestActiveBubblePillStateAndClickBehavior() {
        // 1. State resolution matrix
        XCTAssertEqual(
            BubblePanelController.resolveSpeakerStagePillState(
                speakerLockEnabled: true,
                ownerEnrolled: true,
                guestBypass: false,
                chatSpeakerLockState: "guest_active"
            ),
            .guestActive
        )
        XCTAssertEqual(BubblePanelController.SpeakerStagePillState.guestActive.title, "客串对话中")
        XCTAssertEqual(
            BubblePanelController.resolveSpeakerStagePillClickAction(for: .guestActive),
            .resetSpeakerLock
        )

        // Manual persistent guest bypass takes precedence and toggles bypass on click
        XCTAssertEqual(
            BubblePanelController.resolveSpeakerStagePillState(
                speakerLockEnabled: true,
                ownerEnrolled: true,
                guestBypass: true,
                chatSpeakerLockState: "guest_active"
            ),
            .guestBypass
        )
        XCTAssertEqual(BubblePanelController.SpeakerStagePillState.guestBypass.title, "访客模式")
        XCTAssertEqual(
            BubblePanelController.resolveSpeakerStagePillClickAction(for: .guestBypass),
            .toggleGuestBypass
        )

        // Owner locked shows subtle owner pill and toggles guest bypass on click
        XCTAssertEqual(
            BubblePanelController.resolveSpeakerStagePillState(
                speakerLockEnabled: true,
                ownerEnrolled: true,
                guestBypass: false,
                chatSpeakerLockState: "locked"
            ),
            .ownerLocked
        )
        XCTAssertEqual(BubblePanelController.SpeakerStagePillState.ownerLocked.title, "主人锁")
        XCTAssertEqual(
            BubblePanelController.resolveSpeakerStagePillClickAction(for: .ownerLocked),
            .toggleGuestBypass
        )

        // Disabled speaker lock hides pill
        XCTAssertEqual(
            BubblePanelController.resolveSpeakerStagePillState(
                speakerLockEnabled: false,
                ownerEnrolled: true,
                guestBypass: false,
                chatSpeakerLockState: "guest_active"
            ),
            .hidden
        )

        // 2. Verify actual BubblePanelController click dispatch in guest_active vs ownerLocked
        let bubble = BubblePanelController()
        var resetCalls = 0
        var toggleCalls = 0
        bubble.onResetSpeakerLockRequested = { resetCalls += 1 }
        bubble.onToggleSpeakerGuestBypassRequested = { toggleCalls += 1 }

        bubble.updateSpeakerLockBadgeState(
            speakerLockEnabled: true,
            ownerEnrolled: true,
            guestBypass: false,
            chatSpeakerLockState: "guest_active"
        )
        bubble.handleSpeakerStagePillClick()
        XCTAssertEqual(resetCalls, 1)
        XCTAssertEqual(toggleCalls, 0)

        bubble.updateSpeakerLockBadgeState(
            speakerLockEnabled: true,
            ownerEnrolled: true,
            guestBypass: false,
            chatSpeakerLockState: "locked"
        )
        bubble.handleSpeakerStagePillClick()
        XCTAssertEqual(resetCalls, 1)
        XCTAssertEqual(toggleCalls, 1)
    }

    func testVoiceIsolationHelperModeMappingAndHeadlessSafety() {
        XCTAssertEqual(VoiceIsolationHelper.mapRawMicrophoneMode(0), .standard)
        XCTAssertEqual(VoiceIsolationHelper.mapRawMicrophoneMode(1), .wideSpectrum)
        XCTAssertEqual(VoiceIsolationHelper.mapRawMicrophoneMode(2), .voiceIsolation)
        XCTAssertEqual(VoiceIsolationHelper.mapRawMicrophoneMode(99), .unknown)

        // Effective mode preserves saved per-app Voice Isolation preference even while mic is idle
        XCTAssertEqual(
            VoiceIsolationHelper.resolveEffectiveMode(active: .standard, preferred: .voiceIsolation),
            .voiceIsolation
        )
        XCTAssertEqual(
            VoiceIsolationHelper.resolveEffectiveMode(active: .voiceIsolation, preferred: .standard),
            .voiceIsolation
        )
        XCTAssertEqual(
            VoiceIsolationHelper.resolveEffectiveMode(active: .standard, preferred: .standard),
            .standard
        )
        XCTAssertEqual(
            VoiceIsolationHelper.resolveEffectiveMode(active: .wideSpectrum, preferred: .standard),
            .wideSpectrum
        )

        // Reading currentMicrophoneMode must never start mic capture or crash under headless XCTest
        let detected = VoiceIsolationHelper.currentMicrophoneMode()
        XCTAssertTrue(
            [.voiceIsolation, .standard, .wideSpectrum, .unknown].contains(detected)
        )
    }

    // MARK: - 8. VoxLock L3 Overlap Separation Config & Response Decoding

    func testAppConfigDecodesSpeakerOverlapSepEnabledBackwardCompatibly() throws {
        // Legacy JSON missing key -> defaults to true
        let legacyJSON = #"{"packId":"dafeiyu","speakerLockEnabled":true}"#
        let legacy = try JSONBridge.decoder.decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.speakerOverlapSepEnabled)

        // Explicit false round-trips cleanly
        let explicitJSON = #"{"packId":"dafeiyu","speakerOverlapSepEnabled":false}"#
        let explicit = try JSONBridge.decoder.decode(AppConfig.self, from: Data(explicitJSON.utf8))
        XCTAssertFalse(explicit.speakerOverlapSepEnabled)

        let encoded = try JSONBridge.encoder.encode(explicit)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["speakerOverlapSepEnabled"] as? Bool, false)
    }

    func testOwnerVoiceprintStatusAndTranscribeDecodeVoxLockAndTSEFields() throws {
        // OwnerVoiceprintStatus: camelCase & snake_case & absent
        let camelVPJSON = """
        {
          "ok": true,
          "enrolled": true,
          "available": true,
          "dim": 192,
          "speechSec": 5.2,
          "voxlockAvailable": true,
          "voxlockRefReady": true
        }
        """
        let camelVP = try JSONBridge.decoder.decode(OwnerVoiceprintStatus.self, from: Data(camelVPJSON.utf8))
        XCTAssertEqual(camelVP.voxlockAvailable, true)
        XCTAssertEqual(camelVP.voxlockRefReady, true)

        let snakeVPJSON = #"{"ok":true,"enrolled":false,"voxlock_available":true,"voxlock_ref_ready":false}"#
        let snakeVP = try JSONBridge.decoder.decode(OwnerVoiceprintStatus.self, from: Data(snakeVPJSON.utf8))
        XCTAssertEqual(snakeVP.voxlockAvailable, true)
        XCTAssertEqual(snakeVP.voxlockRefReady, false)

        let legacyVPJSON = #"{"ok":true,"enrolled":true}"#
        let legacyVP = try JSONBridge.decoder.decode(OwnerVoiceprintStatus.self, from: Data(legacyVPJSON.utf8))
        XCTAssertNil(legacyVP.voxlockAvailable)
        XCTAssertNil(legacyVP.voxlockRefReady)

        // VoiceTranscribeResponse: TSE fields camelCase & snake_case & absent
        let camelTseJSON = """
        {
          "ok": true,
          "text": "我们都能一起解决",
          "lockState": "locked",
          "tseApplied": true,
          "tseBackend": "sherpa_voxlock",
          "tseLatencyMs": 642
        }
        """
        let camelTse = try JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: Data(camelTseJSON.utf8))
        XCTAssertEqual(camelTse.tseApplied, true)
        XCTAssertEqual(camelTse.tseBackend, "sherpa_voxlock")
        XCTAssertEqual(camelTse.tseLatencyMs, 642)

        let snakeTseJSON = #"{"ok":true,"text":"测试","tse_applied":false,"tse_backend":"sherpa_voxlock","tse_latency_ms":0}"#
        let snakeTse = try JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: Data(snakeTseJSON.utf8))
        XCTAssertEqual(snakeTse.tseApplied, false)
        XCTAssertEqual(snakeTse.tseBackend, "sherpa_voxlock")
        XCTAssertEqual(snakeTse.tseLatencyMs, 0)

        let legacyTseJSON = #"{"ok":true,"text":"你好"}"#
        let legacyTse = try JSONBridge.decoder.decode(VoiceTranscribeResponse.self, from: Data(legacyTseJSON.utf8))
        XCTAssertNil(legacyTse.tseApplied)
        XCTAssertNil(legacyTse.tseBackend)
        XCTAssertNil(legacyTse.tseLatencyMs)
    }
}
