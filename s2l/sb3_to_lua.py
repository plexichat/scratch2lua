"""Decompile Scratch 3 (``.sb3``) projects into canonical native Lua.

Public entry points::

    decompile(sb3_path, out_dir, *, fps=30, opt=3, vectorize=False, stats=False) -> dict
    build_ir(sb3_path) -> ProjectIR

The emitted directory contains ``project.lua`` (a ``scratch.project{...}``
spec written in the native dialect of docs/SPEC.md section 3),
``main.lua`` (the uniform entry point from section 3.7), ``assets/`` (original
asset bytes) and ``README.md``.

Only the Python standard library is used.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
import zipfile
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath
from typing import Any, Iterable, Sequence
import xml.etree.ElementTree as ET


LUA_KEYWORDS = {
    "and",
    "break",
    "do",
    "else",
    "elseif",
    "end",
    "false",
    "for",
    "function",
    "goto",
    "if",
    "in",
    "local",
    "nil",
    "not",
    "or",
    "repeat",
    "return",
    "then",
    "true",
    "until",
    "while",
}

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

MAIN_LUA = r"""local base = (arg and arg[0] or "main.lua"):match("^(.*[/\\])") or ""
package.path = base .. "stdlib/?.lua;" .. base .. "?.lua;" .. package.path
local scratch = require("scratch")
local project = require("project")

local frames = tonumber(os.getenv("S2L_FRAMES") or "")
local seed = tonumber(os.getenv("S2L_SEED") or "")
local trace = os.getenv("S2L_TRACE") == "1"

local ok, input_table = pcall(dofile, base .. "inputs.lua")
local opts = { frames = frames, seed = seed, trace = trace }
if ok and type(input_table) == "table" then
  opts.inputs = function(frame) return input_table[frame] or {} end
