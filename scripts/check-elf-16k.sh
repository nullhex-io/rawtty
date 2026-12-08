#!/usr/bin/env bash
set -euo pipefail

# Verify Android 16 KB page-size ELF LOAD segment alignment (>= 0x4000 / 16384 bytes).
SO_PATH="${1:?Usage: $0 <path/to/librawtty_core.so>}"

if [ ! -f "$SO_PATH" ]; then
  echo "ERROR: shared library not found: $SO_PATH" >&2
  exit 1
fi

READELF=""
if command -v readelf >/dev/null 2>&1; then
  READELF="readelf"
elif command -v llvm-readelf >/dev/null 2>&1; then
  READELF="llvm-readelf"
else
  # Fallback to Android NDK llvm-readelf if ANDROID_HOME is set
  CANDIDATE="$(find "${ANDROID_HOME:-$HOME/sdks/android}/ndk" -name llvm-readelf -type f 2>/dev/null | head -n 1 || true)"
  if [ -n "$CANDIDATE" ]; then
    READELF="$CANDIDATE"
  fi
fi

if [ -z "$READELF" ]; then
  echo "ERROR: neither readelf nor llvm-readelf found" >&2
  exit 1
fi

echo "Checking ELF LOAD alignments in $SO_PATH using $READELF ..."
OUTPUT="$("$READELF" -lW "$SO_PATH")"
echo "$OUTPUT" | grep -E 'Type|LOAD'

LOAD_LINES="$(echo "$OUTPUT" | awk '$1 == "LOAD" { print $NF }')"
if [ -z "$LOAD_LINES" ]; then
  echo "ERROR: no LOAD program headers found in $SO_PATH" >&2
  exit 1
fi

FAIL=0
while IFS= read -r align_hex; do
  align_dec=$((align_hex))
  if [ "$align_dec" -lt 16384 ]; then
    echo "FAIL: LOAD segment alignment $align_hex ($align_dec bytes) < 0x4000 (16384 bytes)" >&2
    FAIL=1
  else
    echo "OK: LOAD segment alignment $align_hex ($align_dec bytes)"
  fi
done <<< "$LOAD_LINES"

if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
echo "PASS: all LOAD segments in $SO_PATH are >= 16 KB aligned."
