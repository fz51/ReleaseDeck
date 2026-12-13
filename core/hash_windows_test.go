//go:build windows

package core

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestHashWindowsDeviceAndAliasPaths(t *testing.T) {
	for _, path := range []string{`\\.\pipe\secret`, `\\?\C:\data.bin`, `\\server\share\x`, `C:\a:secret`, `C:\NUL`, `C:\COM1.txt`, `C:\COM¹`, `C:\a.`, `C:\a `, `C:\AUX .txt`, `C:\folder\..\x`, `C:/file`} {
		if validHashPath(path) {
			t.Errorf("unsafe path accepted: %q", path)
		}
	}
	if !validHashPath(`C:\folder\data.bin`) {
		t.Fatal("ordinary path rejected")
	}
}

func TestHashWindowsChangeTimeDetectsRestoredWriteTime(t *testing.T) {
	path := filepath.Join(hashTemp(t), "changing")
	if err := os.WriteFile(path, []byte("old"), 0600); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	before, _ := file.Stat()
	reader := &hashMutationReader{Reader: file, mutate: func() {
		time.Sleep(time.Millisecond)
		if err := os.WriteFile(path, []byte("new"), 0600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, time.Now(), before.ModTime()); err != nil {
			t.Fatal(err)
		}
	}}
	if digest, code := hashStream(file, before, 3, reader); code != "changed" || digest != "" {
		t.Fatalf("restored write time accepted: %s %s", digest, code)
	}
}
