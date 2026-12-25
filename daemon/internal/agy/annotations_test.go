package agy

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestInspectConversationAnnotationFromDir(t *testing.T) {
	dir := t.TempDir()
	annDir := filepath.Join(dir, "annotations")
	if err := os.MkdirAll(annDir, 0o755); err != nil {
		t.Fatalf("mkdir annotations: %v", err)
	}

	// 1. Real Antigravity single-line pbtxt format with archived + last_user_view_time.
	convA := "fee54488-cdf9-4469-b37b-bbb8ac3e8d8e"
	rawA := `title:"飞书实时故障告警与定位 1 fsalert 优化"  archived:true  archival_status_timestamp:{seconds:1797505253  nanos:919942000}  last_user_view_time:{seconds:1797505253  nanos:959000000}`
	if err := os.WriteFile(filepath.Join(annDir, convA+".pbtxt"), []byte(rawA), 0o644); err != nil {
		t.Fatalf("write convA: %v", err)
	}

	stA := InspectConversationAnnotationFromDir(dir, convA)
	if !stA.Exists {
		t.Fatal("expected convA annotation to exist")
	}
	if !stA.Archived {
		t.Fatal("expected convA archived=true")
	}
	wantA := time.Unix(1797505253, 959000000)
	if !stA.LastUserViewTime.Equal(wantA) {
		t.Fatalf("expected LastUserViewTime=%v, got %v", wantA, stA.LastUserViewTime)
	}

	// 2. Empty file (e.g. newly created active conversation before view flush).
	convEmpty := "bfbc4436-78f5-4b38-9d0e-3ceef292fb9e"
	if err := os.WriteFile(filepath.Join(annDir, convEmpty+".pbtxt"), nil, 0o644); err != nil {
		t.Fatalf("write convEmpty: %v", err)
	}
	stEmpty := InspectConversationAnnotationFromDir(dir, convEmpty)
	if !stEmpty.Exists || stEmpty.Archived || !stEmpty.LastUserViewTime.IsZero() {
		t.Fatalf("unexpected empty annotation state: %+v", stEmpty)
	}

	// 3. Quoted title containing spoofed field names must NOT fool parser; multi-line without colon or nanos.
	convSpoof := "11111111-2222-3333-4444-555555555555"
	rawSpoof := `# comment archived:true
title: "fix \"archived:true\" last_user_view_time:{seconds:9999999999}"
tags: ["work", "archived:true"]
last_user_view_time {
  seconds: 1797600000
}
`
	if err := os.WriteFile(filepath.Join(annDir, convSpoof+".pbtxt"), []byte(rawSpoof), 0o644); err != nil {
		t.Fatalf("write convSpoof: %v", err)
	}
	stSpoof := InspectConversationAnnotationFromDir(dir, convSpoof)
	if !stSpoof.Exists || stSpoof.Archived {
		t.Fatalf("expected non-archived spoof state, got %+v", stSpoof)
	}
	wantSpoof := time.Unix(1797600000, 0)
	if !stSpoof.LastUserViewTime.Equal(wantSpoof) {
		t.Fatalf("expected LastUserViewTime=%v, got %v", wantSpoof, stSpoof.LastUserViewTime)
	}

	// 4. Cache invalidates when file content changes with new mtime/size.
	updatedRaw := `title: "updated"  last_user_view_time:{seconds:1797600123  nanos:456000000}`
	spoofPath := filepath.Join(annDir, convSpoof+".pbtxt")
	if err := os.WriteFile(spoofPath, []byte(updatedRaw), 0o644); err != nil {
		t.Fatalf("update convSpoof: %v", err)
	}
	futureTime := time.Now().Add(2 * time.Second)
	_ = os.Chtimes(spoofPath, futureTime, futureTime)

	stUpdated := InspectConversationAnnotationFromDir(dir, convSpoof)
	wantUpdated := time.Unix(1797600123, 456000000)
	if !stUpdated.LastUserViewTime.Equal(wantUpdated) {
		t.Fatalf("expected updated LastUserViewTime=%v, got %v", wantUpdated, stUpdated.LastUserViewTime)
	}

	// 5. Missing file & unsafe path traversal / symlink must return zero AnnotationState.
	if stMiss := InspectConversationAnnotationFromDir(dir, "does-not-exist"); stMiss.Exists {
		t.Fatalf("expected missing annotation to have Exists=false, got %+v", stMiss)
	}
	if stTrav := InspectConversationAnnotationFromDir(dir, "../escape"); stTrav.Exists {
		t.Fatalf("expected traversal rejected, got %+v", stTrav)
	}

	outsideFile := filepath.Join(dir, "outside.pbtxt")
	if err := os.WriteFile(outsideFile, []byte("archived:true"), 0o644); err != nil {
		t.Fatalf("write outsideFile: %v", err)
	}
	symlinkPath := filepath.Join(annDir, "symlink-conv.pbtxt")
	if err := os.Symlink(outsideFile, symlinkPath); err == nil {
		if stSym := InspectConversationAnnotationFromDir(dir, "symlink-conv"); stSym.Exists || stSym.Archived {
			t.Fatalf("expected symlink rejected, got %+v", stSym)
		}
	}
}
