package server

import (
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agents"
	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/approval"
	"github.com/pengzuhao/agy-pet/daemon/internal/audio"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/control"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

// Dependencies bundles all collaborators required by the HTTP server.
type Dependencies struct {
	ConfigStore *config.Store
	Hub         *sse.Hub
	Machine     *state.Machine
	Approvals   *approval.Manager
	AudioCache  *audio.Cache
	PackLoader  *packs.Loader
	TTS         *tts.Manager
	Dispatcher     *agy.Dispatcher
	Companion      *agy.CompanionBrain
	Quota          *agy.QuotaFetcher
	ControlExec    control.Executor
	DesktopExec    control.DesktopExecutor
	ControlAudit   *control.AuditLog
	ControlLimiter *control.RateLimiter
	Contacts       *control.ContactStore
}

type dispatchedTask struct {
	Prompt    string
	Route     string
	CreatedAt time.Time
}

// Server exposes the full DESIGN.md section 4 HTTP & SSE API.
type Server struct {
	deps Dependencies
	mux  *http.ServeMux

	closeCtx    context.Context
	closeCancel context.CancelFunc

	voiceMu     sync.Mutex
	voiceCancel context.CancelFunc
	voiceGen    atomic.Uint64
	reportGen   atomic.Uint64
	audioSeq    atomic.Uint64
	lastLSConn  atomic.Bool

	dispatchMu sync.Mutex
	dispatched map[string]dispatchedTask
	reported   map[string]time.Time

	watchPollInterval time.Duration
	watchStopGrace    time.Duration
}

// New constructs the HTTP server and registers all routes.
func New(deps Dependencies) *Server {
	if deps.ControlExec == nil {
		deps.ControlExec = control.NewExecutor()
	}
	if deps.DesktopExec == nil {
		deps.DesktopExec = control.NewDesktopExecutor()
	}
	if deps.ControlAudit == nil {
		deps.ControlAudit = control.NewAuditLog("")
	}
	if deps.ControlLimiter == nil {
		deps.ControlLimiter = control.NewRateLimiter(nil)
	}
	if deps.Contacts == nil {
		deps.Contacts, _ = control.NewContactStore("")
	}
	closeCtx, closeCancel := context.WithCancel(context.Background())
	s := &Server{
		deps:              deps,
		mux:               http.NewServeMux(),
		closeCtx:          closeCtx,
		closeCancel:       closeCancel,
		dispatched:        make(map[string]dispatchedTask),
		reported:          make(map[string]time.Time),
		watchPollInterval: 3 * time.Second,
		watchStopGrace:    1500 * time.Millisecond,
	}
	if deps.Dispatcher != nil {
		s.lastLSConn.Store(deps.Dispatcher.LSConnected())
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

func (s *Server) sessionReconcileLoop() {
	ticker := time.NewTicker(2500 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-s.closeCtx.Done():
			return
		case <-ticker.C:
			s.reconcileSessionsOnce()
		}
	}
}

func (s *Server) broadcastLSStatusIfChanged() {
	if s.deps.Dispatcher == nil || s.deps.Hub == nil {
		return
	}
	cur := s.deps.Dispatcher.LSConnected()
	if s.lastLSConn.Swap(cur) != cur {
		s.deps.Hub.Broadcast("ls_status", map[string]any{
			"lsConnected": cur,
		})
	}
}

func (s *Server) reconcileSessionsOnce() {
	if s.deps.Machine == nil {
		return
	}
	lsMap := map[string]state.LSConvState{}
	now := time.Now()
	if s.deps.Dispatcher != nil && s.deps.Dispatcher.LSConnected() {
		ctx, cancel := context.WithTimeout(s.closeCtx, 2*time.Second)
		convs, err := s.deps.Dispatcher.ListConversations(ctx, 30)
		cancel()
		s.broadcastLSStatusIfChanged()
		if err == nil {
			for _, c := range convs {
				st := state.LSConvState{
					RunState: c.RunState,
					Title:    c.Title,
					Summary:  c.Summary,
				}
				tail := agy.InspectConversationTranscript(c.ID)
				if tail.Found {
					st.TranscriptTerminal = tail.IsTerminal
					st.TranscriptCanceled = tail.IsCanceled
					// Antigravity LS reports RUN_STATE_IDLE while a conversation is blocked
					// on a user approval/question dialog, whereas transcript.jsonl ends on
					// a PLANNER_RESPONSE with pending tool_calls and no result step yet.
					// Require >=1.5s settle age so a fresh PLANNER_RESPONSE written just before
					// LS flips IDLE -> RUNNING never triggers a transient false approval flash.
					tailAge := now.Sub(tail.ModTime)
					if c.RunState == "RUN_STATE_IDLE" && tail.HasPendingToolCall && tailAge >= 1500*time.Millisecond && tailAge <= 12*time.Hour {
						st.PendingApproval = true
						st.ApprovalTool = tail.ToolName
						st.ApprovalSummary = tail.ToolSummary
					} else if c.RunState == "RUN_STATE_RUNNING" && tail.HasPendingToolCall && tail.ExplicitApprovalTool && tailAge >= 2*time.Second {
						st.PendingApproval = true
						st.ApprovalTool = tail.ToolName
						st.ApprovalSummary = tail.ToolSummary
					}
				}
				lsMap[c.ID] = st
			}
		}
	}
	var isOwn func(string) bool
	if s.deps.Companion != nil {
		isOwn = func(id string) bool {
			return s.deps.Companion.IsOwnHook(id, "", "")
		}
	}
	isOrphanTerminal := func(convID string) bool {
		tail := agy.InspectConversationTranscript(convID)
		return tail.Found && tail.IsTerminal && !tail.HasPendingToolCall
	}
	s.deps.Machine.ReconcileSessionsWithOrphanCheck(lsMap, isOwn, isOrphanTerminal)
}

// Close cancels any in-flight voice/synthesis and background watcher goroutines cleanly during shutdown.
func (s *Server) Close() {
	s.closeCancel()
	s.cancelVoiceTurn()
}

// isAllowedOrigin permits only local loopback browser origins (http://127.0.0.1*,
// http://localhost*, http://[::1]*) and "null" (for local file:// WKWebViews).
func isAllowedOrigin(origin string) bool {
	if origin == "null" {
		return true
	}
	u, err := url.Parse(origin)
	if err != nil {
		return false
	}
	if u.Scheme != "http" || u.User != nil || u.Host == "" || u.Path != "" || u.RawQuery != "" || u.Fragment != "" {
		return false
	}
	if port := u.Port(); port != "" {
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 {
			return false
		}
	}
	host := strings.ToLower(u.Hostname())
	return host == "127.0.0.1" || host == "localhost" || host == "::1"
}

// Handler returns the root http.Handler with strict loopback/null CORS enforcement.
// Native clients without an Origin header (Swift URLSession, curl, hooks, MCP) pass through;
// external browser origins are rejected with 403 Forbidden.
func (s *Server) Handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := strings.TrimSpace(r.Header.Get("Origin"))
		if origin != "" {
			if !isAllowedOrigin(origin) {
				writeError(w, http.StatusForbidden, "forbidden origin")
				return
			}
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Add("Vary", "Origin")
			w.Header().Set("Access-Control-Allow-Methods", "GET, POST, DELETE, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Content-Type, Range")
			w.Header().Set("Access-Control-Expose-Headers", "Content-Length, Content-Range, Content-Type")
		}
		if r.Method == http.MethodOptions {
			w.WriteHeader(http.StatusNoContent)
			return
		}
		s.mux.ServeHTTP(w, r)
	})
}

func (s *Server) registerRoutes() {
	// 4.1 Status & SSE
	s.mux.HandleFunc("GET /api/health", s.handleHealth)
	s.mux.HandleFunc("GET /api/state", s.handleState)
	s.mux.HandleFunc("GET /api/events", s.handleEvents)

	// 4.2 Config, Personas, Voices, Packs & Static Assets
	s.mux.HandleFunc("GET /api/config", s.handleGetConfig)
	s.mux.HandleFunc("POST /api/config", s.handlePostConfig)
	s.mux.HandleFunc("GET /api/personas", s.handlePersonas)
	s.mux.HandleFunc("GET /api/personas/template", s.handlePersonaTemplate)
	s.mux.HandleFunc("POST /api/personas/import", s.handleImportPersona)
	s.mux.HandleFunc("DELETE /api/personas/{id}", s.handleDeletePersona)
	s.mux.HandleFunc("GET /api/voices", s.handleVoices)
	s.mux.HandleFunc("POST /api/voices/import", s.handleImportVoice)
	s.mux.HandleFunc("DELETE /api/voices/{id}", s.handleDeleteVoice)
	s.mux.HandleFunc("GET /api/packs", s.handlePacks)
	s.mux.HandleFunc("POST /api/packs/import-3d", s.handleImport3DPack)
	s.mux.HandleFunc("POST /api/packs/import-pack", s.handleImportGeneralPack)
	s.mux.HandleFunc("DELETE /api/packs/{id}", s.handleDeletePack)
	s.mux.HandleFunc("GET /packs/", s.handlePackAsset)
	s.mux.HandleFunc("GET /audio/", s.handleAudioAsset)

	// 4.3 Voice, Interaction, Approval, Quota
	s.mux.HandleFunc("POST /api/voice/input", s.handleVoiceInput)
	s.mux.HandleFunc("POST /api/voice/transcribe", s.handleVoiceTranscribe)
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

	// 4.4 Multi-Agent Integration, Hooks & LS Runtime Context Sync
	s.mux.HandleFunc("GET /api/agents", s.handleListAgents)
	s.mux.HandleFunc("POST /api/agents/{agent}/install", s.handleInstallAgent)
	s.mux.HandleFunc("POST /api/agents/{agent}/uninstall", s.handleUninstallAgent)
	s.mux.HandleFunc("POST /api/agents/{agent}/hook/{event}", s.handleAgentHook)
	s.mux.HandleFunc("POST /api/agents/{agent}/event", s.handleAgentWebhookEvent)
	s.mux.HandleFunc("POST /api/hooks/{event}", s.handleHook)
	s.mux.HandleFunc("POST /api/ls/connect", s.handleLSConnect)

	// 4.5 macOS Computer Control, Safety Policies, Audit & Permissions
	s.mux.HandleFunc("GET /api/control/status", s.handleControlStatus)
	s.mux.HandleFunc("GET /api/control/history", s.handleControlHistory)
	s.mux.HandleFunc("POST /api/control/execute", s.handleControlExecute)
	s.mux.HandleFunc("POST /api/control/desktop/execute", s.handleControlDesktopExecute)
	s.mux.HandleFunc("POST /api/control/permissions/check", s.handleControlPermissionsCheck)
	s.mux.HandleFunc("GET /api/control/contacts", s.handleControlContactsList)
	s.mux.HandleFunc("POST /api/control/contacts", s.handleControlContactsUpsert)
	s.mux.HandleFunc("POST /api/control/contacts/import", s.handleControlContactsImport)
	s.mux.HandleFunc("POST /api/control/contacts/resolve", s.handleControlContactsResolve)
	s.mux.HandleFunc("DELETE /api/control/contacts/{id}", s.handleControlContactsDelete)
}

func (s *Server) handleHealth(w http.ResponseWriter, r *http.Request) {
	cfg := s.deps.ConfigStore.Get()
	writeJSON(w, http.StatusOK, model.HealthResponse{
		OK:          true,
		Version:     model.Version,
		LSConnected: s.deps.Dispatcher.LSConnected(),
		TTSStatus:   s.deps.TTS.Status(),
		RuntimeMode: cfg.RuntimeMode,
	})
}

