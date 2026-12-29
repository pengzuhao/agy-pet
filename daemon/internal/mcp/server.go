package mcp

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

//go:embed panel.html
var panelHTML string

//go:embed stage-video.js
var stageVideoJS string

const stageVideoPlaceholder = "/*__STAGE_VIDEO_JS__*/"

func renderPanelHTML(raw string) string {
	if strings.Contains(raw, stageVideoPlaceholder) {
		return strings.Replace(raw, stageVideoPlaceholder, stageVideoJS, 1)
	}
	return raw
}

// ComputeHTMLHash returns the 12-char lowercase SHA-256 hex prefix of html.
func ComputeHTMLHash(html string) string {
	if html == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(html))
	return hex.EncodeToString(sum[:])[:12]
}

const (
	PanelResourceURI       = "ui://agy-pet/panel.html"
	MCPAppMimeType         = "text/html;profile=mcp-app"
	DefaultProtocolVersion = "2024-11-05"
	DefaultDaemonURL       = "http://127.0.0.1:17388"
	maxOfflinePreviewBytes = 350 * 1024
	lsReconnectHintText    = "Antigravity LS is currently disconnected; Hooks/MCP work normally. To enable voice sidebar dispatch, run agy-petd connect-ls or /pet-connect inside an Antigravity chat."
)

// Options configures the MCP server (embedded Streamable HTTP or standalone stdio).
type Options struct {
	RepoRoot         string
	DataDir          string
	ConfigPath       string
	ConfigStore      *config.Store
	DaemonURL        string
	Mode             string // "embedded" (in-process HTTP /mcp) or "stdio"
	AuthToken        string
	AuthTokenPath    string
	PackLoader       *packs.Loader
	HTTPClient       *http.Client
	GOOS             string
	RunScript        func(ctx context.Context, scriptPath string) (string, error)
	FindAppBundle    func() string
	OpenApp          func(ctx context.Context, appPath string) error
	OnRequestRestart func()
	OnLifecycle      func(ctx context.Context, action, reason string) (map[string]any, error)
	Logger           *log.Logger
}

// Server implements a pure Go standard library MCP JSON-RPC 2.0 server
// supporting both embedded Streamable HTTP (/mcp) and stdio transports
// with Antigravity MCP App UI support.
type Server struct {
	repoRoot         string
	dataDir          string
	daemonURL        string
	daemonOrigin     string
	mode             string
	goos             string
	authToken        string
	authTokenPath    string
	httpClient       *http.Client
	cfgStore         *config.Store
	packLoader       *packs.Loader
	runScript        func(ctx context.Context, scriptPath string) (string, error)
	findAppBundle    func() string
	openApp          func(ctx context.Context, appPath string) error
	onRequestRestart func()
	lifecycleMu      sync.RWMutex
	onLifecycle      func(ctx context.Context, action, reason string) (map[string]any, error)
	logger           *log.Logger

	writeMu   sync.Mutex
	sseMu     sync.Mutex
	sseSubs   map[chan []byte]struct{}
	sseClosed bool
}

// New constructs an MCP Server instance.
func New(opts Options) (*Server, error) {
	daemonURL := strings.TrimRight(strings.TrimSpace(opts.DaemonURL), "/")
	if daemonURL == "" {
		daemonURL = DefaultDaemonURL
	}
	daemonOrigin := extractOrigin(daemonURL)

	repoRoot := strings.TrimSpace(opts.RepoRoot)
	if repoRoot == "" {
		if cwd, err := os.Getwd(); err == nil {
			repoRoot = cwd
		} else {
			repoRoot = "."
		}
	}

	cfgPath := strings.TrimSpace(opts.ConfigPath)
	if cfgPath == "" {
		if strings.TrimSpace(opts.DataDir) != "" {
			cfgPath = filepath.Join(strings.TrimSpace(opts.DataDir), "config.json")
		} else {
			cfgPath = config.DefaultPath()
		}
	}

	cfgStore := opts.ConfigStore
	if cfgStore == nil {
		var err error
		cfgStore, err = config.NewStore(cfgPath)
		if err != nil {
			return nil, fmt.Errorf("init config store: %w", err)
		}
	}

	mode := strings.ToLower(strings.TrimSpace(opts.Mode))
	if mode == "" {
		mode = "stdio"
	}

	client := opts.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 4 * time.Second}
	}

	goos := strings.TrimSpace(opts.GOOS)
	if goos == "" {
		goos = runtime.GOOS
	}

	logger := opts.Logger
	if logger == nil {
		logger = log.New(os.Stderr, "[agy-pet-mcp] ", log.LstdFlags)
	}

	packLoader := opts.PackLoader
	if packLoader == nil {
		packLoader = packs.NewLoader(repoRoot)
	}

	s := &Server{
		repoRoot:         repoRoot,
		dataDir:          strings.TrimSpace(opts.DataDir),
		daemonURL:        daemonURL,
		daemonOrigin:     daemonOrigin,
		mode:             mode,
		goos:             goos,
		authToken:        strings.TrimSpace(opts.AuthToken),
		authTokenPath:    strings.TrimSpace(opts.AuthTokenPath),
		httpClient:       client,
		cfgStore:         cfgStore,
		packLoader:       packLoader,
		runScript:        opts.RunScript,
		findAppBundle:    opts.FindAppBundle,
		openApp:          opts.OpenApp,
		onRequestRestart: opts.OnRequestRestart,
		onLifecycle:      opts.OnLifecycle,
		logger:           logger,
	}
	if s.runScript == nil {
		s.runScript = s.defaultRunScript
	}
	if s.findAppBundle == nil {
		s.findAppBundle = s.defaultFindAppBundle
	}
	if s.openApp == nil {
		s.openApp = s.defaultOpenApp
	}
	return s, nil
}

// SetLifecycleHandler wires an in-process lifecycle executor (e.g. daemon server.ExecuteLifecycle)
// so embedded /mcp calls handle restart/stop/show_pet directly without a loopback HTTP hop.
func (s *Server) SetLifecycleHandler(fn func(ctx context.Context, action, reason string) (map[string]any, error)) {
	s.lifecycleMu.Lock()
	s.onLifecycle = fn
	s.lifecycleMu.Unlock()
}

func (s *Server) getLifecycleHandler() func(ctx context.Context, action, reason string) (map[string]any, error) {
	s.lifecycleMu.RLock()
	defer s.lifecycleMu.RUnlock()
	return s.onLifecycle
}

func extractOrigin(rawURL string) string {
	u, err := url.Parse(rawURL)
	if err != nil || u.Scheme == "" || u.Host == "" {
		return DefaultDaemonURL
	}
	return u.Scheme + "://" + u.Host
}

// --- JSON-RPC 2.0 Wire Types ---

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	Data    any    `json:"data,omitempty"`
}

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

// ServeStdio reads newline-delimited JSON-RPC 2.0 messages from r and writes responses to w.
func (s *Server) ServeStdio(ctx context.Context, r io.Reader, w io.Writer) error {
	// Best-effort auto-sync if the host IDE injected Antigravity LS env vars into this MCP process.
	go s.syncLSContextFromEnv(ctx)
	reader := bufio.NewReaderSize(r, 64*1024)
	for {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		line, err := reader.ReadBytes('\n')
		if len(bytes.TrimSpace(line)) > 0 {
			respBytes := s.HandleRaw(ctx, line)
			if len(respBytes) > 0 {
				if writeErr := s.writeLine(w, respBytes); writeErr != nil {
					return writeErr
				}
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			return err
		}
	}
}

func (s *Server) writeLine(w io.Writer, payload []byte) error {
	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	if _, err := w.Write(payload); err != nil {
		return err
	}
	_, err := w.Write([]byte("\n"))
	return err
}

// HandleRaw processes a single raw JSON-RPC 2.0 message and returns the encoded response,
// or nil when the input is a notification.
func (s *Server) HandleRaw(ctx context.Context, raw []byte) []byte {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return nil
	}

	var req rpcRequest
	if err := json.Unmarshal(trimmed, &req); err != nil {
		return mustMarshal(rpcResponse{
			JSONRPC: "2.0",
			ID:      json.RawMessage("null"),
			Error:   &rpcError{Code: -32700, Message: "Parse error: " + err.Error()},
		})
	}

	isNotification := len(bytes.TrimSpace(req.ID)) == 0
	if req.Method == "" {
		if isNotification {
			return nil
		}
		return mustMarshal(rpcResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Error:   &rpcError{Code: -32600, Message: "Invalid Request: missing method"},
		})
	}

	// Notifications do not receive a JSON-RPC response.
	if strings.HasPrefix(req.Method, "notifications/") {
		return nil
	}

	result, rpcErr := s.dispatch(ctx, req.Method, req.Params)
	if isNotification {
		return nil
	}
	resp := rpcResponse{
		JSONRPC: "2.0",
		ID:      req.ID,
	}
	if rpcErr != nil {
		resp.Error = rpcErr
	} else {
		resp.Result = result
	}
	return mustMarshal(resp)
}

