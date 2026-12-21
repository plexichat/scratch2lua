"""Tests for the Lua -> Scratch 3 compiler.

Run with::

    python -m pytest tests/lua_to_sb3

The scratch-vm execution tests use ``tests/lua_to_sb3/run_sb3.js`` and the
reference node_modules directory at ``~/.capy/work/ref/node_modules`` (override
with ``S2L_NODE_MODULES``).  They are skipped when node or scratch-vm is not
installed.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from s2l.lua_to_sb3 import (  # noqa: E402
    CompileError,
    _wav_silent,
    compile_file,
    compile_source,
)

FIXTURES = Path(__file__).resolve().parent / "fixtures"
RUNNER = Path(__file__).resolve().parent / "run_sb3.js"
DEFAULT_NODE_MODULES = Path.home() / ".capy" / "work" / "ref" / "node_modules"


def _node_modules() -> Path:
    return Path(os.environ.get("S2L_NODE_MODULES", DEFAULT_NODE_MODULES))


def _node() -> str | None:
    return shutil.which("node")


requires_vm = pytest.mark.skipif(
    _node() is None or not (_node_modules() / "scratch-vm").is_dir(),
    reason="node or scratch-vm reference checkout is unavailable",
)


# ---------------------------------------------------------------------------
# Fixtures and expectations
# ---------------------------------------------------------------------------

CASES: dict[str, tuple[int, dict]] = {
    "green_flag_set.lua": (
        20,
        {
            "targets": {
                "Stage": {"variables": {"global_counter": 3}},
                "Sprite1": {"variables": {"local_score": 5}},
            }
        },
    ),
    "motion.lua": (
        5,
        {
            "targets": {
                "Mover": {"x": 20, "y": 15, "direction": 45, "size": 100},
            }
        },
    ),
    "early_return.lua": (
        10,
        {
            "targets": {
                "Returner": {"variables": {"before": 1, "after": 0}},
            }
        },
    ),
    "if_else.lua": (
        5,
        {
            "targets": {
                "Decider": {"variables": {"branch": "zero", "kind": "A!"}},
            }
        },
    ),
    "loops.lua": (
        20,
        {
            "targets": {
                "Looper": {
                    "variables": {
                        "count": 20,
                        "ticks": 3,
                        "finished": 1,
                    }
                }
            },
            "min_vars": {"Looper": {"spin": 1}},
        },
    ),
    "custom_block.lua": (
        25,
        {
            "targets": {
                "Caller": {
                    "y": 5,
                    "variables": {"fact": 120, "picked": 1, "jumped": 1},
                }
            }
        },
    ),
    "list_ops.lua": (
        10,
        {
            "targets": {
                "Lister": {
                    "variables": {
                        "total": 6,
                        "first": 5,
                        "last": 10,
                        "combined": 33,
                    },
                    "lists": {"items": ["99", "10"]},
                }
            }
        },
    ),
    "broadcast_wait.lua": (
        20,
        {
            "targets": {
                "Stage": {"variables": {"hits": 3}},
                "Sender": {"variables": {"done": 1}},
            }
        },
    ),
    "pen.lua": (
        5,
        {
            "targets": {"Artist": {"x": 10, "variables": {"done": 1}}},
        },
    ),
    "clones.lua": (
        20,
        {
            "targets": {"Stage": {"variables": {"clones": 2}}},
            "clone_count": 2,
        },
    ),
    "native_list_helpers.lua": (
        10,
        {
            "targets": {
                "Stage": {"lists": {"Data": ["1", "0", "9"], "Cleared": []}},
                "Checker": {
                    "variables": {
                        "found": 1,
                        "length": 3,
                        "first": "1",
                        "combined": "102",
                        "at": 2,
                        "my.id": 1,
                        "vol": 100,
                    },
                    "lists": {"local_items": []},
                },
            }
        },
    ),
    "stage_globals.lua": (
        10,
        {
            "targets": {
                "Stage": {"variables": {"score": 7}},
                "Shadow": {
                    "variables": {"score": 3, "global_seen": 9},
                },
            }
        },
    ),
    "native_operators.lua": (
        20,
        {
            "targets": {
                "Calculator": {
                    "variables": {
                        "a": 14,
                        "b": 20,
                        "c": 3,
                        "d": 3.5,
                        "neg": -5,
                        "text": "ab",
                        "logic": 1,
                        "sum": 10,
                        "w": 3,
                        "r": 3,
                        "last": 6,
                        "le": True,
                        "ne": True,
                        "chars": 3,
                        "floor": 3,
                    }
                }
            }
        },
    ),
    "empty_script.lua": (
        5,
        {"targets": {"Idle": {"variables": {"ready": 1}}}},
    ),
    "sanitized_param.lua": (
        5,
        {"targets": {"Sanitize": {"variables": {"out": 42}}}},
    ),
    "duplicate_proc.lua": (
        5,
        {
            "targets": {
                "Duplicator": {"variables": {"first": 11, "second": 22}}
            }
        },
    ),
    "unicode_names.lua": (
        5,
        {
            "targets": {
                "Stage": {"variables": {"global score": 7}},
                "猫 Cat": {
                    "variables": {"my score": 42},
                    "lists": {"my list": ["a", "z"]},
                },
            }
        },
    ),
    "goto_keyword.lua": (
        5,
        {"targets": {"Pointer": {"x": 30, "y": 40}}},
    ),
    "legacy_helpers.lua": (
        20,
        {
            "targets": {
                "Legacy": {
                    "variables": {"count": 7, "item": 6, "legacy": 4},
                    "lists": {"items": ["9", "2", "3"]},
                }
            },
            "min_vars": {"Legacy": {"spin": 1}},
        },
    ),
}


def _loose_equal(actual, expected) -> bool:
    if isinstance(expected, bool):
        if isinstance(actual, bool):
            return actual is expected
        return str(actual).strip().lower() == ("true" if expected else "false")
    if isinstance(expected, (int, float)) and not isinstance(expected, bool):
        try:
            return abs(float(actual) - float(expected)) < 1e-9
        except (TypeError, ValueError):
            return False
    return str(actual) == str(expected)


def assert_subset(expected, actual, where="") -> None:
    if isinstance(expected, dict):
        assert isinstance(actual, dict), f"{where}: expected object, got {actual!r}"
        for key, value in expected.items():
            assert key in actual, f"{where}: missing key {key!r} in {sorted(actual)}"
            assert_subset(value, actual[key], f"{where}.{key}")
        return
    if isinstance(expected, list):
        assert isinstance(actual, list), f"{where}: expected array, got {actual!r}"
        assert len(expected) == len(actual), f"{where}: length {len(actual)} != {len(expected)}"
        for index, value in enumerate(expected):
            assert_subset(value, actual[index], f"{where}[{index}]")
        return
    assert _loose_equal(actual, expected), f"{where}: {actual!r} != {expected!r}"


def _find_target(state: dict, name: str, *, clone: bool = False) -> dict:
    for target in state["targets"]:
        if target["name"] == name and bool(target["isClone"]) == clone:
            return target
    raise AssertionError(f"target {name!r} (clone={clone}) not found")


def _run_capture(
    args: list[str],
    *,
    cwd: Path | str,
    env: dict | None = None,
    timeout: int = 120,
) -> tuple[int, str, str]:
    import tempfile

    def quote(value: str) -> str:
        return '"' + str(value).replace('"', '\\"') + '"'

    with tempfile.TemporaryDirectory() as directory:
        out_path = Path(directory) / "stdout.txt"
        err_path = Path(directory) / "stderr.txt"
        command = " ".join(quote(arg) for arg in args)
        command += f" > {quote(str(out_path))} 2> {quote(str(err_path))}"
        if os.name == "nt":
            # subprocess + pytest capture can hit invalid inherited handles on
            # Windows; os.system lets cmd.exe own the redirection handles.
            command = f"cd /d {quote(str(cwd))} && {command} < NUL"
            old_env = {}
            if env is not None:
                for key, value in env.items():
                    old_env[key] = os.environ.get(key)
                    os.environ[key] = value
            try:
                returncode = os.system(command)
            finally:
                for key, value in old_env.items():
                    if value is None:
                        os.environ.pop(key, None)
                    else:
                        os.environ[key] = value
        else:
            completed = subprocess.run(
                command,
                cwd=str(cwd),
                env=env,
                shell=True,
                timeout=timeout,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            returncode = completed.returncode
        return (
            returncode,
            out_path.read_text(encoding="utf-8", errors="replace"),
            err_path.read_text(encoding="utf-8", errors="replace"),
        )


def _run_sb3(sb3: Path, frames: int, seed: int = 1) -> dict:
    node = _node()
    assert node is not None
    env = os.environ.copy()
    env["NODE_PATH"] = str(_node_modules())
    returncode, stdout, stderr = _run_capture(
        [
            node,
            str(RUNNER),
            str(sb3),
            "--frames",
            str(frames),
            "--seed",
            str(seed),
        ],
        cwd=ROOT,
        env=env,
    )
    if returncode != 0:
        message = "scratch-vm runner failed for %s:" % sb3.name
        message += chr(10) + "stdout:" + chr(10) + stdout
        message += chr(10) + "stderr:" + chr(10) + stderr
        pytest.fail(message)
    lines = [line for line in stdout.splitlines() if line.strip()]
    if not lines:
        message = "scratch-vm runner produced no JSON for %s:" % sb3.name
        message += chr(10) + "stderr:" + chr(10) + stderr
        pytest.fail(message)
    return json.loads(lines[-1])

@pytest.fixture(scope="session")
def compiled(tmp_path_factory: pytest.TempPathFactory) -> dict[str, Path]:
    out_dir = tmp_path_factory.mktemp("sb3")
    result: dict[str, Path] = {}
    for lua in sorted(FIXTURES.glob("*.lua")):
        output = out_dir / (lua.stem + ".sb3")
        compile_file(str(lua), str(output))
        result[lua.name] = output
    return result


def _project(sb3: Path) -> dict:
    with zipfile.ZipFile(sb3) as archive:
        return json.loads(archive.read("project.json"))


def _target(project: dict, name: str) -> dict:
    for target in project["targets"]:
        if target["name"] == name:
            return target
    raise AssertionError(f"target {name!r} not found")


# ---------------------------------------------------------------------------
# scratch-vm execution
# ---------------------------------------------------------------------------


@requires_vm
@pytest.mark.parametrize("case", sorted(CASES))
def test_run_fixture(case: str, compiled: dict[str, Path]) -> None:
    frames, expected = CASES[case]
    state = _run_sb3(compiled[case], frames)
    for name, target_expected in expected.get("targets", {}).items():
        target = _find_target(state, name)
        assert_subset(target_expected, target, f"{case}:{name}")
    for name, minimums in expected.get("min_vars", {}).items():
        target = _find_target(state, name)
        for variable, minimum in minimums.items():
            assert float(target["variables"][variable]) >= float(minimum), (
                f"{case}:{name}.{variable} did not advance"
            )
    if "clone_count" in expected:
        assert state["cloneCount"] == expected["clone_count"]


# ---------------------------------------------------------------------------
# Project/JSON structure
# ---------------------------------------------------------------------------


def test_project_json_shape(compiled: dict[str, Path]) -> None:
    sb3 = compiled["green_flag_set.lua"]
    project = _project(sb3)
    assert project["meta"]["semver"] == "3.0.0"
    assert project["targets"][0]["isStage"] is True
    assert project["targets"][0]["name"] == "Stage"
    assert project["targets"][1]["isStage"] is False
    assert project["monitors"] == []
    assert project["extensions"] == []
    with zipfile.ZipFile(sb3) as archive:
        names = set(archive.namelist())
        assert "project.json" in names
        for target in project["targets"]:
            for costume in target["costumes"]:
                assert costume["md5ext"] in names
                data = archive.read(costume["md5ext"])
                assert costume["assetId"] == hashlib.md5(data).hexdigest()
                assert costume["dataFormat"] in {"svg", "png", "jpg", "jpeg", "bmp", "gif"}
    for target in project["targets"]:
        for block_id, block in target["blocks"].items():
            assert re.fullmatch(r"b[0-9]+", block_id), block_id
            if block.get("topLevel"):
                assert isinstance(block.get("x"), (int, float))
                assert isinstance(block.get("y"), (int, float))
            for key in ("next", "parent"):
                if block.get(key) is not None:
                    assert block[key] in target["blocks"]


def test_empty_scripts(compiled: dict[str, Path]) -> None:
    project = _project(compiled["empty_script.lua"])
    stage = project["targets"][0]
    hats = [
        block
        for block in stage["blocks"].values()
        if block.get("opcode") in ("event_whenflagclicked", "event_whenbroadcastreceived")
    ]
    assert len(hats) == 2
    assert all(block["next"] is None for block in hats)
    idle = _target(project, "Idle")
    idle_hat = next(
        block
        for block in idle["blocks"].values()
        if block.get("opcode") == "event_whenflagclicked"
    )
    assert idle_hat["next"] is not None


def test_broadcast_case_insensitive(compiled: dict[str, Path]) -> None:
    project = _project(compiled["broadcast_wait.lua"])
    stage = project["targets"][0]
    assert list(stage["broadcasts"].values()) == ["go"]
    broadcast_id = next(iter(stage["broadcasts"]))
    menus = [
        block
        for target in project["targets"]
        for block in target["blocks"].values()
        if block.get("opcode") == "event_broadcast_menu"
    ]
    assert menus
    assert all(block["fields"]["BROADCAST_OPTION"][1] == broadcast_id for block in menus)
    hats = [
        block
        for target in project["targets"]
        for block in target["blocks"].values()
        if block.get("opcode") == "event_whenbroadcastreceived"
    ]
    assert hats
    assert all(block["fields"]["BROADCAST_OPTION"][0] == "go" for block in hats)


def test_duplicate_procedures_get_unique_proccodes(compiled: dict[str, Path]) -> None:
    project = _project(compiled["duplicate_proc.lua"])
    target = _target(project, "Duplicator")
    prototypes = [
        block
        for block in target["blocks"].values()
        if block.get("opcode") == "procedures_prototype"
    ]
    assert len(prototypes) == 2
    proccodes = {block["mutation"]["proccode"] for block in prototypes}
    assert len(proccodes) == 2
    calls = [
        block
        for block in target["blocks"].values()
        if block.get("opcode") == "procedures_call"
    ]
    assert {block["mutation"]["proccode"] for block in calls} == proccodes


@requires_vm
def test_native_loop_chain_regression() -> None:
    source = """
