package audio

import (
	crand "crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
	"github.com/pengzuhao/agy-pet/daemon/internal/voices"
)

const (
	// DefaultDiskCacheMaxBytes is the default 200 MB cap for the L1 persistent disk TTS cache.
	DefaultDiskCacheMaxBytes int64 = 200 * 1024 * 1024
)

var safeIDPattern = regexp.MustCompile(`^[a-zA-Z0-9_-]+$`)

type diskWriteJob struct {
	dir      string
	maxBytes int64
	cacheKey string
	wav      []byte
	done     chan struct{}
}

// Cache stores recently synthesized WAV files in L0 memory + L1 persistent disk LRU cache,
// and resolves semantic cue WAVs with variant rotation from <repoRoot>/voice-engine/cues/.
type Cache struct {
	mu             sync.RWMutex
	diskMu         sync.Mutex
	maxSize        int
	order          []string
	items          map[string][]byte
	ttsKeys        map[string]string
	cuesDirs       []string
	diskDir        string
	diskMaxBytes   int64
	lastCueVariant map[string]string
	seq            atomic.Uint64

	diskStateMu  sync.Mutex
	diskWriteCh  chan diskWriteJob
	diskStarted  bool
	diskClosed   bool
	diskWorkerWG sync.WaitGroup
}

// DefaultDiskCacheDir resolves the L1 TTS disk cache directory.
// Respects AGY_PET_TTS_CACHE_DIR (set to "off" or "none" to disable disk caching);
// defaults to ~/.cache/agy-pet/tts.
func DefaultDiskCacheDir() string {
	if env := strings.TrimSpace(os.Getenv("AGY_PET_TTS_CACHE_DIR")); env != "" {
		lower := strings.ToLower(env)
		if lower == "off" || lower == "none" {
			return ""
		}
		return env
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, ".cache", "agy-pet", "tts")
}

func resolveDefaultCuesDirs(repoRoot string) []string {
	var candidates []string
	if voiceData := strings.TrimSpace(os.Getenv("AGY_PET_VOICE_DATA_DIR")); voiceData != "" {
		candidates = append(candidates, filepath.Join(voiceData, "cues"))
	}
	if dataDir := defaultManagedDataDir(); dataDir != "" {
		candidates = append(candidates, filepath.Join(dataDir, "voice-data", "cues"))
	}
	if repoRoot != "" {
		candidates = append(candidates, filepath.Join(repoRoot, "voice-engine", "cues"))
	}
	seen := make(map[string]struct{}, len(candidates))
	var out []string
	for _, cand := range candidates {
		cleaned := filepath.Clean(cand)
		if _, dup := seen[cleaned]; dup {
			continue
		}
		if info, err := os.Stat(cleaned); err == nil && info.IsDir() {
			seen[cleaned] = struct{}{}
			out = append(out, cleaned)
		}
	}
	return out
}

func defaultManagedDataDir() string {
	if env := strings.TrimSpace(os.Getenv("AGY_PET_DATA_DIR")); env != "" {
		return filepath.Clean(env)
	}
	switch runtime.GOOS {
	case "darwin":
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return filepath.Join(home, "Library", "Application Support", "AgyPet")
		}
	case "windows":
		if local := strings.TrimSpace(os.Getenv("LOCALAPPDATA")); local != "" {
			return filepath.Join(local, "AgyPet", "data")
		}
	default:
		if xdg := strings.TrimSpace(os.Getenv("XDG_DATA_HOME")); xdg != "" {
			return filepath.Join(xdg, "agy-pet")
		}
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			return filepath.Join(home, ".local", "share", "agy-pet")
		}
	}
	return ""
}

// NewCache creates an audio cache holding up to maxSize L0 in-memory WAV blobs
// backed by the L1 persistent disk LRU cache (up to 200MB).
func NewCache(maxSize int, repoRoot string) *Cache {
	if maxSize <= 0 {
		maxSize = 64
	}
	cuesDirs := resolveDefaultCuesDirs(repoRoot)
	return &Cache{
		maxSize:        maxSize,
		items:          make(map[string][]byte, maxSize),
		ttsKeys:        make(map[string]string, maxSize),
		cuesDirs:       cuesDirs,
		diskDir:        DefaultDiskCacheDir(),
		diskMaxBytes:   DefaultDiskCacheMaxBytes,
		lastCueVariant: make(map[string]string),
		diskWriteCh:    make(chan diskWriteJob, 64),
	}
}