func mustMarshal(v any) []byte {
	b, err := json.Marshal(v)
	if err != nil {
		return []byte(`{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":"internal marshal error"}}`)
	}
	return b
}

func (s *Server) dispatch(ctx context.Context, method string, params json.RawMessage) (any, *rpcError) {
	switch method {
	case "initialize":
		return s.handleInitialize(params), nil
	case "ping":
		return map[string]any{}, nil
	case "tools/list":
		return map[string]any{"tools": s.toolDefinitions()}, nil
	case "tools/call":
		return s.handleToolsCall(ctx, params)
	case "resources/list":
		return map[string]any{"resources": s.resourceDefinitions()}, nil
	case "resources/read":
		return s.handleResourcesRead(params)
	default:
		return nil, &rpcError{Code: -32601, Message: fmt.Sprintf("Method not found: %s", method)}
	}
}

func (s *Server) handleInitialize(params json.RawMessage) map[string]any {
	var p struct {
		ProtocolVersion string `json:"protocolVersion"`
	}
	if len(params) > 0 {
		_ = json.Unmarshal(params, &p)
	}
	ver := strings.TrimSpace(p.ProtocolVersion)
	if ver == "" {
		ver = DefaultProtocolVersion
	}
	return map[string]any{
		"protocolVersion": ver,
		"capabilities": map[string]any{
			"tools":     map[string]any{},
			"resources": map[string]any{},
		},
		"serverInfo": map[string]any{
			"name":    "agy-pet",
			"version": model.Version,
		},
		"instructions": "AGY Pet desktop & Antigravity companion MCP server. Call pet_open_panel to open the interactive AGY Pet control panel.",
	}
}

func (s *Server) resourceMeta() map[string]any {
	return map[string]any{
		"ui": map[string]any{
			"prefersBorder": false,
			"csp": map[string]any{
				"resourceDomains": []string{s.daemonOrigin},
				"connectDomains":  []string{s.daemonOrigin},
			},
		},
	}
}

func (s *Server) resourceDefinitions() []map[string]any {
	return []map[string]any{
		{
			"uri":         PanelResourceURI,
			"name":        "AGY Pet Control Panel",
			"description": "Interactive MCP App sidebar & global panel for AGY Pet with live 24fps Stacked-Alpha WebGL preview, 6 character packs, motion modes, and macOS desktop launcher.",
			"mimeType":    MCPAppMimeType,
			"_meta":       s.resourceMeta(),
		},
	}
}

func (s *Server) currentPanelHTML() string {
	if customPath := strings.TrimSpace(os.Getenv("AGY_PET_PANEL_HTML")); customPath != "" {
		if data, err := os.ReadFile(customPath); err == nil && len(bytes.TrimSpace(data)) > 0 {
			return renderPanelHTML(string(data))
		}
	}
	return renderPanelHTML(panelHTML)
}

func (s *Server) currentRuntimeInfo() *runtimeInfo {
	mode := s.mode
	if mode == "" {
		mode = "stdio"
	}
	return &runtimeInfo{
		PID:     os.Getpid(),
		Mode:    mode,
		UIHash:  ComputeHTMLHash(s.currentPanelHTML()),
		Version: model.Version,
	}
}

func (s *Server) handleResourcesRead(params json.RawMessage) (any, *rpcError) {
	var p struct {
		URI string `json:"uri"`
	}
	if err := json.Unmarshal(params, &p); err != nil {
		return nil, &rpcError{Code: -32602, Message: "Invalid params: " + err.Error()}
	}
	if strings.TrimSpace(p.URI) != PanelResourceURI {
		return nil, &rpcError{Code: -32602, Message: fmt.Sprintf("Unknown resource URI: %s", p.URI)}
	}
	return map[string]any{
		"contents": []map[string]any{
			{
				"uri":      PanelResourceURI,
				"mimeType": MCPAppMimeType,
				"text":     s.currentPanelHTML(),
				"_meta":    s.resourceMeta(),
			},
		},
	}, nil
}

// --- Tool Definitions ---

func (s *Server) toolDefinitions() []map[string]any {
	appOnlyMeta := map[string]any{
		"ui": map[string]any{
			"visibility": []string{"app"},
		},
	}
	return []map[string]any{
		{
			"name":        "pet_open_panel",
			"title":       "AGY Pet",
			"description": "Open the interactive AGY Pet MCP App control panel (character switcher, 24fps transparent stage, idle motion modes, showcase, and macOS desktop launcher). All arguments are optional.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"packId": map[string]any{
						"type":        "string",
						"description": "Optional character pack ID to switch to before opening the panel.",
					},
				},
				"additionalProperties": false,
			},
			"_meta": map[string]any{
				"ui": map[string]any{
					"resourceUri": PanelResourceURI,
				},
				"com.google.antigravity/ui": map[string]any{
					"entrypoints": []map[string]any{
						{
							"type":                 "aux_pane",
							"title":                "AGY Pet",
							"hideFloatingComposer": true,
						},
						{
							"type":  "global",
							"title": "AGY Pet",
						},
					},
				},
			},
		},
		{
			"name":        "pet_status",
			"title":       "Get AGY Pet Status",
			"description": "Get AGY Pet daemon running status, current character pack, idle/carousel motion mode, Antigravity LS connection status, and available character packs.",
			"inputSchema": map[string]any{
				"type":                 "object",
				"properties":           map[string]any{},
				"additionalProperties": false,
			},
		},
		{
			"name":        "pet_switch_pack",
			"title":       "Switch Pet Character",
			"description": "Switch the active AGY Pet character pack (e.g., gemini-chan, dafeiyu, claude-ojou, gpt-dragon, qwen-chan, grok-chan).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"packId": map[string]any{
						"type":        "string",
						"description": "Target character pack ID.",
					},
				},
				"required":             []string{"packId"},
				"additionalProperties": false,
			},
		},
		{
			"name":        "pet_set_idle_motion",
			"title":       "Set Idle Motion Mode",
			"description": "Configure a character pack's idle animation mode: default (smart idle), pinned (loop one clip), or carousel (cycle selected clips).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"packId": map[string]any{
						"type":        "string",
						"description": "Optional character pack ID; defaults to the currently active pack.",
					},
					"mode": map[string]any{
						"type":        "string",
						"enum":        []string{"default", "pinned", "carousel"},
						"description": "Idle motion playback mode.",
					},
					"pin": map[string]any{
						"type":        "string",
						"description": "Motion clip ID to loop when mode is 'pinned'.",
					},
					"clips": map[string]any{
						"type":        "array",
						"items":       map[string]any{"type": "string"},
						"description": "Ordered list of motion clip IDs when mode is 'carousel'.",
					},
				},
				"required":             []string{"mode"},
				"additionalProperties": false,
			},
		},
		{
			"name":        "pet_play_motion",
			"title":       "Play Pet Motion",
			"description": "Immediately preview a specific animation clip on the running desktop pet.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"clip": map[string]any{
						"type":        "string",
						"description": "Motion clip ID to preview (e.g., eat_gobble, idle, pet, happy_bounce).",
					},
					"label": map[string]any{
						"type":        "string",
						"description": "Optional display label for the clip.",
					},
					"packId": map[string]any{
						"type":        "string",
						"description": "Optional pack ID owning the clip.",
					},
				},
				"required":             []string{"clip"},
				"additionalProperties": false,
			},
		},
		{
			"name":        "pet_toggle_showcase",
			"title":       "Toggle Motion Showcase",
			"description": "Start or stop the full motion showcase cycle on the desktop pet.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"action": map[string]any{
						"type":        "string",
						"enum":        []string{"start", "stop"},
						"description": "Whether to start or stop the showcase.",
					},
					"stepMs": map[string]any{
						"type":        "integer",
						"description": "Optional step duration in milliseconds when starting showcase.",
					},
				},
				"required":             []string{"action"},
				"additionalProperties": false,
			},
		},
		{
			"name":        "pet_launch_desktop",
			"title":       "Control macOS Desktop Pet",
			"description": "Start, stop, or restart the native transparent floating macOS desktop pet via scripts/start.sh and scripts/stop.sh.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"action": map[string]any{
						"type":        "string",
						"enum":        []string{"start", "stop", "restart"},
						"description": "Desktop pet lifecycle action.",
					},
				},
				"required":             []string{"action"},
				"additionalProperties": false,
			},
		},
		{
			"name":        "pet_app_state",
			"title":       "App State Hydration",
			"description": "App-only tool for panel.html to fetch full AGY Pet runtime state, config, companion chat models, and character packs.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"refreshModels": map[string]any{
						"type":        "boolean",
						"description": "When true, bypasses the 10-minute model cache and refreshes available companion chat models.",
					},
				},
				"additionalProperties": false,
			},
			"_meta": appOnlyMeta,
		},
		{
			"name":        "pet_app_update_config",
			"title":       "App Config Update",
			"description": "App-only tool for panel.html to merge a partial configuration patch into AGY Pet (including runtimeMode, companionModel, and the 4 resource service toggles).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"patch": map[string]any{
						"type":        "object",
						"description": "Optional nested ConfigPatch object; top-level ConfigPatch fields are also accepted directly.",
					},
					"packId":               map[string]any{"type": "string"},
					"runtimeMode":          map[string]any{"type": "string", "enum": []string{"eco", "minimal", "super", "custom"}},
					"petWindowEnabled":     map[string]any{"type": "boolean"},
					"ttsEnabled":           map[string]any{"type": "boolean"},
					"sttEnabled":           map[string]any{"type": "boolean"},
					"companionEnabled":     map[string]any{"type": "boolean"},
					"companionModel":       map[string]any{"type": "string"},
					"packIdleMotions":      map[string]any{"type": "object"},
					"packWorkMotions":      map[string]any{"type": "object"},
					"packBusyMotions":      map[string]any{"type": "object"},
					"packMotionPolicies":   map[string]any{"type": "object"},
					"packClipSpeeds":       map[string]any{"type": "object"},
					"motionSpeed":          map[string]any{"type": "string", "enum": []string{"calm", "lively", "fast"}},
					"scale":                map[string]any{"type": "number"},
					"bubbleScale":          map[string]any{"type": "number"},
					"bubbleScaleLinked":    map[string]any{"type": "boolean"},
					"bubbleScaleRatio":     map[string]any{"type": "number"},
					"personaId":            map[string]any{"type": "string"},
					"voiceId":              map[string]any{"type": "string"},
					"chatterLevel":         map[string]any{"type": "string"},
					"autoMatchPackPersona": map[string]any{"type": "boolean"},
					"antiScreenshare":      map[string]any{"type": "boolean"},
					"autonomousLife":       map[string]any{"type": "boolean"},
					"patrolEnabled":        map[string]any{"type": "boolean"},
					"topPillMode":          map[string]any{"type": "string"},
				},
				"additionalProperties": true,
			},
			"_meta": appOnlyMeta,
		},
		{
			"name":        "pet_app_lifecycle",
			"title":       "AGY Pet Lifecycle Control",
			"description": "App-only tool for panel.html to restart AGY Pet, completely stop AGY Pet, or show/unhide the desktop pet window.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"action": map[string]any{
						"type":        "string",
						"enum":        []string{"restart", "stop", "show_pet"},
						"description": "Lifecycle action: restart, stop, or show_pet.",
					},
					"clientUiHash": map[string]any{
						"type":        "string",
						"description": "Optional currently loaded panel.html SHA-256 hash prefix for UI update detection on restart.",
					},
				},
				"required":             []string{"action"},
				"additionalProperties": false,
			},
			"_meta": appOnlyMeta,
		},
	}
}

