#!/usr/bin/env python3
"""Self-checks for the scratch2lua verification harness.

Run with:
    python -m pytest tests/test_harness.py -q

The tests generate one small fixture, exercise the scratch-vm reference
runner twice (determinism), validate the SPEC 4.1 trace shape, exercise the
trace comparator on equal/different inputs, and smoke-test the Lua wrapper
with a fake project that prints valid JSON lines.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

TESTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = TESTS_DIR.parent
HARNESS = TESTS_DIR / "harness"
sys.path.insert(0, str(TESTS_DIR))
sys.path.insert(0, str(HARNESS))

import gen_fixtures  # noqa: E402
import run_lua  # noqa: E402

NODE = shutil.which("node")
DEFAULT_NODE_PATH = Path.home() / ".capy" / "work" / "ref" / "node_modules"


def node_env() -> dict[str, str]:
    environment = os.environ.copy()
    if "NODE_PATH" not in environment and DEFAULT_NODE_PATH.is_dir():
        environment["NODE_PATH"] = str(DEFAULT_NODE_PATH)
    return environment


def require_node() -> None:
    if not NODE:
        pytest.skip("node is not installed")
    probe = subprocess.run(
        [NODE, "-e", "require.resolve('scratch-vm')"],
        cwd=str(REPO_ROOT),
        env=node_env(),
        capture_output=True,
        stdin=subprocess.DEVNULL,
        text=True,
    )
    if probe.returncode != 0:
        pytest.skip("scratch-vm is not resolvable (set NODE_PATH)")


def require_lua() -> Path:
    explicit = os.environ.get("S2L_LUA")
    try:
        return run_lua.find_lua(explicit)
    except run_lua.LuaError as error:
        pytest.skip(str(error))


def run_reference(fixture: Path, trace: Path, frames: int,
                  *extra: str) -> subprocess.CompletedProcess[str]:
    command = [
        str(NODE), str(HARNESS / "run_sb3.js"), str(fixture),
        "--frames", str(frames), "--fields", "all", "--trace", str(trace),
        "--quiet", *extra,
    ]
    return subprocess.run(
        command, cwd=str(REPO_ROOT), env=node_env(),
        capture_output=True, stdin=subprocess.DEVNULL, text=True, timeout=180,
    )


def load_jsonl(path: Path) -> list[dict]:
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()
            if line.strip()]


@pytest.fixture(scope="module")
def generated_fixture(tmp_path_factory: pytest.TempPathFactory) -> tuple[Path, dict]:
    out = tmp_path_factory.mktemp("generated")
    manifest = out / "manifest.json"
    entries = gen_fixtures.generate(out, manifest, {"motion_basics"})
    assert len(entries) == 1
    return out / "motion_basics.sb3", entries[0]


@pytest.fixture(scope="module")
def reference_traces(generated_fixture, tmp_path_factory: pytest.TempPathFactory):
    require_node()
    fixture, entry = generated_fixture
    directory = tmp_path_factory.mktemp("reference")
    first = directory / "first.jsonl"
    second = directory / "second.jsonl"
    result = run_reference(fixture, first, entry["frames"])
    assert result.returncode == 0, result.stderr
    result = run_reference(fixture, second, entry["frames"])
    assert result.returncode == 0, result.stderr
    return first, second, entry


def test_generator_is_deterministic(tmp_path: Path) -> None:
    first = tmp_path / "first"
    second = tmp_path / "second"
    entries_a = gen_fixtures.generate(first, first / "manifest.json",
                                     {"motion_basics", "lists_basic"})
    entries_b = gen_fixtures.generate(second, second / "manifest.json",
                                     {"motion_basics", "lists_basic"})
    assert [entry["project_sha256"] for entry in entries_a] == [
        entry["project_sha256"] for entry in entries_b]
    for name in ("motion_basics", "lists_basic"):
        assert (first / f"{name}.sb3").read_bytes() == (
            second / f"{name}.sb3").read_bytes()
        assert (first / f"{name}.manifest.json").is_file()


def test_reference_is_deterministic(reference_traces) -> None:
    first, second, _entry = reference_traces
    assert first.read_bytes() == second.read_bytes()


def test_trace_schema(reference_traces) -> None:
    first, _second, entry = reference_traces
    frames = load_jsonl(first)
    assert len(frames) == entry["frames"]
    for index, frame in enumerate(frames):
        assert frame["frame"] == index
        assert isinstance(frame["timer"], (int, float))
        assert frame["timer"] >= 0
        assert isinstance(frame["answer"], str)
        assert isinstance(frame["clones"], int)
        assert frame["clones"] >= 0
        mouse = frame["mouse"]
        assert isinstance(mouse["x"], (int, float))
        assert isinstance(mouse["y"], (int, float))
        assert isinstance(mouse["down"], bool)
        assert isinstance(frame["targets"], list) and frame["targets"]
        assert frame["targets"][0]["name"] == "Stage"
        for target in frame["targets"]:
            for field in ("name", "clone", "x", "y", "direction", "size",
                          "visible", "costume", "volume", "effects",
                          "variables", "lists", "say", "pen_down"):
                assert field in target, f"missing {field}"
            assert isinstance(target["name"], str)
            assert isinstance(target["clone"], bool)
            assert isinstance(target["visible"], bool)
            assert isinstance(target["variables"], dict)
            assert isinstance(target["lists"], dict)
            assert isinstance(target["effects"], dict)
            assert isinstance(target["pen_down"], bool)
            assert target["say"] is None or isinstance(target["say"], str)


def test_compare_traces_equal_and_different(reference_traces, tmp_path: Path) -> None:
    first, second, _entry = reference_traces
    comparator = HARNESS / "compare_traces.py"

    equal = subprocess.run(
        [sys.executable, str(comparator), str(first), str(second)],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert equal.returncode == 0, equal.stderr

    frames = load_jsonl(first)
    changed = json.loads(json.dumps(frames))
    changed[0]["targets"][1]["x"] = float(changed[0]["targets"][1]["x"]) + 5
    changed_path = tmp_path / "changed.jsonl"
    changed_path.write_text(
        "\n".join(json.dumps(frame) for frame in changed) + "\n",
        encoding="utf-8",
    )
    different = subprocess.run(
        [sys.executable, str(comparator), str(first), str(changed_path)],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert different.returncode == 1
    assert "targets[1].x" in different.stderr

    ignored = subprocess.run(
        [sys.executable, str(comparator), str(first), str(changed_path),
         "--ignore", "targets[*].x"],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert ignored.returncode == 0, ignored.stderr

    tiny = json.loads(json.dumps(frames))
    tiny[0]["targets"][1]["x"] = float(tiny[0]["targets"][1]["x"]) + 1e-8
    tiny_path = tmp_path / "tiny.jsonl"
    tiny_path.write_text(
        "\n".join(json.dumps(frame) for frame in tiny) + "\n",
        encoding="utf-8",
    )
    tolerance = subprocess.run(
        [sys.executable, str(comparator), str(first), str(tiny_path),
         "--tolerance", "1e-6"],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert tolerance.returncode == 0, tolerance.stderr


def test_compare_traces_optional_fields(reference_traces, tmp_path: Path) -> None:
    first, _second, _entry = reference_traces
    comparator = HARNESS / "compare_traces.py"
    frames = load_jsonl(first)
    optional_removed = json.loads(json.dumps(frames))
    for frame in optional_removed:
        for target in frame["targets"]:
            for field in ("volume", "effects", "say", "pen_down"):
                target.pop(field, None)
    path = tmp_path / "optional-removed.jsonl"
    path.write_text("\n".join(json.dumps(frame) for frame in optional_removed) + "\n",
                    encoding="utf-8")
    result = subprocess.run(
        [sys.executable, str(comparator), str(first), str(path)],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert result.returncode == 0, result.stderr

    required_removed = json.loads(json.dumps(frames))
    required_removed[0]["targets"][1].pop("x")
    path = tmp_path / "required-removed.jsonl"
    path.write_text("\n".join(json.dumps(frame) for frame in required_removed) + "\n",
                    encoding="utf-8")
    result = subprocess.run(
        [sys.executable, str(comparator), str(first), str(path)],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert result.returncode == 1


def test_compare_traces_optional_globals(reference_traces, tmp_path: Path) -> None:
    first, _second, _entry = reference_traces
    comparator = HARNESS / "compare_traces.py"
    frames = load_jsonl(first)
    lua_like = json.loads(json.dumps(frames))
    for frame in lua_like:
        frame["pen"] = []
        frame["pen_count"] = 0
        frame["pen_hash"] = 0
        frame.pop("timer", None)
    path = tmp_path / "lua-like.jsonl"
    path.write_text(
        "\n".join(json.dumps(frame) for frame in lua_like) + "\n",
        encoding="utf-8",
    )
    result = subprocess.run(
        [sys.executable, str(comparator), str(first), str(path)],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert result.returncode == 0, result.stderr


def test_compare_traces_target_order(reference_traces, tmp_path: Path) -> None:
    first, _second, _entry = reference_traces
    comparator = HARNESS / "compare_traces.py"
    frames = load_jsonl(first)
    reversed_frames = json.loads(json.dumps(frames))
    for frame in reversed_frames:
        frame["targets"] = list(reversed(frame["targets"]))
    path = tmp_path / "reversed.jsonl"
    path.write_text(
        "\n".join(json.dumps(frame) for frame in reversed_frames) + "\n",
        encoding="utf-8",
    )
    strict = subprocess.run(
        [sys.executable, str(comparator), str(first), str(path)],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert strict.returncode == 1
    relaxed = subprocess.run(
        [sys.executable, str(comparator), str(first), str(path),
         "--ignore-target-order"],
        capture_output=True, stdin=subprocess.DEVNULL, text=True,
    )
    assert relaxed.returncode == 0, relaxed.stderr


def _fake_lua_project(directory: Path, frames: int = 3) -> None:
    (directory / "main.lua").write_text(
        'local frames = tonumber(os.getenv("S2L_FRAMES") or "0")\n'
        'local seed = tonumber(os.getenv("S2L_SEED") or "0")\n'
        'assert(os.getenv("S2L_TRACE") == "1", "S2L_TRACE")\n'
        'for i = 0, frames - 1 do\n'
        '  print(string.format(\'{"frame":%d,"targets":[],"timer":%s,'
        '"answer":"","mouse":{"x":0,"y":0,"down":false},"clones":0}\','
        ' i, tostring((i + seed) / 30)))\n'
        'end\n',
        encoding="utf-8",
    )


def test_run_lua_smoke(tmp_path: Path) -> None:
    lua = require_lua()
    project = tmp_path / "project"
    project.mkdir()
    _fake_lua_project(project, frames=3)
    trace = tmp_path / "lua.jsonl"
    result = run_lua.run_lua(project, frames=3, seed=2, trace_path=trace,
                             lua=lua, timeout=30)
    assert result.frames == 3
    assert result.returncode == 0
    frames = load_jsonl(trace)
    assert [frame["frame"] for frame in frames] == [0, 1, 2]
    assert frames[0]["timer"] == pytest.approx(2 / 30)


def test_run_lua_inputs(tmp_path: Path) -> None:
    lua = require_lua()
    project = tmp_path / "project"
    project.mkdir()
    (project / "main.lua").write_text(
        """local inputs = require("inputs")
