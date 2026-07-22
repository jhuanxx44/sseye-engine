#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
RUNNER="$ROOT/scripts/transport-edges/run.sh"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-transport-edges-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

"$RUNNER" --self-test >"$TMP_DIR/self-test.json"
python3 - "$TMP_DIR/self-test.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    result = json.load(handle)
assert result["status"] == "self-test-passed"
assert result["network_scope"] == "loopback-only"
assert result["system_proxy_modified"] is False
assert result["system_trust_modified"] is False
assert result["ca_installed"] is False
PY
echo "ok: transport edge harness self-test (no binary/network/trust mutation)"

if [ -z "${SSEYE_REAL_MITMDUMP:-}" ]; then
  echo "SKIP: real transport edge E2E (set SSEYE_REAL_MITMDUMP to an absolute verified mitmdump 12.2.3 executable)"
  exit 0
fi

case "$SSEYE_REAL_MITMDUMP" in /*) ;; *) echo "error: SSEYE_REAL_MITMDUMP must be absolute" >&2; exit 2;; esac
"$RUNNER" --mitmdump "$SSEYE_REAL_MITMDUMP" >"$TMP_DIR/result.json"
python3 - "$TMP_DIR/result.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    result = json.load(handle)
assert result["status"] == "passed"
assert result["mitmdump_version_verified"] == "12.2.3"
assert result["network_scope"] == "loopback-only"
assert result["system_proxy_modified"] is False
assert result["system_trust_modified"] is False
assert result["ca_installed"] is False
cases = {case["case"]: case for case in result["cases"]}
for name in ("gzip", "clean-eof", "pending-eof"):
    case = cases[name]
    assert case["request_method_path_body_equal"]
    assert case["non_sensitive_request_headers_equal"]
    assert case["end_to_end_response_headers_equal"]
    assert case["client_entity_bytes_equal"] and case["client_business_result_equal"]
    assert case["ipc_observation_business_bytes_equal"]
    assert case["network_chunks_observed"] >= 1
assert cases["gzip"]["content_encoding"] == ["gzip"]
assert cases["gzip"]["sse"]["provider_finish_seen"] is True
assert cases["clean-eof"]["host_completion_classification"] == "unknown"
assert cases["clean-eof"]["sse"]["pending_bytes"] == 0
assert cases["pending-eof"]["host_completion_classification"] == "truncated"
assert cases["pending-eof"]["sse"]["pending_bytes"] > 0
assert cases["cancel"]["flow_error_category"] == "cancelled"
assert cases["cancel"]["flow_end_reason"] == "cancelled"
assert cases["cancel"]["no_orphan_listener_or_socket"]
assert cases["runtime-sidecar-crash"]["host_classification"] == "ipc_disconnected"
assert cases["runtime-sidecar-crash"]["flow_end_fabricated"] is False
assert cases["runtime-sidecar-crash"]["host_harness_survived"]
PY
echo "ok: real mitmdump 12.2.3 gzip/cancel/EOF/crash transport edges"
