import Foundation
import AppKit
import QuartzCore

@MainActor
extension BubblePanelController {
    // MARK: - Mode 1: Minimal Speech Bubble Stack

    enum BubblePriority: Int, Comparable {
        case thought = 0
        case casual = 1
        case taskReport = 2
        case critical = 3

        static func < (lhs: BubblePriority, rhs: BubblePriority) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    nonisolated static func priority(forKind kind: String) -> BubblePriority {
        switch kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "thought":
            return .thought
        case "report", "error", "report_error":
            return .taskReport
        default:
            return .casual
        }
    }

    nonisolated static func projectColorIndex(for projectName: String, paletteCount: Int = 6) -> Int {
        guard paletteCount > 0 else { return 0 }
        let normalized = projectName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var hash: UInt64 = 14695981039346656037 // FNV-1a 64-bit
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Int(hash % UInt64(paletteCount))
    }

    private static let projectDotPalette: [NSColor] = [
        NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1.0), // #3B82F6
        NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.0), // #10B981
        NSColor(srgbRed: 0.961, green: 0.620, blue: 0.043, alpha: 1.0), // #F59E0B
        NSColor(srgbRed: 0.388, green: 0.400, blue: 0.945, alpha: 1.0), // #6366F1
        NSColor(srgbRed: 0.957, green: 0.247, blue: 0.369, alpha: 1.0), // #F43F5E
        NSColor(srgbRed: 0.024, green: 0.714, blue: 0.831, alpha: 1.0)  // #06B6D4
    ]

    private static func displayAgentLabel(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        let lower = trimmed.lowercased()
        if lower == "antigravity" || lower == "agy" {
            return nil
        }
        if lower == "claude code" || lower == "claude-code" {
            return "Claude"
        }
        return trimmed
    }

    func extendTaskReportGuard() {
        taskReportGuardUntil = nowProvider().addingTimeInterval(taskReportGuardInterval)
    }

    func shouldSuppressAutonomousThought(isAudioActive: Bool = false) -> Bool {
        if isAudioActive || playbackState.isActive { return true }
        if isShowingQuota || isListening { return true }
        if bubbleStack.contains(where: { Self.priority(forKind: $0.kind) > .thought }) { return true }
        if nowProvider() < taskReportGuardUntil { return true }
        return false
    }

    func showBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        pushBubble(bubble, audioID: audioID, replaceStack: replaceStack)
    }

    func pushBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        if isSpeechBubbleMutedForEdgeDock && bubble.kind != "error" && bubble.kind != "voice_echo" { return }
        let trimmed = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !isListening else { return }

        let incomingPriority = Self.priority(forKind: bubble.kind)
        if incomingPriority == .thought && shouldSuppressAutonomousThought() {
            return
        }
        let lowerKind = bubble.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if (lowerKind == "status" || lowerKind == "interact"),
           bubbleStack.contains(where: { Self.priority(forKind: $0.kind) == .taskReport }) {
            return
        }

        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        if incomingPriority == .taskReport {
            extendTaskReportGuard()
        }

        let incomingCat = Self.visualCategory(forKind: bubble.kind)
        if replaceStack || bubble.kind == "showcase" {
            bubbleStack.removeAll()
        } else if let existingLast = bubbleStack.last {
            // Keep casual cute bubbles and structured task/system cards visually separate
            let existingCat = Self.visualCategory(forKind: existingLast.kind)
            if existingCat.isCasualCute != incomingCat.isCasualCute
                || (existingCat == .taskReport) != (incomingCat == .taskReport) {
                bubbleStack.removeAll()
            }
        }

        let itemID = bubble.id.isEmpty ? UUID().uuidString : bubble.id
        let isCurSpeaking = (audioID != nil && playbackState.activeAudioID == audioID && playbackState.isPlaying)
        let isCurPaused = (audioID != nil && playbackState.activeAudioID == audioID && playbackState.isPaused)
        let cleanConvID = bubble.conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasConvID = (cleanConvID?.isEmpty == false)

        let existingIdx: Int?
        if let direct = bubbleStack.firstIndex(where: { $0.id == itemID || ($0.text == trimmed && $0.kind == bubble.kind) }) {
            existingIdx = direct
        } else if lowerKind == "report",
                  audioID != nil,
                  hasConvID,
                  let last = bubbleStack.last,
                  last.kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "report",
                  last.conversationId == cleanConvID {
            existingIdx = bubbleStack.count - 1
        } else {
            existingIdx = nil
        }

        if let idx = existingIdx {
            let prev = bubbleStack[idx]
            bubbleStack[idx] = StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                audioId: audioID ?? prev.audioId,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused,
                projectName: bubble.projectName ?? prev.projectName,
                sessionTitle: bubble.sessionTitle ?? prev.sessionTitle,
                agentName: bubble.agentName ?? prev.agentName,
                conversationId: cleanConvID ?? prev.conversationId
            )
        } else {
            bubbleStack.append(StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                audioId: audioID,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused,
                projectName: bubble.projectName,
                sessionTitle: bubble.sessionTitle,
                agentName: bubble.agentName,
                conversationId: cleanConvID
            ))
            while bubbleStack.count > maxVisibleBubbles {
                bubbleStack.removeFirst()
            }
        }

        syncSpeakingFlagsOnStack()
        lastBubbleTTLMs = max(2400, bubble.ttlMs)
        activeContent = .bubbleStack
        renderBubbleStack(animateNewOnly: true)
        presentPanel()
        scheduleBubbleDismissIfNeeded(ttlMs: lastBubbleTTLMs)
    }

    func dismissBubble(id: String? = nil) {
        if let id = id {
            bubbleStack.removeAll(where: { $0.id == id })
        } else {
            bubbleStack.removeAll()
        }
        onStopSpeechRequested?()
        if bubbleStack.isEmpty {
            renderedBubbleIDs.removeAll()
            hidePanel()
        } else {
            activeContent = .bubbleStack
            renderBubbleStack(animateNewOnly: true)
            reposition()
            scheduleBubbleDismissIfNeeded()
        }
    }

    func clearBubbleStack() {
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        hidePanel()
    }

    func syncSpeakingFlagsOnStack() {
        for idx in bubbleStack.indices {
            let aid = bubbleStack[idx].audioId
            let matched = (aid != nil && aid == playbackState.activeAudioID)
            bubbleStack[idx].isSpeaking = matched && playbackState.isPlaying
            bubbleStack[idx].isPaused = matched && playbackState.isPaused
        }
    }

    func renderBubbleStack(animateNewOnly: Bool) {
        clearLiveRefs()
        guard !bubbleStack.isEmpty else {
            renderedBubbleIDs.removeAll()
            rootView.setContentView(nil, tailEnabled: false)
            return
        }

        let latestKind = bubbleStack.last?.kind ?? "status"
        let visualCat = Self.visualCategory(forKind: latestKind)

        if visualCat.isCasualCute {
            renderCuteCasualStack(animateNewOnly: animateNewOnly)
        } else if visualCat == .taskReport {
            renderTaskReportStack(animateNewOnly: animateNewOnly)
        } else {
            renderSystemGlassStack(animateNewOnly: animateNewOnly)
        }
    }

    private func cuteVariant(for item: StackedBubbleItem) -> CuteBubbleCardView.Variant {
        let lowerKind = item.kind.lowercased()
        if lowerKind == "thought" {
            return .thought
        }
        if lowerKind == "voice_echo" {
            return .voiceEcho
        }
        return .chat
    }

    private func cuteTextColor(for variant: CuteBubbleCardView.Variant) -> NSColor {
        switch variant {
        case .voiceEcho: return BubblePalette.cuteTextEcho
        case .thought, .chat: return BubblePalette.cuteTextMain
        }
    }

    private func renderCuteCasualStack(animateNewOnly: Bool) {
        let s = CGFloat(bubbleScale)
        let prevIDs = renderedBubbleIDs
        var nextIDs = Set<String>()

        let stackView = NSStackView()
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = (7.0 * s).rounded()
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let isMulti = bubbleStack.count > 1
        let maxCardWidth = (264.0 * s).rounded()
        let minCardWidth = (128.0 * s).rounded()
        let padH = (13.0 * s).rounded()
        let padV = (9.5 * s).rounded()
        let closeSize = (18.0 * s).rounded()
        let rowGap: CGFloat = 7.0
        let font = NSFont.systemFont(ofSize: 13.0 * s, weight: .medium)

        let cardWidth: CGFloat
        if isMulti {
            let maxSingle = bubbleStack.map { ceil(($0.text as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 160
            let needed = maxSingle + padH * 2 + closeSize + rowGap + 8
            cardWidth = min(maxCardWidth, max((180.0 * s).rounded(), needed))
        } else {
            let text = bubbleStack[0].text
            let singleLineW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
            let needed = singleLineW + padH * 2 + closeSize + rowGap + 8
            cardWidth = min(maxCardWidth, max(minCardWidth, needed))
        }

        let textMaxWidth = max(56, cardWidth - padH * 2 - closeSize - rowGap)
        var cards: [CuteBubbleCardView] = []

        for (idx, item) in bubbleStack.enumerated() {
            nextIDs.insert(item.id)
            let isNew = !prevIDs.hasElement(item.id)
            let isLast = (idx == bubbleStack.count - 1)
            let variant = cuteVariant(for: item)
            let maxRadius = (variant == .thought ? 22.0 : 20.0) * s

            let card = CuteBubbleCardView(
                variant: variant,
                isOlder: !isLast && !item.isSpeaking && !item.isPaused,
                isSpeaking: item.isSpeaking,
                isPaused: item.isPaused,
                maxCornerRadius: maxRadius.rounded()
            )
            card.translatesAutoresizingMaskIntoConstraints = false
            card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

            let label = WrappingLabel(text: item.text, font: font, color: cuteTextColor(for: variant), maxWidth: textMaxWidth)
            label.translatesAutoresizingMaskIntoConstraints = false

            let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(10.5, 11.5 * s), lightTheme: true)
            closeBtn.toolTip = "关闭并停止说话"
            let targetID = item.id
            closeBtn.onClick = { [weak self] in
                self?.dismissBubble(id: targetID)
            }

            card.bodyView.addSubview(label)
            card.bodyView.addSubview(closeBtn)

            let cardPadV = (!isLast) ? (8.0 * s).rounded() : padV
            let labelBottomFit = label.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -cardPadV)
            labelBottomFit.priority = .defaultHigh
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
                label.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: cardPadV),
                label.bottomAnchor.constraint(lessThanOrEqualTo: card.bodyView.bottomAnchor, constant: -cardPadV),
                labelBottomFit,
                label.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -rowGap),

                closeBtn.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -(padH - 2)),
                closeBtn.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: cardPadV),
                closeBtn.bottomAnchor.constraint(lessThanOrEqualTo: card.bodyView.bottomAnchor, constant: -cardPadV)
            ])

            stackView.addArrangedSubview(card)
            cards.append(card)

            if animateNewOnly && isNew {
                card.playPopIn()
            }
        }

        let tailStyle: TailStyle
        if let anchorCard = cards.last, let latestItem = bubbleStack.last {
            if latestItem.kind.lowercased() == "thought" {
                tailStyle = .cuteThought(fill: anchorCard.tailFillColor, border: anchorCard.tailBorderColor)
            } else {
                tailStyle = .cuteSpeech(fill: anchorCard.tailFillColor, border: anchorCard.tailBorderColor)
            }
        } else {
            tailStyle = .glassTriangle
        }

        renderedBubbleIDs = nextIDs
        rootView.setContentView(stackView, tailEnabled: true, tailAnchorCards: cards, tailStyle: tailStyle)
        updateDesiredSizeFromLayout()
    }

    nonisolated static func isErrorTaskReport(emotion: String, kind: String) -> Bool {
        let em = emotion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kd = kind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return em == "worried" || kd == "error" || kd == "report_error"
    }

    private func renderTaskReportStack(animateNewOnly: Bool) {
        let s = CGFloat(bubbleScale)
        let prevIDs = renderedBubbleIDs
        var nextIDs = Set<String>()

        let stackView = NSStackView()
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = (7.0 * s).rounded()
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let cardWidth = (330.0 * s).rounded()
        let padH = (13.0 * s).rounded()
        let padV = (10.5 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let barWidth: CGFloat = 3.5
        let barInset: CGFloat = (9.0 * s).rounded()
        let contentLeading = padH + barWidth + 7.0
        let textMaxWidth = max(100, cardWidth - contentLeading - padH)
        let font = NSFont.systemFont(ofSize: 13.0 * s, weight: .regular)

        var cards: [GlassCardView] = []

        for (idx, item) in bubbleStack.enumerated() {
            nextIDs.insert(item.id)
            let isNew = !prevIDs.hasElement(item.id)
            let isLast = (idx == bubbleStack.count - 1)
            let isError = Self.isErrorTaskReport(emotion: item.emotion, kind: item.kind)

            let cardStyle: GlassCardView.Style
            if item.isSpeaking {
                cardStyle = .speakingActive
            } else if item.isPaused {
                cardStyle = .speakingPaused
            } else if !isLast {
                cardStyle = .older
            } else {
                cardStyle = isError ? .reportError : .reportSuccess
            }

            let card = GlassCardView(style: cardStyle, cornerRadius: (14.0 * s).rounded())
            card.translatesAutoresizingMaskIntoConstraints = false
            card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

            let accentBar = GradientFillView()
            accentBar.wantsLayer = true
            accentBar.layer?.cornerRadius = barWidth / 2.0
            accentBar.layer?.masksToBounds = true
            accentBar.setColors(
                isError
                    ? [BubblePalette.rose.cgColor, BubblePalette.amber.cgColor]
                    : [BubblePalette.emerald.cgColor, CompanionStudioTheme.primary.cgColor]
            )
            accentBar.translatesAutoresizingMaskIntoConstraints = false

            let badge = BubbleBadgeView(
                text: isError ? "⚠️ 任务异常" : "✅ 任务汇报",
                style: isError ? .worried : .report,
                scale: s
            )
            var leftHeaderViews: [NSView] = [badge]
            let cleanProject = item.projectName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cleanProject.isEmpty {
                let chip = makeProjectPillView(name: cleanProject, scale: s)
                leftHeaderViews.append(chip)
            }
            let leftHeader = NSStackView(views: leftHeaderViews)
            leftHeader.orientation = .horizontal
            leftHeader.alignment = .centerY
            leftHeader.spacing = 6
            leftHeader.translatesAutoresizingMaskIntoConstraints = false

            var rightHeaderViews: [NSView] = []
            if let agentText = Self.displayAgentLabel(item.agentName) {
                let agentTag = makeAgentTagView(name: agentText, scale: s)
                rightHeaderViews.append(agentTag)
            }
            let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
            closeBtn.toolTip = "关闭并停止播报"
            let targetID = item.id
            closeBtn.onClick = { [weak self] in
                self?.dismissBubble(id: targetID)
            }
            rightHeaderViews.append(closeBtn)
            let rightHeader = NSStackView(views: rightHeaderViews)
            rightHeader.orientation = .horizontal
            rightHeader.alignment = .centerY
            rightHeader.spacing = 5
            rightHeader.translatesAutoresizingMaskIntoConstraints = false

            let headerRow = NSStackView(views: [leftHeader, makeSpacer(), rightHeader])
            headerRow.orientation = .horizontal
            headerRow.alignment = .centerY
            headerRow.spacing = 6
            headerRow.translatesAutoresizingMaskIntoConstraints = false

            let label = WrappingLabel(text: item.text, font: font, color: BubblePalette.textMain, maxWidth: textMaxWidth)
            label.translatesAutoresizingMaskIntoConstraints = false

            var bodyViews: [NSView] = [headerRow]
            let cleanTitle = item.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cleanTitle.isEmpty && cleanTitle.caseInsensitiveCompare(cleanProject) != .orderedSame {
                let titleLabel = NSTextField(labelWithString: cleanTitle)
                titleLabel.font = NSFont.systemFont(ofSize: 11.5 * s, weight: .regular)
                titleLabel.textColor = BubblePalette.textMuted
                titleLabel.lineBreakMode = .byTruncatingTail
                titleLabel.maximumNumberOfLines = 1
                titleLabel.usesSingleLineMode = true
                titleLabel.translatesAutoresizingMaskIntoConstraints = false
                titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: textMaxWidth).isActive = true
                bodyViews.append(titleLabel)
            }
            bodyViews.append(label)

            let contentStack = NSStackView(views: bodyViews)
            contentStack.orientation = .vertical
            contentStack.alignment = .leading
            contentStack.spacing = (5.5 * s).rounded()
            contentStack.translatesAutoresizingMaskIntoConstraints = false

            card.bodyView.addSubview(accentBar)
            card.bodyView.addSubview(contentStack)

            NSLayoutConstraint.activate([
                accentBar.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
                accentBar.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: barInset),
                accentBar.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -barInset),
                accentBar.widthAnchor.constraint(equalToConstant: barWidth),

                contentStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: contentLeading),
                contentStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
                contentStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
                contentStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

                headerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor)
            ])

            stackView.addArrangedSubview(card)
            cards.append(card)

            if animateNewOnly && isNew {
                card.playPopIn()
            }
        }

        renderedBubbleIDs = nextIDs
        rootView.setContentView(stackView, tailEnabled: true, tailAnchorCards: cards, tailStyle: .glassTriangle)
        updateDesiredSizeFromLayout()
    }

    private func makeProjectPillView(name: String, scale s: CGFloat) -> NSView {
        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = (9.0 * s).rounded()
        pill.layer?.borderWidth = 1.0
        pill.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.subtleSurface, for: pill)
        pill.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: pill)
        pill.translatesAutoresizingMaskIntoConstraints = false

        let dotSize = (7.0 * s).rounded()
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = dotSize / 2.0
        let colorIdx = Self.projectColorIndex(for: name, paletteCount: Self.projectDotPalette.count)
        dot.layer?.backgroundColor = Self.projectDotPalette[colorIdx].cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false

        let text = NSTextField(labelWithString: name)
        text.font = NSFont.systemFont(ofSize: 11.0 * s, weight: .medium)
        text.textColor = BubblePalette.textMain
        text.lineBreakMode = .byTruncatingTail
        text.maximumNumberOfLines = 1
        text.usesSingleLineMode = true
        text.translatesAutoresizingMaskIntoConstraints = false
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let row = NSStackView(views: [dot, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 4.5
        row.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(row)

        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: dotSize),
            dot.heightAnchor.constraint(equalToConstant: dotSize),
            row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 6.5),
            row.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -6.5),
            row.topAnchor.constraint(equalTo: pill.topAnchor, constant: 2.5),
            row.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -2.5),
            pill.widthAnchor.constraint(lessThanOrEqualToConstant: (132.0 * s).rounded())
        ])
        return pill
    }

    private func makeAgentTagView(name: String, scale s: CGFloat) -> NSView {
        let pill = NSView()
        pill.wantsLayer = true
        pill.layer?.cornerRadius = (5.0 * s).rounded()
        pill.layer?.borderWidth = 1.0
        pill.layer?.backgroundColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.subtleSurface, for: pill)
        pill.layer?.borderColor = CompanionStudioTheme.cgColor(CompanionStudioTheme.cardBorder, for: pill)
        pill.translatesAutoresizingMaskIntoConstraints = false

        let text = NSTextField(labelWithString: name)
        text.font = NSFont.systemFont(ofSize: 10.5 * s, weight: .medium)
        text.textColor = BubblePalette.textMuted
        text.lineBreakMode = .byTruncatingTail
        text.maximumNumberOfLines = 1
        text.usesSingleLineMode = true
        text.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(text)

        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 5),
            text.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -5),
            text.topAnchor.constraint(equalTo: pill.topAnchor, constant: 1.5),
            text.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -1.5)
        ])
        return pill
    }

    private func renderSystemGlassStack(animateNewOnly: Bool) {
        let s = CGFloat(bubbleScale)
        let prevIDs = renderedBubbleIDs
        var nextIDs = Set<String>()

        let stackView = NSStackView()
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = (7.0 * s).rounded()
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let isMulti = bubbleStack.count > 1
        let maxCardWidth = (304.0 * s).rounded()
        let minCardWidth = (156.0 * s).rounded()
        let padH = (12.0 * s).rounded()
        let padV = (10.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let rowGap: CGFloat = 8.0
        let font = NSFont.systemFont(ofSize: 13.5 * s, weight: .regular)

        let cardWidth: CGFloat
        if isMulti {
            cardWidth = maxCardWidth
        } else {
            let text = bubbleStack[0].text
            let singleLineW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
            let needed = singleLineW + padH * 2 + closeSize + rowGap + 6
            cardWidth = min(maxCardWidth, max(minCardWidth, needed))
        }

        let textMaxWidth = max(60, cardWidth - padH * 2 - closeSize - rowGap)
        var cards: [GlassCardView] = []

        for (idx, item) in bubbleStack.enumerated() {
            nextIDs.insert(item.id)
            let isNew = !prevIDs.hasElement(item.id)
            let isLast = (idx == bubbleStack.count - 1)

            let style: GlassCardView.Style
            if item.isSpeaking {
                style = .speakingActive
            } else if item.isPaused {
                style = .speakingPaused
            } else if !isLast {
                style = .older
            } else {
                style = .normal
            }

            let card = GlassCardView(style: style, cornerRadius: (16.0 * s).rounded())
            card.translatesAutoresizingMaskIntoConstraints = false
            card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

            let label = WrappingLabel(text: item.text, font: font, color: BubblePalette.textMain, maxWidth: textMaxWidth)
            label.translatesAutoresizingMaskIntoConstraints = false

            let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
            closeBtn.toolTip = "关闭并停止说话"
            let targetID = item.id
            closeBtn.onClick = { [weak self] in
                self?.dismissBubble(id: targetID)
            }

            card.bodyView.addSubview(label)
            card.bodyView.addSubview(closeBtn)

            let cardPadV = (style == .older) ? (8.5 * s).rounded() : padV
            let labelBottomFit = label.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -cardPadV)
            labelBottomFit.priority = .defaultHigh
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
                label.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: cardPadV),
                label.bottomAnchor.constraint(lessThanOrEqualTo: card.bodyView.bottomAnchor, constant: -cardPadV),
                labelBottomFit,
                label.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -rowGap),

                closeBtn.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
                closeBtn.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: cardPadV),
                closeBtn.bottomAnchor.constraint(lessThanOrEqualTo: card.bodyView.bottomAnchor, constant: -cardPadV)
            ])

            stackView.addArrangedSubview(card)
            cards.append(card)

            if animateNewOnly && isNew {
                card.playPopIn()
            }
        }

        renderedBubbleIDs = nextIDs
        rootView.setContentView(stackView, tailEnabled: true, tailAnchorCards: cards, tailStyle: .glassTriangle)
        updateDesiredSizeFromLayout()
    }

    func scheduleBubbleDismissIfNeeded(ttlMs: Int? = nil) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        guard !bubbleStack.isEmpty, !isListening, !isShowingQuota else { return }
        guard !isHoveringBubble, !playbackState.isActive else { return }
        let ttl = max(2000, ttlMs ?? lastBubbleTTLMs)
        dismissTimer = Timer.scheduledTimer(withTimeInterval: Double(ttl) / 1000.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                guard !self.isHoveringBubble, !self.playbackState.isActive else { return }
                self.bubbleStack.removeAll()
                self.renderedBubbleIDs.removeAll()
                self.hidePanel()
            }
        }
    }

    // MARK: - Mode 2: Toast Pill

    func showToast(_ text: String, duration: TimeInterval = 1.6, forceShow: Bool = false) {
        if isSpeechBubbleMutedForEdgeDock && !forceShow { return }
        guard !isListening else { return }
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        activeContent = .toast(text: text)
        renderToast(text: text, animatePopIn: true)
        presentPanel()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hidePanel()
            }
        }
    }

    func renderToast(text: String, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let font = NSFont.systemFont(ofSize: 12.5 * s, weight: .semibold)
        let padH = (16.0 * s).rounded()
        let padV = (8.0 * s).rounded()
        let maxTextW = (340.0 * s).rounded()

        let singleW = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let textW = min(maxTextW, max((90.0 * s).rounded(), singleW + 4))

        let label = WrappingLabel(text: text, font: font, color: BubblePalette.toastText, maxWidth: textW)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        let card = GlassCardView(style: .toast, cornerRadius: 18.0)
        card.translatesAutoresizingMaskIntoConstraints = false
        card.bodyView.addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            label.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            label.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            label.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV)
        ])

        rootView.setContentView(card, tailEnabled: false)
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    // MARK: - Mode 3: Real-time Simplex Voice Listening Card

    func showListening(mode: VoiceHotkeyMode, transcript: String = "") {
        isListening = true
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        activeContent = .listening(mode: mode, transcript: transcript)
        renderListening(mode: mode, transcript: transcript, animatePopIn: true)
        presentPanel()
    }

    func updateListeningPartial(_ text: String) {
        updateListeningTranscript(text)
    }

    func updateListeningTranscript(_ text: String) {
        guard isListening else { return }
        if case let .listening(mode, _) = activeContent {
            activeContent = .listening(mode: mode, transcript: text)
        }
        guard let label = listeningTranscriptLabel else { return }
        let s = CGFloat(bubbleScale)
        if text.isEmpty {
            label.font = NSFont.systemFont(ofSize: 12.0 * s, weight: .regular)
            label.textColor = BubblePalette.textMuted
            label.stringValue = "正在聆听…"
        } else {
            label.font = NSFont.systemFont(ofSize: 13.0 * s, weight: .regular)
            label.textColor = BubblePalette.toastText
            label.stringValue = text
        }
        label.invalidateIntrinsicContentSize()
        updateDesiredSizeFromLayout()
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func updateListeningLevel(_ level: Double) {
        guard isListening else { return }
        let clamped = max(0.0, min(1.0, level))
        listeningWaveformView?.updateLevel(clamped)
    }

    func endListening() {
        guard isListening else { return }
        isListening = false
        listeningWaveformView = nil
        listeningTranscriptLabel = nil
        hidePanel()
    }

    func renderListening(mode: VoiceHotkeyMode, transcript: String, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (304.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()

        let isDispatch = (mode == .dispatch)
        let badgeStyle: BubbleBadgeView.Style = isDispatch ? .dispatch : .happy
        let dotColor = BubblePalette.rose
        let badgeText = isDispatch ? "直发侧边栏任务 · ⌥⇧Space" : "语音问答中 · ⌥Space"
        let placeholder = "松开快捷键即发送，正在聆听…"

        let card = GlassCardView(style: .normal, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        let widthC = card.widthAnchor.constraint(equalToConstant: cardWidth)
        widthC.isActive = true
        listeningCardWidthConstraint = widthC

        let badge = BubbleBadgeView(text: badgeText, style: badgeStyle, scale: s, pulsingDotColor: dotColor)
        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = "取消"
        closeBtn.onClick = { [weak self] in
            self?.onListeningCancelRequested?()
        }

        let headerRow = NSStackView(views: [badge, makeSpacer(), closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let waveform = ListeningWaveformView(scale: s)
        waveform.translatesAutoresizingMaskIntoConstraints = false
        listeningWaveformView = waveform

        let transcriptBox = AdaptiveSurfaceBox(
            fill: BubblePalette.insetDarkBg,
            border: BubblePalette.insetBorder,
            radius: (10.0 * s).rounded()
        )

        let boxPadH = (10.0 * s).rounded()
        let boxPadV = (7.5 * s).rounded()
        let textMaxWidth = max(80, cardWidth - padH * 2 - boxPadH * 2)

        let displayText = transcript.isEmpty ? placeholder : transcript
        let displayFont = NSFont.systemFont(ofSize: (transcript.isEmpty ? 12.0 : 13.0) * s, weight: .regular)
        let displayColor = transcript.isEmpty ? BubblePalette.textMuted : BubblePalette.toastText

        let transcriptLabel = WrappingLabel(text: displayText, font: displayFont, color: displayColor, maxWidth: textMaxWidth)
        transcriptLabel.translatesAutoresizingMaskIntoConstraints = false
        listeningTranscriptLabel = transcriptLabel

        transcriptBox.addSubview(transcriptLabel)
        NSLayoutConstraint.activate([
            transcriptLabel.leadingAnchor.constraint(equalTo: transcriptBox.leadingAnchor, constant: boxPadH),
            transcriptLabel.trailingAnchor.constraint(equalTo: transcriptBox.trailingAnchor, constant: -boxPadH),
            transcriptLabel.topAnchor.constraint(equalTo: transcriptBox.topAnchor, constant: boxPadV),
            transcriptLabel.bottomAnchor.constraint(equalTo: transcriptBox.bottomAnchor, constant: -boxPadV)
        ])

        let bodyStack = NSStackView(views: [headerRow, waveform, transcriptBox])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (8.0 * s).rounded()
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            waveform.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            waveform.heightAnchor.constraint(equalToConstant: (28.0 * s).rounded()),
            transcriptBox.widthAnchor.constraint(equalTo: bodyStack.widthAnchor)
        ])

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }
}

// MARK: - 16-Bar Live Voice Waveform View

final class ListeningWaveformView: NSView {
    private let barCount = 16
    private let barWidth: CGFloat
    private let barGap: CGFloat
    private var barLayers: [CAGradientLayer] = []
    private var currentLevel: Double = 0.0

    override var isFlipped: Bool { true }

    init(scale s: CGFloat, tintColors: [CGColor]? = nil) {
        self.barWidth = max(3.0, (4.0 * s).rounded())
        self.barGap = max(2.5, (3.5 * s).rounded())
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        let resolvedColors = tintColors ?? [
            CompanionStudioTheme.primary.cgColor,
            BubblePalette.skyBlue.cgColor,
            BubblePalette.emerald.cgColor
        ]

        for _ in 0..<barCount {
            let lyr = CAGradientLayer()
            lyr.colors = resolvedColors
            lyr.startPoint = CGPoint(x: 0.5, y: 0.0)
            lyr.endPoint = CGPoint(x: 0.5, y: 1.0)
            lyr.cornerRadius = barWidth / 2.0
            layer?.addSublayer(lyr)
            barLayers.append(lyr)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateLevel(_ level: Double) {
        currentLevel = max(0.0, min(1.0, level))
        layoutBars(animated: true)
    }

    override func layout() {
        super.layout()
        layoutBars(animated: false)
    }

    private func layoutBars(animated: Bool) {
        let totalW = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * barGap
        let startX = max(0, (bounds.width - totalW) / 2.0)
        let maxH = max(8, bounds.height)
        let now = CACurrentMediaTime() * 12.0

        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.065)
        }
        for (idx, lyr) in barLayers.enumerated() {
            let centerWeight = 1.0 - abs(Double(idx) - 7.5) / 8.5
            let harmonic = 0.55 + 0.45 * sin(now + Double(idx) * 0.85)
            let pct = max(0.18, min(1.0, 0.20 + currentLevel * 0.82 * centerWeight * harmonic))
            let h = max(4.0, (maxH * CGFloat(pct)).rounded())
            let x = startX + CGFloat(idx) * (barWidth + barGap)
            let y = (maxH - h) / 2.0
            lyr.frame = CGRect(x: x, y: y, width: barWidth, height: h)
        }
        CATransaction.commit()
    }
}
