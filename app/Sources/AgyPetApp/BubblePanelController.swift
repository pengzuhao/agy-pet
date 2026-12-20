import Foundation
import AppKit
import WebKit

@MainActor
final class BubblePanelController: NSObject, WKNavigationDelegate {
    private struct StackedBubbleItem {
        let id: String
        let text: String
        let emotion: String
        let kind: String
        let systemEvent: String?
        let category: String?
        let actions: [String]?
        let richActions: [BubbleAction]?
        let audioId: String?
        var isSpeaking: Bool
        var isPaused: Bool
        var expandedTopProcesses: Bool
    }

    let panel: OverlayPanel
    private(set) var webView: TransparentWKWebView?

    private var isWebLoaded = false
    private var hasStartedLoad = false
    private var pendingJS: [String] = []

    private var petFrame: NSRect = .zero
    private var bubbleOffsetY: CGFloat = 14.0
    private var bubbleScale: Double = 1.0
    private var bubblePosition: String = "smart_side"
    private var desiredSize: NSSize = NSSize(width: 300, height: 96)

    private var isVisible = false
    private var isSuppressed = false
    private var isListening = false
    private(set) var isShowingQuota = false
    private(set) var isQuotaPinned = false
    private(set) var isShowingSystem = false
    private var isHoveringBubble = false
    private var isHoveringPetPanel = false
    private var isHoveringQuotaTrigger = false
    private let quotaHoverGraceSec: TimeInterval = 0.55
    private var characterSelfName: String = "大肥鱼"
    private var characterEmoji: String = "✦"
    private var activeApproval: ApprovalRequest?
    private var dismissTimer: Timer?
    private var quotaHoverHideTimer: Timer?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?

    private var bubbleStack: [StackedBubbleItem] = []
    private let maxVisibleBubbles = 2
    private var lastTailPosition: String = ""
    private var lastTailOffset: Int = -1
    private var lastTailOffsetY: Int = -1
    private var lastBubbleTTLMs: Int = 6500
    private var playbackState: AudioPlaybackState = .idle
    private var ttsEnabled: Bool = true
    private var latestTopProcesses: [ProcessStat] = []

