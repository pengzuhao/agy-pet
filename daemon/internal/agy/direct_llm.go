package agy

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const directLLMClientTimeout = 90 * time.Second

// DirectLLMBackend provides an optional direct OpenAI-compatible streaming chat backend
// with immediate ctx.Cancel() support (no lingering subprocess on barge-in).
// Strictly opt-in: never makes any external request unless DirectLLMConfig.Enabled && APIKey != "".
type DirectLLMBackend struct {
	cfgFn  func() model.DirectLLMConfig
	client *http.Client
}

// NewDirectLLMBackend creates an opt-in direct OpenAI-compatible SSE streaming backend.
func NewDirectLLMBackend(cfgFn func() model.DirectLLMConfig, client *http.Client) *DirectLLMBackend {
	if client == nil {
		dialer := &net.Dialer{
			Timeout:   10 * time.Second,
			KeepAlive: 30 * time.Second,
		}
		client = &http.Client{
			Timeout: directLLMClientTimeout,
			Transport: &http.Transport{
				DialContext:           dialer.DialContext,
				TLSHandshakeTimeout:   10 * time.Second,
				ResponseHeaderTimeout: 20 * time.Second,
			},
			CheckRedirect: rejectDirectLLMRedirect,
		}
	} else {
		copied := *client
		if copied.Timeout <= 0 {
			copied.Timeout = directLLMClientTimeout
		}
		if copied.CheckRedirect == nil {
			copied.CheckRedirect = rejectDirectLLMRedirect
		}
		client = &copied
	}
	return &DirectLLMBackend{cfgFn: cfgFn, client: client}
}

func rejectDirectLLMRedirect(_ *http.Request, _ []*http.Request) error {
	return errors.New("direct llm redirects are disabled")
}

func validateDirectLLMBaseURL(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("direct llm baseUrl is empty")
	}
	if strings.ContainsAny(trimmed, " \t\r\n") {
		return "", errors.New("direct llm baseUrl contains whitespace")
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return "", fmt.Errorf("invalid direct llm baseUrl: %w", err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return "", fmt.Errorf("direct llm baseUrl scheme must be http or https, got %q", u.Scheme)
	}
	if u.User != nil {
		return "", errors.New("direct llm baseUrl must not contain userinfo")
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return "", errors.New("direct llm baseUrl must not contain query or fragment")
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	if host == "" {
		return "", errors.New("direct llm baseUrl host is empty")
	}
	// Block cloud metadata hostnames and link-local / unspecified IPs while permitting
	// public endpoints and local OpenAI-compatible runtimes (e.g. Ollama/vLLM on loopback).
	if host == "metadata.google.internal" || host == "metadata.goog" || host == "instance-data" {
		return "", fmt.Errorf("direct llm baseUrl host %q is blocked", host)
	}
	if addr, err := netip.ParseAddr(host); err == nil {
		addr = addr.Unmap()
		if addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() || addr.IsMulticast() || addr.IsUnspecified() {
			return "", fmt.Errorf("direct llm baseUrl IP %q is blocked", addr.String())
		}
	}
	return strings.TrimRight(trimmed, "/"), nil
}

// Enabled reports whether direct streaming LLM is explicitly enabled and configured.
func (d *DirectLLMBackend) Enabled() bool {
	if d == nil || d.cfgFn == nil {
		return false
	}
	cfg := d.cfgFn()
	if !cfg.Enabled || strings.TrimSpace(cfg.APIKey) == "" {
		return false
	}
	_, err := validateDirectLLMBaseURL(cfg.BaseURL)
	return err == nil
}

// SendTurn streams chat completion deltas via SSE and stops immediately on ctx.Cancel().
func (d *DirectLLMBackend) SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	return d.sendChatCompletions(ctx, []any{
		map[string]string{"role": "user", "content": prompt},
	}, onDelta)
}

// SendVisionTurn streams multimodal OpenAI Vision chat completion deltas via SSE using
// pure in-memory base64 data URLs (zero disk writes) and stops immediately on ctx.Cancel().
func (d *DirectLLMBackend) SendVisionTurn(ctx context.Context, prompt string, images []ImageAttachment, onDelta func(delta string)) (string, error) {
	if len(images) == 0 {
		return d.SendTurn(ctx, prompt, onDelta)
	}
	content := make([]map[string]any, 0, 1+len(images))
	content = append(content, map[string]any{
		"type": "text",
		"text": prompt,
	})
	for _, img := range images {
		mime, _, ok := NormalizeImageMIME(img.MIMEType, img.Data)
		if !ok {
			return "", fmt.Errorf("invalid image attachment mime=%q", img.MIMEType)
		}
		dataURL := "data:" + mime + ";base64," + base64.StdEncoding.EncodeToString(img.Data)
		content = append(content, map[string]any{
			"type": "image_url",
			"image_url": map[string]any{
				"url": dataURL,
			},
		})
	}
	return d.sendChatCompletions(ctx, []any{
		map[string]any{
			"role":    "user",
			"content": content,
		},
	}, onDelta)
}

func (d *DirectLLMBackend) sendChatCompletions(ctx context.Context, messages []any, onDelta func(delta string)) (string, error) {
	if d == nil || d.cfgFn == nil {
		return "", errors.New("direct streaming llm disabled")
	}
	cfg := d.cfgFn()
	if !cfg.Enabled || strings.TrimSpace(cfg.APIKey) == "" {
		return "", errors.New("direct streaming llm disabled")
	}
	baseURL, err := validateDirectLLMBaseURL(cfg.BaseURL)
	if err != nil {
		return "", err
	}
	mdl := strings.TrimSpace(cfg.Model)
	if mdl == "" {
		mdl = "gpt-4o-mini"
	}
	body, err := json.Marshal(map[string]any{
		"model":    mdl,
		"stream":   true,
		"messages": messages,
	})
	if err != nil {
		return "", err
	}

	endpoint := baseURL + "/chat/completions"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "text/event-stream")
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(cfg.APIKey))

	resp, err := d.client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		rawErr, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		snippet := strings.TrimSpace(string(rawErr))
		if key := strings.TrimSpace(cfg.APIKey); key != "" {
			snippet = strings.ReplaceAll(snippet, key, "[REDACTED]")
		}
		if rs := []rune(snippet); len(rs) > 200 {
			snippet = string(rs[:200]) + "..."
		}
		if snippet != "" {
			return "", fmt.Errorf("direct llm HTTP %d: %s", resp.StatusCode, snippet)
		}
		return "", fmt.Errorf("direct llm HTTP %d", resp.StatusCode)
	}

	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 0, 16*1024), 1024*1024)
	for scanner.Scan() {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		line := strings.TrimSpace(scanner.Text())
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if data == "" || data == "[DONE]" {
			if data == "[DONE]" {
				break
			}
			continue
		}
		var chunk struct {
			Choices []struct {
				Delta struct {
					Content string `json:"content"`
				} `json:"delta"`
			} `json:"choices"`
		}
		if err := json.Unmarshal([]byte(data), &chunk); err == nil && len(chunk.Choices) > 0 {
			if delta := chunk.Choices[0].Delta.Content; delta != "" && onDelta != nil {
				onDelta(delta)
			}
		}
	}
	if err := scanner.Err(); err != nil && ctx.Err() == nil {
		return "", err
	}
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	return "", nil
}

func (d *DirectLLMBackend) Close() {}