// --- Tool Call Handling ---

type toolCallParams struct {
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

type toolResult struct {
	Content           []toolContent `json:"content"`
	StructuredContent any           `json:"structuredContent,omitempty"`
	IsError           bool          `json:"isError,omitempty"`
}

type toolContent struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

func okResult(text string, structured any) toolResult {
	return toolResult{
		Content:           []toolContent{{Type: "text", Text: text}},
		StructuredContent: structured,
	}
}

func errResult(text string, structured any) toolResult {
	return toolResult{
		Content:           []toolContent{{Type: "text", Text: text}},
		StructuredContent: structured,
		IsError:           true,
	}
}

func (s *Server) handleToolsCall(ctx context.Context, rawParams json.RawMessage) (any, *rpcError) {
	var p toolCallParams
	if err := json.Unmarshal(rawParams, &p); err != nil {
		return nil, &rpcError{Code: -32602, Message: "Invalid params: " + err.Error()}
	}
	if strings.TrimSpace(p.Name) == "" {
		return nil, &rpcError{Code: -32602, Message: "Invalid params: tool name is required"}
	}
	args := p.Arguments
	if len(bytes.TrimSpace(args)) == 0 || bytes.Equal(bytes.TrimSpace(args), []byte("null")) {
		args = json.RawMessage(`{}`)
	}

	switch p.Name {
	case "pet_open_panel":
		return s.toolOpenPanel(ctx, args), nil
	case "pet_status":
		return s.toolStatus(ctx), nil
	case "pet_switch_pack":
		return s.toolSwitchPack(ctx, args), nil
	case "pet_set_idle_motion":
		return s.toolSetIdleMotion(ctx, args), nil
	case "pet_play_motion":
		return s.toolPlayMotion(ctx, args), nil
	case "pet_toggle_showcase":
		return s.toolToggleShowcase(ctx, args), nil
	case "pet_launch_desktop":
		return s.toolLaunchDesktop(ctx, args), nil
	case "pet_app_state":
		return s.toolAppState(ctx, args), nil
	case "pet_app_update_config":
		return s.toolAppUpdateConfig(ctx, args), nil
	case "pet_app_lifecycle":
		return s.toolAppLifecycle(ctx, args), nil
	default:
		return nil, &rpcError{Code: -32602, Message: fmt.Sprintf("Unknown tool: %s", p.Name)}
	}
}

// --- Structured Panel / Status Models ---

type packSummary struct {
	ID            string                 `json:"id"`
	Name          string                 `json:"name"`
	SelfName      string                 `json:"selfName,omitempty"`
	CharacterBio  string                 `json:"characterBio,omitempty"`
	Tagline       string                 `json:"tagline,omitempty"`
	Emoji         string                 `json:"emoji,omitempty"`
	Category      string                 `json:"category,omitempty"`
	Tags          []string               `json:"tags,omitempty"`
	Engine        string                 `json:"engine,omitempty"`
	Accent        []string               `json:"accent,omitempty"`
	PreviewURL    string                 `json:"previewUrl,omitempty"`
	DailyIdlePool []string               `json:"dailyIdlePool,omitempty"`
	MotionCatalog []model.PackMotionItem `json:"motionCatalog,omitempty"`
	Videos        map[string]string      `json:"videos,omitempty"`
	ClipSpeeds    map[string]float64     `json:"clipSpeeds,omitempty"`
	Animations    map[string][]string    `json:"animations,omitempty"`
	ClipAlign     json.RawMessage        `json:"clipAlign,omitempty"`
}

type idleMotionSummary struct {
	PackID string   `json:"packId"`
	Mode   string   `json:"mode"`
	Pin    string   `json:"pin,omitempty"`
	Clips  []string `json:"clips,omitempty"`
}

type runtimeInfo struct {
	PID     int    `json:"pid"`
	Mode    string `json:"mode"`
	UIHash  string `json:"uiHash"`
	Version string `json:"version"`
}

type panelStatePayload struct {
	DaemonOnline              bool                           `json:"daemonOnline"`
	DaemonURL                 string                         `json:"daemonUrl"`
	Platform                  string                         `json:"platform"`
	LSConnected               bool                           `json:"lsConnected"`
	LSReconnectHint           string                         `json:"ls_reconnect_hint,omitempty"`
	RuntimeMode               string                         `json:"runtimeMode"`
	TTSStatus                 string                         `json:"ttsStatus"`
	STTStatus                 string                         `json:"sttStatus"`
	CompanionStatus           string                         `json:"companionStatus"`
	RealtimeVoiceProvider     string                         `json:"realtimeVoiceProvider"`
	PetWindowEnabled          bool                           `json:"petWindowEnabled"`
	State                     model.PetState                 `json:"state"`
	ShowcaseActive            bool                           `json:"showcaseActive"`
	RunningTasks              int                            `json:"runningTasks"`
	CompletedTasks            int                            `json:"completedTasks"`
	ActiveSessions            []model.ActiveSession          `json:"activeSessions,omitempty"`
	Config                    model.Config                   `json:"config"`
	CompanionModels           *model.CompanionModelsResponse `json:"companionModels,omitempty"`
	CurrentPack               *packSummary                   `json:"currentPack,omitempty"`
	IdleMotion                idleMotionSummary              `json:"idleMotion"`
	Packs                     []packSummary                  `json:"packs"`
	CurrentPackPreviewDataURL string                         `json:"currentPackPreviewDataUrl,omitempty"`
	Runtime                   *runtimeInfo                   `json:"runtime,omitempty"`
}

func summarizePack(m model.PackManifest) packSummary {
	return packSummary{
		ID:            m.ID,
		Name:          m.Name,
		SelfName:      m.SelfName,
		CharacterBio:  m.CharacterBio,
		Tagline:       m.Tagline,
		Emoji:         m.Emoji,
		Category:      m.Category,
		Tags:          m.Tags,
		Engine:        m.Engine,
		Accent:        m.Accent,
		PreviewURL:    m.PreviewURL,
		DailyIdlePool: m.DailyIdlePool,
		MotionCatalog: m.MotionCatalog,
		Videos:        m.Videos,
		ClipSpeeds:    m.ClipSpeeds,
		Animations:    m.Animations,
	}
}

func resolveIdleMotion(cfg model.Config, packID string) idleMotionSummary {
	if cfg.PackIdleMotions != nil {
		if entry, ok := cfg.PackIdleMotions[packID]; ok {
			mode := strings.ToLower(strings.TrimSpace(entry.Mode))
			if mode == "pinned" && strings.TrimSpace(entry.Pin) != "" {
				return idleMotionSummary{PackID: packID, Mode: "pinned", Pin: entry.Pin, Clips: entry.Clips}
			}
			if mode == "carousel" && len(entry.Clips) > 0 {
				return idleMotionSummary{PackID: packID, Mode: "carousel", Pin: entry.Pin, Clips: entry.Clips}
			}
		}
	}
	return idleMotionSummary{PackID: packID, Mode: "default"}
}

func (s *Server) buildPanelPayload(ctx context.Context, includeOfflinePreview bool) panelStatePayload {
	return s.buildPanelPayloadWithOptions(ctx, includeOfflinePreview, false, false)
}

func (s *Server) buildPanelPayloadWithOptions(ctx context.Context, includeOfflinePreview bool, includeModels bool, refreshModels bool) panelStatePayload {
	health, online := s.fetchHealth(ctx)

	var (
		cfg            model.Config
		petState       = model.StateIdle
		showcaseActive bool
		runningTasks   int
		completedTasks int
		activeSessions []model.ActiveSession
		rawPacks       []model.PackManifest
	)

	if online {
		if snap, err := s.fetchState(ctx); err == nil {
			cfg = snap.Config
			petState = snap.State
			showcaseActive = snap.ShowcaseActive
			activeSessions = snap.ActiveSessions
			runningTasks = len(snap.ActiveSessions)
			completedTasks = len(snap.CompletedTasks)
		} else {
			cfg = s.cfgStore.Get()
		}
		if livePacks, err := s.fetchDaemonPacks(ctx); err == nil {
			rawPacks = livePacks
		} else {
			rawPacks = s.packLoader.List()
		}
	} else {
		cfg = s.cfgStore.Get()
		rawPacks = s.packLoader.List()
	}

	// Ensure packId points to an available pack when packs exist on disk.
	if len(rawPacks) > 0 {
		found := false
		for _, p := range rawPacks {
			if p.ID == cfg.PackID {
				found = true
				break
			}
		}
		if !found {
			cfg.PackID = s.packLoader.ResolveValidPackID(cfg.PackID)
			if cfg.PackID == "" {
				cfg.PackID = rawPacks[0].ID
			}
		}
	}

	summaries := make([]packSummary, 0, len(rawPacks))
	var current *packSummary
	for _, p := range rawPacks {
		sum := summarizePack(p)
		if ca := s.readPackClipAlign(p.ID); len(ca) > 0 {
			sum.ClipAlign = ca
		}
		summaries = append(summaries, sum)
		if p.ID == cfg.PackID {
			cp := sum
			current = &cp
		}
	}
	if current == nil && len(summaries) > 0 {
		cp := summaries[0]
		current = &cp
	}

	ttsStatus := health.TTSStatus
	sttStatus := health.STTStatus
	companionStatus := health.CompanionStatus
	runtimeMode := cfg.RuntimeMode
	if runtimeMode == "" {
		runtimeMode = health.RuntimeMode
	}
	if !online {
		ttsStatus = "offline"
		sttStatus = "offline"
		companionStatus = "offline"
	} else {
		if ttsStatus == "" {
			if !cfg.TTSEnabled {
				ttsStatus = "disabled"
			} else {
				ttsStatus = "sleeping"
			}
		}
		if sttStatus == "" {
			if !cfg.STTEnabled {
				sttStatus = "disabled"
			} else {
				sttStatus = "sleeping"
			}
		}
		if companionStatus == "" {
			if !cfg.CompanionEnabled {
				companionStatus = "disabled"
			} else {
				companionStatus = "sleeping"
			}
		}
	}

	rtInfo := s.currentRuntimeInfo()
	if online && health.PID > 0 && s.mode != "embedded" {
		rtInfo.PID = health.PID
	}

	lsConnected := online && health.LSConnected
	lsReconnectHint := ""
	if !lsConnected {
		lsReconnectHint = lsReconnectHintText
	}

	// Always sanitize config before exposing in MCP payloads (covers offline & fallback paths).
	cfg = config.SanitizeForClient(cfg)

	payload := panelStatePayload{
		DaemonOnline:          online,
		DaemonURL:             s.daemonURL,
		Platform:              s.goos,
		LSConnected:           lsConnected,
		LSReconnectHint:       lsReconnectHint,
		RuntimeMode:           runtimeMode,
		TTSStatus:             ttsStatus,
		STTStatus:             sttStatus,
		CompanionStatus:       companionStatus,
		RealtimeVoiceProvider: model.NormalizeRealtimeVoiceProvider(cfg.RealtimeVoiceProvider),
		PetWindowEnabled:      cfg.PetWindowEnabled,
		State:                 petState,
		ShowcaseActive:        showcaseActive,
		RunningTasks:          runningTasks,
		CompletedTasks:        completedTasks,
		ActiveSessions:        activeSessions,
		Config:                cfg,
		CurrentPack:           current,
		IdleMotion:            resolveIdleMotion(cfg, cfg.PackID),
		Packs:                 summaries,
		Runtime:               rtInfo,
	}

	if includeOfflinePreview && !online && current != nil {
		if dataURL := s.readOfflinePreviewDataURL(current.ID); dataURL != "" {
			payload.CurrentPackPreviewDataURL = dataURL
		}
	}
	if includeModels {
		payload.CompanionModels = s.resolveCompanionModels(ctx, online, cfg.CompanionModel, refreshModels)
	}
	return payload
}

func (s *Server) resolveCompanionModels(ctx context.Context, online bool, currentModel string, refresh bool) *model.CompanionModelsResponse {
	if online {
		if resp, err := s.fetchCompanionModels(ctx, refresh); err == nil && resp != nil && len(resp.Models) > 0 {
			return resp
		}
	}
	cur := strings.TrimSpace(currentModel)
	eff := cur
	if eff == "" {
		eff = agy.DefaultCompanionModelID
	}
	return &model.CompanionModelsResponse{
		OK:             true,
		CurrentModel:   cur,
		EffectiveModel: eff,
		Source:         "fallback",
		Models:         agy.DefaultFallbackCompanionModels(),
	}
}

func (s *Server) readPackClipAlign(packID string) json.RawMessage {
	if s.packLoader == nil || strings.TrimSpace(packID) == "" {
		return nil
	}
	absPath, err := s.packLoader.ResolveAsset(packID, "pack.json")
	if err != nil {
		return nil
	}
	data, err := os.ReadFile(absPath)
	if err != nil {
		return nil
	}
	var partial struct {
		ClipAlign json.RawMessage `json:"clipAlign"`
	}
	if err := json.Unmarshal(data, &partial); err != nil {
		return nil
	}
	trimmed := bytes.TrimSpace(partial.ClipAlign)
	if len(trimmed) == 0 || bytes.Equal(trimmed, []byte("null")) {
		return nil
	}
	return trimmed
}

func (s *Server) readOfflinePreviewDataURL(packID string) string {
	absPath, err := s.packLoader.ResolveAsset(packID, "preview.png")
	if err != nil {
		return ""
	}
	info, err := os.Stat(absPath)
	if err != nil || info.IsDir() || info.Size() <= 0 || info.Size() > maxOfflinePreviewBytes {
		return ""
	}
	data, err := os.ReadFile(absPath)
	if err != nil {
		return ""
	}
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(data)
}

func formatStatusSummary(p panelStatePayload) string {
	status := "离线（本地降级模式）"
	if p.DaemonOnline {
		status = "在线"
	}
	lsStatus := "未同步（在 Antigravity AI 对话框发 /pet-connect 即可 1 秒接通）"
	if p.LSConnected {
		lsStatus = "已连接"
	}
	packName := p.Config.PackID
	if p.CurrentPack != nil && p.CurrentPack.SelfName != "" {
		packName = fmt.Sprintf("%s %s (%s)", p.CurrentPack.Emoji, p.CurrentPack.SelfName, p.CurrentPack.ID)
	}
	motionDesc := "智能默认 (default)"
	switch p.IdleMotion.Mode {
	case "pinned":
		motionDesc = fmt.Sprintf("常驻单动作 (pinned: %s)", p.IdleMotion.Pin)
	case "carousel":
		motionDesc = fmt.Sprintf("自选轮播 (carousel: %d 个动作)", len(p.IdleMotion.Clips))
	}
	packIDs := make([]string, 0, len(p.Packs))
	for _, pk := range p.Packs {
		packIDs = append(packIDs, pk.ID)
	}
	return fmt.Sprintf(
		"AGY Pet 状态: Daemon %s | LS %s | 状态: %s | 当前角色: %s | 待机动作: %s | 可用角色 (%d): %s",
		status, lsStatus, p.State, packName, motionDesc, len(packIDs), strings.Join(packIDs, ", "),
	)
}

// --- Individual Tool Implementations ---

func (s *Server) toolOpenPanel(ctx context.Context, rawArgs json.RawMessage) toolResult {
	var args struct {
		PackID string `json:"packId"`
	}
	_ = json.Unmarshal(rawArgs, &args)
	if packID := strings.TrimSpace(args.PackID); packID != "" {
		if _, err := s.applyPackSwitch(ctx, packID); err != nil {
			return errResult("打开面板并切换角色失败: "+err.Error(), nil)
		}
	}
	payload := s.buildPanelPayloadWithOptions(ctx, false, true, false)
	return okResult(formatStatusSummary(payload), payload)
}

func (s *Server) toolStatus(ctx context.Context) toolResult {
	payload := s.buildPanelPayload(ctx, false)
	return okResult(formatStatusSummary(payload), payload)
}

func (s *Server) toolSwitchPack(ctx context.Context, rawArgs json.RawMessage) toolResult {
	var args struct {
		PackID string `json:"packId"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return errResult("参数解析失败: "+err.Error(), nil)
	}
	packID := strings.TrimSpace(args.PackID)
	if packID == "" {
		return errResult("packId 不能为空", nil)
	}
	viaDaemon, err := s.applyPackSwitch(ctx, packID)
	if err != nil {
		return errResult("切换角色失败: "+err.Error(), nil)
	}
	payload := s.buildPanelPayload(ctx, false)
	targetName := packID
	if payload.CurrentPack != nil && payload.CurrentPack.SelfName != "" {
		targetName = payload.CurrentPack.SelfName
	}
	modeNote := "已同步到桌面桌宠"
	if !viaDaemon {
		modeNote = "Daemon 未运行，已写入本地配置（启动桌面宠后自动生效）"
	}
	return okResult(fmt.Sprintf("已切换角色为 %s (%s) — %s", targetName, packID, modeNote), payload)
}

func (s *Server) applyPackSwitch(ctx context.Context, packID string) (bool, error) {
	// Validate pack exists (check daemon packs if online, otherwise local packs),
	// resolving canonical aliases such as doujie <-> doujie-heisi cleanly.
	avail := s.listAvailablePacks(ctx)
	if len(avail) > 0 {
		resolved := ""
		candidates := packs.PackAliases(packID)
		for _, cand := range candidates {
			for _, p := range avail {
				if p.ID == cand {
					resolved = p.ID
					break
				}
			}
			if resolved != "" {
				break
			}
		}
		if resolved == "" {
			return false, fmt.Errorf("未找到角色 pack %q", packID)
		}
		packID = resolved
	}
	patch := model.ConfigPatch{PackID: &packID}
	_, viaDaemon, err := s.updateConfig(ctx, patch)
	return viaDaemon, err
}

func (s *Server) toolSetIdleMotion(ctx context.Context, rawArgs json.RawMessage) toolResult {
	var args struct {
		PackID string   `json:"packId"`
		Mode   string   `json:"mode"`
		Pin    string   `json:"pin"`
		Clips  []string `json:"clips"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return errResult("参数解析失败: "+err.Error(), nil)
	}
	mode := strings.ToLower(strings.TrimSpace(args.Mode))
	switch mode {
	case "default", "pinned", "carousel":
	default:
		return errResult(fmt.Sprintf("无效的 mode %q，必须为 default | pinned | carousel", args.Mode), nil)
	}
	pin := strings.TrimSpace(args.Pin)
	clips := cleanStrings(args.Clips)
	if mode == "pinned" && pin == "" {
		return errResult("mode 为 pinned 时必须指定 pin 动作 ID", nil)
	}
	if mode == "carousel" && len(clips) == 0 {
		return errResult("mode 为 carousel 时 clips 列表不能为空", nil)
	}

	packID := strings.TrimSpace(args.PackID)
	if packID == "" {
		cur := s.buildPanelPayload(ctx, false)
		packID = cur.Config.PackID
	}
	if packID == "" {
		packID = model.DefaultConfig().PackID
	}

	entry := model.PackIdleMotionConfig{
		Mode:  mode,
		Pin:   pin,
		Clips: clips,
	}
	motionMap := map[string]model.PackIdleMotionConfig{
		packID: entry,
	}
	_, viaDaemon, err := s.updateConfig(ctx, model.ConfigPatch{PackIdleMotions: &motionMap})
	if err != nil {
		return errResult("更新待机动作模式失败: "+err.Error(), nil)
	}

	payload := s.buildPanelPayload(ctx, false)
	var summary string
	switch mode {
	case "pinned":
		summary = fmt.Sprintf("已为 %s 设置常驻单动作: %s", packID, pin)
	case "carousel":
		summary = fmt.Sprintf("已为 %s 设置自选轮播 (%d 个动作: %s)", packID, len(clips), strings.Join(clips, ", "))
	default:
		summary = fmt.Sprintf("已将 %s 恢复为智能默认待机模式", packID)
	}
	if !viaDaemon {
		summary += "（已写入本地配置，启动桌面宠后生效）"
	}
	return okResult(summary, payload)
}

func (s *Server) toolPlayMotion(ctx context.Context, rawArgs json.RawMessage) toolResult {
	var args struct {
		Clip   string `json:"clip"`
		Label  string `json:"label"`
		PackID string `json:"packId"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return errResult("参数解析失败: "+err.Error(), nil)
	}
	clip := strings.TrimSpace(args.Clip)
	if clip == "" {
		return errResult("clip 不能为空", nil)
	}

	reqBody := map[string]string{
		"clip":   clip,
		"label":  strings.TrimSpace(args.Label),
		"packId": strings.TrimSpace(args.PackID),
	}
	var resp map[string]any
	statusCode, err := s.postJSON(ctx, "/api/motion/play", reqBody, &resp)
	if err != nil {
		payload := s.buildPanelPayload(ctx, false)
		return okResult(
			fmt.Sprintf("本地桌面守护进程未运行，暂时无法在桌宠上播放 %q。可调用 pet_launch_desktop(action=\"start\") 启动桌面桌宠。", clip),
			map[string]any{
				"ok":           false,
				"daemonOnline": false,
				"clip":         clip,
				"state":        payload,
			},
		)
	}
	if statusCode >= 400 {
		return errResult(fmt.Sprintf("播放动作失败 (HTTP %d)", statusCode), resp)
	}
	return okResult(fmt.Sprintf("已在桌宠上即时预览动作: %s", clip), map[string]any{
		"ok":           true,
		"daemonOnline": true,
		"clip":         clip,
		"label":        strings.TrimSpace(args.Label),
		"packId":       strings.TrimSpace(args.PackID),
	})
}

func (s *Server) toolToggleShowcase(ctx context.Context, rawArgs json.RawMessage) toolResult {
	var args struct {
		Action string `json:"action"`
		StepMs int    `json:"stepMs"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return errResult("参数解析失败: "+err.Error(), nil)
	}
	action := strings.ToLower(strings.TrimSpace(args.Action))
	if action != "start" && action != "stop" {
		return errResult(fmt.Sprintf("无效的 action %q，必须为 start | stop", args.Action), nil)
	}

	endpoint := "/api/showcase/start"
	body := map[string]any{}
	if action == "stop" {
		endpoint = "/api/showcase/stop"
	} else if args.StepMs > 0 {
		body["stepMs"] = args.StepMs
	}

	var resp map[string]any
	statusCode, err := s.postJSON(ctx, endpoint, body, &resp)
	if err != nil {
		payload := s.buildPanelPayload(ctx, false)
		return okResult(
			"本地桌面守护进程未运行，无法切换全部动作演示。请先调用 pet_launch_desktop(action=\"start\") 启动桌面桌宠。",
			payload,
		)
	}
	if statusCode >= 400 {
		return errResult(fmt.Sprintf("切换动作演示失败 (HTTP %d)", statusCode), resp)
	}

	payload := s.buildPanelPayload(ctx, false)
	msg := "已开启全部动作演示"
	if action == "stop" {
		msg = "已停止动作演示"
	}
	return okResult(msg, payload)
}

func (s *Server) toolLaunchDesktop(ctx context.Context, rawArgs json.RawMessage) toolResult {
	var args struct {
		Action string `json:"action"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return errResult("参数解析失败: "+err.Error(), nil)
	}
	action := strings.ToLower(strings.TrimSpace(args.Action))
	if action != "start" && action != "stop" && action != "restart" {
		return errResult(fmt.Sprintf("无效的 action %q，必须为 start | stop | restart", args.Action), nil)
	}

	if s.goos != "darwin" {
		payload := s.buildPanelPayload(ctx, false)
		return okResult(
			fmt.Sprintf("原生透明悬浮桌宠目前仅支持 macOS（当前平台: %s）。你可以继续在 Antigravity 侧边栏 / 全局 MCP App 面板中使用 AGY Pet 管理角色与配置。", s.goos),
			payload,
		)
	}

	fileExists := func(p string) bool {
		info, err := os.Stat(p)
		return err == nil && !info.IsDir()
	}

	startScript := filepath.Join(s.repoRoot, "scripts", "start.sh")
	stopScript := filepath.Join(s.repoRoot, "scripts", "stop.sh")
	appBundle := strings.TrimSpace(s.findAppBundle())

	var outputs []string
	runOne := func(script string) error {
		out, err := s.runScript(ctx, script)
		if trimmed := strings.TrimSpace(out); trimmed != "" {
			outputs = append(outputs, trimmed)
		}
		return err
	}

	tryLifecycle := func(lcAction string) (bool, error) {
		if fn := s.getLifecycleHandler(); fn != nil {
			_, err := fn(ctx, lcAction, "mcp_launch_desktop")
			return true, err
		}
		var resp map[string]any
		status, err := s.postJSON(ctx, "/api/lifecycle", map[string]string{
			"action": lcAction,
			"reason": "mcp_launch_desktop",
		}, &resp)
		if err != nil {
			return false, nil
		}
		if status >= 200 && status < 300 {
			return true, nil
		}
		msg := fmt.Sprintf("HTTP %d", status)
		if e, ok := resp["error"].(string); ok && strings.TrimSpace(e) != "" {
			msg = e
		}
		return true, errors.New(msg)
	}

	switch action {
	case "start":
		// 1. If daemon is already running, reveal the pet window via in-process / HTTP lifecycle.
		if handled, err := tryLifecycle("show_pet"); handled {
			if err != nil {
				return errResult("唤出桌面悬浮宠失败: "+err.Error(), nil)
			}
			break
		}
		// 2. Standalone native macOS launch (zero dependency on scripts/start.sh).
		if appBundle != "" {
			if err := s.openApp(ctx, appBundle); err != nil {
				return errResult("启动 AgyPet.app 失败: "+err.Error(), map[string]any{"appBundle": appBundle})
			}
			break
		}
		// 3. Dev source checkout fallback (only when no .app bundle exists and start.sh is present).
		if fileExists(startScript) {
			if err := runOne(startScript); err != nil {
				return errResult("启动桌面悬浮宠失败: "+err.Error(), map[string]any{"output": strings.Join(outputs, "\n")})
			}
			break
		}
		// 4. Last resort: let macOS LaunchServices locate AgyPet by name.
		if err := s.openApp(ctx, ""); err != nil {
			return errResult("未找到 AgyPet.app（请将 AgyPet.app 拖入「应用程序」后重试）: "+err.Error(), nil)
		}

	case "stop":
		// 1. Prefer graceful lifecycle stop (in-process or HTTP).
		if handled, err := tryLifecycle("stop"); handled {
			if err != nil {
				return errResult("停止桌面悬浮宠失败: "+err.Error(), nil)
			}
			break
		}
		// 2. Dev source checkout fallback when stop.sh exists.
		if fileExists(stopScript) {
			if err := runOne(stopScript); err != nil {
				return errResult("停止桌面悬浮宠失败: "+err.Error(), map[string]any{"output": strings.Join(outputs, "\n")})
			}
			break
		}
		// Already offline with no dev script required.
		outputs = append(outputs, "daemon already stopped")

	case "restart":
		// 1. Prefer graceful lifecycle restart when daemon is running.
		if handled, err := tryLifecycle("restart"); handled {
			if err != nil {
				return errResult("重启桌面悬浮宠失败: "+err.Error(), nil)
			}
			break
		}
		// 2. Standalone .app relaunch.
		if appBundle != "" {
			if err := s.openApp(ctx, appBundle); err != nil {
				return errResult("重启 AgyPet.app 失败: "+err.Error(), map[string]any{"appBundle": appBundle})
			}
			break
		}
		// 3. Dev source checkout fallback.
		if fileExists(startScript) {
			if fileExists(stopScript) {
				_ = runOne(stopScript)
			}
			if err := runOne(startScript); err != nil {
				return errResult("重启桌面悬浮宠失败: "+err.Error(), map[string]any{"output": strings.Join(outputs, "\n")})
			}
			break
		}
		if err := s.openApp(ctx, ""); err != nil {
			return errResult("未找到 AgyPet.app（请将 AgyPet.app 拖入「应用程序」后重试）: "+err.Error(), nil)
		}
	}

	payload := s.buildPanelPayload(ctx, true)
	label := map[string]string{
		"start":   "已启动 macOS 原生透明悬浮桌宠",
		"stop":    "已停止 macOS 桌面桌宠与本地守护进程",
		"restart": "已重启 macOS 原生透明悬浮桌宠",
	}[action]
	if action != "stop" && !payload.DaemonOnline {
		label += "（守护进程仍在启动中，请稍候刷新）"
	}
	return okResult(label, payload)
}

func (s *Server) toolAppState(ctx context.Context, rawArgs json.RawMessage) toolResult {
	var args struct {
		RefreshModels bool `json:"refreshModels"`
	}
	if len(bytes.TrimSpace(rawArgs)) > 0 {
		_ = json.Unmarshal(rawArgs, &args)
	}
	payload := s.buildPanelPayloadWithOptions(ctx, true, true, args.RefreshModels)
	return okResult(formatStatusSummary(payload), payload)
}

// mcpAllowedConfigFields is the explicit allowlist of benign pet UI/appearance/motion/panel
// configuration fields that may be modified over the unauthenticated Streamable HTTP /mcp
// endpoint via pet_app_update_config. All security, credential, voice-provider,
// direct-LLM, speaker-lock, and agent-dispatch-target fields are strictly denied.
var mcpAllowedConfigFields = map[string]bool{
	"packid":                true,
	"runtimemode":           true,
	"petwindowenabled":      true,
	"packidlemotions":       true,
	"packworkmotions":       true,
	"packbusymotions":       true,
	"packmotionpolicies":    true,
	"packclipspeeds":        true,
	"packsignatureclips":    true,
	"scale":                 true,
	"bubblescale":           true,
	"bubblescalelinked":     true,
	"bubblescaleratio":      true,
	"personaid":             true,
	"voiceid":               true,
	"usernickname":          true,
	"chatterlevel":          true,
	"voiceverbosity":        true,
	"automatchpackpersona":  true,
	"ttsenabled":            true,
	"sttenabled":            true,
	"companionenabled":      true,
	"companionmodel":        true,
	"ttsidleunloadsec":      true,
	"sttbackend":            true,
	"stthotwords":           true,
	"sttsilencetimeoutsec":  true,
	"sttfinalizetimeoutsec": true,
	"taskreportmode":        true,
	"antiscreenshare":       true,
	"scenebackground":       true,
	"autonomouslife":        true,
	"patrolenabled":         true,
	"toppillmode":           true,
	"manualmood":            true,
	"bubbleposition":        true,
	"fxlevel":               true,
	"motionspeed":           true,
	"hideonfullscreenapps":  true,
}

func validateMCPConfigPatchKeys(patchBytes []byte) ([]string, error) {
	var rawMap map[string]json.RawMessage
	if err := json.Unmarshal(patchBytes, &rawMap); err != nil {
		return nil, err
	}
	var rejected []string
	for k := range rawMap {
		norm := strings.ToLower(strings.TrimSpace(k))
		normCompact := strings.NewReplacer("_", "", "-", "").Replace(norm)
		if !mcpAllowedConfigFields[norm] || !mcpAllowedConfigFields[normCompact] {
			rejected = append(rejected, k)
		}
	}
	sort.Strings(rejected)
	return rejected, nil
}

func hasDeniedMCPConfigFields(p model.ConfigPatch) bool {
	return p.DirectLLM != nil ||
		p.VoiceProviders != nil ||
		p.RealtimeVoiceProvider != nil ||
		p.PreferredAgent != nil
}

func (s *Server) toolAppUpdateConfig(ctx context.Context, rawArgs json.RawMessage) toolResult {
	// Accept either {"patch": {...}} or direct ConfigPatch fields at top-level.
	var wrapper struct {
		Patch json.RawMessage `json:"patch"`
	}
	_ = json.Unmarshal(rawArgs, &wrapper)
	patchBytes := rawArgs
	if len(bytes.TrimSpace(wrapper.Patch)) > 0 && !bytes.Equal(bytes.TrimSpace(wrapper.Patch), []byte("null")) {
		patchBytes = wrapper.Patch
	}

	rejected, err := validateMCPConfigPatchKeys(patchBytes)
	if err != nil {
		return errResult("配置参数解析失败: "+err.Error(), nil)
	}
	if len(rejected) > 0 {
		return errResult(
			fmt.Sprintf("出于安全边界限制，MCP 不允许修改敏感或不受支持的配置字段: %s", strings.Join(rejected, ", ")),
			map[string]any{"rejectedFields": rejected},
		)
	}

	var patch model.ConfigPatch
	if err := json.Unmarshal(patchBytes, &patch); err != nil {
		return errResult("配置参数解析失败: "+err.Error(), nil)
	}
	if hasDeniedMCPConfigFields(patch) {
		return errResult("出于安全边界限制，MCP 不允许修改安全、凭据或云端服务商配置字段", nil)
	}
	_, viaDaemon, err := s.updateConfig(ctx, patch)
	if err != nil {
		return errResult("保存配置失败: "+err.Error(), nil)
	}
	payload := s.buildPanelPayloadWithOptions(ctx, true, true, false)
	msg := "配置已更新并实时同步到桌宠"
	if !viaDaemon {
		msg = "配置已写入本地 config.json（启动桌面宠后生效）"
	}
	return okResult(msg, payload)
}

func (s *Server) toolAppLifecycle(ctx context.Context, rawArgs json.RawMessage) toolResult {
	started := time.Now()
	var args struct {
		Action       string `json:"action"`
		ClientUIHash string `json:"clientUiHash"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return errResult("参数解析失败: "+err.Error(), nil)
	}
	action := strings.ToLower(strings.TrimSpace(args.Action))
	switch action {
	case "restart", "stop", "show_pet":
	default:
		return errResult(fmt.Sprintf("无效的 action %q，必须为 restart | stop | show_pet", args.Action), nil)
	}

	clientUIHash := strings.TrimSpace(args.ClientUIHash)
	mode := s.mode
	if mode == "" {
		mode = "stdio"
	}
	uiHash := ComputeHTMLHash(s.currentPanelHTML())
	uiChanged := clientUIHash != "" && uiHash != "" && clientUIHash != uiHash
	pid := os.Getpid()

	enrich := func(res map[string]any) map[string]any {
		if res == nil {
			res = map[string]any{}
		}
		if _, ok := res["ok"]; !ok {
			res["ok"] = true
		}
		res["action"] = action
		res["mode"] = mode
		res["durationMs"] = time.Since(started).Milliseconds()
		res["timestamp"] = time.Now().UTC().Format(time.RFC3339)
		if action == "restart" {
			if _, ok := res["previousPid"]; !ok {
				if p, ok := res["pid"]; ok {
					res["previousPid"] = p
				} else {
					res["previousPid"] = pid
				}
			}
			if _, ok := res["pid"]; !ok {
				res["pid"] = pid
			}
			res["toolsCount"] = len(s.toolDefinitions())
			res["uiHash"] = uiHash
			res["uiChanged"] = uiChanged
		}
		return res
	}

	summaryText := func(res map[string]any) string {
		switch action {
		case "restart":
			if restarting, _ := res["restarting"].(bool); restarting {
				return "正在重启 AGY Pet 后台服务…"
			}
			return "已完成 AGY Pet 配置与角色包热重载"
		case "stop":
			return "已发送彻底关闭指令，AGY Pet 正在退出"
		case "show_pet":
			return "已唤出桌面悬浮桌宠"
		default:
			return "操作完成"
		}
	}

	// 1. In-process embedded lifecycle handler (wired to server.ExecuteLifecycle in main.go).
	if fn := s.getLifecycleHandler(); fn != nil {
		res, err := fn(ctx, action, "user_requested")
		if err != nil {
			errPayload := map[string]any{
				"ok":         false,
				"action":     action,
				"mode":       mode,
				"pid":        pid,
				"error":      err.Error(),
				"durationMs": time.Since(started).Milliseconds(),
			}
			return errResult("生命周期操作失败: "+err.Error(), errPayload)
		}
		out := enrich(res)
		return okResult(summaryText(out), out)
	}

	// 2. Forward to running local agy-petd HTTP API POST /api/lifecycle.
	var daemonResp map[string]any
	status, postErr := s.postJSON(ctx, "/api/lifecycle", map[string]string{
		"action": action,
		"reason": "user_requested",
	}, &daemonResp)
	if postErr == nil {
		if status >= 200 && status < 300 {
			out := enrich(daemonResp)
			if action == "restart" {
				if restarting, _ := out["restarting"].(bool); !restarting {
					_, _ = s.cfgStore.Reload()
					if s.packLoader != nil {
						s.packLoader.InvalidateCache()
					}
					_ = s.syncLSContextFromEnv(ctx)
					s.BroadcastListChanged()
				}
			}
			return okResult(summaryText(out), out)
		}
		errMsg := fmt.Sprintf("生命周期操作失败 (HTTP %d)", status)
		if e, ok := daemonResp["error"].(string); ok && strings.TrimSpace(e) != "" {
			errMsg = e
		}
		return errResult(errMsg, enrich(map[string]any{"ok": false, "error": errMsg}))
	}

	// 3. Offline / fallback handling when local daemon HTTP is unreachable.
	switch action {
	case "restart":
		if mode == "embedded" && s.onRequestRestart != nil {
			out := enrich(map[string]any{
				"ok":          true,
				"restarting":  true,
				"previousPid": pid,
				"pid":         pid,
			})
			go func() {
				time.Sleep(80 * time.Millisecond)
				s.onRequestRestart()
			}()
			return okResult(summaryText(out), out)
		}
		if _, reloadErr := s.cfgStore.Reload(); reloadErr != nil {
			return errResult("重载配置失败: "+reloadErr.Error(), enrich(map[string]any{
				"ok":         false,
				"restarting": false,
				"error":      reloadErr.Error(),
			}))
		}
		if s.packLoader != nil {
			s.packLoader.InvalidateCache()
		}
		_ = s.syncLSContextFromEnv(ctx)
		s.BroadcastListChanged()
		out := enrich(map[string]any{
			"ok":           true,
			"restarting":   false,
			"daemonOnline": false,
			"pid":          pid,
		})
		return okResult(summaryText(out), out)

	case "stop":
		if mode == "embedded" && s.onRequestRestart != nil {
			out := enrich(map[string]any{
				"ok":       true,
				"stopping": true,
				"pid":      pid,
			})
			go func() {
				time.Sleep(80 * time.Millisecond)
				s.onRequestRestart()
			}()
			return okResult(summaryText(out), out)
		}
		out := enrich(map[string]any{
			"ok":           true,
			"stopping":     true,
			"daemonOnline": false,
			"pid":          pid,
		})
		return okResult("AGY Pet 后台服务已停止", out)

	default: // show_pet
		return errResult("本地桌面守护进程未运行，无法唤出桌面桌宠", enrich(map[string]any{
			"ok":           false,
			"daemonOnline": false,
			"error":        "daemon offline",
		}))
	}
}

// --- Daemon HTTP Client & Offline Fallback Helpers ---

// syncLSContextFromEnv forwards Antigravity LS env vars (if present on the MCP process)
// to the running local agy-petd daemon in memory ONLY (never logged or persisted).
func (s *Server) syncLSContextFromEnv(ctx context.Context) bool {
	addr := strings.TrimSpace(os.Getenv("ANTIGRAVITY_LS_ADDRESS"))
	csrf := strings.TrimSpace(os.Getenv("ANTIGRAVITY_CSRF_TOKEN"))
	if addr == "" || csrf == "" {
		return false
	}
	syncCtx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
	defer cancel()
	req, err := http.NewRequestWithContext(syncCtx, http.MethodPost, s.daemonURL+"/api/ls/connect", nil)
	if err != nil {
		return false
	}
	req.Header.Set("X-AGY-LS-Address", addr)
	req.Header.Set("X-AGY-CSRF-Token", csrf)
	if proj := strings.TrimSpace(os.Getenv("ANTIGRAVITY_PROJECT_ID")); proj != "" {
		req.Header.Set("X-AGY-Project-Id", proj)
	}
	s.attachAuthHeader(req)
	resp, err := s.httpClient.Do(req)
	if err != nil {
		return false
	}
	defer resp.Body.Close()
	var res struct {
		LSConnected bool `json:"lsConnected"`
	}
	_ = json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(&res)
	return resp.StatusCode >= 200 && resp.StatusCode < 300 && res.LSConnected
}

func (s *Server) fetchHealth(ctx context.Context) (model.HealthResponse, bool) {
	hCtx, cancel := context.WithTimeout(ctx, 1200*time.Millisecond)
	defer cancel()
	var health model.HealthResponse
	status, err := s.getJSON(hCtx, "/api/health", &health)
	if err != nil || status != http.StatusOK || !health.OK {
		return model.HealthResponse{}, false
	}
	if !health.LSConnected && s.syncLSContextFromEnv(ctx) {
		health.LSConnected = true
	}
	return health, true
}

func (s *Server) fetchState(ctx context.Context) (model.StateSnapshot, error) {
	var snap model.StateSnapshot
	status, err := s.getJSON(ctx, "/api/state", &snap)
	if err != nil {
		return model.StateSnapshot{}, err
	}
	if status != http.StatusOK {
		return model.StateSnapshot{}, fmt.Errorf("unexpected status %d", status)
	}
	return snap, nil
}

func (s *Server) fetchDaemonPacks(ctx context.Context) ([]model.PackManifest, error) {
	var list []model.PackManifest
	status, err := s.getJSON(ctx, "/api/packs", &list)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("unexpected status %d", status)
	}
	return list, nil
}

