package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"testing"
	"time"
)

// Keep the protocol boundary independent of the implementation's buffer sizes.
const testSegmentBytes = 2 << 20

func segmentInput(path string, size int64) []byte {
	raw, _ := json.Marshal(map[string]any{"v": 1, "op": "segments", "path": path, "size": size})
	return raw
}

func segmentFixture(t *testing.T, n int) (string, []byte) {
	t.Helper()
	data := make([]byte, n)
	for i := range data {
		data[i] = byte(i%251 + 43*(i/testSegmentBytes))
	}
	path := filepath.Join(hashTemp(t), "分段-😀.bin")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	return path, data
}

func referenceSegments(data []byte) (string, []byte) {
	whole := sha256.Sum256(data)
	var raw []byte
	for offset := 0; offset < len(data); offset += testSegmentBytes {
		sum := sha256.Sum256(data[offset:min(offset+testSegmentBytes, len(data))])
		raw = append(raw, sum[:]...)
	}
	return hex.EncodeToString(whole[:]), raw
}

func checkSegmentsResponse(t *testing.T, response []byte, size int64, digest string, segments []byte) {
	t.Helper()
	fields, err := decodeObject(response)
	if err != nil || len(response) >= 64*1024 || len(fields) != 5 ||
		string(fields["v"]) != "1" || string(fields["ok"]) != "true" ||
		string(fields["size"]) != strconv.FormatInt(size, 10) {
		t.Fatalf("unexpected segments envelope: length=%d fields=%d err=%v", len(response), len(fields), err)
	}
	var hash, encoded string
	if json.Unmarshal(fields["sha256"], &hash) != nil || hash != digest ||
		json.Unmarshal(fields["segments"], &encoded) != nil || encoded != base64.StdEncoding.EncodeToString(segments) {
		t.Fatalf("incorrect digest or padded segment encoding for %d bytes", size)
	}
}

func TestSegmentsBoundaries(t *testing.T) {
	for _, n := range []int{1, testSegmentBytes - 1, testSegmentBytes, testSegmentBytes + 1, 2 * testSegmentBytes, 2*testSegmentBytes + 1} {
		t.Run(strconv.Itoa(n), func(t *testing.T) {
			path, data := segmentFixture(t, n)
			digest, raw := referenceSegments(data)
			checkSegmentsResponse(t, Handle(segmentInput(path, int64(n))), int64(n), digest, raw)
			// The original operation stays a four-field whole-file digest.
			legacy := hashReply(t, hashInput(path, int64(n)))
			if len(legacy) != 4 || legacy["sha256"] != digest {
				t.Fatal("sha256 and segments disagree")
			}
		})
	}
}

func TestSegmentsMaximumResponse(t *testing.T) {
	// Check the exact wire size without creating a 2 GiB fixture.
	raw := make([]byte, 1024*sha256.Size)
	for i := range raw {
		raw[i] = byte(i)
	}
	sum := sha256.Sum256(raw)
	digest := hex.EncodeToString(sum[:])
	checkSegmentsResponse(t, encodeSegmentsResponse(digest, 2<<30, raw), 2<<30, digest, raw)
	for _, data := range [][]byte{nil, raw[:len(raw)-1], append(bytes.Clone(raw), 0)} {
		if !bytes.Equal(encodeSegmentsResponse(digest, 2<<30, data), failure("internal")) {
			t.Fatal("unexpected segment count accepted")
		}
	}
}

