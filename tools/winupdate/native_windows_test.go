//go:build windows

package main

import (
	"archive/zip"
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"
	"unsafe"
)

// 对本次生成的真实 ZIP 做独立文件事务验收。测试密钥只保留在本进程内。
// 只处理测试目录副本，模拟启动结果，绝不调用进程启动或变更发布归档。
func TestWindowsPackageStaging(t *testing.T) {
	bundle := os.Getenv("RELEASEDECK_WINDOWS_BUNDLE")
	if bundle == "" {
		t.Skip("未提供 Windows 构建目录")
	}
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" ||
		os.Getenv("RUNNER_OS") != "Windows" || !filepath.IsAbs(bundle) || len(filepath.VolumeName(bundle)) != 2 {
		t.Fatal("只允许在 Windows 托管构建机验证发布包")
	}
	must := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	digest, err := treeDigest(bundle)
	must(err)
	root := fixtureRoot(t)
	installed := filepath.Join(root, "试用 旧版")
	must(os.CopyFS(installed, os.DirFS(bundle)))
	must(os.WriteFile(filepath.Join(installed, "data", "flutter_assets", "NOTICES.Z"), []byte("old"), 0600))
	old, err := treeDigest(installed)
	must(err)
	const name = "ReleaseDeck-windows-x64.zip"
	pack := os.Getenv("RELEASEDECK_WINDOWS_ARCHIVE")
	if !filepath.IsAbs(pack) || filepath.Base(pack) != name || len(filepath.VolumeName(pack)) != 2 {
		t.Fatal("未提供本次 Windows 归档")
	}
	data, err := os.ReadFile(pack)
	must(err)
	archive := filepath.Join(root, name)
	must(os.WriteFile(archive, data, 0600))
	pub, private, err := ed25519.GenerateKey(rand.Reader)
	must(err)
	const tag = "v0.1.0-preview-4"
	sig := ed25519.Sign(private, signingPayload(tag, int64(len(data)), sha256.Sum256(data)))
	req := request{Executable: filepath.Join(installed, "ReleaseDeck.exe"), Package: archive,
		Target: tag, Signature: base64.StdEncoding.EncodeToString(sig)}
	tx, err := prepare(req, oldVersion, pub)
	must(err)
	defer tx.cleanup()
	if !intact(tx.stage, digest) || old == digest {
		t.Fatal("待安装目录与 Flutter 原始产物不符，或模拟旧版无变化")
	}
	// 首次模拟启动失败，验证备份恢复，再用全新的事务完成替换。
	failure := fmt.Errorf("模拟首帧超时")
	restarted := false
	err = tx.apply(func(string, time.Duration) error { return failure }, func(string) error { restarted = true; return nil })
	if err == nil || !restarted || !intact(installed, old) {
		t.Fatal("未能恢复原有目录")
	}
	retry, err := prepare(req, oldVersion, pub)
	must(err)
	defer retry.cleanup()
	must(retry.apply(func(string, time.Duration) error { return nil }, func(string) error { return failure }))
	if !intact(installed, digest) || !intact(bundle, digest) || !intact(retry.backup, old) {
		t.Fatal("替换后的内容、原始构建目录或旧版备份不一致")
	}
}

