package main

import (
	"archive/zip"
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func TestOneTimeSeed(t *testing.T) {
	root := t.TempDir()
	pub, err := initKey(root)
	must(t, err)
	if _, err := initKey(root); err == nil {
		t.Fatal("overwrote seed")
	}
	key, err := takeKey(root)
	must(t, err)
	if base64.StdEncoding.EncodeToString(key.Public().(ed25519.PublicKey)) != pub {
		t.Fatal("wrong public key")
	}
	if _, err := takeKey(root); err == nil {
		t.Fatal("reused seed")
	}
	seed := filepath.Join(root, seedName)
	for _, size := range []int{0, 31, 33} {
		must(t, os.WriteFile(seed, make([]byte, size), 0600))
		if _, err := takeKey(root); err == nil {
			t.Fatal("invalid seed")
		}
		if _, err := os.Stat(seed); !os.IsNotExist(err) {
			t.Fatal("seed still present")
		}
	}
}

func TestRelease(t *testing.T) {
	key := ed25519.NewKeyFromSeed(make([]byte, 32))
	data := []byte("local test archive")
	sum := sha256.Sum256(data)
	for _, tc := range scenarios {
		t.Run(tc.name, func(t *testing.T) {
			r := fixture(tc.name, data, key)
			fetch := func(path string) []byte {
				w := httptest.NewRecorder()
				r.ServeHTTP(w, httptest.NewRequest("GET", path, nil))
				if w.Code != 200 {
					t.Fatal("missing response", path)
				}
				return w.Body.Bytes()
			}
			var list []struct {
				Tag        string `json:"tag_name"`
				Prerelease bool
				Draft      bool
				URL        string `json:"html_url"`
				Assets     []struct {
					Name, State, Digest string
					Size                int
					URL                 string `json:"browser_download_url"`
				}
			}
			must(t, json.Unmarshal(fetch("/repos/fz51/ReleaseDeck/releases?per_page=100"), &list))
			tag := newTag
			if tc.name == "downgrade" {
				tag = olderTag
			}
			if len(list) != 1 || list[0].Tag != tag || !list[0].Prerelease || list[0].Draft ||
				list[0].URL != "https://github.com/fz51/ReleaseDeck/releases/tag/"+tag || len(list[0].Assets) != 3 {
				t.Fatal("bad release metadata")
			}
			if tc.name != "downgrade" {
				for i, name := range []string{"SHA256SUMS", "ReleaseDeck-windows-x64.zip", "ReleaseDeck-windows-x64.zip.sig"} {
					if i == 2 && tc.name == "tamper" {
						break
					}
					path := "/fz51/ReleaseDeck/releases/download/" + tag + "/" + name
					asset := list[0].Assets[i]
					body := fetch(path)
					if asset.Name != name || asset.State != "uploaded" || asset.Size != len(body) ||
						asset.URL != "https://github.com"+path {
						t.Fatal("bad asset")
					}
					matches := asset.Digest == fmt.Sprintf("sha256:%x", sha256.Sum256(body))
					if matches == (tc.name == "tamper" && i == 1) {
						t.Fatal("unexpected digest")
					}
					switch i {
					case 0:
						if string(body) != fmt.Sprintf("%x  ReleaseDeck-windows-x64.zip\n", sum) {
							t.Fatal("checksum")
						}
					case 1:
						if len(body) != len(data) || bytes.Equal(data, body) == (tc.name == "tamper") {
							t.Fatal("archive")
						}
					case 2:
						payload := fmt.Sprintf("fz51/ReleaseDeck/windows-x64/v1\n%s\nReleaseDeck-windows-x64.zip\n%d\n%x\n", tag, len(data), sum)
						if len(body) != 64 || ed25519.Verify(key.Public().(ed25519.PublicKey), []byte(payload), body) == (tc.name == "forgery") {
							t.Fatal("signature")
						}
					}
				}
			}
			if !r.complete() {
				t.Fatal("incomplete requests")
			}
			w := httptest.NewRecorder()
			r.ServeHTTP(w, httptest.NewRequest(http.MethodGet, listPath, nil))
			if r.complete() || w.Code != 400 {
				t.Fatal("unexpected additional request")
			}
		})
	}
	if sha256.Sum256(data) != sum {
		t.Fatal("tampering leaked across scenarios")
	}
}

func TestEventOrderAndPID(t *testing.T) {
	for _, tc := range scenarios {
		var log strings.Builder
		for i, stage := range tc.stages {
			tag := oldTag
			if i == 1 {
				tag = newTag
			}
			for _, e := range strings.Fields(stage) {
				fmt.Fprintf(&log, "%s %d %s\n", e, 11+i, tag)
			}
		}
		trace := log.String()
		if !events([]byte(trace), tc.stages, 11) {
			t.Fatal(tc.name)
		}
		for _, bad := range []string{
			trace + "fail 11 " + oldTag + "\n", strings.TrimSpace(trace),
			strings.Replace(trace, "config 11", "config 12", 1),
			strings.Replace(trace, oldTag, newTag, 1),
			strings.Replace(trace, "start 11", "pass 11", 1),
			strings.ReplaceAll(trace, " 11 ", " 0 "),
			strings.ReplaceAll(trace, " 11 ", " 44 "),
		} {
			if events([]byte(bad), tc.stages, 11) {
				t.Fatal("accepted invalid events", tc.name)
			}
		}
		if len(tc.stages) > 1 && events([]byte(strings.ReplaceAll(trace, " 12 ", " 11 ")), tc.stages, 11) {
			t.Fatal("reused PID")
		}
	}
}

func TestEvidence(t *testing.T) {
	source := t.TempDir()
	oldDir, newDir := filepath.Join(source, "old"), filepath.Join(source, "new")
	for _, dir := range []string{oldDir, newDir} {
		must(t, os.MkdirAll(filepath.Join(dir, "data"), 0700))
		must(t, os.WriteFile(filepath.Join(dir, "data", "app.so"), []byte(filepath.Base(dir)), 0600))
	}
	oldHash, err := hashTree(oldDir)
	must(t, err)
	newHash, err := hashTree(newDir)
	must(t, err)
	data, err := pack(newDir)
	must(t, err)
	archive, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	must(t, err)
	aot, err := archive.Open("data/app.so")
	must(t, err)
	contents, err := io.ReadAll(aot)
	must(t, err)
	must(t, aot.Close())
	if string(contents) != "new" {
		t.Fatal("wrong archive")
	}
	for _, tc := range scenarios {
		dir := t.TempDir()
		downloads := filepath.Join(dir, "downloads")
		must(t, os.Mkdir(downloads, 0700))
		app := oldDir
		if tc.name == "success" {
			app = newDir
		}
		must(t, os.CopyFS(filepath.Join(dir, "app"), os.DirFS(app)))
		if tc.name != "tamper" && tc.name != "downgrade" {
			must(t, os.WriteFile(filepath.Join(downloads, packageName), data, 0600))
		}
		work := filepath.Join(dir, "ReleaseDeck-update-check")
		if tc.name == "success" || tc.name == "rollback" {
			must(t, os.Mkdir(work, 0700))
			if verifyFiles(dir, tc.name, oldHash, newHash, sha256.Sum256(data)) {
				t.Fatal("missing evidence")
			}
			if tc.name == "success" {
				must(t, os.CopyFS(filepath.Join(work, "previous"), os.DirFS(oldDir)))
			} else {
				must(t, os.CopyFS(filepath.Join(work, "failed"), os.DirFS(newDir)))
			}
		}
		if !verifyFiles(dir, tc.name, oldHash, newHash, sha256.Sum256(data)) {
			t.Fatal(tc.name)
		}
		must(t, os.WriteFile(filepath.Join(dir, "app", "data", "app.so"), []byte("modified"), 0600))
		if verifyFiles(dir, tc.name, oldHash, newHash, sha256.Sum256(data)) {
			t.Fatal("modified app")
		}
	}
}

func TestExclusiveReport(t *testing.T) {
	root := t.TempDir()
	r := report{OK: true, Cases: []outcome{{"success", true}}}
	if !r.save(root) || r.save(root) {
		t.Fatal("report not exclusive")
	}
	b, err := os.ReadFile(filepath.Join(root, "report.json"))
	must(t, err)
	if strings.TrimSpace(string(b)) != `{"ok":true,"cases":[{"name":"success","ok":true}]}` {
		t.Fatal("unexpected fields")
	}
}

func TestLoopbackService(t *testing.T) {
	key := ed25519.NewKeyFromSeed(make([]byte, 32))
	archive := bytes.Repeat([]byte("Windows x64 test data"), 8192)
	r := fixture("success", archive, key)
	origin, stop, err := serveLocal(r)
	must(t, err)
	defer stop()
	if !strings.HasPrefix(origin, "http://127.0.0.1:") {
		t.Fatal("unexpected origin")
	}
	client := &http.Client{Transport: &http.Transport{Proxy: nil}, Timeout: 5 * time.Second}
	defer client.CloseIdleConnections()
	prefix := repoPath + "/download/" + newTag + "/"
	for _, path := range []string{listPath, prefix + checksums, prefix + packageName, prefix + signatureName} {
		resp, err := client.Get(origin + path)
		must(t, err)
		body, err := io.ReadAll(resp.Body)
		must(t, err)
		must(t, resp.Body.Close())
		if resp.StatusCode != http.StatusOK || resp.ContentLength != int64(len(body)) || !bytes.Equal(body, r.replies[path]) {
			t.Fatal("unexpected response", path)
		}
	}
	if !r.complete() {
		t.Fatal("missing requests")
	}
}

func TestRejectRepeatedBuild(t *testing.T) {
	root := t.TempDir()
	_, err := initKey(root)
	must(t, err)
	for _, v := range []string{"old", "new"} {
		dir := filepath.Join(root, v)
		must(t, os.MkdirAll(filepath.Join(dir, "data"), 0700))
		must(t, os.WriteFile(filepath.Join(dir, "data", "app.so"), []byte("same"), 0600))
		must(t, os.WriteFile(filepath.Join(dir, "version"), []byte(v), 0600))
	}
	var results report
	if run(root, &results) == nil || results.OK || len(results.Cases) > 0 {
		t.Fatal("used duplicate AOT build")
	}
	if _, err := os.Stat(filepath.Join(root, seedName)); !os.IsNotExist(err) {
		t.Fatal("seed survives preflight")
	}
}
