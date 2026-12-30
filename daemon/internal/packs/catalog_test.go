package packs

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func inMemHTTPClient(h http.Handler) *http.Client {
	return &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			resp := rec.Result()
			if resp.Body == nil {
				resp.Body = io.NopCloser(strings.NewReader(""))
			}
			return resp, nil
		}),
	}
}

func writeTestVideoPack(t *testing.T, baseDir, dirName, manifestID, name, idlePayload string) {
	t.Helper()
	vidDir := filepath.Join(baseDir, dirName, "videos")
	if err := os.MkdirAll(vidDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(vidDir, "idle.mp4"), []byte(idlePayload), 0o644); err != nil {
		t.Fatal(err)
	}
	manifest := map[string]any{
		"id":     manifestID,
		"name":   name,
		"engine": "video",
		"videos": map[string]string{"idle": "videos/idle.mp4"},
	}
	raw, _ := json.Marshal(manifest)
	if err := os.WriteFile(filepath.Join(baseDir, dirName, "pack.json"), raw, 0o644); err != nil {
		t.Fatal(err)
	}
}

type tarItem struct {
	name     string
	body     []byte
	typeflag byte
	linkname string
}

func buildTarGz(t *testing.T, items []tarItem) []byte {
	t.Helper()
	var buf bytes.Buffer
	gzw := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gzw)
	for _, it := range items {
		tf := it.typeflag
		if tf == 0 {
			tf = tar.TypeReg
		}
		hdr := &tar.Header{
			Name:     it.name,
			Mode:     0o644,
			Size:     int64(len(it.body)),
			Typeflag: tf,
			Linkname: it.linkname,
		}
		if tf == tar.TypeDir {
			hdr.Mode = 0o755
			hdr.Size = 0
		}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatalf("WriteHeader(%q): %v", it.name, err)
		}
		if tf == tar.TypeReg || tf == tar.TypeRegA {
			if _, err := tw.Write(it.body); err != nil {
				t.Fatalf("Write(%q): %v", it.name, err)
			}
		}
	}
	if err := tw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := gzw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestStandaloneBundleDiscoveryAndUserOverride(t *testing.T) {
	tmp := t.TempDir()
	// Simulate /Applications/AgyPet.app/Contents/Helpers/agy-petd with NO git repo anywhere.
	appContents := filepath.Join(tmp, "AgyPet.app", "Contents")
	exePath := filepath.Join(appContents, "Helpers", "agy-petd")
	bundledPacks := filepath.Join(appContents, "Resources", "packs")
	userPacks := filepath.Join(tmp, "home", ".config", "agy-pet", "packs")

	if err := os.MkdirAll(filepath.Dir(exePath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(exePath, []byte("fake-bin"), 0o755); err != nil {
		t.Fatal(err)
	}

	writeTestVideoPack(t, bundledPacks, "dafeiyu", "dafeiyu", "大肥鱼 Bundled", "BUNDLED-DFY")
	writeTestVideoPack(t, bundledPacks, "claude-ojou", "claude-ojou", "Claude Bundled", "BUNDLED-CLAUDE")

	// User packs extend bundled packs with grok-chan AND override dafeiyu.
	writeTestVideoPack(t, userPacks, "dafeiyu", "dafeiyu", "大肥鱼 UserOverride", "USER-DFY")
	writeTestVideoPack(t, userPacks, "grok-chan", "grok-chan", "Grok UserAdded", "USER-GROK")

	loader := NewLoaderWithOptions(LoaderOptions{
		RepoRoot:       filepath.Join(tmp, "nonexistent-repo"),
		UserPacksDir:   userPacks,
		ExecutablePath: exePath,
		EnableLayered:  true,
	})

	list := loader.List()
	if len(list) != 3 {
		t.Fatalf("expected 3 merged packs (claude-ojou, dafeiyu, grok-chan), got %d: %+v", len(list), list)
	}

	// dafeiyu must be overridden by user pack.
	df, ok := loader.Get("dafeiyu")
	if !ok || df.Name != "大肥鱼 UserOverride" {
		t.Fatalf("expected user override for dafeiyu, got ok=%v pack=%+v", ok, df)
	}
	dfAsset, err := loader.ResolveAsset("dafeiyu", "videos/idle.mp4")
	if err != nil {
		t.Fatalf("ResolveAsset dafeiyu failed: %v", err)
	}
	rawDF, _ := os.ReadFile(dfAsset)
	if string(rawDF) != "USER-DFY" {
		t.Fatalf("expected user asset USER-DFY, got %q", string(rawDF))
	}

	// claude-ojou comes from bundled ../Resources/packs.
	clAsset, err := loader.ResolveAsset("claude-ojou", "videos/idle.mp4")
	if err != nil {
		t.Fatalf("ResolveAsset claude-ojou failed: %v", err)
	}
	rawCL, _ := os.ReadFile(clAsset)
	if string(rawCL) != "BUNDLED-CLAUDE" {
		t.Fatalf("expected bundled asset BUNDLED-CLAUDE, got %q", string(rawCL))
	}

	// grok-chan comes from user packs.
	if gk, ok := loader.Get("grok-chan"); !ok || gk.Name != "Grok UserAdded" {
		t.Fatalf("expected user-added grok-chan, got ok=%v pack=%+v", ok, gk)
	}
}

func TestDoujieCanonicalAliasResolution(t *testing.T) {
	// Case 1: Only doujie-heisi exists on disk -> "doujie" resolves cleanly everywhere.
	root1 := t.TempDir()
	writeTestVideoPack(t, filepath.Join(root1, "packs"), "doujie-heisi", "doujie-heisi", "美女豆姐", "HEISI-MP4")
	l1 := NewLoader(root1)

	pk1, ok := l1.Get("doujie")
	if !ok || pk1.ID != "doujie-heisi" || pk1.SelfName != "美女豆姐" {
		t.Fatalf("expected Get(doujie) -> doujie-heisi, got ok=%v pack=%+v", ok, pk1)
	}
	if resolved := l1.ResolveValidPackID("doujie"); resolved != "doujie-heisi" {
		t.Fatalf("expected ResolveValidPackID(doujie) -> doujie-heisi, got %q", resolved)
	}
	asset1, err := l1.ResolveAsset("doujie", "videos/idle.mp4")
	if err != nil {
		t.Fatalf("expected ResolveAsset(doujie) -> doujie-heisi asset, got err=%v", err)
	}
	if data, _ := os.ReadFile(asset1); string(data) != "HEISI-MP4" {
		t.Fatalf("unexpected asset content %q", string(data))
	}

	// Case 2: Only doujie exists on disk -> "doujie-heisi" resolves cleanly AND defaults match doujie-heisi.
	root2 := t.TempDir()
	writeTestVideoPack(t, filepath.Join(root2, "packs"), "doujie", "doujie", "美女豆姐", "DOUJIE-MP4")
	l2 := NewLoader(root2)

	pk2, ok := l2.Get("doujie-heisi")
	if !ok || pk2.ID != "doujie" || pk2.SelfName != "美女豆姐" ||
		pk2.RecommendedPersonaID != "gentle_sister" || pk2.RecommendedVoiceID != "lazy_oneesan" {
		t.Fatalf("expected Get(doujie-heisi) -> doujie with defaults, got ok=%v pack=%+v", ok, pk2)
	}
	if resolved := l2.ResolveValidPackID("doujie-heisi"); resolved != "doujie" {
		t.Fatalf("expected ResolveValidPackID(doujie-heisi) -> doujie, got %q", resolved)
	}
	if _, err := l2.ResolveAsset("doujie-heisi", "videos/idle.mp4"); err != nil {
		t.Fatalf("expected ResolveAsset(doujie-heisi) -> doujie asset, got err=%v", err)
	}
}

func TestCatalogLoadMissingAndInstalledFlags(t *testing.T) {
	// 1. Missing catalog.json returns empty list gracefully.
	emptyRoot := t.TempDir()
	emptyLoader := NewLoader(emptyRoot)
	catEmpty, err := emptyLoader.LoadCatalog()
	if err != nil {
		t.Fatalf("expected nil error when catalog missing, got %v", err)
	}
	if catEmpty.Packs == nil || len(catEmpty.Packs) != 0 {
		t.Fatalf("expected non-nil empty slice, got %+v", catEmpty)
	}

	// 2. Catalog inside bundled ../Resources/packs/catalog.json annotates installed flags accurately (including aliases).
	tmp := t.TempDir()
	exePath := filepath.Join(tmp, "AgyPet.app", "Contents", "Helpers", "agy-petd")
	bundledPacks := filepath.Join(tmp, "AgyPet.app", "Contents", "Resources", "packs")
	userPacks := filepath.Join(tmp, "user-packs")
	_ = os.MkdirAll(filepath.Dir(exePath), 0o755)
	_ = os.WriteFile(exePath, []byte("bin"), 0o755)

	writeTestVideoPack(t, bundledPacks, "dafeiyu", "dafeiyu", "大肥鱼", "DFY")
	writeTestVideoPack(t, userPacks, "doujie-heisi", "doujie-heisi", "美女豆姐", "DJ")

	catalogJSON := `{
		"version": 1,
		"releaseTag": "packs-v1",
		"packs": [
			{"id": "dafeiyu", "name": "大肥鱼", "defaultBuiltIn": true, "sizeMB": 14.2},
			{"id": "doujie", "name": "美女豆姐", "aliases": ["doujie-heisi"], "sizeMB": 18.0, "downloadUrl": "https://example.com/pack-doujie.tar.gz"},
			{"id": "grok-chan", "name": "Grok 娘", "sizeMB": 19.5, "downloadUrl": "https://example.com/pack-grok-chan.tar.gz"}
		]
	}`
	if err := os.WriteFile(filepath.Join(bundledPacks, "catalog.json"), []byte(catalogJSON), 0o644); err != nil {
		t.Fatal(err)
	}

	loader := NewLoaderWithOptions(LoaderOptions{
		UserPacksDir:   userPacks,
		ExecutablePath: exePath,
		EnableLayered:  true,
	})
	cat, err := loader.LoadCatalog()
	if err != nil {
		t.Fatalf("LoadCatalog failed: %v", err)
	}
	if cat.Version != 1 || cat.ReleaseTag != "packs-v1" || len(cat.Packs) != 3 {
		t.Fatalf("unexpected catalog metadata/count: %+v", cat)
	}
	byID := map[string]CatalogEntry{}
	for _, p := range cat.Packs {
		byID[p.ID] = p
	}
	if !byID["dafeiyu"].Installed {
		t.Fatalf("expected dafeiyu installed=true")
	}
	if !byID["doujie"].Installed {
		t.Fatalf("expected doujie installed=true via doujie-heisi alias")
	}
	if byID["grok-chan"].Installed {
		t.Fatalf("expected grok-chan installed=false")
	}

	// 3. Optional catalog.local.json merges local-only entries and overrides matching IDs without touching catalog.json.
	writeTestVideoPack(t, userPacks, "local-private", "local-private", "私有本地包", "LP")
	localCatalogJSON := `{
		"packs": [
			{"id": "local-private", "name": "私有本地包", "sizeMB": 12.0},
			{"id": "grok-chan", "name": "Grok 娘 (Local Override)", "sizeMB": 19.5, "downloadUrl": "https://example.com/pack-grok-chan.tar.gz"}
		]
	}`
	if err := os.WriteFile(filepath.Join(userPacks, "catalog.local.json"), []byte(localCatalogJSON), 0o644); err != nil {
		t.Fatal(err)
	}
	loaderMerged := NewLoaderWithOptions(LoaderOptions{
		UserPacksDir:   userPacks,
		ExecutablePath: exePath,
		EnableLayered:  true,
	})
	catMerged, err := loaderMerged.LoadCatalog()
	if err != nil {
		t.Fatalf("LoadCatalog with local overlay failed: %v", err)
	}
	if len(catMerged.Packs) != 4 {
		t.Fatalf("expected 4 merged catalog entries, got %d: %+v", len(catMerged.Packs), catMerged.Packs)
	}
	mergedByID := map[string]CatalogEntry{}
	for _, p := range catMerged.Packs {
		mergedByID[p.ID] = p
	}
	if !mergedByID["local-private"].Installed {
		t.Fatalf("expected local-private installed=true")
	}
	if mergedByID["grok-chan"].Name != "Grok 娘 (Local Override)" {
		t.Fatalf("expected local overlay to override grok-chan name, got %q", mergedByID["grok-chan"].Name)
	}
}

func TestInstallFromCatalogAndTarSecurity(t *testing.T) {
	tmp := t.TempDir()
	bundledPacks := filepath.Join(tmp, "bundle", "packs")
	userPacks := filepath.Join(tmp, "user-packs")
	writeTestVideoPack(t, bundledPacks, "dafeiyu", "dafeiyu", "大肥鱼", "DFY")

	grokArchive := buildTarGz(t, []tarItem{
		{name: "pack.json", body: []byte(`{"id":"grok-chan","name":"Grok 娘","engine":"video","videos":{"idle":"videos/idle.mp4"}}`)},
		{name: "videos/idle.mp4", body: []byte("GROK-IDLE-MP4")},
		{name: "preview.png", body: []byte("PNG-PREVIEW")},
	})
	grokSum := sha256.Sum256(grokArchive)
	grokSHA := hex.EncodeToString(grokSum[:])

	qwenWrappedArchive := buildTarGz(t, []tarItem{
		{name: "qwen-chan/", typeflag: tar.TypeDir},
		{name: "qwen-chan/pack.json", body: []byte(`{"id":"qwen-chan","name":"千问娘","engine":"video","videos":{"idle":"videos/idle.mp4"}}`)},
		{name: "qwen-chan/videos/idle.mp4", body: []byte("QWEN-IDLE-MP4")},
	})
	qwenSum := sha256.Sum256(qwenWrappedArchive)
	qwenSHA := hex.EncodeToString(qwenSum[:])

	traversalArchive := buildTarGz(t, []tarItem{
		{name: "../escape.txt", body: []byte("pwned")},
	})
	travSum := sha256.Sum256(traversalArchive)
	travSHA := hex.EncodeToString(travSum[:])

	symlinkArchive := buildTarGz(t, []tarItem{
		{name: "pack.json", body: []byte(`{"id":"bad-sym","name":"Bad","engine":"video","videos":{"idle":"videos/idle.mp4"}}`)},
		{name: "videos/idle.mp4", typeflag: tar.TypeSymlink, linkname: "/etc/passwd"},
	})
	symSum := sha256.Sum256(symlinkArchive)
	symSHA := hex.EncodeToString(symSum[:])

	absPathArchive := buildTarGz(t, []tarItem{
		{name: "/etc/evil.txt", body: []byte("abs")},
	})
	absSum := sha256.Sum256(absPathArchive)
	absSHA := hex.EncodeToString(absSum[:])

	catalogJSON := `{
		"version": 1,
		"releaseTag": "packs-v1",
		"packs": [
			{"id": "grok-chan", "name": "Grok 娘", "downloadUrl": "https://packs.local/pack-grok-chan.tar.gz", "sha256": "` + grokSHA + `"},
			{"id": "qwen-chan", "name": "千问娘", "downloadUrl": "https://packs.local/pack-qwen-chan.tar.gz", "sha256": "` + qwenSHA + `"},
			{"id": "bad-trav", "name": "Bad Trav", "downloadUrl": "https://packs.local/bad-trav.tar.gz", "sha256": "` + travSHA + `"},
			{"id": "bad-sym", "name": "Bad Sym", "downloadUrl": "https://packs.local/bad-sym.tar.gz", "sha256": "` + symSHA + `"},
			{"id": "bad-abs", "name": "Bad Abs", "downloadUrl": "https://packs.local/bad-abs.tar.gz", "sha256": "` + absSHA + `"},
			{"id": "bad-big", "name": "Bad Big", "downloadUrl": "https://packs.local/bad-big.tar.gz", "sha256": "` + grokSHA + `"},
			{"id": "bad-sha", "name": "Bad SHA", "downloadUrl": "https://packs.local/pack-grok-chan.tar.gz", "sha256": "0000000000000000000000000000000000000000000000000000000000000000"},
			{"id": "bad-http", "name": "Bad HTTP", "downloadUrl": "http://packs.local/pack-grok-chan.tar.gz", "sha256": "` + grokSHA + `"},
			{"id": "bad-no-sha", "name": "Missing SHA", "downloadUrl": "https://packs.local/pack-grok-chan.tar.gz"},
			{"id": "bad-short-sha", "name": "Malformed SHA", "downloadUrl": "https://packs.local/pack-grok-chan.tar.gz", "sha256": "deadbeef"}
		]
	}`
	if err := os.WriteFile(filepath.Join(bundledPacks, "catalog.json"), []byte(catalogJSON), 0o644); err != nil {
		t.Fatal(err)
	}

	httpClient := inMemHTTPClient(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/pack-grok-chan.tar.gz":
			_, _ = w.Write(grokArchive)
		case "/pack-qwen-chan.tar.gz":
			_, _ = w.Write(qwenWrappedArchive)
		case "/bad-trav.tar.gz":
			_, _ = w.Write(traversalArchive)
		case "/bad-sym.tar.gz":
			_, _ = w.Write(symlinkArchive)
		case "/bad-abs.tar.gz":
			_, _ = w.Write(absPathArchive)
		case "/bad-big.tar.gz":
			w.Header().Set("Content-Length", "105906176") // > 100 MiB
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	}))

	loader := NewLoaderWithOptions(LoaderOptions{
		ExtraPacksDir: bundledPacks,
		UserPacksDir:  userPacks,
		HTTPClient:    httpClient,
	})
	ctx := context.Background()

	// 1. Flat-root archive installs cleanly into userPacks/grok-chan with SHA256 verification.
	installed, err := loader.InstallFromCatalog(ctx, "grok-chan")
	if err != nil {
		t.Fatalf("InstallFromCatalog(grok-chan) failed: %v", err)
	}
	if installed.ID != "grok-chan" || installed.Name != "Grok 娘" {
		t.Fatalf("unexpected installed manifest: %+v", installed)
	}
	if _, err := os.Stat(filepath.Join(userPacks, "grok-chan", "pack.json")); err != nil {
		t.Fatalf("expected atomic install under userPacks/grok-chan: %v", err)
	}
	// Catalog now marks grok-chan as installed=true!
	catAfter, err := loader.LoadCatalog()
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range catAfter.Packs {
		if entry.ID == "grok-chan" && !entry.Installed {
			t.Fatalf("expected grok-chan installed=true after install")
		}
	}

	// 2. Single-wrapper archive unwraps cleanly into userPacks/qwen-chan.
	qwen, err := loader.InstallFromCatalog(ctx, "qwen-chan")
	if err != nil || qwen.ID != "qwen-chan" {
		t.Fatalf("InstallFromCatalog(qwen-chan) failed: err=%v pack=%+v", err, qwen)
	}

	// 3. Security rejections: path traversal, symlink, absolute path, >100MB archive,
	// bad SHA256, plaintext http:// URL, missing/malformed SHA256, unknown pack.
	secCases := []struct {
		id      string
		wantErr error
	}{
		{"bad-trav", ErrInstallUnsafeArchive},
		{"bad-sym", ErrInstallUnsafeArchive},
		{"bad-abs", ErrInstallUnsafeArchive},
		{"bad-big", ErrInstallArchiveTooLarge},
		{"bad-sha", ErrInstallChecksumFailed},
		{"bad-http", ErrCatalogInvalidURL},
		{"bad-no-sha", ErrCatalogMissingSHA256},
		{"bad-short-sha", ErrCatalogMissingSHA256},
		{"unknown-pack", ErrCatalogPackNotFound},
	}
	for _, tc := range secCases {
		if _, err := loader.InstallFromCatalog(ctx, tc.id); !errors.Is(err, tc.wantErr) {
			t.Errorf("InstallFromCatalog(%q): got err=%v, want %v", tc.id, err, tc.wantErr)
		}
		if _, statErr := os.Stat(filepath.Join(userPacks, tc.id)); !errors.Is(statErr, os.ErrNotExist) {
			t.Errorf("expected no directory left behind for rejected pack %q", tc.id)
		}
	}

	// Verify missing SHA256 also satisfies errors.Is(err, ErrInstallChecksumFailed) for HTTP 400 mapping.
	if _, err := loader.InstallFromCatalog(ctx, "bad-no-sha"); !errors.Is(err, ErrInstallChecksumFailed) {
		t.Fatalf("expected bad-no-sha error to wrap ErrInstallChecksumFailed, got %v", err)
	}

	// 4. Direct ExtractSafeTarGz checks for nested traversal, hardlinks, and backslashes.
	hardlinkArchive := buildTarGz(t, []tarItem{
		{name: "evil-hardlink", typeflag: tar.TypeLink, linkname: "/etc/passwd"},
	})
	if err := ExtractSafeTarGz(bytes.NewReader(hardlinkArchive), t.TempDir()); !errors.Is(err, ErrInstallUnsafeArchive) {
		t.Fatalf("expected hardlink rejection, got %v", err)
	}

	nestedTravArchive := buildTarGz(t, []tarItem{
		{name: "videos/../../escape.mp4", body: []byte("bad")},
	})
	if err := ExtractSafeTarGz(bytes.NewReader(nestedTravArchive), t.TempDir()); !errors.Is(err, ErrInstallUnsafeArchive) {
		t.Fatalf("expected nested traversal rejection, got %v", err)
	}

	backslashArchive := buildTarGz(t, []tarItem{
		{name: `videos\..\escape.mp4`, body: []byte("bad")},
	})
	if err := ExtractSafeTarGz(bytes.NewReader(backslashArchive), t.TempDir()); !errors.Is(err, ErrInstallUnsafeArchive) {
		t.Fatalf("expected backslash path rejection, got %v", err)
	}
}