func (s *Server) handleState(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.deps.Machine.Snapshot())
}

func (s *Server) handleEvents(w http.ResponseWriter, r *http.Request) {
	snap := s.deps.Machine.Snapshot()
	s.deps.Hub.ServeHTTP(w, r, snap)
}

func (s *Server) handleGetConfig(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.deps.ConfigStore.Get())
}

func (s *Server) handlePostConfig(w http.ResponseWriter, r *http.Request) {
	var patch model.ConfigPatch
	if err := decodeJSON(r.Body, &patch); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	prev := s.deps.ConfigStore.Get()

	// When switching packId with autoMatchPackPersona enabled, automatically align personaId & voiceId
	// to the new pack's recommendedPersonaId & recommendedVoiceId unless explicitly specified in the same patch.
	autoMatch := prev.AutoMatchPackPersona
	if patch.AutoMatchPackPersona != nil {
		autoMatch = *patch.AutoMatchPackPersona
	}
	if autoMatch && patch.PackID != nil && strings.TrimSpace(*patch.PackID) != "" && *patch.PackID != prev.PackID && s.deps.PackLoader != nil {
		if pk, ok := s.deps.PackLoader.Get(*patch.PackID); ok {
			if patch.PersonaID == nil && pk.RecommendedPersonaID != "" && personas.Valid(pk.RecommendedPersonaID) {
				recPersona := pk.RecommendedPersonaID
				patch.PersonaID = &recPersona
			}
			if patch.VoiceID == nil && pk.RecommendedVoiceID != "" && voices.Valid(pk.RecommendedVoiceID) {
				recVoice := voices.ResolveVoiceID(pk.RecommendedVoiceID)
				patch.VoiceID = &recVoice
			}
		}
	}

	updated, err := s.deps.ConfigStore.Update(patch)
	if err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	s.deps.Machine.BroadcastConfig(updated)
	if updated.RuntimeMode == model.RuntimeModeMinimal && (prev.RuntimeMode != model.RuntimeModeMinimal || s.deps.TTS.Status() != tts.StatusSleeping) {
		s.cancelVoiceTurn()
		s.deps.Hub.Broadcast("audio_stop", model.AudioStopEvent{Reason: "minimal_mode"})
		go s.deps.TTS.Shutdown(s.closeCtx)
	} else if prev.TTSEnabled && !updated.TTSEnabled {
		s.cancelVoiceTurn()
		s.deps.Hub.Broadcast("audio_stop", model.AudioStopEvent{Reason: "muted"})
	}
	if prev.PersonaID != updated.PersonaID && prev.PackID == updated.PackID {
		p := personas.MustGet(updated.PersonaID)
		s.deps.Machine.ShowBubble(p.PickLineForUser("switch", updated.UserNickname), p.DefaultEmotion, 5000, "status")
	}
	writeJSON(w, http.StatusOK, updated)
}

func (s *Server) handlePersonas(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, personas.All())
}

func (s *Server) handleVoices(w http.ResponseWriter, r *http.Request) {
	if live, err := s.deps.TTS.FetchVoices(r.Context()); err == nil && len(live) > 0 {
		seen := make(map[string]bool, len(live))
		for _, v := range live {
			seen[v.ID] = true
		}
		for _, v := range voices.All() {
			if v.IsCustom && !seen[v.ID] {
				live = append(live, v)
			}
		}
		writeJSON(w, http.StatusOK, live)
		return
	}
	writeJSON(w, http.StatusOK, voices.All())
}

func (s *Server) handlePacks(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, s.deps.PackLoader.List())
}

type import3DJSONRequest struct {
	FilePath    string   `json:"filePath"`
	Name        string   `json:"name"`
	SelfName    string   `json:"selfName"`
	Archetype   string   `json:"archetype"`
	Accessories []string `json:"accessories"`
	Activate    bool     `json:"activate"`
}

func (s *Server) handleImport3DPack(w http.ResponseWriter, r *http.Request) {
	if s.deps.PackLoader == nil {
		writeError(w, http.StatusServiceUnavailable, "pack loader unavailable")
		return
	}
	// Cap total request body at 120 MiB + 2 MiB multipart header margin.
	r.Body = http.MaxBytesReader(w, r.Body, packs.MaxImport3DBytes+(2<<20))

	contentType := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	var (
		params   packs.Import3DParams
		activate bool
	)

	if strings.HasPrefix(contentType, "multipart/form-data") {
		if err := r.ParseMultipartForm(32 << 20); err != nil {
			var maxBytesErr *http.MaxBytesError
			if errors.As(err, &maxBytesErr) {
				writeError(w, http.StatusRequestEntityTooLarge, packs.ErrFileTooLarge.Error())
				return
			}
			writeError(w, http.StatusBadRequest, "invalid multipart form: "+err.Error())
			return
		}
		defer func() {
			if r.MultipartForm != nil {
				_ = r.MultipartForm.RemoveAll()
			}
		}()

		file, header, err := r.FormFile("file")
		if err != nil {
			// Fallback to "model" field name in case a client named the file field "model".
			file, header, err = r.FormFile("model")
		}
		if err != nil {
			writeError(w, http.StatusBadRequest, "multipart field 'file' is required")
			return
		}
		defer file.Close()

		var rawAcc []string
		if r.MultipartForm != nil {
			rawAcc = append(rawAcc, r.MultipartForm.Value["accessories"]...)
			rawAcc = append(rawAcc, r.MultipartForm.Value["accessories[]"]...)
		}
		actStr := strings.ToLower(strings.TrimSpace(r.FormValue("activate")))
		activate = actStr == "true" || actStr == "1"

		params = packs.Import3DParams{
			Reader:      file,
			FileName:    header.Filename,
			Name:        r.FormValue("name"),
			SelfName:    r.FormValue("selfName"),
			Archetype:   r.FormValue("archetype"),
			Accessories: rawAcc,
		}
	} else {
		var req import3DJSONRequest
		if err := decodeJSON(r.Body, &req); err != nil {
			var maxBytesErr *http.MaxBytesError
			if errors.As(err, &maxBytesErr) {
				writeError(w, http.StatusRequestEntityTooLarge, packs.ErrFileTooLarge.Error())
				return
			}
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		if strings.TrimSpace(req.FilePath) == "" {
			writeError(w, http.StatusBadRequest, "filePath is required")
			return
		}
		activate = req.Activate
		params = packs.Import3DParams{
			FilePath:    req.FilePath,
			FileName:    filepath.Base(req.FilePath),
			Name:        req.Name,
			SelfName:    req.SelfName,
			Archetype:   req.Archetype,
			Accessories: req.Accessories,
		}
	}

	imported, err := s.deps.PackLoader.Import3D(params)
	if err != nil {
		var maxBytesErr *http.MaxBytesError
		switch {
		case errors.As(err, &maxBytesErr), errors.Is(err, packs.ErrFileTooLarge):
			writeError(w, http.StatusRequestEntityTooLarge, packs.ErrFileTooLarge.Error())
		case errors.Is(err, packs.ErrInvalidGLTFMagic),
			errors.Is(err, packs.ErrInvalidFBXMagic),
			errors.Is(err, packs.ErrUnsupportedFormat),
			errors.Is(err, packs.ErrMissingModelInput),
			errors.Is(err, packs.ErrInvalidPath),
			errors.Is(err, os.ErrNotExist):
			writeError(w, http.StatusBadRequest, err.Error())
		default:
			writeError(w, http.StatusBadRequest, err.Error())
		}
		return
	}

	if activate {
		prev := s.deps.ConfigStore.Get()
		packID := imported.ID
		patch := model.ConfigPatch{
			PackID: &packID,
		}
		if prev.AutoMatchPackPersona {
			if imported.RecommendedPersonaID != "" && personas.Valid(imported.RecommendedPersonaID) {
				recPersona := imported.RecommendedPersonaID
				patch.PersonaID = &recPersona
			}
			if imported.RecommendedVoiceID != "" && voices.Valid(imported.RecommendedVoiceID) {
				recVoice := voices.ResolveVoiceID(imported.RecommendedVoiceID)
				patch.VoiceID = &recVoice
			}
		}
		if updated, uErr := s.deps.ConfigStore.Update(patch); uErr == nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":   true,
		"pack": imported,
	})
}

type importGeneralPackJSONRequest struct {
	FilePath  string `json:"filePath"`
	DirPath   string `json:"dirPath"`
	Name      string `json:"name"`
	SelfName  string `json:"selfName"`
	Archetype string `json:"archetype"`
	Activate  *bool  `json:"activate"`
}

func (s *Server) handleImportGeneralPack(w http.ResponseWriter, r *http.Request) {
	if s.deps.PackLoader == nil {
		writeError(w, http.StatusInternalServerError, "pack loader not configured")
		return
	}

	var params packs.ImportPackParams
	activate := true
	contentType := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))

	if strings.HasPrefix(contentType, "multipart/form-data") {
		r.Body = http.MaxBytesReader(w, r.Body, packs.MaxImportPackZipBytes+(4<<20))
		if err := r.ParseMultipartForm(16 << 20); err != nil {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("解析上传素材包失败：%v", err))
			return
		}
		if r.MultipartForm != nil {
			defer r.MultipartForm.RemoveAll()
		}
		file, header, err := r.FormFile("file")
		if err != nil {
			writeError(w, http.StatusBadRequest, "缺少上传文件字段 file")
			return
		}
		defer file.Close()

		params.Reader = file
		params.FileName = header.Filename
		params.Name = strings.TrimSpace(r.FormValue("name"))
		params.SelfName = strings.TrimSpace(r.FormValue("selfName"))
		params.Archetype = strings.TrimSpace(r.FormValue("archetype"))
		if rawAct := strings.TrimSpace(r.FormValue("activate")); rawAct != "" {
			activate = !(strings.EqualFold(rawAct, "false") || rawAct == "0")
		}
	} else {
		var req importGeneralPackJSONRequest
		if err := decodeJSON(r.Body, &req); err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		params.FilePath = strings.TrimSpace(req.FilePath)
		params.DirPath = strings.TrimSpace(req.DirPath)
		params.Name = strings.TrimSpace(req.Name)
		params.SelfName = strings.TrimSpace(req.SelfName)
		params.Archetype = strings.TrimSpace(req.Archetype)
		if req.Activate != nil {
			activate = *req.Activate
		}
	}

	imported, err := s.deps.PackLoader.ImportPack(params)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, packs.ErrPackArchiveTooLarge) {
			status = http.StatusRequestEntityTooLarge
		}
		writeError(w, status, err.Error())
		return
	}

	if activate {
		packID := imported.ID
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{PackID: &packID}); uErr == nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":   true,
		"pack": imported,
	})
}

func (s *Server) handleDeletePack(w http.ResponseWriter, r *http.Request) {
	if s.deps.PackLoader == nil {
		writeError(w, http.StatusInternalServerError, "pack loader not configured")
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	if err := s.deps.PackLoader.DeleteCustomPack(id); err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, packs.ErrPackNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, packs.ErrPackBuiltinProtected) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	if s.deps.ConfigStore.Get().PackID == id {
		fallback := s.deps.PackLoader.ResolveValidPackID("")
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{PackID: &fallback}); uErr == nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deletedId": id})
}

type importVoiceJSONRequest struct {
	ID          string  `json:"id"`
	Name        string  `json:"name"`
	Tagline     string  `json:"tagline"`
	Description string  `json:"description"`
	Archetype   string  `json:"archetype"`
	Speed       float64 `json:"speed"`
	RefText     string  `json:"refText"`
	SampleText  string  `json:"sampleText"`
	FilePath    string  `json:"filePath"`
	Activate    *bool   `json:"activate"`
}

