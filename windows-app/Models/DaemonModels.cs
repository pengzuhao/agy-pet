using System.Text.Json;
using System.Text.Json.Serialization;

namespace AgyPet.Windows.Models;

public static class DaemonJson
{
    public static readonly JsonSerializerOptions Options = new()
    {
        PropertyNameCaseInsensitive = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        NumberHandling = JsonNumberHandling.AllowReadingFromString
    };
}

public static class RuntimeModeHelper
{
    public static string Normalize(string? raw)
    {
        var v = (raw ?? string.Empty).Trim().ToLowerInvariant();
        return v switch
        {
            "eco" => "eco",
            "minimal" or "lite" or "quiet_lite" or "no-voice" => "minimal",
            "custom" => "custom",
            "super" or "full" or "pro" or "" => "super",
            _ => "super"
        };
    }

    public static bool IsVoiceDisabledMode(string? raw)
    {
        var norm = Normalize(raw);
        return norm == "minimal" || norm == "eco";
    }

    public static string FormatShortLabel(string? raw) => Normalize(raw) switch
    {
        "eco" => "极省模式",
        "minimal" => "极简模式",
        "custom" => "自定义模式",
        _ => "超级模式"
    };

    public static string FormatMenuTitle(string? raw) => Normalize(raw) switch
    {
        "eco" => "运行模式：🌿 极省模式",
        "minimal" => "运行模式：🪶 极简模式",
        "custom" => "运行模式：🎛️ 自定义模式",
        _ => "运行模式：🚀 超级模式"
    };
}

public sealed class HealthResponse
{
    [JsonPropertyName("ok")]
    public bool Ok { get; set; }

    [JsonPropertyName("version")]
    public string Version { get; set; } = string.Empty;

    [JsonPropertyName("pid")]
    public int Pid { get; set; }

    [JsonPropertyName("parentPid")]
    public int ParentPid { get; set; }

    [JsonPropertyName("exePath")]
    public string ExePath { get; set; } = string.Empty;

    [JsonPropertyName("lsConnected")]
    public bool LsConnected { get; set; }

    [JsonPropertyName("ttsStatus")]
    public string TtsStatus { get; set; } = "sleeping";

    [JsonPropertyName("sttStatus")]
    public string SttStatus { get; set; } = "sleeping";

    [JsonPropertyName("companionStatus")]
    public string CompanionStatus { get; set; } = "sleeping";

    [JsonPropertyName("runtimeMode")]
    public string RuntimeMode { get; set; } = "super";

    [JsonPropertyName("petWindowEnabled")]
    public bool PetWindowEnabled { get; set; } = true;

    [JsonPropertyName("systemMonitorEnabled")]
    public bool SystemMonitorEnabled { get; set; } = true;
}

public sealed class VoiceProviderEndpointConfig
{
    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; }

    [JsonPropertyName("baseUrl")]
    public string BaseUrl { get; set; } = string.Empty;

    [JsonPropertyName("apiKey")]
    public string? ApiKey { get; set; }

    [JsonPropertyName("appId")]
    public string AppId { get; set; } = string.Empty;

    [JsonPropertyName("model")]
    public string Model { get; set; } = string.Empty;

    [JsonPropertyName("sttModel")]
    public string? SttModel { get; set; }

    [JsonPropertyName("ttsModel")]
    public string? TtsModel { get; set; }

    [JsonPropertyName("voiceId")]
    public string VoiceId { get; set; } = string.Empty;
}

public sealed class VoiceProvidersConfig
{
    [JsonPropertyName("cloudEnabled")]
    public bool CloudEnabled { get; set; }

    [JsonPropertyName("sttProvider")]
    public string SttProvider { get; set; } = "local";

    [JsonPropertyName("ttsProvider")]
    public string TtsProvider { get; set; } = "local";

    [JsonPropertyName("fallbackToLocal")]
    public bool FallbackToLocal { get; set; } = true;

    [JsonPropertyName("volcengine")]
    public VoiceProviderEndpointConfig? Volcengine { get; set; }