    var onApprovalDecision: ((String, String) -> Void)?
    var onQuotaRefreshRequested: (() -> Void)?
    var onSystemRefreshRequested: (() -> Void)?
    var onBubbleAction: ((_ kind: String, _ value: String, _ systemEvent: String) -> Void)?
    var onSnoozeCategory: ((_ category: String, _ systemEvent: String, _ durationSec: Int) -> Void)?
    var onTopProcessesRequested: ((_ bubbleId: String) -> Void)?
    var onListeningCancelRequested: (() -> Void)?
    var onTogglePauseRequested: (() -> Void)?
    var onSkipAudioRequested: (() -> Void)?
    var onStopSpeechRequested: (() -> Void)?
    var onToggleMuteRequested: (() -> Void)?
    var shouldIgnoreQuotaOutsideClick: (() -> Bool)?
    var onQuotaStateChanged: ((_ visible: Bool, _ pinned: Bool) -> Void)?

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: 310, height: 110)
        self.panel = OverlayPanel(contentRect: initialRect)
        super.init()

        panel.alphaValue = 0.0
        panel.orderOut(nil) // Completely hidden by default; WKWebView lazy-creates on first show
    }

    private func ensureWebViewLoaded() {
        guard !hasStartedLoad else { return }
        hasStartedLoad = true

        let wv = TransparentWKWebView(frame: NSRect(origin: .zero, size: panel.contentLayoutRect.size)) { [weak self] name, body in
            Task { @MainActor [weak self] in
                self?.handleJSMessage(name: name, body: body)
            }
        }
        wv.autoresizingMask = [.width, .height]
        wv.navigationDelegate = self
        wv.onHoverChanged = { [weak self] hovering in
            guard let self = self else { return }
            self.isHoveringBubble = hovering
            if hovering {
                self.quotaHoverHideTimer?.invalidate()
                self.quotaHoverHideTimer = nil
                if !self.isShowingQuota && !self.isShowingSystem && !self.isListening && self.activeApproval == nil && !self.bubbleStack.isEmpty {
                    self.dismissTimer?.invalidate()
                    self.dismissTimer = nil
                }
            } else {
                self.scheduleQuotaHoverHideIfNeeded()
                self.scheduleBubbleDismissIfNeeded()
            }
        }
        panel.contentView = wv
        self.webView = wv

        if let url = WebResources.url(forPage: "bubble.html") {
            wv.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        panel.applyAntiScreenshare(enabled)
    }

    func setSuppressed(_ suppressed: Bool) {
        isSuppressed = suppressed
        if suppressed {
            if isShowingQuota || isShowingSystem {
                hidePanel()
            } else {
                panel.orderOut(nil)
            }
        } else if isVisible {
            reposition()
            panel.orderFrontRegardless()
        }
    }

    func setBubbleScale(_ newScale: Double, force: Bool = false) {
        let clamped = ScalePreset.clampBubble(newScale)
        if !force && abs(clamped - bubbleScale) < 0.0001 {
            return
        }
        bubbleScale = clamped
        evalJS("window.agyBubble && window.agyBubble.setScale(\(bubbleScale))")
        reposition()
    }

    func setBubblePosition(_ newPos: String, force: Bool = false) {
        let normalized = AppConfig.normalizeBubblePosition(newPos)
        if !force && normalized == bubblePosition {
            return
        }
        bubblePosition = normalized
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func setCharacterIdentity(selfName: String, emoji: String? = nil, force: Bool = false) {
        let trimmed = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextName = trimmed.isEmpty ? characterSelfName : trimmed
        let nextEmoji = (emoji != nil && !emoji!.isEmpty) ? emoji! : characterEmoji
        if !force && nextName == characterSelfName && nextEmoji == characterEmoji {
            return
        }
        characterSelfName = nextName
        characterEmoji = nextEmoji
        if let json = JSONBridge.dictToJSONString([
            "selfName": characterSelfName,
            "emoji": characterEmoji
        ]) {
            evalJS("window.agyBubble && window.agyBubble.setCharacter(\(json))")
        }
    }

    func updateAnchor(petFrame: NSRect, bubbleOffsetY: CGFloat) {
        self.petFrame = petFrame
        self.bubbleOffsetY = bubbleOffsetY
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    // MARK: - Display Modes

    func setTTSEnabled(_ enabled: Bool) {
        guard ttsEnabled != enabled else { return }
        ttsEnabled = enabled
        if !bubbleStack.isEmpty && !isListening && !isShowingQuota && !isShowingSystem && activeApproval == nil {
            renderBubbleStack()
        }
    }

    func updatePlaybackState(_ state: AudioPlaybackState) {
        guard playbackState != state else { return }
        playbackState = state
        syncSpeakingFlagsOnStack()
        if !bubbleStack.isEmpty && !isListening && !isShowingQuota && !isShowingSystem && activeApproval == nil {
            renderBubbleStack()
            if state.isActive {
                dismissTimer?.invalidate()
                dismissTimer = nil
            } else {
                scheduleBubbleDismissIfNeeded(ttlMs: max(4500, lastBubbleTTLMs))
            }
        }
    }

    func showBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        pushBubble(bubble, audioID: audioID, replaceStack: replaceStack)
    }

    func pushBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        let trimmed = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !isListening else { return }
        if activeApproval != nil { return } // Don't cover an active approval card

        clearQuotaState()
        dismissTimer?.invalidate()
        dismissTimer = nil

        if replaceStack || bubble.kind == "showcase" {
            bubbleStack.removeAll()
        }

        let itemID = bubble.id.isEmpty ? UUID().uuidString : bubble.id
        let isCurSpeaking = (audioID != nil && playbackState.activeAudioID == audioID && playbackState.isPlaying)
        let isCurPaused = (audioID != nil && playbackState.activeAudioID == audioID && playbackState.isPaused)
        let resolvedCategory: String? = {
            if let cat = bubble.category?.trimmingCharacters(in: .whitespacesAndNewlines), !cat.isEmpty {
                return cat.lowercased()
            }
            if let sysEv = bubble.systemEvent?.trimmingCharacters(in: .whitespacesAndNewlines), !sysEv.isEmpty {
                return SystemMonitor.category(forEvent: sysEv)
            }
            return nil
        }()

        if let existingIdx = bubbleStack.firstIndex(where: { $0.id == itemID || ($0.text == trimmed && $0.kind == bubble.kind) }) {
            bubbleStack[existingIdx] = StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                systemEvent: bubble.systemEvent,
                category: resolvedCategory ?? bubbleStack[existingIdx].category,
                actions: bubble.actions ?? bubbleStack[existingIdx].actions,
                richActions: bubble.richActions ?? bubbleStack[existingIdx].richActions,
                audioId: audioID ?? bubbleStack[existingIdx].audioId,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused,
                expandedTopProcesses: bubbleStack[existingIdx].expandedTopProcesses
            )
        } else {
            bubbleStack.append(StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                systemEvent: bubble.systemEvent,
                category: resolvedCategory,
                actions: bubble.actions,
                richActions: bubble.richActions,
                audioId: audioID,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused,
                expandedTopProcesses: false
            ))
            while bubbleStack.count > maxVisibleBubbles {
                bubbleStack.removeFirst()
            }
        }

        syncSpeakingFlagsOnStack()
        let hasQuickActions = (resolvedCategory != nil) || !(bubble.actions ?? []).isEmpty
        lastBubbleTTLMs = max(hasQuickActions ? 8500 : 2400, bubble.ttlMs)
        renderBubbleStack()
        presentPanel()
        scheduleBubbleDismissIfNeeded(ttlMs: lastBubbleTTLMs)
    }

    func pushTopProcesses(_ procs: [ProcessStat], forBubbleId bubbleId: String? = nil) {
        latestTopProcesses = procs
        if let bid = bubbleId, let idx = bubbleStack.firstIndex(where: { $0.id == bid }) {
            bubbleStack[idx].expandedTopProcesses = true
        }
        guard !bubbleStack.isEmpty, !isListening, !isShowingQuota, !isShowingSystem, activeApproval == nil else { return }
        if let data = try? JSONBridge.encoder.encode(procs),
           let arr = try? JSONSerialization.jsonObject(with: data),
           let json = JSONBridge.dictToJSONString([
               "bubbleId": bubbleId ?? "",
               "processes": arr
           ]) {
            evalJS("window.agyBubble && window.agyBubble.updateInlineTopProcesses(\(json))")
        }
    }

    func clearBubbleStack() {
        bubbleStack.removeAll()
        hidePanel()
    }

    private func syncSpeakingFlagsOnStack() {
        for idx in bubbleStack.indices {
            let aid = bubbleStack[idx].audioId
            let matched = (aid != nil && aid == playbackState.activeAudioID)
            bubbleStack[idx].isSpeaking = matched && playbackState.isPlaying
            bubbleStack[idx].isPaused = matched && playbackState.isPaused
        }
    }

    private func renderBubbleStack() {
        let itemsPayload: [[String: Any]] = bubbleStack.map { item in
            var d: [String: Any] = [
                "id": item.id,
                "text": item.text,
                "emotion": item.emotion,
                "kind": item.kind,
                "isSpeaking": item.isSpeaking,
                "isPaused": item.isPaused,
                "expandedTopProcs": item.expandedTopProcesses
            ]
            if let sysEv = item.systemEvent, !sysEv.isEmpty {
                d["systemEvent"] = sysEv
            }
            if let cat = item.category, !cat.isEmpty {
                d["category"] = cat
            }
            if let acts = item.actions, !acts.isEmpty {
                d["actions"] = acts
            } else if let rich = item.richActions, !rich.isEmpty,
                      let data = try? JSONBridge.encoder.encode(rich),
                      let arr = try? JSONSerialization.jsonObject(with: data) {
                d["actions"] = arr
            }
            if let aid = item.audioId {
                d["audioId"] = aid
            }
            return d
        }
        let playbackPayload: [String: Any] = [
            "isPlaying": playbackState.isPlaying,
            "isPaused": playbackState.isPaused,
            "isActive": playbackState.isActive,
            "queuedCount": playbackState.queuedCount
        ]
        var payload: [String: Any] = [
            "items": itemsPayload,
            "playback": playbackPayload,
            "ttsEnabled": ttsEnabled
        ]
        if !latestTopProcesses.isEmpty,
           let data = try? JSONBridge.encoder.encode(latestTopProcesses),
           let arr = try? JSONSerialization.jsonObject(with: data) {
            payload["topProcesses"] = arr
        }
        if let json = JSONBridge.dictToJSONString(payload) {
            evalJS("window.agyBubble && window.agyBubble.showBubbleStack(\(json))")
        }
    }

    private func scheduleBubbleDismissIfNeeded(ttlMs: Int? = nil) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard !bubbleStack.isEmpty, !isListening, !isShowingQuota, !isShowingSystem, activeApproval == nil else { return }
        let anyExpanded = bubbleStack.contains(where: { $0.expandedTopProcesses })
        guard !isHoveringBubble, !playbackState.isActive, !anyExpanded else { return }
        let ttl = max(2000, ttlMs ?? lastBubbleTTLMs)
        dismissTimer = Timer.scheduledTimer(withTimeInterval: Double(ttl) / 1000.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let stillExpanded = self.bubbleStack.contains(where: { $0.expandedTopProcesses })
                guard !self.isHoveringBubble, !self.playbackState.isActive, !stillExpanded else { return }
                self.bubbleStack.removeAll()
                self.hidePanel()
            }
        }
    }

    func showListening(mode: VoiceHotkeyMode, transcript: String = "", chatMode: Bool = false) {
        isListening = true
        bubbleStack.removeAll()
        clearQuotaState()
        dismissTimer?.invalidate()
        if let json = JSONBridge.dictToJSONString([
            "mode": mode.rawValue,
            "transcript": transcript,
            "chatMode": chatMode
        ]) {
            evalJS("window.agyBubble && window.agyBubble.showListening(\(json))")
        }
        presentPanel()
    }

    func updateListeningTranscript(_ text: String) {
        guard isListening else { return }
        if let json = JSONBridge.dictToJSONString(["transcript": text]) {
            evalJS("window.agyBubble && window.agyBubble.updateTranscript(\(json))")
        }
    }

    func updateListeningLevel(_ level: Double) {
        guard isListening else { return }
        let clamped = max(0.0, min(1.0, level))
        evalJS("window.agyBubble && window.agyBubble.setAudioLevel(\(String(format: "%.3f", clamped)))")
    }

    func endListening() {
        guard isListening else { return }
        isListening = false
        if let approval = activeApproval {
            showApproval(approval)
        } else {
            hidePanel()
        }
    }

    func showApproval(_ request: ApprovalRequest) {
        activeApproval = request
        clearQuotaState()
        dismissTimer?.invalidate()
        guard !isListening else { return }
        if let json = JSONBridge.encodeToString(request) {
            evalJS("window.agyBubble && window.agyBubble.showApproval(\(json))")
        }
        presentPanel()
    }

    func resolveApproval(requestId: String) {
        if activeApproval?.requestId == requestId {
            activeApproval = nil
            evalJS("window.agyBubble && window.agyBubble.clearApproval()")
            if !isListening {
                hidePanel()
            }
        }
    }

    func showQuota(_ quota: QuotaData, isRefreshing: Bool = false, pinned: Bool = true) {
        guard !isListening, activeApproval == nil else { return }
        bubbleStack.removeAll()
        dismissTimer?.invalidate()
        dismissTimer = nil
        quotaHoverHideTimer?.invalidate()
        quotaHoverHideTimer = nil

        isShowingSystem = false
        isShowingQuota = true
        isQuotaPinned = pinned
        renderQuota(quota, isRefreshing: isRefreshing)
        presentPanel()
        installQuotaOutsideClickMonitors()
        onQuotaStateChanged?(true, pinned)

        if !pinned && !isHoveringQuotaTrigger && !isHoveringBubble {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    func showSystemMonitor(_ metrics: SystemMetrics, isRefreshing: Bool = false) {
        guard !isListening, activeApproval == nil else { return }
        bubbleStack.removeAll()
        clearQuotaState()
        dismissTimer?.invalidate()
        dismissTimer = nil

        isShowingSystem = true
        renderSystemMonitor(metrics, isRefreshing: isRefreshing)
        presentPanel()
        installQuotaOutsideClickMonitors()
    }

    func updateSystemMonitorIfShowing(_ metrics: SystemMetrics, isRefreshing: Bool = false) {
        guard isShowingSystem, !isListening, activeApproval == nil else { return }
        renderSystemMonitor(metrics, isRefreshing: isRefreshing)
    }

    private func renderSystemMonitor(_ metrics: SystemMetrics, isRefreshing: Bool) {
        if let data = try? JSONBridge.encoder.encode(metrics),
           var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            obj["refreshing"] = isRefreshing
            if let json = JSONBridge.dictToJSONString(obj) {
                evalJS("window.agyBubble && window.agyBubble.showSystemMonitor(\(json))")
            }
        }
    }

    func updateQuotaIfShowing(_ quota: QuotaData, isRefreshing: Bool = false) {
        guard isShowingQuota, !isListening, activeApproval == nil else { return }
        renderQuota(quota, isRefreshing: isRefreshing)
    }

    func setQuotaTriggerHovering(_ hovering: Bool) {
        isHoveringQuotaTrigger = hovering
        if hovering {
            quotaHoverHideTimer?.invalidate()
            quotaHoverHideTimer = nil
        } else {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    func setPetPanelHovering(_ hovering: Bool) {
        isHoveringPetPanel = hovering
        if !hovering && isShowingQuota && !isQuotaPinned && !isHoveringBubble && !isHoveringQuotaTrigger {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    private func renderQuota(_ quota: QuotaData, isRefreshing: Bool) {
        if let data = try? JSONBridge.encoder.encode(quota),
           var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            obj["refreshing"] = isRefreshing
            if let json = JSONBridge.dictToJSONString(obj) {
                evalJS("window.agyBubble && window.agyBubble.showQuota(\(json))")
            }
        }
    }

    private func scheduleQuotaHoverHideIfNeeded() {
        quotaHoverHideTimer?.invalidate()
        quotaHoverHideTimer = nil
        guard isShowingQuota, !isQuotaPinned, !isHoveringQuotaTrigger, !isHoveringBubble else { return }
        quotaHoverHideTimer = Timer.scheduledTimer(withTimeInterval: quotaHoverGraceSec, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                let mouseLoc = NSEvent.mouseLocation
                let insideBubble = self.panel.frame.insetBy(dx: -4, dy: -4).contains(mouseLoc)
                if insideBubble {
                    self.isHoveringBubble = true
                    return
                }
                if self.isShowingQuota && !self.isQuotaPinned && !self.isHoveringQuotaTrigger && !self.isHoveringBubble {
                    self.hidePanel()
                }
            }
        }
    }

    private func installQuotaOutsideClickMonitors() {
        removeQuotaOutsideClickMonitors()

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, (self.isShowingQuota || self.isShowingSystem) else { return }
                if !self.panel.frame.contains(NSEvent.mouseLocation) {
                    self.hidePanel()
                }
            }
        }

        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self = self, (self.isShowingQuota || self.isShowingSystem) else { return }
                if event.window === self.panel { return }
                if self.shouldIgnoreQuotaOutsideClick?() == true { return }
                self.hidePanel()
            }
            return event
        }
    }

    private func removeQuotaOutsideClickMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localClickMonitor {
            NSEvent.removeMonitor(monitor)
            localClickMonitor = nil
        }
    }

    private func clearQuotaState() {
        quotaHoverHideTimer?.invalidate()
        quotaHoverHideTimer = nil
        removeQuotaOutsideClickMonitors()
        isShowingSystem = false
        if isShowingQuota || isQuotaPinned {
            isShowingQuota = false
            isQuotaPinned = false
            onQuotaStateChanged?(false, false)
        }
    }

    func showToast(_ text: String, duration: TimeInterval = 1.6) {
        guard !isListening, activeApproval == nil else { return }
        bubbleStack.removeAll()
        clearQuotaState()
        dismissTimer?.invalidate()
        if let json = JSONBridge.dictToJSONString(["text": text]) {
            evalJS("window.agyBubble && window.agyBubble.showToast(\(json))")
        }
        presentPanel()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hidePanel()
            }
        }
    }

    func hidePanel() {
        dismissTimer?.invalidate()
        dismissTimer = nil
        clearQuotaState()
        isHoveringBubble = false
        guard isVisible else {
            panel.orderOut(nil)
            return
        }
        isVisible = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self, !self.isVisible else { return }
                self.panel.orderOut(nil)
            }
        }
    }

    private func presentPanel() {
        ensureWebViewLoaded()
        isVisible = true
        guard !isSuppressed else { return }
        reposition()
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 1.0
        }
    }

    private func reposition() {
        guard petFrame.width > 0 else { return }

        let center = NSPoint(x: petFrame.midX, y: petFrame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? NSScreen.main
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let margin: CGFloat = 12.0
        let sideGap: CGFloat = 6.0
        let topClearance: CGFloat = 16.0
        let maxWidth = min(800, max(460, vf.width - margin * 2))
        let width = max(120, min(maxWidth, desiredSize.width.rounded(.up)))
        let height = max(48, min(640, desiredSize.height.rounded(.up)))

        let spaceLeft = petFrame.minX - sideGap - (vf.minX + margin)
        let spaceRight = (vf.maxX - margin) - (petFrame.maxX + sideGap)

        // Pick clean placement mode: smart_side (default) | left | right | top
        enum Placement { case left, right, top, bottom }
        let placement: Placement
        switch bubblePosition {
        case "left":
            if spaceLeft >= width * 0.72 { placement = .left }
            else if spaceRight >= width * 0.72 { placement = .right }
            else { placement = .top }
        case "right":
            if spaceRight >= width * 0.72 { placement = .right }
            else if spaceLeft >= width * 0.72 { placement = .left }
            else { placement = .top }
        case "top":
            placement = .top
        default: // smart_side
            let preferLeft = (petFrame.midX >= vf.midX)
            if preferLeft {
                if spaceLeft >= width { placement = .left }
                else if spaceRight >= width { placement = .right }
                else if spaceLeft >= width * 0.78 { placement = .left }
                else { placement = .top }
            } else {
                if spaceRight >= width { placement = .right }
                else if spaceLeft >= width { placement = .left }
                else if spaceRight >= width * 0.78 { placement = .right }
                else { placement = .top }
            }
        }

        var originX: CGFloat
        var originY: CGFloat
        var tailPosition: String

        switch placement {
        case .left:
            originX = max(vf.minX + margin, petFrame.minX - sideGap - width)
            // Anchor bottom of bubble stack near upper shoulder so multi-bubble growth never jitters down
            let shoulderY = petFrame.minY + petFrame.height * 0.56
            originY = min(max(shoulderY, vf.minY + margin), vf.maxY - height - margin)
            tailPosition = "right"
        case .right:
            originX = min(vf.maxX - width - margin, petFrame.maxX + sideGap)
            let shoulderY = petFrame.minY + petFrame.height * 0.56
            originY = min(max(shoulderY, vf.minY + margin), vf.maxY - height - margin)
            tailPosition = "left"
        case .top, .bottom:
            originX = petFrame.midX - width / 2.0
            originX = min(max(originX, vf.minX + margin), vf.maxX - width - margin)
            // Always leave clean vertical headroom above character & top status pill (never negative overlap)
            let safeTopY = petFrame.maxY + max(topClearance, bubbleOffsetY)
            if safeTopY + height <= vf.maxY - margin {
                originY = safeTopY
                tailPosition = "bottom"
            } else {
                originY = max(vf.minY + margin, petFrame.minY - height - 10)
                tailPosition = "top"
            }
        }

        let newFrame = NSRect(x: originX.rounded(), y: originY.rounded(), width: width, height: height)
        if panel.frame != newFrame {
            panel.setFrame(newFrame, display: true)
        }

        // Compute horizontal offset (for top/bottom tails) and vertical bottom-offset (for left/right tails)
        let tailOffsetX = Int(min(max(petFrame.midX - newFrame.minX, 28), width - 28).rounded())
        let faceY = petFrame.minY + petFrame.height * 0.76
        let tailOffsetY = Int(max(18, (faceY - (newFrame.minY + 8)).rounded()))

        if tailPosition != lastTailPosition || tailOffsetX != lastTailOffset || tailOffsetY != lastTailOffsetY {
            lastTailPosition = tailPosition
            lastTailOffset = tailOffsetX
            lastTailOffsetY = tailOffsetY
            if let json = JSONBridge.dictToJSONString([
                "position": tailPosition,
                "offsetX": Double(tailOffsetX),
                "offsetY": Double(tailOffsetY)
            ]) {
                evalJS("window.agyBubble && window.agyBubble.setTail(\(json))")
            }
        }
    }

    // MARK: - JS Bridge

    private func handleJSMessage(name: String, body: Any) {
        if name == "snoozeSystemCategory" {
            let dict = (body as? [String: Any]) ?? [:]
            handleSnoozeCategoryMessage(dict)
            return
        }

        guard name == "agyPet", let dict = body as? [String: Any], let type = dict["type"] as? String else { return }
        switch type {
        case "resize":
            if let w = dict["width"] as? Double, let h = dict["height"] as? Double, w > 20, h > 20 {
                let nextSize = NSSize(width: CGFloat(w), height: CGFloat(h))
                if nextSize != desiredSize {
                    desiredSize = nextSize
                    if isVisible && !isSuppressed {
                        reposition()
                    }
                }
            }
        case "approval":
            if let reqId = dict["requestId"] as? String, let decision = dict["decision"] as? String {
                activeApproval = nil
                hidePanel()
                onApprovalDecision?(reqId, decision)
            }
        case "refreshQuota":
            onQuotaRefreshRequested?()
        case "refreshSystem":
            onSystemRefreshRequested?()
        case "snoozeSystemCategory":
            handleSnoozeCategoryMessage(dict)
        case "requestTopProcesses":
            let bubbleId = (dict["id"] as? String) ?? ""
            let expanded = (dict["expanded"] as? Bool) ?? true
            if let idx = bubbleStack.firstIndex(where: { $0.id == bubbleId }) {
                bubbleStack[idx].expandedTopProcesses = expanded
            }
            if expanded {
                dismissTimer?.invalidate()
                dismissTimer = nil
                onTopProcessesRequested?(bubbleId)
            } else {
                scheduleBubbleDismissIfNeeded()
            }
        case "bubbleAction":
            let kind = (dict["kind"] as? String) ?? "dismiss"
            let value = (dict["value"] as? String) ?? ""
            let sysEv = (dict["systemEvent"] as? String) ?? ""
            onBubbleAction?(kind, value, sysEv)
        case "togglePause":
            onTogglePauseRequested?()
        case "skipAudio":
            onSkipAudioRequested?()
        case "stopSpeech":
            onStopSpeechRequested?()
        case "toggleMute":
            onToggleMuteRequested?()
        case "clearAll":
            bubbleStack.removeAll()
            if playbackState.isActive {
                onStopSpeechRequested?()
            }
            hidePanel()
        case "dismissBubble":
            if let id = dict["id"] as? String {
                let removed = bubbleStack.first(where: { $0.id == id })
                bubbleStack.removeAll(where: { $0.id == id })
                let removedWasSpeaking = removed?.isSpeaking == true || removed?.isPaused == true ||
                    (removed?.audioId != nil && removed?.audioId == playbackState.activeAudioID)
                if removedWasSpeaking || (bubbleStack.isEmpty && playbackState.isActive) {
                    onStopSpeechRequested?()
                }
                if bubbleStack.isEmpty {
                    hidePanel()
                } else {
                    renderBubbleStack()
                    scheduleBubbleDismissIfNeeded()
                }
            } else {
                bubbleStack.removeAll()
                if playbackState.isActive {
                    onStopSpeechRequested?()
                }
                hidePanel()
            }
        case "dismiss":
            if isListening {
                onListeningCancelRequested?()
            } else {
                activeApproval = nil
                bubbleStack.removeAll()
                if playbackState.isActive {
                    onStopSpeechRequested?()
                }
                hidePanel()
            }
        default:
            break
        }
    }

    private func handleSnoozeCategoryMessage(_ dict: [String: Any]) {
        let sysEv = (dict["systemEvent"] as? String) ?? ""
        let rawCat = ((dict["category"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCat = !rawCat.isEmpty
            ? rawCat.lowercased()
            : (!sysEv.isEmpty ? SystemMonitor.category(forEvent: sysEv) : "all")
        let durationSec = (dict["durationSec"] as? Int) ?? 3600

        if let id = dict["id"] as? String, !id.isEmpty {
            bubbleStack.removeAll(where: { $0.id == id })
        } else {
            bubbleStack.removeAll()
        }
        if bubbleStack.isEmpty {
            hidePanel()
        } else {
            renderBubbleStack()
            scheduleBubbleDismissIfNeeded()
        }
        onSnoozeCategory?(resolvedCat, sysEv, durationSec)
    }

    private func evalJS(_ script: String) {
        guard isWebLoaded, let wv = webView else {
            pendingJS.append(script)
            return
        }
        wv.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isWebLoaded = true
        let queued = pendingJS
        pendingJS.removeAll()
        for js in queued {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
        setBubbleScale(bubbleScale, force: true)
        setCharacterIdentity(selfName: characterSelfName, emoji: characterEmoji, force: true)
    }
}