func (s *Server) handleImportVoice(w http.ResponseWriter, r *http.Request) {
	var params voices.ImportVoiceParams
	activate := true
	contentType := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))

	if strings.HasPrefix(contentType, "multipart/form-data") {
		r.Body = http.MaxBytesReader(w, r.Body, voices.MaxImportVoiceWAVBytes+(2<<20))
		if err := r.ParseMultipartForm(8 << 20); err != nil {
			writeError(w, http.StatusBadRequest, fmt.Sprintf("解析上传音频失败：%v", err))
			return
		}
		if r.MultipartForm != nil {
			defer r.MultipartForm.RemoveAll()
		}
		file, header, err := r.FormFile("file")
		if err != nil {
			writeError(w, http.StatusBadRequest, "缺少音频文件字段 file")
			return
		}
		defer file.Close()

		params.Reader = file
		params.FileName = header.Filename
		params.ID = strings.TrimSpace(r.FormValue("id"))
		params.Name = strings.TrimSpace(r.FormValue("name"))
		params.Tagline = strings.TrimSpace(r.FormValue("tagline"))
		params.Description = strings.TrimSpace(r.FormValue("description"))
		params.Archetype = strings.TrimSpace(r.FormValue("archetype"))
		params.RefText = strings.TrimSpace(r.FormValue("refText"))
		params.SampleText = strings.TrimSpace(r.FormValue("sampleText"))
		if rawSpd := strings.TrimSpace(r.FormValue("speed")); rawSpd != "" {
			if spd, pErr := strconv.ParseFloat(rawSpd, 64); pErr == nil {
				params.Speed = spd
			}
		}
		if rawAct := strings.TrimSpace(r.FormValue("activate")); rawAct != "" {
			activate = !(strings.EqualFold(rawAct, "false") || rawAct == "0")
		}
	} else {
		var req importVoiceJSONRequest
		if err := decodeJSON(r.Body, &req); err != nil {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		params.ID = req.ID
		params.Name = req.Name
		params.Tagline = req.Tagline
		params.Description = req.Description
		params.Archetype = req.Archetype
		params.Speed = req.Speed
		params.RefText = req.RefText
		params.SampleText = req.SampleText
		params.FilePath = req.FilePath
		if req.Activate != nil {
			activate = *req.Activate
		}
	}

	imported, err := voices.ImportCustom(params)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, voices.ErrVoiceTooLarge) {
			status = http.StatusRequestEntityTooLarge
		}
		writeError(w, status, err.Error())
		return
	}

	if activate {
		vid := imported.ID
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{VoiceID: &vid}); uErr == nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":    true,
		"voice": imported,
	})
}

func (s *Server) handleDeleteVoice(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if err := voices.DeleteCustom(id); err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, voices.ErrVoiceNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, voices.ErrVoiceBuiltin) {
			status = http.StatusForbidden
		}
		writeError(w, status, err.Error())
		return
	}
	if s.deps.ConfigStore.Get().VoiceID == id {
		fallback := "neko_sweet"
		if updated, uErr := s.deps.ConfigStore.Update(model.ConfigPatch{VoiceID: &fallback}); uErr == nil {
			s.deps.Machine.BroadcastConfig(updated)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deletedId": id})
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
			s.deps.Machine.BroadcastConfig(updated)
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
			s.deps.Machine.BroadcastConfig(updated)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "deletedId": id})
}

func (s *Server) handlePackAsset(w http.ResponseWriter, r *http.Request) {
	// URL format: /packs/<packId>/<relPath> (also serves /packs/_animations/... and /packs/_vendor/...)
	// Inspect raw escaped path too so %2e%2e traversal attempts are blocked.
	rawPath := r.URL.EscapedPath()
	if strings.Contains(strings.ToLower(rawPath), "%2e%2e") || strings.Contains(rawPath, "..") {
		writeError(w, http.StatusForbidden, "invalid asset path")
		return
	}
	trimmed := strings.TrimPrefix(r.URL.Path, "/packs/")
	packID, relPath, ok := strings.Cut(trimmed, "/")
	if !ok || packID == "" || relPath == "" {
		writeError(w, http.StatusNotFound, "pack asset not found")
		return
	}
	absPath, err := s.deps.PackLoader.ResolveAsset(packID, relPath)
	if err != nil {
		if errors.Is(err, packs.ErrInvalidPath) {
			writeError(w, http.StatusForbidden, "invalid asset path")
			return
		}
		writeError(w, http.StatusNotFound, "pack asset not found")
		return
	}
	switch strings.ToLower(filepath.Ext(absPath)) {
	case ".vrm", ".vrma", ".glb":
		w.Header().Set("Content-Type", "model/gltf-binary")
	case ".gltf":
		w.Header().Set("Content-Type", "model/gltf+json")
	case ".fbx":
		w.Header().Set("Content-Type", "application/octet-stream")
	case ".bvh":
		w.Header().Set("Content-Type", "text/plain")
	case ".js", ".mjs":
		w.Header().Set("Content-Type", "application/javascript; charset=utf-8")
	case ".json":
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
	}
	w.Header().Set("Cache-Control", "no-cache, must-revalidate")
	http.ServeFile(w, r, absPath)
}

func (s *Server) handleAudioAsset(w http.ResponseWriter, r *http.Request) {
	rawID := strings.TrimPrefix(r.URL.Path, "/audio/")
	if rawID == "" || strings.Contains(rawID, "/") {
		writeError(w, http.StatusNotFound, "audio not found")
		return
	}
	wav, ok := s.deps.AudioCache.Get(rawID)
	if !ok {
		writeError(w, http.StatusNotFound, "audio not found")
		return
	}
	w.Header().Set("Content-Type", "audio/wav")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(wav)
}

type voiceInputRequest struct {
	Text   string `json:"text"`
	Mode   string `json:"mode"`   // auto | dispatch
	Target string `json:"target"` // app_sidebar | cli
}

type voiceInputResponse struct {
	OK             bool   `json:"ok"`
	Route          string `json:"route"`
	ConversationID string `json:"conversationId,omitempty"`
}

