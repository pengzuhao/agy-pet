import XCTest
import AVFoundation
@testable import AgyPetApp

final class VoicePowerAndIsolationTests: XCTestCase {

    // MARK: - In-Process Mock URLProtocol (Sandbox-Safe, Deterministic)

    private final class MockHTTPProtocol: URLProtocol, @unchecked Sendable {
        struct CapturedRequest: Sendable {
            let method: String
            let path: String
            let body: Data
        }

        private final class Store: @unchecked Sendable {
            private let lock = NSLock()
            private var statusCode: Int = 200
            private var responseBody: String = "{\"ok\":true}"
            private var requests: [CapturedRequest] = []

            func reset(statusCode: Int, responseBody: String) {
                lock.lock()
                self.statusCode = statusCode
                self.responseBody = responseBody
                self.requests.removeAll()
                lock.unlock()
            }

            func recordAndGetResponse(_ req: CapturedRequest) -> (Int, String) {
                lock.lock()
                requests.append(req)
                let out = (statusCode, responseBody)
                lock.unlock()
                return out
            }

            func allRequests() -> [CapturedRequest] {
                lock.lock()
                defer { lock.unlock() }
                return requests
            }
        }

        private static let store = Store()

        static func reset(statusCode: Int = 200, responseBody: String = "{\"ok\":true}") {
            store.reset(statusCode: statusCode, responseBody: responseBody)
        }

        static var requests: [CapturedRequest] {
            store.allRequests()
        }

