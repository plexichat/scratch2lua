#!/usr/bin/env python3
"""Run a decompiled Lua project and capture its JSON trace lines.

Usage:
    python tests/harness/run_lua.py PROJECT_DIR --frames 30 --seed 0 --trace out.jsonl
    python tests/harness/run_lua.py PROJECT_DIR --lua /path/to/lua

The wrapper sets S2L_FRAMES, S2L_TRACE=1 and S2L_SEED, runs ``lua main.lua`` in
the project directory, validates that every non-empty stdout line is a JSON
object, and writes those lines to the trace file.  The Lua stdlib is
responsible for producing SPEC 4.1 JSON; this script only captures it.
"""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

DEFAULT_LUA = Path.home() / ".capy" / "work" / "ref" / "lua.exe"


class LuaError(RuntimeError):
    def __init__(self, message: str, *, stderr: str = "", stdout: str = "",
                 returncode: int | None = None) -> None:
        super().__init__(message)
        self.stderr = stderr
        self.stdout = stdout
        self.returncode = returncode


@dataclass
class LuaResult:
    trace_path: Path
    frames: int
    stdout: str
    stderr: str
    returncode: int
    elapsed: float


def native_path(value: str | os.PathLike[str]) -> Path:
    text = str(value)
    if text == "~":
        return Path.home()
    if text.startswith("~/") or text.startswith("~\\"):
        return Path.home() / text[2:]
    if os.name == "nt":
        # git-bash style /c/Users/... -> C:\Users\...
        if len(text) >= 3 and text[0] == "/" and text[2] == "/" and text[1].isalpha():
            text = text[1].upper() + ":\\" + text[3:].replace("/", "\\")
    return Path(text)


def find_lua(explicit: str | os.PathLike[str] | None = None) -> Path:
    candidate = native_path(explicit) if explicit else DEFAULT_LUA
    if not candidate.exists():
        raise LuaError(
            f"Lua interpreter not found: {candidate}\n"
            "Pass --lua PATH or place stock Lua 5.4 at ~/.capy/work/ref/lua.exe"
        )
    return candidate


def run_lua(project_dir: str | os.PathLike[str], *, frames: int = 30,
            seed: int = 0, trace_path: str | os.PathLike[str] | None = None,
            lua: str | os.PathLike[str] | None = None,
            timeout: float = 30.0,
            extra_env: dict[str, str] | None = None) -> LuaResult:
    project = native_path(project_dir)
    if not project.is_dir():
        raise LuaError(f"project directory not found: {project}")
    main_lua = project / "main.lua"
    if not main_lua.is_file():
        raise LuaError(f"main.lua not found in {project}")
    if frames < 0:
        raise LuaError("frames must be non-negative")
    interpreter = find_lua(lua)

    if trace_path is None:
        handle, name = tempfile.mkstemp(prefix="s2l-trace-", suffix=".jsonl")
        os.close(handle)
        destination = Path(name)
    else:
        destination = native_path(trace_path)
        destination.parent.mkdir(parents=True, exist_ok=True)

    environment = os.environ.copy()
    environment["S2L_FRAMES"] = str(frames)
    environment["S2L_TRACE"] = "1"
    environment["S2L_SEED"] = str(seed)
    if extra_env:
        environment.update({str(key): str(value) for key, value in extra_env.items()})

    started = time.monotonic()
    try:
        completed = subprocess.run(
            [str(interpreter), "main.lua"],
            cwd=str(project),
            env=environment,
            capture_output=True,
            stdin=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
    except subprocess.TimeoutExpired as error:
        raise LuaError(
            f"Lua timed out after {timeout:g}s",
            stderr=(error.stderr or ""),
            stdout=(error.stdout or ""),
        ) from error
    except OSError as error:
        raise LuaError(f"cannot run {interpreter}: {error}") from error
    elapsed = time.monotonic() - started

    stdout = completed.stdout or ""
    stderr = completed.stderr or ""
    if completed.returncode != 0:
        raise LuaError(
            f"Lua exited with status {completed.returncode}",
            stderr=stderr,
            stdout=stdout,
            returncode=completed.returncode,
        )

    trace_lines: list[str] = []
    for line_number, line in enumerate(stdout.splitlines(), start=1):
        line = line.strip()
        if not line:
            continue
        try:
            value = json.loads(line)
        except json.JSONDecodeError as error:
            raise LuaError(
                f"stdout line {line_number} is not valid JSON: {error}",
                stderr=stderr,
                stdout=stdout,
                returncode=completed.returncode,
            ) from error
        if not isinstance(value, dict):
            raise LuaError(
                f"stdout line {line_number} is not a JSON object",
                stderr=stderr,
                stdout=stdout,
                returncode=completed.returncode,
            )
        trace_lines.append(line)

    destination.write_text(
        ("\n".join(trace_lines) + "\n") if trace_lines else "",
        encoding="utf-8",
    )
    return LuaResult(
        trace_path=destination,
        frames=len(trace_lines),
        stdout=stdout,
        stderr=stderr,
        returncode=completed.returncode,
        elapsed=elapsed,
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path, help="directory containing main.lua")
    parser.add_argument("--frames", type=int, default=30)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--trace", type=Path, default=None,
                        help="trace output (default: a temp file)")
    parser.add_argument("--lua", type=Path, default=None,
                        help="Lua executable (default: ~/.capy/work/ref/lua.exe)")
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--quiet", action="store_true")
    args = parser.parse_args(argv)

    try:
        result = run_lua(args.project, frames=args.frames, seed=args.seed,
                         trace_path=args.trace, lua=args.lua,
                         timeout=args.timeout)
    except LuaError as error:
        print(f"run_lua: {error}", file=sys.stderr)
        if error.stderr:
            print(error.stderr.rstrip(), file=sys.stderr)
        return 1
    if not args.quiet:
        print(f"wrote {result.trace_path} ({result.frames} frames, "
              f"{result.elapsed:.2f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
