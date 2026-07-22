#!/usr/bin/env python3
"""Real-mitmdump E2E evidence for gzip, EOF, cancel, and runtime crash edges."""

from __future__ import annotations

import argparse
import base64
import gzip
import http.client
import json
import os
import secrets
import socket
import struct
import subprocess
import tempfile
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from sidecar.protocol import FrameDecoder, encode_frame


ROOT = Path(__file__).resolve().parents[2]
ADDON = ROOT / "sidecar/addon/sseye_addon.py"
UPSTREAM = Path(__file__).with_name("upstream.py")
PINNED_VERSION = "12.2.3"
HOST = "api.openai.com"
REQUEST_BODY = b'{"model":"gpt-test","input":"synthetic edge request","stream":true}'
REQUEST_HEADERS = {
    "Host": HOST,
    "Content-Type": "application/json",
    "Accept": "text/event-stream",
    "Accept-Encoding": "gzip",
    "User-Agent": "SSEye-Transport-Edges/1",
    "X-Synthetic-Trace": "edge-trace-public-v1",
    "Authorization": "Bearer sk-test-redacted",
}
REQUEST_HEADER_NAMES = {
    "host", "content-type", "accept", "accept-encoding", "user-agent", "x-synthetic-trace"
}
RESPONSE_HEADER_NAMES = {"content-type", "cache-control", "x-synthetic-response", "content-encoding"}


def reserve_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def check_version(binary: Path) -> str:
    result = subprocess.run([str(binary), "--version"], capture_output=True, text=True, check=False)
    output = result.stdout + result.stderr
    if result.returncode != 0 or f"Mitmproxy: {PINNED_VERSION}" not in output:
        raise RuntimeError(f"expected verified mitmdump {PINNED_VERSION}, got: {output.strip()!r}")
    return output.splitlines()[0]


def self_test() -> dict[str, object]:
    for path in (ADDON, UPSTREAM):
        if not path.is_file():
            raise RuntimeError(f"missing repository input: {path}")
    source = UPSTREAM.read_text(encoding="utf-8")
    for marker in ("127.0.0.1", "gzip.compress", "downstream_disconnected"):
        if marker not in source:
            raise RuntimeError(f"upstream missing safety/evidence marker {marker!r}")
    return {
        "status": "self-test-passed",
        "network_scope": "loopback-only",
        "system_proxy_modified": False,
        "system_trust_modified": False,
        "ca_installed": False,
    }


class IPCObserver:
    def __init__(self, path: Path, nonce: str, process: subprocess.Popen[bytes]) -> None:
        self.path = path
        self.nonce = nonce
        self.process = process
        self.ready: dict[str, Any] | None = None
        self.messages: list[dict[str, Any]] = []
        self.disconnected = threading.Event()
        self.error: BaseException | None = None
        self.sock: socket.socket | None = None
        self.thread: threading.Thread | None = None
        self.lock = threading.Lock()

    def connect(self, timeout: float = 8.0) -> None:
        deadline = time.monotonic() + timeout
        while not self.path.exists():
            if self.process.poll() is not None:
                raise RuntimeError(f"sidecar exited before IPC ready ({self.process.returncode})")
            if time.monotonic() > deadline:
                raise TimeoutError("IPC socket creation timed out")
            time.sleep(0.02)
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(0.2)
        sock.connect(str(self.path))
        sock.sendall(encode_frame({"schema_version": 1, "type": "hello", "nonce": self.nonce}))
        decoder = FrameDecoder()
        while self.ready is None:
            try:
                data = sock.recv(65536)
            except socket.timeout:
                if time.monotonic() > deadline:
                    raise TimeoutError("IPC handshake timed out")
                continue
            if not data:
                raise RuntimeError("IPC disconnected before ready")
            for message in decoder.feed(data):
                if message.get("type") == "ready":
                    self.ready = message
                elif message.get("type") == "error":
                    raise RuntimeError(f"IPC rejected hello: {message!r}")
        if self.ready.get("mitmproxy_version") != PINNED_VERSION:
            raise AssertionError(f"ready version mismatch: {self.ready!r}")
        self.sock = sock
        self.thread = threading.Thread(target=self._read, args=(decoder,), daemon=True)
        self.thread.start()

    def _read(self, decoder: FrameDecoder) -> None:
        assert self.sock is not None
        try:
            while True:
                try:
                    data = self.sock.recv(65536)
                except socket.timeout:
                    continue
                if not data:
                    self.disconnected.set()
                    return
                with self.lock:
                    self.messages.extend(decoder.feed(data))
        except OSError as error:
            if not self.disconnected.is_set():
                self.error = error
            self.disconnected.set()

    def snapshot(self) -> list[dict[str, Any]]:
        with self.lock:
            return list(self.messages)

    def wait_for(self, predicate: Any, timeout: float = 6.0) -> list[dict[str, Any]]:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            messages = self.snapshot()
            if predicate(messages):
                return messages
            if self.error is not None:
                raise RuntimeError("IPC reader failed") from self.error
            time.sleep(0.02)
        raise TimeoutError(f"IPC evidence timed out; types={[m.get('type') for m in self.snapshot()]}")

    def close(self) -> None:
        if self.sock is not None:
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.sock.close()
        self.disconnected.set()
        if self.thread is not None:
            self.thread.join(timeout=1)


