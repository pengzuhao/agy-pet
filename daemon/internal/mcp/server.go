package mcp

import (
	"bufio"
	"bytes"
	"context"
	_ "embed"
	"encoding/base64"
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
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/control"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

//go:embed panel.html
var panelHTML string

const (
	PanelResourceURI       = "ui://agy-pet/panel.html"
	MCPAppMimeType         = "text/html;profile=mcp-app"
	DefaultProtocolVersion = "2024-11-05"
	DefaultDaemonURL       = "http://127.0.0.1:17388"
	maxOfflinePreviewBytes = 350 * 1024
)

// Options configures the MCP stdio server.
type Options struct {
	RepoRoot   string
	DataDir    string
	ConfigPath string
	DaemonURL  string
	HTTPClient *http.Client
	GOOS       string
	RunScript  func(ctx context.Context, scriptPath string) (string, error)
	Logger     *log.Logger
}

// Server implements a pure Go standard library MCP stdio JSON-RPC 2.0 server
// with Antigravity MCP App UI support.
type Server struct {
	repoRoot     string
	dataDir      string
	daemonURL    string
	daemonOrigin      string
	goos              string
	httpClient        *http.Client
	desktopHTTPClient *http.Client
	cfgStore          *config.Store
	packLoader   *packs.Loader
	runScript    func(ctx context.Context, scriptPath string) (string, error)
	logger       *log.Logger

	writeMu sync.Mutex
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

	cfgStore, err := config.NewStore(cfgPath)
	if err != nil {
		return nil, fmt.Errorf("init config store: %w", err)
	}

	client := opts.HTTPClient
	desktopClient := opts.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 4 * time.Second}
		desktopClient = &http.Client{Timeout: 65 * time.Second}
	}

	goos := strings.TrimSpace(opts.GOOS)
	if goos == "" {
		goos = runtime.GOOS
	}

	logger := opts.Logger
	if logger == nil {
		logger = log.New(os.Stderr, "[agy-pet-mcp] ", log.LstdFlags)
	}

	s := &Server{
		repoRoot:     repoRoot,
		dataDir:      strings.TrimSpace(opts.DataDir),
		daemonURL:    daemonURL,
		daemonOrigin:      daemonOrigin,
		goos:              goos,
		httpClient:        client,
		desktopHTTPClient: desktopClient,
		cfgStore:          cfgStore,
		packLoader:   packs.NewLoader(repoRoot),
		runScript:    opts.RunScript,
		logger:       logger,
	}
	if s.runScript == nil {
		s.runScript = s.defaultRunScript
	}
	return s, nil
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
		return map[string]any{"tools": s.toolDefinitions(ctx)}, nil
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
		"instructions": "AGY-Pet desktop & Antigravity companion MCP server. Call pet_open_panel to open the interactive AGY-Pet control panel.",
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
			"name":        "AGY-Pet Control Panel",
			"description": "Interactive MCP App sidebar & global panel for AGY-Pet with live 24fps Stacked-Alpha WebGL preview, 6 character packs, motion modes, and macOS desktop launcher.",
			"mimeType":    MCPAppMimeType,
			"_meta":       s.resourceMeta(),
		},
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
				"text":     panelHTML,
				"_meta":    s.resourceMeta(),
			},
		},
	}, nil
}

// --- Tool Definitions ---

