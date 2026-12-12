package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

var errChildRunning = errors.New("无法确认新进程已退出，已保留备份")

// 只读取当前进程令牌。查询失败时不允许启动，绝不请求提升权限。
func ensureUser() error {
	token, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return fmt.Errorf("无法检查当前权限: %w", err)
	}
	defer token.Close()
	var elevated, size uint32
	err = syscall.GetTokenInformation(token, syscall.TokenElevation,
		(*byte)(unsafe.Pointer(&elevated)), 4, &size)
	if err != nil {
		return fmt.Errorf("无法检查当前权限: %w", err)
	}
	if size != 4 || elevated != 0 {
		return errors.New("请以普通用户身份运行 ReleaseDeck")
	}
	return nil
}

func localExePath(path string) bool {
	return filepath.IsAbs(path) && len(filepath.VolumeName(path)) == 2 &&
		strings.EqualFold(filepath.Ext(path), ".exe") && !strings.ContainsAny(path[2:], ":\x00")
}

// 先持有原进程的只读句柄，再向系统核实映像路径。超时不会结束原进程。
func watchParent(pid uint32, expectedExe string) (wait func(time.Duration) error, close func(), err error) {
	if pid == 0 || !localExePath(expectedExe) {
		return nil, nil, errors.New("原进程或路径无效")
	}
	const queryLimitedInformation = 0x1000
	h, err := syscall.OpenProcess(queryLimitedInformation|syscall.SYNCHRONIZE, false, pid)
	if err != nil {
		return nil, nil, fmt.Errorf("无法打开原进程: %w", err)
	}
	var mu sync.Mutex
	close = func() {
		mu.Lock()
		defer mu.Unlock()
		if h != 0 {
			syscall.CloseHandle(h)
			h = 0
		}
	}
	query := syscall.NewLazyDLL("kernel32.dll").NewProc("QueryFullProcessImageNameW")
	var buf [32768]uint16
	n := uint32(len(buf))
	ok, _, queryErr := query.Call(uintptr(h), 0, uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&n)))
	if ok == 0 {
		close()
		return nil, nil, fmt.Errorf("无法核实原进程路径: %w", queryErr)
	}
	actual := syscall.UTF16ToString(buf[:n])
	if !strings.EqualFold(filepath.Clean(actual), filepath.Clean(expectedExe)) {
		close()
		return nil, nil, errors.New("原进程路径与安装位置不符")
	}
	// 同时检查文件标识，防止在区分大小写的 NTFS 目录中把重名文件当成同一个。
	a, e1 := os.Stat(actual)
	b, e2 := os.Stat(expectedExe)
	if e1 != nil || e2 != nil || !os.SameFile(a, b) {
		close()
		return nil, nil, errors.New("无法确认原进程文件身份")
	}
	wait = func(timeout time.Duration) error {
		mu.Lock()
		defer mu.Unlock()
		if h == 0 {
			return os.ErrClosed
		}
		if timeout < 0 || timeout > (syscall.INFINITE-1)*time.Millisecond {
			return errors.New("等待时长无效")
		}
		ms := uint32((timeout + time.Millisecond - 1) / time.Millisecond)
		state, err := syscall.WaitForSingleObject(h, ms)
		if err != nil {
			return fmt.Errorf("等待原进程失败: %w", err)
		}
		if state != syscall.WAIT_OBJECT_0 {
			return errors.New("原进程仍在运行")
		}
		return nil
	}
	return wait, close, nil
}

// CreateProcess 继承当前普通用户令牌，不经 Shell，不继承打开的句柄。
// 显式传入应用路径和工作目录，确保带空格的路径也不会触发程序名搜索。
func startDesktopApp(exe string) (syscall.ProcessInformation, error) {
	var child syscall.ProcessInformation
	if !localExePath(exe) {
		return child, errors.New("应用路径无效")
	}
	if err := ensureUser(); err != nil {
		return child, err
	}
	exe = filepath.Clean(exe)
	application, err := syscall.UTF16PtrFromString(exe)
	if err != nil {
		return child, err
	}
	args, err := syscall.UTF16PtrFromString(syscall.EscapeArg(exe))
	if err != nil {
		return child, err
	}
	dir, err := syscall.UTF16PtrFromString(filepath.Dir(exe))
	if err != nil {
		return child, err
	}
	var si syscall.StartupInfo
	si.Cb = uint32(unsafe.Sizeof(si))
	if err := syscall.CreateProcess(application, args, nil, nil, false, 0, nil, dir, &si, &child); err != nil {
		return child, fmt.Errorf("无法启动 ReleaseDeck: %w", err)
	}
	syscall.CloseHandle(child.Thread)
	return child, nil
}

func restartOld(exe string) error {
	child, err := startDesktopApp(exe)
	if err != nil {
		return err
	}
	syscall.CloseHandle(child.Process)
	return nil
}

