package agy

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

const DefaultLSModel = "pro"

var (
	ErrLSNotConnected   = errors.New("antigravity language server not connected")
	ErrInvalidLSAddress = errors.New("antigravity language server address must be a loopback address")
)

// LSContext holds runtime Antigravity Desktop App LS credentials in memory ONLY.
// CSRFToken must never be logged, formatted, or persisted to disk.
type LSContext struct {
	LSAddress string
	csrfToken string
	ProjectID string
}

// String redacts CSRFToken so accidental logging can never leak it.
func (c LSContext) String() string {
	return fmt.Sprintf("LSContext{LSAddress:%q, ProjectID:%q, HasToken:%v}", c.LSAddress, c.ProjectID, c.csrfToken != "")
}

// Dispatcher handles task dispatch exclusively by creating Antigravity Desktop App
// sidebar conversations via ConversationService/CreateConversation.
type Dispatcher struct {
	mu               sync.RWMutex
	lsCtx            LSContext
	lsUnhealthy      bool
	consecutiveAuthF int
	model            string
	httpClient       *http.Client
}

// NewDispatcher initializes a Dispatcher, seeding LS context from process env if present.
func NewDispatcher(_ string, httpClient *http.Client) *Dispatcher {
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 10 * time.Second}
	}
	d := &Dispatcher{
		model:      strings.TrimSpace(os.Getenv("AGYPET_LS_MODEL")),
		httpClient: httpClient,
	}
	envAddr := strings.TrimSpace(os.Getenv("ANTIGRAVITY_LS_ADDRESS"))
	envToken := strings.TrimSpace(os.Getenv("ANTIGRAVITY_CSRF_TOKEN"))
	envProj := strings.TrimSpace(os.Getenv("ANTIGRAVITY_PROJECT_ID"))
	if envAddr != "" && isLoopbackLSAddress(envAddr) {
		d.lsCtx = LSContext{
			LSAddress: envAddr,
			csrfToken: envToken,
			ProjectID: envProj,
		}
	} else if envAddr == "" {
		d.lsCtx = LSContext{
			csrfToken: envToken,
			ProjectID: envProj,
		}
	}
	return d
}

