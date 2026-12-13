package core

import (
	"archive/zip"
	"encoding/binary"
	"hash/crc32"
	"io"
	"strings"
	"unicode/utf16"
)

type jarClassReader struct {
	source io.Reader
	left   int64
}

func (r *jarClassReader) Read(p []byte) (int, error) {
	if r.left <= 0 {
		return 0, io.EOF
	}
	if int64(len(p)) > r.left {
		p = p[:int(r.left)]
	}
	n, err := r.source.Read(p)
	r.left -= int64(n)
	return n, err
}
func (r *jarClassReader) number(n int) (uint32, error) {
	if int64(n) > r.left {
		return 0, io.ErrUnexpectedEOF
	}
	var b [4]byte
	if _, err := io.ReadFull(r, b[:n]); err != nil {
		return 0, err
	}
	switch n {
	case 1:
		return uint32(b[0]), nil
	case 2:
		return uint32(binary.BigEndian.Uint16(b[:2])), nil
	case 4:
		return binary.BigEndian.Uint32(b[:]), nil
	}
	return 0, errJarInvalid
}
func (r *jarClassReader) skip(n int64) error {
	if n < 0 || n > r.left {
		return errJarInvalid
	}
	_, err := io.CopyN(io.Discard, r, n)
	return err
}
func (r *jarClassReader) bytes(n int) ([]byte, error) {
	if int64(n) > r.left {
		return nil, io.ErrUnexpectedEOF
	}
	data := make([]byte, n)
	_, err := io.ReadFull(r, data)
	return data, err
}

type jarConstant struct {
	tag    byte
	a, b   uint16
	text   string
	nameOK bool
}

func jarText(pool []jarConstant, index uint16) (string, bool) {
	if index == 0 || int(index) >= len(pool) || pool[index].tag != 1 || !pool[index].nameOK {
		return "", false
	}
	return pool[index].text, pool[index].text != ""
}
func jarTag(pool []jarConstant, index uint16, tag byte) bool {
	return index > 0 && int(index) < len(pool) && pool[index].tag == tag
}
func jarClassName(pool []jarConstant, index uint16) (string, bool) {
	if !jarTag(pool, index, 7) {
		return "", false
	}
	return jarText(pool, pool[index].a)
}
func jarInternal(name string) bool {
	if name == "" || len(name) > 4096 || strings.ContainsAny(name, ".;[\\") {
		return false
	}
	for _, c := range name {
		if c < 0x20 || c == 0x7f {
			return false
		}
	}
	for _, part := range strings.Split(name, "/") {
		if part == "" || part == "." || part == ".." {
			return false
		}
	}
	return true
}
func jarMember(name string, method bool) bool {
	if name == "" || strings.ContainsAny(name, ".;[/\\") {
		return false
	}
	for _, c := range name {
		if c < 0x20 || c == 0x7f {
			return false
		}
	}
	if strings.ContainsAny(name, "<>") {
		return method && (name == "<init>" || name == "<clinit>")
	}
	return true
}

// Modified UTF-8 represents UTF-16 units, including legitimate unpaired units
// in string literals. Such units remain forbidden in class/member metadata.
func jarModifiedUTF8(data []byte) (string, bool, error) {
	units := make([]uint16, 0, len(data))
	for i := 0; i < len(data); {
		c := data[i]
		i++
		switch {
		case c > 0 && c < 0x80:
			units = append(units, uint16(c))
		case c >= 0xc0 && c <= 0xdf:
			if i >= len(data) || data[i]&0xc0 != 0x80 {
				return "", false, errJarInvalid
			}
			value := uint16(c&31)<<6 | uint16(data[i]&63)
			i++
			if value < 0x80 && !(c == 0xc0 && value == 0) {
				return "", false, errJarInvalid
			}
			units = append(units, value)
		case c >= 0xe0 && c <= 0xef:
			if i+1 >= len(data) || data[i]&0xc0 != 0x80 || data[i+1]&0xc0 != 0x80 {
				return "", false, errJarInvalid
			}
			value := uint16(c&15)<<12 | uint16(data[i]&63)<<6 | uint16(data[i+1]&63)
			i += 2
			if value < 0x800 {
				return "", false, errJarInvalid
			}
			units = append(units, value)
		default:
			return "", false, errJarInvalid
		}
	}
	nameOK := true
	for i := 0; i < len(units); i++ {
		if units[i] >= 0xd800 && units[i] <= 0xdbff {
			if i+1 >= len(units) || units[i+1] < 0xdc00 || units[i+1] > 0xdfff {
				nameOK = false
			} else {
				i++
			}
		} else if units[i] >= 0xdc00 && units[i] <= 0xdfff {
			nameOK = false
		}
	}
	return string(utf16.Decode(units)), nameOK, nil
}

