package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/approval"
	"github.com/pengzuhao/agy-pet/daemon/internal/audio"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
)

func TestCompanionMemoryHTTPCrudAndAuth(t *testing.T) {
	tmpDir := t.TempDir()
	vaultDir := filepath.Join(tmpDir, "vault")
	memDir := filepath.Join(vaultDir, "memories")
	if err := os.MkdirAll(memDir, 0o755); err != nil {
		t.Fatal(err)
	}
	vaultFile := filepath.Join(memDir, "dec-test.md")
	vaultRaw := "---\nid: dec-test\ntitle: Go 服务规范\ntype: decision\nscope: global\nstatus: active\ntrustLevel: verified\nkeywords:\n  - go\nsummary: 统一使用标准库 net/http。\n---\n正文。\n"
	if err := os.WriteFile(vaultFile, []byte(vaultRaw), 0o644); err != nil {
		t.Fatal(err)
	}

	cfgStore, err := config.NewStore(filepath.Join(tmpDir, "config.json"))
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	hub := sse.NewHub()
	defer hub.Close()
	machine := state.NewMachine(cfgStore, hub, state.Options{
		IdleFallbackDelay: 6 * time.Second,
		SleepAfterIdle:    10 * time.Minute,
	})
	defer machine.Close()

	comp := agy.NewCompanionBrainWithBackend(nil)
	comp.EnablePersistentMemory(filepath.Join(tmpDir, "companion_memory.json"))
	comp.EnablePersistentProfile(filepath.Join(tmpDir, "companion_profile.json"))
	comp.EnableReadOnlyKnowledge(vaultDir)

	srv := New(Dependencies{
		ConfigStore: cfgStore,
		Hub:         hub,
		Machine:     machine,
		Approvals:   approval.NewManager(),
		AudioCache:  audio.NewCache(4, tmpDir),
		PackLoader:  packs.NewLoader(tmpDir),
		TTS:         tts.NewManager(tts.Options{BaseURL: "http://127.0.0.1:1", CfgStore: cfgStore}),
		Dispatcher:  agy.NewDispatcher("agy", nil),
		Companion:   comp,
	})
	defer srv.Close()

	unauthClient := inMemClient(srv.Handler())
	authClient := inMemAuthClient(srv.Handler(), srv.AuthToken())
	base := "http://127.0.0.1:17388"

	// 1. All 4 memory endpoints require Bearer auth (401 without token).
	for _, tc := range []struct {
		method string
		path   string
		body   string
	}{
		{http.MethodGet, "/api/companion/memory", ""},
		{http.MethodPost, "/api/companion/profile/note", `{"text":"以后叫我浩哥"}`},
		{http.MethodDelete, "/api/companion/profile/note/pn-missing", ""},
		{http.MethodPost, "/api/companion/profile/clear", `{"scope":"profile"}`},
	} {
		req, _ := http.NewRequest(tc.method, base+tc.path, strings.NewReader(tc.body))
		resp, err := unauthClient.Do(req)
		if err != nil {
			t.Fatalf("unauth %s %s: %v", tc.method, tc.path, err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("unauth %s %s expected 401, got %d", tc.method, tc.path, resp.StatusCode)
		}
	}

	// 2. GET /api/companion/memory returns exact JSON contract with non-null arrays.
	resp, err := authClient.Get(base + "/api/companion/memory")
	if err != nil {
		t.Fatalf("GET /api/companion/memory: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	var mem model.CompanionMemoryResponse
	if err := json.NewDecoder(resp.Body).Decode(&mem); err != nil {
		t.Fatalf("decode memory: %v", err)
	}
	if !mem.OK || !mem.KnowledgeVaultAvailable || mem.KnowledgeVaultSource != "memloom_readonly" || mem.KnowledgeActiveCount != 1 {
		t.Fatalf("unexpected initial memory payload: %+v", mem)
	}
	if mem.RecentTurns == nil || mem.ProfileNotes == nil {
		t.Fatalf("expected non-nil recentTurns & profileNotes slices: %+v", mem)
	}

	// 3. POST /api/companion/profile/note with empty text -> HTTP 400.
	respEmpty, err := authClient.Post(base+"/api/companion/profile/note", "application/json", strings.NewReader(`{"text":"   "}`))
	if err != nil {
		t.Fatalf("POST empty note: %v", err)
	}
	respEmpty.Body.Close()
	if respEmpty.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on empty note text, got %d", respEmpty.StatusCode)
	}

	// 4. POST /api/companion/profile/note adds note & returns updated payload.
	respAdd, err := authClient.Post(base+"/api/companion/profile/note", "application/json", strings.NewReader(`{"text":"以后叫我浩哥"}`))
	if err != nil {
		t.Fatalf("POST note: %v", err)
	}
	if respAdd.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on add note, got %d", respAdd.StatusCode)
	}
	var afterAdd model.CompanionMemoryResponse
	if err := json.NewDecoder(respAdd.Body).Decode(&afterAdd); err != nil {
		t.Fatalf("decode afterAdd: %v", err)
	}
	respAdd.Body.Close()
	if len(afterAdd.ProfileNotes) != 1 || afterAdd.ProfileNotes[0].Text != "以后叫我浩哥" || afterAdd.ProfileNotes[0].ID == "" {
		t.Fatalf("unexpected profileNotes after add: %+v", afterAdd.ProfileNotes)
	}
	noteID := afterAdd.ProfileNotes[0].ID

	// 5. DELETE /api/companion/profile/note/{id} -> 404 when not found, 200 when found.
	req404, _ := http.NewRequest(http.MethodDelete, base+"/api/companion/profile/note/nonexistent-id", nil)
	resp404, err := authClient.Do(req404)
	if err != nil {
		t.Fatalf("DELETE 404: %v", err)
	}
	resp404.Body.Close()
	if resp404.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404 for missing note ID, got %d", resp404.StatusCode)
	}

	reqDel, _ := http.NewRequest(http.MethodDelete, base+"/api/companion/profile/note/"+noteID, nil)
	respDel, err := authClient.Do(reqDel)
	if err != nil {
		t.Fatalf("DELETE note: %v", err)
	}
	if respDel.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on delete note, got %d", respDel.StatusCode)
	}
	var afterDel model.CompanionMemoryResponse
	_ = json.NewDecoder(respDel.Body).Decode(&afterDel)
	respDel.Body.Close()
	if len(afterDel.ProfileNotes) != 0 {
		t.Fatalf("expected 0 notes after delete, got %+v", afterDel.ProfileNotes)
	}

	// 6. Add two notes then POST /api/companion/profile/clear (scope: "all") -> clears pet stores, NEVER touches vault!
	for _, txt := range []string{"我喜欢喝冰美式", "以后回答尽量简短"} {
		r, err := authClient.Post(base+"/api/companion/profile/note", "application/json", bytes.NewBufferString(`{"text":"`+txt+`"}`))
		if err != nil || r.StatusCode != http.StatusOK {
			t.Fatalf("seed note %q failed: err=%v resp=%v", txt, err, r)
		}
		r.Body.Close()
	}

	respBadScope, err := authClient.Post(base+"/api/companion/profile/clear", "application/json", strings.NewReader(`{"scope":"vault"}`))
	if err != nil {
		t.Fatalf("POST invalid clear scope: %v", err)
	}
	respBadScope.Body.Close()
	if respBadScope.StatusCode != http.StatusBadRequest {
		t.Fatalf("expected 400 on invalid clear scope, got %d", respBadScope.StatusCode)
	}

	respClr, err := authClient.Post(base+"/api/companion/profile/clear", "application/json", strings.NewReader(`{"scope":"all"}`))
	if err != nil {
		t.Fatalf("POST clear all: %v", err)
	}
	if respClr.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on clear all, got %d", respClr.StatusCode)
	}
	var afterClr model.CompanionMemoryResponse
	_ = json.NewDecoder(respClr.Body).Decode(&afterClr)
	respClr.Body.Close()
	if len(afterClr.ProfileNotes) != 0 || afterClr.RecentTurnsCount != 0 || !afterClr.KnowledgeVaultAvailable || afterClr.KnowledgeActiveCount != 1 {
		t.Fatalf("unexpected state after clear all: %+v", afterClr)
	}
	if gotRaw, err := os.ReadFile(vaultFile); err != nil || string(gotRaw) != vaultRaw {
		t.Fatalf("knowledge vault file must NEVER be modified by clear API! err=%v", err)
	}

	// 7. POST /api/config toggles the 3 memory booleans cleanly.
	respCfg, err := authClient.Post(base+"/api/config", "application/json", strings.NewReader(`{"companionKnowledgeReadEnabled":false,"companionIdeContextEnabled":false,"companionProfileEnabled":false}`))
	if err != nil || respCfg.StatusCode != http.StatusOK {
		t.Fatalf("POST /api/config memory toggles failed: err=%v resp=%v", err, respCfg)
	}
	var updatedCfg model.Config
	_ = json.NewDecoder(respCfg.Body).Decode(&updatedCfg)
	respCfg.Body.Close()
	if updatedCfg.CompanionKnowledgeReadEnabled || updatedCfg.CompanionIdeContextEnabled || updatedCfg.CompanionProfileEnabled {
		t.Fatalf("expected all 3 memory flags toggled false, got %+v", updatedCfg)
	}
}
