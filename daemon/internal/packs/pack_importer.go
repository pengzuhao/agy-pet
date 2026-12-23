package packs

import (
	"archive/zip"
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

const (
	// MaxImportPackZipBytes caps uploaded .zip character packs (200 MiB).
	MaxImportPackZipBytes int64 = 200 << 20
	// MaxImportPackUnpackedBytes caps unpacked total bytes to prevent zip bombs (400 MiB).
	MaxImportPackUnpackedBytes int64 = 400 << 20
	// MaxImportPackMP4Bytes caps single stacked-alpha .mp4 imports (50 MiB).
	MaxImportPackMP4Bytes int64 = 50 << 20
	maxImportPackFiles          = 250
)

var (
	ErrPackArchiveTooLarge = errors.New("素材包体积超过限制（ZIP 上限 200MB，单条 MP4 上限 50MB）")
	ErrPackUnsupportedKind = errors.New("仅支持 .zip 素材包、包含 pack.json 的本地文件夹或单个 .mp4 透明视频")
	ErrPackInvalidMP4      = errors.New("无效的 MP4 文件（缺少 ISO ftyp 文件头）")
	ErrPackMissingManifest = errors.New("素材包内未找到有效的 pack.json，且缺少可用的视频文件")
	ErrPackBuiltinProtected = errors.New("内置角色素材包不可删除")
	ErrPackNotFound        = errors.New("未找到指定的自定义素材包")

	validPackDirIDRe = regexp.MustCompile(`^[a-zA-Z0-9_-]{2,64}$`)
	builtinPackIDs   = map[string]bool{
		"claude-ojou":   true,
		"dafeiyu":       true,
		"doubao-hanpi":  true,
		"doujie-heisi":  true,
		"gemini-chan":   true,
		"gemini-violet": true,
		"gpt-dragon":    true,
		"grok-chan":     true,
		"qwen-chan":     true,
	}
	allowedPackFileExts = map[string]bool{
		".json": true,
		".mp4":  true,
		".webm": true,
		".mov":  true,
		".png":  true,
		".jpg":  true,
		".jpeg": true,
		".webp": true,
		".vrm":  true,
		".glb":  true,
		".fbx":  true,
		".moc3": true,
		".bvh":  true,
		".vrma": true,
	}
)

// ImportPackParams describes a general character pack import (.zip, directory, or single .mp4).
type ImportPackParams struct {
	FilePath  string // absolute path to .zip or .mp4
	DirPath   string // absolute path to local pack directory
	Reader    io.Reader
	FileName  string
	Name      string
	SelfName  string
	Archetype string
}

// IsBuiltinPack reports whether id is one of the 9 built-in packs.
func IsBuiltinPack(id string) bool {
	return builtinPackIDs[strings.TrimSpace(id)]
}

// HasMP4Header validates a standard ISO BMFF ("ftyp") box header.
func HasMP4Header(header []byte) bool {
	return len(header) >= 12 && bytes.Equal(header[4:8], []byte("ftyp"))
}

func generateCustomPackDirID(preferredID, fallbackName string) string {
	cand := strings.TrimSpace(preferredID)
	if validPackDirIDRe.MatchString(cand) && !IsBuiltinPack(cand) && !strings.HasPrefix(cand, "_") {
		if strings.HasPrefix(cand, "custom-") || strings.HasPrefix(cand, "custom_") {
			return cand
		}
		return "custom-" + cand
	}
	var rnd [3]byte
	_, _ = rand.Read(rnd[:])
	slug := sanitizePackSlug(fallbackName)
	return fmt.Sprintf("custom-%s-%s", slug, hex.EncodeToString(rnd[:]))
}

func sanitizePackSlug(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else if r == '-' || r == '_' || r == ' ' {
			if b.Len() > 0 && b.String()[b.Len()-1] != '-' {
				b.WriteByte('-')
			}
		}
		if b.Len() >= 20 {
			break
		}
	}
	slug := strings.Trim(b.String(), "-")
	if slug == "" {
		slug = "pack"
	}
	return slug
}