func (s *Server) handleVoiceInput(w http.ResponseWriter, r *http.Request) {
	var req voiceInputRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	text := strings.TrimSpace(req.Text)
	if text == "" {
		writeError(w, http.StatusBadRequest, "text is required")
		return
	}
	mode := strings.ToLower(strings.TrimSpace(req.Mode))
	if mode == "" {
		mode = "auto"
	}
	target := strings.ToLower(strings.TrimSpace(req.Target))
	if target == "" {
		target = "app_sidebar"
	}

	// Cancel any in-flight voice output or active showcase before starting a new turn.
	cfg := s.deps.ConfigStore.Get()
	if cfg.RuntimeMode == model.RuntimeModeMinimal {
		s.deps.Machine.ShowBubble("🪶 当前为极简模式，语音交流已关闭（可在设置中心或菜单栏切回超级模式）", model.EmotionNeutral, 4200, "status")
		writeError(w, http.StatusConflict, "minimal mode: voice interaction is disabled")
		return
	}
	turnCtx, turnGen := s.beginVoiceTurn()
	_, stoppedShowcase := s.deps.Machine.StopShowcase()
	p := personas.MustGet(cfg.PersonaID)

	if mode == "auto" && stoppedShowcase && agy.IsStopShowcaseIntent(text) {
		msg := "好嘛，已经把表情动作演示停下来啦~"
		em := p.EmotionForState(model.StateIdle)
		s.deps.Machine.SetState(model.StateIdle, msg, em, 3200, "status", 0)
		s.emitCueForVoice(model.CuePoke, cfg.VoiceID, "", em, true)
		s.emitVoiceTurnDone(turnGen, cfg.TTSEnabled, "chat")
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "chat",
		})
		return
	}

	if mode == "dispatch" {
		route, convID, err := s.dispatchVoiceTaskMultiAgent(r.Context(), cfg, p, text, target, turnCtx, turnGen)
		if err != nil {
			errMsg := "新开会话失败了：" + err.Error()
			if errors.Is(err, agy.ErrLSNotConnected) {
				errMsg = "还没检测到可用的 Agent 派活连接哦~ 可在设置中心「AI Agent 接入」一键连接 Antigravity / Claude Code / Codex / Cursor！"
			}
			s.deps.Machine.SetState(model.StateError, errMsg, model.EmotionWorried, 6500, "error", 6*time.Second)
			s.emitCue(model.CueError, "", model.EmotionWorried, true)
			s.emitVoiceTurnDone(turnGen, cfg.TTSEnabled, "error")
			writeError(w, http.StatusBadGateway, err.Error())
			return
		}
		log.Printf("voice input (mode=dispatch): target=%s route=%s convID=%s lsConnected=%v", target, route, convID, s.deps.Dispatcher.LSConnected())
		s.trackDispatchedTask(convID, text, route)
		ack := p.PickLineForUser("dispatch", cfg.UserNickname)
		s.deps.Machine.SetState(model.StateWorking, ack, p.EmotionForState(model.StateHappy), 5000, "chat", 0)
		go func() {
			hasAudio := s.speakSingle(turnCtx, turnGen, ack, cfg.VoiceID, p.EmotionForState(model.StateHappy), model.CueHappy, true)
			if turnCtx.Err() == nil {
				s.emitVoiceTurnDone(turnGen, hasAudio, route)
			}
		}()
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:             true,
			Route:          route,
			ConversationID: convID,
		})
		return
	}

	// mode == "auto": fast-path explicit expression/motion showcase or unambiguous macOS control commands.
	if agy.IsShowcaseIntent(text) {
		go s.runVoiceShowcase(turnCtx, turnGen, cfg, p)
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    true,
			Route: "showcase",
		})
		return
	}
	if localAction, ok := control.ParseLocalIntent(text); ok {
		localAction.Source = "voice"
		res := s.submitControlAction(localAction, true)
		speakText := res.Message
		if res.Denied {
			speakText = res.Error
		} else if !res.OK {
			speakText = res.Error
		} else if res.RequiresConfirmation {
			if rr := res.RecipientResolution; rr != nil && rr.Ambiguous {
				speakText = "检测到多个相近联系人，未自动替换，我先弹确认卡给你核对一下哦~"
			} else if rr != nil && rr.Corrected {
				speakText = fmt.Sprintf("已把联系人从「%s」纠正为「%s」，我先弹确认卡给你核对一下哦~", rr.Input, rr.Canonical)
			} else {
				speakText = "涉及安全操作，我先弹确认卡给你核对一下哦~"
			}
		}
		if speakText != "" {
			em := p.EmotionForState(model.StateHappy)
			if res.Denied || !res.OK {
				em = model.EmotionWorried
			}
			go func(line string, emo model.Emotion) {
				hasAudio := s.speakSingle(turnCtx, turnGen, line, cfg.VoiceID, emo, "", false)
				if turnCtx.Err() == nil {
					s.emitVoiceTurnDone(turnGen, hasAudio, "control")
				}
			}(speakText, em)
		} else {
			s.emitVoiceTurnDone(turnGen, false, "control")
		}
		writeJSON(w, http.StatusOK, voiceInputResponse{
			OK:    res.OK,
			Route: "control",
		})
		return
	}

	s.deps.Machine.SetState(model.StateThinking, p.PickLineForUser("thinking", cfg.UserNickname), p.EmotionForState(model.StateThinking), 8000, "status", 0)

	type routeOutcome struct {
		route  string
		convID string
	}
	routeCh := make(chan routeOutcome, 1)
	var routeOnce sync.Once
	reportRoute := func(route, convID string) {
		routeOnce.Do(func() {
			routeCh <- routeOutcome{route: route, convID: convID}
		})
	}

	sentCh := make(chan string, 32)
	splitter := agy.NewSentenceSplitter(4)
	emotion := p.EmotionForState(model.StateSpeaking)
	var showcaseRequested atomic.Bool

	// Start ordered sentence TTS consumer goroutine.
	go s.consumeSpeechQueue(turnCtx, turnGen, sentCh, cfg.VoiceID, emotion, &showcaseRequested)

	// Build 4-layer dynamic persona prompt + runtime context (Pack identity + live SystemSnapshot + clock).
	var activePack *model.PackManifest
	var packSelfName, packBio string
	if s.deps.PackLoader != nil {
		if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok {
			activePack = &pk
			packSelfName = pk.SelfName
			packBio = pk.CharacterBio
		}
	}
	now := time.Now()
	liveSystemSummary := s.enrichedSystemSummary()
	rtCtx := personas.RuntimeContext{
		Now:             now,
		MoodScore:       s.deps.Machine.MoodScore(),
		SystemSummary:   liveSystemSummary,
		SessionsSummary: s.deps.Machine.SessionsSummary(),
	}
	dynamicPrompt := personas.BuildSystemPrompt(p, activePack, cfg, rtCtx)
	compCtx := agy.CompanionContext{
		PackSelfName:    packSelfName,
		PackBio:         packBio,
		SystemSummary:   rtCtx.SystemSummary,
		SessionsSummary: rtCtx.SessionsSummary,
		Now:             now,
	}

	// Run companion brain turn asynchronously so sentences stream immediately.
	go func() {
		defer close(sentCh)

		var fullReply strings.Builder
		reply, err := s.deps.Companion.ChatWithContext(
			turnCtx,
			dynamicPrompt,
			compCtx,
			text,
			func(route string, dispatchPrompt string) {
				switch route {
				case "dispatch":
					rName, convID, dErr := s.dispatchVoiceTaskMultiAgent(turnCtx, cfg, p, dispatchPrompt, target, turnCtx, turnGen)
					s.broadcastLSStatusIfChanged()
					if dErr == nil {
						log.Printf("voice input (mode=auto): target=%s route=%s convID=%s lsConnected=%v", target, rName, convID, s.deps.Dispatcher.LSConnected())
						s.trackDispatchedTask(convID, dispatchPrompt, rName)
						reportRoute(rName, convID)
						return
					}
					log.Printf("dispatch_app failed (CLI fallback disabled): %v", dErr)
					if errors.Is(dErr, agy.ErrLSNotConnected) {
						s.deps.Machine.ShowBubble("⚠️ 还没同步到 Antigravity 侧边栏令牌（底部 Terminal 面板拿不到令牌哦）。请在 Antigravity 左侧 AI 对话框发一句 /pet-connect 即可 1 秒接通~", model.EmotionWorried, 8000, "error")
					} else {
						s.deps.Machine.ShowBubble("⚠️ 新开 Antigravity 会话失败："+dErr.Error(), model.EmotionWorried, 8000, "error")
					}
					reportRoute("chat", "")
				case "control":
					reportRoute("control", "")
					go s.parseAndRunControlJSON(dispatchPrompt, "voice", true)
				case "showcase":
					showcaseRequested.Store(true)
					reportRoute("showcase", "")
				default:
					reportRoute("chat", "")
				}
			},
			func(delta string) {
				if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
					return
				}
				fullReply.WriteString(delta)
				for _, clause := range splitter.Feed(delta) {
					s.enqueueSentence(turnCtx, turnGen, sentCh, clause, emotion)
				}
			},
		)
		if err != nil && turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			log.Printf("companion brain turn failed (falling back): %v", err)
			if agy.IsStopShowcaseIntent(text) {
				reportRoute("chat", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, "好嘛，那我就先停下表情演示啦~", emotion)
				return
			}
			if agy.IsShowcaseIntent(text) {
				showcaseRequested.Store(true)
				reportRoute("showcase", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, p.PickLineForUser("showcase_start", cfg.UserNickname), emotion)
				return
			}
			// Offline / no-agy graceful fallback: use local heuristic router + persona line (session-only, never CLI).
			if agy.HeuristicShouldDispatch(text) {
				route, convID, dErr := s.dispatchVoiceTaskMultiAgent(turnCtx, cfg, p, text, target, turnCtx, turnGen)
				s.broadcastLSStatusIfChanged()
				if dErr == nil {
					log.Printf("voice input (mode=auto heuristic): target=%s route=%s convID=%s lsConnected=%v", target, route, convID, s.deps.Dispatcher.LSConnected())
					s.trackDispatchedTask(convID, text, route)
					reportRoute(route, convID)
					ack := p.PickLineForUser("dispatch", cfg.UserNickname)
					s.enqueueSentence(turnCtx, turnGen, sentCh, ack, p.EmotionForState(model.StateHappy))
					return
				}
				reportRoute("chat", "")
				s.enqueueSentence(turnCtx, turnGen, sentCh, "还没同步到 Antigravity 侧边栏令牌（底部终端拿不到哦），在 Antigravity 左侧 AI 对话框发一句 /pet-connect 就能 1 秒热接通！", model.EmotionWorried)
				return
			}
			reportRoute("chat", "")
			fallback := "唔…我刚刚大脑信号闪断了一下，没处理到你的问题，可以再跟我说一遍吗？"
			s.enqueueSentence(turnCtx, turnGen, sentCh, fallback, model.EmotionWorried)
			return
		}

		if turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
			if rem := splitter.Flush(); rem != "" {
				s.enqueueSentence(turnCtx, turnGen, sentCh, rem, emotion)
			}
			if (reply.IsShowcase || showcaseRequested.Load()) && strings.TrimSpace(reply.SpokenText) == "" {
				s.enqueueSentence(turnCtx, turnGen, sentCh, p.PickLineForUser("showcase_start", cfg.UserNickname), emotion)
			}
			log.Printf("voice input (mode=auto): chat completed (userChars=%d replyChars=%d dispatch=%v showcase=%v)",
				len([]rune(text)), len([]rune(strings.TrimSpace(reply.SpokenText))), reply.IsDispatch, reply.IsShowcase)
		}
		reportRoute("chat", "")
	}()

	// Wait briefly for route classification so the HTTP response carries accurate route & conversationId.
	var res routeOutcome
	select {
	case res = <-routeCh:
	case <-r.Context().Done():
		res = routeOutcome{route: "chat"}
	case <-time.After(4 * time.Second):
		res = routeOutcome{route: "chat"}
	}

	writeJSON(w, http.StatusOK, voiceInputResponse{
		OK:             true,
		Route:          res.route,
		ConversationID: res.convID,
	})
}

func (s *Server) enqueueSentence(ctx context.Context, gen uint64, ch chan<- string, sentence string, emotion model.Emotion) {
	if ctx.Err() != nil || s.voiceGen.Load() != gen || strings.TrimSpace(sentence) == "" {
		return
	}
	snap := s.deps.Machine.Snapshot()
	if snap.State != model.StateSpeaking && snap.State != model.StateApproval {
		s.deps.Machine.SetState(model.StateSpeaking, "", emotion, 0, "", 0)
	}
	select {
	case ch <- sentence:
	case <-ctx.Done():
	}
}

func (s *Server) consumeSpeechQueue(ctx context.Context, gen uint64, sentences <-chan string, voiceID string, emotion model.Emotion, showcaseFlag *atomic.Bool) {
	s.consumeSpeechQueueWithFinalState(ctx, gen, sentences, voiceID, emotion, showcaseFlag, "", 0)
}

func (s *Server) consumeSpeechQueueWithFinalState(
	ctx context.Context,
	gen uint64,
	sentences <-chan string,
	voiceID string,
	emotion model.Emotion,
	showcaseFlag *atomic.Bool,
	finalState model.PetState,
	finalFallback time.Duration,
) {
	first := true
	emittedAudio := false
	voiceID = voices.ResolveVoiceID(voiceID)
	speed := voiceSpeed(voiceID)
	var audioDoneAt time.Time
	recordHold := func(d time.Duration) {
		if d <= 0 {
			return
		}
		now := time.Now()
		if audioDoneAt.Before(now) {
			audioDoneAt = now
		}
		audioDoneAt = audioDoneAt.Add(d)
	}

	type synthResult struct {
		sentence string
		id       string
		wavDur   time.Duration
		ok       bool
	}
	// Parallel TTS prefetch pipeline: synthesizes sentence N+1 in MLX while sentence N is already playing!
	prefetchCh := make(chan chan synthResult, 4)
	go func() {
		defer close(prefetchCh)
		for sentence := range sentences {
			if ctx.Err() != nil || s.voiceGen.Load() != gen {
				return
			}
			resCh := make(chan synthResult, 1)
			select {
			case prefetchCh <- resCh:
			case <-ctx.Done():
				return
			}
			sentCopy := sentence
			cfgSnap := s.deps.ConfigStore.Get()
			if !cfgSnap.TTSEnabled {
				resCh <- synthResult{sentence: sentCopy, ok: false}
				continue
			}
			id, wavDur, ok := s.synthesizeCached(ctx, sentCopy, voiceID, emotion, speed)
			resCh <- synthResult{sentence: sentCopy, id: id, wavDur: wavDur, ok: ok}
		}
	}()

	for resCh := range prefetchCh {
		var sr synthResult
		select {
		case sr = <-resCh:
		case <-ctx.Done():
			return
		}
		if ctx.Err() != nil || s.voiceGen.Load() != gen {
			return
		}
		sentence := sr.sentence
		cfg := s.deps.ConfigStore.Get()
		if cfg.TTSEnabled && sr.ok {
			if sr.wavDur > 0 {
				recordHold(sr.wavDur + 200*time.Millisecond)
			}
			// Tag bubble as speech_sync so audio-capable clients synchronize text display with actual audio playback.
			s.deps.Machine.ShowBubble(sentence, emotion, 7000, "speech_sync")
			s.deps.Hub.Broadcast("audio_play", model.AudioPlayEvent{
				ID:        sr.id,
				URL:       "/audio/" + sr.id + ".wav",
				Cue:       "",
				Text:      sentence,
				Emotion:   emotion,
				Interrupt: first,
			})
			emittedAudio = true
			first = false
			continue
		}
		// Silent mode (TTS disabled) or TTS unavailable fallback: show normal text bubble directly.
		s.deps.Machine.ShowBubble(sentence, emotion, 7500, "chat")
		if cfg.TTSEnabled && first {
			if cueDur := s.cuePlaybackDuration(model.CuePet, voiceID); cueDur > 0 {
				recordHold(cueDur + 150*time.Millisecond)
			}
			s.emitCueForVoice(model.CuePet, voiceID, "", emotion, true)
			emittedAudio = true
			first = false
		}
	}

	if showcaseFlag != nil && showcaseFlag.Load() {
		if wait := time.Until(audioDoneAt); wait > 0 {
			if wait > 5*time.Second {
				wait = 5 * time.Second
			}
			select {
			case <-time.After(wait):
			case <-ctx.Done():
				return
			}
		}
		if ctx.Err() == nil && s.voiceGen.Load() == gen {
			s.deps.Machine.StartShowcase(s.activePackShowcaseOptions(0))
			s.emitVoiceTurnDone(gen, emittedAudio, "showcase")
		}
		return
	}

	// Return cleanly from speaking to finalState (if set) or idle/working after playback finishes.
	if ctx.Err() == nil && s.voiceGen.Load() == gen {
		snap := s.deps.Machine.Snapshot()
		if snap.State == model.StateSpeaking {
			if finalState != "" {
				s.deps.Machine.SetState(finalState, "", emotion, 0, "", finalFallback)
			} else if len(snap.ActiveSessions) > 0 {
				s.deps.Machine.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "", 0)
			} else {
				s.deps.Machine.SetState(model.StateIdle, "", model.EmotionNeutral, 0, "", 0)
			}
		}
		s.emitVoiceTurnDone(gen, emittedAudio, "chat")
	}
}

