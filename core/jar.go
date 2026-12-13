package core

import (
	"archive/zip"
	"bytes"
	"compress/flate"
	"encoding/json"
	"errors"
	"hash/crc32"
	"io"
	"os"
	"strings"
)

const jarSizeLimit int64 = 64 * 1024 * 1024
const jarClassLimit = 4096
const jarEntryLimit = 2*jarClassLimit + 2
const jarManifestLimit = 16 * 1024

var errJarInvalid = errors.New("invalid")

func validJarMain(name string) bool {
	if len(name) == 0 || len(name) > 120 {
		return false
	}
	start := true
	for _, c := range []byte(name) {
		if c == '.' {
			if start {
				return false
			}
			start = true
			continue
		}
		letter := c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '_'
		if !letter && (start || c < '0' || c > '9') {
			return false
		}
		start = false
	}
	return !start
}

func jarRequest(fields map[string]json.RawMessage) []byte {
	if len(fields) != 6 {
		return failure("invalid")
	}
	for key := range fields {
		if key != "v" && key != "op" && key != "path" && key != "size" && key != "main" && key != "release" {
			return failure("invalid")
		}
	}
	var path, main string
	if json.Unmarshal(fields["path"], &path) != nil || !validHashPath(path) ||
		json.Unmarshal(fields["main"], &main) != nil || !validJarMain(main) {
		return failure("invalid")
	}
	size, err := strictInt(fields["size"])
	if err != nil || size < 1 || size > jarSizeLimit {
		return failure("invalid")
	}
	release, err := strictInt(fields["release"])
	if err != nil || (release != 8 && release != 11 && release != 17 && release != 21) {
		return failure("invalid")
	}
	classes := 0
	digest, code := checkedHashFile(path, size, func(file *os.File, before os.FileInfo, want int64, source io.Reader) (digest, code string) {
		// The archive and class checks use ReaderAt on this same verified handle.
		// Include their entire duration in the platform's change-time check.
		token, err := hashHandleChangeToken(file)
		if err != nil {
			return "", "unavailable"
		}
		defer func() {
			after, statErr := file.Stat()
			next, tokenErr := hashHandleChangeToken(file)
			if statErr != nil || tokenErr != nil {
				digest, code = "", "unavailable"
				return
			}
			if token != next || !sameHashInfo(before, after) {
				digest, code = "", "changed"
			}
		}()
		digest, code = hashStream(file, before, want, source)
		if code != "" {
			return "", code
		}
		classes, err = inspectJar(io.NewSectionReader(file, 0, want), want, main, uint16(release+44))
		if err != nil {
			var pathError *os.PathError
			if errors.As(err, &pathError) {
				return "", "unavailable"
			}
			return "", "invalid"
		}
		return digest, ""
	})
	if code != "" {
		return failure(code)
	}
	result, err := json.Marshal(struct {
		V       int    `json:"v"`
		OK      bool   `json:"ok"`
		SHA256  string `json:"sha256"`
		Size    int64  `json:"size"`
		Classes int    `json:"classes"`
	}{1, true, digest, size, classes})
	if err != nil {
		return failure("invalid")
	}
	return result
}

func inspectJar(source io.ReaderAt, size int64, main string, major uint16) (int, error) {
	if err := checkJarLayout(source, size); err != nil {
		return 0, err
	}
	reader, err := zip.NewReader(source, size)
	if err != nil || reader.Comment != "" || len(reader.File) > jarEntryLimit {
		return 0, errJarInvalid
	}
	seen := map[string]bool{}
	nodes := map[string]bool{} // true is a file; implicit directories may later be declared.
	var manifest *zip.File
	var total uint64
	classes := 0
	for _, entry := range reader.File {
		dir := strings.HasSuffix(entry.Name, "/")
		if !validJarEntryName(entry.Name, dir) || entry.Comment != "" ||
			(entry.Method != zip.Store && entry.Method != zip.Deflate) ||
			entry.Flags & ^uint16(0x080e) != 0 || !validJarExtra(entry.Extra) {
			return 0, errJarInvalid
		}
		mode := entry.Mode()
		if mode&(os.ModeSymlink|os.ModeSetuid|os.ModeSetgid|os.ModeSticky) != 0 ||
			(dir && (!mode.IsDir() || mode.Type() != os.ModeDir)) ||
			(!dir && !mode.IsRegular()) {
			return 0, errJarInvalid
		}
		key := strings.TrimSuffix(entry.Name, "/")
		if seen[key] {
			return 0, errJarInvalid
		}
		seen[key] = true
		if strings.Count(key, "/")+1 > 128 {
			return 0, errJarInvalid
		}
		// Prefixes are views into an existing name, never quadratic Join copies.
		for i := 0; i < len(key); i++ {
			if key[i] != '/' {
				continue
			}
			parent := key[:i]
			if nodes[parent] {
				return 0, errJarInvalid
			}
			if _, ok := nodes[parent]; !ok {
				nodes[parent] = false
			}
		}
		if kind, exists := nodes[key]; exists && (kind || !dir) {
			return 0, errJarInvalid
		}
		nodes[key] = !dir
		if len(nodes) > jarEntryLimit {
			return 0, errJarInvalid
		}
		if entry.UncompressedSize64 > uint64(jarSizeLimit)-total || entry.CompressedSize64 > uint64(size) {
			return 0, errJarInvalid
		}
		total += entry.UncompressedSize64
		if dir {
			if entry.UncompressedSize64 != 0 {
				return 0, errJarInvalid
			}
			if err := readJarEmpty(entry); err != nil {
				return 0, err
			}
			continue
		}
		if entry.Name == "META-INF/MANIFEST.MF" {
			manifest = entry
			continue
		}
		if strings.HasPrefix(strings.ToUpper(entry.Name), "META-INF/") || !strings.HasSuffix(entry.Name, ".class") {
			return 0, errJarInvalid
		}
		classes++
		if classes > jarClassLimit {
			return 0, errJarInvalid
		}
	}
	if manifest == nil || classes == 0 {
		return 0, errJarInvalid
	}
	text, err := readJarSmall(manifest, jarManifestLimit)
	if err != nil {
		return 0, err
	}
	if !validJarManifest(text, main) {
		return 0, errJarInvalid
	}
	mainPath := strings.ReplaceAll(main, ".", "/") + ".class"
	foundMain := false
	metadataBudget := jarSizeLimit
	for _, entry := range reader.File {
		if entry == manifest || strings.HasSuffix(entry.Name, "/") {
			continue
		}
		isMain := entry.Name == mainPath
		if err := inspectJarClassEntryBudget(entry, major, isMain, &metadataBudget); err != nil {
			return 0, err
		}
		if isMain {
			foundMain = true
		}
	}
	if !foundMain {
		return 0, errJarInvalid
	}
	return classes, nil
}

