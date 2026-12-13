package core

import (
	"bytes"
	"encoding/binary"
	"io"
	"path"
	"sort"
	"strings"
	"unicode/utf8"
)

func validJarEntryName(name string, dir bool) bool {
	if name == "" || len(name) > 4096 || !utf8.ValidString(name) || strings.HasPrefix(name, "/") ||
		strings.ContainsAny(name, `\:*?"<>|`) {
		return false
	}
	for _, c := range name {
		if c < 0x20 || c >= 0x7f && c <= 0x9f || c >= 0x202a && c <= 0x202e || c >= 0x2066 && c <= 0x2069 {
			return false
		}
	}
	clean := name
	if dir {
		clean = strings.TrimSuffix(clean, "/")
	}
	if clean == "" || path.Clean(clean) != clean {
		return false
	}
	for _, part := range strings.Split(clean, "/") {
		if part == "" || part == "." || part == ".." || strings.TrimRight(part, " .") != part {
			return false
		}
	}
	return true
}

// Only extras emitted by the selected JDK jar tool are needed: JAR magic and
// extended timestamps. No link metadata, ZIP64 sizes, or opaque payloads.
func validJarExtra(extra []byte) bool {
	seen := map[uint16]bool{}
	for len(extra) > 0 {
		if len(extra) < 4 {
			return false
		}
		id := binary.LittleEndian.Uint16(extra)
		n := int(binary.LittleEndian.Uint16(extra[2:]))
		extra = extra[4:]
		if n > len(extra) || seen[id] {
			return false
		}
		seen[id] = true
		value := extra[:n]
		extra = extra[n:]
		switch id {
		case 0xcafe:
			if n != 0 {
				return false
			}
		case 0x5455:
			if n < 1 || value[0]&^byte(7) != 0 {
				return false
			}
			count := 0
			for bit := byte(1); bit <= 4; bit <<= 1 {
				if value[0]&bit != 0 {
					count++
				}
			}
			if n != 1+4*count {
				return false
			}
		default:
			return false
		}
	}
	return true
}

func jarAt(source io.ReaderAt, offset int64, size int) ([]byte, error) {
	data := make([]byte, size)
	if _, err := source.ReadAt(data, offset); err != nil {
		return nil, err
	}
	return data, nil
}

type jarRange struct{ start, end int64 }

// Bound the central directory before archive/zip allocates per-entry state.
// Locally produced simple JARs require neither ZIP64 nor archive comments.
func checkJarLayout(source io.ReaderAt, size int64) error {
	if size < 22 || size > jarSizeLimit {
		return errJarInvalid
	}
	e, err := jarAt(source, size-22, 22)
	if err != nil {
		return err
	}
	u16 := binary.LittleEndian.Uint16
	u32 := binary.LittleEndian.Uint32
	if u32(e) != 0x06054b50 || u16(e[4:]) != 0 || u16(e[6:]) != 0 || u16(e[20:]) != 0 ||
		u16(e[8:]) != u16(e[10:]) || u16(e[10:]) == 0 || int(u16(e[10:])) > jarEntryLimit {
		return errJarInvalid
	}
	count := int(u16(e[10:]))
	centralSize := int64(u32(e[12:]))
	central := int64(u32(e[16:]))
	if central < 0 || central+centralSize != size-22 {
		return errJarInvalid
	}
	offset := central
	ranges := make([]jarRange, 0, count)
	for i := 0; i < count; i++ {
		if offset+46 > size-22 {
			return errJarInvalid
		}
		header, err := jarAt(source, offset, 46)
		if err != nil {
			return err
		}
		if u32(header) != 0x02014b50 || u16(header[34:]) != 0 {
			return errJarInvalid
		}
		flags, method := u16(header[8:]), u16(header[10:])
		crc, compressed, uncompressed := u32(header[16:]), u32(header[20:]), u32(header[24:])
		nameSize, extraSize, commentSize := int(u16(header[28:])), int(u16(header[30:])), int(u16(header[32:]))
		if nameSize < 1 || nameSize > 4096 || extraSize > 64 || commentSize != 0 ||
			flags & ^uint16(0x080e) != 0 || method != 0 && method != 8 ||
			int64(compressed) > size || int64(uncompressed) > jarSizeLimit ||
			offset+46+int64(nameSize+extraSize) > size-22 {
			return errJarInvalid
		}
		name, err := jarAt(source, offset+46, nameSize)
		if err != nil {
			return err
		}
		extra, err := jarAt(source, offset+46+int64(nameSize), extraSize)
		if err != nil {
			return err
		}
		if !validJarExtra(extra) {
			return errJarInvalid
		}
		local := int64(u32(header[42:]))
		if local < 0 || local+30 > central {
			return errJarInvalid
		}
		localHeader, err := jarAt(source, local, 30)
		if err != nil {
			return err
		}
		localNameSize, localExtraSize := int(u16(localHeader[26:])), int(u16(localHeader[28:]))
		if u32(localHeader) != 0x04034b50 || u16(localHeader[6:]) != flags || u16(localHeader[8:]) != method ||
			localNameSize != nameSize || localExtraSize > 64 || local+30+int64(localNameSize+localExtraSize) > central {
			return errJarInvalid
		}
		localName, err := jarAt(source, local+30, localNameSize)
		if err != nil {
			return err
		}
		localExtra, err := jarAt(source, local+30+int64(localNameSize), localExtraSize)
		if err != nil {
			return err
		}
		if !bytes.Equal(localName, name) || !validJarExtra(localExtra) {
			return errJarInvalid
		}
		start := local + 30 + int64(localNameSize+localExtraSize)
		end := start + int64(compressed)
		if end > central {
			return errJarInvalid
		}
		localCRC, localCompressed, localUncompressed := u32(localHeader[14:]), u32(localHeader[18:]), u32(localHeader[22:])
		if flags&8 == 0 {
			if localCRC != crc || localCompressed != compressed || localUncompressed != uncompressed {
				return errJarInvalid
			}
		} else {
			if localCRC != 0 && localCRC != crc || localCompressed != 0 && localCompressed != compressed || localUncompressed != 0 && localUncompressed != uncompressed {
				return errJarInvalid
			}
			if end+12 > central {
				return errJarInvalid
			}
			descriptor, err := jarAt(source, end, 12)
			if err != nil {
				return err
			}
			if u32(descriptor) == 0x08074b50 {
				if end+16 > central {
					return errJarInvalid
				}
				descriptor, err = jarAt(source, end+4, 12)
				if err != nil {
					return err
				}
				end += 4
			}
			if u32(descriptor) != crc || u32(descriptor[4:]) != compressed || u32(descriptor[8:]) != uncompressed {
				return errJarInvalid
			}
			end += 12
		}
		ranges = append(ranges, jarRange{local, end})
		offset += 46 + int64(nameSize+extraSize)
	}
	if offset != size-22 {
		return errJarInvalid
	}
	sort.Slice(ranges, func(i, j int) bool { return ranges[i].start < ranges[j].start })
	cursor := int64(0)
	for _, r := range ranges {
		if r.start != cursor || r.end < r.start {
			return errJarInvalid
		}
		cursor = r.end
	}
	if cursor != central {
		return errJarInvalid
	}
	return nil
}
