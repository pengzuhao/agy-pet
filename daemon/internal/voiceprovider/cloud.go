package voiceprovider

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// CloudProvider implements standard HTTP/SSE adapters for optional commercial cloud voice APIs:
//   - volcengine (Seed-ASR / Seed TTS)
//   - dashscope  (Paraformer / CosyVoice v3.5-flash)
//   - deepgram   (Nova STT)
//   - openai_compatible (/audio/transcriptions & /audio/speech)
//
// Strict guard: never sends any external network request unless cloudEnabled && ep.Enabled && ep.APIKey != "".
type CloudProvider struct {
	id           string
	cloudEnabled bool
	ep           model.VoiceProviderEndpointConfig
	client       *http.Client
}

func newCloudProvider(id string, cloudEnabled bool, ep model.VoiceProviderEndpointConfig, client *http.Client) *CloudProvider {
	if client == nil {
		client = &http.Client{Timeout: 20 * time.Second}
	}
	return &CloudProvider{
		id:           id,
		cloudEnabled: cloudEnabled,
		ep:           ep,
		client:       client,
	}
}

func (c *CloudProvider) ID() string {
	return c.id
}

func (c *CloudProvider) validateReady() error {
	if !c.cloudEnabled {
		return ErrCloudDisabled
	}
	if !c.ep.Enabled {
		return fmt.Errorf("%w: %s", ErrProviderDisabled, c.id)
	}
	if strings.TrimSpace(c.ep.APIKey) == "" {
		return fmt.Errorf("%w: %s apiKey is empty", ErrProviderNotConfig, c.id)
	}
	base := strings.TrimSpace(c.ep.BaseURL)
	if base == "" {
		return fmt.Errorf("%w: %s baseUrl is empty", ErrProviderNotConfig, c.id)
	}
	u, err := url.Parse(base)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return fmt.Errorf("%w: invalid %s baseUrl", ErrProviderNotConfig, c.id)
	}
	if c.id == model.VoiceProviderVolcengine && strings.TrimSpace(c.ep.AppID) == "" {
		return fmt.Errorf("%w: volcengine appId is required", ErrProviderNotConfig)
	}
	return nil
}

// Transcribe dispatches an STT request to the configured cloud provider.
func (c *CloudProvider) Transcribe(ctx context.Context, req STTRequest) (STTResult, error) {
	if err := c.validateReady(); err != nil {
		return STTResult{}, err
	}
	if len(req.Audio) == 0 {
		return STTResult{}, fmt.Errorf("%s stt: empty audio", c.id)
	}

	start := time.Now()
	var (
		text string
		lang string
		err  error
	)
	switch c.id {
	case model.VoiceProviderOpenAICompatible:
		text, lang, err = c.transcribeOpenAICompatible(ctx, req)
	case model.VoiceProviderDeepgram:
		text, lang, err = c.transcribeDeepgram(ctx, req)
	case model.VoiceProviderDashScope:
		text, lang, err = c.transcribeDashScope(ctx, req)
	case model.VoiceProviderVolcengine:
		text, lang, err = c.transcribeVolcengine(ctx, req)
	default:
		return STTResult{}, fmt.Errorf("%w: %s", ErrUnsupportedProvider, c.id)
	}
	if err != nil {
		return STTResult{}, err
	}
	lat := int(time.Since(start).Milliseconds())
	return STTResult{
		OK:        true,
		Text:      strings.TrimSpace(text),
		RawText:   strings.TrimSpace(text),
		Backend:   c.id,
		Engine:    c.id,
		Provider:  c.id,
		Language:  lang,
		LatencyMs: lat,
	}, nil
}

