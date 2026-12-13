package core

import (
	"archive/zip"
	"bufio"
	"bytes"
	"compress/flate"
	"encoding/binary"
	"hash/crc32"
	"io"
	"sort"
	"strings"
	"unicode/utf8"
)

const (
	deployZipSize    = 2 << 30
	deployZipEntries = 20000
	// Includes 20,000 StaticSite entries with 4096-byte names. Extra fields
	// and comments are consumed in bounded chunks, never retained per entry.
	deployZipDirectoryLimit = 96 << 20
)

type deployZipEntry struct {
	name                 string
	flags, method        uint16
	crc                  uint32
	offset, packed, size int64
}

// inspectDeploymentZip validates the same Linux path tree as runner.unpack_zip.
// Use a checked, stable handle. Never create files, resolve paths on this host,
// or allocate from a claimed expanded size. A rejected archive has no budget.
func inspectDeploymentZip(r io.ReaderAt, size int64) (expanded int64, files int, problem string) {
	if size > deployZipSize {
		return 0, 0, "limit"
	}
	if r == nil || size < 22 {
		return 0, 0, "format"
	}
	start, end, count, problem := deployZipDirectory(r, size)
	if problem != "" {
		return 0, 0, problem
	}
	scratch := make([]byte, 64<<10)
	central := bufio.NewReaderSize(io.NewSectionReader(r, start, end-start), len(scratch))
	entries := make([]deployZipEntry, count)
	nodes := make(map[string]bool, count) // true = file, false = explicit directory
	for i := range entries {
		e := &entries[i]
		if problem := e.readCentral(central, scratch); problem != "" {
			return 0, 0, problem
		}
		if e.size > deployZipSize-expanded {
			return 0, 0, "limit"
		}
		expanded += e.size
		path := strings.TrimSuffix(e.name, "/")
		file := path == e.name
		if wasFile, exists := nodes[path]; exists && (wasFile || file) {
			return 0, 0, "conflict"
		}
		nodes[path] = file
		if file {
			files++
		}
	}
	if _, err := central.ReadByte(); err != io.EOF || files == 0 {
		return 0, 0, "format"
	}
	// Check implicit parents in either order without retaining up to 64
	// additional strings per entry. Repeated mkdir(exist_ok=True) is legal.
	for path := range nodes {
		for i := range path {
			if path[i] == '/' && nodes[path[:i]] {
				return 0, 0, "conflict"
			}
		}
	}

	// Local headers, exact data ranges and descriptors must not alias.
	sort.Slice(entries, func(i, j int) bool { return entries[i].offset < entries[j].offset })
	if entries[0].offset != 0 {
		return 0, 0, "format"
	}
	for i := range entries {
		next := start
		if i+1 < len(entries) {
			next = entries[i+1].offset
		}
		if next > start {
			return 0, 0, "format"
		}
		if problem := entries[i].checkLocal(r, next, scratch); problem != "" {
			return 0, 0, problem
		}
	}
	if problem := verifyDeployZipData(r, entries, scratch); problem != "" {
		return 0, 0, problem
	}
	return expanded, files, ""
}

func deployZipRead(r io.ReaderAt, pos int64, buf []byte) bool {
	// The maximum EOCD + comment is 21 bytes larger than one I/O block.
	for len(buf) > 0 {
		want := min(len(buf), 64<<10)
		n, err := r.ReadAt(buf[:want], pos)
		if n != want || err != nil && err != io.EOF {
			return false
		}
		buf = buf[n:]
		pos += int64(n)
	}
	return true
}

