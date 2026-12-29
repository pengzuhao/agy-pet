package audio

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"
)

func TestCachePutEvictAndCueLookup(t *testing.T) {
	t.Setenv("AGY_PET_TTS_CACHE_DIR", "off")
	root := t.TempDir()
	t.Setenv("AGY_PET_DATA_DIR", root)
	t.Setenv("AGY_PET_VOICE_DATA_DIR", "")
	cuesDir := filepath.Join(root, "voice-engine", "cues")
	if err := os.MkdirAll(cuesDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cuesDir, "meow.wav"), []byte("RIFF-MEOW"), 0o644); err != nil {
		t.Fatal(err)
	}

	cache := NewCache(2, root)
	id1 := cache.Put([]byte("WAV1"))
	id2 := cache.Put([]byte("WAV2"))
	id3 := cache.Put([]byte("WAV3"))

	if _, ok := cache.Get(id1); ok {
		t.Fatalf("expected oldest item %s to be evicted", id1)
	}
	if got, ok := cache.Get(id2 + ".wav"); !ok || string(got) != "WAV2" {
		t.Fatalf("expected WAV2, got %q (ok=%v)", got, ok)
	}
	if got, ok := cache.Get(id3); !ok || string(got) != "WAV3" {
		t.Fatalf("expected WAV3, got %q (ok=%v)", got, ok)
	}

	if got, ok := cache.Get("meow.wav"); !ok || string(got) != "RIFF-MEOW" {
		t.Fatalf("expected cue meow.wav, got %q (ok=%v)", got, ok)
	}
	if got, ok := cache.Get("cue-meow.wav"); !ok || string(got) != "RIFF-MEOW" {
		t.Fatalf("expected cue-meow.wav, got %q (ok=%v)", got, ok)
	}
	if _, ok := cache.Get("../etc/passwd"); ok {
		t.Fatalf("path traversal should be rejected")
	}

	// Per-voice semantic cue resolution + healing_loli -> mochi_moe alias + fallback
	mochiDir := filepath.Join(cuesDir, "mochi_moe")
	if err := os.MkdirAll(mochiDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(mochiDir, "pet.wav"), []byte("RIFF-MOCHI-PET"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Legacy alias meow + legacy voice healing_loli transparently resolves to mochi_moe/pet.wav!
	if url := cache.CueURLForVoice("meow", "healing_loli"); url != "/audio/cue-mochi_moe--pet.wav" {
		t.Fatalf("unexpected voice cue url: %s", url)
	}
	if got, ok := cache.Get("cue-mochi_moe--pet.wav"); !ok || string(got) != "RIFF-MOCHI-PET" {
		t.Fatalf("expected voice-specific cue wav, got %q (ok=%v)", got, ok)
	}
	if url := cache.CueURLForVoice("pet", "lazy_oneesan"); url != "/audio/meow.wav" {
		t.Fatalf("expected root meow.wav fallback for voice without override, got %s", url)
	}
	if url := cache.CueURLForVoice("meow", "../evil"); url != "/audio/meow.wav" {
		t.Fatalf("expected traversal voiceId to fall back safely, got %s", url)
	}

	// Deterministic L0 TTS cache key + eviction cleanup when disk cache disabled
	ttsID1 := cache.PutTTS("k1", []byte("TTS-1"))
	if gotID, ok := cache.GetTTS("k1"); !ok || gotID != ttsID1 {
		t.Fatalf("expected k1 -> %s, got %s (ok=%v)", ttsID1, gotID, ok)
	}
	_ = cache.PutTTS("k2", []byte("TTS-2"))
	_ = cache.PutTTS("k3", []byte("TTS-3"))
	if _, ok := cache.GetTTS("k1"); ok {
		t.Fatalf("expected evicted L0 TTS key k1 to miss when disk cache is off")
	}
}

func TestL1DiskCachePersistenceLatencyAndLRUEviction(t *testing.T) {
	diskDir := t.TempDir()
	t.Setenv("AGY_PET_TTS_CACHE_DIR", diskDir)

	key1 := "mochi_moe|happy|今天写代码辛苦啦|v2"
	key2 := "neko_sweet|tsundere|哼才不是为了你呢|v2"
	key3 := "cool_queen|neutral|嗯我在听|v2"

	payload1 := []byte("RIFF-PAYLOAD-ONE-0123456789")   // 27 bytes
	payload2 := []byte("RIFF-PAYLOAD-TWO-0123456789")   // 27 bytes
	payload3 := []byte("RIFF-PAYLOAD-THREE-0123456789") // 29 bytes

	// 1) Write with Cache instance #1
	c1 := NewCache(2, "")
	c1.SetDiskCache(diskDir, 60) // fits 2 files (54 bytes), forces eviction on 3rd
	c1.PutTTS(key1, payload1)
	c1.FlushDisk()
	time.Sleep(15 * time.Millisecond)
	c1.PutTTS(key2, payload2)
	c1.FlushDisk()

	// 2) Cold Cache instance #2 (empty L0 memory) hits L1 disk in <15ms and updates LRU mtime of key1
	c2 := NewCache(4, "")
	c2.SetDiskCache(diskDir, 60)

	time.Sleep(15 * time.Millisecond)
	start := time.Now()
	id1, ok := c2.GetTTS(key1)
	elapsed := time.Since(start)
	if !ok {
		t.Fatalf("expected L1 disk cache hit for key1")
	}
	if elapsed > 15*time.Millisecond {
		t.Fatalf("expected L1 disk hit <15ms, took %v", elapsed)
	}
	got1, exists := c2.Get(id1)
	if !exists || string(got1) != string(payload1) {
		t.Fatalf("unexpected L1 payload for key1: %q", got1)
	}

	// 3) Put key3 -> total would exceed 60 bytes -> key2 (least recently used!) must be evicted, key1 survives!
	time.Sleep(15 * time.Millisecond)
	c2.PutTTS(key3, payload3)
	c2.FlushDisk()

	c3 := NewCache(4, "")
	c3.SetDiskCache(diskDir, 60)
	if _, ok := c3.GetTTS(key2); ok {
		t.Fatalf("expected LRU-evicted key2 to miss on cold cache")
	}
	if _, ok := c3.GetTTS(key1); !ok {
		t.Fatalf("expected recently touched key1 to survive LRU eviction")
	}
	if _, ok := c3.GetTTS(key3); !ok {
		t.Fatalf("expected newest key3 to exist in L1 disk cache")
	}
}

func TestSemanticCueVariantAntiRepeatRotation(t *testing.T) {
	t.Setenv("AGY_PET_TTS_CACHE_DIR", "off")
	root := t.TempDir()
	t.Setenv("AGY_PET_DATA_DIR", root)
	t.Setenv("AGY_PET_VOICE_DATA_DIR", "")
	voiceDir := filepath.Join(root, "voice-engine", "cues", "neko_sweet")
	if err := os.MkdirAll(voiceDir, 0o755); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(voiceDir, "pet_1.wav"), []byte("PET1"), 0o644)
	_ = os.WriteFile(filepath.Join(voiceDir, "pet_2.wav"), []byte("PET2"), 0o644)
	_ = os.WriteFile(filepath.Join(voiceDir, "poke_burst.wav"), []byte("BURST"), 0o644)
	_ = os.WriteFile(filepath.Join(voiceDir, "jealous.wav"), []byte("JEALOUS"), 0o644)

	cache := NewCache(8, root)

	// 12 consecutive pet calls must rotate between pet_1 and pet_2 without back-to-back repeats.
	prev := ""
	seen1, seen2 := false, false
	for i := 0; i < 12; i++ {
		u := cache.CueURLForVoice("pet", "neko_sweet")
		if u == prev {
			t.Fatalf("iteration %d repeated same variant %s", i, u)
		}
		if strings.HasSuffix(u, "pet_1.wav") {
			seen1 = true
		} else if strings.HasSuffix(u, "pet_2.wav") {
			seen2 = true
		} else {
			t.Fatalf("unexpected variant URL: %s", u)
		}
		prev = u
	}
	if !seen1 || !seen2 {
		t.Fatalf("expected both pet_1 and pet_2 variants to be played (seen1=%v seen2=%v)", seen1, seen2)
	}

	// Legacy alias "meow" should also resolve into pet_* variants!
	uMeow := cache.CueURLForVoice("meow", "neko_sweet")
	if !strings.Contains(uMeow, "--pet_") {
		t.Fatalf("expected legacy alias meow -> pet_* variant, got %s", uMeow)
	}

	// poke_burst and jealous are distinct semantic slots!
	if u := cache.CueURLForVoice("poke_burst", "neko_sweet"); u != "/audio/cue-neko_sweet--poke_burst.wav" {
		t.Fatalf("unexpected poke_burst URL: %s", u)
	}
	if u := cache.CueURLForVoice("jealous", "neko_sweet"); u != "/audio/cue-neko_sweet--jealous.wav" {
		t.Fatalf("unexpected jealous URL: %s", u)
	}
	if u := cache.CueURLForVoice("hiss", "neko_sweet"); u != "/audio/cue-neko_sweet--jealous.wav" {
		t.Fatalf("expected legacy hiss -> jealous.wav, got %s", u)
	}
}