func (s *Server) emitVoiceTurnDone(gen uint64, hasAudio bool, route string) {
	if s.voiceGen.Load() != gen {
		return
	}
	s.deps.Hub.Broadcast("voice_turn_done", model.VoiceTurnDoneEvent{
		Gen:      gen,
		HasAudio: hasAudio,
		Route:    route,
	})
}

func (s *Server) speakSingle(ctx context.Context, gen uint64, text, voiceID string, emotion model.Emotion, fallbackCue model.Cue, interrupt bool) bool {
	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return false
	}
	cfg := s.deps.ConfigStore.Get()
	if cfg.RuntimeMode == model.RuntimeModeMinimal || !cfg.TTSEnabled {
		return false
	}
	voiceID = voices.ResolveVoiceID(voiceID)
	speed := voiceSpeed(voiceID)
	if id, _, ok := s.synthesizeCached(ctx, text, voiceID, emotion, speed); ok {
		if ctx.Err() != nil || s.voiceGen.Load() != gen {
			return false
		}
		s.deps.Hub.Broadcast("audio_play", model.AudioPlayEvent{
			ID:        id,
			URL:       "/audio/" + id + ".wav",
			Cue:       "",
			Text:      text,
			Emotion:   emotion,
			Interrupt: interrupt,
		})
		return true
	}
	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return false
	}
	if fallbackCue != "" {
		s.emitCueForVoice(fallbackCue, voiceID, "", emotion, interrupt)
		return true
	}
	return false
}

func (s *Server) synthesizeCached(ctx context.Context, text, voiceID string, emotion model.Emotion, speed float64) (string, time.Duration, bool) {
	voiceID = voices.ResolveVoiceID(voiceID)
	cacheVer := "v2"
	if voiceID == "hanpi_doubao" {
		cacheVer = "v6-shinchan-locked"
	}
	cacheKey := fmt.Sprintf("%s|%s|%s|%s", voiceID, emotion, text, cacheVer)
	if id, ok := s.deps.AudioCache.GetTTS(cacheKey); ok {
		var dur time.Duration
		if wav, exists := s.deps.AudioCache.Get(id); exists {
			dur = wavPlaybackDuration(wav)
		}
		return id, dur, true
	}
	wav, err := s.deps.TTS.Synthesize(ctx, tts.SynthesizeRequest{
		Text:    text,
		VoiceID: voiceID,
		Emotion: string(emotion),
		Speed:   speed,
	})
	if err != nil || len(wav) == 0 {
		return "", 0, false
	}
	id := s.deps.AudioCache.PutTTS(cacheKey, wav)
	return id, wavPlaybackDuration(wav), true
}

func (s *Server) runVoiceShowcase(ctx context.Context, gen uint64, cfg model.Config, p personas.Persona) {
	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return
	}
	intro := p.PickLineForUser("showcase_start", cfg.UserNickname)
	emotion := p.EmotionForState(model.StateHappy)
	s.deps.Machine.SetState(model.StateSpeaking, intro, emotion, 5000, "chat", 0)

	var audioHold time.Duration
	if cfg.TTSEnabled && s.deps.TTS.Status() == tts.StatusReady {
		ttsCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
		id, wavDur, ok := s.synthesizeCached(ttsCtx, intro, cfg.VoiceID, emotion, voiceSpeed(cfg.VoiceID))
		cancel()
		if ok && ctx.Err() == nil && s.voiceGen.Load() == gen {
			s.deps.Hub.Broadcast("audio_play", model.AudioPlayEvent{
				ID:        id,
				URL:       "/audio/" + id + ".wav",
				Cue:       "",
				Text:      intro,
				Emotion:   emotion,
				Interrupt: true,
			})
			if wavDur > 0 {
				audioHold = wavDur + 250*time.Millisecond
			}
		}
	}

	if cfg.TTSEnabled && audioHold == 0 && ctx.Err() == nil && s.voiceGen.Load() == gen {
		if cueDur := s.cuePlaybackDuration(model.CueHappy, cfg.VoiceID); cueDur > 0 {
			audioHold = cueDur + 150*time.Millisecond
		}
		s.emitCueForVoice(model.CueHappy, cfg.VoiceID, "", emotion, true)
	}

	if audioHold > 0 {
		if audioHold > 4500*time.Millisecond {
			audioHold = 4500 * time.Millisecond
		}
		select {
		case <-time.After(audioHold):
		case <-ctx.Done():
			return
		}
	}

	if ctx.Err() != nil || s.voiceGen.Load() != gen {
		return
	}
	s.deps.Machine.StartShowcase(s.activePackShowcaseOptions(0))
	s.emitVoiceTurnDone(gen, audioHold > 0, "showcase")
}

func (s *Server) cuePlaybackDuration(cue model.Cue, voiceID string) time.Duration {
	url := s.deps.AudioCache.CueURLForVoice(string(cue), voiceID)
	if url == "" {
		return 0
	}
	id := strings.TrimPrefix(url, "/audio/")
	wav, ok := s.deps.AudioCache.Get(id)
	if !ok {
		return 0
	}
	return wavPlaybackDuration(wav)
}

func wavPlaybackDuration(wav []byte) time.Duration {
	if len(wav) < 44 || string(wav[0:4]) != "RIFF" || string(wav[8:12]) != "WAVE" {
		return 0
	}
	var byteRate uint32
	var dataSize uint32
	pos := 12
	for pos+8 <= len(wav) {
		chunkID := string(wav[pos : pos+4])
		chunkSize := binary.LittleEndian.Uint32(wav[pos+4 : pos+8])
		dataStart := pos + 8
		if chunkID == "fmt " && chunkSize >= 16 && dataStart+12 <= len(wav) {
			byteRate = binary.LittleEndian.Uint32(wav[dataStart+8 : dataStart+12])
		} else if chunkID == "data" {
			dataSize = chunkSize
		}
		step := int(chunkSize)
		if step%2 == 1 {
			step++
		}
		pos = dataStart + step
	}
	if byteRate == 0 || dataSize == 0 {
		return 0
	}
	dur := time.Duration(float64(dataSize) / float64(byteRate) * float64(time.Second))
	if dur > 6*time.Second {
		return 6 * time.Second
	}
	return dur
}

func voiceSpeed(voiceID string) float64 {
	if preset, ok := voices.Get(voiceID); ok && preset.Speed > 0 {
		return preset.Speed
	}
	return 1.0
}

func (s *Server) beginVoiceTurn() (context.Context, uint64) {
	s.voiceMu.Lock()
	hadActive := s.voiceCancel != nil
	if s.voiceCancel != nil {
		s.voiceCancel()
	}
	gen := s.voiceGen.Add(1)
	ctx, cancel := context.WithCancel(context.Background())
	s.voiceCancel = cancel
	s.voiceMu.Unlock()

	if hadActive && s.deps.TTS != nil {
		cancelCtx, c := context.WithTimeout(context.Background(), 150*time.Millisecond)
		s.deps.TTS.Cancel(cancelCtx)
		c()
	}
	return ctx, gen
}

func (s *Server) cancelVoiceTurn() {
	s.voiceMu.Lock()
	hadActive := s.voiceCancel != nil
	if s.voiceCancel != nil {
		s.voiceCancel()
		s.voiceCancel = nil
	}
	s.voiceGen.Add(1)
	s.voiceMu.Unlock()

	if hadActive && s.deps.TTS != nil {
		cancelCtx, c := context.WithTimeout(context.Background(), 150*time.Millisecond)
		s.deps.TTS.Cancel(cancelCtx)
		c()
	}
}

type voiceWarmupRequest struct {
	Target string `json:"target"` // stt | tts | both (default: stt when local STT is active)
}

func (s *Server) handleVoiceWarmup(w http.ResponseWriter, r *http.Request) {
	cfg := s.deps.ConfigStore.Get()
	if cfg.RuntimeMode == model.RuntimeModeMinimal {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"runtimeMode": model.RuntimeModeMinimal,
			"ttsStatus":   tts.StatusSleeping,
			"disabled":    true,
		})
		return
	}
	var req voiceWarmupRequest
	if r.Body != nil {
		_ = decodeJSON(r.Body, &req)
	}
	target := strings.ToLower(strings.TrimSpace(req.Target))
	if s.deps.Companion != nil {
		go s.deps.Companion.Warmup()
	}
	// Trigger a non-blocking refresh of the resource snapshot cache while the user speaks.
	ttsURL, ttsStatus := "", ""
	if s.deps.TTS != nil {
		ttsURL = s.deps.TTS.BaseURL()
		ttsStatus = s.deps.TTS.Status()
	}
	_, _ = state.CachedReadOnlyResources(s.closeCtx, ttsURL, ttsStatus)
	if s.deps.TTS != nil {
		wantSTT := cfg.STTBackend != "" && cfg.STTBackend != model.STTBackendApple && (target == "" || target == "stt" || target == "both")
		wantTTS := cfg.TTSEnabled && (target == "tts" || target == "both")
		if wantSTT || wantTTS {
			go func(doTTS, doSTT bool, sttBackend string) {
				wCtx, cancel := context.WithTimeout(context.Background(), 35*time.Second)
				defer cancel()
				if doSTT {
					_ = s.deps.TTS.WarmupSTT(wCtx, sttBackend)
				} else if doTTS {
					_ = s.deps.TTS.Warmup(wCtx)
				}
			}(wantTTS, wantSTT, cfg.STTBackend)
		}
	}
	status := tts.StatusSleeping
	if s.deps.TTS != nil {
		status = s.deps.TTS.Status()
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":         true,
		"ttsStatus":  status,
		"sttBackend": cfg.STTBackend,
	})
}

type voiceTranscribeRequest struct {
	AudioBase64 string   `json:"audioBase64"`
	Backend     string   `json:"backend"`
	Language    string   `json:"language"`
	Hotwords    []string `json:"hotwords"`
}

