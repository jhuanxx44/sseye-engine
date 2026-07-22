#!/usr/bin/env python3
"""Synthetic IPC peer used only by lifecycle tests."""

from __future__ import annotations

import json
import os
import socket
import struct


def read_frame(connection: socket.socket) -> dict[str, object]:
    header = connection.recv(4)
    if len(header) != 4:
        raise RuntimeError("missing frame header")
    size = struct.unpack(">I", header)[0]
    payload = bytearray()
    while len(payload) < size:
        part = connection.recv(size - len(payload))
        if not part:
            raise RuntimeError("truncated frame")
        payload.extend(part)
    return json.loads(payload)


def write_frame(connection: socket.socket, message: dict[str, object]) -> None:
    payload = json.dumps(message, separators=(",", ":")).encode()
    connection.sendall(struct.pack(">I", len(payload)) + payload)


def main() -> None:
    path = os.environ["SSEYE_IPC_SOCKET"]
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    listener.bind(path)
    os.chmod(path, 0o600)
    listener.listen(1)
    try:
        connection, _ = listener.accept()
        try:
            hello = read_frame(connection)
            write_frame(
                connection,
                {
                    "schema_version": 1,
                    "type": "ready",
                    "nonce": hello["nonce"],
                    "mitmproxy_version": "12.2.3",
                    "addon_version": "test",
                    "mode": os.environ.get("SSEYE_CAPTURE_MODE", "reverse"),
                    "listen_address": os.environ.get("SSEYE_LISTEN_ADDRESS", "unknown"),
                },
            )
            try:
                while connection.recv(1):
                    pass
            finally:
                connection.close()
        finally:
            listener.close()
    finally:
        if os.path.exists(path):
            os.unlink(path)


if __name__ == "__main__":
    main()