end
scratch.run(project, opts)
"""


# ---------------------------------------------------------------------------
# Structured block IR
# ---------------------------------------------------------------------------


class Expr:
    pass


class Stmt:
    pass


@dataclass
class Literal(Expr):
    value: Any


@dataclass
class HexNumber(Expr):
    value: int


@dataclass
class VarExpr(Expr):
    owner: str
    name: str


@dataclass
class ListExpr(Expr):
    owner: str
    name: str


@dataclass
class PropExpr(Expr):
    name: str


@dataclass
class IndexExpr(Expr):
    base: Expr
    index: Expr


@dataclass
class LengthExpr(Expr):
    value: Expr


@dataclass
class TableExpr(Expr):
    items: list[Expr] = field(default_factory=list)


@dataclass
class BinaryExpr(Expr):
    op: str
    left: Expr
    right: Expr


@dataclass
class CoalesceExpr(Expr):
    """`a or b` as a value default, never the Scratch boolean or."""
    left: Expr
    right: Expr


@dataclass
class UnaryExpr(Expr):
    op: str
    value: Expr


@dataclass
class CallExpr(Expr):
    name: str
    args: list[Expr] = field(default_factory=list)


@dataclass
class MethodCallExpr(Expr):
    method: str
    args: list[Expr] = field(default_factory=list)


@dataclass
class TableCallExpr(Expr):
    name: str
    args: list[Expr] = field(default_factory=list)


@dataclass
class BoolExpr(Expr):
    value: Expr


@dataclass
class ParamRef(Expr):
    name: str
    type: str = ""


@dataclass
class UnsupportedExpr(Expr):
    opcode: str


@dataclass
class CallStmt(Stmt):
    name: str
    args: list[Expr] = field(default_factory=list)


@dataclass
class MethodCallStmt(Stmt):
    method: str
    args: list[Expr] = field(default_factory=list)


@dataclass
class TableCallStmt(Stmt):
    name: str
    args: list[Expr] = field(default_factory=list)


@dataclass
class AssignStmt(Stmt):
    target: Expr
    value: Expr


@dataclass
class SetVarStmt(Stmt):
    owner: str
    name: str
    value: Expr


@dataclass
class ChangeVarStmt(Stmt):
    owner: str
    name: str
    value: Expr


@dataclass
class UnsupportedStmt(Stmt):
    opcode: str


@dataclass
class IfStmt(Stmt):
    condition: Expr
    body: list[Stmt] = field(default_factory=list)
    orelse: list[Stmt] = field(default_factory=list)


@dataclass
class RepeatStmt(Stmt):
    count: Expr
    body: list[Stmt] = field(default_factory=list)


@dataclass
class ForeverStmt(Stmt):
    body: list[Stmt] = field(default_factory=list)


@dataclass
class RepeatUntilStmt(Stmt):
    condition: Expr
    body: list[Stmt] = field(default_factory=list)


@dataclass
class WhileStmt(Stmt):
    condition: Expr
    body: list[Stmt] = field(default_factory=list)


@dataclass
class WaitUntilStmt(Stmt):
    condition: Expr


@dataclass
class ForEachStmt(Stmt):
    variable_owner: str
    variable: str
    list_expr: Expr | None
    count_expr: Expr | None
    body: list[Stmt] = field(default_factory=list)


@dataclass
class CallProcStmt(Stmt):
    key: str
    args: list[Expr] = field(default_factory=list)


@dataclass
class Script:
    hat: str
    args: list[Expr]
    body: list[Stmt]


@dataclass
class Param:
    name: str
    type: str
    default: str
    lua_name: str
    id: str


@dataclass
class Procedure:
    key: str
    proccode: str
    params: list[Param]
    warp: bool
    body: list[Stmt]


@dataclass
class Costume:
    name: str
    md5ext: str
    resolution: float
    cx: float
    cy: float
    w: float | None = None
    h: float | None = None
    asset_id: str | None = None
    data_format: str | None = None


@dataclass
class Sound:
    name: str
    md5ext: str
    rate: float
    samples: float
    format: str
    asset_id: str | None = None


@dataclass
class Variable:
    name: str
    id: str
    value: Any
    global_: bool = False
    lua_name: str = ""


@dataclass
class ListVariable:
    name: str
    id: str
    items: list[Any]
    global_: bool = False
    lua_name: str = ""


@dataclass
class Broadcast:
    id: str
    name: str


@dataclass
class Target:
    name: str
    is_stage: bool
    costumes: list[Costume] = field(default_factory=list)
    sounds: list[Sound] = field(default_factory=list)
    variables: list[Variable] = field(default_factory=list)
    lists: list[ListVariable] = field(default_factory=list)
    scripts: list[Script] = field(default_factory=list)
    procedures: list[Procedure] = field(default_factory=list)
    x: float = 0
    y: float = 0
    direction: float = 90
    size: float = 100
    visible: bool = True
    draggable: bool = False
    rotation_style: str = "all around"
    layer_order: int = 0
    current_costume: int = 0
    volume: float = 100
    tempo: float = 60
    text_to_speech_language: str | None = None
    video_state: str = "off"
    video_transparency: float = 50
    module: str = ""
    asset_dir: str = ""


@dataclass
class ProjectIR:
    name: str
    stage: Target
    sprites: list[Target]
    broadcasts: list[Broadcast]
    warnings: list[str]


# ---------------------------------------------------------------------------
# Lua literal helpers
# ---------------------------------------------------------------------------


def lua_string(value: str) -> str:
    out = ['"']
    for ch in value:
        code = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif code < 32 or code == 127:
            out.append(f"\\{code:03d}")
        elif code < 128:
            out.append(ch)
        else:
            for byte in ch.encode("utf-8", "surrogatepass"):
                out.append(f"\\{byte:03d}")
    out.append('"')
    return "".join(out)


def lua_number(value: Any) -> str:
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if not math.isfinite(value):
            return "0"
        if value.is_integer() and abs(value) < 1e16:
            return str(int(value))
        return repr(value)
    try:
        number = float(value)
    except (TypeError, ValueError):
        return "0"
    return lua_number(number)


def lua_value(value: Any) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return lua_number(value)
    if isinstance(value, str):
        return lua_string(value)
    if value is None:
        return '""'
    return lua_string(json.dumps(value, ensure_ascii=False, sort_keys=True))


def lua_key(name: str) -> str:
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) and name not in LUA_KEYWORDS:
        return name
    return f"[{lua_string(name)}]"


def sanitize_identifier(text: str, fallback: str = "proc") -> str:
    value = re.sub(r"%[snb]", "", str(text or ""))
    value = re.sub(r"[^0-9A-Za-z_]", "_", value)
    value = re.sub(r"_+", "_", value).strip("_")
    if not value:
        value = fallback
    if value[0].isdigit():
        value = "_" + value
    if value in LUA_KEYWORDS:
        value += "_"
    return value


def unique_identifier(base: str, used: set[str]) -> str:
    name = base
    suffix = 2
    while name in used:
        name = f"{base}_{suffix}"
        suffix += 1
    used.add(name)
    return name


def unique_filename(base: str, used: set[str]) -> str:
    """Like ``unique_identifier`` but case-insensitive.

    Generated files must not collide on a case-insensitive filesystem, where
    ``Cat_1.lua`` and ``cat_1.lua`` are the same file.
    """

    name = base
    suffix = 2
    while name.lower() in used:
        name = f"{base}_{suffix}"
        suffix += 1
    used.add(name.lower())
    return name


def scratch_round(value: Any) -> int:
    number = float(value)
    if not math.isfinite(number):
        return 0
    return math.floor(number + 0.5)


def scratch_string(value: Any) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return value
    if isinstance(value, int):
        return str(value)
    if isinstance(value, float):
        if value.is_integer() and abs(value) < 1e16:
            return str(int(value))
        return repr(value)
    return str(value)


NUMERIC_PROPERTIES = {
    "x",
    "y",
    "direction",
    "size",
    "volume",
    "costume_number",
    "backdrop_number",
}
STRING_PROPERTIES = {"costume_name", "backdrop_name"}
BOOLEAN_PROPERTIES = {"visible"}

NUMERIC_CALLS = {
    "add",
    "sub",
    "mul",
    "div",
    "mod",
    "mouse_x",
    "mouse_y",
    "timer",
    "loudness",
    "current",
    "days_since_2000",
    "random",
    "round",
    "mathop",
    "length",
    "list_length",
    "list_index_of",
    "distance_to",
}
STRING_CALLS = {"answer", "username", "letter_of", "join"}
BOOLEAN_CALLS = {
    "key_pressed",
    "mouse_down",
    "contains",
    "eq",
    "not_eq",
    "lt",
    "gt",
    "le",
    "ge",
    "list_contains",
    "bool",
    "and_",
    "or_",
    "not_",
}
BOOLEAN_METHODS = {"touching", "touching_color", "color_touching_color"}
NUMERIC_METHODS = {"distance_to"}


def static_type(expr: Expr) -> str | None:
    """Return "number", "string", "boolean", or None when not statically known."""
    if isinstance(expr, Literal):
        if isinstance(expr.value, bool):
            return "boolean"
        if isinstance(expr.value, (int, float)):
            return "number"
        if isinstance(expr.value, str):
            return "string"
        return None
    if isinstance(expr, HexNumber):
        return "number"
    if isinstance(expr, PropExpr):
        if expr.name in NUMERIC_PROPERTIES:
            return "number"
        if expr.name in STRING_PROPERTIES:
            return "string"
        if expr.name in BOOLEAN_PROPERTIES:
            return "boolean"
        return None
    if isinstance(expr, ParamRef):
        return "boolean" if expr.type == "boolean" else None
    if isinstance(expr, BoolExpr):
        return "boolean"
    if isinstance(expr, LengthExpr):
        return "number"
    if isinstance(expr, TableCallExpr):
        return "string" if expr.name == "concat" else None
    if isinstance(expr, BinaryExpr):
        if expr.op in {"+", "-", "*", "/", "%"}:
            return "number"
        if expr.op in {"==", "~=", "<", ">", "<=", ">="}:
            return "boolean"
        if expr.op in {"and", "or"}:
            return "boolean"
        if expr.op == "..":
            return "string"
        return None
    if isinstance(expr, UnaryExpr):
        return "boolean" if expr.op == "not" else None
    if isinstance(expr, CallExpr):
        if expr.name in NUMERIC_CALLS:
            return "number"
        if expr.name in STRING_CALLS:
            return "string"
        if expr.name in BOOLEAN_CALLS:
            return "boolean"
        return None
    if isinstance(expr, MethodCallExpr):
        if expr.method in BOOLEAN_METHODS:
            return "boolean"
        if expr.method in NUMERIC_METHODS:
            return "number"
        return None
    return None


# ---------------------------------------------------------------------------
# Mapping tables
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class Arg:
    kind: str
    name: str = ""
    value: Any = None
    boolean: bool = False


@dataclass(frozen=True)
class CallSpec:
    kind: str
    name: str
    args: tuple[Arg, ...] = ()


def _inp(name: str, boolean: bool = False) -> Arg:
    return Arg("input", name=name, boolean=boolean)


def _fld(name: str, lower: bool = False) -> Arg:
    return Arg("field", name=name, value=lower)


def _str(value: str) -> Arg:
    return Arg("str", value=value)


def _num(value: Any) -> Arg:
    return Arg("num", value=value)


def _method(name: str, *args: Arg) -> CallSpec:
    return CallSpec("method", name, args)


def _free(name: str, *args: Arg) -> CallSpec:
    return CallSpec("free", name, args)


STMT_MAP: dict[str, CallSpec] = {
    "motion_movesteps": _method("move", _inp("STEPS")),
    "motion_turnright": _method("turn_right", _inp("DEGREES")),
    "motion_turnleft": _method("turn_left", _inp("DEGREES")),
    "motion_goto": _method("goto", _inp("TO")),
    "motion_gotoxy": _method("goto_xy", _inp("X"), _inp("Y")),
    "motion_glideto": _method("glide_to", _inp("SECS"), _inp("TO")),
    "motion_glidesecstoxy": _method("glide_to_xy", _inp("SECS"), _inp("X"), _inp("Y")),
    "motion_pointtowards": _method("point_towards", _inp("TOWARDS")),
    "motion_changexby": _method("change_x", _inp("DX")),
    "motion_changeyby": _method("change_y", _inp("DY")),
    "motion_ifonedgebounce": _method("bounce_on_edge"),
    "motion_setrotationstyle": _method("set_rotation_style", _fld("STYLE", True)),
    "looks_say": _method("say", _inp("MESSAGE")),
    "looks_sayforsecs": _method("say_for", _inp("MESSAGE"), _inp("SECS")),
    "looks_think": _method("think", _inp("MESSAGE")),
    "looks_thinkforsecs": _method("think_for", _inp("MESSAGE"), _inp("SECS")),
    "looks_nextcostume": _method("next_costume"),
    "looks_switchcostumeto": _method("switch_costume", _inp("COSTUME")),
    "looks_switchbackdropto": _method("switch_backdrop", _inp("BACKDROP")),
    "looks_switchbackdroptoandwait": _method(
        "switch_backdrop_and_wait", _inp("BACKDROP")
    ),
    "looks_nextbackdrop": _method("next_backdrop"),
    "looks_changesizeby": _method("change_size", _inp("CHANGE")),
    "looks_changesize": _method("change_size", _inp("CHANGE")),
    "looks_changeeffectby": _method(
        "change_effect", _fld("EFFECT", True), _inp("CHANGE")
    ),
    "looks_seteffectto": _method("set_effect", _fld("EFFECT", True), _inp("VALUE")),
    "looks_cleargraphiceffects": _method("clear_graphic_effects"),
    "looks_gotofrontback": _method("go_to_front_back", _fld("FRONT_BACK", True)),
    "sound_play": _method("play_sound", _inp("SOUND_MENU")),
    "sound_playuntildone": _method("play_sound_until_done", _inp("SOUND_MENU")),
    "sound_stopallsounds": _method("stop_all_sounds"),
    "sound_setvolumeto": _method("set_volume", _inp("VOLUME")),
    "sound_changevolumeby": _method("change_volume", _inp("VOLUME")),
    "sound_seteffectto": _method(
        "set_sound_effect", _fld("EFFECT", True), _inp("VALUE")
    ),
    "sound_cleareffects": _method("clear_sound_effects"),
    "event_broadcast": _free("broadcast", _inp("BROADCAST_INPUT")),
    "event_broadcastandwait": _free("broadcast_and_wait", _inp("BROADCAST_INPUT")),
    "control_wait": _free("wait", _inp("DURATION")),
    "control_create_clone_of": _method("create_clone", _inp("CLONE_OPTION")),
    "control_delete_this_clone": _method("delete_clone"),
    "sensing_touchingobject": _method("touching", _inp("TOUCHINGOBJECTMENU")),
    "sensing_touchingcolor": _method("touching_color", _inp("COLOR")),
    "sensing_coloristouchingcolor": _method(
        "color_touching_color", _inp("COLOR"), _inp("COLOR2")
    ),
    "sensing_distanceto": _method("distance_to", _inp("DISTANCETOMENU")),
    "sensing_askandwait": _method("ask_and_wait", _inp("QUESTION")),
    "sensing_setdragmode": _method("set_drag_mode", _fld("DRAG_MODE", True)),
    "sensing_resettimer": _free("reset_timer"),
    "pen_clear": _method("pen_clear"),
    "pen_stamp": _method("stamp"),
    "pen_penDown": _method("pen_down"),
    "pen_penUp": _method("pen_up"),
    "pen_setPenColorToColor": _method("set_pen_color", _inp("COLOR")),
    "pen_changePenColorParamBy": _method(
        "change_pen_color_param", _fld("COLOR_PARAM", True), _inp("VALUE")
    ),
    "pen_setPenColorParamTo": _method(
        "set_pen_color_param", _fld("COLOR_PARAM", True), _inp("VALUE")
    ),
    "pen_changePenSizeBy": _method("change_pen_size", _inp("SIZE")),
    "pen_setPenSizeTo": _method("set_pen_size", _inp("SIZE")),
    "pen_setPenShadeToNumber": _method("set_pen_shade", _inp("SHADE")),
    "pen_changePenShadeBy": _method("change_pen_shade", _inp("SHADE")),
    "pen_setPenHueToNumber": _method("set_pen_hue", _inp("HUE")),
    "pen_changePenHueBy": _method("change_pen_hue", _inp("HUE")),
}

EXPR_MAP: dict[str, CallSpec] = {
    "sensing_answer": _free("answer"),
    "sensing_keypressed": _free("key_pressed", _inp("KEY_OPTION")),
    "sensing_mousedown": _free("mouse_down"),
    "sensing_mousex": _free("mouse_x"),
    "sensing_mousey": _free("mouse_y"),
    "sensing_loudness": _free("loudness"),
    "sensing_timer": _free("timer"),
    "sensing_of": _method("of", _fld("PROPERTY"), _inp("OBJECT")),
    "sensing_current": _free("current", _fld("CURRENTMENU")),
    "sensing_dayssince2000": _free("days_since_2000"),
    "sensing_username": _free("username"),
    "sensing_touchingobject": _method("touching", _inp("TOUCHINGOBJECTMENU")),
    "sensing_touchingcolor": _method("touching_color", _inp("COLOR")),
    "sensing_coloristouchingcolor": _method(
        "color_touching_color", _inp("COLOR"), _inp("COLOR2")
    ),
    "sensing_distanceto": _method("distance_to", _inp("DISTANCETOMENU")),
    "operator_random": _free("random", _inp("FROM"), _inp("TO")),
    "operator_letter_of": _free("letter_of", _inp("LETTER"), _inp("STRING")),
    "operator_length": _free("length", _inp("STRING")),
    "operator_contains": _free("contains", _inp("STRING1"), _inp("STRING2")),
    "operator_round": _free("round", _inp("NUM")),
    "operator_mathop": _free("mathop", _fld("OPERATOR"), _inp("NUM")),
}

HAT_MAP: dict[str, tuple[str, tuple[Arg, ...]]] = {
    "event_whenflagclicked": ("when_green_flag", ()),
    "event_whenkeypressed": ("when_key_pressed", (_fld("KEY_OPTION"),)),
    "event_whenthisspriteclicked": ("when_this_sprite_clicked", ()),
    "event_whenstageclicked": ("when_stage_clicked", ()),
    "event_whenbroadcastreceived": ("when_broadcast", (Arg("broadcast"),)),
    "event_whenbackdropswitchesto": (
        "when_backdrop_switches_to",
        (_fld("BACKDROP"),),
    ),
    "event_whengreaterthan": (
        "when_greater_than",
        (_fld("WHENGREATERTHANMENU", True), _inp("VALUE")),
    ),
    "control_start_as_clone": ("when_cloned", ()),
}

MENU_FIELDS: dict[str, str] = {
    "motion_goto_menu": "TO",
    "motion_glideto_menu": "TO",
    "motion_pointtowards_menu": "TOWARDS",
    "looks_costume": "COSTUME",
    "looks_backdrop": "BACKDROP",
    "looks_backdrops": "BACKDROP",
    "sound_sounds_menu": "SOUND_MENU",
    "sound_effects_menu": "EFFECT",
    "sound_beats_menu": "BEATS",
    "sensing_touchingobjectmenu": "TOUCHINGOBJECTMENU",
    "sensing_distancetomenu": "DISTANCETOMENU",
    "sensing_keyoptions": "KEY_OPTION",
    "sensing_of_object_menu": "OBJECT",
    "control_create_clone_of_menu": "CLONE_OPTION",
    "event_broadcast_menu": "BROADCAST_OPTION",
    "pen_menu_colorParam": "colorParam",
}

PRIMITIVE_SHADOWS: dict[str, tuple[str, str]] = {
    "math_number": ("NUM", "number"),
    "math_positive_number": ("NUM", "number"),
    "math_whole_number": ("NUM", "number"),
    "math_integer": ("NUM", "number"),
    "math_angle": ("NUM", "number"),
    "text": ("TEXT", "string"),
    "colour_picker": ("COLOUR", "color"),
}

BOOLEAN_OPCODES = {
    "operator_and",
    "operator_or",
    "operator_not",
    "operator_lt",
    "operator_gt",
    "operator_equals",
    "operator_contains",
    "data_listcontainsitem",
    "sensing_touchingobject",
    "sensing_touchingcolor",
    "sensing_coloristouchingcolor",
    "sensing_keypressed",
    "sensing_mousedown",
    "argument_reporter_boolean",
}

NOOP_OPCODES = {
    "motion_scroll_right",
    "motion_scroll_up",
    "motion_align_scene",
    "motion_xscroll",
    "motion_yscroll",
    "looks_hideallsprites",
    "looks_changestretchby",
    "looks_setstretchto",
    "data_showlist",
    "data_hidelist",
    "data_showvariable",
    "data_hidevariable",
    "sensing_userid",
}

UNMAPPED_OPCODES = {
    "sound_changeeffectby",
    "sensing_loud",
}

PROPERTY_READERS = {
    "motion_xposition": "x",
    "motion_yposition": "y",
    "motion_direction": "direction",
    "looks_size": "size",
    "sound_volume": "volume",
}

PROPERTY_WRITERS = {
    "motion_setx": ("x", "X"),
    "motion_sety": ("y", "Y"),
    "motion_pointindirection": ("direction", "DIRECTION"),
    "looks_setsizeto": ("size", "SIZE"),
    "looks_setsize": ("size", "SIZE"),
}

ARITHMETIC_HELPERS = {
    "+": "add",
    "-": "sub",
    "*": "mul",
    "/": "div",
    "%": "mod",
}

COMPARISON_HELPERS = {
    "==": "eq",
    "~=": "not_eq",
    "<": "lt",
    ">": "gt",
    "<=": "le",
    ">=": "ge",
}

BINARY_PRECEDENCE = {
    "or": 1,
    "and": 2,
    "==": 3,
    "~=": 3,
    "<": 3,
    ">": 3,
    "<=": 3,
    ">=": 3,
    "..": 4,
    "+": 5,
    "-": 5,
    "*": 6,
    "/": 6,
    "%": 6,
}

RIGHT_ASSOCIATIVE = {".."}
NON_ASSOCIATIVE_RIGHT = {"-", "/", "%"}


# ---------------------------------------------------------------------------
# Small JSON helpers
# ---------------------------------------------------------------------------


def _json_list(value: Any) -> list[Any]:
    if isinstance(value, list):
        return value
    if isinstance(value, str):
        try:
            parsed = json.loads(value)
        except (TypeError, ValueError):
            return []
        if isinstance(parsed, list):
            return parsed
    return []


def _as_number(value: Any, default: Any = 0) -> Any:
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, (int, float)):
        if isinstance(value, float) and not math.isfinite(value):
            return default
        return value
    if isinstance(value, str):
        text = value.strip()
        if not text:
            return default
        try:
            if re.fullmatch(r"[+-]?\d+", text):
                return int(text)
            return float(text)
        except ValueError:
            return default
    return default


def _clean_number(value: Any) -> Any:
    if isinstance(value, float) and value.is_integer() and abs(value) < 1e16:
        return int(value)
    return value


def _as_bool(value: Any, default: bool = False) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    if isinstance(value, str):
        return value.strip().lower() in ("true", "1")
    return default


def _as_warp(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    return str(value).strip().lower() == "true"


def _input_block_id(raw: Any) -> str | None:
    if not isinstance(raw, list) or not raw:
        return None
    if raw[0] == 2:
        return raw[1] if isinstance(raw[1], str) else None
    if raw[0] == 3:
        if isinstance(raw[1], str):
            return raw[1]
        if len(raw) > 2 and isinstance(raw[2], str):
            return raw[2]
    if raw[0] == 1 and isinstance(raw[1], str):
        return raw[1]
    return None


def _field_pair(block: dict[str, Any], name: str) -> tuple[Any, str | None]:
    fields = block.get("fields") or {}
    raw = fields.get(name)
    if isinstance(raw, list):
        value = raw[0] if raw else None
        ident = raw[1] if len(raw) > 1 else None
    elif isinstance(raw, dict):
        value = raw.get("value")
        ident = raw.get("id")
    else:
        value = raw
        ident = None
    if value is None:
        value = ""
    if not isinstance(ident, str) or not ident:
        ident = None
    return value, ident


def _field(block: dict[str, Any], name: str, default: Any = "") -> Any:
    value, _ = _field_pair(block, name)
    return default if value == "" and default != "" else value


def _numeric_operand(expr: Expr) -> Expr:
    """Scratch casts an empty string to 0 in numeric slots."""
    if isinstance(expr, Literal) and isinstance(expr.value, str) and not expr.value.strip():
        return Literal(0)
    return expr


# ---------------------------------------------------------------------------
# Asset metadata
# ---------------------------------------------------------------------------


def _svg_length(value: str | None) -> float | None:
    if not value:
        return None
    text = value.strip()
    match = re.fullmatch(r"([+-]?(?:\d+(?:\.\d*)?|\.\d+))\s*([A-Za-z%]*)", text)
    if not match:
        return None
    number = float(match.group(1))
    unit = match.group(2).lower()
    factors = {
        "": 1.0,
        "px": 1.0,
        "pt": 96.0 / 72.0,
        "pc": 16.0,
        "in": 96.0,
        "cm": 96.0 / 2.54,
        "mm": 96.0 / 25.4,
    }
    if unit == "%":
        return None
    factor = factors.get(unit)
    if factor is None:
        return None
    return number * factor


def _svg_size(data: bytes) -> tuple[float, float] | None:
    root: ET.Element | None = None
    try:
        root = ET.fromstring(data)
    except (ET.ParseError, ValueError):
        root = None
    if root is not None:
        width = _svg_length(root.get("width"))
        height = _svg_length(root.get("height"))
        if width is not None and height is not None and width > 0 and height > 0:
            return _clean_number(width), _clean_number(height)
        view_box = root.get("viewBox")
        if view_box:
            parts = re.split(r"[\s,]+", view_box.strip())
            if len(parts) == 4:
                try:
                    vb_width = float(parts[2])
                    vb_height = float(parts[3])
                except ValueError:
                    vb_width = vb_height = 0.0
                if vb_width > 0 and vb_height > 0:
                    return _clean_number(vb_width), _clean_number(vb_height)
    text = data[:4096].decode("utf-8", "ignore")
    width_match = re.search(r'\bwidth\s*=\s*["\']([^"\']+)["\']', text)
    height_match = re.search(r'\bheight\s*=\s*["\']([^"\']+)["\']', text)
    width = _svg_length(width_match.group(1) if width_match else None)
    height = _svg_length(height_match.group(1) if height_match else None)
    if width and height:
        return _clean_number(width), _clean_number(height)
    view_match = re.search(r'\bviewBox\s*=\s*["\']([^"\']+)["\']', text)
    if view_match:
        parts = re.split(r"[\s,]+", view_match.group(1).strip())
        if len(parts) == 4:
            try:
                vb_width = float(parts[2])
                vb_height = float(parts[3])
            except ValueError:
                return None
            if vb_width > 0 and vb_height > 0:
                return _clean_number(vb_width), _clean_number(vb_height)
    return None


def _png_size(data: bytes) -> tuple[int, int] | None:
    if len(data) < 24 or data[:8] != PNG_SIGNATURE or data[12:16] != b"IHDR":
        return None
    width = int.from_bytes(data[16:20], "big")
    height = int.from_bytes(data[20:24], "big")
    if width <= 0 or height <= 0:
        return None
    return width, height


def _gif_size(data: bytes) -> tuple[int, int] | None:
    if len(data) < 10 or data[:3] != b"GIF":
        return None
    width = int.from_bytes(data[6:8], "little")
    height = int.from_bytes(data[8:10], "little")
    if width <= 0 or height <= 0:
        return None
    return width, height


def _jpeg_size(data: bytes) -> tuple[int, int] | None:
    if len(data) < 4 or data[:2] != b"\xff\xd8":
        return None
    index = 2
    while index + 9 < len(data):
        if data[index] != 0xFF:
            index += 1
            continue
        marker = data[index + 1]
        if marker in (0xD8, 0xD9):
            index += 2
            continue
        if index + 4 > len(data):
            return None
        length = int.from_bytes(data[index + 2 : index + 4], "big")
        if length < 2:
            return None
        if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB):
            if index + 9 <= len(data):
                height = int.from_bytes(data[index + 5 : index + 7], "big")
                width = int.from_bytes(data[index + 7 : index + 9], "big")
                if width > 0 and height > 0:
                    return width, height
            return None
        index += 2 + length
    return None


def _costume_size(
    data: bytes | None,
    md5ext: str,
    data_format: str | None,
    resolution: float,
) -> tuple[Any, Any] | None:
    if not data:
        return None
    fmt = (data_format or PurePosixPath(md5ext).suffix.lstrip(".")).lower()
    if (
        fmt == "svg"
        or data.lstrip()[:4].lower() == b"<svg"
        or data.lstrip()[:5] == b"<?xml"
    ):
        return _svg_size(data)
    pixels: tuple[int, int] | None = None
    if fmt == "png" or data[:8] == PNG_SIGNATURE:
        pixels = _png_size(data)
    elif fmt == "gif" or data[:3] == b"GIF":
        pixels = _gif_size(data)
    elif fmt in ("jpg", "jpeg") or data[:2] == b"\xff\xd8":
        pixels = _jpeg_size(data)
    if pixels is None:
        return None
    width, height = pixels
    return _clean_number(width / resolution), _clean_number(height / resolution)


# ---------------------------------------------------------------------------
# Project parsing
# ---------------------------------------------------------------------------


class _AssetReader:
    def __init__(self, archive: zipfile.ZipFile) -> None:
        self.archive = archive
        self.names: dict[str, str] = {
            name.replace("\\", "/"): name for name in archive.namelist()
        }
        self.cache: dict[str, bytes | None] = {}

    def read(self, name: str) -> bytes | None:
        if not name:
            return None
        key = name.replace("\\", "/")
        if key in self.cache:
            return self.cache[key]
        member = self.names.get(key)
        if member is None:
            member = self.names.get("assets/" + key)
        if member is None:
            self.cache[key] = None
            return None
        try:
            data = self.archive.read(member)
        except (KeyError, OSError, zipfile.BadZipFile):
            data = None
        self.cache[key] = data
        return data


def _read_project_json(archive: zipfile.ZipFile) -> dict[str, Any]:
    try:
        raw = archive.read("project.json")
    except KeyError as exc:
        raise ValueError("project.json not found in .sb3 archive") from exc
    try:
        data = json.loads(raw.decode("utf-8-sig"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise ValueError(f"invalid project.json: {exc}") from exc
    if not isinstance(data, dict):
        raise ValueError("project.json must contain a JSON object")
    return data


class _ProjectParser:
    def __init__(
        self,
        raw: dict[str, Any],
        read_asset: Any,
        source_name: str,
    ) -> None:
        self.raw = raw
        self.read_asset = read_asset
        self.source_name = source_name
        self.warnings: list[str] = []
        self.broadcasts: dict[str, Broadcast] = {}

    def _warn(self, message: str) -> None:
        if message not in self.warnings:
            self.warnings.append(message)

    def _register_broadcast(self, name: Any, ident: Any = None) -> None:
        if not isinstance(name, str) or not name:
            return
        key = name.lower()
        existing = self.broadcasts.get(key)
        if existing is None:
            self.broadcasts[key] = Broadcast(
                id=ident if isinstance(ident, str) else "",
                name=name,
            )
        elif isinstance(ident, str) and ident and not existing.id:
            existing.id = ident

    def parse(self) -> ProjectIR:
        targets = self.raw.get("targets")
        if not isinstance(targets, list) or not targets:
            raise ValueError("project.json has no targets")
        stage_raw = None
        for target in targets:
            if isinstance(target, dict) and target.get("isStage"):
                stage_raw = target
                break
        if stage_raw is None:
            raise ValueError("project.json has no stage target")

        for ident, name in (stage_raw.get("broadcasts") or {}).items():
            self._register_broadcast(name, ident)

        stage = self._parse_target(stage_raw, is_stage=True, index=0)
        stage_vars_by_id = {variable.id: variable for variable in stage.variables}
        stage_vars_by_name: dict[str, Variable] = {}
        for variable in stage.variables:
            stage_vars_by_name.setdefault(variable.name, variable)
        stage_lists_by_id = {item.id: item for item in stage.lists}
        stage_lists_by_name: dict[str, ListVariable] = {}
        for item in stage.lists:
            stage_lists_by_name.setdefault(item.name, item)

        sprites: list[Target] = []
        for index, target in enumerate(targets):
            if not isinstance(target, dict) or target is stage_raw:
                continue
            if target.get("isStage"):
                self._warn("ignoring additional stage target")
                continue
            sprites.append(
                self._parse_target(
                    target,
                    is_stage=False,
                    index=index,
                    stage_vars_by_id=stage_vars_by_id,
                    stage_vars_by_name=stage_vars_by_name,
                    stage_lists_by_id=stage_lists_by_id,
                    stage_lists_by_name=stage_lists_by_name,
                )
            )
        sprites.sort(key=lambda sprite: sprite.layer_order)

        name = self._project_name()
        return ProjectIR(
            name=name,
            stage=stage,
            sprites=sprites,
            broadcasts=list(self.broadcasts.values()),
            warnings=self.warnings,
        )

    def _project_name(self) -> str:
        meta = self.raw.get("meta")
        if (
            isinstance(meta, dict)
            and isinstance(meta.get("name"), str)
            and meta["name"]
        ):
            return meta["name"]
        if isinstance(self.raw.get("name"), str) and self.raw["name"]:
            return self.raw["name"]
        return self.source_name

    def _parse_target(
        self,
        raw: dict[str, Any],
        *,
        is_stage: bool,
        index: int,
        stage_vars_by_id: dict[str, Variable] | None = None,
        stage_vars_by_name: dict[str, Variable] | None = None,
        stage_lists_by_id: dict[str, ListVariable] | None = None,
        stage_lists_by_name: dict[str, ListVariable] | None = None,
    ) -> Target:
        name = str(raw.get("name") or ("Stage" if is_stage else f"Sprite{index}"))
        variables = self._parse_variables(raw.get("variables"), is_stage)
        lists = self._parse_lists(raw.get("lists"), is_stage)
        self._assign_unique_names(variables, "variable", name)
        self._assign_unique_names(lists, "list", name)
        costumes = self._parse_costumes(raw.get("costumes"), name)
        sounds = self._parse_sounds(raw.get("sounds"), name)
        target = Target(
            name=name,
            is_stage=is_stage,
            costumes=costumes,
            sounds=sounds,
            variables=variables,
            lists=lists,
        )
        if is_stage:
            target.layer_order = int(_as_number(raw.get("layerOrder"), 0))
            target.current_costume = int(_as_number(raw.get("currentCostume"), 0))
            target.volume = _as_number(raw.get("volume"), 100)
            target.tempo = _as_number(raw.get("tempo"), 60)
            target.text_to_speech_language = raw.get("textToSpeechLanguage")
            target.video_state = str(raw.get("videoState") or "off")
            target.video_transparency = _as_number(raw.get("videoTransparency"), 50)
        else:
            target.x = _as_number(raw.get("x"), 0)
            target.y = _as_number(raw.get("y"), 0)
            target.direction = _as_number(raw.get("direction"), 90)
            target.size = _as_number(raw.get("size"), 100)
            target.visible = _as_bool(raw.get("visible"), True)
            target.draggable = _as_bool(raw.get("draggable"), False)
            target.rotation_style = str(raw.get("rotationStyle") or "all around")
            target.layer_order = int(_as_number(raw.get("layerOrder"), index))
            target.current_costume = int(_as_number(raw.get("currentCostume"), 0))
            target.volume = _as_number(raw.get("volume"), 100)

        parser = _TargetParser(
            raw,
            target,
            stage_vars_by_id
            if stage_vars_by_id is not None
            else {variable.id: variable for variable in target.variables},
            stage_vars_by_name
            if stage_vars_by_name is not None
            else {variable.name: variable for variable in target.variables},
            stage_lists_by_id
            if stage_lists_by_id is not None
            else {item.id: item for item in target.lists},
            stage_lists_by_name
            if stage_lists_by_name is not None
            else {item.name: item for item in target.lists},
            self._register_broadcast,
            self.warnings,
        )
        parser.parse()
        target.scripts = parser.scripts
        target.procedures = parser.procedures
        return target

    def _assign_unique_names(
        self, items: list[Variable] | list[ListVariable], kind: str, target_name: str
    ) -> None:
        raw_names = {item.name for item in items}
        assigned: set[str] = set()
        for item in items:
            if item.name not in assigned:
                item.lua_name = item.name
                assigned.add(item.name)
                continue
            suffix = 2
            candidate = f"{item.name}${suffix}"
            while candidate in raw_names or candidate in assigned:
                suffix += 1
                candidate = f"{item.name}${suffix}"
            item.lua_name = candidate
            assigned.add(candidate)
            self._warn(
                f"{target_name}: duplicate {kind} name {item.name!r} "
                f"emitted as {candidate!r}"
            )

    def _parse_variables(self, raw: Any, is_stage: bool) -> list[Variable]:
        result: list[Variable] = []
        if not isinstance(raw, dict):
            return result
        for ident, entry in raw.items():
            if isinstance(entry, list) and entry:
                name = entry[0]
                value = entry[1] if len(entry) > 1 else ""
            elif isinstance(entry, dict):
                name = entry.get("name", "")
                value = entry.get("value", "")
            else:
                continue
            result.append(
                Variable(
                    name=str(name) if name is not None else "",
                    id=str(ident),
                    value=value,
                    global_=is_stage,
                )
            )
        return result

    def _parse_lists(self, raw: Any, is_stage: bool) -> list[ListVariable]:
        result: list[ListVariable] = []
        if not isinstance(raw, dict):
            return result
        for ident, entry in raw.items():
            if isinstance(entry, list) and entry:
                name = entry[0]
                items = entry[1] if len(entry) > 1 else []
            elif isinstance(entry, dict):
                name = entry.get("name", "")
                items = entry.get("items", [])
            else:
                continue
            if not isinstance(items, list):
                items = []
            result.append(
                ListVariable(
                    name=str(name) if name is not None else "",
                    id=str(ident),
                    items=list(items),
                    global_=is_stage,
                )
            )
        return result

    def _parse_costumes(self, raw: Any, target_name: str) -> list[Costume]:
        result: list[Costume] = []
        if not isinstance(raw, list):
            return result
        for entry in raw:
            if not isinstance(entry, dict):
                continue
            name = str(entry.get("name") or "")
            md5ext = str(entry.get("md5ext") or "")
            asset_id = entry.get("assetId")
            data_format = entry.get("dataFormat")
            if (
                not md5ext
                and isinstance(asset_id, str)
                and isinstance(data_format, str)
            ):
                md5ext = f"{asset_id}.{data_format}"
            resolution = _as_number(entry.get("bitmapResolution"), 1)
            if not isinstance(resolution, (int, float)) or resolution <= 0:
                resolution = 1
            data = self.read_asset(md5ext) if md5ext else None
            size = _costume_size(data, md5ext, data_format, float(resolution))
            width = height = None
            if size is not None:
                width, height = size
            if width is None or height is None:
                fallback = entry.get("size")
                if isinstance(fallback, list) and len(fallback) >= 2:
                    width = _as_number(fallback[0], 0)
                    height = _as_number(fallback[1], 0)
                elif "width" in entry and "height" in entry:
                    width = _as_number(entry.get("width"), 0)
                    height = _as_number(entry.get("height"), 0)
                if width == 0 and height == 0:
                    width = height = None
            if not md5ext:
                self._warn(f"{target_name}: costume {name!r} has no asset")
            cx = _as_number(entry.get("rotationCenterX"), 0)
            cy = _as_number(entry.get("rotationCenterY"), 0)
            result.append(
                Costume(
                    name=name,
                    md5ext=md5ext,
                    resolution=_clean_number(resolution),
                    cx=_clean_number(float(cx) / float(resolution)),
                    cy=_clean_number(float(cy) / float(resolution)),
                    w=_clean_number(width) if width is not None else None,
                    h=_clean_number(height) if height is not None else None,
                    asset_id=str(asset_id) if isinstance(asset_id, str) else None,
                    data_format=str(data_format)
                    if isinstance(data_format, str)
                    else None,
                )
            )
        return result

    def _parse_sounds(self, raw: Any, target_name: str) -> list[Sound]:
        result: list[Sound] = []
        if not isinstance(raw, list):
            return result
        for entry in raw:
            if not isinstance(entry, dict):
                continue
            name = str(entry.get("name") or "")
            md5ext = str(entry.get("md5ext") or "")
            asset_id = entry.get("assetId")
            data_format = entry.get("dataFormat")
            if (
                not md5ext
                and isinstance(asset_id, str)
                and isinstance(data_format, str)
            ):
                md5ext = f"{asset_id}.{data_format}"
            if not md5ext:
                self._warn(f"{target_name}: sound {name!r} has no asset")
            fmt = str(data_format or PurePosixPath(md5ext).suffix.lstrip(".") or "")
            result.append(
                Sound(
                    name=name,
                    md5ext=md5ext,
                    rate=_as_number(entry.get("rate"), 44100),
                    samples=_as_number(entry.get("sampleCount"), 0),
                    format=fmt,
                    asset_id=str(asset_id) if isinstance(asset_id, str) else None,
                )
            )
        return result


class _TargetParser:
    def __init__(
        self,
        raw: dict[str, Any],
        target: Target,
        stage_vars_by_id: dict[str, Variable],
        stage_vars_by_name: dict[str, Variable],
        stage_lists_by_id: dict[str, ListVariable],
        stage_lists_by_name: dict[str, ListVariable],
        register_broadcast: Any,
        warnings: list[str],
    ) -> None:
        self.raw = raw
        self.target = target
        self.name = target.name
        self.blocks: dict[str, Any] = raw.get("blocks") or {}
        if not isinstance(self.blocks, dict):
            self.blocks = {}
        self.stage_vars_by_id = stage_vars_by_id
        self.stage_vars_by_name = stage_vars_by_name
        self.stage_lists_by_id = stage_lists_by_id
        self.stage_lists_by_name = stage_lists_by_name
        self.register_broadcast = register_broadcast
        self.warnings = warnings
        self._warned: set[str] = set()
        self.local_vars_by_id: dict[str, Variable] = {}
        self.local_vars_by_name: dict[str, Variable] = {}
        for variable in target.variables:
            self.local_vars_by_id[variable.id] = variable
            self.local_vars_by_name.setdefault(variable.name, variable)
        self.local_lists_by_id: dict[str, ListVariable] = {}
        self.local_lists_by_name: dict[str, ListVariable] = {}
        for item in target.lists:
            self.local_lists_by_id[item.id] = item
            self.local_lists_by_name.setdefault(item.name, item)
        self.scripts: list[Script] = []
        self.procedures: list[Procedure] = []
        self.proc_by_proccode: dict[str, Procedure] = {}
        self.proc_by_def_id: dict[str, Procedure] = {}
        self.used_proc_keys: set[str] = set()
        self.param_map: dict[str, str] = {}
        self.param_types: dict[str, str] = {}
        self._expr_depth = 0

    # -- diagnostics --------------------------------------------------------

    def _warn(self, message: str) -> None:
        full = f"{self.name}: {message}"
        if full not in self._warned:
            self._warned.add(full)
            self.warnings.append(full)

    # -- entry point --------------------------------------------------------

    def parse(self) -> None:
        top = self._top_level_blocks()
        self._discover_procedures(top)
        for block_id, block in top:
            opcode = block.get("opcode")
            if opcode == "procedures_definition":
                procedure = self.proc_by_def_id.get(block_id)
                if procedure is None:
                    continue
                self.param_map = {
                    param.name: param.lua_name for param in procedure.params
                }
                self.param_types = {
                    param.name: param.type for param in procedure.params
                }
                procedure.body = self._parse_stack(block.get("next"))
                self.param_map = {}
                self.param_types = {}
                continue
            if block.get("shadow"):
                continue
            hat = HAT_MAP.get(opcode)
            if hat is not None:
                self.param_map = {}
                args = self._expand_args(hat[1], block)
                body = self._parse_stack(block.get("next"))
                self.scripts.append(Script(hat[0], args, body))
                continue
            if opcode == "procedures_prototype":
                continue
            if isinstance(opcode, str) and (
                opcode.startswith("event_when") or opcode == "control_start_as_clone"
            ):
                self._warn(f"unsupported hat {opcode!r} dropped")
            else:
                self._warn(f"dropping orphan top-level stack starting with {opcode!r}")

    def _top_level_blocks(self) -> list[tuple[str, dict[str, Any]]]:
        result: list[tuple[str, dict[str, Any]]] = []
        for block_id, block in self.blocks.items():
            if not isinstance(block, dict):
                continue
            if block.get("topLevel") or (
                block.get("parent") is None and not block.get("shadow")
            ):
                result.append((block_id, block))

        def sort_key(item: tuple[str, dict[str, Any]]) -> tuple[float, float, str]:
            block = item[1]
            return (
                float(_as_number(block.get("y"), 0)),
                float(_as_number(block.get("x"), 0)),
                item[0],
            )

        result.sort(key=sort_key)
        return result

    # -- procedures ---------------------------------------------------------

    def _discover_procedures(self, top: Iterable[tuple[str, dict[str, Any]]]) -> None:
        for block_id, block in top:
            if block.get("opcode") != "procedures_definition":
                continue
            prototype = self._prototype_block(block_id, block)
            if prototype is None:
                self._warn(f"procedure definition {block_id!r} has no prototype")
                continue
            mutation = prototype.get("mutation") or {}
            proccode = str(mutation.get("proccode") or "")
            params = self._parse_params(mutation, prototype)
            key = self._unique_proc_key(proccode)
            procedure = Procedure(
                key=key,
                proccode=proccode,
                params=params,
                warp=_as_warp(mutation.get("warp")),
                body=[],
            )
            self.procedures.append(procedure)
            self.proc_by_def_id[block_id] = procedure
            if proccode in self.proc_by_proccode:
                self._warn(f"duplicate custom block {proccode!r}")
            else:
                self.proc_by_proccode[proccode] = procedure

    def _prototype_block(
        self, block_id: str, block: dict[str, Any]
    ) -> dict[str, Any] | None:
        raw = (block.get("inputs") or {}).get("custom_block")
        prototype_id = _input_block_id(raw)
        if prototype_id and prototype_id in self.blocks:
            candidate = self.blocks[prototype_id]
            if isinstance(candidate, dict):
                return candidate
        for other_id, other in self.blocks.items():
            if not isinstance(other, dict):
                continue
            if (
                other.get("opcode") == "procedures_prototype"
                and other.get("parent") == block_id
            ):
                return other
        return None

    def _parse_params(
        self, mutation: dict[str, Any], prototype: dict[str, Any]
    ) -> list[Param]:
        ids = [str(item) for item in _json_list(mutation.get("argumentids"))]
        names = [str(item) for item in _json_list(mutation.get("argumentnames"))]
        defaults = _json_list(mutation.get("argumentdefaults"))
        types = [str(item) for item in _json_list(mutation.get("argumenttypes"))]
        if not ids:
            ids = [str(ident) for ident in (prototype.get("inputs") or {}).keys()]
        if not names:
            names = [self._prototype_arg_name(prototype, ident) for ident in ids]
        while len(names) < len(ids):
            names.append(f"arg{len(names) + 1}")
        while len(defaults) < len(ids):
            defaults.append("")
        while len(types) < len(ids):
            types.append("number")
        used: set[str] = set()
        params: list[Param] = []
        for index, ident in enumerate(ids):
            name = names[index] if index < len(names) else f"arg{index + 1}"
            raw_type = types[index].lower() if index < len(types) else "number"
            param_type = "boolean" if raw_type == "boolean" else "number"
            default = defaults[index] if index < len(defaults) else ""
            if isinstance(default, bool):
                default = "true" if default else "false"
            elif default is None:
                default = ""
            else:
                default = str(default)
            lua_name = unique_identifier(
                sanitize_identifier(name, f"arg{index + 1}"), used
            )
            params.append(
                Param(
                    name=name,
                    type=param_type,
                    default=default,
                    lua_name=lua_name,
                    id=ident,
                )
            )
        return params

    def _prototype_arg_name(self, prototype: dict[str, Any], ident: str) -> str:
        raw = (prototype.get("inputs") or {}).get(ident)
        block_id = _input_block_id(raw)
        if not block_id:
            return ""
        block = self.blocks.get(block_id)
        if not isinstance(block, dict):
            return ""
        value, _ = _field_pair(block, "VALUE")
        return str(value)

    def _unique_proc_key(self, proccode: str) -> str:
        base = sanitize_identifier(proccode, "proc")
        return unique_identifier(base, self.used_proc_keys)

    # -- stacks -------------------------------------------------------------

    def _parse_stack(self, first_id: Any) -> list[Stmt]:
        result: list[Stmt] = []
        seen: set[str] = set()
        block_id = first_id if isinstance(first_id, str) else None
        while block_id:
            if block_id in seen:
                self._warn(f"cycle in block stack at {block_id!r}")
                break
            seen.add(block_id)
            block = self.blocks.get(block_id)
            if not isinstance(block, dict):
                self._warn(f"missing block {block_id!r}")
                break
            statement = self._parse_stmt(block, block_id)
            if isinstance(statement, list):
                result.extend(statement)
            elif statement is not None:
                result.append(statement)
            next_id = block.get("next")
            block_id = next_id if isinstance(next_id, str) else None
        return result

    def _parse_substack(self, block: dict[str, Any], name: str) -> list[Stmt]:
        raw = (block.get("inputs") or {}).get(name)
        block_id = _input_block_id(raw)
        if not block_id:
            return []
        return self._parse_stack(block_id)

    def _parse_stmt(self, block: dict[str, Any], block_id: str) -> Any:
        opcode = block.get("opcode")
        if not isinstance(opcode, str):
            self._warn(f"block {block_id!r} has no opcode")
            return None

        if opcode == "control_if":
            return IfStmt(
                self._input(block, "CONDITION", boolean=True, default=Literal(False)),
                self._parse_substack(block, "SUBSTACK"),
                [],
            )
        if opcode == "control_if_else":
            return IfStmt(
                self._input(block, "CONDITION", boolean=True, default=Literal(False)),
                self._parse_substack(block, "SUBSTACK"),
                self._parse_substack(block, "SUBSTACK2"),
            )
        if opcode == "control_repeat":
            return RepeatStmt(
                self._input(block, "TIMES", default=Literal(0)),
                self._parse_substack(block, "SUBSTACK"),
            )
        if opcode == "control_forever":
            return ForeverStmt(self._parse_substack(block, "SUBSTACK"))
        if opcode == "control_repeat_until":
            return RepeatUntilStmt(
                self._input(block, "CONDITION", boolean=True, default=Literal(False)),
                self._parse_substack(block, "SUBSTACK"),
            )
        if opcode == "control_while":
            return WhileStmt(
                self._input(block, "CONDITION", boolean=True, default=Literal(False)),
                self._parse_substack(block, "SUBSTACK"),
            )
        if opcode == "control_wait_until":
            return WaitUntilStmt(
                self._input(block, "CONDITION", boolean=True, default=Literal(False))
            )
        if opcode == "control_for_each":
            return self._parse_for_each(block)
        if opcode == "control_stop":
            option = str(_field(block, "STOP_OPTION", "all")).strip().lower()
            if option == "all":
                return CallStmt("stop_all", [])
            if option == "this script":
                return CallStmt("stop_this_script", [])
            if option.startswith("other scripts"):
                return CallStmt("stop_other_scripts", [])
            self._warn(f"unknown stop option {option!r}")
            return UnsupportedStmt(opcode)
        if opcode == "procedures_call":
            return self._parse_procedure_call(block)
        if opcode in ("procedures_definition", "procedures_prototype"):
            self._warn(f"nested {opcode!r} ignored")
            return None
        if opcode in ("looks_goforwardbackwardlayers", "looks_goforwardbackward"):
            return self._parse_go_forward_backward(block)
        if opcode == "data_setvariableto":
            name, owner = self._resolve_variable(block)
            return SetVarStmt(owner, name, self._input(block, "VALUE"))
        if opcode == "data_changevariableby":
            name, owner = self._resolve_variable(block)
            return ChangeVarStmt(owner, name, self._input(block, "VALUE"))
        if opcode == "data_addtolist":
            return TableCallStmt(
                "insert", [self._list_ref(block), self._input(block, "ITEM")]
            )
        if opcode == "data_deleteoflist":
            return self._delete_list(self._list_ref(block), self._input(block, "INDEX"))
        if opcode == "data_deletealloflist":
            return AssignStmt(self._list_ref(block), TableExpr([]))
        if opcode == "data_insertatlist":
            return self._insert_list(
                self._list_ref(block),
                self._input(block, "INDEX"),
                self._input(block, "ITEM"),
            )
        if opcode == "data_replaceitemoflist":
            return self._replace_list(
                self._list_ref(block),
                self._input(block, "INDEX"),
                self._input(block, "ITEM"),
            )
        if opcode in PROPERTY_WRITERS:
            property_name, input_name = PROPERTY_WRITERS[opcode]
            return AssignStmt(
                PropExpr(property_name),
                self._input(block, input_name),
            )
        if opcode == "looks_show":
            return AssignStmt(PropExpr("visible"), Literal(True))
        if opcode == "looks_hide":
            return AssignStmt(PropExpr("visible"), Literal(False))
        if opcode in NOOP_OPCODES:
            return None
        if opcode in UNMAPPED_OPCODES:
            self._warn(f"opcode {opcode!r} has no canonical mapping in docs/SPEC.md")
            return UnsupportedStmt(opcode)

        spec = STMT_MAP.get(opcode)
        if spec is not None:
            args = self._expand_args(spec.args, block)
            if spec.kind == "method":
                return MethodCallStmt(spec.name, args)
            return CallStmt(spec.name, args)

        if (
            opcode in EXPR_MAP
            or opcode in BOOLEAN_OPCODES
            or opcode
            in (
                "data_variable",
                "data_listcontents",
                "data_itemoflist",
                "data_itemnumoflist",
                "data_lengthoflist",
                "data_listcontainsitem",
                "argument_reporter_string_number",
                "argument_reporter_boolean",
                "operator_add",
                "operator_subtract",
                "operator_multiply",
                "operator_divide",
                "operator_mod",
                "operator_lt",
                "operator_gt",
                "operator_equals",
                "operator_and",
                "operator_or",
                "operator_not",
                "operator_join",
                "looks_costumenumbername",
                "looks_backdropnumbername",
            )
        ):
            self._warn(f"reporter {opcode!r} used as a statement")
            return None
        self._warn(f"unknown opcode {opcode!r}")
        return UnsupportedStmt(opcode)

    def _parse_go_forward_backward(self, block: dict[str, Any]) -> MethodCallStmt:
        direction = str(_field(block, "FORWARD_BACKWARD", "forward")).strip().lower()
        amount = self._input(block, "NUM", default=Literal(0))
        if direction == "backward":
            amount = self._negate(amount)
        return MethodCallStmt("go_forward_backward", [amount])

    @staticmethod
    def _negate(expr: Expr) -> Expr:
        if isinstance(expr, Literal) and not isinstance(expr.value, bool):
            if isinstance(expr.value, (int, float)):
                return Literal(-expr.value)
        return BinaryExpr("-", Literal(0), expr)

    def _parse_for_each(self, block: dict[str, Any]) -> ForEachStmt:
        variable, owner = self._resolve_variable(block)
        raw = (block.get("inputs") or {}).get("VALUE")
        list_expr = self._list_value(raw, block, "VALUE")
        body = self._parse_substack(block, "SUBSTACK")
        if list_expr is not None:
            return ForEachStmt(owner, variable, list_expr, None, body)
        count = self._input(block, "VALUE", default=Literal(0))
        return ForEachStmt(owner, variable, None, count, body)

    def _list_value(self, raw: Any, block: dict[str, Any], name: str) -> Expr | None:
        if raw is None:
            self._warn(f"missing list value for {name!r}")
            return None
        if isinstance(raw, list) and raw:
            kind = raw[0]
            candidates: list[Any] = []
            if kind == 1:
                if len(raw) > 1:
                    candidates.append(raw[1])
            elif kind in (2, 3):
                candidates.extend(raw[1:3])
            for candidate in candidates:
                if isinstance(candidate, list) and candidate:
                    primitive = candidate
                    if primitive[0] == 13:
                        list_name = primitive[1] if len(primitive) > 1 else ""
                        ident = primitive[2] if len(primitive) > 2 else None
                        resolved, owner = self._resolve_list_inline(list_name, ident)
                        return ListExpr(owner, resolved)
                    if primitive[0] == 10:
                        list_name = str(primitive[1]) if len(primitive) > 1 else ""
                        return ListExpr(self._scope_for_list_name(list_name), list_name)
                elif isinstance(candidate, str) and candidate:
                    candidate_block = self.blocks.get(candidate)
                    if isinstance(candidate_block, dict) and (
                        candidate_block.get("opcode") == "data_listcontents"
                    ):
                        list_name, ident = _field_pair(candidate_block, "LIST")
                        resolved, owner = self._resolve_list_inline(list_name, ident)
                        return ListExpr(owner, resolved)
        return None

    def _parse_procedure_call(self, block: dict[str, Any]) -> CallProcStmt:
        mutation = block.get("mutation") or {}
        proccode = str(mutation.get("proccode") or "")
        argument_ids = [str(item) for item in _json_list(mutation.get("argumentids"))]
        procedure = self.proc_by_proccode.get(proccode)
        inputs = block.get("inputs") or {}
        if procedure is None:
            self._warn(f"call to undefined custom block {proccode!r}")
            args: list[Expr] = [Literal(proccode)]
            for argument_id in argument_ids:
                raw = inputs.get(argument_id)
                if raw is None:
                    args.append(Literal(""))
                else:
                    args.append(self._parse_input(raw, block, argument_id))
            return CallStmt("unknown_procedure", args)
        if not argument_ids:
            argument_ids = [param.id for param in procedure.params]
        if len(argument_ids) != len(procedure.params):
            self._warn(
                f"custom block {proccode!r} called with {len(argument_ids)} "
                f"arguments, defined with {len(procedure.params)}"
            )
        args = []
        for index, argument_id in enumerate(argument_ids):
            raw = inputs.get(argument_id)
            if raw is not None:
                args.append(self._parse_input(raw, block, argument_id))
                continue
            param = procedure.params[index] if index < len(procedure.params) else None
            args.append(self._default_argument(param))
        return CallProcStmt(procedure.key, args)

    @staticmethod
    def _default_argument(param: Param | None) -> Expr:
        if param is None:
            return Literal("")
        if param.type == "boolean":
            return Literal(param.default.strip().lower() == "true")
        return Literal(param.default)

    # -- expressions --------------------------------------------------------

    def _expand_args(self, args: Sequence[Arg], block: dict[str, Any]) -> list[Expr]:
        result: list[Expr] = []
        for arg in args:
            result.extend(self._expand_arg(arg, block))
        return result

    def _expand_arg(self, arg: Arg, block: dict[str, Any]) -> list[Expr]:
        if arg.kind == "input":
            return [self._input(block, arg.name, boolean=arg.boolean)]
        if arg.kind == "field":
            value = _field(block, arg.name, "")
            text = str(value)
            if arg.name == "COLOR_PARAM" and not text.strip():
                text = "color"
            if arg.value:
                text = text.strip().lower()
            return [Literal(text)]
        if arg.kind == "broadcast":
            name, ident = _field_pair(block, "BROADCAST_OPTION")
            self.register_broadcast(name, ident)
            return [Literal(str(name))]
        if arg.kind == "str":
            return [Literal(str(arg.value))]
        if arg.kind == "num":
            return [Literal(arg.value)]
        return [Literal("")]

    def _input(
        self,
        block: dict[str, Any],
        name: str,
        *,
        boolean: bool = False,
        default: Expr | None = None,
    ) -> Expr:
        raw = (block.get("inputs") or {}).get(name)
        if raw is None:
            fallback = default if default is not None else Literal("")
            if not boolean:
                return fallback
            if isinstance(fallback, BoolExpr):
                return fallback
            if isinstance(fallback, Literal) and isinstance(fallback.value, bool):
                return fallback
            return BoolExpr(fallback)
        expr = self._parse_input(raw, block, name)
        if not boolean:
            return expr
        return self._as_bool(expr, raw)

    def _as_bool(self, expr: Expr, raw: Any) -> Expr:
        if isinstance(expr, BoolExpr):
            return expr
        if isinstance(expr, Literal) and isinstance(expr.value, bool):
            return expr
        opcode = self._input_opcode(raw)
        if opcode in BOOLEAN_OPCODES:
            return expr
        return BoolExpr(expr)

    def _input_opcode(self, raw: Any) -> str | None:
        block_id = _input_block_id(raw)
        if not block_id:
            return None
        block = self.blocks.get(block_id)
        if not isinstance(block, dict):
            return None
        opcode = block.get("opcode")
        return opcode if isinstance(opcode, str) else None

    def _parse_input(
        self, raw: Any, block: dict[str, Any] | None = None, name: str = ""
    ) -> Expr:
        if not isinstance(raw, list) or not raw:
            self._warn(f"malformed input {name!r}")
            return Literal("")
        kind = raw[0]
        if kind == 1:
            value = raw[1] if len(raw) > 1 else None
            if isinstance(value, str) and value in self.blocks:
                return self._block_expr(value)
            return self._parse_primitive(value)
        if kind in (2, 3):
            for value in raw[1:]:
                if isinstance(value, str):
                    if not value:
                        continue
                    return self._block_expr(value)
                if isinstance(value, list):
                    if not value:
                        continue
                    return self._parse_primitive(value)
                if value is not None:
                    return self._parse_primitive(value)
            return Literal("")
        self._warn(f"unknown input form {kind!r} in {name!r}")
        return Literal("")

    def _parse_primitive(self, value: Any) -> Expr:
        if value is None:
            return Literal("")
        if not isinstance(value, list):
            return Literal(value)
        if not value:
            return Literal("")
        code = value[0]
        payload = value[1] if len(value) > 1 else ""
        if code in (4, 5, 6, 7, 8):
            return self._numeric_literal(payload)
        if code == 9:
            return self._color_literal(payload)
        if code == 10:
            return Literal(str(payload))
        if code in (11, 14):
            ident = value[2] if len(value) > 2 else None
            self.register_broadcast(payload, ident)
            return Literal(str(payload))
        if code == 12:
            ident = value[2] if len(value) > 2 else None
            return self._var_expr(payload, ident)
        if code == 13:
            ident = value[2] if len(value) > 2 else None
            return TableCallExpr(
                "concat", [self._list_expr(payload, ident), Literal(" ")]
            )
        if code == 1:
            return Literal(str(payload))
        return Literal(str(payload))

    def _numeric_literal(self, value: Any) -> Expr:
        if isinstance(value, bool):
            return Literal(value)
        if isinstance(value, (int, float)):
            return Literal(_clean_number(value))
        if isinstance(value, str):
            text = value.strip()
            if not text:
                return Literal(0)
            if re.fullmatch(r"[+-]?\d+", text):
                return Literal(int(text))
            try:
                return Literal(_clean_number(float(text)))
            except ValueError:
                return Literal(value)
        return Literal(str(value))

    def _color_literal(self, value: Any) -> Expr:
        if isinstance(value, str):
            text = value.strip()
            match = re.fullmatch(r"#([0-9a-fA-F]{6})", text)
            if match:
                return HexNumber(int(match.group(1), 16))
            match = re.fullmatch(r"#([0-9a-fA-F]{3})", text)
            if match:
                digits = "".join(ch * 2 for ch in match.group(1))
                return HexNumber(int(digits, 16))
            match = re.fullmatch(r"0x([0-9a-fA-F]{6})", text)
            if match:
                return HexNumber(int(match.group(1), 16))
        return Literal(value)

    def _block_expr(self, block_id: str) -> Expr:
        if self._expr_depth > 200:
            self._warn("expression nesting too deep")
            return Literal("")
        self._expr_depth += 1
        try:
            block = self.blocks.get(block_id)
            if not isinstance(block, dict):
                self._warn(f"missing block {block_id!r}")
                return Literal("")
            opcode = block.get("opcode")
            if not isinstance(opcode, str):
                self._warn(f"block {block_id!r} has no opcode")
                return Literal("")
            if opcode in MENU_FIELDS or opcode in PRIMITIVE_SHADOWS:
                return self._menu_expr(block, opcode)
            if opcode in (
                "argument_reporter_string_number",
                "argument_reporter_boolean",
            ):
                value, _ = _field_pair(block, "VALUE")
                name = str(value)
                lua_name = self.param_map.get(name)
                if lua_name is None:
                    self._warn(f"unknown custom block parameter {name!r}")
                    return Literal("")
                return ParamRef(lua_name, self.param_types.get(name, ""))
            if opcode in PROPERTY_READERS:
                return PropExpr(PROPERTY_READERS[opcode])
            if opcode == "looks_costumenumbername":
                return PropExpr(self._number_name(block, "costume"))
            if opcode == "looks_backdropnumbername":
                return PropExpr(self._number_name(block, "backdrop"))
            if opcode == "data_variable":
                return self._var_ref(block)
            if opcode == "data_listcontents":
                return TableCallExpr("concat", [self._list_ref(block), Literal(" ")])
            if opcode == "data_itemoflist":
                return self._item_of_list(
                    self._list_ref(block), self._input(block, "INDEX")
                )
            if opcode == "data_itemnumoflist":
                return CallExpr(
                    "list_index_of",
                    [self._list_ref(block), self._input(block, "ITEM")],
                )
            if opcode == "data_lengthoflist":
                return LengthExpr(self._list_ref(block))
            if opcode == "data_listcontainsitem":
                return CallExpr(
                    "list_contains",
                    [self._list_ref(block), self._input(block, "ITEM")],
                )
            if opcode in (
                "operator_add",
                "operator_subtract",
                "operator_multiply",
                "operator_divide",
                "operator_mod",
            ):
                op = {
                    "operator_add": "+",
                    "operator_subtract": "-",
                    "operator_multiply": "*",
                    "operator_divide": "/",
                    "operator_mod": "%",
                }[opcode]
                return BinaryExpr(
                    op,
                    _numeric_operand(self._input(block, "NUM1")),
                    _numeric_operand(self._input(block, "NUM2")),
                )
            if opcode in ("operator_lt", "operator_gt", "operator_equals"):
                left = self._input(block, "OPERAND1")
                right = self._input(block, "OPERAND2")
                if opcode in ("operator_lt", "operator_gt"):
                    left = _numeric_operand(left)
                    right = _numeric_operand(right)
                op = {
                    "operator_lt": "<",
                    "operator_gt": ">",
                    "operator_equals": "==",
                }[opcode]
                if self._is_numeric(left) and self._is_numeric(right):
                    return BinaryExpr(op, left, right)
                helper = {
                    "operator_lt": "lt",
                    "operator_gt": "gt",
                    "operator_equals": "eq",
                }[opcode]
                return CallExpr(helper, [left, right])
            if opcode in ("operator_and", "operator_or"):
                left = self._input(block, "OPERAND1", boolean=True)
                right = self._input(block, "OPERAND2", boolean=True)
                return BinaryExpr(
                    "and" if opcode == "operator_and" else "or", left, right
                )
            if opcode == "operator_not":
                return UnaryExpr("not", self._input(block, "OPERAND", boolean=True))
            if opcode == "operator_join":
                return BinaryExpr(
                    "..",
                    self._input(block, "STRING1"),
                    self._input(block, "STRING2"),
                )
            spec = EXPR_MAP.get(opcode)
            if spec is not None:
                args = self._expand_args(spec.args, block)
                if spec.kind == "method":
                    return MethodCallExpr(spec.name, args)
                return CallExpr(spec.name, args)
            if opcode in STMT_MAP:
                self._warn(f"statement {opcode!r} used as an expression")
                return UnsupportedExpr(opcode)
            if opcode in NOOP_OPCODES:
                return Literal("")
            self._warn(f"unknown opcode {opcode!r}")
            return UnsupportedExpr(opcode)
        finally:
            self._expr_depth -= 1

    def _number_name(self, block: dict[str, Any], kind: str) -> str:
        value = str(_field(block, "NUMBER_NAME", "number")).strip().lower()
        if value == "name":
            return f"{kind}_name"
        return f"{kind}_number"

    def _menu_expr(self, block: dict[str, Any], opcode: str) -> Expr:
        field_name = MENU_FIELDS.get(opcode)
        if field_name is None:
            fields = block.get("fields") or {}
            if len(fields) != 1:
                self._warn(f"cannot inline menu block {opcode!r}")
                return Literal("")
            field_name = next(iter(fields))
        value, ident = _field_pair(block, field_name)
        if opcode == "event_broadcast_menu":
            self.register_broadcast(value, ident)
            return Literal(str(value))
        primitive = PRIMITIVE_SHADOWS.get(opcode)
        if primitive is not None:
            _, kind = primitive
            if kind == "number":
                return self._numeric_literal(value)
            if kind == "color":
                return self._color_literal(value)
            return Literal(str(value))
        if isinstance(value, bool):
            return Literal(value)
        if isinstance(value, (int, float)):
            return Literal(_clean_number(value))
        return Literal(str(value))

    # -- variable and list resolution ---------------------------------------

    def _resolve_variable(self, block: dict[str, Any]) -> tuple[str, str]:
        value, ident = _field_pair(block, "VARIABLE")
        name = str(value)
        return self._resolve_var_inline(name, ident)

    def _resolve_var_inline(self, name: Any, ident: Any) -> tuple[str, str]:
        name = str(name) if name is not None else ""
        ident = ident if isinstance(ident, str) and ident else None
        if ident and ident in self.stage_vars_by_id:
            declared = self.stage_vars_by_id[ident]
            if declared.name != name:
                self._warn(
                    f"variable id {ident!r} is named {declared.name!r}, "
                    f"reference used {name!r}"
                )
            return declared.lua_name or declared.name, "global"
        if ident and ident in self.local_vars_by_id:
            declared = self.local_vars_by_id[ident]
            if declared.name != name:
                self._warn(
                    f"variable id {ident!r} is named {declared.name!r}, "
                    f"reference used {name!r}"
                )
            return declared.lua_name or declared.name, "local"
        if ident:
            self._warn(f"unknown variable id {ident!r} for {name!r}")
        if name in self.local_vars_by_name:
            declared = self.local_vars_by_name[name]
            return declared.lua_name or name, "local"
        if name in self.stage_vars_by_name:
            declared = self.stage_vars_by_name[name]
            return declared.lua_name or name, "global"
        self._warn(f"unknown variable {name!r}")
        return name, "local"

    def _resolve_list(self, block: dict[str, Any]) -> tuple[str, str]:
        value, ident = _field_pair(block, "LIST")
        name = str(value)
        return self._resolve_list_inline(name, ident)

    def _resolve_list_inline(self, name: Any, ident: Any) -> tuple[str, str]:
        name = str(name) if name is not None else ""
        ident = ident if isinstance(ident, str) and ident else None
        if ident and ident in self.stage_lists_by_id:
            declared = self.stage_lists_by_id[ident]
            if declared.name != name:
                self._warn(
                    f"list id {ident!r} is named {declared.name!r}, "
                    f"reference used {name!r}"
                )
            return declared.lua_name or declared.name, "global"
        if ident and ident in self.local_lists_by_id:
            declared = self.local_lists_by_id[ident]
            if declared.name != name:
                self._warn(
                    f"list id {ident!r} is named {declared.name!r}, "
                    f"reference used {name!r}"
                )
            return declared.lua_name or declared.name, "local"
        if ident:
            self._warn(f"unknown list id {ident!r} for {name!r}")
        if name in self.local_lists_by_name:
            declared = self.local_lists_by_name[name]
            return declared.lua_name or name, "local"
        if name in self.stage_lists_by_name:
            declared = self.stage_lists_by_name[name]
            return declared.lua_name or name, "global"
        self._warn(f"unknown list {name!r}")
        return name, "local"

    def _scope_for_list_name(self, name: str) -> str:
        if name in self.local_lists_by_name:
            return "local"
        if name in self.stage_lists_by_name:
            return "global"
        return "local"

    def _var_ref(self, block: dict[str, Any]) -> VarExpr:
        name, owner = self._resolve_variable(block)
        return VarExpr(owner, name)

    def _list_ref(self, block: dict[str, Any]) -> ListExpr:
        name, owner = self._resolve_list(block)
        return ListExpr(owner, name)

    def _var_expr(self, name: Any, ident: Any) -> VarExpr:
        resolved, owner = self._resolve_var_inline(name, ident)
        return VarExpr(owner, resolved)

    def _list_expr(self, name: Any, ident: Any) -> ListExpr:
        resolved, owner = self._resolve_list_inline(name, ident)
        return ListExpr(owner, resolved)

    def _item_of_list(self, list_expr: ListExpr, index: Expr) -> Expr:
        literal = _literal_index(index)
        if isinstance(literal, int) and literal > 0:
            # A missing item reads as the empty string in scratch-vm, and the
            # direct index would surface nil instead.
            return CoalesceExpr(IndexExpr(list_expr, Literal(literal)), Literal(""))
        if literal == "last":
            return IndexExpr(list_expr, LengthExpr(list_expr))
        return CallExpr("list_item", [list_expr, index])

    def _delete_list(self, list_expr: ListExpr, index: Expr) -> Stmt:
        literal = _literal_index(index)
        if literal == "all":
            return AssignStmt(list_expr, TableExpr([]))
        if literal == "last":
            return TableCallStmt("remove", [list_expr])
        return CallStmt("list_remove", [list_expr, index])

    def _insert_list(self, list_expr: ListExpr, index: Expr, item: Expr) -> Stmt:
        literal = _literal_index(index)
        if literal == "last":
            return TableCallStmt("insert", [list_expr, item])
        return CallStmt("list_insert", [list_expr, index, item])

    def _replace_list(self, list_expr: ListExpr, index: Expr, item: Expr) -> Stmt:
        return CallStmt("list_set", [list_expr, index, item])

    def _is_numeric(self, expr: Expr) -> bool:
        return static_type(expr) == "number"


def _literal_index(expr: Expr) -> Any:
    if isinstance(expr, Literal):
        value = expr.value
        if isinstance(value, bool):
            return None
        if isinstance(value, int):
            return value
        if isinstance(value, float) and value.is_integer():
            return int(value)
        if isinstance(value, str):
            text = value.strip().lower()
            if text in ("last", "all", "random"):
                return text
            if re.fullmatch(r"[+-]?\d+", text):
                return int(text)
    return None


# ---------------------------------------------------------------------------
# Optimisation pipeline (O0..O3)
# ---------------------------------------------------------------------------


@dataclass
class OptStats:
    statements_before: int = 0
    statements_after: int = 0
    constants_folded: int = 0
    dead_statements_removed: int = 0
    branches_folded: int = 0
    loops_removed: int = 0
    loops_vectorized: int = 0

    def as_dict(self) -> dict[str, int]:
        return {
            "statements_before": self.statements_before,
            "statements_after": self.statements_after,
            "constants_folded": self.constants_folded,
            "dead_statements_removed": self.dead_statements_removed,
            "branches_folded": self.branches_folded,
            "loops_removed": self.loops_removed,
            "loops_vectorized": self.loops_vectorized,
        }


def optimize_project(
    project: ProjectIR, level: int, *, vectorize: bool = False
) -> dict[str, int]:
    stats = OptStats()
    targets = [project.stage, *project.sprites]
    for target in targets:
        for script in target.scripts:
            stats.statements_before += _count_statements(script.body)
        for procedure in target.procedures:
            stats.statements_before += _count_statements(procedure.body)

    if level > 0:
        for target in targets:
            for script in target.scripts:
                script.args = [_fold_expr(arg, stats) for arg in script.args]
                script.body = _optimize_block(script.body, level, stats)
            for procedure in target.procedures:
                procedure.body = _optimize_block(procedure.body, level, stats)

    for target in targets:
        for script in target.scripts:
            stats.statements_after += _count_statements(script.body)
        for procedure in target.procedures:
            stats.statements_after += _count_statements(procedure.body)

    if vectorize and level >= 3:
        for target in targets:
            for script in target.scripts:
                stats.loops_vectorized += _count_vectorized_loops(script.body)
            for procedure in target.procedures:
                stats.loops_vectorized += _count_vectorized_loops(procedure.body)

    return stats.as_dict()


def _count_statements(statements: list[Stmt]) -> int:
    total = 0
    for statement in statements:
        total += 1
        if isinstance(statement, IfStmt):
            total += _count_statements(statement.body)
            total += _count_statements(statement.orelse)
        elif isinstance(
            statement,
            (RepeatStmt, ForeverStmt, RepeatUntilStmt, WhileStmt, ForEachStmt),
        ):
            total += _count_statements(statement.body)
    return total


def _is_terminator(statement: Stmt) -> bool:
    # "stop other scripts" does not stop the current script, so it is not a
    # terminator here.
    return isinstance(statement, CallStmt) and statement.name in (
        "stop_this_script",
        "stop_all",
    )


def _optimize_block(statements: list[Stmt], level: int, stats: OptStats) -> list[Stmt]:
    result: list[Stmt] = []
    for index, statement in enumerate(statements):
        folded = _fold_stmt(statement, level, stats)
        if not folded:
            continue
        result.extend(folded)
        if level >= 2 and _is_terminator(folded[-1]):
            stats.dead_statements_removed += _count_statements(statements[index + 1 :])
            break
    return result


def _constant_repeat_count(expr: Expr) -> int | float | None:
    if isinstance(expr, Literal) and not isinstance(expr.value, bool):
        if isinstance(expr.value, (int, float)):
            return expr.value
    return None


def _count_vectorized_loops(statements: list[Stmt]) -> int:
    total = 0
    for statement in statements:
        if isinstance(statement, (RepeatStmt, WhileStmt, RepeatUntilStmt)):
            if _is_pure_loop_body(statement.body):
                total += 1
            total += _count_vectorized_loops(statement.body)
        elif isinstance(statement, (ForeverStmt, ForEachStmt)):
            total += _count_vectorized_loops(statement.body)
        elif isinstance(statement, IfStmt):
            total += _count_vectorized_loops(statement.body)
            total += _count_vectorized_loops(statement.orelse)
    return total


def _fold_stmt(statement: Stmt, level: int, stats: OptStats) -> list[Stmt]:
    if isinstance(statement, SetVarStmt):
        return [
            SetVarStmt(
                statement.owner, statement.name, _fold_expr(statement.value, stats)
            )
        ]
    if isinstance(statement, ChangeVarStmt):
        return [
            ChangeVarStmt(
                statement.owner, statement.name, _fold_expr(statement.value, stats)
            )
        ]
    if isinstance(statement, AssignStmt):
        return [
            AssignStmt(
                _fold_expr(statement.target, stats),
                _fold_expr(statement.value, stats),
            )
        ]
    if isinstance(statement, CallStmt):
        return [
            CallStmt(statement.name, [_fold_expr(arg, stats) for arg in statement.args])
        ]
    if isinstance(statement, MethodCallStmt):
        return [
            MethodCallStmt(
                statement.method, [_fold_expr(arg, stats) for arg in statement.args]
            )
        ]
    if isinstance(statement, TableCallStmt):
        return [
            TableCallStmt(
                statement.name, [_fold_expr(arg, stats) for arg in statement.args]
            )
        ]
    if isinstance(statement, IfStmt):
        condition = _fold_expr(statement.condition, stats)
        if level >= 2 and isinstance(condition, Literal):
            stats.branches_folded += 1
            branch = statement.body if _truthy(condition.value) else statement.orelse
            return _optimize_block(branch, level, stats)
        return [
            IfStmt(
                condition,
                _optimize_block(statement.body, level, stats),
                _optimize_block(statement.orelse, level, stats),
            )
        ]
    if isinstance(statement, RepeatStmt):
        count = _fold_expr(statement.count, stats)
        limit = _constant_repeat_count(count)
        if level >= 2 and limit is not None and limit <= 0:
            stats.loops_removed += 1
            stats.dead_statements_removed += _count_statements([statement])
            return []
        return [
            RepeatStmt(count, _optimize_block(statement.body, level, stats)),
        ]
    if isinstance(statement, ForeverStmt):
        return [
            ForeverStmt(_optimize_block(statement.body, level, stats)),
        ]
    if isinstance(statement, RepeatUntilStmt):
        condition = _fold_expr(statement.condition, stats)
        if level >= 2 and isinstance(condition, Literal) and _truthy(condition.value):
            stats.loops_removed += 1
            stats.dead_statements_removed += _count_statements([statement])
            return []
        return [
            RepeatUntilStmt(condition, _optimize_block(statement.body, level, stats)),
        ]
    if isinstance(statement, WhileStmt):
        condition = _fold_expr(statement.condition, stats)
        if (
            level >= 2
            and isinstance(condition, Literal)
            and not _truthy(condition.value)
        ):
            stats.loops_removed += 1
            stats.dead_statements_removed += _count_statements([statement])
            return []
        return [
            WhileStmt(condition, _optimize_block(statement.body, level, stats)),
        ]
    if isinstance(statement, WaitUntilStmt):
        return [WaitUntilStmt(_fold_expr(statement.condition, stats))]
    if isinstance(statement, ForEachStmt):
        return [
            ForEachStmt(
                statement.variable_owner,
                statement.variable,
                _fold_expr(statement.list_expr, stats) if statement.list_expr else None,
                _fold_expr(statement.count_expr, stats)
                if statement.count_expr
                else None,
                _optimize_block(statement.body, level, stats),
            )
        ]
    if isinstance(statement, CallProcStmt):
        return [
            CallProcStmt(
                statement.key, [_fold_expr(arg, stats) for arg in statement.args]
            )
        ]
    return [statement]


def _fold_expr(expr: Expr, stats: OptStats) -> Expr:
    if isinstance(expr, BinaryExpr):
        left = _fold_expr(expr.left, stats)
        right = _fold_expr(expr.right, stats)
        folded = _fold_binary(expr.op, left, right)
        if folded is not None:
            stats.constants_folded += 1
            return Literal(folded)
        return BinaryExpr(expr.op, left, right)
    if isinstance(expr, UnaryExpr):
        value = _fold_expr(expr.value, stats)
        if (
            expr.op == "not"
            and isinstance(value, Literal)
            and isinstance(value.value, bool)
        ):
            stats.constants_folded += 1
            return Literal(not value.value)
        return UnaryExpr(expr.op, value)
    if isinstance(expr, BoolExpr):
        value = _fold_expr(expr.value, stats)
        if isinstance(value, Literal):
            stats.constants_folded += 1
            return Literal(_truthy(value.value))
        return BoolExpr(value)
    if isinstance(expr, CallExpr):
        args = [_fold_expr(arg, stats) for arg in expr.args]
        folded = _fold_call(expr.name, args)
        if folded is not None:
            stats.constants_folded += 1
            return Literal(folded)
        return CallExpr(expr.name, args)
    if isinstance(expr, MethodCallExpr):
        return MethodCallExpr(
            expr.method, [_fold_expr(arg, stats) for arg in expr.args]
        )
    if isinstance(expr, TableCallExpr):
        return TableCallExpr(expr.name, [_fold_expr(arg, stats) for arg in expr.args])
    if isinstance(expr, IndexExpr):
        return IndexExpr(_fold_expr(expr.base, stats), _fold_expr(expr.index, stats))
    if isinstance(expr, LengthExpr):
        value = _fold_expr(expr.value, stats)
        if isinstance(value, TableExpr):
            stats.constants_folded += 1
            return Literal(len(value.items))
        if isinstance(value, Literal) and isinstance(value.value, str):
            stats.constants_folded += 1
            return Literal(len(value.value))
        return LengthExpr(value)
    if isinstance(expr, TableExpr):
        return TableExpr([_fold_expr(item, stats) for item in expr.items])
    return expr


def _fold_binary(op: str, left: Expr, right: Expr) -> Any:
    if not isinstance(left, Literal) or not isinstance(right, Literal):
        return None
    a = left.value
    b = right.value
    if op in {"+", "-", "*", "/", "%"}:
        if isinstance(a, bool) or isinstance(b, bool):
            return None
        if not isinstance(a, (int, float)) or not isinstance(b, (int, float)):
            return None
        if op == "/" and b == 0:
            return None
        if op == "%" and b == 0:
            return None
        try:
            if op == "+":
                return a + b
            if op == "-":
                return a - b
            if op == "*":
                return a * b
            if op == "/":
                return a / b
            return a - math.floor(a / b) * b
        except (ArithmeticError, ValueError):
            return None
    if op in {"<", ">", "=="}:
        if isinstance(a, bool) or isinstance(b, bool):
            return None
        if isinstance(a, (int, float)) and isinstance(b, (int, float)):
            if op == "<":
                return a < b
            if op == ">":
                return a > b
            return a == b
        return None
    if op == "..":
        if isinstance(a, bool) or isinstance(b, bool):
            return None
        if isinstance(a, (str, int, float)) and isinstance(b, (str, int, float)):
            return scratch_string(a) + scratch_string(b)
        return None
    if op == "and":
        if isinstance(a, bool) and isinstance(b, bool):
            return a and b
        return None
    if op == "or":
        if isinstance(a, bool) and isinstance(b, bool):
            return a or b
        return None
    return None


def _fold_call(name: str, args: list[Expr]) -> Any:
    values = [arg.value if isinstance(arg, Literal) else None for arg in args]
    if name == "round" and len(args) == 1 and isinstance(args[0], Literal):
        value = values[0]
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            return scratch_round(value)
    if name == "length" and len(args) == 1 and isinstance(values[0], str):
        return len(values[0])
    if name == "letter_of" and len(args) == 2 and isinstance(args[0], Literal):
        index = values[0]
        text = values[1]
        if isinstance(index, (int, float)) and isinstance(text, str):
            position = int(index)
            if 1 <= position <= len(text):
                return text[position - 1]
            return ""
    if name == "join" and len(args) == 2:
        if all(
            isinstance(value, (str, int, float)) and not isinstance(value, bool)
            for value in values
        ):
            return scratch_string(values[0]) + scratch_string(values[1])
    if name == "mathop" and len(args) == 2 and isinstance(values[0], str):
        return _fold_mathop(values[0], values[1])
    if name == "bool" and len(args) == 1 and isinstance(args[0], Literal):
        return _truthy(values[0])
    return None


def _fold_mathop(operator: str, value: Any) -> Any:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        if operator == "abs":
            return abs(value)
        if operator == "floor":
            return math.floor(value)
        if operator == "ceiling":
            return math.ceil(value)
        if operator == "sqrt":
            return math.sqrt(value)
        if operator == "sin":
            return math.sin(math.radians(value))
        if operator == "cos":
            return math.cos(math.radians(value))
        if operator == "tan":
            return math.tan(math.radians(value))
        if operator == "asin":
            return math.degrees(math.asin(value))
        if operator == "acos":
            return math.degrees(math.acos(value))
        if operator == "atan":
            return math.degrees(math.atan(value))
        if operator == "ln":
            return math.log(value)
        if operator == "log":
            return math.log10(value)
        if operator == "e ^":
            return math.exp(value)
        if operator == "10 ^":
            return 10**value
    except (ArithmeticError, ValueError):
        return None
    return None


def _truthy(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0 and not (isinstance(value, float) and math.isnan(value))
    if isinstance(value, str):
        return value not in ("", "0") and value.lower() != "false"
    return bool(value)


# ---------------------------------------------------------------------------
# Purity analysis for optional (timing-changing) computation-loop vectorization
# ---------------------------------------------------------------------------

PURE_LIST_CALLS = {"list_set", "list_insert", "list_remove"}
SENSING_CALLS = {
    "answer",
    "key_pressed",
    "mouse_down",
    "mouse_x",
    "mouse_y",
    "timer",
    "loudness",
    "current",
    "days_since_2000",
    "username",
}


def _is_pure_expr(expr: Expr) -> bool:
    if isinstance(expr, (Literal, HexNumber, VarExpr, ListExpr, PropExpr, ParamRef)):
        return True
    if isinstance(expr, IndexExpr):
        return _is_pure_expr(expr.base) and _is_pure_expr(expr.index)
    if isinstance(expr, LengthExpr):
        return _is_pure_expr(expr.value)
    if isinstance(expr, TableExpr):
        return all(_is_pure_expr(item) for item in expr.items)
    if isinstance(expr, BinaryExpr):
        return _is_pure_expr(expr.left) and _is_pure_expr(expr.right)
    if isinstance(expr, UnaryExpr):
        return _is_pure_expr(expr.value)
    if isinstance(expr, BoolExpr):
        return _is_pure_expr(expr.value)
    if isinstance(expr, TableCallExpr):
        return all(_is_pure_expr(arg) for arg in expr.args)
    if isinstance(expr, CallExpr):
        if expr.name in SENSING_CALLS:
            return False
        return all(_is_pure_expr(arg) for arg in expr.args)
    return False


def _is_pure_stmt(statement: Stmt) -> bool:
    if isinstance(statement, (SetVarStmt, ChangeVarStmt)):
        return _is_pure_expr(statement.value)
    if isinstance(statement, AssignStmt):
        if isinstance(statement.target, PropExpr):
            return False
        return _is_pure_expr(statement.target) and _is_pure_expr(statement.value)
    if isinstance(statement, TableCallStmt):
        return all(_is_pure_expr(arg) for arg in statement.args)
    if isinstance(statement, CallStmt):
        return statement.name in PURE_LIST_CALLS and all(
            _is_pure_expr(arg) for arg in statement.args
        )
    if isinstance(statement, IfStmt):
        return (
            _is_pure_expr(statement.condition)
            and all(_is_pure_stmt(item) for item in statement.body)
            and all(_is_pure_stmt(item) for item in statement.orelse)
        )
    if isinstance(statement, RepeatStmt):
        return _is_pure_expr(statement.count) and all(
            _is_pure_stmt(item) for item in statement.body
        )
    if isinstance(statement, (WhileStmt, RepeatUntilStmt)):
        return _is_pure_expr(statement.condition) and all(
            _is_pure_stmt(item) for item in statement.body
        )
    if isinstance(statement, ForEachStmt):
        if statement.list_expr is not None and not _is_pure_expr(statement.list_expr):
            return False
        if statement.count_expr is not None and not _is_pure_expr(statement.count_expr):
            return False
        return all(_is_pure_stmt(item) for item in statement.body)
    return False


def _is_pure_loop_body(body: list[Stmt]) -> bool:
    return all(_is_pure_stmt(statement) for statement in body)


# ---------------------------------------------------------------------------
# Emitter
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class EmitContext:
    receiver: str = "self"
    stage_script: bool = False
    opt: int = 3
    vectorize: bool = False
    in_warp: bool = False
    numeric_locals: frozenset[str] = frozenset()
    numeric_globals: frozenset[str] = frozenset()
    proc_numeric: frozenset[tuple[str, str]] = frozenset()


def _pad(depth: int) -> str:
    return "  " * depth


def _field_access(base: str, name: str) -> str:
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) and name not in LUA_KEYWORDS:
        return f"{base}.{name}"
    return f"{base}[{lua_string(name)}]"


def _var_text(ctx: EmitContext, owner: str, name: str) -> str:
    if owner == "local":
        base = ctx.receiver
    else:
        base = "stage" if ctx.stage_script else "scratch.stage"
    return _field_access(f"{base}.vars", name)


def _list_text(ctx: EmitContext, owner: str, name: str) -> str:
    if owner == "local":
        base = ctx.receiver
    else:
        base = "stage" if ctx.stage_script else "scratch.stage"
    return _field_access(f"{base}.lists", name)


_NUMERIC_LITERAL = re.compile(r"[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?")


def _js_number(text: str) -> float | None:
    """The numeric strings Scratch accepts (a conservative decimal subset)."""
    stripped = text.strip()
    if not stripped:
        return 0.0
    if _NUMERIC_LITERAL.fullmatch(stripped):
        return float(stripped)
    return None


def _var_base(ctx: EmitContext, owner: str) -> str:
    if owner == "local":
        return ctx.receiver
    return "stage" if ctx.stage_script else "scratch.stage"


def _var_num_text(ctx: EmitContext, owner: str, name: str) -> str:
    return _field_access(f"{_var_base(ctx, owner)}.n", name)


def _var_str_text(ctx: EmitContext, owner: str, name: str) -> str:
    return _field_access(f"{_var_base(ctx, owner)}.s", name)


def _var_owner_text(ctx: EmitContext, owner: str) -> str:
    return _var_base(ctx, owner)


def _var_is_numeric(expr: VarExpr, ctx: EmitContext) -> bool:
    if (expr.owner, expr.name) in ctx.proc_numeric:
        return True
    known = ctx.numeric_locals if expr.owner == "local" else ctx.numeric_globals
    return expr.name in known


def _num_form_is_number(expr: Expr) -> bool:
    """True when the numeric form of expr yields a number without coercion."""
    if isinstance(expr, VarExpr):
        return True
    if static_type(expr) == "number":
        return True
    if isinstance(expr, Literal) and isinstance(expr.value, str):
        return _js_number(expr.value) is not None
    if isinstance(expr, ParamRef):
        return expr.type == "number"
    if isinstance(expr, MethodCallExpr):
        return expr.method in NUMERIC_METHODS
    return False


def _cmp_class(expr: Expr, ctx: EmitContext) -> str:
    """\"num\", \"str\", or \"dyn\" for the comparison mode rule (SPEC 3.0.1)."""
    kind = static_type(expr)
    if kind == "number":
        return "num"
    if kind == "boolean":
        return "str"
    if kind == "string":
        if isinstance(expr, Literal):
            return "num" if _js_number(expr.value) is not None else "str"
        return "dyn"
    if isinstance(expr, VarExpr):
        return "num" if _var_is_numeric(expr, ctx) else "dyn"
    if isinstance(expr, ParamRef):
        return "num" if expr.type == "number" else "dyn"
    if isinstance(expr, MethodCallExpr):
        return "num" if expr.method in NUMERIC_METHODS else "dyn"
    return "dyn"


