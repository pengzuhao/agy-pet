package agy

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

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
		client = &http.Client{
			Transport: &http.Transport{
				ResponseHeaderTimeout: 20 * time.Second,
			},
		}
	}
	return &DirectLLMBackend{cfgFn: cfgFn, client: client}
}

// Enabled reports whether direct streaming LLM is explicitly enabled and configured.
func (d *DirectLLMBackend) Enabled() bool {
	if d == nil || d.cfgFn == nil {
		return false
	}
	cfg := d.cfgFn()
	return cfg.Enabled && strings.TrimSpace(cfg.BaseURL) != "" && strings.TrimSpace(cfg.APIKey) != ""
}

// SendTurn streams chat completion deltas via SSE and stops immediately on ctx.Cancel().
func (d *DirectLLMBackend) SendTurn(ctx context.Context, prompt string, onDelta func(delta string)) (string, error) {
	if !d.Enabled() {
		return "", errors.New("direct streaming llm disabled")
	}
	cfg := d.cfgFn()
	mdl := strings.TrimSpace(cfg.Model)
	if mdl == "" {
		mdl = "gpt-4o-mini"
	}
	body, err := json.Marshal(map[string]any{
		"model":  mdl,
		"stream": true,
		"messages": []map[string]string{
			{"role": "user", "content": prompt},
		},
	})
	if err != nil {
		return "", err
	}

	endpoint := strings.TrimRight(strings.TrimSpace(cfg.BaseURL), "/") + "/chat/completions"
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
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4096))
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