func readJarPool(r *jarClassReader, major uint16, budget *int64) ([]jarConstant, error) {
	count, err := r.number(2)
	if err != nil || count < 2 {
		return nil, errJarInvalid
	}
	pool := make([]jarConstant, int(count))
	for i := 1; i < len(pool); i++ {
		tag, err := r.number(1)
		if err != nil {
			return nil, err
		}
		pool[i].tag = byte(tag)
		switch tag {
		case 1:
			n, err := r.number(2)
			if err != nil {
				return nil, err
			}
			data, err := r.bytes(int(n))
			if err != nil {
				return nil, err
			}
			text, nameOK, err := jarModifiedUTF8(data)
			if err != nil {
				return nil, err
			}
			pool[i].text, pool[i].nameOK = text, nameOK && !strings.ContainsRune(text, 0)
		case 3, 4:
			if err := r.skip(4); err != nil {
				return nil, err
			}
		case 5, 6:
			if i+1 >= len(pool) {
				return nil, errJarInvalid
			}
			if err := r.skip(8); err != nil {
				return nil, err
			}
			i++
		case 7, 8, 16, 19, 20:
			a, err := r.number(2)
			if err != nil {
				return nil, err
			}
			pool[i].a = uint16(a)
			if (tag == 19 || tag == 20) && major < 53 {
				return nil, errJarInvalid
			}
		case 9, 10, 11, 12, 17, 18:
			a, err := r.number(2)
			if err != nil {
				return nil, err
			}
			b, err := r.number(2)
			if err != nil {
				return nil, err
			}
			pool[i].a, pool[i].b = uint16(a), uint16(b)
			if tag == 17 && major < 55 {
				return nil, errJarInvalid
			}
		case 15:
			a, err := r.number(1)
			if err != nil {
				return nil, err
			}
			b, err := r.number(2)
			if err != nil {
				return nil, err
			}
			pool[i].a, pool[i].b = uint16(a), uint16(b)
		default:
			return nil, errJarInvalid
		}
	}
	for _, item := range pool {
		switch item.tag {
		case 7, 16, 19, 20:
			if _, ok := jarText(pool, item.a); !ok {
				return nil, errJarInvalid
			}
		case 8:
			if !jarTag(pool, item.a, 1) {
				return nil, errJarInvalid
			}
		case 12:
			if _, ok := jarText(pool, item.a); !ok {
				return nil, errJarInvalid
			}
			if _, ok := jarText(pool, item.b); !ok {
				return nil, errJarInvalid
			}
		case 9, 10, 11:
			if !jarTag(pool, item.a, 7) || !jarTag(pool, item.b, 12) {
				return nil, errJarInvalid
			}
			nt := pool[item.b]
			name, _ := jarText(pool, nt.a)
			desc, _ := jarText(pool, nt.b)
			if !jarSpendText(budget, name, desc) {
				return nil, errJarInvalid
			}
			_, _, ok := jarDescriptor(desc, item.tag != 9)
			if !ok || !jarMember(name, item.tag != 9) || name == "<clinit>" {
				return nil, errJarInvalid
			}
		case 17, 18:
			if !jarTag(pool, item.b, 12) {
				return nil, errJarInvalid
			}
			nt := pool[item.b]
			name, _ := jarText(pool, nt.a)
			desc, _ := jarText(pool, nt.b)
			if !jarSpendText(budget, name, desc) {
				return nil, errJarInvalid
			}
			_, _, ok := jarDescriptor(desc, item.tag == 18)
			if !ok || !jarMember(name, false) {
				return nil, errJarInvalid
			}
		case 15:
			if item.a < 1 || item.a > 9 {
				return nil, errJarInvalid
			}
			valid := false
			switch item.a {
			case 1, 2, 3, 4:
				valid = jarTag(pool, item.b, 9)
			case 5, 8:
				valid = jarTag(pool, item.b, 10)
			case 6, 7:
				valid = jarTag(pool, item.b, 10) || jarTag(pool, item.b, 11)
			case 9:
				valid = jarTag(pool, item.b, 11)
			}
			if !valid {
				return nil, errJarInvalid
			}
			if item.a >= 5 {
				reference := pool[item.b]
				if !jarTag(pool, reference.b, 12) {
					return nil, errJarInvalid
				}
				nt := pool[reference.b]
				name, _ := jarText(pool, nt.a)
				if (item.a == 8) != (name == "<init>") {
					return nil, errJarInvalid
				}
			}
		}
	}
	return pool, nil
}