func validateCleanAbsPath(rawPath string) (string, os.FileInfo, error) {
	rawPath = strings.TrimSpace(rawPath)
	if rawPath == "" || hasPathTraversalSegment(rawPath) {
		return "", nil, ErrInvalidPath
	}
	clean := filepath.Clean(rawPath)
	if !filepath.IsAbs(clean) {
		return "", nil, ErrInvalidPath
	}
	linfo, err := os.Lstat(clean)
	if err != nil {
		return "", nil, err
	}
	if linfo.Mode()&os.ModeSymlink != 0 {
		return "", nil, fmt.Errorf("%w: symlinks are not allowed", ErrInvalidPath)
	}
	return clean, linfo, nil
}

// ImportPack imports a character pack from a .zip archive, local folder, or single stacked-alpha .mp4.
func (l *Loader) ImportPack(params ImportPackParams) (model.PackManifest, error) {
	if err := os.MkdirAll(l.packsDir, 0o755); err != nil {
		return model.PackManifest{}, fmt.Errorf("mkdir packs dir: %w", err)
	}

	if strings.TrimSpace(params.DirPath) != "" {
		return l.importPackFromDirectory(params)
	}

	ext := strings.ToLower(filepath.Ext(strings.TrimSpace(params.FileName)))
	if ext == "" && strings.TrimSpace(params.FilePath) != "" {
		ext = strings.ToLower(filepath.Ext(strings.TrimSpace(params.FilePath)))
	}

	switch ext {
	case ".zip":
		return l.importPackFromZip(params)
	case ".mp4":
		return l.importPackFromSingleMP4(params)
	default:
		// If FilePath actually points to a directory, treat as directory import
		if fp := strings.TrimSpace(params.FilePath); fp != "" {
			if clean, info, err := validateCleanAbsPath(fp); err == nil && info.IsDir() {
				params.DirPath = clean
				return l.importPackFromDirectory(params)
			}
		}
		return model.PackManifest{}, ErrPackUnsupportedKind
	}
}

func (l *Loader) importPackFromSingleMP4(params ImportPackParams) (model.PackManifest, error) {
	var data []byte
	var err error
	if params.Reader != nil {
		data, err = io.ReadAll(io.LimitReader(params.Reader, MaxImportPackMP4Bytes+1))
		if err != nil {
			return model.PackManifest{}, fmt.Errorf("read mp4 upload: %w", err)
		}
		if int64(len(data)) > MaxImportPackMP4Bytes {
			return model.PackManifest{}, ErrPackArchiveTooLarge
		}
	} else {
		clean, info, err := validateCleanAbsPath(params.FilePath)
		if err != nil {
			return model.PackManifest{}, err
		}
		if !info.Mode().IsRegular() {
			return model.PackManifest{}, ErrInvalidPath
		}
		if info.Size() > MaxImportPackMP4Bytes {
			return model.PackManifest{}, ErrPackArchiveTooLarge
		}
		data, err = os.ReadFile(clean)
		if err != nil {
			return model.PackManifest{}, fmt.Errorf("read mp4 file: %w", err)
		}
	}

	if !HasMP4Header(data) {
		return model.PackManifest{}, ErrPackInvalidMP4
	}

	baseName := strings.TrimSpace(params.Name)
	if baseName == "" {
		srcName := params.FileName
		if srcName == "" {
			srcName = params.FilePath
		}
		baseName = strings.TrimSuffix(filepath.Base(srcName), filepath.Ext(srcName))
	}
	if baseName == "" {
		baseName = "自定义视频角色"
	}
	selfName := strings.TrimSpace(params.SelfName)
	if selfName == "" {
		selfName = baseName
	}
	arch := normalizeArchetype(params.Archetype)
	packID := generateCustomPackDirID("", baseName)

	tmpDir, err := os.MkdirTemp(l.packsDir, ".import-pack-*")
	if err != nil {
		return model.PackManifest{}, err
	}
	defer func() {
		if tmpDir != "" {
			_ = os.RemoveAll(tmpDir)
		}
	}()

	videosDir := filepath.Join(tmpDir, "videos")
	if err := os.MkdirAll(videosDir, 0o755); err != nil {
		return model.PackManifest{}, err
	}
	if err := os.WriteFile(filepath.Join(videosDir, "idle.mp4"), data, 0o644); err != nil {
		return model.PackManifest{}, err
	}

	manifest := buildDefaultVideoManifest(packID, baseName, selfName, arch)
	if err := writePackManifestFile(filepath.Join(tmpDir, "pack.json"), manifest); err != nil {
		return model.PackManifest{}, err
	}

	return l.finalizeImportedPackDir(&tmpDir, packID, params)
}