func TestSegmentsStrictRequests(t *testing.T) {
	path, _ := segmentFixture(t, 1)
	quoted, _ := json.Marshal(path)
	prefix := `{"v":1,"op":"segments","path":` + string(quoted)
	for _, value := range []string{`0`, `-0`, `-1`, `1.0`, `1e0`, `"1"`, `null`, `true`, `[1]`, `2147483649`, `9223372036854775808`} {
		hashError(t, []byte(prefix+`,"size":`+value+`}`), "invalid")
	}
	for _, request := range []string{
		prefix + `}`, prefix + `,"Size":1}`, prefix + `,"size":1,"chunk":2}`,
		prefix + `,"size":1,"si\u007ae":1}`, prefix + `,"size":1} null`,
		`{"v":2,"op":"segments","size":1,"path":` + string(quoted) + `}`,
		`{"v":1,"op":"segments","size":1,"path":null}`,
	} {
		hashError(t, []byte(request), "invalid")
	}
	empty, _ := segmentFixture(t, 0)
	hashError(t, segmentInput(empty, 0), "invalid")
	if hashReply(t, hashInput(empty, 0))["ok"] != true {
		t.Fatal("empty files remain valid for sha256")
	}
	for _, bad := range []string{"", "relative.bin", path + "\x00", filepath.Dir(path), path + string(os.PathSeparator)} {
		hashError(t, segmentInput(bad, 1), "invalid")
	}
	hashError(t, segmentInput(path+"-missing", 1), "unavailable")
	hashError(t, segmentInput(path, 2<<30), "changed")
	if digest, raw, code := segmentsFile(path, 2); code != "changed" || digest != "" || len(raw) != 0 {
		t.Fatal("size mismatch returned partial data")
	}
}

func TestSegmentsRejectLinks(t *testing.T) {
	path, _ := segmentFixture(t, 1)
	if err := os.Symlink(path, path+"-link"); err != nil {
		t.Skip("symlinks unavailable")
	}
	hashError(t, segmentInput(path+"-link", 1), "invalid")
	if runtime.GOOS != "android" {
		alias := filepath.Join(hashTemp(t), "alias")
		if err := os.Symlink(filepath.Dir(path), alias); err != nil {
			t.Fatal(err)
		}
		hashError(t, segmentInput(filepath.Join(alias, filepath.Base(path)), 1), "invalid")
	}
}

type shortSegmentReader struct {
	reader io.Reader
	count  int
}

func (r *shortSegmentReader) Read(p []byte) (int, error) {
	n, err := r.reader.Read(p[:min(len(p), 4093)])
	r.count += n
	return n, err
}

func TestSegmentsStream(t *testing.T) {
	const n = testSegmentBytes + 13
	path, data := segmentFixture(t, n)
	wantDigest, wantRaw := referenceSegments(data)
	for _, tc := range []struct{ name, code string }{
		{"short-reads", ""}, {"truncated", "changed"}, {"extra", "changed"},
		{"error-after-segment", "unavailable"}, {"error-at-end", "unavailable"}, {"mtime", "changed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			file, err := os.Open(path)
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			before, err := file.Stat()
			if err != nil {
				t.Fatal(err)
			}
			var source io.Reader = file
			switch tc.name {
			case "truncated":
				source = io.LimitReader(file, n-1)
			case "extra":
				source = io.MultiReader(file, bytes.NewReader([]byte{0}))
			case "error-after-segment":
				source = io.MultiReader(io.LimitReader(file, testSegmentBytes), hashBadReader{})
			case "error-at-end":
				source = io.MultiReader(file, hashBadReader{})
			case "mtime":
				source = io.MultiReader(io.LimitReader(file, testSegmentBytes), &hashMutationReader{Reader: file, mutate: func() {
					if err := os.Chtimes(path, time.Now(), before.ModTime().Add(time.Hour)); err != nil {
						t.Fatal(err)
					}
				}})
			}
			reader := &shortSegmentReader{reader: source}
			digest, raw, code := segmentsStream(file, before, n, reader)
			if code != tc.code {
				t.Fatalf("got %q, want %q", code, tc.code)
			}
			if code != "" {
				if digest != "" || len(raw) != 0 {
					t.Fatal("failed stream disclosed partial digest data")
				}
				return
			}
			if reader.count != n || digest != wantDigest || !bytes.Equal(raw, wantRaw) {
				t.Fatal("short reads changed boundaries or did not read exactly one pass")
			}
		})
	}
}

func TestSegmentsConcurrent(t *testing.T) {
	// Reuse the same request bytes in parallel, interleaving full and partial tails.
	for _, n := range []int{testSegmentBytes, testSegmentBytes + 1} {
		path, data := segmentFixture(t, n)
		request := segmentInput(path, int64(n))
		digest, raw := referenceSegments(data)
		for i := range 4 {
			t.Run(strconv.Itoa(n)+"-"+strconv.Itoa(i), func(t *testing.T) {
				t.Parallel()
				checkSegmentsResponse(t, Handle(request), int64(n), digest, raw)
			})
		}
	}
}