def _num_operand_text(expr: Expr, ctx: EmitContext, parent: int) -> str:
    if isinstance(expr, VarExpr):
        return emit_expr(expr, ctx, parent, "num")
    if static_type(expr) == "boolean":
        return f"({emit_expr(expr, ctx)} and 1 or 0)"
    if isinstance(expr, Literal) and isinstance(expr.value, str):
        number = _js_number(expr.value)
        if number is not None:
            return lua_value(number)
        return f"scratch.num({lua_value(expr.value)})"
    if _num_form_is_number(expr):
        return emit_expr(expr, ctx, parent, "num")
    return f"scratch.num({emit_expr(expr, ctx)})"


def _str_operand_text(expr: Expr, ctx: EmitContext, parent: int) -> str:
    if isinstance(expr, VarExpr):
        return emit_expr(expr, ctx, parent, "str")
    if isinstance(expr, Literal) and isinstance(expr.value, str):
        return lua_string(expr.value.lower())
    return f"string.lower(tostring({emit_expr(expr, ctx)}))"


def _emit_comparison(
    op: str, left: Expr, right: Expr, ctx: EmitContext, parent: int
) -> str:
    left_class = _cmp_class(left, ctx)
    right_class = _cmp_class(right, ctx)
    precedence = BINARY_PRECEDENCE[op]
    if (left_class == "num") != (right_class == "num") and not (
        left_class == "str" or right_class == "str"
    ):
        # One side statically numeric, the other runtime-unknown: Scratch
        # decides between its numeric and string rules at runtime, so keep
        # the exact helper form (the one genuine-coercion case).
        helper = {"==": "eq", "~=": "not_eq", "<": "lt", ">": "gt", "<=": "le", ">=": "ge"}[op]
        return f"scratch.{helper}({emit_expr(left, ctx)}, {emit_expr(right, ctx)})"
    if (
        left_class == "str"
        or right_class == "str"
        or (left_class != "num" and right_class != "num")
    ):
        lhs = _str_operand_text(left, ctx, precedence + 1)
        rhs = _str_operand_text(right, ctx, precedence + 1)
    else:
        lhs = _num_operand_text(left, ctx, precedence + 1)
        rhs = _num_operand_text(right, ctx, precedence + 1)
    text = f"{lhs} {op} {rhs}"
    if precedence < parent:
        return f"({text})"
    return text


