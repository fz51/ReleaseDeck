//go:build windows

package core

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"unsafe"
)

const hashPlatformSupported = true
const hashRootedTraversal = true

func hashReadFlags() int { return os.O_RDONLY }
func validPlatformHashPath(path string) bool {
	// Local drive paths only: no UNC/network, device namespace, pipes, ADS,
	// reserved DOS devices, or Win32 trailing-dot/space normalization aliases.
	volume := filepath.VolumeName(path)
	if len(volume) != 2 || volume[1] != ':' ||
		!((volume[0] >= 'a' && volume[0] <= 'z') || (volume[0] >= 'A' && volume[0] <= 'Z')) {
		return false
	}
	if strings.ContainsAny(path[2:], ":/<>\"|?*") {
		return false
	}
	for _, part := range strings.Split(path[3:], `\`) {
		if part == "" || strings.TrimRight(part, " .") != part {
			return false
		}
		name := strings.ToUpper(strings.TrimRight(strings.SplitN(part, ".", 2)[0], " "))
		if name == "CON" || name == "PRN" || name == "AUX" || name == "NUL" ||
			name == "CLOCK$" || name == "CONIN$" || name == "CONOUT$" {
			return false
		}
		if len(name) == 4 && (strings.HasPrefix(name, "COM") || strings.HasPrefix(name, "LPT")) && name[3] >= '0' && name[3] <= '9' {
			return false
		}
		if strings.HasPrefix(name, "COM") || strings.HasPrefix(name, "LPT") {
			suffix := name[3:]
			if suffix == "¹" || suffix == "²" || suffix == "³" {
				return false
			}
		}
	}
	return true
}
func hashLink(info os.FileInfo) bool {
	if info.Mode()&os.ModeSymlink != 0 {
		return true
	}
	if attr, ok := info.Sys().(*syscall.Win32FileAttributeData); ok {
		return attr.FileAttributes&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0
	}
	return true
}
func hashChangeToken(info os.FileInfo) any {
	if attr, ok := info.Sys().(*syscall.Win32FileAttributeData); ok {
		return [3]uint32{attr.FileAttributes, attr.CreationTime.HighDateTime, attr.CreationTime.LowDateTime}
	}
	return nil
}

// FILE_BASIC_INFO's ChangeTime detects same-length rewrites even when the
// caller restores LastWriteTime. It is read from the already verified handle.
var hashFileInformation = syscall.NewLazyDLL("kernel32.dll").NewProc("GetFileInformationByHandleEx")

func hashHandleChangeToken(file *os.File) (any, error) {
	var basic struct {
		Creation, Access, Write, Change int64
		Attributes                      uint32
		Padding                         uint32
	}
	if err := hashFileInformation.Find(); err != nil {
		return nil, err
	}
	result, _, err := hashFileInformation.Call(uintptr(file.Fd()), 0,
		uintptr(unsafe.Pointer(&basic)), unsafe.Sizeof(basic))
	if result == 0 {
		if err != syscall.Errno(0) {
			return nil, err
		}
		return nil, errors.New("unavailable")
	}
	return basic.Change, nil
}

func hashScopedPathMatches(file *os.File, path string) (bool, error) { return true, nil }
