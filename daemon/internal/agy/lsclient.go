package agy

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var (
	ErrLSNotConnected = errors.New("antigravity language server not connected")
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
	mu          sync.RWMutex
	lsCtx       LSContext
	lsUnhealthy bool
	httpClient  *http.Client
	agyBin      string
	cliSeq      atomic.Uint64

	// Optional callbacks for CLI-dispatched background tasks.
	onCLIConvID   func(cliTaskID, realConvID string)
	onCLIComplete func(cliTaskID, realConvID, output, errText string)

	// Optional test hook to override CLI execution.
	cliRunner func(ctx context.Context, prompt string) (string, error)
}

// NewDispatcher initializes a Dispatcher, seeding LS context from process env if present.
func NewDispatcher(agyBin string, httpClient *http.Client) *Dispatcher {
	if agyBin == "" {
		agyBin = "agy"
	}
	if httpClient == nil {
		httpClient = &http.Client{Timeout: 10 * time.Second}
	}
	d := &Dispatcher{
		httpClient: httpClient,
		agyBin:     agyBin,
		lsCtx: LSContext{
			LSAddress: strings.TrimSpace(os.Getenv("ANTIGRAVITY_LS_ADDRESS")),
			csrfToken: strings.TrimSpace(os.Getenv("ANTIGRAVITY_CSRF_TOKEN")),
			ProjectID: strings.TrimSpace(os.Getenv("ANTIGRAVITY_PROJECT_ID")),
		},
	}
	return d
}