func (s *Server) fetchCompanionModels(ctx context.Context, refresh bool) (*model.CompanionModelsResponse, error) {
	endpoint := "/api/companion/models"
	if refresh {
		endpoint += "?refresh=1"
	}
	reqCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	var resp model.CompanionModelsResponse
	status, err := s.getJSON(reqCtx, endpoint, &resp)
	if err != nil {
		return nil, err
	}
	if status != http.StatusOK || !resp.OK {
		return nil, fmt.Errorf("unexpected status %d", status)
	}
	return &resp, nil
}

func (s *Server) listAvailablePacks(ctx context.Context) []model.PackManifest {
	if _, online := s.fetchHealth(ctx); online {
		if list, err := s.fetchDaemonPacks(ctx); err == nil {
			return list
		}
	}
	return s.packLoader.List()
}

func (s *Server) updateConfig(ctx context.Context, patch model.ConfigPatch) (model.Config, bool, error) {
	var updated model.Config
	status, err := s.postJSON(ctx, "/api/config", patch, &updated)
	if err == nil {
		if status >= 200 && status < 300 {
			return updated, true, nil
		}
		return model.Config{}, true, fmt.Errorf("daemon rejected config update (HTTP %d)", status)
	}

	// Offline fallback: apply auto-match persona/voice when switching packId, then persist locally.
	prev := s.cfgStore.Get()
	autoMatch := prev.AutoMatchPackPersona
	if patch.AutoMatchPackPersona != nil {
		autoMatch = *patch.AutoMatchPackPersona
	}
	if autoMatch && patch.PackID != nil && strings.TrimSpace(*patch.PackID) != "" && *patch.PackID != prev.PackID {
		if pk, ok := s.packLoader.Get(*patch.PackID); ok {
			if patch.PersonaID == nil && pk.RecommendedPersonaID != "" && personas.Valid(pk.RecommendedPersonaID) {
				recP := pk.RecommendedPersonaID
				patch.PersonaID = &recP
			}
			if patch.VoiceID == nil && pk.RecommendedVoiceID != "" && voices.Valid(pk.RecommendedVoiceID) {
				recV := voices.ResolveVoiceID(pk.RecommendedVoiceID)
				patch.VoiceID = &recV
			}
		}
	}
	localUpdated, localErr := s.cfgStore.Update(patch)
	if localErr != nil {
		return model.Config{}, false, localErr
	}
	return localUpdated, false, nil
}