// isLoopbackLSAddress strictly validates that raw resolves to a loopback HTTP(S) host
// (127.0.0.1, ::1, or localhost) with no userinfo, path traversal, query, or fragment.
func isLoopbackLSAddress(raw string) bool {
	raw = strings.TrimSpace(raw)
	if raw == "" || strings.ContainsAny(raw, " \t\r\n") {
		return false
	}
	candidate := raw
	if !strings.Contains(candidate, "://") {
		candidate = "http://" + candidate
	}
	u, err := url.Parse(candidate)
	if err != nil {
		return false
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return false
	}
	if u.User != nil || u.Host == "" || u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	if u.Path != "" && u.Path != "/" {
		return false
	}
	if port := u.Port(); port != "" {
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 {
			return false
		}
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	return host == "127.0.0.1" || host == "::1" || host == "localhost"
}

// UpdateLSContext updates the in-memory LS credentials from hook HTTP headers or /api/ls/connect.
// Non-loopback addresses are rejected to prevent SSRF and CSRF token exfiltration.
// When address changes without a new csrfToken, the previous csrfToken is cleared so old
// credentials are never forwarded to a different endpoint.
// Returns true if the context changed or recovered from an unhealthy state.
func (d *Dispatcher) UpdateLSContext(address, csrfToken, projectID string) bool {
	address = strings.TrimSpace(address)
	csrfToken = strings.TrimSpace(csrfToken)
	projectID = strings.TrimSpace(projectID)
	if address == "" && csrfToken == "" && projectID == "" {
		return false
	}
	if address != "" && !isLoopbackLSAddress(address) {
		log.Printf("rejected non-loopback LS address: %q", address)
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	changed := false
	addressChanged := false
	if address != "" && address != d.lsCtx.LSAddress {
		d.lsCtx.LSAddress = address
		addressChanged = true
		changed = true
	}
	if addressChanged {
		if csrfToken != "" {
			if csrfToken != d.lsCtx.csrfToken {
				d.lsCtx.csrfToken = csrfToken
				changed = true
			}
		} else if d.lsCtx.csrfToken != "" {
			// Clear stale CSRF token when switching to a new LS address without a fresh token.
			d.lsCtx.csrfToken = ""
			changed = true
		}
	} else if csrfToken != "" && csrfToken != d.lsCtx.csrfToken {
		d.lsCtx.csrfToken = csrfToken
		changed = true
	}
	if projectID != "" && projectID != d.lsCtx.ProjectID {
		d.lsCtx.ProjectID = projectID
		changed = true
	}
	if d.lsUnhealthy && d.lsCtx.LSAddress != "" && d.lsCtx.csrfToken != "" && (address != "" || csrfToken != "") {
		d.lsUnhealthy = false
		changed = true
	}
	if address != "" || csrfToken != "" {
		d.consecutiveAuthF = 0
	}
	return changed
}

// LSContextSummary returns a redacted string representation safe for logging.
func (d *Dispatcher) LSContextSummary() string {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return fmt.Sprintf("%s unhealthy=%v", d.lsCtx.String(), d.lsUnhealthy)
}

// SetModel overrides the default model sent to ConversationService/CreateConversation.
// Pass an empty string to fall back to AGYPET_LS_MODEL env var or DefaultLSModel ("pro").
func (d *Dispatcher) SetModel(model string) {
	d.mu.Lock()
	d.model = strings.TrimSpace(model)
	d.mu.Unlock()
}

// Model returns the configured CreateConversation model (explicit field -> AGYPET_LS_MODEL -> "pro").
func (d *Dispatcher) Model() string {
	d.mu.RLock()
	configured := d.model
	d.mu.RUnlock()
	if configured != "" {
		return configured
	}
	if envModel := strings.TrimSpace(os.Getenv("AGYPET_LS_MODEL")); envModel != "" {
		return envModel
	}
	return DefaultLSModel
}

// LSConnected reports whether both LS address and CSRF token are available and not marked stale.
func (d *Dispatcher) LSConnected() bool {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return d.lsCtx.LSAddress != "" && d.lsCtx.csrfToken != "" && !d.lsUnhealthy
}

func (d *Dispatcher) markLSHealthy() {
	d.mu.Lock()
	d.lsUnhealthy = false
	d.consecutiveAuthF = 0
	d.mu.Unlock()
}

func (d *Dispatcher) markLSUnhealthy() {
	d.mu.Lock()
	d.lsUnhealthy = true
	d.mu.Unlock()
}

func (d *Dispatcher) recordPollAuthFailure() {
	d.mu.Lock()
	d.consecutiveAuthF++
	if d.consecutiveAuthF >= 3 {
		d.lsUnhealthy = true
	}
	d.mu.Unlock()
}

type createConvRequest struct {
	ProjectID string             `json:"projectId,omitempty"`
	Title     string             `json:"title,omitempty"`
	Model     string             `json:"model,omitempty"`
	Tags      []string           `json:"tags,omitempty"`
	Prompt    []createConvPrompt `json:"prompt,omitempty"`
}

type createConvPrompt struct {
	Text string `json:"text"`
}

type createConvResponse struct {
	Conversation struct {
		ID string `json:"id"`
	} `json:"conversation"`
	ID string `json:"id"`
}

// CreateConversation calls Antigravity Desktop App's Connect HTTP+JSON endpoint
// `product.v1.ConversationService/CreateConversation` so the task immediately appears
// in the Desktop App sidebar and starts running.
func (d *Dispatcher) CreateConversation(ctx context.Context, title, prompt string) (string, error) {
	d.mu.RLock()
	ls := d.lsCtx
	d.mu.RUnlock()

	if ls.LSAddress == "" || ls.csrfToken == "" {
		return "", ErrLSNotConnected
	}
	if !isLoopbackLSAddress(ls.LSAddress) {
		return "", ErrInvalidLSAddress
	}

	if title == "" {
		title = makeShortTitle(prompt)
	}
	reqBody := createConvRequest{
		ProjectID: ls.ProjectID,
		Title:     title,
		Model:     d.Model(),
		Tags:      []string{"agy-pet"},
		Prompt:    []createConvPrompt{{Text: prompt}},
	}
	rawBody, err := json.Marshal(reqBody)
	if err != nil {
		return "", err
	}

	base := ls.LSAddress
	if !strings.HasPrefix(base, "http://") && !strings.HasPrefix(base, "https://") {
		base = "http://" + base
	}
	endpoint := strings.TrimRight(base, "/") + "/product.v1.ConversationService/CreateConversation"

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(rawBody))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Connect-Protocol-Version", "1")
	req.Header.Set("x-antigravity-csrf-token", ls.csrfToken)

	resp, err := d.httpClient.Do(req)
	if err != nil {
		// Never include CSRF token in error message.
		if !errors.Is(err, context.Canceled) && !errors.Is(err, context.DeadlineExceeded) {
			d.markLSUnhealthy()
		}
		return "", fmt.Errorf("CreateConversation request failed: %w", err)
	}
	defer resp.Body.Close()

	respBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
			d.markLSUnhealthy()
		}
		snippet := strings.TrimSpace(string(respBytes))
		if len(snippet) > 256 {
			snippet = snippet[:256] + "..."
		}
		if snippet != "" {
			return "", fmt.Errorf("CreateConversation returned HTTP %d: %s", resp.StatusCode, snippet)
		}
		return "", fmt.Errorf("CreateConversation returned HTTP %d", resp.StatusCode)
	}

	var parsed createConvResponse
	if err := json.Unmarshal(respBytes, &parsed); err != nil {
		return "", fmt.Errorf("parse CreateConversation response: %w", err)
	}
	d.markLSHealthy()
	convID := parsed.Conversation.ID
	if convID == "" {
		convID = parsed.ID
	}
	return convID, nil
}

