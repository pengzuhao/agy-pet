package state

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestParsePSAndFormatResourceSummary(t *testing.T) {
	samplePS := `
44137  0.3  28672 /Users/u/agy-pet/daemon/bin/agy-petd /Users/u/agy-pet/daemon/bin/agy-petd --repo-root /Users/u/agy-pet
44150  1.4 148480 /Users/u/agy-pet/app/dist/AgyPet.app/Contents/MacOS/AgyPetApp /Users/u/agy-pet/app/dist/AgyPet.app/Contents/MacOS/AgyPetApp
44147  0.2 524288 /opt/homebrew/bin/Python /Users/u/agy-pet/voice-engine/server.py --port 17389
12345 12.5 2097152 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
`
	petProcs, topMem, topCPU := parsePSOutput(samplePS)
	if len(petProcs) != 3 {
		t.Fatalf("expected 3 pet processes, got %d: %+v", len(petProcs), petProcs)
	}
	if len(topMem) == 0 || topMem[0].Name != "Google Chrome" {
		t.Fatalf("expected Google Chrome as top memory process, got %+v", topMem)
	}
	if len(topCPU) == 0 || topCPU[0].Name != "Google Chrome" {
		t.Fatalf("expected Google Chrome as top CPU process, got %+v", topCPU)
	}

	vmOut := `Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                               10000.
Pages active:                            500000.
Pages wired down:                        200000.
Pages occupied by compressor:            100000.
`
	used := parseVMStatUsedBytes(vmOut)
	if want := uint64(800000 * 16384); used != want {
		t.Fatalf("expected used=%d, got %d", want, used)
	}
	if got := parseSwapUsedMB("total = 2048.00M  used = 768.40M  free = 1279.60M"); got != 768 {
		t.Fatalf("expected swap 768MB, got %d", got)
	}
	if got := parseLoadAvg1m("{ 2.41 2.15 2.04 }"); got != 2.41 {
		t.Fatalf("expected load 2.41, got %v", got)
	}
	availGB, pct := parseDFRoot("Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/disk3s1 488245288 300000000 104857600 62% /\n")
	if availGB != 100.0 || pct != 62 {
		t.Fatalf("expected df 100.0GB / 62%%, got %.1fGB / %d%%", availGB, pct)
	}

	summary := FormatResourceSummary(ResourceUsageSnapshot{
		ReadOnly: true,
		Pet: PetResourceSummary{
			TotalRSSMB:    685.0,
			TotalCPUPct:   1.9,
			TTSStatus:     "ready",
			TTSBackend:    "mlx",
			MetalActiveMB: 1420.0,
			Processes:     petProcs,
		},
		Host: HostResourceSummary{
			TotalMemGB:  36.0,
			UsedMemGB:   24.5,
			MemPercent:  68.1,
			SwapUsedMB:  768,
			LoadAvg1m:   2.41,
			DiskAvailGB: 100.0,
			DiskUsedPct: 62,
			TopMemProcs: topMem,
		},
	})
	for _, want := range []string{"本宠物自身占用：共 685MB 内存", "AgyPetApp(桌面端)", "agy-petd(守护进程)", "voice-engine(语音引擎)", "Metal 显存 1420MB", "内存 24.5/36GB(68%)", "Swap 768MB", "系统盘剩余 100GB(已用62%)", "Google Chrome(2.0GB)"} {
		if !strings.Contains(summary, want) {
			t.Errorf("summary missing %q:\n%s", want, summary)
		}
	}
}

func TestCachedReadOnlyResourcesNonBlocking(t *testing.T) {
	// Reset global cache to verify cold start does not block.
	resCacheMu.Lock()
	resCacheSnap = ResourceUsageSnapshot{}
	resCacheAt = time.Time{}
	resRefreshInFlight = false
	resCacheMu.Unlock()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	start := time.Now()
	_, ok := CachedReadOnlyResources(ctx, "", "sleeping")
	elapsed := time.Since(start)
	if ok {
		t.Fatal("expected cold cache miss initially")
	}
	if elapsed > 100*time.Millisecond {
		t.Fatalf("CachedReadOnlyResources blocked for %v on cold cache", elapsed)
	}

	// Background refresh should populate the cache shortly.
	deadline := time.After(3 * time.Second)
	for {
		if snap, ready := CachedReadOnlyResources(ctx, "", "sleeping"); ready && snap.ReadOnly {
			return
		}
		select {
		case <-deadline:
			t.Fatal("timed out waiting for background resource refresh")
		default:
			time.Sleep(25 * time.Millisecond)
		}
	}
}

