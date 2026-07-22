import unittest

from sidecar.allowlist import classify_target
from sidecar.redaction import (
    REDACTED,
    redact_headers,
    redact_json_bytes,
    redact_text,
    redact_url,
)


class AllowlistTests(unittest.TestCase):
    def test_only_technical_mvp_endpoints_are_parsed(self) -> None:
        self.assertEqual(
            classify_target("api.openai.com", "/v1/responses"), "openai"
        )
        self.assertEqual(
            classify_target("api.anthropic.com", "/v1/messages"), "anthropic"
        )
        self.assertIsNone(classify_target("api.openai.com", "/v1/chat/completions"))
        self.assertIsNone(classify_target("evil.example", "/v1/responses"))
        self.assertIsNone(classify_target("api.openai.com.evil.example", "/v1/responses"))

    def test_normalizes_host_port_and_ignores_query_for_classification(self) -> None:
        self.assertEqual(
            classify_target("API.OPENAI.COM:443", "/v1/responses?api_key=secret"),
            "openai",
        )


class RedactionTests(unittest.TestCase):
    def test_redacts_sensitive_headers_case_insensitively(self) -> None:
        headers = {
            "Authorization": "Bearer sk-test-redacted",
            "X-API-Key": "synthetic-anthropic-secret",
            "Cookie": "session=synthetic-cookie",
            "Content-Type": "application/json",
        }
        redacted = redact_headers(headers)
        self.assertEqual(redacted["Authorization"], REDACTED)
        self.assertEqual(redacted["X-API-Key"], REDACTED)
        self.assertEqual(redacted["Cookie"], REDACTED)
        self.assertEqual(redacted["Content-Type"], "application/json")
        self.assertNotIn("sk-test-redacted", repr(redacted))

    def test_redacts_signed_and_credential_query_parameters(self) -> None:
        url = (
            "https://api.openai.com/v1/responses?api_key=synthetic-key&"
            "X-Amz-Signature=synthetic-signature&model=gpt-test"
        )
        redacted = redact_url(url)
        self.assertNotIn("synthetic-key", redacted)
        self.assertNotIn("synthetic-signature", redacted)
        self.assertIn("model=gpt-test", redacted)

    def test_log_redaction_catches_bearer_and_key_value_secrets(self) -> None:
        source = (
            "Authorization: Bearer sk-test-redacted "
            "x-api-key=synthetic-anthropic-secret cookie=session%3Dsynthetic"
        )
        output = redact_text(source)
        self.assertNotIn("sk-test-redacted", output)
        self.assertNotIn("synthetic-anthropic-secret", output)
        self.assertNotIn("session%3Dsynthetic", output)

    def test_nested_client_secret_is_redacted_from_json_observation_copy(self) -> None:
        original = b'{"metadata":{"credentials":{"client_secret":"corpus-unit-nested"}}}'
        redacted = redact_json_bytes(original)
        self.assertNotIn(b"corpus-unit-nested", redacted)
        self.assertIn(REDACTED.encode(), redacted)


if __name__ == "__main__":
    unittest.main()
