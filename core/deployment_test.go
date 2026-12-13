package core

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestDeploymentMixed(t *testing.T) {
	root := hashTemp(t)
	var buf bytes.Buffer
	z := zip.NewWriter(&buf)
	f, err := z.Create("x")
	if err != nil {
		t.Fatal(err)
	}
	if _, err = f.Write([]byte("v1")); err != nil {
		t.Fatal(err)
	}
	if err = z.Close(); err != nil {
		t.Fatal(err)
	}
	contents := [][]byte{buf.Bytes(), []byte("corrupt")}
	var paths []string
	var sizes []int64
	var hashes []string
	for i, b := range contents {
		p := filepath.Join(root, []string{"opaque", "broken.zip"}[i])
		if err := os.WriteFile(p, b, 0600); err != nil {
			t.Fatal(err)
		}
		paths = append(paths, p)
		sizes = append(sizes, int64(len(b)))
		h := sha256.Sum256(b)
		hashes = append(hashes, hex.EncodeToString(h[:]))
	}
	request := map[string]any{"v": 1, "op": "deployment", "paths": append(paths, paths[0], paths[0]), "sizes": append(sizes, sizes[0], sizes[0]), "archives": []bool{false, true, true, true}}
	call := func() []byte { data, _ := json.Marshal(request); return Handle(data) }
	var res struct {
		OK          bool
		SHA256      []string
		Sizes       []int64
		Inspections []*archiveInspection
	}
	reply := call()
	if json.Unmarshal(reply, &res) != nil || !res.OK || len(res.SHA256) != 4 || len(res.Sizes) != 4 || len(res.Inspections) != 4 || res.Inspections[0] != nil {
		t.Fatalf("bad result %s", reply)
	}
	for i, j := range []int{0, 1, 0, 0} {
		if res.SHA256[i] != hashes[j] || res.Sizes[i] != sizes[j] {
			t.Fatal("bad digest or order")
		}
		if i == 0 {
			continue
		}
		want := archiveInspection{2, 1, ""}
		if i == 1 {
			want = archiveInspection{0, 0, "format"}
		}
		if res.Inspections[i] == nil || *res.Inspections[i] != want {
			t.Fatalf("bad inspection %s", reply)
		}
	}
	if err := os.WriteFile(paths[1], []byte("changed-length"), 0600); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(call(), failure("changed")) {
		t.Fatal("published partial or stale inspection")
	}
}

func TestDeploymentFlags(t *testing.T) {
	path := filepath.Join(hashTemp(t), "missing")
	for _, flags := range []any{nil, []bool{}, []bool{true, false}, []any{nil}, []int{1}, []string{"true"}, false} {
		data, _ := json.Marshal(map[string]any{"v": 1, "op": "deployment", "paths": []string{path}, "sizes": []int{2}, "archives": flags})
		if !bytes.Equal(Handle(data), failure("invalid")) {
			t.Fatal("accepted invalid flags")
		}
	}
	for _, raw := range []string{
		`{"v":1,"op":"deployment","sizes":[1],"paths":["/test"]}`,
		`{"v":1,"op":"deployment","sizes":[1],"paths":["/test"],"archives":[true],"extra":0}`,
		`{"v":1,"op":"deployment","sizes":[1],"paths":["/test"],"archives":[true],"archives":[false]}`,
		`{"v":1,"op":"batch","sizes":[1],"paths":["/test"],"archives":[true]}`,
	} {
		if !bytes.Equal(Handle([]byte(raw)), failure("invalid")) {
			t.Fatal("invalid envelope accepted")
		}
	}
}
