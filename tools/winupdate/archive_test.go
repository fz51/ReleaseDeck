package main

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

type archiveTestEntry struct {
	name   string
	data   []byte
	mode   os.FileMode
	attrs  uint32
	method uint16
}

func archiveFixture(t *testing.T, extras ...archiveTestEntry) []byte {
	t.Helper()
	entries := make([]archiveTestEntry, 0, len(zipRequiredFiles)+len(extras))
	for _, name := range zipRequiredFiles {
		entries = append(entries, archiveTestEntry{name: name, data: []byte("payload:" + name)})
	}
	return archiveEntries(t, append(entries, extras...))
}

func archiveEntries(t *testing.T, entries []archiveTestEntry) []byte {
	t.Helper()
	var data bytes.Buffer
	writer := zip.NewWriter(&data)
	for _, entry := range entries {
		header := &zip.FileHeader{Name: entry.name, Method: entry.method}
		if entry.mode != 0 {
			header.SetMode(entry.mode)
		}
		header.ExternalAttrs |= entry.attrs
		file, err := writer.CreateHeader(header)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := file.Write(entry.data); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	return data.Bytes()
}

func rejectArchive(t *testing.T, data []byte) {
	t.Helper()
	dest := t.TempDir()
	if err := unpack(bytes.NewReader(data), int64(len(data)), dest, make(treeManifest)); err == nil {
		t.Fatal("accepted unsafe archive")
	}
	entries, err := os.ReadDir(dest)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Fatalf("left partial extraction: %v", entries)
	}
}

func TestUnpackCurrentWindowsLayout(t *testing.T) {
	data := archiveFixture(t,
		archiveTestEntry{name: "data/", mode: os.ModeDir | 0o755},
		archiveTestEntry{name: "data/flutter_assets/fonts/MaterialIcons-Regular.otf", data: []byte("font")},
		archiveTestEntry{name: "data/flutter_assets/shaders/ink_sparkle.frag", data: []byte("shader"), method: zip.Deflate})
	dest := t.TempDir()
	if err := unpack(bytes.NewReader(data), int64(len(data)), dest, make(treeManifest)); err != nil {
		t.Fatal(err)
	}
	for _, name := range zipRequiredFiles {
		content, err := os.ReadFile(filepath.Join(dest, filepath.FromSlash(name)))
		if err != nil || string(content) != "payload:"+name {
			t.Fatalf("bad extracted %s: %q %v", name, content, err)
		}
	}
}

func TestUnpackRejectsWindowsNames(t *testing.T) {
	for _, name := range []string{
		"../outside", "/outside", "C:/outside", "C:outside", `\\server\share\file`,
		`data\outside`, "data//outside", "data/./outside", "data/../outside", "data/end.",
		"data/end ", "data/a b", "data/file:stream", "data/a~1", "data/\x00bad", "data/\x1fbad",
		"data/NUL", "data/nul.txt", "data/CON", "data/PRN.zip", "data/aux", "data/COM1.txt",
		"data/com9", "data/LPT1", "data/LPT9.txt", "data/COM¹", "data/LPT².txt",
		"data/CONIN$", "data/CONOUT$", "data/中文", "data/a?b", "data/a*b", "data/a|b",
		"data/a<b", "data/a>b", "data/a\"b", "data/" + strings.Repeat("x", 101),
		"data/" + strings.Repeat("a/", zipMaxDepth) + "x",
	} {
		t.Run(name, func(t *testing.T) {
			rejectArchive(t, archiveFixture(t, archiveTestEntry{name: name, data: []byte("unsafe")}))
		})
	}
}

func TestUnpackRejectsAliasesAndTreeConflicts(t *testing.T) {
	cases := [][]archiveTestEntry{
		{{name: "ReleaseDeck.exe", data: []byte("duplicate")}},
		{{name: "data/icudtl.dat", data: []byte("duplicate")}},
		{{name: "data/A/x", data: []byte("a")}, {name: "data/a/y", data: []byte("b")}},
		{{name: "data/file", data: []byte("a")}, {name: "data/file/child", data: []byte("b")}},
		{{name: "data/file/child", data: []byte("a")}, {name: "data/file", data: []byte("b")}},
		{{name: "data/x/", mode: os.ModeDir | 0o755}, {name: "data/x/", mode: os.ModeDir | 0o755}},
		{{name: "DATA/other", data: []byte("alias")}},
		{{name: "releasedeck.exe", data: []byte("alias")}},
		{{name: "unexpected.dll", data: []byte("dll")}},
		{{name: "other/file", data: []byte("file")}},
		{{name: "ReleaseDeck.exe/", mode: os.ModeDir | 0o755}},
	}
	for i, entries := range cases {
		t.Run(fmt.Sprint(i), func(t *testing.T) { rejectArchive(t, archiveFixture(t, entries...)) })
	}
}

