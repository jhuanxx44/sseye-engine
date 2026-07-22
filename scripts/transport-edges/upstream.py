#!/usr/bin/env python3
"""Loopback-only synthetic upstream for transport edge evidence."""

from __future__ import annotations

import argparse
import base64
import gzip
import json
import signal
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit


PLAIN_SSE = (
    b'event: response.output_text.delta\n'
    b'data: {"type":"response.output_text.delta","delta":"gzip-visible"}\n\n'
    b'event: response.completed\n'
    b'data: {"type":"response.completed","response":{"usage":{"input_tokens":3,"output_tokens":2}}}\n\n'
)
CLEAN_EOF_SSE = (
    b'event: response.output_text.delta\n'
    b'data: {"type":"response.output_text.delta","delta":"clean-eof"}\n\n'
)
PENDING_EOF_SSE = (
    b'event: response.output_text.delta\n'
    b'data: {"type":"response.output_text.delta","delta":"pending-eof"}'
)
CANCEL_CHUNK = (
    b'event: response.output_text.delta\n'
    b'data: {"type":"response.output_text.delta","delta":"cancel-chunk"}\n\n'
)
CRASH_CHUNK = (
    b'event: response.output_text.delta\n'
    b'data: {"type":"response.output_text.delta","delta":"crash-chunk"}\n\n'
)


class State:
    def __init__(self, records_path: Path) -> None:
        self.records_path = records_path
        self.lock = threading.Lock()

    def record(self, value: dict[str, object]) -> None:
        line = json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n"
        with self.lock:
            with self.records_path.open("a", encoding="utf-8") as handle:
                handle.write(line)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "SSEyeSynthetic/1"
    sys_version = ""

    def do_POST(self) -> None:  # noqa: N802 - stdlib hook
        parsed = urlsplit(self.path)
        query = parse_qs(parsed.query)
        case = query.get("case", [""])[0]
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        state: State = self.server.state  # type: ignore[attr-defined]
        state.record(
            {
                "kind": "request",
                "case": case,
                "method": self.command,
                "path": self.path,
                "body_base64": base64.b64encode(body).decode("ascii"),
                "headers": [[name.lower(), value] for name, value in self.headers.items()],
            }
        )
        if parsed.path != "/v1/responses":
            self.send_error(404)
            return
        if case == "gzip":
            self._fixed(gzip.compress(PLAIN_SSE, mtime=0), encoding="gzip")
        elif case == "clean-eof":
            self._fixed(CLEAN_EOF_SSE)
        elif case == "pending-eof":
            self._fixed(PENDING_EOF_SSE)
        elif case == "cancel":
            self._slow_stream(case, CANCEL_CHUNK)
        elif case == "crash":
            self._slow_stream(case, CRASH_CHUNK)
        else:
            self.send_error(400)

    def _headers(self, *, length: int | None = None, encoding: str | None = None) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Synthetic-Response", "transport-edge-v1")
        if encoding is not None:
            self.send_header("Content-Encoding", encoding)
        if length is not None:
            self.send_header("Content-Length", str(length))
        else:
            self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()

    def _fixed(self, payload: bytes, *, encoding: str | None = None) -> None:
        self._headers(length=len(payload), encoding=encoding)
        self.wfile.write(payload)
        self.wfile.flush()

    def _slow_stream(self, case: str, chunk: bytes) -> None:
        self._headers()
        disconnected = False
        count = 0
        try:
            for count in range(1, 401):
                framed = f"{len(chunk):x}\r\n".encode("ascii") + chunk + b"\r\n"
                self.wfile.write(framed)
                self.wfile.flush()
                time.sleep(0.025)
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, OSError):
            disconnected = True
        finally:
            state: State = self.server.state  # type: ignore[attr-defined]
            state.record(
                {"kind": "stream_end", "case": case, "chunks_attempted": count, "downstream_disconnected": disconnected}
            )

    def log_message(self, format: str, *args: object) -> None:
        return


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--records", type=Path, required=True)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.state = State(args.records)  # type: ignore[attr-defined]
    server.daemon_threads = True
    signal.signal(signal.SIGTERM, lambda *_: threading.Thread(target=server.shutdown, daemon=True).start())
    print(json.dumps({"type": "ready", "port": args.port}), flush=True)
    try:
        server.serve_forever(poll_interval=0.05)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
