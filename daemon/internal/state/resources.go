package state

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ProcessResource holds read-only CPU/RSS measurements for a single OS process.
type ProcessResource struct {
	PID    int     `json:"pid"`
	Name   string  `json:"name"`
	Role   string  `json:"role,omitempty"`
	CPUPct float64 `json:"cpuPercent"`
	RSSMB  float64 `json:"rssMb"`
}

// PetResourceSummary aggregates AGY-Pet's own running processes plus optional MLX Metal stats.
type PetResourceSummary struct {
	TotalRSSMB    float64           `json:"totalRssMb"`
	TotalCPUPct   float64           `json:"totalCpuPercent"`
	TTSStatus     string            `json:"ttsStatus,omitempty"`
	TTSBackend    string            `json:"ttsBackend,omitempty"`
	VoiceRSSMB    float64           `json:"voiceRssMb,omitempty"`
	MetalActiveMB float64           `json:"metalActiveMb,omitempty"`
	MetalPeakMB   float64           `json:"metalPeakMb,omitempty"`
	MetalCacheMB  float64           `json:"metalCacheMb,omitempty"`
	Processes     []ProcessResource `json:"processes"`
}

// HostResourceSummary holds lightweight read-only macOS memory, swap, load, disk, and top-process stats.
type HostResourceSummary struct {
	TotalMemGB   float64           `json:"totalMemGb,omitempty"`
	UsedMemGB    float64           `json:"usedMemGb,omitempty"`
	MemPercent   float64           `json:"memPercent,omitempty"`
	SwapUsedMB   int               `json:"swapUsedMb,omitempty"`
	LoadAvg1m    float64           `json:"loadAvg1m,omitempty"`
	DiskAvailGB  float64           `json:"diskAvailGb,omitempty"`
	DiskUsedPct  int               `json:"diskUsedPercent,omitempty"`
	TopMemProcs  []ProcessResource `json:"topMemProcs,omitempty"`
	TopCPUProcs  []ProcessResource `json:"topCpuProcs,omitempty"`
}

// ResourceUsageSnapshot is returned by GET /api/system/resources and injected into CompanionBrain context.
type ResourceUsageSnapshot struct {
	CollectedAt time.Time           `json:"collectedAt"`
	ReadOnly    bool                `json:"readOnly"`
	Pet         PetResourceSummary  `json:"pet"`
	Host        HostResourceSummary `json:"host"`
}

var (
	resCacheMu         sync.Mutex
	resCacheSnap       ResourceUsageSnapshot
	resCacheAt         time.Time
	resRefreshInFlight bool
)

const resourceCacheTTL = 5 * time.Second

// CachedReadOnlyResources returns the latest cached ResourceUsageSnapshot immediately
// without blocking on external subprocess probes. When the cache is empty or stale, it
// triggers a single-flight background refresh bounded by ctx so hot paths (such as voice
// input -> CompanionBrain) never pay synchronous fork/exec latency.
func CachedReadOnlyResources(ctx context.Context, ttsBaseURL, ttsStatus string) (ResourceUsageSnapshot, bool) {
	resCacheMu.Lock()
	snap := resCacheSnap
	hasSnap := !resCacheAt.IsZero()
	fresh := hasSnap && time.Since(resCacheAt) < resourceCacheTTL
	shouldRefresh := !fresh && !resRefreshInFlight
	if shouldRefresh {
		resRefreshInFlight = true
	}
	resCacheMu.Unlock()

	if shouldRefresh {
		if ctx == nil {
			ctx = context.Background()
		}
		go func(parent context.Context, url, status string) {
			defer func() {
				resCacheMu.Lock()
				resRefreshInFlight = false
				resCacheMu.Unlock()
			}()
			if parent.Err() != nil {
				return
			}
			_ = collectReadOnlyResourcesFresh(parent, url, status)
		}(ctx, ttsBaseURL, ttsStatus)
	}
	return snap, hasSnap
}

