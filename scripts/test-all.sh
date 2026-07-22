#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

run() {
  label=$1
  shift
  printf '\n==> %s\n' "$label"
  "$@"
}

cd "$REPOSITORY_ROOT"
run "Swift package tests" swift test
if [ "${SSEYE_FULL_DURATION_GATES:-0}" = "1" ]; then
  run "10-minute pipeline/MainActor gate" env SSEYE_LONG_STREAM_SECONDS=600 \
    swift test --filter gatedSlowStreamKeepsMainActorResponsiveAndMemoryBounded
  export SSEYE_LONGSTREAM_DURATION_SECONDS=600
fi
run "Python sidecar unit tests" env "PYTHONPATH=$REPOSITORY_ROOT${PYTHONPATH:+:$PYTHONPATH}" \
  python3 -m unittest discover -s sidecar/tests -t .
run "Python measurement helper tests" env "PYTHONPATH=$REPOSITORY_ROOT${PYTHONPATH:+:$PYTHONPATH}" \
  python3 -m unittest discover -s scripts/tests -p 'test_*.py'
run "Pinned artifact verification tests" "$SCRIPT_DIR/tests/test-verify-artifacts.sh"
run "SDK smoke harness tests" "$SCRIPT_DIR/tests/test-sdk-smoke.sh"
run "TLS/H2 transport matrix (real when SSEYE_REAL_MITMDUMP is set)" \
  "$SCRIPT_DIR/tests/test-transport-matrix.sh"
run "Transport edge matrix (real when SSEYE_REAL_MITMDUMP is set)" \
  "$SCRIPT_DIR/tests/test-transport-edges.sh"
run "Long-stream benchmark self-test (real when SSEYE_REAL_MITMDUMP is set)" \
  "$SCRIPT_DIR/tests/test-longstream-benchmark.sh"
run "Repository secret scan" python3 "$SCRIPT_DIR/scan-secrets.py"
run "Six-class secret corpus (real when SSEYE_REAL_MITMDUMP is set)" \
  "$SCRIPT_DIR/tests/test-security-corpus.sh"
run "Synthetic sidecar E2E (fake; real when SSEYE_REAL_MITMDUMP is set)" \
  "$SCRIPT_DIR/tests/test-synthetic-e2e.sh"

printf '\nAll SSEye automated test gates passed.\n'
