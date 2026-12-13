package main

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

var kernel = syscall.NewLazyDLL("kernel32.dll")

// 先挂起，再加入本次专有的 Job，避免旧版初始化期间有子进程脱离观察。
// 不附加调试器，不枚举用户进程，不按映像名称结束程序。
func start(job uintptr, dir string) (syscall.ProcessInformation, error) {
	var p syscall.ProcessInformation
	exe := filepath.Join(dir, "app", "ReleaseDeck.exe")
	app, err := syscall.UTF16PtrFromString(exe)
	if err != nil {
		return p, err
	}
	cmd, err := syscall.UTF16PtrFromString(syscall.EscapeArg(exe))
	if err != nil {
		return p, err
	}
	cwd, err := syscall.UTF16PtrFromString(dir)
	if err != nil {
		return p, err
	}
	var si syscall.StartupInfo
	si.Cb = uint32(unsafe.Sizeof(si))
	const createSuspended = 4
	if err := syscall.CreateProcess(app, cmd, nil, nil, false, createSuspended, nil, cwd, &si, &p); err != nil {
		return p, err
	}
	defer syscall.CloseHandle(p.Thread)
	ok, _, _ := kernel.NewProc("AssignProcessToJobObject").Call(job, uintptr(p.Process))
	if ok != 0 {
		count, _, _ := kernel.NewProc("ResumeThread").Call(uintptr(p.Thread))
		if uint32(count) == 1 {
			return p, nil
		}
	}
	_ = syscall.TerminateProcess(p.Process, 1)
	syscall.CloseHandle(p.Process)
	return p, invalid
}

// JOBOBJECT_BASIC_ACCOUNTING_INFORMATION。无需在 Dart 进程退出后依赖其管道，
// 仍能区分辅助进程、成功启动的应用和尚未结束的回退流程。
func active(job uintptr) (uint32, error) {
	var info struct {
		User, Kernel, PeriodUser, PeriodKernel int64
		PageFaults, Total, Active, Terminated  uint32
	}
	const basicAccounting = 1
	ok, _, _ := kernel.NewProc("QueryInformationJobObject").Call(job, basicAccounting,
		uintptr(unsafe.Pointer(&info)), unsafe.Sizeof(info), 0)
	if ok == 0 {
		return 0, invalid
	}
	return info.Active, nil
}

func exitTime(h syscall.Handle) (int64, int64, error) {
	state, err := syscall.WaitForSingleObject(h, 0)
	if err != nil || state != syscall.WAIT_OBJECT_0 {
		return 0, 0, invalid
	}
	var code uint32
	if syscall.GetExitCodeProcess(h, &code) != nil || code != 0 {
		return 0, 0, invalid
	}
	var created, exited, k, u syscall.Filetime
	if syscall.GetProcessTimes(h, &created, &exited, &k, &u) != nil {
		return 0, 0, invalid
	}
	return created.Nanoseconds(), exited.Nanoseconds(), nil
}

func successor(job uintptr, pid uint32) (syscall.Handle, error) {
	const queryLimited = 0x1000
	h, err := syscall.OpenProcess(queryLimited|syscall.SYNCHRONIZE, false, pid)
	if err != nil {
		return 0, err
	}
	var belongs uint32
	ok, _, _ := kernel.NewProc("IsProcessInJob").Call(uintptr(h), job, uintptr(unsafe.Pointer(&belongs)))
	if ok == 0 || belongs == 0 {
		syscall.CloseHandle(h)
		return 0, invalid
	}
	return h, nil
}

func observe(dir, name, origin string) (uint32, error) {
	if os.Setenv("RELEASEDECK_E2E_CASE", name) != nil || os.Setenv("RELEASEDECK_E2E_ORIGIN", origin) != nil {
		return 0, invalid
	}
	job, _, _ := kernel.NewProc("CreateJobObjectW").Call(0, 0)
	if job == 0 {
		return 0, invalid
	}
	defer syscall.CloseHandle(syscall.Handle(job))
	first, err := start(job, dir)
	if err != nil {
		return 0, err
	}
	defer syscall.CloseHandle(first.Process)
	finished := false
	defer func() {
		if !finished {
			kernel.NewProc("TerminateJobObject").Call(job, 1)
		}
	}()
	var next syscall.Handle
	deadline := time.Now().Add(3 * time.Minute)
	for time.Now().Before(deadline) {
		count, err := active(job)
		if err != nil {
			return 0, err
		}
		// 新版会保留至少五秒供独立检查。失败回退时新版立即退出，可从
		// 完整的 start/crash/恢复记录和已还原的目录核对该次尝试。
		if (name == "success" || name == "rollback") && next == 0 {
			trace, _ := os.ReadFile(filepath.Join(dir, "events.txt"))
			for _, line := range strings.Split(string(trace), "\n") {
				fields := strings.Fields(line)
				if len(fields) != 3 || fields[0] != "start" || fields[2] != newTag {
					continue
				}
				if _, _, err := exitTime(first.Process); err != nil {
					return 0, invalid
				}
				if name == "success" {
					n, err := strconv.ParseUint(fields[1], 10, 32)
					if err != nil {
						return 0, invalid
					}
					next, err = successor(job, uint32(n))
					if err != nil {
						return 0, err
					}
					defer syscall.CloseHandle(next)
				}
				break
			}
		}
		if count == 0 {
			finished = true
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	_, oldExit, err := exitTime(first.Process)
	if !finished || err != nil {
		return 0, invalid
	}
	if name == "success" {
		created, exited, err := exitTime(next)
		if err != nil || created < oldExit || time.Duration(exited-created) < 5*time.Second {
			return 0, invalid
		}
	}
	return first.ProcessId, nil
}