// CollectReadOnlyResources gathers live read-only process and host metrics via standard macOS
// read-only utilities (ps, sysctl, vm_stat, df) and optional local TTS /health, cached for 5s.
func CollectReadOnlyResources(ctx context.Context, ttsBaseURL, ttsStatus string) ResourceUsageSnapshot {
	resCacheMu.Lock()
	if !resCacheAt.IsZero() && time.Since(resCacheAt) < resourceCacheTTL {
		snap := resCacheSnap
		resCacheMu.Unlock()
		return snap
	}
	resCacheMu.Unlock()
	return collectReadOnlyResourcesFresh(ctx, ttsBaseURL, ttsStatus)
}

func collectReadOnlyResourcesFresh(ctx context.Context, ttsBaseURL, ttsStatus string) ResourceUsageSnapshot {
	if ctx == nil {
		ctx = context.Background()
	}
	probeCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()

	snap := ResourceUsageSnapshot{
		CollectedAt: time.Now(),
		ReadOnly:    true,
		Pet: PetResourceSummary{
			TTSStatus: ttsStatus,
			Processes: []ProcessResource{},
		},
	}

	if collectPlatformHostMetrics(probeCtx, &snap) {
		resCacheMu.Lock()
		resCacheSnap = snap
		resCacheAt = time.Now()
		resCacheMu.Unlock()
		return snap
	}

	var (
		mu sync.Mutex
		wg sync.WaitGroup
	)

	wg.Add(5)

	go func() {
		defer wg.Done()
		if out, err := exec.CommandContext(probeCtx, "ps", "-axo", "pid=,ppid=,pcpu=,rss=,ucomm=,args=").Output(); err == nil {
			petProcs, topMem, topCPU := parsePSOutputWithPPID(string(out))
			var totalRSS, totalCPU float64
			for _, p := range petProcs {
				totalRSS += p.RSSMB
				totalCPU += p.CPUPct
			}
			mu.Lock()
			snap.Pet.Processes = petProcs
			snap.Pet.TotalRSSMB = round1(totalRSS)
			snap.Pet.TotalCPUPct = round1(totalCPU)
			snap.Host.TopMemProcs = topMem
			snap.Host.TopCPUProcs = topCPU
			mu.Unlock()
		}
	}()

	go func() {
		defer wg.Done()
		if totalBytes := readSysctlUint64(probeCtx, "hw.memsize"); totalBytes > 0 {
			totalGB := round1(float64(totalBytes) / (1024 * 1024 * 1024))
			var usedGB, memPct float64
			if out, err := exec.CommandContext(probeCtx, "vm_stat").Output(); err == nil {
				usedBytes := parseVMStatUsedBytes(string(out))
				if usedBytes > 0 && usedBytes <= totalBytes {
					usedGB = round1(float64(usedBytes) / (1024 * 1024 * 1024))
					memPct = round1(float64(usedBytes) * 100.0 / float64(totalBytes))
				}
			}
			mu.Lock()
			snap.Host.TotalMemGB = totalGB
			snap.Host.UsedMemGB = usedGB
			snap.Host.MemPercent = memPct
			mu.Unlock()
		}
	}()

	go func() {
		defer wg.Done()
		if out, err := exec.CommandContext(probeCtx, "sysctl", "-n", "vm.swapusage").Output(); err == nil {
			swapMB := parseSwapUsedMB(string(out))
			mu.Lock()
			snap.Host.SwapUsedMB = swapMB
			mu.Unlock()
		}
	}()

	go func() {
		defer wg.Done()
		if out, err := exec.CommandContext(probeCtx, "sysctl", "-n", "vm.loadavg").Output(); err == nil {
			load1m := parseLoadAvg1m(string(out))
			mu.Lock()
			snap.Host.LoadAvg1m = load1m
			mu.Unlock()
		}
	}()

	go func() {
		defer wg.Done()
		if out, err := exec.CommandContext(probeCtx, "df", "-k", "/").Output(); err == nil {
			availGB, usedPct := parseDFRoot(string(out))
			mu.Lock()
			snap.Host.DiskAvailGB = availGB
			snap.Host.DiskUsedPct = usedPct
			mu.Unlock()
		}
	}()

	if strings.TrimSpace(ttsBaseURL) != "" && ttsStatus != "sleeping" && ttsStatus != "disabled" {
		wg.Add(1)
		go func() {
			defer wg.Done()
			var petCopy PetResourceSummary
			fetchTTSHealth(probeCtx, strings.TrimRight(ttsBaseURL, "/")+"/health", &petCopy)
			mu.Lock()
			snap.Pet.TTSBackend = petCopy.TTSBackend
			snap.Pet.VoiceRSSMB = petCopy.VoiceRSSMB
			snap.Pet.MetalActiveMB = petCopy.MetalActiveMB
			snap.Pet.MetalPeakMB = petCopy.MetalPeakMB
			snap.Pet.MetalCacheMB = petCopy.MetalCacheMB
			mu.Unlock()
		}()
	}

	wg.Wait()

	resCacheMu.Lock()
	resCacheSnap = snap
	resCacheAt = time.Now()
	resCacheMu.Unlock()
	return snap
}

