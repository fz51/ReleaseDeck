#!/bin/sh
# 只使用已安装的 Go/C 工具链、标准库与仓库内的 vendor 依赖。
set -eu
case $# in 1|2) ;; *) echo 'usage: build.sh TARGET [EMPTY_OUTPUT_DIRECTORY]' >&2; exit 2;; esac
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo_dir=$(CDPATH= cd -- "$script_dir/../../.." && pwd -P)
target=$1
mode=${BUILD_MODE:-c-shared}
case "$target" in
 linux-amd64) GOOS=linux; GOARCH=amd64; extension=so;;
 linux-arm64) GOOS=linux; GOARCH=arm64; extension=so; : "${CC:?set the installed aarch64 Linux C compiler}";;
 android-arm64) GOOS=android; GOARCH=arm64; extension=so; : "${CC:?set the installed NDK aarch64-linux-android21-clang}";;
 android-arm) GOOS=android; GOARCH=arm; GOARM=7; export GOARM; extension=so; : "${CC:?set the installed NDK armv7a-linux-androideabi21-clang}";;
 android-amd64) GOOS=android; GOARCH=amd64; extension=so; : "${CC:?set the installed NDK x86_64-linux-android21-clang}";;
 android-386) GOOS=android; GOARCH=386; extension=so; : "${CC:?set the installed NDK i686-linux-android21-clang}";;
 darwin-arm64) GOOS=darwin; GOARCH=arm64; extension=dylib; : "${CC:?set the installed Apple clang with SDK flags}";;
 darwin-amd64) GOOS=darwin; GOARCH=amd64; extension=dylib; : "${CC:?set the installed Apple clang with SDK flags}";;
 ios-arm64) GOOS=ios; GOARCH=arm64; extension=a; mode=c-archive; : "${CC:?set Apple clang and iphoneos/simulator SDK target flags}";;
 ios-amd64) GOOS=ios; GOARCH=amd64; extension=a; mode=c-archive; : "${CC:?set Apple clang and iphonesimulator SDK target flags}";;
 *) echo 'unsupported target' >&2; exit 2;;
esac
case "$mode" in c-shared) ;; c-archive) extension=a;; *) echo 'unsupported build mode' >&2; exit 2;; esac
output=${2:-"$repo_dir/build/core-ffi/$target"}
mkdir -p -- "$output"
output=$(CDPATH= cd -- "$output" && pwd -P)
if [ -e "$output/libReleaseDeckCore.$extension" ] || [ -L "$output/libReleaseDeckCore.$extension" ] ||
   [ -e "$output/libReleaseDeckCore.h" ] || [ -L "$output/libReleaseDeckCore.h" ]; then
 echo 'choose a fresh output directory; existing artifacts are not replaced' >&2
 exit 2
fi
GO=${GO:-"$repo_dir/build/go-sdk/go/bin/go"}
: "${CC:=cc}"
# 不把本机源码路径塞进 CGO_CFLAGS：-trimpath 已替换 Go/cgo 源文件路径。
: "${CGO_CFLAGS:=-O2 -g0}"
export GOOS GOARCH CC CGO_CFLAGS
export CGO_ENABLED=1 GOTOOLCHAIN=local GOENV=off GOPROXY=off GONOPROXY=none GOSUMDB=sum.golang.org GOWORK=off
export GOFLAGS=-buildvcs=false
"$GO" -C "$repo_dir/core" build -mod=vendor -trimpath -buildmode="$mode" \
 -ldflags='-s -w -buildid=' -o "$output/libReleaseDeckCore.$extension" ./cmd/deck-ffi
