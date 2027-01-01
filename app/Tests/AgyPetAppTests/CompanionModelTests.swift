import XCTest
@testable import AgyPetApp

final class CompanionModelTests: XCTestCase {

    // MARK: - 1. Default Built-In Pack & Realtime Provider Defaults

    func testAppConfigDefaultsToGeminiChanAndUnconfiguredRealtimeProvider() throws {
        let cfg = AppConfig.default
        XCTAssertEqual(cfg.packId, "gemini-chan")
        XCTAssertEqual(cfg.personaId, "tsundere_cat")
        XCTAssertEqual(cfg.voiceId, "neko_sweet")
        XCTAssertEqual(cfg.realtimeVoiceProvider, "none")
        XCTAssertEqual(cfg.resolvedRealtimeProvider, .none)
        XCTAssertFalse(cfg.resolvedRealtimeProvider.isConfigured)
        XCTAssertEqual(PackInfo.fallback.id, "gemini-chan")
        XCTAssertEqual(PackInfo.fallback.name, "Gemini 大小姐 · 星穹 3D")
        XCTAssertEqual(PackInfo.fallback.recommendedPersonaId, "tsundere_cat")
        XCTAssertEqual(PackInfo.fallback.recommendedVoiceId, "neko_sweet")
    }

    // MARK: - 2. AppConfig Backward-Compatible Decoding & Encoding

    func testAppConfigDecodesMissingCompanionModelAsEmptyDefault() throws {
        let legacyJSON = #"{"packId":"gemini-chan","companionEnabled":true}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(cfg.companionModel, "")
        XCTAssertTrue(cfg.companionEnabled)
        XCTAssertEqual(cfg.realtimeVoiceProvider, "none")
    }

    func testAppConfigDecodesNullCompanionModelAsEmptyDefault() throws {
        let json = #"{"packId":"gemini-chan","companionModel":null,"realtimeVoiceProvider":null}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.companionModel, "")
        XCTAssertEqual(cfg.realtimeVoiceProvider, "none")
    }

