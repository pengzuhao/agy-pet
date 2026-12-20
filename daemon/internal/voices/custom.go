package voices

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// MaxImportVoiceWAVBytes caps imported custom voice reference WAV files (25 MiB).
const MaxImportVoiceWAVBytes int64 = 25 << 20

var (
	ErrInvalidWAV      = errors.New("仅支持标准 WAV 音频文件（RIFF/WAVE 头校验失败）")
	ErrVoiceTooLarge   = errors.New("音频文件不能超过 25MB")
	ErrVoiceNameEmpty  = errors.New("请填写音色名称")
	ErrVoiceBuiltin    = errors.New("内置音色不可删除")
	ErrVoiceNotFound   = errors.New("未找到指定的自定义音色")
	ErrInvalidVoiceID  = errors.New("无效的音色 ID")
	ErrInvalidAudioSrc = errors.New("无效的音频文件路径")

	validVoiceIDRe = regexp.MustCompile(`^[a-zA-Z0-9_-]{2,64}$`)
)

// ImportVoiceParams describes a custom voice import request.
type ImportVoiceParams struct {
	ID          string
	Name        string
	Tagline     string
	Description string
	Archetype   string
	Speed       float64
	RefText     string
	SampleText  string
	FilePath    string
	Reader      io.Reader
	FileName    string
}

var (
	customMu     sync.RWMutex
	customDir    string
	customVoices []model.VoicePreset
)

// InitCustomStore sets the persistent directory for custom imported voices and loads existing entries.
func InitCustomStore(dir string) error {
	clean := filepath.Clean(strings.TrimSpace(dir))
	if clean == "" || clean == "." {
		return nil
	}
	if err := os.MkdirAll(clean, 0o755); err != nil {
		return fmt.Errorf("mkdir custom voices dir: %w", err)
	}
	loaded, err := readManifestFile(filepath.Join(clean, "voices.json"))
	if err != nil {
		return err
	}
	customMu.Lock()
	customDir = clean
	customVoices = loaded
	customMu.Unlock()
	return nil
}

// CustomStoreDir returns the currently configured custom voices directory.
func CustomStoreDir() string {
	customMu.RLock()
	defer customMu.RUnlock()
	return customDir
}

func readManifestFile(path string) ([]model.VoicePreset, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read custom voices manifest: %w", err)
	}
	var items []model.VoicePreset
	if err := json.Unmarshal(data, &items); err != nil {
		return nil, fmt.Errorf("parse custom voices manifest: %w", err)
	}
	out := make([]model.VoicePreset, 0, len(items))
	for _, v := range items {
		if !validVoiceIDRe.MatchString(v.ID) || IsBuiltin(v.ID) {
			continue
		}
		v.IsCustom = true
		if v.Speed < 0.7 || v.Speed > 1.4 {
			v.Speed = 1.0
		}
		if v.DefaultEmotion == "" {
			v.DefaultEmotion = model.EmotionNeutral
		}
		out = append(out, v)
	}
	return out, nil
}

func saveManifestLocked() error {
	if customDir == "" {
		return errors.New("custom voice store not initialized")
	}
	if err := os.MkdirAll(customDir, 0o755); err != nil {
		return err
	}
	data, err := json.MarshalIndent(customVoices, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	tmp := filepath.Join(customDir, "voices.json.tmp")
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, filepath.Join(customDir, "voices.json"))
}

// HasWAVHeader validates a standard RIFF....WAVE header.
func HasWAVHeader(header []byte) bool {
	return len(header) >= 12 &&
		bytes.Equal(header[0:4], []byte("RIFF")) &&
		bytes.Equal(header[8:12], []byte("WAVE"))
}

func sanitizeVoiceSlug(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else if unicode.IsSpace(r) || r == '-' || r == '_' {
			if b.Len() > 0 && b.String()[b.Len()-1] != '_' {
				b.WriteByte('_')
			}
		}
		if b.Len() >= 20 {
			break
		}
	}
	slug := strings.Trim(b.String(), "_")
	if slug == "" {
		slug = "voice"
	}
	return slug
}

func generateCustomVoiceID(rawID, name string) string {
	cand := strings.TrimSpace(rawID)
	if validVoiceIDRe.MatchString(cand) && !IsBuiltin(cand) {
		return cand
	}
	var rnd [3]byte
	_, _ = rand.Read(rnd[:])
	return fmt.Sprintf("custom_%s_%s", sanitizeVoiceSlug(name), hex.EncodeToString(rnd[:]))
}

