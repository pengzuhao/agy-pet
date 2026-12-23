import Foundation
import AppKit
import QuartzCore

@MainActor
extension BubblePanelController {
    // MARK: - Mode 5: AGY Live Quota Card (1s Live Reset Countdown)

    func showQuota(_ quota: QuotaData, isRefreshing: Bool = false, pinned: Bool = true) {
        guard !isListening, activeApproval == nil else { return }
        let wasShowingQuota = isShowingQuota
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        dismissTimer?.invalidate()
        dismissTimer = nil
        quotaHoverHideTimer?.invalidate()
        quotaHoverHideTimer = nil
        approvalCountdownTimer?.invalidate()
        approvalCountdownTimer = nil

        isShowingSystem = false
        isShowingQuota = true
        isQuotaPinned = pinned
        currentQuotaData = quota
        activeContent = .quota(quota, isRefreshing: isRefreshing)

        renderQuota(quota, isRefreshing: isRefreshing, animatePopIn: !wasShowingQuota)
        presentPanel()
        installQuotaOutsideClickMonitors()
        startQuotaCountdownTimer()
        onQuotaStateChanged?(true, pinned)

        if !pinned && !isHoveringQuotaTrigger && !isHoveringBubble {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    func updateQuotaIfShowing(_ quota: QuotaData, isRefreshing: Bool = false) {
        guard isShowingQuota, !isListening, activeApproval == nil else { return }
        currentQuotaData = quota
        activeContent = .quota(quota, isRefreshing: isRefreshing)
        renderQuota(quota, isRefreshing: isRefreshing, animatePopIn: false)
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func hideQuota() {
        guard isShowingQuota else { return }
        hidePanel()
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
        if !hovering && isShowingQuota && !isQuotaPinned && !isHoveringBubble && !isHoveringQuotaTrigger {
            scheduleQuotaHoverHideIfNeeded()
        }
    }

    private func toggleQuotaPin() {
        guard isShowingQuota else { return }
        isQuotaPinned.toggle()
        quotaPinButton?.setHighlightedState(isQuotaPinned)
        quotaPinButton?.setTitle(isQuotaPinned ? "📌 已固定" : "📌 固定")
        if isQuotaPinned {
            quotaHoverHideTimer?.invalidate()
            quotaHoverHideTimer = nil
        } else {
            scheduleQuotaHoverHideIfNeeded()
        }
        onQuotaStateChanged?(true, isQuotaPinned)
    }

    func renderQuota(_ quota: QuotaData, isRefreshing: Bool, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (436.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let innerWidth = cardWidth - padH * 2

        let card = GlassCardView(style: .normal, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        // Header
        let summaryText = quota.summary.isEmpty ? "未知" : quota.summary
        let badge = BubbleBadgeView(text: "✦ 实时额度 · \(summaryText)", style: .happy, scale: s)

        let refreshBtn = BubblePillButton(icon: "↻", title: "刷新", scale: s)
        refreshBtn.setSpinning(isRefreshing)
        refreshBtn.onClick = { [weak self, weak refreshBtn] in
            refreshBtn?.setSpinning(true)
            self?.onQuotaRefreshRequested?()
        }
        quotaRefreshButton = refreshBtn

        let pinBtn = BubblePillButton(icon: nil, title: isQuotaPinned ? "📌 已固定" : "📌 固定", scale: s)
        pinBtn.setHighlightedState(isQuotaPinned)
        pinBtn.toolTip = "固定/取消固定额度浮窗"
        pinBtn.onClick = { [weak self] in
            self?.toggleQuotaPin()
        }
        quotaPinButton = pinBtn

        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = "关闭"
        closeBtn.onClick = { [weak self] in
            self?.hidePanel()
        }

        let rightControls = NSStackView(views: [refreshBtn, pinBtn, closeBtn])
        rightControls.orientation = .horizontal
        rightControls.alignment = .centerY
        rightControls.spacing = 6
        rightControls.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSStackView(views: [badge, makeSpacer(), rightControls])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Items stack
        let listStack = NSStackView()
        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = (9.0 * s).rounded()
        listStack.translatesAutoresizingMaskIntoConstraints = false

        var bindings: [(item: QuotaItem, label: NSTextField)] = []
        let now = Date()

        if quota.items.isEmpty {
            let emptyLabel = WrappingLabel(
                text: "暂无详细配额条目",
                font: NSFont.systemFont(ofSize: 13.0 * s, weight: .regular),
                color: BubblePalette.textSub,
                maxWidth: innerWidth
            )
            listStack.addArrangedSubview(emptyLabel)
        } else {
            for item in quota.items {
                let pct = max(0, min(100, Int(item.percent.rounded())))
                let nameLabel = makeSingleLineLabel(item.label, font: NSFont.systemFont(ofSize: 12.0 * s, weight: .semibold), color: BubblePalette.textMain)
                nameLabel.lineBreakMode = .byTruncatingTail
                nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

                let resetStr = Self.formatLiveCountdown(for: item, pct: pct, now: now)
                let resetLabel = makeSingleLineLabel(resetStr, font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .regular), color: BubblePalette.textSub)
                resetLabel.alignment = .right
                resetLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                resetLabel.setContentHuggingPriority(.required, for: .horizontal)
                bindings.append((item: item, label: resetLabel))

                let pctLabel = makeSingleLineLabel("\(pct)%", font: NSFont.monospacedDigitSystemFont(ofSize: 11.5 * s, weight: .bold), color: Self.quotaPercentColor(for: pct))
                pctLabel.alignment = .right
                pctLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
                pctLabel.setContentHuggingPriority(.required, for: .horizontal)
                pctLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: (34.0 * s).rounded()).isActive = true

                let metaStack = NSStackView(views: [resetLabel, pctLabel])
                metaStack.orientation = .horizontal
                metaStack.alignment = .centerY
                metaStack.spacing = (8.0 * s).rounded()

                let topRow = NSStackView(views: [nameLabel, makeSpacer(), metaStack])
                topRow.orientation = .horizontal
                topRow.alignment = .centerY
                topRow.spacing = (8.0 * s).rounded()
                topRow.translatesAutoresizingMaskIntoConstraints = false

                let bar = GradientProgressBar(height: max(6.0, (7.0 * s).rounded()))
                bar.setProgress(CGFloat(pct) / 100.0, colors: Self.quotaBarColors(for: pct), animated: false)
                bar.translatesAutoresizingMaskIntoConstraints = false

                let itemStack = NSStackView(views: [topRow, bar])
                itemStack.orientation = .vertical
                itemStack.alignment = .leading
                itemStack.spacing = 4.0
                itemStack.translatesAutoresizingMaskIntoConstraints = false

                listStack.addArrangedSubview(itemStack)
                NSLayoutConstraint.activate([
                    itemStack.widthAnchor.constraint(equalTo: listStack.widthAnchor),
                    topRow.widthAnchor.constraint(equalTo: itemStack.widthAnchor),
                    bar.widthAnchor.constraint(equalTo: itemStack.widthAnchor)
                ])
            }
        }

        quotaCountdownBindings = bindings

        // Footer
        let updatedLabel = quota.updatedAt.isEmpty
            ? "刚刚"
            : quota.updatedAt.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "")
        let footLeft = makeSingleLineLabel("AGY Usage", font: NSFont.systemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footRight = makeSingleLineLabel("更新：\(updatedLabel)", font: NSFont.monospacedDigitSystemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footerRow = NSStackView(views: [footLeft, makeSpacer(), footRight])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = NSStackView(views: [headerRow, listStack, footerRow])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (9.0 * s).rounded()
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            listStack.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor)
        ])

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    private func startQuotaCountdownTimer() {
        quotaCountdownTimer?.invalidate()
        quotaCountdownTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.isShowingQuota, !self.quotaCountdownBindings.isEmpty else {
                    self?.quotaCountdownTimer?.invalidate()
                    self?.quotaCountdownTimer = nil
                    return
                }
                let now = Date()
                for binding in self.quotaCountdownBindings {
                    let pct = max(0, min(100, Int(binding.item.percent.rounded())))
                    let nextStr = Self.formatLiveCountdown(for: binding.item, pct: pct, now: now)
                    if binding.label.stringValue != nextStr {
                        binding.label.stringValue = nextStr
                    }
                }
            }
        }
    }

