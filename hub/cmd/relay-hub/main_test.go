package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadToken(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("RELAY_TOKEN", "")

	tok, src, err := loadToken("", dir)
	if err != nil || len(tok) != 64 || !strings.HasPrefix(src, "generated ") {
		t.Fatalf("generate: %q %q %v", tok, src, err)
	}
	again, src, err := loadToken("", dir)
	if err != nil || again != tok || src != filepath.Join(dir, "token") {
		t.Fatalf("reload: %q %q %v", again, src, err)
	}

	t.Setenv("RELAY_TOKEN", " fromenv \n")
	if tok, src, _ := loadToken("", dir); tok != "fromenv" || src != "$RELAY_TOKEN" {
		t.Fatalf("env: %q %q", tok, src)
	}
	if tok, src, _ := loadToken("fromflag", dir); tok != "fromflag" || src != "--token" {
		t.Fatalf("flag: %q %q", tok, src)
	}

	t.Setenv("RELAY_TOKEN", "")
	empty := t.TempDir()
	if err := os.WriteFile(filepath.Join(empty, "token"), []byte("\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := loadToken("", empty); err == nil {
		t.Fatal("empty token file must fail, not serve with an empty token")
	}
}
