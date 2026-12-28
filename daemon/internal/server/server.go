package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/approval"
	"github.com/pengzuhao/agy-pet/daemon/internal/audio"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voiceprovider"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

// Dependencies bundles all collaborators required by the HTTP server.
type Dependencies struct {
	ConfigStore    *config.Store
	Hub            *sse.Hub
	Machine        *state.Machine
	Approvals      *approval.Manager
	AudioCache     *audio.Cache
	PackLoader     *packs.Loader
	TTS            *tts.Manager
	VoiceRuntime   *tts.RuntimeManager
	VoiceProviders *voiceprovider.ProviderRegistry
	Dispatcher     *agy.Dispatcher
	Companion      *agy.CompanionBrain
	Quota          *agy.QuotaFetcher
	MCPHandler     http.Handler
	ParentPID      int
	OnShutdown     func()
	AuthToken      string
	AuthTokenPath  string
}

type dispatchedTask struct {
	Prompt    string
	Route     string
	CreatedAt time.Time
}

type reportedSessionEntry struct {
	LastHash   string
	ReportedAt time.Time
}

type playedProgressState struct {
	Gen               uint64
	PlayedMs          int
	SpokenChars       int
	PartialSpokenText string
}

// Server exposes the full DESIGN.md section 4 HTTP & SSE API.
type Server struct {
	deps Dependencies
	mux  *http.ServeMux

	closeCtx    context.Context
	closeCancel context.CancelFunc

	voiceWS                 *voiceWSHub
	voiceMu                 sync.Mutex
	voiceCancel             context.CancelFunc
	voiceLastFinishedAt     time.Time
	taskReportQuietCooldown time.Duration
	voiceGen                atomic.Uint64
	reportGen               atomic.Uint64
	audioSeq                atomic.Uint64
	cardSeq                 atomic.Uint64
	lastLSConn              atomic.Bool

	progressMu   sync.Mutex
	lastProgress playedProgressState

	dispatchMu      sync.Mutex
	dispatched      map[string]dispatchedTask
	reported        map[string]reportedSessionEntry
	reportedContent map[string]time.Time
	reportedOrder   []string
	reportedAnyHash map[string]time.Time

	watchPollInterval time.Duration
	watchStopGrace    time.Duration

	authToken     string
	authTokenPath string
}

// New constructs the HTTP server and registers all routes.
func New(deps Dependencies) *Server {
	if deps.VoiceRuntime == nil {
		if deps.TTS != nil && deps.TTS.RuntimeManager() != nil {
			deps.VoiceRuntime = deps.TTS.RuntimeManager()
		} else {
			deps.VoiceRuntime = tts.NewRuntimeManager(tts.RuntimeManagerOptions{})
		}
	}
	closeCtx, closeCancel := context.WithCancel(context.Background())
	authToken := strings.TrimSpace(deps.AuthToken)
	if authToken == "" {
		tok, err := GenerateAuthToken()
		if err != nil {
			log.Printf("warn: failed to generate random auth token: %v", err)
		} else {
			authToken = tok
		}
	}
	authTokenPath := strings.TrimSpace(deps.AuthTokenPath)
	if authTokenPath == "" {
		if explicit := strings.TrimSpace(os.Getenv("AGY_PET_AUTH_TOKEN_PATH")); explicit != "" {
			authTokenPath = explicit
		} else if dataDir := strings.TrimSpace(os.Getenv("AGY_PET_DATA_DIR")); dataDir != "" {
			authTokenPath = filepath.Join(dataDir, AuthTokenFileName)
		} else if deps.ConfigStore != nil && strings.TrimSpace(deps.ConfigStore.Path()) != "" {
			authTokenPath = filepath.Join(filepath.Dir(deps.ConfigStore.Path()), AuthTokenFileName)
		} else {
			authTokenPath = DefaultAuthTokenPath()
		}
	}
	if authToken != "" && authTokenPath != "" {
		if err := WriteAuthTokenAtomic(authTokenPath, authToken); err != nil {
			log.Printf("warn: failed to persist auth token to %s: %v", authTokenPath, err)
		}
	}

	s := &Server{
		deps:              deps,
		mux:               http.NewServeMux(),
		closeCtx:          closeCtx,
		closeCancel:       closeCancel,
		voiceWS:                 newVoiceWSHub(),
		taskReportQuietCooldown: defaultTaskReportQuietCooldown,
		dispatched:              make(map[string]dispatchedTask),
		reported:                make(map[string]reportedSessionEntry),
		reportedContent:         make(map[string]time.Time),
		reportedAnyHash:         make(map[string]time.Time),
		watchPollInterval: 3 * time.Second,
		watchStopGrace:    1500 * time.Millisecond,
		authToken:         authToken,
		authTokenPath:     authTokenPath,
	}
	if s.deps.VoiceProviders == nil {
		s.deps.VoiceProviders = voiceprovider.NewRegistryWithLocalFunc(s.deps.ConfigStore, func() *tts.Manager {
			return s.deps.TTS
		}, nil)
	}
	if deps.Dispatcher != nil {
		s.lastLSConn.Store(deps.Dispatcher.LSConnected())
	}
	if deps.Companion != nil && deps.ConfigStore != nil {
		initCfg := deps.ConfigStore.Get()
		deps.Companion.SetPreferredModel(initCfg.CompanionModel)
		deps.Companion.SetMemoryOptions(
			initCfg.CompanionKnowledgeReadEnabled,
			initCfg.CompanionIdeContextEnabled,
			initCfg.CompanionProfileEnabled,
		)
		deps.Companion.SetDirectLLMBackend(agy.NewDirectLLMBackend(func() model.DirectLLMConfig {
			return deps.ConfigStore.Get().DirectLLM
		}, nil))
	}
	if deps.Dispatcher != nil && deps.Companion != nil {
		deps.Companion.SetLSConnectedProvider(deps.Dispatcher.LSConnected)
		deps.Companion.SetDispatchInfoProvider(func() (bool, string, string) {
			lsOK := deps.Dispatcher.LSConnected()
			pref := "auto"
			if deps.ConfigStore != nil {
				if p := strings.TrimSpace(deps.ConfigStore.Get().PreferredAgent); p != "" {
					pref = agents.NormalizeAgentID(p)
				}
			}
			resolved := agents.ResolveDispatchTarget(pref, lsOK)
			return lsOK, pref, resolved
		})
	}
	s.registerRoutes()
	go s.sessionReconcileLoop()
	return s
}