// FormatResourceSummary formats ResourceUsageSnapshot into a concise Chinese summary
// suitable for injecting directly into CompanionBrain's real-time system status prompt.
func FormatResourceSummary(s ResourceUsageSnapshot) string {
	var parts []string

	if len(s.Pet.Processes) > 0 {
		var procBits []string
		for _, p := range s.Pet.Processes {
			label := p.Role
			if label == "" {
				label = p.Name
			}
			procBits = append(procBits, fmt.Sprintf("%s %.0fMB/CPU %.1f%%", label, p.RSSMB, p.CPUPct))
		}
		ttsBit := ""
		if s.Pet.TTSStatus != "" {
			if s.Pet.MetalActiveMB > 0 || s.Pet.MetalPeakMB > 0 {
				var detailBits []string
				if s.Pet.TTSBackend != "" {
					detailBits = append(detailBits, s.Pet.TTSBackend)
				}
				if s.Pet.VoiceRSSMB > 0 {
					detailBits = append(detailBits, fmt.Sprintf("进程 RSS %.0fMB", s.Pet.VoiceRSSMB))
				}
				if s.Pet.MetalPeakMB > 0 {
					detailBits = append(detailBits, fmt.Sprintf("Metal 显存 %.0fMB/峰值 %.0fMB", s.Pet.MetalActiveMB, s.Pet.MetalPeakMB))
				} else {
					detailBits = append(detailBits, fmt.Sprintf("Metal 显存 %.0fMB", s.Pet.MetalActiveMB))
				}
				ttsBit = fmt.Sprintf("，TTS %s(%s)", s.Pet.TTSStatus, strings.Join(detailBits, "，"))
			} else {
				ttsBit = fmt.Sprintf("，TTS 状态:%s", s.Pet.TTSStatus)
			}
		}
		parts = append(parts, fmt.Sprintf("本宠物自身占用：共 %.0fMB 内存、CPU %.1f%%（%s%s）",
			s.Pet.TotalRSSMB, s.Pet.TotalCPUPct, strings.Join(procBits, " + "), ttsBit))
	} else if s.Pet.TTSStatus != "" {
		parts = append(parts, fmt.Sprintf("本宠物 TTS 状态：%s", s.Pet.TTSStatus))
	}

	var hostBits []string
	if s.Host.TotalMemGB > 0 && s.Host.UsedMemGB > 0 {
		hostBits = append(hostBits, fmt.Sprintf("内存 %.1f/%.0fGB(%.0f%%)", s.Host.UsedMemGB, s.Host.TotalMemGB, s.Host.MemPercent))
	}
	if s.Host.SwapUsedMB > 0 {
		hostBits = append(hostBits, fmt.Sprintf("Swap %dMB", s.Host.SwapUsedMB))
	}
	if s.Host.LoadAvg1m > 0 {
		hostBits = append(hostBits, fmt.Sprintf("1分钟负载 %.2f", s.Host.LoadAvg1m))
	}
	if s.Host.DiskAvailGB > 0 {
		hostBits = append(hostBits, fmt.Sprintf("系统盘剩余 %.0fGB(已用%d%%)", s.Host.DiskAvailGB, s.Host.DiskUsedPct))
	}
	if len(hostBits) > 0 {
		parts = append(parts, "本机实时资源："+strings.Join(hostBits, "，"))
	}

	if len(s.Host.TopMemProcs) > 0 {
		var topBits []string
		for _, p := range s.Host.TopMemProcs {
			if p.RSSMB >= 1024 {
				topBits = append(topBits, fmt.Sprintf("%s(%.1fGB)", p.Name, p.RSSMB/1024.0))
			} else {
				topBits = append(topBits, fmt.Sprintf("%s(%.0fMB)", p.Name, p.RSSMB))
			}
		}
		parts = append(parts, "内存占用前3："+strings.Join(topBits, "、"))
	}

	return strings.Join(parts, "；")
}

