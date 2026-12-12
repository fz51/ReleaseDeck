package main

import (
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestWindowsExePath(t *testing.T) {
	if !localExePath("C:\\应用 目录\\ReleaseDeck.EXE") {
		t.Fatal("拒绝了本地绝对路径")
	}
	for _, name := range []string{"", "ReleaseDeck.exe", "C:ReleaseDeck.exe", "C:\\ReleaseDeck.cmd",
		"\\\\server\\share\\ReleaseDeck.exe", "\\\\?\\C:\\ReleaseDeck.exe", "C:\\data:ReleaseDeck.exe", "C:\\bad\x00.exe"} {
		if localExePath(name) {
			t.Errorf("接受了无效路径 %q", name)
		}
	}
	if err := restartOld("ReleaseDeck.exe"); err == nil {
		t.Fatal("不允许从 PATH 启动")
	}
	if err := launchChecked("ReleaseDeck.exe", time.Second); err == nil {
		t.Fatal("等待时间过短时不能启动")
	}
}

func TestWatchParentValidatesImage(t *testing.T) {
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	if _, _, err := watchParent(0, exe); err == nil {
		t.Fatal("接受了空 PID")
	}
	wrong := filepath.Join(t.TempDir(), filepath.Base(exe))
	if err := os.WriteFile(wrong, []byte("different"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, release, err := watchParent(uint32(os.Getpid()), wrong); err == nil {
		release()
		t.Fatal("同名文件不能代替原进程")
	}
}

// 子进程只等自身标准输入关闭，在父测试故障时也会随管道关闭退出。
func TestWatchParentWaitsForExactChild(t *testing.T) {
	const marker = "RELEASEDECK_TEST_WAIT_CHILD"
	if os.Getenv(marker) == "1" {
		_, _ = io.Copy(io.Discard, os.Stdin)
		return
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, exe, "-test.run=^TestWatchParentWaitsForExactChild$")
	cmd.Env = append(os.Environ(), marker+"=1")
	input, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		input.Close()
		if err := cmd.Wait(); err != nil {
			t.Error(err)
		}
	}()
	wait, release, err := watchParent(uint32(cmd.Process.Pid), exe)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	if wait(25*time.Millisecond) == nil {
		t.Fatal("原进程尚未退出")
	}
	if err := input.Close(); err != nil {
		t.Fatal(err)
	}
	if err := wait(10 * time.Second); err != nil {
		t.Fatal(err)
	}
	if err := wait(0); err != nil {
		t.Fatal(err)
	}
	release()
	if !errors.Is(wait(0), os.ErrClosed) {
		t.Fatal("关闭后不应复用句柄")
	}
}

func TestWindowProbeIgnoresOtherProcesses(t *testing.T) {
	probe, err := newWindowProbe()
	if err != nil {
		t.Fatal(err)
	}
	if probe(uint32(os.Getpid())) != 0 {
		t.Fatal("测试进程没有 Flutter 主窗口")
	}
}

func TestFrameNeedsContinuousResponses(t *testing.T) {
	var frame frameObservation
	start := time.Now()
	for _, step := range []struct {
		hwnd    uintptr
		elapsed time.Duration
		ready   bool
	}{
		{1, 0, false},
		{1, firstFrameStability - time.Millisecond, false},
		{0, firstFrameStability, false}, // 未响应
		{1, 2 * time.Second, false},
		{2, 3 * time.Second, false}, // 窗口重建
		{2, 3*time.Second + firstFrameStability, true},
		{0, 5 * time.Second, false},
	} {
		if frame.ready(step.hwnd, start.Add(step.elapsed)) != step.ready {
			t.Errorf("窗口 %d 在 %s 时状态错误", step.hwnd, step.elapsed)
		}
	}
}
