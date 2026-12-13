package core

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func batchInput(paths []string, sizes []int64) []byte {
	data, _ := json.Marshal(map[string]any{"v": 1, "op": "batch", "paths": paths, "sizes": sizes})
	return data
}
func batchEnvelope(t *testing.T, request []byte, expected []string, sizes []int64) {
	t.Helper()
	response := Handle(request)
	fields, err := decodeObject(response)
	if err != nil || len(fields) != 4 || string(fields["v"]) != "1" || string(fields["ok"]) != "true" {
		t.Fatalf("invalid response: %s", response)
	}
	var sums []string
	var lengths []json.RawMessage
	if json.Unmarshal(fields["sha256"], &sums) != nil || json.Unmarshal(fields["sizes"], &lengths) != nil || len(sums) != len(expected) || len(lengths) != len(sizes) {
		t.Fatalf("bad response arrays: %s", response)
	}
	for i := range sums {
		if sums[i] != expected[i] || string(lengths[i]) != strconv.FormatInt(sizes[i], 10) {
			t.Fatalf("bad order or digest at %d", i)
		}
	}
}
func TestBatchRealFilesAndDuplicates(t *testing.T) {
	root := hashTemp(t)
	paths := make([]string, 3)
	sums := make([]string, 3)
	sizes := make([]int64, 3)
	for i, content := range [][]byte{[]byte("a"), bytes.Repeat([]byte("跨块二进制\x00"), 210000), []byte("third")} {
		paths[i] = filepath.Join(root, "制品-"+strconv.Itoa(i))
		if err := os.WriteFile(paths[i], content, 0600); err != nil {
			t.Fatal(err)
		}
		size := int64(len(content))
		sizes[i] = size
		digest := sha256.Sum256(content)
		sums[i] = hex.EncodeToString(digest[:])
	}
	requestPaths := []string{paths[2], paths[0], paths[1], paths[0]}
	requestSizes := []int64{sizes[2], sizes[0], sizes[1], sizes[0]}
	batchEnvelope(t, batchInput(requestPaths, requestSizes), []string{sums[2], sums[0], sums[1], sums[0]}, requestSizes)
	// A different expected size is not deduplicated or quietly accepted.
	hashError(t, batchInput([]string{paths[0], paths[0]}, []int64{1, 2}), "changed")
}
func TestBatchStrictRequestsAndLimits(t *testing.T) {
	path := filepath.Join(hashTemp(t), "one")
	if err := os.WriteFile(path, []byte("x"), 0600); err != nil {
		t.Fatal(err)
	}
	quoted, _ := json.Marshal(path)
	prefix := `{"v":1,"op":"batch","paths":[` + string(quoted) + `]`
	for _, request := range []string{
		prefix + `}`, prefix + `,"Sizes":[1]}`, prefix + `,"sizes":[1],"extra":0}`,
		prefix + `,"sizes":[1],"sizes":[1]}`, prefix + `,"sizes":[1],"\u0076":1}`,
		prefix + `,"sizes":[1]} {}`, prefix + `,"sizes":null}`,
		`{"v":1,"op":"batch","paths":null,"sizes":[]}`,
		`{"v":1,"op":"batch","paths":[],"sizes":[]}`,
		`{"v":1,"op":"batch","paths":"/one","sizes":[1]}`,
		`{"v":1,"op":"batch","paths":[null],"sizes":[1]}`,
		`{"v":1,"op":"batch","paths":["relative"],"sizes":[1]}`,
		`{"v":1,"op":"batch","paths":["/x\ud800"],"sizes":[1]}`,
		`{"v":1.0,"op":"batch","paths":["/x"],"sizes":[1]}`,
	} {
		hashError(t, []byte(request), "invalid")
	}
	for _, size := range []string{`0`, `-0`, `-1`, `1.0`, `1e0`, `true`, `null`, `"1"`, `2147483649`, `9223372036854775808`} {
		hashError(t, []byte(prefix+`,"sizes":[`+size+`]}`), "invalid")
	}
	hashError(t, batchInput([]string{path}, []int64{1, 1}), "invalid")
	hashError(t, batchInput([]string{path, path}, []int64{1}), "invalid")
	hashError(t, batchInput([]string{path + string(os.PathSeparator)}, []int64{1}), "invalid")
	hashError(t, append([]byte(prefix+`,"sizes":[1]}`), 0xff), "invalid")
	paths := make([]string, maxBatchItems)
	sizes := make([]int64, maxBatchItems)
	sum := sha256.Sum256([]byte("x"))
	expected := make([]string, maxBatchItems)
	for i := range paths {
		paths[i] = path
		sizes[i] = 1
		expected[i] = hex.EncodeToString(sum[:])
	}
	batchEnvelope(t, batchInput(paths, sizes), expected, sizes)
	hashError(t, batchInput(append(paths, path), append(sizes, 1)), "invalid")
	// Exactly 8 GiB is syntactically valid; the real one-byte fixture then
	// produces changed. The next byte is rejected before any path is opened.
	hashError(t, batchInput([]string{path, path, path, path}, []int64{maxHashSize, maxHashSize, maxHashSize, maxHashSize}), "changed")
	hashError(t, batchInput([]string{path + "-missing", path, path, path, path}, []int64{maxHashSize, maxHashSize, maxHashSize, maxHashSize, 1}), "invalid")
	// An invalid final item takes precedence over an unavailable first file.
	hashError(t, batchInput([]string{path + "-missing", path}, []int64{1, 0}), "invalid")
	request := batchInput([]string{path}, []int64{1})
	padded := append(append([]byte{}, request...), bytes.Repeat([]byte(" "), maxRequest-len(request))...)
	batchEnvelope(t, padded, []string{hex.EncodeToString(sum[:])}, []int64{1})
	hashError(t, append(padded, ' '), "invalid")
}
func TestBatchLinksAndNoPartialResults(t *testing.T) {
	root := hashTemp(t)
	actual := filepath.Join(root, "data")
	if err := os.WriteFile(actual, []byte("safe"), 0600); err != nil {
		t.Fatal(err)
	}
	linked := filepath.Join(root, "link")
	if err := os.Symlink(actual, linked); err != nil {
		t.Skip("symlinks unavailable")
	}
	hashError(t, batchInput([]string{actual, linked}, []int64{4, 4}), "invalid")
	if runtime.GOOS != "android" {
		alias := filepath.Join(root, "directory-alias")
		if err := os.Symlink(root, alias); err != nil {
			t.Fatal(err)
		}
		hashError(t, batchInput([]string{actual, filepath.Join(alias, "data")}, []int64{4, 4}), "invalid")
	}
	hashError(t, batchInput([]string{actual, actual + "-private-missing"}, []int64{4, 4}), "unavailable")
	response := Handle(batchInput([]string{actual, actual + "-private-missing"}, []int64{4, 4}))
	if strings.Contains(string(response), root) || strings.Contains(string(response), "private-missing") || strings.Contains(string(response), "sha256") {
		t.Fatalf("partial/private data leaked: %s", response)
	}
}
func TestBatchDeduplicatesAndPreservesOrder(t *testing.T) {
	var calls atomic.Int32
	hashes, code := hashBatch([]string{"c", "a", "c", "b", "a"}, []int64{3, 1, 3, 2, 1}, func(path string, size int64) (string, string) {
		calls.Add(1)
		return path + strconv.FormatInt(size, 10), ""
	})
	if code != "" || calls.Load() != 3 || strings.Join(hashes, ",") != "c3,a1,c3,b2,a1" {
		t.Fatalf("bad dedup/order: %v %s calls=%d", hashes, code, calls.Load())
	}
}
func TestBatchAtMostTwoWorkersAndJoined(t *testing.T) {
	started := make(chan struct{}, 64)
	gate := make(chan struct{})
	closed := false
	defer func() {
		if !closed {
			close(gate)
		}
	}()
	var active, maximum atomic.Int32
	result := make(chan string, 1)
	paths := make([]string, 20)
	sizes := make([]int64, 20)
	for i := range paths {
		paths[i] = strconv.Itoa(i)
		sizes[i] = 1
	}
	go func() {
		_, code := hashBatch(paths, sizes, func(path string, size int64) (string, string) {
			current := active.Add(1)
			defer active.Add(-1)
			for old := maximum.Load(); current > old; old = maximum.Load() {
				if maximum.CompareAndSwap(old, current) {
					break
				}
			}
			started <- struct{}{}
			<-gate
			return path, ""
		})
		result <- code
	}()
	for range 2 {
		select {
		case <-started:
		case <-time.After(2 * time.Second):
			t.Fatal("workers did not start")
		}
	}
	select {
	case <-started:
		t.Fatal("more than two active workers")
	default:
	}
	close(gate)
	closed = true
	select {
	case code := <-result:
		if code != "" {
			t.Fatal(code)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("batch did not join")
	}
	if active.Load() != 0 || maximum.Load() != 2 {
		t.Fatalf("active=%d maximum=%d", active.Load(), maximum.Load())
	}
}
func TestBatchFailureAndPanicWaitForInFlight(t *testing.T) {
	for _, panicWorker := range []bool{false, true} {
		t.Run(strconv.FormatBool(panicWorker), func(t *testing.T) {
			firstStarted := make(chan struct{})
			failed := make(chan struct{})
			release := make(chan struct{})
			released := false
			defer func() {
				if !released {
					close(release)
				}
			}()
			var active, later atomic.Int32
			type answer struct {
				sums []string
				code string
			}
			result := make(chan answer, 1)
			go func() {
				sums, code := hashBatch([]string{"first", "second", "must-not-start"}, []int64{1, 1, 1}, func(path string, size int64) (string, string) {
					active.Add(1)
					defer active.Add(-1)
					switch path {
					case "first":
						close(firstStarted)
						<-release
						return "private-partial-digest", "unavailable"
					case "second":
						<-firstStarted
						close(failed)
						if panicWorker {
							panic("private-source-path")
						}
						return "", "changed"
					default:
						later.Add(1)
						return "should-not-run", ""
					}
				})
				result <- answer{sums, code}
			}()
			select {
			case <-failed:
			case <-time.After(2 * time.Second):
				t.Fatal("failure did not occur")
			}
			select {
			case <-result:
				t.Fatal("returned before in-flight worker completed")
			default:
			}
			close(release)
			released = true
			select {
			case got := <-result:
				if got.code != "unavailable" || got.sums != nil {
					t.Fatalf("partial or unstable error: %#v", got)
				}
			case <-time.After(2 * time.Second):
				t.Fatal("workers leaked")
			}
			if active.Load() != 0 || later.Load() != 0 {
				t.Fatalf("active=%d later=%d", active.Load(), later.Load())
			}
		})
	}
}
func TestBatchConcurrentRequests(t *testing.T) {
	path := filepath.Join(hashTemp(t), "shared")
	data := bytes.Repeat([]byte("concurrent-file"), 16000)
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	request := batchInput([]string{path, path}, []int64{int64(len(data)), int64(len(data))})
	sum := sha256.Sum256(data)
	expected := hex.EncodeToString(sum[:])
	for i := range 8 {
		t.Run(strconv.Itoa(i), func(t *testing.T) {
			t.Parallel()
			batchEnvelope(t, request, []string{expected, expected}, []int64{int64(len(data)), int64(len(data))})
		})
	}
}
