import Foundation
import AppKit
import WebKit

// MARK: - Transparent Floating NSPanel

final class OverlayPanel: NSPanel {
    var allowsKeyWindow: Bool = false

    override var canBecomeKey: Bool { allowsKeyWindow }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isMovableByWindowBackground = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        sharingType = enabled ? .none : .readOnly
    }
}

// MARK: - Weak ScriptMessageHandler (avoids WKUserContentController retain cycle)

final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private let handler: (String, Any) -> Void

    init(handler: @escaping (String, Any) -> Void) {
        self.handler = handler
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        handler(message.name, message.body)
    }
}

// MARK: - Custom Scheme Handler (agypet://app — zero file://, zero Origin: null)

@MainActor
final class AgyPetSchemeHandler: NSObject, WKURLSchemeHandler {
    nonisolated static let scheme = "agypet"
    nonisolated static let host = "app"
    nonisolated static let origin = "agypet://app"

    private final class SendableStreamBox: @unchecked Sendable {
        let stream: InputStream
        init(_ stream: InputStream) { self.stream = stream }
    }

    private let daemonBaseURL: URL
    private let proxySession: URLSession
    private var activeTasks: [ObjectIdentifier: (schemeTask: WKURLSchemeTask, dataTask: URLSessionDataTask)] = [:]
    private var pendingBodyStreamTasks: [ObjectIdentifier: WKURLSchemeTask] = [:]
    private let bodyReadQueue = DispatchQueue(label: "com.agypet.webview.bodyread", qos: .userInitiated)

