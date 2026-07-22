#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
RUNNER="$ROOT/scripts/transport-matrix/run.sh"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-transport-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

"$RUNNER" --self-test >"$TMP_DIR/self-test.json"
python3 - "$TMP_DIR/self-test.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    result = json.load(handle)
assert result["status"] == "self-test-passed"
assert result["network_or_trust_modified"] is False
PY
echo "ok: Node 20/curl HTTP2/SSL CLI transport configuration self-test"

if [ -z "${SSEYE_REAL_MITMDUMP:-}" ]; then
  echo "SKIP: real TLS/H2 matrix (set SSEYE_REAL_MITMDUMP to an absolute verified mitmdump 12.2.3 executable)"
  exit 0
fi

case "$SSEYE_REAL_MITMDUMP" in /*) ;; *) echo "error: SSEYE_REAL_MITMDUMP must be absolute" >&2; exit 2;; esac
"$RUNNER" --mitmdump "$SSEYE_REAL_MITMDUMP" >"$TMP_DIR/result.json"
python3 - "$TMP_DIR/result.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    result = json.load(handle)
assert result["status"] == "passed"
assert result["system_trust_modified"] is False
assert result["http3"] == "not-tested"
assert {case["client_to_proxy"] for case in result["cases"]} == {"TLS/http/1.1", "TLS/h2"}
assert {case["proxy_to_upstream"] for case in result["cases"]} == {"TLS/http/1.1", "TLS/h2"}
assert all(case["request_byte_equal"] and case["response_byte_equal"] for case in result["cases"])
PY
echo "ok: real mitmdump 12.2.3 TLS/H1+H2 matrix"
