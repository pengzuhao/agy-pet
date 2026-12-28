import Foundation
import AppKit
import QuartzCore

// MARK: - Voice Transcript Drawer Panel (Scheme B · Spoken vs Interrupted Unspoken Gray Text)

/// Session voice conversation review drawer:
/// - Tracks every turn (`VoiceTranscriptEntry`): user utterance, spoken assistant reply,
///   interrupted truncation percentage & dashed-underlined gray unspoken text, and attached detail card badge.
/// - Filters: `全部` / `仅被打断` / `含详情卡`.
/// - Live-wired actions: `接着说完` (real Daemon TTS resume), `查看卡片` (opens Detail Card), `一键复制`.
@MainActor
final class VoiceTranscriptDrawerPanelController: NSObject {
    enum Filter: String {
        case all
        case interrupted
        case card
    }

    private struct ConversationTurn {
        let id: String
        let timestamp: Date
        let userText: String
        let userDegraded: Bool
        let assistantEntryId: String?
        let spokenText: String
        let unspokenText: String
        let interrupted: Bool
        let spokenPercent: Int
        let cardId: String?
        let level: String?
        let resumed: Bool
    }

    let panel: OverlayPanel
    private let cardContainer = NSView()
    private let effectView = NSVisualEffectView()
    private let surfaceFillView = NSView()
    private let headerBar = DraggableHeaderBarView()
    private let headerDivider = NSView()

    private let titleLabel = NSTextField(labelWithString: "语音对话回顾抽屉")
    private let subtitleLabel = NSTextField(labelWithString: "本次会话 · 0 轮记录")
    private let closeButton = StudioPillButton(title: "×", tone: .subtle, fontSize: 13.0, horizontalPadding: 8, verticalPadding: 2)

    private let filterAllBtn = StudioPillButton(title: "全部", tone: .subtle, fontSize: 11.0, horizontalPadding: 10, verticalPadding: 3)
    private let filterInterruptedBtn = StudioPillButton(title: "仅被打断", tone: .subtle, fontSize: 11.0, horizontalPadding: 10, verticalPadding: 3)
    private let filterCardBtn = StudioPillButton(title: "含详情卡", tone: .subtle, fontSize: 11.0, horizontalPadding: 10, verticalPadding: 3)

    private let scrollView = NSScrollView()
    private let listStack = NSStackView()

    // Wired callbacks (zero fake buttons)
    var onResumeUnspokenRequested: ((_ entryId: String, _ unspokenText: String) -> Void)?
    var onOpenDetailCardRequested: ((_ cardId: String) -> Void)?
    var onVisibilityChanged: ((Bool) -> Void)?

