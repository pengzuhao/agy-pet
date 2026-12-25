package server

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

// applyPackSwitchDefaults canonicalizes packId aliases (e.g. doujie <-> doujie-heisi)
// and aligns recommended personaId/voiceId when autoMatchPackPersona is enabled.
func (s *Server) applyPackSwitchDefaults(prev model.Config, patch *model.ConfigPatch) {
	if patch.PackID == nil || strings.TrimSpace(*patch.PackID) == "" || s.deps.PackLoader == nil {
		return
	}
	pk, ok := s.deps.PackLoader.Get(*patch.PackID)
	if !ok {
		return
	}
	if pk.ID != *patch.PackID {
		canonical := pk.ID
		patch.PackID = &canonical
	}
	autoMatch := prev.AutoMatchPackPersona
	if patch.AutoMatchPackPersona != nil {
		autoMatch = *patch.AutoMatchPackPersona
	}
	if autoMatch && *patch.PackID != prev.PackID {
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

func (s *Server) handlePacks(w http.ResponseWriter, r *http.Request) {
	if s.deps.PackLoader == nil {
		writeJSON(w, http.StatusOK, []model.PackManifest{})
		return
	}
	writeJSON(w, http.StatusOK, s.deps.PackLoader.List())
}

// handlePacksCatalog serves GET /api/packs/catalog, reading packs/catalog.json and annotating
// each pack entry with "installed": true/false. Returns {"packs":[]} gracefully if no catalog exists.
func (s *Server) handlePacksCatalog(w http.ResponseWriter, r *http.Request) {
	if s.deps.PackLoader == nil {
		writeJSON(w, http.StatusOK, packs.CatalogResponse{Packs: []packs.CatalogEntry{}})
		return
	}
	catalog, err := s.deps.PackLoader.LoadCatalog()
	if err != nil {
		writeError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, catalog)
}

type installPackRequest struct {
	ID string `json:"id"`
}

// handlePackInstall serves POST /api/packs/install. It accepts ONLY {"id":"<pack-id>"},
// looks up downloadUrl strictly from packs/catalog.json (never trusting client URLs),
// verifies and extracts the .tar.gz atomically, reloads packs, and returns the updated list.
func (s *Server) handlePackInstall(w http.ResponseWriter, r *http.Request) {
	if s.deps.PackLoader == nil {
		writeError(w, http.StatusServiceUnavailable, "pack loader unavailable")
		return
	}
	var req installPackRequest
	if err := decodeJSON(r.Body, &req); err != nil {
		writeError(w, http.StatusBadRequest, "invalid json: "+err.Error())
		return
	}
	packID := strings.TrimSpace(req.ID)
	if packID == "" {
		writeError(w, http.StatusBadRequest, "id is required")
		return
	}

	installed, err := s.deps.PackLoader.InstallFromCatalog(r.Context(), packID)
	if err != nil {
		switch {
		case errors.Is(err, packs.ErrCatalogPackNotFound):
			writeError(w, http.StatusNotFound, err.Error())
		case errors.Is(err, packs.ErrInstallArchiveTooLarge):
			writeError(w, http.StatusRequestEntityTooLarge, err.Error())
		case errors.Is(err, packs.ErrInvalidPath),
			errors.Is(err, packs.ErrCatalogMissingDownload),
			errors.Is(err, packs.ErrCatalogInvalidURL),
			errors.Is(err, packs.ErrInstallUnsafeArchive),
			errors.Is(err, packs.ErrInstallChecksumFailed),
			errors.Is(err, packs.ErrPackMissingManifest):
			writeError(w, http.StatusBadRequest, err.Error())
		default:
			writeError(w, http.StatusBadGateway, err.Error())
		}
		return
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":    true,
		"id":    installed.ID,
		"pack":  installed,
		"packs": s.deps.PackLoader.List(),
	})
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
			s.deps.Machine.BroadcastConfig(sanitizeConfigForClient(updated))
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
			s.deps.Machine.BroadcastConfig(sanitizeConfigForClient(updated))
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
			s.deps.Machine.BroadcastConfig(sanitizeConfigForClient(updated))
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
	s.broadcastAudioStop("showcase")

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
	s.broadcastEvent("motion_play", map[string]any{
		"clip":   clip,
		"label":  strings.TrimSpace(req.Label),
		"packId": strings.TrimSpace(req.PackID),
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":   true,
		"clip": clip,
	})
}
