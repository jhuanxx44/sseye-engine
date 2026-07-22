#!/usr/bin/env python3
"""Small mitmdump contract fake used only to test the E2E runner itself."""

from __future__ import annotations

import argparse
import json
import os
import queue
import signal
import socket
import sys
import threading
import time
from urllib.parse import urlsplit

from sidecar.protocol import FrameDecoder, encode_frame
from sidecar.redaction import redact_headers, redact_json_bytes, redact_text, redact_url


if "--version" in sys.argv:
    print("Mitmproxy: 12.2.3")
    raise SystemExit(0)


def argument_after(name: str) -> str:
    try:
        return sys.argv[sys.argv.index(name) + 1]
    except (ValueError, IndexError) as error:
        raise SystemExit(f"fake_mitmdump: missing {name}") from error


listen_host = argument_after("--listen-host")
listen_port = int(argument_after("--listen-port"))
reverse_url = argument_after("--mode").removeprefix("reverse:")
upstream = urlsplit(reverse_url)
ipc_path = os.environ["SSEYE_IPC_SOCKET"]
nonce = os.environ["SSEYE_IPC_NONCE"]
events: queue.Queue[dict] = queue.Queue()
stopping = threading.Event()
sequence = 0


def ipc_worker() -> None:
    if os.path.lexists(ipc_path):
        os.unlink(ipc_path)
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(ipc_path)
    os.chmod(ipc_path, 0o600)
    listener.listen(1)
    listener.settimeout(0.2)
    client = None
    try:
        while not stopping.is_set() and client is None:
            try:
                client, _ = listener.accept()
            except socket.timeout:
                pass
        if client is None:
            return
        decoder = FrameDecoder()
        while not stopping.is_set():
            messages = decoder.feed(client.recv(4096))
            if not messages:
                continue
            if messages[0].get("nonce") != nonce:
                return
            client.sendall(
                encode_frame(
                    {
                        "schema_version": 1,
                        "type": "ready",
                        "nonce": nonce,
                        "addon_version": "fake-runner-contract-only",
                        "mitmproxy_version": "12.2.3",
                        "mode": "reverse",
                        "listen_address": f"{listen_host}:{listen_port}",
                    }
                )
            )
            break
        while not stopping.is_set():
            try:
                client.sendall(encode_frame(events.get(timeout=0.1)))
            except queue.Empty:
                pass
    finally:
        if client is not None:
            client.close()
        listener.close()
        if os.path.lexists(ipc_path):
            os.unlink(ipc_path)


def emit(flow_id: str, message_type: str, **fields: object) -> None:
    global sequence
    sequence += 1
    events.put(
        {
            "schema_version": 1,
            "type": message_type,
            "flow_id": flow_id,
            "sequence": sequence,
            "monotonic_ns": time.monotonic_ns(),
            **fields,
        }
    )


def receive_headers(connection: socket.socket) -> tuple[bytes, bytes]:
    buffer = bytearray()
    while b"\r\n\r\n" not in buffer:
        part = connection.recv(4096)
        if not part:
            raise ConnectionError("connection closed in headers")
        buffer.extend(part)
    header, body = bytes(buffer).split(b"\r\n\r\n", 1)
    return header + b"\r\n\r\n", body


def parse_headers(header_block: bytes) -> tuple[str, dict[str, str]]:
    lines = header_block.decode("latin-1").split("\r\n")
    target = lines[0].split(" ", 2)[1]
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            name, value = line.split(":", 1)
            headers[name.strip()] = value.strip()
    return target, headers


def handle(client: socket.socket) -> None:
    flow_id = "synthetic-fake-flow"
    request_header, initial_body = receive_headers(client)
    target, headers = parse_headers(request_header)
    content_length = int(headers.get("Content-Length", "0"))
    body = bytearray(initial_body)
    while len(body) < content_length:
        body.extend(client.recv(content_length - len(body)))
    host = headers.get("Host", "")
    provider = "openai" if urlsplit(target).path == "/v1/responses" else "anthropic"
    emit(
        flow_id,
        "request_start",
        provider=provider,
        method="POST",
        url=redact_url(f"http://{host}{target}"),
        headers=[list(item) for item in redact_headers(headers).items()],
    )
    captured_body = redact_json_bytes(bytes(body[:content_length]))
    emit(flow_id, "request_body", byte_count=content_length, truncated=False, payload_utf8=captured_body.decode())
    with socket.create_connection((upstream.hostname or "127.0.0.1", upstream.port or 80), timeout=3) as remote:
        remote.sendall(request_header + bytes(body[:content_length]))
        response_header, response_body = receive_headers(remote)
        _, response_headers = parse_headers(b"GET / HTTP/1.1\r\n" + response_header.split(b"\r\n", 1)[1])
        response_length = int(response_headers["Content-Length"])
        status_code = int(response_header.split(b" ", 2)[1])
        emit(
            flow_id,
            "response_headers",
            status_code=status_code,
            headers=[list(item) for item in redact_headers(response_headers).items()],
        )
        client.sendall(response_header)
        remaining = response_length
        pending = response_body
        while remaining:
            chunk = pending or remote.recv(min(4096, remaining))
            pending = b""
            if not chunk:
                raise ConnectionError("upstream response ended early")
            chunk = chunk[:remaining]
            remaining -= len(chunk)
            client.sendall(chunk)
            emit(
                flow_id,
                "response_body_chunk",
                byte_count=len(chunk),
                truncated=False,
                payload_utf8=redact_text(chunk.decode("utf-8", errors="replace")),
            )
    emit(flow_id, "flow_end", status_code=status_code, reason="response_complete")


def stop(*unused: object) -> None:
    stopping.set()


signal.signal(signal.SIGTERM, stop)
thread = threading.Thread(target=ipc_worker, daemon=True)
thread.start()
listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind((listen_host, listen_port))
listener.listen(4)
listener.settimeout(0.2)
try:
    while not stopping.is_set():
        try:
            client, _ = listener.accept()
        except socket.timeout:
            continue
        with client:
            handle(client)
finally:
    stopping.set()
    listener.close()
    thread.join(timeout=2)