// Synthesize dispatches a TTS request to the configured cloud provider.
func (c *CloudProvider) Synthesize(ctx context.Context, req TTSRequest) (TTSResult, error) {
	if err := c.validateReady(); err != nil {
		return TTSResult{}, err
	}
	if strings.TrimSpace(req.Text) == "" {
		return TTSResult{}, fmt.Errorf("%s tts: empty text", c.id)
	}
	if c.id == model.VoiceProviderDeepgram {
		return TTSResult{}, fmt.Errorf("%w: deepgram tts not supported", ErrUnsupportedCap)
	}

	var (
		wav []byte
		err error
	)
	switch c.id {
	case model.VoiceProviderOpenAICompatible:
		wav, err = c.synthesizeOpenAICompatible(ctx, req)
	case model.VoiceProviderDashScope:
		wav, err = c.synthesizeDashScope(ctx, req)
	case model.VoiceProviderVolcengine:
		wav, err = c.synthesizeVolcengine(ctx, req)
	default:
		return TTSResult{}, fmt.Errorf("%w: %s", ErrUnsupportedProvider, c.id)
	}
	if err != nil {
		return TTSResult{}, err
	}
	if len(wav) == 0 {
		return TTSResult{}, fmt.Errorf("%s tts: empty audio response", c.id)
	}
	return TTSResult{
		WAV:      wav,
		Provider: c.id,
	}, nil
}

// StreamSynthesizePCM streams PCM16 audio from cloud TTS (using native PCM format when supported
// or unwrapping WAV chunks cleanly to 16-bit PCM).
func (c *CloudProvider) StreamSynthesizePCM(ctx context.Context, req TTSRequest, onChunk func([]byte) error) (PCMStreamMeta, error) {
	if err := c.validateReady(); err != nil {
		return PCMStreamMeta{}, err
	}
	if c.id == model.VoiceProviderDeepgram {
		return PCMStreamMeta{}, fmt.Errorf("%w: deepgram tts not supported", ErrUnsupportedCap)
	}
	res, err := c.Synthesize(ctx, req)
	if err != nil {
		return PCMStreamMeta{}, err
	}
	pcm, sr, ch, bits := extractPCMFromWAVOrRaw(res.WAV)
	meta := PCMStreamMeta{
		SampleRate: sr,
		Channels:   ch,
		Bits:       bits,
		Provider:   c.id,
	}
	const chunkSize = 4096
	for off := 0; off < len(pcm); off += chunkSize {
		if ctx.Err() != nil {
			return meta, ctx.Err()
		}
		end := off + chunkSize
		if end > len(pcm) {
			end = len(pcm)
		}
		if onChunk != nil {
			if err := onChunk(pcm[off:end]); err != nil {
				return meta, err
			}
		}
	}
	return meta, nil
}

// TestConnectivity checks provider configuration and performs a lightweight authenticated probe.
// Never silently passes when disabled or unconfigured.
func (c *CloudProvider) TestConnectivity(ctx context.Context, capability string) TestResult {
	start := time.Now()
	if err := c.validateReady(); err != nil {
		return TestResult{
			OK:         false,
			Provider:   c.id,
			Capability: capability,
			Error:      err.Error(),
		}
	}
	if capability == "tts" && c.id == model.VoiceProviderDeepgram {
		return TestResult{
			OK:         false,
			Provider:   c.id,
			Capability: capability,
			Error:      ErrUnsupportedCap.Error(),
		}
	}

	probeURL := strings.TrimRight(c.ep.BaseURL, "/")
	method := http.MethodGet
	var body io.Reader
	switch c.id {
	case model.VoiceProviderOpenAICompatible:
		probeURL += "/models"
	case model.VoiceProviderDeepgram:
		probeURL += "/projects"
	case model.VoiceProviderDashScope:
		probeURL += "/models"
	case model.VoiceProviderVolcengine:
		// Volcengine Seed API: probe lightweight TTS/ASR endpoint with empty/minimal check or HEAD/GET
		probeURL += "/api/v1/tts"
		method = http.MethodPost
		body = bytes.NewReader([]byte(`{}`))
	default:
		return TestResult{OK: false, Provider: c.id, Capability: capability, Error: ErrUnsupportedProvider.Error()}
	}

	tCtx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	httpReq, err := http.NewRequestWithContext(tCtx, method, probeURL, body)
	if err != nil {
		return TestResult{OK: false, Provider: c.id, Capability: capability, Error: "failed to construct probe request"}
	}
	c.applyAuthHeaders(httpReq)
	if method == http.MethodPost {
		httpReq.Header.Set("Content-Type", "application/json")
	}

	resp, err := c.client.Do(httpReq)
	lat := int(time.Since(start).Milliseconds())
	if err != nil {
		return TestResult{
			OK:         false,
			Provider:   c.id,
			Capability: capability,
			LatencyMs:  lat,
			Error:      fmt.Sprintf("network unreachable: %v", err),
		}
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 8192))

	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		return TestResult{
			OK:         false,
			Provider:   c.id,
			Capability: capability,
			LatencyMs:  lat,
			Error:      fmt.Sprintf("authentication failed (HTTP %d)", resp.StatusCode),
		}
	}
	// For Volcengine POST {} probe, 200 or 400 (parameter validation after auth passed) confirms reachable + authenticated.
	if resp.StatusCode >= 200 && resp.StatusCode < 300 || (c.id == model.VoiceProviderVolcengine && resp.StatusCode == http.StatusBadRequest) {
		return TestResult{
			OK:         true,
			Provider:   c.id,
			Capability: capability,
			LatencyMs:  lat,
			Message:    fmt.Sprintf("%s connectivity verified (HTTP %d)", c.id, resp.StatusCode),
		}
	}
	return TestResult{
		OK:         false,
		Provider:   c.id,
		Capability: capability,
		LatencyMs:  lat,
		Error:      fmt.Sprintf("provider returned HTTP %d", resp.StatusCode),
	}
}

