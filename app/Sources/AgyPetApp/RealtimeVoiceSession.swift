import Foundation

// MARK: - Reserved Future Realtime Voice Chat Architecture Hook

/// Supported native realtime voice model providers.
/// Default is `.none`; future native realtime models (e.g. Gemini Live / OpenAI Realtime)
/// plug into `RealtimeVoiceSession` without reintroducing hand-rolled full-duplex DSP.
enum RealtimeVoiceProviderKind: String, Codable, CaseIterable, Sendable {
    case none = "none"
    case geminiLive = "gemini_live"
    case openaiRealtime = "openai_realtime"

    var isConfigured: Bool {
        self != .none
    }

    var displayLabel: String {
        switch self {
        case .none:
            return "未接入（待接入实时模型）"
        case .geminiLive:
            return "Gemini Live API"
        case .openaiRealtime:
            return "OpenAI Realtime API"
        }
    }

    static func normalize(_ raw: String?) -> RealtimeVoiceProviderKind {
        let cleaned = (raw ?? "none").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return RealtimeVoiceProviderKind(rawValue: cleaned) ?? .none
    }
}

enum RealtimeVoiceSessionState: Equatable, Sendable {
    case idle
    case connecting
    case active
    case unavailable(reason: String)
}

enum RealtimeVoiceEntrySource: String, Sendable {
    case hotkey
    case petButton = "pet_button"
    case menuBar = "menu_bar"
    case settings
    case unknown
}

/// Structured response from daemon `POST /api/voice/realtime/session`.
struct RealtimeVoiceSessionResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let status: String
    let provider: String
    let message: String

    enum CodingKeys: String, CodingKey {
        case ok, status, provider, message
    }

    init(
        ok: Bool = false,
        status: String = "not_configured",
        provider: String = RealtimeVoiceProviderKind.none.rawValue,
        message: String = RealtimeVoiceDefaults.unconfiguredMessage
    ) {
        self.ok = ok
        self.status = status
        self.provider = provider
        self.message = message
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = (try? c.decodeIfPresent(Bool.self, forKey: .ok)) ?? false
        self.status = (try? c.decodeIfPresent(String.self, forKey: .status)) ?? "not_configured"
        self.provider = (try? c.decodeIfPresent(String.self, forKey: .provider)) ?? RealtimeVoiceProviderKind.none.rawValue
        let decodedMsg = ((try? c.decodeIfPresent(String.self, forKey: .message)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.message = decodedMsg.isEmpty ? RealtimeVoiceDefaults.unconfiguredMessage : decodedMsg
    }
}

enum RealtimeVoiceDefaults {
    static let unconfiguredMessage = "实时语音功能待接入原生实时模型（Gemini Live / Realtime API），当前请使用 ⌥Space 按键问答、⌥⇧Space 语音派活或右⌥听写上屏"
}

/// Minimal protocol reserved for plugging in future native realtime voice models.
@MainActor
protocol RealtimeVoiceSession: AnyObject {
    var provider: RealtimeVoiceProviderKind { get }
    var state: RealtimeVoiceSessionState { get }
    func start() async -> RealtimeVoiceSessionResponse
    func stop() async
}

/// Default placeholder session when `realtimeVoiceProvider == "none"`.
@MainActor
final class UnconfiguredRealtimeVoiceSession: RealtimeVoiceSession {
    let provider: RealtimeVoiceProviderKind
    private(set) var state: RealtimeVoiceSessionState = .idle

    init(provider: RealtimeVoiceProviderKind = .none) {
        self.provider = provider
    }

    func start() async -> RealtimeVoiceSessionResponse {
        let msg = RealtimeVoiceDefaults.unconfiguredMessage
        state = .unavailable(reason: msg)
        return RealtimeVoiceSessionResponse(
            ok: false,
            status: "not_configured",
            provider: provider.rawValue,
            message: msg
        )
    }

    func stop() async {
        state = .idle
    }
}