func jarType(desc string, at int, void bool) (int, int, bool) {
	if at >= len(desc) {
		return at, 0, false
	}
	switch desc[at] {
	case 'V':
		return at + 1, 0, void
	case 'B', 'C', 'F', 'I', 'S', 'Z':
		return at + 1, 1, true
	case 'D', 'J':
		return at + 1, 2, true
	case 'L':
		end := strings.IndexByte(desc[at+1:], ';')
		if end < 0 {
			return at, 0, false
		}
		end += at + 1
		return end + 1, 1, jarInternal(desc[at+1 : end])
	case '[':
		i := at
		for i < len(desc) && desc[i] == '[' {
			i++
		}
		if i-at > 255 {
			return at, 0, false
		}
		end, _, ok := jarType(desc, i, false)
		return end, 1, ok
	}
	return at, 0, false
}
func jarDescriptor(desc string, method bool) (int, bool, bool) {
	if !method {
		end, _, ok := jarType(desc, 0, false)
		return 0, false, ok && end == len(desc)
	}
	if len(desc) < 3 || desc[0] != '(' {
		return 0, false, false
	}
	at, slots := 1, 0
	for at < len(desc) && desc[at] != ')' {
		next, count, ok := jarType(desc, at, false)
		if !ok {
			return 0, false, false
		}
		at = next
		slots += count
		if slots > 255 {
			return 0, false, false
		}
	}
	if at >= len(desc) || desc[at] != ')' {
		return 0, false, false
	}
	at++
	isVoid := at < len(desc) && desc[at] == 'V'
	end, _, ok := jarType(desc, at, true)
	return slots, isVoid, ok && end == len(desc)
}

func jarCode(r *jarClassReader, pool []jarConstant, minLocals int) error {
	if _, err := r.number(2); err != nil {
		return err
	}
	locals, err := r.number(2)
	if err != nil {
		return err
	}
	length, err := r.number(4)
	if err != nil {
		return err
	}
	if length == 0 || length > 65535 || int(locals) < minLocals {
		return errJarInvalid
	}
	if err := r.skip(int64(length)); err != nil {
		return err
	}
	exceptions, err := r.number(2)
	if err != nil {
		return err
	}
	for i := uint32(0); i < exceptions; i++ {
		start, err := r.number(2)
		if err != nil {
			return err
		}
		end, err := r.number(2)
		if err != nil {
			return err
		}
		handler, err := r.number(2)
		if err != nil {
			return err
		}
		catch, err := r.number(2)
		if err != nil {
			return err
		}
		if start >= end || end > length || handler >= length || catch != 0 && !jarTag(pool, uint16(catch), 7) {
			return errJarInvalid
		}
	}
	_, err = jarAttributes(r, pool, false, 0, false)
	return err
}