local scratch = require("scratch")
return scratch.project{
  stage = {},
  sprites = {
    { name = "S", variables = { id = 0 }, scripts = {
        scratch.when_green_flag(function(self)
          self.vars.id = 0
          for i = 1, 3 do
            self.vars.id = i
          end
          self:say("after")
        end),
      } },
  },
}
"""
    result = compile_source(source, path="chain.lua")
    target = _target(result["project"], "S")
    hat = next(
        (block_id, block)
        for block_id, block in target["blocks"].items()
        if block.get("opcode") == "event_whenflagclicked"
    )[0]
    sequence = []
    current = hat
    while current is not None:
        block = target["blocks"][current]
        sequence.append(block["opcode"])
        current = block["next"]
    assert "control_repeat" in sequence
    assert sequence[-1] == "looks_say"
    assert sequence.index("control_repeat") < sequence.index("looks_say")
    assert not any(
        block.get("topLevel") and block.get("opcode") == "control_repeat"
        for block in target["blocks"].values()
    )
    # And it executes: the loop variable reaches 3, then the say block runs.
    import tempfile

    with tempfile.TemporaryDirectory() as directory:
        output = Path(directory) / "chain.sb3"
        compile_source(source, str(output), path="chain.lua")
        state = _run_sb3(output, 10)
    assert _loose_equal(_find_target(state, "S")["variables"]["id"], 3)


# ---------------------------------------------------------------------------
# Assets
# ---------------------------------------------------------------------------


def test_assets_are_copied_and_hashed(tmp_path: Path) -> None:
    assets = tmp_path / "assets"
    assets.mkdir()
    svg = b'<svg xmlns="http://www.w3.org/2000/svg" width="4" height="4"/>'
    wav = _wav_silent(8000)
    (assets / "back.svg").write_bytes(svg)
    (assets / "beep.wav").write_bytes(wav)
    lua = tmp_path / "project.lua"
    lua.write_text(
        """
