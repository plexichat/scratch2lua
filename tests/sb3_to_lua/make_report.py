"""Regenerate ``tests/sb3_to_lua/report/min.md`` from the checked-in min.sb3.

Usage::

    python tests/sb3_to_lua/make_report.py

The report is deterministic: it never includes temporary paths.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO))

from s2l.sb3_to_lua import decompile  # noqa: E402


def find_lua() -> str | None:
    candidates = [
        os.environ.get("LUA"),
        shutil.which("lua"),
        shutil.which("lua5.4"),
        os.path.expanduser("~/.capy/work/ref/lua.exe"),
    ]
    for candidate in candidates:
        if candidate and Path(candidate).is_file():
            return str(candidate)
    return None


def run_stub(
    lua: str, out: Path, work: Path, *, tag: str
) -> tuple[list[str], dict[str, str]]:
    stdlib = out / "stdlib"
    stdlib.mkdir(exist_ok=True)
    shutil.copyfile(HERE / "stub" / "scratch.lua", stdlib / "scratch.lua")
    calls_path = work / f"calls-{tag}.txt"
    state_path = work / f"state-{tag}.txt"
    env = os.environ.copy()
    env["S2L_CALLS"] = str(calls_path)
    env["S2L_STATE"] = str(state_path)
    env["S2L_FRAMES"] = "1"
    env["S2L_SEED"] = "42"
    env["S2L_TRACE"] = "0"
    env["S2L_YIELD_BUDGET"] = "50"
    result = subprocess.run(
        [lua, str(out / "main.lua")],
        cwd=work,
        env=env,
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        raise SystemExit(result.stderr)
    calls = calls_path.read_text(encoding="utf-8").splitlines()
    state: dict[str, str] = {}
    for line in state_path.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            state[key] = value
    return calls, state


def main() -> int:
    lua = find_lua()
    if lua is None:
        raise SystemExit("Lua 5.4 not found; set LUA or install lua")

    fixture = HERE / "fixtures" / "min.sb3"
    with tempfile.TemporaryDirectory() as tmp_name:
        tmp = Path(tmp_name)
        out = tmp / "min"
        summary = decompile(fixture, out, fps=30, opt=3)
        out_vec = tmp / "min-vector"
        decompile(fixture, out_vec, fps=30, opt=3, vectorize=True)
        calls, state = run_stub(lua, out, tmp, tag="o3")
        calls_vec, state_vec = run_stub(lua, out_vec, tmp, tag="o3-vector")
        project_lua = (out / "project.lua").read_text(encoding="utf-8")
        project_lua_vec = (out_vec / "project.lua").read_text(encoding="utf-8")
        main_lua = (out / "main.lua").read_text(encoding="utf-8")
        asset_lines = [
            f"{name} ({len((out / 'assets' / name).read_bytes())} bytes)"
            for name in sorted(summary["assets"])
        ]
        warnings = "\n".join(f"- {warning}" for warning in summary["warnings"])
        report = f"""# Decompiler output for min.sb3

Input: `~/.capy/work/ref/min.sb3`, copied byte-for-byte to
`tests/sb3_to_lua/fixtures/min.sb3`.

| Property | Value |
|---|---|
| Targets | {summary["targets"]} |
| Scripts | {summary["scripts"]} |
| Procedures | {summary["procedures"]} |
| Broadcasts | {summary["broadcasts"]} |
| Assets | {", ".join(asset_lines)} |
| fps | {summary["fps"]} |
| Optimisation | O{summary["opt"]} |
| Vectorize | off (default) |

Warnings:

{warnings or "- none"}

## project.lua (O3, default)

```lua
{project_lua.rstrip()}
```

The default keeps one `scratch.yield()` at the end of every loop iteration, so
headless frame timing matches Scratch's one-pass-per-frame model.

## project.lua (O3, --vectorize)

```lua
{project_lua_vec.rstrip()}
```

`--vectorize` elides the yield inside this provably pure computation loop. That
is a timing change: the loop finishes in one pass instead of one iteration per
frame. It is off by default.

## main.lua

```lua
{main_lua.rstrip()}
```

## Stub execution (O3, default)

The stub records every block call and variable access. `S2L_FRAMES=1`,
`S2L_SEED=42`. It does not model frame scheduling, so all three loop iterations
still appear in this one-frame trace; the differential harness is the timing
oracle for the `scratch.yield()` calls.

```
{chr(10).join(calls)}
```

Final state:

```
{chr(10).join(f"{key}={value}" for key, value in sorted(state.items()))}
```

## Stub execution (O3, --vectorize)

```
{chr(10).join(calls_vec)}
```

Final state:

```
{chr(10).join(f"{key}={value}" for key, value in sorted(state_vec.items()))}
```
"""
        report_path = HERE / "report" / "min.md"
        report_path.parent.mkdir(parents=True, exist_ok=True)
        report_path.write_text(report, encoding="utf-8", newline="\n")
        print(f"wrote {report_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
