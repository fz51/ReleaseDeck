// Package releaseformat 定义安装助手与离线签名工具共用的签名字节规范。
package releaseformat

import (
	"fmt"
	"regexp"
	"strconv"
)

const (
	ArchiveName   = "ReleaseDeck-windows-x64.zip"
	SignatureName = ArchiveName + ".sig"
	// 与安装助手 prepare 的受限快照上限一致。
	MaxPackageBytes int64 = 128 << 20
)

var tagPattern = regexp.MustCompile(`^v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(?:-preview[.-]([1-9][0-9]{0,8}))?$`)

func ValidTag(tag string) bool { return tagPattern.MatchString(tag) }

// Payload 保留标签原文；preview.4 与 preview-4 的签名不可互换。
func Payload(tag string, size int64, digest [32]byte) []byte {
	return []byte(fmt.Sprintf("fz51/ReleaseDeck/windows-x64/v1\n%s\n%s\n%d\n%x\n", tag, ArchiveName, size, digest))
}

// ParseTag 使用与安装器相同的有界数字，稳定版排序在同版本预览版之后。
func ParseTag(tag string) ([4]int, bool) {
	var parts [4]int
	match := tagPattern.FindStringSubmatch(tag)
	if match == nil {
		return parts, false
	}
	for i, value := range match[1:] {
		if i == 3 && value == "" {
			parts[i] = 1000000000
			continue
		}
		parts[i], _ = strconv.Atoi(value)
	}
	return parts, true
}