_COMPARE_CALL_OPS = {"eq": "==", "not_eq": "~=", "lt": "<", "gt": ">", "le": "<=", "ge": ">="}

_MATHOP_FOLDS = {
    "abs": "math.abs",
    "floor": "math.floor",
    "ceiling": "math.ceil",
    "sqrt": "math.sqrt",
    "ln": "math.log",
}


def _emit_mathop(operator: str, operand: Expr, ctx: EmitContext) -> str | None:
    op = operator.strip().lower()
    if op in _MATHOP_FOLDS:
        return f"{_MATHOP_FOLDS[op]}({_num_operand_text(operand, ctx, 0)})"
    if op == "log":
        return f"math.log({_num_operand_text(operand, ctx, 0)}, 10)"
    if op == "e ^":
        return f"math.exp({_num_operand_text(operand, ctx, 0)})"
    if op == "10 ^":
        return f"10 ^ ({_num_operand_text(operand, ctx, 0)})"
    if op in ("sin", "cos", "tan", "asin", "acos", "atan"):
        return f"scratch.{op}({emit_expr(operand, ctx)})"
    return None


def _method_text(ctx: EmitContext, method: str, args: list[str]) -> str:
    joined = ", ".join(args)
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", method) and method not in LUA_KEYWORDS:
        return f"{ctx.receiver}:{method}({joined})"
    if joined:
        return f"{ctx.receiver}[{lua_string(method)}]({ctx.receiver}, {joined})"
    return f"{ctx.receiver}[{lua_string(method)}]({ctx.receiver})"


