#!/usr/bin/env python3
"""Benchmark loopback direct HTTP against pinned mitmdump 12.2.3 reverse mode."""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import math
import os
import pathlib
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any

REPOSITORY_ROOT = pathlib.Path(__file__).resolve().parents[1]
ADDON_PATH = REPOSITORY_ROOT / "sidecar/addon/sseye_addon.py"
PINNED_VERSION = "12.2.3"
sys.path.insert(0, str(REPOSITORY_ROOT))

from sidecar.protocol import FrameDecoder, encode_frame  # noqa: E402
from sidecar.tests.e2e.synthetic_upstream import SyntheticUpstream, fixture_bytes  # noqa: E402


def percentile_nearest_rank(values: list[float], percentile: float) -> float:
    if not values:
        raise ValueError("cannot summarize an empty sample")
    ordered = sorted(values)
    rank = max(1, math.ceil(percentile * len(ordered)))
    return ordered[rank - 1]


def summarize(values: list[float]) -> dict[str, Any]:
    return {
        "count": len(values),
        "median_ms": round(percentile_nearest_rank(values, 0.5), 3),
        "p95_ms": round(percentile_nearest_rank(values, 0.95), 3),
        "raw_ms": [round(value, 3) for value in values],
    }


def validate_mitmdump(path: pathlib.Path) -> pathlib.Path:
    if not path.is_absolute():
        raise ValueError("--mitmdump must be an absolute path")
    if not path.is_file() or not os.access(path, os.X_OK):
        raise ValueError(f"mitmdump is not executable: {path}")
    result = subprocess.run(
        [str(path), "--version"], capture_output=True, text=True, timeout=10, check=False
    )
    version_text = result.stdout + result.stderr
    if result.returncode != 0 or re.search(
        rf"(?im)^mitmproxy:\s*{re.escape(PINNED_VERSION)}(?:\s|$)", version_text
    ) is None:
        raise ValueError(f"mitmdump must report pinned Mitmproxy {PINNED_VERSION}")
    return path.resolve()


def reserve_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def timed_request(port: int, body: bytes) -> tuple[float, bytes]:
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    started = time.monotonic_ns()
    try:
        connection.request(
            "POST", "/v1/responses", body=body,
            headers={"Host": "api.openai.com", "Content-Type": "application/json"},
        )
        response = connection.getresponse()
        if response.status != 200:
            raise RuntimeError(f"synthetic upstream returned HTTP {response.status}")
        first = response.read(1)
        ttft_ms = (time.monotonic_ns() - started) / 1_000_000
        return ttft_ms, first + response.read()
    finally:
        connection.close()


class Sidecar:
    def __init__(self, mitmdump: pathlib.Path, upstream_port: int, temporary: pathlib.Path) -> None:
        self.listen_port = reserve_port()
        self.socket_path = temporary / "ipc.sock"
        self.nonce = secrets.token_hex(24)
        self.log_path = temporary / "sidecar.log"
        environment = os.environ.copy()
        environment.update({
            "SSEYE_IPC_SOCKET": str(self.socket_path),
            "SSEYE_IPC_NONCE": self.nonce,
            "SSEYE_MITMPROXY_VERSION": PINNED_VERSION,
            "SSEYE_CAPTURE_MODE": "reverse",
            "SSEYE_LISTEN_ADDRESS": f"127.0.0.1:{self.listen_port}",
        })
        command = [
            str(mitmdump), "--listen-host", "127.0.0.1", "--listen-port", str(self.listen_port),
            "--mode", f"reverse:http://127.0.0.1:{upstream_port}",
            "--set", "keep_host_header=true", "--set", "connection_strategy=lazy",
            "-q", "-s", str(ADDON_PATH),
        ]
        self._log = self.log_path.open("wb")
        self.process = subprocess.Popen(command, env=environment, stdout=self._log, stderr=subprocess.STDOUT)
        self.client: socket.socket | None = None
        self._reader: threading.Thread | None = None
        self.ipc_message_count = 0
        self.ipc_dropped_total = 0

    def wait_ready(self, timeout: float = 8.0) -> None:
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
            for message in decoder.feed(client.recv(4096)):
                if message.get("type") == "ready":
                    if message.get("mitmproxy_version") != PINNED_VERSION:
                        raise RuntimeError("sidecar IPC reported an unexpected mitmproxy version")
                    client.settimeout(0.2)
                    self.client = client
                    self._reader = threading.Thread(
                        target=self._drain_ipc, args=(decoder,), name="benchmark-ipc-reader", daemon=True
                    )
                    self._reader.start()
                    return
                if message.get("type") == "error":
                    raise RuntimeError(f"sidecar IPC error: {message.get('code')}")

    def _drain_ipc(self, decoder: FrameDecoder) -> None:
        assert self.client is not None
        while self.process.poll() is None:
            try:
                data = self.client.recv(65536)
            except socket.timeout:
                continue
            except OSError:
                return
            if not data:
                return
            try:
                messages = decoder.feed(data)
            except ValueError:
                return
            self.ipc_message_count += len(messages)
            for message in messages:
                self.ipc_dropped_total = max(
                    self.ipc_dropped_total, int(message.get("dropped_total", 0))
                )

    def resource_sample(self) -> dict[str, float | int | None]:
        try:
            result = subprocess.run(
                ["ps", "-o", "rss=", "-o", "%cpu=", "-p", str(self.process.pid)],
                capture_output=True, text=True, timeout=2, check=False,
            )
            fields = result.stdout.split()
            if result.returncode == 0 and len(fields) >= 2:
                return {"rss_bytes": int(fields[0]) * 1024, "cpu_percent": float(fields[1])}
        except (OSError, ValueError, subprocess.SubprocessError):
            pass
        return {"rss_bytes": None, "cpu_percent": None}

    def close(self) -> None:
        if self.client is not None:
            try:
                self.client.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.client.close()
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=2)
        if self._reader is not None:
            self._reader.join(timeout=1)
        self._log.close()


