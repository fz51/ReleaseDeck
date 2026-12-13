package main

import (
	"bytes"
	"crypto/sha256"
	"testing"

	"github.com/fz51/ReleaseDeck/tools/winupdate/internal/releaseformat"
)

// 当安装助手与离线工具分别演进时，禁止无意改变已有发行签名契约。
func TestOfflineSigningContractMatchesInstaller(t *testing.T) {
	for _, tag := range []string{"v0.1.0-preview.2", "v0.1.0-preview-4", "v1.2.3"} {
		digest := sha256.Sum256([]byte("release format contract"))
		if !bytes.Equal(signingPayload(tag, 123, digest), releaseformat.Payload(tag, 123, digest)) {
			t.Fatal("offline payload differs from installer")
		}
		if _, ok := parseTag(tag); ok != releaseformat.ValidTag(tag) {
			t.Fatal("tag validation differs")
		}
	}
	if int64(maxInput) != releaseformat.MaxPackageBytes {
		t.Fatal("offline and installer package limits differ")
	}
}
