"""Thin mitmproxy addon: allowlist, redact, timestamp, and enqueue IPC events.

The stream callback always returns the exact bytes supplied by mitmproxy. Captured
payloads are copied, bounded, and redacted independently of client forwarding.
"""

from __future__ import annotations

import base64
import importlib.metadata
import os
import sys
import threading
import time
import zlib
from collections.abc import Callable, Mapping
from pathlib import Path
from typing import Any, Protocol

# `mitmdump -s /absolute/path/sseye_addon.py` does not guarantee repository root
# is on sys.path. This adds only the vendored sidecar's own package root.
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from sidecar import SCHEMA_VERSION
from sidecar.allowlist import classify_target
from sidecar.ipc import IPCServer
from sidecar.redaction import redact_headers, redact_json_bytes, redact_text, redact_url

_MAX_CAPTURED_PAYLOAD_BYTES = 512 * 1024


class EventSink(Protocol):
    def emit(self, message: dict[str, Any]) -> bool: ...


class _DiscardSink:
    def emit(self, message: dict[str, Any]) -> bool:
        return False


class SSEyeAddon:
    def __init__(
        self,
        sink: EventSink | None = None,
        *,
        clock_ns: Callable[[], int] = time.monotonic_ns,
    ) -> None:
        self._sink: EventSink = sink or _DiscardSink()
        self._clock_ns = clock_ns
        self._sequences: dict[str, int] = {}
        self._providers: dict[str, str] = {}
        self._gzip_decoders: dict[str, Any] = {}
        self._unsupported_encodings: set[str] = set()
        self._observation_failures: set[str] = set()
        self._lock = threading.Lock()
        self._server: IPCServer | None = None

    def load(self, loader: Any) -> None:
        """mitmproxy lifecycle hook; validate and prepare IPC configuration."""
        if self._server is not None or not isinstance(self._sink, _DiscardSink):
            return
        socket_path = os.environ.get("SSEYE_IPC_SOCKET")
        nonce = os.environ.get("SSEYE_IPC_NONCE")
        if not socket_path or not nonce:
            raise RuntimeError("SSEYE_IPC_SOCKET and SSEYE_IPC_NONCE are required")
        mitmproxy_version = os.environ.get("SSEYE_MITMPROXY_VERSION")
        if not mitmproxy_version:
            try:
                mitmproxy_version = importlib.metadata.version("mitmproxy")
            except importlib.metadata.PackageNotFoundError:
                mitmproxy_version = "unknown"
        self._server = IPCServer(
            socket_path,
            nonce,
            mitmproxy_version=mitmproxy_version,
            mode=os.environ.get("SSEYE_CAPTURE_MODE", "reverse"),
            listen_address=os.environ.get("SSEYE_LISTEN_ADDRESS", "unknown"),
        )

    def running(self) -> None:
        """Expose the socket only once mitmproxy has completed startup."""
        if self._server is not None and isinstance(self._sink, _DiscardSink):
            self._server.start()
            self._sink = self._server

    def done(self) -> None:
        if self._server is not None:
            self._server.close()
            self._server = None

    def requestheaders(self, flow: Any) -> None:
        request = flow.request
        provider = classify_target(str(request.host), str(request.path))
        if provider is None:
            host_header = _header_value(request.headers, "host")
            if host_header is not None:
                provider = classify_target(host_header, str(request.path))
        if provider is None:
            # In reverse mode the client-facing Host can be loopback. The resolved
            # server connection is the second exact signal, never a suffix match.
            server_address = getattr(getattr(flow, "server_conn", None), "address", None)
            if server_address:
                provider = classify_target(str(server_address[0]), str(request.path))
        if provider is None:
            return
        flow_id = str(flow.id)
        with self._lock:
            self._providers[flow_id] = provider
            self._sequences[flow_id] = 0
        self._emit(
            flow_id,
            "request_start",
            provider=provider,
            method=str(request.method),
            url=redact_url(str(request.pretty_url)),
            headers=_redacted_header_pairs(request.headers),
        )

    def request(self, flow: Any) -> None:
        flow_id = str(flow.id)
        if not self._observed(flow_id):
            return
        content = flow.request.raw_content or b""
        original = bytes(content)
        captured = redact_json_bytes(original)
        self._emit(
            flow_id,
            "request_body",
            **_payload_fields(captured, original_byte_count=len(original)),
        )

    def responseheaders(self, flow: Any) -> None:
        flow_id = str(flow.id)
        if not self._observed(flow_id):
            return
        response = flow.response
        self._emit(
            flow_id,
            "response_headers",
            status_code=int(response.status_code),
            headers=_redacted_header_pairs(response.headers),
        )
        content_encoding = (_header_value(response.headers, "content-encoding") or "identity").strip().casefold()
        if content_encoding == "gzip":
            with self._lock:
                self._gzip_decoders[flow_id] = zlib.decompressobj(16 + zlib.MAX_WBITS)
        elif content_encoding not in ("", "identity"):
            with self._lock:
                self._unsupported_encodings.add(flow_id)
            self._emit(
                flow_id,
                "observation_error",
                category="content_encoding",
                message=f"Unsupported Content-Encoding for observation: {redact_text(content_encoding)}",
            )
        response.stream = self._stream_callback(flow_id)

    def response(self, flow: Any) -> None:
        flow_id = str(flow.id)
        if not self._observed(flow_id):
            return
        self._finish_gzip_observation(flow_id)
        status_code = int(flow.response.status_code) if flow.response is not None else None
        self._emit(flow_id, "flow_end", status_code=status_code, reason="response_complete")
        self._forget(flow_id)

    def error(self, flow: Any) -> None:
        flow_id = str(flow.id)
        if not self._observed(flow_id):
            return
        error_message = getattr(flow.error, "msg", None) or str(flow.error or "transport error")
        cancelled = str(error_message).strip().casefold() == "client disconnected."
        self._emit(
            flow_id,
            "flow_error",
            category="cancelled" if cancelled else "transport",
            message=redact_text(str(error_message)),
        )
        self._emit(
            flow_id,
            "flow_end",
            status_code=None,
            reason="cancelled" if cancelled else "transport_error",
        )
        self._forget(flow_id)

    def _stream_callback(self, flow_id: str) -> Callable[[bytes], bytes]:
        def capture(chunk: bytes) -> bytes:
            forwarded = chunk
            with self._lock:
                decoder = self._gzip_decoders.get(flow_id)
                skip_observation = flow_id in self._unsupported_encodings or flow_id in self._observation_failures
            if skip_observation:
                return forwarded
            wire_byte_count = len(chunk)
            if decoder is not None:
                try:
                    observation, observation_byte_count = _bounded_gzip_decompress(decoder, chunk)
                except zlib.error:
                    self._fail_gzip_observation(flow_id)
                    return forwarded
            else:
                observation = chunk
                observation_byte_count = len(chunk)
            captured = redact_text(observation.decode("utf-8", errors="replace")).encode("utf-8")
            self._emit(
                flow_id,
                "response_body_chunk",
                **_payload_fields(captured, original_byte_count=observation_byte_count),
                wire_byte_count=wire_byte_count,
            )
            return forwarded

        return capture

    def _finish_gzip_observation(self, flow_id: str) -> None:
        with self._lock:
            decoder = self._gzip_decoders.pop(flow_id, None)
            failed = flow_id in self._observation_failures
        if decoder is None or failed:
            return
        try:
            tail = decoder.flush(_MAX_CAPTURED_PAYLOAD_BYTES + 1)
        except zlib.error:
            self._fail_gzip_observation(flow_id)
            return
        if not decoder.eof:
            self._fail_gzip_observation(flow_id)
            return
        if tail:
            captured = redact_text(tail.decode("utf-8", errors="replace")).encode("utf-8")
            self._emit(
                flow_id,
                "response_body_chunk",
                **_payload_fields(captured, original_byte_count=len(tail)),
                wire_byte_count=0,
                observation_flush=True,
            )

    def _fail_gzip_observation(self, flow_id: str) -> None:
        with self._lock:
            if flow_id in self._observation_failures:
                return
            self._observation_failures.add(flow_id)
            self._gzip_decoders.pop(flow_id, None)
        self._emit(
            flow_id,
            "observation_error",
            category="content_encoding",
            message="gzip response could not be decoded for observation",
        )

    def _observed(self, flow_id: str) -> bool:
        with self._lock:
            return flow_id in self._providers

    def _emit(self, flow_id: str, message_type: str, **fields: Any) -> None:
        with self._lock:
            if flow_id not in self._sequences:
                return
            self._sequences[flow_id] += 1
            sequence = self._sequences[flow_id]
        self._sink.emit(
            {
                "schema_version": SCHEMA_VERSION,
                "type": message_type,
                "flow_id": flow_id,
                "sequence": sequence,
                "monotonic_ns": self._clock_ns(),
                **fields,
            }
        )

    def _forget(self, flow_id: str) -> None:
        with self._lock:
            self._providers.pop(flow_id, None)
            self._sequences.pop(flow_id, None)
            self._gzip_decoders.pop(flow_id, None)
            self._unsupported_encodings.discard(flow_id)
            self._observation_failures.discard(flow_id)


