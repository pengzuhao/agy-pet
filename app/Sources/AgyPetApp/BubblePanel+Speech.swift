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
        if isShowingVoiceChatStage {
            // While full-duplex 6-state chat stage is active, route speech updates into the stage's Speaking text
            // instead of knocking down the 6-state stage, preserving multi-sentence cumulative text.
            if bubble.kind == "speech" || bubble.kind == "speech_sync" || bubble.kind == "chat" {
                if case let .speaking(existing, _) = activeVoiceChatStage {
                    let combined: String
                    if existing.isEmpty || trimmed.hasPrefix(existing) || existing == "正在语音播报中…" {
                        combined = trimmed
                    } else if existing.contains(trimmed) {
                        combined = existing
                    } else {
                        combined = "\(existing) \(trimmed)"
                    }
                    updateChatSpeakingText(combined)
                } else {
                    showVoiceChatStage(.speaking(text: trimmed, progress: 0.08))
                }
            }
            return
        }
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
        guard !isListening, !isShowingVoiceChatStage, activeApproval == nil else { return }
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
        if case let .voiceChatStage(stage) = activeContent {
            switch stage {
            case .listening:
                activeContent = .voiceChatStage(.listening(transcript: text))
            case .waitMore:
                activeContent = .voiceChatStage(.waitMore(transcript: text))
            case let .interrupted(spoken, unspoken, pct, _):
                activeContent = .voiceChatStage(.interrupted(spokenPrefix: spoken, unspokenSuffix: unspoken, percent: pct, newTranscript: text))
            default:
                break
            }
            if let label = chatStageTranscriptLabel {
                let s = CGFloat(bubbleScale)
                if text.isEmpty {
                    label.font = NSFont.systemFont(ofSize: 12.0 * s, weight: .regular)
                    label.textColor = BubblePalette.textMuted
                    label.stringValue = "直接开口说话即可，停顿片刻自动发送（随时开口可打断）"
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
            return
        }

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
        let clamped = max(0.0, min(1.0, level))
        if isShowingVoiceChatStage {
            chatStageWaveformView?.updateLevel(clamped)
            return
        }
        guard isListening else { return }
        listeningWaveformView?.updateLevel(clamped)
    }

    func endListening() {
        guard isListening else { return }
        isListening = false
        listeningWaveformView = nil
        listeningTranscriptLabel = nil
        if isShowingVoiceChatStage {
            return
        }
        if let approval = activeApproval {
            showApproval(approval)
        } else {
            hidePanel()
        }
    }

    // MARK: - Mode 3B: Full-Duplex 6-State Voice Chat Stage (Scheme B Companion Studio)

    func showVoiceChatStage(_ state: VoiceChatStageState) {
        guard activeApproval == nil else { return }
        let wasAlreadyStage = isShowingVoiceChatStage
        isListening = false
        listeningChatMode = true
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        activeContent = .voiceChatStage(state)
        renderVoiceChatStage(state, animatePopIn: !wasAlreadyStage)
        presentPanel()
    }

    func endVoiceChatStage() {
        guard isShowingVoiceChatStage else { return }
        clearLiveRefs()
        if let approval = activeApproval {
            showApproval(approval)
        } else {
            hidePanel()
        }
    }

    func updateChatSpeakingText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard case let .voiceChatStage(.speaking(_, progress)) = activeContent else {
            showVoiceChatStage(.speaking(text: trimmed, progress: 0.08))
            return
        }
        activeContent = .voiceChatStage(.speaking(text: trimmed, progress: progress))
        if let label = chatStageTranscriptLabel {
            let s = CGFloat(bubbleScale)
            label.font = NSFont.systemFont(ofSize: 13.0 * s, weight: .regular)
            label.textColor = BubblePalette.toastText
            label.stringValue = trimmed
            label.invalidateIntrinsicContentSize()
            updateDesiredSizeFromLayout()
            if isVisible && !isSuppressed {
                reposition()
            }
        } else {
            showVoiceChatStage(.speaking(text: trimmed, progress: progress))
        }
    }

    func updateChatSpeakingProgress(_ progress: Double) {
        guard case let .voiceChatStage(.speaking(text, _)) = activeContent else { return }
        let clamped = max(0.02, min(1.0, progress))
        activeContent = .voiceChatStage(.speaking(text: text, progress: clamped))
        if let track = chatStageProgressBarTrack,
           let widthC = chatStageProgressBarWidthConstraint {
            let trackW = max(120, track.bounds.width)
            widthC.constant = max(8, (trackW * CGFloat(clamped)).rounded())
        }
        if let pctLabel = chatStageProgressPercentLabel {
            pctLabel.stringValue = "\(Int((clamped * 100.0).rounded()))%"
        }
    }

    func updateMicGuardBanner(state: VoiceSessionEngine.MicGuardState, reason: String) {
        switch state {
        case .suspendedForMeeting, .suspendedForLock:
            let msg = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            micGuardBannerText = msg.isEmpty ? "会议/锁屏自动挂麦 · 已释放麦克风并静音播报" : msg
        case .active, .lowPowerWatch, .hibernated:
            micGuardBannerText = nil
        }
        if case let .voiceChatStage(stage) = activeContent {
            renderVoiceChatStage(stage, animatePopIn: false)
            reposition()
        }
    }

    func updateDegradedBadge(degraded: Bool, reason: String?) {
        if degraded {
            let cleaned = (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            sttDegradedReason = cleaned.isEmpty ? "本地精转降级 · 当前使用系统离线识别" : cleaned
        } else {
            sttDegradedReason = nil
        }
        if case let .voiceChatStage(stage) = activeContent {
            renderVoiceChatStage(stage, animatePopIn: false)
            reposition()
        } else if case let .listening(mode, transcript, chatMode) = activeContent {
            renderListening(mode: mode, transcript: transcript, chatMode: chatMode, animatePopIn: false)
            reposition()
        }
    }

    func updateSpeakerRelockBanner(text: String?) {
        let cleaned = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let next: String? = cleaned.isEmpty ? nil : cleaned
        guard speakerRelockBannerText != next else { return }
        speakerRelockBannerText = next
        if case let .voiceChatStage(stage) = activeContent {
            renderVoiceChatStage(stage, animatePopIn: false)
            reposition()
        }
    }

    func updateSpeakerLockBadgeState(
        speakerLockEnabled: Bool,
        ownerEnrolled: Bool,
        guestBypass: Bool,
        chatSpeakerLockState: String = "unlocked"
    ) {
        let changed = (speakerLockEnabledForStage != speakerLockEnabled)
            || (ownerVoiceprintEnrolledForStage != ownerEnrolled)
            || (speakerGuestBypassForStage != guestBypass)
            || (chatSpeakerLockStateForStage != chatSpeakerLockState)
        speakerLockEnabledForStage = speakerLockEnabled
        ownerVoiceprintEnrolledForStage = ownerEnrolled
        speakerGuestBypassForStage = guestBypass
        chatSpeakerLockStateForStage = chatSpeakerLockState
        guard changed else { return }
        if case let .voiceChatStage(stage) = activeContent {
            renderVoiceChatStage(stage, animatePopIn: false)
            reposition()
        }
    }

    func handleSpeakerStagePillClick() {
        let pillState = Self.resolveSpeakerStagePillState(
            speakerLockEnabled: speakerLockEnabledForStage,
            ownerEnrolled: ownerVoiceprintEnrolledForStage,
            guestBypass: speakerGuestBypassForStage,
            chatSpeakerLockState: chatSpeakerLockStateForStage
        )
        switch Self.resolveSpeakerStagePillClickAction(for: pillState) {
        case .none:
            break
        case .resetSpeakerLock:
            onResetSpeakerLockRequested?()
        case .toggleGuestBypass:
            onToggleSpeakerGuestBypassRequested?()
        }
    }

    func renderVoiceChatStage(_ state: VoiceChatStageState, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (348.0 * s).rounded()
        let padH = (15.0 * s).rounded()
        let padV = (13.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let innerWidth = max(120, cardWidth - padH * 2)

        // Scheme B warm 22px rounded Companion Studio card
        let cardStyle: GlassCardView.Style
        let badgeText: String
        let badgeStyle: BubbleBadgeView.Style
        let dotColor: NSColor
        let statusTitle: String
        let showAmberBreathe: Bool

        switch state {
        case .idle:
            cardStyle = .normal
            badgeText = "待命 · 连续聊天"
            badgeStyle = .happy
            dotColor = BubblePalette.textMuted
            statusTitle = "随时开口就能聊"
            showAmberBreathe = false
        case .listening:
            cardStyle = .reportSuccess
            badgeText = "聆听中 · 全双工"
            badgeStyle = .report
            dotColor = BubblePalette.emeraldLight
            statusTitle = "正在认真听你说…"
            showAmberBreathe = false
        case .waitMore:
            cardStyle = .approval
            badgeText = "等你续说 · 防抢话"
            badgeStyle = .worried
            dotColor = BubblePalette.amber
            statusTitle = "不着急，等你把话说完…"
            showAmberBreathe = true
        case .thinking:
            cardStyle = .normal
            badgeText = "思考中 · 组织回复"
            badgeStyle = .happy
            dotColor = BubblePalette.accentLav
            statusTitle = "嗯，我想想…"
            showAmberBreathe = false
        case .speaking:
            cardStyle = .speakingActive
            badgeText = "播报中 · 随时开口可打断"
            badgeStyle = .dispatch
            dotColor = BubblePalette.accentPink
            statusTitle = "\(characterSelfName)正在说"
            showAmberBreathe = false
        case let .interrupted(_, _, pct, _):
            cardStyle = .reportSuccess
            badgeText = "已打断 (\(pct)%) · 聆听中"
            badgeStyle = .report
            dotColor = BubblePalette.emeraldLight
            statusTitle = "好的我停下了，你说！"
            showAmberBreathe = false
        }

        let card = GlassCardView(style: cardStyle, cornerRadius: (22.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        if showAmberBreathe {
            let breathe = CABasicAnimation(keyPath: "opacity")
            breathe.fromValue = 0.86
            breathe.toValue = 1.0
            breathe.duration = 1.35
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            card.layer?.add(breathe, forKey: "waitMoreAmberBreathe")
        }

        // 1. Header Row: Badge + optional minimal Owner-Lock / Guest-Mode pill + Close/Exit button
        let badge = BubbleBadgeView(text: badgeText, style: badgeStyle, scale: s, pulsingDotColor: dotColor)
        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = "退出连续聊天模式（⌥⌃Space）"
        closeBtn.onClick = { [weak self] in
            self?.onListeningCancelRequested?()
        }

        var headerItems: [NSView] = [badge, makeSpacer()]
        let speakerPillState = Self.resolveSpeakerStagePillState(
            speakerLockEnabled: speakerLockEnabledForStage,
            ownerEnrolled: ownerVoiceprintEnrolledForStage,
            guestBypass: speakerGuestBypassForStage,
            chatSpeakerLockState: chatSpeakerLockStateForStage
        )
        if speakerPillState != .hidden {
            let guestBtn = BubblePillButton(
                icon: nil,
                title: speakerPillState.title,
                scale: max(0.85, s * 0.92)
            )
            guestBtn.setHighlightedState(speakerPillState.isHighlighted)
            guestBtn.toolTip = speakerPillState.toolTip
            guestBtn.onClick = { [weak self] in
                self?.handleSpeakerStagePillClick()
            }
            headerItems.append(guestBtn)
        }
        headerItems.append(closeBtn)

        let headerRow = NSStackView(views: headerItems)
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        var bodyViews: [NSView] = [headerRow]

        // 2. Optional Meeting / Lock Auto-Mute Banner
        if let guardText = micGuardBannerText, !guardText.isEmpty {
            let guardBanner = makeStageBannerBox(
                text: "🔇 会议/锁屏自动挂麦：\(guardText)",
                bgColor: NSColor(srgbRed: 0.388, green: 0.400, blue: 0.945, alpha: 0.24),
                borderColor: NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.52),
                textColor: NSColor(srgbRed: 0.910, green: 0.925, blue: 1.0, alpha: 1.0),
                maxWidth: innerWidth - 20,
                scale: s
            )
            bodyViews.append(guardBanner)
        }

        // 3. Optional Explicit Local STT Degradation Badge (never silent!)
        if let degReason = sttDegradedReason, !degReason.isEmpty {
            let degBanner = makeStageBannerBox(
                text: "⚠️ 本地精转降级：\(degReason)",
                bgColor: NSColor(srgbRed: 0.961, green: 0.620, blue: 0.043, alpha: 0.22),
                borderColor: NSColor(srgbRed: 0.992, green: 0.878, blue: 0.278, alpha: 0.52),
                textColor: NSColor(srgbRed: 1.0, green: 0.945, blue: 0.780, alpha: 1.0),
                maxWidth: innerWidth - 20,
                scale: s
            )
            bodyViews.append(degBanner)
        }

        // 3.5 Optional Speaker-Lock Relock Hint Banner (clickable to reset first-speaker voiceprint)
        if let relockText = speakerRelockBannerText, !relockText.isEmpty {
            let relockBanner = makeSpeakerRelockBannerBox(
                text: relockText,
                maxWidth: innerWidth - 20,
                scale: s
            )
            bodyViews.append(relockBanner)
        }

        // 4. Title Line
        let titleField = WrappingLabel(
            text: statusTitle,
            font: NSFont.systemFont(ofSize: 13.0 * s, weight: .semibold),
            color: BubblePalette.textMain,
            maxWidth: innerWidth
        )
        titleField.translatesAutoresizingMaskIntoConstraints = false
        bodyViews.append(titleField)

        // 5. State-Specific Interactive Stage Content
        switch state {
        case .idle:
            let sub = WrappingLabel(
                text: "轻监听待命中，直接开口就能聊；播报中随时开口即可打断。",
                font: NSFont.systemFont(ofSize: 12.0 * s, weight: .regular),
                color: BubblePalette.textSub,
                maxWidth: innerWidth
            )
            sub.translatesAutoresizingMaskIntoConstraints = false
            bodyViews.append(sub)

        case let .listening(transcript):
            let wave = ListeningWaveformView(scale: s, tintColors: [
                BubblePalette.emeraldLight.cgColor,
                BubblePalette.emerald.cgColor,
                BubblePalette.skyBlue.cgColor
            ])
            wave.translatesAutoresizingMaskIntoConstraints = false
            wave.heightAnchor.constraint(equalToConstant: (26.0 * s).rounded()).isActive = true
            chatStageWaveformView = wave
            bodyViews.append(wave)

            let box = makeTranscriptInsetBox(
                text: transcript,
                placeholder: "直接开口说话即可，停顿片刻自动发送…",
                maxWidth: innerWidth,
                scale: s
            )
            bodyViews.append(box)
            bodyViews.append(makeManualFallbackControlRow(scale: s, showSpaceWait: true))

        case let .waitMore(transcript):
            let wave = ListeningWaveformView(scale: s, tintColors: [
                BubblePalette.yellowBright.cgColor,
                BubblePalette.amber.cgColor,
                BubblePalette.accentGold.cgColor
            ])
            wave.translatesAutoresizingMaskIntoConstraints = false
            wave.heightAnchor.constraint(equalToConstant: (22.0 * s).rounded()).isActive = true
            wave.updateLevel(0.18)
            chatStageWaveformView = wave
            bodyViews.append(wave)

            let box = makeTranscriptInsetBox(
                text: transcript,
                placeholder: "不着急，等你把话说完…",
                maxWidth: innerWidth,
                scale: s
            )
            bodyViews.append(box)
            bodyViews.append(makeManualFallbackControlRow(scale: s, showSpaceWait: true))

        case let .thinking(hint):
            let text = hint.isEmpty ? "正在并行组织回复与首句语音，随时开口可改口…" : hint
            let box = makeTranscriptInsetBox(
                text: text,
                placeholder: text,
                maxWidth: innerWidth,
                scale: s
            )
            bodyViews.append(box)

        case let .speaking(text, progress):
            let speechBox = makeTranscriptInsetBox(
                text: text.isEmpty ? "正在语音播报中…" : text,
                placeholder: "正在语音播报中…",
                maxWidth: innerWidth,
                scale: s
            )
            bodyViews.append(speechBox)

            // Playback progress bar + "随时开口可打断" hint + Stop button
            let clamped = max(0.02, min(1.0, progress))
            let hintLabel = NSTextField(labelWithString: "🎙️ 随时开口可打断")
            hintLabel.font = NSFont.systemFont(ofSize: 11.0 * s, weight: .medium)
            hintLabel.textColor = BubblePalette.textSub
            hintLabel.translatesAutoresizingMaskIntoConstraints = false

            let pctLabel = NSTextField(labelWithString: "\(Int((clamped * 100.0).rounded()))%")
            pctLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .semibold)
            pctLabel.textColor = BubblePalette.accentPink
            pctLabel.translatesAutoresizingMaskIntoConstraints = false
            chatStageProgressPercentLabel = pctLabel

            let stopBtn = BubblePillButton(icon: nil, title: "停止播报", scale: s)
            stopBtn.onClick = { [weak self] in
                self?.onStopSpeechRequested?()
            }

            let metaRow = NSStackView(views: [hintLabel, makeSpacer(), pctLabel, stopBtn])
            metaRow.orientation = .horizontal
            metaRow.alignment = .centerY
            metaRow.spacing = 6
            metaRow.translatesAutoresizingMaskIntoConstraints = false

            let track = NSView()
            track.wantsLayer = true
            track.layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.14).cgColor
            track.layer?.cornerRadius = 3.0
            track.translatesAutoresizingMaskIntoConstraints = false
            chatStageProgressBarTrack = track

            let fill = GradientFillView()
            fill.wantsLayer = true
            fill.layer?.cornerRadius = 3.0
            fill.layer?.masksToBounds = true
            fill.setColors([BubblePalette.accentPink.cgColor, BubblePalette.accentLav.cgColor])
            fill.translatesAutoresizingMaskIntoConstraints = false
            chatStageProgressBarFill = fill
            track.addSubview(fill)

            let fillWidthC = fill.widthAnchor.constraint(equalToConstant: max(10, (innerWidth * CGFloat(clamped)).rounded()))
            chatStageProgressBarWidthConstraint = fillWidthC
            NSLayoutConstraint.activate([
                track.heightAnchor.constraint(equalToConstant: 6.0),
                fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
                fill.topAnchor.constraint(equalTo: track.topAnchor),
                fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
                fillWidthC
            ])

            bodyViews.append(metaRow)
            bodyViews.append(track)

        case let .interrupted(spokenPrefix, unspokenSuffix, percent, newTranscript):
            // Warm Scheme B Bookmark Card showing truncated spoken vs folded unspoken text
            let bookmarkBox = NSView()
            bookmarkBox.wantsLayer = true
            bookmarkBox.layer?.backgroundColor = NSColor(srgbRed: 0.984, green: 0.443, blue: 0.522, alpha: 0.15).cgColor
            bookmarkBox.layer?.borderColor = NSColor(srgbRed: 0.984, green: 0.443, blue: 0.522, alpha: 0.44).cgColor
            bookmarkBox.layer?.borderWidth = 1.0
            bookmarkBox.layer?.cornerRadius = (14.0 * s).rounded()
            bookmarkBox.translatesAutoresizingMaskIntoConstraints = false

            let bmHeader = WrappingLabel(
                text: "🔖 已停下听你说 · 刚才未说完部分已折入回顾抽屉（已播 \(percent)%）",
                font: NSFont.systemFont(ofSize: 11.2 * s, weight: .semibold),
                color: BubblePalette.approvalSummary,
                maxWidth: innerWidth - 20
            )
            bmHeader.translatesAutoresizingMaskIntoConstraints = false

            let excerptPreview: String
            if !spokenPrefix.isEmpty {
                let shortSpoken = spokenPrefix.count > 26 ? String(spokenPrefix.prefix(26)) + "…" : spokenPrefix
                let shortUnspoken = unspokenSuffix.count > 26 ? String(unspokenSuffix.prefix(26)) + "…" : unspokenSuffix
                excerptPreview = "已说到：\(shortSpoken)" + (shortUnspoken.isEmpty ? "" : "  ｜未播：\(shortUnspoken)")
            } else {
                excerptPreview = "未说完内容已自动保存在回顾抽屉，可随时点击「接着说完」。"
            }

            let bmBody = WrappingLabel(
                text: excerptPreview,
                font: NSFont.systemFont(ofSize: 11.0 * s, weight: .regular),
                color: BubblePalette.textSub,
                maxWidth: innerWidth - 20
            )
            bmBody.translatesAutoresizingMaskIntoConstraints = false

            let openDrawerBtn = BubblePillButton(icon: nil, title: "打开回顾抽屉 →", scale: s)
            openDrawerBtn.setHighlightedState(true)
            openDrawerBtn.onClick = { [weak self] in
                self?.onOpenTranscriptDrawerRequested?()
            }

            let bmStack = NSStackView(views: [bmHeader, bmBody, openDrawerBtn])
            bmStack.orientation = .vertical
            bmStack.alignment = .leading
            bmStack.spacing = 5
            bmStack.translatesAutoresizingMaskIntoConstraints = false
            bookmarkBox.addSubview(bmStack)
            NSLayoutConstraint.activate([
                bmStack.leadingAnchor.constraint(equalTo: bookmarkBox.leadingAnchor, constant: 10),
                bmStack.trailingAnchor.constraint(equalTo: bookmarkBox.trailingAnchor, constant: -10),
                bmStack.topAnchor.constraint(equalTo: bookmarkBox.topAnchor, constant: 8),
                bmStack.bottomAnchor.constraint(equalTo: bookmarkBox.bottomAnchor, constant: -8)
            ])
            bodyViews.append(bookmarkBox)

            // Active emerald waveform + live transcript for the new interrupting utterance
            let wave = ListeningWaveformView(scale: s, tintColors: [
                BubblePalette.emeraldLight.cgColor,
                BubblePalette.emerald.cgColor,
                BubblePalette.skyBlue.cgColor
            ])
            wave.translatesAutoresizingMaskIntoConstraints = false
            wave.heightAnchor.constraint(equalToConstant: (22.0 * s).rounded()).isActive = true
            chatStageWaveformView = wave
            bodyViews.append(wave)

            let box = makeTranscriptInsetBox(
                text: newTranscript,
                placeholder: "正在聆听你的新插话…",
                maxWidth: innerWidth,
                scale: s
            )
            bodyViews.append(box)
            bodyViews.append(makeManualFallbackControlRow(scale: s, showSpaceWait: true))
        }

        let bodyStack = NSStackView(views: bodyViews)
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (8.0 * s).rounded()
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV)
        ])
        for v in bodyViews {
            v.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
        }

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    private func makeStageBannerBox(
        text: String,
        bgColor: NSColor,
        borderColor: NSColor,
        textColor: NSColor,
        maxWidth: CGFloat,
        scale s: CGFloat
    ) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = bgColor.cgColor
        box.layer?.borderColor = borderColor.cgColor
        box.layer?.borderWidth = 1.0
        box.layer?.cornerRadius = (10.0 * s).rounded()
        box.translatesAutoresizingMaskIntoConstraints = false

        let label = WrappingLabel(text: text, font: NSFont.systemFont(ofSize: 11.0 * s, weight: .semibold), color: textColor, maxWidth: max(80, maxWidth))
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -9),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6)
        ])
        return box
    }

    private func makeSpeakerRelockBannerBox(text: String, maxWidth: CGFloat, scale s: CGFloat) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(srgbRed: 0.220, green: 0.741, blue: 0.973, alpha: 0.16).cgColor
        box.layer?.borderColor = NSColor(srgbRed: 0.380, green: 0.820, blue: 1.0, alpha: 0.45).cgColor
        box.layer?.borderWidth = 1.0
        box.layer?.cornerRadius = (10.0 * s).rounded()
        box.translatesAutoresizingMaskIntoConstraints = false

        let label = WrappingLabel(
            text: "🎙️ \(text)",
            font: NSFont.systemFont(ofSize: 11.0 * s, weight: .medium),
            color: NSColor(srgbRed: 0.878, green: 0.961, blue: 1.0, alpha: 1.0),
            maxWidth: max(80, maxWidth - 88)
        )
        label.translatesAutoresizingMaskIntoConstraints = false

        let relockBtn = BubblePillButton(icon: nil, title: "重锁说话人", scale: s)
        relockBtn.setHighlightedState(true)
        relockBtn.toolTip = "点击重置当前首音说话人声纹锁定，下次开口自动重新锁定"
        relockBtn.onClick = { [weak self] in
            self?.onResetSpeakerLockRequested?()
        }

        let row = NSStackView(views: [label, makeSpacer(), relockBtn])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 9),
            row.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -9),
            row.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
            row.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6)
        ])
        return box
    }

    private func makeTranscriptInsetBox(text: String, placeholder: String, maxWidth: CGFloat, scale s: CGFloat) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = BubblePalette.insetDarkBg.cgColor
        box.layer?.borderColor = BubblePalette.insetBorder.cgColor
        box.layer?.borderWidth = 1.0
        box.layer?.cornerRadius = (12.0 * s).rounded()
        box.translatesAutoresizingMaskIntoConstraints = false

        let padH = (10.0 * s).rounded()
        let padV = (7.5 * s).rounded()
        let isEmpty = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let label = WrappingLabel(
            text: isEmpty ? placeholder : text,
            font: NSFont.systemFont(ofSize: (isEmpty ? 12.0 : 13.0) * s, weight: .regular),
            color: isEmpty ? BubblePalette.textMuted : BubblePalette.toastText,
            maxWidth: max(80, maxWidth - padH * 2)
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        chatStageTranscriptLabel = label

        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: padH),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -padH),
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: padV),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -padV)
        ])
        return box
    }

    private func makeManualFallbackControlRow(scale s: CGFloat, showSpaceWait: Bool) -> NSView {
        // Non-activating floating panels do not steal keyboard focus; label buttons as click actions
        // rather than misleading Enter/Space key hints that would type into the foreground app.
        let commitBtn = BubblePillButton(icon: nil, title: "✓ 说完了", scale: s)
        commitBtn.setHighlightedState(true)
        commitBtn.toolTip = "点击立即结束等待并发送当前语音内容"
        commitBtn.onClick = { [weak self] in
            self?.onManualCommitUtteranceRequested?()
        }

        var items: [NSView] = [commitBtn]
        if showSpaceWait {
            let waitBtn = BubblePillButton(icon: nil, title: "⏳ 继续说", scale: s)
            waitBtn.toolTip = "点击延长等待时间，防止停顿思考时被抢话"
            waitBtn.onClick = { [weak self] in
                self?.onManualExtendWaitRequested?()
            }
            items.append(waitBtn)
        }
        items.append(makeSpacer())

        let drawerBtn = BubblePillButton(icon: nil, title: "回顾抽屉", scale: s)
        drawerBtn.toolTip = "打开语音对话回顾抽屉"
        drawerBtn.onClick = { [weak self] in
            self?.onOpenTranscriptDrawerRequested?()
        }
        items.append(drawerBtn)

        let row = NSStackView(views: items)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.alphaValue = isHoveringBubble ? 1.0 : 0.88
        row.translatesAutoresizingMaskIntoConstraints = false
        chatStageFallbackControlsRow = row
        return row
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

        let bodyViews: [NSView]
        if let degReason = sttDegradedReason, !degReason.isEmpty {
            let degBanner = makeStageBannerBox(
                text: "⚠️ 本地精转降级：\(degReason)",
                bgColor: NSColor(srgbRed: 0.961, green: 0.620, blue: 0.043, alpha: 0.22),
                borderColor: NSColor(srgbRed: 0.992, green: 0.878, blue: 0.278, alpha: 0.52),
                textColor: NSColor(srgbRed: 1.0, green: 0.945, blue: 0.780, alpha: 1.0),
                maxWidth: max(80, cardWidth - padH * 2 - 20),
                scale: s
            )
            bodyViews = [headerRow, degBanner, waveform, transcriptBox]
        } else {
            bodyViews = [headerRow, waveform, transcriptBox]
        }

        let bodyStack = NSStackView(views: bodyViews)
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
        for v in bodyViews where v !== headerRow && v !== waveform && v !== transcriptBox {
            v.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
        }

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
            BubblePalette.accentGold.cgColor,
            BubblePalette.accentPink.cgColor,
            BubblePalette.accentLav.cgColor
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
