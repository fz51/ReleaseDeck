package core

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

const maxHashSize int64 = 2 * 1024 * 1024 * 1024

func parseHashFields(fields map[string]json.RawMessage, minimum int64) (string, int64, string) {
	if len(fields) != 4 {
		return "", 0, "invalid"
	}
	for key := range fields {
		if key != "v" && key != "op" && key != "path" && key != "size" {
			return "", 0, "invalid"
		}
	}
	var path string
	if json.Unmarshal(fields["path"], &path) != nil || !validHashPath(path) {
		return "", 0, "invalid"
	}
	size, err := strictInt(fields["size"])
	if err != nil || size < minimum || size > maxHashSize {
		return "", 0, "invalid"
	}
	return path, size, ""
}

func hashRequest(fields map[string]json.RawMessage) []byte {
	path, size, code := parseHashFields(fields, 0)
	if code != "" {
		return failure(code)
	}
	digest, code := hashFile(path, size)
	if code != "" {
		return failure(code)
	}
	result, err := json.Marshal(struct {
		V      int    `json:"v"`
		OK     bool   `json:"ok"`
		SHA256 string `json:"sha256"`
		Size   int64  `json:"size"`
	}{1, true, digest, size})
	if err != nil {
		return failure("internal")
	}
	return result
}

func validHashPath(path string) bool {
	if path == "" || len(path) > 4096 || !utf8.ValidString(path) || !filepath.IsAbs(path) ||
		filepath.Clean(path) != path || strings.IndexByte(path, 0) >= 0 {
		return false
	}
	for _, c := range path {
		if c < 0x20 || (c >= 0x7f && c <= 0x9f) {
			return false
		}
	}
	return validPlatformHashPath(path)
}

func sameHashInfo(a, b os.FileInfo) bool {
	return a != nil && b != nil && os.SameFile(a, b) && a.Mode() == b.Mode() &&
		a.Size() == b.Size() && a.ModTime().Equal(b.ModTime()) && hashChangeToken(a) == hashChangeToken(b)
}

type hashParent struct {
	root   *os.Root
	name   string
	before os.FileInfo
}

// Directory handles anchor traversal without /proc or a second content read.
// Every component and the final path are checked again after streaming.
type hashStreamFunc func(*os.File, os.FileInfo, int64, io.Reader) (string, string)

func hashFile(path string, want int64) (string, string) {
	return checkedHashFile(path, want, hashStream)
}

func checkedHashFile(path string, want int64, stream hashStreamFunc) (digest, code string) {
	return checkedFileLimit(path, want, maxHashSize, stream)
}

func checkedFileLimit(path string, want, limit int64, stream hashStreamFunc) (digest, code string) {
	if !hashPlatformSupported {
		return "", "unavailable"
	}
	if !hashRootedTraversal {
		return checkedHashScopedFile(path, want, limit, stream)
	}
	volume := filepath.VolumeName(path)
	separator := string(os.PathSeparator)
	base := volume + separator
	relative := strings.TrimPrefix(path, base)
	if relative == "" {
		return "", "invalid"
	}
	parts := strings.Split(relative, separator)
	root, err := os.OpenRoot(base)
	if err != nil {
		return "", "unavailable"
	}
	roots := []*os.Root{root}
	defer func() {
		for i := len(roots) - 1; i >= 0; i-- {
			_ = roots[i].Close()
		}
	}()
	parents := make([]hashParent, 0, len(parts)-1)
	for _, part := range parts[:len(parts)-1] {
		info, err := root.Lstat(part)
		if err != nil {
			return "", "unavailable"
		}
		if !info.IsDir() || hashLink(info) {
			return "", "invalid"
		}
		next, err := root.OpenRoot(part)
		if err != nil {
			return "", "unavailable"
		}
		roots = append(roots, next)
		opened, err := next.Stat(".")
		current, pathErr := root.Lstat(part)
		if err != nil || pathErr != nil || hashLink(current) || !current.IsDir() ||
			!os.SameFile(info, opened) || !os.SameFile(info, current) {
			return "", "changed"
		}
		parents = append(parents, hashParent{root, part, info})
		root = next
	}
	name := parts[len(parts)-1]
	before, err := root.Lstat(name)
	if err != nil {
		return "", "unavailable"
	}
	if !before.Mode().IsRegular() || hashLink(before) {
		return "", "invalid"
	}
	if before.Size() > limit {
		return "", "invalid"
	}
	if before.Size() != want {
		return "", "changed"
	}
	file, err := root.OpenFile(name, hashReadFlags(), 0)
	if err != nil {
		return "", "unavailable"
	}
	defer func() {
		if file.Close() != nil && code == "" {
			digest, code = "", "unavailable"
		}
	}()
	opened, err := file.Stat()
	if err != nil {
		return "", "unavailable"
	}
	if !opened.Mode().IsRegular() || hashLink(opened) || !sameHashInfo(before, opened) {
		return "", "changed"
	}
	digest, code = stream(file, before, want, file)
	// A replaced source pathname or parent is a changed result, even when the
	// open handle itself still refers to the original unchanged object.
	after, err := root.Lstat(name)
	if err != nil || hashLink(after) || !sameHashInfo(before, after) {
		return "", "changed"
	}
	for _, parent := range parents {
		current, err := parent.root.Lstat(parent.name)
		if err != nil || hashLink(current) || !current.IsDir() ||
			!os.SameFile(parent.before, current) || parent.before.Mode() != current.Mode() {
			return "", "changed"
		}
	}
	return digest, code
}