// Returns the number of Code attributes. Every declared length is isolated, so
// nested tables cannot consume bytes from the next attribute or class member.
func jarAttributes(r *jarClassReader, pool []jarConstant, allowCode bool, minLocals int, classAttrs bool) (int, error) {
	count, err := r.number(2)
	if err != nil {
		return 0, err
	}
	codes := 0
	bootstrap := -1
	for i := uint32(0); i < count; i++ {
		index, err := r.number(2)
		if err != nil {
			return 0, err
		}
		name, ok := jarText(pool, uint16(index))
		if !ok {
			return 0, errJarInvalid
		}
		length, err := r.number(4)
		if err != nil {
			return 0, err
		}
		if int64(length) > r.left {
			return 0, errJarInvalid
		}
		sub := &jarClassReader{source: r, left: int64(length)}
		switch {
		case name == "Code":
			if !allowCode || codes != 0 {
				return 0, errJarInvalid
			}
			codes++
			if err := jarCode(sub, pool, minLocals); err != nil {
				return 0, err
			}
		case name == "BootstrapMethods" && classAttrs:
			if bootstrap >= 0 {
				return 0, errJarInvalid
			}
			n, err := sub.number(2)
			if err != nil {
				return 0, err
			}
			bootstrap = int(n)
			for j := uint32(0); j < n; j++ {
				method, err := sub.number(2)
				if err != nil {
					return 0, err
				}
				if !jarTag(pool, uint16(method), 15) {
					return 0, errJarInvalid
				}
				argc, err := sub.number(2)
				if err != nil {
					return 0, err
				}
				for k := uint32(0); k < argc; k++ {
					arg, err := sub.number(2)
					if err != nil {
						return 0, err
					}
					if arg == 0 || int(arg) >= len(pool) {
						return 0, errJarInvalid
					}
					switch pool[arg].tag {
					case 3, 4, 5, 6, 7, 8, 15, 16, 17:
					default:
						return 0, errJarInvalid
					}
				}
			}
		default:
			if err := sub.skip(sub.left); err != nil {
				return 0, err
			}
		}
		if sub.left != 0 {
			return 0, errJarInvalid
		}
	}
	if classAttrs {
		for _, entry := range pool {
			if (entry.tag == 17 || entry.tag == 18) && int(entry.a) >= bootstrap {
				return 0, errJarInvalid
			}
		}
	}
	return codes, nil
}