func (l *Loader) importPackFromZip(params ImportPackParams) (model.PackManifest, error) {
	var zipPath string
	var cleanupZip string
	if params.Reader != nil {
		f, err := os.CreateTemp("", "agypet-pack-*.zip")
		if err != nil {
			return model.PackManifest{}, err
		}
		cleanupZip = f.Name()
		defer os.Remove(cleanupZip)
		n, copyErr := io.Copy(f, io.LimitReader(params.Reader, MaxImportPackZipBytes+1))
		_ = f.Close()
		if copyErr != nil {
			return model.PackManifest{}, fmt.Errorf("read zip upload: %w", copyErr)
		}
		if n > MaxImportPackZipBytes {
			return model.PackManifest{}, ErrPackArchiveTooLarge
		}
		zipPath = cleanupZip
	} else {
		clean, info, err := validateCleanAbsPath(params.FilePath)
		if err != nil {
			return model.PackManifest{}, err
		}
		if !info.Mode().IsRegular() {
			return model.PackManifest{}, ErrInvalidPath
		}
		if info.Size() > MaxImportPackZipBytes {
			return model.PackManifest{}, ErrPackArchiveTooLarge
		}
		zipPath = clean
	}

	zr, err := zip.OpenReader(zipPath)
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("无法打开 ZIP 素材包：%w", err)
	}
	defer zr.Close()

	// Detect optional single top-level wrapper folder (excluding __MACOSX / dotfiles).
	stripPrefix := detectZipCommonPrefix(zr.File)

	tmpDir, err := os.MkdirTemp(l.packsDir, ".import-pack-*")
	if err != nil {
		return model.PackManifest{}, err
	}
	defer func() {
		if tmpDir != "" {
			_ = os.RemoveAll(tmpDir)
		}
	}()

	var totalBytes int64
	var fileCount int
	for _, zf := range zr.File {
		name := strings.ReplaceAll(zf.Name, "\\", "/")
		if strings.HasPrefix(name, "__MACOSX/") || strings.Contains(name, "/__MACOSX/") {
			continue
		}
		if stripPrefix != "" {
			name = strings.TrimPrefix(name, stripPrefix)
		}
		name = strings.TrimPrefix(name, "/")
		if name == "" || zf.FileInfo().IsDir() {
			continue
		}
		if filepath.Base(name) == ".DS_Store" || strings.HasPrefix(filepath.Base(name), "._") {
			continue
		}
		if zf.Mode()&os.ModeSymlink != 0 {
			return model.PackManifest{}, fmt.Errorf("%w: zip contains symlink %q", ErrInvalidPath, zf.Name)
		}
		if hasPathTraversalSegment(name) || filepath.IsAbs(name) {
			return model.PackManifest{}, fmt.Errorf("%w: unsafe zip path %q", ErrInvalidPath, zf.Name)
		}
		ext := strings.ToLower(filepath.Ext(name))
		if !allowedPackFileExts[ext] {
			continue
		}
		fileCount++
		if fileCount > maxImportPackFiles {
			return model.PackManifest{}, errors.New("素材包内文件数量超过 250 个上限")
		}

		dst := filepath.Join(tmpDir, filepath.FromSlash(name))
		if !strings.HasPrefix(filepath.Clean(dst), filepath.Clean(tmpDir)+string(os.PathSeparator)) {
			return model.PackManifest{}, ErrInvalidPath
		}
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return model.PackManifest{}, err
		}
		rc, err := zf.Open()
		if err != nil {
			return model.PackManifest{}, err
		}
		out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
		if err != nil {
			_ = rc.Close()
			return model.PackManifest{}, err
		}
		remaining := MaxImportPackUnpackedBytes - totalBytes + 1
		n, copyErr := io.Copy(out, io.LimitReader(rc, remaining))
		_ = out.Close()
		_ = rc.Close()
		if copyErr != nil {
			return model.PackManifest{}, copyErr
		}
		totalBytes += n
		if totalBytes > MaxImportPackUnpackedBytes {
			return model.PackManifest{}, ErrPackArchiveTooLarge
		}
	}

	return l.finalizeExtractedPackDir(&tmpDir, params)
}