def _header_items(headers: Any) -> list[tuple[str, str]]:
    fields = getattr(headers, "fields", None)
    if fields is not None:
        return [
            (
                name.decode("latin-1") if isinstance(name, bytes) else str(name),
                value.decode("latin-1") if isinstance(value, bytes) else str(value),
            )
            for name, value in fields
        ]
    if isinstance(headers, Mapping):
        return [(str(name), str(value)) for name, value in headers.items()]
    return []


def _header_value(headers: Any, expected_name: str) -> str | None:
    for name, value in _header_items(headers):
        if name.lower() == expected_name.lower():
            return value
    return None


def _redacted_header_pairs(headers: Any) -> list[list[str]]:
    """Serialize headers in the stable IPC v1 pair-array shape Swift decodes."""
    return [list(item) for item in redact_headers(_header_items(headers)).items()]


def _bounded_gzip_decompress(decoder: Any, chunk: bytes) -> tuple[bytes, int]:
    """Advance the inflater fully while retaining at most one capture payload."""
    retained = bytearray()
    total_byte_count = 0
    pending = chunk
    while pending:
        output = decoder.decompress(pending, _MAX_CAPTURED_PAYLOAD_BYTES + 1)
        total_byte_count += len(output)
        if len(retained) <= _MAX_CAPTURED_PAYLOAD_BYTES:
            remaining = _MAX_CAPTURED_PAYLOAD_BYTES + 1 - len(retained)
            retained.extend(output[:remaining])
        pending = decoder.unconsumed_tail
    return bytes(retained), total_byte_count


def _payload_fields(
    payload: bytes, *, original_byte_count: int | None = None
) -> dict[str, Any]:
    original_size = len(payload) if original_byte_count is None else original_byte_count
    bounded = payload[:_MAX_CAPTURED_PAYLOAD_BYTES]
    result: dict[str, Any] = {
        "byte_count": original_size,
        "truncated": len(payload) > len(bounded),
    }
    try:
        result["payload_utf8"] = bounded.decode("utf-8")
    except UnicodeDecodeError:
        result["payload_base64"] = base64.b64encode(bounded).decode("ascii")
        result["payload_encoding"] = "base64"
    return result


addons = [SSEyeAddon()]