// 仅在一次性托管 Windows 构建机上使用真实 Flutter 包。Windows 已知文件夹
// 不一定遵循 APPDATA 等环境变量，不能在开发者的登录配置中运行此验收。
func TestNativeWindowsUpdate(t *testing.T) {
	bundle := os.Getenv("RELEASEDECK_WINDOWS_BUNDLE")
	if bundle == "" {
		t.Skip("未提供 Windows 构建目录")
	}
	if os.Getenv("GITHUB_ACTIONS") != "true" || os.Getenv("RUNNER_ENVIRONMENT") != "github-hosted" ||
		os.Getenv("RUNNER_OS") != "Windows" || !filepath.IsAbs(bundle) || len(filepath.VolumeName(bundle)) != 2 {
		t.Fatal("原生验收要求 GitHub 托管的 Windows 构建机和本地绝对路径")
	}
	check := func(err error) {
		t.Helper()
		if err != nil {
			t.Fatal(err)
		}
	}
	// 单独确认令牌状态，不能把读取权限信息失败当成可跳过的提权环境。
	token, err := syscall.OpenCurrentProcessToken()
	check(err)
	defer token.Close()
	var elevated, size uint32
	check(syscall.GetTokenInformation(token, syscall.TokenElevation,
		(*byte)(unsafe.Pointer(&elevated)), 4, &size))
	if size != 4 {
		t.Fatal("无法确定测试进程权限")
	}
	if elevated != 0 {
		if ensureUser() == nil {
			t.Fatal("更新器错误地允许了管理员进程")
		}
		t.Skip("已确认更新器拒绝管理员进程，跳过需要普通用户的目录切换与首帧验收")
	}
	check(ensureUser())

	// 发布目录始终只读。测试归档与模拟旧版仅存在于随机临时目录。
	root := fixtureRoot(t)
	installed := filepath.Join(root, "更新 验收")
	exe := filepath.Join(installed, "ReleaseDeck.exe")
	sourceHash, err := treeDigest(bundle)
	check(err)
	check(os.CopyFS(installed, os.DirFS(bundle)))
	var data bytes.Buffer
	archive := zip.NewWriter(&data)
	check(archive.AddFS(os.DirFS(installed)))
	check(archive.Close())
	packagePath := filepath.Join(root, "ReleaseDeck-windows-x64.zip")
	check(os.WriteFile(packagePath, data.Bytes(), 0600))

	// 用现有资源区分两个目录，保留真实的启动程序、动态库和应用快照。
	resource := filepath.Join("data", "flutter_assets", "NOTICES.Z")
	original, err := os.ReadFile(filepath.Join(installed, resource))
	check(err)
	old := append(bytes.Clone(original), []byte("old-installation")...)
	check(os.WriteFile(filepath.Join(installed, resource), old, 0600))

	pub, private, err := ed25519.GenerateKey(rand.Reader)
	check(err)
	const target = "v0.1.0-preview-4"
	message := signingPayload(target, int64(data.Len()), sha256.Sum256(data.Bytes()))
	req := request{
		Executable: exe, Package: packagePath, Target: target,
		Signature: base64.StdEncoding.EncodeToString(ed25519.Sign(private, message)),
	}
	child, err := startDesktopApp(exe)
	check(err)
	defer func() {
		// 启动验收本身失败时仅清理由本测试创建并持有句柄的旧版进程。
		if state, err := syscall.WaitForSingleObject(child.Process, 0); err == nil && state == syscall.WAIT_TIMEOUT {
			if err := syscall.TerminateProcess(child.Process, 1); err != nil {
				t.Error(err)
			}
			syscall.WaitForSingleObject(child.Process, 5000)
		}
		syscall.CloseHandle(child.Process)
	}()
	req.ParentPID = child.ProcessId
	tx, prepareErr := prepare(req, "v0.1.0-preview-3", pub)
	if prepareErr == nil {
		defer tx.cleanup()
	}
	// 即使准备失败，也要让自己启动的旧版正常退出。
	check(closeNativeWindow(exe, child.ProcessId))
	check(prepareErr)

	applyErr := tx.apply(launchChecked, restartOld)
	// 在报错以前也尝试关闭失败恢复时重启的旧版。只允许命中本次临时副本。
	closeErr := closeNativeWindow(exe, 0)
	if applyErr != nil {
		t.Errorf("应用更新失败: %v", applyErr)
	}
	check(closeErr)
	if !intact(installed, sourceHash) || !intact(bundle, sourceHash) || !intact(tx.backup, tx.oldHash) {
		t.Fatal("原始发布目录、安装目录或旧版备份与预期摘要不一致")
	}
	for _, test := range []struct {
		dir  string
		want []byte
	}{{installed, original}, {tx.backup, old}} {
		actual, err := os.ReadFile(filepath.Join(test.dir, resource))
		check(err)
		if !bytes.Equal(actual, test.want) {
			t.Errorf("更新后的资源与预期版本不符: %s", filepath.Base(test.dir))
		}
	}
}

// watchParent 同时核对进程映像绝对路径与文件标识。newWindowProbe 进一步
// 验证 PID、窗口类、标题、可见性及消息响应，其他 ReleaseDeck 窗口不得接收 WM_CLOSE。
func closeNativeWindow(exe string, expectedPID uint32) error {
	probe, err := newWindowProbe()
	if err != nil {
		return err
	}
	ui, err := systemUser32()
	if err != nil {
		return err
	}
	find := ui.NewProc("FindWindowExW")
	owner := ui.NewProc("GetWindowThreadProcessId")
	post := ui.NewProc("PostMessageW")
	class, _ := syscall.UTF16PtrFromString("FLUTTER_RUNNER_WIN32_WINDOW")
	deadline := time.Now().Add(45 * time.Second)
	for time.Now().Before(deadline) {
		var hwnd uintptr
		for {
			hwnd, _, _ = find.Call(0, hwnd, uintptr(unsafe.Pointer(class)), 0)
			if hwnd == 0 {
				break
			}
			var pid uint32
			owner.Call(hwnd, uintptr(unsafe.Pointer(&pid)))
			if pid == 0 || (expectedPID != 0 && expectedPID != pid) {
				continue
			}
			wait, release, err := watchParent(pid, exe)
			if err != nil {
				continue
			}
			if probe(pid) != hwnd {
				release()
				continue
			}
			defer release()
			const wmClose = 0x0010
			if ok, _, err := post.Call(hwnd, wmClose, 0, 0); ok == 0 {
				return fmt.Errorf("关闭验收窗口失败: %w", err)
			}
			return wait(15 * time.Second)
		}
		time.Sleep(100 * time.Millisecond)
	}
	return fmt.Errorf("未找到对应临时副本的可响应窗口")
}
