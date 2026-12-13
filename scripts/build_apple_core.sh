#!/bin/bash
# Called by the Runner build phase, before linking. Compatible with macOS Bash 3.2.
set -euo pipefail
set -f

fail() { echo "error: ReleaseDeck Go core: $*" >&2; exit 1; }

case "${PLATFORM_NAME:-}" in
  macosx)
    goos=darwin
    deployment=${MACOSX_DEPLOYMENT_TARGET:-}
    minimum=13
    target=macos$deployment
    ;;
  iphoneos|iphonesimulator)
    goos=ios
    deployment=${IPHONEOS_DEPLOYMENT_TARGET:-}
    minimum=12
    target=ios$deployment
    if [[ $PLATFORM_NAME == iphonesimulator ]]; then target+=-simulator; fi
    ;;
  *) fail "unknown Apple platform" ;;
esac
# Revisit both floors before allowing another Go release (go.dev/wiki/MinimumRequirements).
[[ $deployment =~ ^([1-9][0-9]?)(\.[0-9]+){0,2}$ ]] &&
  (( BASH_REMATCH[1] >= minimum )) || fail "$PLATFORM_NAME requires deployment target $minimum.0 or later"
[[ ${DERIVED_FILE_DIR:-} == /* && ${SRCROOT:-} == /* ]] || fail "missing Xcode build directories"
cd "$SRCROOT/../core"
[[ -f go.mod && -d cmd/deck-ffi ]] || fail "missing core/cmd/deck-ffi"

# Xcode launched from Finder may not include the system Go installer or Homebrew.
export PATH="$PATH:/usr/local/go/bin:/opt/homebrew/bin:/usr/local/bin"
go_bin=${RELEASEDECK_GO:-go}
command -v "$go_bin" >/dev/null || fail "install Go 1.24–1.27 or set RELEASEDECK_GO"
export GOTOOLCHAIN=local GOENV=off GOWORK=off GOPROXY=off GOSUMDB=sum.golang.org GONOPROXY=none GOFLAGS=
unset CC CXX FC GOAMD64 GOARM64 CGO_CPPFLAGS CGO_CFLAGS CGO_LDFLAGS
version=$("$go_bin" env GOVERSION)
[[ $version =~ ^go1\.2[4-7](\.[0-9]+)?$ ]] || fail "unsupported Go version $version (expected 1.24–1.27)"

archs=(${ARCHS:-})
(( ${#archs[@]} > 0 )) || fail "no Xcode target architectures"
for arch in "${archs[@]}"; do
  case "$PLATFORM_NAME/$arch" in
    */arm64|macosx/x86_64|iphonesimulator/x86_64) ;;
    *) fail "unsupported target $PLATFORM_NAME/$arch" ;;
  esac
done

# Set the target on the compiler command itself: cgo probes and intermediate
# links need the same SDK and simulator/device ABI as the final C objects.
sdk=${SDKROOT:-}
if [[ $sdk != /* ]]; then sdk=$(xcrun --sdk "$PLATFORM_NAME" --show-sdk-path); fi
clang=$(xcrun --sdk "$PLATFORM_NAME" --find clang)
[[ $sdk == /* && $clang == /* && $sdk$clang != *\"* ]] || fail "invalid SDK or compiler path"
export CGO_ENABLED=1 CGO_CFLAGS="-O2 -g0 -fvisibility=default" GOOS="$goos" SDKROOT="$sdk"
mkdir -p "$DERIVED_FILE_DIR"
stage=$(mktemp -d "$DERIVED_FILE_DIR/deck-core.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
archives=()
for arch in "${archs[@]}"; do
  if [[ $arch == arm64 ]]; then export GOARCH=arm64; else export GOARCH=amd64; fi
  export CC="\"$clang\" -target $arch-apple-$target -isysroot \"$sdk\""
  archive="$stage/$arch.a"
  [[ ! -e $archive ]] || fail "duplicate target $arch"
  "$go_bin" build -trimpath -buildvcs=false -mod=vendor -buildmode=c-archive \
    -o "$archive" ./cmd/deck-ffi
  # Check defined external symbols in every slice, never undefined imports.
  xcrun nm -g -j -U "$archive" > "$stage/exports"
  for symbol in RDHandle RDTransform; do
    grep -Fxq "_$symbol" "$stage/exports" || fail "$arch archive does not export $symbol"
  done
  archives+=("$archive")
done

output=${archives[0]}
if (( ${#archives[@]} > 1 )); then
  output="$stage/universal.a"
  xcrun lipo -create "${archives[@]}" -output "$output"
fi
xcrun lipo "$output" -verify_arch "${archs[@]}"
mv -f "$output" "$DERIVED_FILE_DIR/libReleaseDeckCore.a"