func (s *Server) resolveDaemonAuthToken() string {
	if s.authToken != "" {
		return s.authToken
	}
	candidates := make([]string, 0, 5)
	addCandidate := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		for _, prev := range candidates {
			if prev == p {
				return
			}
		}
		candidates = append(candidates, p)
	}
	addCandidate(s.authTokenPath)
	addCandidate(os.Getenv("AGY_PET_AUTH_TOKEN_PATH"))
	if envDataDir := strings.TrimSpace(os.Getenv("AGY_PET_DATA_DIR")); envDataDir != "" {
		addCandidate(filepath.Join(envDataDir, "auth.token"))
	}
	if s.dataDir != "" {
		addCandidate(filepath.Join(s.dataDir, "auth.token"))
	}
	if s.cfgStore != nil && strings.TrimSpace(s.cfgStore.Path()) != "" {
		addCandidate(filepath.Join(filepath.Dir(s.cfgStore.Path()), "auth.token"))
	}
	addCandidate(filepath.Join(filepath.Dir(config.DefaultPath()), "auth.token"))

	for _, p := range candidates {
		data, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		if tok := strings.TrimSpace(string(data)); tok != "" {
			return tok
		}
	}
	return ""
}

func (s *Server) attachAuthHeader(req *http.Request) {
	if req == nil {
		return
	}
	if strings.TrimSpace(req.Header.Get("Authorization")) != "" || strings.TrimSpace(req.Header.Get("X-AgyPet-Token")) != "" {
		return
	}
	if tok := s.resolveDaemonAuthToken(); tok != "" {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
}

func (s *Server) getJSON(ctx context.Context, path string, dst any) (int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.daemonURL+path, nil)
	if err != nil {
		return 0, err
	}
	s.attachAuthHeader(req)
	resp, err := s.httpClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if dst != nil && resp.StatusCode >= 200 && resp.StatusCode < 300 {
		if err := json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(dst); err != nil {
			return resp.StatusCode, err
		}
	}
	return resp.StatusCode, nil
}