// Apple security-scoped URLs and Android app storage may authorize the file
// without authorizing an open of every ancestor directory. Those frontends must
// resolve the parent inside their OS-granted scope before invoking this engine.
// The final file is still opened atomically NOFOLLOW and bound to one identity.
func hashScopedFile(path string, want int64) (string, string) {
	return checkedHashScopedFile(path, want, maxHashSize, hashStream)
}

func checkedHashScopedFile(path string, want, limit int64, stream hashStreamFunc) (digest, code string) {
	before, err := os.Lstat(path)
	if err != nil {
		return "", "unavailable"
	}
	if !before.Mode().IsRegular() || hashLink(before) {
		return "", "invalid"
	}
	if before.Size() > limit {
		return "", "invalid"
	}
	if before.Size() != want {
		return "", "changed"
	}
	file, err := os.OpenFile(path, hashReadFlags(), 0)
	if err != nil {
		return "", "unavailable"
	}
	defer func() {
		if file.Close() != nil && code == "" {
			digest, code = "", "unavailable"
		}
	}()
	opened, err := file.Stat()
	if err != nil {
		return "", "unavailable"
	}
	if !opened.Mode().IsRegular() || hashLink(opened) || !sameHashInfo(before, opened) {
		return "", "changed"
	}
	matches, err := hashScopedPathMatches(file, path)
	if err != nil {
		return "", "unavailable"
	}
	if !matches {
		return "", "invalid"
	}
	digest, code = stream(file, before, want, file)
	after, err := os.Lstat(path)
	if err != nil || hashLink(after) || !sameHashInfo(before, after) {
		return "", "changed"
	}
	matches, err = hashScopedPathMatches(file, path)
	if err != nil {
		return "", "unavailable"
	}
	if !matches {
		return "", "changed"
	}
	return digest, code
}

func hashStream(file *os.File, before os.FileInfo, want int64, source io.Reader) (string, string) {
	digest := sha256.New()
	if code := checkedHashStream(file, before, want, source, digest); code != "" {
		return "", code
	}
	return hex.EncodeToString(digest.Sum(nil)), ""
}

// Every consumer uses the same bounded, single-pass read and before/after
// metadata checks. No reader may publish a partial result on any failure.
func checkedHashStream(file *os.File, before os.FileInfo, want int64, source io.Reader, sink io.Writer) string {
	return checkedRead(file, before, want, source, func(r io.Reader) (int64, error) {
		return io.CopyBuffer(sink, r, make([]byte, 64*1024))
	})
}

func checkedRead(file *os.File, before os.FileInfo, want int64, source io.Reader, read func(io.Reader) (int64, error)) string {
	beforeToken, tokenErr := hashHandleChangeToken(file)
	if tokenErr != nil {
		return "unavailable"
	}
	count, readErr := read(io.LimitReader(source, want+1))
	after, statErr := file.Stat()
	afterToken, afterTokenErr := hashHandleChangeToken(file)
	if afterTokenErr != nil {
		return "unavailable"
	}
	if beforeToken != afterToken {
		return "changed"
	}
	if statErr != nil {
		return "unavailable"
	}
	if !sameHashInfo(before, after) {
		return "changed"
	}
	if readErr != nil {
		return "unavailable"
	}
	if count != want {
		return "changed"
	}
	return ""
}