func TestInstallFromCatalogMirrorFallbackAndTamperRejection(t *testing.T) {
	repoRoot := t.TempDir()
	userPacks := t.TempDir()
	packsDir := filepath.Join(repoRoot, "packs")
	if err := os.MkdirAll(packsDir, 0o755); err != nil {
		t.Fatal(err)
	}

	validArchive := buildTarGz(t, []tarItem{
		{name: "pack.json", body: []byte(`{"id":"mirror-bot","name":"Mirror Bot","engine":"video","videos":{"idle":"videos/idle.mp4"}}`)},
		{name: "videos/idle.mp4", body: []byte("valid-video-bytes")},
	})
	sum := sha256.Sum256(validArchive)
	validSHA := hex.EncodeToString(sum[:])

	tamperedArchive := buildTarGz(t, []tarItem{
		{name: "pack.json", body: []byte(`{"id":"tampered-bot","name":"Tampered Bot","engine":"video","videos":{"idle":"videos/idle.mp4"}}`)},
		{name: "videos/idle.mp4", body: []byte("tampered-video-bytes")},
	})

	var requestedURLs []string
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requestedURLs = append(requestedURLs, r.URL.String())
		switch r.URL.Path {
		case "/primary/pack-mirror-bot.tar.gz":
			w.WriteHeader(http.StatusForbidden)
		case "/mirror1/pack-mirror-bot.tar.gz":
			w.WriteHeader(http.StatusNotFound)
		case "/mirror2/pack-mirror-bot.tar.gz":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(validArchive)
		case "/primary/pack-tampered-bot.tar.gz":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(tamperedArchive)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})

	catalog := map[string]any{
		"version": 1,
		"packs": []map[string]any{
			{
				"id":          "mirror-bot",
				"name":        "Mirror Bot",
				"engine":      "video",
				"downloadUrl": "https://example.test/primary/pack-mirror-bot.tar.gz",
				"mirrorUrls": []string{
					"https://example.test/mirror1/pack-mirror-bot.tar.gz",
					"https://example.test/mirror2/pack-mirror-bot.tar.gz",
				},
				"sha256": validSHA,
			},
			{
				"id":          "tampered-bot",
				"name":        "Tampered Bot",
				"engine":      "video",
				"downloadUrl": "https://example.test/primary/pack-tampered-bot.tar.gz",
				"mirrorUrls": []string{
					"https://example.test/mirror2/pack-mirror-bot.tar.gz",
				},
				"sha256": validSHA,
			},
		},
	}
	rawCatalog, _ := json.Marshal(catalog)
	if err := os.WriteFile(filepath.Join(packsDir, "catalog.json"), rawCatalog, 0o644); err != nil {
		t.Fatal(err)
	}

	loader := NewLoaderWithOptions(LoaderOptions{
		ExtraPacksDir: packsDir,
		UserPacksDir:  userPacks,
		HTTPClient:    inMemHTTPClient(handler),
	})

	ctx := context.Background()
	// 1. Primary 403 -> mirror1 404 -> mirror2 200 succeeds with valid SHA-256.
	manifest, err := loader.InstallFromCatalog(ctx, "mirror-bot")
	if err != nil {
		t.Fatalf("InstallFromCatalog(mirror-bot) failed: %v", err)
	}
	if manifest.ID != "mirror-bot" {
		t.Fatalf("unexpected manifest ID: %q", manifest.ID)
	}
	if len(requestedURLs) != 3 {
		t.Fatalf("expected 3 download attempts across primary+mirrors, got %v", requestedURLs)
	}

	// 2. Tampered payload fails closed immediately with ErrInstallChecksumFailed.
	if _, err := loader.InstallFromCatalog(ctx, "tampered-bot"); !errors.Is(err, ErrInstallChecksumFailed) {
		t.Fatalf("expected ErrInstallChecksumFailed for tampered archive, got %v", err)
	}
	if _, statErr := os.Stat(filepath.Join(userPacks, "tampered-bot")); !errors.Is(statErr, os.ErrNotExist) {
		t.Fatalf("expected no directory left behind for tampered pack")
	}
}

