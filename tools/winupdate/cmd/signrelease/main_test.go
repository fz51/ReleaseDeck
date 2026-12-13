package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/fz51/ReleaseDeck/tools/winupdate/internal/releaseformat"
)

type signingFixture struct {
	archive, key string
	public       ed25519.PublicKey
	pem          []byte
}

// 每次随机产生的密钥只在测试临时目录使用，由 testing 自动删除，仓库没有私钥夹具。
func signingSample(t *testing.T) signingFixture {
	t.Helper()
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	defer clear(private)
	der, err := x509.MarshalPKCS8PrivateKey(private)
	if err != nil {
		t.Fatal(err)
	}
	defer clear(der)
	encoded := pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	folder := t.TempDir()
	archive := filepath.Join(folder, releaseformat.ArchiveName)
	key := filepath.Join(folder, "temporary-private.pem")
	if err := os.WriteFile(archive, []byte("isolated archive fixture"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(key, encoded, 0o600); err != nil {
		t.Fatal(err)
	}
	return signingFixture{archive, key, public, encoded}
}

func (sample signingFixture) args(command string) []string {
	args := []string{command, "--archive", sample.archive, "--tag", "v0.1.0-preview-4", "--public-key", base64.StdEncoding.EncodeToString(sample.public)}
	if command == "sign" {
		args = append(args, "--private-key", sample.key)
	}
	return args
}

func invoke(t *testing.T, sample signingFixture, args []string) (int, string) {
	t.Helper()
	var out, diagnostics bytes.Buffer
	code := run(args, &out, &diagnostics)
	printed := out.String() + diagnostics.String()
	if bytes.Contains([]byte(printed), sample.pem) || strings.Contains(printed, "-----BEGIN PRIVATE KEY-----") {
		t.Fatal("private key appeared in output")
	}
	return code, printed
}

func TestSignVerifyRawDetachedSignature(t *testing.T) {
	sample := signingSample(t)
	if code, text := invoke(t, sample, sample.args("sign")); code != 0 {
		t.Fatalf("sign failed %d: %s", code, text)
	}
	raw, err := os.ReadFile(sample.archive + ".sig")
	if err != nil {
		t.Fatal(err)
	}
	if len(raw) != ed25519.SignatureSize {
		t.Fatal("signature is not raw64")
	}
	data, err := os.ReadFile(sample.archive)
	if err != nil {
		t.Fatal(err)
	}
	payload := releaseformat.Payload("v0.1.0-preview-4", int64(len(data)), sha256.Sum256(data))
	if !ed25519.Verify(sample.public, payload, raw) {
		t.Fatal("signature differs from installer contract")
	}
	if code, text := invoke(t, sample, sample.args("verify")); code != 0 {
		t.Fatalf("verify failed %d: %s", code, text)
	}
	if content, err := os.ReadFile(sample.key); err != nil || !bytes.Equal(content, sample.pem) {
		t.Fatal("changed private key file")
	}
	if code, _ := invoke(t, sample, sample.args("sign")); code != 1 {
		t.Fatal("overwrote existing signature")
	}
	if content, err := os.ReadFile(sample.archive + ".sig"); err != nil || !bytes.Equal(content, raw) {
		t.Fatal("changed existing signature")
	}
}

func TestSignRequiresMatchingPublicKey(t *testing.T) {
	sample := signingSample(t)
	other := signingSample(t)
	args := sample.args("sign")
	args[6] = base64.StdEncoding.EncodeToString(other.public)
	if code, _ := invoke(t, sample, args); code != 1 {
		t.Fatal("accepted mismatched keypair")
	}
	if _, err := os.Lstat(sample.archive + ".sig"); !os.IsNotExist(err) {
		t.Fatal("created signature for mismatched key")
	}
}

func TestVerifyRejectsModifiedVersionPackageSignatureAndKey(t *testing.T) {
	for _, kind := range []string{"archive", "tag", "tag-spelling", "signature", "key", "short", "long", "base64-text"} {
		t.Run(kind, func(t *testing.T) {
			sample := signingSample(t)
			if code, text := invoke(t, sample, sample.args("sign")); code != 0 {
				t.Fatal(text)
			}
			args := sample.args("verify")
			sigPath := sample.archive + ".sig"
			sig, err := os.ReadFile(sigPath)
			if err != nil {
				t.Fatal(err)
			}
			switch kind {
			case "archive":
				err = os.WriteFile(sample.archive, []byte("tampered archive fixture"), 0o600)
			case "tag":
				args[4] = "v0.1.0-preview-5"
			case "tag-spelling":
				args[4] = "v0.1.0-preview.4"
			case "signature":
				sig[0] ^= 1
				err = os.WriteFile(sigPath, sig, 0o600)
			case "key":
				other := signingSample(t)
				args[6] = base64.StdEncoding.EncodeToString(other.public)
			case "short":
				err = os.WriteFile(sigPath, sig[:63], 0o600)
			case "long":
				err = os.WriteFile(sigPath, append(sig, 0), 0o600)
			case "base64-text":
				err = os.WriteFile(sigPath, []byte(base64.StdEncoding.EncodeToString(sig)), 0o600)
			}
			if err != nil {
				t.Fatal(err)
			}
			if code, _ := invoke(t, sample, args); code != 1 {
				t.Fatal("accepted changed signed context")
			}
		})
	}
}

func TestPrivateKeyFormatIsStrict(t *testing.T) {
	for _, kind := range []string{"malformed", "two-blocks", "trailing-data", "leading-data", "wrong-type", "encrypted", "headers", "oversized", "empty"} {
		t.Run(kind, func(t *testing.T) {
			sample := signingSample(t)
			data := bytes.Clone(sample.pem)
			switch kind {
			case "malformed":
				data = []byte("-----BEGIN PRIVATE KEY-----\nwrong\n-----END PRIVATE KEY-----\n")
			case "two-blocks":
				data = append(data, sample.pem...)
			case "trailing-data":
				data = append(data, []byte("unrelated text")...)
			case "leading-data":
				data = append([]byte("unrelated text\n"), data...)
			case "wrong-type":
				key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
				if err != nil {
					t.Fatal(err)
				}
				der, err := x509.MarshalPKCS8PrivateKey(key)
				if err != nil {
					t.Fatal(err)
				}
				data = pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
			case "encrypted":
				data = pem.EncodeToMemory(&pem.Block{Type: "ENCRYPTED PRIVATE KEY", Bytes: []byte("unavailable")})
			case "headers":
				block, _ := pem.Decode(sample.pem)
				block.Headers = map[string]string{"Comment": "unsupported"}
				data = pem.EncodeToMemory(block)
			case "oversized":
				data = make([]byte, (16<<10)+1)
			case "empty":
				data = nil
			}
			if err := os.WriteFile(sample.key, data, 0o600); err != nil {
				t.Fatal(err)
			}
			if code, _ := invoke(t, sample, sample.args("sign")); code != 1 {
				t.Fatal("accepted unsupported private key format")
			}
			if _, err := os.Lstat(sample.archive + ".sig"); !os.IsNotExist(err) {
				t.Fatal("created signature after invalid private key")
			}
		})
	}
}

func TestPublicKeyAndArgumentsAreStrict(t *testing.T) {
	sample := signingSample(t)
	for _, key := range []string{"", strings.Repeat("A", 44), base64.StdEncoding.EncodeToString(make([]byte, 32)), base64.RawStdEncoding.EncodeToString(sample.public), base64.StdEncoding.EncodeToString(sample.public) + "\n", "not a key"} {
		if _, err := publicKey(key); err == nil {
			t.Fatal("accepted noncanonical public key")
		}
	}
	for _, args := range [][]string{nil, {"unknown"}, {"sign"}, {"sign", "--test-keypair"}, {"verify", "--private-key", "do-not-echo-sensitive-input"}, {"sign", "--unknown", "do-not-echo-sensitive-input"}} {
		code, text := invoke(t, sample, args)
		if code != 2 || strings.Contains(text, "do-not-echo-sensitive-input") {
			t.Fatal("invalid argument handling")
		}
	}
	for _, args := range [][]string{{"--help"}, {"sign", "--help"}, {"verify", "--help"}} {
		if code, _ := invoke(t, sample, args); code != 0 {
			t.Fatal("help failed")
		}
	}
}

func TestLocalFileConstraintsAndCustomSignature(t *testing.T) {
	sample := signingSample(t)
	if code, text := invoke(t, sample, sample.args("sign")); code != 0 {
		t.Fatal(text)
	}
	sig, err := os.ReadFile(sample.archive + ".sig")
	if err != nil {
		t.Fatal(err)
	}
	other := filepath.Join(t.TempDir(), releaseformat.SignatureName)
	if err := os.WriteFile(other, sig, 0o600); err != nil {
		t.Fatal(err)
	}
	if code, text := invoke(t, sample, append(sample.args("verify"), "--signature", other)); code != 0 {
		t.Fatal(text)
	}
	wrong := filepath.Join(t.TempDir(), "other.zip")
	if err := os.WriteFile(wrong, []byte("fixture"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := openLocal(wrong, releaseformat.MaxPackageBytes, releaseformat.ArchiveName); err == nil {
		t.Fatal("accepted wrong package filename")
	}
	if _, err := openLocal(filepath.Join(filepath.Dir(wrong), "..", "other.zip"), 1024, ""); err == nil {
		t.Fatal("accepted parent traversal")
	}
	if _, err := openLocal(filepath.Dir(wrong), 1024, ""); err == nil {
		t.Fatal("accepted directory")
	}
	if _, err := openLocal(wrong, 1, ""); err == nil {
		t.Fatal("accepted oversized input")
	}
}

func TestChangedInputAndSymlinksAreRejected(t *testing.T) {
	sample := signingSample(t)
	input, err := openLocal(sample.archive, releaseformat.MaxPackageBytes, releaseformat.ArchiveName)
	if err != nil {
		t.Fatal(err)
	}
	defer input.close()
	if err := os.WriteFile(sample.archive, []byte("changed after opening"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(sample.archive, time.Now().Add(-time.Hour), time.Now().Add(-time.Hour)); err != nil {
		t.Fatal(err)
	}
	if _, _, err := digestArchive(input); err == nil {
		t.Fatal("accepted modified open input")
	}
	t.Run("linked-key-and-output", func(t *testing.T) {
		sample := signingSample(t)
		link := filepath.Join(t.TempDir(), "linked-key.pem")
		if err := os.Symlink(sample.key, link); err != nil {
			t.Skipf("symlink privilege unavailable: %v", err)
		}
		args := sample.args("sign")
		args[8] = link
		if code, _ := invoke(t, sample, args); code != 1 {
			t.Fatal("accepted linked private key")
		}
		marker := filepath.Join(t.TempDir(), "keep")
		if err := os.WriteFile(marker, []byte("unchanged"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(marker, sample.archive+".sig"); err != nil {
			t.Fatal(err)
		}
		if code, _ := invoke(t, sample, sample.args("sign")); code != 1 {
			t.Fatal("overwrote linked output")
		}
		if got, err := os.ReadFile(marker); err != nil || string(got) != "unchanged" {
			t.Fatal("changed link target")
		}
	})
}
