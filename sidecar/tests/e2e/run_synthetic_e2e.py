#!/usr/bin/env python3
"""Exercise a real mitmdump reverse sidecar against the synthetic upstream."""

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
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from sidecar.protocol import FrameDecoder, encode_frame
from sidecar.tests.e2e.synthetic_upstream import SyntheticUpstream, fixture_bytes


REPOSITORY_ROOT = Path(__file__).resolve().parents[3]
ADDON_PATH = REPOSITORY_ROOT / "sidecar/addon/sseye_addon.py"
HEADER_SECRET = "synthetic-header-secret-7d91"
X_API_KEY_SECRET = "synthetic-x-api-key-secret-8a73"
QUERY_SECRET = "synthetic-query-secret-4a82"
COOKIE_SECRET = "synthetic-cookie-secret-2cc4"
BODY_SECRET = "synthetic-body-secret-9f35"


@dataclass(frozen=True)
class ClientResult:
    body: bytes
    first_byte_seconds: float


class IPCReader:
    def __init__(self, socket_path: Path, nonce: str, process: subprocess.Popen[bytes]) -> None:
        self.socket_path = socket_path
        self.nonce = nonce
        self.process = process
        self.ready: dict[str, Any] | None = None
        self.messages: list[dict[str, Any]] = []
        self.received_at: list[float] = []
        self._socket: socket.socket | None = None
        self._thread: threading.Thread | None = None
        self._error: BaseException | None = None

    def connect(self, timeout: float = 8.0) -> None:
        deadline = time.monotonic() + timeout
        while not self.socket_path.exists():
            if self.process.poll() is not None:
                raise RuntimeError(f"sidecar exited before IPC socket creation ({self.process.returncode})")
            if time.monotonic() >= deadline:
                raise TimeoutError("timed out waiting for sidecar IPC socket")
            time.sleep(0.02)
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(max(0.1, deadline - time.monotonic()))
        client.connect(str(self.socket_path))
        client.sendall(encode_frame({"schema_version": 1, "type": "hello", "nonce": self.nonce}))
        decoder = FrameDecoder()
        while self.ready is None:
            data = client.recv(4096)
            if not data:
                raise RuntimeError("IPC closed before ready")
            for message in decoder.feed(data):
                if message.get("type") == "error":
                    raise RuntimeError(f"IPC handshake rejected: {message.get('code')}")
                if message.get("type") == "ready":
                    self.ready = message
                else:
                    self.messages.append(message)
                    self.received_at.append(time.monotonic())
            if time.monotonic() >= deadline:
                raise TimeoutError("timed out waiting for IPC ready")
        if self.ready.get("mitmproxy_version") != "12.2.3":
            raise AssertionError(f"unexpected ready version: {self.ready.get('mitmproxy_version')!r}")
        client.settimeout(0.2)
        self._socket = client
        self._thread = threading.Thread(target=self._read, args=(decoder,), daemon=True)
        self._thread.start()

    def _read(self, decoder: FrameDecoder) -> None:
        assert self._socket is not None
        try:
            while True:
                try:
                    data = self._socket.recv(65536)
                except socket.timeout:
                    if self.process.poll() is not None:
                        return
                    continue
                if not data:
                    return
                now = time.monotonic()
                decoded = decoder.feed(data)
                self.messages.extend(decoded)
                self.received_at.extend([now] * len(decoded))
        except BaseException as error:  # surfaced by wait_for_flow_end
            self._error = error

    def wait_for_flow_end(self, timeout: float = 5.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self._error is not None:
                raise RuntimeError("IPC reader failed") from self._error
            if any(message.get("type") == "flow_end" for message in self.messages):
                return
            time.sleep(0.02)
        message_types = [str(message.get("type")) for message in self.messages]
        raise TimeoutError(f"timed out waiting for flow_end; observed types={message_types}")

    def close(self) -> None:
        if self._socket is not None:
            self._socket.close()
        if self._thread is not None:
            self._thread.join(timeout=1)


def reserve_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def request(port: int, host: str, endpoint: str, request_body: bytes) -> ClientResult:
    target = f"{endpoint}?api_key={QUERY_SECRET}&safe=synthetic"
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    started = time.monotonic()
    try:
        connection.request(
            "POST",
            target,
            body=request_body,
            headers={
                "Host": host,
                "Authorization": f"Bearer {HEADER_SECRET}",
                "x-api-key": X_API_KEY_SECRET,
                "Cookie": f"session={COOKIE_SECRET}",
                "Content-Type": "application/json",
            },
        )
        response = connection.getresponse()
        if response.status != 200:
            raise AssertionError(f"synthetic request returned HTTP {response.status}")
        first = response.read(1)
        first_byte_seconds = time.monotonic() - started
        return ClientResult(first + response.read(), first_byte_seconds)
    finally:
        connection.close()


def wait_until_port_closed(port: int, timeout: float = 3.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.settimeout(0.1)
            if probe.connect_ex(("127.0.0.1", port)) != 0:
                return
        time.sleep(0.03)
    raise AssertionError(f"sidecar socket 127.0.0.1:{port} remained open")


def run_case(mitmdump: Path, host: str, endpoint: str, request_fixture: Path) -> dict[str, Any]:
    request_object = json.loads(request_fixture.read_text(encoding="utf-8"))
    request_object["api_key"] = BODY_SECRET
    request_body = json.dumps(request_object, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    expected = fixture_bytes(endpoint)
    with SyntheticUpstream() as upstream, tempfile.TemporaryDirectory(prefix="sseye-e2e-") as tmp:
        direct = request(upstream.port, host, endpoint, request_body)
        listen_port = reserve_port()
        socket_path = Path(tmp) / "ipc.sock"
        nonce = secrets.token_hex(24)
        log_path = Path(tmp) / "sidecar.log"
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
            str(mitmdump),
            "--listen-host", "127.0.0.1",
            "--listen-port", str(listen_port),
            "--mode", f"reverse:http://127.0.0.1:{upstream.port}",
            "--set", "keep_host_header=true",
            "--set", "connection_strategy=lazy",
            "-q",
            "-s", str(ADDON_PATH),
        ]
        with log_path.open("wb") as log:
            process = subprocess.Popen(command, env=environment, stdout=log, stderr=subprocess.STDOUT)
        ipc = IPCReader(socket_path, nonce, process)
        started = time.monotonic()
        try:
            ipc.connect()
            proxied = request(listen_port, host, endpoint, request_body)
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
            raise AssertionError(f"orphan IPC socket remained: {socket_path}")

        log_bytes = log_path.read_bytes()
        serialized_ipc = json.dumps(
            [ipc.ready, *ipc.messages], ensure_ascii=False, sort_keys=True
        ).encode("utf-8")
        for secret in (HEADER_SECRET, X_API_KEY_SECRET, QUERY_SECRET, COOKIE_SECRET, BODY_SECRET):
            encoded = secret.encode()
            if encoded in serialized_ipc:
                raise AssertionError("plaintext secret reached IPC")
            if encoded in log_bytes:
                raise AssertionError("plaintext secret reached sidecar output")

        message_types = [message.get("type") for message in ipc.messages]
        required = {
            "request_start",
            "request_body",
            "response_headers",
            "response_body_chunk",
            "flow_end",
        }
        missing = required.difference(message_types)
        if missing:
            raise AssertionError(f"missing IPC messages: {sorted(missing)}")
        request_start = next(message for message in ipc.messages if message.get("type") == "request_start")
        if "[REDACTED]" not in json.dumps(request_start):
            raise AssertionError("request_start has no observable redaction marker")
        if direct.body != expected or proxied.body != direct.body:
            raise AssertionError("direct/proxied client-visible payload bytes differ")
        records = upstream.records
        if len(records) != 2:
            raise AssertionError(f"expected two upstream records, received {len(records)}")
        if records[0].request_byte_count != records[1].request_byte_count or records[0].request_sha256 != records[1].request_sha256:
            raise AssertionError("direct/proxied upstream request body bytes differ")
        if proxied.first_byte_seconds >= 2.0:
            raise AssertionError(f"client first byte exceeded 2s: {proxied.first_byte_seconds:.3f}s")
        first_flow_index = next(
            index for index, message in enumerate(ipc.messages) if message.get("flow_id")
        )
        if ipc.received_at[first_flow_index] - started >= 2.0:
            raise AssertionError("first captured flow IPC event exceeded 2s")
        if process.returncode not in (0, -15):
            raise AssertionError(
                f"sidecar exited unexpectedly ({process.returncode}): "
                f"{log_bytes.decode('utf-8', errors='replace')[-1000:]}"
            )
        return {
            "provider_host": host,
            "endpoint": endpoint,
            "payload_bytes": len(proxied.body),
            "response_chunks": message_types.count("response_body_chunk"),
            "client_first_byte_ms": round(proxied.first_byte_seconds * 1000, 1),
            "ipc_messages": len(ipc.messages),
            "upstream_requests": len(records),
            "request_payload_equal": True,
        }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mitmdump", required=True, type=Path)
    args = parser.parse_args()
    cases = [
        ("api.openai.com", "/v1/responses", REPOSITORY_ROOT / "fixtures/openai/responses-request.json"),
        ("api.anthropic.com", "/v1/messages", REPOSITORY_ROOT / "fixtures/anthropic/messages-request.json"),
    ]
    results = [run_case(args.mitmdump.resolve(), *case) for case in cases]
    print(json.dumps({"status": "passed", "cases": results}, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
