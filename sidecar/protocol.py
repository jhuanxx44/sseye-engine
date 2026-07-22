"""Versioned, length-prefixed JSON framing for the local sidecar IPC."""

from __future__ import annotations

import json
import struct
from typing import Any

from . import SCHEMA_VERSION

MAX_MESSAGE_BYTES = 1024 * 1024
_LENGTH_SIZE = 4


def encode_frame(message: dict[str, Any]) -> bytes:
    if message.get("schema_version") != SCHEMA_VERSION:
        raise ValueError("message must use schema_version=1")
    try:
        payload = json.dumps(
            message, ensure_ascii=False, separators=(",", ":"), allow_nan=False
        ).encode("utf-8")
    except (TypeError, ValueError) as error:
        raise ValueError("message is not valid JSON") from error
    if len(payload) > MAX_MESSAGE_BYTES:
        raise ValueError("message exceeds the 1 MiB IPC limit")
    return struct.pack(">I", len(payload)) + payload


class FrameDecoder:
    """Incrementally decodes arbitrarily split framed JSON messages."""

    def __init__(self) -> None:
        self._buffer = bytearray()
        self._expected_length: int | None = None

    def feed(self, data: bytes) -> list[dict[str, Any]]:
        self._buffer.extend(data)
        messages: list[dict[str, Any]] = []
        while True:
            if self._expected_length is None:
                if len(self._buffer) < _LENGTH_SIZE:
                    break
                self._expected_length = struct.unpack(">I", self._buffer[:4])[0]
                del self._buffer[:4]
                if self._expected_length > MAX_MESSAGE_BYTES:
                    self._expected_length = None
                    self._buffer.clear()
                    raise ValueError("incoming message exceeds the 1 MiB IPC limit")
            if len(self._buffer) < self._expected_length:
                break
            payload = bytes(self._buffer[: self._expected_length])
            del self._buffer[: self._expected_length]
            self._expected_length = None
            try:
                message = json.loads(payload)
            except (UnicodeDecodeError, json.JSONDecodeError) as error:
                raise ValueError("incoming message is not valid UTF-8 JSON") from error
            if not isinstance(message, dict):
                raise ValueError("incoming JSON message must be an object")
            if message.get("schema_version") != SCHEMA_VERSION:
                raise ValueError("unsupported schema_version")
            messages.append(message)
        return messages
