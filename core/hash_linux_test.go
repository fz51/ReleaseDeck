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
	before, err := f.Stat()
	if err != nil {
		t.Fatal(err)
	}
	// Observe an actual ctime tick on this filesystem. A fixed 1 ms wait
	// can still fall within a single tick on hosted Linux runners.
	probe := path + ".clock"
	deadline := time.Now().Add(3 * time.Second)
	for {
		if err := os.WriteFile(probe, []byte("tick"), 0600); err != nil {
			t.Fatal(err)
		}
		now, err := os.Stat(probe)
		if err != nil {
			t.Fatal(err)
		}
		if now.Sys().(*syscall.Stat_t).Ctim != before.Sys().(*syscall.Stat_t).Ctim {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("filesystem ctime did not advance")
		}
		time.Sleep(time.Millisecond)
	}
	reader := &hashMutationReader{Reader: f, mutate: func() {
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
