#!/usr/bin/env python3
"""Fail closed on credential-shaped text without printing the matched secret."""

from __future__ import annotations

import pathlib
import re
import sys


ROOT = pathlib.Path(__file__).resolve().parents[1]
EXCLUDED_PARTS = {".git", ".build", ".firecrawl", "local", "DerivedData"}
PATTERNS = {
    "OpenAI-style key": re.compile(r"\bsk-(?!test-|synthetic-)[A-Za-z0-9_-]{20,}\b"),
    "Anthropic-style key": re.compile(r"\bsk-ant-(?!test-|synthetic-)[A-Za-z0-9_-]{16,}\b"),
    "AWS access key": re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    "Bearer credential": re.compile(r"\bBearer\s+(?!\[REDACTED\]|synthetic-|sk-test-)[A-Za-z0-9._~-]{20,}"),
    "private key material": re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----"),
}


def iter_files(arguments: list[str]) -> list[pathlib.Path]:
    roots = [ROOT / argument for argument in arguments] if arguments else [ROOT]
    files: list[pathlib.Path] = []
    for candidate in roots:
        if candidate.is_file():
            files.append(candidate)
            continue
        files.extend(path for path in candidate.rglob("*") if path.is_file())
    return files


def main() -> int:
    findings: list[tuple[str, pathlib.Path, int]] = []
    for path in iter_files(sys.argv[1:]):
        if any(part in EXCLUDED_PARTS for part in path.parts) or path.stat().st_size > 5 * 1024 * 1024:
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue
        for line_number, line in enumerate(text.splitlines(), 1):
            for label, pattern in PATTERNS.items():
                if pattern.search(line):
                    findings.append((label, path, line_number))
    if findings:
        for label, path, line_number in findings:
            print(f"secret scan: {label} at {path.relative_to(ROOT)}:{line_number}", file=sys.stderr)
        return 1
    print("secret scan passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
