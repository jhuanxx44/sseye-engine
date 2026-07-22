#!/usr/bin/env python3
"""Local-only deterministic upstream for OpenAI and Anthropic streaming E2E tests."""

from __future__ import annotations

import hashlib
import json
import threading
import time
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit


REPOSITORY_ROOT = Path(__file__).resolve().parents[3]


def fixture_bytes(path: str) -> bytes:
    """Return the exact client-visible SSE entity for a supported endpoint."""
    endpoint = urlsplit(path).path
    if endpoint == "/v1/responses":
        return (REPOSITORY_ROOT / "fixtures/openai/responses-stream.sse").read_bytes()
    if endpoint == "/v1/messages":
        events = json.loads(
            (REPOSITORY_ROOT / "fixtures/anthropic/messages-stream.json").read_text(
                encoding="utf-8"
            )
        )
        return b"".join(
            (
                f"event: {item['event']}\n"
                f"data: {json.dumps(item['data'], ensure_ascii=False, separators=(',', ':'))}\n\n"
            ).encode("utf-8")
            for item in events
        )
    raise KeyError(endpoint)


def fixture_chunks(path: str) -> list[bytes]:
    """Split only at SSE dispatch boundaries while retaining every byte."""
    payload = fixture_bytes(path)
    chunks: list[bytes] = []
    offset = 0
    while True:
        boundary = payload.find(b"\n\n", offset)
        if boundary < 0:
            if offset < len(payload):
                chunks.append(payload[offset:])
            break
        boundary += 2
        chunks.append(payload[offset:boundary])
        offset = boundary
    return chunks


@dataclass(frozen=True)
class UpstreamRecord:
    endpoint: str
    request_byte_count: int
    request_sha256: str
    response_byte_count: int
    response_sha256: str


class SyntheticUpstream:
    """Threaded loopback HTTP server with approximately 100 ms SSE spacing."""

    def __init__(self, *, chunk_interval_seconds: float = 0.1) -> None:
        self._interval = chunk_interval_seconds
        self._records: list[UpstreamRecord] = []
        self._record_lock = threading.Lock()
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self) -> None:  # noqa: N802 - stdlib hook name
                try:
                    chunks = fixture_chunks(self.path)
                except KeyError:
                    self.send_error(404)
                    return
                content_length = int(self.headers.get("Content-Length", "0"))
                request_body = self.rfile.read(content_length)
                response_body = b"".join(chunks)
                endpoint = urlsplit(self.path).path
                with owner._record_lock:
                    owner._records.append(
                        UpstreamRecord(
                            endpoint=endpoint,
                            request_byte_count=len(request_body),
                            request_sha256=hashlib.sha256(request_body).hexdigest(),
                            response_byte_count=len(response_body),
                            response_sha256=hashlib.sha256(response_body).hexdigest(),
                        )
                    )
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Content-Length", str(len(response_body)))
                self.end_headers()
                for index, chunk in enumerate(chunks):
                    if index:
                        time.sleep(owner._interval)
                    self.wfile.write(chunk)
                    self.wfile.flush()

            def log_message(self, format: str, *args: Any) -> None:
                # Never echo request targets or headers into test logs.
                return

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = threading.Thread(
            target=self._server.serve_forever,
            name="sseye-synthetic-upstream",
            daemon=True,
        )

    @property
    def port(self) -> int:
        return int(self._server.server_address[1])

    @property
    def records(self) -> list[UpstreamRecord]:
        with self._record_lock:
            return list(self._records)

    def start(self) -> None:
        self._thread.start()

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=2)

    def __enter__(self) -> "SyntheticUpstream":
        self.start()
        return self

    def __exit__(self, *unused: object) -> None:
        self.close()


if __name__ == "__main__":
    # A small manual mode is useful when inspecting fixture timing with curl.
    with SyntheticUpstream() as server:
        print(json.dumps({"ready": True, "listen": f"127.0.0.1:{server.port}"}), flush=True)
        try:
            threading.Event().wait()
        except KeyboardInterrupt:
            pass