local scratch = require("scratch")
return scratch.project{
  stage = {
    costumes = { { name = "back", asset = "back.svg", resolution = 1, cx = 2, cy = 2 } },
    sounds = { { name = "beep", asset = "beep.wav" } },
    scripts = { scratch.when_green_flag(function(stage) end) },
  },
}
""",
        encoding="utf-8",
    )
    output = tmp_path / "out.sb3"
    compile_file(str(lua), str(output), assets_dir=str(assets))
    project = _project(output)
    stage = project["targets"][0]
    costume = stage["costumes"][0]
    sound = stage["sounds"][0]
    assert costume["assetId"] == hashlib.md5(svg).hexdigest()
    assert costume["md5ext"] == f"{hashlib.md5(svg).hexdigest()}.svg"
    assert sound["assetId"] == hashlib.md5(wav).hexdigest()
    assert sound["dataFormat"] == "wav"
    assert sound["rate"] == 8000
    assert sound["sampleCount"] == 0
    with zipfile.ZipFile(output) as archive:
        assert archive.read(costume["md5ext"]) == svg
        assert archive.read(sound["md5ext"]) == wav


def test_placeholder_assets_are_valid(tmp_path: Path) -> None:
    lua = tmp_path / "project.lua"
    lua.write_text(
        """