    init(
        daemonBaseURL: URL = URL(string: "http://127.0.0.1:17388")!,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.daemonBaseURL = daemonBaseURL
        let cfg = sessionConfiguration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 60
            c.timeoutIntervalForResource = 300
            c.waitsForConnectivity = false
            c.requestCachePolicy = .reloadIgnoringLocalCacheData
            return c
        }()
        self.proxySession = URLSession(configuration: cfg)
        super.init()
    }

    deinit {
        proxySession.invalidateAndCancel()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)

        guard let url = urlSchemeTask.request.url else {
            finishError(urlSchemeTask, status: 400, message: "missing request url")
            return
        }
        guard url.scheme?.lowercased() == Self.scheme,
              url.host?.lowercased() == Self.host else {
            finishError(urlSchemeTask, status: 403, message: "forbidden origin")
            return
        }

        let path = url.path
        if Self.isProxyPath(path) {
            proxyToDaemon(urlSchemeTask: urlSchemeTask, taskID: taskID, origURL: url, retryOn401: true)
            return
        }

        serveBundledAsset(urlSchemeTask: urlSchemeTask, origURL: url)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask as AnyObject)
        pendingBodyStreamTasks.removeValue(forKey: taskID)
        if let entry = activeTasks.removeValue(forKey: taskID) {
            entry.dataTask.cancel()
        }
    }

    private static func isProxyPath(_ path: String) -> Bool {
        return path == "/api" || path.hasPrefix("/api/")
            || path == "/packs" || path.hasPrefix("/packs/")
            || path == "/audio" || path.hasPrefix("/audio/")
    }

    private nonisolated static func readInputStreamOffMain(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        var data = Data()
        let chunkSize = 65_536
        let maxBytes = 256 * 1024 * 1024 // 256 MB safety cap for pack/model multipart uploads
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while stream.hasBytesAvailable {
            let bytesRead = stream.read(&buffer, maxLength: chunkSize)
            if bytesRead <= 0 {
                break
            }
            data.append(buffer, count: bytesRead)
            if data.count >= maxBytes {
                break
            }
        }
        return data.isEmpty ? nil : data
    }

    private func proxyToDaemon(
        urlSchemeTask: WKURLSchemeTask,
        taskID: ObjectIdentifier,
        origURL: URL,
        retryOn401: Bool,
        cachedBody: Data? = nil
    ) {
        guard var comps = URLComponents(url: daemonBaseURL, resolvingAgainstBaseURL: false) else {
            activeTasks.removeValue(forKey: taskID)
            finishError(urlSchemeTask, status: 502, message: "invalid daemon base url")
            return
        }
        let rawPath = origURL.path.isEmpty ? "/" : origURL.path
        comps.path = rawPath
        comps.percentEncodedQuery = URLComponents(url: origURL, resolvingAgainstBaseURL: false)?.percentEncodedQuery
        guard let targetURL = comps.url else {
            activeTasks.removeValue(forKey: taskID)
            finishError(urlSchemeTask, status: 400, message: "invalid proxy target url")
            return
        }

        if cachedBody == nil,
           (urlSchemeTask.request.httpBody == nil || urlSchemeTask.request.httpBody?.isEmpty == true),
           let stream = urlSchemeTask.request.httpBodyStream {
            pendingBodyStreamTasks[taskID] = urlSchemeTask
            let box = SendableStreamBox(stream)
            bodyReadQueue.async { [weak self] in
                let streamedBody = Self.readInputStreamOffMain(box.stream)
                Task { @MainActor [weak self] in
                    guard let self = self,
                          let liveSchemeTask = self.pendingBodyStreamTasks.removeValue(forKey: taskID) else {
                        // Task was cancelled via webView(_:stop:) while reading the upload stream.
                        return
                    }
                    self.startProxyDataTask(
                        urlSchemeTask: liveSchemeTask,
                        taskID: taskID,
                        origURL: origURL,
                        targetURL: targetURL,
                        retryOn401: retryOn401,
                        resolvedBody: streamedBody
                    )
                }
            }
            return
        }

        let resolvedBody = cachedBody ?? urlSchemeTask.request.httpBody
        startProxyDataTask(
            urlSchemeTask: urlSchemeTask,
            taskID: taskID,
            origURL: origURL,
            targetURL: targetURL,
            retryOn401: retryOn401,
            resolvedBody: resolvedBody
        )
    }

    private func startProxyDataTask(
        urlSchemeTask: WKURLSchemeTask,
        taskID: ObjectIdentifier,
        origURL: URL,
        targetURL: URL,
        retryOn401: Bool,
        resolvedBody: Data?
    ) {

        var req = URLRequest(url: targetURL)
        req.httpMethod = urlSchemeTask.request.httpMethod ?? "GET"
        req.timeoutInterval = (resolvedBody?.count ?? 0) > 1_000_000 ? 180 : 60
        if let headers = urlSchemeTask.request.allHTTPHeaderFields {
            for (key, value) in headers {
                let lower = key.lowercased()
                if lower == "host" || lower == "origin" || lower == "referer"
                    || lower == "cookie" || lower == "authorization"
                    || lower == "content-length" || lower == "connection"
                    || lower == "transfer-encoding" {
                    continue
                }
                req.setValue(value, forHTTPHeaderField: key)
            }
        }
        if let body = resolvedBody, !body.isEmpty {
            req.httpBody = body
        }
        DaemonAuthTokenStore.shared.applyAuth(to: &req, forceReload: !retryOn401)

        let dataTask = proxySession.dataTask(with: req) { [weak self] data, response, error in
            let httpStatus = (response as? HTTPURLResponse)?.statusCode
            let httpMime = response?.mimeType
            let httpEncoding = response?.textEncodingName
            var rawHeaders: [String: String] = [:]
            if let fields = (response as? HTTPURLResponse)?.allHeaderFields {
                for (k, v) in fields {
                    rawHeaders[String(describing: k)] = String(describing: v)
                }
            }
            let hasError = (error != nil)
            let errCopy = error
            Task { @MainActor [weak self] in
                self?.handleProxyCompletion(
                    taskID: taskID,
                    origURL: origURL,
                    data: data,
                    statusCode: httpStatus,
                    rawHeaders: rawHeaders,
                    mimeType: httpMime,
                    textEncodingName: httpEncoding,
                    error: hasError ? errCopy : nil,
                    retryOn401: retryOn401,
                    cachedBody: resolvedBody
                )
            }
        }

        activeTasks[taskID] = (schemeTask: urlSchemeTask, dataTask: dataTask)
        dataTask.resume()
    }

    private func handleProxyCompletion(
        taskID: ObjectIdentifier,
        origURL: URL,
        data: Data?,
        statusCode: Int?,
        rawHeaders: [String: String],
        mimeType: String?,
        textEncodingName: String?,
        error: Error?,
        retryOn401: Bool,
        cachedBody: Data?
    ) {
        // If webView(_:stop:) already removed this task, never touch urlSchemeTask again.
        guard let entry = activeTasks[taskID] else {
            return
        }
        let urlSchemeTask = entry.schemeTask

        if statusCode == 401, retryOn401 {
            proxyToDaemon(
                urlSchemeTask: urlSchemeTask,
                taskID: taskID,
                origURL: origURL,
                retryOn401: false,
                cachedBody: cachedBody
            )
            return
        }

        activeTasks.removeValue(forKey: taskID)

        if let error = error {
            let body = Data("{\"ok\":false,\"error\":\"daemon unreachable\"}".utf8)
            let headers: [String: String] = [
                "Content-Type": "application/json; charset=utf-8",
                "Content-Length": "\(body.count)",
                "Cache-Control": "no-store",
                "Access-Control-Allow-Origin": Self.origin
            ]
            if let resp = HTTPURLResponse(url: origURL, statusCode: 502, httpVersion: "HTTP/1.1", headerFields: headers) {
                urlSchemeTask.didReceive(resp)
                urlSchemeTask.didReceive(body)
                urlSchemeTask.didFinish()
            } else {
                urlSchemeTask.didFailWithError(error)
            }
            return
        }

        let code = statusCode ?? 200
        let payload = data ?? Data()
        var outHeaders: [String: String] = [:]
        for (key, value) in rawHeaders {
            let lower = key.lowercased()
            if lower == "transfer-encoding" || lower == "connection"
                || lower == "keep-alive" || lower == "upgrade"
                || lower == "access-control-allow-origin"
                || lower == "access-control-expose-headers"
                || lower == "content-encoding"
                || lower == "content-length" {
                continue
            }
            outHeaders[key] = value
        }
        outHeaders["Content-Length"] = "\(payload.count)"
        outHeaders["Access-Control-Allow-Origin"] = Self.origin
        outHeaders["Access-Control-Expose-Headers"] = "Content-Length, Content-Range, Accept-Ranges, Content-Type"

        let outResp = HTTPURLResponse(
            url: origURL,
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: outHeaders
        ) ?? URLResponse(url: origURL, mimeType: mimeType, expectedContentLength: payload.count, textEncodingName: textEncodingName)

        urlSchemeTask.didReceive(outResp)
        if !payload.isEmpty {
            urlSchemeTask.didReceive(payload)
        }
        urlSchemeTask.didFinish()
    }

    private func serveBundledAsset(urlSchemeTask: WKURLSchemeTask, origURL: URL) {
        var rel = origURL.path
        while rel.hasPrefix("/") {
            rel.removeFirst()
        }
        if rel.isEmpty {
            rel = "settings.html"
        }
        guard Self.isSafeRelativePath(rel), let webRoot = WebResources.webRootURL() else {
            finishError(urlSchemeTask, status: 403, message: "forbidden asset path")
            return
        }

        let stdRoot = webRoot.standardizedFileURL
        let fileURL = stdRoot.appendingPathComponent(rel).standardizedFileURL
        let rootPrefix = stdRoot.path.hasSuffix("/") ? stdRoot.path : stdRoot.path + "/"
        guard fileURL.path.hasPrefix(rootPrefix) else {
            finishError(urlSchemeTask, status: 403, message: "path traversal forbidden")
            return
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir),
              !isDir.boolValue,
              let data = try? Data(contentsOf: fileURL) else {
            finishError(urlSchemeTask, status: 404, message: "asset not found")
            return
        }

        let mime = Self.mimeType(forPathExtension: fileURL.pathExtension)
        let headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-cache"
        ]
        let resp = HTTPURLResponse(url: origURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
            ?? URLResponse(url: origURL, mimeType: mime, expectedContentLength: data.count, textEncodingName: "utf-8")
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    private func finishError(_ urlSchemeTask: WKURLSchemeTask, status: Int, message: String) {
        let body = Data("{\"ok\":false,\"error\":\"\(message)\"}".utf8)
        let headers: [String: String] = [
            "Content-Type": "application/json; charset=utf-8",
            "Content-Length": "\(body.count)",
            "Cache-Control": "no-store"
        ]
        let url = urlSchemeTask.request.url ?? URL(string: "\(Self.origin)/")!
        if let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(resp)
            urlSchemeTask.didReceive(body)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(URLError(.noPermissionsToReadFile))
        }
    }

    private static func isSafeRelativePath(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.contains("\\"), !rel.contains("\0") else { return false }
        for seg in rel.split(separator: "/", omittingEmptySubsequences: false) {
            if seg.isEmpty || seg == "." || seg == ".." {
                return false
            }
        }
        return true
    }

    private static func mimeType(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "mp4": return "video/mp4"
        case "webm": return "video/webm"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }
}

