//go:build windows

package state

import (
	"context"
	"encoding/json"
	"os/exec"
	"strings"
)

func collectPlatformHostMetrics(ctx context.Context, snap *ResourceUsageSnapshot) bool {
	psScript := `$os = Get-CimInstance Win32_OperatingSystem; ` +
		`$tot = [math]::Round($os.TotalVisibleMemorySize / 1048576, 1); ` +
		`$free = [math]::Round($os.FreePhysicalMemory / 1048576, 1); ` +
		`$used = [math]::Round($tot - $free, 1); ` +
		`$pct = if ($tot -gt 0) { [math]::Round(($used / $tot) * 100, 1) } else { 0 }; ` +
		`$procs = Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 8 Id,ProcessName,@{N='RSSMB';E={[math]::Round($_.WorkingSet64/1MB,1)}}; ` +
		`$pet = Get-Process | Where-Object { $_.ProcessName -match 'agy-pet|electron|AgyPet' } | Select-Object Id,ProcessName,@{N='RSSMB';E={[math]::Round($_.WorkingSet64/1MB,1)}}; ` +
		`@{ totalGb=$tot; usedGb=$used; memPct=$pct; topMem=@($procs); pet=@($pet) } | ConvertTo-Json -Compress -Depth 3`

	out, err := exec.CommandContext(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", psScript).Output()
	if err != nil {
		return true
	}
	var payload struct {
		TotalGB float64 `json:"totalGb"`
		UsedGB  float64 `json:"usedGb"`
		MemPct  float64 `json:"memPct"`
		TopMem  []struct {
			ID          int     `json:"Id"`
			ProcessName string  `json:"ProcessName"`
			RSSMB       float64 `json:"RSSMB"`
		} `json:"topMem"`
		Pet []struct {
			ID          int     `json:"Id"`
			ProcessName string  `json:"ProcessName"`
			RSSMB       float64 `json:"RSSMB"`
		} `json:"pet"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(string(out))), &payload); err != nil {
		return true
	}
	snap.Host.TotalMemGB = payload.TotalGB
	snap.Host.UsedMemGB = payload.UsedGB
	snap.Host.MemPercent = payload.MemPct
	for _, p := range payload.TopMem {
		snap.Host.TopMemProcs = append(snap.Host.TopMemProcs, ProcessResource{
			PID:   p.ID,
			Name:  p.ProcessName,
			RSSMB: p.RSSMB,
		})
	}
	var totalPetRSS float64
	for _, p := range payload.Pet {
		totalPetRSS += p.RSSMB
		snap.Pet.Processes = append(snap.Pet.Processes, ProcessResource{
			PID:   p.ID,
			Name:  p.ProcessName,
			RSSMB: p.RSSMB,
		})
	}
	snap.Pet.TotalRSSMB = round1(totalPetRSS)
	return true
}