func readValidatedWAV(params ImportVoiceParams) ([]byte, error) {
	if params.Reader != nil {
		lr := io.LimitReader(params.Reader, MaxImportVoiceWAVBytes+1)
		data, err := io.ReadAll(lr)
		if err != nil {
			return nil, fmt.Errorf("read audio upload: %w", err)
		}
		if int64(len(data)) > MaxImportVoiceWAVBytes {
			return nil, ErrVoiceTooLarge
		}
		if !HasWAVHeader(data) {
			return nil, ErrInvalidWAV
		}
		return data, nil
	}

	rawPath := strings.TrimSpace(params.FilePath)
	if rawPath == "" || strings.ContainsRune(rawPath, 0) {
		return nil, ErrInvalidAudioSrc
	}
	for _, seg := range strings.Split(strings.ReplaceAll(rawPath, "\\", "/"), "/") {
		if seg == ".." {
			return nil, ErrInvalidAudioSrc
		}
	}
	cleanPath := filepath.Clean(rawPath)
	if !filepath.IsAbs(cleanPath) || strings.ToLower(filepath.Ext(cleanPath)) != ".wav" {
		return nil, ErrInvalidWAV
	}
	linfo, err := os.Lstat(cleanPath)
	if err != nil {
		return nil, fmt.Errorf("open wav file: %w", err)
	}
	if linfo.Mode()&os.ModeSymlink != 0 || !linfo.Mode().IsRegular() {
		return nil, ErrInvalidAudioSrc
	}
	if linfo.Size() > MaxImportVoiceWAVBytes {
		return nil, ErrVoiceTooLarge
	}
	data, err := os.ReadFile(cleanPath)
	if err != nil {
		return nil, fmt.Errorf("read wav file: %w", err)
	}
	if !HasWAVHeader(data) {
		return nil, ErrInvalidWAV
	}
	return data, nil
}

// ImportCustom validates and persists a custom WAV voice reference for zero-shot TTS cloning.
func ImportCustom(params ImportVoiceParams) (model.VoicePreset, error) {
	name := strings.TrimSpace(params.Name)
	if name == "" && params.FileName != "" {
		name = strings.TrimSuffix(filepath.Base(params.FileName), filepath.Ext(params.FileName))
	}
	if name == "" && params.FilePath != "" {
		name = strings.TrimSuffix(filepath.Base(params.FilePath), filepath.Ext(params.FilePath))
	}
	name = strings.TrimSpace(name)
	if name == "" {
		return model.VoicePreset{}, ErrVoiceNameEmpty
	}
	if len([]rune(name)) > 32 {
		name = string([]rune(name)[:32])
	}

	wavBytes, err := readValidatedWAV(params)
	if err != nil {
		return model.VoicePreset{}, err
	}

	speed := params.Speed
	if speed <= 0 {
		speed = 1.0
	}
	if speed < 0.7 {
		speed = 0.7
	} else if speed > 1.4 {
		speed = 1.4
	}

	arch := strings.ToLower(strings.TrimSpace(params.Archetype))
	switch arch {
	case "moe", "genki", "ojou":
	default:
		arch = "moe"
	}

	refText := strings.TrimSpace(params.RefText)
	tagline := strings.TrimSpace(params.Tagline)
	if tagline == "" {
		tagline = "自定义参考音色（Qwen3-TTS 本地声音克隆）"
	}
	desc := strings.TrimSpace(params.Description)
	if desc == "" {
		desc = tagline
	}
	sampleText := strings.TrimSpace(params.SampleText)
	if sampleText == "" {
		if refText != "" {
			sampleText = refText
		} else {
			sampleText = "你好呀，这是我刚刚导入的专属自定义音色，以后写代码都由我来陪你哦~"
		}
	}

	customMu.Lock()
	defer customMu.Unlock()
	if customDir == "" {
		return model.VoicePreset{}, errors.New("custom voice store not initialized")
	}

	id := generateCustomVoiceID(params.ID, name)
	wavPath := filepath.Join(customDir, id+".wav")
	tmpWav := wavPath + ".tmp"
	if err := os.WriteFile(tmpWav, wavBytes, 0o644); err != nil {
		return model.VoicePreset{}, fmt.Errorf("write custom wav: %w", err)
	}
	if err := os.Rename(tmpWav, wavPath); err != nil {
		_ = os.Remove(tmpWav)
		return model.VoicePreset{}, fmt.Errorf("commit custom wav: %w", err)
	}

	if refText != "" {
		_ = os.WriteFile(filepath.Join(customDir, id+".txt"), []byte(refText+"\n"), 0o644)
	}

	preset := model.VoicePreset{
		ID:             id,
		Name:           name,
		Tagline:        tagline,
		Archetype:      arch,
		Description:    desc,
		DefaultEmotion: model.EmotionHappy,
		Speed:          speed,
		SampleText:     sampleText,
		IsCustom:       true,
		RefAudio:       wavPath,
		RefText:        refText,
	}

	replaced := false
	for i := range customVoices {
		if customVoices[i].ID == id {
			customVoices[i] = preset
			replaced = true
			break
		}
	}
	if !replaced {
		customVoices = append(customVoices, preset)
	}

	if err := saveManifestLocked(); err != nil {
		return model.VoicePreset{}, fmt.Errorf("save custom voices manifest: %w", err)
	}
	return preset, nil
}

// DeleteCustom removes a user-imported custom voice and its WAV file.
func DeleteCustom(id string) error {
	trimmed := strings.TrimSpace(id)
	if !validVoiceIDRe.MatchString(trimmed) {
		return ErrInvalidVoiceID
	}
	if IsBuiltin(trimmed) {
		return ErrVoiceBuiltin
	}

	customMu.Lock()
	defer customMu.Unlock()
	idx := -1
	for i := range customVoices {
		if customVoices[i].ID == trimmed {
			idx = i
			break
		}
	}
	if idx < 0 {
		return ErrVoiceNotFound
	}
	customVoices = append(customVoices[:idx], customVoices[idx+1:]...)
	if customDir != "" {
		_ = os.Remove(filepath.Join(customDir, trimmed+".wav"))
		_ = os.Remove(filepath.Join(customDir, trimmed+".txt"))
	}
	return saveManifestLocked()
}
