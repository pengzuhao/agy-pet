package packs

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
	"strings"
	"unicode"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

// MaxImport3DBytes caps custom 3D .vrm / .glb / .fbx uploads (>= 100 MiB for HD PBR 3D models).
const MaxImport3DBytes int64 = 120 << 20

var (
	ErrInvalidGLTFMagic  = errors.New("invalid 3D binary header: expected glTF magic (0x67 0x6C 0x54 0x46)")
	ErrInvalidFBXMagic   = errors.New("invalid FBX header: expected Kaydara FBX Binary or ASCII FBX header")
	ErrUnsupportedFormat = errors.New("unsupported 3D file extension: only .vrm, .glb, and .fbx are allowed")
	ErrFileTooLarge      = errors.New("3D model file exceeds 120MB limit")
	ErrMissingModelInput = errors.New("missing 3D model file or filePath")
)

var (
	gltfBinaryMagic = [4]byte{0x67, 0x6C, 0x54, 0x46} // "glTF"
	fbxBinaryPrefix = []byte("Kaydara FBX Binary")
)

// Import3DParams describes a custom 3D (.vrm / .glb / .fbx) character import request.
type Import3DParams struct {
	FilePath    string
	Reader      io.Reader
	FileName    string
	Name        string
	SelfName    string
	Archetype   string
	Accessories []string
}

// HasGLTFBinaryMagic reports whether header starts with the 4-byte glTF Binary magic "glTF" (0x67 0x6C 0x54 0x46).
func HasGLTFBinaryMagic(header []byte) bool {
	return len(header) >= 4 &&
		header[0] == gltfBinaryMagic[0] &&
		header[1] == gltfBinaryMagic[1] &&
		header[2] == gltfBinaryMagic[2] &&
		header[3] == gltfBinaryMagic[3]
}

// HasFBXHeader reports whether header starts with Kaydara FBX Binary magic or a valid ASCII FBX header.
func HasFBXHeader(header []byte) bool {
	if bytes.HasPrefix(header, fbxBinaryPrefix) {
		return true
	}
	trimmed := bytes.TrimPrefix(header, []byte{0xEF, 0xBB, 0xBF})
	trimmed = bytes.TrimLeft(trimmed, " \t\r\n")
	if bytes.HasPrefix(trimmed, []byte("FBXHeaderExtension")) {
		return true
	}
	if bytes.HasPrefix(trimmed, []byte("; FBX")) {
		return true
	}
	return false
}

func hasPathTraversalSegment(raw string) bool {
	if strings.ContainsRune(raw, 0) {
		return true
	}
	normalized := strings.ReplaceAll(raw, "\\", "/")
	for _, seg := range strings.Split(normalized, "/") {
		if seg == ".." {
			return true
		}
	}
	return false
}

func validateImportSourcePath(rawPath string) (string, error) {
	rawPath = strings.TrimSpace(rawPath)
	if rawPath == "" || hasPathTraversalSegment(rawPath) {
		return "", ErrInvalidPath
	}
	cleanPath := filepath.Clean(rawPath)
	if !filepath.IsAbs(cleanPath) {
		return "", ErrInvalidPath
	}
	ext := strings.ToLower(filepath.Ext(cleanPath))
	if !isSupported3DExt(ext) {
		return "", ErrUnsupportedFormat
	}
	// Reject symlinks directly so attackers cannot point a .vrm/.glb/.fbx symlink at arbitrary local files.
	linfo, err := os.Lstat(cleanPath)
	if err != nil {
		return "", fmt.Errorf("open model file: %w", err)
	}
	if linfo.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("%w: symlinks are not allowed", ErrInvalidPath)
	}
	if !linfo.Mode().IsRegular() {
		return "", fmt.Errorf("%w: invalid model file path %q", ErrInvalidPath, cleanPath)
	}
	realPath, err := filepath.EvalSymlinks(cleanPath)
	if err != nil {
		return "", fmt.Errorf("resolve model file: %w", err)
	}
	realExt := strings.ToLower(filepath.Ext(realPath))
	if !isSupported3DExt(realExt) {
		return "", ErrUnsupportedFormat
	}
	rinfo, err := os.Stat(realPath)
	if err != nil {
		return "", fmt.Errorf("open model file: %w", err)
	}
	if !rinfo.Mode().IsRegular() {
		return "", fmt.Errorf("%w: invalid model file path %q", ErrInvalidPath, cleanPath)
	}
	if rinfo.Size() > MaxImport3DBytes {
		return "", ErrFileTooLarge
	}
	return realPath, nil
}

