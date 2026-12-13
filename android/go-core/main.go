// Bridge between the Android Gradle plugin and the NDK. Run from core/.
// Only validated native libraries enter Gradle's generated jniLibs tree.
package main

import (
	"debug/buildinfo"
	"debug/elf"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
)

const library = "libReleaseDeckCore.so"

type target struct {
	abi, arch, triple string
	machine           elf.Machine
	class             elf.Class
}

var targets = map[string]target{
	"android-arm":   {"armeabi-v7a", "arm", "armv7a-linux-androideabi", elf.EM_ARM, elf.ELFCLASS32},
	"android-arm64": {"arm64-v8a", "arm64", "aarch64-linux-android", elf.EM_AARCH64, elf.ELFCLASS64},
	"android-x64":   {"x86_64", "amd64", "x86_64-linux-android", elf.EM_X86_64, elf.ELFCLASS64},
	"android-x86":   {"x86", "386", "i686-linux-android", elf.EM_386, elf.ELFCLASS32},
}

func selectTargets(platforms string, emulators bool) ([]target, error) {
	if emulators {
		platforms += ",android-x86,android-x64"
	}
	var list []target
	seen := map[string]bool{}
	for _, p := range strings.Split(platforms, ",") {
		t, ok := targets[p]
		if !ok {
			return nil, fmt.Errorf("unknown Flutter target %q", p)
		}
		if !seen[p] {
			list = append(list, t)
			seen[p] = true
		}
	}
	return list, nil
}

func compiler(ndk, host string) (string, error) {
	if !filepath.IsAbs(ndk) || strings.ContainsAny(ndk, "\"\n\r") {
		return "", errors.New("expected an absolute Android NDK path")
	}
	tag := host + "-x86_64"
	exe := "clang"
	switch host {
	case "windows":
		exe += ".exe"
	case "linux", "darwin": // The macOS universal tools also use darwin-x86_64.
	default:
		return "", fmt.Errorf("unsupported NDK host %s", host)
	}
	return filepath.Join(ndk, "toolchains", "llvm", "prebuilt", tag, "bin", exe), nil
}

func (t target) build(clang string, api int, out string) *exec.Cmd {
	// Direct --target is cross-platform, including on Windows where the named
	// compiler wrappers are .cmd scripts. Go parses CC as a quoted argument list.
	goTool := filepath.Join(runtime.GOROOT(), "bin", "go")
	if runtime.GOOS == "windows" {
		goTool += ".exe"
	}
	cmd := exec.Command(goTool, "build", "-buildmode=c-shared", "-trimpath", "-buildvcs=false", "-mod=vendor",
		"-ldflags=-s -w -buildid= -extldflags=-Wl,-soname,"+library+",-z,max-page-size=16384",
		"-o", out, "./cmd/deck-ffi")
	cmd.Env = append(os.Environ(), "GOOS=android", "GOARCH="+t.arch, "CGO_ENABLED=1",
		"GOENV=off", "GOFLAGS=", "GOPROXY=off", "GONOPROXY=none", "GOSUMDB=sum.golang.org", "GOWORK=off", "GOTOOLCHAIN=local",
		fmt.Sprintf("CC=\"%s\" --target=%s%d", clang, t.triple, api))
	if t.arch == "arm" {
		cmd.Env = append(cmd.Env, "GOARM=7")
	}
	cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
	return cmd
}

func (t target) verifyExports(symbols []elf.Symbol) error {
	for _, name := range []string{"RDHandle", "RDTransform"} {
		found := false
		for _, s := range symbols {
			if s.Name == name && s.Section != elf.SHN_UNDEF && elf.ST_TYPE(s.Info) == elf.STT_FUNC &&
				elf.ST_BIND(s.Info) == elf.STB_GLOBAL && elf.ST_VISIBILITY(s.Other) == elf.STV_DEFAULT {
				found = true
				break
			}
		}
		if !found {
			return fmt.Errorf("%s: missing exported %s", t.abi, name)
		}
	}
	return nil
}

func (t target) verify(path string) error {
	file, err := elf.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	if file.Type != elf.ET_DYN || file.Data != elf.ELFDATA2LSB || file.Class != t.class || file.Machine != t.machine {
		return fmt.Errorf("%s: unexpected ELF type or ABI", t.abi)
	}
	symbols, err := file.DynamicSymbols()
	if err != nil {
		return err
	}
	if err := t.verifyExports(symbols); err != nil {
		return err
	}
	// Android and Linux share ELF machine IDs. A Linux build must not pass.
	info, err := buildinfo.ReadFile(path)
	if err != nil {
		return err
	}
	settings := map[string]string{}
	for _, s := range info.Settings {
		settings[s.Key] = s.Value
	}
	if info.Path != "releasedeck/core/cmd/deck-ffi" || settings["GOOS"] != "android" ||
		settings["GOARCH"] != t.arch || settings["CGO_ENABLED"] != "1" || settings["-buildmode"] != "c-shared" {
		return fmt.Errorf("%s: expected Android cgo deck-ffi built in c-shared mode", t.abi)
	}
	return nil
}

func run(ndk, output, platforms string, api int, emulators bool) error {
	if api < 21 {
		return errors.New("the Go core requires Android API 21 or later")
	}
	if !filepath.IsAbs(output) || filepath.Base(output) != "jniLibs" {
		return errors.New("expected generated jniLibs directory")
	}
	list, err := selectTargets(platforms, emulators)
	if err != nil {
		return err
	}
	clang, err := compiler(ndk, runtime.GOOS)
	if err != nil {
		return err
	}
	if st, err := os.Stat(clang); err != nil || !st.Mode().IsRegular() {
		return fmt.Errorf("install the configured Android NDK, compiler not found at %s", clang)
	}
	if err := os.MkdirAll(output, 0755); err != nil {
		return err
	}
	// Keep cgo headers and partially built ABIs outside Gradle's input directory.
	tmp, err := os.MkdirTemp(filepath.Dir(output), ".go-core-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	for _, t := range list {
		path := filepath.Join(tmp, t.abi, library)
		if err := os.Mkdir(filepath.Dir(path), 0755); err != nil {
			return err
		}
		fmt.Printf("ReleaseDeck core: %s, API %d, %s\n", t.abi, api, runtime.Version())
		if err := t.build(clang, api, path).Run(); err != nil {
			return fmt.Errorf("build %s: %w", t.abi, err)
		}
		if err := t.verify(path); err != nil {
			return fmt.Errorf("verify %s: %w", t.abi, err)
		}
	}
	// A previous universal build must not leave other ABIs in an ABI-specific APK.
	for _, t := range targets {
		if err := os.Remove(filepath.Join(output, t.abi, library)); err != nil && !os.IsNotExist(err) {
			return err
		}
	}
	for _, t := range list {
		dest := filepath.Join(output, t.abi, library)
		if err := os.MkdirAll(filepath.Dir(dest), 0755); err != nil {
			return err
		}
		if err := os.Rename(filepath.Join(tmp, t.abi, library), dest); err != nil {
			return err
		}
	}
	return nil
}

func main() {
	ndk := flag.String("ndk", "", "Android NDK directory")
	output := flag.String("output", "", "generated jniLibs directory")
	platforms := flag.String("platforms", "", "Flutter target-platform list")
	api := flag.Int("api", 0, "application minSdkVersion")
	emulators := flag.Bool("emulators", false, "include Flutter debug emulator ABIs")
	flag.Parse()
	if err := run(*ndk, *output, *platforms, *api, *emulators); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
