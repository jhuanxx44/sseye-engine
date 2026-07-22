#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
RUNNER="$ROOT/scripts/longstream-benchmark/run.py"
DURATION=${SSEYE_LONGSTREAM_DURATION_SECONDS:-1.2}
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-longstream-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

python3 -m py_compile "$RUNNER"

if "$RUNNER" --mitmdump relative/mitmdump --duration-seconds 1 >/dev/null 2>&1; then
  echo "not ok: relative mitmdump path unexpectedly accepted" >&2
  exit 1
fi
if "$RUNNER" --mitmdump /missing/mitmdump --duration-seconds 0.1 >/dev/null 2>&1; then
  echo "not ok: invalid duration unexpectedly accepted" >&2
  exit 1
fi

if [ -z "${SSEYE_REAL_MITMDUMP:-}" ]; then
  echo "SKIP: real longstream self-test (set SSEYE_REAL_MITMDUMP to an absolute verified mitmdump 12.2.3 executable)"
  exit 0
fi

case "$SSEYE_REAL_MITMDUMP" in /*) ;; *) echo "error: SSEYE_REAL_MITMDUMP must be absolute" >&2; exit 2;; esac

"$RUNNER" \
  --mitmdump "$SSEYE_REAL_MITMDUMP" \
  --duration-seconds "$DURATION" \
  --chunk-interval-ms 100 \
  --resource-sample-interval-seconds 0.2 \
  --output "$TMP_DIR/result.json"

python3 - "$TMP_DIR/result.json" "$DURATION" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    result = json.load(handle)
assert result["status"] == "passed"
assert result["scope"]["mitmproxy_version"] == "12.2.3"
assert result["scope"]["duration_requested_seconds"] == float(sys.argv[2])
assert result["direct"]["itl"]["count"] > 0
assert result["proxied"]["itl"]["count"] > 0
assert result["ipc"]["response_chunk_count"] > 0
assert result["ipc"]["dropped_total_observed"] == 0
assert result["ipc"]["sequence_gaps"] == []
assert result["payload"]["direct_proxy_upstream_equal"] is True
assert result["ipc"]["payload_equals_upstream"] is True
assert len(result["sidecar_resources"]["samples_raw"]) >= 2
assert result["cleanup"]["process_gone"] is True
assert result["cleanup"]["socket_removed"] is True
assert result["cleanup"]["listen_port_closed"] is True
PY

echo "ok: real mitmdump 12.2.3 longstream self-test"