func (s *Server) postJSON(ctx context.Context, path string, body any, dst any) (int, error) {
	raw, err := json.Marshal(body)
	if err != nil {
		return 0, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.daemonURL+path, bytes.NewReader(raw))
	if err != nil {
		return 0, err
	}
	req.Header.Set("Content-Type", "application/json")
	s.attachAuthHeader(req)
	resp, err := s.httpClient.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 4<<20))
	if err != nil {
		return resp.StatusCode, err
	}
	if dst != nil && len(bytes.TrimSpace(respBytes)) > 0 {
		_ = json.Unmarshal(respBytes, dst)
	}
	return resp.StatusCode, nil
}

func (s *Server) defaultFindAppBundle() string {
	isAppDir := func(p string) bool {
		if !strings.HasSuffix(p, ".app") {
			return false
		}
		info, err := os.Stat(p)
		return err == nil && info.IsDir()
	}
	// 1. Enclosing .app when agy-petd runs from Contents/Helpers/agy-petd.
	if exe, err := os.Executable(); err == nil {
		if resolved, rErr := filepath.EvalSymlinks(exe); rErr == nil {
			exe = resolved
		}
		cur := filepath.Dir(exe)
		for i := 0; i < 4; i++ {
			if isAppDir(cur) {
				return cur
			}
			parent := filepath.Dir(cur)
			if parent == cur {
				break
			}
			cur = parent
		}
	}
	// 2. Repo root pointing inside *.app/Contents/Resources.
	if cleaned := filepath.Clean(s.repoRoot); strings.HasSuffix(cleaned, filepath.Join("Contents", "Resources")) {
		cand := filepath.Dir(filepath.Dir(cleaned))
		if isAppDir(cand) {
			return cand
		}
	}
	// 3. Standard macOS install locations & repo build output.
	candidates := []string{
		"/Applications/AgyPet.app",
		filepath.Join(s.repoRoot, "app", "dist", "AgyPet.app"),
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		candidates = append(candidates, filepath.Join(home, "Applications", "AgyPet.app"))
	}
	for _, cand := range candidates {
		if isAppDir(cand) {
			return cand
		}
	}
	return ""
}

