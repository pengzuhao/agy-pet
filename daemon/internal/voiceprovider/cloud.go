package voiceprovider

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime/multipart"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

var cgnatPrefix = netip.MustParsePrefix("100.64.0.0/10")

// CloudProvider implements standard HTTP adapters for optional commercial cloud voice APIs:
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
	urlValidator func(string) error
}

func newSafeCloudHTTPClient() *http.Client {
	dialer := &net.Dialer{
		Timeout:   10 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	transport := &http.Transport{
		TLSHandshakeTimeout:   10 * time.Second,
		ResponseHeaderTimeout: 20 * time.Second,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			host, port, err := net.SplitHostPort(addr)
			if err != nil {
				return nil, fmt.Errorf("invalid cloud dial address %q: %w", addr, err)
			}
			ips, err := net.DefaultResolver.LookupIPAddr(ctx, host)
			if err != nil {
				return nil, err
			}
			if len(ips) == 0 {
				return nil, fmt.Errorf("cloud host %q resolved to no addresses", host)
			}
			var allowed netip.Addr
			for _, ipAddr := range ips {
				parsed, ok := netip.AddrFromSlice(ipAddr.IP)
				if !ok {
					continue
				}
				parsed = parsed.Unmap()
				if isBlockedCloudIP(parsed) {
					return nil, fmt.Errorf("ssrf blocked: cloud host %q resolved to private/internal IP %s", host, parsed.String())
				}
				if !allowed.IsValid() {
					allowed = parsed
				}
			}
			if !allowed.IsValid() {
				return nil, fmt.Errorf("cloud host %q had no valid public IP", host)
			}
			return dialer.DialContext(ctx, network, net.JoinHostPort(allowed.String(), port))
		},
	}
	return &http.Client{
		Timeout:       25 * time.Second,
		Transport:     transport,
		CheckRedirect: rejectCloudRedirect,
	}
}

func rejectCloudRedirect(_ *http.Request, _ []*http.Request) error {
	return errors.New("cloud voice provider redirects are disabled")
}

func isBlockedCloudIP(addr netip.Addr) bool {
	addr = addr.Unmap()
	if !addr.IsValid() {
		return true
	}
	if addr.IsLoopback() ||
		addr.IsPrivate() ||
		addr.IsLinkLocalUnicast() ||
		addr.IsLinkLocalMulticast() ||
		addr.IsMulticast() ||
		addr.IsUnspecified() ||
		addr.IsInterfaceLocalMulticast() {
		return true
	}
	if cgnatPrefix.Contains(addr) {
		return true
	}
	// Reject IPv4 broadcast 255.255.255.255 and reserved 0.0.0.0/8.
	if addr.Is4() {
		b := addr.As4()
		if b[0] == 0 || (b[0] == 255 && b[1] == 255 && b[2] == 255 && b[3] == 255) {
			return true
		}
	}
	return false
}

// ValidateCloudBaseURL rejects non-http(s) URLs, embedded credentials, loopback hostnames,
// cloud metadata hosts, and any literal loopback/RFC1918/link-local/CGNAT/ULA IP address.
func ValidateCloudBaseURL(raw string) error {
	base := strings.TrimSpace(raw)
	if base == "" {
		return errors.New("baseUrl is empty")
	}
	if strings.ContainsAny(base, " \t\r\n") {
		return errors.New("baseUrl contains whitespace")
	}
	u, err := url.Parse(base)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return errors.New("invalid baseUrl")
	}
	if u.User != nil {
		return errors.New("baseUrl must not contain userinfo")
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return errors.New("baseUrl must not contain query or fragment")
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host == "" {
		return errors.New("empty host")
	}
	if host == "localhost" ||
		strings.HasSuffix(host, ".localhost") ||
		host == "metadata.google.internal" ||
		host == "metadata.goog" ||
		host == "instance-data" {
		return fmt.Errorf("ssrf blocked: host %q is not allowed for cloud voice provider", host)
	}
	if addr, err := netip.ParseAddr(host); err == nil {
		if isBlockedCloudIP(addr) {
			return fmt.Errorf("ssrf blocked: IP %q is not allowed for cloud voice provider", addr.Unmap().String())
		}
	}
	return nil
}