func (s *Server) handleVoiceTranscribe(w http.ResponseWriter, r *http.Request) {
	if s.deps.TTS == nil {
		writeError(w, http.StatusServiceUnavailable, "voice engine unavailable")
		return
	}
	cfg := s.deps.ConfigStore.Get()
	if cfg.RuntimeMode == model.RuntimeModeMinimal {
		writeError(w, http.StatusConflict, "minimal mode: voice recognition is disabled")
		return
	}
	backend := cfg.STTBackend
	language := "auto"
	hotwords := cfg.STTHotwords
	var audioBytes []byte

	r.Body = http.MaxBytesReader(w, r.Body, 16<<20)
	ct := strings.ToLower(strings.TrimSpace(r.Header.Get("Content-Type")))
	if strings.HasPrefix(ct, "application/json") {
		var req voiceTranscribeRequest
		if err := decodeJSON(r.Body, &req); err != nil {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
		decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(req.AudioBase64))
		if err != nil || len(decoded) == 0 {
			writeError(w, http.StatusBadRequest, "valid audioBase64 is required")
			return
		}
		audioBytes = decoded
		if strings.TrimSpace(req.Backend) != "" {
			backend = strings.TrimSpace(req.Backend)
		}
		if strings.TrimSpace(req.Language) != "" {
			language = strings.TrimSpace(req.Language)
		}
		if len(req.Hotwords) > 0 {
			hotwords = req.Hotwords
		}
	} else {
		raw, err := io.ReadAll(r.Body)
		if err != nil || len(raw) == 0 {
			writeError(w, http.StatusBadRequest, "non-empty audio body is required")
			return
		}
		audioBytes = raw
		if q := strings.TrimSpace(r.URL.Query().Get("backend")); q != "" {
			backend = q
		}
		if q := strings.TrimSpace(r.URL.Query().Get("language")); q != "" {
			language = q
		}
	}

	if backend == model.STTBackendApple {
		writeError(w, http.StatusBadRequest, "local STT disabled (sttBackend=apple)")
		return
	}

	tCtx, cancel := context.WithTimeout(r.Context(), 15*time.Second)
	defer cancel()
	res, err := s.deps.TTS.Transcribe(tCtx, audioBytes, backend, language, hotwords, cfg.PackID)
	if err != nil {
		log.Printf("voice transcribe failed (backend=%s): %v", backend, err)
		writeError(w, http.StatusServiceUnavailable, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleVoiceBargeIn(w http.ResponseWriter, r *http.Request) {
	s.cancelVoiceTurn()
	s.deps.Machine.StopShowcase()

	s.deps.Hub.Broadcast("audio_stop", model.AudioStopEvent{Reason: "barge_in"})

	snap := s.deps.Machine.Snapshot()
	if snap.State == model.StateSpeaking || snap.State == model.StateThinking {
		if len(snap.ActiveSessions) > 0 {
			s.deps.Machine.SetState(model.StateWorking, "", model.EmotionNeutral, 0, "", 0)
		} else {
			s.deps.Machine.SetState(model.StateIdle, "", model.EmotionNeutral, 0, "", 0)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

type auditionRequest struct {
	VoiceID string        `json:"voiceId"`
	Emotion model.Emotion `json:"emotion"`
	Text    string        `json:"text"`
}

func (s *Server) isReportSpeaking() bool {
	rg := s.reportGen.Load()
	return rg != 0 && s.voiceGen.Load() == rg
}

func (s *Server) handleVoiceAudition(w http.ResponseWriter, r *http.Request) {
	var req auditionRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	cfg := s.deps.ConfigStore.Get()
	if req.VoiceID == "" {
		req.VoiceID = cfg.VoiceID
	}
	req.VoiceID = voices.ResolveVoiceID(req.VoiceID)
	preset, ok := voices.Get(req.VoiceID)
	if !ok {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("invalid voiceId %q", req.VoiceID))
		return
	}
	if req.Emotion == "" {
		req.Emotion = preset.DefaultEmotion
	}
	if strings.TrimSpace(req.Text) == "" {
		req.Text = preset.SampleText
	}

	// Cancel any in-flight voice audition / synthesis before starting a new audition turn.
	turnCtx, turnGen := s.beginVoiceTurn()
	s.deps.Machine.SetState(model.StateSpeaking, req.Text, req.Emotion, 6000, "chat", 5*time.Second)

	if cfg.RuntimeMode == model.RuntimeModeMinimal || !cfg.TTSEnabled {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"muted":       true,
			"degraded":    false,
			"runtimeMode": cfg.RuntimeMode,
		})
		return
	}

	// Respect both client cancellation and barge-in cancellation.
	synthCtx, cancel := context.WithCancel(turnCtx)
	defer cancel()
	go func() {
		select {
		case <-r.Context().Done():
			cancel()
		case <-synthCtx.Done():
		}
	}()

	if id, _, ok := s.synthesizeCached(synthCtx, req.Text, req.VoiceID, req.Emotion, preset.Speed); ok {
		if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":        true,
				"cancelled": true,
			})
			return
		}
		audioURL := "/audio/" + id + ".wav"
		s.deps.Hub.Broadcast("audio_play", model.AudioPlayEvent{
			ID:        id,
			URL:       audioURL,
			Cue:       "",
			Text:      "",
			Emotion:   req.Emotion,
			Interrupt: true,
		})
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":       true,
			"audioUrl": audioURL,
			"degraded": false,
		})
		return
	}

	if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":        true,
			"cancelled": true,
		})
		return
	}

	// Degrade gracefully when TTS engine is not installed/running.
	cue := cueForEmotion(req.Emotion)
	s.emitCueForVoice(cue, req.VoiceID, "", req.Emotion, true)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"degraded": true,
		"cue":      cue,
	})
}

type speakRequest struct {
	VoiceID     string        `json:"voiceId"`
	Emotion     model.Emotion `json:"emotion"`
	Text        string        `json:"text"`
	Interrupt   *bool         `json:"interrupt,omitempty"`
	FallbackCue *bool         `json:"fallbackCue,omitempty"`
}

// handleVoiceSpeak synthesizes and broadcasts a one-shot TTS clip without mutating
// pet state or emitting a duplicate bubble (used by client-choreographed events like
// character pack switch entrances).
func (s *Server) handleVoiceSpeak(w http.ResponseWriter, r *http.Request) {
	var req speakRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	text := strings.TrimSpace(req.Text)
	if text == "" {
		writeError(w, http.StatusBadRequest, "text is required")
		return
	}

	cfg := s.deps.ConfigStore.Get()
	if cfg.RuntimeMode == model.RuntimeModeMinimal || !cfg.TTSEnabled {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":          true,
			"muted":       true,
			"degraded":    false,
			"runtimeMode": cfg.RuntimeMode,
		})
		return
	}

	voiceID := strings.TrimSpace(req.VoiceID)
	if voiceID == "" {
		voiceID = cfg.VoiceID
	}
	voiceID = voices.ResolveVoiceID(voiceID)
	preset, ok := voices.Get(voiceID)
	if !ok {
		writeError(w, http.StatusBadRequest, fmt.Sprintf("invalid voiceId %q", voiceID))
		return
	}
	emotion := req.Emotion
	if emotion == "" {
		emotion = preset.DefaultEmotion
	}
	interrupt := true
	if req.Interrupt != nil {
		interrupt = *req.Interrupt
	}
	fallbackCue := true
	if req.FallbackCue != nil {
		fallbackCue = *req.FallbackCue
	}

	turnCtx, turnGen := s.beginVoiceTurn()
	synthCtx, cancel := context.WithCancel(turnCtx)
	defer cancel()
	go func() {
		select {
		case <-r.Context().Done():
			cancel()
		case <-synthCtx.Done():
		}
	}()

	if id, _, ok := s.synthesizeCached(synthCtx, text, voiceID, emotion, preset.Speed); ok {
		if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
			writeJSON(w, http.StatusOK, map[string]any{
				"ok":        true,
				"cancelled": true,
			})
			return
		}
		audioURL := "/audio/" + id + ".wav"
		s.deps.Hub.Broadcast("audio_play", model.AudioPlayEvent{
			ID:        id,
			URL:       audioURL,
			Cue:       "",
			Text:      "",
			Emotion:   emotion,
			Interrupt: interrupt,
		})
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":       true,
			"audioUrl": audioURL,
			"degraded": false,
		})
		return
	}

	if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":        true,
			"cancelled": true,
		})
		return
	}

	if fallbackCue {
		cue := cueForEmotion(emotion)
		s.emitCueForVoice(cue, voiceID, "", emotion, interrupt)
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":       true,
			"degraded": true,
			"cue":      cue,
		})
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":       true,
		"degraded": true,
	})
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
		s.deps.Hub.Broadcast("audio_stop", model.AudioStopEvent{Reason: "showcase"})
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
				if id, _, ok := s.synthesizeCached(turnCtx, bubbleText, voiceID, em, voiceSpeed(voiceID)); ok {
					if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
						return
					}
					// Keep Text empty: Machine.Interact() already broadcast res.Bubble, avoiding duplicate bubbles.
					s.deps.Hub.Broadcast("audio_play", model.AudioPlayEvent{
						ID:        id,
						URL:       "/audio/" + id + ".wav",
						Cue:       "",
						Text:      "",
						Emotion:   em,
						Interrupt: true,
					})
					return
				}
				if turnCtx.Err() == nil && s.voiceGen.Load() == turnGen {
					s.emitCueForVoice(fallbackCue, voiceID, "", em, true)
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
	ttsURL, ttsStatus := "", ""
	if s.deps.TTS != nil {
		ttsURL = s.deps.TTS.BaseURL()
		ttsStatus = s.deps.TTS.Status()
	}
	res := state.CollectReadOnlyResources(r.Context(), ttsURL, ttsStatus)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"resources": res,
		"summary":   state.FormatResourceSummary(res),
	})
}

func (s *Server) enrichedSystemSummary() string {
	base := strings.TrimSpace(s.deps.Machine.SystemSummary())
	ttsURL, ttsStatus := "", ""
	if s.deps.TTS != nil {
		ttsURL = s.deps.TTS.BaseURL()
		ttsStatus = s.deps.TTS.Status()
	}
	// Never block the voice hot path on external subprocess probes: use the cached snapshot
	// immediately and refresh asynchronously in the background if stale.
	res, ok := state.CachedReadOnlyResources(s.closeCtx, ttsURL, ttsStatus)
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

type showcaseStartRequest struct {
	StepMs int `json:"stepMs"`
}

func (s *Server) handleShowcaseStart(w http.ResponseWriter, r *http.Request) {
	var req showcaseStartRequest
	if r.Body != nil {
		err := decodeJSON(r.Body, &req)
		if err != nil && !errors.Is(err, io.EOF) {
			writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
			return
		}
	}
	var stepDur time.Duration
	if req.StepMs > 0 {
		ms := req.StepMs
		if ms < 50 {
			ms = 50
		} else if ms > 10000 {
			ms = 10000
		}
		stepDur = time.Duration(ms) * time.Millisecond
	}

	s.cancelVoiceTurn()
	s.deps.Hub.Broadcast("audio_stop", model.AudioStopEvent{Reason: "showcase"})

	res := s.deps.Machine.StartShowcase(s.activePackShowcaseOptions(stepDur))
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleShowcaseStop(w http.ResponseWriter, r *http.Request) {
	snap, stopped := s.deps.Machine.StopShowcase()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":             true,
		"stopped":        stopped,
		"showcaseActive": snap.ShowcaseActive,
		"state":          snap.State,
	})
}

func (s *Server) activePackShowcaseOptions(stepDur time.Duration) state.ShowcaseOptions {
	opts := state.ShowcaseOptions{
		StepInterval:    stepDur,
		MotionOverrides: s.activePackMotionOverrides(),
	}
	cfg := s.deps.ConfigStore.Get()
	if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok {
		opts.PackID = pk.ID
		if len(pk.MotionCatalog) > 0 {
			opts.MotionCatalog = pk.MotionCatalog
		}
	}
	return opts
}

func (s *Server) activePackMotionOverrides() map[model.PetState]string {
	cfg := s.deps.ConfigStore.Get()
	if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok && len(pk.States) > 0 {
		overrides := make(map[model.PetState]string, len(pk.States))
		for k, asset := range pk.States {
			if asset.Motion != "" {
				overrides[model.PetState(k)] = asset.Motion
			}
		}
		return overrides
	}
	return nil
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
		log.Printf("approval decision failed: req=%s decision=%q err=%v", requestID, req.Decision, err)
		if errors.Is(err, approval.ErrInvalidDecision) {
			writeError(w, http.StatusBadRequest, err.Error())
			return
		}
		writeError(w, http.StatusNotFound, err.Error())
		return
	}
	log.Printf("approval decision resolved: req=%s decision=%s", requestID, strings.ToLower(strings.TrimSpace(req.Decision)))
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":        true,
		"requestId": requestID,
		"decision":  strings.ToLower(strings.TrimSpace(req.Decision)),
	})
}