func (c *Cache) ensureDiskWorkerLocked() {
	if c.diskStarted || c.diskClosed {
		return
	}
	c.diskStarted = true
	c.diskWorkerWG.Add(1)
	go func() {
		defer c.diskWorkerWG.Done()
		for job := range c.diskWriteCh {
			if job.done != nil {
				close(job.done)
				continue
			}
			c.writeDiskEntry(job.dir, job.maxBytes, job.cacheKey, job.wav)
		}
	}()
}

// FlushDisk waits until all queued asynchronous L1 disk writes and LRU sweeps have completed.
func (c *Cache) FlushDisk() {
	c.diskStateMu.Lock()
	if c.diskClosed {
		c.diskStateMu.Unlock()
		return
	}
	c.ensureDiskWorkerLocked()
	done := make(chan struct{})
	c.diskWriteCh <- diskWriteJob{done: done}
	c.diskStateMu.Unlock()
	<-done
}

// Close flushes queued disk writes and terminates the background disk worker goroutine cleanly.
func (c *Cache) Close() {
	c.diskStateMu.Lock()
	if c.diskClosed {
		c.diskStateMu.Unlock()
		return
	}
	c.diskClosed = true
	started := c.diskStarted
	close(c.diskWriteCh)
	c.diskStateMu.Unlock()
	if started {
		c.diskWorkerWG.Wait()
	}
}

// SetDiskCache configures (or disables when dir=="") the L1 disk cache directory and byte cap.
func (c *Cache) SetDiskCache(dir string, maxBytes int64) {
	c.diskMu.Lock()
	defer c.diskMu.Unlock()
	c.mu.Lock()
	defer c.mu.Unlock()
	c.diskDir = strings.TrimSpace(dir)
	if maxBytes > 0 {
		c.diskMaxBytes = maxBytes
	} else if c.diskMaxBytes <= 0 {
		c.diskMaxBytes = DefaultDiskCacheMaxBytes
	}
}

func (c *Cache) nextTTSID() string {
	var raw [16]byte
	if _, err := crand.Read(raw[:]); err == nil {
		return "tts-" + hex.EncodeToString(raw[:])
	}
	sum := sha256.Sum256([]byte(fmt.Sprintf("%d-%d", time.Now().UnixNano(), c.seq.Add(1))))
	return "tts-" + hex.EncodeToString(sum[:16])
}

// Put stores WAV bytes under a freshly generated unpredictable ID and returns that ID (without .wav).
func (c *Cache) Put(wav []byte) string {
	id := c.nextTTSID()
	c.PutWithID(id, wav)
	return id
}

// PutTTS stores WAV bytes in L0 memory immediately and persists to the L1 disk LRU cache
// asynchronously off the TTS hot path so disk I/O and LRU directory scans never stall TTFA.
func (c *Cache) PutTTS(cacheKey string, wav []byte) string {
	id := c.nextTTSID()
	c.PutWithID(id, wav)
	if cacheKey != "" {
		c.mu.Lock()
		if _, ok := c.items[id]; ok {
			c.ttsKeys[cacheKey] = id
		}
		diskDir := c.diskDir
		diskMax := c.diskMaxBytes
		c.mu.Unlock()

		if diskDir != "" && len(wav) > 0 {
			wavCopy := make([]byte, len(wav))
			copy(wavCopy, wav)
			c.diskStateMu.Lock()
			if !c.diskClosed {
				c.ensureDiskWorkerLocked()
				select {
				case c.diskWriteCh <- diskWriteJob{
					dir:      diskDir,
					maxBytes: diskMax,
					cacheKey: cacheKey,
					wav:      wavCopy,
				}:
				default:
					// Queue saturated: drop disk write rather than blocking live audio playback.
				}
			}
			c.diskStateMu.Unlock()
		}
	}
	return id
}

// GetTTS looks up a previously cached TTS WAV ID by cacheKey (without .wav).
// Checks L0 memory first, then falls back to the L1 persistent disk LRU cache (<15ms hit).
func (c *Cache) GetTTS(cacheKey string) (string, bool) {
	if cacheKey == "" {
		return "", false
	}
	c.mu.RLock()
	if id, ok := c.ttsKeys[cacheKey]; ok {
		if _, exists := c.items[id]; exists {
			c.mu.RUnlock()
			return id, true
		}
	}
	diskDir := c.diskDir
	c.mu.RUnlock()

	if diskDir == "" {
		return "", false
	}
	diskPath := diskCachePath(diskDir, cacheKey)
	data, err := os.ReadFile(diskPath)
	if err != nil || len(data) == 0 {
		return "", false
	}
	now := time.Now()
	_ = os.Chtimes(diskPath, now, now)

	// Promote disk hit into L0 memory cache so HTTP /audio/<id>.wav serves immediately.
	id := c.nextTTSID()
	c.PutWithID(id, data)
	c.mu.Lock()
	if _, ok := c.items[id]; ok {
		c.ttsKeys[cacheKey] = id
	}
	c.mu.Unlock()
	return id, true
}