    [JsonPropertyName("dashscope")]
    public VoiceProviderEndpointConfig? Dashscope { get; set; }

    [JsonPropertyName("deepgram")]
    public VoiceProviderEndpointConfig? Deepgram { get; set; }

    [JsonPropertyName("openaiCompatible")]
    public VoiceProviderEndpointConfig? OpenAiCompatible { get; set; }
}

public sealed class DirectLlmConfig
{
    [JsonPropertyName("enabled")]
    public bool Enabled { get; set; }

    [JsonPropertyName("baseUrl")]
    public string BaseUrl { get; set; } = string.Empty;

    [JsonPropertyName("apiKey")]
    public string? ApiKey { get; set; }

    [JsonPropertyName("model")]
    public string Model { get; set; } = string.Empty;
}

public sealed class PackIdleMotionConfig
{
    [JsonPropertyName("mode")]
    public string Mode { get; set; } = "default";

    [JsonPropertyName("pin")]
    public string? Pin { get; set; }

    [JsonPropertyName("clips")]
    public List<string>? Clips { get; set; }
}

public sealed class AppConfig
{
    [JsonPropertyName("packId")]
    public string PackId { get; set; } = "dafeiyu";

    [JsonPropertyName("runtimeMode")]
    public string RuntimeMode { get; set; } = "super";

    [JsonPropertyName("petWindowEnabled")]
    public bool PetWindowEnabled { get; set; } = true;

    [JsonPropertyName("packIdleMotions")]
    public Dictionary<string, PackIdleMotionConfig>? PackIdleMotions { get; set; }

    [JsonPropertyName("packWorkMotions")]
    public Dictionary<string, List<string>>? PackWorkMotions { get; set; }

    [JsonPropertyName("packBusyMotions")]
    public Dictionary<string, List<string>>? PackBusyMotions { get; set; }

    [JsonPropertyName("packClipSpeeds")]
    public Dictionary<string, Dictionary<string, double>>? PackClipSpeeds { get; set; }

    [JsonPropertyName("packSignatureClips")]
    public Dictionary<string, List<string>>? PackSignatureClips { get; set; }

    [JsonPropertyName("scale")]
    public double Scale { get; set; } = 1.0;

    [JsonPropertyName("bubbleScale")]
    public double BubbleScale { get; set; } = 1.0;

    [JsonPropertyName("bubbleScaleLinked")]
    public bool BubbleScaleLinked { get; set; } = true;

    [JsonPropertyName("bubbleScaleRatio")]
    public double BubbleScaleRatio { get; set; } = 1.0;

    [JsonPropertyName("personaId")]
    public string PersonaId { get; set; } = "genki_helper";

    [JsonPropertyName("voiceId")]
    public string VoiceId { get; set; } = "mochi_moe";

    [JsonPropertyName("userNickname")]
    public string UserNickname { get; set; } = string.Empty;

    [JsonPropertyName("chatterLevel")]
    public string ChatterLevel { get; set; } = "normal";

    [JsonPropertyName("voiceVerbosity")]
    public string VoiceVerbosity { get; set; } = "auto";

    [JsonPropertyName("voiceProviders")]
    public VoiceProvidersConfig? VoiceProviders { get; set; }

    [JsonPropertyName("directLlm")]
    public DirectLlmConfig? DirectLlm { get; set; }

    [JsonPropertyName("autoMatchPackPersona")]
    public bool AutoMatchPackPersona { get; set; } = true;

    [JsonPropertyName("ttsEnabled")]
    public bool TtsEnabled { get; set; } = true;

    [JsonPropertyName("sttEnabled")]
    public bool SttEnabled { get; set; } = true;

    [JsonPropertyName("companionEnabled")]
    public bool CompanionEnabled { get; set; } = true;

    [JsonPropertyName("companionModel")]
    public string CompanionModel { get; set; } = string.Empty;

    [JsonPropertyName("companionKnowledgeReadEnabled")]
    public bool CompanionKnowledgeReadEnabled { get; set; } = true;

