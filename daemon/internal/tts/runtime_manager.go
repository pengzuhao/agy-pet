package tts

import (
	"archive/tar"
	"archive/zip"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
)

const (
	RuntimeStateIdle       = "idle"
	RuntimeStateInstalling = "installing"
	RuntimeStateReady      = "ready"
	RuntimeStateError      = "error"

	RuntimeBackendMLX  = "mlx"
	RuntimeBackendONNX = "onnx"

	managedPythonVersion  = "3.12"
	pinnedUVVersion       = "0.7.12"
	defaultUVDownloadBase = "https://github.com/astral-sh/uv/releases/download/" + pinnedUVVersion
	defaultChinaHFMirror  = "https://hf-mirror.com"
	defaultChinaPyPIIndex = "https://pypi.tuna.tsinghua.edu.cn/simple"

	maxUVArchiveBytes  = 256 << 20 // 256 MiB safety cap
	maxUVChecksumBytes = 4096
	diskUsageCacheTTL  = 5 * time.Minute
)

var (
	// ErrSetupInProgress is returned when Setup/Uninstall is called while another setup is active.
	ErrSetupInProgress = errors.New("voice runtime setup already in progress")
	// ErrUnsafeUninstallPath is returned when an uninstall target escapes the managed DataDir boundary.
	ErrUnsafeUninstallPath = errors.New("unsafe uninstall target outside managed data directory")
	// ErrVoiceEngineSourceNotFound is returned when voice-engine source files cannot be located.
	ErrVoiceEngineSourceNotFound = errors.New("voice-engine source directory not found")
)

// VoiceRuntimeStatus matches the HTTP/SSE JSON contract for managed voice runtime state.
type VoiceRuntimeStatus struct {
	Installed         bool   `json:"installed"`
	Ready             bool   `json:"ready"`
	State             string `json:"state"` // "idle" | "installing" | "ready" | "error"
	Step              string `json:"step"`
	Progress          int    `json:"progress"`
	Message           string `json:"message"`
	Error             string `json:"error"`
	PlatformBackend   string `json:"platformBackend"` // "mlx" on darwin/arm64, "onnx" elsewhere
	DataDir           string `json:"dataDir"`
	VenvPath          string `json:"venvPath"`
	ModelsDir         string `json:"modelsDir"`
	DiskUsageMB       int64  `json:"diskUsageMB"`
	ModelsDiskUsageMB int64  `json:"modelsDiskUsageMB"`
	UsingDevVenv      bool   `json:"usingDevVenv"`
	ProcessStatus     string  `json:"processStatus,omitempty"` // "running" | "starting" | "sleeping"
	ProcessPID        int     `json:"processPid,omitempty"`
	ProcessMemMB      int64   `json:"processMemMB,omitempty"`
	ProcessRSSMB      float64 `json:"processRssMb,omitempty"`
	MetalActiveMB     float64 `json:"metalActiveMb,omitempty"`
	MetalPeakMB       float64 `json:"metalPeakMb,omitempty"`
	MetalCacheMB      float64 `json:"metalCacheMb,omitempty"`
}

// SetupOptions controls RuntimeManager.Setup behavior.
type SetupOptions struct {
	DownloadModels bool   `json:"downloadModels"`
	Mirror         string `json:"mirror"` // "auto" | "china" | "official"
	Force          bool   `json:"force,omitempty"`
}

// UninstallOptions controls RuntimeManager.Uninstall behavior.
type UninstallOptions struct {
	RemoveModels bool `json:"removeModels"`
	KeepRuntime  bool `json:"keepRuntime,omitempty"`
}

// CommandRunnerFunc executes external commands (injectable for deterministic testing).
type CommandRunnerFunc func(ctx context.Context, dir string, env []string, name string, args ...string) ([]byte, error)

// RuntimeManagerOptions configures a RuntimeManager instance.
type RuntimeManagerOptions struct {
	DataDir           string
	RepoRoot          string
	ExecutablePath    string
	HTTPClient        *http.Client
	UVDownloadBase    string
	UVDownloadMirrors []string
	ExpectedUVSHA256  string
	CommandRunner     CommandRunnerFunc
	LookPath          func(file string) (string, error)
	MirrorProber      func(ctx context.Context) string
}

// RuntimeManager manages an isolated uv + Python 3.12 + venv + models runtime under AppDataDir().
type RuntimeManager struct {
	mu                sync.Mutex
	dataDir           string
	repoRoot          string
	executablePath    string
	httpClient        *http.Client
	uvDownloadBase    string
	uvDownloadMirrors []string
	expectedUVSHA256  string
	cmdRunner        CommandRunnerFunc
	lookPath         func(file string) (string, error)
	mirrorProber     func(ctx context.Context) string

	installing bool
	state      string
	step       string
	progress   int
	message    string
	lastErr    string

	diskUsageMB         int64
	modelsDiskUsageMB   int64
	diskUsageTime       time.Time
	diskUsageRefreshing bool
}

