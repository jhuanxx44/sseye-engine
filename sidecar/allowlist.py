"""Exact provider endpoint allowlist for the technical MVP."""

from __future__ import annotations

from urllib.parse import urlsplit

_TARGETS = {
    ("api.openai.com", "/v1/responses"): "openai",
    ("api.anthropic.com", "/v1/messages"): "anthropic",
}


def classify_target(host: str, path: str) -> str | None:
    normalized_host = host.rsplit("@", 1)[-1]
    if normalized_host.startswith("["):
        normalized_host = normalized_host.split("]", 1)[0] + "]"
    elif ":" in normalized_host:
        normalized_host = normalized_host.split(":", 1)[0]
    normalized_host = normalized_host.rstrip(".").lower()
    normalized_path = urlsplit(path).path
    return _TARGETS.get((normalized_host, normalized_path))