    private static func quotaBarColors(for pct: Int) -> [NSColor] {
        if pct >= 55 {
            return [BubblePalette.emeraldLight, BubblePalette.emerald]
        } else if pct >= 25 {
            return [BubblePalette.amber, BubblePalette.yellowBright]
        } else {
            return [BubblePalette.rose, BubblePalette.redBright]
        }
    }

    private static func quotaPercentColor(for pct: Int) -> NSColor {
        if pct >= 55 {
            return BubblePalette.emeraldLight
        } else if pct >= 25 {
            return BubblePalette.accentGold
        } else {
            return BubblePalette.roseLight
        }
    }

    private static func parseResetDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let d = isoFormatterWithFractional.date(from: raw) { return d }
        if let d = isoFormatterBasic.date(from: raw) { return d }
        return nil
    }

    private static func formatLiveCountdown(for item: QuotaItem, pct: Int, now: Date) -> String {
        if let target = parseResetDate(item.resetTimestamp) {
            let diffSec = Int(ceil(target.timeIntervalSince(now)))
            let remText: String
            if diffSec <= 0 {
                remText = "即将重置"
            } else if diffSec < 60 {
                remText = "\(diffSec)秒后重置"
            } else if diffSec < 3600 {
                let mins = diffSec / 60
                let secs = diffSec % 60
                remText = String(format: "%d分%02d秒后重置", mins, secs)
            } else if diffSec < 86400 {
                let hours = diffSec / 3600
                let mins = (diffSec % 3600) / 60
                if mins > 0 {
                    remText = "\(hours)小时\(mins)分后重置"
                } else {
                    remText = "\(hours)小时后重置"
                }
            } else {
                let days = diffSec / 86400
                let hours = (diffSec % 86400) / 3600
                remText = hours > 0 ? "\(days)天\(hours)小时后重置" : "\(days)天后重置"
            }
            if let resetAt = item.resetAt, !resetAt.isEmpty {
                return "\(remText) (\(resetAt))"
            }
            return remText
        }

        if let fallbackIn = item.resetIn, !fallbackIn.isEmpty {
            if fallbackIn == "满额未消耗" { return "满额未消耗" }
            if let resetAt = item.resetAt, !resetAt.isEmpty {
                return "\(fallbackIn)重置 (\(resetAt))"
            }
            return "\(fallbackIn)重置"
        }
        if let resetAt = item.resetAt, !resetAt.isEmpty {
            return "重置 \(resetAt)"
        }
        return pct >= 100 ? "满额未消耗" : ""
    }

    // MARK: - Mode 6: Live System Health Monitor Card

    func showSystemMonitor(_ metrics: SystemMetrics, isRefreshing: Bool = false) {
        guard !isListening, activeApproval == nil else { return }
        let wasShowingSystem = isShowingSystem
        bubbleStack.removeAll()
        renderedBubbleIDs.removeAll()
        clearQuotaState()
        stopModeTimers()
        dismissTimer?.invalidate()
        dismissTimer = nil

        isShowingSystem = true
        activeContent = .systemMonitor(metrics, isRefreshing: isRefreshing)
        renderSystemMonitor(metrics, isRefreshing: isRefreshing, animatePopIn: !wasShowingSystem)
        presentPanel()
        installQuotaOutsideClickMonitors()
    }

    func updateSystemMonitorIfShowing(_ metrics: SystemMetrics, isRefreshing: Bool = false) {
        guard isShowingSystem, !isListening, activeApproval == nil else { return }
        activeContent = .systemMonitor(metrics, isRefreshing: isRefreshing)
        renderSystemMonitor(metrics, isRefreshing: isRefreshing, animatePopIn: false)
        if isVisible && !isSuppressed {
            reposition()
        }
    }

    func renderSystemMonitor(_ m: SystemMetrics, isRefreshing: Bool, animatePopIn: Bool) {
        clearLiveRefs()
        let s = CGFloat(bubbleScale)
        let cardWidth = (344.0 * s).rounded()
        let padH = (14.0 * s).rounded()
        let padV = (12.0 * s).rounded()
        let closeSize = (20.0 * s).rounded()
        let innerWidth = cardWidth - padH * 2

        let card = GlassCardView(style: .normal, cornerRadius: (18.0 * s).rounded())
        card.translatesAutoresizingMaskIntoConstraints = false
        card.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true

        let sceneNames: [String: String] = [
            "coding_focus": "专注写代码",
            "coding": "写代码",
            "music": "听音乐",
            "video_chill": "看视频放松",
            "video": "看视频",
            "meeting": "开会静音",
            "browser": "浏览网页",
            "chat": "沟通聊天",
            "idle": "桌面空闲"
        ]
        let sceneText = sceneNames[m.activeScene] ?? "日常使用"

        // Header
        let badge = BubbleBadgeView(text: "💻 电脑实时状态 · \(sceneText)", style: .happy, scale: s)
        let refreshBtn = BubblePillButton(icon: "↻", title: "刷新", scale: s)
        refreshBtn.setSpinning(isRefreshing)
        refreshBtn.onClick = { [weak self, weak refreshBtn] in
            refreshBtn?.setSpinning(true)
            self?.onSystemRefreshRequested?()
            self?.onSystemMonitorRefreshRequested?()
        }
        systemRefreshButton = refreshBtn

        let closeBtn = BubbleIconButton(symbol: "×", diameter: closeSize, fontSize: max(11, 12.5 * s))
        closeBtn.toolTip = "关闭"
        closeBtn.onClick = { [weak self] in
            self?.onSystemMonitorCloseRequested?()
            self?.hidePanel()
        }

        let rightControls = NSStackView(views: [refreshBtn, closeBtn])
        rightControls.orientation = .horizontal
        rightControls.alignment = .centerY
        rightControls.spacing = 6

        let headerRow = NSStackView(views: [badge, makeSpacer(), rightControls])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // Status chips
        var chipViews: [NSView] = []
        let thermalWarn = (m.thermalState == "serious" || m.thermalState == "critical")
        let thermalText = m.thermalLabel.isEmpty ? "正常" : m.thermalLabel
        chipViews.append(BubbleChipView(text: "🌡️ \(thermalText)", style: thermalWarn ? .warn : .normal, scale: s))

        if m.hasBattery {
            let bat = max(0, min(100, m.batteryPercent))
            let batWarn = !m.isPluggedIn && bat <= 20
            let batIcon = m.isCharging ? "⚡" : (batWarn ? "🪫" : "🔋")
            let batStyle: BubbleChipView.Style = batWarn ? .warn : (m.isCharging ? .good : .normal)
            chipViews.append(BubbleChipView(text: "\(batIcon) \(bat)%\(m.isCharging ? " 充电中" : "")", style: batStyle, scale: s))
        }

        let netText = !m.isOnline ? "📡 离线" : (m.networkType == "wired" ? "🔌 有线在线" : "📶 Wi-Fi 在线")
        chipViews.append(BubbleChipView(text: netText, style: m.isOnline ? .good : .warn, scale: s))

        if m.inMeeting {
            chipViews.append(BubbleChipView(text: "🤫 开会静音中", style: .meeting, scale: s))
        } else if m.headphonesConnected {
            let outName = m.audioOutputName.isEmpty ? "蓝牙耳机" : m.audioOutputName
            chipViews.append(BubbleChipView(text: "🎧 \(outName)", style: .good, scale: s))
        } else if m.audioPlaying {
            chipViews.append(BubbleChipView(text: "🎵 音频播放中", style: .normal, scale: s))
        }

        let chipsWrap = ChipWrapView(chips: chipViews, maxWidth: innerWidth, hSpacing: 5, vSpacing: 5)
        chipsWrap.translatesAutoresizingMaskIntoConstraints = false

        // CPU & Memory metrics
        let cpu = max(0, min(100, m.cpuPercent))
        let mem = max(0, min(100, m.memoryPercent))
        let cpuColors: [NSColor] = cpu >= 80
            ? [BubblePalette.rose, BubblePalette.redBright]
            : (cpu >= 55 ? [BubblePalette.amber, BubblePalette.yellowBright] : [BubblePalette.accentLav, BubblePalette.accentPink])
        let memColors: [NSColor] = mem >= 85
            ? [BubblePalette.rose, BubblePalette.redBright]
            : (mem >= 70 ? [BubblePalette.amber, BubblePalette.yellowBright] : [BubblePalette.skyBlue, BubblePalette.accentLav])

        let cpuRow = makeMetricBarBlock(title: "CPU 负载", extraMeta: nil, percent: cpu, colors: cpuColors, scale: s)
        let swapText = m.swapUsedMB >= 256 ? String(format: "Swap %.1fG", Double(m.swapUsedMB) / 1024.0) : nil
        let memRow = makeMetricBarBlock(title: "内存压力", extraMeta: swapText, percent: mem, colors: memColors, scale: s)

        // Divider + Top 3 processes
        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.16).cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1.0).isActive = true

        let procTitle = makeSingleLineLabel("🔥 资源占用 Top 3 进程", font: NSFont.systemFont(ofSize: 11.0 * s, weight: .semibold), color: BubblePalette.textSub)
        let procList = NSStackView()
        procList.orientation = .vertical
        procList.alignment = .leading
        procList.spacing = 4.0
        procList.translatesAutoresizingMaskIntoConstraints = false

        if m.topProcesses.isEmpty {
            let emptyRow = makeProcessRow(name: "正在采样 Top 进程…", metricsText: nil, scale: s)
            procList.addArrangedSubview(emptyRow)
            emptyRow.widthAnchor.constraint(equalTo: procList.widthAnchor).isActive = true
        } else {
            for proc in m.topProcesses.prefix(3) {
                let metricStr = String(format: "CPU %.1f%%   MEM %.1f%%", proc.cpuPercent, proc.memPercent)
                let row = makeProcessRow(name: proc.name, metricsText: metricStr, scale: s)
                procList.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: procList.widthAnchor).isActive = true
            }
        }

        // Footer
        let updatedText = m.updatedAt.isEmpty ? "刚刚" : m.updatedAt
        let footLeft = makeSingleLineLabel("连续专注 \(max(0, m.activeMinutes))m · \(max(1, m.displayCount)) 屏", font: NSFont.monospacedDigitSystemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footRight = makeSingleLineLabel("更新：\(updatedText)", font: NSFont.monospacedDigitSystemFont(ofSize: 10.5 * s, weight: .regular), color: BubblePalette.textMuted)
        let footerRow = NSStackView(views: [footLeft, makeSpacer(), footRight])
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.translatesAutoresizingMaskIntoConstraints = false

        let bodyStack = NSStackView(views: [headerRow, chipsWrap, cpuRow, memRow, divider, procTitle, procList, footerRow])
        bodyStack.orientation = .vertical
        bodyStack.alignment = .leading
        bodyStack.spacing = (8.0 * s).rounded()
        bodyStack.setCustomSpacing(5.0, after: procTitle)
        bodyStack.translatesAutoresizingMaskIntoConstraints = false

        card.bodyView.addSubview(bodyStack)
        NSLayoutConstraint.activate([
            bodyStack.leadingAnchor.constraint(equalTo: card.bodyView.leadingAnchor, constant: padH),
            bodyStack.trailingAnchor.constraint(equalTo: card.bodyView.trailingAnchor, constant: -padH),
            bodyStack.topAnchor.constraint(equalTo: card.bodyView.topAnchor, constant: padV),
            bodyStack.bottomAnchor.constraint(equalTo: card.bodyView.bottomAnchor, constant: -padV),

            headerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            chipsWrap.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            cpuRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            memRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            procList.widthAnchor.constraint(equalTo: bodyStack.widthAnchor),
            footerRow.widthAnchor.constraint(equalTo: bodyStack.widthAnchor)
        ])

        rootView.setContentView(card, tailEnabled: true, tailAnchorCards: [card])
        updateDesiredSizeFromLayout()
        if animatePopIn {
            card.playPopIn()
        }
    }

    private func makeMetricBarBlock(title: String, extraMeta: String?, percent: Int, colors: [NSColor], scale s: CGFloat) -> NSStackView {
        let titleLabel = makeSingleLineLabel(title, font: NSFont.systemFont(ofSize: 12.0 * s, weight: .semibold), color: BubblePalette.textMain)
        let pctLabel = makeSingleLineLabel("\(percent)%", font: NSFont.monospacedDigitSystemFont(ofSize: 11.5 * s, weight: .bold), color: BubblePalette.accentGold)
        pctLabel.alignment = .right

        var rightViews: [NSView] = []
        if let extra = extraMeta, !extra.isEmpty {
            let extraLabel = makeSingleLineLabel(extra, font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .regular), color: BubblePalette.textSub)
            rightViews.append(extraLabel)
        }
        rightViews.append(pctLabel)

        let metaStack = NSStackView(views: rightViews)
        metaStack.orientation = .horizontal
        metaStack.alignment = .centerY
        metaStack.spacing = 8

        let topRow = NSStackView(views: [titleLabel, makeSpacer(), metaStack])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let bar = GradientProgressBar(height: max(6.0, (7.0 * s).rounded()))
        bar.setProgress(CGFloat(percent) / 100.0, colors: colors, animated: false)
        bar.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [topRow, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4.0
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            topRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        return stack
    }

    private func makeProcessRow(name: String, metricsText: String?, scale s: CGFloat) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = BubblePalette.procRowBg.cgColor
        container.layer?.cornerRadius = 8.0
        container.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = makeSingleLineLabel(name, font: NSFont.systemFont(ofSize: 11.5 * s, weight: .semibold), color: BubblePalette.textMain)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var rowViews: [NSView] = [nameLabel, makeSpacer()]
        if let metricsText = metricsText {
            let mLabel = makeSingleLineLabel(metricsText, font: NSFont.monospacedDigitSystemFont(ofSize: 11.0 * s, weight: .medium), color: BubblePalette.accentGold)
            mLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            mLabel.setContentHuggingPriority(.required, for: .horizontal)
            rowViews.append(mLabel)
        }

        let row = NSStackView(views: rowViews)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            row.topAnchor.constraint(equalTo: container.topAnchor, constant: 4.5),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4.5)
        ])
        return container
    }

    func makeSingleLineLabel(_ text: String, font: NSFont, color: NSColor) -> NSTextField {
        let tf = NSTextField(labelWithString: text)
        tf.font = font
        tf.textColor = color
        tf.drawsBackground = false
        tf.isBezeled = false
        tf.isEditable = false
        tf.isSelectable = false
        tf.usesSingleLineMode = true
        tf.translatesAutoresizingMaskIntoConstraints = false
        return tf
    }

    func makeSpacer() -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        spacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return spacer
    }

}

