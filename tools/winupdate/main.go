// ReleaseDeckUpdate 从应用私有临时副本运行，整个进程不需要管理员权限。
package main

import (
	"bufio"
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"time"
)

// 仅允许发布者在代码审查后固定正式公钥。永不从安装包、配置、命令行或网络导入。
// 空值明确关闭自动安装，测试密钥只存在于 *_test.go 的测试进程内。
const publisherKey = ""

var currentTag string // 由构建时 -X main.currentTag 注入

type request struct {
	ParentPID                              uint32
	Executable, Package, Target, Signature string
}

func pinnedKey() ed25519.PublicKey {
	raw, err := base64.StdEncoding.Strict().DecodeString(publisherKey)
	if err != nil || len(raw) != ed25519.PublicKeySize || bytes.Equal(raw, make([]byte, 32)) {
		return nil
	}
	return ed25519.PublicKey(raw)
}

var releaseTagRE = regexp.MustCompile(`^v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(?:-preview[.-]([1-9][0-9]{0,8}))?$`)

func parseTag(tag string) ([4]int, bool) {
	var parts [4]int
	match := releaseTagRE.FindStringSubmatch(tag)
	if match == nil {
		return parts, false
	}
	for i, s := range match[1:] {
		if i == 3 && s == "" {
			parts[i] = 1000000000
			continue
		}
		parts[i], _ = strconv.Atoi(s)
	}
	return parts, true
}
func newer(target, current string) bool {
	a, ok := parseTag(target)
	if !ok {
		return false
	}
	b, ok := parseTag(current)
	if !ok {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return a[i] > b[i]
		}
	}
	return false
}

// 签名同时绑定项目、平台、目标版本、文件名、字节数及字节摘要。预览序号的两种写法等价比较，签名仍按发行原文核验。
func signingPayload(tag string, size int64, digest [32]byte) []byte {
	return []byte(fmt.Sprintf("fz51/ReleaseDeck/windows-x64/v1\n%s\nReleaseDeck-windows-x64.zip\n%d\n%x\n", tag, size, digest))
}

func sameHelper(exe string) bool {
	self, err := os.Executable()
	if err != nil {
		return false
	}
	actual, err := fileDigest(self)
	if err != nil {
		return false
	}
	installed, err := fileDigest(filepath.Join(filepath.Dir(exe), "ReleaseDeckUpdate.exe"))
	return err == nil && actual == installed
}

// Dart 只有收到 ARMED 才退出。确认前管道中断、超时或父进程未退出都保持旧目录。
func serve(in io.Reader, out io.Writer, key ed25519.PublicKey, current string) string {
	scanner := bufio.NewScanner(io.LimitReader(in, 32768))
	if !scanner.Scan() {
		return "REQUEST"
	}
	var req request
	dec := json.NewDecoder(bytes.NewReader(scanner.Bytes()))
	dec.DisallowUnknownFields()
	if dec.Decode(&req) != nil || dec.Decode(new(any)) != io.EOF || req.ParentPID == 0 {
		return "REQUEST"
	}
	if ensureUser() != nil {
		return "PRIVILEGE"
	}
	wait, release, err := watchParent(req.ParentPID, req.Executable)
	if err != nil {
		return "PARENT"
	}
	defer release()
	if !sameHelper(req.Executable) {
		return "HELPER"
	}
	tx, err := prepare(req, current, key)
	if err != nil {
		if errors.Is(err, errSignature) {
			return "SIGNATURE"
		}
		if errors.Is(err, errVersion) {
			return "VERSION"
		}
		return "PREPARE"
	}
	defer tx.cleanup()
	if _, err := fmt.Fprintln(out, "READY"); err != nil {
		return "PIPE"
	}
	commit := make(chan bool, 1)
	go func() { commit <- scanner.Scan() && scanner.Text() == "COMMIT" }()
	select {
	case ok := <-commit:
		if !ok {
			return "CANCELLED"
		}
	case <-time.After(30 * time.Second):
		return "CANCELLED"
	}
	if _, err := fmt.Fprintln(out, "ARMED"); err != nil {
		return "PIPE"
	}
	if wait(45*time.Second) != nil {
		return "PARENT"
	}
	if tx.apply(launchChecked, restartOld) != nil {
		return "FAILED"
	}
	return "COMPLETE"
}

func main() {
	key := pinnedKey()
	_, valid := parseTag(currentTag)
	if len(key) == 0 || !valid {
		fmt.Println("DISABLED")
		return
	}
	if len(os.Args) == 2 && os.Args[1] == "--status" {
		fmt.Println("CONFIGURED " + currentTag)
		return
	}
	if len(os.Args) != 2 || os.Args[1] != "--apply" {
		fmt.Println("REQUEST")
		return
	}
	// 管道可能在旧客户端退出后关闭。仅回传固定状态，不打印路径、签名或原始错误。
	result := serve(os.Stdin, os.Stdout, key, currentTag)
	if result != "COMPLETE" && result != "FAILED" {
		fmt.Println(result)
	}
	if result != "COMPLETE" {
		os.Exit(1)
	}
}
