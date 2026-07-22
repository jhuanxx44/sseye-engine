#!/bin/sh

set -eu

PINNED_MITMDUMP_VERSION="12.2.3"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)

skip_or_fail() {
  message=$1
  if [ "${SSEYE_SDK_SMOKE_REQUIRE:-0}" = "1" ]; then
    echo "error: $message" >&2
    exit 2
  fi
  echo "SKIP: $message" >&2
  exit 77
}

[ "${SSEYE_SDK_SMOKE_INSTALL:-0}" = "1" ] || \
  skip_or_fail "SDK smoke downloads pinned dependencies; explicitly set SSEYE_SDK_SMOKE_INSTALL=1"

[ -n "${SSEYE_MITMDUMP:-}" ] || \
  skip_or_fail "set SSEYE_MITMDUMP to the absolute path of verified mitmdump 12.2.3"
[ "${SSEYE_MITMDUMP#/}" != "$SSEYE_MITMDUMP" ] || {
  echo "error: SSEYE_MITMDUMP must be an absolute path" >&2
  exit 2
}
[ -x "$SSEYE_MITMDUMP" ] || {
  echo "error: SSEYE_MITMDUMP is not executable: $SSEYE_MITMDUMP" >&2
  exit 2
}
command -v python3 >/dev/null 2>&1 || skip_or_fail "python3 is required"
command -v node >/dev/null 2>&1 || skip_or_fail "Node.js is required"
command -v npm >/dev/null 2>&1 || skip_or_fail "npm is required"

VERSION_OUTPUT=$($SSEYE_MITMDUMP --version 2>&1) || {
  echo "error: failed to execute SSEYE_MITMDUMP --version" >&2
  exit 2
}
printf '%s\n' "$VERSION_OUTPUT" | python3 -c '
import re, sys
if re.search(r"(?im)^mitmproxy:\s*12\.2\.3(?:\s|$)", sys.stdin.read()) is None:
    raise SystemExit("error: SSEYE_MITMDUMP must report pinned Mitmproxy 12.2.3")
'

TEMPORARY=$(mktemp -d "${TMPDIR:-/tmp}/sseye-sdk-smoke.XXXXXX")
cleanup() {
  rm -rf "$TEMPORARY"
}
trap cleanup EXIT HUP INT TERM

python3 -m venv "$TEMPORARY/venv"
"$TEMPORARY/venv/bin/python" -m pip install \
  --disable-pip-version-check --no-input --requirement "$SCRIPT_DIR/requirements.txt"

mkdir "$TEMPORARY/node"
cp "$SCRIPT_DIR/package.json" "$TEMPORARY/node/package.json"
cp "$SCRIPT_DIR/node_openai.mjs" "$SCRIPT_DIR/node_anthropic.mjs" "$TEMPORARY/node/"
(cd "$TEMPORARY/node" && npm install --ignore-scripts --no-audit --no-fund)

cd "$REPOSITORY_ROOT"
PYTHONPATH="$REPOSITORY_ROOT${PYTHONPATH:+:$PYTHONPATH}" \
  "$TEMPORARY/venv/bin/python" "$SCRIPT_DIR/run_sdk_smoke.py" \
    --mitmdump "$SSEYE_MITMDUMP" \
    --python "$TEMPORARY/venv/bin/python" \
    --node "$(command -v node)" \
    --node-client-dir "$TEMPORARY/node"
