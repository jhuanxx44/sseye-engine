#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
ITERATIONS=1000
OUTPUT=-

usage() {
  echo "usage: $0 [--iterations POSITIVE_INTEGER] [--output PATH|-]" >&2
  exit 64
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --iterations) [ "$#" -ge 2 ] || usage; ITERATIONS=$2; shift 2 ;;
    --output) [ "$#" -ge 2 ] || usage; OUTPUT=$2; shift 2 ;;
    *) usage ;;
  esac
done
case "$ITERATIONS" in *[!0-9]*|'') usage ;; esac
[ "$ITERATIONS" -gt 0 ] || usage

command -v swiftc >/dev/null 2>&1 || {
  echo "error: swiftc is required for the fixture soak" >&2
  exit 2
}
command -v python3 >/dev/null 2>&1 || {
  echo "error: python3 is required to format the soak report" >&2
  exit 2
}

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sseye-soak.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT HUP INT TERM
RUNNER_SOURCE="$TMP_DIR/main.swift"
RUNNER="$TMP_DIR/sseye-fixture-soak"
TIME_LOG="$TMP_DIR/time.log"
RUNNER_JSON="$TMP_DIR/runner.json"

cat >"$RUNNER_SOURCE" <<'SWIFT'
import Foundation

enum SoakFailure: Error {
    case invalidArguments
    case invalidFixture(String)
}

func load(_ root: URL, _ path: String) throws -> Data {
    try Data(contentsOf: root.appendingPathComponent(path))
}

func anthropicEvents(_ data: Data) throws -> [(String, UInt64, SSEEvent)] {
    guard let records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
        throw SoakFailure.invalidFixture("anthropic records")
    }
    return try records.map { record in
        guard let id = record["id"] as? String,
              let chunk = (record["chunk"] as? NSNumber)?.uint64Value,
              let name = record["event"] as? String,
              let payload = record["data"] else {
            throw SoakFailure.invalidFixture("anthropic record fields")
        }
        let encoded = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return (id, chunk, SSEEvent(event: name, data: String(decoding: encoded, as: UTF8.self), lastEventID: ""))
    }
}

guard CommandLine.arguments.count == 3, let iterations = Int(CommandLine.arguments[1]), iterations > 0 else {
    throw SoakFailure.invalidArguments
}
let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
let standardSSE = try load(root, "fixtures/sse/whatwg-standard.sse")
let openAIRequest = try load(root, "fixtures/openai/responses-request.json")
let openAIStream = try load(root, "fixtures/openai/responses-stream.sse")
let anthropicRequest = try load(root, "fixtures/anthropic/messages-request.json")
let anthropicRecords = try anthropicEvents(load(root, "fixtures/anthropic/messages-stream.json"))

let started = ContinuousClock.now
var parserEvents = 0
var providerEvents = 0
for _ in 0..<iterations {
    var standardParser = SSEParser()
    parserEvents += try standardParser.append(standardSSE).count
    guard try standardParser.finish() == .complete else {
        throw SoakFailure.invalidFixture("WHATWG fixture unexpectedly truncated")
    }

    var openAIParser = SSEParser()
    let openAIEvents = try openAIParser.append(openAIStream)
    guard try openAIParser.finish() == .complete else {
        throw SoakFailure.invalidFixture("OpenAI fixture unexpectedly truncated")
    }
    var openAI = OpenAIResponsesAdapter()
    _ = try openAI.parseRequest(openAIRequest, headers: ["Authorization": "Bearer sk-test-redacted"])
    for event in openAIEvents {
        providerEvents += try openAI.consume(event).events.count
    }
    guard openAI.latestUsage != nil else { throw SoakFailure.invalidFixture("OpenAI usage missing") }

    var anthropic = AnthropicMessagesAdapter()
    _ = try AnthropicMessagesAdapter.parseRequest(redactedBody: anthropicRequest)
    for (id, chunk, event) in anthropicRecords {
        providerEvents += try anthropic.normalize(event, rawEventID: id, chunkSequence: chunk).count
    }
    guard anthropic.currentUsage != nil else { throw SoakFailure.invalidFixture("Anthropic usage missing") }
}
let elapsed = started.duration(to: .now)
let components = elapsed.components
let wallSeconds = Double(components.seconds) + Double(components.attoseconds) / 1.0e18
let result: [String: Any] = [
    "iterations": iterations,
    "parser_fixture_runs": iterations * 2,
    "provider_fixture_runs": iterations * 2,
    "parser_events": parserEvents,
    "provider_events": providerEvents,
    "runner_wall_seconds": wallSeconds,
    "failures": 0,
]
let output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
FileHandle.standardOutput.write(output)
FileHandle.standardOutput.write(Data("\n".utf8))
SWIFT

SOURCES=$(find "$REPOSITORY_ROOT/Sources/SSEyeCore" -type f -name '*.swift' -print | sort)
# shellcheck disable=SC2086 -- source paths are repository-controlled and contain no spaces.
swiftc -swift-version 6 -O -o "$RUNNER" $SOURCES "$RUNNER_SOURCE"

START_NS=$(python3 -c 'import time; print(time.monotonic_ns())')
set +e
/usr/bin/time -l "$RUNNER" "$ITERATIONS" "$REPOSITORY_ROOT" >"$RUNNER_JSON" 2>"$TIME_LOG"
STATUS=$?
set -e
END_NS=$(python3 -c 'import time; print(time.monotonic_ns())')

python3 - "$RUNNER_JSON" "$TIME_LOG" "$START_NS" "$END_NS" "$STATUS" "$OUTPUT" <<'PY'
import json
import pathlib
import re
import sys

runner_path, time_path, start_ns, end_ns, status, output = sys.argv[1:]
status_code = int(status)
try:
    runner = json.loads(pathlib.Path(runner_path).read_text(encoding="utf-8"))
except (OSError, json.JSONDecodeError):
    runner = {"iterations": None, "failures": 1}
time_text = pathlib.Path(time_path).read_text(encoding="utf-8", errors="replace")
rss_match = re.search(r"(?m)^\s*(\d+)\s+maximum resident set size\s*$", time_text)
report = {
    "schema_version": 1,
    "status": "passed" if status_code == 0 and runner.get("failures") == 0 else "failed",
    **runner,
    "process_wall_seconds": round((int(end_ns) - int(start_ns)) / 1_000_000_000, 6),
    "maximum_resident_set_bytes": int(rss_match.group(1)) if rss_match else None,
    "rss_measurement": "macOS /usr/bin/time -l" if rss_match else "unavailable",
    "exit_code": status_code,
}
encoded = json.dumps(report, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
if output == "-":
    sys.stdout.write(encoded)
else:
    destination = pathlib.Path(output)
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(encoded, encoding="utf-8")
if status_code != 0:
    safe_tail = "\n".join(time_text.splitlines()[-20:])
    print(f"soak runner failed (exit {status_code})\n{safe_tail}", file=sys.stderr)
raise SystemExit(0 if report["status"] == "passed" else 1)
PY