def _emit_broadcasts(broadcasts: list[Broadcast], depth: int) -> list[str]:
    pad = _pad(depth)
    if not broadcasts:
        return [pad + "broadcasts = {},"]
    entries = [lua_string(broadcast.name) for broadcast in broadcasts]
    inline = pad + "broadcasts = { " + ", ".join(entries) + " },"
    if len(inline) <= 100:
        return [inline]
    lines = [pad + "broadcasts = {"]
    for entry in entries:
        lines.append(pad + "  " + entry + ",")
    lines.append(pad + "},")
    return lines


def _emit_costumes(
    costumes: list[Costume], depth: int, asset_dir: str | None = None
) -> list[str]:
    pad = _pad(depth)
    if not costumes:
        return [pad + "costumes = {},"]
    lines = [pad + "costumes = {"]
    for costume in costumes:
        fields = [
            f"resolution = {lua_number(costume.resolution)}",
            f"cx = {lua_number(costume.cx)}",
            f"cy = {lua_number(costume.cy)}",
        ]
        if costume.w is not None:
            fields.append(f"w = {lua_number(costume.w)}")
        if costume.h is not None:
            fields.append(f"h = {lua_number(costume.h)}")
        asset = costume.md5ext
        if asset_dir and asset:
            asset = f"{asset_dir}/{asset}"
        lines.append(
            f"{pad}  {{ name = {lua_string(costume.name)}, "
            f"asset = {lua_string(asset)},"
        )
        lines.append(f"{pad}    " + ", ".join(fields) + " },")
    lines.append(pad + "},")
    return lines


