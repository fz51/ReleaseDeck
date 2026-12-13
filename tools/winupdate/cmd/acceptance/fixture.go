// 本地 Windows 跨版本验收专用。正式更新助手不导入此命令。
package main

import (
	"archive/zip"
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sync"

	"github.com/fz51/ReleaseDeck/tools/winupdate/internal/releaseformat"
)

const (
	oldTag        = "v0.1.0-preview-401"
	newTag        = "v0.1.0-preview-402"
	olderTag      = "v0.1.0-preview-400"
	packageName   = releaseformat.ArchiveName
	signatureName = releaseformat.SignatureName
	checksums     = "SHA256SUMS"
	listPath      = "/repos/fz51/ReleaseDeck/releases?per_page=100"
	repoPath      = "/fz51/ReleaseDeck/releases"
	seedName      = "once.seed"
)

var invalid = errors.New("验收条件不符")

// 种子只跨越两次构建。拒绝覆盖、复用，且在处理任何发行内容前先删除。
func initKey(root string) (string, error) {
	pub, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return "", err
	}
	defer clear(key)
	name := filepath.Join(root, seedName)
	f, err := os.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return "", err
	}
	_, err = f.Write(key[:ed25519.SeedSize])
	if err = errors.Join(err, f.Close()); err != nil {
		_ = os.Remove(name)
		return "", err
	}
	return base64.StdEncoding.EncodeToString(pub), nil
}

func takeKey(root string) (ed25519.PrivateKey, error) {
	name := filepath.Join(root, seedName)
	s, err := os.Lstat(name)
	if err != nil || !s.Mode().IsRegular() {
		return nil, invalid
	}
	f, err := os.Open(name)
	if err != nil {
		return nil, err
	}
	seed, err := io.ReadAll(io.LimitReader(f, ed25519.SeedSize+1))
	defer clear(seed)
	if err = errors.Join(err, f.Close(), os.Remove(name)); err != nil || len(seed) != ed25519.SeedSize {
		return nil, invalid
	}
	return ed25519.NewKeyFromSeed(seed), nil
}

func pack(dir string) ([]byte, error) {
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	if err := w.AddFS(os.DirFS(dir)); err != nil {
		return nil, err
	}
	if err := w.Close(); err != nil {
		return nil, err
	}
	return buf.Bytes(), nil
}

// 以公开的签名协议独立构造发行内容，避免直接复用被测助手的验签实现。
func fixture(name string, data []byte, key ed25519.PrivateKey) *release {
	tag := newTag
	if name == "downgrade" {
		tag = olderTag
	}
	sum := sha256.Sum256(data)
	sig := ed25519.Sign(key, releaseformat.Payload(tag, int64(len(data)), sum))
	if name == "forgery" {
		sig[0] ^= 1
	}
	prefix := repoPath + "/download/" + tag + "/"
	files := map[string][]byte{
		packageName:   data,
		checksums:     []byte(fmt.Sprintf("%x  %s\n", sum, packageName)),
		signatureName: sig,
	}
	assets := []map[string]any{}
	replies := map[string][]byte{}
	for _, file := range []string{checksums, packageName, signatureName} {
		body := files[file]
		path := prefix + file
		assets = append(assets, map[string]any{
			"name": file, "state": "uploaded", "size": len(body),
			"digest":               fmt.Sprintf("sha256:%x", sha256.Sum256(body)),
			"browser_download_url": "https://github.com" + path,
		})
		if name == "tamper" && file == packageName {
			body = bytes.Clone(body)
			body[len(body)/2] ^= 1
		}
		replies[path] = body
	}
	replies[listPath], _ = json.Marshal([]map[string]any{{
		"draft": false, "prerelease": true, "tag_name": tag,
		"html_url": "https://github.com" + repoPath + "/tag/" + tag, "assets": assets,
	}})
	want := []string{listPath, prefix + checksums, prefix + packageName, prefix + signatureName}
	switch name {
	case "downgrade":
		want = want[:1]
	case "tamper":
		want = want[:3]
	}
	return &release{replies: replies, want: want}
}

// 除核对应用记录外，独立检查实际读取顺序。拒绝降级时不应请求任何附件。
type release struct {
	mu      sync.Mutex
	replies map[string][]byte
	want    []string
	failed  bool
}

func (r *release) ServeHTTP(w http.ResponseWriter, req *http.Request) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if req.Method != http.MethodGet || len(r.want) == 0 || r.want[0] != req.RequestURI {
		r.failed = true
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	body := r.replies[req.RequestURI]
	r.want = r.want[1:]
	if req.RequestURI == listPath {
		w.Header().Set("Content-Type", "application/json")
	}
	w.Header().Set("Content-Length", fmt.Sprint(len(body)))
	if n, err := w.Write(body); err != nil || n != len(body) {
		r.failed = true
	}
}

func (r *release) complete() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return !r.failed && len(r.want) == 0
}
