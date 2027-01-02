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
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	// MaxInstallArchiveBytes caps online pack .tar.gz downloads at 500 MiB.
	MaxInstallArchiveBytes int64 = 500 << 20
	// MaxInstallUnpackedBytes caps unpacked pack size to guard against gzip/tar bombs.
	MaxInstallUnpackedBytes int64 = 800 << 20
	maxInstallFiles               = 500
)

var (
	ErrCatalogPackNotFound    = errors.New("pack not found in catalog")
	ErrCatalogMissingDownload = errors.New("catalog entry has no downloadUrl")
	ErrCatalogInvalidURL      = errors.New("catalog downloadUrl must use https")
	ErrCatalogMissingSHA256   = errors.New("catalog entry missing valid sha256 checksum")
	ErrInstallArchiveTooLarge = errors.New("pack archive exceeds 500MB limit")
	ErrInstallChecksumFailed  = errors.New("pack archive sha256 checksum mismatch")
	ErrInstallUnsafeArchive   = errors.New("unsafe path or entry in pack archive")
)

// CatalogEntry describes one character pack entry in packs/catalog.json.
type CatalogEntry struct {
	ID                   string   `json:"id"`
	Name                 string   `json:"name,omitempty"`
	SelfName             string   `json:"selfName,omitempty"`
	Emoji                string   `json:"emoji,omitempty"`
	Tagline              string   `json:"tagline,omitempty"`
	Description          string   `json:"description,omitempty"`
	Category             string   `json:"category,omitempty"`
	Archetype            string   `json:"archetype,omitempty"`
	Engine               string   `json:"engine,omitempty"`
	MotionCount          int      `json:"motionCount,omitempty"`
	DefaultBuiltIn       bool     `json:"defaultBuiltIn,omitempty"`
	SizeMB               float64  `json:"sizeMB,omitempty"`
	SizeBytes            int64    `json:"sizeBytes,omitempty"`
	RecommendedPersonaID string   `json:"recommendedPersonaId,omitempty"`
	RecommendedVoiceID   string   `json:"recommendedVoiceId,omitempty"`
	PreviewURL           string   `json:"previewUrl,omitempty"`
	DownloadURL          string   `json:"downloadUrl,omitempty"`
	MirrorURLs           []string `json:"mirrorUrls,omitempty"`
	SHA256               string   `json:"sha256,omitempty"`
	Aliases              []string `json:"aliases,omitempty"`
	Installed            bool     `json:"installed"`
}

// CatalogResponse is the JSON payload returned by GET /api/packs/catalog.
type CatalogResponse struct {
	Version    int            `json:"version,omitempty"`
	ReleaseTag string         `json:"releaseTag,omitempty"`
	Packs      []CatalogEntry `json:"packs"`
}

func (l *Loader) catalogCandidatePathsFor(filename string) []string {
	var paths []string
	seen := make(map[string]bool)
	add := func(p string) {
		p = strings.TrimSpace(p)
		if p == "" {
			return
		}
		clean := filepath.Clean(p)
		if abs, err := filepath.Abs(clean); err == nil {
			clean = abs
		}
		if seen[clean] {
			return
		}
		seen[clean] = true
		paths = append(paths, clean)
	}

	// 1. Configured pack searchDirs (highest priority first so user/explicit packsDir wins).
	for i := len(l.searchDirs) - 1; i >= 0; i-- {
		add(filepath.Join(l.searchDirs[i], filename))
	}
	// 2. Executable-relative ../Resources/packs/<filename> (standalone .app bundle).
	if bundled := DiscoverBundledPacksDir(l.executablePath); bundled != "" {
		add(filepath.Join(bundled, filename))
	}
	// 3. Repo root packs/<filename>.
	if l.repoRoot != "" {
		add(filepath.Join(l.repoRoot, "packs", filename))
	}
	return paths
}

func (l *Loader) catalogCandidatePaths() []string {
	return l.catalogCandidatePathsFor("catalog.json")
}

