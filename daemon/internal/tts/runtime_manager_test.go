package tts

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func createVoiceEngineSource(t *testing.T, dir, pyproject, uvLock string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "server.py"), []byte("# voice-engine server\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if pyproject == "" {
		pyproject = "[project]\nname = \"agy-pet-voice-engine\"\nversion = \"0.1.0\"\n"
	}
	if err := os.WriteFile(filepath.Join(dir, "pyproject.toml"), []byte(pyproject), 0o644); err != nil {
		t.Fatal(err)
	}
	if uvLock != "" {
		if err := os.WriteFile(filepath.Join(dir, "uv.lock"), []byte(uvLock), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}

func makeTarGzArchive(t *testing.T, files map[string]string) []byte {
	t.Helper()
	var buf bytes.Buffer
	gzw := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gzw)
	for name, content := range files {
		hdr := &tar.Header{
			Name:     name,
			Mode:     0o755,
			Size:     int64(len(content)),
			Typeflag: tar.TypeReg,
		}
		if err := tw.WriteHeader(hdr); err != nil {
			t.Fatal(err)
		}
		if _, err := tw.Write([]byte(content)); err != nil {
			t.Fatal(err)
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

func makeZipArchive(t *testing.T, files map[string]string) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	for name, content := range files {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write([]byte(content)); err != nil {
			t.Fatal(err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func envValue(env []string, key string) string {
	prefix := key + "="
	for _, kv := range env {
		if strings.HasPrefix(kv, prefix) {
			return strings.TrimPrefix(kv, prefix)
		}
	}
	return ""
}

func TestAppDataDirResolution(t *testing.T) {
	home := func() (string, error) { return "/Users/tester", nil }
	noEnv := func(string) string { return "" }

	t.Run("override via AGY_PET_DATA_DIR", func(t *testing.T) {
		got := appDataDirFor("darwin", func(k string) string {
			if k == "AGY_PET_DATA_DIR" {
				return " /tmp/custom-agy-data/ "
			}
			return ""
		}, home)
		if got != filepath.Clean("/tmp/custom-agy-data") {
			t.Fatalf("unexpected override data dir: %q", got)
		}
	})

	t.Run("macOS default", func(t *testing.T) {
		got := appDataDirFor("darwin", noEnv, home)
		want := filepath.Join("/Users/tester", "Library", "Application Support", "AgyPet")
		if got != want {
			t.Fatalf("got %q, want %q", got, want)
		}
	})

	t.Run("Windows LOCALAPPDATA", func(t *testing.T) {
		got := appDataDirFor("windows", func(k string) string {
			if k == "LOCALAPPDATA" {
				return `C:\Users\tester\AppData\Local`
			}
			return ""
		}, home)
		want := filepath.Join(`C:\Users\tester\AppData\Local`, "AgyPet", "data")
		if got != want {
			t.Fatalf("got %q, want %q", got, want)
		}
	})

	t.Run("Linux default", func(t *testing.T) {
		got := appDataDirFor("linux", noEnv, home)
		want := filepath.Join("/Users/tester", ".local", "share", "agy-pet")
		if got != want {
			t.Fatalf("got %q, want %q", got, want)
		}
	})
}

func TestPlatformBackendMapping(t *testing.T) {
	if got := platformBackendFor("darwin", "arm64"); got != RuntimeBackendMLX {
		t.Fatalf("darwin/arm64 = %q, want mlx", got)
	}
	for _, tc := range [][2]string{
		{"darwin", "amd64"},
		{"windows", "amd64"},
		{"windows", "arm64"},
		{"linux", "amd64"},
		{"linux", "arm64"},
	} {
		if got := platformBackendFor(tc[0], tc[1]); got != RuntimeBackendONNX {
			t.Fatalf("%s/%s = %q, want onnx", tc[0], tc[1], got)
		}
	}
}

func TestResolveVoiceEngineSourceDirPriority(t *testing.T) {
	tmp := t.TempDir()
	macExe := filepath.Join(tmp, "AgyPet.app", "Contents", "Helpers", "agy-petd")
	macRes := filepath.Join(tmp, "AgyPet.app", "Contents", "Resources", "voice-engine")
	winExe := filepath.Join(tmp, "win", "bin", "agy-petd.exe")
	winRes := filepath.Join(tmp, "win", "resources", "voice-engine")
	repoRoot := filepath.Join(tmp, "repo")
	repoVE := filepath.Join(repoRoot, "voice-engine")
	cwdDir := filepath.Join(tmp, "cwd")
	cwdVE := filepath.Join(cwdDir, "voice-engine")

	createVoiceEngineSource(t, repoVE, "", "")
	createVoiceEngineSource(t, cwdVE, "", "")

	// Repo root beats cwd when no bundled dir exists.
	if got := resolveVoiceEngineSourceDir(macExe, repoRoot, cwdDir); got != repoVE {
		t.Fatalf("expected repo voice-engine %q, got %q", repoVE, got)
	}
	// Cwd works when repoRoot has no voice-engine.
	if got := resolveVoiceEngineSourceDir(macExe, filepath.Join(tmp, "empty-repo"), cwdDir); got != cwdVE {
		t.Fatalf("expected cwd voice-engine %q, got %q", cwdVE, got)
	}
	// macOS bundle ../Resources/voice-engine wins over repoRoot.
	createVoiceEngineSource(t, macRes, "", "")
	if got := resolveVoiceEngineSourceDir(macExe, repoRoot, cwdDir); got != macRes {
		t.Fatalf("expected macOS bundle voice-engine %q, got %q", macRes, got)
	}
	// Windows bundle ../resources/voice-engine wins over repoRoot.
	createVoiceEngineSource(t, winRes, "", "")
	gotWin := resolveVoiceEngineSourceDir(winExe, repoRoot, cwdDir)
	gotInfo, gErr := os.Stat(gotWin)
	wantInfo, wErr := os.Stat(winRes)
	if gErr != nil || wErr != nil || !os.SameFile(gotInfo, wantInfo) {
		t.Fatalf("expected Windows bundle voice-engine %q, got %q", winRes, gotWin)
	}
}

func TestStatusJSONContractAndDevVenvDetection(t *testing.T) {
	dataDir := t.TempDir()
	repoRoot := t.TempDir()
	veDir := filepath.Join(repoRoot, "voice-engine")
	createVoiceEngineSource(t, veDir, "", "")

	rm := NewRuntimeManager(RuntimeManagerOptions{
		DataDir:        dataDir,
		RepoRoot:       repoRoot,
		ExecutablePath: filepath.Join(t.TempDir(), "agy-petd"),
	})

	// Initially idle.
	st := rm.Status()
	if st.Installed || st.Ready || st.State != RuntimeStateIdle || st.UsingDevVenv {
		t.Fatalf("expected idle status initially, got %+v", st)
	}
	raw, err := json.Marshal(st)
	if err != nil {
		t.Fatal(err)
	}
	var fields map[string]any
	if err := json.Unmarshal(raw, &fields); err != nil {
		t.Fatal(err)
	}
	for _, key := range []string{
		"installed", "ready", "state", "step", "progress", "message", "error",
		"platformBackend", "dataDir", "venvPath", "modelsDir", "diskUsageMB", "usingDevVenv",
	} {
		if _, ok := fields[key]; !ok {
			t.Fatalf("missing required JSON field %q in %s", key, string(raw))
		}
	}

	// Create dev voice-engine/.venv -> Status should immediately detect Ready with usingDevVenv=true.
	devPy := venvPythonPath(filepath.Join(veDir, ".venv"), runtime.GOOS)
	if err := os.MkdirAll(filepath.Dir(devPy), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(devPy, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	st = rm.Status()
	if !st.Installed || !st.Ready || st.State != RuntimeStateReady || !st.UsingDevVenv {
		t.Fatalf("expected dev venv ready status, got %+v", st)
	}
	if st.VenvPath != filepath.Join(veDir, ".venv") {
		t.Fatalf("expected dev venv path, got %q", st.VenvPath)
	}

	// Create managed venv -> Managed venv takes precedence over dev venv.
	managedPy := rm.ManagedPythonPath()
	if err := os.MkdirAll(filepath.Dir(managedPy), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(managedPy, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	st = rm.Status()
	if !st.Installed || !st.Ready || st.State != RuntimeStateReady || st.UsingDevVenv {
		t.Fatalf("expected managed venv ready status (usingDevVenv=false), got %+v", st)
	}
	if st.VenvPath != rm.VenvDir() {
		t.Fatalf("expected managed venv path %q, got %q", rm.VenvDir(), st.VenvPath)
	}
}

func TestSetupPipelineAndLockHashSkipLogic(t *testing.T) {
	dataDir := t.TempDir()
	repoRoot := t.TempDir()
	veDir := filepath.Join(repoRoot, "voice-engine")
	createVoiceEngineSource(t, veDir, "[project]\nname = \"ve\"\nversion = \"1.0\"\n", "version = 1\n")
	// Add optional model download helper to test step "models" invocation + HF_ENDPOINT.
	if err := os.WriteFile(filepath.Join(veDir, "download_models.py"), []byte("# mock downloader\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	archiveName, binName, isZip, err := uvArchiveAsset(runtime.GOOS, runtime.GOARCH)
	if err != nil {
		t.Skipf("unsupported test platform: %v", err)
	}
	var archiveBytes []byte
	if isZip {
		archiveBytes = makeZipArchive(t, map[string]string{
			"../evil.txt":           "nope",
			"uv-pkg/README.md":      "ignore",
			"uv-pkg/" + binName:     "#!/bin/sh\necho uv-stub\n",
		})
	} else {
		archiveBytes = makeTarGzArchive(t, map[string]string{
			"../evil.txt":           "nope",
			"uv-pkg/README.md":      "ignore",
			"uv-pkg/" + binName:     "#!/bin/sh\necho uv-stub\n",
		})
	}

	archiveSum := sha256.Sum256(archiveBytes)
	archiveSHA256 := hex.EncodeToString(archiveSum[:])

	var uvDownloadHits atomic.Int32
	httpClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			switch {
			case strings.HasSuffix(req.URL.Path, "/"+archiveName+".sha256"):
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString(archiveSHA256 + "  " + archiveName + "\n")
			case strings.HasSuffix(req.URL.Path, "/"+archiveName):
				uvDownloadHits.Add(1)
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.Write(archiveBytes)
			default:
				rec.WriteHeader(http.StatusNotFound)
			}
			return rec.Result(), nil
		}),
	}

	var mu sync.Mutex
	var syncCalls int
	var lastSyncArgs []string
	var lastModelEnv []string
	var rm *RuntimeManager

	runner := func(ctx context.Context, dir string, env []string, name string, args ...string) ([]byte, error) {
		mu.Lock()
		defer mu.Unlock()
		if len(args) >= 1 && args[0] == "sync" {
			syncCalls++
			lastSyncArgs = append([]string(nil), args...)
			if envValue(env, "UV_PROJECT_ENVIRONMENT") != rm.VenvDir() {
				return nil, errors.New("missing UV_PROJECT_ENVIRONMENT")
			}
			if envValue(env, "UV_PYTHON_INSTALL_DIR") != rm.PythonInstallDir() {
				return nil, errors.New("missing UV_PYTHON_INSTALL_DIR")
			}
			// Simulate uv creating the venv python binary.
			pyPath := rm.ManagedPythonPath()
			if err := os.MkdirAll(filepath.Dir(pyPath), 0o755); err != nil {
				return nil, err
			}
			if err := os.WriteFile(pyPath, []byte("#!/bin/sh\n"), 0o755); err != nil {
				return nil, err
			}
			return []byte("synced"), nil
		}
		if len(args) >= 1 && strings.HasSuffix(args[0], "download_models.py") {
			lastModelEnv = append([]string(nil), env...)
			return []byte("models downloaded"), nil
		}
		return []byte("ok"), nil
	}

	rm = NewRuntimeManager(RuntimeManagerOptions{
		DataDir:        dataDir,
		RepoRoot:       repoRoot,
		ExecutablePath: filepath.Join(t.TempDir(), "agy-petd"),
		HTTPClient:     httpClient,
		UVDownloadBase: "http://mock-uv.local/download",
		CommandRunner:  runner,
	})

	var progressSteps []string
	err = rm.Setup(context.Background(), SetupOptions{
		DownloadModels: true,
		Mirror:         "china",
	}, func(st VoiceRuntimeStatus) {
		progressSteps = append(progressSteps, st.Step)
	})
	if err != nil {
		t.Fatalf("Setup failed: %v", err)
	}

	if uvDownloadHits.Load() != 1 {
		t.Fatalf("expected 1 uv download hit, got %d", uvDownloadHits.Load())
	}
	if !fileExistsRegular(rm.UVBinPath()) {
		t.Fatalf("expected extracted uv binary at %s", rm.UVBinPath())
	}
	// Ensure path-traversal entry was NOT written.
	if _, err := os.Stat(filepath.Join(dataDir, "evil.txt")); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("tar/zip traversal file should not have been extracted")
	}
	if syncCalls != 1 {
		t.Fatalf("expected 1 uv sync call, got %d", syncCalls)
	}
	if !slices.Contains(lastSyncArgs, "--frozen") {
		t.Fatalf("expected --frozen when uv.lock exists, got %v", lastSyncArgs)
	}
	if PlatformBackend() == RuntimeBackendMLX && !slices.Contains(lastSyncArgs, "mlx") {
		t.Fatalf("expected --extra mlx on darwin/arm64, got %v", lastSyncArgs)
	}
	if envValue(lastModelEnv, "AGY_PET_MODELS_DIR") != rm.ModelsDir() {
		t.Fatalf("expected AGY_PET_MODELS_DIR=%q, got %q", rm.ModelsDir(), envValue(lastModelEnv, "AGY_PET_MODELS_DIR"))
	}
	if envValue(lastModelEnv, "HF_ENDPOINT") != defaultChinaHFMirror {
		t.Fatalf("expected HF_ENDPOINT=%q for china mirror, got %q", defaultChinaHFMirror, envValue(lastModelEnv, "HF_ENDPOINT"))
	}
	for _, wantStep := range []string{"uv", "python", "venv", "models", "verify"} {
		if !slices.Contains(progressSteps, wantStep) {
			t.Fatalf("missing expected progress step %q in %v", wantStep, progressSteps)
		}
	}
	if !fileExistsRegular(rm.LockHashPath()) {
		t.Fatalf("expected .lock-hash at %s", rm.LockHashPath())
	}
	st := rm.Status()
	if !st.Installed || !st.Ready || st.State != RuntimeStateReady || st.Progress != 100 {
		t.Fatalf("expected ready status after setup, got %+v", st)
	}

	// Second Setup with unchanged pyproject.toml + uv.lock MUST skip uv sync (and skip re-downloading uv).
	if err := rm.Setup(context.Background(), SetupOptions{DownloadModels: false}, nil); err != nil {
		t.Fatalf("second Setup failed: %v", err)
	}
	if uvDownloadHits.Load() != 1 {
		t.Fatalf("expected cached uv binary to be reused, downloads=%d", uvDownloadHits.Load())
	}
	if syncCalls != 1 {
		t.Fatalf("expected lock-hash match to skip uv sync, syncCalls=%d", syncCalls)
	}

	// Mutating pyproject.toml invalidates lock hash -> uv sync runs again.
	if err := os.WriteFile(filepath.Join(veDir, "pyproject.toml"), []byte("[project]\nname = \"ve\"\nversion = \"2.0\"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := rm.Setup(context.Background(), SetupOptions{DownloadModels: false}, nil); err != nil {
		t.Fatalf("third Setup failed: %v", err)
	}
	if syncCalls != 2 {
		t.Fatalf("expected pyproject change to re-run uv sync, syncCalls=%d", syncCalls)
	}
}

func TestConcurrentSetupProtection(t *testing.T) {
	dataDir := t.TempDir()
	repoRoot := t.TempDir()
	veDir := filepath.Join(repoRoot, "voice-engine")
	createVoiceEngineSource(t, veDir, "", "")

	// Pre-place uv binary so setup hits command runner immediately.
	rm := NewRuntimeManager(RuntimeManagerOptions{
		DataDir:        dataDir,
		RepoRoot:       repoRoot,
		ExecutablePath: filepath.Join(t.TempDir(), "agy-petd"),
	})
	if err := os.MkdirAll(filepath.Dir(rm.UVBinPath()), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(rm.UVBinPath(), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	started := make(chan struct{})
	release := make(chan struct{})
	var releaseOnce sync.Once

	rm.cmdRunner = func(ctx context.Context, dir string, env []string, name string, args ...string) ([]byte, error) {
		if len(args) >= 1 && args[0] == "python" {
			releaseOnce.Do(func() { close(started) })
			<-release
		}
		if len(args) >= 1 && args[0] == "sync" {
			pyPath := rm.ManagedPythonPath()
			_ = os.MkdirAll(filepath.Dir(pyPath), 0o755)
			_ = os.WriteFile(pyPath, []byte("#!/bin/sh\n"), 0o755)
		}
		return []byte("ok"), nil
	}

	errCh := make(chan error, 1)
	go func() {
		errCh <- rm.Setup(context.Background(), SetupOptions{}, nil)
	}()

	select {
	case <-started:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for first setup to start")
	}

	// Concurrent Setup must be rejected immediately with ErrSetupInProgress.
	if err := rm.Setup(context.Background(), SetupOptions{}, nil); !errors.Is(err, ErrSetupInProgress) {
		t.Fatalf("expected ErrSetupInProgress on concurrent Setup, got %v", err)
	}
	// Concurrent Uninstall while setup is active must also be rejected.
	if err := rm.Uninstall(context.Background(), UninstallOptions{}); !errors.Is(err, ErrSetupInProgress) {
		t.Fatalf("expected ErrSetupInProgress on Uninstall during Setup, got %v", err)
	}

	close(release)
	if err := <-errCh; err != nil {
		t.Fatalf("first Setup failed: %v", err)
	}
}

func TestSafeUninstallScopeBoundary(t *testing.T) {
	parent := t.TempDir()
	dataDir := filepath.Join(parent, "data")
	outside := filepath.Join(parent, "outside-secret")
	if err := os.MkdirAll(filepath.Join(dataDir, "runtime", "venv"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "models"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(outside, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(dataDir, "models", "model.onnx"), []byte("weights"), 0o644)
	_ = os.WriteFile(filepath.Join(outside, "keep.txt"), []byte("precious"), 0o644)

	// Boundary checks on safeRemoveUnder:
	badTargets := []string{
		"",
		dataDir,                                 // baseDir itself
		filepath.Join(dataDir, "..", "outside-secret"), // traversal outside baseDir
		outside,                                 // sibling directory
		string(filepath.Separator),              // filesystem root
	}
	for _, target := range badTargets {
		if err := safeRemoveUnder(dataDir, target); !errors.Is(err, ErrUnsafeUninstallPath) {
			t.Fatalf("expected ErrUnsafeUninstallPath for target %q, got %v", target, err)
		}
	}
	// Symlink escape check.
	linkPath := filepath.Join(dataDir, "evil-link")
	if err := os.Symlink(outside, linkPath); err == nil {
		if err := safeRemoveUnder(dataDir, linkPath); !errors.Is(err, ErrUnsafeUninstallPath) {
			t.Fatalf("expected ErrUnsafeUninstallPath for symlink target, got %v", err)
		}
		_ = os.Remove(linkPath)
	}
	// Outside file must remain untouched.
	if !fileExistsRegular(filepath.Join(outside, "keep.txt")) {
		t.Fatal("outside directory was unexpectedly modified")
	}

	// Uninstall with RemoveModels=false removes runtime/ but preserves models/.
	rm := NewRuntimeManager(RuntimeManagerOptions{
		DataDir:        dataDir,
		ExecutablePath: filepath.Join(t.TempDir(), "agy-petd"),
	})
	if err := rm.Uninstall(context.Background(), UninstallOptions{RemoveModels: false}); err != nil {
		t.Fatalf("Uninstall(RemoveModels=false) failed: %v", err)
	}
	if _, err := os.Stat(rm.RuntimeDir()); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected runtime dir to be removed, stat err=%v", err)
	}
	if !fileExistsRegular(filepath.Join(rm.ModelsDir(), "model.onnx")) {
		t.Fatal("expected models dir to be preserved when RemoveModels=false")
	}

	// Uninstall with RemoveModels=true removes models/ as well.
	if err := rm.Uninstall(context.Background(), UninstallOptions{RemoveModels: true}); err != nil {
		t.Fatalf("Uninstall(RemoveModels=true) failed: %v", err)
	}
	if _, err := os.Stat(rm.ModelsDir()); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("expected models dir to be removed when RemoveModels=true, stat err=%v", err)
	}
}

func TestManagerPrefersManagedPythonAndSetsModelsEnv(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell stub test is unix-only")
	}
	dataDir := t.TempDir()
	repoRoot := t.TempDir()
	veDir := filepath.Join(repoRoot, "voice-engine")
	createVoiceEngineSource(t, veDir, "", "")

	rm := NewRuntimeManager(RuntimeManagerOptions{
		DataDir:        dataDir,
		RepoRoot:       repoRoot,
		ExecutablePath: filepath.Join(t.TempDir(), "agy-petd"),
	})

	markerFile := filepath.Join(t.TempDir(), "spawned-env.txt")
	// Create both dev venv and managed venv; managed venv must win and receive AGY_PET_MODELS_DIR.
	devPy := venvPythonPath(filepath.Join(veDir, ".venv"), runtime.GOOS)
	_ = os.MkdirAll(filepath.Dir(devPy), 0o755)
	_ = os.WriteFile(devPy, []byte("#!/bin/sh\necho dev > "+markerFile+"\nsleep 5\n"), 0o755)

	managedPy := rm.ManagedPythonPath()
	_ = os.MkdirAll(filepath.Dir(managedPy), 0o755)
	_ = os.WriteFile(managedPy, []byte("#!/bin/sh\necho managed:$AGY_PET_MODELS_DIR:$AGY_PET_VOICE_DATA_DIR > "+markerFile+"\nsleep 5\n"), 0o755)

	var healthy atomic.Bool
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/health":
			if healthy.Load() {
				w.WriteHeader(http.StatusOK)
				return
			}
			http.Error(w, "starting", http.StatusServiceUnavailable)
		case "/shutdown":
			w.WriteHeader(http.StatusOK)
		default:
			http.NotFound(w, r)
		}
	})
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			handler.ServeHTTP(rec, req)
			return rec.Result(), nil
		}),
	}

	mgr := NewManager(Options{
		BaseURL:      "http://mock-managed.local",
		RepoRoot:     repoRoot,
		Runtime:      rm,
		HTTPClient:   client,
		StartTimeout: 2 * time.Second,
	})
	defer mgr.Close()

	go func() {
		time.Sleep(80 * time.Millisecond)
		healthy.Store(true)
	}()

	if err := mgr.Warmup(context.Background()); err != nil {
		t.Fatalf("Warmup failed: %v", err)
	}

	deadline := time.Now().Add(time.Second)
	var content string
	for time.Now().Before(deadline) {
		if b, err := os.ReadFile(markerFile); err == nil && len(bytes.TrimSpace(b)) > 0 {
			content = strings.TrimSpace(string(b))
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	want := "managed:" + rm.ModelsDir() + ":" + rm.VoiceDataDir()
	if content != want {
		t.Fatalf("expected managed python with env %q, got %q", want, content)
	}
}

func TestDownloadUVPinnedVersionHTTPSRedirectAndSHA256Verification(t *testing.T) {
	if strings.Contains(defaultUVDownloadBase, "/latest/") || !strings.Contains(defaultUVDownloadBase, pinnedUVVersion) {
		t.Fatalf("defaultUVDownloadBase must pin a specific uv release version, got %q", defaultUVDownloadBase)
	}
	archiveName, binName, isZip, err := uvArchiveAsset(runtime.GOOS, runtime.GOARCH)
	if err != nil {
		t.Skipf("unsupported test platform: %v", err)
	}
	var archiveBytes []byte
	if isZip {
		archiveBytes = makeZipArchive(t, map[string]string{"uv-pkg/" + binName: "#!/bin/sh\necho ok\n"})
	} else {
		archiveBytes = makeTarGzArchive(t, map[string]string{"uv-pkg/" + binName: "#!/bin/sh\necho ok\n"})
	}

	// 1. Corrupted SHA-256 mismatch must fail cleanly.
	badClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			if strings.HasSuffix(req.URL.Path, ".sha256") {
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.WriteString(strings.Repeat("a", 64) + "  " + archiveName + "\n")
			} else {
				rec.WriteHeader(http.StatusOK)
				_, _ = rec.Write(archiveBytes)
			}
			return rec.Result(), nil
		}),
	}
	rmBad := NewRuntimeManager(RuntimeManagerOptions{
		DataDir:        t.TempDir(),
		HTTPClient:     badClient,
		UVDownloadBase: "https://github.com/astral-sh/uv/releases/download/" + pinnedUVVersion,
	})
	if err := rmBad.downloadAndExtractUV(context.Background(), rmBad.uvDownloadBase+"/"+archiveName, rmBad.UVBinPath(), binName, isZip); err == nil || !strings.Contains(err.Error(), "sha256 mismatch") {
		t.Fatalf("expected sha256 mismatch error, got %v", err)
	}

	// 2. HTTPS -> HTTP downgrade redirect must be rejected.
	downgradeClient := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			rec := httptest.NewRecorder()
			rec.Header().Set("Location", "http://github.com/evil")
			rec.WriteHeader(http.StatusFound)
			return rec.Result(), nil
		}),
	}
	rmDown := NewRuntimeManager(RuntimeManagerOptions{
		DataDir:        t.TempDir(),
		HTTPClient:     downgradeClient,
		UVDownloadBase: "https://github.com/astral-sh/uv/releases/download/" + pinnedUVVersion,
	})
	if err := rmDown.downloadAndExtractUV(context.Background(), rmDown.uvDownloadBase+"/"+archiveName, rmDown.UVBinPath(), binName, isZip); err == nil || !strings.Contains(err.Error(), "non-HTTPS redirect") {
		t.Fatalf("expected non-HTTPS redirect rejection, got %v", err)
	}

	// 3. Untrusted redirect host must be rejected, while trusted GitHub CDN host is allowed.
	if isAllowedUVRedirectHost("github.com", "evil.example.com") {
		t.Fatal("expected evil.example.com redirect host to be rejected")
	}
	if !isAllowedUVRedirectHost("github.com", "objects.githubusercontent.com") {
		t.Fatal("expected objects.githubusercontent.com redirect host to be allowed")
	}
}