func (s *Server) toolDefinitions(ctx context.Context) []map[string]any {
	appOnlyMeta := map[string]any{
		"ui": map[string]any{
			"visibility": []string{"app"},
		},
	}
	tools := []map[string]any{
		{
			"name":        "pet_open_panel",
			"title":       "AGY-Pet",
			"description": "Open the interactive AGY-Pet MCP App control panel (character switcher, 24fps transparent stage, idle motion modes, showcase, and macOS desktop launcher). All arguments are optional.",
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
							"title":                "AGY-Pet",
							"hideFloatingComposer": true,
						},
						{
							"type":  "global",
							"title": "AGY-Pet",
						},
					},
				},
			},
		},
		{
			"name":        "pet_status",
			"title":       "Get AGY-Pet Status",
			"description": "Get AGY-Pet daemon running status, current character pack, idle/carousel motion mode, Antigravity LS connection status, and available character packs.",
			"inputSchema": map[string]any{
				"type":                 "object",
				"properties":           map[string]any{},
				"additionalProperties": false,
			},
		},
		{
			"name":        "pet_switch_pack",
			"title":       "Switch Pet Character",
			"description": "Switch the active AGY-Pet character pack (e.g., dafeiyu, gemini-chan, doubao-hanpi, claude-ojou, doujie-heisi, gpt-dragon, gemini-violet, qwen-chan, grok-chan).",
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
			"description": "App-only tool for panel.html to fetch full AGY-Pet runtime state, config, and character packs.",
			"inputSchema": map[string]any{
				"type":                 "object",
				"properties":           map[string]any{},
				"additionalProperties": false,
			},
			"_meta": appOnlyMeta,
		},
		{
			"name":        "pet_app_update_config",
			"title":       "App Config Update",
			"description": "App-only tool for panel.html to merge a partial configuration patch into AGY-Pet.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"patch": map[string]any{
						"type":        "object",
						"description": "Optional nested ConfigPatch object; top-level ConfigPatch fields are also accepted directly.",
					},
					"packId":               map[string]any{"type": "string"},
					"packIdleMotions":      map[string]any{"type": "object"},
					"scale":                map[string]any{"type": "number"},
					"bubbleScale":          map[string]any{"type": "number"},
					"personaId":            map[string]any{"type": "string"},
					"voiceId":              map[string]any{"type": "string"},
					"chatterLevel":         map[string]any{"type": "string"},
					"autoMatchPackPersona": map[string]any{"type": "boolean"},
					"ttsEnabled":           map[string]any{"type": "boolean"},
					"antiScreenshare":      map[string]any{"type": "boolean"},
					"autonomousLife":       map[string]any{"type": "boolean"},
					"patrolEnabled":        map[string]any{"type": "boolean"},
					"topPillMode":          map[string]any{"type": "string"},
				},
				"additionalProperties": true,
			},
			"_meta": appOnlyMeta,
		},
	}
	if s.isPeekabooEnabled(ctx) {
		tools = append(tools, desktopToolDefinitions()...)
	}
	return tools
}