func parseCatalogBytes(raw []byte) (CatalogResponse, error) {
	var resp CatalogResponse
	raw = bytes.TrimSpace(raw)
	if len(raw) == 0 {
		resp.Packs = []CatalogEntry{}
		return resp, nil
	}
	if raw[0] == '[' {
		var entries []CatalogEntry
		if err := json.Unmarshal(raw, &entries); err != nil {
			return resp, fmt.Errorf("parse catalog array: %w", err)
		}
		resp.Packs = entries
	} else {
		if err := json.Unmarshal(raw, &resp); err != nil {
			return resp, fmt.Errorf("parse catalog json: %w", err)
		}
	}
	if resp.Packs == nil {
		resp.Packs = []CatalogEntry{}
	}
	return resp, nil
}

// LoadCatalog discovers packs/catalog.json (plus optional local overlay packs/catalog.local.json),
// parses and merges entries by id, and annotates each entry with Installed=true/false based on
// currently loaded packs (respecting canonical aliases).
// When no catalog exists, it returns an empty list gracefully with nil error.
func (l *Loader) LoadCatalog() (CatalogResponse, error) {
	empty := CatalogResponse{Packs: []CatalogEntry{}}

	var resp CatalogResponse
	resp.Packs = []CatalogEntry{}
	foundBase := false
	for _, path := range l.catalogCandidatePaths() {
		data, err := os.ReadFile(path)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return empty, fmt.Errorf("read catalog %s: %w", path, err)
		}
		parsed, err := parseCatalogBytes(data)
		if err != nil {
			return empty, err
		}
		resp = parsed
		foundBase = true
		break
	}

	// Merge optional local-only overlays (e.g. packs/catalog.local.json) lowest-to-highest priority
	// so private/untracked packs work locally without dirtying tracked packs/catalog.json.
	localPaths := l.catalogCandidatePathsFor("catalog.local.json")
	foundLocal := false
	indexByID := make(map[string]int, len(resp.Packs))
	for i := range resp.Packs {
		id := strings.TrimSpace(resp.Packs[i].ID)
		resp.Packs[i].ID = id
		if id != "" {
			indexByID[id] = i
		}
	}
	for i := len(localPaths) - 1; i >= 0; i-- {
		data, err := os.ReadFile(localPaths[i])
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			return empty, fmt.Errorf("read local catalog %s: %w", localPaths[i], err)
		}
		overlay, err := parseCatalogBytes(data)
		if err != nil {
			return empty, err
		}
		foundLocal = true
		if resp.Version == 0 && overlay.Version != 0 {
			resp.Version = overlay.Version
		}
		if resp.ReleaseTag == "" && overlay.ReleaseTag != "" {
			resp.ReleaseTag = overlay.ReleaseTag
		}
		for _, entry := range overlay.Packs {
			entry.ID = strings.TrimSpace(entry.ID)
			if entry.ID == "" {
				continue
			}
			if idx, exists := indexByID[entry.ID]; exists {
				resp.Packs[idx] = entry
			} else {
				indexByID[entry.ID] = len(resp.Packs)
				resp.Packs = append(resp.Packs, entry)
			}
		}
	}

	if !foundBase && !foundLocal {
		return empty, nil
	}

	loaded := l.List()
	loadedSet := make(map[string]bool, len(loaded)*2)
	for _, p := range loaded {
		loadedSet[p.ID] = true
		if alias, ok := CanonicalPackAlias(p.ID); ok {
			loadedSet[alias] = true
		}
	}

	for i := range resp.Packs {
		entry := &resp.Packs[i]
		entry.ID = strings.TrimSpace(entry.ID)
		entry.Installed = isCatalogEntryInstalled(*entry, loadedSet)
	}
	return resp, nil
}

func isCatalogEntryInstalled(entry CatalogEntry, loadedSet map[string]bool) bool {
	if loadedSet[entry.ID] {
		return true
	}
	for _, cand := range PackAliases(entry.ID) {
		if loadedSet[cand] {
			return true
		}
	}
	for _, alias := range entry.Aliases {
		a := strings.TrimSpace(alias)
		if a != "" && loadedSet[a] {
			return true
		}
	}
	return false
}

