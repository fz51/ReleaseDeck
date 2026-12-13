package main

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"sort"
	"strings"
)

const (
	coreExecutable     = "ReleaseDeckCore.exe"
	zipMaxArchiveBytes = 512 << 20
	zipMaxFileBytes    = 256 << 20
	zipMaxTotalBytes   = 1 << 30
	zipMaxEntries      = 4096
	zipMaxPathBytes    = 200
	zipMaxDepth        = 16
	zipRatioFloor      = 4 << 20
	zipMaxRatio        = 200
)

var zipRequiredFiles = [...]string{
	"ReleaseDeck.exe",
	"ReleaseDeckUpdate.exe",
	coreExecutable,
	"flutter_windows.dll",
	"data/app.so",
	"data/icudtl.dat",
	"data/flutter_assets/AssetManifest.bin",
	"data/flutter_assets/FontManifest.json",
	"data/flutter_assets/assets/runner.py",
}

type zipTreeNode struct {
	name     string
	dir      bool
	explicit bool
}

type zipPlan struct {
	files []*zip.File
	dirs  []string
}

// 文件路径与 SHA-256 成对记录。目录路径以 / 结尾，空目录也必须一致。
// ZIP 条目顺序和文件系统遍历顺序可能不同，比较前按相对路径排序。
type treeManifest map[string][sha256.Size]byte

func (tree treeManifest) digest() [sha256.Size]byte {
	names := make([]string, 0, len(tree))
	for name := range tree {
		names = append(names, name)
	}
	sort.Strings(names)
	h := sha256.New()
	for _, name := range names {
		fmt.Fprintf(h, "%d:%s:%x\n", len(name), name, tree[name])
	}
	var result [sha256.Size]byte
	copy(result[:], h.Sum(nil))
	return result
}

