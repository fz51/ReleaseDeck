package main

import (
	"debug/elf"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

// Run offline: go test android/go-core/main.go android/go-core/main_test.go
const releasePlatforms = "android-arm,android-arm64,android-x64"

func TestFlutterTargets(t *testing.T) {
	for _, tt := range []struct {
		platforms string
		debug     bool
		abis      string
	}{
		{releasePlatforms, false, "armeabi-v7a,arm64-v8a,x86_64"},
		{"android-arm64", false, "arm64-v8a"},
		{"android-arm64", true, "arm64-v8a,x86,x86_64"},
		{releasePlatforms, true, "armeabi-v7a,arm64-v8a,x86_64,x86"},
		{"android-x86,android-x86", true, "x86,x86_64"},
	} {
		list, err := selectTargets(tt.platforms, tt.debug)
		if err != nil {
			t.Fatal(err)
		}
		var abis []string
		for _, a := range list {
			abis = append(abis, a.abi)
		}
		if strings.Join(abis, ",") != tt.abis {
			t.Fatal(abis)
		}
	}
	for _, bad := range []string{"", "arm64", "android-arm,", "../lib", "android-arm64,unknown"} {
		if _, err := selectTargets(bad, false); err == nil {
			t.Fatalf("accepted %q", bad)
		}
	}
}

func TestCgoParameters(t *testing.T) {
	for _, tt := range []struct {
		platform, arch, triple string
		machine                elf.Machine
		class                  elf.Class
	}{
		{"android-arm", "arm", "armv7a-linux-androideabi21", elf.EM_ARM, elf.ELFCLASS32},
		{"android-arm64", "arm64", "aarch64-linux-android21", elf.EM_AARCH64, elf.ELFCLASS64},
		{"android-x86", "386", "i686-linux-android21", elf.EM_386, elf.ELFCLASS32},
		{"android-x64", "amd64", "x86_64-linux-android21", elf.EM_X86_64, elf.ELFCLASS64},
	} {
		a := targets[tt.platform]
		if a.machine != tt.machine || a.class != tt.class {
			t.Fatalf("%#v", a)
		}
		for _, host := range []string{"linux", "windows", "darwin"} {
			clang, err := compiler(filepath.Join(t.TempDir(), "Android NDK"), host)
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(clang, host+"-x86_64") || strings.HasSuffix(clang, ".exe") != (host == "windows") {
				t.Fatal(clang)
			}
			cmd := a.build(clang, 21, library)
			for _, arg := range []string{"-trimpath", "-buildmode=c-shared", "-mod=vendor", "-o", library, "./cmd/deck-ffi"} {
				if !slices.Contains(cmd.Args, arg) {
					t.Fatal(cmd.Args)
				}
			}
			env := map[string]string{}
			for _, kv := range cmd.Environ() {
				k, v, _ := strings.Cut(kv, "=")
				env[k] = v
			}
			if env["GOARCH"] != tt.arch || env["GOOS"] != "android" || env["CGO_ENABLED"] != "1" ||
				env["CC"] != "\""+clang+"\" --target="+tt.triple ||
				tt.arch == "arm" && env["GOARM"] != "7" || env["GOPROXY"] != "off" ||
				env["GONOPROXY"] != "none" || env["GOSUMDB"] != "sum.golang.org" || env["GOENV"] != "off" || env["GOFLAGS"] != "" {
				t.Fatalf("unexpected Android toolchain for %s", tt.platform)
			}
		}
		t.Log(tt.platform, a.abi, tt.arch, tt.triple)
	}
}

func TestRequireBothExportedFunctions(t *testing.T) {
	info := elf.ST_INFO(elf.STB_GLOBAL, elf.STT_FUNC)
	symbols := []elf.Symbol{{Name: "RDHandle", Info: info, Section: 1}, {Name: "RDTransform", Info: info, Section: 1}}
	target := targets["android-arm64"]
	if err := target.verifyExports(symbols); err != nil {
		t.Fatal(err)
	}
	for i, fn := range symbols {
		for _, bad := range []elf.Symbol{
			{Name: fn.Name + "Suffix", Info: info, Section: 1},
			{Name: fn.Name, Info: info, Section: elf.SHN_UNDEF},
			{Name: fn.Name, Info: info, Section: 1, Other: uint8(elf.STV_HIDDEN)},
			{Name: fn.Name, Info: elf.ST_INFO(elf.STB_LOCAL, elf.STT_FUNC), Section: 1},
			{Name: fn.Name, Info: elf.ST_INFO(elf.STB_GLOBAL, elf.STT_OBJECT), Section: 1},
		} {
			if err := target.verifyExports([]elf.Symbol{symbols[1-i], bad}); err == nil || !strings.Contains(err.Error(), fn.Name) {
				t.Fatalf("bad %s export accepted: %#v", fn.Name, bad)
			}
		}
	}
}

func TestMissingNDKAndInvalidAPIStopBeforePublishing(t *testing.T) {
	root := t.TempDir()
	output := filepath.Join(root, "jniLibs")
	for _, api := range []int{19, 21} {
		err := run(root, output, releasePlatforms, api, false)
		if err == nil {
			t.Fatal("missing NDK accepted")
		}
		t.Log(err)
	}
	if _, err := os.Stat(output); !os.IsNotExist(err) {
		t.Fatal("unexpected output")
	}
	path := filepath.Join(root, library)
	if err := os.WriteFile(path, []byte("RDHandle"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := targets["android-arm64"].verify(path); err == nil {
		t.Fatal("accepted malformed ELF")
	}
}

// Ask the actual Go toolchain to resolve the core and plan all cgo commands.
// -n prints the plan only. This does not exercise NDK compilation or linking.
func TestGoBuildPlan(t *testing.T) {
	t.Chdir("../../core")
	root := t.TempDir()
	cc, err := compiler(filepath.Join(root, "NDK path"), runtime.GOOS)
	if err != nil {
		t.Fatal(err)
	}
	for _, target := range targets {
		out := filepath.Join(root, target.abi, library)
		cmd := target.build(cc, 21, out)
		cmd.Args = slices.Insert(cmd.Args, 2, "-n")
		cmd.Stdout, cmd.Stderr = nil, nil
		plan, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("plan %s: %v: %s", target.abi, err, plan)
		}
		for _, want := range []string{"--target=" + target.triple + "21", "-buildmode=c-shared",
			"GOOS=android", "GOARCH=" + target.arch, "CGO_ENABLED=1", "releasedeck/core/cmd/deck-ffi"} {
			if !strings.Contains(string(plan), want) {
				t.Fatalf("plan for %s lacks %s", target.abi, want)
			}
		}
		if _, err := os.Stat(out); !os.IsNotExist(err) {
			t.Fatal("dry run wrote a library")
		}
		t.Log(runtime.Version(), target.abi, "Go build plan only")
	}
}

func TestRejectLinuxCoreWithRealExport(t *testing.T) {
	if runtime.GOOS != "linux" || runtime.GOARCH != "amd64" {
		t.Skip("requires a Linux x64 host compiler")
	}
	path := filepath.Join(t.TempDir(), library)
	goTool := filepath.Join(runtime.GOROOT(), "bin", "go")
	cmd := exec.Command(goTool, "-C", "../../core", "build", "-buildmode=c-shared", "-trimpath", "-buildvcs=false", "-mod=vendor",
		"-ldflags=-s -w -buildid= -extldflags=-Wl,-soname,"+library+",-z,max-page-size=16384", "-o", path, "./cmd/deck-ffi")
	cmd.Env = append(os.Environ(), "GOOS=linux", "GOARCH=amd64", "CGO_ENABLED=1", "GOENV=off", "GOFLAGS=",
		"GOPROXY=off", "GONOPROXY=none", "GOSUMDB=sum.golang.org", "GOWORK=off", "GOTOOLCHAIN=local")
	if output, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("%v: %s", err, output)
	}
	for _, tt := range []struct{ platform, reason string }{
		{"android-arm64", "unexpected ELF type or ABI"},
		{"android-x64", "expected Android cgo deck-ffi"},
	} {
		err := targets[tt.platform].verify(path)
		if err == nil || !strings.Contains(err.Error(), tt.reason) {
			t.Fatalf("%s: %v", tt.platform, err)
		}
		t.Log(err)
	}
}

func TestNDKIntegration(t *testing.T) {
	ndk := os.Getenv("ANDROID_NDK_HOME")
	if ndk == "" {
		t.Skip("set ANDROID_NDK_HOME to run the real cgo/NDK build")
	}
	t.Chdir("../../core")
	output := filepath.Join(t.TempDir(), "jniLibs")
	if err := run(ndk, output, releasePlatforms, 21, true); err != nil {
		t.Fatal(err)
	}
	for _, a := range targets {
		if err := a.verify(filepath.Join(output, a.abi, library)); err != nil {
			t.Fatal(err)
		}
	}
	if err := run(ndk, output, "android-arm64", 21, false); err != nil {
		t.Fatal(err)
	}
	var files []string
	err := filepath.WalkDir(output, func(path string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			files = append(files, path)
		}
		return err
	})
	if err != nil || !slices.Equal(files, []string{filepath.Join(output, "arm64-v8a", library)}) {
		t.Fatal(files, err)
	}
}