func newCloudProvider(id string, cloudEnabled bool, ep model.VoiceProviderEndpointConfig, client *http.Client) *CloudProvider {
	return newCloudProviderWithValidator(id, cloudEnabled, ep, client, ValidateCloudBaseURL)
}

func newCloudProviderWithValidator(
	id string,
	cloudEnabled bool,
	ep model.VoiceProviderEndpointConfig,
	client *http.Client,
	validator func(string) error,
) *CloudProvider {
	if client == nil {
		client = newSafeCloudHTTPClient()
	} else {
		copied := *client
		if copied.CheckRedirect == nil {
			copied.CheckRedirect = rejectCloudRedirect
		}
		if copied.Timeout <= 0 {
			copied.Timeout = 25 * time.Second
		}
		client = &copied
	}
	if validator == nil {
		validator = ValidateCloudBaseURL
	}
	return &CloudProvider{
		id:           id,
		cloudEnabled: cloudEnabled,
		ep:           ep,
		client:       client,
		urlValidator: validator,
	}
}

func (c *CloudProvider) ID() string {
	return c.id
}

func (c *CloudProvider) resolveSTTModel(fallback string) string {
	if m := strings.TrimSpace(c.ep.STTModel); m != "" {
		return m
	}
	if m := strings.TrimSpace(c.ep.Model); m != "" {
		return m
	}
	return fallback
}

func (c *CloudProvider) resolveTTSModel(fallback string) string {
	if m := strings.TrimSpace(c.ep.TTSModel); m != "" {
		return m
	}
	if m := strings.TrimSpace(c.ep.Model); m != "" {
		return m
	}
	return fallback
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
	validator := c.urlValidator
	if validator == nil {
		validator = ValidateCloudBaseURL
	}
	if err := validator(base); err != nil {
		return fmt.Errorf("%w: invalid %s baseUrl: %v", ErrProviderNotConfig, c.id, err)
	}
	if c.id == model.VoiceProviderVolcengine && strings.TrimSpace(c.ep.AppID) == "" {
		return fmt.Errorf("%w: volcengine appId is required", ErrProviderNotConfig)
	}
	return nil
}

func (c *CloudProvider) formatErrorSnippet(raw []byte) string {
	s := strings.TrimSpace(string(raw))
	if s == "" {
		return ""
	}
	if key := strings.TrimSpace(c.ep.APIKey); key != "" {
		s = strings.ReplaceAll(s, key, "[REDACTED]")
	}
	s = strings.Join(strings.Fields(s), " ")
	rs := []rune(s)
	if len(rs) > 220 {
		s = string(rs[:220]) + "..."
	}
	return s
}

func newCloudReqID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("agypet-%d", time.Now().UnixNano())
	}
	return fmt.Sprintf("%s-%s-%s-%s-%s",
		hex.EncodeToString(b[0:4]),
		hex.EncodeToString(b[4:6]),
		hex.EncodeToString(b[6:8]),
		hex.EncodeToString(b[8:10]),
		hex.EncodeToString(b[10:16]),
	)
}