func (l *Loader) importPackFromDirectory(params ImportPackParams) (model.PackManifest, error) {
	cleanDir, info, err := validateCleanAbsPath(params.DirPath)
	if err != nil {
		return model.PackManifest{}, err
	}
	if !info.IsDir() {
		return model.PackManifest{}, ErrPackUnsupportedKind
	}

	tmpDir, err := os.MkdirTemp(l.packsDir, ".import-pack-*")
	if err != nil {
		return model.PackManifest{}, err
	}
	defer func() {
		if tmpDir != "" {
			_ = os.RemoveAll(tmpDir)
		}
	}()

	var totalBytes int64
	var fileCount int
	err = filepath.WalkDir(cleanDir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(cleanDir, path)
		if err != nil || rel == "." {
			return nil
		}
		base := filepath.Base(rel)
		if base == ".DS_Store" || strings.HasPrefix(base, "._") || base == "video_raw" || base == ".git" {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if d.IsDir() {
			return nil
		}
		ext := strings.ToLower(filepath.Ext(base))
		if !allowedPackFileExts[ext] {
			return nil
		}
		fileCount++
		if fileCount > maxImportPackFiles {
			return errors.New("素材目录内文件数量超过 250 个上限")
		}
		finfo, err := d.Info()
		if err != nil || !finfo.Mode().IsRegular() {
			return nil
		}
		totalBytes += finfo.Size()
		if totalBytes > MaxImportPackUnpackedBytes {
			return ErrPackArchiveTooLarge
		}
		dst := filepath.Join(tmpDir, rel)
		if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
			return err
		}
		srcFile, err := os.Open(path)
		if err != nil {
			return err
		}
		defer srcFile.Close()
		dstFile, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
		if err != nil {
			return err
		}
		defer dstFile.Close()
		_, err = io.Copy(dstFile, srcFile)
		return err
	})
	if err != nil {
		return model.PackManifest{}, err
	}

	if params.Name == "" {
		params.Name = filepath.Base(cleanDir)
	}
	return l.finalizeExtractedPackDir(&tmpDir, params)
}

func (l *Loader) finalizeExtractedPackDir(tmpDirPtr *string, params ImportPackParams) (model.PackManifest, error) {
	tmpDir := *tmpDirPtr
	manifestPath := filepath.Join(tmpDir, "pack.json")
	var manifest model.PackManifest
	raw, err := os.ReadFile(manifestPath)
	if err == nil {
		if err := json.Unmarshal(raw, &manifest); err != nil {
			return model.PackManifest{}, fmt.Errorf("pack.json 解析失败：%w", err)
		}
	} else {
		// Auto-synthesize manifest if folder/zip contains videos/idle.mp4
		if _, statErr := os.Stat(filepath.Join(tmpDir, "videos", "idle.mp4")); statErr == nil {
			fallbackName := strings.TrimSpace(params.Name)
			if fallbackName == "" {
				fallbackName = "自定义视频角色"
			}
			manifest = buildDefaultVideoManifest("", fallbackName, fallbackName, normalizeArchetype(params.Archetype))
			// Auto-discover extra videos/*.mp4
			if entries, rdErr := os.ReadDir(filepath.Join(tmpDir, "videos")); rdErr == nil {
				for _, e := range entries {
					if !e.IsDir() && strings.ToLower(filepath.Ext(e.Name())) == ".mp4" {
						clipID := strings.TrimSuffix(e.Name(), filepath.Ext(e.Name()))
						if validPackDirIDRe.MatchString(clipID) {
							manifest.Videos[clipID] = "videos/" + e.Name()
						}
					}
				}
			}
		} else {
			return model.PackManifest{}, ErrPackMissingManifest
		}
	}

	if n := strings.TrimSpace(params.Name); n != "" {
		manifest.Name = n
	}
	if sn := strings.TrimSpace(params.SelfName); sn != "" {
		manifest.SelfName = sn
	}
	if manifest.Name == "" {
		manifest.Name = "自定义角色"
	}
	if manifest.SelfName == "" {
		manifest.SelfName = manifest.Name
	}
	if manifest.Archetype == "" {
		manifest.Archetype = normalizeArchetype(params.Archetype)
	}

	packID := generateCustomPackDirID(manifest.ID, manifest.Name)
	manifest.ID = packID
	if err := writePackManifestFile(manifestPath, manifest); err != nil {
		return model.PackManifest{}, err
	}

	return l.finalizeImportedPackDir(tmpDirPtr, packID, params)
}