// NewRuntimeManager creates a RuntimeManager for the isolated voice-engine Python runtime.
func NewRuntimeManager(opts RuntimeManagerOptions) *RuntimeManager {
	dataDir := strings.TrimSpace(opts.DataDir)
	if dataDir == "" {
		dataDir = AppDataDir()
	} else {
		dataDir = filepath.Clean(dataDir)
	}
	client := opts.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 2 * time.Minute}
	}
	uvBase := strings.TrimRight(strings.TrimSpace(opts.UVDownloadBase), "/")
	if uvBase == "" {
		uvBase = defaultUVDownloadBase
	}
	cmdRunner := opts.CommandRunner
	if cmdRunner == nil {
		cmdRunner = defaultCommandRunner
	}
	lookPath := opts.LookPath
	if lookPath == nil {
		lookPath = exec.LookPath
	}
	var uvMirrors []string
	rawMirrors := opts.UVDownloadMirrors
	if len(rawMirrors) == 0 {
		if env := strings.TrimSpace(os.Getenv("AGY_PET_RELEASE_MIRROR")); env != "" {
			for _, part := range strings.FieldsFunc(env, func(r rune) bool { return r == ',' || r == ' ' || r == '\t' }) {
				rawMirrors = append(rawMirrors, part)
			}
		}
	}
	for _, m := range rawMirrors {
		m = strings.TrimRight(strings.TrimSpace(m), "/")
		if m != "" {
			uvMirrors = append(uvMirrors, m)
		}
	}
	rm := &RuntimeManager{
		dataDir:           dataDir,
		repoRoot:          strings.TrimSpace(opts.RepoRoot),
		executablePath:    strings.TrimSpace(opts.ExecutablePath),
		httpClient:        client,
		uvDownloadBase:    uvBase,
		uvDownloadMirrors: uvMirrors,
		expectedUVSHA256:  strings.ToLower(strings.TrimSpace(opts.ExpectedUVSHA256)),
		cmdRunner:         cmdRunner,
		lookPath:          lookPath,
		mirrorProber:      opts.MirrorProber,
		state:             RuntimeStateIdle,
	}
	if rm.mirrorProber == nil {
		rm.mirrorProber = rm.defaultProbeHFEndpoint
	}
	return rm
}

// AppDataDir returns the cross-platform persistent application data directory:
//   - AGY_PET_DATA_DIR override when set
//   - macOS:   ~/Library/Application Support/AgyPet
//   - Windows: %LOCALAPPDATA%\AgyPet\data
//   - Linux:   ~/.local/share/agy-pet
func AppDataDir() string {
	return appDataDirFor(runtime.GOOS, os.Getenv, os.UserHomeDir)
}

func appDataDirFor(goos string, getenv func(string) string, userHomeDir func() (string, error)) string {
	if override := strings.TrimSpace(getenv("AGY_PET_DATA_DIR")); override != "" {
		return filepath.Clean(override)
	}
	switch goos {
	case "darwin":
		if home, err := userHomeDir(); err == nil && strings.TrimSpace(home) != "" {
			return filepath.Join(home, "Library", "Application Support", "AgyPet")
		}
		return filepath.Join(".", "AgyPet")
	case "windows":
		if localAppData := strings.TrimSpace(getenv("LOCALAPPDATA")); localAppData != "" {
			return filepath.Join(localAppData, "AgyPet", "data")
		}
		if home, err := userHomeDir(); err == nil && strings.TrimSpace(home) != "" {
			return filepath.Join(home, "AppData", "Local", "AgyPet", "data")
		}
		return filepath.Join(".", "AgyPet", "data")
	default:
		if home, err := userHomeDir(); err == nil && strings.TrimSpace(home) != "" {
			return filepath.Join(home, ".local", "share", "agy-pet")
		}
		return filepath.Join(".", "agy-pet")
	}
}

// PlatformBackend returns "mlx" on darwin/arm64 and "onnx" on all other OS/arch combinations.
func PlatformBackend() string {
	return platformBackendFor(runtime.GOOS, runtime.GOARCH)
}

func platformBackendFor(goos, goarch string) string {
	if goos == "darwin" && goarch == "arm64" {
		return RuntimeBackendMLX
	}
	return RuntimeBackendONNX
}

// ResolveVoiceEngineSourceDir searches for the voice-engine source directory in priority order:
//  1. Executable-relative ../Resources/voice-engine (macOS standalone .app)
//  2. Executable-relative ../resources/voice-engine (Windows standalone .exe)
//  3. <repoRoot>/voice-engine
//  4. ./voice-engine
func ResolveVoiceEngineSourceDir(repoRoot string) string {
	exePath, _ := os.Executable()
	cwd, _ := os.Getwd()
	return resolveVoiceEngineSourceDir(exePath, repoRoot, cwd)
}

func resolveVoiceEngineSourceDir(exePath, repoRoot, cwd string) string {
	var candidates []string
	if strings.TrimSpace(exePath) != "" {
		exePaths := []string{exePath}
		if resolved, err := filepath.EvalSymlinks(exePath); err == nil && resolved != "" && resolved != exePath {
			exePaths = append(exePaths, resolved)
		}
		for _, ep := range exePaths {
			exeDir := filepath.Dir(ep)
			candidates = append(candidates,
				filepath.Clean(filepath.Join(exeDir, "..", "Resources", "voice-engine")),
				filepath.Clean(filepath.Join(exeDir, "..", "resources", "voice-engine")),
			)
		}
	}
	if strings.TrimSpace(repoRoot) != "" {
		candidates = append(candidates, filepath.Clean(filepath.Join(repoRoot, "voice-engine")))
	}
	if strings.TrimSpace(cwd) != "" {
		candidates = append(candidates, filepath.Clean(filepath.Join(cwd, "voice-engine")))
	}

	seen := make(map[string]struct{}, len(candidates))
	for _, cand := range candidates {
		if _, ok := seen[cand]; ok {
			continue
		}
		seen[cand] = struct{}{}
		if isVoiceEngineSourceDir(cand) {
			return cand
		}
	}
	return ""
}

func isVoiceEngineSourceDir(dir string) bool {
	if dir == "" {
		return false
	}
	info, err := os.Stat(dir)
	if err != nil || !info.IsDir() {
		return false
	}
	if st, err := os.Stat(filepath.Join(dir, "server.py")); err != nil || st.IsDir() {
		return false
	}
	if st, err := os.Stat(filepath.Join(dir, "pyproject.toml")); err != nil || st.IsDir() {
		return false
	}
	return true
}