local scratch = require("scratch")
return scratch.project{
  stage = {
    costumes = { { name = "backdrop", resolution = 1 } },
    sounds = { { name = "silent" } },
  },
  sprites = { { name = "S", scripts = {} } },
}
""",
        encoding="utf-8",
    )
    output = tmp_path / "out.sb3"
    compile_file(str(lua), str(output))
    project = _project(output)
    with zipfile.ZipFile(output) as archive:
        stage = project["targets"][0]
        costume = stage["costumes"][0]
        sound = stage["sounds"][0]
        svg = archive.read(costume["md5ext"])
        wav = archive.read(sound["md5ext"])
        sprite_costume = project["targets"][1]["costumes"][0]
        assert sprite_costume["md5ext"] in archive.namelist()
    assert svg.startswith(b"<svg") and b"</svg>" in svg
    assert len(wav) == 44
    assert wav[:4] == b"RIFF"
    assert sound["rate"] == 44100
    assert sound["sampleCount"] == 0


# ---------------------------------------------------------------------------
# Diagnostics
# ---------------------------------------------------------------------------


def _wrap(body: str) -> str:
    return f"""
local scratch = require("scratch")
return scratch.project{{
  stage = {{}},
  sprites = {{
    {{ name = "S", variables = {{ x = 0, y = 0 }}, scripts = {{
        scratch.when_green_flag(function(self)
{body}
        end),
      }} }},
  }},
}}
"""


@pytest.mark.parametrize(
    "body,needle",
    [
        ("          scratch.frobnicate()", "unknown scratch statement"),
        ("          scratch.set('x', table.concat(self.lists.items))", "table.concat"),
        ("          self.vars.x = self.visible", "self.visible"),
        ("          break", "break is not supported"),
        ("          function f() end", "nested function"),
    ],
)
def test_compile_errors_have_locations(body: str, needle: str) -> None:
    with pytest.raises(CompileError) as caught:
        compile_source(_wrap(body), path="input.lua")
    message = str(caught.value)
    assert re.search(r"input\.lua:\d+:\d+:", message), message
    assert needle in message


def test_nonempty_list_replacement_is_error() -> None:
    source = """