// MARK: - Transparent WKWebView

class TransparentWKWebView: WKWebView {
    var onContextMenuRequested: ((NSEvent) -> NSMenu?)?
    var onHoverChanged: ((Bool) -> Void)?
    var onPointerMoved: ((CGFloat, CGFloat) -> Void)?

    private let opaqueBackground: Bool
    private let enableHoverTracking: Bool
    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerHovering = false

    private static var didPurgeStaleDiskCache = false

    static func makeConfiguration(
        daemonBaseURL: URL = URL(string: "http://127.0.0.1:17388")!,
        messageHandler: @escaping (String, Any) -> Void
    ) -> WKWebViewConfiguration {
        if !didPurgeStaleDiskCache {
            didPurgeStaleDiskCache = true
            let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
            WKWebsiteDataStore.default().removeData(ofTypes: cacheTypes, modifiedSince: .distantPast) {}
        }
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(AgyPetSchemeHandler(daemonBaseURL: daemonBaseURL), forURLScheme: AgyPetSchemeHandler.scheme)
        config.mediaTypesRequiringUserActionForPlayback = []
        let controller = WKUserContentController()
        let proxy = WeakScriptMessageHandler(handler: messageHandler)
        controller.add(proxy, name: "agyPet")
        controller.add(proxy, name: "pick3DModel")
        config.userContentController = controller
        return config
    }

