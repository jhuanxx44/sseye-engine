#!/usr/bin/env python3
"""Reproduce SSEye's loopback TLS/H1 + TLS/H2 reverse-proxy matrix."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import secrets
import shutil
import socket
import stat
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Any

from sidecar.tests.e2e.run_synthetic_e2e import IPCReader, wait_until_port_closed


ROOT = Path(__file__).resolve().parents[2]
ADDON = ROOT / "sidecar/addon/sseye_addon.py"
UPSTREAM = Path(__file__).with_name("tls_h2_upstream.js")
LOOPBACK_ROUTER = Path(__file__).with_name("loopback_router.py")
REQUEST = ROOT / "fixtures/openai/responses-request.json"
PINNED_MITM_VERSION = "12.2.3"
HEADER_SECRET = "synthetic-transport-secret-91a7"
QUERY_SECRET = "synthetic-transport-query-4b2d"
COOKIE_SECRET = "synthetic-transport-cookie-22ef"


def reserve_port() -> int:
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def check_tool(command: list[str], expected: str) -> str:
    completed = subprocess.run(command, capture_output=True, text=True, check=False)
    output = completed.stdout + completed.stderr
    if completed.returncode != 0 or expected not in output:
        raise RuntimeError(f"tool check failed: {' '.join(command)} (expected {expected!r})")
    return output.splitlines()[0] if output.splitlines() else expected


def self_test() -> dict[str, Any]:
    if not UPSTREAM.is_file() or not LOOPBACK_ROUTER.is_file() or not REQUEST.is_file() or not ADDON.is_file():
        raise RuntimeError("transport matrix repository inputs are incomplete")
    node_version = check_tool(["node", "--version"], "v20.")
    curl_version = check_tool(["curl", "--version"], "HTTP2")
    # macOS ships LibreSSL while development environments may provide OpenSSL.
    # The matrix only relies on the shared `req -x509 -addext` CLI surface.
    openssl_version = check_tool(["openssl", "version"], "SSL")
    source = UPSTREAM.read_text(encoding="utf-8")
    for required in ("node:http2", "allowHTTP1: true", "createSecureServer"):
        if required not in source:
            raise RuntimeError(f"upstream config missing {required!r}")
    return {
        "status": "self-test-passed",
        "node": node_version,
        "curl": curl_version,
        "openssl": openssl_version,
        "network_or_trust_modified": False,
    }


def generate_certificate(directory: Path) -> tuple[Path, Path]:
    key = directory / "upstream-key.pem"
    cert = directory / "upstream-cert.pem"
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes",
            "-days", "1", "-subj", "/CN=localhost",
            "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
            "-keyout", str(key), "-out", str(cert),
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    key.chmod(stat.S_IRUSR | stat.S_IWUSR)
    cert.chmod(stat.S_IRUSR | stat.S_IWUSR)
    return key, cert


def wait_for_line(process: subprocess.Popen[str], timeout: float = 5.0) -> str:
    deadline = time.monotonic() + timeout
    assert process.stdout is not None
    while time.monotonic() < deadline:
        line = process.stdout.readline()
        if line:
            return line
        if process.poll() is not None:
            raise RuntimeError(f"upstream exited during startup ({process.returncode})")
    raise TimeoutError("upstream readiness timed out")


def curl_request(port: int, protocol: str, output: Path, verbose: Path) -> dict[str, Any]:
    protocol_flag = "--http2" if protocol == "h2" else "--http1.1"
    url = f"https://api.openai.com:{port}/v1/responses?api_key={QUERY_SECRET}&safe=synthetic"
    command = [
        "curl", "--silent", "--show-error", "--fail-with-body", "--insecure", "--noproxy", "*",
        "--no-buffer", "--verbose", protocol_flag,
        "--resolve", f"api.openai.com:{port}:127.0.0.1", "--request", "POST",
        "--header", "Host: api.openai.com",
        "--header", f"Authorization: Bearer {HEADER_SECRET}",
        "--header", f"Cookie: session={COOKIE_SECRET}",
        "--header", "Content-Type: application/json",
        "--data-binary", f"@{REQUEST}", "--output", str(output), url,
    ]
    with verbose.open("wb") as error:
        completed = subprocess.run(command, stdout=subprocess.DEVNULL, stderr=error, check=False)
    if completed.returncode != 0:
        tail = verbose.read_text(errors="replace")[-2000:]
        raise RuntimeError(f"curl {protocol} failed ({completed.returncode}): {tail}")
    evidence = verbose.read_text(errors="replace")
    if protocol == "h2" and "ALPN: server accepted h2" not in evidence:
        raise AssertionError("curl verbose output has no client-to-proxy HTTP/2/ALPN evidence")
    if protocol == "h1" and "ALPN: server accepted http/1.1" not in evidence:
        raise AssertionError("curl verbose output has no client-to-proxy HTTP/1.1 evidence")
    return {"curl_protocol_evidence": "h2" if protocol == "h2" else "http/1.1"}


def assert_redacted(ipc: IPCReader, log: bytes) -> None:
    serialized = json.dumps([ipc.ready, *ipc.messages], sort_keys=True).encode()
    for value in (HEADER_SECRET, QUERY_SECRET, COOKIE_SECRET):
        if value.encode() in serialized or value.encode() in log:
            raise AssertionError("synthetic secret reached IPC or sidecar log")
    start = next(message for message in ipc.messages if message.get("type") == "request_start")
    if "[REDACTED]" not in json.dumps(start):
        raise AssertionError("request_start did not preserve a redaction marker")


def run_protocol(mitmdump: Path, protocol: str, upstream_port: int, work: Path) -> dict[str, Any]:
    direct_body = work / f"direct-{protocol}.bin"
    proxy_body = work / f"proxy-{protocol}.bin"
    direct_verbose = work / f"direct-{protocol}.verbose"
    proxy_verbose = work / f"proxy-{protocol}.verbose"
    curl_request(upstream_port, protocol, direct_body, direct_verbose)

    listen_port = reserve_port()
    socket_path = work / f"ipc-{protocol}.sock"
    log_path = work / f"mitmdump-{protocol}.log"
    confdir = work / f"mitmproxy-conf-{protocol}"
    confdir.mkdir(mode=0o700)
    nonce = secrets.token_hex(24)
    environment = os.environ.copy()
    environment.update({
        "SSEYE_IPC_SOCKET": str(socket_path),
        "SSEYE_IPC_NONCE": nonce,
        "SSEYE_MITMPROXY_VERSION": PINNED_MITM_VERSION,
        "SSEYE_CAPTURE_MODE": "reverse",
        "SSEYE_LISTEN_ADDRESS": f"127.0.0.1:{listen_port}",
        "SSEYE_SYNTHETIC_UPSTREAM_PORT": str(upstream_port),
    })
    command = [
        str(mitmdump), "--listen-host", "127.0.0.1", "--listen-port", str(listen_port),
        "--mode", "reverse:https://api.openai.com",
        "--set", "ssl_insecure=true", "--set", "keep_host_header=true",
        "--set", "connection_strategy=lazy", "--set", f"confdir={confdir}",
        "-q", "-s", str(ADDON), "-s", str(LOOPBACK_ROUTER),
    ]
    with log_path.open("wb") as log_handle:
        process = subprocess.Popen(command, env=environment, stdout=log_handle, stderr=subprocess.STDOUT)
    ipc = IPCReader(socket_path, nonce, process)
    try:
        ipc.connect()
        try:
            client_evidence = curl_request(listen_port, protocol, proxy_body, proxy_verbose)
        except RuntimeError as error:
            raise RuntimeError(f"{error}; mitm={log_path.read_text(errors='replace')[-2000:]}") from error
        try:
            ipc.wait_for_flow_end()
        except TimeoutError as error:
            observed = [message.get("type") for message in ipc.messages]
            raise TimeoutError(
                f"{error}; upstream_port={upstream_port}; listen_port={listen_port}; observed={observed}; "
                f"mitm={log_path.read_text(errors='replace')[-1200:]}; "
                f"curl={proxy_verbose.read_text(errors='replace')[-1200:]}"
            ) from error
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
    log = log_path.read_bytes()
    if process.returncode not in (0, -15):
        raise RuntimeError(f"mitmdump exited unexpectedly ({process.returncode}): {log[-2000:]!r}")
    assert_redacted(ipc, log)
    if direct_body.read_bytes() != proxy_body.read_bytes():
        raise AssertionError(f"{protocol} direct/proxied response bytes differ")
    chunks = [message for message in ipc.messages if message.get("type") == "response_body_chunk"]
    reconstructed = b"".join(message.get("payload_utf8", "").encode() for message in chunks)
    if reconstructed != proxy_body.read_bytes():
        raise AssertionError(f"{protocol} IPC response chunks differ from client response bytes")
    types = [message.get("type") for message in ipc.messages]
    required = {"request_start", "request_body", "response_headers", "response_body_chunk", "flow_end"}
    if missing := required.difference(types):
        raise AssertionError(f"{protocol} missing IPC messages: {sorted(missing)}")
    return {
        "client_to_proxy": f"TLS/{client_evidence['curl_protocol_evidence']}",
        "response_sha256": hashlib.sha256(proxy_body.read_bytes()).hexdigest(),
        "response_bytes": proxy_body.stat().st_size,
        "response_byte_equal": True,
        "ipc_chunk_byte_equal": True,
        "ipc_messages": len(ipc.messages),
        "cleanup": "passed",
    }


def read_records(path: Path) -> list[dict[str, Any]]:
    return [json.loads(line) for line in path.read_text().splitlines() if line]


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
    mitmdump = args.mitmdump.resolve()
    version = check_tool([str(mitmdump), "--version"], f"Mitmproxy: {PINNED_MITM_VERSION}")
    with tempfile.TemporaryDirectory(prefix="sseye-transport-matrix-") as temporary:
        work = Path(temporary)
        work.chmod(0o700)
        key, cert = generate_certificate(work)
        records_path = work / "upstream.ndjson"
        upstream_port = reserve_port()
        upstream = subprocess.Popen(
            ["node", str(UPSTREAM), str(key), str(cert), str(records_path), str(upstream_port)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            ready = json.loads(wait_for_line(upstream))
            if ready != {"type": "ready", "port": upstream_port}:
                raise RuntimeError(f"unexpected upstream readiness: {ready!r}")
            results = [run_protocol(mitmdump, protocol, upstream_port, work) for protocol in ("h1", "h2")]
        finally:
            if upstream.poll() is None:
                upstream.terminate()
                try:
                    upstream.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    upstream.kill()
                    upstream.wait(timeout=1)
        records = read_records(records_path)
        if len(records) != 4:
            raise AssertionError(f"expected four upstream requests, got {len(records)}")
        expected_body = REQUEST.read_bytes()
        for record in records:
            if record["path"] != f"/v1/responses?api_key={QUERY_SECRET}&safe=synthetic":
                raise AssertionError(f"upstream path changed: {record['path']!r}")
            if record["authority"] != "api.openai.com":
                raise AssertionError(f"upstream authority/Host changed: {record['authority']!r}")
            if base64.b64decode(record["body_base64"]) != expected_body:
                raise AssertionError("upstream request body bytes changed")
        # Records are direct h1, proxied h1, direct h2, proxied h2. The H2 case
        # must stay H2 on both TLS legs; the retained H1 case stays H1 end-to-end.
        for index in (2, 3):
            if records[index]["http_version"] != "2.0" or records[index]["alpn_protocol"] != "h2":
                raise AssertionError(f"upstream H2 negotiation absent in record {index}: {records[index]!r}")
        for index in (0, 1):
            if records[index]["http_version"] != "1.1" or records[index]["alpn_protocol"] != "http/1.1":
                raise AssertionError(f"upstream HTTP/1.1 negotiation absent in record {index}: {records[index]!r}")
        for result, proxied_record in zip(results, (records[1], records[3])):
            result["proxy_to_upstream"] = f"TLS/{proxied_record['alpn_protocol']}"
            result["host_path_preserved"] = True
            result["request_byte_equal"] = True
        print(json.dumps({
            "status": "passed", "mitmdump": version, "upstream": "Node 20 built-in http2",
            "temporary_credentials_cleaned_on_exit": True, "system_trust_modified": False,
            "http3": "not-tested", "cases": results,
        }, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