// unpack 只写调用方创建的私有空目录；失败后调用方不得使用该目录切换安装。
// 不恢复 ZIP 的 ACL、时间、NTFS extra 或权限，避免将重解析属性带入安装树。
func unpack(src io.ReaderAt, size int64, dest string, expected treeManifest) (result error) {
	if src == nil || size <= 0 || size > zipMaxArchiveBytes {
		return errors.New("更新压缩包大小无效")
	}
	if err := zipPreflightDirectory(src, size); err != nil {
		return err
	}
	archive, err := zip.NewReader(src, size)
	if err != nil {
		return fmt.Errorf("无法读取更新压缩包: %w", err)
	}
	plan, err := planZIP(archive, size)
	if err != nil {
		return err
	}
	absolute, err := filepath.Abs(dest)
	if err != nil {
		return fmt.Errorf("更新临时目录无效: %w", err)
	}
	// 目的路径的已有部分也不能经过链接。os.Root 继续防止检查后的逃逸竞态。
	for path := absolute; ; path = filepath.Dir(path) {
		info, err := os.Lstat(path)
		if err != nil || !zipPlainDirectory(info) {
			return errors.New("更新临时目录不能经过链接或特殊目录")
		}
		if filepath.Dir(path) == path {
			break
		}
	}
	before, err := os.Lstat(absolute)
	if err != nil {
		return err
	}
	root, err := os.OpenRoot(absolute)
	if err != nil {
		return fmt.Errorf("无法打开更新临时目录: %w", err)
	}
	defer root.Close()
	opened, err := root.Stat(".")
	if err != nil || !os.SameFile(before, opened) {
		return errors.New("更新临时目录在打开时发生变化")
	}
	dir, err := root.Open(".")
	if err != nil {
		return err
	}
	entries, readErr := dir.Readdirnames(1)
	closeErr := dir.Close()
	if len(entries) != 0 || (readErr != nil && !errors.Is(readErr, io.EOF)) || closeErr != nil {
		return errors.New("更新临时目录必须为空且可读")
	}
	created := make([]string, 0, len(plan.dirs)+len(plan.files))
	defer func() {
		if result == nil {
			return
		}
		// 只删除本次排他创建的名字，绝不递归删除调用方或其他进程的文件。
		for i := len(created) - 1; i >= 0; i-- {
			if err := root.Remove(created[i]); err != nil && !errors.Is(err, os.ErrNotExist) {
				result = errors.Join(result, fmt.Errorf("清理未完成的解包文件失败: %w", err))
			}
		}
	}()
	for _, name := range plan.dirs {
		local := filepath.FromSlash(name)
		if err := zipCheckParents(root, local); err != nil {
			return err
		}
		if err := root.Mkdir(local, 0o700); err != nil {
			return fmt.Errorf("无法排他创建更新目录: %w", err)
		}
		created = append(created, local)
		expected[name+"/"] = [sha256.Size]byte{}
	}
	buffer := make([]byte, 64<<10)
	for _, entry := range plan.files {
		local := filepath.FromSlash(entry.Name)
		if err := zipCheckParents(root, local); err != nil {
			return err
		}
		// O_EXCL 阻止覆盖已有文件或链接；Root 将所有文件操作约束在打开的目录内。
		out, err := root.OpenFile(local, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
		if err != nil {
			return fmt.Errorf("无法排他创建更新文件: %w", err)
		}
		created = append(created, local)
		// 以验签快照的解压流建立基准，不能把写完后才读回的暂存文件当成原文。
		hash := sha256.New()
		if err := zipCopyFile(out, entry, buffer, hash); err != nil {
			return err
		}
		expected[entry.Name] = [sha256.Size]byte(hash.Sum(nil))
	}
	return nil
}

// 先用固定缓冲逐条检查目录，防止 zip.NewReader 在条目限额生效前分配海量内存。
// 当前安装包小于 512 MiB，既不需要 ZIP64，也不接受多卷或中央目录扩展记录。
func zipPreflightDirectory(src io.ReaderAt, size int64) error {
	// 当前发布 ZIP 没有归档注释。只认最后22字节，避免与标准库选择EOCD的规则不同。
	if size < 22 {
		return errors.New("更新压缩包结尾不完整")
	}
	var tail [22]byte
	if _, err := io.ReadFull(io.NewSectionReader(src, size-22, 22), tail[:]); err != nil {
		return errors.New("更新压缩包结尾不完整")
	}
	if !bytes.Equal(tail[:4], []byte{'P', 'K', 5, 6}) || binary.LittleEndian.Uint16(tail[20:]) != 0 {
		return errors.New("更新压缩包含不支持的归档注释或尾随内容")
	}
	eocd := tail[:]
	count := int(binary.LittleEndian.Uint16(eocd[10:]))
	directorySize := int64(binary.LittleEndian.Uint32(eocd[12:]))
	directoryOffset := int64(binary.LittleEndian.Uint32(eocd[16:]))
	endOffset := size - 22
	if binary.LittleEndian.Uint16(eocd[4:]) != 0 || binary.LittleEndian.Uint16(eocd[6:]) != 0 ||
		int(binary.LittleEndian.Uint16(eocd[8:])) != count || count == 0 || count > zipMaxEntries ||
		directorySize == 0xffffffff || directoryOffset == 0xffffffff ||
		directoryOffset+directorySize != endOffset {
		return errors.New("更新压缩包目录数量、边界或分卷格式无效")
	}
	reader := io.NewSectionReader(src, directoryOffset, directorySize)
	var header [46]byte
	var consumed int64
	var actual int
	for consumed < directorySize {
		if actual >= zipMaxEntries || directorySize-consumed < int64(len(header)) {
			return errors.New("更新压缩包目录过大或不完整")
		}
		if _, err := io.ReadFull(reader, header[:]); err != nil || !bytes.Equal(header[:4], []byte{'P', 'K', 1, 2}) {
			return errors.New("更新压缩包中央目录无效")
		}
		name := int64(binary.LittleEndian.Uint16(header[28:]))
		extra := int64(binary.LittleEndian.Uint16(header[30:]))
		comment := int64(binary.LittleEndian.Uint16(header[32:]))
		if name == 0 || name > zipMaxPathBytes+1 || extra > 4096 || comment > 1024 ||
			binary.LittleEndian.Uint16(header[34:]) != 0 ||
			binary.LittleEndian.Uint32(header[20:]) == 0xffffffff ||
			binary.LittleEndian.Uint32(header[24:]) == 0xffffffff ||
			binary.LittleEndian.Uint32(header[42:]) == 0xffffffff {
			return errors.New("更新压缩包目录元数据或 ZIP64 格式不支持")
		}
		consumed += int64(len(header)) + name + extra + comment
		if consumed > directorySize {
			return errors.New("更新压缩包目录长度无效")
		}
		if _, err := reader.Seek(name+extra+comment, io.SeekCurrent); err != nil {
			return err
		}
		actual++
	}
	if actual != count {
		return errors.New("更新压缩包目录条目数量不一致")
	}
	return nil
}

// Windows 的去重等重解析标签可能没有 ModeSymlink，仍须检查底层属性位。
// FileInfo.Sys 在 Windows 返回带 FileAttributes 的结构，反射让本文件也可在 Linux 回归。
func zipPlainDirectory(info os.FileInfo) bool {
	return plainEntry(info, os.ModeDir)
}

func plainEntry(info os.FileInfo, kind os.FileMode) bool {
	if info == nil || info.Mode().Type() != kind {
		return false
	}
	value := reflect.ValueOf(info.Sys())
	if value.Kind() == reflect.Pointer && !value.IsNil() {
		value = value.Elem()
	}
	if value.Kind() == reflect.Struct {
		attributes := value.FieldByName("FileAttributes")
		if attributes.IsValid() {
			if attributes.Kind() != reflect.Uint32 && attributes.Kind() != reflect.Uint {
				return false
			}
			return attributes.Uint()&0x400 == 0
		}
	}
	return true
}

func zipCheckParents(root *os.Root, name string) error {
	for parent := filepath.Dir(name); parent != "."; parent = filepath.Dir(parent) {
		info, err := root.Lstat(parent)
		if err != nil || !zipPlainDirectory(info) {
			return errors.New("更新目录出现链接或特殊文件，已停止解包")
		}
	}
	return nil
}

func zipCopyFile(out *os.File, entry *zip.File, buffer []byte, hash io.Writer) (result error) {
	defer func() { result = errors.Join(result, out.Close()) }()
	stream, err := entry.Open()
	if err != nil {
		return fmt.Errorf("无法读取更新文件: %w", err)
	}
	defer stream.Close()
	// 多读一字节检测伪造长度；读到 EOF 才能完成 archive/zip 的 CRC 校验。
	digest := crc32.NewIEEE()
	written, err := io.CopyBuffer(io.MultiWriter(out, digest, hash), io.LimitReader(stream, int64(entry.UncompressedSize64)+1), buffer)
	// 标准库对部分声明 CRC=0 的旧式 ZIP 不比较 CRC，此处始终独立核验。
	if err != nil || written != int64(entry.UncompressedSize64) || digest.Sum32() != entry.CRC32 {
		return errors.New("更新文件长度或 CRC 校验失败")
	}
	if err := out.Sync(); err != nil {
		return fmt.Errorf("无法持久化更新文件: %w", err)
	}
	return nil
}

func planZIP(archive *zip.Reader, size int64) (*zipPlan, error) {
	if len(archive.File) == 0 || len(archive.File) > zipMaxEntries {
		return nil, errors.New("更新压缩包条目数量无效")
	}
	plan := &zipPlan{}
	tree := make(map[string]zipTreeNode)
	found := make(map[string]bool)
	var total uint64
	for _, entry := range archive.File {
		mode := entry.Mode()
		isDir := mode.IsDir()
		if mode.Type() != 0 && mode.Type() != os.ModeDir ||
			mode&(os.ModeSetuid|os.ModeSetgid|os.ModeSticky|os.ModeAppend|os.ModeExclusive|os.ModeTemporary) != 0 ||
			entry.ExternalAttrs&0x400 != 0 {
			return nil, errors.New("更新压缩包含链接、重解析属性或特殊文件")
		}
		if isDir != strings.HasSuffix(entry.Name, "/") || entry.Flags&0x2041 != 0 ||
			entry.Method != zip.Store && entry.Method != zip.Deflate {
			return nil, errors.New("更新压缩包条目格式不支持")
		}
		name := strings.TrimSuffix(entry.Name, "/")
		if err := zipValidName(name); err != nil {
			return nil, err
		}
		if !zipAllowed(name, isDir) {
			return nil, errors.New("更新压缩包包含安装目录以外的文件")
		}
		parts := strings.Split(name, "/")
		for i := range parts {
			path := strings.Join(parts[:i+1], "/")
			directory := i < len(parts)-1 || isDir
			explicit := i == len(parts)-1
			key := strings.ToLower(path)
			if old, ok := tree[key]; ok {
				if old.name != path || old.dir != directory || explicit && old.explicit {
					return nil, errors.New("更新压缩包存在重名、大小写别名或文件目录冲突")
				}
				old.explicit = old.explicit || explicit
				tree[key] = old
			} else {
				tree[key] = zipTreeNode{path, directory, explicit}
			}
		}
		if isDir {
			if entry.UncompressedSize64 != 0 || entry.CompressedSize64 != 0 || entry.CRC32 != 0 {
				return nil, errors.New("更新目录条目不能包含文件内容")
			}
			continue
		}
		length, packed := entry.UncompressedSize64, entry.CompressedSize64
		if length > zipMaxFileBytes || length > zipMaxTotalBytes-total || packed > uint64(size) ||
			length != 0 && packed == 0 || length > zipRatioFloor && length > packed*zipMaxRatio {
			return nil, errors.New("更新解压大小或压缩比超过限制")
		}
		total += length
		found[name] = length != 0
		plan.files = append(plan.files, entry)
	}
	for _, name := range zipRequiredFiles {
		if !found[name] {
			return nil, fmt.Errorf("更新压缩包缺少非空关键文件 %s", name)
		}
	}
	for _, node := range tree {
		if node.dir {
			plan.dirs = append(plan.dirs, node.name)
		}
	}
	sort.Slice(plan.dirs, func(i, j int) bool {
		a, b := plan.dirs[i], plan.dirs[j]
		if strings.Count(a, "/") != strings.Count(b, "/") {
			return strings.Count(a, "/") < strings.Count(b, "/")
		}
		return a < b
	})
	return plan, nil
}

func zipAllowed(name string, dir bool) bool {
	if name == "data" {
		return dir
	}
	if strings.HasPrefix(name, "data/") {
		return true
	}
	return !dir && (name == "ReleaseDeck.exe" || name == "ReleaseDeckUpdate.exe" || name == coreExecutable || name == "flutter_windows.dll")
}

func zipValidName(name string) error {
	parts := strings.Split(name, "/")
	if len(name) == 0 || len(name) > zipMaxPathBytes || len(parts) > zipMaxDepth {
		return errors.New("更新文件路径为空、过长或层级过深")
	}
	for _, part := range parts {
		if part == "" || part == "." || part == ".." || len(part) > 100 || strings.HasSuffix(part, ".") {
			return errors.New("更新文件路径段无效")
		}
		// 当前 Flutter 发布树只用 ASCII。禁止 Unicode 别名、ADS、短文件名和 Win32 规范化。
		for _, char := range part {
			if !(char >= 'a' && char <= 'z' || char >= 'A' && char <= 'Z' || char >= '0' && char <= '9' || char == '.' || char == '_' || char == '-') {
				return errors.New("更新文件路径含不支持的字符")
			}
		}
		stem := strings.ToUpper(strings.SplitN(part, ".", 2)[0])
		if stem == "CON" || stem == "PRN" || stem == "AUX" || stem == "NUL" ||
			len(stem) == 4 && (strings.HasPrefix(stem, "COM") || strings.HasPrefix(stem, "LPT")) && stem[3] >= '1' && stem[3] <= '9' {
			return errors.New("更新文件路径包含 Windows 保留设备名")
		}
	}
	return nil
}