    init(
        frame: NSRect,
        opaqueBackground: Bool = false,
        enableHoverTracking: Bool = true,
        daemonBaseURL: URL = URL(string: "http://127.0.0.1:17388")!,
        messageHandler: @escaping (String, Any) -> Void
    ) {
        self.opaqueBackground = opaqueBackground
        self.enableHoverTracking = enableHoverTracking
        let config = Self.makeConfiguration(daemonBaseURL: daemonBaseURL, messageHandler: messageHandler)
        super.init(frame: frame, configuration: config)
        setValue(opaqueBackground, forKey: "drawsBackground")
        underPageBackgroundColor = opaqueBackground
            ? NSColor(calibratedRed: 0.08, green: 0.07, blue: 0.14, alpha: 1.0)
            : .clear
        allowsMagnification = false
        allowsBackForwardNavigationGestures = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { opaqueBackground }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
            hoverTrackingArea = nil
        }
        guard enableHoverTracking else { return }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if enableHoverTracking && !isPointerHovering {
            isPointerHovering = true
            onHoverChanged?(true)
        }
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return }
        let nx = (loc.x / bounds.width) * 2.0 - 1.0
        let ny = (1.0 - loc.y / bounds.height) * 2.0 - 1.0
        onPointerMoved?(nx, ny)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isPointerHovering = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if let win = window, win.frame.insetBy(dx: -4, dy: -4).contains(NSEvent.mouseLocation) {
            return
        }
        isPointerHovering = false
        onHoverChanged?(false)
    }

    override func rightMouseDown(with event: NSEvent) {
        if let customMenu = onContextMenuRequested?(event) {
            NSMenu.popUpContextMenu(customMenu, with: event, for: self)
            return
        }
        super.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if let customMenu = onContextMenuRequested?(event) {
            return customMenu
        }
        return nil // Suppress default Safari "Reload / Inspect" context menu
    }
}

// MARK: - Pet Interactive WKWebView (120Hz native drag + ⌘-scroll zoom + edge hover)

