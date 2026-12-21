"""Tests for the .sb3 -> canonical native Lua decompiler."""

from __future__ import annotations

import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(REPO))

from sb3_builder import (  # noqa: E402
    B,
    DEFAULT_SVG,
    Menu,
    Obscured,
    ProjectBuilder,
    Raw,
    Shadow,
    broadcast,
    color,
    list_ref,
    num,
    png_bytes,
    text,
    var,
    wav_bytes,
)
from s2l.sb3_to_lua import build_ir, decompile  # noqa: E402


FIXTURES = HERE / "fixtures"
STUB = HERE / "stub" / "scratch.lua"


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


LUA = find_lua()


def menu(opcode: str, field: str, value: str) -> Menu:
    return Menu(opcode, {field: [value, None]})


class DecompilerTest(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    # -- helpers ------------------------------------------------------------

    def decompile_project(
        self,
        project: ProjectBuilder,
        *,
        opt: int = 3,
        fps: int = 30,
        vectorize: bool = False,
        stats: bool = False,
    ) -> tuple[Path, dict, str]:
        sb3 = project.save(self.tmp / "project.sb3")
        out = self.tmp / "out"
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            summary = decompile(
                sb3, out, fps=fps, opt=opt, vectorize=vectorize, stats=stats
            )
        self.assert_lua_syntax(out)
        return out, summary, stderr.getvalue()

    def assert_lua_syntax(self, path: Path) -> None:
        if LUA is None:
            self.skipTest("Lua interpreter not available")
        if path.is_dir():
            files = self.lua_files(path)
        else:
            files = [path]
        for file in files:
            result = subprocess.run(
                [LUA, "-e", f"assert(loadfile([==[{file}]==]))"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, f"{file}: {result.stderr}")

    def run_stub(
        self,
        out: Path,
        *,
        frames: int | None = 1,
        seed: int | None = None,
        trace: bool = False,
        yield_budget: int = 50,
        cwd: Path | None = None,
    ) -> tuple[list[str], dict[str, str]]:
        if LUA is None:
            self.skipTest("Lua interpreter not available")
        stdlib = out / "stdlib"
        stdlib.mkdir(exist_ok=True)
        shutil.copyfile(STUB, stdlib / "scratch.lua")
        calls_path = self.tmp / "calls.txt"
        state_path = self.tmp / "state.txt"
        env = os.environ.copy()
        env["S2L_CALLS"] = str(calls_path)
        env["S2L_STATE"] = str(state_path)
        env["S2L_YIELD_BUDGET"] = str(yield_budget)
        if frames is None:
            env.pop("S2L_FRAMES", None)
        else:
            env["S2L_FRAMES"] = str(frames)
        if seed is None:
            env.pop("S2L_SEED", None)
        else:
            env["S2L_SEED"] = str(seed)
        if trace:
            env["S2L_TRACE"] = "1"
        else:
            env.pop("S2L_TRACE", None)
        run_cwd = cwd or (self.tmp / "elsewhere")
        run_cwd.mkdir(parents=True, exist_ok=True)
        result = subprocess.run(
            [LUA, str(out / "main.lua")],
            cwd=run_cwd,
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            result.returncode,
            0,
            result.stderr + "\n--- stdout ---\n" + result.stdout,
        )
        calls = calls_path.read_text(encoding="utf-8").splitlines()
        state: dict[str, str] = {}
        if state_path.exists():
            for line in state_path.read_text(encoding="utf-8").splitlines():
                if "=" in line:
                    key, value = line.split("=", 1)
                    state[key] = value
        return calls, state

    @staticmethod
    def lua_files(out: Path) -> list[Path]:
        """Every generated Lua file, in a stable order."""

        return sorted(
            path for path in out.rglob("*.lua") if "stdlib" not in path.parts
        )

    @classmethod
    def text(cls, out: Path) -> str:
        """The whole generated project as one string.

        A decompiled project is split across project.lua, stage.lua,
        sprites/<name>.lua and sprites/<name>/<group>.lua, so assertions about
        generated code read all of them together.
        """

        return "\n".join(
            path.read_text(encoding="utf-8") for path in cls.lua_files(out)
        )

    # -- minimal project ----------------------------------------------------

    def test_min_sb3(self) -> None:
        sb3 = self.tmp / "min.sb3"
        shutil.copy(FIXTURES / "min.sb3", sb3)
        out = self.tmp / "out"
        summary = decompile(sb3, out)
        self.assert_lua_syntax(out)
        lua = self.text(out)
        for expected in [
            'name = "min"',
            "fps = 30",
            "backdrop1",
            "w = 4, h = 4",
            "variables = { score = 0 }",
            "scratch.when_green_flag(function(self)",
            "self.vars.score = 5",
            "for _ = 1, 3 do",
            "self.vars.score = scratch.add(self.vars.score, 2)",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        self.assertEqual(
            (out / "assets" / "Sprite1" / "8235feeeda69bf27a3f43f6b8647c35f.svg").read_bytes(),
            DEFAULT_SVG,
        )
        self.assertEqual(summary["targets"], 2)
        self.assertEqual(summary["scripts"], 1)
        self.assertEqual(summary["broadcasts"], [])

        calls, state = self.run_stub(out, frames=1, seed=42, trace=True)
        self.assertEqual(calls[0], "run(1, 42, true)")
        self.assertEqual(calls[1], 'when_green_flag("Sprite1")')
        self.assertIn('Sprite1.set("score", 5)', calls)
        self.assertEqual(calls.count("scratch.yield()"), 3)
        self.assertEqual(state["Sprite1.score"], "11")
        self.assertEqual(state["Sprite1..x"], "0")

        out_o2 = self.tmp / "out-o2"
        decompile(sb3, out_o2, opt=2)
        self.assertIn("scratch.yield()", self.text(out_o2))

        out_vec = self.tmp / "out-vec"
        decompile(sb3, out_vec, opt=3, vectorize=True)
        self.assertNotIn("scratch.yield()", self.text(out_vec))

    def test_main_environment_and_cwd(self) -> None:
        project = ProjectBuilder("env")
        sprite = project.sprite("Cat")
        sprite.script("event_whenflagclicked", body=[B("looks_nextcostume")])
        out, _, _ = self.decompile_project(project)

        calls, _ = self.run_stub(
            out, frames=None, seed=7, trace=True, cwd=self.tmp / "deep" / "cwd"
        )
        self.assertEqual(calls[0], "run(nil, 7, true)")

        calls, _ = self.run_stub(out, frames=5, seed=None, trace=False)
        self.assertEqual(calls[0], "run(5, nil, false)")

        calls, _ = self.run_stub(out, frames=None, seed=None, trace=False)
        self.assertEqual(calls[0], "run(nil, nil, false)")

    # -- metadata -----------------------------------------------------------

    def test_stage_and_sprite_metadata(self) -> None:
        project = ProjectBuilder("meta")
        stage = project.stage
        stage.fields.update(
            {
                "volume": 80,
                "tempo": 120,
                "currentCostume": 1,
                "videoState": "on",
                "videoTransparency": 25,
                "textToSpeechLanguage": "en",
            }
        )
        stage.costume("backdrop1", cx=240, cy=180)
        sprite = project.sprite(
            "Cat",
            x=10,
            y=-20,
            direction=45,
            size=150,
            visible=False,
            draggable=True,
            rotationStyle="left-right",
            layerOrder=3,
            currentCostume=2,
            volume=70,
        )
        sprite.costume("costume1", cx=47, cy=55)

        out, summary, _ = self.decompile_project(project)
        lua = self.text(out)
        for expected in [
            "x = 10, y = -20, direction = 45, size = 150,",
            "visible = false, draggable = true,",
            'rotation_style = "left-right",',
            "layer_order = 3,",
            "current_costume = 2,",
            "volume = 70,",
            "tempo = 120,",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        self.assertIn("current_costume = 1,", lua)
        self.assertIn("volume = 80,", lua)

        ir = build_ir(self.tmp / "project.sb3")
        self.assertEqual(ir.stage.text_to_speech_language, "en")
        self.assertEqual(ir.stage.video_state, "on")
        self.assertEqual(ir.stage.video_transparency, 25)
        self.assertEqual(ir.sprites[0].rotation_style, "left-right")
        self.assertTrue(ir.sprites[0].draggable)
        self.assertFalse(ir.sprites[0].visible)
        self.assertEqual(summary["targets"], 2)

    def test_costumes_and_sounds(self) -> None:
        project = ProjectBuilder("assets")
        project.stage.costume(
            "backdrop1",
            md5ext="wide.svg",
            cx=50,
            cy=25,
            asset_bytes=b'<svg xmlns="http://www.w3.org/2000/svg" width="100" height="50"></svg>',
        )
        sprite = project.sprite("Cat")
        sprite.costume(
            "viewbox",
            md5ext="viewbox.svg",
            cx=10,
            cy=15,
            asset_bytes=b'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 30"></svg>',
        )
        sprite.costume(
            "bitmap",
            md5ext="bitmap.png",
            resolution=2,
            cx=10,
            cy=15,
            data_format="png",
            asset_bytes=png_bytes(40, 60),
        )
        sprite.sound(
            "pop",
            md5ext="pop.wav",
            rate=22050,
            sample_count=11025,
            asset_bytes=wav_bytes(100),
        )

        out, _, _ = self.decompile_project(project)
        lua = self.text(out)
        for expected in [
            'asset = "stage/wide.svg"',
            "cx = 50, cy = 25, w = 100, h = 50",
            'asset = "Cat/viewbox.svg"',
            "cx = 10, cy = 15, w = 20, h = 30",
            'asset = "Cat/bitmap.png"',
            "resolution = 2, cx = 10, cy = 15, w = 20, h = 30",
            'asset = "Cat/pop.wav"',
            'rate = 22050, samples = 11025, format = "wav"',
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        self.assertEqual(
            (out / "assets" / "Cat" / "bitmap.png").read_bytes(), png_bytes(40, 60)
        )
        self.assertEqual(
            (out / "assets" / "Cat" / "pop.wav").read_bytes(), wav_bytes(100)
        )

    # -- statements ---------------------------------------------------------

    def all_statement_blocks(self) -> list[tuple[str, str]]:
        return [
            (
                "motion_movesteps",
                "self:move(10)",
            ),
            ("motion_turnright", "self:turn_right(15)"),
            ("motion_turnleft", "self:turn_left(15)"),
            ("motion_goto", 'self["goto"](self, "Sprite2")'),
            ("motion_gotoxy", "self:goto_xy(1, 2)"),
            ("motion_glideto", 'self:glide_to(1, "Sprite2")'),
            ("motion_glidesecstoxy", "self:glide_to_xy(1, 2, 3)"),
            ("motion_pointindirection", "self.direction = 90"),
            ("motion_pointtowards", 'self:point_towards("Sprite2")'),
            ("motion_changexby", "self:change_x(1)"),
            ("motion_setx", "self.x = 5"),
            ("motion_changeyby", "self:change_y(1)"),
            ("motion_sety", "self.y = 5"),
            ("motion_ifonedgebounce", "self:bounce_on_edge()"),
            ("motion_setrotationstyle", 'self:set_rotation_style("left-right")'),
            ("looks_say", 'self:say("hi")'),
            ("looks_sayforsecs", 'self:say_for("hi", 1)'),
            ("looks_think", 'self:think("hi")'),
            ("looks_thinkforsecs", 'self:think_for("hi", 1)'),
            ("looks_show", "self.visible = true"),
            ("looks_hide", "self.visible = false"),
            ("looks_switchcostumeto", 'self:switch_costume("costume1")'),
            ("looks_nextcostume", "self:next_costume()"),
            ("looks_switchbackdropto", 'self:switch_backdrop("backdrop1")'),
            (
                "looks_switchbackdroptoandwait",
                'self:switch_backdrop_and_wait("backdrop1")',
            ),
            ("looks_nextbackdrop", "self:next_backdrop()"),
            ("looks_changesizeby", "self:change_size(10)"),
            ("looks_setsizeto", "self.size = 100"),
            ("looks_changeeffectby", 'self:change_effect("color", 1)'),
            ("looks_seteffectto", 'self:set_effect("ghost", 50)'),
            ("looks_cleargraphiceffects", "self:clear_graphic_effects()"),
            ("looks_gotofrontback", 'self:go_to_front_back("front")'),
            (
                "looks_goforwardbackwardlayers",
                "self:go_forward_backward(-2)",
            ),
            ("sound_play", 'self:play_sound("pop")'),
            ("sound_playuntildone", 'self:play_sound_until_done("pop")'),
            ("sound_stopallsounds", "self:stop_all_sounds()"),
            ("sound_setvolumeto", "self:set_volume(50)"),
            ("sound_changevolumeby", "self:change_volume(10)"),
            ("sound_seteffectto", 'self:set_sound_effect("pitch", 10)'),
            ("sound_cleareffects", "self:clear_sound_effects()"),
            ("event_broadcast", 'scratch.broadcast("other")'),
            ("event_broadcastandwait", 'scratch.broadcast_and_wait("other")'),
            ("control_wait", "scratch.wait(1)"),
            ("control_create_clone_of", 'self:create_clone("_myself_")'),
            ("control_delete_this_clone", "self:delete_clone()"),
            ("sensing_touchingobject", 'self:touching("_mouse_")'),
            ("sensing_touchingcolor", "self:touching_color(0xFF0000)"),
            (
                "sensing_coloristouchingcolor",
                "self:color_touching_color(0xFF0000, 0x00FF00)",
            ),
            ("sensing_distanceto", 'self:distance_to("_mouse_")'),
            ("sensing_askandwait", 'self:ask_and_wait("?")'),
            ("sensing_setdragmode", 'self:set_drag_mode("draggable")'),
            ("sensing_resettimer", "scratch.reset_timer()"),
            ("pen_clear", "self:pen_clear()"),
            ("pen_stamp", "self:stamp()"),
            ("pen_penDown", "self:pen_down()"),
            ("pen_penUp", "self:pen_up()"),
            ("pen_setPenColorToColor", "self:set_pen_color(0x00FF00)"),
            (
                "pen_changePenColorParamBy",
                'self:change_pen_color_param("color", 10)',
            ),
            (
                "pen_setPenColorParamTo",
                'self:set_pen_color_param("saturation", 50)',
            ),
            ("pen_changePenSizeBy", "self:change_pen_size(1)"),
            ("pen_setPenSizeTo", "self:set_pen_size(3)"),
            ("pen_setPenShadeToNumber", "self:set_pen_shade(50)"),
            ("pen_changePenShadeBy", "self:change_pen_shade(10)"),
            ("pen_setPenHueToNumber", "self:set_pen_hue(120)"),
            ("pen_changePenHueBy", "self:change_pen_hue(10)"),
        ]

    def statement_block(self, opcode: str) -> B:
        menus = {
            "motion_goto": ("TO", "motion_goto_menu", "Sprite2"),
            "motion_glideto": ("TO", "motion_glideto_menu", "Sprite2"),
            "motion_pointtowards": (
                "TOWARDS",
                "motion_pointtowards_menu",
                "Sprite2",
            ),
            "looks_switchcostumeto": ("COSTUME", "looks_costume", "costume1"),
            "looks_switchbackdropto": ("BACKDROP", "looks_backdrops", "backdrop1"),
            "looks_switchbackdroptoandwait": (
                "BACKDROP",
                "looks_backdrop",
                "backdrop1",
            ),
            "sound_play": ("SOUND_MENU", "sound_sounds_menu", "pop"),
            "sound_playuntildone": ("SOUND_MENU", "sound_sounds_menu", "pop"),
            "control_create_clone_of": (
                "CLONE_OPTION",
                "control_create_clone_of_menu",
                "_myself_",
            ),
            "sensing_touchingobject": (
                "TOUCHINGOBJECTMENU",
                "sensing_touchingobjectmenu",
                "_mouse_",
            ),
            "sensing_distanceto": (
                "DISTANCETOMENU",
                "sensing_distancetomenu",
                "_mouse_",
            ),
        }
        inputs: dict[str, object] = {}
        fields: dict[str, list] = {}
        if opcode in menus:
            input_name, menu_opcode, value = menus[opcode]
            inputs[input_name] = menu(menu_opcode, input_name, value)
        if opcode == "motion_movesteps":
            inputs["STEPS"] = num(10)
        elif opcode == "motion_turnright":
            inputs["DEGREES"] = num(15)
        elif opcode == "motion_turnleft":
            inputs["DEGREES"] = num(15)
        elif opcode == "motion_gotoxy":
            inputs.update({"X": num(1), "Y": num(2)})
        elif opcode == "motion_glideto":
            inputs["SECS"] = num(1)
        elif opcode == "motion_glidesecstoxy":
            inputs.update({"SECS": num(1), "X": num(2), "Y": num(3)})
        elif opcode == "motion_pointindirection":
            inputs["DIRECTION"] = num(90)
        elif opcode == "motion_changexby":
            inputs["DX"] = num(1)
        elif opcode == "motion_setx":
            inputs["X"] = num(5)
        elif opcode == "motion_changeyby":
            inputs["DY"] = num(1)
        elif opcode == "motion_sety":
            inputs["Y"] = num(5)
        elif opcode == "motion_setrotationstyle":
            fields["STYLE"] = ["left-right", None]
        elif opcode in ("looks_say", "looks_think"):
            inputs["MESSAGE"] = text("hi")
        elif opcode in ("looks_sayforsecs", "looks_thinkforsecs"):
            inputs.update({"MESSAGE": text("hi"), "SECS": num(1)})
        elif opcode == "looks_changesizeby":
            inputs["CHANGE"] = num(10)
        elif opcode == "looks_setsizeto":
            inputs["SIZE"] = num(100)
        elif opcode == "looks_changeeffectby":
            fields["EFFECT"] = ["color", None]
            inputs["CHANGE"] = num(1)
        elif opcode == "looks_seteffectto":
            fields["EFFECT"] = ["ghost", None]
            inputs["VALUE"] = num(50)
        elif opcode == "looks_gotofrontback":
            fields["FRONT_BACK"] = ["front", None]
        elif opcode == "looks_goforwardbackwardlayers":
            fields["FORWARD_BACKWARD"] = ["backward", None]
            inputs["NUM"] = num(2)
        elif opcode in ("sound_setvolumeto", "sound_changevolumeby"):
            inputs["VOLUME"] = num(50 if opcode == "sound_setvolumeto" else 10)
        elif opcode == "sound_seteffectto":
            fields["EFFECT"] = ["pitch", None]
            inputs["VALUE"] = num(10)
        elif opcode in ("event_broadcast", "event_broadcastandwait"):
            inputs["BROADCAST_INPUT"] = broadcast("other", "bc2")
        elif opcode == "control_wait":
            inputs["DURATION"] = num(1)
        elif opcode == "sensing_touchingcolor":
            inputs["COLOR"] = color("#ff0000")
        elif opcode == "sensing_coloristouchingcolor":
            inputs["COLOR"] = color("#ff0000")
            inputs["COLOR2"] = color("#00ff00")
        elif opcode == "sensing_askandwait":
            inputs["QUESTION"] = text("?")
        elif opcode == "sensing_setdragmode":
            fields["DRAG_MODE"] = ["draggable", None]
        elif opcode == "pen_setPenColorToColor":
            inputs["COLOR"] = color("#00ff00")
        elif opcode in ("pen_changePenColorParamBy", "pen_setPenColorParamTo"):
            fields["COLOR_PARAM"] = [
                "color" if opcode == "pen_changePenColorParamBy" else "saturation",
                None,
            ]
            inputs["VALUE"] = num(10 if opcode == "pen_changePenColorParamBy" else 50)
        elif opcode in ("pen_changePenSizeBy", "pen_setPenSizeTo"):
            inputs["SIZE"] = num(1 if opcode == "pen_changePenSizeBy" else 3)
        elif opcode in ("pen_setPenShadeToNumber", "pen_changePenShadeBy"):
            inputs["SHADE"] = num(50 if opcode == "pen_setPenShadeToNumber" else 10)
        elif opcode in ("pen_setPenHueToNumber", "pen_changePenHueBy"):
            inputs["HUE"] = num(120 if opcode == "pen_setPenHueToNumber" else 10)
        return B(opcode, inputs=inputs, fields=fields)

    def test_all_statements(self) -> None:
        project = ProjectBuilder("statements")
        sprite = project.sprite("Cat")
        sprite.costume("costume1")
        sprite.sound("pop")
        body = [
            self.statement_block(opcode) for opcode, _ in self.all_statement_blocks()
        ]
        sprite.script("event_whenflagclicked", body=body)
        out, _, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for _opcode, expected in self.all_statement_blocks():
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        self.assertNotIn("data_showvariable", lua)
        self.assertEqual(stderr, "")
        calls, _ = self.run_stub(out)
        self.assertIn('Cat:say("hi")', calls)
        self.assertIn('Cat:goto("Sprite2")', calls)

    def test_null_pen_param_and_empty_numeric_operand(self) -> None:
        project = ProjectBuilder("edge-literals")
        sprite = project.sprite("Cat")
        sprite.costume("costume1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "pen_setPenColorParamTo",
                    inputs={"VALUE": num(30)},
                    fields={"COLOR_PARAM": [None, None]},
                ),
                B(
                    "control_if",
                    inputs={
                        "CONDITION": B(
                            "operator_gt",
                            inputs={"OPERAND1": text(""), "OPERAND2": num(0)},
                        )
                    },
                    body=[B("looks_nextcostume")],
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn('self:set_pen_color_param("color", 30)', lua)
        self.assertIn("if 0 > 0 then", lua)
        self.assertNotIn('set_pen_color_param(""', lua)
        self.assertNotIn('scratch.gt(0, "")', lua)

    def test_property_and_data_statements(self) -> None:
        project = ProjectBuilder("data")
        sprite = project.sprite("Cat")
        sprite.variable("score", 0, "l1")
        sprite.list_var("items", [], "ll1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(5)},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_changevariableby",
                    inputs={"VALUE": num(2)},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_addtolist",
                    inputs={"ITEM": text("a")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_addtolist",
                    inputs={"ITEM": text("b")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_insertatlist",
                    inputs={"INDEX": num(1), "ITEM": text("z")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_replaceitemoflist",
                    inputs={"INDEX": num(2), "ITEM": text("q")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_deleteoflist",
                    inputs={"INDEX": num(1)},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B("data_showvariable", fields={"VARIABLE": ["score", "l1"]}),
                B("data_hidevariable", fields={"VARIABLE": ["score", "l1"]}),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            "self.vars.score = 5",
            "self.vars.score = scratch.add(self.vars.score, 2)",
            'table.insert(self.lists.items, "a")',
            'scratch.list_insert(self.lists.items, 1, "z")',
            'scratch.list_set(self.lists.items, 2, "q")',
            "scratch.list_remove(self.lists.items, 1)",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        self.assertNotIn("showvariable", lua)
        calls, state = self.run_stub(out)
        self.assertEqual(state["Cat.score"], "7")
        self.assertEqual(state["Cat.items"], '["q","b"]')

    # -- reporters ----------------------------------------------------------

    def reporter_block(self, name: str) -> tuple[object, str]:
        if name == "x":
            return B("motion_xposition"), "self.x"
        if name == "y":
            return B("motion_yposition"), "self.y"
        if name == "direction":
            return B("motion_direction"), "self.direction"
        if name == "size":
            return B("looks_size"), "self.size"
        if name == "volume":
            return B("sound_volume"), "self.volume"
        if name == "costume_number":
            return B(
                "looks_costumenumbername", fields={"NUMBER_NAME": ["number", None]}
            ), "self.costume_number"
        if name == "costume_name":
            return B(
                "looks_costumenumbername", fields={"NUMBER_NAME": ["name", None]}
            ), "self.costume_name"
        if name == "backdrop_number":
            return B(
                "looks_backdropnumbername", fields={"NUMBER_NAME": ["number", None]}
            ), "self.backdrop_number"
        if name == "backdrop_name":
            return B(
                "looks_backdropnumbername", fields={"NUMBER_NAME": ["name", None]}
            ), "self.backdrop_name"
        if name == "answer":
            return B("sensing_answer"), "scratch.answer()"
        if name == "key":
            return B(
                "sensing_keypressed",
                inputs={
                    "KEY_OPTION": menu("sensing_keyoptions", "KEY_OPTION", "space")
                },
            ), 'scratch.key_pressed("space")'
        if name == "mouse_down":
            return B("sensing_mousedown"), "scratch.mouse_down()"
        if name == "mouse_x":
            return B("sensing_mousex"), "scratch.mouse_x()"
        if name == "mouse_y":
            return B("sensing_mousey"), "scratch.mouse_y()"
        if name == "loudness":
            return B("sensing_loudness"), "scratch.loudness()"
        if name == "timer":
            return B("sensing_timer"), "scratch.timer()"
        if name == "of":
            return B(
                "sensing_of",
                fields={"PROPERTY": ["x position", None]},
                inputs={"OBJECT": menu("sensing_of_object_menu", "OBJECT", "_stage_")},
            ), 'self:of("x position", "_stage_")'
        if name == "current":
            return B(
                "sensing_current", fields={"CURRENTMENU": ["YEAR", None]}
            ), 'scratch.current("YEAR")'
        if name == "days":
            return B("sensing_dayssince2000"), "scratch.days_since_2000()"
        if name == "username":
            return B("sensing_username"), "scratch.username()"
        if name == "touching":
            return B(
                "sensing_touchingobject",
                inputs={
                    "TOUCHINGOBJECTMENU": menu(
                        "sensing_touchingobjectmenu", "TOUCHINGOBJECTMENU", "_mouse_"
                    )
                },
            ), 'self:touching("_mouse_")'
        if name == "touching_color":
            return B(
                "sensing_touchingcolor", inputs={"COLOR": color("#ff0000")}
            ), "self:touching_color(0xFF0000)"
        if name == "color_touching":
            return B(
                "sensing_coloristouchingcolor",
                inputs={"COLOR": color("#ff0000"), "COLOR2": color("#00ff00")},
            ), "self:color_touching_color(0xFF0000, 0x00FF00)"
        if name == "distance":
            return B(
                "sensing_distanceto",
                inputs={
                    "DISTANCETOMENU": menu(
                        "sensing_distancetomenu", "DISTANCETOMENU", "_mouse_"
                    )
                },
            ), 'self:distance_to("_mouse_")'
        if name == "add":
            return B("operator_add", inputs={"NUM1": num(1), "NUM2": num(2)}), "1 + 2"
        if name == "sub":
            return B(
                "operator_subtract", inputs={"NUM1": num(5), "NUM2": num(2)}
            ), "5 - 2"
        if name == "mul":
            return B(
                "operator_multiply", inputs={"NUM1": num(5), "NUM2": num(2)}
            ), "5 * 2"
        if name == "div":
            return B(
                "operator_divide", inputs={"NUM1": num(5), "NUM2": num(2)}
            ), "5 / 2"
        if name == "mod":
            return B("operator_mod", inputs={"NUM1": num(5), "NUM2": num(2)}), "5 % 2"
        if name == "random":
            return B(
                "operator_random", inputs={"FROM": num(1), "TO": num(10)}
            ), "scratch.random(1, 10)"
        if name == "lt":
            return B(
                "operator_lt", inputs={"OPERAND1": num(1), "OPERAND2": num(2)}
            ), "1 < 2"
        if name == "gt":
            return B(
                "operator_gt", inputs={"OPERAND1": num(2), "OPERAND2": num(1)}
            ), "2 > 1"
        if name == "eq":
            return B(
                "operator_equals", inputs={"OPERAND1": num(1), "OPERAND2": num(1)}
            ), "1 == 1"
        if name == "eq_string":
            return B(
                "operator_equals", inputs={"OPERAND1": text("a"), "OPERAND2": text("b")}
            ), 'scratch.eq("a", "b")'
        if name == "lt_var":
            return B(
                "operator_lt",
                inputs={"OPERAND1": var("score", "l1"), "OPERAND2": num(1)},
            ), "scratch.lt(self.vars.score, 1)"
        if name == "and":
            return B(
                "operator_and",
                inputs={
                    "OPERAND1": B(
                        "operator_gt",
                        inputs={"OPERAND1": B("motion_xposition"), "OPERAND2": num(0)},
                    ),
                    "OPERAND2": var("score", "l1"),
                },
            ), "self.x > 0 and scratch.bool(self.vars.score)"
        if name == "or":
            return B(
                "operator_or",
                inputs={
                    "OPERAND1": B("sensing_mousedown"),
                    "OPERAND2": B(
                        "sensing_keypressed",
                        inputs={
                            "KEY_OPTION": menu(
                                "sensing_keyoptions", "KEY_OPTION", "space"
                            )
                        },
                    ),
                },
            ), 'scratch.mouse_down() or scratch.key_pressed("space")'
        if name == "not":
            return B(
                "operator_not", inputs={"OPERAND": var("score", "l1")}
            ), "not scratch.bool(self.vars.score)"
        if name == "join":
            return B(
                "operator_join", inputs={"STRING1": text("a"), "STRING2": text("b")}
            ), '"a" .. "b"'
        if name == "letter":
            return B(
                "operator_letter_of", inputs={"LETTER": num(1), "STRING": text("abc")}
            ), 'scratch.letter_of(1, "abc")'
        if name == "length":
            return B(
                "operator_length", inputs={"STRING": text("abc")}
            ), 'scratch.length("abc")'
        if name == "contains":
            return B(
                "operator_contains",
                inputs={"STRING1": text("abc"), "STRING2": text("b")},
            ), 'scratch.contains("abc", "b")'
        if name == "round":
            return B("operator_round", inputs={"NUM": num(1.5)}), "scratch.round(1.5)"
        if name == "mathop":
            return B(
                "operator_mathop",
                fields={"OPERATOR": ["abs", None]},
                inputs={"NUM": num(-5)},
            ), 'scratch.mathop("abs", -5)'
        if name == "list_contents":
            return B(
                "data_listcontents", fields={"LIST": ["items", "ll1"]}
            ), 'table.concat(self.lists.items, " ")'
        if name == "list_item":
            return B(
                "data_itemoflist",
                fields={"LIST": ["items", "ll1"]},
                inputs={"INDEX": num(1)},
            ), "self.lists.items[1]"
        if name == "list_index":
            return B(
                "data_itemnumoflist",
                fields={"LIST": ["items", "ll1"]},
                inputs={"ITEM": text("a")},
            ), 'scratch.list_index_of(self.lists.items, "a")'
        if name == "list_length":
            return B(
                "data_lengthoflist", fields={"LIST": ["items", "ll1"]}
            ), "#self.lists.items"
        if name == "list_contains":
            return B(
                "data_listcontainsitem",
                fields={"LIST": ["items", "ll1"]},
                inputs={"ITEM": text("a")},
            ), 'scratch.list_contains(self.lists.items, "a")'
        raise AssertionError(name)

    def test_all_reporters(self) -> None:
        project = ProjectBuilder("reporters")
        sprite = project.sprite("Cat")
        sprite.variable("score", 0, "l1")
        sprite.list_var("items", ["a"], "ll1")
        names = [
            "x",
            "y",
            "direction",
            "size",
            "volume",
            "costume_number",
            "costume_name",
            "backdrop_number",
            "backdrop_name",
            "answer",
            "key",
            "mouse_down",
            "mouse_x",
            "mouse_y",
            "loudness",
            "timer",
            "of",
            "current",
            "days",
            "username",
            "touching",
            "touching_color",
            "color_touching",
            "distance",
            "add",
            "sub",
            "mul",
            "div",
            "mod",
            "random",
            "lt",
            "gt",
            "eq",
            "eq_string",
            "lt_var",
            "and",
            "or",
            "not",
            "join",
            "letter",
            "length",
            "contains",
            "round",
            "mathop",
            "list_contents",
            "list_item",
            "list_index",
            "list_length",
            "list_contains",
        ]
        body = []
        for name in names:
            reporter, _ = self.reporter_block(name)
            body.append(
                B(
                    "data_setvariableto",
                    inputs={"VALUE": reporter},
                    fields={"VARIABLE": ["score", "l1"]},
                )
            )
        sprite.script("event_whenflagclicked", body=body)
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for name in names:
            _, expected = self.reporter_block(name)
            with self.subTest(name=name, expected=expected):
                self.assertIn(expected, lua)
        self.run_stub(out)

    # -- control flow -------------------------------------------------------

    def test_nested_if_else(self) -> None:
        project = ProjectBuilder("if")
        sprite = project.sprite("Cat")
        sprite.variable("score", 0, "l1")
        inner = B(
            "control_if_else",
            inputs={
                "CONDITION": B(
                    "operator_lt",
                    inputs={"OPERAND1": B("motion_xposition"), "OPERAND2": num(0)},
                )
            },
            body=[B("looks_say", inputs={"MESSAGE": text("neg")})],
            orelse=[B("looks_say", inputs={"MESSAGE": text("zero")})],
        )
        outer = B(
            "control_if_else",
            inputs={
                "CONDITION": B(
                    "operator_gt",
                    inputs={"OPERAND1": B("motion_xposition"), "OPERAND2": num(0)},
                )
            },
            body=[B("looks_say", inputs={"MESSAGE": text("pos")})],
            orelse=[inner],
        )
        sprite.script("event_whenflagclicked", body=[outer])
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("if self.x > 0 then", lua)
        self.assertIn("elseif self.x < 0 then", lua)
        self.assertIn("else", lua)
        calls, _ = self.run_stub(out)
        self.assertIn('Cat:say("zero")', calls)
        self.assertNotIn('Cat:say("pos")', calls)

        project2 = ProjectBuilder("missing")
        sprite2 = project2.sprite("Cat")
        sprite2.script(
            "event_whenflagclicked",
            body=[B("control_if", body=[B("looks_nextcostume")])],
        )
        out2, _, _ = self.decompile_project(project2, opt=0)
        self.assertIn("if false then", self.text(out2))

    def test_loops(self) -> None:
        project = ProjectBuilder("loops")
        sprite = project.sprite("Cat")
        sprite.variable("i", 0, "l1")
        sprite.list_var("items", ["a", "b", "c"], "ll1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "control_repeat",
                    inputs={"TIMES": num(3)},
                    body=[B("looks_nextcostume")],
                ),
                B(
                    "control_repeat_until",
                    inputs={
                        "CONDITION": B(
                            "operator_gt",
                            inputs={
                                "OPERAND1": B("motion_xposition"),
                                "OPERAND2": num(10),
                            },
                        )
                    },
                    body=[B("motion_changexby", inputs={"DX": num(4)})],
                ),
                B(
                    "control_while",
                    inputs={
                        "CONDITION": B(
                            "operator_lt",
                            inputs={
                                "OPERAND1": B("motion_xposition"),
                                "OPERAND2": num(20),
                            },
                        )
                    },
                    body=[B("motion_changexby", inputs={"DX": num(50)})],
                ),
                B(
                    "control_wait_until",
                    inputs={
                        "CONDITION": B(
                            "operator_gt",
                            inputs={
                                "OPERAND1": B("sensing_timer"),
                                "OPERAND2": num(-1),
                            },
                        )
                    },
                ),
                B(
                    "control_for_each",
                    fields={"VARIABLE": ["i", "l1"]},
                    inputs={"VALUE": menu("data_listcontents", "LIST", "items")},
                    body=[B("looks_nextcostume")],
                ),
                B(
                    "control_for_each",
                    fields={"VARIABLE": ["i", "l1"]},
                    inputs={"VALUE": num(3)},
                    body=[B("looks_nextcostume")],
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            "for _ = 1, 3 do",
            "while not (self.x > 10) do",
            "while self.x < 20 do",
            "while not (scratch.timer() > -1) do",
            "for i = 1, #self.lists.items do",
            "self.vars.i = self.lists.items[i]",
            "for i = 1, 3 do",
            "self.vars.i = i",
            "while not (scratch.timer() > -1) do",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        calls, state = self.run_stub(out, yield_budget=50)
        self.assertEqual(calls.count("Cat:next_costume()"), 9)
        self.assertEqual(state["Cat..x"], "62")
        self.assertEqual(state["Cat.i"], "3")

        forever = ProjectBuilder("forever")
        sprite2 = forever.sprite("Cat")
        sprite2.script(
            "event_whenflagclicked",
            body=[B("control_forever", body=[B("looks_nextcostume")])],
        )
        out2, _, _ = self.decompile_project(forever, opt=0)
        self.assertIn("while true do", self.text(out2))
        calls2, _ = self.run_stub(out2, yield_budget=5)
        self.assertEqual(calls2.count("Cat:next_costume()"), 5)

    # -- custom blocks ------------------------------------------------------

    def test_custom_block(self) -> None:
        project = ProjectBuilder("procedures")
        sprite = project.sprite("Cat")
        sprite.variable("calls", 0, "l1")
        procedure = sprite.procedure(
            "count %s %b",
            [("n", "number", ""), ("flag", "boolean", "false")],
            warp=True,
            body=[
                B(
                    "control_if_else",
                    inputs={
                        "CONDITION": B(
                            "operator_and",
                            inputs={
                                "OPERAND1": B(
                                    "operator_gt",
                                    inputs={
                                        "OPERAND1": B(
                                            "argument_reporter_string_number",
                                            fields={"VALUE": ["n", None]},
                                        ),
                                        "OPERAND2": num(0),
                                    },
                                ),
                                "OPERAND2": B(
                                    "argument_reporter_boolean",
                                    fields={"VALUE": ["flag", None]},
                                ),
                            },
                        )
                    },
                    body=[
                        B(
                            "procedures_call",
                            inputs={
                                "arg1": B(
                                    "operator_subtract",
                                    inputs={
                                        "NUM1": B(
                                            "argument_reporter_string_number",
                                            fields={"VALUE": ["n", None]},
                                        ),
                                        "NUM2": num(1),
                                    },
                                ),
                                "arg2": B(
                                    "argument_reporter_boolean",
                                    fields={"VALUE": ["flag", None]},
                                ),
                            },
                            mutation={
                                "proccode": "count %s %b",
                                "argumentids": ["arg1", "arg2"],
                                "warp": True,
                            },
                        )
                    ],
                )
            ],
        )
        self.assertIsNotNone(procedure)
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "procedures_call",
                    inputs={
                        "arg1": num(3),
                        "arg2": B(
                            "operator_gt",
                            inputs={"OPERAND1": num(1), "OPERAND2": num(0)},
                        ),
                    },
                    mutation={
                        "proccode": "count %s %b",
                        "argumentids": ["arg1", "arg2"],
                        "warp": True,
                    },
                )
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            "count = {",
            'proccode = "count %s %b"',
            '{ name = "n", type = "number", default = "" }',
            '{ name = "flag", type = "boolean", default = "false" }',
            "warp = true,",
            "body = function(self, n, flag)",
            "self:count(scratch.sub(n, 1), flag)",
            "self:count(3, 1 > 0)",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        calls, _ = self.run_stub(out, yield_budget=100)
        self.assertIn("Cat:count(3, true)", calls)
        self.assertIn("Cat:count(0, true)", calls)

    def test_procedure_keys_and_defaults(self) -> None:
        project = ProjectBuilder("keys")
        sprite = project.sprite("Cat")
        sprite.procedure(
            "if %s then",
            [("my value", "number", ""), ("end", "number", "5")],
            body=[
                B(
                    "procedures_call",
                    inputs={},
                    mutation={
                        "proccode": "if %s then",
                        "argumentids": ["arg1", "arg2"],
                        "warp": False,
                    },
                )
            ],
        )
        sprite.procedure("if %s then", [], body=[])
        out, _, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("if_then = {", lua)
        self.assertIn("if_then_2 = {", lua)
        self.assertIn("body = function(self, my_value, end_)", lua)
        self.assertIn('self:if_then("", "5")', lua)
        self.assertIn("duplicate custom block", stderr)

    # -- clones and broadcasts ---------------------------------------------

    def test_clones_and_broadcasts(self) -> None:
        project = ProjectBuilder("events")
        stage = project.stage
        stage.broadcast("start", "bc1")
        stage.broadcast("other", "bc2")
        sprite = project.sprite("Cat")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "control_create_clone_of",
                    inputs={
                        "CLONE_OPTION": menu(
                            "control_create_clone_of_menu", "CLONE_OPTION", "_myself_"
                        )
                    },
                ),
                B(
                    "event_broadcast",
                    inputs={"BROADCAST_INPUT": broadcast("start", "bc1")},
                ),
            ],
        )
        sprite.script(
            "event_whenbroadcastreceived",
            fields={"BROADCAST_OPTION": ["start", "bc1"]},
            body=[
                B(
                    "event_broadcast",
                    inputs={"BROADCAST_INPUT": broadcast("other", "bc2")},
                )
            ],
        )
        sprite.script(
            "event_whenbroadcastreceived",
            fields={"BROADCAST_OPTION": ["other", "bc2"]},
            body=[B("looks_nextcostume")],
        )
        sprite.script(
            "control_start_as_clone",
            body=[B("looks_nextcostume")],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            'broadcasts = { "start", "other" }',
            'scratch.when_broadcast("start", function(self)',
            'scratch.broadcast("start")',
            'scratch.broadcast_and_wait("other")'
            if False
            else 'scratch.broadcast("other")',
            "scratch.when_cloned(function(self)",
            'self:create_clone("_myself_")',
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        calls, _ = self.run_stub(out)
        self.assertIn('when_green_flag("Cat")', calls)
        self.assertIn('Cat:create_clone("_myself_")', calls)
        self.assertIn('when_cloned("Cat")', calls)
        self.assertIn('when_broadcast("Cat", "start")', calls)
        self.assertIn('when_broadcast("Cat", "other")', calls)

    def test_global_vs_local_names(self) -> None:
        project = ProjectBuilder("scope")
        stage = project.stage
        stage.variable("score", 1, "g1")
        stage.list_var("items", ["g"], "gl1")
        sprite = project.sprite("Cat")
        sprite.variable("score", 2, "l1")
        sprite.list_var("items", ["l"], "ll1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(10)},
                    fields={"VARIABLE": ["score", "g1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(20)},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_addtolist",
                    inputs={"ITEM": text("global")},
                    fields={"LIST": ["items", "gl1"]},
                ),
                B(
                    "data_addtolist",
                    inputs={"ITEM": text("local")},
                    fields={"LIST": ["items", "ll1"]},
                ),
            ],
        )
        stage.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(30)},
                    fields={"VARIABLE": ["score", "g1"]},
                )
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("scratch.stage.vars.score = 10", lua)
        self.assertIn("self.vars.score = 20", lua)
        self.assertIn('table.insert(scratch.stage.lists.items, "global")', lua)
        self.assertIn('table.insert(self.lists.items, "local")', lua)
        self.assertIn("stage.vars.score = 30", lua)
        _, state = self.run_stub(out)
        self.assertEqual(state["Stage.score"], "10")
        self.assertEqual(state["Cat.score"], "20")
        self.assertEqual(state["Stage.items"], '["g","global"]')
        self.assertEqual(state["Cat.items"], '["l","local"]')

    # -- lists --------------------------------------------------------------

    def test_list_operations(self) -> None:
        project = ProjectBuilder("lists")
        sprite = project.sprite("Cat")
        sprite.list_var("items", ["a", "b", "c"], "ll1")
        sprite.variable("out", "", "l1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_addtolist",
                    inputs={"ITEM": text("d")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_deleteoflist",
                    inputs={"INDEX": text("last")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_insertatlist",
                    inputs={"INDEX": num(1), "ITEM": text("z")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_replaceitemoflist",
                    inputs={"INDEX": num(2), "ITEM": text("q")},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_deleteoflist",
                    inputs={"INDEX": num(1)},
                    fields={"LIST": ["items", "ll1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "data_lengthoflist", fields={"LIST": ["items", "ll1"]}
                        )
                    },
                    fields={"VARIABLE": ["out", "l1"]},
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            'table.insert(self.lists.items, "d")',
            "table.remove(self.lists.items)",
            'scratch.list_insert(self.lists.items, 1, "z")',
            'scratch.list_set(self.lists.items, 2, "q")',
            "scratch.list_remove(self.lists.items, 1)",
            "self.vars.out = #self.lists.items",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        _, state = self.run_stub(out)
        self.assertEqual(state["Cat.items"], '["q","b","c"]')
        self.assertEqual(state["Cat.out"], "3")

        project2 = ProjectBuilder("deleteall")
        sprite2 = project2.sprite("Cat")
        sprite2.list_var("items", [1, 2], "ll1")
        sprite2.script(
            "event_whenflagclicked",
            body=[B("data_deletealloflist", fields={"LIST": ["items", "ll1"]})],
        )
        out2, _, _ = self.decompile_project(project2, opt=0)
        self.assertIn("self.lists.items = {}", self.text(out2))
        _, state2 = self.run_stub(out2)
        self.assertEqual(state2["Cat.items"], "[]")

    # -- unknown opcodes ----------------------------------------------------

    def test_unknown_opcodes(self) -> None:
        project = ProjectBuilder("unknown")
        sprite = project.sprite("Cat")
        sprite.variable("out", 0, "l1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B("fake_extension_do", inputs={"ARG": num(1)}),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": B("fake_extension_value")},
                    fields={"VARIABLE": ["out", "l1"]},
                ),
            ],
        )
        out, summary, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn('scratch.unsupported("fake_extension_do")', lua)
        self.assertIn('scratch.unsupported("fake_extension_value")', lua)
        self.assertIn("unknown opcode 'fake_extension_do'", stderr)
        self.assertTrue(
            any("unknown opcode" in warning for warning in summary["warnings"])
        )
        calls, _ = self.run_stub(out)
        self.assertIn('scratch.unsupported("fake_extension_do")', calls)

    def test_orphan_and_unknown_hat(self) -> None:
        project = ProjectBuilder("orphans")
        sprite = project.sprite("Cat")
        sprite.scripts.append(
            B("motion_movesteps", inputs={"STEPS": num(1)}, top_level=True, y=0)
        )
        sprite.scripts.append(B("event_whentouchingobject", top_level=True, y=100))
        out, _, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertNotIn("self:move(1)", lua)
        self.assertIn("dropping orphan top-level stack", stderr)
        self.assertIn("unsupported hat", stderr)
        self.assertIn("scripts = {},", lua)

    # -- input forms --------------------------------------------------------

    def test_input_forms(self) -> None:
        project = ProjectBuilder("inputs")
        sprite = project.sprite("Cat")
        sprite.variable("score", 0, "l1")
        sprite.list_var("items", [1], "ll1")
        shadow = B("math_number", fields={"NUM": ["7", None]}, shadow=True)
        text_shadow = B("text", fields={"TEXT": ["raw", None]}, shadow=True)
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(3)},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": text("s")},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": color("#ff0000")},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": var("score", "l1")},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": list_ref("items", "ll1")},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": Obscured(
                            B("operator_add", inputs={"NUM1": num(1), "NUM2": num(2)}),
                            Menu("math_number", {"NUM": ["0", None]}),
                        )
                    },
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": Shadow(shadow)},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": Shadow(text_shadow)},
                    fields={"VARIABLE": ["score", "l1"]},
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            "self.vars.score = 3",
            'self.vars.score = "s"',
            "self.vars.score = 0xFF0000",
            "self.vars.score = self.vars.score",
            'self.vars.score = table.concat(self.lists.items, " ")',
            "self.vars.score = 1 + 2",
            "self.vars.score = 7",
            'self.vars.score = "raw"',
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)

    def test_inline_primitive_reporters(self) -> None:
        project = ProjectBuilder("inline")
        project.stage.variable("stage value", 4, "gv")
        sprite = project.sprite("Cat")
        sprite.variable("local value", 2, "lv")
        sprite.variable("result", 0, "rv")
        sprite.variable("i", 0, "iv")
        sprite.list_var("items", [10, 20], "ll")
        inline_stage = Raw([3, [12, "stage value", "gv"], [4, ""]])
        inline_local = Raw([3, [12, "local value", "lv"], [7, ""]])
        inline_list = Raw([3, [13, "items", "ll"], [10, ""]])
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_multiply",
                            inputs={"NUM1": inline_stage, "NUM2": num(2)},
                        )
                    },
                    fields={"VARIABLE": ["result", "rv"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "data_itemoflist",
                            fields={"LIST": ["items", "ll"]},
                            inputs={"INDEX": inline_local},
                        )
                    },
                    fields={"VARIABLE": ["result", "rv"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_length",
                            inputs={"STRING": inline_list},
                        )
                    },
                    fields={"VARIABLE": ["result", "rv"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_add",
                            inputs={"NUM1": num(""), "NUM2": num("")},
                        )
                    },
                    fields={"VARIABLE": ["result", "rv"]},
                ),
                B(
                    "control_for_each",
                    fields={"VARIABLE": ["i", "iv"]},
                    inputs={"VALUE": inline_list},
                    body=[],
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            'scratch.mul(scratch.stage.vars["stage value"], 2)',
            'scratch.list_item(self.lists.items, self.vars["local value"])',
            'scratch.length(table.concat(self.lists.items, " "))',
            "self.vars.result = 0 + 0",
            "for i = 1, #self.lists.items do",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        for empty_operand in [
            'scratch.mul("",',
            'scratch.add("",',
            'scratch.sub("",',
            'scratch.div("",',
            'scratch.list_item(self.lists.items, "")',
        ]:
            with self.subTest(empty_operand=empty_operand):
                self.assertNotIn(empty_operand, lua)

    # -- strings and numbers ------------------------------------------------

    def test_strings_and_numbers(self) -> None:
        project = ProjectBuilder("strings")
        sprite = project.sprite("Cat")
        sprite.variable("value", "", "l1")
        tricky = 'quote " backslash \\ newline \n tab \t control \x01 unicode héllo'
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={"VALUE": text(tricky)},
                    fields={"VARIABLE": ["value", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(5)},
                    fields={"VARIABLE": ["value", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(5.5)},
                    fields={"VARIABLE": ["value", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(5.0)},
                    fields={"VARIABLE": ["value", "l1"]},
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            '\\"',
            "\\\\",
            "\\n",
            "\\t",
            "\\001",
            "\\195\\169",
            "self.vars.value = 5",
            "self.vars.value = 5.5",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)
        self.assertNotIn("5.0", lua)

    # -- CLI and optimisation ----------------------------------------------

    def test_cli_and_opt(self) -> None:
        project = ProjectBuilder("cli")
        sprite = project.sprite("Cat")
        sprite.variable("value", 0, "l1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_add", inputs={"NUM1": num(1), "NUM2": num(2)}
                        )
                    },
                    fields={"VARIABLE": ["value", "l1"]},
                )
            ],
        )
        sb3 = project.save(self.tmp / "cli.sb3")
        out = self.tmp / "cli-out"
        result = subprocess.run(
            [
                sys.executable,
                "-m",
                "s2l.sb3_to_lua",
                str(sb3),
                "-o",
                str(out),
                "--fps",
                "60",
                "-O0",
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        lua = self.text(out)
        self.assertIn("fps = 60", lua)
        self.assertIn("self.vars.value = 1 + 2", lua)
        self.assert_lua_syntax(out)

        project2 = ProjectBuilder("fold")
        sprite2 = project2.sprite("Cat")
        sprite2.variable("value", 0, "l1")
        sprite2.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_add", inputs={"NUM1": num(1), "NUM2": num(2)}
                        )
                    },
                    fields={"VARIABLE": ["value", "l1"]},
                )
            ],
        )
        out2, _, _ = self.decompile_project(project2, opt=3)
        self.assertIn("self.vars.value = 3", self.text(out2))

        vector = ProjectBuilder("vector")
        vector_sprite = vector.sprite("Cat")
        vector_sprite.variable("n", 0, "l1")
        vector_sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "control_repeat",
                    inputs={"TIMES": num(2)},
                    body=[
                        B(
                            "data_changevariableby",
                            inputs={"VALUE": num(1)},
                            fields={"VARIABLE": ["n", "l1"]},
                        )
                    ],
                )
            ],
        )
        sb3_vector = vector.save(self.tmp / "vector.sb3")
        out_plain = self.tmp / "vector-plain"
        out_vector = self.tmp / "vector-flag"
        for target, extra in ((out_plain, []), (out_vector, ["--vectorize"])):
            result = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "s2l.sb3_to_lua",
                    str(sb3_vector),
                    "-o",
                    str(target),
                    *extra,
                ],
                cwd=REPO,
                capture_output=True,
                text=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("scratch.yield()", self.text(out_plain))
        self.assertNotIn("scratch.yield()", self.text(out_vector))

    # -- warnings and odd projects -----------------------------------------

    def test_multiple_hats_and_empty_substacks(self) -> None:
        project = ProjectBuilder("hats")
        sprite = project.sprite("Cat")
        sprite.script("event_whenflagclicked", body=[])
        sprite.script("event_whenflagclicked", body=[B("looks_nextcostume")])
        sprite.script(
            "event_whenflagclicked",
            body=[B("control_repeat", inputs={"TIMES": num(2)})],
        )
        sprite.script(
            "event_whenflagclicked",
            body=[B("control_if", inputs={"CONDITION": B("sensing_alwaysfalse")})],
        )
        out, _, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertEqual(lua.count("scratch.when_green_flag(function(self)"), 4)
        self.assertIn("for _ = 1, 2 do", lua)
        self.assertIn("scratch.yield()", lua)
        self.assertIn(
            'if scratch.bool(scratch.unsupported("sensing_alwaysfalse")) then', lua
        )

    def test_malformed_asset_reference(self) -> None:
        project = ProjectBuilder("missing")
        sprite = project.sprite("Cat")
        sprite.costumes.append(
            {
                "name": "missing",
                "bitmapResolution": 1,
                "dataFormat": "svg",
                "assetId": "none",
                "md5ext": "none.svg",
                "rotationCenterX": 0,
                "rotationCenterY": 0,
            }
        )
        out, summary, stderr = self.decompile_project(project)
        self.assertIn("missing asset", stderr)
        self.assertIn('asset = "Cat/none.svg"', self.text(out))
        self.assertEqual(summary["assets"], [])

    def test_all_hats(self) -> None:
        project = ProjectBuilder("hats-all")
        stage = project.stage
        sprite = project.sprite("Cat")
        sprite.script("event_whenflagclicked", body=[])
        sprite.script(
            "event_whenkeypressed",
            fields={"KEY_OPTION": ["space", None]},
            body=[],
        )
        sprite.script("event_whenthisspriteclicked", body=[])
        sprite.script("event_whenstageclicked", body=[])
        sprite.script(
            "event_whenbroadcastreceived",
            fields={"BROADCAST_OPTION": ["msg", "bc1"]},
            body=[],
        )
        sprite.script(
            "event_whenbackdropswitchesto",
            fields={"BACKDROP": ["backdrop1", None]},
            body=[],
        )
        sprite.script(
            "event_whengreaterthan",
            fields={"WHENGREATERTHANMENU": ["TIMER", None]},
            inputs={"VALUE": num(5)},
            body=[],
        )
        sprite.script("control_start_as_clone", body=[])
        stage.script("event_whenstageclicked", body=[])
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            'scratch.when_key_pressed("space", function(self)',
            "scratch.when_this_sprite_clicked(function(self)",
            "scratch.when_stage_clicked(function(self)",
            "scratch.when_stage_clicked(function(stage)",
            'scratch.when_broadcast("msg", function(self)',
            'scratch.when_backdrop_switches_to("backdrop1", function(self)',
            'scratch.when_greater_than("timer", 5, function(self)',
            "scratch.when_cloned(function(self)",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)

    def test_control_stop_variants(self) -> None:
        project = ProjectBuilder("stops")
        sprite = project.sprite("Cat")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B("control_stop", fields={"STOP_OPTION": ["all", None]}),
                B("control_stop", fields={"STOP_OPTION": ["this script", None]}),
                B(
                    "control_stop",
                    fields={"STOP_OPTION": ["other scripts in sprite", None]},
                ),
                B(
                    "control_stop",
                    fields={"STOP_OPTION": ["other scripts in stage", None]},
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("scratch.stop_all()", lua)
        self.assertIn("scratch.stop_this_script()", lua)
        self.assertEqual(lua.count("scratch.stop_other_scripts()"), 2)

    def test_shadow_only_obscured_input(self) -> None:
        project = ProjectBuilder("obscured")
        sprite = project.sprite("Cat")
        sprite.variable("score", 0, "l1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": Obscured(
                            None, Menu("math_number", {"NUM": ["9", None]})
                        )
                    },
                    fields={"VARIABLE": ["score", "l1"]},
                )
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        self.assertIn("self.vars.score = 9", self.text(out))

    def test_broadcast_menu_shadow(self) -> None:
        project = ProjectBuilder("broadcast-menu")
        project.stage.broadcast("msg", "bc9")
        sprite = project.sprite("Cat")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "event_broadcast",
                    inputs={
                        "BROADCAST_INPUT": Menu(
                            "event_broadcast_menu",
                            {"BROADCAST_OPTION": ["msg", "bc9"]},
                        )
                    },
                )
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn('broadcasts = { "msg" }', lua)
        self.assertIn('scratch.broadcast("msg")', lua)

    def test_typed_helper_operators(self) -> None:
        project = ProjectBuilder("helpers")
        sprite = project.sprite("Cat")
        sprite.variable("x", "", "l1")
        sprite.variable("y", "", "l2")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_join",
                            inputs={
                                "STRING1": var("x", "l1"),
                                "STRING2": text("a"),
                            },
                        )
                    },
                    fields={"VARIABLE": ["x", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_add",
                            inputs={
                                "NUM1": var("x", "l1"),
                                "NUM2": text(""),
                            },
                        )
                    },
                    fields={"VARIABLE": ["x", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_divide",
                            inputs={"NUM1": num(1), "NUM2": text("")},
                        )
                    },
                    fields={"VARIABLE": ["x", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_lt",
                            inputs={
                                "OPERAND1": var("x", "l1"),
                                "OPERAND2": var("y", "l2"),
                            },
                        )
                    },
                    fields={"VARIABLE": ["x", "l1"]},
                ),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        for expected in [
            'scratch.join(self.vars.x, "a")',
            "scratch.add(self.vars.x, 0)",
            "1 / 0",
            "scratch.lt(self.vars.x, self.vars.y)",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, lua)

    def test_o3_loop_yield_rules(self) -> None:
        pure = ProjectBuilder("pure")
        sprite = pure.sprite("Cat")
        sprite.variable("n", 0, "l1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "control_repeat",
                    inputs={"TIMES": num(3)},
                    body=[
                        B(
                            "data_changevariableby",
                            inputs={"VALUE": num(1)},
                            fields={"VARIABLE": ["n", "l1"]},
                        )
                    ],
                )
            ],
        )
        out3, _, _ = self.decompile_project(pure, opt=3)
        self.assertIn("scratch.yield()", self.text(out3))
        out2, _, _ = self.decompile_project(pure, opt=2)
        self.assertIn("scratch.yield()", self.text(out2))
        out_vec, _, _ = self.decompile_project(pure, opt=3, vectorize=True)
        self.assertNotIn("scratch.yield()", self.text(out_vec))

        impure = ProjectBuilder("impure")
        sprite2 = impure.sprite("Cat")
        sprite2.script(
            "event_whenflagclicked",
            body=[
                B(
                    "control_repeat",
                    inputs={"TIMES": num(3)},
                    body=[B("looks_nextcostume")],
                )
            ],
        )
        out, _, _ = self.decompile_project(impure, opt=3)
        self.assertIn("scratch.yield()", self.text(out))
        out_vec, _, _ = self.decompile_project(impure, opt=3, vectorize=True)
        self.assertIn("scratch.yield()", self.text(out_vec))

    def test_dead_code_after_terminators(self) -> None:
        project = ProjectBuilder("dce")
        sprite = project.sprite("Cat")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B("looks_say", inputs={"MESSAGE": text("all before")}),
                B("control_stop", fields={"STOP_OPTION": ["all", None]}),
                B("looks_say", inputs={"MESSAGE": text("all after")}),
            ],
        )
        sprite.script(
            "event_whenflagclicked",
            body=[
                B("looks_say", inputs={"MESSAGE": text("this before")}),
                B("control_stop", fields={"STOP_OPTION": ["this script", None]}),
                B("looks_say", inputs={"MESSAGE": text("this after")}),
            ],
        )
        sprite.script(
            "event_whenflagclicked",
            body=[
                B("looks_say", inputs={"MESSAGE": text("other before")}),
                B(
                    "control_stop",
                    fields={"STOP_OPTION": ["other scripts in sprite", None]},
                ),
                B("looks_say", inputs={"MESSAGE": text("other after")}),
            ],
        )
        out, _, _ = self.decompile_project(project, opt=1)
        lua_o1 = self.text(out)
        self.assertIn('self:say("all after")', lua_o1)
        self.assertIn('self:say("this after")', lua_o1)

        out2, summary2, _ = self.decompile_project(project, opt=2, stats=True)
        lua = self.text(out2)
        self.assertIn("scratch.stop_all()", lua)
        self.assertIn("scratch.stop_this_script()", lua)
        self.assertIn("scratch.stop_other_scripts()", lua)
        self.assertNotIn('self:say("all after")', lua)
        self.assertNotIn('self:say("this after")', lua)
        self.assertIn('self:say("other after")', lua)
        self.assertEqual(summary2["stats"]["dead_statements_removed"], 2)

    def test_constant_branches_and_zero_loops(self) -> None:
        project = ProjectBuilder("fold")
        sprite = project.sprite("Cat")
        sprite.variable("n", 0, "l1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "control_if_else",
                    inputs={
                        "CONDITION": B(
                            "operator_equals",
                            inputs={"OPERAND1": num(1), "OPERAND2": num(1)},
                        )
                    },
                    body=[B("looks_say", inputs={"MESSAGE": text("taken")})],
                    orelse=[B("looks_say", inputs={"MESSAGE": text("not taken")})],
                ),
                B(
                    "control_if_else",
                    inputs={
                        "CONDITION": B(
                            "operator_equals",
                            inputs={"OPERAND1": num(1), "OPERAND2": num(2)},
                        )
                    },
                    body=[B("looks_say", inputs={"MESSAGE": text("no")})],
                    orelse=[B("looks_say", inputs={"MESSAGE": text("else")})],
                ),
                B(
                    "control_if",
                    inputs={"CONDITION": var("n", "l1")},
                    body=[B("looks_say", inputs={"MESSAGE": text("dynamic")})],
                ),
                B(
                    "control_repeat",
                    inputs={"TIMES": num(0)},
                    body=[B("looks_say", inputs={"MESSAGE": text("never repeat")})],
                ),
                B(
                    "control_while",
                    inputs={
                        "CONDITION": B(
                            "operator_equals",
                            inputs={"OPERAND1": num(1), "OPERAND2": num(2)},
                        )
                    },
                    body=[B("looks_say", inputs={"MESSAGE": text("never while")})],
                ),
                B(
                    "control_repeat",
                    inputs={"TIMES": var("n", "l1")},
                    body=[B("looks_say", inputs={"MESSAGE": text("dynamic repeat")})],
                ),
            ],
        )
        out, summary, _ = self.decompile_project(project, opt=2, stats=True)
        lua = self.text(out)
        self.assertIn('self:say("taken")', lua)
        self.assertIn('self:say("else")', lua)
        self.assertIn("if scratch.bool(self.vars.n) then", lua)
        self.assertIn("for _ = 1, scratch.round(self.vars.n) do", lua)
        for removed in [
            'self:say("not taken")',
            'self:say("no")',
            'self:say("never repeat")',
            'self:say("never while")',
        ]:
            with self.subTest(removed=removed):
                self.assertNotIn(removed, lua)
        stats = summary["stats"]
        self.assertEqual(stats["branches_folded"], 2)
        self.assertEqual(stats["loops_removed"], 2)
        self.assertGreaterEqual(stats["constants_folded"], 3)
        self.assertGreater(stats["dead_statements_removed"], 0)

    def test_optimization_stats(self) -> None:
        project = ProjectBuilder("stats")
        sprite = project.sprite("Cat")
        sprite.variable("n", 0, "l1")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "operator_add",
                            inputs={"NUM1": num(1), "NUM2": num(2)},
                        )
                    },
                    fields={"VARIABLE": ["n", "l1"]},
                ),
                B(
                    "control_repeat",
                    inputs={"TIMES": num(2)},
                    body=[
                        B(
                            "data_changevariableby",
                            inputs={"VALUE": num(1)},
                            fields={"VARIABLE": ["n", "l1"]},
                        )
                    ],
                ),
            ],
        )
        out, summary, _ = self.decompile_project(project, opt=3, stats=True)
        keys = {
            "statements_before",
            "statements_after",
            "constants_folded",
            "dead_statements_removed",
            "branches_folded",
            "loops_vectorized",
        }
        self.assertTrue(keys <= set(summary["stats"]))
        self.assertLessEqual(
            summary["stats"]["statements_after"],
            summary["stats"]["statements_before"],
        )
        self.assertEqual(summary["stats"]["loops_vectorized"], 0)

        _, plain_summary, _ = self.decompile_project(project, opt=3)
        self.assertNotIn("stats", plain_summary)

        sb3 = project.save(self.tmp / "stats.sb3")
        vector_out = self.tmp / "vector-stats"
        vector = decompile(sb3, vector_out, opt=3, vectorize=True, stats=True)
        self.assertGreater(vector["stats"]["loops_vectorized"], 0)

        cli_out = self.tmp / "cli-stats"
        result = subprocess.run(
            [
                sys.executable,
                "-m",
                "s2l.sb3_to_lua",
                str(sb3),
                "-o",
                str(cli_out),
                "--stats",
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("stats: ", result.stdout)
        self.assertIn('"statements_before"', result.stdout)
        self.assertIn('"loops_vectorized"', result.stdout)

        plain_out = self.tmp / "cli-plain"
        plain = subprocess.run(
            [
                sys.executable,
                "-m",
                "s2l.sb3_to_lua",
                str(sb3),
                "-o",
                str(plain_out),
            ],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(plain.returncode, 0, plain.stderr)
        self.assertNotIn("stats: ", plain.stdout)

    def test_generated_readme_and_main(self) -> None:
        project = ProjectBuilder("readme")
        project.sprite("Cat").script("event_whenflagclicked", body=[])
        out, summary, _ = self.decompile_project(project)
        readme = (out / "README.md").read_text(encoding="utf-8")
        self.assertIn("lua main.lua", readme)
        self.assertIn("S2L_FRAMES", readme)
        self.assertIn("Every loop iteration yields once", readme)
        self.assertIn("--vectorize", readme)
        main = (out / "main.lua").read_text(encoding="utf-8")
        for expected in [
            'package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path',
            'local frames = tonumber(os.getenv("S2L_FRAMES") or "")',
            'local trace = os.getenv("S2L_TRACE") == "1"',
            'local ok, input_table = pcall(dofile, base .. "inputs.lua")',
            "opts.inputs = function(frame) return input_table[frame] or {} end",
            "scratch.run(project, opts)",
        ]:
            with self.subTest(expected=expected):
                self.assertIn(expected, main)
        self.assertTrue(Path(summary["readme"]).is_file())

    def test_main_inputs_file(self) -> None:
        project = ProjectBuilder("inputs")
        sprite = project.sprite("Cat")
        sprite.variable("key", 0, "l1")
        sprite.variable("mx", 0, "l2")
        sprite.variable("my", 0, "l3")
        sprite.variable("down", False, "l4")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "sensing_keypressed",
                            inputs={
                                "KEY_OPTION": menu(
                                    "sensing_keyoptions", "KEY_OPTION", "space"
                                )
                            },
                        )
                    },
                    fields={"VARIABLE": ["key", "l1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": B("sensing_mousex")},
                    fields={"VARIABLE": ["mx", "l2"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": B("sensing_mousey")},
                    fields={"VARIABLE": ["my", "l3"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": B("sensing_mousedown")},
                    fields={"VARIABLE": ["down", "l4"]},
                ),
            ],
        )
        out, _, _ = self.decompile_project(project)
        (out / "inputs.lua").write_text(
            'return { [0] = { keys = { "space" }, mouse_x = 10, mouse_y = 20, '
            "mouse_down = true, click = true } }\n",
            encoding="utf-8",
        )
        _, state = self.run_stub(out, frames=1, seed=42)
        self.assertEqual(state["Cat.key"], "true")
        self.assertEqual(state["Cat.mx"], "10")
        self.assertEqual(state["Cat.my"], "20")
        self.assertEqual(state["Cat.down"], "true")

    def test_invalid_arguments_and_archives(self) -> None:
        project = ProjectBuilder("invalid")
        sb3 = project.save(self.tmp / "invalid.sb3")
        with self.assertRaises(ValueError):
            decompile(sb3, self.tmp / "bad-fps", fps=45)
        with self.assertRaises(ValueError):
            decompile(sb3, self.tmp / "bad-opt", opt=5)
        broken = self.tmp / "broken.sb3"
        import zipfile

        with zipfile.ZipFile(broken, "w") as archive:
            archive.writestr("other.txt", "nothing")
        with self.assertRaises(ValueError):
            decompile(broken, self.tmp / "broken-out")

    def test_undefined_procedure_and_parameter(self) -> None:
        project = ProjectBuilder("undefined")
        sprite = project.sprite("Cat")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "procedures_call",
                    inputs={"arg1": text("a")},
                    mutation={
                        "proccode": "missing %s",
                        "argumentids": ["arg1"],
                        "warp": False,
                    },
                )
            ],
        )
        sprite.procedure(
            "bad %s",
            [("n", "number", "")],
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "argument_reporter_string_number",
                            fields={"VALUE": ["nope", None]},
                        )
                    },
                    fields={"VARIABLE": ["x", "l1"]},
                )
            ],
        )
        out, _, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("call to undefined custom block 'missing %s'", stderr)
        self.assertIn("unknown custom block parameter 'nope'", stderr)
        self.assertIn('scratch.unknown_procedure("missing %s", "a")', lua)
        self.assertIn('self.vars.x = ""', lua)

    def test_alias_and_unmapped_opcodes(self) -> None:
        project = ProjectBuilder("aliases")
        sprite = project.sprite("Cat")
        sprite.script(
            "event_whenflagclicked",
            body=[
                B("looks_changesize", inputs={"CHANGE": num(1)}),
                B("looks_setsize", inputs={"SIZE": num(2)}),
                B(
                    "looks_goforwardbackward",
                    fields={"FORWARD_BACKWARD": ["forward", None]},
                    inputs={"NUM": num(3)},
                ),
                B(
                    "sound_changeeffectby",
                    fields={"EFFECT": ["pitch", None]},
                    inputs={"VALUE": num(1)},
                ),
            ],
        )
        out, summary, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("self:change_size(1)", lua)
        self.assertIn("self.size = 2", lua)
        self.assertIn("self:go_forward_backward(3)", lua)
        self.assertIn('scratch.unsupported("sound_changeeffectby")', lua)
        self.assertIn("no canonical mapping", stderr)
        self.assertTrue(summary["warnings"])

    def test_stage_procedure(self) -> None:
        project = ProjectBuilder("stage-proc")
        stage = project.stage
        stage.variable("score", 0, "g1")
        stage.procedure(
            "set %s",
            [("value", "number", "")],
            body=[
                B(
                    "data_setvariableto",
                    inputs={
                        "VALUE": B(
                            "argument_reporter_string_number",
                            fields={"VALUE": ["value", None]},
                        )
                    },
                    fields={"VARIABLE": ["score", "g1"]},
                )
            ],
        )
        stage.script(
            "event_whenflagclicked",
            body=[
                B(
                    "procedures_call",
                    inputs={"arg1": num(7)},
                    mutation={
                        "proccode": "set %s",
                        "argumentids": ["arg1"],
                        "warp": False,
                    },
                )
            ],
        )
        out, _, _ = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("body = function(self, value)", lua)
        self.assertIn("scratch.stage.vars.score = value", lua)
        self.assertIn("stage:set(7)", lua)
        calls, state = self.run_stub(out)
        self.assertEqual(state["Stage.score"], "7")
        self.assertIn("Stage:set(7)", calls)

    def test_duplicate_variable_and_list_names(self) -> None:
        project = ProjectBuilder("duplicates")
        sprite = project.sprite("Cat")
        sprite.variables["v1"] = ["x", 1]
        sprite.variables["v2"] = ["x", 2]
        sprite.lists["l1"] = ["items", ["a"]]
        sprite.lists["l2"] = ["items", ["b"]]
        sprite.script(
            "event_whenflagclicked",
            body=[
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(10)},
                    fields={"VARIABLE": ["x", "v1"]},
                ),
                B(
                    "data_setvariableto",
                    inputs={"VALUE": num(20)},
                    fields={"VARIABLE": ["x", "v2"]},
                ),
                B(
                    "data_addtolist",
                    inputs={"ITEM": text("g")},
                    fields={"LIST": ["items", "l1"]},
                ),
                B(
                    "data_addtolist",
                    inputs={"ITEM": text("h")},
                    fields={"LIST": ["items", "l2"]},
                ),
            ],
        )
        out, summary, stderr = self.decompile_project(project, opt=0)
        lua = self.text(out)
        self.assertIn("x = 1,", lua)
        self.assertIn('["x$2"] = 2', lua)
        self.assertIn('items = { "a" }', lua)
        self.assertIn('["items$2"] = { "b" }', lua)
        self.assertIn("self.vars.x = 10", lua)
        self.assertIn('self.vars["x$2"] = 20', lua)
        self.assertIn('table.insert(self.lists.items, "g")', lua)
        self.assertIn('table.insert(self.lists["items$2"], "h")', lua)
        self.assertIn("duplicate variable name 'x' emitted as 'x$2'", stderr)
        self.assertIn("duplicate list name 'items' emitted as 'items$2'", stderr)
        self.assertTrue(summary["warnings"])
        _, state = self.run_stub(out)
        self.assertEqual(state["Cat.x"], "10")
        self.assertEqual(state["Cat.x$2"], "20")
        self.assertEqual(state["Cat.items"], '["a","g"]')
        self.assertEqual(state["Cat.items$2"], '["b","h"]')


if __name__ == "__main__":
    unittest.main()
