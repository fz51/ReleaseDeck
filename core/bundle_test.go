package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func envelope(t *testing.T, header string, raw []byte) ([]byte, map[string]any) {
	t.Helper()
	name := filepath.Join(hashTemp(t), "PRIVATE-release.rdbundle")
	stamp := sha256.Sum256([]byte(header))
	prefix := make([]byte, 40)
	copy(prefix, "RDB1")
	binary.BigEndian.PutUint32(prefix[4:], uint32(len(header)))
	copy(prefix[8:], stamp[:])
	content := append(append(prefix, header...), raw...)
	if err := os.WriteFile(name, content, 0600); err != nil {
		t.Fatal(err)
	}
	return content, map[string]any{"op": "bundle", "v": 1, "path": name, "manifest": hex.EncodeToString(stamp[:]), "sizes": []int{1, 3}, "size": len(content)}
}

func runEnvelope(t *testing.T, req map[string]any, ok bool) map[string]any {
	t.Helper()
	input, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	out := Handle(input)
	var r map[string]any
	if json.Unmarshal(out, &r) != nil || r["ok"] != ok || bytes.Contains(out, []byte("PRIVATE")) || !ok && (len(r) != 3 || r["sha256"] != nil) {
		t.Fatalf("unexpected response: %.120s", out)
	}
	return r
}

const probeManifest = "{\"schema\":1,\"items\":[{\"size\":1},{\"size\":3}]}"

func TestBundleAuthenticatesBoundaries(t *testing.T) {
	data, req := envelope(t, probeManifest, []byte("abcd"))
	got := runEnvelope(t, req, true)
	if got["manifest"] != req["manifest"] || fmt.Sprint(got["sha256"]) != fmt.Sprintf("[%x %x]", sha256.Sum256([]byte("a")), sha256.Sum256([]byte("bcd"))) {
		t.Fatal(got)
	}
	path := req["path"].(string)
	for _, i := range []int{0, 4, 7, 8, 39, 40, len(data) - 5} {
		other := bytes.Clone(data)
		other[i] ^= 1
		if err := os.WriteFile(path, other, 0600); err != nil {
			t.Fatal(err)
		}
		runEnvelope(t, req, false)
	}
	data[len(data)-1] = 'e'
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	got = runEnvelope(t, req, true)
	if fmt.Sprint(got["sha256"]) != fmt.Sprintf("[%x %x]", sha256.Sum256([]byte("a")), sha256.Sum256([]byte("bce"))) {
		t.Fatal("digest must be computed from observed payload")
	}
	req["sizes"] = []int{2, 2}
	runEnvelope(t, req, false)
	req["sizes"] = []int{1, 3}
	req["manifest"] = strings.Repeat("a", 64)
	runEnvelope(t, req, false)
}

func TestBundleRejectsMalformedEnvelope(t *testing.T) {
	for _, header := range []string{
		"{}", "null", "{\"schema\":1,\"items\":[{},{}]}",
		strings.Replace(probeManifest, "\"schema\":1", "\"schema\":1,\"schema\":1", 1),
		strings.Replace(probeManifest, "\"size\":1", "\"size\":1,\"size\":1", 1),
		strings.Replace(probeManifest, "\"size\":3", "\"size\":3.0", 1),
		strings.Replace(probeManifest, "\"schema\":1", "\"schema\":2", 1),
		probeManifest + strings.Repeat(" ", maxBundleManifest),
	} {
		_, req := envelope(t, header, []byte("abcd"))
		runEnvelope(t, req, false)
	}
	data, req := envelope(t, probeManifest, []byte("abcd"))
	for _, bad := range [][]byte{data[:len(data)-1], append(data, 0)} {
		if err := os.WriteFile(req["path"].(string), bad, 0600); err != nil {
			t.Fatal(err)
		}
		for _, n := range []int{len(data), len(bad)} {
			req["size"] = n
			runEnvelope(t, req, false)
		}
	}
}

func TestBundleSingleReadBounds(t *testing.T) {
	header := probeManifest + strings.Repeat(" ", maxBundleManifest-len(probeManifest))
	data, req := envelope(t, header, []byte("abcd"))
	runEnvelope(t, req, true)
	for _, field := range []string{"path", "size", "sizes", "manifest", "extra"} {
		orig, exists := req[field]
		req[field] = nil
		runEnvelope(t, req, false)
		if exists {
			req[field] = orig
		} else {
			delete(req, field)
		}
	}
	for _, bad := range []any{[]int{}, []int{-1, 5}, []int{4, 0}, make([]int, 65), []int64{maxHashSize + 1}, []int64{maxHashSize, maxHashSize, maxHashSize, maxHashSize, 1}} {
		req["sizes"] = bad
		runEnvelope(t, req, false)
	}
	expected := req["manifest"].(string)
	for _, payload := range [][]byte{data[:20], data[:len(data)-1], append(data, 9)} {
		if sums, _, _ := readBundle(bytes.NewReader(payload), len(header), expected, []int64{1, 3}); sums != nil {
			t.Fatal("partial read")
		}
	}
}

func TestBundleMaximumItemsAndSegmentEdges(t *testing.T) {
	var fields []string
	var sizes []int
	var body []byte
	for i := 0; i < 64; i++ {
		n := 1 + (i%3)*65535
		sizes = append(sizes, n)
		fields = append(fields, fmt.Sprintf("{\"size\":%d}", n))
		body = append(body, bytes.Repeat([]byte{byte(i)}, n)...)
	}
	_, req := envelope(t, "{\"schema\":1,\"items\":["+strings.Join(fields, ",")+"]}", body)
	req["sizes"] = sizes
	got := runEnvelope(t, req, true)["sha256"].([]any)
	for i, n := range sizes {
		if got[i] != fmt.Sprintf("%x", sha256.Sum256(bytes.Repeat([]byte{byte(i)}, n))) {
			t.Fatal(i)
		}
	}
}

func TestBundleRefusesLinksAndConcurrentReplacement(t *testing.T) {
	data, req := envelope(t, probeManifest, []byte("abcd"))
	path := req["path"].(string)
	link := path + ".lnk"
	if os.Symlink(path, link) == nil {
		req["path"] = link
		runEnvelope(t, req, false)
	}
	_, code := checkedFileLimit(path, int64(len(data)), maxBundleSize, func(file *os.File, before os.FileInfo, want int64, r io.Reader) (string, string) {
		check := checkedRead(file, before, want, r, func(in io.Reader) (int64, error) {
			_, n, err := readBundle(in, len(probeManifest), req["manifest"].(string), []int64{1, 3})
			if e := os.Truncate(path, 0); e != nil {
				t.Skip("host refused concurrent truncate")
			}
			return n, err
		})
		return "", check
	})
	if code != "changed" {
		t.Fatal(code)
	}
}
