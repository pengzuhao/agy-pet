package packs

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/pengzuhao/agy-pet/daemon/internal/model"
)

func makeFakeMP4() []byte {
	return []byte{0x00, 0x00, 0x00, 0x18, 'f', 't', 'y', 'p', 'i', 's', 'o', 'm', 0x00, 0x00, 0x02, 0x00}
}

func TestImportPackSingleMP4AndDelete(t *testing.T) {
	root := t.TempDir()
	loader := NewLoader(root)

	mp4 := makeFakeMP4()
	m, err := loader.ImportPack(ImportPackParams{
		Reader:    bytes.NewReader(mp4),
		FileName:  "neko_dance.mp4",
		Name:      "测试猫猫",
		Archetype: "moe",
	})
	if err != nil {
		t.Fatalf("ImportPack single mp4 failed: %v", err)
	}
	if m.Engine != "video" || m.Videos["idle"] != "videos/idle.mp4" {
		t.Fatalf("unexpected manifest: %+v", m)
	}
	if _, ok := loader.Get(m.ID); !ok {
		t.Fatalf("expected imported pack %q in loader", m.ID)
	}
	if err := loader.DeleteCustomPack("dafeiyu"); err == nil {
		t.Fatalf("expected builtin pack delete protection")
	}
	if err := loader.DeleteCustomPack(m.ID); err != nil {
		t.Fatalf("DeleteCustomPack failed: %v", err)
	}
	if _, ok := loader.Get(m.ID); ok {
		t.Fatalf("expected deleted pack %q gone", m.ID)
	}
}

func TestImportPackZipWithWrapperAndRejectZipSlip(t *testing.T) {
	root := t.TempDir()
	loader := NewLoader(root)

	// Build valid zip with wrapper folder
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	manifest := model.PackManifest{
		ID:       "my_star",
		Name:     "星光测试角色",
		SelfName: "星光",
		Engine:   "video",
		Videos:   map[string]string{"idle": "videos/idle.mp4"},
	}
	mBytes, _ := json.Marshal(manifest)
	w1, _ := zw.Create("star_bundle/pack.json")
	_, _ = w1.Write(mBytes)
	w2, _ := zw.Create("star_bundle/videos/idle.mp4")
	_, _ = w2.Write(makeFakeMP4())
	_ = zw.Close()

	imported, err := loader.ImportPack(ImportPackParams{
		Reader:   bytes.NewReader(buf.Bytes()),
		FileName: "star_bundle.zip",
	})
	if err != nil {
		t.Fatalf("ImportPack zip failed: %v", err)
	}
	if imported.Name != "星光测试角色" || imported.Engine != "video" {
		t.Fatalf("unexpected imported zip pack: %+v", imported)
	}

	// Build zip-slip attack zip
	var badBuf bytes.Buffer
	bzw := zip.NewWriter(&badBuf)
	bw, _ := bzw.Create("../escape.txt")
	_, _ = bw.Write([]byte("pwn"))
	_ = bzw.Close()

	if _, err := loader.ImportPack(ImportPackParams{
		Reader:   bytes.NewReader(badBuf.Bytes()),
		FileName: "bad.zip",
	}); err == nil {
		t.Fatalf("expected zip-slip archive to be rejected")
	}
}

func TestImportPackFromDir(t *testing.T) {
	root := t.TempDir()
	loader := NewLoader(root)

	src := filepath.Join(t.TempDir(), "local_char")
	if err := os.MkdirAll(filepath.Join(src, "videos"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(src, "videos", "idle.mp4"), makeFakeMP4(), 0o644); err != nil {
		t.Fatal(err)
	}

	imported, err := loader.ImportPack(ImportPackParams{
		DirPath: src,
		Name:    "文件夹角色",
	})
	if err != nil {
		t.Fatalf("ImportPack from dir failed: %v", err)
	}
	if imported.Engine != "video" || imported.Name != "文件夹角色" {
		t.Fatalf("unexpected dir pack: %+v", imported)
	}
}