// PutWithID stores WAV bytes under a specific ID (evicting the oldest entry if full).
func (c *Cache) PutWithID(id string, wav []byte) {
	buf := make([]byte, len(wav))
	copy(buf, wav)

	c.mu.Lock()
	defer c.mu.Unlock()

	if _, exists := c.items[id]; !exists {
		c.order = append(c.order, id)
	}
	c.items[id] = buf

	for len(c.order) > c.maxSize {
		oldest := c.order[0]
		c.order = c.order[1:]
		delete(c.items, oldest)
		for k, v := range c.ttsKeys {
			if v == oldest {
				delete(c.ttsKeys, k)
			}
		}
	}
}

// Get retrieves WAV bytes by ID (accepts with or without ".wav" suffix).
// Checks synthesized L0 cache first, then falls back to voice-engine/cues/[<voiceId>/]<name>.wav.
func (c *Cache) Get(rawID string) ([]byte, bool) {
	id := strings.TrimSuffix(strings.TrimSpace(rawID), ".wav")
	if !safeIDPattern.MatchString(id) {
		return nil, false
	}

	c.mu.RLock()
	if data, ok := c.items[id]; ok {
		c.mu.RUnlock()
		return data, true
	}
	c.mu.RUnlock()

	if len(c.cuesDirs) == 0 {
		return nil, false
	}
	cueName := strings.TrimPrefix(id, "cue-")
	if voiceID, name, ok := strings.Cut(cueName, "--"); ok && strings.HasPrefix(id, "cue-") {
		if safeIDPattern.MatchString(voiceID) && safeIDPattern.MatchString(name) {
			for _, dir := range c.cuesDirs {
				for _, vdir := range voiceDirCandidates(voiceID) {
					voiceCuePath := filepath.Join(dir, vdir, name+".wav")
					if data, err := os.ReadFile(voiceCuePath); err == nil {
						return data, true
					}
				}
			}
		}
		cueName = name
	}
	if !safeIDPattern.MatchString(cueName) {
		return nil, false
	}
	for _, dir := range c.cuesDirs {
		cuePath := filepath.Join(dir, cueName+".wav")
		if data, err := os.ReadFile(cuePath); err == nil {
			return data, true
		}
	}
	return nil, false
}

// CueURL returns the HTTP path for a root cue if its WAV file (or variant/alias) exists, or empty string.
func (c *Cache) CueURL(cue string) string {
	if len(c.cuesDirs) == 0 || !safeIDPattern.MatchString(cue) {
		return ""
	}
	canonical := string(model.CanonicalCue(model.Cue(cue)))
	for _, dir := range c.cuesDirs {
		for _, cand := range cueNameCandidates(cue) {
			if variants := scanCueVariants(dir, cand); len(variants) > 0 {
				picked := c.pickVariant("root|"+canonical, variants)
				return "/audio/" + picked + ".wav"
			}
			if _, err := os.Stat(filepath.Join(dir, cand+".wav")); err == nil {
				return "/audio/" + cand + ".wav"
			}
		}
	}
	return ""
}

// CueURLForVoice returns the HTTP path for a voice-specific semantic cue WAV (with variant anti-repeat rotation),
// supporting both v2 semantic slots (pet/poke/poke_burst/jealous/happy/error/alert/listen) and v1 aliases
// (meow->pet, hm->poke, hiss->jealous), falling back to <cue>.wav and root cues/.
func (c *Cache) CueURLForVoice(cue, voiceID string) string {
	if len(c.cuesDirs) == 0 || !safeIDPattern.MatchString(cue) {
		return ""
	}
	canonical := string(model.CanonicalCue(model.Cue(cue)))
	cands := cueNameCandidates(cue)

	if voiceID != "" && safeIDPattern.MatchString(voiceID) {
		for _, dir := range c.cuesDirs {
			for _, vdir := range voiceDirCandidates(voiceID) {
				vpath := filepath.Join(dir, vdir)
				for _, cand := range cands {
					if variants := scanCueVariants(vpath, cand); len(variants) > 0 {
						picked := c.pickVariant(vdir+"|"+canonical, variants)
						return "/audio/cue-" + vdir + "--" + picked + ".wav"
					}
					if _, err := os.Stat(filepath.Join(vpath, cand+".wav")); err == nil {
						return "/audio/cue-" + vdir + "--" + cand + ".wav"
					}
				}
			}
		}
	}
	return c.CueURL(cue)
}