@dataclass
class Response:
    status: int
    headers: list[tuple[str, str]]
    body: bytes


def request(port: int, case: str) -> Response:
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=8)
    try:
        connection.request(
            "POST", f"/v1/responses?case={case}&safe=synthetic",
            body=REQUEST_BODY, headers=REQUEST_HEADERS,
        )
        response = connection.getresponse()
        return Response(response.status, response.getheaders(), response.read())
    finally:
        connection.close()


def selected_headers(headers: list[tuple[str, str]], names: set[str]) -> dict[str, list[str]]:
    selected: dict[str, list[str]] = {}
    for name, value in headers:
        lower = name.lower()
        if lower in names:
            selected.setdefault(lower, []).append(value)
    return selected


def analyze_sse(payload: bytes) -> dict[str, Any]:
    normalized = payload.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    parts = normalized.split(b"\n\n")
    pending = parts.pop() if parts else normalized
    events = [part for part in parts if part]
    return {
        "dispatched_events": len(events),
        "provider_finish_seen": any(b"response.completed" in event for event in events),
        "pending_bytes": len(pending),
        "pending_base64": base64.b64encode(pending).decode("ascii") if pending else "",
    }


def observed_chunk_bytes(message: dict[str, Any]) -> bytes:
    if message.get("payload_utf8") is not None:
        return str(message["payload_utf8"]).encode("utf-8")
    if message.get("payload_encoding") == "base64" and message.get("payload_base64") is not None:
        return base64.b64decode(message["payload_base64"])
    raise AssertionError(f"response_body_chunk has no payload: {message!r}")


def read_records(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line]


class Sidecar:
    def __init__(self, binary: Path, upstream_port: int, work: Path, name: str) -> None:
        self.port = reserve_port()
        self.socket_path = work / f"{name}.sock"
        self.log_path = work / f"{name}.log"
        self.confdir = work / f"{name}-conf"
        self.confdir.mkdir(mode=0o700)
        nonce = secrets.token_hex(24)
        environment = os.environ.copy()
        environment.update({
            "SSEYE_IPC_SOCKET": str(self.socket_path),
            "SSEYE_IPC_NONCE": nonce,
            "SSEYE_MITMPROXY_VERSION": PINNED_VERSION,
            "SSEYE_CAPTURE_MODE": "reverse",
            "SSEYE_LISTEN_ADDRESS": f"127.0.0.1:{self.port}",
        })
        command = [
            str(binary), "--listen-host", "127.0.0.1", "--listen-port", str(self.port),
            "--mode", f"reverse:http://127.0.0.1:{upstream_port}",
            "--set", "keep_host_header=true", "--set", "connection_strategy=lazy",
            "--set", f"confdir={self.confdir}", "-q", "-s", str(ADDON),
        ]
        self.log_handle = self.log_path.open("wb")
        self.process = subprocess.Popen(command, env=environment, stdout=self.log_handle, stderr=subprocess.STDOUT)
        self.ipc = IPCObserver(self.socket_path, nonce, self.process)
        self.ipc.connect()

    def stop(self, *, crashed: bool = False) -> None:
        self.ipc.close()
        if self.process.poll() is None:
            if crashed:
                self.process.kill()
            else:
                self.process.terminate()
            try:
                self.process.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)
        self.log_handle.close()
        if self.socket_path.exists():
            self.socket_path.unlink()
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            with socket.socket() as probe:
                if probe.connect_ex(("127.0.0.1", self.port)) != 0:
                    break
            time.sleep(0.03)
        else:
            raise AssertionError(f"orphan listener remained on {self.port}")


