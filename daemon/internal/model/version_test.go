package model

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestVersionMatchesRootManifests(t *testing.T) {
	repoRoot := filepath.Clean(filepath.Join("..", "..", ".."))
	rawVer, err := os.ReadFile(filepath.Join(repoRoot, "VERSION"))
	if err != nil {
		t.Fatalf("read VERSION: %v", err)
	}
	want := strings.TrimSpace(string(rawVer))
	if want == "" {
		t.Fatal("VERSION file is empty")
	}
	if Version != want {
		t.Fatalf("model.Version=%q, want VERSION=%q", Version, want)
	}

	manifests := []struct {
		rel string
		key string
	}{
		{"plugin.json", "version"},
		{filepath.Join(".claude-plugin", "plugin.json"), "version"},
		{filepath.Join(".cursor-plugin", "plugin.json"), "version"},
		{filepath.Join(".codex-plugin", "plugin.json"), "version"},
	}
	for _, m := range manifests {
		b, err := os.ReadFile(filepath.Join(repoRoot, m.rel))
		if err != nil {
			t.Fatalf("read %s: %v", m.rel, err)
		}
		var doc map[string]any
		if err := json.Unmarshal(b, &doc); err != nil {
			t.Fatalf("parse %s: %v", m.rel, err)
		}
		if got, _ := doc[m.key].(string); got != want {
			t.Fatalf("%s version=%q, want %q", m.rel, got, want)
		}
	}
}
