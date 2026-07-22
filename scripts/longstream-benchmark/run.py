#!/usr/bin/env python3
"""Measure one deterministic slow stream through real mitmdump reverse mode.

The direct and proxied requests run concurrently so the default 600 second run
is a ten-minute wall-clock experiment rather than two serial ten-minute runs.
All timestamps written to the report come from ``time.monotonic_ns``.
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import math
import os
import pathlib
import re
import resource
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any


REPOSITORY_ROOT = pathlib.Path(__file__).resolve().parents[2]
ADDON_PATH = REPOSITORY_ROOT / "sidecar/addon/sseye_addon.py"
PINNED_VERSION = "12.2.3"
SCHEMA_VERSION = 1
sys.path.insert(0, str(REPOSITORY_ROOT))

from sidecar.protocol import FrameDecoder, encode_frame  # noqa: E402


def nearest_rank(values: list[float], percentile: float) -> float:
    if not values:
        raise ValueError("cannot summarize an empty sample")
    rank = max(1, math.ceil(len(values) * percentile))
    return sorted(values)[rank - 1]


def timing_summary_ms(values: list[float]) -> dict[str, float | int]:
    if not values:
        return {"count": 0, "median_ms": 0.0, "p95_ms": 0.0, "max_ms": 0.0}
    return {
        "count": len(values),
        "median_ms": round(nearest_rank(values, 0.50), 3),
        "p95_ms": round(nearest_rank(values, 0.95), 3),
        "max_ms": round(max(values), 3),
    }


def validate_mitmdump(path: pathlib.Path) -> pathlib.Path:
    if not path.is_absolute():
        raise ValueError("--mitmdump must be an absolute path")
    if not path.is_file() or not os.access(path, os.X_OK):
        raise ValueError(f"mitmdump is not executable: {path}")
    completed = subprocess.run(
        [str(path), "--version"], capture_output=True, text=True, timeout=10, check=False
    )
    version_text = completed.stdout + completed.stderr
    if completed.returncode != 0 or re.search(
        rf"(?im)^mitmproxy:\s*{re.escape(PINNED_VERSION)}(?:\s|$)", version_text
    ) is None:
        raise ValueError(f"mitmdump must report pinned Mitmproxy {PINNED_VERSION}")
    return path.resolve()


def reserve_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def port_is_closed(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.settimeout(0.2)
        return probe.connect_ex(("127.0.0.1", port)) != 0


def process_is_gone(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return False


def make_chunks(duration_seconds: float, interval_seconds: float) -> list[bytes]:
    interval_count = max(1, math.ceil(duration_seconds / interval_seconds))
    chunks = [
        (
            "data: "
            + json.dumps(
                {"type": "response.output_text.delta", "index": index, "delta": "x"},
                separators=(",", ":"),
            )
            + "\n\n"
        ).encode("utf-8")
        for index in range(interval_count)
    ]
    chunks.append(b"data: [DONE]\n\n")
    return chunks


class SlowUpstream:
    def __init__(self, chunks: list[bytes], interval_seconds: float) -> None:
        self.chunks = chunks
        self.payload = b"".join(chunks)
        self.interval_seconds = interval_seconds
        self.request_records: list[dict[str, Any]] = []
        self._lock = threading.Lock()
        owner = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(self) -> None:  # noqa: N802
                if self.path != "/v1/responses":
                    self.send_error(404)
                    return
                request_body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
                with owner._lock:
                    owner.request_records.append(
                        {
                            "byte_count": len(request_body),
                            "sha256": hashlib.sha256(request_body).hexdigest(),
                        }
                    )
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream; charset=utf-8")
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Content-Length", str(len(owner.payload)))
                self.end_headers()
                for index, chunk in enumerate(owner.chunks):
                    if index:
                        time.sleep(owner.interval_seconds)
                    try:
                        self.wfile.write(chunk)
                        self.wfile.flush()
                    except (BrokenPipeError, ConnectionResetError):
                        return

            def log_message(self, format: str, *args: Any) -> None:
                return

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    @property
    def port(self) -> int:
        return int(self._server.server_address[1])

    def __enter__(self) -> "SlowUpstream":
        self._thread.start()
        return self

    def __exit__(self, *unused: object) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=2)


@dataclass
class ClientCapture:
    request_started_monotonic_ns: int
    response_headers_monotonic_ns: int
    first_body_byte_monotonic_ns: int
    body_arrivals: list[dict[str, int]]
    body: bytes
    status_code: int

    def report(self) -> dict[str, Any]:
        arrival_ns = [item["arrival_monotonic_ns"] for item in self.body_arrivals]
        itl_ms = [
            (later - earlier) / 1_000_000
            for earlier, later in zip(arrival_ns, arrival_ns[1:])
        ]
        return {
            "request_started_monotonic_ns": self.request_started_monotonic_ns,
            "response_headers_monotonic_ns": self.response_headers_monotonic_ns,
            "first_body_byte_monotonic_ns": self.first_body_byte_monotonic_ns,
            "ttft_ms": round(
                (self.first_body_byte_monotonic_ns - self.request_started_monotonic_ns)
                / 1_000_000,
                3,
            ),
            "headers_to_first_body_byte_ms": round(
                (self.first_body_byte_monotonic_ns - self.response_headers_monotonic_ns)
                / 1_000_000,
                3,
            ),
            "body_read_arrivals": self.body_arrivals,
            "itl": timing_summary_ms(itl_ms),
            "status_code": self.status_code,
            "payload_bytes": len(self.body),
            "payload_sha256": hashlib.sha256(self.body).hexdigest(),
        }


def capture_request(port: int, request_body: bytes, start_barrier: threading.Barrier) -> ClientCapture:
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    start_barrier.wait(timeout=5)
    started_ns = time.monotonic_ns()
    arrivals: list[dict[str, int]] = []
    body_parts: list[bytes] = []
    try:
        connection.request(
            "POST",
            "/v1/responses",
            body=request_body,
            headers={
                "Host": "api.openai.com",
                "Content-Type": "application/json",
                "Authorization": "Bearer sk-test-redacted",
            },
        )
        response = connection.getresponse()
        headers_ns = time.monotonic_ns()
        if response.status != 200:
            raise RuntimeError(f"slow upstream returned HTTP {response.status}")
        while True:
            part = response.read1(64 * 1024)
            arrived_ns = time.monotonic_ns()
            if not part:
                break
            body_parts.append(part)
            arrivals.append(
                {
                    "index": len(arrivals),
                    "arrival_monotonic_ns": arrived_ns,
                    "byte_count": len(part),
                }
            )
        if not arrivals:
            raise RuntimeError("slow stream produced no response body")
        return ClientCapture(
            request_started_monotonic_ns=started_ns,
            response_headers_monotonic_ns=headers_ns,
            first_body_byte_monotonic_ns=arrivals[0]["arrival_monotonic_ns"],
            body_arrivals=arrivals,
            body=b"".join(body_parts),
            status_code=response.status,
        )
    finally:
        connection.close()


def parse_cpu_time(value: str) -> float:
    day_seconds = 0.0
    if "-" in value:
        days, value = value.split("-", 1)
        day_seconds = float(days) * 86400
    fields = value.split(":")
    if len(fields) == 3:
        hours, minutes, seconds = fields
    elif len(fields) == 2:
        hours, minutes, seconds = "0", fields[0], fields[1]
    else:
        raise ValueError(f"unexpected ps CPU time: {value}")
    return day_seconds + float(hours) * 3600 + float(minutes) * 60 + float(seconds)


def sample_process(pid: int) -> dict[str, Any] | None:
    sampled_ns = time.monotonic_ns()
    completed = subprocess.run(
        ["/bin/ps", "-o", "pid=", "-o", "rss=", "-o", "%cpu=", "-o", "utime=", "-o", "stime=", "-p", str(pid)],
        capture_output=True,
        text=True,
        timeout=2,
        check=False,
    )
    fields = completed.stdout.split()
    if completed.returncode != 0 or len(fields) != 5:
        return None
    return {
        "sample_monotonic_ns": sampled_ns,
        "pid": int(fields[0]),
        "rss_bytes": int(fields[1]) * 1024,
        "cpu_percent_snapshot": float(fields[2]),
        "user_cpu_seconds": parse_cpu_time(fields[3]),
        "system_cpu_seconds": parse_cpu_time(fields[4]),
    }


class Sidecar:
    def __init__(self, mitmdump: pathlib.Path, upstream_port: int, work: pathlib.Path) -> None:
        self.listen_port = reserve_port()
        self.socket_path = work / "ipc.sock"
        self.confdir = work / "mitmproxy-conf"
        self.confdir.mkdir(mode=0o700)
        self.nonce = secrets.token_hex(24)
        self.log_path = work / "sidecar.log"
        environment = os.environ.copy()
        environment.update(
            {
                "SSEYE_IPC_SOCKET": str(self.socket_path),
                "SSEYE_IPC_NONCE": self.nonce,
                "SSEYE_MITMPROXY_VERSION": PINNED_VERSION,
                "SSEYE_CAPTURE_MODE": "reverse",
                "SSEYE_LISTEN_ADDRESS": f"127.0.0.1:{self.listen_port}",
            }
        )
        command = [
            str(mitmdump),
            "--listen-host", "127.0.0.1",
            "--listen-port", str(self.listen_port),
            "--mode", f"reverse:http://127.0.0.1:{upstream_port}",
            "--set", "keep_host_header=true",
            "--set", "connection_strategy=lazy",
            "--set", f"confdir={self.confdir}",
            "-q", "-s", str(ADDON_PATH),
        ]
        self._log = self.log_path.open("wb")
        self.process = subprocess.Popen(
            command, env=environment, stdout=self._log, stderr=subprocess.STDOUT
        )
        self.client: socket.socket | None = None
        self.messages: list[dict[str, Any]] = []
        self._message_lock = threading.Lock()
        self._reader: threading.Thread | None = None

    def wait_ready(self, timeout: float = 10.0) -> None:
        deadline = time.monotonic() + timeout
        while not self.socket_path.exists():
            if self.process.poll() is not None:
                raise RuntimeError(f"sidecar exited before readiness ({self.process.returncode})")
            if time.monotonic() >= deadline:
                raise TimeoutError("sidecar readiness timed out")
            time.sleep(0.01)
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(max(0.1, deadline - time.monotonic()))
        client.connect(str(self.socket_path))
        client.sendall(encode_frame({"schema_version": 1, "type": "hello", "nonce": self.nonce}))
        decoder = FrameDecoder()
        while True:
            data = client.recv(65536)
            if not data:
                raise RuntimeError("IPC closed before ready")
            received_ns = time.monotonic_ns()
            for message in decoder.feed(data):
                if message.get("type") == "ready":
                    if message.get("mitmproxy_version") != PINNED_VERSION:
                        raise RuntimeError("IPC ready reported an unexpected mitmproxy version")
                    self._record(message, received_ns)
                    client.settimeout(0.2)
                    self.client = client
                    self._reader = threading.Thread(
                        target=self._drain, args=(decoder,), daemon=True
                    )
                    self._reader.start()
                    return
                if message.get("type") == "error":
                    raise RuntimeError(f"sidecar IPC error: {message.get('code')}")

    def _record(self, message: dict[str, Any], received_ns: int) -> None:
        captured = dict(message)
        captured["ipc_receive_monotonic_ns"] = received_ns
        with self._message_lock:
            self.messages.append(captured)

    def _drain(self, decoder: FrameDecoder) -> None:
        assert self.client is not None
        while True:
            try:
                data = self.client.recv(65536)
            except socket.timeout:
                continue
            except OSError:
                return
            if not data:
                return
            received_ns = time.monotonic_ns()
            try:
                messages = decoder.feed(data)
            except ValueError:
                return
            for message in messages:
                self._record(message, received_ns)

    def snapshot_messages(self) -> list[dict[str, Any]]:
        with self._message_lock:
            return list(self.messages)

    def wait_for_flow_end(self, timeout: float = 30.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if any(item.get("type") == "flow_end" for item in self.snapshot_messages()):
                return
            if self.process.poll() is not None:
                raise RuntimeError("sidecar exited before flow_end")
            time.sleep(0.01)
        messages = self.snapshot_messages()
        type_counts: dict[str, int] = {}
        for message in messages:
            message_type = str(message.get("type", "missing"))
            type_counts[message_type] = type_counts.get(message_type, 0) + 1
        raise TimeoutError(
            "IPC flow_end timed out; "
            f"observed {len(messages)} messages with types {type_counts}"
        )

    def close(self) -> dict[str, Any]:
        pid = self.process.pid
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)
        if self.client is not None:
            try:
                self.client.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.client.close()
        if self._reader is not None:
            self._reader.join(timeout=2)
        self._log.close()
        deadline = time.monotonic() + 2
        while self.socket_path.exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        return {
            "pid": pid,
            "exit_code": self.process.returncode,
            "process_gone": process_is_gone(pid),
            "socket_removed": not self.socket_path.exists(),
            "listen_port_closed": port_is_closed(self.listen_port),
        }


class ResourceSampler:
    def __init__(self, pid: int, interval_seconds: float) -> None:
        self.pid = pid
        self.interval_seconds = interval_seconds
        self.samples: list[dict[str, Any]] = []
        self._stopped = threading.Event()
        self._thread = threading.Thread(target=self._run, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def _run(self) -> None:
        while not self._stopped.is_set():
            sample = sample_process(self.pid)
            if sample is not None:
                self.samples.append(sample)
            self._stopped.wait(self.interval_seconds)

    def stop(self) -> None:
        self._stopped.set()
        self._thread.join(timeout=max(2, self.interval_seconds + 1))
        final = sample_process(self.pid)
        if final is not None:
            self.samples.append(final)


def rusage_snapshot() -> tuple[float, float, int]:
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime, usage.ru_stime, int(usage.ru_maxrss)


def rusage_delta(before: tuple[float, float, int], after: tuple[float, float, int]) -> dict[str, Any]:
    return {
        "user_cpu_seconds": round(after[0] - before[0], 6),
        "system_cpu_seconds": round(after[1] - before[1], 6),
        "maximum_resident_set_size_raw": after[2],
        "maximum_resident_set_size_units": "bytes on macOS; KiB on Linux",
        "scope": "all benchmark-spawned children after baseline, including mitmdump and ps samplers",
    }


def sequence_gaps(messages: list[dict[str, Any]]) -> list[dict[str, int]]:
    flow_messages = [item for item in messages if isinstance(item.get("sequence"), int)]
    gaps: list[dict[str, int]] = []
    previous: int | None = None
    for message in flow_messages:
        current = int(message["sequence"])
        if previous is not None and current != previous + 1:
            gaps.append({"after": previous, "before": current})
        previous = current
    return gaps


def ipc_report(messages: list[dict[str, Any]], expected_payload: bytes) -> dict[str, Any]:
    headers = [item for item in messages if item.get("type") == "response_headers"]
    chunks = [item for item in messages if item.get("type") == "response_body_chunk"]
    if len(headers) != 1 or not chunks:
        raise RuntimeError(f"expected one response_headers and response chunks, got {len(headers)}/{len(chunks)}")
    first_headers = headers[0]
    first_chunk = chunks[0]
    reconstructed = b"".join(str(item.get("payload_utf8", "")).encode("utf-8") for item in chunks)
    emitted_itl_ms = [
        (int(later["monotonic_ns"]) - int(earlier["monotonic_ns"])) / 1_000_000
        for earlier, later in zip(chunks, chunks[1:])
    ]
    receive_itl_ms = [
        (int(later["ipc_receive_monotonic_ns"]) - int(earlier["ipc_receive_monotonic_ns"])) / 1_000_000
        for earlier, later in zip(chunks, chunks[1:])
    ]
    raw_chunks = [
        {
            "sequence": int(item["sequence"]),
            "emit_monotonic_ns": int(item["monotonic_ns"]),
            "ipc_receive_monotonic_ns": int(item["ipc_receive_monotonic_ns"]),
            "byte_count": int(item["byte_count"]),
        }
        for item in chunks
    ]
    return {
        "message_count": len(messages),
        "response_chunk_count": len(chunks),
        "dropped_total_observed": max((int(item.get("dropped_total", 0)) for item in messages), default=0),
        "sequence_gaps": sequence_gaps(messages),
        "response_headers": {
            "sequence": int(first_headers["sequence"]),
            "emit_monotonic_ns": int(first_headers["monotonic_ns"]),
            "ipc_receive_monotonic_ns": int(first_headers["ipc_receive_monotonic_ns"]),
        },
        "headers_ipc_to_first_response_chunk_ipc": {
            "emit_delta_ms": round((int(first_chunk["monotonic_ns"]) - int(first_headers["monotonic_ns"])) / 1_000_000, 3),
            "receive_delta_ms": round((int(first_chunk["ipc_receive_monotonic_ns"]) - int(first_headers["ipc_receive_monotonic_ns"])) / 1_000_000, 3),
        },
        "response_chunks_raw": raw_chunks,
        "emit_itl": timing_summary_ms(emitted_itl_ms),
        "ipc_receive_itl": timing_summary_ms(receive_itl_ms),
        "payload_bytes": len(reconstructed),
        "payload_sha256": hashlib.sha256(reconstructed).hexdigest(),
        "payload_equals_upstream": reconstructed == expected_payload,
    }


def resource_report(samples: list[dict[str, Any]], elapsed_seconds: float) -> dict[str, Any]:
    if not samples:
        raise RuntimeError("no sidecar resource samples were collected")
    rss = [int(item["rss_bytes"]) for item in samples]
    final = samples[-1]
    user_seconds = float(final["user_cpu_seconds"])
    system_seconds = float(final["system_cpu_seconds"])
    return {
        "sample_interval_scope": "ps snapshots of the mitmdump PID only",
        "samples_raw": samples,
        "rss": {
            "first_bytes": rss[0],
            "last_bytes": rss[-1],
            "min_bytes": min(rss),
            "peak_bytes": max(rss),
            "last_minus_first_bytes": rss[-1] - rss[0],
            "peak_minus_min_bytes": max(rss) - min(rss),
        },
        "integrated_cpu": {
            "source": "final live ps utime/stime counters for mitmdump PID",
            "user_seconds": user_seconds,
            "system_seconds": system_seconds,
            "total_seconds": round(user_seconds + system_seconds, 3),
            "average_single_core_percent_over_measured_wall": round(
                (user_seconds + system_seconds) / elapsed_seconds * 100, 3
            ),
        },
    }


def execute(args: argparse.Namespace) -> dict[str, Any]:
    mitmdump = validate_mitmdump(args.mitmdump)
    interval_seconds = args.chunk_interval_ms / 1000
    chunks = make_chunks(args.duration_seconds, interval_seconds)
    expected = b"".join(chunks)
    request_body = b'{"model":"gpt-test","stream":true,"input":"synthetic long stream"}'
    rusage_before = rusage_snapshot()
    wall_started_ns = time.monotonic_ns()
    cleanup: dict[str, Any] = {}
    with SlowUpstream(chunks, interval_seconds) as upstream:
        with tempfile.TemporaryDirectory(prefix="sseye-longstream-") as directory:
            work = pathlib.Path(directory)
            sidecar = Sidecar(mitmdump, upstream.port, work)
            sampler: ResourceSampler | None = None
            direct: ClientCapture | None = None
            proxied: ClientCapture | None = None
            try:
                sidecar.wait_ready()
                sampler = ResourceSampler(sidecar.process.pid, args.resource_sample_interval_seconds)
                sampler.start()
                barrier = threading.Barrier(3)
                captures: dict[str, ClientCapture] = {}
                errors: list[BaseException] = []

                def run_client(name: str, port: int) -> None:
                    try:
                        captures[name] = capture_request(port, request_body, barrier)
                    except BaseException as error:  # keep worker traceback context in main thread
                        errors.append(error)

                direct_thread = threading.Thread(target=run_client, args=("direct", upstream.port))
                proxy_thread = threading.Thread(target=run_client, args=("proxied", sidecar.listen_port))
                direct_thread.start()
                proxy_thread.start()
                barrier.wait(timeout=5)
                join_timeout = args.duration_seconds + 30
                direct_thread.join(timeout=join_timeout)
                proxy_thread.join(timeout=join_timeout)
                if direct_thread.is_alive() or proxy_thread.is_alive():
                    raise TimeoutError("slow stream clients did not finish")
                if errors:
                    raise RuntimeError(f"slow stream client failed: {errors[0]}") from errors[0]
                direct = captures["direct"]
                proxied = captures["proxied"]
                sidecar.wait_for_flow_end()
            finally:
                if sampler is not None:
                    sampler.stop()
                cleanup = sidecar.close()
            if direct is None or proxied is None or sampler is None:
                raise RuntimeError("benchmark did not produce both client captures")
            messages = sidecar.snapshot_messages()
            ipc = ipc_report(messages, expected)
            elapsed_seconds = (time.monotonic_ns() - wall_started_ns) / 1_000_000_000
            resources = resource_report(sampler.samples, elapsed_seconds)
            direct_report = direct.report()
            proxy_report = proxied.report()
            payload_equal = direct.body == proxied.body == expected
            request_records = list(upstream.request_records)
    rusage_after = rusage_snapshot()
    rss_gate_bytes = int(args.max_sidecar_rss_mib * 1024 * 1024)
    assertions = {
        "direct_proxy_upstream_payload_equal": payload_equal,
        "ipc_upstream_payload_equal": bool(ipc["payload_equals_upstream"]),
        "ipc_drops_zero": ipc["dropped_total_observed"] == 0,
        "ipc_sequence_gaps_zero": not ipc["sequence_gaps"],
        "both_upstream_requests_observed": len(request_records) == 2,
        "sidecar_peak_rss_within_configured_gate": resources["rss"]["peak_bytes"] <= rss_gate_bytes,
        "process_gone": cleanup.get("process_gone") is True,
        "socket_removed": cleanup.get("socket_removed") is True,
        "listen_port_closed": cleanup.get("listen_port_closed") is True,
    }
    return {
        "schema_version": SCHEMA_VERSION,
        "status": "passed" if all(assertions.values()) else "failed",
        "scope": {
            "provider": "OpenAI-shaped /v1/responses synthetic SSE",
            "proxy_mode": "real mitmdump reverse:http loopback",
            "transport": "HTTP/1.1 without TLS",
            "mitmproxy_version": PINNED_VERSION,
            "mitmdump_path": str(mitmdump),
            "duration_requested_seconds": args.duration_seconds,
            "chunk_interval_requested_ms": args.chunk_interval_ms,
            "upstream_chunk_count": len(chunks),
            "direct_and_proxy_requests": "concurrent against separate threaded upstream connections",
            "client_chunk_definition": "one non-empty http.client.HTTPResponse.read1 return",
            "ipc_chunk_definition": "one sidecar response_body_chunk message",
            "clock": "time.monotonic_ns raw values; comparable across processes on this host",
            "percentile_method": "nearest-rank",
            "rss_gate_bytes": rss_gate_bytes,
            "ui_mainactor": "not measured; this harness stops at local IPC receipt",
        },
        "wall": {
            "started_monotonic_ns": wall_started_ns,
            "elapsed_seconds": round(elapsed_seconds, 3),
        },
        "direct": direct_report,
        "proxied": proxy_report,
        "proxy_ttft_overhead_ms": round(float(proxy_report["ttft_ms"]) - float(direct_report["ttft_ms"]), 3),
        "ipc": ipc,
        "sidecar_resources": resources,
        "benchmark_spawned_children_rusage": rusage_delta(rusage_before, rusage_after),
        "payload": {
            "expected_bytes": len(expected),
            "expected_sha256": hashlib.sha256(expected).hexdigest(),
            "direct_proxy_upstream_equal": payload_equal,
        },
        "upstream_request_records": request_records,
        "cleanup": cleanup,
        "assertions": assertions,
        "limitations": [
            "This is a loopback synthetic HTTP/1.1 reverse-mode measurement, not a real provider or TLS/H2 result.",
            "Client read1 arrivals are observable application reads; they are not HTTP/2 frames or guaranteed upstream write boundaries.",
            "IPC emit timestamps are produced in mitmdump; IPC receive timestamps are recorded by this harness.",
            "The ps integrated CPU counters cover mitmdump only; getrusage is separately reported as an upper-bound scope including ps helpers.",
            "No SwiftUI/MainActor instrumentation is performed, so this closes sidecar/IPC long-stream evidence but not UI responsiveness evidence.",
        ],
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mitmdump", required=True, type=pathlib.Path)
    parser.add_argument("--duration-seconds", type=float, default=600.0)
    parser.add_argument("--chunk-interval-ms", type=float, default=100.0)
    parser.add_argument("--resource-sample-interval-seconds", type=float, default=1.0)
    parser.add_argument("--max-sidecar-rss-mib", type=float, default=256.0)
    parser.add_argument("--output", type=pathlib.Path)
    args = parser.parse_args()
    if args.duration_seconds < 0.5:
        parser.error("--duration-seconds must be >= 0.5")
    if args.chunk_interval_ms < 10 or args.chunk_interval_ms > args.duration_seconds * 1000:
        parser.error("--chunk-interval-ms must be >= 10 and <= duration")
    if args.resource_sample_interval_seconds <= 0:
        parser.error("--resource-sample-interval-seconds must be positive")
    if args.max_sidecar_rss_mib <= 0:
        parser.error("--max-sidecar-rss-mib must be positive")
    try:
        report = execute(args)
    except (OSError, RuntimeError, TimeoutError, ValueError, subprocess.SubprocessError) as error:
        print(f"longstream benchmark error: {error}", file=sys.stderr)
        return 2
    encoded = json.dumps(report, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    if args.output is None:
        sys.stdout.write(encoded)
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(encoded, encoding="utf-8")
    return 0 if report["status"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