func isSupported3DExt(ext string) bool {
	return ext == ".vrm" || ext == ".glb" || ext == ".fbx"
}

// ParseAccessoriesList parses accessories supplied either as JSON array strings (e.g. `["red_scarf","cat_ears"]`),
// comma-separated strings (e.g. `"red_scarf,cat_ears"`), or multiple form field values.
func ParseAccessoriesList(rawValues []string) []string {
	out := make([]string, 0, len(rawValues))
	seen := make(map[string]bool)
	addToken := func(tok string) {
		clean := sanitizeAccessoryID(tok)
		if clean != "" && !seen[clean] {
			seen[clean] = true
			out = append(out, clean)
		}
	}

	for _, raw := range rawValues {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			continue
		}
		if strings.HasPrefix(trimmed, "[") {
			var arr []string
			if err := json.Unmarshal([]byte(trimmed), &arr); err == nil {
				for _, item := range arr {
					addToken(item)
				}
				continue
			}
		}
		for _, part := range strings.Split(trimmed, ",") {
			addToken(part)
		}
	}
	return out
}

func sanitizeAccessoryID(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return ""
	}
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// Import3D validates and imports a custom .vrm or .glb 3D model into <packsDir>/<packId>/,
// generates a complete contract-v3 pack.json with 7 archetype-matched idleThoughts,
// refreshes the pack list, and returns the resulting PackManifest.
func (l *Loader) Import3D(params Import3DParams) (model.PackManifest, error) {
	var src io.Reader
	var closer io.Closer
	origName := strings.TrimSpace(params.FileName)

	if strings.TrimSpace(params.FilePath) != "" {
		realPath, err := validateImportSourcePath(params.FilePath)
		if err != nil {
			return model.PackManifest{}, err
		}
		if origName == "" {
			origName = filepath.Base(realPath)
		}
		f, err := os.Open(realPath)
		if err != nil {
			return model.PackManifest{}, fmt.Errorf("open model file: %w", err)
		}
		finfo, err := f.Stat()
		if err != nil || !finfo.Mode().IsRegular() {
			f.Close()
			return model.PackManifest{}, ErrInvalidPath
		}
		if finfo.Size() > MaxImport3DBytes {
			f.Close()
			return model.PackManifest{}, ErrFileTooLarge
		}
		src = f
		closer = f
	} else if params.Reader != nil {
		if strings.ContainsRune(origName, 0) {
			return model.PackManifest{}, ErrInvalidPath
		}
		origName = filepath.Base(strings.ReplaceAll(origName, "\\", "/"))
		if origName == "." || origName == ".." || origName == "/" {
			origName = ""
		}
		src = params.Reader
	} else {
		return model.PackManifest{}, ErrMissingModelInput
	}
	if closer != nil {
		defer closer.Close()
	}

	ext := strings.ToLower(filepath.Ext(origName))
	if ext == "" {
		ext = ".vrm"
	} else if !isSupported3DExt(ext) {
		return model.PackManifest{}, ErrUnsupportedFormat
	}

	// Strictly verify binary/header magic before creating any directories on disk.
	var headerPrefix []byte
	if ext == ".fbx" {
		var fbxBuf [64]byte
		n, err := io.ReadFull(src, fbxBuf[:])
		if err != nil && !errors.Is(err, io.ErrUnexpectedEOF) && !errors.Is(err, io.EOF) {
			return model.PackManifest{}, ErrInvalidFBXMagic
		}
		if n < 8 || !HasFBXHeader(fbxBuf[:n]) {
			return model.PackManifest{}, ErrInvalidFBXMagic
		}
		headerPrefix = fbxBuf[:n]
	} else {
		var magicBuf [4]byte
		if _, err := io.ReadFull(src, magicBuf[:]); err != nil {
			return model.PackManifest{}, ErrInvalidGLTFMagic
		}
		if !HasGLTFBinaryMagic(magicBuf[:]) {
			return model.PackManifest{}, ErrInvalidGLTFMagic
		}
		headerPrefix = magicBuf[:]
	}

	archetype := normalizeArchetype(params.Archetype)
	baseStem := strings.TrimSuffix(origName, filepath.Ext(origName))
	displayName := strings.TrimSpace(params.Name)
	if displayName == "" {
		displayName = strings.TrimSpace(baseStem)
	}
	if displayName == "" {
		displayName = "自定义 3D 伙伴"
	}
	selfName := strings.TrimSpace(params.SelfName)
	if selfName == "" {
		selfName = displayName
	}

	packID, err := l.generateUniqueCustomPackID(displayName, baseStem, archetype)
	if err != nil {
		return model.PackManifest{}, err
	}

	baseAbs, err := filepath.Abs(l.packsDir)
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("resolve packs dir: %w", err)
	}
	packDir := filepath.Clean(filepath.Join(baseAbs, packID))
	if rel, err := filepath.Rel(baseAbs, packDir); err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(os.PathSeparator)) {
		return model.PackManifest{}, ErrInvalidPath
	}
	modelDir := filepath.Join(packDir, "model")
	if err := os.MkdirAll(modelDir, 0o755); err != nil {
		return model.PackManifest{}, fmt.Errorf("create pack directory: %w", err)
	}

	committed := false
	defer func() {
		if !committed {
			_ = os.RemoveAll(packDir)
		}
	}()

	modelFileName := "avatar" + ext
	modelRelPath := "model/" + modelFileName
	dstModelPath := filepath.Join(modelDir, modelFileName)

	outFile, err := os.OpenFile(dstModelPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("create model file: %w", err)
	}

	combined := io.MultiReader(bytes.NewReader(headerPrefix), src)
	// Allow up to MaxImport3DBytes total; reading MaxImport3DBytes+1 detects oversize streams cleanly.
	written, copyErr := io.Copy(outFile, io.LimitReader(combined, MaxImport3DBytes+1))
	closeErr := outFile.Close()
	if copyErr != nil {
		return model.PackManifest{}, fmt.Errorf("write model file: %w", copyErr)
	}
	if closeErr != nil {
		return model.PackManifest{}, fmt.Errorf("close model file: %w", closeErr)
	}
	if written > MaxImport3DBytes {
		return model.PackManifest{}, ErrFileTooLarge
	}

	accessories := ParseAccessoriesList(params.Accessories)
	manifest := buildImportedV3Manifest(packID, displayName, selfName, archetype, modelRelPath, accessories)

	manifestJSON, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return model.PackManifest{}, fmt.Errorf("encode pack.json: %w", err)
	}
	manifestJSON = append(manifestJSON, '\n')
	if err := os.WriteFile(filepath.Join(packDir, "pack.json"), manifestJSON, 0o644); err != nil {
		return model.PackManifest{}, fmt.Errorf("write pack.json: %w", err)
	}

	committed = true
	l.InvalidateCache()

	// Hot-refresh via Loader.Get (which runs Loader.List + ValidatePackAssets).
	loaded, ok := l.Get(packID)
	if !ok {
		_ = os.RemoveAll(packDir)
		l.InvalidateCache()
		return model.PackManifest{}, fmt.Errorf("imported pack %q failed post-import validation", packID)
	}
	return loaded, nil
}

