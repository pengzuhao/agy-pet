package voiceprovider

import (
	"context"
	"fmt"
	"log"
	"net/http"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

// ProviderRegistry coordinates local-first STT/TTS routing with optional commercial cloud providers
// and automatic fallback to local when cloud calls fail.
type ProviderRegistry struct {
	cfgStore     *config.Store
	local        *LocalProvider
	httpClient   *http.Client
	urlValidator func(string) error
}

// NewRegistry creates a ProviderRegistry defaulting to local MLX voice-engine.
func NewRegistry(cfgStore *config.Store, ttsMgr *tts.Manager, httpClient *http.Client) *ProviderRegistry {
	return NewRegistryWithLocalFunc(cfgStore, func() *tts.Manager { return ttsMgr }, httpClient)
}

// NewRegistryWithLocalFunc creates a ProviderRegistry whose local provider resolves *tts.Manager dynamically.
func NewRegistryWithLocalFunc(cfgStore *config.Store, ttsMgrFn func() *tts.Manager, httpClient *http.Client) *ProviderRegistry {
	if httpClient == nil {
		httpClient = newSafeCloudHTTPClient()
	}
	return &ProviderRegistry{
		cfgStore:     cfgStore,
		local:        NewLocalProviderFunc(ttsMgrFn),
		httpClient:   httpClient,
		urlValidator: ValidateCloudBaseURL,
	}
}

// SetURLValidator overrides cloud URL validation (for unit tests using httptest).
func (r *ProviderRegistry) SetURLValidator(fn func(string) error) {
	if r == nil {
		return
	}
	if fn == nil {
		r.urlValidator = ValidateCloudBaseURL
		return
	}
	r.urlValidator = fn
}

func (r *ProviderRegistry) currentProvidersConfig() model.VoiceProvidersConfig {
	if r == nil || r.cfgStore == nil {
		return model.DefaultVoiceProvidersConfig()
	}
	return r.cfgStore.Get().VoiceProviders
}

func (r *ProviderRegistry) resolveCloudEndpoint(vp model.VoiceProvidersConfig, id string) (model.VoiceProviderEndpointConfig, bool) {
	switch id {
	case model.VoiceProviderVolcengine:
		return vp.Volcengine, true
	case model.VoiceProviderDashScope:
		return vp.DashScope, true
	case model.VoiceProviderDeepgram:
		return vp.Deepgram, true
	case model.VoiceProviderOpenAICompatible:
		return vp.OpenAICompatible, true
	default:
		return model.VoiceProviderEndpointConfig{}, false
	}
}

// Transcribe routes STT to the active provider (local by default).
// If a cloud provider is active and fails while FallbackToLocal is true, transparently falls back to local
// and marks result.Degraded = true.
func (r *ProviderRegistry) Transcribe(ctx context.Context, req STTRequest) (STTResult, error) {
	vp := r.currentProvidersConfig()
	if !vp.CloudEnabled || vp.STTProvider == "" || vp.STTProvider == model.VoiceProviderLocal {
		res, err := r.local.Transcribe(ctx, req)
		if err != nil {
			return res, err
		}
		return normalizeSTTResultFiltering(res, req.Hotwords), nil
	}
	ep, ok := r.resolveCloudEndpoint(vp, vp.STTProvider)
	if !ok {
		if vp.FallbackToLocal {
			res, err := r.local.Transcribe(ctx, req)
			if err != nil {
				return res, err
			}
			res.Degraded = true
			return normalizeSTTResultFiltering(res, req.Hotwords), nil
		}
		return STTResult{}, fmt.Errorf("%w: %s", ErrUnsupportedProvider, vp.STTProvider)
	}
	cloud := newCloudProviderWithValidator(vp.STTProvider, vp.CloudEnabled, ep, r.httpClient, r.urlValidator)
	res, err := cloud.Transcribe(ctx, req)
	if err == nil {
		return normalizeSTTResultFiltering(res, req.Hotwords), nil
	}
	log.Printf("cloud stt provider %s failed (fallbackToLocal=%v): %v", vp.STTProvider, vp.FallbackToLocal, err)
	if !vp.FallbackToLocal {
		return STTResult{}, err
	}
	fallbackRes, fbErr := r.local.Transcribe(ctx, req)
	if fbErr != nil {
		return STTResult{}, fmt.Errorf("cloud stt (%s) failed: %v; local fallback also failed: %w", vp.STTProvider, err, fbErr)
	}
	fallbackRes.Degraded = true
	return normalizeSTTResultFiltering(fallbackRes, req.Hotwords), nil
}

// Synthesize routes TTS to the active provider (local by default) with automatic local fallback on failure.
func (r *ProviderRegistry) Synthesize(ctx context.Context, req TTSRequest) (TTSResult, error) {
	vp := r.currentProvidersConfig()
	if !vp.CloudEnabled || vp.TTSProvider == "" || vp.TTSProvider == model.VoiceProviderLocal {
		return r.local.Synthesize(ctx, req)
	}
	ep, ok := r.resolveCloudEndpoint(vp, vp.TTSProvider)
	if !ok {
		if vp.FallbackToLocal {
			res, err := r.local.Synthesize(ctx, req)
			res.Degraded = true
			return res, err
		}
		return TTSResult{}, fmt.Errorf("%w: %s", ErrUnsupportedProvider, vp.TTSProvider)
	}
	cloud := newCloudProviderWithValidator(vp.TTSProvider, vp.CloudEnabled, ep, r.httpClient, r.urlValidator)
	res, err := cloud.Synthesize(ctx, req)
	if err == nil {
		return res, nil
	}
	log.Printf("cloud tts provider %s failed (fallbackToLocal=%v): %v", vp.TTSProvider, vp.FallbackToLocal, err)
	if !vp.FallbackToLocal {
		return TTSResult{}, err
	}
	fallbackRes, fbErr := r.local.Synthesize(ctx, req)
	if fbErr != nil {
		return TTSResult{}, fmt.Errorf("cloud tts (%s) failed: %v; local fallback also failed: %w", vp.TTSProvider, err, fbErr)
	}
	fallbackRes.Degraded = true
	return fallbackRes, nil
}

// StreamSynthesizePCM streams raw PCM chunks from the active TTS provider with local fallback.
func (r *ProviderRegistry) StreamSynthesizePCM(ctx context.Context, req TTSRequest, onChunk func([]byte) error) (PCMStreamMeta, error) {
	return r.StreamSynthesizePCMWithMeta(ctx, req, nil, onChunk)
}

// StreamSynthesizePCMWithMeta streams raw PCM chunks and invokes onMeta with actual audio format
// metadata immediately before the first audio chunk (falling back to local cleanly when cloud fails).
func (r *ProviderRegistry) StreamSynthesizePCMWithMeta(ctx context.Context, req TTSRequest, onMeta func(PCMStreamMeta), onChunk func([]byte) error) (PCMStreamMeta, error) {
	vp := r.currentProvidersConfig()
	if !vp.CloudEnabled || vp.TTSProvider == "" || vp.TTSProvider == model.VoiceProviderLocal {
		return r.local.StreamSynthesizePCMWithMeta(ctx, req, onMeta, onChunk)
	}
	ep, ok := r.resolveCloudEndpoint(vp, vp.TTSProvider)
	if !ok {
		if vp.FallbackToLocal {
			meta, err := r.local.StreamSynthesizePCMWithMeta(ctx, req, onMeta, onChunk)
			meta.Degraded = true
			return meta, err
		}
		return PCMStreamMeta{}, fmt.Errorf("%w: %s", ErrUnsupportedProvider, vp.TTSProvider)
	}
	cloud := newCloudProviderWithValidator(vp.TTSProvider, vp.CloudEnabled, ep, r.httpClient, r.urlValidator)
	emitted := false
	meta, err := cloud.StreamSynthesizePCMWithMeta(ctx, req, onMeta, func(chunk []byte) error {
		emitted = true
		if onChunk != nil {
			return onChunk(chunk)
		}
		return nil
	})
	if err == nil {
		return meta, nil
	}
	log.Printf("cloud stream tts provider %s failed (emitted=%v fallbackToLocal=%v): %v", vp.TTSProvider, emitted, vp.FallbackToLocal, err)
	if emitted || !vp.FallbackToLocal {
		return meta, err
	}
	fbMeta, fbErr := r.local.StreamSynthesizePCMWithMeta(ctx, req, onMeta, onChunk)
	if fbErr != nil {
		return PCMStreamMeta{}, fmt.Errorf("cloud stream tts (%s) failed: %v; local fallback failed: %w", vp.TTSProvider, err, fbErr)
	}
	fbMeta.Degraded = true
	return fbMeta, nil
}

// ListStatuses returns sanitized status for local + all cloud providers (never exposes raw API keys).
func (r *ProviderRegistry) ListStatuses() ProvidersOverview {
	vp := r.currentProvidersConfig()
	activeSTT := vp.STTProvider
	activeTTS := vp.TTSProvider
	if !vp.CloudEnabled {
		activeSTT = model.VoiceProviderLocal
		activeTTS = model.VoiceProviderLocal
	}
	localReady := r.local != nil && r.local.manager() != nil

	makeCloudStatus := func(id, name string, caps []string, ep model.VoiceProviderEndpointConfig) ProviderStatus {
		hasKey := strings.TrimSpace(ep.APIKey) != ""
		configured := hasKey && strings.TrimSpace(ep.BaseURL) != ""
		if id == model.VoiceProviderVolcengine {
			configured = configured && strings.TrimSpace(ep.AppID) != ""
		}
		return ProviderStatus{
			ID:           id,
			Name:         name,
			Type:         "cloud",
			Capabilities: caps,
			Enabled:      vp.CloudEnabled && ep.Enabled,
			Configured:   configured,
			ActiveSTT:    activeSTT == id,
			ActiveTTS:    activeTTS == id,
			HasKey:       hasKey,
			APIKeyMask:   MaskAPIKey(ep.APIKey),
			BaseURL:      ep.BaseURL,
			AppID:        ep.AppID,
			Model:        ep.Model,
			STTModel:     ep.STTModel,
			TTSModel:     ep.TTSModel,
			VoiceID:      ep.VoiceID,
		}
	}

	providers := []ProviderStatus{
		{
			ID:           model.VoiceProviderLocal,
			Name:         "本地 MLX 语音引擎（Qwen3-ASR + Qwen3-TTS）",
			Type:         "local",
			Capabilities: []string{"stt", "tts"},
			Enabled:      true,
			Configured:   localReady,
			ActiveSTT:    activeSTT == model.VoiceProviderLocal,
			ActiveTTS:    activeTTS == model.VoiceProviderLocal,
			HasKey:       false,
		},
		makeCloudStatus(model.VoiceProviderVolcengine, "火山引擎（Seed-ASR / Seed TTS）", []string{"stt", "tts"}, vp.Volcengine),
		makeCloudStatus(model.VoiceProviderDashScope, "阿里云百炼（Paraformer / CosyVoice v3.5-flash）", []string{"stt", "tts"}, vp.DashScope),
		makeCloudStatus(model.VoiceProviderDeepgram, "Deepgram（Nova STT）", []string{"stt"}, vp.Deepgram),
		makeCloudStatus(model.VoiceProviderOpenAICompatible, "OpenAI-Compatible（自定义云端网关）", []string{"stt", "tts"}, vp.OpenAICompatible),
	}

	return ProvidersOverview{
		CloudEnabled:    vp.CloudEnabled,
		STTProvider:     vp.STTProvider,
		TTSProvider:     vp.TTSProvider,
		FallbackToLocal: vp.FallbackToLocal,
		Providers:       providers,
	}
}

// TestProvider tests connectivity to a specific provider ("local" or cloud id).
// Unconfigured or disabled cloud providers ALWAYS return an explicit error (OK=false), never silent success.
func (r *ProviderRegistry) TestProvider(ctx context.Context, providerID, capability string) TestResult {
	id := strings.ToLower(strings.TrimSpace(providerID))
	capName := strings.ToLower(strings.TrimSpace(capability))
	if capName == "" {
		capName = "both"
	}

	if id == "" || id == model.VoiceProviderLocal {
		start := time.Now()
		if r.local == nil || r.local.manager() == nil {
			return TestResult{OK: false, Provider: model.VoiceProviderLocal, Capability: capName, Error: "local voice manager unavailable"}
		}
		info := r.local.manager().ProcessInfo(ctx)
		return TestResult{
			OK:         true,
			Provider:   model.VoiceProviderLocal,
			Capability: capName,
			LatencyMs:  int(time.Since(start).Milliseconds()),
			Message:    fmt.Sprintf("local engine status=%s", info.Status),
		}
	}

	vp := r.currentProvidersConfig()
	ep, ok := r.resolveCloudEndpoint(vp, id)
	if !ok {
		return TestResult{
			OK:         false,
			Provider:   id,
			Capability: capName,
			Error:      fmt.Sprintf("%v: %s", ErrUnsupportedProvider, id),
		}
	}
	cloud := newCloudProviderWithValidator(id, vp.CloudEnabled, ep, r.httpClient, r.urlValidator)
	return cloud.TestConnectivity(ctx, capName)
}