        static func makeConfiguration() -> URLSessionConfiguration {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [MockHTTPProtocol.self]
            return cfg
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buf, maxLength: buf.count)
                    if read <= 0 { break }
                    body.append(buf, count: read)
                }
            }

            let (statusCode, responseBody) = Self.store.recordAndGetResponse(
                CapturedRequest(method: method, path: path, body: body)
            )

            let data = Data(responseBody.utf8)
            let url = request.url ?? URL(string: "http://127.0.0.1:17388/")!
            let resp = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    // MARK: - 1. SFSpeechRecognizer Segment Rollover Merging

    @MainActor
    func testSFSpeechSegmentRolloverPreservesEarlierTranscript() {
        var committed = ""
        var current = ""

        let r1 = VoiceRecognizer.mergeSegmentTranscript(
            committedPrefix: &committed,
            currentSegment: &current,
            incoming: "帮我检查一下刚才的打包脚本"
        )
        XCTAssertFalse(r1.rolledOver)
        XCTAssertEqual(r1.merged, "帮我检查一下刚才的打包脚本")

        // Real SFSpeechRecognizer rollover starts with a short new segment (<45% length, no shared prefix)
        let r2 = VoiceRecognizer.mergeSegmentTranscript(
            committedPrefix: &committed,
            currentSegment: &current,
            incoming: "顺便"
        )
        XCTAssertTrue(r2.rolledOver)
        XCTAssertEqual(r2.merged, "帮我检查一下刚才的打包脚本顺便")

        let r3 = VoiceRecognizer.mergeSegmentTranscript(
            committedPrefix: &committed,
            currentSegment: &current,
            incoming: "顺便跑一下测试"
        )
        XCTAssertFalse(r3.rolledOver)
        XCTAssertEqual(r3.merged, "帮我检查一下刚才的打包脚本顺便跑一下测试")
    }

    // MARK: - 2. FrameVADTrimmer Transient Noise vs Sustained Speech

    func testFrameVADTrimmerResetsTransientClicksAndNeverAccumulatesTo200ms() {
        let trimmer = FrameVADTrimmer()
        trimmer.reset(skipCalibration: true)
        var loudFrame = [Int16](repeating: 0, count: 320)
        for i in 0..<320 {
            loudFrame[i] = Int16(sin(Double(i) * 0.25) * 14000.0)
        }
        let silentFrame = [Int16](repeating: 0, count: 320)

        var lastTelemetry = trimmer.ingest(pcm16Samples: silentFrame)
        for _ in 0..<15 {
            _ = trimmer.ingest(pcm16Samples: loudFrame)
            _ = trimmer.ingest(pcm16Samples: loudFrame)
            for _ in 0..<30 {
                lastTelemetry = trimmer.ingest(pcm16Samples: silentFrame)
            }
        }
        XCTAssertFalse(lastTelemetry.hasDetectedSpeech, "Isolated clicks must not accumulate to sustained speech")
    }

    func testFrameVADTrimmerPreservesConfirmedSustainedSpeechAcrossTrailingSilence() {
        let trimmer = FrameVADTrimmer()
        trimmer.reset(skipCalibration: true)
        var loudFrame = [Int16](repeating: 0, count: 320)
        for i in 0..<320 {
            loudFrame[i] = Int16(sin(Double(i) * 0.25) * 14000.0)
        }
        let silentFrame = [Int16](repeating: 0, count: 320)

        // Feed 15 consecutive 20ms speech frames (300ms >= 200ms onset)
        var lastTelemetry = trimmer.ingest(pcm16Samples: loudFrame)
        for _ in 0..<14 {
            lastTelemetry = trimmer.ingest(pcm16Samples: loudFrame)
        }
        XCTAssertTrue(lastTelemetry.hasDetectedSpeech)

        // Feed 25 trailing silence frames (500ms)
        for _ in 0..<25 {
            lastTelemetry = trimmer.ingest(pcm16Samples: silentFrame)
        }
        XCTAssertTrue(lastTelemetry.hasDetectedSpeech)
        XCTAssertGreaterThanOrEqual(lastTelemetry.trailingSilenceMs, 400)
    }

    // MARK: - 3. AudioPlayEvent Stale Generation Filter

    func testAudioPlayEventBackwardCompatibleGenDecodingAndStaleFilter() throws {
        let json = #"{"id":"a1","url":"/audio/tts-1.wav","text":"你好","interrupt":true,"gen":5}"#
        let evt = try JSONBridge.decoder.decode(AudioPlayEvent.self, from: Data(json.utf8))
        XCTAssertEqual(evt.gen, 5)
        XCTAssertTrue(AppDelegate.shouldDropStaleAudioPlay(eventGen: 4, activeVoiceTurnGen: 5, lastCompletedVoiceTurnGen: 4))
        XCTAssertTrue(AppDelegate.shouldDropStaleAudioPlay(eventGen: 5, activeVoiceTurnGen: 5, lastCompletedVoiceTurnGen: 5))
        XCTAssertFalse(AppDelegate.shouldDropStaleAudioPlay(eventGen: 6, activeVoiceTurnGen: 5, lastCompletedVoiceTurnGen: 5))
        XCTAssertFalse(AppDelegate.shouldDropStaleAudioPlay(eventGen: nil, activeVoiceTurnGen: 5, lastCompletedVoiceTurnGen: 5))
    }

    // MARK: - 4. DaemonClient Unload & Reserved Realtime Endpoint

    func testUnloadVoiceModelsSendsExpectedPostRequest() async {
        MockHTTPProtocol.reset(statusCode: 200, responseBody: "{\"ok\":true}")
        let client = DaemonClient(
            baseURLString: "http://127.0.0.1:17388",
            sessionConfiguration: MockHTTPProtocol.makeConfiguration()
        )
        defer { client.stop() }

        let ok = await client.unloadVoiceModels(target: "stt")
        XCTAssertTrue(ok)

        let reqs = MockHTTPProtocol.requests
        XCTAssertEqual(reqs.count, 1)
        XCTAssertEqual(reqs.first?.method, "POST")
        XCTAssertEqual(reqs.first?.path, "/api/voice/unload")
        let bodyObj = (try? JSONSerialization.jsonObject(with: reqs[0].body)) as? [String: Any]
        XCTAssertEqual(bodyObj?["target"] as? String, "stt")

        MockHTTPProtocol.reset(statusCode: 500, responseBody: "{\"ok\":false}")
        let errOK = await client.unloadVoiceModels()
        XCTAssertFalse(errOK)
    }

    func testRequestRealtimeVoiceSessionEndpoint() async {
        let body = #"{"ok":false,"status":"not_configured","provider":"none","message":"尚未接入实时语音模型，当前请使用按键问答或语音派活"}"#
        MockHTTPProtocol.reset(statusCode: 200, responseBody: body)
        let client = DaemonClient(
            baseURLString: "http://127.0.0.1:17388",
            sessionConfiguration: MockHTTPProtocol.makeConfiguration()
        )
        defer { client.stop() }

        let resp = await client.requestRealtimeVoiceSession()
        XCTAssertEqual(resp?.ok, false)
        XCTAssertEqual(resp?.status, "not_configured")
        XCTAssertEqual(resp?.provider, "none")
        XCTAssertEqual(MockHTTPProtocol.requests.first?.method, "POST")
        XCTAssertEqual(MockHTTPProtocol.requests.first?.path, "/api/voice/realtime/session")
    }

    // MARK: - 5. XCTest Diagnostic Log Isolation

    func testXCTestDiagnosticLogIsolation() {
        XCTAssertTrue(VoiceDiagnostics.isRunningUnderXCTest)
        XCTAssertNil(
            VoiceDiagnostics.resolvedLogFileURL,
            "VoiceDiagnostics must skip writing to ~/Library/Application Support/AgyPet/logs/voice.log under XCTest"
        )
    }

    // MARK: - 6. Voice Capsule Anchoring Above / Below Pet

    @MainActor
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
        XCTAssertEqual(fallbackFrame.minY, vf.minY + 30)
    }
}
