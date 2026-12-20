#!/usr/bin/env python3
"""Compare two scratch2lua trace files (JSON Lines, SPEC 4.1).

Usage:
    python tests/harness/compare_traces.py a.jsonl b.jsonl
    python tests/harness/compare_traces.py a.jsonl b.jsonl --ignore 'targets[*].say'
    python tests/harness/compare_traces.py a.jsonl b.jsonl --tolerance 1e-6

Policy:
  * numbers compare with an absolute tolerance (default 1e-6);
  * booleans and strings compare exactly, except that a numeric string and a
    number compare numerically by default (Scratch is dynamically typed);
  * target snapshots are aligned by (name, clone, occurrence) and their
    required fields are compared: name, clone, x, y, direction, size, visible,
    costume, variables, lists;
  * volume, effects, say, pen_down and the top-level pen field are optional:
    when either producer omits one, it is skipped;
  * target sequence is compared too (layer order is observable), unless
    --ignore-target-order is passed.

Exit status is 0 when equal, 1 on a mismatch, 2 on a usage/read error.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
from pathlib import Path
from typing import Any, Iterable

REQUIRED_TARGET_FIELDS = [
    "name", "clone", "x", "y", "direction", "size", "visible", "costume",
    "variables", "lists",
]
OPTIONAL_TARGET_FIELDS = {"volume", "effects", "say", "pen_down"}
OPTIONAL_TOP_FIELDS = {"pen", "pen_count", "pen_hash", "timer", "answer",
                       "mouse", "clones"}
REQUIRED_TOP_FIELDS = {"frame", "targets", "timer", "answer", "mouse", "clones"}


class TraceError(Exception):
    pass


def load_trace(path: Path) -> list[dict[str, Any]]:
    frames: list[dict[str, Any]] = []
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as error:
        raise TraceError(f"cannot read {path}: {error}") from error
    for line_number, line in enumerate(text.splitlines(), start=1):
        line = line.strip()
        if not line:
            continue
        try:
            value = json.loads(line)
        except json.JSONDecodeError as error:
            raise TraceError(f"{path}:{line_number}: invalid JSON: {error}") from error
        if not isinstance(value, dict):
            raise TraceError(f"{path}:{line_number}: trace line is not an object")
        frames.append(value)
    if not frames:
        raise TraceError(f"{path}: no trace frames")
    return frames


def target_key(target: dict[str, Any], occurrence: int) -> tuple[Any, Any, int]:
    return (target.get("name"), bool(target.get("clone")), occurrence)


def index_targets(frames: list[dict[str, Any]], label: str) -> list[list[dict[str, Any]]]:
    """Attach a stable key to each target and return the per-frame lists."""
    result = []
    for frame_number, frame in enumerate(frames):
        targets = frame.get("targets")
        if not isinstance(targets, list):
            raise TraceError(f"{label} frame {frame_number}: targets is not a list")
        counts: dict[tuple[Any, Any], int] = {}
        indexed = []
        for target in targets:
            if not isinstance(target, dict):
                raise TraceError(f"{label} frame {frame_number}: target is not an object")
            base = (target.get("name"), bool(target.get("clone")))
            occurrence = counts.get(base, 0)
            counts[base] = occurrence + 1
            indexed.append({"key": target_key(target, occurrence),
                            "target": target, "index": len(indexed)})
        result.append(indexed)
    return result


def is_numeric(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool)


def coerce_numeric_string(value: Any) -> Any:
    if not isinstance(value, str):
        return value
    text = value.strip()
    if not text:
        return value
    try:
        number = float(text)
    except ValueError:
        return value
    if not math.isfinite(number):
        return value
    if re.fullmatch(r"[+-]?\d+", text):
        return int(text)
    return number


def values_equal(left: Any, right: Any, tolerance: float,
                 coerce_numbers: bool) -> bool:
    if isinstance(left, bool) or isinstance(right, bool):
        return isinstance(left, bool) and isinstance(right, bool) and left == right
    if left is None or right is None:
        return left is None and right is None
    if coerce_numbers:
        left = coerce_numeric_string(left)
        right = coerce_numeric_string(right)
    if is_numeric(left) and is_numeric(right):
        if math.isnan(left) and math.isnan(right):
            return True
        return abs(float(left) - float(right)) <= tolerance
    if isinstance(left, str) and isinstance(right, str):
        return left == right
    if isinstance(left, list) and isinstance(right, list):
        return len(left) == len(right) and all(
            values_equal(a, b, tolerance, coerce_numbers)
            for a, b in zip(left, right))
    if isinstance(left, dict) and isinstance(right, dict):
        return left.keys() == right.keys() and all(
            values_equal(left[key], right[key], tolerance, coerce_numbers)
            for key in left)
    return left == right and type(left) is type(right)


def path_matches(pattern: str, path: str) -> bool:
    """Match a dotted JSON path, with * matching one segment or index.

    A pattern may omit the leading frame path: ``targets[*].x`` matches
    ``$[0].targets[1].x`` because any path suffix is considered.
    """
    pattern_parts = pattern.split(".")

    def segment_matches(pat: str, part: str) -> bool:
        if pat == "*":
            return True
        if pat == part:
            return True
        if "*" in pat:
            regex = re.escape(pat).replace(r"\*", ".*")
            return re.fullmatch(regex, part) is not None
        return False

    path_parts = path.split(".")
    for start in range(len(path_parts)):
        candidate = path_parts[start:]
        if len(candidate) != len(pattern_parts):
            continue
        if all(segment_matches(pat, part)
               for pat, part in zip(pattern_parts, candidate)):
            return True
    return False


class Comparator:
    def __init__(self, tolerance: float, ignores: Iterable[str],
                 coerce_numbers: bool, ignore_target_order: bool) -> None:
        self.tolerance = tolerance
        self.ignores = list(ignores)
        self.coerce_numbers = coerce_numbers
        self.ignore_target_order = ignore_target_order
        self.differences: list[tuple[str, Any, Any]] = []

    def ignored(self, path: str) -> bool:
        return any(path_matches(pattern, path) for pattern in self.ignores)

    def difference(self, path: str, left: Any, right: Any) -> None:
        if self.ignored(path):
            return
        self.differences.append((path, left, right))

    def compare(self, path: str, left: Any, right: Any,
                optional: bool = False) -> None:
        if self.ignored(path):
            return
        if isinstance(left, dict) and isinstance(right, dict):
            keys = set(left) | set(right)
            for key in sorted(keys, key=str):
                child_path = f"{path}.{key}" if path else str(key)
                if key not in left:
                    if optional:
                        continue
                    self.difference(child_path, "<missing>", right[key])
                elif key not in right:
                    if optional:
                        continue
                    self.difference(child_path, left[key], "<missing>")
                else:
                    self.compare(child_path, left[key], right[key], optional=optional)
            return
        if isinstance(left, list) and isinstance(right, list):
            if len(left) != len(right):
                self.difference(f"{path}.length", len(left), len(right))
                return
            for index, (left_item, right_item) in enumerate(zip(left, right)):
                self.compare(f"{path}[{index}]", left_item, right_item)
            return
        if not values_equal(left, right, self.tolerance, self.coerce_numbers):
            self.difference(path, left, right)

    def compare_frame(self, frame_number: int, left: dict[str, Any],
                      right: dict[str, Any]) -> None:
        base = f"$[{frame_number}]"
        keys = set(left) | set(right)
        for key in sorted(keys):
            if key == "targets":
                continue
            child = f"{base}.{key}"
            optional = key in OPTIONAL_TOP_FIELDS
            if key not in left:
                if not optional:
                    self.difference(child, "<missing>", right[key])
                continue
            if key not in right:
                if not optional:
                    self.difference(child, left[key], "<missing>")
                continue
            if key == "frame":
                if left[key] != right[key]:
                    self.difference(child, left[key], right[key])
            else:
                self.compare(child, left[key], right[key], optional=optional)

        left_targets = left.get("targets") or []
        right_targets = right.get("targets") or []
        left_indexed = index_targets([{"targets": left_targets}], "left")[0]
        right_indexed = index_targets([{"targets": right_targets}], "right")[0]
        left_by_key = {entry["key"]: entry for entry in left_indexed}
        right_by_key = {entry["key"]: entry for entry in right_indexed}

        if not self.ignore_target_order:
            left_order = [entry["key"] for entry in left_indexed]
            right_order = [entry["key"] for entry in right_indexed]
            if left_order != right_order:
                self.difference(f"{base}.targets.order", left_order, right_order)

        for key in sorted(left_by_key, key=str):
            if key not in right_by_key:
                self.difference(f"{base}.targets[{left_by_key[key]['index']}]",
                                "<present>", "<missing>")
                continue
            self.compare_target(base, left_by_key[key], right_by_key[key])
        for key in sorted(right_by_key, key=str):
            if key not in left_by_key:
                self.difference(f"{base}.targets[{right_by_key[key]['index']}]",
                                "<missing>", "<present>")

    def compare_target(self, base: str, left_entry: dict[str, Any],
                       right_entry: dict[str, Any]) -> None:
        index = left_entry["index"]
        path = f"{base}.targets[{index}]"
        left = left_entry["target"]
        right = right_entry["target"]
        keys = set(left) | set(right)
        for key in sorted(keys):
            child = f"{path}.{key}"
            optional = key in OPTIONAL_TARGET_FIELDS
            if key not in left:
                if not optional:
                    self.difference(child, "<missing>", right[key])
                continue
            if key not in right:
                if not optional:
                    self.difference(child, left[key], "<missing>")
                continue
            self.compare(child, left[key], right[key], optional=optional)


def format_value(value: Any) -> str:
    text = json.dumps(value, ensure_ascii=False, sort_keys=True)
    if len(text) > 240:
        text = text[:237] + "..."
    return text


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("left", type=Path)
    parser.add_argument("right", type=Path)
    parser.add_argument("--tolerance", type=float, default=1e-6,
                        help="absolute numeric tolerance (default 1e-6)")
    parser.add_argument("--ignore", action="append", default=[],
                        help="JSON path to ignore; * matches one segment")
    parser.add_argument("--no-coerce-numbers", action="store_true",
                        help="do not compare numeric strings with numbers")
    parser.add_argument("--ignore-target-order", action="store_true",
                        help="do not compare the target sequence")
    parser.add_argument("--max-diffs", type=int, default=10)
    args = parser.parse_args(argv)
    if args.tolerance < 0:
        parser.error("--tolerance must be non-negative")

    try:
        left = load_trace(args.left)
        right = load_trace(args.right)
    except TraceError as error:
        print(f"compare_traces: {error}", file=sys.stderr)
        return 2

    comparator = Comparator(args.tolerance, args.ignore,
                            not args.no_coerce_numbers,
                            args.ignore_target_order)
    for frame_number in range(min(len(left), len(right))):
        comparator.compare_frame(frame_number, left[frame_number],
                                 right[frame_number])
        if len(comparator.differences) >= args.max_diffs:
            break
    if len(left) != len(right) and len(comparator.differences) < args.max_diffs:
        comparator.difference("$.frames", len(left), len(right))

    if not comparator.differences:
        print(f"traces match ({len(left)} frames, tolerance {args.tolerance:g})")
        return 0

    print(f"traces differ ({len(comparator.differences)} difference"
          f"{'' if len(comparator.differences) == 1 else 's'} shown, "
          f"tolerance {args.tolerance:g})", file=sys.stderr)
    for path, left_value, right_value in comparator.differences:
        print(f"  {path}: {format_value(left_value)} != {format_value(right_value)}",
              file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
