#!/bin/sh

set -eu

PINNED_VERSION="12.2.3"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MANIFEST="$SCRIPT_DIR/artifacts.json"

usage() {
  echo "usage: $0 [--manifest PATH] ARTIFACT" >&2
  exit 64
}

if [ "${1:-}" = "--manifest" ]; then
  [ "$#" -ge 3 ] || usage
  MANIFEST=$2
  shift 2
fi

[ "$#" -eq 1 ] || usage
ARTIFACT=$1

[ -f "$MANIFEST" ] || {
  echo "error: artifact manifest not found: $MANIFEST" >&2
  exit 2
}
[ -f "$ARTIFACT" ] || {
  echo "error: artifact not found: $ARTIFACT" >&2
  exit 2
}

FILENAME=$(basename -- "$ARTIFACT")

record=$(python3 - "$MANIFEST" "$FILENAME" "$PINNED_VERSION" <<'PY'
import json
import re
import sys
from urllib.parse import urlparse

manifest_path, filename, pinned_version = sys.argv[1:]
try:
    with open(manifest_path, "r", encoding="utf-8") as handle:
        manifest = json.load(handle)
except (OSError, json.JSONDecodeError) as error:
    raise SystemExit(f"error: invalid artifact manifest: {error}")

version = manifest.get("artifact_version")
if version != pinned_version:
    raise SystemExit(
        f"error: manifest version {version!r} does not match pinned {pinned_version}"
    )
if "latest" in manifest_path.lower() or "latest" in json.dumps(manifest).lower():
    raise SystemExit("error: floating 'latest' artifact references are forbidden")

matches = [item for item in manifest.get("artifacts", []) if item.get("filename") == filename]
if len(matches) != 1:
    raise SystemExit(f"error: expected exactly one manifest record for {filename!r}")

item = matches[0]
url = item.get("url", "")
parsed = urlparse(url)
expected_prefix = f"/{pinned_version}/"
if (
    parsed.scheme != "https"
    or parsed.netloc != "downloads.mitmproxy.org"
    or not parsed.path.startswith(expected_prefix)
    or parsed.path.rsplit("/", 1)[-1] != filename
):
    raise SystemExit(f"error: untrusted or unpinned artifact URL: {url!r}")

sha256 = item.get("sha256")
if sha256 is None or item.get("verification_status") == "unknown":
    raise SystemExit(f"error: SHA-256 is unknown for {filename}; artifact is blocked")
if not re.fullmatch(r"[0-9a-f]{64}", sha256):
    raise SystemExit(f"error: invalid SHA-256 in manifest for {filename}")

print(sha256)
PY
) || exit $?

if command -v shasum >/dev/null 2>&1; then
  actual=$(shasum -a 256 "$ARTIFACT" | awk '{print $1}')
elif command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$ARTIFACT" | awk '{print $1}')
else
  echo "error: neither shasum nor sha256sum is available" >&2
  exit 2
fi

if [ "$actual" != "$record" ]; then
  echo "error: SHA-256 mismatch for $FILENAME" >&2
  echo "expected: $record" >&2
  echo "actual:   $actual" >&2
  exit 1
fi

echo "verified: $FILENAME ($PINNED_VERSION, sha256=$actual)"
