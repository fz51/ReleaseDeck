//go:build linux

package core

import (
	"os"
	"runtime"
	"syscall"
)

const hashPlatformSupported = true
const hashRootedTraversal = runtime.GOOS != "android"

func hashReadFlags() int                     { return os.O_RDONLY | syscall.O_NOFOLLOW | syscall.O_NONBLOCK }
func validPlatformHashPath(path string) bool { return true }
func hashLink(info os.FileInfo) bool         { return info.Mode()&os.ModeSymlink != 0 }
func hashChangeToken(info os.FileInfo) any {
	if stat, ok := info.Sys().(*syscall.Stat_t); ok {
		return [2]int64{int64(stat.Ctim.Sec), int64(stat.Ctim.Nsec)}
	}
	return nil
}

func hashHandleChangeToken(file *os.File) (any, error) { return nil, nil }

// Android callers pass a parent path resolved within the granted OS scope.
// Deliberately do not depend on restricted or absent /proc/self/fd.
func hashScopedPathMatches(file *os.File, path string) (bool, error) { return true, nil }