func desktopToolDefinitions() []map[string]any {
	return []map[string]any{
		{
			"name":        "desktop_list",
			"title":       "List macOS Desktop Targets (Peekaboo)",
			"description": "Read-only Peekaboo enumeration of running macOS apps, windows, screens, or an app's menus. Governed by AGY-Pet safety policies.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"scope": map[string]any{
						"type":        "string",
						"enum":        []string{"apps", "windows", "screens", "menus"},
						"description": "What to enumerate (default: apps). Both windows and menus require app.",
					},
					"app": map[string]any{
						"type":        "string",
						"description": "Target macOS app name (required when scope=windows or scope=menus).",
					},
				},
				"additionalProperties": false,
			},
		},
		{
			"name":        "desktop_see",
			"title":       "Inspect macOS UI Tree (Peekaboo)",
			"description": "Read-only Peekaboo accessibility tree & element map inspection (returns snapshot_id like ps1_... and element IDs like elem_7 for desktop_click/desktop_type/desktop_hotkey). Uses fast AX tree mode (--tree --no-screenshot) by default. Sensitive credential apps are hard-blocked.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"app": map[string]any{
						"type":        "string",
						"description": "Optional macOS application name or bundle ID to inspect.",
					},
					"annotate": map[string]any{
						"type":        "boolean",
						"description": "Use screenshot+annotation capture mode instead of fast AX --tree --no-screenshot mode (default: false).",
					},
				},
				"additionalProperties": false,
			},
		},
		{
			"name":        "desktop_click",
			"title":       "Click macOS UI Element (Peekaboo)",
			"description": "Click a macOS UI element via Peekaboo by elementId (from desktop_see), fuzzy query, or x,y coordinates. Requires AGY-Pet user confirmation card by default.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"app":        map[string]any{"type": "string", "description": "Optional target macOS app name."},
					"elementId":  map[string]any{"type": "string", "description": "Element ID from desktop_see (e.g. elem_7)."},
					"query":      map[string]any{"type": "string", "description": "Fuzzy element label/text to click."},
					"coords":     map[string]any{"type": "string", "description": "Window-relative coordinates formatted as \"x,y\"; requires snapshotId from a fresh desktop_see for background clicks."},
					"snapshotId": map[string]any{"type": "string", "description": "Optional snapshot ID from desktop_see (e.g. ps1_...)."},
				},
				"additionalProperties": false,
			},
		},
		{
			"name":        "desktop_type",
			"title":       "Type Text into macOS App (Peekaboo)",
			"description": "Type text into the focused or targeted macOS input field via Peekaboo. Requires AGY-Pet confirmation card by default; text is redacted in audit logs.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"app":        map[string]any{"type": "string", "description": "Optional target macOS app name."},
					"snapshotId": map[string]any{"type": "string", "description": "Optional snapshot ID from desktop_see (e.g. ps1_...) for targeted background typing."},
					"text":       map[string]any{"type": "string", "description": "Text to type."},
					"clear":      map[string]any{"type": "boolean", "description": "Clear existing field content before typing."},
				},
				"required":             []string{"text"},
				"additionalProperties": false,
			},
		},
		{
			"name":        "desktop_hotkey",
			"title":       "Send macOS Hotkey (Peekaboo)",
			"description": "Send a keyboard shortcut combo (e.g. \"cmd,shift,t\", \"cmd+c\", or \"return\") via Peekaboo. Requires AGY-Pet confirmation card by default.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"app":        map[string]any{"type": "string", "description": "Optional target macOS app name."},
					"snapshotId": map[string]any{"type": "string", "description": "Optional snapshot ID from desktop_see (e.g. ps1_...) for background dispatch; otherwise sends to foreground."},
					"keys":       map[string]any{"type": "string", "description": "Keys separated by ',' or '+', e.g. \"cmd,shift,t\", \"cmd+c\", or \"return\"."},
				},
				"required":             []string{"keys"},
				"additionalProperties": false,
			},
		},
		{
			"name":        "desktop_menu",
			"title":       "Click macOS Menu Item (Peekaboo)",
			"description": "Click a macOS application menu bar item by label or path (e.g. \"File > New Tab\") via Peekaboo. Requires AGY-Pet confirmation card by default.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"app":      map[string]any{"type": "string", "description": "Target macOS app name."},
					"menuPath": map[string]any{"type": "string", "description": "Menu item name or \"Menu > Submenu > Item\" path."},
				},
				"required":             []string{"app", "menuPath"},
				"additionalProperties": false,
			},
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
		return s.toolAppState(ctx), nil
	case "pet_app_update_config":
		return s.toolAppUpdateConfig(ctx, args), nil
	case "desktop_list", "desktop_see", "desktop_click", "desktop_type", "desktop_hotkey", "desktop_menu":
		return s.toolDesktopControl(ctx, p.Name, args), nil
	default:
		return nil, &rpcError{Code: -32602, Message: fmt.Sprintf("Unknown tool: %s", p.Name)}
	}
}

// --- Structured Panel / Status Models ---

type packSummary struct {
	ID            string                 `json:"id"`
	Name          string                 `json:"name"`
	SelfName      string                 `json:"selfName,omitempty"`
	Tagline       string                 `json:"tagline,omitempty"`
	Emoji         string                 `json:"emoji,omitempty"`
	Category      string                 `json:"category,omitempty"`
	Engine        string                 `json:"engine,omitempty"`
	Accent        []string               `json:"accent,omitempty"`
	PreviewURL    string                 `json:"previewUrl,omitempty"`
	DailyIdlePool []string               `json:"dailyIdlePool,omitempty"`
	MotionCatalog []model.PackMotionItem `json:"motionCatalog,omitempty"`
	Videos        map[string]string      `json:"videos,omitempty"`
}