// Parse a single-volume EOCD before walking any records. The Linux runner's
// Python zipfile also expects the fixed 56-byte ZIP64 record before its locator.
func deployZipDirectory(r io.ReaderAt, size int64) (int64, int64, int, string) {
	u16, u32, u64 := binary.LittleEndian.Uint16, binary.LittleEndian.Uint32, binary.LittleEndian.Uint64
	tail := make([]byte, min(size, 22+65535))
	if !deployZipRead(r, size-int64(len(tail)), tail) {
		return 0, 0, 0, "format"
	}
	at := bytes.LastIndex(tail, []byte("PK\x05\x06"))
	if at < 0 || at+22 > len(tail) || at+22+int(u16(tail[at+20:])) != len(tail) {
		return 0, 0, 0, "format"
	}
	e := tail[at:]
	if u16(e[4:]) != 0 || u16(e[6:]) != 0 || u16(e[8:]) != u16(e[10:]) {
		return 0, 0, 0, "unsupported"
	}
	count, length, start := uint64(u16(e[10:])), uint64(u32(e[12:])), uint64(u32(e[16:]))
	end := size - int64(len(e))
	var locator [20]byte
	if end >= 20 && !deployZipRead(r, end-20, locator[:]) {
		return 0, 0, 0, "format"
	}
	if u32(locator[:]) == 0x07064b50 {
		if u32(locator[4:]) != 0 || u32(locator[16:]) != 1 {
			return 0, 0, 0, "unsupported"
		}
		end -= 20 + 56
		var z [56]byte
		if end < 0 || u64(locator[8:]) != uint64(end) || !deployZipRead(r, end, z[:]) ||
			u32(z[:]) != 0x06064b50 || u64(z[4:]) != 44 {
			return 0, 0, 0, "format"
		}
		if u32(z[16:]) != 0 || u32(z[20:]) != 0 || u64(z[24:]) != u64(z[32:]) {
			return 0, 0, 0, "unsupported"
		}
		if count != 0xffff && count != u64(z[32:]) ||
			length != 0xffffffff && length != u64(z[40:]) ||
			start != 0xffffffff && start != u64(z[48:]) {
			return 0, 0, 0, "format"
		}
		count, length, start = u64(z[32:]), u64(z[40:]), u64(z[48:])
	}
	if count > deployZipEntries || length > deployZipDirectoryLimit {
		return 0, 0, 0, "limit"
	}
	if count == 0 || length < count*46 || start > uint64(end) || length != uint64(end)-start {
		return 0, 0, 0, "format"
	}
	return int64(start), end, int(count), ""
}

// ZIP64 extra values occur in field order only for sentinel-valued fields.
// Python zipfile can replace a name via the Info-ZIP Unicode path extra.
// Do not accept a second interpretation of a validated path.
func deployZipExtras(extra []byte, name string, values ...*uint64) string {
	u16 := binary.LittleEndian.Uint16
	seen, seenPath := false, false
	for len(extra) > 0 {
		if len(extra) < 4 {
			return "format"
		}
		tag, n := u16(extra), int(u16(extra[2:]))
		if n > len(extra)-4 {
			return "format"
		}
		buf := extra[4 : 4+n]
		extra = extra[4+n:]
		if tag == 0x7075 {
			if seenPath || len(buf) < 5 || buf[0] != 1 || string(buf[5:]) != name ||
				binary.LittleEndian.Uint32(buf[1:]) != crc32.ChecksumIEEE(buf[5:]) {
				return "path"
			}
			seenPath = true
		}
		if tag != 1 {
			continue
		}
		if seen {
			return "format"
		}
		seen = true
		for _, v := range values {
			if *v == 0xffffffff {
				if len(buf) < 8 {
					return "format"
				}
				*v = binary.LittleEndian.Uint64(buf)
				buf = buf[8:]
			}
		}
	}
	for _, v := range values {
		if !seen && *v == 0xffffffff {
			return "format"
		}
	}
	return ""
}

func (e *deployZipEntry) readCentral(in *bufio.Reader, buf []byte) string {
	u16, u32 := binary.LittleEndian.Uint16, binary.LittleEndian.Uint32
	var h [46]byte
	if _, err := io.ReadFull(in, h[:]); err != nil || u32(h[:]) != 0x02014b50 {
		return "format"
	}
	e.flags, e.method, e.crc = u16(h[8:]), u16(h[10:]), u32(h[16:])
	if h[6] > 63 || e.flags & ^uint16(0x080e) != 0 || u16(h[34:]) != 0 ||
		e.method != zip.Store && e.method != zip.Deflate {
		return "unsupported"
	}
	n, extra := int(u16(h[28:])), int(u16(h[30:]))
	if n == 0 || n > 4097 {
		return "path"
	}
	if _, err := io.ReadFull(in, buf[:n]); err != nil {
		return "format"
	}
	e.name = string(buf[:n])
	path := strings.TrimSuffix(e.name, "/")
	dir := path != e.name
	if len(path) > 4096 || !utf8.ValidString(path) || strings.Contains(path, "\\") {
		return "path"
	}
	// Unflagged non-ASCII names decode as CP437 on the deployment host.
	for _, c := range path {
		if c < 32 || c >= utf8.RuneSelf && e.flags&0x800 == 0 {
			return "path"
		}
	}
	if strings.Count(path, "/") >= 64 {
		return "limit"
	}
	for _, part := range strings.Split(path, "/") {
		if part == "" || part == "." || part == ".." || len(part) > 255 {
			return "path"
		}
	}
	kind := u32(h[38:]) >> 16 & 0170000
	if kind != 0 && (dir && kind != 0040000 || !dir && kind != 0100000) {
		return "link"
	}
	size, packed, offset := uint64(u32(h[24:])), uint64(u32(h[20:])), uint64(u32(h[42:]))
	if _, err := io.ReadFull(in, buf[:extra]); err != nil {
		return "format"
	}
	if problem := deployZipExtras(buf[:extra], e.name, &size, &packed, &offset); problem != "" {
		return problem
	}
	if _, err := in.Discard(int(u16(h[32:]))); err != nil {
		return "format"
	}
	if size > deployZipSize || packed > deployZipSize {
		return "limit"
	}
	if offset > deployZipSize || dir && size != 0 || e.method == zip.Store && size != packed {
		return "format"
	}
	e.size, e.packed, e.offset = int64(size), int64(packed), int64(offset)
	return ""
}

