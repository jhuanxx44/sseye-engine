#!/bin/sh

set -eu

PINNED_VERSION="12.2.3"
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

usage() {
  echo "usage: $0 --mitmdump /absolute/path/to/mitmdump" >&2
  exit 64
}

[ "$#" -eq 2 ] && [ "$1" = "--mitmdump" ] || usage
MITMDUMP=$2
[ "${MITMDUMP#/}" != "$MITMDUMP" ] || {
  echo "error: mitmdump path must be absolute" >&2
  exit 2
}
[ -x "$MITMDUMP" ] || {
  echo "error: mitmdump is not executable: $MITMDUMP" >&2
  exit 2
}

VERSION_OUTPUT=$($MITMDUMP --version 2>&1) || {
  echo "error: failed to execute mitmdump --version" >&2
  exit 2
}
printf '%s\n' "$VERSION_OUTPUT" | python3 -c '
import re, sys
text = sys.stdin.read()
if re.search(r"(?im)^mitmproxy:\s*12\.2\.3(?:\s|$)", text) is None:
    raise SystemExit("error: mitmdump must report pinned Mitmproxy 12.2.3")
' || exit $?

cd "$REPOSITORY_ROOT"
PYTHONPATH="$REPOSITORY_ROOT${PYTHONPATH:+:$PYTHONPATH}" \
  python3 -m sidecar.tests.e2e.run_synthetic_e2e --mitmdump "$MITMDUMP"
