package agy

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os/exec"
	"strings"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// QuotaFetcher runs `agy usage --json` and parses it into model.QuotaInfo.
type QuotaFetcher struct {
	agyBin string
	runner func(ctx context.Context) ([]byte, error)
}

// NewQuotaFetcher creates a QuotaFetcher using agyBin (default "agy").
func NewQuotaFetcher(agyBin string) *QuotaFetcher {
	if agyBin == "" {
		agyBin = "agy"
	}
	return &QuotaFetcher{agyBin: agyBin}
}

// SetRunner overrides command execution (for unit tests).
func (f *QuotaFetcher) SetRunner(fn func(ctx context.Context) ([]byte, error)) {
	f.runner = fn
}

// Fetch executes `agy usage --json` and returns normalized QuotaInfo.
func (f *QuotaFetcher) Fetch(ctx context.Context) (model.QuotaInfo, error) {
	runCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()

	var raw []byte
	var err error
	if f.runner != nil {
		raw, err = f.runner(runCtx)
	} else {
		cmd := exec.CommandContext(runCtx, f.agyBin, "usage", "--json")
		raw, err = cmd.Output()
	}
	if err != nil {
		return model.QuotaInfo{
			UpdatedAt: time.Now().UTC().Format(time.RFC3339),
			Summary:   "获取失败",
			Items:     []model.QuotaItem{},
		}, fmt.Errorf("agy usage --json failed: %w", err)
	}
	return ParseQuotaJSON(raw, time.Now().UTC())
}

// ParseQuotaJSON parses flexible JSON outputs from `agy usage --json` into model.QuotaInfo.
func ParseQuotaJSON(raw []byte, now time.Time) (model.QuotaInfo, error) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return model.QuotaInfo{
			UpdatedAt: now.Format(time.RFC3339),
			Summary:   "未知",
			Items:     []model.QuotaItem{},
		}, nil
	}

	var anyVal any
	if err := json.Unmarshal([]byte(trimmed), &anyVal); err != nil {
		return model.QuotaInfo{}, fmt.Errorf("invalid usage json: %w", err)
	}

	var items []model.QuotaItem
	extractQuotaItems(anyVal, "", "", now, &items)

	if items == nil {
		items = []model.QuotaItem{}
	}
	summary := summarizeQuota(items)
	return model.QuotaInfo{
		UpdatedAt: now.Format(time.RFC3339),
		Summary:   summary,
		Items:     items,
	}, nil
}

func extractQuotaItems(v any, groupName string, hintLabel string, now time.Time, out *[]model.QuotaItem) {
	switch node := v.(type) {
	case []any:
		for _, elem := range node {
			extractQuotaItems(elem, groupName, hintLabel, now, out)
		}
	case map[string]any:
		// Check if this object itself looks like a quota item.
		if item, ok := parseSingleQuotaItem(node, groupName, hintLabel, now); ok {
			*out = append(*out, item)
			return
		}
		nextGroup := groupName
		if _, hasBuckets := node["buckets"]; hasBuckets {
			if nameStr, ok := node["name"].(string); ok && strings.TrimSpace(nameStr) != "" {
				nextGroup = strings.TrimSpace(nameStr)
			}
		}
		// Recurse into known collection fields (including command -> data -> groups -> buckets).
		for _, k := range []string{"command", "data", "groups", "items", "windows", "quotas", "buckets", "models", "limits", "usage", "tiers"} {
			if child, exists := node[k]; exists {
				extractQuotaItems(child, nextGroup, "", now, out)
			}
		}
		if len(*out) == 0 {
			for k, child := range node {
				switch child.(type) {
				case map[string]any, []any:
					extractQuotaItems(child, nextGroup, k, now, out)
				}
			}
		}
	}
}

func shortenQuotaGroup(raw string) string {
	g := strings.TrimSpace(raw)
	if g == "" {
		return ""
	}
	lower := strings.ToLower(g)
	switch {
	case strings.Contains(lower, "gemini"):
		return "Gemini"
	case strings.Contains(lower, "claude") && strings.Contains(lower, "gpt"):
		return "Claude/GPT"
	case strings.Contains(lower, "claude"):
		return "Claude"
	case strings.Contains(lower, "gpt"):
		return "GPT"
	default:
		return g
	}
}

func normalizeQuotaWindowLabel(raw string, window string) string {
	lower := strings.ToLower(strings.TrimSpace(raw))
	win := strings.ToLower(strings.TrimSpace(window))
	switch {
	case win == "5h" || strings.Contains(lower, "five hour") || strings.Contains(lower, "5-hour"):
		return "5小时额度"
	case win == "weekly" || strings.Contains(lower, "weekly"):
		return "周额度"
	case win == "daily" || strings.Contains(lower, "daily"):
		return "日额度"
	default:
		return strings.TrimSpace(raw)
	}
}