    func testAppConfigDecodesExplicitCompanionModelAndRealtimeProvider() throws {
        let json = #"{"packId":"gemini-chan","companionModel":"  gemini-2.5-flash  ","realtimeVoiceProvider":"gemini_live"}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.companionModel, "gemini-2.5-flash")
        XCTAssertEqual(cfg.realtimeVoiceProvider, "gemini_live")
        XCTAssertEqual(cfg.resolvedRealtimeProvider, .geminiLive)
        XCTAssertTrue(cfg.resolvedRealtimeProvider.isConfigured)

        let encoded = try JSONBridge.encoder.encode(cfg)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["companionModel"] as? String, "gemini-2.5-flash")
        XCTAssertEqual(obj["realtimeVoiceProvider"] as? String, "gemini_live")
    }

    func testAppConfigIgnoresLegacyDeletedFieldsGracefully() throws {
        let legacyJSON = """
        {
          "packId": "gemini-chan",
          "speakerLockEnabled": true,
          "jealousyEnabled": true,
          "systemMonitorEnabled": true,
          "approvalEnabled": true,
          "companionProfileEnabled": true
        }
        """
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(cfg.packId, "gemini-chan")
        XCTAssertEqual(cfg.realtimeVoiceProvider, "none")
    }

    // MARK: - 3. CompanionModelsResponse & CompanionModelOption Decoding

    func testCompanionModelsResponseDecodesFullContractPayload() throws {
        let payload = """
        {
          "ok": true,
          "currentModel": "",
          "effectiveModel": "gemini-helium-low",
          "source": "cli",
          "models": [
            {"id": "", "label": "自动最快（推荐 · Gemini Helium Low）", "recommended": true},
            {"id": "gemini-helium-low", "label": "Gemini Helium (Low)"},
            {"id": "claude-sonnet-4-5", "label": "Claude Sonnet 4.5", "recommended": false}
          ]
        }
        """
        let resp = try JSONBridge.decoder.decode(CompanionModelsResponse.self, from: Data(payload.utf8))
        XCTAssertTrue(resp.ok)
        XCTAssertEqual(resp.currentModel, "")
        XCTAssertEqual(resp.effectiveModel, "gemini-helium-low")
        XCTAssertEqual(resp.source, "cli")
        XCTAssertEqual(resp.models.count, 3)
        XCTAssertTrue(resp.models[0].recommended)
    }

    func testBuiltInCompanionModelDefaultsIncludeAutoAndFastFallback() {
        XCTAssertTrue(CompanionModelOption.defaults.contains(where: { $0.id == "" && $0.recommended }))
        XCTAssertTrue(CompanionModelOption.defaults.contains(where: { $0.id == CompanionModelOption.defaultEffectiveModel }))
    }

    // MARK: - 4. Reserved Realtime Voice Session Hook

    @MainActor
    func testUnconfiguredRealtimeVoiceSessionReturnsStructuredNotConfigured() async throws {
        let session = UnconfiguredRealtimeVoiceSession()
        XCTAssertEqual(session.provider, .none)
        XCTAssertEqual(session.state, .idle)

        let resp = await session.start()
        XCTAssertFalse(resp.ok)
        XCTAssertEqual(resp.status, "not_configured")
        XCTAssertEqual(resp.provider, "none")
        XCTAssertFalse(resp.message.isEmpty)
        if case let .unavailable(reason) = session.state {
            XCTAssertEqual(reason, resp.message)
        } else {
            XCTFail("Expected .unavailable state after starting unconfigured realtime session")
        }

        await session.stop()
        XCTAssertEqual(session.state, .idle)
    }

    func testRealtimeVoiceSessionResponseDecoding() throws {
        let payload = """
        {
          "ok": false,
          "status": "not_configured",
          "provider": "none",
          "message": "尚未接入实时语音模型，当前请使用按键问答或语音派活"
        }
        """
        let resp = try JSONBridge.decoder.decode(RealtimeVoiceSessionResponse.self, from: Data(payload.utf8))
        XCTAssertFalse(resp.ok)
        XCTAssertEqual(resp.status, "not_configured")
        XCTAssertEqual(resp.provider, "none")
        XCTAssertEqual(resp.message, "尚未接入实时语音模型，当前请使用按键问答或语音派活")
    }

    // MARK: - 5. Menu Consolidation, Realtime UI Gating & Edge-Dock Report Muting

    @MainActor
    func testStatusBarVoiceSubmenuHidesUnconfiguredRealtimeAndUsesUnifiedBranding() {
        let controller = StatusBarController()
        controller.currentConfig = .default

        let menu = controller.buildContextMenu()
        let topTitles = menu.items.map(\.title)
        XCTAssertTrue(topTitles.contains("语音"))
        XCTAssertFalse(topTitles.contains("按住语音问答"))
        XCTAssertFalse(topTitles.contains("语音直发任务"))
        XCTAssertTrue(topTitles.contains("重启 AGY Pet"))
        XCTAssertTrue(topTitles.contains("退出 AGY Pet"))
        XCTAssertFalse(topTitles.contains(where: { $0.contains("AGY-Pet") }))

        let voiceSubmenu = menu.items.first(where: { $0.title == "语音" })?.submenu
        XCTAssertNotNil(voiceSubmenu)
        let voiceTitles = voiceSubmenu?.items.map(\.title) ?? []
        XCTAssertTrue(voiceTitles.contains("按住语音问答"))
        XCTAssertTrue(voiceTitles.contains("语音直发任务"))
        XCTAssertFalse(voiceTitles.contains(where: { $0.contains("实时语音") }))

        var configured = AppConfig.default
        configured.realtimeVoiceProvider = "gemini_live"
        controller.currentConfig = configured
        let configuredMenu = controller.buildContextMenu()
        let configuredVoiceTitles = configuredMenu.items.first(where: { $0.title == "语音" })?.submenu?.items.map(\.title) ?? []
        XCTAssertTrue(configuredVoiceTitles.contains("实时语音（Gemini Live API）"))
    }

    @MainActor
    func testHotkeyManagerSkipsRealtimeShortcutWhenUnconfigured() {
        let manager = HotkeyManager()
        defer { manager.unregister() }

        manager.register(realtimeVoiceConfigured: false)
        XCTAssertFalse(manager.realtimeVoiceConfigured)
        XCTAssertFalse(manager.registrationStatuses.contains(where: { $0.id == "realtime_voice" }))
        XCTAssertTrue(manager.registrationStatuses.contains(where: { $0.id == "voice_auto" }))
        XCTAssertTrue(manager.registrationStatuses.contains(where: { $0.id == "voice_dispatch" }))

        manager.setRealtimeVoiceConfigured(true)
        XCTAssertTrue(manager.realtimeVoiceConfigured)
        XCTAssertTrue(manager.registrationStatuses.contains(where: { $0.id == "realtime_voice" }))
    }

    @MainActor
    func testEdgeDockKeepsReportSpeechBubbleMuted() {
        let bubble = BubblePanelController()
        bubble.setEdgeDockedSpeechMuted(true)
        bubble.pushBubble(BubblePayload(
            text: "构建与测试全部通过",
            emotion: "happy",
            ttlMs: 4000,
            kind: "report"
        ))
        XCTAssertFalse(bubble.isVisible)
        XCTAssertTrue(bubble.bubbleStack.isEmpty)
    }

    func testTaskReportErrorClassificationDoesNotTriggerOnSuccessKeywords() {
        XCTAssertFalse(BubblePanelController.isErrorTaskReport(emotion: "shy", kind: "report"))
        XCTAssertFalse(BubblePanelController.isErrorTaskReport(emotion: "happy", kind: "report"))
        XCTAssertFalse(BubblePanelController.isErrorTaskReport(emotion: "neutral", kind: "report"))

        XCTAssertTrue(BubblePanelController.isErrorTaskReport(emotion: "worried", kind: "report"))
        XCTAssertTrue(BubblePanelController.isErrorTaskReport(emotion: " Worried ", kind: "report"))
        XCTAssertTrue(BubblePanelController.isErrorTaskReport(emotion: "neutral", kind: "error"))
        XCTAssertTrue(BubblePanelController.isErrorTaskReport(emotion: "happy", kind: "report_error"))
    }

    func testBubblePayloadAndAudioPlayEventDecodeSessionSourceMetadata() throws {
        let bubbleJSON = """
        {
          "id": "b-1",
          "text": "巡检完成",
          "emotion": "shy",
          "ttlMs": 9000,
          "kind": "report",
          "projectName": "nginx-model",
          "sessionTitle": "巡检 dev 零干扰复测",
          "agentName": "Claude Code",
          "conversationId": "conv-123"
        }
        """
        let decodedBubble = try JSONBridge.decoder.decode(BubblePayload.self, from: Data(bubbleJSON.utf8))
        XCTAssertEqual(decodedBubble.projectName, "nginx-model")
        XCTAssertEqual(decodedBubble.sessionTitle, "巡检 dev 零干扰复测")
        XCTAssertEqual(decodedBubble.agentName, "Claude Code")
        XCTAssertEqual(decodedBubble.conversationId, "conv-123")

        let reencoded = try JSONBridge.encoder.encode(decodedBubble)
        let roundTrip = try JSONBridge.decoder.decode(BubblePayload.self, from: reencoded)
        XCTAssertEqual(roundTrip, decodedBubble)

        let legacyAudioJSON = #"{"id":"tts-1","url":"/audio/tts-1.wav","kind":"report","interrupt":false}"#
        let legacyAudio = try JSONBridge.decoder.decode(AudioPlayEvent.self, from: Data(legacyAudioJSON.utf8))
        XCTAssertNil(legacyAudio.projectName)
        XCTAssertNil(legacyAudio.conversationId)

        let richAudioJSON = """
        {
          "id": "tts-2",
          "url": "/audio/tts-2.wav",
          "kind": "report",
          "interrupt": false,
          "projectName": "agy-pet",
          "sessionTitle": "修复任务异常误报",
          "agentName": "Antigravity",
          "conversationId": "conv-456"
        }
        """
        let richAudio = try JSONBridge.decoder.decode(AudioPlayEvent.self, from: Data(richAudioJSON.utf8))
        XCTAssertEqual(richAudio.projectName, "agy-pet")
        XCTAssertEqual(richAudio.sessionTitle, "修复任务异常误报")
        XCTAssertEqual(richAudio.agentName, "Antigravity")
        XCTAssertEqual(richAudio.conversationId, "conv-456")
    }

    func testProjectColorIndexIsDeterministic() {
        let a1 = BubblePanelController.projectColorIndex(for: "nginx-model", paletteCount: 6)
        let a2 = BubblePanelController.projectColorIndex(for: " Nginx-Model ", paletteCount: 6)
        XCTAssertEqual(a1, a2)
        XCTAssertGreaterThanOrEqual(a1, 0)
        XCTAssertLessThan(a1, 6)
    }

    @MainActor
    func testAutonomousThoughtIsSuppressedByTaskReportAnd8sGuardWindow() {
        var now = Date(timeIntervalSince1970: 1_000)
        let bubble = BubblePanelController()
        bubble.nowProvider = { now }
        bubble.taskReportGuardInterval = 8.0

        // 1. Report arrives -> thought MUST be suppressed while report is visible.
        bubble.pushBubble(BubblePayload(id: "rep-1", text: "nginx-model那边巡检完成", emotion: "shy", ttlMs: 9000, kind: "report", projectName: "nginx-model"))
        bubble.pushBubble(BubblePayload(id: "th-1", text: "💭 好想喝奶茶", emotion: "neutral", ttlMs: 4000, kind: "thought"))
        XCTAssertEqual(bubble.bubbleStack.count, 1)
        XCTAssertEqual(bubble.bubbleStack[0].id, "rep-1")

        // 2. Dismiss report, advance +4s (< 8s guard) -> thought MUST still be suppressed.
        bubble.dismissBubble(id: "rep-1")
        XCTAssertTrue(bubble.bubbleStack.isEmpty)
        now = now.addingTimeInterval(4.0)
        bubble.pushBubble(BubblePayload(id: "th-2", text: "💭 伸个懒腰", emotion: "neutral", ttlMs: 4000, kind: "thought"))
        XCTAssertTrue(bubble.bubbleStack.isEmpty)

        // 3. Advance +5s (total 9s > 8s) -> thought is now allowed.
        now = now.addingTimeInterval(5.0)
        bubble.pushBubble(BubblePayload(id: "th-3", text: "💭 伸个懒腰", emotion: "neutral", ttlMs: 4000, kind: "thought"))
        XCTAssertEqual(bubble.bubbleStack.count, 1)
        XCTAssertEqual(bubble.bubbleStack[0].id, "th-3")

        // 4. Task report arrives while thought is showing -> report MUST immediately preempt thought.
        bubble.pushBubble(BubblePayload(id: "rep-2", text: "agy-pet那边测试通过", emotion: "happy", ttlMs: 9000, kind: "report", projectName: "agy-pet"))
        XCTAssertEqual(bubble.bubbleStack.count, 1)
        XCTAssertEqual(bubble.bubbleStack[0].id, "rep-2")
    }

    @MainActor
    func testSameConversationReportSpeechChunksReuseSingleCard() {
        let bubble = BubblePanelController()
        bubble.pushBubble(BubblePayload(
            id: "audio-c1-1",
            text: "nginx-model 那边已经测完啦。",
            emotion: "shy",
            ttlMs: 9000,
            kind: "report",
            projectName: "nginx-model",
            conversationId: "conv-1"
        ), audioID: "c1-1")
        bubble.pushBubble(BubblePayload(
            id: "audio-c1-2",
            text: "线上节点完全没受影响。",
            emotion: "shy",
            ttlMs: 9000,
            kind: "report",
            projectName: "nginx-model",
            conversationId: "conv-1"
        ), audioID: "c1-2")
        bubble.pushBubble(BubblePayload(
            id: "audio-c2-1",
            text: "agy-pet 这边误报也修好了。",
            emotion: "happy",
            ttlMs: 9000,
            kind: "report",
            projectName: "agy-pet",
            conversationId: "conv-2"
        ), audioID: "c2-1")

        XCTAssertEqual(bubble.bubbleStack.count, 2)
        XCTAssertEqual(bubble.bubbleStack[0].conversationId, "conv-1")
        XCTAssertEqual(bubble.bubbleStack[0].text, "线上节点完全没受影响。")
        XCTAssertEqual(bubble.bubbleStack[1].conversationId, "conv-2")
    }

    func testDisplayAgentLabelFiltersDefaultHostVariants() {
        XCTAssertNil(BubblePanelController.displayAgentLabel("Antigravity"))
        XCTAssertNil(BubblePanelController.displayAgentLabel("AGY"))
        XCTAssertNil(BubblePanelController.displayAgentLabel("Antigravity (AGY)"))
        XCTAssertNil(BubblePanelController.displayAgentLabel("  antigravity (agy)  "))
        XCTAssertNil(BubblePanelController.displayAgentLabel(""))
        XCTAssertNil(BubblePanelController.displayAgentLabel(nil))

        XCTAssertEqual(BubblePanelController.displayAgentLabel("Claude Code"), "Claude")
        XCTAssertEqual(BubblePanelController.displayAgentLabel("claude-code"), "Claude")
        XCTAssertEqual(BubblePanelController.displayAgentLabel("Cursor"), "Cursor")
        XCTAssertEqual(BubblePanelController.displayAgentLabel("Codex"), "Codex")
    }

    @MainActor
    func testTaskReportBubbleSchemeALayoutOrderAndNoLegacyBadge() {
        func collectLabels(in view: NSView) -> [NSTextField] {
            var result: [NSTextField] = []
            if let tf = view as? NSTextField {
                result.append(tf)
            }
            for sub in view.subviews {
                result.append(contentsOf: collectLabels(in: sub))
            }
            return result
        }

        let bubble = BubblePanelController()
        bubble.pushBubble(BubblePayload(
            id: "scheme-a-1",
            text: "正在等待重试",
            emotion: "neutral",
            ttlMs: 9000,
            kind: "report",
            projectName: "mymacs",
            sessionTitle: "Generate 10s video with minimax h3 in Colab",
            agentName: "Antigravity (AGY)"
        ))

        bubble.rootView.layoutSubtreeIfNeeded()
        let labels = collectLabels(in: bubble.rootView)
        let texts = labels.map(\.stringValue)

        XCTAssertTrue(texts.contains("mymacs"))
        XCTAssertTrue(texts.contains("正在等待重试"))
        XCTAssertTrue(texts.contains("↳ Generate 10s video with minimax h3 in Colab"))
        XCTAssertFalse(texts.contains("✅ 任务汇报"))
        XCTAssertFalse(texts.contains("⚠️ 任务异常"))
        XCTAssertFalse(texts.contains("Antigravity (AGY)"))

        guard let bodyLabel = labels.first(where: { $0.stringValue == "正在等待重试" }),
              let footerLabel = labels.first(where: { $0.stringValue == "↳ Generate 10s video with minimax h3 in Colab" }) else {
            return XCTFail("Expected body and footer labels in Scheme A task report bubble")
        }
        let bodyRect = bubble.rootView.convert(bodyLabel.bounds, from: bodyLabel)
        let footerRect = bubble.rootView.convert(footerLabel.bounds, from: footerLabel)
        XCTAssertGreaterThan(footerRect.minY, bodyRect.minY)

        bubble.pushBubble(BubblePayload(
            id: "scheme-a-err",
            text: "公证失败",
            emotion: "worried",
            ttlMs: 9000,
            kind: "report",
            projectName: "openDict",
            agentName: "Antigravity (AGY)"
        ), replaceStack: true)
        let errTexts = collectLabels(in: bubble.rootView).map(\.stringValue)
        XCTAssertTrue(errTexts.contains("· 异常"))

        bubble.pushBubble(BubblePayload(
            id: "scheme-a-claude",
            text: "单测全绿",
            emotion: "happy",
            ttlMs: 9000,
            kind: "report",
            projectName: "agy-pet",
            agentName: "Claude Code"
        ), replaceStack: true)
        let claudeTexts = collectLabels(in: bubble.rootView).map(\.stringValue)
        XCTAssertTrue(claudeTexts.contains("Claude"))
    }

    @MainActor
    func testTaskReportBubbleFooterTitleWrapsMultilineWithTooltip() {
        func collectLabels(in view: NSView) -> [NSTextField] {
            var result: [NSTextField] = []
            if let tf = view as? NSTextField {
                result.append(tf)
            }
            for sub in view.subviews {
                result.append(contentsOf: collectLabels(in: sub))
            }
            return result
        }

        let bubble = BubblePanelController()

        let shortTitle = "修气泡"
        bubble.pushBubble(BubblePayload(
            id: "wrap-short",
            text: "处理完成",
            emotion: "happy",
            ttlMs: 9000,
            kind: "report",
            projectName: "agy-pet",
            sessionTitle: shortTitle,
            agentName: "Antigravity (AGY)"
        ), replaceStack: true)
        bubble.rootView.layoutSubtreeIfNeeded()
        guard let shortFooter = collectLabels(in: bubble.rootView).first(where: { $0.stringValue == "↳ \(shortTitle)" }) else {
            return XCTFail("Expected short footer label")
        }
        let shortHeight = shortFooter.intrinsicContentSize.height

        let longTitle = "我需要宠物能使用摄像头或截取当前屏幕截图，分析图片回答问题，使用摄像头拍一张照片就行"
        bubble.pushBubble(BubblePayload(
            id: "wrap-long",
            text: "处理完成",
            emotion: "happy",
            ttlMs: 9000,
            kind: "report",
            projectName: "agy-pet",
            sessionTitle: longTitle,
            agentName: "Antigravity (AGY)"
        ), replaceStack: true)
        bubble.rootView.layoutSubtreeIfNeeded()
        guard let longFooter = collectLabels(in: bubble.rootView).first(where: { $0.stringValue == "↳ \(longTitle)" }) else {
            return XCTFail("Expected long footer label")
        }
        XCTAssertFalse(longFooter.usesSingleLineMode)
        XCTAssertEqual(longFooter.maximumNumberOfLines, 3)
        XCTAssertEqual(longFooter.toolTip, longTitle)
        XCTAssertGreaterThan(longFooter.intrinsicContentSize.height, shortHeight)

        let hugeTitle = String(repeating: "排查多屏截图坐标偏移并修复气泡底部标题说明截断问题，", count: 12)
        bubble.pushBubble(BubblePayload(
            id: "wrap-huge",
            text: "处理完成",
            emotion: "happy",
            ttlMs: 9000,
            kind: "report",
            projectName: "agy-pet",
            sessionTitle: hugeTitle,
            agentName: "Antigravity (AGY)"
        ), replaceStack: true)
        bubble.rootView.layoutSubtreeIfNeeded()
        guard let hugeFooter = collectLabels(in: bubble.rootView).first(where: { $0.stringValue == "↳ \(hugeTitle)" }) else {
            return XCTFail("Expected huge footer label")
        }
        XCTAssertEqual(hugeFooter.toolTip, hugeTitle)
        XCTAssertLessThanOrEqual(hugeFooter.intrinsicContentSize.height, 68.0)
    }

    // MARK: - 6. Motion Policy Defaults & Persona IdleThoughts / Nickname Tests

    func testPackMotionPolicyDefaultsToShuffleWithoutReplacement() throws {
        let def = PackMotionPolicy.default
        XCTAssertEqual(def.idleOrder, "srswor")
        XCTAssertEqual(def.workOrder, "srswor")
        XCTAssertEqual(def.busyOrder, "srswor")
        XCTAssertTrue(def.isDefault)

        let decodedEmpty = try JSONBridge.decoder.decode(PackMotionPolicy.self, from: Data("{}".utf8))
        XCTAssertEqual(decodedEmpty, def)
        XCTAssertTrue(decodedEmpty.isDefault)

        let seqOverride = PackMotionPolicy(workOrder: "seq")
        XCTAssertFalse(seqOverride.isDefault)
    }

    func testPersonaPresetIdleThoughtsDecodeAndNicknameSubstitution() throws {
        let richJSON = """
        {
          "id": "custom_test",
          "name": "测试性格",
          "description": "desc",
          "defaultUserAddr": "搭子",
          "idleThoughts": {
            "morning": [{"icon": "☕", "text": "早呀{{,user}}，喝口热的。"}],
            "any": [{"icon": "✨", "text": "{{user,}}慢慢来{{user}}。"}]
          }
        }
        """
        let rich = try JSONBridge.decoder.decode(PersonaPreset.self, from: Data(richJSON.utf8))
        let withNick = rich.resolvedIdleThoughts(userNickname: "老彭")
        XCTAssertEqual(withNick["morning"]?.first?.text, "早呀，老彭，喝口热的。")
        XCTAssertEqual(withNick["any"]?.first?.text, "老彭，慢慢来老彭。")

        let withoutNick = rich.resolvedIdleThoughts(userNickname: "")
        XCTAssertEqual(withoutNick["morning"]?.first?.text, "早呀，喝口热的。")
        XCTAssertEqual(withoutNick["any"]?.first?.text, "慢慢来搭子。")

        // Negative compatibility: legacy persona JSON without idleThoughts/defaultUserAddr decodes cleanly
        let legacyJSON = #"{"id":"custom_legacy","name":"旧性格","description":"desc"}"#
        let legacy = try JSONBridge.decoder.decode(PersonaPreset.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(legacy.resolvedIdleThoughts(userNickname: "").isEmpty)
    }

    // MARK: - 11. StageFX Cooldown & Context Menu Routing

    func testStageFXCooldownPolicy() {
        XCTAssertTrue(StageFXCooldownPolicy.shouldTrigger(now: 100.0, lastTriggeredAt: nil, fxLevel: "minimal", bypassCooldown: false))
        XCTAssertTrue(StageFXCooldownPolicy.shouldTrigger(now: 130.0, lastTriggeredAt: 100.0, fxLevel: "minimal", bypassCooldown: false))
        XCTAssertTrue(StageFXCooldownPolicy.shouldTrigger(now: 115.0, lastTriggeredAt: 100.0, fxLevel: "ambient", bypassCooldown: false))
        XCTAssertTrue(StageFXCooldownPolicy.shouldTrigger(now: 102.0, lastTriggeredAt: 100.0, fxLevel: "minimal", bypassCooldown: true))

        XCTAssertFalse(StageFXCooldownPolicy.shouldTrigger(now: 108.0, lastTriggeredAt: 100.0, fxLevel: "minimal", bypassCooldown: false))
        XCTAssertFalse(StageFXCooldownPolicy.shouldTrigger(now: 108.0, lastTriggeredAt: 100.0, fxLevel: "ambient", bypassCooldown: false))
        XCTAssertFalse(StageFXCooldownPolicy.shouldTrigger(now: 200.0, lastTriggeredAt: nil, fxLevel: "off", bypassCooldown: true))
    }

    @MainActor
    func testNativeMetalPetViewMenuForRoutingAndContextMenuNoDuplicateDelegate() {
        let view = NativeMetalPetView(frame: NSRect(x: 0, y: 0, width: 220, height: 220))
        defer { view.shutdown() }
        let event = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: NSPoint(x: 110, y: 110),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        )!

        // Negative: unset handler returns nil
        XCTAssertNil(view.menu(for: event))

        // Positive: invokes willOpen hook and returns provided menu
        var willOpenCount = 0
        let controller = StatusBarController()
        let expectedMenu = controller.buildContextMenu()
        XCTAssertNil(expectedMenu.delegate)
        view.onContextMenuWillOpen = { willOpenCount += 1 }
        view.onContextMenuRequested = { _ in expectedMenu }

        let returned = view.menu(for: event)
        XCTAssertEqual(willOpenCount, 1)
        XCTAssertTrue(returned === expectedMenu)
    }

    // MARK: - 12. FlashChip Lifecycle, topPillMode & Canonical Pack Ordering

    @MainActor
    func testFlashChipLifecycleTopSlotAndPauseDismissal() throws {
        let view = NativeMetalPetView(frame: NSRect(x: 0, y: 0, width: 220, height: 220))
        defer { view.shutdown() }
        let session = try JSONBridge.decoder.decode(
            ActiveSessionInfo.self,
            from: Data(#"{"conversationId":"s1","lastTool":"bash","lastUserInput":"test","status":"running"}"#.utf8)
        )
        view.setTopPillMode("abnormal")
        view.setTasksState(active: [session], completed: [])
        XCTAssertTrue(view.isTaskBadgeVisible)

        view.showFlashChip("闪亮登场✨")
        XCTAssertTrue(view.isFlashChipVisible)
        XCTAssertFalse(view.isTaskBadgeVisible, "flashChip must hold exclusive top slot and hide taskBadgeBtn")
        XCTAssertGreaterThanOrEqual(view.flashChipFrame.maxY, 210, "flashChip must stay pinned at top edge, not over face")

        view.setRenderPaused(true)
        XCTAssertFalse(view.isFlashChipVisible, "setRenderPaused(true) must clear flashChip immediately to prevent permanent stick")
    }

    @MainActor
    func testTopPillModeDecodingAndGating() throws {
        let decodedHidden = try JSONBridge.decoder.decode(AppConfig.self, from: Data(#"{"topPillMode":"hidden"}"#.utf8))
        XCTAssertEqual(decodedHidden.topPillMode, "hidden")

        let decodedBogus = try JSONBridge.decoder.decode(AppConfig.self, from: Data(#"{"topPillMode":"bogus"}"#.utf8))
        XCTAssertEqual(decodedBogus.topPillMode, "abnormal")

        let view = NativeMetalPetView(frame: NSRect(x: 0, y: 0, width: 220, height: 220))
        defer { view.shutdown() }
        let session = try JSONBridge.decoder.decode(
            ActiveSessionInfo.self,
            from: Data(#"{"conversationId":"s1","lastTool":"bash","lastUserInput":"test","status":"running"}"#.utf8)
        )
        view.setTasksState(
            active: [session],
            completed: [CompletedTaskInfo(conversationId: "c1", summary: "done", status: "ok", completedAt: nil, durationSec: nil)]
        )
        view.setTopPillMode("hidden")
        XCTAssertTrue(view.isTaskBadgeVisible, "topPillMode == hidden must never hide taskBadgeBtn")
        view.setManualMood("coding")
        XCTAssertFalse(view.isMoodPillVisible, "topPillMode == hidden must hide moodPillBtn")
        view.setTopPillMode("abnormal")
        XCTAssertTrue(view.isTaskBadgeVisible)
        XCTAssertTrue(view.isMoodPillVisible, "topPillMode == abnormal must show moodPillBtn when manualMood is set")
    }

    @MainActor
    func testStatusBarCanonicalPackSorting() throws {
        let raw = Data(#"[{"id":"zeta-pack","name":"Zeta","engine":"video"},{"id":"dafeiyu","name":"Dafeiyu","engine":"video"},{"id":"doubao-hanpi","name":"Hanpi","engine":"video"},{"id":"claude-ojou","name":"Claude","engine":"video"},{"id":"gemini-violet","name":"Violet","engine":"video"},{"id":"gemini-chan","name":"Chan","engine":"video"},{"id":"custom-mine","name":"Mine","engine":"video"}]"#.utf8)
        let packs = try JSONBridge.decoder.decode([PackInfo].self, from: raw)
        let sortedIds = StatusBarController.sortedPacks(packs).map(\.id)
        XCTAssertEqual(sortedIds, ["custom-mine", "gemini-chan", "gemini-violet", "claude-ojou", "doubao-hanpi", "dafeiyu", "zeta-pack"])
    }
}
