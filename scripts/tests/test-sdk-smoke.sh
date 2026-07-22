#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
RUNNER="$REPOSITORY_ROOT/scripts/sdk-smoke/run.sh"

expect_status() {
  expected=$1
  shift
  set +e
  "$@" >/tmp/sseye-sdk-smoke-test.out 2>/tmp/sseye-sdk-smoke-test.err
  actual=$?
  set -e
  [ "$actual" -eq "$expected" ] || {
    echo "expected exit $expected, got $actual" >&2
    sed -n '1,80p' /tmp/sseye-sdk-smoke-test.err >&2
    exit 1
  }
  rm -f /tmp/sseye-sdk-smoke-test.out /tmp/sseye-sdk-smoke-test.err
}

expect_status 77 env -u SSEYE_SDK_SMOKE_INSTALL -u SSEYE_MITMDUMP "$RUNNER"
expect_status 2 env -u SSEYE_SDK_SMOKE_INSTALL -u SSEYE_MITMDUMP \
  SSEYE_SDK_SMOKE_REQUIRE=1 "$RUNNER"

grep -qx 'openai==2.46.0' "$REPOSITORY_ROOT/scripts/sdk-smoke/requirements.txt"
grep -qx 'anthropic==0.117.1' "$REPOSITORY_ROOT/scripts/sdk-smoke/requirements.txt"
grep -q '"openai": "6.48.0"' "$REPOSITORY_ROOT/scripts/sdk-smoke/package.json"
grep -q '"@anthropic-ai/sdk": "0.112.5"' "$REPOSITORY_ROOT/scripts/sdk-smoke/package.json"
grep -q '"undici": "7.28.0"' "$REPOSITORY_ROOT/scripts/sdk-smoke/package.json"

python3 -c '
import ast, pathlib, sys
for name in sys.argv[1:]:
    ast.parse(pathlib.Path(name).read_text(encoding="utf-8"), filename=name)
' \
  "$REPOSITORY_ROOT/scripts/sdk-smoke/run_sdk_smoke.py" \
  "$REPOSITORY_ROOT/scripts/sdk-smoke/python_openai.py" \
  "$REPOSITORY_ROOT/scripts/sdk-smoke/python_anthropic.py" \
  "$REPOSITORY_ROOT/scripts/sdk-smoke/target_probe_addon.py"
node --check "$REPOSITORY_ROOT/scripts/sdk-smoke/node_openai.mjs"
node --check "$REPOSITORY_ROOT/scripts/sdk-smoke/node_anthropic.mjs"

echo "sdk smoke harness tests passed"