def _emit_sounds(
    sounds: list[Sound], depth: int, asset_dir: str | None = None
) -> list[str]:
    pad = _pad(depth)
    if not sounds:
        return [pad + "sounds = {},"]
    lines = [pad + "sounds = {"]
    for sound in sounds:
        asset = sound.md5ext
        if asset_dir and asset:
            asset = f"{asset_dir}/{asset}"
        lines.append(
            f"{pad}  {{ name = {lua_string(sound.name)}, "
            f"asset = {lua_string(asset)},"
        )
        lines.append(
            f"{pad}    rate = {lua_number(sound.rate)}, "
            f"samples = {lua_number(sound.samples)}, "
            f"format = {lua_string(sound.format)} }},"
        )
    lines.append(pad + "},")
    return lines


SCRIPT_LINE_CAP = 1000
DATA_LIST_ITEMS = 64
DATA_STRING_BYTES = 1024
DATA_LITERAL_LINES = 200

_DATA_FILES: list[tuple[str, list[str]]] = []
_DATA_NAMES: set[str] = set()
_DATA_TEXT: dict[str, str] = {}


def _reset_data_files() -> None:
    _DATA_FILES.clear()
    _DATA_NAMES.clear()
    _DATA_TEXT.clear()


def _add_data(base: str, lines: list[str]) -> str:
    text = "\n".join(lines)
    existing = _DATA_TEXT.get(text)
    if existing is not None:
        return existing
    name = unique_identifier(sanitize_identifier(base, "data"), _DATA_NAMES)
    _DATA_TEXT[text] = name
    _DATA_FILES.append((name, lines))
    return name


def _data_require(base: str, lines: list[str]) -> str:
    return 'require("data.' + _add_data(base, lines) + '")'


def _list_lines(values: list[Any]) -> list[str]:
    lines = ["return {"]
    for value in values:
        lines.append("  " + lua_value(value) + ",")
    lines.append("}")
    return lines


def _string_lines(value: str) -> list[str]:
    return ["return " + lua_string(value)]


def _list_needs_data(values: list[Any]) -> bool:
    if len(values) >= DATA_LIST_ITEMS:
        return True
    return len(_list_lines(values)) > DATA_LITERAL_LINES


def _string_needs_data(value: str) -> bool:
    return len(value) >= DATA_STRING_BYTES


def _variable_entry(variable: Variable) -> str:
    key = lua_key(variable.lua_name or variable.name)
    value = variable.value
    if isinstance(value, str) and _string_needs_data(value):
        return key + " = " + _data_require(
            variable.lua_name or variable.name, _string_lines(value)
        )
    return key + " = " + lua_value(value)


def _variable_groups(variables: list[Variable], depth: int) -> list[list[str]]:
    pad = _pad(depth)
    return [[pad + _variable_entry(variable) + ","] for variable in variables]


def _emit_variables(variables: list[Variable], depth: int) -> list[str]:
    pad = _pad(depth)
    if not variables:
        return [pad + "variables = {},"]
    entries = [_variable_entry(variable) for variable in variables]
    inline = pad + "variables = { " + ", ".join(entries) + " },"
    if len(inline) <= 100 and all("\n" not in entry for entry in entries):
        return [inline]
    lines = [pad + "variables = {"]
    for group in _variable_groups(variables, depth + 1):
        lines.extend(group)
    lines.append(pad + "},")
    return lines


def _list_groups(lists: list[ListVariable], depth: int) -> list[list[str]]:
    pad = _pad(depth)
    groups: list[list[str]] = []
    for item in lists:
        item_name = item.lua_name or item.name
        key = lua_key(item_name)
        if _list_needs_data(item.items):
            groups.append([pad + key + " = " + _data_require(item_name, _list_lines(item.items)) + ","])
            continue
        entries = [lua_value(value) for value in item.items]
        inline = "{ " + ", ".join(entries) + " }" if entries else "{}"
        single = pad + key + " = " + inline + ","
        if len(single) <= 100 and all("\n" not in entry for entry in entries):
            groups.append([single])
            continue
        lines = [pad + key + " = {"]
        for entry in entries:
            lines.append(pad + "  " + entry + ",")
        lines.append(pad + "},")
        groups.append(lines)
    return groups


def _emit_lists(lists: list[ListVariable], depth: int) -> list[str]:
    pad = _pad(depth)
    if not lists:
        return [pad + "lists = {},"]
    lines = [pad + "lists = {"]
    for group in _list_groups(lists, depth + 1):
        lines.extend(group)
    lines.append(pad + "},")
    return lines


def _emit_params(params: list[Param], depth: int) -> list[str]:
    pad = _pad(depth)
    if not params:
        return [pad + "params = {},"]
    entries = [
        f"{{ name = {lua_string(param.name)}, type = {lua_string(param.type)}, "
        f"default = {lua_string(param.default)} }}"
        for param in params
    ]
    inline = pad + "params = { " + ", ".join(entries) + " },"
    if len(inline) <= 100:
        return [inline]
    lines = [pad + "params = {"]
    for entry in entries:
        lines.append(pad + "  " + entry + ",")
    lines.append(pad + "},")
    return lines


def _emit_procedure_groups(
    procedures: list[Procedure],
    depth: int,
    opt: int = 3,
    vectorize: bool = False,
    numeric_locals: frozenset[str] = frozenset(),
    numeric_globals: frozenset[str] = frozenset(),
) -> list[list[str]]:
    pad = _pad(depth)
    ctx = EmitContext(
        "self", False, opt, vectorize, False, numeric_locals, numeric_globals
    )
    groups: list[list[str]] = []
    for procedure in procedures:
        proc_ctx = EmitContext(
            "self",
            False,
            opt,
            vectorize,
            False,
            numeric_locals,
            numeric_globals,
            _proc_numeric_vars(procedure.body, ctx),
        )
        lines = [pad + procedure.key + " = {"]
        lines.append(pad + "  proccode = " + lua_string(procedure.proccode) + ",")
        lines.extend(_emit_params(procedure.params, depth + 1))
        lines.append(pad + "  warp = " + ("true" if procedure.warp else "false") + ",")
        signature = ", ".join(["self", *(param.lua_name for param in procedure.params)])
        lines.append(pad + "  body = function(" + signature + ")")
        lines.extend(
            _emit_body(procedure.body, depth + 2, proc_ctx, in_warp=procedure.warp)
        )
        lines.append(pad + "  end,")
        lines.append(pad + "},")
        groups.append(lines)
    return groups


def _emit_procedures(
    procedures: list[Procedure],
    depth: int,
    opt: int = 3,
    vectorize: bool = False,
    numeric_locals: frozenset[str] = frozenset(),
    numeric_globals: frozenset[str] = frozenset(),
) -> list[str]:
    pad = _pad(depth)
    if not procedures:
        return [pad + "procedures = {},"]
    lines = [pad + "procedures = {"]
    for group in _emit_procedure_groups(
        procedures, depth + 1, opt, vectorize, numeric_locals, numeric_globals
    ):
        lines.extend(group)
    lines.append(pad + "},")
    return lines


def _emit_script(script: Script, depth: int, ctx: EmitContext) -> list[str]:
    pad = _pad(depth)
    script_ctx = EmitContext(
        ctx.receiver,
        ctx.stage_script,
        ctx.opt,
        ctx.vectorize,
        ctx.in_warp,
        ctx.numeric_locals,
        ctx.numeric_globals,
        _proc_numeric_vars(script.body, ctx),
    )
    args = [emit_expr(arg, script_ctx) for arg in script.args]
    prefix = "".join(argument + ", " for argument in args)
    lines = [f"{pad}scratch.{script.hat}({prefix}function({script_ctx.receiver})"]
    lines.extend(_emit_body(script.body, depth + 1, script_ctx))
    lines.append(pad + "end),")
    return lines


def _emit_scripts(scripts: list[Script], depth: int, ctx: EmitContext) -> list[str]:
    pad = _pad(depth)
    if not scripts:
        return [pad + "scripts = {},"]
    lines = [pad + "scripts = {"]
    for script in scripts:
        lines.extend(_emit_script(script, depth + 1, ctx))
    lines.append(pad + "},")
    return lines


HAT_GROUP = {
    "when_green_flag": "green_flag",
    "when_key_pressed": "keys",
    "when_this_sprite_clicked": "clicked",
    "when_stage_clicked": "stage_clicked",
    "when_backdrop_switches_to": "backdrop",
    "when_greater_than": "greater_than",
    "when_cloned": "cloned",
}


def _group_name(script: Script) -> str:
    if script.hat == "when_broadcast":
        name = script.args[0] if script.args else None
        text = name.value if isinstance(name, Literal) and isinstance(name.value, str) else ""
        return sanitize_identifier("broadcast_" + text, "broadcast")
    return HAT_GROUP.get(script.hat) or sanitize_identifier(script.hat, "script")


def _group_scripts(scripts: list[Script]) -> list[tuple[str, list[Script]]]:
    groups: dict[str, list[Script]] = {}
    order: list[str] = []
    for script in scripts:
        name = _group_name(script)
        if name not in groups:
            groups[name] = []
            order.append(name)
        groups[name].append(script)
    return [(name, groups[name]) for name in order]


def _emit_body_groups(body: list[Stmt], depth: int, ctx: EmitContext) -> list[list[str]]:
    return [_emit_stmt(statement, depth, ctx) for statement in body]


def _split_script_files(
    script: Script,
    cap: int,
    ctx: EmitContext,
    module_path: str,
    prefix: str,
    used_stems: set[str],
    group_name: str,
) -> tuple[list[tuple[str, list[str]]], list[str]]:
    """A script too long for one file: the hat in one file, the body in parts.

    Each part is its own module returning a function. A plain Lua call neither
    yields nor starts a new Scratch thread, so the thread, the yield points and
    the statement order are preserved, and every file stays under the cap.
    """

    receiver = ctx.receiver
    budget = cap - 12
    parts: list[list[str]] = []
    current: list[str] = []
    count = 0
    for lines in _emit_body_groups(script.body, 1, ctx):
        if count > 0 and count + len(lines) > budget:
            parts.append(current)
            current = []
            count = 0
        current.extend(lines)
        count += len(lines)
    if current:
        parts.append(current)

    files: list[tuple[str, list[str]]] = []
    names: list[str] = []
    part_names: list[str] = []
    for index, part in enumerate(parts, start=1):
        stem = unique_filename(f"{group_name}_part_{index}", used_stems)
        lines = [
            "-- Generated by scratch2lua.",
            'local scratch = require("scratch")',
            "",
            f"return function({receiver})",
        ]
        lines.extend(part)
        lines.append("end")
        files.append((f"{module_path}/{stem}.lua", lines))
        part_names.append(f"{prefix}.{stem}")

    stem = unique_filename(group_name, used_stems)
    lines = ["-- Generated by scratch2lua.", 'local scratch = require("scratch")']
    for index, name in enumerate(part_names, start=1):
        lines.append(f'local part_{index} = require("{name}")')
    lines.append("")
    args = [emit_expr(arg, ctx) for arg in script.args]
    arg_prefix = "".join(argument + ", " for argument in args)
    lines.append("return {")
    lines.append(f"  scratch.{script.hat}({arg_prefix}function({receiver})")
    for index in range(1, len(part_names) + 1):
        lines.append(f"    part_{index}({receiver})")
    lines.append("  end),")
    lines.append("}")
    files.append((f"{module_path}/{stem}.lua", lines))
    names.append(f"{prefix}.{stem}")
    return files, names


def _pack_scripts(
    scripts: list[Script],
    cap: int,
    ctx: EmitContext,
    module_path: str,
    prefix: str,
    used_stems: set[str],
    group_name: str,
) -> tuple[list[tuple[str, list[str]]], list[str]]:
    files: list[tuple[str, list[str]]] = []
    names: list[str] = []
    current: list[str] = []
    count = 0

    def flush() -> None:
        nonlocal current, count
        if current:
            stem = unique_filename(group_name, used_stems)
            files.append((f"{module_path}/{stem}.lua", _module_lines(current)))
            names.append(f"{prefix}.{stem}")
            current = []
            count = 0

    for script in scripts:
        lines = _emit_script(script, 1, ctx)
        if len(lines) > cap:
            flush()
            part_files, part_names = _split_script_files(
                script, cap, ctx, module_path, prefix, used_stems, group_name
            )
            files.extend(part_files)
            names.extend(part_names)
        elif count > 0 and count + len(lines) > cap:
            flush()
            current = list(lines)
            count = len(lines)
        else:
            current.extend(lines)
            count += len(lines)
    flush()
    return files, names