// AuthToken returns the active per-instance Bearer token for this server.
func (s *Server) AuthToken() string {
	return s.authToken
}

// AuthTokenPath returns the filesystem path where the active Bearer token was persisted.
func (s *Server) AuthTokenPath() string {
	return s.authTokenPath
}

// Close cancels any in-flight voice/synthesis and background watcher goroutines cleanly during shutdown.
func (s *Server) Close() {
	s.closeCancel()
	s.cancelVoiceTurn()
	if s.voiceWS != nil {
		s.voiceWS.Close()
	}
	if s.deps.AudioCache != nil {
		s.deps.AudioCache.Close()
	}
	CleanupAuthTokenIfMatches(s.authTokenPath, s.authToken)
}

// Handler returns the root http.Handler with loopback Host validation (DNS rebinding defense),
// strict trusted-origin CORS enforcement (rejecting "null" and all external origins with 403
// on all API/WS/audio/MCP endpoints while allowing public read-only /packs/* assets for MCP App
// webviews), and timing-safe Bearer token auth on all mutating and sensitive endpoints.
func (s *Server) Handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Block DNS rebinding by allowing only loopback Host headers on every route.
		if !isAllowedHost(r.Host) {
			writeError(w, http.StatusForbidden, "forbidden host")
			return
		}

		// /mcp is reserved for native IDE Streamable HTTP MCP clients: reject ANY browser
		// Origin (including "null" and loopback) or Sec-Fetch-Site header immediately.
		if isMCPPath(r.URL.Path) {
			if isForbiddenMCPBrowserRequest(r) {
				writeError(w, http.StatusForbidden, "forbidden origin")
				return
			}
			if r.Method == http.MethodOptions {
				w.WriteHeader(http.StatusNoContent)
				return
			}
			s.mux.ServeHTTP(w, r)
			return
		}

		// Public read-only pack assets (/packs/*) must load inside sandboxed MCP App iframes
		// (Origin: null or IDE webview origins). Set ACAO: * ONLY here, never on /api/*, /ws/*, /audio/*, or /mcp.
		if isPublicPackAssetRequest(r.Method, r.URL.Path) {
			w.Header().Set("Access-Control-Allow-Origin", "*")
			w.Header().Set("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Range, Accept")
			w.Header().Set("Access-Control-Expose-Headers", "Content-Length, Content-Range, Content-Type")
			w.Header().Set("Cross-Origin-Resource-Policy", "cross-origin")
			if r.Method == http.MethodOptions {
				w.WriteHeader(http.StatusNoContent)
				return
			}
			s.mux.ServeHTTP(w, r)
			return
		}

		origin := strings.TrimSpace(r.Header.Get("Origin"))
		if origin != "" {
			if !isAllowedOrigin(origin) {
				writeError(w, http.StatusForbidden, "forbidden origin")
				return
			}
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Add("Vary", "Origin")
			w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Authorization, X-AgyPet-Token, Content-Type, Range, Accept, Mcp-Session-Id, MCP-Protocol-Version")
			w.Header().Set("Access-Control-Expose-Headers", "Content-Length, Content-Range, Content-Type, Mcp-Session-Id")
		}
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}

		if reqAuth, allowQuery := requiresAuth(r.Method, r.URL.Path); reqAuth {
			got := extractRequestToken(r, allowQuery)
			if !tokensEqual(got, s.authToken) {
				w.Header().Set("WWW-Authenticate", `Bearer realm="agy-petd"`)
				writeError(w, http.StatusUnauthorized, "unauthorized")
				return
			}
		}

		s.mux.ServeHTTP(w, r)
	})
}