// MARK: - Interactive Native Buttons

final class BubbleIconButton: NSView {
    var onClick: (() -> Void)?

    private let diameter: CGFloat
    private let lightTheme: Bool
    private let label: NSTextField
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(symbol: String, diameter: CGFloat, fontSize: CGFloat, lightTheme: Bool = false) {
        self.diameter = diameter
        self.lightTheme = lightTheme
        self.label = NSTextField(labelWithString: symbol)
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))

        wantsLayer = true
        layer?.cornerRadius = diameter / 2.0
        translatesAutoresizingMaskIntoConstraints = false

        label.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        label.alignment = .center
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -0.5)
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func updateAppearance() {
        let activeAlpha: CGFloat = isPressed ? 0.65 : 0.48
        if lightTheme {
            layer?.backgroundColor = isHovered
                ? NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: isPressed ? 0.92 : 0.78).cgColor
                : NSColor(srgbRed: 0.455, green: 0.255, blue: 0.690, alpha: 0.10).cgColor
            label.textColor = isHovered
                ? NSColor.white
                : NSColor(srgbRed: 0.345, green: 0.196, blue: 0.502, alpha: 0.68)
        } else {
            layer?.backgroundColor = isHovered
                ? NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: activeAlpha).cgColor
                : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.09).cgColor
            label.textColor = isHovered
                ? NSColor.white
                : NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.74)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        let loc = convert(event.locationInWindow, from: nil)
        if wasPressed && bounds.contains(loc) {
            onClick?()
        }
    }
}