func TestInstallFromCatalogEnvMirrorFallbackAndTamperRejection(t *testing.T) {
	validArchive := buildTarGz(t, []tarItem{
		{name: "pack.json", body: []byte(`{"id":"env-mirror-bot","name":"Env Mirror Bot","engine":"video","videos":{"idle":"videos/idle.mp4"}}`)},
		{name: "videos/idle.mp4", body: []byte("valid-video-bytes")},
	})
	sum := sha256.Sum256(validArchive)
	validSHA := hex.EncodeToString(sum[:])
	tamperedArchive := buildTarGz(t, []tarItem{
		{name: "pack.json", body: []byte(`{"id":"env-tampered-bot","name":"Env Tampered Bot","engine":"video","videos":{"idle":"videos/idle.mp4"}}`)},
		{name: "videos/idle.mp4", body: []byte("tampered-video-bytes")},
	})
	var requested []string

	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		requested = append(requested, r.URL.String())
		switch r.URL.String() {
		case "https://example.test/primary/pack-env-mirror-bot.tar.gz":
			w.WriteHeader(http.StatusForbidden)
		case "https://mirror-env.test/releases/pack-env-mirror-bot.tar.gz":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(validArchive)
		case "https://example.test/primary/pack-env-tampered.tar.gz":
			w.WriteHeader(http.StatusForbidden)
		case "https://mirror-env.test/releases/pack-env-tampered.tar.gz":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(tamperedArchive)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	})

	packsDir := t.TempDir()
	userPacks := t.TempDir()
	catalog := map[string]any{
		"version": 1,
		"packs": []map[string]any{
			{
				"id":          "env-mirror-bot",
				"name":        "Env Mirror Bot",
				"engine":      "video",
				"downloadUrl": "https://example.test/primary/pack-env-mirror-bot.tar.gz",
				"sha256":      validSHA,
			},
			{
				"id":          "env-tampered-bot",
				"name":        "Env Tampered Bot",
				"engine":      "video",
				"downloadUrl": "https://example.test/primary/pack-env-tampered.tar.gz",
				"sha256":      validSHA,
			},
		},
	}
	rawCatalog, _ := json.Marshal(catalog)
	if err := os.WriteFile(filepath.Join(packsDir, "catalog.json"), rawCatalog, 0o644); err != nil {
		t.Fatal(err)
	}

	t.Setenv("AGY_PET_RELEASE_MIRROR", "http://insecure.invalid, https://mirror-env.test/releases/")
	loader := NewLoaderWithOptions(LoaderOptions{
		ExtraPacksDir: packsDir,
		UserPacksDir:  userPacks,
		HTTPClient:    inMemHTTPClient(handler),
	})

	manifest, err := loader.InstallFromCatalog(context.Background(), "env-mirror-bot")
	if err != nil {
		t.Fatalf("InstallFromCatalog(env-mirror-bot) failed: %v", err)
	}
	if manifest.ID != "env-mirror-bot" || len(requested) != 2 {
		t.Fatalf("expected fallback via env mirror, id=%q requested=%v", manifest.ID, requested)
	}

	if _, err := loader.InstallFromCatalog(context.Background(), "env-tampered-bot"); !errors.Is(err, ErrInstallChecksumFailed) {
		t.Fatalf("expected ErrInstallChecksumFailed for tampered env mirror payload, got %v", err)
	}
}