type parsedPSRow struct {
	pid    int
	ppid   int
	cpuPct float64
	rssMB  float64
	comm   string
	args   string
}

func parsePSOutput(raw string) (petProcs []ProcessResource, topMem []ProcessResource, topCPU []ProcessResource) {
	return parsePSRows(raw, false)
}

func parsePSOutputWithPPID(raw string) (petProcs []ProcessResource, topMem []ProcessResource, topCPU []ProcessResource) {
	return parsePSRows(raw, true)
}

func parsePSRows(raw string, hasPPID bool) (petProcs []ProcessResource, topMem []ProcessResource, topCPU []ProcessResource) {
	minFields := 4
	if hasPPID {
		minFields = 5
	}
	rows := make([]parsedPSRow, 0, 64)
	parentOf := make(map[int]int)
	petDaemonPIDs := make(map[int]bool)

	scanner := bufio.NewScanner(strings.NewReader(raw))
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < minFields {
			continue
		}
		pid, err := strconv.Atoi(fields[0])
		if err != nil {
			continue
		}
		idx := 1
		ppid := 0
		if hasPPID {
			ppid, err = strconv.Atoi(fields[idx])
			if err != nil {
				continue
			}
			idx++
		}
		cpuPct, err := strconv.ParseFloat(fields[idx], 64)
		if err != nil {
			continue
		}
		rssKB, err := strconv.ParseFloat(fields[idx+1], 64)
		if err != nil {
			continue
		}
		comm := filepath.Base(fields[idx+2])
		args := strings.Join(fields[idx+3:], " ")
		rssMB := round1(rssKB / 1024.0)

		rows = append(rows, parsedPSRow{
			pid:    pid,
			ppid:   ppid,
			cpuPct: cpuPct,
			rssMB:  rssMB,
			comm:   comm,
			args:   args,
		})
		if hasPPID {
			parentOf[pid] = ppid
			if classifyPetProcess(comm, args) == "agy-petd(守护进程)" {
				petDaemonPIDs[pid] = true
			}
		}
	}

	isDescendantOfPetDaemon := func(pid int) bool {
		if !hasPPID || len(petDaemonPIDs) == 0 {
			return false
		}
		cur := parentOf[pid]
		for depth := 0; depth < 16 && cur > 1; depth++ {
			if petDaemonPIDs[cur] {
				return true
			}
			next, ok := parentOf[cur]
			if !ok || next == cur {
				break
			}
			cur = next
		}
		return false
	}

	allByNameMem := make(map[string]ProcessResource)
	allByNameCPU := make(map[string]ProcessResource)
	for _, r := range rows {
		role := classifyPetProcess(r.comm, r.args)
		if role == "" && isDescendantOfPetDaemon(r.pid) && isCompanionAntigravityProcess(strings.ToLower(r.comm), strings.ToLower(r.args)) {
			role = "antigravity(伴侣进程)"
		}
		if role != "" {
			petProcs = append(petProcs, ProcessResource{
				PID:    r.pid,
				Name:   r.comm,
				Role:   role,
				CPUPct: round1(r.cpuPct),
				RSSMB:  r.rssMB,
			})
		}

		// Aggregate host top processes by clean executable name for readability.
		displayName := friendlyProcName(r.comm, r.args)
		aggM := allByNameMem[displayName]
		aggM.Name = displayName
		aggM.RSSMB = round1(aggM.RSSMB + r.rssMB)
		aggM.CPUPct = round1(aggM.CPUPct + r.cpuPct)
		if aggM.PID == 0 {
			aggM.PID = r.pid
		}
		allByNameMem[displayName] = aggM
		allByNameCPU[displayName] = aggM
	}

	sort.Slice(petProcs, func(i, j int) bool { return petProcs[i].RSSMB > petProcs[j].RSSMB })

	memList := make([]ProcessResource, 0, len(allByNameMem))
	for _, p := range allByNameMem {
		if p.RSSMB > 0 {
			memList = append(memList, p)
		}
	}
	sort.Slice(memList, func(i, j int) bool { return memList[i].RSSMB > memList[j].RSSMB })
	if len(memList) > 3 {
		memList = memList[:3]
	}

	cpuList := make([]ProcessResource, 0, len(allByNameCPU))
	for _, p := range allByNameCPU {
		if p.CPUPct >= 0.5 {
			cpuList = append(cpuList, p)
		}
	}
	sort.Slice(cpuList, func(i, j int) bool { return cpuList[i].CPUPct > cpuList[j].CPUPct })
	if len(cpuList) > 3 {
		cpuList = cpuList[:3]
	}

	return petProcs, memList, cpuList
}