func findCatalogEntry(entries []CatalogEntry, requestedID string) (CatalogEntry, bool) {
	req := strings.TrimSpace(requestedID)
	if req == "" {
		return CatalogEntry{}, false
	}
	reqCandidates := PackAliases(req)
	for _, entry := range entries {
		for _, cand := range reqCandidates {
			if entry.ID == cand {
				return entry, true
			}
			for _, alias := range entry.Aliases {
				if strings.TrimSpace(alias) == cand {
					return entry, true
				}
			}
		}
	}
	return CatalogEntry{}, false
}

// InstallFromCatalog downloads the catalog-approved .tar.gz for packID (never trusting client URLs),
// validates all archive paths and assets, extracts atomically into WritablePacksDir()/<id>,
// invalidates cache, and returns the loaded PackManifest.
func (l *Loader) InstallFromCatalog(ctx context.Context, packID string) (model.PackManifest, error) {
	reqID := strings.TrimSpace(packID)
	if !validPackDirIDRe.MatchString(reqID) || strings.HasPrefix(reqID, "_") || strings.HasPrefix(reqID, ".") {
		return model.PackManifest{}, ErrInvalidPath
	}

	catalog, err := l.LoadCatalog()
	if err != nil {
		return model.PackManifest{}, err
	}
	entry, ok := findCatalogEntry(catalog.Packs, reqID)
	if !ok {
		return model.PackManifest{}, fmt.Errorf("%w: %s", ErrCatalogPackNotFound, reqID)
	}

	targetID := strings.TrimSpace(entry.ID)
	if !validPackDirIDRe.MatchString(targetID) || strings.HasPrefix(targetID, "_") || strings.HasPrefix(targetID, ".") {
		return model.PackManifest{}, ErrInvalidPath
	}

	rawURL := strings.TrimSpace(entry.DownloadURL)
	if rawURL == "" {
		return model.PackManifest{}, fmt.Errorf("%w: %s", ErrCatalogMissingDownload, targetID)
	}

	wantSHA := strings.ToLower(strings.TrimSpace(entry.SHA256))
	if !isValidSHA256Hex(wantSHA) {
		return model.PackManifest{}, fmt.Errorf("%w: %w (%s)", ErrInstallChecksumFailed, ErrCatalogMissingSHA256, targetID)
	}

	// Build validated HTTPS candidate list: primary downloadUrl followed by optional mirrorUrls.
	seenURL := make(map[string]bool)
	var candidateURLs []string
	addCandidate := func(u string) error {
		u = strings.TrimSpace(u)
		if u == "" || seenURL[u] {
			return nil
		}
		parsed, pErr := url.Parse(u)
		if pErr != nil || !strings.EqualFold(parsed.Scheme, "https") || parsed.Host == "" || parsed.User != nil {
			return ErrCatalogInvalidURL
		}
		seenURL[u] = true
		candidateURLs = append(candidateURLs, u)
		return nil
	}
	if err := addCandidate(rawURL); err != nil {
		return model.PackManifest{}, err
	}
	for _, m := range entry.MirrorURLs {
		if err := addCandidate(m); err != nil {
			return model.PackManifest{}, err
		}
	}
	// Optional env-configured HTTPS release mirrors (comma/whitespace-separated base URLs).
	if envMirrors := strings.TrimSpace(os.Getenv("AGY_PET_RELEASE_MIRROR")); envMirrors != "" {
		if primaryParsed, pErr := url.Parse(rawURL); pErr == nil {
			archiveName := path.Base(primaryParsed.Path)
			if archiveName != "" && archiveName != "." && archiveName != "/" {
				for _, field := range strings.FieldsFunc(envMirrors, func(r rune) bool {
					return r == ',' || r == ' ' || r == '\t' || r == '\n'
				}) {
					base := strings.TrimRight(strings.TrimSpace(field), "/")
					if base == "" {
						continue
					}
					parsedBase, bErr := url.Parse(base)
					if bErr != nil || !strings.EqualFold(parsedBase.Scheme, "https") || parsedBase.Host == "" || parsedBase.User != nil {
						continue
					}
					_ = addCandidate(base + "/" + archiveName)
				}
			}
		}
	}

	var resp *http.Response
	var lastErr error
	for _, candURL := range candidateURLs {
		req, rErr := http.NewRequestWithContext(ctx, http.MethodGet, candURL, nil)
		if rErr != nil {
			lastErr = fmt.Errorf("create download request: %w", rErr)
			continue
		}
		r, doErr := l.getHTTPClient().Do(req)
		if doErr != nil {
			lastErr = fmt.Errorf("download pack archive: %w", doErr)
			continue
		}
		// Reject any HTTP redirect downgrade away from HTTPS.
		if r.Request != nil && r.Request.URL != nil && !strings.EqualFold(r.Request.URL.Scheme, "https") {
			_ = r.Body.Close()
			return model.PackManifest{}, ErrCatalogInvalidURL
		}
		if r.StatusCode >= 200 && r.StatusCode < 300 {
			resp = r
			break
		}
		_ = r.Body.Close()
		lastErr = fmt.Errorf("download pack archive: HTTP %d", r.StatusCode)
	}
	if resp == nil {
		return model.PackManifest{}, lastErr
	}
	defer resp.Body.Close()

	if resp.ContentLength > MaxInstallArchiveBytes {
		return model.PackManifest{}, ErrInstallArchiveTooLarge
	}

	// Stream into a bounded temporary file so we enforce the 500 MiB compressed limit
	// and verify mandatory SHA-256 before touching the packs directory.
	tmpArchive, err := os.CreateTemp("", "agypet-download-*.tar.gz")
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("create temp archive: %w", err)
	}
	tmpArchivePath := tmpArchive.Name()
	defer os.Remove(tmpArchivePath)

	hasher := sha256.New()
	limited := io.LimitReader(resp.Body, MaxInstallArchiveBytes+1)
	written, copyErr := io.Copy(io.MultiWriter(tmpArchive, hasher), limited)
	closeErr := tmpArchive.Close()
	if copyErr != nil {
		return model.PackManifest{}, fmt.Errorf("read pack archive: %w", copyErr)
	}
	if closeErr != nil {
		return model.PackManifest{}, fmt.Errorf("close temp archive: %w", closeErr)
	}
	if written > MaxInstallArchiveBytes {
		return model.PackManifest{}, ErrInstallArchiveTooLarge
	}
	gotSHA := hex.EncodeToString(hasher.Sum(nil))
	if gotSHA != wantSHA {
		return model.PackManifest{}, fmt.Errorf("%w: got %s, want %s", ErrInstallChecksumFailed, gotSHA, wantSHA)
	}

	archiveFile, err := os.Open(tmpArchivePath)
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("reopen temp archive: %w", err)
	}
	defer archiveFile.Close()

	return l.installTarGzReader(archiveFile, targetID)
}