def flow_messages(messages: list[dict[str, Any]], case: str) -> list[dict[str, Any]]:
    starts = [m for m in messages if m.get("type") == "request_start" and f"case={case}" in str(m.get("url"))]
    if len(starts) != 1:
        raise AssertionError(f"expected one {case} flow, got {len(starts)}")
    flow_id = starts[0]["flow_id"]
    return [m for m in messages if m.get("flow_id") == flow_id]


def assert_secret_absence(sidecar: Sidecar) -> None:
    serialized = json.dumps([sidecar.ipc.ready, *sidecar.ipc.snapshot()], sort_keys=True).encode()
    log = sidecar.log_path.read_bytes() if sidecar.log_path.exists() else b""
    if b"sk-test-redacted" in serialized or b"sk-test-redacted" in log:
        raise AssertionError("synthetic Authorization crossed IPC/log redaction boundary")


def run_fixed_case(binary: Path, upstream_port: int, records_path: Path, work: Path, case: str) -> dict[str, Any]:
    before = len(read_records(records_path))
    direct = request(upstream_port, case)
    sidecar = Sidecar(binary, upstream_port, work, case)
    try:
        proxied = request(sidecar.port, case)
        messages = sidecar.ipc.wait_for(lambda ms: any(m.get("type") == "flow_end" for m in ms))
        flow = flow_messages(messages, case)
    finally:
        sidecar.stop()
    assert_secret_absence(sidecar)
    records = read_records(records_path)[before:]
    requests = [record for record in records if record.get("kind") == "request"]
    if len(requests) != 2:
        raise AssertionError(f"{case}: expected direct+proxy upstream records, got {records!r}")
    expected_path = f"/v1/responses?case={case}&safe=synthetic"
    expected_body = base64.b64encode(REQUEST_BODY).decode("ascii")
    for record in requests:
        if (record["method"], record["path"], record["body_base64"]) != ("POST", expected_path, expected_body):
            raise AssertionError(f"{case}: request method/path/body changed: {record!r}")
    direct_request_headers = selected_headers([(a, b) for a, b in requests[0]["headers"]], REQUEST_HEADER_NAMES)
    proxy_request_headers = selected_headers([(a, b) for a, b in requests[1]["headers"]], REQUEST_HEADER_NAMES)
    if direct_request_headers != proxy_request_headers:
        raise AssertionError(f"{case}: non-sensitive request headers changed: {direct_request_headers!r} != {proxy_request_headers!r}")
    if direct.status != proxied.status or direct.status != 200:
        raise AssertionError(f"{case}: status changed")
    if selected_headers(direct.headers, RESPONSE_HEADER_NAMES) != selected_headers(proxied.headers, RESPONSE_HEADER_NAMES):
        raise AssertionError(f"{case}: end-to-end response headers changed")
    if direct.body != proxied.body:
        raise AssertionError(f"{case}: client-visible entity bytes changed")
    business = gzip.decompress(proxied.body) if case == "gzip" else proxied.body
    sse = analyze_sse(business)
    types = [m.get("type") for m in flow]
    observed_business = b"".join(
        observed_chunk_bytes(message) for message in flow if message.get("type") == "response_body_chunk"
    )
    if observed_business != business:
        raise AssertionError(
            f"{case}: IPC observation is not the client business payload "
            f"(observed={len(observed_business)} bytes, business={len(business)} bytes)"
        )
    if "flow_error" in types or types[-1] != "flow_end":
        raise AssertionError(f"{case}: unexpected terminal IPC sequence {types!r}")
    if flow[-1].get("reason") != "response_complete":
        raise AssertionError(f"{case}: wrong flow_end reason {flow[-1]!r}")
    if case == "gzip":
        if not sse["provider_finish_seen"] or sse["pending_bytes"] != 0:
            raise AssertionError(f"gzip SSE business result invalid: {sse!r}")
        expected_completion = "completed"
    elif case == "clean-eof":
        if sse["provider_finish_seen"] or sse["pending_bytes"] != 0 or sse["dispatched_events"] != 1:
            raise AssertionError(f"clean EOF evidence invalid: {sse!r}")
        expected_completion = "unknown"
    else:
        if sse["dispatched_events"] != 0 or sse["pending_bytes"] == 0:
            raise AssertionError(f"pending EOF evidence invalid: {sse!r}")
        expected_completion = "truncated"
    return {
        "case": case,
        "request_method_path_body_equal": True,
        "non_sensitive_request_headers_equal": True,
        "end_to_end_response_headers_equal": True,
        "client_entity_bytes_equal": True,
        "client_business_result_equal": True,
        "content_encoding": selected_headers(proxied.headers, RESPONSE_HEADER_NAMES).get("content-encoding", []),
        "network_chunks_observed": types.count("response_body_chunk"),
        "ipc_observation_business_bytes_equal": True,
        "sse": sse,
        "flow_end_reason": "response_complete",
        "host_completion_classification": expected_completion,
        "cleanup": "passed",
    }