func (s *Server) handleQuotaRefresh(w http.ResponseWriter, r *http.Request) {
	q, err := s.deps.Quota.Fetch(r.Context())
	s.deps.Machine.SetQuota(q)
	if err != nil {
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":    false,
			"error": err.Error(),
			"quota": q,
		})
		return
	}
	writeJSON(w, http.StatusOK, q)
}

func (s *Server) handleTasksAck(w http.ResponseWriter, r *http.Request) {
	s.deps.Machine.AckCompletedTasks()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

type motionPlayRequest struct {
	Clip   string `json:"clip"`
	Label  string `json:"label,omitempty"`
	PackID string `json:"packId,omitempty"`
}

func (s *Server) handleMotionPlay(w http.ResponseWriter, r *http.Request) {
	var req motionPlayRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	clip := strings.TrimSpace(req.Clip)
	if clip == "" {
		writeError(w, http.StatusBadRequest, "clip is required")
		return
	}
	s.deps.Hub.Broadcast("motion_play", map[string]any{
		"clip":   clip,
		"label":  strings.TrimSpace(req.Label),
		"packId": strings.TrimSpace(req.PackID),
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":   true,
		"clip": clip,
	})
}

func (s *Server) handleLSConnect(w http.ResponseWriter, r *http.Request) {
	// Capture runtime LS context into memory ONLY (never logged, never persisted).
	changed := s.deps.Dispatcher.UpdateLSContext(
		r.Header.Get("X-AGY-LS-Address"),
		r.Header.Get("X-AGY-CSRF-Token"),
		r.Header.Get("X-AGY-Project-Id"),
	)
	if changed {
		log.Printf("LS context synced via /api/ls/connect: %s", s.deps.Dispatcher.LSContextSummary())
		go s.reconcileSessionsOnce()
	}
	s.broadcastLSStatusIfChanged()
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":          true,
		"lsConnected": s.deps.Dispatcher.LSConnected(),
	})
}

func (s *Server) handleHook(w http.ResponseWriter, r *http.Request) {
	event := r.PathValue("event")

	// Capture runtime LS context into memory ONLY (never logged, never persisted).
	if s.deps.Dispatcher.UpdateLSContext(
		r.Header.Get("X-AGY-LS-Address"),
		r.Header.Get("X-AGY-CSRF-Token"),
		r.Header.Get("X-AGY-Project-Id"),
	) {
		log.Printf("LS context updated from hook %s: %s", event, s.deps.Dispatcher.LSContextSummary())
		go s.reconcileSessionsOnce()
	}
	s.broadcastLSStatusIfChanged()

	var payload model.HookPayload
	bodyBytes, err := io.ReadAll(io.LimitReader(r.Body, 4<<20))
	if err == nil && len(bodyBytes) > 0 {
		_ = json.Unmarshal(bodyBytes, &payload)
	}
	if payload.HookEventName == "" {
		payload.HookEventName = event
	}

	// Anti-self-loop filter: ignore hooks generated by our own companion brain agy process.
	// IMPORTANT: PreToolUse must explicitly return {"decision":"allow"} (empty {} denies in Antigravity!).
	if s.deps.Companion.IsOwnHook(payload.ConversationID, payload.TranscriptPath, payload.LastUserInput) {
		if event == "PreToolUse" {
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
		} else {
			writeJSON(w, http.StatusOK, map[string]any{})
		}
		return
	}

	cfg := s.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)

	switch event {
	case "SessionStart":
		s.deps.Machine.ClearRecentlyCompleted(payload.ConversationID)
		s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, "", payload.LastUserInput, "thinking")
		s.deps.Machine.SetStateFromHook(model.StateThinking, p.PickLineForUser("session_start", cfg.UserNickname), p.EmotionForState(model.StateThinking), 5000, "status", 0)
		writeJSON(w, http.StatusOK, map[string]any{})

	case "PreInvocation":
		s.deps.Machine.ClearRecentlyCompleted(payload.ConversationID)
		s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, "", payload.LastUserInput, "thinking")
		bubble := ""
		if payload.InvocationNum == 0 {
			bubble = p.PickLineForUser("thinking", cfg.UserNickname)
		}
		s.deps.Machine.SetStateFromHook(model.StateThinking, bubble, p.EmotionForState(model.StateThinking), 5000, "status", 0)
		writeJSON(w, http.StatusOK, map[string]any{})

	case "PreToolUse":
		toolName := ""
		if payload.ToolCall != nil {
			toolName = payload.ToolCall.Name
		}
		s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, toolName, payload.LastUserInput, "working")

		if !cfg.ApprovalEnabled {
			if needsIDEApproval, reason, _ := approval.NeedsUserApproval(payload.ToolCall, cfg); needsIDEApproval {
				s.deps.Machine.SetSessionApproval(payload.ConversationID, toolName, reason)
				s.deps.Machine.SetStateFromHook(model.StateApproval, "", p.EmotionForState(model.StateApproval), 0, "status", 0)
			} else {
				s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 4000, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
			return
		}

		highRisk, summary, cmdStr := approval.IsHighRisk(payload.ToolCall, cfg)
		if !highRisk {
			if needsIDEApproval, reason, _ := approval.NeedsUserApproval(payload.ToolCall, cfg); needsIDEApproval {
				s.deps.Machine.SetSessionApproval(payload.ConversationID, toolName, reason)
				s.deps.Machine.SetStateFromHook(model.StateApproval, "", p.EmotionForState(model.StateApproval), 0, "status", 0)
			} else {
				s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 4000, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
			return
		}

		// High-risk tool call: suspend and ask the user via floating approval bubble.
		timeoutSec := cfg.ApprovalTimeoutSec
		if timeoutSec <= 0 {
			timeoutSec = 30
		}
		req := s.deps.Approvals.Create(toolName, summary, cmdStr, payload.ConversationID, timeoutSec)
		s.deps.Machine.SetSessionApproval(payload.ConversationID, toolName, summary)
		s.deps.Machine.SetPendingApprovalCount(s.deps.Approvals.PendingCount())
		s.deps.Machine.SetApproval(&req, p.PickLineForUser("approval", cfg.UserNickname))
		s.deps.Hub.Broadcast("approval_request", req)
		s.emitCue(model.CueAlert, "", model.EmotionWorried, true)

		decision, timedOut := s.deps.Approvals.Wait(r.Context(), req.RequestID, time.Duration(timeoutSec)*time.Second)

		s.deps.Machine.SetApproval(s.deps.Approvals.Current(), "")
		s.deps.Machine.SetPendingApprovalCount(s.deps.Approvals.PendingCount())
		s.deps.Hub.Broadcast("approval_resolved", model.ApprovalResolved{
			RequestID: req.RequestID,
			Decision:  decision,
		})

		switch decision {
		case "allow":
			s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, toolName, payload.LastUserInput, "working")
			s.deps.Machine.SetState(model.StateWorking, p.PickLineForUser("working", cfg.UserNickname), p.EmotionForState(model.StateWorking), 4000, "status", 0)
			writeJSON(w, http.StatusOK, map[string]any{"decision": "allow"})
		case "deny":
			s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, toolName, payload.LastUserInput, "thinking")
			s.deps.Machine.SetState(model.StateIdle, "已拦截该高风险操作！", model.EmotionTsundere, 4000, "status", 0)
			writeJSON(w, http.StatusOK, map[string]any{
				"decision": "deny",
				"reason":   "Denied by user via AGY-Pet",
			})
		default:
			reason := "Deferred to IDE confirmation via AGY-Pet"
			if timedOut {
				reason = "Approval timed out in AGY-Pet; falling back to IDE confirmation"
			}
			// Keep session marked as approval while IDE displays its confirmation dialog.
			s.deps.Machine.SetSessionApproval(payload.ConversationID, toolName, "等待 IDE 确认")
			s.deps.Machine.SetState(model.StateApproval, "", model.EmotionNeutral, 3000, "status", 0)
			writeJSON(w, http.StatusOK, map[string]any{
				"decision": "ask",
				"reason":   reason,
			})
		}

	case "PostToolUse":
		if s.deps.Machine.WasRecentlyCompleted(payload.ConversationID, 3*time.Second) {
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		toolName := ""
		if payload.ToolCall != nil {
			toolName = payload.ToolCall.Name
		}
		s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, toolName, payload.LastUserInput, "working")
		if payload.Error != "" {
			s.deps.Machine.SetStateFromHook(model.StateError, p.PickLineForUser("error", cfg.UserNickname), p.EmotionForState(model.StateError), 5000, "error", 6*time.Second)
			s.emitCue(model.CueError, "", model.EmotionWorried, false)
		} else {
			s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 3000, "status", 0)
		}
		writeJSON(w, http.StatusOK, map[string]any{})

	case "PostInvocation":
		if s.deps.Machine.WasRecentlyCompleted(payload.ConversationID, 3*time.Second) {
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, "", payload.LastUserInput, "thinking")
		snap := s.deps.Machine.Snapshot()
		if snap.State != model.StateError && snap.State != model.StateApproval {
			s.deps.Machine.SetStateFromHook(model.StateThinking, "", p.EmotionForState(model.StateThinking), 3000, "status", 0)
		}
		writeJSON(w, http.StatusOK, map[string]any{})

	case "Stop":
		if payload.ContinuationActive {
			s.deps.Machine.UpsertSession(payload.ConversationID, payload.ModelName, payload.Cwd, "", payload.LastUserInput, "thinking")
			s.deps.Machine.SetStateFromHook(model.StateThinking, "", p.EmotionForState(model.StateThinking), 3000, "status", 0)
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		isCanceled := strings.EqualFold(payload.TerminationReason, "USER_CANCELED") ||
			strings.EqualFold(payload.TerminationReason, "USER_CANCELLED")
		if isCanceled {
			remaining := s.deps.Machine.CancelSession(payload.ConversationID)
			if remaining > 0 {
				s.deps.Machine.SetStateFromHook(model.StateWorking, "", p.EmotionForState(model.StateWorking), 0, "status", 0)
			} else {
				s.deps.Machine.SetStateFromHook(model.StateIdle, "", p.EmotionForState(model.StateIdle), 0, "status", 0)
			}
			writeJSON(w, http.StatusOK, map[string]any{})
			return
		}
		isErr := payload.Error != "" || strings.EqualFold(payload.TerminationReason, "ERROR")
		statusLabel := "done"
		if isErr {
			statusLabel = "error"
		}
		remaining := s.deps.Machine.CompleteSession(payload.ConversationID, payload.LastUserInput, statusLabel)
		if isErr {
			s.deps.Machine.SetStateFromHook(model.StateError, "", p.EmotionForState(model.StateError), 0, "error", 6*time.Second)
		} else if remaining > 0 {
			// Another concurrent task is still running: briefly celebrate (1.8s) then return to working!
			s.deps.Machine.SetStateFromHook(model.StateHappy, "", p.EmotionForState(model.StateHappy), 0, "status", 1800*time.Millisecond)
		} else {
			s.deps.Machine.SetStateFromHook(model.StateHappy, "", p.EmotionForState(model.StateHappy), 0, "status", 6*time.Second)
		}
		// Actively read final transcript summary & announce result via voice + bubble asynchronously
		// so the Stop hook always returns {} in <5ms without blocking AGY.
		safeTranscriptPath := ""
		if strings.TrimSpace(payload.TranscriptPath) != "" {
			if validPath, err := agy.ValidateTranscriptPath(payload.TranscriptPath); err == nil {
				safeTranscriptPath = validPath
			}
		}
		go s.announceTaskCompletion(payload.ConversationID, safeTranscriptPath, payload.LastUserInput, payload.TerminationReason, payload.Error, "")
		writeJSON(w, http.StatusOK, map[string]any{})

	default:
		writeJSON(w, http.StatusOK, map[string]any{})
	}
}