func (s *Server) registerRoutes() {
	// 4.1 Status, Lifecycle & SSE
	s.mux.HandleFunc("GET /api/health", s.handleHealth)
	s.mux.HandleFunc("POST /api/lifecycle", s.handleLifecycle)
	s.mux.HandleFunc("POST /api/reload", s.handleReload)
	s.mux.HandleFunc("POST /api/shutdown", s.handleShutdown)
	s.mux.HandleFunc("GET /api/state", s.handleState)
	s.mux.HandleFunc("GET /api/triage", s.handleTriage)
	s.mux.HandleFunc("GET /api/events", s.handleEvents)

	// 4.2 Config, Personas, Voices, Packs & Static Assets
	s.mux.HandleFunc("GET /api/config", s.handleGetConfig)
	s.mux.HandleFunc("POST /api/config", s.handlePostConfig)
	s.mux.HandleFunc("PATCH /api/config", s.handlePostConfig)
	s.mux.HandleFunc("GET /api/companion/models", s.handleCompanionModels)
	s.mux.HandleFunc("GET /api/companion/memory", s.handleGetCompanionMemory)
	s.mux.HandleFunc("POST /api/companion/profile/note", s.handleAddCompanionProfileNote)
	s.mux.HandleFunc("DELETE /api/companion/profile/note/{id}", s.handleDeleteCompanionProfileNote)
	s.mux.HandleFunc("POST /api/companion/profile/clear", s.handleClearCompanionMemory)
	s.mux.HandleFunc("GET /api/personas", s.handlePersonas)
	s.mux.HandleFunc("GET /api/personas/template", s.handlePersonaTemplate)
	s.mux.HandleFunc("POST /api/personas/import", s.handleImportPersona)
	s.mux.HandleFunc("DELETE /api/personas/{id}", s.handleDeletePersona)
	s.mux.HandleFunc("GET /api/voices", s.handleVoices)
	s.mux.HandleFunc("POST /api/voices/import", s.handleImportVoice)
	s.mux.HandleFunc("DELETE /api/voices/{id}", s.handleDeleteVoice)
	s.mux.HandleFunc("GET /api/packs", s.handlePacks)
	s.mux.HandleFunc("GET /api/packs/catalog", s.handlePacksCatalog)
	s.mux.HandleFunc("POST /api/packs/install", s.handlePackInstall)
	s.mux.HandleFunc("POST /api/packs/import-3d", s.handleImport3DPack)
	s.mux.HandleFunc("POST /api/packs/import-pack", s.handleImportGeneralPack)
	s.mux.HandleFunc("DELETE /api/packs/{id}", s.handleDeletePack)
	s.mux.HandleFunc("GET /packs/", s.handlePackAsset)
	s.mux.HandleFunc("GET /audio/", s.handleAudioAsset)

	// 4.3 Voice, Interaction, Approval, Quota
	s.mux.HandleFunc("GET /ws/voice", s.handleVoiceWS)
	s.mux.HandleFunc("GET /api/voice/runtime", s.handleVoiceRuntime)
	s.mux.HandleFunc("POST /api/voice/setup", s.handleVoiceSetup)
	s.mux.HandleFunc("POST /api/voice/stop", s.handleVoiceStop)
	s.mux.HandleFunc("POST /api/voice/unload", s.handleVoiceUnload)
	s.mux.HandleFunc("POST /api/voice/uninstall", s.handleVoiceUninstall)
	s.mux.HandleFunc("POST /api/voice/input", s.handleVoiceInput)
	s.mux.HandleFunc("POST /api/voice/transcribe", s.handleVoiceTranscribe)
	s.mux.HandleFunc("POST /api/voice/dictation", s.handleVoiceDictation)
	s.mux.HandleFunc("POST /api/voice/turn-detect", s.handleVoiceTurnDetect)
	s.mux.HandleFunc("GET /api/voice/speaker/status", s.handleVoiceSpeakerStatus)
	s.mux.HandleFunc("POST /api/voice/speaker/reset", s.handleVoiceSpeakerReset)
	s.mux.HandleFunc("POST /api/voice/speaker/probe", s.handleVoiceSpeakerProbe)
	s.mux.HandleFunc("GET /api/voice/speaker/owner/status", s.handleVoiceSpeakerOwnerStatus)
	s.mux.HandleFunc("POST /api/voice/speaker/owner/enroll", s.handleVoiceSpeakerOwnerEnroll)
	s.mux.HandleFunc("DELETE /api/voice/speaker/owner", s.handleVoiceSpeakerOwnerDelete)
	s.mux.HandleFunc("GET /api/voice/providers", s.handleVoiceProviders)
	s.mux.HandleFunc("POST /api/voice/providers/test", s.handleVoiceProvidersTest)
	s.mux.HandleFunc("POST /api/voice/warmup", s.handleVoiceWarmup)
	s.mux.HandleFunc("POST /api/voice/barge-in", s.handleVoiceBargeIn)
	s.mux.HandleFunc("POST /api/voice/audition", s.handleVoiceAudition)
	s.mux.HandleFunc("POST /api/voice/speak", s.handleVoiceSpeak)
	s.mux.HandleFunc("POST /api/interact", s.handleInteract)
	s.mux.HandleFunc("POST /api/system/event", s.handleSystemEvent)
	s.mux.HandleFunc("POST /api/system/snapshot", s.handleSystemSnapshot)
	s.mux.HandleFunc("POST /api/system/snooze", s.handleSystemSnooze)
	s.mux.HandleFunc("GET /api/system/resources", s.handleSystemResources)
	s.mux.HandleFunc("POST /api/showcase/start", s.handleShowcaseStart)
	s.mux.HandleFunc("POST /api/showcase/stop", s.handleShowcaseStop)
	s.mux.HandleFunc("POST /api/approval/{requestId}", s.handleApprovalDecision)
	s.mux.HandleFunc("POST /api/quota/refresh", s.handleQuotaRefresh)
	s.mux.HandleFunc("POST /api/tasks/ack", s.handleTasksAck)
	s.mux.HandleFunc("POST /api/motion/play", s.handleMotionPlay)

	// 4.4 Multi-Agent Integration, Hooks, Embedded Streamable HTTP MCP & LS Context Sync
	s.mux.HandleFunc("GET /api/agents", s.handleListAgents)
	s.mux.HandleFunc("POST /api/agents/{agent}/install", s.handleInstallAgent)
	s.mux.HandleFunc("POST /api/agents/{agent}/uninstall", s.handleUninstallAgent)
	s.mux.HandleFunc("POST /api/agents/{agent}/hook/{event}", s.handleAgentHook)
	s.mux.HandleFunc("POST /api/agents/{agent}/event", s.handleAgentWebhookEvent)
	s.mux.HandleFunc("POST /api/hooks/{event}", s.handleHook)
	s.mux.HandleFunc("POST /api/ls/connect", s.handleLSConnect)
	if s.deps.MCPHandler != nil {
		s.mux.Handle("/mcp", s.deps.MCPHandler)
	}
}

