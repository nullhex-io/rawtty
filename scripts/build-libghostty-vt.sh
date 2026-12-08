#!/usr/bin/env bash
set -euo pipefail

# Build or fetch static libghostty-vt artifacts for linux, android, or ios.
# Reads pinned version, Zig version, and SHA-256 digests from third_party/libghostty-vt/VERSION.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION_FILE="$ROOT_DIR/third_party/libghostty-vt/VERSION"
# shellcheck source=/dev/null
source "$VERSION_FILE"

TARGET="${1:-linux}"
CACHE_DIR="${RAWTTY_CACHE_DIR:-$HOME/.cache/rawtty}"
OUT_BASE="$ROOT_DIR/third_party/libghostty-vt/out"
PINNED_NDK_VERSION="27.2.12479018"

mkdir -p "$CACHE_DIR" "$OUT_BASE"

verify_sha256() {
  local file="$1"
  local expected="$2"
  local actual
  if command -v sha256sum >/dev/null 2>&1; then
    actual="$(sha256sum "$file" | awk '{print $1}')"
  else
    actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  fi
  if [ "$actual" != "$expected" ]; then
    echo "ERROR: SHA-256 mismatch for $file (removing corrupted cached file)" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    rm -f "$file"
    exit 1
  fi
}

fetch_and_verify() {
  local filename="$1"
  local expected_sha="$2"
  local dest="$CACHE_DIR/$filename"
  if [ ! -f "$dest" ]; then
    echo "Downloading $BASE_URL/$filename ..."
    curl -fsSL -o "${dest}.tmp" "$BASE_URL/$filename"
    mv "${dest}.tmp" "$dest"
  fi
  verify_sha256 "$dest" "$expected_sha"
}

find_zig() {
  if [ -n "${ZIG_BIN:-}" ] && [ -x "$ZIG_BIN" ]; then
    echo "$ZIG_BIN"
    return
  fi
  if [ -x "$HOME/sdks/zig-$ZIG_VERSION/zig" ]; then
    echo "$HOME/sdks/zig-$ZIG_VERSION/zig"
    return
  fi
  if command -v zig >/dev/null 2>&1; then
    command -v zig
    return
  fi
  echo "ERROR: zig $ZIG_VERSION not found (set ZIG_BIN or install to ~/sdks/zig-$ZIG_VERSION)" >&2
  exit 1
}

build_zig_static() {
  local zig_target="$1"
  local out_dir="$2"
  shift 2
  local extra_flags=("$@")

  local zig_bin
  zig_bin="$(find_zig)"
  local actual_zig
  actual_zig="$("$zig_bin" version)"
  if [ "$actual_zig" != "$ZIG_VERSION" ]; then
    echo "ERROR: pinned Zig version is $ZIG_VERSION, found $actual_zig at $zig_bin" >&2
    exit 1
  fi

  fetch_and_verify "$SRC_TARBALL" "$SRC_SHA256"
  fetch_and_verify "$DEPS_TARBALL" "$DEPS_SHA256"

  local work_dir
  work_dir="$(mktemp -d "$CACHE_DIR/work-${TARGET}.XXXXXX")"
  WORK_DIR_CLEANUP="$work_dir"
  trap 'rm -rf "${WORK_DIR_CLEANUP:-}"' EXIT
  tar -xzf "$CACHE_DIR/$SRC_TARBALL" -C "$work_dir"
  tar -xzf "$CACHE_DIR/$DEPS_TARBALL" -C "$work_dir"
  local src_dir="$work_dir/libghostty-vt-$LIBGHOSTTY_VT_VERSION"
  local deps_dir="$work_dir/libghostty-vt-$LIBGHOSTTY_VT_VERSION-deps"

  local prefix_dir="$work_dir/zig-out"
  local zig_global_cache="$work_dir/zig-global-cache"
  local zig_local_cache="$work_dir/zig-local-cache"
  rm -rf "$out_dir/include"
  mkdir -p "$prefix_dir" "$zig_global_cache" "$zig_local_cache" "$out_dir/lib" "$out_dir/include"

  echo "Building static libghostty-vt $LIBGHOSTTY_VT_VERSION for $zig_target ..."
  (
    cd "$src_dir"
    ZIG_GLOBAL_CACHE_DIR="$zig_global_cache" \
    ZIG_LOCAL_CACHE_DIR="$zig_local_cache" \
    "$zig_bin" build \
      --system "$deps_dir" \
      --prefix "$prefix_dir" \
      -Demit-lib-vt=true \
      -Demit-exe=false \
      -Doptimize=ReleaseFast \
      -Dcpu=baseline \
      -Dtarget="$zig_target" \
      "${extra_flags[@]}"
  )

  if [ -f "$prefix_dir/lib/libghostty-vt.a" ]; then
    cp "$prefix_dir/lib/libghostty-vt.a" "$out_dir/lib/libghostty-vt.a"
  elif [ -f "$prefix_dir/lib/libghostty-vt-static.a" ]; then
    cp "$prefix_dir/lib/libghostty-vt-static.a" "$out_dir/lib/libghostty-vt.a"
  else
    echo "ERROR: static archive not found under $prefix_dir/lib:" >&2
    ls -la "$prefix_dir/lib" >&2 || true
    exit 1
  fi

  cp -R "$src_dir/include/." "$out_dir/include/"
  echo "Built $out_dir/lib/libghostty-vt.a ($(du -h "$out_dir/lib/libghostty-vt.a" | awk '{print $1}'))"
}

case "$TARGET" in
  linux)
    build_zig_static "x86_64-linux-gnu" "$OUT_BASE/linux-x86_64"
    ;;
  android)
    export ANDROID_HOME="${ANDROID_HOME:-$HOME/sdks/android}"
    if [ -z "${ANDROID_NDK_HOME:-}" ]; then
      if [ -d "$ANDROID_HOME/ndk/$PINNED_NDK_VERSION" ]; then
        export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$PINNED_NDK_VERSION"
      else
        echo "ERROR: pinned Android NDK $PINNED_NDK_VERSION not found under $ANDROID_HOME/ndk" >&2
        exit 1
      fi
    fi
    # Cross-compile for Android arm64 (API 26+) using Zig + Android NDK sysroot.
    # Use -Dsimd=false so libghostty-vt.a stays self-contained without extra libc++_shared coupling.
    build_zig_static "aarch64-linux-android.26" "$OUT_BASE/android-arm64" -Dsimd=false
    ;;
  ios)
    fetch_and_verify "$XCFRAMEWORK_ZIP" "$XCFRAMEWORK_SHA256"
    ios_out="$OUT_BASE/ios"
    rm -rf "$ios_out"
    mkdir -p "$ios_out"
    unzip -qo "$CACHE_DIR/$XCFRAMEWORK_ZIP" -d "$ios_out"
    echo "Extracted official libghostty-vt XCFramework to $ios_out"
    ;;
  all)
    "$0" linux
    "$0" android
    "$0" ios
    ;;
  *)
    echo "Usage: $0 {linux|android|ios|all}" >&2
    exit 1
    ;;
esac
