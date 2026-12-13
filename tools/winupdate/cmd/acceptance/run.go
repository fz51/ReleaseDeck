package main

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"time"

	"github.com/fz51/ReleaseDeck/tools/winupdate/internal/releaseformat"
)

type outcome struct {
	Name string `json:"name"`
	OK   bool   `json:"ok"`
}
type report struct {
	OK    bool      `json:"ok"`
	Cases []outcome `json:"cases"`
}

func (r *report) save(root string) bool {
	f, err := os.OpenFile(filepath.Join(root, "report.json"), os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return false
	}
	err = json.NewEncoder(f).Encode(r)
	return f.Close() == nil && err == nil
}

func run(root string, r *report) error {
	key, err := takeKey(root)
	if err != nil {
		return invalid
	}
	defer clear(key)
	oldDir, newDir := filepath.Join(root, "old"), filepath.Join(root, "new")
	oldHash, err := hashTree(oldDir)
	if err != nil {
		return invalid
	}
	newHash, err := hashTree(newDir)
	if err != nil || oldHash == newHash {
		return invalid
	}
	a, err := hashFile(filepath.Join(oldDir, "data", "app.so"))
	if err != nil {
		return invalid
	}
	b, err := hashFile(filepath.Join(newDir, "data", "app.so"))
	if err != nil || a == b {
		return invalid
	}
	data, err := pack(newDir)
	if err != nil || int64(len(data)) > releaseformat.MaxPackageBytes {
		return invalid
	}
	for _, s := range scenarios {
		err := runCase(root, s.name, s.stages, oldHash, newHash, data, key)
		r.Cases = append(r.Cases, outcome{s.name, err == nil})
		if err != nil {
			return invalid
		}
	}
	if !matches(oldDir, oldHash) || !matches(newDir, newHash) {
		return invalid
	}
	r.OK = true
	return nil
}

func runCase(root, name string, stages []string, oldHash, newHash digest, data []byte, key ed25519.PrivateKey) error {
	dir := filepath.Join(root, name)
	app := filepath.Join(dir, "app")
	if err := os.Mkdir(dir, 0700); err != nil {
		return invalid
	}
	if err := os.Mkdir(filepath.Join(dir, "downloads"), 0700); err != nil {
		return invalid
	}
	if err := os.CopyFS(app, os.DirFS(filepath.Join(root, "old"))); err != nil || !matches(app, oldHash) {
		return invalid
	}

	endpoint := fixture(name, data, key)
	origin, closeServer, err := serveLocal(endpoint)
	if err != nil {
		return invalid
	}
	defer closeServer()
	pid, err := observe(dir, name, origin)
	if err != nil || !endpoint.complete() {
		return invalid
	}
	trace, err := os.ReadFile(filepath.Join(dir, "events.txt"))
	if err != nil || !events(trace, stages, pid) || !verifyFiles(dir, name, oldHash, newHash, sha256.Sum256(data)) {
		return invalid
	}
	return nil
}

func serveLocal(endpoint *release) (string, func(), error) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return "", nil, err
	}
	server := &http.Server{Handler: endpoint, ReadHeaderTimeout: 5 * time.Second, WriteTimeout: 60 * time.Second,
		IdleTimeout: 10 * time.Second, ErrorLog: log.New(io.Discard, "", 0)}
	go server.Serve(listener)
	return "http://" + listener.Addr().String(), func() { _ = server.Close() }, nil
}