func isCompanionAntigravityProcess(lowerComm, lowerArgs string) bool {
	return lowerComm == "agy" ||
		strings.Contains(lowerComm, "antigravity") ||
		strings.Contains(lowerArgs, "antigravity") ||
		strings.Contains(lowerArgs, "/.gemini/bin/agy")
}

func classifyPetProcess(comm, args string) string {
	lowerComm := strings.ToLower(comm)
	lowerArgs := strings.ToLower(args)
	switch {
	case lowerComm == "agypetapp" || strings.Contains(lowerArgs, "agypet.app/contents/macos/agypetapp"):
		return "AgyPetApp(桌面端)"
	case lowerComm == "agy-petd" || strings.Contains(lowerArgs, "/agy-petd"):
		return "agy-petd(守护进程)"
	case strings.Contains(lowerArgs, "voice-engine/server.py"):
		return "voice-engine(语音引擎)"
	case isCompanionAntigravityProcess(lowerComm, lowerArgs) &&
		(strings.Contains(lowerArgs, "stream-json") || strings.Contains(lowerArgs, "--disable-slash-commands")):
		return "antigravity(伴侣进程)"
	default:
		return ""
	}
}

func friendlyProcName(comm, args string) string {
	if strings.Contains(args, "voice-engine/server.py") {
		return "AGY-Pet voice-engine"
	}
	if strings.Contains(args, "AgyPet.app") {
		return "AgyPetApp"
	}
	if strings.Contains(args, "Google Chrome") {
		return "Google Chrome"
	}
	if strings.Contains(args, "Antigravity.app") || strings.Contains(args, "/.gemini/bin/agy") {
		return "Antigravity"
	}
	// Extract macOS .app bundle name from full command line when available (e.g. /Applications/Feishu.app/... -> Feishu).
	if idx := strings.Index(args, ".app/"); idx > 0 {
		prefix := args[:idx]
		if slash := strings.LastIndex(prefix, "/"); slash >= 0 {
			if appName := strings.TrimSpace(prefix[slash+1:]); appName != "" {
				return appName
			}
		}
	}
	if args != "" {
		first := strings.Fields(args)[0]
		if base := filepath.Base(first); base != "" && base != "." && base != "/" {
			return base
		}
	}
	return comm
}

func readSysctlUint64(ctx context.Context, key string) uint64 {
	out, err := exec.CommandContext(ctx, "sysctl", "-n", key).Output()
	if err != nil {
		return 0
	}
	v, _ := strconv.ParseUint(strings.TrimSpace(string(out)), 10, 64)
	return v
}

