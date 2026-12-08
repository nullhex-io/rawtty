#!/usr/bin/env bash
set -euo pipefail

# Encrypts a rawtty-push-v1 alert using rust/rawtty-crypto and posts it to the deployed
# stateless relay-spike Cloudflare Worker. Use --corrupt to test fail-safe fallback alerts.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

RELAY=""
HANDLE=""
PUBKEY=""
DEVICE_ID=""
TERMINAL_ID="t7"
TITLE="rawtty"
BODY="Claude Code is Blocked"
STATUS="blocked"
CORRUPT=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --relay) RELAY="$2"; shift 2 ;;
    --handle) HANDLE="$2"; shift 2 ;;
    --pubkey) PUBKEY="$2"; shift 2 ;;
    --device-id) DEVICE_ID="$2"; shift 2 ;;
    --terminal-id) TERMINAL_ID="$2"; shift 2 ;;
    --title) TITLE="$2"; shift 2 ;;
    --body) BODY="$2"; shift 2 ;;
    --status) STATUS="$2"; shift 2 ;;
    --corrupt) CORRUPT=1; shift 1 ;;
    *) echo "Unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$RELAY" ] || [ -z "$HANDLE" ]; then
  echo "Usage: $0 --relay <url> --handle <sealed> --pubkey <b64url> --device-id <id> [--terminal-id t7] [--title rawtty] [--body '...'] [--status blocked] [--corrupt]" >&2
  exit 2
fi

if [ "$CORRUPT" -eq 1 ]; then
  # Valid base64url push-v1 envelope (90 bytes -> 120 chars) with version 0x01 and invalid AEAD tag
  # so the relay accepts and dispatches it, exercising the on-device AEAD failure fallback.
  CIPHERTEXT="$(python3 -c 'import base64; raw=bytes([1])+bytes(range(1,90)); print(base64.urlsafe_b64encode(raw).rstrip(b"=").decode())')"
else
  if [ -z "$PUBKEY" ] || [ -z "$DEVICE_ID" ]; then
    echo "ERROR: --pubkey and --device-id are required unless --corrupt is set" >&2
    exit 2
  fi
  CIPHERTEXT="$(cargo run --quiet --manifest-path "$ROOT_DIR/rust/Cargo.toml" -p rawtty-crypto -- \
    encrypt \
    --pubkey "$PUBKEY" \
    --device-id "$DEVICE_ID" \
    --terminal-id "$TERMINAL_ID" \
    --title "$TITLE" \
    --body "$BODY" \
    --status "$STATUS")"
fi

RELAY="${RELAY%/}"
PAYLOAD="$(python3 -c 'import json, sys; print(json.dumps({"handle": sys.argv[1], "ciphertext": sys.argv[2]}))' "$HANDLE" "$CIPHERTEXT")"

curl --fail-with-body -i -sS -X POST "$RELAY/v1/push" \
  -H "Content-Type: application/json" \
  --data-binary "$PAYLOAD"
echo
