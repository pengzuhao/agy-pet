import XCTest
import CryptoKit
import Darwin
@testable import AgyPetApp

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func withValue<R>(_ body: (inout T) -> R) -> R {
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

// MARK: - Loopback Raw-Socket RFC 6455 Test Server

/// Lightweight raw-socket RFC 6455 WebSocket server mimicking `daemon/internal/server/voice_ws.go`:
/// performs HTTP 101 Switching Protocols upgrade, optionally enqueues `{"type":"hello"}` immediately,
/// sends empty `0x89 0x00` Ping frames, parses masked client frames (Pong `0x8A`, Text `0x81`,
/// Close `0x88`), and supports scripted stall / drop behaviors per connection index.
private final class MockVoiceWSServer: @unchecked Sendable {
    enum ConnectionScript: Sendable {
        /// Mimics `voice_ws.go`: immediately sends `hello`, sends `pingCount` empty Ping frames,
        /// optionally pushes a `stream_tts_start` JSON text frame and a binary PCM frame,
        /// and keeps reading client frames until close.
        case helloAndPings(
            pingCount: Int,
            pingIntervalMs: Int,
            sendTTSStartGen: UInt64? = nil,
            sendPCM: Data? = nil
        )
        /// Completes HTTP 101 upgrade, sends NO `hello` frame, and holds socket open until client cancels.
        case stallAfterUpgrade
        /// Sends `hello` immediately, waits `dropAfterMs`, then closes the socket.
        case helloThenDrop(dropAfterMs: Int)
        /// Completes HTTP 101 upgrade and closes immediately without sending `hello`.
        case closeImmediatelyAfterUpgrade
    }

    private static let wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    private let lock = NSLock()
    private let listenFD: Int32
    let port: UInt16
    private let scripts: [ConnectionScript]
    private var stopped = false
    private var activeClientFDs: Set<Int32> = []

    private var _connectionCount = 0
    private var _pongCountsByConnection: [Int: Int] = [:]
    private var _receivedTextMessages: [String] = []
    private var _closedConnections: Set<Int> = []

    private let acceptQueue = DispatchQueue(label: "com.agypet.tests.ws-accept", qos: .userInitiated)
    private let connQueue = DispatchQueue(label: "com.agypet.tests.ws-conn", qos: .userInitiated, attributes: .concurrent)

    var connectionCount: Int {
        lock.withLock { _connectionCount }
    }

    func pongCount(forConnection index: Int) -> Int {
        lock.withLock { _pongCountsByConnection[index] ?? 0 }
    }

    var totalPongCount: Int {
        lock.withLock { _pongCountsByConnection.values.reduce(0, +) }
    }

    var receivedTextMessages: [String] {
        lock.withLock { _receivedTextMessages }
    }

    func didConnectionClose(_ index: Int) -> Bool {
        lock.withLock { _closedConnections.contains(index) }
    }

    init(scripts: [ConnectionScript]) throws {
        self.scripts = scripts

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
        addr.sin_port = 0 // OS assigns an ephemeral loopback port
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let err = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: err)
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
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
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        acceptQueue.async { [weak self] in
            self?.runAcceptLoop()
        }
    }

    deinit {
        stop()
    }

    func stop() {
        let fdsToClose: [Int32] = lock.withLock {
            guard !stopped else { return [] }
            stopped = true
            let clients = Array(activeClientFDs)
            activeClientFDs.removeAll()
            return clients
        }
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        _ = Darwin.close(listenFD)
        for cfd in fdsToClose {
            _ = Darwin.shutdown(cfd, SHUT_RDWR)
            _ = Darwin.close(cfd)
        }
    }

    private func runAcceptLoop() {
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if cfd < 0 {
                if lock.withLock({ stopped }) { break }
                if errno == EINTR { continue }
                break
            }

            var yes: Int32 = 1
            _ = Darwin.setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

            let (connIndex, isStopped): (Int, Bool) = lock.withLock {
                if stopped { return (0, true) }
                activeClientFDs.insert(cfd)
                _connectionCount += 1
                return (_connectionCount, false)
            }
            if isStopped {
                _ = Darwin.close(cfd)
                break
            }

            let script = scripts.indices.contains(connIndex - 1)
                ? scripts[connIndex - 1]
                : (scripts.last ?? .helloAndPings(pingCount: 1, pingIntervalMs: 50))

            connQueue.async { [weak self] in
                self?.handleClient(fd: cfd, connIndex: connIndex, script: script)
            }
        }
    }

    private func handleClient(fd: Int32, connIndex: Int, script: ConnectionScript) {
        defer {
            lock.withLock {
                activeClientFDs.remove(fd)
                _closedConnections.insert(connIndex)
            }
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }

        // 1. Read HTTP upgrade request headers up to \r\n\r\n
        guard let reqHeader = Self.readHTTPHeaders(fd: fd),
              let wsKey = Self.extractHeader(named: "sec-websocket-key", from: reqHeader) else {
            return
        }

        // 2. Write RFC 6455 101 Switching Protocols response
        let accept = Self.computeAccept(wsKey)
        let response =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
        guard Self.writeAll(fd: fd, data: Data(response.utf8)) else {
            return
        }

        let helloPayload = Data(
            #"{"type":"hello","protocol":"agy-voice-v1","sample_rate":24000,"channels":1,"bits":16}"#.utf8
        )

        switch script {
        case .closeImmediatelyAfterUpgrade:
            return

        case .stallAfterUpgrade:
            // Intentionally send NO hello frame; block reading until client cancels/closes socket.
            var byte: UInt8 = 0
            while true {
                let n = Darwin.recv(fd, &byte, 1, 0)
                if n <= 0 { break }
            }
            return

        case .helloThenDrop(let dropAfterMs):
            guard Self.writeWSFrame(fd: fd, opcode: 0x1, payload: helloPayload) else { return }
            usleep(useconds_t(max(10, dropAfterMs) * 1000))
            // Send close frame and tear down socket
            _ = Self.writeWSFrame(fd: fd, opcode: 0x8, payload: Data())
            return

        case .helloAndPings(let pingCount, let pingIntervalMs, let sendTTSStartGen, let sendPCM):
            // Mimic voice_ws.go: enqueue hello immediately after 101 upgrade.
            guard Self.writeWSFrame(fd: fd, opcode: 0x1, payload: helloPayload) else { return }

            let writeLock = NSLock()
            let readerDone = LockedBox(false)

            // Spawn writer task that sends empty RFC 6455 Ping frames (0x89 0x00) and optional frames.
            connQueue.async {
                if let gen = sendTTSStartGen {
                    let evt = Data(#"{"type":"stream_tts_start","gen":\#(gen),"sample_rate":24000,"channels":1,"bits":16}"#.utf8)
                    writeLock.withLock {
                        _ = Self.writeWSFrame(fd: fd, opcode: 0x1, payload: evt)
                    }
                }
                if let pcm = sendPCM, !pcm.isEmpty {
                    writeLock.withLock {
                        _ = Self.writeWSFrame(fd: fd, opcode: 0x2, payload: pcm)
                    }
                }
                for _ in 0..<pingCount {
                    usleep(useconds_t(max(10, pingIntervalMs) * 1000))
                    if readerDone.current { break }
                    let ok = writeLock.withLock {
                        // Exact wire bytes of voice_ws.go empty Ping frame: FIN=1, op=0x9, len=0 -> 0x89 0x00
                        Self.writeAll(fd: fd, data: Data([0x89, 0x00]))
                    }
                    if !ok { break }
                }
            }

            // Read client frames (Pong 0xA, Text 0x1, Ping 0x9, Close 0x8)
            while let frame = Self.readWSFrame(fd: fd) {
                switch frame.opcode {
                case 0xA: // Pong
                    lock.withLock {
                        _pongCountsByConnection[connIndex, default: 0] += 1
                    }
                case 0x9: // Ping from client -> reply Pong
                    _ = writeLock.withLock {
                        Self.writeWSFrame(fd: fd, opcode: 0xA, payload: frame.payload)
                    }
                case 0x1: // Text control message from client
                    if let text = String(data: frame.payload, encoding: .utf8) {
                        lock.withLock {
                            _receivedTextMessages.append(text)
                        }
                    }
                case 0x8: // Close
                    _ = writeLock.withLock {
                        Self.writeWSFrame(fd: fd, opcode: 0x8, payload: Data())
                    }
                    readerDone.withValue { $0 = true }
                    return
                default:
                    break
                }
            }
            readerDone.withValue { $0 = true }
        }
    }

    private static func computeAccept(_ key: String) -> String {
        let combined = Data((key.trimmingCharacters(in: .whitespacesAndNewlines) + wsGUID).utf8)
        let digest = Insecure.SHA1.hash(data: combined)
        return Data(digest).base64EncodedString()
    }

    private static func readHTTPHeaders(fd: Int32) -> String? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while buffer.count < 16_384 {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.range(of: delimiter) != nil {
                return String(data: buffer, encoding: .utf8)
            }
        }
        return nil
    }

    private static func extractHeader(named lowerName: String, from rawHTTP: String) -> String? {
        for line in rawHTTP.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == lowerName {
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        guard count > 0 else { return Data() }
        var out = Data(count: count)
        var offset = 0
        while offset < count {
            let n = out.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
            }
            if n <= 0 { return nil }
            offset += n
        }
        return out
    }

    private static func readWSFrame(fd: Int32) -> (opcode: UInt8, payload: Data)? {
        guard let hdr = readExact(fd: fd, count: 2) else { return nil }
        let opcode = hdr[0] & 0x0F
        let masked = (hdr[1] & 0x80) != 0
        var length = UInt64(hdr[1] & 0x7F)
        if length == 126 {
            guard let ext = readExact(fd: fd, count: 2) else { return nil }
            length = (UInt64(ext[0]) << 8) | UInt64(ext[1])
        } else if length == 127 {
            guard let ext = readExact(fd: fd, count: 8) else { return nil }
            length = 0
            for b in ext { length = (length << 8) | UInt64(b) }
        }
        if length > 2 * 1024 * 1024 { return nil }

        var maskKey: Data?
        if masked {
            guard let mk = readExact(fd: fd, count: 4) else { return nil }
            maskKey = mk
        }

        guard var payload = readExact(fd: fd, count: Int(length)) else { return nil }
        if let mk = maskKey, !payload.isEmpty {
            payload.withUnsafeMutableBytes { rawBuf in
                let bytes = rawBuf.bindMemory(to: UInt8.self)
                for i in 0..<bytes.count {
                    bytes[i] ^= mk[i % 4]
                }
            }
        }
        return (opcode, payload)
    }

    private static func writeWSFrame(fd: Int32, opcode: UInt8, payload: Data) -> Bool {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        let n = payload.count
        if n < 126 {
            frame.append(UInt8(n))
        } else if n <= 65_535 {
            frame.append(126)
            frame.append(UInt8((n >> 8) & 0xFF))
            frame.append(UInt8(n & 0xFF))
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((UInt64(n) >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return writeAll(fd: fd, data: frame)
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        var offset = 0
        return data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return false }
            while offset < data.count {
                let n = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
    }
}

// MARK: - VoiceWebSocketClientTests

final class VoiceWebSocketClientTests: XCTestCase {

    /// Polls a condition on a short interval without blocking MainActor so MainActor callbacks execute freely.
    private func waitUntil(
        timeout: TimeInterval,
        pollIntervalNs: UInt64 = 25_000_000,
        _ condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return condition()
    }

    /// Mimics `daemon/internal/server/voice_ws.go`:
    /// 1. Server immediately enqueues `{"type":"hello"}` after 101 upgrade.
    /// 2. Server sends multiple empty `0x89 0x00` RFC 6455 Ping frames.
    /// 3. Verifies client completes handshake without stalling, replies with RFC 6455 Pong (`0x8A`),
    ///    stays connected, delivers downlink `stream_tts_start` + binary PCM frames, and sends
    ///    uplink `abort` / `played_progress` control frames intact.
    func testImmediateHelloAndEmptyPingPongKeepsConnectionAlive() async throws {
        let expectedPCM = Data((0..<640).map { UInt8($0 & 0xFF) })
        let server = try MockVoiceWSServer(scripts: [
            .helloAndPings(
                pingCount: 4,
                pingIntervalMs: 90,
                sendTTSStartGen: 42,
                sendPCM: expectedPCM
            )
        ])
        defer { server.stop() }

        let client = DaemonClient(baseURLString: "http://127.0.0.1:\(server.port)")
        client.voiceWSHandshakeTimeoutSec = 3.0
        client.voiceWSInitialBackoffSec = 0.1
        defer { client.stop() }

        let connectedEvents = LockedBox<[Bool]>([])
        let receivedStartGen = LockedBox<UInt64?>(nil)
        let receivedPCM = LockedBox<Data>(Data())

        client.onVoiceWSConnectedChanged = { connected in
            connectedEvents.withValue { $0.append(connected) }
        }
        client.onStreamTTSStart = { evt in
            receivedStartGen.withValue { $0 = evt.gen }
        }
        client.onVoiceStreamPCMChunk = { chunk in
            receivedPCM.withValue { $0.append(chunk) }
        }

        client.startVoiceWebSocket()

        // Wait for immediate hello handshake + all 4 empty Ping -> Pong exchanges
        let gotAllPongs = await waitUntil(timeout: 4.0) {
            client.isVoiceWebSocketConnected
                && server.pongCount(forConnection: 1) >= 4
                && receivedStartGen.current == 42
                && receivedPCM.current == expectedPCM
        }
        XCTAssertTrue(gotAllPongs, "Expected connected WS with >=4 Pong replies, stream_tts_start, and PCM chunk; pongs=\(server.pongCount(forConnection: 1)) connected=\(client.isVoiceWebSocketConnected)")

        // Connection must remain healthy (single connection, no spurious disconnect)
        XCTAssertEqual(server.connectionCount, 1)
        XCTAssertTrue(client.isVoiceWebSocketConnected)
        XCTAssertEqual(connectedEvents.current, [true])

        // Verify uplink abort and played_progress frames still work intact
        client.sendVoiceWSPlayedProgress(gen: 42, playedMs: 320)
        client.sendVoiceWSAbort(gen: 42, playedMs: 480, spokenChars: 6, partialSpokenText: "hello")

        let gotUplink = await waitUntil(timeout: 2.0) {
            let msgs = server.receivedTextMessages
            return msgs.contains(where: { $0.contains(#""type":"played_progress""#) && $0.contains("320") })
                && msgs.contains(where: { $0.contains(#""type":"abort""#) && $0.contains("480") })
        }
        XCTAssertTrue(gotUplink, "Expected server to receive played_progress and abort uplink JSON frames; got=\(server.receivedTextMessages)")

        // Clean stop must disconnect and notify false
        client.stopVoiceWebSocket()
        let disconnected = await waitUntil(timeout: 2.0) {
            !client.isVoiceWebSocketConnected && connectedEvents.current == [true, false]
        }
        XCTAssertTrue(disconnected, "Expected clean disconnect notification on stopVoiceWebSocket(); events=\(connectedEvents.current)")
    }

    /// Negative test 1: Server upgrades to 101 and stalls forever without sending `hello`.
    /// Verifies client enforces the bounded handshake timeout, cancels the dead socket without
    /// hanging, and reconnects cleanly to a healthy server on attempt #2.
    func testStalledServerWithoutHelloTimesOutAndReconnectsCleanly() async throws {
        let server = try MockVoiceWSServer(scripts: [
            .stallAfterUpgrade,
            .helloAndPings(pingCount: 2, pingIntervalMs: 80)
        ])
        defer { server.stop() }

        let client = DaemonClient(baseURLString: "http://127.0.0.1:\(server.port)")
        client.voiceWSHandshakeTimeoutSec = 0.35
        client.voiceWSInitialBackoffSec = 0.08
        client.voiceWSMaxBackoffSec = 0.2
        defer { client.stop() }

        let connectedEvents = LockedBox<[Bool]>([])
        client.onVoiceWSConnectedChanged = { connected in
            connectedEvents.withValue { $0.append(connected) }
        }

        let start = Date()
        client.startVoiceWebSocket()

        let recovered = await waitUntil(timeout: 4.0) {
            server.connectionCount >= 2
                && server.didConnectionClose(1)
                && client.isVoiceWebSocketConnected
                && server.pongCount(forConnection: 2) >= 2
        }
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(recovered, "Expected timeout on stalled conn #1 and clean reconnect on conn #2; conns=\(server.connectionCount) conn1Closed=\(server.didConnectionClose(1)) connected=\(client.isVoiceWebSocketConnected) pongs2=\(server.pongCount(forConnection: 2))")
        XCTAssertGreaterThanOrEqual(elapsed, 0.30, "Handshake timeout should elapse before cancelling stalled conn #1")
        XCTAssertLessThan(elapsed, 3.5, "Client must not hang on stalled WebSocket handshake")
        // Stalled connection #1 never emitted connected(true); only connection #2 did.
        XCTAssertEqual(connectedEvents.current, [true])

        client.stopVoiceWebSocket()
    }

    /// Negative test 2: Server sends `hello` then drops the connection abruptly.
    /// Verifies client transitions connected -> disconnected cleanly and reconnects on attempt #2.
    func testServerDisconnectExitsCleanlyAndReconnects() async throws {
        let server = try MockVoiceWSServer(scripts: [
            .helloThenDrop(dropAfterMs: 120),
            .helloAndPings(pingCount: 2, pingIntervalMs: 80)
        ])
        defer { server.stop() }

        let client = DaemonClient(baseURLString: "http://127.0.0.1:\(server.port)")
        client.voiceWSHandshakeTimeoutSec = 2.0
        client.voiceWSInitialBackoffSec = 0.08
        client.voiceWSMaxBackoffSec = 0.2
        defer { client.stop() }

        let connectedEvents = LockedBox<[Bool]>([])
        client.onVoiceWSConnectedChanged = { connected in
            connectedEvents.withValue { $0.append(connected) }
        }

        client.startVoiceWebSocket()

        let reconnected = await waitUntil(timeout: 4.0) {
            server.connectionCount >= 2
                && client.isVoiceWebSocketConnected
                && server.pongCount(forConnection: 2) >= 2
                && connectedEvents.current == [true, false, true]
        }
        XCTAssertTrue(reconnected, "Expected [true, false, true] reconnect cycle with Pong replies on conn #2; events=\(connectedEvents.current) conns=\(server.connectionCount) pongs2=\(server.pongCount(forConnection: 2))")

        client.stopVoiceWebSocket()
    }

    /// Negative test 3: Server closes socket immediately after 101 upgrade without sending `hello`.
    /// Verifies client exits cleanly without marking connected and reconnects cleanly on attempt #2.
    func testServerCloseBeforeHelloExitsCleanlyAndReconnects() async throws {
        let server = try MockVoiceWSServer(scripts: [
            .closeImmediatelyAfterUpgrade,
            .helloAndPings(pingCount: 2, pingIntervalMs: 80)
        ])
        defer { server.stop() }

        let client = DaemonClient(baseURLString: "http://127.0.0.1:\(server.port)")
        client.voiceWSHandshakeTimeoutSec = 2.0
        client.voiceWSInitialBackoffSec = 0.08
        client.voiceWSMaxBackoffSec = 0.2
        defer { client.stop() }

        let connectedEvents = LockedBox<[Bool]>([])
        client.onVoiceWSConnectedChanged = { connected in
            connectedEvents.withValue { $0.append(connected) }
        }

        client.startVoiceWebSocket()

        let recovered = await waitUntil(timeout: 4.0) {
            server.connectionCount >= 2
                && server.didConnectionClose(1)
                && client.isVoiceWebSocketConnected
                && server.pongCount(forConnection: 2) >= 2
        }
        XCTAssertTrue(recovered, "Expected clean exit on immediate close and reconnect on conn #2; conns=\(server.connectionCount) connected=\(client.isVoiceWebSocketConnected) pongs2=\(server.pongCount(forConnection: 2))")
        XCTAssertEqual(connectedEvents.current, [true])

        client.stopVoiceWebSocket()
    }
}