func TestRandomTTSAudioIDsAreUnpredictableHex(t *testing.T) {
	t.Setenv("AGY_PET_TTS_CACHE_DIR", "off")
	cache := NewCache(16, "")
	defer cache.Close()

	hexIDRe := regexp.MustCompile(`^tts-[0-9a-f]{32}$`)
	seen := make(map[string]bool)
	for i := 0; i < 8; i++ {
		id := cache.Put([]byte("RIFF-WAV"))
		if !hexIDRe.MatchString(id) {
			t.Fatalf("expected random 128-bit hex TTS ID matching ^tts-[0-9a-f]{32}$, got %q", id)
		}
		if seen[id] {
			t.Fatalf("duplicate random TTS ID generated: %q", id)
		}
		seen[id] = true
	}
	ttsID := cache.PutTTS("random-key-1", []byte("RIFF-TTS"))
	if !hexIDRe.MatchString(ttsID) {
		t.Fatalf("expected PutTTS random 128-bit hex ID, got %q", ttsID)
	}
}

func TestVoiceDataCuesDirOverridesMinimalBundleCuesDir(t *testing.T) {
	t.Setenv("AGY_PET_TTS_CACHE_DIR", "off")
	bundleRoot := t.TempDir()
	dataDir := t.TempDir()
	t.Setenv("AGY_PET_DATA_DIR", dataDir)
	t.Setenv("AGY_PET_VOICE_DATA_DIR", "")

	bundleCues := filepath.Join(bundleRoot, "voice-engine", "cues")
	if err := os.MkdirAll(filepath.Join(bundleCues, "neko_sweet"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bundleCues, "error.wav"), []byte("RIFF-NEKO-ERROR"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(bundleCues, "neko_sweet", "error.wav"), []byte("RIFF-NEKO-ERROR"), 0o644); err != nil {
		t.Fatal(err)
	}

	lazyDir := filepath.Join(dataDir, "voice-data", "cues", "lazy_oneesan")
	if err := os.MkdirAll(lazyDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(lazyDir, "error.wav"), []byte("RIFF-LAZY-ERROR"), 0o644); err != nil {
		t.Fatal(err)
	}

	cache := NewCache(8, bundleRoot)
	defer cache.Close()

	if url := cache.CueURLForVoice("error", "lazy_oneesan"); url != "/audio/cue-lazy_oneesan--error.wav" {
		t.Fatalf("expected lazy_oneesan cue URL from voice-data, got %s", url)
	}
	got, ok := cache.Get("cue-lazy_oneesan--error.wav")
	if !ok || string(got) != "RIFF-LAZY-ERROR" {
		t.Fatalf("expected RIFF-LAZY-ERROR, got %q (ok=%v)", got, ok)
	}

	if url := cache.CueURLForVoice("error", "neko_sweet"); url != "/audio/cue-neko_sweet--error.wav" {
		t.Fatalf("expected neko_sweet cue URL from bundle fallback, got %s", url)
	}
	gotNeko, ok := cache.Get("cue-neko_sweet--error.wav")
	if !ok || string(gotNeko) != "RIFF-NEKO-ERROR" {
		t.Fatalf("expected RIFF-NEKO-ERROR, got %q (ok=%v)", gotNeko, ok)
	}
}