// ResolveVoiceEngineSourceDir resolves voice-engine source dir using this manager's configuration.
func (rm *RuntimeManager) ResolveVoiceEngineSourceDir() string {
	exePath := rm.executablePath
	if exePath == "" {
		exePath, _ = os.Executable()
	}
	cwd, _ := os.Getwd()
	return resolveVoiceEngineSourceDir(exePath, rm.repoRoot, cwd)
}

// DataDir returns the managed data directory root.
func (rm *RuntimeManager) DataDir() string { return rm.dataDir }

// RuntimeDir returns <DataDir>/runtime.
func (rm *RuntimeManager) RuntimeDir() string { return filepath.Join(rm.dataDir, "runtime") }

// UVBinPath returns <DataDir>/runtime/uv (or uv.exe on Windows).
func (rm *RuntimeManager) UVBinPath() string {
	name := "uv"
	if runtime.GOOS == "windows" {
		name = "uv.exe"
	}
	return filepath.Join(rm.RuntimeDir(), name)
}

// PythonInstallDir returns <DataDir>/runtime/python.
func (rm *RuntimeManager) PythonInstallDir() string { return filepath.Join(rm.RuntimeDir(), "python") }

// VenvDir returns <DataDir>/runtime/venv.
func (rm *RuntimeManager) VenvDir() string { return filepath.Join(rm.RuntimeDir(), "venv") }

// LockHashPath returns <DataDir>/runtime/venv/.lock-hash.
func (rm *RuntimeManager) LockHashPath() string { return filepath.Join(rm.VenvDir(), ".lock-hash") }

// ModelsDir returns <DataDir>/models.
func (rm *RuntimeManager) ModelsDir() string { return filepath.Join(rm.dataDir, "models") }

// VoiceDataDir returns <DataDir>/voice-data for writable refs/cues/cache.
func (rm *RuntimeManager) VoiceDataDir() string { return filepath.Join(rm.dataDir, "voice-data") }

// ManagedPythonPath returns the managed venv Python executable path.
func (rm *RuntimeManager) ManagedPythonPath() string {
	return venvPythonPath(rm.VenvDir(), runtime.GOOS)
}

func venvPythonPath(venvDir, goos string) string {
	if goos == "windows" {
		return filepath.Join(venvDir, "Scripts", "python.exe")
	}
	return filepath.Join(venvDir, "bin", "python")
}

// ResolvePythonForEngine returns the preferred Python executable and whether it is the managed runtime.
// Priority:
//  1. Managed <DataDir>/runtime/venv/{bin/python,Scripts/python.exe}
//  2. Dev <voiceEngineDir>/.venv/{bin/python,Scripts/python.exe}
func (rm *RuntimeManager) ResolvePythonForEngine(voiceEngineDir string) (pyBin string, managed bool) {
	managedPy := rm.ManagedPythonPath()
	if fileExistsRegular(managedPy) {
		return managedPy, true
	}
	if voiceEngineDir != "" {
		devPy := venvPythonPath(filepath.Join(voiceEngineDir, ".venv"), runtime.GOOS)
		if fileExistsRegular(devPy) {
			return devPy, false
		}
	}
	return "", false
}

func fileExistsRegular(p string) bool {
	if strings.TrimSpace(p) == "" {
		return false
	}
	info, err := os.Stat(p)
	return err == nil && !info.IsDir()
}

// IsInstalling reports whether a Setup operation is currently active.
func (rm *RuntimeManager) IsInstalling() bool {
	rm.mu.Lock()
	defer rm.mu.Unlock()
	return rm.installing
}

// Status returns the current VoiceRuntimeStatus snapshot.
func (rm *RuntimeManager) Status() VoiceRuntimeStatus {
	rm.mu.Lock()
	installing := rm.installing
	state := rm.state
	step := rm.step
	progress := rm.progress
	message := rm.message
	lastErr := rm.lastErr
	rm.mu.Unlock()

	diskMB, modelsMB := rm.cachedDiskUsageMB()
	managedVenv := rm.VenvDir()
	managedModels := rm.ModelsDir()

	base := VoiceRuntimeStatus{
		State:             state,
		Step:              step,
		Progress:          progress,
		Message:           message,
		Error:             lastErr,
		PlatformBackend:   PlatformBackend(),
		DataDir:           rm.dataDir,
		VenvPath:          managedVenv,
		ModelsDir:         managedModels,
		DiskUsageMB:       diskMB,
		ModelsDiskUsageMB: modelsMB,
	}

	if installing {
		base.State = RuntimeStateInstalling
		return base
	}

	// Check managed venv first.
	if fileExistsRegular(rm.ManagedPythonPath()) {
		base.Installed = true
		base.Ready = true
		base.State = RuntimeStateReady
		base.UsingDevVenv = false
		base.Error = ""
		if base.Progress == 0 {
			base.Progress = 100
		}
		return base
	}

	// Detect existing working dev repo voice-engine/.venv so current dev setups show Ready immediately.
	if srcDir := rm.ResolveVoiceEngineSourceDir(); srcDir != "" {
		devVenvDir := filepath.Join(srcDir, ".venv")
		if fileExistsRegular(venvPythonPath(devVenvDir, runtime.GOOS)) {
			base.Installed = true
			base.Ready = true
			base.State = RuntimeStateReady
			base.UsingDevVenv = true
			base.VenvPath = devVenvDir
			devModels := filepath.Join(srcDir, "models")
			if info, err := os.Stat(devModels); err == nil && info.IsDir() {
				base.ModelsDir = devModels
			}
			base.Error = ""
			if base.Progress == 0 {
				base.Progress = 100
			}
			return base
		}
	}

	if state == RuntimeStateError {
		base.Installed = false
		base.Ready = false
		base.State = RuntimeStateError
		return base
	}

	base.Installed = false
	base.Ready = false
	base.State = RuntimeStateIdle
	base.Error = ""
	return base
}