type idleMotionSummary struct {
	PackID string   `json:"packId"`
	Mode   string   `json:"mode"`
	Pin    string   `json:"pin,omitempty"`
	Clips  []string `json:"clips,omitempty"`
}

type panelStatePayload struct {
	DaemonOnline              bool              `json:"daemonOnline"`
	DaemonURL                 string            `json:"daemonUrl"`
	Platform                  string            `json:"platform"`
	LSConnected               bool              `json:"lsConnected"`
	TTSStatus                 string            `json:"ttsStatus"`
	State                     model.PetState    `json:"state"`
	ShowcaseActive            bool              `json:"showcaseActive"`
	Config                    model.Config      `json:"config"`
	CurrentPack               *packSummary      `json:"currentPack,omitempty"`
	IdleMotion                idleMotionSummary `json:"idleMotion"`
	Packs                     []packSummary     `json:"packs"`
	CurrentPackPreviewDataURL string            `json:"currentPackPreviewDataUrl,omitempty"`
}

func summarizePack(m model.PackManifest) packSummary {
	return packSummary{
		ID:            m.ID,
		Name:          m.Name,
		SelfName:      m.SelfName,
		Tagline:       m.Tagline,
		Emoji:         m.Emoji,
		Category:      m.Category,
		Engine:        m.Engine,
		Accent:        m.Accent,
		PreviewURL:    m.PreviewURL,
		DailyIdlePool: m.DailyIdlePool,
		MotionCatalog: m.MotionCatalog,
		Videos:        m.Videos,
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
	health, online := s.fetchHealth(ctx)

	var (
		cfg            model.Config
		petState       = model.StateIdle
		showcaseActive bool
		rawPacks       []model.PackManifest
	)

	if online {
		if snap, err := s.fetchState(ctx); err == nil {
			cfg = snap.Config
			petState = snap.State
			showcaseActive = snap.ShowcaseActive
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
	if !online {
		ttsStatus = "offline"
	}

	payload := panelStatePayload{
		DaemonOnline:   online,
		DaemonURL:      s.daemonURL,
		Platform:       s.goos,
		LSConnected:    online && health.LSConnected,
		TTSStatus:      ttsStatus,
		State:          petState,
		ShowcaseActive: showcaseActive,
		Config:         cfg,
		CurrentPack:    current,
		IdleMotion:     resolveIdleMotion(cfg, cfg.PackID),
		Packs:          summaries,
	}

	if includeOfflinePreview && !online && current != nil {
		if dataURL := s.readOfflinePreviewDataURL(current.ID); dataURL != "" {
			payload.CurrentPackPreviewDataURL = dataURL
		}
	}
	return payload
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
		"AGY-Pet 状态: Daemon %s | LS %s | 状态: %s | 当前角色: %s | 待机动作: %s | 可用角色 (%d): %s",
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
	payload := s.buildPanelPayload(ctx, false)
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
	// Validate pack exists (check daemon packs if online, otherwise local packs).
	avail := s.listAvailablePacks(ctx)
	if len(avail) > 0 {
		found := false
		for _, p := range avail {
			if p.ID == packID {
				found = true
				break
			}
		}
		if !found {
			return false, fmt.Errorf("未找到角色 pack %q", packID)
		}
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
			fmt.Sprintf("原生透明悬浮桌宠目前仅支持 macOS（当前平台: %s）。你可以继续在 Antigravity 侧边栏 / 全局 MCP App 面板中使用 AGY-Pet 管理角色与配置。", s.goos),
			payload,
		)
	}

	startScript := filepath.Join(s.repoRoot, "scripts", "start.sh")
	stopScript := filepath.Join(s.repoRoot, "scripts", "stop.sh")

	var outputs []string
	runOne := func(script string) error {
		out, err := s.runScript(ctx, script)
		if trimmed := strings.TrimSpace(out); trimmed != "" {
			outputs = append(outputs, trimmed)
		}
		return err
	}

	switch action {
	case "start":
		if err := runOne(startScript); err != nil {
			return errResult("启动桌面悬浮宠失败: "+err.Error(), map[string]any{"output": strings.Join(outputs, "\n")})
		}
	case "stop":
		if err := runOne(stopScript); err != nil {
			return errResult("停止桌面悬浮宠失败: "+err.Error(), map[string]any{"output": strings.Join(outputs, "\n")})
		}
	case "restart":
		_ = runOne(stopScript)
		if err := runOne(startScript); err != nil {
			return errResult("重启桌面悬浮宠失败: "+err.Error(), map[string]any{"output": strings.Join(outputs, "\n")})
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

func (s *Server) toolAppState(ctx context.Context) toolResult {
	payload := s.buildPanelPayload(ctx, true)
	return okResult(formatStatusSummary(payload), payload)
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

	var patch model.ConfigPatch
	if err := json.Unmarshal(patchBytes, &patch); err != nil {
		return errResult("配置参数解析失败: "+err.Error(), nil)
	}
	_, viaDaemon, err := s.updateConfig(ctx, patch)
	if err != nil {
		return errResult("保存配置失败: "+err.Error(), nil)
	}
	payload := s.buildPanelPayload(ctx, true)
	msg := "配置已更新并实时同步到桌宠"
	if !viaDaemon {
		msg = "配置已写入本地 config.json（启动桌面宠后生效）"
	}
	return okResult(msg, payload)
}

func (s *Server) isPeekabooEnabled(ctx context.Context) bool {
	if s.goos != "darwin" {
		return false
	}
	var cfg model.Config
	qCtx, cancel := context.WithTimeout(ctx, 800*time.Millisecond)
	defer cancel()
	status, err := s.getJSON(qCtx, "/api/config", &cfg)
	if err != nil || status != http.StatusOK {
		cfg = s.cfgStore.Get()
	}
	return cfg.ControlEnabled && cfg.ControlPeekabooEnabled
}

func (s *Server) toolDesktopControl(ctx context.Context, action string, rawArgs json.RawMessage) toolResult {
	var req control.DesktopRequest
	if err := json.Unmarshal(rawArgs, &req); err != nil {
		return errResult("参数解析失败: "+err.Error(), nil)
	}
	req.Action = action
	req.Source = "mcp"

	bodyBytes, err := json.Marshal(req)
	if err != nil {
		return errResult("序列化请求失败: "+err.Error(), nil)
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, s.daemonURL+"/api/control/desktop/execute", bytes.NewReader(bodyBytes))
	if err != nil {
		return errResult("构造请求失败: "+err.Error(), nil)
	}
	httpReq.Header.Set("Content-Type", "application/json")

	resp, err := s.desktopHTTPClient.Do(httpReq)
	if err != nil {
		return errResult("无法连接到本地 AGY-Pet 守护进程（请先启动 AGY-Pet，桌面控制必须经由守护进程策略与确认卡执行）: "+err.Error(), nil)
	}
	defer resp.Body.Close()

	var execRes control.DesktopExecutionResult
	if err := json.NewDecoder(io.LimitReader(resp.Body, 256<<10)).Decode(&execRes); err != nil {
		return errResult(fmt.Sprintf("守护进程返回异常响应 (HTTP %d): %v", resp.StatusCode, err), nil)
	}
	if !execRes.OK {
		msg := execRes.Error
		if msg == "" {
			msg = fmt.Sprintf("桌面控制执行失败 (HTTP %d)", resp.StatusCode)
		}
		if execRes.PermissionHint != "" {
			msg += "\n" + execRes.PermissionHint
		}
		return errResult(msg, execRes)
	}
	outText := execRes.Message
	if execRes.Output != "" {
		if outText != "" {
			outText += "\n"
		}
		outText += execRes.Output
		if execRes.Truncated {
			outText += "\n...[output truncated]"
		}
	}
	return okResult(outText, execRes)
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

func (s *Server) getJSON(ctx context.Context, path string, dst any) (int, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.daemonURL+path, nil)
	if err != nil {
		return 0, err
	}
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