func TestUnpackRejectsLinksSpecialModesAndReparseAttributes(t *testing.T) {
	for _, mode := range []os.FileMode{os.ModeSymlink | 0o777, os.ModeNamedPipe | 0o600, os.ModeSocket | 0o600, os.ModeDevice | 0o600, os.ModeSetuid | 0o755, os.ModeSetgid | 0o755, os.ModeSticky | 0o755} {
		t.Run(mode.String(), func(t *testing.T) {
			rejectArchive(t, archiveFixture(t, archiveTestEntry{name: "data/link", data: []byte("target"), mode: mode}))
		})
	}
	rejectArchive(t, archiveFixture(t, archiveTestEntry{name: "data/reparse", data: []byte("target"), attrs: 0x400}))
}

func TestUnpackRequiresAllNonemptyKeyFiles(t *testing.T) {
	for _, missing := range zipRequiredFiles {
		t.Run(missing, func(t *testing.T) {
			var entries []archiveTestEntry
			for _, name := range zipRequiredFiles {
				if name != missing {
					entries = append(entries, archiveTestEntry{name: name, data: []byte("x")})
				}
			}
			rejectArchive(t, archiveEntries(t, entries))
			entries = append(entries, archiveTestEntry{name: missing})
			rejectArchive(t, archiveEntries(t, entries))
		})
	}
}

func TestUnpackRejectsCorruptCRCAndLyingSizes(t *testing.T) {
	good := archiveFixture(t)
	badCRC := bytes.Clone(good)
	offset := bytes.Index(badCRC, []byte("payload:ReleaseDeck.exe"))
	if offset < 0 {
		t.Fatal("fixture payload missing")
	}
	badCRC[offset] ^= 0x20
	rejectArchive(t, badCRC)
	for _, size := range []uint32{1, zipMaxFileBytes + 1} {
		bad := bytes.Clone(good)
		central := bytes.Index(bad, []byte{'P', 'K', 1, 2})
		binary.LittleEndian.PutUint32(bad[central+24:], size)
		rejectArchive(t, bad)
	}
	rejectArchive(t, good[:len(good)-12])
	rejectArchive(t, []byte("not zip"))
}

func TestUnpackRejectsBombsAndTooManyEntries(t *testing.T) {
	rejectArchive(t, archiveFixture(t, archiveTestEntry{name: "data/bomb", data: make([]byte, zipRatioFloor+1), method: zip.Deflate}))
	entries := make([]archiveTestEntry, zipMaxEntries+1)
	for i := range entries {
		entries[i] = archiveTestEntry{name: fmt.Sprintf("data/f%04d", i), data: []byte("x")}
	}
	rejectArchive(t, archiveEntries(t, entries))
	data := archiveFixture(t)
	if err := unpack(bytes.NewReader(data), zipMaxArchiveBytes+1, t.TempDir(), make(treeManifest)); err == nil {
		t.Fatal("accepted oversized input")
	}
	if err := unpack(nil, 1, t.TempDir(), make(treeManifest)); err == nil {
		t.Fatal("accepted nil input")
	}
}