// StartSetup atomically transitions to installing state and runs Setup in a background goroutine.
// Returns the initial installing status and a completion channel, or ErrSetupInProgress if already active.
func (rm *RuntimeManager) StartSetup(
	ctx context.Context,
	opts SetupOptions,
	onProgress func(VoiceRuntimeStatus),
) (VoiceRuntimeStatus, <-chan error, error) {
	if !rm.tryAcquireSetup() {
		return rm.Status(), nil, ErrSetupInProgress
	}
	initial := rm.setProgress(RuntimeStateInstalling, "uv", 5, "Preparing voice runtime setup...", "")
	done := make(chan error, 1)
	go func() {
		err := rm.runSetupLocked(ctx, opts, onProgress)
		done <- err
		close(done)
	}()
	return initial, done, nil
}

// Setup installs the isolated uv + Python 3.12 + venv (+ optional models) runtime synchronously.
// Guarded against concurrent invocations (returns ErrSetupInProgress).
func (rm *RuntimeManager) Setup(
	ctx context.Context,
	opts SetupOptions,
	onProgress func(VoiceRuntimeStatus),
) error {
	if !rm.tryAcquireSetup() {
		return ErrSetupInProgress
	}
	return rm.runSetupLocked(ctx, opts, onProgress)
}

func (rm *RuntimeManager) tryAcquireSetup() bool {
	rm.mu.Lock()
	defer rm.mu.Unlock()
	if rm.installing {
		return false
	}
	rm.installing = true
	rm.state = RuntimeStateInstalling
	rm.step = "uv"
	rm.progress = 5
	rm.message = "Preparing voice runtime setup..."
	rm.lastErr = ""
	return true
}

