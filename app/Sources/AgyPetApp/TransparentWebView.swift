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

    static func makeConfiguration(messageHandler: @escaping (String, Any) -> Void) -> WKWebViewConfiguration {
        if !didPurgeStaleDiskCache {
            didPurgeStaleDiskCache = true
            let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
            WKWebsiteDataStore.default().removeData(ofTypes: cacheTypes, modifiedSince: .distantPast) {}
        }
        let config = WKWebViewConfiguration()
        config.preferences.setValue(true, forKey: "allowFileAccessFromFileURLs")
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
        messageHandler: @escaping (String, Any) -> Void
    ) {
        self.opaqueBackground = opaqueBackground
        self.enableHoverTracking = enableHoverTracking
        let config = Self.makeConfiguration(messageHandler: messageHandler)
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