func parseVMStatUsedBytes(raw string) uint64 {
	pageSize := uint64(16384)
	var active, wired, compressed uint64
	scanner := bufio.NewScanner(strings.NewReader(raw))
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if strings.Contains(line, "page size of") {
			for _, f := range strings.Fields(line) {
				if n, err := strconv.ParseUint(f, 10, 64); err == nil && n >= 4096 {
					pageSize = n
					break
				}
			}
			continue
		}
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			continue
		}
		n, err := strconv.ParseUint(strings.TrimRight(strings.TrimSpace(v), "."), 10, 64)
		if err != nil {
			continue
		}
		switch strings.TrimSpace(k) {
		case "Pages active":
			active = n
		case "Pages wired down":
			wired = n
		case "Pages occupied by compressor":
			compressed = n
		}
	}
	return (active + wired + compressed) * pageSize
}

func parseSwapUsedMB(raw string) int {
	// Example: total = 2048.00M  used = 512.50M  free = 1535.50M  (encrypted)
	idx := strings.Index(raw, "used =")
	if idx < 0 {
		return 0
	}
	rest := strings.TrimSpace(raw[idx+len("used ="):])
	fields := strings.Fields(rest)
	if len(fields) == 0 {
		return 0
	}
	tok := fields[0]
	mult := 1.0
	if strings.HasSuffix(tok, "G") {
		mult = 1024.0
		tok = strings.TrimSuffix(tok, "G")
	} else if strings.HasSuffix(tok, "M") {
		tok = strings.TrimSuffix(tok, "M")
	} else if strings.HasSuffix(tok, "K") {
		mult = 1.0 / 1024.0
		tok = strings.TrimSuffix(tok, "K")
	}
	v, err := strconv.ParseFloat(tok, 64)
	if err != nil {
		return 0
	}
	return int(math.Round(v * mult))
}

func parseLoadAvg1m(raw string) float64 {
	// Example: { 2.41 2.15 2.04 }
	cleaned := strings.Trim(strings.TrimSpace(raw), "{}")
	fields := strings.Fields(cleaned)
	if len(fields) == 0 {
		return 0
	}
	v, _ := strconv.ParseFloat(fields[0], 64)
	return round2(v)
}

func parseDFRoot(raw string) (availGB float64, usedPct int) {
	lines := strings.Split(strings.TrimSpace(raw), "\n")
	if len(lines) < 2 {
		return 0, 0
	}
	fields := strings.Fields(lines[len(lines)-1])
	if len(fields) < 5 {
		return 0, 0
	}
	availKB, _ := strconv.ParseFloat(fields[3], 64)
	pctStr := strings.TrimSuffix(fields[4], "%")
	pct, _ := strconv.Atoi(pctStr)
	return round1(availKB / (1024 * 1024)), pct
}

func fetchTTSHealth(ctx context.Context, url string, pet *PetResourceSummary) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return
	}
	client := &http.Client{Timeout: 600 * time.Millisecond}
	resp, err := client.Do(req)
	if err != nil {
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return
	}
	var payload struct {
		Backend       string  `json:"backend"`
		RSSMB         float64 `json:"rssMb"`
		MetalActiveMB float64 `json:"metalActiveMb"`
		MetalPeakMB   float64 `json:"metalPeakMb"`
		MetalCacheMB  float64 `json:"metalCacheMb"`
	}
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 64*1024))
	if err == nil && json.Unmarshal(raw, &payload) == nil {
		pet.TTSBackend = payload.Backend
		pet.VoiceRSSMB = round1(payload.RSSMB)
		pet.MetalActiveMB = round1(payload.MetalActiveMB)
		pet.MetalPeakMB = round1(payload.MetalPeakMB)
		pet.MetalCacheMB = round1(payload.MetalCacheMB)
	}
}

func round1(v float64) float64 { return math.Round(v*10) / 10 }
func round2(v float64) float64 { return math.Round(v*100) / 100 }