def cancel_request(port: int) -> None:
    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    request_head = (
        "POST /v1/responses?case=cancel&safe=synthetic HTTP/1.1\r\n"
        f"Host: {HOST}\r\nContent-Type: application/json\r\nAccept: text/event-stream\r\n"
        f"Content-Length: {len(REQUEST_BODY)}\r\nConnection: close\r\n\r\n"
    ).encode("ascii")
    sock.sendall(request_head + REQUEST_BODY)
    received = b""
    while b"cancel-chunk" not in received:
        block = sock.recv(4096)
        if not block:
            raise AssertionError("cancel stream ended before first SSE chunk")
        received += block
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    sock.close()


def run_cancel(binary: Path, upstream_port: int, records_path: Path, work: Path) -> dict[str, Any]:
    sidecar = Sidecar(binary, upstream_port, work, "cancel")
    try:
        cancel_request(sidecar.port)
        messages = sidecar.ipc.wait_for(
            lambda ms: any(m.get("type") == "flow_end" for m in ms), timeout=8
        )
        flow = flow_messages(messages, "cancel")
        types = [m.get("type") for m in flow]
        errors = [m for m in flow if m.get("type") == "flow_error"]
        ends = [m for m in flow if m.get("type") == "flow_end"]
        if len(errors) != 1 or len(ends) != 1:
            raise AssertionError(f"cancel must emit one flow_error and one flow_end; observed {types!r}")
        if errors[0].get("category") != "cancelled" or ends[0].get("reason") != "cancelled":
            raise AssertionError(f"cancel classification incorrect: error={errors[0]!r}, end={ends[0]!r}")
    finally:
        sidecar.stop()
    assert_secret_absence(sidecar)
    stream_ends = [r for r in read_records(records_path) if r.get("kind") == "stream_end" and r.get("case") == "cancel"]
    if not stream_ends or not stream_ends[-1].get("downstream_disconnected"):
        raise AssertionError(f"upstream did not observe cancelled transport: {stream_ends!r}")
    return {
        "case": "cancel",
        "client_disconnected_mid_stream": True,
        "flow_error_category": "cancelled",
        "flow_end_reason": "cancelled",
        "no_orphan_listener_or_socket": True,
    }