final class SpinIconView: NSView {
    private let glyphLayer = CATextLayer()
    private let side: CGFloat

    init(symbol: String, fontSize: CGFloat) {
        self.side = ceil(fontSize + 4)
        super.init(frame: NSRect(x: 0, y: 0, width: side, height: side))
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        glyphLayer.string = symbol
        glyphLayer.font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)
        glyphLayer.fontSize = fontSize
        glyphLayer.foregroundColor = NSColor(srgbRed: 0.953, green: 0.910, blue: 1.0, alpha: 1.0).cgColor
        glyphLayer.alignmentMode = .center
        glyphLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        glyphLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer?.addSublayer(glyphLayer)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: side),
            heightAnchor.constraint(equalToConstant: side)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glyphLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        glyphLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    func setSpinning(_ spinning: Bool) {
        if spinning {
            guard glyphLayer.animation(forKey: "spin360") == nil else { return }
            let anim = CABasicAnimation(keyPath: "transform.rotation.z")
            anim.fromValue = 0.0
            anim.toValue = -Double.pi * 2.0
            anim.duration = 0.8
            anim.repeatCount = .infinity
            glyphLayer.add(anim, forKey: "spin360")
        } else {
            glyphLayer.removeAnimation(forKey: "spin360")
        }
    }
}