    [JsonPropertyName("companionIdeContextEnabled")]
    public bool CompanionIdeContextEnabled { get; set; } = true;

    [JsonPropertyName("companionProfileEnabled")]
    public bool CompanionProfileEnabled { get; set; } = true;

    [JsonPropertyName("ttsIdleUnloadSec")]
    public int TtsIdleUnloadSec { get; set; } = 180;

    [JsonPropertyName("sttBackend")]
    public string SttBackend { get; set; } = "sensevoice";

    [JsonPropertyName("sttHotwords")]
    public List<string>? SttHotwords { get; set; }

    [JsonPropertyName("sttSilenceTimeoutSec")]
    public double SttSilenceTimeoutSec { get; set; } = 2.8;

    [JsonPropertyName("sttFinalizeTimeoutSec")]
    public double SttFinalizeTimeoutSec { get; set; } = 1.2;

    [JsonPropertyName("speakerLockEnabled")]
    public bool SpeakerLockEnabled { get; set; } = true;

    [JsonPropertyName("speakerLockMode")]
    public string SpeakerLockMode { get; set; } = "balanced";

    [JsonPropertyName("speakerGuestBypass")]
    public bool SpeakerGuestBypass { get; set; }

    [JsonPropertyName("speakerGuestWakeEnabled")]
    public bool SpeakerGuestWakeEnabled { get; set; } = true;

    [JsonPropertyName("speakerGuestWakeWords")]
    public List<string>? SpeakerGuestWakeWords { get; set; }

    [JsonPropertyName("speakerOverlapSepEnabled")]
    public bool SpeakerOverlapSepEnabled { get; set; } = true;

    [JsonPropertyName("neuralVadEnabled")]
    public bool NeuralVadEnabled { get; set; } = true;

    [JsonPropertyName("taskReportMode")]
    public string TaskReportMode { get; set; } = "dispatched";

    [JsonPropertyName("jealousyEnabled")]
    public bool JealousyEnabled { get; set; } = true;

    [JsonPropertyName("jealousyCooldownSec")]
    public int JealousyCooldownSec { get; set; } = 900;

    [JsonPropertyName("antiScreenshare")]
    public bool AntiScreenshare { get; set; } = true;

    [JsonPropertyName("sceneBackground")]
    public bool SceneBackground { get; set; }

    [JsonPropertyName("autonomousLife")]
    public bool AutonomousLife { get; set; } = true;

    [JsonPropertyName("patrolEnabled")]
    public bool PatrolEnabled { get; set; } = true;

    [JsonPropertyName("systemMonitorEnabled")]
    public bool SystemMonitorEnabled { get; set; } = true;

    [JsonPropertyName("monitorPerfEnabled")]
    public bool MonitorPerfEnabled { get; set; } = true;

    [JsonPropertyName("monitorPowerEnabled")]
    public bool MonitorPowerEnabled { get; set; } = true;

    [JsonPropertyName("monitorNetworkEnabled")]
    public bool MonitorNetworkEnabled { get; set; } = true;

    [JsonPropertyName("monitorWellnessEnabled")]
    public bool MonitorWellnessEnabled { get; set; } = true;

    [JsonPropertyName("monitorSceneEnabled")]
    public bool MonitorSceneEnabled { get; set; } = true;

    [JsonPropertyName("monitorSoundEnabled")]
    public bool MonitorSoundEnabled { get; set; } = true;

    [JsonPropertyName("topPillMode")]
    public string TopPillMode { get; set; } = "abnormal";

    [JsonPropertyName("manualMood")]
    public string ManualMood { get; set; } = string.Empty;

    [JsonPropertyName("bubblePosition")]
    public string BubblePosition { get; set; } = "smart_vertical";

    [JsonPropertyName("fxLevel")]
    public string FxLevel { get; set; } = "minimal";

    [JsonPropertyName("motionSpeed")]
    public string MotionSpeed { get; set; } = "lively";

    [JsonPropertyName("preferredAgent")]
    public string PreferredAgent { get; set; } = "auto";

