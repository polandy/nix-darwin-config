package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLogIsCapped(t *testing.T) {
	path := filepath.Join(t.TempDir(), "log")
	line := strings.Repeat("x", 39) + "\n"
	if err := os.WriteFile(path, []byte(line), 0o640); err != nil {
		t.Fatal(err)
	}
	l, err := openLog(path, 100)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	for range 50 {
		if _, err := l.Write([]byte(line)); err != nil {
			t.Fatal(err)
		}
		for _, p := range []string{path, path + ".1"} {
			if info, err := os.Stat(p); err == nil && info.Size() > 100 {
				t.Fatalf("%s has %d bytes", p, info.Size())
			}
		}
	}
	if files, _ := os.ReadDir(filepath.Dir(path)); len(files) != 2 {
		t.Errorf("%d files, want 2", len(files))
	}
	if got, _ := os.ReadFile(path + ".1"); string(got) != line+line {
		t.Errorf("older file %q", got)
	}
}

func TestLogThatCannotRotateStaysCapped(t *testing.T) {
	path := filepath.Join(t.TempDir(), "log")
	// A directory in its place makes the rename fail.
	if err := os.MkdirAll(filepath.Join(path+".1", "x"), 0o755); err != nil {
		t.Fatal(err)
	}
	l, err := openLog(path, 10)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	for range 5 {
		l.Write([]byte("12345678\n"))
	}
	if info, _ := os.Stat(path); info.Size() != 9 {
		t.Errorf("%d bytes", info.Size())
	}
}