func (rm *RuntimeManager) runSetupLocked(
	ctx context.Context,
	opts SetupOptions,
	onProgress func(VoiceRuntimeStatus),
) (retErr error) {
	defer func() {
		rm.invalidateDiskUsageCache()
		if retErr != nil {
			st := rm.finishSetup(RuntimeStateError, rm.currentStep(), rm.currentProgress(), "Voice runtime setup failed", retErr.Error())
			if onProgress != nil {
				onProgress(st)
			}
		} else {
			st := rm.finishSetup(RuntimeStateReady, "verify", 100, "Voice runtime is ready", "")
			if onProgress != nil {
				onProgress(st)
			}
		}
	}()

	emit := func(step string, progress int, msg string) {
		st := rm.setProgress(RuntimeStateInstalling, step, progress, msg, "")
		if onProgress != nil {
			onProgress(st)
		}
	}

	if err := os.MkdirAll(rm.RuntimeDir(), 0o755); err != nil {
		return fmt.Errorf("create runtime directory: %w", err)
	}
	if err := os.MkdirAll(rm.ModelsDir(), 0o755); err != nil {
		return fmt.Errorf("create models directory: %w", err)
	}
	if err := os.MkdirAll(rm.VoiceDataDir(), 0o755); err != nil {
		return fmt.Errorf("create voice-data directory: %w", err)
	}

	// Step 1: uv (10%)
	emit("uv", 10, "Ensuring isolated uv binary...")
	uvBin, err := rm.ensureUV(ctx)
	if err != nil {
		return fmt.Errorf("step uv: %w", err)
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	baseEnv := rm.uvEnv(opts.Mirror)

	// Step 2: python (30%)
	emit("python", 30, "Installing isolated Python 3.12...")
	if err := os.MkdirAll(rm.PythonInstallDir(), 0o755); err != nil {
		return fmt.Errorf("create python install dir: %w", err)
	}
	if out, err := rm.cmdRunner(ctx, rm.RuntimeDir(), baseEnv, uvBin, "python", "install", managedPythonVersion); err != nil {
		return fmt.Errorf("step python: uv python install %s failed: %w (%s)", managedPythonVersion, err, trimOutput(out))
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	// Step 3: venv (60%)
	emit("venv", 60, "Syncing isolated Python dependencies...")
	sourceDir := rm.ResolveVoiceEngineSourceDir()
	if sourceDir == "" {
		return fmt.Errorf("step venv: %w", ErrVoiceEngineSourceNotFound)
	}
	lockHash, err := ComputeLockHash(sourceDir)
	if err != nil {
		return fmt.Errorf("step venv: compute lock hash: %w", err)
	}

	if !opts.Force && rm.isLockHashCurrent(lockHash) {
		emit("venv", 60, "Python dependencies already up to date")
	} else {
		syncArgs := []string{"sync", "--python", managedPythonVersion}
		if fileExistsRegular(filepath.Join(sourceDir, "uv.lock")) {
			syncArgs = append(syncArgs, "--frozen")
		}
		if PlatformBackend() == RuntimeBackendMLX {
			syncArgs = append(syncArgs, "--extra", "mlx")
		}
		if out, err := rm.cmdRunner(ctx, sourceDir, baseEnv, uvBin, syncArgs...); err != nil {
			return fmt.Errorf("step venv: uv sync failed: %w (%s)", err, trimOutput(out))
		}
		if err := os.MkdirAll(rm.VenvDir(), 0o755); err != nil {
			return fmt.Errorf("step venv: create venv dir: %w", err)
		}
		if err := writeFileAtomic(rm.LockHashPath(), []byte(lockHash+"\n"), 0o644); err != nil {
			return fmt.Errorf("step venv: write .lock-hash: %w", err)
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	venvPy := rm.ManagedPythonPath()

	// Step 4: models (80%)
	if opts.DownloadModels {
		emit("models", 80, "Preparing voice models...")
		if helperArgs := findModelDownloadHelper(sourceDir); len(helperArgs) > 0 {
			modelEnv := append(append([]string(nil), baseEnv...),
				"AGY_PET_MODELS_DIR="+rm.ModelsDir(),
				"AGY_PET_VOICE_DATA_DIR="+rm.VoiceDataDir(),
			)
			if hfEndpoint := rm.resolveHFEndpoint(ctx, opts.Mirror); hfEndpoint != "" {
				modelEnv = setEnv(modelEnv, "HF_ENDPOINT", hfEndpoint)
			}
			if out, err := rm.cmdRunner(ctx, sourceDir, modelEnv, venvPy, helperArgs...); err != nil {
				return fmt.Errorf("step models: model download failed: %w (%s)", err, trimOutput(out))
			}
		} else {
			emit("models", 80, "Model directory ready (models download on demand)")
		}
	} else {
		emit("models", 80, "Skipping model download")
	}
	if err := ctx.Err(); err != nil {
		return err
	}

	// Step 5: verify (95% -> 100%)
	emit("verify", 95, "Verifying voice runtime imports...")
	verifyEnv := append(append([]string(nil), baseEnv...),
		"AGY_PET_MODELS_DIR="+rm.ModelsDir(),
		"AGY_PET_VOICE_DATA_DIR="+rm.VoiceDataDir(),
	)
	if out, err := rm.cmdRunner(ctx, sourceDir, verifyEnv, venvPy, "-c", "import fastapi, uvicorn, sherpa_onnx"); err != nil {
		return fmt.Errorf("step verify: sanity import check failed: %w (%s)", err, trimOutput(out))
	}

	return nil
}

// Uninstall removes <DataDir>/runtime (unless KeepRuntime is true) and <DataDir>/models
// (when RemoveModels is true), strictly validating every target stays inside <DataDir>.
func (rm *RuntimeManager) Uninstall(ctx context.Context, opts UninstallOptions) error {
	if err := ctx.Err(); err != nil {
		return err
	}

	rm.mu.Lock()
	if rm.installing {
		rm.mu.Unlock()
		return ErrSetupInProgress
	}
	rm.installing = true
	rm.mu.Unlock()

	defer func() {
		rm.refreshDiskUsageSync()
		rm.mu.Lock()
		rm.installing = false
		rm.state = RuntimeStateIdle
		rm.step = ""
		rm.progress = 0
		rm.message = ""
		rm.lastErr = ""
		rm.mu.Unlock()
	}()

	if !opts.KeepRuntime {
		if err := safeRemoveUnder(rm.dataDir, rm.RuntimeDir()); err != nil {
			return err
		}
	}
	if opts.RemoveModels {
		if err := safeRemoveUnder(rm.dataDir, rm.ModelsDir()); err != nil {
			return err
		}
	}
	return nil
}

func (rm *RuntimeManager) setProgress(state, step string, progress int, msg, errMsg string) VoiceRuntimeStatus {
	rm.mu.Lock()
	rm.state = state
	rm.step = step
	rm.progress = progress
	rm.message = msg
	rm.lastErr = errMsg
	rm.mu.Unlock()
	return rm.Status()
}

func (rm *RuntimeManager) finishSetup(state, step string, progress int, msg, errMsg string) VoiceRuntimeStatus {
	rm.mu.Lock()
	rm.installing = false
	rm.state = state
	rm.step = step
	rm.progress = progress
	rm.message = msg
	rm.lastErr = errMsg
	rm.mu.Unlock()
	return rm.Status()
}

func (rm *RuntimeManager) currentStep() string {
	rm.mu.Lock()
	defer rm.mu.Unlock()
	return rm.step
}

func (rm *RuntimeManager) currentProgress() int {
	rm.mu.Lock()
	defer rm.mu.Unlock()
	return rm.progress
}

func (rm *RuntimeManager) uvEnv(mirror string) []string {
	env := append([]string(nil), os.Environ()...)
	env = setEnv(env, "UV_PYTHON_INSTALL_DIR", rm.PythonInstallDir())
	env = setEnv(env, "UV_PROJECT_ENVIRONMENT", rm.VenvDir())
	env = setEnv(env, "UV_PYTHON_DOWNLOADS", "automatic")
	env = setEnv(env, "UV_PYTHON_PREFERENCE", "managed")
	env = setEnv(env, "UV_NO_MODIFY_PATH", "1")
	if strings.EqualFold(strings.TrimSpace(mirror), "china") {
		env = setEnv(env, "UV_DEFAULT_INDEX", defaultChinaPyPIIndex)
	}
	return env
}

func setEnv(env []string, key, val string) []string {
	prefix := key + "="
	for i, kv := range env {
		if strings.HasPrefix(kv, prefix) {
			env[i] = prefix + val
			return env
		}
	}
	return append(env, prefix+val)
}

func (rm *RuntimeManager) ensureUV(ctx context.Context) (string, error) {
	managedUV := rm.UVBinPath()
	if fileExistsRegular(managedUV) {
		return managedUV, nil
	}

	archiveName, binName, isZip, err := uvArchiveAsset(runtime.GOOS, runtime.GOARCH)
	if err == nil {
		bases := append([]string{rm.uvDownloadBase}, rm.uvDownloadMirrors...)
		for _, base := range bases {
			downloadURL := strings.TrimRight(base, "/") + "/" + archiveName
			if dErr := rm.downloadAndExtractUV(ctx, downloadURL, managedUV, binName, isZip); dErr == nil {
				return managedUV, nil
			}
		}
	}

	// Offline / download fallback: look up existing uv binary.
	if found, lErr := rm.lookPath("uv"); lErr == nil && strings.TrimSpace(found) != "" {
		return found, nil
	}
	if home, hErr := os.UserHomeDir(); hErr == nil && home != "" {
		for _, cand := range []string{
			filepath.Join(home, ".local", "bin", binName),
			filepath.Join(home, ".cargo", "bin", binName),
			"/opt/homebrew/bin/uv",
		} {
			if fileExistsRegular(cand) {
				return cand, nil
			}
		}
	}
	return "", errors.New("failed to download uv standalone binary and no local uv found in PATH")
}

func uvArchiveAsset(goos, goarch string) (archiveName, binName string, isZip bool, err error) {
	switch goos {
	case "darwin":
		switch goarch {
		case "arm64":
			return "uv-aarch64-apple-darwin.tar.gz", "uv", false, nil
		case "amd64":
			return "uv-x86_64-apple-darwin.tar.gz", "uv", false, nil
		}
	case "windows":
		switch goarch {
		case "amd64":
			return "uv-x86_64-pc-windows-msvc.zip", "uv.exe", true, nil
		case "arm64":
			return "uv-aarch64-pc-windows-msvc.zip", "uv.exe", true, nil
		}
	case "linux":
		switch goarch {
		case "amd64":
			return "uv-x86_64-unknown-linux-gnu.tar.gz", "uv", false, nil
		case "arm64":
			return "uv-aarch64-unknown-linux-gnu.tar.gz", "uv", false, nil
		}
	}
	return "", "uv", false, fmt.Errorf("unsupported uv target platform %s/%s", goos, goarch)
}

func isAllowedUVRedirectHost(initialHost, targetHost string) bool {
	initLow := strings.ToLower(strings.TrimSpace(initialHost))
	tgtLow := strings.ToLower(strings.TrimSpace(targetHost))
	if tgtLow == "" {
		return false
	}
	if addr, err := netip.ParseAddr(tgtLow); err == nil {
		addr = addr.Unmap()
		if addr.IsLoopback() || addr.IsPrivate() || addr.IsLinkLocalUnicast() || addr.IsLinkLocalMulticast() || addr.IsUnspecified() || addr.IsMulticast() {
			return false
		}
	}
	if tgtLow == initLow {
		return true
	}
	if initLow == "github.com" {
		return tgtLow == "github.com" ||
			tgtLow == "objects.githubusercontent.com" ||
			tgtLow == "release-assets.githubusercontent.com" ||
			tgtLow == "github-releases.githubusercontent.com" ||
			strings.HasSuffix(tgtLow, ".githubusercontent.com")
	}
	return false
}

func (rm *RuntimeManager) uvDownloadClient(initialURL *url.URL) *http.Client {
	base := rm.httpClient
	if base == nil {
		base = &http.Client{Timeout: 2 * time.Minute}
	}
	copied := *base
	requireHTTPS := strings.EqualFold(initialURL.Scheme, "https")
	initialHost := initialURL.Hostname()
	copied.CheckRedirect = func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 {
			return errors.New("uv download exceeded maximum redirect depth")
		}
		if requireHTTPS && !strings.EqualFold(req.URL.Scheme, "https") {
			return fmt.Errorf("uv download rejected non-HTTPS redirect to %q", req.URL.Scheme)
		}
		if !isAllowedUVRedirectHost(initialHost, req.URL.Hostname()) {
			return fmt.Errorf("uv download rejected untrusted redirect host %q", req.URL.Hostname())
		}
		return nil
	}
	return &copied
}

func parseSHA256ChecksumFile(raw string) (string, error) {
	for _, line := range strings.Split(raw, "\n") {
		fields := strings.Fields(strings.TrimSpace(line))
		if len(fields) == 0 {
			continue
		}
		cand := strings.ToLower(fields[0])
		if len(cand) == 64 {
			if _, err := hex.DecodeString(cand); err == nil {
				return cand, nil
			}
		}
	}
	return "", errors.New("invalid or missing sha256 digest in checksum file")
}

func (rm *RuntimeManager) fetchExpectedUVSHA256(ctx context.Context, client *http.Client, downloadURL string) (string, error) {
	if rm.expectedUVSHA256 != "" {
		if len(rm.expectedUVSHA256) != 64 {
			return "", errors.New("configured expectedUVSHA256 is not a valid 64-char hex digest")
		}
		if _, err := hex.DecodeString(rm.expectedUVSHA256); err != nil {
			return "", errors.New("configured expectedUVSHA256 is not valid hex")
		}
		return rm.expectedUVSHA256, nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, downloadURL+".sha256", nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "agy-pet-daemon")
	resp, err := client.Do(req)
	if err != nil {
		return "", fmt.Errorf("fetch uv sha256 checksum: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("uv sha256 checksum status %d", resp.StatusCode)
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxUVChecksumBytes))
	if err != nil {
		return "", err
	}
	return parseSHA256ChecksumFile(string(raw))
}

func (rm *RuntimeManager) downloadAndExtractUV(ctx context.Context, downloadURL, destPath, binName string, isZip bool) error {
	parsedURL, err := url.Parse(downloadURL)
	if err != nil || parsedURL.Hostname() == "" {
		return fmt.Errorf("invalid uv download URL %q", downloadURL)
	}
	if rm.uvDownloadBase == defaultUVDownloadBase && !strings.EqualFold(parsedURL.Scheme, "https") {
		return errors.New("uv download requires https")
	}
	if parsedURL.Scheme != "https" && parsedURL.Scheme != "http" {
		return fmt.Errorf("unsupported uv download scheme %q", parsedURL.Scheme)
	}

	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		return err
	}

	client := rm.uvDownloadClient(parsedURL)
	expectedDigest, err := rm.fetchExpectedUVSHA256(ctx, client, downloadURL)
	if err != nil {
		return err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, downloadURL, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "agy-pet-daemon")
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("uv download status %d", resp.StatusCode)
	}

	tmpArchive, err := os.CreateTemp(filepath.Dir(destPath), ".uv-archive-*")
	if err != nil {
		return err
	}
	tmpArchivePath := tmpArchive.Name()
	defer os.Remove(tmpArchivePath)

	hasher := sha256.New()
	n, err := io.Copy(io.MultiWriter(tmpArchive, hasher), io.LimitReader(resp.Body, maxUVArchiveBytes+1))
	closeErr := tmpArchive.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if n > maxUVArchiveBytes {
		return errors.New("uv archive exceeds safety size limit")
	}

	actualDigest := hex.EncodeToString(hasher.Sum(nil))
	if subtle.ConstantTimeCompare([]byte(actualDigest), []byte(expectedDigest)) != 1 {
		return fmt.Errorf("uv archive sha256 mismatch: got %s, want %s", actualDigest, expectedDigest)
	}

	if isZip {
		return extractBinaryFromZip(tmpArchivePath, binName, destPath)
	}
	return extractBinaryFromTarGz(tmpArchivePath, binName, destPath)
}

func extractBinaryFromTarGz(archivePath, binName, destPath string) error {
	f, err := os.Open(archivePath)
	if err != nil {
		return err
	}
	defer f.Close()

	gzr, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	defer gzr.Close()

	tr := tar.NewReader(gzr)
	for {
		hdr, err := tr.Next()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return err
		}
		if hdr.Typeflag != tar.TypeReg {
			continue
		}
		cleaned := path.Clean(strings.ReplaceAll(hdr.Name, "\\", "/"))
		if strings.HasPrefix(cleaned, "../") || cleaned == ".." || path.Base(cleaned) != binName {
			continue
		}
		return writeReaderAtomic(destPath, io.LimitReader(tr, maxUVArchiveBytes), 0o755)
	}
	return fmt.Errorf("binary %q not found in tar.gz archive", binName)
}

