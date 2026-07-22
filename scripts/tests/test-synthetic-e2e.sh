#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
RUNNER="$REPOSITORY_ROOT/scripts/run-synthetic-e2e.sh"
FAKE="$REPOSITORY_ROOT/sidecar/tests/e2e/fake_mitmdump.py"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-e2e-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

FAKE_EXECUTABLE="$TMP_DIR/mitmdump"
cp "$FAKE" "$FAKE_EXECUTABLE"
chmod 700 "$FAKE_EXECUTABLE"

PYTHONPATH="$REPOSITORY_ROOT${PYTHONPATH:+:$PYTHONPATH}" \
  "$RUNNER" --mitmdump "$FAKE_EXECUTABLE" >"$TMP_DIR/fake-result.json"
python3 - "$TMP_DIR/fake-result.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    result = json.load(handle)
assert result["status"] == "passed"
assert {case["endpoint"] for case in result["cases"]} == {"/v1/responses", "/v1/messages"}
assert all(case["client_first_byte_ms"] < 2000 for case in result["cases"])
assert all(case["upstream_requests"] == 2 for case in result["cases"])
PY
echo "ok: synthetic fake validates runner orchestration and assertions"

if [ -z "${SSEYE_REAL_MITMDUMP:-}" ]; then
  echo "SKIP: real mitmdump integration (set SSEYE_REAL_MITMDUMP to an absolute 12.2.3 executable)"
  exit 0
fi

case "$SSEYE_REAL_MITMDUMP" in
  /*) ;;
  *)
    echo "error: SSEYE_REAL_MITMDUMP must be absolute" >&2
    exit 2
    ;;
esac

"$RUNNER" --mitmdump "$SSEYE_REAL_MITMDUMP"
echo "ok: real mitmdump 12.2.3 synthetic integration"
