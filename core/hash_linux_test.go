//go:build linux

package core

import (
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

func TestHashFIFOHasNoBlockingOpen(t *testing.T) {
	path := filepath.Join(hashTemp(t), "fifo")
	if err := syscall.Mkfifo(path, 0600); err != nil {
		t.Fatal(err)
	}
	done := make(chan []byte, 1)
	go func() { done <- Handle(hashInput(path, 0)) }()
	select {
	case response := <-done:
		if string(response) != string(failure("invalid")) {
			t.Fatalf("FIFO accepted: %s", response)
		}
	case <-time.After(time.Second):
		t.Fatal("FIFO blocked")
	}
}
func TestHashCTimeDetectsRestoredMTime(t *testing.T) {
	path := filepath.Join(hashTemp(t), "changing")
	if err := os.WriteFile(path, []byte("old"), 0600); err != nil {
		t.Fatal(err)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	before, _ := f.Stat()
	reader := &hashMutationReader{Reader: f, mutate: func() {
		time.Sleep(time.Millisecond)
		if err := os.WriteFile(path, []byte("new"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, time.Now(), before.ModTime()); err != nil {
			t.Fatal(err)
		}
	}}
	if digest, code := hashStream(f, before, 3, reader); code != "changed" || digest != "" {
		t.Fatalf("restored mtime accepted: %s %s", digest, code)
	}
}