func TestFetchTTSHealthAndMetalPeakSummary(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/health" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(`{"backend":"mlx","rssMb":34.2,"metalActiveMb":3620.5,"metalPeakMb":3890.4,"metalCacheMb":96.1}`))
	}))
	defer ts.Close()

	var pet PetResourceSummary
	fetchTTSHealth(context.Background(), ts.URL+"/health", &pet)
	if pet.TTSBackend != "mlx" || pet.VoiceRSSMB != 34.2 || pet.MetalActiveMB != 3620.5 || pet.MetalPeakMB != 3890.4 || pet.MetalCacheMB != 96.1 {
		t.Fatalf("unexpected fetched TTS health metrics: %+v", pet)
	}

	summary := FormatResourceSummary(ResourceUsageSnapshot{
		ReadOnly: true,
		Pet: PetResourceSummary{
			TotalRSSMB:    180.0,
			TotalCPUPct:   1.5,
			TTSStatus:     "ready",
			TTSBackend:    "mlx",
			VoiceRSSMB:    34.2,
			MetalActiveMB: 3620.5,
			MetalPeakMB:   3890.4,
			Processes: []ProcessResource{
				{PID: 100, Name: "Python", Role: "voice-engine(语音引擎)", RSSMB: 34.2, CPUPct: 0.4},
			},
		},
	})
	for _, want := range []string{"进程 RSS 34MB", "Metal 显存 3620MB/峰值 3890MB"} {
		if !strings.Contains(summary, want) {
			t.Errorf("summary missing %q:\n%s", want, summary)
		}
	}

	// Peak Metal memory remains visible even when active Metal drops to 0 after model unload.
	unloadedSummary := FormatResourceSummary(ResourceUsageSnapshot{
		ReadOnly: true,
		Pet: PetResourceSummary{
			TotalRSSMB:    180.0,
			TotalCPUPct:   0.5,
			TTSStatus:     "ready",
			TTSBackend:    "mlx",
			VoiceRSSMB:    34.0,
			MetalActiveMB: 0,
			MetalPeakMB:   3600.0,
			Processes: []ProcessResource{
				{PID: 100, Name: "Python", Role: "voice-engine(语音引擎)", RSSMB: 34.0, CPUPct: 0.1},
			},
		},
	})
	if !strings.Contains(unloadedSummary, "Metal 显存 0MB/峰值 3600MB") {
		t.Errorf("expected unloaded summary to retain Metal peak visibility, got:\n%s", unloadedSummary)
	}
}

func TestClassifyPetProcessIncludesCompanionAntigravityAndBoundsHealthRead(t *testing.T) {
	samplePSWithPPID := `
44137     1  0.3  28672 /Users/u/agy-pet/daemon/bin/agy-petd /Users/u/agy-pet/daemon/bin/agy-petd --repo-root /Users/u/agy-pet
44200 44137  1.2 122880 /Applications/Antigravity.app/Contents/MacOS/antigravity /Applications/Antigravity.app/Contents/MacOS/antigravity -p= --input-format stream-json --output-format stream-json --disable-slash-commands
44201 44200  0.5  65536 /Applications/Antigravity.app/Contents/MacOS/antigravity-helper /Applications/Antigravity.app/Contents/MacOS/antigravity-helper --worker
99999     1  5.0 524288 /Applications/Antigravity.app/Contents/MacOS/Antigravity /Applications/Antigravity.app/Contents/MacOS/Antigravity
`
	petProcs, _, _ := parsePSOutputWithPPID(samplePSWithPPID)
	if len(petProcs) != 3 {
		t.Fatalf("expected agy-petd + 2 antigravity children (excluding unrelated IDE pid 99999), got %d: %+v", len(petProcs), petProcs)
	}
	for _, p := range petProcs {
		if p.PID == 99999 {
			t.Fatalf("unrelated main Antigravity IDE process should not be counted as pet child: %+v", p)
		}
	}

	// Oversized /health response (>64 KiB) must be bounded safely without OOM/panic.
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"backend":"mlx","pad":"` + strings.Repeat("x", 128*1024) + `"}`))
	}))
	defer ts.Close()
	var pet PetResourceSummary
	fetchTTSHealth(context.Background(), ts.URL+"/health", &pet)
}