func normalizeArchetype(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "ojou":
		return "ojou"
	case "genki":
		return "genki"
	case "moe":
		return "moe"
	default:
		return "moe"
	}
}

func (l *Loader) generateUniqueCustomPackID(displayName, fileStem, archetype string) (string, error) {
	slug := asciiSlug(displayName)
	if slug == "" {
		slug = asciiSlug(fileStem)
	}
	if slug == "" {
		slug = archetype
	}
	if slug == "" {
		slug = "vrm"
	}
	if len(slug) > 20 {
		slug = strings.Trim(slug[:20], "-")
	}
	if slug == "" {
		slug = "vrm"
	}

	if err := os.MkdirAll(l.packsDir, 0o755); err != nil {
		return "", fmt.Errorf("ensure packs dir: %w", err)
	}

	for attempt := 0; attempt < 16; attempt++ {
		var rnd [3]byte
		if _, err := rand.Read(rnd[:]); err != nil {
			return "", fmt.Errorf("generate short id: %w", err)
		}
		shortID := hex.EncodeToString(rnd[:])
		candidate := fmt.Sprintf("custom-%s-%s", slug, shortID)
		if _, err := os.Stat(filepath.Join(l.packsDir, candidate)); errors.Is(err, os.ErrNotExist) {
			return candidate, nil
		}
	}
	return "", errors.New("failed to allocate unique custom packId")
}

func asciiSlug(s string) string {
	var b strings.Builder
	prevDash := false
	for _, r := range strings.ToLower(strings.TrimSpace(s)) {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			prevDash = false
		case unicode.IsSpace(r) || r == '-' || r == '_' || r == '.':
			if b.Len() > 0 && !prevDash {
				b.WriteByte('-')
				prevDash = true
			}
		}
	}
	return strings.Trim(b.String(), "-")
}