func (c *CloudProvider) applyAuthHeaders(req *http.Request) {
	key := strings.TrimSpace(c.ep.APIKey)
	switch c.id {
	case model.VoiceProviderDeepgram:
		req.Header.Set("Authorization", "Token "+key)
	case model.VoiceProviderVolcengine:
		req.Header.Set("Authorization", "Bearer;"+key)
		if appID := strings.TrimSpace(c.ep.AppID); appID != "" {
			req.Header.Set("X-Api-App-Key", appID)
		}
	default:
		req.Header.Set("Authorization", "Bearer "+key)
	}
}

func (c *CloudProvider) transcribeOpenAICompatible(ctx context.Context, req STTRequest) (string, string, error) {
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	fw, err := mw.CreateFormFile("file", "audio.wav")
	if err != nil {
		return "", "", err
	}
	if _, err := fw.Write(req.Audio); err != nil {
		return "", "", err
	}
	mdl := strings.TrimSpace(c.ep.Model)
	if mdl == "" {
		mdl = "whisper-1"
	}
	_ = mw.WriteField("model", mdl)
	if req.Language != "" && req.Language != "auto" {
		_ = mw.WriteField("language", req.Language)
	}
	if len(req.Hotwords) > 0 {
		_ = mw.WriteField("prompt", strings.Join(req.Hotwords, ", "))
	}
	_ = mw.Close()

	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/audio/transcriptions"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, &body)
	if err != nil {
		return "", "", err
	}
	httpReq.Header.Set("Content-Type", mw.FormDataContentType())
	c.applyAuthHeaders(httpReq)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return "", "", fmt.Errorf("openai_compatible stt HTTP %d", resp.StatusCode)
	}
	var parsed struct {
		Text     string `json:"text"`
		Language string `json:"language"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return "", "", err
	}
	return parsed.Text, parsed.Language, nil
}

func (c *CloudProvider) synthesizeOpenAICompatible(ctx context.Context, req TTSRequest) ([]byte, error) {
	mdl := strings.TrimSpace(c.ep.Model)
	if mdl == "" {
		mdl = "tts-1"
	}
	vid := strings.TrimSpace(c.ep.VoiceID)
	if vid == "" {
		vid = "alloy"
	}
	spd := req.Speed
	if spd <= 0 {
		spd = 1.0
	}
	payload, _ := json.Marshal(map[string]any{
		"model":           mdl,
		"input":           req.Text,
		"voice":           vid,
		"speed":           spd,
		"response_format": "wav",
	})
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/audio/speech"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	c.applyAuthHeaders(httpReq)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return nil, fmt.Errorf("openai_compatible tts HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 16<<20))
}

func (c *CloudProvider) transcribeDeepgram(ctx context.Context, req STTRequest) (string, string, error) {
	mdl := strings.TrimSpace(c.ep.Model)
	if mdl == "" {
		mdl = "nova-3"
	}
	q := url.Values{}
	q.Set("model", mdl)
	q.Set("smart_format", "true")
	if req.Language != "" && req.Language != "auto" {
		q.Set("language", req.Language)
	} else {
		q.Set("detect_language", "true")
	}
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/listen?" + q.Encode()
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(req.Audio))
	if err != nil {
		return "", "", err
	}
	ct := req.ContentType
	if ct == "" {
		ct = "audio/wav"
	}
	httpReq.Header.Set("Content-Type", ct)
	c.applyAuthHeaders(httpReq)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return "", "", fmt.Errorf("deepgram stt HTTP %d", resp.StatusCode)
	}
	var parsed struct {
		Results struct {
			Channels []struct {
				DetectedLanguage string `json:"detected_language"`
				Alternatives     []struct {
					Transcript string `json:"transcript"`
				} `json:"alternatives"`
			} `json:"channels"`
		} `json:"results"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return "", "", err
	}
	if len(parsed.Results.Channels) > 0 && len(parsed.Results.Channels[0].Alternatives) > 0 {
		ch := parsed.Results.Channels[0]
		return ch.Alternatives[0].Transcript, ch.DetectedLanguage, nil
	}
	return "", "", nil
}