func (s *Server) computeServiceStatuses(cfg model.Config) (ttsStatus, sttStatus, companionStatus string) {
	rawTTS := tts.StatusSleeping
	if s.deps.TTS != nil {
		rawTTS = s.deps.TTS.Status()
	}
	if !cfg.TTSEnabled {
		ttsStatus = "disabled"
	} else {
		ttsStatus = rawTTS
	}
	if !cfg.STTEnabled {
		sttStatus = "disabled"
	} else if rawTTS == tts.StatusReady {
		sttStatus = "ready"
	} else {
		sttStatus = "sleeping"
	}
	if !cfg.CompanionEnabled {
		companionStatus = "disabled"
	} else if s.deps.Companion != nil && s.deps.Companion.Status() == "running" {
		companionStatus = "running"
	} else {
		companionStatus = "sleeping"
	}
	return ttsStatus, sttStatus, companionStatus
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	cfg := s.deps.ConfigStore.Get()
	exePath, _ := os.Executable()
	if resolved, err := filepath.EvalSymlinks(exePath); err == nil && resolved != "" {
		exePath = resolved
	}
	ttsStatus, sttStatus, companionStatus := s.computeServiceStatuses(cfg)
	writeJSON(w, http.StatusOK, model.HealthResponse{
		OK:                   true,
		Version:              model.Version,
		PID:                  os.Getpid(),
		ParentPID:            s.deps.ParentPID,
		ExePath:              exePath,
		LSConnected:          s.deps.Dispatcher != nil && s.deps.Dispatcher.LSConnected(),
		TTSStatus:            ttsStatus,
		STTStatus:            sttStatus,
		CompanionStatus:      companionStatus,
		RuntimeMode:          cfg.RuntimeMode,
		PetWindowEnabled:     cfg.PetWindowEnabled,
		SystemMonitorEnabled: cfg.SystemMonitorEnabled,
	})
}

type lifecycleRequest struct {
	Action string `json:"action"` // restart | stop | show_pet
	Reason string `json:"reason,omitempty"`
}