func TestUnpackRefusesExistingAndLinkedDestinations(t *testing.T) {
	data := archiveFixture(t)
	dest := t.TempDir()
	marker := filepath.Join(dest, "existing")
	if err := os.WriteFile(marker, []byte("keep"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := unpack(bytes.NewReader(data), int64(len(data)), dest, make(treeManifest)); err == nil {
		t.Fatal("accepted nonempty destination")
	}
	content, err := os.ReadFile(marker)
	if err != nil || string(content) != "keep" {
		t.Fatal("changed existing data")
	}
	t.Run("symlink", func(t *testing.T) {
		parent := t.TempDir()
		outside := t.TempDir()
		link := filepath.Join(parent, "link")
		if err := os.Symlink(outside, link); err != nil {
			t.Skipf("symlink privilege unavailable: %v", err)
		}
		if err := unpack(bytes.NewReader(data), int64(len(data)), link, make(treeManifest)); err == nil {
			t.Fatal("accepted linked destination")
		}
		child := filepath.Join(outside, "child")
		if err := os.Mkdir(child, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := unpack(bytes.NewReader(data), int64(len(data)), filepath.Join(link, "child"), make(treeManifest)); err == nil {
			t.Fatal("accepted linked parent")
		}
		if entries, err := os.ReadDir(child); err != nil || len(entries) != 0 {
			t.Fatal("wrote through linked parent")
		}
	})
}

func TestUnpackRejectsCentralDirectoryBombAndUnsupportedFormats(t *testing.T) {
	good := archiveFixture(t)
	end := bytes.LastIndex(good, []byte{'P', 'K', 5, 6})
	central := bytes.Index(good, []byte{'P', 'K', 1, 2})
	for _, mutate := range []func([]byte){
		func(b []byte) {
			binary.LittleEndian.PutUint16(b[end+8:], 1)
			binary.LittleEndian.PutUint16(b[end+10:], 1)
		},
		func(b []byte) {
			binary.LittleEndian.PutUint16(b[end+8:], 65535)
			binary.LittleEndian.PutUint16(b[end+10:], 65535)
		},
		func(b []byte) { binary.LittleEndian.PutUint16(b[end+4:], 1) },
		func(b []byte) { binary.LittleEndian.PutUint32(b[central+24:], 0xffffffff) },
		func(b []byte) { binary.LittleEndian.PutUint16(b[central+30:], 65535) },
		func(b []byte) { binary.LittleEndian.PutUint16(b[central+32:], 65535) },
		func(b []byte) { binary.LittleEndian.PutUint16(b[central+8:], 1) },
		func(b []byte) { binary.LittleEndian.PutUint16(b[central+10:], 99) },
	} {
		bad := bytes.Clone(good)
		mutate(bad)
		rejectArchive(t, bad)
	}
}

func TestUnpackAlwaysVerifiesCRCIncludingZeroHeader(t *testing.T) {
	var buffer bytes.Buffer
	writer := zip.NewWriter(&buffer)
	for i, name := range zipRequiredFiles {
		payload := []byte("raw:" + name)
		checksum := crc32.ChecksumIEEE(payload)
		if i == 0 {
			checksum = 0
		}
		header := &zip.FileHeader{Name: name, Method: zip.Store, CRC32: checksum,
			CompressedSize64: uint64(len(payload)), UncompressedSize64: uint64(len(payload))}
		out, err := writer.CreateRaw(header)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := out.Write(payload); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	rejectArchive(t, buffer.Bytes())
	// 空的非关键素材有合法零 CRC，不应把 CRC=0 一概当成非法。
	valid := archiveFixture(t, archiveTestEntry{name: "data/empty"})
	if err := unpack(bytes.NewReader(valid), int64(len(valid)), t.TempDir(), make(treeManifest)); err != nil {
		t.Fatal(err)
	}
}

func TestZIPPreflightRejectsArchiveCommentAndAlternateEOCD(t *testing.T) {
	good := archiveFixture(t)
	end := len(good) - 22
	comment := []byte("ordinary archive comment")
	withComment := append(bytes.Clone(good), comment...)
	binary.LittleEndian.PutUint16(withComment[end+20:], uint16(len(comment)))
	if err := zipPreflightDirectory(bytes.NewReader(withComment), int64(len(withComment))); err == nil {
		t.Fatal("accepted unsupported archive comment")
	}
	// 标准库会优先选择注释里这个更靠后的EOCD；预检不能跳过它去检查前面的目录。
	fake := make([]byte, 26)
	copy(fake, []byte{'P', 'K', 5, 6})
	binary.LittleEndian.PutUint16(fake[8:], zipMaxEntries+1)
	binary.LittleEndian.PutUint16(fake[10:], zipMaxEntries+1)
	bad := append(bytes.Clone(good), fake...)
	binary.LittleEndian.PutUint16(bad[end+20:], uint16(len(fake)))
	if err := zipPreflightDirectory(bytes.NewReader(bad), int64(len(bad))); err == nil {
		t.Fatal("accepted alternate EOCD before parser")
	}
}

type archiveReparseInfo struct{ os.FileInfo }

func (archiveReparseInfo) Sys() any { return &struct{ FileAttributes uint32 }{0x410} }
func TestZIPDirectoryRejectsWindowsReparseAttributes(t *testing.T) {
	info, err := os.Stat(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if !zipPlainDirectory(info) {
		t.Fatal("rejected ordinary directory")
	}
	if zipPlainDirectory(archiveReparseInfo{info}) {
		t.Fatal("accepted directory with reparse attributes")
	}
	file, err := os.Stat("archive_test.go")
	if err != nil || !plainEntry(file, 0) || plainEntry(archiveReparseInfo{file}, 0) {
		t.Fatal("failed to distinguish ordinary and reparse files")
	}
}
