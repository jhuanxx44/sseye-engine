#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)

usage() {
  echo "usage: $0 --self-test | --mitmdump /absolute/path/to/mitmdump" >&2
  exit 64
}

[ "$#" -ge 1 ] || usage
case "$1" in
  --self-test)
    [ "$#" -eq 1 ] || usage
    set -- --self-test
    ;;
  --mitmdump)
    [ "$#" -eq 2 ] || usage
    case "$2" in /*) ;; *) echo "error: mitmdump path must be absolute" >&2; exit 2;; esac
    [ -x "$2" ] || { echo "error: mitmdump is not executable: $2" >&2; exit 2; }
    set -- --mitmdump "$2"
    ;;
  *) usage ;;
esac

cd "$ROOT"
PYTHONPATH="$ROOT${PYTHONPATH:+:$PYTHONPATH}" python3 "$SCRIPT_DIR/run_transport_matrix.py" "$@"