MODULE_HEADER = [
    "-- Generated by scratch2lua.",
    'local scratch = require("scratch")',
    "",
    "return {",
]


def _module_lines(body: list[str]) -> list[str]:
    return [*MODULE_HEADER, *body, "}"]


def _pack_groups(groups: list[list[str]], cap: int) -> list[list[str]]:
    files: list[list[str]] = []
    current: list[str] = []
    count = 0
    for lines in groups:
        if count > 0 and count + len(lines) > cap:
            files.append(current)
            current = []
            count = 0
        current.extend(lines)
        count += len(lines)
    if current:
        files.append(current)
    return files


def _require_field(field: str, helper: str, names: list[str], depth: int) -> list[str]:
    pad = _pad(depth)
    if not names:
        return [pad + field + " = {},"]
    if len(names) == 1:
        return [pad + field + ' = require("' + names[0] + '"),']
    lines = [pad + field + " = scratch." + helper + "{"]
    for name in names:
        lines.append(pad + '  "' + name + '",')
    lines.append(pad + "},")
    return lines


def _emit_target_scalars(target: Target, depth: int) -> list[str]:
    pad = _pad(depth)
    lines: list[str] = []
    if target.is_stage:
        lines.append(pad + f"current_costume = {lua_number(target.current_costume)},")
        lines.append(pad + f"volume = {lua_number(target.volume)},")
        lines.append(pad + f"tempo = {lua_number(target.tempo)},")
    else:
        lines.append(pad + "name = " + lua_string(target.name) + ",")
        lines.append(
            pad + f"x = {lua_number(target.x)}, y = {lua_number(target.y)}, "
            f"direction = {lua_number(target.direction)}, size = {lua_number(target.size)},"
        )
        lines.append(
            pad + f"visible = {'true' if target.visible else 'false'}, "
            f"draggable = {'true' if target.draggable else 'false'},"
        )
        lines.append(pad + "rotation_style = " + lua_string(target.rotation_style) + ",")
        lines.append(pad + f"layer_order = {lua_number(target.layer_order)},")
        lines.append(pad + f"current_costume = {lua_number(target.current_costume)},")
        lines.append(pad + f"volume = {lua_number(target.volume)},")
    return lines


def _emit_target_assets(target: Target, depth: int) -> list[str]:
    lines: list[str] = []
    lines.extend(_emit_costumes(target.costumes, depth, target.asset_dir))
    lines.extend(_emit_sounds(target.sounds, depth, target.asset_dir))
    return lines


def _module_name(module_path: str) -> str:
    return module_path.replace("/", ".")


def _emit_target_files(
    target: Target,
    module_path: str,
    opt: int = 3,
    vectorize: bool = False,
    numeric_locals: frozenset[str] = frozenset(),
    numeric_globals: frozenset[str] = frozenset(),
) -> list[tuple[str, list[str]]]:
    """One target as `<module_path>.lua` plus modules under `<module_path>/`."""

    ctx = EmitContext(
        "stage" if target.is_stage else "self",
        target.is_stage,
        opt,
        vectorize,
        False,
        numeric_locals,
        numeric_globals,
    )
    prefix = _module_name(module_path)
    files: list[tuple[str, list[str]]] = []

    scalars = _emit_target_scalars(target, 1)
    assets = _emit_target_assets(target, 1)
    variables = _emit_variables(target.variables, 1)
    lists = _emit_lists(target.lists, 1)
    procedures = _emit_procedures(
        target.procedures, 1, opt, vectorize, numeric_locals, numeric_globals
    )
    scripts = _emit_scripts(target.scripts, 1, ctx)

    inline = [*scalars, *assets, *variables, *lists, *procedures, *scripts]
    if 4 + len(inline) + 1 <= SCRIPT_LINE_CAP:
        files.append(
            (
                module_path + ".lua",
                [
                    "-- Generated by scratch2lua.",
                    'local scratch = require("scratch")',
                    "",
                    "return {",
                    *inline,
                    "}",
                ],
            )
        )
        return files

    procedure_names: list[str] = []
    used_stems: set[str] = set()
    packed_procedures = _pack_groups(
        _emit_procedure_groups(target.procedures, 1, opt, vectorize),
        SCRIPT_LINE_CAP - 5,
    )
    for index, body in enumerate(packed_procedures, start=1):
        base = "procedures" if len(packed_procedures) == 1 else f"procedures_{index}"
        stem = unique_filename(base, used_stems)
        files.append((f"{module_path}/{stem}.lua", _module_lines(body)))
        procedure_names.append(f"{prefix}.{stem}")

    script_names: list[str] = []
    for group_name, group_scripts in _group_scripts(target.scripts):
        packed, names = _pack_scripts(
            group_scripts,
            SCRIPT_LINE_CAP - 5,
            ctx,
            module_path,
            prefix,
            used_stems,
            group_name,
        )
        files.extend(packed)
        script_names.extend(names)

    header = [*scalars, *assets, *variables, *lists]
    refs = [
        *_require_field("procedures", "merge", procedure_names, 1),
        *_require_field("scripts", "scripts", script_names, 1),
    ]

    if 4 + len(header) + len(refs) + 1 > SCRIPT_LINE_CAP:
        variable_names: list[str] = []
        packed_variables = _pack_groups(
            _variable_groups(target.variables, 1), SCRIPT_LINE_CAP - 5
        )
        for index, body in enumerate(packed_variables, start=1):
            base = "variables" if len(packed_variables) == 1 else f"variables_{index}"
            stem = unique_filename(base, used_stems)
            files.append((f"{module_path}/{stem}.lua", _module_lines(body)))
            variable_names.append(f"{prefix}.{stem}")
        list_names: list[str] = []
        packed_lists = _pack_groups(_list_groups(target.lists, 1), SCRIPT_LINE_CAP - 5)
        for index, body in enumerate(packed_lists, start=1):
            base = "lists" if len(packed_lists) == 1 else f"lists_{index}"
            stem = unique_filename(base, used_stems)
            files.append((f"{module_path}/{stem}.lua", _module_lines(body)))
            list_names.append(f"{prefix}.{stem}")
        header = [
            *scalars,
            *assets,
            *_require_field("variables", "merge", variable_names, 1),
            *_require_field("lists", "merge", list_names, 1),
        ]

    files.append(
        (
            module_path + ".lua",
            [
                "-- Generated by scratch2lua.",
                'local scratch = require("scratch")',
                "",
                "return {",
                *header,
                *refs,
                "}",
            ],
        )
    )
    return files


def emit_project(
    project: ProjectIR, fps: int, opt: int = 3, vectorize: bool = False
) -> str:
    lines = [
        "-- Generated by scratch2lua.",
        'local scratch = require("scratch")',
        "",
        "return scratch.project{",
        f"  name = {lua_string(project.name)},",
        f"  fps = {lua_number(fps)},",
    ]
    lines.extend(_emit_broadcasts(project.broadcasts, 1))
    lines.append('  stage = require("stage"),')
    if project.sprites:
        lines.append("  sprites = {")
        for sprite in project.sprites:
            lines.append(f'    (require("sprites.{sprite.module}")),')
        lines.append("  },")
    else:
        lines.append("  sprites = {},")
    lines.append("}")
    return "\n".join(lines) + "\n"


def _emit_body(
    body: list[Stmt], depth: int, ctx: EmitContext, in_warp: bool | None = None
) -> list[str]:
    if in_warp is not None and in_warp != ctx.in_warp:
        ctx = EmitContext(
            ctx.receiver,
            ctx.stage_script,
            ctx.opt,
            ctx.vectorize,
            in_warp,
            ctx.numeric_locals,
            ctx.numeric_globals,
            ctx.proc_numeric,
        )
    lines: list[str] = []
    for statement in body:
        lines.extend(_emit_stmt(statement, depth, ctx))
    return lines


def _emit_loop_body(
    body: list[Stmt], depth: int, ctx: EmitContext, yield_: bool = True
) -> list[str]:
    lines = _emit_body(body, depth, ctx)
    # A "run without screen refresh" procedure runs to completion within one
    # frame; loop yields inside it would be inert (the runtime elides them),
    # so clean output omits them entirely.
    if yield_ and not ctx.in_warp:
        lines.append(_pad(depth) + "scratch.yield()")
    return lines


def _repeat_limit(expr: Expr, ctx: EmitContext) -> str:
    if isinstance(expr, Literal) and not isinstance(expr.value, bool):
        if isinstance(expr.value, int):
            return str(expr.value)
        if isinstance(expr.value, float):
            return str(scratch_round(expr.value))
    return f"scratch.round({emit_expr(expr, ctx)})"


def _emit_stmt(statement: Stmt, depth: int, ctx: EmitContext) -> list[str]:
    pad = _pad(depth)
    if isinstance(statement, CallStmt):
        args = ", ".join(emit_expr(arg, ctx) for arg in statement.args)
        return [pad + f"scratch.{statement.name}({args})"]
    if isinstance(statement, MethodCallStmt):
        args = [emit_expr(arg, ctx) for arg in statement.args]
        return [pad + _method_text(ctx, statement.method, args)]
    if isinstance(statement, TableCallStmt):
        args = ", ".join(emit_expr(arg, ctx) for arg in statement.args)
        return [pad + f"table.{statement.name}({args})"]
    if isinstance(statement, SetVarStmt):
        owner = _var_owner_text(ctx, statement.owner)
        name = lua_string(statement.name)
        return [pad + f"{owner}:set_var({name}, {emit_expr(statement.value, ctx)})"]
    if isinstance(statement, ChangeVarStmt):
        owner = _var_owner_text(ctx, statement.owner)
        name = lua_string(statement.name)
        value = emit_expr(
            BinaryExpr(
                "+",
                VarExpr(statement.owner, statement.name),
                statement.value,
            ),
            ctx,
            0,
            "num",
        )
        return [pad + f"{owner}:set_var({name}, {value})"]
    if isinstance(statement, AssignStmt):
        target = emit_expr(statement.target, ctx)
        return [pad + f"{target} = {emit_expr(statement.value, ctx)}"]
    if isinstance(statement, UnsupportedStmt):
        return [pad + f"scratch.unsupported({lua_string(statement.opcode)})"]
    if isinstance(statement, IfStmt):
        return _emit_if(statement, depth, ctx)
    if isinstance(statement, RepeatStmt):
        limit = _repeat_limit(statement.count, ctx)
        pure = ctx.vectorize and ctx.opt >= 3 and _is_pure_loop_body(statement.body)
        lines = [pad + f"for _ = 1, {limit} do"]
        lines.extend(_emit_loop_body(statement.body, depth + 1, ctx, yield_=not pure))
        lines.append(pad + "end")
        return lines
    if isinstance(statement, ForeverStmt):
        lines = [pad + "while true do"]
        lines.extend(_emit_loop_body(statement.body, depth + 1, ctx))
        lines.append(pad + "end")
        return lines
    if isinstance(statement, RepeatUntilStmt):
        pure = ctx.vectorize and ctx.opt >= 3 and _is_pure_loop_body(statement.body)
        lines = [pad + f"while not ({emit_expr(statement.condition, ctx)}) do"]
        lines.extend(_emit_loop_body(statement.body, depth + 1, ctx, yield_=not pure))
        lines.append(pad + "end")
        return lines
    if isinstance(statement, WhileStmt):
        pure = ctx.vectorize and ctx.opt >= 3 and _is_pure_loop_body(statement.body)
        lines = [pad + f"while {emit_expr(statement.condition, ctx)} do"]
        lines.extend(_emit_loop_body(statement.body, depth + 1, ctx, yield_=not pure))
        lines.append(pad + "end")
        return lines
    if isinstance(statement, WaitUntilStmt):
        lines = [
            pad + f"while not ({emit_expr(statement.condition, ctx)}) do",
            pad + "  scratch.yield()",
            pad + "end",
        ]
        return lines
    if isinstance(statement, ForEachStmt):
        target = _var_owner_text(ctx, statement.variable_owner)
        name = lua_string(statement.variable)
        if statement.list_expr is not None:
            list_text = emit_expr(statement.list_expr, ctx)
            lines = [pad + f"for i = 1, #{list_text} do"]
            lines.append(pad + f"  {target}:set_var({name}, {list_text}[i])")
        else:
            count = _repeat_limit(statement.count_expr or Literal(0), ctx)
            lines = [pad + f"for i = 1, {count} do"]
            lines.append(pad + f"  {target}:set_var({name}, i)")
        lines.extend(_emit_loop_body(statement.body, depth + 1, ctx))
        lines.append(pad + "end")
        return lines
    if isinstance(statement, CallProcStmt):
        args = [emit_expr(arg, ctx) for arg in statement.args]
        return [pad + _method_text(ctx, statement.key, args)]
    return [pad + f"scratch.unsupported({lua_string(type(statement).__name__)})"]


def _emit_if(statement: IfStmt, depth: int, ctx: EmitContext) -> list[str]:
    pad = _pad(depth)
    branches: list[tuple[Expr, list[Stmt]]] = [(statement.condition, statement.body)]
    orelse = statement.orelse
    while len(orelse) == 1 and isinstance(orelse[0], IfStmt):
        nested = orelse[0]
        branches.append((nested.condition, nested.body))
        orelse = nested.orelse
    lines = [pad + f"if {emit_expr(branches[0][0], ctx)} then"]
    lines.extend(_emit_body(branches[0][1], depth + 1, ctx))
    for condition, body in branches[1:]:
        lines.append(pad + f"elseif {emit_expr(condition, ctx)} then")
        lines.extend(_emit_body(body, depth + 1, ctx))
    if orelse:
        lines.append(pad + "else")
        lines.extend(_emit_body(orelse, depth + 1, ctx))
    lines.append(pad + "end")
    return lines


def emit_expr(expr: Expr, ctx: EmitContext, parent: int = 0, form: str = "auto") -> str:
    if isinstance(expr, Literal):
        if form == "num" and isinstance(expr.value, str):
            number = _js_number(expr.value)
            if number is not None:
                return lua_value(number)
        return lua_value(expr.value)
    if isinstance(expr, HexNumber):
        return f"0x{expr.value:06X}"
    if isinstance(expr, VarExpr):
        if form == "num":
            return _var_num_text(ctx, expr.owner, expr.name)
        if form == "str":
            return _var_str_text(ctx, expr.owner, expr.name)
        return _var_text(ctx, expr.owner, expr.name)
    if isinstance(expr, ListExpr):
        return _list_text(ctx, expr.owner, expr.name)
    if isinstance(expr, PropExpr):
        return _field_access(ctx.receiver, expr.name)
    if isinstance(expr, IndexExpr):
        base = emit_expr(expr.base, ctx, 8)
        index = emit_expr(expr.index, ctx)
        return f"{base}[{index}]"
    if isinstance(expr, CoalesceExpr):
        left = emit_expr(expr.left, ctx)
        right = emit_expr(expr.right, ctx)
        return f"({left} or {right})"
    if isinstance(expr, LengthExpr):
        return f"#{emit_expr(expr.value, ctx, 8)}"
    if isinstance(expr, TableExpr):
        return (
            "{ " + ", ".join(emit_expr(item, ctx) for item in expr.items) + " }"
            if expr.items
            else "{}"
        )
    if isinstance(expr, BinaryExpr):
        left_type = static_type(expr.left)
        right_type = static_type(expr.right)
        if expr.op in ARITHMETIC_HELPERS:
            precedence = BINARY_PRECEDENCE[expr.op]
            adjust = 1 if expr.op in NON_ASSOCIATIVE_RIGHT else 0
            left = _num_operand_text(expr.left, ctx, precedence + adjust)
            right = _num_operand_text(expr.right, ctx, precedence + adjust)
            text = f"{left} {expr.op} {right}"
            if precedence < parent:
                return f"({text})"
            return text
        elif expr.op in COMPARISON_HELPERS:
            if not (left_type == "number" and right_type == "number"):
                return (
                    f"scratch.{COMPARISON_HELPERS[expr.op]}("
                    f"{emit_expr(expr.left, ctx)}, {emit_expr(expr.right, ctx)})"
                )
        elif expr.op in ("and", "or"):
            if not (left_type == "boolean" and right_type == "boolean"):
                return (
                    f"scratch.{expr.op}_("
                    f"{emit_expr(expr.left, ctx)}, {emit_expr(expr.right, ctx)})"
                )
        elif expr.op == "..":
            if left_type not in ("string", "number") or right_type not in (
                "string",
                "number",
            ):
                return (
                    f"scratch.join({emit_expr(expr.left, ctx)}, "
                    f"{emit_expr(expr.right, ctx)})"
                )
        precedence = BINARY_PRECEDENCE[expr.op]
        left = emit_expr(
            expr.left,
            ctx,
            precedence + (1 if expr.op in RIGHT_ASSOCIATIVE else 0),
        )
        right = emit_expr(
            expr.right,
            ctx,
            precedence + (1 if expr.op in NON_ASSOCIATIVE_RIGHT else 0),
        )
        text = f"{left} {expr.op} {right}"
        if precedence < parent:
            return f"({text})"
        return text
    if isinstance(expr, UnaryExpr):
        if expr.op == "not" and static_type(expr.value) != "boolean":
            return f"scratch.not_({emit_expr(expr.value, ctx)})"
        value = emit_expr(expr.value, ctx, 7)
        text = f"{expr.op} {value}"
        if 7 < parent:
            return f"({text})"
        return text
    if isinstance(expr, CallExpr):
        if expr.name in _COMPARE_CALL_OPS and len(expr.args) == 2:
            return _emit_comparison(
                _COMPARE_CALL_OPS[expr.name], expr.args[0], expr.args[1], ctx, parent
            )
        if (
            expr.name == "mathop"
            and len(expr.args) == 2
            and isinstance(expr.args[0], Literal)
            and isinstance(expr.args[0].value, str)
        ):
            folded = _emit_mathop(expr.args[0].value, expr.args[1], ctx)
            if folded is not None:
                return folded
        args = ", ".join(emit_expr(arg, ctx) for arg in expr.args)
        return f"scratch.{expr.name}({args})"
    if isinstance(expr, MethodCallExpr):
        args = [emit_expr(arg, ctx) for arg in expr.args]
        return _method_text(ctx, expr.method, args)
    if isinstance(expr, TableCallExpr):
        args = ", ".join(emit_expr(arg, ctx) for arg in expr.args)
        return f"table.{expr.name}({args})"
    if isinstance(expr, BoolExpr):
        return f"scratch.bool({emit_expr(expr.value, ctx)})"
    if isinstance(expr, ParamRef):
        if form == "num":
            return f"scratch.num({expr.name})"
        return expr.name
    if isinstance(expr, UnsupportedExpr):
        return f"scratch.unsupported({lua_string(expr.opcode)})"
    return '""'


# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------


def build_ir(sb3_path: str | Path) -> ProjectIR:
    """Parse a .sb3 file into the structured project IR."""
    path = Path(sb3_path)
    with zipfile.ZipFile(path) as archive:
        raw = _read_project_json(archive)
        reader = _AssetReader(archive)
        parser = _ProjectParser(raw, reader.read, path.stem)
        return parser.parse()


def _extract_assets(
    archive: zipfile.ZipFile,
    project: ProjectIR,
    assets_dir: Path,
    warnings: list[str],
) -> list[str]:
    """Write each asset under assets/<target>/, the target that owns it."""

    names: list[tuple[str, str]] = []
    seen: set[str] = set()
    targets = [project.stage, *project.sprites]
    for target in targets:
        for costume in target.costumes:
            if costume.md5ext and (target.asset_dir, costume.md5ext) not in seen:
                seen.add((target.asset_dir, costume.md5ext))
                names.append((target.asset_dir, costume.md5ext))
        for sound in target.sounds:
            if sound.md5ext and (target.asset_dir, sound.md5ext) not in seen:
                seen.add((target.asset_dir, sound.md5ext))
                names.append((target.asset_dir, sound.md5ext))
    zip_names = {name.replace("\\", "/"): name for name in archive.namelist()}
    written: list[str] = []
    for asset_dir, name in names:
        key = name.replace("\\", "/")
        member = zip_names.get(key) or zip_names.get("assets/" + key)
        safe_name = PurePosixPath(key).name
        if not safe_name or safe_name in (".", ".."):
            warnings.append(f"unsafe asset name {name!r}")
            continue
        if member is None:
            warnings.append(f"missing asset {name!r}")
            continue
        try:
            data = archive.read(member)
        except (KeyError, OSError, zipfile.BadZipFile) as exc:
            warnings.append(f"could not read asset {name!r}: {exc}")
            continue
        target_dir = assets_dir / asset_dir
        target_dir.mkdir(parents=True, exist_ok=True)
        (target_dir / safe_name).write_bytes(data)
        relative = f"{asset_dir}/{safe_name}"
        if relative not in written:
            written.append(relative)
    return written


def _readme(project: ProjectIR, source_name: str) -> str:
    return f"""# {project.name}

Generated from `{source_name}` by `s2l decompile`.

Run the project:

    lua main.lua

`main.lua` locates `project.lua` and the runtime relative to its own path, so it
works from any working directory. Place the scratch2lua runtime at
`stdlib/scratch.lua` next to `main.lua`; the decompiler does not copy it.

Every loop iteration yields once so headless frame timing matches Scratch.
`--vectorize` may elide those yields in provably pure computation loops; that
changes timing and is off by default.

Environment variables:

- `S2L_FRAMES` — run exactly this many frames, then exit.
- `S2L_TRACE=1` — print one JSON trace line per frame.
- `S2L_SEED` — seed for the deterministic PRNG.

Optional `inputs.lua`, when present next to `main.lua`, supplies per-frame
harness inputs to `scratch.run` (frame number → `{{ keys, mouse_x, mouse_y,
mouse_down, click }}`).

Files:

- `project.lua` — assembles the project from the stage and sprite modules.
- `stage.lua` — the stage target.
- `sprites/<name>.lua` — one file per sprite.
- `sprites/<name>/` — script modules, when a sprite has more than {SCRIPT_LINE_CAP} lines.
- `data/` — list and string literals too large to read inside a script.
- `main.lua` — entry point.
- `assets/<target>/` — costume and sound assets, original bytes.
"""


def _collect_var_writes(node: Any, out: list[tuple[str, str, Expr | None]]) -> None:
    """Record (owner, name, value) for every variable write under node."""
    if isinstance(node, SetVarStmt):
        out.append((node.owner, node.name, node.value))
        _collect_var_writes(node.value, out)
        return
    if isinstance(node, ChangeVarStmt):
        _collect_var_writes(node.value, out)
        return
    if isinstance(node, ForEachStmt):
        if node.list_expr is not None:
            out.append((node.variable_owner, node.variable, None))
            _collect_var_writes(node.list_expr, out)
        for inner in node.body:
            _collect_var_writes(inner, out)
        return
    if isinstance(node, (CallStmt, MethodCallStmt, TableCallStmt, CallProcStmt)):
        for arg in node.args:
            _collect_var_writes(arg, out)
        return
    if isinstance(node, AssignStmt):
        _collect_var_writes(node.target, out)
        _collect_var_writes(node.value, out)
        return
    if isinstance(node, IfStmt):
        _collect_var_writes(node.condition, out)
        for inner in node.body:
            _collect_var_writes(inner, out)
        for inner in node.orelse:
            _collect_var_writes(inner, out)
        return
    if isinstance(node, RepeatStmt):
        _collect_var_writes(node.count, out)
        for inner in node.body:
            _collect_var_writes(inner, out)
        return
    if isinstance(node, ForeverStmt):
        for inner in node.body:
            _collect_var_writes(inner, out)
        return
    if isinstance(node, (RepeatUntilStmt, WhileStmt)):
        _collect_var_writes(node.condition, out)
        for inner in node.body:
            _collect_var_writes(inner, out)
        return
    if isinstance(node, WaitUntilStmt):
        _collect_var_writes(node.condition, out)
        return
    if isinstance(node, (CallStmt, UnsupportedStmt)):
        return
    if isinstance(node, BinaryExpr):
        _collect_var_writes(node.left, out)
        _collect_var_writes(node.right, out)
        return
    if isinstance(node, CoalesceExpr):
        _collect_var_writes(node.left, out)
        _collect_var_writes(node.right, out)
        return
    if isinstance(node, UnaryExpr):
        _collect_var_writes(node.value, out)
        return
    if isinstance(node, BoolExpr):
        _collect_var_writes(node.value, out)
        return
    if isinstance(node, (CallExpr, MethodCallExpr, TableCallExpr)):
        for arg in node.args:
            _collect_var_writes(arg, out)
        return
    if isinstance(node, IndexExpr):
        _collect_var_writes(node.base, out)
        _collect_var_writes(node.index, out)
        return
    if isinstance(node, LengthExpr):
        _collect_var_writes(node.value, out)
        return
    if isinstance(node, TableExpr):
        for item in node.items:
            _collect_var_writes(item, out)
        return


def _assign_is_numeric(
    expr: Expr | None,
    local_num: dict[str, bool],
    global_num: dict[str, bool],
) -> bool:
    if expr is None:
        return False
    kind = static_type(expr)
    if kind == "number":
        return True
    if kind is not None:
        return False
    if isinstance(expr, VarExpr):
        known = local_num if expr.owner == "local" else global_num
        return known.get(expr.name, True)
    if isinstance(expr, ParamRef):
        return expr.type == "number"
    if isinstance(expr, MethodCallExpr):
        return expr.method in NUMERIC_METHODS
    return False


def _init_is_numeric(value: Any) -> bool:
    if isinstance(value, bool):
        return False
    if isinstance(value, (int, float)):
        return True
    if isinstance(value, str):
        return value == "" or _js_number(value) is not None
    return False


def _collect_proc_writes(node: Any, out: list) -> None:
    """Record (owner, name, value, is_change) for writes in one procedure body."""
    if isinstance(node, SetVarStmt):
        out.append((node.owner, node.name, node.value, False))
        _collect_proc_writes(node.value, out)
        return
    if isinstance(node, ChangeVarStmt):
        out.append((node.owner, node.name, None, True))
        _collect_proc_writes(node.value, out)
        return
    if isinstance(node, ForEachStmt):
        out.append((node.variable_owner, node.variable, node.list_expr, False))
        if node.list_expr is not None:
            _collect_proc_writes(node.list_expr, out)
        for inner in node.body:
            _collect_proc_writes(inner, out)
        return
    if isinstance(node, (CallStmt, MethodCallStmt, TableCallStmt, CallProcStmt)):
        for arg in node.args:
            _collect_proc_writes(arg, out)
        return
    if isinstance(node, AssignStmt):
        _collect_proc_writes(node.target, out)
        _collect_proc_writes(node.value, out)
        return
    if isinstance(node, IfStmt):
        _collect_proc_writes(node.condition, out)
        for inner in node.body:
            _collect_proc_writes(inner, out)
        for inner in node.orelse:
            _collect_proc_writes(inner, out)
        return
    if isinstance(node, RepeatStmt):
        _collect_proc_writes(node.count, out)
        for inner in node.body:
            _collect_proc_writes(inner, out)
        return
    if isinstance(node, ForeverStmt):
        for inner in node.body:
            _collect_proc_writes(inner, out)
        return
    if isinstance(node, (RepeatUntilStmt, WhileStmt)):
        _collect_proc_writes(node.condition, out)
        for inner in node.body:
            _collect_proc_writes(inner, out)
        return
    if isinstance(node, WaitUntilStmt):
        _collect_proc_writes(node.condition, out)
        return
    if isinstance(node, UnsupportedStmt):
        return
    if isinstance(node, BinaryExpr):
        _collect_proc_writes(node.left, out)
        _collect_proc_writes(node.right, out)
        return
    if isinstance(node, CoalesceExpr):
        _collect_proc_writes(node.left, out)
        _collect_proc_writes(node.right, out)
        return
    if isinstance(node, UnaryExpr):
        _collect_proc_writes(node.value, out)
        return
    if isinstance(node, BoolExpr):
        _collect_proc_writes(node.value, out)
        return
    if isinstance(node, (CallExpr, MethodCallExpr, TableCallExpr)):
        for arg in node.args:
            _collect_proc_writes(arg, out)
        return
    if isinstance(node, IndexExpr):
        _collect_proc_writes(node.base, out)
        _collect_proc_writes(node.index, out)
        return
    if isinstance(node, LengthExpr):
        _collect_proc_writes(node.value, out)
        return
    if isinstance(node, TableExpr):
        for item in node.items:
            _collect_proc_writes(item, out)
        return


def _proc_numeric_vars(body: list[Stmt], ctx: EmitContext) -> frozenset:
    """Variables whose assignments inside this one body are all numeric."""
    writes: list[tuple[str, str, Expr | None, bool]] = []
    for statement in body:
        _collect_proc_writes(statement, writes)
    if not writes:
        return frozenset()
    by_key: dict[tuple[str, str], list[tuple[Expr | None, bool]]] = {}
    for owner, name, value, is_change in writes:
        by_key.setdefault((owner, name), []).append((value, is_change))

    def value_numeric(expr: Expr | None, is_change: bool, num: dict) -> bool:
        if is_change:
            return True
        if expr is None:
            return False
        kind = static_type(expr)
        if kind == "number":
            return True
        if kind is not None:
            return False
        if isinstance(expr, VarExpr):
            if (expr.owner, expr.name) in num:
                return num[(expr.owner, expr.name)]
            known = ctx.numeric_locals if expr.owner == "local" else ctx.numeric_globals
            return expr.name in known
        if isinstance(expr, ParamRef):
            return expr.type == "number"
        if isinstance(expr, MethodCallExpr):
            return expr.method in NUMERIC_METHODS
        return False

    num: dict[tuple[str, str], bool] = {key: True for key in by_key}
    changed = True
    while changed:
        changed = False
        for key, entries in by_key.items():
            ok = all(value_numeric(value, is_change, num) for value, is_change in entries)
            if num[key] != ok:
                num[key] = ok
                changed = True
    return frozenset(
        key for key, ok in num.items() if ok
    )


def _numeric_variable_kinds(
    project: ProjectIR,
) -> tuple[dict[str, frozenset[str]], frozenset[str]]:
    """SPEC 3.0.1: variables a project can only ever store numbers into."""
    local_writes: dict[str, dict[str, list[Expr | None]]] = {}
    global_writes: dict[str, list[Expr | None]] = {}
    local_init: dict[str, dict[str, bool]] = {}
    global_init: dict[str, bool] = {}

    for target in [project.stage, *project.sprites]:
        writes: list[tuple[str, str, Expr | None]] = []
        for script in target.scripts:
            for statement in script.body:
                _collect_var_writes(statement, writes)
        for procedure in target.procedures:
            for statement in procedure.body:
                _collect_var_writes(statement, writes)
        for owner, name, value in writes:
            if owner == "global":
                global_writes.setdefault(name, []).append(value)
            else:
                local_writes.setdefault(target.name, {}).setdefault(name, []).append(
                    value
                )
        for variable in target.variables:
            key = variable.lua_name or variable.name
            ok = _init_is_numeric(variable.value)
            if target.is_stage:
                global_init[key] = ok
            else:
                local_init.setdefault(target.name, {})[key] = ok

    global_num = {name: global_init.get(name, True) for name in global_writes}
    for name, ok in global_init.items():
        global_num.setdefault(name, ok)
    local_num: dict[str, dict[str, bool]] = {}
    for target_name, writes in local_writes.items():
        local_num[target_name] = {
            name: local_init.get(target_name, {}).get(name, True)
            for name in writes
        }
    for target_name, inits in local_init.items():
        for name, ok in inits.items():
            local_num.setdefault(target_name, {}).setdefault(name, ok)

    changed = True
    while changed:
        changed = False
        for name, exprs in global_writes.items():
            ok = global_init.get(name, True) and all(
                _assign_is_numeric(expr, {}, global_num) for expr in exprs
            )
            if global_num.get(name, True) != ok:
                global_num[name] = ok
                changed = True
        for target_name, writes in local_writes.items():
            num = local_num[target_name]
            inits = local_init.get(target_name, {})
            for name, exprs in writes.items():
                ok = inits.get(name, True) and all(
                    _assign_is_numeric(expr, num, global_num) for expr in exprs
                )
                if num.get(name, True) != ok:
                    num[name] = ok
                    changed = True

    locals_by_target = {
        target_name: frozenset(name for name, ok in num.items() if ok)
        for target_name, num in local_num.items()
    }
    return locals_by_target, frozenset(
        name for name, ok in global_num.items() if ok
    )


def decompile(
    sb3_path: str | Path,
    out_dir: str | Path,
    *,
    fps: int = 30,
    opt: int = 3,
    vectorize: bool = False,
    stats: bool = False,
) -> dict[str, Any]:
    """Decompile *sb3_path* into *out_dir* and return a summary dictionary."""
    if fps not in (30, 60):
        raise ValueError("fps must be 30 or 60")
    if opt not in (0, 1, 2, 3):
        raise ValueError("opt must be between 0 and 3")
    if not isinstance(vectorize, bool):
        raise ValueError("vectorize must be a bool")
    if not isinstance(stats, bool):
        raise ValueError("stats must be a bool")
    source = Path(sb3_path)
    output = Path(out_dir)
    project = build_ir(source)
    optimization_stats = optimize_project(project, opt, vectorize=vectorize)

    used_modules: set[str] = set()
    project.stage.module = "stage"
    project.stage.asset_dir = "stage"
    for sprite in project.sprites:
        sprite.module = unique_filename(
            sanitize_identifier(sprite.name, "sprite"), used_modules
        )
        sprite.asset_dir = sprite.module

    _reset_data_files()
    output.mkdir(parents=True, exist_ok=True)
    assets_dir = output / "assets"
    assets_dir.mkdir(exist_ok=True)
    (output / "sprites").mkdir(exist_ok=True)
    (output / "data").mkdir(exist_ok=True)

    project_path = output / "project.lua"
    main_path = output / "main.lua"
    readme_path = output / "README.md"
    project_path.write_text(
        emit_project(project, fps, opt, vectorize),
        encoding="utf-8",
        newline="\n",
    )
    locals_by_target, globals_num = _numeric_variable_kinds(project)
    target_files = _emit_target_files(
        project.stage, "stage", opt, vectorize, frozenset(), globals_num
    )
    for sprite in project.sprites:
        target_files.extend(
            _emit_target_files(
                sprite,
                f"sprites/{sprite.module}",
                opt,
                vectorize,
                locals_by_target.get(sprite.name, frozenset()),
                globals_num,
            )
        )
    for relative, lines in target_files:
        path = output / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    for name, lines in _DATA_FILES:
        (output / "data" / f"{name}.lua").write_text(
            "\n".join(lines) + "\n", encoding="utf-8", newline="\n"
        )
    main_path.write_text(MAIN_LUA, encoding="utf-8", newline="\n")
    readme_path.write_text(
        _readme(project, source.name), encoding="utf-8", newline="\n"
    )

    with zipfile.ZipFile(source) as archive:
        assets = _extract_assets(archive, project, assets_dir, project.warnings)

    for warning in project.warnings:
        print(f"warning: {warning}", file=sys.stderr)

    summary: dict[str, Any] = {
        "project_lua": str(project_path),
        "main_lua": str(main_path),
        "readme": str(readme_path),
        "assets": assets,
        "warnings": list(project.warnings),
        "fps": fps,
        "opt": opt,
        "vectorize": vectorize,
        "targets": 1 + len(project.sprites),
        "scripts": sum(
            len(target.scripts) for target in [project.stage, *project.sprites]
        ),
        "procedures": sum(
            len(target.procedures) for target in [project.stage, *project.sprites]
        ),
        "broadcasts": [broadcast.name for broadcast in project.broadcasts],
    }
    if stats:
        summary["stats"] = optimization_stats
    return summary


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="python -m s2l.sb3_to_lua",
        description="Decompile a Scratch .sb3 project into canonical native Lua.",
    )
    parser.add_argument("input", type=Path, help="input .sb3 file")
    parser.add_argument(
        "-o",
        "--out-dir",
        type=Path,
        required=True,
        help="output project directory",
    )
    parser.add_argument(
        "--fps",
        type=int,
        default=30,
        choices=(30, 60),
        help="frames per second recorded in the project (default: 30)",
    )
    parser.add_argument(
        "-O",
        "--opt",
        type=int,
        default=3,
        choices=(0, 1, 2, 3),
        help="optimisation level, 0..3 (default: 3)",
    )
    parser.add_argument(
        "--vectorize",
        action="store_true",
        help="elide per-iteration yields in provably pure loops (changes timing)",
    )
    parser.add_argument(
        "--stats",
        action="store_true",
        help="print optimisation statistics after decompiling",
    )
    args = parser.parse_args(argv)
    try:
        summary = decompile(
            args.input,
            args.out_dir,
            fps=args.fps,
            opt=args.opt,
            vectorize=args.vectorize,
            stats=args.stats,
        )
    except (OSError, ValueError, zipfile.BadZipFile) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(
        f"decompiled {args.input} -> {args.out_dir} "
        f"({summary['targets']} targets, {summary['scripts']} scripts, "
        f"{summary['procedures']} procedures, {len(summary['assets'])} assets, "
        f"-O{summary['opt']}"
        f"{', --vectorize' if summary['vectorize'] else ''})"
    )
    if args.stats:
        print("stats: " + json.dumps(summary["stats"], sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