    [JsonPropertyName("hideOnFullscreenApps")]
    public List<string>? HideOnFullscreenApps { get; set; }

    [JsonPropertyName("approvalEnabled")]
    public bool ApprovalEnabled { get; set; }

    [JsonPropertyName("approvalTimeoutSec")]
    public int ApprovalTimeoutSec { get; set; } = 30;

    [JsonPropertyName("highRiskTools")]
    public List<string>? HighRiskTools { get; set; }

    [JsonPropertyName("highRiskPatterns")]
    public List<string>? HighRiskPatterns { get; set; }
}

public sealed class BubblePayload
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("emotion")]
    public string Emotion { get; set; } = "neutral";

    [JsonPropertyName("ttlMs")]
    public int TtlMs { get; set; } = 5000;

    [JsonPropertyName("kind")]
    public string Kind { get; set; } = "status";

    [JsonPropertyName("systemEvent")]
    public string? SystemEvent { get; set; }

    [JsonPropertyName("category")]
    public string? Category { get; set; }

    [JsonPropertyName("actions")]
    public List<string>? Actions { get; set; }
}

public sealed class ApprovalRequest
{
    [JsonPropertyName("requestId")]
    public string RequestId { get; set; } = string.Empty;

    [JsonPropertyName("agentId")]
    public string? AgentId { get; set; }

    [JsonPropertyName("agentName")]
    public string? AgentName { get; set; }

    [JsonPropertyName("toolName")]
    public string ToolName { get; set; } = string.Empty;

    [JsonPropertyName("summary")]
    public string Summary { get; set; } = string.Empty;

    [JsonPropertyName("command")]
    public string Command { get; set; } = string.Empty;

    [JsonPropertyName("timeoutSec")]
    public int TimeoutSec { get; set; } = 30;

    [JsonPropertyName("conversationId")]
    public string ConversationId { get; set; } = string.Empty;
}

public sealed class ApprovalResolved
{
    [JsonPropertyName("requestId")]
    public string RequestId { get; set; } = string.Empty;

    [JsonPropertyName("decision")]
    public string Decision { get; set; } = string.Empty;
}

public sealed class AudioPlayEvent
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("kind")]
    public string? Kind { get; set; }

    [JsonPropertyName("url")]
    public string Url { get; set; } = string.Empty;

    [JsonPropertyName("cue")]
    public string Cue { get; set; } = string.Empty;

    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("emotion")]
    public string Emotion { get; set; } = "neutral";

    [JsonPropertyName("interrupt")]
    public bool Interrupt { get; set; }
}

public sealed class AudioStopEvent
{
    [JsonPropertyName("reason")]
    public string Reason { get; set; } = string.Empty;
}

public sealed class MotionPlayEvent
{
    [JsonPropertyName("clip")]
    public string Clip { get; set; } = string.Empty;

    [JsonPropertyName("label")]
    public string Label { get; set; } = string.Empty;

    [JsonPropertyName("packId")]
    public string PackId { get; set; } = string.Empty;
}

public sealed class LifecycleEvent
{
    [JsonPropertyName("action")]
    public string Action { get; set; } = string.Empty;

    [JsonPropertyName("reason")]
    public string Reason { get; set; } = string.Empty;
}

public sealed class VoiceDetailCardEvent
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("gen")]
    public ulong Gen { get; set; }

    [JsonPropertyName("level")]
    public string Level { get; set; } = string.Empty;

    [JsonPropertyName("title")]
    public string Title { get; set; } = string.Empty;

    [JsonPropertyName("voice_summary")]
    public string VoiceSummary { get; set; } = string.Empty;

    [JsonPropertyName("markdown_body")]
    public string MarkdownBody { get; set; } = string.Empty;

    [JsonPropertyName("timestamp")]
    public string Timestamp { get; set; } = string.Empty;
}

public sealed class VoiceDegradedEvent
{
    [JsonPropertyName("gen")]
    public ulong Gen { get; set; }

    [JsonPropertyName("reason")]
    public string Reason { get; set; } = string.Empty;