func extractBinaryFromZip(archivePath, binName, destPath string) error {
	zr, err := zip.OpenReader(archivePath)
	if err != nil {
		return err
	}
	defer zr.Close()

	for _, f := range zr.File {
		if f.FileInfo().IsDir() || f.Mode()&os.ModeSymlink != 0 {
			continue
		}
		cleaned := path.Clean(strings.ReplaceAll(f.Name, "\\", "/"))
		if strings.HasPrefix(cleaned, "../") || cleaned == ".." || path.Base(cleaned) != binName {
			continue
		}
		rc, err := f.Open()
		if err != nil {
			return err
		}
		err = writeReaderAtomic(destPath, io.LimitReader(rc, maxUVArchiveBytes), 0o755)
		rc.Close()
		return err
	}
	return fmt.Errorf("binary %q not found in zip archive", binName)
}

// ComputeLockHash returns the SHA-256 hex digest of pyproject.toml + uv.lock (when present)
// combined with the platform backend ("mlx" vs "onnx") to skip redundant uv sync runs.
func ComputeLockHash(sourceDir string) (string, error) {
	pyprojectPath := filepath.Join(sourceDir, "pyproject.toml")
	pyprojectBytes, err := os.ReadFile(pyprojectPath)
	if err != nil {
		return "", err
	}
	h := sha256.New()
	h.Write([]byte("backend:" + PlatformBackend() + "\n"))
	h.Write([]byte("pyproject.toml:\n"))
	h.Write(pyprojectBytes)

	uvLockPath := filepath.Join(sourceDir, "uv.lock")
	if lockBytes, err := os.ReadFile(uvLockPath); err == nil {
		h.Write([]byte("\nuv.lock:\n"))
		h.Write(lockBytes)
	} else {
		h.Write([]byte("\nuv.lock:absent\n"))
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

func (rm *RuntimeManager) isLockHashCurrent(expectedHash string) bool {
	if !fileExistsRegular(rm.ManagedPythonPath()) {
		return false
	}
	raw, err := os.ReadFile(rm.LockHashPath())
	if err != nil {
		return false
	}
	return strings.TrimSpace(string(raw)) == strings.TrimSpace(expectedHash)
}

func findModelDownloadHelper(sourceDir string) []string {
	for _, script := range []string{"download_models.py", "ensure_models.py"} {
		candidate := filepath.Join(sourceDir, script)
		if fileExistsRegular(candidate) {
			return []string{candidate}
		}
	}
	if fileExistsRegular(filepath.Join(sourceDir, "ensure_models", "__main__.py")) {
		return []string{"-m", "ensure_models"}
	}
	return nil
}

func (rm *RuntimeManager) resolveHFEndpoint(ctx context.Context, mirror string) string {
	switch strings.ToLower(strings.TrimSpace(mirror)) {
	case "china", "cn", "hf-mirror":
		return defaultChinaHFMirror
	case "official", "hf", "huggingface":
		return ""
	default:
		if rm.mirrorProber != nil {
			return rm.mirrorProber(ctx)
		}
		return ""
	}
}

func (rm *RuntimeManager) defaultProbeHFEndpoint(ctx context.Context) string {
	probeCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(probeCtx, http.MethodHead, "https://huggingface.co", nil)
	if err != nil {
		return defaultChinaHFMirror
	}
	resp, err := rm.httpClient.Do(req)
	if err != nil {
		return defaultChinaHFMirror
	}
	resp.Body.Close()
	if resp.StatusCode >= 200 && resp.StatusCode < 500 {
		return ""
	}
	return defaultChinaHFMirror
}

// safeRemoveUnder strictly validates that target is a direct or nested child strictly inside baseDir
// (never equal to baseDir, never root, never traversing via .. or symlinks) before deleting it.
func safeRemoveUnder(baseDir, target string) error {
	if strings.TrimSpace(baseDir) == "" || strings.TrimSpace(target) == "" {
		return fmt.Errorf("%w: empty path", ErrUnsafeUninstallPath)
	}
	absBase, err := filepath.Abs(filepath.Clean(baseDir))
	if err != nil {
		return fmt.Errorf("%w: %v", ErrUnsafeUninstallPath, err)
	}
	if absBase == string(filepath.Separator) || absBase == filepath.VolumeName(absBase)+string(filepath.Separator) {
		return fmt.Errorf("%w: base dir cannot be filesystem root", ErrUnsafeUninstallPath)
	}
	absTarget, err := filepath.Abs(filepath.Clean(target))
	if err != nil {
		return fmt.Errorf("%w: %v", ErrUnsafeUninstallPath, err)
	}
	if err := validateWithinBase(absBase, absTarget); err != nil {
		return err
	}

	info, err := os.Lstat(absTarget)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%w: refusing to remove symlink %s", ErrUnsafeUninstallPath, absTarget)
	}

	// Verify realpath boundary (handles macOS /var -> /private/var and prevents parent symlink escape).
	realBase, err := filepath.EvalSymlinks(absBase)
	if err != nil {
		return fmt.Errorf("%w: resolve base: %v", ErrUnsafeUninstallPath, err)
	}
	realTarget, err := filepath.EvalSymlinks(absTarget)
	if err != nil {
		return fmt.Errorf("%w: resolve target: %v", ErrUnsafeUninstallPath, err)
	}
	if err := validateWithinBase(realBase, realTarget); err != nil {
		return err
	}
	return os.RemoveAll(realTarget)
}

func validateWithinBase(base, target string) error {
	rel, err := filepath.Rel(base, target)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrUnsafeUninstallPath, err)
	}
	if rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return fmt.Errorf("%w: %q is not strictly inside %q", ErrUnsafeUninstallPath, target, base)
	}
	return nil
}

