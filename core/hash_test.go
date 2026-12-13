package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

func hashTemp(t *testing.T) string {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return root
}
func hashInput(path string, size int64) []byte {
	raw, _ := json.Marshal(map[string]any{"v": 1, "op": "sha256", "path": path, "size": size})
	return raw
}
func hashReply(t *testing.T, request []byte) map[string]any {
	t.Helper()
	raw := Handle(request)
	var reply map[string]any
	if err := json.Unmarshal(raw, &reply); err != nil {
		t.Fatalf("invalid response: %s", raw)
	}
	if reply["v"] != float64(1) {
		t.Fatalf("version: %s", raw)
	}
	return reply
}
func hashError(t *testing.T, request []byte, code string) {
	t.Helper()
	reply := hashReply(t, request)
	if len(reply) != 3 || reply["ok"] != false || reply["error"] != code {
		t.Fatalf("unexpected error response: %#v", reply)
	}
}
func TestHashRealFiles(t *testing.T) {
	root := hashTemp(t)
	for _, content := range [][]byte{nil, []byte("hello\x00world\n"), bytes.Repeat([]byte("跨块数据"), 30000)} {
		path := filepath.Join(root, "雪-😀.bin")
		if err := os.WriteFile(path, content, 0600); err != nil {
			t.Fatal(err)
		}
		before, _ := os.Stat(path)
		reply := hashReply(t, hashInput(path, int64(len(content))))
		sum := sha256.Sum256(content)
		if len(reply) != 4 || reply["ok"] != true || reply["sha256"] != hex.EncodeToString(sum[:]) || reply["size"] != float64(len(content)) {
			t.Fatalf("hash: %#v", reply)
		}
		after, _ := os.Stat(path)
		data, _ := os.ReadFile(path)
		if !bytes.Equal(data, content) || !before.ModTime().Equal(after.ModTime()) || before.Mode() != after.Mode() {
			t.Fatal("source was changed")
		}
		paired := strings.ReplaceAll(string(hashInput(path, int64(len(content)))), "😀", `\ud83d\ude00`)
		if hashReply(t, []byte(paired))["ok"] != true {
			t.Fatal("valid surrogate pair rejected")
		}
	}
}
func TestHashStrictRequests(t *testing.T) {
	path := filepath.Join(hashTemp(t), "empty")
	if err := os.WriteFile(path, nil, 0600); err != nil {
		t.Fatal(err)
	}
	valid := hashInput(path, 0)
	quoted, _ := json.Marshal(path)
	prefix := `{"v":1,"op":"sha256","path":` + string(quoted)
	cases := [][]byte{
		nil, []byte(`null`), []byte(`[]`), []byte(`{}`), []byte(`true`), []byte(`{"v":1}`),
		[]byte(`{"v":1,"op":"SHA256","path":"/x","size":0}`),
		[]byte(prefix + `,"size":0,"extra":false}`), []byte(prefix + `,"size":0,"Size":0}`),
		[]byte(prefix + `,"size":0,"size":0}`), []byte(prefix + `,"size":0,"\u0076":1}`),
		[]byte(prefix + `,"size":0,"other":{"a":1,"a":2}}`),
		[]byte(prefix + `,"size":-0}`), []byte(prefix + `,"size":1.0}`), []byte(prefix + `,"size":0e0}`),
		[]byte(prefix + `,"size":"0"}`), []byte(prefix + `,"size":null}`), []byte(prefix + `,"size":true}`),
		[]byte(prefix + `,"size":9223372036854775808}`), []byte(prefix + `,"size":-1}`),
		[]byte(prefix + `,"size":2147483649}`),
		[]byte(`{"v":1.0,"op":"sha256","path":"/x","size":0}`),
		[]byte(`{"v":-0,"op":"sha256","path":"/x","size":0}`),
		[]byte(`{"v":2,"op":"sha256","path":"/x","size":0}`),
		[]byte(`{"v":1,"op":"sha256","path":null,"size":0}`),
		[]byte(`{"v":1,"op":"sha256","path":"/\ud800","size":0}`),
		[]byte(`{"v":1,"op":"sha256","path":"/\udc00","size":0}`),
		append(append([]byte{}, valid...), []byte(` {}`)...),
		append([]byte(`{"v":1,"op":"sha256","path":"/`), 0xff, '"', ',', '"', 's', 'i', 'z', 'e', '"', ':', '0', '}'),
	}
	for i, request := range cases {
		t.Run(string(rune('A'+i)), func(t *testing.T) { hashError(t, request, "invalid") })
	}
	padded := append(append([]byte{}, valid...), bytes.Repeat([]byte(" "), maxRequest-len(valid))...)
	if hashReply(t, padded)["ok"] != true {
		t.Fatal("exact request size rejected")
	}
	hashError(t, append(padded, ' '), "invalid")
}
func TestHashPathsAndLimits(t *testing.T) {
	root := hashTemp(t)
	path := filepath.Join(root, "source")
	if err := os.WriteFile(path, []byte("abc"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"", "relative", path + string(os.PathSeparator), filepath.Dir(path) + string(os.PathSeparator) + "." + string(os.PathSeparator) + "source", path + "\x00", path + "\n", string(os.PathSeparator) + strings.Repeat("x", 4097)} {
		hashError(t, hashInput(bad, 3), "invalid")
	}
	hashError(t, hashInput(root, 0), "invalid")
	hashError(t, hashInput(filepath.Join(root, "missing-private-path"), 0), "unavailable")
	hashError(t, hashInput(path, 2), "changed")
	sparse := filepath.Join(root, "sparse")
	f, err := os.Create(sparse)
	if err != nil {
		t.Fatal(err)
	}
	if err = f.Truncate(maxHashSize + 1); err != nil {
		f.Close()
		t.Skip("sparse files unavailable")
	}
	f.Close()
	hashError(t, hashInput(sparse, 0), "invalid")
	hashError(t, hashInput(sparse, maxHashSize+1), "invalid")
	raw := string(Handle(hashInput(filepath.Join(root, "private-secret"), 0)))
	if strings.Contains(raw, root) || strings.Contains(raw, "private-secret") {
		t.Fatal("path leaked")
	}
}
func TestHashRejectsSymbolicPaths(t *testing.T) {
	root := hashTemp(t)
	sub := filepath.Join(root, "actual")
	if err := os.Mkdir(sub, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(sub, "data")
	if err := os.WriteFile(file, []byte("abc"), 0600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "link")
	if err := os.Symlink(sub, link); err != nil {
		t.Skip("symlinks unavailable")
	}
	if runtime.GOOS != "android" {
		hashError(t, hashInput(filepath.Join(link, "data"), 3), "invalid")
	}
	final := filepath.Join(root, "file-link")
	if err := os.Symlink(file, final); err != nil {
		t.Fatal(err)
	}
	hashError(t, hashInput(final, 3), "invalid")
	if runtime.GOOS != "windows" {
		hashError(t, hashInput("/dev/null", 0), "invalid")
	}
}

type hashMutationReader struct {
	io.Reader
	mutate func()
	done   bool
}

func (r *hashMutationReader) Read(data []byte) (int, error) {
	if !r.done {
		r.done = true
		r.mutate()
	}
	return r.Reader.Read(data)
}
func TestHashChangesDuringActualFileRead(t *testing.T) {
	for _, kind := range []string{"truncate", "rewrite", "mtime"} {
		t.Run(kind, func(t *testing.T) {
			path := filepath.Join(hashTemp(t), "changing")
			content := bytes.Repeat([]byte("x"), 256*1024)
			if err := os.WriteFile(path, content, 0600); err != nil {
				t.Fatal(err)
			}
			if kind == "rewrite" {
				// Adjacent same-size writes can share a filesystem timestamp.
				// Give the original an unambiguous mtime before taking its snapshot.
				// Restored mtimes are covered separately by the platform token tests.
				original := time.Unix(1609459200, 0)
				if err := os.Chtimes(path, original, original); err != nil {
					t.Fatal(err)
				}
			}
			file, err := os.Open(path)
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			before, err := file.Stat()
			if err != nil {
				t.Fatal(err)
			}
			reader := &hashMutationReader{Reader: file, mutate: func() {
				var err error
				switch kind {
				case "truncate":
					err = os.Truncate(path, 1)
				case "rewrite":
					err = os.WriteFile(path, bytes.Repeat([]byte("y"), len(content)), 0600)
				case "mtime":
					err = os.Chtimes(path, time.Now(), before.ModTime().Add(time.Hour))
				}
				if err != nil {
					t.Fatal(err)
				}
			}}
			digest, code := hashStream(file, before, int64(len(content)), reader)
			if code != "changed" || digest != "" {
				t.Fatalf("changed file accepted: %s %s", digest, code)
			}
		})
	}
}

func TestHashScopedFileUsesOnlyFinalPath(t *testing.T) {
	path := filepath.Join(hashTemp(t), "scoped")
	if err := os.WriteFile(path, []byte("scope"), 0600); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte("scope"))
	digest, code := hashScopedFile(path, 5)
	if code != "" || digest != hex.EncodeToString(sum[:]) {
		t.Fatalf("scoped hash: %s %s", digest, code)
	}
	link := path + "-link"
	if err := os.Symlink(path, link); err != nil {
		t.Skip("symlinks unavailable")
	}
	if _, code := hashScopedFile(link, 5); code != "invalid" {
		t.Fatal("scoped final symlink accepted")
	}
}

type hashBadReader struct{}

func (hashBadReader) Read([]byte) (int, error) { return 0, io.ErrUnexpectedEOF }
func TestHashReadFailureIsUnavailable(t *testing.T) {
	path := filepath.Join(hashTemp(t), "unreadable-stream")
	if err := os.WriteFile(path, []byte("abc"), 0600); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	before, _ := file.Stat()
	digest, code := hashStream(file, before, 3, hashBadReader{})
	if code != "unavailable" || digest != "" {
		t.Fatalf("unexpected read failure: %s %s", digest, code)
	}
}
