package core

import (
	"archive/zip"
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"hash/crc32"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

const (
	jarFixtureManifest = "Manifest-Version: 1.0\r\nMain-Class: Main\r\n\r\n"
	jarFixtureMetadata = "META-INF/MANIFEST.MF"
)

// A minimal class with one static method. No JDK, compiled fixtures or execution
// of the class are required. The last UTF-8 constant is unused and can be padded
// for the aggregate uncompressed-size test without invalidating the bytecode.
func jarFixtureClass(name string, release, padding int) []byte {
	data := []byte{0xca, 0xfe, 0xba, 0xbe, 0, 0, 0, byte(release + 44), 0, 9}
	utf := func(value string) {
		data = append(data, 1)
		data = binary.BigEndian.AppendUint16(data, uint16(len(value)))
		data = append(data, value...)
	}
	data = append(data, 7, 0, 2) // #1 this_class
	utf(name)
	data = append(data, 7, 0, 4) // #3 super_class
	utf("java/lang/Object")
	utf("main")
	utf("([Ljava/lang/String;)V")
	utf("Code")
	utf(strings.Repeat("x", padding+1))
	return append(data,
		0, 0x21, 0, 1, 0, 3, 0, 0, 0, 0, 0, 1, // class, no fields, one method
		0, 9, 0, 5, 0, 6, 0, 1, // public static main
		0, 7, 0, 0, 0, 13, 0, 0, 0, 1, 0, 0, 0, 1, 0xb1, // Code: return
		0, 0, 0, 0, 0, 0) // no handlers, method attributes or class attributes
}

type jarFixtureEntry struct {
	name string
	body []byte
	mode os.FileMode
}

func jarFixtureZip(t *testing.T, entries ...jarFixtureEntry) []byte {
	t.Helper()
	return jarFixtureWithRaw(t, nil, nil, entries...)
}

func jarFixtureWithRaw(t *testing.T, first *zip.FileHeader, raw []byte, entries ...jarFixtureEntry) []byte {
	t.Helper()
	var buf bytes.Buffer
	w := zip.NewWriter(&buf)
	if first != nil {
		f, err := w.CreateRaw(first)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := f.Write(raw); err != nil {
			t.Fatal(err)
		}
	}
	for _, e := range entries {
		h := &zip.FileHeader{Name: e.name, Method: zip.Store}
		if e.mode != 0 {
			h.SetMode(e.mode)
		}
		f, err := w.CreateHeader(h)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := f.Write(e.body); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func jarFixture(t *testing.T, manifest string, class []byte, more ...jarFixtureEntry) []byte {
	t.Helper()
	entries := []jarFixtureEntry{{jarFixtureMetadata, []byte(manifest), 0}, {"Main.class", class, 0}}
	return jarFixtureZip(t, append(entries, more...)...)
}

func jarFixtureRequest(path string, n int, main string, release int) []byte {
	request, _ := json.Marshal(map[string]any{"v": 1, "op": "jar", "path": path, "size": n, "main": main, "release": release})
	return request
}

func jarFixtureWrite(t *testing.T, data []byte) string {
	t.Helper()
	path := filepath.Join(hashTemp(t), "本地 app.jar")
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

func jarFixtureOK(t *testing.T, path, main string, release, count int) {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	got := hashReply(t, jarFixtureRequest(path, len(data), main, release))
	digest := sha256.Sum256(data)
	if len(got) != 5 || got["ok"] != true || got["size"] != float64(len(data)) ||
		got["classes"] != float64(count) || got["sha256"] != hex.EncodeToString(digest[:]) {
		t.Fatalf("unexpected JAR reply: %#v", got)
	}
}

func jarFixtureInvalid(t *testing.T, data []byte) {
	t.Helper()
	hashError(t, jarFixtureRequest(jarFixtureWrite(t, data), len(data), "Main", 8), "invalid")
}

func TestJarValid(t *testing.T) {
	for _, release := range []int{8, 11, 17, 21} {
		t.Run(fmt.Sprint(release), func(t *testing.T) {
			manifest := "Manifest-Version: 1.0\r\nMain-Class: _app.Main2\r\n\r\n"
			other := bytes.Replace(jarFixtureClass("_app/Other", release, 0), []byte("main"), []byte("noop"), 1)
			data := jarFixtureZip(t,
				jarFixtureEntry{"META-INF/", nil, os.ModeDir | 0755},
				jarFixtureEntry{jarFixtureMetadata, []byte(manifest), 0},
				jarFixtureEntry{"_app/", nil, os.ModeDir | 0755},
				jarFixtureEntry{"_app/Main2.class", jarFixtureClass("_app/Main2", release, 0), 0},
				jarFixtureEntry{"_app/Other.class", other, 0})
			path := jarFixtureWrite(t, data)
			jarFixtureOK(t, path, "_app.Main2", release, 2)
			after, err := os.ReadFile(path)
			entries, listErr := os.ReadDir(filepath.Dir(path))
			if err != nil || !bytes.Equal(data, after) || listErr != nil || len(entries) != 1 {
				t.Fatal("JAR validation changed the source or left extracted files")
			}
		})
	}
}

func TestJarManifestContinuationAndJDKVersions(t *testing.T) {
	for _, vendor := range []string{"17.0.14 (Debian)", "21.0.13.1 (Debian)", "23.0.2 (Eclipse Adoptium)", "25.0.1 (Temurin)"} {
		t.Run(vendor, func(t *testing.T) {
			name := strings.Repeat("A", 120)
			line := "Main-Class: " + name
			mf := "Manifest-Version: 1.0\r\nCreated-By: " + vendor + "\r\n" + line[:72] + "\r\n " + line[72:] + "\r\n\r\n"
			data := jarFixtureZip(t, jarFixtureEntry{jarFixtureMetadata, []byte(mf), 0},
				jarFixtureEntry{name + ".class", jarFixtureClass(name, 8, 0), 0})
			jarFixtureOK(t, jarFixtureWrite(t, data), name, 8, 1)
		})
	}
}

func TestJarRequest(t *testing.T) {
	data := jarFixture(t, jarFixtureManifest, jarFixtureClass("Main", 8, 0))
	path := jarFixtureWrite(t, data)
	size := len(data)
	missing := filepath.Join(filepath.Dir(path), "missing.jar")
	valid := jarFixtureRequest(path, size, "Main", 8)
	for _, key := range []string{"v", "op", "path", "size", "main", "release"} {
		var fields map[string]json.RawMessage
		if err := json.Unmarshal(valid, &fields); err != nil {
			t.Fatal(err)
		}
		delete(fields, key)
		raw, _ := json.Marshal(fields)
		hashError(t, raw, "invalid")
	}
	for _, fields := range []string{
		"\"extra\":false", "\"main\":\"Main\"", "\"release\":8", "\"si\\u007ae\":0",
	} {
		hashError(t, []byte("{"+fields+","+string(valid[1:])), "invalid")
	}
	for _, token := range []string{"8.0", "8e0", "\"8\"", "null", "true", "9", "18", "22"} {
		hashError(t, bytes.Replace(valid, []byte("\"release\":8"), []byte("\"release\":"+token), 1), "invalid")
	}
	for _, token := range []string{fmt.Sprintf("%d.0", size), fmt.Sprintf("\"%d\"", size), "null", "false"} {
		hashError(t, bytes.Replace(valid, []byte(fmt.Sprintf("\"size\":%d", size)), []byte("\"size\":"+token), 1), "invalid")
	}
	for _, main := range []string{"", "1Main", "a.2B", "a..B", "A.", ".Main", "a/B", "a-B", "M$Inner", "主类", "Main\n", strings.Repeat("a", 121)} {
		// Invalid identifiers must fail before even trying to open the archive.
		hashError(t, jarFixtureRequest(missing, size, main, 8), "invalid")
	}
	for _, bad := range []string{"", "app.jar", path + "\x00", filepath.Dir(path)} {
		hashError(t, jarFixtureRequest(bad, size, "Main", 8), "invalid")
	}
	for _, n := range []int{-1, 0, (64 << 20) + 1} {
		hashError(t, jarFixtureRequest(path, n, "Main", 8), "invalid")
	}
	hashError(t, jarFixtureRequest(path, size+1, "Main", 8), "changed")
	hashError(t, jarFixtureRequest(missing, size, "Main", 8), "unavailable")
	link := filepath.Join(filepath.Dir(path), "alias.jar")
	if err := os.Symlink(path, link); err == nil {
		hashError(t, jarFixtureRequest(link, size, "Main", 8), "invalid")
	}
}

func TestJarManifestRejected(t *testing.T) {
	const version = "Manifest-Version: 1.0\r\n"
	const main = "Main-Class: Main\r\n"
	class := jarFixtureClass("Main", 8, 0)
	for name, mf := range map[string]string{
		"version missing":     main,
		"bad version":         "Manifest-Version: 2.0\r\n" + main,
		"main missing":        version,
		"different main":      version + "Main-Class: Other\r\n",
		"duplicate":           version + main + main,
		"case variant":        version + main + "main-class: Other\r\n",
		"unexpected":          version + main + "Class-Path: other.jar\r\n",
		"section":             version + main + "\r\nName: Main.class\r\n",
		"extra field":         version + main + "Multi-Release: true\r\n",
		"orphan continuation": " " + version + main,
		"unsupported JDK":     version + main + "Created-By: 8.0 (Debian)\r\n",
		"duplicate vendor":    version + main + strings.Repeat("Created-By: 21.0.1 (Debian)\r\n", 2),
		"invalid vendor":      version + main + "Created-By: 21.0.1 (Bad\x00Name)\r\n",
		"too long":            version + main + "Created-By: 21.0.1 (" + strings.Repeat("a", 512) + ")\r\n",
	} {
		t.Run(name, func(t *testing.T) { jarFixtureInvalid(t, jarFixture(t, mf+"\r\n", class)) })
	}
}

func TestJarArchiveRejected(t *testing.T) {
	class := jarFixtureClass("Main", 8, 0)
	valid := jarFixture(t, jarFixtureManifest, class)
	badCRC := bytes.Clone(valid)
	badCRC[bytes.Index(valid, class)+len(class)-7] = 0
	commented := append(bytes.Clone(valid), '!')
	binary.LittleEndian.PutUint16(commented[len(valid)-2:], 1)
	badFlags := bytes.Clone(valid)
	badFlags[6] ^= 1
	badMethod := bytes.Clone(valid)
	badMethod[8] = byte(zip.Deflate)
	badDescriptor := bytes.Clone(valid)
	descriptor := bytes.Index(valid, []byte("PK\x07\x08"))
	if descriptor < 0 {
		t.Fatal("fixture lacks a data descriptor")
	}
	badDescriptor[descriptor+4] ^= 1
	for name, data := range map[string][]byte{
		"not zip":          []byte("jar"),
		"truncated":        valid[:len(valid)-4],
		"checksum":         badCRC,
		"descriptor":       badDescriptor,
		"local name":       bytes.Replace(valid, []byte("Main.class"), []byte("Twin.class"), 1),
		"local flags":      badFlags,
		"local method":     badMethod,
		"preamble":         append([]byte("extra"), valid...),
		"trailer":          append(bytes.Clone(valid), 0),
		"comment":          commented,
		"no manifest":      jarFixtureZip(t, jarFixtureEntry{"Main.class", class, 0}),
		"no class":         jarFixtureZip(t, jarFixtureEntry{jarFixtureMetadata, []byte(jarFixtureManifest), 0}),
		"manifest symlink": jarFixtureZip(t, jarFixtureEntry{jarFixtureMetadata, []byte(jarFixtureManifest), os.ModeSymlink | 0777}, jarFixtureEntry{"Main.class", class, 0}),
	} {
		t.Run(name, func(t *testing.T) { jarFixtureInvalid(t, data) })
	}
	for name, extra := range map[string]jarFixtureEntry{
		"duplicate manifest": {jarFixtureMetadata, []byte(jarFixtureManifest), 0},
		"duplicate class":    {"Main.class", class, 0},
		"resource":           {"other.txt", []byte("data"), 0},
		"nested jar":         {"lib.jar", valid, 0},
		"absolute":           {"/folder/", nil, 0},
		"escape":             {"../folder/", nil, 0},
		"backslash":          {"a\\b/", nil, 0},
		"noncanonical":       {"a//b/", nil, 0},
		"dot":                {"a/./b/", nil, 0},
		"too deep":           {strings.Repeat("a/", 129), nil, 0},
		"link":               {"Other.class", jarFixtureClass("Other", 8, 0), os.ModeSymlink | 0777},
		"other name":         {"Other.class", class, 0},
		"other version":      {"Other.class", jarFixtureClass("Other", 11, 0), 0},
	} {
		t.Run(name, func(t *testing.T) { jarFixtureInvalid(t, jarFixture(t, jarFixtureManifest, class, extra)) })
	}
}

func TestJarDirectoryPayloads(t *testing.T) {
	// zip.File.Open returns EOF for directories without decoding the payload.
	// CreateRaw disallows writing to directories, so change the equal-length
	// name in both headers after generating the fixture.
	directory := func(method uint16, crc uint32, raw []byte) []byte {
		header := zip.FileHeader{Name: "META-INF_", Method: method, CRC32: crc, CompressedSize64: uint64(len(raw))}
		header.SetMode(os.ModeDir | 0755)
		data := jarFixtureWithRaw(t, &header, raw,
			jarFixtureEntry{jarFixtureMetadata, []byte(jarFixtureManifest), 0},
			jarFixtureEntry{"Main.class", jarFixtureClass("Main", 8, 0), 0})
		return bytes.ReplaceAll(data, []byte("META-INF_"), []byte("META-INF/"))
	}
	empty := []byte{3, 0} // JDK jar's raw DEFLATE encoding of an empty directory
	jarFixtureOK(t, jarFixtureWrite(t, directory(zip.Deflate, 0, empty)), "Main", 8, 1)
	for name, data := range map[string][]byte{
		"nonzero checksum": directory(zip.Store, 1, nil),
		"stored data":      directory(zip.Store, 0, []byte("extra")),
		"invalid deflate":  directory(zip.Deflate, 0, []byte{255, 0}),
		"nonempty deflate": directory(zip.Deflate, 0, []byte{0x73, 4, 0}),
		"trailing data":    directory(zip.Deflate, 0, []byte{3, 0, 0}),
	} {
		t.Run(name, func(t *testing.T) { jarFixtureInvalid(t, data) })
	}
}

func TestJarExplicitZeroCRC(t *testing.T) {
	// With no data descriptor the standard ZIP reader treats a zero CRC as
	// absent, even when the local and central headers both explicitly give it.
	manifest := jarFixtureEntry{jarFixtureMetadata, []byte(jarFixtureManifest), 0}
	class := jarFixtureEntry{"Main.class", jarFixtureClass("Main", 8, 0), 0}
	for _, pair := range [][2]jarFixtureEntry{{manifest, class}, {class, manifest}} {
		entry, other := pair[0], pair[1]
		t.Run(entry.name, func(t *testing.T) {
			size := uint64(len(entry.body))
			header := zip.FileHeader{Name: entry.name, Method: zip.Store, CRC32: crc32.ChecksumIEEE(entry.body),
				CompressedSize64: size, UncompressedSize64: size}
			valid := jarFixtureWithRaw(t, &header, entry.body, other)
			jarFixtureOK(t, jarFixtureWrite(t, valid), "Main", 8, 1)
			header.CRC32 = 0
			jarFixtureInvalid(t, jarFixtureWithRaw(t, &header, entry.body, other))
		})
	}
}

func TestJarImplicitNodeBudget(t *testing.T) {
	var entries []jarFixtureEntry
	for i := 0; i < 66; i++ {
		// Only 66 explicit entries, but 66 * 127 distinct ancestor nodes.
		name := fmt.Sprintf("Root%d/", i) + strings.Repeat("p/", 126)
		entries = append(entries, jarFixtureEntry{name, nil, 0})
	}
	jarFixtureInvalid(t, jarFixture(t, jarFixtureManifest, jarFixtureClass("Main", 8, 0), entries...))
}

func TestJarClassRejected(t *testing.T) {
	class := jarFixtureClass("Main", 8, 0)
	n := len(class)
	changed := func(at int, v byte) []byte {
		result := bytes.Clone(class)
		result[at] = v
		return result
	}
	// Remove the return instruction and adjust both lengths so the empty
	// method is structurally well-delimited, rather than merely truncated.
	empty := changed(n-16, 12)
	empty[n-8] = 0
	empty = append(empty[:n-7], empty[n-6:]...)
	duplicate := changed(n-22, 2)
	duplicate = append(duplicate[:n-2], class[n-21:]...)
	for name, bad := range map[string][]byte{
		"magic":                    changed(0, 0),
		"minor":                    changed(5, 1),
		"major":                    jarFixtureClass("Main", 11, 0),
		"constant index":           changed(12, 0),
		"constant kind":            changed(10, 255),
		"this class":               jarFixtureClass("Other", 8, 0),
		"not public":               changed(n-28, 8),
		"not static":               changed(n-28, 1),
		"abstract":                 changed(n-29, 4),
		"native":                   changed(n-29, 1),
		"wrong method":             bytes.Replace(class, []byte("main"), []byte("test"), 1),
		"descriptor":               bytes.Replace(class, []byte(";)V"), []byte(";)I"), 1),
		"missing Code":             append(bytes.Clone(class[:n-23]), 0, 0, 0, 0),
		"empty Code":               empty,
		"duplicate Code":           duplicate,
		"missing argument slot":    changed(n-12, 0),
		"truncated handler":        changed(n-5, 1),
		"truncated Code attribute": changed(n-3, 1),
		"truncated":                class[:n-1],
		"trailing":                 append(bytes.Clone(class), 0),
	} {
		t.Run(name, func(t *testing.T) { jarFixtureInvalid(t, jarFixture(t, jarFixtureManifest, bad)) })
	}
}

func TestJarClassAndExpansionLimits(t *testing.T) {
	// Stream the fixture one class at a time. The expanded case is just over
	// 64 MiB while both the archive and each individual class remain small.
	generate := func(count, padding int) []byte {
		var buf bytes.Buffer
		z := zip.NewWriter(&buf)
		add := func(name string, data []byte) {
			f, err := z.Create(name)
			if err != nil {
				t.Fatal(err)
			}
			if _, err := f.Write(data); err != nil {
				t.Fatal(err)
			}
		}
		add(jarFixtureMetadata, []byte(jarFixtureManifest))
		for i := 0; i < count; i++ {
			name := "Main"
			if i > 0 {
				name = fmt.Sprintf("Other%d", i)
			}
			add(name+".class", jarFixtureClass(name, 8, padding))
		}
		if err := z.Close(); err != nil {
			t.Fatal(err)
		}
		return buf.Bytes()
	}
	jarFixtureOK(t, jarFixtureWrite(t, generate(4096, 0)), "Main", 8, 4096)
	jarFixtureInvalid(t, generate(4097, 0))
	jarFixtureOK(t, jarFixtureWrite(t, generate(2, 16384)), "Main", 8, 2)
	jarFixtureInvalid(t, generate(4096, 16384))
}

func TestJarJDKTools(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("requires Linux system JDK")
	}
	java, err := filepath.EvalSymlinks("/usr/bin/java")
	if err != nil {
		t.Skip("no system JDK")
	}
	root := hashTemp(t)
	invoke := func(args ...string) ([]byte, error) {
		cmd := exec.Command(java, append([]string{"-XX:-UsePerfData"}, args...)...)
		cmd.Dir = root
		cmd.Env = []string{"HOME=" + root, "TMPDIR=" + root, "LANG=C", "PATH=/usr/bin:/bin"}
		return cmd.CombinedOutput()
	}
	run := func(args ...string) {
		t.Helper()
		out, err := invoke(args...)
		if err != nil {
			t.Fatalf("%v: %v: %s", args, err, out)
		}
	}
	modules, err := invoke("--list-modules")
	if err != nil || !bytes.Contains(modules, []byte("jdk.compiler@21.")) || !bytes.Contains(modules, []byte("jdk.jartool@21.")) {
		t.Skip("requires JDK 21 compiler and jartool modules")
	}
	src := []byte("public class Main { public static void main(String[] args) { System.out.println(42); } }\n")
	if err := os.WriteFile(filepath.Join(root, "Main.java"), src, 0600); err != nil {
		t.Fatal(err)
	}
	// Some JRE images include javac and jartool without the ct.sym file
	// needed for --release. In those images verify the host's class version.
	release := 21
	args := []string{"--module", "jdk.compiler/com.sun.tools.javac.Main", "-proc:none"}
	if _, err := os.Stat(filepath.Join(filepath.Dir(java), "..", "lib", "ct.sym")); err == nil {
		args = append(args, "--release", "8")
		release = 8
	}
	t.Logf("JDK 21 targeting Java %d", release)
	run(append(args, "-d", "classes", "Main.java")...)
	run("--module", "jdk.jartool/sun.tools.jar.Main", "--create", "--file", "app.jar", "--date=2000-01-01T00:00:00Z", "--main-class", "Main", "-C", "classes", ".")
	jarFixtureOK(t, filepath.Join(root, "app.jar"), "Main", release, 1)
}

// Method handles may legally precede their target in the constant pool.
// Validate both references before inspecting the target name.
func TestJarForwardReferenceValidation(t *testing.T) {
	for _, index := range []byte{0, 1, 2, 3, 4, 255} {
		data := []byte{0, 3, 15, 5, 0, 2, 10, 0, 1, 0, index}
		r := &jarClassReader{source: bytes.NewReader(data), left: int64(len(data))}
		budget := int64(4096)
		if _, err := readJarPool(r, 61, &budget); err == nil {
			t.Errorf("accepted malformed name reference %d", index)
		}
	}
}
