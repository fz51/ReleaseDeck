//go:build darwin

package core

import (
	"bytes"
	"os"
	"runtime"
	"syscall"
	"unsafe"
)

const hashPlatformSupported = true
const hashRootedTraversal = false

func hashReadFlags() int                     { return os.O_RDONLY | syscall.O_NOFOLLOW | syscall.O_NONBLOCK }
func validPlatformHashPath(path string) bool { return true }
func hashLink(info os.FileInfo) bool         { return info.Mode()&os.ModeSymlink != 0 }
func hashChangeToken(info os.FileInfo) any {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return [2]int64{int64(stat.Ctimespec.Sec), int64(stat.Ctimespec.Nsec)}
	}
	return nil
}

func hashHandleChangeToken(file *os.File) (any, error) { return nil, nil }

// F_GETPATH checks the opened object's canonical path without opening parents
// outside an Apple security-scoped URL. No /proc filesystem is required.
func hashScopedPathMatches(file *os.File, path string) (bool, error) {
	var buffer [4096]byte
	_, _, errno := syscall.Syscall(syscall.SYS_FCNTL, file.Fd(), syscall.F_GETPATH,
		uintptr(unsafe.Pointer(&buffer[0])))
	runtime.KeepAlive(file)
	if errno != 0 {
		return false, errno
	}
	end := bytes.IndexByte(buffer[:], 0)
	if end < 0 {
		return false, os.ErrInvalid
	}
	return string(buffer[:end]) == path, nil
}
