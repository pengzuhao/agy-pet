package voices

import (
	"bytes"
	"os"
	"testing"
)

func makeFakeWAV() []byte {
	hdr := make([]byte, 44)
	copy(hdr[0:4], "RIFF")
	copy(hdr[8:12], "WAVE")
	copy(hdr[12:16], "fmt ")
	return hdr
}

func TestImportAndDeleteCustomVoice(t *testing.T) {
	dir := t.TempDir()
	if err := InitCustomStore(dir); err != nil {
		t.Fatalf("InitCustomStore: %v", err)
	}

	// Reject non-WAV
	if _, err := ImportCustom(ImportVoiceParams{
		Name:   "bad",
		Reader: bytes.NewReader([]byte("not a wav file")),
	}); err == nil {
		t.Fatalf("expected non-wav to fail")
	}

	v, err := ImportCustom(ImportVoiceParams{
		Name:    "测试御姐音",
		RefText: "你好呀，测试一下克隆声线",
		Speed:   1.05,
		Reader:  bytes.NewReader(makeFakeWAV()),
	})
	if err != nil {
		t.Fatalf("ImportCustom failed: %v", err)
	}
	if !v.IsCustom || !Valid(v.ID) {
		t.Fatalf("expected custom voice registered: %+v", v)
	}
	if _, err := os.Stat(v.RefAudio); err != nil {
		t.Fatalf("expected ref wav persisted: %v", err)
	}
	if err := DeleteCustom("neko_sweet"); err == nil {
		t.Fatalf("expected builtin voice delete protection")
	}
	if err := DeleteCustom(v.ID); err != nil {
		t.Fatalf("DeleteCustom failed: %v", err)
	}
	if Valid(v.ID) {
		t.Fatalf("expected deleted custom voice gone")
	}
}
