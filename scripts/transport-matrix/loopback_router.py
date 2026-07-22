"""Test-only mitmproxy addon that routes the named synthetic target to loopback.

The request Host/path stay untouched. This replaces test DNS only; it is loaded
solely by the transport matrix and never installed as a system resolver.
"""

from __future__ import annotations

import os
from typing import Any


def server_connect(data: Any) -> None:
    """Replace test DNS before the reverse proxy opens its TLS connection."""
    port = int(os.environ["SSEYE_SYNTHETIC_UPSTREAM_PORT"])
    data.server.address = ("127.0.0.1", port)


def requestheaders(flow: Any) -> None:
    if str(flow.request.pretty_host).lower().rstrip(".") != "api.openai.com":
        return
    if not str(flow.request.path).startswith("/v1/responses"):
        return
    port = int(os.environ["SSEYE_SYNTHETIC_UPSTREAM_PORT"])
    flow.server_conn.address = ("127.0.0.1", port)