    [JsonPropertyName("engine")]
    public string Engine { get; set; } = string.Empty;

    [JsonPropertyName("provider")]
    public string Provider { get; set; } = string.Empty;

    [JsonPropertyName("fallback")]
    public string Fallback { get; set; } = string.Empty;

    [JsonPropertyName("message")]
    public string Message { get; set; } = string.Empty;
}

public sealed class VoiceTurnDoneEvent
{
    [JsonPropertyName("gen")]
    public ulong Gen { get; set; }

    [JsonPropertyName("hasAudio")]
    public bool HasAudio { get; set; }

    [JsonPropertyName("route")]
    public string Route { get; set; } = string.Empty;

    [JsonPropertyName("level")]
    public string Level { get; set; } = string.Empty;

    [JsonPropertyName("degraded")]
    public bool Degraded { get; set; }
}

public sealed class QuotaItem
{
    [JsonPropertyName("group")]
    public string? Group { get; set; }

    [JsonPropertyName("label")]
    public string Label { get; set; } = string.Empty;

    [JsonPropertyName("percent")]
    public int Percent { get; set; }

    [JsonPropertyName("resetAt")]
    public string ResetAt { get; set; } = string.Empty;

    [JsonPropertyName("resetTimestamp")]
    public string? ResetTimestamp { get; set; }

    [JsonPropertyName("resetIn")]
    public string? ResetIn { get; set; }
}

public sealed class QuotaInfo
{
    [JsonPropertyName("updatedAt")]
    public string UpdatedAt { get; set; } = string.Empty;

    [JsonPropertyName("summary")]
    public string Summary { get; set; } = string.Empty;

    [JsonPropertyName("items")]
    public List<QuotaItem> Items { get; set; } = new();
}

public sealed class ActiveSession
{
    [JsonPropertyName("conversationId")]
    public string ConversationId { get; set; } = string.Empty;

    [JsonPropertyName("agentId")]
    public string? AgentId { get; set; }

    [JsonPropertyName("agentName")]
    public string? AgentName { get; set; }

    [JsonPropertyName("modelName")]
    public string? ModelName { get; set; }

    [JsonPropertyName("cwd")]
    public string? Cwd { get; set; }

    [JsonPropertyName("lastTool")]
    public string? LastTool { get; set; }

    [JsonPropertyName("lastUserInput")]
    public string? LastUserInput { get; set; }

    [JsonPropertyName("approvalSummary")]
    public string? ApprovalSummary { get; set; }

    [JsonPropertyName("status")]
    public string Status { get; set; } = "working";
}

public sealed class CompletedTask
{
    [JsonPropertyName("conversationId")]
    public string ConversationId { get; set; } = string.Empty;

    [JsonPropertyName("agentId")]
    public string? AgentId { get; set; }

    [JsonPropertyName("agentName")]
    public string? AgentName { get; set; }

    [JsonPropertyName("summary")]
    public string Summary { get; set; } = string.Empty;

    [JsonPropertyName("status")]
    public string Status { get; set; } = "done";

    [JsonPropertyName("durationSec")]
    public int DurationSec { get; set; }
}

public sealed class SystemSnapshot
{
    [JsonPropertyName("cpuPercent")]
    public double CpuPercent { get; set; }

    [JsonPropertyName("memPercent")]
    public double MemPercent { get; set; }

    [JsonPropertyName("swapUsedMB")]
    public int SwapUsedMB { get; set; }

    [JsonPropertyName("topProcess")]
    public string? TopProcess { get; set; }

    [JsonPropertyName("thermalState")]
    public string? ThermalState { get; set; }

    [JsonPropertyName("batteryPercent")]
    public int BatteryPercent { get; set; }

    [JsonPropertyName("pluggedIn")]
    public bool? PluggedIn { get; set; }

    [JsonPropertyName("networkOnline")]
    public bool? NetworkOnline { get; set; }

    [JsonPropertyName("inMeeting")]
    public bool InMeeting { get; set; }

    [JsonPropertyName("foregroundApp")]
    public string? ForegroundApp { get; set; }

