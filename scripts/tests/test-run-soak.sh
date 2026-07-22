#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-soak-script-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

"$SCRIPT_DIR/../run-soak.sh" --iterations 2 --output "$TMP_DIR/report.json"
python3 - "$TMP_DIR/report.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    report = json.load(handle)
assert report["status"] == "passed"
assert report["iterations"] == 2
assert report["parser_fixture_runs"] == 4
assert report["provider_fixture_runs"] == 4
assert report["failures"] == 0
assert report["process_wall_seconds"] >= 0
PY

if "$SCRIPT_DIR/../run-soak.sh" --iterations 0 >/dev/null 2>&1; then
  echo "not ok: zero soak iterations unexpectedly accepted" >&2
  exit 1
fi
echo "ok: fixture soak report and argument validation"