func readJarSmall(entry *zip.File, limit int64) ([]byte, error) {
	if entry.UncompressedSize64 > uint64(limit) {
		return nil, errJarInvalid
	}
	reader, err := entry.Open()
	if err != nil {
		return nil, err
	}
	defer reader.Close()
	checksum := crc32.NewIEEE()
	data, err := io.ReadAll(io.LimitReader(io.TeeReader(reader, checksum), limit+1))
	if err != nil {
		return nil, err
	}
	if int64(len(data)) > limit || uint64(len(data)) != entry.UncompressedSize64 || checksum.Sum32() != entry.CRC32 {
		return nil, errJarInvalid
	}
	return data, nil
}
func readJarEmpty(entry *zip.File) error {
	if entry.CRC32 != 0 || entry.UncompressedSize64 != 0 || entry.CompressedSize64 > 64 {
		return errJarInvalid
	}
	source, err := entry.OpenRaw()
	if err != nil {
		return err
	}
	data, err := io.ReadAll(io.LimitReader(source, 65))
	if err != nil {
		return err
	}
	if uint64(len(data)) != entry.CompressedSize64 {
		return errJarInvalid
	}
	if entry.Method == zip.Store {
		if len(data) != 0 {
			return errJarInvalid
		}
		return nil
	}
	raw := bytes.NewReader(data)
	reader := flate.NewReader(raw)
	defer reader.Close()
	content, err := io.ReadAll(io.LimitReader(reader, 1))
	if err != nil || len(content) != 0 || raw.Len() != 0 {
		return errJarInvalid
	}
	return nil
}

func validJarManifest(data []byte, main string) bool {
	if len(data) == 0 || len(data) > jarManifestLimit || bytes.IndexByte(data, 0) >= 0 {
		return false
	}
	text := strings.ReplaceAll(string(data), "\r\n", "\n")
	if strings.Contains(text, "\r") || !strings.HasSuffix(text, "\n\n") {
		return false
	}
	attrs := map[string]string{}
	key := ""
	ended := false
	for _, line := range strings.Split(text, "\n") {
		if len(line) > 72 {
			return false
		}
		for _, c := range []byte(line) {
			if c < 0x20 || c > 0x7e {
				return false
			}
		}
		if line == "" {
			ended = true
			key = ""
			continue
		}
		if ended {
			return false
		} // Per-entry sections and uncontrolled attributes are forbidden.
		if line[0] == ' ' {
			if key == "" {
				return false
			}
			attrs[key] += line[1:]
			if len(attrs[key]) > 512 {
				return false
			}
			continue
		}
		colon := strings.Index(line, ": ")
		if colon < 1 {
			return false
		}
		key = strings.ToLower(line[:colon])
		if _, exists := attrs[key]; exists {
			return false
		}
		if key != "manifest-version" && key != "main-class" && key != "created-by" {
			return false
		}
		if len(attrs) == 0 && key != "manifest-version" {
			return false
		}
		attrs[key] = line[colon+2:]
	}
	if attrs["manifest-version"] != "1.0" || attrs["main-class"] != main {
		return false
	}
	if creator, exists := attrs["created-by"]; exists {
		if len(creator) == 0 || len(creator) > 160 || strings.TrimSpace(creator) != creator {
			return false
		}
		i := 0
		for i < len(creator) && creator[i] >= '0' && creator[i] <= '9' {
			i++
		}
		major := creator[:i]
		if major != "17" && major != "21" && major != "23" && major != "25" {
			return false
		}
		if i < len(creator) && creator[i] != '.' && creator[i] != '-' && creator[i] != ' ' && creator[i] != '+' {
			return false
		}
	}
	return true
}