final class PetInteractiveWebView: TransparentWKWebView {
    var onDragBegan: (() -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    var onCommandScrollZoom: ((CGFloat) -> Void)?

    private var mouseDownScreenPoint: NSPoint?
    private var initialWindowOrigin: NSPoint?
    private var isDragging = false
    private var dragBlockedForPress = false

    private func isPointInInteractiveChrome(_ loc: NSPoint) -> Bool {
        guard bounds.height > 0 else { return false }
        let distFromBottom = isFlipped ? (bounds.height - loc.y) : loc.y
        let dockZoneHeight = max(44.0, min(54.0, bounds.height * 0.21))
        if distFromBottom <= dockZoneHeight {
            return true
        }
        return false
    }

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        let blocked = isPointInInteractiveChrome(loc)
        dragBlockedForPress = blocked
        isDragging = false
        if blocked {
            mouseDownScreenPoint = nil
            initialWindowOrigin = nil
        } else {
            mouseDownScreenPoint = NSEvent.mouseLocation
            initialWindowOrigin = window?.frame.origin
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !dragBlockedForPress,
              let startMouse = mouseDownScreenPoint,
              let startOrigin = initialWindowOrigin else {
            super.mouseDragged(with: event)
            return
        }
        let current = NSEvent.mouseLocation
        let dx = current.x - startMouse.x
        let dy = current.y - startMouse.y

        if !isDragging && hypot(dx, dy) > 3.0 {
            isDragging = true
            onDragBegan?()
        }

        if isDragging {
            let newOrigin = NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy)
            onDragMoved?(newOrigin)
        } else {
            super.mouseDragged(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasDragging = isDragging
        mouseDownScreenPoint = nil
        initialWindowOrigin = nil
        isDragging = false
        dragBlockedForPress = false

        if wasDragging {
            onDragEnded?()
        } else {
            super.mouseUp(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) {
            let delta = event.scrollingDeltaY
            if abs(delta) > 0.01 {
                // Smooth proportional delta for trackpad & mouse wheel
                let factor: CGFloat = event.hasPreciseScrollingDeltas ? 0.0045 : 0.035
                onCommandScrollZoom?(delta * factor)
            }
            return
        }
        // Ignore normal scroll so pet view never scrolls accidentally
    }
}

// MARK: - Resource Locator

enum WebResources {
    static func appURL(forPage filename: String) -> URL {
        let clean = filename.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: "\(AgyPetSchemeHandler.origin)/\(clean)")!
    }

    static func webRootURL() -> URL? {
        if let settingsURL = url(forPage: "settings.html") {
            return settingsURL.deletingLastPathComponent()
        }
        if let petURL = url(forPage: "pet.html") {
            return petURL.deletingLastPathComponent()
        }
        return nil
    }

    static func url(forPage filename: String) -> URL? {
        let fm = FileManager.default

        // 1. .app Bundle Contents/Resources/web/... (never fatalErrors inside .app)
        if let mainURL = Bundle.main.url(forResource: filename, withExtension: nil, subdirectory: "web") {
            return mainURL
        }
        if let resURL = Bundle.main.resourceURL {
            let direct = resURL.appendingPathComponent("web").appendingPathComponent(filename)
            if fm.fileExists(atPath: direct.path) {
                return direct
            }
            let nested = resURL
                .appendingPathComponent("AgyPetApp_AgyPetApp.bundle")
                .appendingPathComponent("web")
                .appendingPathComponent(filename)
            if fm.fileExists(atPath: nested.path) {
                return nested
            }
        }

        // 2. SwiftPM build output (swift run / .build/debug/AgyPetApp_AgyPetApp.bundle)
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let spmBundleNested = execDir
                .appendingPathComponent("AgyPetApp_AgyPetApp.bundle")
                .appendingPathComponent("Contents/Resources/web")
                .appendingPathComponent(filename)
            if fm.fileExists(atPath: spmBundleNested.path) {
                return spmBundleNested
            }
            let spmBundleFlat = execDir
                .appendingPathComponent("AgyPetApp_AgyPetApp.bundle")
                .appendingPathComponent("web")
                .appendingPathComponent(filename)
            if fm.fileExists(atPath: spmBundleFlat.path) {
                return spmBundleFlat
            }
        }

        // 3. Fallback to SwiftPM Bundle.module
        if let moduleURL = Bundle.module.url(forResource: filename, withExtension: nil, subdirectory: "web") {
            return moduleURL
        }

        return nil
    }
}