func (c *Cache) pickVariant(key string, variants []string) string {
	if len(variants) == 0 {
		return ""
	}
	if len(variants) == 1 {
		return variants[0]
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	last := c.lastCueVariant[key]
	if last == "" {
		chosen := variants[rand.IntN(len(variants))]
		c.lastCueVariant[key] = chosen
		return chosen
	}
	// Avoid repeating the exact same variant twice in a row.
	eligible := make([]string, 0, len(variants)-1)
	for _, v := range variants {
		if v != last {
			eligible = append(eligible, v)
		}
	}
	if len(eligible) == 0 {
		eligible = variants
	}
	chosen := eligible[rand.IntN(len(eligible))]
	c.lastCueVariant[key] = chosen
	return chosen
}

// voiceDirCandidates returns the canonical voice directory first, then the raw voiceID if aliased.
func voiceDirCandidates(voiceID string) []string {
	resolved := voices.ResolveVoiceID(voiceID)
	if resolved != "" && resolved != voiceID && safeIDPattern.MatchString(resolved) {
		return []string{resolved, voiceID}
	}
	return []string{voiceID}
}

// cueNameCandidates returns the prioritized cue basenames to probe for a semantic slot or legacy alias.
func cueNameCandidates(cue string) []string {
	lower := strings.ToLower(strings.TrimSpace(cue))
	switch lower {
	case "pet", "meow":
		return []string{"pet", "meow"}
	case "poke", "hm":
		return []string{"poke", "hm"}
	case "poke_burst":
		return []string{"poke_burst", "jealous", "hiss"}
	case "jealous", "hiss":
		return []string{"jealous", "hiss"}
	default:
		return []string{lower}
	}
}

// scanCueVariants finds all "<name>_*.wav" files in dir and returns their sorted basenames (without .wav).
func scanCueVariants(dir, name string) []string {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	prefix := name + "_"
	var out []string
	for _, ent := range entries {
		if ent.IsDir() {
			continue
		}
		fn := ent.Name()
		if !strings.HasPrefix(fn, prefix) || !strings.HasSuffix(fn, ".wav") {
			continue
		}
		base := strings.TrimSuffix(fn, ".wav")
		if safeIDPattern.MatchString(base) {
			out = append(out, base)
		}
	}
	sort.Strings(out)
	return out
}

func diskCachePath(dir, cacheKey string) string {
	sum := sha256.Sum256([]byte(cacheKey))
	return filepath.Join(dir, hex.EncodeToString(sum[:])+".wav")
}

func (c *Cache) writeDiskEntry(dir string, maxBytes int64, cacheKey string, wav []byte) {
	c.diskMu.Lock()
	defer c.diskMu.Unlock()
	c.mu.RLock()
	activeDir := c.diskDir
	c.mu.RUnlock()
	if activeDir == "" || activeDir != dir {
		return
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return
	}
	target := diskCachePath(dir, cacheKey)
	tmp, err := os.CreateTemp(dir, ".tts-*.tmp")
	if err != nil {
		return
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(wav); err != nil {
		tmp.Close()
		_ = os.Remove(tmpName)
		return
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return
	}
	if err := os.Rename(tmpName, target); err != nil {
		_ = os.Remove(tmpName)
		return
	}
	if maxBytes > 0 {
		enforceDiskLRU(dir, maxBytes)
	}
}

type diskFileEntry struct {
	path    string
	size    int64
	modTime time.Time
}

func enforceDiskLRU(dir string, maxBytes int64) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	var files []diskFileEntry
	var total int64
	for _, ent := range entries {
		if ent.IsDir() || !strings.HasSuffix(ent.Name(), ".wav") {
			continue
		}
		info, err := ent.Info()
		if err != nil {
			continue
		}
		files = append(files, diskFileEntry{
			path:    filepath.Join(dir, ent.Name()),
			size:    info.Size(),
			modTime: info.ModTime(),
		})
		total += info.Size()
	}
	if total <= maxBytes {
		return
	}
	sort.Slice(files, func(i, j int) bool {
		if files[i].modTime.Equal(files[j].modTime) {
			return files[i].path < files[j].path
		}
		return files[i].modTime.Before(files[j].modTime)
	})
	for _, f := range files {
		if total <= maxBytes {
			break
		}
		if err := os.Remove(f.path); err == nil {
			total -= f.size
		}
	}
}