func (l *Loader) installTarGzReader(r io.Reader, targetID string) (model.PackManifest, error) {
	if !validPackDirIDRe.MatchString(targetID) || strings.HasPrefix(targetID, "_") || strings.HasPrefix(targetID, ".") {
		return model.PackManifest{}, ErrInvalidPath
	}

	installRoot := l.packsDir
	if err := os.MkdirAll(installRoot, 0o755); err != nil {
		return model.PackManifest{}, fmt.Errorf("mkdir install root: %w", err)
	}

	stageDir, err := os.MkdirTemp(installRoot, ".install-"+targetID+"-*")
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("create staging dir: %w", err)
	}
	defer func() {
		if stageDir != "" {
			_ = os.RemoveAll(stageDir)
		}
	}()

	if err := ExtractSafeTarGz(r, stageDir); err != nil {
		return model.PackManifest{}, err
	}

	// Support both flat archive root (pack.json at root, standard for pack-<id>.tar.gz)
	// and optional single top-level wrapper folder (<id>/pack.json).
	packRoot := stageDir
	if _, err := os.Stat(filepath.Join(packRoot, "pack.json")); errors.Is(err, os.ErrNotExist) {
		unwrapped, ok := detectSinglePackSubdir(stageDir, targetID)
		if !ok {
			return model.PackManifest{}, ErrPackMissingManifest
		}
		packRoot = unwrapped
	}

	manifestPath := filepath.Join(packRoot, "pack.json")
	raw, err := os.ReadFile(manifestPath)
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("read installed pack.json: %w", err)
	}
	var manifest model.PackManifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		return model.PackManifest{}, fmt.Errorf("parse installed pack.json: %w", err)
	}
	if strings.TrimSpace(manifest.ID) == "" {
		manifest.ID = targetID
		if err := writePackManifestFile(manifestPath, manifest); err != nil {
			return model.PackManifest{}, err
		}
	}

	// Validate all declared pack assets exist inside packRoot before committing.
	validateBase := filepath.Dir(packRoot)
	validateName := filepath.Base(packRoot)
	if err := l.validatePackAssetsInDir(validateBase, validateName, manifest); err != nil {
		return model.PackManifest{}, fmt.Errorf("validate installed pack assets: %w", err)
	}

	finalDir := filepath.Join(installRoot, targetID)
	if rel, err := filepath.Rel(installRoot, finalDir); err != nil || rel != targetID {
		return model.PackManifest{}, ErrInvalidPath
	}

	var backupDir string
	if _, err := os.Stat(finalDir); err == nil {
		backupDir = filepath.Join(installRoot, fmt.Sprintf(".backup-%s-%d-%d", targetID, os.Getpid(), time.Now().UnixNano()))
		_ = os.RemoveAll(backupDir)
		if err := os.Rename(finalDir, backupDir); err != nil {
			return model.PackManifest{}, fmt.Errorf("backup existing pack: %w", err)
		}
	}

	if err := os.Rename(packRoot, finalDir); err != nil {
		if backupDir != "" {
			_ = os.Rename(backupDir, finalDir)
		}
		return model.PackManifest{}, fmt.Errorf("commit installed pack: %w", err)
	}
	if packRoot == stageDir {
		stageDir = "" // moved atomically; skip deferred removal
	}
	if backupDir != "" {
		_ = os.RemoveAll(backupDir)
	}

	l.InvalidateCache()
	if loaded, ok := l.Get(targetID); ok {
		return loaded, nil
	}
	if loaded, ok := l.Get(manifest.ID); ok {
		return loaded, nil
	}
	fillPackDefaults(&manifest)
	return manifest, nil
}