func (l *Loader) finalizeImportedPackDir(tmpDirPtr *string, packID string, _ ImportPackParams) (model.PackManifest, error) {
	tmpDir := *tmpDirPtr
	raw, err := os.ReadFile(filepath.Join(tmpDir, "pack.json"))
	if err != nil {
		return model.PackManifest{}, err
	}
	var m model.PackManifest
	if err := json.Unmarshal(raw, &m); err != nil {
		return model.PackManifest{}, err
	}
	m.ID = packID
	if err := l.validatePackAssetsInDir(l.packsDir, filepath.Base(tmpDir), m); err != nil {
		return model.PackManifest{}, fmt.Errorf("素材包资产校验失败：%w", err)
	}

	finalDir := filepath.Join(l.packsDir, packID)
	if _, err := os.Stat(finalDir); err == nil {
		// Avoid accidental overwrite; append random suffix
		packID = generateCustomPackDirID("", m.Name)
		m.ID = packID
		if err := writePackManifestFile(filepath.Join(tmpDir, "pack.json"), m); err != nil {
			return model.PackManifest{}, err
		}
		finalDir = filepath.Join(l.packsDir, packID)
	}

	if err := os.Rename(tmpDir, finalDir); err != nil {
		return model.PackManifest{}, fmt.Errorf("commit imported pack: %w", err)
	}
	*tmpDirPtr = "" // moved cleanly, prevent deferred remove

	l.InvalidateCache()
	if loaded, ok := l.Get(packID); ok {
		return loaded, nil
	}
	return m, nil
}

// DeleteCustomPack removes a user-imported custom pack directory (built-in packs are protected).
func (l *Loader) DeleteCustomPack(packID string) error {
	id := strings.TrimSpace(packID)
	if !validPackDirIDRe.MatchString(id) || strings.HasPrefix(id, "_") {
		return ErrInvalidPath
	}
	if IsBuiltinPack(id) {
		return ErrPackBuiltinProtected
	}
	target := filepath.Join(l.packsDir, id)
	if !strings.HasPrefix(filepath.Clean(target), filepath.Clean(l.packsDir)+string(os.PathSeparator)) {
		return ErrInvalidPath
	}
	info, err := os.Lstat(target)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return ErrPackNotFound
		}
		return err
	}
	if !info.IsDir() {
		return ErrPackNotFound
	}
	if err := os.RemoveAll(target); err != nil {
		return err
	}
	l.InvalidateCache()
	return nil
}

func detectZipCommonPrefix(files []*zip.File) string {
	var top string
	for _, zf := range files {
		name := strings.ReplaceAll(zf.Name, "\\", "/")
		if strings.HasPrefix(name, "__MACOSX/") || name == "" {
			continue
		}
		parts := strings.Split(strings.TrimPrefix(name, "/"), "/")
		if len(parts) < 2 {
			return ""
		}
		if top == "" {
			top = parts[0]
		} else if top != parts[0] {
			return ""
		}
	}
	if top == "" || top == "videos" || top == "thumbs" || top == "sprites" || top == "model" {
		return ""
	}
	return top + "/"
}

func buildDefaultVideoManifest(packID, name, selfName, arch string) model.PackManifest {
	return model.PackManifest{
		ID:          packID,
		Name:        name,
		SelfName:    selfName,
		Engine:      "video",
		Archetype:   arch,
		Emoji:       "🎬",
		Tagline:      "用户导入的自定义透明视频角色",
		CharacterBio: "通过本地视频素材包导入的桌面伴侣角色",
		BaseSize:    model.PackBaseSize{Width: 512, Height: 512},
		Anchor:      model.PackAnchor{BubbleOffsetY: 12},
		Videos: map[string]string{
			"idle": "videos/idle.mp4",
		},
		Animations: map[string][]string{
			"idle": {"idle"},
		},
		MotionCatalog: []model.PackMotionItem{
			{ID: "idle", Name: "日常待机", Category: "idle", Emoji: "✨"},
		},
		IdleThoughts: []model.PackIdleThought{
			{Icon: "✨", Text: fmt.Sprintf("我是 %s，正在桌面陪你写代码~", selfName)},
		},
	}
}

func writePackManifestFile(path string, m model.PackManifest) error {
	data, err := json.MarshalIndent(m, "", "  ")
	if err != nil {
		return err
	}
	data = append(data, '\n')
	return os.WriteFile(path, data, 0o644)
}