local scratch = require("scratch")
return scratch.project{
  stage = { lists = { Data = { "0" } } },
  sprites = {
    {
      name = "S",
      scripts = {
        scratch.when_green_flag(function(self)
          scratch.stage.lists.Data = { "1", "2" }
        end),
      },
    },
  },
}
"""
    with pytest.raises(CompileError) as caught:
        compile_source(source, path="list.lua")
    assert "non-empty table literal" in str(caught.value)
    assert re.search(r"list\.lua:\d+:\d+:", str(caught.value))


def test_early_return_inside_procedure_is_error() -> None:
    source = """
local scratch = require("scratch")
return scratch.project{
  stage = {},
  sprites = {
    {
      name = "S",
      procedures = {
        p = {
          proccode = "p",
          params = {},
          body = function(self)
            if self.x > 0 then
              return
            end
          end,
        },
      },
      scripts = {},
    },
  },
}
"""
    with pytest.raises(CompileError) as caught:
        compile_source(source, path="procedure.lua")
    assert "bare return" in str(caught.value)
    assert re.search(r"procedure\.lua:\d+:\d+:", str(caught.value))


def test_syntax_error_has_location() -> None:
    with pytest.raises(CompileError) as caught:
        compile_source(
            "local scratch = require('scratch')\nreturn scratch.project{\n",
            path="bad.lua",
        )
    assert re.search(r"bad\.lua:\d+:\d+:", str(caught.value))


# ---------------------------------------------------------------------------
# Lexer / parser support
# ---------------------------------------------------------------------------


def test_lexer_long_strings_comments_numbers_escapes(tmp_path: Path) -> None:
    source = """