func detectSinglePackSubdir(stageDir, targetID string) (string, bool) {
	if cand := filepath.Join(stageDir, targetID); fileExists(filepath.Join(cand, "pack.json")) {
		return cand, true
	}
	entries, err := os.ReadDir(stageDir)
	if err != nil {
		return "", false
	}
	var subdirs []string
	for _, e := range entries {
		name := e.Name()
		if strings.HasPrefix(name, ".") || name == "__MACOSX" {
			continue
		}
		if e.IsDir() {
			subdirs = append(subdirs, filepath.Join(stageDir, name))
		} else {
			return "", false
		}
	}
	if len(subdirs) == 1 && fileExists(filepath.Join(subdirs[0], "pack.json")) {
		return subdirs[0], true
	}
	return "", false
}

func isValidSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	_, err := hex.DecodeString(s)
	return err == nil
}

func fileExists(p string) bool {
	info, err := os.Stat(p)
	return err == nil && !info.IsDir()
}

// ExtractSafeTarGz extracts a .tar.gz stream into destDir while strictly blocking:
//   - ".." path traversal segments
//   - absolute paths (leading "/" or Windows drive prefix) and backslashes / NUL bytes
//   - symlinks (tar.TypeSymlink), hard links (tar.TypeLink), and device/FIFO nodes
//   - archives exceeding MaxInstallArchiveBytes compressed or MaxInstallUnpackedBytes unpacked
func ExtractSafeTarGz(r io.Reader, destDir string) error {
	destAbs, err := filepath.Abs(destDir)
	if err != nil {
		return fmt.Errorf("resolve dest dir: %w", err)
	}

	gzr, err := gzip.NewReader(io.LimitReader(r, MaxInstallArchiveBytes+1))
	if err != nil {
		return fmt.Errorf("open gzip stream: %w", err)
	}
	defer gzr.Close()

	tr := tar.NewReader(gzr)
	var totalBytes int64
	var fileCount int

	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return fmt.Errorf("read tar entry: %w", err)
		}

		switch hdr.Typeflag {
		case tar.TypeSymlink, tar.TypeLink:
			return fmt.Errorf("%w: symlinks and hardlinks are forbidden (%q)", ErrInstallUnsafeArchive, hdr.Name)
		case tar.TypeDir, tar.TypeReg, tar.TypeRegA:
		case tar.TypeXHeader, tar.TypeXGlobalHeader:
			continue
		default:
			return fmt.Errorf("%w: unsupported tar entry type %d (%q)", ErrInstallUnsafeArchive, hdr.Typeflag, hdr.Name)
		}

		cleanRel, skip, err := sanitizeTarEntryPath(hdr.Name)
		if err != nil {
			return err
		}
		if skip {
			continue
		}

		dst := filepath.Clean(filepath.Join(destAbs, filepath.FromSlash(cleanRel)))
		rel, err := filepath.Rel(destAbs, dst)
		if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) || filepath.IsAbs(rel) {
			return fmt.Errorf("%w: path escapes target directory (%q)", ErrInstallUnsafeArchive, hdr.Name)
		}

		if hdr.Typeflag == tar.TypeDir {
			if err := os.MkdirAll(dst, 0o755); err != nil {
				return fmt.Errorf("mkdir %q: %w", cleanRel, err)
			}
			continue
		}

		ext := strings.ToLower(filepath.Ext(cleanRel))
		if !allowedPackFileExts[ext] {
			continue
		}

		fileCount++
		if fileCount > maxInstallFiles {
			return fmt.Errorf("%w: archive contains more than %d files", ErrInstallUnsafeArchive, maxInstallFiles)
		}
		if hdr.Size < 0 || hdr.Size > MaxInstallUnpackedBytes {
			return ErrInstallArchiveTooLarge
		}

		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return fmt.Errorf("mkdir parent for %q: %w", cleanRel, err)
		}
		out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
		if err != nil {
			return fmt.Errorf("create file %q: %w", cleanRel, err)
		}
		remaining := MaxInstallUnpackedBytes - totalBytes + 1
		n, copyErr := io.Copy(out, io.LimitReader(tr, remaining))
		closeErr := out.Close()
		if copyErr != nil {
			return fmt.Errorf("extract file %q: %w", cleanRel, copyErr)
		}
		if closeErr != nil {
			return fmt.Errorf("close file %q: %w", cleanRel, closeErr)
		}
		totalBytes += n
		if totalBytes > MaxInstallUnpackedBytes {
			return ErrInstallArchiveTooLarge
		}
	}
	return nil
}