// ExecuteLifecycle performs a unified restart, stop, or show_pet lifecycle action,
// broadcasting SSE `event: lifecycle` for native App linkage and returning the structured result.
func (s *Server) ExecuteLifecycle(_ context.Context, action, reason string) (map[string]any, error) {
	act := strings.ToLower(strings.TrimSpace(action))
	reason = strings.TrimSpace(reason)
	if reason == "" {
		reason = "user_requested"
	}
	pid := os.Getpid()

	switch act {
	case "restart":
		s.cancelVoiceTurn()
		s.broadcastAudioStop("lifecycle_restart")
		if s.deps.ParentPID > 0 {
			if s.deps.TTS != nil {
				go s.deps.TTS.Shutdown(s.closeCtx)
			}
			if s.deps.Companion != nil {
				go s.deps.Companion.Close()
			}
			s.broadcastEvent("lifecycle", map[string]any{
				"action": "restart_daemon",
				"reason": reason,
			})
			if s.deps.OnShutdown != nil {
				go func() {
					select {
					case <-time.After(2500 * time.Millisecond):
						s.deps.OnShutdown()
					case <-s.closeCtx.Done():
					}
				}()
			}
			return map[string]any{
				"ok":         true,
				"action":     "restart",
				"restarting": true,
				"pid":        pid,
			}, nil
		}

		cfg, err := s.deps.ConfigStore.Reload()
		if err != nil {
			return nil, fmt.Errorf("reload config failed: %w", err)
		}
		if s.deps.PackLoader != nil {
			s.deps.PackLoader.InvalidateCache()
		}
		if s.deps.TTS != nil {
			go s.deps.TTS.Shutdown(s.closeCtx)
		}
		if s.deps.Companion != nil {
			s.deps.Companion.SetPreferredModel(cfg.CompanionModel)
			s.deps.Companion.SetMemoryOptions(
				cfg.CompanionKnowledgeReadEnabled,
				cfg.CompanionIdeContextEnabled,
				cfg.CompanionProfileEnabled,
			)
			go s.deps.Companion.Close()
		}
		safeCfg := sanitizeConfigForClient(cfg)
		if s.deps.Machine != nil {
			s.deps.Machine.BroadcastConfig(safeCfg)
		}
		s.broadcastEvent("config_updated", safeCfg)
		if broadcaster, ok := s.deps.MCPHandler.(interface{ BroadcastListChanged() }); ok {
			broadcaster.BroadcastListChanged()
		}
		return map[string]any{
			"ok":         true,
			"action":     "restart",
			"restarting": false,
			"pid":        pid,
		}, nil

	case "stop":
		s.cancelVoiceTurn()
		s.broadcastAudioStop("lifecycle_stop")
		if s.deps.TTS != nil {
			go s.deps.TTS.Shutdown(s.closeCtx)
		}
		if s.deps.Companion != nil {
			go s.deps.Companion.Close()
		}
		s.broadcastEvent("lifecycle", map[string]any{
			"action": "quit_app",
			"reason": reason,
		})
		if s.deps.OnShutdown != nil {
			go func() {
				select {
				case <-time.After(250 * time.Millisecond):
					s.deps.OnShutdown()
				case <-s.closeCtx.Done():
				}
			}()
		}
		return map[string]any{
			"ok":       true,
			"action":   "stop",
			"stopping": true,
			"pid":      pid,
		}, nil

	case "show_pet":
		cfg := s.deps.ConfigStore.Get()
		if !cfg.PetWindowEnabled {
			enable := true
			if updated, err := s.deps.ConfigStore.Update(model.ConfigPatch{PetWindowEnabled: &enable}); err == nil && s.deps.Machine != nil {
				s.deps.Machine.BroadcastConfig(sanitizeConfigForClient(updated))
			}
		}
		s.broadcastEvent("lifecycle", map[string]any{
			"action": "show_pet",
			"reason": reason,
		})
		return map[string]any{
			"ok":               true,
			"action":           "show_pet",
			"petWindowEnabled": true,
		}, nil

	default:
		return nil, fmt.Errorf("invalid lifecycle action %q (expected restart, stop, or show_pet)", action)
	}
}

func (s *Server) handleLifecycle(w http.ResponseWriter, r *http.Request) {
	var req lifecycleRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	res, err := s.ExecuteLifecycle(r.Context(), req.Action, req.Reason)
	if err != nil {
		status := http.StatusBadRequest
		if strings.Contains(err.Error(), "reload config failed") {
			status = http.StatusInternalServerError
		}
		writeError(w, status, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
}

func (s *Server) handleReload(w http.ResponseWriter, r *http.Request) {
	cfg, err := s.deps.ConfigStore.Reload()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "reload config failed: "+err.Error())
		return
	}
	var packCount int
	if s.deps.PackLoader != nil {
		s.deps.PackLoader.InvalidateCache()
		packCount = len(s.deps.PackLoader.List())
	}
	if s.deps.Companion != nil {
		s.deps.Companion.SetPreferredModel(cfg.CompanionModel)
		s.deps.Companion.SetMemoryOptions(
			cfg.CompanionKnowledgeReadEnabled,
			cfg.CompanionIdeContextEnabled,
			cfg.CompanionProfileEnabled,
		)
	}
	if s.deps.Machine != nil {
		s.deps.Machine.BroadcastConfig(sanitizeConfigForClient(cfg))
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"pid":         os.Getpid(),
		"packId":      cfg.PackID,
		"packCount":   packCount,
		"lsConnected": s.deps.Dispatcher != nil && s.deps.Dispatcher.LSConnected(),
	})
}

func (s *Server) handleShutdown(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"shuttingDown": true,
		"pid":          os.Getpid(),
	})
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
	if s.deps.OnShutdown != nil {
		go func() {
			time.Sleep(30 * time.Millisecond)
			s.deps.OnShutdown()
		}()
	}
}

func sanitizeConfigForClient(cfg model.Config) model.Config {
	return config.SanitizeForClient(cfg)
}

func (s *Server) handleState(w http.ResponseWriter, r *http.Request) {
	snap := s.deps.Machine.Snapshot()
	snap.Config = sanitizeConfigForClient(snap.Config)
	writeJSON(w, http.StatusOK, snap)
}

func (s *Server) handleGetConfig(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, sanitizeConfigForClient(s.deps.ConfigStore.Get()))
}