    [JsonPropertyName("foregroundScene")]
    public string? ForegroundScene { get; set; }

    [JsonPropertyName("mood")]
    public string? Mood { get; set; }
}

public sealed class StateSnapshot
{
    [JsonPropertyName("state")]
    public string State { get; set; } = "idle";

    [JsonPropertyName("bubble")]
    public BubblePayload? Bubble { get; set; }

    [JsonPropertyName("approval")]
    public ApprovalRequest? Approval { get; set; }

    [JsonPropertyName("quota")]
    public QuotaInfo? Quota { get; set; }

    [JsonPropertyName("activeSessions")]
    public List<ActiveSession>? ActiveSessions { get; set; }

    [JsonPropertyName("pendingApprovals")]
    public int PendingApprovals { get; set; }

    [JsonPropertyName("completedTasks")]
    public List<CompletedTask>? CompletedTasks { get; set; }

    [JsonPropertyName("config")]
    public AppConfig? Config { get; set; }

    [JsonPropertyName("moodScore")]
    public int MoodScore { get; set; }

    [JsonPropertyName("systemSnapshot")]
    public SystemSnapshot? SystemSnapshot { get; set; }

    [JsonPropertyName("snoozedCategories")]
    public List<string>? SnoozedCategories { get; set; }

    [JsonPropertyName("showcaseActive")]
    public bool ShowcaseActive { get; set; }

    [JsonPropertyName("showcaseStep")]
    public int ShowcaseStep { get; set; }

    [JsonPropertyName("showcaseTotal")]
    public int ShowcaseTotal { get; set; }
}

public sealed class PackMotionItem
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("emoji")]
    public string? Emoji { get; set; }

    [JsonPropertyName("category")]
    public string? Category { get; set; }

    [JsonPropertyName("memeLine")]
    public string? MemeLine { get; set; }
}

public sealed class PackBaseSize
{
    [JsonPropertyName("width")]
    public int Width { get; set; } = 220;

    [JsonPropertyName("height")]
    public int Height { get; set; } = 220;
}

public sealed class PackAnchor
{
    [JsonPropertyName("bubbleOffsetY")]
    public int BubbleOffsetY { get; set; }
}

public sealed class PackIdleThought
{
    [JsonPropertyName("icon")]
    public string? Icon { get; set; }

    [JsonPropertyName("text")]
    public string Text { get; set; } = string.Empty;

    [JsonPropertyName("prop")]
    public string? Prop { get; set; }
}

public sealed class PackManifest
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("selfName")]
    public string? SelfName { get; set; }

    [JsonPropertyName("characterBio")]
    public string? CharacterBio { get; set; }

    [JsonPropertyName("engine")]
    public string? Engine { get; set; }

    [JsonPropertyName("archetype")]
    public string? Archetype { get; set; }

    [JsonPropertyName("recommendedPersonaId")]
    public string? RecommendedPersonaId { get; set; }

    [JsonPropertyName("recommendedVoiceId")]
    public string? RecommendedVoiceId { get; set; }

    [JsonPropertyName("idleThoughts")]
    public List<PackIdleThought>? IdleThoughts { get; set; }

    [JsonPropertyName("dailyIdlePool")]
    public List<string>? DailyIdlePool { get; set; }

    [JsonPropertyName("motionCatalog")]
    public List<PackMotionItem>? MotionCatalog { get; set; }

    [JsonPropertyName("videos")]
    public Dictionary<string, string>? Videos { get; set; }

    [JsonPropertyName("clipSpeeds")]
    public Dictionary<string, double>? ClipSpeeds { get; set; }

    [JsonPropertyName("animations")]
    public Dictionary<string, List<string>>? Animations { get; set; }

    [JsonPropertyName("tagline")]
    public string? Tagline { get; set; }

    [JsonPropertyName("emoji")]
    public string? Emoji { get; set; }

    [JsonPropertyName("category")]
    public string? Category { get; set; }

    [JsonPropertyName("tags")]
    public List<string>? Tags { get; set; }

    [JsonPropertyName("accent")]
    public List<string>? Accent { get; set; }

    [JsonPropertyName("author")]
    public string? Author { get; set; }

    [JsonPropertyName("defaultScale")]
    public double DefaultScale { get; set; } = 1.0;

    [JsonPropertyName("baseSize")]
    public PackBaseSize? BaseSize { get; set; }

    [JsonPropertyName("anchor")]
    public PackAnchor? Anchor { get; set; }

    [JsonPropertyName("previewUrl")]
    public string? PreviewUrl { get; set; }

    [JsonPropertyName("model")]
    public string? Model { get; set; }

    [JsonPropertyName("modelUrl")]
    public string? ModelUrl { get; set; }

    [JsonPropertyName("states")]
    public Dictionary<string, JsonElement>? States { get; set; }

    [JsonPropertyName("clipAlign")]
    public JsonElement? ClipAlign { get; set; }

    [JsonPropertyName("customization")]
    public JsonElement? Customization { get; set; }
}

