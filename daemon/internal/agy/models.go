package agy

import (
	"context"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// DefaultCompanionModelID is the automatic fastest companion chat model ID.
const DefaultCompanionModelID = "gemini-helium-low"

const (
	defaultModelsCacheTTL   = 10 * time.Minute
	defaultModelsCmdTimeout = 4 * time.Second
)

var (
	modelsCacheMu       sync.Mutex
	modelsCache         = map[string]modelsCacheEntry{}
	modelsCacheTTL      = defaultModelsCacheTTL
	modelsCmdTimeout    = defaultModelsCmdTimeout
	modelsNow           = time.Now
	modelsCommandRunner = defaultRunAGYModelsCommand
)

type modelsCacheEntry struct {
	models    []model.CompanionModelOption
	fetchedAt time.Time
}

var autoCompanionModelOption = model.CompanionModelOption{
	ID:          "",
	Label:       "自动最快（推荐 · Gemini Helium Low）",
	Recommended: true,
}

var fallbackCompanionModelOptions = []model.CompanionModelOption{
	{ID: "gemini-helium-low", Label: "Gemini Helium (Low)"},
	{ID: "gemini-helium-medium", Label: "Gemini Helium (Medium)"},
	{ID: "gemini-4-hydrogen-low", Label: "Gemini Hydrogen (Low)"},
	{ID: "gemini-4-neon-low", Label: "Gemini Neon (Low)"},
	{ID: "gemini-4-neon-medium", Label: "Gemini Neon (Medium)"},
	{ID: "claude-sonnet-5-5-low", Label: "Claude Sonnet 5.5 (Low)"},
}

// DefaultFallbackCompanionModels returns a fresh slice containing the Auto option
// followed by the built-in curated fallback models.
func DefaultFallbackCompanionModels() []model.CompanionModelOption {
	out := make([]model.CompanionModelOption, 0, 1+len(fallbackCompanionModelOptions))
	out = append(out, autoCompanionModelOption)
	out = append(out, fallbackCompanionModelOptions...)
	return out
}

// ResetModelsCache clears the in-memory `agy models` cache (primarily for tests).
func ResetModelsCache() {
	modelsCacheMu.Lock()
	clear(modelsCache)
	modelsCacheMu.Unlock()
}

func defaultRunAGYModelsCommand(ctx context.Context, agyBin string) ([]byte, error) {
	if _, err := exec.LookPath(agyBin); err != nil {
		return nil, err
	}
	cmd := exec.CommandContext(ctx, agyBin, "models")
	return cmd.Output()
}

// ParseAvailableModelsOutput parses `agy models` stdout lines formatted as `<id>\t<Display Name>`,
// ignoring non-tab header or spinner lines such as `Fetching available models...`.
func ParseAvailableModelsOutput(raw string) []model.CompanionModelOption {
	lines := strings.Split(raw, "\n")
	out := make([]model.CompanionModelOption, 0, len(lines))
	seen := make(map[string]struct{}, len(lines))

	for _, line := range lines {
		// Handle CR-based progress spinners emitted on the same line before actual output.
		if idx := strings.LastIndexByte(line, '\r'); idx >= 0 {
			line = line[idx+1:]
		}
		idPart, labelPart, hasTab := strings.Cut(line, "\t")
		if !hasTab {
			continue
		}
		id := strings.TrimSpace(idPart)
		if id == "" || strings.HasPrefix(id, "-") || strings.ContainsAny(id, " \t\r\n") {
			continue
		}
		if _, dup := seen[id]; dup {
			continue
		}
		seen[id] = struct{}{}

		label := strings.TrimSpace(labelPart)
		if label == "" {
			label = id
		}
		out = append(out, model.CompanionModelOption{
			ID:    id,
			Label: label,
		})
	}
	return out
}

func cloneModelOptions(in []model.CompanionModelOption) []model.CompanionModelOption {
	out := make([]model.CompanionModelOption, len(in))
	copy(out, in)
	return out
}

// ListAvailableModels discovers selectable companion chat models via `agy models` with a
// 10-minute in-memory cache and a clean built-in fallback list on error or timeout (4s).
// The returned list always prepends the Auto (`id: ""`) entry as the first item.
// The second return value reports the source: "cli", "cache", or "fallback".
func ListAvailableModels(ctx context.Context, agyBin string, forceRefresh bool) ([]model.CompanionModelOption, string) {
	bin := strings.TrimSpace(agyBin)
	if bin == "" {
		bin = "agy"
	}

	now := modelsNow()
	if !forceRefresh {
		modelsCacheMu.Lock()
		entry, ok := modelsCache[bin]
		ttl := modelsCacheTTL
		modelsCacheMu.Unlock()
		if ok && len(entry.models) > 0 && now.Sub(entry.fetchedAt) < ttl {
			return cloneModelOptions(entry.models), "cache"
		}
	}

	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancel := context.WithTimeout(ctx, modelsCmdTimeout)
	defer cancel()

	raw, err := modelsCommandRunner(runCtx, bin)
	if err == nil {
		parsed := ParseAvailableModelsOutput(string(raw))
		if len(parsed) > 0 {
			full := make([]model.CompanionModelOption, 0, 1+len(parsed))
			full = append(full, autoCompanionModelOption)
			full = append(full, parsed...)

			modelsCacheMu.Lock()
			modelsCache[bin] = modelsCacheEntry{
				models:    cloneModelOptions(full),
				fetchedAt: modelsNow(),
			}
			modelsCacheMu.Unlock()

			return full, "cli"
		}
	}

	return DefaultFallbackCompanionModels(), "fallback"
}
