"""Smoke-only diagnostic: record target signals without headers or bodies."""

from __future__ import annotations

import json
import os


class TargetProbe:
    def requestheaders(self, flow: object) -> None:
        request = flow.request
        host_header = request.headers.get("host", "")
        record = {"host": str(request.host), "host_header": str(host_header), "path": str(request.path)}
        with open(os.environ["SSEYE_SDK_TARGET_PROBE"], "a", encoding="utf-8") as output:
            output.write(json.dumps(record, sort_keys=True) + "\n")


addons = [TargetProbe()]