// UpdateLSContext updates the in-memory LS credentials from hook HTTP headers or /api/ls/connect.
// Empty values do not erase previously captured non-empty values.
// Returns true if the context changed or recovered from an unhealthy state.
func (d *Dispatcher) UpdateLSContext(address, csrfToken, projectID string) bool {
	address = strings.TrimSpace(address)
	csrfToken = strings.TrimSpace(csrfToken)
	projectID = strings.TrimSpace(projectID)
	if address == "" && csrfToken == "" && projectID == "" {
		return false
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	changed := false
	if address != "" && address != d.lsCtx.LSAddress {
		d.lsCtx.LSAddress = address
		changed = true
	}
	if csrfToken != "" && csrfToken != d.lsCtx.csrfToken {
		d.lsCtx.csrfToken = csrfToken
		changed = true
	}
	if projectID != "" && projectID != d.lsCtx.ProjectID {
		d.lsCtx.ProjectID = projectID
		changed = true
	}
	if d.lsUnhealthy && (address != "" || csrfToken != "") {
		d.lsUnhealthy = false
		changed = true
	}
	return changed
}

// LSContextSummary returns a redacted string representation safe for logging.
func (d *Dispatcher) LSContextSummary() string {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return fmt.Sprintf("%s unhealthy=%v", d.lsCtx.String(), d.lsUnhealthy)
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
	d.mu.Unlock()
}

func (d *Dispatcher) markLSUnhealthy() {
	d.mu.Lock()
	d.lsUnhealthy = true
	d.mu.Unlock()
}

// SetCLIRunner overrides CLI fallback execution (for unit tests).
func (d *Dispatcher) SetCLIRunner(fn func(ctx context.Context, prompt string) (string, error)) {
	d.mu.Lock()
	d.cliRunner = fn
	d.mu.Unlock()
}

// SetCLICallbacks registers lifecycle callbacks for background CLI-dispatched tasks.
func (d *Dispatcher) SetCLICallbacks(
	onConvID func(cliTaskID, realConvID string),
	onComplete func(cliTaskID, realConvID, output, errText string),
) {
	d.mu.Lock()
	d.onCLIConvID = onConvID
	d.onCLIComplete = onComplete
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

	if title == "" {
		title = makeShortTitle(prompt)
	}
	reqBody := createConvRequest{
		ProjectID: ls.ProjectID,
		Title:     title,
		Model:     "pro",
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
		return "", "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", "", fmt.Errorf("GetConversation returned HTTP %d", resp.StatusCode)
	}
	var parsed getConvResponse
	if err := json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&parsed); err != nil {
		return "", "", err
	}
	if parsed.Conversation.State.RunState != "" || parsed.Conversation.State.Summary != "" {
		return parsed.Conversation.State.RunState, parsed.Conversation.State.Summary, nil
	}
	return parsed.State.RunState, parsed.State.Summary, nil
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

// DispatchCLI spawns `agy -p <prompt> --output-format stream-json` in the background.
func (d *Dispatcher) DispatchCLI(ctx context.Context, prompt string) (string, error) {
	d.mu.RLock()
	runner := d.cliRunner
	agyBin := d.agyBin
	onConvID := d.onCLIConvID
	onComplete := d.onCLIComplete
	d.mu.RUnlock()

	if runner != nil {
		return runner(ctx, prompt)
	}

	if _, err := exec.LookPath(agyBin); err != nil {
		return "", fmt.Errorf("agy binary not found (%s): %w", agyBin, err)
	}

	// Bound headless CLI fallback tasks (prevent infinite hangs on network drops or interactive prompts).
	taskCtx, cancelTask := context.WithTimeout(context.Background(), 5*time.Minute)
	cmd := exec.CommandContext(taskCtx, agyBin, "-p", prompt, "--mode", "auto", "--print-timeout", "5m", "--output-format", "stream-json")
	cmd.Stdin = nil
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		cancelTask()
		return "", err
	}
	var stderrBuf limitedBuffer
	stderrBuf.limit = 2048
	cmd.Stderr = &stderrBuf
	if err := cmd.Start(); err != nil {
		cancelTask()
		return "", err
	}

	cliTaskID := fmt.Sprintf("cli-%d", d.cliSeq.Add(1))
	convCh := make(chan string, 1)
	var timedOut atomic.Bool

	go func() {
		defer cancelTask()
		scanner := bufio.NewScanner(stdout)
		scanner.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)

		var realConvID string
		var replyBuf strings.Builder
		var errText string
		sent := false

		for scanner.Scan() {
			line := scanner.Bytes()
			evConvID, textDelta, finalResp, _, evErr := parseStreamJSONEvent(line)
			if evConvID == "" {
				evConvID = extractConversationID(line)
			}
			if evConvID != "" && realConvID == "" {
				realConvID = evConvID
				if !timedOut.Load() && !sent {
					convCh <- realConvID
					sent = true
				} else if onConvID != nil {
					onConvID(cliTaskID, realConvID)
				}
			}
			if textDelta != "" {
				replyBuf.WriteString(textDelta)
			} else if replyBuf.Len() == 0 && finalResp != "" {
				replyBuf.WriteString(finalResp)
			}
			if evErr != nil && errText == "" {
				errText = evErr.Error()
			}
		}
		if !sent {
			close(convCh)
		}

		waitErr := cmd.Wait()
		if waitErr != nil && errText == "" {
			if taskCtx.Err() == context.DeadlineExceeded {
				errText = "CLI 任务超时（超过 5 分钟未返回，可能断网或卡在等待）"
			} else if msg := strings.TrimSpace(stderrBuf.String()); msg != "" {
				errText = fmt.Sprintf("%v: %s", waitErr, msg)
			} else {
				errText = waitErr.Error()
			}
		}
		if errText != "" {
			log.Printf("dispatch_cli finished with error (task=%s conv=%s): %s", cliTaskID, realConvID, errText)
		} else {
			log.Printf("dispatch_cli completed (task=%s conv=%s replyChars=%d)", cliTaskID, realConvID, len([]rune(replyBuf.String())))
		}
		if onComplete != nil {
			onComplete(cliTaskID, realConvID, replyBuf.String(), errText)
		}
	}()

	select {
	case id := <-convCh:
		if id != "" {
			return id, nil
		}
	case <-time.After(300 * time.Millisecond):
		timedOut.Store(true)
	case <-ctx.Done():
		timedOut.Store(true)
	}
	return cliTaskID, nil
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

func extractConversationID(line []byte) string {
	var raw map[string]any
	if err := json.Unmarshal(line, &raw); err != nil {
		return ""
	}
	for _, k := range []string{"conversationId", "conversation_id", "session_id", "sessionId"} {
		if v, ok := raw[k].(string); ok && v != "" {
			return v
		}
	}
	for _, nested := range []string{"init", "step_update", "result"} {
		if sub, ok := raw[nested].(map[string]any); ok {
			for _, k := range []string{"conversationId", "conversation_id", "session_id", "sessionId"} {
				if v, ok := sub[k].(string); ok && v != "" {
					return v
				}
			}
		}
	}
	return ""
}

type limitedBuffer struct {
	mu    sync.Mutex
	buf   bytes.Buffer
	limit int
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	rem := b.limit - b.buf.Len()
	if rem > 0 {
		if len(p) > rem {
			b.buf.Write(p[:rem])
		} else {
			b.buf.Write(p)
		}
	}
	return len(p), nil
}

func (b *limitedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}