func (s *Server) defaultOpenApp(ctx context.Context, appPath string) error {
	runCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	var cmd *exec.Cmd
	if strings.TrimSpace(appPath) != "" {
		cmd = exec.CommandContext(runCtx, "open", appPath)
	} else {
		cmd = exec.CommandContext(runCtx, "open", "-a", "AgyPet")
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		msg := strings.TrimSpace(string(out))
		if msg != "" {
			return fmt.Errorf("%w: %s", err, msg)
		}
		return err
	}
	return nil
}

func (s *Server) defaultRunScript(ctx context.Context, scriptPath string) (string, error) {
	if _, err := os.Stat(scriptPath); err != nil {
		return "", fmt.Errorf("脚本不存在: %s", scriptPath)
	}
	runCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(runCtx, "bash", scriptPath)
	cmd.Dir = s.repoRoot
	cmd.Env = os.Environ()
	out, err := cmd.CombinedOutput()
	if err != nil {
		return string(out), fmt.Errorf("%w: %s", err, strings.TrimSpace(string(out)))
	}
	return string(out), nil
}

func cleanStrings(in []string) []string {
	out := make([]string, 0, len(in))
	seen := make(map[string]bool, len(in))
	for _, s := range in {
		s = strings.TrimSpace(s)
		if s == "" || seen[s] {
			continue
		}
		seen[s] = true
		out = append(out, s)
	}
	return out
}
