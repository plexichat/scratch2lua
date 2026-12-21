#!/usr/bin/env python3
"""Acceptance smoke test for real, large Scratch projects.

These projects are not checked into git (one is 33 MB). Put them in
``$S2L_REAL_DIR`` (default ``~/.capy/work/ref/real``) using these names:

    blank.sb3       minimal project, one sprite, no code
    game2048.sb3    2048 remake
    physics.sb3     Physics Playground v0.5
    mast3d.sb3      The Mast [3D]

For each project the test:
  1. decompiles it with ``python -m s2l decompile``;
  2. syntax-checks the generated ``project.lua`` with the reference Lua;
  3. runs N frames headlessly with the reference Lua and captures a trace;
  4. checks the process succeeded, the trace has one line per frame and every
     target snapshot has the required fields;
  5. prints a compact summary (targets, variables, generated KB, runtime).

It is a smoke test: real projects use timers, mouse and randomness, so it checks
liveness and structure, not frame-exact equality (the small generated fixtures do
that). Set ``S2L_REAL_DIR`` to a directory with the four files, or run with
``--dir``. Exits 0 if every available project passes, 77 (skip) if none exist.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import re
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DIR = Path.home() / ".capy" / "work" / "ref" / "real"
PROJECTS = {
    "blank.sb3": {"frames": 5, "min_targets": 2},
    "game2048.sb3": {"frames": 30, "min_targets": 10},
    "physics.sb3": {"frames": 30, "min_targets": 6},
    "mast3d.sb3": {"frames": 30, "min_targets": 20},
}
REQUIRED = ("name", "clone", "x", "y", "direction", "size", "visible", "costume",
            "variables", "lists")
BANNED = (
    ("vm.run", re.compile(r"vm\s*\.\s*run")),
    ("exec{op=", re.compile(r"exec\s*\{\s*op\s*=")),
    ("opcode dispatch", re.compile(r"opcode")),
    ("block table", re.compile(r"blocks?\s*\[")),
    ("dispatch function", re.compile(r"dispatch\w*\s*\(")),
    ("callback repeat", re.compile(r"scratch\.repeat_\s*\(")),
    ("callback forever", re.compile(r"scratch\.forever\s*\(")),
    ("callback repeat_until", re.compile(r"scratch\.repeat_until\s*\(")),
    ("empty-string plus", re.compile(r'""\s*\+|\+\s*""')),
    ("empty-string minus", re.compile(r'""\s*-|-\s*""')),
    ("empty-string numeric arg", re.compile(
        r'scratch\.(?:add|sub|mul|div|mod|lt|gt|lte|gte|round|list_item'
        r'|list_index_of|letter_of)\(\s*""\s*[,)]'
        r'|scratch\.(?:add|sub|mul|div|mod|lt|gt|lte|gte)\([^,()]*,\s*""\s*[,)]')),
)
NATIVE_MARKERS = ("self.vars.", "self.lists.", "self:", "for ", "while ", "if ")
FIELD_DOT_BRACKET = re.compile(r"[A-Za-z_]\w*\.\[")
NUMERIC_EMPTY = re.compile(r'scratch\.(?:add|sub|mul|div|lt|gt)\((?:""|[^)\n]*, "")')


def strip_lua_literals(text: str) -> str:
    """Replace string and comment contents with a marker.

    The marker is not empty, so greps for empty-string operands do not fire
    on real literals like ``"0"``, while asset-data blobs still vanish.
    """
    text = re.sub(r"--\[\[.*?\]\]", " ", text, flags=re.S)
    text = re.sub(r"--[^\n]*", " ", text)
    text = re.sub(r'"(?:\\.|[^"\\])*"', '"S"', text)
    text = re.sub(r"'(?:\\.|[^'\\])*'", "'S'", text)
    return text



def find_lua() -> str | None:
    for c in (
        os.environ.get("S2L_LUA"),
        str(Path.home() / ".capy" / "work" / "ref" / "lua.exe"),
        str(Path.home() / ".capy" / "work" / "ref" / "lua"),
        shutil.which("lua5.4"),
        shutil.which("lua"),
    ):
        if c and Path(c).exists():
            return c
    return None


def check_trace(text: str, frames: int) -> tuple[int, str | None]:
    lines = [ln for ln in text.splitlines() if ln.strip()]
    if len(lines) != frames:
        return len(lines), f"expected {frames} trace lines, got {len(lines)}"
    for i, line in enumerate(lines):
        try:
            row = json.loads(line)
        except json.JSONDecodeError as exc:
            return len(lines), f"line {i} is not JSON: {exc}"
        if "targets" not in row or "frame" not in row:
            return len(lines), f"line {i} lacks frame/targets"
        for t in row["targets"]:
            missing = [k for k in REQUIRED if k not in t]
            if missing:
                return len(lines), f"line {i} target {t.get('name')} missing {missing}"
    return len(lines), None


def run_project(sb3: Path, cfg: dict, lua: str, work: Path, timeout: int) -> dict:
    name = sb3.stem
    out = work / name
    out.mkdir(parents=True, exist_ok=True)
    t0 = time.time()
    proc = subprocess.run(
        [sys.executable, "-m", "s2l", "decompile", str(sb3), "-o", str(out)],
        cwd=str(ROOT), capture_output=True, text=True, encoding="utf-8",
        errors="replace", timeout=timeout,
    )
    decompile_s = round(time.time() - t0, 2)
    info = {"project": sb3.name, "size_mb": round(sb3.stat().st_size / 1e6, 2),
            "decompile_s": decompile_s, "decompile_status": proc.returncode}
    if proc.returncode != 0:
        info["error"] = (proc.stderr or proc.stdout)[-3000:]
        return info

    project_lua = out / "project.lua"
    info["lua_kb"] = round(project_lua.stat().st_size / 1024, 1) if project_lua.exists() else 0
    info["assets"] = len(list((out / "assets").glob("*"))) if (out / "assets").is_dir() else 0
    text = project_lua.read_text(encoding="utf-8", errors="replace") if project_lua.exists() else ""
    code = strip_lua_literals(text)
    hits = [name for name, rx in BANNED if rx.search(code)]
    if FIELD_DOT_BRACKET.search(code):
        hits.append("dot before bracket")
    info["dispatch_hits"] = hits
    info["native_markers"] = {m: text.count(m) for m in NATIVE_MARKERS}
    if hits:
        info["error"] = f"non-native dispatch shim in output: {hits}"
        return info
    regressions = []
    if FIELD_DOT_BRACKET.search(strip_lua_literals(text)):
        regressions.append("field dot-bracket")
    if NUMERIC_EMPTY.search(text):
        regressions.append("numeric empty literal")
    info["regression_hits"] = regressions
    if regressions:
        info["error"] = f"emitter regression in output: {regressions}"
        return info
    has_scripts = "scratch.when_" in text
    if has_scripts and not all(info["native_markers"][m] for m in ("self.vars.", "self:")):
        info["error"] = "output lacks native self.vars/self: constructs"
        return info

    check = subprocess.run(
        [lua, "-e", f"assert(loadfile('{project_lua.as_posix()}'))"],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        timeout=120,
    )
    info["syntax_status"] = check.returncode
    if check.returncode != 0:
        info["error"] = check.stderr[-3000:]
        return info

    frames = int(cfg.get("frames", 30))
    env = dict(os.environ)
    env.update({"S2L_FRAMES": str(frames), "S2L_TRACE": "1", "S2L_SEED": "1"})
    t0 = time.time()
    run = subprocess.run(
        [lua, "main.lua"], cwd=str(out), env=env, capture_output=True, text=True,
        encoding="utf-8", errors="replace", timeout=timeout,
    )
    info["run_s"] = round(time.time() - t0, 2)
    info["run_status"] = run.returncode
    if run.returncode != 0:
        info["error"] = (run.stderr or run.stdout)[-4000:]
        return info
    count, problem = check_trace(run.stdout, frames)
    info["trace_lines"] = count
    if problem:
        info["error"] = problem
        return info

    rows = [json.loads(ln) for ln in run.stdout.splitlines() if ln.strip()]
    last = rows[-1]
    info["targets"] = len(last["targets"])
    info["clones"] = last.get("clones", 0)
    info["variables"] = sum(len(t.get("variables", {})) for t in last["targets"])
    if info["targets"] < int(cfg.get("min_targets", 1)):
        info["error"] = f"only {info['targets']} targets, expected {cfg['min_targets']}"
    info["ok"] = "error" not in info
    return info


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", default=os.environ.get("S2L_REAL_DIR", str(DEFAULT_DIR)))
    ap.add_argument("--only", help="comma-separated project names")
    ap.add_argument("--timeout", type=int, default=600)
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args()

    src = Path(args.dir)
    lua = find_lua()
    if lua is None:
        print("no Lua interpreter found", file=sys.stderr)
        return 2
    only = set(args.only.split(",")) if args.only else None
    available = [src / n for n in PROJECTS if (src / n).exists() and (not only or n in only)]
    if not available:
        print(f"skip: no real projects in {src}", file=sys.stderr)
        return 77

    results = []
    with tempfile.TemporaryDirectory(prefix="s2l-real-") as tmp:
        for sb3 in available:
            print(f"== {sb3.name}", file=sys.stderr)
            res = run_project(sb3, PROJECTS[sb3.name], lua, Path(tmp), args.timeout)
            results.append(res)
            if args.json:
                print(json.dumps(res, sort_keys=True))
            else:
                if res.get("ok"):
                    print(f"  ok  {res['size_mb']} MB -> {res['lua_kb']} KB Lua, "
                          f"{res['targets']} targets, {res['variables']} vars, "
                          f"{res['run_s']}s")
                else:
                    print(f"  FAIL {res.get('error', 'unknown')}")
    good = all(r.get("ok") for r in results)
    return 0 if good else 1


if __name__ == "__main__":
    raise SystemExit(main())