func (s *Server) handlePostConfig(w http.ResponseWriter, r *http.Request) {
	var patch model.ConfigPatch
	if err := decodeJSON(r.Body, &patch); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	prev := s.deps.ConfigStore.Get()
	s.applyPackSwitchDefaults(prev, &patch)

	updated, err := s.deps.ConfigStore.Update(patch)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	safeUpdated := sanitizeConfigForClient(updated)
	s.deps.Machine.BroadcastConfig(safeUpdated)
	if !updated.TTSEnabled && !updated.STTEnabled {
		if prev.TTSEnabled || prev.STTEnabled || (s.deps.TTS != nil && s.deps.TTS.Status() != tts.StatusSleeping) {
			s.cancelVoiceTurn()
			s.broadcastAudioStop("voice_disabled")
		}
		if s.deps.TTS != nil {
			go s.deps.TTS.Shutdown(s.closeCtx)
		}
	} else if prev.TTSEnabled && !updated.TTSEnabled {
		s.cancelVoiceTurn()
		s.broadcastAudioStop("muted")
	}
	if s.deps.Companion != nil && prev.CompanionModel != updated.CompanionModel {
		s.deps.Companion.SetPreferredModel(updated.CompanionModel)
	}
	if s.deps.Companion != nil && (prev.CompanionKnowledgeReadEnabled != updated.CompanionKnowledgeReadEnabled ||
		prev.CompanionIdeContextEnabled != updated.CompanionIdeContextEnabled ||
		prev.CompanionProfileEnabled != updated.CompanionProfileEnabled) {
		s.deps.Companion.SetMemoryOptions(
			updated.CompanionKnowledgeReadEnabled,
			updated.CompanionIdeContextEnabled,
			updated.CompanionProfileEnabled,
		)
	}
	if !updated.CompanionEnabled {
		if prev.CompanionEnabled {
			s.cancelVoiceTurn()
		}
		if s.deps.Companion != nil {
			go s.deps.Companion.Close()
		}
	}
	if prev.PersonaID != updated.PersonaID && prev.PackID == updated.PackID {
		p := personas.MustGet(updated.PersonaID)
		s.deps.Machine.ShowBubble(p.PickLineForUser("switch", updated.UserNickname), p.DefaultEmotion, 5000, "status")
	}
	writeJSON(w, http.StatusOK, safeUpdated)
}

func (s *Server) handleCompanionModels(w http.ResponseWriter, r *http.Request) {
	q := strings.TrimSpace(r.URL.Query().Get("refresh"))
	forceRefresh := q == "1" || strings.EqualFold(q, "true")

	agyBin := "agy"
	if s.deps.Companion != nil && strings.TrimSpace(s.deps.Companion.AGYBin()) != "" {
		agyBin = s.deps.Companion.AGYBin()
	}

	models, source := agy.ListAvailableModels(r.Context(), agyBin, forceRefresh)

	currentModel := ""
	if s.deps.ConfigStore != nil {
		currentModel = strings.TrimSpace(s.deps.ConfigStore.Get().CompanionModel)
	}
	effectiveModel := currentModel
	if s.deps.Companion != nil {
		if eff := strings.TrimSpace(s.deps.Companion.EffectiveModel()); eff != "" {
			effectiveModel = eff
		}
	}
	if effectiveModel == "" {
		effectiveModel = agy.DefaultCompanionModelID
	}

	writeJSON(w, http.StatusOK, model.CompanionModelsResponse{
		OK:             true,
		CurrentModel:   currentModel,
		EffectiveModel: effectiveModel,
		Source:         source,
		Models:         models,
	})
}

func (s *Server) handlePersonas(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, personas.All())
}

func (s *Server) handlePersonaTemplate(w http.ResponseWriter, _ *http.Request) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Content-Disposition", `attachment; filename="agy-pet-persona-template.json"`)
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(personas.TemplateJSON())
}

func (s *Server) handleImportPersona(w http.ResponseWriter, r *http.Request) {
	activate := true
	var rawJSON []byte
	contentType := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))

	if strings.HasPrefix(contentType, "multipart/form-data") {
		r.Body = http.MaxBytesReader(w, r.Body, personas.MaxImportPersonaBytes+(1<<20))
		if err := r.ParseMultipartForm(2 << 20); err != nil {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("解析性格文件失败：%v", err))
			return
		}
		if r.MultipartForm != nil {
			defer r.MultipartForm.RemoveAll()
		}
		file, _, err := r.FormFile("file")
		if err != nil {
			writeError(w, http.StatusBadRequest, "缺少性格 JSON 文件字段 file")
			return
		}
		defer file.Close()
		data, err := io.ReadAll(io.LimitReader(file, personas.MaxImportPersonaBytes+1))
		if err != nil {
			writeError(w, http.StatusBadRequest, "读取性格文件失败")
			return
		}
		rawJSON = data
		if rawAct := strings.TrimSpace(r.FormValue("activate")); rawAct != "" {
			activate = !(strings.EqualFold(rawAct, "false") || rawAct == "0")
		}
	} else {
		body, err := io.ReadAll(io.LimitReader(r.Body, personas.MaxImportPersonaBytes+1))
		if err != nil {
			writeError(w, http.StatusBadRequest, "读取请求体失败")
			return
		}
		// Check if body wraps { "filePath": "...", "activate": true } from native NSOpenPanel
		var wrapper struct {
			FilePath string `json:"filePath"`
			Activate *bool  `json:"activate"`
		}
		if json.Unmarshal(body, &wrapper) == nil && strings.TrimSpace(wrapper.FilePath) != "" {
			fp := filepath.Clean(strings.TrimSpace(wrapper.FilePath))
			if !filepath.IsAbs(fp) || strings.ToLower(filepath.Ext(fp)) != ".json" {
				writeError(w, http.StatusBadRequest, "请选择本地 .json 性格配置文件")
				return
			}
			linfo, sErr := os.Lstat(fp)
			if sErr != nil || linfo.Mode()&os.ModeSymlink != 0 || !linfo.Mode().IsRegular() {
				writeError(w, http.StatusBadRequest, "无效的性格 JSON 文件路径")
				return
			}
			if linfo.Size() > personas.MaxImportPersonaBytes {
				writeError(w, http.StatusRequestEntityTooLarge, personas.ErrPersonaTooLarge.Error())
				return
			}
			fileBytes, rErr := os.ReadFile(fp)
			if rErr != nil {
				writeError(w, http.StatusBadRequest, fmt.Sprintf("读取性格文件失败：%v", rErr))
				return
			}
			rawJSON = fileBytes
			if wrapper.Activate != nil {
				activate = *wrapper.Activate
			}
		} else {
			rawJSON = body
			if wrapper.Activate != nil {
				activate = *wrapper.Activate
			}
		}
	}

	imported, err := personas.ImportCustom(rawJSON)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, personas.ErrPersonaTooLarge) {
			status = http.StatusRequestEntityTooLarge
		}
		writeError(w, status, err.Error())
		return
	}

	if activate {
		pid := imported.ID
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{PersonaID: &pid}); uErr == nil {
			s.deps.Machine.BroadcastConfig(sanitizeConfigForClient(updated))
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"persona": imported,
	})
}

