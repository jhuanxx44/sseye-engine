#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
RUNNER="$ROOT/scripts/security-corpus/run.sh"
FAKE_SOURCE="$ROOT/sidecar/tests/e2e/fake_mitmdump.py"
TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-security-corpus-test.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM

FAKE="$TMP_DIR/mitmdump"
cp "$FAKE_SOURCE" "$FAKE"
chmod 700 "$FAKE"

"$RUNNER" --mitmdump "$FAKE" --label fake

# Prove that the boundary assertion fails closed without printing the value.
PYTHONPATH="$ROOT${PYTHONPATH:+:$PYTHONPATH}" python3 - <<'PY'
from sidecar.tests.security_corpus.run_security_corpus import SECRETS, assert_boundary
try:
    assert_boundary("harness-self-test", SECRETS["cookie"].encode())
except AssertionError as error:
    assert "cookie" in str(error)
else:
    raise AssertionError("corpus boundary assertion accepted plaintext")
PY
echo "ok: security corpus harness rejects plaintext"

if [ -z "${SSEYE_REAL_MITMDUMP:-}" ]; then
  echo "SKIP: verified real mitmdump corpus (set SSEYE_REAL_MITMDUMP to an absolute 12.2.3 executable)"
  exit 0
fi
case "$SSEYE_REAL_MITMDUMP" in /*) ;; *) echo "error: SSEYE_REAL_MITMDUMP must be absolute" >&2; exit 2 ;; esac
"$RUNNER" --mitmdump "$SSEYE_REAL_MITMDUMP" --label real
