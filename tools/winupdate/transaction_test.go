package main

import (
	"archive/zip"
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"
)

const oldVersion = "v0.1.0-preview-3"

// Windows 的 TEMP 可以是 8.3 短路径。仅将测试夹具放在实际长路径下，
// 不允许正式更新流程自动跟随链接或接受安装路径别名。
func fixtureRoot(t *testing.T) string {
	t.Helper()
	raw := t.TempDir()
	root, err := filepath.EvalSymlinks(raw)
	if err != nil {
		t.Fatal(err)
	}
	if root != raw {
		t.Log("已将测试临时目录的别名转换为实际路径")
	}
	return root
}

func sample(t *testing.T) (request, ed25519.PublicKey, string) {
	t.Helper()
	root := fixtureRoot(t)
	install := filepath.Join(root, "发版台 旧版")
	settings := filepath.Join(root, "user", "shared_preferences.json")
	if err := os.MkdirAll(filepath.Dir(settings), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(settings, []byte(`{"project":"验收","sessionMinutes":2}`), 0600); err != nil {
		t.Fatal(err)
	}
	var b bytes.Buffer
	z := zip.NewWriter(&b)
	for _, name := range zipRequiredFiles {
		p := filepath.Join(install, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(p), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte("v3-"+name), 0600); err != nil {
			t.Fatal(err)
		}
		w, err := z.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = w.Write([]byte("v4-" + name)); err != nil {
			t.Fatal(err)
		}
	}
	if err := z.Close(); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "ReleaseDeck-windows-x64.zip")
	if err := os.WriteFile(path, b.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
	if !regularPath(filepath.Join(install, "ReleaseDeck.exe")) || !regularPath(path) {
		t.Fatal("临时安装路径或压缩包路径不符合正式更新流程的规范路径约束")
	}
	if _, err := treeDigest(install); err != nil {
		t.Fatalf("模拟旧版目录检查失败: %v", err)
	}
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tag := "v0.1.0-preview-4"
	sig := ed25519.Sign(priv, signingPayload(tag, int64(b.Len()), sha256.Sum256(b.Bytes())))
	return request{Executable: filepath.Join(install, "ReleaseDeck.exe"), Package: path, Target: tag, Signature: base64.StdEncoding.EncodeToString(sig)}, pub, settings
}

func requireContent(t *testing.T, path, value string) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil || string(data) != value {
		t.Fatalf("%s 内容不符: %v", filepath.Base(path), err)
	}
}
func TestProductionKeyIsNotBootstrappedFromTest(t *testing.T) {
	req, _, _ := sample(t)
	if tx, err := prepare(req, oldVersion, pinnedKey()); err == nil {
		tx.cleanup()
		t.Fatal("测试签名不应被发行公钥接受")
	}
	for _, s := range []string{"v0.1.0-preview.3", "v0.1.0-preview-2", "v0.1.0-preview-04", "v0.1.0-preview-4\n", "v0.0.8", ""} {
		if newer(s, oldVersion) {
			t.Fatal(s)
		}
	}
	if !newer("v0.1.0-preview.10", oldVersion) || !newer("v0.1.0", oldVersion) || newer("v0.1.0-preview-8", "v0.1.0") {
		t.Fatal("版本比较错误")
	}
}
func TestUntrustedInputCannotInstall(t *testing.T) {
	for _, which := range []string{"missing", "wrong key", "signature", "payload", "version", "downgrade", "extra config"} {
		t.Run(which, func(t *testing.T) {
			req, key, settings := sample(t)
			switch which {
			case "missing":
				req.Signature = ""
			case "wrong key":
				key, _, _ = ed25519.GenerateKey(rand.Reader)
			case "signature":
				req.Signature = base64.StdEncoding.EncodeToString(make([]byte, 64))
			case "payload":
				if err := os.WriteFile(req.Package, []byte("changed after download"), 0600); err != nil {
					t.Fatal(err)
				}
			case "version":
				req.Target = "v0.1.0-preview-5"
			case "downgrade":
				req.Target = "v0.1.0-preview-2"
			case "extra config":
				if err := os.WriteFile(filepath.Join(filepath.Dir(req.Executable), "shared_preferences.json"), []byte("local"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			want := errSignature
			switch which {
			case "downgrade":
				want = errVersion
			case "extra config":
				want = errLayout
			}
			if tx, err := prepare(req, oldVersion, key); err == nil {
				tx.cleanup()
				t.Fatal("应拒绝")
			} else if !errors.Is(err, want) {
				t.Fatalf("拒绝原因不符，期望 %v，实际 %v", want, err)
			}
			requireContent(t, req.Executable, "v3-ReleaseDeck.exe")
			requireContent(t, settings, `{"project":"验收","sessionMinutes":2}`)
		})
	}
}
func TestSignedReplacement(t *testing.T) {
	for _, which := range []string{"success", "launch failure", "uncertain child", "changed after verification", "old tree changed", "interrupted before exit", "rename failure"} {
		t.Run(which, func(t *testing.T) {
			req, key, settings := sample(t)
			tx, err := prepare(req, oldVersion, key)
			if err != nil {
				t.Fatal(err)
			}
			defer tx.cleanup()
			defer requireContent(t, settings, `{"project":"验收","sessionMinutes":2}`)
			if which == "interrupted before exit" {
				tx.cleanup()
				requireContent(t, req.Executable, "v3-ReleaseDeck.exe")
				if _, e := os.Stat(tx.work); !os.IsNotExist(e) {
					t.Fatal(e)
				}
				return
			}
			if which == "changed after verification" || which == "old tree changed" {
				folder := tx.stage
				if which == "old tree changed" {
					folder = tx.root
				}
				if err := os.WriteFile(filepath.Join(folder, "flutter_windows.dll"), []byte("changed"), 0600); err != nil {
					t.Fatal(err)
				}
			}
			if which == "rename failure" {
				if err := os.Mkdir(tx.backup, 0700); err != nil {
					t.Fatal(err)
				}
			}
			launches, restarts := 0, 0
			err = tx.apply(func(exe string, timeout time.Duration) error {
				launches++
				requireContent(t, exe, "v4-ReleaseDeck.exe")
				if which == "launch failure" {
					return errors.New("startup failed")
				}
				if which == "uncertain child" {
					return errChildRunning
				}
				return nil
			}, func(exe string) error { restarts++; requireContent(t, exe, "v3-ReleaseDeck.exe"); return nil })
			if (err == nil) != (which == "success") {
				t.Fatal(err)
			}
			tx.cleanup()
			if which == "success" || which == "uncertain child" {
				if launches != 1 || restarts != 0 {
					t.Fatal("错误的启动次数")
				}
				requireContent(t, filepath.Join(tx.backup, "ReleaseDeck.exe"), "v3-ReleaseDeck.exe")
				requireContent(t, req.Executable, "v4-ReleaseDeck.exe")
			} else {
				requireContent(t, req.Executable, "v3-ReleaseDeck.exe")
				if (restarts == 1) != (which != "old tree changed") || (launches == 1) != (which == "launch failure") {
					t.Fatalf("错误的恢复次数 %d %d", launches, restarts)
				}
			}
		})
	}
}
