"""Secret removal performed before data reaches IPC or development logs."""

from __future__ import annotations

import re
import json
from collections.abc import Iterable, Mapping
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

REDACTED = "[REDACTED]"

_SENSITIVE_HEADERS = {
    "authorization",
    "proxy-authorization",
    "x-api-key",
    "api-key",
    "cookie",
    "set-cookie",
}
_SENSITIVE_QUERY_NAMES = {
    "api_key",
    "apikey",
    "access_token",
    "token",
    "key",
    "signature",
    "sig",
    "credential",
    "client_secret",
    "x-amz-signature",
    "x-amz-credential",
    "x-amz-security-token",
    "x-goog-signature",
    "x-goog-credential",
}


def redact_headers(
    headers: Mapping[str, str] | Iterable[tuple[str, str]],
) -> dict[str, str]:
    items = headers.items() if isinstance(headers, Mapping) else headers
    return {
        str(name): REDACTED if str(name).lower() in _SENSITIVE_HEADERS else str(value)
        for name, value in items
    }


def redact_url(url: str) -> str:
    try:
        parsed = urlsplit(url)
        query = parse_qsl(parsed.query, keep_blank_values=True)
        redacted_query = [
            (name, REDACTED if name.lower() in _SENSITIVE_QUERY_NAMES else value)
            for name, value in query
        ]
        return urlunsplit(
            (parsed.scheme, parsed.netloc, parsed.path, urlencode(redacted_query), parsed.fragment)
        )
    except ValueError:
        return redact_text(url)


_BEARER = re.compile(r"(?i)(\bbearer\s+)[^\s,;]+")
_ASSIGNMENT = re.compile(
    r"(?i)(\b(?:authorization|proxy-authorization|x-api-key|api-key|cookie|set-cookie|"
    r"api_key|apikey|access_token|client_secret|x-amz-signature|x-amz-credential|"
    r"x-amz-security-token|x-goog-signature|x-goog-credential)\b\s*[:=]\s*)"
    r"(?:\"[^\"]*\"|'[^']*'|[^\s,;]+)"
)


def redact_text(text: str) -> str:
    """Best-effort last line of defence for stdout/stderr and error strings."""
    redacted = _BEARER.sub(lambda match: match.group(1) + REDACTED, text)
    return _ASSIGNMENT.sub(lambda match: match.group(1) + REDACTED, redacted)


def redact_json_bytes(payload: bytes) -> bytes:
    """Redact credential-shaped JSON fields without changing the forwarded request."""
    try:
        value = json.loads(payload)
    except (UnicodeDecodeError, json.JSONDecodeError):
        return redact_text(payload.decode("utf-8", errors="replace")).encode("utf-8")

    def visit(item: object) -> object:
        if isinstance(item, dict):
            return {
                str(key): REDACTED
                if str(key).lower() in _SENSITIVE_HEADERS | _SENSITIVE_QUERY_NAMES
                else visit(child)
                for key, child in item.items()
            }
        if isinstance(item, list):
            return [visit(child) for child in item]
        if isinstance(item, str):
            return redact_text(item)
        return item

    return json.dumps(visit(value), ensure_ascii=False, separators=(",", ":")).encode("utf-8")
