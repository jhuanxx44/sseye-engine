import gzip
import unittest

from sidecar.addon.sseye_addon import SSEyeAddon


class Headers(dict):
    @property
    def fields(self):
        return [(key.encode(), value.encode()) for key, value in self.items()]


class Request:
    def __init__(self, host: str, path: str) -> None:
        self.host = host
        self.path = path
        self.pretty_url = f"https://{host}{path}"
        self.method = "POST"
        self.headers = Headers(
            Authorization="Bearer sk-test-redacted", **{"content-type": "application/json"}
        )
        self.raw_content = b'{"model":"synthetic-model","input":"hello"}'


class Response:
    def __init__(self) -> None:
        self.status_code = 200
        self.headers = Headers(**{"content-type": "text/event-stream"})
        self.stream = False


class Flow:
    def __init__(self, host="api.openai.com", path="/v1/responses") -> None:
        self.id = "synthetic-flow"
        self.request = Request(host, path)
        self.response = Response()
        self.error = None
        self.server_conn = type("ServerConnection", (), {"address": (host, 443)})()


class Sink:
    def __init__(self) -> None:
        self.messages = []

    def emit(self, message: dict) -> bool:
        self.messages.append(message)
        return True


class AddonTests(unittest.TestCase):
    def test_emits_allowlisted_flow_and_stream_callback_preserves_bytes(self) -> None:
        sink = Sink()
        clock_values = iter([100, 200, 300, 400, 500, 600])
        addon = SSEyeAddon(sink=sink, clock_ns=lambda: next(clock_values))
        flow = Flow()

        addon.requestheaders(flow)
        addon.request(flow)
        addon.responseheaders(flow)
        chunk = b"data: {\"type\":\"synthetic\"}\n\n"
        self.assertEqual(flow.response.stream(chunk), chunk)
        addon.response(flow)

        self.assertEqual(
            [message["type"] for message in sink.messages],
            [
                "request_start",
                "request_body",
                "response_headers",
                "response_body_chunk",
                "flow_end",
            ],
        )
        self.assertEqual([m["sequence"] for m in sink.messages], [1, 2, 3, 4, 5])
        self.assertNotIn("sk-test-redacted", repr(sink.messages))
        self.assertIsInstance(sink.messages[0]["headers"], list)
        self.assertTrue(all(len(pair) == 2 for pair in sink.messages[0]["headers"]))
        self.assertIn(["Authorization", "[REDACTED]"], sink.messages[0]["headers"])
        self.assertIsInstance(sink.messages[2]["headers"], list)
        self.assertEqual(sink.messages[3]["payload_utf8"].encode(), chunk)

    def test_non_allowlisted_flow_is_not_observed_or_modified(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow("example.com", "/anything")
        addon.requestheaders(flow)
        addon.request(flow)
        addon.responseheaders(flow)
        addon.response(flow)
        self.assertEqual(sink.messages, [])
        self.assertFalse(flow.response.stream)

    def test_reverse_proxy_uses_exact_upstream_host_for_allowlist(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow("127.0.0.1", "/v1/responses")
        flow.server_conn.address = ("api.openai.com", 443)
        addon.requestheaders(flow)
        self.assertEqual(sink.messages[0]["provider"], "openai")

    def test_reverse_proxy_can_use_exact_original_host_header_for_local_upstream(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow("127.0.0.1", "/v1/messages")
        flow.server_conn.address = ("127.0.0.1", 9999)
        flow.request.headers["Host"] = "api.anthropic.com"
        addon.requestheaders(flow)
        self.assertEqual(sink.messages[0]["provider"], "anthropic")

    def test_flow_error_is_classified_and_ends_flow(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        flow.error = type("Error", (), {"msg": "synthetic transport failure"})()
        addon.requestheaders(flow)
        addon.error(flow)
        self.assertEqual([m["type"] for m in sink.messages], ["request_start", "flow_error", "flow_end"])
        self.assertEqual(sink.messages[-2]["category"], "transport")
        self.assertEqual(sink.messages[-1]["reason"], "transport_error")

    def test_verified_client_disconnect_is_classified_as_cancelled(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        flow.error = type("Error", (), {"msg": "Client disconnected."})()
        addon.requestheaders(flow)
        addon.error(flow)
        self.assertEqual([m["type"] for m in sink.messages], ["request_start", "flow_error", "flow_end"])
        self.assertEqual(sink.messages[-2]["category"], "cancelled")
        self.assertEqual(sink.messages[-1]["reason"], "cancelled")

    def test_other_client_worded_error_remains_transport_error(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        flow.error = type("Error", (), {"msg": "Client TLS handshake failed."})()
        addon.requestheaders(flow)
        addon.error(flow)
        self.assertEqual(sink.messages[-2]["category"], "transport")
        self.assertEqual(sink.messages[-1]["reason"], "transport_error")

    def test_request_body_credentials_are_redacted_only_in_observation_copy(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        original = b'{"model":"synthetic","api_key":"body-secret","input":"hello"}'
        flow.request.raw_content = original
        addon.requestheaders(flow)
        addon.request(flow)
        self.assertEqual(flow.request.raw_content, original)
        self.assertNotIn("body-secret", sink.messages[1]["payload_utf8"])

    def test_response_secret_is_redacted_in_copy_but_forwarded_unchanged(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        addon.requestheaders(flow)
        addon.responseheaders(flow)
        original = b"data: Authorization: Bearer synthetic-stream-secret\n\n"
        self.assertEqual(flow.response.stream(original), original)
        self.assertNotIn("synthetic-stream-secret", sink.messages[-1]["payload_utf8"])

    def test_gzip_is_decompressed_only_for_observation_across_wire_chunks(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        flow.response.headers["content-encoding"] = "gzip"
        addon.requestheaders(flow)
        addon.responseheaders(flow)
        business = b'data: {"type":"response.completed"}\n\n'
        compressed = gzip.compress(business, mtime=0)
        wire_chunks = [compressed[:3], compressed[3:11], compressed[11:]]
        self.assertEqual([flow.response.stream(chunk) for chunk in wire_chunks], wire_chunks)
        addon.response(flow)

        observed = b"".join(
            message.get("payload_utf8", "").encode()
            for message in sink.messages
            if message["type"] == "response_body_chunk"
        )
        self.assertEqual(observed, business)
        body_messages = [m for m in sink.messages if m["type"] == "response_body_chunk"]
        self.assertEqual(sum(m["wire_byte_count"] for m in body_messages), len(compressed))
        self.assertNotIn("observation_error", [m["type"] for m in sink.messages])

    def test_gzip_observation_is_bounded_while_inflater_fully_advances(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        flow.response.headers["content-encoding"] = "gzip"
        addon.requestheaders(flow)
        addon.responseheaders(flow)
        business = b"a" * (600 * 1024)
        compressed = gzip.compress(business, mtime=0)
        self.assertEqual(flow.response.stream(compressed), compressed)
        addon.response(flow)

        body = next(m for m in sink.messages if m["type"] == "response_body_chunk")
        self.assertEqual(body["byte_count"], len(business))
        self.assertTrue(body["truncated"])
        self.assertLessEqual(len(body["payload_utf8"].encode()), 512 * 1024)
        self.assertNotIn("observation_error", [m["type"] for m in sink.messages])

    def test_unsupported_encoding_is_observable_without_fabricating_sse(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        flow.response.headers["content-encoding"] = "br"
        addon.requestheaders(flow)
        addon.responseheaders(flow)
        encoded = b'data: {"type":"response.completed"}\n\n'
        self.assertEqual(flow.response.stream(encoded), encoded)
        addon.response(flow)

        self.assertEqual([m["type"] for m in sink.messages].count("observation_error"), 1)
        self.assertNotIn("response_body_chunk", [m["type"] for m in sink.messages])
        self.assertIn("br", next(m for m in sink.messages if m["type"] == "observation_error")["message"])

    def test_invalid_gzip_is_observable_without_fabricating_sse(self) -> None:
        sink = Sink()
        addon = SSEyeAddon(sink=sink)
        flow = Flow()
        flow.response.headers["content-encoding"] = "gzip"
        addon.requestheaders(flow)
        addon.responseheaders(flow)
        invalid = b'data: {"type":"response.completed"}\n\n'
        self.assertEqual(flow.response.stream(invalid), invalid)
        addon.response(flow)

        self.assertEqual([m["type"] for m in sink.messages].count("observation_error"), 1)
        self.assertNotIn("response_body_chunk", [m["type"] for m in sink.messages])


if __name__ == "__main__":
    unittest.main()
