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
}