final class BubblePillButton: NSView {
    var onClick: (() -> Void)?

    private let spinIconView: SpinIconView?
    private let titleLabel: NSTextField
    private var trackingArea: NSTrackingArea?
    private var isHovered = false { didSet { updateAppearance() } }
    private var isPressed = false { didSet { updateAppearance() } }
    private var isHighlightedState = false { didSet { updateAppearance() } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(icon: String?, title: String, scale s: CGFloat) {
        if let icon = icon {
            self.spinIconView = SpinIconView(symbol: icon, fontSize: 11.0 * s)
        } else {
            self.spinIconView = nil
        }

        let tl = NSTextField(labelWithString: title)
        tl.font = NSFont.systemFont(ofSize: 11.0 * s, weight: .semibold)
        tl.textColor = NSColor(srgbRed: 0.953, green: 0.910, blue: 1.0, alpha: 1.0)
        tl.drawsBackground = false
        tl.isBezeled = false
        tl.isEditable = false
        tl.isSelectable = false
        tl.translatesAutoresizingMaskIntoConstraints = false
        self.titleLabel = tl

        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        var arranged: [NSView] = []
        if let iv = spinIconView { arranged.append(iv) }
        arranged.append(titleLabel)

        let stack = NSStackView(views: arranged)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ text: String) {
        titleLabel.stringValue = text
    }

    func setHighlightedState(_ highlighted: Bool) {
        isHighlightedState = highlighted
    }

    func setSpinning(_ spinning: Bool) {
        spinIconView?.setSpinning(spinning)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }

    private func updateAppearance() {
        let pressBoost: CGFloat = isPressed ? 0.12 : 0.0
        if isHighlightedState {
            layer?.backgroundColor = NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: (isHovered ? 0.38 : 0.28) + pressBoost).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.976, green: 0.659, blue: 0.831, alpha: 0.55).cgColor
        } else {
            layer?.backgroundColor = NSColor(srgbRed: 0.769, green: 0.710, blue: 0.992, alpha: (isHovered ? 0.34 : 0.18) + pressBoost).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.28).cgColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isPressed = false
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        let wasPressed = isPressed
        isPressed = false
        let loc = convert(event.locationInWindow, from: nil)
        if wasPressed && bounds.contains(loc) {
            onClick?()
        }
    }
}