func buildImportedV3Manifest(packID, name, selfName, archetype, modelRelPath string, accessories []string) model.PackManifest {
	if accessories == nil {
		accessories = []string{}
	}

	var (
		recPersona       string
		recVoice         string
		proportionPreset string
		lightingPreset   string
		emoji            string
		category         string
		accent           []string
		bio              string
		idleThoughts     []model.PackIdleThought
		animations       map[string][]string
	)

	switch archetype {
	case "ojou":
		recPersona = "gentle_sister"
		recVoice = "lazy_oneesan"
		proportionPreset = "tall_queen"
		lightingPreset = "warm_anime"
		emoji = "👑"
		category = "自定义 3D 御姐"
		accent = []string{"#C084FC", "#F472B6"}
		bio = fmt.Sprintf("从容优雅、温柔可靠的 3D 桌面伴侣「%s」，既懂代码节奏也懂在深夜替你稳住心情。", selfName)
		idleThoughts = []model.PackIdleThought{
			{Icon: "☕", Text: "先喝口热咖啡，别把肩膀绷得太紧啦~", Prop: "coffee"},
			{Icon: "📖", Text: "我在旁边静静帮你看着这段逻辑呢。", Prop: "book"},
			{Icon: "🎵", Text: "放首舒缓的曲子，按自己的节奏慢慢写就好♪", Prop: "music"},
			{Icon: "✨", Text: "今天的状态很稳，难题也会迎刃而解的。", Prop: "stars"},
			{Icon: "🧋", Text: "忙完这一阵，奖励自己一杯三分糖热奶茶吧。", Prop: "boba"},
			{Icon: "🍵", Text: "热茶刚泡好，喘口气再继续敲键盘吧。", Prop: "steam"},
			{Icon: "💤", Text: "累了就靠着椅背眯一会儿，桌面有我守着。", Prop: "zzz"},
		}
		animations = map[string][]string{
			"idle":     {"/packs/_animations/vrma/relax.vrma", "/packs/_animations/vrma/model_pose.vrma", "/packs/_animations/vrma/lookaround.vrma"},
			"thinking": {"/packs/_animations/vrma/thinking.vrma"},
			"working":  {"/packs/_animations/bvh/sit_idle3.bvh", "/packs/_animations/bvh/action_gaming.bvh"},
			"speaking": {"/packs/_animations/vrma/greeting2.vrma", "/packs/_animations/bvh/caring.bvh"},
			"happy":    {"/packs/_animations/vrma/clapping.vrma", "/packs/_animations/vrma/greeting.vrma"},
			"jealous":  {"/packs/_animations/vrma/angry.vrma"},
			"error":    {"/packs/_animations/vrma/sad.vrma"},
			"approval": {"/packs/_animations/vrma/surprised.vrma"},
			"sleeping": {"/packs/_animations/vrma/sleepy.vrma"},
			"walk":     {"/packs/_animations/bvh/action_walk.bvh"},
		}
	case "genki":
		recPersona = "sarcastic_buddy"
		recVoice = "genki_girl"
		proportionPreset = "moe"
		lightingPreset = "warm_anime"
		emoji = "⚡"
		category = "自定义 3D 活力"
		accent = []string{"#F59E0B", "#FB7185"}
		bio = fmt.Sprintf("元气爆棚、接梗飞快的 3D 桌面搭子「%s」，吐槽精准、排查 Bug 干劲十足。", selfName)
		idleThoughts = []model.PackIdleThought{
			{Icon: "☕", Text: "冰美式续命到位，下午继续跟需求大战三百回合！", Prop: "coffee"},
			{Icon: "🧋", Text: "加冰波霸奶茶走起，写代码手速直接翻倍！", Prop: "boba"},
			{Icon: "🍜", Text: "搞定这个模块今晚必须加个溏心蛋拉面！", Prop: "ramen"},
			{Icon: "🎵", Text: "BGM 一响，今天争取零报错一把过♪", Prop: "music"},
			{Icon: "📖", Text: "让我瞄一眼这是谁留下的神秘祖传逻辑……", Prop: "book"},
			{Icon: "✨", Text: "手感火热！感觉今天能把积压的任务全清了！", Prop: "stars"},
			{Icon: "💤", Text: "原地待机省电两分钟，来活随时摇我！", Prop: "zzz"},
		}
		animations = map[string][]string{
			"idle":     {"/packs/_animations/bvh/neutral_idle.bvh", "/packs/_animations/vrma/motion_pose.vrma", "/packs/_animations/vrma/hello.vrma"},
			"thinking": {"/packs/_animations/bvh/curiosity.bvh"},
			"working":  {"/packs/_animations/bvh/action_gaming.bvh"},
			"speaking": {"/packs/_animations/vrma/greeting2.vrma", "/packs/_animations/vrma/relax.vrma"},
			"happy":    {"/packs/_animations/vrma/jump.vrma", "/packs/_animations/bvh/dance_rumba.bvh"},
			"jealous":  {"/packs/_animations/bvh/annoyance.bvh", "/packs/_animations/vrma/angry.vrma"},
			"error":    {"/packs/_animations/vrma/sad.vrma"},
			"approval": {"/packs/_animations/vrma/surprised.vrma"},
			"sleeping": {"/packs/_animations/vrma/sleepy.vrma"},
			"walk":     {"/packs/_animations/bvh/action_walk.bvh", "/packs/_animations/bvh/action_jog.bvh"},
		}
	default: // "moe"
		archetype = "moe"
		recPersona = "genki_helper"
		recVoice = "mochi_moe"
		proportionPreset = "moe"
		lightingPreset = "soft_pastel"
		emoji = "✨"
		category = "自定义 3D 萌宠"
		accent = []string{"#60A5FA", "#F472B6"}
		bio = fmt.Sprintf("软萌治愈、乖巧贴心的 3D 桌面小伙伴「%s」，最喜欢守在桌角陪你干饭和写代码。", selfName)
		idleThoughts = []model.PackIdleThought{
			{Icon: "✨", Text: "悄悄许个愿：今天写的代码一遍全绿零报错✨", Prop: "stars"},
			{Icon: "🧋", Text: "写累了要不要喝口甜甜的珍珠奶茶充充电呀~", Prop: "boba"},
			{Icon: "🍜", Text: "热乎乎的汤面最治愈啦，忙完记得按时吃饭哦！", Prop: "ramen"},
			{Icon: "🍚", Text: "暖呼呼的热气飘起来啦，闻着心情都变好咯~", Prop: "steam"},
			{Icon: "🎵", Text: "哼着小歌陪你守着终端，今天也要开开心心♪", Prop: "music"},
			{Icon: "📖", Text: "偷偷探头瞄一眼屏幕，你认真的样子超厉害！", Prop: "book"},
			{Icon: "💤", Text: "趴在桌角打个小瞌睡…呼呼…叫我马上醒哦…", Prop: "zzz"},
		}
		animations = map[string][]string{
			"idle":     {"/packs/_animations/vrma/relax.vrma", "/packs/_animations/vrma/peace_sign.vrma", "/packs/_animations/vrma/blush.vrma"},
			"thinking": {"/packs/_animations/vrma/thinking.vrma"},
			"working":  {"/packs/_animations/bvh/action_gaming.bvh", "/packs/_animations/bvh/sit_idle3.bvh"},
			"speaking": {"/packs/_animations/bvh/caring.bvh", "/packs/_animations/vrma/greeting2.vrma"},
			"happy":    {"/packs/_animations/vrma/peace_sign.vrma", "/packs/_animations/vrma/spin.vrma"},
			"jealous":  {"/packs/_animations/vrma/angry.vrma"},
			"error":    {"/packs/_animations/vrma/sad.vrma"},
			"approval": {"/packs/_animations/vrma/surprised.vrma"},
			"sleeping": {"/packs/_animations/vrma/sleepy.vrma"},
			"walk":     {"/packs/_animations/bvh/action_walk.bvh"},
		}
	}

	return model.PackManifest{
		ID:                   packID,
		Name:                 name,
		SelfName:             selfName,
		CharacterBio:         bio,
		Engine:               "vrm",
		Archetype:            archetype,
		RecommendedPersonaID: recPersona,
		RecommendedVoiceID:   recVoice,
		IdleThoughts:         idleThoughts,
		Model:                modelRelPath,
		ModelURL:             modelRelPath,
		Framing: &model.PackFraming{
			Scale:   1.0,
			OffsetY: 0.0,
			CameraZ: 2.35,
			LookAtY: 0.88,
			FOV:     28,
		},
		Customization: &model.PackCustomization{
			ProportionPreset: proportionPreset,
			Accessories:      accessories,
			LightingPreset:   lightingPreset,
		},
		Animations:   animations,
		Tagline:      fmt.Sprintf("自定义导入 3D 角色「%s」", selfName),
		Emoji:        emoji,
		Category:     category,
		Tags:         []string{"3D VRM", "自定义导入", selfName},
		Accent:       accent,
		Author:       "custom-import",
		DefaultScale: 1.0,
		BaseSize:     model.PackBaseSize{Width: 220, Height: 240},
		Anchor:       model.PackAnchor{BubbleOffsetY: -12},
		States:       map[string]model.PackStateAsset{},
	}
}