    private(set) var isVisible = false
    private(set) var isSuppressed = false
    private var currentFilter: Filter = .all
    private var rawEntries: [VoiceTranscriptEntry] = []
    private var resumedEntryIDs: Set<String> = []
    private var hasUserDragged = false
    private var characterSelfName: String = "桌面伴侣"
    nonisolated(unsafe) private var activeSpaceObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenParamsObserver: NSObjectProtocol?
    let spaceReassertScheduler = SpaceReassertScheduler()
    private var visibilityAnimSeq: UInt64 = 0
    var hasPendingSpaceReassert: Bool { spaceReassertScheduler.hasPendingSettle }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    override init() {
        let initialRect = NSRect(x: 0, y: 0, width: 468, height: 470)
        self.panel = OverlayPanel(contentRect: initialRect)
        super.init()
        panel.allowsKeyWindow = false
        panel.level = .floating
        panel.alphaValue = 0.0
        panel.orderOut(nil)

        buildViewHierarchy()
        wireActions()
        syncFilterHighlight()
        rerenderList()

        activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reassertVisibilityForActiveSpace()
            }
        }

        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isVisible else { return }
                self.clampFrameToVisibleScreen()
            }
        }
    }

    deinit {
        if let obs = activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let obs = screenParamsObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func applyAntiScreenshare(_ enabled: Bool) {
        panel.applyAntiScreenshare(enabled)
    }

    func setSuppressed(_ suppressed: Bool) {
        guard isSuppressed != suppressed else { return }
        isSuppressed = suppressed
        if suppressed {
            spaceReassertScheduler.cancel()
            panel.orderOut(nil)
        } else if isVisible {
            let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
            if panel.collectionBehavior != requiredBehavior {
                panel.collectionBehavior = requiredBehavior
            }
            if !hasUserDragged {
                positionDefaultOnScreen()
            }
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
    }

    func reassertVisibilityForActiveSpace(
        scheduleSettlePass: Bool = true,
        settleDelaySec: TimeInterval = SpaceOverlayVisibilityPolicy.settleDelaySec
    ) {
        spaceReassertScheduler.trigger(
            shouldReassert: { [weak self] in
                guard let self = self else { return false }
                return SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
                    isVisible: self.isVisible,
                    isSuppressed: self.isSuppressed
                )
            },
            perform: { [weak self] in
                self?.performActiveSpaceVisibilityReassert()
            },
            scheduleSettlePass: scheduleSettlePass,
            settleDelaySec: settleDelaySec
        )
    }

    private func performActiveSpaceVisibilityReassert() {
        guard SpaceOverlayVisibilityPolicy.shouldReassertOverlayOnActiveSpaceChange(
            isVisible: isVisible,
            isSuppressed: isSuppressed
        ) else { return }

        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }
        if !hasUserDragged {
            positionDefaultOnScreen()
        } else {
            clampFrameToVisibleScreen()
        }
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    func setCharacterIdentity(selfName: String) {
        let trimmed = selfName.trimmingCharacters(in: .whitespacesAndNewlines)
        characterSelfName = trimmed.isEmpty ? "桌面伴侣" : trimmed
        if isVisible {
            rerenderList()
        }
    }

    func updateEntries(_ entries: [VoiceTranscriptEntry]) {
        rawEntries = entries
        if isVisible {
            rerenderList()
        }
    }

    func markEntryResumed(id: String) {
        resumedEntryIDs.insert(id)
        if isVisible {
            rerenderList()
        }
    }

    func toggle() {
        if isVisible {
            hide()
        } else {
            show()
        }
    }

    func show(initialFilter: Filter? = nil) {
        if let f = initialFilter {
            currentFilter = f
            syncFilterHighlight()
        }
        rerenderList()
        refreshThemeColors()

        if !hasUserDragged {
            positionDefaultOnScreen()
        } else {
            clampFrameToVisibleScreen()
        }

        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        let requiredBehavior = SpaceOverlayVisibilityPolicy.ensureAllSpacesCollectionBehavior(panel.collectionBehavior)
        if panel.collectionBehavior != requiredBehavior {
            panel.collectionBehavior = requiredBehavior
        }

        if isSuppressed {
            isVisible = true
            panel.orderOut(nil)
            return
        }

        if !isVisible {
            isVisible = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.0
                panel.animator().alphaValue = 0.0
            }
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().alphaValue = 1.0
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self = self,
                          self.isVisible,
                          !self.isSuppressed,
                          self.visibilityAnimSeq == seq else { return }
                    self.panel.alphaValue = 1.0
                }
            }
            onVisibilityChanged?(true)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.0
                panel.animator().alphaValue = 1.0
            }
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        spaceReassertScheduler.cancel()
        visibilityAnimSeq &+= 1
        let seq = visibilityAnimSeq
        guard isVisible else {
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            return
        }
        isVisible = false
        onVisibilityChanged?(false)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            panel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self,
                      !self.isVisible,
                      self.visibilityAnimSeq == seq else { return }
                self.panel.alphaValue = 0.0
                self.panel.orderOut(nil)
            }
        }
    }

    // MARK: - View Hierarchy

    private weak var shadowHostView: NSView?

    private func buildViewHierarchy() {
        let rootHost = HoverObservingView()
        rootHost.onAppearanceChanged = { [weak self] in
            self?.refreshThemeColors()
            if self?.isVisible == true {
                self?.rerenderList()
            }
        }
        rootHost.wantsLayer = true
        rootHost.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = rootHost

        let shadowHost = NSView()
        shadowHost.wantsLayer = true
        shadowHost.layer?.masksToBounds = false
        shadowHost.translatesAutoresizingMaskIntoConstraints = false
        rootHost.addSubview(shadowHost)
        self.shadowHostView = shadowHost

        cardContainer.wantsLayer = true
        cardContainer.layer?.cornerRadius = CompanionStudioTheme.cornerRadius
        cardContainer.layer?.masksToBounds = true
        cardContainer.layer?.borderWidth = 1.0
        cardContainer.translatesAutoresizingMaskIntoConstraints = false
        shadowHost.addSubview(cardContainer)

        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(effectView)

        surfaceFillView.wantsLayer = true
        surfaceFillView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(surfaceFillView)

        headerBar.wantsLayer = true
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.onDragDelta = { [weak self] dx, dy in
            guard let self = self else { return }
            self.hasUserDragged = true
            var f = self.panel.frame
            f.origin.x += dx
            f.origin.y += dy
            self.panel.setFrameOrigin(f.origin)
        }

        titleLabel.font = NSFont.systemFont(ofSize: 14.0, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = NSFont.systemFont(ofSize: 11.0, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        let titleCol = NSStackView(views: [titleLabel, subtitleLabel])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 2
        titleCol.translatesAutoresizingMaskIntoConstraints = false

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let topRow = NSStackView(views: [titleCol, topSpacer, closeButton])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let filterRow = NSStackView(views: [filterAllBtn, filterInterruptedBtn, filterCardBtn])
        filterRow.orientation = .horizontal
        filterRow.alignment = .centerY
        filterRow.spacing = 6
        filterRow.translatesAutoresizingMaskIntoConstraints = false

        let headerStack = NSStackView(views: [topRow, filterRow])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 10
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerStack)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let docHost = FlippedDocumentHostView()
        docHost.translatesAutoresizingMaskIntoConstraints = false

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 12
        listStack.translatesAutoresizingMaskIntoConstraints = false
        docHost.addSubview(listStack)
        scrollView.documentView = docHost

        let mainStack = NSStackView(views: [headerBar, headerDivider, scrollView])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 0
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(mainStack)

        NSLayoutConstraint.activate([
            shadowHost.leadingAnchor.constraint(equalTo: rootHost.leadingAnchor, constant: 16),
            shadowHost.trailingAnchor.constraint(equalTo: rootHost.trailingAnchor, constant: -16),
            shadowHost.topAnchor.constraint(equalTo: rootHost.topAnchor, constant: 14),
            shadowHost.bottomAnchor.constraint(equalTo: rootHost.bottomAnchor, constant: -18),

            cardContainer.leadingAnchor.constraint(equalTo: shadowHost.leadingAnchor),
            cardContainer.trailingAnchor.constraint(equalTo: shadowHost.trailingAnchor),
            cardContainer.topAnchor.constraint(equalTo: shadowHost.topAnchor),
            cardContainer.bottomAnchor.constraint(equalTo: shadowHost.bottomAnchor),

            effectView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            effectView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            effectView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),

            surfaceFillView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            surfaceFillView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            surfaceFillView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            surfaceFillView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),

            mainStack.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            mainStack.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),

            headerBar.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            headerStack.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 16),
            headerStack.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -14),
            headerStack.topAnchor.constraint(equalTo: headerBar.topAnchor, constant: 13),
            headerStack.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: -12),
            topRow.widthAnchor.constraint(equalTo: headerStack.widthAnchor),

            headerDivider.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 0.75),

            scrollView.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 280),

            docHost.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            listStack.leadingAnchor.constraint(equalTo: docHost.leadingAnchor, constant: 14),
            listStack.trailingAnchor.constraint(equalTo: docHost.trailingAnchor, constant: -14),
            listStack.topAnchor.constraint(equalTo: docHost.topAnchor, constant: 12),
            listStack.bottomAnchor.constraint(equalTo: docHost.bottomAnchor, constant: -16)
        ])

        refreshThemeColors()
    }

    private func refreshThemeColors() {
        guard let host = shadowHostView else { return }
        host.layer?.shadowColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.shadowColor, for: host)
        host.layer?.shadowOpacity = 1.0
        host.layer?.shadowRadius = 20.0
        host.layer?.shadowOffset = CGSize(width: 0, height: -8)

        cardContainer.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.podBorder, for: cardContainer)
        surfaceFillView.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardSurface, for: surfaceFillView)
        headerBar.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.subtleSurface, for: headerBar)
        headerDivider.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: headerDivider)
    }

    private func wireActions() {
        closeButton.onClick = { [weak self] in
            self?.hide()
        }
        filterAllBtn.onClick = { [weak self] in
            self?.currentFilter = .all
            self?.syncFilterHighlight()
            self?.rerenderList()
        }
        filterInterruptedBtn.onClick = { [weak self] in
            self?.currentFilter = .interrupted
            self?.syncFilterHighlight()
            self?.rerenderList()
        }
        filterCardBtn.onClick = { [weak self] in
            self?.currentFilter = .card
            self?.syncFilterHighlight()
            self?.rerenderList()
        }
    }

    private func syncFilterHighlight() {
        filterAllBtn.isSelectedPill = (currentFilter == .all)
        filterInterruptedBtn.isSelectedPill = (currentFilter == .interrupted)
        filterCardBtn.isSelectedPill = (currentFilter == .card)
    }

    // MARK: - Turn Grouping & Rendering

    private func buildTurns() -> [ConversationTurn] {
        var turns: [ConversationTurn] = []
        var i = 0
        while i < rawEntries.count {
            let entry = rawEntries[i]
            if entry.role == "user" {
                let nextAssistant: VoiceTranscriptEntry? = (i + 1 < rawEntries.count && rawEntries[i + 1].role == "assistant")
                    ? rawEntries[i + 1]
                    : nil
                if let asst = nextAssistant {
                    i += 2
                    let totalLen = max(1, asst.text.count)
                    let pct = asst.interrupted
                        ? max(1, min(99, Int((Double(asst.spokenText.count) / Double(totalLen) * 100.0).rounded())))
                        : 100
                    turns.append(ConversationTurn(
                        id: asst.id,
                        timestamp: entry.timestamp,
                        userText: entry.text,
                        userDegraded: entry.degraded,
                        assistantEntryId: asst.id,
                        spokenText: asst.spokenText,
                        unspokenText: asst.unspokenText,
                        interrupted: asst.interrupted,
                        spokenPercent: pct,
                        cardId: asst.cardId,
                        level: asst.level,
                        resumed: resumedEntryIDs.contains(asst.id)
                    ))
                } else {
                    i += 1
                    turns.append(ConversationTurn(
                        id: entry.id,
                        timestamp: entry.timestamp,
                        userText: entry.text,
                        userDegraded: entry.degraded,
                        assistantEntryId: nil,
                        spokenText: "",
                        unspokenText: "",
                        interrupted: false,
                        spokenPercent: 100,
                        cardId: nil,
                        level: nil,
                        resumed: false
                    ))
                }
            } else {
                i += 1
                let totalLen = max(1, entry.text.count)
                let pct = entry.interrupted
                    ? max(1, min(99, Int((Double(entry.spokenText.count) / Double(totalLen) * 100.0).rounded())))
                    : 100
                turns.append(ConversationTurn(
                    id: entry.id,
                    timestamp: entry.timestamp,
                    userText: "",
                    userDegraded: false,
                    assistantEntryId: entry.id,
                    spokenText: entry.spokenText,
                    unspokenText: entry.unspokenText,
                    interrupted: entry.interrupted,
                    spokenPercent: pct,
                    cardId: entry.cardId,
                    level: entry.level,
                    resumed: resumedEntryIDs.contains(entry.id)
                ))
            }
        }
        return turns.reversed() // Newest turn at the top for fast glance
    }

    private func rerenderList() {
        for sub in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let allTurns = buildTurns()
        let interruptedCount = allTurns.filter { $0.interrupted }.count
        let filtered = allTurns.filter { turn in
            switch currentFilter {
            case .all: return true
            case .interrupted: return turn.interrupted
            case .card: return turn.cardId != nil
            }
        }

        subtitleLabel.stringValue = interruptedCount > 0
            ? "已同步打断截断进度 · 显示 \(filtered.count) / \(allTurns.count) 轮（\(interruptedCount) 轮被打断）"
            : "本次会话语音记录 · 显示 \(filtered.count) / \(allTurns.count) 轮"

        if filtered.isEmpty {
            let emptyView = makeEmptyStateView()
            listStack.addArrangedSubview(emptyView)
            emptyView.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
            return
        }

        for turn in filtered {
            let row = makeTurnCardView(turn)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
    }

    private func makeEmptyStateView() -> NSView {
        let box = AdaptiveSurfaceBox(fill: CompanionStudioTheme.subtleSurface, border: CompanionStudioTheme.cardBorder, radius: 16.0)
        let titleText: String
        switch currentFilter {
        case .all: titleText = "还没有本轮会话语音记录哦"
        case .interrupted: titleText = "暂无被打断的对话轮次"
        case .card: titleText = "暂无附带详情卡的对话轮次"
        }
        let t = NSTextField(labelWithString: titleText)
        t.font = NSFont.systemFont(ofSize: 13.0, weight: .semibold)
        t.textColor = .labelColor
        t.alignment = .center
        t.translatesAutoresizingMaskIntoConstraints = false

        let sub = NSTextField(wrappingLabelWithString: "按 ⌥⌃Space 开启免唤醒全双工聊天，或按 ⌥Space 说话，对话与打断截断记录会自动同步到这里。")
        sub.font = NSFont.systemFont(ofSize: 11.5)
        sub.textColor = .secondaryLabelColor
        sub.alignment = .center
        sub.preferredMaxLayoutWidth = 340
        sub.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [t, sub])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 28),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -28)
        ])
        return box
    }

    private func makeTurnCardView(_ turn: ConversationTurn) -> NSView {
        let card = AdaptiveSurfaceBox(fill: CompanionStudioTheme.cardSurface, border: CompanionStudioTheme.cardBorder, radius: 16.0)

        // Meta row: Time + Status Chip + Optional Card Chip + Action Buttons
        let timeLabel = NSTextField(labelWithString: Self.timeFormatter.string(from: turn.timestamp))
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .medium)
        timeLabel.textColor = .secondaryLabelColor
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        let statusBadge: StudioBadgePillView
        if turn.interrupted {
            if turn.resumed {
                statusBadge = StudioBadgePillView(text: "已续读完成", tone: .emerald, fontSize: 10.5)
            } else {
                statusBadge = StudioBadgePillView(text: "已播 \(turn.spokenPercent)% · 被打断", tone: .amber, fontSize: 10.5)
            }
        } else {
            statusBadge = StudioBadgePillView(text: "完整播报", tone: .subtle, fontSize: 10.5)
        }

        var leftItems: [NSView] = [timeLabel, statusBadge]
        if let cid = turn.cardId, !cid.isEmpty {
            let lvl = (turn.level?.isEmpty == false) ? turn.level!.uppercased() : "L3"
            let cardBtn = StudioPillButton(title: "附 \(lvl) 卡片", tone: .primary, fontSize: 10.5, horizontalPadding: 8, verticalPadding: 2)
            cardBtn.onClick = { [weak self] in
                self?.onOpenDetailCardRequested?(cid)
            }
            leftItems.append(cardBtn)
        }
        if turn.userDegraded {
            leftItems.append(StudioBadgePillView(text: "离线草稿", tone: .amber, fontSize: 10.0))
        }

        let leftMeta = NSStackView(views: leftItems)
        leftMeta.orientation = .horizontal
        leftMeta.alignment = .centerY
        leftMeta.spacing = 6
        leftMeta.translatesAutoresizingMaskIntoConstraints = false

        var rightItems: [NSView] = []
        if turn.interrupted && !turn.resumed && !turn.unspokenText.isEmpty, let entryId = turn.assistantEntryId {
            let resumeBtn = StudioPillButton(title: "接着说完", tone: .primary, fontSize: 11.0, horizontalPadding: 9, verticalPadding: 3)
            let unspoken = turn.unspokenText
            resumeBtn.onClick = { [weak self, weak resumeBtn] in
                resumeBtn?.setTitle("续读中…")
                self?.markEntryResumed(id: entryId)
                self?.onResumeUnspokenRequested?(entryId, unspoken)
            }
            rightItems.append(resumeBtn)
        }

        let copyBtn = StudioPillButton(title: "一键复制", tone: .subtle, fontSize: 11.0, horizontalPadding: 9, verticalPadding: 3)
        let selfName = characterSelfName
        copyBtn.onClick = { [weak copyBtn] in
            var parts: [String] = []
            if !turn.userText.isEmpty { parts.append("你：\(turn.userText)") }
            let fullAsst = turn.spokenText + turn.unspokenText
            if !fullAsst.isEmpty { parts.append("\(selfName)：\(fullAsst)") }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(parts.joined(separator: "\n"), forType: .string)
            copyBtn?.setTitle("已复制 ✓")
            copyBtn?.tone = .emerald
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) {
                copyBtn?.setTitle("一键复制")
                copyBtn?.tone = .subtle
            }
        }
        rightItems.append(copyBtn)

        let rightActions = NSStackView(views: rightItems)
        rightActions.orientation = .horizontal
        rightActions.alignment = .centerY
        rightActions.spacing = 5
        rightActions.translatesAutoresizingMaskIntoConstraints = false

        let metaSpacer = NSView()
        metaSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let metaRow = NSStackView(views: [leftMeta, metaSpacer, rightActions])
        metaRow.orientation = .horizontal
        metaRow.alignment = .centerY
        metaRow.spacing = 6
        metaRow.translatesAutoresizingMaskIntoConstraints = false

        var contentViews: [NSView] = [metaRow]

        if !turn.userText.isEmpty {
            let userField = NSTextField(wrappingLabelWithString: "")
            let userAttr = NSMutableAttributedString(
                string: "你：",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12.0, weight: .semibold),
                    .foregroundColor: NSColor.labelColor
                ]
            )
            userAttr.append(NSAttributedString(
                string: turn.userText,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12.0, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            ))
            userField.attributedStringValue = userAttr
            userField.isSelectable = true
            userField.preferredMaxLayoutWidth = 376
            userField.translatesAutoresizingMaskIntoConstraints = false
            contentViews.append(userField)
        }

        if !turn.spokenText.isEmpty || !turn.unspokenText.isEmpty {
            let replyBox = AdaptiveSurfaceBox(fill: CompanionStudioTheme.subtleSurface, border: CompanionStudioTheme.cardBorder, radius: 14.0)
            let replyField = NSTextField(wrappingLabelWithString: "")
            replyField.attributedStringValue = makeAssistantAttributedText(turn: turn)
            replyField.isSelectable = true
            replyField.preferredMaxLayoutWidth = 352
            replyField.translatesAutoresizingMaskIntoConstraints = false
            replyBox.addSubview(replyField)
            NSLayoutConstraint.activate([
                replyField.leadingAnchor.constraint(equalTo: replyBox.leadingAnchor, constant: 12),
                replyField.trailingAnchor.constraint(equalTo: replyBox.trailingAnchor, constant: -12),
                replyField.topAnchor.constraint(equalTo: replyBox.topAnchor, constant: 9),
                replyField.bottomAnchor.constraint(equalTo: replyBox.bottomAnchor, constant: -9)
            ])
            contentViews.append(replyBox)
        }

        let cardStack = NSStackView(views: contentViews)
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 8
        cardStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(cardStack)

        NSLayoutConstraint.activate([
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 13),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -13),
            cardStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -11),
            metaRow.widthAnchor.constraint(equalTo: cardStack.widthAnchor)
        ])
        for v in contentViews where v !== metaRow {
            v.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true
        }
        return card
    }

    private func makeAssistantAttributedText(turn: ConversationTurn) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3.5

        let result = NSMutableAttributedString(
            string: "\(characterSelfName)：",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12.0, weight: .semibold),
                .foregroundColor: CompanionStudioTheme.primary,
                .paragraphStyle: para
            ]
        )

        if !turn.spokenText.isEmpty {
            result.append(NSAttributedString(
                string: turn.spokenText,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 13.0, weight: .regular),
                    .foregroundColor: NSColor.labelColor,
                    .paragraphStyle: para
                ]
            ))
        }

        if !turn.unspokenText.isEmpty {
            if turn.resumed {
                result.append(NSAttributedString(
                    string: turn.unspokenText,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13.0, weight: .regular),
                        .foregroundColor: NSColor.labelColor,
                        .paragraphStyle: para
                    ]
                ))
            } else {
                // Distinct muted gray text with dashed underline for unspoken interrupted portion
                let dashedStyle = NSUnderlineStyle([.single, .patternDash]).rawValue
                result.append(NSAttributedString(
                    string: turn.unspokenText,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 13.0, weight: .regular),
                        .foregroundColor: NSColor.secondaryLabelColor,
                        .underlineStyle: dashedStyle,
                        .underlineColor: NSColor.tertiaryLabelColor,
                        .paragraphStyle: para
                    ]
                ))
            }
        }
        return result
    }

    private func clampFrameToVisibleScreen() {
        var frame = panel.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let margin: CGFloat = 18
        frame.size.width = min(frame.width, max(280, vf.width - margin * 2))
        frame.size.height = min(frame.height, max(260, vf.height - margin * 2))
        frame.origin.x = max(vf.minX + margin, min(frame.origin.x, vf.maxX - frame.width - margin)).rounded()
        frame.origin.y = max(vf.minY + margin, min(frame.origin.y, vf.maxY - frame.height - margin)).rounded()
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
    }

    private func positionDefaultOnScreen() {
        let width: CGFloat = 468
        let height: CGFloat = 470
        let screen = NSScreen.main ?? NSScreen.screens.first
        let vf = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let originX = (vf.maxX - width - 22).rounded()
        let originY = (vf.maxY - height - 28).rounded()
        panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
    }
}