func systemUser32() (*syscall.LazyDLL, error) {
	// user32 必须从系统目录加载，不能在更新包目录中搜索。
	var dir [32768]uint16
	getDir := syscall.NewLazyDLL("kernel32.dll").NewProc("GetSystemDirectoryW")
	n, _, err := getDir.Call(uintptr(unsafe.Pointer(&dir[0])), uintptr(len(dir)))
	if n == 0 || n >= uintptr(len(dir)) {
		return nil, fmt.Errorf("无法读取系统目录: %w", err)
	}
	return syscall.NewLazyDLL(filepath.Join(syscall.UTF16ToString(dir[:n]), "user32.dll")), nil
}

// windows/runner/flutter_window.cpp 只在 Flutter 首帧回调后调用 Show()。
// 限定窗口类、标题及子进程 PID，另一个已打开的窗口不能替新版通过验收。
func newWindowProbe() (func(uint32) uintptr, error) {
	ui, err := systemUser32()
	if err != nil {
		return nil, err
	}
	find := ui.NewProc("FindWindowExW")
	owner := ui.NewProc("GetWindowThreadProcessId")
	visible := ui.NewProc("IsWindowVisible")
	area := ui.NewProc("GetClientRect")
	title := ui.NewProc("GetWindowTextW")
	send := ui.NewProc("SendMessageTimeoutW")
	for _, p := range []*syscall.LazyProc{find, owner, visible, area, title, send} {
		if err := p.Find(); err != nil {
			return nil, err
		}
	}
	class, _ := syscall.UTF16PtrFromString("FLUTTER_RUNNER_WIN32_WINDOW")
	const caption = "ReleaseDeck"
	const smtoBlockAbortIfHungErrorOnExit = 0x01 | 0x02 | 0x20
	return func(pid uint32) uintptr {
		var hwnd uintptr
		for {
			hwnd, _, _ = find.Call(0, hwnd, uintptr(unsafe.Pointer(class)), 0)
			if hwnd == 0 {
				return 0
			}
			var got uint32
			owner.Call(hwnd, uintptr(unsafe.Pointer(&got)))
			if got != pid {
				continue
			}
			shown, _, _ := visible.Call(hwnd)
			if shown == 0 {
				continue
			}
			var rect struct{ left, top, right, bottom int32 }
			measured, _, _ := area.Call(hwnd, uintptr(unsafe.Pointer(&rect)))
			if measured == 0 || rect.right <= rect.left || rect.bottom <= rect.top {
				continue
			}
			var label [len(caption) + 2]uint16
			title.Call(hwnd, uintptr(unsafe.Pointer(&label[0])), uintptr(len(label)))
			if syscall.UTF16ToString(label[:]) != caption {
				continue
			}
			// WM_NULL 不改变窗口状态。限制单次消息等待，避免卡死的 GUI 阻塞恢复。
			responded, _, _ := send.Call(hwnd, 0, 0, 0, smtoBlockAbortIfHungErrorOnExit, 200, 0)
			got = 0
			owner.Call(hwnd, uintptr(unsafe.Pointer(&got)))
			if responded != 0 && got == pid {
				return hwnd
			}
			return 0
		}
	}, nil
}

const firstFrameStability = 1500 * time.Millisecond

// 首次发现、切换窗口、消息超时或窗口消失时，重新开始稳定期。
type frameObservation struct {
	hwnd  uintptr
	since time.Time
}

func (f *frameObservation) ready(hwnd uintptr, now time.Time) bool {
	if hwnd == 0 || hwnd != f.hwnd {
		f.hwnd, f.since = hwnd, now
		return false
	}
	return now.Sub(f.since) >= firstFrameStability
}

func launchChecked(exe string, timeout time.Duration) error {
	if timeout <= firstFrameStability {
		return errors.New("启动等待时长不足")
	}
	probe, err := newWindowProbe()
	if err != nil {
		return err
	}
	child, err := startDesktopApp(exe)
	if err != nil {
		return err
	}
	defer syscall.CloseHandle(child.Process)
	deadline := time.Now().Add(timeout)
	var frame frameObservation
	for time.Now().Before(deadline) {
		hwnd := probe(child.ProcessId)
		now := time.Now()
		stable := now.Before(deadline) && frame.ready(hwnd, now)
		// 每次探测后都通过创建时返回的句柄检查存活，绝不按 PID 重新打开进程。
		var ms uint32
		if !stable {
			ms = 150
		}
		state, err := syscall.WaitForSingleObject(child.Process, ms)
		if err != nil || (state != syscall.WAIT_TIMEOUT && state != syscall.WAIT_OBJECT_0) {
			return errChildRunning
		}
		if state == syscall.WAIT_OBJECT_0 {
			return errors.New("新版在启动期间提前退出")
		}
		if stable {
			return nil
		}
	}
	// 超时只处理本函数创建的子进程，且须先确认退出才能替换文件或重启旧版。
	killErr := syscall.TerminateProcess(child.Process, 1)
	state, err := syscall.WaitForSingleObject(child.Process, 5000)
	if err != nil || state != syscall.WAIT_OBJECT_0 {
		return errors.Join(errChildRunning, killErr, err)
	}
	return errors.New("新版未能及时显示稳定且响应的窗口")
}