public sealed class PackCatalogEntry
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string? Name { get; set; }

    [JsonPropertyName("selfName")]
    public string? SelfName { get; set; }

    [JsonPropertyName("emoji")]
    public string? Emoji { get; set; }

    [JsonPropertyName("tagline")]
    public string? Tagline { get; set; }

    [JsonPropertyName("description")]
    public string? Description { get; set; }

    [JsonPropertyName("engine")]
    public string? Engine { get; set; }

    [JsonPropertyName("motionCount")]
    public int MotionCount { get; set; }

    [JsonPropertyName("defaultBuiltIn")]
    public bool DefaultBuiltIn { get; set; }

    [JsonPropertyName("sizeMB")]
    public double SizeMB { get; set; }

    [JsonPropertyName("previewUrl")]
    public string? PreviewUrl { get; set; }

    [JsonPropertyName("downloadUrl")]
    public string? DownloadUrl { get; set; }

    [JsonPropertyName("installed")]
    public bool Installed { get; set; }

    [JsonPropertyName("aliases")]
    public List<string>? Aliases { get; set; }
}

public sealed class PackCatalogResponse
{
    [JsonPropertyName("version")]
    public int Version { get; set; }

    [JsonPropertyName("releaseTag")]
    public string? ReleaseTag { get; set; }

    [JsonPropertyName("packs")]
    public List<PackCatalogEntry> Packs { get; set; } = new();
}

public sealed class PersonaInfo
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("description")]
    public string Description { get; set; } = string.Empty;

    [JsonPropertyName("defaultVoiceId")]
    public string? DefaultVoiceId { get; set; }

    [JsonPropertyName("defaultEmotion")]
    public string? DefaultEmotion { get; set; }

    [JsonPropertyName("jealousyLevel")]
    public int JealousyLevel { get; set; }

    [JsonPropertyName("sampleLine")]
    public string? SampleLine { get; set; }

    [JsonPropertyName("isCustom")]
    public bool IsCustom { get; set; }
}

public sealed class VoicePreset
{
    [JsonPropertyName("id")]
    public string Id { get; set; } = string.Empty;

    [JsonPropertyName("name")]
    public string Name { get; set; } = string.Empty;

    [JsonPropertyName("tagline")]
    public string? Tagline { get; set; }

    [JsonPropertyName("archetype")]
    public string? Archetype { get; set; }

    [JsonPropertyName("description")]
    public string Description { get; set; } = string.Empty;

    [JsonPropertyName("defaultEmotion")]
    public string? DefaultEmotion { get; set; }

    [JsonPropertyName("speed")]
    public double Speed { get; set; } = 1.0;

    [JsonPropertyName("sampleText")]
    public string? SampleText { get; set; }

    [JsonPropertyName("isCustom")]
    public bool IsCustom { get; set; }
}

public sealed class VoiceRuntimeStatus
{
    [JsonPropertyName("installed")]
    public bool Installed { get; set; }

    [JsonPropertyName("ready")]
    public bool Ready { get; set; }