def run_crash(binary: Path, upstream_port: int, work: Path) -> dict[str, Any]:
    sidecar = Sidecar(binary, upstream_port, work, "crash")
    first_chunk = threading.Event()
    client_done = threading.Event()
    client_classification: list[str] = []

    def client() -> None:
        connection = http.client.HTTPConnection("127.0.0.1", sidecar.port, timeout=8)
        try:
            connection.request("POST", "/v1/responses?case=crash&safe=synthetic", body=REQUEST_BODY, headers=REQUEST_HEADERS)
            response = connection.getresponse()
            while True:
                block = response.read(64)
                if block:
                    first_chunk.set()
                else:
                    client_classification.append("unexpected_eof_after_sidecar_crash")
                    break
        except (OSError, http.client.HTTPException) as error:
            client_classification.append(f"transport_disconnected:{type(error).__name__}")
        finally:
            connection.close()
            client_done.set()

    thread = threading.Thread(target=client, daemon=True)
    thread.start()
    if not first_chunk.wait(5):
        sidecar.stop()
        raise TimeoutError("crash case did not reach streaming state")
    active = sidecar.ipc.wait_for(lambda ms: any(m.get("type") == "response_body_chunk" for m in ms))
    sidecar.process.kill()
    sidecar.process.wait(timeout=3)
    if not sidecar.ipc.disconnected.wait(3):
        raise AssertionError("host IPC observer did not classify runtime disconnect")
    if not client_done.wait(4):
        raise AssertionError("client harness hung after sidecar crash")
    thread.join(timeout=1)
    flow = flow_messages(sidecar.ipc.snapshot(), "crash")
    if any(m.get("type") == "flow_end" for m in flow):
        raise AssertionError("crashed sidecar fabricated flow_end")
    # The host owns cleanup of a socket left by SIGKILL and remains able to run.
    sidecar.stop(crashed=True)
    assert_secret_absence(sidecar)
    if not client_classification:
        raise AssertionError("client disconnect was not classified")
    return {
        "case": "runtime-sidecar-crash",
        "stream_was_active": any(m.get("type") == "response_body_chunk" for m in active),
        "sidecar_exit": "SIGKILL",
        "host_classification": "ipc_disconnected",
        "client_classification": client_classification[0],
        "flow_end_fabricated": False,
        "host_harness_survived": True,
        "host_cleaned_orphan_socket_and_listener": True,
    }


def wait_ready(process: subprocess.Popen[str]) -> dict[str, Any]:
    assert process.stdout is not None
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        line = process.stdout.readline()
        if line:
            return json.loads(line)
        if process.poll() is not None:
            raise RuntimeError(f"upstream exited at startup ({process.returncode})")
    raise TimeoutError("upstream readiness timed out")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mitmdump", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    config = self_test()
    if args.self_test:
        print(json.dumps(config, indent=2))
        return 0
    if args.mitmdump is None:
        parser.error("--mitmdump is required unless --self-test is used")
    binary = args.mitmdump.resolve()
    version = check_version(binary)
    with tempfile.TemporaryDirectory(prefix="sseye-transport-edges-") as temporary:
        work = Path(temporary)
        work.chmod(0o700)
        records_path = work / "upstream.ndjson"
        upstream_port = reserve_port()
        upstream = subprocess.Popen(
            ["python3", str(UPSTREAM), "--port", str(upstream_port), "--records", str(records_path)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            ready = wait_ready(upstream)
            if ready != {"type": "ready", "port": upstream_port}:
                raise RuntimeError(f"unexpected upstream ready: {ready!r}")
            cases = [
                run_fixed_case(binary, upstream_port, records_path, work, case)
                for case in ("gzip", "clean-eof", "pending-eof")
            ]
            cases.append(run_cancel(binary, upstream_port, records_path, work))
            cases.append(run_crash(binary, upstream_port, work))
        finally:
            if upstream.poll() is None:
                upstream.terminate()
                try:
                    upstream.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    upstream.kill()
                    upstream.wait(timeout=1)
        if upstream.returncode not in (0, -15):
            stderr = upstream.stderr.read() if upstream.stderr else ""
            raise RuntimeError(f"upstream exited unexpectedly ({upstream.returncode}): {stderr[-2000:]}")
        print(json.dumps({
            "status": "passed",
            "mitmdump": version,
            "mitmdump_version_verified": PINNED_VERSION,
            "network_scope": "loopback-only",
            "system_proxy_modified": False,
            "system_trust_modified": False,
            "ca_installed": False,
            "temporary_files_cleaned_on_exit": True,
            "cases": cases,
        }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