func ensureWAVBytes(audio []byte, sampleRate int) []byte {
	if len(audio) >= 12 && string(audio[0:4]) == "RIFF" && string(audio[8:12]) == "WAVE" {
		return audio
	}
	if sampleRate <= 0 {
		sampleRate = 16000
	}
	const (
		channels   = 1
		bitsPerSmp = 16
	)
	dataSize := uint32(len(audio))
	byteRate := uint32(sampleRate * channels * (bitsPerSmp / 8))
	blockAlign := uint16(channels * (bitsPerSmp / 8))
	buf := bytes.NewBuffer(make([]byte, 0, 44+len(audio)))
	buf.WriteString("RIFF")
	_ = binary.Write(buf, binary.LittleEndian, uint32(36+dataSize))
	buf.WriteString("WAVE")
	buf.WriteString("fmt ")
	_ = binary.Write(buf, binary.LittleEndian, uint32(16))
	_ = binary.Write(buf, binary.LittleEndian, uint16(1))
	_ = binary.Write(buf, binary.LittleEndian, uint16(channels))
	_ = binary.Write(buf, binary.LittleEndian, uint32(sampleRate))
	_ = binary.Write(buf, binary.LittleEndian, byteRate)
	_ = binary.Write(buf, binary.LittleEndian, blockAlign)
	_ = binary.Write(buf, binary.LittleEndian, uint16(bitsPerSmp))
	buf.WriteString("data")
	_ = binary.Write(buf, binary.LittleEndian, dataSize)
	buf.Write(audio)
	return buf.Bytes()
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
	trimmed := strings.TrimSpace(text)
	if filtered, reason := filterCloudTranscript(trimmed, req.Hotwords); filtered {
		return STTResult{
			OK:           true,
			Text:         "",
			RawText:      "",
			Filtered:     true,
			FilterReason: reason,
			Backend:      c.id,
			Engine:       c.id,
			Provider:     c.id,
			Language:     lang,
			LatencyMs:    lat,
		}, nil
	}
	return STTResult{
		OK:        true,
		Text:      trimmed,
		RawText:   trimmed,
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
	return c.StreamSynthesizePCMWithMeta(ctx, req, nil, onChunk)
}

// StreamSynthesizePCMWithMeta invokes onMeta with actual audio format metadata before emitting PCM chunks.
func (c *CloudProvider) StreamSynthesizePCMWithMeta(ctx context.Context, req TTSRequest, onMeta func(PCMStreamMeta), onChunk func([]byte) error) (PCMStreamMeta, error) {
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
	if sr <= 0 {
		sr = 24000
	}
	if ch <= 0 {
		ch = 1
	}
	if bits <= 0 {
		bits = 16
	}
	meta := PCMStreamMeta{
		SampleRate: sr,
		Channels:   ch,
		Bits:       bits,
		Provider:   c.id,
	}
	if len(pcm) == 0 {
		return meta, fmt.Errorf("%s tts: empty pcm payload", c.id)
	}
	if onMeta != nil {
		onMeta(meta)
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
// Never silently passes when disabled, unconfigured, or failing authentication.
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
	var extraHeaders map[string]string
	switch c.id {
	case model.VoiceProviderOpenAICompatible:
		probeURL += "/models"
	case model.VoiceProviderDeepgram:
		probeURL += "/projects"
	case model.VoiceProviderDashScope:
		probeURL += "/models"
	case model.VoiceProviderVolcengine:
		reqID := newCloudReqID()
		cluster := c.resolveTTSModel("volcano_tts")
		vid := strings.TrimSpace(c.ep.VoiceID)
		if vid == "" {
			vid = "zh_female_shuangkuaisisi_moon_bigtts"
		}
		probePayload, _ := json.Marshal(map[string]any{
			"app": map[string]any{
				"appid":   strings.TrimSpace(c.ep.AppID),
				"token":   strings.TrimSpace(c.ep.APIKey),
				"cluster": cluster,
			},
			"user": map[string]any{
				"uid": "agy-pet",
			},
			"audio": map[string]any{
				"voice_type": vid,
				"encoding":   "wav",
				"rate":       24000,
			},
			"request": map[string]any{
				"reqid":     reqID,
				"text":      "hi",
				"text_type": "plain",
				"operation": "query",
			},
		})
		probeURL += "/api/v1/tts"
		method = http.MethodPost
		body = bytes.NewReader(probePayload)
		extraHeaders = map[string]string{
			"X-Api-Resource-Id": c.resolveSTTModel("volc.bigasr.auc_turbo"),
			"X-Api-Request-Id":  reqID,
		}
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
	for k, v := range extraHeaders {
		httpReq.Header.Set(k, v)
	}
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
	rawBody, _ := io.ReadAll(io.LimitReader(resp.Body, 8192))
	snippet := c.formatErrorSnippet(rawBody)

	if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
		errMsg := fmt.Sprintf("authentication failed (HTTP %d)", resp.StatusCode)
		if snippet != "" {
			errMsg += ": " + snippet
		}
		return TestResult{
			OK:         false,
			Provider:   c.id,
			Capability: capability,
			LatencyMs:  lat,
			Error:      errMsg,
		}
	}

	if resp.StatusCode >= 200 && resp.StatusCode < 300 {
		// Volcengine / DashScope can return HTTP 200 with JSON auth/API error codes.
		if c.id == model.VoiceProviderVolcengine {
			if err := checkVolcengineJSONError(rawBody, snippet); err != nil {
				return TestResult{
					OK:         false,
					Provider:   c.id,
					Capability: capability,
					LatencyMs:  lat,
					Error:      err.Error(),
				}
			}
		} else if c.id == model.VoiceProviderDashScope {
			if err := checkDashScopeJSONError(rawBody, snippet); err != nil {
				return TestResult{
					OK:         false,
					Provider:   c.id,
					Capability: capability,
					LatencyMs:  lat,
					Error:      err.Error(),
				}
			}
		}
		return TestResult{
			OK:         true,
			Provider:   c.id,
			Capability: capability,
			LatencyMs:  lat,
			Message:    fmt.Sprintf("%s connectivity verified (HTTP %d)", c.id, resp.StatusCode),
		}
	}

	errMsg := fmt.Sprintf("provider returned HTTP %d", resp.StatusCode)
	if snippet != "" {
		errMsg += ": " + snippet
	}
	return TestResult{
		OK:         false,
		Provider:   c.id,
		Capability: capability,
		LatencyMs:  lat,
		Error:      errMsg,
	}
}

func checkVolcengineJSONError(raw []byte, snippet string) error {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return nil
	}
	var parsed struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	}
	if err := json.Unmarshal(trimmed, &parsed); err != nil {
		return nil
	}
	// Volcengine TTS uses 3000 for success; 0 means field absent/success.
	if parsed.Code == 0 || parsed.Code == 3000 {
		return nil
	}
	lowMsg := strings.ToLower(parsed.Message)
	if parsed.Code == 3001 || parsed.Code == 3003 || parsed.Code == 3010 || parsed.Code == 401 || parsed.Code == 403 ||
		strings.Contains(lowMsg, "auth") || strings.Contains(lowMsg, "token") || strings.Contains(lowMsg, "unauthorized") || strings.Contains(lowMsg, "forbidden") {
		return fmt.Errorf("authentication failed (volcengine code %d): %s", parsed.Code, snippet)
	}
	return fmt.Errorf("volcengine error code %d: %s", parsed.Code, snippet)
}

