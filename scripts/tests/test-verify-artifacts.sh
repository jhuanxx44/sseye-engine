#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
VERIFY="$SCRIPT_DIR/../verify-artifacts.sh"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-artifact-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

ARTIFACT="$TMP_DIR/mitmproxy-12.2.3-macos-test.tar.gz"
MANIFEST="$TMP_DIR/artifacts.json"
printf '%s' 'synthetic artifact bytes' > "$ARTIFACT"
SHA=$(shasum -a 256 "$ARTIFACT" | awk '{print $1}')

write_manifest() {
  version=$1
  sha_json=$2
  status=$3
  url_version=$4
  python3 - "$MANIFEST" "$version" "$sha_json" "$status" "$url_version" <<'PY'
import json
import sys

path, version, sha_json, status, url_version = sys.argv[1:]
sha256 = None if sha_json == "null" else sha_json
document = {
    "schema_version": 1,
    "artifact_version": version,
    "artifacts": [{
        "platform": "macos",
        "architecture": "test",
        "filename": "mitmproxy-12.2.3-macos-test.tar.gz",
        "url": (
            "https://downloads.mitmproxy.org/"
            f"{url_version}/mitmproxy-12.2.3-macos-test.tar.gz"
        ),
        "sha256": sha256,
        "verification_status": status,
    }],
}
with open(path, "w", encoding="utf-8") as handle:
    json.dump(document, handle)
PY
}

expect_failure() {
  label=$1
  shift
  if "$@" >"$TMP_DIR/stdout" 2>"$TMP_DIR/stderr"; then
    echo "not ok: $label unexpectedly succeeded" >&2
    exit 1
  fi
  echo "ok: $label"
}

write_manifest "12.2.3" "$SHA" "test-only" "12.2.3"
"$VERIFY" --manifest "$MANIFEST" "$ARTIFACT" >/dev/null
echo "ok: matching fixed-version checksum"

printf '%s' 'tampered' >> "$ARTIFACT"
expect_failure "checksum mismatch is rejected" "$VERIFY" --manifest "$MANIFEST" "$ARTIFACT"
printf '%s' 'synthetic artifact bytes' > "$ARTIFACT"

write_manifest "12.2.3" "null" "unknown" "12.2.3"
expect_failure "unknown checksum is blocked" "$VERIFY" --manifest "$MANIFEST" "$ARTIFACT"

write_manifest "latest" "$SHA" "test-only" "latest"
expect_failure "latest version is forbidden" "$VERIFY" --manifest "$MANIFEST" "$ARTIFACT"

echo "all artifact verification tests passed"