func (rm *RuntimeManager) cachedDiskUsageMB() (int64, int64) {
	rm.mu.Lock()
	mb := rm.diskUsageMB
	modelsMB := rm.modelsDiskUsageMB
	stale := rm.diskUsageTime.IsZero() || time.Since(rm.diskUsageTime) >= diskUsageCacheTTL
	shouldRefresh := stale && !rm.diskUsageRefreshing
	if shouldRefresh {
		rm.diskUsageRefreshing = true
	}
	rm.mu.Unlock()

	if shouldRefresh {
		go rm.refreshDiskUsageAsync()
	}
	return mb, modelsMB
}

func (rm *RuntimeManager) computeDiskUsageMB() (int64, int64) {
	runtimeBytes := dirSizeBytes(rm.RuntimeDir())
	modelsBytes := dirSizeBytes(rm.ModelsDir())
	return (runtimeBytes + modelsBytes) / (1024 * 1024), modelsBytes / (1024 * 1024)
}

func (rm *RuntimeManager) refreshDiskUsageSync() {
	mb, modelsMB := rm.computeDiskUsageMB()
	rm.mu.Lock()
	rm.diskUsageMB = mb
	rm.modelsDiskUsageMB = modelsMB
	rm.diskUsageTime = time.Now()
	rm.diskUsageRefreshing = false
	rm.mu.Unlock()
}

