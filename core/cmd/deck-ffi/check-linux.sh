#!/bin/sh
# Linux x64 的真实动态加载 C ABI 回归；不读取业务文件，不接入主机或网络。
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
repo_dir=$(CDPATH= cd -- "$script_dir/../../.." && pwd -P)
case "$(uname -sm)" in 'Linux x86_64') ;; *) echo 'requires Linux x64' >&2; exit 2;; esac
for utility in readelf strings; do
 command -v "$utility" >/dev/null 2>&1 || { echo 'required ELF inspection utility is unavailable' >&2; exit 2; }
done
mkdir -p -- "$repo_dir/build/core-ffi"
work=$(mktemp -d "$repo_dir/build/core-ffi/check.XXXXXXXX")
sh "$script_dir/build.sh" linux-amd64 "$work"
"${CC:-cc}" -std=c11 -O2 -Wall -Wextra -Werror -pthread \
 "$script_dir/testdata/abi_check.c" -ldl -o "$work/abi-check"
"$work/abi-check" "$work/libReleaseDeckCore.so"
# -s -w 与 C -g0 应去掉 DWARF。只报告固定结果，不打印路径或二进制原文。
if readelf -S "$work/libReleaseDeckCore.so" | sed -n '/\.debug_/p' | head -n 1 | grep -q .; then
 echo 'unexpected debug sections' >&2; exit 3
fi
if strings "$work/libReleaseDeckCore.so" | grep -F "$repo_dir" >/dev/null; then
 echo 'unexpected absolute source path' >&2; exit 4
fi
printf '%s\n' 'ELF OK: no DWARF sections or absolute checkout path'