type getConvResponse struct {
	Conversation struct {
		ID    string `json:"id"`
		State struct {
			Summary  string `json:"summary"`
			RunState string `json:"runState"`
		} `json:"state"`
	} `json:"conversation"`
	State struct {
		Summary  string `json:"summary"`
		RunState string `json:"runState"`
	} `json:"state"`
}

// GetConversationState queries Antigravity Desktop App's GetConversation endpoint
// to check whether a dispatched conversation has finished (`RUN_STATE_IDLE`).
func (d *Dispatcher) GetConversationState(ctx context.Context, convID string) (runState string, summary string, err error) {
	d.mu.RLock()
	ls := d.lsCtx
	d.mu.RUnlock()

	if ls.LSAddress == "" || ls.csrfToken == "" {
		return "", "", ErrLSNotConnected
	}
	if !isLoopbackLSAddress(ls.LSAddress) {
		return "", "", ErrInvalidLSAddress
	}
	rawBody, err := json.Marshal(map[string]string{"conversationId": convID})
	if err != nil {
		return "", "", err
	}
	base := ls.LSAddress
	if !strings.HasPrefix(base, "http://") && !strings.HasPrefix(base, "https://") {
		base = "http://" + base
	}
	endpoint := strings.TrimRight(base, "/") + "/product.v1.ConversationService/GetConversation"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(rawBody))
	if err != nil {
		return "", "", err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Connect-Protocol-Version", "1")
	req.Header.Set("x-antigravity-csrf-token", ls.csrfToken)

	resp, err := d.httpClient.Do(req)
	if err != nil {
		if !errors.Is(err, context.Canceled) && !errors.Is(err, context.DeadlineExceeded) {
			d.markLSUnhealthy()
		}
		return "", "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
			d.recordPollAuthFailure()
		}
		return "", "", fmt.Errorf("GetConversation returned HTTP %d", resp.StatusCode)
	}
	d.markLSHealthy()
	var parsed getConvResponse
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&parsed); err != nil {
		return "", "", err
	}
	if parsed.Conversation.State.RunState != "" || parsed.Conversation.State.Summary != "" {
		return parsed.Conversation.State.RunState, parsed.Conversation.State.Summary, nil
	}
	return parsed.State.RunState, parsed.State.Summary, nil
}

// LSConversationInfo summarizes a single conversation returned by ConversationService/ListConversations.
type LSConversationInfo struct {
	ID         string
	Title      string
	Summary    string
	RunState   string
	UpdateTime time.Time
}

type listConvsResponse struct {
	Conversations []struct {
		ID          string `json:"id"`
		Annotations struct {
			Title string `json:"title"`
		} `json:"annotations"`
		State struct {
			Summary    string `json:"summary"`
			RunState   string `json:"runState"`
			UpdateTime string `json:"updateTime"`
		} `json:"state"`
	} `json:"conversations"`
}

