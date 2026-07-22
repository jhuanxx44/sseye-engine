import json
import socket
import struct
import unittest

from sidecar.protocol import MAX_MESSAGE_BYTES, FrameDecoder, encode_frame


class FrameProtocolTests(unittest.TestCase):
    def test_round_trip_fragmented_frame(self) -> None:
        message = {"schema_version": 1, "type": "hello", "nonce": "once"}
        frame = encode_frame(message)
        decoder = FrameDecoder()

        decoded = []
        for byte in frame:
            decoded.extend(decoder.feed(bytes([byte])))

        self.assertEqual(decoded, [message])

    def test_frame_uses_big_endian_length(self) -> None:
        frame = encode_frame({"schema_version": 1, "type": "hello"})
        self.assertEqual(struct.unpack(">I", frame[:4])[0], len(frame) - 4)

    def test_rejects_missing_schema_version(self) -> None:
        with self.assertRaises(ValueError):
            encode_frame({"type": "hello"})

    def test_rejects_oversized_incoming_frame_before_payload(self) -> None:
        decoder = FrameDecoder()
        with self.assertRaises(ValueError):
            decoder.feed(struct.pack(">I", MAX_MESSAGE_BYTES + 1))

    def test_rejects_oversized_outgoing_frame(self) -> None:
        with self.assertRaises(ValueError):
            encode_frame(
                {
                    "schema_version": 1,
                    "type": "request_body",
                    "payload_utf8": "x" * MAX_MESSAGE_BYTES,
                }
            )


if __name__ == "__main__":
    unittest.main()
