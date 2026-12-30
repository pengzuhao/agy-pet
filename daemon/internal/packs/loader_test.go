package packs

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func TestLoaderCanonicalPackOrdering(t *testing.T) {
	root := t.TempDir()
	ids := []string{"zeta-pack", "dafeiyu", "doubao-hanpi", "claude-ojou", "gemini-chan", "custom-demo"}
	for _, id := range ids {
		dir := filepath.Join(root, "packs", id, "sprites")
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "idle.png"), []byte("PNG"), 0o644); err != nil {
			t.Fatal(err)
		}
		manifest := `{"id":"` + id + `","name":"` + id + `","engine":"sprite","states":{"idle":"sprites/idle.png"}}`
		if err := os.WriteFile(filepath.Join(root, "packs", id, "pack.json"), []byte(manifest), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	loader := NewLoader(root)
	list := loader.List()
	want := []string{"custom-demo", "gemini-chan", "claude-ojou", "doubao-hanpi", "dafeiyu", "zeta-pack"}
	if len(list) != len(want) {
		t.Fatalf("expected %d packs, got %d", len(want), len(list))
	}
	for i, w := range want {
		if list[i].ID != w {
			t.Fatalf("index %d: want %q, got %q", i, w, list[i].ID)
		}
	}
}

func TestLoaderListAndAntiTraversal(t *testing.T) {
	root := t.TempDir()
	packDir := filepath.Join(root, "packs", "gemini-chan", "sprites")
	if err := os.MkdirAll(packDir, 0o755); err != nil {
		t.Fatal(err)
	}
	manifest := `{"id":"gemini-chan","name":"Gemini 猫娘","author":"agy-pet","defaultScale":1.0,"baseSize":{"width":180,"height":180},"anchor":{"bubbleOffsetY":-12},"states":{"idle":{"asset":"sprites/idle.png","type":"image","motion":"breathe"}}}`
	if err := os.WriteFile(filepath.Join(root, "packs", "gemini-chan", "pack.json"), []byte(manifest), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(packDir, "idle.png"), []byte("PNGDATA"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "secret.txt"), []byte("SECRET"), 0o644); err != nil {
		t.Fatal(err)
	}

	loader := NewLoader(root)
	list := loader.List()
	if len(list) != 1 || list[0].ID != "gemini-chan" {
		t.Fatalf("unexpected pack list: %+v", list)
	}

	resolved, err := loader.ResolveAsset("gemini-chan", "sprites/idle.png")
	if err != nil {
		t.Fatalf("expected valid asset, got %v", err)
	}
	if filepath.Base(resolved) != "idle.png" {
		t.Fatalf("unexpected resolved path: %s", resolved)
	}

	badCases := [][2]string{
		{"gemini-chan", "../../secret.txt"},
		{"gemini-chan", "../gemini-chan/sprites/idle.png"},
		{"../packs", "gemini-chan/sprites/idle.png"},
		{"gemini-chan", "/etc/passwd"},
		{"gemini-chan", `..\..\secret.txt`},
	}
	for _, tc := range badCases {
		if _, err := loader.ResolveAsset(tc[0], tc[1]); err == nil {
			t.Errorf("expected traversal rejection for (%q, %q)", tc[0], tc[1])
		}
	}
}

