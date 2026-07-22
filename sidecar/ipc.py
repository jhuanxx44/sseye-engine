"""Local Unix-domain IPC server with nonce authentication and bounded delivery."""

from __future__ import annotations

import os
import queue
import socket
import threading
from typing import Any

from . import ADDON_VERSION, SCHEMA_VERSION
from .protocol import FrameDecoder, encode_frame
from .redaction import redact_text

DEFAULT_QUEUE_LIMIT = 512


class BoundedMessageQueue:
    def __init__(self, maxsize: int = DEFAULT_QUEUE_LIMIT) -> None:
        if maxsize <= 0:
            raise ValueError("queue size must be positive")
        self._queue: queue.Queue[dict[str, Any]] = queue.Queue(maxsize=maxsize)
        self._lock = threading.Lock()
        self.dropped_total = 0

    def put_nowait(self, message: dict[str, Any]) -> bool:
        with self._lock:
            candidate = dict(message)
            try:
                self._queue.put_nowait(candidate)
            except queue.Full:
                # Prefer the newest state (especially flow_end) and make the
                # eviction visible on that same message, even if no later event
                # ever arrives. This never waits on the IPC consumer.
                try:
                    evicted = self._queue.get_nowait()
                except queue.Empty:
                    # The consumer made room between Full and get_nowait.
                    self._queue.put_nowait(candidate)
                    return True
                self.dropped_total += 1
                candidate["dropped_since_last"] = int(
                    evicted.get("dropped_since_last", 0)
                ) + 1
                candidate["dropped_total"] = self.dropped_total
                self._queue.put_nowait(candidate)
                return False
            return True

    def get(self, timeout: float | None = None) -> dict[str, Any]:
        return self._queue.get(timeout=timeout)


class IPCServer:
    """Owns a mode-0600 socket and accepts one authenticated host connection."""

    def __init__(
        self,
        socket_path: str,
        nonce: str,
        *,
        queue_limit: int = DEFAULT_QUEUE_LIMIT,
        addon_version: str = ADDON_VERSION,
        mitmproxy_version: str = "unknown",
        mode: str = "reverse",
        listen_address: str = "unknown",
    ) -> None:
        if not os.path.isabs(socket_path):
            raise ValueError("socket path must be absolute")
        if not nonce:
            raise ValueError("nonce must not be empty")
        self.socket_path = socket_path
        self._nonce = nonce
        self._nonce_consumed = False
        self._messages = BoundedMessageQueue(queue_limit)
        self._addon_version = addon_version
        self._mitmproxy_version = mitmproxy_version
        self._mode = mode
        self._listen_address = listen_address
        self._listener: socket.socket | None = None
        self._client: socket.socket | None = None
        self._closed = threading.Event()
        self._ready = threading.Event()
        self._thread: threading.Thread | None = None
        self._owns_socket_path = False

    @property
    def dropped_total(self) -> int:
        return self._messages.dropped_total

    def start(self) -> None:
        if self._thread is not None:
            raise RuntimeError("IPC server already started")
        if os.path.lexists(self.socket_path):
            raise FileExistsError(f"IPC socket path already exists: {self.socket_path}")
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            listener.bind(self.socket_path)
            self._owns_socket_path = True
            os.chmod(self.socket_path, 0o600)
            listener.listen(1)
            listener.settimeout(0.1)
        except Exception:
            listener.close()
            if self._owns_socket_path and os.path.lexists(self.socket_path):
                os.unlink(self.socket_path)
                self._owns_socket_path = False
            raise
        self._listener = listener
        self._thread = threading.Thread(target=self._run, name="sseye-ipc", daemon=True)
        self._thread.start()

    def emit(self, message: dict[str, Any]) -> bool:
        candidate = dict(message)
        candidate["schema_version"] = SCHEMA_VERSION
        return self._messages.put_nowait(candidate)

    def close(self) -> None:
        self._closed.set()
        for active_socket in (self._client, self._listener):
            if active_socket is not None:
                try:
                    active_socket.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                active_socket.close()
        if self._thread is not None and self._thread is not threading.current_thread():
            self._thread.join(timeout=1)
        if self._owns_socket_path and os.path.lexists(self.socket_path):
            os.unlink(self.socket_path)
            self._owns_socket_path = False

    def _run(self) -> None:
        assert self._listener is not None
        while not self._closed.is_set() and not self._nonce_consumed:
            try:
                client, _ = self._listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            self._client = client
            if self._authenticate(client):
                self._nonce_consumed = True
                self._ready.set()
                # A successfully consumed nonce cannot authenticate a second client.
                self._listener.close()
                self._listener = None
                self._write_messages(client)
                return
            client.close()
            self._client = None

    def _authenticate(self, client: socket.socket) -> bool:
        client.settimeout(2)
        decoder = FrameDecoder()
        try:
            while not self._closed.is_set():
                data = client.recv(4096)
                if not data:
                    return False
                messages = decoder.feed(data)
                if not messages:
                    continue
                hello = messages[0]
                valid = hello.get("type") == "hello" and hello.get("nonce") == self._nonce
                if not valid:
                    client.sendall(
                        encode_frame(
                            {
                                "schema_version": SCHEMA_VERSION,
                                "type": "error",
                                "code": "invalid_handshake",
                                "message": "hello nonce or message type is invalid",
                            }
                        )
                    )
                    return False
                client.sendall(
                    encode_frame(
                        {
                            "schema_version": SCHEMA_VERSION,
                            "type": "ready",
                            "nonce": self._nonce,
                            "addon_version": self._addon_version,
                            "mitmproxy_version": self._mitmproxy_version,
                            "mode": self._mode,
                            "listen_address": self._listen_address,
                        }
                    )
                )
                client.settimeout(None)
                return True
        except (OSError, ValueError) as error:
            # The process host may choose to surface this sanitized diagnostic.
            _ = redact_text(str(error))
            return False
        return False

    def _write_messages(self, client: socket.socket) -> None:
        while not self._closed.is_set():
            try:
                message = self._messages.get(timeout=0.1)
                client.sendall(encode_frame(message))
            except queue.Empty:
                continue
            except (OSError, ValueError):
                return