func TestEnsureUVMirrorFallback(t *testing.T) {
	archiveName, binName, isZip, err := uvArchiveAsset(runtime.GOOS, runtime.GOARCH)
	if err != nil {
		t.Skipf("unsupported platform: %v", err)
	}
	payload := []byte("#!/bin/sh\necho uv-mirror-ok\n")
	var archiveBytes []byte
	if isZip {
		var buf bytes.Buffer
		zw := zip.NewWriter(&buf)
		fw, _ := zw.Create("uv-pkg/" + binName)
		_, _ = fw.Write(payload)
		_ = zw.Close()
		archiveBytes = buf.Bytes()
	} else {
		var buf bytes.Buffer
		gzw := gzip.NewWriter(&buf)
		tw := tar.NewWriter(gzw)
		_ = tw.WriteHeader(&tar.Header{Name: "uv-pkg/" + binName, Mode: 0o755, Size: int64(len(payload))})
		_, _ = tw.Write(payload)
		_ = tw.Close()
		_ = gzw.Close()
		archiveBytes = buf.Bytes()
	}
	sum := sha256.Sum256(archiveBytes)
	digest := hex.EncodeToString(sum[:])

	var seen []string
	client := &http.Client{
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			seen = append(seen, req.URL.String())
			rec := httptest.NewRecorder()
			if strings.HasPrefix(req.URL.Path, "/primary/") {
				rec.WriteHeader(http.StatusForbidden)
				return rec.Result(), nil
			}
			if strings.HasPrefix(req.URL.Path, "/mirror/") {
				if strings.HasSuffix(req.URL.Path, ".sha256") {
					rec.WriteHeader(http.StatusOK)
					_, _ = rec.WriteString(digest + "  " + archiveName + "\n")
					return rec.Result(), nil
				}
				if strings.HasSuffix(req.URL.Path, archiveName) {
					rec.WriteHeader(http.StatusOK)
					_, _ = rec.Write(archiveBytes)
					return rec.Result(), nil
				}
			}
			rec.WriteHeader(http.StatusNotFound)
			return rec.Result(), nil
		}),
	}

	rm := NewRuntimeManager(RuntimeManagerOptions{
		DataDir:           t.TempDir(),
		HTTPClient:        client,
		UVDownloadBase:    "https://example.test/primary",
		UVDownloadMirrors: []string{"https://example.test/mirror"},
		LookPath:          func(string) (string, error) { return "", errors.New("not found") },
	})
	got, err := rm.ensureUV(context.Background())
	if err != nil {
		t.Fatalf("ensureUV mirror fallback failed: %v (seen=%v)", err, seen)
	}
	if !fileExistsRegular(got) {
		t.Fatalf("expected downloaded uv binary at %s", got)
	}
	var hitPrimary, hitMirror bool
	for _, u := range seen {
		if strings.Contains(u, "/primary/") {
			hitPrimary = true
		}
		if strings.Contains(u, "/mirror/") {
			hitMirror = true
		}
	}
	if !hitPrimary || !hitMirror {
		t.Fatalf("expected both primary and mirror requests, got %v", seen)
	}
}