func (rm *RuntimeManager) refreshDiskUsageAsync() {
	mb, modelsMB := rm.computeDiskUsageMB()

	rm.mu.Lock()
	rm.diskUsageMB = mb
	rm.modelsDiskUsageMB = modelsMB
	rm.diskUsageTime = time.Now()
	rm.diskUsageRefreshing = false
	rm.mu.Unlock()
}

func (rm *RuntimeManager) invalidateDiskUsageCache() {
	rm.mu.Lock()
	rm.diskUsageTime = time.Time{}
	shouldRefresh := !rm.diskUsageRefreshing
	if shouldRefresh {
		rm.diskUsageRefreshing = true
	}
	rm.mu.Unlock()

	if shouldRefresh {
		go rm.refreshDiskUsageAsync()
	}
}

func dirSizeBytes(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, d os.DirEntry, err error) error {
		if err != nil || d.IsDir() || d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if info, iErr := d.Info(); iErr == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}

func defaultCommandRunner(ctx context.Context, dir string, env []string, name string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Dir = dir
	cmd.Env = env
	return cmd.CombinedOutput()
}

func writeFileAtomic(dest string, data []byte, perm os.FileMode) error {
	tmp, err := os.CreateTemp(filepath.Dir(dest), ".tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		tmp.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, dest); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

func writeReaderAtomic(dest string, r io.Reader, perm os.FileMode) error {
	tmp, err := os.CreateTemp(filepath.Dir(dest), ".tmp-*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	if _, err := io.Copy(tmp, r); err != nil {
		tmp.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := tmp.Chmod(perm); err != nil {
		tmp.Close()
		_ = os.Remove(tmpPath)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	if err := os.Rename(tmpPath, dest); err != nil {
		_ = os.Remove(tmpPath)
		return err
	}
	return nil
}

func trimOutput(out []byte) string {
	s := strings.TrimSpace(string(out))
	if len(s) > 400 {
		return s[len(s)-400:]
	}
	return s
}
