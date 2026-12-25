package mcp

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"
)

const (
	maxHTTPMCPBodyBytes = 4 << 20
	mcpSessionHeader    = "Mcp-Session-Id"
)

var (
	maxHTTPSessions = 256
	httpSessionTTL  = 6 * time.Hour
)

type mcpHTTPSession struct {
	createdAt time.Time
	lastSeen  time.Time
	sseChans  map[chan []byte]struct{}
}

type httpSessionStore struct {
	mu       sync.Mutex
	sessions map[string]*mcpHTTPSession
}

var httpSessionStores sync.Map // map[*Server]*httpSessionStore

func (s *Server) sessionStore() *httpSessionStore {
	if v, ok := httpSessionStores.Load(s); ok {
		return v.(*httpSessionStore)
	}
	store := &httpSessionStore{
		sessions: make(map[string]*mcpHTTPSession),
	}
	actual, _ := httpSessionStores.LoadOrStore(s, store)
	return actual.(*httpSessionStore)
}

func (s *Server) closeSSEChans(chans []chan []byte) {
	if len(chans) == 0 {
		return
	}
	s.sseMu.Lock()
	for _, ch := range chans {
		if _, exists := s.sseSubs[ch]; exists {
			delete(s.sseSubs, ch)
			close(ch)
		}
	}
	s.sseMu.Unlock()
}

func (s *Server) pruneHTTPSessionsLocked(store *httpSessionStore, now time.Time, capLimit int) []chan []byte {
	var evictedChans []chan []byte
	if httpSessionTTL > 0 {
		for id, sess := range store.sessions {
			if now.Sub(sess.lastSeen) > httpSessionTTL {
				for ch := range sess.sseChans {
					evictedChans = append(evictedChans, ch)
				}
				clear(sess.sseChans)
				delete(store.sessions, id)
			}
		}
	}
	if capLimit > 0 {
		for len(store.sessions) > capLimit {
			var oldestID string
			var oldestSess *mcpHTTPSession
			for id, sess := range store.sessions {
				if oldestSess == nil ||
					sess.lastSeen.Before(oldestSess.lastSeen) ||
					(sess.lastSeen.Equal(oldestSess.lastSeen) && id < oldestID) {
					oldestID = id
					oldestSess = sess
				}
			}
			if oldestSess == nil {
				break
			}
			for ch := range oldestSess.sseChans {
				evictedChans = append(evictedChans, ch)
			}
			clear(oldestSess.sseChans)
			delete(store.sessions, oldestID)
		}
	}
	return evictedChans
}

func (s *Server) registerHTTPSession(sessionID string) {
	now := time.Now()
	store := s.sessionStore()
	store.mu.Lock()
	capBeforeInsert := maxHTTPSessions - 1
	if capBeforeInsert < 0 {
		capBeforeInsert = 0
	}
	evicted := s.pruneHTTPSessionsLocked(store, now, capBeforeInsert)
	store.sessions[sessionID] = &mcpHTTPSession{
		createdAt: now,
		lastSeen:  now,
		sseChans:  make(map[chan []byte]struct{}),
	}
	store.mu.Unlock()
	s.closeSSEChans(evicted)
}

func (s *Server) hasHTTPSession(sessionID string) bool {
	now := time.Now()
	store := s.sessionStore()
	store.mu.Lock()
	evicted := s.pruneHTTPSessionsLocked(store, now, 0)
	sess, ok := store.sessions[sessionID]
	if ok {
		sess.lastSeen = now
	}
	store.mu.Unlock()
	s.closeSSEChans(evicted)
	return ok
}

func (s *Server) attachSSEToSession(sessionID string, ch chan []byte) bool {
	now := time.Now()
	store := s.sessionStore()
	store.mu.Lock()
	evicted := s.pruneHTTPSessionsLocked(store, now, 0)
	sess, ok := store.sessions[sessionID]
	if ok {
		sess.lastSeen = now
		sess.sseChans[ch] = struct{}{}
	}
	store.mu.Unlock()
	s.closeSSEChans(evicted)
	return ok
}

func (s *Server) detachSSEFromSession(sessionID string, ch chan []byte) {
	store := s.sessionStore()
	store.mu.Lock()
	if sess, ok := store.sessions[sessionID]; ok {
		delete(sess.sseChans, ch)
		sess.lastSeen = time.Now()
	}
	store.mu.Unlock()
}