func sanitizeTarEntryPath(raw string) (cleanRel string, skip bool, err error) {
	if raw == "" {
		return "", true, nil
	}
	if strings.ContainsRune(raw, 0) || strings.ContainsRune(raw, '\\') {
		return "", false, fmt.Errorf("%w: invalid characters in %q", ErrInstallUnsafeArchive, raw)
	}
	if strings.HasPrefix(raw, "/") {
		return "", false, fmt.Errorf("%w: absolute path %q", ErrInstallUnsafeArchive, raw)
	}
	// Reject Windows drive-letter style paths (e.g. C:/foo).
	if len(raw) >= 2 && raw[1] == ':' && ((raw[0] >= 'a' && raw[0] <= 'z') || (raw[0] >= 'A' && raw[0] <= 'Z')) {
		return "", false, fmt.Errorf("%w: drive-prefixed path %q", ErrInstallUnsafeArchive, raw)
	}
	for _, seg := range strings.Split(raw, "/") {
		if seg == ".." {
			return "", false, fmt.Errorf("%w: path traversal in %q", ErrInstallUnsafeArchive, raw)
		}
	}

	trimmed := raw
	for strings.HasPrefix(trimmed, "./") {
		trimmed = strings.TrimPrefix(trimmed, "./")
	}
	trimmed = strings.TrimSuffix(trimmed, "/")
	if trimmed == "" || trimmed == "." {
		return "", true, nil
	}
	if trimmed == "__MACOSX" || strings.HasPrefix(trimmed, "__MACOSX/") || strings.Contains(trimmed, "/__MACOSX/") {
		return "", true, nil
	}
	base := filepath.Base(trimmed)
	if base == ".DS_Store" || strings.HasPrefix(base, "._") {
		return "", true, nil
	}
	return trimmed, false, nil
}