func checkDashScopeJSONError(raw []byte, snippet string) error {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return nil
	}
	var parsed struct {
		Code    string `json:"code"`
		Message string `json:"message"`
	}
	if err := json.Unmarshal(trimmed, &parsed); err != nil || strings.TrimSpace(parsed.Code) == "" {
		return nil
	}
	lowCode := strings.ToLower(parsed.Code)
	if strings.Contains(lowCode, "auth") || strings.Contains(lowCode, "key") || strings.Contains(lowCode, "token") || strings.Contains(lowCode, "forbidden") {
		return fmt.Errorf("authentication failed (dashscope %s): %s", parsed.Code, snippet)
	}
	return fmt.Errorf("dashscope error %s: %s", parsed.Code, snippet)
}

func (c *CloudProvider) applyAuthHeaders(req *http.Request) {
	key := strings.TrimSpace(c.ep.APIKey)
	switch c.id {
	case model.VoiceProviderDeepgram:
		req.Header.Set("Authorization", "Token "+key)
	case model.VoiceProviderVolcengine:
		req.Header.Set("Authorization", "Bearer;"+key)
		req.Header.Set("X-Api-Access-Key", key)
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
	if _, err := fw.Write(ensureWAVBytes(req.Audio, req.SampleRate)); err != nil {
		return "", "", err
	}
	mdl := c.resolveSTTModel("gpt-4o-mini-transcribe")
	_ = mw.WriteField("model", mdl)
	if req.Language != "" && req.Language != "auto" {
		_ = mw.WriteField("language", req.Language)
	}
	if prompt := buildBoundedOpenAIPrompt(req.Hotwords); prompt != "" {
		_ = mw.WriteField("prompt", prompt)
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
		if snippet := c.formatErrorSnippet(raw); snippet != "" {
			return "", "", fmt.Errorf("openai_compatible stt HTTP %d: %s", resp.StatusCode, snippet)
		}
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
	mdl := c.resolveTTSModel("gpt-4o-mini-tts")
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
		errRaw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		if snippet := c.formatErrorSnippet(errRaw); snippet != "" {
			return nil, fmt.Errorf("openai_compatible tts HTTP %d: %s", resp.StatusCode, snippet)
		}
		return nil, fmt.Errorf("openai_compatible tts HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 16<<20))
}

func (c *CloudProvider) transcribeDeepgram(ctx context.Context, req STTRequest) (string, string, error) {
	mdl := c.resolveSTTModel("nova-3")
	q := url.Values{}
	q.Set("model", mdl)
	q.Set("smart_format", "true")
	if req.Language != "" && req.Language != "auto" {
		q.Set("language", req.Language)
	} else {
		q.Set("detect_language", "true")
	}
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/listen?" + q.Encode()
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(ensureWAVBytes(req.Audio, req.SampleRate)))
	if err != nil {
		return "", "", err
	}
	ct := req.ContentType
	if ct == "" || strings.Contains(ct, "application/json") || strings.Contains(ct, "audio/pcm") {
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
		if snippet := c.formatErrorSnippet(raw); snippet != "" {
			return "", "", fmt.Errorf("deepgram stt HTTP %d: %s", resp.StatusCode, snippet)
		}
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
	mdl := c.resolveSTTModel("paraformer-realtime-v2")
	wavBytes := ensureWAVBytes(req.Audio, req.SampleRate)
	payload, _ := json.Marshal(map[string]any{
		"model": mdl,
		"input": map[string]any{
			"audio": base64.StdEncoding.EncodeToString(wavBytes),
		},
		"parameters": map[string]any{
			"format":         "wav",
			"sample_rate":    maxInt(req.SampleRate, 16000),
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
		if snippet := c.formatErrorSnippet(raw); snippet != "" {
			return "", "", fmt.Errorf("dashscope stt HTTP %d: %s", resp.StatusCode, snippet)
		}
		return "", "", fmt.Errorf("dashscope stt HTTP %d", resp.StatusCode)
	}
	if err := checkDashScopeJSONError(raw, c.formatErrorSnippet(raw)); err != nil {
		return "", "", err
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
	mdl := c.resolveTTSModel("cosyvoice-v3.5-flash")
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
		errRaw, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		if snippet := c.formatErrorSnippet(errRaw); snippet != "" {
			return nil, fmt.Errorf("dashscope tts HTTP %d: %s", resp.StatusCode, snippet)
		}
		return nil, fmt.Errorf("dashscope tts HTTP %d", resp.StatusCode)
	}
	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return nil, err
	}
	if strings.Contains(ct, "application/json") {
		if err := checkDashScopeJSONError(raw, c.formatErrorSnippet(raw)); err != nil {
			return nil, err
		}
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
	resourceID := c.resolveSTTModel("volc.bigasr.auc_turbo")
	reqID := newCloudReqID()
	wavBytes := ensureWAVBytes(req.Audio, req.SampleRate)
	payload, _ := json.Marshal(map[string]any{
		"app": map[string]any{
			"appid": strings.TrimSpace(c.ep.AppID),
		},
		"user": map[string]any{
			"uid": "agy-pet",
		},
		"audio": map[string]any{
			"format": "wav",
			"data":   base64.StdEncoding.EncodeToString(wavBytes),
		},
		"request": map[string]any{
			"reqid":      reqID,
			"model_name": "bigmodel",
		},
	})
	endpoint := strings.TrimRight(c.ep.BaseURL, "/") + "/api/v3/auc/bigmodel/recognize/flash"
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(payload))
	if err != nil {
		return "", "", err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	c.applyAuthHeaders(httpReq)
	httpReq.Header.Set("X-Api-Resource-Id", resourceID)
	httpReq.Header.Set("X-Api-Request-Id", reqID)
	httpReq.Header.Set("X-Api-Sequence", "-1")

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		if snippet := c.formatErrorSnippet(raw); snippet != "" {
			return "", "", fmt.Errorf("volcengine stt HTTP %d: %s", resp.StatusCode, snippet)
		}
		return "", "", fmt.Errorf("volcengine stt HTTP %d", resp.StatusCode)
	}
	if err := checkVolcengineJSONError(raw, c.formatErrorSnippet(raw)); err != nil {
		return "", "", err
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
	cluster := c.resolveTTSModel("volcano_tts")
	reqID := newCloudReqID()
	payload, _ := json.Marshal(map[string]any{
		"app": map[string]any{
			"appid":   strings.TrimSpace(c.ep.AppID),
			"token":   strings.TrimSpace(c.ep.APIKey),
			"cluster": cluster,
		},
		"user": map[string]any{
			"uid": "agy-pet",
		},
		"audio": map[string]any{
			"voice_type":  vid,
			"encoding":    "wav",
			"speed_ratio": spd,
			"rate":        24000,
		},
		"request": map[string]any{
			"reqid":     reqID,
			"text":      req.Text,
			"text_type": "plain",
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
	httpReq.Header.Set("X-Api-Request-Id", reqID)

	resp, err := c.client.Do(httpReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if resp.StatusCode != http.StatusOK {
		if snippet := c.formatErrorSnippet(raw); snippet != "" {
			return nil, fmt.Errorf("volcengine tts HTTP %d: %s", resp.StatusCode, snippet)
		}
		return nil, fmt.Errorf("volcengine tts HTTP %d", resp.StatusCode)
	}
	if err := checkVolcengineJSONError(raw, c.formatErrorSnippet(raw)); err != nil {
		return nil, err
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

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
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

const (
	maxOpenAIPromptHotwords = 5
	maxOpenAIPromptRunes    = 60
)

// buildBoundedOpenAIPrompt caps hotwords forwarded to OpenAI-compatible Whisper/ASR endpoints
// so a long hotword list never floods the prompt window and triggers silence-echo hallucinations.
func buildBoundedOpenAIPrompt(hotwords []string) string {
	if len(hotwords) == 0 {
		return ""
	}
	seen := make(map[string]struct{}, maxOpenAIPromptHotwords)
	selected := make([]string, 0, maxOpenAIPromptHotwords)
	totalRunes := 0
	for _, raw := range hotwords {
		term := strings.TrimSpace(strings.NewReplacer("\n", " ", "\r", " ", ",", " ", "，", " ").Replace(raw))
		term = strings.Join(strings.Fields(term), " ")
		if term == "" {
			continue
		}
		rc := utf8.RuneCountInString(term)
		if rc == 0 || rc > 24 {
			continue
		}
		key := strings.ToLower(term)
		if _, dup := seen[key]; dup {
			continue
		}
		sep := 0
		if len(selected) > 0 {
			sep = 2 // ", "
		}
		if totalRunes+sep+rc > maxOpenAIPromptRunes {
			break
		}
		seen[key] = struct{}{}
		selected = append(selected, term)
		totalRunes += sep + rc
		if len(selected) >= maxOpenAIPromptHotwords {
			break
		}
	}
	return strings.Join(selected, ", ")
}

var cloudHallucinationExact = map[string]struct{}{
	"谢谢观看":                {},
	"感谢观看":                {},
	"感谢收看":                {},
	"谢谢收看":                {},
	"请不吝点赞":               {},
	"点赞订阅":                {},
	"请点赞订阅":               {},
	"订阅频道":                {},
	"感谢您的观看":              {},
	"谢谢大家的观看":             {},
	"字幕组":                 {},
	"中文字幕":                {},
	"优优独播剧场":              {},
	"明镜与点点":               {},
	"thankyouforwatching": {},
	"thanksforwatching":   {},
	"pleasesubscribe":     {},
	"likeandsubscribe":    {},
	"subtitlesby":         {},
	"captionsby":          {},
	"amaraorg":            {},
	"mbcnews":             {},
	"mbc":                 {},
}

var cloudHallucinationSubstrings = []string{
	"thank you for watching",
	"thanks for watching",
	"subtitles by",
	"captions by",
	"amara.org",
	"优优独播剧场",
	"请不吝点赞",
	"感谢您的观看",
	"谢谢大家的观看",
	"中文字幕组",
}

func normalizeAlnumCJK(s string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(r)
		}
	}
	return b.String()
}

var cloudPromptLeakSubstrings = []string{
	"请用简体中文普通话",
	"逐字忠实转写",
	"中英混说口语",
	"保留英文技术术语",
	"不要转成粤语",
	"不要翻译或改写",
	"没有清晰人声",
	"直接输出空字符串",
	"输出空字符串",
	"绝对不要复述热词",
	"复述热词表",
	"简体中文普通话逐字",
	"转写这段中文",
	"如果没有清晰",
	"output empty string",
	"do not repeat hotwords",
}

var cloudPromptLabelSubstrings = []string{
	"技术热词",
	"热词表",
	"上下文提示",
}

func isCloudPromptLeakHallucination(text string) bool {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return false
	}
	lower := strings.ToLower(trimmed)
	compact := normalizeAlnumCJK(trimmed)
	for _, phrase := range cloudPromptLeakSubstrings {
		if strings.Contains(lower, phrase) {
			return true
		}
		if cp := normalizeAlnumCJK(phrase); cp != "" && strings.Contains(compact, cp) {
			return true
		}
	}
	compactRunes := utf8.RuneCountInString(compact)
	for _, label := range cloudPromptLabelSubstrings {
		idx := strings.Index(lower, label)
		if idx < 0 {
			continue
		}
		if compactRunes <= 28 {
			return true
		}
		rest := strings.TrimLeftFunc(lower[idx+len(label):], unicode.IsSpace)
		if strings.HasPrefix(rest, ":") || strings.HasPrefix(rest, "：") {
			return true
		}
	}
	return false
}

func filterCloudTranscript(text string, hotwords []string) (bool, string) {
	trimmed := strings.TrimSpace(text)
	norm := normalizeAlnumCJK(trimmed)
	if trimmed == "" || norm == "" {
		return true, "empty_transcript"
	}

	if isCloudPromptLeakHallucination(trimmed) {
		return true, "prompt_leak_hallucination"
	}

	if _, hit := cloudHallucinationExact[norm]; hit {
		return true, "hallucination_phrase"
	}
	lower := strings.ToLower(trimmed)
	for _, sub := range cloudHallucinationSubstrings {
		if strings.Contains(lower, sub) {
			return true, "hallucination_phrase"
		}
	}

	if isHotwordEchoHallucination(trimmed, hotwords) {
		return true, "hotword_echo_hallucination"
	}
	return false, ""
}

func isHotwordEchoHallucination(text string, hotwords []string) bool {
	if isCloudPromptLeakHallucination(text) {
		return true
	}
	if len(hotwords) == 0 {
		return false
	}
	hwSet := make(map[string]struct{}, len(hotwords))
	for _, hw := range hotwords {
		if n := normalizeAlnumCJK(hw); n != "" {
			hwSet[n] = struct{}{}
		}
	}
	if len(hwSet) == 0 {
		return false
	}

	// 1) Clause-level check (preserving internal spaces for multi-word hotwords like
	// "Claude 大小姐" or "Gemini 娘"). Blocks >=3 hotword list regurgitation and repeated
	// same-hotword loops (e.g. "DeepSeek, DeepSeek" / "Claude 大小姐，Claude 大小姐"),
	// without rejecting legitimate 1-word pet-name calls or 2-word non-repeated terms.
	rawClauses := strings.FieldsFunc(text, func(r rune) bool {
		return r == ',' || r == '，' || r == '、' || r == ';' || r == '；' || r == '。' || r == '.' || r == '!' || r == '！' || r == '?' || r == '？' || r == ':' || r == '：'
	})
	clauses := make([]string, 0, len(rawClauses))
	allClausesMatch := true
	distinctClauses := make(map[string]struct{}, len(rawClauses))
	for _, rawClause := range rawClauses {
		n := normalizeAlnumCJK(rawClause)
		if n == "" {
			continue
		}
		clauses = append(clauses, n)
		if _, ok := hwSet[n]; ok {
			distinctClauses[n] = struct{}{}
		} else {
			allClausesMatch = false
		}
	}
	if len(clauses) > 0 && allClausesMatch {
		if len(clauses) >= 3 || len(distinctClauses) < len(clauses) {
			return true
		}
		return false
	}

	// 2) Token-level check (handles space-separated repeated loops and >=3 hotword list
	// regurgitation, while preserving legitimate 1-2 non-repeated terms like "GitHub PR").
	segments := strings.FieldsFunc(text, func(r rune) bool {
		return unicode.IsSpace(r) || r == ',' || r == '，' || r == '、' || r == ';' || r == '；' || r == '。' || r == '.' || r == '!' || r == '！' || r == '?' || r == '？' || r == ':' || r == '：'
	})
	totalTokens := 0
	totalRunes := 0
	matchedRunes := 0
	matchedCount := 0
	distinctMatched := make(map[string]struct{}, len(segments))
	for _, seg := range segments {
		n := normalizeAlnumCJK(seg)
		if n == "" {
			continue
		}
		totalTokens++
		rc := utf8.RuneCountInString(n)
		totalRunes += rc
		if _, ok := hwSet[n]; ok {
			matchedRunes += rc
			matchedCount++
			distinctMatched[n] = struct{}{}
		}
	}
	if totalTokens == 0 {
		return false
	}
	if matchedCount == totalTokens {
		return matchedCount >= 3 || len(distinctMatched) < matchedCount
	}
	if len(hwSet) < 3 || totalTokens < 3 || len(distinctMatched) < 3 {
		return false
	}
	if len(distinctMatched) >= 4 && matchedCount*100 >= totalTokens*78 && matchedRunes*100 >= totalRunes*78 {
		return true
	}
	if len(distinctMatched) >= 3 && (totalRunes-matchedRunes) <= 3 && matchedCount*100 >= totalTokens*75 {
		return true
	}
	return false
}

func normalizeSTTResultFiltering(res STTResult, hotwords []string) STTResult {
	if res.Filtered {
		res.OK = true
		res.Text = ""
		res.RawText = ""
		if strings.TrimSpace(res.FilterReason) == "" {
			res.FilterReason = "filtered"
		}
		return res
	}
	if normalizeAlnumCJK(res.Text) == "" {
		res.OK = true
		res.Text = ""
		res.RawText = ""
		res.Filtered = true
		if strings.TrimSpace(res.FilterReason) == "" {
			res.FilterReason = "empty_transcript"
		}
		return res
	}
	return res
}
