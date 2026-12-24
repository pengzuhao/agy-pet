import Foundation
import AppKit
import QuartzCore

@MainActor
extension BubblePanelController {
    // MARK: - Mode 1: Minimal Speech Bubble Stack

    func showBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        pushBubble(bubble, audioID: audioID, replaceStack: replaceStack)
    }

    func pushBubble(_ bubble: BubblePayload, audioID: String? = nil, replaceStack: Bool = false) {
        if isSpeechBubbleMutedForEdgeDock && bubble.kind != "error" && bubble.kind != "voice_echo" { return }
        let trimmed = bubble.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !isListening else { return }
        if activeApproval != nil { return } // Don't cover an active approval card

        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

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

        if let existingIdx = bubbleStack.firstIndex(where: { $0.id == itemID || ($0.text == trimmed && $0.kind == bubble.kind) }) {
            bubbleStack[existingIdx] = StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                audioId: audioID ?? bubbleStack[existingIdx].audioId,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused
            )
        } else {
            bubbleStack.append(StackedBubbleItem(
                id: itemID,
                text: trimmed,
                emotion: bubble.emotion,
                kind: bubble.kind,
                audioId: audioID,
                isSpeaking: isCurSpeaking,
                isPaused: isCurPaused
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
        let lowerEmotion = item.emotion.lowercased()
        if lowerKind == "thought" {
            return .thought
        }
        if lowerKind == "voice_echo" {
            return .voiceEcho
        }
        if lowerKind == "jealous" || lowerEmotion == "jealous" || lowerEmotion == "tsundere" {
            return .jealous
        }
        return .chat
    }

    private func cuteTextColor(for variant: CuteBubbleCardView.Variant) -> NSColor {
        switch variant {
        case .jealous: return BubblePalette.cuteTextJealous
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
            let isError = (item.emotion.lowercased() == "worried" || item.text.contains("失败") || item.text.contains("报错"))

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

            // Left vertical status accent bar (signature visual cue for task report cards)
            let accentBar = GradientFillView()
            accentBar.wantsLayer = true
            accentBar.layer?.cornerRadius = barWidth / 2.0
            accentBar.layer?.masksToBounds = true
            accentBar.setColors(
                isError
                    ? [BubblePalette.rose.cgColor, BubblePalette.amber.cgColor]
                    : [BubblePalette.emeraldLight.cgColor, BubblePalette.accentLav.cgColor]
            )
            accentBar.translatesAutoresizingMaskIntoConstraints = false

            let badge = BubbleBadgeView(
                text: isError ? "⚠️ 任务异常" : "✅ 任务汇报",
                style: isError ? .worried : .report,
                scale: s
            )
            let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
            closeBtn.toolTip = "关闭并停止播报"
            let targetID = item.id
            closeBtn.onClick = { [weak self] in
                self?.dismissBubble(id: targetID)
            }

            let headerRow = NSStackView(views: [badge, makeSpacer(), closeBtn])
            headerRow.orientation = .horizontal
            headerRow.alignment = .centerY
            headerRow.spacing = 8
            headerRow.translatesAutoresizingMaskIntoConstraints = false

            let label = WrappingLabel(text: item.text, font: font, color: BubblePalette.textMain, maxWidth: textMaxWidth)
            label.translatesAutoresizingMaskIntoConstraints = false

            let contentStack = NSStackView(views: [headerRow, label])
            contentStack.orientation = .vertical
            contentStack.alignment = .leading
            contentStack.spacing = (6.5 * s).rounded()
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
        guard !bubbleStack.isEmpty, !isListening, !isShowingQuota, !isShowingSystem, activeApproval == nil else { return }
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
        guard !isListening, activeApproval == nil else { return }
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

    // MARK: - Mode 3: Real-time Voice Listening Card

    func showListening(mode: VoiceHotkeyMode, transcript: String = "", chatMode: Bool = false) {
        isListening = true
        listeningChatMode = chatMode
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        activeContent = .listening(mode: mode, transcript: transcript, chatMode: chatMode)
        renderListening(mode: mode, transcript: transcript, chatMode: chatMode, animatePopIn: true)
        presentPanel()
    }

    func updateListeningPartial(_ text: String) {
        updateListeningTranscript(text)
    }

    func updateListeningTranscript(_ text: String) {
        guard isListening else { return }
        if case let .listening(mode, _, chatMode) = activeContent {
            activeContent = .listening(mode: mode, transcript: text, chatMode: chatMode)
        }
        guard let label = listeningTranscriptLabel else { return }
        let s = CGFloat(bubbleScale)
        if text.isEmpty {
            label.font = NSFont.systemFont(ofSize: 12.0 * s, weight: .regular)
            label.textColor = BubblePalette.textMuted
            label.stringValue = listeningChatMode
                ? "直接开口说话即可，停顿片刻自动发送（说“退出聊天”或点 × 结束）"
                : "正在聆听…"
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
        if let approval = activeApproval {
            showApproval(approval)
        } else {
            hidePanel()
        }
    }

    func renderListening(mode: VoiceHotkeyMode, transcript: String, chatMode: Bool, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (304.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()

        let isDispatch = (mode == .dispatch)
        let badgeStyle: BubbleBadgeView.Style = isDispatch ? .dispatch : .happy
        let dotColor = chatMode ? BubblePalette.emerald : BubblePalette.rose
        let badgeText = chatMode
            ? "连续聊天中 · 说完自动发送"
            : (isDispatch ? "直发侧边栏任务 · ⌥⇧Space" : "语音对话中 · ⌥Space")
        let placeholder = chatMode
            ? "直接开口说话即可，停顿片刻自动发送（说“退出聊天”或点 × 结束）"
            : "松开快捷键即发送，正在聆听…"

        let card = GlassCardView(style: .normal, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        let widthC = card.widthAnchor.constraint(equalToConstant: cardWidth)
        widthC.isActive = true
        listeningCardWidthConstraint = widthC

        // Header: pulsing dot inside badge + close button
        let badge = BubbleBadgeView(text: badgeText, style: badgeStyle, scale: s, pulsingDotColor: dotColor)
        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = chatMode ? "退出连续聊天模式（⌥⌃Space）" : "取消"
        closeBtn.onClick = { [weak self] in
            self?.onListeningCancelRequested?()
        }

        let headerRow = NSStackView(views: [badge, makeSpacer(), closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Waveform
        let waveform = ListeningWaveformView(scale: s)
        waveform.translatesAutoresizingMaskIntoConstraints = false
        listeningWaveformView = waveform

        // Transcript box
        let transcriptBox = NSView()
        transcriptBox.wantsLayer = true
        transcriptBox.layer?.backgroundColor = BubblePalette.insetDarkBg.cgColor
        transcriptBox.layer?.borderColor = BubblePalette.insetBorder.cgColor
        transcriptBox.layer?.borderWidth = 1.0
        transcriptBox.layer?.cornerRadius = (10.0 * s).rounded()
        transcriptBox.translatesAutoresizingMaskIntoConstraints = false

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

    init(scale s: CGFloat) {
        self.barWidth = max(3.0, (4.0 * s).rounded())
        self.barGap = max(2.5, (3.5 * s).rounded())
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor

        for _ in 0..<barCount {
            let lyr = CAGradientLayer()
            lyr.colors = [
                BubblePalette.accentGold.cgColor,
                BubblePalette.accentPink.cgColor,
                BubblePalette.accentLav.cgColor
            ]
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
