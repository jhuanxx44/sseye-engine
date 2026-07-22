#!/usr/bin/env python3
"""Official Anthropic Python SDK client for the local-only smoke test."""

from __future__ import annotations

import json
import os

from anthropic import Anthropic


def main() -> None:
    client = Anthropic(
        api_key="sk-test-redacted",
        base_url=os.environ["SSEYE_PROXY_BASE_URL"],
        max_retries=0,
        timeout=10.0,
    )
    text: list[str] = []
    stopped = False
    input_tokens: int | None = None
    output_tokens: int | None = None
    stream = client.messages.create(
        model="claude-sonnet-test",
        max_tokens=64,
        messages=[{"role": "user", "content": "Synthetic SDK compatibility probe."}],
        stream=True,
        extra_headers={"Host": "api.anthropic.com"},
    )
    for event in stream:
        if event.type == "message_start":
            input_tokens = event.message.usage.input_tokens
        elif event.type == "content_block_delta" and event.delta.type == "text_delta":
            text.append(event.delta.text)
        elif event.type == "message_delta":
            output_tokens = event.usage.output_tokens
        elif event.type == "message_stop":
            stopped = True
    result = {
        "text": "".join(text),
        "completed": stopped,
        "usage": {"input_tokens": input_tokens, "output_tokens": output_tokens},
    }
    assert result == {
        "text": "Sunny",
        "completed": True,
        "usage": {"input_tokens": 12, "output_tokens": 9},
    }, result
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
