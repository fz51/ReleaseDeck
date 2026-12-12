package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"time"
)

var errSignature = errors.New("缺少可信签名或签名无效")
var errVersion = errors.New("目标版本必须高于安装版本")
var errLayout = errors.New("需要独立、可写且无附加文件的本地安装目录")
var errChanged = errors.New("验签后文件发生变化")

const maxInput = 128 << 20

type transaction struct {
	root, work, stage, backup string
	oldHash, newHash          [32]byte
	moved                     bool
}

func fileDigest(path string) ([32]byte, error) {
	var digest [32]byte
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Size() < 1 || info.Size() > maxInput {
		return digest, errLayout
	}
	f, err := os.Open(path)
	if err != nil {
		return digest, err
	}
	defer f.Close()
	hash := sha256.New()
	n, err := io.Copy(hash, io.LimitReader(f, maxInput+1))
	if err != nil || n != info.Size() {
		return digest, errChanged
	}
	copy(digest[:], hash.Sum(nil))
	return digest, nil
}

// 安装包只有程序和 Flutter 资源。用户配置一直由各平台偏好存储持有，绝不迁移或覆盖。
func treeDigest(dir string) ([32]byte, error) {
	var result [32]byte
	required := map[string]bool{"ReleaseDeck.exe": true, "ReleaseDeckUpdate.exe": true, "flutter_windows.dll": true, "data/icudtl.dat": true, "data/app.so": true, "data/flutter_assets/assets/runner.py": true}
	hash := sha256.New()
	count := 0
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, e := filepath.Rel(dir, path)
		if e != nil {
			return e
		}
		rel = filepath.ToSlash(rel)
		if d.IsDir() {
			if rel != "." && rel != "data" && !strings.HasPrefix(rel, "data/flutter_assets/") && rel != "data/flutter_assets" {
				return errLayout
			}
			return nil
		}
		if !d.Type().IsRegular() || (!required[rel] && !strings.HasPrefix(rel, "data/flutter_assets/")) {
			return errLayout
		}
		count++
		if count > 4096 {
			return errLayout
		}
		digest, e := fileDigest(path)
		if e != nil {
			return e
		}
		fmt.Fprintf(hash, "%d:%s:%x\n", len(rel), rel, digest)
		delete(required, rel)
		return nil
	})
	if err != nil {
		return result, err
	}
	if len(required) != 0 {
		return result, errLayout
	}
	copy(result[:], hash.Sum(nil))
	return result, nil
}

func regularPath(path string) bool {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path || strings.HasPrefix(path, `\\`) {
		return false
	}
	actual, err := filepath.EvalSymlinks(path)
	return err == nil && strings.EqualFold(path, actual)
}

func prepare(req request, current string, key ed25519.PublicKey) (*transaction, error) {
	if len(key) != ed25519.PublicKeySize {
		return nil, errSignature
	}
	if !newer(req.Target, current) {
		return nil, errVersion
	}
	signature, err := base64.StdEncoding.Strict().DecodeString(req.Signature)
	if err != nil || len(signature) != ed25519.SignatureSize {
		return nil, errSignature
	}
	root := filepath.Dir(req.Executable)
	if filepath.Base(req.Executable) != "ReleaseDeck.exe" || filepath.Base(req.Package) != "ReleaseDeck-windows-x64.zip" || !regularPath(req.Executable) || !regularPath(req.Package) || root == filepath.Dir(root) {
		return nil, errLayout
	}
	info, err := os.Lstat(req.Package)
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > maxInput {
		return nil, errLayout
	}
	// 同一份受限内存快照用于验签和解包，避免校验后重新打开下载路径。
	f, err := os.Open(req.Package)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxInput+1))
	if err != nil || int64(len(data)) != info.Size() {
		return nil, errChanged
	}
	if !ed25519.Verify(key, signingPayload(req.Target, info.Size(), sha256.Sum256(data)), signature) {
		return nil, errSignature
	}
	oldHash, err := treeDigest(root)
	if err != nil {
		return nil, err
	}
	work, err := os.MkdirTemp(filepath.Dir(root), "ReleaseDeck-update-")
	if err != nil {
		return nil, err
	}
	tx := &transaction{root: root, work: work, stage: filepath.Join(work, "candidate"), backup: filepath.Join(work, "previous"), oldHash: oldHash}
	if err = os.Mkdir(tx.stage, 0700); err == nil {
		err = unpack(bytes.NewReader(data), info.Size(), tx.stage)
	}
	if err == nil {
		tx.newHash, err = treeDigest(tx.stage)
	}
	if err != nil {
		tx.cleanup()
		return nil, err
	}
	return tx, nil
}

func (tx *transaction) cleanup() {
	// 仅清理从未开始替换的临时内容。移动过旧目录后即使断电也不得清理备份。
	if !tx.moved {
		_ = os.RemoveAll(tx.work)
	}
}

func intact(dir string, expected [32]byte) bool {
	actual, err := treeDigest(dir)
	return err == nil && actual == expected
}

// 仅在原进程句柄已退出后调用。备份和候选目录同卷，文件不逐个覆盖。
// 若断电打断两次重命名，previous 仍是完整可运行目录，不能自动删除。
func (tx *transaction) apply(launch func(string, time.Duration) error, restart func(string) error) error {
	exe := filepath.Join(tx.root, "ReleaseDeck.exe")
	if !intact(tx.root, tx.oldHash) {
		return errChanged
	}
	failOld := func(reason error) error {
		if !intact(tx.root, tx.oldHash) {
			return errors.Join(reason, errChanged)
		}
		return errors.Join(reason, restart(exe))
	}
	if !intact(tx.stage, tx.newHash) {
		return failOld(errChanged)
	}
	if err := os.Rename(tx.root, tx.backup); err != nil {
		return failOld(err)
	}
	tx.moved = true
	restore := func(reason error) error {
		if !intact(tx.backup, tx.oldHash) {
			return errors.Join(reason, errChanged)
		}
		if e := os.Rename(tx.backup, tx.root); e != nil {
			return errors.Join(reason, e)
		}
		return failOld(reason)
	}
	if err := os.Rename(tx.stage, tx.root); err != nil {
		return restore(err)
	}
	var launchErr error
	if !intact(tx.root, tx.newHash) {
		launchErr = errChanged
	} else {
		launchErr = launch(exe, 45*time.Second)
	}
	if launchErr == nil {
		return nil
	}
	if errors.Is(launchErr, errChildRunning) {
		return launchErr
	}
	if err := os.Rename(tx.root, filepath.Join(tx.work, "failed")); err != nil {
		return errors.Join(launchErr, err)
	}
	return restore(launchErr)
}