    [JsonPropertyName("state")]
    public string State { get; set; } = "idle";

    [JsonPropertyName("step")]
    public string Step { get; set; } = string.Empty;

    [JsonPropertyName("progress")]
    public double Progress { get; set; }

    [JsonPropertyName("message")]
    public string Message { get; set; } = string.Empty;

    [JsonPropertyName("error")]
    public string Error { get; set; } = string.Empty;

    [JsonPropertyName("platformBackend")]
    public string PlatformBackend { get; set; } = string.Empty;

    [JsonPropertyName("dataDir")]
    public string? DataDir { get; set; }

    [JsonPropertyName("venvPath")]
    public string? VenvPath { get; set; }

    [JsonPropertyName("modelsDir")]
    public string? ModelsDir { get; set; }

    [JsonPropertyName("diskUsageMB")]
    public double DiskUsageMB { get; set; }

    [JsonPropertyName("modelsDiskUsageMB")]
    public double ModelsDiskUsageMB { get; set; }

    [JsonPropertyName("usingDevVenv")]
    public bool UsingDevVenv { get; set; }

    [JsonPropertyName("processStatus")]
    public string ProcessStatus { get; set; } = "sleeping";

    [JsonPropertyName("processPid")]
    public int ProcessPid { get; set; }

    [JsonPropertyName("processMemMB")]
    public double ProcessMemMB { get; set; }
}

public sealed class ApiActionResult
{
    [JsonPropertyName("ok")]
    public bool Ok { get; set; }

    [JsonPropertyName("message")]
    public string? Message { get; set; }

    [JsonPropertyName("error")]
    public string? Error { get; set; }

    [JsonPropertyName("id")]
    public string? Id { get; set; }

    [JsonPropertyName("degraded")]
    public bool Degraded { get; set; }

    [JsonPropertyName("muted")]
    public bool Muted { get; set; }

    [JsonPropertyName("pack")]
    public PackManifest? Pack { get; set; }
}

public sealed class HotkeyStatus
{
    [JsonPropertyName("shortcut")]
    public string Shortcut { get; set; } = string.Empty;

    [JsonPropertyName("label")]
    public string Label { get; set; } = string.Empty;

    [JsonPropertyName("registered")]
    public bool Registered { get; set; }

    [JsonPropertyName("message")]
    public string Message { get; set; } = string.Empty;
}

public sealed class WindowsSystemMetrics
{
    [JsonPropertyName("cpuPercent")]
    public int CpuPercent { get; set; }

    [JsonPropertyName("memoryPercent")]
    public int MemoryPercent { get; set; }

    [JsonPropertyName("swapUsedMB")]
    public int SwapUsedMB { get; set; }

    [JsonPropertyName("thermalLabel")]
    public string ThermalLabel { get; set; } = "正常";

    [JsonPropertyName("displayCount")]
    public int DisplayCount { get; set; } = 1;

    [JsonPropertyName("hasBattery")]
    public bool HasBattery { get; set; }

    [JsonPropertyName("isCharging")]
    public bool IsCharging { get; set; }

    [JsonPropertyName("isPluggedIn")]
    public bool IsPluggedIn { get; set; } = true;

    [JsonPropertyName("batteryPercent")]
    public int BatteryPercent { get; set; } = 100;

    [JsonPropertyName("isOnline")]
    public bool IsOnline { get; set; } = true;

    [JsonPropertyName("networkType")]
    public string NetworkType { get; set; } = "wifi";

    [JsonPropertyName("inMeeting")]
    public bool InMeeting { get; set; }

    [JsonPropertyName("audioPlaying")]
    public bool AudioPlaying { get; set; }

    [JsonPropertyName("headphonesConnected")]
    public bool HeadphonesConnected { get; set; }

    [JsonPropertyName("activeScene")]
    public string ActiveScene { get; set; } = "idle";

    [JsonPropertyName("activeAppName")]
    public string ActiveAppName { get; set; } = string.Empty;

    [JsonPropertyName("mood")]
    public string Mood { get; set; } = "normal";
}
