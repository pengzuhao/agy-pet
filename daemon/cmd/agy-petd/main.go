package main

import (
	"context"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/agy"
	"github.com/pengzuhao/agy-pet/daemon/internal/approval"
	"github.com/pengzuhao/agy-pet/daemon/internal/audio"
	"github.com/pengzuhao/agy-pet/daemon/internal/config"
	"github.com/pengzuhao/agy-pet/daemon/internal/mcp"
	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/packs"
	"github.com/pengzuhao/agy-pet/daemon/internal/personas"
	"github.com/pengzuhao/agy-pet/daemon/internal/server"
	"github.com/pengzuhao/agy-pet/daemon/internal/sse"
	"github.com/pengzuhao/agy-pet/daemon/internal/state"
	"github.com/pengzuhao/agy-pet/daemon/internal/tts"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

func main() {
	if runSubcommand(os.Args) {
		return
	}
	addr := flag.String("addr", "127.0.0.1:17388", "HTTP listen address")
	configPath := flag.String("config", config.DefaultPath(), "Path to config.json")
	repoRoot := flag.String("repo-root", detectRepoRoot(), "Path to agy-pet repository root (for packs/ and voice-engine/)")
	packsDir := flag.String("packs-dir", "", "Optional explicit packs directory (auto-discovers bundle ../Resources/packs and user ~/.config/agy-pet/packs)")
	ttsAddr := flag.String("tts-addr", "http://127.0.0.1:17389", "Local voice-engine HTTP address")
	agyBin := flag.String("agy-bin", "agy", "Path to agy CLI binary")
	modeFlag := flag.String("mode", strings.TrimSpace(os.Getenv("AGY_PET_MODE")), "Runtime mode override: eco, minimal, or super")
	parentPID := flag.Int("parent-pid", 0, "Optional parent GUI process PID; daemon auto-exits gracefully if parent dies")
	mcpMode := flag.Bool("mcp", false, "Run as standalone MCP stdio JSON-RPC 2.0 server")
	dataDir := flag.String("data-dir", "", "Persistent data directory for MCP mode")
	daemonURL := flag.String("daemon-url", mcp.DefaultDaemonURL, "Local agy-petd HTTP URL for MCP mode")
	flag.Parse()

	ensureStandardPATH()

	explicitConfigFlag := false
	explicitConfig := ""
	flag.Visit(func(f *flag.Flag) {
		if f.Name == "config" {
			explicitConfigFlag = true
			explicitConfig = *configPath
		}
	})

	if *mcpMode {
		log.SetOutput(os.Stderr)
		mcpCfgDir := filepath.Dir(*configPath)
		if strings.TrimSpace(*dataDir) != "" && explicitConfig == "" {
			mcpCfgDir = strings.TrimSpace(*dataDir)
		}
		mcpTokenPath := resolveAuthTokenPath(*configPath, explicitConfigFlag, *dataDir)
		mcpSrv, err := mcp.New(mcp.Options{
			RepoRoot:      *repoRoot,
			DataDir:       *dataDir,
			ConfigPath:    explicitConfig,
			DaemonURL:     *daemonURL,
			Mode:          "stdio",
			AuthTokenPath: mcpTokenPath,
			PackLoader:    packs.NewRuntimeLoader(*repoRoot, *packsDir, filepath.Join(mcpCfgDir, "packs")),
			HTTPClient: newDaemonAuthHTTPClient(func() string {
				if tok, err := server.LoadAuthToken(mcpTokenPath); err == nil && tok != "" {
					return tok
				}
				if tok, err := server.LoadAuthToken(""); err == nil && tok != "" {
					return tok
				}
				return ""
			}),
		})
		if err != nil {
			log.Fatalf("init mcp server: %v", err)
		}
		ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
		defer stop()
		if err := mcpSrv.ServeStdio(ctx, os.Stdin, os.Stdout); err != nil && ctx.Err() == nil {
			log.Fatalf("mcp stdio server error: %v", err)
		}
		return
	}

	cfgDir := filepath.Dir(*configPath)
	if err := voices.InitCustomStore(filepath.Join(cfgDir, "custom_voices")); err != nil {
		log.Printf("warn: init custom voices store: %v", err)
	}
	if strings.TrimSpace(*repoRoot) != "" {
		if err := voices.InitLocalOverlay(filepath.Join(*repoRoot, "voice-engine", "voices.local.json")); err != nil {
			log.Printf("warn: init local voices overlay: %v", err)
		}
	}
	if err := personas.InitCustomStore(filepath.Join(cfgDir, "custom_personas")); err != nil {
		log.Printf("warn: init custom personas store: %v", err)
	}

	cfgStore, err := config.NewStore(*configPath)
	if err != nil {
		log.Fatalf("init config store: %v", err)
	}
	if m := strings.TrimSpace(*modeFlag); m != "" {
		norm := model.NormalizeRuntimeMode(m)
		if model.ValidRuntimeMode(norm) {
			if _, uErr := cfgStore.Update(model.ConfigPatch{RuntimeMode: &norm}); uErr != nil {
				log.Printf("warn: apply --mode=%s: %v", norm, uErr)
			} else {
				log.Printf("runtimeMode set via startup flag/env: %s", norm)
			}
		} else {
			log.Printf("warn: ignoring invalid --mode=%q (expected eco, minimal, or super)", m)
		}
	}

	hub := sse.NewHub()
	defer hub.Close()

	machine := state.NewMachine(cfgStore, hub, state.Options{
		IdleFallbackDelay: 6 * time.Second,
		SleepAfterIdle:    10 * time.Minute,
	})
	defer machine.Close()

	approvalMgr := approval.NewManager()
	audioCache := audio.NewCache(64, *repoRoot)
	packLoader := packs.NewRuntimeLoader(*repoRoot, *packsDir, filepath.Join(cfgDir, "packs"))
	if curPack := cfgStore.Get().PackID; curPack != "" {
		if validPack := packLoader.ResolveValidPackID(curPack); validPack != curPack {
			log.Printf("persisted packId %q not found on disk; falling back to %q", curPack, validPack)
			_, _ = cfgStore.Update(model.ConfigPatch{PackID: &validPack})
		}
	}
	voiceRuntime := tts.NewRuntimeManager(tts.RuntimeManagerOptions{
		RepoRoot: *repoRoot,
	})
	ttsMgr := tts.NewManager(tts.Options{
		BaseURL:  *ttsAddr,
		RepoRoot: *repoRoot,
		CfgStore: cfgStore,
		Runtime:  voiceRuntime,
	})
	defer ttsMgr.Close()

	dispatcher := agy.NewDispatcher(*agyBin, nil)
	companion := agy.NewCompanionBrain(*agyBin, 10*time.Minute)
	initCfg := cfgStore.Get()
	companion.SetPreferredModel(initCfg.CompanionModel)
	companion.EnablePersistentMemory(filepath.Join(cfgDir, "companion_memory.json"))
	companion.EnablePersistentProfile(filepath.Join(cfgDir, "companion_profile.json"))
	companion.EnableReadOnlyKnowledge("")
	companion.SetMemoryOptions(
		initCfg.CompanionKnowledgeReadEnabled,
		initCfg.CompanionIdeContextEnabled,
		initCfg.CompanionProfileEnabled,
	)
	defer companion.Shutdown()

	quotaFetcher := agy.NewQuotaFetcher(*agyBin)

	shutdownCh := make(chan struct{}, 1)
	requestShutdown := func() {
		select {
		case shutdownCh <- struct{}{}:
		default:
		}
	}

	authToken, err := server.GenerateAuthToken()
	if err != nil {
		log.Fatalf("generate auth token: %v", err)
	}
	authTokenPath := resolveAuthTokenPath(*configPath, explicitConfigFlag, *dataDir)

	var restartFn func()
	if *parentPID > 0 {
		restartFn = requestShutdown
	}
	embeddedDaemonURL := "http://" + strings.TrimPrefix(strings.TrimSpace(*addr), "http://")
	embeddedMCP, err := mcp.New(mcp.Options{
		RepoRoot:         *repoRoot,
		ConfigStore:      cfgStore,
		DaemonURL:        embeddedDaemonURL,
		Mode:             "embedded",
		AuthToken:        authToken,
		AuthTokenPath:    authTokenPath,
		PackLoader:       packLoader,
		HTTPClient:       newDaemonAuthHTTPClient(func() string { return authToken }),
		OnRequestRestart: restartFn,
	})
	if err != nil {
		log.Fatalf("init embedded mcp server: %v", err)
	}

	srv := server.New(server.Dependencies{
		ConfigStore:   cfgStore,
		Hub:           hub,
		Machine:       machine,
		Approvals:     approvalMgr,
		AudioCache:    audioCache,
		PackLoader:    packLoader,
		TTS:           ttsMgr,
		VoiceRuntime:  voiceRuntime,
		Dispatcher:    dispatcher,
		Companion:     companion,
		Quota:         quotaFetcher,
		MCPHandler:    embeddedMCP,
		ParentPID:     *parentPID,
		OnShutdown:    requestShutdown,
		AuthToken:     authToken,
		AuthTokenPath: authTokenPath,
	})
	embeddedMCP.SetLifecycleHandler(srv.ExecuteLifecycle)
	defer srv.Close()

	httpServer := &http.Server{
		Addr:              *addr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	// Best-effort initial quota fetch; defer companion warmup to POST /api/voice/warmup on mic press
	// so idle startup does not spawn a 40-100MB resident agy subprocess.
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		if q, err := quotaFetcher.Fetch(ctx); err == nil {
			machine.SetQuota(q)
		}
	}()

	errCh := make(chan error, 1)
	go func() {
		log.Printf("agy-petd listening on http://%s (repo-root=%s, lsConnected=%v)", *addr, *repoRoot, dispatcher.LSConnected())
		if err := httpServer.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			errCh <- err
		}
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	// Parent-PID watchdog: if launched by AgyPet.app / AgyPet.exe and the GUI crashes
	// or is force-quit, auto-exit gracefully within 1.5s so zero orphan processes remain.
	if *parentPID > 0 {
		go func(ppid int) {
			ticker := time.NewTicker(1500 * time.Millisecond)
			defer ticker.Stop()
			for range ticker.C {
				if !isParentProcessAlive(ppid) {
					log.Printf("parent GUI process %d exited; initiating clean daemon shutdown...", ppid)
					requestShutdown()
					return
				}
			}
		}(*parentPID)
	}

	var cleanupOnce sync.Once
	cleanupAll := func() {
		cleanupOnce.Do(func() {
			// Close SSE streams and server context FIRST so httpServer.Shutdown returns immediately
			// instead of hanging 5s on open /api/events connections, and reap voice-engine/agy children promptly.
			embeddedMCP.Close()
			hub.Close()
			srv.Close()
			audioCache.Close()
			ttsMgr.Close()
			companion.Shutdown()
			machine.Close()
		})
	}
	defer cleanupAll()

	select {
	case sig := <-sigCh:
		log.Printf("received signal %s, shutting down...", sig)
	case <-shutdownCh:
		log.Printf("shutdown requested (API or parent exit), shutting down cleanly...")
	case err := <-errCh:
		log.Fatalf("http server error: %v", err)
	}

	cleanupAll()
	shutdownCtx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	_ = httpServer.Shutdown(shutdownCtx)
	_ = httpServer.Close()
}

// resolveAuthTokenPath aligns daemon and MCP auth.token resolution with server.DefaultAuthTokenPath():
// AGY_PET_AUTH_TOKEN_PATH > AGY_PET_DATA_DIR/auth.token > explicit -config dir/auth.token > -data-dir/auth.token > DefaultAuthTokenPath().
func resolveAuthTokenPath(configPath string, explicitConfig bool, dataDir string) string {
	if explicit := strings.TrimSpace(os.Getenv("AGY_PET_AUTH_TOKEN_PATH")); explicit != "" {
		return explicit
	}
	if envDataDir := strings.TrimSpace(os.Getenv("AGY_PET_DATA_DIR")); envDataDir != "" {
		return filepath.Join(envDataDir, server.AuthTokenFileName)
	}
	if explicitConfig && strings.TrimSpace(configPath) != "" {
		return filepath.Join(filepath.Dir(configPath), server.AuthTokenFileName)
	}
	if strings.TrimSpace(dataDir) != "" {
		return filepath.Join(strings.TrimSpace(dataDir), server.AuthTokenFileName)
	}
	return server.DefaultAuthTokenPath()
}

type authRoundTripper struct {
	base    http.RoundTripper
	tokenFn func() string
}

func (a *authRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	clone := req.Clone(req.Context())
	if a.tokenFn != nil {
		if tok := strings.TrimSpace(a.tokenFn()); tok != "" {
			clone.Header.Set("Authorization", "Bearer "+tok)
		}
	}
	base := a.base
	if base == nil {
		base = http.DefaultTransport
	}
	return base.RoundTrip(clone)
}

func newDaemonAuthHTTPClient(tokenFn func() string) *http.Client {
	return &http.Client{
		Timeout: 10 * time.Second,
		Transport: &authRoundTripper{
			base:    http.DefaultTransport,
			tokenFn: tokenFn,
		},
	}
}

// ensureStandardPATH enriches PATH when launched from macOS Finder/Spotlight/Applications
// (where default GUI PATH is only /usr/bin:/bin:/usr/sbin:/sbin), so agy/claude/codex/uv resolve reliably.
func ensureStandardPATH() {
	home, _ := os.UserHomeDir()
	extra := []string{
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
	}
	if home != "" {
		extra = append(extra,
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".bun", "bin"),
			filepath.Join(home, ".cargo", "bin"),
		)
	}
	cur := os.Getenv("PATH")
	parts := filepath.SplitList(cur)
	seen := make(map[string]struct{}, len(parts))
	for _, p := range parts {
		if p != "" {
			seen[p] = struct{}{}
		}
	}
	changed := false
	for _, dir := range extra {
		if _, ok := seen[dir]; ok {
			continue
		}
		if info, err := os.Stat(dir); err == nil && info.IsDir() {
			parts = append(parts, dir)
			seen[dir] = struct{}{}
			changed = true
		}
	}
	if changed {
		_ = os.Setenv("PATH", strings.Join(parts, string(os.PathListSeparator)))
	}
}

func detectRepoRoot() string {
	// Prefer bundled ../Resources when running standalone inside AgyPet.app/Contents/Helpers/agy-petd
	// if no git repo is found along the working directory or executable hierarchy.
	candidates := []string{}
	if cwd, err := os.Getwd(); err == nil {
		candidates = append(candidates, cwd)
	}
	if exe, err := os.Executable(); err == nil {
		candidates = append(candidates, filepath.Dir(exe))
	}
	for _, start := range candidates {
		dir := start
		for i := 0; i < 6; i++ {
			if _, err := os.Stat(filepath.Join(dir, "packs")); err == nil {
				return dir
			}
			if _, err := os.Stat(filepath.Join(dir, "DESIGN.md")); err == nil {
				return dir
			}
			parent := filepath.Dir(dir)
			if parent == dir {
				break
			}
			dir = parent
		}
	}
	if bundledPacks := packs.DiscoverBundledPacksDir(""); bundledPacks != "" {
		return filepath.Dir(bundledPacks)
	}
	if cwd, err := os.Getwd(); err == nil {
		return cwd
	}
	return "."
}
