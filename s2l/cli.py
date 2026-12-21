"""Command-line entry point for the scratch2lua toolchain.

Subcommands:
  decompile   .sb3 -> canonical Lua project directory
  compile     canonical/hand-written Lua project -> .sb3
  run         decompile + run the Lua project headlessly
  roundtrip   decompile -> compile -> compare behaviour with the reference VM
  info        print toolchain and reference tool availability
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from . import __version__

ROOT = Path(__file__).resolve().parent.parent
STDLIB = ROOT / "stdlib"


def _json_default(value: object) -> object:
    if isinstance(value, bytes):
        return f"<{len(value)} bytes>"
    return str(value)
MAIN_LUA = """\
local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\\\])") or ""
package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path
local scratch = require("scratch")
local project = require("project")

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"
if frames or trace then
  scratch.run(project, { frames = frames, seed = seed, trace = trace })
else
  scratch.run(project)
end
"""



def _jsonable(value):
    if isinstance(value, bytes):
        return f"<{len(value)} bytes>"
    if isinstance(value, dict):
        return {key: _jsonable(item) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [_jsonable(item) for item in value]
    if value is None or isinstance(value, (str, int, float, bool)):
        return value
    return f"<{type(value).__name__}>"


def _copy_stdlib(out_dir: Path) -> None:
    if not STDLIB.exists():
        raise SystemExit(f"stdlib not found at {STDLIB}")
    dest = out_dir / "stdlib"
    dest.mkdir(parents=True, exist_ok=True)
    for item in STDLIB.iterdir():
        if item.is_dir():
            shutil.copytree(item, dest / item.name, dirs_exist_ok=True)
        elif item.is_file():
            shutil.copy2(item, dest / item.name)


def _ensure_main(out_dir: Path) -> None:
    main = out_dir / "main.lua"
    if not main.exists():
        main.write_text(MAIN_LUA, encoding="utf-8")


def cmd_decompile(args: argparse.Namespace) -> int:
    from .sb3_to_lua import decompile

    out = Path(args.output)
    out.mkdir(parents=True, exist_ok=True)
    meta = decompile(args.input, out, fps=args.fps, opt=args.opt,
                     vectorize=args.vectorize, stats=args.stats)
    _copy_stdlib(out)
    _ensure_main(out)
    print(json.dumps(_jsonable({"output": str(out), "meta": meta}), indent=2, sort_keys=True))
    return 0


def cmd_compile(args: argparse.Namespace) -> int:
    from .lua_to_sb3 import compile_file

    src = Path(args.input)
    out = Path(args.output)
    assets = Path(args.assets) if args.assets else (src.parent / "assets")
    if not assets.is_dir():
        assets = None
    meta = compile_file(src, out, assets_dir=assets, optimize=args.opt)
    print(json.dumps(_jsonable({"output": str(out), "meta": meta}), indent=2, sort_keys=True))
    return 0


def _find_lua(explicit: str | None) -> str | None:
    candidates = [
        explicit,
        os.environ.get("S2L_LUA"),
        str(Path.home() / ".capy" / "work" / "ref" / "lua.exe"),
        str(Path.home() / ".capy" / "work" / "ref" / "lua"),
        shutil.which("lua5.4"),
        shutil.which("lua54"),
        shutil.which("lua"),
    ]
    for c in candidates:
        if c and Path(c).exists():
            return str(c)
    return None


def _find_slc(explicit: str | None) -> str | None:
    candidates = [
        explicit,
        os.environ.get("S2L_SLC"),
        str(ROOT / "c" / "bin" / "slc.exe"),
        str(ROOT / "c" / "bin" / "slc"),
        str(ROOT / "bin" / "slc.exe"),
        str(ROOT / "bin" / "slc"),
    ]
    for c in candidates:
        if c and Path(c).exists():
            return str(c)
    return None


def _run_lua(project_dir: Path, frames: int | None, trace: bool, lua: str | None,
             seed: int | None = None, timeout: int = 300) -> subprocess.CompletedProcess:
    exe = _find_lua(lua)
    if exe is None:
        raise SystemExit("no Lua interpreter found; pass --lua or build bin/slc")
    env = dict(os.environ)
    if frames is not None:
        env["S2L_FRAMES"] = str(frames)
    env["S2L_TRACE"] = "1" if trace else "0"
    if seed is not None:
        env["S2L_SEED"] = str(seed)
    return subprocess.run(
        [exe, "main.lua"],
        cwd=str(project_dir),
        env=env,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )


def cmd_run(args: argparse.Namespace) -> int:
    src = Path(args.input)
    tmp = Path(tempfile.mkdtemp(prefix="s2l-run-"))
    try:
        if src.suffix.lower() == ".sb3":
            from .sb3_to_lua import decompile

            decompile(src, tmp, fps=args.fps, opt=args.opt,
                      vectorize=args.vectorize)
            _copy_stdlib(tmp)
            _ensure_main(tmp)
        else:
            target = tmp / "project"
            if src.is_dir():
                shutil.copytree(src, target, dirs_exist_ok=True)
            else:
                target.mkdir(parents=True)
                shutil.copy2(src, target / "project.lua")
            _ensure_main(target)
            if not (target / "stdlib").exists():
                _copy_stdlib(target)
            tmp = target
        proc = _run_lua(tmp, args.frames, args.trace, args.lua, args.seed)
        sys.stdout.write(proc.stdout)
        sys.stderr.write(proc.stderr)
        return proc.returncode
    finally:
        if not args.keep:
            shutil.rmtree(tmp, ignore_errors=True)
        else:
            print(f"kept: {tmp}", file=sys.stderr)


def _find_node() -> str | None:
    return shutil.which("node")


def cmd_roundtrip(args: argparse.Namespace) -> int:
    from .sb3_to_lua import decompile

    work = Path(args.output).resolve()
    work.mkdir(parents=True, exist_ok=True)
    lua_dir = work / "lua"
    lua_dir.mkdir(exist_ok=True)
    meta = decompile(args.input, lua_dir, fps=args.fps, opt=args.opt,
                     vectorize=args.vectorize)
    _copy_stdlib(lua_dir)
    _ensure_main(lua_dir)

    from .lua_to_sb3 import compile_file

    rebuilt = work / "rebuilt.sb3"
    compile_meta = compile_file(lua_dir / "project.lua", rebuilt,
                                assets_dir=lua_dir / "assets", optimize=args.opt)
    result = {"lua": str(lua_dir), "sb3": str(rebuilt), "project": meta,
              "compile": compile_meta}

    if args.frames:
        proc = _run_lua(lua_dir, args.frames, True, args.lua, args.seed)
        trace_path = work / "lua-trace.jsonl"
        trace_path.write_text(proc.stdout, encoding="utf-8")
        result["lua_trace"] = str(trace_path)
        result["lua_status"] = proc.returncode
        if proc.returncode != 0:
            sys.stderr.write(proc.stderr)
            print(json.dumps(_jsonable(result), indent=2, sort_keys=True))
            return proc.returncode

        harness = ROOT / "tests" / "harness" / "run_sb3.js"
        node = _find_node()
        if harness.exists() and node:
            env = dict(os.environ)
            ref_mods = Path.home() / ".capy" / "work" / "ref" / "node_modules"
            if "NODE_PATH" not in env and ref_mods.is_dir():
                env["NODE_PATH"] = str(ref_mods)
            ref_trace = work / "ref-trace.jsonl"
            for src, dst in ((Path(args.input), work / "original.sb3"),
                             (rebuilt, work / "rebuilt-run.sb3")):
                if src != dst:
                    shutil.copy2(src, dst)
            cmds = [
                [node, str(harness), str(work / "original.sb3"),
                 "--frames", str(args.frames), "--trace", str(work / "original-trace.jsonl")],
                [node, str(harness), str(work / "rebuilt-run.sb3"),
                 "--frames", str(args.frames), "--trace", str(ref_trace)],
            ]
            statuses = []
            for cmd in cmds:
                p = subprocess.run(cmd, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=600)
                statuses.append({"cmd": cmd, "status": p.returncode,
                                 "stderr": p.stderr[-2000:]})
                if p.returncode != 0:
                    result["harness"] = statuses
                    print(json.dumps(_jsonable(result), indent=2, sort_keys=True))
                    return p.returncode
            result["harness"] = statuses

            compare = ROOT / "tests" / "harness" / "compare_traces.py"
            if compare.exists():
                pairs = [
                    (work / "lua-trace.jsonl", work / "original-trace.jsonl", "lua-vs-scratch"),
                    (work / "original-trace.jsonl", ref_trace, "original-vs-rebuilt"),
                ]
                checks = []
                for a, b, label in pairs:
                    p = subprocess.run(
                        [sys.executable, str(compare), str(a), str(b)],
                        capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=300)
                    checks.append({"check": label, "status": p.returncode,
                                   "stdout": p.stdout[-4000:], "stderr": p.stderr[-4000:]})
                result["checks"] = checks
                print(json.dumps(_jsonable(result), indent=2, sort_keys=True))
                return 0 if all(c["status"] == 0 for c in checks) else 1

    print(json.dumps(_jsonable(result), indent=2, sort_keys=True))
    return 0


def cmd_info(args: argparse.Namespace) -> int:
    info = {
        "version": __version__,
        "root": str(ROOT),
        "stdlib": STDLIB.exists(),
        "lua": _find_lua(None),
        "slc": _find_slc(None),
        "node": _find_node(),
        "reference_lua": (Path.home() / ".capy" / "work" / "ref" / "lua.exe").exists(),
        "reference_scratch_vm": (Path.home() / ".capy" / "work" / "ref" / "node_modules" / "scratch-vm").exists(),
    }
    print(json.dumps(info, indent=2, sort_keys=True, default=_json_default))
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="s2l", description=__doc__.splitlines()[0])
    p.add_argument("--version", action="version", version=__version__)
    sub = p.add_subparsers(dest="command", required=True)

    d = sub.add_parser("decompile", help=".sb3 -> canonical Lua project")
    d.add_argument("input")
    d.add_argument("-o", "--output", required=True)
    d.add_argument("--fps", type=int, default=30, choices=(30, 60))
    d.add_argument("-O", "--opt", type=int, default=3, choices=(0, 1, 2, 3))
    d.add_argument("--vectorize", action="store_true")
    d.add_argument("--stats", action="store_true")
    d.set_defaults(func=cmd_decompile)

    c = sub.add_parser("compile", help="Lua project -> .sb3")
    c.add_argument("input")
    c.add_argument("-o", "--output", required=True)
    c.add_argument("--assets")
    c.add_argument("-O", "--opt", type=int, default=3, choices=(0, 1, 2, 3))
    c.set_defaults(func=cmd_compile)

    r = sub.add_parser("run", help="run a project headlessly")
    r.add_argument("input")
    r.add_argument("--frames", type=int)
    r.add_argument("--seed", type=int)
    r.add_argument("--trace", action="store_true")
    r.add_argument("--lua")
    r.add_argument("--keep", action="store_true")
    r.add_argument("--fps", type=int, default=30)
    r.add_argument("-O", "--opt", type=int, default=3, choices=(0, 1, 2, 3))
    r.add_argument("--vectorize", action="store_true")
    r.set_defaults(func=cmd_run)

    rt = sub.add_parser("roundtrip", help="decompile, compile, compare")
    rt.add_argument("input")
    rt.add_argument("-o", "--output", required=True)
    rt.add_argument("--frames", type=int, default=0)
    rt.add_argument("--seed", type=int)
    rt.add_argument("--lua")
    rt.add_argument("--fps", type=int, default=30)
    rt.add_argument("-O", "--opt", type=int, default=3, choices=(0, 1, 2, 3))
    rt.add_argument("--vectorize", action="store_true")
    rt.set_defaults(func=cmd_roundtrip)

    i = sub.add_parser("info", help="show toolchain availability")
    i.set_defaults(func=cmd_info)
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
