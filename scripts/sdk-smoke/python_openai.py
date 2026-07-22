#!/usr/bin/env python3
"""Official OpenAI Python SDK client for the local-only smoke test."""

from __future__ import annotations

import json
import os

from openai import OpenAI


def main() -> None:
    client = OpenAI(
        api_key="sk-test-redacted",
        base_url=f"{os.environ['SSEYE_PROXY_BASE_URL']}/v1",
        max_retries=0,
        timeout=10.0,
    )
    text: list[str] = []
    completed = False
    usage: dict[str, int] | None = None
    stream = client.responses.create(
        model="gpt-5-mini-test",
        input="Synthetic SDK compatibility probe.",
        stream=True,
        extra_headers={"Host": "api.openai.com"},
    )
    for event in stream:
        if event.type == "response.output_text.delta":
            text.append(event.delta)
        elif event.type == "response.completed":
            completed = True
            if event.response.usage is not None:
                usage = {
                    "input_tokens": event.response.usage.input_tokens,
                    "output_tokens": event.response.usage.output_tokens,
                    "total_tokens": event.response.usage.total_tokens,
                }
    result = {"text": "".join(text), "completed": completed, "usage": usage}
    assert result == {
        "text": "Checking weather.",
        "completed": True,
        "usage": {"input_tokens": 20, "output_tokens": 7, "total_tokens": 27},
    }, result
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
