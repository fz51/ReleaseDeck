package main

import (
	"crypto/sha256"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// 同一轮启动所有标记的 PID、标签必须一致。继任应用不能复用此前的 PID。
var scenarios = []struct {
	name   string
	stages []string
}{
	{"success", []string{"start config detected downloaded confirmed", "start config upgraded pass"}},
	{"rollback", []string{"start config detected downloaded confirmed", "start crash", "start config restored pass"}},
	{"tamper", []string{"start config detected tamperRejected pass"}},
	{"forgery", []string{"start config detected downloaded confirmed signatureRejected pass"}},
	{"downgrade", []string{"start config downgradeRejected pass"}},
}

func events(data []byte, stages []string, first uint32) bool {
	lines := strings.Split(string(data), "\n")
	seen := map[uint32]bool{}
	for i, stage := range stages {
		tag := oldTag
		if i == 1 {
			tag = newTag
		}
		var pid uint32
		for _, event := range strings.Fields(stage) {
			if len(lines) < 2 {
				return false
			}
			fields := strings.Split(strings.TrimSuffix(lines[0], "\r"), " ")
			if len(fields) != 3 || fields[0] != event || fields[2] != tag {
				return false
			}
			n, err := strconv.ParseUint(fields[1], 10, 32)
			if err != nil || n == 0 {
				return false
			}
			if pid == 0 {
				pid = uint32(n)
				if seen[pid] || (i == 0 && pid != first) {
					return false
				}
				seen[pid] = true
			} else if pid != uint32(n) {
				return false
			}
			lines = lines[1:]
		}
	}
	return len(lines) == 1 && lines[0] == ""
}

type digest = [sha256.Size]byte

func hashFile(path string) (digest, error) {
	var value digest
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() {
		return value, invalid
	}
	f, err := os.Open(path)
	if err != nil {
		return value, err
	}
	defer f.Close()
	h := sha256.New()
	if n, err := io.Copy(h, f); err != nil || n != info.Size() {
		return value, invalid
	}
	copy(value[:], h.Sum(nil))
	return value, nil
}

// 独立从发行目录计算指纹，包含相对路径和空目录。禁止链接或特殊文件。
func hashTree(dir string) (digest, error) {
	h := sha256.New()
	var result digest
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(dir, path)
		if err != nil {
			return err
		}
		if d.IsDir() {
			fmt.Fprintf(h, "D %q\n", rel)
			return nil
		}
		sum, err := hashFile(path)
		if err != nil {
			return err
		}
		fmt.Fprintf(h, "F %q %x\n", rel, sum)
		return nil
	})
	copy(result[:], h.Sum(nil))
	return result, err
}

func matches(path string, want digest) bool {
	got, err := hashTree(path)
	return err == nil && got == want
}

func verifyFiles(dir, name string, oldHash, newHash, packageHash digest) bool {
	installed := oldHash
	if name == "success" {
		installed = newHash
	}
	if !matches(filepath.Join(dir, "app"), installed) {
		return false
	}

	downloads := filepath.Join(dir, "downloads")
	files, err := os.ReadDir(downloads)
	if err != nil {
		return false
	}
	if name == "downgrade" || name == "tamper" {
		if len(files) != 0 {
			return false
		}
	} else {
		got, err := hashFile(filepath.Join(downloads, packageName))
		if err != nil || len(files) != 1 || got != packageHash {
			return false
		}
	}

	// 用 ReadDir 而非 Glob，父目录名可能带方括号。
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	var transaction string
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), "ReleaseDeck-update-") {
			continue
		}
		if transaction != "" || !entry.IsDir() {
			return false
		}
		transaction = filepath.Join(dir, entry.Name())
	}
	if name != "success" && name != "rollback" {
		return transaction == ""
	}
	if transaction == "" {
		return false
	}
	children, err := os.ReadDir(transaction)
	if err != nil || len(children) != 1 {
		return false
	}
	if name == "rollback" {
		return matches(filepath.Join(transaction, "failed"), newHash)
	}
	return matches(filepath.Join(transaction, "previous"), oldHash)
}