func (s *Server) evictHTTPSession(sessionID string) bool {
	store := s.sessionStore()
	store.mu.Lock()
	sess, ok := store.sessions[sessionID]
	if !ok {
		store.mu.Unlock()
		return false
	}
	delete(store.sessions, sessionID)
	chans := make([]chan []byte, 0, len(sess.sseChans))
	for ch := range sess.sseChans {
		chans = append(chans, ch)
	}
	clear(sess.sseChans)
	store.mu.Unlock()

	s.closeSSEChans(chans)
	return true
}

func (s *Server) isForbiddenBrowserMCPRequest(r *http.Request) bool {
	if strings.TrimSpace(r.Header.Get("Origin")) != "" {
		return true
	}
	if strings.TrimSpace(r.Header.Get("Sec-Fetch-Site")) != "" {
		return true
	}
	return false
}

// ServeHTTP implements the MCP Streamable HTTP transport (2025-03-26) so the
// MCP server can run directly inside the existing agy-petd HTTP daemon with
// zero extra MCP child processes.
func (s *Server) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// Defense in depth: /mcp is strictly for native IDE Streamable HTTP clients,
	// never browser pages (rejects Origin: null, foreign origins, loopback browser origins,
	// and browser Sec-Fetch-Site requests).
	if s.isForbiddenBrowserMCPRequest(r) {
		http.Error(w, "forbidden origin", http.StatusForbidden)
		return
	}
	switch r.Method {
	case http.MethodPost:
		s.handleHTTPPost(w, r)
	case http.MethodGet:
		s.handleHTTPGetSSE(w, r)
	case http.MethodDelete:
		s.handleHTTPDelete(w, r)
	default:
		w.Header().Set("Allow", "GET, POST, DELETE, OPTIONS")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

func (s *Server) handleHTTPDelete(w http.ResponseWriter, r *http.Request) {
	sessionID := strings.TrimSpace(r.Header.Get(mcpSessionHeader))
	if sessionID != "" {
		if !s.evictHTTPSession(sessionID) {
			http.Error(w, "unknown or expired MCP session", http.StatusNotFound)
			return
		}
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *Server) handleHTTPPost(w http.ResponseWriter, r *http.Request) {
	body, err := io.ReadAll(io.LimitReader(r.Body, maxHTTPMCPBodyBytes+1))
	if err != nil {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write(mustMarshal(rpcResponse{
			JSONRPC: "2.0",
			ID:      json.RawMessage("null"),
			Error:   &rpcError{Code: -32700, Message: "Failed to read request body: " + err.Error()},
		}))
		return
	}
	if len(body) > maxHTTPMCPBodyBytes {
		http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
		return
	}

	trimmed := bytes.TrimSpace(body)
	if len(trimmed) == 0 {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusBadRequest)
		_, _ = w.Write(mustMarshal(rpcResponse{
			JSONRPC: "2.0",
			ID:      json.RawMessage("null"),
			Error:   &rpcError{Code: -32700, Message: "Empty request body"},
		}))
		return
	}

	sessionID := strings.TrimSpace(r.Header.Get(mcpSessionHeader))

	// Batch JSON-RPC 2.0 array support
	if trimmed[0] == '[' {
		var items []json.RawMessage
		if err := json.Unmarshal(trimmed, &items); err != nil {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write(mustMarshal(rpcResponse{
				JSONRPC: "2.0",
				ID:      json.RawMessage("null"),
				Error:   &rpcError{Code: -32700, Message: "Parse error: " + err.Error()},
			}))
			return
		}
		if len(items) == 0 {
			w.WriteHeader(http.StatusAccepted)
			return
		}
		hasInit := false
		for _, item := range items {
			if isInitializeMessage(item) {
				hasInit = true
				break
			}
		}
		if sessionID != "" && !hasInit && !s.hasHTTPSession(sessionID) {
			http.Error(w, "unknown or expired MCP session", http.StatusNotFound)
			return
		}
		responses := make([]json.RawMessage, 0, len(items))
		for _, item := range items {
			if (sessionID == "" || !s.hasHTTPSession(sessionID)) && isInitializeMessage(item) {
				sessionID = newMCPSessionID()
				s.registerHTTPSession(sessionID)
			}
			if resp := s.HandleRaw(r.Context(), item); len(resp) > 0 {
				responses = append(responses, json.RawMessage(resp))
			}
		}
		if sessionID != "" {
			w.Header().Set(mcpSessionHeader, sessionID)
		}
		if len(responses) == 0 {
			w.WriteHeader(http.StatusAccepted)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(mustMarshal(responses))
		return
	}

	isInit := isInitializeMessage(trimmed)
	if sessionID != "" && !isInit {
		if !s.hasHTTPSession(sessionID) {
			http.Error(w, "unknown or expired MCP session", http.StatusNotFound)
			return
		}
	}
	if isInit {
		if sessionID == "" || !s.hasHTTPSession(sessionID) {
			sessionID = newMCPSessionID()
			s.registerHTTPSession(sessionID)
		}
	}
	if sessionID != "" {
		w.Header().Set(mcpSessionHeader, sessionID)
	}

	respBytes := s.HandleRaw(r.Context(), trimmed)
	if len(respBytes) == 0 {
		// Notification or client response: 202 Accepted with empty body per Streamable HTTP spec.
		w.WriteHeader(http.StatusAccepted)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(respBytes)
	if flusher, ok := w.(http.Flusher); ok {
		flusher.Flush()
	}
}

func (s *Server) handleHTTPGetSSE(w http.ResponseWriter, r *http.Request) {
	if !strings.Contains(strings.ToLower(r.Header.Get("Accept")), "text/event-stream") {
		w.Header().Set("Allow", "POST, DELETE, OPTIONS")
		http.Error(w, "SSE stream requires Accept: text/event-stream", http.StatusMethodNotAllowed)
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}

	sid := strings.TrimSpace(r.Header.Get(mcpSessionHeader))
	if sid != "" && !s.hasHTTPSession(sid) {
		http.Error(w, "unknown or expired MCP session", http.StatusNotFound)
		return
	}

	ch, unsub := s.subscribeSSE()
	defer unsub()

	if sid != "" {
		if !s.attachSSEToSession(sid, ch) {
			http.Error(w, "unknown or expired MCP session", http.StatusNotFound)
			return
		}
		defer s.detachSSEFromSession(sid, ch)
		w.Header().Set(mcpSessionHeader, sid)
	}

	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.WriteHeader(http.StatusOK)
	_, _ = io.WriteString(w, ": agy-pet-mcp connected\n\n")
	flusher.Flush()

	for {
		select {
		case <-r.Context().Done():
			return
		case payload, open := <-ch:
			if !open {
				return
			}
			_, _ = fmt.Fprintf(w, "event: message\ndata: %s\n\n", payload)
			flusher.Flush()
		}
	}
}

func (s *Server) subscribeSSE() (chan []byte, func()) {
	ch := make(chan []byte, 16)
	s.sseMu.Lock()
	if s.sseClosed {
		close(ch)
		s.sseMu.Unlock()
		return ch, func() {}
	}
	if s.sseSubs == nil {
		s.sseSubs = make(map[chan []byte]struct{})
	}
	s.sseSubs[ch] = struct{}{}
	s.sseMu.Unlock()

	return ch, func() {
		s.sseMu.Lock()
		if _, exists := s.sseSubs[ch]; exists {
			delete(s.sseSubs, ch)
			close(ch)
		}
		s.sseMu.Unlock()
	}
}

// BroadcastListChanged notifies any connected Streamable HTTP SSE clients that
// MCP tools/resources may have updated.
func (s *Server) BroadcastListChanged() {
	msgs := [][]byte{
		mustMarshal(map[string]any{"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}),
		mustMarshal(map[string]any{"jsonrpc": "2.0", "method": "notifications/resources/list_changed"}),
	}
	s.sseMu.Lock()
	defer s.sseMu.Unlock()
	if s.sseClosed {
		return
	}
	for ch := range s.sseSubs {
		for _, msg := range msgs {
			select {
			case ch <- msg:
			default:
			}
		}
	}
}

// Close closes all active Streamable HTTP SSE client streams and evicts HTTP sessions cleanly on shutdown.
func (s *Server) Close() {
	if v, ok := httpSessionStores.LoadAndDelete(s); ok {
		store := v.(*httpSessionStore)
		store.mu.Lock()
		clear(store.sessions)
		store.mu.Unlock()
	}
	s.sseMu.Lock()
	defer s.sseMu.Unlock()
	if s.sseClosed {
		return
	}
	s.sseClosed = true
	for ch := range s.sseSubs {
		delete(s.sseSubs, ch)
		close(ch)
	}
}

func isInitializeMessage(raw []byte) bool {
	var env struct {
		Method string `json:"method"`
	}
	return json.Unmarshal(raw, &env) == nil && env.Method == "initialize"
}

func newMCPSessionID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "agy-pet-session"
	}
	return hex.EncodeToString(b[:])
}
