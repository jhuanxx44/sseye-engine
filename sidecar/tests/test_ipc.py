import os
import socket
import stat
import tempfile
import time
import unittest

from sidecar.ipc import BoundedMessageQueue, IPCServer
from sidecar.protocol import FrameDecoder, encode_frame


def receive_one(sock: socket.socket, timeout: float = 1.0) -> dict:
    sock.settimeout(timeout)
    decoder = FrameDecoder()
    while True:
        messages = decoder.feed(sock.recv(4096))
        if messages:
            return messages[0]


class QueueTests(unittest.TestCase):
    def test_queue_is_nonblocking_and_reports_drops_on_next_message(self) -> None:
        queue = BoundedMessageQueue(maxsize=1)
        self.assertTrue(queue.put_nowait({"schema_version": 1, "type": "first"}))
        self.assertFalse(queue.put_nowait({"schema_version": 1, "type": "lost"}))
        self.assertFalse(queue.put_nowait({"schema_version": 1, "type": "latest"}))
        observed = queue.get(timeout=0.1)
        self.assertEqual(observed["type"], "latest")
        self.assertEqual(observed["dropped_since_last"], 2)
        self.assertEqual(queue.dropped_total, 2)


class IPCServerTests(unittest.TestCase):
    def test_existing_path_is_not_deleted(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "sidecar.sock")
            with open(path, "w", encoding="utf-8") as existing:
                existing.write("do-not-delete")
            server = IPCServer(path, "synthetic-nonce")
            with self.assertRaises(FileExistsError):
                server.start()
            server.close()
            with open(path, encoding="utf-8") as existing:
                self.assertEqual(existing.read(), "do-not-delete")

    def test_socket_permissions_handshake_and_event_delivery(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "sidecar.sock")
            server = IPCServer(
                socket_path=path,
                nonce="synthetic-once-nonce",
                addon_version="test-addon",
                mitmproxy_version="12.2.3",
                mode="reverse",
                listen_address="127.0.0.1:8765",
            )
            server.start()
            self.addCleanup(server.close)
            self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)

            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            client.connect(path)
            self.addCleanup(client.close)
            client.sendall(
                encode_frame(
                    {
                        "schema_version": 1,
                        "type": "hello",
                        "nonce": "synthetic-once-nonce",
                    }
                )
            )
            ready = receive_one(client)
            self.assertEqual(ready["type"], "ready")
            self.assertEqual(ready["schema_version"], 1)
            self.assertEqual(ready["mitmproxy_version"], "12.2.3")
            self.assertEqual(ready["addon_version"], "test-addon")
            self.assertEqual(ready["mode"], "reverse")
            self.assertEqual(ready["listen_address"], "127.0.0.1:8765")

            self.assertTrue(
                server.emit({"schema_version": 1, "type": "flow_end", "flow_id": "f"})
            )
            self.assertEqual(receive_one(client)["type"], "flow_end")

    def test_invalid_nonce_never_becomes_ready(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "sidecar.sock")
            server = IPCServer(path, "expected")
            server.start()
            self.addCleanup(server.close)
            client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.addCleanup(client.close)
            client.settimeout(1)
            client.connect(path)
            client.sendall(
                encode_frame(
                    {"schema_version": 1, "type": "hello", "nonce": "wrong"}
                )
            )
            response = receive_one(client)
            self.assertEqual(response["type"], "error")
            self.assertEqual(response["code"], "invalid_handshake")

    def test_successful_nonce_cannot_be_reused(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "sidecar.sock")
            server = IPCServer(path, "single-use")
            server.start()
            self.addCleanup(server.close)
            first = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            first.connect(path)
            first.sendall(
                encode_frame(
                    {"schema_version": 1, "type": "hello", "nonce": "single-use"}
                )
            )
            self.assertEqual(receive_one(first)["type"], "ready")
            first.close()
            time.sleep(0.02)

            second = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.addCleanup(second.close)
            with self.assertRaises((ConnectionRefusedError, FileNotFoundError)):
                second.connect(path)


if __name__ == "__main__":
    unittest.main()
