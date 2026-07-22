#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)

usage() {
  echo "usage: $0 --mitmdump /absolute/path [--label fake|real]" >&2
  exit 2
}

MITMDUMP=
LABEL=corpus
while [ "$#" -gt 0 ]; do
  case "$1" in
    --mitmdump) [ "$#" -ge 2 ] || usage; MITMDUMP=$2; shift 2 ;;
    --label) [ "$#" -ge 2 ] || usage; LABEL=$2; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$MITMDUMP" ] || usage
case "$MITMDUMP" in /*) ;; *) echo "error: mitmdump path must be absolute" >&2; exit 2 ;; esac

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-security-corpus.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM
ARTIFACT="$TMP_DIR/$LABEL-artifact.json"
RESULT="$TMP_DIR/$LABEL-result.json"

cd "$ROOT"
PYTHONPATH="$ROOT${PYTHONPATH:+:$PYTHONPATH}" \
  python3 sidecar/tests/security_corpus/run_security_corpus.py \
  --mitmdump "$MITMDUMP" --output "$ARTIFACT" >"$RESULT"
python3 - "$RESULT" <<'PY'
import json
import sys
with open(sys.argv[1], encoding="utf-8") as handle:
    result = json.load(handle)
assert result["status"] == "passed"
assert len(result["categories"]) == 6
assert result["client_payload_preserved"] is True
PY
SSEYE_SECRET_CORPUS_ARTIFACT="$ARTIFACT" swift test --filter SecretCorpusTests
echo "ok: $LABEL six-category sidecar -> IPC/log -> domain/UI/error corpus"