local frames = tonumber(os.getenv("S2L_FRAMES") or "0")
for i = 0, frames - 1 do
  local s = inputs[i] or {}
  local click = (s.click == true) and "true" or "false"
  print(string.format('{"frame":%d,"mx":%s,"my":%s,"down":%s,"click":%s}', i, tostring(s.mouse_x), tostring(s.mouse_y), tostring(s.mouse_down), click))
end
""",
        encoding="utf-8",
    )
    inputs = {
        "keys": [
            {"frame": 1, "key": "space", "down": True},
            {"frame": 3, "key": "space", "down": False},
        ],
        "mouse": [{"frame": 1, "x": 10, "y": 20}],
        "clicks": [{"frame": 2, "x": 0, "y": 0}],
    }
    trace = tmp_path / "lua.jsonl"
    result = run_lua.run_lua(project, frames=4, trace_path=trace,
                             lua=lua, inputs=inputs)
    assert result.inputs_path is not None and result.inputs_path.is_file()
    text = result.inputs_path.read_text(encoding="utf-8")
    assert "click = true" in text
    assert 'keys = { "space" }' in text
    frames = load_jsonl(trace)
    assert frames[2]["down"] is True
    assert frames[2]["click"] is True
    assert frames[3]["down"] is False
    assert frames[3]["click"] is False


def test_run_lua_reports_stderr(tmp_path: Path) -> None:
    lua = require_lua()
    project = tmp_path / "bad"
    project.mkdir()
    (project / "main.lua").write_text('error("boom")\n', encoding="utf-8")
    with pytest.raises(run_lua.LuaError) as error:
        run_lua.run_lua(project, frames=1, trace_path=tmp_path / "x.jsonl",
                        lua=lua, timeout=30)
    assert "boom" in error.value.stderr
    assert error.value.returncode != 0


def test_run_lua_rejects_non_json(tmp_path: Path) -> None:
    lua = require_lua()
    project = tmp_path / "noisy"
    project.mkdir()
    (project / "main.lua").write_text('print("not json")\n', encoding="utf-8")
    with pytest.raises(run_lua.LuaError):
        run_lua.run_lua(project, frames=1, trace_path=tmp_path / "x.jsonl",
                        lua=lua, timeout=30)