--[[ a long
comment ]]
local scratch = require("scratch")
local HEX = 0x10
local HEXF = 0x1.8p1
local FLOATNUM = 1.5e2
local ESCAPES = "\\65\\66\\t"
local LONG = [=[long "string"]=]
return scratch.project{
  name = LONG,
  stage = {
    variables = {
      hex = HEX,
      hexf = HEXF,
      floatnum = FLOATNUM,
      escapes = ESCAPES,
    },
  },
}
"""
    result = compile_source(source, path="lexer.lua")
    variables = _target(result["project"], "Stage")["variables"]
    values = {item[0]: item[1] for item in variables.values()}
    assert values["hex"] == 16
    assert values["hexf"] == 3.0
    assert values["floatnum"] == 150.0
    assert values["escapes"] == "AB\t"


# ---------------------------------------------------------------------------
# Optimisation and CLI
# ---------------------------------------------------------------------------


def test_opt0_vs_opt3(compiled: dict[str, Path]) -> None:
    lua = FIXTURES / "native_operators.lua"
    o0 = compile_file(str(lua), str(compiled["native_operators.lua"]), optimize=0)
    o3 = compile_file(
        str(lua), str(compiled["native_operators.lua"].with_suffix(".o3.sb3")), optimize=3
    )
    assert o0["stats"]["blocks"] >= o3["stats"]["blocks"]
    assert o0["stats"]["blocks"] > o3["stats"]["blocks"]


def test_cli(tmp_path: Path) -> None:
    output = tmp_path / "cli.sb3"
    returncode, stdout, stderr = _run_capture(
        [
            sys.executable,
            "-m",
            "s2l.lua_to_sb3",
            str(FIXTURES / "motion.lua"),
            "-o",
            str(output),
            "--opt",
            "0",
            "--stats",
        ],
        cwd=ROOT,
    )
    assert returncode == 0, stderr
    assert output.is_file()
    assert '"blocks"' in stdout
