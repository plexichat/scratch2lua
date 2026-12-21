#!/usr/bin/env python3
"""String-aware scanners for emitted Lua quality checks.

`strip_strings` removes quoted Lua string literals from a line so regex
checks over emitted code do not fire on asset data inside string literals.
"""

from __future__ import annotations

import re

DOT_BRACKET = re.compile(r"[A-Za-z_]\w*\.\[")


def strip_strings(line: str) -> str:
    out: list[str] = []
    i = 0
    n = len(line)
    while i < n:
        c = line[i]
        if c in ("'", '"'):
            quote = c
            i += 1
            while i < n:
                if line[i] == "\\":
                    i += 2
                    continue
                if line[i] == quote:
                    i += 1
                    break
                i += 1
            out.append('""')
        else:
            out.append(c)
            i += 1
    return "".join(out)


def dot_bracket_hits(text: str) -> list[tuple[int, str]]:
    hits = []
    for i, line in enumerate(text.splitlines()):
        stripped = strip_strings(line)
        if DOT_BRACKET.search(stripped):
            hits.append((i + 1, stripped.strip()[:120]))
    return hits
