#!/usr/bin/env python3
"""Run four official SDKs through real mitmdump and a loopback upstream."""

from __future__ import annotations

import argparse
import json
import os
import secrets
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from sidecar.tests.e2e.run_synthetic_e2e import IPCReader, reserve_port, wait_until_port_closed
from sidecar.tests.e2e.synthetic_upstream import SyntheticUpstream


REPOSITORY_ROOT = Path(__file__).resolve().parents[2]
ADDON_PATH = REPOSITORY_ROOT / "sidecar/addon/sseye_addon.py"
TARGET_PROBE_PATH = Path(__file__).resolve().parent / "target_probe_addon.py"
SYNTHETIC_SECRET = b"sk-test-redacted"


def run_case(
    *,
    name: str,
    provider: str,
    endpoint: str,
    command: list[str],
    mitmdump: Path,
) -> dict[str, Any]:
    with SyntheticUpstream(chunk_interval_seconds=0.01) as upstream, tempfile.TemporaryDirectory(
        prefix=f"sseye-sdk-{name}-"
    ) as temporary:
        temporary_path = Path(temporary)
        listen_port = reserve_port()
        socket_path = temporary_path / "ipc.sock"
        log_path = temporary_path / "mitmdump.log"
        target_probe_path = temporary_path / "targets.ndjson"
        nonce = secrets.token_hex(24)
        environment = os.environ.copy()
        environment.update(
            {
                "SSEYE_IPC_SOCKET": str(socket_path),
                "SSEYE_IPC_NONCE": nonce,
                "SSEYE_MITMPROXY_VERSION": "12.2.3",
                "SSEYE_CAPTURE_MODE": "reverse",
                "SSEYE_LISTEN_ADDRESS": f"127.0.0.1:{listen_port}",
                "SSEYE_SDK_TARGET_PROBE": str(target_probe_path),
            }
        )
        mitm_command = [
            str(mitmdump),
            "--listen-host",
            "127.0.0.1",
            "--listen-port",
            str(listen_port),
            "--mode",
            f"reverse:http://127.0.0.1:{upstream.port}",
            "--set",
            "keep_host_header=true",
            "--set",
            "connection_strategy=lazy",
            "-q",
            "-s",
            str(ADDON_PATH),
            "-s",
            str(TARGET_PROBE_PATH),
        ]
        with log_path.open("wb") as log:
            process = subprocess.Popen(
                mitm_command, env=environment, stdout=log, stderr=subprocess.STDOUT
            )
        ipc = IPCReader(socket_path, nonce, process)
        client_result: subprocess.CompletedProcess[str] | None = None
        try:
            ipc.connect()
            client_environment = environment.copy()
            client_environment["SSEYE_PROXY_BASE_URL"] = f"http://127.0.0.1:{listen_port}"
            client_environment["SSEYE_PROXY_PORT"] = str(listen_port)
            client_result = subprocess.run(
                command,
                cwd=REPOSITORY_ROOT,
                env=client_environment,
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=20,
                check=False,
            )
            if client_result.returncode != 0:
                raise AssertionError(
                    f"{name} client failed ({client_result.returncode})\n"
                    f"stdout: {client_result.stdout[-2000:]}\n"
                    f"stderr: {client_result.stderr[-2000:]}"
                )
            parsed = json.loads(client_result.stdout.strip().splitlines()[-1])
            if parsed.get("completed") is not True or not parsed.get("text") or not parsed.get("usage"):
                raise AssertionError(f"{name} did not report text/completion/usage: {parsed!r}")
            try:
                ipc.wait_for_flow_end()
            except TimeoutError as error:
                targets = target_probe_path.read_text(encoding="utf-8") if target_probe_path.exists() else ""
                raise AssertionError(f"{name} was not captured; target signals={targets.strip()!r}") from error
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
        log_bytes = log_path.read_bytes()
        captured_bytes = json.dumps(
            [ipc.ready, *ipc.messages], ensure_ascii=False, sort_keys=True
        ).encode("utf-8")
        client_bytes = (
            ((client_result.stdout + client_result.stderr).encode("utf-8"))
            if client_result is not None
            else b""
        )
        for location, content in (
            ("IPC", captured_bytes),
            ("mitmdump output", log_bytes),
            ("SDK output", client_bytes),
        ):
            if SYNTHETIC_SECRET in content:
                raise AssertionError(f"synthetic credential leaked to {location}")

        message_types = [message.get("type") for message in ipc.messages]
        required = {
            "request_start",
            "request_body",
            "response_headers",
            "response_body_chunk",
            "flow_end",
        }
        if missing := required.difference(message_types):
            raise AssertionError(f"{name} missing IPC messages: {sorted(missing)}")
        request_start = next(message for message in ipc.messages if message.get("type") == "request_start")
        if request_start.get("provider") != provider:
            raise AssertionError(f"{name} provider classification mismatch: {request_start!r}")
        if "[REDACTED]" not in json.dumps(request_start):
            raise AssertionError(f"{name} Authorization was not observably redacted")
        records = upstream.records
        if len(records) != 1 or records[0].endpoint != endpoint:
            raise AssertionError(f"{name} upstream request mismatch: {records!r}")
        if socket_path.exists():
            raise AssertionError(f"{name} left orphan IPC socket")
        if process.returncode not in (0, -15):
            raise AssertionError(
                f"{name} mitmdump exited unexpectedly ({process.returncode}): "
                f"{log_bytes.decode('utf-8', errors='replace')[-1000:]}"
            )
        return {
            "sdk": name,
            "provider": provider,
            "endpoint": endpoint,
            "text": parsed["text"],
            "usage": parsed["usage"],
            "ipc_messages": len(ipc.messages),
            "captured_chunks": message_types.count("response_body_chunk"),
            "secret_absent": True,
        }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--mitmdump", required=True, type=Path)
    parser.add_argument("--python", required=True, type=Path)
    parser.add_argument("--node", required=True, type=Path)
    parser.add_argument("--node-client-dir", required=True, type=Path)
    args = parser.parse_args()
    scripts = Path(__file__).resolve().parent
    cases = [
        ("openai-python", "openai", "/v1/responses", [str(args.python), str(scripts / "python_openai.py")]),
        ("anthropic-python", "anthropic", "/v1/messages", [str(args.python), str(scripts / "python_anthropic.py")]),
        ("openai-node", "openai", "/v1/responses", [str(args.node), str(args.node_client_dir / "node_openai.mjs")]),
        ("anthropic-node", "anthropic", "/v1/messages", [str(args.node), str(args.node_client_dir / "node_anthropic.mjs")]),
    ]
    results = [
        run_case(
            name=name,
            provider=provider,
            endpoint=endpoint,
            command=command,
            mitmdump=args.mitmdump.resolve(),
        )
        for name, provider, endpoint, command in cases
    ]
    print(json.dumps({"status": "passed", "cases": results}, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