func (s *Server) handleDeletePersona(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if err := personas.DeleteCustom(id); err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, personas.ErrPersonaNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, personas.ErrPersonaBuiltin) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	if s.deps.ConfigStore.Get().PersonaID == id {
		fallback := "tsundere_cat"
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{PersonaID: &fallback}); uErr == nil {
			s.deps.Machine.BroadcastConfig(sanitizeConfigForClient(updated))
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deletedId": id})
}

type interactRequest struct {
	Action  string `json:"action"` // pet | poke | double_click | jealous
	AppName string `json:"appName"`
	Count   int    `json:"count"`
}

func (s *Server) handleInteract(w http.ResponseWriter, r *http.Request) {
	var req interactRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	action := strings.ToLower(strings.TrimSpace(req.Action))
	if action == "showcase" {
		s.cancelVoiceTurn()
		s.broadcastAudioStop("showcase")
		res := s.deps.Machine.StartShowcase(s.activePackShowcaseOptions(0))
		writeJSON(w, http.StatusOK, res)
		return
	}
	if action == "stop_showcase" {
		snap, stopped := s.deps.Machine.StopShowcase()
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":             true,
			"stopped":        stopped,
			"showcaseActive": snap.ShowcaseActive,
			"state":          snap.State,
		})
		return
	}
	res := s.deps.Machine.Interact(action, req.AppName, req.Count)
	if !res.OK {
		writeError(w, http.StatusBadRequest, res.Reason)
		return
	}
	if !res.Suppressed && res.Cue != "" {
		cfg := s.deps.ConfigStore.Get()
		// Quiet meeting mode: never synthesize TTS or play audio cues during an active meeting.
		if s.isQuietMeetingMode() {
			log.Printf("voice interact skipped: action=%s skipped_reason=in_meeting", action)
			writeJSON(w, http.StatusOK, res)
			return
		}
		// Never let background jealousy preempt an active voice conversation or speech turn.
		if action == "jealous" && s.hasActiveVoiceTurn() {
			log.Printf("voice interact skipped: action=%s skipped_reason=active_voice_turn", action)
			writeJSON(w, http.StatusOK, res)
			return
		}
		em := model.EmotionNeutral
		bubbleText := ""
		if res.Bubble != nil {
			em = res.Bubble.Emotion
			bubbleText = strings.TrimSpace(res.Bubble.Text)
		}
		// Do not barge-in / interrupt an active task completion voice report on casual clicks.
		interrupt := !s.isReportSpeaking()
		if interrupt && cfg.TTSEnabled && bubbleText != "" && s.deps.TTS != nil && s.deps.TTS.Status() == tts.StatusReady {
			turnCtx, turnGen := s.beginVoiceTurn()
			voiceID := voices.ResolveVoiceID(cfg.VoiceID)
			fallbackCue := res.Cue
			go func() {
				defer s.finishVoiceTurn(turnGen)
				if id, _, ok := s.synthesizeCached(turnCtx, bubbleText, voiceID, em, voiceSpeed(voiceID)); ok {
					if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
						return
					}
					// Keep Text empty: Machine.Interact() already broadcast res.Bubble, avoiding duplicate bubbles.
					s.broadcastAudioPlay(model.AudioPlayEvent{
						ID:        id,
						Gen:       int64(turnGen),
						URL:       "/audio/" + id + ".wav",
						Cue:       "",
						Text:      "",
						Emotion:   em,
						Interrupt: true,
					})
					return
				}
				if turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
					s.emitCueForVoiceWithGen(fallbackCue, voiceID, "", em, true, int64(turnGen))
				}
			}()
		} else {
			s.emitCueForVoice(res.Cue, cfg.VoiceID, "", em, interrupt)
		}
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleSystemSnapshot(w http.ResponseWriter, r *http.Request) {
	var snap model.SystemSnapshot
	if err := decodeJSON(r.Body, &snap); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	s.deps.Machine.UpdateSystemSnapshot(snap)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleSystemEvent(w http.ResponseWriter, r *http.Request) {
	var req model.SystemEventRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	res := s.deps.Machine.HandleSystemEvent(req)
	if !res.OK {
		writeError(w, http.StatusBadRequest, res.Reason)
		return
	}
	if !res.Suppressed && res.Cue != "" {
		cfg := s.deps.ConfigStore.Get()
		em := model.EmotionNeutral
		if res.Bubble != nil {
			em = res.Bubble.Emotion
		}
		// Keep system alerts crisp and unobtrusive: play short WAV cue without replacing the rich system bubble.
		s.emitCueForVoice(res.Cue, cfg.VoiceID, "", em, false)
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleSystemSnooze(w http.ResponseWriter, r *http.Request) {
	var req model.SystemSnoozeRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}

	var dur time.Duration
	if req.DurationSec > 0 {
		sec := req.DurationSec
		if sec > 86400 {
			sec = 86400
		}
		dur = time.Duration(sec) * time.Second
	} else if req.DurationMin > 0 {
		min := req.DurationMin
		if min > 1440 {
			min = 1440
		}
		dur = time.Duration(min) * time.Minute
	} else {
		dur = 3600 * time.Second
	}

	category := strings.ToLower(strings.TrimSpace(req.Category))
	if category != "" {
		until, snoozed, err := s.deps.Machine.SnoozeSystemCategory(category, dur)
		if err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":                true,
			"category":          category,
			"durationSec":       int(dur / time.Second),
			"snoozeUntil":       until.Format(time.RFC3339),
			"snoozedCategories": snoozed,
		})
		return
	}

	eventType := strings.TrimSpace(req.EventType)
	if eventType == "" {
		writeError(w, http.StatusBadRequest, "category or eventType is required")
		return
	}
	until := s.deps.Machine.SnoozeSystemEvent(eventType, dur)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":                true,
		"eventType":         eventType,
		"durationSec":       int(dur / time.Second),
		"snoozeUntil":       until.Format(time.RFC3339),
		"snoozedCategories": s.deps.Machine.Snapshot().SnoozedCategories,
	})
}