// MARK: - Badge, Status Chip & Flow Wrap View

final class BubbleBadgeView: NSView {
    enum Style { case happy, worried, dispatch, report }

    init(text: String, style: Style, scale s: CGFloat, pulsingDotColor: NSColor? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        let textColor: NSColor
        switch style {
        case .happy:
            layer?.backgroundColor = NSColor(srgbRed: 0.957, green: 0.447, blue: 0.714, alpha: 0.22).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.976, green: 0.659, blue: 0.831, alpha: 0.42).cgColor
            textColor = NSColor(srgbRed: 0.988, green: 0.906, blue: 0.953, alpha: 1.0)
        case .worried:
            layer?.backgroundColor = NSColor(srgbRed: 0.984, green: 0.749, blue: 0.141, alpha: 0.22).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.992, green: 0.878, blue: 0.278, alpha: 0.42).cgColor
            textColor = NSColor(srgbRed: 0.996, green: 0.953, blue: 0.780, alpha: 1.0)
        case .dispatch:
            layer?.backgroundColor = NSColor(srgbRed: 0.925, green: 0.282, blue: 0.600, alpha: 0.34).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.976, green: 0.659, blue: 0.831, alpha: 0.52).cgColor
            textColor = NSColor(srgbRed: 1.0, green: 0.945, blue: 0.949, alpha: 1.0)
        case .report:
            layer?.backgroundColor = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 0.22).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 0.46).cgColor
            textColor = NSColor(srgbRed: 0.820, green: 0.988, blue: 0.910, alpha: 1.0)
        }

        var items: [NSView] = []
        if let dotColor = pulsingDotColor {
            items.append(PulsingDotView(color: dotColor, diameter: max(7, (8.0 * s).rounded())))
        }

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11.0 * s, weight: .semibold)
        label.textColor = textColor
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        items.append(label)

        let stack = NSStackView(views: items)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }
}