func parseSingleQuotaItem(m map[string]any, groupName string, hintLabel string, now time.Time) (model.QuotaItem, bool) {
	pct, hasPct := extractPercent(m)
	if !hasPct {
		return model.QuotaItem{}, false
	}
	label := hintLabel
	for _, k := range []string{"label", "name", "window", "model", "tier", "id", "bucket"} {
		if s, ok := m[k].(string); ok && strings.TrimSpace(s) != "" {
			label = strings.TrimSpace(s)
			break
		}
	}
	if label == "" {
		label = "额度"
	}
	shortGroup := shortenQuotaGroup(groupName)
	windowStr, _ := m["window"].(string)
	if shortGroup != "" {
		winLabel := normalizeQuotaWindowLabel(label, windowStr)
		label = shortGroup + " · " + winLabel
	}

	resetAt := ""
	resetTimestamp := ""
	resetIn := ""
	for _, k := range []string{"resetAt", "reset_at", "resetTime", "reset_time", "resetsAt", "resets_at"} {
		if s, ok := m[k].(string); ok && strings.TrimSpace(s) != "" {
			rawReset := strings.TrimSpace(s)
			resetAt, resetTimestamp, resetIn = parseResetTimeDetails(rawReset, now)
			break
		}
	}
	if resetAt == "" && resetIn == "" && pct >= 100 {
		resetIn = "满额未消耗"
	}
	return model.QuotaItem{
		Group:          shortGroup,
		Label:          label,
		Percent:        pct,
		ResetAt:        resetAt,
		ResetTimestamp: resetTimestamp,
		ResetIn:        resetIn,
	}, true
}

func extractPercent(m map[string]any) (int, bool) {
	// Remaining percent directly
	for _, k := range []string{"remainingPercent", "remaining_percent", "remainingFraction", "remaining_fraction", "percent", "percentage"} {
		if f, ok := toFloat(m[k]); ok {
			if strings.Contains(strings.ToLower(k), "fraction") || (f > 0 && f <= 1.0 && strings.Contains(strings.ToLower(k), "remaining")) {
				return clampPct(int(math.Round(f * 100))), true
			}
			return clampPct(int(math.Round(f))), true
		}
	}
	// Used percent -> convert to remaining percent
	for _, k := range []string{"usedPercent", "used_percent", "utilization", "usedFraction", "used_fraction"} {
		if f, ok := toFloat(m[k]); ok {
			if f >= 0 && f <= 1.0 && (strings.Contains(strings.ToLower(k), "fraction") || k == "utilization") {
				return clampPct(int(math.Round((1.0 - f) * 100))), true
			}
			return clampPct(int(math.Round(100.0 - f))), true
		}
	}
	// Remaining + limit
	if rem, ok1 := toFloat(m["remaining"]); ok1 {
		if lim, ok2 := toFloat(m["limit"]); ok2 && lim > 0 {
			return clampPct(int(math.Round(rem / lim * 100))), true
		}
	}
	// Used + limit
	if used, ok1 := toFloat(m["used"]); ok1 {
		if lim, ok2 := toFloat(m["limit"]); ok2 && lim > 0 {
			return clampPct(int(math.Round((1.0 - used/lim) * 100))), true
		}
	}
	return 0, false
}

func toFloat(v any) (float64, bool) {
	switch n := v.(type) {
	case float64:
		return n, true
	case int:
		return float64(n), true
	case json.Number:
		f, err := n.Float64()
		return f, err == nil
	default:
		return 0, false
	}
}

func clampPct(p int) int {
	if p < 0 {
		return 0
	}
	if p > 100 {
		return 100
	}
	return p
}

func parseResetTimeDetails(raw string, now time.Time) (resetAt string, resetTimestamp string, resetIn string) {
	t, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return raw, "", ""
	}
	resetTimestamp = t.UTC().Format(time.RFC3339)
	localNow := now.Local()
	localTarget := t.Local()

	// Format local display time including date when not today
	nowY, nowM, nowD := localNow.Date()
	tgtY, tgtM, tgtD := localTarget.Date()
	tomorrow := localNow.AddDate(0, 0, 1)
	tomY, tomM, tomD := tomorrow.Date()
	switch {
	case nowY == tgtY && nowM == tgtM && nowD == tgtD:
		resetAt = localTarget.Format("15:04")
	case tomY == tgtY && tomM == tgtM && tomD == tgtD:
		resetAt = "明天 " + localTarget.Format("15:04")
	default:
		resetAt = localTarget.Format("01/02 15:04")
	}

	rem := t.Sub(now)
	if rem <= time.Minute {
		resetIn = "即将重置"
	} else {
		totalMin := int(math.Ceil(rem.Minutes()))
		days := totalMin / (24 * 60)
		hours := (totalMin % (24 * 60)) / 60
		mins := totalMin % 60
		switch {
		case days > 0 && hours > 0:
			resetIn = fmt.Sprintf("%d天%d小时后", days, hours)
		case days > 0:
			resetIn = fmt.Sprintf("%d天后", days)
		case hours > 0 && mins > 0:
			resetIn = fmt.Sprintf("%d小时%d分后", hours, mins)
		case hours > 0:
			resetIn = fmt.Sprintf("%d小时后", hours)
		default:
			resetIn = fmt.Sprintf("%d分钟后", mins)
		}
	}
	return resetAt, resetTimestamp, resetIn
}

func summarizeQuota(items []model.QuotaItem) string {
	if len(items) == 0 {
		return "暂无数据"
	}
	minPct := 100
	for _, it := range items {
		if it.Percent < minPct {
			minPct = it.Percent
		}
	}
	switch {
	case minPct >= 60:
		return "充足"
	case minPct >= 25:
		return "适中"
	case minPct > 0:
		return "偏紧"
	default:
		return "已耗尽"
	}
}
