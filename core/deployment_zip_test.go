package core

import (
	"archive/zip"
	"bytes"
	"encoding/binary"
	"fmt"
	"hash/crc32"
	"io"
	"strings"
	"testing"
)

type deployTestItem struct {
	name, data string
	method     uint16
	mode       uint32
}

func deployTestArchive(t *testing.T, items ...deployTestItem) []byte {
	t.Helper()
	var b bytes.Buffer
	w := zip.NewWriter(&b)
	for _, item := range items {
		h := &zip.FileHeader{Name: item.name, Method: item.method, ExternalAttrs: item.mode << 16}
		file, err := w.CreateHeader(h)
		if err != nil {
			t.Fatal(err)
		}
		if _, err = io.WriteString(file, item.data); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func deployCheck(t *testing.T, data []byte, wantSize int64, wantFiles int, wantCode string) {
	t.Helper()
	size, files, code := inspectDeploymentZip(bytes.NewReader(data), int64(len(data)))
	if size != wantSize || files != wantFiles || code != wantCode {
		t.Fatalf("got (%d, %d, %q), want (%d, %d, %q)", size, files, code, wantSize, wantFiles, wantCode)
	}
}

func TestDeployZipTree(t *testing.T) {
	f := func(name string) deployTestItem { return deployTestItem{name: name} }
	for _, tc := range []struct {
		test  string
		items []deployTestItem
		files int
		code  string
	}{
		{"empty archive", nil, 0, "format"},
		{"directories only", []deployTestItem{f("assets/")}, 0, "format"},
		{"empty file", []deployTestItem{f("empty.txt")}, 1, ""},
		{"explicit parent after children", []deployTestItem{f("a/b"), f("a/"), f("a/"), f("a/c")}, 2, ""},
		{"Linux case sensitive", []deployTestItem{f("README"), f("readme"), f(".well-known/a")}, 3, ""},
		{"duplicate file", []deployTestItem{f("p"), f("p")}, 0, "conflict"},
		{"directory then file", []deployTestItem{f("p/"), f("p")}, 0, "conflict"},
		{"file then directory", []deployTestItem{f("p"), f("p/")}, 0, "conflict"},
		{"implicit parent", []deployTestItem{f("p/q/r"), f("p")}, 0, "conflict"},
		{"prior file parent", []deployTestItem{f("p/q"), f("p/q/r/")}, 0, "conflict"},
		{"depth 64", []deployTestItem{f(strings.Repeat("a/", 63) + "b")}, 1, ""},
		{"depth 65", []deployTestItem{f(strings.Repeat("a/", 64) + "b")}, 0, "limit"},
		{"name 255 bytes", []deployTestItem{f(strings.Repeat("中", 85))}, 1, ""},
		{"name 256 bytes", []deployTestItem{f(strings.Repeat("中", 85) + "a")}, 0, "path"},
		{"long path", []deployTestItem{f(strings.Repeat(strings.Repeat("x", 255)+"/", 16) + "a")}, 0, "path"},
		{"directory mode file", []deployTestItem{{name: "a", mode: 0040755}}, 0, "link"},
		{"file mode directory", []deployTestItem{f("ok"), {name: "a/", mode: 0100644}}, 0, "link"},
	} {
		t.Run(tc.test, func(t *testing.T) {
			deployCheck(t, deployTestArchive(t, tc.items...), 0, tc.files, tc.code)
		})
	}
	for _, name := range []string{"", ".", "..", "x/../t", "x/./t", "/name", "a//b", "a//", "x\\z", "x\x00z", "x\nz", "\xff"} {
		t.Run(fmt.Sprintf("path %q", name), func(t *testing.T) {
			deployCheck(t, deployTestArchive(t, f(name)), 0, 0, "path")
		})
	}
	for _, mode := range []uint32{0120777, 0010600, 0020600, 0060600, 0140600} {
		deployCheck(t, deployTestArchive(t, deployTestItem{name: "special", mode: mode}), 0, 0, "link")
	}
}

func TestDeployZipPayloads(t *testing.T) {
	const n = 3*65536 + 71
	data := deployTestArchive(t,
		deployTestItem{name: "assets/", mode: 0040755},
		deployTestItem{name: "assets/首页.html", data: strings.Repeat("a", n), mode: 0100644},
		deployTestItem{name: "app.jar", data: strings.Repeat("x", n), method: zip.Deflate},
		deployTestItem{name: "bin/start", data: "abc", method: zip.Deflate, mode: 0100755},
		deployTestItem{name: "blank", method: zip.Deflate})
	deployCheck(t, data, 2*n+3, 4, "")
	// EOCD comment at the maximum length and an additional empty file.
	empty := deployTestArchive(t, deployTestItem{name: "file"})
	binary.LittleEndian.PutUint16(empty[len(empty)-2:], 65535)
	deployCheck(t, append(empty, make([]byte, 65535)...), 0, 1, "")
}

// Small independent records model StaticSite (UTF-8, no descriptor),
// force_zip64 local fields and full ZIP64 archives, including the two
// optional data descriptor signature forms. The payload is always "abc".
func deployTestRecords(layout string, descriptor, signed bool) []byte {
	p16, p32, p64 := binary.LittleEndian.PutUint16, binary.LittleEndian.PutUint32, binary.LittleEndian.PutUint64
	const name = "首页.txt"
	const content = "abc"
	crc := crc32.ChecksumIEEE([]byte(content))
	flags := uint16(0x800)
	if descriptor {
		flags |= 8
	}
	wide := layout == "force" || layout == "zip64"
	h := make([]byte, 30)
	p32(h, 0x04034b50)
	p16(h[4:], 20)
	p16(h[6:], flags)
	p16(h[26:], uint16(len(name)))
	if !descriptor {
		p32(h[14:], crc)
		p32(h[18:], 3)
		p32(h[22:], 3)
	}
	var extra []byte
	if wide {
		p16(h[4:], 45)
		p32(h[18:], 0xffffffff)
		p32(h[22:], 0xffffffff)
		p16(h[28:], 20)
		extra = make([]byte, 20)
		p16(extra, 1)
		p16(extra[2:], 16)
		if !descriptor {
			p64(extra[4:], 3)
			p64(extra[12:], 3)
		}
	}
	b := append(h, name...)
	b = append(b, extra...)
	b = append(b, content...)
	if descriptor {
		if signed {
			b = append(b, "PK\x07\x08"...)
		}
		b = binary.LittleEndian.AppendUint32(b, crc)
		if wide {
			b = binary.LittleEndian.AppendUint64(b, 3)
			b = binary.LittleEndian.AppendUint64(b, 3)
		} else {
			b = binary.LittleEndian.AppendUint32(b, 3)
			b = binary.LittleEndian.AppendUint32(b, 3)
		}
	}
	start := len(b)
	c := make([]byte, 46)
	p32(c, 0x02014b50)
	p16(c[4:], 0x314)
	p16(c[6:], binary.LittleEndian.Uint16(h[4:]))
	p16(c[8:], flags)
	p32(c[16:], crc)
	p32(c[20:], 3)
	p32(c[24:], 3)
	p16(c[28:], uint16(len(name)))
	p32(c[38:], 0100644<<16)
	extra = nil
	if layout == "zip64" {
		p32(c[20:], 0xffffffff)
		p32(c[24:], 0xffffffff)
		p32(c[42:], 0xffffffff)
		p16(c[30:], 28)
		extra = make([]byte, 28)
		p16(extra, 1)
		p16(extra[2:], 24)
		p64(extra[4:], 3)
		p64(extra[12:], 3)
	}
	b = append(b, c...)
	b = append(b, name...)
	b = append(b, extra...)
	n := len(b) - start
	e := make([]byte, 22)
	p32(e, 0x06054b50)
	p16(e[8:], 1)
	p16(e[10:], 1)
	p32(e[12:], uint32(n))
	p32(e[16:], uint32(start))
	if layout == "zip64" || layout == "mixed" {
		z := make([]byte, 76)
		p32(z, 0x06064b50)
		p64(z[4:], 44)
		p16(z[12:], 45)
		p16(z[14:], 45)
		p64(z[24:], 1)
		p64(z[32:], 1)
		p64(z[40:], uint64(n))
		p64(z[48:], uint64(start))
		p32(z[56:], 0x07064b50)
		p64(z[64:], uint64(len(b)))
		p32(z[72:], 1)
		b = append(b, z...)
		if layout == "zip64" {
			for i := 8; i < 20; i++ {
				e[i] = 0xff
			}
		}
	}
	return append(b, e...)
}

func TestDeployZipLayouts(t *testing.T) {
	for _, layout := range []string{"site", "force", "zip64", "mixed"} {
		for _, flags := range [][2]bool{{false, false}, {true, false}, {true, true}} {
			t.Run(fmt.Sprintf("%s descriptor=%t signed=%t", layout, flags[0], flags[1]), func(t *testing.T) {
				deployCheck(t, deployTestRecords(layout, flags[0], flags[1]), 3, 1, "")
			})
		}
	}
}

func TestDeployZipRejectMalformed(t *testing.T) {
	raw := deployTestRecords("site", false, false)
	c := bytes.Index(raw, []byte("PK\x01\x02"))
	e := len(raw) - 22
	p16, p32 := binary.LittleEndian.PutUint16, binary.LittleEndian.PutUint32
	for _, tc := range []struct {
		name, code string
		mutate     func([]byte)
	}{
		{"bad payload", "crc", func(b []byte) { b[c-1] ^= 1 }},
		{"zero declared CRC", "crc", func(b []byte) { p32(b[14:], 0); p32(b[c+16:], 0) }},
		{"local CRC", "crc", func(b []byte) { b[14] ^= 1 }},
		{"encrypted", "unsupported", func(b []byte) { b[c+8] |= 1 }},
		{"local encrypted", "unsupported", func(b []byte) { b[6] |= 1 }},
		{"unsupported method", "unsupported", func(b []byte) { p16(b[c+10:], 99) }},
		{"unsupported reader version", "unsupported", func(b []byte) { b[c+6] = 64 }},
		{"special file with DOS creator", "link", func(b []byte) { p16(b[c+4:], 20); p32(b[c+38:], 0120777<<16) }},
		{"different local name", "format", func(b []byte) { b[30] ^= 1 }},
		{"unflagged non-ASCII", "path", func(b []byte) { b[7] = 0; b[c+9] = 0 }},
		{"directory overlaps payload", "format", func(b []byte) { p32(b[c+42:], uint32(c-1)) }},
		{"missing ZIP64 extra", "format", func(b []byte) { p32(b[c+24:], 0xffffffff) }},
		{"declared over limit", "limit", func(b []byte) { p32(b[c+24:], 1<<31+1) }},
		{"entry count limit", "limit", func(b []byte) { p16(b[e+8:], 20001); p16(b[e+10:], 20001) }},
		{"central resource limit", "limit", func(b []byte) { p32(b[e+12:], deployZipDirectoryLimit+1) }},
		{"spanned", "unsupported", func(b []byte) { p16(b[e+4:], 1) }},
		{"bad comment length", "format", func(b []byte) { p16(b[e+20:], 1) }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			b := bytes.Clone(raw)
			tc.mutate(b)
			deployCheck(t, b, 0, 0, tc.code)
		})
	}
	for i := 0; i < len(raw); i++ {
		deployCheck(t, raw[:i], 0, 0, "format")
	}
	for _, index := range []int{0, 4, 24} {
		b := deployTestRecords("zip64", true, true)
		z := len(b) - 98
		b[z+index] ^= 1
		code := "format"
		if index == 24 {
			code = "unsupported"
		}
		deployCheck(t, b, 0, 0, code)
	}
	// A valid prefix followed by a bad descriptor must never return a partial budget.
	for _, delta := range []int{0, 4, 8, 12} {
		b := deployTestArchive(t, deployTestItem{name: "ok", data: "a"}, deployTestItem{name: "bad", data: "x", method: zip.Deflate})
		cd := bytes.Index(b, []byte("PK\x01\x02"))
		b[cd-16+delta] ^= 1
		code := "format"
		if delta == 4 {
			code = "crc"
		}
		deployCheck(t, b, 0, 0, code)
	}
}

func TestDeployZipChecksRealDeflateOutput(t *testing.T) {
	for _, claim := range []uint32{0, 4, 65535, 65537} {
		b := deployTestArchive(t, deployTestItem{name: "z", method: zip.Deflate, data: strings.Repeat("a", 65536)})
		cd := bytes.Index(b, []byte("PK\x01\x02"))
		binary.LittleEndian.PutUint32(b[cd+24:], claim)
		binary.LittleEndian.PutUint32(b[cd-4:], claim)
		deployCheck(t, b, 0, 0, "format")
	}
	b := deployTestArchive(t, deployTestItem{name: "a", method: zip.Deflate}, deployTestItem{name: "b", method: zip.Deflate})
	cd := bytes.Index(b, []byte("PK\x01\x02"))
	binary.LittleEndian.PutUint32(b[cd+24:], 1<<31)
	binary.LittleEndian.PutUint32(b[cd+47+24:], 1)
	deployCheck(t, b, 0, 0, "limit")
}

func TestDeployZipDeflatedDirectory(t *testing.T) {
	// zip.Writer forces Store for trailing slashes. Mark an already deflated
	// zero-byte entry as a directory to reproduce the JDK jar layout.
	b := deployTestArchive(t, deployTestItem{name: "META-INF_", method: zip.Deflate},
		deployTestItem{name: "META-INF/MANIFEST.MF", data: "test", method: zip.Deflate})
	c := bytes.Index(b, []byte("PK\x01\x02"))
	b[30+8], b[c+46+8] = '/', '/'
	deployCheck(t, b, 4, 1, "")
	b[30+9] ^= 0xff
	deployCheck(t, b, 0, 0, "format")
}

func TestDeployZipUnicodeExtra(t *testing.T) {
	for _, alt := range []string{"site.txt", "../x.txt"} {
		var b bytes.Buffer
		w := zip.NewWriter(&b)
		extra := []byte{0x75, 0x70, 13, 0, 1}
		extra = binary.LittleEndian.AppendUint32(extra, crc32.ChecksumIEEE([]byte("site.txt")))
		extra = append(extra, alt...)
		if _, err := w.CreateHeader(&zip.FileHeader{Name: "site.txt", Extra: extra}); err != nil {
			t.Fatal(err)
		}
		if err := w.Close(); err != nil {
			t.Fatal(err)
		}
		if alt == "site.txt" {
			deployCheck(t, b.Bytes(), 0, 1, "")
		} else {
			deployCheck(t, b.Bytes(), 0, 0, "path")
		}
	}
}

type deployTestReader struct {
	*bytes.Reader
	max   int
	early bool
}

func (r *deployTestReader) ReadAt(p []byte, offset int64) (int, error) {
	r.max = max(r.max, len(p))
	if offset < 65536 {
		r.early = true
	}
	return r.Reader.ReadAt(p, offset)
}

func TestDeployZipDirectoryBeforePayload(t *testing.T) {
	for _, name := range []string{"ok", "../bad"} {
		b := deployTestArchive(t, deployTestItem{name: "first", data: strings.Repeat("a", 300000)},
			deployTestItem{name: name})
		r := &deployTestReader{Reader: bytes.NewReader(b)}
		n, count, code := inspectDeploymentZip(r, int64(len(b)))
		if r.max > 65536 {
			t.Fatalf("read request too large: %d", r.max)
		}
		if name == "ok" {
			if n != 300000 || count != 2 || code != "" || !r.early {
				t.Fatal("did not read and validate the full payload")
			}
		} else if n != 0 || count != 0 || code != "path" || r.early {
			t.Fatal("unsafe last entry must fail before the first local record is read")
		}
	}
}

func TestDeployZipBoundedInput(t *testing.T) {
	if n, files, code := inspectDeploymentZip(nil, deployZipSize+1); n != 0 || files != 0 || code != "limit" {
		t.Fatal("oversized source")
	}
	items := make([]deployTestItem, 20000)
	for i := range items {
		items[i].name = fmt.Sprintf("assets/%05d", i)
	}
	deployCheck(t, deployTestArchive(t, items...), 0, len(items), "")
}