func TestLoaderMultiFrameAndPriorityFallback(t *testing.T) {
	root := t.TempDir()

	writeFile := func(rel string) {
		p := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte("PNGDATA"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// 1. Multi-frame Shimeji pack: dafeiyu
	for _, f := range []string{
		"packs/dafeiyu/sprites/idle.png",
		"packs/dafeiyu/sprites/idle_blink.png",
		"packs/dafeiyu/sprites/walk_1.png",
		"packs/dafeiyu/sprites/walk_2.png",
		"packs/dafeiyu/sprites/walk_3.png",
		"packs/dafeiyu/sprites/walk_4.png",
		"packs/dafeiyu/sprites/speaking_1.png",
		"packs/dafeiyu/sprites/speaking_2.png",
		"packs/dafeiyu/sprites/dragged_1.png",
		"packs/dafeiyu/sprites/dragged_2.png",
		"packs/dafeiyu/sprites/peek.png",
	} {
		writeFile(f)
	}
	dafeiyuManifest := `{
		"id": "dafeiyu",
		"name": "大肥鱼 · 干饭 DeepSeek",
		"engine": "sprite",
		"archetype": "moe",
		"author": "agy-pet",
		"states": {
			"idle": { "file": "sprites/idle.png", "blink": "sprites/idle_blink.png" },
			"walk": { "frames": ["sprites/walk_1.png", "sprites/walk_2.png", "sprites/walk_3.png", "sprites/walk_4.png"], "fps": 7 },
			"speaking": { "frames": ["sprites/idle.png", "sprites/speaking_1.png", "sprites/speaking_2.png"], "mode": "lipsync" },
			"dragged": { "frames": ["sprites/dragged_1.png", "sprites/dragged_2.png"], "fps": 6 },
			"peek": { "file": "sprites/peek.png" }
		}
	}`
	if err := os.WriteFile(filepath.Join(root, "packs", "dafeiyu", "pack.json"), []byte(dafeiyuManifest), 0o644); err != nil {
		t.Fatal(err)
	}

	// 2. Broken pack with a missing frame file MUST be rejected by List() and ValidatePackAssets()
	writeFile("packs/broken-pack/sprites/idle.png")
	brokenManifest := `{
		"id": "broken-pack",
		"name": "Broken",
		"engine": "sprite",
		"states": {
			"idle": { "file": "sprites/idle.png", "blink": "sprites/missing_blink.png" },
			"walk": { "frames": ["sprites/walk_missing.png"], "fps": 6 }
		}
	}`
	if err := os.WriteFile(filepath.Join(root, "packs", "broken-pack", "pack.json"), []byte(brokenManifest), 0o644); err != nil {
		t.Fatal(err)
	}

	// 3. Second valid pack: doubao-hanpi
	writeFile("packs/doubao-hanpi/sprites/idle.png")
	hanpiManifest := `{"id":"doubao-hanpi","name":"憨批豆包","engine":"sprite","states":{"idle":"sprites/idle.png"}}`
	if err := os.WriteFile(filepath.Join(root, "packs", "doubao-hanpi", "pack.json"), []byte(hanpiManifest), 0o644); err != nil {
		t.Fatal(err)
	}

	loader := NewLoader(root)
	list := loader.List()
	if len(list) != 2 {
		t.Fatalf("expected 2 valid packs (broken-pack excluded), got %d: %+v", len(list), list)
	}

	// Canonical ordering: curated pack (doubao-hanpi) before non-curated pack (dafeiyu)
	var df *model.PackManifest
	for i := range list {
		if list[i].ID == "dafeiyu" {
			df = &list[i]
			break
		}
	}
	if df == nil || df.Archetype != "moe" {
		t.Fatalf("expected dafeiyu with archetype moe in list, got %+v", list)
	}
	if df.States["idle"].Blink != "sprites/idle_blink.png" {
		t.Fatalf("blink field not parsed: %+v", df.States["idle"])
	}
	if len(df.States["walk"].Frames) != 4 || df.States["walk"].FPS != 7 {
		t.Fatalf("walk frames/fps not parsed: %+v", df.States["walk"])
	}
	if df.States["speaking"].Mode != "lipsync" || len(df.States["speaking"].Frames) != 3 {
		t.Fatalf("speaking lipsync mode not parsed: %+v", df.States["speaking"])
	}

	// Round-trip serialization preserves frames, fps, blink, mode.
	encoded, err := json.Marshal(df)
	if err != nil {
		t.Fatalf("marshal dafeiyu failed: %v", err)
	}
	var roundTrip map[string]any
	if err := json.Unmarshal(encoded, &roundTrip); err != nil {
		t.Fatalf("unmarshal round-trip failed: %v", err)
	}
	statesMap := roundTrip["states"].(map[string]any)
	walkMap := statesMap["walk"].(map[string]any)
	if walkMap["fps"].(float64) != 7 || len(walkMap["frames"].([]any)) != 4 {
		t.Fatalf("round-trip walk mismatch: %+v", walkMap)
	}

	// Priority fallback: dafeiyu -> doujie-heisi -> claude-ojou -> gpt-dragon -> doubao-hanpi -> gemini-chan
	if got := loader.ResolveValidPackID("doujie"); got != "dafeiyu" {
		t.Fatalf("expected stale packId fallback to dafeiyu, got %q", got)
	}
	if got := loader.ResolveValidPackID("doubao-hanpi"); got != "doubao-hanpi" {
		t.Fatalf("expected valid packId preserved, got %q", got)
	}

	// Graceful defaults for legacy packs missing v2 fields (selfName, characterBio, recommendedPersonaId, recommendedVoiceId, idleThoughts).
	if df.SelfName != "大肥鱼" || df.RecommendedPersonaID != "genki_helper" || df.RecommendedVoiceID != "mochi_moe" || df.CharacterBio == "" || len(df.IdleThoughts) == 0 {
		t.Fatalf("expected graceful v2 defaults for dafeiyu, got %+v", df)
	}
	hanpi, ok := loader.Get("doubao-hanpi")
	if !ok || hanpi.SelfName != "憨批豆包" || hanpi.Archetype != "moe" || hanpi.RecommendedPersonaID != "silly_goof" || hanpi.RecommendedVoiceID != "hanpi_doubao" {
		t.Fatalf("expected graceful v2 defaults for doubao-hanpi via Get(), got ok=%v pack=%+v", ok, hanpi)
	}
}

func TestLoaderParsesExplicitV2PackMetadata(t *testing.T) {
	root := t.TempDir()
	spriteDir := filepath.Join(root, "packs", "custom-ojou", "sprites")
	if err := os.MkdirAll(spriteDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(spriteDir, "idle.png"), []byte("PNG"), 0o644); err != nil {
		t.Fatal(err)
	}
	manifest := `{
		"id": "custom-ojou",
		"name": "测试大小姐",
		"selfName": "雪乃大小姐",
		"characterBio": "端着红茶审查代码的大小姐。",
		"archetype": "ojou",
		"recommendedPersonaId": "kuudere_senpai",
		"recommendedVoiceId": "healing_loli",
		"idleThoughts": [
			{"icon": "☕", "text": "红茶泡好了", "prop": "coffee"}
		],
		"states": {"idle": "sprites/idle.png"}
	}`
	if err := os.WriteFile(filepath.Join(root, "packs", "custom-ojou", "pack.json"), []byte(manifest), 0o644); err != nil {
		t.Fatal(err)
	}

	loader := NewLoader(root)
	pk, ok := loader.Get("custom-ojou")
	if !ok {
		t.Fatal("expected custom-ojou pack to load")
	}
	if pk.SelfName != "雪乃大小姐" || pk.CharacterBio != "端着红茶审查代码的大小姐。" ||
		pk.Archetype != "ojou" || pk.RecommendedPersonaID != "kuudere_senpai" ||
		pk.RecommendedVoiceID != "mochi_moe" || len(pk.IdleThoughts) != 1 || pk.IdleThoughts[0].Prop != "coffee" {
		t.Fatalf("unexpected v2 pack fields: %+v", pk)
	}
}

func TestLoaderV3Pure3DPackAndSecurityValidation(t *testing.T) {
	root := t.TempDir()

	// Helper directories _animations and _vendor must be resolvable via ResolveAsset,
	// yet skipped when listing character packs.
	for _, rel := range []string{
		"packs/_animations/vrma/relax.vrma",
		"packs/_animations/bvh/action_walk.bvh",
		"packs/_vendor/three.module.min.js",
	} {
		full := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("glTF-ASSET"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// 1) Pure VRM pack with empty states {} and full v3 fields (framing, customization, animations).
	vrmModelDir := filepath.Join(root, "packs", "v3-dragon", "model")
	if err := os.MkdirAll(vrmModelDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(vrmModelDir, "avatar.vrm"), []byte("glTF\x02\x00\x00\x00\x10\x00\x00\x00"), 0o644); err != nil {
		t.Fatal(err)
	}
	v3Manifest := `{
		"id": "v3-dragon",
		"name": "G 姐 3D",
		"selfName": "G 姐",
		"engine": "vrm",
		"archetype": "ojou",
		"model": "model/avatar.vrm",
		"framing": {
			"scale": 1.08,
			"offsetY": -0.04,
			"cameraZ": 2.45,
			"lookAtY": 0.92,
			"fov": 28
		},
		"customization": {
			"proportionPreset": "tall_queen",
			"hairTint": "#E2E8F0",
			"eyeLeftTint": "#38BDF8",
			"eyeRightTint": "#F472B6",
			"accessories": ["dragon_horns", "dragon_wings", "dragon_tail"],
			"lightingPreset": "cool_cel"
		},
		"animations": {
			"idle": ["/packs/_animations/vrma/relax.vrma"],
			"walk": ["/packs/_animations/bvh/action_walk.bvh"]
		}
	}`
	if err := os.WriteFile(filepath.Join(root, "packs", "v3-dragon", "pack.json"), []byte(v3Manifest), 0o644); err != nil {
		t.Fatal(err)
	}

	// 2) Malicious VRM pack attempting model path traversal MUST be rejected.
	if err := os.WriteFile(filepath.Join(root, "outside.vrm"), []byte("glTF\x02\x00\x00\x00"), 0o644); err != nil {
		t.Fatal(err)
	}
	evilDir := filepath.Join(root, "packs", "evil-vrm")
	if err := os.MkdirAll(evilDir, 0o755); err != nil {
		t.Fatal(err)
	}
	evilManifest := `{"id":"evil-vrm","name":"Evil","engine":"vrm","model":"../../outside.vrm"}`
	if err := os.WriteFile(filepath.Join(evilDir, "pack.json"), []byte(evilManifest), 0o644); err != nil {
		t.Fatal(err)
	}

	// 3) VRM pack pointing to missing model file MUST be rejected.
	missingDir := filepath.Join(root, "packs", "missing-vrm")
	if err := os.MkdirAll(missingDir, 0o755); err != nil {
		t.Fatal(err)
	}
	missingManifest := `{"id":"missing-vrm","name":"Missing","engine":"vrm","model":"model/not_there.vrm"}`
	if err := os.WriteFile(filepath.Join(missingDir, "pack.json"), []byte(missingManifest), 0o644); err != nil {
		t.Fatal(err)
	}

	loader := NewLoader(root)
	list := loader.List()
	if len(list) != 1 || list[0].ID != "v3-dragon" {
		t.Fatalf("expected only v3-dragon to load, got %+v", list)
	}

	pk := list[0]
	if pk.Engine != "vrm" || pk.Model != "model/avatar.vrm" || len(pk.States) != 0 {
		t.Fatalf("unexpected v3 model/engine/states: %+v", pk)
	}
	if pk.Framing == nil || pk.Framing.Scale != 1.08 || pk.Framing.OffsetY != -0.04 || pk.Framing.CameraZ != 2.45 || pk.Framing.LookAtY != 0.92 || pk.Framing.FOV != 28 {
		t.Fatalf("unexpected v3 framing: %+v", pk.Framing)
	}
	if pk.Customization == nil || pk.Customization.ProportionPreset != "tall_queen" ||
		pk.Customization.HairTint != "#E2E8F0" || pk.Customization.EyeLeftTint != "#38BDF8" ||
		pk.Customization.EyeRightTint != "#F472B6" || pk.Customization.LightingPreset != "cool_cel" ||
		len(pk.Customization.Accessories) != 3 {
		t.Fatalf("unexpected v3 customization: %+v", pk.Customization)
	}
	if len(pk.Animations["idle"]) != 1 || pk.Animations["idle"][0] != "/packs/_animations/vrma/relax.vrma" {
		t.Fatalf("unexpected v3 animations: %+v", pk.Animations)
	}

	// Verify JSON serialization preserves all v3 keys.
	rawOut, err := json.Marshal(pk)
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(rawOut, &decoded); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"engine", "model", "framing", "customization", "animations"} {
		if _, exists := decoded[k]; !exists {
			t.Fatalf("marshaled PackManifest missing v3 key %q: %s", k, string(rawOut))
		}
	}

	// Verify _animations and _vendor resolve safely.
	if _, err := loader.ResolveAsset("_animations", "vrma/relax.vrma"); err != nil {
		t.Fatalf("expected _animations asset to resolve: %v", err)
	}
	if _, err := loader.ResolveAsset("_vendor", "three.module.min.js"); err != nil {
		t.Fatalf("expected _vendor asset to resolve: %v", err)
	}
}

func TestImport3DValidationArchetypesAndHotReload(t *testing.T) {
	root := t.TempDir()
	loader := NewLoader(root)

	validGLB := []byte{'g', 'l', 'T', 'F', 0x02, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 'J', 'S', 'O', 'N', '{', '}', ' ', ' '}

	// 1) Invalid magic header must fail and leave zero directories behind.
	badSrc := filepath.Join(t.TempDir(), "fake.vrm")
	if err := os.WriteFile(badSrc, []byte("PNG\r\nnot-a-gltf-binary"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := loader.Import3D(Import3DParams{FilePath: badSrc, Name: "非法模型"}); err == nil {
		t.Fatal("expected invalid glTF magic to be rejected")
	}
	if len(loader.List()) != 0 {
		t.Fatalf("expected zero packs after failed import, got %+v", loader.List())
	}

	// 2) Import all 3 archetypes and verify persona+voice mapping and 7 idleThoughts.
	cases := []struct {
		ext         string
		archetype   string
		name        string
		selfName    string
		accessories []string
		wantPersona string
		wantVoice   string
		wantModel   string
	}{
		{".vrm", "ojou", "黑丝御姐", "姐姐", []string{"red_scarf"}, "gentle_sister", "lazy_oneesan", "model/avatar.vrm"},
		{".glb", "moe", "糯米团子", "团子", []string{"rice_cooker,cat_ears"}, "genki_helper", "mochi_moe", "model/avatar.glb"},
		{".vrm", "genki", "元气搭子", "", []string{`["headphones","sunflower_pin"]`}, "sarcastic_buddy", "genki_girl", "model/avatar.vrm"},
	}

	for _, tc := range cases {
		srcFile := filepath.Join(t.TempDir(), "char"+tc.ext)
		if err := os.WriteFile(srcFile, validGLB, 0o644); err != nil {
			t.Fatal(err)
		}
		pk, err := loader.Import3D(Import3DParams{
			FilePath:    srcFile,
			Name:        tc.name,
			SelfName:    tc.selfName,
			Archetype:   tc.archetype,
			Accessories: tc.accessories,
		})
		if err != nil {
			t.Fatalf("Import3D(%s) failed: %v", tc.archetype, err)
		}
		if pk.Engine != "vrm" || pk.Model != tc.wantModel {
			t.Fatalf("unexpected engine/model for %s: %+v", tc.archetype, pk)
		}
		if pk.RecommendedPersonaID != tc.wantPersona || pk.RecommendedVoiceID != tc.wantVoice {
			t.Fatalf("archetype %s expected (%s, %s), got (%s, %s)",
				tc.archetype, tc.wantPersona, tc.wantVoice, pk.RecommendedPersonaID, pk.RecommendedVoiceID)
		}
		if len(pk.IdleThoughts) != 7 {
			t.Fatalf("expected 7 idleThoughts for %s, got %d", tc.archetype, len(pk.IdleThoughts))
		}
		if pk.Customization == nil || len(pk.Customization.Accessories) == 0 {
			t.Fatalf("expected parsed accessories for %s, got %+v", tc.archetype, pk.Customization)
		}
	}

	if got := len(loader.List()); got != 3 {
		t.Fatalf("expected 3 hot-loaded custom 3D packs, got %d", got)
	}

	// 3) FBX import (Kaydara binary + invalid FBX magic rejection) and Hunyuan FBX + textureSource + companionProp validation.
	badFBX := filepath.Join(t.TempDir(), "fake.fbx")
	if err := os.WriteFile(badFBX, []byte("PNG\r\nnot-an-fbx-file"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := loader.Import3D(Import3DParams{FilePath: badFBX, Name: "非法FBX"}); err == nil {
		t.Fatal("expected invalid FBX magic to be rejected")
	}

	validFBX := append([]byte("Kaydara FBX Binary  \x00\x1a\x00"), []byte{0x10, 0x1d, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}...)
	srcFBX := filepath.Join(t.TempDir(), "hunyuan_rigged.fbx")
	if err := os.WriteFile(srcFBX, validFBX, 0o644); err != nil {
		t.Fatal(err)
	}
	fbxPack, err := loader.Import3D(Import3DParams{
		FilePath:    srcFBX,
		Name:        "混元白龙女王",
		SelfName:    "G姐",
		Archetype:   "ojou",
		Accessories: []string{"dragon_wings", "dragon_tail"},
	})
	if err != nil {
		t.Fatalf("Import3D(.fbx) failed: %v", err)
	}
	if fbxPack.Engine != "vrm" || fbxPack.Model != "model/avatar.fbx" {
		t.Fatalf("expected engine=vrm model=model/avatar.fbx, got %+v", fbxPack)
	}

	// 4) Hunyuan 3D pack with avatar.fbx + textureSource + companionProp + security validation.
	hyDir := filepath.Join(root, "packs", "hunyuan-dafeiyu", "model")
	if err := os.MkdirAll(hyDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hyDir, "avatar.fbx"), validFBX, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hyDir, "mesh_pbr.glb"), validGLB, 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hyDir, "prop_rice_cooker.glb"), validGLB, 0o644); err != nil {
		t.Fatal(err)
	}
	hyManifest := `{
		"id": "hunyuan-dafeiyu",
		"name": "大肥鱼 1:1 混元 3D",
		"model": "model/avatar.fbx",
		"textureSource": "model/mesh_pbr.glb",
		"flipTextureY": true,
		"companionProp": "model/prop_rice_cooker.glb",
		"companionPropConfig": {"scale": 0.42, "x": 0.28, "y": 0, "z": 0.22},
		"animations": {
			"idle": ["model/anims/idle.fbx"],
			"walk": ["model/anims/walk.fbx"]
		}
	}`
	if err := os.WriteFile(filepath.Join(root, "packs", "hunyuan-dafeiyu", "pack.json"), []byte(hyManifest), 0o644); err != nil {
		t.Fatal(err)
	}
	hyLoaded, ok := loader.Get("hunyuan-dafeiyu")
	if !ok {
		t.Fatal("expected hunyuan-dafeiyu pack to validate and load")
	}
	if hyLoaded.Engine != "vrm" || hyLoaded.TextureSource != "model/mesh_pbr.glb" ||
		hyLoaded.CompanionProp != "model/prop_rice_cooker.glb" || hyLoaded.FlipTextureY == nil || !*hyLoaded.FlipTextureY {
		t.Fatalf("unexpected hunyuan-dafeiyu fields: %+v", hyLoaded)
	}

	// Missing or traversal companionProp / textureSource MUST fail ValidatePackAssets.
	badTex := hyLoaded
	badTex.TextureSource = "model/not_found_pbr.glb"
	if err := loader.ValidatePackAssets("hunyuan-dafeiyu", badTex); err == nil {
		t.Fatal("expected missing textureSource to fail ValidatePackAssets")
	}
	badProp := hyLoaded
	badProp.CompanionProp = "../../outside.glb"
	if err := loader.ValidatePackAssets("hunyuan-dafeiyu", badProp); err == nil {
		t.Fatal("expected traversal companionProp to fail ValidatePackAssets")
	}
}

func TestLoaderNewFullBodyPackDefaults(t *testing.T) {
	root := t.TempDir()
	cases := []struct {
		id          string
		wantSelf    string
		wantArch    string
		wantPersona string
		wantVoice   string
	}{
		{"gemini-violet", "Gemini 娘", "moe", "tsundere_cat", "neko_sweet"},
		{"qwen-chan", "千问娘", "moe", "genki_helper", "genki_girl"},
		{"grok-chan", "Grok 娘", "ojou", "sarcastic_buddy", "lazy_oneesan"},
	}
	for _, tc := range cases {
		vidDir := filepath.Join(root, "packs", tc.id, "videos")
		if err := os.MkdirAll(vidDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(vidDir, "idle.mp4"), []byte("MP4DATA"), 0o644); err != nil {
			t.Fatal(err)
		}
		manifest := `{"id":"` + tc.id + `","name":"` + tc.id + `","engine":"video","videos":{"idle":"videos/idle.mp4"}}`
		if err := os.WriteFile(filepath.Join(root, "packs", tc.id, "pack.json"), []byte(manifest), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	loader := NewLoader(root)
	for _, tc := range cases {
		pk, ok := loader.Get(tc.id)
		if !ok {
			t.Fatalf("expected %s to load", tc.id)
		}
		if pk.SelfName != tc.wantSelf || pk.Archetype != tc.wantArch ||
			pk.RecommendedPersonaID != tc.wantPersona || pk.RecommendedVoiceID != tc.wantVoice ||
			pk.CharacterBio == "" || len(pk.IdleThoughts) == 0 {
			t.Fatalf("unexpected defaults for %s: %+v", tc.id, pk)
		}
	}
	if got := loader.ResolveValidPackID("nonexistent"); got != "gemini-violet" {
		t.Fatalf("expected fallback to gemini-violet when only new packs exist, got %q", got)
	}
}

func TestImport3DRejectsSymlinkAndTraversal(t *testing.T) {
	root := t.TempDir()
	loader := NewLoader(root)
	validGLB := []byte{'g', 'l', 'T', 'F', 0x02, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 'J', 'S', 'O', 'N', '{', '}', ' ', ' '}

	srcDir := t.TempDir()
	realModel := filepath.Join(srcDir, "real.vrm")
	if err := os.WriteFile(realModel, validGLB, 0o644); err != nil {
		t.Fatal(err)
	}

	// 1) Symlink pointing to a .vrm file must be rejected.
	linkModel := filepath.Join(srcDir, "link.vrm")
	if err := os.Symlink(realModel, linkModel); err != nil {
		t.Fatal(err)
	}
	if _, err := loader.Import3D(Import3DParams{FilePath: linkModel, Name: "symlink-model"}); err == nil {
		t.Fatal("expected symlink model file to be rejected")
	}

	// 2) Path containing traversal segment ".." must be rejected.
	subDir := filepath.Join(srcDir, "sub")
	if err := os.MkdirAll(subDir, 0o755); err != nil {
		t.Fatal(err)
	}
	travPath := filepath.Join(subDir, "..", "real.vrm")
	// Construct uncleaned traversal path directly so ".." stays in raw input.
	rawTrav := subDir + "/../real.vrm"
	_ = travPath
	if _, err := loader.Import3D(Import3DParams{FilePath: rawTrav, Name: "trav-model"}); err == nil {
		t.Fatal("expected traversal path to be rejected")
	}

	// 3) Relative path must be rejected.
	if _, err := loader.Import3D(Import3DParams{FilePath: "relative/model.vrm", Name: "rel-model"}); err == nil {
		t.Fatal("expected relative path to be rejected")
	}

	if len(loader.List()) != 0 {
		t.Fatalf("expected zero packs imported after rejections, got %d", len(loader.List()))
	}
}

func TestLoaderCacheAndInvalidation(t *testing.T) {
	root := t.TempDir()
	packDir := filepath.Join(root, "packs", "pack-a", "sprites")
	if err := os.MkdirAll(packDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(packDir, "idle.png"), []byte("PNG"), 0o644); err != nil {
		t.Fatal(err)
	}
	manifestPath := filepath.Join(root, "packs", "pack-a", "pack.json")
	if err := os.WriteFile(manifestPath, []byte(`{"id":"pack-a","name":"Alpha","engine":"sprite","states":{"idle":"sprites/idle.png"}}`), 0o644); err != nil {
		t.Fatal(err)
	}

	loader := NewLoader(root)
	first := loader.List()
	if len(first) != 1 || first[0].Name != "Alpha" {
		t.Fatalf("unexpected initial list: %+v", first)
	}

	// Overwrite inner pack.json without changing packs/ dir mtime -> cached value returned until InvalidateCache.
	if err := os.WriteFile(manifestPath, []byte(`{"id":"pack-a","name":"Beta","engine":"sprite","states":{"idle":"sprites/idle.png"}}`), 0o644); err != nil {
		t.Fatal(err)
	}
	cached, ok := loader.Get("pack-a")
	if !ok || cached.Name != "Alpha" {
		t.Fatalf("expected cached pack name Alpha before invalidation, got ok=%v name=%q", ok, cached.Name)
	}

	loader.InvalidateCache()
	refreshed, ok := loader.Get("pack-a")
	if !ok || refreshed.Name != "Beta" {
		t.Fatalf("expected refreshed pack name Beta after InvalidateCache, got ok=%v name=%q", ok, refreshed.Name)
	}
}
