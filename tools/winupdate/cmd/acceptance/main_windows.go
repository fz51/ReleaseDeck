package main

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"syscall"
	"unsafe"
)

// 仅与同目录的 run.ps1 隔离工作区配套。脚本另行检查交互式桌面、管理员组和空配置。
func isolated(root string) bool {
	if runtime.GOARCH != "amd64" || !filepath.IsAbs(root) || len(filepath.VolumeName(root)) != 2 ||
		!regexp.MustCompile("^ReleaseDeck-e2e-[0-9a-f]{32}$").MatchString(filepath.Base(root)) {
		return false
	}
	exe, err := os.Executable()
	if err != nil || !strings.EqualFold(exe, filepath.Join(root, "harness.exe")) {
		return false
	}
	for path := root; ; path = filepath.Dir(path) {
		p, err := syscall.UTF16PtrFromString(path)
		if err != nil {
			return false
		}
		attr, err := syscall.GetFileAttributes(p)
		if err != nil || attr&syscall.FILE_ATTRIBUTE_REPARSE_POINT != 0 {
			return false
		}
		if path == filepath.Dir(path) {
			break
		}
	}
	token, err := syscall.OpenCurrentProcessToken()
	if err != nil {
		return false
	}
	defer token.Close()
	var elevated, size uint32
	err = syscall.GetTokenInformation(token, syscall.TokenElevation, (*byte)(unsafe.Pointer(&elevated)), 4, &size)
	return err == nil && size == 4 && elevated == 0
}

func main() {
	root := os.Getenv("RELEASEDECK_E2E_ROOT")
	if len(os.Args) == 2 && isolated(root) {
		switch os.Args[1] {
		case "init":
			if pub, err := initKey(root); err == nil {
				fmt.Println(pub)
				return
			}
		case "run":
			var results report
			err := run(root, &results)
			if results.save(root) && err == nil {
				return
			}
			if len(results.Cases) > 0 {
				fmt.Fprintln(os.Stderr, "验收未通过", results.Cases[len(results.Cases)-1].Name)
			}
		}
	}
	os.Exit(1)
}