final class PulsingDotView: NSView {
    private let dotLayer = CALayer()
    private let haloLayer = CALayer()
    private let diameter: CGFloat

    init(color: NSColor, diameter: CGFloat) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        haloLayer.backgroundColor = color.withAlphaComponent(0.55).cgColor
        haloLayer.cornerRadius = diameter / 2.0
        haloLayer.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        layer?.addSublayer(haloLayer)

        dotLayer.backgroundColor = color.cgColor
        dotLayer.cornerRadius = diameter / 2.0
        dotLayer.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        layer?.addSublayer(dotLayer)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 1.0
        scaleAnim.toValue = 2.1
        let fadeAnim = CABasicAnimation(keyPath: "opacity")
        fadeAnim.fromValue = 0.75
        fadeAnim.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scaleAnim, fadeAnim]
        group.duration = 1.15
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        haloLayer.add(group, forKey: "pulse")

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

final class BubbleChipView: NSView {
    enum Style { case normal, warn, good, meeting }

    init(text: String, style: Style, scale s: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1.0
        translatesAutoresizingMaskIntoConstraints = false

        let textColor: NSColor
        switch style {
        case .normal:
            layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.09).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.914, green: 0.835, blue: 1.0, alpha: 0.22).cgColor
            textColor = NSColor(srgbRed: 0.953, green: 0.910, blue: 1.0, alpha: 1.0)
        case .warn:
            layer?.backgroundColor = NSColor(srgbRed: 0.976, green: 0.451, blue: 0.086, alpha: 0.24).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.984, green: 0.573, blue: 0.235, alpha: 0.50).cgColor
            textColor = NSColor(srgbRed: 1.0, green: 0.929, blue: 0.835, alpha: 1.0)
        case .good:
            layer?.backgroundColor = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 0.22).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.204, green: 0.827, blue: 0.600, alpha: 0.45).cgColor
            textColor = NSColor(srgbRed: 0.820, green: 0.980, blue: 0.898, alpha: 1.0)
        case .meeting:
            layer?.backgroundColor = NSColor(srgbRed: 0.388, green: 0.400, blue: 0.945, alpha: 0.26).cgColor
            layer?.borderColor = NSColor(srgbRed: 0.506, green: 0.549, blue: 0.973, alpha: 0.50).cgColor
            textColor = NSColor(srgbRed: 0.878, green: 0.906, blue: 1.0, alpha: 1.0)
        }

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 10.5 * s, weight: .semibold)
        label.textColor = textColor
        label.drawsBackground = false
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
    }
}