def run_benchmark(mitmdump: pathlib.Path, samples: int, cold_runs: int) -> dict[str, Any]:
    request_body = (REPOSITORY_ROOT / "fixtures/openai/responses-request.json").read_bytes()
    expected = fixture_bytes("/v1/responses")
    direct: list[float] = []
    proxied: list[float] = []
    resources: list[dict[str, float | int | None]] = []
    cold_starts: list[float] = []
    ipc_message_count = 0
    ipc_dropped_total = 0
    with SyntheticUpstream(chunk_interval_seconds=0.0) as upstream:
        for _ in range(cold_runs - 1):
            with tempfile.TemporaryDirectory(prefix="sseye-benchmark-cold-") as directory:
                started = time.monotonic_ns()
                sidecar = Sidecar(mitmdump, upstream.port, pathlib.Path(directory))
                try:
                    sidecar.wait_ready()
                    cold_starts.append((time.monotonic_ns() - started) / 1_000_000)
                finally:
                    sidecar.close()
        with tempfile.TemporaryDirectory(prefix="sseye-benchmark-") as directory:
            started = time.monotonic_ns()
            sidecar = Sidecar(mitmdump, upstream.port, pathlib.Path(directory))
            try:
                sidecar.wait_ready()
                cold_starts.append((time.monotonic_ns() - started) / 1_000_000)
                # One unreported warm-up initializes connection pools and Python code paths.
                _, warm_body = timed_request(sidecar.listen_port, request_body)
                if warm_body != expected:
                    raise RuntimeError("proxied warm-up payload differs from golden fixture")
                for _ in range(samples):
                    direct_ms, direct_body = timed_request(upstream.port, request_body)
                    proxy_ms, proxy_body = timed_request(sidecar.listen_port, request_body)
                    if direct_body != expected or proxy_body != direct_body:
                        raise RuntimeError("direct/proxied client-visible payload bytes differ")
                    direct.append(direct_ms)
                    proxied.append(proxy_ms)
                    resources.append(sidecar.resource_sample())
            finally:
                sidecar.close()
                ipc_message_count = sidecar.ipc_message_count
                ipc_dropped_total = sidecar.ipc_dropped_total
    overhead = [proxy - baseline for baseline, proxy in zip(direct, proxied)]
    rss = [int(item["rss_bytes"]) for item in resources if item["rss_bytes"] is not None]
    cpu = [float(item["cpu_percent"]) for item in resources if item["cpu_percent"] is not None]
    return {
        "schema_version": 1,
        "status": "passed",
        "environment": {
            "mitmproxy_version": PINNED_VERSION,
            "mitmdump_path": str(mitmdump),
            "transport": "loopback HTTP/1.1 reverse proxy",
            "tls": False,
            "http2": False,
            "measurement_clock": "time.monotonic_ns",
            "percentile_method": "nearest-rank",
        },
        "samples": samples,
        "direct_ttft": summarize(direct),
        "proxied_ttft": summarize(proxied),
        "proxy_ttft_overhead": summarize(overhead),
        "cold_start": summarize(cold_starts),
        "sidecar_resources_raw": resources,
        "sidecar_resource_summary": {
            "peak_rss_bytes": max(rss) if rss else None,
            "peak_cpu_percent_snapshot": max(cpu) if cpu else None,
        },
        "ipc": {"messages_drained": ipc_message_count, "dropped_total_observed": ipc_dropped_total},
        "payload": {"bytes": len(expected), "sha256": hashlib.sha256(expected).hexdigest(), "equal": True},
        "limitations": [
            "CPU values are ps snapshots, not integrated CPU time.",
            "RSS covers the mitmdump process and may omit separately spawned descendants.",
            "This script measures local HTTP/1.1 reverse mode; TLS MITM and HTTP/2 require separate evidence.",
            "ITL is not reported because the synthetic fixture uses zero inter-chunk delay in this TTFT benchmark.",
        ],
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mitmdump", required=True, type=pathlib.Path,
                        help="absolute path to the real mitmdump 12.2.3 executable")
    parser.add_argument("--samples", type=int, default=30)
    parser.add_argument("--cold-start-runs", type=int, default=5)
    parser.add_argument("--output", type=pathlib.Path)
    args = parser.parse_args()
    if args.samples < 2 or args.cold_start_runs < 1:
        parser.error("--samples must be >= 2 and --cold-start-runs must be >= 1")
    try:
        mitmdump = validate_mitmdump(args.mitmdump)
        report = run_benchmark(mitmdump, args.samples, args.cold_start_runs)
    except (OSError, RuntimeError, TimeoutError, ValueError, subprocess.SubprocessError) as error:
        print(f"benchmark error: {error}", file=sys.stderr)
        return 2
    encoded = json.dumps(report, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    if args.output:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(encoded, encoding="utf-8")
    else:
        sys.stdout.write(encoded)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
