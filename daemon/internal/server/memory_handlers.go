package server

import (
	"net/http"
	"strings"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func (s *Server) emptyCompanionMemoryResponse() model.CompanionMemoryResponse {
	return model.CompanionMemoryResponse{
		OK:                      true,
		RecentTurnsCount:        0,
		RecentTurns:             []model.CompanionRecentTurn{},
		ProfileNotes:            []model.CompanionProfileNote{},
		KnowledgeVaultAvailable: false,
		KnowledgeVaultSource:    "none",
		KnowledgeActiveCount:    0,
	}
}

func (s *Server) companionMemorySnapshot() model.CompanionMemoryResponse {
	if s.deps.Companion == nil {
		return s.emptyCompanionMemoryResponse()
	}
	return s.deps.Companion.MemorySnapshot()
}

func (s *Server) handleGetCompanionMemory(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, s.companionMemorySnapshot())
}

type addProfileNoteRequest struct {
	Text string `json:"text"`
}

func (s *Server) handleAddCompanionProfileNote(w http.ResponseWriter, r *http.Request) {
	if s.deps.Companion == nil {
		writeError(w, http.StatusServiceUnavailable, "companion brain unavailable")
		return
	}
	var req addProfileNoteRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	text := strings.TrimSpace(req.Text)
	if text == "" {
		writeError(w, http.StatusBadRequest, "text is required")
		return
	}
	if _, err := s.deps.Companion.UpsertProfileNote(text); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.companionMemorySnapshot())
}

func (s *Server) handleDeleteCompanionProfileNote(w http.ResponseWriter, r *http.Request) {
	if s.deps.Companion == nil {
		writeError(w, http.StatusServiceUnavailable, "companion brain unavailable")
		return
	}
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" {
		writeError(w, http.StatusBadRequest, "note id is required")
		return
	}
	deleted, err := s.deps.Companion.DeleteProfileNote(id)
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if !deleted {
		writeError(w, http.StatusNotFound, "profile note not found")
		return
	}
	writeJSON(w, http.StatusOK, s.companionMemorySnapshot())
}

type clearCompanionMemoryRequest struct {
	Scope string `json:"scope"` // "profile" | "recent" | "all" (default "profile")
}

func (s *Server) handleClearCompanionMemory(w http.ResponseWriter, r *http.Request) {
	if s.deps.Companion == nil {
		writeError(w, http.StatusServiceUnavailable, "companion brain unavailable")
		return
	}
	var req clearCompanionMemoryRequest
	if r.Body != nil {
		_ = decodeJSON(r.Body, &req)
	}
	scope := strings.ToLower(strings.TrimSpace(req.Scope))
	if scope == "" {
		scope = "profile"
	}
	if err := s.deps.Companion.ClearMemory(scope); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, s.companionMemorySnapshot())
}