func inspectJarClass(r *jarClassReader, entry string, major uint16, isMain bool, budget *int64) error {
	magic, err := r.number(4)
	if err != nil {
		return err
	}
	minor, err := r.number(2)
	if err != nil {
		return err
	}
	version, err := r.number(2)
	if err != nil {
		return err
	}
	if magic != 0xcafebabe || minor != 0 || version != uint32(major) {
		return errJarInvalid
	}
	pool, err := readJarPool(r, major, budget)
	if err != nil {
		return err
	}
	flags, err := r.number(2)
	if err != nil {
		return err
	}
	this, err := r.number(2)
	if err != nil {
		return err
	}
	super, err := r.number(2)
	if err != nil {
		return err
	}
	name, ok := jarClassName(pool, uint16(this))
	if !ok || !jarSpendText(budget, name) || !jarInternal(name) || name != strings.TrimSuffix(entry, ".class") || flags & ^uint32(0x7631) != 0 || flags&0x410 == 0x410 {
		return errJarInvalid
	}
	if super == 0 {
		if name != "java/lang/Object" {
			return errJarInvalid
		}
	} else {
		superName, ok := jarClassName(pool, uint16(super))
		if !ok || !jarSpendText(budget, superName) || !jarInternal(superName) {
			return errJarInvalid
		}
	}
	interfaces, err := r.number(2)
	if err != nil {
		return err
	}
	for i := uint32(0); i < interfaces; i++ {
		index, err := r.number(2)
		if err != nil {
			return err
		}
		name, ok := jarClassName(pool, uint16(index))
		if !ok || !jarSpendText(budget, name) || !jarInternal(name) {
			return errJarInvalid
		}
	}
	for _, methods := range []bool{false, true} {
		count, err := r.number(2)
		if err != nil {
			return err
		}
		seen := map[[2]string]bool{}
		foundMain := false
		for i := uint32(0); i < count; i++ {
			access, err := r.number(2)
			if err != nil {
				return err
			}
			ni, err := r.number(2)
			if err != nil {
				return err
			}
			di, err := r.number(2)
			if err != nil {
				return err
			}
			name, ok := jarText(pool, uint16(ni))
			if !ok || !jarMember(name, methods) {
				return errJarInvalid
			}
			desc, ok := jarText(pool, uint16(di))
			if !ok {
				return errJarInvalid
			}
			if !jarSpendText(budget, name, desc) {
				return errJarInvalid
			}
			slots, void, ok := jarDescriptor(desc, methods)
			if !ok {
				return errJarInvalid
			}
			if seen[[2]string{name, desc}] {
				return errJarInvalid
			}
			seen[[2]string{name, desc}] = true
			visibility := access & 7
			if visibility != 0 && visibility != 1 && visibility != 2 && visibility != 4 {
				return errJarInvalid
			}
			mask := uint32(0x50df)
			if methods {
				mask = 0x1dff
			}
			if access & ^mask != 0 {
				return errJarInvalid
			}
			if !methods && access&0x50 == 0x50 {
				return errJarInvalid
			}
			if methods && access&0x400 != 0 && access&0x93a != 0 {
				return errJarInvalid
			}
			if methods && (name == "<init>" && (!void || access&0x518 != 0) || name == "<clinit>" && (desc != "()V" || access&8 == 0)) {
				return errJarInvalid
			}
			if methods && access&8 == 0 {
				slots++
			}
			codes, err := jarAttributes(r, pool, methods, slots, false)
			if err != nil {
				return err
			}
			if methods && ((access&0x500 != 0 && codes != 0) || (access&0x500 == 0 && codes != 1)) {
				return errJarInvalid
			}
			if methods && name == "main" && desc == "([Ljava/lang/String;)V" && access&9 == 9 && access&0x500 == 0 && codes == 1 {
				foundMain = true
			}
		}
		if methods && isMain && !foundMain {
			return errJarInvalid
		}
	}
	if _, err := jarAttributes(r, pool, false, 0, true); err != nil {
		return err
	}
	if r.left != 0 {
		return errJarInvalid
	}
	return nil
}

func jarSpendText(budget *int64, texts ...string) bool {
	for _, text := range texts {
		if int64(len(text)) > *budget {
			return false
		}
		*budget -= int64(len(text))
	}
	return true
}

func inspectJarClassEntry(entry *zip.File, major uint16, isMain bool) error {
	budget := jarSizeLimit
	return inspectJarClassEntryBudget(entry, major, isMain, &budget)
}

func inspectJarClassEntryBudget(entry *zip.File, major uint16, isMain bool, budget *int64) error {
	reader, err := entry.Open()
	if err != nil {
		return err
	}
	defer reader.Close()
	checksum := crc32.NewIEEE()
	source := io.TeeReader(reader, checksum)
	bounded := &jarClassReader{source: source, left: int64(entry.UncompressedSize64)}
	if err := inspectJarClass(bounded, entry.Name, major, isMain, budget); err != nil {
		return err
	}
	var extra [1]byte
	n, err := source.Read(extra[:])
	if n != 0 || err != io.EOF || checksum.Sum32() != entry.CRC32 {
		return errJarInvalid
	}
	return nil
}