func (e *deployZipEntry) checkLocal(r io.ReaderAt, next int64, buf []byte) string {
	u16, u32, u64 := binary.LittleEndian.Uint16, binary.LittleEndian.Uint32, binary.LittleEndian.Uint64
	var h [30]byte
	if e.offset+30 > next || !deployZipRead(r, e.offset, h[:]) || u32(h[:]) != 0x04034b50 {
		return "format"
	}
	if u16(h[6:]) & ^uint16(0x080e) != 0 {
		return "unsupported"
	}
	n, extra := int(u16(h[26:])), int(u16(h[28:]))
	body := e.offset + 30 + int64(n+extra)
	end := body + e.packed
	if u16(h[6:]) != e.flags || u16(h[8:]) != e.method || n != len(e.name) ||
		end > next || !deployZipRead(r, e.offset+30, buf[:n]) || string(buf[:n]) != e.name {
		return "format"
	}
	size, packed := uint64(u32(h[22:])), uint64(u32(h[18:]))
	if !deployZipRead(r, body-int64(extra), buf[:extra]) {
		return "format"
	}
	if problem := deployZipExtras(buf[:extra], e.name, &size, &packed); problem != "" {
		return problem
	}
	descriptor := e.flags&8 != 0
	if (!descriptor || size != 0) && size != uint64(e.size) ||
		(!descriptor || packed != 0) && packed != uint64(e.packed) {
		return "format"
	}
	if crc := u32(h[14:]); (!descriptor || crc != 0) && crc != e.crc {
		return "crc"
	}
	e.offset = body
	if !descriptor {
		if end != next {
			return "format"
		}
		return ""
	}
	n = int(next - end)
	if n != 12 && n != 16 && n != 20 && n != 24 || !deployZipRead(r, end, buf[:n]) {
		return "format"
	}
	d := buf[:n]
	if n == 16 || n == 24 {
		if u32(d) != 0x08074b50 {
			return "format"
		}
		d = d[4:]
	}
	if u32(d) != e.crc {
		return "crc"
	}
	if len(d) == 12 {
		if int64(u32(d[4:])) != e.packed || int64(u32(d[8:])) != e.size {
			return "format"
		}
	} else if u64(d[4:]) != uint64(e.packed) || u64(d[12:]) != uint64(e.size) {
		return "format"
	}
	return ""
}

// archive/zip.File.Open can skip CRC checking for a zero CRC and skips
// directory payloads. Read bounded raw ranges instead, including empty files
// and deflated directories produced by the JDK.
func verifyDeployZipData(r io.ReaderAt, entries []deployZipEntry, buf []byte) string {
	stream := bufio.NewReaderSize(nil, len(buf))
	crc := crc32.NewIEEE()
	var decoder io.ReadCloser
	for _, e := range entries {
		src := io.NewSectionReader(r, e.offset, e.packed)
		stream.Reset(src)
		var data io.Reader = stream
		if e.method == zip.Deflate {
			if decoder == nil {
				decoder = flate.NewReader(stream)
			} else if decoder.(flate.Resetter).Reset(stream, nil) != nil {
				return "format"
			}
			data = decoder
		}
		crc.Reset()
		n, err := io.CopyBuffer(crc, io.LimitReader(data, e.size+1), buf)
		if e.method == zip.Deflate && decoder.Close() != nil {
			return "format"
		}
		pos, seekErr := src.Seek(0, io.SeekCurrent)
		if err != nil || n != e.size || seekErr != nil || pos != e.packed || stream.Buffered() != 0 {
			return "format"
		}
		if crc.Sum32() != e.crc {
			return "crc"
		}
	}
	return ""
}