func (c *CloudProvider) transcribeDashScope(ctx context.Context, req STTRequest) (string, string, error) {
	mdl := strings.TrimSpace(c.ep.Model)
	if mdl == "" {
		mdl = "paraformer-realtime-v2"
	}
	payload, _ := json.Marshal(map[string]any{
		"model": mdl,
		"input": map[string]any{
			"audio": base64.StdEncoding.EncodeToString(req.Audio),
		},
		"parameters": map[string]any{
			"language_hints": []string{"zh", "en"},
			"hotwords":       req.Hotwords,
		},
	})
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/services/audio/asr/transcription"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return "", "", err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	c.applyAuthHeaders(httpReq)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return "", "", fmt.Errorf("dashscope stt HTTP %d", resp.StatusCode)
	}
	var parsed struct {
		Text   string `json:"text"`
		Output struct {
			Text string `json:"text"`
		} `json:"output"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return "", "", err
	}
	if parsed.Output.Text != "" {
		return parsed.Output.Text, "zh", nil
	}
	return parsed.Text, "zh", nil
}

func (c *CloudProvider) synthesizeDashScope(ctx context.Context, req TTSRequest) ([]byte, error) {
	mdl := strings.TrimSpace(c.ep.Model)
	if mdl == "" {
		mdl = "cosyvoice-v3.5-flash"
	}
	vid := strings.TrimSpace(c.ep.VoiceID)
	if vid == "" {
		vid = "longxiaochun"
	}
	spd := req.Speed
	if spd <= 0 {
		spd = 1.0
	}
	payload, _ := json.Marshal(map[string]any{
		"model": mdl,
		"input": map[string]any{
			"text": req.Text,
		},
		"parameters": map[string]any{
			"voice":       vid,
			"format":      "wav",
			"sample_rate": 24000,
			"rate":        spd,
		},
	})
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/services/aigc/multimodal-generation/generation"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	c.applyAuthHeaders(httpReq)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
		return nil, fmt.Errorf("dashscope tts HTTP %d", resp.StatusCode)
	}
	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return nil, err
	}
	if strings.Contains(ct, "application/json") {
		var parsed struct {
			Audio  string `json:"audio"`
			Output struct {
				Audio struct {
					Data string `json:"data"`
				} `json:"audio"`
			} `json:"output"`
		}
		if err := json.Unmarshal(raw, &parsed); err != nil {
			return nil, err
		}
		b64 := parsed.Output.Audio.Data
		if b64 == "" {
			b64 = parsed.Audio
		}
		if b64 == "" {
			return nil, fmt.Errorf("dashscope tts returned empty audio payload")
		}
		return base64.StdEncoding.DecodeString(b64)
	}
	return raw, nil
}

func (c *CloudProvider) transcribeVolcengine(ctx context.Context, req STTRequest) (string, string, error) {
	mdl := strings.TrimSpace(c.ep.Model)
	if mdl == "" {
		mdl = "volc.bigasr.auc_turbo"
	}
	payload, _ := json.Marshal(map[string]any{
		"app": map[string]any{
			"appid": c.ep.AppID,
		},
		"audio": map[string]any{
			"format": "wav",
			"data":   base64.StdEncoding.EncodeToString(req.Audio),
		},
		"request": map[string]any{
			"model_name": mdl,
		},
	})
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/api/v3/auc/bigmodel/recognize/flash"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return "", "", err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	c.applyAuthHeaders(httpReq)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return "", "", fmt.Errorf("volcengine stt HTTP %d", resp.StatusCode)
	}
	var parsed struct {
		Result struct {
			Text string `json:"text"`
		} `json:"result"`
		Text string `json:"text"`
	}
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return "", "", err
	}
	if parsed.Result.Text != "" {
		return parsed.Result.Text, "zh", nil
	}
	return parsed.Text, "zh", nil
}

func (c *CloudProvider) synthesizeVolcengine(ctx context.Context, req TTSRequest) ([]byte, error) {
	vid := strings.TrimSpace(c.ep.VoiceID)
	if vid == "" {
		vid = "zh_female_shuangkuaisisi_moon_bigtts"
	}
	spd := req.Speed
	if spd <= 0 {
		spd = 1.0
	}
	payload, _ := json.Marshal(map[string]any{
		"app": map[string]any{
			"appid":   c.ep.AppID,
			"cluster": "volcano_tts",
		},
		"audio": map[string]any{
			"voice_type":  vid,
			"encoding":    "wav",
			"speed_ratio": spd,
			"rate":        24000,
		},
		"request": map[string]any{
			"text":      req.Text,
			"operation": "query",
		},
	})
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/api/v1/tts"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return nil, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	c.applyAuthHeaders(httpReq)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("volcengine tts HTTP %d", resp.StatusCode)
	}
	var parsed struct {
		Data string `json:"data"`
	}
	if err := json.Unmarshal(raw, &parsed); err == nil && parsed.Data != "" {
		return base64.StdEncoding.DecodeString(parsed.Data)
	}
	if len(raw) >= 12 && string(raw[:4]) == "RIFF" {
		return raw, nil
	}
	return nil, fmt.Errorf("volcengine tts returned unrecognized payload")
}

func extractPCMFromWAVOrRaw(data []byte) (pcm []byte, sampleRate, channels, bits int) {
	sampleRate, channels, bits = 24000, 1, 16
	if len(data) < 44 || string(data[0:4]) != "RIFF" || string(data[8:12]) != "WAVE" {
		return data, sampleRate, channels, bits
	}
	pos := 12
	for pos+8 <= len(data) {
		id := string(data[pos : pos+4])
		size := int(binary.LittleEndian.Uint32(data[pos+4 : pos+8]))
		start := pos + 8
		if start+size > len(data) {
			size = len(data) - start
		}
		if id == "fmt " && size >= 16 {
			channels = int(binary.LittleEndian.Uint16(data[start+2 : start+4]))
			sampleRate = int(binary.LittleEndian.Uint32(data[start+4 : start+8]))
			bits = int(binary.LittleEndian.Uint16(data[start+14 : start+16]))
		} else if id == "data" {
			return data[start : start+size], sampleRate, channels, bits
		}
		step := size
		if step%2 == 1 {
			step++
		}
		pos = start + step
	}
	return data[44:], sampleRate, channels, bits
}
