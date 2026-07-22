#!/usr/bin/env python3
"""Run the six-category credential corpus through the sidecar observation boundary.

The HTTP response intentionally places the error/log credential in an SSE comment.
That exercises response-copy and log redaction without claiming that arbitrary prompt
or response content is a credential. The client-visible bytes remain unchanged.
"""

from __future__ import annotations

import argparse
import http.client
import json
import os
import secrets
import socket
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

from sidecar.addon.sseye_addon import SSEyeAddon
from sidecar.protocol import FrameDecoder, encode_frame
from sidecar.redaction import REDACTED, redact_text
from sidecar.tests.e2e.run_synthetic_e2e import IPCReader, reserve_port, wait_until_port_closed


ROOT = Path(__file__).resolve().parents[3]
ADDON = ROOT / "sidecar/addon/sseye_addon.py"
SECRETS = {
    "authorization_bearer": "corpus-auth-21a9",
    "x_api_key": "corpus-xkey-32b8",
    "cookie": "corpus-cookie-43c7",
    "signed_query": "corpus-signature-54d6",
    "nested_json_credential": "corpus-nested-65e5",
    "error_log_credential": "corpus-error-76f4",
}


class CorpusUpstream:
    def __init__(self) -> None:
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length", "0"))
                self.rfile.read(length)
                body = (
                    f": Authorization: Bearer {SECRETS['error_log_credential']}\n"
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"safe\"}\n\n"
                    "data: {\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":1,\"output_tokens\":1,\"total_tokens\":2}}}\n\n"
                ).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                self.wfile.flush()
                owner.client_body = body

            def log_message(self, format: str, *args: Any) -> None:
                return

        self.client_body = b""
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    @property
    def port(self) -> int:
        return int(self.server.server_address[1])

    def __enter__(self) -> "CorpusUpstream":
        self.thread.start()
        return self

    def __exit__(self, *unused: object) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)


class _Headers(dict[str, str]):
    @property
    def fields(self) -> list[tuple[bytes, bytes]]:
        return [(key.encode(), value.encode()) for key, value in self.items()]


class _Sink:
    def __init__(self) -> None:
        self.messages: list[dict[str, Any]] = []

    def emit(self, message: dict[str, Any]) -> bool:
        # Round-trip the same length-prefixed framing used by the real IPC server.
        decoder = FrameDecoder()
        decoded = decoder.feed(encode_frame(message))
        if len(decoded) != 1:
            raise AssertionError("error probe IPC framing did not round-trip")
        self.messages.extend(decoded)
        return True


def error_probe() -> tuple[list[dict[str, Any]], str]:
    """Exercise production addon error/log redaction without a network dependency."""
    sink = _Sink()
    addon = SSEyeAddon(sink=sink, clock_ns=iter((900, 901, 902)).__next__)
    request = type(
        "Request",
        (),
        {
            "host": "api.openai.com",
            "path": "/v1/responses",
            "pretty_url": "https://api.openai.com/v1/responses",
            "method": "POST",
            "headers": _Headers({"Content-Type": "application/json"}),
        },
    )()
    flow = type(
        "Flow",
        (),
        {
            "id": "corpus-error-flow",
            "request": request,
            "server_conn": type("ServerConnection", (), {"address": ("api.openai.com", 443)})(),
            "error": type(
                "Error",
                (),
                {"msg": f"synthetic failure Authorization: Bearer {SECRETS['error_log_credential']}"},
            )(),
        },
    )()
    addon.requestheaders(flow)
    addon.error(flow)
    raw_log = f"sidecar error x-api-key={SECRETS['error_log_credential']}"
    return sink.messages, redact_text(raw_log)


def request(port: int) -> bytes:
    body = json.dumps(
        {
            "model": "gpt-corpus",
            "input": "synthetic non-secret content",
            "metadata": {"credentials": {"client_secret": SECRETS["nested_json_credential"]}},
        },
        separators=(",", ":"),
    ).encode()
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        connection.request(
            "POST",
            f"/v1/responses?x-amz-signature={SECRETS['signed_query']}&safe=visible",
            body=body,
            headers={
                "Host": "api.openai.com",
                "Authorization": f"Bearer {SECRETS['authorization_bearer']}",
                "x-api-key": SECRETS["x_api_key"],
                "Cookie": f"session={SECRETS['cookie']}",
                "Content-Type": "application/json",
            },
        )
        response = connection.getresponse()
        if response.status != 200:
            raise AssertionError(f"corpus request returned HTTP {response.status}")
        return response.read()
    finally:
        connection.close()