func (s *Server) handleSystemResources(w http.ResponseWriter, r *http.Request) {
	cfg := s.deps.ConfigStore.Get()
	ttsURL := ""
	if s.deps.TTS != nil {
		ttsURL = s.deps.TTS.BaseURL()
	}
	ttsStatus, sttStatus, _ := s.computeServiceStatuses(cfg)
	voiceStatus := ttsStatus
	if (voiceStatus == "disabled" || voiceStatus == "sleeping") && sttStatus == "ready" {
		voiceStatus = sttStatus
	}
	res := state.CollectReadOnlyResources(r.Context(), ttsURL, voiceStatus)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"resources": res,
		"summary":   state.FormatResourceSummary(res),
	})
}

func (s *Server) enrichedSystemSummary() string {
	base := strings.TrimSpace(s.deps.Machine.SystemSummary())
	cfg := s.deps.ConfigStore.Get()
	ttsURL := ""
	if s.deps.TTS != nil {
		ttsURL = s.deps.TTS.BaseURL()
	}
	ttsStatus, sttStatus, _ := s.computeServiceStatuses(cfg)
	voiceStatus := ttsStatus
	if (voiceStatus == "disabled" || voiceStatus == "sleeping") && sttStatus == "ready" {
		voiceStatus = sttStatus
	}
	// Never block the voice hot path on external subprocess probes: use the cached snapshot
	// immediately and refresh asynchronously in the background if stale.
	res, ok := state.CachedReadOnlyResources(s.closeCtx, ttsURL, voiceStatus)
	if !ok {
		return base
	}
	live := strings.TrimSpace(state.FormatResourceSummary(res))
	if live == "" {
		return base
	}
	if base == "" {
		return live + "。"
	}
	return live + "。" + base
}

type approvalDecisionRequest struct {
	Decision string `json:"decision"` // allow | deny | ask
}

func (s *Server) handleApprovalDecision(w http.ResponseWriter, r *http.Request) {
	requestID := r.PathValue("requestId")
	var req approvalDecisionRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	_, err := s.deps.Approvals.Resolve(requestID, req.Decision)
	if err != nil {
		if errors.Is(err, approval.ErrInvalidDecision) {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"requestId": requestID,
		"decision":  strings.ToLower(strings.TrimSpace(req.Decision)),
	})
}

func (s *Server) handleTasksAck(w http.ResponseWriter, r *http.Request) {
	s.deps.Machine.AckCompletedTasks()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func decodeJSON(r io.Reader, dst any) error {
	return decodeJSONLimit(r, 2<<20, dst)
}

func decodeJSONLimit(r io.Reader, maxBytes int64, dst any) error {
	if maxBytes <= 0 {
		maxBytes = 2 << 20
	}
	dec := json.NewDecoder(io.LimitReader(r, maxBytes))
	return dec.Decode(dst)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]any{
		"ok":    false,
		"error": msg,
	})
}