func (s *Server) trackDispatchedTask(convID, prompt, route string) {
	convID = strings.TrimSpace(convID)
	if convID == "" {
		return
	}
	now := time.Now()
	s.dispatchMu.Lock()
	// Prune stale entries older than 2 hours.
	for id, task := range s.dispatched {
		if now.Sub(task.CreatedAt) > 2*time.Hour {
			delete(s.dispatched, id)
		}
	}
	s.dispatched[convID] = dispatchedTask{
		Prompt:    prompt,
		Route:     route,
		CreatedAt: now,
	}
	s.dispatchMu.Unlock()

	s.deps.Machine.UpsertSession(convID, "", "", "dispatch", prompt, "working")

	if route == "dispatch_app" && s.deps.Dispatcher.LSConnected() && s.closeCtx.Err() == nil {
		go s.watchDispatchedAppTask(convID, prompt)
	}
}

func (s *Server) watchDispatchedAppTask(convID, prompt string) {
	pollInterval := s.watchPollInterval
	if pollInterval <= 0 {
		pollInterval = 3 * time.Second
	}
	stopGrace := s.watchStopGrace
	if stopGrace < 0 {
		stopGrace = 0
	}

	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()
	deadline := time.Now().Add(15 * time.Minute)
	sawRunning := false

	for time.Now().Before(deadline) {
		select {
		case <-s.closeCtx.Done():
			return
		case <-ticker.C:
		}
		if s.closeCtx.Err() != nil || s.wasRecentlyReported(convID) {
			return
		}
		ctx, cancel := context.WithTimeout(s.closeCtx, 4*time.Second)
		runState, summary, err := s.deps.Dispatcher.GetConversationState(ctx, convID)
		cancel()
		if err != nil {
			if s.closeCtx.Err() != nil {
				return
			}
			continue
		}
		switch runState {
		case "RUN_STATE_RUNNING":
			sawRunning = true
		case "RUN_STATE_IDLE":
			transcriptPath := agy.FindTranscriptPath(convID)
			assistantSummary := agy.ExtractLastAssistantSummary(transcriptPath, 90)
			// Guard against premature RUN_STATE_IDLE right after CreateConversation (before the
			// agent starts or produces any PLANNER_RESPONSE). Only complete if we observed
			// RUN_STATE_RUNNING or an actual assistant response already exists.
			if !sawRunning && assistantSummary == "" && strings.TrimSpace(summary) == "" {
				continue
			}
			// Give an in-flight Stop hook priority so it can supply exact error/transcript details.
			if stopGrace > 0 {
				graceTimer := time.NewTimer(stopGrace)
				select {
				case <-s.closeCtx.Done():
					graceTimer.Stop()
					return
				case <-graceTimer.C:
				}
			}
			if s.closeCtx.Err() != nil || s.wasRecentlyReported(convID) {
				return
			}
			if transcriptPath == "" {
				transcriptPath = agy.FindTranscriptPath(convID)
			}
			s.deps.Machine.CompleteSession(convID, prompt, "done")
			s.announceTaskCompletion(convID, transcriptPath, prompt, "NO_TOOL_CALL", "", summary)
			return
		case "RUN_STATE_CANCELLING":
			s.dispatchMu.Lock()
			delete(s.dispatched, convID)
			s.dispatchMu.Unlock()
			s.deps.Machine.RemoveSession(convID)
			return
		}
	}
}

func (s *Server) wasRecentlyReported(convID string) bool {
	if convID == "" {
		return false
	}
	s.dispatchMu.Lock()
	defer s.dispatchMu.Unlock()
	if t, ok := s.reported[convID]; ok && time.Since(t) < 30*time.Second {
		return true
	}
	return false
}

func (s *Server) markReported(convID string) (alreadyReported bool, wasDispatched bool, task dispatchedTask) {
	now := time.Now()
	s.dispatchMu.Lock()
	defer s.dispatchMu.Unlock()
	for id, t := range s.reported {
		if now.Sub(t) > 10*time.Minute {
			delete(s.reported, id)
		}
	}
	if convID != "" {
		if t, ok := s.reported[convID]; ok && now.Sub(t) < 30*time.Second {
			return true, false, dispatchedTask{}
		}
		s.reported[convID] = now
		if dt, ok := s.dispatched[convID]; ok {
			delete(s.dispatched, convID)
			return false, true, dt
		}
	}
	return false, false, dispatchedTask{}
}

func (s *Server) announceTaskCompletion(convID, transcriptPath, lastUserInput, terminationReason, errText, fallbackSummary string) {
	already, wasDispatched, _ := s.markReported(convID)
	if already {
		return
	}

	cfg := s.deps.ConfigStore.Get()
	reportMode := cfg.TaskReportMode
	if reportMode == "" {
		reportMode = model.TaskReportDispatched
	}
	if reportMode == model.TaskReportOff {
		return
	}

	isErr := errText != "" || strings.EqualFold(terminationReason, "ERROR")
	shouldSpeak := false
	switch reportMode {
	case model.TaskReportAll:
		shouldSpeak = true
	case model.TaskReportDispatched:
		shouldSpeak = wasDispatched
	case model.TaskReportBubbleOnly:
		shouldSpeak = false
	}

	maxSummaryRunes := 60
	if shouldSpeak && cfg.TTSEnabled {
		maxSummaryRunes = 80
	}

	readSummary := func() string {
		if transcriptPath == "" && convID != "" {
			transcriptPath = agy.FindTranscriptPath(convID)
		}
		if raw := agy.ExtractLastAssistantText(transcriptPath, 2000); raw != "" {
			return raw
		}
		if strings.TrimSpace(fallbackSummary) != "" {
			return agy.PrepareTextForSummary(fallbackSummary, 2000)
		}
		return ""
	}

	rawSummary := readSummary()
	if rawSummary == "" {
		// Allow transcript.jsonl a brief moment to flush final PLANNER_RESPONSE if not yet visible.
		time.Sleep(250 * time.Millisecond)
		rawSummary = readSummary()
	}

	p := personas.MustGet(cfg.PersonaID)
	rawForSummary := rawSummary
	if isErr && rawForSummary == "" && errText != "" {
		rawForSummary = agy.PrepareTextForSummary(errText, 2000)
	}
	fallbackSnippet := agy.CleanForSpeech(rawForSummary, maxSummaryRunes)
	fallbackReportText := p.FormatTaskReportForUser(isErr, wasDispatched, fallbackSnippet, cfg.UserNickname)

	var st model.PetState
	var emotion model.Emotion
	if isErr {
		st = model.StateError
		emotion = p.EmotionForState(model.StateError)
	} else {
		st = model.StateHappy
		emotion = p.EmotionForState(model.StateHappy)
	}

	// Non-speaking mode (normal IDE task under default "dispatched" mode, "bubble_only", or TTS muted):
	// show a single concise silent bubble immediately with zero LLM/TTS call or queue blocking.
	if !shouldSpeak || !cfg.TTSEnabled || (!wasDispatched && rawSummary == "" && !isErr) {
		s.deps.Machine.SetState(st, fallbackReportText, emotion, 9000, "report", 9*time.Second)
		return
	}

	s.speakTaskReport("", isErr, wasDispatched, rawForSummary, lastUserInput, fallbackReportText, emotion, st, 9*time.Second)
}

func (s *Server) speakTaskReport(
	agentName string,
	isErr, wasDispatched bool,
	rawForSummary, taskPrompt, fallbackReportText string,
	emotion model.Emotion,
	finalState model.PetState,
	finalFallback time.Duration,
) {
	// Active voice reporting: preempt any stale speech turn so reports never pile up or block,
	// protect against casual click barge-in while summarizing & speaking, and transition to
	// StateSpeaking right before TTS playback for accurate lipsync animation.
	turnCtx, turnGen := s.beginVoiceTurn()
	s.reportGen.Store(turnGen)
	defer func() {
		s.reportGen.CompareAndSwap(turnGen, 0)
	}()

	cfg := s.deps.ConfigStore.Get()
	p := personas.MustGet(cfg.PersonaID)
	reportText := fallbackReportText

	if s.deps.Companion != nil && strings.TrimSpace(rawForSummary) != "" {
		packSelfName := ""
		if s.deps.PackLoader != nil {
			if pk, ok := s.deps.PackLoader.Get(cfg.PackID); ok {
				packSelfName = pk.SelfName
			}
		}
		sumCtx, sumCancel := context.WithTimeout(turnCtx, 15*time.Second)
		summarized, err := s.deps.Companion.SummarizeTaskReport(sumCtx, agy.TaskReportSummaryRequest{
			PackSelfName:  packSelfName,
			PersonaName:   p.Name,
			PersonaTraits: p.CoreTraits,
			UserNickname:  cfg.UserNickname,
			AgentName:     agentName,
			UserPrompt:    taskPrompt,
			RawOutput:     rawForSummary,
			IsError:       isErr,
			WasDispatched: wasDispatched,
		})
		sumCancel()
		if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
			return
		}
		if err == nil && strings.TrimSpace(summarized) != "" {
			reportText = summarized
		} else if err != nil {
			log.Printf("task report summarization failed (falling back): %v", err)
		}
	}

	if turnCtx.Err() != nil || s.voiceGen.Load() != turnGen {
		return
	}

	ttsCtx, cancel := context.WithTimeout(turnCtx, 45*time.Second)
	defer cancel()

	s.deps.Machine.SetState(model.StateSpeaking, "", emotion, 0, "", 0)

	clauses := agy.SplitSpeechClauses(reportText, 40)
	if len(clauses) == 0 {
		clauses = []string{reportText}
	}
	sentCh := make(chan string, len(clauses))
	for _, c := range clauses {
		sentCh <- c
	}
	close(sentCh)

	s.consumeSpeechQueueWithFinalState(ttsCtx, turnGen, sentCh, cfg.VoiceID, emotion, nil, finalState, finalFallback)
}

func (s *Server) emitCue(cue model.Cue, text string, emotion model.Emotion, interrupt bool) {
	cfg := s.deps.ConfigStore.Get()
	s.emitCueForVoice(cue, cfg.VoiceID, text, emotion, interrupt)
}

func (s *Server) emitCueForVoice(cue model.Cue, voiceID, text string, emotion model.Emotion, interrupt bool) {
	cfg := s.deps.ConfigStore.Get()
	if cfg.RuntimeMode == model.RuntimeModeMinimal || !cfg.TTSEnabled {
		return
	}
	url := s.deps.AudioCache.CueURLForVoice(string(cue), voiceID)
	s.deps.Hub.Broadcast("audio_play", model.AudioPlayEvent{
		ID:        fmt.Sprintf("cue-%d", s.audioSeq.Add(1)),
		URL:       url,
		Cue:       string(cue),
		Text:      text,
		Emotion:   emotion,
		Interrupt: interrupt,
	})
}

func cueForEmotion(em model.Emotion) model.Cue {
	switch em {
	case model.EmotionJealous:
		return model.CueJealous
	case model.EmotionTsundere:
		return model.CuePoke
	case model.EmotionHappy:
		return model.CueHappy
	case model.EmotionWorried:
		return model.CueAlert
	default:
		return model.CuePet
	}
}

func decodeJSON(r io.Reader, dst any) error {
	dec := json.NewDecoder(io.LimitReader(r, 2<<20))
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