def assert_boundary(name: str, value: bytes) -> None:
    leaked = [category for category, secret in SECRETS.items() if secret.encode() in value]
    if leaked:
        raise AssertionError(f"plaintext credential reached {name}: categories={leaked}")


def assert_category_markers(messages: list[dict[str, Any]], redacted_log: str) -> None:
    request_start = next(message for message in messages if message.get("type") == "request_start")
    request_body = next(message for message in messages if message.get("type") == "request_body")
    response_chunk = next(message for message in messages if message.get("type") == "response_body_chunk")
    flow_error = next(message for message in messages if message.get("type") == "flow_error")
    headers = {name.lower(): value for name, value in request_start["headers"]}
    if headers.get("authorization") != REDACTED:
        raise AssertionError("Authorization/Bearer marker missing")
    if headers.get("x-api-key") != REDACTED:
        raise AssertionError("x-api-key marker missing")
    if headers.get("cookie") != REDACTED:
        raise AssertionError("cookie marker missing")
    if "%5BREDACTED%5D" not in request_start["url"]:
        raise AssertionError("signed query marker missing")
    if REDACTED not in request_body.get("payload_utf8", ""):
        raise AssertionError("nested JSON credential marker missing")
    if REDACTED not in response_chunk.get("payload_utf8", ""):
        raise AssertionError("response credential marker missing")
    if REDACTED not in flow_error.get("message", "") or REDACTED not in redacted_log:
        raise AssertionError("error/log credential marker missing")


def run(mitmdump: Path, output: Path) -> dict[str, Any]:
    with CorpusUpstream() as upstream, tempfile.TemporaryDirectory(prefix="sseye-corpus-") as tmp:
        listen_port = reserve_port()
        socket_path = Path(tmp) / "ipc.sock"
        log_path = Path(tmp) / "sidecar.log"
        nonce = secrets.token_hex(24)
        environment = os.environ.copy()
        environment.update(
            {
                "SSEYE_IPC_SOCKET": str(socket_path),
                "SSEYE_IPC_NONCE": nonce,
                "SSEYE_MITMPROXY_VERSION": "12.2.3",
                "SSEYE_CAPTURE_MODE": "reverse",
                "SSEYE_LISTEN_ADDRESS": f"127.0.0.1:{listen_port}",
            }
        )
        command = [
            str(mitmdump), "--listen-host", "127.0.0.1", "--listen-port", str(listen_port),
            "--mode", f"reverse:http://127.0.0.1:{upstream.port}",
            "--set", "keep_host_header=true", "--set", "connection_strategy=lazy",
            "-q", "-s", str(ADDON),
        ]
        with log_path.open("wb") as log:
            process = subprocess.Popen(command, env=environment, stdout=log, stderr=subprocess.STDOUT)
        ipc = IPCReader(socket_path, nonce, process)
        try:
            ipc.connect()
            client_body = request(listen_port)
            ipc.wait_for_flow_end()
        finally:
            ipc.close()
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=2)
        wait_until_port_closed(listen_port)
        if socket_path.exists():
            raise AssertionError("orphan corpus IPC socket remained")
        log_bytes = log_path.read_bytes()

    if client_body != upstream.client_body:
        raise AssertionError("client-visible corpus response bytes changed")
    error_messages, redacted_development_log = error_probe()
    messages = [*ipc.messages, *error_messages]
    serialized_ipc = json.dumps(messages, ensure_ascii=False, sort_keys=True).encode()
    assert_boundary("IPC", serialized_ipc)
    assert_boundary("sidecar stdout/stderr", log_bytes)
    assert_boundary("redacted development log", redacted_development_log.encode())
    assert_category_markers(messages, redacted_development_log)
    required = {"request_start", "request_body", "response_headers", "response_body_chunk", "flow_error", "flow_end"}
    observed = {str(message.get("type")) for message in messages}
    if missing := required - observed:
        raise AssertionError(f"corpus IPC types missing: {sorted(missing)}")
    artifact = {
        "schema_version": 1,
        "corpus_categories": list(SECRETS),
        "redaction_marker": REDACTED,
        "messages": messages,
        "redacted_development_log": redacted_development_log,
        "sidecar_log_byte_count": len(log_bytes),
        "client_payload_preserved": True,
    }
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text(json.dumps(artifact, ensure_ascii=False, indent=2), encoding="utf-8")
    return {
        "status": "passed",
        "categories": list(SECRETS),
        "messages": len(messages),
        "client_payload_preserved": True,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mitmdump", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    print(json.dumps(run(args.mitmdump.resolve(), args.output.resolve()), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