// ListConversations fetches recent interactive conversations from Antigravity LS
// to reconcile running/completed session counts accurately.
func (d *Dispatcher) ListConversations(ctx context.Context, pageSize int) ([]LSConversationInfo, error) {
	d.mu.RLock()
	ls := d.lsCtx
	d.mu.RUnlock()

	if ls.LSAddress == "" || ls.csrfToken == "" {
		return nil, ErrLSNotConnected
	}
	if !isLoopbackLSAddress(ls.LSAddress) {
		return nil, ErrInvalidLSAddress
	}
	if pageSize <= 0 {
		pageSize = 50
	} else if pageSize > 100 {
		pageSize = 100
	}
	rawBody, err := json.Marshal(map[string]any{
		"pageSize":        pageSize,
		"includeArchived": false,
	})
	if err != nil {
		return nil, err
	}
	base := ls.LSAddress
	if !strings.HasPrefix(base, "http://") && !strings.HasPrefix(base, "https://") {
		base = "http://" + base
	}
	endpoint := strings.TrimRight(base, "/") + "/product.v1.ConversationService/ListConversations"
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(rawBody))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Connect-Protocol-Version", "1")
	req.Header.Set("x-antigravity-csrf-token", ls.csrfToken)

	resp, err := d.httpClient.Do(req)
	if err != nil {
		if !errors.Is(err, context.Canceled) && !errors.Is(err, context.DeadlineExceeded) {
			d.markLSUnhealthy()
		}
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
			d.recordPollAuthFailure()
		}
		return nil, fmt.Errorf("ListConversations returned HTTP %d", resp.StatusCode)
	}
	d.markLSHealthy()
	var parsed listConvsResponse
	if err := json.NewDecoder(io.LimitReader(resp.Body, 2<<20)).Decode(&parsed); err != nil {
		return nil, err
	}
	out := make([]LSConversationInfo, 0, len(parsed.Conversations))
	for _, c := range parsed.Conversations {
		if c.ID == "" {
			continue
		}
		var ut time.Time
		if rawUT := strings.TrimSpace(c.State.UpdateTime); rawUT != "" {
			if t, err := time.Parse(time.RFC3339Nano, rawUT); err == nil {
				ut = t
			}
		}
		out = append(out, LSConversationInfo{
			ID:         c.ID,
			Title:      strings.TrimSpace(c.Annotations.Title),
			Summary:    strings.TrimSpace(c.State.Summary),
			RunState:   strings.TrimSpace(c.State.RunState),
			UpdateTime: ut,
		})
	}
	return out, nil
}

// Dispatch routes a user task exclusively by opening a new Antigravity conversation
// in the Desktop App sidebar (`CreateConversation`). It intentionally never falls back
// to headless `agy -p` CLI execution.
// Returns (route, conversationId, error) where route is "dispatch_app".
func (d *Dispatcher) Dispatch(ctx context.Context, prompt, target string) (string, string, error) {
	d.mu.RLock()
	hasCreds := d.lsCtx.LSAddress != "" && d.lsCtx.csrfToken != ""
	d.mu.RUnlock()

	if !hasCreds {
		log.Printf("dispatch_app aborted: LS not connected (%s); CLI dispatch disabled", d.LSContextSummary())
		return "dispatch_app", "", ErrLSNotConnected
	}

	convID, err := d.CreateConversation(ctx, makeShortTitle(prompt), prompt)
	if err != nil {
		log.Printf("dispatch_app failed (CLI fallback disabled): %v (%s)", err, d.LSContextSummary())
		return "dispatch_app", "", err
	}
	log.Printf("dispatch_app succeeded: convID=%s (%s)", convID, d.LSContextSummary())
	return "dispatch_app", convID, nil
}

func makeShortTitle(prompt string) string {
	s := strings.TrimSpace(prompt)
	s = strings.ReplaceAll(s, "\n", " ")
	runes := []rune(s)
	if len(runes) > 28 {
		return string(runes[:28]) + "…"
	}
	if len(runes) == 0 {
		return "AGY-Pet 语音任务"
	}
	return s
}
