#!/usr/bin/env python3
"""Run the Lua stdlib test suite and validate trace JSON.

Usage:
    python tests/stdlib/run.py
    LUA=/path/to/lua python tests/stdlib/run.py

The default interpreter is the reference Lua 5.4 binary used by this
repository's development setup: ~/.capy/work/ref/lua.exe.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TEST_DIR = Path(__file__).resolve().parent
DEFAULT_LUA = Path.home() / ".capy" / "work" / "ref" / "lua.exe"


def lua_path() -> str:
    entries = [
        ROOT / "stdlib" / "?.lua",
        ROOT / "stdlib" / "?" / "init.lua",
        TEST_DIR / "?.lua",
    ]
    return ";".join(str(entry) for entry in entries) + ";;"


def run_lua(
    lua: str,
    script: Path,
    timeout: int = 180,
    extra_env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env["LUA_PATH"] = lua_path()
    if extra_env:
        env.update(extra_env)
    return subprocess.run(
        [lua, str(script)],
        cwd=str(ROOT),
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
    )


def check_trace_json(lua: str) -> tuple[bool, str]:
    script = TEST_DIR / "trace_dump.lua"
    result = run_lua(lua, script)
    if result.returncode != 0:
        return False, f"trace_dump failed:\n{result.stderr}"

    lines = [line for line in result.stdout.splitlines() if line.strip()]
    if len(lines) != 2:
        return False, f"expected 2 trace lines, got {len(lines)}: {lines!r}"

    try:
        traces = [json.loads(line) for line in lines]
    except json.JSONDecodeError as error:
        return False, f"invalid JSON: {error}\n{result.stdout}"

    for index, trace in enumerate(traces):
        if trace.get("frame") != index:
            return False, f"line {index} frame is {trace.get('frame')!r}"
        for key in ("frame", "targets", "timer", "answer", "mouse", "clones", "pen"):
            if key not in trace:
                return False, f"trace line {index} missing {key!r}"
        if trace["clones"] != 1:
            return False, f"expected one clone, got {trace['clones']!r}"
        if not isinstance(trace["pen"], list) or len(trace["pen"]) != 1:
            return False, f"expected one pen segment, got {trace['pen']!r}"
        segment = trace["pen"][0]
        for key in ("x1", "y1", "x2", "y2", "color", "size"):
            if key not in segment:
                return False, f"pen segment missing {key!r}"
        if segment["color"] != 255:
            return False, f"default pen color should be blue (255), got {segment['color']!r}"

        targets = trace["targets"]
        if len(targets) != 3:
            return False, f"expected 3 targets, got {len(targets)}"
        stage, sprite, clone = targets
        if stage["name"] != "Stage" or stage["clone"] is not False:
            return False, f"bad stage target: {stage!r}"
        if stage["say"] is not None:
            return False, "stage say must be null"
        if stage["variables"] != {"score": 5, "flag": True}:
            return False, f"stage variables: {stage['variables']!r}"
        if stage["lists"] != {"items": ["a", 1]}:
            return False, f"stage lists: {stage['lists']!r}"
        if sprite["name"] != "Sprite1" or sprite["clone"] is not False:
            return False, f"bad sprite target: {sprite!r}"
        if sprite["say"] != 'he said "hi"\nnext':
            return False, f"sprite say: {sprite['say']!r}"
        if sprite["effects"].get("ghost") != 20:
            return False, f"sprite effects: {sprite['effects']!r}"
        if sprite["pen_down"] is not True:
            return False, "sprite pen_down should be true"
        if clone["clone"] is not True or clone["name"] != "Sprite1":
            return False, f"bad clone target: {clone!r}"
        for target in targets:
            for key in (
                "name",
                "clone",
                "x",
                "y",
                "direction",
                "size",
                "visible",
                "costume",
                "variables",
                "lists",
            ):
                if key not in target:
                    return False, f"target {target.get('name')!r} missing {key!r}"
            if not isinstance(target["variables"], dict):
                return False, "variables must be an object"
            if not isinstance(target["lists"], dict):
                return False, "lists must be an object"
        mouse = trace["mouse"]
        if set(mouse) != {"x", "y", "down"}:
            return False, f"mouse keys: {mouse!r}"
        if abs(trace["timer"] - index / 30) > 1e-9:
            return False, f"timer: {trace['timer']!r}"

    if '": ' in result.stdout:
        return False, "trace JSON is not compact"

    return True, "2 frame lines, schema and types valid"


MAIN_LUA = r'''local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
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
'''

PROJECT_LUA = '''local scratch = require("scratch")
return scratch.project{
  sprites = {
    {
      name = "Sprite1",
      costumes = { { name = "costume1", asset = "" } },
      variables = { n = 0 },
      scripts = {
        scratch.when_green_flag(function(self)
          while true do
            self.vars.n = self.vars.n + 1
            scratch.yield()
          end
        end),
      },
    },
  },
}
'''


def check_main_entry(lua: str) -> tuple[bool, str]:
    with tempfile.TemporaryDirectory(prefix="scratch-main-") as directory:
        directory = Path(directory)
        shutil.copytree(ROOT / "stdlib", directory / "stdlib")
        (directory / "main.lua").write_text(MAIN_LUA, encoding="utf-8")
        (directory / "project.lua").write_text(PROJECT_LUA, encoding="utf-8")
        env = {key: value for key, value in os.environ.items() if key != "LUA_PATH"}
        env["S2L_FRAMES"] = "2"
        env["S2L_TRACE"] = "1"
        result = subprocess.run(
            [lua, "main.lua"],
            cwd=str(directory),
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
        )
        if result.returncode != 0:
            return False, "main.lua failed:\n" + result.stderr
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        if len(lines) != 2:
            return False, f"main.lua emitted {len(lines)} trace lines"
        try:
            traces = [json.loads(line) for line in lines]
        except json.JSONDecodeError as error:
            return False, f"main.lua trace is not JSON: {error}"
        if [trace["frame"] for trace in traces] != [0, 1]:
            return False, f"main.lua frames: {[trace['frame'] for trace in traces]!r}"
        values = [trace["targets"][1]["variables"].get("n") for trace in traces]
        if values != [1, 2]:
            return False, f"main.lua variables: {values!r}"
        return True, "S2L_FRAMES/S2L_TRACE main.lua works from its directory"


def check_trace_env(lua: str) -> tuple[bool, str]:
    script = TEST_DIR / "trace_env_dump.lua"
    cases = [
        ("default", {}, True, True, False),
        ("lists off", {"S2L_TRACE_LISTS": "0"}, False, True, False),
        ("pen count off", {"S2L_TRACE_PEN": "0"}, True, False, False),
        ("pen full", {"S2L_TRACE_PEN": "full"}, True, True, True),
    ]
    for label, extra, want_lists, want_count, want_pen in cases:
        result = run_lua(lua, script, extra_env=extra)
        if result.returncode != 0:
            return False, f"{label}: {result.stderr}"
        lines = [line for line in result.stdout.splitlines() if line.strip()]
        if len(lines) != 1:
            return False, f"{label}: expected one line, got {lines!r}"
        trace = json.loads(lines[0])
        stage = trace["targets"][0]
        has_lists = isinstance(stage.get("lists"), dict) and "items" in stage["lists"]
        has_count = "pen_count" in trace and "pen_hash" in trace
        has_pen = isinstance(trace.get("pen"), list) and len(trace["pen"]) == 1
        if (has_lists, has_count, has_pen) != (want_lists, want_count, want_pen):
            return False, (
                f"{label}: lists={has_lists}, pen_count={has_count}, "
                f"pen={has_pen}"
            )
    return True, "lists/pen env switches honored"


def main() -> int:
    lua = os.environ.get("LUA", str(DEFAULT_LUA))
    if not Path(lua).exists():
        print(f"FAIL: Lua interpreter not found: {lua}", file=sys.stderr)
        return 2

    failures: list[str] = []
    tests = sorted(TEST_DIR.glob("test_*.lua"))

    print(f"Lua: {lua}")
    print(f"Project: {ROOT}")
    for test in tests:
        result = run_lua(lua, test)
        output = (result.stdout + result.stderr).strip()
        if result.returncode == 0:
            print(output if output else f"PASS {test.name}")
        else:
            failures.append(test.name)
            print(f"FAIL {test.name}")
            print(output)

    ok, message = check_trace_json(lua)
    if ok:
        print(f"PASS trace JSON ({message})")
    else:
        failures.append("trace JSON")
        print(f"FAIL trace JSON: {message}")

    ok, message = check_trace_env(lua)
    if ok:
        print(f"PASS trace env ({message})")
    else:
        failures.append("trace env")
        print(f"FAIL trace env: {message}")

    ok, message = check_main_entry(lua)
    if ok:
        print(f"PASS main.lua entry ({message})")
    else:
        failures.append("main.lua entry")
        print(f"FAIL main.lua entry: {message}")

    if failures:
        print(f"\n{len(failures)} failure(s): {', '.join(failures)}")
        return 1
    print(f"\nAll {len(tests)} Lua tests and the trace JSON check passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