final class ChipWrapView: NSView {
    private let chips: [NSView]
    private let maxWidth: CGFloat
    private let hSpacing: CGFloat
    private let vSpacing: CGFloat
    private var computedHeight: CGFloat = 20

    override var isFlipped: Bool { true }

    init(chips: [NSView], maxWidth: CGFloat, hSpacing: CGFloat, vSpacing: CGFloat) {
        self.chips = chips
        self.maxWidth = max(80, maxWidth)
        self.hSpacing = hSpacing
        self.vSpacing = vSpacing
        super.init(frame: .zero)
        for chip in chips {
            chip.translatesAutoresizingMaskIntoConstraints = true
            addSubview(chip)
        }
        positionChips()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func positionChips() {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0

        for chip in chips {
            chip.layoutSubtreeIfNeeded()
            let size = chip.fittingSize
            let w = min(maxWidth, ceil(size.width))
            let h = ceil(size.height)
            if x > 0 && x + w > maxWidth {
                x = 0
                y += rowHeight + vSpacing
                rowHeight = 0
            }
            chip.frame = NSRect(x: x, y: y, width: w, height: h)
            x += w + hSpacing
            rowHeight = max(rowHeight, h)
        }
        computedHeight = max(1, y + rowHeight)
    }

    override func layout() {
        super.layout()
        positionChips()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: maxWidth, height: computedHeight)
    }
}

// MARK: - Animated Gradient Progress Bar

final class GradientProgressBar: NSView {
    private let barHeight: CGFloat
    private let fillLayer = CAGradientLayer()
    private var progress: CGFloat = 0

    init(height: CGFloat) {
        self.barHeight = height
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.12).cgColor
        layer?.cornerRadius = height / 2.0
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        fillLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        fillLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        fillLayer.cornerRadius = height / 2.0
        layer?.addSublayer(fillLayer)

        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setProgress(_ value: CGFloat, colors: [NSColor], animated: Bool) {
        progress = max(0.0, min(1.0, value))
        fillLayer.colors = colors.map(\.cgColor)
        updateFillFrame(animated: animated)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2.0
        fillLayer.cornerRadius = bounds.height / 2.0
        updateFillFrame(animated: false)
    }

    private func updateFillFrame(animated: Bool) {
        let targetW = bounds.width * progress
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        if animated {
            CATransaction.setAnimationDuration(0.22)
        }
        fillLayer.frame = CGRect(x: 0, y: 0, width: targetW, height: bounds.height)
        CATransaction.commit()
    }
}

