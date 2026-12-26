import XCTest
@testable import AgyPetApp

final class CompanionModelTests: XCTestCase {

    // MARK: - 1. AppConfig Backward-Compatible Decoding & Encoding

    func testAppConfigDecodesMissingCompanionModelAsEmptyDefault() throws {
        let legacyJSON = #"{"packId":"dafeiyu","companionEnabled":true}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(cfg.companionModel, "")
        XCTAssertTrue(cfg.companionEnabled)
    }

    func testAppConfigDecodesNullCompanionModelAsEmptyDefault() throws {
        let json = #"{"packId":"dafeiyu","companionModel":null}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.companionModel, "")
    }

    func testAppConfigDecodesExplicitCompanionModelTrimsWhitespaceAndEncodesKey() throws {
        let json = #"{"packId":"dafeiyu","companionModel":"  gemini-2.5-flash  "}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.companionModel, "gemini-2.5-flash")

        let encoded = try JSONBridge.encoder.encode(cfg)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["companionModel"] as? String, "gemini-2.5-flash")
    }

    func testAppConfigDefaultEncodesEmptyCompanionModel() throws {
        let encoded = try JSONBridge.encoder.encode(AppConfig.default)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["companionModel"] as? String, "")
    }

    // MARK: - 2. CompanionModelsResponse & CompanionModelOption Decoding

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

        XCTAssertEqual(resp.models[0].id, "")
        XCTAssertEqual(resp.models[0].label, "自动最快（推荐 · Gemini Helium Low）")
        XCTAssertTrue(resp.models[0].recommended)

        XCTAssertEqual(resp.models[1].id, "gemini-helium-low")
        XCTAssertEqual(resp.models[1].label, "Gemini Helium (Low)")
        XCTAssertFalse(resp.models[1].recommended)

        XCTAssertEqual(resp.models[2].id, "claude-sonnet-4-5")
        XCTAssertEqual(resp.models[2].label, "Claude Sonnet 4.5")
        XCTAssertFalse(resp.models[2].recommended)
    }

    func testCompanionModelsResponseDecodesPartialPayloadSafely() throws {
        let minimal = """
        {
          "ok": true,
          "models": [
            {"id": "custom-model-v1"}
          ]
        }
        """
        let resp = try JSONBridge.decoder.decode(CompanionModelsResponse.self, from: Data(minimal.utf8))
        XCTAssertTrue(resp.ok)
        XCTAssertEqual(resp.currentModel, "")
        XCTAssertEqual(resp.effectiveModel, CompanionModelOption.defaultEffectiveModel)
        XCTAssertEqual(resp.source, "")
        XCTAssertEqual(resp.models.count, 1)
        XCTAssertEqual(resp.models[0].id, "custom-model-v1")
        XCTAssertEqual(resp.models[0].label, "custom-model-v1")
        XCTAssertFalse(resp.models[0].recommended)
    }

    func testBuiltInCompanionModelDefaultsIncludeAutoAndFastFallback() {
        XCTAssertTrue(CompanionModelOption.defaults.contains(where: { $0.id == "" && $0.recommended }))
        XCTAssertTrue(CompanionModelOption.defaults.contains(where: { $0.id == CompanionModelOption.defaultEffectiveModel }))
    }

    // MARK: - 3. AppConfig Read-Through & Isolated Memory Flags

    func testAppConfigDecodesMissingMemoryFlagsAsTrueDefaults() throws {
        let legacyJSON = #"{"packId":"dafeiyu","companionEnabled":true}"#
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(cfg.companionKnowledgeReadEnabled)
        XCTAssertTrue(cfg.companionIdeContextEnabled)
        XCTAssertTrue(cfg.companionProfileEnabled)
    }

    func testAppConfigDecodesNullMemoryFlagsAsTrueDefaults() throws {
        let json = """
        {
          "packId": "dafeiyu",
          "companionKnowledgeReadEnabled": null,
          "companionIdeContextEnabled": null,
          "companionProfileEnabled": null
        }
        """
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertTrue(cfg.companionKnowledgeReadEnabled)
        XCTAssertTrue(cfg.companionIdeContextEnabled)
        XCTAssertTrue(cfg.companionProfileEnabled)
    }

    func testAppConfigDecodesAndEncodesExplicitMemoryFlags() throws {
        let json = """
        {
          "packId": "dafeiyu",
          "companionKnowledgeReadEnabled": false,
          "companionIdeContextEnabled": true,
          "companionProfileEnabled": false
        }
        """
        let cfg = try JSONBridge.decoder.decode(AppConfig.self, from: Data(json.utf8))
        XCTAssertFalse(cfg.companionKnowledgeReadEnabled)
        XCTAssertTrue(cfg.companionIdeContextEnabled)
        XCTAssertFalse(cfg.companionProfileEnabled)

        let encoded = try JSONBridge.encoder.encode(cfg)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["companionKnowledgeReadEnabled"] as? Bool, false)
        XCTAssertEqual(obj["companionIdeContextEnabled"] as? Bool, true)
        XCTAssertEqual(obj["companionProfileEnabled"] as? Bool, false)
    }

    func testAppConfigDefaultEncodesAllMemoryFlagsTrue() throws {
        let encoded = try JSONBridge.encoder.encode(AppConfig.default)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(obj["companionKnowledgeReadEnabled"] as? Bool, true)
        XCTAssertEqual(obj["companionIdeContextEnabled"] as? Bool, true)
        XCTAssertEqual(obj["companionProfileEnabled"] as? Bool, true)
    }

    // MARK: - 4. CompanionMemoryStatus Decoding

    func testCompanionMemoryStatusDecodesFullContractPayload() throws {
        let payload = """
        {
          "ok": true,
          "recentTurnsCount": 2,
          "recentTurns": [
            {
              "time": "2026-12-27T01:00:00Z",
              "character": "大肥鱼",
              "user": "帮我看看刚才报错",
              "assistant": "收到，我查一下日志"
            },
            {
              "time": "2026-12-27T01:02:00Z",
              "character": null,
              "user": "以后叫我船长",
              "assistant": "好嘞船长！"
            }
          ],
          "profileNotes": [
            {
              "id": "note-1",
              "text": "希望被称呼为船长",
              "updatedAt": "2026-12-27T01:02:00Z"
            }
          ],
          "knowledgeVaultAvailable": true,
          "knowledgeVaultSource": "memloom_readonly",
          "knowledgeActiveCount": 42,
          "lastKnowledgeRecallCount": 3,
          "lastIdeContextWorkspace": "agy-pet"
        }
        """
        let status = try JSONBridge.decoder.decode(CompanionMemoryStatus.self, from: Data(payload.utf8))
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.recentTurnsCount, 2)
        XCTAssertEqual(status.recentTurns.count, 2)
        XCTAssertEqual(status.recentTurns[0].character, "大肥鱼")
        XCTAssertNil(status.recentTurns[1].character)
        XCTAssertEqual(status.profileNotes.count, 1)
        XCTAssertEqual(status.profileNotes[0].id, "note-1")
        XCTAssertEqual(status.profileNotes[0].text, "希望被称呼为船长")
        XCTAssertTrue(status.knowledgeVaultAvailable)
        XCTAssertEqual(status.knowledgeVaultSource, "memloom_readonly")
        XCTAssertEqual(status.knowledgeActiveCount, 42)
        XCTAssertEqual(status.lastKnowledgeRecallCount, 3)
        XCTAssertEqual(status.lastIdeContextWorkspace, "agy-pet")
    }

    func testCompanionMemoryStatusDecodesNullSlicesAndPartialPayloadSafely() throws {
        let partial = """
        {
          "ok": true,
          "recentTurns": null,
          "profileNotes": null,
          "knowledgeVaultAvailable": false
        }
        """
        let status = try JSONBridge.decoder.decode(CompanionMemoryStatus.self, from: Data(partial.utf8))
        XCTAssertTrue(status.ok)
        XCTAssertEqual(status.recentTurnsCount, 0)
        XCTAssertTrue(status.recentTurns.isEmpty)
        XCTAssertTrue(status.profileNotes.isEmpty)
        XCTAssertFalse(status.knowledgeVaultAvailable)
        XCTAssertEqual(status.knowledgeVaultSource, "none")
        XCTAssertEqual(status.knowledgeActiveCount, 0)
        XCTAssertEqual(status.lastKnowledgeRecallCount, 0)
        XCTAssertEqual(status.lastIdeContextWorkspace, "")
    }
}
